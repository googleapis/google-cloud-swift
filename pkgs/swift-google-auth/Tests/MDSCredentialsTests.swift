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
import struct NIOCore.ByteBuffer
import NIOFoundationCompat
import NIOHTTP1
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite struct MDSCredentialsTest {
  @Test func headersSuccessWithQuotaProject() async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let mockPayload = MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(mockPayload)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData)),
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      quotaProjectID: "my-quota-project", client: client, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
    #expect(
      headers["x-goog-user-project"] == "my-quota-project",
      "Missing quota project ID header in \(headers)"
    )
  }

  @Test func headersSuccessWithScopes() async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let mockPayload = MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(mockPayload)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        #expect(request.method == .GET)
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/instance/service-accounts/default/token")
        #expect(url.query == "scopes=scope1,scope2")
        #expect(request.headers["Metadata-Flavor"] == ["Google"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData)),
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      scopes: ["scope1", "scope2"], client: client, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test func gceMetadataHostEnvVar() async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let mockPayload = MockResponse(
      accessToken: "mock-override-token", expiresIn: 3600, tokenType: "Bearer")
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(mockPayload)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData)),
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      client: client, environment: ["GCE_METADATA_HOST": "127.0.0.1:8080"])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-override-token",
      "Missing authorization header in \(headers) for overridden MDS host"
    )
  }

  @Test(arguments: [
    ("http-metadata-proxy.internal:8080", "http://http-metadata-proxy.internal:8080"),
    ("https-metadata-proxy.internal", "http://https-metadata-proxy.internal"),
    ("http://127.0.0.1:8080", "http://127.0.0.1:8080"),
    ("https://127.0.0.1:8443", "https://127.0.0.1:8443"),
    ("HTTP://127.0.0.1:8080", "HTTP://127.0.0.1:8080"),
    ("HTTPS://127.0.0.1:8443", "HTTPS://127.0.0.1:8443"),
    ("[::1]:8080", "http://[::1]:8080"),
  ])
  func gceMetadataHostSchemeAndPrefixResolution(hostEnv: String, expectedBase: String)
    async throws
  {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let mockPayload = MockResponse(
      accessToken: "mock-override-token", expiresIn: 3600, tokenType: "Bearer")
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(mockPayload)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        #expect(
          request.url
            == "\(expectedBase)/computeMetadata/v1/instance/service-accounts/default/token"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData))
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      client: client, environment: ["GCE_METADATA_HOST": hostEnv])
    let headers = try await provider.headers()

    #expect(headers["Authorization"] == "Bearer mock-override-token")
  }

  @Test(arguments: [
    "http://",
    "https://",
    "http://:8080",
    "127.0.0.1:abc",
    "::1",
    "ftp://127.0.0.1:8080",
    "http://invalid host with spaces",
    "invalid host with spaces",
    "://missing-scheme",
  ])
  func gceMetadataHostInvalidURLThrowsErrorWithoutCrash(invalidHost: String) async throws {
    // Pass an empty MockHTTPClient: its `deinit` asserts that all queued responses were consumed,
    // which verifies that invalid `GCE_METADATA_HOST` values fail before making any network calls.
    let mock = MockHTTPClient([])
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      client: client, environment: ["GCE_METADATA_HOST": invalidHost])

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    guard let error, case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("Expected .cannotFetchToken, got \(String(describing: error))")
      return
    }
    guard case .parseError = underlyingError as? CredentialsError else {
      Issue.record(
        "Expected CredentialsError.parseError as underlyingError, got \(underlyingError)")
      return
    }
    #expect(AuthHTTPError.isRetryable(error) == false)
  }

  @Test func adcNoMDS() async throws {
    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        throw URLError(.cannotConnectToHost)
      }
    ])
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(client: client, fromADC: true, environment: [:])
    let error = await #expect(throws: CredentialsError.self) { _ = try await provider.headers() }

    guard case let .cannotFetchToken(got, _) = error else {
      Issue.record("Unexpected error type: \(error)")
      return
    }
    #expect(
      got.contains("Application Default Credentials"),
      "expected the ADC fallback explanation, got:\n\(got)")
    #expect(
      got.contains(MDSAccessTokenProvider.defaultEndpoint),
      "expected the default endpoint, got:\n\(got)")
    #expect(
      got.contains("gcloud auth application-default login"),
      "expected local credentials setup instructions, got:\n\(got)")
  }

  @Test func adcOverriddenMDS() async throws {
    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        throw URLError(.cannotConnectToHost)
      }
    ])
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      client: client, fromADC: true, environment: ["GCE_METADATA_HOST": "127.0.0.1:1"])
    let credentialsError = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    let error = #expect(throws: AuthHTTPError.self) {
      if case let .cannotFetchToken(_, underlyingError) = credentialsError {
        throw underlyingError
      }
    }
    if case let .transportError(urlError) = error {
      #expect(
        urlError.code == .cannotConnectToHost, "Expected cannotConnectToHost, got \(urlError.code)")
    }
  }

  @Test func overriddenMDSErrorMessage() async throws {
    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        throw URLError(.cannotConnectToHost)
      }
    ])
    let client = AuthHTTPClient(mock: mock)
    let retryConfig = RetryConfiguration(
      maxAttempts: 1, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig, client: client, fromADC: true,
      environment: ["GCE_METADATA_HOST": "127.0.0.1:1"])
    let error = await #expect(throws: CredentialsError.self) { _ = try await provider.headers() }

    guard case let .cannotFetchToken(got, _) = error else {
      Issue.record("Unexpected error type: \(error)")
      return
    }
    #expect(
      got.contains("http://127.0.0.1:1"),
      "expected the overridden endpoint, got:\n\(got)")
    #expect(
      !got.contains("gcloud auth application-default login"),
      "expected no ADC fallback explanation for an explicit override, got:\n\(got)")
    #expect(
      !got.contains(".mds("),
      "expected no reference to a `.mds()` configuration, got:\n\(got)")
  }

  @Test func retriesOnTransientFailures() async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let mockPayload = MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    let encodedData = try JSONEncoder().encode(mockPayload)

    let unavailable = { @Sendable (_ request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
    }
    let success = { @Sendable (request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([
          ("Content-Type", "application/json"),
          ("Metadata-Flavor", "Google"),
        ]),
        body: .bytes(.init(data: encodedData)),
      )
    }

    let mock = MockHTTPClient([unavailable, unavailable, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      retryConfiguration: retryConfig, client: client, fromADC: false, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test func retriesForSuccess() async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let internalError = { @Sendable (request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(version: .http2, status: .internalServerError)
    }
    let success = { @Sendable (request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([
          ("Content-Type", "application/json"),
          ("Metadata-Flavor", "Google"),
        ]),
        body: .bytes(.init(data: encodedData)),
      )
    }

    let mock = MockHTTPClient([internalError, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(retryConfiguration: retryConfig, client: client, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test func doesNotRetryOnNonTransientFailures() async throws {
    let attempts = CallCounter()

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        let _ = attempts.increment()
        return HTTPClientResponse(version: .http2, status: .notFound, )
      }
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(retryConfiguration: retryConfig, client: client, environment: [:])

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    guard case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("expected a .cannotFetchToken error, got=\(error)")
      return
    }
    #expect(
      underlyingError is AuthHTTPError,
      "expected AuthHTTPError as the underlyingError, got \(underlyingError)")
    let count = attempts.getCount()
    #expect(count == 1, "Expected no retries on permanent HTTP 404 error, got \(count) calls")

    // Subsequent calls must throw the cached permanent error without contacting MDS again.
    await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    let secondCount = attempts.getCount()
    #expect(
      secondCount == 1,
      "Expected TokenCache to cache permanent HTTP 404 error, got \(secondCount) calls")
  }

  @Test(arguments: [
    (
      AuthHTTPError.unsuccessfulResponse(
        response: HTTPClientResponse(version: .http2, status: .notFound)),
      false
    ),
    (
      AuthHTTPError.unsuccessfulResponse(
        response: HTTPClientResponse(version: .http2, status: .forbidden)),
      false
    ),
    (
      AuthHTTPError.unsuccessfulResponse(
        response: HTTPClientResponse(version: .http2, status: .serviceUnavailable)),
      true
    ),
    (
      AuthHTTPError.transportError(URLError(.timedOut)),
      true
    ),
    (
      AuthHTTPError.decodingError(
        error: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupted"))),
      false
    ),
    (
      AuthHTTPError.invalidUTF8Response,
      false
    ),
  ])
  func isRetryableUnwrapsCredentialsError(underlyingError: AuthHTTPError, expected: Bool) {
    let wrapped = CredentialsError.cannotFetchToken(
      message: "failed", underlyingError: underlyingError)
    #expect(AuthHTTPError.isRetryable(wrapped) == expected)
  }

  @Test func doesNotRetryOnMalformedResponse() async throws {
    let attempts = CallCounter()
    let malformedData = Data("invalid-json".utf8)

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        let _ = attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: malformedData))
        )
      }
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(retryConfiguration: retryConfig, client: client, environment: [:])

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    guard case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("expected a .cannotFetchToken error, got=\(error)")
      return
    }
    guard case .decodingError = underlyingError as? AuthHTTPError else {
      Issue.record(
        "expected AuthHTTPError.decodingError as the underlyingError, got \(underlyingError)")
      return
    }
    #expect(attempts.getCount() == 1, "Expected no retries on decoding error")

    await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    #expect(attempts.getCount() == 1, "Expected TokenCache to cache permanent decoding error")
  }

  @Test func tokenCaching() async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let networkCalls = CallCounter()

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        let _ = networkCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData)),
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(client: client, environment: [:])

    _ = try await provider.headers()
    _ = try await provider.headers()
    _ = try await provider.headers()

    let count = networkCalls.getCount()
    #expect(
      count == 1, "Expected exactly 1 network request due to proactive actor caching, got \(count)")
  }

  @Test func retriesOnTransientNetworkErrors() async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let timeout = { @Sendable (request: HTTPClientRequest) throws -> HTTPClientResponse in
      Self.checkRequest(request)
      throw URLError(.timedOut)
    }
    let success = { @Sendable (request: HTTPClientRequest) throws in
      Self.checkRequest(request)
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([
          ("Content-Type", "application/json"),
          ("Metadata-Flavor", "Google"),
        ]),
        body: .bytes(.init(data: encodedData)),
      )
    }
    let mock = MockHTTPClient([timeout, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(retryConfiguration: retryConfig, client: client, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test(arguments: [
    HTTPResponseStatus.internalServerError,  // 500
    .notImplemented,  // 501
    .badGateway,  // 502
    .serviceUnavailable,  // 503
    .gatewayTimeout,  // 504
    .httpVersionNotSupported,  // 505
    .requestTimeout,  // 408
    .tooManyRequests,  // 429
  ])
  func retriesOnSpecificTransientStatusCodes(status: HTTPResponseStatus) async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let mockPayload = MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    let encodedData = try JSONEncoder().encode(mockPayload)

    let failure = { @Sendable (_ request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(version: .http2, status: status)
    }
    let success = { @Sendable (request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([
          ("Content-Type", "application/json"),
          ("Metadata-Flavor", "Google"),
        ]),
        body: .bytes(.init(data: encodedData)),
      )
    }

    let mock = MockHTTPClient([failure, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      retryConfiguration: retryConfig, client: client, fromADC: false, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test(arguments: [
    HTTPResponseStatus.badRequest,  // 400
    .unauthorized,  // 401
    .forbidden,  // 403
    .notFound,  // 404
  ])
  func doesNotRetryOnSpecificNonTransientStatusCodes(status: HTTPResponseStatus) async throws {
    let failure = { @Sendable (_ request: HTTPClientRequest) in
      Self.checkRequest(request)
      return HTTPClientResponse(version: .http2, status: status)
    }
    let mock = MockHTTPClient([failure])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      retryConfiguration: retryConfig, client: client, fromADC: false, environment: [:])

    await #expect(throws: (any Error).self) {
      _ = try await provider.headers()
    }
  }

  @Test func retriesOnConnectionReset() async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let connectionReset = { @Sendable (request: HTTPClientRequest) throws -> HTTPClientResponse in
      Self.checkRequest(request)
      throw URLError(.networkConnectionLost)
    }
    let success = { @Sendable (request: HTTPClientRequest) throws in
      Self.checkRequest(request)
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([
          ("Content-Type", "application/json"),
          ("Metadata-Flavor", "Google"),
        ]),
        body: .bytes(.init(data: encodedData)),
      )
    }

    let mock = MockHTTPClient([connectionReset, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      retryConfiguration: retryConfig, client: client, fromADC: false, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test func retriesOnIncompleteMessage() async throws {
    struct MockResponse: Encodable {
      let accessToken: String; let expiresIn: Int; let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let incompleteMessage = { @Sendable (request: HTTPClientRequest) throws -> HTTPClientResponse in
      Self.checkRequest(request)
      throw HTTPClientError.remoteConnectionClosed
    }
    let success = { @Sendable (request: HTTPClientRequest) throws in
      Self.checkRequest(request)
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([
          ("Content-Type", "application/json"),
          ("Metadata-Flavor", "Google"),
        ]),
        body: .bytes(.init(data: encodedData)),
      )
    }
    let mock = MockHTTPClient([incompleteMessage, success])

    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      retryConfiguration: retryConfig, client: client, fromADC: false, environment: [:])
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test func mdsCredentialsCustomJitter() async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData))
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      client: client,
      environment: [:],
      jitter: { range in
        return range.lowerBound
      }
    )
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  @Test func mdsCredentialsNilJitter() async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let encodedData = try JSONEncoder().encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer"))

    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        Self.checkRequest(request)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData))
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      client: client,
      environment: [:],
      jitter: nil
    )
    let headers = try await provider.headers()

    #expect(
      headers["Authorization"] == "Bearer mock-token",
      "Missing authorization header in \(headers)"
    )
  }

  /// Verifies that initializing `MDSCredentials` does not eagerly query the metadata server
  /// before `headers()` is called (`MockHTTPClient([])` asserts on `deinit` that no unexpected
  /// requests were made).
  @Test func mdsCredentialsInitDoesNotMakeNetworkRequests() async throws {
    let mock = MockHTTPClient([])
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(client: client, environment: [:])

    await Task.yield()
    _ = provider
  }

  @Test(arguments: ["explicit.universe.com", "googleapis.com"])
  func universeDomainExplicitOverrideSkipsNetwork(overrideDomain: String) async throws {
    let mock = MockHTTPClient([])
    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(
      universeDomain: overrideDomain,
      client: client,
      environment: [:]
    )
    let domain = try await provider.universeDomain()
    #expect(domain.rawValue == overrideDomain)
  }

  @Test func universeDomainFetchesAndCachesFromMetadataServer() async throws {
    let networkCalls = CallCounter()
    let mock = MockHTTPClient([
      { (request: HTTPClientRequest) in
        networkCalls.increment()
        #expect(request.method == .GET)
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/universe/universe-domain")
        #expect(request.headers["Metadata-Flavor"] == ["Google"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "text/plain"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: Data("  my-custom-universe.com\n".utf8)))
        )
      }
    ])

    let client = AuthHTTPClient(mock: mock)
    let provider = MDSCredentials(client: client, environment: [:])

    let domain1 = try await provider.universeDomain()
    let domain2 = try await provider.universeDomain()
    #expect(domain1.rawValue == "my-custom-universe.com")
    #expect(domain2.rawValue == "my-custom-universe.com")
    #expect(networkCalls.getCount() == 1)
  }

  @Test func universeDomainReturnsDefaultOn404OrEmpty() async throws {
    let mock404 = MockHTTPClient([
      { (request: HTTPClientRequest) in
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/universe/universe-domain")
        return HTTPClientResponse(version: .http2, status: .notFound)
      }
    ])
    let provider404 = MDSCredentials(client: AuthHTTPClient(mock: mock404), environment: [:])
    #expect(try await provider404.universeDomain() == .default)

    let mockEmpty = MockHTTPClient([
      { (request: HTTPClientRequest) in
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/universe/universe-domain")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Metadata-Flavor", "Google")]),
          body: .bytes(.init(data: Data("   \n ".utf8)))
        )
      }
    ])
    let providerEmpty = MDSCredentials(client: AuthHTTPClient(mock: mockEmpty), environment: [:])
    #expect(try await providerEmpty.universeDomain() == .default)
  }

  @Test func universeDomainPropagatesAndCachesPermanentServerError() async throws {
    let attempts = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        attempts.increment()
        return HTTPClientResponse(version: .http2, status: .forbidden)
      }
    ])
    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig,
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )
    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await provider.universeDomain()
    }
    guard case let .cannotFetchToken(message, _) = error1 else {
      Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error1))")
      return
    }
    #expect(message.contains("universe domain"))
    #expect(attempts.getCount() == 1)

    await #expect(throws: CredentialsError.self) {
      _ = try await provider.universeDomain()
    }
    #expect(attempts.getCount() == 1)
  }

  @Test func universeDomainDoesNotCacheTransientOrCancellationErrors() async throws {
    let attempts = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        attempts.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        attempts.increment()
        throw CancellationError()
      },
      { _ in
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Metadata-Flavor", "Google")]),
          body: .bytes(.init(data: Data("recovered.universe.com\n".utf8)))
        )
      },
    ])
    let retryConfig = RetryConfiguration(
      maxAttempts: 1, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig,
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    // 1. Transient 503 error must not be cached as permanent
    await #expect(throws: CredentialsError.self) {
      _ = try await provider.universeDomain()
    }
    #expect(attempts.getCount() == 1)

    // 2. CancellationError must not be cached as permanent
    await #expect(throws: CancellationError.self) {
      _ = try await provider.universeDomain()
    }
    #expect(attempts.getCount() == 2)

    // 3. Subsequent call succeeds and caches the resolved domain
    #expect(try await provider.universeDomain().rawValue == "recovered.universe.com")
    #expect(try await provider.universeDomain().rawValue == "recovered.universe.com")
    #expect(attempts.getCount() == 3)
  }

  @Test func cancelledMDSUniverseWaiterReturnsPromptlyWithoutCancellingSharedFetch() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let started = AsyncStream<Void>.makeStream()
    let mock = MockHTTPClient([
      { _ in
        started.continuation.yield()
        for await _ in gate.stream { break }
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Metadata-Flavor", "Google")]),
          body: .bytes(.init(data: Data("shared.universe.com".utf8)))
        )
      }
    ])
    let provider = MDSCredentials(
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    let cancelledWaiter = Task {
      try await provider.universeDomain()
    }
    let survivingWaiter = Task {
      try await provider.universeDomain()
    }
    defer {
      cancelledWaiter.cancel()
      survivingWaiter.cancel()
      gate.continuation.finish()
    }

    for await _ in started.stream { break }
    let bothRegistered = try await Self.waitUntil {
      await provider.universeDomainCache.waiterCount == 2
    }
    try #require(bothRegistered)

    cancelledWaiter.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledWaiter.value
    }
    #expect(await provider.universeDomainCache.waiterCount == 1)

    gate.continuation.yield()
    gate.continuation.finish()
    let resolved = try await survivingWaiter.value
    #expect(resolved.rawValue == "shared.universe.com")
  }

  @Test func cancelledSoleWaiterClearsFailedBackgroundTaskBeforeNextCaller() async throws {
    let gate = AsyncStream<Void>.makeStream()
    let started = AsyncStream<Void>.makeStream()
    let finishedFirst = AsyncStream<Void>.makeStream()
    let mock = MockHTTPClient([
      { _ in
        started.continuation.yield()
        for await _ in gate.stream { break }
        defer {
          finishedFirst.continuation.yield()
          finishedFirst.continuation.finish()
        }
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Metadata-Flavor", "Google")]),
          body: .bytes(.init(data: Data("fresh.universe.com".utf8)))
        )
      },
    ])
    let provider = MDSCredentials(
      retryConfiguration: RetryConfiguration(
        maxAttempts: 1,
        initialDelay: .milliseconds(1),
        multiplier: 1.0,
        maxDelay: .milliseconds(1)
      ),
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    let firstWaiter = Task {
      try await provider.universeDomain()
    }
    defer {
      firstWaiter.cancel()
      gate.continuation.finish()
    }
    for await _ in started.stream { break }
    let waiterRegistered = try await Self.waitUntil {
      await provider.universeDomainCache.waiterCount == 1
    }
    try #require(waiterRegistered)

    firstWaiter.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await firstWaiter.value
    }
    #expect(await provider.universeDomainCache.waiterCount == 0)

    // Let the orphaned in-flight fetch finish with HTTP 503; `recordCompletion` clears `activeTask`
    // so a subsequent caller starts a fresh MDS request instead of receiving the stale 503.
    gate.continuation.yield()
    gate.continuation.finish()
    for await _ in finishedFirst.stream { break }
    let taskCleared = try await Self.waitUntil {
      await !provider.universeDomainCache.hasActiveTask
    }
    #expect(taskCleared)

    let secondDomain = try await provider.universeDomain()
    #expect(secondDomain.rawValue == "fresh.universe.com")
  }

  /// Polls `condition` until it returns `true` or `timeout` elapses.
  private static func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: () async -> Bool
  ) async throws -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !(await condition()) {
      if ContinuousClock.now >= deadline {
        return false
      }
      try await Task.sleep(for: .milliseconds(1))
    }
    return true
  }

  @Test func explicitMDSRetriesAndFormatsNonADCErrorMessage() async throws {
    let attempts = CallCounter()
    let mock = MockHTTPClient([
      { request in
        Self.checkRequest(request)
        attempts.increment()
        throw URLError(.cannotConnectToHost)
      },
      { request in
        Self.checkRequest(request)
        attempts.increment()
        throw URLError(.cannotConnectToHost)
      },
    ])
    let retryConfig = RetryConfiguration(
      maxAttempts: 2, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig,
      client: AuthHTTPClient(mock: mock),
      fromADC: false,
      environment: [:],
      jitter: nil
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    #expect(attempts.getCount() == 2)

    guard case let .cannotFetchToken(got, _) = error else {
      Issue.record("Unexpected error type: \(String(describing: error))")
      return
    }
    #expect(got.contains(MDSAccessTokenProvider.defaultEndpoint))
    #expect(!got.contains("Application Default Credentials"))
    #expect(!got.contains("gcloud auth application-default login"))
  }

  @Test func emptyQuotaProjectAndUniverseDomainAreNormalized() async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    )

    let mock = MockHTTPClient([
      { request in
        Self.checkRequest(request)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(data: encodedData))
        )
      },
      { request in
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/universe/universe-domain")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Metadata-Flavor", "Google")]),
          body: .bytes(.init(data: Data("queried.universe.com\n".utf8)))
        )
      },
    ])

    let provider = MDSCredentials(
      quotaProjectID: "",
      universeDomain: "",
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )
    let headers = try await provider.headers()
    #expect(headers["Authorization"] == "Bearer mock-token")
    #expect(headers["x-goog-user-project"] == nil)
    #expect(try await provider.universeDomain().rawValue == "queried.universe.com")
  }

  static func checkRequest(
    _ request: HTTPClientRequest, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(request.method == .GET)
    let url = URL(string: request.url)!
    #expect(
      url.path == "/computeMetadata/v1/instance/service-accounts/default/token",
      sourceLocation: sourceLocation)
    #expect(request.headers["Metadata-Flavor"] == ["Google"], sourceLocation: sourceLocation)
  }

  private struct TrackingBodySequence: AsyncSequence, Sendable {
    typealias Element = ByteBuffer
    let reads: CallCounter

    struct AsyncIterator: AsyncIteratorProtocol {
      let reads: CallCounter

      mutating func next() async throws -> ByteBuffer? {
        reads.increment()
        throw URLError(.cannotDecodeRawData)
      }
    }

    func makeAsyncIterator() -> AsyncIterator {
      AsyncIterator(reads: reads)
    }
  }

  @Test func tokenRejectsMissingMetadataFlavorWithoutReadingBodyOrRetrying() async throws {
    let attempts = CallCounter()
    let bodyReads = CallCounter()

    let mock = MockHTTPClient([
      { request in
        Self.checkRequest(request)
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .stream(TrackingBodySequence(reads: bodyReads))
        )
      }
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig,
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    guard let error, case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("Expected .cannotFetchToken, got \(String(describing: error))")
      return
    }
    guard case .invalidResponseHeader = underlyingError as? AuthHTTPError else {
      Issue.record(
        "Expected AuthHTTPError.invalidResponseHeader as underlyingError, got \(underlyingError)")
      return
    }
    #expect(AuthHTTPError.isRetryable(error) == false)
    #expect(attempts.getCount() == 1)
    #expect(bodyReads.getCount() == 0)

    await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    #expect(attempts.getCount() == 1)
    #expect(bodyReads.getCount() == 0)
  }

  @Test(arguments: [
    [(String, String)](),
    [("Metadata-Flavor", "")],
    [("Metadata-Flavor", "   ")],
    [("Metadata-Flavor", "Evil")],
    [("Metadata-Flavor", "Google, Evil")],
    [("Metadata-Flavor", "G\u{0130}ogle")],
    [("Metadata-Flav\u{0130}r", "Google")],
    [("Metadata-Flavor", "Google"), ("Metadata-Flavor", "Evil")],
  ])
  func tokenRejectsInvalidMetadataFlavorHeaders(responseHeaders: [(String, String)]) async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    )

    let attempts = CallCounter()
    let mock = MockHTTPClient([
      { request in
        Self.checkRequest(request)
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init(responseHeaders),
          body: .bytes(.init(data: encodedData))
        )
      }
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig,
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.headers()
    }
    guard let error, case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("Expected .cannotFetchToken, got \(String(describing: error))")
      return
    }
    guard case .invalidResponseHeader = underlyingError as? AuthHTTPError else {
      Issue.record(
        "Expected AuthHTTPError.invalidResponseHeader as underlyingError, got \(underlyingError)")
      return
    }
    #expect(AuthHTTPError.isRetryable(error) == false)
    #expect(attempts.getCount() == 1)
  }

  @Test(arguments: [
    [("Metadata-Flavor", "Google")],
    [("metadata-flavor", "google")],
    [("METADATA-FLAVOR", "GOOGLE")],
    [("Metadata-Flavor", " \tGoogle ")],
    [("Metadata-Flavor", "Google"), ("metadata-flavor", "google")],
  ])
  func acceptsValidMetadataFlavorHeaderVariants(responseHeaders: [(String, String)]) async throws {
    struct MockResponse: Encodable {
      let accessToken: String
      let expiresIn: Int
      let tokenType: String
    }
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let encodedData = try encoder.encode(
      MockResponse(accessToken: "mock-token", expiresIn: 3600, tokenType: "Bearer")
    )

    let mock = MockHTTPClient([
      { request in
        Self.checkRequest(request)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init(responseHeaders),
          body: .bytes(.init(data: encodedData))
        )
      },
      { request in
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/universe/universe-domain")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init(responseHeaders),
          body: .bytes(.init(data: Data("custom.universe.com\n".utf8)))
        )
      },
    ])

    let provider = MDSCredentials(client: AuthHTTPClient(mock: mock), environment: [:])
    let headers = try await provider.headers()
    #expect(headers["Authorization"] == "Bearer mock-token")
    #expect(try await provider.universeDomain().rawValue == "custom.universe.com")
  }

  @Test(arguments: ["", "googleapis.com"])
  func universeDomainRejectsMissingMetadataFlavorAndCachesPermanentError(body: String)
    async throws
  {
    let attempts = CallCounter()
    let mock = MockHTTPClient([
      { request in
        let url = URL(string: request.url)!
        #expect(url.path == "/computeMetadata/v1/universe/universe-domain")
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(data: Data(body.utf8)))
        )
      }
    ])

    let retryConfig = RetryConfiguration(
      maxAttempts: 3, initialDelay: .milliseconds(1), multiplier: 1.0, maxDelay: .milliseconds(1))
    let provider = MDSCredentials(
      retryConfiguration: retryConfig,
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.universeDomain()
    }
    guard let error, case let .cannotFetchToken(_, underlyingError) = error else {
      Issue.record("Expected .cannotFetchToken, got \(String(describing: error))")
      return
    }
    guard case .invalidResponseHeader = underlyingError as? AuthHTTPError else {
      Issue.record(
        "Expected AuthHTTPError.invalidResponseHeader as underlyingError, got \(underlyingError)")
      return
    }
    #expect(AuthHTTPError.isRetryable(error) == false)
    #expect(attempts.getCount() == 1)

    await #expect(throws: CredentialsError.self) {
      _ = try await provider.universeDomain()
    }
    #expect(attempts.getCount() == 1)
  }

  /// Regression test for #1800: decoding a metadata server response with `expires_in: Int.max`
  /// must not crash `TokenCache` on `ContinuousClock`.
  @Test func mdsTokenWithMaxIntExpiresInDoesNotOverflowTokenCache() async throws {
    let jsonBody =
      #"{"access_token":"max-expiry-mds-token","expires_in":\#(Int.max),"token_type":"Bearer"}"#
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([
            ("Content-Type", "application/json"),
            ("Metadata-Flavor", "Google"),
          ]),
          body: .bytes(.init(string: jsonBody))
        )
      }
    ])

    let credentials = MDSCredentials(
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )
    let headers1 = try await credentials.headers()
    #expect(headers1["Authorization"] == "Bearer max-expiry-mds-token")

    // Allow TokenCache's background refresh task to schedule its ContinuousClock sleep.
    try await Task.sleep(for: .milliseconds(50))

    let headers2 = try await credentials.headers()
    #expect(headers2["Authorization"] == "Bearer max-expiry-mds-token")
  }
}
