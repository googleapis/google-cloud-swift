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

struct TestX509CertPair: Sendable {
  let certificatePEM: String
  let privateKeyPEM: String
  let derData: Data
  let base64DER: String
  let nioCertificate: NIOSSLCertificate
  let nioPrivateKey: NIOSSLPrivateKey
}

struct TestX509PKI: Sendable {
  let rootCA: TestX509CertPair
  let intermediateCA: TestX509CertPair
  let leaf1: TestX509CertPair
  let leaf2: TestX509CertPair
  let untrustedLeaf: TestX509CertPair
  let serverCert: TestX509CertPair

  static func generate() throws -> TestX509PKI {
    let now = Date()
    let notBefore = now.addingTimeInterval(-3600)
    let notAfter = now.addingTimeInterval(3600)

    let rootKey = P256.Signing.PrivateKey()
    let rootName = try DistinguishedName {
      CommonName("Swift GoogleAuth Test Root CA")
    }
    let rootCert = try Certificate(
      version: .v3,
      serialNumber: .init(1),
      publicKey: .init(rootKey.publicKey),
      notValidBefore: notBefore,
      notValidAfter: notAfter,
      issuer: rootName,
      subject: rootName,
      extensions: try Certificate.Extensions {
        Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
        Critical(KeyUsage(keyCertSign: true, cRLSign: true))
      },
      issuerPrivateKey: .init(rootKey)
    )

    let intermediateKey = P256.Signing.PrivateKey()
    let intermediateName = try DistinguishedName {
      CommonName("Swift GoogleAuth Test Intermediate CA")
    }
    let intermediateCert = try Certificate(
      version: .v3,
      serialNumber: .init(2),
      publicKey: .init(intermediateKey.publicKey),
      notValidBefore: notBefore,
      notValidAfter: notAfter,
      issuer: rootName,
      subject: intermediateName,
      extensions: try Certificate.Extensions {
        Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
        Critical(KeyUsage(keyCertSign: true, cRLSign: true))
      },
      issuerPrivateKey: .init(rootKey)
    )

    // Pick a leaf1 certificate whose Base64-DER contains "/" so tests verify unescaped JSON
    // encoding without "\/" escaping.
    var leaf1Pair: TestX509CertPair?
    for serial in 100..<200 {
      let candidate = try makeLeaf(
        commonName: "workload-leaf-1",
        serialNumber: serial,
        notBefore: notBefore,
        notAfter: notAfter,
        issuerName: intermediateName,
        issuerKey: intermediateKey
      )
      if candidate.base64DER.contains("/") {
        leaf1Pair = candidate
        break
      }
    }
    let leaf1 =
      try leaf1Pair
      ?? makeLeaf(
        commonName: "workload-leaf-1",
        serialNumber: 100,
        notBefore: notBefore,
        notAfter: notAfter,
        issuerName: intermediateName,
        issuerKey: intermediateKey
      )

    let leaf2 = try makeLeaf(
      commonName: "workload-leaf-2",
      serialNumber: 201,
      notBefore: notBefore,
      notAfter: notAfter,
      issuerName: intermediateName,
      issuerKey: intermediateKey
    )

    let untrustedRootKey = P256.Signing.PrivateKey()
    let untrustedRootName = try DistinguishedName {
      CommonName("Untrusted Test Root CA")
    }
    let untrustedLeaf = try makeLeaf(
      commonName: "untrusted-workload-leaf",
      serialNumber: 301,
      notBefore: notBefore,
      notAfter: notAfter,
      issuerName: untrustedRootName,
      issuerKey: untrustedRootKey
    )

    let serverKey = P256.Signing.PrivateKey()
    let serverName = try DistinguishedName {
      CommonName("127.0.0.1")
    }
    let serverCert = try Certificate(
      version: .v3,
      serialNumber: .init(401),
      publicKey: .init(serverKey.publicKey),
      notValidBefore: notBefore,
      notValidAfter: notAfter,
      issuer: rootName,
      subject: serverName,
      extensions: try Certificate.Extensions {
        Critical(BasicConstraints.notCertificateAuthority)
        Critical(KeyUsage(digitalSignature: true, keyEncipherment: true))
        try ExtendedKeyUsage([.serverAuth])
        SubjectAlternativeNames([
          .ipAddress(ASN1OctetString(contentBytes: [127, 0, 0, 1][...])),
          .dnsName("localhost"),
        ])
      },
      issuerPrivateKey: .init(rootKey)
    )

    return try TestX509PKI(
      rootCA: makePair(cert: rootCert, key: rootKey),
      intermediateCA: makePair(cert: intermediateCert, key: intermediateKey),
      leaf1: leaf1,
      leaf2: leaf2,
      untrustedLeaf: untrustedLeaf,
      serverCert: makePair(cert: serverCert, key: serverKey)
    )
  }

  private static func makeLeaf(
    commonName: String,
    serialNumber: Int,
    notBefore: Date,
    notAfter: Date,
    issuerName: DistinguishedName,
    issuerKey: P256.Signing.PrivateKey
  ) throws -> TestX509CertPair {
    let key = P256.Signing.PrivateKey()
    let subject = try DistinguishedName {
      CommonName(commonName)
    }
    let cert = try Certificate(
      version: .v3,
      serialNumber: .init(serialNumber),
      publicKey: .init(key.publicKey),
      notValidBefore: notBefore,
      notValidAfter: notAfter,
      issuer: issuerName,
      subject: subject,
      extensions: try Certificate.Extensions {
        Critical(BasicConstraints.notCertificateAuthority)
        Critical(KeyUsage(digitalSignature: true))
        try ExtendedKeyUsage([.clientAuth])
      },
      issuerPrivateKey: .init(issuerKey)
    )
    return try makePair(cert: cert, key: key)
  }

  private static func makePair(
    cert: Certificate,
    key: P256.Signing.PrivateKey
  ) throws -> TestX509CertPair {
    var serializer = DER.Serializer()
    try cert.serialize(into: &serializer)
    let derData = Data(serializer.serializedBytes)
    let certPEM = try cert.serializeAsPEM().pemString
    let keyPEM = key.pemRepresentation
    let nioCert = try NIOSSLCertificate(bytes: Array(derData), format: .der)
    let nioKey = try NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem)
    return TestX509CertPair(
      certificatePEM: certPEM,
      privateKeyPEM: keyPEM,
      derData: derData,
      base64DER: derData.base64EncodedString(),
      nioCertificate: nioCert,
      nioPrivateKey: nioKey
    )
  }

  func makeClientBaseTLSConfiguration() -> TLSConfiguration {
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.trustRoots = .certificates([rootCA.nioCertificate])
    return tls
  }

  func makeClientTLSConfiguration(for certPair: TestX509CertPair) -> TLSConfiguration {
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
