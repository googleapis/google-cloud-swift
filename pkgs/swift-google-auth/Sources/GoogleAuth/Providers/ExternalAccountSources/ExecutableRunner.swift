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
import Dispatch
import Foundation
import Synchronization

/// Retryable runtime errors encountered while executing an AIP-4117 Pluggable Auth command.
enum ExecutableError: Error, Sendable, ClassifiedAuthError, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The executable binary could not be resolved or launched.
  case launchFailed(String)

  /// The executable exceeded its configured timeout and was terminated.
  case timedOut(Duration)

  /// The executable exited with a non-zero termination status.
  case nonZeroExitCode(Int32)

  /// The executable returned a v1 JSON payload with `"success": false`, `code`, and `message`.
  case unsuccessfulResponse(code: String, message: String)

  /// The executable returned a token whose `expiration_time` is already in the past.
  case tokenExpired

  var errorDisposition: TokenErrorDisposition {
    .retryable
  }

  var description: String {
    switch self {
    case .launchFailed(let detail):
      return "Failed to launch external account executable: \(detail)"
    case .timedOut(let timeout):
      return "External account executable timed out after \(timeout)"
    case .nonZeroExitCode(let code):
      return "External account executable exited with non-zero status \(code)"
    case .unsuccessfulResponse(let code, let message):
      return "External account executable returned error (\(code)): \(message)"
    case .tokenExpired:
      return "The token returned by the external account executable is expired"
    }
  }

  var debugDescription: String {
    switch self {
    case .launchFailed(let detail):
      return "ExecutableError.launchFailed(\(String(reflecting: detail))): \(description)"
    case .timedOut(let timeout):
      return "ExecutableError.timedOut(\(timeout)): \(description)"
    case .nonZeroExitCode(let code):
      return "ExecutableError.nonZeroExitCode(\(code)): \(description)"
    case .unsuccessfulResponse(let code, let message):
      return "ExecutableError.unsuccessfulResponse(code: \(String(reflecting: code)), "
        + "message: \(String(reflecting: message))): \(description)"
    case .tokenExpired:
      return "ExecutableError.tokenExpired: \(description)"
    }
  }
}

/// Captured output from a completed subprocess execution.
struct ExecutableResult: Sendable, Equatable {
  let exitCode: Int32
  let stdout: Data
  let stderr: Data
}

/// Abstraction over subprocess execution so `ExecutableSubjectTokenProvider` can be unit tested
/// deterministically alongside real POSIX subprocess tests.
protocol ExecutableRunner: Sendable {
  @concurrent
  func run(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: Duration
  ) async throws -> ExecutableResult
}

/// Production `ExecutableRunner` backed by `Foundation.Process`.
///
/// Launches child processes off the Swift cooperative thread pool, drains stdout and stderr
/// concurrently with bounded memory limits to prevent pipe deadlocks, and sends `SIGTERM`
/// (escalating to `SIGKILL` after a brief grace period if the child remains alive, such as when
/// `SIGTERM` is masked or ignored) on timeout or Swift `Task` cancellation without using
/// `@unchecked Sendable`.
struct ProcessExecutableRunner: ExecutableRunner, Sendable {
  /// Maximum bytes collected from stdout or stderr (defaults to 1 MB).
  let maxOutputSize: Int

  init(maxOutputSize: Int = AuthHTTPClient.maxResponseSize) {
    self.maxOutputSize = maxOutputSize
  }

  private struct ProcessState: Sendable {
    var pid: Int32? = nil
    var finished = false
    var cancelled = false
    var timedOut = false
  }

  private final class ProcessStateBox: Sendable {
    let state = Mutex<ProcessState>(ProcessState())

    func markCancelledAndFetchPID() -> Int32? {
      state.withLock { state in
        state.cancelled = true
        guard !state.finished, let pid = state.pid, pid > 0 else {
          return nil
        }
        return pid
      }
    }

    func markTimedOutAndFetchPID() -> Int32? {
      state.withLock { state in
        guard !state.finished else {
          return nil
        }
        state.timedOut = true
        guard let pid = state.pid, pid > 0 else {
          return nil
        }
        return pid
      }
    }
  }

  private final class OutputBox: Sendable {
    struct Capture: Sendable {
      var data = Data()
      var exceededLimit = false
    }

    let capture = Mutex<Capture>(Capture())
  }

