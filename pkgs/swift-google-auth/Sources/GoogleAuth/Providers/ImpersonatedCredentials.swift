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
import GoogleWKT

/// Adapter registered with `CredentialParserRegistry` to construct `ImpersonatedCredentials`
/// from raw `"impersonated_service_account"` ADC JSON `Data`.
struct ImpersonatedServiceAccountParser: CredentialSourceParser {
  static let type = "impersonated_service_account"

  init() {}

  func parse(
    data: Data,
    quotaProjectID: String?,
    universeDomain: _UniverseDomain?,
    scopes: [String],
    environment: [String: String]
  ) throws -> any CredentialsProvider {
    let payload: ImpersonatedServiceAccountData
    do {
      payload = try JSONDecoder().decode(ImpersonatedServiceAccountData.self, from: data)
    } catch {
      throw CredentialsError.parseError(
        "Failed to parse Impersonated Service Account key JSON: \(error.localizedDescription)"
      )
    }

    // Extract the embedded credential's `"type"` discriminator so we can route it to the
    // appropriate registered `CredentialSourceParser`.
    guard case let .string(sourceType)? = payload.sourceCredentials["type"] else {
      throw CredentialsError.parseError(
        "Missing or invalid 'type' in Impersonated Service Account source_credentials"
      )
    }

    let sourceData: Data
    do {
      sourceData = try JSONEncoder().encode(payload.sourceCredentials)
    } catch {
      throw CredentialsError.parseError(
        "Failed to encode Impersonated Service Account source_credentials: \(error.localizedDescription)"
      )
    }

    let payloadUniverse = _UniverseDomain(nonEmpty: payload.universeDomain)
    if let universeDomain, let payloadUniverse, universeDomain != payloadUniverse {
      throw CredentialsError.parseError(
        "The configured universe_domain (\(universeDomain)) does not match the impersonated_service_account universe_domain (\(payloadUniverse))."
      )
    }
    let explicitUniverseDomain = universeDomain ?? payloadUniverse
    if let explicitUniverseDomain,
      case let .string(sourceUniverseRaw)? = payload.sourceCredentials["universe_domain"],
      let sourceUniverse = _UniverseDomain(nonEmpty: sourceUniverseRaw),
      sourceUniverse != explicitUniverseDomain
    {
      let explicitSource =
        universeDomain != nil
        ? "the configured universe_domain"
        : "the impersonated_service_account universe_domain"
      throw CredentialsError.parseError(
        "The universe_domain in source_credentials (\(sourceUniverse)) does not match \(explicitSource) (\(explicitUniverseDomain))."
      )
    }
    let effectiveQuotaProjectID =
      nonEmpty(quotaProjectID) ?? nonEmpty(payload.quotaProjectId)

    // Resolve the underlying source credential provider via the registry:
    // - Pass `quotaProjectID: nil` so the outer quota project applies to the impersonated
    //   credentials rather than overriding the source credential's own quota project.
    // - Pass `universeDomain: explicitUniverseDomain` (without defaulting early to `.default`) so
    //   embedded `source_credentials` can supply its own `universe_domain` when neither the ADC
    //   override nor the outer JSON specifies one.
    // - Pass `scopes: []` so `authorized_user` refresh token exchanges use their bound scopes
    //   while `service_account` and `external_account` providers default to `cloud-platform`.
    guard
      let sourceProvider = try CredentialParserRegistry.shared.parse(
        type: sourceType,
        data: sourceData,
        quotaProjectID: nil,
        universeDomain: explicitUniverseDomain,
        scopes: [],
        environment: environment
      )
    else {
      throw CredentialsError.notSupported(
        "Unsupported source_credentials type in impersonated_service_account: \(sourceType)"
      )
    }

    return try ImpersonatedCredentials(
      sourceCredentials: sourceProvider,
      impersonationURLString: payload.serviceAccountImpersonationUrl,
      delegates: payload.delegates ?? [],
      scopes: scopes,
      lifetime: .seconds(3600),
      quotaProjectID: effectiveQuotaProjectID,
      universeDomain: explicitUniverseDomain?.rawValue
    )
  }
}

/// An authentication provider that impersonates a Google Cloud service account via the IAM Credentials API.
///
/// Exchanges authentication headers from a base `sourceCredentials` provider for short-lived access tokens
/// representing the target service account, caching and proactively refreshing the resulting token via `TokenCache`.
///
/// - SeeAlso: [AIP-4110: Application Default Credentials](https://google.aip.dev/auth/4110)
/// - SeeAlso: [Service Account Impersonation](https://cloud.google.com/iam/docs/service-account-impersonation)
struct ImpersonatedCredentials: CredentialsProvider, AccessTokenProvider, Sendable {
  private let cache: TokenCache<ContinuousClock>
  let provider: ImpersonatedTokenProvider
  let quotaProjectID: String?

