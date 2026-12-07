# Universe Domain Support

## Intent

This design defines end-to-end support for Google Cloud universe domains across `GoogleAuth`, `GoogleGax`, `GoogleGaxGRPC`, and `GoogleCloudStorage`. It enables applications to authenticate and communicate with Trusted Partner Cloud and Sovereign Cloud environments while defaulting to `googleapis.com` for standard Google Cloud deployments.

### Goals

- Resolve universe domains consistently across all credential types, Application Default Credentials, and client configuration options in accordance with AIP-4110, AIP-4111, AIP-4115, AIP-4116, and AIP-4117.
- Construct default regional and global service endpoints dynamically from the configured universe domain when no custom endpoint override is supplied.
- Prevent cross-universe token exfiltration by verifying that the universe domain of the active credentials matches the universe domain configured on the transport client before attaching authentication headers.
- Ensure permanent credential and universe domain mismatch errors fail immediately without triggering transport retry or stream resume loops.

### Non-Goals

- Supporting user account (`authorized_user`) credentials in non-default universe domains.
- Modifying generated service client interfaces outside the shared `GoogleGax` and `GoogleGaxGRPC` transport layers.

## 1. Authentication and Credentials

`GoogleAuth` exposes `Credentials.defaultUniverseDomain` (`"googleapis.com"`), asynchronous `universeDomain()` and `validateUniverseDomain(_:)` methods on `Credentials`, and a shared `@_spi(GoogleCloudInternal)` value type `_UniverseDomain` that centralizes empty-string normalization, `GOOGLE_CLOUD_UNIVERSE_DOMAIN` precedence, universe-scoped HTTPS service URL construction and validation, and exact case-sensitive `==` equality comparison. Universe domain strings are not pre-validated against hostname syntax rules at configuration time; malformed values fail when constructing and parsing endpoint URLs.

### Resolution Precedence

`GoogleAuth` resolves the universe domain representing where the credentials originate, and intentionally does **not** consult the `GOOGLE_CLOUD_UNIVERSE_DOMAIN` environment variable (which configures only client transports; see Section 2). Nor do client transports forward their resolved universe domain to `GoogleAuth`. This separation ensures legacy Google Default Universe (`googleapis.com`) credential files that omit `"universe_domain"` still fail client-side mismatch validation if `GOOGLE_CLOUD_UNIVERSE_DOMAIN` targets a different universe.

For Application Default Credentials (`ADC`), `CredentialsConfiguration.adc(_:)` via `ADCConfig` (and `ADC.resolve`) accepts an optional `universeDomain` override. When `universeDomain` is non-empty, `ADC` passes it as an override to the resolved credential provider.

### Provider Behavior

