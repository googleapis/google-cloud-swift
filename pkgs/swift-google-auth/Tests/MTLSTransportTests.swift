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
import NIOFoundationCompat
import NIOHTTP1
import NIOSSL
import Synchronization
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

private final class StubMTLSSubjectTokenProvider: MTLSSubjectTokenProvider, Sendable {
  private let current: Mutex<(subjectToken: String, tlsConfiguration: TLSConfiguration)>

  init(subjectToken: String, tlsConfiguration: TLSConfiguration) {
    self.current = Mutex((subjectToken: subjectToken, tlsConfiguration: tlsConfiguration))
  }

  func update(subjectToken: String, tlsConfiguration: TLSConfiguration) {
    current.withLock {
      $0 = (subjectToken: subjectToken, tlsConfiguration: tlsConfiguration)
    }
  }

  func subjectToken() async throws -> String {
    current.withLock { $0.subjectToken }
  }

  func subjectTokenWithTLSConfiguration() async throws -> (
    subjectToken: String,
    tlsConfiguration: TLSConfiguration
  ) {
    current.withLock { $0 }
  }
}

private struct FailingMTLSSubjectTokenProvider: MTLSSubjectTokenProvider {
  let errorToThrow: any Error

  func subjectToken() async throws -> String {
    throw errorToThrow
  }

  func subjectTokenWithTLSConfiguration() async throws -> (
    subjectToken: String,
    tlsConfiguration: TLSConfiguration
  ) {
    throw errorToThrow
  }
}

private struct FailingMTLSCredentialsProvider: CredentialsProvider {
  let errorToThrow: any Error

  func headers() async throws -> AuthHeaders {
    throw errorToThrow
  }

  func headersWithTLSConfiguration() async throws -> (
    headers: AuthHeaders,
    tlsConfiguration: TLSConfiguration?
  ) {
    throw errorToThrow
  }

  func universeDomain() async throws -> _UniverseDomain {
    .default
  }
}

private struct SyntheticMTLSProviderError: Error, Sendable {}

@Suite struct MTLSTransportTests {
  private static let workloadAudience =
    "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/x509"
  private static let mtlsSubjectTokenType: ExternalAccountConfig.SubjectTokenType =
    "urn:ietf:params:oauth:token-type:mtls"
  private static let mtlsTokenURL = URL(string: "https://sts.mtls.googleapis.com/v1/token")!
  private static let mtlsImpersonationURL = URL(
    string:
      "https://iamcredentials.mtls.googleapis.com/v1/projects/-/serviceAccounts/"
      + "sa@proj.iam.gserviceaccount.com:generateAccessToken"
  )!

  private func leafDER(from tlsConfiguration: TLSConfiguration?) throws -> Data? {
    guard case let .certificate(cert) = tlsConfiguration?.certificateChain.first else {
      return nil
    }
    return try Data(cert.toDERBytes())
  }

  private func parseFormBody(_ body: Data) -> [String: String] {
    let bodyString = String(decoding: body, as: UTF8.self)
    var components = URLComponents()
    components.percentEncodedQuery = bodyString
    var result: [String: String] = [:]
    for item in components.queryItems ?? [] {
      result[item.name] = item.value ?? ""
    }
    return result
  }

