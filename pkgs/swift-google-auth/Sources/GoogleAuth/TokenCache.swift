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

/// An internal, uncached backend fetcher that mints or exchanges fresh access tokens for `TokenCache`.
///
/// ### `TokenProvider` vs. ``AccessTokenProvider``
/// - `TokenProvider` (`internal`) represents a raw, **uncached** token acquisition step (such as
///   local RSA JWT signing or an OAuth 2.0 / STS / Metadata Server HTTP exchange) wrapped inside
///   `TokenCache`. Every call to `fetchToken()` unconditionally produces a new token.
/// - ``AccessTokenProvider`` (`public`) represents a **ready-to-use** token supplier (custom user
///   providers, `StaticAccessTokenProvider`, and the `TokenCache`-backed `*Credentials` types)
///   whose `accessToken()` is called directly per request and expected to handle any caching itself.
/// - Concurrency: under `NonisolatedNonsendingByDefault`, `fetchToken()` is marked `@concurrent` so
///   `TokenCache`'s actor-isolated refresh `Task` hops off the cache actor's serial executor onto the
///   global concurrent pool (avoiding blocking cached reads during CPU-bound JWT signing), whereas
///   ``AccessTokenProvider/accessToken()`` omits `@concurrent` so caller-defined `actor` conformances
///   can isolate `accessToken()` directly to their own executor.
protocol TokenProvider: Sendable {
  /// Unconditionally mints or fetches a fresh access token from the underlying source.
  ///
  /// - Returns: A newly acquired ``AccessToken``.
  @concurrent
  func fetchToken() async throws -> AccessToken
}

/// An abstraction over time measurement used by `TokenCache`.
///
/// Decouples cache scheduling from the wall clock, enabling deterministic unit testing of
/// token caching, proactive refresh, and expiration semantics without sleeping.
protocol TimeSource: Sendable {
  /// The current wall-clock date and time.
  var now: Date { get }
}

/// The standard production implementation of `TimeSource`, returning the current system date via `Date()`.
struct SystemTimeSource: TimeSource {
  /// The current system date and time.
  var now: Date { Date() }
}

/// Conversion factor between attoseconds and seconds (1e18).
package let attosecondsPerSecond: Double = 1e18

/// Default proactive refresh slack (4 minutes). Proactive refresh begins when a token has less than this duration remaining.
private let defaultNormalRefreshSlack: Duration = .seconds(240)

/// Default transient retry slack (10 seconds). The cache waits this duration (with jitter) after a transient error before retrying.
private let defaultShortRefreshSlack: Duration = .seconds(10)

/// Maximum duration a background refresh task will sleep in a single cycle (365 days).
///
/// Capping refresh sleeps prevents `Duration.seconds(_:)` and `ContinuousClock.sleep(for:)` from
/// overflowing `Int64` when a server supplies an extreme `expires_in` value (such as `Int.max`)
/// or an `AccessToken` carries a far-future `expirationDate`. When a capped sleep elapses, the
/// background loop re-evaluates staleness and schedules another bounded sleep without refreshing
/// early.
let maxTokenRefreshSleepDuration: Duration = .seconds(365 * 24 * 60 * 60)