- **Anonymous and API Key Credentials**: `AnonymousCredentials` defaults to `_UniverseDomain.default` and overrides `validateUniverseDomain(_:)` as a no-op so transport clients and impersonated credentials skip universe domain mismatch checks when anonymous credentials are used. `APIKeyCredentials` always returns `_UniverseDomain.default` via the default `CredentialsProvider` extension.
- **Service Account, External Account, and Access Token Credentials**: `ServiceAccountCredentials` parses the optional `"universe_domain"` field from its JSON key (`ServiceAccountData`) and resolves `_UniverseDomain.resolveAuth(universeDomain, key.universeDomain)`. `ExternalAccountCredentials` resolves `_UniverseDomain.resolveAuth(config.universeDomain)` from `ExternalAccountConfig`, resolves its STS endpoint via `_UniverseDomain.resolveServiceEndpoint(override:service:defaultPath:settingName:)` (constructing `https://sts.<universe_domain>/v1/token` when `config.tokenURL` is `nil`, or validating an explicit `https` override against `_UniverseDomain.validateServiceEndpointHost(_:service:settingName:)` and forwarding `Host: sts.<universe_domain>` on shared gateways), returns the resolved universe domain from `universeDomain()`, and accepts `//iam.<universe_domain>/locations/{location}/workforcePools/{pool}/providers/{provider}` workforce pool audiences when `workforcePoolUserProject` is set. `AccessTokenCredentials` resolves `_UniverseDomain.resolveAuth(config.universeDomain)` from `AccessTokenConfig` (defaulting to `"googleapis.com"`; callers supplying tokens from non-default universes must set `AccessTokenConfig.universeDomain` explicitly) and returns it from `universeDomain()`.
- **User Account Credentials**: `UserCredentials` parses `"universe_domain"` from JSON and accepts an optional `universeDomain` parameter. In accordance with AIP-4116, `UserCredentials.validateUniverseDomain(_:)` fails initialization immediately with `CredentialsError.notSupported` if either value resolves to anything other than `"googleapis.com"`, and `token_uri` overrides are validated against `_UniverseDomain.default.resolveServiceEndpoint(override:service:defaultPath:settingName:)` (`service: "oauth2"`).
- **Impersonated Service Account Credentials**:
  - When initialized with a `targetPrincipal`, the IAM Credentials endpoint defaults to `https://iamcredentials.<universe>/v1/projects/-/serviceAccounts/<principal>:generateAccessToken` via `_UniverseDomain.serviceURL(service:path:)`. When no explicit `universeDomain` override is set on `ImpersonatedCredentials`, `universeDomain()` delegates dynamically to `sourceCredentials.universeDomain()`, and `ImpersonatedTokenProvider` dynamically constructs the IAM Credentials endpoint from the source credential's resolved `_UniverseDomain`.
  - When initialized with an explicit `impersonationURLString` (such as from an `impersonated_service_account` JSON payload), `_UniverseDomain.validateServiceEndpoint` validates the URL with `allowCustomHosts: false` (see [Service Endpoint Validation](#service-endpoint-validation)).
  - In `ImpersonatedServiceAccountParser`, conflicts between the `ADC` universe domain override, the outer JSON `"universe_domain"`, and any embedded `source_credentials["universe_domain"]` are rejected with `CredentialsError.parseError`.
  - Using `UserCredentials` as `sourceCredentials` for a non-default universe domain is rejected with `CredentialsError.notSupported`.
  - Before `ImpersonatedTokenProvider` calls `sourceCredentials.headers()`, it validates the source credentials against the target universe domain via `sourceCredentials.validateUniverseDomain(_:)`, throwing a non-retryable `CredentialsError.cannotFetchToken` wrapping `CredentialsError.parseError` on mismatch so source tokens are never sent to another universe's IAM endpoint.
- **Compute Engine Metadata Server (`MDSCredentials`)**:
  - When an explicit `universeDomain` override is supplied, `MDSCredentials.universeDomain()` returns that override without querying the metadata server.
  - Otherwise, `MDSAccessTokenProvider.fetchUniverseDomain()` sends a `GET /computeMetadata/v1/universe/universe-domain` request with `Metadata-Flavor: Google`, verifies that any 2xx response carries `Metadata-Flavor: Google` (ASCII case-insensitive across all present `Metadata-Flavor` headers) before reading the response body, and caches the resolved `_UniverseDomain` in `MDSUniverseDomainCache`.
  - If the metadata server returns HTTP 404 or a validated 2xx empty/whitespace-only body, `fetchUniverseDomain()` returns `_UniverseDomain.default`.
  - Non-retryable errors (such as 4xx status codes other than 404, 408, and 429, and missing/invalid `Metadata-Flavor` headers on 2xx responses) are cached as permanent errors in `MDSUniverseDomainCache`, while transient 5xx, 408, 429, and network errors propagate without poisoning the cache. Task cancellation (`CancellationError`) is never cached as a permanent error, and `MDSUniverseDomainCache` cancels any in-flight task on `deinit`.

### Service Endpoint Validation

`_UniverseDomain.validateServiceEndpoint(_:service:settingName:requireNonRootPath:allowQuery:allowCustomHosts:)` (and `resolveServiceEndpoint` when an override is present) validates explicit HTTPS service URLs against the credential's effective `<universe>`:

- **Structural checks**: Requires `https`, a non-empty host, no userinfo or fragment, and optional non-root path / no-query constraints.
- **Allowed hostnames for `<service>` in `<universe>`**:
  - Global: `<service>.<universe>`
  - Regional (`.rep.`): `<service>.<region>.rep.<universe>` and `{purpose}-<service>.<region>.rep.<universe>`
  - Locational: `<region>-<service>.<universe>`
  - GDU-only legacy patterns: `<service>.<region>.googleapis.com` and `www.googleapis.com`
  - Shared gateways: `private.<universe>`, `restricted.<universe>`, and `<endpoint>.p.<universe>` (non-empty dot-separated labels before `.p`)
  - Loopback: `localhost`, `127.0.0.1`, `::1`
- **Shared gateway `Host` header**: Shared gateways (`private`, `restricted`, `<endpoint>.p`) receive an explicit `Host: <service>.<universe>` override so Google Front End routes the request to the target service. `www.googleapis.com` preserves its own `Host` header so legacy paths such as `/oauth2/v4/token` continue to work.
- **Custom hosts (`allowCustomHosts`)**:
  - `ImpersonatedCredentials` uses `allowCustomHosts: false`, rejecting cross-universe and arbitrary third-party hosts.
  - `ExternalAccountCredentials` (STS `token_url`) and `UserCredentials` (`token_uri`) use `allowCustomHosts: true` via `resolveServiceEndpoint`, permitting custom enterprise proxy hosts while rejecting cross-universe `<service>`, `private`, `restricted`, `www`, `.p.`, `.rep.`, and `.googleapis.com` hosts.

## 2. HTTP Transport and Endpoint Resolution

`GoogleGax` provides `ClientOptions.universeDomain` and centralizes single-pass endpoint, HTTP `Host` header, and gRPC `:authority` derivation in `@_spi(GoogleCloudInternal) public struct _ResolvedEndpoint`.

### Endpoint, Host, and Authority Derivation (`_ResolvedEndpoint`)

- Clients resolve the effective universe domain via `_UniverseDomain.resolveClient(configured:environment:)` in precedence order: `options.universeDomain` (when non-empty), `GOOGLE_CLOUD_UNIVERSE_DOMAIN` (when non-empty), and `_UniverseDomain.default` (`"googleapis.com"`).
- `_ResolvedEndpoint.resolve(endpoint:defaultEndpoint:universeDomain:allowsBareHost:)` validates `defaultEndpoint` and any `endpoint` override against the resolved `universeDomain` in a single pass, storing `baseURL`, `defaultEndpoint`, `service`, `universeDomain`, `host`, `hostHeader`, and `authority`:
  - When `endpoint` is `nil` and `universeDomain` differs from `"googleapis.com"`, it replaces the `.googleapis.com` suffix on `defaultEndpoint`'s host with `.<universeDomain>`, throwing `ClientError.invalidEndpoint` if a valid URL cannot be constructed.
  - HTTP transport requires explicit `http` or `https` schemes (`allowsBareHost: false`), while gRPC transport permits bare `host[:port]` endpoints (`allowsBareHost: true`, defaulting to `https`).
  - Bracketed hosts are validated as RFC 4291 IPv6 literals (rejecting invalid bracketed non-IPv6 hosts and zone IDs), exposing the unbracketed address in `host` for socket/DNS resolvers while preserving RFC 3986 brackets in `hostHeader` and `authority`.
  - `hostHeader` and `authority` preserve regional/locational endpoints and non-universe custom hosts (and ports), while default endpoints and non-regional universe hosts (such as VPC-SC `private.<universeDomain>` or `restricted.<universeDomain>`) use `<service>.<universeDomain>`.

### HTTP Client Universe Validation and Retry Policies

- `_HTTPClient` stores the resolved `_ResolvedEndpoint` directly.
- When constructing requests from an absolute session URI via `_HTTPClient.newRequest(uri:options:)` (or validating one upfront via `validateRequestURI(_:)`), `_ResolvedEndpoint.resolveRequestURI(_:)` validates the target URI's scheme, host, port, and universe domain compatibility against the client's configured endpoint and `universeDomain` before invoking credential methods, throwing `RequestError.badURL` on mismatch or HTTP downgrade:
  - Default/global service endpoints accept global (`<service>.<universeDomain>`) and regional/locational (`<service>.<region>.rep.<universeDomain>`, `<region>-<service>.<universeDomain>`) service hosts in the same universe domain and set `Host` to the target service host.
  - Regional/locational service endpoints accept only session URIs matching the configured regional host.
  - VPC-SC, PSC, and private universe endpoints (such as `private.<universeDomain>`, `restricted.<universeDomain>`, and `<psc>.p.<universeDomain>`) accept matching private or `<service>` hosts in the same universe domain, route the connection target (`scheme`, `host`, `port`) through the client's configured `baseURL`, and derive `Host` from the session URI's target service host.
  - Custom non-universe endpoints (such as emulators, `localhost`, and custom proxies) require the session URI's scheme, host, and effective port to match `baseURL`.
- Before `_HTTPClient` calls `credentials.headers()` on a request, it calls `credentials._validateUniverseDomain(self.endpoint.universeDomain)`. For non-anonymous credentials, `_validateUniverseDomain(_:)` checks exact case-sensitive `==` equality between the credentials' `_UniverseDomain` and the client's `universeDomain`, throwing `CredentialsError.parseError` on mismatch (which `_HTTPClient` wraps in `RequestError.io`).
- If `Task` cancellation (`CancellationError`) occurs while validating the universe domain or resolving authentication headers, `_HTTPClient` rethrows `CancellationError` directly rather than wrapping it in `RequestError.io`.
- `ContinueOnIO` (for both `RetryPolicy` and `PollingErrorPolicy`) inspects `RequestError.io(let underlying)` via `RequestError._isPermanentIOError` and returns `.permanent` when `underlying` is `CancellationError` or a non-retryable `CredentialsError` (`!credentialsError._isRetryable`, including `.parseError`, `.notSupported`, `.cannotLoadFile`, `.credentialsNotFound`, permanent HTTP token responses with status codes other than 408, 429, and 5xx, permanent local/URL `URLError`s, and expired static tokens), while allowing transient and unclassified `.cannotFetchToken` failures to be retried on idempotent RPCs.

## 3. gRPC Transport

`GoogleGaxGRPC._GRPCClient` applies the same endpoint resolution and credential validation rules as `_HTTPClient`:

- `_GRPCClient.init` resolves `universeDomain` via `_UniverseDomain.resolveClient(configured:environment:)` and calls `_ResolvedEndpoint.resolve(endpoint:defaultEndpoint:universeDomain:allowsBareHost: true)`, configures `HTTP2ClientTransport.Posix` with `.dns(host:port:)` and `http2.authority = endpoint.authority`, and stores `endpoint` directly.
- In `_GRPCClient.execute`, before calling `credentials.headers()`, it calls `credentials._validateUniverseDomain(self.endpoint.universeDomain)`. A mismatch throws `RequestError.io(CredentialsError.parseError(...))` before any RPC metadata is sent.

## 4. Cloud Storage Client

`GoogleCloudStorage` integrates universe domain support across both the handwritten REST data-plane veneer (`StorageClient`) and the generated gRPC control-plane client (`StorageControlClient`):

- `StorageClient.init` resolves `GoogleGax._ResolvedEndpoint` against `https://storage.googleapis.com` prior to connection pool creation and passes the resolved endpoint directly into `_HTTPClient`.
- During resumable uploads (`writeObject` and `resumeWriteObject`), `StorageClient` validates session `Location` / `uploadId` URIs via `_HTTPClient.validateRequestURI(_:)` before reading from the local data source or entering retry/resume loops, and delegates status/chunk request construction to `_HTTPClient.newRequest(uri:options:)`.
- `StorageResumePolicy` consults `RequestError._isPermanentIOError` on `RequestError.io` failures so permanent credential and universe domain mismatch errors fail immediately without consuming upload or download resume attempts, while transient token-refresh failures mid-transfer remain resumable.
