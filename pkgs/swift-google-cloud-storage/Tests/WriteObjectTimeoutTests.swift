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

private struct ZeroWriteBackoffPolicy: BackoffPolicy {
  func backoffDelay(for state: RetryState) -> Duration { .zero }
}

private final class RecordingWriteClock: StorageClock, Sendable {
  let inner = TestClock()
  let sleepDurations = Mutex<[Duration]>([])
  func now() -> ContinuousClock.Instant { inner.now() }
  func sleep(for duration: Duration) async throws {
    sleepDurations.withLock { $0.append(duration) }
    try await inner.sleep(for: duration)
  }
}

private final class WriteSignal: Sendable {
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

private struct RecordedWriteAttempt: Sendable {
  let clientID: Int
  let method: HTTPMethod
  let url: String
  let contentRange: String?
  let idempotencyToken: String?
  let timeout: Duration
}

private final class WriteTimeoutHTTPMock: Sendable {
  private final class InnerClient: _HTTPClientProtocol, Sendable {
    let id: Int
    let owner: WriteTimeoutHTTPMock

    init(id: Int, owner: WriteTimeoutHTTPMock) {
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
    var attempts: [RecordedWriteAttempt] = []
  }

  private let state = Mutex(State())
  private let consumeBody: Bool
  private let handler: Handler

  init(consumeBody: Bool = true, handler: @escaping Handler) {
    self.consumeBody = consumeBody
    self.handler = handler
  }

  var attempts: [RecordedWriteAttempt] {
    state.withLock { $0.attempts }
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
    if consumeBody, let body = request.body {
      _ = try await body.collect(upTo: 16 * 1024 * 1024)
    }
    let idx = state.withLock { s in
      let current = s.requestIndex
      s.requestIndex += 1
      s.attempts.append(
        RecordedWriteAttempt(
          clientID: clientID,
          method: request.method,
          url: request.url,
          contentRange: request.headers.first(name: "Content-Range"),
          idempotencyToken: request.headers.first(name: "x-goog-gcs-idempotency-token"),
          timeout: timeout
        )
      )
      return current
    }
    return try await handler(idx, clientID, request, timeout)
  }
}

private struct CustomLocalSourceError: Error, Sendable, Equatable {}

private struct ScriptedSeekableSource: SeekableWriteObjectSource, Sendable {
  private final class Cursor: Sendable {
    let offset = Mutex<UInt64>(0)
  }

  let data: Data
  let readDelay: Duration
  let clock: TestClock?
  let errorToThrow: (any Error & Sendable)?
  private let cursor = Cursor()

  init(
    data: Data,
    readDelay: Duration = .zero,
    clock: TestClock? = nil,
    errorToThrow: (any Error & Sendable)? = nil
  ) {
    self.data = data
    self.readDelay = readDelay
    self.clock = clock
    self.errorToThrow = errorToThrow
  }

  var totalSize: UInt64? { UInt64(data.count) }

  mutating func read(maxBytes: Int) async throws -> ByteChunk? {
    if let errorToThrow {
      throw errorToThrow
    }
    let currentOffset = cursor.offset.withLock { $0 }
    guard currentOffset < UInt64(data.count) else {
      return nil
    }
    if readDelay > .zero {
      clock?.advance(by: readDelay)
    }
    let start = Int(currentOffset)
    let end = min(start + maxBytes, data.count)
    cursor.offset.withLock { $0 = UInt64(end) }
    return ByteChunk(data.subdata(in: start..<end))
  }

  mutating func seek(to offset: UInt64) async throws {
    guard offset <= UInt64(data.count) else {
      throw WriteObjectSourceError.offsetOutOfBounds(offset: offset, size: UInt64(data.count))
    }
    cursor.offset.withLock { $0 = offset }
  }
}

private func makeWriteTimeoutClient(
  clock: any StorageClock,
  attemptTimeout: Duration? = .seconds(15),
  mock: WriteTimeoutHTTPMock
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
      $0.attemptTimeout = attemptTimeout
      $0.backoffPolicy = ZeroWriteBackoffPolicy()
    }
  }
  let client = try StorageClient(options, mock: holder, clock: clock, environment: [:])
  return (client, holder)
}

