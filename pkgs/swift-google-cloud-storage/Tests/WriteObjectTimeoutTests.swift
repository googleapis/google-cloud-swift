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
  private let handler: Handler

  init(handler: @escaping Handler) {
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
    if let body = request.body {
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
          timeout: timeout
        )
      )
      return current
    }
    return try await handler(idx, clientID, request, timeout)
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
}
