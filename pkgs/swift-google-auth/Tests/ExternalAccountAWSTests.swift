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

@Suite struct ExternalAccountAWSTests {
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

  @Test("Credentials rejects AWS external_account missing region at initialization")
  func credentialsRejectsMissingAWSRegionAtInit() {
    let source = ExternalAccountConfig.AWSCredentialSource().with {
      $0.imdsV2SessionTokenURL = URL(string: "http://169.254.169.254/latest/api/token")
    }
    let config = ExternalAccountConfig(
      credentialSource: .aws(source),
      audience: "aud",
      subjectTokenType: .aws4Request
    )
    let error = #expect(throws: CredentialsError.self) {
      _ = try Credentials(
        configuration: .externalAccount(config),
        environment: [
          "AWS_ACCESS_KEY_ID": "TESTKEYID00000000006",
          "AWS_SECRET_ACCESS_KEY": "test-secret-0006",
        ]
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }

  @Test("Redacts AWS environment secrets and URLs in config and Credentials descriptions")
  func redactsAWSSecretsInCredentialsDescriptions() throws {
    let rawEnv: [String: String] = [
      "AWS_REGION": "us-east-1",
      "AWS_ACCESS_KEY_ID": "VISIBLEKEY0000000002",
      "AWS_SECRET_ACCESS_KEY": "super-secret-env-aws-key",
      "AWS_SESSION_TOKEN": "super-secret-env-aws-token",
    ]
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/az?sig=secret-region-query")
    )
    let credsURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/iam/creds?sig=secret-creds-query")
    )
    let imdsV2URL = try #require(
      URL(string: "http://169.254.169.254/latest/api/token?sig=secret-imds-v2-query")
    )
    let awsSource = ExternalAccountConfig.AWSCredentialSource().with {
      $0.regionalCredentialVerificationURLTemplate =
        "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&sig=secret-verify-query"
      $0.regionURL = regionURL
      $0.securityCredentialsURL = credsURL
      $0.imdsV2SessionTokenURL = imdsV2URL
    }
    let config = ExternalAccountConfig(
      credentialSource: .aws(awsSource),
      audience: "aud",
      subjectTokenType: .aws4Request
    )
    let configuration = CredentialsConfiguration.externalAccount(config)
    let envCreds = try Credentials(configuration: configuration, environment: rawEnv)
    let imdsCreds = try Credentials(configuration: configuration, environment: [:])

    for output in [
      String(describing: awsSource),
      String(reflecting: awsSource),
      String(describing: config),
      String(reflecting: config),
      String(describing: configuration),
      String(reflecting: configuration),
      String(describing: envCreds),
      String(reflecting: envCreds),
      String(describing: imdsCreds),
      String(reflecting: imdsCreds),
    ] {
      #expect(!output.contains("super-secret-env-aws-key"))
      #expect(!output.contains("super-secret-env-aws-token"))
      #expect(!output.contains("169.254.169.254"))
      #expect(!output.contains("amazonaws.com"))
      #expect(!output.contains("secret-verify-query"))
      #expect(!output.contains("secret-region-query"))
      #expect(!output.contains("secret-creds-query"))
      #expect(!output.contains("secret-imds-v2-query"))
      #expect(output.contains("[redacted]"))
    }
  }

  @Test("AWS IMDSv2 JSON forwards all AWSCredentialSource URLs and non-default verification URL")
  func awsIMDSv2JSONForwardsAllSourceURLsAndNonDefaultVerificationTemplate() async throws {
    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/aws"
    let regionURL = "http://169.254.169.254/latest/meta-data/placement/availability-zone"
    let credsURL = "http://169.254.169.254/latest/meta-data/iam/security-credentials"
    let imdsV2URL = "http://169.254.169.254/latest/api/token"
    let fipsTemplate =
      "https://sts-fips.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"

    let json = """
      {
        "type": "external_account",
        "audience": "\(audience)",
        "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
        "credential_source": {
          "environment_id": "aws1",
          "region_url": "\(regionURL)",
          "url": "\(credsURL)",
          "imdsv2_session_token_url": "\(imdsV2URL)",
          "regional_cred_verification_url": "\(fipsTemplate)"
        }
      }
      """

    let imdsCredsJSON = """
      {
        "AccessKeyId": "TESTIMDSKEY000000020",
        "SecretAccessKey": "imds-secret-0020",
        "Token": "imds-session-token-0020"
      }
      """
    let stsResponse = TokenResponse(
      accessToken: "mock-aws-imds-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.method == .PUT)
        #expect(request.url == imdsV2URL)
        #expect(request.headers["x-aws-ec2-metadata-token-ttl-seconds"] == ["300"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "mock-imds-v2-session"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == regionURL)
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["mock-imds-v2-session"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "us-gov-west-1a"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == credsURL)
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["mock-imds-v2-session"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "ec2-workload-role"))
        )
      },
      { request in
        #expect(request.method == .GET)
        #expect(request.url == "\(credsURL)/ec2-workload-role")
        #expect(request.headers["x-aws-ec2-metadata-token"] == ["mock-imds-v2-session"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: imdsCredsJSON))
        )
      },
      { request in
        #expect(request.method == .POST)
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let bodyString = try #require(
          try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes)
        )
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })
        let rawSubjectToken = try #require(params["subject_token"] ?? nil)
        let signedAWS = try Self.decodeToken(rawSubjectToken)
        #expect(
          signedAWS.url
            == "https://sts-fips.us-gov-west-1.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
        )
        #expect(signedAWS.headerValue("host") == "sts-fips.us-gov-west-1.amazonaws.com")
        #expect(signedAWS.headerValue("x-amz-security-token") == "imds-session-token-0020")
        #expect(signedAWS.headerValue("x-goog-cloud-target-resource") == audience)
        #expect(
          signedAWS.headerValue("Authorization")?.contains(
            "Credential=TESTIMDSKEY000000020/"
          ) == true
        )
        #expect(
          signedAWS.headerValue("Authorization")?.contains("/us-gov-west-1/sts/aws4_request")
            == true
        )

        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
    ])

    let config = try ExternalAccountConfig(configurationJSON: Data(json.utf8))
    let creds = try Credentials(
      externalAccount: config,
      environment: [:],
      httpClient: AuthHTTPClient(mock: mock)
    )
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-aws-imds-sts-token")
  }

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

  @Test("ExternalAccountCredentials latches permanent AWS IMDS 403 error in TokenCache")
  func externalAccountAWSSourceLatchesPermanentIMDSError() async throws {
    let imdsV2URL = try #require(URL(string: "http://169.254.169.254/latest/api/token"))
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let imdsCalls = CallCounter()
    let mock = MockHTTPClient([
      { request in
        imdsCalls.increment()
        #expect(request.method == .PUT)
        #expect(request.url == imdsV2URL.absoluteString)
        return HTTPClientResponse(version: .http2, status: .forbidden)
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .aws(
        .init().with {
          $0.regionURL = regionURL
          $0.imdsV2SessionTokenURL = imdsV2URL
        }
      ),
      audience: "aud",
      subjectTokenType: .aws4Request,
      environment: [
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000008",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0008",
      ],
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(imdsCalls.getCount() == 1)

    // Second headers() call must return the cached permanent failure without hitting IMDS again.
    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(imdsCalls.getCount() == 1)
  }

  @Test("ExternalAccountCredentials latches oversized AWS IMDS 2xx response without retrying")
  func externalAccountAWSSourceLatchesOversizedIMDSResponse() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let imdsCalls = CallCounter()
    let oversizedBody = ByteBuffer(
      repeating: UInt8(ascii: "a"),
      count: AuthHTTPClient.maxResponseSize + 1
    )
    let mock = MockHTTPClient([
      { _ in
        imdsCalls.increment()
        return HTTPClientResponse(version: .http2, status: .ok, body: .bytes(oversizedBody))
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .aws(
        .init().with {
          $0.regionURL = regionURL
        }
      ),
      audience: "aud",
      subjectTokenType: .aws4Request,
      environment: [
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000010",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0010",
      ],
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    guard
      case .cannotFetchToken(_, let underlying)? = error1,
      case .parseError = underlying as? CredentialsError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping parseError, got \(String(describing: error1))"
      )
      return
    }
    #expect(error1?._isRetryable == false)
    #expect(imdsCalls.getCount() == 1)

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(imdsCalls.getCount() == 1)
  }

  @Test("ExternalAccountCredentials AWS source recovers after exhausted transient IMDS 503 retries")
  func externalAccountAWSSourceRecoversAfterExhaustedTransientIMDSRetries() async throws {
    let regionURL = try #require(
      URL(string: "http://169.254.169.254/latest/meta-data/placement/availability-zone")
    )
    let stsResponse = TokenResponse(
      accessToken: "mock-aws-recovered-sts",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let imdsCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        imdsCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        imdsCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { request in
        imdsCalls.increment()
        #expect(request.url == regionURL.absoluteString)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "us-east-1a"))
        )
      },
      { request in
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .aws(
        .init().with {
          $0.regionURL = regionURL
        }
      ),
      audience: "aud",
      subjectTokenType: .aws4Request,
      environment: [
        "AWS_ACCESS_KEY_ID": "TESTKEYID00000000011",
        "AWS_SECRET_ACCESS_KEY": "test-secret-0011",
      ],
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 2),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let firstError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(firstError?._isRetryable == true)
    #expect(imdsCalls.getCount() == 2)

    // Exhausted transient IMDS error must not be latched in TokenCache; next call recovers.
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-aws-recovered-sts")
    #expect(imdsCalls.getCount() == 3)
  }
}
