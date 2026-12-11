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

struct CustomOIDCSubjectTokenProvider: SubjectTokenProvider {
  let idToken: String

  func subjectToken() async throws -> String {
    idToken
  }
}

func configureExternalAccountCredentials(
  idToken: String,
  regionalTokenURL: URL
) throws {
  let provider = CustomOIDCSubjectTokenProvider(idToken: idToken)
  let audience =
    "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider"

  // Uses https://sts.googleapis.com/v1/token automatically in the default universe:
  let defaultConfig = ExternalAccountConfig(
    credentialSource: .programmatic(subjectTokenProvider: provider),
    audience: audience,
    subjectTokenType: .idToken
  )
  _ = try Credentials(configuration: .externalAccount(defaultConfig))

  // In a custom universe, audience is sent verbatim to match the provider's expected `aud` claim,
  // while leaving tokenURL nil derives https://sts.<universeDomain>/v1/token:
  let customUniverse = "my-universe-domain.com"
  let customUniverseConfig = ExternalAccountConfig(
    credentialSource: .programmatic(subjectTokenProvider: provider),
    audience:
      "//iam.\(customUniverse)/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider",
    subjectTokenType: .idToken
  ).with {
    $0.universeDomain = customUniverse
  }
  _ = try Credentials(configuration: .externalAccount(customUniverseConfig))

  // Override tokenURL explicitly when targeting a regional or Private Service Connect STS endpoint:
  let regionalConfig = ExternalAccountConfig(
    credentialSource: .programmatic(subjectTokenProvider: provider),
    audience: audience,
    subjectTokenType: .idToken
  ).with {
    $0.tokenURL = regionalTokenURL
  }
  _ = try Credentials(configuration: .externalAccount(regionalConfig))

  // Impersonate a Google Cloud service account after STS token exchange:
  let impersonatedConfig = ExternalAccountConfig(
    credentialSource: .programmatic(subjectTokenProvider: provider),
    audience: audience,
    subjectTokenType: .idToken
  ).with {
    $0.quotaProjectID = "my-billing-project"
    $0.serviceAccountImpersonation = .init(
      targetPrincipal: "workload-sa@my-project.iam.gserviceaccount.com"
    ).with {
      $0.lifetime = .seconds(1800)
    }
  }
  _ = try Credentials(configuration: .externalAccount(impersonatedConfig))

  // File-sourced credentials (for example, a Kubernetes projected service account token):
  let fileConfig = ExternalAccountConfig(
    credentialSource: .file(
      .init(path: "/var/run/secrets/tokens/gcp-ksa").with {
        $0.format = .text
      }
    ),
    audience: audience,
    subjectTokenType: .jwt
  )
  _ = try Credentials(configuration: .externalAccount(fileConfig))

  // URL-sourced credentials (for example, Azure IMDS returning a JSON token payload):
  if let imdsURL = URL(
    string: "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01"
  ) {
    let urlConfig = ExternalAccountConfig(
      credentialSource: .url(
        .init(url: imdsURL).with {
          $0.headers = ["Metadata": "True"]
          $0.format = .json(subjectTokenFieldName: "access_token")
        }
      ),
      audience: audience,
      subjectTokenType: .jwt
    )
    _ = try Credentials(configuration: .externalAccount(urlConfig))
  }

  // Load an external_account JSON configuration (e.g. from gcloud) and apply optional overrides:
  let externalAccountJSON = Data(
    """
    {
      "type": "external_account",
      "audience": "\(audience)",
      "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
      "credential_source": {
        "file": "/var/run/secrets/tokens/gcp-ksa"
      }
    }
    """.utf8
  )
  let jsonConfig = try ExternalAccountConfig(configurationJSON: externalAccountJSON).with {
    $0.quotaProjectID = "my-billing-project"
  }
  _ = try Credentials(configuration: .externalAccount(jsonConfig))

  // AWS Workload Identity Federation (aws1) with IMDSv2 session token support:
  if let regionURL = URL(
    string: "http://169.254.169.254/latest/meta-data/placement/availability-zone"
  ),
    let credsURL = URL(
      string: "http://169.254.169.254/latest/meta-data/iam/security-credentials"
    ),
    let imdsv2URL = URL(string: "http://169.254.169.254/latest/api/token")
  {
    let awsConfig = ExternalAccountConfig(
      credentialSource: .aws(
        .init().with {
          $0.regionURL = regionURL
          $0.securityCredentialsURL = credsURL
          $0.imdsv2SessionTokenURL = imdsv2URL
        }
      ),
      audience: audience,
      subjectTokenType: .aws4Request
    )
    _ = try Credentials(configuration: .externalAccount(awsConfig))
  }

  // Executable-sourced (Pluggable Auth) credentials (requires
  // GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1 in the process environment):
  let executableConfig = ExternalAccountConfig(
    credentialSource: .executable(
      .init(command: "/usr/local/bin/my-oidc-helper --format json").with {
        $0.timeout = .seconds(15)
        $0.outputFile = "/var/run/secrets/pluggable-auth-cache.json"
      }
    ),
    audience: audience,
    subjectTokenType: .jwt
  )
  _ = try Credentials(configuration: .externalAccount(executableConfig))
}
// snippet.hide

@main
struct SnippetRunner {
  static func main() throws {
    guard let regionalURL = URL(string: "https://sts.us-central1.rep.googleapis.com/v1/token")
    else {
      return
    }
    try configureExternalAccountCredentials(
      idToken: "[placeholder]",
      regionalTokenURL: regionalURL
    )
  }
}
