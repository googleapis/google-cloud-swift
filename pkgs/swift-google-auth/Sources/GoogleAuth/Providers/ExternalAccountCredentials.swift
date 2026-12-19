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
import Synchronization

/// Internal refinement of `SubjectTokenProvider` for mutual TLS sources that supply a matching
/// client `TLSConfiguration` alongside each subject token snapshot.
protocol MTLSSubjectTokenProvider: SubjectTokenProvider {
  /// Loads the subject token and matching client `TLSConfiguration` from a single consistent read.
  func subjectTokenWithTLSConfiguration() async throws -> (
    subjectToken: String,
    tlsConfiguration: TLSConfiguration
  )
}

/// Retryable internal error thrown when a cached certificate-bound STS token no longer has a
/// recorded client `TLSConfiguration` in `TokenTLSBindingStore`, preventing a silent downgrade
/// to a non-mTLS connection (which would trigger a permanent HTTP 401 from `iamcredentials.mtls.*`).
enum TokenTLSBindingError: Error, Sendable, ClassifiedAuthError, CustomStringConvertible,
  CustomDebugStringConvertible
{
  case missingBinding

  var errorDisposition: TokenErrorDisposition {
    .retryable
  }

  var description: String {
    "Missing mTLS client certificate binding for cached STS token; retry to refresh"
  }

  var debugDescription: String {
    "TokenTLSBindingError.missingBinding: \(description)"
  }
}

/// Bounded thread-safe mapping from STS access token strings to the client `TLSConfiguration`
/// presented when minting each certificate-bound STS token.
///
/// Retains the most recent two bindings so a concurrent proactive STS refresh cannot evict the
/// binding for an STS token currently being presented to `iamcredentials.mtls.*`.
final class TokenTLSBindingStore: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  private let bindings = Mutex<[(token: String, tlsConfiguration: TLSConfiguration)]>([])

  var description: String {
    "TokenTLSBindingStore"
  }

  var debugDescription: String {
    "TokenTLSBindingStore"
  }

  func record(token: String, tlsConfiguration: TLSConfiguration) {
    bindings.withLock { entries in
      entries.removeAll { $0.token == token }
      entries.append((token: token, tlsConfiguration: tlsConfiguration))
      if entries.count > 2 {
        entries.removeFirst(entries.count - 2)
      }
    }
  }

  func tlsConfiguration(for token: String) -> TLSConfiguration? {
    bindings.withLock { entries in
      entries.last { $0.token == token }?.tlsConfiguration
    }
  }
}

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
  /// The underlying supplier providing raw third-party subject tokens.
  private let subjectTokenProvider: any SubjectTokenProvider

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

  /// Optional store recording the client `TLSConfiguration` bound to each minted STS token.
  private let tlsBindingStore: TokenTLSBindingStore?

  /// Initializes a new instance of `ExternalAccountTokenProvider`.
  ///
  /// - Parameters:
  ///   - subjectTokenProvider: Supplier providing third-party subject tokens.
  ///   - tokenURL: Security Token Service endpoint URL.
  ///   - subjectTokenType: STS token type identifier URI.
  ///   - audience: STS audience resource name.
  ///   - scopes: Requested OAuth 2.0 scopes.
  ///   - workforcePoolUserProject: Optional user project ID passed to STS (`options={"userProject": ...}`) for workforce pools.
  ///   - clientAuthentication: Optional client credentials for workforce pool authentication.
  ///   - retryConfiguration: Optional retry configuration.
  ///   - httpClient: HTTP client instance.
  ///   - tlsBindingStore: Optional store recording `(accessToken, tlsConfiguration)` bindings.
  init(
    subjectTokenProvider: any SubjectTokenProvider,
    tokenURL: URL,
    subjectTokenType: ExternalAccountConfig.SubjectTokenType,
    audience: String,
    scopes: [String],
    workforcePoolUserProject: String?,
    clientAuthentication: ClientAuthentication? = nil,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    tlsBindingStore: TokenTLSBindingStore? = nil
  ) {
    self.subjectTokenProvider = subjectTokenProvider
    self.tokenURL = tokenURL
    self.subjectTokenType = subjectTokenType
    self.audience = audience
    self.scopes = scopes
    self.workforcePoolUserProject = nonEmpty(workforcePoolUserProject)
    self.clientAuthentication = clientAuthentication
    self.retryConfiguration = retryConfiguration
    self.stsHandler = STSHandler(httpClient: httpClient)
    self.tlsBindingStore = tlsBindingStore
  }

  /// Fetches a fresh Google Cloud access token by retrieving a subject token and exchanging it via STS.
  ///
  /// - Returns: A valid `AccessToken` containing the exchanged access token string and expiration date.
  /// - Throws: `CredentialsError.cannotFetchToken` if subject token acquisition fails or STS rejects the exchange request.
  @concurrent
  func fetchToken() async throws -> AccessToken {
    let subjectToken: String
    let tlsConfiguration: TLSConfiguration?
    do {
      if let mtlsProvider = subjectTokenProvider as? any MTLSSubjectTokenProvider {
        let material = try await mtlsProvider.subjectTokenWithTLSConfiguration()
        subjectToken = material.subjectToken
        tlsConfiguration = material.tlsConfiguration
      } else {
        subjectToken = try await subjectTokenProvider.subjectToken()
        tlsConfiguration = nil
      }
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
          tlsConfiguration: tlsConfiguration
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

    if let tlsConfiguration {
      tlsBindingStore?.record(token: response.accessToken, tlsConfiguration: tlsConfiguration)
    }

    let expirationDate = Date().addingTimeInterval(Double(response.expiresIn))
    return AccessToken(
      token: response.accessToken,
      tokenType: response.tokenType,
      expirationDate: expirationDate
    )
  }
}

