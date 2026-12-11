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

@Suite struct ExternalAccountSourcesTests {
  private static func makeTempFileURL(name: String = "token") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "swift-google-auth-\(name)-\(UUID().uuidString)"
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

  // MARK: - SubjectTokenFormatParser

  @Test(
    "SubjectTokenFormatParser trims surrounding whitespace and newlines in text format",
    arguments: [
      ("plain-token", "plain-token"),
      ("  plain-token\n", "plain-token"),
      ("\r\n\tplain-token \r\n", "plain-token"),
    ]
  )
  func parserTrimsTextPayloads(input: String, expected: String) throws {
    let fromData = try SubjectTokenFormatParser.extractToken(
      from: Data(input.utf8),
      format: .text
    )
    #expect(fromData == expected)

    let fromString = try SubjectTokenFormatParser.extractToken(from: input, format: .text)
    #expect(fromString == expected)
  }

  @Test(
    "SubjectTokenFormatParser rejects empty or whitespace-only text payloads",
    arguments: ["", "   ", "\n\r\t"]
  )
  func parserRejectsEmptyTextPayload(input: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try SubjectTokenFormatParser.extractToken(from: Data(input.utf8), format: .text)
    }
    #expect(error?._isRetryable == false)
  }

  @Test("SubjectTokenFormatParser rejects invalid UTF-8 bytes in text format")
  func parserRejectsInvalidUTF8TextPayload() {
    let invalidUTF8 = Data([0xFF, 0xFE, 0x80])
    let error = #expect(throws: CredentialsError.self) {
      _ = try SubjectTokenFormatParser.extractToken(from: invalidUTF8, format: .text)
    }
    #expect(error?._isRetryable == false)
  }

  @Test("SubjectTokenFormatParser extracts string field from JSON object")
  func parserExtractsJSONField() throws {
    let payload = #"{"access_token":"mock-oidc-jwt","expires_in":3600,"nested":{"ok":true}}"#
    let token = try SubjectTokenFormatParser.extractToken(
      from: Data(payload.utf8),
      format: .json(subjectTokenFieldName: "access_token")
    )
    #expect(token == "mock-oidc-jwt")
  }

  @Test(
    "SubjectTokenFormatParser rejects invalid JSON payloads without leaking secrets",
    arguments: [
      "not-json-secret-value-123",
      #"["secret-value-123"]"#,
      #"{"other_field":"secret-value-123"}"#,
      #"{"access_token":12345,"other":"secret-value-123"}"#,
      #"{"access_token":true,"other":"secret-value-123"}"#,
      #"{"access_token":null,"other":"secret-value-123"}"#,
      #"{"access_token":{"nested":"secret-value-123"}}"#,
      #"{"access_token":"","other":"secret-value-123"}"#,
      #"{"access_token":"   \n","other":"secret-value-123"}"#,
    ]
  )
  func parserRejectsInvalidJSONWithoutLeakingSecrets(payload: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try SubjectTokenFormatParser.extractToken(
        from: Data(payload.utf8),
        format: .json(subjectTokenFieldName: "access_token")
      )
    }
    #expect(error?._isRetryable == false)
    if let error {
      #expect(!String(describing: error).contains("secret-value-123"))
      #expect(!String(reflecting: error).contains("secret-value-123"))
    }
  }

  @Test("SubjectTokenFormatParser rejects empty JSON field name")
  func parserRejectsEmptyJSONFieldName() {
    let error = #expect(throws: CredentialsError.self) {
      try SubjectTokenFormatParser.validate(.json(subjectTokenFieldName: ""))
    }
    #expect(error?._isRetryable == false)
  }

  // MARK: - FileSubjectTokenProvider

  @Test("FileSubjectTokenProvider reads text token and picks up rotated tokens on re-read")
  func fileProviderReadsAndRotatesTextToken() async throws {
    let fileURL = Self.makeTempFileURL(name: "rotate-text")
    defer { try? FileManager.default.removeItem(at: fileURL) }

    try Data("first-projected-token\n".utf8).write(to: fileURL)
    let provider = try FileSubjectTokenProvider(path: fileURL.path, format: .text)
    #expect(try await provider.subjectToken() == "first-projected-token")

    try Data("  second-rotated-token\r\n".utf8).write(to: fileURL)
    #expect(try await provider.subjectToken() == "second-rotated-token")
  }

  @Test("FileSubjectTokenProvider extracts JSON field from file")
  func fileProviderExtractsJSONToken() async throws {
    let fileURL = Self.makeTempFileURL(name: "json-token")
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let json = #"{"id_token":"file-json-subject-token","version":1}"#
    try Data(json.utf8).write(to: fileURL)

    let provider = try FileSubjectTokenProvider(
      path: fileURL.path,
      format: .json(subjectTokenFieldName: "id_token")
    )
    #expect(try await provider.subjectToken() == "file-json-subject-token")
  }

  @Test("FileSubjectTokenProvider throws permanent cannotLoadFile for missing file")
  func fileProviderThrowsCannotLoadFileWhenMissing() async throws {
    let missingPath = Self.makeTempFileURL(name: "missing").path
    let provider = try FileSubjectTokenProvider(path: missingPath, format: .text)

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    if case .cannotLoadFile = error {
      #expect(error?._isRetryable == false)
    } else {
      Issue.record("Expected CredentialsError.cannotLoadFile, got \(String(describing: error))")
    }
  }

  @Test("FileSubjectTokenProvider throws permanent cannotLoadFile for directory path")
  func fileProviderThrowsCannotLoadFileForDirectory() async throws {
    let dirURL = Self.makeTempFileURL(name: "dir")
    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dirURL) }

    let provider = try FileSubjectTokenProvider(path: dirURL.path, format: .text)
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    if case .cannotLoadFile = error {
      #expect(error?._isRetryable == false)
    } else {
      Issue.record("Expected CredentialsError.cannotLoadFile, got \(String(describing: error))")
    }
  }

  @Test("FileSubjectTokenProvider rejects files exceeding maximum size limit")
  func fileProviderRejectsOversizedFile() async throws {
    let fileURL = Self.makeTempFileURL(name: "oversized")
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let oversizedData = Data(repeating: UInt8(ascii: "a"), count: 129)
    try oversizedData.write(to: fileURL)

    let provider = try FileSubjectTokenProvider(path: fileURL.path, format: .text, maxFileSize: 128)
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    if case .parseError = error {
      #expect(error?._isRetryable == false)
    } else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
    }
  }

  @Test("FileSubjectTokenProvider validates path and JSON field name at initialization")
  func fileProviderValidatesInitArguments() {
    #expect(throws: CredentialsError.self) {
      _ = try FileSubjectTokenProvider(path: "", format: .text)
    }
    #expect(throws: CredentialsError.self) {
      _ = try FileSubjectTokenProvider(
        path: "/tmp/token",
        format: .json(subjectTokenFieldName: "")
      )
    }
  }

  @Test("ExternalAccountCredentials exchanges file token with impersonation in custom universe")
  func externalAccountFileSourceWithImpersonationAndCustomUniverse() async throws {
    let fileURL = Self.makeTempFileURL(name: "e2e-file")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    try Data("file-subject-jwt\n".utf8).write(to: fileURL)

    let customUniverse = "apis-tpclp.goog"
    let stsResponse = TokenResponse(
      accessToken: "mock-file-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-file-impersonated-token",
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
        #expect(params["subject_token"] == "file-subject-jwt")
        #expect(params["subject_token_type"] == ExternalAccountConfig.SubjectTokenType.jwt.rawValue)
        #expect(params["scope"] == ExternalAccountCredentials.iamScope)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(
          request.url
            == "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
        )
        #expect(request.headers["Authorization"] == ["Bearer mock-file-sts-token"])
        #expect(request.headers["x-goog-user-project"].isEmpty)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let audience =
      "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let config = ExternalAccountConfig(
      credentialSource: .file(.init(path: fileURL.path)),
      audience: audience,
      subjectTokenType: .jwt
    ).with {
      $0.quotaProjectID = "billing-proj"
      $0.universeDomain = customUniverse
      $0.serviceAccountImpersonation = .init(
        targetPrincipal: "sa@proj.iam.gserviceaccount.com"
      )
    }

    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-file-impersonated-token")
    #expect(headers["x-goog-user-project"] == "billing-proj")
    #expect(try await creds.universeDomain() == customUniverse)
  }

  @Test("ExternalAccountCredentials latches missing file error permanently")
  func externalAccountFileSourceLatchesMissingFileError() async throws {
    let missingPath = Self.makeTempFileURL(name: "missing-e2e").path
    let creds = try ExternalAccountCredentials(
      credentialSource: .file(.init(path: missingPath)),
      audience: "aud",
      subjectTokenType: .jwt,
      httpClient: AuthHTTPClient(mock: MockHTTPClient([]))
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error?._isRetryable == false)
    if case .cannotFetchToken(_, let underlying) = error {
      #expect(underlying is CredentialsError)
    } else {
      Issue.record("Expected CredentialsError.cannotFetchToken wrapping cannotLoadFile")
    }
  }

  // MARK: - URLSubjectTokenProvider

  @Test("URLSubjectTokenProvider fetches text token with custom headers")
  func urlProviderFetchesTextTokenWithHeaders() async throws {
    let tokenURL = try #require(
      URL(string: "https://token.actions.githubusercontent.com/oidc?audience=google")
    )
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == tokenURL.absoluteString)
        #expect(request.method == .GET)
        #expect(request.headers["Authorization"] == ["Bearer github-actions-secret"])
        #expect(request.headers["X-Custom-Header"] == ["custom-val"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "  github-oidc-token\n"))
        )
      }
    ])

    let provider = try URLSubjectTokenProvider(
      url: tokenURL,
      headers: [
        "Authorization": "Bearer github-actions-secret",
        "X-Custom-Header": "custom-val",
      ],
      format: .text,
      retryConfiguration: Self.fastRetryConfig(),
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await provider.subjectToken() == "github-oidc-token")
  }

  @Test("URLSubjectTokenProvider extracts JSON field from Azure IMDS HTTP endpoint")
  func urlProviderExtractsJSONTokenFromHTTPIMDS() async throws {
    let imdsURL = try #require(
      URL(
        string:
          "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://iam.googleapis.com"
      )
    )
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == imdsURL.absoluteString)
        #expect(request.method == .GET)
        #expect(request.headers["Metadata"] == ["True"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(string: #"{"access_token":"azure-imds-jwt","expires_in":"3599"}"#))
        )
      }
    ])

    let provider = try URLSubjectTokenProvider(
      url: imdsURL,
      headers: ["Metadata": "True"],
      format: .json(subjectTokenFieldName: "access_token"),
      retryConfiguration: Self.fastRetryConfig(),
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await provider.subjectToken() == "azure-imds-jwt")
  }

  @Test("URLSubjectTokenProvider accepts IPv6 HTTP link-local endpoint")
  func urlProviderAcceptsIPv6HTTPURL() async throws {
    let ipv6URL = try #require(URL(string: "http://[fd00:ec2::254]/token"))
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == ipv6URL.absoluteString)
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "ipv6-token"))
        )
      }
    ])
    let provider = try URLSubjectTokenProvider(
      url: ipv6URL,
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await provider.subjectToken() == "ipv6-token")
  }

  @Test(
    "URLSubjectTokenProvider rejects invalid URLs at initialization",
    arguments: [
      "file:///etc/passwd",
      "ftp://example.com/token",
      "https://user:pass@example.com/token",
      "https://example.com/token#fragment",
      "https://example.com%2fevil.com/token",
      "http://[]/token",
    ]
  )
  func urlProviderRejectsInvalidURLs(rawURL: String) throws {
    let url = try #require(URL(string: rawURL))
    #expect(throws: CredentialsError.self) {
      _ = try URLSubjectTokenProvider(url: url)
    }
  }

  @Test(
    "URLSubjectTokenProvider rejects invalid HTTP headers without leaking values",
    arguments: [
      ("", "super-secret-header-val"),
      ("Bad\r\nHeader", "super-secret-header-val"),
      ("Bad\nHeader", "super-secret-header-val"),
      ("Authorization", "Bearer super-secret-header-val\r\nX-Injected: true"),
      ("Authorization", "Bearer super-secret-header-val\rX-Injected: true"),
      ("Authorization", "Bearer super-secret-header-val\0"),
    ]
  )
  func urlProviderRejectsInvalidHeadersWithoutLeakingValues(name: String, value: String) throws {
    let url = try #require(URL(string: "https://example.com/token"))
    let error = #expect(throws: CredentialsError.self) {
      _ = try URLSubjectTokenProvider(url: url, headers: [name: value])
    }
    if let error {
      #expect(!String(describing: error).contains("super-secret-header-val"))
      #expect(!String(reflecting: error).contains("super-secret-header-val"))
    }
  }

  @Test("URLCredentialSource and containers redact header values in descriptions")
  func urlSourceAndContainersRedactHeaderValues() throws {
    let tokenURL = try #require(URL(string: "https://example.com/oidc/token"))
    let source = ExternalAccountConfig.URLCredentialSource(url: tokenURL).with {
      $0.headers = [
        "Authorization": "Bearer super-secret-oidc-bearer",
        "Metadata": "secret-metadata-value",
      ]
      $0.format = .json(subjectTokenFieldName: "value")
    }
    let audience =
      "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let config = ExternalAccountConfig(
      credentialSource: .url(source),
      audience: audience,
      subjectTokenType: .jwt
    )
    let configuration = CredentialsConfiguration.externalAccount(config)
    let credentials = try Credentials(configuration: configuration)
    let provider = try URLSubjectTokenProvider(
      url: tokenURL,
      headers: source.headers,
      format: source.format
    )

    let outputs = [
      String(describing: source),
      String(reflecting: source),
      String(describing: provider),
      String(reflecting: provider),
      String(describing: config),
      String(reflecting: config),
      String(describing: configuration),
      String(reflecting: configuration),
      String(describing: credentials),
      String(reflecting: credentials),
    ]
    for output in outputs {
      #expect(!output.contains("super-secret-oidc-bearer"))
      #expect(!output.contains("secret-metadata-value"))
      #expect(output.contains("Authorization"))
      #expect(output.contains("[redacted]"))
    }
  }

  @Test("URLSubjectTokenProvider retries transient 503 failure and recovers")
  func urlProviderRetriesTransient503AndRecovers() async throws {
    let tokenURL = try #require(URL(string: "https://idp.example.com/token"))
    let attempts = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        attempts.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        attempts.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "recovered-url-token"))
        )
      },
    ])

    let provider = try URLSubjectTokenProvider(
      url: tokenURL,
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )
    #expect(try await provider.subjectToken() == "recovered-url-token")
    #expect(attempts.getCount() == 2)
  }

  @Test("ExternalAccountCredentials URL source recovers after exhausted transient 503 retries")
  func externalAccountURLSourceRecoversAfterExhaustedTransientRetries() async throws {
    let tokenURL = try #require(URL(string: "https://idp.example.com/token"))
    let stsResponse = TokenResponse(
      accessToken: "mock-url-recovered-sts",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let urlCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        urlCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        urlCalls.increment()
        return HTTPClientResponse(version: .http2, status: .serviceUnavailable)
      },
      { _ in
        urlCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: "eventual-subject-token"))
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
      credentialSource: .url(.init(url: tokenURL)),
      audience: "aud",
      subjectTokenType: .jwt,
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 2),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let firstError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(firstError?._isRetryable == true)
    #expect(urlCalls.getCount() == 2)

    // Transient exhaustion must not poison TokenCache; subsequent call should succeed.
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-url-recovered-sts")
    #expect(urlCalls.getCount() == 3)
  }

  @Test("ExternalAccountCredentials URL source latches permanent 403 error without retrying")
  func externalAccountURLSourceLatchesPermanent403() async throws {
    let tokenURL = try #require(URL(string: "https://idp.example.com/token"))
    let urlCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        urlCalls.increment()
        return HTTPClientResponse(version: .http2, status: .forbidden)
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .url(.init(url: tokenURL)),
      audience: "aud",
      subjectTokenType: .jwt,
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(urlCalls.getCount() == 1)

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(urlCalls.getCount() == 1)
  }

  @Test("ExternalAccountCredentials URL source latches permanent JSON parse failure")
  func externalAccountURLSourceLatchesPermanentParseFailure() async throws {
    let tokenURL = try #require(URL(string: "https://idp.example.com/token"))
    let urlCalls = CallCounter()
    let mock = MockHTTPClient([
      { _ in
        urlCalls.increment()
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: #"{"wrong":"super-secret-body-token"}"#))
        )
      }
    ])

    let creds = try ExternalAccountCredentials(
      credentialSource: .url(
        .init(url: tokenURL).with {
          $0.format = .json(subjectTokenFieldName: "access_token")
        }
      ),
      audience: "aud",
      subjectTokenType: .jwt,
      retryConfiguration: Self.fastRetryConfig(maxAttempts: 3),
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    #expect(urlCalls.getCount() == 1)
    if let error1 {
      #expect(!String(describing: error1).contains("super-secret-body-token"))
      #expect(!String(reflecting: error1).contains("super-secret-body-token"))
    }

    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    #expect(urlCalls.getCount() == 1)
  }

  @Test("URL source endpoint is sent verbatim in custom universe while STS and IAM substitute")
  func externalAccountURLSourceCustomUniverseDoesNotSubstituteSourceURL() async throws {
    let customUniverse = "apis-tpclp.goog"
    let sourceURL = try #require(
      URL(string: "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01")
    )
    let stsResponse = TokenResponse(
      accessToken: "mock-url-universe-sts",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let iamResponse = IAMGenerateAccessTokenResponse(
      accessToken: "mock-url-universe-impersonated",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)
    let iamData = try encoder.encode(iamResponse)

    let mock = MockHTTPClient([
      { request in
        #expect(request.url == sourceURL.absoluteString)
        #expect(request.headers["Metadata"] == ["True"])
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          body: .bytes(.init(string: #"{"access_token":"azure-token"}"#))
        )
      },
      { request in
        #expect(request.url == "https://sts.\(customUniverse)/v1/token")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      },
      { request in
        #expect(
          request.url
            == "https://iamcredentials.\(customUniverse)/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
        )
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: iamData))
        )
      },
    ])

    let audience =
      "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let config = ExternalAccountConfig(
      credentialSource: .url(
        .init(url: sourceURL).with {
          $0.headers = ["Metadata": "True"]
          $0.format = .json(subjectTokenFieldName: "access_token")
        }
      ),
      audience: audience,
      subjectTokenType: .jwt
    ).with {
      $0.universeDomain = customUniverse
      $0.serviceAccountImpersonation = .init(
        targetPrincipal: "sa@proj.iam.gserviceaccount.com"
      )
    }

    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-url-universe-impersonated")
    #expect(try await creds.universeDomain() == customUniverse)
  }
}
