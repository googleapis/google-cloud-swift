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
import Testing

@_spi(GoogleCloudInternal) @testable import GoogleAuth

// MARK: - Mock Concurrency-Safe Token Provider Actor

private actor MockTokenProvider: TokenProvider {
  private var fetchCount = 0
  private var nextToken: AccessToken?
  private var nextError: (any Error)?
  private var fetchContinuations: [CheckedContinuation<Void, Never>] = []
  private var fetchIsStarted = false

  func configure(token: AccessToken?, error: (any Error)? = nil) {
    self.nextToken = token
    self.nextError = error
  }

  func fetchToken() async throws -> AccessToken {
    self.fetchCount += 1

    let continuationsToResume = self.fetchContinuations
    self.fetchContinuations.removeAll()

    if continuationsToResume.isEmpty {
      self.fetchIsStarted = true
    } else {
      self.fetchIsStarted = false
      for continuation in continuationsToResume {
        continuation.resume()
      }
    }

    if let error = self.nextError {
      throw error
    }
    guard let token = self.nextToken else {
      throw URLError(.unknown)
    }
    return token
  }

  /// Suspends the calling task until a fetch operation starts on this provider.
  /// If a fetch is already active, this returns immediately.
  ///
  /// ### Cooperative Continuation-Driven Waiting
  /// This method suspends the test thread by queuing a `CheckedContinuation` inside
  /// `fetchContinuations`. When the production code triggers `fetchToken()`, it registers
  /// the fetch event and resumes all pending fetch continuations in the queue, allowing the
  /// test thread to wake up and proceed deterministically.
  func fetcherWaiting() async {
    if fetchIsStarted {
      fetchIsStarted = false
      return
    }

    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      if fetchIsStarted {
        fetchIsStarted = false
        continuation.resume()
      } else {
        self.fetchContinuations.append(continuation)
      }
    }
  }

  var count: Int {
    self.fetchCount
  }
}

private final class IteratorWrapper: @unchecked Sendable {
  private var iterator: AsyncStream<Result<AccessToken, any Error>>.AsyncIterator

  init(_ stream: AsyncStream<Result<AccessToken, any Error>>) {
    self.iterator = stream.makeAsyncIterator()
  }

  func next() async -> Result<AccessToken, any Error>? {
    await iterator.next()
  }
}

private actor WaitingTokenProvider: TokenProvider {
  private var fetchCount = 0
  private let wrapper: IteratorWrapper
  private var fetchContinuations: [CheckedContinuation<Void, Never>] = []
  private var fetchIsStarted = false

  init(values: AsyncStream<Result<AccessToken, any Error>>) {
    self.wrapper = IteratorWrapper(values)
  }

  func fetchToken() async throws -> AccessToken {
    self.fetchCount += 1

    let continuationsToResume = self.fetchContinuations
    self.fetchContinuations.removeAll()

    if continuationsToResume.isEmpty {
      self.fetchIsStarted = true
    } else {
      self.fetchIsStarted = false
      for continuation in continuationsToResume {
        continuation.resume()
      }
    }

    // Await the value from the test via wrapper
    guard let result = await wrapper.next() else {
      throw URLError(.cancelled)
    }

    switch result {
    case .success(let token):
      return token
    case .failure(let error):
      throw error
    }
  }

  /// Suspends the calling task until a fetch operation starts on this provider.
  /// If a fetch is already active, this returns immediately.
  ///
  /// ### Cooperative Continuation-Driven Waiting
  /// This method suspends the test thread by queuing a `CheckedContinuation` inside
  /// `fetchContinuations`. When the production code triggers `fetchToken()`, it registers
  /// the fetch event and resumes all pending fetch continuations in the queue, allowing the
  /// test thread to wake up and proceed deterministically.
  func fetcherWaiting() async {
    if fetchIsStarted {
      fetchIsStarted = false
      return
    }

    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      if fetchIsStarted {
        fetchIsStarted = false
        continuation.resume()
      } else {
        self.fetchContinuations.append(continuation)
      }
    }
  }

  var count: Int {
    self.fetchCount
  }
}

// MARK: - Delayed Providers for Concurrency Testing

private actor DelayedTokenProvider: TokenProvider {
  private var fetchCount = 0
  private let token: AccessToken

  init(token: AccessToken) {
    self.token = token
  }

  func fetchToken() async throws -> AccessToken {
    self.fetchCount += 1
    try await Task.sleep(for: .milliseconds(50))
    return self.token
  }

  var count: Int {
    self.fetchCount
  }
}

private actor DelayedFailedTokenProvider: TokenProvider {
  private var fetchCount = 0
  private let error: any Error

  init(error: any Error) {
    self.error = error
  }

  func fetchToken() async throws -> AccessToken {
    self.fetchCount += 1
    try await Task.sleep(for: .milliseconds(50))
    throw self.error
  }

  var count: Int {
    self.fetchCount
  }
}

// MARK: - Suite: TokenCache Tests

