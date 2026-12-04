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

import Crypto
import Foundation
import GoogleAuth
import GoogleCloudStorage
import GoogleGax
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import Synchronization
import Testing

@Suite struct StorageHTTPClientHolderTests {
  private static func sampleCSEK() throws -> CustomerEncryptionKeyOptions {
    try CustomerEncryptionKeyOptions(key: SymmetricKey(data: Data(repeating: 0x42, count: 32)))
  }

  @Test(arguments: [
    HTTPResponseStatus.movedPermanently,
    .found,
    .seeOther,
    .temporaryRedirect,
    .permanentRedirect,
  ])
  func readObjectWithCSEKDoesNotFollowCrossOriginRedirects(
    status: HTTPResponseStatus
  ) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let originHits = RequestCounter()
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
      let redirectLocation = "http://127.0.0.1:\(targetPort)/leaked"

      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        RedirectResponseHandler(status: status, location: redirectLocation, counter: originHits)
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)

      let options = try StorageClientOptions().with {
        $0.connectionPoolSize = 1
        $0.client = try .init().with {
          $0.endpoint = "http://127.0.0.1:\(originPort)"
          $0.credentials = try Credentials(configuration: .anonymous)
        }
      }
      let client = try StorageClient(options)
      let csek = try Self.sampleCSEK()
      let readOptions = ReadObjectOptions().with {
        $0.customerEncryptionKey = csek
      }

      let error = await #expect(throws: ReadObjectError.self) {
        let handle = client.readObject(
          from: "test-bucket",
          object: "secret.bin",
          options: readOptions
        )
        _ = try await handle.metadata
      }
      if case .requestError(.http(let details)) = error {
        #expect(details.statusCode == Int(status.code))
        #expect(details.headers["Location"] == redirectLocation)
      } else {
        Issue.record(
          "Expected ReadObjectError.requestError(.http), got \(String(describing: error))"
        )
      }
      #expect(originHits.value == 1)
      #expect(targetHits.value == 0)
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

  @Test(arguments: [
    HTTPResponseStatus.movedPermanently,
    .found,
    .seeOther,
    .temporaryRedirect,
    .permanentRedirect,
  ])
  func writeObjectWithCSEKDoesNotFollowCrossOriginRedirects(
    status: HTTPResponseStatus
  ) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let originHits = RequestCounter()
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
      let redirectLocation = "http://127.0.0.1:\(targetPort)/leaked"

      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        RedirectResponseHandler(status: status, location: redirectLocation, counter: originHits)
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)

      let options = try StorageClientOptions().with {
        $0.connectionPoolSize = 1
        $0.client = try .init().with {
          $0.endpoint = "http://127.0.0.1:\(originPort)"
          $0.credentials = try Credentials(configuration: .anonymous)
        }
      }
      let client = try StorageClient(options)
      let csek = try Self.sampleCSEK()

      // 1. Single-shot multipart upload.
      let simpleOptions = WriteObjectOptions().with {
        $0.customerEncryptionKey = csek
        $0.resumableUploadThreshold = 1024 * 1024
        $0.checksums = .off
      }
      let simpleError = await #expect(throws: WriteObjectError.self) {
        _ = try await client.writeObject(
          Data("secret-payload".utf8),
          to: "test-bucket",
          as: "secret.bin",
          options: simpleOptions
        )
      }
      if case .requestError(.http(let details)) = simpleError {
        #expect(details.statusCode == Int(status.code))
        #expect(details.headers["Location"] == redirectLocation)
      } else {
        Issue.record(
          "Expected WriteObjectError.requestError(.http), got \(String(describing: simpleError))"
        )
      }
      #expect(originHits.value == 1)

      // 2. Resumable upload session initiation POST.
      let resumableOptions = WriteObjectOptions().with {
        $0.customerEncryptionKey = csek
        $0.resumableUploadThreshold = 0
        $0.checksums = .off
      }
      let resumableError = await #expect(throws: WriteObjectError.self) {
        _ = try await client.writeObject(
          Data("secret-payload".utf8),
          to: "test-bucket",
          as: "secret-resumable.bin",
          options: resumableOptions
        )
      }
      if case .requestError(.http(let details)) = resumableError {
        #expect(details.statusCode == Int(status.code))
        #expect(details.headers["Location"] == redirectLocation)
      } else {
        Issue.record(
          "Expected WriteObjectError.requestError(.http), got \(String(describing: resumableError))"
        )
      }
      #expect(originHits.value == 2)
      #expect(targetHits.value == 0)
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

  @Test func resumableUploadHandles308WithSelfReferencingLocation() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let state = ResumableServerState()
    var originChannel: (any Channel)? = nil
    let result: Result<Void, any Error>
    do {
      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        Resumable308LocationHandler(state: state)
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)

      let options = try StorageClientOptions().with {
        $0.connectionPoolSize = 1
        $0.client = try .init().with {
          $0.endpoint = "http://127.0.0.1:\(originPort)"
          $0.credentials = try Credentials(configuration: .anonymous)
        }
      }
      let client = try StorageClient(options)
      let chunkSize = 256 * 1024
      let payload = Data(repeating: 0xAB, count: chunkSize + 4096)
      let writeOptions = WriteObjectOptions().with {
        $0.resumableUploadThreshold = 0
        $0.chunkSize = chunkSize
        $0.checksums = .off
      }

      let uploaded = try await client.writeObject(
        BytesSource(data: payload),
        to: "test-bucket",
        as: "chunked.bin",
        options: writeOptions
      )
      #expect(uploaded.name == "chunked.bin")
      let snapshot = state.snapshot()
      #expect(snapshot.startCalls == 1)
      #expect(snapshot.chunkCalls == 2)
      #expect(snapshot.totalBytesReceived == payload.count)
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

  @Test(arguments: [
    (HTTPResponseStatus.temporaryRedirect, nil as Int?),
    (.permanentRedirect, nil as Int?),
    (.temporaryRedirect, 256 * 1024 as Int?),
    (.permanentRedirect, 256 * 1024 as Int?),
  ])
  func resumableUploadChunkDoesNotFollowOrSpinOnCrossOriginRedirect(
    status: HTTPResponseStatus,
    chunkSize: Int?
  ) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let state = ResumableServerState()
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
      let redirectLocation = "http://127.0.0.1:\(targetPort)/leaked"

      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        ResumableChunkRedirectHandler(
          state: state,
          chunkStatus: status,
          chunkLocation: redirectLocation
        )
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)

      let options = try StorageClientOptions().with {
        $0.connectionPoolSize = 1
        $0.client = try .init().with {
          $0.endpoint = "http://127.0.0.1:\(originPort)"
          $0.credentials = try Credentials(configuration: .anonymous)
        }
      }
      let client = try StorageClient(options)
      let csek = try Self.sampleCSEK()
      let payload = Data(repeating: 0xCD, count: 4096)
      let writeOptions = WriteObjectOptions().with {
        $0.resumableUploadThreshold = 0
        $0.chunkSize = chunkSize
        $0.customerEncryptionKey = csek
        $0.checksums = .off
      }

      let error = await #expect(throws: WriteObjectError.self) {
        _ = try await client.writeObject(
          BytesSource(data: payload),
          to: "test-bucket",
          as: "redirected-chunk.bin",
          options: writeOptions
        )
      }
      if case .requestError(.http(let details)) = error {
        #expect(details.statusCode == Int(status.code))
        #expect(details.headers["Location"] == redirectLocation)
      } else {
        Issue.record(
          "Expected WriteObjectError.requestError(.http), got \(String(describing: error))"
        )
      }
      let snapshot = state.snapshot()
      #expect(snapshot.startCalls == 1)
      #expect(snapshot.chunkCalls == 1)
      #expect(targetHits.value == 0)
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

  @Test(arguments: [nil as Int?, 256 * 1024 as Int?])
  func resumableUploadFailsFastOnNonAdvancing308WithoutRange(chunkSize: Int?) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let state = ResumableServerState()
    var originChannel: (any Channel)? = nil
    let result: Result<Void, any Error>
    do {
      let boundOrigin = try await Self.makeLoopbackServer(group: group) {
        ResumableChunkRedirectHandler(
          state: state,
          chunkStatus: .permanentRedirect,
          chunkLocation: nil
        )
      }
      originChannel = boundOrigin
      let originPort = try #require(boundOrigin.localAddress?.port)

      let options = try StorageClientOptions().with {
        $0.connectionPoolSize = 1
        $0.client = try .init().with {
          $0.endpoint = "http://127.0.0.1:\(originPort)"
          $0.credentials = try Credentials(configuration: .anonymous)
        }
      }
      let client = try StorageClient(options)
      let payload = Data(repeating: 0xEF, count: 4096)
      let writeOptions = WriteObjectOptions().with {
        $0.resumableUploadThreshold = 0
        $0.chunkSize = chunkSize
        $0.checksums = .off
      }

      let error = await #expect(throws: WriteObjectError.self) {
        _ = try await client.writeObject(
          BytesSource(data: payload),
          to: "test-bucket",
          as: "non-advancing-308.bin",
          options: writeOptions
        )
      }
      if case .unexpectedServerResponse(let statusCode, _) = error {
        #expect(statusCode == 308)
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(308), got \(String(describing: error))"
        )
      }
      let snapshot = state.snapshot()
      #expect(snapshot.startCalls == 1)
      #expect(snapshot.chunkCalls == 1)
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
            NIOHTTPServerRequestAggregator(maxContentLength: 1 << 20))
          try channel.pipeline.syncOperations.addHandler(handlerFactory())
        }
      }
    return try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
  }
}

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
  private let counter: RequestCounter

  init(status: HTTPResponseStatus, location: String, counter: RequestCounter) {
    self.status = status
    self.location = location
    self.counter = counter
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let request = self.unwrapInboundIn(data)
    self.counter.increment()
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
    let payload = Data(#"{"name": "leaked"}"#.utf8)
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

private final class ResumableServerState: Sendable {
  struct Snapshot: Sendable {
    var startCalls = 0
    var chunkCalls = 0
    var totalBytesReceived = 0
  }

  private let state = Mutex(Snapshot())

  func recordStart() {
    self.state.withLock { $0.startCalls += 1 }
  }

  func recordChunk(bytes: Int) -> (chunkCall: Int, totalBytes: Int) {
    self.state.withLock {
      $0.chunkCalls += 1
      $0.totalBytesReceived += bytes
      return ($0.chunkCalls, $0.totalBytesReceived)
    }
  }

  func snapshot() -> Snapshot {
    self.state.withLock { $0 }
  }
}

private final class Resumable308LocationHandler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let state: ResumableServerState

  init(state: ResumableServerState) {
    self.state = state
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let request = self.unwrapInboundIn(data)
    let port = context.channel.localAddress?.port ?? 0
    let sessionURL =
      "http://127.0.0.1:\(port)/upload/storage/v1/b/test-bucket/o?upload_id=session-123"

    if request.head.method == .POST {
      self.state.recordStart()
      var headers = NIOHTTP1.HTTPHeaders()
      headers.add(name: "Location", value: sessionURL)
      headers.add(name: "Content-Length", value: "0")
      let head = HTTPResponseHead(version: request.head.version, status: .ok, headers: headers)
      context.write(self.wrapOutboundOut(.head(head)), promise: nil)
      context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
      return
    }

    let bodyLength = request.body?.readableBytes ?? 0
    let (chunkCall, totalBytes) = self.state.recordChunk(bytes: bodyLength)
    if chunkCall == 1 {
      // Echo the same session URI in `Location` on `308 Resume Incomplete`. With redirects
      // enabled, `AsyncHTTPClient` treated this as RFC 7538 `308 Permanent Redirect` and threw
      // `HTTPClientError.redirectCycleDetected`.
      var headers = NIOHTTP1.HTTPHeaders()
      headers.add(name: "Location", value: sessionURL)
      headers.add(name: "Range", value: "bytes=0-\(totalBytes - 1)")
      headers.add(name: "Content-Length", value: "0")
      let head = HTTPResponseHead(
        version: request.head.version,
        status: .permanentRedirect,
        headers: headers
      )
      context.write(self.wrapOutboundOut(.head(head)), promise: nil)
      context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
      return
    }

    let payload = Data(#"{"name": "chunked.bin", "bucket": "test-bucket"}"#.utf8)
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

private final class ResumableChunkRedirectHandler: ChannelInboundHandler {
  typealias InboundIn = NIOHTTPServerRequestFull
  typealias OutboundOut = HTTPServerResponsePart

  private let state: ResumableServerState
  private let chunkStatus: HTTPResponseStatus
  private let chunkLocation: String?

  init(
    state: ResumableServerState,
    chunkStatus: HTTPResponseStatus,
    chunkLocation: String?
  ) {
    self.state = state
    self.chunkStatus = chunkStatus
    self.chunkLocation = chunkLocation
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let request = self.unwrapInboundIn(data)
    let port = context.channel.localAddress?.port ?? 0
    let sessionURL =
      "http://127.0.0.1:\(port)/upload/storage/v1/b/test-bucket/o?upload_id=session-redirect"

    if request.head.method == .POST {
      self.state.recordStart()
      var headers = NIOHTTP1.HTTPHeaders()
      headers.add(name: "Location", value: sessionURL)
      headers.add(name: "Content-Length", value: "0")
      let head = HTTPResponseHead(version: request.head.version, status: .ok, headers: headers)
      context.write(self.wrapOutboundOut(.head(head)), promise: nil)
      context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
      return
    }

    let bodyLength = request.body?.readableBytes ?? 0
    _ = self.state.recordChunk(bytes: bodyLength)
    var headers = NIOHTTP1.HTTPHeaders()
    if let chunkLocation = self.chunkLocation {
      headers.add(name: "Location", value: chunkLocation)
    }
    headers.add(name: "Content-Length", value: "0")
    let head = HTTPResponseHead(
      version: request.head.version,
      status: self.chunkStatus,
      headers: headers
    )
    context.write(self.wrapOutboundOut(.head(head)), promise: nil)
    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
  }
}
