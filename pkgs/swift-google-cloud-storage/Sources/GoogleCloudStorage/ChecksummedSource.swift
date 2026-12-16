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
import Synchronization

struct ChunkInfo: Sendable {
  let data: ByteChunk
  let isLast: Bool
  let checksum: String?
}

/// Thread-safe tracker that manages checksum calculators and validation across chunked and streaming uploads.
final class ChecksumTracker: Sendable {
  struct State: Sendable {
    var calculators: [any ChecksumCalculator]
    var bytesHashed: UInt64 = 0
    var finalizedChecksum: String? = nil
    var hasReachedEOF: Bool = false
  }

  private let state: Mutex<State>

  init(calculators: [any ChecksumCalculator]) {
    self.state = Mutex(State(calculators: calculators))
  }

  var bytesHashed: UInt64 {
    state.withLock { $0.bytesHashed }
  }

  var hasDynamicCalculators: Bool {
    state.withLock { s in
      s.calculators.contains { !($0 is ProvidedChecksumCalculator) }
    }
  }

  var hasReachedEOF: Bool {
    state.withLock { $0.hasReachedEOF }
  }

  func markEOF() {
    state.withLock { $0.hasReachedEOF = true }
  }

  /// Returns `true` if at least one dynamic (streaming) checksum calculator can be validated
  /// against a digest reported in `object.checksums`.
  func hasDynamicCalculatorMatching(object: Object) -> Bool {
    let hasServerCRC = object.checksums?.crc32C != nil
    let hasServerMD5 = !(object.checksums?.md5Hash.isEmpty ?? true)
    return state.withLock { s in
      s.calculators.contains { calc in
        (hasServerCRC && calc is CRC32CCalculator)
          || (hasServerMD5 && calc is MD5Calculator)
      }
    }
  }

  func update(data: ByteChunk, startOffset: UInt64) {
    state.withLock { s in
      guard !s.calculators.isEmpty else { return }
      let endOffset = startOffset + UInt64(data.count)
      guard endOffset > s.bytesHashed else { return }

      let unhashedData: ByteChunk
      if startOffset >= s.bytesHashed {
        unhashedData = data
      } else {
        let offsetInChunk = Int(s.bytesHashed - startOffset)
        unhashedData = data.subdata(in: offsetInChunk..<data.count)
      }

      for i in s.calculators.indices {
        s.calculators[i].update(unhashedData)
      }
      s.bytesHashed = endOffset
      s.finalizedChecksum = nil
    }
  }

  func seedCRC32C(seed: UInt32, bytesHashed: UInt64) {
    state.withLock { s in
      s.bytesHashed = bytesHashed
      s.finalizedChecksum = nil
      s.hasReachedEOF = false
      s.calculators = s.calculators.compactMap { calc in
        if calc is CRC32CCalculator {
          return CRC32CCalculator(seed: seed)
        }
        if calc is ProvidedChecksumCalculator {
          return calc
        }
        return nil
      }
    }
  }

  func finalizeChecksum() -> String? {
    state.withLock { s in
      if let existing = s.finalizedChecksum { return existing }
      guard !s.calculators.isEmpty else { return nil }
      let result = s.calculators.map { "\($0.algorithmName)=\($0.finalize())" }.joined(
        separator: ", ")
      s.finalizedChecksum = result
      return result
    }
  }

