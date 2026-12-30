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
  /// A single test case from `impersonated_adc_universe_tests.json`
  /// (`ImpersonatedAdcUniverseTest` in `tests.proto`).
  struct ImpersonatedADCUniverseCase: Decodable, Sendable, CustomTestStringConvertible {
    /// One `impersonated_service_account` wrapper layer in the ADC JSON chain.
    struct ImpersonationHop: Decodable, Sendable {
      /// Optional `"universe_domain"` field declared on this wrapper JSON object
      /// (`nil` or `""` treated as omitted).
      let declaredUniverseDomain: String?
      /// Fixed `"service_account_impersonation_url"` for this hop (verifies no host inference).
      let impersonationUrl: String
    }

    /// Leaf credential wrapped by the innermost impersonation hop (`AdcLeafCredential`).
    struct LeafCredential: Decodable, Sendable {
      /// Supported ADC leaf JSON credential types.
      enum Kind: String, Decodable, Sendable {
        /// `"type": "service_account"` JSON key file.
        case serviceAccount = "SERVICE_ACCOUNT"
        /// `"type": "authorized_user"` JSON credentials (GDU-only).
        case authorizedUser = "AUTHORIZED_USER"
      }

      /// Concrete leaf credential JSON type to synthesize.
      let kind: Kind
      /// Optional `"universe_domain"` field declared on the leaf credential JSON
      /// (`nil` or `""` treated as omitted).
      let declaredUniverseDomain: String?
    }

    /// Expected resolved universe domains at the outer wrapper and leaf source.
    struct ExpectedUniverse: Decodable, Sendable {
      /// Expected `universeDomain()` reported by the outermost impersonated credentials.
      let outerUniverseDomain: String
      /// Expected `universeDomain()` of the leaf source credentials.
      let leafSourceUniverseDomain: String
    }

    /// Language-neutral error category expected when delegated chain construction fails.
    enum ExpectedError: String, Decodable, Sendable {
      /// Two layers (or the ADC override and a layer) declared different non-empty universe domains.
      case conflictingUniverseDomain = "CONFLICTING_UNIVERSE_DOMAIN"
      /// A non-GDU universe domain was propagated to a GDU-only leaf such as `authorized_user`.
      case unsupportedUniverseDomain = "UNSUPPORTED_UNIVERSE_DOMAIN"
    }

    /// Stable conformance test vector identifier (for example, `"UD-DEL-001"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["UD-08"]`).
    let ruleIds: [String]
    /// Optional explicit `ADCConfig.universeDomain` override applied to the outermost wrapper.
    let configuredUniverseDomain: String?
    /// Ordered impersonation wrappers from outermost (index 0) to innermost.
    let impersonationHops: [ImpersonationHop]
    /// Leaf source credential wrapped by the innermost impersonation hop.
    let leafSource: LeafCredential
    /// Optional process environment map verifying Auth never reads `GOOGLE_CLOUD_UNIVERSE_DOMAIN`.
    let environment: [String: String]?
    /// Expected resolved universe domains when construction succeeds.
    let expectedUniverse: ExpectedUniverse?
    /// Expected error category when construction must fail.
    let expectedError: ExpectedError?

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
    case .serviceAccount:
      leafDict = SyntheticAuthFixtures.serviceAccountDictionary(
        universeDomain: leaf.declaredUniverseDomain
      )
    case .authorizedUser:
      leafDict = SyntheticAuthFixtures.authorizedUserDictionary(
        universeDomain: leaf.declaredUniverseDomain
      )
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

  private func assertDelegatedErrorCategory(
    _ error: CredentialsError?,
    expected: ImpersonatedADCUniverseCase.ExpectedError
  ) {
    switch expected {
    case .conflictingUniverseDomain:
      guard case .parseError = error else {
        Issue.record(
          "Expected CredentialsError.parseError for \(expected), got \(String(describing: error))"
        )
        return
      }
    case .unsupportedUniverseDomain:
      guard case .notSupported = error else {
        Issue.record(
          "Expected CredentialsError.notSupported for \(expected), got \(String(describing: error))"
        )
        return
      }
    }
  }
}
