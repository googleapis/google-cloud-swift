// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

public import Foundation

/// Represents OAuth 2.0 client credentials used for client authentication via HTTP Basic Auth.
public struct ClientAuthentication: Sendable, Equatable, Hashable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The OAuth client ID.
  public let clientID: String

  /// The optional OAuth client secret.
  public let clientSecret: String?

  /// Initializes client authentication credentials.
  ///
  /// - Parameters:
  ///   - clientID: The OAuth client ID.
  ///   - clientSecret: The optional OAuth client secret.
  public init(clientID: String, clientSecret: String? = nil) {
    self.clientID = clientID
    self.clientSecret = clientSecret
  }

  /// A textual representation of the client authentication credentials with the client secret redacted.
  ///
  /// Both `description` and `debugDescription` are explicitly implemented to prevent
  /// Swift's default struct mirror reflection from leaking the raw client secret in logs.
  public var description: String {
    debugDescription
  }

  /// A debug textual representation of the client authentication credentials with the client secret redacted.
  public var debugDescription: String {
    "ClientAuthentication(clientID: \(String(reflecting: clientID)), clientSecret: \"[redacted]\")"
  }
}

/// Configuration options for Workload and Workforce Identity Federation credentials.
///
/// Under [AIP-4117](https://google.aip.dev/auth/4117), external credentials exchange a third-party
/// subject token (such as an OIDC JWT) for a short-lived Google Cloud access token using the
/// Google Cloud Security Token Service (STS) ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693)).
///
/// See [Workload Identity Federation](https://cloud.google.com/iam/docs/workload-identity-federation) and
/// [Workforce Identity Federation](https://cloud.google.com/iam/docs/workforce-identity-federation).
///
/// ### Usage Example
/// @Snippet(path: "ExternalAccountConfigSample")
public struct ExternalAccountConfig: Sendable {
  /// The default scope requested for Google Cloud STS token exchange.
  public static let defaultScope = "https://www.googleapis.com/auth/cloud-platform"

  /// Defines how the external subject token is supplied.
  ///
  /// Both `description` and `debugDescription` redact programmatic ``SubjectTokenProvider``
  /// instances and delegate to redacted descriptions for built-in credential sources so secrets
  /// are not leaked via reflection.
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

    /// The subject token is an X.509 certificate chain exchanged over mutual TLS.
    case certificate(CertificateCredentialSource = CertificateCredentialSource())

    /// A textual representation of the credential source with sensitive values redacted.
    public var description: String {
      debugDescription
    }

