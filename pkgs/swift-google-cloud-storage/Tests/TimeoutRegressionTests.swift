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
import Foundation
import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Synchronization
import Testing

private struct RegressionZeroBackoff: BackoffPolicy {
  func backoffDelay(for state: RetryState) -> Duration { .zero }
}

private final class RegressionSignal: Sendable {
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

private final class RegressionSteppedClock: StorageClock, Sendable {
  private struct State: Sendable {
    var current: ContinuousClock.Instant = .now
    var waits: [CheckedContinuation<Void, any Error>] = []
    var sleepDurations: [Duration] = []
  }

  private let state = Mutex(State())

  var sleepDurations: [Duration] { state.withLock { $0.sleepDurations } }

  func now() -> ContinuousClock.Instant { state.withLock { $0.current } }

  func advanceNow(by duration: Duration) {
    state.withLock { $0.current = $0.current.advanced(by: duration) }
  }

  func sleep(for duration: Duration) async throws {
    if Task.isCancelled { throw CancellationError() }
    state.withLock { $0.sleepDurations.append(duration) }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let shouldCancel = state.withLock { state -> Bool in
          if Task.isCancelled { return true }
          state.waits.append(continuation)
          return false
        }
        if shouldCancel {
          continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      let pending = state.withLock { s -> [CheckedContinuation<Void, any Error>] in
        let copy = s.waits
        s.waits.removeAll(keepingCapacity: false)
        return copy
      }
      for c in pending { c.resume(throwing: CancellationError()) }
    }
  }
}

private struct RegressionSteppedSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer
  let steps: [(Duration, Data)]
  let clock: RegressionSteppedClock

  struct AsyncIterator: AsyncIteratorProtocol {
    let steps: [(Duration, Data)]
    let clock: RegressionSteppedClock
    var index = 0

    mutating func next() async throws -> ByteBuffer? {
      guard index < steps.count else { return nil }
      let (delay, data) = steps[index]
      index += 1
      if delay > .zero { clock.advanceNow(by: delay) }
      return ByteBuffer(data: data)
    }
  }

  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(steps: steps, clock: clock) }
}

private final class RegressionHTTPMock: Sendable {
  private final class InnerClient: _HTTPClientProtocol, Sendable {
    let id: Int
    let owner: RegressionHTTPMock

    init(id: Int, owner: RegressionHTTPMock) {
      self.id = id
      self.owner = owner
    }

    @concurrent
    func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
      try await owner.handle(clientID: id, request: request, timeout: timeout)
    }
  }

  typealias Handler =
    @Sendable (Int, Int, HTTPClientRequest, Duration) async throws -> HTTPClientResponse

  private struct State: Sendable {
    var nextClientID = 0
    var requestIndex = 0
  }

  private let state = Mutex(State())
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func makeManagedClient() -> ManagedHTTPClient {
    let id = state.withLock { s in
      let id = s.nextClientID
      s.nextClientID += 1
      return id
    }
    return ManagedHTTPClient(client: InnerClient(id: id, owner: self)) {}
  }

  private func handle(
    clientID: Int,
    request: HTTPClientRequest,
    timeout: Duration
  ) async throws -> HTTPClientResponse {
    let idx = state.withLock { s in
      let idx = s.requestIndex
      s.requestIndex += 1
      return idx
    }
    return try await handler(idx, clientID, request, timeout)
  }
}

private struct RegressionSourceError: Error, Sendable, Equatable {}

private struct SlowFailingSource: SeekableWriteObjectSource, Sendable {
  let totalSize: UInt64? = 1024
  let readStarted: RegressionSignal
  let allowThrow: RegressionSignal

  mutating func read(maxBytes: Int) async throws -> ByteChunk? {
    readStarted.fire()
    await allowThrow.wait()
    throw WriteObjectSourceError.readFailed(underlyingError: RegressionSourceError())
  }

  mutating func seek(to offset: UInt64) async throws {}
}

private func makeRegressionClient(
  clock: any StorageClock,
  mock: RegressionHTTPMock
) throws -> (StorageClient, StorageHTTPClientHolder) {
  let holder = StorageHTTPClientHolder(
    recycleCooldown: .zero,
    clock: clock,
    makeClient: { mock.makeManagedClient() }
  )
  let options = StorageClientOptions().with {
    $0.client = .init().with {
      $0.endpoint = "http://mock-storage.local"
      $0.credentials = try! Credentials(configuration: .anonymous)
      $0.attemptTimeout = .seconds(15)
      $0.backoffPolicy = RegressionZeroBackoff()
    }
  }
  let client = try StorageClient(options, mock: holder, clock: clock, environment: [:])
  return (client, holder)
}

