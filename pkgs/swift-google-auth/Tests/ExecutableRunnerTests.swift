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

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif
import Foundation
import Testing
@testable import GoogleAuth

private func makeTempPathURL(name: String) -> URL {
  FileManager.default.temporaryDirectory.appendingPathComponent(
    "swift-google-auth-exec-\(name)-\(UUID().uuidString)"
  )
}

private func makeExecutableScript(_ body: String, name: String = "script") throws -> URL {
  let url = makeTempPathURL(name: name).appendingPathExtension("sh")
  try Data(body.utf8).write(to: url)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  return url
}

@Suite struct CommandLineParserTests {
  @Test(
    "Splits POSIX-quoted commands, escapes, and line continuations without shell interpretation",
    arguments: [
      (
        #"/usr/local/bin/helper --flag "hello \"world\"" 'single $VAR; | echo' escaped\ arg "" ''"#,
        ParsedCommandLine(
          executable: "/usr/local/bin/helper",
          arguments: [
            "--flag",
            #"hello "world""#,
            "single $VAR; | echo",
            "escaped arg",
            "",
            "",
          ]
        )
      ),
      (
        #"/bin/echo "a\"b\\c\$d\`e\f\n""#,
        ParsedCommandLine(
          executable: "/bin/echo",
          arguments: [#"a"b\c$d`e\f\n"#]
        )
      ),
      (
        "/bin/echo \"line1\\\nline2\"",
        ParsedCommandLine(executable: "/bin/echo", arguments: ["line1line2"])
      ),
      (
        "/bin/echo \\\n --flag",
        ParsedCommandLine(executable: "/bin/echo", arguments: ["--flag"])
      ),
      (
        "/bin/echo \\\n",
        ParsedCommandLine(executable: "/bin/echo", arguments: [])
      ),
      (
        "\\\n /bin/echo a\\\nb",
        ParsedCommandLine(executable: "/bin/echo", arguments: ["ab"])
      ),
      (
        #"/bin/echo --flag="a b"'c'"#,
        ParsedCommandLine(executable: "/bin/echo", arguments: ["--flag=a bc"])
      ),
    ]
  )
  func splitsPOSIXQuotedCommands(command: String, expected: ParsedCommandLine) throws {
    #expect(try CommandLineParser.split(command) == expected)
  }

  @Test(
    "Rejects empty commands, malformed quotes, trailing escapes, and NUL bytes",
    arguments: [
      "",
      "   \t\n\r",
      #"/bin/echo "unterminated"#,
      "/bin/echo 'unterminated",
      #"/bin/echo trailing\"#,
      #"'' --arg"#,
      "/bin/echo\0ignored",
      "/bin/echo arg\0tail",
    ]
  )
  func rejectsInvalidCommands(command: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try CommandLineParser.split(command)
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?.errorDisposition == .permanent)
  }