    /// A debug textual representation of the credential source with sensitive values redacted.
    public var debugDescription: String {
      switch self {
      case .programmatic:
        return "CredentialSource.programmatic(subjectTokenProvider: [redacted])"
      case .file(let source):
        return "CredentialSource.file(\(String(reflecting: source)))"
      case .url(let source):
        return "CredentialSource.url(\(String(reflecting: source)))"
      case .aws(let source):
        return "CredentialSource.aws(\(String(reflecting: source)))"
      case .certificate(let source):
        return "CredentialSource.certificate(\(String(reflecting: source)))"
      }
    }
  }

  /// The source type for external credentials.
  public var credentialSource: CredentialSource

  /// The audience parameter for the Security Token Service (STS) exchange.
  ///
  /// For Workforce Identity Federation, this typically takes the form:
  ///
  /// ```
  /// //iam.googleapis.com/locations/global/workforcePools/$POOL_ID/providers/$PROVIDER_ID
  /// ```
  ///
  /// For Workload Identity Federation, it typically takes the form:
  ///
  /// ```
  /// //iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL_ID/providers/$PROVIDER_ID
  /// ```
  public var audience: String

  /// The type of the subject token being exchanged.
  ///
  /// Common values include:
  /// - `.idToken`: An OIDC ID token ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693),
  ///   `urn:ietf:params:oauth:token-type:id_token`).
  /// - `.jwt`: A generic JSON Web Token ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693),
  ///   `urn:ietf:params:oauth:token-type:jwt`).
  /// - `.saml2`: A SAML 2.0 assertion ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693),
  ///   `urn:ietf:params:oauth:token-type:saml2`).
  /// - `.aws4Request`: An AWS Signature Version 4 signed `GetCallerIdentity` request
  ///   ([AIP-4117](https://google.aip.dev/auth/4117),
  ///   `urn:ietf:params:aws:token-type:aws4_request`).
  /// - `.mtls`: An X.509 certificate chain exchanged over mutual TLS
  ///   ([AIP-4117](https://google.aip.dev/auth/4117),
  ///   `urn:ietf:params:oauth:token-type:mtls`).
  public var subjectTokenType: SubjectTokenType

  /// Optional Security Token Service (STS) token exchange endpoint override.
  ///
  /// When `nil`, defaults to `https://sts.<universeDomain>/v1/token` (for example,
  /// `https://sts.googleapis.com/v1/token` in the default `googleapis.com` universe).
  ///
  /// Any custom endpoint must accept [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693)
  /// `application/x-www-form-urlencoded` token exchange requests. When ``clientAuthentication``
  /// is configured, OAuth client credentials are sent to this endpoint via HTTP Basic Auth.
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountTokenURLSample")
  public var tokenURL: URL? = nil

  /// Optional OAuth client credentials used for client authentication via HTTP Basic Auth.
  public var clientAuthentication: ClientAuthentication? = nil

  /// Optional Google Cloud project ID used for billing and quota attribution (`x-goog-user-project`).
  ///
  /// When non-empty, attached as the `x-goog-user-project` HTTP header on outgoing Google Cloud
  /// API requests for both workload and workforce identity pools, whether direct or impersonated.
  /// Never sent in STS `options` or on the intermediate STS-to-IAM impersonation request.
  public var quotaProjectID: String? = nil

  /// Optional user project ID passed to the Security Token Service (`options={"userProject": ...}`)
  /// during workforce identity pool token exchange.
  ///
  /// This parameter is only allowed when exchanging tokens for a workforce identity pool
  /// (`//iam.<universeDomain>/locations/<location>/workforcePools/<pool>/providers/<provider>`).
  /// Setting a non-empty value for a non-workforce pool results in a validation error. When
  /// ``clientAuthentication`` is configured, or when this value is `nil` or empty, no `userProject`
  /// option is sent to STS. This value is never emitted as an `x-goog-user-project` HTTP header;
  /// set ``quotaProjectID`` to attribute outgoing API requests to a billing/quota project.
  public var workforcePoolUserProject: String? = nil

  /// Optional service account impersonation configuration applied after STS token exchange.
  ///
  /// When set, the federated STS token (requested with `https://www.googleapis.com/auth/iam`) is
  /// exchanged via the IAM Credentials API (`:generateAccessToken`) for short-lived access tokens
  /// acting as the target service account with the configured ``scopes``.
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountImpersonationSample")
  public var serviceAccountImpersonation: ServiceAccountImpersonation? = nil

  /// Scopes requested for the exchanged token.
  public var scopes: [String] = [defaultScope]

  /// Optional [Google Cloud universe domain](https://docs.cloud.google.com/docs/overview#universes_regions_and_zones) override.
  ///
  /// When `nil` or empty, defaults to `googleapis.com`. Unlike `ClientOptions.universeDomain`,
  /// `GoogleAuth` does not consult the `GOOGLE_CLOUD_UNIVERSE_DOMAIN` environment variable.
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountUniverseDomainSample")
  public var universeDomain: String? = nil

  /// Initializes a new instance of `ExternalAccountConfig`.
  ///
  /// - Parameters:
  ///   - credentialSource: The source mechanism supplying the external subject token.
  ///   - audience: The STS audience identifier URI.
  ///   - subjectTokenType: The RFC 8693 token type URI of the subject token.
  ///   - tokenURL: Optional `https` STS token exchange endpoint override. When `nil`, defaults to
  ///     `https://sts.<universeDomain>/v1/token`. When set, must be a valid `https` URL without
  ///     userinfo or fragment and is used verbatim without universe-domain substitution.
  public init(
    credentialSource: CredentialSource,
    audience: String,
    subjectTokenType: SubjectTokenType,
    tokenURL: URL? = nil
  ) {
    self.credentialSource = credentialSource
    self.audience = audience
    self.subjectTokenType = subjectTokenType
    self.tokenURL = tokenURL
  }

  /// Configures optional properties of `ExternalAccountConfig` using a fluent closure.
  @inlinable
  public func with(_ configure: (inout ExternalAccountConfig) throws -> Void) rethrows
    -> ExternalAccountConfig
  {
    var copy = self
    try configure(&copy)
    return copy
  }
}

