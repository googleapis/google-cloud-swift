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
import Synchronization
import Testing

private struct BodyStreamTestError: Error, Sendable, Equatable {}

private final class TestSignal: Sendable {
  private struct State: Sendable {
    var fired = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  func fire() {
    let toResume: [CheckedContinuation<Void, Never>] = state.withLock { state in
      guard !state.fired else { return [] }
      state.fired = true
      let copy = state.waiters
      state.waiters.removeAll(keepingCapacity: false)
      return copy
    }
    for waiter in toResume {
      waiter.resume()
    }
  }

  func wait() async {
    if state.withLock({ state in state.fired }) {
      return
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let alreadyFired: Bool = state.withLock { state in
        if state.fired {
          return true
        }
        state.waiters.append(continuation)
        return false
      }
      if alreadyFired {
        continuation.resume()
      }
    }
  }
}

private final class PullCounter: Sendable {
  private let count = Mutex<Int>(0)

  func increment() {
    count.withLock { count in count += 1 }
  }

  var value: Int {
    count.withLock { count in count }
  }
}

private struct DemandCountingSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  let chunks: [ByteBuffer]
  let counter: PullCounter

  struct AsyncIterator: AsyncIteratorProtocol {
    let chunks: [ByteBuffer]
    let counter: PullCounter
    var index = 0

    mutating func next() async throws -> ByteBuffer? {
      counter.increment()
      guard index < chunks.count else {
        return nil
      }
      let chunk = chunks[index]
      index += 1
      return chunk
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(chunks: chunks, counter: counter)
  }
}

private struct SignalingBlockingSequence: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  let pullEntered: TestSignal
  let terminated: TestSignal

  struct AsyncIterator: AsyncIteratorProtocol {
    let pullEntered: TestSignal
    let terminated: TestSignal

    mutating func next() async throws -> ByteBuffer? {
      pullEntered.fire()
      let terminated = self.terminated
      let contSlot = Mutex<CheckedContinuation<Void, any Error>?>(nil)
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          if Task.isCancelled {
            terminated.fire()
            continuation.resume(throwing: CancellationError())
          } else {
            contSlot.withLock { slot in slot = continuation }
          }
        }
      } onCancel: {
        let cont: CheckedContinuation<Void, any Error>? = contSlot.withLock { slot in
          defer { slot = nil }
          return slot
        }
        terminated.fire()
        cont?.resume(throwing: CancellationError())
      }
      return nil
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(pullEntered: pullEntered, terminated: terminated)
  }
}

@Suite struct BodyStreamReaderTests {
  @Test func strictlyDemandDrivenPullDoesNotReadAhead() async throws {
    let counter = PullCounter()
    let sequence = DemandCountingSequence(
      chunks: [
        ByteBuffer(string: "chunk-0"),
        ByteBuffer(string: "chunk-1"),
        ByteBuffer(string: "chunk-2"),
      ],
      counter: counter
    )
    let reader = BodyStreamReader(body: _HTTPResponseBody(.stream(sequence)))

    // Before first pullOne(), no underlying iterator.next() call has occurred.
    await Task.yield()
    #expect(counter.value == 0)

    let first = try await reader.pullOne()
    #expect(first.map { String(buffer: $0) } == "chunk-0")
    await Task.yield()
    #expect(counter.value == 1)

    let second = try await reader.pullOne()
    #expect(second.map { String(buffer: $0) } == "chunk-1")
    await Task.yield()
    #expect(counter.value == 2)

    let third = try await reader.pullOne()
    #expect(third.map { String(buffer: $0) } == "chunk-2")
    await Task.yield()
    #expect(counter.value == 3)

    let eof = try await reader.pullOne()
    #expect(eof == nil)
    #expect(counter.value == 4)

    // Subsequent pulls after EOF return nil without re-invoking the underlying iterator.
    let afterEOF = try await reader.pullOne()
    #expect(afterEOF == nil)
    #expect(counter.value == 4)
  }

