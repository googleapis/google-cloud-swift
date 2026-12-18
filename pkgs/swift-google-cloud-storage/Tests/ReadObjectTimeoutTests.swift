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

private final class WaitSignal: Sendable {
  private struct State: Sendable {
    var fired = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  func fire() {
    let toResume = state.withLock { s -> [CheckedContinuation<Void, Never>] in
      guard !s.fired else { return [] }
      s.fired = true
      let copy = s.waiters
      s.waiters.removeAll(keepingCapacity: false)
      return copy
    }
    for w in toResume { w.resume() }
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

private struct ZeroBackoffPolicy: BackoffPolicy {
  func backoffDelay(for state: RetryState) -> Duration { .zero }
}

private struct RecordedAttempt: Sendable {
  let clientID: Int
  let url: String
  let rangeHeader: String?
  let timeout: Duration
}

private final class RecordingClock: StorageClock, Sendable {
  let inner: TestClock
  let sleepDurations = Mutex<[Duration]>([])

  init(inner: TestClock = TestClock()) {
    self.inner = inner
  }

  func now() -> ContinuousClock.Instant { inner.now() }

  func sleep(for duration: Duration) async throws {
    sleepDurations.withLock { $0.append(duration) }
    try await inner.sleep(for: duration)
  }

  func sleeperWaiting(count: Int = 1) async {
    await inner.sleeperWaiting(count: count)
  }

  func advance(by duration: Duration) {
    inner.advance(by: duration)
  }
}

private final class SteppedNowClock: StorageClock, Sendable {
  private struct State: Sendable {
    var current: ContinuousClock.Instant
    var waits: [CheckedContinuation<Void, any Error>] = []
  }

  private let state: Mutex<State>

  init(start: ContinuousClock.Instant = .now) {
    self.state = Mutex(State(current: start))
  }

  func now() -> ContinuousClock.Instant {
    state.withLock { $0.current }
  }

  func advanceNow(by duration: Duration) {
    state.withLock { $0.current = $0.current.advanced(by: duration) }
  }

  func sleep(for duration: Duration) async throws {
    if Task.isCancelled { throw CancellationError() }
    // Never fires before the chunk pull finishes; cancels cleanly via group.cancelAll().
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
      let pending = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
        let copy = state.waits
        state.waits.removeAll(keepingCapacity: false)
        return copy
      }
      for c in pending {
        c.resume(throwing: CancellationError())
      }
    }
  }
}

private struct SteppedPullSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  struct Step: Sendable {
    let advanceBy: Duration
    let data: Data
  }

  let steps: [Step]
  let clock: SteppedNowClock

  struct AsyncIterator: AsyncIteratorProtocol {
    let steps: [Step]
    let clock: SteppedNowClock
    var index = 0

    mutating func next() async throws -> ByteBuffer? {
      guard index < steps.count else {
        return nil
      }
      let step = steps[index]
      index += 1
      if step.advanceBy > .zero {
        clock.advanceNow(by: step.advanceBy)
      }
      return ByteBuffer(data: step.data)
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(steps: steps, clock: clock)
  }
}

private final class TimeoutTestHTTPMock: Sendable {
  private final class InnerClient: _HTTPClientProtocol, Sendable {
    let id: Int
    let owner: TimeoutTestHTTPMock

    init(id: Int, owner: TimeoutTestHTTPMock) {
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
    var attempts: [RecordedAttempt] = []
  }

  private let state = Mutex(State())
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var attempts: [RecordedAttempt] {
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
    let idx = state.withLock { s in
      let current = s.requestIndex
      s.requestIndex += 1
      s.attempts.append(
        RecordedAttempt(
          clientID: clientID,
          url: request.url,
          rangeHeader: request.headers.first(name: "Range"),
          timeout: timeout
        )
      )
      return current
    }
    return try await handler(idx, clientID, request, timeout)
  }
}

private func makeTimeoutTestClient(
  clock: any StorageClock,
  attemptTimeout: Duration? = .seconds(15),
  mock: TimeoutTestHTTPMock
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
      $0.backoffPolicy = ZeroBackoffPolicy()
    }
  }
  let client = try StorageClient(options, mock: holder, clock: clock, environment: [:])
  return (client, holder)
}

private func crc32cBase64String(for data: Data) -> String {
  var calc = CRC32CCalculator()
  calc.update(data)
  return calc.finalize()
}

