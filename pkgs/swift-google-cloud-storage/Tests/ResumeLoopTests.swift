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
import GoogleGax
@testable import GoogleCloudStorage
import GoogleRpc
import Synchronization
import Testing

private struct MockBackoff: BackoffPolicy {
  var delay: Duration = .zero
  func backoffDelay(for state: RetryState) -> Duration { delay }
}

@Suite struct ResumeLoopTests {
  private func permanentError() -> RequestError {
    RequestError.service(ServiceError(code: Code.permissionDenied, message: "permission denied"))
  }

  private func transientError() -> RequestError {
    RequestError.http(HTTPDetails(statusCode: 503, headers: []))
  }

  @Test func immediateSuccess() async throws {
    let loop = _ResumeLoop(
      resumePolicy: AlwaysResume<Void>.unbounded().stopOnConsecutiveErrors(),
      backoffPolicy: MockBackoff()
    )

    let response = try await loop.run(
      attempt: { _ in "success" },
      sleep: { _ in }
    )

    #expect(response == "success")
  }

  @Test func transientFailureThenSuccess() async throws {
    let loop = _ResumeLoop(
      resumePolicy: AlwaysResume<Void>.unbounded().stopOnConsecutiveErrors(3),
      backoffPolicy: MockBackoff(delay: .milliseconds(10))
    )

    let attempts = Mutex<Int>(0)
    var state = ResumeState()

    let response = try await loop.run(
      state: &state,
      attempt: { _ in
        let count = attempts.withLock { count in
          count += 1
          return count
        }
        if count < 3 {
          throw self.transientError()
        }
        return "success"
      },
      sleep: { _ in }
    )

    #expect(response == "success")
    #expect(state.consecutiveErrorCount == 2)
    #expect(state.totalResumeCount == 2)
  }

