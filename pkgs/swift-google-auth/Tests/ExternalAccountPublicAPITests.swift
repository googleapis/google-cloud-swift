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

  @Test func configuresPrincipalServiceAccountImpersonationAndQuotaProject() async throws {
    let mock = MockSubjectTokenProvider(token: "decorated-subject-token")
    let customUniverse = "apis-tpclp.goog"

    let principalImpersonation = ExternalAccountConfig.ServiceAccountImpersonation(
      target: .principal("workload-sa@my-project.iam.gserviceaccount.com")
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
  }

  @Test func configuresURLServiceAccountImpersonation() async throws {
    let mock = MockSubjectTokenProvider(token: "decorated-subject-token")
    let customUniverse = "apis-tpclp.goog"
    let fixedURL = try #require(
      URL(
        string:
          "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/workload-sa@my-project.iam.gserviceaccount.com:generateAccessToken"
      )
    )
    let urlImpersonation = ExternalAccountConfig.ServiceAccountImpersonation(target: .url(fixedURL))
    switch urlImpersonation.target {
    case .url(let url):
      #expect(url == fixedURL)
    case .principal:
      Issue.record("Expected url target")
    @unknown default:
      Issue.record("Unexpected target case")
    }

    let urlConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: mock),
      audience:
        "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/pool/providers/prov",
      subjectTokenType: .idToken
    ).with {
      $0.universeDomain = customUniverse
      $0.serviceAccountImpersonation = urlImpersonation
    }
    let urlCreds = try Credentials(configuration: .externalAccount(urlConfig))
    #expect(urlCreds.accessTokenProvider != nil)
    #expect(try await urlCreds.universeDomain() == customUniverse)
  }

  @Test func constructsAndMutatesServiceAccountImpersonationFromTarget() throws {
    let fixedURL = try #require(
      URL(
        string:
          "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/workload-sa@my-project.iam.gserviceaccount.com:generateAccessToken"
      )
    )
    let targetValue: ExternalAccountConfig.ServiceAccountImpersonation.Target = .principal(
      "initial-sa@my-project.iam.gserviceaccount.com"
    )
    let fromTarget = ExternalAccountConfig.ServiceAccountImpersonation(target: targetValue).with {
      $0.target = .url(fixedURL)
    }
    let expected = ExternalAccountConfig.ServiceAccountImpersonation(target: .url(fixedURL))
    #expect(fromTarget == expected)
    #expect(Set([fromTarget, expected]).count == 1)
  }

  @Test func mutatesExternalAccountConfigPropertiesWithFluentBuilder() {
    let firstProvider = MockSubjectTokenProvider(token: "first")
    let secondProvider = MockSubjectTokenProvider(token: "second")
    let initialAudience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p1/providers/p1"
    let updatedAudience =
      "//iam.googleapis.com/projects/456/locations/global/workloadIdentityPools/p2/providers/p2"

    let mutatedConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: firstProvider),
      audience: initialAudience,
      subjectTokenType: .idToken
    ).with {
      $0.credentialSource = .programmatic(subjectTokenProvider: secondProvider)
      $0.audience = updatedAudience
      $0.subjectTokenType = .jwt
    }
    #expect(mutatedConfig.audience == updatedAudience)
    #expect(mutatedConfig.subjectTokenType == .jwt)
  }

  @Test func redactsProgrammaticSubjectTokenProviderInDescriptions() throws {
    let secret = "super-secret-subject-token"
    let secretProvider = MockSubjectTokenProvider(token: secret)
    let source = ExternalAccountConfig.CredentialSource.programmatic(
      subjectTokenProvider: secretProvider
    )
    let directConfig = ExternalAccountConfig(
      credentialSource: source,
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
      subjectTokenType: .jwt
    )
    let impersonatedConfig = directConfig.with {
      $0.serviceAccountImpersonation = .init(
        target: .principal("workload-sa@my-project.iam.gserviceaccount.com")
      )
    }
    let directCreds = try Credentials(configuration: .externalAccount(directConfig))
    let impersonatedCreds = try Credentials(configuration: .externalAccount(impersonatedConfig))

    let outputs = [
      String(describing: source),
      String(reflecting: source),
      String(describing: directConfig),
      String(reflecting: directConfig),
      String(describing: directCreds),
      String(reflecting: directCreds),
      String(describing: impersonatedCreds),
      String(reflecting: impersonatedCreds),
    ]
    for output in outputs {
      #expect(!output.contains(secret))
      #expect(output.contains("[redacted]"))
    }
  }

  @Test func saml2SubjectTokenTypeRawValueAndHashable() {
    let saml2 = ExternalAccountConfig.SubjectTokenType.saml2
    #expect(saml2.rawValue == "urn:ietf:params:oauth:token-type:saml2")
    #expect(saml2 == ExternalAccountConfig.SubjectTokenType(rawValue: saml2.rawValue))
    #expect(Set([saml2, .jwt, .idToken]).count == 3)
  }

  @Test func fileCredentialSourcePublicAPIAndFormatErgonomics() async throws {
    let initial = ExternalAccountConfig.FileCredentialSource(
      path: "/var/run/secrets/tokens/initial"
    )
    #expect(initial.format == .text)
    let fileSource = initial.with {
      $0.path = "/var/run/secrets/tokens/gcp-ksa"
      $0.format = .json(subjectTokenFieldName: "id_token")
    }
    let expected = ExternalAccountConfig.FileCredentialSource(
      path: "/var/run/secrets/tokens/gcp-ksa"
    ).with {
      $0.format = .json(subjectTokenFieldName: "id_token")
    }
    #expect(fileSource == expected)
    #expect(Set([fileSource, expected]).count == 1)
    #expect(fileSource != initial)
    #expect(Set([fileSource.format, .text]).count == 2)

    switch fileSource.format {
    case .json(let fieldName):
      #expect(fieldName == "id_token")
    case .text:
      Issue.record("Expected JSON format")
    @unknown default:
      Issue.record("Unexpected format case")
    }

    let wrappedFileSource = ExternalAccountConfig.CredentialSource.file(fileSource)
    #expect(String(describing: wrappedFileSource).contains("/var/run/secrets/tokens/gcp-ksa"))
    #expect(String(reflecting: wrappedFileSource).contains("CredentialSource.file("))
    switch wrappedFileSource {
    case .file(let source):
      #expect(source == fileSource)
    case .programmatic, .url, .aws, .certificate:
      Issue.record("Expected file credential source")
    @unknown default:
      Issue.record("Unexpected credential source case")
    }

    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/pool/providers/prov"
    let fileConfig = ExternalAccountConfig(
      credentialSource: wrappedFileSource,
      audience: audience,
      subjectTokenType: .saml2
    )
    let fileCreds = try Credentials(configuration: .externalAccount(fileConfig))
    #expect(fileCreds.accessTokenProvider != nil)
    #expect(String(describing: fileCreds).contains("/var/run/secrets/tokens/gcp-ksa"))
    #expect(String(reflecting: fileCreds).contains("/var/run/secrets/tokens/gcp-ksa"))
    #expect(try await fileCreds.universeDomain() == Credentials.defaultUniverseDomain)
  }

  @Test func urlCredentialSourcePublicAPIAndRedaction() async throws {
    let initialURL = try #require(URL(string: "https://idp.example.com/initial"))
    let imdsURL = try #require(
      URL(
        string:
          "http://user:secret-userinfo@169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&sig=secret-query-sig"
      )
    )
    let urlSource = ExternalAccountConfig.URLCredentialSource(url: initialURL).with {
      $0.url = imdsURL
      $0.headers = ["Authorization": "Bearer secret-public-api-token", "Metadata": "True"]
      $0.format = .text
    }
    let expected = ExternalAccountConfig.URLCredentialSource(url: imdsURL).with {
      $0.headers = ["Authorization": "Bearer secret-public-api-token", "Metadata": "True"]
      $0.format = .text
    }
    #expect(urlSource == expected)
    #expect(Set([urlSource, expected]).count == 1)

    let wrappedURLSource = ExternalAccountConfig.CredentialSource.url(urlSource)
    switch wrappedURLSource {
    case .url(let source):
      #expect(source == urlSource)
    case .programmatic, .file, .aws, .certificate:
      Issue.record("Expected url credential source")
    @unknown default:
      Issue.record("Unexpected credential source case")
    }

    for output in [
      String(describing: urlSource),
      String(reflecting: urlSource),
      String(describing: wrappedURLSource),
      String(reflecting: wrappedURLSource),
    ] {
      #expect(!output.contains("169.254.169.254"))
      #expect(!output.contains("secret-public-api-token"))
      #expect(!output.contains("secret-userinfo"))
      #expect(!output.contains("secret-query-sig"))
      #expect(output.contains(#"url: "[redacted]""#))
    }

    let validURL = try #require(
      URL(string: "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01")
    )
    let validURLSource = ExternalAccountConfig.URLCredentialSource(url: validURL).with {
      $0.headers = ["Metadata": "True"]
      $0.format = .text
    }
    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/pool/providers/prov"
    let urlConfig = ExternalAccountConfig(
      credentialSource: .url(validURLSource),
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
    let fipsTemplate =
      "https://sts-fips.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let imdsV2URL = try #require(URL(string: "http://169.254.169.254/latest/api/token"))

    let defaultSource = ExternalAccountConfig.AWSCredentialSource()
    #expect(
      defaultSource.regionalCredentialVerificationURLTemplate
        == ExternalAccountConfig.AWSCredentialSource
        .defaultRegionalCredentialVerificationURLTemplate
    )
    #expect(defaultSource.regionURL == nil)
    #expect(defaultSource.securityCredentialsURL == nil)
    #expect(defaultSource.imdsV2SessionTokenURL == nil)
    for output in [String(describing: defaultSource), String(reflecting: defaultSource)] {
      #expect(!output.contains("amazonaws.com"))
      #expect(output.contains(#"regionalCredentialVerificationURLTemplate: "[redacted]""#))
      #expect(output.contains("regionURL: nil"))
      #expect(output.contains("securityCredentialsURL: nil"))
      #expect(output.contains("imdsV2SessionTokenURL: nil"))
    }

    let awsSource = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionalCredentialVerificationURLTemplate = fipsTemplate
      $0.regionURL = regionURL
      $0.securityCredentialsURL = credsURL
      $0.imdsV2SessionTokenURL = imdsV2URL
    }
    #expect(awsSource.regionalCredentialVerificationURLTemplate == fipsTemplate)
    #expect(awsSource.regionURL == regionURL)
    #expect(awsSource.securityCredentialsURL == credsURL)
    #expect(awsSource.imdsV2SessionTokenURL == imdsV2URL)
    #expect(awsSource != defaultSource)
    #expect(Set([defaultSource, awsSource, awsSource]).count == 2)

    let sensitiveAWSSource = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionalCredentialVerificationURLTemplate =
        "https://user:secret-verify-pass@sts-fips.{region}.amazonaws.com?sig=secret-verify-query"
      $0.regionURL = URL(
        string: "http://user:secret-region-pass@169.254.169.254/az?sig=secret-region-query"
      )
      $0.securityCredentialsURL = URL(
        string: "http://user:secret-creds-pass@169.254.169.254/creds?sig=secret-creds-query"
      )
      $0.imdsV2SessionTokenURL = URL(
        string: "http://user:secret-imds-pass@169.254.169.254/token?sig=secret-imds-query"
      )
    }
    let wrappedSensitiveAWS = ExternalAccountConfig.CredentialSource.aws(sensitiveAWSSource)
    for output in [
      String(describing: sensitiveAWSSource),
      String(reflecting: sensitiveAWSSource),
      String(describing: wrappedSensitiveAWS),
      String(reflecting: wrappedSensitiveAWS),
    ] {
      #expect(!output.contains("amazonaws.com"))
      #expect(!output.contains("169.254.169.254"))
      #expect(!output.contains("secret-verify-pass"))
      #expect(!output.contains("secret-verify-query"))
      #expect(!output.contains("secret-region-pass"))
      #expect(!output.contains("secret-region-query"))
      #expect(!output.contains("secret-creds-pass"))
      #expect(!output.contains("secret-creds-query"))
      #expect(!output.contains("secret-imds-pass"))
      #expect(!output.contains("secret-imds-query"))
      #expect(output.contains(#"regionalCredentialVerificationURLTemplate: "[redacted]""#))
      #expect(output.contains(#"regionURL: "[redacted]""#))
      #expect(output.contains(#"securityCredentialsURL: "[redacted]""#))
      #expect(output.contains(#"imdsV2SessionTokenURL: "[redacted]""#))
    }

    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/aws"
    let defaultAWSConfig = ExternalAccountConfig(
      credentialSource: .aws(),
      audience: audience,
      subjectTokenType: .aws4Request
    )
    switch defaultAWSConfig.credentialSource {
    case .aws(let matched):
      #expect(matched == defaultSource)
    case .programmatic, .file, .url, .certificate:
      Issue.record("Expected default .aws credential source")
    @unknown default:
      Issue.record("Unexpected unknown credential source")
    }

    let config = ExternalAccountConfig(
      credentialSource: .aws(awsSource),
      audience: audience,
      subjectTokenType: .aws4Request
    )
    switch config.credentialSource {
    case .aws(let matched):
      #expect(matched == awsSource)
    case .programmatic, .file, .url, .certificate:
      Issue.record("Expected .aws credential source")
    @unknown default:
      Issue.record("Unexpected unknown credential source")
    }

    let creds = try Credentials(configuration: .externalAccount(config))
    #expect(creds.accessTokenProvider != nil)
    #expect(try await creds.universeDomain() == Credentials.defaultUniverseDomain)
  }

  @Test func configuresCertificateCredentialSourceAndMTLSTokenType() async throws {
    #expect(
      ExternalAccountConfig.SubjectTokenType.mtls.rawValue
        == "urn:ietf:params:oauth:token-type:mtls"
    )
    #expect(
      Set([
        ExternalAccountConfig.SubjectTokenType.mtls,
        .idToken,
        .jwt,
        .saml2,
        .aws4Request,
      ]).count == 5
    )

    let defaultSource = ExternalAccountConfig.CertificateCredentialSource()
    #expect(defaultSource.configurationSource == .defaultConfiguration)
    #expect(defaultSource.trustChainPath == nil)

    let customSource = ExternalAccountConfig.CertificateCredentialSource(
      configurationSource: .file("/etc/certs/initial_config.json")
    ).with {
      $0.configurationSource = .file("/etc/certs/certificate_config.json")
      $0.trustChainPath = "/etc/certs/trust_chain.pem"
    }
    let expected = ExternalAccountConfig.CertificateCredentialSource(
      configurationSource: .file("/etc/certs/certificate_config.json")
    ).with {
      $0.trustChainPath = "/etc/certs/trust_chain.pem"
    }
    #expect(customSource == expected)
    #expect(Set([defaultSource, customSource, expected]).count == 2)

    switch customSource.configurationSource {
    case .file(let path):
      #expect(path == "/etc/certs/certificate_config.json")
    case .defaultConfiguration:
      Issue.record("Expected .file configuration source")
    @unknown default:
      Issue.record("Unexpected unknown configuration source")
    }

    switch defaultSource.configurationSource {
    case .defaultConfiguration:
      break
    case .file:
      Issue.record("Expected .defaultConfiguration configuration source")
    @unknown default:
      Issue.record("Unexpected unknown configuration source")
    }

    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/x509"
    let mtlsTokenURL = try #require(URL(string: "https://sts.mtls.googleapis.com/v1/token"))

    let defaultCertConfig = ExternalAccountConfig(
      credentialSource: .certificate(),
      audience: audience,
      subjectTokenType: .mtls,
      tokenURL: mtlsTokenURL
    )
    switch defaultCertConfig.credentialSource {
    case .certificate(let matched):
      #expect(matched == defaultSource)
    case .programmatic, .file, .url, .aws:
      Issue.record("Expected default .certificate credential source")
    @unknown default:
      Issue.record("Unexpected unknown credential source")
    }

    let wrappedCertSource = ExternalAccountConfig.CredentialSource.certificate(customSource)
    #expect(String(describing: wrappedCertSource).contains("/etc/certs/certificate_config.json"))
    #expect(String(reflecting: wrappedCertSource).contains("CredentialSource.certificate("))
    switch wrappedCertSource {
    case .certificate(let matched):
      #expect(matched == customSource)
    case .programmatic, .file, .url, .aws:
      Issue.record("Expected .certificate credential source")
    @unknown default:
      Issue.record("Unexpected unknown credential source")
    }

    let config = ExternalAccountConfig(
      credentialSource: wrappedCertSource,
      audience: audience,
      subjectTokenType: .mtls,
      tokenURL: mtlsTokenURL
    )
    let creds = try Credentials(configuration: .externalAccount(config))
    #expect(creds.accessTokenProvider != nil)
    #expect(try await creds.universeDomain() == Credentials.defaultUniverseDomain)
  }
}
