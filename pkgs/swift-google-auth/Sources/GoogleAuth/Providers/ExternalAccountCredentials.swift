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

import Foundation
import NIOSSL

/// Adapter registered with `CredentialParserRegistry` to construct `ExternalAccountCredentials`
/// from raw `"external_account"` ADC JSON `Data`.
struct ExternalAccountParser: CredentialSourceParser {
  static let type = "external_account"

  init() {}

  func parse(
    data: Data,
    quotaProjectID: String?,
    universeDomain: _UniverseDomain?,
    scopes: [String],
    environment: [String: String]
  ) throws -> any CredentialsProvider {
    var config = try ExternalAccountConfig(configurationJSON: data)
    if let quotaProjectID = nonEmpty(quotaProjectID) {
      config.quotaProjectID = quotaProjectID
    }
    if let universeDomain {
      config.universeDomain = universeDomain.rawValue
    }
    if !scopes.isEmpty {
      config.scopes = scopes
    }
    return try ExternalAccountCredentials(config: config, environment: environment)
  }
}

/// Coordinates the asynchronous resolution of a raw subject token and its subsequent STS token exchange.
///
/// Executes a two-step token acquisition workflow:
/// 1. Calls `SubjectTokenProvider.subjectToken()` to obtain a raw third-party identity token
///    (e.g., OIDC JWT, SAML assertion, or Apple Account identity token).
/// 2. Posts the subject token to Google's Security Token Service (STS) endpoint using
///    an [RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693) token exchange grant,
///    receiving a short-lived Google Cloud access token.
///
/// - SeeAlso: [RFC 8693: OAuth 2.0 Token Exchange](https://datatracker.ietf.org/doc/html/rfc8693)
/// - SeeAlso: [AIP-4117: Workforce and Workload Identity Federation](https://google.aip.dev/auth/4117)
struct ExternalAccountTokenProvider: TokenProvider, Sendable {
  /// Internal dispatch wrapper separating standard `SubjectTokenProvider` sources from mTLS
  /// `MTLSSubjectTokenProvider` sources without runtime type checks.
  enum SubjectTokenSource: Sendable {
    case standard(any SubjectTokenProvider)
    case mtls(any MTLSSubjectTokenProvider)

    var subjectTokenProvider: any SubjectTokenProvider {
      switch self {
      case let .standard(provider):
        return provider
      case let .mtls(provider):
        return provider
      }
    }

    func subjectTokenWithTLSConfiguration() async throws -> (
      subjectToken: String,
      tlsConfiguration: TLSConfiguration?
    ) {
      switch self {
      case let .standard(provider):
        return (subjectToken: try await provider.subjectToken(), tlsConfiguration: nil)
      case let .mtls(provider):
        let material = try await provider.subjectTokenWithTLSConfiguration()
        return (subjectToken: material.subjectToken, tlsConfiguration: material.tlsConfiguration)
      }
    }
  }

  /// The underlying supplier providing raw third-party subject tokens and optional mTLS config.
  private let subjectTokenSource: SubjectTokenSource

  /// The STS client executing the RFC 8693 token exchange HTTP request.
  private let stsHandler: STSHandler

  /// The Security Token Service endpoint URL (typically `https://sts.googleapis.com/v1/token`).
  private let tokenURL: URL

  /// The URI identifier specifying the format of the subject token (e.g. `urn:ietf:params:oauth:token-type:jwt`).
  private let subjectTokenType: ExternalAccountConfig.SubjectTokenType

  /// The STS audience resource name identifying the target workload or workforce identity pool provider.
  private let audience: String

  /// The optional list of OAuth 2.0 scopes requested for the federated access token.
  private let scopes: [String]

  /// Optional user project ID passed to STS (`options={"userProject": ...}`) for workforce pools.
  private let workforcePoolUserProject: String?

  /// Optional client credentials for authenticating with confidential workforce identity pools.
  private let clientAuthentication: ClientAuthentication?

  /// The retry configuration controlling backoff and attempt limits for token exchange requests.
  private let retryConfiguration: RetryConfiguration?