private func readAll(_ handle: any ReadObjectHandleProtocol) async throws -> Data {
  var out = Data()
  for try await chunk in handle.body {
    out.append(contentsOf: chunk)
  }
  return out
}

@Suite struct ReadObjectTimeoutTests {
  struct HandshakeCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let attemptTimeout: Duration?
    let stallConfig: TransferStallTimeout
    let expectedTimeout: Duration
  }

  @Test(arguments: [
    HandshakeCase(
      testDescription: "explicit attemptTimeout overrides stallConfig",
      attemptTimeout: .seconds(12),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(45)),
      expectedTimeout: .seconds(12)
    ),
    HandshakeCase(
      testDescription: "nil attemptTimeout falls back to enabled stallConfig.timeout",
      attemptTimeout: nil,
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(45)),
      expectedTimeout: .seconds(45)
    ),
    HandshakeCase(
      testDescription: "nil attemptTimeout with disabled stallConfig uses unboundedExecuteTimeout",
      attemptTimeout: nil,
      stallConfig: .disabled,
      expectedTimeout: unboundedExecuteTimeout
    ),
  ])
  func handshakeTimeoutResolutionAndFallbacks(_ testCase: HandshakeCase) async throws {
    let clock = TestClock()
    let payload = Data("hello".utf8)
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let (client, _) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: testCase.attemptTimeout,
      stallConfig: testCase.stallConfig
    )

    let data = try await readAll(handle)
    #expect(data == payload)
    #expect(mock.attempts.count == 1)
    #expect(mock.attempts[0].timeout == testCase.expectedTimeout)
  }

  @Test func publicReadObjectInheritsClientAttemptTimeout() async throws {
    let clock = TestClock()
    let payload = Data("ok".utf8)
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let (client, _) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(9), mock: mock)

    let data = try await readAll(client.readObject(from: "bucket", object: "obj"))
    #expect(data == payload)
    #expect(mock.attempts.map(\.timeout) == [.seconds(9)])
  }

  @Test func handshakeDeadlineExceededRetriesAndRecyclesSlot() async throws {
    let clock = TestClock()
    let payload = Data("recovered".utf8)
    let mock = TimeoutTestHTTPMock { idx, _, _, _ in
      if idx == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      return HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(5), mock: mock)

    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(5),
      stallConfig: .disabled
    )
    let data = try await readAll(handle)

    #expect(data == payload)
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[0].clientID == 0)
    #expect(mock.attempts[1].clientID == 1)
  }

  @Test func midStreamSilenceStallsRecyclesPinsGenerationAndResumes() async throws {
    let clock = TestClock()
    let fullPayload = Data("hello world".utf8)
    let part1 = Data("hello".utf8)
    let part2 = Data(" world".utf8)
    let crc = crc32cBase64String(for: fullPayload)
    let secondPullStarted = WaitSignal()

    let mock = TimeoutTestHTTPMock { idx, _, _, _ in
      if idx == 0 {
        return HTTPClientResponse(
          status: .ok,
          headers: [
            "Content-Length": "\(fullPayload.count)",
            "x-goog-generation": "42",
            "x-goog-hash": "crc32c=\(crc)",
          ],
          body: .stream(
            YieldThenHangStream(firstChunk: ByteBuffer(data: part1)) {
              secondPullStarted.fire()
            })
        )
      }
      return HTTPClientResponse(
        status: .partialContent,
        headers: [
          "Content-Range": "bytes 5-10/\(fullPayload.count)",
          "x-goog-generation": "42",
        ],
        body: .bytes(ByteBuffer(data: part2))
      )
    }

    let (client, holder) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let firstChunkReceived = WaitSignal()
    let readTask = Task {
      var out = Data()
      for try await chunk in handle.body {
        out.append(contentsOf: chunk)
        firstChunkReceived.fire()
      }
      return out
    }

    await firstChunkReceived.wait()
    await secondPullStarted.wait()
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(10))
    let received = try await readTask.value

    #expect(received == fullPayload)
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[0].clientID == 0)
    #expect(mock.attempts[1].clientID == 1)
    #expect(mock.attempts[1].rangeHeader == "bytes=5-")
    #expect(mock.attempts[1].url.contains("generation=42"))
  }

  @Test func midStreamTrickleStallDiscardsStalledChunkRecyclesAndResumes() async throws {
    let clock = SteppedNowClock()
    let prefix = Data("0123456789".utf8)
    let trickle = Data("abcdefghij".utf8)
    let suffix = Data("klmno".utf8)
    let fullPayload = prefix + trickle + suffix
    let crc = crc32cBase64String(for: fullPayload)

    var steps = [SteppedPullSequence.Step(advanceBy: .zero, data: prefix)]
    for byte in trickle {
      steps.append(.init(advanceBy: .seconds(1), data: Data([byte])))
    }
    // 11th slow byte pushes activeStallElapsed past 10s; its corrupt payload "X" MUST be discarded.
    steps.append(.init(advanceBy: .seconds(1), data: Data("X".utf8)))

    let seq = SteppedPullSequence(steps: steps, clock: clock)
    let mock = TimeoutTestHTTPMock { idx, _, _, _ in
      if idx == 0 {
        return HTTPClientResponse(
          status: .ok,
          headers: [
            "Content-Length": "\(fullPayload.count)",
            "x-goog-generation": "77",
            "x-goog-hash": "crc32c=\(crc)",
          ],
          body: .stream(seq)
        )
      }
      return HTTPClientResponse(
        status: .partialContent,
        headers: [
          "Content-Range": "bytes 20-24/\(fullPayload.count)",
          "x-goog-generation": "77",
        ],
        body: .bytes(ByteBuffer(data: suffix))
      )
    }

    let (client, holder) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let data = try await readAll(handle)
    #expect(data == fullPayload)
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[1].rangeHeader == "bytes=20-")
    #expect(mock.attempts[1].clientID == 1)
  }

  @Test func neverResumeSurfacesTransferStalledErrorOnMidStreamStall() async throws {
    let clock = TestClock()
    let secondPullStarted = WaitSignal()
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "100"],
        body: .stream(
          YieldThenHangStream(firstChunk: ByteBuffer(string: "hello")) {
            secondPullStarted.fire()
          })
      )
    }

    let (client, holder) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = NeverResume()
      $0.checksums = .off
    }
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: options,
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let firstChunkReceived = WaitSignal()
    let failTask = Task {
      var out = Data()
      for try await chunk in handle.body {
        out.append(contentsOf: chunk)
        firstChunkReceived.fire()
      }
      return out
    }
    await firstChunkReceived.wait()
    await secondPullStarted.wait()
    await clock.sleeperWaiting()
    clock.advance(by: .seconds(10))

    do {
      _ = try await failTask.value
      Issue.record("Expected ReadObjectError.resumeFailed")
    } catch let error as ReadObjectError {
      guard case .resumeFailed(let received, .io(let underlying)) = error else {
        Issue.record("Expected .resumeFailed(_, .io(TransferStalledError)), got \(error)")
        return
      }
      #expect(received == 5)
      #expect(
        (underlying as? TransferStalledError)
          == TransferStalledError(
            minimumRateBytesPerSecond: 1000,
            stallTimeout: .seconds(10),
            bytesTransferred: 0,
            elapsed: .seconds(10)
          ))
    }
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 1)
  }

  @Test func completionExceptionTreatsFinalChunkAsHealthyEvenWhenSlow() async throws {
    let payload = Data("0123456789".utf8)
    let crc = crc32cBase64String(for: payload)

    // Case 1: Final chunk completes totalBytes (10 == 10) after 12s (> 10s stall timeout) -> healthy.
    let completeClock = SteppedNowClock()
    let completeSeq = SteppedPullSequence(
      steps: [.init(advanceBy: .seconds(12), data: payload)],
      clock: completeClock
    )
    let completeMock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc)",
        ],
        body: .stream(completeSeq)
      )
    }
    let (completeClient, completeHolder) = try makeTimeoutTestClient(
      clock: completeClock, mock: completeMock)
    let completeHandle = completeClient.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )
    let received = try await readAll(completeHandle)
    #expect(received == payload)
    #expect(completeHolder.currentGeneration == 0)

    // Case 2: Control check when totalBytes is larger (20 > 10), so chunk is NOT complete -> stalls.
    let incompleteClock = SteppedNowClock()
    let incompleteSeq = SteppedPullSequence(
      steps: [.init(advanceBy: .seconds(12), data: payload)],
      clock: incompleteClock
    )
    let incompleteMock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "20"],
        body: .stream(incompleteSeq)
      )
    }
    let (incompleteClient, incompleteHolder) = try makeTimeoutTestClient(
      clock: incompleteClock, mock: incompleteMock)
    let incompleteHandle = incompleteClient.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.resumePolicy = NeverResume()
        $0.checksums = .off
      },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )
    let error = await expectError(ReadObjectError.self) {
      try await readAll(incompleteHandle)
    }
    if case .resumeFailed(let bytes, .io(let underlying)) = error {
      #expect(bytes == 0)
      #expect((underlying as? TransferStalledError)?.bytesTransferred == 10)
    } else {
      Issue.record("Expected stall failure on incomplete chunk, got \(String(describing: error))")
    }
    #expect(incompleteHolder.currentGeneration == 1)
  }

  @Test func slowConsumerPauseBetweenReadsDoesNotTriggerStall() async throws {
    let clock = TestClock()
    let fullPayload = Data("hello world".utf8)
    let part1 = Data("hello".utf8)
    let part2 = Data(" world".utf8)
    let crc = crc32cBase64String(for: fullPayload)

    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        continuation.yield(ByteBuffer(data: part1))
        continuation.yield(ByteBuffer(data: part2))
        continuation.finish()
      }
      return HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(fullPayload.count)",
          "x-goog-hash": "crc32c=\(crc)",
        ],
        body: .stream(stream)
      )
    }
    let (client, holder) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
    )

    var received = Data()
    for try await chunk in handle.body {
      if received.isEmpty {
        // Consumer pauses 60s (> 5s stall timeout) before pulling the next chunk.
        clock.advance(by: .seconds(60))
      }
      received.append(contentsOf: chunk)
    }

    #expect(received == fullPayload)
    #expect(holder.currentGeneration == 0)
    #expect(mock.attempts.count == 1)
  }

  @Test func remainingTimeClampsHandshakeTimeoutAndAttributesPreBodyExpiry() async throws {
    let clock = TestClock()
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      clock.advance(by: .seconds(3))
      throw HTTPClientError.deadlineExceeded
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(15), mock: mock)
    let policy = MockResumePolicy<ReadObjectDetails>(
      onError: { _, e in .resume(e) },
      remainingTime: { _ in .seconds(3) }
    )
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with { $0.resumePolicy = policy },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
    )

    let err = await expectError(ReadObjectError.self) {
      try await readAll(handle)
    }
    #expect(mock.attempts.map(\.timeout) == [.seconds(3)])
    #expect(holder.currentGeneration == 0)
    if case .requestError(.exhausted(.elapsedTime(_, .io(let inner)))) = err {
      #expect((inner as? HTTPClientError) == .deadlineExceeded)
    } else {
      Issue.record("Expected pre-body .requestError(.exhausted), got \(String(describing: err))")
    }
  }

  @Test(arguments: [0, 5])
  func remainingTimeClampsStallTimerAndAttributesPostHeaderExpiry(initialBytes: Int) async throws {
    let clock = RecordingClock()
    let secondPullStarted = WaitSignal()
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      let body: HTTPClientResponse.Body =
        if initialBytes > 0 {
          .stream(
            YieldThenHangStream(firstChunk: ByteBuffer(repeating: 0x61, count: initialBytes)) {
              secondPullStarted.fire()
            })
        } else {
          .stream(AsyncThrowingStream<ByteBuffer, any Error> { _ in })
        }
      return HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "100"],
        body: body
      )
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(15), mock: mock)
    let policy = MockResumePolicy<ReadObjectDetails>(
      onError: { _, e in .resume(e) },
      remainingTime: { state in
        let deadline = state.start + .seconds(4)
        let now = StorageClockContext.current?.now() ?? clock.now()
        return now < deadline ? (deadline - now) : .zero
      }
    )
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.resumePolicy = policy
        $0.checksums = .off
      },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
    )

    let firstChunkReceived = WaitSignal()
    let bodyTask = Task {
      for try await _ in handle.body {
        firstChunkReceived.fire()
      }
    }
    if initialBytes > 0 {
      await firstChunkReceived.wait()
      await secondPullStarted.wait()
    }
    await clock.sleeperWaiting()
    #expect(clock.sleepDurations.withLock { $0 } == [.seconds(4)])
    clock.advance(by: .seconds(4))

    let err = await expectError(ReadObjectError.self) {
      try await bodyTask.value
    }
    #expect(holder.currentGeneration == 0)
    if case .resumeFailed(let bytes, .exhausted(.elapsedTime)) = err {
      #expect(bytes == UInt64(initialBytes))
    } else {
      Issue.record(
        "Expected post-header .resumeFailed(bytesReceived: \(initialBytes), .exhausted), got \(String(describing: err))"
      )
    }
  }

  @Test(arguments: [false, true])
  func cancellationDoesNotRecycleOrResume(useHandleCancel: Bool) async throws {
    let clock = TestClock()
    let onErrorCalls = Mutex<Int>(0)
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { _ in }
      return HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "100"],
        body: .stream(stream)
      )
    }
    let (client, holder) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let policy = MockResumePolicy<ReadObjectDetails>(
      onError: { _, e in
        onErrorCalls.withLock { $0 += 1 }
        return .resume(e)
      }
    )
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.resumePolicy = policy
        $0.checksums = .off
      },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let readTask = Task { try await readAll(handle) }
    await clock.sleeperWaiting()
    if useHandleCancel {
      handle.cancel()
    } else {
      readTask.cancel()
    }

    await #expect(throws: CancellationError.self) {
      _ = try await readTask.value
    }
    #expect(holder.currentGeneration == 0)
    #expect(onErrorCalls.withLock { $0 } == 0)
  }

  @Test func zeroByteReadEnforcesHandshakeAttemptTimeoutAndSkipsStallDetector() async throws {
    let clock = RecordingClock()
    let mock = TimeoutTestHTTPMock { idx, _, _, _ in
      if idx == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      return HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "0"],
        body: .bytes(ByteBuffer())
      )
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(7), mock: mock)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(prefix: 0)
    }
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: options,
      attemptTimeout: .seconds(7),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let data = try await readAll(handle)
    #expect(data.isEmpty)
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.map(\.timeout) == [.seconds(7), .seconds(7)])
    #expect(clock.sleepDurations.withLock { $0 }.isEmpty)
  }

  @Test func multiChunkDownloadReusesSingleWatchdogSleep() async throws {
    let clock = RecordingClock()
    let chunks = (0..<10).map { _ in Data("0123456789".utf8) }
    let fullPayload = chunks.reduce(into: Data()) { $0.append($1) }
    let crc = crc32cBase64String(for: fullPayload)

    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        for c in chunks {
          continuation.yield(ByteBuffer(data: c))
        }
        continuation.finish()
      }
      return HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(fullPayload.count)",
          "x-goog-hash": "crc32c=\(crc)",
        ],
        body: .stream(stream)
      )
    }

    let (client, holder) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let received = try await readAll(handle)
    #expect(received == fullPayload)
    #expect(holder.currentGeneration == 0)
    #expect(clock.sleepDurations.withLock { $0 }.count <= 1)
  }

  @Test func realWithTimeLimitClampsReadTimeoutsAndAttributesExpiryWithoutRecycling() async throws {
    // Subcase 1: Handshake clamping & expiry with real StorageResumePolicy.defaultPolicy.withTimeLimit.
    let clock1 = TestClock()
    let mock1 = TimeoutTestHTTPMock { _, _, _, _ in
      clock1.advance(by: .seconds(4))
      throw HTTPClientError.deadlineExceeded
    }
    let (client1, holder1) = try makeTimeoutTestClient(
      clock: clock1, attemptTimeout: .seconds(15), mock: mock1)
    let handle1 = client1.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy
          .withTimeLimit(.seconds(4))
      },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
    )

    let err1 = await expectError(ReadObjectError.self) { try await readAll(handle1) }
    #expect(mock1.attempts.map(\.timeout) == [.seconds(4)])
    #expect(holder1.currentGeneration == 0)
    if case .requestError(.exhausted(.elapsedTime(_, .io(let inner)))) = err1 {
      #expect((inner as? HTTPClientError) == .deadlineExceeded)
    } else {
      Issue.record("Expected pre-body .exhausted(.elapsedTime), got \(String(describing: err1))")
    }

    // Subcase 2: Mid-stream clamping & expiry with real withTimeLimit.
    let clock2 = RecordingClock()
    let secondPullStarted = WaitSignal()
    let mock2 = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "100"],
        body: .stream(
          YieldThenHangStream(firstChunk: ByteBuffer(string: "hello")) {
            secondPullStarted.fire()
          })
      )
    }
    let (client2, holder2) = try makeTimeoutTestClient(
      clock: clock2, attemptTimeout: .seconds(15), mock: mock2)
    let handle2 = client2.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy
          .withTimeLimit(.seconds(4))
      },
      attemptTimeout: .seconds(15),
      stallConfig: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
    )

    let firstChunkReceived = WaitSignal()
    let readTask = Task {
      for try await _ in handle2.body {
        firstChunkReceived.fire()
      }
    }
    await firstChunkReceived.wait()
    await secondPullStarted.wait()
    await clock2.sleeperWaiting()
    #expect(clock2.sleepDurations.withLock { $0 } == [.seconds(4)])
    clock2.advance(by: .seconds(4))

    let err2 = await expectError(ReadObjectError.self) { try await readTask.value }
    #expect(holder2.currentGeneration == 0)
    if case .resumeFailed(let bytes, .exhausted(.elapsedTime)) = err2 {
      #expect(bytes == 5)
    } else {
      Issue.record(
        "Expected post-header .resumeFailed(bytesReceived: 5, .exhausted), got \(String(describing: err2))"
      )
    }
  }

  struct PublicAttemptPrecedenceCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let clientAttemptTimeout: Duration?
    let readAttemptTimeout: Duration?
    let optionAttemptTimeout: Duration?
    let optionStallTimeout: TransferStallTimeout?
    let expectedTimeout: Duration
  }

  @Test(arguments: [
    PublicAttemptPrecedenceCase(
      testDescription: "per-request attemptTimeout overrides readObject and client options",
      clientAttemptTimeout: .seconds(15),
      readAttemptTimeout: .seconds(9),
      optionAttemptTimeout: .seconds(4),
      optionStallTimeout: nil,
      expectedTimeout: .seconds(4)
    ),
    PublicAttemptPrecedenceCase(
      testDescription: "readObject attemptTimeout overrides client options",
      clientAttemptTimeout: .seconds(15),
      readAttemptTimeout: .seconds(9),
      optionAttemptTimeout: nil,
      optionStallTimeout: nil,
      expectedTimeout: .seconds(9)
    ),
    PublicAttemptPrecedenceCase(
      testDescription: "client attemptTimeout used when readObject and per-request are nil",
      clientAttemptTimeout: .seconds(11),
      readAttemptTimeout: nil,
      optionAttemptTimeout: nil,
      optionStallTimeout: nil,
      expectedTimeout: .seconds(11)
    ),
    PublicAttemptPrecedenceCase(
      testDescription: "nil attemptTimeout falls back to enabled stallTimeout.timeout",
      clientAttemptTimeout: nil,
      readAttemptTimeout: nil,
      optionAttemptTimeout: nil,
      optionStallTimeout: TransferStallTimeout(
        minimumRateBytesPerSecond: 1024, timeout: .seconds(33)),
      expectedTimeout: .seconds(33)
    ),
    PublicAttemptPrecedenceCase(
      testDescription: "nil attemptTimeout with disabled stallTimeout uses unboundedExecuteTimeout",
      clientAttemptTimeout: nil,
      readAttemptTimeout: nil,
      optionAttemptTimeout: nil,
      optionStallTimeout: .disabled,
      expectedTimeout: unboundedExecuteTimeout
    ),
  ])
  func publicReadObjectAttemptTimeoutPrecedence(_ testCase: PublicAttemptPrecedenceCase)
    async throws
  {
    let clock = TestClock()
    let payload = Data("ok".utf8)
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let holder = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clock, makeClient: { mock.makeManagedClient() })
    let clientOptions = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
        $0.attemptTimeout = testCase.clientAttemptTimeout
        $0.backoffPolicy = ZeroBackoffPolicy()
      }
      $0.readObject = ReadObjectOptions().with {
        $0.attemptTimeout = testCase.readAttemptTimeout
      }
    }
    let client = try StorageClient(clientOptions, mock: holder, clock: clock, environment: [:])
    let options = ReadObjectOptions().with {
      $0.attemptTimeout = testCase.optionAttemptTimeout
      $0.stallTimeout = testCase.optionStallTimeout
    }

    let data = try await readAll(client.readObject(from: "bucket", object: "obj", options: options))
    #expect(data == payload)
    #expect(mock.attempts.map(\.timeout) == [testCase.expectedTimeout])
  }

  @Test func publicReadObjectStallTimeoutPrecedenceAndDisabledOptOut() async throws {
    // Part A: per-request stallTimeout overrides clientOptions.readObject.stallTimeout.
    let clockA = RecordingClock()
    let mockA = TimeoutTestHTTPMock { _, _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { _ in }
      return HTTPClientResponse(
        status: .ok, headers: ["Content-Length": "100"], body: .stream(stream))
    }
    let holderA = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clockA, makeClient: { mockA.makeManagedClient() })
    let clientOptionsA = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
        $0.backoffPolicy = ZeroBackoffPolicy()
      }
      $0.readObject = ReadObjectOptions().with {
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(20))
      }
    }
    let clientA = try StorageClient(clientOptionsA, mock: holderA, clock: clockA, environment: [:])
    let handleA = clientA.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.resumePolicy = NeverResume()
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(6))
      }
    )

    let taskA = Task { try await readAll(handleA) }
    await clockA.sleeperWaiting()
    #expect(clockA.sleepDurations.withLock { $0 } == [.seconds(6)])
    clockA.advance(by: .seconds(6))
    let errA = await expectError(ReadObjectError.self) { try await taskA.value }
    if case .resumeFailed(_, .io(let inner)) = errA {
      #expect((inner as? TransferStalledError)?.stallTimeout == .seconds(6))
    } else {
      Issue.record("Expected 6s stall error, got \(String(describing: errA))")
    }

    // Part B: clientOptions.readObject.stallTimeout inherited when per-request is nil.
    let clockB = RecordingClock()
    let mockB = TimeoutTestHTTPMock { _, _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { _ in }
      return HTTPClientResponse(
        status: .ok, headers: ["Content-Length": "100"], body: .stream(stream))
    }
    let holderB = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: clockB, makeClient: { mockB.makeManagedClient() })
    let clientOptionsB = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
        $0.backoffPolicy = ZeroBackoffPolicy()
      }
      $0.readObject = ReadObjectOptions().with {
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(7))
      }
    }
    let clientB = try StorageClient(clientOptionsB, mock: holderB, clock: clockB, environment: [:])
    let handleB = clientB.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with {
        $0.checksums = .off
        $0.resumePolicy = NeverResume()
      }
    )

    let taskB = Task { try await readAll(handleB) }
    await clockB.sleeperWaiting()
    #expect(clockB.sleepDurations.withLock { $0 } == [.seconds(7)])
    clockB.advance(by: .seconds(7))
    let errB = await expectError(ReadObjectError.self) { try await taskB.value }
    if case .resumeFailed(_, .io(let inner)) = errB {
      #expect((inner as? TransferStalledError)?.stallTimeout == .seconds(7))
    } else {
      Issue.record("Expected 7s stall error, got \(String(describing: errB))")
    }

    // Part C: TransferStallTimeout.disabled overrides clientOptions.readObject.stallTimeout.
    let clockC = RecordingClock()
    let steppedClockC = SteppedNowClock()
    let slowPayload = Data("0123456789".utf8)
    let seqC = SteppedPullSequence(
      steps: [.init(advanceBy: .seconds(60), data: slowPayload)], clock: steppedClockC)
    let mockC = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(slowPayload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: slowPayload))",
        ],
        body: .stream(seqC)
      )
    }
    let holderC = StorageHTTPClientHolder(
      recycleCooldown: .zero, clock: steppedClockC, makeClient: { mockC.makeManagedClient() })
    let clientOptionsC = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = "http://mock-storage.local"
        $0.credentials = try! Credentials(configuration: .anonymous)
      }
      $0.readObject = ReadObjectOptions().with {
        $0.stallTimeout = TransferStallTimeout(
          minimumRateBytesPerSecond: 1000, timeout: .seconds(5))
      }
    }
    let clientC = try StorageClient(
      clientOptionsC, mock: holderC, clock: steppedClockC, environment: [:])
    let dataC = try await readAll(
      clientC.readObject(
        from: "bucket",
        object: "obj",
        options: ReadObjectOptions().with { $0.stallTimeout = .disabled }
      ))
    #expect(dataC == slowPayload)
    #expect(holderC.currentGeneration == 0)
    #expect(clockC.sleepDurations.withLock { $0 }.isEmpty)
  }
}

private struct YieldThenHangStream: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  let firstChunk: ByteBuffer
  let onNextPull: @Sendable () -> Void

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(firstChunk: firstChunk, onNextPull: onNextPull)
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    var firstChunk: ByteBuffer?
    let onNextPull: @Sendable () -> Void

    mutating func next() async throws -> ByteBuffer? {
      if let chunk = firstChunk {
        firstChunk = nil
        return chunk
      }
      onNextPull()
      try await Task.sleep(for: .seconds(3600))
      return nil
    }
  }
}
