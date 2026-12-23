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

@_spi(GoogleCloudInternal) import GoogleGax
import struct NIOCore.ByteBuffer
import Synchronization

/// Maximum upload slice size yielded per `AsyncIterator.next()` call (`256 KiB`).
let uploadProgressSliceSize = 256 * 1024

/// Coordinates upload stream progress accounting and stall/deadline monitoring across tasks.
final class UploadStallMonitor: Sendable {
  enum TerminalReason: Sendable, Equatable {
    case stall(TransferStalledError), globalDeadline
  }
  enum WatchdogAction: Sendable, Equatable { case sleep(Duration), trigger(TerminalReason) }

  private struct State: Sendable {
    var stallDetector: StallDetector
    let totalBodyBytes: UInt64
    var anchorTime: ContinuousClock.Instant
    var inLocalSourceRead = false
    var localReadStartedAt: ContinuousClock.Instant? = nil
    var sourceError: WriteObjectError? = nil
    var lastYieldTime: ContinuousClock.Instant? = nil
    var pendingSliceBytes = 0
    var isInResponsePhase = false
    var responsePhaseDeadline: ContinuousClock.Instant? = nil
    var terminalReason: TerminalReason? = nil
  }

  private let clock: any StorageClock
  private let state: Mutex<State>

  init(
    stallDetector: StallDetector = StallDetector(), totalBodyBytes: UInt64 = 0,
    clock: any StorageClock = SystemStorageClock()
  ) {
    self.clock = clock
    self.state = Mutex(
      State(stallDetector: stallDetector, totalBodyBytes: totalBodyBytes, anchorTime: clock.now()))
  }

  var effectiveSliceSize: Int {
    state.withLock { s in
      let cfg = s.stallDetector.config
      guard cfg.isEnabled else { return uploadProgressSliceSize }
      let sec =
        Double(cfg.timeout.components.seconds) + Double(cfg.timeout.components.attoseconds) / 1e18
      let budget = Double(cfg.minimumRateBytesPerSecond) * sec
      let bounded = min(Double(uploadProgressSliceSize), max(4096.0, budget / 2.0))
      return max(4096, min(uploadProgressSliceSize, Int(bounded)))
    }
  }

  func currentTime() -> ContinuousClock.Instant { clock.now() }
  func snapshotStallDetector() -> StallDetector { state.withLock { $0.stallDetector } }
  func beginLocalSourceRead(at now: ContinuousClock.Instant? = nil) {
    state.withLock {
      $0.inLocalSourceRead = true; $0.localReadStartedAt = now ?? clock.now()
    }
  }
  func endLocalSourceRead(at now: ContinuousClock.Instant? = nil, error: (any Error)? = nil) {
    let resolvedNow = now ?? clock.now()
    state.withLock { s in
      let pause = s.localReadStartedAt.map { max(.zero, resolvedNow - $0) } ?? .zero
      s.inLocalSourceRead = false; s.localReadStartedAt = nil
      if let writeErr = error as? WriteObjectError { s.sourceError = writeErr }
      if pause > .zero {
        s.anchorTime += pause
        if let lastYield = s.lastYieldTime { s.lastYieldTime = lastYield + pause }
      }
    }
  }
  func currentTerminalReason() -> TerminalReason? { state.withLock { $0.terminalReason } }
  func currentSourceError() -> WriteObjectError? { state.withLock { $0.sourceError } }

  func recordTerminalReasonIfUnset(_ reason: TerminalReason) {
    state.withLock { if $0.terminalReason == nil { $0.terminalReason = reason } }
  }

  private static func recordPendingLocked(
    _ s: inout State, at now: ContinuousClock.Instant
  ) -> TransferStalledError? {
    guard s.pendingSliceBytes > 0 else { return nil }
    let bytes = s.pendingSliceBytes
    let yieldTime = s.lastYieldTime ?? now
    s.pendingSliceBytes = 0
    guard s.stallDetector.config.isEnabled,
      case .stalled(let err) = s.stallDetector.recordProgress(
        bytes: bytes, elapsed: max(.zero, now - yieldTime))
    else { return nil }
    if s.terminalReason == nil { s.terminalReason = .stall(err) }
    return err
  }

