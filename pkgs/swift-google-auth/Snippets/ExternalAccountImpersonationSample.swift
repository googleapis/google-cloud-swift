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

func configureImpersonatedExternalAccountCredentials() throws -> Credentials {
  let impersonation = ExternalAccountConfig.ServiceAccountImpersonation(
    target: .principal("workload-sa@my-project.iam.gserviceaccount.com")
  ).with {
    $0.lifetime = .seconds(1800)
  }
  let config = ExternalAccountConfig(
    credentialSource: .file(.init(path: "/var/run/secrets/tokens/gcp-ksa")),
    audience:
      "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider",
    subjectTokenType: .jwt
  ).with {
    $0.quotaProjectID = "my-billing-project"
    $0.serviceAccountImpersonation = impersonation
  }
  return try Credentials(configuration: .externalAccount(config))
}
// snippet.hide

@main
struct SnippetRunner {
  static func main() throws {
    _ = try configureImpersonatedExternalAccountCredentials()
  }
}
