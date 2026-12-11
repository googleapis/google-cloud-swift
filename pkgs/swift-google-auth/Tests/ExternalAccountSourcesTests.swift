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

  private static func expectPermanentParseError(_ error: CredentialsError?) {
    if case .parseError = error {
      #expect(error?._isRetryable == false)
    } else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
    }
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
  }

  @Test(
    "SubjectTokenFormatParser rejects empty or whitespace-only text payloads",
    arguments: ["", "   ", "\n\r\t"]
  )
  func parserRejectsEmptyTextPayload(input: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try SubjectTokenFormatParser.extractToken(from: Data(input.utf8), format: .text)
    }
    Self.expectPermanentParseError(error)
  }

  @Test("SubjectTokenFormatParser rejects invalid UTF-8 bytes in text format")
  func parserRejectsInvalidUTF8TextPayload() {
    let invalidUTF8 = Data([0xFF, 0xFE, 0x80])
    let error = #expect(throws: CredentialsError.self) {
      _ = try SubjectTokenFormatParser.extractToken(from: invalidUTF8, format: .text)
    }
    Self.expectPermanentParseError(error)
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
    Self.expectPermanentParseError(error)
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
    Self.expectPermanentParseError(error)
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

  @Test("FileSubjectTokenProvider accepts file at exact maximum size limit")
  func fileProviderAcceptsExactMaxFileSize() async throws {
    let fileURL = Self.makeTempFileURL(name: "exact-max")
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let exactToken = String(repeating: "a", count: 128)
    try Data(exactToken.utf8).write(to: fileURL)

    let provider = try FileSubjectTokenProvider(path: fileURL.path, format: .text, maxFileSize: 128)
    #expect(try await provider.subjectToken() == exactToken)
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
    Self.expectPermanentParseError(error)
  }

  @Test(
    "FileSubjectTokenProvider rejects non-positive maxFileSize at initialization",
    arguments: [0, -1]
  )
  func fileProviderRejectsNonPositiveMaxFileSize(maxFileSize: Int) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try FileSubjectTokenProvider(path: "/tmp/token", maxFileSize: maxFileSize)
    }
    Self.expectPermanentParseError(error)
  }

  @Test(
    "FileSubjectTokenProvider validates path and JSON field name at initialization",
    arguments: [
      ("", ExternalAccountConfig.CredentialSourceFormat.text),
      ("/tmp/token", ExternalAccountConfig.CredentialSourceFormat.json(subjectTokenFieldName: "")),
    ]
  )
  func fileProviderValidatesInitArguments(
    path: String,
    format: ExternalAccountConfig.CredentialSourceFormat
  ) {
    let providerError = #expect(throws: CredentialsError.self) {
      _ = try FileSubjectTokenProvider(path: path, format: format)
    }
    Self.expectPermanentParseError(providerError)

    let config = ExternalAccountConfig(
      credentialSource: .file(
        .init(path: path).with {
          $0.format = format
        }
      ),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
      subjectTokenType: .jwt
    )
    let credentialsError = #expect(throws: CredentialsError.self) {
      _ = try Credentials(configuration: .externalAccount(config))
    }
    Self.expectPermanentParseError(credentialsError)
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
        target: .principal("sa@proj.iam.gserviceaccount.com")
      )
    }

    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-file-impersonated-token")
    #expect(headers["x-goog-user-project"] == "billing-proj")
    #expect(try await creds.universeDomain() == customUniverse)
  }

  @Test("ExternalAccountCredentials forwards file JSON format and extracts subject_token for STS")
  func externalAccountFileSourceJSONFormatExtractsSubjectTokenForSTS() async throws {
    let fileURL = Self.makeTempFileURL(name: "e2e-file-json")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    try Data(#"{"id_token":"extracted-file-json-jwt","ignored":true}"#.utf8).write(to: fileURL)

    let stsResponse = TokenResponse(
      accessToken: "mock-file-json-sts-token",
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
        #expect(request.url == "https://sts.googleapis.com/v1/token")
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let bodyString = try #require(
          try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes)
        )
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })
        #expect(params["subject_token"] == "extracted-file-json-jwt")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let config = ExternalAccountConfig(
      credentialSource: .file(
        .init(path: fileURL.path).with {
          $0.format = .json(subjectTokenFieldName: "id_token")
        }
      ),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
      subjectTokenType: .idToken
    )
    let creds = try Credentials(externalAccount: config, httpClient: AuthHTTPClient(mock: mock))
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-file-json-sts-token")
  }

  @Test("ExternalAccountCredentials latches missing file error permanently")
  func externalAccountFileSourceLatchesMissingFileError() async throws {
    let fileURL = Self.makeTempFileURL(name: "missing-e2e")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    let mock = MockHTTPClient([])
    let creds = try ExternalAccountCredentials(
      credentialSource: .file(.init(path: fileURL.path)),
      audience: "aud",
      subjectTokenType: .jwt,
      httpClient: AuthHTTPClient(mock: mock)
    )

    let error1 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error1?._isRetryable == false)
    if case .cannotFetchToken(_, let underlying) = error1,
      case .cannotLoadFile = underlying as? CredentialsError
    {
      // Expected: missing file error wrapped in cannotFetchToken.
    } else {
      Issue.record("Expected CredentialsError.cannotFetchToken wrapping cannotLoadFile")
    }

    // Even if the file appears later, TokenCache must return the latched permanent error without
    // re-reading the file or hitting STS.
    try Data("late-token\n".utf8).write(to: fileURL)
    let error2 = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(error2?._isRetryable == false)
    if case .cannotFetchToken(_, let underlying) = error2,
      case .cannotLoadFile = underlying as? CredentialsError
    {
      // Expected: latched missing file error returned without re-reading.
    } else {
      Issue.record("Expected latched CredentialsError.cannotFetchToken wrapping cannotLoadFile")
    }
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test("FileSubjectTokenProvider propagates CancellationError before reading disk")
  func fileProviderPropagatesCancellationError() async throws {
    let missingPath = Self.makeTempFileURL(name: "cancel-missing").path
    let provider = try FileSubjectTokenProvider(path: missingPath, format: .text)
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    let cancelledTask = Task {
      for await _ in stream {}
      return try await provider.subjectToken()
    }
    cancelledTask.cancel()
    continuation.finish()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }
  }
}
