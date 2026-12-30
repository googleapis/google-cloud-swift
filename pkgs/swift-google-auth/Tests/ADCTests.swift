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
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite struct ADCTest {
  @Test func resolvesToMDSCredentials() async throws {
    let provider = try ADC.resolve(environment: [:])
    #expect(provider is MDSCredentials)
  }

  @Test func emptyGoogleApplicationCredentialsFallsBackToMDS() throws {
    #expect(try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": ""]) is MDSCredentials)
    #expect(
      try ADC.resolve(environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "HOME": "",
        "APPDATA": "",
      ]) is MDSCredentials
    )
  }

  @Test func emptyGoogleApplicationCredentialsFallsBackToWellKnown() throws {
    let json = """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token"
      }
      """
    let tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let posixDir = tempHome.appendingPathComponent(".config/gcloud", isDirectory: true)
    let windowsDir = tempHome.appendingPathComponent("gcloud", isDirectory: true)
    try FileManager.default.createDirectory(at: posixDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: windowsDir, withIntermediateDirectories: true)
    try Data(json.utf8).write(
      to: posixDir.appendingPathComponent("application_default_credentials.json"))
    try Data(json.utf8).write(
      to: windowsDir.appendingPathComponent("application_default_credentials.json"))

    let provider = try ADC.resolve(
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "HOME": tempHome.path,
        "APPDATA": tempHome.path,
      ]
    )
    #expect(provider is UserCredentials)
  }

  @Test(arguments: ["true", "TRUE", "True", "1", " true ", "\tTRUE\n"])
  func noGCECheckSkipsMDSFallbackAndThrowsCredentialsNotFound(value: String) throws {
    let tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    for environment in [
      ["NO_GCE_CHECK": value],
      ["NO_GCE_CHECK": value, "HOME": tempHome.path, "APPDATA": tempHome.path],
      ["NO_GCE_CHECK": value, "GCE_METADATA_HOST": ""],
    ] {
      let error = #expect(throws: CredentialsError.self) {
        _ = try ADC.resolve(environment: environment)
      }
      guard case let .credentialsNotFound(message) = error else {
        Issue.record(
          "Expected CredentialsError.credentialsNotFound, got \(String(describing: error))")
        return
      }
      #expect(message.contains("NO_GCE_CHECK"))
      #expect(message.contains("gcloud auth application-default login"))
      #expect(message.contains("GOOGLE_APPLICATION_CREDENTIALS"))
    }
  }

  @Test(arguments: ["false", "FALSE", "0", "", "no", "2"])
  func falsyNoGCECheckStillFallsBackToMDS(value: String) throws {
    let provider = try ADC.resolve(environment: ["NO_GCE_CHECK": value])
    #expect(provider is MDSCredentials)
  }

  @Test func noGCECheckTakesPrecedenceOverExplicitMetadataHost() throws {
    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(
        environment: [
          "NO_GCE_CHECK": "true",
          "GCE_METADATA_HOST": "127.0.0.1:8080",
        ]
      )
    }
    guard case let .credentialsNotFound(message) = error else {
      Issue.record(
        "Expected CredentialsError.credentialsNotFound, got \(String(describing: error))")
      return
    }
    #expect(message.contains("NO_GCE_CHECK"))
  }

  @Test func noGCECheckDoesNotAffectExplicitCredentialsFile() throws {
    let json = """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "NO_GCE_CHECK": "true",
      ]
    )
    #expect(provider is UserCredentials)
  }

  @Test func noGCECheckDoesNotAffectWellKnownCredentialsFile() throws {
    let json = """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token"
      }
      """
    let tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let posixDir = tempHome.appendingPathComponent(".config/gcloud", isDirectory: true)
    let windowsDir = tempHome.appendingPathComponent("gcloud", isDirectory: true)
    try FileManager.default.createDirectory(at: posixDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: windowsDir, withIntermediateDirectories: true)
    try Data(json.utf8).write(
      to: posixDir.appendingPathComponent("application_default_credentials.json"))
    try Data(json.utf8).write(
      to: windowsDir.appendingPathComponent("application_default_credentials.json"))

    let provider = try ADC.resolve(
      environment: [
        "HOME": tempHome.path,
        "APPDATA": tempHome.path,
        "NO_GCE_CHECK": "true",
      ]
    )
    #expect(provider is UserCredentials)
  }

  @Test func propagatesEnvironmentToMDS() async throws {
    let customHost = "custom-metadata.local"
    let environment = ["GCE_METADATA_HOST": customHost]
    let provider = try ADC.resolve(environment: environment)

    guard let mdsCreds = provider as? MDSCredentials else {
      Issue.record("Expected MDSCredentials")
      return
    }

    #expect(mdsCreds.provider.environment["GCE_METADATA_HOST"] == customHost)
  }

  @Test func propagatesScopesToMDS() async throws {
    let customScopes = ["scope1", "scope2"]
    let provider = try ADC.resolve(scopes: customScopes, environment: [:])

    guard let mdsCreds = provider as? MDSCredentials else {
      Issue.record("Expected MDSCredentials")
      return
    }

    #expect(mdsCreds.provider.scopes == customScopes)
  }

  @Test func resolvesServiceAccountFromFile() async throws {
    let json = """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test@gserviceaccount.com"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    #expect(provider is ServiceAccountCredentials)
  }

  @Test func resolvesServiceAccountQuotaProjectPrecedence() async throws {
    let json = """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test@gserviceaccount.com",
        "quota_project_id": "json-quota-project"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let fromJSON = try ADC.resolve(
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    let fromJSONHeaders = try await fromJSON.headers()
    #expect(fromJSONHeaders.values(for: "x-goog-user-project") == ["json-quota-project"])

    let fromParameter = try ADC.resolve(
      quotaProjectID: "config-quota-project",
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    let fromParameterHeaders = try await fromParameter.headers()
    #expect(fromParameterHeaders.values(for: "x-goog-user-project") == ["config-quota-project"])

    let fromParameterAndEnv = try ADC.resolve(
      quotaProjectID: "config-quota-project",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project",
      ]
    )
    let fromParameterAndEnvHeaders = try await fromParameterAndEnv.headers()
    #expect(
      fromParameterAndEnvHeaders.values(for: "x-goog-user-project") == ["config-quota-project"])

    let fromEnv = try ADC.resolve(
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project",
      ]
    )
    let fromEnvHeaders = try await fromEnv.headers()
    #expect(fromEnvHeaders.values(for: "x-goog-user-project") == ["env-quota-project"])

    let fromEnvWithEmptyParameter = try ADC.resolve(
      quotaProjectID: "",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project",
      ]
    )
    let fromEnvWithEmptyParameterHeaders = try await fromEnvWithEmptyParameter.headers()
    #expect(
      fromEnvWithEmptyParameterHeaders.values(for: "x-goog-user-project") == ["env-quota-project"])

    let fromEmptyEnvWithParameter = try ADC.resolve(
      quotaProjectID: "config-quota-project",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "",
      ]
    )
    let fromEmptyEnvWithParameterHeaders = try await fromEmptyEnvWithParameter.headers()
    #expect(
      fromEmptyEnvWithParameterHeaders.values(for: "x-goog-user-project")
        == ["config-quota-project"]
    )

    let fromEmptyEnvAndEmptyParameter = try ADC.resolve(
      quotaProjectID: "",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "",
      ]
    )
    let fromEmptyEnvAndEmptyParameterHeaders = try await fromEmptyEnvAndEmptyParameter.headers()
    #expect(
      fromEmptyEnvAndEmptyParameterHeaders.values(for: "x-goog-user-project")
        == ["json-quota-project"]
    )
  }

  @Test func resolvesUserCredentialsFromFile() async throws {
    let json = """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    #expect(provider is UserCredentials)
  }

  @Test func resolvesUserCredentialsQuotaProjectPrecedence() throws {
    let jsonWithQuota = """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token",
        "quota_project_id": "json-quota-project"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(jsonWithQuota.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let fromJSON = try #require(
      try ADC.resolve(
        environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
      ) as? UserCredentials)
    #expect(fromJSON.quotaProjectID == "json-quota-project")

    let fromParameter = try #require(
      try ADC.resolve(
        quotaProjectID: "config-quota-project",
        environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
      ) as? UserCredentials)
    #expect(fromParameter.quotaProjectID == "config-quota-project")

    let fromParameterAndEnv = try #require(
      try ADC.resolve(
        quotaProjectID: "config-quota-project",
        environment: [
          "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
          "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project",
        ]
      ) as? UserCredentials)
    #expect(fromParameterAndEnv.quotaProjectID == "config-quota-project")

    let fromEnv = try #require(
      try ADC.resolve(
        environment: [
          "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
          "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project",
        ]
      ) as? UserCredentials)
    #expect(fromEnv.quotaProjectID == "env-quota-project")

    let fromEnvWithEmptyParameter = try #require(
      try ADC.resolve(
        quotaProjectID: "",
        environment: [
          "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
          "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project",
        ]
      ) as? UserCredentials)
    #expect(fromEnvWithEmptyParameter.quotaProjectID == "env-quota-project")

    let fromEmptyEnvWithParameter = try #require(
      try ADC.resolve(
        quotaProjectID: "config-quota-project",
        environment: [
          "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
          "GOOGLE_CLOUD_QUOTA_PROJECT": "",
        ]
      ) as? UserCredentials)
    #expect(fromEmptyEnvWithParameter.quotaProjectID == "config-quota-project")

    let fromEmptyEnvAndEmptyParameter = try #require(
      try ADC.resolve(
        quotaProjectID: "",
        environment: [
          "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
          "GOOGLE_CLOUD_QUOTA_PROJECT": "",
        ]
      ) as? UserCredentials)
    #expect(fromEmptyEnvAndEmptyParameter.quotaProjectID == "json-quota-project")

    let jsonWithEmptyQuota = """
      {
        "type": "authorized_user",
        "client_id": "test-client-id",
        "client_secret": "test-client-secret",
        "refresh_token": "test-refresh-token",
        "quota_project_id": ""
      }
      """
    let emptyQuotaFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(jsonWithEmptyQuota.utf8).write(to: emptyQuotaFile)
    defer { try? FileManager.default.removeItem(at: emptyQuotaFile) }

    let fromAllEmpty = try #require(
      try ADC.resolve(
        quotaProjectID: "",
        environment: [
          "GOOGLE_APPLICATION_CREDENTIALS": emptyQuotaFile.path,
          "GOOGLE_CLOUD_QUOTA_PROJECT": "",
        ]
      ) as? UserCredentials)
    #expect(fromAllEmpty.quotaProjectID == nil)
  }

  @Test func throwsParseErrorOnMissingType() throws {
    let json = """
      {
        "project_id": "test-project-id"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test func throwsNotSupportedOnUnknownType() throws {
    let json = """
      {
        "type": "unknown_credential_type"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .notSupported(message) = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
    #expect(message.contains("unknown_credential_type"))
  }

  @Test func resolvesImpersonatedServiceAccountWithAuthorizedUserSourceFromFile() async throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "delegates": [
          "projects/-/serviceAccounts/delegate1@project.iam.gserviceaccount.com",
          "delegate2@project.iam.gserviceaccount.com"
        ],
        "quota_project_id": "json-quota-project",
        "source_credentials": {
          "type": "authorized_user",
          "client_id": "test-client-id",
          "client_secret": "test-client-secret",
          "refresh_token": "test-refresh-token"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      scopes: ["https://www.googleapis.com/auth/devstorage.read_write"],
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    guard let impersonated = provider as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials, got \(type(of: provider))")
      return
    }
    #expect(impersonated.quotaProjectID == "json-quota-project")
    #expect(try await impersonated.universeDomain() == .default)
    #expect(
      try impersonated.provider.endpoint.resolve(universeDomain: .default).absoluteString
        == "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    )
    #expect(
      impersonated.provider.delegates == [
        "projects/-/serviceAccounts/delegate1@project.iam.gserviceaccount.com",
        "projects/-/serviceAccounts/delegate2@project.iam.gserviceaccount.com",
      ]
    )
    #expect(
      impersonated.provider.scopes == ["https://www.googleapis.com/auth/devstorage.read_write"]
    )
    #expect(impersonated.provider.sourceCredentials is UserCredentials)
  }

  @Test func resolvesImpersonatedServiceAccountWithServiceAccountSourceFromFile() async throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.my-universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "universe_domain": "my-universe.com",
        "source_credentials": {
          "type": "service_account",
          "project_id": "test-project-id",
          "private_key_id": "test-private-key-id",
          "private_key": "\(TestKeys.escapedPKCS8PEM)",
          "client_email": "source@gserviceaccount.com",
          "quota_project_id": "source-quota-proj"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      quotaProjectID: "explicit-quota-proj",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-proj",
      ]
    )
    guard let impersonated = provider as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials, got \(type(of: provider))")
      return
    }
    #expect(impersonated.quotaProjectID == "explicit-quota-proj")
    #expect(try await impersonated.universeDomain().rawValue == "my-universe.com")
    #expect(impersonated.provider.sourceCredentials is ServiceAccountCredentials)
    let sourceHeaders = try await impersonated.provider.sourceCredentials.headers()
    #expect(sourceHeaders["Authorization"]?.hasPrefix("Bearer ") == true)
    #expect(sourceHeaders.values(for: "x-goog-user-project") == ["source-quota-proj"])

    let envQuotaProvider = try ADC.resolve(
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-proj",
      ]
    )
    let envQuotaImpersonated = try #require(envQuotaProvider as? ImpersonatedCredentials)
    #expect(envQuotaImpersonated.quotaProjectID == "env-quota-proj")

    let noOuterQuotaProvider = try ADC.resolve(
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    let noOuterQuotaImpersonated = try #require(noOuterQuotaProvider as? ImpersonatedCredentials)
    #expect(noOuterQuotaImpersonated.quotaProjectID == nil)
    let noOuterSourceHeaders = try await noOuterQuotaImpersonated.provider.sourceCredentials
      .headers()
    #expect(noOuterSourceHeaders.values(for: "x-goog-user-project") == ["source-quota-proj"])
  }

  @Test func normalizesEmptyUniverseDomainAndQuotaProjectInImpersonatedADC() async throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "quota_project_id": "",
        "universe_domain": "",
        "source_credentials": {
          "type": "authorized_user",
          "client_id": "test-client-id",
          "client_secret": "test-client-secret",
          "refresh_token": "test-refresh-token",
          "quota_project_id": ""
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      quotaProjectID: "",
      universeDomain: "",
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    guard let impersonated = provider as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials, got \(type(of: provider))")
      return
    }
    #expect(impersonated.quotaProjectID == nil)
    let sourceUser = try #require(impersonated.provider.sourceCredentials as? UserCredentials)
    #expect(sourceUser.quotaProjectID == nil)
    #expect(try await impersonated.universeDomain() == .default)
  }

  @Test func resolvesNestedImpersonatedServiceAccountInSourceCredentials() throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "source_credentials": {
          "type": "impersonated_service_account",
          "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/inner@project.iam.gserviceaccount.com:generateAccessToken",
          "source_credentials": {
            "type": "authorized_user",
            "client_id": "test-client-id",
            "client_secret": "test-client-secret",
            "refresh_token": "test-refresh-token"
          }
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    guard let outer = provider as? ImpersonatedCredentials else {
      Issue.record("Expected outer ImpersonatedCredentials, got \(type(of: provider))")
      return
    }
    guard let inner = outer.provider.sourceCredentials as? ImpersonatedCredentials else {
      Issue.record(
        "Expected inner ImpersonatedCredentials, got \(type(of: outer.provider.sourceCredentials))"
      )
      return
    }
    #expect(inner.provider.sourceCredentials is UserCredentials)
  }

  @Test func rejectsUnsupportedSourceCredentialsTypeInImpersonatedADC() throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "source_credentials": {
          "type": "unknown_source_type"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .notSupported(message) = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
    #expect(message.contains("unknown_source_type"))
  }

  @Test func rejectsMissingOrInvalidTypeInImpersonatedSourceCredentials() throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "source_credentials": {
          "client_id": "test-client-id"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains("Missing or invalid 'type'"))
  }

  @Test func rejectsMalformedImpersonatedServiceAccountJSON() throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "source_credentials": "not-an-object"
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains("Failed to parse Impersonated Service Account key JSON"))
  }

  @Test func rejectsAuthorizedUserSourceCredentialsInCustomUniverseDomain() throws {
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.my-universe.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "universe_domain": "my-universe.com",
        "source_credentials": {
          "type": "authorized_user",
          "client_id": "test-client-id",
          "client_secret": "test-client-secret",
          "refresh_token": "test-refresh-token"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(json.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .notSupported(message) = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
    #expect(message.contains("my-universe.com"))
  }

  @Test func propagatesUniverseDomainToMDS() async throws {
    let provider = try ADC.resolve(universeDomain: "custom.universe.com", environment: [:])
    guard let mdsCreds = provider as? MDSCredentials else {
      Issue.record("Expected MDSCredentials")
      return
    }
    #expect(try await mdsCreds.universeDomain().rawValue == "custom.universe.com")
  }

  private func makeImpersonatedServiceAccountJSON(
    outerUniverseDomain: String? = nil,
    sourceUniverseDomain: String? = nil,
    impersonationURL: String =
      "https://iamcredentials.universe-a.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
  ) -> Data {
    let outerField = outerUniverseDomain.map { #""universe_domain": "\#($0)","# } ?? ""
    let sourceField = sourceUniverseDomain.map { #","universe_domain": "\#($0)""# } ?? ""
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "\(impersonationURL)",
        \(outerField)
        "source_credentials": {
          "type": "service_account",
          "project_id": "test-project-id",
          "private_key_id": "test-private-key-id",
          "private_key": "\(TestKeys.escapedPKCS8PEM)",
          "client_email": "source@gserviceaccount.com"\(sourceField)
        }
      }
      """
    return Data(json.utf8)
  }

  struct ImpersonatedUniverseResolutionCase: Sendable, CustomTestStringConvertible {
    let name: String
    let adcOverride: String?
    let outerUniverse: String?
    let sourceUniverse: String?
    let expectedUniverse: String

    var testDescription: String { name }
  }

  @Test(
    arguments: [
      ImpersonatedUniverseResolutionCase(
        name: "omitted everywhere defaults to googleapis.com",
        adcOverride: nil,
        outerUniverse: nil,
        sourceUniverse: nil,
        expectedUniverse: "googleapis.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "omitted outer inherits source universe_domain",
        adcOverride: nil,
        outerUniverse: nil,
        sourceUniverse: "universe-a.com",
        expectedUniverse: "universe-a.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "empty outer inherits source universe_domain",
        adcOverride: nil,
        outerUniverse: "",
        sourceUniverse: "universe-a.com",
        expectedUniverse: "universe-a.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "outer propagates to omitted source",
        adcOverride: nil,
        outerUniverse: "universe-a.com",
        sourceUniverse: nil,
        expectedUniverse: "universe-a.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "outer propagates to empty source",
        adcOverride: nil,
        outerUniverse: "universe-a.com",
        sourceUniverse: "",
        expectedUniverse: "universe-a.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "matching outer and source",
        adcOverride: nil,
        outerUniverse: "universe-a.com",
        sourceUniverse: "universe-a.com",
        expectedUniverse: "universe-a.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "ADC override propagates when JSON omits universe_domain",
        adcOverride: "universe-a.com",
        outerUniverse: nil,
        sourceUniverse: nil,
        expectedUniverse: "universe-a.com"
      ),
      ImpersonatedUniverseResolutionCase(
        name: "ADC override matches source when outer is omitted",
        adcOverride: "universe-a.com",
        outerUniverse: nil,
        sourceUniverse: "universe-a.com",
        expectedUniverse: "universe-a.com"
      ),
    ]
  )
  func resolvesImpersonatedADCUniverseDomainPrecedence(
    testCase: ImpersonatedUniverseResolutionCase
  ) async throws {
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try makeImpersonatedServiceAccountJSON(
      outerUniverseDomain: testCase.outerUniverse,
      sourceUniverseDomain: testCase.sourceUniverse
    ).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let provider = try ADC.resolve(
      universeDomain: testCase.adcOverride,
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    guard let impersonated = provider as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials, got \(type(of: provider))")
      return
    }
    #expect(try await impersonated.universeDomain().rawValue == testCase.expectedUniverse)
    #expect(
      try await impersonated.provider.sourceCredentials.universeDomain().rawValue
        == testCase.expectedUniverse
    )
  }

  struct ImpersonatedUniverseConflictCase: Sendable, CustomTestStringConvertible {
    let name: String
    let adcOverride: String?
    let outerUniverse: String?
    let sourceUniverse: String?
    let expectedErrorSubstrings: [String]

    var testDescription: String { name }
  }

  @Test(
    arguments: [
      ImpersonatedUniverseConflictCase(
        name: "outer conflicts with source",
        adcOverride: nil,
        outerUniverse: "universe-b.com",
        sourceUniverse: "universe-a.com",
        expectedErrorSubstrings: ["universe-a.com", "universe-b.com"]
      ),
      ImpersonatedUniverseConflictCase(
        name: "explicit default outer conflicts with custom source",
        adcOverride: nil,
        outerUniverse: "googleapis.com",
        sourceUniverse: "universe-a.com",
        expectedErrorSubstrings: ["universe-a.com", "googleapis.com"]
      ),
      ImpersonatedUniverseConflictCase(
        name: "custom outer conflicts with explicit default source",
        adcOverride: nil,
        outerUniverse: "universe-b.com",
        sourceUniverse: "googleapis.com",
        expectedErrorSubstrings: ["googleapis.com", "universe-b.com"]
      ),
      ImpersonatedUniverseConflictCase(
        name: "ADC override conflicts with outer",
        adcOverride: "universe-b.com",
        outerUniverse: "universe-a.com",
        sourceUniverse: nil,
        expectedErrorSubstrings: ["universe-b.com", "universe-a.com"]
      ),
      ImpersonatedUniverseConflictCase(
        name: "ADC override conflicts with source when outer is omitted",
        adcOverride: "universe-b.com",
        outerUniverse: nil,
        sourceUniverse: "universe-a.com",
        expectedErrorSubstrings: ["universe-a.com", "universe-b.com"]
      ),
    ]
  )
  func rejectsConflictingUniverseDomainsInImpersonatedADC(
    testCase: ImpersonatedUniverseConflictCase
  ) throws {
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try makeImpersonatedServiceAccountJSON(
      outerUniverseDomain: testCase.outerUniverse,
      sourceUniverseDomain: testCase.sourceUniverse
    ).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(
        universeDomain: testCase.adcOverride,
        environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
      )
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    for substring in testCase.expectedErrorSubstrings {
      #expect(message.contains(substring))
    }
  }

  @Test func nestedImpersonatedADCInheritsInnerSourceUniverseDomain() async throws {
    let inheritedJSON = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.universe-a.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "source_credentials": {
          "type": "impersonated_service_account",
          "service_account_impersonation_url": "https://iamcredentials.universe-a.com/v1/projects/-/serviceAccounts/inner@project.iam.gserviceaccount.com:generateAccessToken",
          "source_credentials": {
            "type": "service_account",
            "project_id": "test-project-id",
            "private_key_id": "test-private-key-id",
            "private_key": "\(TestKeys.escapedPKCS8PEM)",
            "client_email": "source@gserviceaccount.com",
            "universe_domain": "universe-a.com"
          }
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(inheritedJSON.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let resolved = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    guard let outer = resolved as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials, got \(type(of: resolved))")
      return
    }
    #expect(try await outer.universeDomain().rawValue == "universe-a.com")
  }

  @Test func nestedImpersonatedADCRejectsConflictingOuterUniverseDomain() throws {
    let conflictingJSON = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "https://iamcredentials.universe-b.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken",
        "universe_domain": "universe-b.com",
        "source_credentials": {
          "type": "impersonated_service_account",
          "service_account_impersonation_url": "https://iamcredentials.universe-b.com/v1/projects/-/serviceAccounts/inner@project.iam.gserviceaccount.com:generateAccessToken",
          "source_credentials": {
            "type": "service_account",
            "project_id": "test-project-id",
            "private_key_id": "test-private-key-id",
            "private_key": "\(TestKeys.escapedPKCS8PEM)",
            "client_email": "source@gserviceaccount.com",
            "universe_domain": "universe-a.com"
          }
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try Data(conflictingJSON.utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains("universe-a.com"))
    #expect(message.contains("universe-b.com"))
  }

  @Test func preservesFixedImpersonationURLInImpersonatedADC() async throws {
    // Explicit `service_account_impersonation_url` is treated as a fixed URL (not substituted or
    // hostname-classified) when outer and source `universe_domain` values agree.
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json")
    try makeImpersonatedServiceAccountJSON(
      outerUniverseDomain: "universe-a.com",
      sourceUniverseDomain: "universe-a.com",
      impersonationURL:
        "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    ).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let resolvedFixed = try ADC.resolve(
      environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    )
    guard let impersonatedFixed = resolvedFixed as? ImpersonatedCredentials else {
      Issue.record("Expected ImpersonatedCredentials, got \(type(of: resolvedFixed))")
      return
    }
    #expect(try await impersonatedFixed.universeDomain().rawValue == "universe-a.com")
    #expect(
      try impersonatedFixed.provider.endpoint.resolve(
        universeDomain: _UniverseDomain("universe-a.com")
      ).absoluteString
        == "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@project.iam.gserviceaccount.com:generateAccessToken"
    )
  }

  struct ExternalAccountADCPrecedenceCase: Sendable, CustomTestStringConvertible {
    let name: String
    let scopes: [String]
    let quotaProjectID: String?
    let universeDomain: String?
    let extraEnvironment: [String: String]
    let expectedQuotaProjectID: String?
    let expectedUniverseDomain: String
    let expectedScopes: [String]

    var testDescription: String { name }
  }

  @Test(
    arguments: [
      ExternalAccountADCPrecedenceCase(
        name:
          "uses JSON defaults, forwards scopes and env, and ignores GOOGLE_CLOUD_UNIVERSE_DOMAIN",
        scopes: ["https://www.googleapis.com/auth/devstorage.read_only"],
        quotaProjectID: nil,
        universeDomain: nil,
        extraEnvironment: [
          "GOOGLE_CLOUD_UNIVERSE_DOMAIN": "ignored-client-env-universe.goog",
          "CUSTOM_TEST_ENV": "propagated",
        ],
        expectedQuotaProjectID: "json-quota-project",
        expectedUniverseDomain: "json-universe.goog",
        expectedScopes: ["https://www.googleapis.com/auth/devstorage.read_only"]
      ),
      ExternalAccountADCPrecedenceCase(
        name: "explicit ADC quotaProjectID and universeDomain override JSON values",
        scopes: [],
        quotaProjectID: "adc-quota-project",
        universeDomain: "adc-override.goog",
        extraEnvironment: [:],
        expectedQuotaProjectID: "adc-quota-project",
        expectedUniverseDomain: "adc-override.goog",
        expectedScopes: ["https://www.googleapis.com/auth/cloud-platform"]
      ),
      ExternalAccountADCPrecedenceCase(
        name:
          "ADC quotaProjectID wins over GOOGLE_CLOUD_QUOTA_PROJECT and empty ADC universeDomain falls back to JSON",
        scopes: [],
        quotaProjectID: "adc-quota-project",
        universeDomain: "",
        extraEnvironment: [
          "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project"
        ],
        expectedQuotaProjectID: "adc-quota-project",
        expectedUniverseDomain: "json-universe.goog",
        expectedScopes: ["https://www.googleapis.com/auth/cloud-platform"]
      ),
      ExternalAccountADCPrecedenceCase(
        name: "GOOGLE_CLOUD_QUOTA_PROJECT overrides JSON when ADC quotaProjectID is empty",
        scopes: [],
        quotaProjectID: "",
        universeDomain: nil,
        extraEnvironment: [
          "GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project"
        ],
        expectedQuotaProjectID: "env-quota-project",
        expectedUniverseDomain: "json-universe.goog",
        expectedScopes: ["https://www.googleapis.com/auth/cloud-platform"]
      ),
    ]
  )
  func resolvesExternalAccountFromADCWithPrecedence(
    testCase: ExternalAccountADCPrecedenceCase
  ) async throws {
    let json = """
      {
        "type": "external_account",
        "audience": "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "quota_project_id": "json-quota-project",
        "universe_domain": "json-universe.goog",
        "credential_source": {
          "file": "/var/run/secrets/tokens/gcp-ksa"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json"
    )
    defer { try? FileManager.default.removeItem(at: tempFile) }
    try Data(json.utf8).write(to: tempFile)

    var environment = testCase.extraEnvironment
    environment["GOOGLE_APPLICATION_CREDENTIALS"] = tempFile.path

    let resolved = try ADC.resolve(
      quotaProjectID: testCase.quotaProjectID,
      universeDomain: testCase.universeDomain,
      scopes: testCase.scopes,
      environment: environment
    )
    let external = try #require(resolved as? ExternalAccountCredentials)
    #expect(external.quotaProjectID == testCase.expectedQuotaProjectID)
    #expect(try await external.universeDomain().rawValue == testCase.expectedUniverseDomain)
    #expect(external.scopes == testCase.expectedScopes)
    for (key, value) in testCase.extraEnvironment {
      #expect(external.environment[key] == value)
    }
  }

  struct NestedExternalAccountImpersonatedCase: Sendable, CustomTestStringConvertible {
    let name: String
    let outerUniverseDomain: String?
    let expectedUniverseDomain: String

    var testDescription: String { name }
  }

  @Test(
    arguments: [
      NestedExternalAccountImpersonatedCase(
        name: "matching outer and nested external_account universe_domain",
        outerUniverseDomain: "universe-a.goog",
        expectedUniverseDomain: "universe-a.goog"
      ),
      NestedExternalAccountImpersonatedCase(
        name: "outer omits universe_domain and inherits from nested external_account",
        outerUniverseDomain: nil,
        expectedUniverseDomain: "universe-a.goog"
      ),
    ]
  )
  func resolvesNestedExternalAccountInsideImpersonatedADC(
    testCase: NestedExternalAccountImpersonatedCase
  ) async throws {
    let impURL =
      "https://iamcredentials.universe-a.goog/v1/projects/-/serviceAccounts/"
      + "target@project.iam.gserviceaccount.com:generateAccessToken"
    let outerUniverseLine =
      testCase.outerUniverseDomain.map { #""universe_domain": "\#($0)","# } ?? ""
    let json = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "\(impURL)",
        \(outerUniverseLine)
        "quota_project_id": "outer-quota",
        "source_credentials": {
          "type": "external_account",
          "audience": "//iam.universe-a.goog/projects/123/locations/global/workloadIdentityPools/p/providers/id",
          "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
          "universe_domain": "universe-a.goog",
          "credential_source": {
            "url": "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01",
            "headers": { "Metadata": "True" },
            "format": { "type": "json", "subject_token_field_name": "access_token" }
          }
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json"
    )
    defer { try? FileManager.default.removeItem(at: tempFile) }
    try Data(json.utf8).write(to: tempFile)

    let resolved = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    let impersonated = try #require(resolved as? ImpersonatedCredentials)
    #expect(impersonated.quotaProjectID == "outer-quota")
    #expect(try await impersonated.universeDomain().rawValue == testCase.expectedUniverseDomain)
    let sourceExternal = try #require(
      impersonated.provider.sourceCredentials as? ExternalAccountCredentials
    )
    #expect(try await sourceExternal.universeDomain().rawValue == testCase.expectedUniverseDomain)
  }

  @Test func rejectsConflictingUniverseDomainInNestedExternalAccountImpersonatedADC() throws {
    let impURL =
      "https://iamcredentials.universe-a.goog/v1/projects/-/serviceAccounts/"
      + "target@project.iam.gserviceaccount.com:generateAccessToken"
    let conflictingJSON = """
      {
        "type": "impersonated_service_account",
        "service_account_impersonation_url": "\(impURL)",
        "universe_domain": "universe-b.goog",
        "source_credentials": {
          "type": "external_account",
          "audience": "//iam.universe-a.goog/projects/123/locations/global/workloadIdentityPools/p/providers/id",
          "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
          "universe_domain": "universe-a.goog",
          "credential_source": {
            "file": "/var/run/secrets/tokens/gcp-ksa"
          }
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json"
    )
    defer { try? FileManager.default.removeItem(at: tempFile) }
    try Data(conflictingJSON.utf8).write(to: tempFile)

    let error = #expect(throws: CredentialsError.self) {
      _ = try ADC.resolve(environment: ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path])
    }
    guard case let .parseError(message) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(message.contains("universe-a.goog"))
    #expect(message.contains("universe-b.goog"))
  }

  @Test func resolvesAWSExternalAccountFromADC() async throws {
    let fipsTemplate =
      "https://sts-fips.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
    let json = """
      {
        "type": "external_account",
        "audience": "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/aws",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "quota_project_id": "json-aws-quota",
        "universe_domain": "json-universe.goog",
        "credential_source": {
          "environment_id": "aws1",
          "regional_cred_verification_url": "\(fipsTemplate)",
          "region_url": "http://169.254.169.254/latest/meta-data/placement/availability-zone",
          "url": "http://169.254.169.254/latest/meta-data/iam/security-credentials",
          "imdsv2_session_token_url": "http://169.254.169.254/latest/api/token"
        }
      }
      """
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".json"
    )
    defer { try? FileManager.default.removeItem(at: tempFile) }
    try Data(json.utf8).write(to: tempFile)

    let environment: [String: String] = [
      "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
      "AWS_REGION": "us-west-2",
      "AWS_ACCESS_KEY_ID": "TESTKEYID00000000021",
      "AWS_SECRET_ACCESS_KEY": "test-aws-adc-secret-0021",
      "AWS_SESSION_TOKEN": "test-aws-adc-session-0021",
    ]
    let resolved = try ADC.resolve(
      quotaProjectID: "override-aws-quota",
      universeDomain: "override-universe.goog",
      scopes: ["https://www.googleapis.com/auth/devstorage.read_only"],
      environment: environment
    )
    let external = try #require(resolved as? ExternalAccountCredentials)
    #expect(external.quotaProjectID == "override-aws-quota")
    #expect(try await external.universeDomain().rawValue == "override-universe.goog")
    #expect(external.scopes == ["https://www.googleapis.com/auth/devstorage.read_only"])

    let awsProvider = try #require(external.subjectTokenProvider as? AWSSubjectTokenProvider)
    #expect(awsProvider.regionalCredentialVerificationURLTemplate == fipsTemplate)
    #expect(awsProvider.regionSource == .fixed("us-west-2"))
    #expect(
      awsProvider.credentialsSource
        == .fixed(
          AWSSecurityCredentials(
            accessKeyID: "TESTKEYID00000000021",
            secretAccessKey: "test-aws-adc-secret-0021",
            sessionToken: "test-aws-adc-session-0021"
          )
        )
    )
    #expect(
      awsProvider.imdsV2SessionTokenURL?.absoluteString == "http://169.254.169.254/latest/api/token"
    )
  }
}
