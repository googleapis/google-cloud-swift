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

import AsyncHTTPClient
import Foundation
import GoogleWKT
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite struct ExternalAccountJSONTests {
  private static let workloadAudience =
    "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id"
  private static let workforceAudience =
    "//iam.googleapis.com/locations/global/workforcePools/wpool/providers/wprov"
  private static let impersonationURL =
    "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/"
    + "sa@proj.iam.gserviceaccount.com:generateAccessToken"

  @Test("Parses full file-sourced external_account JSON payload")
  func parsesFullFileSourcedJSON() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workforceAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:id_token",
        "token_url": "https://sts.us-central1.rep.googleapis.com/v1/token",
        "quota_project_id": "billing-proj",
        "workforce_pool_user_project": "workforce-proj",
        "client_id": "oauth-client-id",
        "client_secret": "oauth-client-secret",
        "service_account_impersonation_url": "\(Self.impersonationURL)",
        "service_account_impersonation": {
          "token_lifetime_seconds": 1800
        },
        "universe_domain": "apis-tpclp.goog",
        "credential_source": {
          "file": "/var/run/secrets/tokens/gcp-ksa",
          "format": {
            "type": "json",
            "subject_token_field_name": "id_token"
          }
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    #expect(config.audience == Self.workforceAudience)
    #expect(config.subjectTokenType == .idToken)
    #expect(
      config.tokenURL?.absoluteString == "https://sts.us-central1.rep.googleapis.com/v1/token"
    )
    #expect(config.quotaProjectID == "billing-proj")
    #expect(config.workforcePoolUserProject == "workforce-proj")
    #expect(
      config.clientAuthentication
        == ClientAuthentication(clientID: "oauth-client-id", clientSecret: "oauth-client-secret")
    )
    #expect(config.universeDomain == "apis-tpclp.goog")

    let expectedImpURL = try #require(URL(string: Self.impersonationURL))
    #expect(
      config.serviceAccountImpersonation
        == ExternalAccountConfig.ServiceAccountImpersonation(target: .url(expectedImpURL)).with {
          $0.lifetime = .seconds(1800)
        }
    )

    if case let .file(fileSource) = config.credentialSource {
      #expect(fileSource.path == "/var/run/secrets/tokens/gcp-ksa")
      #expect(fileSource.format == .json(subjectTokenFieldName: "id_token"))
    } else {
      Issue.record("Expected .file credential source")
    }
  }

  @Test("Parses URL-sourced external_account JSON with headers and omitted token_url")
  func parsesURLSourcedJSONWithOmittedTokenURL() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "token_url": "",
        "client_id": "public-client-id",
        "service_account_impersonation": {
          "token_lifetime_seconds": 900
        },
        "credential_source": {
          "url": "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01",
          "headers": {
            "Metadata": "True"
          },
          "format": {
            "type": "JSON",
            "subject_token_field_name": "access_token"
          }
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    #expect(config.tokenURL == nil)
    #expect(config.serviceAccountImpersonation == nil)
    #expect(
      config.clientAuthentication == ClientAuthentication(clientID: "public-client-id")
    )
    if case let .url(urlSource) = config.credentialSource {
      #expect(
        urlSource.url.absoluteString
          == "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01"
      )
      #expect(urlSource.headers == ["Metadata": "True"])
      #expect(urlSource.format == .json(subjectTokenFieldName: "access_token"))
    } else {
      Issue.record("Expected .url credential source")
    }
  }

  @Test("Ignores empty url string alongside file credential_source")
  func ignoresEmptyURLPlaceholderAlongsideFileSource() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "credential_source": {
          "file": "/tmp/preferred-token",
          "url": "",
          "format": {}
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    if case let .file(fileSource) = config.credentialSource {
      #expect(fileSource.path == "/tmp/preferred-token")
      #expect(fileSource.format == .text)
    } else {
      Issue.record("Expected .file credential source when url is empty")
    }
  }

  @Test("Ignores empty file string alongside url credential_source")
  func ignoresEmptyFilePlaceholderAlongsideURLSource() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "credential_source": {
          "file": "",
          "url": "https://idp.example.com/token"
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    if case let .url(urlSource) = config.credentialSource {
      #expect(urlSource.url.absoluteString == "https://idp.example.com/token")
      #expect(urlSource.format == .text)
    } else {
      Issue.record("Expected .url credential source when file is empty")
    }
  }

  @Test(
    "Rejects ambiguous external_account credential_source combinations with parseError",
    arguments: [
      #"{"file":"/tmp/token","url":"https://idp.example.com/token"}"#,
      #"{"file":"/tmp/token","certificate":{"use_default_certificate_config":true}}"#,
      #"{"url":"https://idp.example.com/token","certificate":{"use_default_certificate_config":true}}"#,
      #"{"environment_id":"aws1","file":"/tmp/token"}"#,
      #"{"environment_id":"aws1","url":"http://169.254.169.254/latest/meta-data/iam/security-credentials","file":"/tmp/token"}"#,
      #"{"environment_id":"aws1","certificate":{"use_default_certificate_config":true}}"#,
    ]
  )
  func rejectsAmbiguousCredentialSources(sourceJSON: String) {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "credential_source": \(sourceJSON)
      }
      """

    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Preserves explicit token_url verbatim even with custom universe_domain")
  func explicitTokenURLInJSONIsPreservedVerbatim() async throws {
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("swift-google-auth-json-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    try Data("json-file-subject-token\n".utf8).write(to: fileURL)

    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "token_url": "https://sts.googleapis.com/v1/token",
        "universe_domain": "apis-tpclp.goog",
        "quota_project_id": "json-quota",
        "credential_source": {
          "file": "\(fileURL.path)"
        }
      }
      """

    let stsResponse = TokenResponse(
      accessToken: "mock-fixed-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let mock = MockHTTPClient([
      { request in
        // Explicit token_url from JSON must be sent verbatim without universe substitution.
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    #expect(try await creds.universeDomain() == "apis-tpclp.goog")
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-fixed-sts-token")
    #expect(headers["x-goog-user-project"] == "json-quota")
  }

  @Test("Omitted token_url in JSON derives STS URL from universe_domain")
  func omittedTokenURLDerivesSTSFromUniverseDomain() async throws {
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("swift-google-auth-ud-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    try Data("custom-universe-token\n".utf8).write(to: fileURL)

    let customUniverse = "apis-tpclp.goog"
    let fixedImpURL =
      "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/"
      + "sa@proj.iam.gserviceaccount.com:generateAccessToken"
    let json = """
      {
        "type": "external_account",
        "audience": "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "universe_domain": "\(customUniverse)",
        "quota_project_id": "custom-quota",
        "service_account_impersonation_url": "\(fixedImpURL)",
        "credential_source": {
          "file": "\(fileURL.path)"
        }
      }
      """

    let stsResponse = TokenResponse(
      accessToken: "mock-ud-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-ud-iam-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.\(customUniverse)/v1/token")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.url == fixedImpURL)
        #expect(request.headers["Authorization"] == ["Bearer mock-ud-sts-token"])
        #expect(request.headers["x-goog-user-project"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-ud-iam-token")
    #expect(headers["x-goog-user-project"] == "custom-quota")
    #expect(try await creds.universeDomain() == customUniverse)
  }

  @Test("Parses aws1 external_account JSON into AWSCredentialSource")
  func parsesAWS1ExternalAccountJSON() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "credential_source": {
          "environment_id": "aws1",
          "region_url": "http://169.254.169.254/latest/meta-data/placement/availability-zone",
          "url": "http://169.254.169.254/latest/meta-data/iam/security-credentials",
          "regional_cred_verification_url": "https://sts-fips.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15",
          "imdsv2_session_token_url": "http://169.254.169.254/latest/api/token"
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    #expect(config.subjectTokenType == .aws4Request)
    guard case let .aws(awsSource) = config.credentialSource else {
      Issue.record("Expected .aws credential source")
      return
    }
    #expect(
      awsSource.regionURL?.absoluteString
        == "http://169.254.169.254/latest/meta-data/placement/availability-zone"
    )
    #expect(
      awsSource.securityCredentialsURL?.absoluteString
        == "http://169.254.169.254/latest/meta-data/iam/security-credentials"
    )
    #expect(
      awsSource.imdsV2SessionTokenURL?.absoluteString
        == "http://169.254.169.254/latest/api/token"
    )
    #expect(
      awsSource.regionalCredentialVerificationURLTemplate
        == "https://sts-fips.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
    )
  }

  @Test("Parses minimal aws1 JSON and normalizes empty optional URL strings")
  func parsesMinimalAWS1AndNormalizesEmptyURLStrings() throws {
    let minimalJSON = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "credential_source": {
          "environment_id": "aws1"
        }
      }
      """
    let minimalConfig = try ExternalAccountConfig(configurationJSON: Data(minimalJSON.utf8))
    guard case let .aws(minimalAWS) = minimalConfig.credentialSource else {
      Issue.record("Expected .aws credential source")
      return
    }
    #expect(minimalAWS == ExternalAccountConfig.AWSCredentialSource())

    let emptyFieldsJSON = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "credential_source": {
          "environment_id": "aws1",
          "region_url": "",
          "url": "",
          "regional_cred_verification_url": "",
          "imdsv2_session_token_url": "",
          "file": ""
        }
      }
      """
    let emptyFieldsConfig = try ExternalAccountConfig(configurationJSON: Data(emptyFieldsJSON.utf8))
    guard case let .aws(emptyFieldsAWS) = emptyFieldsConfig.credentialSource else {
      Issue.record("Expected .aws credential source")
      return
    }
    #expect(emptyFieldsAWS == ExternalAccountConfig.AWSCredentialSource())

    let emptyEnvWithStandaloneURLJSON = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "credential_source": {
          "environment_id": "",
          "url": "https://idp.example.com/tok"
        }
      }
      """
    let urlConfig = try ExternalAccountConfig(
      configurationJSON: Data(emptyEnvWithStandaloneURLJSON.utf8)
    )
    guard case let .url(urlSource) = urlConfig.credentialSource else {
      Issue.record("Expected .url credential source when environment_id is empty")
      return
    }
    #expect(urlSource.url.absoluteString == "https://idp.example.com/tok")
  }

  @Test("Parses certificate external_account JSON with default configuration")
  func parsesDefaultCertificateExternalAccountJSON() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:mtls",
        "token_url": "https://sts.mtls.googleapis.com/v1/token",
        "credential_source": {
          "certificate": {
            "use_default_certificate_config": true,
            "trust_chain_path": "/etc/certs/trust_chain.pem"
          }
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    #expect(config.subjectTokenType == .mtls)
    #expect(config.tokenURL?.absoluteString == "https://sts.mtls.googleapis.com/v1/token")
    guard case let .certificate(certSource) = config.credentialSource else {
      Issue.record("Expected .certificate credential source")
      return
    }
    #expect(certSource.configurationSource == .defaultConfiguration)
    #expect(certSource.trustChainPath == "/etc/certs/trust_chain.pem")
  }

  @Test(
    "Parses certificate external_account JSON with explicit certificate_config_location",
    arguments: [false, true]
  )
  func parsesExplicitLocationCertificateExternalAccountJSON(
    includeUseDefaultFalse: Bool
  ) throws {
    let useDefaultLine =
      includeUseDefaultFalse ? #""use_default_certificate_config": false,"# : ""
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:mtls",
        "token_url": "https://sts.mtls.googleapis.com/v1/token",
        "credential_source": {
          "certificate": {
            \(useDefaultLine)
            "certificate_config_location": "/etc/certs/certificate_config.json",
            "trust_chain_path": ""
          }
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    guard case let .certificate(certSource) = config.credentialSource else {
      Issue.record("Expected .certificate credential source")
      return
    }
    #expect(certSource.configurationSource == .file("/etc/certs/certificate_config.json"))
    #expect(certSource.trustChainPath == nil)
  }

  @Test(
    "Rejects unsupported external_account credential sources with notSupported",
    arguments: [
      #"{"environment_id":"aws2"}"#,
      #"{"environment_id":"aws2","url":"http://169.254.169.254/latest/meta-data/iam/security-credentials"}"#,
      #"{"environment_id":"azure1"}"#,
    ]
  )
  func rejectsUnsupportedCredentialSources(sourceJSON: String) {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "credential_source": \(sourceJSON)
      }
      """

    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    }
    guard case .notSupported = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
  }

  @Test(
    "Rejects malformed or invalid external_account JSON payloads with parseError",
    arguments: [
      "not-valid-json",
      #"{"type":"service_account","audience":"a","subject_token_type":"t","credential_source":{"file":"/tmp/t"}}"#,
      #"{"audience":"a","subject_token_type":"t","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"","subject_token_type":"t","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t"}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","token_url":"http://sts.googleapis.com/v1/token","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","client_secret":"orphan-secret","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id","subject_token_type":"t","workforce_pool_user_project":"proj","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","service_account_impersonation_url":"http://iamcredentials.googleapis.com/v1/sa:generateAccessToken","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","service_account_impersonation_url":"https://iamcredentials.googleapis.com/","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","service_account_impersonation_url":"https://iamcredentials.googleapis.com/v1/sa:generateAccessToken?foo=bar","credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","service_account_impersonation_url":"https://iamcredentials.googleapis.com/v1/sa:generateAccessToken","service_account_impersonation":{"token_lifetime_seconds":0},"credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","service_account_impersonation_url":"https://iamcredentials.googleapis.com/v1/sa:generateAccessToken","service_account_impersonation":{"token_lifetime_seconds":43201},"credential_source":{"file":"/tmp/t"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"url":"file:///etc/passwd"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"file":"/tmp/t","format":{"type":"json"}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"file":"/tmp/t","format":{"type":"xml"}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"url":"https://idp.example.com/tok","headers":{"Authorization":"Bearer bad\r\nX-Evil: 1"}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"environment_id":"aws1","regional_cred_verification_url":"http://sts.{region}.amazonaws.com"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"environment_id":"aws1","region_url":"file:///etc/passwd"}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":{}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":{"use_default_certificate_config":false}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":{"use_default_certificate_config":false,"certificate_config_location":""}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":{"certificate_config_location":""}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":{"use_default_certificate_config":true,"certificate_config_location":"/etc/certs/certificate_config.json"}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":{"use_default_certificate_config":"true"}}}"#,
      #"{"type":"external_account","audience":"a","subject_token_type":"t","credential_source":{"certificate":"invalid"}}"#,
    ]
  )
  func rejectsInvalidExternalAccountJSON(rawJSON: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountConfig(configurationJSON: Data(rawJSON.utf8))
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test(
    "Malformed credential_source.url errors omit embedded credentials and query secrets",
    arguments: [
      "https://user:secret-pass@idp.example.com:badport/token?sig=secret-query",
      "https://user:secret-pass@idp.example.com/token?sig=secret-query",
      "ftp://idp.example.com/token?sig=secret-query",
    ]
  )
  func invalidCredentialSourceURLErrorDoesNotLeakSecrets(rawURL: String) {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "credential_source": {
          "url": "\(rawURL)"
        }
      }
      """

    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    for output in [String(describing: error), String(reflecting: error)] {
      #expect(!output.contains("secret-pass"))
      #expect(!output.contains("secret-query"))
      #expect(!output.contains("idp.example.com"))
    }
  }

  @Test(
    "Malformed AWS credential_source URL errors omit embedded credentials and query secrets",
    arguments: [
      ("region_url", "https://user:secret-pass@169.254.169.254:badport/az?sig=secret-query"),
      ("region_url", "https://user:secret-pass@169.254.169.254/az?sig=secret-query"),
      ("url", "https://user:secret-pass@169.254.169.254:badport/creds?sig=secret-query"),
      ("url", "https://user:secret-pass@169.254.169.254/creds?sig=secret-query"),
      (
        "imdsv2_session_token_url",
        "https://user:secret-pass@169.254.169.254:badport/token?sig=secret-query"
      ),
      (
        "imdsv2_session_token_url",
        "https://user:secret-pass@169.254.169.254/token?sig=secret-query"
      ),
      (
        "regional_cred_verification_url",
        "https://user:secret-pass@sts.{region}.amazonaws.com:badport/?sig=secret-query"
      ),
      (
        "regional_cred_verification_url",
        "https://user:secret-pass@sts.{region}.amazonaws.com/?sig=secret-query"
      ),
    ]
  )
  func invalidAWSURLErrorDoesNotLeakSecrets(fieldName: String, rawURL: String) {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workloadAudience)",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "credential_source": {
          "environment_id": "aws1",
          "\(fieldName)": "\(rawURL)"
        }
      }
      """

    let error = #expect(throws: CredentialsError.self) {
      _ = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    for output in [String(describing: error), String(reflecting: error)] {
      #expect(!output.contains("secret-pass"))
      #expect(!output.contains("secret-query"))
      #expect(!output.contains("169.254.169.254"))
      #expect(!output.contains("amazonaws.com"))
    }
  }

  @Test("ExternalAccountData and ExternalAccountCredentials redact secrets and environment")
  func redactsSecretsAndEnvironmentVariables() throws {
    let json = """
      {
        "type": "external_account",
        "audience": "\(Self.workforceAudience)",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "client_id": "visible-client-id",
        "client_secret": "super-secret-json-client-secret",
        "credential_source": {
          "url": "https://idp.example.com/token?sig=super-secret-url-query",
          "headers": {
            "Authorization": "Bearer super-secret-json-header"
          }
        }
      }
      """

    let decoded = try JSONDecoder().decode(ExternalAccountData.self, from: Data(json.utf8))
    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    let creds = try Credentials(
      configuration: .externalAccount(config),
      environment: ["AWS_SECRET_ACCESS_KEY": "super-secret-process-env-value"]
    )
    let externalCreds = try #require(creds.credentialsProvider as? ExternalAccountCredentials)
    #expect(externalCreds.environment["AWS_SECRET_ACCESS_KEY"] == "super-secret-process-env-value")

    let outputs = [
      String(describing: decoded),
      String(reflecting: decoded),
      String(describing: creds),
      String(reflecting: creds),
    ]
    for output in outputs {
      #expect(!output.contains("super-secret-json-client-secret"))
      #expect(!output.contains("super-secret-url-query"))
      #expect(!output.contains("idp.example.com"))
      #expect(!output.contains("super-secret-json-header"))
      #expect(!output.contains("super-secret-process-env-value"))
      #expect(output.contains("visible-client-id"))
      #expect(output.contains("[redacted]"))
    }
  }
}
