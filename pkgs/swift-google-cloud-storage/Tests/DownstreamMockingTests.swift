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

// Intentionally uses plain `import GoogleCloudStorage` (NEVER `@testable`) to verify that
// downstream callers can construct, mock, and decorate all new timeout/error APIs using only
// the public API surface.

import Foundation
import GoogleCloudStorage
import GoogleGax
import Synchronization
import Testing

private final class DownstreamMockReadObjectHandle: ReadObjectHandleProtocol, Sendable {
  let storedMetadata: ReadObjectMetadata
  let chunks: [ByteChunk]
  let bodyError: (any Error & Sendable)?
  let cancelCount = Mutex<Int>(0)

  init(
    metadata: ReadObjectMetadata,
    chunks: [ByteChunk] = [],
    bodyError: (any Error & Sendable)? = nil
  ) {
    self.storedMetadata = metadata
    self.chunks = chunks
    self.bodyError = bodyError
  }

  var metadata: ReadObjectMetadata {
    get async throws { storedMetadata }
  }

  var body: any AsyncSequence<ByteChunk, any Error> & Sendable {
    let chunks = self.chunks
    let bodyError = self.bodyError
    return AsyncThrowingStream { continuation in
      for chunk in chunks {
        continuation.yield(chunk)
      }
      if let bodyError {
        continuation.finish(throwing: bodyError)
      } else {
        continuation.finish()
      }
    }
  }

  func cancel() {
    cancelCount.withLock { $0 += 1 }
  }
}

private final class DownstreamForwardingReadObjectHandle: ReadObjectHandleProtocol, Sendable {
  private let inner: any ReadObjectHandleProtocol
  let forwardCancelCount = Mutex<Int>(0)

  init(_ inner: any ReadObjectHandleProtocol) {
    self.inner = inner
  }

  var metadata: ReadObjectMetadata {
    get async throws { try await inner.metadata }
  }

  var body: any AsyncSequence<ByteChunk, any Error> & Sendable {
    let innerBody = inner.body
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          for try await chunk in innerBody {
            continuation.yield(chunk)
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }

  func cancel() {
    forwardCancelCount.withLock { $0 += 1 }
    inner.cancel()
  }
}

private final class DownstreamMockStorageClient: StorageProtocol, Sendable {
  let recordedReadOptions = Mutex<[ReadObjectOptions]>([])
  let recordedWriteOptions = Mutex<[WriteObjectOptions]>([])
  let readHandleFactory:
    @Sendable (String, String, ReadObjectOptions) -> any ReadObjectHandleProtocol
  let writeHandler:
    @Sendable (String, String, WriteObjectOptions) async throws -> GoogleCloudStorage.Object

  init(
    readHandleFactory:
      @escaping @Sendable (
        String, String, ReadObjectOptions
      ) -> any ReadObjectHandleProtocol,
    writeHandler:
      @escaping @Sendable (
        String, String, WriteObjectOptions
      ) async throws -> GoogleCloudStorage.Object
  ) {
    self.readHandleFactory = readHandleFactory
    self.writeHandler = writeHandler
  }

  func writeObject(
    _ source: some WriteObjectSource,
    to bucket: String,
    as objectName: String,
    options: WriteObjectOptions
  ) async throws -> GoogleCloudStorage.Object {
    recordedWriteOptions.withLock { $0.append(options) }
    return try await writeHandler(bucket, objectName, options)
  }

  func writeObject(
    _ source: some SeekableWriteObjectSource,
    to bucket: String,
    as objectName: String,
    options: WriteObjectOptions
  ) async throws -> GoogleCloudStorage.Object {
    recordedWriteOptions.withLock { $0.append(options) }
    return try await writeHandler(bucket, objectName, options)
  }

  func readObject(
    from bucket: String,
    object: String,
    options: ReadObjectOptions
  ) -> any ReadObjectHandleProtocol {
    recordedReadOptions.withLock { $0.append(options) }
    return readHandleFactory(bucket, object, options)
  }
}

private final class DownstreamForwardingStorageClient: StorageProtocol, Sendable {
  private let inner: any StorageProtocol
  let forwardedReadCount = Mutex<Int>(0)
  let forwardedWriteCount = Mutex<Int>(0)

  init(_ inner: any StorageProtocol) {
    self.inner = inner
  }

  func writeObject(
    _ source: some WriteObjectSource,
    to bucket: String,
    as objectName: String,
    options: WriteObjectOptions
  ) async throws -> GoogleCloudStorage.Object {
    forwardedWriteCount.withLock { $0 += 1 }
    return try await inner.writeObject(source, to: bucket, as: objectName, options: options)
  }

  func writeObject(
    _ source: some SeekableWriteObjectSource,
    to bucket: String,
    as objectName: String,
    options: WriteObjectOptions
  ) async throws -> GoogleCloudStorage.Object {
    forwardedWriteCount.withLock { $0 += 1 }
    return try await inner.writeObject(source, to: bucket, as: objectName, options: options)
  }