  @concurrent
  func run(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: Duration
  ) async throws -> ExecutableResult {
    try Task.checkCancellation()
    let executableURL = try CommandLineParser.resolveExecutableURL(
      executable,
      environment: environment
    )

    let stateBox = ProcessStateBox()
    let maxBytes = self.maxOutputSize

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          Self.executeProcess(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            timeout: timeout,
            maxBytes: maxBytes,
            stateBox: stateBox,
            continuation: continuation
          )
        }
      }
    } onCancel: {
      if let pid = stateBox.markCancelledAndFetchPID() {
        Self.terminateProcess(pid: pid, stateBox: stateBox)
      }
    }
  }

  private static func executeProcess(
    executableURL: URL,
    arguments: [String],
    environment: [String: String],
    timeout: Duration,
    maxBytes: Int,
    stateBox: ProcessStateBox,
    continuation: CheckedContinuation<ExecutableResult, any Error>
  ) {
    let alreadyCancelled = stateBox.state.withLock { $0.cancelled }
    if alreadyCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }

    let process = Process()
    process.executableURL = executableURL
    process.arguments = arguments
    process.environment = environment

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    do {
      try process.run()
    } catch {
      try? stdoutPipe.fileHandleForReading.close()
      try? stdoutPipe.fileHandleForWriting.close()
      try? stderrPipe.fileHandleForReading.close()
      try? stderrPipe.fileHandleForWriting.close()
      continuation.resume(
        throwing: ExecutableError.launchFailed(error.localizedDescription)
      )
      return
    }

    // Close write ends in the parent so readers observe EOF when the child exits.
    try? stdoutPipe.fileHandleForWriting.close()
    try? stderrPipe.fileHandleForWriting.close()

    // Duplicate read FDs as Sendable Int32 values and close the Pipe handles on this thread so
    // non-Sendable FileHandle instances never cross concurrency boundaries.
    let stdoutFD = dup(stdoutPipe.fileHandleForReading.fileDescriptor)
    let stderrFD = dup(stderrPipe.fileHandleForReading.fileDescriptor)
    try? stdoutPipe.fileHandleForReading.close()
    try? stderrPipe.fileHandleForReading.close()

    guard stdoutFD >= 0, stderrFD >= 0 else {
      if stdoutFD >= 0 { _ = close(stdoutFD) }
      if stderrFD >= 0 { _ = close(stderrFD) }
      process.terminate()
      process.waitUntilExit()
      continuation.resume(
        throwing: ExecutableError.launchFailed("Failed to duplicate pipe file descriptors")
      )
      return
    }

    let pid = process.processIdentifier
    let terminateImmediately = stateBox.state.withLock { state -> Bool in
      state.pid = pid
      return state.cancelled
    }
    if terminateImmediately {
      Self.terminateProcess(pid: pid, stateBox: stateBox)
    }

    let timeoutItem = DispatchWorkItem {
      if let runningPID = stateBox.markTimedOutAndFetchPID() {
        Self.terminateProcess(pid: runningPID, stateBox: stateBox)
      }
    }
    let timeoutNanoseconds = Self.nanoseconds(for: timeout)
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + .nanoseconds(timeoutNanoseconds),
      execute: timeoutItem
    )

    let stdoutBox = OutputBox()
    let stderrBox = OutputBox()
    let drainGroup = DispatchGroup()

    if stdoutFD >= 0 {
      drainGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        defer { drainGroup.leave() }
        Self.drainFD(stdoutFD, maxBytes: maxBytes, into: stdoutBox)
      }
    }
    if stderrFD >= 0 {
      drainGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        defer { drainGroup.leave() }
        Self.drainFD(stderrFD, maxBytes: maxBytes, into: stderrBox)
      }
    }

    process.waitUntilExit()
    timeoutItem.cancel()
    drainGroup.wait()

    let finalState = stateBox.state.withLock { state -> ProcessState in
      state.finished = true
      state.pid = nil
      return state
    }

    if finalState.cancelled {
      continuation.resume(throwing: CancellationError())
      return
    }
    if finalState.timedOut {
      continuation.resume(throwing: ExecutableError.timedOut(timeout))
      return
    }

    let stdoutCapture = stdoutBox.capture.withLock { $0 }
    let stderrCapture = stderrBox.capture.withLock { $0 }
    if stdoutCapture.exceededLimit {
      continuation.resume(
        throwing: CredentialsError.parseError(
          "External account executable stdout exceeded maximum allowed size of \(maxBytes) bytes"
        )
      )
      return
    }

    continuation.resume(
      returning: ExecutableResult(
        exitCode: process.terminationStatus,
        stdout: stdoutCapture.data,
        stderr: stderrCapture.data
      )
    )
  }

  /// Reads up to `maxBytes` from `fd` and drains any remaining bytes so the child never blocks on
  /// a full pipe buffer.
  private static func drainFD(_ fd: Int32, maxBytes: Int, into box: OutputBox) {
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }

    var collected = Data()
    var exceeded = false
    let chunkSize = 16 * 1024

    while true {
      guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
        break
      }
      if !exceeded {
        if collected.count + chunk.count > maxBytes {
          exceeded = true
          collected.removeAll(keepingCapacity: false)
        } else {
          collected.append(chunk)
        }
      }
    }

    box.capture.withLock { capture in
      capture.data = collected
      capture.exceededLimit = exceeded
    }
  }

  private static func nanoseconds(for duration: Duration) -> Int {
    let (seconds, attoseconds) = duration.components
    let nanosFromSeconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
    guard !nanosFromSeconds.overflow else {
      return Int.max
    }
    let total = nanosFromSeconds.partialValue + (attoseconds / 1_000_000_000)
    return Int(min(max(total, 0), Int64(Int.max)))
  }

  private static func terminateProcess(pid: Int32, stateBox: ProcessStateBox) {
    Self.sendSignal(SIGTERM, to: pid)
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(100)) {
      let stillRunning = stateBox.state.withLock { state in
        !state.finished && state.pid == pid
      }
      if stillRunning {
        Self.sendSignal(SIGKILL, to: pid)
      }
    }
  }

  private static func sendSignal(_ signal: Int32, to pid: Int32) {
    #if canImport(Darwin)
      _ = Darwin.kill(pid, signal)
    #elseif canImport(Glibc)
      _ = Glibc.kill(pid, signal)
    #elseif canImport(Musl)
      _ = Musl.kill(pid, signal)
    #endif
  }
}
