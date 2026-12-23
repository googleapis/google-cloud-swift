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
import SwiftASN1
import Testing
@testable import GoogleAuth

@Suite struct CertificateSubjectTokenProviderTests {
  private static let workloadAudience =
    "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/x509"
  private static let mtlsSubjectTokenType: ExternalAccountConfig.SubjectTokenType =
    "urn:ietf:params:oauth:token-type:mtls"

  /// Disposable P-256 PKCS#8 `EncryptedPrivateKeyInfo` DER encrypted with an empty passphrase
  /// (`""`, PBES2 + AES-128-CBC + HMAC-SHA256) to verify that encrypted keys are rejected even
  /// when `swift-nio-ssl` translates a thrown passphrase callback error into a 0-length password.
  private static let emptyPassphraseEncryptedPKCS8DER: [UInt8] = [
    0x30, 0x81, 0xf4, 0x30, 0x5f, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7,
    0x0d, 0x01, 0x05, 0x0d, 0x30, 0x52, 0x30, 0x31, 0x06, 0x09, 0x2a, 0x86,
    0x48, 0x86, 0xf7, 0x0d, 0x01, 0x05, 0x0c, 0x30, 0x24, 0x04, 0x10, 0x9d,
    0xbe, 0xc9, 0x60, 0x09, 0xe9, 0x3a, 0x38, 0xca, 0xd2, 0x58, 0x12, 0xfa,
    0x40, 0x1b, 0xc3, 0x02, 0x02, 0x03, 0xe8, 0x30, 0x0c, 0x06, 0x08, 0x2a,
    0x86, 0x48, 0x86, 0xf7, 0x0d, 0x02, 0x09, 0x05, 0x00, 0x30, 0x1d, 0x06,
    0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x02, 0x04, 0x10,
    0xfe, 0x99, 0xab, 0x7e, 0x4e, 0xab, 0x79, 0x64, 0x10, 0x66, 0x6e, 0x26,
    0xb0, 0xd0, 0x70, 0xa2, 0x04, 0x81, 0x90, 0x8e, 0xe9, 0x6b, 0x19, 0x32,
    0x96, 0x26, 0x22, 0x7c, 0xfc, 0x84, 0x61, 0xe2, 0xdb, 0x4e, 0x69, 0x08,
    0x78, 0x11, 0x94, 0x41, 0x26, 0x0b, 0x8e, 0xe6, 0x23, 0x27, 0xcd, 0xe7,
    0x90, 0x4e, 0x53, 0xb6, 0x44, 0x60, 0x9b, 0xc7, 0xc0, 0x79, 0xc5, 0xbb,
    0xee, 0xf6, 0xd2, 0xf7, 0x44, 0x7f, 0x36, 0xd6, 0x1c, 0x55, 0x97, 0xb8,
    0x70, 0xa7, 0x9d, 0x3a, 0x1c, 0x22, 0xe7, 0x73, 0xa2, 0x9c, 0x1a, 0xd1,
    0x56, 0x89, 0xee, 0x6f, 0x7f, 0xec, 0x34, 0x54, 0x88, 0x39, 0xf9, 0xb7,
    0xa5, 0xdc, 0x73, 0xde, 0x91, 0x1b, 0x31, 0xf6, 0x5b, 0x6e, 0xf0, 0x47,
    0xcc, 0xf7, 0x1a, 0xf0, 0x9f, 0x56, 0xf5, 0x37, 0xd0, 0x8f, 0x9e, 0x7a,
    0xe8, 0x72, 0xaf, 0x6e, 0xf0, 0x17, 0xd1, 0xec, 0xb8, 0x8c, 0x73, 0xe0,
    0xe0, 0x22, 0x6e, 0x92, 0x1e, 0xe3, 0xb5, 0x33, 0x29, 0x47, 0x06, 0x9e,
    0x17, 0xf8, 0xf7, 0xa7, 0x34, 0x0e, 0x35, 0x20, 0x26, 0x0e, 0xaf, 0x87,
    0xd5, 0x0b, 0x12, 0x95, 0xe6, 0x06, 0x0c,
  ]

