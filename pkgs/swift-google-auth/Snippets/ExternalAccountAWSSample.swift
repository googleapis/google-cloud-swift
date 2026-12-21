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

func configureAWSExternalAccountCredentials(
  regionURL: URL,
  securityCredentialsURL: URL,
  imdsV2SessionTokenURL: URL
) throws -> Credentials {
  // Configure EC2 IMDSv2 metadata endpoints when AWS environment variables are not set
  // (for example, `http://169.254.169.254/latest/meta-data/placement/availability-zone`,
  // `http://169.254.169.254/latest/meta-data/iam/security-credentials`, and
  // `http://169.254.169.254/latest/api/token`). Workloads with `AWS_REGION`,
  // `AWS_ACCESS_KEY_ID`, and `AWS_SECRET_ACCESS_KEY` set can pass `.aws()` directly.
  let awsSource = ExternalAccountConfig.AWSCredentialSource().with {
    $0.regionURL = regionURL
    $0.securityCredentialsURL = securityCredentialsURL
    $0.imdsV2SessionTokenURL = imdsV2SessionTokenURL
  }
  let config = ExternalAccountConfig(
    credentialSource: .aws(awsSource),
    audience:
      "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/aws-provider",
    subjectTokenType: .aws4Request
  )
  return try Credentials(configuration: .externalAccount(config))
}
// snippet.hide

@main
struct SnippetRunner {
  static func main() throws {
    guard
      let regionURL = URL(
        string: "http://169.254.169.254/latest/meta-data/placement/availability-zone"
      ),
      let credsURL = URL(
        string: "http://169.254.169.254/latest/meta-data/iam/security-credentials"
      ),
      let imdsV2URL = URL(string: "http://169.254.169.254/latest/api/token")
    else {
      return
    }
    _ = try configureAWSExternalAccountCredentials(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      imdsV2SessionTokenURL: imdsV2URL
    )
  }
}