extension ExternalAccountConfig {
  /// Configuration for impersonating a Google Cloud service account after STS token exchange.
  ///
  /// In [Workload Identity Federation](https://cloud.google.com/iam/docs/workload-identity-federation)
  /// and [Workforce Identity Federation](https://cloud.google.com/iam/docs/workforce-identity-federation),
  /// the federated STS access token can be exchanged via the IAM Service Account Credentials API
  /// (`projects/-/serviceAccounts/{principal}:generateAccessToken`) to obtain short-lived access
  /// tokens for a target service account ([AIP-4117](https://google.aip.dev/auth/4117)).
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountImpersonationSample")
  public struct ServiceAccountImpersonation: Sendable, Hashable {
    /// Identifies the target of the service account impersonation request.
    ///
    /// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
    ///   enumeration in minor or patch releases. Always handle unexpected cases using an
    ///   `@unknown default:` clause in `switch` statements.
    public enum Target: Sendable, Hashable {
      /// Target service account email or resource name (`projects/{project}/serviceAccounts/{principal}`).
      ///
      /// Calls `https://iamcredentials.<universeDomain>/v1/<resourceName>:generateAccessToken`
      /// using the enclosing ``ExternalAccountConfig/universeDomain`` (defaulting to
      /// `googleapis.com`).
      case principal(String)

      /// Explicit fixed `https` IAM Credentials `:generateAccessToken` endpoint URL override.
      ///
      /// Must be a valid `https` URL with a non-root path and no userinfo, query, or fragment.
      /// Used verbatim without universe-domain substitution or `Host` header rewriting.
      case url(URL)
    }

    /// The target service account principal or explicit IAM Credentials endpoint URL.
    public var target: Target

    /// Optional ordered sequence of service account email addresses or resource names in a
    /// delegation chain.
    ///
    /// Each service account in the chain must be granted `roles/iam.serviceAccountTokenCreator`
    /// on the next service account in the chain, with the final delegate granted token creator
    /// access on the target service account.
    public var delegates: [String] = []

    /// Desired lifetime duration of the impersonated access token (defaults to 3600 seconds / 1 hour).
    ///
    /// Must be between 1 second and 43,200 seconds (12 hours). Lifetimes above 1 hour require an
    /// organization policy allowing `constraints/iam.allowServiceAccountCredentialLifetimeExtension`.
    public var lifetime: Duration = .seconds(3600)

    /// Initializes a service account impersonation configuration with the specified ``Target``.
    ///
    /// - Parameter target: The target service account principal or explicit IAM Credentials URL.
    public init(target: Target) {
      self.target = target
    }

    /// Configures optional properties of `ServiceAccountImpersonation` using a fluent closure.
    @inlinable
    public func with(_ configure: (inout ServiceAccountImpersonation) throws -> Void) rethrows
      -> ServiceAccountImpersonation
    {
      var copy = self
      try configure(&copy)
      return copy
    }
  }

  /// Specifies how a subject token is extracted from a file or HTTP response body.
  ///
  /// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
  ///   enumeration in minor or patch releases. Always handle unexpected cases using an
  ///   `@unknown default:` clause in `switch` statements.
  public enum CredentialSourceFormat: Sendable, Hashable {
    /// Plain-text UTF-8 subject token (leading and trailing whitespace and newlines trimmed).
    case text

    /// JSON object containing the subject token string under `subjectTokenFieldName`.
    case json(subjectTokenFieldName: String)
  }

  /// Configuration for reading a third-party subject token from a local file on each refresh.
  ///
  /// Common in Kubernetes Workload Identity Federation (projected service account tokens) and
  /// CI/CD runners where an external agent rotates a token file on disk.
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountFileSourceSample")
  public struct FileCredentialSource: Sendable, Hashable {
    /// The filesystem path to the file containing the subject token.
    public var path: String

