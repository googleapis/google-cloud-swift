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

@Suite struct CredentialsConfigurationTests {
  private struct DummySubjectTokenProvider: SubjectTokenProvider {
    func subjectToken() async throws -> String {
      "dummy-subject-token"
    }
  }

  struct ConfigurationCase: Sendable, CustomTestStringConvertible {
    let name: String
    let configuration: CredentialsConfiguration
    let expectedPrefix: String
    let expectedSubstring: String?

    var testDescription: String { name }
  }

  static func nonAPIKeyCases() throws -> [ConfigurationCase] {
    let anonymousCredentials = try Credentials(configuration: .anonymous)
    let adcConfig = ADCConfig().with { $0.quotaProjectID = "adc-quota-project" }
    let serviceAccountConfig = ServiceAccountConfig(keyJSON: Data("{}".utf8)).with {
      $0.quotaProjectID = "sa-quota-project"
    }
    let userConfig = UserConfig(keyJSON: Data("{}".utf8)).with {
      $0.quotaProjectID = "user-quota-project"
    }
    let externalAccountConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: DummySubjectTokenProvider()),
      audience: "//iam.googleapis.com/locations/global/workforcePools/pool/providers/provider",
      subjectTokenType: .idToken
    ).with {
      $0.clientAuthentication = ClientAuthentication(
        clientID: "ext-client-id",
        clientSecret: "ext-secret-value"
      )
    }
    let impersonatedConfig = ImpersonatedServiceAccountConfig(
      sourceCredentials: anonymousCredentials,
      targetPrincipal: "target@example.iam.gserviceaccount.com"
    )
    let mdsConfig = MDSConfig().with { $0.quotaProjectID = "mds-quota-project" }
    let accessTokenConfig = AccessTokenConfig(token: "raw-access-token-secret").with {
      $0.quotaProjectID = "token-quota-project"
    }

    return [
      ConfigurationCase(
        name: "adc",
        configuration: .adc(adcConfig),
        expectedPrefix: "CredentialsConfiguration.adc(",
        expectedSubstring: "adc-quota-project"
      ),
      ConfigurationCase(
        name: "anonymous",
        configuration: .anonymous,
        expectedPrefix: "CredentialsConfiguration.anonymous",
        expectedSubstring: nil
      ),
      ConfigurationCase(
        name: "serviceAccount",
        configuration: .serviceAccount(serviceAccountConfig),
        expectedPrefix: "CredentialsConfiguration.serviceAccount(",
        expectedSubstring: "sa-quota-project"
      ),
      ConfigurationCase(
        name: "user",
        configuration: .user(userConfig),
        expectedPrefix: "CredentialsConfiguration.user(",
        expectedSubstring: "user-quota-project"
      ),
      ConfigurationCase(
        name: "externalAccount",
        configuration: .externalAccount(externalAccountConfig),
        expectedPrefix: "CredentialsConfiguration.externalAccount(",
        expectedSubstring: "ext-client-id"
      ),
      ConfigurationCase(
        name: "impersonatedServiceAccount",
        configuration: .impersonatedServiceAccount(impersonatedConfig),
        expectedPrefix: "CredentialsConfiguration.impersonatedServiceAccount(",
        expectedSubstring: "target@example.iam.gserviceaccount.com"
      ),
      ConfigurationCase(
        name: "mds",
        configuration: .mds(mdsConfig),
        expectedPrefix: "CredentialsConfiguration.mds(",
        expectedSubstring: "mds-quota-project"
      ),
      ConfigurationCase(
        name: "accessToken",
        configuration: .accessToken(accessTokenConfig),
        expectedPrefix: "CredentialsConfiguration.accessToken(",
        expectedSubstring: "token-quota-project"
      ),
    ]
  }

  @Test(
    arguments: [
      "super-secret-api-key-12345",
      "secret-with-\"quotes\"-and-\\backslash",
    ]
  )
  func apiKeyRedactsSecretInStringFormatting(secret: String) {
    let configuration = CredentialsConfiguration.apiKey(secret)
    let expected = "CredentialsConfiguration.apiKey(\"[redacted]\")"

    #expect(String(describing: configuration) == expected)
    #expect("\(configuration)" == expected)
    #expect(String(reflecting: configuration) == expected)
    #expect(String(describing: [configuration]) == "[\(expected)]")
    #expect(!String(describing: configuration).contains(secret))
    #expect(!String(reflecting: configuration).contains(secret))
  }

  @Test func apiKeyEmptyStringStillFormatsAsRedacted() {
    let configuration = CredentialsConfiguration.apiKey("")
    let expected = "CredentialsConfiguration.apiKey(\"[redacted]\")"

    #expect(String(describing: configuration) == expected)
    #expect(String(reflecting: configuration) == expected)
  }

  @Test func credentialsWithAPIKeyRedactsSecretInStringFormatting() throws {
    let secret = "super-secret-credentials-api-key"
    let credentials = try Credentials(configuration: .apiKey(secret))

    for output in [String(describing: credentials), String(reflecting: credentials)] {
      #expect(!output.contains(secret))
      #expect(output.contains("[redacted]"))
    }
  }

  @Test(arguments: try CredentialsConfigurationTests.nonAPIKeyCases())
  func nonAPIKeyCasesPreserveExpectedMetadata(testCase: ConfigurationCase) {
    let described = String(describing: testCase.configuration)
    let reflected = String(reflecting: testCase.configuration)

    #expect(described == reflected)
    #expect(described.hasPrefix(testCase.expectedPrefix))
    if let expectedSubstring = testCase.expectedSubstring {
      #expect(described.contains(expectedSubstring))
    }
    #expect(!described.contains("ext-secret-value"))
    #expect(!described.contains("raw-access-token-secret"))
  }
}
