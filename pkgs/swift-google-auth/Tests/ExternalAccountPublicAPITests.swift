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

/// Public-only API tests verifying that `ExternalAccountConfig` and `SubjectTokenProvider`
/// can be configured, mutated, mocked, and wrapped by forwarding decorators using plain
/// `import GoogleAuth` (never `@testable import`).
@Suite struct ExternalAccountPublicAPITests {
  private struct MockSubjectTokenProvider: SubjectTokenProvider {
    let token: String

    func subjectToken() async throws -> String {
      token
    }
  }

  private actor ForwardingSubjectTokenProvider: SubjectTokenProvider {
    private let inner: any SubjectTokenProvider
    private(set) var callCount = 0

    init(wrapping inner: any SubjectTokenProvider) {
      self.inner = inner
    }

    func subjectToken() async throws -> String {
      callCount += 1
      return try await inner.subjectToken()
    }
  }

  @Test func mockAndForwardingDecoratorWithPublicTokenURLConfiguration() async throws {
    let mock = MockSubjectTokenProvider(token: "decorated-subject-token")
    let decorator = ForwardingSubjectTokenProvider(wrapping: mock)

    #expect(try await decorator.subjectToken() == "decorated-subject-token")
    #expect(await decorator.callCount == 1)

    let regionalURL = try #require(
      URL(string: "https://sts.us-central1.rep.googleapis.com/v1/token")
    )
    var config = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: decorator),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/pool/providers/prov",
      subjectTokenType: .idToken
    )
    #expect(config.tokenURL == nil)

    config.tokenURL = regionalURL
    #expect(config.tokenURL == regionalURL)

    let clearedConfig = config.with {
      $0.tokenURL = nil
    }
    #expect(clearedConfig.tokenURL == nil)

    let customUniverse = "my-universe-domain.com"
    let customUniverseConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: decorator),
      audience:
        "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/pool/providers/prov",
      subjectTokenType: .idToken
    ).with {
      $0.universeDomain = customUniverse
    }
    #expect(customUniverseConfig.tokenURL == nil)

    let credentials = try Credentials(configuration: .externalAccount(customUniverseConfig))
    #expect(credentials.accessTokenProvider != nil)
    #expect(try await credentials.universeDomain() == customUniverse)
  }

  @Test func configuresServiceAccountImpersonationAndQuotaProject() async throws {
    let mock = MockSubjectTokenProvider(token: "decorated-subject-token")
    let customUniverse = "apis-tpclp.goog"

    let principalImpersonation = ExternalAccountConfig.ServiceAccountImpersonation(
      targetPrincipal: "workload-sa@my-project.iam.gserviceaccount.com"
    ).with {
      $0.delegates = ["delegate@my-project.iam.gserviceaccount.com"]
      $0.lifetime = .seconds(1800)
    }

    switch principalImpersonation.target {
    case .principal(let principal):
      #expect(principal == "workload-sa@my-project.iam.gserviceaccount.com")
    case .url:
      Issue.record("Expected principal target")
    @unknown default:
      Issue.record("Unexpected target case")
    }
    #expect(principalImpersonation.delegates == ["delegate@my-project.iam.gserviceaccount.com"])
    #expect(principalImpersonation.lifetime == .seconds(1800))

    let principalConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: mock),
      audience:
        "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/pool/providers/prov",
      subjectTokenType: .idToken
    ).with {
      $0.quotaProjectID = "billing-project"
      $0.universeDomain = customUniverse
      $0.serviceAccountImpersonation = principalImpersonation
    }
    #expect(principalConfig.quotaProjectID == "billing-project")
    #expect(principalConfig.serviceAccountImpersonation == principalImpersonation)

    let principalCreds = try Credentials(configuration: .externalAccount(principalConfig))
    #expect(principalCreds.accessTokenProvider != nil)
    #expect(try await principalCreds.universeDomain() == customUniverse)

    let fixedURL = try #require(
      URL(
        string:
          "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/workload-sa@my-project.iam.gserviceaccount.com:generateAccessToken"
      )
    )
    let urlImpersonation = ExternalAccountConfig.ServiceAccountImpersonation(url: fixedURL)
    switch urlImpersonation.target {
    case .url(let url):
      #expect(url == fixedURL)
    case .principal:
      Issue.record("Expected url target")
    @unknown default:
      Issue.record("Unexpected target case")
    }
    let urlConfig = principalConfig.with {
      $0.serviceAccountImpersonation = urlImpersonation
    }
    let urlCreds = try Credentials(configuration: .externalAccount(urlConfig))
    #expect(urlCreds.accessTokenProvider != nil)
    #expect(try await urlCreds.universeDomain() == customUniverse)
  }

  @Test func configuresFileAndURLCredentialSourcesAndSAML2TokenType() async throws {
    #expect(
      ExternalAccountConfig.SubjectTokenType.saml2.rawValue
        == "urn:ietf:params:oauth:token-type:saml2"
    )

    let fileSource = ExternalAccountConfig.FileCredentialSource(
      path: "/var/run/secrets/tokens/gcp-ksa"
    ).with {
      $0.format = .json(subjectTokenFieldName: "id_token")
    }
    #expect(fileSource.path == "/var/run/secrets/tokens/gcp-ksa")
    #expect(fileSource.format == .json(subjectTokenFieldName: "id_token"))

    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/pool/providers/prov"
    let fileConfig = ExternalAccountConfig(
      credentialSource: .file(fileSource),
      audience: audience,
      subjectTokenType: .saml2
    )
    let fileCreds = try Credentials(configuration: .externalAccount(fileConfig))
    #expect(fileCreds.accessTokenProvider != nil)
    #expect(try await fileCreds.universeDomain() == Credentials.defaultUniverseDomain)

    let imdsURL = try #require(
      URL(string: "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01")
    )
    let urlSource = ExternalAccountConfig.URLCredentialSource(url: imdsURL).with {
      $0.headers = ["Authorization": "Bearer secret-public-api-token", "Metadata": "True"]
      $0.format = .text
    }
    #expect(urlSource.url == imdsURL)
    #expect(urlSource.headers["Metadata"] == "True")
    #expect(urlSource.format == .text)
    #expect(!String(describing: urlSource).contains("secret-public-api-token"))
    #expect(!String(reflecting: urlSource).contains("secret-public-api-token"))
    #expect(String(describing: urlSource).contains("[redacted]"))

    let urlConfig = ExternalAccountConfig(
      credentialSource: .url(urlSource),
      audience: audience,
      subjectTokenType: .jwt
    )
    let urlCreds = try Credentials(configuration: .externalAccount(urlConfig))
    #expect(urlCreds.accessTokenProvider != nil)
    #expect(try await urlCreds.universeDomain() == Credentials.defaultUniverseDomain)
  }

  @Test func initializesExternalAccountConfigFromJSONAndAllowsOverrides() async throws {
    let customUniverse = "apis-tpclp.goog"
    let json = """
      {
        "type": "external_account",
        "audience": "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id",
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "universe_domain": "\(customUniverse)",
        "quota_project_id": "json-quota",
        "credential_source": {
          "file": "/var/run/secrets/tokens/gcp-ksa"
        }
      }
      """

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8)).with {
      $0.quotaProjectID = "override-quota"
      $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
    }
    #expect(config.quotaProjectID == "override-quota")
    #expect(config.universeDomain == customUniverse)
    #expect(config.tokenURL == nil)

    let creds = try Credentials(configuration: .externalAccount(config))
    #expect(creds.accessTokenProvider != nil)
    #expect(try await creds.universeDomain() == customUniverse)
  }

  @Test func configuresAWSCredentialSourceAndAWS4RequestTokenType() async throws {
    #expect(
      ExternalAccountConfig.SubjectTokenType.aws4Request.rawValue
        == "urn:ietf:params:aws:token-type:aws4_request"
    )
    let imdsv2URL = try #require(URL(string: "http://169.254.169.254/latest/api/token"))
    let awsSource = ExternalAccountConfig.AWSCredentialSource().with {
      $0.imdsv2SessionTokenURL = imdsv2URL
    }
    #expect(awsSource.environmentID == "aws1")
    #expect(awsSource.imdsv2SessionTokenURL == imdsv2URL)

    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/aws"
    let config = ExternalAccountConfig(
      credentialSource: .aws(awsSource),
      audience: audience,
      subjectTokenType: .aws4Request
    )
    let creds = try Credentials(configuration: .externalAccount(config))
    #expect(creds.accessTokenProvider != nil)
    #expect(try await creds.universeDomain() == Credentials.defaultUniverseDomain)
  }

  @Test func configuresExecutableCredentialSource() async throws {
    let execSource = ExternalAccountConfig.ExecutableCredentialSource(
      command: "/usr/local/bin/get-token --env prod"
    ).with {
      $0.timeout = .seconds(20)
      $0.outputFile = "/tmp/pluggable-cache.json"
    }
    #expect(execSource.command == "/usr/local/bin/get-token --env prod")
    #expect(execSource.timeout == .seconds(20))
    #expect(execSource.outputFile == "/tmp/pluggable-cache.json")
    #expect(ExternalAccountConfig.ExecutableCredentialSource.defaultTimeout == .seconds(30))
    #expect(ExternalAccountConfig.ExecutableCredentialSource.minimumTimeout == .seconds(5))
    #expect(ExternalAccountConfig.ExecutableCredentialSource.maximumTimeout == .seconds(120))

    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/exec"
    let config = ExternalAccountConfig(
      credentialSource: .executable(execSource),
      audience: audience,
      subjectTokenType: .jwt
    )
    let creds = try Credentials(configuration: .externalAccount(config))
    #expect(creds.accessTokenProvider != nil)
    #expect(try await creds.universeDomain() == Credentials.defaultUniverseDomain)
  }
}
