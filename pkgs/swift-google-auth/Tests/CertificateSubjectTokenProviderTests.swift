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
import NIOHTTP1
import NIOSSL
import Testing
@testable import GoogleAuth

struct TempCertificateWorkspace {
  let rootURL: URL

  init() throws {
    self.rootURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("swift-google-auth-x509-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: rootURL)
  }

  func writeFile(_ relativePath: String, content: String) throws -> URL {
    try writeFile(relativePath, data: Data(content.utf8))
  }

  func writeFile(_ relativePath: String, data: Data) throws -> URL {
    let url = rootURL.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try data.write(to: url)
    return url
  }

  func writeWorkloadConfig(
    relativePath: String = "certificate_config.json",
    certPath: String,
    keyPath: String
  ) throws -> URL {
    let jsonObject: [String: Any] = [
      "version": 1,
      "cert_configs": [
        "workload": [
          "cert_path": certPath,
          "key_path": keyPath,
        ]
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: jsonObject)
    return try writeFile(relativePath, data: data)
  }
}

@Suite struct CertificateSubjectTokenProviderTests {
  private static let workloadAudience =
    "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/x509"
  private static let mtlsSubjectTokenType: ExternalAccountConfig.SubjectTokenType =
    "urn:ietf:params:oauth:token-type:mtls"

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

  @Test("Rejects empty file path and non-positive maxFileSize eagerly at initialization")
  func rejectsInvalidInitializationParameters() {
    let emptyPathError = #expect(throws: CredentialsError.self) {
      _ = try CertificateSubjectTokenProvider(
        configurationSource: .file(""),
        environment: [:]
      )
    }
    guard case .parseError = emptyPathError else {
      Issue.record(
        "Expected CredentialsError.parseError, got \(String(describing: emptyPathError))"
      )
      return
    }

    for invalidMaxSize in [0, -1] {
      let maxSizeError = #expect(throws: CredentialsError.self) {
        _ = try CertificateSubjectTokenProvider(
          configurationSource: .defaultConfiguration,
          environment: [:],
          maxFileSize: invalidMaxSize
        )
      }
      guard case .parseError = maxSizeError else {
        Issue.record(
          "Expected CredentialsError.parseError, got \(String(describing: maxSizeError))"
        )
        return
      }
    }
  }

  @Test("Resolves certificate_config.json using explicit file, env var, CLOUDSDK_CONFIG, and HOME")
  func resolvesConfigurationPathPrecedence() async throws {
    let pki = try TestX509PKI.generate()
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
    _ = try workspace.writeWorkloadConfig(
      relativePath: "home/.config/gcloud/certificate_config.json",
      certPath: leaf2Cert.path,
      keyPath: leaf2Key.path
    )
    _ = try workspace.writeWorkloadConfig(
      relativePath: "home/gcloud/certificate_config.json",
      certPath: leaf2Cert.path,
      keyPath: leaf2Key.path
    )

    let homePath = workspace.rootURL.appendingPathComponent("home").path
    let cloudsdkDir = cloudsdkConfig.deletingLastPathComponent().path

    // 1. Explicit .file wins over GOOGLE_API_CERTIFICATE_CONFIG, CLOUDSDK_CONFIG, and HOME.
    let explicitProvider = try CertificateSubjectTokenProvider(
      configurationSource: .file(explicitConfig.path),
      environment: [
        "GOOGLE_API_CERTIFICATE_CONFIG": envConfig.path,
        "CLOUDSDK_CONFIG": cloudsdkDir,
        "HOME": homePath,
        "APPDATA": homePath,
      ]
    )
    #expect(try await explicitProvider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)

    // 2. GOOGLE_API_CERTIFICATE_CONFIG wins over CLOUDSDK_CONFIG and HOME.
    let envProvider = try CertificateSubjectTokenProvider(
      configurationSource: .defaultConfiguration,
      environment: [
        "GOOGLE_API_CERTIFICATE_CONFIG": envConfig.path,
        "CLOUDSDK_CONFIG": cloudsdkDir,
        "HOME": homePath,
        "APPDATA": homePath,
      ]
    )
    #expect(try await envProvider.subjectToken() == #"["\#(pki.leaf2.base64DER)"]"#)

    // 3. CLOUDSDK_CONFIG wins over HOME when GOOGLE_API_CERTIFICATE_CONFIG is unset/empty.
    let cloudsdkProvider = try CertificateSubjectTokenProvider(
      configurationSource: .defaultConfiguration,
      environment: [
        "GOOGLE_API_CERTIFICATE_CONFIG": "",
        "CLOUDSDK_CONFIG": cloudsdkDir,
        "HOME": homePath,
        "APPDATA": homePath,
      ]
    )
    #expect(try await cloudsdkProvider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)

    // 4. Well-known HOME/.config/gcloud/certificate_config.json when env vars absent.
    let homeProvider = try CertificateSubjectTokenProvider(
      configurationSource: .defaultConfiguration,
      environment: [
        "HOME": homePath,
        "APPDATA": homePath,
      ]
    )
    #expect(try await homeProvider.subjectToken() == #"["\#(pki.leaf2.base64DER)"]"#)
  }

