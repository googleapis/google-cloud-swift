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
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
@_spi(GoogleCloudInternal) import GoogleAuth
@_spi(GoogleCloudInternal) public import GoogleGax
@_spi(GoogleCloudInternal) public import SwiftProtobuf
import Synchronization

/// Internal cache tag bridging `GoogleAuth.EntityTag` with test mocks without exposing
/// `EntityTag.init()` across modules.
enum GRPCAuthTag: Hashable, Sendable {
  case entityTag(EntityTag)
  case mock(UInt64)
}

/// Internal result returned by `GRPCCredentialsProtocol.cachedHeaders(ifNoneMatch:)`.
enum GRPCCachedAuthHeaders: Sendable {
  case notModified
  case new(tag: GRPCAuthTag, headers: AuthHeaders)
}

/// Dependency injection for `_GRPCClient`, enabling unit tests to observe entity-tag caching.
protocol GRPCCredentialsProtocol: Sendable {
  func cachedHeaders(ifNoneMatch tag: GRPCAuthTag?) async throws -> GRPCCachedAuthHeaders
  func _validateUniverseDomain(_ expectedUniverseDomain: _UniverseDomain) async throws
}

extension GRPCCredentialsProtocol {
  func _validateUniverseDomain(_ expectedUniverseDomain: _UniverseDomain) async throws {}
}

extension GoogleAuth.Credentials: GRPCCredentialsProtocol {
  func cachedHeaders(ifNoneMatch tag: GRPCAuthTag?) async throws -> GRPCCachedAuthHeaders {
    let entityTag: EntityTag? =
      if case let .entityTag(tag) = tag { tag } else { nil }
    switch try await self.headers(ifNoneMatch: entityTag) {
    case .notModified:
      return .notModified
    case let .new(entityTag, headers):
      return .new(tag: .entityTag(entityTag), headers: headers)
    }
  }
}

/// Implements a generic gRPC client for the Swift SDK client libraries.
///
/// ## Usage and Lifecycle Guidelines
/// - **Resource Management**: Each `_GRPCClient` manages an underlying HTTP/2 transport connection
///   loop running inside a background `Task`.
/// - **Shutdown**:
///   - Calling ``close()`` initiates a graceful shutdown (`beginGracefulShutdown()`). In-flight RPCs
///     are allowed to finish executing, while any new RPCs will be rejected.
///   - If ``close()`` is not explicitly called, the background connection task is automatically shut down
///     when the `_GRPCClient` instance is deallocated (`deinit`).
/// - **Async Invariants & Lifetimes**:
///   - Calls to ``execute(path:request:options:routingParams:)`` retain the `_GRPCClient`
///     instance for the duration of the asynchronous execution, so the instance will not be deallocated
///     while an RPC is in flight.
///   - Calling ``close()`` will allow active in-flight RPCs to drain, but any subsequent calls to
///     ``execute`` will fail.
@_spi(GoogleCloudInternal)
public final class _GRPCClient: Sendable {
  private struct CachedAuthMetadata: Sendable {
    let tag: GRPCAuthTag
    let authHeaders: AuthHeaders
    let baseMetadata: Metadata
  }

  let client: GRPCClient<HTTP2ClientTransport.Posix>
  let connectionTask: Task<Void, any Error>
  let credentials: any GRPCCredentialsProtocol
  let quotaProject: String?
  let endpoint: _ResolvedEndpoint
  public let clientHeader: _ApiClientHeader
  private let apiClientHeaderValue: String
  private let cachedAuthMetadata = Mutex<CachedAuthMetadata?>(nil)

  public convenience init(
    from options: ClientOptions,
    withDefaultEndpoint defaultEndpoint: String,
    clientHeader: _ApiClientHeader = .init()
  ) throws {
    try self.init(
      from: options,
      withDefaultEndpoint: defaultEndpoint,
      clientHeader: clientHeader,
      environment: ProcessInfo.processInfo.environment
    )
  }

  convenience init(
    from options: ClientOptions,
    withDefaultEndpoint defaultEndpoint: String,
    clientHeader: _ApiClientHeader = .init(),
    environment: [String: String]
  ) throws {
    let resolvedCredentials =
      try options.credentials ?? GoogleAuth.Credentials(environment: environment)
    try self.init(
      from: options,
      withDefaultEndpoint: defaultEndpoint,
      credentials: resolvedCredentials,
      clientHeader: clientHeader,
      environment: environment
    )
  }

  init(
    from options: ClientOptions,
    withDefaultEndpoint defaultEndpoint: String,
    credentials: any GRPCCredentialsProtocol,
    clientHeader: _ApiClientHeader = .init(),
    environment: [String: String] = [:]
  ) throws {
    let parsedDefault = try _ServiceEndpoint.parseLegacy(defaultEndpoint, allowsBareHost: true)
    let universeDomain = _UniverseDomain.resolveClient(
      configured: options.universeDomain,
      environment: environment
    )
    let resolvedEndpoint = try parsedDefault.resolve(
      universeDomain: universeDomain,
      endpoint: options.endpoint,
      allowsBareHost: true
    )
    self.endpoint = resolvedEndpoint
    self.credentials = credentials
    self.quotaProject = options.quotaProject
    var header = clientHeader
    header.setToken(.grpc, version: PackageVersion.version)
    header.setToken(.protobuf, version: SwiftProtobuf.Version.versionString)
    self.clientHeader = header
    self.apiClientHeaderValue = header.build()

    let transportSecurity: HTTP2ClientTransport.Posix.TransportSecurity =
      resolvedEndpoint.isSecure ? .tls : .plaintext

    let transport = try HTTP2ClientTransport.Posix(
      target: .dns(host: resolvedEndpoint.host, port: resolvedEndpoint.port),
      transportSecurity: transportSecurity,
      config: .defaults {
        $0.http2.authority = resolvedEndpoint.authority
      }
    )

    let client = GRPCClient(transport: transport)
    self.client = client
    self.connectionTask = Task {
      try await client.runConnections()
    }
  }