  @Test func propagatesChunksEOFAndErrors() async throws {
    // Empty stream -> immediate EOF.
    let emptyStream = AsyncThrowingStream<ByteBuffer, any Error> { $0.finish() }
    let emptyReader = BodyStreamReader(body: _HTTPResponseBody(.stream(emptyStream)))
    #expect(try await emptyReader.pullOne() == nil)

    // Chunks followed by error -> yields chunks then throws error, then closes.
    let failingStream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
      continuation.yield(ByteBuffer(string: "ok"))
      continuation.finish(throwing: BodyStreamTestError())
    }
    let failingReader = BodyStreamReader(body: _HTTPResponseBody(.stream(failingStream)))
    let chunk = try await failingReader.pullOne()
    #expect(chunk.map { String(buffer: $0) } == "ok")

    await #expect(throws: BodyStreamTestError.self) {
      _ = try await failingReader.pullOne()
    }
    #expect(try await failingReader.pullOne() == nil)
  }

  @Test func explicitCancelWakesPullerAndTerminatesUnderlyingStream() async throws {
    let pullEntered = TestSignal()
    let terminated = TestSignal()
    let sequence = SignalingBlockingSequence(pullEntered: pullEntered, terminated: terminated)
    let reader = BodyStreamReader(body: _HTTPResponseBody(.stream(sequence)))
    let pullTask = Task {
      try await reader.pullOne()
    }

    await pullEntered.wait()
    reader.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await pullTask.value
    }
    await terminated.wait()

    // Pull after cancel throws CancellationError immediately.
    await #expect(throws: CancellationError.self) {
      _ = try await reader.pullOne()
    }
  }

  @Test func taskCancellationCancelsReaderAndUnderlyingStream() async throws {
    let pullEntered = TestSignal()
    let terminated = TestSignal()
    let sequence = SignalingBlockingSequence(pullEntered: pullEntered, terminated: terminated)
    let reader = BodyStreamReader(body: _HTTPResponseBody(.stream(sequence)))

    let pullTask = Task {
      try await reader.pullOne()
    }

    await pullEntered.wait()
    pullTask.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await pullTask.value
    }
    await terminated.wait()
  }

  @Test func prePullCancelWithScopedStreamCompletesCleanly() async throws {
    let terminated = TestSignal()

    @Sendable
    func createAndCancelBeforePull() async throws {
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        continuation.onTermination = { _ in
          terminated.fire()
        }
      }
      let reader = BodyStreamReader(body: _HTTPResponseBody(.stream(stream)))
      reader.cancel()
      await #expect(throws: CancellationError.self) {
        _ = try await reader.pullOne()
      }
    }

    try await createAndCancelBeforePull()
    await terminated.wait()
  }

  @Test func deinitCancelsReaderTaskWithNoRetainCycle() async throws {
    let terminatedUnread = TestSignal()
    let terminatedAfterPull = TestSignal()

    @Sendable
    func createAndDropUnread() -> BodyStreamReader? {
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        continuation.onTermination = { _ in
          terminatedUnread.fire()
        }
      }
      weak var weakRef: BodyStreamReader?
      do {
        let reader = BodyStreamReader(body: _HTTPResponseBody(.stream(stream)))
        weakRef = reader
      }
      return weakRef
    }

    #expect(createAndDropUnread() == nil)
    await terminatedUnread.wait()

    @Sendable
    func pullOneChunkAndDrop() async throws -> Bool {
      let stream = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
        continuation.onTermination = { _ in
          terminatedAfterPull.fire()
        }
        continuation.yield(ByteBuffer(string: "first"))
      }
      weak var weakRef: BodyStreamReader?
      do {
        let reader = BodyStreamReader(body: _HTTPResponseBody(.stream(stream)))
        weakRef = reader
        let chunk = try await reader.pullOne()
        #expect(chunk.map { String(buffer: $0) } == "first")
      }
      return weakRef == nil
    }

    let deallocated = try await pullOneChunkAndDrop()
    #expect(deallocated)
    await terminatedAfterPull.wait()
  }
}
