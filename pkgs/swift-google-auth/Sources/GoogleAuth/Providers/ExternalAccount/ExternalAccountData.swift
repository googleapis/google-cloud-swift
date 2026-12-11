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

/// Decodable representation of an [AIP-4117](https://google.aip.dev/auth/4117)
/// `"type": "external_account"` JSON credential configuration file.
///
/// Both `description` and `debugDescription` redact `clientSecret` and `credentialSource.headers`
/// values so secrets are never leaked through Swift mirror reflection.
struct ExternalAccountData: Sendable, Decodable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// Optional service account impersonation metadata inside an external account JSON file.
  struct ServiceAccountImpersonationInfo: Sendable, Decodable {
    let tokenLifetimeSeconds: Int?

    enum CodingKeys: String, CodingKey {
      case tokenLifetimeSeconds = "token_lifetime_seconds"
    }
  }

  /// Subject token extraction format inside `credential_source.format`.
  struct Format: Sendable, Decodable {
    let type: String?
    let subjectTokenFieldName: String?

    enum CodingKeys: String, CodingKey {
      case type
      case subjectTokenFieldName = "subject_token_field_name"
    }
  }

  /// Executable (Pluggable Auth) configuration inside `credential_source.executable`.
  struct ExecutableInfo: Sendable, Decodable {
    let command: String?
    let timeoutMillis: Int?
    let outputFile: String?

    enum CodingKeys: String, CodingKey {
      case command
      case timeoutMillis = "timeout_millis"
      case outputFile = "output_file"
    }
  }

  /// X.509 certificate configuration inside `credential_source.certificate`.
  struct CertificateInfo: Sendable, Decodable {
    let useDefaultCertificateConfig: Bool?
    let certificateConfigLocation: String?
    let trustChainPath: String?

    enum CodingKeys: String, CodingKey {
      case useDefaultCertificateConfig = "use_default_certificate_config"
      case certificateConfigLocation = "certificate_config_location"
      case trustChainPath = "trust_chain_path"
    }
  }

  /// Raw `credential_source` object from an external account JSON file.
  struct CredentialSourceData: Sendable, Decodable, CustomStringConvertible,
    CustomDebugStringConvertible
  {
    let file: String?
    let url: String?
    let headers: [String: String]?
    let format: Format?
    let environmentID: String?
    let regionURL: String?
    let regionalCredVerificationURL: String?
    let imdsv2SessionTokenURL: String?
    let executable: ExecutableInfo?
    let certificate: CertificateInfo?

    enum CodingKeys: String, CodingKey {
      case file
      case url
      case headers
      case format
      case environmentID = "environment_id"
      case regionURL = "region_url"
      case regionalCredVerificationURL = "regional_cred_verification_url"
      case imdsv2SessionTokenURL = "imdsv2_session_token_url"
      case executable
      case certificate
    }

    var description: String {
      debugDescription
    }

    var debugDescription: String {
      let headersDesc: String
      if let headers, !headers.isEmpty {
        let pairs = headers.keys.sorted().map {
          "\(String(reflecting: $0)): \"[redacted]\""
        }.joined(separator: ", ")
        headersDesc = "[\(pairs)]"
      } else if headers != nil {
        headersDesc = "[:]"
      } else {
        headersDesc = "nil"
      }
      return "CredentialSourceData(file: \(String(reflecting: file)), "
        + "url: \(String(reflecting: url)), headers: \(headersDesc), "
        + "environmentID: \(String(reflecting: environmentID)))"
    }
  }

  let type: String?
  let audience: String?
  let subjectTokenType: String?
  let tokenURL: String?
  let credentialSource: CredentialSourceData?
  let quotaProjectID: String?
  let workforcePoolUserProject: String?
  let clientID: String?
  let clientSecret: String?
  let serviceAccountImpersonationURL: String?
  let serviceAccountImpersonation: ServiceAccountImpersonationInfo?
  let universeDomain: String?

  enum CodingKeys: String, CodingKey {
    case type
    case audience
    case subjectTokenType = "subject_token_type"
    case tokenURL = "token_url"
    case credentialSource = "credential_source"
    case quotaProjectID = "quota_project_id"
    case workforcePoolUserProject = "workforce_pool_user_project"
    case clientID = "client_id"
    case clientSecret = "client_secret"
    case serviceAccountImpersonationURL = "service_account_impersonation_url"
    case serviceAccountImpersonation = "service_account_impersonation"
    case universeDomain = "universe_domain"
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "ExternalAccountData(type: \(String(reflecting: type)), "
      + "audience: \(String(reflecting: audience)), "
      + "subjectTokenType: \(String(reflecting: subjectTokenType)), "
      + "tokenURL: \(String(reflecting: tokenURL)), "
      + "clientID: \(String(reflecting: clientID)), "
      + "clientSecret: \"[redacted]\", "
      + "credentialSource: \(String(reflecting: credentialSource)), "
      + "universeDomain: \(String(reflecting: universeDomain)))"
  }
}