  /// Initializes `ImpersonatedCredentials` for a target service account principal.
  init(
    sourceCredentials: any CredentialsProvider,
    targetPrincipal: String,
    delegates: [String] = [],
    scopes: [String] = [],
    lifetime: Duration = .seconds(3600),
    quotaProjectID: String? = nil,
    universeDomain: String? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    retryConfiguration: RetryConfiguration = .defaultConfiguration
  ) throws {
    let normalizedUniverse = _UniverseDomain(nonEmpty: universeDomain)
    let resourceName = try Self.normalizeServiceAccountResourceName(targetPrincipal)
    let endpoint = AuthServiceEndpoint.service(
      "iamcredentials",
      path: "/v1/\(resourceName):generateAccessToken"
    )
    // Eagerly validate that the configured universe domain can materialize a valid IAM URL.
    _ = try endpoint.resolve(universeDomain: normalizedUniverse ?? .default)

    try self.init(
      sourceCredentials: sourceCredentials,
      endpoint: endpoint,
      delegates: delegates,
      scopes: scopes,
      lifetime: lifetime,
      quotaProjectID: quotaProjectID,
      universeDomainOverride: normalizedUniverse,
      httpClient: httpClient,
      retryConfiguration: retryConfiguration
    )
  }

  /// Initializes `ImpersonatedCredentials` using an explicit `service_account_impersonation_url`.
  init(
    sourceCredentials: any CredentialsProvider,
    impersonationURLString: String,
    delegates: [String] = [],
    scopes: [String] = [],
    lifetime: Duration = .seconds(3600),
    quotaProjectID: String? = nil,
    universeDomain: String? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    retryConfiguration: RetryConfiguration = .defaultConfiguration
  ) throws {
    let normalizedUniverse = _UniverseDomain(nonEmpty: universeDomain)
    let endpoint = try AuthServiceEndpoint.fixed(
      impersonationURLString,
      settingName: "service_account_impersonation_url",
      requireNonRootPath: true,
      allowQuery: false
    )

    try self.init(
      sourceCredentials: sourceCredentials,
      endpoint: endpoint,
      delegates: delegates,
      scopes: scopes,
      lifetime: lifetime,
      quotaProjectID: quotaProjectID,
      universeDomainOverride: normalizedUniverse,
      httpClient: httpClient,
      retryConfiguration: retryConfiguration
    )
  }

  private init(
    sourceCredentials: any CredentialsProvider,
    endpoint: AuthServiceEndpoint,
    delegates: [String],
    scopes: [String],
    lifetime: Duration,
    quotaProjectID: String?,
    universeDomainOverride: _UniverseDomain?,
    httpClient: AuthHTTPClient,
    retryConfiguration: RetryConfiguration
  ) throws {
    guard lifetime >= .seconds(1), lifetime <= .seconds(43_200) else {
      throw CredentialsError.parseError(
        "Impersonated token lifetime must be between 1 and 43200 seconds"
      )
    }
    let lifetimeDuration = try WKTDuration(
      seconds: lifetime.components.seconds,
      nanos: Int32(lifetime.components.attoseconds / 1_000_000_000)
    )

    if let universeDomainOverride, sourceCredentials is UserCredentials {
      try UserCredentials.validateUniverseDomain(universeDomainOverride)
    }

    let effectiveScopes =
      scopes.isEmpty ? [ImpersonatedServiceAccountConfig.defaultScope] : scopes
    let normalizedDelegates = try delegates.map(Self.normalizeServiceAccountResourceName)

    self.quotaProjectID = nonEmpty(quotaProjectID)

    let provider = ImpersonatedTokenProvider(
      sourceCredentials: sourceCredentials,
      endpoint: endpoint,
      universeDomainOverride: universeDomainOverride,
      scopes: effectiveScopes,
      delegates: normalizedDelegates,
      lifetime: lifetimeDuration,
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

  func accessToken() async throws -> AccessToken {
    return try await cache.token()
  }

  func headers() async throws -> AuthHeaders {
    let token = try await cache.token()
    var headers: AuthHeaders = [("Authorization", "\(token.tokenType) \(token.token)")]
    if let quotaProjectID = quotaProjectID, !quotaProjectID.isEmpty {
      headers.append(name: "x-goog-user-project", value: quotaProjectID)
    }
    return headers
  }

  func universeDomain() async throws -> _UniverseDomain {
    if let override = self.provider.universeDomainOverride {
      return override
    }
    return try await self.provider.sourceCredentials.universeDomain()
  }

  /// Normalizes and validates a service account email or resource name into
  /// `projects/{project}/serviceAccounts/{principal}` format.
  static func normalizeServiceAccountResourceName(_ principal: String) throws -> String {
    guard
      !principal.isEmpty,
      !principal.contains(".."),
      !principal.unicodeScalars.contains(where: {
        $0.properties.isWhitespace || $0 == "?" || $0 == "#" || $0 == ":"
      })
    else {
      throw CredentialsError.parseError(
        "Invalid service account principal: '\(principal)'"
      )
    }

    if principal.contains("/") {
      let segments = principal.split(separator: "/", omittingEmptySubsequences: false)
      guard
        segments.count == 4,
        segments[0] == "projects",
        !segments[1].isEmpty,
        segments[1] != ".",
        segments[2] == "serviceAccounts",
        !segments[3].isEmpty,
        segments[3] != "."
      else {
        throw CredentialsError.parseError(
          "Invalid service account resource name: '\(principal)'"
        )
      }
      return principal
    }

    guard principal != "." else {
      throw CredentialsError.parseError(
        "Invalid service account principal: '\(principal)'"
      )
    }
    return "projects/-/serviceAccounts/\(principal)"
  }
}
