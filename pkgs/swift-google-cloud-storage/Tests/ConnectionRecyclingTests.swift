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
@testable import GoogleCloudStorage
import InMemoryLogging
import Logging
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Synchronization
import Testing

private struct ZeroRecyclingBackoff: BackoffPolicy {
  func backoffDelay(for state: RetryState) -> Duration { .zero }
}

private struct RecyclingLocalError: Error, Sendable {}

private final class RecyclingSignal: Sendable {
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

private final class RecyclingHTTPMock: Sendable {
  private final class InnerClient: _HTTPClientProtocol, Sendable {
    let id: Int
    let owner: RecyclingHTTPMock

    init(id: Int, owner: RecyclingHTTPMock) {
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
    var clientIDs: [Int] = []
    var shutdownIDs: [Int] = []
  }

  private let state = Mutex(State())
  private let consumeBody: Bool
  private let handler: Handler

  init(consumeBody: Bool = true, handler: @escaping Handler) {
    self.consumeBody = consumeBody
    self.handler = handler
  }

  var recordedClientIDs: [Int] { state.withLock { $0.clientIDs } }
  var shutdownIDs: [Int] { state.withLock { $0.shutdownIDs } }

  func makeManagedClient() -> ManagedHTTPClient {
    let id = state.withLock { s in
      let id = s.nextClientID
      s.nextClientID += 1
      return id
    }
    let owner = self
    return ManagedHTTPClient(client: InnerClient(id: id, owner: self)) {
      owner.state.withLock { $0.shutdownIDs.append(id) }
    }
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
      s.clientIDs.append(clientID)
      return current
    }
    return try await handler(idx, clientID, request, timeout)
  }
}

private struct RecyclingFailingSource: SeekableWriteObjectSource, Sendable {
  let totalSize: UInt64? = 1024

  mutating func read(maxBytes: Int) async throws -> ByteChunk? {
    throw WriteObjectSourceError.readFailed(underlyingError: RecyclingLocalError())
  }

  mutating func seek(to offset: UInt64) async throws {}
}

private func makeRecyclingClient(
  clock: any StorageClock,
  cooldown: Duration = .zero,
  logger: Logger? = nil,
  mock: RecyclingHTTPMock
) throws -> (StorageClient, StorageHTTPClientHolder) {
  let holder = StorageHTTPClientHolder(
    recycleCooldown: cooldown,
    clock: clock,
    logger: logger,
    makeClient: { mock.makeManagedClient() }
  )
  let options = StorageClientOptions().with {
    $0.client = .init().with {
      $0.endpoint = "http://mock-storage.local"
      $0.credentials = try! Credentials(configuration: .anonymous)
      $0.backoffPolicy = ZeroRecyclingBackoff()
      $0.logger = logger
    }
  }
  let client = try StorageClient(options, mock: holder, clock: clock, environment: [:])
  return (client, holder)
}

private func crc32cString(for data: Data) -> String {
  var calc = CRC32CCalculator()
  calc.update(data)
  return calc.finalize()
}

private struct RecyclingYieldThenHangSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  let firstChunk: ByteBuffer
  let secondPullStarted: RecyclingSignal

  struct AsyncIterator: AsyncIteratorProtocol {
    let firstChunk: ByteBuffer
    let secondPullStarted: RecyclingSignal
    var pulledFirst = false

    mutating func next() async throws -> ByteBuffer? {
      if !pulledFirst {
        pulledFirst = true
        return firstChunk
      }
      secondPullStarted.fire()
      try await Task.sleep(for: .seconds(3600))
      return nil
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(firstChunk: firstChunk, secondPullStarted: secondPullStarted)
  }
}

private func readBodyData(_ handle: any ReadObjectHandleProtocol) async throws -> Data {
  var out = Data()
  for try await chunk in handle.body {
    out.append(contentsOf: chunk)
  }
  return out
}

@Suite struct ConnectionRecyclingTests {
  @Test func readAndWriteStallsAndHandshakeTimeoutsRecycleSlot() async throws {
    // 1. Read stall recycles slot 0 -> 1 and retries on fresh ManagedHTTPClient.
    let readClock = TestClock()
    let readPayload = Data("hello world".utf8)
    let readSecondPull = RecyclingSignal()
    let readMock = RecyclingHTTPMock { idx, _, _, _ in
      if idx == 0 {
        let stream = RecyclingYieldThenHangSequence(
          firstChunk: ByteBuffer(string: "hello"),
          secondPullStarted: readSecondPull
        )
        return HTTPClientResponse(
          status: .ok,
          headers: [
            "Content-Length": "\(readPayload.count)",
            "x-goog-hash": "crc32c=\(crc32cString(for: readPayload))",
          ],
          body: .stream(stream)
        )
      }
      return HTTPClientResponse(
        status: .partialContent,
        headers: ["Content-Range": "bytes 5-10/\(readPayload.count)"],
        body: .bytes(ByteBuffer(string: " world"))
      )
    }
    let (readClient, readHolder) = try makeRecyclingClient(clock: readClock, mock: readMock)
    let readHandle = readClient.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      }
    )
    let firstReadChunk = RecyclingSignal()
    let readTask = Task {
      var data = Data()
      for try await chunk in readHandle.body {
        data.append(contentsOf: chunk)
        firstReadChunk.fire()
      }
      return data
    }
    await firstReadChunk.wait()
    await readSecondPull.wait()
    await readClock.sleeperWaiting()
    readClock.advance(by: .seconds(5))
    #expect(try await readTask.value == readPayload)
    #expect(readHolder.currentGeneration == 1)
    #expect(readMock.recordedClientIDs == [0, 1])

