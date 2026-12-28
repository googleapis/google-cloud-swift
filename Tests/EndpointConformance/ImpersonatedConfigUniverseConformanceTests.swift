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
import GoogleAuth
import Testing

@Suite struct ImpersonatedConfigUniverseConformanceTests {
  struct ImpersonatedConfigUniverseCase: Decodable, Sendable, CustomTestStringConvertible {
    struct SourceCredential: Decodable, Sendable {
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
    let source: SourceCredential
    let expectedUniverse: ExpectedUniverse?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let impersonatedConfigUniverseTests: [ImpersonatedConfigUniverseCase]
  }

  private static func loadCases() -> [ImpersonatedConfigUniverseCase] {
    ConformanceFixture.load("impersonated_config_universe_tests", as: FixtureFile.self)
      .impersonatedConfigUniverseTests
  }

  @Test(arguments: loadCases())
  func impersonatedConfigUniverseDomainResolution(_ tc: ImpersonatedConfigUniverseCase)
    async throws
  {
    let sourceCreds: Credentials
    switch tc.source.kind {
    case "EXTERNAL_ACCOUNT":
      let config = ExternalAccountConfig(
        credentialSource: .programmatic(
          subjectTokenProvider: SyntheticAuthFixtures.StaticSubjectTokenProvider()
        ),
        audience:
          "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/p",
        subjectTokenType: .jwt
      ).with {
        $0.universeDomain = tc.source.declaredUniverseDomain
      }
      sourceCreds = try Credentials(configuration: .externalAccount(config))
    case "SERVICE_ACCOUNT":
      let keyDict = SyntheticAuthFixtures.serviceAccountDictionary(
        universeDomain: tc.source.declaredUniverseDomain
      )
      sourceCreds = try Credentials(
        configuration: .serviceAccount(
          ServiceAccountConfig(keyJSON: try SyntheticAuthFixtures.makeJSONData(keyDict))
        )
      )
    default:
      Issue.record("Unsupported programmatic source kind \(tc.source.kind)")
      return
    }

    let config = ImpersonatedServiceAccountConfig(
      sourceCredentials: sourceCreds,
      targetPrincipal: "target@proj.iam.gserviceaccount.com"
    ).with {
      $0.universeDomain = tc.configuredUniverseDomain
    }

    if let expectedError = tc.expectedError {
      let error = #expect(throws: CredentialsError.self) {
        _ = try Credentials(configuration: .impersonatedServiceAccount(config))
      }
      if error == nil {
        Issue.record("Expected \(expectedError), but construction succeeded")
      }
      return
    }

    let creds = try Credentials(configuration: .impersonatedServiceAccount(config))
    let want = try #require(tc.expectedUniverse)
    #expect(try await creds.universeDomain() == want.outerUniverseDomain)
    #expect(try await sourceCreds.universeDomain() == want.leafSourceUniverseDomain)
  }
}
