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
// See the License for theing specific language governing permissions and
// limitations under the License.

import Crypto
import Foundation
import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import NIOCore
import Synchronization
import Testing

@Suite struct ChecksumTests {
  @Test func testChecksummedSourceCRC32C() async throws {
    let data1 = Data("Hello, ".utf8)
    let data2 = Data("World!".utf8)
    let combinedData = data1 + data2

    let source = BytesSource(data: combinedData)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: .auto))

    // Read first chunk
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk1 != nil)
    #expect(chunk1!.data == ByteChunk(data1))
    #expect(chunk1!.isLast == false)
    #expect(chunk1!.checksum == nil)

    // Read second chunk
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk2 != nil)
    #expect(chunk2!.data == ByteChunk(data2))
    #expect(chunk2!.isLast == true)
    #expect(chunk2!.checksum != nil)

    // Expected checksum for "Hello, World!"
    #expect(chunk2!.checksum == "crc32c=TVUQaA==")
  }

  @Test func testChecksummedSourceMD5() async throws {
    let data1 = Data("Hello, ".utf8)
    let data2 = Data("World!".utf8)
    let combinedData = data1 + data2

    let source = BytesSource(data: combinedData)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: nil, md5: .auto))

    // Read first chunk
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk1 != nil)
    #expect(chunk1!.data == ByteChunk(data1))
    #expect(chunk1!.isLast == false)
    #expect(chunk1!.checksum == nil)

    // Read second chunk
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk2 != nil)
    #expect(chunk2!.data == ByteChunk(data2))
    #expect(chunk2!.isLast == true)
    #expect(chunk2!.checksum != nil)

    // Expected checksum for "Hello, World!"
    #expect(chunk2!.checksum == "md5=ZajifYh5KDgxtmS9i38K1A==")
  }

  @Test func testSimpleUploadChecksumMismatch() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data("Small payload".utf8)
    let source = BytesSource(data: data)

    let uploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    let errorMessage =
      "Provided CRC32C \"invalid_crc\" doesn't match calculated CRC32C \"valid_crc\""
    registry.register(
      response: .success(
        statusCode: 400, data: Data(errorMessage.utf8),
        headers: nil),
      for: uploadUrl)

    let options = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = registry.endpoint
        $0.credentials = try! Credentials(configuration: .anonymous)
      }
    }

    let client = try StorageClient(options, mock: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.checksums = ChecksumOptions(crc32c: .auto)
    }

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: uploadOptions)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 400)
      #expect(String(data: details.payload, encoding: .utf8) == errorMessage)
    } else {
      Issue.record("Expected .requestError(.http), got \(String(describing: error))")
    }
  }

  @Test func testResumableUploadChecksumMismatch() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)  // 10MB to trigger resumable upload
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-id")

    let errorMessage = "Provided MD5 \"invalid_md5\" doesn't match calculated MD5 \"valid_md5\""

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 400, data: Data(errorMessage.utf8),
        headers: nil),
      for: chunkUrl)

    let options = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = registry.endpoint
        $0.credentials = try! Credentials(configuration: .anonymous)
      }
    }

    let client = try StorageClient(options, mock: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.checksums = ChecksumOptions(crc32c: nil, md5: .auto)
    }

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: uploadOptions)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 400)
      #expect(String(data: details.payload, encoding: .utf8) == errorMessage)
    } else {
      Issue.record("Expected .requestError(.http), got \(String(describing: error))")
    }
  }

  @Test func testChecksummedSourceMultipleAuto() async throws {
    let data1 = Data("Hello, ".utf8)
    let data2 = Data("World!".utf8)
    let combinedData = data1 + data2

    let source = BytesSource(data: combinedData)
    let checksums = ChecksumOptions(crc32c: .auto, md5: .auto)
    var checksummedSource = ChecksummedSource(source: source, options: checksums)

    _ = try await checksummedSource.readChunk(maxBytes: 7)
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 7)

    #expect(chunk2 != nil)
    #expect(chunk2!.isLast == true)
    #expect(chunk2!.checksum == "crc32c=TVUQaA==, md5=ZajifYh5KDgxtmS9i38K1A==")
  }

  @Test func testChecksummedSourceUserProvidedValues() async throws {
    let source = BytesSource(data: Data("Some data".utf8))
    let checksums = ChecksumOptions(crc32c: "PRE_CRC", md5: "PRE_MD5")
    var checksummedSource = ChecksummedSource(source: source, options: checksums)

    let chunk = try await checksummedSource.readChunk(maxBytes: 100)

    #expect(chunk != nil)
    #expect(chunk!.isLast == true)
    #expect(chunk!.checksum == "crc32c=PRE_CRC, md5=PRE_MD5")
  }

  @Test func testChecksummedSourceUserProvidedUInt32() async throws {
    let source = BytesSource(data: Data("Hello, World!".utf8))
    // 0x4D551068 (big-endian [0x4D, 0x55, 0x10, 0x68]) encodes to "TVUQaA=="
    let checksumsLiteral = ChecksumOptions(crc32c: 0x4D551068)
    #expect(checksumsLiteral.crc32c == .value("TVUQaA=="))

    var checksummedSource = ChecksummedSource(source: source, options: checksumsLiteral)
    let chunk = try await checksummedSource.readChunk(maxBytes: 100)

    #expect(chunk != nil)
    #expect(chunk!.isLast == true)
    #expect(chunk!.checksum == "crc32c=TVUQaA==")
  }

  @Test func testChecksummedSourceMixedAutoAndUserProvided() async throws {
    let data = Data("Hello, World!".utf8)
    let source = BytesSource(data: data)
    let checksums = ChecksumOptions(crc32c: .auto, md5: "CUSTOM_MD5")
    var checksummedSource = ChecksummedSource(source: source, options: checksums)

    let chunk = try await checksummedSource.readChunk(maxBytes: 100)

    #expect(chunk != nil)
    #expect(chunk!.isLast == true)
    #expect(chunk!.checksum == "crc32c=TVUQaA==, md5=CUSTOM_MD5")
  }

  /// Tests that a non-seekable WriteObjectSource can be wrapped in ChecksummedSource and streamed cleanly.
  @Test func testChecksummedSourceNonSeekableSourceStreaming() async throws {
    struct NonSeekableSource: WriteObjectSource {
      let data: Data
      private var readCompleted = false
      init(data: Data) { self.data = data }
      var totalSize: UInt64? { UInt64(data.count) }
      mutating func read(maxBytes: Int) async throws -> ByteChunk? {
        if readCompleted { return nil }
        readCompleted = true
        return ByteChunk(data)
      }
    }

    let data = Data("streaming non-seekable data".utf8)
    let source = NonSeekableSource(data: data)
    var checksummedSource = ChecksummedSource(source: source, options: .default)

    let chunk = try await checksummedSource.readChunk(maxBytes: 100)
    #expect(chunk != nil)
    #expect(chunk?.data == ByteChunk(data))
    #expect(chunk?.isLast == true)
    #expect(chunk?.checksum != nil)
  }

  /// Tests seeking backwards does not re-hash previously hashed bytes or corrupt the final checksum.
  @Test func testChecksummedSourceSeekBackwardsDoesNotDuplicateHashes() async throws {
    let data = Data("Hello, World!".utf8)  // CRC32C: TVUQaA==
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: .auto))

    // 1. Seek forward to byte 7 ("Hello, ") -> bytesHashed becomes 7
    try await checksummedSource.seek(to: 7)

    // 2. Seek backward to byte 0 -> should NOT reset bytesHashed (remains 7)
    try await checksummedSource.seek(to: 0)

    // 3. Read entire file from byte 0 to EOF
    var allData = Data()
    var finalChecksum: String? = nil
    while let chunk = try await checksummedSource.readChunk(maxBytes: 5) {
      allData.append(contentsOf: chunk.data)
      if chunk.isLast {
        finalChecksum = chunk.checksum
      }
    }

    #expect(allData == data)
    #expect(finalChecksum == "crc32c=TVUQaA==")
  }

  /// Tests seeking forward incrementally from an intermediate offset.
  @Test func testChecksummedSourceSeekForwardFromIntermediateOffset() async throws {
    let data = Data("Hello, World!".utf8)  // CRC32C: TVUQaA==
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: .auto))

    // 1. Seek to byte 3 -> hashes 0..<3
    try await checksummedSource.seek(to: 3)

    // 2. Seek forward to byte 7 ("Hello, ") -> hashes 3..<7 without re-hashing 0..<3
    try await checksummedSource.seek(to: 7)

    // 3. Read remaining chunks 7..<13 to EOF
    var remainingData = Data()
    var finalChecksum: String? = nil
    while let chunk = try await checksummedSource.readChunk(maxBytes: 5) {
      remainingData.append(contentsOf: chunk.data)
      if chunk.isLast {
        finalChecksum = chunk.checksum
      }
    }

    #expect(remainingData == Data("World!".utf8))
    #expect(finalChecksum == "crc32c=TVUQaA==")
  }

  @Test func testCRC32CCalculator() {
    var calculator = CRC32CCalculator()
    #expect(calculator.algorithmName == "crc32c")

    let data1 = Data("Hello, ".utf8)
    let data2 = Data("World!".utf8)
    calculator.update(data1)
    calculator.update(data2)
    #expect(calculator.finalize() == "TVUQaA==")
  }

  @Test func testCRC32CBase64RoundTripAndInvalidInputs() {
    let values: [UInt32] = [0, 1, 0x1234_5678, 0x4D55_1068, UInt32.max]
    for value in values {
      let encoded = crc32cBase64(value)
      #expect(crc32cFromBase64(encoded) == value)
    }
    #expect(crc32cFromBase64("TVUQaA==") == 0x4D55_1068)
    #expect(crc32cFromBase64("") == nil)
    #expect(crc32cFromBase64("not-valid-base64!!!") == nil)
    // 3 bytes ("abc") and 5 bytes ("abcde") should fail the 4-byte check
    #expect(crc32cFromBase64(Data([1, 2, 3]).base64EncodedString()) == nil)
    #expect(crc32cFromBase64(Data([1, 2, 3, 4, 5]).base64EncodedString()) == nil)
  }

  @Test func testCRC32CCalculatorSeeded() {
    let part1 = Data("Hello, ".utf8)
    let part2 = Data("World!".utf8)
    let seed = _CRC32C.compute(part1)

    var calc = CRC32CCalculator(seed: seed)
    calc.update(part2)
    #expect(calc.finalize() == "TVUQaA==")
  }

  @Test func testMD5Calculator() {
    var calculator = MD5Calculator()
    #expect(calculator.algorithmName == "md5")

    let data1 = Data("Hello, ".utf8)
    let data2 = Data("World!".utf8)
    calculator.update(data1)
    calculator.update(data2)
    #expect(calculator.finalize() == "ZajifYh5KDgxtmS9i38K1A==")
  }

  @Test func testProvidedChecksumCalculator() {
    var rawCalc = ProvidedChecksumCalculator(algorithmName: "crc32c", value: "TVUQaA==")
    #expect(rawCalc.algorithmName == "crc32c")
    rawCalc.update(Data("ignored data".utf8))
    #expect(rawCalc.finalize() == "TVUQaA==")

    // Prefixed value gets cleaned
    let prefixedCalc = ProvidedChecksumCalculator(algorithmName: "md5", value: "md5=custom_md5==")
    #expect(prefixedCalc.algorithmName == "md5")
    #expect(prefixedCalc.finalize() == "custom_md5==")
  }

  @Test func testMakeUploadCalculators() {
    let options = ChecksumOptions(crc32c: .auto, md5: .value("user_md5=="))
    var calcs = options.makeUploadCalculators()
    #expect(calcs.count == 2)
    #expect(calcs[0] is CRC32CCalculator)
    #expect(calcs[1] is ProvidedChecksumCalculator)

    let testData = Data("Hello, World!".utf8)
    for i in calcs.indices {
      calcs[i].update(testData)
    }

    let header = calcs.map { "\($0.algorithmName)=\($0.finalize())" }.joined(separator: ", ")
    #expect(header == "crc32c=TVUQaA==, md5=user_md5==")
  }

  /// Tests that rewinding ChecksummedSource during simulated chunk retry preserves correct CRC32C checksum.
  @Test func testChecksummedSourceRewindAndReReadMatchesDirectHashCRC32C() async throws {
    let data = Data("Hello, World!".utf8)  // CRC32C: TVUQaA==
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: .auto))

    // 1. Read chunk 1: 5 bytes ("Hello")
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk1?.data == ByteChunk(Data("Hello".utf8)))
    #expect(chunk1?.isLast == false)

    // 2. Read chunk 2: 5 bytes (", Wor") -> bytesHashed becomes 10
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk2?.data == ByteChunk(Data(", Wor".utf8)))
    #expect(chunk2?.isLast == false)

    // 3. Simulate upload failure of chunk 2: rewind to offset 5
    try await checksummedSource.seek(to: 5)

    // 4. Re-read chunk 2 from offset 5: 5 bytes (", Wor") -> should be skipped by updateChecksums
    let chunk2Retry = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk2Retry?.data == ByteChunk(Data(", Wor".utf8)))
    #expect(chunk2Retry?.isLast == false)

    // 5. Read final chunk 3: 3 bytes ("ld!") -> bytesHashed becomes 13
    let chunk3 = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk3?.data == ByteChunk(Data("ld!".utf8)))
    #expect(chunk3?.isLast == true)
    #expect(chunk3?.checksum == "crc32c=TVUQaA==")
  }

  /// Tests that rewinding ChecksummedSource during simulated chunk retry preserves correct MD5 checksum.
  @Test func testChecksummedSourceRewindAndReReadMatchesDirectHashMD5() async throws {
    let data = Data("Hello, World!".utf8)  // MD5: ZajifYh5KDgxtmS9i38K1A==
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: nil, md5: .auto))

    // 1. Read chunk 1: 5 bytes ("Hello")
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk1?.data == ByteChunk(Data("Hello".utf8)))
    #expect(chunk1?.isLast == false)

    // 2. Read chunk 2: 5 bytes (", Wor") -> bytesHashed becomes 10
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk2?.data == ByteChunk(Data(", Wor".utf8)))
    #expect(chunk2?.isLast == false)

    // 3. Simulate upload failure of chunk 2: rewind to offset 5
    try await checksummedSource.seek(to: 5)

    // 4. Re-read chunk 2 from offset 5: 5 bytes (", Wor")
    let chunk2Retry = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk2Retry?.data == ByteChunk(Data(", Wor".utf8)))
    #expect(chunk2Retry?.isLast == false)

    // 5. Read final chunk 3: 3 bytes ("ld!") -> bytesHashed becomes 13
    let chunk3 = try await checksummedSource.readChunk(maxBytes: 5)
    #expect(chunk3?.data == ByteChunk(Data("ld!".utf8)))
    #expect(chunk3?.isLast == true)
    #expect(chunk3?.checksum == "md5=ZajifYh5KDgxtmS9i38K1A==")
  }

  /// Tests that rewinding with unaligned chunk boundaries correctly slices unhashed data.
  @Test func testChecksummedSourceRewindWithUnalignedChunkSizes() async throws {
    let data = Data((0..<100).map { UInt8($0) })
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: .auto))

    // 1. Read first 30 bytes: 0..<30 -> bytesHashed becomes 30
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 30)
    #expect(chunk1?.data.count == 30)

    // 2. Rewind to byte 15
    try await checksummedSource.seek(to: 15)

    // 3. Read 40 bytes: 15..<55 -> bytes 15..<30 skipped, bytes 30..<55 hashed -> bytesHashed becomes 55
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 40)
    #expect(chunk2?.data.count == 40)

    // 4. Read chunk 3: 40 bytes (55..<95)
    let chunk3 = try await checksummedSource.readChunk(maxBytes: 40)
    #expect(chunk3?.data.count == 40)
    #expect(chunk3?.isLast == false)

    // 5. Read final chunk 4: remaining 5 bytes (95..<100)
    let chunk4 = try await checksummedSource.readChunk(maxBytes: 40)
    #expect(chunk4?.data.count == 5)
    #expect(chunk4?.isLast == true)

    var calc = CRC32CCalculator()
    calc.update(data)
    let expectedCRC = calc.finalize()
    #expect(chunk4?.checksum == "crc32c=\(expectedCRC)")
  }

  /// Tests that seedCRC32C discards non-seedable dynamic calculators (like MD5) when rolling back bytesHashed.
  @Test func testChecksummedSourceSeedCRC32CDiscardsNonSeedableCalculators() async throws {
    let part1 = Data("Hello, ".utf8)
    let part2 = Data("World!".utf8)
    let fullData = part1 + part2
    let source = BytesSource(data: fullData)

    let checksums = ChecksumOptions(crc32c: .auto, md5: .auto)
    var checksummedSource = ChecksummedSource(source: source, options: checksums)

    // Read first chunk (7 bytes: "Hello, ") -> both CRC32C and MD5 hash 0..<7
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk1?.data == ByteChunk(part1))

    // Server acknowledges commit at byte 7 with running CRC32C seed
    let seed = _CRC32C.compute(part1)
    checksummedSource.seedCRC32C(seed: seed, bytesHashed: 7)

    // Read second chunk (6 bytes: "World!")
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk2?.data == ByteChunk(part2))
    #expect(chunk2?.isLast == true)

    // MD5 was discarded because it cannot be safely reseeded; only CRC32C remains
    #expect(chunk2?.checksum == "crc32c=TVUQaA==")
  }

  /// Tests that seedCRC32C discards MD5 even when no CRC32C calculator is present.
  @Test func testChecksummedSourceSeedCRC32CDiscardsMD5WhenCRC32CNotPresent() async throws {
    let part1 = Data("Hello, ".utf8)
    let part2 = Data("World!".utf8)
    let fullData = part1 + part2
    let source = BytesSource(data: fullData)

    var checksummedSource = ChecksummedSource(
      source: source, options: ChecksumOptions(crc32c: nil, md5: .auto))

    // Read first chunk (7 bytes: "Hello, ") -> MD5 hashes 0..<7
    let chunk1 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk1?.data == ByteChunk(part1))

    // Calling seedCRC32C discards the MD5 calculator even though there is no CRC32C calculator
    checksummedSource.seedCRC32C(seed: 12345, bytesHashed: 7)

    // Read second chunk (6 bytes: "World!")
    let chunk2 = try await checksummedSource.readChunk(maxBytes: 7)
    #expect(chunk2?.data == ByteChunk(part2))
    #expect(chunk2?.isLast == true)

    // All dynamic calculators were discarded, and no CRC32C was added; checksum is nil
    #expect(chunk2?.checksum == nil)
  }

  /// Tests that ChecksummedSource functions directly as an AsyncSequence yielding ByteBuffers.
  @Test func testChecksummedSourceAsyncSequenceStreaming() async throws {
    let message = "The quick brown fox jumps over the lazy dog"
    let data = Data(message.utf8)
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(source: source, options: .default)
    checksummedSource.configureStream(bytesToRead: UInt64(data.count), chunkSize: 10)

    var accumulated = Data()
    for try await buffer in checksummedSource {
      accumulated.append(contentsOf: buffer.readableBytesView)
    }

    #expect(accumulated == data)
    #expect(checksummedSource.finalizeChecksum() != nil)

    // Validation against matching CRC32C should succeed
    var calc = CRC32CCalculator()
    calc.update(ByteChunk(data))
    let expectedCRC = calc.finalizeCRC32C()
    let checksums = ObjectChecksums().with {
      $0.crc32C = expectedCRC
    }
    let object = Object().with {
      $0.checksums = checksums
    }
    #expect(throws: Never.self) {
      try checksummedSource.validate(object: object)
    }
  }

  /// Tests that ChecksummedSource as AsyncSequence throws offsetOutOfBounds if source ends early.
  @Test func testChecksummedSourceAsyncSequencePrematureEOFThrows() async throws {
    let data = Data("short".utf8)
    let source = BytesSource(data: data)
    var checksummedSource = ChecksummedSource(source: source, options: .default)
    checksummedSource.configureStream(bytesToRead: 100, chunkSize: 10)

    await #expect(throws: WriteObjectError.self) {
      for try await _ in checksummedSource {}
    }
  }

  /// Tests that ChecksummedSource throws an internal error if the source returns more bytes than requested.
  @Test func testChecksummedSourceAsyncSequenceSourceExceedsMaxBytesThrows() async throws {
    struct OverproducingSource: WriteObjectSource {
      var totalSize: UInt64? = 100
      mutating func read(maxBytes: Int) async throws -> ByteChunk? {
        ByteChunk(Data(repeating: 0x41, count: maxBytes + 10))
      }
    }
    let source = OverproducingSource()
    var checksummedSource = ChecksummedSource(source: source, options: .default)
    checksummedSource.configureStream(bytesToRead: 50, chunkSize: 20)

    await #expect(throws: WriteObjectError.self) {
      for try await _ in checksummedSource {}
    }
  }

  /// Tests that ChecksummedSource does not pre-fetch the next chunk or double-read when totalSize is known.
  @Test func testChecksummedSourceKnownSizeDoesNotPreFetchOrDoubleRead() async throws {
    final class TrackingSource: SeekableWriteObjectSource, @unchecked Sendable {
      let data: Data
      var totalBytesRead = 0
      private var offset: UInt64 = 0

      init(data: Data) { self.data = data }
      var totalSize: UInt64? { UInt64(data.count) }

      func read(maxBytes: Int) async throws -> ByteChunk? {
        guard offset < UInt64(data.count) else { return nil }
        let toRead = Swift.min(maxBytes, Int(UInt64(data.count) - offset))
        let chunk = ByteChunk(data.subdata(in: Int(offset)..<Int(offset) + toRead))
        offset += UInt64(toRead)
        totalBytesRead += toRead
        return chunk
      }

      func seek(to offset: UInt64) async throws {
        self.offset = offset
      }
    }

    let payload = Data(repeating: 0x42, count: 100)
    let tracking = TrackingSource(data: payload)
    var checksummed = ChecksummedSource(source: tracking, options: .default)

    // Read chunk 0 (40 bytes)
    let chunk0 = try await checksummed.readChunk(maxBytes: 40)
    #expect(chunk0?.data.count == 40)
    #expect(chunk0?.isLast == false)
    #expect(tracking.totalBytesRead == 40)  // Chunk 1 was NOT pre-fetched

    // Simulate 308 response: seek to 40
    try await checksummed.seek(to: 40)

    // Read chunk 1 (40 bytes)
    let chunk1 = try await checksummed.readChunk(maxBytes: 40)
    #expect(chunk1?.data.count == 40)
    #expect(chunk1?.isLast == false)
    #expect(tracking.totalBytesRead == 80)  // Read exactly 40 more bytes

    // Simulate 308 response: seek to 80
    try await checksummed.seek(to: 80)

    // Read chunk 2 (final 20 bytes)
    let chunk2 = try await checksummed.readChunk(maxBytes: 40)
    #expect(chunk2?.data.count == 20)
    #expect(chunk2?.isLast == true)
    // Total bytes read equals total size (0 redundant reads)
    #expect(tracking.totalBytesRead == 100)
  }

  /// Thread-safe tracking seekable source for verifying seek/read counts during tail catch-up.
  private final class LockedTrackingSeekableSource: SeekableWriteObjectSource, Sendable {
    private struct State: Sendable {
      var offset: UInt64 = 0
      var readCount: Int = 0
      var bytesRead: Int = 0
      var seekCount: Int = 0
    }

    let data: Data
    let totalSize: UInt64?
    private let state = Mutex(State())

    init(data: Data, exposeTotalSize: Bool = true) {
      self.data = data
      self.totalSize = exposeTotalSize ? UInt64(data.count) : nil
    }

    var readCount: Int { state.withLock { $0.readCount } }
    var bytesRead: Int { state.withLock { $0.bytesRead } }
    var seekCount: Int { state.withLock { $0.seekCount } }

    func read(maxBytes: Int) async throws -> ByteChunk? {
      state.withLock { s in
        s.readCount += 1
        guard s.offset < UInt64(data.count) else { return nil }
        let toRead = Swift.min(maxBytes, Int(UInt64(data.count) - s.offset))
        let chunk = ByteChunk(data.subdata(in: Int(s.offset)..<(Int(s.offset) + toRead)))
        s.offset += UInt64(toRead)
        s.bytesRead += toRead
        return chunk
      }
    }

    func seek(to offset: UInt64) async throws {
      try state.withLock { s in
        s.seekCount += 1
        guard offset <= UInt64(data.count) else {
          throw WriteObjectSourceError.offsetOutOfBounds(offset: offset, size: UInt64(data.count))
        }
        s.offset = offset
      }
    }
  }

  /// Tests that `hashRemainingBytes(totalSize:)` performs zero seeks or reads when all bytes are
  /// already hashed.
  @Test func testHashRemainingBytesSkipsIOWhenAlreadyHashed() async throws {
    let payload = Data("Hello, World!".utf8)
    let tracking = LockedTrackingSeekableSource(data: payload)
    var checksummed = ChecksummedSource(source: tracking, options: .default)

    _ = try await checksummed.readChunk(maxBytes: payload.count)
    let readsBefore = tracking.readCount
    let seeksBefore = tracking.seekCount
    #expect(checksummed.bytesHashed == UInt64(payload.count))

    try await checksummed.hashRemainingBytes(totalSize: UInt64(payload.count))
    #expect(tracking.readCount == readsBefore)
    #expect(tracking.seekCount == seeksBefore)
  }

  /// Tests that `hashRemainingBytes(totalSize:)` hashes only the remaining tail when partially
  /// hashed and validates against the full-object CRC32C.
  @Test func testHashRemainingBytesCatchesUpTail() async throws {
    let payload = Data("Hello, World!".utf8)  // CRC32C: 0x4D55_1068 ("TVUQaA==")
    let tracking = LockedTrackingSeekableSource(data: payload)
    var checksummed = ChecksummedSource(source: tracking, options: .default)

    let firstChunk = try await checksummed.readChunk(maxBytes: 5)
    #expect(firstChunk?.data.count == 5)
    #expect(checksummed.bytesHashed == 5)
    #expect(tracking.bytesRead == 5)

    try await checksummed.hashRemainingBytes(totalSize: UInt64(payload.count))
    #expect(checksummed.bytesHashed == UInt64(payload.count))
    #expect(tracking.bytesRead == payload.count)

    let matchingObject = Object().with {
      $0.checksums = ObjectChecksums().with { $0.crc32C = 0x4D55_1068 }
    }
    #expect(throws: Never.self) {
      try checksummed.validate(object: matchingObject)
    }
  }

  /// Tests that `hashRemainingBytes(totalSize: nil)` hashes through EOF for a partially read
  /// unknown-size seekable source.
  @Test func testHashRemainingBytesUnknownSizeCatchesUpTail() async throws {
    let payload = Data("Hello, World!".utf8)
    let matchingObject = Object().with {
      $0.checksums = ObjectChecksums().with { $0.crc32C = 0x4D55_1068 }
    }

    let partialSource = LockedTrackingSeekableSource(data: payload, exposeTotalSize: false)
    var partialChecksummed = ChecksummedSource(source: partialSource, options: .default)
    let firstChunk = try await partialChecksummed.readChunk(maxBytes: 5)
    #expect(firstChunk?.isLast == false)
    #expect(partialChecksummed.bytesHashed == 5)

    try await partialChecksummed.hashRemainingBytes(totalSize: nil)
    #expect(partialChecksummed.bytesHashed == UInt64(payload.count))
    #expect(throws: Never.self) {
      try partialChecksummed.validate(object: matchingObject)
    }
  }

  /// Tests that `hashRemainingBytes(totalSize: nil)` skips I/O when EOF was already observed by
  /// `readChunk` on an unknown-size seekable source.
  @Test func testHashRemainingBytesUnknownSizeSkipsIOWhenAlreadyAtEOF() async throws {
    let payload = Data("Hello, World!".utf8)
    let matchingObject = Object().with {
      $0.checksums = ObjectChecksums().with { $0.crc32C = 0x4D55_1068 }
    }

    let exhaustedSource = LockedTrackingSeekableSource(data: payload, exposeTotalSize: false)
    var exhaustedChecksummed = ChecksummedSource(source: exhaustedSource, options: .default)
    let allChunk = try await exhaustedChecksummed.readChunk(maxBytes: 100)
    #expect(allChunk?.isLast == true)
    let readsBefore = exhaustedSource.readCount
    let seeksBefore = exhaustedSource.seekCount

    try await exhaustedChecksummed.hashRemainingBytes(totalSize: nil)
    #expect(exhaustedSource.readCount == readsBefore)
    #expect(exhaustedSource.seekCount == seeksBefore)
    #expect(throws: Never.self) {
      try exhaustedChecksummed.validate(object: matchingObject)
    }
  }

  /// Tests that `hashRemainingBytes(totalSize:)` performs zero seeks or reads when only
  /// precomputed `.value(...)` checksums are configured.
  @Test func testHashRemainingBytesSkipsIOWhenOnlyProvidedChecksumsConfigured() async throws {
    let payload = Data("Hello, World!".utf8)
    let tracking = LockedTrackingSeekableSource(data: payload)
    var checksummed = ChecksummedSource(
      source: tracking,
      options: ChecksumOptions(crc32c: .value("TVUQaA=="), md5: .value("ZajifYh5KDgxtmS9i38K1A=="))
    )

    try await checksummed.hashRemainingBytes(totalSize: UInt64(payload.count))
    #expect(tracking.readCount == 0)
    #expect(tracking.seekCount == 0)
  }

  /// Thread-safe tracking non-seekable source for verifying sequential tail catch-up.
  private final class LockedNonSeekableSource: WriteObjectSource, Sendable {
    private struct State: Sendable {
      var index = 0
      var readCount = 0
    }

    let chunks: [Data]
    let totalSize: UInt64?
    private let state = Mutex(State())

    init(chunks: [Data], totalSize: UInt64? = nil) {
      self.chunks = chunks
      self.totalSize = totalSize
    }

    var readCount: Int { state.withLock { $0.readCount } }

    func read(maxBytes: Int) async throws -> ByteChunk? {
      state.withLock { s in
        s.readCount += 1
        guard s.index < chunks.count else { return nil }
        let chunk = chunks[s.index]
        s.index += 1
        return ByteChunk(chunk)
      }
    }
  }

  /// Tests that non-seekable `hashRemainingBytes()` hashes any buffered lookahead chunk plus
  /// remaining stream bytes through EOF, and skips I/O once EOF has already been reached.
  @Test func testHashRemainingBytesNonSeekableCatchesUpBufferedAndRemainingChunks() async throws {
    let source = LockedNonSeekableSource(chunks: [
      Data("Hello".utf8),
      Data(", ".utf8),
      Data("World!".utf8),
    ])
    var checksummed = ChecksummedSource(source: source, options: .default)

    // Reading chunk 1 also prefetches chunk 2 (", ") into the lookahead buffer.
    let chunk1 = try await checksummed.readChunk(maxBytes: 16)
    #expect(chunk1?.data == ByteChunk(Data("Hello".utf8)))
    #expect(chunk1?.isLast == false)
    #expect(checksummed.bytesHashed == 5)

    try await checksummed.hashRemainingBytes()
    #expect(checksummed.bytesHashed == 13)

    let matchingObject = Object().with {
      $0.checksums = ObjectChecksums().with { $0.crc32C = 0x4D55_1068 }
    }
    #expect(throws: Never.self) {
      try checksummed.validate(object: matchingObject)
    }

    // Calling again after EOF performs zero additional reads.
    let readsAtEOF = source.readCount
    try await checksummed.hashRemainingBytes()
    #expect(source.readCount == readsAtEOF)
  }

  /// Tests that non-seekable `hashRemainingBytes()` catches up remaining tail bytes when
  /// `totalSize` is known and skips I/O once `bytesHashed` reaches `totalSize`.
  @Test func testHashRemainingBytesNonSeekableKnownSizeCatchesUpTail() async throws {
    let source = LockedNonSeekableSource(
      chunks: [
        Data("Hello".utf8),
        Data(", ".utf8),
        Data("World!".utf8),
      ],
      totalSize: 13
    )
    var checksummed = ChecksummedSource(source: source, options: .default)

    let chunk1 = try await checksummed.readChunk(maxBytes: 16)
    #expect(chunk1?.data == ByteChunk(Data("Hello".utf8)))
    #expect(chunk1?.isLast == false)
    #expect(checksummed.bytesHashed == 5)

    try await checksummed.hashRemainingBytes()
    #expect(checksummed.bytesHashed == 13)

    let matchingObject = Object().with {
      $0.checksums = ObjectChecksums().with { $0.crc32C = 0x4D55_1068 }
    }
    #expect(throws: Never.self) {
      try checksummed.validate(object: matchingObject)
    }

    // Calling again once all `totalSize` bytes are hashed performs zero additional reads.
    let readsAfterCatchUp = source.readCount
    try await checksummed.hashRemainingBytes()
    #expect(source.readCount == readsAfterCatchUp)
  }

  /// Tests that non-seekable known-size `hashRemainingBytes()` slices chunks that exceed the
  /// remaining byte count so only up to `totalSize` bytes are hashed.
  @Test func testHashRemainingBytesNonSeekableKnownSizeSlicesOversizedTailChunk() async throws {
    let source = LockedNonSeekableSource(
      chunks: [
        Data("Hello".utf8),
        Data(", World!EXTRA_TRAILING".utf8),
      ],
      totalSize: 13
    )
    var checksummed = ChecksummedSource(source: source, options: .default)

    let chunk1 = try await checksummed.readChunk(maxBytes: 16)
    #expect(chunk1?.data == ByteChunk(Data("Hello".utf8)))
    #expect(checksummed.bytesHashed == 5)

    try await checksummed.hashRemainingBytes()
    #expect(checksummed.bytesHashed == 13)

    let matchingObject = Object().with {
      $0.checksums = ObjectChecksums().with { $0.crc32C = 0x4D55_1068 }
    }
    #expect(throws: Never.self) {
      try checksummed.validate(object: matchingObject)
    }
  }

  /// Tests that non-seekable known-size `hashRemainingBytes()` throws
  /// `WriteObjectSourceError.offsetOutOfBounds` when the stream ends before `totalSize`.
  @Test func testHashRemainingBytesNonSeekableKnownSizePrematureEOFThrows() async throws {
    let source = LockedNonSeekableSource(
      chunks: [
        Data("Hello".utf8),
        Data(", ".utf8),
      ],
      totalSize: 13
    )
    var checksummed = ChecksummedSource(source: source, options: .default)

    let chunk1 = try await checksummed.readChunk(maxBytes: 16)
    #expect(chunk1?.data == ByteChunk(Data("Hello".utf8)))
    #expect(checksummed.bytesHashed == 5)

    let error = await expectError(WriteObjectError.self) {
      try await checksummed.hashRemainingBytes()
    }
    if case .sourceError(WriteObjectSourceError.offsetOutOfBounds(let offset, let size)) = error {
      #expect(offset == 13)
      #expect(size == 7)
    } else {
      Issue.record(
        "Expected WriteObjectError.sourceError(.offsetOutOfBounds(offset: 13, size: 7)), got \(String(describing: error))"
      )
    }
  }

  /// Tests that `ChecksummedSource.validate(object:)` accepts matching precomputed `.value(...)`
  /// CRC32C and MD5 digests (including algorithm-prefixed forms).
  @Test(arguments: [
    ChecksumOptions(crc32c: .value("TVUQaA=="), md5: nil),
    ChecksumOptions(crc32c: .value("crc32c=TVUQaA=="), md5: nil),
    ChecksumOptions(crc32c: nil, md5: .value("ZajifYh5KDgxtmS9i38K1A==")),
    ChecksumOptions(crc32c: nil, md5: .value("md5=ZajifYh5KDgxtmS9i38K1A==")),
    ChecksumOptions(crc32c: .value("TVUQaA=="), md5: .value("ZajifYh5KDgxtmS9i38K1A==")),
  ])
  func testValidateProvidedChecksumsMatch(options: ChecksumOptions) throws {
    let checksummed = ChecksummedSource(source: BytesSource(data: Data()), options: options)
    let object = Object().with {
      $0.checksums = ObjectChecksums().with {
        $0.crc32C = 0x4D55_1068
        $0.md5Hash = Data(base64Encoded: "ZajifYh5KDgxtmS9i38K1A==")!
      }
    }
    #expect(throws: Never.self) {
      try checksummed.validate(object: object)
    }
  }

  /// Tests that `ChecksummedSource.validate(object:)` rejects mismatched or invalid Base64
  /// precomputed `.value(...)` CRC32C and MD5 digests.
  @Test(arguments: [
    ChecksumOptions(crc32c: .value("AAAAAA=="), md5: nil),
    ChecksumOptions(crc32c: .value("not-valid-base64!!!"), md5: nil),
    ChecksumOptions(
      crc32c: nil, md5: .value(Data(repeating: 0xAA, count: 16).base64EncodedString())),
    ChecksumOptions(crc32c: nil, md5: .value("not-valid-base64!!!")),
  ])
  func testValidateProvidedChecksumsMismatchThrows(options: ChecksumOptions) {
    let checksummed = ChecksummedSource(source: BytesSource(data: Data()), options: options)
    let object = Object().with {
      $0.checksums = ObjectChecksums().with {
        $0.crc32C = 0x4D55_1068
        $0.md5Hash = Data(base64Encoded: "ZajifYh5KDgxtmS9i38K1A==")!
      }
    }
    #expect(throws: WriteObjectError.self) {
      try checksummed.validate(object: object)
    }
  }
}
