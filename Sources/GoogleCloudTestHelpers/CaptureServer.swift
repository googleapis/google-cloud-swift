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

public import Foundation
@_spi(GoogleCloudInternal) import func GoogleGax._warmUpNIOHTTPClientMetadata
import NIOConcurrencyHelpers
import NIOCore
public import NIOHTTP1
import NIOPosix

/// A minimal HTTP/1.1 loopback server that records the requests it receives.
///
/// The generated clients create their own HTTP client, so tests point a client at this server
/// using `ClientOptions.endpoint` and inspect the captured requests. Callers can reply with a
/// canned payload or supply a per-request ``Handler`` closure for dynamic responses (such as
/// redirects or multi-step upload flows).
public final class CaptureServer: Sendable {
  /// Whether the current host has an IPv6 loopback (`::1`) network interface.
  public static var supportsIPv6Loopback: Bool {
    guard let devices = try? NIOCore.System.enumerateDevices() else {
      return false
    }
    return devices.contains { $0.address?.ipAddress == "::1" }
  }

  /// A request received by the server.
  public struct CapturedRequest: Sendable {
    public let method: HTTPMethod
    public let uri: String
    public let headers: HTTPHeaders
    public let body: Data
    public let host: String
    public let port: Int

    /// Builds a loopback URL pointing to `path` on the host and port that received this request.
    public func url(_ path: String) -> String {
      "http://\(CaptureServer.formatHost(self.host)):\(self.port)\(path)"
    }

    /// The request body parsed as a JSON object.
    public func json() throws -> [String: Any] {
      let parsed = try JSONSerialization.jsonObject(with: self.body)
      guard let object = parsed as? [String: Any] else {
        throw CaptureServerError.invalidBody
      }
      return object
    }
  }

  /// A response returned by a ``CaptureServer`` request handler.
  public struct Response: Sendable {
    public var status: HTTPResponseStatus
    public var headers: HTTPHeaders
    public var body: Data

    /// Creates a response with the given status, headers, and body.
    public init(
      status: HTTPResponseStatus = .ok,
      headers: HTTPHeaders = .init(),
      body: Data = Data()
    ) {
      self.status = status
      self.headers = headers
      self.body = body
    }

    /// Creates an HTTP redirect response with a `Location` header.
    public static func redirect(_ status: HTTPResponseStatus, to location: String) -> Self {
      Self(status: status, headers: HTTPHeaders([("Location", location)]))
    }

    /// Creates a JSON response with `Content-Type: application/json`.
    public static func json(_ payload: String, status: HTTPResponseStatus = .ok) -> Self {
      Self(
        status: status,
        headers: HTTPHeaders([("Content-Type", "application/json")]),
        body: Data(payload.utf8)
      )
    }
  }

  /// Closure invoked for each request received by the server.
  public typealias Handler = @Sendable (CapturedRequest) -> Response

  private let channel: any Channel
  private let recorded: NIOLockedValueBox<[CapturedRequest]>

  /// The bind host where the server is listening (for example, `"127.0.0.1"` or `"::1"`).
  public let host: String

  /// The port where the server is listening.
  public var port: Int { self.channel.localAddress?.port ?? 0 }

  /// The endpoint to use in `ClientOptions`.
  public var endpoint: String { "http://\(Self.formatHost(self.host)):\(self.port)" }

  /// Builds a loopback URL pointing to `path` on this server.
  public func url(_ path: String) -> String {
    "\(self.endpoint)\(path)"
  }

  /// The requests received so far.
  public var requests: [CapturedRequest] { self.recorded.withLockedValue { $0 } }

  fileprivate static func formatHost(_ host: String) -> String {
    host.contains(":") ? "[\(host)]" : host
  }

  /// Starts a server replying with `response` and `contentType` to every request.
  public convenience init(
    host: String = "127.0.0.1",
    responding response: Data = Data("{}".utf8),
    contentType: String = "application/json"
  ) async throws {
    let headers = HTTPHeaders([("Content-Type", contentType)])
    try await self.init(
      host: host,
      handler: { _ in
        Response(status: .ok, headers: headers, body: response)
      }
    )
  }