  func validate(object: Object) throws {
    let snapshot = state.withLock {
      s -> (
        computedCRC: UInt32?,
        computedMD5: Data?,
        providedCRC: String?,
        providedMD5: String?
      ) in
      var computedCRC: UInt32?
      var computedMD5: Data?
      var providedCRC: String?
      var providedMD5: String?
      for calc in s.calculators {
        if let crc = calc as? CRC32CCalculator {
          computedCRC = crc.finalizeCRC32C()
        } else if let md5 = calc as? MD5Calculator {
          computedMD5 = md5.finalizeMD5()
        } else if let provided = calc as? ProvidedChecksumCalculator {
          if provided.algorithmName == "crc32c" {
            providedCRC = provided.value
          } else if provided.algorithmName == "md5" {
            providedMD5 = provided.value
          }
        }
      }
      return (computedCRC, computedMD5, providedCRC, providedMD5)
    }

    if let computedCRC = snapshot.computedCRC, let serverCRC = object.checksums?.crc32C {
      if computedCRC != serverCRC {
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: 200,
          message:
            "Checksum mismatch: calculated CRC32C \(computedCRC) does not match server returned \(serverCRC)"
        )
      }
    }
    if let providedCRC = snapshot.providedCRC, let serverCRC = object.checksums?.crc32C {
      if crc32cFromBase64(providedCRC) != serverCRC {
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: 200,
          message:
            "Checksum mismatch: provided CRC32C \(providedCRC) does not match server returned \(crc32cBase64(serverCRC))"
        )
      }
    }
    if let computedMD5 = snapshot.computedMD5,
      let serverMD5 = object.checksums?.md5Hash, !serverMD5.isEmpty
    {
      if computedMD5 != serverMD5 {
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: 200,
          message:
            "Checksum mismatch: calculated MD5 \(computedMD5.base64EncodedString()) does not match server returned \(serverMD5.base64EncodedString())"
        )
      }
    }
    if let providedMD5 = snapshot.providedMD5,
      let serverMD5 = object.checksums?.md5Hash, !serverMD5.isEmpty
    {
      if Data(base64Encoded: providedMD5) != serverMD5 {
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: 200,
          message:
            "Checksum mismatch: provided MD5 \(providedMD5) does not match server returned \(serverMD5.base64EncodedString())"
        )
      }
    }
  }
}