  /// Initializes a new instance of `ExternalAccountTokenProvider`.
  ///
  /// - Parameters:
  ///   - subjectTokenSource: Supplier providing third-party subject tokens (and optional mTLS config).
  ///   - tokenURL: Security Token Service endpoint URL.
  ///   - subjectTokenType: STS token type identifier URI.
  ///   - audience: STS audience resource name.
  ///   - scopes: Requested OAuth 2.0 scopes.
  ///   - workforcePoolUserProject: Optional user project ID passed to STS (`options={"userProject": ...}`) for workforce pools.
  ///   - clientAuthentication: Optional client credentials for workforce pool authentication.
  ///   - retryConfiguration: Optional retry configuration.
  ///   - httpClient: HTTP client instance.
  init(
    subjectTokenSource: SubjectTokenSource,
    tokenURL: URL,
    subjectTokenType: ExternalAccountConfig.SubjectTokenType,
    audience: String,
    scopes: [String],
    workforcePoolUserProject: String?,
    clientAuthentication: ClientAuthentication? = nil,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient()
  ) {
    self.subjectTokenSource = subjectTokenSource
    self.tokenURL = tokenURL
    self.subjectTokenType = subjectTokenType
    self.audience = audience
    self.scopes = scopes
    self.workforcePoolUserProject = nonEmpty(workforcePoolUserProject)
    self.clientAuthentication = clientAuthentication
    self.retryConfiguration = retryConfiguration
    self.stsHandler = STSHandler(httpClient: httpClient)
  }

  /// Fetches a fresh Google Cloud access token by retrieving a subject token and exchanging it via STS.
  ///
  /// - Returns: A `BoundAccessToken` pairing the exchanged `AccessToken` with any client
  ///   `TLSConfiguration` presented during the STS exchange.
  /// - Throws: `CredentialsError.cannotFetchToken` if subject token acquisition fails or STS rejects the exchange request.
  @concurrent
  func fetchToken() async throws -> BoundAccessToken {
    let subjectToken: String
    let tlsConfiguration: TLSConfiguration?
    do {
      let material = try await subjectTokenSource.subjectTokenWithTLSConfiguration()
      subjectToken = material.subjectToken
      tlsConfiguration = material.tlsConfiguration
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw CredentialsError.cannotFetchToken(
        message: "Could not obtain subject token for external account credentials.",
        underlyingError: error
      )
    }

    let request = ExchangeTokenRequest(
      subjectToken: subjectToken,
      subjectTokenType: subjectTokenType,
      audience: audience,
      scopes: scopes,
      workforcePoolUserProject: workforcePoolUserProject,
      clientAuthentication: clientAuthentication
    )

    let response: TokenResponse
    do {
      response = try await RetryEngine.retry(
        configuration: retryConfiguration ?? .defaultConfiguration,
        isRetryable: AuthHTTPError.isRetryable
      ) {
        try await stsHandler.exchangeToken(
          request: request,
          url: tokenURL,
          encoding: .urlEncoded,
          options: .init(tlsConfiguration: tlsConfiguration)
        )
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw CredentialsError.cannotFetchToken(
        message: "Could not exchange subject token for an access token.",
        underlyingError: error
      )
    }

    let expirationDate = Date().addingTimeInterval(Double(response.expiresIn))
    let accessToken = AccessToken(
      token: response.accessToken,
      tokenType: response.tokenType,
      expirationDate: expirationDate
    )
    return BoundAccessToken(accessToken: accessToken, tlsConfiguration: tlsConfiguration)
  }
}

/// Internal `CredentialsProvider` wrapping a cached STS token for chaining into
/// `ImpersonatedCredentials`. Emits only `Authorization` (never `x-goog-user-project`) on the
/// intermediate STS-to-IAM `:generateAccessToken` request and pairs each cached STS token with
/// the exact client `TLSConfiguration` that minted it.
private struct STSCredentialsProvider: CredentialsProvider, Sendable {
  let cache: TokenCache<BoundAccessToken, ContinuousClock>
  let resolvedUniverseDomain: _UniverseDomain

