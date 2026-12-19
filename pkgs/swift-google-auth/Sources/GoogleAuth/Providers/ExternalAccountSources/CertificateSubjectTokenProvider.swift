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

/// A `SubjectTokenProvider` implementing [AIP-4117](https://google.aip.dev/auth/4117)
/// X.509 certificate (mTLS) Workload Identity Federation credentials.
///
/// Re-reads the workload certificate configuration (`certificate_config.json`), leaf certificate,
/// private key, and optional trust chain on each refresh so rotated workload certificates are
/// picked up automatically. Omits `environment` from `description`/`debugDescription` and never
/// interpolates raw PEM or private key bytes into error messages.
struct CertificateSubjectTokenProvider: MTLSSubjectTokenProvider,
  CustomStringConvertible, CustomDebugStringConvertible
{
  /// Selects where `certificate_config.json` is resolved from.
  enum ConfigurationSource: Sendable, Hashable {
    case defaultConfiguration
    case file(String)
  }

  private struct IgnoredJSONValue: Decodable {
    init(from decoder: any Decoder) throws {}
  }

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
      let pkcs11: IgnoredJSONValue?
      let windowsStore: IgnoredJSONValue?
      let macosKeychain: IgnoredJSONValue?

      enum CodingKeys: String, CodingKey {
        case workload
        case pkcs11
        case windowsStore = "windows_store"
        case macosKeychain = "macos_keychain"
      }
    }

    let certConfigs: CertConfigs?
    let libs: IgnoredJSONValue?

    enum CodingKeys: String, CodingKey {
      case certConfigs = "cert_configs"
      case libs
    }
  }

  private enum PrivateKeyPassphraseError: Error {
    case encryptedKeyNotSupported
  }

  /// Where to locate `certificate_config.json`.
  let configurationSource: ConfigurationSource

  /// Optional filesystem path to a PEM-encoded intermediate trust chain file.
  let trustChainPath: String?

  private let environment: [String: String]
  private let maxFileSize: Int
  private let baseTLSConfiguration: TLSConfiguration

  init(
    configurationSource: ConfigurationSource = .defaultConfiguration,
    trustChainPath: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    maxFileSize: Int = FileSubjectTokenProvider.defaultMaxFileSize,
    baseTLSConfiguration: TLSConfiguration = .makeClientConfiguration()
  ) throws {
    if case let .file(path) = configurationSource, path.isEmpty {
      throw CredentialsError.parseError(
        "Certificate credential source configuration path must not be empty"
      )
    }
    guard maxFileSize > 0 else {
      throw CredentialsError.parseError(
        "Certificate credential source maxFileSize must be positive"
      )
    }
    self.configurationSource = configurationSource
    self.trustChainPath = nonEmpty(trustChainPath)
    self.environment = environment
    self.maxFileSize = maxFileSize
    self.baseTLSConfiguration = baseTLSConfiguration
  }

  func subjectToken() async throws -> String {
    try await subjectTokenWithTLSConfiguration().subjectToken
  }

  func subjectTokenWithTLSConfiguration() async throws -> (
    subjectToken: String,
    tlsConfiguration: TLSConfiguration
  ) {
    let keyPair = try await loadWorkloadKeyPair()
    let encodedLeaf = try Self.encodeCertificateDERBase64(
      keyPair.leaf,
      context: "workload leaf certificate"
    )

    var certChain = [encodedLeaf]
    if let trustChainPath {
      let resolvedTrustPath = expandLeadingTilde(trustChainPath, environment: environment)
      let trustData = try await FileSubjectTokenProvider.readBoundedFileAsync(
        atPath: resolvedTrustPath,
        maxFileSize: maxFileSize,
        description: "workload certificate trust chain file"
      )
      if trustData.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) {
        let trustCertificates = try Self.parsePEMCertificates(
          from: trustData,
          context: "workload certificate trust chain file"
        )
        for (index, certificate) in trustCertificates.enumerated() {
          let encoded = try Self.encodeCertificateDERBase64(
            certificate,
            context: "workload trust chain certificate"
          )
          if index == 0 {
            if encoded != encodedLeaf {
              certChain.append(encoded)
            }
          } else {
            guard encoded != encodedLeaf else {
              throw CredentialsError.parseError(
                "The leaf certificate must appear first in the trust chain file if included"
              )
            }
            certChain.append(encoded)
          }
        }
      }
    }

    let subjectToken = try Self.encodeSubjectTokenJSON(certChain)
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
      + "configurationSource: \(String(reflecting: configurationSource)), "
      + "trustChainPath: \(String(reflecting: trustChainPath)))"
  }

  private func resolveConfigurationPath() throws -> String {
    switch configurationSource {
    case .defaultConfiguration:
      guard let resolved = resolveWellKnownCertificateConfigPath(environment: environment) else {
        throw CredentialsError.parseError(
          "Could not resolve default workload certificate configuration path; "
            + "set GOOGLE_API_CERTIFICATE_CONFIG, CLOUDSDK_CONFIG, or HOME"
        )
      }
      return resolved
    case let .file(path):
      return expandLeadingTilde(path, environment: environment)
    }
  }

  private func loadWorkloadKeyPair() async throws -> (
    leaf: NIOSSLCertificate,
    certificates: [NIOSSLCertificate],
    privateKey: NIOSSLPrivateKey
  ) {
    let configPath = try resolveConfigurationPath()
    let configData = try await FileSubjectTokenProvider.readBoundedFileAsync(
      atPath: configPath,
      maxFileSize: maxFileSize,
      description: "workload certificate configuration file"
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
      let hasECPSection =
        certConfigs.pkcs11 != nil
        || certConfigs.windowsStore != nil
        || certConfigs.macosKeychain != nil
      if hasECPSection || configDoc.libs != nil {
        throw CredentialsError.notSupported(
          "Enterprise Certificate Proxy (ECP) certificate configurations are not supported; "
            + "expected 'cert_configs.workload'"
        )
      }
      throw CredentialsError.parseError(
        "Missing 'cert_configs.workload' in workload certificate configuration file '\(configPath)'"
      )
    }

    guard let rawCertPath = nonEmpty(workload.certPath) else {
      throw CredentialsError.parseError(
        "Missing or empty 'cert_path' in workload certificate configuration file '\(configPath)'"
      )
    }
    guard let rawKeyPath = nonEmpty(workload.keyPath) else {
      throw CredentialsError.parseError(
        "Missing or empty 'key_path' in workload certificate configuration file '\(configPath)'"
      )
    }

    let certPath = expandLeadingTilde(rawCertPath, environment: environment)
    let keyPath = expandLeadingTilde(rawKeyPath, environment: environment)

    let certData = try await FileSubjectTokenProvider.readBoundedFileAsync(
      atPath: certPath,
      maxFileSize: maxFileSize,
      description: "workload leaf certificate file"
    )
    let certificates = try Self.parsePEMCertificates(
      from: certData,
      context: "workload leaf certificate file"
    )
    guard let leaf = certificates.first else {
      throw CredentialsError.parseError(
        "No X.509 certificates found in workload leaf certificate file"
      )
    }

    let keyData = try await FileSubjectTokenProvider.readBoundedFileAsync(
      atPath: keyPath,
      maxFileSize: maxFileSize,
      description: "workload private key file"
    )
    guard !keyData.isEmpty else {
      throw CredentialsError.parseError(
        "Empty PEM private key data in workload private key file"
      )
    }
    let privateKey: NIOSSLPrivateKey
    do {
      // Supply a throwing passphrase callback so encrypted private keys fail fast instead of
      // triggering BoringSSL's default stdin prompt.
      privateKey = try NIOSSLPrivateKey(bytes: Array(keyData), format: .pem) {
        (_: NIOSSLPassphraseSetter<[UInt8]>) in
        throw PrivateKeyPassphraseError.encryptedKeyNotSupported
      }
    } catch {
      throw CredentialsError.parseError(
        "Failed to load unencrypted PEM private key from workload private key file"
      )
    }

    return (leaf: leaf, certificates: certificates, privateKey: privateKey)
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
    _ certificate: NIOSSLCertificate,
    context: String
  ) throws -> String {
    do {
      let derBytes = try certificate.toDERBytes()
      return Data(derBytes).base64EncodedString()
    } catch {
      throw CredentialsError.parseError("Failed to DER-encode \(context)")
    }
  }

  private static func encodeSubjectTokenJSON(_ certChain: [String]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    do {
      let encoded = try encoder.encode(certChain)
      guard let jsonString = String(data: encoded, encoding: .utf8) else {
        throw CredentialsError.parseError("Failed to encode X.509 subject token JSON as UTF-8")
      }
      return jsonString
    } catch let error as CredentialsError {
      throw error
    } catch {
      throw CredentialsError.parseError("Failed to encode X.509 subject token JSON")
    }
  }
}
