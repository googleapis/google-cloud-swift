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
/// Launches child processes off the Swift cooperative thread pool with `stdin` redirected to
/// `/dev/null`, drains `stdout` and `stderr` asynchronously via `DispatchIO` (keeping `Pipe`'s
/// `FD_CLOEXEC` descriptors intact without blocking worker threads), retains at most
/// `maxOutputSize` bytes of `stderr` while rejecting oversized `stdout` with
/// `CredentialsError.parseError`, and sends `SIGTERM` (escalating to `SIGKILL` after 100 ms) on
/// timeout or Swift `Task` cancellation without using `@unchecked Sendable`.
struct ProcessExecutableRunner: ExecutableRunner {
  /// Default maximum bytes collected from stdout or stderr (1 MB).
  static let defaultMaxOutputSize = 1024 * 1024

  /// Maximum bytes collected from stdout or stderr (defaults to 1 MB).
  let maxOutputSize: Int

  init(maxOutputSize: Int = Self.defaultMaxOutputSize) {
    precondition(maxOutputSize > 0, "maxOutputSize must be positive")
    self.maxOutputSize = maxOutputSize
  }

  @concurrent
  func run(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: Duration
  ) async throws -> ExecutableResult {
    #if os(macOS) || canImport(Glibc) || canImport(Musl) || canImport(Android)
      try Task.checkCancellation()
      let executableURL = try CommandLineParser.resolveExecutableURL(
        executable,
        environment: environment
      )
      guard timeout > .zero else {
        throw ExecutableError.timedOut(timeout)
      }

      let coordinator = RunCoordinator(maxBytes: self.maxOutputSize, timeout: timeout)
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          coordinator.start(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            continuation: continuation
          )
        }
      } onCancel: {
        coordinator.cancel()
      }
    #else
      throw CredentialsError.notSupported(
        "Executable credential sources are not supported on this platform"
      )
    #endif
  }

  #if os(macOS) || canImport(Glibc) || canImport(Musl) || canImport(Android)
    /// Event-driven state machine coordinating a single subprocess execution, its `DispatchIO`
    /// pipe channels, timeout timer, and Swift `Task` cancellation.
    private final class RunCoordinator: Sendable {
      private struct PipeCapture {
        var data = Data()
        var exceededLimit = false
        var done = false
        var handle: FileHandle? = nil
        var channel: DispatchIO? = nil
      }

      private struct State {
        var pid: Int32? = nil
        var processExited = false
        var exitCode: Int32 = 0
        var cancelled = false
        var timedOut = false
        var terminationStarted = false
        var finished = false
        var pipeReadError: Int32? = nil
        var stdout = PipeCapture()
        var stderr = PipeCapture()
        var timeoutTask: Task<Void, Never>? = nil
        var killEscalationTask: Task<Void, Never>? = nil
        var continuation: CheckedContinuation<ExecutableResult, any Error>? = nil
      }

      private let maxBytes: Int
      private let timeout: Duration
      private let state = Mutex<State>(State())

      init(maxBytes: Int, timeout: Duration) {
        self.maxBytes = maxBytes
        self.timeout = timeout
      }

      func start(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        continuation: CheckedContinuation<ExecutableResult, any Error>
      ) {
        let earlyCancelled = state.withLock { state -> Bool in
          if state.cancelled {
            state.finished = true
            return true
          }
          state.continuation = continuation
          return false
        }
        if earlyCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }

        let ioQueue = DispatchQueue(label: "com.google.cloud.swift.auth.executable-runner")
        ioQueue.async { [self] in
          self.launchProcess(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            ioQueue: ioQueue
          )
        }
      }

      func cancel() {
        let (channelsToStop, completion) = state.withLock {
          state -> (
            [DispatchIO],
            (CheckedContinuation<ExecutableResult, any Error>, Result<ExecutableResult, any Error>)?
          ) in
          guard !state.finished else {
            return ([], nil)
          }
          state.cancelled = true
          self.startTerminationLocked(&state)
          let channels = self.abortChannelsLocked(&state)
          let completion = self.tryCompleteLocked(&state)
          return (channels, completion)
        }
        for channel in channelsToStop {
          channel.close(flags: .stop)
        }
        if let (continuation, result) = completion {
          continuation.resume(with: result)
        }
      }

      private func launchProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        ioQueue: DispatchQueue
      ) {
        let (shouldAbort, earlyContinuation) = state.withLock {
          state -> (Bool, CheckedContinuation<ExecutableResult, any Error>?) in
          guard state.cancelled || state.finished else {
            return (false, nil)
          }
          state.finished = true
          let cont = state.continuation
          state.continuation = nil
          return (true, cont)
        }
        if shouldAbort {
          earlyContinuation?.resume(throwing: CancellationError())
          return
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [self] terminated in
          let status: Int32
          if terminated.terminationReason == .uncaughtSignal {
            status = 128 + terminated.terminationStatus
          } else {
            status = terminated.terminationStatus
          }
          terminated.terminationHandler = nil
          self.handleProcessExit(status: status)
        }

        do {
          try process.run()
        } catch {
          process.terminationHandler = nil
          try? stdoutPipe.fileHandleForReading.close()
          try? stdoutPipe.fileHandleForWriting.close()
          try? stderrPipe.fileHandleForReading.close()
          try? stderrPipe.fileHandleForWriting.close()
          let continuation = state.withLock {
            state -> CheckedContinuation<ExecutableResult, any Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            let cont = state.continuation
            state.continuation = nil
            return cont
          }
          continuation?.resume(
            throwing: ExecutableError.launchFailed(String(describing: error))
          )
          return
        }

        // Close write ends in the parent so readers observe EOF when the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stdoutChannel = DispatchIO(
          type: .stream,
          fileDescriptor: stdoutHandle.fileDescriptor,
          queue: ioQueue
        ) { [self] _ in
          self.closePipeHandle(isStdout: true)
        }
        stdoutChannel.setLimit(lowWater: 1)

        let stderrChannel = DispatchIO(
          type: .stream,
          fileDescriptor: stderrHandle.fileDescriptor,
          queue: ioQueue
        ) { [self] _ in
          self.closePipeHandle(isStdout: false)
        }
        stderrChannel.setLimit(lowWater: 1)

        let pid = process.processIdentifier
        let (channelsToStop, completion) = state.withLock {
          state -> (
            [DispatchIO],
            (CheckedContinuation<ExecutableResult, any Error>, Result<ExecutableResult, any Error>)?
          ) in
          state.stdout.handle = stdoutHandle
          state.stdout.channel = stdoutChannel
          state.stderr.handle = stderrHandle
          state.stderr.channel = stderrChannel

          // Only record the PID if terminationHandler has not already run and reaped the child.
          if !state.processExited {
            state.pid = pid
          }

          if state.cancelled {
            self.startTerminationLocked(&state)
            let channels = self.abortChannelsLocked(&state)
            return (channels, self.tryCompleteLocked(&state))
          }

          if !state.finished {
            let timeoutDuration = self.timeout
            state.timeoutTask = Task { [self] in
              do {
                try await Task.sleep(for: timeoutDuration)
              } catch {
                return
              }
              self.handleTimeout()
            }
          }
          return ([], self.tryCompleteLocked(&state))
        }

        if !channelsToStop.isEmpty {
          for channel in channelsToStop {
            channel.close(flags: .stop)
          }
        } else {
          stdoutChannel.read(offset: 0, length: Int.max, queue: ioQueue) {
            [self] done, data, error in
            self.handlePipeData(isStdout: true, data: data, done: done, error: error)
          }
          stderrChannel.read(offset: 0, length: Int.max, queue: ioQueue) {
            [self] done, data, error in
            self.handlePipeData(isStdout: false, data: data, done: done, error: error)
          }
        }

        if let (continuation, result) = completion {
          continuation.resume(with: result)
        }
      }

      private func handlePipeData(isStdout: Bool, data: DispatchData?, done: Bool, error: Int32) {
        let (channelToClose, completion) = state.withLock {
          state -> (
            DispatchIO?,
            (CheckedContinuation<ExecutableResult, any Error>, Result<ExecutableResult, any Error>)?
          ) in
          if isStdout {
            if let data, !data.isEmpty, !state.finished, !state.cancelled, !state.timedOut,
              !state.stdout.exceededLimit
            {
              if data.count > self.maxBytes - state.stdout.data.count {
                state.stdout.exceededLimit = true
                state.stdout.data.removeAll(keepingCapacity: false)
              } else {
                state.stdout.data.append(Data(data))
              }
            }
            if error != 0, error != ECANCELED, !state.cancelled, !state.timedOut,
              !state.stdout.exceededLimit, state.pipeReadError == nil
            {
              state.pipeReadError = error
            }
            guard done else { return (nil, nil) }
            state.stdout.done = true
            let channel = state.stdout.channel
            state.stdout.channel = nil
            return (channel, self.tryCompleteLocked(&state))
          } else {
            if let data, !data.isEmpty, !state.finished, !state.cancelled, !state.timedOut,
              !state.stderr.exceededLimit
            {
              let remaining = self.maxBytes - state.stderr.data.count
              if data.count > remaining {
                state.stderr.exceededLimit = true
                if remaining > 0 {
                  state.stderr.data.append(Data(data.prefix(remaining)))
                }
              } else {
                state.stderr.data.append(Data(data))
              }
            }
            if error != 0, error != ECANCELED, !state.cancelled, !state.timedOut,
              !state.stderr.exceededLimit, state.pipeReadError == nil
            {
              state.pipeReadError = error
            }
            guard done else { return (nil, nil) }
            state.stderr.done = true
            let channel = state.stderr.channel
            state.stderr.channel = nil
            return (channel, self.tryCompleteLocked(&state))
          }
        }

        channelToClose?.close()
        if let (continuation, result) = completion {
          continuation.resume(with: result)
        }
      }

      private func handleProcessExit(status: Int32) {
        let (channelsToStop, completion) = state.withLock {
          state -> (
            [DispatchIO],
            (CheckedContinuation<ExecutableResult, any Error>, Result<ExecutableResult, any Error>)?
          ) in
          // Clear pid immediately once waitpid has reaped the child so neither timeout nor
          // SIGKILL escalation can signal a reaped (or OS-reused) PID while pipes finish draining.
          state.processExited = true
          state.exitCode = status
          state.pid = nil
          state.killEscalationTask?.cancel()
          state.killEscalationTask = nil

          // If cancelled or timed out, abort pipe reads immediately so orphaned grandchildren
          // holding stdout/stderr open cannot stall completion. On normal exit, keep timeoutTask
          // running until pipes reach EOF so background grandchildren are still bounded by timeout.
          let channels: [DispatchIO]
          if state.cancelled || state.timedOut {
            channels = self.abortChannelsLocked(&state)
          } else {
            channels = []
          }
          return (channels, self.tryCompleteLocked(&state))
        }

        for channel in channelsToStop {
          channel.close(flags: .stop)
        }
        if let (continuation, result) = completion {
          continuation.resume(with: result)
        }
      }

      private func handleTimeout() {
        let (channelsToStop, completion) = state.withLock {
          state -> (
            [DispatchIO],
            (CheckedContinuation<ExecutableResult, any Error>, Result<ExecutableResult, any Error>)?
          ) in
          guard !state.finished else {
            return ([], nil)
          }
          state.timedOut = true
          self.startTerminationLocked(&state)
          let channels = self.abortChannelsLocked(&state)
          return (channels, self.tryCompleteLocked(&state))
        }
        for channel in channelsToStop {
          channel.close(flags: .stop)
        }
        if let (continuation, result) = completion {
          continuation.resume(with: result)
        }
      }

      private func closePipeHandle(isStdout: Bool) {
        state.withLock { state in
          if isStdout {
            try? state.stdout.handle?.close()
            state.stdout.handle = nil
          } else {
            try? state.stderr.handle?.close()
            state.stderr.handle = nil
          }
        }
      }

      private func startTerminationLocked(_ state: inout State) {
        guard !state.processExited, !state.terminationStarted, let pid = state.pid, pid > 0 else {
          return
        }
        state.terminationStarted = true
        // Send SIGTERM while holding the lock so handleProcessExit cannot mark the child reaped
        // before kill() runs.
        Self.sendSignal(SIGTERM, to: pid)
        // On Linux, Foundation.Process launched from libdispatch worker threads can inherit
        // SIGTERM masked in SigBlk, and executables may trap or ignore SIGTERM. Escalate to
        // SIGKILL after a brief grace period if the child is still alive.
        state.killEscalationTask = Task { [self] in
          do {
            try await Task.sleep(for: .milliseconds(100))
          } catch {
            return
          }
          self.escalateToKill(expectedPID: pid)
        }
      }

      private func escalateToKill(expectedPID: Int32) {
        state.withLock { state in
          state.killEscalationTask = nil
          guard !state.processExited, state.pid == expectedPID else {
            return
          }
          Self.sendSignal(SIGKILL, to: expectedPID)
        }
      }

      private func abortChannelsLocked(_ state: inout State) -> [DispatchIO] {
        var channels: [DispatchIO] = []
        if let ch = state.stdout.channel {
          state.stdout.channel = nil
          channels.append(ch)
        }
        if let ch = state.stderr.channel {
          state.stderr.channel = nil
          channels.append(ch)
        }
        state.stdout.done = true
        state.stderr.done = true
        return channels
      }

      private func tryCompleteLocked(
        _ state: inout State
      ) -> (CheckedContinuation<ExecutableResult, any Error>, Result<ExecutableResult, any Error>)?
      {
        guard !state.finished, let continuation = state.continuation else {
          return nil
        }

        // On cancellation or timeout, resume immediately after initiating SIGTERM/SIGKILL and
        // aborting pipes so orphaned grandchildren (or Linux Foundation.Process's internal monitor
        // pipe inherited by grandchildren) cannot stall the caller. Keep `killEscalationTask`
        // alive until `handleProcessExit` fires so SIGTERM-ignoring children are still killed.
        let aborted = state.cancelled || state.timedOut
        let completedNormally = state.processExited && state.stdout.done && state.stderr.done
        guard aborted || completedNormally else {
          return nil
        }

        state.finished = true
        state.continuation = nil
        state.timeoutTask?.cancel()
        state.timeoutTask = nil
        if state.processExited {
          state.killEscalationTask?.cancel()
          state.killEscalationTask = nil
        }

        // Normative post-exit precedence:
        // 1. Swift Task cancellation -> CancellationError
        // 2. Execution timeout -> ExecutableError.timedOut
        // 3. Oversized stdout (even on non-zero exit) -> permanent CredentialsError.parseError
        // 4. Pipe I/O read failure -> retryable ExecutableError.launchFailed
        // 5. Captured exit status and bounded output -> ExecutableResult
        let result: Result<ExecutableResult, any Error>
        if state.cancelled {
          result = .failure(CancellationError())
        } else if state.timedOut {
          result = .failure(ExecutableError.timedOut(timeout))
        } else if state.stdout.exceededLimit {
          result = .failure(
            CredentialsError.parseError(
              "External account executable stdout exceeded maximum allowed size of \(maxBytes) bytes"
            )
          )
        } else if let readError = state.pipeReadError {
          result = .failure(
            ExecutableError.launchFailed("Failed to read executable output (errno \(readError))")
          )
        } else {
          result = .success(
            ExecutableResult(
              exitCode: state.exitCode,
              stdout: state.stdout.data,
              stderr: state.stderr.data
            )
          )
        }
        return (continuation, result)
      }

      private static func sendSignal(_ signal: Int32, to pid: Int32) {
        #if os(macOS)
          _ = Darwin.kill(pid, signal)
        #elseif canImport(Glibc)
          _ = Glibc.kill(pid, signal)
        #elseif canImport(Musl)
          _ = Musl.kill(pid, signal)
        #elseif canImport(Android)
          _ = Android.kill(pid, signal)
        #else
          #error("Unsupported POSIX platform for ProcessExecutableRunner signal delivery")
        #endif
      }
    }
  #endif
}
