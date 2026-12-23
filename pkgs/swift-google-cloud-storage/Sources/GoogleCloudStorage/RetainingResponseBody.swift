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
import struct NIOCore.ByteBuffer
import Synchronization

/// Wraps an `HTTPClientResponse.Body` stream to retain its ``ManagedHTTPClient`` until the
/// stream finishes or fails.
///
/// When a ``StorageHTTPClientHolder`` slot recycles after a stall, `RetainingResponseBody` keeps
/// the prior ``ManagedHTTPClient`` generation alive so healthy sibling streams finish draining before
/// `ManagedHTTPClient.deinit` shuts the old client down. Holding the client inside a shared
/// reference box lets ``AsyncIterator/next()`` release it deterministically on EOF or error even if
/// the caller has not yet dropped `HTTPClientResponse` (and ARC releases it if the body is dropped
/// unread or cancelled mid-stream). See `doc/design/storage_timeouts_design.md` ("Recycling Sticky
/// Connections") and `doc/design/storage_timeouts_spec.md` ("Connection Recycling Cases").
struct RetainingResponseBody: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  fileprivate final class Retainer: Sendable {
    private let client: Mutex<ManagedHTTPClient?>

    init(_ client: ManagedHTTPClient) { self.client = Mutex(client) }

    func release() {
      let released = client.withLock { slot -> ManagedHTTPClient? in
        let current = slot
        slot = nil
        return current
      }
      _ = released
    }
  }

  private let body: HTTPClientResponse.Body
  private let retainer: Retainer

  init(body: HTTPClientResponse.Body, client: ManagedHTTPClient) {
    self.body = body
    self.retainer = Retainer(client)
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    var iterator: HTTPClientResponse.Body.AsyncIterator
    private let retainer: Retainer

    fileprivate init(iterator: HTTPClientResponse.Body.AsyncIterator, retainer: Retainer) {
      self.iterator = iterator
      self.retainer = retainer
    }

    @concurrent
    mutating func next() async throws -> ByteBuffer? {
      do {
        let chunk = try await iterator.next()
        if chunk == nil { retainer.release() }
        return chunk
      } catch {
        retainer.release()
        throw error
      }
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(iterator: body.makeAsyncIterator(), retainer: retainer)
  }
}
