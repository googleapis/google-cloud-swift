# Endpoint Resolution and Hostname Rules

## Intent

This design documents all endpoint resolution and hostname classification rules across `GoogleAuth`, `GoogleGax` (shared HTTP transport runtime), `GoogleGaxGRPC` (shared gRPC transport runtime), and `GoogleCloudStorage`. A **universe domain** identifies the Google Cloud deployment environment—either the Google Default Universe (**GDU**, `"googleapis.com"`) or a GCD (Google Cloud Dedicated, formerly TPC: Trusted Partner Cloud) / Sovereign Cloud domain such as `"apis-tpclp.goog"`. This design separates **universe-substituted service templates** from **fixed endpoint URLs** at the type level and simplifies `GoogleAuth` to match sibling Google Cloud authentication libraries.

See [universe_domain.md](universe_domain.md) for overall universe domain resolution precedence, credential mismatch checks, and transport retry/resume semantics.

## Problem

Previously, raw strings such as `"https://storage.googleapis.com"` and `"https://oauth2.googleapis.com/token"` were overloaded to mean two different things:

1. **A default endpoint template** whose `.googleapis.com` suffix should be replaced with the active universe domain.
2. **A fixed URL** supplied by a caller or credential file that must never undergo universe-domain substitution.

Because both concepts flowed through string-based URL and hostname inspection, `GoogleAuth` accumulated a growing list of hostname special cases—VPC Service Controls (**VPC-SC**) `private`/`restricted` virtual IPs (**VIPs**), Private Service Connect (**PSC**) `<endpoint>.p` hosts, GDU-only `www.googleapis.com`, Regional Endpoint (`.rep.`) hosts, purpose-prefixed regional hosts (such as `content-`-prefixed upload/download hosts), legacy 2-label GDU regional hosts, `<region>-<service>` locational hosts, loopback hosts, and custom proxy heuristics—alongside `Host` header rewrites. Recent bugs ([#1712](https://github.com/googleapis/google-cloud-swift/issues/1712), [#1713](https://github.com/googleapis/google-cloud-swift/issues/1713), [#1714](https://github.com/googleapis/google-cloud-swift/issues/1714), [#1716](https://github.com/googleapis/google-cloud-swift/issues/1716)) showed how fragile these string heuristics were and how easily they caused regressions or rejected legitimate enterprise hostnames (such as `www.corp.example` or `private.corp.example`).

## Overview: How the Types Interact

Two Google Cloud networking mechanics drive the extra logic in `GoogleGax` compared to `GoogleAuth`:

- **Shared gateway `Host` / `:authority` routing**: VPC-SC VIPs (`private.<universe>`, `restricted.<universe>`), `www.<universe>`, and PSC endpoints (`<endpoint>.p.<universe>`) front all Google APIs at Google Front End (**GFE**), which routes incoming requests to the target API backend using the HTTP `Host` header or HTTP/2 `:authority` pseudo-header. `GoogleGax` therefore rewrites `Host` and `:authority` to `<service>.<universe>` strictly for those four explicit shared-gateway patterns within the active `<universe>` (never falling back to `googleapis.com`, and rejecting GDU-only PGA VIPs `private.googleapis.com` / `restricted.googleapis.com` when `universeDomain != "googleapis.com"`), while preserving regional, locational, `content-*` media, and non-universe custom hosts verbatim. `GoogleAuth` does not rewrite `Host` (VPC-SC/PSC auth traffic uses Cloud DNS or service-specific PSC hostnames).
- **Resumable-upload session URIs (`resolveRequestURI`)**: Cloud Storage resumable uploads return an absolute HTTP `Location` URL for subsequent authenticated status and chunk requests. `_ResolvedEndpoint.resolveRequestURI(_:)` validates those URIs before attaching credentials to prevent Bearer token exfiltration, `https` to `http` downgrades, cross-universe leaks, or escaping a pinned regional, VIP, or PSC route.

The design splits endpoint handling into three layers so that only a single SPI value type (`_UniverseDomain`) crosses from `GoogleAuth` into `GoogleGax`. `AuthServiceEndpoint` and `_ServiceEndpoint` are intentionally distinct because auth endpoints carry full `https` URLs (paths and queries) with no hostname classification, whereas API client endpoints are `http`/`https` service targets (plus optional REST base path prefixes on fixed overrides) with GFE routing and session-URI policies (see [Alternatives Considered](#alternatives-considered)):

1. **Shared primitive (`GoogleAuth._UniverseDomain`)**: Represents *where* requests run (`"googleapis.com"`, `"apis-tpclp.goog"`). It handles config/environment precedence (`internal` `resolveAuth(configured:fallback:)` and `@_spi` `resolveClient(configured:environment:)`; see [Alternatives Considered](#alternatives-considered)) and exact case-sensitive equality, with no `Foundation` types on the SPI boundary (avoiding `public import Foundation` under Swift 6 `InternalImportsByDefault` and keeping `URL`/`URLComponents` parsing encapsulated inside each module).
2. **Auth endpoints (`GoogleAuth`)**: Credential providers use `AuthServiceEndpoint` separating `.service(String, path: String)` from `.fixed(...)` (validated `https` URLs stored verbatim with no hostname rules or `Host` rewrites), materializing URLs through a single `resolve(universeDomain:)` method. `UserCredentials` (GDU-only) resolves `nonEmpty(token_uri) ?? "https://oauth2.googleapis.com/token"` via `.fixed(...)` at initialization, `ExternalAccountCredentials` stores `AuthServiceEndpoint` and resolves eagerly at initialization, while `ImpersonatedCredentials` eagerly validates any explicit `universeDomain` or fixed `impersonationURLString` at initialization and `ImpersonatedTokenProvider` resolves dynamically when delegating to `sourceCredentials.universeDomain()`.
3. **Client transport endpoints (`GoogleGax`)**: Service clients supply a typed `_ServiceEndpoint` (`.service("storage")` or `.fixed(...)`, with `parseLegacy` bridging existing generated string defaults inside `_HTTPClient` and `_GRPCClient`) plus an optional `ClientOptions.endpoint` override parsed into `FixedEndpoint`. `_ServiceEndpoint.resolve(universeDomain:endpoint:transport:)` combines `(kind, override, universeDomain)` in a single pass—validating RFC 1123 DNS labels for unoverridden service defaults and classifying overrides via `UniverseHost`—to precompute `baseURL`, `host`, `authority` (used for both HTTP `Host` and gRPC `:authority`), and `RoutingMode` on `_ResolvedEndpoint`. Transports (`_HTTPClient`, `_GRPCClient`) then use those fields directly, and resumable-upload session URIs (`resolveRequestURI(_:)`, internal to `GoogleGax`) switch directly on `RoutingMode`.

## Examples: Constructing URLs and Configuring Endpoints

This design introduces **no new application-facing public types**—end users continue configuring endpoints and universe domains through `ClientOptions` (`endpoint`, `universeDomain`) and existing `GoogleAuth` configs (`ExternalAccountConfig.tokenURL`, `universeDomain`). Across packages, only three endpoint/universe types (`_UniverseDomain`, `_ServiceEndpoint`, and `_ResolvedEndpoint`)—plus `_universeDomain()` and `_validateUniverseDomain(_:)` on `Credentials`—are exported via `@_spi(GoogleCloudInternal)`, and none of them expose `Foundation` types (`URL`, `URLComponents`) on the SPI boundary.

### Resolving a `_UniverseDomain`

`_UniverseDomain` is non-failable at construction time (malformed values fail lazily when resolving a service endpoint) and provides symmetric precedence helpers (`@_spi` `resolveClient` for transports and `internal` `resolveAuth` for credential providers):

```swift
// Client transports: explicit option -> GOOGLE_CLOUD_UNIVERSE_DOMAIN -> "googleapis.com"
let clientUniverse = _UniverseDomain.resolveClient(configured: options.universeDomain)
// e.g. _UniverseDomain("apis-tpclp.goog")

// Credential providers never consult GOOGLE_CLOUD_UNIVERSE_DOMAIN; they resolve only from
// credential config / JSON fields (falling back to "googleapis.com"):
let authUniverse = _UniverseDomain.resolveAuth(
  configured: config.universeDomain,
  fallback: key.universeDomain
)
```

### Configuring an Auth Endpoint (`GoogleAuth`)

Credential providers represent their endpoint with `AuthServiceEndpoint` and materialize a `URL` via `.resolve(universeDomain:)`. Fixed URLs are validated structurally (`https`, no userinfo/fragment/percent-encoded host) and sent verbatim without universe substitution or `Host` rewriting:

```swift
// Default Security Token Service (STS) endpoint (substitutes the credential's universe domain):
let defaultSTS = AuthServiceEndpoint.service("sts", path: "/v1/token")
let stsURL = try defaultSTS.resolve(universeDomain: authUniverse)
// -> URL("https://sts.apis-tpclp.goog/v1/token")

// Explicit override (e.g. ExternalAccountConfig.tokenURL or UserAccountData.tokenUri):
let customSTS = try AuthServiceEndpoint.fixed(
  "https://sts-proxy.corp.example.com/v1/token",
  settingName: "tokenURL"
)
let proxyURL = try customSTS.resolve(universeDomain: authUniverse)
// -> URL("https://sts-proxy.corp.example.com/v1/token")

// Dynamic resolution in ImpersonatedTokenProvider (resolves against source credentials):
let iam = AuthServiceEndpoint.service(
  "iamcredentials",
  path: "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
)
// `CredentialsProvider` is GoogleAuth's internal protocol (returning `_UniverseDomain`);
// public `Credentials` exposes `universeDomain() -> String` and `@_spi` `_universeDomain() -> _UniverseDomain`.
let sourceUniverse = try await sourceCredentials.universeDomain()
let iamURL = try iam.resolve(universeDomain: sourceUniverse)
```

### Configuring a Client Endpoint (`GoogleGax` / `GoogleGaxGRPC`)

Service clients declare either a non-throwing universe-parameterized `.service("<name>")` template (validated lazily in `.resolve(...)`) or an eagerly validated, throwing `.fixed(_:)` origin, then resolve it via `.resolve(universeDomain:endpoint:transport:)` into a `_ResolvedEndpoint` (throwing `ClientError.invalidEndpoint` on invalid input). HTTP clients (`transport: .http`, the default) require an explicit `http://` or `https://` scheme and preserve validated non-root base paths, while gRPC clients (`transport: .grpc`) also accept bare `host[:port]` strings defaulting to `https` and reject non-root base paths:

```swift
var options = ClientOptions()
options.universeDomain = "apis-tpclp.goog"
let clientUniverse = _UniverseDomain.resolveClient(configured: options.universeDomain)

// 1. Default global service endpoint (e.g. StorageClient resolving before building its pool):
let resolved = try _ServiceEndpoint.service("storage").resolve(
  universeDomain: clientUniverse,
  endpoint: options.endpoint
)
// host: "storage.apis-tpclp.goog", port: 443, isSecure: true
// authority: "storage.apis-tpclp.goog" (used for HTTP Host and gRPC :authority)

// 2. Shared VPC-SC gateway override on the same service:
let vip = try _ServiceEndpoint.service("storage").resolve(
  universeDomain: clientUniverse,
  endpoint: "https://private.apis-tpclp.goog"
)
// Connects to host "private.apis-tpclp.goog" while rewriting:
// authority: "storage.apis-tpclp.goog"

// 3. Fixed non-universe default (e.g. local emulator or gapic-showcase; never substituted):
// `.fixed(...)` validates eagerly and throws `ClientError.invalidEndpoint` if malformed.
let fixedDefault = try _ServiceEndpoint.fixed("http://[::1]:8080")
let emulator = try fixedDefault.resolve(universeDomain: clientUniverse)
// host: "::1" (unbracketed for sockets), port: 8080, isSecure: false
// authority: "[::1]:8080"

// 4. Transport initialization:
let httpClient = try _HTTPClient(from: options, defaultEndpoint: .service("secretmanager"))
let grpcClient = try _GRPCClient(from: options, defaultEndpoint: .service("storage"))

// Existing generated clients continue passing `withDefaultEndpoint: "https://..."`,
// which `_HTTPClient` and `_GRPCClient` adapt via `_ServiceEndpoint.parseLegacy(_:transport:)`.
```

## Internal Types and Resolution Rules

Validation wrappers and routing state remain `internal` to their owning package so invariants cannot be bypassed across module boundaries:

### `GoogleAuth`

- **`AuthServiceEndpoint`** (internal): Opaque struct (backed by a `private enum Kind`) with `.service(_:path:)`, throwing `.fixed(_:settingName:requireNonRootPath:allowQuery:)`, and `resolve(universeDomain:)`. Used by `ExternalAccountCredentials` and `ImpersonatedTokenProvider` to separate universe-parameterized default endpoints (`sts`, `iamcredentials`, validating RFC 1123 DNS labels while preserving case sensitivity on `universeDomain`) from validated fixed override URLs (`tokenURL`, `service_account_impersonation_url`), and by GDU-only `UserCredentials` via `.fixed(...)` to validate `token_uri` (defaulting to `https://oauth2.googleapis.com/token`). `.fixed(...)` performs structural `URLComponents` checks only (`https` scheme, non-empty host without percent-encoding, no empty IPv6 brackets `[]`, no userinfo or fragment, plus non-root path and no query for `service_account_impersonation_url`), throwing `CredentialsError.parseError` on failure and never substituting universe domains, classifying hostnames, or rewriting `Host` headers.

### `GoogleGax`

- **`FixedEndpoint`** (internal): Represents a validated fixed endpoint that never undergoes universe-domain substitution. Rejects empty strings, leading `/` without a scheme, non-`http`/`https` schemes, `userinfo`, `fragment`, percent-encoded hosts, empty IPv6 brackets `[]`, invalid bracketed hosts or zone IDs (validating RFC 4291 IPv6 literals via `NIOCore.SocketAddress`), and base paths with `.`/`..` dot-segments or invalid UTF-8 percent-escapes; clears `queryItems` to `nil` while preserving any non-root `percentEncodedPath` base prefix with trailing slashes stripped (so `"/"` normalizes to `""`, `"https://proxy.example.com:8443/prefix/"` normalizes to `"/prefix"` for REST path joining in `_HTTPClient`, and non-root base paths are rejected with `ClientError.invalidEndpoint` under `.grpc` to prevent silent misconfiguration); and normalizes the target hostname (and IPv6 hex digits) to ASCII lowercase per RFC 3986, separating unbracketed `host` (for socket/DNS resolvers) from RFC 3986 `uriHost` (bracketed for IPv6, used in `authority`). Used internally for caller `ClientOptions.endpoint` overrides and fixed non-universe defaults.
- **`_ServiceEndpoint.Kind`** (private): Enum separating `.service(String)` (`https://<service>.<universeDomain>` on port 443) from validated `.fixed(FixedEndpoint)`.
- **`_ResolvedEndpoint.baseURL` and `resolveRequestURI(_:)`** (internal): Keep `URLComponents` handling inside `GoogleGax` for `_HTTPClient` request construction and resumable-upload session-URI validation.
- **`_ResolvedEndpoint.RoutingMode`** (internal): Enum (`.exactOriginOnly`, `.globalService(String)`, `.sharedGateway(String)`, where the associated `String` is the target `service` name) precomputed in a single pass during `_ServiceEndpoint.resolve` (after rejecting an empty or whitespace-only `universeDomain.rawValue`—including explicit empty/whitespace `ClientOptions.universeDomain`—and rejecting GDU PGA VIPs `private.googleapis.com` / `restricted.googleapis.com` under non-GDU `universeDomain` upfront) via a 3-case `switch` over `(kind, parsedOverride)` (combining overridden and unoverridden `.fixed` cases):
  1. `(.service, nil)`: Validates `service` and `universeDomain` as RFC 1123 DNS labels (preserving case sensitivity on `universeDomain`), materializes `https://<service>.<universeDomain>`, sets `authority` to `<service>.<universeDomain>`, and sets `routingMode` to `.globalService(service)`.
  2. `(.service, override)`: Validates `service` as an RFC 1123 DNS label, connects to `override.baseURL` verbatim, and computes `authority` and `routingMode` in one pass via `resolveOverride` (strictly within `universeDomain`, pinning non-default-port global overrides, overrides with a non-root base path prefix, and unrecognized hosts to `.exactOriginOnly`).
  3. `(.fixed(fixedDefault), override)`: Connects to `(override ?? fixedDefault).baseURL` verbatim without universe substitution (`routingMode == .exactOriginOnly`), using the target's `uriHost[:port]` (including `:port` only when non-default for the scheme) for `authority`.
- **`Host` and `:authority` port formatting**: `_ResolvedEndpoint.authority` (used for both HTTP `Host` and gRPC `:authority`) includes `:port` whenever an explicit non-default port is configured on non-gateway endpoints (custom proxies, emulators, fixed defaults, and non-default-port global, regional, or locational overrides), omits scheme-default ports (`:443` for `https`, `:80` for `http`) per RFC 9110 §7.2 / RFC 9113 §8.3.1, and uses bare `<service>.<universeDomain>` on shared gateways (`private.`, `restricted.`, `www.`, `<endpoint>.p.`).

## Inventory of Endpoint and Hostname Cases

All endpoint patterns across `GoogleAuth` and `GoogleGax` fall into the following cases:

| Case | Example | `GoogleAuth` Behavior | `GoogleGax` / `GoogleGaxGRPC` Behavior |
|---|---|---|---|
| **Default global service endpoint (template)** | `sts` -> `https://sts.<universe>/v1/token`; `storage` -> `https://storage.<universe>` | `AuthServiceEndpoint.service(...).resolve(universeDomain:)` substitutes `<universe>` for `sts` and `iamcredentials` (`UserCredentials` is GDU-only and uses fixed `https://oauth2.googleapis.com/token` when `token_uri` is omitted). | `_ServiceEndpoint.service(...).resolve(universeDomain:)` substitutes `<universe>` after RFC 1123 DNS-label validation; `Host` and `:authority` are `<service>.<universe>`. |
| **Explicit global service override** | `https://<service>.<universe>[:port]`, `https://<service>.googleapis.com` | Treated as `AuthServiceEndpoint.fixed(...)`; sent verbatim, no `Host` rewrite. | Same-universe override classified as `UniverseHost.global`; default port with no base path prefix sets `Host` and `:authority` to `<service>.<universe>` with `.globalService`, while a non-default port or non-root base path prefix pins to `.exactOriginOnly` (preserving `:port` when non-default). Explicit cross-universe overrides (e.g., `https://<service>.googleapis.com` on a custom-universe client) keep their own `uriHost[:port]` (omitting default ports) and `.exactOriginOnly`. |
| **Regional / Multi-regional endpoint (`.rep.`)** | `https://<service>.<region>.rep.<universe>`, `https://<service>.eu.rep.<universe>` | Treated as `AuthServiceEndpoint.fixed(...)`; sent verbatim, no `Host` rewrite. | Same-universe override classified as `UniverseHost.regional` (`<region>` / SMMR geo code must be a valid 1–63 byte RFC 1123 DNS label); preserves override `uriHost[:port]` (omitting default ports) as `Host` and `:authority`. Session URIs on a regional client are pinned to the same origin. |
| **Locational endpoint** | `https://<region>-<service>.<universe>` | Treated as `AuthServiceEndpoint.fixed(...)`; sent verbatim, no `Host` rewrite. | Same-universe override classified as `UniverseHost.locational` (`<region>` must be a valid 1–63 byte RFC 1123 DNS label); preserves override `uriHost[:port]` (omitting default ports) as `Host` and `:authority`. Session URIs on a locational client are pinned to the same origin. |
| **VPC Service Controls VIP** | `https://private.<universe>`, `https://restricted.<universe>` | Treated as `AuthServiceEndpoint.fixed(...)`; sent verbatim, no `Host` rewrite (VPC-SC auth traffic normally uses Cloud DNS for `oauth2`/`sts`/`iamcredentials`). | Same-universe override classified as `UniverseHost.sharedGateway`; connects to VIP while setting `Host` / `:authority` to `<service>.<universe>` and `.sharedGateway` (or `.exactOriginOnly` when a non-root base path prefix is configured). GDU-only VIPs (`private.googleapis.com`, `restricted.googleapis.com`) are rejected with `ClientError.invalidEndpoint` when `universeDomain != "googleapis.com"`. |
| **Private Service Connect (PSC)** | `https://<endpoint>.p.<universe>` | Treated as `AuthServiceEndpoint.fixed(...)`; sent verbatim, no `Host` rewrite. | Same-universe override (`<endpoint>` valid 1–63 byte RFC 1123 label) classified as `UniverseHost.sharedGateway`; connects to PSC endpoint while setting `Host` / `:authority` to `<service>.<universe>` and `.sharedGateway` (or `.exactOriginOnly` when a non-root base path prefix is configured). PSC-REP hosts (`<service>.<region>.p.rep.<universe>`) are not shared gateways and stay verbatim (`.exactOriginOnly`). |
| **Legacy `www.<universe>`** | `https://www.googleapis.com/oauth2/v4/token` | Treated as `AuthServiceEndpoint.fixed(...)`; sent verbatim with its own `Host` header. | Same-universe override classified as `UniverseHost.sharedGateway`; sets `Host` / `:authority` to `<service>.<universe>` (pinning to `.exactOriginOnly` when a non-root base path prefix is configured). Rejected as a session URI host unless `baseURL` itself is `www.<universe>`. |
| **Legacy GDU regional / purpose-prefixed `.rep.`** | `https://sts.us-east1.googleapis.com/v1/token`, `https://content-sts.us-central1.rep.<universe>/v1/token` | Treated as `AuthServiceEndpoint.fixed(...)`; works automatically without special-case host parsers. | Not classified as a shared gateway; preserves its own `uriHost[:port]` (omitting default ports) as `Host` and `:authority`, preserves any non-root REST base path prefix, and pins session URIs to `.exactOriginOnly`. |
| **Fixed non-universe defaults & emulators** | `https://localhost:7469` (`gapic-showcase` conformance server), `http://localhost:8080`, `http://[::1]:8080` | Compute Engine Metadata Server (`MDSAccessTokenProvider`) allows `http://` / `https://` via `GCE_METADATA_HOST` (Google Compute Engine metadata host; default `http://metadata.google.internal`). Other auth providers require `https` via `AuthServiceEndpoint.fixed(...)`. | `_ServiceEndpoint.fixed` or non-universe `FixedEndpoint` override: never universe-substituted; `host` is unbracketed (`::1`), and both `Host` and `:authority` are `uriHost[:port]` (`[::1]:8080`, omitting scheme-default ports). Session URIs require exact origin match (`.exactOriginOnly`). |
| **Custom enterprise proxies** | `https://sts-proxy.corp.example.com/token`, `https://my-proxy.example.com:8443/prefix` | Treated as `AuthServiceEndpoint.fixed(...)`; accepted for any valid `https` hostname without false positives. | Non-universe `FixedEndpoint` override: both `Host` and `:authority` are `uriHost[:port]` (omitting scheme-default ports). Under HTTP, REST requests prepend any non-root base path prefix (e.g., `/prefix`) normalizing `/` boundaries, and session URIs must match the origin and base path prefix without dot-segment traversal (`.exactOriginOnly`). Under gRPC, non-root base path prefixes are rejected with `ClientError.invalidEndpoint` (trailing `"/"` normalizes to `""`). |
| **Resumable upload session URIs (`resolveRequestURI`)** | Storage `Location` header | Not applicable. | Switches directly on precomputed `RoutingMode`: exact origin match always accepted (and must stay within any configured non-root base path prefix without `.` or `..` dot-segment traversal); `.globalService` follows global/regional/locational `<service>` hosts in the same universe; `.sharedGateway` keeps `baseURL` as connection target and sets `Host` to the session URI's validated global/regional/locational host (or `<service>.<universe>` on an exact-origin match to `baseURL`); `.exactOriginOnly` rejects any differing origin. Rejects scheme mismatches (including `https`-to-`http` downgrades), userinfo, fragments, wrong ports, wrong services, cross-universe hosts, base-path escapes, and cross-region redirects on pinned regional clients. |

### Single `UniverseHost` Classifier in `GoogleGax`

All GCP hostname classification in the repository lives in a single private `UniverseHost` enum (`global`, `regional`, `locational`, `sharedGateway`) inside `_ResolvedEndpoint`:

- `resolveOverride` classifies an override hostname once (strictly within the active `universeDomain`, never falling back to `googleapis.com`) to derive `authority` and `RoutingMode`, while `resolveRequestURI` classifies incoming session URIs against the precomputed `RoutingMode` without re-parsing `baseURL.host`.
- Only explicit shared-gateway patterns (`private.<universe>`, `restricted.<universe>`, `www.<universe>`, and `<endpoint>.p.<universe>`) classify as `.sharedGateway`; unrecognized hosts under `<universe>` (such as `content-<service>.<region>.rep.<universe>` or `<service>.<region>.p.rep.<universe>`) return `nil`, preserving their own `Host` / `:authority` and pinning session URIs to `.exactOriginOnly`.
- `<region>` labels in `.rep.` and `<region>-<service>` hostnames (and `<endpoint>` labels in `.p.`) are validated as non-empty 1–63 byte RFC 1123 DNS labels (ASCII alphanumeric and `-`, no leading or trailing `-`).
- Universe domain matching compares DNS hostnames case-insensitively against `".\(universeDomain.lowercased())"` per RFC 3986, while preserving `universeDomain.rawValue` verbatim in generated `Host` and `:authority` headers (and keeping exact case-sensitive equality on `_UniverseDomain`).

## Cross-SDK Audit (`GoogleAuth`)

An audit of the four sibling Google Cloud authentication libraries shows uniform behavior for credential-provided URLs:

| Library | `UserCredentials` `token_uri` | `ExternalAccountCredentials` `token_url` | `ImpersonatedCredentials` `impersonation_url` | Hostname Rules / `Host` Rewrites |
|---|---|---|---|---|
| `google-cloud-rust` | Fixed URL string verbatim | Fixed URL string verbatim | Enum `ImpersonationUrlKind::TargetPrincipal` (template) vs `Exact` (fixed verbatim) | None |
| `google-cloud-go` (`auth`) | Fixed URL string verbatim | Substitutes `sts.UNIVERSE_DOMAIN` when empty; fixed URL verbatim when set | Fixed `Options.URL` verbatim (or template from target principal) | None |
| `google-auth-library-java` | Fixed `URI` verbatim | Substitutes `sts.{UNIVERSE_DOMAIN}` when null; validates `https` + non-null host only | Fixed `iamEndpointOverride` verbatim (validates `https` + host in external account) | None |
| `google-auth-library-python` | Fixed URL string verbatim | Substitutes `{universe_domain}` only for literal template; fixed URL verbatim otherwise | Fixed `iam_endpoint_override` verbatim; template otherwise | None |

Accordingly, `GoogleAuth` removes all hostname-pattern classification and `Host` header rewriting while retaining:

1. **Structural HTTPS validation** (`AuthServiceEndpoint.fixed(...)`) to catch malformed URLs, accidental plaintext `http://` credential transmission, embedded userinfo, and fragments.
2. **Explicit `universe_domain` consistency checks** in `ImpersonatedServiceAccountParser` (rejecting explicit conflicts between Application Default Credentials (**ADC**) overrides, outer JSON `"universe_domain"`, and `source_credentials["universe_domain"]`), in `ImpersonatedTokenProvider` (`sourceCredentials.validateUniverseDomain(_:)` prior to attaching source tokens when an explicit `universeDomain` override is configured), and in client transports (`credentials._validateUniverseDomain(endpoint.universeDomain)`).

As documented by `google-auth-library-java` and `google-auth-library-python`, applications that load credential JSON from untrusted third-party sources must validate those configurations before passing them to any auth library (see [Externally-sourced credentials](https://cloud.google.com/docs/authentication/external/externally-sourced-credentials)).

## Migration Path for Generated Clients

Hand-written `StorageClient` resolves its endpoint directly via `_ServiceEndpoint.service("storage").resolve(universeDomain:endpoint:)` before building its load-balanced connection pool, then passes `_ResolvedEndpoint` to `_HTTPClient(_:endpoint:...)`. Existing generated clients under `generated/` continue passing `withDefaultEndpoint: "https://<service>.googleapis.com"` (or `"https://localhost:7469"` for `gapic-showcase`) through `_HTTPClient` and `_GRPCClient` convenience initializers backed by `_ServiceEndpoint.parseLegacy(_:transport:)` (which maps single-label `https://<service>.googleapis.com` defaults on port 443 to `.service(<service>)` and all other valid origins to `.fixed(...)`).

Upstream API definitions only supply the full default host (Protobuf `google.api.default_host`, Discovery `rootUrl`, or OpenAPI `servers[].url`), not a separate service-name stub. In a follow-up `librarian` (SDK code generator) change, the generator—which already strips `.googleapis.com` from `service.DefaultHost` for logging metadata—can perform the `.service` vs. `.fixed` classification once at code-generation time: emitting `defaultEndpoint: .service("<service>")` when `service.DefaultHost` matches `<single-label>.googleapis.com` and `defaultEndpoint: try .fixed("https://<DefaultHost>")` otherwise (such as `gapic-showcase`'s `localhost:7469`). Once all generated libraries are regenerated, `parseLegacy` and the string-default overloads can be retired.

### Future Extension: Regional Endpoint Templates

Today, callers target Regional / Multi-Regional Endpoints (`.rep.`) via a full `ClientOptions.endpoint` string, which is treated as a fixed override and therefore does not participate in `universeDomain` substitution. Because `_ServiceEndpoint` is an opaque struct wrapping a `private enum Kind`, supporting first-class regional endpoints in a follow-up is additive: `_ServiceEndpoint` can add a `.regional` case (and a future `ClientOptions` region/location override can resolve to `https://<service>.<region>.rep.<universeDomain>` after RFC 1123 DNS-label validation, with explicit `ClientOptions.endpoint` continuing to take precedence) while reusing the existing regional `Host`/`:authority` and `.exactOriginOnly` session-URI rules. Adding the public `ClientOptions` field is intentionally deferred to a separate API design change so naming, opt-in semantics, and interaction with locational endpoints can be reviewed independently.

## Alternatives Considered

### Dedicated Core Package for Universe Domain and Endpoint Logic

We considered extracting universe domain and endpoint resolution into a new shared core package below both `GoogleAuth` and `GoogleGax`, rather than keeping `_UniverseDomain` in `GoogleAuth` and client transport routing in `GoogleGax`. We chose not to introduce a new package for now:

- **Small truly shared surface**: Only `_UniverseDomain` is shared across both modules (~90 lines). The remaining logic is domain-specific: `GoogleAuth` only needs `AuthServiceEndpoint` (`https`-only structural checks throwing `CredentialsError.parseError`), while `GoogleGax` owns GFE HTTP `Host` / gRPC `:authority` derivation, VPC-SC/PSC and regional/locational routing, session-URI validation (`resolveRequestURI`), and `ClientError` / `RequestError`. Moving transport routing below `GoogleAuth` would either leak transport concepts downward or require extra error-translation layers.
- **Split-repo and SwiftPM `@_spi` overhead**: Each package under `pkgs/` is published as an independently versioned split repository (`googleapis/swift-google-*`). Adding a new package introduces another release-ordering tier (`core` -> `auth` -> `gax` -> `gax-grpc` -> client packages), adds a transitive dependency for standalone `GoogleAuth` consumers, and creates an extra cross-package `@_spi(GoogleCloudInternal)` boundary that complicates SemVer evolution post-1.0. Because `GoogleGax` already depends on `GoogleAuth`, keeping `_UniverseDomain` in `GoogleAuth` adds no new packages to the dependency graph.
- **Alignment with sibling SDKs**: `google-cloud-rust`, `google-cloud-go`, `google-auth-library-java`, and `google-auth-library-python` all keep authentication packages standalone and keep GFE/VPC-SC/PSC endpoint routing in their transport/GAX layer.

**When to revisit**: Extracting a shared core/runtime package would become worthwhile if `GoogleAuth` and `GoogleGax` later consolidate heavier duplicated runtime infrastructure (such as their separate `AsyncHTTPClient`/NIO HTTP wrappers and retry/backoff engines). Even without a new package, `_UniverseDomain.resolveClient(configured:environment:)` can be moved to an extension in `GoogleGax` if we want `GoogleAuth` to stay strictly free of client-side `GOOGLE_CLOUD_UNIVERSE_DOMAIN` resolution logic.
