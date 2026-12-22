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

private struct MockSubjectTokenProvider: SubjectTokenProvider {
  let token: String

  func subjectToken() async throws -> String {
    return token
  }
}

private actor MockFailingSubjectTokenProvider: SubjectTokenProvider {
  let error: any Error
  var callCount = 0

  init(error: any Error = URLError(.networkConnectionLost)) {
    self.error = error
  }

  func subjectToken() async throws -> String {
    callCount = callCount + 1
    throw error
  }
}

private actor CountingSubjectTokenProvider: SubjectTokenProvider {
  private let handler: @Sendable (Int) async throws -> String
  private(set) var callCount = 0

  init(token: String) {
    self.handler = { _ in token }
  }

  init(_ handler: @escaping @Sendable (Int) async throws -> String) {
    self.handler = handler
  }

  func subjectToken() async throws -> String {
    callCount += 1
    return try await handler(callCount)
  }
}

@Suite struct ExternalAccountTests {
  @Test("Configures programmatic credentials with custom providers successfully")
  func createProgrammaticCredentials() throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.custom-universe.com/v1/token")!

    let clientAuth = ClientAuthentication(clientID: "client-id", clientSecret: "client-secret")
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadPools/pool/providers/prov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      clientAuthentication: clientAuth,
      workforcePoolUserProject: nil,
      scopes: ["scope1", "scope2"],
      universeDomain: "custom-universe.com"
    )

    #expect(
      creds.audience
        == "//iam.googleapis.com/projects/123/locations/global/workloadPools/pool/providers/prov")
    #expect(creds.subjectTokenType == "urn:ietf:params:oauth:token-type:id_token")
    #expect(creds.endpoint == (try .fixed(targetURL.absoluteString, settingName: "tokenURL")))
    #expect(try creds.endpoint.resolve(universeDomain: creds.universeDomain) == targetURL)
    #expect(creds.clientAuthentication == clientAuth)
    #expect(creds.workforcePoolUserProject == nil)
    #expect(creds.scopes == ["scope1", "scope2"])
    #expect(creds.universeDomain.rawValue == "custom-universe.com")
  }

  @Test("Configures custom billing quota project programmatically")
  func createProgrammaticCredentialsWithQuotaProjectID() throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      workforcePoolUserProject: "quota-project"
    )

    #expect(creds.workforcePoolUserProject == "quota-project")
  }

  @Test("Configures programmatic credentials universe domains correctly")
  func programmaticCredentialsWithUniverseDomain() throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.my-universe.com/v1/token")!

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      universeDomain: "my-universe.com"
    )

    #expect(creds.universeDomain.rawValue == "my-universe.com")
  }

  @Test("Validates missing programmatic fields throw error during initialization")
  func createProgrammaticCredentialsFailsOnMissingRequiredField() throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    // Empty audience should throw parseError
    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "",
        subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
        tokenURL: targetURL
      )
    }

    // Empty subjectTokenType should throw parseError
    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: "",
        tokenURL: targetURL
      )
    }
  }

  @Test("Enforces audience validation throwing error if workforce project is set on workload pools")
  func programmaticCredentialsWorkforcePoolUserProjectFailsWithoutWorkforcePoolAudience() throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    // Non-workforce pool audience: starting with projects/ instead of locations/global/workforcePools/
    let workloadAudience =
      "//iam.googleapis.com/projects/123/locations/global/workloadPools/wpool/providers/wprov"

    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: workloadAudience,
        subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
        tokenURL: targetURL,
        workforcePoolUserProject: "billing-project"
      )
    }
  }

  @Test(
    "Accepts valid workforce pool audience formats",
    arguments: [
      "locations/global/workforcePools/pool/providers/provider",
      "//iam.googleapis.com/locations/global/workforcePools/pool/providers/provider",
      "//iam.apis-tpclp.goog/locations/global/workforcePools/pool/providers/provider",
      "//iam.my-universe.example.com/locations/global/workforcePools/pool/providers/provider",
      "//IAM.custom-universe.com/locations/global/workforcePools/pool/providers/provider",
    ]
  )
  func acceptsValidWorkforcePoolAudiences(audience: String) throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: audience,
      subjectTokenType: .idToken,
      tokenURL: URL(string: "https://sts.apis-tpclp.goog/v1/token")!,
      workforcePoolUserProject: "billing-project",
      universeDomain: "apis-tpclp.goog"
    )
    #expect(creds.workforcePoolUserProject == "billing-project")
  }

  @Test(
    "Rejects invalid workforce pool audience formats",
    arguments: [
      "//iam.googleapis.com/locations/global/workforcePools/pool",
      "//iam.googleapis.com/locations/global/workforcePools/pool/providers/provider/extra",
      "//iam./locations/global/workforcePools/pool/providers/provider",
      "//iam.custom.com:8443/locations/global/workforcePools/pool/providers/provider",
      "//@iam.googleapis.com/locations/global/workforcePools/pool/providers/provider",
      "//sts.googleapis.com/locations/global/workforcePools/pool/providers/provider",
      "///locations/global/workforcePools/pool/providers/provider",
      "//iam.apis-tpclp.goog",
      "//iam.apis-tpclp.goog/projects/123/locations/global/workloadIdentityPools/pool/providers/provider",
      "/locations/global/workforcePools/pool/providers/provider",
      "locations:global/workforcePools/pool/providers/provider",
      "locations/global/workforcePools/pool/providers/prov?foo=bar",
      "locations/global/workforcePools/pool/providers/prov#frag",
      "//iam.googleapis.com/locations/global/workforcePools/p%2Fproviders/prov",
    ]
  )
  func rejectsInvalidWorkforcePoolAudiences(audience: String) {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    #expect {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: audience,
        subjectTokenType: .idToken,
        tokenURL: targetURL,
        workforcePoolUserProject: "billing-project"
      )
    } throws: { error in
      guard case let CredentialsError.parseError(message) = error else {
        return false
      }
      return message.contains("workforcePoolUserProject")
    }
  }

  @Test("Separates quotaProjectID header from workforcePoolUserProject STS options")
  func programmaticCredentialsReturnsCorrectHeaders() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.fake-sts-access-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        #expect(request.url == targetURL.absoluteString)
        #expect(request.method == .POST)
        #expect(request.headers["Content-Type"] == ["application/x-www-form-urlencoded"])

        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let bodyString = try #require(
          try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes))
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })
        #expect(params["options"] == "{\"userProject\":\"workforce-project\"}")

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData)),
        )
      }
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      quotaProjectID: "quota-project",
      workforcePoolUserProject: "workforce-project",
      httpClient: httpClient
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer ya29.fake-sts-access-token")
    #expect(headers["x-goog-user-project"] == "quota-project")
  }

  @Test("Does not emit x-goog-user-project from workforcePoolUserProject alone")
  func workforcePoolUserProjectDoesNotSetQuotaHeader() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.fake-sts-access-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: .idToken,
      tokenURL: targetURL,
      quotaProjectID: "",
      workforcePoolUserProject: "workforce-project",
      httpClient: AuthHTTPClient(mock: mock)
    )

    #expect(creds.quotaProjectID == nil)
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer ya29.fake-sts-access-token")
    #expect(headers["x-goog-user-project"] == nil)
  }

  @Test("Programmatic credentials retry correctly on transient errors")
  func programmaticCredentialsRetriesOnTransientFailures() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.success-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let busy = { @Sendable (request: HTTPClientRequest) in
      return HTTPClientResponse(version: .http2, status: .tooManyRequests)
    }
    let success = { @Sendable (request: HTTPClientRequest) in
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json")]),
        body: .bytes(.init(data: responseData)),
      )
    }
    let mock = MockHTTPClient([busy, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2,
      initialDelay: .milliseconds(1),
      multiplier: 1.0,
      maxDelay: .milliseconds(1)
    )

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      retryConfiguration: retryConfig,
      httpClient: httpClient
    )

    // The call should succeed because the internal retry engine resolves it
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer ya29.success-token")
  }

  @Test("Programmatic credentials do not retry on non-transient failures")
  func programmaticCredentialsDoesNotRetryOnNonTransientFailures() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let attempts = CallCounter()

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        attempts.increment()
        // Permanent 403 error
        return HTTPClientResponse(version: .http2, status: .forbidden)
      }
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: httpClient
    )

    // First call throws the 403 error (permanent)
    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case let .cannotFetchToken(_, underlyingError1) = error1 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error1))")
      return
    }
    #expect(underlyingError1 is AuthHTTPError)
    #expect(attempts.getCount() == 1)

    // Second call should fail immediately WITHOUT calling the backend again (permanent error cached)
    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case let .cannotFetchToken(_, underlyingError2) = error2 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error2))")
      return
    }
    #expect(underlyingError2 is AuthHTTPError)
    #expect(attempts.getCount() == 1)
  }

  @Test("Programmatic credentials do not retry on malformed response")
  func programmaticCredentialsDoesNotRetryOnMalformedResponse() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let attempts = CallCounter()
    let malformedData = Data("invalid-json".utf8)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: malformedData))
        )
      }
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3,
      initialDelay: .milliseconds(1),
      multiplier: 1.0,
      maxDelay: .milliseconds(1)
    )

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      retryConfiguration: retryConfig,
      httpClient: httpClient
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
    guard case let .cannotFetchToken(_, underlyingError2) = error2 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error2))")
      return
    }
    #expect(underlyingError2 is AuthHTTPError)
    #expect(attempts.getCount() == 1)
  }

  @Test("Programmatic credentials retry on transient network provider errors")
  func programmaticCredentialsRetriesOnProviderErrors() async throws {
    let provider = MockFailingSubjectTokenProvider(error: URLError(.networkConnectionLost))
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let mock = MockHTTPClient([])
    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: httpClient
    )

    // First attempt wraps URLError inside CredentialsError.cannotFetchToken
    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    let unwrapped1 = try #require(error1)
    #expect(unwrapped1._isRetryable == true)
    guard case let .cannotFetchToken(_, underlyingError1) = unwrapped1 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error1))")
      return
    }
    #expect((underlyingError1 as? URLError)?.code == .networkConnectionLost)

    // Depending on how the TokenCache background task is scheduled, this count may be 1 or 2.
    let count1 = await provider.callCount
    #expect(count1 >= 1)

    // Since it's retryable, second attempt should call provider again
    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    let unwrapped2 = try #require(error2)
    #expect(unwrapped2._isRetryable == true)

    let count2 = await provider.callCount
    #expect(count2 > count1)
  }

  @Test(
    "Programmatic credentials treat custom provider errors as retryable without poisoning TokenCache"
  )
  func programmaticCredentialsCustomProviderErrorRetriesAndRecovers() async throws {
    actor RecoverableSubjectTokenProvider: SubjectTokenProvider {
      var callCount = 0
      var shouldFail = true

      func setShouldFail(_ value: Bool) {
        shouldFail = value
      }

      func subjectToken() async throws -> String {
        callCount += 1
        if shouldFail {
          throw HTTPClientError.remoteConnectionClosed
        }
        return "recovered-subject-token"
      }
    }

    let provider = RecoverableSubjectTokenProvider()
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let expectedResponse = TokenResponse(
      accessToken: "mock-token.sts-recovered",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    let unwrapped1 = try #require(error1)
    #expect(unwrapped1._isRetryable == true)
    #expect(AuthHTTPError.shouldCachePermanentError(unwrapped1) == false)
    guard case let .cannotFetchToken(_, underlyingError1) = unwrapped1 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error1))")
      return
    }
    #expect(underlyingError1 is HTTPClientError)
    #expect(await provider.callCount >= 1)

    // Once the custom supplier recovers (e.g. after a Linux HTTPClientError blip), TokenCache
    // has not permanently latched the error and the next call succeeds.
    await provider.setShouldFail(false)
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-token.sts-recovered")
    #expect(await provider.callCount >= 2)
  }

  @Test(
    "Programmatic credentials classify SubjectTokenProvider URLErrors",
    arguments: [
      (code: URLError.Code.timedOut, expectedDisposition: TokenErrorDisposition.retryable),
      (code: .networkConnectionLost, expectedDisposition: .retryable),
      (code: .cannotConnectToHost, expectedDisposition: .retryable),
      (code: .notConnectedToInternet, expectedDisposition: .retryable),
      (code: .dnsLookupFailed, expectedDisposition: .retryable),
      (code: .cannotFindHost, expectedDisposition: .retryable),
      (code: .secureConnectionFailed, expectedDisposition: .retryable),
      (code: .badServerResponse, expectedDisposition: .retryable),
      (code: .userAuthenticationRequired, expectedDisposition: .retryable),
      (code: .serverCertificateUntrusted, expectedDisposition: .retryable),
      (code: .cancelled, expectedDisposition: .uncached),
      (code: .badURL, expectedDisposition: .permanent),
      (code: .unsupportedURL, expectedDisposition: .permanent),
      (code: .fileDoesNotExist, expectedDisposition: .permanent),
      (code: .noPermissionsToReadFile, expectedDisposition: .permanent),
    ]
  )
  func programmaticCredentialsClassifiesSubjectTokenURLErrors(
    code: URLError.Code,
    expectedDisposition: TokenErrorDisposition
  ) async throws {
    let provider = MockFailingSubjectTokenProvider(error: URLError(code))
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    let unwrapped = try #require(error)
    #expect(unwrapped.errorDisposition == expectedDisposition)
    #expect(unwrapped._isRetryable == (expectedDisposition == .retryable))
    #expect(
      AuthHTTPError.shouldCachePermanentError(unwrapped) == (expectedDisposition == .permanent))
  }

  @Test("Programmatic credentials cache permanent STS HTTP 4xx errors in TokenCache")
  func programmaticCredentialsCachesPermanentSTSError() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let stsAttempts = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        stsAttempts.increment()
        return HTTPClientResponse(version: .http2, status: .badRequest)
      }
    ])
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(stsAttempts.getCount() == 1)

    // Permanent STS 400 response is cached in TokenCache without re-contacting STS.
    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(stsAttempts.getCount() == 1)
  }

  @Test("Programmatic credentials cache permanent CredentialsError thrown by SubjectTokenProvider")
  func programmaticCredentialsCachesPermanentCredentialsErrorFromProvider() async throws {
    let provider = MockFailingSubjectTokenProvider(
      error: CredentialsError.parseError("Invalid nested credential configuration")
    )
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(await provider.callCount == 1)

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(await provider.callCount == 1)
  }

  @Test("Successfully exchanges STS token and performs service account impersonation")
  func externalAccountWithImpersonationSuccess() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-intermediate-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-impersonated-access-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        #expect(request.method == .POST)
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let bodyString = try #require(
          try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes))
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })
        #expect(params["subject_token"] == "mock-subject-token")
        #expect(params["scope"] == ExternalAccountCredentials.iamScope)
        #expect(params["options"] == "{\"userProject\":\"workforce-project\"}")

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(
          request.url
            == "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@proj.iam.gserviceaccount.com:generateAccessToken"
        )
        #expect(request.method == .POST)
        #expect(request.headers["Authorization"] == ["Bearer mock-sts-intermediate-token"])
        #expect(request.headers["x-goog-user-project"].isEmpty)

        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let decoded = try JSONDecoder().decode(
          IAMGenerateAccessTokenRequest.self, from: Data(buffer: buffer))
        #expect(decoded.scope == ["https://www.googleapis.com/auth/devstorage.read_only"])
        #expect(decoded.delegates == nil)
        #expect(decoded.lifetime == (try WKTDuration(seconds: 3600)))

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: .idToken
    ).with {
      $0.quotaProjectID = "billing-project"
      $0.workforcePoolUserProject = "workforce-project"
      $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
      $0.serviceAccountImpersonation = .init(
        target: .principal("target@proj.iam.gserviceaccount.com")
      )
    }

    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-impersonated-access-token")
    #expect(headers["x-goog-user-project"] == "billing-project")
    #expect(try await creds.universeDomain() == "googleapis.com")
  }

  @Test("Successfully returns the direct STS access token when no impersonation is active")
  func externalAccountWithoutImpersonationSuccess() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.sts-direct-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        #expect(request.url == targetURL.absoluteString)
        #expect(request.method == .POST)

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData)),
        )
      }
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      httpClient: httpClient
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer ya29.sts-direct-token")
  }

  @Test("Exposes valid AccessTokenProvider for direct external accounts")
  func directExternalAccountAccessTokenProvider() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let directMock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])
    let directConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken
    )
    let directCreds = try Credentials(
      externalAccount: directConfig,
      httpClient: AuthHTTPClient(mock: directMock)
    )
    let directTokenProvider = try #require(directCreds.accessTokenProvider)
    let directToken = try await directTokenProvider.accessToken()
    #expect(directToken.token == "mock-sts-token")
    #expect(directToken.tokenType == "Bearer")
  }

  @Test("Exposes valid AccessTokenProvider for impersonated external accounts")
  func impersonatedExternalAccountAccessTokenProvider() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let impersonatedMock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])
    let impersonatedConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken
    ).with {
      $0.serviceAccountImpersonation = .init(
        target: .principal("target@proj.iam.gserviceaccount.com")
      )
    }
    let impersonatedCreds = try Credentials(
      externalAccount: impersonatedConfig,
      httpClient: AuthHTTPClient(mock: impersonatedMock)
    )
    let impersonatedTokenProvider = try #require(impersonatedCreds.accessTokenProvider)
    let impersonatedToken = try await impersonatedTokenProvider.accessToken()
    #expect(impersonatedToken.token == "mock-impersonated-token")
    #expect(impersonatedToken.tokenType == "Bearer")
  }

  @Test("Propagates transient STS 500 exhaustion during impersonation and recovers on next call")
  func impersonationFlowSTSCallFails() async throws {
    let provider = CountingSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-recovered-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-recovered-iam-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let stsCalls = CallCounter()
    let iamCalls = CallCounter()
    let failSTS: @Sendable (HTTPClientRequest) async throws -> HTTPClientResponse = { request in
      #expect(request.url == "https://sts.googleapis.com/v1/token")
      stsCalls.increment()
      return HTTPClientResponse(version: .http2, status: .internalServerError)
    }
    let mock = MockHTTPClient([
      failSTS,
      failSTS,
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        stsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.url.contains("iamcredentials.googleapis.com"))
        iamCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])
    let retryConfig = RetryConfiguration(
      maxAttempts: 2,
      initialDelay: .milliseconds(1),
      multiplier: 1.0,
      maxDelay: .milliseconds(1)
    )

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("target@proj.iam.gserviceaccount.com")),
      retryConfiguration: retryConfig,
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error?._isRetryable == true)
    #expect(stsCalls.getCount() == 2)
    #expect(iamCalls.getCount() == 0)

    // Subsequent call must recover rather than latching the transient STS 500 error.
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-recovered-iam-token")
    #expect(await provider.callCount == 2)
    #expect(stsCalls.getCount() == 3)
    #expect(iamCalls.getCount() == 1)
  }

  @Test("Latches permanent STS 4xx errors during impersonation without calling IAM")
  func impersonationFlowSTSPermanentErrorLatches() async throws {
    let provider = CountingSubjectTokenProvider(token: "mock-subject-token")
    let stsCalls = CallCounter()
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        stsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .badRequest,
          body: .bytes(.init(string: #"{"error":"invalid_grant","error_description":"bad token"}"#))
        )
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("target@proj.iam.gserviceaccount.com")),
      retryConfiguration: RetryConfiguration(
        maxAttempts: 3,
        initialDelay: .milliseconds(1),
        multiplier: 1.0,
        maxDelay: .milliseconds(1)
      ),
      httpClient: AuthHTTPClient(mock: mock)
    )

    for _ in 0..<2 {
      let error = await #expect(throws: CredentialsError.self) {
        _ = try await creds.headers()
      }
      #expect(error?._isRetryable == false)
    }
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
  }

  @Test("Immediately aborts and throws permanent errors on 403 Forbidden IAM exceptions")
  func impersonationFlowIAMCallFails() async throws {
    let provider = CountingSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-intermediate-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let stsCalls = CallCounter()
    let iamCalls = CallCounter()
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        stsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.url.contains("iamcredentials.googleapis.com"))
        iamCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .forbidden,
          body: .bytes(
            .init(string: #"{"error":{"status":"PERMISSION_DENIED","message":"denied"}}"#)
          )
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("target@proj.iam.gserviceaccount.com")),
      retryConfiguration: RetryConfiguration(
        maxAttempts: 3,
        initialDelay: .milliseconds(1),
        multiplier: 1.0,
        maxDelay: .milliseconds(1)
      ),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
    #expect(iamCalls.getCount() == 1)

    // Permanent 403 should be latched without issuing another network request.
    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
    #expect(iamCalls.getCount() == 1)
  }

  @Test("Impersonation forwards normalized delegates, custom lifetime, and omits quota header")
  func impersonationForwardsDelegatesAndCustomLifetime() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-delegated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T00:30:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let decoded = try JSONDecoder().decode(
          IAMGenerateAccessTokenRequest.self, from: Data(buffer: buffer))
        #expect(decoded.scope == [ExternalAccountConfig.defaultScope])
        #expect(
          decoded.delegates == [
            "projects/-/serviceAccounts/delegate1@proj.iam.gserviceaccount.com",
            "projects/other/serviceAccounts/delegate2@proj.iam.gserviceaccount.com",
          ]
        )
        #expect(decoded.lifetime == (try WKTDuration(seconds: 1800)))

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: .idToken,
      workforcePoolUserProject: "workforce-project",
      serviceAccountImpersonation: .init(
        target: .principal("target@proj.iam.gserviceaccount.com")
      ).with {
        $0.delegates = [
          "delegate1@proj.iam.gserviceaccount.com",
          "projects/other/serviceAccounts/delegate2@proj.iam.gserviceaccount.com",
        ]
        $0.lifetime = .seconds(1800)
      },
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-delegated-token")
    #expect(headers["x-goog-user-project"] == nil)
  }

  @Test("Impersonation with targetPrincipal substitutes custom universeDomain on both STS and IAM")
  func impersonationWithPrincipalSubstitutesCustomUniverseDomain() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let customUniverse = "apis-tpclp.goog"
    let stsResponse = TokenResponse(
      accessToken: "mock-custom-universe-sts",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-custom-universe-impersonated",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.\(customUniverse)/v1/token")
        #expect(request.headers["Host"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(
          request.url
            == "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
        )
        #expect(request.headers["Authorization"] == ["Bearer mock-custom-universe-sts"])
        #expect(request.headers["Host"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let audience =
      "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: audience,
      subjectTokenType: .idToken
    ).with {
      $0.universeDomain = customUniverse
      $0.serviceAccountImpersonation = .init(
        target: .principal("sa@proj.iam.gserviceaccount.com")
      )
    }

    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    #expect(try await creds.universeDomain() == customUniverse)
    try await creds.validateUniverseDomain(customUniverse)
    await #expect(throws: CredentialsError.self) {
      try await creds.validateUniverseDomain("googleapis.com")
    }
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-custom-universe-impersonated")
  }

  @Test("Impersonation with explicit URL sends fixed IAM endpoint verbatim in custom universe")
  func impersonationWithExplicitURLSentVerbatimInCustomUniverse() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let customUniverse = "apis-tpclp.goog"
    let fixedIAMURL = try #require(
      URL(
        string:
          "https://iamcredentials.us-central1.rep.\(customUniverse)/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
      )
    )
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-regional-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.\(customUniverse)/v1/token")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.url == fixedIAMURL.absoluteString)
        #expect(request.headers["Host"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let audience =
      "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: audience,
      subjectTokenType: .idToken
    ).with {
      $0.universeDomain = customUniverse
      $0.serviceAccountImpersonation = .init(target: .url(fixedIAMURL))
    }

    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    #expect(try await creds.universeDomain() == customUniverse)
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-regional-impersonated-token")
  }

  @Test("Retries transient IAM 503 failure without repeating the STS exchange")
  func impersonationRetriesTransientIAMWithoutRepeatingSTS() async throws {
    let provider = CountingSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-cached-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-recovered-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let stsCalls = CallCounter()
    let iamCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        stsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { _ in
        iamCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        iamCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("sa@proj.iam.gserviceaccount.com")),
      retryConfiguration: RetryConfiguration(
        maxAttempts: 2,
        initialDelay: .milliseconds(1),
        multiplier: 1.0,
        maxDelay: .milliseconds(1)
      ),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-recovered-impersonated-token")
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
    #expect(iamCalls.getCount() == 2)
  }

  @Test("Two-tier TokenCache reuses cached STS token across separate impersonation fetches")
  func impersonationReusesCachedSTSTokenAcrossSeparateFetches() async throws {
    let provider = CountingSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-cached-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-impersonated-after-exhaustion",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let stsCalls = CallCounter()
    let iamCalls = CallCounter()
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        stsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.headers["Authorization"] == ["Bearer mock-cached-sts-token"])
        iamCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { request in
        #expect(request.headers["Authorization"] == ["Bearer mock-cached-sts-token"])
        iamCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("sa@proj.iam.gserviceaccount.com")),
      retryConfiguration: RetryConfiguration(
        maxAttempts: 1,
        initialDelay: .milliseconds(1),
        multiplier: 1.0,
        maxDelay: .milliseconds(1)
      ),
      httpClient: AuthHTTPClient(mock: mock)
    )

    // First headers() call fetches STS (cached in Tier 1) and exhausts IAM retries (maxAttempts: 1).
    let firstError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(firstError?._isRetryable == true)
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
    #expect(iamCalls.getCount() == 1)

    // Second headers() call triggers a brand-new ImpersonatedTokenProvider.fetchToken(), which
    // must reuse the cached Tier 1 STS token without calling SubjectTokenProvider or STS again.
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-impersonated-after-exhaustion")
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
    #expect(iamCalls.getCount() == 2)

    // Third headers() call hits Tier 2's cached impersonated token without any network calls.
    let cachedHeaders = try await creds.headers()
    #expect(cachedHeaders["Authorization"] == "Bearer mock-impersonated-after-exhaustion")
    #expect(await provider.callCount == 1)
    #expect(stsCalls.getCount() == 1)
    #expect(iamCalls.getCount() == 2)
  }

  @Test("Propagates CancellationError unwrapped and uncached in direct mode")
  func directExternalAccountPropagatesCancellationWithoutLatching() async throws {
    let provider = CountingSubjectTokenProvider { attempt in
      if attempt == 1 {
        throw CancellationError()
      }
      return "mock-subject-token"
    }
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-after-cancel",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let mock = MockHTTPClient([
      { _ in throw CancellationError() },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      httpClient: AuthHTTPClient(mock: mock)
    )

    // Cancel from SubjectTokenProvider.
    await #expect(throws: CancellationError.self) {
      _ = try await creds.headers()
    }
    // Cancel from STS HTTP call.
    await #expect(throws: CancellationError.self) {
      _ = try await creds.headers()
    }
    // Next call succeeds cleanly (neither cancellation latched).
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-sts-after-cancel")
    #expect(await provider.callCount == 3)
  }

  @Test("Propagates CancellationError unwrapped and uncached in impersonated mode")
  func impersonatedExternalAccountPropagatesCancellationWithoutLatching() async throws {
    let provider = CountingSubjectTokenProvider { attempt in
      if attempt == 1 {
        throw CancellationError()
      }
      return "mock-subject-token"
    }
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-for-cancel-test",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-iam-after-cancel",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let stsCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        stsCalls.increment()
        throw CancellationError()
      },
      { _ in
        stsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { _ in throw CancellationError() },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("sa@proj.iam.gserviceaccount.com")),
      httpClient: AuthHTTPClient(mock: mock)
    )

    // 1. Cancel from SubjectTokenProvider.
    await #expect(throws: CancellationError.self) {
      _ = try await creds.headers()
    }
    // 2. Cancel from STS exchange.
    await #expect(throws: CancellationError.self) {
      _ = try await creds.headers()
    }
    // 3. STS succeeds (cached in Tier 1), cancel from IAM call.
    await #expect(throws: CancellationError.self) {
      _ = try await creds.headers()
    }
    // 4. Subsequent call reuses cached Tier 1 STS token and succeeds on IAM.
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-iam-after-cancel")
    #expect(await provider.callCount == 3)
    #expect(stsCalls.getCount() == 2)
  }

  @Test("Forwards sub-second impersonation lifetime precision to IAM")
  func impersonationForwardsSubSecondLifetimePrecision() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-fractional-lifetime-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T00:01:30Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let decoded = try JSONDecoder().decode(
          IAMGenerateAccessTokenRequest.self,
          from: Data(buffer: buffer)
        )
        #expect(decoded.lifetime == (try WKTDuration(seconds: 90, nanos: 500_000_000)))
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .principal("sa@proj.iam.gserviceaccount.com"))
        .with {
          $0.lifetime = .seconds(90) + .milliseconds(500)
        },
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-fractional-lifetime-token")
  }

  @Test("Preserves explicit project segment when targetPrincipal is a full resource name")
  func impersonationPreservesFullResourceNameProjectInIAMURL() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let stsResponse = TokenResponse(
      accessToken: "mock-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-full-resource-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(
          request.url
            == "https://iamcredentials.googleapis.com/v1/projects/custom-project/serviceAccounts/sa@custom-project.iam.gserviceaccount.com:generateAccessToken"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(
        target: .principal(
          "projects/custom-project/serviceAccounts/sa@custom-project.iam.gserviceaccount.com"
        )
      ),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-full-resource-token")
  }

  @Test(
    "Rejects invalid impersonation lifetimes at initialization",
    arguments: [
      Duration.seconds(-1),
      Duration.seconds(0),
      Duration.milliseconds(500),
      Duration.seconds(43_200) + .milliseconds(500),
      Duration.seconds(43_201),
    ]
  )
  func rejectsInvalidImpersonationLifetime(lifetime: Duration) {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        serviceAccountImpersonation: .init(
          target: .principal("sa@proj.iam.gserviceaccount.com")
        ).with {
          $0.lifetime = lifetime
        }
      )
    }
  }

  @Test(
    "Rejects invalid impersonation delegates at initialization",
    arguments: ["", ".", "bad?delegate", "projects/only", "projects/-/bad/sa"]
  )
  func rejectsInvalidImpersonationDelegates(delegate: String) {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        serviceAccountImpersonation: .init(
          target: .principal("sa@proj.iam.gserviceaccount.com")
        ).with {
          $0.delegates = [delegate]
        }
      )
    }
  }

  @Test("Rejects malformed universeDomain when fixed tokenURL pairs with principal impersonation")
  func impersonationPrincipalWithFixedTokenURLRejectsMalformedUniverseDomain() throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let fixedSTSURL = try #require(URL(string: "https://sts.proxy.example/v1/token"))
    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        tokenURL: fixedSTSURL,
        serviceAccountImpersonation: .init(target: .principal("sa@proj.iam.gserviceaccount.com")),
        universeDomain: "bad..universe"
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Preserves malformed universeDomain verbatim when both STS and IAM use fixed URLs")
  func impersonationFixedURLWithFixedTokenURLPreservesMalformedUniverseDomain() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let fixedSTSURL = try #require(URL(string: "https://sts.proxy.example/v1/token"))
    let fixedIAMURL = try #require(
      URL(
        string:
          "https://iam.proxy.example/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
      )
    )
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      tokenURL: fixedSTSURL,
      serviceAccountImpersonation: .init(target: .url(fixedIAMURL)),
      universeDomain: "bad..universe"
    )
    #expect(try await creds.universeDomain().rawValue == "bad..universe")
  }

  @Test(
    "Rejects invalid impersonation target principals at initialization",
    arguments: ["", ".", "bad?principal", "bad#principal", "projects/only", "projects/-/bad/sa"]
  )
  func rejectsInvalidImpersonationTargetPrincipal(targetPrincipal: String) {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        serviceAccountImpersonation: .init(target: .principal(targetPrincipal))
      )
    }
  }

  @Test(
    "Rejects invalid explicit impersonation URLs at initialization",
    arguments: [
      "http://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://iamcredentials.googleapis.com/",
      "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken?foo=bar",
      "https://user:pass@iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken",
      "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken#frag",
    ]
  )
  func rejectsInvalidImpersonationURL(rawURL: String) throws {
    let provider = MockSubjectTokenProvider(token: "mock-subject-token")
    let url = try #require(URL(string: rawURL))
    #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        serviceAccountImpersonation: .init(target: .url(url))
      )
    }
  }

  @Test("Programmatic credentials recover successfully on transient retry conditions")
  func programmaticCredentialsRetriesForSuccess() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.success-after-retries",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let attempts = CallCounter()

    let unavailable = { @Sendable (request: HTTPClientRequest) in
      attempts.increment()
      return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
    }
    let success = { @Sendable (request: HTTPClientRequest) in
      attempts.increment()
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json")]),
        body: .bytes(.init(data: responseData)),
      )
    }
    let mock = MockHTTPClient([unavailable, unavailable, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3,
      initialDelay: .milliseconds(1),
      multiplier: 1.0,
      maxDelay: .milliseconds(1)
    )

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      retryConfiguration: retryConfig,
      httpClient: httpClient
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer ya29.success-after-retries")
    #expect(attempts.getCount() == 3)
  }

  @Test("Bypasses userProject options payload when client authentication is active")
  func stsHandlerIgnoresWorkforcePoolUserProjectWithClientAuth() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) async throws in
        #expect(request.url == targetURL.absoluteString)
        #expect(request.method == .POST)

        guard let buffer = try await request.body?.collect(upTo: 1024 * 1024) else {
          Issue.record("Request body is empty")
          return HTTPClientResponse(version: .http2, status: .badRequest)
        }

        let bodyString = (try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes))!
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })

        #expect(params["options"] == nil)
        #expect(
          request.headers["Authorization"] == ["Basic dGVzdC1jbGllbnQtaWQ6dGVzdC1jbGllbnQtc2VjcmV0"]
        )

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData)),
        )
      }
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      clientAuthentication: ClientAuthentication(
        clientID: "test-client-id", clientSecret: "test-client-secret"),
      workforcePoolUserProject: "quota-project",
      httpClient: httpClient
    )

    _ = try await creds.headers()
  }

  @Test("Injects serialized userProject JSON options during token exchange form posts")
  func stsHandlerReceivesWorkforcePoolUserProject() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        #expect(request.url == targetURL.absoluteString)
        #expect(request.method == .POST)

        guard let buffer = try await request.body?.collect(upTo: 1024 * 1024) else {
          Issue.record("Request body is empty")
          return HTTPClientResponse(version: .http2, status: .badRequest)
        }

        let bodyString = (try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes))!
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })

        #expect(params["options"] == "{\"userProject\":\"quota-project\"}")

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData)),
        )
      }
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      workforcePoolUserProject: "quota-project",
      httpClient: httpClient
    )

    _ = try await creds.headers()
  }

  @Test("Validates SubjectTokenType properties, constants, and codable support")
  func subjectTokenTypeBehavior() throws {
    typealias SubjectTokenType = ExternalAccountConfig.SubjectTokenType

    #expect(SubjectTokenType.idToken.rawValue == "urn:ietf:params:oauth:token-type:id_token")
    #expect(SubjectTokenType.jwt.rawValue == "urn:ietf:params:oauth:token-type:jwt")

    #expect(SubjectTokenType.idToken.description == "urn:ietf:params:oauth:token-type:id_token")
    #expect(SubjectTokenType.jwt.description == "urn:ietf:params:oauth:token-type:jwt")

    #expect(!SubjectTokenType.idToken.isEmpty)
    #expect(!SubjectTokenType.jwt.isEmpty)
    #expect(SubjectTokenType(rawValue: "").isEmpty)

    let literalToken: SubjectTokenType = "custom-token-type"
    #expect(literalToken.rawValue == "custom-token-type")
    #expect(!literalToken.isEmpty)

    let rawToken = SubjectTokenType(rawValue: "custom-token-type")
    #expect(literalToken == rawToken)

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: MockSubjectTokenProvider(token: "token")),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: .idToken,
      tokenURL: URL(string: "https://sts.googleapis.com/v1/token")!
    )
    #expect(config.subjectTokenType == .idToken)
    #expect(config.subjectTokenType == "urn:ietf:params:oauth:token-type:id_token")

    let encoder = JSONEncoder()
    let data = try encoder.encode(SubjectTokenType.idToken)
    let decoded = try JSONDecoder().decode(SubjectTokenType.self, from: data)
    #expect(decoded == .idToken)
  }

  @Test("ClientAuthentication properties, equality, and hashing")
  func clientAuthenticationProperties() {
    let authWithSecret = ClientAuthentication(clientID: "my-id", clientSecret: "my-secret")
    #expect(authWithSecret.clientID == "my-id")
    #expect(authWithSecret.clientSecret == "my-secret")

    let authNoSecret = ClientAuthentication(clientID: "my-id")
    #expect(authNoSecret.clientID == "my-id")
    #expect(authNoSecret.clientSecret == nil)

    #expect(authWithSecret == ClientAuthentication(clientID: "my-id", clientSecret: "my-secret"))
    #expect(authWithSecret != authNoSecret)
    #expect(
      authWithSecret != ClientAuthentication(clientID: "other-id", clientSecret: "my-secret")
    )
    #expect(
      Set([authWithSecret, ClientAuthentication(clientID: "my-id", clientSecret: "my-secret")])
        .count == 1
    )
  }

  @Test(
    "ClientAuthentication descriptions redact clientSecret",
    arguments: ["super-secret-client-secret", "", nil] as [String?]
  )
  func clientAuthenticationDescriptionsRedactSecret(clientSecret: String?) {
    let auth = ClientAuthentication(clientID: "my-client-id", clientSecret: clientSecret)
    let expected = "ClientAuthentication(clientID: \"my-client-id\", clientSecret: \"[redacted]\")"
    #expect(String(describing: auth) == expected)
    #expect(String(reflecting: auth) == expected)
  }

  @Test("ExternalAccount configurations and credentials redact clientSecret in descriptions")
  func externalAccountContainersRedactClientSecret() throws {
    let clientAuth = ClientAuthentication(
      clientID: "my-client-id",
      clientSecret: "super-secret-client-secret"
    )
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: MockSubjectTokenProvider(token: "subj-token")
      ),
      audience: "//iam.googleapis.com/locations/global/workforcePools/pool/providers/prov",
      subjectTokenType: .idToken,
      tokenURL: URL(string: "https://sts.googleapis.com/v1/token")!
    ).with {
      $0.clientAuthentication = clientAuth
    }
    let configuration = CredentialsConfiguration.externalAccount(config)
    let credentials = try Credentials(configuration: configuration)
    let impersonatedConfig = config.with {
      $0.serviceAccountImpersonation = .init(
        target: .principal("workload-sa@my-project.iam.gserviceaccount.com")
      )
    }
    let impersonatedCredentials = try Credentials(
      configuration: .externalAccount(impersonatedConfig)
    )

    let formattedOutputs = [
      String(describing: config),
      String(reflecting: config),
      String(describing: configuration),
      String(reflecting: configuration),
      String(describing: credentials),
      String(reflecting: credentials),
      String(describing: impersonatedCredentials),
      String(reflecting: impersonatedCredentials),
    ]
    for output in formattedOutputs {
      #expect(!output.contains("super-secret-client-secret"))
      #expect(!output.contains("subj-token"))
      #expect(output.contains("my-client-id"))
      #expect(output.contains("[redacted]"))
    }
  }

  @Test("ExternalAccountConfig configures client authentication")
  func configWithClientAuthentication() throws {
    let provider = MockSubjectTokenProvider(token: "mock-token")
    let clientAuth = ClientAuthentication(clientID: "pool-client", clientSecret: "pool-secret")

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/pool/providers/prov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: URL(string: "https://sts.googleapis.com/v1/token")!
    ).with {
      $0.clientAuthentication = clientAuth
    }

    #expect(config.clientAuthentication == clientAuth)

    let credentials = try Credentials(configuration: .externalAccount(config))
    guard let externalCreds = credentials.credentialsProvider as? ExternalAccountCredentials else {
      Issue.record("Expected ExternalAccountCredentials provider")
      return
    }
    #expect(externalCreds.clientAuthentication == clientAuth)
  }

  @Test("Injects Basic Auth header when client authentication has no secret")
  func stsHandlerInjectsBasicAuthWithoutSecret() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let expectedBasicAuth = "Basic \(Data("test-client-id:".utf8).base64EncodedString())"

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == targetURL.absoluteString)
        #expect(request.headers.first(name: "Authorization") == expectedBasicAuth)

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData)),
        )
      }
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      clientAuthentication: ClientAuthentication(clientID: "test-client-id"),
      httpClient: httpClient
    )

    _ = try await creds.headers()
    #expect(try await creds.universeDomain() == .default)
  }

  @Test("ExternalAccountCredentials returns universeDomain")
  func universeDomainResolution() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!
    let customURL = URL(string: "https://sts.custom.universe.com/v1/token")!

    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: customURL,
      universeDomain: "custom.universe.com"
    )
    #expect(try await creds.universeDomain().rawValue == "custom.universe.com")

    let defaultCreds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL
    )
    #expect(try await defaultCreds.universeDomain() == .default)

    let emptyCreds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: "urn:ietf:params:oauth:token-type:id_token",
      tokenURL: targetURL,
      universeDomain: ""
    )
    #expect(try await emptyCreds.universeDomain() == .default)
    try await emptyCreds.validateUniverseDomain(.default)

    let emptyConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken,
      tokenURL: targetURL
    ).with {
      $0.universeDomain = ""
    }
    let publicCreds = try Credentials(configuration: .externalAccount(emptyConfig))
    #expect(try await publicCreds.universeDomain() == "googleapis.com")
    try await publicCreds.validateUniverseDomain("googleapis.com")
  }

  @Test("Normalizes empty workforcePoolUserProject to nil and omits STS options and header")
  func emptyWorkforcePoolUserProjectNormalizesToNil() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let targetURL = URL(string: "https://sts.googleapis.com/v1/token")!

    let expectedResponse = TokenResponse(
      accessToken: "ya29.sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )

    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let expectNoOptions: @Sendable (HTTPClientRequest) async throws -> HTTPClientResponse = {
      request in
      let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
      let bodyString = try #require(
        try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes))
      let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
      let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })

      #expect(params["options"] == nil)

      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json")]),
        body: .bytes(.init(data: responseData))
      )
    }
    let mock = MockHTTPClient([expectNoOptions, expectNoOptions])

    let httpClient = AuthHTTPClient(mock: mock)
    let workloadAudience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/wpool/providers/wprov"

    let workloadCreds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: workloadAudience,
      subjectTokenType: .idToken,
      tokenURL: targetURL,
      workforcePoolUserProject: "",
      httpClient: httpClient
    )
    #expect(workloadCreds.workforcePoolUserProject == nil)

    let headers = try await workloadCreds.headers()
    #expect(headers.count == 1)
    #expect(headers["Authorization"] == "Bearer ya29.sts-token")
    #expect(headers["x-goog-user-project"] == nil)

    let tokenProvider = ExternalAccountTokenProvider(
      subjectTokenSource: .standard(provider),
      tokenURL: targetURL,
      subjectTokenType: .idToken,
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      scopes: [ExternalAccountConfig.defaultScope],
      workforcePoolUserProject: "",
      httpClient: httpClient
    )
    let token = try await tokenProvider.fetchToken()
    #expect(token.accessToken.token == "ya29.sts-token")

    let workforceConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov",
      subjectTokenType: .idToken,
      tokenURL: targetURL
    ).with {
      $0.workforcePoolUserProject = ""
    }
    let publicWorkforceCreds = try Credentials(configuration: .externalAccount(workforceConfig))
    let resolvedWorkforceProvider = try #require(
      publicWorkforceCreds.credentialsProvider as? ExternalAccountCredentials)
    #expect(resolvedWorkforceProvider.workforcePoolUserProject == nil)

    let workloadConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: workloadAudience,
      subjectTokenType: .idToken,
      tokenURL: targetURL
    ).with {
      $0.workforcePoolUserProject = ""
    }
    let publicWorkloadCreds = try Credentials(configuration: .externalAccount(workloadConfig))
    let resolvedWorkloadProvider = try #require(
      publicWorkloadCreds.credentialsProvider as? ExternalAccountCredentials)
    #expect(resolvedWorkloadProvider.workforcePoolUserProject == nil)
  }

  enum TokenURLOverrideStyle: CaseIterable, Sendable {
    case initializer
    case withBuilder
    case propertyMutation
  }

  @Test("ExternalAccountConfig defaults tokenURL to nil and sends STS request to default universe")
  func configDefaultsTokenURLAndSendsRequest() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/pr",
      subjectTokenType: .idToken
    )
    #expect(config.tokenURL == nil)

    let expectedResponse = TokenResponse(
      accessToken: "mock-default-url-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        #expect(request.method == .POST)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let credentials = try Credentials(
      externalAccount: config,
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await credentials.universeDomain() == "googleapis.com")
    let headers = try await credentials.headers()
    #expect(headers["Authorization"] == "Bearer mock-default-url-token")
  }

  @Test("ExternalAccountConfig derives STS endpoint from universeDomain when tokenURL is nil")
  func configDerivesTokenURLFromUniverseDomain() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience:
        "//iam.apis-tpclp.goog/projects/123/locations/global/workloadIdentityPools/p/providers/pr",
      subjectTokenType: .idToken
    ).with {
      $0.universeDomain = "apis-tpclp.goog"
    }
    #expect(config.tokenURL == nil)

    let expectedResponse = TokenResponse(
      accessToken: "mock-universe-url-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.apis-tpclp.goog/v1/token")
        #expect(request.method == .POST)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let credentials = try Credentials(
      externalAccount: config,
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await credentials.universeDomain() == "apis-tpclp.goog")
    let headers = try await credentials.headers()
    #expect(headers["Authorization"] == "Bearer mock-universe-url-token")
  }

  @Test(
    "ExternalAccountConfig rejects malformed universeDomain when deriving STS endpoint",
    arguments: [
      "evil.com:8443",
      "evil.com/extra",
      "user@evil.com",
      "evil.com?x=1",
      "evil.com#frag",
      "bad domain",
    ]
  )
  func configRejectsMalformedUniverseDomainWhenDerivingTokenURL(malformedUniverse: String) {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: "aud",
      subjectTokenType: .idToken
    ).with {
      $0.universeDomain = malformedUniverse
    }

    #expect {
      _ = try Credentials(configuration: .externalAccount(config))
    } throws: { error in
      guard case let CredentialsError.parseError(message) = error else {
        return false
      }
      return message.contains("universe_domain")
    }
  }

  @Test(
    "ExternalAccountConfig tokenURL override sends STS request to configured endpoint",
    arguments: TokenURLOverrideStyle.allCases
  )
  func configTokenURLOverrideSendsRequestToCustomEndpoint(style: TokenURLOverrideStyle) async throws
  {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")
    let audience =
      "//iam.apis-tpclp.goog/projects/123/locations/global/workloadIdentityPools/p/providers/pr"
    let customURL = try #require(URL(string: "https://sts-psc.apis-tpclp.goog/v1/token"))

    let config: ExternalAccountConfig
    switch style {
    case .initializer:
      config = ExternalAccountConfig(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: audience,
        subjectTokenType: .idToken,
        tokenURL: customURL
      ).with {
        $0.universeDomain = "apis-tpclp.goog"
      }
    case .withBuilder:
      config = ExternalAccountConfig(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: audience,
        subjectTokenType: .idToken
      ).with {
        $0.tokenURL = customURL
        $0.universeDomain = "apis-tpclp.goog"
      }
    case .propertyMutation:
      var mutableConfig = ExternalAccountConfig(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: audience,
        subjectTokenType: .idToken
      )
      mutableConfig.tokenURL = customURL
      mutableConfig.universeDomain = "apis-tpclp.goog"
      config = mutableConfig
    }

    #expect(config.tokenURL == customURL)

    let expectedResponse = TokenResponse(
      accessToken: "mock-custom-url-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let responseData = try encoder.encode(expectedResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == customURL.absoluteString)
        #expect(request.method == .POST)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: responseData))
        )
      }
    ])

    let credentials = try Credentials(
      externalAccount: config,
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await credentials.universeDomain() == "apis-tpclp.goog")
    let headers = try await credentials.headers()
    #expect(headers["Authorization"] == "Bearer mock-custom-url-token")
  }

  @Test(
    "ExternalAccountConfig validates explicit STS tokenURL structurally and treats it as a fixed URL"
  )
  func explicitTokenURLValidatesStructurallyAndStaysFixed() async throws {
    let provider = MockSubjectTokenProvider(token: "mock-provider-token")

    // Non-HTTPS, malformed, userinfo, or fragment tokenURLs fail fast at init.
    for invalidTokenURL in [
      URL(string: "http://sts.googleapis.com/v1/token")!,
      URL(string: "//sts.googleapis.com/v1/token")!,
      URL(string: "ftp://sts.googleapis.com/v1/token")!,
      URL(string: "https://user:pass@sts.googleapis.com/v1/token")!,
      URL(string: "https://sts.googleapis.com/v1/token#frag")!,
    ] {
      let invalidConfig = ExternalAccountConfig(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        tokenURL: invalidTokenURL
      )
      #expect {
        _ = try Credentials(configuration: .externalAccount(invalidConfig))
      } throws: { error in
        guard case let CredentialsError.parseError(message) = error else {
          return false
        }
        return message.contains("Invalid tokenURL")
      }
    }

    // Explicit `tokenURL` overrides (regional, locational, relative-base, legacy GDU regional,
    // shared gateway, and custom proxy URLs) are sent verbatim as fixed URLs with no universe
    // substitution and no `Host` header rewrite.
    let tokenPayload = Data(
      #"{"access_token":"fixed-sts-tok","token_type":"Bearer","expires_in":3600,"issued_token_type":"urn:ietf:params:oauth:token-type:access_token"}"#
        .utf8
    )
    let validURLs: [(url: URL, expectedURL: String)] = [
      (
        URL(string: "https://sts.us-central1.rep.apis-tpclp.goog/v1/token")!,
        "https://sts.us-central1.rep.apis-tpclp.goog/v1/token"
      ),
      (
        URL(string: "https://us-central1-sts.apis-tpclp.goog/v1/token")!,
        "https://us-central1-sts.apis-tpclp.goog/v1/token"
      ),
      (
        URL(string: "/v1/token", relativeTo: URL(string: "https://sts.apis-tpclp.goog")!)!,
        "https://sts.apis-tpclp.goog/v1/token"
      ),
      (
        URL(string: "https://sts.us-east1.googleapis.com/v1/token")!,
        "https://sts.us-east1.googleapis.com/v1/token"
      ),
      (
        URL(string: "https://private.apis-tpclp.goog/v1/token")!,
        "https://private.apis-tpclp.goog/v1/token"
      ),
      (
        URL(string: "https://private.corp.example.com/sts/token")!,
        "https://private.corp.example.com/sts/token"
      ),
    ]
    for (tokenURL, expectedURL) in validURLs {
      let config = ExternalAccountConfig(
        credentialSource: .programmatic(subjectTokenProvider: provider),
        audience: "aud",
        subjectTokenType: .idToken,
        tokenURL: tokenURL
      ).with {
        $0.universeDomain = "apis-tpclp.goog"
      }
      let mock = MockHTTPClient([
        { request in
          #expect(request.url == expectedURL)
          #expect(request.headers["Host"].isEmpty)
          return HTTPClientResponse(
            version: .http2,
            status: .ok,
            headers: .init([("Content-Type", "application/json")]),
            body: .bytes(.init(data: tokenPayload))
          )
        }
      ])
      let creds = try Credentials(
        externalAccount: config,
        httpClient: AuthHTTPClient(mock: mock)
      )
      #expect(try await creds.universeDomain() == "apis-tpclp.goog")
      let headers = try await creds.headers()
      #expect(headers["Authorization"] == "Bearer fixed-sts-tok")
    }
  }
}
