# Endpoint Resolution and Hostname Rules

## Intent

This design defines endpoint resolution and hostname classification across `GoogleAuth`, `GoogleGax` (HTTP), `GoogleGaxGRPC` (gRPC), and `GoogleCloudStorage`. It separates **universe-substituted service templates** from **fixed endpoint URLs** at the type level and keeps `GoogleAuth` free of hostname heuristics, matching sibling Google Cloud authentication libraries.

See [universe_domain.md](universe_domain.md) for universe-domain resolution precedence, credential mismatch checks, and retry/resume semantics.

## Problem

Previously, raw strings such as `"https://storage.googleapis.com"` and `"https://oauth2.googleapis.com/token"` were overloaded to mean two different things:

1. A **default endpoint template** whose `.googleapis.com` suffix should be replaced with the active universe domain.
1. A **fixed URL** supplied by a caller or credential file that must never undergo universe-domain substitution.

Passing both concepts through string-based hostname inspection caused `GoogleAuth` to accumulate fragile special cases (VPC-SC VIPs, Private Service Connect, regional endpoints, `www.googleapis.com`, custom proxies) and `Host` header rewrites. Several bugs ([#1712](https://github.com/googleapis/google-cloud-swift/issues/1712), [#1713](https://github.com/googleapis/google-cloud-swift/issues/1713), [#1714](https://github.com/googleapis/google-cloud-swift/issues/1714), [#1716](https://github.com/googleapis/google-cloud-swift/issues/1716)) showed how easily those heuristics caused regressions or rejected legitimate enterprise hostnames such as `www.corp.example` or `private.corp.example`.

## Architectural Split

Two Google Cloud networking requirements drive extra routing logic in client transports (`GoogleGax` / `GoogleGaxGRPC`) that authentication (`GoogleAuth`) does not need:

- **Shared gateway `Host` / `:authority` routing**: VPC Service Controls (VPC-SC) VIPs (`private.<universe>`, `restricted.<universe>`), `www.<universe>`, and Private Service Connect (PSC) endpoints (`<endpoint>.p.<universe>`) front all Google APIs at Google Front End (GFE), which routes requests using the HTTP `Host` header or HTTP/2 `:authority` pseudo-header. Client transports therefore rewrite `Host`/`:authority` to `<service>.<universe>` strictly for those four explicit shared-gateway patterns within the active universe, while preserving regional, locational, and custom hosts verbatim. GDU-only VIPs (`private.googleapis.com`, `restricted.googleapis.com`) are rejected when targeting a non-default universe. `GoogleAuth` never rewrites `Host` (VPC-SC/PSC auth traffic uses Cloud DNS or service-specific hostnames).
- **Resumable-upload session URIs**: Cloud Storage resumable uploads return an absolute HTTP `Location` URL for subsequent authenticated requests. Before attaching credentials, `GoogleGax` validates session URIs against the client's resolved routing policy to prevent token exfiltration, `https`→`http` downgrades, cross-universe leaks, base-path escapes, or breaking out of a pinned regional, gateway, or custom origin.

To keep module boundaries minimal, only the universe-domain value crosses from `GoogleAuth` into `GoogleGax` (with no `Foundation` URL types on the cross-package SPI boundary):

1. **`GoogleAuth`** separates default universe-parameterized auth templates (STS and IAM Credentials) from fixed override URLs. Fixed URLs receive structural `https` validation only (except Compute Engine Metadata Server, which permits `http`) and are used verbatim with no universe substitution, hostname classification, or `Host` rewriting.
1. **`GoogleGax` / `GoogleGaxGRPC`** resolve `(default endpoint, optional caller override, universe domain, transport)` in a single pass into the dial target, `Host`/`:authority` value (omitting scheme-default ports, bracketing IPv6 literals where required), and session-URI routing policy. HTTP requires an explicit `http`/`https` scheme and preserves validated non-root base path prefixes; gRPC also accepts bare `host[:port]` (defaulting to `https`) and rejects non-root base paths to prevent silent misconfiguration.

This design introduces no new application-facing public types; callers continue using `ClientOptions` (`endpoint`, `universeDomain`) and existing `GoogleAuth` configuration properties.

## Endpoint Categories

| Category                                      | Example                                                                                 | `GoogleAuth`                                                 | `GoogleGax` / `GoogleGaxGRPC`                                                                                                                                                                 |
| :-------------------------------------------- | :-------------------------------------------------------------------------------------- | :----------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Default service template**                  | `sts`, `storage`                                                                        | Substitutes `<universe>` (except GDU-only user credentials). | Substitutes `<universe>` (`https://<service>.<universe>`); `Host`/`:authority` is `<service>.<universe>`.                                                                                     |
| **Explicit global override**                  | `https://<service>.<universe>[:port]`                                                   | Fixed URL verbatim; no `Host` rewrite.                       | Used verbatim; same-universe default-port overrides allow global session-URI routing, while non-default ports, base paths, or cross-universe hosts pin to exact origin.                       |
| **Regional / locational**                     | `https://<service>.<region>.rep.<universe>`, `https://<region>-<service>.<universe>`    | Fixed URL verbatim; no `Host` rewrite.                       | Preserves override `Host`/`:authority`; pins session URIs to the exact regional origin.                                                                                                       |
| **VPC-SC VIP, PSC, `www`**                    | `https://private.<universe>`, `https://<ep>.p.<universe>`, `https://www.<universe>`     | Fixed URL verbatim; no `Host` rewrite.                       | Connects to gateway while setting `Host`/`:authority` to `<service>.<universe>` (rejecting GDU VIPs in non-default universes). Session URIs stay routed through the gateway.                  |
| **Fixed defaults, emulators, custom proxies** | `https://localhost:7469`, `http://[::1]:8080`, `https://proxy.corp.example:8443/prefix` | Fixed URL verbatim (`https` required, except MDS).           | Never universe-substituted; preserves host/port (and HTTP base path prefix without dot-segment traversal; gRPC rejects non-root base paths); pins session URIs to exact origin and base path. |

DNS hostname matching against the active universe domain is case-insensitive per RFC 3986, while preserving configured universe-domain casing verbatim in derived `Host`/`:authority` headers and using exact case-sensitive equality when validating credentials.

## Cross-SDK Audit (`GoogleAuth`)

Sibling Google Cloud authentication libraries handle credential-provided URLs uniformly:

| Library                      | User `token_uri`   | External Account `token_url`                                    | Impersonation URL                     | Hostname Rules / `Host` Rewrites |
| :--------------------------- | :----------------- | :-------------------------------------------------------------- | :------------------------------------ | :------------------------------- |
| `google-cloud-rust`          | Fixed URL verbatim | Fixed URL verbatim                                              | Template vs. fixed enum               | None                             |
| `google-cloud-go` (`auth`)   | Fixed URL verbatim | Template when empty; fixed verbatim when set                    | Template vs. fixed verbatim           | None                             |
| `google-auth-library-java`   | Fixed URI verbatim | Template when null; `https` + host check only                   | Fixed verbatim (`https` + host check) | None                             |
| `google-auth-library-python` | Fixed URL verbatim | Template only for literal placeholder; fixed verbatim otherwise | Template vs. fixed verbatim           | None                             |

As documented by the Java and Python libraries, applications loading credential JSON from untrusted third-party sources must validate those configurations before passing them to any auth library (see [Externally-sourced credentials](https://cloud.google.com/docs/authentication/external/externally-sourced-credentials)).

## Migration Path & Future Extensions

- **Generated clients**: Handwritten `StorageClient` supplies a typed service template directly, while existing generated clients continue passing legacy `"https://<service>.googleapis.com"` strings through a compatibility boundary. A follow-up `librarian` generator update can classify `google.api.default_host` once at generation time (service template vs. fixed default such as `gapic-showcase`'s `localhost:7469`), allowing the legacy string-parsing bridge to be retired.
- **First-class regional endpoints**: Callers currently target `.rep.` endpoints via `ClientOptions.endpoint`, which is treated as a fixed override. Because the service-endpoint abstraction is opaque, first-class regional endpoint templates (substituting both `<region>` and `<universe>`) can be added additively once the public `ClientOptions` API is designed.

## Alternatives Considered

### Dedicated Core Package for Universe Domain and Endpoint Logic

We considered extracting universe-domain and endpoint resolution into a new shared package below `GoogleAuth` and `GoogleGax`, and chose not to:

- **Small shared surface**: Only the universe-domain primitive is genuinely shared. Auth endpoints need only structural HTTPS validation, whereas client transports own GFE `Host`/`:authority` routing, VPC-SC/PSC classification, and resumable session-URI validation. Moving transport routing below `GoogleAuth` would leak transport concepts downward or force error-translation layers.
- **Split-repo and SPI overhead**: Each package under `pkgs/` is published as an independently versioned split repository. Adding a new foundational package introduces another release-ordering tier, a transitive dependency for standalone `GoogleAuth` users, and an extra cross-package `@_spi` boundary. Because `GoogleGax` already depends on `GoogleAuth`, keeping the shared primitive in `GoogleAuth` adds no new packages.
- **Sibling SDK alignment**: `google-cloud-rust`, `google-cloud-go`, `google-auth-library-java`, and `google-auth-library-python` all keep auth standalone and place GFE/VPC-SC/PSC routing in their transport layer.

**When to revisit**: Extracting a shared core runtime package becomes worthwhile if `GoogleAuth` and `GoogleGax` later consolidate heavier duplicated infrastructure (such as HTTP client wrappers and retry/backoff engines).
