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

import GoogleGax
import Synchronization
import Testing
@testable import GoogleCloudStorage

private struct FixedTestBackoff: BackoffPolicy {
  let delay: Duration
  func backoffDelay(for state: RetryState) -> Duration { delay }
}

@Suite struct LimitedElapsedTimeResumePolicyTests {
  private func transientError() -> RequestError {
    RequestError.http(HTTPDetails(statusCode: 503, headers: []))
  }

  @Test func onErrorBoundsTimeAndPreservesUnderlyingError() {
    let clock = TestClock()
    let policy = MockResumePolicy<Void>(onError: { _, e in .resume(e) }).withTimeLimit(.seconds(60))
    let start = clock.now()
    let error = transientError()

    // Before expiry, delegates to inner policy (.resume).
    clock.advance(by: .seconds(50))
    let beforeResult = StorageClockContext.$current.withValue(clock) {
      policy.onError(state: ResumeState(start: start), error: error)
    }
    #expect(beforeResult == .resume(error))

    // At/after expiry, returns .exhausted(.elapsedTime(maximumDuration: 60s, underlyingError: 503)).
    clock.advance(by: .seconds(10))
    let atLimitResult = StorageClockContext.$current.withValue(clock) {
      policy.onError(state: ResumeState(start: start), error: error)
    }
    guard case .exhausted(.exhausted(.elapsedTime(let maxDuration, let underlying))) = atLimitResult
    else {
      Issue.record("Expected .exhausted(.exhausted(.elapsedTime)), got \(atLimitResult)")
      return
    }
    #expect(maxDuration == .seconds(60))
    if case .http(let details) = underlying {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected underlying 503 error, got \(String(describing: underlying))")
    }
  }

  @Test func innerPermanentAndExhaustedPassThroughAfterExpiry() {
    let clock = TestClock()
    let start = clock.now()
    let error = transientError()
    clock.advance(by: .seconds(120))

    let permanentPolicy = MockResumePolicy<Void>(onError: { _, e in .permanent(e) })
      .withTimeLimit(.seconds(60))
    let permanentResult = StorageClockContext.$current.withValue(clock) {
      permanentPolicy.onError(state: ResumeState(start: start), error: error)
    }
    #expect(permanentResult == .permanent(error))

    let exhaustedPolicy = MockResumePolicy<Void>(onError: { _, e in .exhausted(e) })
      .withTimeLimit(.seconds(60))
    let exhaustedResult = StorageClockContext.$current.withValue(clock) {
      exhaustedPolicy.onError(state: ResumeState(start: start), error: error)
    }
    if case .exhausted(.http(let details)) = exhaustedResult {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected inner .exhausted(.http(503)), got \(exhaustedResult)")
    }
  }

