// snippet.hide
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

// snippet.show
import Foundation
import GoogleAuth

func configureCertificateExternalAccountCredentials(mtlsTokenURL: URL) throws -> Credentials {
  // Programmatic X.509 mTLS callers pass the mTLS STS endpoint explicitly
  // (for example, `https://sts.mtls.googleapis.com/v1/token`).
  let certificateSource = ExternalAccountConfig.CertificateCredentialSource(
    configurationSource: .file("/etc/certs/certificate_config.json")
  ).with {
    $0.trustChainPath = "/etc/certs/trust_chain.pem"
  }
  let config = ExternalAccountConfig(
    credentialSource: .certificate(certificateSource),
    audience:
      "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/x509-provider",
    subjectTokenType: .mtls,
    tokenURL: mtlsTokenURL
  )
  return try Credentials(configuration: .externalAccount(config))
}
// snippet.hide

@main
struct SnippetRunner {
  static func main() throws {
    guard let mtlsTokenURL = URL(string: "https://sts.mtls.googleapis.com/v1/token") else {
      return
    }
    _ = try configureCertificateExternalAccountCredentials(mtlsTokenURL: mtlsTokenURL)
  }
}
