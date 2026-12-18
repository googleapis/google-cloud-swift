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

@Suite struct AWSSigV4SignerTests {
  private static func fixedDate(
    year: Int = 2026,
    month: Int = 4,
    day: Int = 1,
    hour: Int = 12,
    minute: Int = 30,
    second: Int = 45
  ) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return try #require(
      calendar.date(
        from: DateComponents(
          year: year,
          month: month,
          day: day,
          hour: hour,
          minute: minute,
          second: second
        )
      )
    )
  }

  private static func decodeToken(_ subjectToken: String) throws -> DecodedAWSRequestToken {
    let decodedJSON = try #require(subjectToken.removingPercentEncoding)
    return try JSONDecoder().decode(DecodedAWSRequestToken.self, from: Data(decodedJSON.utf8))
  }

  @Test("AWSSigV4Signer matches golden SigV4 vector with session token")
  func sigV4MatchesGoldenVectorWithSessionToken() throws {
    let signer = AWSSigV4Signer(timeSource: MockTimeSource(currentDate: try Self.fixedDate()))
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
      regionalCredentialVerificationURLTemplate:
        AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
      audience: audience
    )

    // Raw AIP-4117 subject token must be RFC 3986 percent-encoded (no raw JSON punctuation),
    // and the decoded JSON must not escape `/` as `\/`.
    #expect(!token.contains("{"))
    #expect(!token.contains("\""))
    #expect(!token.contains("/"))
    #expect(!token.contains(":"))
    #expect(!token.contains(" "))
    let decodedJSON = try #require(token.removingPercentEncoding)
    #expect(!decodedJSON.contains(#"\/"#))

    let parsed = try Self.decodeToken(token)
    #expect(parsed.method == "POST")
    #expect(
      parsed.url
        == "https://sts.us-east-1.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
    )
    #expect(
      parsed.headers.map(\.key) == [
        "Authorization",
        "host",
        "x-amz-date",
        "x-amz-security-token",
        "x-goog-cloud-target-resource",
      ]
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
    let signer = AWSSigV4Signer(timeSource: MockTimeSource(currentDate: try Self.fixedDate()))
    let audience =
      "//iam.apis-tpclp.goog/projects/999/locations/global/workloadIdentityPools/p/providers/id"
    let token = try signer.createSubjectToken(
      credentials: AWSSecurityCredentials(
        accessKeyID: "TESTKEYID00000000002",
        secretAccessKey: "test-secret-access-key-0002",
        sessionToken: ""
      ),
      region: "us-gov-west-1",
      regionalCredentialVerificationURLTemplate:
        "https://sts-fips.{region}.amazonaws.com?Version=2011-06-15&Action=GetCallerIdentity",
      audience: audience
    )

    let parsed = try Self.decodeToken(token)
    #expect(parsed.method == "POST")
    #expect(
      parsed.url
        == "https://sts-fips.us-gov-west-1.amazonaws.com?Version=2011-06-15&Action=GetCallerIdentity"
    )
    #expect(
      parsed.headers.map(\.key) == [
        "Authorization",
        "host",
        "x-amz-date",
        "x-goog-cloud-target-resource",
      ]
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
    "AWSSigV4Signer lowercases host, omits default port 443, and preserves non-default ports",
    arguments: [
      (
        "https://STS.US-EAST-1.amazonaws.com:443?Action=GetCallerIdentity&Version=2011-06-15",
        "sts.us-east-1.amazonaws.com"
      ),
      (
        "https://STS.US-EAST-1.amazonaws.com:8443?Action=GetCallerIdentity&Version=2011-06-15",
        "sts.us-east-1.amazonaws.com:8443"
      ),
      (
        "https://STS.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15",
        "sts.us-east-1.amazonaws.com"
      ),
    ]
  )
  func sigV4NormalizesHostHeaderAndPorts(template: String, expectedHostHeader: String) throws {
    let signer = AWSSigV4Signer(timeSource: MockTimeSource(currentDate: try Self.fixedDate()))
    let token = try signer.createSubjectToken(
      credentials: AWSSecurityCredentials(
        accessKeyID: "TESTKEYID00000000001",
        secretAccessKey: "test-secret-access-key-0001"
      ),
      region: "us-east-1",
      regionalCredentialVerificationURLTemplate: template,
      audience: "aud"
    )
    let parsed = try Self.decodeToken(token)
    #expect(parsed.headerValue("host") == expectedHostHeader)
    #expect(parsed.headerValue("Authorization")?.contains("/us-east-1/sts/aws4_request") == true)
  }

  @Test(
    "AWSSigV4Signer rejects invalid regional verification URL templates without leaking raw URL",
    arguments: [
      "",
      "http://sts.{region}.amazonaws.com",
      "https://.amazonaws.com/?Action=GetCallerIdentity",
      "https://-fips.{region}.amazonaws.com/?Action=GetCallerIdentity",
      "https://user:secret-pass@sts.{region}.amazonaws.com/?sig=secret-query",
    ]
  )
  func sigV4RejectsInvalidVerificationEndpoints(template: String) throws {
    let signer = AWSSigV4Signer(timeSource: MockTimeSource(currentDate: try Self.fixedDate()))
    let error = #expect(throws: CredentialsError.self) {
      _ = try signer.createSubjectToken(
        credentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000001",
          secretAccessKey: "test-secret-access-key-0001"
        ),
        region: "us-east-1",
        regionalCredentialVerificationURLTemplate: template,
        audience: "aud"
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    if let error {
      for output in [String(describing: error), String(reflecting: error)] {
        #expect(!output.contains("secret-pass"))
        #expect(!output.contains("secret-query"))
      }
    }
  }

  @Test(
    "AWSSigV4Signer rejects empty or malformed AWS regions",
    arguments: [
      "",
      "invalid region!",
    ]
  )
  func sigV4RejectsEmptyOrMalformedRegion(region: String) throws {
    let signer = AWSSigV4Signer(timeSource: MockTimeSource(currentDate: try Self.fixedDate()))
    let error = #expect(throws: CredentialsError.self) {
      _ = try signer.createSubjectToken(
        credentials: AWSSecurityCredentials(
          accessKeyID: "TESTKEYID00000000001",
          secretAccessKey: "test-secret-access-key-0001"
        ),
        region: region,
        regionalCredentialVerificationURLTemplate:
          AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
        audience: "aud"
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)

    let endpointError = #expect(throws: CredentialsError.self) {
      _ = try AWSSigV4Signer.resolveVerificationEndpoint(
        template: AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
        region: region
      )
    }
    guard case .parseError = endpointError else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: endpointError))")
      return
    }
    #expect(endpointError?._isRetryable == false)
  }

  struct InvalidSigningInputCase: Sendable, CustomTestStringConvertible {
    let name: String
    let accessKeyID: String
    let secretAccessKey: String
    let sessionToken: String?
    let audience: String
    let forbiddenSubstrings: [String]

    var testDescription: String { name }
  }

  @Test(
    "AWSSigV4Signer rejects invalid credentials or header control characters without leaking secrets",
    arguments: [
      InvalidSigningInputCase(
        name: "empty accessKeyID",
        accessKeyID: "",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "empty secretAccessKey",
        accessKeyID: "TESTKEYID00000000001",
        secretAccessKey: "",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: []
      ),
      InvalidSigningInputCase(
        name: "slash in accessKeyID",
        accessKeyID: "TESTKEYID/evil",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["TESTKEYID/evil", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "comma in accessKeyID",
        accessKeyID: "TESTKEYID,evil",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["TESTKEYID,evil", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "newline in accessKeyID",
        accessKeyID: "TESTKEYID\nevil",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["TESTKEYID", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "control character in accessKeyID",
        accessKeyID: "TESTKEYID\u{07}evil",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["TESTKEYID", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "whitespace in accessKeyID",
        accessKeyID: "TESTKEYID evil",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["TESTKEYID", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "non-ASCII character in accessKeyID",
        accessKeyID: "TESTKEYIDé",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "aud",
        forbiddenSubstrings: ["TESTKEYID", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "newline in sessionToken",
        accessKeyID: "TESTKEYID00000000001",
        secretAccessKey: "super-secret-key",
        sessionToken: "secret-tok\r\nX-Evil: 1",
        audience: "aud",
        forbiddenSubstrings: ["secret-tok", "super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "empty audience",
        accessKeyID: "TESTKEYID00000000001",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "",
        forbiddenSubstrings: ["super-secret-key"]
      ),
      InvalidSigningInputCase(
        name: "newline in audience",
        accessKeyID: "TESTKEYID00000000001",
        secretAccessKey: "super-secret-key",
        sessionToken: nil,
        audience: "//iam.googleapis.com/bad\r\naud",
        forbiddenSubstrings: ["super-secret-key"]
      ),
    ]
  )
  func sigV4RejectsInvalidCredentialsAndAudience(testCase: InvalidSigningInputCase) throws {
    let signer = AWSSigV4Signer(timeSource: MockTimeSource(currentDate: try Self.fixedDate()))
    let error = #expect(throws: CredentialsError.self) {
      _ = try signer.createSubjectToken(
        credentials: AWSSecurityCredentials(
          accessKeyID: testCase.accessKeyID,
          secretAccessKey: testCase.secretAccessKey,
          sessionToken: testCase.sessionToken
        ),
        region: "us-east-1",
        regionalCredentialVerificationURLTemplate:
          AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
        audience: testCase.audience
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    if let error {
      for output in [String(describing: error), String(reflecting: error)] {
        for forbidden in testCase.forbiddenSubstrings {
          #expect(!output.contains(forbidden))
        }
      }
    }
  }

  @Test(
    "AWSSigV4Signer normalizes canonical URI paths with RFC 3986 encoding and trailing slashes",
    arguments: [
      ("", true, "/"),
      ("/", true, "/"),
      ("/a/b/.", true, "/a/b/"),
      ("/a/b/..", true, "/a/"),
      ("/a/..", true, "/"),
      ("/a/b/../c", true, "/a/c"),
      ("/foo%20bar/a:b", true, "/foo%2520bar/a%3Ab"),
      ("/foo%20bar/a%3Ab", true, "/foo%2520bar/a%253Ab"),
      ("/foo%20bar/a:b", false, "/foo%20bar/a:b"),
      ("", false, "/"),
      ("/a%2Fb/c", true, "/a%252Fb/c"),
    ]
  )
  func sigV4NormalizesCanonicalPath(path: String, doubleEncode: Bool, expected: String) {
    #expect(AWSSigV4Signer.normalizeCanonicalPath(path, doubleEncode: doubleEncode) == expected)
  }

  @Test(
    "AWSSigV4Signer canonicalizes query strings with RFC 3986 encoding, sorting, and empty-segment filtering",
    arguments: [
      ("https://sts.us-east-1.amazonaws.com", ""),
      ("https://sts.us-east-1.amazonaws.com?flag", "flag="),
      ("https://sts.us-east-1.amazonaws.com?foo=b&foo=a", "foo=a&foo=b"),
      ("https://sts.us-east-1.amazonaws.com?a=1&&b=2&", "a=1&b=2"),
      ("https://sts.us-east-1.amazonaws.com?a-b=1&a/b=2", "a%2Fb=2&a-b=1"),
    ]
  )
  func sigV4CanonicalizesQueryString(urlString: String, expected: String) throws {
    let components = try #require(URLComponents(string: urlString))
    #expect(AWSSigV4Signer.canonicalQueryString(from: components.queryItems) == expected)
  }

  @Test(
    "AWSSigV4Signer percent-encodes RFC 3986 values including non-ASCII UTF-8 bytes",
    arguments: [
      (
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~",
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
      ),
      ("test-é 日本語", "test-%C3%A9%20%E6%97%A5%E6%9C%AC%E8%AA%9E"),
      ("/: ?=&%+\r\n", "%2F%3A%20%3F%3D%26%25%2B%0D%0A"),
    ]
  )
  func sigV4PercentEncodesRFC3986(input: String, expected: String) {
    #expect(AWSSigV4Signer.rfc3986PercentEncode(input) == expected)
  }

  @Test("AWSSigV4Signer zero-pads single-digit UTC timestamp components")
  func sigV4ZeroPadsUTCTimestamps() throws {
    let date = try Self.fixedDate(year: 2026, month: 1, day: 2, hour: 3, minute: 4, second: 5)
    let timestamps = AWSSigV4Signer.formatUTCTimestamps(date)
    #expect(timestamps.dateStamp == "20260102")
    #expect(timestamps.amzDate == "20260102T030405Z")
  }

  @Test("AWSSecurityCredentials redacts secrets and normalizes empty sessionToken to nil")
  func securityCredentialsRedactsSecrets() {
    let creds = AWSSecurityCredentials(
      accessKeyID: "VISIBLEKEY0000000001",
      secretAccessKey: "super-secret-aws-key",
      sessionToken: "super-secret-aws-token"
    )
    for output in [String(describing: creds), String(reflecting: creds)] {
      #expect(output.contains("VISIBLEKEY0000000001"))
      #expect(!output.contains("super-secret-aws-key"))
      #expect(!output.contains("super-secret-aws-token"))
    }

    let emptySessionCreds = AWSSecurityCredentials(
      accessKeyID: "VISIBLEKEY0000000002",
      secretAccessKey: "super-secret-aws-key",
      sessionToken: ""
    )
    #expect(emptySessionCreds.sessionToken == nil)
    #expect(String(reflecting: emptySessionCreds).contains("sessionToken: nil"))
  }
}
