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
  /// A single test case from `auth_universe_domain_tests.json`
  /// (`AuthUniverseDomainTest` in `tests.proto`).
  struct AuthUniverseDomainCase: Decodable, Sendable, CustomTestStringConvertible {
    /// Stable conformance test vector identifier (for example, `"UD-001"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["UD-01", "UD-02"]`).
    let ruleIds: [String]
    /// Optional explicit `universeDomain` override on `ADCConfig` or `ServiceAccountConfig`.
    /// Empty string `""` is treated as unset.
    let configuredUniverseDomain: String?
    /// Optional `"universe_domain"` field inside the credential JSON file (fallback beneath
    /// `configuredUniverseDomain`; empty string `""` is treated as unset).
    let credentialJsonUniverseDomain: String?
    /// Optional process environment variables injected into ADC resolution to verify Auth ignores
    /// `GOOGLE_CLOUD_UNIVERSE_DOMAIN`.
    let environment: [String: String]?
    /// Expected resolved universe domain string returned by `Credentials.universeDomain()`.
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
