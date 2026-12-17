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
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import NIOCore
import NIOHTTP1
import Synchronization
import Testing

private struct HolderStreamError: Error, Sendable, Equatable {}

private struct HolderExecuteError: Error, Sendable, Equatable {}

private actor HolderStreamGate {
  private var continuations: [CheckedContinuation<Void, Never>] = []
  private var isReleased = false

  func wait() async {
    if isReleased {
      return
    }
    await withCheckedContinuation { continuation in
      if isReleased {
        continuation.resume()
      } else {
        continuations.append(continuation)
      }
    }
  }

  func release() {
    isReleased = true
    let pending = continuations
    continuations.removeAll(keepingCapacity: false)
    for continuation in pending {
      continuation.resume()
    }
  }
}

private final class MockInnerClient: _HTTPClientProtocol, Sendable {
  let id: Int
  let handler: @Sendable (Int, HTTPClientRequest, Duration) async throws -> HTTPClientResponse

  init(
    id: Int,
    handler:
      @escaping @Sendable (Int, HTTPClientRequest, Duration) async throws -> HTTPClientResponse
  ) {
    self.id = id
    self.handler = handler
  }

  @concurrent
  func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
    try await handler(id, request, timeout)
  }
}

private final class ClientFactoryRecorder: Sendable {
  private struct State: Sendable {
    var nextID: Int = 0
    var createdIDs: [Int] = []
    var shutdownIDs: [Int] = []
    var executedByID: [Int: Int] = [:]
  }

  private let state = Mutex(State())
  private let handler:
    @Sendable (Int, HTTPClientRequest, Duration) async throws -> HTTPClientResponse

  init(
    handler:
      @escaping @Sendable (Int, HTTPClientRequest, Duration) async throws -> HTTPClientResponse = {
        id, _, _ in
        HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "client-\(id)")))
      }
  ) {
    self.handler = handler
  }

  var createdIDs: [Int] { state.withLock { $0.createdIDs } }
  var shutdownIDs: [Int] { state.withLock { $0.shutdownIDs } }
  var executedByID: [Int: Int] { state.withLock { $0.executedByID } }

  func makeManagedClient() -> ManagedHTTPClient {
    let id = state.withLock { state in
      let id = state.nextID
      state.nextID += 1
      state.createdIDs.append(id)
      return id
    }
    let recorder = self
    let inner = MockInnerClient(id: id) { clientID, request, timeout in
      recorder.state.withLock { $0.executedByID[clientID, default: 0] += 1 }
      return try await recorder.handler(clientID, request, timeout)
    }
    return ManagedHTTPClient(
      client: inner,
      onShutdown: {
        recorder.state.withLock { $0.shutdownIDs.append(id) }
      }
    )
  }
}