    /// The format used to extract the subject token from the file contents (defaults to `.text`).
    public var format: CredentialSourceFormat = .text

    /// Initializes a file-sourced credential configuration.
    ///
    /// - Parameter path: The filesystem path to the file containing the subject token.
    public init(path: String) {
      self.path = path
    }

    /// Configures optional properties of `FileCredentialSource` using a fluent closure.
    @inlinable
    public func with(_ configure: (inout FileCredentialSource) throws -> Void) rethrows
      -> FileCredentialSource
    {
      var copy = self
      try configure(&copy)
      return copy
    }
  }

  /// Configuration for fetching a third-party subject token via HTTP `GET`.
  ///
  /// Common in Azure Instance Metadata Service (IMDS) and GitHub Actions OIDC flows. Both
  /// `description` and `debugDescription` redact the URL and header values so bearer tokens,
  /// signed query parameters, or authorization secrets are never leaked into logs.
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountURLSourceSample")
  public struct URLCredentialSource: Sendable, Hashable,
    CustomStringConvertible, CustomDebugStringConvertible
  {
    /// The `http` or `https` endpoint URL from which to fetch the subject token.
    public var url: URL

    /// Optional HTTP headers attached to the subject token `GET` request (for example,
    /// `["Metadata": "True"]` for Azure IMDS or `["Authorization": "Bearer ..."]` for GitHub
    /// Actions OIDC).
    public var headers: [String: String] = [:]

    /// The format used to extract the subject token from the HTTP response body
    /// (defaults to `.text`).
    public var format: CredentialSourceFormat = .text

    /// Initializes a URL-sourced credential configuration.
    ///
    /// - Parameter url: The `http` or `https` endpoint URL supplying the subject token.
    public init(url: URL) {
      self.url = url
    }

    /// Configures optional properties of `URLCredentialSource` using a fluent closure.
    @inlinable
    public func with(_ configure: (inout URLCredentialSource) throws -> Void) rethrows
      -> URLCredentialSource
    {
      var copy = self
      try configure(&copy)
      return copy
    }

    /// A textual representation of the URL credential source with sensitive values redacted.
    ///
    /// Both `description` and `debugDescription` are explicitly implemented to prevent Swift's
    /// default struct mirror reflection from leaking bearer tokens, header secrets, or URL
    /// secrets.
    public var description: String {
      debugDescription
    }

    /// A debug textual representation of the URL credential source with sensitive values redacted.
    public var debugDescription: String {
      let headersDesc: String
      if headers.isEmpty {
        headersDesc = "[:]"
      } else {
        let pairs = headers.keys.sorted().map {
          "\(String(reflecting: $0)): \"[redacted]\""
        }.joined(separator: ", ")
        headersDesc = "[\(pairs)]"
      }
      return "URLCredentialSource(url: \"[redacted]\", "
        + "headers: \(headersDesc), format: \(String(reflecting: format)))"
    }
  }

