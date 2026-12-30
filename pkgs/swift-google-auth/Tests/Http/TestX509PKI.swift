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

import Crypto
import Foundation
import NIOSSL
import SwiftASN1
import X509

struct TestX509PKI: Sendable {
  struct CertPair: Sendable {
    let certificatePEM: String
    let privateKeyPEM: String
    let derData: Data
    let base64DER: String
    let nioCertificate: NIOSSLCertificate
    let nioPrivateKey: NIOSSLPrivateKey
  }

  private struct Issued {
    let pair: CertPair
    let name: DistinguishedName
    let key: P256.Signing.PrivateKey
  }

  private static let cached = Result { try generate() }

  let rootCA: CertPair
  let intermediateCA: CertPair
  let leaf1: CertPair
  let leaf2: CertPair
  let untrustedLeaf: CertPair
  let serverCert: CertPair

  /// Returns a process-wide shared PKI so tests avoid regenerating keys on every case.
  static func shared() throws -> TestX509PKI {
    try cached.get()
  }

  static func generate() throws -> TestX509PKI {
    let now = Date()
    let validity = now.addingTimeInterval(-3600)...now.addingTimeInterval(3600)

    let root = try issueCert(
      commonName: "Swift GoogleAuth Test Root CA",
      serial: 1,
      validity: validity,
      extensions: caExtensions(maxPathLength: nil)
    )
    let intermediate = try issueCert(
      commonName: "Swift GoogleAuth Test Intermediate CA",
      serial: 2,
      validity: validity,
      issuer: root,
      extensions: caExtensions(maxPathLength: 0)
    )
    let clientExtensions = try Certificate.Extensions {
      Critical(BasicConstraints.notCertificateAuthority)
      Critical(KeyUsage(digitalSignature: true))
      try ExtendedKeyUsage([.clientAuth])
    }

    // Pick a leaf1 whose Base64-DER contains "/" so tests verify unescaped JSON encoding.
    var leaf1: CertPair?
    for serial in 100..<200 {
      let candidate = try issueCert(
        commonName: "workload-leaf-1",
        serial: serial,
        validity: validity,
        issuer: intermediate,
        extensions: clientExtensions
      ).pair
      if candidate.base64DER.contains("/") {
        leaf1 = candidate
        break
      }
    }
    let resolvedLeaf1 =
      try leaf1
      ?? issueCert(
        commonName: "workload-leaf-1",
        serial: 100,
        validity: validity,
        issuer: intermediate,
        extensions: clientExtensions
      ).pair

    let leaf2 = try issueCert(
      commonName: "workload-leaf-2",
      serial: 201,
      validity: validity,
      issuer: intermediate,
      extensions: clientExtensions
    ).pair

    let untrustedRoot = try issueCert(
      commonName: "Untrusted Test Root CA",
      serial: 300,
      validity: validity,
      extensions: caExtensions(maxPathLength: nil)
    )
    let untrustedLeaf = try issueCert(
      commonName: "untrusted-workload-leaf",
      serial: 301,
      validity: validity,
      issuer: untrustedRoot,
      extensions: clientExtensions
    ).pair

    let server = try issueCert(
      commonName: "127.0.0.1",
      serial: 401,
      validity: validity,
      issuer: root,
      extensions: try Certificate.Extensions {
        Critical(BasicConstraints.notCertificateAuthority)
        Critical(KeyUsage(digitalSignature: true, keyEncipherment: true))
        try ExtendedKeyUsage([.serverAuth])
        SubjectAlternativeNames([
          .ipAddress(ASN1OctetString(contentBytes: [127, 0, 0, 1][...])),
          .dnsName("localhost"),
        ])
      }
    ).pair

    return TestX509PKI(
      rootCA: root.pair,
      intermediateCA: intermediate.pair,
      leaf1: resolvedLeaf1,
      leaf2: leaf2,
      untrustedLeaf: untrustedLeaf,
      serverCert: server
    )
  }

  private static func caExtensions(maxPathLength: Int?) throws -> Certificate.Extensions {
    try Certificate.Extensions {
      Critical(BasicConstraints.isCertificateAuthority(maxPathLength: maxPathLength))
      Critical(KeyUsage(keyCertSign: true, cRLSign: true))
    }
  }

  private static func issueCert(
    commonName: String,
    serial: Int,
    validity: ClosedRange<Date>,
    issuer: Issued? = nil,
    extensions: Certificate.Extensions
  ) throws -> Issued {
    let key = P256.Signing.PrivateKey()
    let subject = try DistinguishedName { CommonName(commonName) }
    let cert = try Certificate(
      version: .v3,
      serialNumber: .init(serial),
      publicKey: .init(key.publicKey),
      notValidBefore: validity.lowerBound,
      notValidAfter: validity.upperBound,
      issuer: issuer?.name ?? subject,
      subject: subject,
      extensions: extensions,
      issuerPrivateKey: .init(issuer?.key ?? key)
    )
    var serializer = DER.Serializer()
    try cert.serialize(into: &serializer)
    let derData = Data(serializer.serializedBytes)
    let keyPEM = key.pemRepresentation
    let pair = CertPair(
      certificatePEM: try cert.serializeAsPEM().pemString,
      privateKeyPEM: keyPEM,
      derData: derData,
      base64DER: derData.base64EncodedString(),
      nioCertificate: try NIOSSLCertificate(bytes: Array(derData), format: .der),
      nioPrivateKey: try NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem)
    )
    return Issued(pair: pair, name: subject, key: key)
  }

  func makeClientBaseTLSConfiguration() -> TLSConfiguration {
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.trustRoots = .certificates([rootCA.nioCertificate])
    return tls
  }

  func makeClientTLSConfiguration(for certPair: CertPair) -> TLSConfiguration {
    var tls = makeClientBaseTLSConfiguration()
    tls.certificateChain = [.certificate(certPair.nioCertificate)]
    tls.privateKey = .privateKey(certPair.nioPrivateKey)
    return tls
  }

  func makeMTLSServerTLSConfiguration() -> TLSConfiguration {
    var tls = TLSConfiguration.makeServerConfiguration(
      certificateChain: [.certificate(serverCert.nioCertificate)],
      privateKey: .privateKey(serverCert.nioPrivateKey)
    )
    tls.trustRoots = .certificates([rootCA.nioCertificate, intermediateCA.nioCertificate])
    tls.certificateVerification = .noHostnameVerification
    return tls
  }
}
