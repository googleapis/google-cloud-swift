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

/// Temporary or permanent AWS IAM security credentials used to sign an AWS STS `GetCallerIdentity`
/// request under AWS Signature Version 4.
///
/// Both `description` and `debugDescription` redact `secretAccessKey` and `sessionToken`.
struct AWSSecurityCredentials: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  let accessKeyID: String
  let secretAccessKey: String
  let sessionToken: String?

  init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
    self.accessKeyID = accessKeyID
    self.secretAccessKey = secretAccessKey
    self.sessionToken = nonEmpty(sessionToken)
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    let tokenDesc = sessionToken == nil ? "nil" : "\"[redacted]\""
    return "AWSSecurityCredentials(accessKeyID: \(String(reflecting: accessKeyID)), "
      + "secretAccessKey: \"[redacted]\", sessionToken: \(tokenDesc))"
  }
}