  /// Configuration for AWS Workload Identity Federation (`aws1`).
  ///
  /// Resolves the AWS region and security credentials from AWS environment variables
  /// (`AWS_REGION` / `AWS_DEFAULT_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
  /// `AWS_SESSION_TOKEN`) or EC2 Instance Metadata Service (supporting IMDSv2 session tokens),
  /// and signs a `POST` `GetCallerIdentity` request using AWS Signature Version 4.
  ///
  /// By default, ``regionURL``, ``securityCredentialsURL``, and ``imdsV2SessionTokenURL`` are
  /// `nil`, so programmatic `.aws()` relies solely on AWS environment variables without probing
  /// `169.254.169.254`. Workloads on EC2 instances without AWS environment variables must
  /// configure the EC2 IMDS URLs or load a
  /// [credential configuration file](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-clouds#create-cred-config)
  /// (for example, generated by
  /// [`gcloud iam workload-identity-pools create-cred-config`](https://docs.cloud.google.com/sdk/gcloud/reference/iam/workload-identity-pools/create-cred-config))
  /// via ``ExternalAccountConfig/init(configurationJSON:)`` or Application Default Credentials.
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountAWSSample")
  public struct AWSCredentialSource: Sendable, Hashable, CustomStringConvertible,
    CustomDebugStringConvertible
  {
    /// Default AWS regional STS `GetCallerIdentity` URL template.
    public static let defaultRegionalCredentialVerificationURLTemplate =
      "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"

    /// The regional AWS STS `GetCallerIdentity` URL template containing `{region}`.
    public var regionalCredentialVerificationURLTemplate: String =
      defaultRegionalCredentialVerificationURLTemplate

    /// Optional EC2 metadata URL for discovering the AWS availability zone / region
    /// (for example, `http://169.254.169.254/latest/meta-data/placement/availability-zone`).
    public var regionURL: URL? = nil

    /// Optional EC2 metadata URL for discovering the attached IAM role and temporary security
    /// credentials (for example, `http://169.254.169.254/latest/meta-data/iam/security-credentials`).
    public var securityCredentialsURL: URL? = nil

    /// Optional EC2 IMDSv2 session token endpoint URL
    /// (for example, `http://169.254.169.254/latest/api/token`).
    public var imdsV2SessionTokenURL: URL? = nil

    /// Initializes a default AWS credential source configuration.
    public init() {}

    /// Configures optional properties of `AWSCredentialSource` using a fluent closure.
    @inlinable
    public func with(_ configure: (inout AWSCredentialSource) throws -> Void) rethrows
      -> AWSCredentialSource
    {
      var copy = self
      try configure(&copy)
      return copy
    }

    /// A textual representation of the AWS credential source with configured URLs redacted.
    ///
    /// Both `description` and `debugDescription` redact configured URLs so query-string secrets
    /// or embedded credentials are never leaked through Swift mirror reflection.
    public var description: String {
      debugDescription
    }

    /// A debug textual representation of the AWS credential source with configured URLs redacted.
    public var debugDescription: String {
      let regionDesc = regionURL == nil ? "nil" : "\"[redacted]\""
      let credsDesc = securityCredentialsURL == nil ? "nil" : "\"[redacted]\""
      let imdsV2Desc = imdsV2SessionTokenURL == nil ? "nil" : "\"[redacted]\""
      return "AWSCredentialSource(regionalCredentialVerificationURLTemplate: \"[redacted]\", "
        + "regionURL: \(regionDesc), securityCredentialsURL: \(credsDesc), "
        + "imdsV2SessionTokenURL: \(imdsV2Desc))"
    }
  }

  /// Configuration for X.509 certificate (mTLS) Workload Identity Federation credentials.
  ///
  /// Reads a workload certificate configuration file (`certificate_config.json`) pointing to a
  /// PEM-encoded leaf certificate (`cert_configs.workload.cert_path`) and private key
  /// (`cert_configs.workload.key_path`), presents them during the mutual TLS handshake with STS
  /// (and chained service account impersonation), and sends a JSON array of Base64-encoded DER
  /// certificates as the STS subject token ([AIP-4117](https://google.aip.dev/auth/4117)).
  ///
  /// When configuring programmatically rather than loading a
  /// [credential configuration file](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-x509-certificates#create-cred-config)
  /// (for example, generated by
  /// [`gcloud iam workload-identity-pools create-cred-config`](https://docs.cloud.google.com/sdk/gcloud/reference/iam/workload-identity-pools/create-cred-config))
  /// via ``ExternalAccountConfig/init(configurationJSON:)`` or Application Default Credentials, set
  /// ``ExternalAccountConfig/tokenURL`` to the mTLS STS endpoint (such as
  /// `https://sts.mtls.googleapis.com/v1/token`) and, when impersonating a service account, set
  /// ``ExternalAccountConfig/ServiceAccountImpersonation/Target/url(_:)`` to the mTLS IAM
  /// Credentials endpoint (such as `https://iamcredentials.mtls.googleapis.com/v1/...:generateAccessToken`).
  ///
  /// ### Usage Example
  /// @Snippet(path: "ExternalAccountCertificateSample")
  public struct CertificateCredentialSource: Sendable, Hashable {
    /// Selects where the workload certificate configuration file (`certificate_config.json`)
    /// is loaded from.
    ///
    /// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
    ///   enumeration in minor or patch releases. Always handle unexpected cases using an
    ///   `@unknown default:` clause in `switch` statements.
    public enum ConfigurationSource: Sendable, Hashable {
      /// Resolves the certificate configuration file automatically from
      /// `GOOGLE_API_CERTIFICATE_CONFIG`, `$CLOUDSDK_CONFIG/certificate_config.json`, or the
      /// platform well-known `gcloud` path (`$HOME/.config/gcloud/certificate_config.json` on POSIX
      /// or `%APPDATA%\gcloud\certificate_config.json` on Windows).
      ///
      /// If none of these environment variables are set, initializing ``Credentials`` throws
      /// ``CredentialsError/credentialsNotFound(_:)``.
      case defaultConfiguration

