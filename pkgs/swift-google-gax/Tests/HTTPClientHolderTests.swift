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
import Foundation
import GoogleAuth
@_spi(GoogleCloudInternal) @testable import GoogleGax
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import Synchronization
import Testing

@Suite struct HTTPClientHolderTests {
  private struct TestPayload: Codable, Equatable, Sendable {
    let message: String
  }

  @Test(arguments: [
    HTTPResponseStatus.movedPermanently,
    .found,
    .seeOther,
    .temporaryRedirect,
    .permanentRedirect,
  ])
  func doesNotFollowCrossOriginRedirects(status: HTTPResponseStatus) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let targetHits = RequestCounter()
    var originChannel: (any Channel)? = nil
    var targetChannel: (any Channel)? = nil
    let result: Result<Void, any Error>
    do {
      let boundTarget = try await Self.makeLoopbackServer(group: group) {
        TargetCaptureHandler(counter: targetHits)
      }
      targetChannel = boundTarget
      let targetPort = try #require(boundTarget.localAddress?.port)
      let redirectLocation = "http://127.0.0.1:\(targetPort)/captured"

      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        RedirectResponseHandler(status: status, location: redirectLocation)
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)

      let options = try ClientOptions().with {
        $0.endpoint = "http://127.0.0.1:\(originPort)"
        $0.credentials = try Credentials(configuration: .apiKey("test-secret-api-key"))
        $0.quotaProject = "test-quota-project"
      }
      let client = try _HTTPClient(
        from: options,
        withDefaultEndpoint: "https://example.googleapis.com",
        environment: [:]
      )

      let getRequest = try await client.newRequest(path: "/v1/items", query: [])
      let getResult = await getRequest.rpc(TestPayload.self, timeout: .seconds(10))
      guard case .failure(let getError) = getResult,
        case .http(let getDetails) = getError
      else {
        Issue.record("Expected RequestError.http on GET redirect, got \(getResult)")
        throw TestAssertionFailure()
      }
      #expect(getDetails.statusCode == Int(status.code))
      #expect(getDetails.headers["Location"] == redirectLocation)
      if case .permanent = BaseRetryPolicy.defaultPolicy.onError(
        state: RetryState(idempotent: true),
        error: getError
      ) {
        // Expected: 3xx redirects are not retried.
      } else {
        Issue.record("Expected 3xx error to be permanent under BaseRetryPolicy")
      }

      var postRequest = try await client.newRequest(path: "/v1/items", query: [])
      postRequest.setMethod(.POST)
      try postRequest.setBody(json: TestPayload(message: "secret-request-body"))
      let postResult = await postRequest.rpc(TestPayload.self, timeout: .seconds(10))
      guard case .failure(let postError) = postResult,
        case .http(let postDetails) = postError
      else {
        Issue.record("Expected RequestError.http on POST redirect, got \(postResult)")
        throw TestAssertionFailure()
      }
      #expect(postDetails.statusCode == Int(status.code))
      #expect(postDetails.headers["Location"] == redirectLocation)
      #expect(targetHits.value == 0)
      result = .success(())
    } catch is TestAssertionFailure {
      result = .success(())
    } catch {
      result = .failure(error)
    }

    try? await originChannel?.close().get()
    try? await targetChannel?.close().get()
    switch result {
    case .success:
      try await group.shutdownGracefully()
    case .failure(let error):
      try? await group.shutdownGracefully()
      throw error
    }
  }

  @Test func returns308WithSelfReferencingLocationWithoutCycleError() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let originHits = RequestCounter()
    var originChannel: (any Channel)? = nil
    let result: Result<Void, any Error>
    do {
      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        SelfReferencing308Handler(counter: originHits)
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)
      let sessionURL = "http://127.0.0.1:\(originPort)/upload/session/123"

      let holder = HTTPClientHolder()
      var request = AsyncHTTPClient.HTTPClientRequest(url: sessionURL)
      request.method = .PUT
      request.body = .bytes(ByteBuffer(string: "chunk-data"))

      let response = try await holder.execute(request: request, timeout: .seconds(10))
      #expect(response.status == .permanentRedirect)
      #expect(response.headers.first(name: "Location") == sessionURL)
      #expect(response.headers.first(name: "Range") == "bytes=0-9")
      let body = try await response.body.collect(upTo: 1024)
      #expect(body.readableBytes == 0)
      withExtendedLifetime(holder) {}
      #expect(originHits.value == 1)
      result = .success(())
    } catch {
      result = .failure(error)
    }

    try? await originChannel?.close().get()
    switch result {
    case .success:
      try await group.shutdownGracefully()
    case .failure(let error):
      try? await group.shutdownGracefully()
      throw error
    }
  }

  private static func makeLoopbackServer(
    group: MultiThreadedEventLoopGroup,
    handlerFactory: @escaping @Sendable () -> any ChannelHandler
  ) async throws -> any Channel {
    let bootstrap = ServerBootstrap(group: group)
      .serverChannelOption(.backlog, value: 4)
      .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.configureHTTPServerPipeline()
          try channel.pipeline.syncOperations.addHandler(
            NIOHTTPServerRequestAggregator(maxContentLength: 1 << 16))
          try channel.pipeline.syncOperations.addHandler(handlerFactory())
        }
      }
    return try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
  }
}

private struct TestAssertionFailure: Error {}

private final class RequestCounter: Sendable {
  private let count = Mutex(0)

  func increment() {
    self.count.withLock { $0 += 1 }
  }

  var value: Int {
    self.count.withLock { $0 }
  }
}

private final class RedirectResponseHandler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let status: HTTPResponseStatus
  private let location: String

  init(status: HTTPResponseStatus, location: String) {
    self.status = status
    self.location = location
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let request = self.unwrapInboundIn(data)
    var headers = NIOHTTP1.HTTPHeaders()
    headers.add(name: "Location", value: self.location)
    headers.add(name: "Content-Length", value: "0")
    let head = HTTPResponseHead(
      version: request.head.version,
      status: self.status,
      headers: headers
    )
    context.write(self.wrapOutboundOut(.head(head)), promise: nil)
    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
  }
}

private final class TargetCaptureHandler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let counter: RequestCounter

  init(counter: RequestCounter) {
    self.counter = counter
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let request = self.unwrapInboundIn(data)
    self.counter.increment()
    let payload = Data(#"{"message": "leaked"}"#.utf8)
    var headers = NIOHTTP1.HTTPHeaders()
    headers.add(name: "Content-Type", value: "application/json")
    headers.add(name: "Content-Length", value: "\(payload.count)")
    let head = HTTPResponseHead(version: request.head.version, status: .ok, headers: headers)
    context.write(self.wrapOutboundOut(.head(head)), promise: nil)
    let body = context.channel.allocator.buffer(data: payload)
    context.write(self.wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)
    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
  }
}

private final class SelfReferencing308Handler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let counter: RequestCounter

  init(counter: RequestCounter) {
    self.counter = counter
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let request = self.unwrapInboundIn(data)
    self.counter.increment()
    let port = context.channel.localAddress?.port ?? 0
    let selfURL = "http://127.0.0.1:\(port)\(request.head.uri)"
    var headers = NIOHTTP1.HTTPHeaders()
    headers.add(name: "Location", value: selfURL)
    headers.add(name: "Range", value: "bytes=0-9")
    headers.add(name: "Content-Length", value: "0")
    let head = HTTPResponseHead(
      version: request.head.version,
      status: .permanentRedirect,
      headers: headers
    )
    context.write(self.wrapOutboundOut(.head(head)), promise: nil)
    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
  }
}