  func recordPendingSliceIfNeeded(at now: ContinuousClock.Instant) throws {
    if let err = state.withLock({ Self.recordPendingLocked(&$0, at: now) }) { throw err }
  }

  func advanceSlice(nextBytes: Int, at now: ContinuousClock.Instant) throws {
    let stallError = state.withLock { s -> TransferStalledError? in
      if let err = Self.recordPendingLocked(&s, at: now) { return err }
      s.inLocalSourceRead = false; s.localReadStartedAt = nil
      s.pendingSliceBytes = max(0, nextBytes); s.lastYieldTime = now
      return nil
    }
    if let stallError { throw stallError }
  }

  func beginSlice(bytes: Int, at now: ContinuousClock.Instant) {
    state.withLock { s in
      s.inLocalSourceRead = false
      s.localReadStartedAt = nil
      s.pendingSliceBytes = max(0, bytes)
      s.lastYieldTime = now
    }
  }

  func enterResponsePhase(at now: ContinuousClock.Instant) {
    state.withLock { s in
      s.inLocalSourceRead = false
      s.localReadStartedAt = nil
      s.isInResponsePhase = true
      s.pendingSliceBytes = 0
      guard s.stallDetector.config.isEnabled else { s.responsePhaseDeadline = nil; return }
      let bTail = min(s.totalBodyBytes, 4 * 1024 * 1024)
      let drainSec = Double(bTail) / Double(s.stallDetector.config.minimumRateBytesPerSecond)
      let tDrain =
        (!drainSec.isFinite || drainSec >= 60.0) ? Duration.seconds(60) : .seconds(drainSec)
      s.responsePhaseDeadline = now + tDrain + s.stallDetector.timeUntilStall()
    }
  }

  func evaluateWatchdog(now: ContinuousClock.Instant, remainingTime: Duration?) -> WatchdogAction {
    if let remainingTime, remainingTime <= .zero {
      recordTerminalReasonIfUnset(.globalDeadline)
      return .trigger(.globalDeadline)
    }
    return state.withLock { s in
      if let existing = s.terminalReason { return .trigger(existing) }
      guard s.stallDetector.config.isEnabled && s.sourceError == nil else {
        return .sleep(
          remainingTime.map { min(unboundedExecuteTimeout, $0) } ?? unboundedExecuteTimeout)
      }
      if s.inLocalSourceRead {
        let base = max(s.stallDetector.config.timeout, .milliseconds(10))
        return .sleep(remainingTime.map { min(base, $0) } ?? base)
      }
      let stallDeadline =
        s.isInResponsePhase
        ? (s.responsePhaseDeadline ?? (now + s.stallDetector.timeUntilStall()))
        : ((s.lastYieldTime ?? s.anchorTime) + s.stallDetector.timeUntilStall())
      if now >= stallDeadline {
        let cfg = s.stallDetector.config
        let err = TransferStalledError(
          minimumRateBytesPerSecond: cfg.minimumRateBytesPerSecond, stallTimeout: cfg.timeout,
          bytesTransferred: s.stallDetector.currentBytesInStallWindow, elapsed: cfg.timeout)
        s.terminalReason = .stall(err)
        return .trigger(.stall(err))
      }
      let stallSleep = stallDeadline - now
      return .sleep(remainingTime.map { min(stallSleep, $0) } ?? stallSleep)
    }
  }
}

