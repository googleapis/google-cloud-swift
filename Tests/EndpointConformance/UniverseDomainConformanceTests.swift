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
  private static func loadFlatCases() -> [UniverseDomainCase] {
    let tests = loadConformanceFixture("universe_domain_tests").universeDomainTests ?? []
    return tests.filter { tc in
      // Swift has a single statically typed `universeDomain` property (no dual-case alias).
      guard tc.aliasUniverseDomain == nil else { return false }
      return tc.precedencePolicy == nil
        || tc.precedencePolicy == ConformanceProfile.precedencePolicy
    }
  }

  private static func loadDelegatedCases() -> [DelegatedAuthUniverseCase] {
    loadConformanceFixture("universe_domain_tests").delegatedAuthUniverseTests ?? []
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
      guard case .invalidEndpoint = error else {
        Issue.record("Expected \(expectedError), got \(String(describing: error))")
        return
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

    let jsonDict = try SyntheticAuthFixtures.makeDelegatedJSONDictionary(layers: tc.layers[...])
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
        credentialSource: .programmatic(subjectTokenProvider: StaticSubjectTokenProvider()),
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

  private func assertDelegatedErrorCategory(_ error: CredentialsError?, expected: String) {
    switch expected {
    case "CONFLICTING_UNIVERSE_DOMAIN":
      guard case .parseError = error else {
        Issue.record(
          "Expected CredentialsError.parseError for \(expected), got \(String(describing: error))")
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