  @Test("Resolves executable via PATH, skipping directories and non-executable files")
  func resolvesExecutableViaPATH() throws {
    let root = makeTempPathURL(name: "path-resolve")
    defer { try? FileManager.default.removeItem(at: root) }
    let dir1 = root.appendingPathComponent("dir1")
    let dir2 = root.appendingPathComponent("dir2")
    let dir3 = root.appendingPathComponent("dir3")
    try FileManager.default.createDirectory(
      at: dir1.appendingPathComponent("my-helper"),
      withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dir3, withIntermediateDirectories: true)

    // Non-executable file in dir2 must be skipped.
    let nonExec = dir2.appendingPathComponent("my-helper")
    try Data("#!/bin/sh\n".utf8).write(to: nonExec)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

    // Executable script in dir3 must be selected.
    let realExec = dir3.appendingPathComponent("my-helper")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: realExec)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realExec.path)

    let resolved = try CommandLineParser.resolveExecutableURL(
      "my-helper",
      environment: ["PATH": ":\(dir1.path)::\(dir2.path):\(dir3.path):"]
    )
    #expect(resolved.path == realExec.path)
  }

  @Test("Does not fall back to current working directory when PATH is unset or empty")
  func doesNotFallBackToCurrentWorkingDirectory() throws {
    let dir = makeTempPathURL(name: "cwd-check")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let helper = dir.appendingPathComponent("cwd-only-helper")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

    for env in [[:], ["PATH": ""], ["PATH": "::"]] as [[String: String]] {
      let error = #expect(throws: ExecutableError.self) {
        _ = try CommandLineParser.resolveExecutableURL("cwd-only-helper", environment: env)
      }
      guard case .launchFailed = error else {
        Issue.record("Expected ExecutableError.launchFailed, got \(String(describing: error))")
        return
      }
      #expect(error?.errorDisposition == .retryable)
    }
  }

  @Test(
    "Rejects invalid, missing, non-executable, directory, and NUL-containing executable paths"
  )
  func rejectsInvalidExecutablePaths() throws {
    let dir = makeTempPathURL(name: "invalid-paths")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let nonExec = dir.appendingPathComponent("not-executable")
    try Data("#!/bin/sh\n".utf8).write(to: nonExec)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

    let execFile = dir.appendingPathComponent("valid-helper")
    try Data("#!/bin/sh\n".utf8).write(to: execFile)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execFile.path)

    let invalidInputs = [
      "",
      ".",
      "..",
      dir.path,
      "\(execFile.path)/",
      nonExec.path,
      "\(dir.path)/does-not-exist",
      "\(execFile.path)\0extra",
    ]
    for candidate in invalidInputs {
      let error = #expect(throws: ExecutableError.self) {
        _ = try CommandLineParser.resolveExecutableURL(candidate, environment: ["PATH": dir.path])
      }
      guard case .launchFailed = error else {
        Issue.record(
          "Expected ExecutableError.launchFailed for \(String(reflecting: candidate)), got \(String(describing: error))"
        )
        return
      }
      #expect(error?.errorDisposition == .retryable)
    }
  }
}

@Suite struct ExecutableErrorTests {
  @Test("All ExecutableError cases are retryable and format description and debugDescription")
  func errorConformances() {
    let cases: [(ExecutableError, String)] = [
      (.launchFailed("missing"), "ExecutableError.launchFailed("),
      (.timedOut(.seconds(5)), "ExecutableError.timedOut("),
      (.nonZeroExitCode(42), "ExecutableError.nonZeroExitCode(42)"),
      (
        .unsuccessfulResponse(code: "503", message: "busy"), "ExecutableError.unsuccessfulResponse("
      ),
      (.tokenExpired, "ExecutableError.tokenExpired:"),
    ]
    for (error, expectedDebugPrefix) in cases {
      #expect(error.errorDisposition == .retryable)
      #expect(!error.description.isEmpty)
      #expect(error.debugDescription.hasPrefix(expectedDebugPrefix))
      #expect(error.debugDescription.contains(error.description))
    }
  }
}