  @Test func permanentErrorThrows() async throws {
    let loop = _ResumeLoop(
      resumePolicy: NeverResume<Void>(),
      backoffPolicy: MockBackoff()
    )

    var state = ResumeState()
    let err = permanentError()

    await #expect(throws: RequestError.self) {
      try await loop.run(
        state: &state,
        attempt: { _ in
          throw err
        },
        sleep: { _ in }
      )
    }
  }

  @Test func exhaustedConsecutiveErrorsThrows() async throws {
    let loop = _ResumeLoop(
      resumePolicy: AlwaysResume<Void>.unbounded().stopOnConsecutiveErrors(2),
      backoffPolicy: MockBackoff()
    )

    var state = ResumeState()
    let err = transientError()

    await #expect(throws: RequestError.self) {
      try await loop.run(
        state: &state,
        attempt: { _ in
          throw err
        },
        sleep: { _ in }
      )
    }

    #expect(state.consecutiveErrorCount == 2)
    #expect(state.totalResumeCount == 2)
  }

  @Test func handleErrorAndProgress() async throws {
    let loop = _ResumeLoop(
      resumePolicy: AlwaysResume<Void>.unbounded().stopOnConsecutiveErrors(2),
      backoffPolicy: MockBackoff(delay: .milliseconds(10))
    )

    var state = ResumeState()
    let sleepCount = Mutex<Int>(0)

    // 1st transient error handled
    try await loop.handleError(
      state: &state, error: transientError(),
      sleep: { _ in
        sleepCount.withLock { $0 += 1 }
      })
    #expect(state.consecutiveErrorCount == 1)
    #expect(state.totalResumeCount == 1)
    #expect(sleepCount.withLock { $0 } == 1)

    // Making progress resets consecutive error count
    loop.onProgress(state: &state)
    #expect(state.consecutiveErrorCount == 0)
    #expect(state.totalResumeCount == 1)

    // Error after progress is now count 1
    try await loop.handleError(
      state: &state, error: transientError(),
      sleep: { _ in
        sleepCount.withLock { $0 += 1 }
      })
    #expect(state.consecutiveErrorCount == 1)
    #expect(state.totalResumeCount == 2)
  }

  @Test(arguments: [Duration.zero, Duration.seconds(-1)])
  func preAttemptExpiredThrowsWithoutInvokingAttempt(remaining: Duration) async throws {
    let policy = MockResumePolicy<Void>(remainingTime: { _ in remaining })
    let loop = _ResumeLoop(resumePolicy: policy, backoffPolicy: MockBackoff())
    let attempts = Mutex<Int>(0)
    var state = ResumeState()

    do {
      _ = try await loop.run(
        state: &state,
        attempt: { _ in
          attempts.withLock { $0 += 1 }
          return "unreachable"
        },
        sleep: { _ in }
      )
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(let maxDuration, let underlying)) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      #expect(maxDuration == nil)
      #expect(underlying == nil)
    }
    #expect(attempts.withLock { $0 } == 0)
  }

  @Test func preAttemptExpiredPreservesLastError() async throws {
    let remainingValues = Mutex<[Duration]>([.seconds(5), .zero])
    let policy = MockResumePolicy<Void>(
      onError: { _, error in .resume(error) },
      remainingTime: { _ in
        remainingValues.withLock { values in
          values.isEmpty ? .zero : values.removeFirst()
        }
      }
    )
    let loop = _ResumeLoop(resumePolicy: policy, backoffPolicy: MockBackoff())
    let attempts = Mutex<Int>(0)
    var state = ResumeState()

    do {
      _ = try await loop.run(
        state: &state,
        attempt: { _ in
          attempts.withLock { $0 += 1 }
          throw self.transientError()
        },
        sleep: { _ in }
      )
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(_, let underlying)) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      guard case .http(let details) = underlying else {
        Issue.record("Expected underlying HTTP error, got \(String(describing: underlying))")
        return
      }
      #expect(details.statusCode == 503)
    }
    #expect(attempts.withLock { $0 } == 1)
  }

  @Test func exhaustedErrorShortCircuitsEvenWithAlwaysResume() async throws {
    let loop = _ResumeLoop(
      resumePolicy: AlwaysResume<Void>.unbounded(),
      backoffPolicy: MockBackoff(delay: .seconds(5))
    )
    var state = ResumeState()
    let exhaustedError = RequestError.exhausted(
      .elapsedTime(maximumDuration: .seconds(30), underlyingError: transientError())
    )
    let sleepCount = Mutex<Int>(0)
    let attempts = Mutex<Int>(0)

    do {
      _ = try await loop.run(
        state: &state,
        attempt: { _ in
          attempts.withLock { $0 += 1 }
          throw exhaustedError
        },
        sleep: { _ in
          sleepCount.withLock { $0 += 1 }
        }
      )
      Issue.record("Expected exhaustedError to short-circuit")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(let maxDuration, let underlying)) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      #expect(maxDuration == .seconds(30))
      if case .http(let details) = underlying {
        #expect(details.statusCode == 503)
      } else {
        Issue.record("Expected underlying 503 error, got \(String(describing: underlying))")
      }
    }

    #expect(attempts.withLock { $0 } == 1)
    #expect(sleepCount.withLock { $0 } == 0)
    #expect(state.consecutiveErrorCount == 0)
    #expect(state.totalResumeCount == 0)
  }

  @Test(arguments: [
    (Duration.seconds(2), Duration.seconds(5)),
    (Duration.zero, Duration.zero),
  ])
  func handleErrorAttributesExpiryWhenRemainingTimeInsufficient(
    remaining: Duration,
    backoffDelay: Duration
  ) async throws {
    let policy = MockResumePolicy<Void>(
      onError: { _, error in .resume(error) },
      remainingTime: { _ in remaining }
    )
    let loop = _ResumeLoop(
      resumePolicy: policy,
      backoffPolicy: MockBackoff(delay: backoffDelay)
    )
    var state = ResumeState()
    let sleepCount = Mutex<Int>(0)

    do {
      try await loop.handleError(
        state: &state,
        error: transientError(),
        sleep: { _ in
          sleepCount.withLock { $0 += 1 }
        }
      )
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(_, let underlying)) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      guard case .http(let details) = underlying else {
        Issue.record("Expected underlying HTTP 503, got \(String(describing: underlying))")
        return
      }
      #expect(details.statusCode == 503)
    }

    #expect(sleepCount.withLock { $0 } == 0)
  }

  @Test func storageClockContextPropagatesToResumePolicyAndSleep() async throws {
    final class ClockObservingPolicy: ResumePolicy {
      let observedInOnError = Mutex<[ContinuousClock.Instant?]>([])
      let observedInRemainingTime = Mutex<[ContinuousClock.Instant?]>([])

      func onError(state: ResumeState<Void>, error: RequestError) -> ResumeResult {
        observedInOnError.withLock { $0.append(StorageClockContext.current?.now()) }
        return .resume(error)
      }

      func remainingTime(state: ResumeState<Void>) -> Duration? {
        observedInRemainingTime.withLock { $0.append(StorageClockContext.current?.now()) }
        return .seconds(30)
      }
    }

    let clock = TestClock()
    let initialNow = clock.now()
    let policy = ClockObservingPolicy()
    let loop = _ResumeLoop(
      resumePolicy: policy,
      backoffPolicy: MockBackoff(delay: .seconds(5)),
      clock: clock
    )

    let attempts = Mutex<Int>(0)
    let observedInAttempt = Mutex<[ContinuousClock.Instant?]>([])
    let task = Task {
      var state = ResumeState(start: initialNow)
      _ = try await loop.run(state: &state) { _ in
        observedInAttempt.withLock { $0.append(StorageClockContext.current?.now()) }
        let count = attempts.withLock { count in
          count += 1
          return count
        }
        if count == 1 {
          throw self.transientError()
        }
        return "done"
      }
      loop.onProgress(state: &state)
      return state.lastProgressTime
    }

    // Wait deterministically for the 5s backoff sleep to register on TestClock.
    await clock.sleeperWaiting()
    #expect(policy.observedInOnError.withLock { $0 } == [initialNow])
    #expect(policy.observedInRemainingTime.withLock { $0 }.allSatisfy { $0 == initialNow })

    // Advance virtual time by 5s so the second attempt runs at initialNow + 5s.
    clock.advance(by: .seconds(5))
    let recordedProgressTime = try await task.value

    #expect(attempts.withLock { $0 } == 2)
    #expect(observedInAttempt.withLock { $0 } == [initialNow, initialNow + .seconds(5)])
    #expect(recordedProgressTime == initialNow + .seconds(5))
    #expect(StorageClockContext.current == nil)
  }
}