  func headers() async throws -> AuthHeaders {
    let bound = try await cache.token()
    return [("Authorization", "\(bound.accessToken.tokenType) \(bound.accessToken.token)")]
  }

  func headersWithTLSConfiguration() async throws -> (
    headers: AuthHeaders,
    tlsConfiguration: TLSConfiguration?
  ) {
    let bound = try await cache.token()
    let headers: AuthHeaders = [
      ("Authorization", "\(bound.accessToken.tokenType) \(bound.accessToken.token)")
    ]
    return (headers: headers, tlsConfiguration: bound.tlsConfiguration)
  }

  func universeDomain() async throws -> _UniverseDomain {
    resolvedUniverseDomain
  }
}

/// Credentials backing [Workload Identity Federation](https://cloud.google.com/iam/docs/workload-identity-federation)
/// and [Workforce Identity Federation](https://cloud.google.com/iam/docs/workforce-identity-federation).
///
/// External account credentials allow applications to access Google Cloud resources using credentials
/// from external identity providers (such as AWS, Azure Active Directory, Okta, Ping, or Apple Account)
/// without downloading or managing long-lived Google Cloud service account keys.
///
/// ### Architecture
/// 1. A third-party credential supplier (`SubjectTokenProvider`) supplies a raw identity token.
/// 2. The token is sent to the Google Cloud Security Token Service (STS) endpoint via
///    [RFC 8693 Token Exchange](https://datatracker.ietf.org/doc/html/rfc8693) to obtain a short-lived
///    Google Cloud federated access token.
/// 3. If `serviceAccountImpersonation` is configured, the federated STS token (requested with the
///    IAM scope) is chained into `ImpersonatedCredentials` (`:generateAccessToken`) to mint
///    short-lived access tokens acting as the target service account.
/// 4. If accessing workforce pools without client authentication, `workforcePoolUserProject` is
///    passed to STS in `options={"userProject": ...}`. Outgoing API billing/quota attribution
///    (`x-goog-user-project`) is controlled independently by `quotaProjectID`.
///
/// - SeeAlso: [Workforce Identity Federation Documentation](https://cloud.google.com/iam/docs/workforce-identity-federation)
/// - SeeAlso: [AIP-4117: Workforce and Workload Identity Federation](https://google.aip.dev/auth/4117)
struct ExternalAccountCredentials: CredentialsProvider, AccessTokenProvider, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  /// The OAuth 2.0 scope requested on the STS token exchange when chaining into IAM service
  /// account impersonation.
  static let iamScope = "https://www.googleapis.com/auth/iam"

  /// Either fetches tokens directly from STS, or uses STS tokens to impersonate a service account.
  ///
  /// Using an enum keeps the two modes mutually exclusive so callers can't accidentally return an
  /// intermediate IAM-scoped STS token when impersonation is configured.
  private enum Backend: Sendable {
    case direct(TokenCache<BoundAccessToken, ContinuousClock>)
    case impersonated(ImpersonatedCredentials)
  }

  /// Active token-acquisition backend (direct STS or chained IAM service account impersonation).
  private let backend: Backend

  /// Redacted textual description of the underlying subject token provider.
  private let redactedSubjectTokenProviderDescription: String

  /// The supplier providing third-party subject tokens.
  let subjectTokenProvider: any SubjectTokenProvider

  /// The Security Token Service audience identifying the workforce or workload pool provider.
  let audience: String

  /// The URI specifying the format of the subject token.
  let subjectTokenType: ExternalAccountConfig.SubjectTokenType

  /// The Security Token Service endpoint (either `.service("sts", path: "/v1/token")` or a fixed
  /// `tokenURL` override).
  let endpoint: AuthServiceEndpoint

  /// Optional client credentials for workforce identity pool authentication.
  let clientAuthentication: ClientAuthentication?

  /// Optional Google Cloud project ID sent via `x-goog-user-project` on outgoing API requests.
  let quotaProjectID: String?