  #if !canImport(ObjectiveC)
    // Workaround for https://github.com/swiftlang/swift/issues/95174:
    // On Linux toolchains without https://github.com/swiftlang/swift/pull/95206 (including
    // Swift 6.4.4), concurrent first instantiation of `ByteToMessageHandler<HTTPRequestDecoder>`
    // across NIO event loops can dereference a null superclass pointer in
    // `getSuperclassForMaybeIncompleteMetadata`. Constructing the handler once via `static let`
    // (`swift_once`) completes its metadata on a single thread before any event loop accepts
    // connections.
    private static let httpServerPipelineMetadataWarmedUp: Void = {
      _ = ByteToMessageHandler(HTTPRequestDecoder())
    }()
  #endif

  /// Starts a server that computes each response via `handler`.
  public init(
    host: String = "127.0.0.1",
    maxContentLength: Int = 1 << 20,
    handler: @escaping Handler
  ) async throws {
    _warmUpNIOHTTPClientMetadata()
    #if !canImport(ObjectiveC)
      _ = Self.httpServerPipelineMetadataWarmedUp
    #endif
    let recorded = NIOLockedValueBox<[CapturedRequest]>([])
    let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(.backlog, value: 16)
      .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.configureHTTPServerPipeline()
          try channel.pipeline.syncOperations.addHandler(
            NIOHTTPServerRequestAggregator(maxContentLength: maxContentLength))
          try channel.pipeline.syncOperations.addHandler(
            CaptureHandler(host: host, recorded: recorded, handler: handler))
        }
      }
    self.host = host
    self.channel = try await bootstrap.bind(host: host, port: 0).get()
    self.recorded = recorded
  }

  /// Stops the server, releasing all its resources.
  public func shutdown() async throws {
    try? await self.channel.close().get()
  }

  /// Runs `body` against a running server replying with a canned response, stopping the server on
  /// the way out.
  public static func withServer(
    host: String = "127.0.0.1",
    responding response: Data = Data("{}".utf8),
    contentType: String = "application/json",
    _ body: (CaptureServer) async throws -> Void
  ) async throws {
    let server = try await CaptureServer(
      host: host, responding: response, contentType: contentType)
    do {
      try await body(server)
    } catch {
      try? await server.shutdown()
      throw error
    }
    try await server.shutdown()
  }

  /// Runs `body` against a running server backed by `handler`, stopping the server on the way out.
  public static func withServer<T>(
    host: String = "127.0.0.1",
    maxContentLength: Int = 1 << 20,
    handler: @escaping Handler,
    _ body: (CaptureServer) async throws -> T
  ) async throws -> T {
    let server = try await CaptureServer(
      host: host, maxContentLength: maxContentLength, handler: handler)
    let result: Result<T, any Error>
    do {
      result = .success(try await body(server))
    } catch {
      result = .failure(error)
    }
    try? await server.shutdown()
    return try result.get()
  }
}

/// The errors reported by ``CaptureServer``.
public enum CaptureServerError: Swift.Error {
  /// The request body is not a JSON object.
  case invalidBody
}

/// Records each request and writes the response produced by `handler`.
private final class CaptureHandler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let host: String
  private let recorded: NIOLockedValueBox<[CaptureServer.CapturedRequest]>
  private let handler: CaptureServer.Handler

  init(
    host: String,
    recorded: NIOLockedValueBox<[CaptureServer.CapturedRequest]>,
    handler: @escaping CaptureServer.Handler
  ) {
    self.host = host
    self.recorded = recorded
    self.handler = handler
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let raw = self.unwrapInboundIn(data)
    let body = raw.body.map { Data($0.readableBytesView) } ?? Data()
    let port = context.channel.localAddress?.port ?? 0
    let request = CaptureServer.CapturedRequest(
      method: raw.head.method,
      uri: raw.head.uri,
      headers: raw.head.headers,
      body: body,
      host: self.host,
      port: port
    )
    self.recorded.withLockedValue { $0.append(request) }

    let response = self.handler(request)
    var headers = response.headers
    headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
    let head = HTTPResponseHead(
      version: raw.head.version,
      status: response.status,
      headers: headers
    )
    context.write(self.wrapOutboundOut(.head(head)), promise: nil)
    if !response.body.isEmpty {
      var buffer = context.channel.allocator.buffer(capacity: response.body.count)
      buffer.writeBytes(response.body)
      context.write(self.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
    }
    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
  }
}