  private static func makeSyntheticEncryptedPKCS8PEM(secretMarker: String) throws -> String {
    var serializer = DER.Serializer()
    try serializer.appendConstructedNode(identifier: .sequence) { outer in
      try outer.appendConstructedNode(identifier: .sequence) { algorithm in
        let pbes2OID = try ASN1ObjectIdentifier(dotRepresentation: "1.2.840.113549.1.5.13")
        try algorithm.serialize(pbes2OID)
      }
      try outer.serialize(ASN1OctetString(contentBytes: Array(secretMarker.utf8)[...]))
    }
    let base64 = Data(serializer.serializedBytes).base64EncodedString()
    return """
      -----BEGIN ENCRYPTED PRIVATE KEY-----
      \(base64)
      -----END ENCRYPTED PRIVATE KEY-----
      """
  }

  static func parseFormBody(_ body: Data) -> [String: String] {
    let bodyString = String(decoding: body, as: UTF8.self)
    var components = URLComponents()
    components.percentEncodedQuery = bodyString
    var result: [String: String] = [:]
    for item in components.queryItems ?? [] {
      result[item.name] = item.value ?? ""
    }
    return result
  }

  static func encodeSTSResponse(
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

  @Test("Rejects empty configuration path eagerly at initialization")
  func rejectsEmptyConfigurationPath() {
    let error = #expect(throws: CredentialsError.self) {
      _ = try CertificateSubjectTokenProvider(configPath: "")
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test(
    "Rejects non-positive maxFileSize eagerly at initialization",
    arguments: [0, -1]
  )
  func rejectsNonPositiveMaxFileSize(invalidMaxSize: Int) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try CertificateSubjectTokenProvider(
        configPath: "/etc/certs/certificate_config.json",
        maxFileSize: invalidMaxSize
      )
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains("maxFileSize"))
  }

