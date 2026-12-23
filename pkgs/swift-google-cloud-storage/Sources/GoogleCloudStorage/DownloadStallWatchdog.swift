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

/// Persistent per-attempt stall and deadline watchdog for streaming downloads.
///
/// Reuses a single sleeping timer task across healthy chunks instead of allocating a
/// `withThrowingTaskGroup` and `clock.sleep` per chunk. Consumer pauses between pulls do not
/// trigger timeouts because `inActivePull` is only armed inside ``beginPull(deadline:isGlobalDeadline:)``.
///
/// Callers and the background timer `Task` coordinate through `state` (`Mutex<State>`):
/// 1. `beginPull(deadline:isGlobalDeadline:)` arms `inActivePull` and `activeDeadline`, spawning
///    a single sleeping loop (or replacing it only when `deadline < sleepUntil`) via `taskGeneration`.
/// 2. `endPull()` clears `inActivePull` without cancelling the sleeping timer; if it fires during
///    a consumer pause, the loop parks on `wakeContinuation` (`WakeContinuation`) until the next pull.
/// 3. `stop()` (also invoked from `deinit`) advances `taskGeneration`, cancels the loop `Task`,
///    and resumes any parked `wakeContinuation`. See `doc/design/storage_timeouts_spec.md`
///    ("Stall Detection Cases").
final class DownloadStallWatchdog: Sendable {
  enum TriggerReason: Sendable, Equatable {
    case stall
    case globalDeadline
  }

  /// Continuation suspended by the background watchdog loop while parked between chunk pulls.
  private typealias WakeContinuation = CheckedContinuation<Void, Never>

  private enum LoopAction: Sendable {
    case exit
    case park
    case trigger
    case sleep(Duration)
  }

  private struct State: Sendable {
    var inActivePull = false
    var activeDeadline: ContinuousClock.Instant? = nil
    var isGlobalDeadline = false
    var sleepUntil: ContinuousClock.Instant? = nil
    var initialSleep: Duration? = nil
    var triggered: TriggerReason? = nil
    var isStopped = false
    var taskGeneration: UInt64 = 0
    var wakeContinuation: WakeContinuation? = nil
    var watchdogTask: Task<Void, Never>? = nil
  }

  private let clock: any StorageClock
  private let onTimeout: @Sendable () -> Void
  private let state = Mutex(State())

  init(clock: any StorageClock, onTimeout: @escaping @Sendable () -> Void) {
    self.clock = clock
    self.onTimeout = onTimeout
  }

  deinit {
    stop()
  }

  var triggeredReason: TriggerReason? {
    state.withLock { state in state.triggered }
  }

  /// Returns `true` when the background watchdog loop is parked waiting for the next pull.
  var isParked: Bool {
    state.withLock { state in state.wakeContinuation != nil }
  }

  /// Arms the watchdog for an active pull until `deadline`.
  ///
  /// - Returns: `true` if the watchdog had already triggered before this pull began.
  @discardableResult
  func beginPull(deadline: ContinuousClock.Instant, isGlobalDeadline: Bool) -> Bool {
    let now = clock.now()
    let initial = deadline > now ? (deadline - now) : nil
    let (alreadyTriggered, oldTask, wake): (Bool, Task<Void, Never>?, WakeContinuation?) =
      state.withLock { state in
        if state.triggered != nil {
          return (true, nil, nil)
        }
        if state.isStopped {
          return (false, nil, nil)
        }
        state.inActivePull = true
        state.activeDeadline = deadline
        state.isGlobalDeadline = isGlobalDeadline
        if let continuation = state.wakeContinuation {
          state.initialSleep = initial
          state.wakeContinuation = nil
          return (false, nil, continuation)
        }
        if state.watchdogTask == nil {
          state.initialSleep = initial
          state.taskGeneration &+= 1
          state.watchdogTask = makeWatchdogTask(generation: state.taskGeneration)
          return (false, nil, nil)
        }
        guard let sleepUntil = state.sleepUntil else {
          state.initialSleep = initial
          return (false, nil, nil)
        }
        if deadline < sleepUntil {
          state.initialSleep = initial
          let old = state.watchdogTask
          state.sleepUntil = nil
          state.taskGeneration &+= 1
          state.watchdogTask = makeWatchdogTask(generation: state.taskGeneration)
          return (false, old, nil)
        }
        return (false, nil, nil)
      }
    oldTask?.cancel()
    wake?.resume()
    return alreadyTriggered
  }

