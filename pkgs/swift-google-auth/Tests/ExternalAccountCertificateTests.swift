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

  private func collectBody(_ body: HTTPClientRequest.Body?) async throws -> Data {
    guard let body else { return Data() }
    var result = Data()
    for try await buffer in body {
      result.append(contentsOf: buffer.readableBytesView)
    }
    return result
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

  private func leafDER(from tlsConfig: TLSConfiguration) throws -> Data {
    guard case let .certificate(cert) = tlsConfig.certificateChain.first else {
      throw CredentialsError.parseError("Missing NIOSSLCertificate in TLSConfiguration")
    }
    return try Data(cert.toDERBytes())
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

  @Test("Attaches mTLS TLSConfiguration on STS request and sends explicit mTLS tokenURL verbatim")
  func sendsMTLSTLSConfigurationWithExplicitTokenURL() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let trustURL = try workspace.writeFile("trust.pem", content: pki.intermediateCA.certificatePEM)
    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "mock-mtls-token")

    let explicitMock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(tlsConfig.privateKey != nil)

        let body = try await self.collectBody(request.body)
        let params = CertificateSubjectTokenProviderTests.parseFormBody(body)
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
  }

  @Test(
    "Uses default sts.<universeDomain> endpoint when tokenURL is omitted for certificate source")
  func usesDefaultSTSEndpointWhenTokenURLOmitted() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "mock-mtls-token")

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
    let certSource = ExternalAccountConfig.CertificateCredentialSource(
      configurationSource: .file(configURL.path)
    )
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
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "mock-mtls-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "mock-mtls-impersonated-token")

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(tlsConfig.privateKey != nil)
        let params = CertificateSubjectTokenProviderTests.parseFormBody(
          try await self.collectBody(request.body))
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
    let pki = try TestX509PKI.shared()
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
    _ = try workspace.writeWorkloadConfig(
      for: pki.leaf1,
      relativePath: "delayed_certificate_config.json"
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

  @Test("Resolves defaultConfiguration certificate source end-to-end via ADC and overrides")
  func resolvesCertificateExternalAccountViaADC() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certConfigURL = try workspace.writeWorkloadConfig(
      for: pki.leaf1,
      relativePath: "custom/certificate_config.json"
    )

    let adcJSON = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:mtls",
        "token_url": "https://sts.mtls.googleapis.com/v1/token",
        "quota_project_id": "json-cert-quota",
        "universe_domain": "json-universe.goog",
        "credential_source": {
          "certificate": {
            "use_default_certificate_config": true
          }
        }
      }
      """
    let adcFile = try workspace.writeFile("adc.json", content: adcJSON)

    let provider = try ADC.resolve(
      quotaProjectID: "override-cert-quota",
      universeDomain: "override-universe.goog",
      scopes: ["https://www.googleapis.com/auth/devstorage.read_only"],
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": adcFile.path,
        "GOOGLE_API_CERTIFICATE_CONFIG": certConfigURL.path,
      ]
    )
    let externalCreds = try #require(provider as? ExternalAccountCredentials)
    #expect(externalCreds.subjectTokenType == .mtls)
    #expect(externalCreds.quotaProjectID == "override-cert-quota")
    #expect(try await externalCreds.universeDomain().rawValue == "override-universe.goog")
    #expect(externalCreds.scopes == ["https://www.googleapis.com/auth/devstorage.read_only"])

    let certProvider = try #require(
      externalCreds.subjectTokenProvider as? CertificateSubjectTokenProvider
    )
    #expect(certProvider.configPath == certConfigURL.path)
    #expect(try await certProvider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  enum CertificateDiscoveryPrecedenceCase: String, Sendable, CaseIterable {
    case explicitFile
    case googleAPICertificateConfigEnv
    case cloudSDKConfigEnv
    case wellKnownHome
  }

  @Test(
    "Resolves certificate_config.json using explicit file, env var, CLOUDSDK_CONFIG, and HOME",
    arguments: CertificateDiscoveryPrecedenceCase.allCases
  )
  func resolvesCertificateConfigurationPrecedence(
    precedence: CertificateDiscoveryPrecedenceCase
  ) async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let leaf1Cert = try workspace.writeFile("leaf1.pem", content: pki.leaf1.certificatePEM)
    let leaf1Key = try workspace.writeFile("leaf1.key", content: pki.leaf1.privateKeyPEM)
    let leaf2Cert = try workspace.writeFile("leaf2.pem", content: pki.leaf2.certificatePEM)
    let leaf2Key = try workspace.writeFile("leaf2.key", content: pki.leaf2.privateKeyPEM)

    let explicitConfig = try workspace.writeWorkloadConfig(
      relativePath: "explicit/certificate_config.json",
      certPath: leaf1Cert.path,
      keyPath: leaf1Key.path
    )
    let envConfig = try workspace.writeWorkloadConfig(
      relativePath: "env/certificate_config.json",
      certPath: leaf2Cert.path,
      keyPath: leaf2Key.path
    )
    let cloudsdkConfig = try workspace.writeWorkloadConfig(
      relativePath: "cloudsdk/certificate_config.json",
      certPath: leaf1Cert.path,
      keyPath: leaf1Key.path
    )
    #if os(Windows)
      let wellKnownConfig = try workspace.writeWorkloadConfig(
        relativePath: "home/gcloud/certificate_config.json",
        certPath: leaf2Cert.path,
        keyPath: leaf2Key.path
      )
    #else
      let wellKnownConfig = try workspace.writeWorkloadConfig(
        relativePath: "home/.config/gcloud/certificate_config.json",
        certPath: leaf2Cert.path,
        keyPath: leaf2Key.path
      )
    #endif

    let homePath = workspace.rootURL.appendingPathComponent("home").path
    let cloudsdkDir = cloudsdkConfig.deletingLastPathComponent().path

    let configSource: ExternalAccountConfig.CertificateCredentialSource.ConfigurationSource
    let env: [String: String]
    let expectedConfigPath: String
    let expectedLeafBase64DER: String
    switch precedence {
    case .explicitFile:
      configSource = .file(explicitConfig.path)
      env = [
        "GOOGLE_API_CERTIFICATE_CONFIG": envConfig.path,
        "CLOUDSDK_CONFIG": cloudsdkDir,
        "HOME": homePath,
        "APPDATA": homePath,
      ]
      expectedConfigPath = explicitConfig.path
      expectedLeafBase64DER = pki.leaf1.base64DER
    case .googleAPICertificateConfigEnv:
      configSource = .defaultConfiguration
      env = [
        "GOOGLE_API_CERTIFICATE_CONFIG": envConfig.path,
        "CLOUDSDK_CONFIG": cloudsdkDir,
        "HOME": homePath,
        "APPDATA": homePath,
      ]
      expectedConfigPath = envConfig.path
      expectedLeafBase64DER = pki.leaf2.base64DER
    case .cloudSDKConfigEnv:
      configSource = .defaultConfiguration
      env = [
        "GOOGLE_API_CERTIFICATE_CONFIG": "",
        "CLOUDSDK_CONFIG": cloudsdkDir,
        "HOME": homePath,
        "APPDATA": homePath,
      ]
      expectedConfigPath = cloudsdkConfig.path
      expectedLeafBase64DER = pki.leaf1.base64DER
    case .wellKnownHome:
      configSource = .defaultConfiguration
      env = [
        "HOME": homePath,
        "APPDATA": homePath,
      ]
      expectedConfigPath = wellKnownConfig.path
      expectedLeafBase64DER = pki.leaf2.base64DER
    }

    let creds = try ExternalAccountCredentials(
      credentialSource: .certificate(.init(configurationSource: configSource)),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      environment: env
    )
    let certProvider = try #require(
      creds.subjectTokenProvider as? CertificateSubjectTokenProvider
    )
    #expect(certProvider.configPath == expectedConfigPath)
    #expect(try await certProvider.subjectToken() == #"["\#(expectedLeafBase64DER)"]"#)
  }

  @Test(
    "Throws credentialsNotFound eagerly at initialization when default config path cannot be resolved"
  )
  func throwsCredentialsNotFoundWhenDefaultConfigPathUnresolvable() {
    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountCredentials(
        credentialSource: .certificate(.init(configurationSource: .defaultConfiguration)),
        audience: Self.workloadAudience,
        subjectTokenType: .mtls,
        tokenURL: Self.mtlsTokenURL,
        environment: [:]
      )
    }
    guard case .credentialsNotFound = error else {
      Issue.record(
        "Expected CredentialsError.credentialsNotFound, got \(String(describing: error))"
      )
      return
    }
  }

  @Test("Exchanges defaultConfiguration certificate source via GOOGLE_API_CERTIFICATE_CONFIG")
  func exchangesDefaultConfigurationViaInjectedEnvironment() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certConfigURL = try workspace.writeWorkloadConfig(
      for: pki.leaf1,
      relativePath: "env-default/certificate_config.json"
    )
    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "default-config-mtls-token")

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(tlsConfig.privateKey != nil)
        let params = CertificateSubjectTokenProviderTests.parseFormBody(
          try await self.collectBody(request.body))
        #expect(params["subject_token"] == #"["\#(pki.leaf1.base64DER)"]"#)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .certificate(.init(configurationSource: .defaultConfiguration)),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      environment: ["GOOGLE_API_CERTIFICATE_CONFIG": certConfigURL.path],
      httpClient: AuthHTTPClient(mock: mock)
    )
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer default-config-mtls-token")
  }

  @Test("Threads environment through Credentials entry points for certificate JSON configs")
  func threadsEnvironmentThroughCredentialsEntryPointsForCertificateJSON() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certConfigURL = try workspace.writeWorkloadConfig(
      for: pki.leaf1,
      relativePath: "credentials-entry/certificate_config.json"
    )
    let configJSON = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:mtls",
        "token_url": "\(Self.mtlsTokenURL.absoluteString)",
        "credential_source": {
          "certificate": {
            "use_default_certificate_config": true
          }
        }
      }
      """
    let config = try ExternalAccountConfig(configurationJSON: Data(configJSON.utf8))

    let unresolvableError = #expect(throws: CredentialsError.self) {
      _ = try Credentials(configuration: .externalAccount(config), environment: [:])
    }
    guard case .credentialsNotFound = unresolvableError else {
      Issue.record(
        "Expected CredentialsError.credentialsNotFound, got \(String(describing: unresolvableError))"
      )
      return
    }

    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "credentials-entry-mtls-token"
    )
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(tlsConfig.privateKey != nil)
        let params = CertificateSubjectTokenProviderTests.parseFormBody(
          try await self.collectBody(request.body)
        )
        #expect(params["subject_token"] == #"["\#(pki.leaf1.base64DER)"]"#)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let credentials = try Credentials(
      externalAccount: config,
      environment: ["GOOGLE_API_CERTIFICATE_CONFIG": certConfigURL.path],
      httpClient: AuthHTTPClient(mock: mock)
    )
    let headers = try await credentials.headers()
    #expect(headers["Authorization"] == "Bearer credentials-entry-mtls-token")
  }

  @Test(
    "Forwards bound mTLS TLSConfiguration when ImpersonatedCredentials wraps .certificate creds")
  func forwardsBoundTLSConfigurationForNestedImpersonatedCredentialsWrappingCertificate()
    async throws
  {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "nested-cert-sts-token")
    let iamData = try encodeIAMResponse(accessToken: "nested-cert-impersonated-token")

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == Self.mtlsTokenURL.absoluteString)
        let tlsConfig = try #require(request.tlsConfiguration)
        #expect(tlsConfig.certificateChain.count == 1)
        #expect(try self.leafDER(from: tlsConfig) == pki.leaf1.derData)
        #expect(tlsConfig.privateKey != nil)
        let params = CertificateSubjectTokenProviderTests.parseFormBody(
          try await self.collectBody(request.body))
        #expect(params["subject_token"] == #"["\#(pki.leaf1.base64DER)"]"#)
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
        #expect(request.headers["Authorization"] == ["Bearer nested-cert-sts-token"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let httpClient = AuthHTTPClient(mock: mock)
    let directExternalCreds = try ExternalAccountCredentials(
      credentialSource: .certificate(.init(configurationSource: .file(configURL.path))),
      audience: Self.workloadAudience,
      subjectTokenType: .mtls,
      tokenURL: Self.mtlsTokenURL,
      environment: [:],
      httpClient: httpClient
    )
    let nestedImpersonated = try ImpersonatedCredentials(
      sourceCredentials: directExternalCreds,
      impersonationURLString: Self.mtlsImpersonationURL.absoluteString,
      quotaProjectID: "nested-cert-quota",
      httpClient: httpClient
    )

    let headers = try await nestedImpersonated.headers()
    #expect(headers["Authorization"] == "Bearer nested-cert-impersonated-token")
    #expect(headers["x-goog-user-project"] == "nested-cert-quota")
  }

  @Test(
    "Resolves nested impersonated_service_account wrapping certificate external_account via ADC")
  func resolvesNestedImpersonatedServiceAccountWrappingCertificateFromADC() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certConfigURL = try workspace.writeWorkloadConfig(
      for: pki.leaf1,
      relativePath: "nested/certificate_config.json"
    )

    let adcJSON = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "\(Self.mtlsImpersonationURL.absoluteString)",
        "source_credentials": {
          "type": "external_account",
          "audience": "\(Self.workloadAudience)",
          "subject_token_type": "urn:ietf:params:oauth:token-type:mtls",
          "token_url": "\(Self.mtlsTokenURL.absoluteString)",
          "credential_source": {
            "certificate": {
              "use_default_certificate_config": true
            }
          }
        }
      }
      """
    let adcFile = try workspace.writeFile("nested-adc.json", content: adcJSON)

    let provider = try ADC.resolve(
      quotaProjectID: "nested-adc-quota",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": adcFile.path,
        "GOOGLE_API_CERTIFICATE_CONFIG": certConfigURL.path,
      ]
    )
    let impersonated = try #require(provider as? ImpersonatedCredentials)
    #expect(impersonated.quotaProjectID == "nested-adc-quota")
    let sourceExternal = try #require(
      impersonated.provider.sourceCredentials as? ExternalAccountCredentials
    )
    #expect(sourceExternal.subjectTokenType == .mtls)
    let certProvider = try #require(
      sourceExternal.subjectTokenProvider as? CertificateSubjectTokenProvider
    )
    #expect(certProvider.configPath == certConfigURL.path)
    #expect(try await certProvider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  @Test("Completes end-to-end NIOSSL mTLS STS handshake via CertificateCredentialSource")
  func loopbackMTLSSTSHandshakeWithCertificateSource() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let trustURL = try workspace.writeFile("trust.pem", content: pki.intermediateCA.certificatePEM)
    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "live-loopback-mtls-token")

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
      let params = CertificateSubjectTokenProviderTests.parseFormBody(stsRequest.body)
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
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let stsData = try CertificateSubjectTokenProviderTests.encodeSTSResponse(
      accessToken: "leaf1-bound-sts-token")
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
