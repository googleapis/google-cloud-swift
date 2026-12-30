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

import AsyncHTTPClient
import GoogleGax
import NIOCore
import Synchronization
import Testing
@testable import GoogleCloudStorage

private struct UploadSourceTestError: Error, Sendable, Equatable {}

private final class MonitorSignal: Sendable {
  private struct State: Sendable {
    var fired = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  func fire() {
    let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      guard !s.fired else { return [] }
      s.fired = true
      let copy = s.waiters
      s.waiters.removeAll(keepingCapacity: false)
      return copy
    }
    for w in waiters { w.resume() }
  }

  func wait() async {
    if state.withLock({ $0.fired }) { return }
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      let ready = state.withLock { s -> Bool in
        if s.fired { return true }
        s.waiters.append(cont)
        return false
      }
      if ready { cont.resume() }
    }
  }
}

private struct ScriptedBufferSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  let produce: @Sendable () async throws -> ByteBuffer?

  struct AsyncIterator: AsyncIteratorProtocol {
    let produce: @Sendable () async throws -> ByteBuffer?
    mutating func next() async throws -> ByteBuffer? {
      try await produce()
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(produce: produce)
  }
}

@Suite struct UploadStallMonitorTests {
  @Test func slicesLargeBufferInto256KiBChunksAndPreservesBytes() async throws {
    let totalBytes = 600 * 1024
    let sourceBytes = (0..<totalBytes).map { UInt8($0 & 0xFF) }
    var fullBuffer = ByteBuffer()
    fullBuffer.writeBytes(sourceBytes)

    let chunks = Mutex<[ByteBuffer]>([fullBuffer])
    let seq = ScriptedBufferSequence {
      chunks.withLock { list in
        list.isEmpty ? nil : list.removeFirst()
      }
    }

    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1_048_576, timeout: .seconds(10)))
    let monitor = UploadStallMonitor(
      stallDetector: detector, totalBodyBytes: UInt64(totalBytes), clock: clock)
    let tracked = ProgressTrackedUploadBody(seq, monitor: monitor)

    var sliceSizes: [Int] = []
    var collected: [UInt8] = []
    for try await slice in tracked {
      sliceSizes.append(slice.readableBytes)
      collected.append(contentsOf: slice.readableBytesView)
    }

    #expect(sliceSizes == [256 * 1024, 256 * 1024, 88 * 1024])
    #expect(collected == sourceBytes)
  }

  @Test func multiSliceAccountingChargesNetworkWaitBetweenSlicesOfSameBuffer() async throws {
    let totalBytes = 600 * 1024
    let fullBuffer = ByteBuffer(repeating: 0xAB, count: totalBytes)
    let chunks = Mutex<[ByteBuffer]>([fullBuffer])
    let seq = ScriptedBufferSequence {
      chunks.withLock { list in
        list.isEmpty ? nil : list.removeFirst()
      }
    }

    let clock = TestClock()
    // 1 MiB/s -> 256 KiB slice has expected duration 0.25s.
    let rate = 1_048_576
    let timeout = Duration.seconds(10)
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))
    let monitor = UploadStallMonitor(
      stallDetector: detector, totalBodyBytes: UInt64(totalBytes), clock: clock)
    let tracked = ProgressTrackedUploadBody(seq, monitor: monitor)
    var iterator = tracked.makeAsyncIterator()

    // Slice 1: 256 KiB yielded immediately.
    let slice1 = try await iterator.next()
    #expect(slice1?.readableBytes == 256 * 1024)

    // Slow network write for slice 1: 2s (> 0.25s expected) -> lag = 1.75s, activeStallElapsed = 1.75s.
    clock.advance(by: .seconds(2))
    let slice2 = try await iterator.next()
    #expect(slice2?.readableBytes == 256 * 1024)
    #expect(monitor.snapshotStallDetector().timeUntilStall() == .seconds(8.25))

    // Slow network write for slice 2: 5s -> activeStallElapsed = 6.75s, remaining = 3.25s.
    clock.advance(by: .seconds(5))
    let slice3 = try await iterator.next()
    #expect(slice3?.readableBytes == 88 * 1024)
    #expect(monitor.snapshotStallDetector().timeUntilStall() == .seconds(3.25))

    // Slow network write for slice 3: 4s -> activeStallElapsed = 10.75s >= 10s -> throws TransferStalledError.
    clock.advance(by: .seconds(4))
    do {
      _ = try await iterator.next()
      Issue.record(
        "Expected TransferStalledError when slice 3 network wait pushes stall past timeout")
    } catch let error as TransferStalledError {
      #expect(error.minimumRateBytesPerSecond == rate)
      #expect(error.stallTimeout == timeout)
      #expect(error.bytesTransferred == totalBytes)
      #expect(error.elapsed == .seconds(10.75))
      #expect(monitor.currentTerminalReason() == .stall(error))
    }
  }

  @Test func advanceSliceRecordsPreviousAndArmsNextInSingleStep() throws {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5)))
    let monitor = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 3000, clock: clock)

    monitor.beginSlice(bytes: 1000, at: clock.now())
    clock.advance(by: .seconds(3))  // expected 1s -> lag 2s, activeStallElapsed 2s
    try monitor.advanceSlice(nextBytes: 1000, at: clock.now())
    #expect(monitor.snapshotStallDetector().timeUntilStall() == .seconds(3))

    clock.advance(by: .seconds(3))  // activeStallElapsed 5s >= 5s -> throws TransferStalledError
    #expect(throws: TransferStalledError.self) {
      try monitor.advanceSlice(nextBytes: 1000, at: clock.now())
    }
  }

  @Test func localSourceReadPauseIsExcludedAndEnforcesPositiveSleepFloor() async throws {
    let readStarted = MonitorSignal()
    let releaseRead = MonitorSignal()
    let returnedOnce = Mutex<Bool>(false)

    let seq = ScriptedBufferSequence {
      let alreadyReturned = returnedOnce.withLock { flag -> Bool in
        if flag { return true }
        flag = true
        return false
      }
      if alreadyReturned { return nil }
      readStarted.fire()
      await releaseRead.wait()
      return ByteBuffer(repeating: 0x01, count: 1024)
    }

    let clock = TestClock()
    // Configure a sub-10ms stall timeout to verify the 10ms watchdog sleep floor while reading.
    let tinyDetector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .milliseconds(1)))
    let monitor = UploadStallMonitor(
      stallDetector: tinyDetector, totalBodyBytes: 1024, clock: clock)
    let tracked = ProgressTrackedUploadBody(seq, monitor: monitor)

    let pullTask = Task {
      var iterator = tracked.makeAsyncIterator()
      return try await iterator.next()
    }

    await readStarted.wait()
    // Advance clock well past stallTimeout while blocked in local source read.
    clock.advance(by: .seconds(60))

    // Watchdog MUST NOT trigger stall while inLocalSourceRead == true, and sleeps >= 10ms.
    #expect(
      monitor.evaluateWatchdog(now: clock.now(), remainingTime: nil) == .sleep(.milliseconds(10)))
    // Sleep duration is still clamped to remainingTime when smaller than the 10ms floor.
    #expect(
      monitor.evaluateWatchdog(now: clock.now(), remainingTime: .milliseconds(4))
        == .sleep(.milliseconds(4)))

    releaseRead.fire()
    let buf = try await pullTask.value
    #expect(buf?.readableBytes == 1024)
    // Local read duration must not have been charged to StallDetector.
    #expect(monitor.snapshotStallDetector().timeUntilStall() == .milliseconds(1))
  }

  @Test func errorDuringUnderlyingNextResetsInLocalSourceReadFlag() async throws {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5)))
    let monitor = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 100, clock: clock)

    let seq = ScriptedBufferSequence {
      clock.advance(by: .seconds(1))
      throw UploadSourceTestError()
    }
    let tracked = ProgressTrackedUploadBody(seq, monitor: monitor)
    var iterator = tracked.makeAsyncIterator()

    await #expect(throws: UploadSourceTestError.self) {
      _ = try await iterator.next()
    }

    // Because `defer` cleared `inLocalSourceRead`, advancing past `timeout` triggers `.stall`.
    clock.advance(by: .seconds(5))
    guard case .trigger(.stall) = monitor.evaluateWatchdog(now: clock.now(), remainingTime: nil)
    else {
      Issue.record("Expected stall trigger after underlying error cleared inLocalSourceRead")
      return
    }
  }

  struct ResponsePhaseCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let totalBodyBytes: UInt64
    let rate: Int
    let stallTimeout: Duration
    let remainingTime: Duration?
    let expectedSleep: Duration
  }

  @Test(arguments: [
    ResponsePhaseCase(
      testDescription: "10 MiB body at 1 MiB/s uses 4 MiB drain (4s) + stallTimeout (10s) = 14s",
      totalBodyBytes: 10 * 1024 * 1024,
      rate: 1_048_576,
      stallTimeout: .seconds(10),
      remainingTime: nil,
      expectedSleep: .seconds(14)
    ),
    ResponsePhaseCase(
      testDescription: "1 MiB body at 1 MiB/s uses 1 MiB drain (1s) + stallTimeout (10s) = 11s",
      totalBodyBytes: 1024 * 1024,
      rate: 1_048_576,
      stallTimeout: .seconds(10),
      remainingTime: nil,
      expectedSleep: .seconds(11)
    ),
    ResponsePhaseCase(
      testDescription: "10 MiB body at 1 B/s caps t_drain at 60s + stallTimeout (10s) = 70s",
      totalBodyBytes: 10 * 1024 * 1024,
      rate: 1,
      stallTimeout: .seconds(10),
      remainingTime: nil,
      expectedSleep: .seconds(70)
    ),
    ResponsePhaseCase(
      testDescription: "response phase sleep is clamped to remainingTime when smaller",
      totalBodyBytes: 10 * 1024 * 1024,
      rate: 1_048_576,
      stallTimeout: .seconds(10),
      remainingTime: .seconds(3),
      expectedSleep: .seconds(3)
    ),
  ])
  func responseWaitPhaseComputesDrainBudgetAndCapsAt60Seconds(_ testCase: ResponsePhaseCase)
    async throws
  {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(
        minimumRateBytesPerSecond: testCase.rate, timeout: testCase.stallTimeout))
    let monitor = UploadStallMonitor(
      stallDetector: detector, totalBodyBytes: testCase.totalBodyBytes, clock: clock)

    // Iterating an empty sequence immediately reaches EOF and invokes enterResponsePhase.
    let emptySeq = ScriptedBufferSequence { nil }
    let tracked = ProgressTrackedUploadBody(emptySeq, monitor: monitor)
    var iterator = tracked.makeAsyncIterator()
    #expect(try await iterator.next() == nil)

    let action = monitor.evaluateWatchdog(
      now: clock.now(), remainingTime: testCase.remainingTime)
    #expect(action == .sleep(testCase.expectedSleep))

    if testCase.remainingTime == nil {
      clock.advance(by: testCase.expectedSleep)
      guard case .trigger(.stall) = monitor.evaluateWatchdog(now: clock.now(), remainingTime: nil)
      else {
        Issue.record("Expected .trigger(.stall) once response phase deadline elapses")
        return
      }
    }
  }

  @Test func evaluateWatchdogPrecedenceAndTerminalReasonRetention() {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10)))
    let monitor = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)

    // Global deadline triggers .globalDeadline even while inLocalSourceRead == true.
    monitor.beginLocalSourceRead()
    #expect(
      monitor.evaluateWatchdog(now: clock.now(), remainingTime: .zero) == .trigger(.globalDeadline))
    #expect(monitor.currentTerminalReason() == .globalDeadline)

    // Once .globalDeadline is recorded, recordTerminalReasonIfUnset keeps the first reason.
    let stallErr = TransferStalledError(
      minimumRateBytesPerSecond: 1000,
      stallTimeout: .seconds(10),
      bytesTransferred: 0,
      elapsed: .seconds(10)
    )
    monitor.recordTerminalReasonIfUnset(.stall(stallErr))
    #expect(monitor.currentTerminalReason() == .globalDeadline)
    #expect(
      monitor.evaluateWatchdog(now: clock.now(), remainingTime: .seconds(5))
        == .trigger(.globalDeadline))

    // Conversely, on a fresh monitor where stall triggers first, terminalReason stays .stall.
    let monitor2 = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)
    clock.advance(by: .seconds(10))
    #expect(
      monitor2.evaluateWatchdog(now: clock.now(), remainingTime: nil) == .trigger(.stall(stallErr)))
    monitor2.recordTerminalReasonIfUnset(.globalDeadline)
    #expect(monitor2.currentTerminalReason() == .stall(stallErr))
  }

  @Test(arguments: [false, true])
  func withUploadStallWatchdogMapsStallToTransferStalledError(throwHTTPClientCancelled: Bool)
    async throws
  {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10)))
    let monitor = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)

    let task = Task {
      try await withUploadStallWatchdog(
        monitor: monitor, remainingTime: nil, clock: clock
      ) { () -> String in
        do {
          try await clock.sleep(for: .seconds(60))
        } catch {
          if throwHTTPClientCancelled {
            throw HTTPClientError.cancelled
          }
          throw error
        }
        return "unreachable"
      }
    }

    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(10))

    do {
      _ = try await task.value
      Issue.record("Expected TransferStalledError")
    } catch let error as TransferStalledError {
      #expect(error.minimumRateBytesPerSecond == 1000)
      #expect(error.stallTimeout == .seconds(10))
      #expect(monitor.currentTerminalReason() == .stall(error))
    }
  }

  @Test func withUploadStallWatchdogGlobalDeadlineTriggersElapsedTime() async throws {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10)))

    // Pre-expired remainingTime throws immediately without calling operation().
    let monitor1 = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)
    let invoked = Mutex<Bool>(false)
    do {
      _ = try await withUploadStallWatchdog(
        monitor: monitor1, remainingTime: .zero, clock: clock
      ) {
        invoked.withLock { $0 = true }
        return "unreachable"
      }
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
    }
    #expect(invoked.withLock { $0 } == false)

    // Mid-operation remainingTime expiry (< stallTimeout) maps to .exhausted(.elapsedTime).
    let monitor2 = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)
    let task = Task {
      try await withUploadStallWatchdog(
        monitor: monitor2, remainingTime: .seconds(4), clock: clock
      ) { () -> String in
        try await clock.sleep(for: .seconds(60))
        return "unreachable"
      }
    }

    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(4))

    do {
      _ = try await task.value
      Issue.record("Expected RequestError.exhausted(.elapsedTime)")
    } catch let error as RequestError {
      guard case .exhausted(.elapsedTime) = error else {
        Issue.record("Expected .exhausted(.elapsedTime), got \(error)")
        return
      }
    }
    #expect(monitor2.currentTerminalReason() == .globalDeadline)
  }

  @Test func withUploadStallWatchdogPreservesExternalCancellationAndWriteError() async throws {
    let clock = TestClock()
    let detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10)))

    // Case 1: External task cancellation preserves CancellationError when terminalReason == nil.
    let monitor1 = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)
    let cancelTask = Task {
      try await withUploadStallWatchdog(
        monitor: monitor1, remainingTime: nil, clock: clock
      ) { () -> String in
        try await clock.sleep(for: .seconds(60))
        return "unreachable"
      }
    }
    await clock.sleeperWaiting(count: 2)
    cancelTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelTask.value
    }
    #expect(monitor1.currentTerminalReason() == nil)

    // Case 2: WriteObjectError propagates directly when terminalReason == nil.
    let monitor2 = UploadStallMonitor(stallDetector: detector, totalBodyBytes: 1024, clock: clock)
    do {
      _ = try await withUploadStallWatchdog(
        monitor: monitor2, remainingTime: nil, clock: clock
      ) { () -> String in
        throw WriteObjectError.internalError("source failure")
      }
      Issue.record("Expected WriteObjectError.internalError")
    } catch let error as WriteObjectError {
      guard case .internalError(let msg) = error else {
        Issue.record("Expected .internalError, got \(error)")
        return
      }
      #expect(msg == "source failure")
    }
    #expect(monitor2.currentTerminalReason() == nil)
  }

  @Test(arguments: [
    (TransferStallTimeout(), 256 * 1024),
    (TransferStallTimeout(minimumRateBytesPerSecond: 1_048_576, timeout: .seconds(10)), 256 * 1024),
    (TransferStallTimeout(minimumRateBytesPerSecond: 10_000, timeout: .seconds(10)), 50_000),
    (TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(30)), 15_360),
    (TransferStallTimeout(minimumRateBytesPerSecond: 1, timeout: .seconds(10)), 4096),
    (TransferStallTimeout.disabled, 256 * 1024),
  ])
  func effectiveSliceSizeScalesWithRateBudgetAndCapsAt256KiB(
    config: TransferStallTimeout,
    expectedSliceSize: Int
  ) {
    let monitor = UploadStallMonitor(
      stallDetector: StallDetector(config: config),
      totalBodyBytes: 1024 * 1024,
      clock: TestClock()
    )
    #expect(monitor.effectiveSliceSize == expectedSliceSize)
  }
}
