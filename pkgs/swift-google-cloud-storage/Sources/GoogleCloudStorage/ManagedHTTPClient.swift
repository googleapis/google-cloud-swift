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
import struct NIOCore.TimeAmount

/// Owns a single `AsyncHTTPClient.HTTPClient` (or test mock), shutting it down on `deinit`
/// after all active response streams have finished draining.
///
/// Each ``StorageHTTPClientHolder`` slot in the connection pool owns one `ManagedHTTPClient`
/// generation at a time and swaps in a fresh instance on stall while ARC keeps prior generations
/// alive until sibling streams finish. See `doc/design/storage_timeouts_design.md` ("Recycling
/// Sticky Connections") and `doc/design/storage_timeouts_spec.md` (Section 7.1) for details on
/// how `ManagedHTTPClient`, `StorageHTTPClientHolder`, and the connection pool interact.
final class ManagedHTTPClient: Sendable {
  private enum Backend: Sendable {
    case live(AsyncHTTPClient.HTTPClient, onShutdown: (@Sendable () -> Void)?)
    case mock(any _HTTPClientProtocol, onShutdown: (@Sendable () -> Void)?)
  }

  private let backend: Backend

  /// Creates a live `AsyncHTTPClient.HTTPClient` wrapper.
  ///
  /// - Parameter onShutdown: Optional testing hook invoked after `client.shutdown()` completes.
  init(onShutdown: (@Sendable () -> Void)? = nil) {
    GoogleGax._warmUpNIOHTTPClientMetadata()
    // Keep the default `.system` DNS resolver: `.randomized` eagerly instantiates
    // `NIORandomizedDNSResolver`/`GetaddrinfoResolver` promises that leak and fatal-error on
    // IP-literal endpoints in `async-http-client` 1.36.0 / `swift-nio` 2.101.0.
    let config = AsyncHTTPClient.HTTPClient.Configuration(redirectConfiguration: .disallow)
    self.backend = .live(AsyncHTTPClient.HTTPClient(configuration: config), onShutdown: onShutdown)
  }

  /// Creates a mock-backed client wrapper for tests.
  ///
  /// - Parameters:
  ///   - client: The mock `_HTTPClientProtocol` backend.
  ///   - onShutdown: Optional testing hook invoked synchronously on `deinit`.
  init(client: any _HTTPClientProtocol, onShutdown: (@Sendable () -> Void)? = nil) {
    self.backend = .mock(client, onShutdown: onShutdown)
  }

  deinit {
    switch backend {
    case .live(let client, let onShutdown):
      Task.detached {
        try? await client.shutdown()
        onShutdown?()
      }
    case .mock(_, let onShutdown):
      onShutdown?()
    }
  }

  @concurrent
  func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
    switch backend {
    case .live(let client, _):
      return try await client.execute(request, timeout: .init(timeout), logger: nil)
    case .mock(let client, _):
      return try await client.execute(request: request, timeout: timeout)
    }
  }
}