@Suite(.timeLimit(.minutes(1))) struct TokenCacheTest {
  @Test func cacheFetchesTokenWhenEmpty() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let expectedToken = AccessToken(
      token: "token-1", expirationDate: Date().addingTimeInterval(1000))
    await provider.configure(token: expectedToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    let token = try await cache.token()
    #expect(token.token == "token-1")
    #expect(await provider.count == 1)
  }

  @Test func cacheReturnsCachedTokenWhenValid() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let expectedToken = AccessToken(
      token: "token-1", expirationDate: Date().addingTimeInterval(1000))
    await provider.configure(token: expectedToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    // First call fetches from provider
    let token1 = try await cache.token()
    #expect(token1.token == "token-1")

    // Second call returns cached value instantly
    let token2 = try await cache.token()
    #expect(token2.token == "token-1")
    #expect(await provider.count == 1)  // Count remains 1
  }

  @Test func refreshTransientFailurePreservesValidAccessToken() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    // Initial token expires in 10 seconds
    let initialToken = AccessToken(token: "valid", expirationDate: now.addingTimeInterval(10))
    await provider.configure(token: initialToken, error: nil)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),  // refresh when < 2s left
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in true }  // Transient errors
    )

    // Trigger initial lazy token fetch and wait for background loop to enter sleep
    let initial = try await cache.token()
    #expect(initial.token == "valid")
    await clock.sleeperWaiting()

    // Configure a transient error
    await provider.configure(token: nil, error: URLError(.timedOut))

    // Advance to 1 second before expiration (stale, triggers refresh)
    timeSource.advance(by: 9)
    clock.advance(by: .seconds(9))

    // Wait for the refresh loop to attempt refresh, hit the transient error, and sleep again deterministically
    await clock.sleeperWaiting()

    // The token is still valid for 1 more second. Should return cached.
    let stillValid = try await cache.token()
    #expect(stillValid.token == "valid")
    #expect(await provider.count == 2)
  }

  @Test func refreshPermanentFailurePreservesValidAccessToken() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    // Initial token expires in 10 seconds
    let initialToken = AccessToken(token: "valid", expirationDate: now.addingTimeInterval(10))
    await provider.configure(token: initialToken, error: nil)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),  // refresh when < 2s left
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }  // Treat all errors as permanent
    )

    // Trigger initial lazy token fetch and wait for background loop to sleep
    let initial = try await cache.token()
    #expect(initial.token == "valid")
    await clock.sleeperWaiting()

    // Configure a permanent error for the refresh
    await provider.configure(token: nil, error: URLError(.badServerResponse))

    // Advance to 1 second before expiration (stale, triggers refresh)
    timeSource.advance(by: 9)
    clock.advance(by: .seconds(9))

    // Wait for the refresh loop to attempt refresh and fail permanently.
    // It terminates instead of sleeping, so we poll provider count.
    while await provider.count < 2 {
      await Task.yield()
    }

    // The token is still valid for 1 more second! It should NOT throw yet.
    let stillValid = try await cache.token()
    #expect(stillValid.token == "valid")

    // Advance past expiration
    timeSource.advance(by: 2)

    // Now it should throw the permanent error
    await #expect(throws: URLError.self) {
      try await cache.token()
    }
  }

  @Test func noRequestsAfterPermanentError() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let initialToken = AccessToken(token: "valid", expirationDate: now.addingTimeInterval(10))
    await provider.configure(token: initialToken, error: nil)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }
    )

    _ = try await cache.token()
    await clock.sleeperWaiting()

    await provider.configure(token: nil, error: URLError(.badServerResponse))

    // Advance to 1 second before expiration (stale, triggers refresh).
    // Loop wakes up, fails permanently, and terminates.
    timeSource.advance(by: 9)
    clock.advance(by: .seconds(9))

    while await provider.count < 2 {
      await Task.yield()
    }

    // Call token() before expiration. Should return cached token and NOT trigger another refresh.
    let stillValid = try await cache.token()
    #expect(stillValid.token == "valid")
    #expect(await provider.count == 2)

    // Call token() again before expiration. Should still NOT trigger another refresh.
    _ = try await cache.token()
    #expect(await provider.count == 2)

    // Advance past expiration.
    timeSource.advance(by: 2)

    // Caller 1 hits permanent error
    await #expect(throws: URLError.self) { try await cache.token() }

    // Caller 2 hits permanent error
    await #expect(throws: URLError.self) { try await cache.token() }

    // Verify no further network requests were made even after expiration!
    #expect(await provider.count == 2)
  }

  @Test func cacheRefreshesWhenTokenIsStale() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let staleToken = AccessToken(
      token: "stale-token", expirationDate: timeSource.now.addingTimeInterval(1.5))
    await provider.configure(token: staleToken)

    // Use very short slack values for testing!
    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),  // Consider stale if expires in < 2s
      shortRefreshSlack: .seconds(1)  // Poll every 1s if stale!
    )

    let token1 = try await cache.token()
    #expect(token1.token == "stale-token")

    // Wait for the background loop to enter sleep
    await clock.sleeperWaiting()

    let freshToken = AccessToken(
      token: "fresh-token", expirationDate: timeSource.now.addingTimeInterval(1000))
    await provider.configure(token: freshToken)

    // Advance time source FIRST, then clock!
    timeSource.advance(by: 2.0)
    clock.advance(by: .seconds(2))

    // Wait for the background loop to complete second fetch and enter sleep again deterministically
    await clock.sleeperWaiting()

    // Second call should return the fresh token!
    let token2 = try await cache.token()
    #expect(token2.token == "fresh-token")
    #expect(await provider.count == 2)
  }

  @Test func cacheRefreshesWithSubsecondNormalRefreshSlack() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let initialToken = AccessToken(
      token: "initial-token", expirationDate: timeSource.now.addingTimeInterval(1.0))
    await provider.configure(token: initialToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .milliseconds(500),
      shortRefreshSlack: .milliseconds(100)
    )

    let token1 = try await cache.token()
    #expect(token1.token == "initial-token")

    // Wait for the background loop to sleep (1.0s - 0.5s = 0.5s)
    await clock.sleeperWaiting()
    #expect(await provider.count == 1)

    let freshToken = AccessToken(
      token: "fresh-token", expirationDate: timeSource.now.addingTimeInterval(1000))
    await provider.configure(token: freshToken)

    // Advance by 0.5s to reach the sub-second staleness threshold
    timeSource.advance(by: 0.5)
    clock.advance(by: .milliseconds(500))

    // Wait for the background loop to complete the second fetch and sleep again
    await clock.sleeperWaiting()
    #expect(await provider.count == 2)

    let token2 = try await cache.token()
    #expect(token2.token == "fresh-token")
  }

  @Test func concurrentCallsShareActiveTaskPreventingThunderingHerds() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let expectedToken = AccessToken(
      token: "shared-token", expirationDate: Date().addingTimeInterval(1000))
    await provider.configure(token: expectedToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    // Spawn 5 concurrent requests to token() simultaneously
    let results = try await withThrowingTaskGroup(of: AccessToken.self) { group in
      for _ in 1...5 {
        group.addTask {
          try await cache.token()
        }
      }

      var tokens: [AccessToken] = []
      for try await token in group {
        tokens.append(token)
      }
      return tokens
    }

    // Verify all 5 concurrent callers received the same token
    #expect(results.count == 5)
    for token in results {
      #expect(token.token == "shared-token")
    }

    // Verify only ONE fetch operation was executed on the backend!
    #expect(await provider.count == 1)
  }

  @Test func cachePropagatesErrorAndAllowsRetries() async throws {
    let (valuesStream, valuesContinuation) = AsyncStream<Result<AccessToken, any Error>>
      .makeStream()

    let provider = WaitingTokenProvider(values: valuesStream)
    let clock = TestClock()
    let expectedError = URLError(.timedOut)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    // Spawn token() call in a task since it will wait
    let task = Task {
      try await cache.token()
    }

    // Wait for the first fetch to start deterministically
    await provider.fetcherWaiting()
    #expect(await provider.count == 1)

    // Allow first fetch to complete (and fail)
    valuesContinuation.yield(.failure(expectedError))

    // Now the task should throw error
    await #expect(throws: URLError.self) {
      try await task.value
    }

    // Re-configure provider to succeed with a fresh token
    let freshToken = AccessToken(
      token: "fresh-token", expirationDate: Date().addingTimeInterval(1000))

    // Second call to token() should trigger a new fetch
    let task2 = Task {
      try await cache.token()
    }

    // Wait for the second fetch to start
    await provider.fetcherWaiting()
    #expect(await provider.count == 2)

    // Allow second fetch to complete
    valuesContinuation.yield(.success(freshToken))

    let token = try await task2.value
    #expect(token.token == "fresh-token")
  }

  @Test func cacheAbortsRefreshLoopOnPermanentError() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let expectedError = URLError(.userAuthenticationRequired)
    await provider.configure(token: nil, error: expectedError)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }  // Treat all errors as permanent
    )

    // First attempt should fail
    await #expect(throws: URLError.self) {
      try await cache.token()
    }

    // Advance clock instead of sleeping!
    clock.advance(by: .seconds(0.5))

    // If it aborted, count should still be 1
    #expect(await provider.count == 1)
  }

  @Test func expiredTokenFailure() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let initialToken = AccessToken(
      token: "initial-token", expirationDate: now.addingTimeInterval(1.0))
    await provider.configure(token: initialToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(0.5),
      shortRefreshSlack: .seconds(1)
    )

    let token1 = try await cache.token()
    #expect(token1.token == "initial-token")

    // Wait for the background loop to enter sleep deterministically
    await clock.sleeperWaiting()

    await provider.configure(token: nil, error: URLError(.badServerResponse))

    timeSource.advance(by: 1.2)
    clock.advance(by: .seconds(1.2))

    await #expect(throws: URLError.self) {
      try await cache.token()
    }
  }

  @Test func refreshTaskExpiredTokenLoop() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let expiredToken = AccessToken(
      token: "expired-token", expirationDate: now.addingTimeInterval(-10))
    await provider.configure(token: expiredToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1)
    )

    let token1 = try await cache.token()
    #expect(token1.token == "expired-token")

    // Wait for the background loop to enter sleep deterministically
    await clock.sleeperWaiting()

    let freshToken = AccessToken(
      token: "fresh-token", expirationDate: now.addingTimeInterval(1000))
    await provider.configure(token: freshToken)

    timeSource.advance(by: 1.2)
    clock.advance(by: .seconds(1.2))

    let token2 = try await cache.token()
    #expect(token2.token == "fresh-token")
  }

  @Test func noInitialTokenThunderingHerdSuccess() async throws {
    let expectedToken = AccessToken(
      token: "shared-token", expirationDate: Date().addingTimeInterval(1000))
    let delayedProvider = DelayedTokenProvider(token: expectedToken)
    let clock = TestClock()

    let cache = TokenCache(
      provider: delayedProvider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    // Spawn 5 concurrent requests to token() simultaneously when empty
    let results = try await withThrowingTaskGroup(of: AccessToken.self) { group in
      for _ in 1...5 {
        group.addTask {
          try await cache.token()
        }
      }

      var tokens: [AccessToken] = []
      for try await token in group {
        tokens.append(token)
      }
      return tokens
    }

    // Verify all 5 concurrent callers received the same token
    #expect(results.count == 5)
    for token in results {
      #expect(token.token == "shared-token")
    }

    // Verify only ONE fetch operation was executed on the backend!
    #expect(await delayedProvider.count == 1)
  }

  @Test func noInitialTokenThunderingHerdFailureSharesError() async throws {
    let expectedError = URLError(.timedOut)
    let delayedProvider = DelayedFailedTokenProvider(error: expectedError)
    let clock = TestClock()

    let cache = TokenCache(
      provider: delayedProvider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    // Spawn 5 concurrent requests to token() simultaneously when empty and fails
    let errors = await withTaskGroup(of: Result<AccessToken, any Error>.self) { group in
      for _ in 1...5 {
        group.addTask {
          do {
            let token = try await cache.token()
            return .success(token)
          } catch {
            return .failure(error)
          }
        }
      }

      var results: [Result<AccessToken, any Error>] = []
      for await res in group {
        results.append(res)
      }
      return results
    }

    // Verify all 5 concurrent callers failed with the expected error
    #expect(errors.count == 5)
    for res in errors {
      switch res {
      case .success:
        Issue.record("Expected token fetch to fail, but it succeeded!")
      case .failure(let error):
        guard let urlError = error as? URLError else {
          Issue.record("Expected URLError, got: \(error)")
          continue
        }
        #expect(urlError.code == .timedOut)
      }
    }

    // Verify only ONE fetch operation was executed on the backend!
    #expect(await delayedProvider.count == 1)
  }

  @Test func debugTokenCache() async {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let cache = TokenCache(
      provider: provider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    let debugDescription = String(reflecting: cache)
    #expect(debugDescription.contains("TokenCache"))
  }

  /// Verifies that initializing `TokenCache` does not eagerly invoke `provider.fetchToken()` or
  /// schedule a background refresh sleep until `token()` is called.
  @Test func initDoesNotTriggerFetchBeforeTokenIsCalled() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let expectedToken = AccessToken(
      token: "token-1", expirationDate: Date().addingTimeInterval(1000))
    await provider.configure(token: expectedToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      shortRefreshSlack: .seconds(1)
    )

    // Give any potential unstructured task an opportunity to run
    await Task.yield()

    // Verify no fetch or background sleep occurs until token() is called
    #expect(await provider.count == 0)
    #expect(!clock.hasSleepers)

    let token = try await cache.token()
    #expect(token.token == "token-1")
    #expect(await provider.count == 1)
    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)
    _ = cache  // Keep it alive!
  }

  /// Verifies that when the first `token()` call fails with a retryable transient error,
  /// `TokenCache` lazily starts the background refresh loop to retry after `shortRefreshSlack`.
  @Test func initialTransientFailureStartsBackgroundRetryLoop() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    await provider.configure(token: nil, error: URLError(.timedOut))

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in true }
    )

    await #expect(throws: URLError.self) {
      try await cache.token()
    }
    #expect(await provider.count == 1)

    // Wait for the background loop to sleep for shortRefreshSlack (1s)
    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)

    let recoveredToken = AccessToken(
      token: "recovered-token", expirationDate: now.addingTimeInterval(1000))
    await provider.configure(token: recoveredToken, error: nil)

    // Advance clock to wake the background retry
    timeSource.advance(by: 1.0)
    clock.advance(by: .seconds(1))

    await clock.sleeperWaiting()
    #expect(await provider.count == 2)

    let token = try await cache.token()
    #expect(token.token == "recovered-token")
  }

  /// Verifies that a `CancellationError` thrown during `token()` is not recorded as a
  /// `permanentError` even when `isRetryable` returns `false`.
  @Test func cancellationErrorDoesNotPoisonPermanentError() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    await provider.configure(token: nil, error: CancellationError())

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      isRetryable: { _ in false }
    )

    await #expect(throws: CancellationError.self) {
      try await cache.token()
    }
    #expect(await provider.count == 1)
    #expect(!clock.hasSleepers)

    // Subsequent call after CancellationError should retry rather than throwing a cached permanent error
    let validToken = AccessToken(
      token: "valid-after-cancel", expirationDate: Date().addingTimeInterval(1000))
    await provider.configure(token: validToken, error: nil)

    let token = try await cache.token()
    #expect(token.token == "valid-after-cancel")
    #expect(await provider.count == 2)
  }

  /// Verifies that `.uncached` errors (for which `isRetryable` and `shouldCachePermanentError`
  /// both return `false`) neither poison `permanentError` nor spawn a background refresh loop.
  @Test func uncachedNonRetryableErrorsDoNotPoisonPermanentErrorOrStartBackgroundRefresh()
    async throws
  {
    struct UncachedTestError: ClassifiedAuthError {
      var errorDisposition: TokenErrorDisposition { .uncached }
    }
    let provider = MockTokenProvider()
    let clock = TestClock()
    let customError = CredentialsError.cannotFetchToken(
      message: "uncached failure",
      underlyingError: UncachedTestError()
    )
    await provider.configure(token: nil, error: customError)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      isRetryable: AuthHTTPError.isRetryable,
      shouldCachePermanentError: AuthHTTPError.shouldCachePermanentError
    )

    let caught = await #expect(throws: CredentialsError.self) {
      _ = try await cache.token()
    }
    #expect(caught?._isRetryable == false)
    #expect(await provider.count == 1)
    #expect(!clock.hasSleepers)

    // Subsequent on-demand call re-invokes the provider and succeeds once recovered.
    let validToken = AccessToken(
      token: "valid-after-recovery", expirationDate: Date().addingTimeInterval(1000))
    await provider.configure(token: validToken, error: nil)

    let token = try await cache.token()
    #expect(token.token == "valid-after-recovery")
    #expect(await provider.count == 2)
  }

  @Test func tokenThrowsPermanentError() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let expectedError = URLError(.userAuthenticationRequired)
    await provider.configure(token: nil, error: expectedError)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }  // Treat all errors as permanent
    )

    // Calling token() triggers the first fetch, which fails permanently
    await #expect {
      try await cache.token()
    } throws: { error in
      guard let urlError = error as? URLError else { return false }
      return urlError.code == .userAuthenticationRequired
    }

    // Verify count is exactly 1
    #expect(await provider.count == 1)

    // Call it again, should still throw the SAME error without calling provider
    await #expect {
      try await cache.token()
    } throws: { error in
      guard let urlError = error as? URLError else { return false }
      return urlError.code == .userAuthenticationRequired
    }

    #expect(await provider.count == 1)
  }

  @Test func refreshTaskSleepsUntilStale() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let token = AccessToken(
      token: "token-1", expirationDate: timeSource.now.addingTimeInterval(5.0))
    await provider.configure(token: token)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),  // Stale if expires in < 2s
      shortRefreshSlack: .seconds(1)
    )

    // Trigger initial lazy token fetch and wait for loop to sleep
    _ = try await cache.token()
    await clock.sleeperWaiting()

    // Now background loop should calculate sleep: 5.0 - 2.0 = 3.0 seconds

    // Re-configure provider to return a new token on next fetch
    let nextToken = AccessToken(
      token: "token-2", expirationDate: timeSource.now.addingTimeInterval(1000))
    await provider.configure(token: nextToken)

    // Advance clock by 1.0 seconds (less than 3.0s sleep). Should NOT have fetched again!
    timeSource.advance(by: 1.0)
    clock.advance(by: .seconds(1))
    #expect(await provider.count == 1)

    // Advance clock another 3.0 seconds (total 4.0s, well past the 3.0s sleep). Should HAVE fetched again!
    timeSource.advance(by: 3.0)
    clock.advance(by: .seconds(3))

    // Wait for the second fetch to complete and background loop to enter sleep again!
    await clock.sleeperWaiting()
    #expect(await provider.count == 2)

    let fetchedToken = try await cache.token()
    #expect(fetchedToken.token == "token-2")
  }

  @Test func refreshLoopSleepsUntilStaleWhenValid() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    // Token expires in 10 seconds
    let token = AccessToken(
      token: "token-1", expirationDate: timeSource.now.addingTimeInterval(10.0))
    await provider.configure(token: token)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),  // Consider stale if expires in < 2s
      shortRefreshSlack: .seconds(0.5)
    )

    // Trigger initial lazy token fetch and wait for loop to sleep
    _ = try await cache.token()
    await clock.sleeperWaiting()

    // Advance clock by 7.9 seconds. Token is still valid and NOT stale (expires in 2.1s).
    timeSource.advance(by: 7.9)
    clock.advance(by: .seconds(7.9))

    // The sleeper is still sleeping because 7.9s < 8.0s deadline.
    #expect(clock.hasSleepers)

    _ = cache  // Keep it alive!
  }

  @Test func tokenFailureAbortsBackgroundLoop() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    // 1. Configure provider to return a token that expires in 10 seconds
    let initialToken = AccessToken(
      token: "initial-token", expirationDate: now.addingTimeInterval(10.0))
    await provider.configure(token: initialToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),  // Stale if expires in < 2s
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }  // Treat all errors as permanent
    )

    // 2. Trigger initial lazy token fetch and wait for background task to enter sleep (sleep duration: 8s)
    _ = try await cache.token()
    await clock.sleeperWaiting()
    #expect(await provider.count == 1)

    // 3. Re-configure provider to return a permanent error on next fetch
    let expectedError = URLError(.userAuthenticationRequired)
    await provider.configure(token: nil, error: expectedError)

    // 4. Advance timeSource by 11 seconds (so the token is now fully expired)
    // BUT do NOT advance clock! The background task remains asleep.
    timeSource.advance(by: 11.0)

    // 5. Call token() on-demand. Since token is expired, token() triggers a fetch.
    // This fetch fails with the permanent error, so token() should catch it,
    // set `permanentError` on the cache, and throw.
    await #expect(throws: URLError.self) {
      try await cache.token()
    }

    // 6. Now advance the clock by 8s to wake up the background task
    clock.advance(by: .seconds(8))

    // 7. The background task wakes up, enters checkStateAndTriggerRefresh,
    // hits the `if let _ = self.permanentError { return .terminate }` guard,
    // and terminates immediately WITHOUT triggering a third fetch!
    // So provider.count must remain exactly 2!
    #expect(await provider.count == 2)

    // 8. Subsequent calls to token() should instantly throw the permanent error without calling provider
    await #expect {
      try await cache.token()
    } throws: { error in
      guard let urlError = error as? URLError else { return false }
      return urlError.code == .userAuthenticationRequired
    }

    #expect(await provider.count == 2)
  }

  /// Verifies that deallocating `TokenCache` while its proactive refresh loop is suspended in
  /// `clock.sleep(for:)` immediately cancels the background `Task` via `deinit`, rather than
  /// leaving it suspended in the clock's timer queue until the sleep duration elapses.
  @Test func deinitCancelsBackgroundRefreshTask() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let token = AccessToken(
      token: "token-1", expirationDate: timeSource.now.addingTimeInterval(3600.0))
    await provider.configure(token: token)

    var cache: TokenCache<TestClock>? = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource
    )

    // Trigger initial lazy token fetch and wait for the background refresh loop to enter sleep.
    // At this point the loop is suspended in `clock.sleep` without a strong reference to `self`,
    // so `cache` is the only remaining strong reference.
    _ = try await cache?.token()
    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)
    #expect(cache != nil)

    // Deallocate TokenCache while the background refresh task is sleeping on the clock.
    cache = nil

    // `TokenCache.deinit` cancels `backgroundTask`, which synchronously triggers `TestClock.sleep`'s
    // `onCancel` handler and removes the sleeper from the clock's queue.
    #expect(!clock.hasSleepers)
  }

  @Test func nonExpiringTokenIsCachedWithoutBackgroundRefresh() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let nonExpiringToken = AccessToken(token: "non-expiring", expirationDate: nil)
    await provider.configure(token: nonExpiringToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource
    )

    let token1 = try await cache.token()
    #expect(token1 == nonExpiringToken)
    #expect(await provider.count == 1)

    await Task.yield()
    #expect(!clock.hasSleepers)

    // Advance wall-clock time arbitrarily far into the future; token remains valid without refresh.
    timeSource.advance(by: 86_400)
    let token2 = try await cache.token()
    #expect(token2 == nonExpiringToken)
    #expect(await provider.count == 1)
    #expect(!clock.hasSleepers)
  }

  @Test func backgroundRetryTerminatesAfterFetchingNonExpiringToken() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    await provider.configure(token: nil, error: URLError(.timedOut))

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      shortRefreshSlack: .seconds(1)
    )

    // Initial call fails transiently and starts background retry loop.
    await #expect(throws: URLError.self) {
      _ = try await cache.token()
    }
    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)

    // Configure non-expiring token for the background retry.
    let recoveredToken = AccessToken(token: "recovered-non-expiring", expirationDate: nil)
    await provider.configure(token: recoveredToken, error: nil)

    clock.advance(by: .seconds(1.1))
    for _ in 0..<1_000 {
      guard await cache.hasBackgroundTask else { break }
      await Task.yield()
    }

    let cached = try await cache.token()
    #expect(cached == recoveredToken)
    #expect(await provider.count == 2)
    #expect(!clock.hasSleepers)
    #expect(await !cache.hasBackgroundTask)
  }

  /// Verifies that when an upstream `TokenProvider` throws `CancellationError` while the
  /// proactive background refresh task itself is not cancelled, `TokenCache` treats the failure
  /// as transient (`shortRefreshSlack`) without terminating the background loop or recording
  /// `permanentError`.
  @Test func upstreamCancellationErrorDuringBackgroundRefreshRetriesTransiently() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let initialToken = AccessToken(
      token: "initial-expiring", expirationDate: now.addingTimeInterval(10.0))
    await provider.configure(token: initialToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }
    )

    let token1 = try await cache.token()
    #expect(token1 == initialToken)
    await clock.sleeperWaiting()
    #expect(await cache.hasBackgroundTask)
    #expect(clock.hasSleepers)

    // Simulate an upstream timeout sub-task throwing CancellationError during background refresh.
    await provider.configure(token: nil, error: CancellationError())

    // Advance into the stale window (10s - 2s = 8s) so background refresh runs.
    timeSource.advance(by: 8.0)
    clock.advance(by: .seconds(8))

    // Background task must NOT terminate; it sleeps for shortRefreshSlack (1s) and does not poison permanentError.
    await clock.sleeperWaiting()
    #expect(await provider.count == 2)
    #expect(await cache.hasBackgroundTask)
    #expect(clock.hasSleepers)

    let stillValid = try await cache.token()
    #expect(stillValid == initialToken)

    // Configure a fresh expiring token for the transient retry.
    let refreshedToken = AccessToken(
      token: "refreshed-after-cancel", expirationDate: timeSource.now.addingTimeInterval(10.0))
    await provider.configure(token: refreshedToken, error: nil)

    // Advance by shortRefreshSlack (1s) to trigger the retry.
    timeSource.advance(by: 1.0)
    clock.advance(by: .seconds(1))

    await clock.sleeperWaiting()
    #expect(await provider.count == 3)
    #expect(await cache.hasBackgroundTask)
    #expect(clock.hasSleepers)

    let token2 = try await cache.token()
    #expect(token2 == refreshedToken)
  }

  /// Verifies that an upstream `CancellationError` during proactive background refresh does not
  /// record `permanentError`, even with `isRetryable: { _ in false }`: once the cached token fully
  /// expires, `token()` still fetches from the provider.
  @Test func upstreamCancellationErrorDuringBackgroundRefreshDoesNotPoisonPermanentError()
    async throws
  {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let initialToken = AccessToken(
      token: "initial-expiring", expirationDate: now.addingTimeInterval(10.0))
    await provider.configure(token: initialToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: { _ in false }
    )

    _ = try await cache.token()
    await clock.sleeperWaiting()

    // Background refresh in the stale window hits an upstream CancellationError and backs off.
    await provider.configure(token: nil, error: CancellationError())
    timeSource.advance(by: 8.0)
    clock.advance(by: .seconds(8))
    await clock.sleeperWaiting()
    #expect(await provider.count == 2)

    // Let the cached token fully expire without waking the background loop.
    timeSource.advance(by: 3.0)
    let freshToken = AccessToken(
      token: "fresh-after-expiry", expirationDate: timeSource.now.addingTimeInterval(1000.0))
    await provider.configure(token: freshToken, error: nil)

    let token = try await cache.token()
    #expect(token == freshToken)
    #expect(await provider.count == 3)
  }

  /// Verifies that transitioning from an expiring token to a non-expiring token
  /// (`expirationDate == nil`) during proactive background refresh terminates the background loop
  /// and clears `backgroundTask`.
  @Test func backgroundRefreshTerminatesAndClearsTaskAfterFetchingNonExpiringToken() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let initialExpiringToken = AccessToken(
      token: "expiring", expirationDate: now.addingTimeInterval(10.0))
    await provider.configure(token: initialExpiringToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1)
    )

    let token1 = try await cache.token()
    #expect(token1 == initialExpiringToken)
    await clock.sleeperWaiting()
    #expect(await cache.hasBackgroundTask)
    #expect(clock.hasSleepers)

    let nonExpiringToken = AccessToken(token: "non-expiring", expirationDate: nil)
    await provider.configure(token: nonExpiringToken)

    // Advance into the stale window so proactive refresh fetches the non-expiring token and exits.
    timeSource.advance(by: 8.0)
    clock.advance(by: .seconds(8))

    for _ in 0..<1_000 {
      guard await cache.hasBackgroundTask else { break }
      await Task.yield()
    }
    #expect(await !cache.hasBackgroundTask)
    #expect(!clock.hasSleepers)
    #expect(await provider.count == 2)

    timeSource.advance(by: 86_400)
    let token2 = try await cache.token()
    #expect(token2 == nonExpiringToken)
    #expect(await provider.count == 2)
  }

  /// Verifies that when the background refresh task itself is cancelled (simulating the `deinit`
  /// cancellation path via `cancelBackgroundRefresh()`), the loop terminates and clears
  /// `backgroundTask` so a subsequent `token()` call restarts proactive background refresh.
  @Test func cancelledBackgroundRefreshTerminatesAndRestartsOnNextTokenFetch() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let token1 = AccessToken(token: "token-1", expirationDate: now.addingTimeInterval(10.0))
    await provider.configure(token: token1)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1)
    )

    #expect(try await cache.token() == token1)
    await clock.sleeperWaiting()
    #expect(await cache.hasBackgroundTask)

    // Cancel the sleeping background task and wait for it to clear its handle.
    await cache.cancelBackgroundRefresh()
    for _ in 0..<1_000 {
      guard await cache.hasBackgroundTask else { break }
      await Task.yield()
    }
    #expect(await !cache.hasBackgroundTask)
    #expect(!clock.hasSleepers)

    // Advance past token-1's expiration; fetching token-2 must restart background refresh.
    timeSource.advance(by: 11.0)
    let token2 = AccessToken(
      token: "token-2", expirationDate: timeSource.now.addingTimeInterval(10.0))
    await provider.configure(token: token2)
    #expect(try await cache.token() == token2)

    await clock.sleeperWaiting()
    #expect(await cache.hasBackgroundTask)
    #expect(clock.hasSleepers)
  }

  /// Verifies that when a proactive background refresh encounters an `.uncached` error, the loop
  /// exits cleanly via `terminateBackgroundRefresh(taskID:)` without latching `permanentError`, so
  /// the next successful on-demand `token()` restarts proactive background refresh.
  @Test func uncachedNonRetryableErrorInBackgroundRefreshClearsTaskAndRestartsOnRecovery()
    async throws
  {
    struct UncachedRefreshError: ClassifiedAuthError {
      var errorDisposition: TokenErrorDisposition { .uncached }
    }
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let token1 = AccessToken(token: "token-1", expirationDate: now.addingTimeInterval(10.0))
    await provider.configure(token: token1)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(2),
      shortRefreshSlack: .seconds(1),
      isRetryable: AuthHTTPError.isRetryable,
      shouldCachePermanentError: AuthHTTPError.shouldCachePermanentError
    )

    #expect(try await cache.token() == token1)
    await clock.sleeperWaiting()
    #expect(await cache.hasBackgroundTask)

    // Advance into the stale window; background refresh fails with an uncached error.
    let uncachedError = CredentialsError.cannotFetchToken(
      message: "uncached refresh failure",
      underlyingError: UncachedRefreshError()
    )
    await provider.configure(token: nil, error: uncachedError)
    timeSource.advance(by: 8.0)
    clock.advance(by: .seconds(8))

    for _ in 0..<1_000 {
      guard await cache.hasBackgroundTask else { break }
      await Task.yield()
    }
    #expect(await !cache.hasBackgroundTask)
    #expect(!clock.hasSleepers)
    #expect(await provider.count == 2)

    // Advance past token-1's expiration; foreground recovery restarts proactive background refresh.
    timeSource.advance(by: 3.0)
    let token2 = AccessToken(
      token: "token-2", expirationDate: timeSource.now.addingTimeInterval(10.0))
    await provider.configure(token: token2, error: nil)
    #expect(try await cache.token() == token2)

    await clock.sleeperWaiting()
    #expect(await cache.hasBackgroundTask)
    #expect(clock.hasSleepers)
    #expect(await provider.count == 3)
  }

  /// Verifies that far-future expiration dates (such as server-supplied `expires_in: Int.max`,
  /// `Date.distantFuture`, or `.infinity`) cap background refresh sleep to
  /// `maxTokenRefreshSleepDuration` without overflowing `Duration.seconds(_:)` or refreshing early.
  @Test(
    arguments: ["Int.max", "distantFuture", "infinity"]
  )
  func farFutureExpirationCapsBackgroundSleepWithoutRefreshingEarly(
    kind: String
  ) async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)
    let expirationDate: Date =
      switch kind {
      case "Int.max":
        now.addingTimeInterval(Double(Int.max))
      case "distantFuture":
        .distantFuture
      default:
        Date(timeIntervalSinceReferenceDate: .infinity)
      }

    let farFutureToken = AccessToken(token: "far-future-\(kind)", expirationDate: expirationDate)
    await provider.configure(token: farFutureToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(240),
      shortRefreshSlack: .seconds(10),
      jitter: TokenCache<TestClock>.defaultJitter
    )

    let token1 = try await cache.token()
    #expect(token1.token == farFutureToken.token)
    #expect(await provider.count == 1)

    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)

    // Advancing just short of the 365-day cap must keep the background task asleep.
    clock.advance(by: maxTokenRefreshSleepDuration - .seconds(1))
    await Task.yield()
    #expect(clock.hasSleepers)
    #expect(await provider.count == 1)

    // Advancing across the capped sleep wakes the loop, re-checks staleness without overflowing,
    // and schedules another bounded sleep without triggering an early refresh.
    timeSource.advance(by: Double(maxTokenRefreshSleepDuration.components.seconds))
    clock.advance(by: .seconds(1))
    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)
    #expect(await provider.count == 1)

    let token2 = try await cache.token()
    #expect(token2.token == farFutureToken.token)
    #expect(await provider.count == 1)
  }

  /// Verifies that extreme past and non-finite expiration dates (such as `expires_in: Int.min`,
  /// `Date.distantPast`, `-.infinity`, or `.nan`) never trap in `Duration.seconds(_:)` and fall
  /// back to a bounded 1-second refresh delay.
  @Test(
    arguments: ["Int.min", "distantPast", "-infinity", "NaN"]
  )
  func farPastAndNonFiniteExpirationDoesNotOverflow(
    kind: String
  ) async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)
    let expirationDate: Date =
      switch kind {
      case "Int.min":
        now.addingTimeInterval(Double(Int.min))
      case "distantPast":
        .distantPast
      case "-infinity":
        Date(timeIntervalSinceReferenceDate: -.infinity)
      default:
        Date(timeIntervalSinceReferenceDate: .nan)
      }

    let extremeToken = AccessToken(token: "extreme-\(kind)", expirationDate: expirationDate)
    await provider.configure(token: extremeToken)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(240),
      shortRefreshSlack: .seconds(10)
    )

    let token1 = try await cache.token()
    #expect(token1.token == extremeToken.token)
    #expect(await provider.count == 1)

    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)

    let recoveredToken = AccessToken(
      token: "recovered-\(kind)",
      expirationDate: now.addingTimeInterval(3600)
    )
    await provider.configure(token: recoveredToken)
    clock.advance(by: .seconds(1))

    await clock.sleeperWaiting()
    #expect(await provider.count == 2)
    #expect(try await cache.token() == recoveredToken)
  }

  /// Regression test for #1800: verifies `TokenCache` on the real `ContinuousClock` does not
  /// trap with SIGILL when a token has an `Int.max` lifetime.
  @Test func extremeExpiresInDoesNotCrashContinuousClock() async throws {
    let provider = MockTokenProvider()
    let farFutureToken = AccessToken(
      token: "int-max-continuous-token",
      expirationDate: Date().addingTimeInterval(Double(Int.max))
    )
    await provider.configure(token: farFutureToken)

    let cache = TokenCache(
      provider: provider,
      jitter: TokenCache<ContinuousClock>.defaultJitter
    )

    let token1 = try await cache.token()
    #expect(token1.token == farFutureToken.token)

    // Allow the unstructured background refresh task to enter `ContinuousClock.sleep(for:)`.
    try await Task.sleep(for: .milliseconds(50))
    #expect(await cache.hasBackgroundTask)

    let token2 = try await cache.token()
    #expect(token2.token == farFutureToken.token)
    #expect(await provider.count == 1)
  }

  /// Verifies that a jittered refresh sleep straddling the 365-day cap is clamped to
  /// `maxTokenRefreshSleepDuration`.
  @Test func jitteredSleepNearCapIsClampedToMaxRefreshSleepDuration() async throws {
    let provider = MockTokenProvider()
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let boundaryExpiry = now.addingTimeInterval(
      Double(maxTokenRefreshSleepDuration.components.seconds) + 120
    )
    let token = AccessToken(token: "boundary-token", expirationDate: boundaryExpiry)
    await provider.configure(token: token)

    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(240),
      shortRefreshSlack: .seconds(10),
      jitter: { $0.upperBound }
    )

    #expect(try await cache.token() == token)
    await clock.sleeperWaiting()
    #expect(clock.hasSleepers)

    // Without the final `min(..., maxTokenRefreshSleepDuration)` clamp, upper-bound jitter would
    // sleep `maxTokenRefreshSleepDuration + 110s` instead of waking at `maxTokenRefreshSleepDuration`.
    timeSource.advance(by: Double(maxTokenRefreshSleepDuration.components.seconds))
    let refreshed = AccessToken(
      token: "refreshed-token",
      expirationDate: timeSource.now.addingTimeInterval(3600)
    )
    await provider.configure(token: refreshed)
    clock.advance(by: maxTokenRefreshSleepDuration)

    // At `now + 365d`, `timeUntilExpiry` is 120s (`<= 240s` normalRefreshSlack), so waking triggers refresh.
    await clock.sleeperWaiting()
    #expect(await provider.count == 2)
    #expect(try await cache.token() == refreshed)
  }
}
