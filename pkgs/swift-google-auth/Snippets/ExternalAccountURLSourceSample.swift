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

func configureURLExternalAccountCredentials(metadataURL: URL) throws -> Credentials {
  // For example, Azure IMDS:
  // `http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01`
  let urlSource = ExternalAccountConfig.URLCredentialSource(url: metadataURL).with {
    $0.headers = ["Metadata": "True"]
    $0.format = .json(subjectTokenFieldName: "access_token")
  }
  let config = ExternalAccountConfig(
    credentialSource: .url(urlSource),
    audience:
      "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider",
    subjectTokenType: .jwt
  )
  return try Credentials(configuration: .externalAccount(config))
}
// snippet.hide

@main
struct SnippetRunner {
  static func main() throws {
    guard
      let imdsURL = URL(
        string: "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01"
      )
    else {
      return
    }
    _ = try configureURLExternalAccountCredentials(metadataURL: imdsURL)
  }
}
