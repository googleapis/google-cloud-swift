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
@_spi(GoogleCloudInternal) import GoogleGax
import Testing

@Suite struct UniverseDomainConformanceTests {
  struct UniverseDomainCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let description: String
    let ruleIds: [String]
    let layer: String
    let precedencePolicy: String?
    let configuredUniverseDomain: String?
    let credentialJsonUniverseDomain: String?
    let aliasUniverseDomain: String?
    let environment: [String: String]?
    let expectedUniverseDomain: String?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  struct DelegatedAuthUniverseCase: Decodable, Sendable, CustomTestStringConvertible {
    struct Layer: Decodable, Sendable {
      let kind: String
      let declaredUniverseDomain: String?
      let impersonationUrl: String?
    }

    struct ExpectedUniverse: Decodable, Sendable {
      let outerUniverseDomain: String
      let leafSourceUniverseDomain: String
    }

    let id: String
    let description: String
    let ruleIds: [String]
    let configuredUniverseDomain: String?
    let layers: [Layer]
    let environment: [String: String]?
    let expectedUniverse: ExpectedUniverse?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let universeDomainTests: [UniverseDomainCase]
    let delegatedAuthUniverseTests: [DelegatedAuthUniverseCase]
  }

  private static func loadFlatCases() -> [UniverseDomainCase] {
    let tests = ConformanceFixture.load("universe_domain_tests", as: FixtureFile.self)
      .universeDomainTests
    return tests.filter { tc in
      // Swift has a single statically typed `universeDomain` property (no dual-case alias).
      guard tc.aliasUniverseDomain == nil else { return false }
      return tc.precedencePolicy == nil
        || tc.precedencePolicy == ConformanceFixture.precedencePolicy
    }
  }

  private static func loadDelegatedCases() -> [DelegatedAuthUniverseCase] {
    ConformanceFixture.load("universe_domain_tests", as: FixtureFile.self)
      .delegatedAuthUniverseTests
  }

  @Test(arguments: loadFlatCases())
  func flatUniverseDomainResolution(_ tc: UniverseDomainCase) async throws {
    switch tc.layer {
    case "AUTH":
      try await runAuthCase(tc)
    case "CLIENT":
      try runClientCase(tc)
    default:
      Issue.record("Unexpected target layer \(tc.layer)")
    }
  }

  private func runAuthCase(_ tc: UniverseDomainCase) async throws {
    let keyDict = SyntheticAuthFixtures.serviceAccountDictionary(
      universeDomain: tc.credentialJsonUniverseDomain
    )
    let creds: Credentials
    if tc.environment != nil {
      creds = try await SyntheticAuthFixtures.withTempJSONFile(keyDict) { path in
        var env = tc.environment ?? [:]
        env["GOOGLE_APPLICATION_CREDENTIALS"] = path
        let adc = ADCConfig().with {
          $0.universeDomain = tc.configuredUniverseDomain
        }
        return try Credentials(configuration: .adc(adc), environment: env)
      }
    } else {
      let config = ServiceAccountConfig(keyJSON: try SyntheticAuthFixtures.makeJSONData(keyDict))
        .with {
          $0.universeDomain = tc.configuredUniverseDomain
        }
      creds = try Credentials(configuration: .serviceAccount(config))
    }

    let expected = try #require(tc.expectedUniverseDomain)
    #expect(try await creds.universeDomain() == expected)
  }

  private func runClientCase(_ tc: UniverseDomainCase) throws {
    let resolved = _UniverseDomain.resolveClient(
      configured: tc.configuredUniverseDomain,
      environment: tc.environment ?? [:]
    )
    if let expectedError = tc.expectedError {
      let error = #expect(throws: ClientError.self) {
        _ = try _ServiceEndpoint.service("example").resolve(universeDomain: resolved)
      }
      if let error {
        guard case .invalidEndpoint = error else {
          Issue.record("Expected \(expectedError), got \(error)")
          return
        }
      }
      return
    }
    let expected = try #require(tc.expectedUniverseDomain)
    #expect(resolved.rawValue == expected)
  }

  @Test(arguments: loadDelegatedCases())
  func delegatedAuthUniverseDomainResolution(_ tc: DelegatedAuthUniverseCase) async throws {
    if tc.layers.first?.kind == "IMPERSONATED_TEMPLATE" {
      try await runProgrammaticImpersonationCase(tc)
      return
    }

    let jsonDict = makeDelegatedJSONDictionary(layers: tc.layers[...])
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

  private func runProgrammaticImpersonationCase(_ tc: DelegatedAuthUniverseCase) async throws {
    let leafLayer = try #require(tc.layers.last)
    let sourceCreds: Credentials
    switch leafLayer.kind {
    case "EXTERNAL_ACCOUNT":
      let config = ExternalAccountConfig(
        credentialSource: .programmatic(
          subjectTokenProvider: SyntheticAuthFixtures.StaticSubjectTokenProvider()
        ),
        audience:
          "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/p",
        subjectTokenType: .jwt
      ).with {
        $0.universeDomain = leafLayer.declaredUniverseDomain
      }
      sourceCreds = try Credentials(configuration: .externalAccount(config))
    case "SERVICE_ACCOUNT":
      let keyDict = SyntheticAuthFixtures.serviceAccountDictionary(
        universeDomain: leafLayer.declaredUniverseDomain
      )
      sourceCreds = try Credentials(
        configuration: .serviceAccount(
          ServiceAccountConfig(keyJSON: try SyntheticAuthFixtures.makeJSONData(keyDict))
        )
      )
    default:
      Issue.record("Unsupported programmatic leaf kind \(leafLayer.kind)")
      return
    }

    let config = ImpersonatedServiceAccountConfig(
      sourceCredentials: sourceCreds,
      targetPrincipal: "target@proj.iam.gserviceaccount.com"
    ).with {
      $0.universeDomain = tc.configuredUniverseDomain ?? tc.layers.first?.declaredUniverseDomain
    }
    let creds = try Credentials(configuration: .impersonatedServiceAccount(config))
    let want = try #require(tc.expectedUniverse)
    #expect(try await creds.universeDomain() == want.outerUniverseDomain)
    #expect(try await sourceCreds.universeDomain() == want.leafSourceUniverseDomain)
  }

  private func makeDelegatedJSONDictionary(
    layers: ArraySlice<DelegatedAuthUniverseCase.Layer>
  ) -> [String: Any] {
    guard let first = layers.first else {
      preconditionFailure("Delegated auth test must include at least one layer")
    }
    switch first.kind {
    case "SERVICE_ACCOUNT":
      return SyntheticAuthFixtures.serviceAccountDictionary(
        universeDomain: first.declaredUniverseDomain
      )
    case "AUTHORIZED_USER":
      return SyntheticAuthFixtures.authorizedUserDictionary(
        universeDomain: first.declaredUniverseDomain
      )
    case "IMPERSONATED_FIXED_URL":
      let source = makeDelegatedJSONDictionary(layers: layers.dropFirst())
      var dict: [String: Any] = [
        "type": "impersonated_service_account",
        "service_account_impersonation_url":
          first.impersonationUrl ?? SyntheticAuthFixtures.defaultImpersonationURL,
        "source_credentials": source,
      ]
      if let declared = first.declaredUniverseDomain {
        dict["universe_domain"] = declared
      }
      return dict
    default:
      preconditionFailure("Unsupported ADC JSON layer kind: \(first.kind)")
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
