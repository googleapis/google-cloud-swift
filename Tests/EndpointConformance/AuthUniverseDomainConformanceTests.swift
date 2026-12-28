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
@_spi(GoogleCloudInternal) import GoogleAuth
import Testing

@Suite struct AuthUniverseDomainConformanceTests {
  struct AuthUniverseDomainCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let description: String
    let ruleIds: [String]
    let configuredUniverseDomain: String?
    let credentialJsonUniverseDomain: String?
    let environment: [String: String]?
    let expectedUniverseDomain: String

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let authUniverseDomainTests: [AuthUniverseDomainCase]
  }

  private static func loadCases() -> [AuthUniverseDomainCase] {
    ConformanceFixture.load("auth_universe_domain_tests", as: FixtureFile.self)
      .authUniverseDomainTests
  }

  @Test(arguments: loadCases())
  func adcUniverseDomainResolution(_ tc: AuthUniverseDomainCase) async throws {
    let keyDict = SyntheticAuthFixtures.serviceAccountDictionary(
      universeDomain: tc.credentialJsonUniverseDomain
    )
    let creds = try await SyntheticAuthFixtures.withTempJSONFile(keyDict) { path in
      var env = tc.environment ?? [:]
      env["GOOGLE_APPLICATION_CREDENTIALS"] = path
      let adc = ADCConfig().with {
        $0.universeDomain = tc.configuredUniverseDomain
      }
      return try Credentials(configuration: .adc(adc), environment: env)
    }

    #expect(try await creds.universeDomain() == tc.expectedUniverseDomain)
  }

  // `ServiceAccountConfig` does not accept an environment map, so only environment-free cases
  // run directly against it; environment isolation cases are covered by `adcUniverseDomainResolution`.
  @Test(arguments: loadCases().filter { $0.environment == nil })
  func serviceAccountUniverseDomainResolution(_ tc: AuthUniverseDomainCase) async throws {
    let keyDict = SyntheticAuthFixtures.serviceAccountDictionary(
      universeDomain: tc.credentialJsonUniverseDomain
    )
    let config = ServiceAccountConfig(keyJSON: try SyntheticAuthFixtures.makeJSONData(keyDict))
      .with {
        $0.universeDomain = tc.configuredUniverseDomain
      }
    let creds = try Credentials(configuration: .serviceAccount(config))

    #expect(try await creds.universeDomain() == tc.expectedUniverseDomain)
  }
}
