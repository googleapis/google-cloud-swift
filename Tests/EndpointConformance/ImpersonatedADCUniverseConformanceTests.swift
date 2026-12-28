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

@Suite struct ImpersonatedADCUniverseConformanceTests {
  struct ImpersonatedADCUniverseCase: Decodable, Sendable, CustomTestStringConvertible {
    struct ImpersonationHop: Decodable, Sendable {
      let declaredUniverseDomain: String?
      let impersonationUrl: String
    }

    struct LeafCredential: Decodable, Sendable {
      let kind: String
      let declaredUniverseDomain: String?
    }

    struct ExpectedUniverse: Decodable, Sendable {
      let outerUniverseDomain: String
      let leafSourceUniverseDomain: String
    }

    let id: String
    let description: String
    let ruleIds: [String]
    let configuredUniverseDomain: String?
    let impersonationHops: [ImpersonationHop]
    let leafSource: LeafCredential
    let environment: [String: String]?
    let expectedUniverse: ExpectedUniverse?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let impersonatedAdcUniverseTests: [ImpersonatedADCUniverseCase]
  }

  private static func loadCases() -> [ImpersonatedADCUniverseCase] {
    ConformanceFixture.load("impersonated_adc_universe_tests", as: FixtureFile.self)
      .impersonatedAdcUniverseTests
  }

  @Test(arguments: loadCases())
  func impersonatedADCUniverseDomainResolution(_ tc: ImpersonatedADCUniverseCase) async throws {
    let jsonDict = makeDelegatedJSONDictionary(
      hops: tc.impersonationHops,
      leaf: tc.leafSource
    )
    try await SyntheticAuthFixtures.withTempJSONFile(jsonDict) { path in
      var env = tc.environment ?? [:]
      env["GOOGLE_APPLICATION_CREDENTIALS"] = path
      let adc = ADCConfig().with {
        $0.universeDomain = tc.configuredUniverseDomain
      }

      if let expectedError = tc.expectedError {
        let error = #expect(throws: CredentialsError.self) {
          _ = try Credentials(configuration: .adc(adc), environment: env)
        }
        assertDelegatedErrorCategory(error, expected: expectedError)
        return
      }

      let creds = try Credentials(configuration: .adc(adc), environment: env)
      let want = try #require(tc.expectedUniverse)
      #expect(try await creds.universeDomain() == want.outerUniverseDomain)
    }
  }

  private func makeDelegatedJSONDictionary(
    hops: [ImpersonatedADCUniverseCase.ImpersonationHop],
    leaf: ImpersonatedADCUniverseCase.LeafCredential
  ) -> [String: Any] {
    let leafDict: [String: Any]
    switch leaf.kind {
    case "SERVICE_ACCOUNT":
      leafDict = SyntheticAuthFixtures.serviceAccountDictionary(
        universeDomain: leaf.declaredUniverseDomain
      )
    case "AUTHORIZED_USER":
      leafDict = SyntheticAuthFixtures.authorizedUserDictionary(
        universeDomain: leaf.declaredUniverseDomain
      )
    default:
      preconditionFailure("Unsupported ADC leaf credential kind: \(leaf.kind)")
    }

    return hops.reversed().reduce(leafDict) { source, hop in
      var dict: [String: Any] = [
        "type": "impersonated_service_account",
        "service_account_impersonation_url": hop.impersonationUrl,
        "source_credentials": source,
      ]
      if let declared = hop.declaredUniverseDomain {
        dict["universe_domain"] = declared
      }
      return dict
    }
  }

  private func assertDelegatedErrorCategory(_ error: CredentialsError?, expected: String) {
    switch expected {
    case "CONFLICTING_UNIVERSE_DOMAIN":
      guard case .parseError = error else {
        Issue.record(
          "Expected CredentialsError.parseError for \(expected), got \(String(describing: error))"
        )
        return
      }
    case "UNSUPPORTED_UNIVERSE_DOMAIN":
      guard case .notSupported = error else {
        Issue.record(
          "Expected CredentialsError.notSupported for \(expected), got \(String(describing: error))"
        )
        return
      }
    default:
      Issue.record("Unhandled expected error category: \(expected)")
    }
  }
}
