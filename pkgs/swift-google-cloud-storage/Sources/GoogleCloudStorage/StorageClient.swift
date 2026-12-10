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

import Foundation
@_spi(GoogleCloudInternal) import GoogleAuth
@_spi(GoogleCloudInternal) public import GoogleGax

/// A client for the [Cloud Storage] data-plane operations.
///
/// Use this client to write (upload) and read (download) objects in the Cloud Storage service.
///
/// ``StorageClient`` is thread-safe (`Sendable`). It is recommended to initialize it at application
/// startup and reuse it across requests.
///
/// [Cloud Storage]: https://docs.cloud.google.com/storage
public final class StorageClient: StorageProtocol, Sendable {
  /// The default Cloud Storage endpoint in the Google Default Universe (`googleapis.com`).
  ///
  /// When no explicit `ClientOptions.endpoint` override is configured, ``StorageClient`` substitutes
  /// `googleapis.com` with `ClientOptions.universeDomain` (or `GOOGLE_CLOUD_UNIVERSE_DOMAIN` if set).
  public static let defaultEndpoint = "https://storage.googleapis.com"

  let inner: GoogleGax._HTTPClient
  let options: StorageClientOptions
  let clock: any StorageClock

  /// Creates a new ``StorageClient`` instance.
  ///
  /// When ``StorageClientOptions/client`` does not specify custom credentials, this initializer
  /// resolves Application Default Credentials synchronously (including reading local credential
  /// files from disk). Prefer initializing the client at application startup and reusing it across
  /// requests.
  public convenience init(_ options: StorageClientOptions = .init()) throws {
    let clock = SystemStorageClock()
    try self.init(
      options,
      credentials: options.client.credentials,
      resolveDefaultADC: true,
      clock: clock,
      environment: ProcessInfo.processInfo.environment,
      makeClients: { n in
        (0..<n).map { _ in
          StorageHTTPClientHolder(
            clock: clock, logger: options.client.logger, makeClient: { ManagedHTTPClient() })
        }
      }
    )
  }

  @_spi(GoogleCloudInternal) public convenience init(
    _ options: StorageClientOptions = .init(),
    mock: any _HTTPClientProtocol
  ) throws {
    try self.init(
      options,
      mock: mock,
      environment: ProcessInfo.processInfo.environment
    )
  }

  convenience init(
    _ options: StorageClientOptions = .init(),
    mock: any _HTTPClientProtocol,
    clock: any StorageClock = SystemStorageClock(),
    environment: [String: String]
  ) throws {
    try self.init(
      options,
      credentials: options.client.credentials,
      clock: clock,
      environment: environment,
      makeClients: { _ in [mock] }
    )
  }

  convenience init(
    _ options: StorageClientOptions = .init(),
    mocks: [any _HTTPClientProtocol],
    seed: UInt64? = nil,
    clock: any StorageClock = SystemStorageClock(),
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws {
    precondition(!mocks.isEmpty, "StorageClient requires at least one mock HTTP client")
    try self.init(
      options,
      credentials: options.client.credentials,
      seed: seed,
      clock: clock,
      environment: environment,
      makeClients: { _ in mocks }
    )
  }

  convenience init(
    _ options: StorageClientOptions = .init(),
    credentials: GoogleAuth.Credentials?,
    resolveDefaultADC: Bool = false,
    seed: UInt64? = nil,
    clock: any StorageClock = SystemStorageClock(),
    environment: [String: String] = ProcessInfo.processInfo.environment,
    makeClients: (Int) -> [any _HTTPClientProtocol]
  ) throws {
    let universeDomain = GoogleAuth._UniverseDomain.resolveClient(
      configured: options.client.universeDomain,
      environment: environment
    )
    let resolvedEndpoint = try GoogleGax._ResolvedEndpoint.resolve(
      endpoint: options.client.endpoint,
      defaultEndpoint: Self.defaultEndpoint,
      universeDomain: universeDomain
    )
    let resolvedCredentials: GoogleAuth.Credentials?
    if let credentials {
      resolvedCredentials = credentials
    } else if resolveDefaultADC {
      resolvedCredentials = try GoogleAuth.Credentials(environment: environment)
    } else {
      resolvedCredentials = nil
    }
    let poolSize = StorageClientOptions.resolveConnectionPoolSize(options.connectionPoolSize)
    let transport = Self.makeTransport(
      clients: makeClients(poolSize),
      loadBalancer: options.loadBalancer,
      seed: seed
    )
    let client = try GoogleGax._HTTPClient(
      transport,
      endpoint: resolvedEndpoint,
      credentials: resolvedCredentials,
      logger: options.client.logger,
      quotaProject: options.client.quotaProject,
      clientHeader: .veneer(packageVersion: PackageVersion.version)
    )
    self.init(options, client: client, clock: clock)
  }

  @_spi(GoogleCloudInternal) public init(
    _ options: StorageClientOptions = .init(),
    client: GoogleGax._HTTPClient
  ) {
    self.options = options
    self.inner = client
    self.clock = SystemStorageClock()
  }

  init(
    _ options: StorageClientOptions = .init(), client: GoogleGax._HTTPClient,
    clock: any StorageClock
  ) {
    self.options = options
    self.inner = client
    self.clock = clock
  }

  static func makeTransport(
    clients: [any _HTTPClientProtocol],
    loadBalancer: StorageLoadBalancer,
    seed: UInt64? = nil
  ) -> any _HTTPClientProtocol {
    precondition(!clients.isEmpty, "StorageClient requires at least one HTTP client")
    if clients.count == 1 {
      return clients[0]
    }
    switch loadBalancer {
    case .p2c:
      if let seed {
        return P2CHTTPClient(clients: clients, seed: seed)
      }
      return P2CHTTPClient(clients: clients)
    case .roundRobin:
      return RoundRobinHTTPClient(clients: clients)
    }
  }
}