/// Internal `MTLSCredentialsProvider` wrapping a cached STS token for chaining into
/// `ImpersonatedCredentials`. Emits only `Authorization` (never `x-goog-user-project`) on the
/// intermediate STS-to-IAM `:generateAccessToken` request and pairs each cached STS token with
/// the exact client `TLSConfiguration` that minted it.
private struct STSCredentialsProvider: MTLSCredentialsProvider, Sendable {
  let cache: TokenCache<ContinuousClock>
  let resolvedUniverseDomain: _UniverseDomain
  let tlsBindingStore: TokenTLSBindingStore?

  func headers() async throws -> AuthHeaders {
    let token = try await cache.token()
    return [("Authorization", "\(token.tokenType) \(token.token)")]
  }

  func headersWithTLSConfiguration() async throws -> (
    headers: AuthHeaders,
    tlsConfiguration: TLSConfiguration?
  ) {
    let token = try await cache.token()
    let headers: AuthHeaders = [("Authorization", "\(token.tokenType) \(token.token)")]
    guard let tlsBindingStore else {
      return (headers: headers, tlsConfiguration: nil)
    }
    guard let tlsConfiguration = tlsBindingStore.tlsConfiguration(for: token.token) else {
      throw CredentialsError.cannotFetchToken(
        message: "Could not resolve mTLS client certificate binding for STS token.",
        underlyingError: TokenTLSBindingError.missingBinding
      )
    }
    return (headers: headers, tlsConfiguration: tlsConfiguration)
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
struct ExternalAccountCredentials: MTLSCredentialsProvider, AccessTokenProvider, Sendable,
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
    case direct(TokenCache<ContinuousClock>)
    case impersonated(ImpersonatedCredentials)
  }

  /// Active token-acquisition backend (direct STS or chained IAM service account impersonation).
  private let backend: Backend

  /// Optional binding store pairing certificate-bound STS tokens with the client
  /// `TLSConfiguration` that minted them.
  let tlsBindingStore: TokenTLSBindingStore?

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
  /// - Throws: `CredentialsError.parseError` if parameters are invalid.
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
    let subjectTokenProvider: any SubjectTokenProvider
    let redactedSubjectTokenProviderDescription: String
    switch credentialSource {
    case let .programmatic(provider):
      subjectTokenProvider = provider
      redactedSubjectTokenProviderDescription = "[redacted]"
    case let .file(fileSource):
      let provider = try FileSubjectTokenProvider(
        path: fileSource.path,
        format: fileSource.format
      )
      subjectTokenProvider = provider
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    case let .url(urlSource):
      let provider = try URLSubjectTokenProvider(
        url: urlSource.url,
        headers: urlSource.headers,
        format: urlSource.format,
        retryConfiguration: retryConfiguration,
        httpClient: httpClient
      )
      subjectTokenProvider = provider
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    case let .certificate(certificateSource):
      let providerConfigSource: CertificateSubjectTokenProvider.ConfigurationSource
      switch certificateSource.configurationSource {
      case .defaultConfiguration:
        providerConfigSource = .defaultConfiguration
      case let .file(path):
        providerConfigSource = .file(path)
      }
      let provider = try CertificateSubjectTokenProvider(
        configurationSource: providerConfigSource,
        trustChainPath: certificateSource.trustChainPath,
        environment: environment,
        baseTLSConfiguration: baseTLSConfiguration
      )
      subjectTokenProvider = provider
      redactedSubjectTokenProviderDescription = String(reflecting: provider)
    }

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

    let tlsBindingStore: TokenTLSBindingStore? =
      subjectTokenProvider is any MTLSSubjectTokenProvider ? TokenTLSBindingStore() : nil

    let stsScopes = serviceAccountImpersonation != nil ? [Self.iamScope] : effectiveScopes
    let stsProvider = ExternalAccountTokenProvider(
      subjectTokenProvider: subjectTokenProvider,
      tokenURL: resolvedTokenURL,
      subjectTokenType: subjectTokenType,
      audience: audience,
      scopes: stsScopes,
      workforcePoolUserProject: effectiveWorkforcePoolUserProject,
      clientAuthentication: clientAuthentication,
      retryConfiguration: retryConfiguration,
      httpClient: httpClient,
      tlsBindingStore: tlsBindingStore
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
        resolvedUniverseDomain: effectiveUniverse,
        tlsBindingStore: tlsBindingStore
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

    self.subjectTokenProvider = subjectTokenProvider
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
    self.tlsBindingStore = tlsBindingStore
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
      return try await cache.token()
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
      let token = try await cache.token()
      return directHeaders(for: token)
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
      let token = try await cache.token()
      let headers = directHeaders(for: token)
      guard let tlsBindingStore else {
        return (headers: headers, tlsConfiguration: nil)
      }
      guard let tlsConfiguration = tlsBindingStore.tlsConfiguration(for: token.token) else {
        throw CredentialsError.cannotFetchToken(
          message: "Could not resolve mTLS client certificate binding for STS token.",
          underlyingError: TokenTLSBindingError.missingBinding
        )
      }
      return (headers: headers, tlsConfiguration: tlsConfiguration)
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
