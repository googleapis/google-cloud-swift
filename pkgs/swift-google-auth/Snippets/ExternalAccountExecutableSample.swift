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

func configureExecutableExternalAccountCredentials() throws -> Credentials {
  // Running executable commands requires setting `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1`
  // in the process environment.
  let executableSource = ExternalAccountConfig.ExecutableCredentialSource(
    command: "/usr/local/bin/my-oidc-helper --format json"
  ).with {
    $0.timeout = .seconds(15)
    $0.outputFile = "/var/run/secrets/pluggable-auth-cache.json"
  }
  let config = ExternalAccountConfig(
    credentialSource: .executable(executableSource),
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
    _ = try configureExecutableExternalAccountCredentials()
  }
}
