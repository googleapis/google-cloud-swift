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

import Synchronization
import Testing
@testable import GoogleCloudStorage

/// Deterministic virtual clock implementing ``StorageClock`` for unit tests.
final class TestClock: StorageClock, Sendable {
  private struct State: Sendable {
    var offset: Duration = .zero
    var nextGeneration: Int = 0
    var sleepers:
      [Int: (deadlineOffset: Duration, continuation: CheckedContinuation<Void, any Error>)] =
        [:]
    var sleeperWaiters: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)] = []

    mutating func registerSleeper(
      generation: Int,
      deadlineOffset: Duration,
      continuation: CheckedContinuation<Void, any Error>
    ) -> (
      immediateResult: Result<Void, any Error>?,
      readyWaiters: [CheckedContinuation<Void, Never>]
    ) {
      if Task.isCancelled {
        return (.failure(CancellationError()), [])
      }
      if deadlineOffset <= offset {
        return (.success(()), [])
      }
      sleepers[generation] = (deadlineOffset, continuation)
      let currentCount = sleepers.count
      var ready: [CheckedContinuation<Void, Never>] = []
      var remaining: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
      for waiter in sleeperWaiters {
        if currentCount >= waiter.targetCount {
          ready.append(waiter.continuation)
        } else {
          remaining.append(waiter)
        }
      }
      sleeperWaiters = remaining
      return (nil, ready)
    }

    mutating func removeSleeper(generation: Int) -> CheckedContinuation<Void, any Error>? {
      sleepers.removeValue(forKey: generation)?.continuation
    }

    mutating func advance(by duration: Duration) -> [CheckedContinuation<Void, any Error>] {
      if duration > .zero {
        offset += duration
      }
      let currentOffset = offset
      let readyKeys = sleepers.compactMap { key, value in
        value.deadlineOffset <= currentOffset ? key : nil
      }
      var ready: [CheckedContinuation<Void, any Error>] = []
      for key in readyKeys {
        if let sleeper = sleepers.removeValue(forKey: key) {
          ready.append(sleeper.continuation)
        }
      }
      return ready
    }
  }

  private let base: ContinuousClock.Instant = .now
  private let state = Mutex(State())

  var sleeperCount: Int {
    state.withLock { $0.sleepers.count }
  }

  func now() -> ContinuousClock.Instant {
    base + state.withLock { $0.offset }
  }

  func sleep(for duration: Duration) async throws {
    if Task.isCancelled {
      throw CancellationError()
    }
    if duration <= .zero {
      return
    }
    let generation = state.withLock { state in
      let g = state.nextGeneration
      state.nextGeneration += 1
      return g
    }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let (immediateResult, readyWaiters) = state.withLock { state in
          state.registerSleeper(
            generation: generation,
            deadlineOffset: state.offset + duration,
            continuation: continuation
          )
        }
        for waiter in readyWaiters {
          waiter.resume()
        }
        if let immediateResult {
          continuation.resume(with: immediateResult)
        }
      }
    } onCancel: {
      let continuation = state.withLock { $0.removeSleeper(generation: generation) }
      continuation?.resume(throwing: CancellationError())
    }
  }

  func sleeperWaiting(count: Int = 1) async {
    if count <= 0 || state.withLock({ $0.sleepers.count >= count }) {
      return
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let readyImmediately = state.withLock { state -> Bool in
        if state.sleepers.count >= count {
          return true
        }
        state.sleeperWaiters.append((targetCount: count, continuation: continuation))
        return false
      }
      if readyImmediately {
        continuation.resume()
      }
    }
  }

  func advance(by duration: Duration) {
    let ready = state.withLock { $0.advance(by: duration) }
    for continuation in ready {
      continuation.resume()
    }
  }
}
