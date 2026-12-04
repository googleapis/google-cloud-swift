# Endpoint Resolution and Hostname Rules

## Intent

This design documents all endpoint resolution and hostname classification rules across `GoogleAuth`, `GoogleGax`, `GoogleGaxGRPC`, and `GoogleCloudStorage`. It separates **universe-substituted endpoint templates** from **fixed endpoint URLs** at the type level and simplifies `GoogleAuth` to match sibling Google Cloud authentication libraries.

See [universe_domain.md](universe_domain.md) for overall universe domain resolution precedence, credential mismatch checks, and transport retry/resume semantics.

## Problem

Previously, raw strings such as `"https://storage.googleapis.com"` and `"https://oauth2.googleapis.com/token"` were overloaded to mean two different things:

1. **A default endpoint template** whose `.googleapis.com` suffix should be replaced with the active universe domain.
2. **A fixed URL** supplied by a caller or credential file that must never undergo universe-domain substitution.

Because both concepts flowed through string-based URL and hostname inspection, `GoogleAuth` accumulated a growing list of hostname special cases (`private`, `restricted`, `<psc>.p`, GDU-only `www.googleapis.com`, `.rep.` regional, `{purpose}-` regional, GDU 2-label regional, `<region>-<service>` locational, loopback hosts, and custom proxy heuristics) alongside `Host` header rewrites. Recent issues (#1712, #1713, #1714, #1716) showed how fragile these string heuristics were and how easily they caused regressions or rejected legitimate enterprise hostnames (such as `www.corp.example` or `private.corp.example`).

## Type Model

Endpoint templates and fixed URLs are separated into distinct types across `GoogleAuth` and `GoogleGax`:

### `GoogleAuth`

- **`_EndpointTemplate`** (`@_spi(GoogleCloudInternal)` in `GoogleAuth`): Represents a universe-parameterized Google Cloud service endpoint (`scheme`, single-label `service`, optional `port`, and `path`). Calling `resolveComponents(in:)` or `resolveURL(in:)` combines `service` with `_UniverseDomain` into `<service>.<universeDomain>` and rejects empty, multi-label, malformed, or percent-encoded hostnames.
- **`FixedAuthURL`** (internal to `GoogleAuth`): Wraps a validated fixed `https` URL supplied by a credential file or caller (`token_uri`, `tokenURL`, `service_account_impersonation_url`). Enforces structural invariants only (`https` scheme, non-empty host, no userinfo or fragment, plus non-root path and no query for `service_account_impersonation_url`). Never substitutes universe domains, never classifies hostnames, and never rewrites `Host` headers.
- **`AuthServiceEndpoint`** (internal to `GoogleAuth`): Sum type with `.template(_EndpointTemplate)` and `.fixed(FixedAuthURL)`. Used by `ImpersonatedTokenProvider` to distinguish principal-based templates (dynamically rendered against the active or source credential universe) from fixed JSON `service_account_impersonation_url` endpoints.

### `GoogleGax` / `GoogleGaxGRPC` / `GoogleCloudStorage`

- **`_FixedEndpoint`** (`@_spi(GoogleCloudInternal)` in `GoogleGax`): Represents a validated origin-only endpoint (`http` or `https` scheme, non-empty `host`, empty `path`, `nil` `queryItems`) that never undergoes universe-domain substitution. Used for caller `ClientOptions.endpoint` overrides and fixed non-universe defaults.
- **`_DefaultEndpoint`** (`@_spi(GoogleCloudInternal)` in `GoogleGax`): Sum type separating `.template(_EndpointTemplate)` (convenience `.service(_:scheme:port:)`) from `.fixed(_FixedEndpoint)`.
  - At the string boundary for existing generated clients (`withDefaultEndpoint: String`), `_DefaultEndpoint.parseLegacy(_:allowsBareHost:)` parses a single-label `<service>.googleapis.com` default into `.template` and treats all other defaults (such as Showcase `https://localhost:7469` or test mock origins) as `.fixed`.
- **`_ResolvedEndpoint`** (`@_spi(GoogleCloudInternal)` in `GoogleGax`): Resolves `(endpoint: _FixedEndpoint?, defaultEndpoint: _DefaultEndpoint, universeDomain: _UniverseDomain)` via an explicit four-way `switch`:
  1. `(.template, nil)`: Materializes `<scheme>://<service>.<universeDomain>[:port]` and sets `hostHeader` / `authority` to `<service>.<universeDomain>`.
  2. `(.template, override)`: Connects to `override.baseURL` verbatim and computes `hostHeader` / `authority` via GFE routing rules for `template.service`.
  3. `(.fixed(default), nil)`: Connects to `default.baseURL` verbatim without universe substitution.
  4. `(.fixed, override)`: Connects to `override.baseURL` verbatim and uses `override`'s own `hostHeader` / `authority`.

## Inventory of Endpoint and Hostname Cases

All endpoint patterns across `GoogleAuth` and `GoogleGax` fall into the following cases:

| Case | Example | `GoogleAuth` Behavior | `GoogleGax` / `GoogleGaxGRPC` Behavior |
|---|---|---|---|
| **Default global service endpoint (template)** | `sts` -> `https://sts.<universe>/v1/token`; `storage` -> `https://storage.<universe>` | `_EndpointTemplate` substitutes `<universe>` (`oauth2` fixed to `.default`, `sts` and `iamcredentials` use active/source universe). | `_DefaultEndpoint.template` substitutes `<universe>`; `Host` and `:authority` are `<service>.<universe>`. |
| **Regional endpoint (`.rep.`)** | `https://<service>.<region>.rep.<universe>` | Treated as a fixed `FixedAuthURL`; sent verbatim, no `Host` rewrite. | Fixed override classified as `UniverseHost.regional` (`<region>` must be a valid RFC 1123 DNS label); preserves override host as `Host` / `:authority`. Session URIs on a regional client are pinned to the same origin. |
| **Locational endpoint** | `https://<region>-<service>.<universe>` | Treated as a fixed `FixedAuthURL`; sent verbatim, no `Host` rewrite. | Fixed override classified as `UniverseHost.locational` (`<region>` must be a valid RFC 1123 DNS label); preserves override host as `Host` / `:authority`. Session URIs on a locational client are pinned to the same origin. |
| **VPC Service Controls VIP** | `https://private.<universe>`, `https://restricted.<universe>` | Treated as a fixed `FixedAuthURL`; sent verbatim, no `Host` rewrite (VPC-SC auth traffic normally uses Cloud DNS for `oauth2`/`sts`/`iamcredentials`). | Fixed override classified as `UniverseHost.other` in `<universe>` (or GDU); connects to VIP while setting `Host` / `:authority` to `<service>.<domain>`. Session URIs keep routing via VIP with target service `Host`. |
| **Private Service Connect (PSC)** | `https://<endpoint>.p.<universe>` | Treated as a fixed `FixedAuthURL`; sent verbatim, no `Host` rewrite. | Fixed override classified as `UniverseHost.other` in `<universe>` (or GDU); connects to PSC endpoint while setting `Host` / `:authority` to `<service>.<domain>`. Session URIs keep routing via PSC endpoint with target service `Host`. |
| **Legacy `www.googleapis.com`** | `https://www.googleapis.com/oauth2/v4/token` | Treated as a fixed `FixedAuthURL`; sent verbatim with its own `Host` header. | Fixed override classified as `UniverseHost.other` in GDU; sets `Host` / `:authority` to `<service>.googleapis.com`. Rejected as a session URI host unless `baseURL` itself is `www.googleapis.com`. |
| **Legacy GDU regional / purpose-prefixed `.rep.`** | `https://sts.us-east1.googleapis.com/v1/token`, `https://content-sts.us-central1.rep.<universe>/v1/token` | Treated as a fixed `FixedAuthURL`; works automatically without special-case host parsers. | Not special-cased; treated as `UniverseHost.other` if under `<universe>` / GDU. |
| **Fixed non-universe defaults & emulators** | `https://localhost:7469` (Showcase), `http://localhost:8080`, `http://[::1]:8080` | `MDSAccessTokenProvider` allows `http://` / `https://` via `GCE_METADATA_HOST` (default `http://metadata.google.internal`). Other auth providers require `https` via `FixedAuthURL`. | `_DefaultEndpoint.fixed` or non-universe `_FixedEndpoint` override: never universe-substituted; `Host` is `host`, `:authority` is `host[:port]`. Session URIs require exact origin match. |
| **Custom enterprise proxies** | `https://sts-proxy.corp.example.com/token`, `https://my-proxy.example.com:8443` | Treated as a fixed `FixedAuthURL`; accepted for any valid `https` hostname without false positives. | Non-universe `_FixedEndpoint` override: preserves `host` (`Host`) and `host[:port]` (`:authority`). Session URIs require exact origin match. |
| **Resumable upload session URIs (`resolveRequestURI`)** | Storage `Location` header | Not applicable. | Exact origin match always accepted. From a global `<service>.<universe>` client, follows global/regional/locational `<service>` hosts in the same universe. From a VPC-SC/PSC client, keeps `baseURL` as connection target and sets `Host` to the session URI's target service host. Rejects HTTP downgrades, userinfo, fragments, wrong ports, wrong services, cross-universe hosts, and cross-region redirects on pinned regional clients. |

### Single `UniverseHost` Classifier in `GoogleGax`

All GCP hostname classification in the repository lives in a single private `UniverseHost` enum (`global`, `regional`, `locational`, `other`) inside `_ResolvedEndpoint`:

- Both `originAndHeader` (HTTP `Host` / gRPC `:authority`) and `resolveRequestURI` (session URI validation) share `classifyHost(_:service:in:)`.
- `<region>` labels in `.rep.` and `<region>-<service>` hostnames are validated as non-empty RFC 1123 DNS labels (ASCII alphanumeric and `-`, no leading or trailing `-`), matching `google-cloud-rust`'s `gax-internal/src/host.rs`.
- Universe domain matching preserves AIP-4110 exact case sensitivity on the configured `_UniverseDomain` while normalizing DNS hostnames from URLs.

## Cross-SDK Audit (`GoogleAuth`)

An audit of the four sibling Google Cloud authentication libraries shows uniform behavior for credential-provided URLs:

| Library | `UserCredentials` `token_uri` | `ExternalAccountCredentials` `token_url` | `ImpersonatedCredentials` `impersonation_url` | Hostname Rules / `Host` Rewrites |
|---|---|---|---|---|
| `google-cloud-rust` | Fixed URL string verbatim | Fixed URL string verbatim | Enum `ImpersonationUrlKind::TargetPrincipal` (template) vs `Exact` (fixed verbatim) | None |
| `google-cloud-go` (`auth`) | Fixed URL string verbatim | Substitutes `sts.UNIVERSE_DOMAIN` when empty; fixed URL verbatim when set | Fixed `Options.URL` verbatim (or template from target principal) | None |
| `google-auth-library-java` | Fixed `URI` verbatim | Substitutes `sts.{UNIVERSE_DOMAIN}` when null; validates `https` + non-null host only | Fixed `iamEndpointOverride` verbatim (validates `https` + host in external account) | None |
| `google-auth-library-python` | Fixed URL string verbatim | Substitutes `{universe_domain}` only for literal template; fixed URL verbatim otherwise | Fixed `iam_endpoint_override` verbatim; template otherwise | None |

Accordingly, `GoogleAuth` removes all hostname-pattern classification and `Host` header rewriting while retaining:

1. **Structural HTTPS validation** (`FixedAuthURL`) to catch malformed URLs, accidental plaintext `http://` credential transmission, embedded userinfo, and fragments.
2. **Explicit `universe_domain` consistency checks** in `ImpersonatedServiceAccountParser` (rejecting conflicts between ADC overrides, outer JSON `"universe_domain"`, and `source_credentials["universe_domain"]`), in `ImpersonatedTokenProvider` (`sourceCredentials.validateUniverseDomain(_:)` prior to attaching source tokens), and in client transports (`credentials._validateUniverseDomain(endpoint.universeDomain)`).

As documented by `google-auth-library-java` and `google-auth-library-python`, applications that load credential JSON from untrusted third-party sources must validate those configurations before passing them to any auth library (see [Externally-sourced credentials](https://cloud.google.com/docs/authentication/external/externally-sourced-credentials)).

## Migration Path for Generated Clients

Hand-written `StorageClient` directly passes `_DefaultEndpoint.service("storage")` to `_ResolvedEndpoint.resolve`. Existing generated clients under `generated/` continue passing `withDefaultEndpoint: "https://<service>.googleapis.com"` (or `"https://localhost:7469"` for Showcase) through `_HTTPClient` and `_GRPCClient` convenience initializers backed by `_DefaultEndpoint.parseLegacy(_:allowsBareHost:)`.

In a follow-up `librarian` generator change, generated transport files can emit `defaultEndpoint: .service("<service>")` (and `.fixed(...)` for non-universe defaults like Showcase), allowing `parseLegacy` and the string-default overloads to be retired once all generated libraries are regenerated.