    // 2. Write stall recycles slot 0 -> 1 and retries on fresh ManagedHTTPClient.
    let writeClock = TestClock()
    let writeStarted = RecyclingSignal()
    let writeMock = RecyclingHTTPMock(consumeBody: false) { idx, _, request, _ in
      if idx == 0 {
        if let body = request.body {
          var it = body.makeAsyncIterator()
          _ = try await it.next()
          writeStarted.fire()
          try await writeClock.sleep(for: .seconds(999))
        }
      } else if let body = request.body {
        _ = try await body.collect(upTo: 1024 * 1024)
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: 1024))))
    }
    let (writeClient, writeHolder) = try makeRecyclingClient(clock: writeClock, mock: writeMock)
    let writeTask = Task {
      try await writeClient.writeObject(
        BytesSource(data: Data(repeating: 0x11, count: 1024)),
        to: "bucket",
        as: "obj",
        options: WriteObjectOptions().with {
          $0.resumableUploadThreshold = 10 * 1024 * 1024
          $0.checksums = .off
          $0.idempotent = true
          $0.stallTimeout = TransferStallTimeout(
            minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
        }
      )
    }
    await writeStarted.wait()
    await writeClock.sleeperWaiting(count: 2)
    writeClock.advance(by: .seconds(5))
    let uploaded = try await writeTask.value
    #expect(uploaded.size == 1024)
    #expect(writeHolder.currentGeneration == 1)
    #expect(writeMock.recordedClientIDs == [0, 1])

    // 3. Handshake HTTPClientError.deadlineExceeded recycles slot 0 -> 1.
    let handshakeClock = TestClock()
    let handshakeMock = RecyclingHTTPMock { idx, _, _, _ in
      if idx == 0 { throw HTTPClientError.deadlineExceeded }
      return HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "2", "x-goog-hash": "crc32c=\(crc32cString(for: Data("ok".utf8)))",
        ],
        body: .bytes(ByteBuffer(string: "ok"))
      )
    }
    let (handshakeClient, handshakeHolder) = try makeRecyclingClient(
      clock: handshakeClock, mock: handshakeMock)
    #expect(
      try await readBodyData(handshakeClient.readObject(from: "bucket", object: "obj"))
        == Data("ok".utf8))
    #expect(handshakeHolder.currentGeneration == 1)
    #expect(handshakeMock.recordedClientIDs == [0, 1])
  }

  @Test func nonStallFailuresAndBudgetExpiryDoNotRecycleSlot() async throws {
    // 1. Global withTimeLimit expiry does NOT recycle.
    let limitClock = TestClock()
    let limitMock = RecyclingHTTPMock { _, _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { _ in }
      return HTTPClientResponse(
        status: .ok, headers: ["Content-Length": "100"], body: .stream(stream))
    }
    let (limitClient, limitHolder) = try makeRecyclingClient(clock: limitClock, mock: limitMock)
    let limitHandle = limitClient.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy
          .withTimeLimit(.seconds(3))
      }
    )
    let limitTask = Task { try await readBodyData(limitHandle) }
    await limitClock.sleeperWaiting()
    limitClock.advance(by: .seconds(3))
    _ = await expectError(ReadObjectError.self) { try await limitTask.value }
    #expect(limitHolder.currentGeneration == 0)

    // 2. Consumer task cancellation & handle.cancel() do NOT recycle.
    for useHandleCancel in [false, true] {
      let cancelClock = TestClock()
      let cancelMock = RecyclingHTTPMock { _, _, _, _ in
        let stream = AsyncThrowingStream<ByteBuffer, any Error> { _ in }
        return HTTPClientResponse(
          status: .ok, headers: ["Content-Length": "100"], body: .stream(stream))
      }
      let (cancelClient, cancelHolder) = try makeRecyclingClient(
        clock: cancelClock, mock: cancelMock)
      let handle = cancelClient.readObject(
        from: "bucket",
        object: "obj",
        options: ReadObjectOptions().with {
          $0.checksums = .off
          $0.stallTimeout = TransferStallTimeout(
            minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
        }
      )
      let task = Task { try await readBodyData(handle) }
      await cancelClock.sleeperWaiting()
      if useHandleCancel { handle.cancel() } else { task.cancel() }
      await #expect(throws: CancellationError.self) { _ = try await task.value }
      #expect(cancelHolder.currentGeneration == 0)
    }

    // 3. HTTP 404/503 ServiceError does NOT recycle.
    let serviceJSON = Data(
      #"{"error":{"code":404,"message":"not found","status":"NOT_FOUND"}}"#.utf8)
    let serviceMock = RecyclingHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .notFound,
        headers: ["Content-Type": "application/json"],
        body: .bytes(ByteBuffer(data: serviceJSON))
      )
    }
    let (serviceClient, serviceHolder) = try makeRecyclingClient(
      clock: TestClock(), mock: serviceMock)
    _ = await expectError(ReadObjectError.self) {
      try await readBodyData(serviceClient.readObject(from: "bucket", object: "missing"))
    }
    #expect(serviceHolder.currentGeneration == 0)

    // 4. Read checksum mismatch does NOT recycle.
    let mismatchMock = RecyclingHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "5",
          "x-goog-hash": "crc32c=\(crc32cString(for: Data("other".utf8)))",
        ],
        body: .bytes(ByteBuffer(string: "hello"))
      )
    }
    let (mismatchClient, mismatchHolder) = try makeRecyclingClient(
      clock: TestClock(), mock: mismatchMock)
    _ = await expectError(ReadObjectError.self) {
      try await readBodyData(mismatchClient.readObject(from: "bucket", object: "bad-crc"))
    }
    #expect(mismatchHolder.currentGeneration == 0)

    // 5. WriteObjectSourceError does NOT recycle.
    let sourceErrMock = RecyclingHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: ["Location": "http://mock-storage.local/upload/storage/v1/b/bucket/o?upload_id=s"],
        body: .bytes(ByteBuffer())
      )
    }
    let (sourceErrClient, sourceErrHolder) = try makeRecyclingClient(
      clock: TestClock(), mock: sourceErrMock)
    _ = await expectUploadError {
      try await sourceErrClient.writeObject(
        RecyclingFailingSource(),
        to: "bucket",
        as: "fail",
        options: WriteObjectOptions().with {
          $0.resumableUploadThreshold = 0
          $0.checksums = .off
        }
      )
    }
    #expect(sourceErrHolder.currentGeneration == 0)
  }

  @Test func siblingStreamDrainsWhileCooldownAndRecyclingProtectPool() async throws {
    let clock = TestClock()
    let siblingGate = RecyclingSignal()
    let stalledSignals = [RecyclingSignal(), RecyclingSignal(), RecyclingSignal()]
    let stalledIndex = Mutex<Int>(0)
    let mock = RecyclingHTTPMock { _, _, request, _ in
      if request.url.contains("/o/sibling") {
        let stream = AsyncThrowingStream<ByteBuffer, any Error> { cont in
          Task {
            cont.yield(ByteBuffer(string: "sibling-1-"))
            await siblingGate.wait()
            cont.yield(ByteBuffer(string: "sibling-2"))
            cont.finish()
          }
        }
        return HTTPClientResponse(
          status: .ok, headers: ["Content-Length": "19"], body: .stream(stream))
      }
      if request.url.contains("/o/stalled"), request.headers.first(name: "Range") == nil {
        let idx = stalledIndex.withLock { i -> Int in
          defer { i += 1 }
          return i
        }
        let stream = RecyclingYieldThenHangSequence(
          firstChunk: ByteBuffer(string: "part1"),
          secondPullStarted: stalledSignals[idx]
        )
        return HTTPClientResponse(
          status: .ok, headers: ["Content-Length": "10"], body: .stream(stream))
      }
      return HTTPClientResponse(
        status: .partialContent,
        headers: ["Content-Range": "bytes 5-9/10"],
        body: .bytes(ByteBuffer(string: "part2"))
      )
    }

    let (client, holder) = try makeRecyclingClient(
      clock: clock, cooldown: .seconds(5), mock: mock)

    // Start healthy sibling stream on generation 0 (client 0).
    let siblingHandle = client.readObject(
      from: "bucket",
      object: "sibling",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.stallTimeout = .disabled
      }
    )
    let siblingFirst = RecyclingSignal()
    let siblingTask = Task {
      var data = Data()
      for try await chunk in siblingHandle.body {
        data.append(contentsOf: chunk)
        siblingFirst.fire()
      }
      return data
    }
    await siblingFirst.wait()

    // Stalled read on generation 0 recycles to generation 1 (client 1), leaving client 0 alive.
    let stalledHandle = client.readObject(
      from: "bucket",
      object: "stalled",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      }
    )
    let stalledFirst = RecyclingSignal()
    let stalledTask = Task {
      var data = Data()
      for try await chunk in stalledHandle.body {
        data.append(contentsOf: chunk)
        stalledFirst.fire()
      }
      return data
    }
    await stalledFirst.wait()
    await stalledSignals[0].wait()
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(5))
    #expect(try await stalledTask.value == Data("part1part2".utf8))
    #expect(holder.currentGeneration == 1)
    #expect(mock.shutdownIDs.isEmpty)

    // Within 5s cooldown (< 5s), another stall does NOT recycle generation 1.
    clock.advance(by: .seconds(3))
    let suppressedHandle = client.readObject(
      from: "bucket",
      object: "stalled",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(1))
      }
    )
    let suppressedFirst = RecyclingSignal()
    let suppressedTask = Task {
      var data = Data()
      for try await chunk in suppressedHandle.body {
        data.append(contentsOf: chunk)
        suppressedFirst.fire()
      }
      return data
    }
    await suppressedFirst.wait()
    await stalledSignals[1].wait()
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(1))
    _ = try await suppressedTask.value
    #expect(holder.currentGeneration == 1)

    // Once 5s cooldown passes (+2s -> total 6s since last recycle), next stall recycles 1 -> 2.
    clock.advance(by: .seconds(2))
    let postCooldownHandle = client.readObject(
      from: "bucket",
      object: "stalled",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(1))
      }
    )
    let postCooldownFirst = RecyclingSignal()
    let postCooldownTask = Task {
      var data = Data()
      for try await chunk in postCooldownHandle.body {
        data.append(contentsOf: chunk)
        postCooldownFirst.fire()
      }
      return data
    }
    await postCooldownFirst.wait()
    await stalledSignals[2].wait()
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(1))
    _ = try await postCooldownTask.value
    #expect(holder.currentGeneration == 2)

    // Releasing sibling stream lets it finish on client 0, triggering deferred shutdown of client 0.
    siblingGate.fire()
    #expect(try await siblingTask.value == Data("sibling-1-sibling-2".utf8))
    #expect(mock.shutdownIDs.contains(0))
  }

  @Test func observabilityLogsStallsAndRecyclingWithoutLeakingSecrets() async throws {
    let logHandler = InMemoryLogHandler()
    var logger = Logger(label: "storage.timeout.test", factory: { _ in logHandler })
    logger.logLevel = .debug

    let clock = TestClock()
    let secretPayload = Data("SUPER_SECRET_PAYLOAD_MARKER_XYZ".utf8)
    let csekKeyData = Data(repeating: 0x5A, count: 32)
    let csek = try CustomerEncryptionKeyOptions(key: csekKeyData)

    let writeStalledOnce = Mutex<Bool>(false)
    let writeStarted = RecyclingSignal()
    let readSecondPull = RecyclingSignal()

    let mock = RecyclingHTTPMock(consumeBody: false) { _, _, request, _ in
      if request.method == .GET {
        if request.headers.first(name: "Range") == nil {
          let stream = RecyclingYieldThenHangSequence(
            firstChunk: ByteBuffer(data: secretPayload.prefix(10)),
            secondPullStarted: readSecondPull
          )
          return HTTPClientResponse(
            status: .ok,
            headers: ["Content-Length": "\(secretPayload.count)"],
            body: .stream(stream)
          )
        }
        return HTTPClientResponse(
          status: .partialContent,
          headers: ["Content-Range": "bytes 10-\(secretPayload.count - 1)/\(secretPayload.count)"],
          body: .bytes(ByteBuffer(data: secretPayload.dropFirst(10)))
        )
      }
      // Simple upload POST: stall on attempt 0, succeed on attempt 1.
      let shouldStall = writeStalledOnce.withLock { flag -> Bool in
        if flag { return false }
        flag = true
        return true
      }
      if shouldStall, let body = request.body {
        var it = body.makeAsyncIterator()
        _ = try await it.next()
        writeStarted.fire()
        try await clock.sleep(for: .seconds(999))
      } else if let body = request.body {
        _ = try await body.collect(upTo: 1024 * 1024)
      }
      return HTTPClientResponse(
        status: .ok, body: .bytes(ByteBuffer(data: makeObjectJSON(size: secretPayload.count))))
    }

    let (client, holder) = try makeRecyclingClient(
      clock: clock, cooldown: .seconds(5), logger: logger, mock: mock)

    // 1. Trigger read stall (recycles generation 0 -> 1 and emits read stall + recycle logs).
    let readHandle = client.readObject(
      from: "bucket",
      object: "secret",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.customerEncryptionKey = csek
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(2))
      }
    )
    let readFirst = RecyclingSignal()
    let readTask = Task {
      var data = Data()
      for try await chunk in readHandle.body {
        data.append(contentsOf: chunk)
        readFirst.fire()
      }
      return data
    }
    await readFirst.wait()
    await readSecondPull.wait()
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(2))
    #expect(try await readTask.value == secretPayload)
    #expect(holder.currentGeneration == 1)

    // 2. Trigger write stall within 5s cooldown (< 5s -> emits write stall + cooldown-suppressed logs).
    let writeTask = Task {
      try await client.writeObject(
        BytesSource(data: secretPayload),
        to: "bucket",
        as: "secret",
        options: WriteObjectOptions().with {
          $0.resumableUploadThreshold = 10 * 1024 * 1024
          $0.checksums = .off
          $0.idempotent = true
          $0.customerEncryptionKey = csek
          $0.stallTimeout = TransferStallTimeout(
            minimumRateBytesPerSecond: 1000, timeout: .seconds(2))
        }
      )
    }
    await writeStarted.wait()
    await clock.sleeperWaiting(count: 2)
    clock.advance(by: .seconds(2))
    _ = try await writeTask.value

    let entries = logHandler.entries
    let readStallLog = try #require(
      entries.first { $0.metadata["phase"] == .string("read") }, "\(entries)")
    let writeStallLog = try #require(
      entries.first { $0.metadata["phase"] == .string("write") }, "\(entries)")
    let recycledLog = try #require(
      entries.first { $0.metadata["cooldownSuppressed"] == .string("false") }, "\(entries)")
    let cooldownLog = try #require(
      entries.first { $0.metadata["cooldownSuppressed"] == .string("true") }, "\(entries)")

    for stallLog in [readStallLog, writeStallLog] {
      #expect(stallLog.level == .debug)
      #expect(stallLog.metadata["gcp.artifact.id"] == .string("google-cloud-storage"))
      #expect(stallLog.metadata["gcp.client.service"] == .string("storage"))
      #expect(stallLog.metadata["bytesTransferred"] != nil)
      #expect(stallLog.metadata["elapsed"] != nil)
      #expect(stallLog.metadata["minimumRateBytesPerSecond"] == .string("1000"))
      #expect(stallLog.metadata["stallTimeout"] != nil)
    }

    #expect(recycledLog.level == .debug)
    #expect(recycledLog.metadata["gcp.artifact.id"] == .string("google-cloud-storage"))
    #expect(recycledLog.metadata["gcp.client.service"] == .string("storage"))
    #expect(recycledLog.metadata["oldGeneration"] == .string("0"))
    #expect(recycledLog.metadata["newGeneration"] == .string("1"))

    #expect(cooldownLog.level == .debug)
    #expect(cooldownLog.metadata["gcp.artifact.id"] == .string("google-cloud-storage"))
    #expect(cooldownLog.metadata["gcp.client.service"] == .string("storage"))
    #expect(cooldownLog.metadata["oldGeneration"] == .string("1"))
    #expect(cooldownLog.metadata["newGeneration"] == .string("1"))
    #expect(cooldownLog.metadata["cooldownRemaining"] != nil)

    // Ensure no payload bytes or CSEK secrets appear anywhere in emitted logs.
    for entry in entries {
      let rendered = "\(entry.message) \(entry.metadata)"
      #expect(!rendered.contains("SUPER_SECRET_PAYLOAD_MARKER_XYZ"))
      #expect(!rendered.contains(csek.keyBase64))
      #expect(!rendered.contains(csek.keyHashBase64))
    }
  }
}
