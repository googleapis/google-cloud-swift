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

private struct FailingMTLSCredentialsProvider: MTLSCredentialsProvider {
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

  @Test(
    "TokenTLSBindingStore retains two most recent bindings, refreshes recency, and matches certs")
  func tokenTLSBindingStoreRetainsMostRecentTwoBindings() throws {
    let pki = try TestX509PKI.generate()
    let store = TokenTLSBindingStore()

    let tls1 = pki.makeClientTLSConfiguration(for: pki.leaf1)
    let tls2 = pki.makeClientTLSConfiguration(for: pki.leaf2)
    let tls3 = pki.makeClientTLSConfiguration(for: pki.untrustedLeaf)

    store.record(token: "token-1", tlsConfiguration: tls1)
    store.record(token: "token-2", tlsConfiguration: tls2)
    #expect(try leafDER(from: store.tlsConfiguration(for: "token-1")) == pki.leaf1.derData)
    #expect(try leafDER(from: store.tlsConfiguration(for: "token-2")) == pki.leaf2.derData)

    // Re-recording token-1 updates its bound certificate and refreshes its recency ahead of token-2.
    store.record(token: "token-1", tlsConfiguration: tls2)
    #expect(try leafDER(from: store.tlsConfiguration(for: "token-1")) == pki.leaf2.derData)

    // Recording token-3 evicts the oldest entry (token-2), retaining token-1 and token-3.
    store.record(token: "token-3", tlsConfiguration: tls3)
    #expect(store.tlsConfiguration(for: "token-2") == nil)
    #expect(try leafDER(from: store.tlsConfiguration(for: "token-1")) == pki.leaf2.derData)
    #expect(try leafDER(from: store.tlsConfiguration(for: "token-3")) == pki.untrustedLeaf.derData)
  }

  @Test("TokenTLSBindingStore omits raw bearer tokens and key material from descriptions")
  func tokenTLSBindingStoreRedactsDescriptions() throws {
    let pki = try TestX509PKI.generate()
    let store = TokenTLSBindingStore()
    store.record(
      token: "super-secret-sts-bearer-token-999",
      tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
    )

    for output in [String(describing: store), String(reflecting: store)] {
      #expect(output == "TokenTLSBindingStore")
      #expect(!output.contains("super-secret-sts-bearer-token-999"))
    }
  }

