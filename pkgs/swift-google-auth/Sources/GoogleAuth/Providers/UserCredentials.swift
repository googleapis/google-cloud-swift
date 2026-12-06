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

/// Adapter registered with `CredentialParserRegistry` to construct `UserCredentials`
/// from raw `"authorized_user"` ADC JSON `Data`.
struct UserCredentialsParser: CredentialSourceParser {
  static let type = "authorized_user"

  init() {}

  func parse(
    data: Data,
    quotaProjectID: String?,
    universeDomain: _UniverseDomain?,
    scopes: [String],
    environment: [String: String]
  ) throws -> any CredentialsProvider {
    return try UserCredentials(
      keyJSON: data,
      quotaProjectID: quotaProjectID,
      universeDomain: universeDomain?.rawValue,
      scopes: scopes
    )
  }
}

/// An authentication provider backed by an Authorized User OAuth 2.0 credentials file.
///
/// [User Accounts](https://cloud.google.com/docs/authentication#user-accounts) represent human developers
/// or administrators managed as Google Accounts via Google Workspace or Cloud Identity. These credentials
/// utilize an OAuth 2.0 refresh token obtained through the standard Authorization Code grant
/// ([RFC 6749 Section 4.1](https://datatracker.ietf.org/doc/html/rfc6749#section-4.1)), typically created by running
/// `gcloud auth application-default login`.
///
/// The credentials automatically exchange the refresh token for short-lived access tokens via Google's token
/// endpoint (`https://oauth2.googleapis.com/token`) before expiry.
///
/// **Universe Domain Constraint**: User accounts are only supported in the default Google Cloud universe
/// (`googleapis.com`). Initializing user credentials in a custom universe domain throws `CredentialsError.notSupported`.
///
/// **Quota Projects**: Because user credentials are not associated with a specific Google Cloud project,
/// APIs typically require a quota project ID to attribute billing and rate limits. The project ID is sent
/// via the `x-goog-user-project` HTTP header.
struct UserCredentials: CredentialsProvider, AccessTokenProvider, Sendable {
  private let cache: TokenCache<ContinuousClock>
  let provider: UserAccountTokenProvider
  let quotaProjectID: String?

  /// Initializes `UserCredentials` from parsed user account credential data.
  ///
  /// - Parameters:
  ///   - user: The parsed user account credential data.
  ///   - quotaProjectID: An optional project ID used for quota and billing purposes.
  ///   - universeDomain: An optional universe domain to constrain the credentials to (defaults to `googleapis.com`).
  ///   - scopes: Scopes requested for the access token.
  ///   - httpClient: The HTTP client used for token refresh requests.
  ///   - retryConfiguration: The retry configuration for token refresh requests.
  /// - Throws: `CredentialsError.notSupported` if a non-default universe domain is configured, or
  ///   `CredentialsError.parseError` if the token URI is invalid.
  static func validateUniverseDomain(_ universeDomain: _UniverseDomain) throws {
    guard universeDomain.isDefault else {
      throw CredentialsError.notSupported(
        "User accounts are only supported in the default (\(_UniverseDomain.defaultRawValue)) universe: \(universeDomain)"
      )
    }
  }

  init(
    user: UserAccountData,
    quotaProjectID: String? = nil,
    universeDomain: String? = nil,
    scopes: [String] = [],
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    retryConfiguration: RetryConfiguration = .defaultConfiguration
  ) throws {
    if let configuredUniverse = nonEmpty(universeDomain) {
      try Self.validateUniverseDomain(_UniverseDomain(configuredUniverse))
    }
    if let userUniverse = nonEmpty(user.universeDomain) {
      try Self.validateUniverseDomain(_UniverseDomain(userUniverse))
    }
    self.quotaProjectID = nonEmpty(quotaProjectID) ?? nonEmpty(user.quotaProjectId)

    // Resolve and validate `token_uri` against the Google Default Universe (`googleapis.com`).
    let resolvedEndpoint = try _UniverseDomain.default.resolveServiceEndpoint(
      override: nonEmpty(user.tokenUri),
      service: "oauth2",
      defaultPath: "/token",
      settingName: "token_uri"
    )

    let provider = UserAccountTokenProvider(
      user: user,
      scopes: scopes,
      tokenURL: resolvedEndpoint.url,
      tokenHostHeader: resolvedEndpoint.hostHeader,
      retryConfiguration: retryConfiguration,
      httpClient: httpClient
    )
    self.provider = provider

    self.cache = TokenCache(
      provider: provider,
      isRetryable: AuthHTTPError.isRetryable,
      shouldCachePermanentError: AuthHTTPError.shouldCachePermanentError
    )
  }

  /// Initializes `UserCredentials` from a raw JSON data payload.
  ///
  /// - Parameters:
  ///   - keyJSON: The JSON data containing the user account credentials.
  ///   - quotaProjectID: An optional project ID used for quota and billing purposes.
  ///   - universeDomain: An optional universe domain to constrain the credentials to (defaults to `googleapis.com`).
  ///   - scopes: Scopes requested for the access token.
  /// - Throws: A `CredentialsError.parseError` if the JSON data is invalid or missing required fields.
  init(
    keyJSON: Data,
    quotaProjectID: String? = nil,
    universeDomain: String? = nil,
    scopes: [String] = []
  ) throws {
    let key: UserAccountData
    do {
      let decoder = JSONDecoder()
      decoder.keyDecodingStrategy = .convertFromSnakeCase
      key = try decoder.decode(UserAccountData.self, from: keyJSON)
    } catch {
      throw CredentialsError.parseError(
        "Failed to parse User Account key JSON: \(error.localizedDescription)"
      )
    }

    try self.init(
      user: key,
      quotaProjectID: quotaProjectID,
      universeDomain: universeDomain,
      scopes: scopes
    )
  }

  func accessToken() async throws -> AccessToken {
    return try await cache.token()
  }

  func headers() async throws -> AuthHeaders {
    let token = try await cache.token()
    var headers: AuthHeaders = [("Authorization", "\(token.tokenType) \(token.token)")]
    if let quotaProjectID = quotaProjectID {
      headers.append(name: "x-goog-user-project", value: quotaProjectID)
    }
    return headers
  }
}

extension UserCredentials: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String {
    debugDescription
  }

  var debugDescription: String {
    let quotaDescription = quotaProjectID.map(String.init(reflecting:)) ?? "nil"
    return
      "UserCredentials(user: \(String(reflecting: provider.user)), scopes: \(String(reflecting: provider.scopes)), tokenURL: \(String(reflecting: provider.tokenURL.absoluteString)), quotaProjectID: \(quotaDescription))"
  }
}