@Suite struct StorageHTTPClientHolderTests {
  @Test func generationDeduplicatesConcurrentStallsAndIgnoresStaleGeneration() async throws {
    let inFlight = Mutex(0)
    let bothStarted = HolderStreamGate()
    let proceedGate = HolderStreamGate()
    let factory = ClientFactoryRecorder { id, _, _ in
      let count = inFlight.withLock { n -> Int in
        n += 1
        return n
      }
      if count == 2 {
        await bothStarted.release()
      }
      await proceedGate.wait()
      return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "client-\(id)")))
    }
    let clock = TestClock()
    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: clock,
      makeClient: { factory.makeManagedClient() }
    )

    #expect(holder.currentGeneration == 0)
    #expect(factory.createdIDs == [0])

    let reporterA = AttemptConnectionReporter()
    let reporterB = AttemptConnectionReporter()

    // Execute two truly concurrent requests while generation == 0.
    async let responseAFuture = StorageAttemptContext.$current.withValue(reporterA) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/a"),
        timeout: .seconds(5)
      )
    }
    async let responseBFuture = StorageAttemptContext.$current.withValue(reporterB) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/b"),
        timeout: .seconds(5)
      )
    }
    await bothStarted.wait()
    await proceedGate.release()
    let (responseA, responseB) = try await (responseAFuture, responseBFuture)
    for try await _ in responseA.body {}
    for try await _ in responseB.body {}

    // Advance well past cooldown so only generation matching limits deduplication.
    clock.advance(by: .seconds(30))

    // Concurrent stalls from the same generation 0 must recycle only once (0 -> 1).
    await withTaskGroup(of: Void.self) { group in
      group.addTask { reporterA.reportStall() }
      group.addTask { reporterB.reportStall() }
    }
    #expect(holder.currentGeneration == 1)
    #expect(factory.createdIDs == [0, 1])
    #expect(factory.shutdownIDs == [0])

    // Explicit stale recycleIfCurrent(generation: 0) is also a no-op.
    holder.recycleIfCurrent(generation: 0)
    #expect(holder.currentGeneration == 1)
    #expect(factory.createdIDs == [0, 1])
  }

  @Test func recycleCooldownSuppressesRapidRecyclesUntilElapsed() async throws {
    let factory = ClientFactoryRecorder()
    let clock = TestClock()
    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: clock,
      makeClient: { factory.makeManagedClient() }
    )

    // Initial recycle at t = 0 succeeds (generation 0 -> 1).
    let reporter0 = AttemptConnectionReporter()
    let resp0 = try await StorageAttemptContext.$current.withValue(reporter0) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/0"),
        timeout: .seconds(5)
      )
    }
    for try await _ in resp0.body {}
    reporter0.reportStall()
    #expect(holder.currentGeneration == 1)
    #expect(factory.createdIDs == [0, 1])

    // At t = 4s (< 5s cooldown), stall on generation 1 is suppressed.
    clock.advance(by: .seconds(4))
    let reporter1 = AttemptConnectionReporter()
    let resp1 = try await StorageAttemptContext.$current.withValue(reporter1) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/1"),
        timeout: .seconds(5)
      )
    }
    for try await _ in resp1.body {}
    reporter1.reportStall()
    #expect(holder.currentGeneration == 1)
    #expect(factory.createdIDs == [0, 1])

    // Advance 1s more (t = 5s == lastRecycledAt + 5s): recycle succeeds (generation 1 -> 2).
    clock.advance(by: .seconds(1))
    let reporter2 = AttemptConnectionReporter()
    let resp2 = try await StorageAttemptContext.$current.withValue(reporter2) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/2"),
        timeout: .seconds(5)
      )
    }
    for try await _ in resp2.body {}
    reporter2.reportStall()
    #expect(holder.currentGeneration == 2)
    #expect(factory.createdIDs == [0, 1, 2])
  }

  @Test func siblingStreamDrainsToEOFBeforeOldClientShutsDown() async throws {
    let gate = HolderStreamGate()
    let factory = ClientFactoryRecorder { id, request, _ in
      if request.url.hasSuffix("/sibling") {
        let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
          Task {
            continuation.yield(ByteBuffer(string: "part1-"))
            await gate.wait()
            continuation.yield(ByteBuffer(string: "part2"))
            continuation.finish()
          }
        }
        return HTTPClientResponse(status: .ok, body: .stream(stream))
      }
      return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "client-\(id)")))
    }

    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory.makeManagedClient() }
    )

    // Open healthy sibling stream on generation 0 (client 0).
    let siblingResponse = try await holder.execute(
      request: HTTPClientRequest(url: "https://example.com/sibling"),
      timeout: .seconds(5)
    )
    var siblingIterator = siblingResponse.body.makeAsyncIterator()
    let firstChunk = try await siblingIterator.next()
    #expect(firstChunk.map { String(buffer: $0) } == "part1-")

    // Another request on generation 0 stalls and triggers slot recycle to generation 1 (client 1).
    let stalledReporter = AttemptConnectionReporter()
    let stalledResponse = try await StorageAttemptContext.$current.withValue(stalledReporter) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/stalled"),
        timeout: .seconds(5)
      )
    }
    for try await _ in stalledResponse.body {}
    stalledReporter.reportStall()

    #expect(holder.currentGeneration == 1)
    #expect(factory.createdIDs == [0, 1])
    // Old client 0 must NOT shut down while sibling stream is still draining.
    #expect(factory.shutdownIDs.isEmpty)

    // New request routes to fresh client 1.
    let freshResponse = try await holder.execute(
      request: HTTPClientRequest(url: "https://example.com/fresh"),
      timeout: .seconds(5)
    )
    var freshBody = ByteBuffer()
    for try await chunk in freshResponse.body {
      var copy = chunk
      freshBody.writeBuffer(&copy)
    }
    #expect(String(buffer: freshBody) == "client-1")
    #expect(factory.shutdownIDs.isEmpty)

    // Allow sibling stream to finish draining to EOF; client 0 shuts down immediately on EOF.
    await gate.release()
    let secondChunk = try await siblingIterator.next()
    #expect(secondChunk.map { String(buffer: $0) } == "part2")
    let eof = try await siblingIterator.next()
    #expect(eof == nil)
    #expect(siblingResponse.status == .ok)
    #expect(factory.shutdownIDs == [0])
  }

  @Test func streamErrorReleasesOldClient() async throws {
    let factory = ClientFactoryRecorder { _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        continuation.yield(ByteBuffer(string: "partial"))
        continuation.finish(throwing: HolderStreamError())
      }
      return HTTPClientResponse(status: .ok, body: .stream(stream))
    }

    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory.makeManagedClient() }
    )

    let reporter = AttemptConnectionReporter()
    let errResponse = try await StorageAttemptContext.$current.withValue(reporter) {
      try await holder.execute(
        request: HTTPClientRequest(url: "https://example.com/err"),
        timeout: .seconds(5)
      )
    }
    var iterator = errResponse.body.makeAsyncIterator()
    let partial = try await iterator.next()
    #expect(partial.map { String(buffer: $0) } == "partial")

    reporter.reportStall()
    #expect(holder.currentGeneration == 1)
    #expect(factory.shutdownIDs.isEmpty)

    await #expect(throws: HolderStreamError.self) {
      _ = try await iterator.next()
    }
    #expect(factory.shutdownIDs == [0])
  }

  @Test func unreadBodyDropReleasesOldClient() async throws {
    let factory = ClientFactoryRecorder { _, _, _ in
      HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "unread")))
    }

    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory.makeManagedClient() }
    )

    @Sendable
    func fetchUnreadAndRecycle() async throws {
      let reporter = AttemptConnectionReporter()
      let response = try await StorageAttemptContext.$current.withValue(reporter) {
        try await holder.execute(
          request: HTTPClientRequest(url: "https://example.com/unread"),
          timeout: .seconds(5)
        )
      }
      reporter.reportStall()
      #expect(response.status == .ok)
      #expect(factory.shutdownIDs.isEmpty)
    }

    try await fetchUnreadAndRecycle()
    #expect(holder.currentGeneration == 1)
    #expect(factory.shutdownIDs == [0])
  }

  @Test func executeErrorWithoutStallPropagatesWithoutRecycling() async throws {
    let shouldFail = Mutex(true)
    let factory = ClientFactoryRecorder { id, _, _ in
      let fail = shouldFail.withLock { flag -> Bool in
        let current = flag
        flag = false
        return current
      }
      if fail {
        throw HolderExecuteError()
      }
      return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "ok-\(id)")))
    }

    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory.makeManagedClient() }
    )

    let reporter = AttemptConnectionReporter()
    await #expect(throws: HolderExecuteError.self) {
      _ = try await StorageAttemptContext.$current.withValue(reporter) {
        try await holder.execute(
          request: HTTPClientRequest(url: "https://example.com/fail"),
          timeout: .seconds(5)
        )
      }
    }
    #expect(holder.currentGeneration == 0)
    #expect(factory.createdIDs == [0])
    #expect(factory.shutdownIDs.isEmpty)

    let recovery = try await holder.execute(
      request: HTTPClientRequest(url: "https://example.com/ok"),
      timeout: .seconds(5)
    )
    var body = ByteBuffer()
    for try await chunk in recovery.body {
      var copy = chunk
      body.writeBuffer(&copy)
    }
    #expect(String(buffer: body) == "ok-0")
    #expect(factory.executedByID == [0: 2])
  }

  @Test func executeErrorWithStallRecyclesAndShutsDownOldClient() async throws {
    let factory = ClientFactoryRecorder { id, _, _ in
      if id == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "ok-\(id)")))
    }

    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory.makeManagedClient() }
    )

    let reporter = AttemptConnectionReporter()
    do {
      _ = try await StorageAttemptContext.$current.withValue(reporter) {
        try await holder.execute(
          request: HTTPClientRequest(url: "https://example.com/timeout"),
          timeout: .seconds(5)
        )
      }
      Issue.record("Expected HTTPClientError.deadlineExceeded")
    } catch let error as HTTPClientError {
      #expect(error == .deadlineExceeded)
      reporter.reportStall()
    }

    #expect(holder.currentGeneration == 1)
    #expect(factory.createdIDs == [0, 1])
    #expect(factory.shutdownIDs == [0])

    let recovery = try await holder.execute(
      request: HTTPClientRequest(url: "https://example.com/retry"),
      timeout: .seconds(5)
    )
    var body = ByteBuffer()
    for try await chunk in recovery.body {
      var copy = chunk
      body.writeBuffer(&copy)
    }
    #expect(String(buffer: body) == "ok-1")
    #expect(factory.executedByID == [0: 1, 1: 1])
  }

  @Test func taskLocalPropagatesThroughRoundRobinHTTPClient() async throws {
    let factory0 = ClientFactoryRecorder()
    let factory1 = ClientFactoryRecorder()
    let holder0 = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory0.makeManagedClient() }
    )
    let holder1 = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory1.makeManagedClient() }
    )
    let pool = RoundRobinHTTPClient(clients: [holder0, holder1])

    // Request 0 routes to holder0.
    let reporter0 = AttemptConnectionReporter()
    let resp0 = try await StorageAttemptContext.$current.withValue(reporter0) {
      try await pool.execute(
        request: HTTPClientRequest(url: "https://example.com/0"),
        timeout: .seconds(5)
      )
    }
    for try await _ in resp0.body {}
    reporter0.reportStall()
    #expect(holder0.currentGeneration == 1)
    #expect(holder1.currentGeneration == 0)

    // Request 1 routes to holder1.
    let reporter1 = AttemptConnectionReporter()
    let resp1 = try await StorageAttemptContext.$current.withValue(reporter1) {
      try await pool.execute(
        request: HTTPClientRequest(url: "https://example.com/1"),
        timeout: .seconds(5)
      )
    }
    for try await _ in resp1.body {}
    reporter1.reportStall()
    #expect(holder0.currentGeneration == 1)
    #expect(holder1.currentGeneration == 1)
  }

  @Test func taskLocalPropagatesThroughP2CHTTPClientAndDrainsBody() async throws {
    let gate = HolderStreamGate()
    let factories = [
      ClientFactoryRecorder { id, request, _ in
        if request.url.hasSuffix("/slow") {
          let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
            Task {
              continuation.yield(ByteBuffer(string: "slow-\(id)-"))
              await gate.wait()
              continuation.yield(ByteBuffer(string: "end"))
              continuation.finish()
            }
          }
          return HTTPClientResponse(status: .ok, body: .stream(stream))
        }
        return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "fast-\(id)")))
      },
      ClientFactoryRecorder { id, request, _ in
        if request.url.hasSuffix("/slow") {
          let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
            Task {
              continuation.yield(ByteBuffer(string: "slow-\(id)-"))
              await gate.wait()
              continuation.yield(ByteBuffer(string: "end"))
              continuation.finish()
            }
          }
          return HTTPClientResponse(status: .ok, body: .stream(stream))
        }
        return HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer(string: "fast-\(id)")))
      },
    ]
    let holders = factories.map { factory in
      StorageHTTPClientHolder(
        recycleCooldown: .seconds(5),
        clock: TestClock(),
        makeClient: { factory.makeManagedClient() }
      )
    }
    let pool = P2CHTTPClient(clients: holders, seed: 42)

    // First request stays open while TrackedResponseBody wraps RetainingResponseBody.
    let reporter0 = AttemptConnectionReporter()
    let slowResponse = try await StorageAttemptContext.$current.withValue(reporter0) {
      try await pool.execute(
        request: HTTPClientRequest(url: "https://example.com/slow"),
        timeout: .seconds(5)
      )
    }
    var slowIterator = slowResponse.body.makeAsyncIterator()
    _ = try await slowIterator.next()
    #expect(pool.inFlightCounts.reduce(0, +) == 1)

    // Stall on slow request recycles whichever holder P2C picked, without shutting down old client yet.
    reporter0.reportStall()
    let recycledCountAfterFirst = holders.filter { $0.currentGeneration == 1 }.count
    #expect(recycledCountAfterFirst == 1)
    #expect(factories.flatMap(\.shutdownIDs).isEmpty)

    // Second request picks the other (idle) holder via P2C and recycles it on stall.
    let reporter1 = AttemptConnectionReporter()
    let fastResponse = try await StorageAttemptContext.$current.withValue(reporter1) {
      try await pool.execute(
        request: HTTPClientRequest(url: "https://example.com/fast"),
        timeout: .seconds(5)
      )
    }
    for try await _ in fastResponse.body {}
    reporter1.reportStall()
    #expect(holders.allSatisfy { $0.currentGeneration == 1 })

    // Draining slowResponse releases both P2C load lease and RetainingResponseBody client retainer.
    await gate.release()
    _ = try await slowIterator.next()
    let eof = try await slowIterator.next()
    #expect(eof == nil)
    #expect(pool.inFlightCounts == [0, 0])
    #expect(factories.allSatisfy { $0.shutdownIDs == [0] })
  }

  @Test func midStreamCancellationReleasesOldClient() async throws {
    let factory = ClientFactoryRecorder { _, _, _ in
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        let producer = Task {
          continuation.yield(ByteBuffer(string: "chunk1"))
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in producer.cancel() }
      }
      return HTTPClientResponse(status: .ok, body: .stream(stream))
    }

    let holder = StorageHTTPClientHolder(
      recycleCooldown: .seconds(5),
      clock: TestClock(),
      makeClient: { factory.makeManagedClient() }
    )

    let firstChunkReceived = HolderStreamGate()
    let releaseAfterRecycle = HolderStreamGate()
    let reporter0 = AttemptConnectionReporter()
    let consumerTask = Task {
      let response = try await StorageAttemptContext.$current.withValue(reporter0) {
        try await holder.execute(
          request: HTTPClientRequest(url: "https://example.com/cancel"),
          timeout: .seconds(5)
        )
      }
      for try await _ in response.body {
        await firstChunkReceived.release()
        await releaseAfterRecycle.wait()
      }
    }

    await firstChunkReceived.wait()
    reporter0.reportStall()
    #expect(holder.currentGeneration == 1)
    // Old client 0 must remain alive while consumer still holds the response iterator.
    #expect(factory.shutdownIDs.isEmpty)

    consumerTask.cancel()
    await releaseAfterRecycle.release()
    _ = await consumerTask.result
    #expect(factory.shutdownIDs == [0])
  }

  @Test func liveManagedHTTPClientShutsDownOnRecycleDeinit() async throws {
    let gates = [HolderStreamGate(), HolderStreamGate()]
    let nextID = Mutex(0)

    func runCycle() async {
      let holder = StorageHTTPClientHolder(
        recycleCooldown: .seconds(5),
        clock: TestClock(),
        makeClient: {
          let idx = nextID.withLock { i in
            let current = i
            i += 1
            return current
          }
          let gate = gates[idx]
          return ManagedHTTPClient(
            onShutdown: {
              Task { await gate.release() }
            }
          )
        }
      )
      holder.recycleIfCurrent(generation: 0)
      await gates[0].wait()
    }

    await runCycle()
    await gates[1].wait()
  }
}
