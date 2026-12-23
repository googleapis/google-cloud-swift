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
import Synchronization

/// Owns a connection-pool slot backed by a recyclable ``ManagedHTTPClient``.
///
/// The `StorageClient` connection pool consists of elements of this type. On stall, each slot
/// swaps in a fresh ``ManagedHTTPClient`` generation under a cooldown while in-flight sibling
/// streams retain and drain prior generations via ``RetainingResponseBody``. See
/// `doc/design/storage_timeouts_design.md` ("Recycling Sticky Connections") and
/// `doc/design/storage_timeouts_spec.md` ("Connection Recycling Cases").
///
/// Automatic HTTP 3xx redirect following is disabled (`redirectConfiguration: .disallow`) so
/// sensitive headers and `308 Resume Incomplete` responses stay on the intended origin.
final class StorageHTTPClientHolder: _HTTPClientProtocol, Sendable {
  private struct State: Sendable {
    var generation: UInt64 = 0
    var client: ManagedHTTPClient
    var lastRecycledAt: ContinuousClock.Instant? = nil
  }

  private let state: Mutex<State>
  private let makeClient: @Sendable () -> ManagedHTTPClient
  private let recycleCooldown: Duration
  private let clock: any StorageClock

  convenience init() {
    self.init(makeClient: { ManagedHTTPClient() })
  }

  init(
    recycleCooldown: Duration = .seconds(5),
    clock: any StorageClock = SystemStorageClock(),
    makeClient: @escaping @Sendable () -> ManagedHTTPClient
  ) {
    self.makeClient = makeClient
    self.recycleCooldown = recycleCooldown
    self.clock = clock
    self.state = Mutex(State(client: makeClient()))
  }

  var currentGeneration: UInt64 {
    state.withLock { $0.generation }
  }

  @concurrent
  func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
    let (generation, client) = state.withLock { ($0.generation, $0.client) }
    StorageAttemptContext.current?.register { [weak self] in
      self?.recycleIfCurrent(generation: generation)
    }
    let response = try await client.execute(request: request, timeout: timeout)
    return HTTPClientResponse(
      version: response.version,
      status: response.status,
      headers: response.headers,
      body: .stream(RetainingResponseBody(body: response.body, client: client)),
      history: response.history
    )
  }

  func recycleIfCurrent(generation: UInt64) {
    let now = clock.now()
    let oldClient: ManagedHTTPClient? = state.withLock { state in
      guard state.generation == generation else { return nil }
      if let lastRecycledAt = state.lastRecycledAt, now < lastRecycledAt + recycleCooldown {
        return nil
      }
      let old = state.client
      state.client = makeClient()
      state.generation &+= 1
      state.lastRecycledAt = now
      return old
    }
    _ = oldClient
  }
}
