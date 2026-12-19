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

@Suite struct ExternalAccountExecutableTests {
  private static func makeTempFileURL(name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "swift-google-auth-exec-\(name)-\(UUID().uuidString)"
    )
  }

  private static func makeExecutableScript(_ body: String, name: String = "script") throws -> URL {
    let url = makeTempFileURL(name: name).appendingPathExtension("sh")
    try Data(body.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  @Test("Credentials descriptions omit executable environment secrets")
  func credentialsDescriptionsOmitEnvironmentSecrets() throws {
    let env = [
      ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
      "SECRET_PROCESS_TOKEN": "super-secret-env-leak-check",
    ]
    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/helper")
    let config = ExternalAccountConfig(
      credentialSource: .executable(source),
      audience: "aud",
      subjectTokenType: .jwt
    )
    let creds = try Credentials(configuration: .externalAccount(config), environment: env)
    for output in [
      String(describing: creds),
      String(reflecting: creds),
    ] {
      #expect(!output.contains("super-secret-env-leak-check"))
    }
  }

  @Test("ProcessExecutableRunner executes real script end-to-end with custom universe")
  func processRunnerExecutesRealScriptEndToEnd() async throws {
    let scriptURL = try Self.makeExecutableScript(
      """
      #!/bin/sh
      printf '{"version":1,"success":true,"token_type":"%s","id_token":"sub:%s:%s:%s","expiration_time":4102444800}' \
        "$GOOGLE_EXTERNAL_ACCOUNT_TOKEN_TYPE" \
        "$GOOGLE_EXTERNAL_ACCOUNT_AUDIENCE" \
        "$GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE" \
        "$1"
      """,
      name: "e2e-token"
    )
    defer { try? FileManager.default.removeItem(at: scriptURL) }

    let customUniverse = "apis-tpclp.goog"
    let audience =
      "//iam.\(customUniverse)/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let stsResponse = TokenResponse(
      accessToken: "mock-exec-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    // Pass shell metacharacters as a quoted argument to prove no shell interpretation occurs.
    let literalArg = "arg;echo_not_executed"
    let mock = MockHTTPClient([
      { request in
        #expect(request.url == "https://sts.\(customUniverse)/v1/token")
        let buffer = try #require(try await request.body?.collect(upTo: 1024 * 1024))
        let bodyString = try #require(
          try buffer.getUTF8ValidatedString(at: 0, length: buffer.readableBytes)
        )
        let queryItems = URLComponents(string: "?" + bodyString)?.queryItems ?? []
        let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value) })
        #expect(params["subject_token"] == "sub:\(audience):0:\(literalArg)")
        return HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let config = ExternalAccountConfig(
      credentialSource: .executable(
        .init(command: "'\(scriptURL.path)' '\(literalArg)'")
      ),
      audience: audience,
      subjectTokenType: .jwt
    ).with {
      $0.universeDomain = customUniverse
      $0.quotaProjectID = "exec-quota-proj"
    }

    let creds = try Credentials(
      externalAccount: config,
      environment: [
        ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
        "PATH": "/usr/bin:/bin",
      ],
      httpClient: AuthHTTPClient(mock: mock)
    )
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-exec-sts-token")
    #expect(headers["x-goog-user-project"] == "exec-quota-proj")
    #expect(try await creds.universeDomain() == customUniverse)
  }

  @Test("ExternalAccountCredentials latches permanent executable security-gate error in TokenCache")
  func externalAccountExecutableLatchesDisabledSecurityGateError() async throws {
    let markerURL = Self.makeTempFileURL(name: "gate-marker")
    let scriptURL = try Self.makeExecutableScript(
      """
      #!/bin/sh
      echo ran > "\(markerURL.path)"
      printf '{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"tok"}'
      """,
      name: "gate-latch"
    )
    defer {
      try? FileManager.default.removeItem(at: scriptURL)
      try? FileManager.default.removeItem(at: markerURL)
    }

    let mock = MockHTTPClient([])

    let config = ExternalAccountConfig(
      credentialSource: .executable(.init(command: "'\(scriptURL.path)'")),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
      subjectTokenType: .jwt
    )
    let creds = try Credentials(
      externalAccount: config,
      environment: ["PATH": "/usr/bin:/bin"],
      httpClient: AuthHTTPClient(mock: mock)
    )

    for _ in 0..<2 {
      let err = await #expect(throws: CredentialsError.self) {
        _ = try await creds.headers()
      }
      #expect(err?.errorDisposition == .permanent)
      guard case .cannotFetchToken(_, let underlying) = err,
        case .notSupported = underlying as? CredentialsError
      else {
        Issue.record(
          "Expected cannotFetchToken wrapping notSupported, got \(String(describing: err))"
        )
        return
      }
    }
    #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test("ExternalAccountCredentials latches permanent malformed output_file error in TokenCache")
  func externalAccountExecutableLatchesMalformedOutputFileError() async throws {
    let outputURL = Self.makeTempFileURL(name: "latch-output")
    let markerURL = Self.makeTempFileURL(name: "latch-marker")
    let scriptURL = try Self.makeExecutableScript(
      """
      #!/bin/sh
      echo ran > "\(markerURL.path)"
      printf '{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"tok","expiration_time":4102444800}'
      """,
      name: "output-latch"
    )
    try Data("not valid json".utf8).write(to: outputURL)
    defer {
      try? FileManager.default.removeItem(at: outputURL)
      try? FileManager.default.removeItem(at: markerURL)
      try? FileManager.default.removeItem(at: scriptURL)
    }

    let mock = MockHTTPClient([])

    let config = ExternalAccountConfig(
      credentialSource: .executable(
        .init(command: "'\(scriptURL.path)'").with {
          $0.outputFile = outputURL.path
        }
      ),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
      subjectTokenType: .jwt
    )
    let creds = try Credentials(
      externalAccount: config,
      environment: [
        ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
        "PATH": "/usr/bin:/bin",
      ],
      httpClient: AuthHTTPClient(mock: mock)
    )

    let firstError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(firstError?.errorDisposition == .permanent)
    guard case .cannotFetchToken(_, let firstUnderlying) = firstError,
      case .parseError = firstUnderlying as? CredentialsError
    else {
      Issue.record(
        "Expected cannotFetchToken wrapping parseError, got \(String(describing: firstError))"
      )
      return
    }

    // Replace output_file with a valid unexpired response; the second headers() call must still
    // return the latched permanent error from TokenCache without re-reading or calling STS.
    let validCache =
      #"{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"repaired-tok","expiration_time":4102444800}"#
    try Data(validCache.utf8).write(to: outputURL)

    let secondError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(secondError?.errorDisposition == .permanent)
    guard case .cannotFetchToken(_, let secondUnderlying) = secondError,
      case .parseError = secondUnderlying as? CredentialsError
    else {
      Issue.record(
        "Expected latched parseError on second call, got \(String(describing: secondError))"
      )
      return
    }
    #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    #expect(mock.recordedTimeouts.isEmpty)
  }

  @Test("ExternalAccountCredentials does not latch retryable executable failures in TokenCache")
  func externalAccountExecutableDoesNotLatchRetryableError() async throws {
    let gateURL = Self.makeTempFileURL(name: "retry-gate")
    let scriptURL = try Self.makeExecutableScript(
      """
      #!/bin/sh
      if [ ! -f "\(gateURL.path)" ]; then
        exit 7
      fi
      printf '{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"recovered-exec-tok","expiration_time":4102444800}'
      """,
      name: "retry-recover"
    )
    defer {
      try? FileManager.default.removeItem(at: gateURL)
      try? FileManager.default.removeItem(at: scriptURL)
    }

    let stsResponse = TokenResponse(
      accessToken: "mock-recovered-exec-sts-token",
      tokenType: "Bearer",
      expiresIn: 3600,
      issuedTokenType: "urn:ietf:params:oauth:token-type:access_token",
      refreshBy: nil
    )
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let stsData = try encoder.encode(stsResponse)

    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http2,
          status: .ok,
          headers: .init([("Content-Type", "application/json")]),
          body: .bytes(.init(data: stsData))
        )
      }
    ])

    let config = ExternalAccountConfig(
      credentialSource: .executable(.init(command: "'\(scriptURL.path)'")),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/id",
      subjectTokenType: .jwt
    )
    let creds = try Credentials(
      externalAccount: config,
      environment: [
        ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
        "PATH": "/usr/bin:/bin",
      ],
      httpClient: AuthHTTPClient(mock: mock)
    )

    let firstError = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers()
    }
    #expect(firstError?.errorDisposition == .retryable)

    // Unblock the script and verify the next headers() call succeeds instead of returning a latch.
    try Data("go".utf8).write(to: gateURL)
    let headers = try await creds.headers()
    #expect(headers["Authorization"] == "Bearer mock-recovered-exec-sts-token")
  }
}