      /// Reads the workload certificate configuration JSON file from an explicit filesystem path.
      case file(String)
    }

    /// Where to locate the workload certificate configuration file (`certificate_config.json`).
    public var configurationSource: ConfigurationSource

    /// Optional filesystem path to a PEM-encoded X.509 trust chain file containing intermediate
    /// certificates.
    ///
    /// If the leaf certificate is included in this file, it must appear first; otherwise the file
    /// contains intermediate certificates ordered from the issuer of the leaf certificate upward.
    public var trustChainPath: String? = nil

    /// Initializes an X.509 certificate credential source.
    ///
    /// - Parameter configurationSource: Where to load the workload certificate configuration
    ///   file from (defaults to ``ConfigurationSource/defaultConfiguration``).
    public init(configurationSource: ConfigurationSource = .defaultConfiguration) {
      self.configurationSource = configurationSource
    }

    /// Configures optional properties of `CertificateCredentialSource` using a fluent closure.
    @inlinable
    public func with(_ configure: (inout CertificateCredentialSource) throws -> Void) rethrows
      -> CertificateCredentialSource
    {
      var copy = self
      try configure(&copy)
      return copy
    }
  }

  /// Represents the type of subject token being exchanged with Google Cloud STS.
  ///
  /// Standard values are defined in [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693).
  public struct SubjectTokenType: RawRepresentable, Sendable, Hashable,
    CustomStringConvertible, ExpressibleByStringLiteral, Codable
  {
    /// The raw string value representing the subject token type URN.
    public let rawValue: String

    /// Initializes a subject token type with the specified raw string value.
    public init(rawValue: String) {
      self.rawValue = rawValue
    }

    /// Initializes a subject token type from a string literal.
    public init(stringLiteral value: String) {
      self.rawValue = value
    }

    /// A Boolean value indicating whether the token type URN is empty.
    public var isEmpty: Bool {
      rawValue.isEmpty
    }

    /// The string description of the subject token type.
    public var description: String {
      rawValue
    }
  }
}

extension ExternalAccountConfig.SubjectTokenType {
  /// An OIDC ID token as defined in [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693).
  public static let idToken: Self = "urn:ietf:params:oauth:token-type:id_token"

  /// A JSON Web Token as defined in [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693).
  public static let jwt: Self = "urn:ietf:params:oauth:token-type:jwt"

  /// A SAML 2.0 assertion as defined in [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693).
  public static let saml2: Self = "urn:ietf:params:oauth:token-type:saml2"

  /// An AWS Signature Version 4 signed `GetCallerIdentity` request
  /// (`urn:ietf:params:aws:token-type:aws4_request`).
  public static let aws4Request: Self = "urn:ietf:params:aws:token-type:aws4_request"

  /// An X.509 certificate chain exchanged over mutual TLS
  /// (`urn:ietf:params:oauth:token-type:mtls`).
  ///
  /// When configuring programmatically rather than loading a
  /// [credential configuration file](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-x509-certificates#create-cred-config)
  /// (for example, generated by
  /// [`gcloud iam workload-identity-pools create-cred-config`](https://docs.cloud.google.com/sdk/gcloud/reference/iam/workload-identity-pools/create-cred-config))
  /// via ``ExternalAccountConfig/init(configurationJSON:)`` or Application Default Credentials, set
  /// ``ExternalAccountConfig/tokenURL`` to the mTLS STS endpoint (such as
  /// `https://sts.mtls.googleapis.com/v1/token`).
  public static let mtls: Self = "urn:ietf:params:oauth:token-type:mtls"
}
