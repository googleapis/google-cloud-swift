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
final class DownloadStallWatchdog: Sendable {
  enum TriggerReason: Sendable, Equatable {
    case stall
    case globalDeadline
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
    var wakeCont: CheckedContinuation<Void, Never>? = nil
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
    state.withLock { $0.triggered }
  }

  /// Arms the watchdog for an active pull until `deadline`.
  ///
  /// - Returns: `true` if the watchdog had already triggered before this pull began.
  @discardableResult
  func beginPull(deadline: ContinuousClock.Instant, isGlobalDeadline: Bool) -> Bool {
    let now = clock.now()
    let initial = deadline > now ? (deadline - now) : nil
    let (alreadyTriggered, oldTask, wake) = state.withLock {
      s -> (Bool, Task<Void, Never>?, CheckedContinuation<Void, Never>?) in
      if s.triggered != nil { return (true, nil, nil) }
      if s.isStopped { return (false, nil, nil) }
      s.inActivePull = true
      s.activeDeadline = deadline
      s.isGlobalDeadline = isGlobalDeadline
      if let cont = s.wakeCont {
        s.initialSleep = initial
        s.wakeCont = nil
        return (false, nil, cont)
      }
      if s.watchdogTask == nil {
        s.initialSleep = initial
        s.taskGeneration &+= 1
        let gen = s.taskGeneration
        s.watchdogTask = Task { [weak self] in await self?.runLoop(generation: gen) }
        return (false, nil, nil)
      }
      guard let sleepUntil = s.sleepUntil else {
        s.initialSleep = initial; return (false, nil, nil)
      }
      if deadline < sleepUntil {
        s.initialSleep = initial
        let old = s.watchdogTask
        s.sleepUntil = nil
        s.taskGeneration &+= 1
        let gen = s.taskGeneration
        s.watchdogTask = Task { [weak self] in await self?.runLoop(generation: gen) }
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
    state.withLock { s in
      s.inActivePull = false; s.activeDeadline = nil; s.initialSleep = nil
      return s.triggered
    }
  }

  /// Permanently stops the watchdog and cancels its background timer task.
  func stop() {
    let (task, wake) = state.withLock {
      s -> (Task<Void, Never>?, CheckedContinuation<Void, Never>?) in
      s.isStopped = true
      s.inActivePull = false
      s.activeDeadline = nil
      s.sleepUntil = nil
      s.initialSleep = nil
      s.taskGeneration &+= 1
      let t = s.watchdogTask
      s.watchdogTask = nil
      let w = s.wakeCont
      s.wakeCont = nil
      return (t, w)
    }
    task?.cancel()
    wake?.resume()
  }

  private func runLoop(generation: UInt64) async {
    enum Action: Sendable {
      case exit
      case park
      case trigger
      case sleep(Duration)
    }
    while !Task.isCancelled {
      let action: Action = state.withLock { s in
        guard !s.isStopped, s.triggered == nil, s.taskGeneration == generation else {
          return .exit
        }
        s.sleepUntil = nil
        guard s.inActivePull, let deadline = s.activeDeadline else {
          s.initialSleep = nil; return .park
        }
        if let initial = s.initialSleep {
          s.initialSleep = nil; s.sleepUntil = deadline; return .sleep(initial)
        }
        let now = clock.now()
        if now >= deadline {
          s.triggered = s.isGlobalDeadline ? .globalDeadline : .stall
          s.inActivePull = false
          s.activeDeadline = nil
          s.watchdogTask = nil
          return .trigger
        }
        s.sleepUntil = deadline
        return .sleep(deadline - now)
      }
      switch action {
      case .exit:
        return
      case .trigger:
        onTimeout()
        return
      case .park:
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          let shouldResume = state.withLock { s -> Bool in
            if s.isStopped || s.triggered != nil || s.taskGeneration != generation
              || (s.inActivePull && s.activeDeadline != nil)
            {
              return true
            }
            s.wakeCont = cont
            return false
          }
          if shouldResume { cont.resume() }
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
}
