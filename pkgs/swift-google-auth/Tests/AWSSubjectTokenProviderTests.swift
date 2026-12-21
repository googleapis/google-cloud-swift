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
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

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
    calendar.timeZone = .gmt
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

  // MARK: - Environment Variable Parsing, Precedence & Lazy IMDSv2

  struct AWSEnvironmentParseCase: Sendable, CustomTestStringConvertible {
    let name: String
    let environment: [String: String]
    let expectedRegion: String?
    let expectedCredentials: AWSSecurityCredentials?

    var testDescription: String { name }
  }

  @Test(
    "Parses AWS_* environment variables at the boundary with AWS_REGION precedence",
    arguments: [
      AWSEnvironmentParseCase(
        name: "empty environment",
        environment: [:],
        expectedRegion: nil,
        expectedCredentials: nil
      ),
      AWSEnvironmentParseCase(
        name: "AWS_REGION takes precedence over AWS_DEFAULT_REGION and parses session token",
        environment: [
          "AWS_REGION": "us-west-2",
          "AWS_DEFAULT_REGION": "eu-west-1",
          "AWS_ACCESS_KEY_ID": "TESTKEYID00000000003",
          "AWS_SECRET_ACCESS_KEY": "test-secret-0003",
          "AWS_SESSION_TOKEN": "test-env-session",
        ],
        expectedRegion: "us-west-2",
        expectedCredentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000003",
          secretAccessKey: "test-secret-0003",
          sessionToken: "test-env-session"
        )
      ),
      AWSEnvironmentParseCase(
        name:
          "empty AWS_REGION falls back to AWS_DEFAULT_REGION and empty session token becomes nil",
        environment: [
          "AWS_REGION": "",
          "AWS_DEFAULT_REGION": "ap-southeast-1",
          "AWS_ACCESS_KEY_ID": "TESTKEYID00000000004",
          "AWS_SECRET_ACCESS_KEY": "test-secret-0004",
          "AWS_SESSION_TOKEN": "",
        ],
        expectedRegion: "ap-southeast-1",
        expectedCredentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000004",
          secretAccessKey: "test-secret-0004",
          sessionToken: nil
        )
      ),
      AWSEnvironmentParseCase(
        name: "partial credentials without secret key yield nil credentials",
        environment: [
          "AWS_REGION": "us-east-1",
          "AWS_ACCESS_KEY_ID": "TESTKEYID00000000004",
          "AWS_SECRET_ACCESS_KEY": "",
        ],
        expectedRegion: "us-east-1",
        expectedCredentials: nil
      ),
      AWSEnvironmentParseCase(
        name: "partial credentials without access key yield nil credentials",
        environment: [
          "AWS_SECRET_ACCESS_KEY": "test-secret-0004",
          "AWS_SESSION_TOKEN": "orphan-token",
        ],
        expectedRegion: nil,
        expectedCredentials: nil
      ),
    ]
  )
  func parsesAWSEnvironmentVariables(testCase: AWSEnvironmentParseCase) {
    let parsed = AWSEnvironment(environment: testCase.environment)
    #expect(parsed.region == testCase.expectedRegion)
    #expect(parsed.credentials == testCase.expectedCredentials)
  }

  @Test("Uses pre-parsed AWS environment values without making any IMDS HTTP calls")
  func usesEnvironmentVariablesWithoutTouchingIMDS() async throws {
    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let mock = MockHTTPClient([])
    let provider = try AWSSubjectTokenProvider(
      regionURL: URL(
        string: "http://169.254.169.254/latest/meta-data/placement/availability-zone"
      ),
      securityCredentialsURL: URL(
        string: "http://169.254.169.254/latest/meta-data/iam/security-credentials"
      ),
      imdsV2SessionTokenURL: URL(string: "http://169.254.169.254/latest/api/token"),
      audience: audience,
      awsEnvironment: AWSEnvironment(
        region: "us-west-2",
        credentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000003",
          secretAccessKey: "test-secret-0003",
          sessionToken: "test-env-session"
        )
      ),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(mock.recordedTimeouts.isEmpty)
    #expect(parsed.headerValue("host") == "sts.us-west-2.amazonaws.com")
    #expect(parsed.headerValue("x-amz-security-token") == "test-env-session")
    #expect(parsed.headerValue("Authorization")?.contains("TESTKEYID00000000003") == true)
    #expect(parsed.headerValue("Authorization")?.contains("/us-west-2/sts/aws4_request") == true)
  }

  @Test("Falls back to AWS_DEFAULT_REGION when AWS_REGION is unset or empty")
  func fallsBackToAWSDefaultRegion() async throws {
    let mock = MockHTTPClient([])
    let provider = try AWSSubjectTokenProvider(
      audience: "aud",
      awsEnvironment: AWSEnvironment(environment: [
        "AWS_REGION": "",
        "AWS_DEFAULT_REGION": "ap-southeast-1",
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000004",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0004",
      ]),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(mock.recordedTimeouts.isEmpty)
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

    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      imdsV2SessionTokenURL: imdsv2URL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(),
      retryConfiguration: Self.fastRetryConfig(),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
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

    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(),
      retryConfiguration: Self.fastRetryConfig(),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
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

    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      imdsV2SessionTokenURL: imdsv2URL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(
        credentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000005",
          secretAccessKey: "test-secret-0005"
        )
      ),
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )

    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(putCalls.getCount() == 2)
    #expect(parsed.headerValue("host") == "sts.us-east-1.amazonaws.com")
  }

  // MARK: - Validation, Error Handling, & Redaction

  struct InvalidAWSInitCase: Sendable, CustomTestStringConvertible {
    let name: String
    let template: String
    let regionURL: String?
    let securityCredentialsURL: String?
    let imdsV2SessionTokenURL: String?

    var testDescription: String { name }
  }

  @Test(
    "Validates AWS verification URL template and IMDS URLs at initialization",
    arguments: [
      InvalidAWSInitCase(
        name: "empty regionalCredentialVerificationURLTemplate",
        template: "",
        regionURL: nil,
        securityCredentialsURL: nil,
        imdsV2SessionTokenURL: nil
      ),
      InvalidAWSInitCase(
        name: "non-HTTPS regionalCredentialVerificationURLTemplate",
        template: "http://sts.{region}.amazonaws.com",
        regionURL: nil,
        securityCredentialsURL: nil,
        imdsV2SessionTokenURL: nil
      ),
      InvalidAWSInitCase(
        name: "leading-dot regionalCredentialVerificationURLTemplate host",
        template: "https://.amazonaws.com/?Action=GetCallerIdentity",
        regionURL: nil,
        securityCredentialsURL: nil,
        imdsV2SessionTokenURL: nil
      ),
      InvalidAWSInitCase(
        name: "empty service name after -fips suffix",
        template: "https://-fips.{region}.amazonaws.com/?Action=GetCallerIdentity",
        regionURL: nil,
        securityCredentialsURL: nil,
        imdsV2SessionTokenURL: nil
      ),
      InvalidAWSInitCase(
        name: "invalid regionURL scheme",
        template: AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
        regionURL: "file:///etc/passwd",
        securityCredentialsURL: nil,
        imdsV2SessionTokenURL: nil
      ),
      InvalidAWSInitCase(
        name: "invalid securityCredentialsURL scheme",
        template: AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
        regionURL: nil,
        securityCredentialsURL: "file:///etc/passwd",
        imdsV2SessionTokenURL: nil
      ),
      InvalidAWSInitCase(
        name: "invalid imdsV2SessionTokenURL scheme",
        template: AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
        regionURL: nil,
        securityCredentialsURL: nil,
        imdsV2SessionTokenURL: "ftp://169.254.169.254/latest/api/token"
      ),
    ]
  )
  func validatesInitConfiguration(testCase: InvalidAWSInitCase) throws {
    let validEnv = AWSEnvironment(
      region: "us-east-1",
      credentials: AWSSecurityCredentials(
        accessKeyID: "TESTKEYID00000000006",
        secretAccessKey: "test-secret-0006"
      )
    )
    let error = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(
        regionalCredentialVerificationURLTemplate: testCase.template,
        regionURL: testCase.regionURL.flatMap(URL.init(string:)),
        securityCredentialsURL: testCase.securityCredentialsURL.flatMap(URL.init(string:)),
        imdsV2SessionTokenURL: testCase.imdsV2SessionTokenURL.flatMap(URL.init(string:)),
        audience: "aud",
        awsEnvironment: validEnv
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Rejects missing region at initialization without calling IMDSv2 session token endpoint")
  func rejectsMissingRegionAtInit() {
    let mock = MockHTTPClient([])
    let awsEnv = AWSEnvironment(
      credentials: AWSSecurityCredentials(
        accessKeyID: "TESTKEYID00000000006",
        secretAccessKey: "test-secret-0006"
      )
    )
    let error = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(
        imdsV2SessionTokenURL: URL(string: "http://169.254.169.254/latest/api/token"),
        audience: "aud",
        awsEnvironment: awsEnv,
        httpClient: AuthHTTPClient(mock: mock)
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test(
    "Rejects missing credentials at initialization without calling IMDSv2 session token endpoint"
  )
  func rejectsMissingCredentialsAtInit() {
    let mock = MockHTTPClient([])
    let error = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(
        imdsV2SessionTokenURL: URL(string: "http://169.254.169.254/latest/api/token"),
        audience: "aud",
        awsEnvironment: AWSEnvironment(region: "us-east-1"),
        httpClient: AuthHTTPClient(mock: mock)
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test("Rejects invalid environment AWS_REGION at initialization before making any IMDS calls")
  func rejectsInvalidEnvRegionAtInit() {
    let mock = MockHTTPClient([])
    let error = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(
        securityCredentialsURL: URL(
          string: "http://169.254.169.254/latest/meta-data/iam/security-credentials"
        ),
        imdsV2SessionTokenURL: URL(string: "http://169.254.169.254/latest/api/token"),
        audience: "aud",
        awsEnvironment: AWSEnvironment(region: "invalid region!"),
        httpClient: AuthHTTPClient(mock: mock)
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test("Accepts valid IAM role names containing consecutive dots")
  func acceptsIAMRoleNameWithConsecutiveDots() async throws {
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let credsJSON = """
      {
        "AccessKeyId": "TESTIMDSKEY000000012",
        "SecretAccessKey": "imds-secret-0012"
      }
      """
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == credsURL.absoluteString)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "my..role"))
        )
      },
      { request in
        #expect(
          request.url == "http://169.254.169.254/latest/meta-data/iam/security-credentials/my..role"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: credsJSON))
        )
      },
    ])
    let provider = try AWSSubjectTokenProvider(
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "us-east-1"),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )
    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("Authorization")?.contains("TESTIMDSKEY000000012") == true)
  }

  @Test(
    "Rejects empty or control-character IMDSv2 session tokens permanently without leaking token",
    arguments: [
      "",
      "   \n",
      "secret-imds-tok\r\nX-Evil: 1",
      "secret-imds-tok\0bad",
      "secret-imds-tok\u{0B}bad",
      "secret-imds-tok\u{7F}bad",
    ]
  )
  func rejectsInvalidIMDSV2SessionToken(rawToken: String) async throws {
    let imdsCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        imdsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: rawToken))
        )
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      regionURL: URL(
        string: "http://169.254.169.254/latest/meta-data/placement/availability-zone"
      ),
      imdsV2SessionTokenURL: URL(string: "http://169.254.169.254/latest/api/token"),
      audience: "aud",
      awsEnvironment: AWSEnvironment(
        credentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000006",
          secretAccessKey: "test-secret-0006"
        )
      ),
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(imdsCalls.getCount() == 1)
    if let error {
      #expect(!String(describing: error).contains("secret-imds-tok"))
      #expect(!String(reflecting: error).contains("secret-imds-tok"))
    }
  }

  @Test("Validates IMDS region immediately without echoing response body or fetching credentials")
  func rejectsInvalidIMDSRegionWithoutLeakingBody() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let imdsCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        imdsCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: #"{"token":"super-secret-region-body"}"#))
        )
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(),
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(imdsCalls.getCount() == 1)
    if let error {
      #expect(!String(describing: error).contains("super-secret-region-body"))
      #expect(!String(reflecting: error).contains("super-secret-region-body"))
    }
  }

  @Test(
    "Rejects invalid or path-traversal IAM role names returned by IMDS",
    arguments: [
      "", ".", "..", "../etc/passwd", "a/b", "a\\b", "role?x=1", "role#frag", "role name",
    ]
  )
  func rejectsInvalidIAMRoleNames(roleName: String) async throws {
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: roleName))
        )
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "us-east-1"),
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Preserves query parameters when appending IAM role name to securityCredentialsURL")
  func appendsRoleNamePreservingQueryParameters() async throws {
    let credsURL = try #require(
      URL(string: "http://127.0.0.1:8080/iam/security-credentials/?v=1")
    )
    let credsJSON = """
      {
        "AccessKeyId": "TESTIMDSKEY000000009",
        "SecretAccessKey": "imds-secret-0009"
      }
      """
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == credsURL.absoluteString)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "my+role"))
        )
      },
      { request in
        #expect(request.url == "http://127.0.0.1:8080/iam/security-credentials/my%2Brole?v=1")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: credsJSON))
        )
      },
    ])
    let provider = try AWSSubjectTokenProvider(
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "us-east-1"),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )
    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("Authorization")?.contains("TESTIMDSKEY000000009") == true)
  }

  struct MalformedIMDSCredentialsCase: Sendable, CustomTestStringConvertible {
    let name: String
    let body: String

    var testDescription: String { name }
  }

  @Test(
    "Rejects malformed or incomplete IMDS credentials JSON without leaking secrets",
    arguments: [
      MalformedIMDSCredentialsCase(
        name: "syntactically invalid JSON",
        body: "not-json-super-secret-leak-check"
      ),
      MalformedIMDSCredentialsCase(
        name: "JSON array instead of object",
        body: #"["super-secret-leak-check"]"#
      ),
      MalformedIMDSCredentialsCase(
        name: "wrong field type for AccessKeyId",
        body: #"{"AccessKeyId":123,"SecretAccessKey":"super-secret-leak-check"}"#
      ),
      MalformedIMDSCredentialsCase(
        name: "missing AccessKeyId",
        body: #"{"SecretAccessKey":"super-secret-leak-check"}"#
      ),
      MalformedIMDSCredentialsCase(
        name: "missing SecretAccessKey",
        body: #"{"AccessKeyId":"super-secret-leak-check"}"#
      ),
      MalformedIMDSCredentialsCase(
        name: "empty AccessKeyId",
        body: #"{"AccessKeyId":"","SecretAccessKey":"super-secret-leak-check"}"#
      ),
      MalformedIMDSCredentialsCase(
        name: "empty SecretAccessKey",
        body: #"{"AccessKeyId":"super-secret-leak-check","SecretAccessKey":""}"#
      ),
    ]
  )
  func rejectsMalformedIMDSCredentialsJSON(testCase: MalformedIMDSCredentialsCase) async throws {
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let badJSONMock = MockHTTPClient([
      { _ in
        HTTPClientResponse(version: .http2, status: .ok, body: .bytes(.init(string: "valid-role")))
      },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: testCase.body))
        )
      },
    ])
    let badJSONProvider = try AWSSubjectTokenProvider(
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "us-east-1"),
      httpClient: AuthHTTPClient(mock: badJSONMock)
    )
    let badJSONErr = await #expect(throws: CredentialsError.self) {
      _ = try await badJSONProvider.subjectToken()
    }
    guard case .parseError = badJSONErr else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: badJSONErr))")
      return
    }
    #expect(badJSONErr?._isRetryable == false)
    if let badJSONErr {
      #expect(!String(describing: badJSONErr).contains("super-secret-leak-check"))
      #expect(!String(reflecting: badJSONErr).contains("super-secret-leak-check"))
    }
  }

  @Test("Omits x-amz-security-token when IMDS credentials JSON returns empty Token")
  func omitsSecurityTokenWhenIMDSTokenIsEmpty() async throws {
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(version: .http2, status: .ok, body: .bytes(.init(string: "my-role")))
      },
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(
            .init(
              string: #"{"AccessKeyId":"TESTIMDSKEY000000013","SecretAccessKey":"sec","Token":""}"#
            )
          )
        )
      },
    ])
    let provider = try AWSSubjectTokenProvider(
      securityCredentialsURL: credsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "us-east-1"),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )
    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("x-amz-security-token") == nil)
  }

  @Test("Converts oversized IMDS response into permanent parseError without retrying")
  func convertsOversizedIMDSResponseToPermanentParseError() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let oversizedData = Data(repeating: 0x61, count: AuthHTTPClient.maxResponseSize + 1)
    let calls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        calls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(data: oversizedData))
        )
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(calls.getCount() == 1)
  }

  @Test(
    "Does not retry permanent IMDS 4xx responses and classifies them as permanent",
    arguments: [HTTPResponseStatus.unauthorized, .forbidden]
  )
  func doesNotRetryPermanentIMDS4xx(status: HTTPResponseStatus) async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let calls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        calls.increment()
        return HTTPClientResponse(version: .http2, status: status, body: .bytes(.init()))
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: AuthHTTPError.self) {
      _ = try await provider.subjectToken()
    }
    #expect(calls.getCount() == 1)
    #expect(error?.statusCode == status.code)
    if let error {
      #expect(AuthHTTPError.isRetryable(error) == false)
      #expect(AuthHTTPError.shouldCachePermanentError(error) == true)
    }
  }

  @Test("Propagates retryable AuthHTTPError after exhausting transient IMDS 503 retries")
  func exhaustsTransientIMDS503Retries() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let calls = CallCounter()
    let make503: MockHTTPClient.Closure = { _ in
      calls.increment()
      return HTTPClientResponse(version: .http2, status: .serviceUnavailable, body: .bytes(.init()))
    }
    let mock = MockHTTPClient([make503, make503, make503])
    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: AuthHTTPError.self) {
      _ = try await provider.subjectToken()
    }
    #expect(calls.getCount() == 3)
    #expect(error?.statusCode == 503)
    if let error {
      #expect(AuthHTTPError.isRetryable(error) == true)
    }
  }

  @Test("Propagates CancellationError unwrapped without retrying IMDS requests")
  func propagatesCancellationErrorWithoutRetrying() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let calls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        calls.increment()
        throw CancellationError()
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )
    await #expect(throws: CancellationError.self) {
      _ = try await provider.subjectToken()
    }
    #expect(calls.getCount() == 1)
  }

  @Test(
    "Rejects empty or control-character audience at initialization before calling IMDS",
    arguments: [
      "",
      "//iam.googleapis.com/bad\r\naud",
      "//iam.googleapis.com/bad\0aud",
    ]
  )
  func rejectsInvalidAudienceAtInit(audience: String) {
    let mock = MockHTTPClient([])
    let error = #expect(throws: CredentialsError.self) {
      _ = try AWSSubjectTokenProvider(
        audience: audience,
        awsEnvironment: AWSEnvironment(
          region: "us-east-1",
          credentials: AWSSecurityCredentials(accessKeyID: "k", secretAccessKey: "s")
        ),
        httpClient: AuthHTTPClient(mock: mock)
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test("AWSEnvironment direct initializer normalizes empty credentials to nil")
  func awsEnvironmentDirectInitNormalizesEmptyCredentials() {
    let emptyAccess = AWSEnvironment(
      region: "us-east-1",
      credentials: AWSSecurityCredentials(accessKeyID: "", secretAccessKey: "secret")
    )
    #expect(emptyAccess.credentials == nil)

    let emptySecret = AWSEnvironment(
      region: "us-east-1",
      credentials: AWSSecurityCredentials(accessKeyID: "key", secretAccessKey: "")
    )
    #expect(emptySecret.credentials == nil)

    let valid = AWSEnvironment(
      region: "us-east-1",
      credentials: AWSSecurityCredentials(accessKeyID: "key", secretAccessKey: "secret")
    )
    #expect(valid.credentials != nil)
  }

  @Test("Fetches IMDSv2 token for credentials when region comes from environment")
  func hybridEnvRegionAndIMDSv2CredentialsSkipsRegionURL() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let imdsV2URL = try #require(URL(string: "http://169.254.169.254/latest/api/token"))
    let credsJSON = #"{"AccessKeyId":"TESTIMDSKEY000000014","SecretAccessKey":"imds-secret-0014"}"#

    let mock = MockHTTPClient([
      { request in
        #expect(request.method == .PUT)
        #expect(request.url == imdsV2URL.absoluteString)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "hybrid-imds-v2-token"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == credsURL.absoluteString)
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["hybrid-imds-v2-token"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "hybrid-role"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == "\(credsURL.absoluteString)/hybrid-role")
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["hybrid-imds-v2-token"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: credsJSON))
        )
      },
    ])

    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      imdsV2SessionTokenURL: imdsV2URL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "eu-west-1"),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )
    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("host") == "sts.eu-west-1.amazonaws.com")
    #expect(parsed.headerValue("Authorization")?.contains("TESTIMDSKEY000000014") == true)
  }

  @Test("Supports IPv6 IMDS securityCredentialsURL when appending IAM role name")
  func supportsIPv6IMDSCredentialsURL() async throws {
    let ipv6CredsURL = try #require(
      URL(string: "http://[fd00:ec2::254]/latest/meta-data/iam/security-credentials")
    )
    let credsJSON = #"{"AccessKeyId":"TESTIMDSKEY000000015","SecretAccessKey":"imds-secret-0015"}"#
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == ipv6CredsURL.absoluteString)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "ipv6-role"))
        )
      },
      { request in
        #expect(
          request.url
            == "http://[fd00:ec2::254]/latest/meta-data/iam/security-credentials/ipv6-role"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: credsJSON))
        )
      },
    ])
    let provider = try AWSSubjectTokenProvider(
      securityCredentialsURL: ipv6CredsURL,
      audience: "aud",
      awsEnvironment: AWSEnvironment(region: "us-east-1"),
      httpClient: AuthHTTPClient(mock: mock),
      timeSource: MockTimeSource(currentDate: try Self.fixedDate20260401())
    )
    let parsed = try Self.decodeToken(try await provider.subjectToken())
    #expect(parsed.headerValue("Authorization")?.contains("TESTIMDSKEY000000015") == true)
  }

  @Test("Rejects empty IMDS region response permanently without fetching credentials")
  func rejectsEmptyIMDSRegionResponse() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/security-credentials")
    )
    let calls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        calls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "   \n"))
        )
      }
    ])
    let provider = try AWSSubjectTokenProvider(
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      audience: "aud",
      httpClient: AuthHTTPClient(mock: mock)
    )
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(calls.getCount() == 1)
  }

  @Test("Redacts AWS secrets and URLs in AWSEnvironment and AWSSubjectTokenProvider descriptions")
  func redactsAWSSecretsInDescriptions() throws {
    let rawEnv: [String: String] = [
      "AWS_REGION": "us-east-1",
      "AWS_ACCESS_KEY_ID": "VISIBLEKEY0000000002",
      "AWS_SECRET_ACCESS_KEY": "super-secret-env-aws-key",
      "AWS_SESSION_TOKEN": "super-secret-env-aws-token",
    ]
    let awsEnv = AWSEnvironment(environment: rawEnv)
    let envProvider = try AWSSubjectTokenProvider(
      regionalCredentialVerificationURLTemplate:
        "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&sig=secret-verify-query",
      audience: "aud",
      awsEnvironment: awsEnv
    )

    for output in [
      String(describing: awsEnv),
      String(reflecting: awsEnv),
      String(describing: envProvider),
      String(reflecting: envProvider),
    ] {
      #expect(!output.contains("super-secret-env-aws-key"))
      #expect(!output.contains("super-secret-env-aws-token"))
      #expect(!output.contains("secret-verify-query"))
      #expect(output.contains("[redacted]"))
    }

    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/az?sig=secret-region-query")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/creds?sig=secret-creds-query")
    )
    let imdsV2URL = try #require(
      URL(string: "http://169.254.169.254/latest/api/token?sig=secret-imds-v2-query")
    )
    let imdsProvider = try AWSSubjectTokenProvider(
      regionalCredentialVerificationURLTemplate:
        "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&sig=secret-verify-query",
      regionURL: regionURL,
      securityCredentialsURL: credsURL,
      imdsV2SessionTokenURL: imdsV2URL,
      audience: "aud"
    )
    for output in [String(describing: imdsProvider), String(reflecting: imdsProvider)] {
      #expect(!output.contains("169.254.169.254"))
      #expect(!output.contains("amazonaws.com"))
      #expect(!output.contains("secret-verify-query"))
      #expect(!output.contains("secret-region-query"))
      #expect(!output.contains("secret-creds-query"))
      #expect(!output.contains("secret-imds-v2-query"))
      #expect(output.contains(#"regionalCredentialVerificationURLTemplate: "[redacted]""#))
      #expect(output.contains(#"RegionSource.imds("[redacted]")"#))
      #expect(output.contains(#"CredentialsSource.imds("[redacted]")"#))
      #expect(output.contains(#"imdsV2SessionTokenURL: "[redacted]""#))
    }
  }
}
