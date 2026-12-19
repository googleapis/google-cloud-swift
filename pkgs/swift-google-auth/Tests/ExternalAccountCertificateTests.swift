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
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite struct ExternalAccountCertificateTests {
  private static let workloadAudience =
    "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/x509"
  private static let mtlsTokenURL = URL(string: "https://sts.mtls.googleapis.com/v1/token")!
  private static let mtlsImpersonationURL = URL(
    string:
      "https://iamcredentials.mtls.googleapis.com/v1/projects/-/serviceAccounts/"
      + "sa@proj.iam.gserviceaccount.com:generateAccessToken"
  )!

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

  private func collectBody(_ body: HTTPClientRequest.Body?) async throws -> Data {
    guard let body else { return Data() }
    var result = Data()
    for try await buffer in body {
      result.append(contentsOf: buffer.readableBytesView)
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

  @Test("Omits process environment from certificate ExternalAccountCredentials descriptions")
  func redactsCredentialsEnvironmentInDescriptions() throws {
    let secretEnv = ["SUPER_SECRET_TOKEN": "top-secret-env-value-999"]
    let source = ExternalAccountConfig.CertificateCredentialSource(
      configurationSource: .file("/etc/certs/certificate_config.json")
    ).with {
      $0.trustChainPath = "/etc/certs/trust_chain.pem"
    }
    let creds = try ExternalAccountCredentials(
      credentialSource: .certificate(source),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      environment: secretEnv
    )

    for output in [
      String(describing: creds),
      String(reflecting: creds),
    ] {
      #expect(!output.contains("top-secret-env-value-999"))
      #expect(!output.contains("SUPER_SECRET_TOKEN"))
      #expect(output.contains("/etc/certs/certificate_config.json"))
    }
  }

  @Test("Attaches mTLS TLSConfiguration on STS request and preserves explicit vs default tokenURL")
  func sendsMTLSTLSConfigurationAndTokenURLSemantics() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let trustURL = try workspace.writeFile("trust.pem", content: pki.intermediateCA.certificatePEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)
    let stsData = try encodeSTSResponse(accessToken: "mock-mtls-token")

    // 1. Explicit mTLS tokenURL sent verbatim.
    let explicitMock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(tlsConfig.privateKey != nil)

        let body = try await self.collectBody(request.body)
        let params = self.parseFormBody(body)
        #expect(params["subject_token_type"] == "urn:ietf:params:oauth:token-type:mtls")
        #expect(
          params["subject_token"]
            == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let certSource = ExternalAccountConfig.CertificateCredentialSource(
      configurationSource: .file(configURL.path)
    ).with {
      $0.trustChainPath = trustURL.path
    }
    let explicitCreds = try ExternalAccountCredentials(
      credentialSource: .certificate(certSource),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      quotaProjectID: "mtls-quota-project",
      environment: [:],
      httpClient: AuthHTTPClient(mock: explicitMock)
    )
    let explicitHeaders = try await explicitCreds.headers()
    #expect(explicitHeaders["Authorization"] == "Bearer mock-mtls-token")
    #expect(explicitHeaders["x-goog-user-project"] == "mtls-quota-project")

    // 2. Omitted tokenURL keeps uniform non-mTLS sts.<universeDomain> default.
    let defaultURLMock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.custom-universe.example/v1/token")
        #expect(request.tlsConfiguration != nil)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])
    let defaultURLCreds = try ExternalAccountCredentials(
      credentialSource: .certificate(certSource),
      audience:
        "//iam.custom-universe.example/projects/123/locations/global/workloadIdentityPools/p/providers/x509",
      subjectTokenType: .mtls,
      tokenURL: nil,
      universeDomain: "custom-universe.example",
      environment: [:],
      httpClient: AuthHTTPClient(mock: defaultURLMock)
    )
    let defaultHeaders = try await defaultURLCreds.headers()
    #expect(defaultHeaders["Authorization"] == "Bearer mock-mtls-token")
  }

  @Test("Attaches mTLS TLSConfiguration to both STS and chained IAM impersonation requests")
  func attachesMTLSTLSConfigurationToChainedImpersonation() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

    let stsData = try encodeSTSResponse(accessToken: "mock-mtls-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "mock-mtls-impersonated-token")

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(tlsConfig.privateKey != nil)
        let params = self.parseFormBody(try await self.collectBody(request.body))
        #expect(params["scope"] == ExternalAccountCredentials.iamScope)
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
        #expect(request.headers["Authorization"] == ["Bearer mock-mtls-sts-token"])
        #expect(request.headers["x-goog-user-project"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .certificate(.init(configurationSource: .file(configURL.path))),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      quotaProjectID: "impersonated-quota",
      serviceAccountImpersonation: .init(target: .url(Self.mtlsImpersonationURL)),
      environment: [:],
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-mtls-impersonated-token")
    #expect(headers["x-goog-user-project"] == "impersonated-quota")
  }

  @Test("Latches permanent certificate errors in TokenCache across repeated headers calls")
  func latchesPermanentCertificateErrorsInTokenCache() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = workspace.rootURL.appendingPathComponent("delayed_certificate_config.json")
    let mock = MockHTTPClient([])
    let creds = try ExternalAccountCredentials(
      credentialSource: .certificate(.init(configurationSource: .file(configURL.path))),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      environment: [:],
      httpClient: AuthHTTPClient(mock: mock)
    )

    let firstError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case .cannotFetchToken(_, let firstUnderlying) = firstError,
      case .cannotLoadFile = firstUnderlying as? CredentialsError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping cannotLoadFile, got \(String(describing: firstError))"
      )
      return
    }

    // Even after creating valid cert files on disk, the cached permanent error must remain latched.
    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    _ = try workspace.writeWorkloadConfig(
      relativePath: "delayed_certificate_config.json",
      certPath: certURL.path,
      keyPath: keyURL.path
    )

    let secondError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard case .cannotFetchToken(_, let secondUnderlying) = secondError,
      case .cannotLoadFile = secondUnderlying as? CredentialsError
    else {
      Issue.record(
        "Expected cached cannotLoadFile error, got \(String(describing: secondError))"
      )
      return
    }
  }

  @Test("Resolves certificate external_account JSON through ADC with injected environment")
  func resolvesCertificateExternalAccountViaADC() throws {
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let adcJSON = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:mtls",
        "token_url": "https://sts.mtls.googleapis.com/v1/token",
        "credential_source": {
          "certificate": {
            "use_default_certificate_config": true
          }
        }
      }
      """
    let adcFile = try workspace.writeFile("adc.json", content: adcJSON)

    let provider = try ADC.resolve(
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": adcFile.path,
        "GOOGLE_API_CERTIFICATE_CONFIG": "/custom/certificate_config.json",
      ]
    )
    let externalCreds = try #require(provider as? ExternalAccountCredentials)
    #expect(externalCreds.subjectTokenType == .mtls)
    #expect(
      externalCreds.environment["GOOGLE_API_CERTIFICATE_CONFIG"]
        == "/custom/certificate_config.json"
    )
    let certProvider = try #require(
      externalCreds.subjectTokenProvider as? CertificateSubjectTokenProvider
    )
    #expect(certProvider.configurationSource == .defaultConfiguration)
  }

  @Test("Completes end-to-end NIOSSL mTLS STS handshake via CertificateCredentialSource")
  func loopbackMTLSSTSHandshakeWithCertificateSource() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let trustURL = try workspace.writeFile("trust.pem", content: pki.intermediateCA.certificatePEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)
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
      let certSource = ExternalAccountConfig.CertificateCredentialSource(
        configurationSource: .file(configURL.path)
      ).with {
        $0.trustChainPath = trustURL.path
      }
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let creds = try ExternalAccountCredentials(
        credentialSource: .certificate(certSource),
        audience: Self.workloadAudience,
        subjectTokenType: .mtls,
        tokenURL: tokenURL,
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        ),
        baseTLSConfiguration: pki.makeClientBaseTLSConfiguration()
      )

      let headers = try await creds.headers()
      #expect(headers["Authorization"] == "Bearer live-loopback-mtls-token")

      let requests = server.requests
      #expect(requests.count == 1)
      let stsRequest = try #require(requests.first)
      #expect(stsRequest.peerCertificateDER == pki.leaf1.derData)
      let params = self.parseFormBody(stsRequest.body)
      #expect(params["subject_token_type"] == "urn:ietf:params:oauth:token-type:mtls")
      #expect(
        params["subject_token"]
          == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
      )
    }
  }

  @Test(
    "Presents the STS-bound client certificate on IAM refreshes even after on-disk cert rotation"
  )
  func loopbackMTLSChainedImpersonationPreservesBoundCertAcrossOnDiskRotation() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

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
      let creds = try ExternalAccountCredentials(
        credentialSource: .certificate(.init(configurationSource: .file(configURL.path))),
        audience: Self.workloadAudience,
        subjectTokenType: .mtls,
        tokenURL: tokenURL,
        serviceAccountImpersonation: .init(target: .url(iamURL)),
        environment: [:],
        retryConfiguration: RetryConfiguration(
          maxAttempts: 1,
          initialDelay: .zero,
          multiplier: 1.0,
          maxDelay: .zero
        ),
        baseTLSConfiguration: pki.makeClientBaseTLSConfiguration()
      )

      let initialHeaders = try await creds.headers()
      #expect(initialHeaders["Authorization"] == "Bearer impersonated-token-1")

      // Rotate the workload certificate on disk while stsCache still holds leaf1-bound-sts-token.
      _ = try workspace.writeFile("leaf.pem", content: pki.leaf2.certificatePEM)
      _ = try workspace.writeFile("leaf.key", content: pki.leaf2.privateKeyPEM)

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
}