  /// Optional user project ID passed to STS (`options={"userProject": ...}`) for workforce pools.
  let workforcePoolUserProject: String?

  /// Optional service account impersonation configuration applied after STS token exchange.
  let serviceAccountImpersonation: ExternalAccountConfig.ServiceAccountImpersonation?

  /// The requested OAuth 2.0 scopes for the final access token.
  let scopes: [String]

  /// The target Google Cloud universe domain.
  let universeDomain: _UniverseDomain

  /// The environment variable dictionary used by environment-dependent credential sources.
  let environment: [String: String]

  /// Initializes a new instance of `ExternalAccountCredentials` from a public `ExternalAccountConfig`.
  init(
    config: ExternalAccountConfig,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    baseTLSConfiguration: TLSConfiguration = .makeClientConfiguration()
  ) throws {
    try self.init(
      credentialSource: config.credentialSource,
      audience: config.audience,
      subjectTokenType: config.subjectTokenType,
      tokenURL: config.tokenURL,
      clientAuthentication: config.clientAuthentication,
      quotaProjectID: config.quotaProjectID,
      workforcePoolUserProject: config.workforcePoolUserProject,
      serviceAccountImpersonation: config.serviceAccountImpersonation,
      scopes: config.scopes,
      universeDomain: config.universeDomain,
      environment: environment,
      retryConfiguration: retryConfiguration,
      httpClient: httpClient,
      baseTLSConfiguration: baseTLSConfiguration
    )
  }

