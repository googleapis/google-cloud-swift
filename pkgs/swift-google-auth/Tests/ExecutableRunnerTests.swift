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

#if os(macOS)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#elseif canImport(Android)
  import Android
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

#if os(macOS) || canImport(Glibc) || canImport(Musl) || canImport(Android)
  private func readPIDFile(at url: URL) -> Int32? {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
      return nil
    }
    return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private func waitForPIDFile(at url: URL, timeout: Duration = .seconds(5)) async throws -> Int32? {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
      if let pid = readPIDFile(at: url) {
        return pid
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    return readPIDFile(at: url)
  }

  private func waitForProcessTermination(pid: Int32, timeout: Duration = .seconds(2)) async throws
    -> Bool
  {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
      if kill(pid, 0) != 0 && errno == ESRCH {
        return true
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    return kill(pid, 0) != 0 && errno == ESRCH
  }
#endif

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

  @Test("Resolves executable via PATH, skipping directories, non-executables, and NUL PATH entries")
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

    // Executable script in dir3 must be selected (even after a NUL-containing PATH entry).
    let realExec = dir3.appendingPathComponent("my-helper")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: realExec)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realExec.path)

    let resolved = try CommandLineParser.resolveExecutableURL(
      "my-helper",
      environment: ["PATH": ":\(dir1.path)::\(dir2.path):\(dir3.path)\0bad:\(dir3.path):"]
    )
    #expect(resolved.path == realExec.path)
  }

  @Test("Handles symlinks to executable regular files, directories, and broken targets")
  func handlesSymlinksDuringResolution() throws {
    let root = makeTempPathURL(name: "symlink-resolve")
    defer { try? FileManager.default.removeItem(at: root) }
    let dir1 = root.appendingPathComponent("dir1")
    let dir2 = root.appendingPathComponent("dir2")
    let dir3 = root.appendingPathComponent("dir3")
    let targetDir = root.appendingPathComponent("target-dir")
    try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dir3, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

    // dir1/helper -> symlink to a directory (must be skipped).
    let dirSymlink = dir1.appendingPathComponent("helper")
    try FileManager.default.createSymbolicLink(at: dirSymlink, withDestinationURL: targetDir)

    // dir2/helper -> broken symlink (must be skipped).
    let brokenSymlink = dir2.appendingPathComponent("helper")
    try FileManager.default.createSymbolicLink(
      at: brokenSymlink,
      withDestinationURL: root.appendingPathComponent("missing-target")
    )

    // dir3/helper -> symlink to a real executable regular file (must be returned as symlink URL).
    let realExec = root.appendingPathComponent("real-helper")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: realExec)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realExec.path)
    let validSymlink = dir3.appendingPathComponent("helper")
    try FileManager.default.createSymbolicLink(at: validSymlink, withDestinationURL: realExec)

    let resolved = try CommandLineParser.resolveExecutableURL(
      "helper",
      environment: ["PATH": "\(dir1.path):\(dir2.path):\(dir3.path)"]
    )
    #expect(resolved.path == validSymlink.path)

    // Direct lookup of directory symlink and broken symlink must fail with launchFailed.
    for rejected in [dirSymlink.path, brokenSymlink.path] {
      let error = #expect(throws: ExecutableError.self) {
        _ = try CommandLineParser.resolveExecutableURL(rejected, environment: [:])
      }
      guard case .launchFailed = error else {
        Issue.record("Expected ExecutableError.launchFailed, got \(String(describing: error))")
        return
      }
    }
  }

  @Test(
    "Rejects bare executable name when PATH is unset, empty, or contains only empty segments",
    arguments: [
      [:] as [String: String],
      ["PATH": ""],
      ["PATH": "::"],
    ]
  )
  func rejectsBareNameWhenPATHIsMissingOrEmpty(environment: [String: String]) {
    let error = #expect(throws: ExecutableError.self) {
      _ = try CommandLineParser.resolveExecutableURL("bare-helper", environment: environment)
    }
    guard case .launchFailed = error else {
      Issue.record("Expected ExecutableError.launchFailed, got \(String(describing: error))")
      return
    }
    #expect(error?.errorDisposition == .retryable)
  }

  @Test("Rejects invalid, missing, non-executable, directory, and NUL-containing executable paths")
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
  @Test(
    "All ExecutableError cases are retryable and format description and debugDescription",
    arguments: [
      (ExecutableError.launchFailed("missing"), "ExecutableError.launchFailed("),
      (.timedOut(.seconds(5)), "ExecutableError.timedOut("),
      (.nonZeroExitCode(42), "ExecutableError.nonZeroExitCode(42)"),
      (
        .unsuccessfulResponse(code: "503", message: "busy"),
        "ExecutableError.unsuccessfulResponse("
      ),
      (.tokenExpired, "ExecutableError.tokenExpired:"),
    ]
  )
  func errorConformances(error: ExecutableError, expectedDebugPrefix: String) {
    #expect(error.errorDisposition == .retryable)
    #expect(!error.description.isEmpty)
    #expect(error.debugDescription.hasPrefix(expectedDebugPrefix))
    #expect(error.debugDescription.contains(error.description))
  }
}

