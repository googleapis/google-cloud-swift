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
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import Synchronization

struct LoopbackHTTPRequest: Sendable {
  let method: HTTPMethod
  let uri: String
  let headers: NIOHTTP1.HTTPHeaders
  let body: Data
  let port: Int
}

struct LoopbackHTTPResponse: Sendable {
  var status: HTTPResponseStatus
  var headers: NIOHTTP1.HTTPHeaders
  var body: Data

  init(
    status: HTTPResponseStatus = .ok,
    headers: NIOHTTP1.HTTPHeaders = .init(),
    body: Data = Data()
  ) {
    self.status = status
    self.headers = headers
    self.body = body
  }

  static func redirect(_ status: HTTPResponseStatus, to location: String) -> Self {
    Self(status: status, headers: NIOHTTP1.HTTPHeaders([("Location", location)]))
  }

  static func json(_ payload: String, status: HTTPResponseStatus = .ok) -> Self {
    Self(
      status: status,
      headers: NIOHTTP1.HTTPHeaders([("Content-Type", "application/json")]),
      body: Data(payload.utf8)
    )
  }
}

enum LoopbackHTTPServerError: Error, Sendable {
  case missingBoundPort
}

final class LoopbackHTTPServer: Sendable {
  typealias Handler = @Sendable (LoopbackHTTPRequest) -> LoopbackHTTPResponse

  let port: Int
  private let recorder: LoopbackRequestRecorder

  private init(port: Int, recorder: LoopbackRequestRecorder) {
    self.port = port
    self.recorder = recorder
  }

  var baseURL: String {
    "http://127.0.0.1:\(self.port)"
  }

  func url(_ path: String) -> String {
    "\(self.baseURL)\(path)"
  }

  var requests: [LoopbackHTTPRequest] {
    self.recorder.snapshot()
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

  static func warmUpHTTPPipelineMetadata() {
    GoogleAuth._warmUpNIOHTTPClientMetadata()
    #if !canImport(ObjectiveC)
      _ = Self.httpServerPipelineMetadataWarmedUp
    #endif
  }

  static func withServer<T>(
    maxContentLength: Int = 1 << 16,
    handler: @escaping Handler,
    body: (LoopbackHTTPServer) async throws -> T
  ) async throws -> T {
    Self.warmUpHTTPPipelineMetadata()
    let recorder = LoopbackRequestRecorder()
    let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(.backlog, value: 4)
      .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.configureHTTPServerPipeline()
          try channel.pipeline.syncOperations.addHandler(
            NIOHTTPServerRequestAggregator(maxContentLength: maxContentLength))
          try channel.pipeline.syncOperations.addHandler(
            LoopbackClosureHandler(recorder: recorder, handler: handler))
        }
      }

    let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
    guard let port = channel.localAddress?.port else {
      try? await channel.close().get()
      throw LoopbackHTTPServerError.missingBoundPort
    }
    let server = LoopbackHTTPServer(port: port, recorder: recorder)

    let result: Result<T, any Error>
    do {
      result = .success(try await body(server))
    } catch {
      result = .failure(error)
    }
    try? await channel.close().get()
    return try result.get()
  }
}

private final class LoopbackRequestRecorder: Sendable {
  private let recorded = Mutex<[LoopbackHTTPRequest]>([])

  func append(_ request: LoopbackHTTPRequest) {
    self.recorded.withLock { $0.append(request) }
  }

  func snapshot() -> [LoopbackHTTPRequest] {
    self.recorded.withLock { $0 }
  }
}

private final class LoopbackClosureHandler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let recorder: LoopbackRequestRecorder
  private let handler: LoopbackHTTPServer.Handler

  init(recorder: LoopbackRequestRecorder, handler: @escaping LoopbackHTTPServer.Handler) {
    self.recorder = recorder
    self.handler = handler
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let raw = self.unwrapInboundIn(data)
    let bodyData = raw.body.map { Data(buffer: $0) } ?? Data()
    let port = context.channel.localAddress?.port ?? 0
    let request = LoopbackHTTPRequest(
      method: raw.head.method,
      uri: raw.head.uri,
      headers: raw.head.headers,
      body: bodyData,
      port: port
    )
    self.recorder.append(request)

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
      let buffer = context.channel.allocator.buffer(data: response.body)
      context.write(self.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
    }
    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
  }
}