  /// Initializes a new instance of `ExternalAccountCredentials`.
  ///
  /// - Parameters:
  ///   - credentialSource: The source supplier for subject tokens (e.g. `.programmatic(provider)`).
  ///   - audience: The STS audience resource name.
  ///   - subjectTokenType: The STS token type URI.
  ///   - tokenURL: Optional STS token endpoint URL override. When `nil`, derives `https://sts.<universeDomain>/v1/token`.
  ///   - clientAuthentication: Optional client credentials for workforce pool authentication.
  ///   - quotaProjectID: Optional billing/quota project ID attached as `x-goog-user-project`.
  ///   - workforcePoolUserProject: Optional user project passed to STS for workforce identity pools.
  ///   - serviceAccountImpersonation: Optional service account impersonation configuration.
  ///   - scopes: Array of requested OAuth 2.0 scopes.
  ///   - universeDomain: Target universe domain.
  ///   - environment: Environment variable dictionary (defaults to `ProcessInfo.processInfo.environment`).
  ///   - retryConfiguration: Optional retry policy configuration.
  ///   - httpClient: HTTP client instance.
  ///   - baseTLSConfiguration: Base client `TLSConfiguration` used for mTLS certificate sources.
  /// - Throws: `CredentialsError.parseError` if parameters are invalid, or
  ///   `CredentialsError.credentialsNotFound` if a certificate source using `.defaultConfiguration`
  ///   cannot resolve a certificate configuration path from `environment`.
  init(
    credentialSource: ExternalAccountConfig.CredentialSource,
    audience: String,
    subjectTokenType: ExternalAccountConfig.SubjectTokenType,
    tokenURL: URL? = nil,
    clientAuthentication: ClientAuthentication? = nil,
    quotaProjectID: String? = nil,
    workforcePoolUserProject: String? = nil,
    serviceAccountImpersonation: ExternalAccountConfig.ServiceAccountImpersonation? = nil,
    scopes: [String] = [],
    universeDomain: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    baseTLSConfiguration: TLSConfiguration = .makeClientConfiguration()
  ) throws {
    let subjectTokenSource: ExternalAccountTokenProvider.SubjectTokenSource
    let redactedSubjectTokenProviderDescription: String
    switch credentialSource {
    case let .programmatic(provider):
      subjectTokenSource = .standard(provider)
      redactedSubjectTokenProviderDescription = "[redacted]"
    case let .file(fileSource):
      let provider = try FileSubjectTokenProvider(
        path: fileSource.path,
        format: fileSource.format
      )
      subjectTokenSource = .standard(provider)
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    case let .url(urlSource):
      let provider = try URLSubjectTokenProvider(
        url: urlSource.url,
        headers: urlSource.headers,
        format: urlSource.format,
        retryConfiguration: retryConfiguration,
        httpClient: httpClient
      )
      subjectTokenSource = .standard(provider)
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    case let .aws(awsSource):
      let provider = try AWSSubjectTokenProvider(
        regionalCredentialVerificationURLTemplate:
          awsSource.regionalCredentialVerificationURLTemplate,
        regionURL: awsSource.regionURL,
        securityCredentialsURL: awsSource.securityCredentialsURL,
        imdsV2SessionTokenURL: awsSource.imdsV2SessionTokenURL,
        audience: audience,
        awsEnvironment: AWSEnvironment(environment: environment),
        retryConfiguration: retryConfiguration,
        httpClient: httpClient
      )
      subjectTokenSource = .standard(provider)
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    case let .certificate(certificateSource):
      let configPath: String
      switch certificateSource.configurationSource {
      case .defaultConfiguration:
        guard let defaultPath = resolveWellKnownCertificateConfigPath(environment: environment)
        else {
          #if os(Windows)
            throw CredentialsError.credentialsNotFound(
              "Could not resolve default workload certificate configuration path; "
                + "set GOOGLE_API_CERTIFICATE_CONFIG, CLOUDSDK_CONFIG, or APPDATA"
            )
          #else
            throw CredentialsError.credentialsNotFound(
              "Could not resolve default workload certificate configuration path; "
                + "set GOOGLE_API_CERTIFICATE_CONFIG, CLOUDSDK_CONFIG, or HOME"
            )
          #endif
        }
        configPath = defaultPath
      case let .file(path):
        configPath = path
      }
      let provider = try CertificateSubjectTokenProvider(
        configPath: configPath,
        trustChainPath: certificateSource.trustChainPath,
        baseTLSConfiguration: baseTLSConfiguration
      )
      subjectTokenSource = .mtls(provider)
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    }

    try self.init(
      subjectTokenSource: subjectTokenSource,
      redactedSubjectTokenProviderDescription: redactedSubjectTokenProviderDescription,
      audience: audience,
      subjectTokenType: subjectTokenType,
      tokenURL: tokenURL,
      clientAuthentication: clientAuthentication,
      quotaProjectID: quotaProjectID,
      workforcePoolUserProject: workforcePoolUserProject,
      serviceAccountImpersonation: serviceAccountImpersonation,
      scopes: scopes,
      universeDomain: universeDomain,
      environment: environment,
      retryConfiguration: retryConfiguration,
      httpClient: httpClient
    )
  }

