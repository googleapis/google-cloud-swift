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

/// Exercises `auth_endpoint_tests.json` through the public `Credentials` configuration surface.
///
/// Note: Exact outbound STS/IAM URL string inspection for success cases requires an injectable
/// HTTPS transport or `@testable import GoogleAuth` (covered in `GoogleAuthTests`); this black-box
/// target verifies all eager validation rejections and successful construction of valid configs.
@Suite struct AuthEndpointConformanceTests {
  struct AuthEndpointCase: Decodable, Sendable, CustomTestStringConvertible {
    struct ServiceTemplate: Decodable, Sendable {
      let service: String
      let path: String
    }

    struct FixedInput: Decodable, Sendable {
      let rawUrl: String
      let requireNonRootPath: Bool?
      let allowQuery: Bool?
    }

    let id: String
    let description: String
    let ruleIds: [String]
    let template: ServiceTemplate?
    let fixed: FixedInput?
    let universeDomain: String
    let expectedUrl: String?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let authEndpointTests: [AuthEndpointCase]
  }

  private static func loadCases() -> [AuthEndpointCase] {
    ConformanceFixture.load("auth_endpoint_tests", as: FixtureFile.self).authEndpointTests
  }

  @Test(arguments: loadCases())
  func authEndpointValidation(_ tc: AuthEndpointCase) async throws {
    if let template = tc.template {
      try runTemplateCase(tc, template: template)
    } else if let fixed = tc.fixed {
      try await runFixedCase(tc, fixed: fixed)
    } else {
      Issue.record("AuthEndpointCase \(tc.id) has neither template nor fixed input")
    }
  }

  private func runTemplateCase(
    _ tc: AuthEndpointCase,
    template: AuthEndpointCase.ServiceTemplate
  ) throws {
    let buildCredentials: () throws -> Credentials = {
      switch template.service {
      case "sts":
        let config = ExternalAccountConfig(
          credentialSource: .programmatic(
            subjectTokenProvider: SyntheticAuthFixtures.StaticSubjectTokenProvider()
          ),
          audience:
            "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/p",
          subjectTokenType: .jwt
        ).with {
          $0.universeDomain = tc.universeDomain
        }
        return try Credentials(configuration: .externalAccount(config))
      case "iamcredentials":
        let source = try Credentials(configuration: .anonymous)
        let config = ImpersonatedServiceAccountConfig(
          sourceCredentials: source,
          targetPrincipal: "sa@proj.iam.gserviceaccount.com"
        ).with {
          $0.universeDomain = tc.universeDomain
        }
        return try Credentials(configuration: .impersonatedServiceAccount(config))
      default:
        preconditionFailure("Unsupported auth service template \(template.service)")
      }
    }

    if let expectedError = tc.expectedError {
      let error = #expect(throws: CredentialsError.self) {
        _ = try buildCredentials()
      }
      if let error {
        guard case .parseError = error else {
          Issue.record("Expected CredentialsError.parseError for \(expectedError), got \(error)")
          return
        }
      }
      return
    }

    let creds = try buildCredentials()
    _ = creds
  }

  private func runFixedCase(_ tc: AuthEndpointCase, fixed: AuthEndpointCase.FixedInput) async throws
  {
    let requireNonRoot = fixed.requireNonRootPath ?? false
    let allowQuery = fixed.allowQuery ?? true

    if requireNonRoot || !allowQuery {
      // Impersonation URL path: validated via `impersonated_service_account` ADC JSON.
      let json: [String: Any] = [
        "type": "impersonated_service_account",
        "service_account_impersonation_url": fixed.rawUrl,
        "universe_domain": tc.universeDomain,
        "source_credentials": SyntheticAuthFixtures.serviceAccountDictionary(
          universeDomain: tc.universeDomain
        ),
      ]
      try await SyntheticAuthFixtures.withTempJSONFile(json) { path in
        let env = ["GOOGLE_APPLICATION_CREDENTIALS": path]
        if let expectedError = tc.expectedError {
          let error = #expect(throws: CredentialsError.self) {
            _ = try Credentials(configuration: .adc(), environment: env)
          }
          if let error {
            guard case .parseError = error else {
              Issue.record(
                "Expected CredentialsError.parseError for \(expectedError), got \(error)"
              )
              return
            }
          }
          return
        }
        let creds = try Credentials(configuration: .adc(), environment: env)
        #expect(try await creds.universeDomain() == tc.universeDomain)
      }
      return
    }

    // STS fixed tokenURL path: validated via `ExternalAccountConfig.tokenURL`.
    if let expectedError = tc.expectedError {
      guard let url = URL(string: fixed.rawUrl) else {
        // Unparsable URL (such as empty IPv6 brackets) is already rejected at Foundation URL init.
        return
      }
      let config = ExternalAccountConfig(
        credentialSource: .programmatic(
          subjectTokenProvider: SyntheticAuthFixtures.StaticSubjectTokenProvider()
        ),
        audience:
          "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/p",
        subjectTokenType: .jwt,
        tokenURL: url
      ).with {
        $0.universeDomain = tc.universeDomain
      }
      let error = #expect(throws: CredentialsError.self) {
        _ = try Credentials(configuration: .externalAccount(config))
      }
      if let error {
        guard case .parseError = error else {
          Issue.record("Expected CredentialsError.parseError for \(expectedError), got \(error)")
          return
        }
      }
      return
    }

    let url = try #require(URL(string: fixed.rawUrl))
    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: SyntheticAuthFixtures.StaticSubjectTokenProvider()
      ),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/p",
      subjectTokenType: .jwt,
      tokenURL: url
    ).with {
      $0.universeDomain = tc.universeDomain
    }
    let creds = try Credentials(configuration: .externalAccount(config))
    #expect(try await creds.universeDomain() == tc.universeDomain)
  }
}