@Suite struct ProcessExecutableRunnerTests {
  @Test("Executes child with verbatim arguments, isolated env, exit code, stdout, and stderr")
  func executesChildWithVerbatimArgumentsAndEnvironment() async throws {
    let scriptURL = try makeExecutableScript(
      """
      #!/bin/sh
      printf 'args=%s|%s env=%s' "$1" "$2" "$CUSTOM_VAR"
      printf 'stderr-note' >&2
      exit 3
      """,
      name: "verbatim"
    )
    defer { try? FileManager.default.removeItem(at: scriptURL) }

    let runner = ProcessExecutableRunner()
    let result = try await runner.run(
      executable: scriptURL.path,
      arguments: ["hello world", "$UNEXPANDED; | echo"],
      environment: ["PATH": "/usr/bin:/bin", "CUSTOM_VAR": "injected"],
      timeout: .seconds(10)
    )
    #expect(result.exitCode == 3)
    #expect(
      String(data: result.stdout, encoding: .utf8)
        == "args=hello world|$UNEXPANDED; | echo env=injected"
    )
    #expect(String(data: result.stderr, encoding: .utf8) == "stderr-note")
  }

  @Test("Terminates timed-out child process promptly")
  func terminatesOnTimeout() async throws {
    let scriptURL = try makeExecutableScript(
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

  @Test("Escalates to SIGKILL when child ignores SIGTERM")
  func escalatesToSIGKILLWhenChildIgnoresSIGTERM() async throws {
    let pidFile = makeTempPathURL(name: "sigterm-ignored-pid")
    // `exec sleep 30` preserves `SIG_IGN` across exec without spawning a grandchild process.
    let scriptURL = try makeExecutableScript(
      """
      #!/bin/sh
      trap '' TERM
      printf '%d' "$$" > "\(pidFile.path)"
      exec sleep 30
      """,
      name: "sigterm-ignored"
    )
    defer {
      try? FileManager.default.removeItem(at: scriptURL)
      try? FileManager.default.removeItem(at: pidFile)
    }

    let runner = ProcessExecutableRunner()
    let start = ContinuousClock.now
    let error = await #expect(throws: ExecutableError.self) {
      _ = try await runner.run(
        executable: scriptURL.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .milliseconds(250)
      )
    }
    let elapsed = start.duration(to: .now)
    guard case .timedOut = error else {
      Issue.record("Expected ExecutableError.timedOut, got \(String(describing: error))")
      return
    }
    #expect(elapsed < .seconds(5))

    // Verify the SIGTERM-ignoring child was actually terminated by the 100 ms SIGKILL escalation.
    if let pidText = try? String(contentsOf: pidFile, encoding: .utf8),
      let childPID = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines))
    {
      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      var terminated = false
      while ContinuousClock.now < deadline {
        if kill(childPID, 0) != 0 && errno == ESRCH {
          terminated = true
          break
        }
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(terminated, "Expected SIGTERM-ignoring child process \(childPID) to be SIGKILLed")
    }
  }

  @Test("Times out promptly even when a grandchild process keeps stdout and stderr open")
  func timesOutWhenGrandchildHoldsPipesOpen() async throws {
    let scriptURL = try makeExecutableScript(
      """
      #!/bin/sh
      sleep 30 &
      exit 0
      """,
      name: "grandchild-pipes"
    )
    defer { try? FileManager.default.removeItem(at: scriptURL) }

    let runner = ProcessExecutableRunner()
    let start = ContinuousClock.now
    let error = await #expect(throws: ExecutableError.self) {
      _ = try await runner.run(
        executable: scriptURL.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .milliseconds(200)
      )
    }
    let elapsed = start.duration(to: .now)
    guard case .timedOut = error else {
      Issue.record("Expected ExecutableError.timedOut, got \(String(describing: error))")
      return
    }
    #expect(elapsed < .seconds(5))
  }

  @Test("Terminates child process on Swift Task cancellation after spawn")
  func terminatesOnTaskCancellation() async throws {
    let readyMarker = makeTempPathURL(name: "cancel-ready")
    let scriptURL = try makeExecutableScript(
      """
      #!/bin/sh
      printf ready > "\(readyMarker.path)"
      exec sleep 30
      """,
      name: "cancel"
    )
    defer {
      try? FileManager.default.removeItem(at: scriptURL)
      try? FileManager.default.removeItem(at: readyMarker)
    }

    let runner = ProcessExecutableRunner()
    let task = Task {
      try await runner.run(
        executable: scriptURL.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .seconds(30)
      )
    }

    // Wait until the child has actually launched before cancelling.
    let waitStart = ContinuousClock.now
    while !FileManager.default.fileExists(atPath: readyMarker.path) {
      if waitStart.duration(to: .now) > .seconds(5) {
        task.cancel()
        Issue.record("Timed out waiting for child script to create readiness marker")
        return
      }
      try await Task.sleep(for: .milliseconds(20))
    }

    let cancelStart = ContinuousClock.now
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(cancelStart.duration(to: .now) < .seconds(5))
  }

  @Test("Rejects pre-cancelled Task without launching executable")
  func preCancelledTaskDoesNotLaunchExecutable() async throws {
    let marker = makeTempPathURL(name: "precancel-marker")
    let scriptURL = try makeExecutableScript(
      """
      #!/bin/sh
      printf ran > "\(marker.path)"
      """,
      name: "precancel"
    )
    defer {
      try? FileManager.default.removeItem(at: scriptURL)
      try? FileManager.default.removeItem(at: marker)
    }

    let runner = ProcessExecutableRunner()
    let task = Task {
      try await Task.sleep(for: .milliseconds(50))
      return try await runner.run(
        executable: scriptURL.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .seconds(5)
      )
    }
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(!FileManager.default.fileExists(atPath: marker.path))
  }

  @Test("Drains large stderr without deadlocking and retains bounded stderr prefix")
  func drainsLargeStderrWithoutDeadlocking() async throws {
    let largeStderrScript = try makeExecutableScript(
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
    #expect(result.stderr.count == 1024)
  }

  @Test("Accepts stdout at exact maxOutputSize boundary and rejects maxOutputSize + 1 permanently")
  func enforcesExactStdoutSizeBoundary() async throws {
    let exactScript = try makeExecutableScript(
      """
      #!/bin/sh
      dd if=/dev/zero bs=1 count=1024 2>/dev/null | tr '\\0' 'a'
      """,
      name: "exact-stdout"
    )
    let overByOneScript = try makeExecutableScript(
      """
      #!/bin/sh
      dd if=/dev/zero bs=1 count=1025 2>/dev/null | tr '\\0' 'a'
      exit 7
      """,
      name: "over-stdout"
    )
    defer {
      try? FileManager.default.removeItem(at: exactScript)
      try? FileManager.default.removeItem(at: overByOneScript)
    }

    let runner = ProcessExecutableRunner(maxOutputSize: 1024)
    let exactResult = try await runner.run(
      executable: exactScript.path,
      arguments: [],
      environment: ["PATH": "/usr/bin:/bin"],
      timeout: .seconds(10)
    )
    #expect(exactResult.exitCode == 0)
    #expect(exactResult.stdout.count == 1024)

    // Oversized stdout must throw permanent CredentialsError.parseError even when exitCode != 0.
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await runner.run(
        executable: overByOneScript.path,
        arguments: [],
        environment: ["PATH": "/usr/bin:/bin"],
        timeout: .seconds(10)
      )
    }
    guard case .parseError = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(error?.errorDisposition == .permanent)
  }

  @Test("Handles zero or negative timeout without overflowing or hanging")
  func handlesNonPositiveTimeoutPromptly() async throws {
    let scriptURL = try makeExecutableScript(
      """
      #!/bin/sh
      exec sleep 30
      """,
      name: "neg-timeout"
    )
    defer { try? FileManager.default.removeItem(at: scriptURL) }

    let runner = ProcessExecutableRunner()
    for timeout in [Duration.zero, Duration.seconds(-1), Duration.seconds(Int64.min)] {
      let start = ContinuousClock.now
      let error = await #expect(throws: ExecutableError.self) {
        _ = try await runner.run(
          executable: scriptURL.path,
          arguments: [],
          environment: ["PATH": "/usr/bin:/bin"],
          timeout: timeout
        )
      }
      guard case .timedOut = error else {
        Issue.record("Expected ExecutableError.timedOut, got \(String(describing: error))")
        return
      }
      #expect(start.duration(to: .now) < .seconds(5))
    }
  }
}
