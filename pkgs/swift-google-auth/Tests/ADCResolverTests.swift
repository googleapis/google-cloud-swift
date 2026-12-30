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

@testable import GoogleAuth

@Suite("ADC Resolver Tests")
struct ADCResolverTests {
  @Test("load ADC no file at env is error")
  func loadADCNoFileAtEnvIsError() {
    let env = ["GOOGLE_APPLICATION_CREDENTIALS": "file-does-not-exist.json"]
    let error = #expect(throws: CredentialsError.self) {
      _ = try loadADC(environment: env)
    }
    guard case let .cannotLoadFile(message, _) = error else {
      Issue.record("Expected CredentialsError.cannotLoadFile, got \(String(describing: error))")
      return
    }
    #expect(message.contains("file-does-not-exist.json"))
  }

  @Test("load ADC no well known path fallback to mds")
  func loadADCNoWellKnownPathFallbackToMDS() throws {
    let env: [String: String] = [:]
    let result = try loadADC(environment: env)
    #expect(result == .fallbackToMds)
  }

  @Test("load ADC empty env falls back to mds")
  func loadADCEmptyEnvFallsBackToMDS() throws {
    #expect(try loadADC(environment: ["GOOGLE_APPLICATION_CREDENTIALS": ""]) == .fallbackToMds)
    #expect(
      try loadADC(environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "HOME": "",
        "APPDATA": "",
      ]) == .fallbackToMds
    )
  }

  @Test("load ADC empty env falls back to well-known file")
  func loadADCEmptyEnvFallsBackToWellKnown() throws {
    let tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let contents = Data("well-known-contents".utf8)
    let posixDir = tempHome.appendingPathComponent(".config/gcloud", isDirectory: true)
    let windowsDir = tempHome.appendingPathComponent("gcloud", isDirectory: true)
    try FileManager.default.createDirectory(at: posixDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: windowsDir, withIntermediateDirectories: true)
    try contents.write(to: posixDir.appendingPathComponent("application_default_credentials.json"))
    try contents.write(
      to: windowsDir.appendingPathComponent("application_default_credentials.json"))

    let result = try loadADC(
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "HOME": tempHome.path,
        "APPDATA": tempHome.path,
      ]
    )
    #expect(result == .contents(contents))
  }

  @Test("load ADC success")
  func loadADCSuccess() throws {
    let tempDir = FileManager.default.temporaryDirectory
    let tempFile = tempDir.appendingPathComponent(UUID().uuidString + ".json")
    let contents = Data("contents".utf8)
    try contents.write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let env = ["GOOGLE_APPLICATION_CREDENTIALS": tempFile.path]
    let result = try loadADC(environment: env)
    #expect(result == .contents(contents))
  }

  @Test("create access token credentials fallback to mds with quota project override")
  func createAccessTokenCredentialsFallbackToMDSWithQuotaProjectOverride() throws {
    let env = ["GOOGLE_CLOUD_QUOTA_PROJECT": "env-quota-project"]
    let creds = try ADC.resolve(quotaProjectID: "test-quota-project", environment: env)

    // Validate it fell back to MDS with the quota project ID from the config overriding the environment
    let mdsCreds = try #require(creds as? MDSCredentials)
    #expect(mdsCreds.quotaProjectID == "test-quota-project")

    // Without a quota project ID in the config, the environment is used
    let envCreds = try #require(try ADC.resolve(environment: env) as? MDSCredentials)
    #expect(envCreds.quotaProjectID == "env-quota-project")
  }
}
