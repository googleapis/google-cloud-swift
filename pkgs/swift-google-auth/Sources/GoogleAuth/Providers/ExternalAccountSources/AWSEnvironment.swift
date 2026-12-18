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

/// AWS region and security credentials parsed from process environment variables at the
/// `Credentials` initialization boundary.
///
/// Both `description` and `debugDescription` redact credential secrets via
/// `AWSSecurityCredentials`.
struct AWSEnvironment: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// AWS region parsed from `AWS_REGION` (falling back to `AWS_DEFAULT_REGION`).
  let region: String?

  /// AWS security credentials parsed from `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and
  /// optional `AWS_SESSION_TOKEN`. Present only when both access key and secret key are non-empty.
  let credentials: AWSSecurityCredentials?

  init(region: String? = nil, credentials: AWSSecurityCredentials? = nil) {
    self.region = nonEmpty(region)
    if let credentials, !credentials.accessKeyID.isEmpty, !credentials.secretAccessKey.isEmpty {
      self.credentials = credentials
    } else {
      self.credentials = nil
    }
  }

  init(environment: [String: String]) {
    self.region =
      nonEmpty(environment["AWS_REGION"]) ?? nonEmpty(environment["AWS_DEFAULT_REGION"])
    if let accessKeyID = nonEmpty(environment["AWS_ACCESS_KEY_ID"]),
      let secretAccessKey = nonEmpty(environment["AWS_SECRET_ACCESS_KEY"])
    {
      self.credentials = AWSSecurityCredentials(
        accessKeyID: accessKeyID,
        secretAccessKey: secretAccessKey,
        sessionToken: nonEmpty(environment["AWS_SESSION_TOKEN"])
      )
    } else {
      self.credentials = nil
    }
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "AWSEnvironment(region: \(String(reflecting: region)), "
      + "credentials: \(String(reflecting: credentials)))"
  }
}