  /// Initiates graceful shutdown of the client connection.
  ///
  /// In-flight RPCs are allowed to finish, but no new requests will be accepted.
  public func close() {
    self.client.beginGracefulShutdown()
  }

  deinit {
    self.client.beginGracefulShutdown()
    self.connectionTask.cancel()
  }

  /// Executes a generic unary gRPC request.
  ///
  /// - Parameters:
  ///   - path: The gRPC method path (e.g. `"/google.storage.control.v2.StorageControl/CreateFolder"`).
  ///   - request: The protobuf request message.
  ///   - options: Request-level options (such as attempt timeout).
  ///   - routingParams: A list of `key=value` routing parameters (per AIP-4222) to send in the `x-goog-request-params` header. The parameters must already be percent-encoded by the caller.
  /// - Returns: The protobuf response message.
  @concurrent
  public func execute<Req: SwiftProtobuf.Message, Resp: SwiftProtobuf.Message>(
    path: String,
    request: Req,
    options: RequestOptions,
    routingParams: [String] = []
  ) async throws -> Resp {
    var callOptions = CallOptions.defaults
    if let attemptTimeout = options.attemptTimeout {
      callOptions.timeout = attemptTimeout
    }

    let metadata = try await self.makeMetadata(options: options, routingParams: routingParams)

    let normalizedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
    let parts = normalizedPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
    guard parts.count == 2 else {
      throw ClientError.invalidEndpoint("Invalid gRPC path: \(path)")
    }
    let service = String(parts[0])
    let method = String(parts[1])

    let descriptor = MethodDescriptor(
      service: ServiceDescriptor(fullyQualifiedService: service),
      method: method
    )

    let clientRequest = ClientRequest(message: request, metadata: metadata)
    do {
      return try await self.client.unary(
        request: clientRequest,
        descriptor: descriptor,
        serializer: ProtobufSerializer<Req>(),
        deserializer: ProtobufDeserializer<Resp>(),
        options: callOptions,
        onResponse: Self.handleResponse
      )
    } catch let error as RequestError {
      throw error
    } catch let error as RPCError {
      throw error.toRequestError()
    } catch {
      throw RequestError.io(error)
    }
  }

  private func buildCachedAuthMetadata(
    tag: GRPCAuthTag,
    authHeaders: AuthHeaders
  ) -> CachedAuthMetadata {
    var baseMetadata = Metadata()
    for (key, value) in authHeaders {
      let isUserProject = key.lowercased() == _HeaderNames.userProject
      if self.quotaProject != nil && isUserProject {
        continue
      }
      baseMetadata.addString(value, forKey: isUserProject ? _HeaderNames.userProject : key)
    }
    if let quotaProject = self.quotaProject {
      baseMetadata.replaceOrAddString(quotaProject, forKey: _HeaderNames.userProject)
    }
    baseMetadata.replaceOrAddString(
      self.apiClientHeaderValue,
      forKey: GoogleGax._HeaderNames.apiClient
    )
    return CachedAuthMetadata(
      tag: tag,
      authHeaders: authHeaders,
      baseMetadata: baseMetadata
    )
  }

  private func makeMetadata(
    options: RequestOptions,
    routingParams: [String]
  ) async throws -> Metadata {
    let resolved: CachedAuthMetadata
    do {
      try await self.credentials._validateUniverseDomain(self.endpoint.universeDomain)
      let cached = self.cachedAuthMetadata.withLock { $0 }
      switch try await self.credentials.cachedHeaders(ifNoneMatch: cached?.tag) {
      case .notModified:
        guard let cached else {
          throw CredentialsError._unexpectedNotModified()
        }
        resolved = cached
      case let .new(tag, authHeaders):
        let updated = self.buildCachedAuthMetadata(
          tag: tag,
          authHeaders: authHeaders
        )
        self.cachedAuthMetadata.withLock { state in
          if state?.tag == cached?.tag {
            state = updated
          }
        }
        resolved = updated
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RequestError.io(error)
    }

    var metadata = resolved.baseMetadata
    if !options.headers.isEmpty {
      let customHeaders = _sanitizeCustomHeaders(
        options.headers,
        excluding: resolved.authHeaders
      )
      for (key, value) in customHeaders {
        metadata.addString(value, forKey: key)
      }
    }
    if let requestQuotaProject = options.quotaProject {
      metadata.replaceOrAddString(requestQuotaProject, forKey: _HeaderNames.userProject)
    }
    if !routingParams.isEmpty {
      metadata.replaceOrAddString(
        routingParams.joined(separator: "&"),
        forKey: _HeaderNames.requestParams
      )
    }
    return metadata
  }

  private static func handleResponse<Resp>(
    _ response: ClientResponse<Resp>
  ) throws -> Resp {
    switch response.accepted {
    case .failure(let rpcError):
      throw rpcError.toRequestError()
    case .success(let contents):
      switch contents.message {
      case .failure(let rpcError):
        throw rpcError.toRequestError()
      case .success(let message):
        return message
      }
    }
  }
}
