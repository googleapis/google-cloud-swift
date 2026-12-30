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
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOSSL
import Synchronization

struct LoopbackHTTPRequest: Sendable {
  let method: HTTPMethod
  let uri: String
  let headers: NIOHTTP1.HTTPHeaders
  let body: Data
  let port: Int
  let peerCertificateDER: Data?
}

struct LoopbackHTTPResponse: Sendable {
  var status: HTTPResponseStatus
  var headers: NIOHTTP1.HTTPHeaders
  var body: Data
  var holdOpen: Bool

  init(
    status: HTTPResponseStatus = .ok,
    headers: NIOHTTP1.HTTPHeaders = .init(),
    body: Data = Data(),
    holdOpen: Bool = false
  ) {
    self.status = status
    self.headers = headers
    self.body = body
    self.holdOpen = holdOpen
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
  private let scheme: String
  private let recorder: LoopbackRequestRecorder

  private init(port: Int, scheme: String, recorder: LoopbackRequestRecorder) {
    self.port = port
    self.scheme = scheme
    self.recorder = recorder
  }

  var baseURL: String {
    "\(self.scheme)://127.0.0.1:\(self.port)"
  }

  func url(_ path: String) -> String {
    "\(self.baseURL)\(path)"
  }

  var requests: [LoopbackHTTPRequest] {
    self.recorder.snapshot()
  }

  static func withServer<T>(
    maxContentLength: Int = 1 << 16,
    tlsConfiguration: TLSConfiguration? = nil,
    handler: @escaping Handler,
    body: (LoopbackHTTPServer) async throws -> T
  ) async throws -> T {
    let recorder = LoopbackRequestRecorder()
    let channelTracker = LoopbackChannelTracker()
    let sslContext = try tlsConfiguration.map { try NIOSSLContext(configuration: $0) }
    let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .serverChannelOption(.backlog, value: 4)
      .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
      .childChannelInitializer { channel in
        channelTracker.register(channel)
        return channel.eventLoop.makeCompletedFuture {
          if let sslContext {
            try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
          }
          try channel.pipeline.syncOperations.configureHTTPServerPipeline()
          try channel.pipeline.syncOperations.addHandler(
            NIOHTTPServerRequestAggregator(maxContentLength: maxContentLength))
          try channel.pipeline.syncOperations.addHandler(
            LoopbackClosureHandler(recorder: recorder, handler: handler)
          )
        }
      }

    let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
    guard let port = channel.localAddress?.port else {
      try? await channel.close().get()
      await channelTracker.closeAll()
      throw LoopbackHTTPServerError.missingBoundPort
    }
    let server = LoopbackHTTPServer(
      port: port,
      scheme: tlsConfiguration == nil ? "http" : "https",
      recorder: recorder
    )

    let result: Result<T, any Error>
    do {
      result = .success(try await body(server))
    } catch {
      result = .failure(error)
    }
    try? await channel.close().get()
    await channelTracker.closeAll()
    return try result.get()
  }
}

private final class LoopbackChannelTracker: Sendable {
  private struct State {
    var closed = false
    var channels: [ObjectIdentifier: any Channel] = [:]
  }

  private let state = Mutex(State())

  func register(_ channel: any Channel) {
    let id = ObjectIdentifier(channel)
    let shouldClose = self.state.withLock { state -> Bool in
      if state.closed {
        return true
      }
      state.channels[id] = channel
      return false
    }
    if shouldClose {
      channel.close(promise: nil)
      return
    }
    channel.closeFuture.whenComplete { [self] _ in
      self.state.withLock { _ = $0.channels.removeValue(forKey: id) }
    }
  }

  func closeAll() async {
    let active = self.state.withLock { state -> [any Channel] in
      state.closed = true
      let values = Array(state.channels.values)
      state.channels.removeAll()
      return values
    }
    for channel in active {
      try? await channel.close().get()
    }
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
    let peerCertificateDER =
      (try? context.channel.pipeline.syncOperations.nioSSL_peerCertificate())
      .flatMap { try? Data($0.toDERBytes()) }
    let request = LoopbackHTTPRequest(
      method: raw.head.method,
      uri: raw.head.uri,
      headers: raw.head.headers,
      body: bodyData,
      port: port,
      peerCertificateDER: peerCertificateDER
    )
    self.recorder.append(request)

    let response = self.handler(request)
    if response.holdOpen {
      return
    }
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

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    context.close(promise: nil)
  }
}