  @Test("Reads certificate files when maxFileSize is Int.max without overflow")
  func readsFilesWithIntMaxLimitWithoutOverflow() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      maxFileSize: .max
    )
    #expect(try await provider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  @Test("Normalizes empty trustChainPath to nil at initialization")
  func normalizesEmptyTrustChainPathToNil() throws {
    let provider = try CertificateSubjectTokenProvider(
      configPath: "/etc/certs/certificate_config.json",
      trustChainPath: ""
    )
    #expect(provider.trustChainPath == nil)
  }

  @Test("Formats leaf-only subject_token JSON without escaping Base64 slashes")
  func formatsLeafOnlySubjectTokenJSONWithoutEscapingSlashes() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    #expect(pki.leaf1.base64DER.contains("/"))

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    let token = try await provider.subjectToken()
    #expect(token == #"["\#(pki.leaf1.base64DER)"]"#)
    #expect(!token.contains(#"\/"#))
  }

  @Test("Appends intermediate certificates from trust_chain_path after leaf")
  func appendsIntermediateCertificatesFromTrustChain() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let intermediateURL = try workspace.writeFile(
      "intermediate.pem",
      content: pki.intermediateCA.certificatePEM
    )

    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      trustChainPath: intermediateURL.path
    )
    #expect(
      try await provider.subjectToken()
        == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
    )
  }

  @Test("Deduplicates leaf certificate when it appears first in trust_chain_path")
  func deduplicatesLeafFirstInTrustChain() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let leafFirstTrustURL = try workspace.writeFile(
      "leaf-first-trust.pem",
      content: pki.leaf1.certificatePEM + "\n" + pki.intermediateCA.certificatePEM
    )

    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      trustChainPath: leafFirstTrustURL.path
    )
    #expect(
      try await provider.subjectToken()
        == #"["\#(pki.leaf1.base64DER)","\#(pki.intermediateCA.base64DER)"]"#
    )
  }

  @Test("Deduplicates leaf-only trust_chain_path to a single leaf entry")
  func deduplicatesLeafOnlyTrustChainFile() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let leafOnlyTrustURL = try workspace.writeFile(
      "leaf-only-trust.pem",
      content: pki.leaf1.certificatePEM
    )

    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      trustChainPath: leafOnlyTrustURL.path
    )
    #expect(try await provider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  @Test("Ignores empty trust_chain_path file")
  func ignoresEmptyTrustChainFile() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let emptyTrustURL = try workspace.writeFile("trust.pem", content: "")

    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      trustChainPath: emptyTrustURL.path
    )
    #expect(try await provider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  enum InvalidLeafTrustChainLayout: String, Sendable, CaseIterable {
    case intermediateThenLeaf
    case duplicateLeaf
  }

  @Test(
    "Rejects leaf certificate appearing at non-zero index in trust_chain_path",
    arguments: InvalidLeafTrustChainLayout.allCases
  )
  func rejectsLeafCertificateAtNonZeroTrustChainIndex(
    layout: InvalidLeafTrustChainLayout
  ) async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let trustContent: String =
      switch layout {
      case .intermediateThenLeaf:
        pki.intermediateCA.certificatePEM + "\n" + pki.leaf1.certificatePEM
      case .duplicateLeaf:
        pki.leaf1.certificatePEM + "\n" + pki.leaf1.certificatePEM
      }
    let trustURL = try workspace.writeFile("invalid-trust.pem", content: trustContent)

    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      trustChainPath: trustURL.path
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Rejects multi-certificate trust chain with a corrupt second certificate")
  func rejectsCorruptSecondCertificateInTrustChain() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)
    let corruptSecondCert = """
      \(pki.intermediateCA.certificatePEM)
      -----BEGIN CERTIFICATE-----
      NOT_VALID_BASE64_CORRUPT_SECOND_CERT
      -----END CERTIFICATE-----
      """
    let trustURL = try workspace.writeFile("corrupt-second.pem", content: corruptSecondCert)

    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      trustChainPath: trustURL.path
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(!String(describing: error).contains("CORRUPT_SECOND_CERT"))
    #expect(!String(reflecting: error).contains("CORRUPT_SECOND_CERT"))
  }

  @Test("Includes full PEM chain from cert_path in TLSConfiguration while using leaf for token")
  func preservesMultiCertBundleInTLSConfiguration() async throws {
    let pki = try TestX509PKI.shared()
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

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    let material = try await provider.subjectTokenWithTLSConfiguration()
    #expect(material.subjectToken == #"["\#(pki.leaf1.base64DER)"]"#)
    #expect(material.tlsConfiguration.certificateChain.count == 2)
    #expect(material.tlsConfiguration.privateKey != nil)
  }

  @Test("Rejects persistent mismatched leaf certificate and private key after at most two reads")
  func rejectsMismatchedLeafCertificateAndPrivateKey() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let mismatchedKeyURL = try workspace.writeFile("leaf.key", content: pki.leaf2.privateKeyPEM)
    let configURL = try workspace.writeWorkloadConfig(
      certPath: certURL.path,
      keyPath: mismatchedKeyURL.path
    )

    let certReadCounter = CallCounter()
    let keyReadCounter = CallCounter()
    let certPath = certURL.path
    let keyPath = mismatchedKeyURL.path
    let provider = try CertificateSubjectTokenProvider(
      configPath: configURL.path,
      fileReader: { path, maxFileSize, description in
        if path == certPath {
          _ = certReadCounter.increment()
        } else if path == keyPath {
          _ = keyReadCounter.increment()
        }
        return try await FileSubjectTokenProvider.readBoundedFileAsync(
          atPath: path,
          maxFileSize: maxFileSize,
          description: description
        )
      }
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectTokenWithTLSConfiguration()
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains("do not match"))
    #expect(error?.errorDisposition == .permanent)
    #expect(certReadCounter.getCount() == 2)
    #expect(keyReadCounter.getCount() == 2)
  }

  @Test("Recovers from transient mid-rotation leaf/key mismatch via single re-read")
  func recoversFromTransientMidRotationKeyPairMismatch() async throws {
    let pki = try TestX509PKI.shared()
    let configPath = "/virtual/certificate_config.json"
    let certPath = "/virtual/leaf.pem"
    let keyPath = "/virtual/leaf.key"
    let configData = try JSONSerialization.data(withJSONObject: [
      "version": 1,
      "cert_configs": [
        "workload": [
          "cert_path": certPath,
          "key_path": keyPath,
        ]
      ],
    ])
    let leaf1CertData = Data(pki.leaf1.certificatePEM.utf8)
    let leaf2CertData = Data(pki.leaf2.certificatePEM.utf8)
    let leaf2KeyData = Data(pki.leaf2.privateKeyPEM.utf8)
    let certReadCounter = CallCounter()
    let keyReadCounter = CallCounter()

    let provider = try CertificateSubjectTokenProvider(
      configPath: configPath,
      fileReader: { path, _, _ in
        if path == configPath {
          return configData
        }
        if path == certPath {
          let attempt = certReadCounter.increment()
          // Attempt 1 serves stale leaf1 cert while leaf2 key is already on disk; attempt 2
          // serves the newly rotated leaf2 cert.
          return attempt == 1 ? leaf1CertData : leaf2CertData
        }
        if path == keyPath {
          _ = keyReadCounter.increment()
          return leaf2KeyData
        }
        throw CredentialsError.parseError("Unexpected path '\(path)'")
      }
    )

    let material = try await provider.subjectTokenWithTLSConfiguration()
    #expect(material.subjectToken == #"["\#(pki.leaf2.base64DER)"]"#)
    #expect(certReadCounter.getCount() == 2)
    #expect(keyReadCounter.getCount() == 2)
    guard case let .certificate(presentedCert) = material.tlsConfiguration.certificateChain.first
    else {
      Issue.record("Expected NIOSSLCertificate in tlsConfiguration.certificateChain")
      return
    }
    #expect(try Data(presentedCert.toDERBytes()) == pki.leaf2.derData)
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

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Uses cert_configs.workload when unknown sibling sections exist in the same config file")
  func usesWorkloadSectionWhenUnknownSiblingSectionsExist() async throws {
    let pki = try TestX509PKI.shared()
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

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    #expect(try await provider.subjectToken() == #"["\#(pki.leaf1.base64DER)"]"#)
  }

  enum MissingFileTarget: String, Sendable, CaseIterable {
    case config
    case leafCertificate
    case privateKey
    case trustChain
  }

  @Test(
    "Throws cannotLoadFile when config, leaf cert, private key, or trust chain is missing",
    arguments: MissingFileTarget.allCases
  )
  func throwsCannotLoadFileForMissingFiles(target: MissingFileTarget) async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let missingPath = workspace.rootURL.appendingPathComponent("does-not-exist").path

    let configPath: String
    let trustChainPath: String?
    switch target {
    case .config:
      configPath = missingPath
      trustChainPath = nil
    case .leafCertificate:
      let config = try workspace.writeWorkloadConfig(
        relativePath: "missing-cert.json",
        certPath: missingPath,
        keyPath: keyURL.path
      )
      configPath = config.path
      trustChainPath = nil
    case .privateKey:
      let config = try workspace.writeWorkloadConfig(
        relativePath: "missing-key.json",
        certPath: certURL.path,
        keyPath: missingPath
      )
      configPath = config.path
      trustChainPath = nil
    case .trustChain:
      let config = try workspace.writeWorkloadConfig(
        relativePath: "valid.json",
        certPath: certURL.path,
        keyPath: keyURL.path
      )
      configPath = config.path
      trustChainPath = missingPath
    }

    let provider = try CertificateSubjectTokenProvider(
      configPath: configPath,
      trustChainPath: trustChainPath
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .cannotLoadFile = error else {
      Issue.record("Expected CredentialsError.cannotLoadFile, got \(String(describing: error))")
      return
    }
  }

  enum OversizedFileTarget: String, Sendable, CaseIterable {
    case config
    case leafCertificate
    case privateKey
    case trustChain

    var expectedContext: String {
      switch self {
      case .config: "workload certificate configuration file"
      case .leafCertificate: "workload leaf certificate file"
      case .privateKey: "workload private key file"
      case .trustChain: "workload certificate trust chain file"
      }
    }
  }

  @Test(
    "Rejects oversized certificate config, cert, key, and trust chain files with parseError",
    arguments: OversizedFileTarget.allCases
  )
  func rejectsOversizedFiles(target: OversizedFileTarget) async throws {
    let pki = try TestX509PKI.shared()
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

    let configPath: String
    let trustPath: String
    switch target {
    case .config:
      let oversizedConfigData = try Data(contentsOf: validConfigURL) + Data(padding.utf8)
      let oversizedConfigURL = try workspace.writeFile(
        "oversized-config.json",
        data: oversizedConfigData
      )
      configPath = oversizedConfigURL.path
      trustPath = validTrustURL.path
    case .leafCertificate:
      let oversizedCertURL = try workspace.writeFile(
        "oversized-leaf.pem",
        content: pki.leaf1.certificatePEM + padding
      )
      let config = try workspace.writeWorkloadConfig(
        relativePath: "oversized-cert-config.json",
        certPath: oversizedCertURL.path,
        keyPath: validKeyURL.path
      )
      configPath = config.path
      trustPath = validTrustURL.path
    case .privateKey:
      let oversizedKeyURL = try workspace.writeFile(
        "oversized-leaf.key",
        content: pki.leaf1.privateKeyPEM + padding
      )
      let config = try workspace.writeWorkloadConfig(
        relativePath: "oversized-key-config.json",
        certPath: validCertURL.path,
        keyPath: oversizedKeyURL.path
      )
      configPath = config.path
      trustPath = validTrustURL.path
    case .trustChain:
      let oversizedTrustURL = try workspace.writeFile(
        "oversized-trust.pem",
        content: pki.intermediateCA.certificatePEM + padding
      )
      configPath = validConfigURL.path
      trustPath = oversizedTrustURL.path
    }

    let provider = try CertificateSubjectTokenProvider(
      configPath: configPath,
      trustChainPath: trustPath,
      maxFileSize: limit
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains(target.expectedContext))
  }

  enum EncryptedKeyFixtureKind: String, Sendable, CaseIterable {
    case legacyEncryptedECPEM
    case pkcs8EncryptedSyntheticDER
    case pkcs8EncryptedEmptyPassphrase
  }

  @Test(
    "Rejects encrypted PEM private keys via passphrase callback without hanging or leaking bytes",
    arguments: EncryptedKeyFixtureKind.allCases
  )
  func failsFastOnEncryptedPrivateKeysViaPassphraseCallback(
    kind: EncryptedKeyFixtureKind
  ) async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let secretMarker = "SECRET_ENCRYPTED_KEY_MARKER_1234"
    let pemBody: String
    let keyPEM: String
    switch kind {
    case .legacyEncryptedECPEM:
      pemBody = Data(secretMarker.utf8).base64EncodedString()
      keyPEM = """
        -----BEGIN EC PRIVATE KEY-----
        Proc-Type: 4,ENCRYPTED
        DEK-Info: AES-128-CBC,0123456789ABCDEF0123456789ABCDEF

        \(pemBody)
        -----END EC PRIVATE KEY-----
        """
    case .pkcs8EncryptedSyntheticDER:
      let syntheticPEM = try Self.makeSyntheticEncryptedPKCS8PEM(secretMarker: secretMarker)
      pemBody = syntheticPEM.split(separator: "\n").dropFirst().dropLast().joined(separator: "\n")
      keyPEM = syntheticPEM
    case .pkcs8EncryptedEmptyPassphrase:
      pemBody = Data(Self.emptyPassphraseEncryptedPKCS8DER).base64EncodedString()
      keyPEM = """
        -----BEGIN ENCRYPTED PRIVATE KEY-----
        \(pemBody)
        -----END ENCRYPTED PRIVATE KEY-----
        """
    }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("encrypted.key", content: keyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case let .notSupported(message) = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
    // Assert the passphrase-callback-specific message to prove BoringSSL entered the callback.
    #expect(message.contains("Encrypted PEM private keys are not supported"))
    #expect(!pemBody.isEmpty)
    for output in [String(describing: error), String(reflecting: error)] {
      #expect(!output.contains(secretMarker))
      #expect(!output.contains(pemBody))
    }
  }

  @Test(
    "Rejects empty or malformed non-PEM private keys without leaking raw bytes",
    arguments: [
      "",
      "NOT_A_VALID_PEM_PRIVATE_KEY_SECRET_MARKER_1234567890",
    ]
  )
  func rejectsEmptyOrMalformedPrivateKey(keyPEM: String) async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let certURL = try workspace.writeFile("leaf.pem", content: pki.leaf1.certificatePEM)
    let keyURL = try workspace.writeFile("malformed.key", content: keyPEM)
    let configURL = try workspace.writeWorkloadConfig(certPath: certURL.path, keyPath: keyURL.path)

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    for output in [String(describing: error), String(reflecting: error)] {
      #expect(!output.contains("SECRET_MARKER_1234567890"))
    }
  }

  @Test(
    "Rejects empty or invalid PEM data in leaf certificate without leaking raw bytes",
    arguments: [
      "",
      "SECRET_BAD_CERT_BYTES",
    ]
  )
  func rejectsInvalidLeafPEMWithoutLeakingBytes(certPEM: String) async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let badCertURL = try workspace.writeFile("bad-leaf.pem", content: certPEM)
    let keyURL = try workspace.writeFile("leaf.key", content: pki.leaf1.privateKeyPEM)
    let badLeafConfig = try workspace.writeWorkloadConfig(
      relativePath: "bad-leaf.json",
      certPath: badCertURL.path,
      keyPath: keyURL.path
    )

    let provider = try CertificateSubjectTokenProvider(
      configPath: badLeafConfig.path
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(!String(describing: error).contains("SECRET_BAD_CERT_BYTES"))
    #expect(!String(reflecting: error).contains("SECRET_BAD_CERT_BYTES"))
  }

  @Test("Rejects invalid PEM data in trust chain without leaking raw bytes")
  func rejectsInvalidTrustChainPEMWithoutLeakingBytes() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let badTrustURL = try workspace.writeFile("bad-trust.pem", content: "SECRET_BAD_TRUST_BYTES")
    let validConfig = try workspace.writeWorkloadConfig(
      for: pki.leaf1,
      relativePath: "valid.json"
    )

    let provider = try CertificateSubjectTokenProvider(
      configPath: validConfig.path,
      trustChainPath: badTrustURL.path
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(!String(describing: error).contains("SECRET_BAD_TRUST_BYTES"))
    #expect(!String(reflecting: error).contains("SECRET_BAD_TRUST_BYTES"))
  }

  @Test("Propagates CancellationError unwrapped when task is cancelled before reading certificates")
  func propagatesCancellationErrorUnwrapped() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let provider = try CertificateSubjectTokenProvider(configPath: configURL.path)
    let task = Task {
      while !Task.isCancelled {
        await Task.yield()
      }
      return try await provider.subjectTokenWithTLSConfiguration()
    }
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  @Test("Includes configured paths and omits TLS configuration from provider descriptions")
  func descriptionsIncludeConfiguredPathsAndOmitTLSConfiguration() throws {
    let pki = try TestX509PKI.shared()
    let provider = try CertificateSubjectTokenProvider(
      configPath: "/etc/certs/certificate_config.json",
      trustChainPath: "/etc/certs/trust_chain.pem",
      baseTLSConfiguration: pki.makeClientTLSConfiguration(for: pki.leaf1)
    )

    for output in [
      String(describing: provider),
      String(reflecting: provider),
    ] {
      #expect(output.contains("/etc/certs/certificate_config.json"))
      #expect(output.contains("/etc/certs/trust_chain.pem"))
      #expect(!output.contains("TLSConfiguration("))
      #expect(!output.contains("privateKey"))
      #expect(!output.contains("certificateChain"))
    }
  }

  @Test("Picks up rotated workload certificate on disk atomically across token refreshes")
  func loopbackMTLSPicksUpRotatedCertificatesOnDisk() async throws {
    let pki = try TestX509PKI.shared()
    let workspace = try TempCertificateWorkspace()
    defer { workspace.cleanup() }

    let configURL = try workspace.writeWorkloadConfig(for: pki.leaf1)

    let firstSTSData = try Self.encodeSTSResponse(accessToken: "token-from-leaf-1")
    let secondSTSData = try Self.encodeSTSResponse(accessToken: "token-from-leaf-2")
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
        configPath: configURL.path,
        baseTLSConfiguration: pki.makeClientBaseTLSConfiguration()
      )
      // Drive refreshes deterministically through `ExternalAccountTokenProvider.fetchToken()` so
      // no background `TokenCache` refresh timer can race with the on-disk rotation below.
      let tokenProvider = ExternalAccountTokenProvider(
        subjectTokenSource: .mtls(certProvider),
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
      #expect(firstToken.accessToken.token == "token-from-leaf-1")

      // Rotate the leaf certificate and private key on disk.
      _ = try workspace.writeFile("leaf.pem", content: pki.leaf2.certificatePEM)
      _ = try workspace.writeFile("leaf.key", content: pki.leaf2.privateKeyPEM)

      let secondToken = try await tokenProvider.fetchToken()
      #expect(secondToken.accessToken.token == "token-from-leaf-2")

      let requests = server.requests
      #expect(requests.count == 2)
      #expect(requests[0].peerCertificateDER == pki.leaf1.derData)
      #expect(
        Self.parseFormBody(requests[0].body)["subject_token"] == #"["\#(pki.leaf1.base64DER)"]"#
      )
      #expect(requests[1].peerCertificateDER == pki.leaf2.derData)
      #expect(
        Self.parseFormBody(requests[1].body)["subject_token"] == #"["\#(pki.leaf2.base64DER)"]"#
      )
    }
  }
}
