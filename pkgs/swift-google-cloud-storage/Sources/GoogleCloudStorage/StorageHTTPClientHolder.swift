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
import struct Logging.Logger
import Synchronization

/// Owns a connection-pool slot backed by a recyclable ``ManagedHTTPClient``.
///
/// The `StorageClient` connection pool consists of elements of this type. On stall, each slot
/// swaps in a fresh ``ManagedHTTPClient`` generation under a cooldown while in-flight sibling
/// streams retain and drain prior generations via ``RetainingResponseBody``. See
/// `doc/design/storage_timeouts_design.md` ("Recycling Sticky Connections") and
/// `doc/design/storage_timeouts_spec.md` (Section 7) for details.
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
  private let logger: Logger?

  convenience init() {
    self.init(makeClient: { ManagedHTTPClient() })
  }

  init(
    recycleCooldown: Duration = .seconds(5),
    clock: any StorageClock = SystemStorageClock(),
    logger: Logger? = nil,
    makeClient: @escaping @Sendable () -> ManagedHTTPClient
  ) {
    self.makeClient = makeClient
    self.recycleCooldown = recycleCooldown
    self.clock = clock
    if var logger {
      logger[metadataKey: "gcp.artifact.id"] = "google-cloud-storage"
      logger[metadataKey: "gcp.client.service"] = "storage"
      self.logger = logger
    } else {
      self.logger = nil
    }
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
    enum Outcome {
      case stale
      case cooldown(gen: UInt64, remaining: Duration)
      case recycled(old: ManagedHTTPClient, oldGen: UInt64, newGen: UInt64)
    }
    let outcome: Outcome = state.withLock { state in
      guard state.generation == generation else { return .stale }
      if let lastRecycledAt = state.lastRecycledAt, now < lastRecycledAt + recycleCooldown {
        return .cooldown(gen: state.generation, remaining: (lastRecycledAt + recycleCooldown) - now)
      }
      let old = state.client
      let oldGen = state.generation
      state.client = makeClient()
      state.generation &+= 1
      state.lastRecycledAt = now
      return .recycled(old: old, oldGen: oldGen, newGen: state.generation)
    }
    if let logger {
      switch outcome {
      case .stale: break
      case .cooldown(let gen, let remaining):
        logger.debug(
          "Connection slot recycle suppressed by cooldown",
          metadata: [
            "oldGeneration": "\(gen)", "newGeneration": "\(gen)",
            "cooldownSuppressed": "true", "cooldownRemaining": "\(remaining)",
          ])
      case .recycled(_, let oldGen, let newGen):
        logger.debug(
          "Recycled connection slot",
          metadata: [
            "oldGeneration": "\(oldGen)", "newGeneration": "\(newGen)",
            "cooldownSuppressed": "false",
          ])
      }
    }
  }
}