  func readObject(
    from bucket: String,
    object: String,
    options: ReadObjectOptions
  ) -> any ReadObjectHandleProtocol {
    forwardedReadCount.withLock { $0 += 1 }
    return DownstreamForwardingReadObjectHandle(
      inner.readObject(from: bucket, object: object, options: options))
  }
}

@Suite struct DownstreamMockingTests {
  @Test func mockAndForwardingDecoratorRoundTripOptionsAndStreamedBody() async throws {
    let expectedPayload = Data("downstream-hello".utf8)
    let innerHandle = DownstreamMockReadObjectHandle(
      metadata: ReadObjectMetadata().with {
        $0.bucket = "b"
        $0.name = "o"
        $0.size = UInt64(expectedPayload.count)
      },
      chunks: [ByteChunk(expectedPayload)]
    )
    let mock = DownstreamMockStorageClient(
      readHandleFactory: { _, _, _ in innerHandle },
      writeHandler: { bucket, name, _ in
        GoogleCloudStorage.Object().with {
          $0.bucket = bucket
          $0.name = name
          $0.size = 5
        }
      }
    )
    let decorator = DownstreamForwardingStorageClient(mock)

    let customStall = TransferStallTimeout().with {
      $0.minimumRateBytesPerSecond = 256 * 1024
      $0.timeout = .seconds(45)
    }
    let readOptions = ReadObjectOptions().with {
      $0.attemptTimeout = .seconds(8)
      $0.stallTimeout = customStall
      $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy.withTimeLimit(
        .seconds(30))
    }
    let writeOptions = WriteObjectOptions().with {
      $0.attemptTimeout = .seconds(10)
      $0.stallTimeout = .disabled
      $0.resumePolicy = StorageResumePolicy<WriteObjectDetails>.defaultPolicy.withTimeLimit(
        .seconds(60))
    }

    let handle = decorator.readObject(from: "b", object: "o", options: readOptions)
    let meta = try await handle.metadata
    #expect(meta.size == UInt64(expectedPayload.count))
    var collected = Data()
    for try await chunk in handle.body {
      collected.append(contentsOf: chunk)
    }
    #expect(collected == expectedPayload)
    handle.cancel()

    let obj = try await decorator.writeObject(
      BytesSource(data: Data("12345".utf8)), to: "b", as: "o", options: writeOptions)
    #expect(obj.name == "o")

    #expect(decorator.forwardedReadCount.withLock { $0 } == 1)
    #expect(decorator.forwardedWriteCount.withLock { $0 } == 1)
    #expect(innerHandle.cancelCount.withLock { $0 } == 1)
    #expect(mock.recordedReadOptions.withLock { $0.first?.attemptTimeout } == .seconds(8))
    #expect(mock.recordedReadOptions.withLock { $0.first?.stallTimeout } == customStall)
    #expect(mock.recordedWriteOptions.withLock { $0.first?.attemptTimeout } == .seconds(10))
    #expect(mock.recordedWriteOptions.withLock { $0.first?.stallTimeout } == .disabled)
  }

  @Test func mockAndDecoratorCanConstructAndPropagateTransferStalledError() async throws {
    let stallError = TransferStalledError(
      minimumRateBytesPerSecond: 10 * 1024 * 1024,
      stallTimeout: .seconds(120),
      bytesTransferred: 2048,
      elapsed: .seconds(120)
    )
    let innerHandle = DownstreamMockReadObjectHandle(
      metadata: ReadObjectMetadata(),
      chunks: [ByteChunk(Data("partial".utf8))],
      bodyError: ReadObjectError.resumeFailed(bytesReceived: 7, underlyingError: .io(stallError))
    )
    let mock = DownstreamMockStorageClient(
      readHandleFactory: { _, _, _ in innerHandle },
      writeHandler: { _, _, _ in
        throw WriteObjectError.requestError(.io(stallError))
      }
    )
    let decorator = DownstreamForwardingStorageClient(mock)

    let handle = decorator.readObject(from: "b", object: "o", options: .default)
    do {
      for try await _ in handle.body {}
      Issue.record("Expected ReadObjectError.resumeFailed")
    } catch let error as ReadObjectError {
      guard case .resumeFailed(let bytes, .io(let underlying)) = error else {
        Issue.record("Expected .resumeFailed(_, .io(TransferStalledError)), got \(error)")
        return
      }
      #expect(bytes == 7)
      #expect((underlying as? TransferStalledError) == stallError)
    }

    do {
      _ = try await decorator.writeObject(
        BytesSource(data: Data("x".utf8)), to: "b", as: "o", options: .default)
      Issue.record("Expected WriteObjectError.requestError")
    } catch let error as WriteObjectError {
      guard case .requestError(.io(let underlying)) = error else {
        Issue.record("Expected .requestError(.io(TransferStalledError)), got \(error)")
        return
      }
      #expect((underlying as? TransferStalledError) == stallError)
    }
  }
}
