# External Account Credentials (Workload & Workforce Identity Federation) for Swift

## Problem Statement

Customers deploying Swift services outside Google Cloud—such as on AWS, Azure, Kubernetes clusters, GitHub Actions, or on-premises identity brokers—need to authenticate with Google Cloud without exporting and managing long-lived service account key files. Today, `GoogleAuth` (`pkgs/swift-google-auth`) supports only a programmatic `ExternalAccountConfig` with a caller-supplied `SubjectTokenProvider` performing direct STS token exchange. Application Default Credentials (`ADC.resolve()`) rejects standard `gcloud`-generated `"external_account"` JSON files, built-in file/URL/AWS/executable credential sources do not exist, service account impersonation after STS exchange is unimplemented, and `ExternalAccountConfig` lacks a dedicated `quotaProjectID` (instead emitting `workforcePoolUserProject` as `x-goog-user-project`, diverging from Go, Python, Java, and Rust). We need complete native Swift support for [AIP-4117](https://google.aip.dev/auth/4117) External Account Credentials that integrates cleanly with universe domains, ADC, and Swift 6 strict concurrency.

### Non-Goals

- **X.509 / mTLS certificate-sourced credentials (`credential_source.certificate`):** Recognized during JSON decoding and rejected explicitly with `CredentialsError.notSupported`; mTLS transport configuration is deferred.
- **External Account Authorized User (`"type": "external_account_authorized_user"`):** Separate 3LO workforce user refresh-token credential type, deferred to its own design.
- **Interactive Pluggable Auth mode (`GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE=1`):** The SDK always invokes pluggable auth executables non-interactively (`GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE=0`); interactive timeout and revocation are out of scope.
- **Trust Boundary / Regional Access Boundary lookup:** Deferred to a separate cross-provider auth design.
- **Custom programmatic `AWSSecurityCredentialsProvider` protocol:** Can be added as a non-breaking enhancement on `AWSCredentialSource` later if requested.

## Solution Overview

We are extending `ExternalAccountConfig` and `ExternalAccountCredentials` in `GoogleAuth` to support the full [AIP-4117](https://google.aip.dev/auth/4117) credential lifecycle: five credential sources (programmatic, local file, HTTP/HTTPS URL, AWS `aws1` with IMDSv2 and SigV4, and Pluggable Auth executables), optional post-STS service account impersonation, programmatic JSON parsing via `ExternalAccountConfig(configurationJSON:)`, and automatic `"external_account"` resolution in `ADC.resolve()` (including nested sources inside `"impersonated_service_account"`).

Each credential source resolves a third-party subject token and exchanges it at Google's Security Token Service ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693)). When service account impersonation is configured, the STS token is requested with the least-privilege `https://www.googleapis.com/auth/iam` scope, cached independently, and chained into `ImpersonatedCredentials` (`:generateAccessToken`) to mint short-lived tokens for the target service account. Outgoing billing/quota attribution (`x-goog-user-project`) is controlled strictly by `quotaProjectID`, decoupled from STS's `workforcePoolUserProject`.

```mermaid
flowchart LR
    Config["ADC, JSON, or Programmatic Config"] --> Source["SubjectTokenProvider (File / URL / AWS / Exec / Custom)"]
    Source -->|"subject_token"| STS["STS Exchange (STS TokenCache)"]
    STS -->|"Direct"| Direct["AuthHeaders (Authorization + quotaProjectID)"]
    STS -->|"Impersonated (iam scope)"| IAM["ImpersonatedCredentials (SA TokenCache)"]
    IAM --> ImpOut["AuthHeaders (Authorization + quotaProjectID)"]
```

## Background

`GoogleAuth` already provides the core building blocks required by AIP-4117: `_UniverseDomain` and `AuthServiceEndpoint` for universe-aware endpoint construction and validation (see [universe_domain.md](universe_domain.md) and [endpoint_resolution.md](endpoint_resolution.md)), `STSHandler` for RFC 8693 form-encoded token exchange, `ImpersonatedCredentials` for IAM Credentials `:generateAccessToken`, `TokenCache` with `ClassifiedAuthError` disposition latching, `AuthHTTPClient` with redirects disallowed and a 1 MB response cap, and `RetryEngine` for transient HTTP retries.

Sibling Google Cloud auth libraries (`google-cloud-go`, `google-auth-library-python`, `google-auth-library-java`, and `google-cloud-rust`) establish several important conventions that guide this design:

- **Strict project separation:** All four sibling SDKs treat `workforce_pool_user_project` strictly as an STS `options.userProject` parameter (when client authentication is absent) and never emit it as `x-goog-user-project`, leaving `x-goog-user-project` solely to `quota_project_id`.
- **Lazy IMDSv2 and structural URL validation:** Rather than imposing a brittle link-local host allowlist on AWS IMDS URLs (which breaks `kube2iam` and local emulators), Go, Python, and Rust validate URL structure and fetch an IMDSv2 session token lazily only when an IMDS call is actually required.
- **Defense in depth for Pluggable Auth:** Checking `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` before touching `output_file` (following AIP-4117 and Python) prevents untrusted JSON configurations from probing local files when executables are disabled, while shell-free `Foundation.Process` execution avoids command injection.

## Detailed Design

We organize the design from public configuration down through token exchange, credential sources, universe-domain handling, and error semantics. The exhaustive Swift 6 signatures, JSON wire schema, disambiguation rules, SigV4 canonicalization steps, error latching table, and verification matrix live in the accompanying specification at [doc/design/external_account_spec.md](external_account_spec.md).

### Public Configuration Model

All new public APIs extend `ExternalAccountConfig` in `GoogleAuth` following [howto-guide-handwritten-client-api.md](../contributor/howto-guide-handwritten-client-api.md): struct-wrapped enum cases (making future optional fields non-breaking), unrepresentable invalid states, no `Codable` on hand-written config structs, fluent `.with(_:)` builders, and uniformly cased acronyms (`quotaProjectID`, `environmentID`, `imdsV2SessionTokenURL`).

| Addition | Purpose |
| :--- | :--- |
| `CredentialSource` cases (`.file`, `.url`, `.aws`, `.executable`) | Struct-wrapped sources alongside `.programmatic(subjectTokenProvider:)`. |
| `ServiceAccountImpersonation` (`Target`: `.principal` / `.url`) | Post-STS IAM impersonation with `delegates` and `lifetime`; mutually exclusive target forms prevent conflicting configuration. |
| `quotaProjectID: String?` | Outgoing `x-goog-user-project` billing/quota header, strictly separate from `workforcePoolUserProject`. |
| `ExternalAccountConfig(configurationJSON: Data) throws` | Parses standard AIP-4117 `"type": "external_account"` JSON payloads for programmatic use and ADC. |
| `SubjectTokenType.saml2`, `.aws4Request` | Standard RFC 8693 / AWS subject token type URNs alongside `.jwt` and `.idToken`. |

### Two-Tier Impersonation and Token Caching

When `serviceAccountImpersonation` is configured, `ExternalAccountCredentials` delegates to an internal `.impersonated(ImpersonatedCredentials)` backend instead of `.direct(TokenCache)`. The inner STS provider requests only `https://www.googleapis.com/auth/iam`, holds its own `TokenCache` (typically valid for 1 hour), and emits only `Authorization` headers (never `x-goog-user-project`) to IAM Credentials. The outer `ImpersonatedCredentials` holds a second `TokenCache` for the target service account token (which may have a shorter `lifetime`, such as 10 minutes), requests the caller's target `scopes`, and attaches `quotaProjectID` on outgoing Google Cloud API requests. Reusing `ImpersonatedCredentials` avoids duplicating IAM HTTP/retry/validation logic and prevents short-lived impersonated token refreshes from redundantly querying AWS IMDS or spawning executables while the STS token remains valid.

### Credential Sources

- **File & URL sources:** `FileSubjectTokenProvider` re-reads the configured file on every token refresh (supporting rotated Kubernetes projected tokens) with a 1 MB read cap. `URLSubjectTokenProvider` executes `GET` requests with validated custom headers (rejecting CR/LF/NUL scalars) over `AuthHTTPClient` and `RetryEngine`. Both share a format parser supporting plain UTF-8 `.text` (trimmed) and `.json(subjectTokenFieldName:)` via `GoogleWKT.WKTStruct`, without ever echoing raw payloads in errors.
- **JSON & ADC integration:** `ExternalAccountConfig(configurationJSON:)` decodes AIP-4117 JSON and disambiguates `credential_source` in standard order (`environment_id` → `executable` → `certificate` → `file` → `url`). `ExternalAccountParser` registers `"external_account"` in `CredentialParserRegistry` so `ADC.resolve()` supports top-level external account files as well as `"external_account"` nested inside `"impersonated_service_account"` `source_credentials`.
- **AWS (`aws1` / IMDSv2 / SigV4):** `AWSSubjectTokenProvider` checks AWS environment variables (`AWS_REGION`/`AWS_DEFAULT_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`) before falling back to EC2 IMDS. When any IMDS call is needed and `imdsV2SessionTokenURL` is set, it lazily issues one `PUT` for a session token and reuses it across region and role-credential `GET`s. `AWSSigV4Signer` (backed by `apple/swift-crypto`) deterministically signs a `POST` `GetCallerIdentity` request—including `x-goog-cloud-target-resource` (`audience`) in `SignedHeaders`—and percent-encodes the resulting JSON envelope as the STS `subject_token`.
- **Executable (Pluggable Auth):** `ExecutableSubjectTokenProvider` enforces `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` first, checks any configured `output_file` for an unexpired v1 JSON cache hit (treating expired or `success: false` cache files as stale, and malformed cache files as permanent parse errors), and otherwise launches the command without a shell via `ProcessExecutableRunner`. The runner executes off the Swift cooperative thread pool, drains stdout and stderr concurrently up to 1 MB each, tracks the child PID under `Synchronization.Mutex` (zero `@unchecked Sendable`), and sends `SIGTERM` with a 100 ms `SIGKILL` escalation on timeout or task cancellation (guarding against Linux `libdispatch` worker threads masking `SIGTERM`).

### Universe Domain and Project Attribution

`GoogleAuth` never reads `GOOGLE_CLOUD_UNIVERSE_DOMAIN` (which belongs strictly to transport clients per [universe_domain.md](universe_domain.md)). Programmatic configs resolve `_UniverseDomain.resolveAuth(configured: config.universeDomain)`, while ADC allows explicit `ADCConfig.universeDomain` to override JSON `"universe_domain"` (and rejects conflicts across nested impersonated configurations). Omitted or empty `token_url` resolves dynamically via `AuthServiceEndpoint.service("sts", path: "/v1/token")`; any non-empty `token_url` or `service_account_impersonation_url` is validated via `AuthServiceEndpoint.fixed(...)` (`https`-only) and sent verbatim without universe substitution. External URLs (`credential_source.url`) and AWS endpoints (`sts.{region}.amazonaws.com`, EC2 IMDS) never undergo Google universe-domain substitution. For Pluggable Auth, `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL` is parsed from the URL path in a host-agnostic manner so it works across custom universes, `.rep.` endpoints, and proxies.

### Error Classification, Latching, and Secret Hygiene

Every failure integrates with `ClassifiedAuthError` / `TokenErrorDisposition`: configuration/parse errors, unsupported sources, missing files, and non-retryable HTTP 4xx responses are `.permanent` and latch in `TokenCache` so repeated `headers()` or `accessToken()` calls fail immediately without redundant I/O, HTTP, or subprocess calls. Transient HTTP 408/429/5xx errors and runtime executable failures (timeout, non-zero exit, `success: false`, expired token) are `.retryable` and never latch; Swift `Task` cancellation propagates as `.uncached` `CancellationError`. `ClientAuthentication`, `URLCredentialSource`, `URLSubjectTokenProvider`, `ExternalAccountData`, and `ExecutableSubjectTokenProvider` redact secrets, headers, environment maps, and raw token bodies across `description`, `debugDescription`, and error messages.

### Formal Specification

The complete normative specification is committed in the repository at [doc/design/external_account_spec.md](external_account_spec.md). It defines exact Swift 6 type signatures, JSON schema and disambiguation rules, SigV4 and Pluggable Auth mechanics, error latching semantics, and the required verification matrix.

## Worked Examples

### Loading a `gcloud` External Account File with Overrides

```swift
let jsonData = try Data(contentsOf: configFileURL)
let config = try ExternalAccountConfig(configurationJSON: jsonData).with {
  $0.quotaProjectID = "my-billing-project"
  $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
}
let credentials = try Credentials(configuration: .externalAccount(config))
```

### Kubernetes Projected Token + Impersonation in a Custom Universe

```swift
let config = ExternalAccountConfig(
  credentialSource: .file(.init(path: "/var/run/secrets/tokens/gcp-ksa")),
  audience: "//iam.apis-tpclp.goog/projects/123/locations/global/workloadIdentityPools/p/providers/id",
  subjectTokenType: .jwt
).with {
  $0.universeDomain = "apis-tpclp.goog"
  $0.serviceAccountImpersonation = .init(
    targetPrincipal: "workload-sa@my-project.iam.gserviceaccount.com"
  ).with {
    $0.lifetime = .seconds(1800)
  }
}
let credentials = try Credentials(configuration: .externalAccount(config))
```

### Endpoint and Project Attribution Trace

| Configuration | Resolved STS URL | Resolved IAM URL | STS `options.userProject` | Outgoing `x-goog-user-project` |
| :--- | :--- | :--- | :--- | :--- |
| Direct WIF, default universe, `quotaProjectID = "q"` | `https://sts.googleapis.com/v1/token` | N/A | None | `"q"` |
| Impersonated WIF (`.principal`), universe `"apis-tpclp.goog"` | `https://sts.apis-tpclp.goog/v1/token` | `https://iamcredentials.apis-tpclp.goog/v1/...:generateAccessToken` | None | `quotaProjectID` (none on STS→IAM hop) |
| Workforce pool, `workforcePoolUserProject = "wp"`, `quotaProjectID = nil` | `https://sts.googleapis.com/v1/token` | N/A | `"wp"` (when no `clientAuthentication`) | None |
| Custom `tokenURL = https://sts.proxy.example/v1/token`, universe `"apis-tpclp.goog"` | `https://sts.proxy.example/v1/token` (verbatim) | Per `ServiceAccountImpersonation.Target` | Per workforce rules | `quotaProjectID` |

## Alternatives Considered

| Option | Pros | Cons | Verdict |
| :--- | :--- | :--- | :--- |
| **Separate `ExternalAccountJSONConfig` + new `CredentialsConfiguration` case** | Mirrors `ServiceAccountConfig(keyJSON:)` | Splits external account into two enum cases and prevents mutating decoded config with `.with(_:)` | Rejected in favor of `ExternalAccountConfig(configurationJSON:)` |
| **Flat tuple associated values on `CredentialSource`** | Slightly shorter call sites for `.file` / `.url` | Breaking change to add optional fields later (Rule `I7`); no type to own header redaction | Rejected in favor of struct-wrapped cases |
| **Flat impersonation properties on `ExternalAccountConfig`** | Avoids a nested struct | Allows both principal and URL targets or orphaned `delegates`/`lifetime` at compile time (Rule `I6`) | Rejected in favor of `ServiceAccountImpersonation` + `Target` enum |
| **Substitute `{universe_domain}` templates in JSON `token_url`** | Matches internal constructor defaults in Python/Go | Not a standard `gcloud` JSON wire format; violates [endpoint_resolution.md](endpoint_resolution.md) fixed-URL rule | Rejected; only omitted/empty `token_url` uses `.service("sts", ...)` |
| **Check `output_file` before `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1`** | Allows reading pre-populated caches without opt-in (Go/Rust) | Lets untrusted JSON probe arbitrary local files while executables are disabled | Rejected; follow AIP-4117 & Python gate-first order |
| **Host allowlist (`169.254.169.254`) on AWS IMDS URLs** | Restricts metadata requests to link-local IPs | Breaks `kube2iam`, container proxies, and emulators; rejected by Go, Python, Rust | Rejected in favor of structural `http`/`https` validation |
| **Fall back `x-goog-user-project` to `workforcePoolUserProject`** | Preserves pre-1.0 behavior | Diverges from Java, Python, Go, Rust and breaks consistency between direct and impersonated workforce flows | Rejected; clean pre-1.0 separation |
