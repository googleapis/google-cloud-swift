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

@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import Synchronization
import Testing

private final class SleepRecordingClock: StorageClock, Sendable {
  let inner = TestClock()
  let sleepDurations = Mutex<[Duration]>([])

  func now() -> ContinuousClock.Instant { inner.now() }

  func sleep(for duration: Duration) async throws {
    sleepDurations.withLock { durations in durations.append(duration) }
    try await inner.sleep(for: duration)
  }

  func sleeperWaiting(count: Int = 1) async {
    await inner.sleeperWaiting(count: count)
  }

  func advance(by duration: Duration) {
    inner.advance(by: duration)
  }
}

private final class TimeoutRecorder: Sendable {
  private struct State: Sendable {
    var count = 0
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  var count: Int { state.withLock { state in state.count } }

  func fire() {
    let waiters: [CheckedContinuation<Void, Never>] = state.withLock { state in
      state.count += 1
      let copy = state.waiters
      state.waiters.removeAll(keepingCapacity: false)
      return copy
    }
    for w in waiters { w.resume() }
  }

  func wait() async {
    if state.withLock({ state in state.count > 0 }) { return }
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      let ready: Bool = state.withLock { state in
        if state.count > 0 { return true }
        state.waiters.append(cont)
        return false
      }
      if ready { cont.resume() }
    }
  }
}

@Suite struct DownloadStallWatchdogTests {
  @Test func healthyMultiChunkFastPathReusesSingleSleep() async throws {
    let clock = SleepRecordingClock()
    let recorder = TimeoutRecorder()
    let watchdog = DownloadStallWatchdog(clock: clock) { recorder.fire() }

    for i in 0..<20 {
      let alreadyTriggered = watchdog.beginPull(
        deadline: clock.now() + .seconds(10), isGlobalDeadline: false)
      #expect(!alreadyTriggered)
      if i == 0 {
        await clock.sleeperWaiting()
      }
      #expect(watchdog.endPull() == nil)
    }

    #expect(clock.sleepDurations.withLock { durations in durations } == [.seconds(10)])
    #expect(recorder.count == 0)
    watchdog.stop()
  }

  @Test func consumerPausePastInitialDeadlineParksWithoutTriggering() async throws {
    let clock = SleepRecordingClock()
    let recorder = TimeoutRecorder()
    let watchdog = DownloadStallWatchdog(clock: clock) { recorder.fire() }

    // Chunk 1 starts and completes cleanly.
    watchdog.beginPull(deadline: clock.now() + .seconds(5), isGlobalDeadline: false)
    await clock.sleeperWaiting()
    #expect(watchdog.endPull() == nil)

    // Consumer pauses for 20s (> 5s): initial timer wakes while inActivePull == false and parks.
    clock.advance(by: .seconds(20))
    try await waitUntilParked(watchdog)
    #expect(recorder.count == 0)
    #expect(watchdog.triggeredReason == nil)

    // Chunk 2 resumes with a fresh 5s deadline, then stalls past that deadline.
    watchdog.beginPull(deadline: clock.now() + .seconds(5), isGlobalDeadline: false)
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(5))
    await recorder.wait()

