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
  /// A single test case from `impersonated_config_universe_tests.json`
  /// (`ImpersonatedConfigUniverseTest` in `tests.proto`).
  struct ImpersonatedConfigUniverseCase: Decodable, Sendable, CustomTestStringConvertible {
    /// Programmatic source credential wrapped by `ImpersonatedServiceAccountConfig`.
    struct SourceCredential: Decodable, Sendable {
      /// Supported programmatic source credential types (`ProgrammaticSourceCredential.Kind`).
      enum Kind: String, Decodable, Sendable {
        /// Programmatic Workload Identity Federation (`ExternalAccountConfig`).
        case externalAccount = "EXTERNAL_ACCOUNT"
        /// Programmatic service account key (`ServiceAccountConfig`).
        case serviceAccount = "SERVICE_ACCOUNT"
      }

      /// Concrete programmatic source credential type to construct.
      let kind: Kind
      /// Optional `universeDomain` configured on the source credential.
      let declaredUniverseDomain: String?
    }

    /// Expected resolved universe domains at the outer wrapper and source credential.
    struct ExpectedUniverse: Decodable, Sendable {
      /// Expected `universeDomain()` reported by the impersonated credentials.
      let outerUniverseDomain: String
      /// Expected `universeDomain()` reported by the underlying source credentials.
      let leafSourceUniverseDomain: String
    }

    /// Language-neutral error category expected when programmatic impersonation fails.
    enum ExpectedError: String, Decodable, Sendable {
      /// Configured wrapper universe domain conflicts with the source credential universe domain.
      case conflictingUniverseDomain = "CONFLICTING_UNIVERSE_DOMAIN"
      /// Source credential does not support the resolved universe domain.
      case unsupportedUniverseDomain = "UNSUPPORTED_UNIVERSE_DOMAIN"
    }

    /// Stable conformance test vector identifier (for example, `"UD-DEL-004"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["UD-08"]`).
    let ruleIds: [String]
    /// Optional explicit `ImpersonatedServiceAccountConfig.universeDomain` override.
    let configuredUniverseDomain: String?
    /// Underlying source credential wrapped by `ImpersonatedServiceAccountConfig`.
    let source: SourceCredential
    /// Expected resolved universe domains when construction succeeds.
    let expectedUniverse: ExpectedUniverse?
    /// Expected error category when construction must fail.
    let expectedError: ExpectedError?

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
    case .externalAccount:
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
    case .serviceAccount:
      let keyDict = SyntheticAuthFixtures.serviceAccountDictionary(
        universeDomain: tc.source.declaredUniverseDomain
      )
      sourceCreds = try Credentials(
        configuration: .serviceAccount(
          ServiceAccountConfig(keyJSON: try SyntheticAuthFixtures.makeJSONData(keyDict))
        )
      )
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
      switch expectedError {
      case .conflictingUniverseDomain:
        if let error {
          guard case .parseError = error else {
            Issue.record("Expected CredentialsError.parseError for \(expectedError), got \(error)")
            return
          }
        }
      case .unsupportedUniverseDomain:
        if let error {
          guard case .notSupported = error else {
            Issue.record(
              "Expected CredentialsError.notSupported for \(expectedError), got \(error)"
            )
            return
          }
        }
      }
      return
    }

    let creds = try Credentials(configuration: .impersonatedServiceAccount(config))
    let want = try #require(tc.expectedUniverse)
    #expect(try await creds.universeDomain() == want.outerUniverseDomain)
    #expect(try await sourceCreds.universeDomain() == want.leafSourceUniverseDomain)
  }
}
