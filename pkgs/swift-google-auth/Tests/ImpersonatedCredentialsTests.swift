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

import AsyncHTTPClient
import Foundation
import GoogleWKT
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Testing

@_spi(GoogleCloudInternal) @testable import GoogleAuth

private struct StaticSourceCredentials: CredentialsProvider {
  let authHeaders: AuthHeaders
  var customUniverseDomain: String = _UniverseDomain.defaultRawValue

  func headers() async throws -> AuthHeaders {
    authHeaders
  }

  func universeDomain() async throws -> _UniverseDomain {
    _UniverseDomain.resolveAuth(configured: customUniverseDomain)
  }
}

private struct FailingSourceCredentials: CredentialsProvider {
  struct SourceError: Error {}

  func headers() async throws -> AuthHeaders {
    throw SourceError()
  }
}

@Suite struct ImpersonatedCredentialsTests {
  @Test func generatesAccessTokenWithDefaultParametersAndDelegates() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [
        ("Authorization", "Bearer source-access-token"),
        ("x-goog-user-project", "source-quota-project"),
      ]
    )

    let expectedURL =
      "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == expectedURL)
        #expect(request.method == .POST)
        #expect(request.headers["Authorization"] == ["Bearer source-access-token"])
        #expect(request.headers["x-goog-user-project"] == ["source-quota-project"])
        #expect(request.headers["Content-Type"] == ["application/json"])

        guard let bodyBuffer = try await request.body?.collect(upTo: 1024 * 1024) else {
          Issue.record("Expected HTTP request body")
          return HTTPClientResponse(version: .http2, status: .badRequest)
        }
        let bodyData = Data(buffer: bodyBuffer)
        let decodedBody = try JSONDecoder().decode(
          IAMGenerateAccessTokenRequest.self, from: bodyData)
        #expect(decodedBody.scope == ["https://www.googleapis.com/auth/cloud-platform"])
        #expect(
          decodedBody.delegates == [
            "projects/-/serviceAccounts/delegate1@project.iam.gserviceaccount.com",
            "projects/-/serviceAccounts/delegate2@project.iam.gserviceaccount.com",
          ]
        )
        #expect(decodedBody.lifetime == (try WKTDuration(seconds: 3600)))

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      delegates: [
        "delegate1@project.iam.gserviceaccount.com",
        "projects/-/serviceAccounts/delegate2@project.iam.gserviceaccount.com",
      ],
      quotaProjectID: "impersonated-quota-project",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-impersonated-token")
    #expect(headers["x-goog-user-project"] == "impersonated-quota-project")
  }

  @Test func customUniverseDomainScopesLifetimeAndResourceName() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")],
      customUniverseDomain: "my-universe.com"
    )

    let expectedURL =
      "https://iamcredentials.my-universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-custom-universe-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-05-15T12:30:45.123456789Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == expectedURL)
        guard let bodyBuffer = try await request.body?.collect(upTo: 1024 * 1024) else {
          Issue.record("Expected HTTP request body")
          return HTTPClientResponse(version: .http2, status: .badRequest)
        }
        let bodyData = Data(buffer: bodyBuffer)
        let decodedBody = try JSONDecoder().decode(
          IAMGenerateAccessTokenRequest.self, from: bodyData)
        #expect(decodedBody.scope == ["scope1", "scope2"])
        #expect(decodedBody.delegates == nil)
        #expect(decodedBody.lifetime == (try WKTDuration(seconds: 1800)))

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "projects/-/serviceAccounts/target@project.iam.gserviceaccount.com",
      scopes: ["scope1", "scope2"],
      lifetime: .seconds(1800),
      universeDomain: "my-universe.com",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-custom-universe-token")
    #expect(headers["x-goog-user-project"] == nil)
  }

  @Test func cachesTokenAndPreventsDuplicateIAMCalls() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")]
    )
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-cached-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)
    let callCounter = CallCounter()

    let mock = MockHTTPClient([
      { _ in
        callCounter.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers1 = try await creds.headers()
    let headers2 = try await creds.headers()

    #expect(headers1["Authorization"] == "Bearer mock-cached-token")
    #expect(headers2["Authorization"] == "Bearer mock-cached-token")
    #expect(callCounter.getCount() == 1)
  }

  @Test func retriesTransientIAMErrorAndRecovers() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")]
    )
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-recovered-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)
    let attempts = CallCounter()

    let mock = MockHTTPClient([
      { _ in
        attempts.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      },
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2,
      initialDelay: .milliseconds(1),
      multiplier: 1.0,
      maxDelay: .milliseconds(1)
    )

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: mock),
      retryConfiguration: retryConfig
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-recovered-token")
    #expect(attempts.getCount() == 2)
  }

  @Test func doesNotRetryPermanentIAMError() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")]
    )
    let attempts = CallCounter()

    let mock = MockHTTPClient([
      { _ in
        attempts.increment()
        return HTTPClientResponse(version: .http2, status: .forbidden)
      }
    ])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case let .cannotFetchToken(_, underlyingError1) = error1 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error1))")
      return
    }
    #expect(underlyingError1 is AuthHTTPError)
    #expect(attempts.getCount() == 1)

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case .cannotFetchToken = error2 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error2))")
      return
    }
    #expect(attempts.getCount() == 1)
  }

  @Test func propagatesSourceCredentialsError() async throws {
    let source = FailingSourceCredentials()
    let mock = MockHTTPClient([])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case let .cannotFetchToken(message, underlyingError) = error else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error))")
      return
    }
    #expect(message.contains("source credentials"))
    #expect(underlyingError is FailingSourceCredentials.SourceError)
  }

  @Test func invalidExpireTimeThrowsNonRetryableCannotFetchToken() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")]
    )
    let responseData = Data(
      #"{"access_token":"mock-bad-expiry","expire_time":"not-a-timestamp"}"#.utf8
    )
    let attempts = CallCounter()

    let mock = MockHTTPClient([
      { _ in
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case .cannotFetchToken = error1 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error1))")
      return
    }
    #expect(attempts.getCount() == 1)

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case .cannotFetchToken = error2 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error2))")
      return
    }
    #expect(attempts.getCount() == 1)
  }

  @Test func validationErrorsOnInit() throws {
    let source = StaticSourceCredentials(authHeaders: [])

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: ""
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "../../other/path"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "target@project.iam.gserviceaccount.com?alt=media"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal:
          "projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:signBlob"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "projects//serviceAccounts/target@project.iam.gserviceaccount.com"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "."
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "projects/./serviceAccounts/target@project.iam.gserviceaccount.com"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "projects/-/serviceAccounts/."
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "target@project.iam.gserviceaccount.com",
        delegates: [""]
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "target@project.iam.gserviceaccount.com",
        universeDomain: "attacker.com/path#"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "target@project.iam.gserviceaccount.com",
        lifetime: .seconds(0)
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "target@project.iam.gserviceaccount.com",
        lifetime: .seconds(43_201)
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        targetPrincipal: "target@project.iam.gserviceaccount.com",
        lifetime: .seconds(43_200) + .milliseconds(500)
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString: "not-a-valid-url"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString:
          "http://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString:
          "https://user:pass@iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString:
          "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken?alt=media"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString:
          "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken#frag"
      )
    }

    #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString: "https://iamcredentials.googleapis.com/"
      )
    }
  }

  @Test func programmaticConfigurationConstructsImpersonatedCredentials() async throws {
    let sourceCreds = try Credentials(configuration: .apiKey("source-key"))
    let config = ImpersonatedServiceAccountConfig(
      sourceCredentials: sourceCreds,
      targetPrincipal: "target@project.iam.gserviceaccount.com"
    ).with {
      $0.delegates = ["delegate@project.iam.gserviceaccount.com"]
      $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
      $0.lifetime = .seconds(1800)
      $0.quotaProjectID = "billing-proj"
      $0.universeDomain = "custom.universe.com"
    }

    let credentials = try Credentials(configuration: .impersonatedServiceAccount(config))
    guard let impersonated = credentials.credentialsProvider as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials provider")
      return
    }

    #expect(impersonated.quotaProjectID == "billing-proj")
    #expect(try await impersonated.universeDomain().rawValue == "custom.universe.com")
    #expect(
      try impersonated.provider.endpoint.resolve(
        universeDomain: _UniverseDomain("custom.universe.com")
      ).absoluteString
        == "https://iamcredentials.custom.universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    )
    #expect(
      impersonated.provider.delegates == [
        "projects/-/serviceAccounts/delegate@project.iam.gserviceaccount.com"
      ]
    )
    #expect(
      impersonated.provider.scopes == ["https://www.googleapis.com/auth/devstorage.read_only"])
    #expect(impersonated.provider.lifetime == (try WKTDuration(seconds: 1800)))
  }

  @Test func universeDomainDelegatesToSourceWhenNoOverride() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")],
      customUniverseDomain: "source.universe.com"
    )
    let expectedURL =
      "https://iamcredentials.source.universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-source-universe-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == expectedURL)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let withoutOverride = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await withoutOverride.universeDomain().rawValue == "source.universe.com")
    let headers = try await withoutOverride.headers()
    #expect(headers["Authorization"] == "Bearer mock-source-universe-token")

    let withOverride = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      universeDomain: "override.universe.com"
    )
    #expect(try await withOverride.universeDomain().rawValue == "override.universe.com")

    let withEmptyOverride = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      universeDomain: "",
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await withEmptyOverride.universeDomain().rawValue == "source.universe.com")

    let urlWithEmptyOverride = try ImpersonatedCredentials(
      sourceCredentials: StaticSourceCredentials(authHeaders: []),
      impersonationURLString:
        "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
      universeDomain: ""
    )
    #expect(try await urlWithEmptyOverride.universeDomain() == .default)
  }

  @Test(arguments: [nil, ""] as [String?])
  func impersonationURLDelegatesUniverseDomainToSourceWhenNoOverride(
    universeDomain: String?
  ) async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer source-token")],
      customUniverseDomain: "source.universe.com"
    )
    let expectedURL =
      "https://iamcredentials.source.universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-source-universe-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == expectedURL)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let creds = try ImpersonatedCredentials(
      sourceCredentials: source,
      impersonationURLString: expectedURL,
      universeDomain: universeDomain,
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await creds.universeDomain().rawValue == "source.universe.com")
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-source-universe-token")
  }

  @Test(
    arguments: [
      ("googleapis.com", "custom.universe.com"),
      ("custom.universe.com", "googleapis.com"),
    ]
  )
  func impersonationURLSourceUniverseDomainMismatchFailsBeforeFetchingSourceToken(
    sourceUniverseDomain: String,
    configuredUniverseDomain: String
  ) async throws {
    struct SpySourceCredentials: CredentialsProvider {
      let universe: _UniverseDomain
      func universeDomain() async throws -> _UniverseDomain {
        universe
      }
      func headers() async throws -> AuthHeaders {
        Issue.record("sourceCredentials.headers() must not be called on universe domain mismatch")
        return [("Authorization", "Bearer secret-source-token")]
      }
    }

    let mock = MockHTTPClient([])
    let creds = try ImpersonatedCredentials(
      sourceCredentials: SpySourceCredentials(universe: _UniverseDomain(sourceUniverseDomain)),
      impersonationURLString:
        "https://iamcredentials.\(configuredUniverseDomain)/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
      universeDomain: configuredUniverseDomain,
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard let error, case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error))")
      return
    }
    #expect(underlyingError is CredentialsError)
    #expect(!AuthHTTPError.isRetryable(error))
  }

  @Test func sourceUniverseDomainMismatchFailsBeforeFetchingSourceToken() async throws {
    struct SpySourceCredentials: CredentialsProvider {
      func universeDomain() async throws -> _UniverseDomain {
        .default
      }
      func headers() async throws -> AuthHeaders {
        Issue.record("sourceCredentials.headers() must not be called on universe domain mismatch")
        return [("Authorization", "Bearer secret-source-token")]
      }
    }

    let mock = MockHTTPClient([])
    let creds = try ImpersonatedCredentials(
      sourceCredentials: SpySourceCredentials(),
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      universeDomain: "custom.universe.com",
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard let error, case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error))")
      return
    }
    #expect(underlyingError is CredentialsError)
    #expect(!AuthHTTPError.isRetryable(error))
  }

  @Test func userCredentialsAsSourceInCustomUniverseThrowsNotSupported() throws {
    let userJSON = Data(
      """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token"
      }
      """.utf8
    )
    let userCreds = try UserCredentials(keyJSON: userJSON)
    let error = #expect(throws: CredentialsError.self) {
      _ = try ImpersonatedCredentials(
        sourceCredentials: userCreds,
        targetPrincipal: "target@project.iam.gserviceaccount.com",
        universeDomain: "custom.universe.com"
      )
    }
    guard let error, case .notSupported = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
  }

  @Test func anonymousSourceCredentialsAllowedInCustomUniverse() async throws {
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-anon-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)
    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        #expect(
          request.url
            == "https://iamcredentials.custom.universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])
    let creds = try ImpersonatedCredentials(
      sourceCredentials: AnonymousCredentials(),
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      universeDomain: "custom.universe.com",
      httpClient: AuthHTTPClient(mock: mock)
    )
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-anon-impersonated-token")
  }

  @Test func apiKeySourceCredentialsAllowedInCustomUniverse() async throws {
    let responsePayload = IAMGenerateAccessTokenResponse(
      accessToken: "mock-apikey-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(responsePayload)
    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        #expect(
          request.url
            == "https://iamcredentials.custom.universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
        )
        #expect(request.headers["x-goog-api-key"] == ["source-api-key"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])
    let creds = try ImpersonatedCredentials(
      sourceCredentials: APIKeyCredentials(apiKey: "source-api-key"),
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      universeDomain: "custom.universe.com",
      httpClient: AuthHTTPClient(mock: mock)
    )
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-apikey-impersonated-token")
  }

  @Test func customAccessTokenProviderSourceRetriesAndRecoversWithoutPoisoningCache()
    async throws
  {
    struct CustomSourceError: Error {}
    actor RecoverableSourceAccessTokenProvider: AccessTokenProvider {
      var callCount = 0
      var shouldFail = true

      func setShouldFail(_ value: Bool) {
        shouldFail = value
      }

      func accessToken() async throws -> AccessToken {
        callCount += 1
        if shouldFail {
          throw CustomSourceError()
        }
        return AccessToken(
          token: "recovered-source-token",
          expirationDate: Date().addingTimeInterval(3600)
        )
      }
    }

    let customProvider = RecoverableSourceAccessTokenProvider()
    let sourceCreds = try Credentials(
      configuration: .accessToken(AccessTokenConfig(provider: customProvider))
    )
    let iamResponseData = Data(
      #"{"accessToken":"impersonated-after-custom-source-recovery","expireTime":"2099-01-01T00:00:00Z"}"#
        .utf8
    )
    let iamMock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamResponseData))
        )
      }
    ])
    let creds = try ImpersonatedCredentials(
      sourceCredentials: sourceCreds.credentialsProvider,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: iamMock),
      retryConfiguration: RetryConfiguration(
        maxAttempts: 2,
        initialDelay: .milliseconds(1),
        multiplier: 1.0,
        maxDelay: .milliseconds(1)
      )
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == true)
    #expect(await customProvider.callCount >= 1)

    // Opaque custom source errors do not poison TokenCache; once the provider recovers, impersonation succeeds.
    await customProvider.setShouldFail(false)
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer impersonated-after-custom-source-recovery")
    #expect(await customProvider.callCount >= 2)
  }

  @Test func expiredStaticTokenSourceCachesPermanentFailureInTokenCache() async throws {
    let expiredStaticSource = StaticAccessTokenProvider(
      token: AccessToken(token: "mock-token.expired", expirationDate: .distantPast),
      timeSource: SystemTimeSource()
    )
    let sourceCreds = AccessTokenCredentials(
      config: AccessTokenConfig(provider: expiredStaticSource)
    )
    let creds = try ImpersonatedCredentials(
      sourceCredentials: sourceCreds,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(AuthHTTPError.shouldCachePermanentError(try #require(error1)) == true)

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
  }

  @Test func explicitImpersonationURLValidatesStructurallyAndSendsVerbatim() async throws {
    let source = StaticSourceCredentials(
      authHeaders: [("Authorization", "Bearer src-tok")],
      customUniverseDomain: "apis-tpclp.goog"
    )

    // Structurally invalid, non-HTTPS, root-path, query, userinfo, and fragment URLs are rejected.
    for rejectedURL in [
      "",
      "http://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://iamcredentials.apis-tpclp.goog",
      "https://iamcredentials.apis-tpclp.goog/",
      "https://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken?foo=bar",
      "https://user:pass@iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken#frag",
      "https://[]/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
    ] {
      #expect(throws: CredentialsError.self) {
        _ = try ImpersonatedCredentials(
          sourceCredentials: source,
          impersonationURLString: rejectedURL,
          universeDomain: "apis-tpclp.goog",
          httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
        )
      }
    }

    // Explicit `service_account_impersonation_url` values (regional, locational, shared gateway,
    // or custom HTTPS endpoints) are sent verbatim as fixed URLs without universe substitution or
    // `Host` header rewriting.
    let iamPayload = Data(
      #"{"accessToken":"fixed-iam-tok","expireTime":"2099-01-01T00:00:00Z"}"#.utf8
    )
    for validURL in [
      "https://iamcredentials.us-central1.rep.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://us-central1-iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://private.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://iam-proxy.corp.example.com/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
    ] {
      let iamMock = MockHTTPClient([
        { request in
          #expect(request.url == validURL)
          #expect(request.headers["Host"].isEmpty)
          return HTTPClientResponse(
            version: .http2,
            status: .ok,
            headers: .init([("Content-Type", "application/json")]),
            body: .bytes(.init(data: iamPayload))
          )
        }
      ])
      let impersonated = try ImpersonatedCredentials(
        sourceCredentials: source,
        impersonationURLString: validURL,
        universeDomain: "apis-tpclp.goog",
        httpClient: AuthHTTPClient(mock: iamMock)
      )
      #expect(try await impersonated.universeDomain() == _UniverseDomain("apis-tpclp.goog"))
      let headers = try await impersonated.headers()
      #expect(headers["Authorization"] == "Bearer fixed-iam-tok")
    }
  }
}
