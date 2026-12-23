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

/// Demand-driven, single-reader wrapper around `_HTTPResponseBody` used by `ReadObjectCoordinator`.
///
/// Owns a long-lived reader `Task` capturing `[weak self]` that pulls at most one `ByteBuffer`
/// per `pullOne()` call (preserving HTTP/2 backpressure) so the coordinator can use `Mutex` and
/// cancel stalled pulls. See `doc/design/storage_timeouts_spec.md` ("Stall Detection Cases").
///
/// The reader `Task` and external callers (`pullOne()` / `cancel()`) coordinate through
/// `state` (`Mutex<State>`) using two continuations as a single-item rendezvous:
/// 1. When idle, the reader `Task` suspends on a `DemandContinuation` until `pullOne()` signals
///    `.pull` (via `demandContinuation`, or `hasDemand` if the pull arrives first) or `cancel()`
///    signals `.stop`.
/// 2. `pullOne()` suspends on a `PullContinuation` stored in `pullContinuation` until the reader
///    `Task` receives the next chunk or error from `iterator.next()` and delivers it via
///    `completeStep(_:)`, or until `cancel()` resumes it with `CancellationError`.
final class BodyStreamReader: Sendable {
  /// Wake-up signal delivered to the internal reader `Task` when waiting for demand.
  private enum DemandSignal: Sendable {
    /// Pull at most one chunk from the underlying response body iterator.
    case pull
    /// Stop the reader `Task` immediately due to cancellation or deallocation.
    case stop
  }

  /// Non-throwing continuation suspended by the reader `Task` while waiting for `pullOne()`
  /// demand or cancellation.
  private typealias DemandContinuation = CheckedContinuation<DemandSignal, Never>

  /// Throwing continuation suspended by `pullOne()` while waiting for the next `ByteBuffer?`
  /// chunk, EOF (`nil`), stream error, or cancellation from the reader `Task`.
  private typealias PullContinuation = CheckedContinuation<NIOCore.ByteBuffer?, any Error>

  private struct State: Sendable {
    var hasDemand = false
    var isCancelled = false
    var isClosed = false
    var demandContinuation: DemandContinuation?
    var pullContinuation: PullContinuation?
    var readerTask: Task<Void, Never>?
  }

  private let state = Mutex(State())

  init(body: _HTTPResponseBody) {
    let reader: @Sendable () -> BodyStreamReader? = { [weak self] in self }
    let task = Task {
      await Self.runReaderLoop(body: body, reader: reader)
    }
    self.state.withLock { state in state.readerTask = task }
  }

  deinit {
    cancel()
  }

  /// Pulls the next `ByteBuffer` chunk on demand, or `nil` at EOF.
  func pullOne() async throws -> NIOCore.ByteBuffer? {
    if Task.isCancelled {
      cancel()
      throw CancellationError()
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: PullContinuation) in
        registerPull(continuation)
      }
    } onCancel: {
      self.cancel()
    }
  }

  /// Cancels the stream reader immediately, stopping the reader `Task` and waking any waiting
  /// `pullOne()` caller with `CancellationError`.
  func cancel() {
    let (task, demand, pull): (Task<Void, Never>?, DemandContinuation?, PullContinuation?) =
      state.withLock { state in
        state.isCancelled = true
        state.isClosed = true
        defer {
          state.readerTask = nil
          state.demandContinuation = nil
          state.pullContinuation = nil
        }
        return (state.readerTask, state.demandContinuation, state.pullContinuation)
      }
    task?.cancel()
    demand?.resume(returning: .stop)
    pull?.resume(throwing: CancellationError())
  }

  /// Runs the demand-driven read loop for `body`.
  ///
  /// Declared `static` with a weak-lookup closure so the long-lived reader `Task` never holds a
  /// strong reference to `BodyStreamReader` across `await` suspension points.
  private static func runReaderLoop(
    body: _HTTPResponseBody,
    reader: @Sendable () -> BodyStreamReader?
  ) async {
    var iterator = body.makeAsyncIterator()
    while true {
      let signal = await withCheckedContinuation { (continuation: DemandContinuation) in
        guard let current = reader() else {
          continuation.resume(returning: .stop)
          return
        }
        current.registerDemand(continuation)
      }
      guard signal == .pull else {
        return
      }
      do {
        let chunk = try await iterator.next()
        guard let current = reader() else {
          return
        }
        current.completeStep(.success(chunk))
        if chunk == nil {
          return
        }
      } catch {
        reader()?.completeStep(.failure(error))
        return
      }
    }
  }

  /// Registers the reader `Task`'s demand waiter, or immediately resumes it if demand or
  /// cancellation has already occurred.
  private func registerDemand(_ continuation: DemandContinuation) {
    let signal: DemandSignal? = state.withLock { state in
      if state.isCancelled {
        return .stop
      }
      if state.hasDemand {
        state.hasDemand = false
        return .pull
      }
      state.demandContinuation = continuation
      return nil
    }
    if let signal {
      continuation.resume(returning: signal)
    }
  }

  /// Registers a `pullOne()` waiter and wakes any waiting reader `Task` with `.pull`.
  private func registerPull(_ continuation: PullContinuation) {
    enum Action {
      case fail(any Error)
      case eof
      case signal(DemandContinuation?)
    }
    let action: Action = state.withLock { state in
      if state.isCancelled {
        return .fail(CancellationError())
      }
      if state.isClosed {
        return .eof
      }
      precondition(state.pullContinuation == nil, "Concurrent pullOne() not supported")
      state.pullContinuation = continuation
      if let demand = state.demandContinuation {
        state.demandContinuation = nil
        return .signal(demand)
      }
      state.hasDemand = true
      return .signal(nil)
    }
    switch action {
    case .fail(let error):
      continuation.resume(throwing: error)
    case .eof:
      continuation.resume(returning: nil)
    case .signal(let demand):
      demand?.resume(returning: .pull)
    }
  }

  private func completeStep(_ result: Result<NIOCore.ByteBuffer?, any Error>) {
    let pull: PullContinuation? = state.withLock { state in
      switch result {
      case .success(.some):
        break
      case .success(.none), .failure:
        state.isClosed = true
      }
      defer {
        state.pullContinuation = nil
      }
      return state.pullContinuation
    }
    pull?.resume(with: result)
  }
}