@Suite struct TimeoutRegressionTests {
  // Regression 1: Slow WriteObjectSource throwing WriteObjectSourceError after >= stallTimeout must
  // propagate .sourceError without being overwritten by the watchdog's TransferStalledError.
  @Test func slowLocalSourceErrorAfterStallTimeoutIsNotMaskedByWatchdog() async throws {
    let clock = TestClock()
    let readStarted = RegressionSignal()
    let allowThrow = RegressionSignal()
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=reg-1"

    let mock = RegressionHTTPMock { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if let body = request.body {
        do {
          for try await _ in body {}
        } catch {
          await Task.yield()
          await Task.yield()
          throw error
        }
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: 1024))))
    }

    let (client, holder) = try makeRegressionClient(clock: clock, mock: mock)
    let source = SlowFailingSource(readStarted: readStarted, allowThrow: allowThrow)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
    }

    let task = Task {
      try await client.writeObject(
        source,
        to: "bucket",
        as: "slow-failing-source",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      )
    }

    await readStarted.wait()
    await clock.sleeperWaiting(count: 1)
    clock.advance(by: .seconds(5))
    await clock.sleeperWaiting(count: 1)
    allowThrow.fire()
    await Task.yield()
    clock.advance(by: .seconds(5))

    let err = await expectUploadError { try await task.value }
    #expect(holder.currentGeneration == 0)
    if case .sourceError(let underlying) = err {
      #expect(underlying is WriteObjectSourceError)
    } else {
      Issue.record("Expected .sourceError(WriteObjectSourceError), got \(String(describing: err))")
    }
  }

  // Regression 2A: Write stall detected at or after global withTimeLimit expiry must attribute to
  // .exhausted(.elapsedTime) without recycling the connection slot.
  @Test func writeStallAtGlobalDeadlineAttributesElapsedTimeWithoutRecycling() async throws {
    let clock = RegressionSteppedClock()
    let payload = Data(repeating: 0xAA, count: 1024)

    let mock = RegressionHTTPMock { _, _, request, _ in
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        clock.advanceNow(by: .seconds(5))
        _ = try await it.next()
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: 1024))))
    }

    let (client, holder) = try makeRegressionClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 10 * 1024 * 1024
      $0.checksums = .off
      $0.resumePolicy = NeverResume<WriteObjectDetails>().withTimeLimit(.seconds(5))
    }

    let err = await expectUploadError {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "tie-write",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 100_000, timeout: .seconds(4))
      )
    }
    #expect(holder.currentGeneration == 0)
    if case .requestError(.exhausted(.elapsedTime)) = err {
    } else {
      Issue.record(
        "Expected .requestError(.exhausted(.elapsedTime)), got \(String(describing: err))")
    }
  }

  // Regression 2B: Read stall on chunk arrival at or after global withTimeLimit expiry must
  // attribute to .exhausted(.elapsedTime) without recycling the connection slot.
  @Test func readStallAtGlobalDeadlineAttributesElapsedTimeWithoutRecycling() async throws {
    let clock = RegressionSteppedClock()
    let mock = RegressionHTTPMock { _, _, _, _ in
      let seq = RegressionSteppedSequence(
        steps: [(.seconds(5), Data(repeating: 0x61, count: 10))],
        clock: clock
      )
      return HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "100"],
        body: .stream(seq)
      )
    }

    let (client, holder) = try makeRegressionClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "tie-read",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.resumePolicy = NeverResume<ReadObjectDetails>().withTimeLimit(.seconds(5))
      },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 100_000, timeout: .seconds(4))
    )

    let err = await expectError(ReadObjectError.self) {
      for try await _ in handle.body {}
      return ()
    }
    #expect(holder.currentGeneration == 0)
    if case .resumeFailed(_, .exhausted(.elapsedTime)) = err {
    } else {
      Issue.record(
        "Expected .resumeFailed(_, .exhausted(.elapsedTime)), got \(String(describing: err))")
    }
  }

  // Regression 3: Zero-byte object (Content-Length: 0, range = .entire) must return nil
  // immediately without invoking StallDetector (Spec §5.3.3).
  @Test func zeroByteObjectSkipsStallDetectorAndReturnsNilImmediately() async throws {
    let clock = RegressionSteppedClock()
    let mock = RegressionHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "0",
          "x-goog-hash": "crc32c=AAAAAA==",
        ],
        body: .bytes(ByteBuffer())
      )
    }

    let (client, holder) = try makeRegressionClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "zero-byte-object",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(7),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
    )

    var out = Data()
    for try await chunk in handle.body {
      out.append(contentsOf: chunk)
    }
    #expect(out.isEmpty)
    #expect(holder.currentGeneration == 0)
    #expect(clock.sleepDurations.isEmpty)
  }

  // Regression 4: Low custom stall rate (1 KiB/s over 30s) transferring at healthy 2 KiB/s must not
  // falsely stall on a 256 KiB slice before next() is demanded.
  @Test func healthySlowUploadAboveMinimumRateWithSmallRateBudgetDoesNotFalseStall() async throws {
    let clock = TestClock()
    let totalSize = 512 * 1024
    let payload = Data(repeating: 0x11, count: totalSize)
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=reg-4"

    let mock = RegressionHTTPMock { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if let body = request.body {
        for try await slice in body {
          clock.advance(by: .seconds(Double(slice.readableBytes) / 2048.0))
        }
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
    }

    let (client, holder) = try makeRegressionClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
    }
    let obj = try await client.writeObject(
      BytesSource(data: payload),
      to: "bucket",
      as: "slow-healthy",
      options: options,
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(30))
    )
    #expect(obj.size == UInt64(totalSize))
    #expect(holder.currentGeneration == 0)
  }

  // Regression 5: ReadObjectHandle.cancel() racing with pullNextChunk() must throw
  // CancellationError rather than returning truncated nil EOF or ReadObjectError.checksumMismatch.
  @Test func handleCancelDuringActivePullThrowsCancellationNeverEOFOrChecksumMismatch()
    async throws
  {
    let clock = TestClock()
    let secondPullEntered = RegressionSignal()
    let fullPayload = Data(repeating: 0x5A, count: 100)
    let partialChunk = Data(fullPayload.prefix(20))
    let expectedCRC = _CRC32C.compute(fullPayload)
    let expectedCRCBytes: [UInt8] = [
      UInt8((expectedCRC >> 24) & 0xff),
      UInt8((expectedCRC >> 16) & 0xff),
      UInt8((expectedCRC >> 8) & 0xff),
      UInt8(expectedCRC & 0xff),
    ]
    let expectedCRCBase64 = Data(expectedCRCBytes).base64EncodedString()

    struct CancelAwareReadSequence: AsyncSequence, Sendable {
      typealias Element = ByteBuffer
      let firstChunk: Data
      let secondPullEntered: RegressionSignal

      struct AsyncIterator: AsyncIteratorProtocol {
        let firstChunk: Data
        let secondPullEntered: RegressionSignal
        var sentFirst = false

        mutating func next() async throws -> ByteBuffer? {
          if !sentFirst {
            sentFirst = true
            return ByteBuffer(data: firstChunk)
          }
          secondPullEntered.fire()
          let slot = Mutex<CheckedContinuation<Void, any Error>?>(nil)
          try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
              (cont: CheckedContinuation<Void, any Error>) in
              if Task.isCancelled {
                cont.resume(throwing: CancellationError())
              } else {
                slot.withLock { $0 = cont }
              }
            }
          } onCancel: {
            let cont = slot.withLock { s -> CheckedContinuation<Void, any Error>? in
              defer { s = nil }
              return s
            }
            cont?.resume(throwing: CancellationError())
          }
          return nil
        }
      }

      func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(firstChunk: firstChunk, secondPullEntered: secondPullEntered)
      }
    }

    let mock = RegressionHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(fullPayload.count)",
          "x-goog-hash": "crc32c=\(expectedCRCBase64)",
        ],
        body: .stream(
          CancelAwareReadSequence(firstChunk: partialChunk, secondPullEntered: secondPullEntered))
      )
    }

    let (client, holder) = try makeRegressionClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "cancel-during-pull",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
    )

    let firstChunkReceived = RegressionSignal()
    let readTask = Task {
      var received = Data()
      for try await chunk in handle.body {
        received.append(contentsOf: chunk)
        firstChunkReceived.fire()
      }
      return received
    }

    await firstChunkReceived.wait()
    await secondPullEntered.wait()
    handle.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await readTask.value
    }
    #expect(holder.currentGeneration == 0)
  }
}
