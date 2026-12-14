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
package import GoogleGax

/// Runs a resume loop for long-running or multi-step operations (such as resumable uploads and downloads).
///
/// Unlike `_RetryLoop` which manages atomic single-RPC retries with `RetryPolicy`, `_ResumeLoop`
/// tracks forward progress and handles transient error recovery, session resumption,
/// and backoff across an entire operation using a `ResumePolicy` and `BackoffPolicy`.
package struct _ResumeLoop<Details: Sendable>: Sendable {
  package let resumePolicy: any ResumePolicy<Details>
  package let backoffPolicy: any BackoffPolicy
  let clock: any StorageClock

  /// Creates a new `_ResumeLoop` with the specified resume and backoff policies.
  package init(
    resumePolicy: any ResumePolicy<Details>,
    backoffPolicy: any BackoffPolicy
  ) {
    self.init(resumePolicy: resumePolicy, backoffPolicy: backoffPolicy, clock: SystemStorageClock())
  }

  init(
    resumePolicy: any ResumePolicy<Details>,
    backoffPolicy: any BackoffPolicy,
    clock: any StorageClock
  ) {
    self.resumePolicy = resumePolicy
    self.backoffPolicy = backoffPolicy
    self.clock = clock
  }

  private func withClockContext<T>(_ body: () throws -> T) rethrows -> T {
    clock is SystemStorageClock
      ? try body() : try StorageClockContext.$current.withValue(clock, operation: body)
  }

  private func withClockContext<T>(_ body: () async throws -> T) async rethrows -> T {
    clock is SystemStorageClock
      ? try await body() : try await StorageClockContext.$current.withValue(clock, operation: body)
  }

  /// Queries `resumePolicy.remainingTime(state:)` with `StorageClockContext` bound when needed.
  func remainingTime(state: ResumeState<Details>) -> Duration? {
    withClockContext { resumePolicy.remainingTime(state: state) }
  }

  /// Updates forward progress, resetting consecutive errors and updating the last progress timestamp.
  ///
  /// - Parameter state: The `ResumeState` to update.
  package func onProgress(state: inout ResumeState<Details>) {
    if clock is SystemStorageClock {
      resumePolicy.onProgress(state: &state)
    } else {
      StorageClockContext.$current.withValue(clock) { resumePolicy.onProgress(state: &state) }
    }
  }

  /// Handles an error encountered during a step of a resumable operation using `clock.sleep(for:)`.
  package func handleError(state: inout ResumeState<Details>, error: any Error) async throws {
    try await handleError(state: &state, error: error) { try await clock.sleep(for: $0) }
  }

  /// Handles an error encountered during a step of a resumable operation.
  ///
  /// Increments consecutive error and total resume counters in `state`, consults `resumePolicy`,
  /// and sleeps for the duration prescribed by `backoffPolicy` if the error is recoverable.
  ///
  /// - Parameters:
  ///   - state: The `ResumeState` to update.
  ///   - error: The error encountered.
  ///   - sleep: The sleep closure used to apply backoff delay.
  /// - Throws: The error if non-recoverable, or if the policy limits are exhausted.
  package func handleError(
    state: inout ResumeState<Details>,
    error: any Error,
    sleep: (Duration) async throws -> Void
  ) async throws {
    guard let requestError = error as? RequestError else {
      throw error
    }
    if case .io(let underlying) = requestError, underlying is CancellationError {
      throw CancellationError()
    }
    if Task.isCancelled {
      throw CancellationError()
    }
    if case .exhausted = requestError {
      throw requestError
    }
    state.consecutiveErrorCount += 1
    state.totalResumeCount += 1

    let (remainingTime, decision) = withClockContext {
      (
        resumePolicy.remainingTime(state: state),
        resumePolicy.onError(state: state, error: requestError)
      )
    }

    switch decision {
    case .permanent(let e), .exhausted(let e):
      throw e
    case .resume(let e):
      let retryState = RetryState().with {
        $0.attemptCount = state.consecutiveErrorCount
      }
      let delay = backoffPolicy.backoffDelay(for: retryState)
      if let remaining = remainingTime, remaining <= .zero || remaining < delay {
        throw RequestError.exhausted(.elapsedTime(underlyingError: e))
      }
      if delay > .zero {
        try await sleep(delay)
      }
    }
  }

  /// Runs an async attempt closure, retrying on recoverable errors according to the resume policy and backoff policy.
  ///
  /// - Parameters:
  ///   - state: The `ResumeState` updated across attempts.
  ///   - attempt: The closure to execute. It receives the remaining duration (if time-bounded).
  /// - Returns: The value returned by the successful attempt.
  /// - Throws: The error if non-recoverable or if the resume policy is exhausted.
  package func run<Response>(
    state: inout ResumeState<Details>,
    attempt: (_ remainingTime: Duration?) async throws -> Response
  ) async throws -> Response {
    try await run(
      state: &state, attempt: attempt,
      sleep: { (d: Duration) in try await clock.sleep(for: d) })
  }

  /// Runs an async attempt closure with a custom sleep function.
  package func run<Response>(
    state: inout ResumeState<Details>,
    attempt: (_ remainingTime: Duration?) async throws -> Response,
    sleep: (Duration) async throws -> Void
  ) async throws -> Response {
    var lastError: RequestError? = nil
    while true {
      let remainingTime = remainingTime(state: state)
      if let remaining = remainingTime, remaining <= .zero {
        throw RequestError.exhausted(.elapsedTime(underlyingError: lastError))
      }
      do {
        let response = try await withClockContext {
          try await attempt(remainingTime)
        }
        return response
      } catch {
        if let reqError = error as? RequestError {
          lastError = reqError
        }
        try await handleError(state: &state, error: error, sleep: sleep)
      }
    }
  }

  /// Runs an async attempt closure with a value-passed `ResumeState`.
  package func run<Response>(
    state: ResumeState<Details>,
    attempt: (_ remainingTime: Duration?) async throws -> Response
  ) async throws -> Response {
    var state = state
    return try await run(state: &state, attempt: attempt)
  }

  /// Runs an async attempt closure with a value-passed `ResumeState` and custom sleep function.
  package func run<Response>(
    state: ResumeState<Details>,
    attempt: (_ remainingTime: Duration?) async throws -> Response,
    sleep: (Duration) async throws -> Void
  ) async throws -> Response {
    var state = state
    return try await run(state: &state, attempt: attempt, sleep: sleep)
  }
}

extension _ResumeLoop where Details == Void {
  /// Runs an async attempt closure starting with a fresh default `ResumeState`.
  package func run<Response>(
    attempt: (_ remainingTime: Duration?) async throws -> Response
  ) async throws -> Response {
    var state = ResumeState()
    return try await run(state: &state, attempt: attempt)
  }

  /// Runs an async attempt closure starting with a fresh default `ResumeState` and custom sleep function.
  package func run<Response>(
    attempt: (_ remainingTime: Duration?) async throws -> Response,
    sleep: (Duration) async throws -> Void
  ) async throws -> Response {
    var state = ResumeState()
    return try await run(state: &state, attempt: attempt, sleep: sleep)
  }
}
