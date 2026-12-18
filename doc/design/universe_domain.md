# Universe Domain Support

## Intent

This design defines end-to-end support for Google Cloud universe domains across `GoogleAuth`, `GoogleGax`, `GoogleGaxGRPC`, and `GoogleCloudStorage`. It enables applications to authenticate and communicate with GCD (Google Cloud Dedicated, formerly TPC: Trusted Partner Cloud) and Sovereign Cloud environments while defaulting to `googleapis.com` for standard Google Cloud deployments.

### Goals

- Resolve universe domains consistently across all credential types (Application Default Credentials per [AIP-4110](https://google.aip.dev/auth/4110), self-signed JWTs per [AIP-4111](https://google.aip.dev/auth/4111), Compute Engine Metadata Server per [AIP-4115](https://google.aip.dev/auth/4115), and external account credentials per [AIP-4117](https://google.aip.dev/auth/4117)) and client configuration options.
- Construct default global service endpoints dynamically from the configured universe domain when no custom endpoint override is supplied (while supporting regional, locational, and private endpoint overrides).
- Prevent cross-universe token exfiltration by verifying that the universe domain of the active credentials matches the universe domain configured on the transport client before attaching authentication headers.
- Ensure permanent credential and universe domain mismatch errors fail immediately without triggering transport retry or stream resume loops.

### Non-Goals

- Supporting user account (`authorized_user`) credentials in non-default universe domains.
- Modifying generated service client interfaces outside the shared `GoogleGax` and `GoogleGaxGRPC` transport layers.

## 1. Authentication and Credentials

`GoogleAuth` exposes `Credentials.defaultUniverseDomain` (`"googleapis.com"`), asynchronous `universeDomain()` and `validateUniverseDomain(_:)` methods on `Credentials`, and the shared `@_spi(GoogleCloudInternal)` value type `_UniverseDomain` (empty-string normalization, `resolveAuth`/`resolveClient` precedence, and exact case-sensitive `==` comparison). Universe domain strings are not pre-validated against hostname syntax rules at configuration time; malformed values fail when materializing service endpoints. See [endpoint_resolution.md](endpoint_resolution.md) for the full inventory of endpoint types and hostname rules.

### Resolution Precedence

`GoogleAuth` resolves the universe domain representing where the credentials originate, and intentionally does **not** consult the `GOOGLE_CLOUD_UNIVERSE_DOMAIN` environment variable (which configures only client transports; see Section 2). Nor do client transports forward their resolved universe domain to `GoogleAuth`. This separation ensures legacy Google Default Universe (`googleapis.com`) credential files that omit `"universe_domain"` still fail client-side mismatch validation if `GOOGLE_CLOUD_UNIVERSE_DOMAIN` targets a different universe.

For Application Default Credentials (`ADC`), `CredentialsConfiguration.adc(_:)` via `ADCConfig` (and `ADC.resolve`) accepts an optional `universeDomain` override. When `universeDomain` is non-empty, `ADC` passes it as an override to the resolved credential provider.

### Provider Behavior

- **Anonymous and API Key Credentials**: Both `AnonymousCredentials` and `APIKeyCredentials` default to `_UniverseDomain.default` via the default `CredentialsProvider.universeDomain()` extension and override `validateUniverseDomain(_:)` as a no-op so transport clients and impersonated credentials skip universe domain mismatch checks when anonymous or API key credentials are used (API keys are opaque strings with no embedded universe domain metadata and can be created in custom/sovereign universes).
- **Service Account and Access Token Credentials**:
  - `ServiceAccountCredentials` parses the optional `"universe_domain"` field from its JSON key (`ServiceAccountData`) and resolves `_UniverseDomain.resolveAuth(configured: universeDomain, fallback: key.universeDomain)`.
  - `AccessTokenCredentials` resolves `_UniverseDomain.resolveAuth(configured: config.universeDomain)` from `AccessTokenConfig` (defaulting to `"googleapis.com"`; callers supplying tokens from non-default universes must set `AccessTokenConfig.universeDomain` explicitly) and returns it from `universeDomain()`.
- **External Account Credentials (`ExternalAccountCredentials`)**:
  - Parses optional `"universe_domain"` from `"type": "external_account"` JSON via `ExternalAccountConfig(configurationJSON:)` and `ADC`'s `ExternalAccountParser`, resolving `_UniverseDomain.resolveAuth(configured: config.universeDomain)` and returning it from `universeDomain()`.
  - In `ADC`, a non-empty `ADCConfig.universeDomain` override takes precedence over the JSON `"universe_domain"` (matching `ServiceAccountCredentials`), while nested `"external_account"` entries inside `"impersonated_service_account"` `source_credentials` enforce conflict rejection via `ImpersonatedServiceAccountParser`.
  - Uses `AuthServiceEndpoint.service("sts", path: "/v1/token")` when `config.tokenURL` (or JSON `"token_url"`) is `nil`/empty, or validates an explicit `config.tokenURL` (such as `https://sts.mtls.googleapis.com/v1/token` for X.509 mTLS workloads) via `AuthServiceEndpoint.fixed(...)` for verbatim use across all credential sources including `.certificate`.
  - Accepts `//iam.<universe_domain>/locations/{location}/workforcePools/{pool}/providers/{provider}` workforce pool audiences when `workforcePoolUserProject` is set.
  - When `config.serviceAccountImpersonation` is configured, exchanges the STS token with `https://www.googleapis.com/auth/iam` and chains it into `ImpersonatedCredentials` using either `AuthServiceEndpoint.service("iamcredentials", path: "/v1/<resourceName>:generateAccessToken")` (for `.principal`, targeting `iamcredentials.<universeDomain>`) or `AuthServiceEndpoint.fixed(...)` (for `.url`, sent verbatim), while emitting `config.quotaProjectID` (and never `workforcePoolUserProject`) as `x-goog-user-project` on outgoing API headers.
- **User Account Credentials**: `UserCredentials` parses `"universe_domain"` from JSON and accepts an optional `universeDomain` parameter. `UserCredentials.validateUniverseDomain(_:)` fails initialization immediately with `CredentialsError.notSupported` if either value resolves to anything other than `"googleapis.com"`. It resolves `nonEmpty(token_uri) ?? "https://oauth2.googleapis.com/token"` via `AuthServiceEndpoint.fixed(...)` for structural HTTPS validation and uses the URL verbatim without rewriting `Host` headers.
- **Impersonated Service Account Credentials**:
  - When initialized with a `targetPrincipal`, `ImpersonatedTokenProvider` stores `AuthServiceEndpoint.service("iamcredentials", path: "/v1/<resourceName>:generateAccessToken")`. When no explicit `universeDomain` override is set on `ImpersonatedCredentials`, `universeDomain()` delegates dynamically to `sourceCredentials.universeDomain()`, and `ImpersonatedTokenProvider` renders the endpoint against the source credential's resolved `_UniverseDomain`.
  - When initialized with an explicit `impersonationURLString` (such as from an `impersonated_service_account` JSON payload), `ImpersonatedTokenProvider` stores `AuthServiceEndpoint.fixed(...)` after structural HTTPS validation (requiring a non-root path and no query string) and uses the URL verbatim without universe-domain substitution or `Host` header rewriting. When no explicit `universeDomain` override is set, `universeDomain()` delegates to `sourceCredentials.universeDomain()`.
  - In `ImpersonatedServiceAccountParser`, explicit conflicts between the `ADC` universe domain override, the outer JSON `"universe_domain"`, and any embedded `source_credentials["universe_domain"]` are rejected with `CredentialsError.parseError`. When neither the `ADC` override nor the outer JSON specifies `"universe_domain"`, `ImpersonatedServiceAccountParser` defers to `source_credentials` rather than defaulting early to `"googleapis.com"`.
  - Using `UserCredentials` as `sourceCredentials` for a non-default universe domain is rejected with `CredentialsError.notSupported`.
  - When an explicit `universeDomain` override is configured, `ImpersonatedTokenProvider` validates `sourceCredentials` against that target universe domain via `sourceCredentials.validateUniverseDomain(_:)` before calling `sourceCredentials.headers()`, throwing a non-retryable `CredentialsError.cannotFetchToken` wrapping `CredentialsError.parseError` on mismatch so source tokens are never sent to another universe's IAM endpoint.
- **Compute Engine Metadata Server (`MDSCredentials`)**:
  - When an explicit `universeDomain` override is supplied, `MDSCredentials.universeDomain()` returns that override without querying the metadata server.
  - Otherwise, `MDSAccessTokenProvider.fetchUniverseDomain()` sends a `GET /computeMetadata/v1/universe/universe-domain` request with `Metadata-Flavor: Google`, verifies that any 2xx response carries `Metadata-Flavor: Google` (ASCII case-insensitive across all present `Metadata-Flavor` headers) before reading the response body, and caches the resolved `_UniverseDomain` in `MDSUniverseDomainCache`.
  - If the metadata server returns HTTP 404 or a validated 2xx empty/whitespace-only body, `fetchUniverseDomain()` returns `_UniverseDomain.default`.
  - Non-retryable errors (such as 4xx status codes other than 404, 408, and 429, and missing/invalid `Metadata-Flavor` headers on 2xx responses) are cached as permanent errors in `MDSUniverseDomainCache`, while transient 5xx, 408, 429, and network errors propagate without poisoning the cache. Task cancellation (`CancellationError`) is never cached as a permanent error, and `MDSUniverseDomainCache` cancels any in-flight task on `deinit`.

## 2. HTTP Transport and Endpoint Resolution

`GoogleGax` provides `ClientOptions.universeDomain` and centralizes single-pass endpoint, HTTP `Host` header, gRPC `:authority`, and session-URI routing mode derivation in `@_spi(GoogleCloudInternal)` types `_ServiceEndpoint` and `_ResolvedEndpoint` (see [endpoint_resolution.md](endpoint_resolution.md) for the complete hostname matrix).

### Endpoint, Host, and Authority Derivation (`_ResolvedEndpoint`)

- Clients resolve the effective universe domain via `_UniverseDomain.resolveClient(configured:environment:)` in precedence order: `options.universeDomain` (when non-`nil`, preserved verbatim; explicit empty or whitespace-only values fail client initialization with `ClientError.invalidEndpoint`, even when `options.endpoint` is set), `GOOGLE_CLOUD_UNIVERSE_DOMAIN` (when non-empty and not whitespace-only, preserved verbatim), and `_UniverseDomain.default` (`"googleapis.com"`).
- `_ServiceEndpoint` separates universe-substituted service templates (`.service(_:)`) from validated fixed defaults. Legacy string defaults from generated clients (`withDefaultEndpoint: String`) are converted at the boundary by `_ServiceEndpoint.parseLegacy(_:transport:)`.
- `_ServiceEndpoint.resolve(universeDomain:endpoint:transport:)` resolves `_ResolvedEndpoint` (`baseURL`, `host`, `authority` — used for both HTTP `Host` and gRPC `:authority` — and an internal `RoutingMode`: `.exactOriginOnly`, `.globalService`, `.sharedGateway`) in a single pass:
  - For `.service` defaults with no override, it materializes `https://<service>.<universeDomain>`, throwing `ClientError.invalidEndpoint` if a valid unescaped host cannot be constructed.
  - For fixed defaults or explicit caller overrides (`ClientOptions.endpoint`), no universe-domain substitution is performed; under HTTP (`transport: .http`), non-root base path prefixes (such as `https://proxy.example.com:8443/prefix`) are preserved on `baseURL` (with trailing slashes stripped), pin routing to `.exactOriginOnly`, and are prepended to REST request paths in `_HTTPClient` (while query parameters are stripped). Under gRPC (`transport: .grpc`), non-root base paths are rejected with `ClientError.invalidEndpoint` to prevent silent misconfiguration (trailing `"/"` normalizes to `""` and is accepted).
  - HTTP transport requires explicit `http` or `https` schemes (`transport: .http`), while gRPC transport permits bare `host[:port]` endpoints (`transport: .grpc`, defaulting to `https`).
  - Bracketed hosts are validated as RFC 4291 IPv6 literals (rejecting invalid bracketed non-IPv6 hosts and zone IDs), exposing the unbracketed address in `host` for socket/DNS resolvers while preserving RFC 3986 brackets in `authority`.
  - For `.service` defaults with a custom override, `authority` preserves `uriHost[:port]` (including `:port` only when non-default for the scheme) for regional, locational, and unrecognized/non-universe custom hosts, and `<service>.<universeDomain>[:port]` for global overrides (omitting scheme-default ports); explicit same-universe shared gateways (`private.<universeDomain>`, `restricted.<universeDomain>`, `www.<universeDomain>`, and `<ep>.p.<universeDomain>`) always use bare `<service>.<universeDomain>`. GDU-only PGA VIPs (`private.googleapis.com` and `restricted.googleapis.com`) are rejected with `ClientError.invalidEndpoint` when `universeDomain` is non-default.

### HTTP Client Universe Validation and Retry Policies

- `_HTTPClient` stores the resolved `_ResolvedEndpoint` directly.
- When constructing requests from an absolute session URI via `_HTTPClient.newRequest(uri:options:)` (or validating one upfront via `validateRequestURI(_:)`), `_ResolvedEndpoint.resolveRequestURI(_:)` validates the target URI's scheme, host, port, base path prefix (rejecting prefix escapes and `.`/`..` dot-segment traversal), and universe domain compatibility against the client's configured endpoint and `universeDomain` before invoking credential methods, throwing `RequestError.badURL` on mismatch or HTTP downgrade:
  - Default/global service endpoints accept global (`<service>.<universeDomain>`) and regional/locational (`<service>.<region>.rep.<universeDomain>`, `<region>-<service>.<universeDomain>`) service hosts in the same universe domain and set `Host` to the target service host.
  - Regional/locational service endpoints accept only session URIs matching the configured regional origin (scheme, host, and port).
  - Same-universe VPC-SC and PSC endpoints (such as `private.<universeDomain>`, `restricted.<universeDomain>`, and `<psc>.p.<universeDomain>`) accept exact-origin matches to `baseURL` (preserving `<service>.<universeDomain>` as `Host`) or global/regional/locational `<service>` hosts in the same universe domain, routing the connection target (`scheme`, `host`, `port`) through `baseURL` while setting `Host` to the session URI's validated host. (GDU VIPs `private.googleapis.com` / `restricted.googleapis.com` are rejected upfront on a custom-universe client.)
  - Custom non-universe and base-path-prefixed endpoints (such as emulators, `localhost`, and custom proxies) require the session URI's scheme, host, and effective port to match `baseURL` and stay within any configured base path prefix without dot-segment traversal.
- Before `_HTTPClient` calls `credentials.headers()` on a request, it calls `credentials._validateUniverseDomain(self.endpoint.universeDomain)`. For universe-bound credentials (all credential types other than `.anonymous` and `.apiKey(_:)`), `_validateUniverseDomain(_:)` checks exact case-sensitive `==` equality between the credentials' `_UniverseDomain` and the client's `universeDomain`, throwing `CredentialsError.parseError` on mismatch (which `_HTTPClient` wraps in `RequestError.io`).
- If `Task` cancellation (`CancellationError`) occurs while validating the universe domain or resolving authentication headers, `_HTTPClient` rethrows `CancellationError` directly rather than wrapping it in `RequestError.io`.
- `ContinueOnIO` (for both `RetryPolicy` and `PollingErrorPolicy`) inspects `RequestError.io(let underlying)` via `RequestError._isPermanentIOError` and returns `.permanent` when `underlying` is `CancellationError` or a non-retryable `CredentialsError` (`!credentialsError._isRetryable`, including `.parseError`, `.notSupported`, `.cannotLoadFile`, `.credentialsNotFound`, permanent HTTP token responses with status codes other than 408, 429, and 5xx, permanent local/URL `URLError`s, and expired static tokens), while allowing transient and unclassified `.cannotFetchToken` failures to be retried on idempotent RPCs.

## 3. gRPC Transport

`GoogleGaxGRPC._GRPCClient` applies the same endpoint resolution and credential validation rules as `_HTTPClient`:

- `_GRPCClient.init` resolves `universeDomain` via `_UniverseDomain.resolveClient(configured:environment:)` and calls `defaultEndpoint.resolve(universeDomain:endpoint:transport: .grpc)`, configures `HTTP2ClientTransport.Posix` with `.dns(host:port:)` and `http2.authority = endpoint.authority`, and stores `endpoint` directly.
- In `_GRPCClient.execute`, before calling `credentials.headers()`, it calls `credentials._validateUniverseDomain(self.endpoint.universeDomain)`. A mismatch throws `RequestError.io(CredentialsError.parseError(...))` before any RPC metadata is sent.

## 4. Cloud Storage Client

`GoogleCloudStorage` integrates universe domain support across both the handwritten REST data-plane veneer (`StorageClient`) and the generated gRPC control-plane client (`StorageControlClient`):

- `StorageClient.init` resolves `GoogleGax._ResolvedEndpoint` via `GoogleGax._ServiceEndpoint.service("storage").resolve(universeDomain:endpoint:)` prior to connection pool creation and passes the resolved endpoint directly into `_HTTPClient`.
- During resumable uploads (`writeObject` and `resumeWriteObject`), `StorageClient` validates session `Location` / `uploadId` URIs via `_HTTPClient.validateRequestURI(_:)` before reading from the local data source or entering retry/resume loops, and delegates status/chunk request construction to `_HTTPClient.newRequest(uri:options:)`.
- `StorageResumePolicy` consults `RequestError._isPermanentIOError` on `RequestError.io` failures so permanent credential and universe domain mismatch errors fail immediately without consuming upload or download resume attempts, while transient token-refresh failures mid-transfer remain resumable.