  @Test("Expands leading tilde in config, cert, key, and trust chain paths against injected HOME")
  func expandsLeadingTildePaths() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    _ = try workspace.writeFile("certs/leaf.pem", content: pki.leaf1.certificatePEM)
    _ = try workspace.writeFile("certs/leaf.key", content: pki.leaf1.privateKeyPEM)
    _ = try workspace.writeFile("certs/trust.pem", content: pki.intermediateCA.certificatePEM)
    _ = try workspace.writeWorkloadConfig(
      relativePath: "certs/certificate_config.json",
      certPath: "~/certs/leaf.pem",
      keyPath: "~/certs/leaf.key"
    )

    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file("~/certs/certificate_config.json"),
      trustChainPath: "~/certs/trust.pem",
      environment: ["HOME": workspace.rootURL.path]
    )
    let token = try await provider.subjectToken()
    #expect(
      token == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
    )
  }

  @Test("Throws parseError when default certificate config path cannot be resolved")
  func throwsParseErrorWhenDefaultConfigPathUnresolvable() async throws {
    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .defaultConfiguration,
      environment: [:]
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Formats subject_token JSON without escaping Base64 slashes and handles trust chain cases")
  func formatsSubjectTokenJSONAndTrustChainDeduplication() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    #expect(pki.leaf1.base64DER.contains("/"))

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

    // 1. Leaf only: exact string match verifies "/" is not escaped as "\/".
    let leafOnlyProvider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      environment: [:]
    )
    let leafOnlyToken = try await leafOnlyProvider.subjectToken()
    #expect(leafOnlyToken == #"["\#(pki.leaf1.base64DER)"]"#)
    #expect(!leafOnlyToken.contains(#"\/"#))

    // 2. Intermediate only in trust_chain_path.
    let intermediateURL = try workspace.writeFile(
      "intermediate.pem",
      content: pki.intermediateCA.certificatePEM
    )
    let withIntermediate = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      trustChainPath: intermediateURL.path,
      environment: [:]
    )
    #expect(
      try await withIntermediate.subjectToken()
        == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
    )

    // 3. Leaf first in trust_chain_path is deduplicated.
    let leafFirstTrustURL = try workspace.writeFile(
      "leaf-first-trust.pem",
      content: pki.leaf1.certificatePEM + "\n" + pki.intermediateCA.certificatePEM
    )
    let leafFirstProvider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      trustChainPath: leafFirstTrustURL.path,
      environment: [:]
    )
    #expect(
      try await leafFirstProvider.subjectToken()
        == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
    )

    // 4. Empty or whitespace-only trust chain file yields leaf only.
    for (filename, content) in [("empty.pem", ""), ("whitespace.pem", " \n\t\r\n ")] {
      let emptyTrustURL = try workspace.writeFile(filename, content: content)
      let emptyTrustProvider = try CertificateSubjectTokenProvider(
        configurationSource: .file(configURL.path),
        trustChainPath: emptyTrustURL.path,
        environment: [:]
      )
      #expect(try await emptyTrustProvider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
    }

    // 5. Leaf at index >= 1 in trust_chain_path is rejected with parseError.
    let misplacedLeafTrustURL = try workspace.writeFile(
      "misplaced-leaf-trust.pem",
      content: pki.intermediateCA.certificatePEM + "\n" + pki.leaf1.certificatePEM
    )
    let misplacedProvider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      trustChainPath: misplacedLeafTrustURL.path,
      environment: [:]
    )
    let misplacedError = await #expect(throws: CredentialsError.self) {
      _ = try await misplacedProvider.subjectToken()
    }
    guard case .parseError = misplacedError else {
      Issue.record(
        "Expected CredentialsError.parseError, got \(String(describing: misplacedError))"
      )
      return
    }
  }

  @Test("Includes full PEM chain from cert_path in TLSConfiguration while using leaf for token")
  func preservesMultiCertBundleInTLSConfiguration() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let bundleURL = try workspace.writeFile(
      "bundle.pem",
      content: pki.leaf1.certificatePEM + "\n" + pki.intermediateCA.certificatePEM
    )
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let configURL = try workspace.writeWorkloadConfig(
      certPath: bundleURL.path,
      keyPath: keyURL.path
    )

    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      environment: [:]
    )
    let material = try await provider.subjectTokenWithTLSConfiguration()
    #expect(material.subjectToken == #"["\#(pki.leaf1.base64DER)"]"#)
    #expect(material.tlsConfiguration.certificateChain.count == 2)
    #expect(material.tlsConfiguration.privateKey != nil)
  }

  @Test(
    "Rejects malformed certificate_config.json schemas with parseError",
    arguments: [
      "not-valid-json",
      "{}",
      #"{"cert_configs":{}}"#,
      #"{"cert_configs":{"workload":{}}}"#,
      #"{"cert_configs":{"workload":{"cert_path":"","key_path":"/tmp/k"}}}"#,
      #"{"cert_configs":{"workload":{"cert_path":"/tmp/c","key_path":""}}}"#,
    ]
  )
  func rejectsMalformedCertificateConfigJSON(rawJSON: String) async throws {
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }
    let configURL = try workspace.writeFile("certificate_config.json", content: rawJSON)

    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      environment: [:]
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test(
    "Rejects Enterprise Certificate Proxy (ECP) configurations with notSupported",
    arguments: [
      #"{"cert_configs":{"pkcs11":{"module":"/usr/lib/libpkcs11.so"}},"libs":{"ecp":"/usr/bin/ecp"}}"#,
      #"{"cert_configs":{"macos_keychain":{"issuer":"CN=CorpCA"}},"libs":{"ecp":"/usr/bin/ecp"}}"#,
      #"{"cert_configs":{"windows_store":{"issuer":"CN=CorpCA"}},"libs":{"ecp":"/usr/bin/ecp"}}"#,
      #"{"cert_configs":{"macos_keychain":{"issuer":"CN=CorpCA"}}}"#,
    ]
  )
  func rejectsEnterpriseCertificateProxyConfigs(rawJSON: String) async throws {
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }
    let configURL = try workspace.writeFile("certificate_config.json", content: rawJSON)

    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      environment: [:]
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .notSupported = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
  }

  @Test("Uses cert_configs.workload even when sibling ECP sections exist in the same config file")
  func usesWorkloadSectionWhenSiblingECPSectionExists() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let jsonObject: [String: Any] = [
      "cert_configs": [
        "macos_keychain": ["issuer": "CN=CorpCA"],
        "workload": [
          "cert_path": certURL.path,
          "key_path": keyURL.path,
        ],
      ],
      "libs": ["ecp": "/usr/bin/ecp"],
    ]
    let configURL = try workspace.writeFile(
      "certificate_config.json",
      data: try JSONSerialization.data(withJSONObject: jsonObject)
    )

    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      environment: [:]
    )
    #expect(try await provider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  @Test("Throws cannotLoadFile when config, leaf cert, private key, or trust chain is missing")
  func throwsCannotLoadFileForMissingFiles() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let missingPath = workspace.rootURL.appendingPathComponent("does-not-exist").path

    let missingCertConfig = try workspace.writeWorkloadConfig(
      relativePath: "missing-cert.json",
      certPath: missingPath,
      keyPath: keyURL.path
    )
    let missingKeyConfig = try workspace.writeWorkloadConfig(
      relativePath: "missing-key.json",
      certPath: certURL.path,
      keyPath: missingPath
    )
    let validConfig = try workspace.writeWorkloadConfig(
      relativePath: "valid.json",
      certPath: certURL.path,
      keyPath: keyURL.path
    )

    let cases: [(CertificateSubjectTokenProvider.ConfigurationSource, String?)] = [
      (.file(missingPath), nil),
      (.file(missingCertConfig.path), nil),
      (.file(missingKeyConfig.path), nil),
      (.file(validConfig.path), missingPath),
    ]

    for (configSource, trustChainPath) in cases {
      let provider = try CertificateSubjectTokenProvider(
        configurationSource: configSource,
        trustChainPath: trustChainPath,
        environment: [:]
      )
      let error = await #expect(throws: CredentialsError.self) {
        _ = try await provider.subjectToken()
      }
      guard case .cannotLoadFile = error else {
        Issue.record("Expected CredentialsError.cannotLoadFile, got \(String(describing: error))")
        return
      }
    }
  }

  @Test("Rejects oversized certificate config, cert, key, and trust chain files with parseError")
  func rejectsOversizedFiles() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let limit = 2048
    let padding = String(repeating: "\n", count: limit + 128)

    let validCertURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let validKeyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let validTrustURL = try workspace.writeFile(
      "trust.pem",
      content: pki.intermediateCA.certificatePEM
    )
    let validConfigURL = try workspace.writeWorkloadConfig(
      relativePath: "valid.json",
      certPath: validCertURL.path,
      keyPath: validKeyURL.path
    )

    let oversizedConfigData = try Data(contentsOf: validConfigURL) + Data(padding.utf8)
    let oversizedConfigURL = try workspace.writeFile(
      "oversized-config.json",
      data: oversizedConfigData
    )
    let oversizedCertURL = try workspace.writeFile(
      "oversized-leaf.pem",
      content: pki.leaf1.certificatePEM + padding
    )
    let oversizedKeyURL = try workspace.writeFile(
      "oversized-leaf.key",
      content: pki.leaf1.privateKeyPEM + padding
    )
    let oversizedTrustURL = try workspace.writeFile(
      "oversized-trust.pem",
      content: pki.intermediateCA.certificatePEM + padding
    )

    let oversizedCertConfig = try workspace.writeWorkloadConfig(
      relativePath: "oversized-cert-config.json",
      certPath: oversizedCertURL.path,
      keyPath: validKeyURL.path
    )
    let oversizedKeyConfig = try workspace.writeWorkloadConfig(
      relativePath: "oversized-key-config.json",
      certPath: validCertURL.path,
      keyPath: oversizedKeyURL.path
    )

    let cases: [(CertificateSubjectTokenProvider.ConfigurationSource, String?, String)] = [
      (
        .file(oversizedConfigURL.path), validTrustURL.path,
        "workload certificate configuration file"
      ),
      (.file(oversizedCertConfig.path), validTrustURL.path, "workload leaf certificate file"),
      (.file(oversizedKeyConfig.path), validTrustURL.path, "workload private key file"),
      (.file(validConfigURL.path), oversizedTrustURL.path, "workload certificate trust chain file"),
    ]

    for (configSource, trustChainPath, expectedContext) in cases {
      let provider = try CertificateSubjectTokenProvider(
        configurationSource: configSource,
        trustChainPath: trustChainPath,
        environment: [:],
        maxFileSize: limit
      )
      let error = await #expect(throws: CredentialsError.self) {
        _ = try await provider.subjectToken()
      }
      guard case let .parseError(message) = error else {
        Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
        return
      }
      #expect(message.contains(expectedContext))
    }
  }

  @Test(
    "Fails fast with parseError on empty, encrypted, or malformed private keys without hanging or leaking bytes",
    arguments: [
      "",
      """
      -----BEGIN ENCRYPTED PRIVATE KEY-----
      SECRET_ENCRYPTED_KEY_MARKER_1234567890
      -----END ENCRYPTED PRIVATE KEY-----
      """,
      """
      -----BEGIN EC PRIVATE KEY-----
      Proc-Type: 4,ENCRYPTED
      DEK-Info: AES-128-CBC,0123456789ABCDEF0123456789ABCDEF

      SECRET_ENCRYPTED_KEY_MARKER_1234567890
      -----END EC PRIVATE KEY-----
      """,
      "NOT_A_VALID_PEM_PRIVATE_KEY_SECRET_ENCRYPTED_KEY_MARKER_1234567890",
    ]
  )
  func failsFastOnEncryptedOrInvalidPrivateKey(keyPEM: String) async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("encrypted.key", content: keyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file(configURL.path),
      environment: [:]
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    for output in [String(describing: error), String(reflecting: error)] {
      #expect(!output.contains("SECRET_ENCRYPTED_KEY_MARKER_1234567890"))
    }
  }

  @Test("Rejects invalid PEM data in leaf certificate and trust chain without leaking bytes")
  func rejectsInvalidPEMCertificateData() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let badCertURL = try workspace.writeFile("bad-leaf.pem", content: "SECRET_BAD_CERT_BYTES")
    let validCertURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let badTrustURL = try workspace.writeFile("bad-trust.pem", content: "SECRET_BAD_TRUST_BYTES")

    let badLeafConfig = try workspace.writeWorkloadConfig(
      relativePath: "bad-leaf.json",
      certPath: badCertURL.path,
      keyPath: keyURL.path
    )
    let badLeafProvider = try CertificateSubjectTokenProvider(
      configurationSource: .file(badLeafConfig.path),
      environment: [:]
    )
    let leafError = await #expect(throws: CredentialsError.self) {
      _ = try await badLeafProvider.subjectToken()
    }
    guard case .parseError = leafError else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: leafError))")
      return
    }
    #expect(!String(describing: leafError).contains("SECRET_BAD_CERT_BYTES"))
    #expect(!String(reflecting: leafError).contains("SECRET_BAD_CERT_BYTES"))

    let validConfig = try workspace.writeWorkloadConfig(
      relativePath: "valid.json",
      certPath: validCertURL.path,
      keyPath: keyURL.path
    )
    let badTrustProvider = try CertificateSubjectTokenProvider(
      configurationSource: .file(validConfig.path),
      trustChainPath: badTrustURL.path,
      environment: [:]
    )
    let trustError = await #expect(throws: CredentialsError.self) {
      _ = try await badTrustProvider.subjectToken()
    }
    guard case .parseError = trustError else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: trustError))")
      return
    }
    #expect(!String(describing: trustError).contains("SECRET_BAD_TRUST_BYTES"))
    #expect(!String(reflecting: trustError).contains("SECRET_BAD_TRUST_BYTES"))
  }

  @Test("Omits process environment from provider description and debugDescription")
  func redactsEnvironmentInDescriptions() throws {
    let secretEnv = ["SUPER_SECRET_TOKEN": "top-secret-env-value-999"]
    let provider = try CertificateSubjectTokenProvider(
      configurationSource: .file("/etc/certs/certificate_config.json"),
      trustChainPath: "/etc/certs/trust_chain.pem",
      environment: secretEnv
    )

    for output in [
      String(describing: provider),
      String(reflecting: provider),
    ] {
      #expect(!output.contains("top-secret-env-value-999"))
      #expect(!output.contains("SUPER_SECRET_TOKEN"))
      #expect(output.contains("/etc/certs/certificate_config.json"))
    }
  }

  @Test("Picks up rotated workload certificate on disk atomically across token refreshes")
  func loopbackMTLSPicksUpRotatedCertificatesOnDisk() async throws {
    let pki = try TestX509PKI.generate()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

    let firstSTSData = try encodeSTSResponse(accessToken: "token-from-leaf-1")
    let secondSTSData = try encodeSTSResponse(accessToken: "token-from-leaf-2")
    let requestCounter = CallCounter()

    try await LoopbackHTTPServer.withServer(
      tlsConfiguration: pki.makeMTLSServerTLSConfiguration(),
      handler: { _ in
        let attempt = requestCounter.increment()
        return LoopbackHTTPResponse(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: attempt == 1 ? firstSTSData : secondSTSData
        )
      }
    ) { server in
      let tokenURL = try #require(URL(string: server.url("/v1/token")))
      let certProvider = try CertificateSubjectTokenProvider(
        configurationSource: .file(configURL.path),
        environment: [:],
        baseTLSConfiguration: pki.makeClientBaseTLSConfiguration()
      )
      // Drive refreshes deterministically through `ExternalAccountTokenProvider.fetchToken()` so
      // no background `TokenCache` refresh timer can race with the on-disk rotation below.
      let tokenProvider = ExternalAccountTokenProvider(
        subjectTokenProvider: certProvider,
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

      let firstToken = try await tokenProvider.fetchToken()
      #expect(firstToken.token == "token-from-leaf-1")

      // Rotate the leaf certificate and private key on disk.
      _ = try workspace.writeFile("leaf.pem", content: pki.leaf2.certificatePEM)
      _ = try workspace.writeFile("leaf.key", content: pki.leaf2.privateKeyPEM)

      let secondToken = try await tokenProvider.fetchToken()
      #expect(secondToken.token == "token-from-leaf-2")

      let requests = server.requests
      #expect(requests.count == 2)
      #expect(requests[0].peerCertificateDER == pki.leaf1.derData)
      #expect(
        self.parseFormBody(requests[0].body)["subject_token"] == #"["\#(pki.leaf1.base64DER)"]"#
      )
      #expect(requests[1].peerCertificateDER == pki.leaf2.derData)
      #expect(
        self.parseFormBody(requests[1].body)["subject_token"] == #"["\#(pki.leaf2.base64DER)"]"#
      )
    }
  }
}