    #expect(recorder.count == 1)
    #expect(watchdog.triggeredReason == .stall)
    watchdog.stop()
  }

  @Test func globalDeadlineAndEarlierDeadlineRescheduling() async throws {
    let clock = SleepRecordingClock()
    let recorder = TimeoutRecorder()
    let watchdog = DownloadStallWatchdog(clock: clock) { recorder.fire() }

    // Chunk 1 sleeps until t = 10s.
    watchdog.beginPull(deadline: clock.now() + .seconds(10), isGlobalDeadline: false)
    await clock.sleeperWaiting()
    #expect(watchdog.endPull() == nil)

    // Advance to t = 2s, then start Chunk 2 with an earlier global deadline at t = 5s (< 10s).
    clock.advance(by: .seconds(2))
    watchdog.beginPull(deadline: clock.now() + .seconds(3), isGlobalDeadline: true)
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(3))
    await recorder.wait()

    let recordedDurations = clock.sleepDurations.withLock { durations in durations }
    #expect(recordedDurations == [.seconds(10), .seconds(3)])
    #expect(recorder.count == 1)
    #expect(watchdog.triggeredReason == .globalDeadline)
    #expect(watchdog.endPull() == .globalDeadline)
    watchdog.stop()
  }

  @Test func stopAndDeinitDoNotTriggerOnTimeout() async throws {
    let clock = SleepRecordingClock()
    let recorder = TimeoutRecorder()

    do {
      let watchdog = DownloadStallWatchdog(clock: clock) { recorder.fire() }
      watchdog.beginPull(deadline: clock.now() + .seconds(5), isGlobalDeadline: false)
      await clock.sleeperWaiting()
      watchdog.endPull()
      watchdog.stop()
      _ = watchdog
    }

    clock.advance(by: .seconds(10))
    await Task.yield()
    #expect(recorder.count == 0)
  }

  @Test func stopDuringActivePullWithoutEndPullDoesNotTrigger() async throws {
    let clock = SleepRecordingClock()
    let recorder = TimeoutRecorder()
    let watchdog = DownloadStallWatchdog(clock: clock) { recorder.fire() }

    watchdog.beginPull(deadline: clock.now() + .seconds(5), isGlobalDeadline: false)
    await clock.sleeperWaiting()
    watchdog.stop()

    clock.advance(by: .seconds(10))
    await Task.yield()
    #expect(recorder.count == 0)
    #expect(watchdog.triggeredReason == nil)
    #expect(watchdog.endPull() == nil)
    #expect(!watchdog.beginPull(deadline: clock.now() + .seconds(5), isGlobalDeadline: false))
  }

  @Test func deinitWhileSleepingWithoutStopHasNoRetainCycle() async throws {
    let sleepingClock = SleepRecordingClock()
    let sleepingRecorder = TimeoutRecorder()

    @Sendable
    func dropWhileSleeping() async -> Bool {
      weak var weakWatchdog: DownloadStallWatchdog?
      do {
        let watchdog = DownloadStallWatchdog(clock: sleepingClock) { sleepingRecorder.fire() }
        weakWatchdog = watchdog
        watchdog.beginPull(deadline: sleepingClock.now() + .seconds(5), isGlobalDeadline: false)
        await sleepingClock.sleeperWaiting()
      }
      return weakWatchdog == nil
    }

    #expect(await dropWhileSleeping())
    sleepingClock.advance(by: .seconds(10))
    await Task.yield()
    #expect(sleepingRecorder.count == 0)
  }

  @Test func deinitWhileParkedWithoutStopHasNoRetainCycle() async throws {
    let parkedClock = SleepRecordingClock()
    let parkedRecorder = TimeoutRecorder()

    @Sendable
    func dropWhileParked() async throws -> Bool {
      weak var weakWatchdog: DownloadStallWatchdog?
      do {
        let watchdog = DownloadStallWatchdog(clock: parkedClock) { parkedRecorder.fire() }
        weakWatchdog = watchdog
        watchdog.beginPull(deadline: parkedClock.now() + .seconds(5), isGlobalDeadline: false)
        await parkedClock.sleeperWaiting()
        watchdog.endPull()
        parkedClock.advance(by: .seconds(10))
        try await waitUntilParked(watchdog)
      }
      return weakWatchdog == nil
    }

    #expect(try await dropWhileParked())
    parkedClock.advance(by: .seconds(10))
    await Task.yield()
    #expect(parkedRecorder.count == 0)
  }

  private func waitUntilParked(_ watchdog: DownloadStallWatchdog) async throws {
    for _ in 0..<100 {
      if watchdog.isParked {
        return
      }
      await Task.yield()
    }
    for _ in 0..<200 {
      if watchdog.isParked {
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(watchdog.isParked)
  }
}