@Suite struct WriteObjectTimeoutTests {
  @Test(arguments: [
    (Duration?.some(.seconds(9)), Duration.seconds(9)),
    (Duration?.none, Duration.seconds(120)),
  ])
  func startResumableSessionHonorsAttemptTimeoutAndFallback(
    configuredAttemptTimeout: Duration?,
    expectedTimeout: Duration
  ) async throws {
    let clock = TestClock()
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-1"
    let payload = Data("hello".utf8)
    let mock = WriteTimeoutHTTPMock { idx, _, _, _ in
      if idx == 0 {
        return HTTPClientResponse(
          status: .ok,
          headers: ["Location": sessionURL],
          body: .bytes(ByteBuffer())
        )
      }
      return HTTPClientResponse(
        status: .ok,
        body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count)))
      )
    }
    let (client, holder) = try makeWriteTimeoutClient(
      clock: clock, attemptTimeout: configuredAttemptTimeout, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
    }

    let obj = try await client.writeObject(
      BytesSource(data: payload), to: "bucket", as: "obj", options: options)
    #expect(obj.name == "test-object")
    #expect(holder.currentGeneration == 0)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[0].timeout == expectedTimeout)
  }

  @Test func startResumableSessionDeadlineExceededRecyclesSlotAndRetries() async throws {
    let clock = TestClock()
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-retry"
    let payload = Data("hello".utf8)
    let mock = WriteTimeoutHTTPMock { idx, _, _, _ in
      if idx == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      if idx == 1 {
        return HTTPClientResponse(
          status: .ok,
          headers: ["Location": sessionURL],
          body: .bytes(ByteBuffer())
        )
      }
      return HTTPClientResponse(
        status: .ok,
        body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count)))
      )
    }
    let (client, holder) = try makeWriteTimeoutClient(
      clock: clock, attemptTimeout: .seconds(6), mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
    }

    let obj = try await client.writeObject(
      BytesSource(data: payload), to: "bucket", as: "obj", options: options)
    #expect(obj.name == "test-object")
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 3)
    #expect(mock.attempts[0].clientID == 0)
    #expect(mock.attempts[0].timeout == .seconds(6))
    #expect(mock.attempts[1].clientID == 1)
    #expect(mock.attempts[1].timeout == .seconds(6))
  }

  @Test func queryUploadStatusHonorsAttemptTimeoutAndRecyclesOnDeadlineExceeded() async throws {
    let clock = TestClock()
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-query"
    let payload = Data("hello".utf8)
    let mock = WriteTimeoutHTTPMock { idx, _, _, _ in
      if idx == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      if idx == 1 {
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-4"],
          body: .bytes(ByteBuffer())
        )
      }
      return HTTPClientResponse(
        status: .ok,
        body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count)))
      )
    }
    let (client, holder) = try makeWriteTimeoutClient(
      clock: clock, attemptTimeout: .seconds(8), mock: mock)
    let options = WriteObjectOptions().with { $0.checksums = .off }

    let obj = try await client.resumeWriteObject(
      BytesSource(data: payload), uploadId: sessionURL, options: options)
    #expect(obj.name == "test-object")
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 3)
    #expect(mock.attempts[0].contentRange == "bytes */*")
    #expect(mock.attempts[0].timeout == .seconds(8))
    #expect(mock.attempts[0].clientID == 0)
    #expect(mock.attempts[1].contentRange == "bytes */*")
    #expect(mock.attempts[1].timeout == .seconds(8))
    #expect(mock.attempts[1].clientID == 1)
    // Attempt 2 is the empty finalization sendChunk (`committedBytes == total == 5`).
    #expect(mock.attempts[2].contentRange == "bytes */5")
    #expect(mock.attempts[2].timeout == .seconds(8))
  }

  @Test func emptyFinalizationChunkHonorsAttemptTimeoutRecyclesAndClampsToRemainingTime()
    async throws
  {
    let clock = TestClock()
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-empty"
    let mock = WriteTimeoutHTTPMock { idx, _, _, _ in
      if idx == 0 {
        return HTTPClientResponse(
          status: .ok,
          headers: ["Location": sessionURL],
          body: .bytes(ByteBuffer())
        )
      }
      if idx == 1 {
        throw HTTPClientError.deadlineExceeded
      }
      if idx == 2 {
        // After empty finalization chunk timeout, resumeLoop queries status (`bytes */*`).
        return HTTPClientResponse(
          status: .permanentRedirect,
          body: .bytes(ByteBuffer())
        )
      }
      return HTTPClientResponse(
        status: .ok,
        body: .bytes(ByteBuffer(data: makeObjectJSON(size: 0)))
      )
    }
    let (client, holder) = try makeWriteTimeoutClient(
      clock: clock, attemptTimeout: .seconds(12), mock: mock)
    let policy = MockResumePolicy<WriteObjectDetails>(
      onError: { _, e in .resume(e) },
      remainingTime: { _ in .seconds(4) }
    )
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
      $0.resumePolicy = policy
    }

    let obj = try await client.writeObject(
      BytesSource(data: Data()), to: "bucket", as: "empty", options: options)
    #expect(obj.name == "test-object")
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 4)
    #expect(mock.attempts[0].timeout == .seconds(4))
    #expect(mock.attempts[1].contentRange == "bytes */0")
    #expect(mock.attempts[1].timeout == .seconds(4))
    #expect(mock.attempts[1].clientID == 0)
    #expect(mock.attempts[2].contentRange == "bytes */*")
    #expect(mock.attempts[2].clientID == 1)
    #expect(mock.attempts[3].contentRange == "bytes */0")
    #expect(mock.attempts[3].clientID == 1)
  }

  @Test func controlRequestGlobalDeadlineExpiryAttributesExhaustedWithoutRecycling() async throws {
    let clock = TestClock()
    let mock = WriteTimeoutHTTPMock { _, _, _, _ in
      clock.advance(by: .seconds(3))
      throw HTTPClientError.deadlineExceeded
    }
    let (client, holder) = try makeWriteTimeoutClient(
      clock: clock, attemptTimeout: .seconds(15), mock: mock)
    let policy = MockResumePolicy<WriteObjectDetails>(
      onError: { _, e in .resume(e) },
      remainingTime: { state in
        let deadline = state.start + .seconds(3)
        let now = StorageClockContext.current?.now() ?? clock.now()
        return now < deadline ? (deadline - now) : .zero
      }
    )
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.resumePolicy = policy
    }

    let err = await expectUploadError {
      try await client.writeObject(
        BytesSource(data: Data("hello".utf8)), to: "bucket", as: "obj", options: options)
    }
    #expect(holder.currentGeneration == 0)
    #expect(mock.attempts.map(\.timeout) == [.seconds(3)])
    if case .requestError(.exhausted(.elapsedTime(_, .io(let inner)))) = err {
      #expect((inner as? HTTPClientError) == .deadlineExceeded)
    } else {
      Issue.record(
        "Expected .requestError(.exhausted(.elapsedTime)), got \(String(describing: err))")
    }
  }

  @Test func controlRequestTaskCancellationPropagatesWithoutRecycling() async throws {
    let clock = TestClock()
    let started = WriteSignal()
    let onErrorCalls = Mutex<Int>(0)
    let mock = WriteTimeoutHTTPMock { _, _, _, _ in
      started.fire()
      try await clock.sleep(for: .seconds(60))
      return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer()))
    }
    let (client, holder) = try makeWriteTimeoutClient(
      clock: clock, attemptTimeout: .seconds(15), mock: mock)
    let policy = MockResumePolicy<WriteObjectDetails>(
      onError: { _, e in
        onErrorCalls.withLock { $0 += 1 }
        return .resume(e)
      }
    )
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.resumePolicy = policy
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: Data("hello".utf8)), to: "bucket", as: "obj", options: options)
    }

    await started.wait()
    await clock.sleeperWaiting()
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(holder.currentGeneration == 0)
    #expect(onErrorCalls.withLock { $0 } == 0)
  }

  @Test func streamingResumableUploadExceeding60SecondsVirtualTimeSucceeds() async throws {
    let clock = TestClock()
    // 1.6 MB at 20 KB/s (> 10 KB/s minimum) takes 80s (> 60s defaultTimeout) while each <= 256 KiB
    // slice completes in <= 13.1s (< 30s stall timeout), avoiding any watchdog race.
    let totalSize = 1_600_000
    let payload = Data(repeating: 0x2A, count: totalSize)
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-long"
    let uploadedBytes = Mutex<Int>(0)

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if let body = request.body {
        for try await slice in body {
          let bytes = slice.readableBytes
          uploadedBytes.withLock { $0 += bytes }
          clock.advance(by: .seconds(Double(bytes) / 20_000.0))
        }
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
    }
    let obj = try await client.writeObject(
      BytesSource(data: payload),
      to: "bucket",
      as: "long-stream",
      options: options,
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 10_000, timeout: .seconds(30))
    )

    #expect(obj.size == UInt64(totalSize))
    #expect(uploadedBytes.withLock { $0 } == totalSize)
    #expect(holder.currentGeneration == 0)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[1].timeout == unboundedExecuteTimeout)
  }

  @Test func streamingResumableStallRecyclesQueriesStatusSeeksAndResumes() async throws {
    let clock = TestClock()
    let sliceSize = 256 * 1024
    let totalSize = 2 * sliceSize  // 512 KiB
    var payload = Data(repeating: 0x11, count: sliceSize)
    payload.append(Data(repeating: 0x22, count: sliceSize))
    let sessionURL =
      "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-stream-stall"
    let firstSliceRead = WriteSignal()
    let resumedBody = Mutex<Data>(Data())

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if idx == 1 {
        // Pull first 256 KiB slice, then stall before pulling slice 2.
        if let body = request.body {
          var iterator = body.makeAsyncIterator()
          _ = try await iterator.next()
          firstSliceRead.fire()
          try await clock.sleep(for: .seconds(999))
        }
        return HTTPClientResponse(
          status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
      }
      if idx == 2 {
        // Status query after stall reports first 256 KiB committed.
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-\(sliceSize - 1)"],
          body: .bytes(ByteBuffer())
        )
      }
      // Resumed streaming attempt reads remaining 256 KiB from seek offset.
      if let body = request.body {
        for try await chunk in body {
          resumedBody.withLock { $0.append(contentsOf: chunk.readableBytesView) }
        }
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "stream-stall",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 100_000, timeout: .seconds(5))
      )
    }

    await firstSliceRead.wait()
    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(5))

    let obj = try await task.value
    #expect(obj.size == UInt64(totalSize))
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 4)
    #expect(mock.attempts[1].clientID == 0)
    #expect(mock.attempts[2].contentRange == "bytes */*")
    #expect(mock.attempts[2].clientID == 1)
    #expect(mock.attempts[3].contentRange == "bytes \(sliceSize)-\(totalSize - 1)/\(totalSize)")
    #expect(mock.attempts[3].clientID == 1)
    #expect(resumedBody.withLock { $0 } == Data(repeating: 0x22, count: sliceSize))
  }

  @Test func chunkedResumablePersistsStallDetectorAcrossChunksAndResetsOnResume() async throws {
    let clock = TestClock()
    let chunkSize = 1000
    let totalSize = 3 * chunkSize
    let payload = Data(repeating: 0x33, count: totalSize)
    let sessionURL =
      "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-chunk-lag"

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      switch idx {
      case 0:
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      case 1:
        // Chunk 0 (1000 B): takes 7s (expected 1s -> lag = 6s, activeStallElapsed = 6s < 10s).
        if let body = request.body {
          for try await _ in body { clock.advance(by: .seconds(7)) }
        }
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-999"],
          body: .bytes(ByteBuffer())
        )
      case 2:
        // Chunk 1 (1000 B): takes 5s -> persists prior 6s lag => 11s >= 10s -> stalls!
        if let body = request.body {
          for try await _ in body { clock.advance(by: .seconds(5)) }
        }
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-1999"],
          body: .bytes(ByteBuffer())
        )
      case 3:
        // Status query after chunk 1 stall reports 1000 bytes committed.
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-999"],
          body: .bytes(ByteBuffer())
        )
      case 4:
        // Retry chunk 1 (StallDetector was reset): takes 7s -> healthy!
        if let body = request.body {
          for try await _ in body { clock.advance(by: .seconds(7)) }
        }
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-1999"],
          body: .bytes(ByteBuffer())
        )
      default:
        // Chunk 2 (final 1000 B): completes 200 OK.
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
      }
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.chunkSize = chunkSize
      $0.checksums = .off
    }

    let obj = try await client.writeObject(
      BytesSource(data: payload),
      to: "bucket",
      as: "chunked-lag",
      options: options,
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    #expect(obj.size == UInt64(totalSize))
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 6)
    #expect(mock.attempts[2].clientID == 0)
    #expect(mock.attempts[3].contentRange == "bytes */*")
    #expect(mock.attempts[3].clientID == 1)
    #expect(mock.attempts[4].contentRange == "bytes 1000-1999/3000")
    #expect(mock.attempts[4].clientID == 1)
  }

  @Test(arguments: [false, true])
  func slowLocalSourceReadDoesNotTriggerStall(useSimpleUpload: Bool) async throws {
    let clock = TestClock()
    let totalSize = 1024
    let payload = Data(repeating: 0x44, count: totalSize)
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-slowsrc"

    let mock = WriteTimeoutHTTPMock(consumeBody: true) { idx, _, _, _ in
      if !useSimpleUpload && idx == 0 {
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = useSimpleUpload ? 10 * 1024 * 1024 : 0
      $0.checksums = .off
    }
    // Each local source read advances virtual clock by 60s (> 5s stall timeout).
    let slowSource = ScriptedSeekableSource(
      data: payload, readDelay: .seconds(60), clock: clock)

    let obj = try await client.writeObject(
      slowSource,
      to: "bucket",
      as: "slow-source",
      options: options,
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
    )

    #expect(obj.size == UInt64(totalSize))
    #expect(holder.currentGeneration == 0)
  }

  @Test(arguments: [
    // 10 MiB at 1 MiB/s -> B_tail = 4 MiB, t_drain = 4s + stallTimeout 5s = 9s.
    (1_048_576, Duration.seconds(5), Duration.seconds(8), Duration.seconds(1)),
    // 10 MiB at 1 B/s -> t_drain capped at 60s + stallTimeout 5s = 65s.
    (1, Duration.seconds(5), Duration.seconds(64), Duration.seconds(1)),
  ])
  func postFinalByteResponseWaitHonors4MiBCeilingAnd60sCap(
    rate: Int,
    stallTimeout: Duration,
    advanceBeforeTrigger: Duration,
    advanceToTrigger: Duration
  ) async throws {
    let clock = TestClock()
    let totalSize = 10 * 1024 * 1024
    let payload = Data(repeating: 0x55, count: totalSize)
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-drain"
    let bodyDrained = WriteSignal()

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if let body = request.body {
        for try await _ in body {}
      }
      bodyDrained.fire()
      // Hang indefinitely waiting for response headers after final byte.
      try await clock.sleep(for: .seconds(999))
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: totalSize))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
      $0.resumePolicy = NeverResume()
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "drain-wait",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: stallTimeout)
      )
    }

    await bodyDrained.wait()
    await clock.sleeperWaiting(count: 2)

    // Still within drain + stall grace window: slot must not be recycled yet.
    clock.advance(by: advanceBeforeTrigger)
    await Task.yield()
    #expect(holder.currentGeneration == 0)

    // Advancing the final 1s crosses t_drain + stallTimeout -> aborts with TransferStalledError.
    clock.advance(by: advanceToTrigger)
    let err = await expectUploadError { try await task.value }
    #expect(holder.currentGeneration == 1)
    if case .requestError(.io(let underlying)) = err {
      #expect(underlying is TransferStalledError)
    } else {
      Issue.record(
        "Expected .requestError(.io(TransferStalledError)), got \(String(describing: err))")
    }
  }

  @Test func nonIdempotentSimpleUploadFailsImmediatelyOnStallWithoutRetrying() async throws {
    let clock = TestClock()
    let payload = Data(repeating: 0x66, count: 1024)
    let bodyStarted = WriteSignal()

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { _, _, request, _ in
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        bodyStarted.fire()
        try await clock.sleep(for: .seconds(999))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 10 * 1024 * 1024
      $0.checksums = .off
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "simple-nonidempotent",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      )
    }

    await bodyStarted.wait()
    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(5))

    let err = await expectUploadError { try await task.value }
    #expect(mock.attempts.count == 1)
    #expect(holder.currentGeneration == 1)
    if case .requestError(.io(let underlying)) = err {
      #expect(underlying is TransferStalledError)
    } else {
      Issue.record(
        "Expected .requestError(.io(TransferStalledError)), got \(String(describing: err))")
    }
  }

  @Test(arguments: [false, true])
  func idempotentSimpleUploadRetriesWithSameIdempotencyTokenOnStall(
    usePrecondition: Bool
  ) async throws {
    let clock = TestClock()
    let payload = Data(repeating: 0x77, count: 1024)
    let firstBodyStarted = WriteSignal()

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body {
          var it = body.makeAsyncIterator()
          _ = try await it.next()
          firstBodyStarted.fire()
          try await clock.sleep(for: .seconds(999))
        }
      } else if let body = request.body {
        _ = try await body.collect(upTo: 1024 * 1024)
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 10 * 1024 * 1024
      $0.checksums = .off
      if usePrecondition {
        $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
      } else {
        $0.idempotent = true
      }
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "simple-idempotent",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      )
    }

    await firstBodyStarted.wait()
    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(5))

    let obj = try await task.value
    #expect(obj.size == UInt64(payload.count))
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[0].clientID == 0)
    #expect(mock.attempts[1].clientID == 1)
    #expect(mock.attempts[0].idempotencyToken != nil)
    #expect(mock.attempts[0].idempotencyToken == mock.attempts[1].idempotencyToken)
  }

  @Test func uploadRemainingTimeClampsExecuteTimeoutAndAttributesExpiryWithoutRecycling()
    async throws
  {
    let clock = TestClock()
    let payload = Data(repeating: 0x88, count: 1024)
    let bodyStarted = WriteSignal()

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { _, _, request, _ in
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        bodyStarted.fire()
        try await clock.sleep(for: .seconds(999))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let policy = MockResumePolicy<WriteObjectDetails>(
      onError: { _, e in .resume(e) },
      remainingTime: { state in
        let deadline = state.start + .seconds(4)
        let now = StorageClockContext.current?.now() ?? clock.now()
        return now < deadline ? (deadline - now) : .zero
      }
    )
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 10 * 1024 * 1024
      $0.checksums = .off
      $0.idempotent = true
      $0.resumePolicy = policy
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "time-limited",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
      )
    }

    await bodyStarted.wait()
    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(4))

    let err = await expectUploadError { try await task.value }
    #expect(holder.currentGeneration == 0)
    #expect(mock.attempts.map(\.timeout) == [.seconds(4)])
    if case .requestError(.exhausted(.elapsedTime)) = err {
    } else {
      Issue.record(
        "Expected .requestError(.exhausted(.elapsedTime)), got \(String(describing: err))")
    }
  }

  enum UploadMode: Sendable, CustomTestStringConvertible {
    case simple
    case chunked
    case streaming

    var testDescription: String {
      switch self {
      case .simple: "simple"
      case .chunked: "chunked"
      case .streaming: "streaming"
      }
    }
  }

  @Test(arguments: [UploadMode.simple, .chunked, .streaming])
  func localSourceErrorPropagatesDirectlyWithoutRecyclingOrConsumingRetries(
    mode: UploadMode
  ) async throws {
    let clock = TestClock()
    let onErrorCalls = Mutex<Int>(0)
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-srcerr"

    let mock = WriteTimeoutHTTPMock(consumeBody: true) { _, _, _, _ in
      HTTPClientResponse(
        status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
    }
    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let policy = MockResumePolicy<WriteObjectDetails>(
      onError: { _, e in
        onErrorCalls.withLock { $0 += 1 }
        return .resume(e)
      }
    )
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = (mode == .simple) ? 10 * 1024 * 1024 : 0
      $0.chunkSize = (mode == .chunked) ? 512 : nil
      $0.checksums = .off
      $0.resumePolicy = policy
    }
    let failingSource = ScriptedSeekableSource(
      data: Data(repeating: 0x99, count: 1024),
      errorToThrow: CustomLocalSourceError()
    )

    let err = await expectUploadError {
      try await client.writeObject(
        failingSource,
        to: "bucket",
        as: "src-err-\(mode)",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
      )
    }

    #expect(holder.currentGeneration == 0)
    #expect(onErrorCalls.withLock { $0 } == 0)
    if case .sourceError(let underlying) = err {
      #expect(underlying is CustomLocalSourceError)
    } else {
      Issue.record("Expected .sourceError(CustomLocalSourceError), got \(String(describing: err))")
    }
  }

  @Test(arguments: [UploadMode.simple, .chunked, .streaming])
  func taskCancellationDuringUploadPropagatesWithoutRecyclingOrRetrying(
    mode: UploadMode
  ) async throws {
    let clock = TestClock()
    let onErrorCalls = Mutex<Int>(0)
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-cancel"
    let uploadStarted = WriteSignal()

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      if mode != .simple && idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        uploadStarted.fire()
        try await clock.sleep(for: .seconds(999))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: 1024))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let policy = MockResumePolicy<WriteObjectDetails>(
      onError: { _, e in
        onErrorCalls.withLock { $0 += 1 }
        return .resume(e)
      }
    )
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = (mode == .simple) ? 10 * 1024 * 1024 : 0
      $0.chunkSize = (mode == .chunked) ? 512 : nil
      $0.checksums = .off
      $0.resumePolicy = policy
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: Data(repeating: 0xAA, count: 1024)),
        to: "bucket",
        as: "cancel-\(mode)",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
      )
    }

    await uploadStarted.wait()
    await clock.sleeperWaiting(count: 2)
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(holder.currentGeneration == 0)
    #expect(onErrorCalls.withLock { $0 } == 0)
  }

  @Test func disabledStallConfigWithoutTimeLimitBypassesSlicingAndWatchdog() async throws {
    let clock = RecordingWriteClock()
    let sliceSizes = Mutex<[Int]>([])
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-bypass"
    let payloadSize = 1024 * 1024

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body { _ = try await body.collect(upTo: 1024 * 1024) }
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      if let body = request.body {
        for try await chunk in body {
          sliceSizes.withLock { $0.append(chunk.readableBytes) }
        }
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payloadSize))))
    }

    let (client, _) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.chunkSize = payloadSize
      $0.checksums = .off
    }
    let uploaded = try await client.writeObject(
      BytesSource(data: Data(repeating: 0x55, count: payloadSize)),
      to: "bucket",
      as: "bypass",
      options: options,
      attemptTimeout: .seconds(15),
      stallConfig: .disabled
    )

    #expect(uploaded.size == Int64(payloadSize))
    #expect(sliceSizes.withLock { $0 } == [payloadSize])
    #expect(clock.sleepDurations.withLock { $0 }.isEmpty)
  }

  @Test func realWithTimeLimitClampsUploadTimeoutAndAttributesExpiryWithoutRecycling()
    async throws
  {
    let clock = TestClock()
    let payload = Data(repeating: 0xBB, count: 1024)
    let bodyStarted = WriteSignal()

    let mock = WriteTimeoutHTTPMock(consumeBody: false) { _, _, request, _ in
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        bodyStarted.fire()
        try await clock.sleep(for: .seconds(999))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }

    let (client, holder) = try makeWriteTimeoutClient(clock: clock, mock: mock)
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 10 * 1024 * 1024
      $0.checksums = .off
      $0.idempotent = true
      $0.resumePolicy = StorageResumePolicy<WriteObjectDetails>.defaultPolicy
        .withTimeLimit(.seconds(4))
    }

    let task = Task {
      try await client.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "real-time-limit",
        options: options,
        attemptTimeout: .seconds(15),
        stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
      )
    }

    await bodyStarted.wait()
    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(4))

    let err = await expectUploadError { try await task.value }
    #expect(holder.currentGeneration == 0)
    #expect(mock.attempts.map(\.timeout) == [.seconds(4)])
    if case .requestError(.exhausted(.elapsedTime)) = err {
    } else {
      Issue.record(
        "Expected .requestError(.exhausted(.elapsedTime)), got \(String(describing: err))")
    }
  }

  struct PublicWriteAttemptPrecedenceCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let clientAttemptTimeout: Duration?
    let writeAttemptTimeout: Duration?
    let optionAttemptTimeout: Duration?
    let optionStallTimeout: TransferStallTimeout?
    let expectedTimeout: Duration
  }

  @Test(arguments: [
    PublicWriteAttemptPrecedenceCase(
      testDescription: "per-request attemptTimeout overrides writeObject and client options",
      clientAttemptTimeout: .seconds(15),
      writeAttemptTimeout: .seconds(9),
      optionAttemptTimeout: .seconds(4),
      optionStallTimeout: nil,
      expectedTimeout: .seconds(4)
    ),
    PublicWriteAttemptPrecedenceCase(
      testDescription: "writeObject attemptTimeout overrides client options",
      clientAttemptTimeout: .seconds(15),
      writeAttemptTimeout: .seconds(9),
      optionAttemptTimeout: nil,
      optionStallTimeout: nil,
      expectedTimeout: .seconds(9)
    ),
    PublicWriteAttemptPrecedenceCase(
      testDescription: "client attemptTimeout used when writeObject and per-request are nil",
      clientAttemptTimeout: .seconds(11),
      writeAttemptTimeout: nil,
      optionAttemptTimeout: nil,
      optionStallTimeout: nil,
      expectedTimeout: .seconds(11)
    ),
    PublicWriteAttemptPrecedenceCase(
      testDescription: "nil attemptTimeout falls back to enabled stallTimeout.timeout",
      clientAttemptTimeout: nil,
      writeAttemptTimeout: nil,
      optionAttemptTimeout: nil,
      optionStallTimeout: TransferStallTimeout(
        minimumRateBytesPerSecond: 1024, timeout: .seconds(33)),
      expectedTimeout: .seconds(33)
    ),
    PublicWriteAttemptPrecedenceCase(
      testDescription: "nil attemptTimeout with disabled stallTimeout uses unboundedExecuteTimeout",
      clientAttemptTimeout: nil,
      writeAttemptTimeout: nil,
      optionAttemptTimeout: nil,
      optionStallTimeout: .disabled,
      expectedTimeout: unboundedExecuteTimeout
    ),
  ])
  func publicWriteObjectAttemptTimeoutPrecedence(_ testCase: PublicWriteAttemptPrecedenceCase)
    async throws
  {
    let clock = TestClock()
    let sessionURL = "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-t1"
    let payload = Data("hello".utf8)
    let mock = WriteTimeoutHTTPMock { idx, _, _, _ in
      if idx == 0 {
        return HTTPClientResponse(
          status: .ok, headers: ["Location": sessionURL], body: .bytes(ByteBuffer()))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }
    let holder = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clock, makeClient: { mock.makeManagedClient() })
    let clientOptions = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
        $0.attemptTimeout = testCase.clientAttemptTimeout
        $0.backoffPolicy = ZeroWriteBackoffPolicy()
      }
      $0.writeObject = WriteObjectOptions().with {
        $0.attemptTimeout = testCase.writeAttemptTimeout
      }
    }
    let client = try StorageClient(clientOptions, mock: holder, clock: clock, environment: [:])
    let options = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.checksums = .off
      $0.attemptTimeout = testCase.optionAttemptTimeout
      $0.stallTimeout = testCase.optionStallTimeout
    }

    let obj = try await client.writeObject(
      BytesSource(data: payload), to: "bucket", as: "obj", options: options)
    #expect(obj.size == UInt64(payload.count))
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[0].timeout == testCase.expectedTimeout)
  }

  @Test func publicResumeWriteObjectInheritsAttemptTimeoutPrecedence() async throws {
    let clock = TestClock()
    let sessionURL =
      "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=sess-resume-t1"
    let payload = Data("hello".utf8)
    let mock = WriteTimeoutHTTPMock { idx, _, _, _ in
      if idx == 0 {
        return HTTPClientResponse(
          status: .permanentRedirect,
          headers: ["Range": "bytes=0-4"],
          body: .bytes(ByteBuffer())
        )
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }
    let holder = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clock, makeClient: { mock.makeManagedClient() })
    let clientOptions = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
        $0.attemptTimeout = .seconds(15)
      }
      $0.writeObject = WriteObjectOptions().with {
        $0.attemptTimeout = .seconds(9)
      }
    }
    let client = try StorageClient(clientOptions, mock: holder, clock: clock, environment: [:])

    let obj = try await client.resumeWriteObject(
      BytesSource(data: payload),
      uploadId: sessionURL,
      options: WriteObjectOptions().with {
        $0.checksums = .off
        $0.attemptTimeout = .seconds(5)
      }
    )
    #expect(obj.size == UInt64(payload.count))
    #expect(mock.attempts.map(\.timeout) == [.seconds(5), .seconds(5)])
  }

  @Test func publicWriteObjectStallTimeoutPrecedenceAndDisabledOptOut() async throws {
    // Part A: per-request stallTimeout overrides clientOptions.writeObject.stallTimeout.
    let clockA = TestClock()
    let payload = Data(repeating: 0x12, count: 1024)
    let startedA = WriteSignal()
    let mockA = WriteTimeoutHTTPMock(consumeBody: false) { _, _, request, _ in
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        startedA.fire()
        try await clockA.sleep(for: .seconds(999))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }
    let holderA = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clockA, makeClient: { mockA.makeManagedClient() })
    let clientOptionsA = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
      }
      $0.writeObject = WriteObjectOptions().with {
        $0.resumableUploadThreshold = 10 * 1024 * 1024
        $0.checksums = .off
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(20))
      }
    }
    let clientA = try StorageClient(clientOptionsA, mock: holderA, clock: clockA, environment: [:])
    let taskA = Task {
      try await clientA.writeObject(
        BytesSource(data: payload),
        to: "bucket",
        as: "obj",
        options: WriteObjectOptions().with {
          $0.stallTimeout = TransferStallTimeout(
            minimumRateBytesPerSecond: 1000, timeout: .seconds(6))
        }
      )
    }
    await startedA.wait()
    await clockA.sleeperWaiting(count: 2)
    clockA.advance(by: .seconds(6))
    let errA = await expectUploadError { try await taskA.value }
    if case .requestError(.io(let inner)) = errA {
      #expect((inner as? TransferStalledError)?.stallTimeout == .seconds(6))
    } else {
      Issue.record("Expected 6s stall error, got \(String(describing: errA))")
    }

    // Part B: clientOptions.writeObject.stallTimeout inherited when per-request is nil.
    let clockB = TestClock()
    let startedB = WriteSignal()
    let mockB = WriteTimeoutHTTPMock(consumeBody: false) { _, _, request, _ in
      if let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        startedB.fire()
        try await clockB.sleep(for: .seconds(999))
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }
    let holderB = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clockB, makeClient: { mockB.makeManagedClient() })
    let clientOptionsB = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
      }
      $0.writeObject = WriteObjectOptions().with {
        $0.resumableUploadThreshold = 10 * 1024 * 1024
        $0.checksums = .off
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(7))
      }
    }
    let clientB = try StorageClient(clientOptionsB, mock: holderB, clock: clockB, environment: [:])
    let taskB = Task {
      try await clientB.writeObject(
        BytesSource(data: payload), to: "bucket", as: "obj", options: WriteObjectOptions())
    }
    await startedB.wait()
    await clockB.sleeperWaiting(count: 2)
    clockB.advance(by: .seconds(7))
    let errB = await expectUploadError { try await taskB.value }
    if case .requestError(.io(let inner)) = errB {
      #expect((inner as? TransferStalledError)?.stallTimeout == .seconds(7))
    } else {
      Issue.record("Expected 7s stall error, got \(String(describing: errB))")
    }

    // Part C: TransferStallTimeout.disabled overrides clientOptions.writeObject.stallTimeout.
    let clockC = TestClock()
    let mockC = WriteTimeoutHTTPMock(consumeBody: false) { _, _, request, _ in
      if let body = request.body {
        for try await _ in body {
          clockC.advance(by: .seconds(20))
        }
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: payload.count))))
    }
    let holderC = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clockC, makeClient: { mockC.makeManagedClient() })
    let clientOptionsC = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
      }
      $0.writeObject = WriteObjectOptions().with {
        $0.resumableUploadThreshold = 10 * 1024 * 1024
        $0.checksums = .off
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      }
    }
    let clientC = try StorageClient(clientOptionsC, mock: holderC, clock: clockC, environment: [:])
    let objC = try await clientC.writeObject(
      BytesSource(data: payload),
      to: "bucket",
      as: "obj",
      options: WriteObjectOptions().with { $0.stallTimeout = .disabled }
    )
    #expect(objC.size == UInt64(payload.count))
    #expect(holderC.currentGeneration == 0)
  }
}
