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
import NIOSSL
import Synchronization

/// A `SubjectTokenProvider` implementing [AIP-4117](https://google.aip.dev/auth/4117)
/// X.509 certificate (mTLS) Workload Identity Federation credentials.
///
/// Re-reads the workload certificate configuration (`certificate_config.json`), leaf certificate,
/// private key, and optional trust chain on each refresh so rotated workload certificates are
/// picked up automatically. Never interpolates raw PEM or private key bytes into error messages.
struct CertificateSubjectTokenProvider: MTLSSubjectTokenProvider,
  CustomStringConvertible, CustomDebugStringConvertible
{
  private struct CertificateConfigDocument: Decodable {
    struct CertConfigs: Decodable {
      struct Workload: Decodable {
        let certPath: String?
        let keyPath: String?

        enum CodingKeys: String, CodingKey {
          case certPath = "cert_path"
          case keyPath = "key_path"
        }
      }

      let workload: Workload?
    }

    let certConfigs: CertConfigs?

    enum CodingKeys: String, CodingKey {
      case certConfigs = "cert_configs"
    }
  }

  private enum PrivateKeyPassphraseError: Error {
    case encryptedKeyNotSupported
  }

  private final class PassphraseCallbackTracker: Sendable {
    private let invoked = Atomic<Bool>(false)

    func markInvoked() {
      invoked.store(true, ordering: .relaxed)
    }

    var wasInvoked: Bool {
      invoked.load(ordering: .relaxed)
    }
  }

  private struct WorkloadKeyPair {
    let leaf: NIOSSLCertificate
    let certificates: [NIOSSLCertificate]
    let privateKey: NIOSSLPrivateKey
  }

  /// Async bounded file reader signature, injectable for unit testing mid-rotation behavior.
  typealias FileReader = @Sendable (String, Int, String) async throws -> Data

  /// Resolved filesystem path to `certificate_config.json`.
  let configPath: String

  /// Optional filesystem path to a PEM-encoded intermediate trust chain file.
  let trustChainPath: String?

  private let maxFileSize: Int
  private let baseTLSConfiguration: TLSConfiguration
  private let fileReader: FileReader

  init(
    configPath: String,
    trustChainPath: String? = nil,
    maxFileSize: Int = FileSubjectTokenProvider.defaultMaxFileSize,
    baseTLSConfiguration: TLSConfiguration = .makeClientConfiguration(),
    fileReader: @escaping FileReader = FileSubjectTokenProvider.readBoundedFileAsync
  ) throws {
    guard !configPath.isEmpty else {
      throw CredentialsError.parseError(
        "Certificate credential source configuration path must not be empty"
      )
    }
    guard maxFileSize > 0 else {
      throw CredentialsError.parseError(
        "Certificate credential source maxFileSize must be positive"
      )
    }
    self.configPath = configPath
    self.trustChainPath = nonEmpty(trustChainPath)
    self.maxFileSize = maxFileSize
    self.baseTLSConfiguration = baseTLSConfiguration
    self.fileReader = fileReader
  }

  func subjectToken() async throws -> String {
    try await subjectTokenWithTLSConfiguration().subjectToken
  }

  /// Loads the workload certificate, private key, and optional trust chain from disk in a single
  /// pass, returning the AIP-4117 JSON certificate-chain `subject_token` paired with the matching
  /// client `TLSConfiguration` for the mTLS STS handshake.
  func subjectTokenWithTLSConfiguration() async throws -> (
    subjectToken: String,
    tlsConfiguration: TLSConfiguration
  ) {
    // Step 1: Parse `certificate_config.json` and load a matching leaf cert + private key pair.
    let keyPair = try await loadWorkloadKeyPair()

    // Step 2: Assemble `[leaf, ...trustChain]` as Base64-encoded DER strings and serialize as a
    // JSON array for the STS `subject_token`.
    let certChain = try await buildSubjectTokenChain(leaf: keyPair.leaf)
    let subjectToken = try Self.encodeSubjectTokenJSON(certChain)

    // Step 3: Attach the full leaf PEM bundle and private key to the client TLS configuration.
    let tlsConfig = makeTLSConfiguration(
      certificates: keyPair.certificates,
      privateKey: keyPair.privateKey
    )
    return (subjectToken: subjectToken, tlsConfiguration: tlsConfig)
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "CertificateSubjectTokenProvider("
      + "configPath: \(String(reflecting: configPath)), "
      + "trustChainPath: \(String(reflecting: trustChainPath)))"
  }

  /// Builds the AIP-4117 certificate chain `[base64(DER(leaf)), ...intermediates]`.
  ///
  /// If `trustChainPath` is configured and non-empty, appends its PEM certificates in order.
  /// Per AIP-4117, if the leaf certificate is included in the trust chain file, it must appear
  /// first (in which case it is deduplicated rather than sent twice).
  private func buildSubjectTokenChain(leaf: NIOSSLCertificate) async throws -> [String] {
    let encodedLeaf = try Self.encodeCertificateDERBase64(leaf)
    var certChain = [encodedLeaf]

    guard let trustChainPath else {
      return certChain
    }

    let trustData = try await fileReader(
      trustChainPath,
      maxFileSize,
      "workload certificate trust chain file"
    )
    guard !trustData.isEmpty else {
      return certChain
    }

    let trustCertificates = try Self.parsePEMCertificates(
      from: trustData,
      context: "workload certificate trust chain file"
    )
    for (index, certificate) in trustCertificates.enumerated() {
      let encoded = try Self.encodeCertificateDERBase64(certificate)
      if encoded == encodedLeaf {
        // Deduplicate a leading leaf certificate; reject a leaf appearing anywhere after index 0.
        guard index == 0 else {
          throw CredentialsError.parseError(
            "The leaf certificate must appear first in the trust chain file if included"
          )
        }
        continue
      }
      certChain.append(encoded)
    }
    return certChain
  }

  /// Parses `certificate_config.json` and extracts `cert_configs.workload.{cert_path, key_path}`.
  private func loadWorkloadPaths() async throws -> (certPath: String, keyPath: String) {
    let configData = try await fileReader(
      configPath,
      maxFileSize,
      "workload certificate configuration file"
    )

    let configDoc: CertificateConfigDocument
    do {
      configDoc = try JSONDecoder().decode(CertificateConfigDocument.self, from: configData)
    } catch {
      throw CredentialsError.parseError(
        "Failed to parse workload certificate configuration JSON at '\(configPath)'"
      )
    }

    guard let certConfigs = configDoc.certConfigs else {
      throw CredentialsError.parseError(
        "Missing 'cert_configs' in workload certificate configuration file '\(configPath)'"
      )
    }

    guard let workload = certConfigs.workload else {
      throw CredentialsError.parseError(
        "Missing 'cert_configs.workload' in workload certificate configuration file '\(configPath)'"
      )
    }

    guard let certPath = nonEmpty(workload.certPath) else {
      throw CredentialsError.parseError(
        "Missing or empty 'cert_path' in workload certificate configuration file '\(configPath)'"
      )
    }
    guard let keyPath = nonEmpty(workload.keyPath) else {
      throw CredentialsError.parseError(
        "Missing or empty 'key_path' in workload certificate configuration file '\(configPath)'"
      )
    }
    return (certPath: certPath, keyPath: keyPath)
  }

  /// Loads and verifies that the workload leaf certificate and private key match, re-reading once
  /// on mismatch to tolerate non-atomic replacement of separate cert and key files during rotation.
  private func loadWorkloadKeyPair() async throws -> WorkloadKeyPair {
    let (certPath, keyPath) = try await loadWorkloadPaths()

    let firstKeyPair = try await readKeyPairFiles(certPath: certPath, keyPath: keyPath)
    if Self.keyPairMatches(
      certificates: firstKeyPair.certificates,
      privateKey: firstKeyPair.privateKey
    ) {
      return firstKeyPair
    }

    let retryKeyPair = try await readKeyPairFiles(certPath: certPath, keyPath: keyPath)
    guard
      Self.keyPairMatches(
        certificates: retryKeyPair.certificates,
        privateKey: retryKeyPair.privateKey
      )
    else {
      throw CredentialsError.parseError(
        "Workload leaf certificate and private key do not match"
      )
    }
    return retryKeyPair
  }

  private func readKeyPairFiles(
    certPath: String,
    keyPath: String
  ) async throws -> WorkloadKeyPair {
    let certData = try await fileReader(
      certPath,
      maxFileSize,
      "workload leaf certificate file"
    )
    let certificates = try Self.parsePEMCertificates(
      from: certData,
      context: "workload leaf certificate file"
    )

    let keyData = try await fileReader(
      keyPath,
      maxFileSize,
      "workload private key file"
    )
    let privateKey = try Self.parseUnencryptedPrivateKey(from: keyData)

    // `parsePEMCertificates` guarantees a non-empty array; element 0 is the leaf certificate.
    return WorkloadKeyPair(
      leaf: certificates[0],
      certificates: certificates,
      privateKey: privateKey
    )
  }

  /// Parses an unencrypted PEM private key, failing fast with `CredentialsError.notSupported` on
  /// encrypted keys instead of letting BoringSSL prompt stdin for a passphrase.
  private static func parseUnencryptedPrivateKey(from keyData: Data) throws -> NIOSSLPrivateKey {
    guard !keyData.isEmpty else {
      throw CredentialsError.parseError(
        "Empty PEM private key data in workload private key file"
      )
    }
    let passphraseTracker = PassphraseCallbackTracker()
    let privateKey: NIOSSLPrivateKey
    do {
      // Track passphrase callback invocation explicitly because swift-nio-ssl translates thrown
      // callback errors into a 0-length passphrase, which BoringSSL would otherwise try against
      // PKCS#8 keys encrypted with an empty passphrase.
      privateKey = try NIOSSLPrivateKey(bytes: Array(keyData), format: .pem) {
        (_: NIOSSLPassphraseSetter<[UInt8]>) in
        passphraseTracker.markInvoked()
        throw PrivateKeyPassphraseError.encryptedKeyNotSupported
      }
    } catch {
      if passphraseTracker.wasInvoked {
        throw CredentialsError.notSupported(
          "Encrypted PEM private keys are not supported for workload certificates"
        )
      }
      throw CredentialsError.parseError(
        "Failed to load unencrypted PEM private key from workload private key file"
      )
    }
    if passphraseTracker.wasInvoked {
      throw CredentialsError.notSupported(
        "Encrypted PEM private keys are not supported for workload certificates"
      )
    }
    return privateKey
  }

  /// Verifies that `privateKey` matches the public key in `certificates[0]` using an in-memory
  /// `NIOSSLContext` (without loading system trust roots) so mismatched pairs fail permanently
  /// here rather than retrying inside `AuthHTTPClient` as a transient transport error.
  private static func keyPairMatches(
    certificates: [NIOSSLCertificate],
    privateKey: NIOSSLPrivateKey
  ) -> Bool {
    var validationConfig = TLSConfiguration.makeClientConfiguration()
    validationConfig.certificateVerification = .none
    validationConfig.trustRoots = .certificates([])
    validationConfig.certificateChain = certificates.map { .certificate($0) }
    validationConfig.privateKey = .privateKey(privateKey)
    return (try? NIOSSLContext(configuration: validationConfig)) != nil
  }

  private func makeTLSConfiguration(
    certificates: [NIOSSLCertificate],
    privateKey: NIOSSLPrivateKey
  ) -> TLSConfiguration {
    var tlsConfig = baseTLSConfiguration
    tlsConfig.certificateChain = certificates.map { .certificate($0) }
    tlsConfig.privateKey = .privateKey(privateKey)
    return tlsConfig
  }

  /// Parses one or more PEM certificates from `data`, guaranteeing a non-empty result.
  private static func parsePEMCertificates(
    from data: Data,
    context: String
  ) throws -> [NIOSSLCertificate] {
    guard !data.isEmpty else {
      throw CredentialsError.parseError("Empty PEM certificate data in \(context)")
    }
    do {
      let certificates = try NIOSSLCertificate.fromPEMBytes(Array(data))
      guard !certificates.isEmpty else {
        throw CredentialsError.parseError("No PEM certificates found in \(context)")
      }
      return certificates
    } catch let error as CredentialsError {
      throw error
    } catch {
      throw CredentialsError.parseError("Failed to parse PEM certificate data from \(context)")
    }
  }

  private static func encodeCertificateDERBase64(
    _ certificate: NIOSSLCertificate
  ) throws -> String {
    let derBytes = try certificate.toDERBytes()
    return Data(derBytes).base64EncodedString()
  }

  /// Serializes the Base64-DER certificate array as JSON without escaping Base64 `/` characters.
  private static func encodeSubjectTokenJSON(_ certChain: [String]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let encoded = try encoder.encode(certChain)
    return String(decoding: encoded, as: UTF8.self)
  }
}
