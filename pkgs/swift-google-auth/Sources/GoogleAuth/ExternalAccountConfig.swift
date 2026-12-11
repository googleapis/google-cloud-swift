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
  /// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
  ///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
  ///   clause in `switch` statements.
  public enum CredentialSource: Sendable {
    /// The subject token is resolved programmatically via a custom callback.
    case programmatic(subjectTokenProvider: any SubjectTokenProvider)

    /// The subject token is read from a local file on each refresh.
    case file(FileCredentialSource)

    /// The subject token is fetched via HTTP `GET` from a configured endpoint on each refresh.
    case url(URLCredentialSource)

    /// The subject token is an AWS Signature Version 4 signed `GetCallerIdentity` request.
    case aws(AWSCredentialSource)

    /// The subject token is produced by executing an external command (Pluggable Auth).
    case executable(ExecutableCredentialSource)
  }

  /// The source type for external credentials.
  public let credentialSource: CredentialSource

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
  public let audience: String

  /// The type of the subject token being exchanged.
  ///
  /// Standard values defined in [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693) include:
  /// - `.idToken`: An OIDC ID token (`urn:ietf:params:oauth:token-type:id_token`).
  /// - `.jwt`: A generic JSON Web Token (`urn:ietf:params:oauth:token-type:jwt`).
  /// - `.saml2`: A SAML 2.0 assertion (`urn:ietf:params:oauth:token-type:saml2`).
  /// - `.aws4Request`: An AWS Signature Version 4 signed `GetCallerIdentity` request
  ///   (`urn:ietf:params:aws:token-type:aws4_request`).
  public let subjectTokenType: SubjectTokenType

  /// Optional Security Token Service (STS) token exchange endpoint override.
  ///
  /// When `nil`, defaults to `https://sts.<universeDomain>/v1/token` (for example,
  /// `https://sts.googleapis.com/v1/token` in the default `googleapis.com` universe).
  ///
  /// Any custom endpoint must accept [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693)
  /// `application/x-www-form-urlencoded` token exchange requests. When ``clientAuthentication``
  /// is configured, OAuth client credentials are sent to this endpoint via HTTP Basic Auth.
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
  public var serviceAccountImpersonation: ServiceAccountImpersonation? = nil

  /// Scopes requested for the exchanged token.
  public var scopes: [String] = [defaultScope]

  /// Optional [Google Cloud universe domain](https://docs.cloud.google.com/docs/overview#universes_regions_and_zones) override.
  ///
  /// When `nil` or empty, defaults to `googleapis.com`. Unlike `ClientOptions.universeDomain`,
  /// `GoogleAuth` does not consult the `GOOGLE_CLOUD_UNIVERSE_DOMAIN` environment variable.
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
  public struct ServiceAccountImpersonation: Sendable, Equatable, Hashable {
    /// Identifies the target of the service account impersonation request.
    ///
    /// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
    ///   enumeration in minor or patch releases. Always handle unexpected cases using an
    ///   `@unknown default:` clause in `switch` statements.
    public enum Target: Sendable, Equatable, Hashable {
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
    public let target: Target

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

    /// Initializes a service account impersonation configuration targeting a service account
    /// email address or resource name.
    ///
    /// - Parameter targetPrincipal: The email address or resource name
    ///   (`projects/{project}/serviceAccounts/{email_or_unique_id}`) of the target service account.
    public init(targetPrincipal: String) {
      self.target = .principal(targetPrincipal)
    }

    /// Initializes a service account impersonation configuration targeting an explicit
    /// IAM Credentials `:generateAccessToken` endpoint URL.
    ///
    /// - Parameter url: The fixed `https` IAM Credentials `:generateAccessToken` endpoint URL.
    public init(url: URL) {
      self.target = .url(url)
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
  public enum CredentialSourceFormat: Sendable, Equatable, Hashable {
    /// Plain-text UTF-8 subject token (leading and trailing whitespace and newlines trimmed).
    case text

    /// JSON object containing the subject token string under `subjectTokenFieldName`.
    case json(subjectTokenFieldName: String)
  }

  /// Configuration for reading a third-party subject token from a local file on each refresh.
  ///
  /// Common in Kubernetes Workload Identity Federation (projected service account tokens) and
  /// CI/CD runners where an external agent rotates a token file on disk.
  public struct FileCredentialSource: Sendable, Equatable, Hashable {
    /// The filesystem path to the file containing the subject token.
    public let path: String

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
  /// `description` and `debugDescription` redact header values so bearer tokens or authorization
  /// secrets in ``headers`` are never leaked into logs.
  public struct URLCredentialSource: Sendable, Equatable, Hashable,
    CustomStringConvertible, CustomDebugStringConvertible
  {
    /// The `http` or `https` endpoint URL from which to fetch the subject token.
    public let url: URL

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

    /// A textual representation of the URL credential source with header values redacted.
    ///
    /// Both `description` and `debugDescription` are explicitly implemented to prevent Swift's
    /// default struct mirror reflection from leaking bearer tokens or secrets in ``headers``.
    public var description: String {
      debugDescription
    }

    /// A debug textual representation of the URL credential source with header values redacted.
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
      return "URLCredentialSource(url: \(String(reflecting: url.absoluteString)), "
        + "headers: \(headersDesc), format: \(String(reflecting: format)))"
    }
  }

  /// Configuration for AWS Workload Identity Federation (`environment_id == "aws1"`).
  ///
  /// Resolves the AWS region and security credentials from AWS environment variables
  /// (`AWS_REGION` / `AWS_DEFAULT_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
  /// `AWS_SESSION_TOKEN`) or EC2 Instance Metadata Service (supporting IMDSv2 session tokens),
  /// and signs a `POST` `GetCallerIdentity` request using AWS Signature Version 4.
  public struct AWSCredentialSource: Sendable, Equatable, Hashable {
    /// Default AWS regional STS `GetCallerIdentity` URL template.
    public static let defaultRegionalCredVerificationURLTemplate =
      "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"

    /// The AWS credential source environment identifier (currently `"aws1"`).
    public var environmentID: String = "aws1"

    /// The regional AWS STS `GetCallerIdentity` URL template containing `{region}`.
    public var regionalCredVerificationURLTemplate: String =
      defaultRegionalCredVerificationURLTemplate

    /// Optional EC2 metadata URL for discovering the AWS availability zone / region
    /// (for example, `http://169.254.169.254/latest/meta-data/placement/availability-zone`).
    public var regionURL: URL? = nil

    /// Optional EC2 metadata URL for discovering the attached IAM role and temporary security
    /// credentials (for example, `http://169.254.169.254/latest/meta-data/iam/security-credentials`).
    public var securityCredentialsURL: URL? = nil

    /// Optional EC2 IMDSv2 session token endpoint URL
    /// (for example, `http://169.254.169.254/latest/api/token`).
    public var imdsv2SessionTokenURL: URL? = nil

    /// Initializes a default AWS credential source configuration (`environmentID == "aws1"`).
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
  }

  /// Configuration for executable-sourced (Pluggable Auth) credentials.
  ///
  /// Executes an external command that writes an [AIP-4117](https://google.aip.dev/auth/4117)
  /// version 1 JSON subject token response to stdout (or caches it in ``outputFile``).
  ///
  /// As a security safeguard, running executable commands requires setting the
  /// `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES` environment variable to `"1"`.
  public struct ExecutableCredentialSource: Sendable, Equatable, Hashable {
    /// Default execution timeout (30 seconds).
    public static let defaultTimeout: Duration = .seconds(30)

    /// Minimum allowed execution timeout (5 seconds).
    public static let minimumTimeout: Duration = .seconds(5)

    /// Maximum allowed execution timeout (120 seconds).
    public static let maximumTimeout: Duration = .seconds(120)

    /// The command line to execute (split into executable and arguments without invoking a shell).
    public let command: String

    /// Maximum time to wait for the command to finish (defaults to ``defaultTimeout``; must be
    /// between ``minimumTimeout`` and ``maximumTimeout``).
    public var timeout: Duration = defaultTimeout

    /// Optional filesystem path where the executable writes cached v1 JSON responses.
    public var outputFile: String? = nil

    /// Initializes an executable-sourced credential configuration.
    ///
    /// - Parameter command: The command line to execute.
    public init(command: String) {
      self.command = command
    }

    /// Configures optional properties of `ExecutableCredentialSource` using a fluent closure.
    @inlinable
    public func with(_ configure: (inout ExecutableCredentialSource) throws -> Void) rethrows
      -> ExecutableCredentialSource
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
}