  @Test("Missing TLS binding for mTLS credential throws retryable error instead of downgrading")
  func missingTLSBindingThrowsRetryableErrorWithoutDowngrading() async throws {
    let pki = try TestX509PKI.generate()
    let stsData = try encodeSTSResponse(accessToken: "bound-sts-token")
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let provider = StubMTLSSubjectTokenProvider(
      subjectToken: #"["\#(pki.leaf1.base64DER)"]"#,
      tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
    )
    let creds = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: provider),
      audience: Self.workloadAudience,
      subjectTokenType: Self.mtlsSubjectTokenType,
      tokenURL: Self.mtlsTokenURL,
      environment: [:],
      httpClient: AuthHTTPClient(mock: mock)
    )

    // Populate the cache and record the binding for "bound-sts-token".
    let initial = try await creds.headersWithTLSConfiguration()
    #expect(initial.headers["Authorization"] == "Bearer bound-sts-token")
    #expect(try leafDER(from: initial.tlsConfiguration) == pki.leaf1.derData)

    // Evict "bound-sts-token" from the 2-slot binding store.
    let store = try #require(creds.tlsBindingStore)
    store.record(token: "other-1", tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf2))
    store.record(token: "other-2", tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf2))

    // Plain headers() remains unaffected because it does not consume a TLS binding.
    let plainHeaders = try await creds.headers()
    #expect(plainHeaders["Authorization"] == "Bearer bound-sts-token")

    // headersWithTLSConfiguration() must fail retryably rather than downgrading to nil TLS.
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headersWithTLSConfiguration()
    }
    guard case let .cannotFetchToken(_, underlying) = error,
      let bindingError = underlying as? TokenTLSBindingError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping TokenTLSBindingError, got \(String(describing: error))"
      )
      return
    }
    #expect(bindingError == .missingBinding)
    #expect(bindingError.errorDisposition == .retryable)
    #expect(error?.errorDisposition == .retryable)
    #expect(!bindingError.description.isEmpty)
    #expect(bindingError.debugDescription.contains(bindingError.description))
  }

  @Test("Completes real NIOSSL mTLS STS handshake and verifies presented peer certificate")
  func loopbackMTLSSTSHandshakeSucceeds() async throws {
    let pki = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
    let pki = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Fails fast without 10s pool retry stall when server certificate is untrusted")
  func loopbackMTLSFailsFastOnUntrustedServerCert() async throws {
    let serverPKI = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
      #expect(elapsed < .seconds(4))
      #expect(server.requests.isEmpty)
    }
  }

  @Test("Enforces short per-request timeout on ephemeral mTLS client without shutdown stall")
  func loopbackMTLSEnforcesShortTimeoutPromptly() async throws {
    let pki = try TestX509PKI.generate()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        LoopbackHTTPResponse(holdOpen: true)
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let client = AuthHTTPClient()
      let start = ContinuousClock.now
      await #expect(throws: AuthHTTPError.self) {
        let _: TokenResponse = try await client.postData(
          url: tokenURL,
          bodyData: Data("grant_type=test".utf8),
          contentType: "application/x-www-form-urlencoded",
          timeout: .milliseconds(100),
          tlsConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
        )
      }
      #expect(start.duration(to: .now) < .seconds(4))
    }
  }

  @Test("Retries transient HTTP 503 failure over real loopback mTLS and recovers cleanly")
  func loopbackMTLSRetriesTransientServerFailure() async throws {
    let pki = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
    let pki = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
    let pki = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
    let pki = try TestX509PKI.generate()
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
        credentialSource: .programmatic(subjectTokenProvider: provider),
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
      #expect(!String(describing: httpError).contains(secretRedirectPath))
      #expect(server.requests.count == 1)
      #expect(server.requests.first?.uri == "/v1/token")
    }
  }

  @Test("Propagates CancellationError cleanly on in-flight ephemeral mTLS request")
  func loopbackMTLSCancelsInFlightRequestCleanly() async throws {
    let pki = try TestX509PKI.generate()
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
        subjectTokenProvider: provider,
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

      // Ephemeral client must have shut down cleanly and a subsequent fetch must succeed.
      let recoveredToken = try await tokenProvider.fetchToken()
      #expect(recoveredToken.token == "recovered-after-cancel")
      #expect(server.requests.count == 2)
    }
  }

  @Test("Propagates CancellationError unwrapped and wraps provider errors in cannotFetchToken")
  func propagatesProviderErrorsAndCancellationError() async throws {
    // 1. MTLSSubjectTokenProvider throwing CancellationError propagates unwrapped.
    let cancelSubjectProvider = ExternalAccountTokenProvider(
      subjectTokenProvider: FailingMTLSSubjectTokenProvider(errorToThrow: CancellationError()),
      tokenURL: Self.mtlsTokenURL,
      subjectTokenType: Self.mtlsSubjectTokenType,
      audience: Self.workloadAudience,
      scopes: [ExternalAccountConfig.defaultScope],
      workforcePoolUserProject: nil
    )
    await #expect(throws: CancellationError.self) {
      _ = try await cancelSubjectProvider.fetchToken()
    }

    // 2. MTLSSubjectTokenProvider throwing a generic error wraps in CredentialsError.cannotFetchToken.
    let failingSubjectProvider = ExternalAccountTokenProvider(
      subjectTokenProvider: FailingMTLSSubjectTokenProvider(
        errorToThrow: SyntheticMTLSProviderError()
      ),
      tokenURL: Self.mtlsTokenURL,
      subjectTokenType: Self.mtlsSubjectTokenType,
      audience: Self.workloadAudience,
      scopes: [ExternalAccountConfig.defaultScope],
      workforcePoolUserProject: nil
    )
    let subjectError = await #expect(throws: CredentialsError.self) {
      _ = try await failingSubjectProvider.fetchToken()
    }
    guard case let .cannotFetchToken(_, subjectUnderlying) = subjectError,
      subjectUnderlying is SyntheticMTLSProviderError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping SyntheticMTLSProviderError, got \(String(describing: subjectError))"
      )
      return
    }

    // 3. MTLSCredentialsProvider throwing CancellationError propagates unwrapped from ImpersonatedTokenProvider.
    let cancelImpersonation = ImpersonatedTokenProvider(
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
      _ = try await cancelImpersonation.fetchToken()
    }

    // 4. MTLSCredentialsProvider throwing a generic error wraps in CredentialsError.cannotFetchToken.
    let failingImpersonation = ImpersonatedTokenProvider(
      sourceCredentials: FailingMTLSCredentialsProvider(errorToThrow: SyntheticMTLSProviderError()),
      endpoint: try .fixed(Self.mtlsImpersonationURL.absoluteString, settingName: "impersonation"),
      universeDomainOverride: nil,
      scopes: [ExternalAccountConfig.defaultScope],
      delegates: [],
      lifetime: try WKTDuration(seconds: 3600),
      retryConfiguration: .defaultConfiguration,
      httpClient: AuthHTTPClient()
    )
    let impError = await #expect(throws: CredentialsError.self) {
      _ = try await failingImpersonation.fetchToken()
    }
    guard case let .cannotFetchToken(_, impUnderlying) = impError,
      impUnderlying is SyntheticMTLSProviderError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping SyntheticMTLSProviderError, got \(String(describing: impError))"
      )
      return
    }
  }

  @Test("Forwards bound TLSConfiguration when ImpersonatedCredentials wraps direct mTLS creds")
  func forwardsBoundTLSConfigurationForNestedImpersonatedCredentials() async throws {
    let pki = try TestX509PKI.generate()
    let stsData = try encodeSTSResponse(accessToken: "nested-direct-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "nested-impersonated-token")

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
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
      credentialSource: .programmatic(subjectTokenProvider: provider),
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
    let pki = try TestX509PKI.generate()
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
      credentialSource: .programmatic(subjectTokenProvider: provider),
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