struct ChecksummedSource<S: WriteObjectSource>: Sendable, AsyncSequence, AsyncIteratorProtocol
where S: Sendable {
  public typealias Element = NIOCore.ByteBuffer

  var source: S
  let options: ChecksumOptions
  private let tracker: ChecksumTracker
  private var nextChunk: ByteChunk? = nil
  private var isInitialized = false
  private var nextChunkOffset: UInt64 = 0
  private var streamLimit: UInt64? = nil
  private var streamChunkSize: Int = 8 * 1024 * 1024
  private var streamBytesRead: UInt64 = 0

  init(source: S, options: ChecksumOptions) {
    self.source = source
    self.options = options
    self.tracker = ChecksumTracker(calculators: options.makeUploadCalculators())
  }

  var bytesHashed: UInt64 {
    tracker.bytesHashed
  }

  /// Reseeds the CRC32C calculator with a running hash seed provided by GCS.
  ///
  /// Because the other hash algorithm used by Cloud Storage (MD5) does not support
  /// intermediate running seeds from GCS, any dynamic non-seedable calculators are discarded
  /// to prevent corruption when `bytesHashed` is rewound.
  mutating func seedCRC32C(seed: UInt32, bytesHashed: UInt64) {
    tracker.seedCRC32C(seed: seed, bytesHashed: bytesHashed)
  }

  /// Direct read without lookahead: reads from `source`, hashes the chunk, and advances offset.
  mutating func read(maxBytes: Int) async throws -> ByteChunk? {
    let chunk: ByteChunk?
    do {
      chunk = try await source.read(maxBytes: maxBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }
    guard let chunk, !chunk.isEmpty else {
      return nil
    }
    let offset = nextChunkOffset
    nextChunkOffset += UInt64(chunk.count)
    tracker.update(data: chunk, startOffset: offset)
    return chunk
  }

  mutating func readChunk(maxBytes: Int) async throws -> ChunkInfo? {
    // If the total size of the source is known, detect `isLast` without lookahead.
    if let total = source.totalSize {
      guard let currentChunk = try await read(maxBytes: maxBytes), !currentChunk.isEmpty else {
        return nil
      }
      let isLast = nextChunkOffset >= total
      let checksumStr = isLast ? finalizeChecksum() : nil
      return ChunkInfo(data: currentChunk, isLast: isLast, checksum: checksumStr)
    }

    // Fallback lookahead for unknown-size streams.
    if !isInitialized {
      do {
        nextChunk = try await source.read(maxBytes: maxBytes)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw WriteObjectError.fromSourceError(error)
      }
      isInitialized = true
    }

    guard let currentChunk = nextChunk, !currentChunk.isEmpty else {
      tracker.markEOF()
      return nil
    }

    let currentChunkOffset = nextChunkOffset
    nextChunkOffset += UInt64(currentChunk.count)

    do {
      nextChunk = try await source.read(maxBytes: maxBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }
    let isLast = nextChunk?.isEmpty ?? true

    tracker.update(data: currentChunk, startOffset: currentChunkOffset)
    if isLast {
      tracker.markEOF()
    }

    let checksumStr = isLast ? finalizeChecksum() : nil
    return ChunkInfo(data: currentChunk, isLast: isLast, checksum: checksumStr)
  }

  mutating func finalizeChecksum() -> String? {
    tracker.finalizeChecksum()
  }

  func hasDynamicCalculatorMatching(object: Object) -> Bool {
    tracker.hasDynamicCalculatorMatching(object: object)
  }

  func validate(object: Object) throws {
    try tracker.validate(object: object)
  }

  /// Configures streaming bounds and chunk size when consumed as an `AsyncSequence`.
  mutating func configureStream(bytesToRead: UInt64? = nil, chunkSize: Int = 8 * 1024 * 1024) {
    self.streamLimit = bytesToRead
    self.streamChunkSize = chunkSize
    self.streamBytesRead = 0
  }

  func makeAsyncIterator() -> Self {
    self
  }

  mutating func next() async throws -> NIOCore.ByteBuffer? {
    try Task.checkCancellation()
    if let limit = streamLimit {
      guard streamBytesRead < limit else { return nil }
      let remaining = limit - streamBytesRead
      let toRead = Int(Swift.min(UInt64(streamChunkSize), remaining))
      guard let chunk = try await read(maxBytes: toRead), !chunk.isEmpty else {
        if streamBytesRead < limit {
          throw WriteObjectError.sourceError(
            WriteObjectSourceError.offsetOutOfBounds(offset: streamBytesRead, size: limit))
        }
        return nil
      }
      guard chunk.count <= toRead else {
        throw WriteObjectError.internalError(
          "Source returned more bytes (\(chunk.count)) than requested (\(toRead))")
      }
      streamBytesRead += UInt64(chunk.count)
      return chunk.byteBuffer
    } else {
      guard let chunk = try await read(maxBytes: streamChunkSize), !chunk.isEmpty else {
        return nil
      }
      return chunk.byteBuffer
    }
  }

  /// Ensures all remaining bytes of a sequential (non-seekable) source have been hashed before
  /// validating an object.
  ///
  /// Hashes any buffered lookahead chunk first, then reads remaining bytes through `totalSize`
  /// (when known) or EOF (when unknown). Returns immediately without I/O when no dynamic
  /// calculators are active or all bytes have already been hashed.
  mutating func hashRemainingBytes() async throws {
    guard tracker.hasDynamicCalculators else {
      return
    }
    if let totalSize = source.totalSize {
      guard tracker.bytesHashed < totalSize else {
        return
      }
      var currentOffset = nextChunkOffset
      var bytesRemaining = totalSize > currentOffset ? totalSize - currentOffset : 0
      let bufferSize: UInt64 = 8 * 1024 * 1024
      while bytesRemaining > 0 {
        try Task.checkCancellation()
        let toRead = Int(Swift.min(bytesRemaining, bufferSize))
        let chunk: ByteChunk?
        do {
          chunk = try await source.read(maxBytes: toRead)
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          throw WriteObjectError.fromSourceError(error)
        }
        guard let chunk, !chunk.isEmpty else {
          throw WriteObjectError.sourceError(
            WriteObjectSourceError.offsetOutOfBounds(offset: totalSize, size: currentOffset))
        }
        let chunkCount = UInt64(chunk.count)
        let effectiveCount = Swift.min(chunkCount, bytesRemaining)
        let effectiveChunk =
          chunkCount > effectiveCount ? chunk.subdata(in: 0..<Int(effectiveCount)) : chunk
        tracker.update(data: effectiveChunk, startOffset: currentOffset)
        currentOffset += effectiveCount
        nextChunkOffset = currentOffset
        bytesRemaining -= effectiveCount
      }
      return
    }

    guard !tracker.hasReachedEOF else {
      return
    }

    if let buffered = nextChunk, !buffered.isEmpty {
      let offset = nextChunkOffset
      nextChunkOffset += UInt64(buffered.count)
      nextChunk = nil
      tracker.update(data: buffered, startOffset: offset)
    }

    let bufferSize = 8 * 1024 * 1024
    while true {
      try Task.checkCancellation()
      let chunk: ByteChunk?
      do {
        chunk = try await source.read(maxBytes: bufferSize)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw WriteObjectError.fromSourceError(error)
      }
      guard let chunk, !chunk.isEmpty else {
        tracker.markEOF()
        return
      }
      let offset = nextChunkOffset
      nextChunkOffset += UInt64(chunk.count)
      tracker.update(data: chunk, startOffset: offset)
    }
  }
}

extension ChecksummedSource where S: SeekableWriteObjectSource {
  /// Repositions the stream offset for subsequent read operations.
  ///
  /// - If `offset > bytesHashed`, catches up checksum computation by reading and hashing
  ///   all bytes from `bytesHashed` up to `offset`.
  /// - If `offset <= bytesHashed` (seeking backward), repositions the underlying source but
  ///   leaves `bytesHashed` unchanged. When the stream is subsequently re-read,
  ///   `updateChecksums` will skip the already-hashed bytes `offset ..< bytesHashed`, preventing
  ///   duplicate accumulation into the hash calculators.
  mutating func seek(to offset: UInt64) async throws {
    nextChunk = nil
    isInitialized = false
    nextChunkOffset = offset
    streamBytesRead = 0

    guard offset > tracker.bytesHashed && tracker.hasDynamicCalculators else {
      do {
        try await source.seek(to: offset)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw WriteObjectError.fromSourceError(error)
      }
      return
    }

    // Catch up checksum calculation from `bytesHashed` to `offset`
    do {
      try await source.seek(to: tracker.bytesHashed)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }
    var currentSeekOffset = tracker.bytesHashed
    var bytesRemaining = offset - tracker.bytesHashed
    let bufferSize: UInt64 = 8 * 1024 * 1024
    while bytesRemaining > 0 {
      try Task.checkCancellation()
      let toRead = Int(Swift.min(bytesRemaining, bufferSize))
      let chunk: ByteChunk?
      do {
        chunk = try await source.read(maxBytes: toRead)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw WriteObjectError.fromSourceError(error)
      }
      guard let chunk, !chunk.isEmpty else {
        throw WriteObjectError.sourceError(
          WriteObjectSourceError.offsetOutOfBounds(offset: offset, size: currentSeekOffset))
      }
      let chunkCount = UInt64(chunk.count)
      let effectiveCount = Swift.min(chunkCount, bytesRemaining)
      let effectiveChunk =
        chunkCount > effectiveCount ? chunk.subdata(in: 0..<Int(effectiveCount)) : chunk
      tracker.update(data: effectiveChunk, startOffset: currentSeekOffset)
      currentSeekOffset += effectiveCount
      bytesRemaining -= effectiveCount
    }
  }

  /// Ensures all bytes of the seekable source have been hashed before validating an object.
  ///
  /// - If `totalSize` is known and `bytesHashed < totalSize`, catches up by reading and hashing
  ///   `bytesHashed ..< totalSize` without re-seeking if all bytes are already hashed.
  /// - If `totalSize` is `nil` and EOF has not yet been observed, seeks to `bytesHashed` and
  ///   reads remaining bytes through EOF.
  mutating func hashRemainingBytes(totalSize: UInt64?) async throws {
    guard tracker.hasDynamicCalculators else {
      return
    }
    if let totalSize {
      guard tracker.bytesHashed < totalSize else {
        return
      }
      try await seek(to: totalSize)
      return
    }

    guard !tracker.hasReachedEOF else {
      return
    }

    let startOffset = tracker.bytesHashed
    nextChunk = nil
    isInitialized = false
    nextChunkOffset = startOffset
    streamBytesRead = 0
    do {
      try await source.seek(to: startOffset)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }

    var currentOffset = startOffset
    let bufferSize = 8 * 1024 * 1024
    while true {
      try Task.checkCancellation()
      let chunk: ByteChunk?
      do {
        chunk = try await source.read(maxBytes: bufferSize)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw WriteObjectError.fromSourceError(error)
      }
      guard let chunk, !chunk.isEmpty else {
        tracker.markEOF()
        return
      }
      tracker.update(data: chunk, startOffset: currentOffset)
      currentOffset += UInt64(chunk.count)
      nextChunkOffset = currentOffset
    }
  }
}