  /// Internal initializer accepting a pre-constructed `SubjectTokenSource` directly (used by
  /// `init(credentialSource:...)` and mTLS transport tests without runtime downcasting).
  init(
    subjectTokenSource: ExternalAccountTokenProvider.SubjectTokenSource,
    redactedSubjectTokenProviderDescription: String = "[redacted]",
    audience: String,
    subjectTokenType: ExternalAccountConfig.SubjectTokenType,
    tokenURL: URL? = nil,
    clientAuthentication: ClientAuthentication? = nil,
    quotaProjectID: String? = nil,
    workforcePoolUserProject: String? = nil,
    serviceAccountImpersonation: ExternalAccountConfig.ServiceAccountImpersonation? = nil,
    scopes: [String] = [],
    universeDomain: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient()
  ) throws {
    // Validate required configuration fields are not empty
    guard !audience.isEmpty else {
      throw CredentialsError.parseError("audience parameter must not be empty")
    }
    guard !subjectTokenType.isEmpty else {
      throw CredentialsError.parseError("subjectTokenType parameter must not be empty")
    }

    // Workforce pool validation: workforcePoolUserProject is only valid for workforce pool audiences.
    let effectiveWorkforcePoolUserProject = nonEmpty(workforcePoolUserProject)
    if effectiveWorkforcePoolUserProject != nil {
      guard isValidWorkforcePoolAudience(audience) else {
        throw CredentialsError.parseError(
          "workforcePoolUserProject should not be set for non-workforce pool credentials")
      }
    }

    let effectiveQuotaProjectID = nonEmpty(quotaProjectID)
    let effectiveScopes = scopes.isEmpty ? [ExternalAccountConfig.defaultScope] : scopes
    let effectiveUniverse = _UniverseDomain.resolveAuth(configured: universeDomain)
    let endpoint: AuthServiceEndpoint
    if let tokenURL {
      endpoint = try .fixed(tokenURL.absoluteString, settingName: "tokenURL")
    } else {
      endpoint = .service("sts", path: "/v1/token")
    }
    let resolvedTokenURL = try endpoint.resolve(universeDomain: effectiveUniverse)

    let stsScopes = serviceAccountImpersonation != nil ? [Self.iamScope] : effectiveScopes
    let stsProvider = ExternalAccountTokenProvider(
      subjectTokenSource: subjectTokenSource,
      tokenURL: resolvedTokenURL,
      subjectTokenType: subjectTokenType,
      audience: audience,
      scopes: stsScopes,
      workforcePoolUserProject: effectiveWorkforcePoolUserProject,
      clientAuthentication: clientAuthentication,
      retryConfiguration: retryConfiguration,
      httpClient: httpClient
    )
    let stsCache = TokenCache(
      provider: stsProvider,
      clock: ContinuousClock(),
      isRetryable: AuthHTTPError.isRetryable,
      shouldCachePermanentError: AuthHTTPError.shouldCachePermanentError
    )

    let backend: Backend
    if let impersonation = serviceAccountImpersonation {
      let stsSource = STSCredentialsProvider(
        cache: stsCache,
        resolvedUniverseDomain: effectiveUniverse
      )
      let effectiveRetryConfig = retryConfiguration ?? .defaultConfiguration
      let impersonated: ImpersonatedCredentials
      switch impersonation.target {
      case let .principal(targetPrincipal):
        impersonated = try ImpersonatedCredentials(
          sourceCredentials: stsSource,
          targetPrincipal: targetPrincipal,
          delegates: impersonation.delegates,
          scopes: effectiveScopes,
          lifetime: impersonation.lifetime,
          quotaProjectID: effectiveQuotaProjectID,
          universeDomain: effectiveUniverse.rawValue,
          httpClient: httpClient,
          retryConfiguration: effectiveRetryConfig
        )
      case let .url(url):
        impersonated = try ImpersonatedCredentials(
          sourceCredentials: stsSource,
          impersonationURLString: url.absoluteString,
          delegates: impersonation.delegates,
          scopes: effectiveScopes,
          lifetime: impersonation.lifetime,
          quotaProjectID: effectiveQuotaProjectID,
          universeDomain: effectiveUniverse.rawValue,
          httpClient: httpClient,
          retryConfiguration: effectiveRetryConfig
        )
      }
      backend = .impersonated(impersonated)
    } else {
      backend = .direct(stsCache)
    }

    self.subjectTokenProvider = subjectTokenSource.subjectTokenProvider
    self.redactedSubjectTokenProviderDescription = redactedSubjectTokenProviderDescription
    self.audience = audience
    self.subjectTokenType = subjectTokenType
    self.endpoint = endpoint
    self.quotaProjectID = effectiveQuotaProjectID
    self.workforcePoolUserProject = effectiveWorkforcePoolUserProject
    self.serviceAccountImpersonation = serviceAccountImpersonation
    self.clientAuthentication = clientAuthentication
    self.scopes = effectiveScopes
    self.universeDomain = effectiveUniverse
    self.environment = environment
    self.backend = backend
  }

  /// Exposed internally for unit tests verifying chained impersonation refresh behavior.
  var impersonatedTokenProvider: ImpersonatedTokenProvider? {
    switch backend {
    case .direct:
      return nil
    case let .impersonated(impersonated):
      return impersonated.provider
    }
  }