  private func encodeSTSResponse(
    accessToken: String,
    expiresIn: Int = 3600
  ) throws -> Data {
    let response = TokenResponse(
      accessToken: accessToken,
      tokenType: "Bearer",
      expiresIn: expiresIn,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return try encoder.encode(response)
  }

  private func encodeIAMResponse(accessToken: String) throws -> Data {
    let response = IAMGenerateAccessTokenResponse(
      accessToken: accessToken,
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return try encoder.encode(response)
  }

  @Test("BoundAccessToken omits raw bearer tokens and key material from descriptions")
  func boundAccessTokenRedactsDescriptions() throws {
    let pki = try TestX509PKI.shared()
    let expiration = Date(timeIntervalSince1970: 4_000_000_000)
    let boundWithTLS = BoundAccessToken(
      accessToken: AccessToken(
        token: "super-secret-sts-bearer-token-999",
        expirationDate: expiration
      ),
      tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
    )
    let boundWithoutTLS = BoundAccessToken(
      accessToken: AccessToken(
        token: "another-secret-sts-bearer-token",
        expirationDate: nil
      ),
      tlsConfiguration: nil
    )

    #expect(boundWithTLS.expirationDate == expiration)
    #expect(boundWithoutTLS.expirationDate == nil)

    for output in [String(describing: boundWithTLS), String(reflecting: boundWithTLS)] {
      #expect(output.contains("BoundAccessToken("))
      #expect(output.contains("hasTLSConfiguration: true"))
      #expect(!output.contains("super-secret-sts-bearer-token-999"))
      #expect(!output.contains("TLSConfiguration("))
      #expect(!output.contains("privateKey"))
      #expect(!output.contains("certificateChain"))
    }
    for output in [String(describing: boundWithoutTLS), String(reflecting: boundWithoutTLS)] {
      #expect(output.contains("hasTLSConfiguration: false"))
      #expect(!output.contains("another-secret-sts-bearer-token"))
    }
  }

  @Test("AuthHTTPClient.RequestOptions omits TLS material from descriptions")
  func requestOptionsRedactsTLSConfigurationInDescriptions() throws {
    let pki = try TestX509PKI.shared()
    let optionsWithTLS = AuthHTTPClient.RequestOptions(
      timeout: .seconds(5),
      tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1),
      validateResponseHeaders: { _ in }
    )
    let defaultOptions = AuthHTTPClient.RequestOptions()

    for output in [String(describing: optionsWithTLS), String(reflecting: optionsWithTLS)] {
      #expect(output.contains("AuthHTTPClient.RequestOptions("))
      #expect(output.contains("hasTLSConfiguration: true"))
      #expect(output.contains("hasResponseHeaderValidator: true"))
      #expect(!output.contains("TLSConfiguration("))
      #expect(!output.contains("privateKey"))
      #expect(!output.contains("certificateChain"))
    }
    for output in [String(describing: defaultOptions), String(reflecting: defaultOptions)] {
      #expect(output.contains("hasTLSConfiguration: false"))
      #expect(output.contains("hasResponseHeaderValidator: false"))
    }
  }

  @Test("Completes real NIOSSL mTLS STS handshake and verifies presented peer certificate")
  func loopbackMTLSSTSHandshakeSucceeds() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "live-loopback-mtls-token")

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { request in
        guard request.method == .POST, request.uri == "/v1/token" else {
          return LoopbackHTTPResponse(status: .notFound)
        }
        return LoopbackHTTPResponse(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: stsData
        )
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let subjectToken = #"["\#(pki.leaf1.base64DER)"]"#
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: subjectToken,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let headers = try await creds.headers()
      #expect(headers["Authorization"] == "Bearer live-loopback-mtls-token")

      let requests = server.requests
      #expect(requests.count == 1)
      let stsRequest = try #require(requests.first)
      #expect(stsRequest.peerCertificateDER == pki.leaf1.derData)
      let params = self.parseFormBody(stsRequest.body)
      #expect(params["subject_token_type"] == Self.mtlsSubjectTokenType.rawValue)
      #expect(params["subject_token"] == subjectToken)
    }
  }

  @Test("Fails real NIOSSL mTLS handshake cleanly when client certificate is untrusted")
  func loopbackMTLSHandshakeRejectsUntrustedClientCert() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "should-never-be-issued")

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        LoopbackHTTPResponse(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: stsData
        )
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(pki.untrustedLeaf.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.untrustedLeaf)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let error = await #expect(throws: CredentialsError.self) {
        _ = try await creds.headers()
      }
      guard case .cannotFetchToken = error else {
        Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error))")
        return
      }
      #expect(error?.errorDisposition == .retryable)
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Fails fast without 10s pool retry stall when server certificate is untrusted")
  func loopbackMTLSFailsFastOnUntrustedServerCert() async throws {
    let serverPKI = try TestX509PKI.shared()
    let clientPKI = try TestX509PKI.generate()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: serverPKI.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        LoopbackHTTPResponse(status: .ok)
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      // Client trusts clientPKI.rootCA, not serverPKI.rootCA, causing a connection-establishment
      // TLS handshake failure. With retryConnectionEstablishment = false, this must fail promptly.
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(clientPKI.leaf1.base64DER)"]"#,
        tlsConfiguration: clientPKI.makeClientTLSConfiguration(for: clientPKI.leaf1)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let start = ContinuousClock.now
      let error = await #expect(throws: CredentialsError.self) {
        _ = try await creds.headers()
      }
      let elapsed = start.duration(to: .now)
      guard case .cannotFetchToken = error else {
        Issue.record("Expected CredentialsError.cannotFetchToken, got \(String(describing: error))")
        return
      }
      #expect(error?.errorDisposition == .retryable)
      #expect(elapsed < .seconds(4))
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Enforces short per-request timeout on ephemeral mTLS client without shutdown stall")
  func loopbackMTLSEnforcesShortTimeoutPromptly() async throws {
    let pki = try TestX509PKI.shared()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        LoopbackHTTPResponse(holdOpen: true)
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let client = AuthHTTPClient()
      let start = ContinuousClock.now
      let error = await #expect(throws: AuthHTTPError.self) {
        let _: TokenResponse = try await client.postData(
          url: tokenURL,
          bodyData: Data("grant_type=test".utf8),
          contentType: "application/x-www-form-urlencoded",
          options: .init(
            timeout: .milliseconds(100),
            tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
          )
        )
      }
      #expect(error?.isRetryable == true)
      #expect(error?.statusCode == nil)
      #expect(start.duration(to: .now) < .seconds(4))
    }
  }

  @Test(
    "Fails fast with timedOut URLError on zero or negative timeout without contacting server",
    arguments: [Duration.zero, Duration.seconds(-1)]
  )
  func loopbackMTLSFailsFastOnNonPositiveTimeout(timeout: Duration) async throws {
    let pki = try TestX509PKI.shared()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        LoopbackHTTPResponse(status: .ok)
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let client = AuthHTTPClient()
      let error = await #expect(throws: AuthHTTPError.self) {
        let _: TokenResponse = try await client.postData(
          url: tokenURL,
          bodyData: Data("grant_type=test".utf8),
          contentType: "application/x-www-form-urlencoded",
          options: .init(
            timeout: timeout,
            tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
          )
        )
      }
      guard case let .transportError(urlError) = error else {
        Issue.record("Expected AuthHTTPError.transportError, got \(String(describing: error))")
        return
      }
      #expect(urlError.code == .timedOut)
      #expect(error?.isRetryable == true)
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Pre-cancelled Task fails immediately with CancellationError without contacting server")
  func loopbackMTLSPreCancelledTaskDoesNotContactServer() async throws {
    let pki = try TestX509PKI.shared()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        LoopbackHTTPResponse(status: .ok)
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let client = AuthHTTPClient()
      let tlsConfig = pki.makeClientTLSConfiguration(for: pki.leaf1)
      let task = Task {
        try? await Task.sleep(for: .seconds(5))
        #expect(Task.isCancelled)
        let _: TokenResponse = try await client.postData(
          url: tokenURL,
          bodyData: Data("grant_type=test".utf8),
          contentType: "application/x-www-form-urlencoded",
          options: .init(
            timeout: .seconds(5),
            tlsConfiguration: tlsConfig
          )
        )
      }
      task.cancel()

      await #expect(throws: CancellationError.self) {
        try await task.value
      }
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Rejects non-HTTPS URL with TLSConfiguration permanently without contacting server")
  func loopbackMTLSRejectsNonHTTPSURLWithoutContactingServer() async throws {
    let pki = try TestX509PKI.shared()

    try await LoopbackHTTPServer.withServer(
      handler: { _ in
        LoopbackHTTPResponse(status: .ok)
      }
    ) { server in
      let plaintextURL = try #require(URL(string: server.url("/v1/token")))
      #expect(plaintextURL.scheme == "http")
      let client = AuthHTTPClient()
      let error = await #expect(throws: AuthHTTPError.self) {
        let _: TokenResponse = try await client.postData(
          url: plaintextURL,
          bodyData: Data("grant_type=test".utf8),
          contentType: "application/x-www-form-urlencoded",
          options: .init(
            timeout: .seconds(5),
            tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
          )
        )
      }
      guard case let .transportError(urlError) = error else {
        Issue.record("Expected AuthHTTPError.transportError, got \(String(describing: error))")
        return
      }
      #expect(urlError.code == .unsupportedURL)
      #expect(error?.errorDisposition == .permanent)
      #expect(error?.isRetryable == false)
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Retries transient HTTP 503 failure over real loopback mTLS and recovers cleanly")
  func loopbackMTLSRetriesTransientServerFailure() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "recovered-mtls-token")
    let counter = CallCounter()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        let attempt = counter.increment()
        if attempt == 1 {
          return LoopbackHTTPResponse(status: .serviceUnavailable)
        }
        return LoopbackHTTPResponse(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: stsData
        )
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 2,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let headers = try await creds.headers()
      #expect(headers["Authorization"] == "Bearer recovered-mtls-token")
      #expect(server.requests.count == 2)
      #expect(server.requests[0].peerCertificateDER == pki.leaf1.derData)
      #expect(server.requests[1].peerCertificateDER == pki.leaf1.derData)
    }
  }

  @Test("Completes real NIOSSL mTLS handshake for both STS and chained IAM impersonation")
  func loopbackMTLSChainedImpersonationSucceeds() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "loopback-mtls-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "loopback-mtls-iam-token")
    let iamPath =
      "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { request in
        switch request.uri {
        case "/v1/token":
          return LoopbackHTTPResponse(
            status: .ok,
            headers: HTTPHeaders([("Content-Type", "application/json")]),
            body: stsData
          )
        case iamPath:
          return LoopbackHTTPResponse(
            status: .ok,
            headers: HTTPHeaders([("Content-Type", "application/json")]),
            body: iamData
          )
        default:
          return LoopbackHTTPResponse(status: .notFound)
        }
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let iamURL = try #require(URL(string: server.url(iamPath)))
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        quotaProjectID: "loopback-quota",
        serviceAccountImpersonation: .init(target: .url(iamURL)),
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let headers = try await creds.headers()
      #expect(headers["Authorization"] == "Bearer loopback-mtls-iam-token")
      #expect(headers["x-goog-user-project"] == "loopback-quota")

      let requests = server.requests
      #expect(requests.count == 2)
      #expect(requests[0].uri == "/v1/token")
      #expect(requests[0].peerCertificateDER == pki.leaf1.derData)
      #expect(self.parseFormBody(requests[0].body)["scope"] == ExternalAccountCredentials.iamScope)

      #expect(requests[1].uri == iamPath)
      #expect(requests[1].peerCertificateDER == pki.leaf1.derData)
      #expect(requests[1].headers["Authorization"] == ["Bearer loopback-mtls-sts-token"])
      #expect(requests[1].headers["x-goog-user-project"].isEmpty)
    }
  }

  @Test(
    "Presents the STS-bound client certificate on IAM refreshes even after provider cert rotation"
  )
  func loopbackMTLSChainedImpersonationPreservesBoundCertAcrossRotation() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "leaf1-bound-sts-token")
    let firstIAMData = try encodeIAMResponse(accessToken: "impersonated-token-1")
    let secondIAMData = try encodeIAMResponse(accessToken: "impersonated-token-2")
    let iamPath =
      "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
    let iamCounter = CallCounter()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { request in
        switch request.uri {
        case "/v1/token":
          return LoopbackHTTPResponse(
            status: .ok,
            headers: HTTPHeaders([("Content-Type", "application/json")]),
            body: stsData
          )
        case iamPath:
          // Enforce certificate-bound STS token verification like iamcredentials.mtls.googleapis.com:
          // reject with HTTP 401 if the peer certificate does not match leaf1.
          guard request.headers["Authorization"] == ["Bearer leaf1-bound-sts-token"],
            request.peerCertificateDER == pki.leaf1.derData
          else {
            return LoopbackHTTPResponse(status: .unauthorized)
          }
          let attempt = iamCounter.increment()
          return LoopbackHTTPResponse(
            status: .ok,
            headers: HTTPHeaders([("Content-Type", "application/json")]),
            body: attempt == 1 ? firstIAMData : secondIAMData
          )
        default:
          return LoopbackHTTPResponse(status: .notFound)
        }
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let iamURL = try #require(URL(string: server.url(iamPath)))
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        serviceAccountImpersonation: .init(target: .url(iamURL)),
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let initialHeaders = try await creds.headers()
      #expect(initialHeaders["Authorization"] == "Bearer impersonated-token-1")

      // Rotate the provider certificate while stsCache still holds leaf1-bound-sts-token.
      provider.update(
        subjectToken: #"["\#(pki.leaf2.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf2)
      )

      // Trigger a fresh IAM impersonation token fetch reusing the cached leaf1-bound STS token.
      let impersonatedProvider = try #require(creds.impersonatedTokenProvider)
      let refreshedToken = try await impersonatedProvider.fetchToken()
      #expect(refreshedToken.token == "impersonated-token-2")

      let requests = server.requests
      #expect(requests.count == 3)
      #expect(requests[0].uri == "/v1/token")
      #expect(requests[0].peerCertificateDER == pki.leaf1.derData)
      #expect(requests[1].uri == iamPath)
      #expect(requests[1].peerCertificateDER == pki.leaf1.derData)
      #expect(requests[2].uri == iamPath)
      #expect(requests[2].peerCertificateDER == pki.leaf1.derData)
    }
  }

  @Test(
    "Disallows HTTP redirects on the request-scoped ephemeral mTLS HTTPClient",
    arguments: [
      HTTPResponseStatus.movedPermanently,
      .found,
      .seeOther,
      .temporaryRedirect,
      .permanentRedirect,
    ]
  )
  func loopbackMTLSDisallowsRedirects(status: HTTPResponseStatus) async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "should-not-follow-redirect")
    let secretRedirectPath = "/redirected-secret-target-999"

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { request in
        if request.uri == "/v1/token" {
          return LoopbackHTTPResponse.redirect(status, to: secretRedirectPath)
        }
        return LoopbackHTTPResponse(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: stsData
        )
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
      )
      let creds = try ExternalAccountCredentials(
        subjectTokenSource: .mtls(provider),
        audience: Self.workloadAudience,
        subjectTokenType: Self.mtlsSubjectTokenType,
        tokenURL: tokenURL,
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let error = await #expect(throws: CredentialsError.self) {
        _ = try await creds.headers()
      }
      guard case .cannotFetchToken(_, let underlying) = error,
        let httpError = underlying as? AuthHTTPError,
        httpError.statusCode == status.code
      else {
        Issue.record(
          "Expected HTTP \(status.code) unsuccessfulResponse, got \(String(describing: error))"
        )
        return
      }
      #expect(httpError.isRetryable == false)
      #expect(!String(describing: httpError).contains(secretRedirectPath))
      #expect(!String(reflecting: httpError).contains(secretRedirectPath))
      #expect(server.requests.count == 1)
      #expect(server.requests.first?.uri == "/v1/token")
    }
  }

  @Test("Propagates CancellationError cleanly on in-flight ephemeral mTLS request")
  func loopbackMTLSCancelsInFlightRequestCleanly() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "recovered-after-cancel")
    let requestCounter = CallCounter()
    let firstRequestArrived = AsyncStream<Void>.makeStream()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        let attempt = requestCounter.increment()
        if attempt == 1 {
          firstRequestArrived.continuation.yield()
          return LoopbackHTTPResponse(holdOpen: true)
        }
        return LoopbackHTTPResponse(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: stsData
        )
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let provider = StubMTLSSubjectTokenProvider(
        subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
        tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
      )
      let tokenProvider = ExternalAccountTokenProvider(
        subjectTokenSource: .mtls(provider),
        tokenURL: tokenURL,
        subjectTokenType: Self.mtlsSubjectTokenType,
        audience: Self.workloadAudience,
        scopes: [ExternalAccountConfig.defaultScope],
        workforcePoolUserProject: nil,
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        )
      )

      let inFlightTask = Task {
        defer { firstRequestArrived.continuation.finish() }
        return try await tokenProvider.fetchToken()
      }
      defer { inFlightTask.cancel() }
      var iterator = firstRequestArrived.stream.makeAsyncIterator()
      let arrived: Void? = await iterator.next()
      try #require(arrived != nil)

      let cancelStart = ContinuousClock.now
      inFlightTask.cancel()

      await #expect(throws: CancellationError.self) {
        _ = try await inFlightTask.value
      }
      #expect(cancelStart.duration(to: .now) < .seconds(4))

      // Cancelling an in-flight ephemeral mTLS request (whose teardown completes asynchronously)
      // must not prevent subsequent fetches on fresh ephemeral clients from succeeding.
      let recoveredToken = try await tokenProvider.fetchToken()
      #expect(recoveredToken.accessToken.token == "recovered-after-cancel")
      #expect(server.requests.count == 2)
    }
  }

  @Test("ExternalAccountTokenProvider propagates CancellationError from MTLSSubjectTokenProvider")
  func externalAccountTokenProviderPropagatesCancellationError() async {
    let provider = ExternalAccountTokenProvider(
      subjectTokenSource: .mtls(FailingMTLSSubjectTokenProvider(errorToThrow: CancellationError())),
      tokenURL: Self.mtlsTokenURL,
      subjectTokenType: Self.mtlsSubjectTokenType,
      audience: Self.workloadAudience,
      scopes: [ExternalAccountConfig.defaultScope],
      workforcePoolUserProject: nil
    )
    await #expect(throws: CancellationError.self) {
      _ = try await provider.fetchToken()
    }
  }

  @Test("ExternalAccountTokenProvider wraps MTLSSubjectTokenProvider errors in cannotFetchToken")
  func externalAccountTokenProviderWrapsSubjectTokenError() async {
    let provider = ExternalAccountTokenProvider(
      subjectTokenSource: .mtls(
        FailingMTLSSubjectTokenProvider(
          errorToThrow: SyntheticMTLSProviderError()
        )
      ),
      tokenURL: Self.mtlsTokenURL,
      subjectTokenType: Self.mtlsSubjectTokenType,
      audience: Self.workloadAudience,
      scopes: [ExternalAccountConfig.defaultScope],
      workforcePoolUserProject: nil
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.fetchToken()
    }
    guard case let .cannotFetchToken(_, underlying) = error,
      underlying is SyntheticMTLSProviderError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping SyntheticMTLSProviderError, got \(String(describing: error))"
      )
      return
    }
  }

  @Test(
    "ImpersonatedTokenProvider propagates CancellationError from headersWithTLSConfiguration()"
  )
  func impersonatedTokenProviderPropagatesCancellationError() async throws {
    let provider = ImpersonatedTokenProvider(
      sourceCredentials: FailingMTLSCredentialsProvider(errorToThrow: CancellationError()),
      endpoint: try .fixed(Self.mtlsImpersonationURL.absoluteString, settingName: "impersonation"),
      universeDomainOverride: nil,
      scopes: [ExternalAccountConfig.defaultScope],
      delegates: [],
      lifetime: try WKTDuration(seconds: 3600),
      retryConfiguration: .defaultConfiguration,
      httpClient: AuthHTTPClient()
    )
    await #expect(throws: CancellationError.self) {
      _ = try await provider.fetchToken()
    }
  }

  @Test("ImpersonatedTokenProvider wraps headersWithTLSConfiguration() errors in cannotFetchToken")
  func impersonatedTokenProviderWrapsSourceCredentialsError() async throws {
    let provider = ImpersonatedTokenProvider(
      sourceCredentials: FailingMTLSCredentialsProvider(errorToThrow: SyntheticMTLSProviderError()),
      endpoint: try .fixed(Self.mtlsImpersonationURL.absoluteString, settingName: "impersonation"),
      universeDomainOverride: nil,
      scopes: [ExternalAccountConfig.defaultScope],
      delegates: [],
      lifetime: try WKTDuration(seconds: 3600),
      retryConfiguration: .defaultConfiguration,
      httpClient: AuthHTTPClient()
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.fetchToken()
    }
    guard case let .cannotFetchToken(_, underlying) = error,
      underlying is SyntheticMTLSProviderError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping SyntheticMTLSProviderError, got \(String(describing: error))"
      )
      return
    }
  }

  @Test("Forwards bound TLSConfiguration when ImpersonatedCredentials wraps direct mTLS creds")
  func forwardsBoundTLSConfigurationForNestedImpersonatedCredentials() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "nested-direct-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "nested-impersonated-token")

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(try self.leafDER(from: tlsConfig) == pki.leaf1.derData)
        #expect(tlsConfig.privateKey != nil)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.url == Self.mtlsImpersonationURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(try self.leafDER(from: tlsConfig) == pki.leaf1.derData)
        #expect(tlsConfig.privateKey != nil)
        #expect(request.headers["Authorization"] == ["Bearer nested-direct-sts-token"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let provider = StubMTLSSubjectTokenProvider(
      subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
      tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
    )
    let directExternalCreds = try ExternalAccountCredentials(
      subjectTokenSource: .mtls(provider),
      audience: Self.workloadAudience,
      subjectTokenType: Self.mtlsSubjectTokenType,
      tokenURL: Self.mtlsTokenURL,
      environment: [:],
      httpClient: httpClient
    )
    let nestedImpersonated = try ImpersonatedCredentials(
      sourceCredentials: directExternalCreds,
      impersonationURLString: Self.mtlsImpersonationURL.absoluteString,
      quotaProjectID: "nested-quota",
      httpClient: httpClient
    )

    let headers = try await nestedImpersonated.headers()
    #expect(headers["Authorization"] == "Bearer nested-impersonated-token")
    #expect(headers["x-goog-user-project"] == "nested-quota")
  }

  @Test("Already-impersonated ExternalAccountCredentials returns nil TLSConfiguration")
  func alreadyImpersonatedExternalAccountReturnsNilTLSConfiguration() async throws {
    let pki = try TestX509PKI.shared()
    let stsData = try encodeSTSResponse(accessToken: "nested-direct-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "nested-impersonated-token")

    let innerMock = MockHTTPClient([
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
    let provider = StubMTLSSubjectTokenProvider(
      subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
      tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
    )
    let alreadyImpersonated = try ExternalAccountCredentials(
      subjectTokenSource: .mtls(provider),
      audience: Self.workloadAudience,
      subjectTokenType: Self.mtlsSubjectTokenType,
      tokenURL: Self.mtlsTokenURL,
      serviceAccountImpersonation: .init(target: .url(Self.mtlsImpersonationURL)),
      environment: [:],
      httpClient: AuthHTTPClient(mock: innerMock)
    )
    let material = try await alreadyImpersonated.headersWithTLSConfiguration()
    #expect(material.headers["Authorization"] == "Bearer nested-impersonated-token")
    #expect(material.tlsConfiguration == nil)
  }
}