  struct RemainingTimeCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let innerRemaining: Duration?
    let limit: Duration
    let advanceBy: Duration
    let expectedRemaining: Duration
  }

  @Test(arguments: [
    RemainingTimeCase(
      testDescription: "inner nil returns local remaining",
      innerRemaining: nil,
      limit: .seconds(60),
      advanceBy: .seconds(50),
      expectedRemaining: .seconds(10)
    ),
    RemainingTimeCase(
      testDescription: "inner longer returns local remaining",
      innerRemaining: .seconds(30),
      limit: .seconds(60),
      advanceBy: .seconds(55),
      expectedRemaining: .seconds(5)
    ),
    RemainingTimeCase(
      testDescription: "inner shorter returns inner remaining",
      innerRemaining: .seconds(2),
      limit: .seconds(60),
      advanceBy: .seconds(5),
      expectedRemaining: .seconds(2)
    ),
    RemainingTimeCase(
      testDescription: "expired local returns zero even when inner is longer",
      innerRemaining: .seconds(30),
      limit: .seconds(60),
      advanceBy: .seconds(65),
      expectedRemaining: .zero
    ),
  ])
  func remainingTimeReturnsMinOfLocalAndInner(_ testCase: RemainingTimeCase) {
    let clock = TestClock()
    let start = clock.now()
    let policy = MockResumePolicy<Void>(remainingTime: { _ in testCase.innerRemaining })
      .withTimeLimit(testCase.limit)
    clock.advance(by: testCase.advanceBy)

    let remaining = StorageClockContext.$current.withValue(clock) {
      policy.remainingTime(state: ResumeState(start: start))
    }
    #expect(remaining == testCase.expectedRemaining)
  }

  @Test func onProgressForwardsToInnerAndPreservesStart() {
    let clock = TestClock()
    let start = clock.now()
    let policy = AlwaysResume<Void>.unbounded().withTimeLimit(.seconds(60))
    var state = ResumeState(consecutiveErrorCount: 3, totalResumeCount: 2, start: start)

    clock.advance(by: .seconds(25))
    StorageClockContext.$current.withValue(clock) {
      policy.onProgress(state: &state)
    }

    #expect(state.consecutiveErrorCount == 0)
    #expect(state.totalResumeCount == 2)
    #expect(state.lastProgressTime == start + .seconds(25))
    #expect(state.start == start)
  }

  @Test func composesWithStopOnConsecutiveErrorsAndLimitedTotalResumes() {
    let clock = TestClock()
    let start = clock.now()
    let error = transientError()

    // StopOnConsecutiveErrors(3) inside withTimeLimit(60s): hits consecutive limit before 60s.
    let consecutivePolicy = StorageResumePolicy<Void>.defaultPolicy.withTimeLimit(.seconds(60))
    var consecutiveState = ResumeState(consecutiveErrorCount: 3, start: start)
    let consecutiveResult = StorageClockContext.$current.withValue(clock) {
      consecutivePolicy.onError(state: consecutiveState, error: error)
    }
    if case .exhausted(.http(let details)) = consecutiveResult {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected inner StopOnConsecutiveErrors exhaustion, got \(consecutiveResult)")
    }

    // Resetting progress before 60s lets resumes continue until 60s expires.
    StorageClockContext.$current.withValue(clock) {
      consecutivePolicy.onProgress(state: &consecutiveState)
    }
    #expect(consecutiveState.consecutiveErrorCount == 0)
    clock.advance(by: .seconds(60))
    let expiredResult = StorageClockContext.$current.withValue(clock) {
      consecutivePolicy.onError(state: consecutiveState, error: error)
    }
    if case .exhausted(.exhausted(.elapsedTime(let maxDuration, _))) = expiredResult {
      #expect(maxDuration == .seconds(60))
    } else {
      Issue.record("Expected elapsedTime exhaustion after 60s, got \(expiredResult)")
    }

    // LimitedTotalResumes(2) inside withTimeLimit(60s): hits total limit at t=0.
    let totalClock = TestClock()
    let totalPolicy = AlwaysResume<Void>.unbounded().withTotalResumeLimit(2)
      .withTimeLimit(.seconds(60))
    let totalState = ResumeState(totalResumeCount: 2, start: totalClock.now())
    let totalResult = StorageClockContext.$current.withValue(totalClock) {
      totalPolicy.onError(state: totalState, error: error)
    }
    if case .exhausted(.http(let details)) = totalResult {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected LimitedTotalResumes exhaustion, got \(totalResult)")
    }
  }

  @Test func resumeLoopBoundsTotalElapsedTimeWithTimeLimit() async throws {
    let clock = TestClock()
    let policy = AlwaysResume<Void>.unbounded().withTimeLimit(.seconds(10))
    let loop = _ResumeLoop(
      resumePolicy: policy, backoffPolicy: FixedTestBackoff(delay: .seconds(2)), clock: clock)
    let attempts = Mutex<Int>(0)
    let start = clock.now()

    let task = Task {
      var state = ResumeState(start: start)
      return try await loop.run(state: &state) { _ in
        attempts.withLock { $0 += 1 }
        throw self.transientError()
      }
    }

    // 5 transient errors * 2s backoff = 10s elapsed -> pre-attempt check stops before attempt 6.
    for _ in 0..<5 {
      await clock.sleeperWaiting()
      clock.advance(by: .seconds(2))
    }

    do {
      _ = try await task.value
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(let maxDuration, let underlying)) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      #expect(maxDuration == nil)
      if case .http(let details) = underlying {
        #expect(details.statusCode == 503)
      } else {
        Issue.record("Expected underlying 503 error, got \(String(describing: underlying))")
      }
    }
    #expect(attempts.withLock { $0 } == 5)

    // When an attempt itself runs past the time limit, LimitedElapsedTime.onError sets maxDuration.
    let clock2 = TestClock()
    let loop2 = _ResumeLoop(
      resumePolicy: AlwaysResume<Void>.unbounded().withTimeLimit(.seconds(10)),
      backoffPolicy: FixedTestBackoff(delay: .zero),
      clock: clock2
    )
    var state2 = ResumeState(start: clock2.now())
    do {
      _ = try await loop2.run(state: &state2) { _ in
        clock2.advance(by: .seconds(10))
        throw self.transientError()
      }
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(let maxDuration, let underlying)) = error
      else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      #expect(maxDuration == .seconds(10))
      if case .http(let details) = underlying {
        #expect(details.statusCode == 503)
      } else {
        Issue.record("Expected underlying 503 error, got \(String(describing: underlying))")
      }
    }
  }

  @Test func resumeLoopThrowsImmediatelyWithoutCallingAttemptWhenExpired() async {
    let clock = TestClock()
    let start = clock.now()
    clock.advance(by: .seconds(10))

    let policy = AlwaysResume<Void>.unbounded().withTimeLimit(.seconds(10))
    let loop = _ResumeLoop(
      resumePolicy: policy, backoffPolicy: FixedTestBackoff(delay: .zero), clock: clock)
    let attempts = Mutex<Int>(0)
    var state = ResumeState(start: start)

    do {
      _ = try await loop.run(state: &state) { _ in
        attempts.withLock { $0 += 1 }
        return "unreachable"
      }
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime(_, let underlying)) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
      #expect(underlying == nil)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    #expect(attempts.withLock { $0 } == 0)
  }

  @Test func equatable() {
    let a = NeverResume<Void>().withTimeLimit(.seconds(30))
    let b = NeverResume<Void>().withTimeLimit(.seconds(30))
    #expect(a == b)
    let c = NeverResume<Void>().withTimeLimit(.seconds(60))
    #expect(a != c)
  }
}
