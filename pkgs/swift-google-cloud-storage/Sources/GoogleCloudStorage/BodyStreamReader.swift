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
/// cancel stalled pulls. See `doc/design/storage_timeouts_spec.md` (Section 5.1) for details.
final class BodyStreamReader: Sendable {
  private typealias DemandCont = CheckedContinuation<Void, any Error>
  private typealias PullCont = CheckedContinuation<NIOCore.ByteBuffer?, any Error>

  private struct State: Sendable {
    var hasDemand = false
    var isCancelled = false
    var isClosed = false
    var demandCont: DemandCont?
    var pullCont: PullCont?
    var readerTask: Task<Void, Never>?
  }

  private let state = Mutex(State())

  init(body: _HTTPResponseBody) {
    let task = Task { [weak self] in
      var iterator = body.makeAsyncIterator()
      while true {
        do {
          try await withCheckedThrowingContinuation { (cont: DemandCont) in
            guard let r = self else { return cont.resume(throwing: CancellationError()) }
            let result: Result<Void, any Error>? = r.state.withLock { s in
              if s.isCancelled { return .failure(CancellationError()) }
              if s.hasDemand { s.hasDemand = false; return .success(()) }
              s.demandCont = cont
              return nil
            }
            if let result { cont.resume(with: result) }
          }
        } catch { return }
        do {
          let chunk = try await iterator.next()
          guard let reader = self else { return }
          reader.completeStep(.success(chunk))
          if chunk == nil { return }
        } catch {
          self?.completeStep(.failure(error))
          return
        }
      }
    }
    self.state.withLock { $0.readerTask = task }
  }

  deinit { cancel() }

  private func completeStep(_ result: Result<NIOCore.ByteBuffer?, any Error>) {
    let pull = state.withLock { s -> PullCont? in
      if case .success(.some) = result {} else { s.isClosed = true }
      defer { s.pullCont = nil }
      return s.pullCont
    }
    pull?.resume(with: result)
  }

  /// Pulls the next `ByteBuffer` chunk on demand, or `nil` at EOF.
  func pullOne() async throws -> NIOCore.ByteBuffer? {
    if Task.isCancelled { cancel(); throw CancellationError() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: PullCont) in
        enum Action { case fail(any Error), eof, signal(DemandCont?) }
        let action = state.withLock { s -> Action in
          if s.isCancelled { return .fail(CancellationError()) }
          if s.isClosed { return .eof }
          precondition(s.pullCont == nil, "Concurrent pullOne() not supported")
          s.pullCont = cont
          if let demand = s.demandCont {
            s.demandCont = nil
            return .signal(demand)
          }
          s.hasDemand = true
          return .signal(nil)
        }
        switch action {
        case .fail(let err): cont.resume(throwing: err)
        case .eof: cont.resume(returning: nil)
        case .signal(let d): d?.resume()
        }
      }
    } onCancel: {
      self.cancel()
    }
  }

  /// Cancels the stream reader immediately, waking any waiters with `CancellationError`.
  func cancel() {
    let (task, demand, pull) = state.withLock { s -> (Task<Void, Never>?, DemandCont?, PullCont?) in
      s.isCancelled = true
      s.isClosed = true
      defer { s.readerTask = nil; s.demandCont = nil; s.pullCont = nil }
      return (s.readerTask, s.demandCont, s.pullCont)
    }
    task?.cancel()
    demand?.resume(throwing: CancellationError())
    pull?.resume(throwing: CancellationError())
  }
}