/// Wraps an upload byte-buffer stream to slice payloads to `256 KiB` and report transport progress.
struct ProgressTrackedUploadBody<Underlying: AsyncSequence & Sendable>: AsyncSequence, Sendable
where Underlying.Element == ByteBuffer {
  typealias Element = ByteBuffer
  private let underlying: Underlying
  private let monitor: UploadStallMonitor
  init(_ underlying: Underlying, monitor: UploadStallMonitor) {
    self.underlying = underlying; self.monitor = monitor
  }
  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(
      iterator: underlying.makeAsyncIterator(), monitor: monitor,
      sliceSize: monitor.effectiveSliceSize)
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    var iterator: Underlying.AsyncIterator
    let monitor: UploadStallMonitor
    let sliceSize: Int
    fileprivate var pendingBuffer: ByteBuffer? = nil

    private mutating func takeSlice() -> ByteBuffer? {
      guard var buffered = pendingBuffer, buffered.readableBytes > 0,
        let slice = buffered.getSlice(
          at: buffered.readerIndex, length: Swift.min(buffered.readableBytes, sliceSize))
      else { pendingBuffer = nil; return nil }
      buffered.moveReaderIndex(forwardBy: slice.readableBytes)
      pendingBuffer = buffered.readableBytes > 0 ? buffered : nil
      return slice
    }

    mutating func next(
      isolation actor: isolated (any Actor)? = #isolation
    ) async throws -> ByteBuffer? {
      if let slice = takeSlice() {
        try monitor.advanceSlice(nextBytes: slice.readableBytes, at: monitor.currentTime())
        return slice
      }
      try monitor.recordPendingSliceIfNeeded(at: monitor.currentTime())
      while true {
        let nextBuffer: ByteBuffer?
        do {
          monitor.beginLocalSourceRead(at: monitor.currentTime())
          nextBuffer = try await iterator.next(isolation: actor)
        } catch {
          monitor.endLocalSourceRead(at: monitor.currentTime(), error: error)
          throw error
        }
        guard let nextBuffer else {
          monitor.enterResponsePhase(at: monitor.currentTime())
          return nil
        }
        if nextBuffer.readableBytes == 0 {
          monitor.beginSlice(bytes: 0, at: monitor.currentTime()); return nextBuffer
        }
        pendingBuffer = nextBuffer
        if let slice = takeSlice() {
          monitor.beginSlice(bytes: slice.readableBytes, at: monitor.currentTime()); return slice
        }
      }
    }
  }
}

private func throwTerminalReason(_ reason: UploadStallMonitor.TerminalReason) throws -> Never {
  switch reason {
  case .stall(let err): throw err
  case .globalDeadline: throw RequestError.exhausted(.elapsedTime(underlyingError: nil))
  }
}

/// Runs an upload operation concurrently with a stall and global-deadline watchdog task.
func withUploadStallWatchdog<T: Sendable>(
  monitor: UploadStallMonitor,
  remainingTime: Duration?,
  clock: any StorageClock,
  operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  if let remainingTime, remainingTime <= .zero {
    throw RequestError.exhausted(.elapsedTime(underlyingError: nil))
  }
  let start = clock.now()
  do {
    return try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask { try await operation() }
      group.addTask {
        while true {
          try Task.checkCancellation()
          let rem = remainingTime.map { max(.zero, $0 - (clock.now() - start)) }
          switch monitor.evaluateWatchdog(now: clock.now(), remainingTime: rem) {
          case .sleep(let duration): try await clock.sleep(for: duration)
          case .trigger(let reason):
            monitor.recordTerminalReasonIfUnset(reason)
            try throwTerminalReason(reason)
          }
        }
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else { throw CancellationError() }
      return first
    }
  } catch {
    if let sourceError = monitor.currentSourceError() { throw sourceError }
    if error is WriteObjectError { throw error }
    if let reason = monitor.currentTerminalReason() { try throwTerminalReason(reason) }
    if Task.isCancelled { throw CancellationError() }
    throw error
  }
}

/// Single-buffer `AsyncSequence` wrapper so `ProgressTrackedUploadBody` can slice large chunks.
struct SingleByteBufferSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer
  let buffer: ByteBuffer

  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(buffer: buffer) }

  struct AsyncIterator: AsyncIteratorProtocol {
    var buffer: ByteBuffer?
    mutating func next(isolation actor: isolated (any Actor)? = #isolation) async throws
      -> ByteBuffer?
    {
      defer { buffer = nil }
      return buffer
    }
  }
}
