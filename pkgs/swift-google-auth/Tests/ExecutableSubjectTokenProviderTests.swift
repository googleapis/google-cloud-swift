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
import Synchronization
import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

private struct FixedExecutableTimeSource: TimeSource {
  let now: Date
}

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

  private static func makeExecutableScript(_ body: String, name: String = "script") throws -> URL {
    let url = makeTempFileURL(name: name).appendingPathExtension("sh")
    try Data(body.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  // MARK: - CommandLineParser

  @Test("CommandLineParser splits POSIX-quoted arguments without shell interpretation")
  func commandLineParserSplitsQuotedArguments() throws {
    let parsed = try CommandLineParser.split(
      #"/usr/local/bin/helper --flag "hello \"world\"" 'single $VAR; | echo' escaped\ arg "" ''"#
    )
    #expect(parsed.executable == "/usr/local/bin/helper")
    #expect(
      parsed.arguments == [
        "--flag",
        #"hello "world""#,
        "single $VAR; | echo",
        "escaped arg",
        "",
        "",
      ]
    )
  }

  @Test(
    "CommandLineParser rejects empty commands and malformed quotes",
    arguments: [
      "",
      "   \t\n",
      #"/bin/echo "unterminated"#,
      "/bin/echo 'unterminated",
      #"/bin/echo trailing\"#,
      #"'' --arg"#,
    ]
  )
  func commandLineParserRejectsInvalidCommands(command: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try CommandLineParser.split(command)
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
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

    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/true").with {
      $0.outputFile = outputFile.path
    }
    let provider = try ExecutableSubjectTokenProvider(
      source: source,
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
    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/true").with {
      $0.outputFile = outputFile.path
    }
    let provider = try ExecutableSubjectTokenProvider(
      source: source,
      audience: "aud",
      subjectTokenType: .saml2,
      environment: [ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1"],
      runner: runner,
      timeSource: FixedExecutableTimeSource(now: Date(timeIntervalSince1970: 2_000_000_000))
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
    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/get-token").with {
      $0.outputFile = outputFile.path
    }
    let provider = try ExecutableSubjectTokenProvider(
      source: source,
      audience: "aud",
      subjectTokenType: .jwt,
      environment: [ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1"],
      runner: runner,
      timeSource: FixedExecutableTimeSource(now: Date(timeIntervalSince1970: 2_000_000_000))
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
    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/get-token").with {
      $0.outputFile = outputFile.path
    }
    let provider = try ExecutableSubjectTokenProvider(
      source: source,
      audience: "aud",
      subjectTokenType: .jwt,
      environment: [ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1"],
      runner: runner,
      timeSource: FixedExecutableTimeSource(now: Date(timeIntervalSince1970: 2_000_000_000))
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
    let source = ExternalAccountConfig.ExecutableCredentialSource(
      command: "/usr/bin/helper --profile prod"
    ).with {
      $0.timeout = .seconds(20)
      $0.outputFile = Self.makeTempFileURL(name: "nonexistent-cache").path
    }
    let provider = try ExecutableSubjectTokenProvider(
      source: source,
      audience: audience,
      subjectTokenType: .idToken,
      serviceAccountImpersonation: .init(url: customImpURL),
      environment: [
        ExecutableSubjectTokenProvider.allowExecutablesEnvVar: "1",
        "INHERITED_VAR": "kept",
      ],
      runner: runner,
      timeSource: FixedExecutableTimeSource(now: Date(timeIntervalSince1970: 2_000_000_000))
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
    #expect(call.environment["GOOGLE_EXTERNAL_ACCOUNT_OUTPUT_FILE"] == source.outputFile)
  }

  @Test(
    "Extracts GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL host-agnostically across universes",
    arguments: [
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          targetPrincipal: "sa@proj.iam.gserviceaccount.com"
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          targetPrincipal: "projects/my-proj/serviceAccounts/sa@proj.iam.gserviceaccount.com"
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          url: URL(
            string:
              "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/"
              + "sa@proj.iam.gserviceaccount.com:generateAccessToken"
          )!
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          url: URL(
            string:
              "https://iamcredentials.us-central1.rep.apis-tpclp.goog/v1/projects/123/"
              + "serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
          )!
        ),
        "sa@proj.iam.gserviceaccount.com"
      ),
      (
        ExternalAccountConfig.ServiceAccountImpersonation(
          url: URL(string: "https://proxy.internal.example/custom/token")!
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
    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/helper")

    // Unsuccessful response with code & message is retryable.
    let retryableRunner = MockExecutableRunner { _, _, _, _ in
      ExecutableResult(
        exitCode: 0,
        stdout: Data(#"{"version":1,"success":false,"code":"503","message":"try later"}"#.utf8),
        stderr: Data()
      )
    }
    let retryableProvider = try ExecutableSubjectTokenProvider(
      source: source,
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
      source: source,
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
      source: source,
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
      source: source,
      audience: "aud",
      subjectTokenType: .jwt,
      environment: env,
      runner: expiredRunner,
      timeSource: FixedExecutableTimeSource(now: Date(timeIntervalSince1970: 2000))
    )
    let expiredErr = await #expect(throws: ExecutableError.self) {
      _ = try await expiredProvider.subjectToken()
    }
    #expect(expiredErr?.errorDisposition == .retryable)

    // Descriptions omit environment secrets.
    let config = ExternalAccountConfig(
      credentialSource: .executable(source),
      audience: "aud",
      subjectTokenType: .jwt
    )
    let creds = try Credentials(configuration: .externalAccount(config), environment: env)
    for output in [
      String(describing: retryableProvider),
      String(reflecting: retryableProvider),
      String(describing: creds),
      String(reflecting: creds),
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
    let source = ExternalAccountConfig.ExecutableCredentialSource(command: "/bin/true").with {
      $0.timeout = timeout
    }
    #expect(throws: CredentialsError.self) {
      _ = try ExecutableSubjectTokenProvider(
        source: source,
        audience: "aud",
        subjectTokenType: .jwt
      )
    }
  }

  // MARK: - Real POSIX Subprocess Tests (ProcessExecutableRunner)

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

  @Test("ProcessExecutableRunner terminates timed-out child process promptly")
  func processRunnerTerminatesOnTimeout() async throws {
    let scriptURL = try Self.makeExecutableScript(
      """
      #!/bin/sh
      exec sleep 30
      """,
      name: "timeout"
    )
    defer { try? FileManager.default.removeItem(at: scriptURL) }

    let runner = ProcessExecutableRunner()
    let start = ContinuousClock.now
    let error = await #expect(throws: ExecutableError.self) {
      _ = try await runner.run(
        executable: scriptURL.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .milliseconds(150)
      )
    }
    let elapsed = start.duration(to: .now)
    guard case .timedOut = error else {
      Issue.record("Expected ExecutableError.timedOut, got \(String(describing: error))")
      return
    }
    #expect(error?.errorDisposition == .retryable)
    #expect(elapsed < .seconds(5))
  }

  @Test("ProcessExecutableRunner terminates child process on Swift Task cancellation")
  func processRunnerTerminatesOnTaskCancellation() async throws {
    let scriptURL = try Self.makeExecutableScript(
      """
      #!/bin/sh
      exec sleep 30
      """,
      name: "cancel"
    )
    defer { try? FileManager.default.removeItem(at: scriptURL) }

    let runner = ProcessExecutableRunner()
    let start = ContinuousClock.now
    let task = Task {
      try await runner.run(
        executable: scriptURL.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .seconds(30)
      )
    }
    try await Task.sleep(for: .milliseconds(150))
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(start.duration(to: .now) < .seconds(5))
  }

  @Test("ProcessExecutableRunner drains large stderr without deadlocking and bounds stdout")
  func processRunnerDrainsLargeStderrAndBoundsStdout() async throws {
    let largeStderrScript = try Self.makeExecutableScript(
      """
      #!/bin/sh
      dd if=/dev/zero bs=1024 count=96 2>/dev/null | tr '\\0' 'x' >&2
      printf '{"ok":true}'
      """,
      name: "large-stderr"
    )
    defer { try? FileManager.default.removeItem(at: largeStderrScript) }

    let runner = ProcessExecutableRunner(maxOutputSize: 1024)
    let result = try await runner.run(
      executable: largeStderrScript.path,
      arguments: [],
      environment: ["PATH": "/usr/bin:/bin"],
      timeout: .seconds(10)
    )
    #expect(result.exitCode == 0)
    #expect(String(data: result.stdout, encoding: .utf8) == #"{"ok":true}"#)

    let hugeStdoutScript = try Self.makeExecutableScript(
      """
      #!/bin/sh
      dd if=/dev/zero bs=1024 count=4 2>/dev/null | tr '\\0' 'a'
      """,
      name: "huge-stdout"
    )
    defer { try? FileManager.default.removeItem(at: hugeStdoutScript) }

    let error = await #expect(throws: CredentialsError.self) {
      _ = try await runner.run(
        executable: hugeStdoutScript.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .seconds(10)
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
  }
}
