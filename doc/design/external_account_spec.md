# Specification: External Account Credentials (Workload & Workforce Identity Federation) for `GoogleAuth`

**Issue:** [googleapis/google-cloud-swift#1261](https://github.com/googleapis/google-cloud-swift/issues/1261) (sub-issues [#1656](https://github.com/googleapis/google-cloud-swift/issues/1656), [#86](https://github.com/googleapis/google-cloud-swift/issues/86), [#966](https://github.com/googleapis/google-cloud-swift/issues/966), [#1657](https://github.com/googleapis/google-cloud-swift/issues/1657), [#1658](https://github.com/googleapis/google-cloud-swift/issues/1658), [#1660](https://github.com/googleapis/google-cloud-swift/issues/1660), [#1811](https://github.com/googleapis/google-cloud-swift/issues/1811))
**Status:** Proposed
**Related Documents:**
- [External Account Design](external_account_design.md)
- [Universe Domain Support Design](universe_domain.md)
- [Endpoint Resolution and Hostname Rules](endpoint_resolution.md)
- [How-To Guide: Designing Hand-written Client APIs](../contributor/howto-guide-handwritten-client-api.md)
- [AIP-4117: External Account Credentials](https://google.aip.dev/auth/4117)
- [AIP-4110: Application Default Credentials](https://google.aip.dev/auth/4110)
- [RFC 8693: OAuth 2.0 Token Exchange](https://datatracker.ietf.org/doc/html/rfc8693)

---

## 1. Scope, Normative Conventions, and Compatibility

This specification defines the normative public API, universe-domain and endpoint resolution rules, project attribution semantics, two-tier impersonation and caching architecture, JSON/ADC decoding, credential source mechanics (File, URL, AWS `aws1`, Executable/Pluggable Auth, X.509 Certificate/mTLS), error classification and `TokenCache` latching contract, security hygiene invariants, and required verification matrix for External Account Credentials in `GoogleAuth` (`pkgs/swift-google-auth`).

The key words `MUST`, `MUST NOT`, `REQUIRED`, `SHALL`, `SHALL NOT`, `SHOULD`, `SHOULD NOT`, `RECOMMENDED`, `MAY`, and `OPTIONAL` in this document are to be interpreted as described in [RFC 2119](https://datatracker.ietf.org/doc/html/rfc2119).

### 1.1 Swift 6 and Safety Constraints

1. All modified and newly added Swift files in `pkgs/swift-google-auth` MUST compile under Swift 6 (`swift-tools-version: 6.2`) with `ExistentialAny`, `InternalImportsByDefault`, `MemberImportVisibility`, `NonisolatedNonsendingByDefault`, `.strictMemorySafety()`, and `-warnings-as-errors`.
2. Thread-safe mutable state in `Sendable` reference types MUST use `Synchronization.Mutex` or `Synchronization.Atomic` (or Swift `actor`s). Implementations MUST NOT introduce `NSLock`, `DispatchQueue` locks, or `@unchecked Sendable`.
3. `public import` MUST ONLY be used where types from the imported module appear in the target's public API surface or `@inlinable` code.
4. Internal implementation details MUST remain `internal` (default access); implementations MUST NOT elevate visibility to `public`, `package`, or `@_spi` solely to facilitate unit testing.

### 1.2 Compatibility, Dependencies, and Pre-1.0 Behavioral Cleanup

1. All new public types, properties, cases, and initializers on `ExternalAccountConfig` MUST be purely additive with respect to existing `Credentials`, `CredentialsConfiguration`, `ADCConfig`, and `SubjectTokenProvider` signatures. Converting `ExternalAccountConfig`'s stored properties (`credentialSource`, `audience`, `subjectTokenType`) from `public let` to `public var` is source-compatible for Swift Package Manager consumers and aligns with Rule `I7`.
2. **Pre-1.0 Behavioral Fix (`workforcePoolUserProject` vs. `quotaProjectID`):** Previously, `ExternalAccountCredentials.headers()` emitted `x-goog-user-project` from `workforcePoolUserProject` because `quotaProjectID` did not exist. Implementations MUST remove that fallback and emit `x-goog-user-project` exclusively from `quotaProjectID` (Section 3.3), matching `google-auth-library-java`, `google-auth-library-python`, `google-cloud-go`, and `google-cloud-rust`.
3. **Crypto & TLS Dependencies:** `pkgs/swift-google-auth/Package.swift` MUST declare direct dependencies on `.package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0")` (`Crypto` on `GoogleAuth` for AWS Signature Version 4 HMAC-SHA256 / SHA256 signing) and `.package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.31.0")` (`NIOSSL` on `GoogleAuth` alongside `NIOPosix` from `swift-nio` for X.509 mTLS PEM/DER parsing and request-scoped NIOSSL client configuration), adding zero new external packages to the `GoogleAuth` library target's resolved dependency graph (`vapor/jwt-kit` and `async-http-client` already resolve both; `swift-asn1` and `swift-certificates` are used only by `GoogleAuthTests`).

---

## 2. Public API Surface

All new public APIs MUST comply with `doc/contributor/howto-guide-handwritten-client-api.md` (`E1`–`E10`, `I1`–`I7`, `K1`–`K4`, `Doc1`–`Doc7`).

### 2.1 `ExternalAccountConfig` Additions

In `pkgs/swift-google-auth/Sources/GoogleAuth/ExternalAccountConfig.swift` and `ExternalAccountConfig+JSON.swift`:

```swift
public struct ExternalAccountConfig: Sendable {
  /// Defines how the external subject token is supplied.
  ///
  /// Both `description` and `debugDescription` redact programmatic ``SubjectTokenProvider``
  /// instances and delegate to redacted descriptions for built-in credential sources.
  ///
  /// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
  ///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
  ///   clause in `switch` statements.
  public enum CredentialSource: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The subject token is resolved programmatically via a custom callback.
    case programmatic(subjectTokenProvider: any SubjectTokenProvider)

    /// The subject token is read from a local file on each refresh.
    case file(FileCredentialSource)

    /// The subject token is fetched via HTTP `GET` from a configured endpoint on each refresh.
    case url(URLCredentialSource)

    /// The subject token is an AWS Signature Version 4 signed `GetCallerIdentity` request.
    case aws(AWSCredentialSource = AWSCredentialSource())

    /// The subject token is produced by executing an external command (Pluggable Auth).
    case executable(ExecutableCredentialSource)

    /// The subject token is an X.509 certificate chain exchanged over mutual TLS.
    case certificate(CertificateCredentialSource = CertificateCredentialSource())

    public var description: String { get }
    public var debugDescription: String { get }
  }

  public var credentialSource: CredentialSource
  public var audience: String
  public var subjectTokenType: SubjectTokenType

  /// Optional Google Cloud project ID used for billing and quota attribution (`x-goog-user-project`).
  ///
  /// When non-empty, attached as the `x-goog-user-project` HTTP header on outgoing Google Cloud
  /// API requests for both workload and workforce identity pools, whether direct or impersonated.
  /// Never sent in STS `options` or on the intermediate STS-to-IAM impersonation request.
  public var quotaProjectID: String? = nil

  /// Optional service account impersonation configuration applied after STS token exchange.
  public var serviceAccountImpersonation: ServiceAccountImpersonation? = nil

  /// Parses an AIP-4117 `"type": "external_account"` JSON credential configuration payload.
  ///
  /// This initializer performs no filesystem I/O, network requests, or subprocess execution, so
  /// callers can inspect the parsed ``credentialSource``, ``tokenURL``, and
  /// ``serviceAccountImpersonation`` before passing the configuration to ``Credentials``.
  ///
  /// > Important: Applications accepting credential configurations from untrusted external sources
  /// > must validate them (including URLs, file paths, and executable configurations) before calling
  /// > ``Credentials/init(configuration:)``. See
  /// > https://cloud.google.com/docs/authentication/external/externally-sourced-credentials.
  ///
  /// - Parameter configurationJSON: Raw UTF-8 JSON bytes of the `"external_account"` configuration.
  /// - Throws: ``CredentialsError/parseError(_:)`` if the JSON is malformed or missing required
  ///   fields, or ``CredentialsError/notSupported(_:)`` if `credential_source` specifies an
  ///   unsupported source type.
  public init(configurationJSON: Data) throws
}
```

Normative requirements for `ExternalAccountConfig`:
- `ExternalAccountConfig` and its newly added nested config structs MUST NOT conform to `Codable` (`E5`).
- All non-JSON programmatic initializers on `ExternalAccountConfig` and its nested config structs MUST NOT `throw` (`E3`, `E4`); validation of programmatic configurations occurs when constructing `Credentials` / `ExternalAccountCredentials`.
- All stored configuration properties on `ExternalAccountConfig` and its newly added nested config structs MUST be `public var` so callers can mutate any field inside `.with { ... }` (`I7`).
- `CredentialSource.description` and `CredentialSource.debugDescription` MUST format `.programmatic` as `"CredentialSource.programmatic(subjectTokenProvider: SubjectTokenProvider)"` (never reflecting caller-supplied provider internals) and MUST delegate to redacted `debugDescription` values for the other cases.
- `ExternalAccountConfig(configurationJSON:)` MUST perform no disk I/O, HTTP calls, or subprocess launches; it MUST eagerly validate required JSON fields, structural URL rules, `credential_source` format, `client_secret`-requires-`client_id`, `workforce_pool_user_project` audience constraint, impersonation lifetime `[1, 43_200]`, executable command syntax, and executable `timeout_millis` `[5_000, 120_000]`, throwing `CredentialsError.parseError` or `CredentialsError.notSupported`.
- `ExternalAccountConfig.workforcePoolUserProject`'s docstring MUST document that it is passed only to STS (`options={"userProject": ...}`) and is never emitted as `x-goog-user-project`.

### 2.2 `ServiceAccountImpersonation`

```swift
extension ExternalAccountConfig {
  /// Configuration for impersonating a Google Cloud service account after STS token exchange.
  public struct ServiceAccountImpersonation: Sendable, Hashable {
    /// Identifies the target of the service account impersonation request.
    ///
    /// - Note: New cases may be added in minor or patch releases. Handle unexpected cases using
    ///   `@unknown default:`.
    public enum Target: Sendable, Hashable {
      /// Target service account email or resource name (`projects/{project}/serviceAccounts/{principal}`).
      ///
      /// Calls `https://iamcredentials.<universeDomain>/v1/<resourceName>:generateAccessToken`.
      case principal(String)

      /// Explicit fixed `https` IAM Credentials `:generateAccessToken` endpoint URL override.
      ///
      /// Must be a valid `https` URL with a non-root path and no userinfo, query, or fragment.
      /// Used verbatim without universe-domain substitution or `Host` header rewriting.
      case url(URL)
    }

    public var target: Target
    public var delegates: [String] = []
    public var lifetime: Duration = .seconds(3600)

    public init(target: Target)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }
}
```

Normative requirements:
- `Target` MUST make specifying both a principal and an explicit URL unrepresentable at compile time (`I6`).
- `ServiceAccountImpersonation` MUST expose a single `init(target: Target)` initializer (without redundant per-case convenience initializers), matching `ExternalAccountConfig(credentialSource:...)` so callers holding an opaque `Target` value can construct `ServiceAccountImpersonation` without switching over a non-frozen enum.
- `lifetime` MUST default to `.seconds(3600)` and MUST be validated by `ImpersonatedCredentials` / JSON parsing to lie within `1...43_200` seconds.

### 2.3 `CredentialSourceFormat`, `FileCredentialSource`, and `URLCredentialSource`

```swift
extension ExternalAccountConfig {
  /// Specifies how a subject token is extracted from a file or HTTP response body.
  ///
  /// - Note: New cases may be added in minor or patch releases. Handle unexpected cases using
  ///   `@unknown default:`.
  public enum CredentialSourceFormat: Sendable, Hashable {
    /// Plain-text UTF-8 subject token (leading and trailing whitespace and newlines trimmed).
    case text

    /// JSON object containing the subject token string under `subjectTokenFieldName`.
    case json(subjectTokenFieldName: String)
  }

  /// Configuration for reading a third-party subject token from a local file on each refresh.
  public struct FileCredentialSource: Sendable, Hashable {
    public var path: String
    public var format: CredentialSourceFormat = .text

    public init(path: String)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }

  /// Configuration for fetching a third-party subject token via HTTP `GET`.
  ///
  /// Both `description` and `debugDescription` redact header values so bearer tokens or
  /// authorization secrets in ``headers`` are never leaked into logs.
  public struct URLCredentialSource: Sendable, Hashable,
    CustomStringConvertible, CustomDebugStringConvertible
  {
    public var url: URL
    public var headers: [String: String] = [:]
    public var format: CredentialSourceFormat = .text

    public init(url: URL)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self

    public var description: String { get }
    public var debugDescription: String { get }
  }
}
```

Normative requirements:
- `URLCredentialSource.description` and `URLCredentialSource.debugDescription` MUST redact every value in `headers` (rendering `"[redacted]"` with deterministically sorted keys) so bearer tokens and custom authorization headers never leak via reflection or logging.

### 2.4 `AWSCredentialSource`

```swift
extension ExternalAccountConfig {
  /// Configuration for AWS Workload Identity Federation (`aws1`).
  ///
  /// By default, ``regionURL``, ``securityCredentialsURL``, and ``imdsV2SessionTokenURL`` are
  /// `nil`, so programmatic `.aws()` resolves AWS region and credentials solely from environment
  /// variables (`AWS_REGION`/`AWS_DEFAULT_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
  /// `AWS_SESSION_TOKEN`) without probing `169.254.169.254`. Workloads running on EC2 instances
  /// without AWS environment variables must configure the EC2 IMDS URLs or load a `gcloud` JSON
  /// configuration.
  public struct AWSCredentialSource: Sendable, Hashable,
    CustomStringConvertible, CustomDebugStringConvertible
  {
    /// Default AWS regional STS `GetCallerIdentity` URL template.
    public static let defaultRegionalCredentialVerificationURLTemplate =
      "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"

    public var regionalCredentialVerificationURLTemplate: String =
      defaultRegionalCredentialVerificationURLTemplate
    public var regionURL: URL? = nil
    public var securityCredentialsURL: URL? = nil
    public var imdsV2SessionTokenURL: URL? = nil

    public init()

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self

    public var description: String { get }
    public var debugDescription: String { get }
  }
}
```

Normative requirements:
- `AWSCredentialSource` MUST NOT expose the JSON discriminator `environment_id` as a mutable property (`I1`, `I6`); `"aws1"` vs. unsupported `"aws<suffix>"` validation occurs during JSON decoding in `ExternalAccountConfig(configurationJSON:)`.
- `regionalCredentialVerificationURLTemplate` MUST NOT abbreviate `Credential` to `Cred` (`I1`).
- Acronyms MUST be uniformly cased (`regionalCredentialVerificationURLTemplate`, `regionURL`, `securityCredentialsURL`, `imdsV2SessionTokenURL`) per Rule `I2`.
- In JSON decoding for `"environment_id": "aws1"`:
  - `"regional_cred_verification_url"` MUST map to `AWSCredentialSource.regionalCredentialVerificationURLTemplate`.
  - `"region_url"` MUST map to `AWSCredentialSource.regionURL`.
  - `"url"` MUST map to `AWSCredentialSource.securityCredentialsURL`.
  - `"imdsv2_session_token_url"` MUST map to `AWSCredentialSource.imdsV2SessionTokenURL`.

### 2.5 `ExecutableCredentialSource`

```swift
extension ExternalAccountConfig {
  /// Configuration for executable-sourced (Pluggable Auth) credentials.
  public struct ExecutableCredentialSource: Sendable, Hashable {
    /// Default execution timeout (30 seconds).
    public static let defaultTimeout: Duration = .seconds(30)

    /// Minimum allowed execution timeout (5 seconds).
    public static let minimumTimeout: Duration = .seconds(5)

    /// Maximum allowed execution timeout (120 seconds).
    public static let maximumTimeout: Duration = .seconds(120)

    public var command: String
    public var timeout: Duration = defaultTimeout
    public var outputFile: String? = nil

    public init(command: String)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }
}
```

### 2.6 `CertificateCredentialSource`

```swift
extension ExternalAccountConfig {
  /// Configuration for X.509 certificate (mTLS) Workload Identity Federation credentials.
  public struct CertificateCredentialSource: Sendable, Hashable {
    /// Selects where the workload certificate configuration file (`certificate_config.json`)
    /// is loaded from.
    ///
    /// - Note: New cases may be added in minor or patch releases. Handle unexpected cases using
    ///   `@unknown default:`.
    public enum ConfigurationSource: Sendable, Hashable {
      /// Resolves the certificate configuration file automatically from
      /// `GOOGLE_API_CERTIFICATE_CONFIG`, `$CLOUDSDK_CONFIG/certificate_config.json`, or the
      /// platform well-known `gcloud` location.
      case defaultConfiguration

      /// Reads the workload certificate configuration JSON file from an explicit filesystem path.
      case file(String)
    }

    public var configurationSource: ConfigurationSource
    public var trustChainPath: String? = nil

    public init(configurationSource: ConfigurationSource = .defaultConfiguration)

    @inlinable
    public func with(_ configure: (inout Self) throws -> Void) rethrows -> Self
  }
}
```

Normative requirements:
- `ConfigurationSource` MUST make specifying both `use_default_certificate_config` and an explicit `certificate_config_location` unrepresentable at compile time (`I6`).
- `CertificateCredentialSource` MUST NOT conform to `Codable` (`E5`), and `init(configurationSource:)` MUST NOT `throw` (`E3`, `E4`).
- Programmatic callers targeting X.509 mTLS MUST set `ExternalAccountConfig.tokenURL` (for example, `https://sts.mtls.googleapis.com/v1/token`) and, when impersonating, `ServiceAccountImpersonation.Target.url(_:)` (for example, `https://iamcredentials.mtls.googleapis.com/v1/...:generateAccessToken`) explicitly, matching Go, Java, Python, and Node.js.

### 2.7 `SubjectTokenType` Constants

```swift
extension ExternalAccountConfig.SubjectTokenType {
  /// A SAML 2.0 assertion (`urn:ietf:params:oauth:token-type:saml2`).
  public static let saml2: Self = "urn:ietf:params:oauth:token-type:saml2"

  /// An AWS Signature Version 4 signed `GetCallerIdentity` request
  /// (`urn:ietf:params:aws:token-type:aws4_request`).
  public static let aws4Request: Self = "urn:ietf:params:aws:token-type:aws4_request"

  /// An X.509 certificate chain exchanged over mutual TLS
  /// (`urn:ietf:params:oauth:token-type:mtls`).
  public static let mtls: Self = "urn:ietf:params:oauth:token-type:mtls"
}
```

---

## 3. Universe Domain, Endpoint Resolution, and Project Attribution

### 3.1 Universe Domain Precedence and Validation

All external account flows MUST comply with [universe_domain.md](universe_domain.md) and [endpoint_resolution.md](endpoint_resolution.md):

1. `GoogleAuth` MUST NOT consult `GOOGLE_CLOUD_UNIVERSE_DOMAIN` (that environment variable governs client transports only).
2. **Programmatic resolution:** `ExternalAccountCredentials` MUST resolve `_UniverseDomain.resolveAuth(configured: config.universeDomain)`, normalizing `nil` or `""` to `"googleapis.com"`.
3. **Top-level ADC resolution:** `ExternalAccountParser` MUST allow a non-nil `ADCConfig.universeDomain` override to take precedence over JSON `"universe_domain"` (matching `ServiceAccountCredentials`, Go, and Rust).
4. **Nested `impersonated_service_account` resolution:** `ImpersonatedServiceAccountParser` MUST enforce conflict rejection across explicit `ADC` override, outer `"universe_domain"`, and `source_credentials["universe_domain"]`, then pass any explicit `universeDomain` (or `nil` when neither the `ADC` override nor the outer JSON specifies one, so `ExternalAccountParser` can resolve its own `"universe_domain"`) into `ExternalAccountParser.parse(...)`.
5. **Transport validation:** `ExternalAccountCredentials.universeDomain()` MUST return `effectiveUniverse` in both direct and impersonated modes so `validateUniverseDomain(_:)` enforces exact case-sensitive `==` equality before `GoogleGax` / `GoogleGaxGRPC` attaches headers.

### 3.2 Endpoint Resolution Rules

| Endpoint | Resolution & Validation Rule |
| :--- | :--- |
| **STS `tokenURL` / JSON `"token_url"`** | When `nil` or `""`: MUST use `AuthServiceEndpoint.service("sts", path: "/v1/token")`, resolving to `https://sts.<effectiveUniverse>/v1/token` (with RFC 1123 DNS-label validation preserving case). Any non-empty URL MUST be validated via `AuthServiceEndpoint.fixed(..., settingName:)` (`https`-only, no userinfo, fragment, or percent-encoded host) and sent **verbatim** without universe substitution, `{universe_domain}` template interpolation, or `Host` header rewriting. |
| **Impersonation `.principal(String)`** | MUST delegate to `ImpersonatedCredentials(..., universeDomain: effectiveUniverse.rawValue)`, constructing `AuthServiceEndpoint.service("iamcredentials", path: "/v1/<resourceName>:generateAccessToken")` -> `https://iamcredentials.<effectiveUniverse>/v1/...:generateAccessToken`. |
| **Impersonation `.url(URL)` / JSON `"service_account_impersonation_url"`** | MUST be validated via `AuthServiceEndpoint.fixed(..., settingName: "service_account_impersonation_url", requireNonRootPath: true, allowQuery: false)` and sent **verbatim**. `ImpersonatedTokenProvider` MUST validate `sourceCredentials.validateUniverseDomain(effectiveUniverse)` before attaching the STS token. |
| **Workforce pool audiences** | `isValidWorkforcePoolAudience(_:)` MUST accept `//iam.<any-universe>/locations/{location}/workforcePools/{pool}/providers/{provider}` (requiring `host.lowercased().hasPrefix("iam.")`, non-empty suffix, no scheme/userinfo/port/query/fragment) and relative `locations/{location}/workforcePools/{pool}/providers/{provider}`. |
| **AWS (`aws1`) endpoints** | AWS STS (`sts.{region}.amazonaws.com`) and EC2 IMDS URLs MUST NOT undergo Google universe-domain substitution. The signed `x-goog-cloud-target-resource` header MUST carry `audience` verbatim. |
| **External URL source (`credential_source.url`)** | MUST allow `http` and `https` schemes (e.g., Azure IMDS `http://169.254.169.254/...`), MUST reject other schemes, userinfo, fragment, empty/bracket-only/percent-encoded hosts, and MUST NOT undergo Google universe-domain substitution. |
| **Executable `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL`** | Extracted from `.principal` (trailing segment of normalized resource name) or `.url` (`URLComponents.path` matching `projects/<project>/serviceAccounts/<principal>:generateAccessToken`) in a host-agnostic manner across `googleapis.com`, custom universes, regional `.rep.`, PSC, and proxy URLs. |

### 3.3 Quota Project vs. Workforce Pool User Project

| Mechanism | Source & Precedence | Where Sent | Normative Constraints |
| :--- | :--- | :--- | :--- |
| **STS `options={"userProject": ...}`** | `nonEmpty(workforcePoolUserProject)` | Embedded in RFC 8693 STS `POST` form body | MUST ONLY be set when `audience` passes `isValidWorkforcePoolAudience` (otherwise `CredentialsError.parseError`). MUST NOT be sent when `clientAuthentication != nil`. MUST NEVER be emitted as `x-goog-user-project`. |
| **Intermediate STS → IAM `:generateAccessToken` (for `ExternalAccountConfig.serviceAccountImpersonation`)** | None | Intermediate IAM request | `STSCredentialsProvider` MUST emit `Authorization: <tokenType> <stsToken>` **only** and MUST NOT emit `x-goog-user-project`. (Note: When `"external_account"` is nested inside a separate `"impersonated_service_account"` JSON, header forwarding is governed by `ImpersonatedServiceAccountParser` / `ImpersonatedTokenProvider`.) |
| **Outgoing `x-goog-user-project` HTTP header** | `nonEmpty(quotaProjectID)` (ADC precedence: `GOOGLE_CLOUD_QUOTA_PROJECT` → `ADCConfig.quotaProjectID` → JSON `quota_project_id`) | Outgoing GCP API `AuthHeaders` | MUST be attached in both direct and impersonated modes, across workload and workforce pools, when non-empty. MUST NEVER fall back to `workforcePoolUserProject`. |

---

## 4. Two-Tier Impersonation and Token Caching

`ExternalAccountCredentials` MUST represent its active token-acquisition backend as:

```swift
private enum Backend: Sendable {
  case direct(TokenCache<BoundAccessToken, ContinuousClock>)
  case impersonated(ImpersonatedCredentials)
}
```

1. **Direct mode (`serviceAccountImpersonation == nil`):**
   - `ExternalAccountTokenProvider` requests `effectiveScopes` (defaulting to `[ExternalAccountConfig.defaultScope]` when `scopes` is empty) from STS and caches the resulting `BoundAccessToken` (pairing the minted `AccessToken` with any mTLS client `TLSConfiguration`) in `stsCache` (`TokenCache<BoundAccessToken, ContinuousClock>` configured with `isRetryable: AuthHTTPError.isRetryable` and `shouldCachePermanentError: AuthHTTPError.shouldCachePermanentError`).
   - `headers()` returns `[("Authorization", "\(token.tokenType) \(token.token)")]`, appending `("x-goog-user-project", project)` if `quotaProjectID` is non-empty.
   - `accessToken()` returns `try await cache.token().accessToken`.
2. **Impersonated mode (`serviceAccountImpersonation != nil`):**
   - `ExternalAccountTokenProvider` MUST request `scopes = ["https://www.googleapis.com/auth/iam"]` (least-privilege scope per AIP-4117) and cache the STS `BoundAccessToken` in `stsCache`.
   - `ExternalAccountCredentials` wraps `stsCache` in a private `STSCredentialsProvider: CredentialsProvider` whose `headers()` / `headersWithTLSConfiguration()` returns ONLY `Authorization` (never `x-goog-user-project`) alongside the token's bound `TLSConfiguration`, and whose `universeDomain()` returns `effectiveUniverse`.
   - `ExternalAccountCredentials` constructs `ImpersonatedCredentials` with `sourceCredentials: stsSource`, either `targetPrincipal:` (for `.principal`) or `impersonationURLString:` (for `.url`), `delegates`, `scopes: effectiveScopes`, `lifetime`, `quotaProjectID: effectiveQuotaProjectID`, `universeDomain: effectiveUniverse.rawValue`, `httpClient`, and `retryConfiguration ?? .defaultConfiguration`.
   - `headers()` delegates to `impersonated.headers()` and `accessToken()` delegates to `impersonated.accessToken()`.
   - When the outer impersonated token expires while the inner STS token remains valid, `ImpersonatedCredentials` MUST reuse the cached STS token without invoking the underlying `SubjectTokenProvider` or STS endpoint again.

---

## 5. JSON Configuration and Application Default Credentials (ADC)

### 5.1 `ExternalAccountData` Wire Schema

Internal `struct ExternalAccountData: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible` MUST decode AIP-4117 `"type": "external_account"` JSON:

| JSON Key | Required? | Maps To / Rules |
| :--- | :--- | :--- |
| `type` | Required | MUST equal `"external_account"`; otherwise `CredentialsError.parseError`. |
| `audience` | Required | Non-empty string; otherwise `CredentialsError.parseError`. |
| `subject_token_type` | Required | Non-empty string -> `SubjectTokenType(rawValue:)`. |
| `credential_source` | Required | Object disambiguated per Section 5.2. |
| `token_url` | Optional | Omitted/empty -> `nil` (dynamic STS); non-empty -> validated via `AuthServiceEndpoint.fixed(..., settingName: "token_url")`. |
| `quota_project_id` | Optional | `nonEmpty` -> `ExternalAccountConfig.quotaProjectID`. |
| `workforce_pool_user_project` | Optional | `nonEmpty` -> validated against `isValidWorkforcePoolAudience(audience)`. |
| `client_id` / `client_secret` | Optional | Non-empty `client_id` -> `ClientAuthentication(clientID:, clientSecret: nonEmpty(clientSecret))`. Non-empty `client_secret` without `client_id` MUST throw `CredentialsError.parseError`. |
| `service_account_impersonation_url` | Optional | Non-empty -> validated via `AuthServiceEndpoint.fixed(..., requireNonRootPath: true, allowQuery: false)` -> `ServiceAccountImpersonation(target: .url(...))`. |
| `service_account_impersonation.token_lifetime_seconds` | Optional | Applied and validated to lie in `1...43_200` when `service_account_impersonation_url` is non-empty (throws `CredentialsError.parseError` if out of range); ignored when `service_account_impersonation_url` is omitted or empty. |
| `universe_domain` | Optional | `nonEmpty` -> `ExternalAccountConfig.universeDomain`. |

Nested `credential_source` keys: `file`, `url` (maps to `AWSCredentialSource.securityCredentialsURL` when `environment_id == "aws1"`, and to `URLCredentialSource.url` for URL-sourced credentials), `headers`, `format` (`type`, `subject_token_field_name`), `environment_id`, `region_url`, `regional_cred_verification_url` (maps to `AWSCredentialSource.regionalCredentialVerificationURLTemplate`), `imdsv2_session_token_url` (maps to `AWSCredentialSource.imdsV2SessionTokenURL`), `executable` (`command`, `timeout_millis`, `output_file`), and `certificate` (`use_default_certificate_config`, `certificate_config_location`, `trust_chain_path`).

### 5.2 `credential_source` Disambiguation and Mutual Exclusion

`ExternalAccountConfig(configurationJSON:)` MUST reject ambiguous `credential_source` payloads specifying more than one primary source kind (`environment_id`, `executable`, `certificate`, `file`, or standalone `url`) with `CredentialsError.parseError`. The sole exception is `environment_id` + `url`, which coexist in AWS (`"environment_id": "aws1"`) configurations where `url` identifies the EC2 IMDS security-credentials endpoint. Empty string fields (`""`) are treated as unset.

Once a single primary source kind is confirmed:

1. Non-empty `environment_id`:
   - `"aws1"` -> `.aws(AWSCredentialSource)` (validating `regional_cred_verification_url` after `{region}` substitution as an `https` fixed endpoint, and `region_url`, `url` -> `securityCredentialsURL`, and `imdsv2_session_token_url` -> `imdsV2SessionTokenURL` as external `http`/`https` URLs).
   - `"aws<suffix>"` (`hasPrefix("aws") && count > 3`) -> `CredentialsError.notSupported` advising library upgrade.
   - Any other `environment_id` -> `CredentialsError.notSupported`.
2. Non-nil `executable` -> `.executable(ExecutableCredentialSource)` (validating non-empty `command`, quote syntax via `CommandLineParser.split`, and `timeout_millis` in `5_000...120_000` defaulting to `30s`).
3. Non-nil `certificate` -> `.certificate(CertificateCredentialSource)` (enforcing that exactly one of `use_default_certificate_config == true` or non-empty `certificate_config_location` is provided, throwing `CredentialsError.parseError` otherwise; mapping optional non-empty `trust_chain_path`).
4. Non-empty `file` -> `.file(FileCredentialSource)`.
5. Non-empty `url` -> `.url(URLCredentialSource)` (eagerly validating URL structure, header scalars, and format).
6. Otherwise -> `CredentialsError.parseError`.

For `format` on `.file` and `.url`: omitted or empty `type` defaults to `"text"` (case-insensitive). `"json"` requires non-empty `subject_token_field_name`. Any other `type` throws `CredentialsError.parseError`.

### 5.3 `ExternalAccountParser`, ADC, and `Credentials` Environment Threading

1. `ExternalAccountParser` (`static let type = "external_account"`) MUST be registered in `CredentialParserRegistry` during `ADC.isInitialized` setup:
   - Decode `ExternalAccountConfig(configurationJSON: data)`.
   - Apply overrides when present: `nonEmpty(quotaProjectID)` overrides `config.quotaProjectID`; non-nil `universeDomain` overrides `config.universeDomain`; non-empty `scopes` overrides `config.scopes`.
   - Construct `ExternalAccountCredentials(config: config, environment: environment)`.
2. Because `ImpersonatedServiceAccountParser` dispatches `source_credentials` through `CredentialParserRegistry`, `"type": "external_account"` nested inside `"impersonated_service_account"` MUST work automatically.
3. `Credentials.resolveCredentialsProvider` MUST thread its `environment: [String: String]` argument into `Credentials.resolveExternalAccountProvider` (and on to `ExternalAccountCredentials(config:environment:)`) so programmatic `.aws`, `.executable`, and `.certificate` configs honor injected environments in `Credentials(configuration:environment:)`.

---

## 6. Credential Source Mechanics

### 6.1 `SubjectTokenFormatParser`

Shared internal parser for `.file` and `.url`:
- `validate(_ format:)` MUST reject `.json(subjectTokenFieldName: "")` eagerly at initialization with `CredentialsError.parseError`.
- `.text`: Decode UTF-8, trim `.whitespacesAndNewlines`, and throw `CredentialsError.parseError` if empty or invalid UTF-8.
- `.json(subjectTokenFieldName:)`: Decode payload as `GoogleWKT.WKTStruct`, look up `subjectTokenFieldName`, verify the value is `.string(let token)` with `!token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty` (returning non-empty token strings verbatim), and throw `CredentialsError.parseError` otherwise. Error messages MUST NOT interpolate raw file contents or HTTP response bodies.

### 6.2 `FileSubjectTokenProvider`

1. MUST reject empty `path` and invalid `format` eagerly at initialization with `CredentialsError.parseError`.
2. MUST re-read the file from disk on every `subjectToken()` call so rotated projected tokens are picked up on refresh.
3. MUST read at most `maxFileSize` (default `FileSubjectTokenProvider.defaultMaxFileSize`, `1 MB`); files exceeding `maxFileSize` MUST fail with permanent `CredentialsError.parseError` without reading unbounded memory.
4. Missing, unreadable, or I/O-failing files MUST throw permanent `CredentialsError.cannotLoadFile`.

### 6.3 `URLSubjectTokenProvider`

1. MUST validate `url` eagerly at initialization via `validateExternalHTTPURL`: `http` or `https` scheme, non-empty host, not `"[]"`, no userinfo, no fragment, and no percent-encoded host characters.
2. MUST validate every entry in `headers` eagerly: non-empty header name, and neither name nor value may contain `"\r"`, `"\n"`, or `"\0"` checked over `.unicodeScalars` (note: Swift treats `"\r\n"` as a single extended grapheme cluster `Character`, so `.unicodeScalars` inspection is REQUIRED).
3. MUST execute HTTP `GET` via `AuthHTTPClient.getString(url:headers:)` (inheriting `redirectConfiguration: .disallow`, `1 MB` cap, and overall timeout) wrapped in `RetryEngine.retry(configuration: retryConfiguration ?? .defaultConfiguration, isRetryable: AuthHTTPError.isRetryable)`.

### 6.4 `AWSSubjectTokenProvider` and `AWSSigV4Signer`

1. **HTTP PUT support:** Add `AuthHTTPClient.putString(url:headers:timeout:)` for IMDSv2 session token acquisition (inheriting `redirectConfiguration: .disallow`, `1 MB` cap, and response error mapping).
2. **Initialization validation:**
   - `regionalCredentialVerificationURLTemplate` MUST be non-empty and, when `{region}` is substituted with a sample region (e.g. `"us-east-1"`), MUST pass `AuthServiceEndpoint.fixed(..., settingName: "regional_cred_verification_url")` (`https`-only).
   - Non-nil `regionURL`, `securityCredentialsURL`, and `imdsV2SessionTokenURL` MUST pass `URLSubjectTokenProvider.validateExternalHTTPURL` (no link-local host allowlist).
3. **Lazy IMDSv2 Session Token:**
   - Check whether `environment` already supplies **both** region (`AWS_REGION` or `AWS_DEFAULT_REGION`) and credentials (`AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`).
   - Only when at least one IMDS call is needed AND `imdsV2SessionTokenURL != nil`, issue a single `PUT imdsV2SessionTokenURL` with header `x-aws-ec2-metadata-token-ttl-seconds: 300` (retried via `RetryEngine`). Reuse the trimmed non-empty token as `x-aws-ec2-metadata-token` on all IMDS `GET` requests during that refresh.
4. **Region Discovery Precedence:**
   1. `nonEmpty(environment["AWS_REGION"])`
   2. `nonEmpty(environment["AWS_DEFAULT_REGION"])`
   3. `GET regionURL` (with IMDSv2 header if acquired) -> trim whitespace -> if the string ends with an ASCII letter immediately preceded by an ASCII digit (e.g., `us-east-1b`, `us-gov-west-1a`), strip that trailing availability-zone character (leaving `us-east-1` intact). Reject empty region strings and any region that fails `regional_cred_verification_url` endpoint resolution with permanent `CredentialsError.parseError` (without echoing raw IMDS response bodies).
   4. If none available, throw permanent `CredentialsError.parseError`.
5. **Security Credentials Precedence:**
   1. `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` (with optional `AWS_SESSION_TOKEN`) from `environment`.
   2. Otherwise, `GET securityCredentialsURL` -> trim whitespace to obtain non-empty `roleName` (rejecting `"."`, `".."`, `"/"`, `"\\"`, `"?"`, `"#"`, or whitespace with `CredentialsError.parseError`). Trim any trailing `"/"` from `securityCredentialsURL` before appending `/<percent-encoded roleName>`, then `GET` that URL and decode PascalCase JSON (`AccessKeyId`, `SecretAccessKey`, optional `Token`) using a standard `JSONDecoder` (NOT `.convertFromSnakeCase`).
   3. If neither is available, throw permanent `CredentialsError.parseError`.
6. **`AWSSigV4Signer` (`AWS4-HMAC-SHA256`):**
   - Substitute `{region}` in `regionalCredentialVerificationURLTemplate`, verify `https` scheme and valid host, and extract `serviceName` from the first dot-separated host label, stripping a trailing `"-fips"` suffix (e.g., `sts-fips.us-east-1.amazonaws.com` -> `"sts"`).
   - Format UTC timestamp from injected `TimeSource` using POSIX/Gregorian UTC calendar (`amzDate = YYYYMMDD'T'HHMMSS'Z'`, `dateStamp = YYYYMMDD`).
   - Canonicalize URI (empty path -> `"/"`), query parameters (RFC 3986 percent-encoded `(key, value)` pairs sorted lexicographically by `(key, value)`), and lowercased sorted signed headers:
     - `host` (lowercased hostname, omitting the default HTTPS port `:443` while preserving non-default ports)
     - `x-amz-date`
     - `x-amz-security-token` (when session token is non-empty)
     - `x-goog-cloud-target-resource` (`audience`, REQUIRED in `SignedHeaders` per AIP-4117, Go, and Rust)
   - Hash empty `POST` payload (`SHA256("") = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`), derive `kDate -> kRegion -> kService -> kSigning` using `Crypto.HMAC<SHA256>`, and build the `Authorization` header (`AWS4-HMAC-SHA256 Credential=..., SignedHeaders=..., Signature=...`).
   - Serialize `{"url": "<resolvedURL>", "method": "POST", "headers": [{"key": ..., "value": ...}, ...]}` containing `Authorization` alongside all signed headers in deterministic order with `.withoutEscapingSlashes`, then RFC 3986 percent-encode the UTF-8 JSON string as the returned `subject_token`.

### 6.5 `ExecutableSubjectTokenProvider` and `ProcessExecutableRunner`

1. **Initialization validation:**
   - Parse `command` via `CommandLineParser.split` (supporting single quotes, double quotes, and backslash escapes, rejecting empty commands or unterminated quotes/trailing escapes with `CredentialsError.parseError`).
   - Validate `timeout` is within `[ExecutableCredentialSource.minimumTimeout (5s), ExecutableCredentialSource.maximumTimeout (120s)]`, throwing `CredentialsError.parseError` otherwise.
2. **Opt-in security gate (checked first):**
   - On `subjectToken()`, BEFORE checking `outputFile` or spawning a subprocess, verify `environment["GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES"] == "1"`. If unset or any other value, throw permanent `CredentialsError.notSupported`.
3. **Cached `output_file` resolution:**
   - If `outputFile` is non-empty and readable: read up to `1 MB` (exceeding `1 MB` throws permanent `CredentialsError.parseError`).
   - If the file is missing, unreadable, empty, or whitespace-only -> proceed to execute `command`.
   - Parse as v1 JSON (`isOutputFile: true`, requiring `expiration_time` as an integer Unix epoch timestamp in **seconds**, `Int64`).
   - If `version == 1`, `success == true`, valid `token_type` + token, and `expiration_time > now`: return cached token without launching `command`.
   - If `version == 1` and `success == false` (without requiring `code`/`message` in cached `output_file` per AIP-4117) or `expiration_time <= now`: treat cache as stale and proceed to execute `command`.
   - If JSON is malformed, `version != 1`, missing required schema fields on `success == true`, or unsupported `token_type`: throw permanent `CredentialsError.parseError` immediately without launching `command` (per AIP-4117).
4. **Environment variable injection:**
   - Copy `environment` and set:
     - `GOOGLE_EXTERNAL_ACCOUNT_AUDIENCE` = `audience`
     - `GOOGLE_EXTERNAL_ACCOUNT_TOKEN_TYPE` = `subjectTokenType.rawValue`
     - `GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE` = `"0"`
     - `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL` = host-agnostic extracted target principal (ONLY when `serviceAccountImpersonation != nil` and extraction succeeds)
     - `GOOGLE_EXTERNAL_ACCOUNT_OUTPUT_FILE` = `outputFile` (ONLY when `outputFile` is non-empty)
5. **Subprocess runner (`ExecutableRunner` / `ProcessExecutableRunner`):**
   - Abstracted behind internal `protocol ExecutableRunner: Sendable` for deterministic unit testing alongside real POSIX subprocess tests.
   - MUST NOT invoke `/bin/sh -c`; resolves bare executable names (containing no `"/"`) against `environment["PATH"]`.
   - Launches `Foundation.Process` off the Swift cooperative thread pool (`DispatchQueue.global(qos: .userInitiated)`), duplicates pipe read file descriptors as `Sendable` `Int32` values, and drains stdout and stderr concurrently via `FileHandle(fileDescriptor:closeOnDealloc: true)` (maintaining `.strictMemorySafety()` without unsafe raw buffer reads) up to `1 MB` each (draining remaining bytes if exceeded so the child never blocks on a full pipe).
   - Stores `(pid, finished, cancelled, timedOut)` inside `Synchronization.Mutex<ProcessState>` (zero `@unchecked Sendable`).
   - On timeout expiration or Swift `Task` cancellation (`withTaskCancellationHandler`): sends `SIGTERM` to `pid`, then schedules a `100 ms` grace check that sends `SIGKILL` if `!state.finished && state.pid == pid`. (On Linux, `Foundation.Process` launched from `libdispatch` worker threads can inherit `SIGTERM` masked in `SigBlk`; the `100 ms` `SIGKILL` escalation guarantees bounded termination.)
   - Post-exit evaluation order MUST be: `cancelled` (`CancellationError`) -> `timedOut` (`ExecutableError.timedOut`) -> `stdoutCapture.exceededLimit` (permanent `CredentialsError.parseError`, taking precedence over exit status) -> return `ExecutableResult(exitCode:stdout:stderr:)`.
6. **v1 JSON response validation (stdout):**
   - Non-zero exit code -> retryable `ExecutableError.nonZeroExitCode(exitCode)`.
   - Requires `version == 1` and `success: Bool` (permanent `CredentialsError.parseError` otherwise).
   - If `success == false`: requires non-empty `code` and `message` (permanent `CredentialsError.parseError` if missing; otherwise retryable `ExecutableError.unsuccessfulResponse(code:message:)`).
   - If `success == true`:
     - Requires `expiration_time` (Unix epoch seconds, `Int64`) whenever `outputFile` is configured (permanent `CredentialsError.parseError` if missing).
     - Accepts `token_type` of `.jwt` or `.idToken` (requiring non-empty `id_token`) and `.saml2` (requiring non-empty `saml_response`); rejects any other `token_type` with permanent `CredentialsError.parseError`.
     - If `expiration_time` is present and `expiration_time <= now`: throws retryable `ExecutableError.tokenExpired`.

### 6.6 `CertificateSubjectTokenProvider` and mTLS Transport

1. **Initialization validation:**
   - Reject empty `.file("")` configuration path and non-positive `maxFileSize` eagerly at initialization with `CredentialsError.parseError`, and reject unresolvable `.defaultConfiguration` (when `resolveWellKnownCertificateConfigPath(environment:)` returns `nil`) eagerly with `CredentialsError.credentialsNotFound` (performing zero disk I/O).
2. **Workload certificate configuration discovery (`certificate_config.json`):**
   - Resolved at the `ExternalAccountCredentials` initialization boundary via `resolveWellKnownCertificateConfigPath(environment:)`, passing the resolved `configPath: String` directly to `CertificateSubjectTokenProvider`.
   - Provided paths (`.file(path)`, `GOOGLE_API_CERTIFICATE_CONFIG`, `CLOUDSDK_CONFIG`, `cert_path`, `key_path`, and `trust_chain_path`) are passed verbatim to the filesystem APIs without tilde (`~`) or environment-variable expansion.
   - For `.defaultConfiguration`: check in order:
     1. `nonEmpty(environment["GOOGLE_API_CERTIFICATE_CONFIG"])`
     2. `$CLOUDSDK_CONFIG/certificate_config.json` when `CLOUDSDK_CONFIG` is non-empty
     3. `%APPDATA%\gcloud\certificate_config.json` on Windows, or `$HOME/.config/gcloud/certificate_config.json` on POSIX.
   - If none can be resolved, throw permanent `CredentialsError.credentialsNotFound` at initialization.
3. **Config and PEM loading (re-read on every refresh for automatic cert rotation):**
   - Read `certificate_config.json`, `cert_path`, `key_path`, and optional `trust_chain_path` asynchronously off the cooperative pool with the shared `1 MB` bounded file reader (missing/unreadable -> permanent `CredentialsError.cannotLoadFile`; oversized -> permanent `CredentialsError.parseError`).
   - Decode `cert_configs.workload.{cert_path, key_path}` (throwing permanent `CredentialsError.parseError` if `cert_configs`, `workload`, `cert_path`, or `key_path` is missing or empty).
   - Parse PEM certificates via `NIOSSLCertificate.fromPEMBytes` and private key via `NIOSSLPrivateKey(bytes:format:.pem)` with a tracked throwing passphrase callback so encrypted private keys (including PKCS#8 keys encrypted with an empty passphrase) fail fast with permanent `CredentialsError.notSupported` instead of prompting stdin.
   - Validate leaf/private-key matching via an in-memory `NIOSSLContext` (with a single re-read on mismatch to tolerate non-atomic replacement of separate `cert_path` and `key_path` files during rotation), throwing permanent `CredentialsError.parseError` on persistent mismatch.
4. **Subject token JSON array construction:**
   - DER-encode the leaf certificate (`certificates[0]`) and standard Base64-encode it as element `0`.
   - When `trust_chain_path` is configured and non-empty, parse its PEM certificates and append their Base64-encoded DER strings in order. If element `0` of the trust chain equals the leaf certificate, deduplicate it; if the leaf certificate appears at index `>= 1`, throw permanent `CredentialsError.parseError`.
   - Serialize the `[String]` array using `JSONEncoder` with `outputFormatting = [.withoutEscapingSlashes]` so `/` in Base64 is not escaped as `\/`.
5. **Atomic mTLS transport & certificate-bound chained impersonation:**
   - `ExternalAccountTokenProvider` MUST obtain `(subjectToken, tlsConfiguration)` from a single read (`MTLSSubjectTokenProvider.subjectTokenWithTLSConfiguration()`), pass that `tlsConfiguration` into `STSHandler.exchangeToken`, and return a `BoundAccessToken` pairing the minted `AccessToken` and `tlsConfiguration` atomically inside `TokenCache<BoundAccessToken, ContinuousClock>`.
   - When `serviceAccountImpersonation` is configured (or when `ExternalAccountCredentials` is nested inside `ImpersonatedCredentials`), `STSCredentialsProvider` / `ExternalAccountCredentials` MUST override `CredentialsProvider.headersWithTLSConfiguration()` to return the exact `TLSConfiguration` bound to the active cached STS token so `ImpersonatedTokenProvider` presents the matching client certificate on IAM `:generateAccessToken` calls even if the on-disk workload certificate rotates while the STS token remains cached.
   - On the real network transport (`SharedHTTPClient`), `AuthHTTPClient` MUST execute mTLS requests with a request-scoped ephemeral `HTTPClient(eventLoopGroup: MultiThreadedEventLoopGroup.singleton, ...)` (using NIOSSL/BoringSSL identically on Linux and macOS, avoiding `NIOTransportServices`' client-certificate `preconditionFailure` and preventing connection-pool retention of rotated private keys) and unconditionally call `try? await ephemeralClient.shutdown()` after collecting the response body. On injected mock `HTTPClientProtocol` clients, `AuthHTTPClient` attaches `request.tlsConfiguration`.

---

## 7. Error Contract, `TokenCache` Latching, and Security Hygiene

### 7.1 Error Classification and `TokenCache` Latching Matrix

All runtime errors MUST implement `ClassifiedAuthError` (via `CredentialsError`, `AuthHTTPError`, or `ExecutableError`) so `TokenCache`, `RetryEngine`, and `GoogleGax` transport retry/resume loops classify them uniformly:

| Failure Mode | Error Type | `TokenErrorDisposition` | Latched in `TokenCache`? |
| :--- | :--- | :--- | :--- |
| Invalid config/JSON, missing fields, invalid `tokenURL`/`impersonationURL`, invalid timeout, empty `audience`/`path`, non-workforce `workforcePoolUserProject`, malformed `universeDomain` when materializing dynamic service endpoints (`tokenURL == nil` or `.principal` impersonation) | `CredentialsError.parseError` | `.permanent` | N/A (fails at init) |
| Unresolvable `.defaultConfiguration` workload certificate config (no `GOOGLE_API_CERTIFICATE_CONFIG`, `CLOUDSDK_CONFIG`, or `HOME`/`APPDATA`) | `CredentialsError.credentialsNotFound` | `.permanent` | N/A (fails at init) |
| Unsupported `environment_id` (e.g., `aws2`) | `CredentialsError.notSupported` | `.permanent` | N/A (fails at init) |
| Encrypted PEM private key in `CertificateCredentialSource` | `CredentialsError.notSupported` (wrapped in `.cannotFetchToken`) | `.permanent` | **Yes** |
| `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES != "1"` | `CredentialsError.notSupported` (wrapped in `.cannotFetchToken`) | `.permanent` | **Yes** |
| Missing or unreadable `FileCredentialSource` token file or `CertificateCredentialSource` config/cert/key/trust-chain file | `CredentialsError.cannotLoadFile` (wrapped in `.cannotFetchToken`) | `.permanent` | **Yes** |
| Malformed JSON, missing field, >1 MB output, invalid PEM, leaf cert at index ≥ 1 in trust chain, leaf/key mismatch, or schema violation in file, URL body, AWS IMDS response, `output_file`, executable stdout, or certificate config | `CredentialsError.parseError` (wrapped in `.cannotFetchToken`) | `.permanent` | **Yes** |
| HTTP 4xx (except 408, 429) from URL source, AWS IMDS, STS, or IAM Credentials | `AuthHTTPError.unsuccessfulResponse` (wrapped in `.cannotFetchToken`) | `.permanent` | **Yes** |
| HTTP 408, 429, 5xx, or transient transport errors from URL source, AWS IMDS, STS, or IAM Credentials | `AuthHTTPError` (wrapped in `.cannotFetchToken`) | `.retryable` | **No** |
| Executable launch failure, timeout, non-zero exit, `success == false` with `code`/`message`, or expired token from fresh run | `ExecutableError` (wrapped in `.cannotFetchToken`) | `.retryable` | **No** |
| Swift `Task` cancellation during any I/O, HTTP request, or subprocess run | `CancellationError` | `.uncached` | **No** |

*(Note: When both STS and impersonation use explicit fixed URLs, `universeDomain` is preserved verbatim without DNS-label validation at init per [universe_domain.md](universe_domain.md).)*

Normative latching rules:
1. When `ExternalAccountTokenProvider.fetchToken()` or `ImpersonatedTokenProvider.fetchToken()` fails with a `.permanent` error, `TokenCache` MUST latch that error. Subsequent `headers()` and `accessToken()` calls MUST immediately return the cached permanent error without performing any additional file read, HTTP call, IMDS call, STS call, IAM call, or subprocess launch.
2. `.retryable` and `.uncached` (`CancellationError`) failures MUST NOT be latched in `TokenCache`; subsequent calls MUST attempt token acquisition fresh.
3. `ExternalAccountTokenProvider.fetchToken()` MUST rethrow `CancellationError` directly without wrapping it in `CredentialsError.cannotFetchToken`.

### 7.2 Secret Hygiene and Redaction Invariants

1. `ClientAuthentication`, `ExternalAccountConfig.CredentialSource`, `URLCredentialSource`, `AWSCredentialSource`, `URLSubjectTokenProvider`, `AWSSubjectTokenProvider`, and `ExternalAccountData` MUST implement both `CustomStringConvertible` and `CustomDebugStringConvertible` to redact `clientSecret`, programmatic `SubjectTokenProvider` instances, configured URLs, and all HTTP header values (`"[redacted]"`).
2. `AWSSubjectTokenProvider`, `ExecutableSubjectTokenProvider`, and `CertificateSubjectTokenProvider` MUST implement `CustomStringConvertible` and `CustomDebugStringConvertible` omitting raw process `environment` (which may contain `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, or unrelated process secrets) and redacting AWS credentials and URLs.
3. `ExternalAccountCredentials` MUST implement `CustomStringConvertible` and `CustomDebugStringConvertible` omitting `environment` and delegating to redacted child descriptions.
4. Parser and provider error messages MUST NOT include raw subject tokens, `id_token`, `saml_response`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, IMDSv2 session tokens, PEM certificate/private key bytes, or raw 2xx file/HTTP/stdout response bodies.
5. `ExternalAccountConfig(configurationJSON:)` and ADC documentation MUST warn applications accepting external account JSON files from untrusted sources to validate URLs, file paths, and executable commands before passing them to `Credentials`.

---

## 8. Required Verification and Test Matrix (`T1`–`T5`, `Doc1`–`Doc6`)

All unit test suites MUST use Swift Testing (`import Testing`, `@Suite struct`, parameterized `@Test(arguments: ...)` for uniform input variations) and MUST inject `environment: [String: String]`, `AuthHTTPClient`, `TimeSource`, and `ExecutableRunner` so every test runs deterministically in parallel without mutating process-global environment variables.

| Suite / Artifact | Required Test Cases & Normative Coverage |
| :--- | :--- |
| **`ExternalAccountTests`** | Direct STS exchange (default and custom universe, fixed `tokenURL`, `quotaProjectID` vs. `workforcePoolUserProject` strict separation); service account impersonation via `.principal` (dynamic `iamcredentials.<universe>`) and `.url` (fixed verbatim), `init(target:)`, `delegates`, `lifetime`, two-tier `TokenCache` reuse (re-impersonation without re-fetching STS), intermediate STS→IAM omitting `x-goog-user-project`, `accessToken()` in both modes; `CredentialSource` redaction; **`headers()` × 2 permanent-error `TokenCache` latching** for STS 4xx and IAM 403 (`T3`, `T4`). |
| **`ExternalAccountSourcesTests`** | `FileSubjectTokenProvider` (`.text` with whitespace/newline trim, `.json`, live file rotation across refreshes, `1 MB` cap, missing file `.cannotLoadFile`, **`headers()` × 2 permanent-error `TokenCache` latching** verifying no second file read or STS call after file is later created); `URLSubjectTokenProvider` (custom headers, `.text`/`.json`, HTTP 503 retry recovery, header CR/LF/NUL scalar injection rejection, URL validation, redaction in `description`/`debugDescription`, **`headers()` × 2 permanent-error `TokenCache` latching** on URL 403 and malformed JSON response). |
| **`ExternalAccountJSONTests` & `ADCTests`** | `ExternalAccountConfig(configurationJSON:)` decoding all fields (including `"url"` -> `securityCredentialsURL`, `"regional_cred_verification_url"` -> `regionalCredentialVerificationURLTemplate`, `"imdsv2_session_token_url"` -> `imdsV2SessionTokenURL`, `"certificate"` -> `CertificateCredentialSource`), strict `credential_source` mutual exclusion (`environment_id`, `executable`, `certificate`, `file`, standalone `url`; `aws2` -> `.notSupported`), `client_secret` without `client_id`, invalid `workforce_pool_user_project`, `token_lifetime_seconds` bounds, `timeout_millis` bounds; `ADC.resolve()` loading `"external_account"` with `GOOGLE_CLOUD_QUOTA_PROJECT`, `ADCConfig.quotaProjectID`, `ADCConfig.universeDomain`, and `scopes` override precedence; nested `"external_account"` inside `"impersonated_service_account"` including universe-domain conflict rejection (`T1`). |
| **`CertificateSubjectTokenProviderTests`, `MTLSTransportTests`, & `ExternalAccountCertificateTests`** | Ephemeral X.509 cert generation; config discovery precedence (explicit `.file`, `GOOGLE_API_CERTIFICATE_CONFIG`, `CLOUDSDK_CONFIG`, well-known `$HOME/.config/gcloud/certificate_config.json`, verbatim path preservation without `~/` expansion); Base64-DER JSON formatting with unescaped `/` (leaf-only, intermediate trust chain, leaf-first deduplication, leaf-at-index-≥1 rejection, empty trust chain); missing files (`cannotLoadFile`), oversized files across all four config/PEM inputs (`parseError`), invalid PEM, empty private key (`parseError`), encrypted private key (`notSupported`, no stdin hang), leaf/private-key mismatch validation (and single-reread mid-rotation recovery); environment/PEM redaction; mock HTTP verification (mTLS `tlsConfiguration` on STS, chained IAM, and nested `ImpersonatedCredentials` wrapping `.certificate`, explicit mTLS URLs verbatim vs. uniform default STS URL); **`headers()` × 2 permanent-error `TokenCache` latching**; real in-process NIOSSL mTLS loopback tests (trusted cert success with server peer-cert verification, untrusted cert handshake failure, live on-disk cert rotation across refreshes, chained mTLS STS + mTLS IAM impersonation including preserving the STS-bound cert across rotation, redirect blocking, and in-flight task cancellation). |
| **`AWSSubjectTokenProviderTests` & `AWSSigV4SignerTests`** | Environment variable precedence over IMDS; lazy IMDSv2 (skipped when env satisfies region + creds, single `PUT` reused across IMDS `GET`s when needed); trailing slash trimming on `securityCredentialsURL`; AZ suffix stripping (`us-east-1b` -> `us-east-1`, `us-east-1` intact); role name path-traversal rejection; PascalCase IMDS credential JSON decoding; deterministic SigV4 golden vectors (with/without session token, lowercased `host` omitting `:443`, query sorting, `-fips` service stripping, `x-goog-cloud-target-resource` in `SignedHeaders`, `Authorization` in envelope `headers`, custom universe audience verbatim); `AWSSubjectTokenProvider` environment redaction; **`headers()` × 2 permanent-error `TokenCache` latching** on IMDS 403 (`imdsCalls == 1`). |
| **`ExecutableSubjectTokenProviderTests`** | `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` security gate checked before `output_file` or execution; `output_file` valid cache hit, expired/unsuccessful stale fallback (including `success: false` without `code`/`message`), malformed permanent error, >1 MB error; `CommandLineParser` quoting/escaping/error cases; AIP-4117 env injection and host-agnostic `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL` extraction across custom universes & proxies; v1 JSON schema (`jwt`, `id_token`, `saml2`, `success: false`, missing `expiration_time` with `output_file`); real POSIX subprocess tests (success, non-zero exit, timeout termination, Swift `Task` cancellation termination `T5`, stdout >1 MB cap); **`headers()` × 2 permanent-error `TokenCache` latching** for disabled security gate and malformed `output_file`, plus non-latching retryable non-zero exit. |
| **`ExternalAccountPublicAPITests` (`T2`)** | Plain `import GoogleAuth` (NO `@testable import`) constructing every new public type (`ServiceAccountImpersonation(target:)` with `.principal` and `.url`, `FileCredentialSource`, `URLCredentialSource`, `.aws()` default and `AWSCredentialSource` with `regionalCredentialVerificationURLTemplate` and `imdsV2SessionTokenURL`, `ExecutableCredentialSource`, `.certificate()` default and `CertificateCredentialSource` with `ConfigurationSource`, `CredentialSourceFormat`, `SubjectTokenType.saml2`/`.aws4Request`/`.mtls`), `ExternalAccountConfig(configurationJSON:)`, mutating `var` properties via `.with(_:)`, `CredentialSource` & `URLCredentialSource` redaction, and `Credentials(configuration: .externalAccount(...))`. |
| **Documentation & Snippets (`Doc1`–`Doc6`)** | Docstrings on every new public symbol; focused per-symbol `ExternalAccount*Sample` snippets compiling cleanly under `-warnings-as-errors` and attached via `@Snippet` to the symbols they document (covering programmatic, JSON, file, URL, AWS, executable, certificate, impersonation, `tokenURL`, and `universeDomain` APIs); untrusted-config security warning on `ExternalAccountConfig(configurationJSON:)`. |