#if os(macOS) || canImport(Glibc) || canImport(Musl) || canImport(Android)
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

    @Test("Terminates timed-out child process promptly and reaps its PID")
    func terminatesOnTimeout() async throws {
      let pidFile = makeTempPathURL(name: "timeout-pid")
      let pidTmp = makeTempPathURL(name: "timeout-pid-tmp")
      let scriptURL = try makeExecutableScript(
        """
        #!/bin/sh
        printf '%d' "$$" > "\(pidTmp.path)" && mv "\(pidTmp.path)" "\(pidFile.path)"
        exec sleep 30
        """,
        name: "timeout"
      )
      defer {
        if let pid = readPIDFile(at: pidFile) {
          _ = kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: scriptURL)
        try? FileManager.default.removeItem(at: pidFile)
        try? FileManager.default.removeItem(at: pidTmp)
      }

      let runner = ProcessExecutableRunner()
      let start = ContinuousClock.now
      let error = await #expect(throws: ExecutableError.self) {
        _ = try await runner.run(
          executable: scriptURL.path,
          arguments: [],
          environment: ["PATH": "/usr/bin:/bin"],
          timeout: .milliseconds(400)
        )
      }
      let elapsed = start.duration(to: .now)
      guard case .timedOut = error else {
        Issue.record("Expected ExecutableError.timedOut, got \(String(describing: error))")
        return
      }
      #expect(error?.errorDisposition == .retryable)
      #expect(elapsed < .seconds(5))

      let childPID = try #require(readPIDFile(at: pidFile))
      #expect(
        try await waitForProcessTermination(pid: childPID),
        "Expected timed-out child process \(childPID) to be terminated"
      )
    }

    @Test("Escalates to SIGKILL when child ignores SIGTERM")
    func escalatesToSIGKILLWhenChildIgnoresSIGTERM() async throws {
      let pidFile = makeTempPathURL(name: "sigterm-ignored-pid")
      let pidTmp = makeTempPathURL(name: "sigterm-ignored-pid-tmp")
      // `exec sleep 30` preserves `SIG_IGN` across exec without spawning a grandchild process.
      let scriptURL = try makeExecutableScript(
        """
        #!/bin/sh
        trap '' TERM
        printf '%d' "$$" > "\(pidTmp.path)" && mv "\(pidTmp.path)" "\(pidFile.path)"
        exec sleep 30
        """,
        name: "sigterm-ignored"
      )
      defer {
        if let pid = readPIDFile(at: pidFile) {
          _ = kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: scriptURL)
        try? FileManager.default.removeItem(at: pidFile)
        try? FileManager.default.removeItem(at: pidTmp)
      }

      let runner = ProcessExecutableRunner()
      let start = ContinuousClock.now
      let error = await #expect(throws: ExecutableError.self) {
        _ = try await runner.run(
          executable: scriptURL.path,
          arguments: [],
          environment: ["PATH": "/usr/bin:/bin"],
          timeout: .milliseconds(400)
        )
      }
      let elapsed = start.duration(to: .now)
      guard case .timedOut = error else {
        Issue.record("Expected ExecutableError.timedOut, got \(String(describing: error))")
        return
      }
      #expect(elapsed < .seconds(5))

      // Verify the SIGTERM-ignoring child was actually terminated by the 100 ms SIGKILL escalation.
      let childPID = try #require(readPIDFile(at: pidFile))
      #expect(
        try await waitForProcessTermination(pid: childPID),
        "Expected SIGTERM-ignoring child process \(childPID) to be SIGKILLed"
      )
    }

    @Test("Times out promptly even when a grandchild process keeps stdout and stderr open")
    func timesOutWhenGrandchildHoldsPipesOpen() async throws {
      let pidFile = makeTempPathURL(name: "grandchild-pid")
      let pidTmp = makeTempPathURL(name: "grandchild-pid-tmp")
      let scriptURL = try makeExecutableScript(
        """
        #!/bin/sh
        sleep 30 &
        printf '%d' "$!" > "\(pidTmp.path)" && mv "\(pidTmp.path)" "\(pidFile.path)"
        exit 0
        """,
        name: "grandchild-pipes"
      )
      defer {
        if let grandchildPID = readPIDFile(at: pidFile) {
          _ = kill(grandchildPID, SIGKILL)
        }
        try? FileManager.default.removeItem(at: scriptURL)
        try? FileManager.default.removeItem(at: pidFile)
        try? FileManager.default.removeItem(at: pidTmp)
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
    }

    @Test("Terminates child process on Swift Task cancellation after spawn")
    func terminatesOnTaskCancellation() async throws {
      let pidFile = makeTempPathURL(name: "cancel-pid")
      let pidTmp = makeTempPathURL(name: "cancel-pid-tmp")
      let scriptURL = try makeExecutableScript(
        """
        #!/bin/sh
        printf '%d' "$$" > "\(pidTmp.path)" && mv "\(pidTmp.path)" "\(pidFile.path)"
        exec sleep 30
        """,
        name: "cancel"
      )
      defer {
        if let pid = readPIDFile(at: pidFile) {
          _ = kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: scriptURL)
        try? FileManager.default.removeItem(at: pidFile)
        try? FileManager.default.removeItem(at: pidTmp)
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

      // Wait until the child has actually launched and atomically written its PID before cancelling.
      guard let childPID = try await waitForPIDFile(at: pidFile) else {
        task.cancel()
        Issue.record("Timed out waiting for child script to write PID readiness file")
        return
      }

      let cancelStart = ContinuousClock.now
      task.cancel()

      await #expect(throws: CancellationError.self) {
        _ = try await task.value
      }
      #expect(cancelStart.duration(to: .now) < .seconds(5))
      #expect(
        try await waitForProcessTermination(pid: childPID),
        "Expected cancelled child process \(childPID) to be terminated"
      )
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
        // Absorb sleep cancellation so we explicitly invoke `runner.run(...)` with Task.isCancelled.
        try? await Task.sleep(for: .seconds(5))
        #expect(Task.isCancelled)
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

    @Test("Drains oversized stdout exceeding OS pipe buffer without deadlocking")
    func rejectsOversizedStdoutExceedingPipeBuffer() async throws {
      let hugeStdoutScript = try makeExecutableScript(
        """
        #!/bin/sh
        dd if=/dev/zero bs=1024 count=96 2>/dev/null | tr '\\0' 'a'
        """,
        name: "huge-stdout-pipe"
      )
      defer { try? FileManager.default.removeItem(at: hugeStdoutScript) }

      let runner = ProcessExecutableRunner(maxOutputSize: 1024)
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
      #expect(error?.errorDisposition == .permanent)
    }

    @Test(
      "Accepts stdout at exact maxOutputSize boundary and rejects maxOutputSize + 1 permanently")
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

    @Test(
      "Rejects zero or negative timeout immediately without launching executable",
      arguments: [Duration.zero, Duration.seconds(-1), Duration.seconds(Int64.min)]
    )
    func handlesNonPositiveTimeoutPromptly(timeout: Duration) async throws {
      let marker = makeTempPathURL(name: "nonpos-timeout-marker")
      let scriptURL = try makeExecutableScript(
        """
        #!/bin/sh
        printf ran > "\(marker.path)"
        """,
        name: "neg-timeout"
      )
      defer {
        try? FileManager.default.removeItem(at: scriptURL)
        try? FileManager.default.removeItem(at: marker)
      }

      let runner = ProcessExecutableRunner()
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
      #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
  }
#endif
