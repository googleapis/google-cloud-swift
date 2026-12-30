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

  func writeWorkloadConfig(
    for certPair: TestX509PKI.CertPair,
    relativePath: String = "certificate_config.json",
    certFile: String = "leaf.pem",
    keyFile: String = "leaf.key"
  ) throws -> URL {
    let certURL = try writeFile(certFile, content: certPair.certificatePEM)
    let keyURL = try writeFile(keyFile, content: certPair.privateKeyPEM)
    return try writeWorkloadConfig(
      relativePath: relativePath,
      certPath: certURL.path,
      keyPath: keyURL.path
    )
  }
}
