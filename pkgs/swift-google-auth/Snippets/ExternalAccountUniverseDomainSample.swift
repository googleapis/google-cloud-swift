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
import GoogleAuth

func configureCustomUniverseExternalAccountCredentials() throws -> Credentials {
  let customUniverse = "my-universe-domain.com"
  // Leaving tokenURL nil automatically derives https://sts.<universeDomain>/v1/token:
  let config = ExternalAccountConfig(
    credentialSource: .file(.init(path: "/var/run/secrets/tokens/gcp-ksa")),
    audience:
      "//iam.\(customUniverse)/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider",
    subjectTokenType: .jwt
  ).with {
    $0.universeDomain = customUniverse
  }
  return try Credentials(configuration: .externalAccount(config))
}
// snippet.hide

@main
struct SnippetRunner {
  static func main() throws {
    _ = try configureCustomUniverseExternalAccountCredentials()
  }
}
