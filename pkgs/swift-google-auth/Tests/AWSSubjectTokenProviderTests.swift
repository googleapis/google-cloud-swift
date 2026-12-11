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

import AsyncHTTPClient
import Foundation
import GoogleWKT
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

private struct FixedTimeSource: TimeSource {
  let now: Date
}

private struct DecodedAWSRequestToken: Decodable {
  struct Header: Decodable, Equatable {
    let key: String
    let value: String
  }

  let url: String
  let method: String
  let headers: [Header]

  func headerValue(_ name: String) -> String? {
    headers.first(where: { $0.key == name })?.value
  }
}

@Suite struct AWSSubjectTokenProviderTests {
  private static func fixedDate20260401() throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    return try #require(
      calendar.date(
        from: DateComponents(year: 2026, month: 4, day: 1, hour: 12, minute: 30, second: 45)
      )
    )
  }

  private static func fastRetryConfig(maxAttempts: Int = 3) -> RetryConfiguration {
    RetryConfiguration(
      maxAttempts: maxAttempts,
      initialDelay: .milliseconds(1),
      multiplier: 1.0,
      maxDelay: .milliseconds(1)
    )
  }

  private static func decodeToken(_ subjectToken: String) throws -> DecodedAWSRequestToken {
    let decodedJSON = try #require(subjectToken.removingPercentEncoding)
    return try JSONDecoder().decode(DecodedAWSRequestToken.self, from: Data(decodedJSON.utf8))
  }

  // MARK: - AWSSigV4Signer Golden Vectors

  @Test("AWSSigV4Signer matches golden SigV4 vector with session token")
  func sigV4MatchesGoldenVectorWithSessionToken() throws {
    let signer = AWSSigV4Signer(timeSource: FixedTimeSource(now: try Self.fixedDate20260401()))
    let audience =
      "//iam.googleapis.com/projects/123456/locations/global/workloadIdentityPools/aws-pool/"
      + "providers/aws-provider"
    let token = try signer.createSubjectToken(
      credentials: AWSSecurityCredentials(
        accessKeyID: "TESTKEYID00000000001",
        secretAccessKey: "test-secret-access-key-0001",
        sessionToken: "test-session-token-0001"
      ),
      region: "us-east-1",
      regionalCredVerificationURLTemplate:
        ExternalAccountConfig.AWSCredentialSource.defaultRegionalCredVerificationURLTemplate,
      audience: audience
    )

    let parsed = try Self.decodeToken(token)
    #expect(parsed.method == "POST")
    #expect(
      parsed.url
        == "https://sts.us-east-1.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
    )
    #expect(parsed.headerValue("host") == "sts.us-east-1.amazonaws.com")
    #expect(parsed.headerValue("x-amz-date") == "20260401T123045Z")
    #expect(parsed.headerValue("x-amz-security-token") == "test-session-token-0001")
    #expect(parsed.headerValue("x-goog-cloud-target-resource") == audience)

    let expectedAuth =
      "AWS4-HMAC-SHA256 Credential=TESTKEYID00000000001/20260401/us-east-1/sts/aws4_request, "
      + "SignedHeaders=host;x-amz-date;x-amz-security-token;x-goog-cloud-target-resource, "
      + "Signature=df9cad72e1fe308c1d190cf07abeb4ed486c7313e0ad6d227c33a0848650ac80"
    #expect(parsed.headerValue("Authorization") == expectedAuth)
  }

  @Test("AWSSigV4Signer strips -fips service suffix and sorts query parameters")
  func sigV4MatchesGoldenVectorForFIPSEndpointWithoutSessionToken() throws {
    let signer = AWSSigV4Signer(timeSource: FixedTimeSource(now: try Self.fixedDate20260401()))
    let audience =
      "//iam.apis-tpclp.goog/projects/999/locations/global/workloadIdentityPools/p/providers/id"
    let token = try signer.createSubjectToken(
      credentials: AWSSecurityCredentials(
        accessKeyID: "TESTKEYID00000000002",
        secretAccessKey: "test-secret-access-key-0002"
      ),
      region: "us-gov-west-1",
      regionalCredVerificationURLTemplate:
        "https://sts-fips.{region}.amazonaws.com?Version=2011-06-15&Action=GetCallerIdentity",
      audience: audience
    )

    let parsed = try Self.decodeToken(token)
    #expect(parsed.method == "POST")
    #expect(
      parsed.url
        == "https://sts-fips.us-gov-west-1.amazonaws.com?Version=2011-06-15&Action=GetCallerIdentity"
    )
    #expect(parsed.headerValue("host") == "sts-fips.us-gov-west-1.amazonaws.com")
    #expect(parsed.headerValue("x-amz-date") == "20260401T123045Z")
    #expect(parsed.headerValue("x-amz-security-token") == nil)
    #expect(parsed.headerValue("x-goog-cloud-target-resource") == audience)

    let expectedAuth =
      "AWS4-HMAC-SHA256 Credential=TESTKEYID00000000002/20260401/us-gov-west-1/sts/aws4_request, "
      + "SignedHeaders=host;x-amz-date;x-goog-cloud-target-resource, "
      + "Signature=c8bc2e1107f427d73b6e4b1d538bd28644a0639df5c6308eee92d00d53f690b8"
    #expect(parsed.headerValue("Authorization") == expectedAuth)
  }

  @Test(
    "Parses AWS region from EC2 availability zone responses",
    arguments: [
      ("us-east-1b", "us-east-1"),
      ("us-gov-west-1a\n", "us-gov-west-1"),
      ("eu-central-2c ", "eu-central-2"),
      ("us-east-1", "us-east-1"),
      ("", nil),
      ("   \n", nil),
    ] as [(String, String?)]
  )
  func parsesRegionFromAvailabilityZone(rawZone: String, expectedRegion: String?) {
    #expect(AWSSubjectTokenProvider.parseRegion(fromAvailabilityZone: rawZone) == expectedRegion)
  }

  // MARK: - Environment Variable Precedence & Lazy IMDSv2

  @Test("Uses AWS environment variables without making any IMDS HTTP calls")
  func usesEnvironmentVariablesWithoutTouchingIMDS() async throws {
    let source = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionURL = URL(
        string: "http://169.254.169.254/latest/meta-data/placement/availability-zone"
      )
      $0.securityCredentialsURL = URL(
        string: "http://169.254.169.254/latest/meta-data/iam/security-credentials"
      )
      $0.imdsv2SessionTokenURL = URL(string: "http://169.254.169.254/latest/api/token")
    }
    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let provider = try AWSSubjectTokenProvider(
      source: source,
      audience: audience,
      environment: [
        "AWS_REGION": "us-west-2",
        "AWS_DEFAULT_REGION": "eu-west-1",
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000003",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0003",
        "AWS_SESSION_TOKEN": "test-env-session",
      ],
      // Empty MockHTTPClient fails if any HTTP request is issued.
      httpClient: AuthHTTPClient(mock: MockHTTPClient([])),
      timeSource: FixedTimeSource(now: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("host") == "sts.us-west-2.amazonaws.com")
    #expect(parsed.headerValue("x-amz-security-token") == "test-env-session")
    #expect(parsed.headerValue("Authorization")?.contains("TESTKEYID00000000003") == true)
    #expect(parsed.headerValue("Authorization")?.contains("/us-west-2/sts/aws4_request") == true)
  }

  @Test("Falls back to AWS_DEFAULT_REGION when AWS_REGION is unset or empty")
  func fallsBackToAWSDefaultRegion() async throws {
    let provider = try AWSSubjectTokenProvider(
      source: ExternalAccountConfig.AWSCredentialSource(),
      audience: "aud",
      environment: [
        "AWS_REGION": "",
        "AWS_DEFAULT_REGION": "ap-southeast-1",
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000004",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0004",
      ],
      httpClient: AuthHTTPClient(mock: MockHTTPClient([])),
      timeSource: FixedTimeSource(now: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("host") == "sts.ap-southeast-1.amazonaws.com")
  }

  @Test("Fetches single IMDSv2 session token and reuses it across region, role, and credentials")
  func imdsv2FullFlowReusesSingleSessionToken() async throws {
    let imdsv2URL = try #require(URL(string: "http://169.254.169.254/latest/api/token"))
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )

    let credsJSON = """
      {
        "Code": "Success",
        "AccessKeyId": "TESTIMDSKEY000000001",
        "SecretAccessKey": "imds-secret-access-key",
        "Token": "imds-session-token"
      }
      """

    let mock = MockHTTPClient([
      { request in
        #expect(request.method == .PUT)
        #expect(request.url == imdsv2URL.absoluteString)
        #expect(request.headers["x-aws-ec2-metadata-token-ttl-seconds"] == ["300"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "imdsv2-session-tok\n"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == regionURL.absoluteString)
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["imdsv2-session-tok"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "us-east-2b"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == credsURL.absoluteString)
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["imdsv2-session-tok"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "my-ec2-role\n"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == "\(credsURL.absoluteString)/my-ec2-role")
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["imdsv2-session-tok"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: credsJSON))
        )
      },
    ])

    let source = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionURL = regionURL
      $0.securityCredentialsURL = credsURL
      $0.imdsv2SessionTokenURL = imdsv2URL
    }
    let provider = try AWSSubjectTokenProvider(
      source: source,
      audience: "aud",
      environment: [:],
      retryConfiguration: Self.fastRetryConfig(),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: FixedTimeSource(now: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("host") == "sts.us-east-2.amazonaws.com")
    #expect(parsed.headerValue("x-amz-security-token") == "imds-session-token")
    #expect(parsed.headerValue("Authorization")?.contains("TESTIMDSKEY000000001") == true)
  }

  @Test("Supports IMDSv1 without session token URL and strips trailing slash on role URL")
  func imdsv1FlowWithoutSessionToken() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials/")
    )
    let credsJSON = #"{"AccessKeyId":"TESTIMDSV1KEY0000001","SecretAccessKey":"v1-secret"}"#

    let mock = MockHTTPClient([
      { request in
        #expect(request.method == .GET)
        #expect(request.headers["x-aws-ec2-metadata-token"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "eu-west-1a"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.headers["x-aws-ec2-metadata-token"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "role-v1"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(
          request.url == "http://169.254.169.254/latest/meta-data/iam/security-credentials/role-v1"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: credsJSON))
        )
      },
    ])

    let source = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionURL = regionURL
      $0.securityCredentialsURL = credsURL
    }
    let provider = try AWSSubjectTokenProvider(
      source: source,
      audience: "aud",
      environment: [:],
      retryConfiguration: Self.fastRetryConfig(),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: FixedTimeSource(now: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("host") == "sts.eu-west-1.amazonaws.com")
    #expect(parsed.headerValue("x-amz-security-token") == nil)
  }

  @Test("Retries transient IMDSv2 503 failure and recovers")
  func retriesTransientIMDSFailureAndRecovers() async throws {
    let imdsv2URL = try #require(URL(string: "http://169.254.169.254/latest/api/token"))
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let putCalls = CallCounter()

    let mock = MockHTTPClient([
      { _ in
        putCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        putCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "recovered-imdsv2"))
        )
      },
      { request in
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["recovered-imdsv2"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "us-east-1a"))
        )
      },
    ])

    let source = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionURL = regionURL
      $0.imdsv2SessionTokenURL = imdsv2URL
    }
    let provider = try AWSSubjectTokenProvider(
      source: source,
      audience: "aud",
      environment: [
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000005",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0005",
      ],
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: FixedTimeSource(now: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(putCalls.getCount() == 2)
    #expect(parsed.headerValue("host") == "sts.us-east-1.amazonaws.com")
  }

  // MARK: - Validation, Error Handling, & Redaction

  @Test("Validates AWS environmentID and URLs at initialization")
  func validatesInitConfiguration() throws {
    let aws2 = ExternalAccountConfig.AWSCredentialSource().with { $0.environmentID = "aws2" }
    let aws2Err = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(source: aws2, audience: "aud")
    }
    guard case .notSupported = aws2Err else {
      Issue.record("Expected notSupported for aws2, got \(String(describing: aws2Err))")
      return
    }

    let invalidEnv = ExternalAccountConfig.AWSCredentialSource().with { $0.environmentID = "bad" }
    let invalidEnvErr = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(source: invalidEnv, audience: "aud")
    }
    guard case .parseError = invalidEnvErr else {
      Issue.record("Expected parseError for invalid environmentID")
      return
    }

    let httpSTS = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionalCredVerificationURLTemplate = "http://sts.{region}.amazonaws.com"
    }
    #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(source: httpSTS, audience: "aud")
    }

    let badRegionURL = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionURL = URL(string: "file:///etc/passwd")
    }
    #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(source: badRegionURL, audience: "aud")
    }
  }

  @Test("Rejects missing region, missing credentials, bad role names, and malformed IMDS JSON")
  func rejectsMissingOrMalformedIMDSResponses() async throws {
    let noRegionProvider = try AWSSubjectTokenProvider(
      source: ExternalAccountConfig.AWSCredentialSource(),
      audience: "aud",
      environment: [
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000006",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0006",
      ],
      httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
    )
    let regionErr = await #expect(throws: CredentialsError.self) {
      _ = try await noRegionProvider.subjectToken()
    }
    #expect(regionErr?._isRetryable == false)

    let noCredsProvider = try AWSSubjectTokenProvider(
      source: ExternalAccountConfig.AWSCredentialSource(),
      audience: "aud",
      environment: ["AWS_REGION": "us-east-1"],
      httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
    )
    let credsErr = await #expect(throws: CredentialsError.self) {
      _ = try await noCredsProvider.subjectToken()
    }
    #expect(credsErr?._isRetryable == false)

    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let traversalMock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "../etc/passwd"))
        )
      }
    ])
    let traversalProvider = try AWSSubjectTokenProvider(
      source: ExternalAccountConfig.AWSCredentialSource().with {
        $0.securityCredentialsURL = credsURL
      },
      audience: "aud",
      environment: ["AWS_REGION": "us-east-1"],
      httpClient: AuthHTTPClient(mock: traversalMock)
    )
    let traversalErr = await #expect(throws: CredentialsError.self) {
      _ = try await traversalProvider.subjectToken()
    }
    #expect(traversalErr?._isRetryable == false)

    let badJSONMock = MockHTTPClient([
      { _ in
        HTTPClientResponse(version: .http2, status: .ok, body: .bytes(.init(string: "valid-role")))
      },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: #"{"SecretAccessKey":"super-secret-leak-check"}"#))
        )
      },
    ])
    let badJSONProvider = try AWSSubjectTokenProvider(
      source: ExternalAccountConfig.AWSCredentialSource().with {
        $0.securityCredentialsURL = credsURL
      },
      audience: "aud",
      environment: ["AWS_REGION": "us-east-1"],
      httpClient: AuthHTTPClient(mock: badJSONMock)
    )
    let badJSONErr = await #expect(throws: CredentialsError.self) {
      _ = try await badJSONProvider.subjectToken()
    }
    #expect(badJSONErr?._isRetryable == false)
    if let badJSONErr {
      #expect(!String(describing: badJSONErr).contains("super-secret-leak-check"))
      #expect(!String(reflecting: badJSONErr).contains("super-secret-leak-check"))
    }
  }

  @Test("Redacts AWS secrets in AWSSecurityCredentials, AWSSubjectTokenProvider, and Credentials")
  func redactsAWSSecretsInDescriptions() throws {
    let secCreds = AWSSecurityCredentials(
      accessKeyID: "VISIBLEKEY0000000001",
      secretAccessKey: "super-secret-aws-key",
      sessionToken: "super-secret-aws-token"
    )
    let config = ExternalAccountConfig(
      credentialSource: .aws(ExternalAccountConfig.AWSCredentialSource()),
      audience: "aud",
      subjectTokenType: .aws4Request
    )
    let provider = try AWSSubjectTokenProvider(
      source: ExternalAccountConfig.AWSCredentialSource(),
      audience: "aud",
      environment: [
        "AWS_SECRET_ACCESS_KEY": "super-secret-env-aws-key",
        "AWS_SESSION_TOKEN": "super-secret-env-aws-token",
      ]
    )
    let creds = try Credentials(
      configuration: .externalAccount(config),
      environment: [
        "AWS_SECRET_ACCESS_KEY": "super-secret-env-aws-key",
        "AWS_SESSION_TOKEN": "super-secret-env-aws-token",
      ]
    )

    let outputs = [
      String(describing: secCreds),
      String(reflecting: secCreds),
      String(describing: provider),
      String(reflecting: provider),
      String(describing: creds),
      String(reflecting: creds),
    ]
    for output in outputs {
      #expect(!output.contains("super-secret-aws-key"))
      #expect(!output.contains("super-secret-aws-token"))
      #expect(!output.contains("super-secret-env-aws-key"))
      #expect(!output.contains("super-secret-env-aws-token"))
    }
  }

  // MARK: - End-to-End AWS JSON + Custom Universe + Impersonation

  @Test("AWS external_account JSON works end-to-end with custom universe and impersonation")
  func awsJSONEndToEndWithCustomUniverseAndImpersonation() async throws {
    let customUniverse = "apis-tpclp.goog"
    let audience =
      "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/aws"
    let fixedImpURL =
      "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/"
      + "sa@proj.iam.gserviceaccount.com:generateAccessToken"

    let json = """
      {
        "type": "external_account",
        "audience": "\(audience)",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "universe_domain": "\(customUniverse)",
        "quota_project_id": "aws-billing-proj",
        "service_account_impersonation_url": "\(fixedImpURL)",
        "credential_source": {
          "environment_id": "aws1",
          "regional_cred_verification_url": "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
        }
      }
      """

    let stsResponse = TokenResponse(
      accessToken: "mock-aws-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-aws-impersonated-token",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.\(customUniverse)/v1/token")
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let bodyString = try #require(
          try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes)
        )
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })
        #expect(
          params["subject_token_type"]
            == ExternalAccountConfig.SubjectTokenType.aws4Request.rawValue
        )
        let rawSubjectToken = try #require(params["subject_token"] ?? nil)
        let signedAWS = try Self.decodeToken(rawSubjectToken)
        // AWS endpoint must stay amazonaws.com; target resource carries custom universe audience.
        #expect(signedAWS.headerValue("host") == "sts.us-east-1.amazonaws.com")
        #expect(signedAWS.headerValue("x-goog-cloud-target-resource") == audience)

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(request.url == fixedImpURL)
        #expect(request.headers["Authorization"] == ["Bearer mock-aws-sts-token"])
        #expect(request.headers["x-goog-user-project"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    let creds = try Credentials(
      externalAccount: config,
      environment: [
        "AWS_REGION": "us-east-1",
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000007",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0007",
      ],
      httpClient: AuthHTTPClient(mock: mock)
    )

    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-aws-impersonated-token")
    #expect(headers["x-goog-user-project"] == "aws-billing-proj")
    #expect(try await creds.universeDomain() == customUniverse)
  }
}
