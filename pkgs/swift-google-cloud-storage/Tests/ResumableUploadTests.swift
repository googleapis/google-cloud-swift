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
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import NIOHTTP1
import Testing

@Suite struct ResumableUploadTests {
  private func sampleKey() -> (data: Data, keyBase64: String, keyHashBase64: String) {
    let keyData = Data(repeating: 0x42, count: 32)
    let keyBase64 = keyData.base64EncodedString()
    let sha256Digest = SHA256.hash(data: keyData)
    let keyHashBase64 = Data(sha256Digest).base64EncodedString()
    return (keyData, keyBase64, keyHashBase64)
  }

  private func makeClient(
    registry: MockRegistry,
    clientRetryPolicy: (any RetryPolicy)? = nil,
    uploadResumePolicy: (any ResumePolicy<WriteObjectDetails>)? = nil,
    uploadThreshold: Int? = nil
  ) throws -> StorageClient {
    let options = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = registry.endpoint
        $0.credentials = try! Credentials(configuration: .anonymous)
        if let clientRetryPolicy {
          $0.retryPolicy = clientRetryPolicy
        }
      }
      if let uploadResumePolicy {
        $0.writeObject.resumePolicy = uploadResumePolicy
      }
      if let uploadThreshold {
        $0.writeObject.resumableUploadThreshold = uploadThreshold
      }
    }
    return try StorageClient(options, mock: registry)
  }

  /// Tests a basic single-chunk resumable upload (> 8MB payload) starting a session and completing upload.
  @Test func resumableUploadSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-upload-id-123")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: Data("{\"name\":\"\(objectName)\"}".utf8),
        headers: ["Content-Type": "application/json"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
  }

  /// Tests error propagation when network failure (URLError) occurs while initiating a resumable upload session.
  @Test func resumableUploadNetworkFailure() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")

    registry.register(
      response: .failure(URLError(.cannotConnectToHost)),
      for: startUrl)

    let client = try makeClient(
      registry: registry, uploadResumePolicy: NeverResume<WriteObjectDetails>())

    let error = await expectError(WriteObjectError.self) {
      _ = try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .requestError(.io(let underlying as URLError)) = error {
      #expect(underlying.code == URLError.cannotConnectToHost)
    } else {
      Issue.record(
        "Expected WriteObjectError.requestError(.io(URLError)), got \(String(describing: error))")
    }
  }

  /// Tests error propagation when `WriteObjectSource.read` fails during a resumable chunk upload.
  @Test func resumableWriteObjectSourceReadError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)  // 10MiB
    struct DummyError: Error {}
    let source = MockUploadSource(
      totalSize: UInt64(data.count),
      read: [{ _ in throw DummyError() }],
      seek: [{ offset in #expect(offset == 0) }]
    )

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    let client = try makeClient(registry: registry)

    let error = await expectError(WriteObjectError.self) {
      _ = try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .sourceError(let underlying) = error {
      #expect(underlying is DummyError)
    } else {
      Issue.record(
        "Expected WriteObjectError.sourceError(DummyError), got \(String(describing: error))")
    }
    #expect(source.isExhausted)
  }

  /// Tests error propagation when network connection fails during resumable session initialization.
  @Test func resumableUploadNetworkError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)  // 10MiB
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")

    registry.register(
      response: .failure(URLError(.cannotConnectToHost)),
      for: startUrl)

    let client = try makeClient(registry: registry, uploadResumePolicy: NeverResume())

    let error = await expectError(WriteObjectError.self) {
      _ = try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .requestError(.io(let underlying as URLError)) = error {
      #expect(underlying.code == .cannotConnectToHost)
    } else {
      Issue.record(
        "Expected WriteObjectError.requestError(.io(URLError)), got \(String(describing: error))")
    }
  }

  /// Tests handling of HTTP error responses (e.g. HTTP 400) during chunk upload in a resumable session.
  @Test func resumableUploadHTTPError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)  // 10MiB
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-http-error")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 400, data: Data("Bad Request".utf8),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 400)
    } else {
      Issue.record("Expected .requestError(.http), got \(String(describing: error))")
    }
  }

  /// Tests resuming an interrupted upload when GCS reports a partial offset (Range header), seeking the source and completing remaining bytes.
  @Test func resumeUploadSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)  // 10MiB
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-id")

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-4999"]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
  }

  /// Tests resuming an upload using `x-goog-running-hash` header to seed CRC32C without re-reading bytes 0..<offset locally.
  @Test func testResumeUploadWithXGoogRunningHash() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let fullData = Data(repeating: 42, count: 16)
    let firstPart = Data(repeating: 42, count: 8)

    let firstPartCRC = _CRC32C.compute(firstPart)
    let runningHashHeader = "crc32c=" + crc32cBase64(firstPartCRC)

    let fullCRC = _CRC32C.compute(fullData)
    let expectedFullHashHeader = "crc32c=" + crc32cBase64(fullCRC)

    let source = BytesSource(data: fullData)
    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=running-hash-id")

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(fullData.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [
          "Range": "bytes=0-7",
          "x-goog-running-hash": runningHashHeader,
        ]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = 8 * 1024 * 1024
    }
    let object = try await client.resumeWriteObject(
      source, uploadId: queryUrl.absoluteString, options: options)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    let putRequest = requests[1]
    let hashHeader = putRequest.value(forHTTPHeaderField: "X-Goog-Hash")
    #expect(hashHeader == expectedFullHashHeader)
  }

  /// Tests error handling when `SeekableWriteObjectSource.seek` fails to seek to the server's reported offset.
  @Test func resumeWriteObjectSourceSeekError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)  // 10MiB
    struct DummyError: Error {}
    let source = MockUploadSource(
      totalSize: UInt64(data.count),
      seek: [
        { offset in
          #expect(offset == 0)
          throw DummyError()
        }
      ]
    )

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-id")

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-4999"]),
      for: queryUrl)

    let client = try makeClient(registry: registry)

    let error = await expectUploadError {
      _ = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)
    }
    if case .sourceError(let underlyingError) = error {
      #expect(underlyingError is DummyError)
    } else {
      Issue.record("Expected .sourceError(DummyError), got \(String(describing: error))")
    }
    #expect(source.isExhausted)
  }

  /// Tests a multi-chunk resumable upload (20MB payload) streaming progress updates and uploading across multiple intermediate 308 Range acknowledgments.
  @Test func multiChunkResumableUploadSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let chunkSize = 8 * 1024 * 1024
    let end1 = chunkSize - 1
    let end2 = 2 * chunkSize - 1
    let data = Data(repeating: 1, count: 20 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=multi-chunk-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(end1)"]),
      for: chunkUrl)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(end2)"]),
      for: chunkUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
  }

  /// Tests resuming an upload session that GCS has already fully completed, returning HTTP 200 and object metadata directly.
  @Test func resumeCompletedOnServer() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=already-done-id")

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
  }

  /// Tests resuming an upload session where GCS returns HTTP 308 without a Range header (0 bytes received), restarting upload from byte 0.
  @Test func resumeZeroBytesOnServer() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=zero-bytes-id")

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: nil),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
  }

  /// Tests resuming an invalid or expired upload session ID, receiving HTTP 404 from GCS.
  @Test func resumeSessionExpired() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=expired-id")

    registry.register(
      response: .success(
        statusCode: 404, data: Data("Upload session expired".utf8),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)

    let error = await expectUploadError {
      try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 404)
    } else {
      Issue.record("Expected .requestError(.http), got \(String(describing: error))")
    }
  }

  /// Tests session initialization failure when GCS returns HTTP 200 but lacks the required Location header.
  @Test func resumableMissingLocationHeader() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: nil),
      for: startUrl)

    let client = try makeClient(registry: registry)

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .unexpectedServerResponse(let statusCode, let message) = error {
      #expect(statusCode == 200)
      #expect(message == "")
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests resuming an upload session that was cancelled on GCS, receiving HTTP 499 from GCS.
  @Test func resumeCancelledOnServer() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=cancelled-id")

    registry.register(
      response: .success(
        statusCode: 499, data: Data("Client Closed Request".utf8),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)

    let error = await expectUploadError {
      try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 499)
    } else {
      Issue.record("Expected .requestError(.http), got \(String(describing: error))")
    }
  }

  /// Tests resuming an upload where GCS reports an offset larger than the local source size, throwing WriteObjectError.sourceError(.offsetOutOfBounds).
  @Test func resumeLocalSourceTooSmall() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let data = Data(repeating: 1, count: 100)
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=truncated-id")

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-4999"]),
      for: queryUrl)

    let client = try makeClient(registry: registry)

    let error = await expectUploadError {
      try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)
    }
    if case .sourceError(let sourceError) = error,
      case WriteObjectSourceError.offsetOutOfBounds(let offset, let size) = sourceError
    {
      #expect(size == 100)
      #expect(offset == 5000)
    } else {
      Issue.record(
        "Expected .sourceError(.offsetOutOfBounds), got \(String(describing: error))")
    }
  }

  @Test func resumableUploadWithCSEKHeaders() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-csek-resumable"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let sample = sampleKey()
    let csek = try CustomerEncryptionKeyOptions(key: sample.data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=csek-upload-id")

    let responseJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "customerEncryption": {
          "encryptionAlgorithm": "AES256",
          "keySha256": "\(sample.keyHashBase64)"
        }
      }
      """

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: responseJSON.data(using: .utf8)!,
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with { $0.customerEncryptionKey = csek }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.customerEncryption?.keySha256 == sample.keyHashBase64)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)

    // Verify start request headers
    let startReq = requests[0]
    #expect(startReq.value(forHTTPHeaderField: "x-goog-encryption-algorithm") == "AES256")
    #expect(startReq.value(forHTTPHeaderField: "x-goog-encryption-key") == sample.keyBase64)
    #expect(
      startReq.value(forHTTPHeaderField: "x-goog-encryption-key-sha256") == sample.keyHashBase64)

    // Verify chunk PUT request headers
    let chunkReq = requests[1]
    #expect(chunkReq.value(forHTTPHeaderField: "x-goog-encryption-algorithm") == "AES256")
    #expect(chunkReq.value(forHTTPHeaderField: "x-goog-encryption-key") == sample.keyBase64)
    #expect(
      chunkReq.value(forHTTPHeaderField: "x-goog-encryption-key-sha256") == sample.keyHashBase64)
  }

  // MARK: - Upload Source Types Unit Tests

  // --- Source Type 1: Fixed Buffers in Memory ---

  /// Tests resumable upload using a fixed buffer in memory (`BytesSource`).
  @Test func resumableUploadFixedBufferMemorySuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "fixed-buffer-object"
    let data = Data(repeating: 0xAB, count: 10 * 1024 * 1024)  // 10MiB
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=fixed-buffer-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))
  }

  /// Tests resuming an interrupted upload for a fixed buffer in memory (`BytesSource`).
  @Test func resumeUploadFixedBufferMemorySuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "fixed-buffer-resumed"
    let data = Data(repeating: 0xCD, count: 10 * 1024 * 1024)  // 10MiB
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=fixed-buffer-resume-id")

    // GCS reports 5MB uploaded (bytes 0-5242879 received)
    let offset: Int64 = 5 * 1024 * 1024
    let lastByte = offset - 1

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(lastByte)"]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    // First is status query
    #expect(requests[0].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    // Second is remaining chunk request starting at 5MB
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(offset)-\(data.count - 1)/\(data.count)")
  }

  // --- Source Type 2: Files from Disk ---

  /// Tests resumable upload reading directly from a local file on disk (`FileSource`).
  @Test func resumableUploadFileFromDiskSuccess() async throws {
    let tempDirectory = FileManager.default.temporaryDirectory
    let fileURL = tempDirectory.appendingPathComponent("test_disk_upload_\(UUID().uuidString).dat")
    let data = Data(repeating: 0xEF, count: 10 * 1024 * 1024)  // 10MiB file
    try data.write(to: fileURL)
    defer {
      try? FileManager.default.removeItem(at: fileURL)
    }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "file-from-disk-object"
    let source = FileSource(fileURL: fileURL)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=disk-file-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))
  }

  /// Tests resuming an interrupted upload from a local file on disk (`FileSource`), seeking within the file.
  @Test func resumeUploadFileFromDiskSuccess() async throws {
    let tempDirectory = FileManager.default.temporaryDirectory
    let fileURL = tempDirectory.appendingPathComponent("test_disk_resume_\(UUID().uuidString).dat")
    let data = Data(repeating: 0x42, count: 10 * 1024 * 1024)  // 10MiB file
    try data.write(to: fileURL)
    defer {
      try? FileManager.default.removeItem(at: fileURL)
    }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "file-from-disk-resumed"
    let source = FileSource(fileURL: fileURL)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=disk-file-resume-id")
    let resumeOffset: Int64 = 4 * 1024 * 1024  // GCS already received 4MB

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(resumeOffset - 1)"]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(resumeOffset)-\(data.count - 1)/\(data.count)")
  }

  // --- Source Type 3: Dynamically Created Data via Computation ---

  /// Tests resumable upload of data generated dynamically on-the-fly via computation with a known total size.
  @Test func resumableUploadDynamicComputationKnownSizeSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "dynamic-computation-known"
    let chunkSize = 4 * 1024 * 1024
    let totalChunks = 3
    let totalSize = UInt64(chunkSize * totalChunks)  // 12MB

    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: totalChunks, totalSize: totalSize)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=dynamic-comp-known-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(totalSize)),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(totalSize))
  }

  /// Tests resumable upload of dynamically computed data where total size is unknown (`nil`).
  @Test func resumableUploadDynamicComputationUnknownSizeSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "dynamic-computation-unknown"
    let chunkSize = 4 * 1024 * 1024
    let totalChunks = 2
    let expectedTotalSize: Int64 = Int64(chunkSize * totalChunks)  // 8MB

    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: totalChunks, totalSize: nil)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=dynamic-comp-unknown-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    // Chunk 1 (intermediate chunk -> 308)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: chunkUrl)
    // Chunk 2 (final chunk -> 200 OK)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(expectedTotalSize)),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with { $0.chunkSize = chunkSize }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == expectedTotalSize)

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    // Request 0 is start resumable
    // Request 1 is chunk 1 (intermediate, total length *)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(chunkSize - 1)/*")
    // Request 2 is chunk 2 (final chunk, specifies final total length)
    #expect(
      requests[2].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(chunkSize)-\(expectedTotalSize - 1)/\(expectedTotalSize)")
  }

  /// Tests resuming an interrupted upload for a seekable computational source.
  @Test func resumeUploadDynamicComputationSeekableSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "dynamic-computation-seekable-resumed"
    let chunkSize = 4 * 1024 * 1024
    let totalChunks = 3
    let totalSize = UInt64(chunkSize * totalChunks)  // 12MB

    let source = SeekableComputationSource(chunkSize: chunkSize, totalChunks: totalChunks)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=dynamic-seek-resume-id")
    let resumeOffset: UInt64 = UInt64(chunkSize)  // 4MB already received

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(resumeOffset - 1)"]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(totalSize)),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(totalSize))
  }

  // --- Source Type 4: Data Received Asynchronously from External Source (e.g. Download) ---

  /// Tests resumable upload of data received asynchronously via `AsyncStream<Data>` with unknown total size (`nil`).
  @Test func resumableUploadAsyncStreamUnknownSizeSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "async-download-stream-unknown"
    let chunk1 = Data(repeating: 0x11, count: 5 * 1024 * 1024)
    let chunk2 = Data(repeating: 0x22, count: 5 * 1024 * 1024)
    let expectedTotalSize = Int64(chunk1.count + chunk2.count)

    let asyncStream = makeAsyncStream(chunks: [chunk1, chunk2])
    let source = StreamSource(sequence: asyncStream)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=async-download-unknown-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(expectedTotalSize)),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == expectedTotalSize)
  }

  /// Tests resumable upload of data received asynchronously via `AsyncStream<Data>` with a known total size.
  @Test func resumableUploadAsyncStreamKnownSizeSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "async-download-stream-known"
    let chunk1 = Data(repeating: 0x33, count: 5 * 1024 * 1024)
    let chunk2 = Data(repeating: 0x44, count: 5 * 1024 * 1024)
    let totalSize = UInt64(chunk1.count + chunk2.count)  // 10MiB

    let asyncStream = makeAsyncStream(chunks: [chunk1, chunk2])
    let source = StreamSource(sequence: asyncStream, totalSize: totalSize)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=async-download-known-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(totalSize)),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(totalSize))
  }

  /// Tests resumable upload of an empty asynchronous stream (0 bytes).
  @Test func resumableUploadAsyncStreamEmptyStreamSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "async-download-empty"

    let asyncStream = makeAsyncStream(chunks: [])
    let source = StreamSource(sequence: asyncStream)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=async-download-empty-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */0")
  }

  /// Tests resumable upload with unknown total size (`totalSize == nil`), where data chunks are sent
  /// with unknown total size (`*`), and the stream finishes with an empty final chunk specifying the final total size (`Content-Range: bytes */TOTAL`).
  @Test func resumableUploadUnknownSizeStreamWithEmptyFinalChunkSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "async-stream-empty-final-chunk"
    let chunk1 = Data(repeating: 0x11, count: 5 * 1024 * 1024)
    let chunk2 = Data(repeating: 0x22, count: 5 * 1024 * 1024)
    let expectedTotalSize = Int64(chunk1.count + chunk2.count)  // 10MB

    let asyncStream = makeAsyncStream(chunks: [chunk1, chunk2, Data()])
    let source = StreamSource(sequence: asyncStream)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=async-stream-empty-final-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    // Chunk 1 (5MB) -> 308
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunk1.count - 1)"]),
      for: chunkUrl)
    // Chunk 2 (5MB) -> 308
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(expectedTotalSize - 1)"]),
      for: chunkUrl)
    // Final empty chunk (0 bytes) specifying final total size -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(expectedTotalSize)),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with { $0.chunkSize = 5 * 1024 * 1024 }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == expectedTotalSize)

    let requests = registry.recordedRequests()
    #expect(requests.count >= 2)
    #expect(
      requests.last?.value(forHTTPHeaderField: "Content-Range") == "bytes */\(expectedTotalSize)")
  }

  /// Tests resumable upload of a dynamic computation source where total size is unknown (`nil`), but turns out to be completely empty (0 bytes).
  @Test func resumableUploadDynamicComputationUnknownSizeCompletelyEmptySuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "dynamic-computation-unknown-empty"

    let source = DynamicComputationSource(
      chunkSize: 4 * 1024 * 1024, totalChunks: 0, totalSize: nil)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=dynamic-comp-unknown-empty-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */0")
  }

  /// Tests resuming an upload from an intermediate offset when MD5 checksum was requested (.auto).
  /// Because MD5 is not recoverable from a partial state, MD5 calculation must be skipped,
  /// and no md5 checksum header should be sent in the final chunk upload request.
  @Test func testResumeUploadPartialWithAutoMD5Skipped() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=auto-md5-partial-upload-id")

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-4999"]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.checksums = ChecksumOptions(crc32c: nil, md5: .auto)
    }
    let object = try await client.resumeWriteObject(
      source, uploadId: queryUrl.absoluteString, options: uploadOptions)

    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    let finalChunkReq = requests[1]
    let hashHeader = finalChunkReq.value(forHTTPHeaderField: "x-goog-hash")
    #expect(hashHeader == nil)
  }

  /// Tests resuming an upload from offset 0 when MD5 checksum was requested (.auto).
  /// Because the upload starts from byte 0 (not partially complete), MD5 calculation SHOULD occur and be sent.
  @Test func testResumeUploadFromOffsetZeroWithAutoMD5() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=zero-offset-md5-upload-id")

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [:]),
      for: queryUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = 8 * 1024 * 1024
      $0.checksums = ChecksumOptions(crc32c: nil, md5: .auto)
    }
    let object = try await client.resumeWriteObject(
      source, uploadId: queryUrl.absoluteString, options: uploadOptions)

    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    let finalChunkReq = requests[1]
    let hashHeader = finalChunkReq.value(forHTTPHeaderField: "x-goog-hash")
    #expect(hashHeader != nil)
    #expect(hashHeader?.contains("md5=") == true)
  }

  /// Tests that a transient error during a chunk upload is retried by `_RetryLoop`
  /// using `queryUploadStatus` to recover the committed offset before resending.
  @Test func resumableUploadTransientFailureOnChunkRetriesAndRecovers() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "transient-chunk-recovery"
    let data = Data(repeating: 0xAB, count: 16 * 1024 * 1024)  // 16MiB (2 chunks of 8MiB)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=transient-session-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. First chunk (0..8MB) succeeds -> 308 Range 0-8388607
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-8388607"]),
      for: sessionUrl)

    // 3. Second chunk (8MB..16MB) fails transiently with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 4. Retry loop queries status -> 308 Range 0-8388607
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-8388607"]),
      for: sessionUrl)

    // 5. Second chunk re-attempt succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = 8 * 1024 * 1024
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 5)
    // 0: Start request
    #expect(requests[0].httpMethod == "POST")
    // 1: Chunk 1 (0-8MB)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/16777216")
    // 2: Chunk 2 first attempt (8MB-16MB)
    #expect(
      requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes 8388608-16777215/16777216")
    // 3: Status query after transient failure
    #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    // 4: Chunk 2 second attempt (8MB-16MB)
    #expect(
      requests[4].value(forHTTPHeaderField: "Content-Range") == "bytes 8388608-16777215/16777216")
  }

  /// Tests that when a chunk fails with 503 and the status query indicates partial data was committed by GCS,
  /// the upload automatically seeks and resumes from the latest committed byte.
  @Test func resumableUploadPartialChunkCommittedOn503ResumesFromLatestByte() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "partial-chunk-recovery"
    let chunkSize = 8 * 1024 * 1024  // 8MiB
    let totalSize = 16 * 1024 * 1024  // 16MiB (2 chunks)
    let partialCommitted = 12 * 1024 * 1024  // 12MiB (8MiB from chunk 1 + 4MiB from chunk 2)
    let data = Data((0..<totalSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=partial-commit-session-id")

    // 1. Session start succeeds -> 200 OK with Location
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. First chunk (0..8MB) succeeds -> 308 Range 0-8388607
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: sessionUrl)

    // 3. Second chunk (8MB..16MB) fails transiently with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 4. Status query returns 308 showing 12MB committed (partial 4MB of chunk 2 was received by GCS before failure)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(partialCommitted - 1)"]),
      for: sessionUrl)

    // 5. Resumed upload from latest byte (12MB..16MB) succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: totalSize),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(totalSize))

    let requests = registry.recordedRequests()
    #expect(requests.count == 5)
    // 0: Start request
    #expect(requests[0].httpMethod == "POST")
    // 1: Chunk 1 (0-8MB)
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(chunkSize - 1)/\(totalSize)")
    // 2: Chunk 2 first attempt (8MB-16MB) - fails with 503
    #expect(
      requests[2].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(chunkSize)-\(totalSize - 1)/\(totalSize)")
    // 3: Status query after transient failure
    #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    // 4: Resumed chunk starting from latest committed byte (12MB-16MB)
    #expect(
      requests[4].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(partialCommitted)-\(totalSize - 1)/\(totalSize)")
    // Verify exact data payload sent in the resumed chunk
    #expect(requests[4].httpBody == data.subdata(in: partialCommitted..<totalSize))
  }

  /// Tests that when the first chunk upload fails with 503 and partial data was committed by GCS,
  /// the retry loop seeks the source and resumes from the latest committed byte.
  @Test func resumableUploadPartialFirstChunkCommittedOn503ResumesFromLatestByte() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "partial-first-chunk-recovery"
    let chunkSize = 8 * 1024 * 1024  // 8MiB
    let totalSize = 10 * 1024 * 1024  // 10MiB
    let partialCommitted = 3 * 1024 * 1024  // 3MiB committed during first chunk before 503
    let data = Data((0..<totalSize).map { UInt8($0 % 199) })
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=partial-first-chunk-session-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. First chunk (0..8MB) fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 3. Status query returns 308 with 3MB committed
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(partialCommitted - 1)"]),
      for: sessionUrl)

    // 4. Chunk 2 sends remaining from 3MB..10MB (7MB) and succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: totalSize),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(totalSize))

    let requests = registry.recordedRequests()
    #expect(requests.count == 4)
    #expect(requests[0].httpMethod == "POST")
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(chunkSize - 1)/\(totalSize)")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(partialCommitted)-\(totalSize - 1)/\(totalSize)")
    #expect(requests[3].httpBody == data.subdata(in: partialCommitted..<totalSize))
  }

  /// Tests that a transient error during `resumeUpload` status query is retried by `_RetryLoop`.
  @Test func resumeUploadTransientFailureOnStatusQueryRetriesAndSucceeds() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "transient-query-recovery"
    let data = Data(repeating: 0xEE, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=transient-query-id")

    // 1. First status query fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Unavailable".utf8),
        headers: [:]),
      for: queryUrl)

    // 2. Retry loop queries status again -> succeeds with 308 (4MB uploaded)
    let resumeOffset: Int64 = 4 * 1024 * 1024
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(resumeOffset - 1)"]),
      for: queryUrl)

    // 3. Final chunk upload succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let object = try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    #expect(requests[0].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(
      requests[2].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(resumeOffset)-\(data.count - 1)/\(data.count)")
  }

  /// Tests that a transient error when starting a resumable upload session is retried and completes under the same retry loop.
  @Test func resumableUploadTransientFailureOnSessionStartRetriesAndSucceeds() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "transient-start-recovery"
    let data = Data(repeating: 0xCC, count: 8 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=session-after-start-retry")

    // 1. Initial session start fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: startUrl)

    // 2. Retry of session start succeeds -> 200 OK with Location header
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 3. Chunk upload succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].httpMethod == "POST")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/8388608")
  }

  /// Tests that multiple 503 errors occurring across different chunks during a multi-chunk resumable upload
  /// are each retried and recovered by `_RetryLoop`.
  @Test func resumableUploadMultiple503ErrorsAcrossChunksRetriesAndRecovers() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "multi-503-chunk-recovery"
    let chunkSize = 8 * 1024 * 1024
    let totalSize = 24 * 1024 * 1024  // 24MiB (3 chunks of 8MiB)
    let data = Data(repeating: 0x77, count: totalSize)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=multi-503-session-id")

    // 1. Session start succeeds -> 200 OK with Location
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. Chunk 1 (0..8MB) succeeds -> 308 Range 0-8MB
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: sessionUrl)

    // 3. Chunk 2 (8MB..16MB) attempt 1 fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 4. Status query for Chunk 2 recovery -> 308 Range 0-8MB
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: sessionUrl)

    // 5. Chunk 2 (8MB..16MB) attempt 2 succeeds -> 308 Range 0-16MB
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(2 * chunkSize - 1)"]),
      for: sessionUrl)

    // 6. Chunk 3 (16MB..24MB) attempt 1 fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 7. Status query for Chunk 3 recovery -> 308 Range 0-16MB
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(2 * chunkSize - 1)"]),
      for: sessionUrl)

    // 8. Chunk 3 (16MB..24MB) attempt 2 succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: totalSize),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(5)
    )
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(totalSize))

    let requests = registry.recordedRequests()
    #expect(requests.count == 8)
    // 0: Start request
    #expect(requests[0].httpMethod == "POST")
    // 1: Chunk 1 (0-8MB)
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(chunkSize - 1)/\(totalSize)")
    // 2: Chunk 2 first attempt (8MB-16MB) - fails with 503
    #expect(
      requests[2].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(chunkSize)-\(2 * chunkSize - 1)/\(totalSize)")
    // 3: Status query after Chunk 2 transient failure
    #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    // 4: Chunk 2 second attempt (8MB-16MB) - succeeds
    #expect(
      requests[4].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(chunkSize)-\(2 * chunkSize - 1)/\(totalSize)")
    // 5: Chunk 3 first attempt (16MB-24MB) - fails with 503
    #expect(
      requests[5].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(2 * chunkSize)-\(totalSize - 1)/\(totalSize)")
    // 6: Status query after Chunk 3 transient failure
    #expect(requests[6].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    // 7: Chunk 3 second attempt (16MB-24MB) - succeeds
    #expect(
      requests[7].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(2 * chunkSize)-\(totalSize - 1)/\(totalSize)")
  }

  /// Tests that consecutive 503 errors on the same chunk upload are retried with backoff until succeeding.
  @Test func resumableUploadConsecutive503ErrorsOnChunkRetriesAndRecovers() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "consecutive-503-recovery"
    let data = Data(repeating: 0x88, count: 8 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=consecutive-session-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. Chunk attempt 1 fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable 1".utf8),
        headers: [:]),
      for: sessionUrl)

    // 3. Status query 1 -> 308 (0 bytes committed)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [:]),
      for: sessionUrl)

    // 4. Chunk attempt 2 fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable 2".utf8),
        headers: [:]),
      for: sessionUrl)

    // 5. Status query 2 -> 308 (0 bytes committed)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [:]),
      for: sessionUrl)

    // 6. Chunk attempt 3 succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(4)
    )
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 6)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/8388608")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/8388608")
    #expect(requests[4].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[5].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/8388608")
  }

  /// Tests that a 503 error during status query recovery after a chunk 503 is also retried and succeeds.
  @Test func resumableUpload503ErrorDuringStatusQueryRecovery() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "status-query-503-recovery"
    let data = Data(repeating: 0x99, count: 8 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=status-query-503-session-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. Chunk attempt fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Chunk Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 3. Status query attempt 1 also fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Query Service Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 4. Status query attempt 2 succeeds -> 308 (0 bytes committed)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [:]),
      for: sessionUrl)

    // 5. Chunk retry attempt succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(4)
    )
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 5)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/8388608")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[4].value(forHTTPHeaderField: "Content-Range") == "bytes 0-8388607/8388608")
  }

  /// Tests that configuring `resumePolicy` on `WriteObjectOptions` overrides client-level retry policy.
  @Test func resumableUploadWithCustomWriteObjectOptionsResumePolicyOverridesClient() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "resume-policy-override"
    let data = Data(repeating: 0xDD, count: 8 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")

    // Session start fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: startUrl)

    let client = try makeClient(registry: registry)
    // WriteObjectOptions specifies NeverResume, so it should fail immediately on the 503 without retrying
    let uploadOptions = WriteObjectOptions().with {
      $0.resumePolicy = NeverResume()
    }
    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: uploadOptions)
    }
    #expect(error != nil)
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  /// Tests that configuring `resumePolicy` on `StorageClientOptions.upload` overrides default retry policy.
  @Test func resumableUploadWithClientWriteObjectOptionsResumePolicyOverridesDefault() async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "client-upload-resume-override"
    let data = Data(repeating: 0xDD, count: 8 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")

    // Session start fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: startUrl)

    let client = try makeClient(
      registry: registry, uploadResumePolicy: NeverResume<WriteObjectDetails>())
    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    #expect(error != nil)
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  /// Tests that configuring a lower `resumableUploadThreshold` on `WriteObjectOptions` causes a payload < 8MB to use resumable upload.
  @Test func resumableUploadWithCustomThresholdBelowDefault() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-custom-threshold"
    let data = Data(repeating: 0xBC, count: 1 * 1024 * 1024)  // 1MB (< 8MB default threshold)
    let source = BytesSource(data: data)

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=custom-thresh-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 512 * 1024  // 512KB threshold
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests.first?.url?.absoluteString == initUrl.absoluteString)
    #expect(requests.last?.url?.absoluteString == sessionUrl.absoluteString)
  }

  /// Tests that configuring `resumableUploadThreshold = 0` causes even small payloads to use resumable upload.
  @Test func resumableUploadWithZeroThreshold() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-zero-threshold"
    let data = Data(repeating: 0xCD, count: 100)
    let source = BytesSource(data: data)

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=zero-thresh-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests.first?.url?.absoluteString == initUrl.absoluteString)
    #expect(requests.last?.url?.absoluteString == sessionUrl.absoluteString)
  }

  /// Tests that configuring `resumableUploadThreshold` on `StorageClientOptions.upload` (client level) causes a payload < 8MB to use resumable upload without specifying request options.
  @Test func resumableUploadWithClientWriteObjectOptionsThresholdBelowDefault() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-client-threshold"
    let data = Data(repeating: 0xDE, count: 1 * 1024 * 1024)  // 1MB (< 8MB default threshold)
    let source = BytesSource(data: data)

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=client-thresh-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry, uploadThreshold: 512 * 1024)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests.first?.url?.absoluteString == initUrl.absoluteString)
    #expect(requests.last?.url?.absoluteString == sessionUrl.absoluteString)
  }

  /// Tests that provided `WriteObjectOptions.resumableUploadThreshold` overrides client-level threshold to trigger resumable upload.
  @Test func resumableUploadWithProvidedOptionsOverridingClientWriteObjectOptions() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-override-client-threshold"
    let data = Data(repeating: 0xEF, count: 2 * 1024 * 1024)  // 2MB
    let source = BytesSource(data: data)

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=override-client-thresh-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    let objectJSON = """
      {
        "name": "\(objectName)",
        "bucket": "\(bucket)",
        "generation": "1",
        "metageneration": "1",
        "size": "\(data.count)",
        "contentType": "application/octet-stream",
        "storageClass": "STANDARD"
      }
      """

    registry.register(
      response: .success(
        statusCode: 200, data: Data(objectJSON.utf8),
        headers: nil),
      for: sessionUrl)

    // Client has high threshold (16MB), but call-level options sets 1MB -> resumable upload is chosen
    let client = try makeClient(registry: registry, uploadThreshold: 16 * 1024 * 1024)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 1 * 1024 * 1024
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests.first?.url?.absoluteString == initUrl.absoluteString)
    #expect(requests.last?.url?.absoluteString == sessionUrl.absoluteString)
  }

  /// Tests resumable upload of 0-byte Data payload using BytesSource when threshold is 0.
  @Test func resumableUploadZeroByteBytesSourceSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-empty-bytes"
    let data = Data()
    let source = BytesSource(data: data)

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=zero-bytes-source-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */0")
    #expect(requests[1].value(forHTTPHeaderField: "x-goog-hash") == "crc32c=AAAAAA==")
  }

  /// Tests resumable upload of 0-byte Data payload with preconditions when threshold is 0.
  @Test func resumableUploadZeroByteDataWithPreconditions() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-empty-preconditions"
    let data = Data()

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)&ifGenerationMatch=0"
    )
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=zero-data-precond-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
      $0.preconditions = StoragePreconditions().with {
        $0.ifGenerationMatch = 0
      }
    }
    let object = try await client.writeObject(
      data, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */0")
    #expect(requests[1].value(forHTTPHeaderField: "x-goog-hash") == "crc32c=AAAAAA==")
  }

  /// Tests resumable upload of an empty local file (0 bytes) when threshold is 0.
  @Test func resumableUploadZeroByteFileSourceSuccess() async throws {
    let tempDirectory = FileManager.default.temporaryDirectory
    let fileURL = tempDirectory.appendingPathComponent("empty_resumable_\(UUID().uuidString).txt")
    try Data().write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-empty-file"

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=zero-file-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
    }
    let object = try await client.writeObject(
      fileURL, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */0")
    #expect(requests[1].value(forHTTPHeaderField: "x-goog-hash") == "crc32c=AAAAAA==")
  }

  /// Tests that resumable uploads work when the bucket is provided as a resource name (e.g., `projects/_/buckets/my-bucket`).
  @Test func resumableUploadWithBucketResourceName() async throws {
    let registry = MockRegistry.create()
    let rawBucket = "resumable-resource-bucket"
    let bucketResource = "projects/_/buckets/\(rawBucket)"
    let objectName = "test-resumable-resource-object"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let initUrl = registry.url(
      "/upload/storage/v1/b/\(rawBucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(rawBucket)/o?uploadType=resumable&upload_id=test-session-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: initUrl)

    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: rawBucket, size: data.count),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
    }
    let object = try await client.writeObject(
      source, to: bucketResource, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == bucketResource)
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests.first?.url?.absoluteString == initUrl.absoluteString)
  }

  /// Tests that resumable uploads are always idempotent and retry transient failures even if `options.idempotent = false`.
  @Test func resumableUploadIgnoresIdempotentFalseAndRetries() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-resumable-idempotency-false"
    let data = Data(repeating: 1, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=test-upload-id-false")

    // First attempt to start session fails with 503 Service Unavailable
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: startUrl)

    // Retry attempt to start session succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // Chunk upload succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: Data("{\"name\":\"\(objectName)\"}".utf8),
        headers: ["Content-Type": "application/json"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.idempotent = false
      $0.backoffPolicy = fastBackoff
    }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    // 2 start requests (1 failure + 1 retry) + 1 chunk attempt = 3 requests
    #expect(requests.count == 3)
    let startToken1 = requests[0].value(forHTTPHeaderField: idempotencyToken)
    let startToken2 = requests[1].value(forHTTPHeaderField: idempotencyToken)
    #expect(startToken1 != nil)
    #expect(startToken1 == startToken2)
    #expect(requests[2].value(forHTTPHeaderField: idempotencyToken) == nil)
  }

  /// Tests that a transient error on an uncommitted chunk from a non-seekable stream
  /// is re-sent without dropping the uncommitted chunk or corrupting the payload.
  @Test func resumableUploadNonSeekableTransientFailureChunkUncommittedRetriesAndRecovers()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "non-seekable-uncommitted-recovery"
    let chunkSize = 4 * 1024 * 1024
    let totalChunks = 2
    let totalSize = UInt64(chunkSize * totalChunks)

    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: totalChunks, totalSize: totalSize)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=uncommitted-retry-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. First chunk (0..4MB) fails with 503 Service Unavailable
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)

    // 3. Status query -> 0 bytes committed (no Range header)
    registry.register(
      response: .success(statusCode: 308, data: Data(), headers: [:]),
      for: sessionUrl)

    // 4. First chunk re-attempt succeeds -> 308 Range 0-4194303
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: sessionUrl)

    // 5. Second chunk succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(totalSize)),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let uploadOptions = WriteObjectOptions().with { $0.chunkSize = chunkSize }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 5)
    // Request 3: chunk 1 re-attempt (must contain chunk 1 byteVal 1, not chunk 2 byteVal 2)
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(chunkSize - 1)/\(totalSize)")
    let chunk1RetryBody = requests[3].httpBody!
    #expect(chunk1RetryBody.first == 1)
  }

  /// Tests that a transient connection drop after the server committed a chunk from a
  /// non-seekable stream advances to the next chunk rather than erroneously aborting.
  @Test func resumableUploadNonSeekableTransientFailureChunkCommittedAdvancesAndSucceeds()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "non-seekable-committed-advance"
    let chunkSize = 4 * 1024 * 1024
    let totalChunks = 2
    let totalSize = UInt64(chunkSize * totalChunks)

    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: totalChunks, totalSize: totalSize)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=committed-advance-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. First chunk fails with network connection lost (after server committed it)
    registry.register(
      response: .failure(URLError(.networkConnectionLost)),
      for: sessionUrl)

    // 3. Status query -> server actually committed the first chunk (0..4MB)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: sessionUrl)

    // 4. Second chunk succeeds -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(totalSize)),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let uploadOptions = WriteObjectOptions().with { $0.chunkSize = chunkSize }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 4)
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(chunkSize)-\(totalSize - 1)/\(totalSize)")
    let chunk2Body = requests[3].httpBody!
    #expect(chunk2Body.first == 2)
  }

  /// Tests that when a chunk from a non-seekable stream is partially committed by the server,
  /// the client trims the committed bytes and sends the uncommitted remainder.
  @Test func resumableUploadNonSeekablePartialChunkCommitSucceeds() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "non-seekable-partial-commit"
    let chunkSize = 1024 * 1024  // 1MiB
    let totalChunks = 2
    let totalSize = UInt64(chunkSize * totalChunks)  // 2MiB
    let committedFirstChunk = 3 * 256 * 1024  // 768KiB

    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: totalChunks, totalSize: totalSize)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=partial-commit-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. First chunk fails with network connection lost (after server committed 768KiB)
    registry.register(
      response: .failure(URLError(.networkConnectionLost)),
      for: sessionUrl)

    // 3. Status query -> server committed first 768KiB (0..786431)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(committedFirstChunk - 1)"]),
      for: sessionUrl)

    // 4. Client re-sends remaining 256KiB of chunk 1 (786432..1048575) -> 308 Range 0-1048575
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(chunkSize - 1)"]),
      for: sessionUrl)

    // 5. Second chunk (1048576..2097151) -> 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: Int(totalSize)),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.resumableUploadThreshold = 0
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 5)
    // Request 3: re-attempt of remaining 256KiB of chunk 1
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(committedFirstChunk)-\(chunkSize - 1)/\(totalSize)")
    #expect(requests[3].httpBody?.count == chunkSize - committedFirstChunk)
    #expect(requests[3].httpBody?.first == 1)

    // Request 4: chunk 2
    #expect(
      requests[4].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(chunkSize)-\(totalSize - 1)/\(totalSize)")
    #expect(requests[4].httpBody?.count == chunkSize)
    #expect(requests[4].httpBody?.first == 2)
  }

  /// Tests that a seekable upload fails immediately when the server reports more bytes committed than sent in a chunk response.
  @Test func resumableUploadSeekableChunkResponseExcessBytesFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-seekable-chunk-excess"
    let data = Data(repeating: 1, count: 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=chunk-excess-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // Server reports 512 KiB committed (bytes 0-524287) when client only sent 256 KiB (bytes 0-262143).
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-524287"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that a seekable upload fails when a status query reports more bytes committed than the client has transmitted.
  @Test func resumableUploadSeekableStatusQueryExcessBytesFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-seekable-query-excess"
    let data = Data(repeating: 1, count: 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=query-excess-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // First chunk fails transiently with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: chunkUrl)

    // Status query returns 308 claiming 512 KiB committed, but client only sent up to 256 KiB.
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-524287"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that a seekable upload fails when a status query reports an offset before the last committed offset.
  @Test func resumableUploadSeekableStatusQueryRewindFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-seekable-query-rewind"
    let data = Data(repeating: 1, count: 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=query-rewind-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // Chunk 1 (0..256 KiB) succeeds: Range 0-262143
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-262143"]),
      for: chunkUrl)

    // Chunk 2 (256..512 KiB) fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: chunkUrl)

    // Status query returns committed range 0-131071 (128 KiB < 256 KiB last committed)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-131071"]),
      for: chunkUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that a seekable upload fails when the server rewinds to an offset before the start of the chunk.
  @Test func resumableUploadSeekableChunkResponseRewindFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-seekable-rewind"
    let data = Data(repeating: 1, count: 1024 * 1024)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=chunk-rewind-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // Chunk 1 (0..256 KiB) succeeds normally: Range 0-262143
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-262143"]),
      for: chunkUrl)

    // Chunk 2 (256..512 KiB) response claims committed range rewound to 0-131071 (128 KiB < 256 KiB)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-131071"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that a non-seekable streaming upload fails immediately when the server reports more bytes committed than sent in a chunk response.
  @Test func resumableUploadNonSeekableChunkResponseExcessBytesFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-nonseekable-chunk-excess"
    let source = DynamicComputationSource(
      chunkSize: 256 * 1024, totalChunks: 4, totalSize: 1024 * 1024)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=nonseekable-chunk-excess-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // Server reports 512 KiB committed (bytes 0-524287) when client only sent 256 KiB (bytes 0-262143).
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-524287"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that a non-seekable streaming upload fails when a status query reports more bytes committed than sent.
  @Test func resumableUploadNonSeekableStatusQueryExcessBytesFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-nonseekable-query-excess"
    let source = DynamicComputationSource(
      chunkSize: 256 * 1024, totalChunks: 4, totalSize: 1024 * 1024)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=nonseekable-query-excess-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // First chunk fails transiently with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: chunkUrl)

    // Status query returns 308 claiming 512 KiB committed, but client only sent up to 256 KiB.
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-524287"]),
      for: chunkUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that a non-seekable streaming upload fails when a status query reports an offset before the last committed offset.
  @Test func resumableUploadNonSeekableStatusQueryRewindFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-nonseekable-query-rewind"
    let source = DynamicComputationSource(
      chunkSize: 256 * 1024, totalChunks: 4, totalSize: 1024 * 1024)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=nonseekable-query-rewind-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)

    // Chunk 1 (0..256 KiB) succeeds: Range 0-262143
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-262143"]),
      for: chunkUrl)

    // Chunk 2 (256..512 KiB) fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: [:]),
      for: chunkUrl)

    // Status query returns committed range 0-131071 (128 KiB < 256 KiB last committed)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-131071"]),
      for: chunkUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let options = WriteObjectOptions().with {
      $0.chunkSize = 256 * 1024
      $0.resumableUploadThreshold = 0
    }

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record("Expected .unexpectedServerResponse, got \(String(describing: error))")
    }
  }

  /// Tests that `parseResumableUploadQueryStatus` uses `defaultOffset` when `Range` header is absent and overrides it when `Range` is present.
  @Test func parseResumableUploadQueryStatusDefaultOffset() throws {
    let emptyStatus = try StorageClient.parseResumableUploadQueryStatus(from: HTTPHeaders())
    #expect(emptyStatus.nextOffset == 0)
    #expect(emptyStatus.crc32cSeed == nil)

    let fallbackStatus = try StorageClient.parseResumableUploadQueryStatus(
      from: HTTPHeaders([("x-goog-running-hash", "crc32c=TVUQaA==")]),
      defaultOffset: 262_144
    )
    #expect(fallbackStatus.nextOffset == 262_144)
    #expect(fallbackStatus.crc32cSeed == 0x4D55_1068)

    let rangedStatus = try StorageClient.parseResumableUploadQueryStatus(
      from: HTTPHeaders([("Range", "bytes=0-131071")]),
      defaultOffset: 262_144
    )
    #expect(rangedStatus.nextOffset == 131_072)
  }

  /// Tests that task cancellation before or during resumable seekable upload throws `CancellationError`.
  @Test func resumableUploadSeekableTaskCancellationThrowsCancellationError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancelled-resumable"
    let data = Data(repeating: 0x42, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let client = try makeClient(registry: registry)

    let task = Task {
      // SAFETY: The `UnsafeCurrentTask` reference is only used synchronously to cancel the current
      // task and does not escape the closure.
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try await client.writeObject(source, to: bucket, as: objectName)
    }

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  /// Tests that task cancellation before or during resumable streaming upload throws `CancellationError`.
  @Test func resumableUploadStreamingTaskCancellationThrowsCancellationError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancelled-resumable-stream"
    let chunk = Data(repeating: 0x42, count: 1024)
    let sequence = makeAsyncStream(chunks: [chunk])
    let source = StreamSource(sequence: sequence)

    let client = try makeClient(registry: registry)

    let task = Task {
      // SAFETY: The `UnsafeCurrentTask` reference is only used synchronously to cancel the current
      // task and does not escape the closure.
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try await client.writeObject(source, to: bucket, as: objectName)
    }

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  /// Tests that task cancellation during retry backoff in resumable upload throws `CancellationError`.
  @Test func resumableUploadTaskCancellationDuringBackoffThrowsCancellationError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancel-backoff-resumable"
    let data = Data(repeating: 0x42, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)

    let sessionInitUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: sessionInitUrl)

    let client = try makeClient(registry: registry)
    let backoff = try ExponentialBackoff(initialDelay: .seconds(10), maximumDelay: .seconds(30))
    let options = WriteObjectOptions().with {
      $0.backoffPolicy = backoff
    }

    let task = Task {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }

    try await Task.sleep(for: .milliseconds(50))
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  /// Tests that task cancellation during resumeWriteObject throws `CancellationError`.
  @Test func resumeWriteObjectTaskCancellationThrowsCancellationError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let data = Data(repeating: 0x42, count: 10 * 1024 * 1024)
    let source = BytesSource(data: data)
    let queryUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=cancelled-test-id")

    let client = try makeClient(registry: registry)

    let task = Task {
      // SAFETY: The `UnsafeCurrentTask` reference is only used synchronously to cancel the current
      // task and does not escape the closure.
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)
    }

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  /// Tests that client-level `StorageClientOptions.writeObject.chunkSize` and `checksums` take effect when not overridden in per-call `WriteObjectOptions`.
  @Test func resumableUploadAppliesClientWriteObjectChunkSizeAndChecksumsDefaults() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "client-chunk-defaults"
    let clientChunkSize = 4 * 1024 * 1024  // 4MiB (instead of 8MiB default)
    let data = Data(repeating: 0x55, count: 8 * 1024 * 1024)  // 8MiB -> 2 chunks of 4MiB
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let chunkUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=client-chunk-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": chunkUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(clientChunkSize - 1)"]),
      for: chunkUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: chunkUrl)

    let clientOptions = StorageClientOptions().with {
      $0.client.endpoint = registry.endpoint
      $0.writeObject.chunkSize = clientChunkSize
      $0.writeObject.checksums = .off
    }
    let client = try StorageClient(clientOptions, mock: registry)

    // Pass per-call options that only set metadata; chunkSize and checksums should come from client defaults.
    let callOptions = WriteObjectOptions().with {
      $0.metadata = WriteObjectMetadata().with { $0.contentType = "application/octet-stream" }
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: callOptions)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(clientChunkSize - 1)/\(data.count)")
    #expect(
      requests[2].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(clientChunkSize)-\(data.count - 1)/\(data.count)")
    #expect(requests[2].value(forHTTPHeaderField: "x-goog-hash") == nil)
  }

  /// Verifies that both `Data`-backed and `NIOCore.ByteBuffer`-backed `ByteChunk` sources
  /// forward their exact payload bytes through `_HTTPClientRequest.setBody(byteChunk:)`.
  @Test func resumableUploadByteChunkBackingStorageForwarding() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"

    let baseData = Data((0..<1024).map { UInt8($0 & 0xFF) })
    let slicedData = baseData[128..<896]
    let byteBufferChunk = ByteChunk(Array(slicedData))

    for (index, source) in [
      BytesSource(data: slicedData),
      BytesSource(buffer: byteBufferChunk),
    ].enumerated() {
      let startUrl = registry.url(
        "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)-\(index)")
      let chunkUrl = registry.url(
        "/upload/storage/v1/b/\(bucket)/o?upload_id=chunk-backing-\(index)")

      registry.register(
        response: .success(
          statusCode: 200, data: Data(),
          headers: ["Location": chunkUrl.absoluteString]),
        for: startUrl)
      registry.register(
        response: .success(
          statusCode: 200,
          data: makeObjectJSON(
            name: "\(objectName)-\(index)", bucket: bucket, size: slicedData.count),
          headers: ["Content-Type": "application/json"]),
        for: chunkUrl)

      let client = try makeClient(registry: registry, uploadThreshold: 1)
      let object = try await client.writeObject(
        source, to: bucket, as: "\(objectName)-\(index)")
      #expect(object.name == "\(objectName)-\(index)")

      let chunkRequest = try #require(registry.lastRequest(for: chunkUrl))
      #expect(chunkRequest.httpBody == Data(slicedData))
    }
  }

  /// Tests resumable upload default streaming mode: seekable source with known size sends payload in a single streaming PUT request.
  @Test func resumableUploadStreamingSinglePut() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-object"
    let dataSize = 10 * 1024 * 1024  // 10MiB, exceeds 8MiB threshold and spans multiple 2MiB chunks
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let expectedCRC = _CRC32C.compute(data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-upload-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(expectedCRC)"),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].httpMethod == "PUT")
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(dataSize - 1)/\(dataSize)"
    )
    #expect(requests[1].value(forHTTPHeaderField: "Content-Length") == "\(dataSize)")
  }

  /// Tests resumable upload streaming mode when network interruption occurs during streaming PUT, verifying status query and resumption.
  @Test func resumableUploadStreamingInterruptedAndResumed() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-interrupted-object"
    let dataSize = 10 * 1024 * 1024  // 10MiB
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let fullCRC = _CRC32C.compute(data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-interrupted-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. Initial streaming PUT fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 3. Status query returns 308 with 2MiB committed and running hash
    let committedBytes: Int = 2 * 1024 * 1024
    let committedData = data.prefix(committedBytes)
    let committedCRC = _CRC32C.compute(committedData)
    let runningHashHeader = "crc32c=" + crc32cBase64(committedCRC)

    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [
          "Range": "bytes=0-\(committedBytes - 1)",
          "x-goog-running-hash": runningHashHeader,
        ]),
      for: sessionUrl)

    // 4. Resumed streaming PUT succeeds with 200
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(fullCRC)"),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 4)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].httpMethod == "PUT")
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(dataSize - 1)/\(dataSize)"
    )
    #expect(requests[2].httpMethod == "PUT")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[3].httpMethod == "PUT")
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(committedBytes)-\(dataSize - 1)/\(dataSize)")
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Length") == "\(dataSize - committedBytes)")
  }

  /// Tests resumable upload streaming mode when network interruption occurs and status query
  /// returns 308 without x-goog-running-hash, verifying that the client catches up the CRC32C seed
  /// from the seekable source before resuming stream.
  @Test func resumableUploadStreamingInterruptedAndResumedWithoutRunningHash() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-no-running-hash-object"
    let dataSize = 10 * 1024 * 1024  // 10MiB
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let fullCRC = _CRC32C.compute(data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-no-running-hash-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. Initial streaming PUT fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 3. Status query returns 308 with 2MiB committed WITHOUT x-goog-running-hash
    let committedBytes: Int = 2 * 1024 * 1024
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [
          "Range": "bytes=0-\(committedBytes - 1)"
        ]),
      for: sessionUrl)

    // 4. Resumed streaming PUT succeeds with 200
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(fullCRC)"),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 4)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].httpMethod == "PUT")
    #expect(
      requests[1].value(forHTTPHeaderField: "Content-Range")
        == "bytes 0-\(dataSize - 1)/\(dataSize)"
    )
    #expect(requests[2].httpMethod == "PUT")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[3].httpMethod == "PUT")
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Range")
        == "bytes \(committedBytes)-\(dataSize - 1)/\(dataSize)")
    #expect(
      requests[3].value(forHTTPHeaderField: "Content-Length") == "\(dataSize - committedBytes)")
  }

  /// Tests resumable upload streaming mode when interruption occurs after server already committed all bytes, verifying status query and finalization with seeded CRC32C.
  @Test func resumableUploadStreamingFullyCommittedOnInterruption() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-fully-committed-object"
    let dataSize = 10 * 1024 * 1024  // 10MiB
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let fullCRC = _CRC32C.compute(data)
    let runningHashHeader = "crc32c=" + crc32cBase64(fullCRC)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-fully-committed-id")

    // 1. Session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)

    // 2. Initial streaming PUT fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Unavailable".utf8),
        headers: [:]),
      for: sessionUrl)

    // 3. Status query returns 308 with all 10MiB committed and running hash
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [
          "Range": "bytes=0-\(dataSize - 1)",
          "x-goog-running-hash": runningHashHeader,
        ]),
      for: sessionUrl)

    // 4. Client finalizes with empty chunk bytes */10485760 and receives 200 OK
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(fullCRC)"),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(
      registry: registry,
      clientRetryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3)
    )
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 4)
    #expect(requests[0].httpMethod == "POST")
    #expect(requests[1].httpMethod == "PUT")
    #expect(requests[2].httpMethod == "PUT")
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
    #expect(requests[3].httpMethod == "PUT")
    #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes */\(dataSize)")
    #expect(
      requests[3].value(forHTTPHeaderField: "x-goog-hash") == "crc32c=\(crc32cBase64(fullCRC))")
  }

  /// Tests resumable upload streaming mode with a 0-byte object completing with Content-Range: bytes */0.
  @Test func resumableUploadStreamingZeroByteObject() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "empty-object"
    let data = Data()
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=empty-upload-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 0
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */0")
    #expect(requests[1].value(forHTTPHeaderField: "x-goog-hash") == "crc32c=AAAAAA==")
  }

  /// Tests resumable upload streaming mode detects CRC32C mismatch against server returned metadata.
  @Test func resumableUploadStreamingCRC32CMismatch() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-mismatch-object"
    let dataSize = 10 * 1024 * 1024
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-mismatch-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Server returns mismatched CRC32C in metadata
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: dataSize, crc32c: "99999999"),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    await #expect(throws: WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
  }

  /// Tests resumable upload streaming mode detects MD5 mismatch against server returned metadata.
  @Test func resumableUploadStreamingMD5Mismatch() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-md5-mismatch-object"
    let dataSize = 10 * 1024 * 1024
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-md5-mismatch-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Server returns mismatched MD5 in metadata
    let mismatchedMD5 = Data(repeating: 0xAA, count: 16).base64EncodedString()
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, md5Hash: mismatchedMD5),
        headers: nil),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.checksums = ChecksumOptions(crc32c: nil, md5: .auto)
    }
    await #expect(throws: WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: uploadOptions)
    }
  }

  /// Tests that seekable resumable uploads stamp and reuse `x-goog-gcs-idempotency-token` across session initiation retries (both unconditioned and with `ifGenerationMatch`), while omitting it on status query and data `PUT` requests.
  @Test(arguments: [nil, Int64(0)])
  func resumableSeekableSessionInitiationReusesIdempotencyToken(ifGenerationMatch: Int64?)
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "seekable-idempotency-token"
    let data = Data(repeating: 0x2A, count: 1024)
    let source = BytesSource(data: data)

    let querySuffix = ifGenerationMatch.map { "&ifGenerationMatch=\($0)" } ?? ""
    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)\(querySuffix)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=seekable-token-id")

    // 1. First session start fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: startUrl)
    // 2. Retried session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // 3. First data PUT fails transiently with 503 to also exercise status query PUT
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: sessionUrl)
    // 4. Status query PUT returns 308 (0 bytes committed)
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [:]),
      for: sessionUrl)
    // 5. Retried data PUT succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: ["Content-Type": "application/json"]),
      for: sessionUrl)

    let client = try makeClient(registry: registry, uploadThreshold: 0)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.backoffPolicy = fastBackoff
      if let ifGenerationMatch {
        $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = ifGenerationMatch }
      }
    }

    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 5)
    let token1 = requests[0].value(forHTTPHeaderField: idempotencyToken)
    let token2 = requests[1].value(forHTTPHeaderField: idempotencyToken)
    #expect(token1 != nil)
    #expect(token1 == token2)
    // Data PUTs and status query PUT must not carry an idempotency token
    #expect(requests[2].value(forHTTPHeaderField: idempotencyToken) == nil)
    #expect(requests[3].value(forHTTPHeaderField: idempotencyToken) == nil)
    #expect(requests[4].value(forHTTPHeaderField: idempotencyToken) == nil)
  }

  /// Tests that non-seekable streaming resumable uploads stamp and reuse `x-goog-gcs-idempotency-token` across session initiation retries (unconditioned, conditioned, and `idempotent = false`), while omitting it on chunk `PUT` requests.
  @Test(arguments: [
    (ifGenerationMatch: nil as Int64?, idempotent: nil as Bool?),
    (ifGenerationMatch: 0, idempotent: nil),
    (ifGenerationMatch: 0, idempotent: false),
  ])
  func resumableNonSeekableSessionInitiationReusesIdempotencyToken(
    config: (ifGenerationMatch: Int64?, idempotent: Bool?)
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-idempotency-token"
    let chunkSize = 256 * 1024
    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: 1, totalSize: UInt64(chunkSize))

    let querySuffix = config.ifGenerationMatch.map { "&ifGenerationMatch=\($0)" } ?? ""
    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)\(querySuffix)")
    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-token-id")

    // 1. First session start fails with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: startUrl)
    // 2. Retried session start succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // 3. Chunk PUT succeeds
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: chunkSize),
        headers: ["Content-Type": "application/json"]),
      for: sessionUrl)

    let client = try makeClient(registry: registry, uploadThreshold: 0)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.backoffPolicy = fastBackoff
      $0.idempotent = config.idempotent
      if let gen = config.ifGenerationMatch {
        $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = gen }
      }
    }

    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    let token1 = requests[0].value(forHTTPHeaderField: idempotencyToken)
    let token2 = requests[1].value(forHTTPHeaderField: idempotencyToken)
    #expect(token1 != nil)
    #expect(token1 == token2)
    #expect(requests[2].value(forHTTPHeaderField: idempotencyToken) == nil)
  }

  /// Tests that resuming an existing upload session via `resumeWriteObject(uploadId:)` omits `x-goog-gcs-idempotency-token` on status query and data `PUT` requests even when `idempotent = true` and `ifGenerationMatch` are set.
  @Test func resumeWriteObjectOmitsIdempotencyToken() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "resumed-without-token"
    let data = Data(repeating: 0x5A, count: 8192)
    let source = BytesSource(data: data)

    let sessionUrl = registry.url("/upload/storage/v1/b/\(bucket)/o?upload_id=existing-session-id")

    // 1. Initial status query fails transiently with 503
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: sessionUrl)
    // 2. Retried status query reports bytes 0-4095 committed
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-4095"]),
      for: sessionUrl)
    // 3. Remaining data PUT completes the upload
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: ["Content-Type": "application/json"]),
      for: sessionUrl)

    let client = try makeClient(registry: registry)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.idempotent = true
      $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
      $0.backoffPolicy = fastBackoff
    }

    let object = try await client.resumeWriteObject(
      source, uploadId: sessionUrl.absoluteString, options: options)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    for request in requests {
      #expect(request.httpMethod == "PUT")
      #expect(request.value(forHTTPHeaderField: idempotencyToken) == nil)
    }
  }

  private static let untrustedLocationURIs = [
    "http://storage.googleapis.com/upload/storage/v1/b/test-bucket/o?upload_id=downgrade",
    "https://storage.other-universe.com/upload/storage/v1/b/test-bucket/o?upload_id=cross-universe",
    "https://evil.example.com/upload/storage/v1/b/test-bucket/o?upload_id=untrusted-host",
    "https://storage.googleapis.com:8443/upload/storage/v1/b/test-bucket/o?upload_id=wrong-port",
    "/upload/storage/v1/b/test-bucket/o?upload_id=relative",
  ]

  private func makeUntrustedLocationClient(
    badLocation: String,
    bucket: String = "test-bucket",
    objectName: String = "test-object"
  ) throws -> (client: StorageClient, registry: MockRegistry) {
    let registry = MockRegistry.create()
    let startUrl =
      "https://storage.googleapis.com/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)"
    registry.register(
      response: .success(
        statusCode: 200,
        data: Data(),
        headers: ["Location": badLocation]
      ),
      for: startUrl
    )
    let clientOptions = try StorageClientOptions().with {
      $0.client = try .init().with {
        $0.credentials = try Credentials(configuration: .apiKey("sensitive-api-key"))
      }
      $0.writeObject.resumableUploadThreshold = 0
      $0.writeObject.resumePolicy = AlwaysResume<WriteObjectDetails>.unbounded()
    }
    let client = try StorageClient(clientOptions, mock: registry, environment: [:])
    return (client, registry)
  }

  /// Tests that seekable `writeObject` rejects untrusted, cross-universe, or downgraded `Location` URIs before seeking/reading the source, leaking credentials, or retrying under `AlwaysResume`.
  @Test(arguments: Self.untrustedLocationURIs)
  func resumableSeekableStartRejectsUntrustedLocation(badLocation: String) async throws {
    let (client, registry) = try makeUntrustedLocationClient(badLocation: badLocation)
    let seekableSource = MockUploadSource(
      totalSize: 1024,
      read: [
        { _ in
          Issue.record("Seekable source must not be read when Location is invalid")
          return nil
        }
      ],
      seek: [
        { _ in
          Issue.record("Seekable source must not be sought when Location is invalid")
        }
      ]
    )
    let error = await expectUploadError {
      try await client.writeObject(seekableSource, to: "test-bucket", as: "test-object")
    }
    if case .requestError(.badURL(let rejected)) = error {
      #expect(rejected == badLocation)
    } else {
      Issue.record("Expected .requestError(.badURL), got \(String(describing: error))")
    }
    #expect(registry.recordedRequests().count == 1)
  }

  /// Tests that non-seekable streaming `writeObject` rejects untrusted, cross-universe, or downgraded `Location` URIs before consuming stream chunks, leaking credentials, or retrying under `AlwaysResume`.
  @Test(arguments: Self.untrustedLocationURIs)
  func resumableStreamingStartRejectsUntrustedLocation(badLocation: String) async throws {
    struct UnreadDataSequence: AsyncSequence, Sendable {
      typealias Element = Data
      struct AsyncIterator: AsyncIteratorProtocol {
        mutating func next() async throws -> Data? {
          Issue.record("Non-seekable stream must not be consumed when Location is invalid")
          return nil
        }
      }
      func makeAsyncIterator() -> AsyncIterator { AsyncIterator() }
    }
    let (client, registry) = try makeUntrustedLocationClient(badLocation: badLocation)
    let nonSeekableSource = StreamSource(sequence: UnreadDataSequence())
    let error = await expectUploadError {
      try await client.writeObject(nonSeekableSource, to: "test-bucket", as: "test-object")
    }
    if case .requestError(.badURL(let rejected)) = error {
      #expect(rejected == badLocation)
    } else {
      Issue.record("Expected .requestError(.badURL), got \(String(describing: error))")
    }
    #expect(registry.recordedRequests().count == 1)
  }

  /// Tests that `resumeWriteObject` rejects untrusted, downgraded, cross-universe, or cross-region `uploadId` URIs immediately without seeking the source, sending requests, or looping under `AlwaysResume`.
  @Test(arguments: [
    // Plaintext HTTP downgrade when client uses default HTTPS endpoint
    (
      endpoint: nil as String?,
      universeDomain: "googleapis.com",
      badUploadId: "http://storage.googleapis.com/upload/storage/v1/b/bkt/o?upload_id=1"
    ),
    // Different universe domain (`other-universe.com` vs configured `googleapis.com`)
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      badUploadId: "https://storage.other-universe.com/upload/storage/v1/b/bkt/o?upload_id=1"
    ),
    // Cross-region session URI when client is pinned to `us-central1` regional endpoint
    (
      endpoint: "https://storage.us-central1.rep.googleapis.com",
      universeDomain: "googleapis.com",
      badUploadId:
        "https://storage.europe-west1.rep.googleapis.com/upload/storage/v1/b/bkt/o?upload_id=1"
    ),
    // Default GCS host rejected when client is configured with a custom non-universe proxy endpoint
    (
      endpoint: "https://my-proxy.example.com:8443",
      universeDomain: "googleapis.com",
      badUploadId: "https://storage.googleapis.com/upload/storage/v1/b/bkt/o?upload_id=1"
    ),
    // Plaintext HTTP downgrade on a custom HTTPS proxy endpoint
    (
      endpoint: "https://my-proxy.example.com:8443",
      universeDomain: "googleapis.com",
      badUploadId: "http://my-proxy.example.com:8443/upload/storage/v1/b/bkt/o?upload_id=1"
    ),
  ])
  func resumeWriteObjectRejectsInvalidUploadId(
    endpoint: String?,
    universeDomain: String,
    badUploadId: String
  ) async throws {
    let registry = MockRegistry.create()
    let source = MockUploadSource(
      totalSize: 1024,
      read: [
        { _ in
          Issue.record("Source must not be read when uploadId is invalid")
          return nil
        }
      ],
      seek: [
        { _ in
          Issue.record("Source must not be sought when uploadId is invalid")
        }
      ]
    )
    let clientOptions = try StorageClientOptions().with {
      $0.client = try .init().with {
        $0.endpoint = endpoint
        $0.universeDomain = universeDomain
        $0.credentials = try Credentials(configuration: .anonymous)
      }
      $0.writeObject.resumePolicy = AlwaysResume<WriteObjectDetails>.unbounded()
    }
    let client = try StorageClient(clientOptions, mock: registry, environment: [:])

    let error = await expectUploadError {
      try await client.resumeWriteObject(source, uploadId: badUploadId)
    }
    if case .requestError(.badURL(let rejected)) = error {
      #expect(rejected == badUploadId)
    } else {
      Issue.record("Expected .requestError(.badURL), got \(String(describing: error))")
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  /// Tests that `resumeWriteObject` routes status query and data `PUT` requests via a configured VPC-SC endpoint when given a standard `storage.<universeDomain>` session URI.
  @Test func resumeWriteObjectRoutesViaVPCSCEndpoint() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "vpc-resumed-object"
    let data = Data(repeating: 0x33, count: 4096)
    let source = BytesSource(data: data)

    let sessionUploadId =
      "https://storage.my-universe.com/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=vpc-123"
    let expectedRoutedUrl =
      "https://private.my-universe.com/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&upload_id=vpc-123"

    registry.register(
      response: .success(
        statusCode: 308,
        data: Data(),
        headers: ["Range": "bytes=0-1023"]
      ),
      for: expectedRoutedUrl
    )
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: ["Content-Type": "application/json"]
      ),
      for: expectedRoutedUrl
    )

    let clientOptions = try StorageClientOptions().with {
      $0.client = try .init().with {
        $0.endpoint = "https://private.my-universe.com"
        $0.universeDomain = "my-universe.com"
        $0.credentials = try Credentials(configuration: .anonymous)
      }
    }
    let client = try StorageClient(clientOptions, mock: registry, environment: [:])
    let object = try await client.resumeWriteObject(source, uploadId: sessionUploadId)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    for request in requests {
      #expect(request.urlString == expectedRoutedUrl)
      #expect(request.value(forHTTPHeaderField: "Host") == "storage.my-universe.com")
    }
  }

  /// Verifies that `queryUploadStatus` rejects an RFC 7538 `308 Permanent Redirect` carrying a
  /// disallowed cross-origin `Location` header instead of treating it as `308 Resume Incomplete`.
  @Test func resumableUploadStatusQueryRejectsCrossOrigin308Location() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "status-query-308-redirect"
    let chunkSize = 256 * 1024
    let data = Data(repeating: 0x33, count: chunkSize * 2)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=status-query-redirect-id")
    let evilRedirect = "https://evil.example.com/steal"

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // First chunk hits transient 503, triggering `queryUploadStatus`.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // Status query returns 308 with a disallowed cross-origin Location header.
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Location": evilRedirect]),
      for: sessionUrl)

    let client = try makeClient(registry: registry, uploadThreshold: 0)
    let uploadOptions = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.checksums = .off
    }

    let error = await #expect(throws: WriteObjectError.self) {
      _ = try await client.writeObject(
        source, to: bucket, as: objectName, options: uploadOptions)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 308)
      #expect(details.headers["Location"] == evilRedirect)
    } else {
      Issue.record(
        "Expected WriteObjectError.requestError(.http(308)), got \(String(describing: error))"
      )
    }
    #expect(registry.recordedRequests().count == 3)
  }

  /// Verifies that an empty finalization `PUT` (`bytes */TOTAL`) receiving HTTP `308` fails fast
  /// instead of spinning in an unbounded finalization loop.
  @Test func resumableUploadEmptyFinalization308FailsFast() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "empty-finalization-308"
    let dataSize = 256 * 1024
    let data = Data(repeating: 0x44, count: dataSize)
    let source = BytesSource(data: data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=empty-finalization-308-id")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Initial streaming PUT fails with 503.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // Status query reports all bytes already committed -> triggers empty finalization PUT.
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: ["Range": "bytes=0-\(dataSize - 1)"]),
      for: sessionUrl)
    // Empty finalization PUT unexpectedly returns 308 instead of 200 OK.
    registry.register(
      response: .success(statusCode: 308, data: Data(), headers: [:]),
      for: sessionUrl)

    let client = try makeClient(registry: registry, uploadThreshold: 0)
    let uploadOptions = WriteObjectOptions().with {
      $0.checksums = .off
    }

    let error = await #expect(throws: WriteObjectError.self) {
      _ = try await client.writeObject(
        source, to: bucket, as: objectName, options: uploadOptions)
    }
    if case .unexpectedServerResponse(let statusCode, _) = error {
      #expect(statusCode == 308)
    } else {
      Issue.record(
        "Expected WriteObjectError.unexpectedServerResponse(308), got \(String(describing: error))"
      )
    }
    #expect(registry.recordedRequests().count == 4)
  }

  @Test(arguments: [
    ("projects/_/buckets/a?b#c", "a%3Fb%23c"),
    ("projects/_/buckets/%2e%2e", "%252e%252e"),
  ])
  func resumableUploadEncodesBucketPathSegment(
    bucket: String, encodedBucket: String
  ) async throws {
    let registry = MockRegistry.create()
    let objectName = "test-object"
    let payload = Data("resumable-bucket-encoded".utf8)
    let startUrl = registry.url(
      "/upload/storage/v1/b/\(encodedBucket)/o?uploadType=resumable&name=\(objectName)"
    )
    let sessionUrl = registry.url("/upload/storage/v1/b/session-bucket/o?upload_id=encoded-id")

    registry.register(
      response: .success(
        statusCode: 200,
        data: Data(),
        headers: ["Location": sessionUrl.absoluteString]
      ),
      for: startUrl
    )
    let responseJson = """
      {
        "name": "\(objectName)",
        "bucket": "test-bucket",
        "size": "\(payload.count)"
      }
      """
    registry.register(
      response: .success(statusCode: 200, data: Data(responseJson.utf8), headers: [:]),
      for: sessionUrl
    )

    let client = try makeClient(registry: registry, uploadThreshold: 0)
    let object = try await client.writeObject(
      BytesSource(data: payload), to: bucket, as: objectName,
      options: WriteObjectOptions().with { $0.checksums = .off }
    )
    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].url?.absoluteString == startUrl.absoluteString)
  }

  @Test(arguments: [
    "",
    "../other-bucket",
    "projects/_/buckets/..",
  ])
  func resumableSeekableUploadRejectsInvalidBucketWithoutReadingOrSending(
    bucket: String
  ) async throws {
    let registry = MockRegistry.create()
    let source = MockUploadSource(totalSize: 16)
    let client = try makeClient(
      registry: registry,
      uploadResumePolicy: AlwaysResume<WriteObjectDetails>.unbounded(),
      uploadThreshold: 0
    )

    let error = await #expect(throws: WriteObjectError.self) {
      _ = try await client.writeObject(source, to: bucket, as: "test-object")
    }
    guard case .requestError(.binding) = error else {
      Issue.record(
        "Expected WriteObjectError.requestError(.binding), got \(String(describing: error))"
      )
      return
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  @Test(arguments: [
    "",
    "../other-bucket",
    "projects/_/buckets/..",
  ])
  func resumableStreamingUploadRejectsInvalidBucketWithoutReadingOrSending(
    bucket: String
  ) async throws {
    struct FailIfReadSource: WriteObjectSource {
      struct UnexpectedReadError: Error {}
      var totalSize: UInt64? { nil }
      mutating func read(maxBytes: Int) async throws -> ByteChunk? {
        throw UnexpectedReadError()
      }
    }

    let registry = MockRegistry.create()
    let client = try makeClient(
      registry: registry,
      uploadResumePolicy: AlwaysResume<WriteObjectDetails>.unbounded(),
      uploadThreshold: 0
    )

    let error = await #expect(throws: WriteObjectError.self) {
      _ = try await client.writeObject(FailIfReadSource(), to: bucket, as: "test-object")
    }
    guard case .requestError(.binding) = error else {
      Issue.record(
        "Expected WriteObjectError.requestError(.binding), got \(String(describing: error))"
      )
      return
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  /// Verifies that a default streaming seekable upload (`chunkSize == nil`, `crc32c == .auto`)
  /// validates the object's CRC32C when a transient error occurs after the server commits the
  /// final bytes and completion is recovered via `queryUploadStatus` (`200 OK`).
  @Test(arguments: [true, false])
  func resumableUploadStreamingStatusRecoveryValidatesCRC32C(matching: Bool) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-recovery-crc32c-\(matching)"
    let dataSize = 10 * 1024 * 1024
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let fullCRC = _CRC32C.compute(data)
    let serverCRC = matching ? fullCRC : (fullCRC ^ 1)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-recovery-crc-\(matching)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Streaming PUT fails transiently after bytes are transmitted.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // Status recovery query returns 200 OK with finalized object metadata.
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(serverCRC)"),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry)

    if matching {
      let object = try await client.writeObject(
        source, to: bucket, as: objectName, options: options)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.writeObject(source, to: bucket, as: objectName, options: options)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    #expect(requests[2].value(forHTTPHeaderField: "Content-Range") == "bytes */*")
  }

  /// Verifies that a streaming seekable upload configured with `md5: .auto` validates the
  /// server's MD5 digest when completion is recovered via `queryUploadStatus`.
  @Test(arguments: [true, false])
  func resumableUploadStreamingStatusRecoveryValidatesMD5(matching: Bool) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-recovery-md5-\(matching)"
    let dataSize = 10 * 1024 * 1024
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let fullMD5 = Data(Insecure.MD5.hash(data: data)).base64EncodedString()
    let wrongMD5 = Data(repeating: 0xAA, count: 16).base64EncodedString()
    let serverMD5 = matching ? fullMD5 : wrongMD5

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-recovery-md5-\(matching)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, md5Hash: serverMD5),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.checksums = ChecksumOptions(crc32c: nil, md5: .auto)
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry)

    if matching {
      let object = try await client.writeObject(
        source, to: bucket, as: objectName, options: options)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.writeObject(source, to: bucket, as: objectName, options: options)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    #expect(registry.recordedRequests().count == 3)
  }

  /// Verifies CRC32C validation on status-recovery completion after an earlier mid-stream
  /// interruption reseeded CRC32C from `x-goog-running-hash`.
  @Test(arguments: [true, false])
  func resumableUploadStreamingStatusRecoveryAfterMidStreamSeedValidatesCRC32C(
    matching: Bool
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-seeded-recovery-\(matching)"
    let dataSize = 10 * 1024 * 1024
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let committedBytes = 2 * 1024 * 1024
    let committedCRC = _CRC32C.compute(data.prefix(committedBytes))
    let fullCRC = _CRC32C.compute(data)
    let serverCRC = matching ? fullCRC : (fullCRC ^ 1)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-seeded-recovery-\(matching)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // 1. Initial streaming PUT fails with 503.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // 2. Status query reports 2MiB committed with running CRC32C seed.
    registry.register(
      response: .success(
        statusCode: 308, data: Data(),
        headers: [
          "Range": "bytes=0-\(committedBytes - 1)",
          "x-goog-running-hash": "crc32c=\(crc32cBase64(committedCRC))",
        ]),
      for: sessionUrl)
    // 3. Resumed streaming PUT hits an I/O interruption after the server commits final bytes.
    registry.register(
      response: .failure(URLError(.networkConnectionLost)),
      for: sessionUrl)
    // 4. Status recovery returns 200 OK with finalized object metadata.
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(serverCRC)"),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry)

    if matching {
      let object = try await client.writeObject(
        source, to: bucket, as: objectName, options: options)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.writeObject(source, to: bucket, as: objectName, options: options)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    #expect(registry.recordedRequests().count == 5)
  }

  /// Verifies that status-recovery completion skips checksum validation when `checksums == .off`.
  @Test func resumableUploadStreamingStatusRecoverySkipsValidationWhenChecksumsOff() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-recovery-checksums-off"
    let dataSize = 10 * 1024 * 1024
    let data = Data((0..<dataSize).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let wrongCRC = _CRC32C.compute(data) ^ 1

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=streaming-recovery-off")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: dataSize, crc32c: "\(wrongCRC)"),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.checksums = .off
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    #expect(registry.recordedRequests().count == 3)
  }

  /// Verifies that when status recovery returns `.done(object)` while only a prefix of a seekable
  /// source has been hashed (`bytesHashed < totalSize`), the client hashes the remaining tail
  /// before validating—catching truncated server objects and accepting full-object matches.
  @Test(arguments: [true, false])
  func resumableUploadStatusRecoveryCatchesUpPartialHash(fullObjectMatch: Bool) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "partial-hash-recovery-\(fullObjectMatch)"
    let chunkSize = 256 * 1024
    let data = Data((0..<(chunkSize * 2)).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let partialCRC = _CRC32C.compute(data.prefix(chunkSize))
    let fullCRC = _CRC32C.compute(data)
    let serverCRC = fullObjectMatch ? fullCRC : partialCRC

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=partial-hash-recovery-\(fullObjectMatch)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Chunk 1 (only first 256 KiB hashed) fails transiently.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // Status query returns 200 OK with either the full-object CRC32C or the truncated chunk-1 CRC32C.
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: data.count, crc32c: "\(serverCRC)"),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry, uploadThreshold: 0)

    if fullObjectMatch {
      let object = try await client.writeObject(
        source, to: bucket, as: objectName, options: options)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.writeObject(source, to: bucket, as: objectName, options: options)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    #expect(registry.recordedRequests().count == 3)
  }

  /// Verifies that `resumeWriteObject` validates auto CRC32C against the local source when the
  /// server immediately reports `.done(object)` on the initial status query.
  @Test(arguments: [true, false])
  func resumeWriteObjectAlreadyCompletedValidatesAutoCRC32C(matching: Bool) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "resume-done-crc32c-\(matching)"
    let data = Data((0..<(512 * 1024)).map { UInt8($0 % 251) })
    let source = BytesSource(data: data)
    let fullCRC = _CRC32C.compute(data)
    let serverCRC = matching ? fullCRC : (fullCRC ^ 1)

    let queryUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=already-done-crc-\(matching)")
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: data.count, crc32c: "\(serverCRC)"),
        headers: nil),
      for: queryUrl)

    let client = try makeClient(registry: registry)
    if matching {
      let object = try await client.resumeWriteObject(
        source, uploadId: queryUrl.absoluteString)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.resumeWriteObject(source, uploadId: queryUrl.absoluteString)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    #expect(registry.recordedRequests().count == 1)
  }

  /// Verifies that `resumeWriteObject` with a precomputed `.value(...)` checksum rejects a
  /// mismatched server digest on an already-completed session without seeking or reading `source`.
  @Test func resumeWriteObjectAlreadyCompletedRejectsMismatchedProvidedCRC32CWithoutReadingSource()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "resume-done-provided-mismatch"
    let source = MockUploadSource(
      totalSize: 1024,
      read: [
        { _ in
          Issue.record("Source must not be read when only precomputed checksums are configured")
          return nil
        }
      ],
      seek: [
        { _ in
          Issue.record("Source must not be sought when only precomputed checksums are configured")
        }
      ]
    )

    let queryUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=already-done-provided-mismatch")
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: 1024, crc32c: "\(UInt32(0x1234_5678))"),
        headers: nil),
      for: queryUrl)

    let options = WriteObjectOptions().with {
      $0.checksums = ChecksumOptions(crc32c: 0xDEAD_BEEF)
    }
    let client = try makeClient(registry: registry)
    let error = await expectUploadError {
      try await client.resumeWriteObject(
        source, uploadId: queryUrl.absoluteString, options: options)
    }
    if case .unexpectedServerResponse(let statusCode, let message) = error {
      #expect(statusCode == 200)
      #expect(message.contains("Checksum mismatch"))
    } else {
      Issue.record(
        "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
      )
    }
    #expect(registry.recordedRequests().count == 1)
  }

  /// Verifies that non-seekable chunked uploads validate checksums when final-chunk status
  /// recovery returns `.done(object)`.
  @Test(arguments: [true, false])
  func resumableNonSeekableUploadStatusRecoveryValidatesCRC32C(matching: Bool) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "non-seekable-recovery-crc-\(matching)"
    let chunkSize = 256 * 1024
    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: 1, totalSize: UInt64(chunkSize))
    let expectedCRC = _CRC32C.compute(Data(repeating: 1, count: chunkSize))
    let serverCRC = matching ? expectedCRC : (expectedCRC ^ 1)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=non-seekable-recovery-\(matching)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Final chunk PUT fails transiently after being transmitted.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // Status query returns 200 OK with either a matching or mismatched CRC32C.
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: chunkSize, crc32c: "\(serverCRC)"),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry, uploadThreshold: 0)
    if matching {
      let object = try await client.writeObject(
        source, to: bucket, as: objectName, options: options)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.writeObject(source, to: bucket, as: objectName, options: options)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    #expect(registry.recordedRequests().count == 3)
  }

  /// Verifies that non-seekable chunked uploads catch up buffered lookahead and remaining stream
  /// bytes before validating when the server prematurely returns `.done(object)` on a non-final
  /// chunk (catching truncated objects and accepting full-object matches).
  @Test(arguments: [true, false])
  func resumableNonSeekableUploadPrematureDoneCatchesUpAndValidatesCRC32C(
    fullObjectMatch: Bool
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "non-seekable-premature-done-\(fullObjectMatch)"
    let chunkSize = 256 * 1024
    let source = DynamicComputationSource(chunkSize: chunkSize, totalChunks: 3, totalSize: nil)
    let chunk1Data = Data(repeating: 1, count: chunkSize)
    let fullData =
      chunk1Data + Data(repeating: 2, count: chunkSize) + Data(repeating: 3, count: chunkSize)
    let serverCRC =
      fullObjectMatch ? _CRC32C.compute(fullData) : _CRC32C.compute(chunk1Data)

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=non-seekable-premature-\(fullObjectMatch)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Chunk 1 fails transiently before chunks 2 and 3 are uploaded.
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: [:]),
      for: sessionUrl)
    // Status recovery returns 200 OK prematurely.
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: fullData.count, crc32c: "\(serverCRC)"),
        headers: nil),
      for: sessionUrl)

    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.backoffPolicy = fastBackoff
    }
    let client = try makeClient(registry: registry, uploadThreshold: 0)
    if fullObjectMatch {
      let object = try await client.writeObject(
        source, to: bucket, as: objectName, options: options)
      #expect(object.name == objectName)
    } else {
      let error = await expectUploadError {
        try await client.writeObject(source, to: bucket, as: objectName, options: options)
      }
      if case .unexpectedServerResponse(let statusCode, let message) = error {
        #expect(statusCode == 200)
        #expect(message.contains("Checksum mismatch"))
      } else {
        Issue.record(
          "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
        )
      }
    }
    #expect(registry.recordedRequests().count == 3)
  }

  /// Verifies that non-seekable chunked uploads reject a mismatched precomputed `.value(...)`
  /// CRC32C when the server prematurely returns `.done(object)` on a non-final chunk.
  @Test func resumableNonSeekableUploadPrematureDoneRejectsMismatchedProvidedCRC32C() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "non-seekable-premature-provided-mismatch"
    let chunkSize = 256 * 1024
    let source = DynamicComputationSource(
      chunkSize: chunkSize, totalChunks: 2, totalSize: UInt64(chunkSize * 2))

    let startUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=resumable&name=\(objectName)")
    let sessionUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?upload_id=non-seekable-premature-provided")

    registry.register(
      response: .success(
        statusCode: 200, data: Data(),
        headers: ["Location": sessionUrl.absoluteString]),
      for: startUrl)
    // Chunk 1 directly receives a premature 200 OK with a mismatched CRC32C.
    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(
          name: objectName, bucket: bucket, size: chunkSize * 2,
          crc32c: "\(UInt32(0x1234_5678))"),
        headers: nil),
      for: sessionUrl)

    let options = WriteObjectOptions().with {
      $0.chunkSize = chunkSize
      $0.checksums = ChecksumOptions(crc32c: 0xDEAD_BEEF)
    }
    let client = try makeClient(registry: registry, uploadThreshold: 0)
    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }
    if case .unexpectedServerResponse(let statusCode, let message) = error {
      #expect(statusCode == 200)
      #expect(message.contains("Checksum mismatch"))
    } else {
      Issue.record(
        "Expected WriteObjectError.unexpectedServerResponse(200), got \(String(describing: error))"
      )
    }
    #expect(registry.recordedRequests().count == 2)
  }
}

// MARK: - Test Helper Sources

/// A non-seekable computational upload source generating deterministic bytes on-demand.
private struct DynamicComputationSource: WriteObjectSource {
  let chunkSize: Int
  let totalChunks: Int
  let totalSize: UInt64?
  private var currentChunk: Int = 0

  init(chunkSize: Int, totalChunks: Int, totalSize: UInt64?) {
    self.chunkSize = chunkSize
    self.totalChunks = totalChunks
    self.totalSize = totalSize
  }

  mutating func read(maxBytes: Int) async throws -> ByteChunk? {
    guard currentChunk < totalChunks else { return nil }
    let count = min(maxBytes, chunkSize)
    let byteVal = UInt8((currentChunk + 1) % 256)
    currentChunk += 1
    return ByteChunk(Data(repeating: byteVal, count: count))
  }
}

/// A seekable computational upload source that can re-initialize its generator to any offset.
private struct SeekableComputationSource: SeekableWriteObjectSource {
  let chunkSize: Int
  let totalChunks: Int
  let totalSize: UInt64?
  private var currentOffset: UInt64 = 0

  init(chunkSize: Int, totalChunks: Int) {
    self.chunkSize = chunkSize
    self.totalChunks = totalChunks
    self.totalSize = UInt64(chunkSize * totalChunks)
  }

  mutating func read(maxBytes: Int) async throws -> ByteChunk? {
    guard let totalSize = totalSize, currentOffset < totalSize else { return nil }
    let bytesToRead = min(UInt64(maxBytes), totalSize - currentOffset)
    guard bytesToRead > 0 else { return nil }
    let chunkIndex = Int(currentOffset / UInt64(chunkSize))
    let byteVal = UInt8((chunkIndex + 1) % 256)
    currentOffset += bytesToRead
    return ByteChunk(Data(repeating: byteVal, count: Int(bytesToRead)))
  }

  mutating func seek(to offset: UInt64) async throws {
    guard let total = totalSize, offset <= total else {
      throw WriteObjectSourceError.offsetOutOfBounds(offset: offset, size: totalSize ?? 0)
    }
    self.currentOffset = offset
  }
}

/// Helper function to create an `AsyncStream<Data>` with asynchronous yielding.
private func makeAsyncStream(chunks: [Data], delayNanoseconds: UInt64 = 1_000_000) -> AsyncStream<
  Data
> {
  return AsyncStream { continuation in
    Task {
      for chunk in chunks {
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        continuation.yield(chunk)
      }
      continuation.finish()
    }
  }
}
