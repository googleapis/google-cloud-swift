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
import Synchronization
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

private final class MockExecutableRunner: ExecutableRunner, Sendable {
  struct Invocation: Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]
    let timeout: Duration
  }

  private let handler:
    @Sendable (String, [String], [String: String], Duration) async throws -> ExecutableResult
  private let recorded = Mutex<[Invocation]>([])

  init(
    _ handler:
      @escaping @Sendable (String, [String], [String: String], Duration) async throws ->
      ExecutableResult
  ) {
    self.handler = handler
  }

  var invocations: [Invocation] {
    recorded.withLock { $0 }
  }

  @concurrent
  func run(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: Duration
  ) async throws -> ExecutableResult {
    recorded.withLock {
      $0.append(
        Invocation(
          executable: executable,
          arguments: arguments,
          environment: environment,
          timeout: timeout
        )
      )
    }
    return try await handler(executable, arguments, environment, timeout)
  }
}

@Suite struct ExecutableSubjectTokenProviderTests {
  private static func makeTempFileURL(name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "swift-google-auth-exec-\(name)-\(UUID().uuidString)"
    )
  }

  // MARK: - Security Gate & output_file Caching

  @Test(
    "Rejects executable execution before touching output_file unless opt-in env var is 1",
    arguments: [nil, "", "0", "true", "yes", "2"] as [String?]
  )
  func securityGateCheckedBeforeReadingOutputFile(envValue: String?) async throws {
    let outputFile = Self.makeTempFileURL(name: "gated-cache")
    defer { try? FileManager.default.removeItem(at: outputFile) }
    let validCache = """
      {
        "version": 1,
        "success": true,
        "token_type": "urn:ietf:params:oauth:token-type:jwt",
        "id_token": "cached-should-not-be-read",
        "expiration_time": 4102444800
      }
      """
    try Data(validCache.utf8).write(to: outputFile)

    let runner = MockExecutableRunner { _, _, _, _ in
      Issue.record("Runner must not be invoked when GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES!=1")
      return ExecutableResult(exitCode: 0, stdout: Data(), stderr: Data())
    }
    var env: [String: String] = [:]
    if let envValue {
      env[ExecutableSubjectTokenProvider.allowExecutablesEnvVar] = envValue
    }

    let provider = try ExecutableSubjectTokenProvider(
      command: "/bin/true",
      outputFile: outputFile.path,
      audience: "aud",
      subjectTokenType: .jwt,
      environment: env,
      runner: runner
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .notSupported = error else {
      Issue.record("Expected CredentialsError.notSupported, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(runner.invocations.isEmpty)
  }

  @Test("Reuses valid unexpired output_file cache without running executable")
  func reusesValidUnexpiredOutputFileCache() async throws {
    let outputFile = Self.makeTempFileURL(name: "valid-cache")
    defer { try? FileManager.default.removeItem(at: outputFile) }
    let cachedJSON = """
      {
        "version": 1,
        "success": true,
        "token_type": "urn:ietf:params:oauth:token-type:saml2",
        "saml_response": "cached-saml2-assertion",
        "expiration_time": 2000000100
      }
      """
    try Data(cachedJSON.utf8).write(to: outputFile)

    let runner = MockExecutableRunner { _, _, _, _ in
      Issue.record("Runner must not be invoked when output_file holds a valid unexpired token")
      return ExecutableResult(exitCode: 0, stdout: Data(), stderr: Data())
    }
    let provider = try ExecutableSubjectTokenProvider(
      command: "/bin/true",
      outputFile: outputFile.path,
      audience: "aud",
      subjectTokenType: .saml2,
      environment: [ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1"],
      runner: runner,
      timeSource: MockTimeSource(currentDate: Date(timeIntervalSince1970: 2_000_000_000))
    )

    #expect(try await provider.subjectToken() == "cached-saml2-assertion")
    #expect(runner.invocations.isEmpty)
  }

  @Test(
    "Treats expired, unsuccessful, or empty output_file as stale and runs command",
    arguments: [
      "",
      "   \n",
      #"{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"stale","expiration_time":1999999999}"#,
      #"{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"stale","expiration_time":2000000000}"#,
      #"{"version":1,"success":false,"code":"401","message":"expired"}"#,
    ]
  )
  func treatsStaleOutputFileByRunningCommand(cachedContent: String) async throws {
    let outputFile = Self.makeTempFileURL(name: "stale-cache")
    defer { try? FileManager.default.removeItem(at: outputFile) }
    try Data(cachedContent.utf8).write(to: outputFile)

    let freshStdout = """
      {
        "version": 1,
        "success": true,
        "token_type": "urn:ietf:params:oauth:token-type:jwt",
        "id_token": "fresh-stdout-jwt",
        "expiration_time": 2000003600
      }
      """
    let runner = MockExecutableRunner { _, _, _, _ in
      ExecutableResult(exitCode: 0, stdout: Data(freshStdout.utf8), stderr: Data())
    }
    let provider = try ExecutableSubjectTokenProvider(
      command: "/bin/get-token",
      outputFile: outputFile.path,
      audience: "aud",
      subjectTokenType: .jwt,
      environment: [ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1"],
      runner: runner,
      timeSource: MockTimeSource(currentDate: Date(timeIntervalSince1970: 2_000_000_000))
    )

    #expect(try await provider.subjectToken() == "fresh-stdout-jwt")
    #expect(runner.invocations.count == 1)
  }

  @Test(
    "Fails permanently on malformed or invalid output_file schema without running command",
    arguments: [
      "not-json-secret-value-999",
      #"{"version":2,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"tok","expiration_time":2000003600}"#,
      #"{"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"tok","expiration_time":2000003600}"#,
      #"{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","id_token":"tok"}"#,
      #"{"version":1,"success":true,"token_type":"urn:unsupported:type","id_token":"tok","expiration_time":2000003600}"#,
      #"{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","expiration_time":2000003600}"#,
    ]
  )
  func failsPermanentlyOnMalformedOutputFile(badContent: String) async throws {
    let outputFile = Self.makeTempFileURL(name: "bad-cache")
    defer { try? FileManager.default.removeItem(at: outputFile) }
    try Data(badContent.utf8).write(to: outputFile)

    let runner = MockExecutableRunner { _, _, _, _ in
      Issue.record("Runner must not be invoked for malformed output_file")
      return ExecutableResult(exitCode: 0, stdout: Data(), stderr: Data())
    }
    let provider = try ExecutableSubjectTokenProvider(
      command: "/bin/get-token",
      outputFile: outputFile.path,
      audience: "aud",
      subjectTokenType: .jwt,
      environment: [ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1"],
      runner: runner,
      timeSource: MockTimeSource(currentDate: Date(timeIntervalSince1970: 2_000_000_000))
    )

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await provider.subjectToken()
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?._isRetryable == false)
    #expect(runner.invocations.isEmpty)
    if let error {
      #expect(!String(describing: error).contains("secret-value-999"))
      #expect(!String(reflecting: error).contains("secret-value-999"))
    }
  }

  // MARK: - Env Injection, Host-Agnostic Email Extraction, & Response Parsing

  @Test("Injects all AIP-4117 environment variables and preserves inherited env")
  func injectsAIP4117EnvironmentVariables() async throws {
    let stdout = """
      {
        "version": 1,
        "success": true,
        "token_type": "urn:ietf:params:oauth:token-type:id_token",
        "id_token": "mock-exec-id-token",
        "expiration_time": 2000003600
      }
      """
    let runner = MockExecutableRunner { _, _, _, _ in
      ExecutableResult(exitCode: 0, stdout: Data(stdout.utf8), stderr: Data())
    }
    let customImpURL = try #require(
      URL(
        string:
          "https://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/"
          + "target@proj.iam.gserviceaccount.com:generateAccessToken"
      )
    )
    let audience =
      "//iam.apis-tpclp.goog/projects/123/locations/global/workloadIdentityPools/p/providers/id"
    let outputFilePath = Self.makeTempFileURL(name: "nonexistent-cache").path
    let provider = try ExecutableSubjectTokenProvider(
      command: "/usr/bin/helper --profile prod",
      timeout: .seconds(20),
      outputFile: outputFilePath,
      audience: audience,
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(target: .url(customImpURL)),
      environment: [
        ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
        "INHERITED_VAR": "kept",
      ],
      runner: runner,
      timeSource: MockTimeSource(currentDate: Date(timeIntervalSince1970: 2_000_000_000))
    )

    #expect(try await provider.subjectToken() == "mock-exec-id-token")
    let call = try #require(runner.invocations.first)
    #expect(call.executable == "/usr/bin/helper")
    #expect(call.arguments == ["--profile", "prod"])
    #expect(call.timeout == .seconds(20))
    #expect(call.environment["INHERITED_VAR"] == "kept")
    #expect(call.environment["GOOGLE_EXTERNAL_ACCOUNT_AUDIENCE"] == audience)
    #expect(
      call.environment["GOOGLE_EXTERNAL_ACCOUNT_TOKEN_TYPE"]
        == ExternalAccountConfig.SubjectTokenType.idToken.rawValue
    )
    #expect(call.environment["GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE"] == "0")
    #expect(
      call.environment["GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL"]
        == "target@proj.iam.gserviceaccount.com"
    )
    #expect(call.environment["GOOGLE_EXTERNAL_ACCOUNT_OUTPUT_FILE"] == outputFilePath)
  }

  @Test(
    "Extracts GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL host-agnostically across universes",
    arguments: [
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          target: .principal("sa@proj.iam.gserviceaccount.com")
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          target: .principal("projects/my-proj/serviceAccounts/sa@proj.iam.gserviceaccount.com")
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          target: .url(
            URL(
              string:
                "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/"
                + "sa@proj.iam.gserviceaccount.com:generateAccessToken"
            )!
          )
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          target: .url(
            URL(
              string:
                "https://iamcredentials.us-central1.rep.apis-tpclp.goog/v1/projects/123/"
                + "serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
            )!
          )
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          target: .url(URL(string: "https://proxy.internal.example/custom/token")!)
        ),
        nil
      ),
    ] as [(ExternalAccountConfig.ServiceAccountImpersonation, String?)]
  )
  func extractsImpersonatedEmailHostAgnostically(
    impersonation: ExternalAccountConfig.ServiceAccountImpersonation,
    expectedEmail: String?
  ) {
    #expect(
      ExecutableSubjectTokenProvider.extractImpersonatedEmail(from: impersonation) == expectedEmail
    )
  }

  @Test("Classifies executable errors accurately (retryable vs permanent) and redacts secrets")
  func classifiesExecutableErrorsAndRedactsSecrets() async throws {
    let env = [
      ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
      "SECRET_PROCESS_TOKEN": "super-secret-env-leak-check",
    ]

    // Unsuccessful response with code & message is retryable.
    let retryableRunner = MockExecutableRunner { _, _, _, _ in
      ExecutableResult(
        exitCode: 0,
        stdout: Data(#"{"version":1,"success":false,"code":"503","message":"try later"}"#.utf8),
        stderr: Data()
      )
    }
    let retryableProvider = try ExecutableSubjectTokenProvider(
      command: "/bin/helper",
      audience: "aud",
      subjectTokenType: .jwt,
      environment: env,
      runner: retryableRunner
    )
    let retryableErr = await #expect(throws: ExecutableError.self) {
      _ = try await retryableProvider.subjectToken()
    }
    #expect(retryableErr?.errorDisposition == .retryable)
    #expect(retryableErr?.description.contains("503") == true)
    #expect(retryableErr?.description.contains("try later") == true)

    // Unsuccessful response missing code/message is permanent parseError.
    let malformedFailRunner = MockExecutableRunner { _, _, _, _ in
      ExecutableResult(
        exitCode: 0,
        stdout: Data(#"{"version":1,"success":false,"message":"no code"}"#.utf8),
        stderr: Data()
      )
    }
    let malformedFailProvider = try ExecutableSubjectTokenProvider(
      command: "/bin/helper",
      audience: "aud",
      subjectTokenType: .jwt,
      environment: env,
      runner: malformedFailRunner
    )
    let permErr = await #expect(throws: CredentialsError.self) {
      _ = try await malformedFailProvider.subjectToken()
    }
    #expect(permErr?._isRetryable == false)

    // Non-zero exit code is retryable.
    let exitRunner = MockExecutableRunner { _, _, _, _ in
      ExecutableResult(exitCode: 2, stdout: Data(), stderr: Data("err".utf8))
    }
    let exitProvider = try ExecutableSubjectTokenProvider(
      command: "/bin/helper",
      audience: "aud",
      subjectTokenType: .jwt,
      environment: env,
      runner: exitRunner
    )
    let exitErr = await #expect(throws: ExecutableError.self) {
      _ = try await exitProvider.subjectToken()
    }
    #expect(exitErr?.errorDisposition == .retryable)

    // Expired fresh token is retryable.
    let expiredRunner = MockExecutableRunner { _, _, _, _ in
      let json =
        #"{"version":1,"success":true,"token_type":"urn:ietf:params:oauth:token-type:jwt","#
        + #""id_token":"tok","expiration_time":1000}"#
      return ExecutableResult(exitCode: 0, stdout: Data(json.utf8), stderr: Data())
    }
    let expiredProvider = try ExecutableSubjectTokenProvider(
      command: "/bin/helper",
      audience: "aud",
      subjectTokenType: .jwt,
      environment: env,
      runner: expiredRunner,
      timeSource: MockTimeSource(currentDate: Date(timeIntervalSince1970: 2000))
    )
    let expiredErr = await #expect(throws: ExecutableError.self) {
      _ = try await expiredProvider.subjectToken()
    }
    #expect(expiredErr?.errorDisposition == .retryable)

    // Descriptions omit environment secrets.
    for output in [
      String(describing: retryableProvider),
      String(reflecting: retryableProvider),
    ] {
      #expect(!output.contains("super-secret-env-leak-check"))
    }
  }

  @Test(
    "Rejects executable timeouts outside [5s, 120s] at initialization",
    arguments: [
      Duration.seconds(-1),
      Duration.seconds(0),
      Duration.seconds(4),
      Duration.seconds(121),
    ]
  )
  func rejectsOutOfRangeExecutableTimeouts(timeout: Duration) {
    #expect(throws: CredentialsError.self) {
      _ = try ExecutableSubjectTokenProvider(
        command: "/bin/true",
        timeout: timeout,
        audience: "aud",
        subjectTokenType: .jwt
      )
    }
  }
}