  func accessToken() async throws -> AccessToken {
    switch backend {
    case let .direct(cache):
      return try await cache.token().accessToken
    case let .impersonated(impersonated):
      return try await impersonated.accessToken()
    }
  }

  /// Returns authorization headers containing the federated (or impersonated) access token.
  ///
  /// Includes `Authorization: <token_type> <access_token>` and, if configured,
  /// `x-goog-user-project: <quotaProjectID>`.
  ///
  /// - Returns: The HTTP header fields to apply to the request.
  /// - Throws: `CredentialsError.cannotFetchToken` if token resolution fails.
  func headers() async throws -> AuthHeaders {
    switch backend {
    case let .direct(cache):
      let bound = try await cache.token()
      return directHeaders(for: bound.accessToken)
    case let .impersonated(impersonated):
      return try await impersonated.headers()
    }
  }

  func headersWithTLSConfiguration() async throws -> (
    headers: AuthHeaders,
    tlsConfiguration: TLSConfiguration?
  ) {
    switch backend {
    case let .direct(cache):
      let bound = try await cache.token()
      return (
        headers: directHeaders(for: bound.accessToken),
        tlsConfiguration: bound.tlsConfiguration
      )
    case let .impersonated(impersonated):
      return (headers: try await impersonated.headers(), tlsConfiguration: nil)
    }
  }

  private func directHeaders(for token: AccessToken) -> AuthHeaders {
    var headers: AuthHeaders = [("Authorization", "\(token.tokenType) \(token.token)")]
    if let project = quotaProjectID {
      headers.append(name: "x-goog-user-project", value: project)
    }
    return headers
  }

  func universeDomain() async throws -> _UniverseDomain {
    return self.universeDomain
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "ExternalAccountCredentials(subjectTokenProvider: \(redactedSubjectTokenProviderDescription), "
      + "audience: \(String(reflecting: audience)), "
      + "subjectTokenType: \(String(reflecting: subjectTokenType)), "
      + "endpoint: \(String(reflecting: endpoint)), "
      + "clientAuthentication: \(String(reflecting: clientAuthentication)), "
      + "quotaProjectID: \(String(reflecting: quotaProjectID)), "
      + "workforcePoolUserProject: \(String(reflecting: workforcePoolUserProject)), "
      + "serviceAccountImpersonation: \(String(reflecting: serviceAccountImpersonation)), "
      + "scopes: \(String(reflecting: scopes)), "
      + "universeDomain: \(String(reflecting: universeDomain)))"
  }
}

/// Helper function to validate if the audience refers to a workforce identity pool.
///
/// Workforce pool audience strings follow the pattern:
/// `//iam.{universe_domain}/locations/{location}/workforcePools/{pool}/providers/{provider}`
/// (for example, `//iam.googleapis.com/locations/global/workforcePools/{pool}/providers/{provider}`),
/// or the relative resource path `locations/{location}/workforcePools/{pool}/providers/{provider}`.
///
/// - Parameter audience: The audience string to validate.
/// - Returns: `true` if the audience represents a valid workforce pool format, `false` otherwise.
func isValidWorkforcePoolAudience(_ audience: String) -> Bool {
  guard
    let url = URLComponents(string: audience),
    url.scheme == nil,
    url.user == nil,
    url.password == nil,
    url.port == nil,
    url.query == nil,
    url.fragment == nil
  else {
    return false
  }

  let path: Substring
  if let host = url.host {
    guard
      host.lowercased().hasPrefix("iam."),
      host.count > "iam.".count,
      url.percentEncodedPath.hasPrefix("/")
    else {
      return false
    }
    path = url.percentEncodedPath.dropFirst()
  } else {
    path = Substring(url.percentEncodedPath)
  }

  let segments = path.split(separator: "/", omittingEmptySubsequences: false)
  guard segments.count == 6 else { return false }

  return segments[0] == "locations"
    && !segments[1].isEmpty
    && segments[2] == "workforcePools"
    && !segments[3].isEmpty
    && segments[4] == "providers"
    && !segments[5].isEmpty
}
