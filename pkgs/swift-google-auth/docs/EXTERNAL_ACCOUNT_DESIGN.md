# External Account (Workload & Workforce Identity Federation) Design

## Objective

Complete native Swift support for External Account Credentials (Workload Identity Federation and Workforce Identity Federation / BYOID) in `GoogleAuth` (`pkgs/swift-google-auth`) in accordance with [AIP-4117](https://google.aip.dev/auth/4117) and [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693).

This design defines the end-to-end architecture, public API, universe domain semantics, security guardrails, and phased rollout plan for tracking issue [#1261](https://github.com/googleapis/google-cloud-swift/issues/1261) and its sub-issues ([#1656](https://github.com/googleapis/google-cloud-swift/issues/1656), [#86](https://github.com/googleapis/google-cloud-swift/issues/86), [#966](https://github.com/googleapis/google-cloud-swift/issues/966), [#1657](https://github.com/googleapis/google-cloud-swift/issues/1657), [#1658](https://github.com/googleapis/google-cloud-swift/issues/1658), and [#1660](https://github.com/googleapis/google-cloud-swift/issues/1660)).

### Out of Scope (Deferred)

- **X.509 / mTLS certificate-sourced credentials (`credential_source.certificate`)**: Recognized during JSON decoding and rejected explicitly with `CredentialsError.notSupported`.
- **External Account Authorized User (`"type": "external_account_authorized_user"`)**: Separate credential type for 3LO workforce user refresh tokens.
- **Interactive Pluggable Auth mode (`GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE=1`, `interactive_timeout_millis`, and token revocation)**: SDK always executes pluggable auth commands non-interactively (`GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE=0`).
- **Trust Boundary / Regional Access Boundary lookup**: Deferred to a separate cross-provider design.
- **Custom programmatic `AWSSecurityCredentialsProvider` protocol**: Additive on `AWSCredentialSource` in a future release if requested.

---

## Background

Today, `GoogleAuth` supports only programmatic `ExternalAccountConfig` with a caller-supplied `SubjectTokenProvider` performing direct STS token exchange:

- `ADC.resolve()` registers only `"service_account"`, `"authorized_user"`, and `"impersonated_service_account"` parsers, failing with `CredentialsError.notSupported` for standard `gcloud iam workload-identity-pools create-cred-config` JSON files (`"type": "external_account"`).
- `ExternalAccountConfig.CredentialSource` exposes only `.programmatic(subjectTokenProvider:)`, lacking built-in file, URL (e.g., Azure IMDS / GitHub Actions OIDC), AWS (`aws1` / IMDSv2 / SigV4), and executable (Pluggable Auth) sources.
- Service account impersonation after STS exchange is not yet implemented, leaving four WIF impersonation tests disabled in `ExternalAccountTests.swift` ([#86](https://github.com/googleapis/google-cloud-swift/issues/86)).
- `ExternalAccountConfig` currently lacks a dedicated `quotaProjectID` property and emits `workforcePoolUserProject` in the `x-goog-user-project` HTTP header, diverging from sibling Google Cloud auth libraries (Java, Python, Go, Rust) that keep the two concepts strictly separate.

---

## Requirements

### Functional Requirements

1. **WIF Service Account Impersonation**: Support chaining STS token exchange (requesting `https://www.googleapis.com/auth/iam`) into IAM Credentials `:generateAccessToken` via either a target service account principal or an explicit `:generateAccessToken` URL, with configurable `delegates` and token `lifetime`.
2. **File-Sourced & URL-Sourced Credentials**: Support re-reading local token files and fetching HTTP/HTTPS token URLs with custom headers, extracting subject tokens in `"text"` (default) or `"json"` (`subject_token_field_name`) formats.
3. **ADC & Programmatic JSON Loading**: Register an `"external_account"` parser in `CredentialParserRegistry` for `ADC.resolve()` (including nested `"external_account"` entries inside `"impersonated_service_account"` `source_credentials`) and support programmatic JSON loading via `ExternalAccountConfig(configurationJSON:)`.
4. **AWS-Sourced Credentials (`aws1`)**: Support `environment_id == "aws1"`, region and security credential discovery from environment variables or EC2 IMDS (with lazy IMDSv2 session token acquisition), and deterministic AWS Signature Version 4 (`AWS4-HMAC-SHA256`) `GetCallerIdentity` subject token generation.
5. **Executable-Sourced (Pluggable Auth) Credentials**: Support `credential_source.executable` with `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` gating, `output_file` v1 response caching, shell-free command execution with bounded timeouts, AIP-4117 environment variable injection, and v1 JSON stdout parsing.
6. **Universe Domain Fidelity**: Align completely with [universe_domain.md](../../../doc/design/universe_domain.md) and [endpoint_resolution.md](../../../doc/design/endpoint_resolution.md), using `_UniverseDomain` and `AuthServiceEndpoint` consistently across STS, IAM impersonation, ADC, AWS, URL, and executable flows.

### Non-Functional Requirements

- **Swift 6 Concurrency & Strict Memory Safety**: All types are `Sendable` and compile cleanly under Swift 6 with `.strictMemorySafety()` and `-warnings-as-errors`, with zero `@unchecked Sendable` escape hatches.
- **API Evolution**: Follow [howto-guide-handwritten-client-api.md](../../../doc/contributor/howto-guide-handwritten-client-api.md) (struct-wrapped option bags with `.with(_:)`, unrepresentable invalid states, no `Codable` on hand-written public config structs, uniformly cased acronyms).
- **Secret Hygiene**: Never expose OAuth client secrets, custom HTTP headers, subject tokens, or raw 2xx token payloads in `description`, `debugDescription`, or thrown error messages.
- **Deterministic Parallel Tests**: Inject `environment: [String: String]`, `AuthHTTPClient`, `TimeSource`, and `ExecutableRunner` so all Swift Testing suites run safely in parallel without mutating process-global environment variables.

---

## Architecture Overview

The implementation builds directly on existing `GoogleAuth` primitives (`_UniverseDomain`, `AuthServiceEndpoint`, `STSHandler`, `ImpersonatedCredentials`, `TokenCache`, `AuthHTTPClient`, `RetryEngine`, and `ClassifiedAuthError`):

```mermaid
flowchart TD
    ADC["ADC.resolve() / CredentialParserRegistry"] -->|"type == external_account"| EAP["ExternalAccountParser"]
    JSON["ExternalAccountConfig(configurationJSON:)"] --> Config["ExternalAccountConfig"]
    Prog["Programmatic ExternalAccountConfig"] --> Config
    EAP --> Config

    Config --> EAC["ExternalAccountCredentials"]

    subgraph Sources ["SubjectTokenProvider Implementations"]
        S1["Programmatic (caller-supplied)"]
        S2["FileSubjectTokenProvider"]
        S3["URLSubjectTokenProvider"]
        S4["AWSSubjectTokenProvider + AWSSigV4Signer"]
        S5["ExecutableSubjectTokenProvider + ProcessExecutableRunner"]
    end

    EAC --> Sources
    Sources -->|subject_token| STS["ExternalAccountTokenProvider + STSHandler<br/>AuthServiceEndpoint (.service sts / .fixed)"]
    STS --> STSCache["TokenCache (STS Token)"]

    STSCache -->|No impersonation| DirectHeaders["AuthHeaders<br/>Authorization + optional x-goog-user-project"]
    STSCache -->|Impersonation enabled<br/>STS scope = .../auth/iam| Imp["ImpersonatedCredentials<br/>AuthServiceEndpoint (.service iamcredentials / .fixed)"]
    Imp --> ImpCache["TokenCache (Impersonated Token)"]
    ImpCache --> ImpHeaders["AuthHeaders<br/>Authorization + optional x-goog-user-project"]
```

### Two-Tier Token Caching for Impersonation

When `serviceAccountImpersonation` is configured, `ExternalAccountCredentials` wraps an internal STS-backed `CredentialsProvider` inside `ImpersonatedCredentials`:

1. The inner STS provider caches the federated STS access token (typically 1 hour) in its own `TokenCache`, requests only `https://www.googleapis.com/auth/iam`, and emits only `Authorization` headers (never `x-goog-user-project`).
2. The outer `ImpersonatedCredentials` caches the impersonated service account access token (which may have a shorter configured `lifetime`, e.g., 10 minutes) in its own `TokenCache`, requests the caller's target `scopes`, and attaches `quotaProjectID` as `x-goog-user-project` on outgoing GCP API requests.

This matches `google-cloud-go` and `google-auth-library-python`, avoids duplicating IAM Credentials HTTP/retry/validation logic, and prevents short-lived impersonated token refreshes from redundantly invoking AWS IMDS or external executables while the STS token remains valid.

---

## Public API Design

All new public configuration types live in `GoogleAuth` alongside `ExternalAccountConfig`. Following Rules **E5**, **I6**, and **I7** of [howto-guide-handwritten-client-api.md](../../../doc/contributor/howto-guide-handwritten-client-api.md), new config structs do not conform to `Codable`, make invalid combinations unrepresentable via typed enums, and expose `var` properties with `.with(_:)`.

### `ExternalAccountConfig` Additions

```swift
public struct ExternalAccountConfig: Sendable {
  public enum CredentialSource: Sendable {
    case programmatic(subjectTokenProvider: any SubjectTokenProvider)
    case file(FileCredentialSource)
    case url(URLCredentialSource)
    case aws(AWSCredentialSource)
    case executable(ExecutableCredentialSource)
  }

  /// Optional Google Cloud project ID used for billing and quota attribution (`x-goog-user-project`).
  ///
  /// Applies to outgoing Google Cloud API requests for both workload and workforce identity pools,
  /// whether direct or impersonated. Never sent in STS `options` or on the intermediate STS-to-IAM
  /// impersonation request.
  public var quotaProjectID: String? = nil

  /// Optional service account impersonation configuration applied after STS token exchange.
  public var serviceAccountImpersonation: ServiceAccountImpersonation? = nil

  /// Parses an AIP-4117 `"type": "external_account"` JSON credential configuration payload.
  ///
  /// > Important: Applications accepting credential configurations from untrusted external sources
  /// > must validate them before calling this initializer. See
  /// > https://cloud.google.com/docs/authentication/external/externally-sourced-credentials.
  public init(configurationJSON: Data) throws
}
```

### Nested Types & Token Types

```swift
extension ExternalAccountConfig {
  /// Configuration for impersonating a Google Cloud service account after STS token exchange.
  public struct ServiceAccountImpersonation: Sendable, Equatable, Hashable {
    /// Identifies the impersonation target.
    ///
    /// - Note: New cases may be added in minor or patch releases. Handle unexpected cases
    ///   using `@unknown default:`.
    public enum Target: Sendable, Equatable, Hashable {
      /// Target service account email or resource name (`projects/{project}/serviceAccounts/{principal}`).
      ///
      /// Calls `https://iamcredentials.<universeDomain>/v1/<resourceName>:generateAccessToken`.
      case principal(String)

      /// Explicit fixed `https` IAM Credentials `:generateAccessToken` endpoint URL override.
      ///
      /// Used verbatim without universe-domain substitution or `Host` header rewriting.
      case url(URL)
    }

    public let target: Target
    public var delegates: [String] = []
    public var lifetime: Duration = .seconds(3600)

    public init(targetPrincipal: String)
    public init(url: URL)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }

  /// Specifies how a subject token is extracted from a file or HTTP response body.
  ///
  /// - Note: New cases may be added in minor or patch releases. Handle unexpected cases
  ///   using `@unknown default:`.
  public enum CredentialSourceFormat: Sendable, Equatable, Hashable {
    /// Plain-text UTF-8 subject token (leading and trailing whitespace/newlines trimmed).
    case text

    /// JSON object containing the subject token string under `subjectTokenFieldName`.
    case json(subjectTokenFieldName: String)
  }

  /// Configuration for reading a third-party subject token from a local file on each refresh.
  public struct FileCredentialSource: Sendable, Equatable, Hashable {
    public let path: String
    public var format: CredentialSourceFormat = .text

    public init(path: String)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }

  /// Configuration for fetching a third-party subject token via HTTP GET.
  ///
  /// Both `description` and `debugDescription` redact header values so bearer tokens or
  /// authorization secrets in `headers` are never leaked into logs.
  public struct URLCredentialSource: Sendable, Equatable, Hashable,
    CustomStringConvertible, CustomDebugStringConvertible
  {
    public let url: URL
    public var headers: [String: String] = [:]
    public var format: CredentialSourceFormat = .text

    public init(url: URL)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }

  /// Configuration for AWS Workload Identity Federation (`environment_id == "aws1"`).
  public struct AWSCredentialSource: Sendable, Equatable, Hashable {
    public static let defaultRegionalCredVerificationURLTemplate =
      "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"

    public var environmentID: String = "aws1"
    public var regionalCredVerificationURLTemplate: String =
      defaultRegionalCredVerificationURLTemplate
    public var regionURL: URL? = nil
    public var securityCredentialsURL: URL? = nil
    public var imdsv2SessionTokenURL: URL? = nil

    public init()

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }

  /// Configuration for executable-sourced (Pluggable Auth) credentials.
  public struct ExecutableCredentialSource: Sendable, Equatable, Hashable {
    public static let defaultTimeout: Duration = .seconds(30)
    public static let minimumTimeout: Duration = .seconds(5)
    public static let maximumTimeout: Duration = .seconds(120)

    public let command: String
    public var timeout: Duration = defaultTimeout
    public var outputFile: String? = nil

    public init(command: String)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }
}

extension ExternalAccountConfig.SubjectTokenType {
  /// A SAML 2.0 assertion (`urn:ietf:params:oauth:token-type:saml2`).
  public static let saml2: Self = "urn:ietf:params:oauth:token-type:saml2"

  /// An AWS Signature Version 4 signed `GetCallerIdentity` request
  /// (`urn:ietf:params:aws:token-type:aws4_request`).
  public static let aws4Request: Self = "urn:ietf:params:aws:token-type:aws4_request"
}
```

### Usage Examples

```swift
// 1. Loading a standard `gcloud` external_account JSON file with overrides:
let jsonData = try Data(contentsOf: configFileURL)
let config = try ExternalAccountConfig(configurationJSON: jsonData).with {
  $0.quotaProjectID = "my-billing-project"
  $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
}
let creds = try Credentials(configuration: .externalAccount(config))

// 2. Programmatic Kubernetes projected token + SA impersonation in a custom universe:
let customUniverseConfig = ExternalAccountConfig(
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
let universeCreds = try Credentials(configuration: .externalAccount(customUniverseConfig))

// 3. Azure IMDS URL-sourced credentials:
let azureConfig = ExternalAccountConfig(
  credentialSource: .url(
    .init(url: azureIMDSURL).with {
      $0.headers = ["Metadata": "True"]
      $0.format = .json(subjectTokenFieldName: "access_token")
    }
  ),
  audience: audience,
  subjectTokenType: .jwt
)
```

---

## Universe Domain & Endpoint Resolution

All external account flows adhere strictly to [universe_domain.md](../../../doc/design/universe_domain.md) and [endpoint_resolution.md](../../../doc/design/endpoint_resolution.md):

| Aspect | Resolution & Validation Rule |
|---|---|
| **Precedence** | `GoogleAuth` **never** reads `GOOGLE_CLOUD_UNIVERSE_DOMAIN` (client transport only). Programmatic: `_UniverseDomain.resolveAuth(configured: config.universeDomain)`. Top-level ADC / JSON: `_UniverseDomain.resolveAuth(configured: adcUniverse, fallback: payload.universeDomain)` — explicit `ADCConfig.universeDomain` overrides JSON `"universe_domain"` (matching `ServiceAccountCredentials`, Go, and Rust). Empty strings normalize to `nil` -> `"googleapis.com"`. |
| **Nested in `impersonated_service_account`** | `ImpersonatedServiceAccountParser` enforces conflict rejection across `ADC` override, outer `"universe_domain"`, and `source_credentials["universe_domain"]`, then passes `effectiveUniverseDomain` into `ExternalAccountParser.parse(...)`. |
| **STS `tokenURL` / JSON `"token_url"`** | Omitted (`nil`) or `""`: uses `AuthServiceEndpoint.service("sts", path: "/v1/token")` -> `https://sts.<effectiveUniverse>/v1/token` (RFC 1123 DNS-label validation, preserving case sensitivity). Any non-empty URL string is validated via `AuthServiceEndpoint.fixed(...)` (`https`-only, no userinfo/fragment/percent-encoded host) and sent **verbatim** without universe substitution, template interpolation, or `Host` header rewriting. |
| **Impersonation `.principal(String)`** | Constructs `AuthServiceEndpoint.service("iamcredentials", path: "/v1/<resourceName>:generateAccessToken")` via `ImpersonatedCredentials(..., universeDomain: effectiveUniverse.rawValue)` -> resolves to `https://iamcredentials.<effectiveUniverse>/...`. |
| **Impersonation `.url(URL)` / JSON `"service_account_impersonation_url"`** | Validated via `AuthServiceEndpoint.fixed(..., settingName: "service_account_impersonation_url", requireNonRootPath: true, allowQuery: false)` and sent **verbatim**. `ImpersonatedTokenProvider` validates `sourceCredentials.validateUniverseDomain(effectiveUniverse)` before attaching the STS token. |
| **Workforce pool audiences** | `isValidWorkforcePoolAudience` accepts `//iam.<any-universe>/locations/{location}/workforcePools/{pool}/providers/{provider}` and relative `locations/{location}/workforcePools/{pool}/providers/{provider}` whenever `workforcePoolUserProject` is set. |
| **AWS (`aws1`) endpoints** | AWS STS (`sts.{region}.amazonaws.com`) and EC2 IMDS URLs are AWS endpoints and never undergo Google universe-domain substitution. The signed `x-goog-cloud-target-resource` header carries `audience` verbatim (e.g., `//iam.<universe>/projects/...`). Google's STS and IAM endpoints resolve against `effectiveUniverse`. |
| **URL-sourced endpoints** | `credential_source.url` (e.g., Azure IMDS `http://169.254.169.254/...`) is an external/local endpoint, allows `http` and `https`, and is never universe-substituted. |
| **Executable `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL`** | Extracted from `.principal` (trailing normalized principal segment) or `.url` (`URLComponents.path` matching `/projects/<project>/serviceAccounts/<principal>:generateAccessToken`) in a host-agnostic way so it works across `googleapis.com`, custom universes, regional `.rep.`, PSC, and custom proxy URLs. |
| **Client transport validation** | `ExternalAccountCredentials.universeDomain()` returns `effectiveUniverse` in both direct and impersonated modes; `validateUniverseDomain(_:)` enforces exact case-sensitive `==` equality before `GoogleGax` / `GoogleGaxGRPC` attaches headers. |

---

## Quota Project vs. Workforce Pool User Project

Aligning with `google-auth-library-java`, `google-auth-library-python`, `google-cloud-go`, and `google-cloud-rust`, `quotaProjectID` and `workforcePoolUserProject` have strictly separate responsibilities:

| Mechanism | Source & Precedence | Where It Is Sent |
|---|---|---|
| **STS `options={"userProject": ...}`** | `nonEmpty(workforcePoolUserProject)` (only when `clientAuthentication == nil` and `audience` is a valid workforce pool) | Embedded in the RFC 8693 STS `POST` body; STS validates `serviceusage.services.use` and embeds it into the issued token. **Never** emitted as `x-goog-user-project`. |
| **Intermediate STS -> IAM `:generateAccessToken`** | None | Emits `Authorization: <tokenType> <stsToken>` **only** (never `x-goog-user-project`). |
| **Outgoing `x-goog-user-project` HTTP header** | `nonEmpty(quotaProjectID)` (ADC precedence: `GOOGLE_CLOUD_QUOTA_PROJECT` -> `ADCConfig.quotaProjectID` -> JSON `quota_project_id`) | Attached on outgoing GCP API `AuthHeaders` in both direct and impersonated modes, across both workload and workforce pools. **Never** falls back to `workforcePoolUserProject`. |

> **Pre-1.0 behavioral cleanup**: Existing `ExternalAccountCredentials.headers()` previously emitted `x-goog-user-project` from `workforcePoolUserProject` because `quotaProjectID` did not exist yet. PR 1 updates `ExternalAccountCredentials`, `ExternalAccountConfig.workforcePoolUserProject`'s docstring, and `ExternalAccountTests.swift` to enforce this strict separation.

---

## Detailed Component Designs

### 1. WIF Service Account Impersonation

- `ExternalAccountCredentials` delegates token acquisition to a private `Backend` enum:
  - `.direct(TokenCache<ContinuousClock>, quotaProjectID: String?)`
  - `.impersonated(ImpersonatedCredentials)`
- When `serviceAccountImpersonation` is non-nil:
  1. Build an internal `STSCredentialsProvider: CredentialsProvider` backed by `ExternalAccountTokenProvider` requesting `scopes: ["https://www.googleapis.com/auth/iam"]` (least-privilege scope per AIP-4117) and its own `TokenCache`. Its `headers()` emits only `Authorization` and its `universeDomain()` returns `effectiveUniverse`.
  2. Construct `ImpersonatedCredentials` using either `targetPrincipal:` (for `.principal`) or `impersonationURLString:` (for `.url`), forwarding `delegates`, caller `scopes` (defaulting to `[ExternalAccountConfig.defaultScope]`), `lifetime`, `quotaProjectID`, `universeDomain: effectiveUniverse.rawValue`, `httpClient`, and `retryConfiguration`.
- `ExternalAccountCredentials.accessToken()` delegates to `cache.token()` in direct mode and `impersonated.accessToken()` in impersonated mode so `Credentials.accessTokenProvider` works identically in both modes.

### 2. File-Sourced & URL-Sourced Credentials

#### `SubjectTokenFormatParser`
Shared internal parser supporting `ExternalAccountConfig.CredentialSourceFormat`:
- `.text`: Decodes UTF-8, trims `.whitespacesAndNewlines` (handling trailing newlines in projected token files), and rejects empty strings with permanent `CredentialsError.parseError`.
- `.json(subjectTokenFieldName:)`: Rejects empty `subjectTokenFieldName` eagerly at initialization. Decodes the payload via `GoogleWKT.WKTStruct` (`JSONDecoder`), looks up `subjectTokenFieldName`, verifies it is a non-empty `.string`, and throws permanent `CredentialsError.parseError` otherwise — **never** interpolating the raw file or HTTP body into the error message.

#### `FileSubjectTokenProvider`
- Validates non-empty `path` eagerly at initialization (`CredentialsError.parseError`).
- Re-reads the file fresh on every `subjectToken()` call so rotated credentials (such as Kubernetes projected service account tokens) are picked up automatically on refresh.
- Bounds reads to `AuthHTTPClient.maxResponseSize` (`1 MB`) to protect against unbounded memory allocation.
- Maps missing file / permission / I/O failures to permanent `CredentialsError.cannotLoadFile`.

#### `URLSubjectTokenProvider`
- Validates `url` eagerly at initialization: requires `http` or `https` scheme (Azure IMDS uses link-local `http://169.254.169.254/...`), non-empty host, no userinfo, and no fragment; throws `CredentialsError.parseError` otherwise.
- Executes HTTP `GET` with configured `headers` via the injected `AuthHTTPClient` (inheriting `redirectConfiguration: .disallow`, `1 MB` response size cap, and overall request deadline), wrapped in `RetryEngine.retry(configuration:isRetryable: AuthHTTPError.isRetryable)`.

### 3. ADC & External Account JSON Configuration

#### `ExternalAccountData` (`Decodable`, internal)
Decodes all AIP-4117 `"type": "external_account"` fields:
- Required: `type` (must equal `"external_account"`), `audience`, `subject_token_type`, `credential_source`.
- Optional: `token_url`, `quota_project_id`, `workforce_pool_user_project`, `client_id`, `client_secret`, `service_account_impersonation_url`, `service_account_impersonation` (`token_lifetime_seconds`), `universe_domain`.
- Custom `description`/`debugDescription` redacting `client_secret` and `credential_source.headers` values.

#### `credential_source` Disambiguation Precedence (AIP-4117)
1. Non-empty `environment_id`: `"aws1"` -> `.aws(...)`; `"aws<N>"` (`N != 1`) -> `CredentialsError.notSupported` advising library upgrade; any other `environment_id` -> `CredentialsError.notSupported`.
2. Non-nil `executable` -> `.executable(...)`.
3. Non-nil `certificate` -> `CredentialsError.notSupported`.
4. Non-empty `file` -> `.file(...)` (**takes precedence over `url`** when both are present, per AIP-4117).
5. Non-empty `url` -> `.url(...)`.
6. Otherwise -> `CredentialsError.parseError`.

#### `ExternalAccountParser` (`CredentialSourceParser`)
Registered in `ADC.isInitialized` with `static let type = "external_account"`:
1. Parses raw JSON via `try ExternalAccountConfig(configurationJSON: data)`.
2. Applies ADC overrides:
   - `quotaProjectID`: `nonEmpty(quotaProjectID)` (already resolved as `GOOGLE_CLOUD_QUOTA_PROJECT ?? ADCConfig.quotaProjectID` by `ADC.resolve`) overrides JSON `quota_project_id`.
   - `universeDomain`: `universeDomain?.rawValue` overrides JSON `universe_domain`.
   - `scopes`: non-empty `scopes` overrides default scopes.
3. Initializes `ExternalAccountCredentials` with the injected `environment`.
4. Automatically supports `"type": "external_account"` inside `"impersonated_service_account"` `source_credentials` via `CredentialParserRegistry`.

### 4. AWS-Sourced Credentials (`aws1` / IMDSv2 / SigV4)

#### Dependencies & HTTP Support
- Declare `.package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0")` -> `.product(name: "Crypto", package: "swift-crypto")` directly in `pkgs/swift-google-auth/Package.swift` (matching `pkgs/swift-google-cloud-storage`; adds zero new transitive dependencies because `vapor/jwt-kit` already depends on `swift-crypto`).
- Add `AuthHTTPClient.putString(url:headers:timeout:)` for IMDSv2 session token `PUT` requests.

#### Initialization & URL Validation
- Validate `environmentID`: must equal `"aws1"`; `"aws<N>"` with `N != 1` throws `CredentialsError.notSupported`; other values throw `CredentialsError.parseError`.
- Validate `regionURL`, `securityCredentialsURL`, and `imdsv2SessionTokenURL` (when non-nil) structurally: `http` or `https` scheme, non-empty host, no userinfo, no fragment (no host allowlist, matching Go, Python, Rust, and [endpoint_resolution.md](../../../doc/design/endpoint_resolution.md)).
- Validate `regionalCredVerificationURLTemplate` is non-empty (and after `{region}` substitution, must be a valid `https` URL with non-empty host and no userinfo/fragment).

#### Region, IMDSv2, & Security Credential Resolution
1. **Lazy IMDSv2 Session Token**: Check whether environment variables already satisfy **both** region (`AWS_REGION` or `AWS_DEFAULT_REGION`) and security credentials (`AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`). Only when at least one IMDS call is needed—and `imdsv2SessionTokenURL` is configured—issue a single `PUT imdsv2SessionTokenURL` with `x-aws-ec2-metadata-token-ttl-seconds: 300` (retried via `RetryEngine`) and reuse the returned token via `x-aws-ec2-metadata-token` across all IMDS `GET` calls in that refresh.
2. **Region Precedence**:
   - `nonEmpty(environment["AWS_REGION"])`
   - `nonEmpty(environment["AWS_DEFAULT_REGION"])`
   - `GET regionURL` (trim whitespace; strip trailing ASCII alphabetic AZ character when preceded by a digit, e.g., `us-east-1b` -> `us-east-1`, `us-gov-west-1a` -> `us-gov-west-1`, leaving `us-east-1` intact). Reject empty or URL-unsafe region strings with permanent `CredentialsError.parseError`.
3. **Security Credentials Precedence**:
   - `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY` (+ optional `AWS_SESSION_TOKEN`) from `environment`.
   - Otherwise `GET securityCredentialsURL` -> trimmed non-empty `roleName` (rejecting path traversal / whitespace / `?` / `#`), then `GET <securityCredentialsURL>/<percent-encoded roleName>` -> decode PascalCase JSON (`AccessKeyId`, `SecretAccessKey`, optional `Token`) using a standard `JSONDecoder` (not `.convertFromSnakeCase`).

#### `AWSSigV4Signer`
Pure, deterministic `AWS4-HMAC-SHA256` signer with injectable `TimeSource`:
1. Substitute `{region}` in `regionalCredVerificationURLTemplate`, verify `https` scheme and valid host, and derive `serviceName` from the first host label (stripping `-fips` suffix, e.g., `sts-fips.us-east-1.amazonaws.com` -> `sts`).
2. Format UTC timestamps using Gregorian UTC calendar (`amzDate = YYYYMMDD'T'HHMMSS'Z'`, `dateStamp = YYYYMMDD`).
3. Canonicalize URI (normalized path, defaulting to `"/"`), query string (RFC 3986 percent-encoded key/value pairs sorted by `(key, value)`), and lowercased sorted signed headers:
   - `host`
   - `x-amz-date`
   - `x-amz-security-token` (when session token is present)
   - `x-goog-cloud-target-resource` (`audience`, included inside `SignedHeaders` per AIP-4117, Go, and Rust)
4. Hash empty `POST` body (`SHA256("")`), build canonical request and string-to-sign, derive `kDate -> kRegion -> kService -> kSigning` via `Crypto.HMAC<SHA256>`, and format the `Authorization` header.
5. Serialize `{"url": ..., "method": "POST", "headers": [{"key": ..., "value": ...}, ...]}` with deterministic ordering and `.withoutEscapingSlashes`, then RFC 3986 percent-encode the JSON string as the returned `subject_token`.

### 5. Executable-Sourced (Pluggable Auth) Credentials

#### Initialization Validation
- Reject empty `command` or invalid quote syntax (`CommandLineParser.split`) with `CredentialsError.parseError`.
- Validate `timeout` is within `[5s, 120s]` (default `30s`; JSON `timeout_millis` within `[5_000, 120_000]`), throwing `CredentialsError.parseError` otherwise.

#### Security Gate & `output_file` Caching
1. **Security gate first** (per AIP-4117 & Python): Before touching `output_file` or spawning any subprocess, check `environment["GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES"] == "1"`. If unset or any other value, fail immediately with permanent `CredentialsError.notSupported`.
2. **Cached `output_file` check**: If `outputFile` is non-empty and the file exists and is non-empty:
   - Read up to `1 MB` and parse as v1 executable JSON (requiring `expiration_time`).
   - If valid, `version == 1`, `success == true`, and `expiration_time > now`: return the cached token without spawning `command`.
   - If `success == false` or `expiration_time <= now`: treat the cache as stale and proceed to execute `command`.
   - If JSON is malformed, missing required schema fields (`version`, `success`, `token_type`, `expiration_time`, `id_token`/`saml_response`), or unsupported `version`/`token_type`: fail immediately with permanent `CredentialsError.parseError` (per AIP-4117).

#### Subprocess Execution, Concurrency, & Strict Memory Safety
- **Shell-free argument splitting (`CommandLineParser`)**: Parses single-quoted, double-quoted, and backslash-escaped tokens without ever invoking `/bin/sh -c`. Bare command names (no `/`) are resolved against `environment["PATH"]`.
- **Environment variable injection**: Copies `environment` and sets:
  - `GOOGLE_EXTERNAL_ACCOUNT_AUDIENCE` = `audience`
  - `GOOGLE_EXTERNAL_ACCOUNT_TOKEN_TYPE` = `subjectTokenType.rawValue`
  - `GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE` = `"0"`
  - `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL` = extracted target service account email (only when `serviceAccountImpersonation` is configured)
  - `GOOGLE_EXTERNAL_ACCOUNT_OUTPUT_FILE` = `outputFile` (only when `outputFile` is non-empty)
- **Process runner (`ExecutableRunner` / `ProcessExecutableRunner`)**:
  - Abstracted behind `protocol ExecutableRunner: Sendable` for deterministic unit tests alongside real POSIX subprocess tests.
  - Uses `Foundation.Process` launched off the Swift cooperative thread pool (`DispatchQueue.global(qos: .userInitiated)`), draining stdout and stderr concurrently up to `1 MB` each to prevent pipe deadlocks.
  - Tracks the running child `pid: Int32` inside a `final class StateBox: Sendable` guarded by `Synchronization.Mutex` (zero `@unchecked Sendable`, `.strictMemorySafety()` compliant), sending `SIGTERM` on timeout expiration or Swift `Task` cancellation via `withTaskCancellationHandler`.

#### v1 JSON Response Parsing
- Requires `version == 1` and `success: Bool`.
- When `success == false`: requires non-empty `code` and `message` (permanent `CredentialsError.parseError` if missing; otherwise retryable `CredentialsError.cannotFetchToken` carrying `code` and `message`).
- When `success == true`:
  - Requires `expiration_time` when `output_file` is configured; if `expiration_time` is present and `<= now`, fails as expired.
  - Accepts `token_type` of `urn:ietf:params:oauth:token-type:jwt` or `urn:ietf:params:oauth:token-type:id_token` (requiring non-empty `id_token`) and `urn:ietf:params:oauth:token-type:saml2` (requiring non-empty `saml_response`). Rejects all other token types with permanent `CredentialsError.parseError`.
  - Never includes raw `id_token`, `saml_response`, or full stdout JSON in error descriptions.

---

## Error Classification & Security Considerations

All errors integrate with `ClassifiedAuthError` / `TokenErrorDisposition` so `TokenCache`, `RetryEngine`, and `GoogleGax` transport retry/resume loops behave consistently:

| Failure Mode | Error Type | Disposition |
|---|---|---|
| Invalid JSON, missing fields, invalid `tokenURL`/`impersonationURL`, bad `timeout`, empty `audience`/`path`, non-workforce `workforcePoolUserProject`, malformed `universeDomain` | `CredentialsError.parseError` | `.permanent` |
| Unsupported `environment_id` (e.g., `aws2`), unsupported `certificate` source, `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES != "1"` | `CredentialsError.notSupported` | `.permanent` |
| Missing or unreadable `FileCredentialSource` token file | `CredentialsError.cannotLoadFile` | `.permanent` |
| Malformed JSON or missing token field in file, URL response, AWS IMDS credentials, `output_file`, or executable stdout | `CredentialsError.parseError` (wrapped in `.cannotFetchToken` at fetch time) | `.permanent` |
| HTTP 4xx (except 408, 429) from URL source, AWS IMDS, STS, or IAM Credentials | `AuthHTTPError.unsuccessfulResponse` (wrapped in `.cannotFetchToken`) | `.permanent` |
| HTTP 408, 429, 5xx, or transient network errors from URL source, AWS IMDS, STS, or IAM Credentials | `AuthHTTPError` (wrapped in `.cannotFetchToken`) | `.retryable` |
| Executable timeout, non-zero exit code, `success == false` with `code`/`message`, or expired token from fresh execution | `ExecutableError` (wrapped in `.cannotFetchToken`) | `.retryable` |
| Swift `Task` cancellation during any I/O, HTTP request, or subprocess run | `CancellationError` | `.uncached` |

### Untrusted External Credential Configurations

Consistent with [endpoint_resolution.md](../../../doc/design/endpoint_resolution.md) and Google's [externally-sourced credentials security guidance](https://cloud.google.com/docs/authentication/external/externally-sourced-credentials), `GoogleAuth` documents clearly on `ExternalAccountConfig(configurationJSON:)` and `ADC` that applications accepting external account JSON files from untrusted sources must validate URLs, file paths, and executable configurations before passing them to the SDK.

---

## Alternatives Considered

### 1. Separate `ExternalAccountJSONConfig` + New `CredentialsConfiguration` Case vs. `ExternalAccountConfig(configurationJSON:) throws`
We considered adding `ExternalAccountJSONConfig(configurationJSON: Data)` + `CredentialsConfiguration.externalAccountJSON(_:)` to mirror `ServiceAccountConfig(keyJSON:)` and `UserConfig(keyJSON:)`. We chose `ExternalAccountConfig(configurationJSON: Data) throws` so `CredentialsConfiguration` retains a single `.externalAccount(_:)` case, callers can inspect or mutate decoded fields (such as clearing `tokenURL` or adding `delegates`) via `.with { ... }`, and `ExternalAccountParser` shares the exact same parser.

### 2. Flat Tuple Associated Values on `CredentialSource` vs. Struct-Wrapped Cases
Issue [#966](https://github.com/googleapis/google-cloud-swift/issues/966) originally sketched `.file(path:format:)` and `.url(url:headers:format:)`. We chose struct-wrapped cases (`.file(FileCredentialSource)`, `.url(URLCredentialSource)`, `.aws(AWSCredentialSource)`, `.executable(ExecutableCredentialSource)`) so future optional fields (e.g., per-source HTTP timeouts or custom AWS credential providers) remain non-breaking (Rule **I7**), and `URLCredentialSource` encapsulates header value redaction.

### 3. Flat Impersonation Properties vs. Nested `ServiceAccountImpersonation` Struct
Flat properties (`targetPrincipal`, `serviceAccountImpersonationURL`, `delegates`, `serviceAccountImpersonationLifetime`) allow invalid combinations at compile time (both target forms set, or orphaned `delegates`/`lifetime`). Nesting them in `ServiceAccountImpersonation` with `Target` (`.principal` vs. `.url`) makes invalid states unrepresentable (Rule **I6**) and mirrors `AuthServiceEndpoint`'s `.service` vs. `.fixed` split.

### 4. Literal `"https://sts.{universe_domain}/v1/token"` Template Recognition in JSON
`gcloud` always emits concrete URLs in JSON files; placeholder strings (`{universe_domain}`, `{UNIVERSE_DOMAIN}`, `UNIVERSE_DOMAIN`) are language-specific internal constructor defaults in Python, Java, and Go rather than a standard JSON wire format. Keeping only omitted/empty `token_url` as `.service("sts", path: "/v1/token")` and all non-empty `token_url` strings as `.fixed(...)` aligns strictly with [endpoint_resolution.md](../../../doc/design/endpoint_resolution.md).

### 5. `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` Checked Before vs. After `output_file`
Checking `output_file` first (as Go and Rust do) allows reading a pre-populated cache file without enabling executables, but permits an untrusted external-account JSON to probe arbitrary local files when executables are disabled. Checking the environment variable first follows AIP-4117's step order and Python's implementation.

### 6. Host Allowlist (`169.254.169.254` / `fd00:ec2::254`) on AWS IMDS URLs
AIP-4117 mentions restricting AWS IMDS URLs to link-local EC2 metadata IPs, while Go, Python, and Rust all omit that host restriction to support EC2 metadata proxies (`kube2iam`, local emulators) and avoid brittle host allowlists in auth libraries. Following Go, Python, Rust, and [endpoint_resolution.md](../../../doc/design/endpoint_resolution.md), we perform structural `http`/`https` validation on IMDS URLs and `https`-only validation on `regional_cred_verification_url`.

### 7. Strict `workforcePoolUserProject` vs. `quotaProjectID` Separation
Preserving `workforcePoolUserProject` as a fallback for `x-goog-user-project` would conflict with Java, Python, Go, and Rust (where `workforce_pool_user_project` is strictly an STS `options.userProject` parameter) and create inconsistent behavior between direct and impersonated workforce pool credentials. Separating them cleanly pre-1.0 aligns Swift with all four sibling SDKs.

---

## Phased Implementation & Testing Plan

Each PR is small, independently testable, and mergeable to `main`:

| PR | Scope & Linked Issues | Key Deliverables |
|---|---|---|
| **PR 0** | Design doc (Part of `#1261`) | This document (`pkgs/swift-google-auth/docs/EXTERNAL_ACCOUNT_DESIGN.md`). |
| **PR 1** | WIF SA Impersonation & Quota Project (`#1656`, `#86`) | `quotaProjectID`, `ServiceAccountImpersonation`, `ExternalAccountCredentials` impersonation chaining via `ImpersonatedCredentials`, strict `workforcePoolUserProject` separation, enable 4 disabled tests from `#86`, custom universe tests, update `doc/design/universe_domain.md`. |
| **PR 2** | File & URL Credential Sources (`#966`) | `SubjectTokenType.saml2`, `CredentialSourceFormat`, `FileCredentialSource`, `URLCredentialSource` (redacted), `SubjectTokenFormatParser`, `FileSubjectTokenProvider`, `URLSubjectTokenProvider`, unit & public-API tests. |
| **PR 3** | ADC & External Account JSON (`#1657`) | `ExternalAccountData`, `ExternalAccountConfig(configurationJSON:)`, `ExternalAccountParser` registered in `ADC.swift`, `environment` plumbing, nested `impersonated_service_account` tests, ADC & universe domain override tests, DocC updates. |
| **PR 4** | AWS (`aws1` / IMDSv2 / SigV4) (`#1658`) | `swift-crypto` direct dependency, `AuthHTTPClient.putString`, `SubjectTokenType.aws4Request`, `AWSCredentialSource`, `AWSSigV4Signer`, `AWSSubjectTokenProvider`, JSON wiring, golden SigV4 vector & IMDSv2/env/custom-universe tests. |
| **PR 5** | Executable (Pluggable Auth) & Final Docs (`#1660`, `#1261`) | `ExecutableCredentialSource`, `CommandLineParser`, `ExecutableRunner` / `ProcessExecutableRunner`, `ExecutableSubjectTokenProvider`, JSON wiring, security gate / cache / timeout / subprocess / custom-universe tests, final `@Snippet` & DocC updates. |

### Verification Per PR

1. `env GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true swift test -Xswiftc -warnings-as-errors --package-path pkgs/swift-google-auth`
2. `env GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true swift test -Xswiftc -warnings-as-errors --package-path pkgs/swift-google-gax` (whenever public or `@_spi` types change)
3. `./ci/lint.sh pr`
4. Plain `import GoogleAuth` public API tests (`Tests/ExternalAccountPublicAPITests.swift`) verifying every new public type, enum case, and error path without `@testable import`.

---

## References

- [AIP-4117: External Account Credentials (Workload Identity Federation)](https://google.aip.dev/auth/4117)
- [AIP-4110: Application Default Credentials](https://google.aip.dev/auth/4110)
- [RFC 8693: OAuth 2.0 Token Exchange](https://datatracker.ietf.org/doc/html/rfc8693)
- [AWS Signature Version 4 Signing Process](https://docs.aws.amazon.com/general/latest/gr/signature-version-4.html)
- [Validate credential configurations from external sources](https://cloud.google.com/docs/authentication/external/externally-sourced-credentials)
- [Universe Domain Support Design](../../../doc/design/universe_domain.md)
- [Endpoint Resolution and Hostname Rules](../../../doc/design/endpoint_resolution.md)
- [How-To Guide: Designing Hand-written Client APIs](../../../doc/contributor/howto-guide-handwritten-client-api.md)
