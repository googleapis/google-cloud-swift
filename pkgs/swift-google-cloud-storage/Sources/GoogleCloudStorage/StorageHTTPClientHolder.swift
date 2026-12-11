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
import struct NIOCore.ByteBuffer
import struct NIOCore.TimeAmount
import Synchronization

/// Owns a single `AsyncHTTPClient.HTTPClient` (or test mock), shutting it down on `deinit`
/// after all active response streams have finished draining.
final class ManagedHTTPClient: Sendable {
  private enum Backend: Sendable {
    case live(AsyncHTTPClient.HTTPClient)
    case mock(any _HTTPClientProtocol, onShutdown: @Sendable () -> Void)
  }

  private let backend: Backend

  init() {
    // Keep the default `.system` DNS resolver: `.randomized` eagerly instantiates
    // `NIORandomizedDNSResolver`/`GetaddrinfoResolver` promises that leak and fatal-error on
    // IP-literal endpoints in `async-http-client` 1.36.0 / `swift-nio` 2.101.0.
    let config = AsyncHTTPClient.HTTPClient.Configuration(redirectConfiguration: .disallow)
    self.backend = .live(AsyncHTTPClient.HTTPClient(configuration: config))
  }

  init(client: any _HTTPClientProtocol, onShutdown: @escaping @Sendable () -> Void) {
    self.backend = .mock(client, onShutdown: onShutdown)
  }

  deinit {
    switch backend {
    case .live(let client):
      Task { try? await client.shutdown() }
    case .mock(_, let onShutdown):
      onShutdown()
    }
  }

  @concurrent
  func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
    switch backend {
    case .live(let client):
      return try await client.execute(request, timeout: .init(timeout), logger: nil)
    case .mock(let client, _):
      return try await client.execute(request: request, timeout: timeout)
    }
  }
}

private final class ClientRetainer: Sendable {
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

private struct RetainingResponseBody: AsyncSequence, Sendable {
  typealias Element = ByteBuffer

  let body: HTTPClientResponse.Body
  let retainer: ClientRetainer

  struct AsyncIterator: AsyncIteratorProtocol {
    var iterator: HTTPClientResponse.Body.AsyncIterator
    let retainer: ClientRetainer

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

/// Owns a connection-pool slot backed by a recyclable `ManagedHTTPClient`.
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
    let retainer = ClientRetainer(client)
    return HTTPClientResponse(
      version: response.version,
      status: response.status,
      headers: response.headers,
      body: .stream(RetainingResponseBody(body: response.body, retainer: retainer)),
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
