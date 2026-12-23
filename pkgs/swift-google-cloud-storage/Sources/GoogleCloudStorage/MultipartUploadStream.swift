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
@_spi(GoogleCloudInternal) import GoogleGax
import NIOCore

/// Holds the prepared MultipartUploadStream and optional calculated checksum header.
struct PreparedMultipartUpload: Sendable {
  let stream: MultipartUploadStream
  let checksum: String?
}

/// An AsyncSequence that frames a WriteObjectSource with multipart/related boundaries on the fly.
struct MultipartUploadStream: AsyncSequence, Sendable {
  typealias Element = NIOCore.ByteBuffer

  static let defaultChunkSize = 2 * 1024 * 1024

  var source: any WriteObjectSource
  let boundary: String
  let metadataJson: Data
  let contentType: String
  let totalSize: UInt64
  let chunkSize: Int

  init(
    source: any WriteObjectSource,
    boundary: String,
    metadataJson: Data,
    contentType: String,
    totalSize: UInt64,
    chunkSize: Int = Self.defaultChunkSize
  ) throws {
    try Self.validateContentType(contentType)
    self.source = source
    self.boundary = boundary
    self.metadataJson = metadataJson
    self.contentType = contentType
    self.totalSize = totalSize
    self.chunkSize = chunkSize
  }

  /// Validates that `contentType` contains no CR (`0x0D`), LF (`0x0A`), or NUL (`0x00`) bytes
  /// that could inject MIME headers or terminate the multipart header block prematurely.
  static func validateContentType(_ contentType: String) throws {
    guard
      !contentType.utf8.contains(where: {
        $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") || $0 == 0
      })
    else {
      throw WriteObjectError.invalidArgument(
        "Multipart upload Content-Type must not contain CR, LF, or NUL bytes."
      )
    }
  }

  /// Rewinds the underlying source to offset 0 if it is seekable.
  mutating func rewind() async throws {
    if var seekable = source as? (any SeekableWriteObjectSource) {
      do {
        try await seekable.seek(to: 0)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw try WriteObjectError.fromSourceError(error)
      }
      source = seekable
    }
  }

  /// Computes the exact Content-Length for the multipart request body.
  var bodyLength: UInt64 {
    let preambleLen =
      "--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8.count
      + metadataJson.count
      + "\r\n--\(boundary)\r\nContent-Type: \(contentType)\r\n\r\n".utf8.count
    let epilogueLen = "\r\n--\(boundary)--\r\n".utf8.count
    return UInt64(preambleLen) + totalSize + UInt64(epilogueLen)
  }

  /// Prepares a write object source for a simple multipart upload by calculating or extracting the `x-goog-hash` header.
  ///
  /// The GCS JSON API simple upload endpoint requires the `x-goog-hash` header to be sent in the initial HTTP request
  /// headers before the request body is received. This helper computes or extracts the required checksum, prepares
  /// the source for streaming, and constructs the `MultipartUploadStream`.
  static func prepare(
    source: any WriteObjectSource,
    boundary: String,
    metadataJson: Data,
    contentType: String,
    totalSize: UInt64,
    options: ChecksumOptions,
    chunkSize: Int = Self.defaultChunkSize
  ) async throws -> PreparedMultipartUpload {
    try Self.validateContentType(contentType)

    var calculators = options.makeUploadCalculators()
    var preparedSource: any WriteObjectSource = source

    // Only inspect/read the source if automatic checksum computation is needed.
    let autoCalculators = calculators.filter { !($0 is ProvidedChecksumCalculator) }
    do {
      if var seekable = source as? (any SeekableWriteObjectSource) {
        if !autoCalculators.isEmpty {
          while let chunk = try await seekable.read(maxBytes: chunkSize) {
            for i in calculators.indices {
              calculators[i].update(chunk)
            }
          }
        }
        try await seekable.seek(to: 0)
        preparedSource = seekable
      } else if !autoCalculators.isEmpty {
        var nonSeekable = source
        var buffer = NIOCore.ByteBuffer()
        while let chunk = try await nonSeekable.read(maxBytes: chunkSize) {
          for i in calculators.indices {
            calculators[i].update(chunk)
          }
          var nio = chunk.byteBuffer
          buffer.writeBuffer(&nio)
        }
        preparedSource = BytesSource(buffer: ByteChunk(buffer))
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw try WriteObjectError.fromSourceError(error)
    }

    let checksum =
      calculators.isEmpty
      ? nil
      : calculators.map { "\($0.algorithmName)=\($0.finalize())" }.joined(separator: ", ")

    let stream = try MultipartUploadStream(
      source: preparedSource,
      boundary: boundary,
      metadataJson: metadataJson,
      contentType: contentType,
      totalSize: totalSize,
      chunkSize: chunkSize
    )
    return PreparedMultipartUpload(stream: stream, checksum: checksum)
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    private enum State {
      case preamble
      case body
      case epilogue
      case done
    }

    private var state: State = .preamble
    private var source: any WriteObjectSource
    private let boundary: String
    private let metadataJson: Data
    private let contentType: String
    private let totalSize: UInt64
    private let chunkSize: Int
    private var bytesYielded: UInt64 = 0

    init(
      source: any WriteObjectSource,
      boundary: String,
      metadataJson: Data,
      contentType: String,
      totalSize: UInt64,
      chunkSize: Int
    ) {
      self.source = source
      self.boundary = boundary
      self.metadataJson = metadataJson
      self.contentType = contentType
      self.totalSize = totalSize
      self.chunkSize = chunkSize
    }

    mutating func next() async throws -> NIOCore.ByteBuffer? {
      switch state {
      case .preamble:
        state = .body
        let preamble = "--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n"
        let middle = "\r\n--\(boundary)\r\nContent-Type: \(contentType)\r\n\r\n"
        let capacity = preamble.utf8.count + metadataJson.count + middle.utf8.count
        var buffer = ByteBufferAllocator().buffer(capacity: capacity)
        buffer.writeString(preamble)
        buffer.writeBytes(metadataJson)
        buffer.writeString(middle)
        return buffer

      case .body:
        let chunk: ByteChunk?
        do {
          chunk = try await source.read(maxBytes: chunkSize)
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          throw try WriteObjectError.fromSourceError(error)
        }
        if let chunk = chunk, !chunk.isEmpty {
          bytesYielded += UInt64(chunk.count)
          return chunk.byteBuffer
        }
        if bytesYielded < totalSize {
          throw WriteObjectError.internalError("Failed to read data from source")
        }
        state = .epilogue
        return try await next()

      case .epilogue:
        state = .done
        let epilogue = "\r\n--\(boundary)--\r\n"
        var buffer = ByteBufferAllocator().buffer(capacity: epilogue.utf8.count)
        buffer.writeString(epilogue)
        return buffer

      case .done:
        return nil
      }
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(
      source: source,
      boundary: boundary,
      metadataJson: metadataJson,
      contentType: contentType,
      totalSize: totalSize,
      chunkSize: chunkSize
    )
  }
}