/// A thread-safe generic actor that caches and refreshes tokens on-demand.
///
/// ### How It Works
/// `TokenCache` maintains valid tokens using two core mechanisms:
///
/// 1. **Proactive Background Refresh (`backgroundTask`)**
///    Spawns lazily once `token()` is called to fetch new tokens *before* they expire.
///    - **Normal Operation:** Sleeps until the current token is *stale* (default: 4 mins before expiry via `normalRefreshSlack`), then refreshes it.
///    - **Transient Errors:** Retries with a short back-off (default: 10s via `shortRefreshSlack`).
///      A `CancellationError` thrown by the provider (for example, from an internal timeout) is
///      treated as transient: it never records a permanent error and ignores `isRetryable`.
///    - **Non-Retryable Errors:** Terminates the background loop; records `permanentError` only
///      when `shouldCachePermanentError` returns `true`.
///    - **Exit:** The loop exits on a non-retryable error, a non-expiring token, or cancellation,
///      and clears its handle so a later `token()` call can restart it.
///
/// 2. **On-Demand Access (`token()`)**
///    Provides tokens to callers while mitigating thundering herds.
///    - **Fast Path:** Instantly returns a valid cached token (even if currently stale). Under normal operation, callers never experience fetch latency.
///    - **Slow Path:** If the token is missing or fully expired, callers await an active refresh. Concurrent calls multiplex onto a single task to prevent redundant provider requests.
///    - **Fatal Errors:** If a permanent error was recorded, `token()` throws it immediately without hitting the provider.
///
/// ### Memory Safety
/// The background task captures `self` weakly. It only holds a strong reference during state evaluation and releases it before sleeping on the `Clock`. This guarantees `TokenCache` can `deinit` cleanly when out of scope, which automatically cancels the background task.
actor TokenCache<C: Clock> where C.Instant.Duration == Duration {
  /// A closure that generates a randomized sleep duration within a given range to prevent synchronized requests.
  typealias JitterGenerator = @Sendable (ClosedRange<Duration>) -> Duration

  /// The default full-jitter generator, uniformly distributing delays across the provided range.
  static var defaultJitter: JitterGenerator {
    return { range in
      let lower = range.lowerBound
      let upper = range.upperBound
      guard upper > lower else { return lower }
      let delta = upper - lower
      let deltaSeconds =
        Double(delta.components.seconds)
        + Double(delta.components.attoseconds) / attosecondsPerSecond
      guard deltaSeconds > 0 else { return lower }
      let randomSeconds = Double.random(in: 0...deltaSeconds)
      return min(max(lower + .seconds(randomSeconds), lower), upper)
    }
  }

  private let provider: any TokenProvider
  private var cachedToken: AccessToken?
  private var activeRefreshTask: Task<AccessToken, any Error>?
  private var backgroundTask: Task<Void, Never>?
  private var backgroundTaskID: UInt64 = 0
  private let clock: C
  private let timeSource: any TimeSource

  private let normalRefreshSlack: Duration
  private let shortRefreshSlack: Duration
  private let jitter: JitterGenerator?
  private let isRetryable: @Sendable (any Error) -> Bool
  private let shouldCachePermanentError: @Sendable (any Error) -> Bool
  private var permanentError: (any Error)?

  private enum RefreshAction {
    case sleep(Duration)
    case terminate
  }

  /// Initializes the token cache with a provider, a scheduler clock, and refresh configurations.
  ///
  /// Initialization is purely synchronous and side-effect-free: no network requests or background
  /// tasks are spawned until `token()` is called.
  ///
  /// - Parameters:
  ///   - provider: The underlying `TokenProvider` that fetches fresh tokens.
  ///   - clock: The scheduler clock conforming to `Clock` with `Duration` intervals.
  ///   - timeSource: The time source used to evaluate token expiration (defaults to `SystemTimeSource`).
  ///   - normalRefreshSlack: Lead time before expiration at which proactive refresh starts (defaults to 4 minutes).
  ///   - shortRefreshSlack: Backoff delay after a transient refresh error before retrying (defaults to 10 seconds).
  ///   - jitter: Optional jitter generator applied to refresh and retry sleep durations.
  ///   - isRetryable: A closure determining whether an error from the provider is transient and retryable.
  ///   - shouldCachePermanentError: A closure determining whether a non-retryable error is
  ///     definitively permanent and should be latched in `permanentError` (defaults to `{ _ in true }`).
  init(
    provider: any TokenProvider,
    clock: C,
    timeSource: any TimeSource = SystemTimeSource(),
    normalRefreshSlack: Duration = defaultNormalRefreshSlack,
    shortRefreshSlack: Duration = defaultShortRefreshSlack,
    jitter: JitterGenerator? = nil,
    isRetryable: @Sendable @escaping (any Error) -> Bool = { _ in true },
    shouldCachePermanentError: @Sendable @escaping (any Error) -> Bool = { _ in true }
  ) {
    self.provider = provider
    self.clock = clock
    self.timeSource = timeSource
    self.normalRefreshSlack = normalRefreshSlack
    self.shortRefreshSlack = shortRefreshSlack
    self.jitter = jitter
    self.isRetryable = isRetryable
    self.shouldCachePermanentError = shouldCachePermanentError
  }

  deinit {
    // Even though the background loop captures `self` weakly, explicitly cancelling `backgroundTask`
    // wakes `clock.sleep(for:)` immediately on deallocation so the unstructured `Task` does not remain
    // suspended in the clock's timer queue until its scheduled refresh sleep duration elapses.
    backgroundTask?.cancel()
    activeRefreshTask?.cancel()
  }

  /// Whether a proactive background refresh task handle is currently stored.
  ///
  /// Used by unit tests to observe the background refresh loop lifecycle.
  var hasBackgroundTask: Bool {
    self.backgroundTask != nil
  }

  /// Cancels the proactive background refresh task, if any.
  ///
  /// In production the background task is only cancelled from `deinit`. Unit tests call this
  /// method to simulate that cancellation path while the cache is still alive.
  func cancelBackgroundRefresh() {
    self.backgroundTask?.cancel()
  }

  /// Retrieves a valid token, instantly returning cached data if available.
  ///
  /// If missing/expired, awaits the active refresh task (sharing it concurrently to prevent thundering herds)
  /// and lazily starts the proactive background refresh loop.
  func token() async throws -> AccessToken {
    if let cached = self.cachedToken, !self.isExpired(cached) {
      return cached
    }

    if let error = self.permanentError {
      throw error
    }

    let task = self.triggerRefresh()

    do {
      let token = try await task.value
      // Multiple concurrent callers (or the background loop) may await the same `task`.
      // Because actor execution is reentrant across `await`, only the first waiter to resume
      // while `self.activeRefreshTask == task` should update state and start the background loop.
      if self.activeRefreshTask == task {
        self.updateCache(with: token)
        if let expirationDate = token.expirationDate {
          self.startBackgroundRefreshIfNeeded(
            initialSleep: self.refreshSleepDuration(for: expirationDate)
          )
        }
      }
      return token
    } catch {
      // Guard on `self.activeRefreshTask == task` so a later-resuming waiter from a failed attempt
      // does not clear a newer `activeRefreshTask` started after the first waiter resumed.
      if self.activeRefreshTask == task {
        self.clearActiveTask()
        // Exclude `CancellationError` before evaluating `isRetryable` / `shouldCachePermanentError`
        // so providers with `isRetryable: { _ in false }` do not poison `permanentError` on cancel.
        if !(error is CancellationError) {
          if self.isRetryable(error) {
            self.startBackgroundRefreshIfNeeded(initialSleep: self.transientErrorSleepDuration())
          } else if self.shouldCachePermanentError(error) {
            self.permanentError = error
          }
        }
      }
      throw error
    }
  }

  // MARK: - Private Helpers

  /// Lazily spawns the proactive background refresh loop if it is not already running.
  ///
  /// - Parameter initialSleep: The sleep duration before the first background refresh check,
  ///   passed as an `@autoclosure` so jitter is only evaluated when the task is first created.
  private func startBackgroundRefreshIfNeeded(initialSleep: @autoclosure () -> Duration) {
    guard self.backgroundTask == nil else {
      return
    }

    let initialSleepDuration = initialSleep()
    let clock = self.clock
    self.backgroundTaskID &+= 1
    let taskID = self.backgroundTaskID

    self.backgroundTask = Task { [weak self] in
      // Sleep for the initial token's refresh window (or transient error backoff) before entering
      // the loop. Because `token()` just completed the initial fetch, sleeping first prevents an
      // immediate duplicate fetch if the initial token already had a short lifetime (`<= normalRefreshSlack`),
      // and avoids holding a strong reference to `self` while suspended on the clock.
      try? await clock.sleep(for: initialSleepDuration)

      while !Task.isCancelled {
        let action: RefreshAction? = await { [weak self] in
          guard let self = self else { return nil }
          return await self.checkStateAndTriggerRefresh(taskID: taskID)
        }()

        guard let action = action else {
          break
        }

        switch action {
        case .sleep(let duration):
          try? await clock.sleep(for: duration)
        case .terminate:
          return
        }
      }

      await self?.clearBackgroundRefresh(taskID: taskID)
    }
  }

  private func isExpired(_ token: AccessToken) -> Bool {
    guard let expirationDate = token.expirationDate else {
      return false
    }
    return !(expirationDate > timeSource.now)
  }

  private func isStale(_ token: AccessToken) -> Bool {
    guard let expirationDate = token.expirationDate else {
      return false
    }
    let timeUntilExpiry = expirationDate.timeIntervalSince(timeSource.now)
    return !(timeUntilExpiry > Self.durationSeconds(self.normalRefreshSlack))
  }

  private static func durationSeconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds)
      + Double(duration.components.attoseconds) / attosecondsPerSecond
  }

  private func triggerRefresh() -> Task<AccessToken, any Error> {
    if let task = self.activeRefreshTask {
      return task
    }

    let task = Task {
      return try await self.provider.fetchToken()
    }
    self.activeRefreshTask = task
    return task
  }

  private func updateCache(with token: AccessToken) {
    self.cachedToken = token
    self.activeRefreshTask = nil
  }

  private func clearActiveTask() {
    self.activeRefreshTask = nil
  }

  private func refreshSleepDuration(for expirationDate: Date) -> Duration {
    let timeUntilExpiry = expirationDate.timeIntervalSince(timeSource.now)
    guard timeUntilExpiry.isFinite else {
      return timeUntilExpiry > 0 ? maxTokenRefreshSleepDuration : .seconds(1)
    }

    let maxSleepSeconds = Self.durationSeconds(maxTokenRefreshSleepDuration)
    let normalSlackSeconds = min(
      max(0, Self.durationSeconds(self.normalRefreshSlack)),
      maxSleepSeconds
    )
    if timeUntilExpiry >= maxSleepSeconds + normalSlackSeconds {
      return maxTokenRefreshSleepDuration
    }

    let duration: Duration = timeUntilExpiry <= 0 ? .zero : .seconds(timeUntilExpiry)
    let sleepDuration: Duration

    if duration > self.normalRefreshSlack {
      let minSleep = duration - self.normalRefreshSlack
      let maxSleep = duration - self.shortRefreshSlack
      if maxSleep > minSleep, let jitter = self.jitter {
        sleepDuration = min(max(jitter(minSleep...maxSleep), minSleep), maxSleep)
      } else {
        sleepDuration = minSleep
      }
    } else if duration > self.shortRefreshSlack {
      if let jitter = self.jitter {
        let maxSleep = min(self.shortRefreshSlack, duration)
        if maxSleep > .zero {
          sleepDuration = min(max(jitter(.zero...maxSleep), .zero), maxSleep)
        } else {
          sleepDuration = self.shortRefreshSlack
        }
      } else {
        sleepDuration = self.shortRefreshSlack
      }
    } else {
      if let jitter = self.jitter {
        let maxSleep: Duration =
          duration > .zero ? min(self.shortRefreshSlack, duration) : .seconds(1)
        if maxSleep > .zero {
          sleepDuration = min(max(jitter(.zero...maxSleep), .zero), maxSleep)
        } else {
          sleepDuration = .seconds(1)
        }
      } else {
        sleepDuration = .seconds(1)
      }
    }
    return min(sleepDuration, maxTokenRefreshSleepDuration)
  }

  private func transientErrorSleepDuration() -> Duration {
    let sleepDuration: Duration
    if let jitter = self.jitter {
      sleepDuration = min(
        max(jitter(.zero...self.shortRefreshSlack), .zero), self.shortRefreshSlack)
    } else {
      sleepDuration = self.shortRefreshSlack
    }
    return min(sleepDuration, maxTokenRefreshSleepDuration)
  }

  private func checkStateAndTriggerRefresh(taskID: UInt64) async -> RefreshAction {
    if Task.isCancelled {
      return self.terminateBackgroundRefresh(taskID: taskID)
    }
    if let _ = self.permanentError {
      return self.terminateBackgroundRefresh(taskID: taskID)
    }

    // If we already have a valid, non-stale token, sleep until scheduled refresh
    if let cached = self.cachedToken, !self.isStale(cached) {
      guard let expirationDate = cached.expirationDate else {
        return self.terminateBackgroundRefresh(taskID: taskID)
      }
      let sleepDuration = self.refreshSleepDuration(for: expirationDate)
      if sleepDuration > .zero {
        return .sleep(sleepDuration)
      }
    }

    let task = self.triggerRefresh()

    do {
      let token = try await task.value
      if self.activeRefreshTask == task {
        self.updateCache(with: token)
      }

      guard let expirationDate = token.expirationDate else {
        return self.terminateBackgroundRefresh(taskID: taskID)
      }
      return .sleep(self.refreshSleepDuration(for: expirationDate))
    } catch {
      if self.activeRefreshTask == task {
        self.clearActiveTask()
      }
      // A cancelled background loop exits without classifying the error, so it never records
      // `permanentError`.
      if Task.isCancelled {
        return self.terminateBackgroundRefresh(taskID: taskID)
      }
      // The background task itself is not cancelled, so a `CancellationError` came from the
      // provider (for example, an internal timeout). Treat it as transient, like `token()` does.
      if error is CancellationError {
        return .sleep(self.transientErrorSleepDuration())
      }

      if self.isRetryable(error) {
        // Handle transient errors by sleeping with jitter and retrying
        return .sleep(self.transientErrorSleepDuration())
      }

      // On non-retryable errors, break the loop to prevent endless polling, latching
      // `permanentError` only when the failure is known to be permanent.
      if self.shouldCachePermanentError(error) {
        self.permanentError = error
      }
      return self.terminateBackgroundRefresh(taskID: taskID)
    }
  }

  /// Clears the background task handle when `taskID` matches the active task.
  private func clearBackgroundRefresh(taskID: UInt64) {
    if self.backgroundTaskID == taskID {
      self.backgroundTask = nil
    }
  }

  /// Clears the background task handle for `taskID` and returns `.terminate`.
  ///
  /// Clearing on the actor, in the same step that decides to terminate, ensures a concurrent
  /// `token()` call never observes a terminating task as running and skips restarting the loop.
  private func terminateBackgroundRefresh(taskID: UInt64) -> RefreshAction {
    self.clearBackgroundRefresh(taskID: taskID)
    return .terminate
  }
}

extension TokenCache where C == ContinuousClock {
  /// Initializes the cache wrapping a concrete token provider source using the system ContinuousClock.
  init(
    provider: any TokenProvider,
    normalRefreshSlack: Duration = defaultNormalRefreshSlack,
    shortRefreshSlack: Duration = defaultShortRefreshSlack,
    jitter: JitterGenerator? = nil,
    isRetryable: @Sendable @escaping (any Error) -> Bool = { _ in true },
    shouldCachePermanentError: @Sendable @escaping (any Error) -> Bool = { _ in true }
  ) {
    self.init(
      provider: provider,
      clock: ContinuousClock(),
      normalRefreshSlack: normalRefreshSlack,
      shortRefreshSlack: shortRefreshSlack,
      jitter: jitter,
      isRetryable: isRetryable,
      shouldCachePermanentError: shouldCachePermanentError
    )
  }
}

extension TokenCache: CustomDebugStringConvertible {
  nonisolated var debugDescription: String {
    return "TokenCache"
  }
}