  /// Marks the active pull complete without cancelling the persistent sleeping timer.
  @discardableResult
  func endPull() -> TriggerReason? {
    state.withLock { state in
      state.inActivePull = false
      state.activeDeadline = nil
      state.initialSleep = nil
      return state.triggered
    }
  }

  /// Permanently stops the watchdog and cancels its background timer task.
  func stop() {
    let (task, wake): (Task<Void, Never>?, WakeContinuation?) = state.withLock { state in
      state.isStopped = true
      state.inActivePull = false
      state.activeDeadline = nil
      state.sleepUntil = nil
      state.initialSleep = nil
      state.taskGeneration &+= 1
      let activeTask = state.watchdogTask
      state.watchdogTask = nil
      let parkedWake = state.wakeContinuation
      state.wakeContinuation = nil
      return (activeTask, parkedWake)
    }
    task?.cancel()
    wake?.resume()
  }

  private func makeWatchdogTask(generation: UInt64) -> Task<Void, Never> {
    let clock = self.clock
    let onTimeout = self.onTimeout
    let weakWatchdog: @Sendable () -> DownloadStallWatchdog? = { [weak self] in self }
    return Task {
      await Self.runLoop(
        generation: generation, clock: clock, onTimeout: onTimeout, watchdog: weakWatchdog)
    }
  }

  private static func runLoop(
    generation: UInt64,
    clock: any StorageClock,
    onTimeout: @escaping @Sendable () -> Void,
    watchdog: @Sendable () -> DownloadStallWatchdog?
  ) async {
    while !Task.isCancelled {
      guard let action = watchdog()?.nextAction(generation: generation) else {
        return
      }
      switch action {
      case .exit:
        return
      case .trigger:
        onTimeout()
        return
      case .park:
        await withCheckedContinuation { (continuation: WakeContinuation) in
          guard let current = watchdog() else {
            continuation.resume()
            return
          }
          current.registerWake(continuation, generation: generation)
        }
      case .sleep(let duration):
        do {
          try await clock.sleep(for: duration)
        } catch {
          return
        }
      }
    }
  }

  private func nextAction(generation: UInt64) -> LoopAction {
    state.withLock { state in
      guard !state.isStopped, state.triggered == nil, state.taskGeneration == generation else {
        return .exit
      }
      state.sleepUntil = nil
      guard state.inActivePull, let deadline = state.activeDeadline else {
        state.initialSleep = nil
        return .park
      }
      if let initial = state.initialSleep {
        state.initialSleep = nil
        state.sleepUntil = deadline
        return .sleep(initial)
      }
      let now = clock.now()
      if now >= deadline {
        state.triggered = state.isGlobalDeadline ? .globalDeadline : .stall
        state.inActivePull = false
        state.activeDeadline = nil
        state.watchdogTask = nil
        return .trigger
      }
      state.sleepUntil = deadline
      return .sleep(deadline - now)
    }
  }

  private func registerWake(_ continuation: WakeContinuation, generation: UInt64) {
    let shouldResume: Bool = state.withLock { state in
      if state.isStopped || state.triggered != nil || state.taskGeneration != generation
        || (state.inActivePull && state.activeDeadline != nil)
      {
        return true
      }
      state.wakeContinuation = continuation
      return false
    }
    if shouldResume {
      continuation.resume()
    }
  }
}
