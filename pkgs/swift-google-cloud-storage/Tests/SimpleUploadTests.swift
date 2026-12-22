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
import NIOCore
import Testing

@Suite struct SimpleUploadTests {
  private func sampleKey() -> (data: Data, keyBase64: String, keyHashBase64: String) {
    let keyData = Data(repeating: 0x42, count: 32)
    let keyBase64 = keyData.base64EncodedString()
    let sha256Digest = SHA256.hash(data: keyData)
    let keyHashBase64 = Data(sha256Digest).base64EncodedString()
    return (keyData, keyBase64, keyHashBase64)
  }

  private func makeClient(
    registry: MockRegistry,
    retryPolicy: (any RetryPolicy)? = nil,
    uploadResumePolicy: (any ResumePolicy<WriteObjectDetails>)? = nil,
    uploadThreshold: Int? = nil
  ) throws -> StorageClient {
    let options = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = registry.endpoint
        $0.credentials = try! Credentials(configuration: .anonymous)
        if let retryPolicy {
          $0.retryPolicy = retryPolicy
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

  /// Tests a successful simple (single-part) upload for payloads smaller than the 8MB resumable threshold.
  @Test func simpleUploadSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data("{\"name\":\"\(objectName)\"}".utf8),
        headers: ["Content-Type": "application/json"]),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  /// Tests error propagation when the underlying `UploadSource` fails to read source data during a simple upload.
  @Test func simpleUploadSourceReadError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    struct DummyError: Error {}
    let source = MockUploadSource(
      totalSize: UInt64(data.count),
      read: [{ _ in throw DummyError() }]
    )

    let client = try makeClient(registry: registry)

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .sourceError(let underlying) = error {
      #expect(underlying is DummyError)
    } else {
      Issue.record(
        "Expected WriteObjectError.sourceError(DummyError), got \(String(describing: error))")
    }
    #expect(source.isExhausted)
  }

  /// Tests handling of network failure (URLError) during a simple upload.
  @Test func simpleUploadNetworkFailure() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .failure(URLError(.cannotConnectToHost)),
      for: simpleUploadUrl)

    let client = try makeClient(
      registry: registry, uploadResumePolicy: NeverResume<WriteObjectDetails>())

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .requestError(.io(let underlying as URLError)) = error {
      #expect(underlying.code == URLError.cannotConnectToHost)
    } else {
      Issue.record(
        "Expected WriteObjectError.requestError(.io(URLError)), got \(String(describing: error))")
    }
  }

  /// Tests handling of HTTP error responses (e.g., HTTP 400) during a simple upload.
  @Test func simpleUploadHTTPError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 400, data: Data("Bad Request".utf8),
        headers: nil),
      for: simpleUploadUrl)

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

  /// Tests handling of malformed/invalid JSON returned by GCS on a simple upload.
  @Test func simpleUploadInvalidJSONError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let data = Data(repeating: 1, count: 1 * 1024 * 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: Data("invalid json content".utf8),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .requestError(.malformedResponse) = error {
      // Expected
    } else {
      Issue.record("Expected .requestError(.malformedResponse), got \(String(describing: error))")
    }
  }

  /// Tests error handling when `UploadSource.read` unexpectedly returns `nil` before payload bytes are read.
  @Test func simpleUploadSourceReturnsNil() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-object"
    let source = MockUploadSource(
      totalSize: 1024,
      read: [
        { _ in nil },
        { _ in nil },
      ],
      seek: [
        { offset in #expect(offset == 0) },
        { offset in #expect(offset == 0) },
      ]
    )

    let client = try makeClient(registry: registry)

    let error = await expectUploadError {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .internalError(let message) = error {
      #expect(message == "Failed to read data from source")
    }
    #expect(source.isExhausted)
  }

  @Test func simpleUploadWithCSEKHeaders() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-csek-object"
    let data = Data(repeating: 1, count: 1024)
    let source = BytesSource(data: data)

    let sample = sampleKey()
    let csek = try CustomerEncryptionKeyOptions(key: sample.data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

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
        statusCode: 200, data: responseJSON.data(using: .utf8)!,
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with { $0.customerEncryptionKey = csek }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.customerEncryption?.encryptionAlgorithm == "AES256")
    #expect(object.customerEncryption?.keySha256 == sample.keyHashBase64)

    let requests = registry.recordedRequests()
    #expect(!requests.isEmpty)
    let uploadReq = requests.first {
      $0.url?.path.contains("/upload/storage/v1/b/\(bucket)/o") == true
    }
    #expect(uploadReq != nil)
    #expect(uploadReq?.value(forHTTPHeaderField: "x-goog-encryption-algorithm") == "AES256")
    #expect(uploadReq?.value(forHTTPHeaderField: "x-goog-encryption-key") == sample.keyBase64)
    #expect(
      uploadReq?.value(forHTTPHeaderField: "x-goog-encryption-key-sha256") == sample.keyHashBase64)
  }

  /// Tests that a 503 (unavailable) response during simple upload is retryable when idempotency is enabled.
  @Test func simpleUploadTransientFailureRetriesAndSucceeds() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-simple-retry"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    // 1. First attempt fails with 503 Service Unavailable
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    // 2. Retry attempt succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with { $0.idempotent = true }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].body != nil)
    #expect(requests[1].body != nil)
    #expect(requests[0].body == requests[1].body)
  }

  /// Tests that a 503 failure during simple upload with FileSource retries and succeeds, verifying stream rewinding/fresh iterator.
  @Test func simpleUploadFileSourceTransientFailureRetriesAndSucceeds() async throws {
    let tempDirectory = FileManager.default.temporaryDirectory
    let fileURL = tempDirectory.appendingPathComponent("test_\(UUID().uuidString).txt")
    let data = Data(repeating: 0x42, count: 1024)
    try data.write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-file-retry"
    let source = FileSource(fileURL: fileURL)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    // 1. First attempt fails with 503 Service Unavailable
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    // 2. Retry attempt succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with { $0.idempotent = true }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].body != nil)
    #expect(requests[1].body != nil)
    #expect(requests[0].body == requests[1].body)
  }

  /// Tests that a 503 failure during simple upload with a class-based reference-type SeekableWriteObjectSource retries and succeeds.
  @Test func simpleUploadClassSourceTransientFailureRetriesAndSucceeds() async throws {
    final class MockClassSeekableSource: SeekableWriteObjectSource, @unchecked Sendable {
      let data: Data
      private var offset: Int = 0

      init(data: Data) {
        self.data = data
      }

      var totalSize: UInt64? {
        UInt64(data.count)
      }

      func read(maxBytes: Int) async throws -> ByteChunk? {
        guard offset < data.count else { return nil }
        let end = min(offset + maxBytes, data.count)
        let chunk = data.subdata(in: offset..<end)
        offset = end
        return ByteChunk(chunk)
      }

      func seek(to offset: UInt64) async throws {
        self.offset = Int(offset)
      }
    }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-class-retry"
    let data = Data(repeating: 0x42, count: 1024)
    let source = MockClassSeekableSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    // 1. First attempt fails with 503 Service Unavailable
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    // 2. Retry attempt succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with { $0.idempotent = true }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].body != nil)
    #expect(requests[1].body != nil)
    #expect(requests[0].body == requests[1].body)
  }

  /// Tests that a single-shot upload without preconditions is non-idempotent by default and fails without retrying on transient 503.
  @Test func simpleUploadDefaultNonIdempotentDoesNotRetryOnTransientFailure() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-non-idempotent-fail"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected .requestError(.http 503), got \(String(describing: error))")
    }

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests[0].value(forHTTPHeaderField: idempotencyToken) == nil)
  }

  /// Tests that a single-shot upload with `ifGenerationMatch` precondition is idempotent, stamps `x-goog-gcs-idempotency-token`, and reuses the same token across retries.
  @Test func simpleUploadWithIfGenerationMatchPreconditionRetriesAndSucceeds() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-if-generation-match-retry"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)&ifGenerationMatch=0"
    )

    // First attempt fails with 503 Service Unavailable
    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    // Retry attempt succeeds with 200 OK
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
      $0.backoffPolicy = fastBackoff
    }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    let firstToken = requests[0].value(forHTTPHeaderField: idempotencyToken)
    let secondToken = requests[1].value(forHTTPHeaderField: idempotencyToken)
    #expect(firstToken != nil)
    #expect(firstToken == secondToken)
  }

  /// Tests that a single-shot upload with only `ifMetagenerationMatch` is non-idempotent, omits `x-goog-gcs-idempotency-token`, and does not retry transient 503 failures.
  @Test func simpleUploadWithIfMetagenerationMatchAloneDoesNotRetry() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-if-metageneration-match-no-retry"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)&ifMetagenerationMatch=1"
    )

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.preconditions = StoragePreconditions().with { $0.ifMetagenerationMatch = 1 }
    }

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected .requestError(.http 503), got \(String(describing: error))")
    }

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests[0].value(forHTTPHeaderField: idempotencyToken) == nil)
  }

  /// Tests that a single-shot upload with `options.idempotent = true` stamps and reuses `x-goog-gcs-idempotency-token` across retries without preconditions.
  @Test func simpleUploadExplicitIdempotentTrueRetriesWithoutPreconditions() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-override-idempotency-true"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.idempotent = true
      $0.backoffPolicy = fastBackoff
    }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    let firstToken = requests[0].value(forHTTPHeaderField: idempotencyToken)
    let secondToken = requests[1].value(forHTTPHeaderField: idempotencyToken)
    #expect(firstToken != nil)
    #expect(firstToken == secondToken)
  }

  /// Tests that a non-seekable `WriteObjectSource` single-shot upload with `options.idempotent = true` stamps and reuses `x-goog-gcs-idempotency-token`.
  @Test func simpleUploadNonSeekableSourceReusesIdempotencyToken() async throws {
    struct FixedNonSeekableSource: WriteObjectSource {
      let data: Data
      private var didRead = false
      var totalSize: UInt64? { UInt64(data.count) }

      init(data: Data) { self.data = data }

      mutating func read(maxBytes: Int) async throws -> ByteChunk? {
        guard !didRead else { return nil }
        didRead = true
        return ByteChunk(data)
      }
    }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-non-seekable-simple-token"
    let data = Data("hello non-seekable".utf8)
    let source = FixedNonSeekableSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)
    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let fastBackoff = try ExponentialBackoff(
      initialDelay: .milliseconds(1), maximumDelay: .milliseconds(2))
    let options = WriteObjectOptions().with {
      $0.idempotent = true
      $0.backoffPolicy = fastBackoff
    }
    let object = try await client.writeObject(source, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    let firstToken = requests[0].value(forHTTPHeaderField: idempotencyToken)
    let secondToken = requests[1].value(forHTTPHeaderField: idempotencyToken)
    #expect(firstToken != nil)
    #expect(firstToken == secondToken)
  }

  /// Tests that a single-shot upload with preconditions but `options.idempotent = false` omits `x-goog-gcs-idempotency-token` and fails immediately without retry.
  @Test func simpleUploadExplicitIdempotentFalseSuppressesRetryWithPreconditions() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-override-idempotency-false"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)&ifGenerationMatch=0"
    )

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
      $0.idempotent = false
    }

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }
    if case .requestError(.http(let details)) = error {
      #expect(details.statusCode == 503)
    } else {
      Issue.record("Expected .requestError(.http 503), got \(String(describing: error))")
    }

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests[0].value(forHTTPHeaderField: idempotencyToken) == nil)
  }

  /// Tests that a 503 error with NeverResume policy throws immediately without retrying.
  @Test func simpleUploadTransientFailureWithNeverResumeFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-simple-never-resume"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(
      registry: registry, uploadResumePolicy: NeverResume<WriteObjectDetails>())
    let options = WriteObjectOptions().with { $0.idempotent = true }

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: options)
    }
    #expect(error != nil)
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  /// Tests that configuring resumePolicy on WriteObjectOptions overrides client-level retry policy for simple uploads.
  @Test func simpleUploadWithCustomWriteObjectOptionsResumePolicyOverridesClient() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-simple-override-resume"
    let data = Data(repeating: 0x42, count: 1024)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.idempotent = true
      $0.resumePolicy = NeverResume()
    }

    let error = await expectError(WriteObjectError.self) {
      try await client.writeObject(source, to: bucket, as: objectName, options: uploadOptions)
    }
    #expect(error != nil)
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  /// Tests that configuring a higher `resumableUploadThreshold` on `WriteObjectOptions` allows a payload >= 8MB to use simple upload.
  @Test func simpleUploadWithCustomThresholdAboveDefault() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-simple-custom-threshold"
    let data = Data(repeating: 0xAB, count: 10 * 1024 * 1024)  // 10MB (> 8MB default threshold)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 16 * 1024 * 1024  // 16MB threshold
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests.first?.url?.absoluteString == simpleUploadUrl.absoluteString)
  }

  /// Tests that configuring `resumableUploadThreshold` on `StorageClientOptions.upload` (client level) allows a payload >= 8MB to use simple upload without specifying request options.
  @Test func simpleUploadWithClientWriteObjectOptionsThresholdAboveDefault() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-simple-client-threshold"
    let data = Data(repeating: 0xAC, count: 10 * 1024 * 1024)  // 10MB (> 8MB default threshold)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry, uploadThreshold: 16 * 1024 * 1024)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests.first?.url?.absoluteString == simpleUploadUrl.absoluteString)
  }

  /// Tests that provided `WriteObjectOptions.resumableUploadThreshold` overrides client-level threshold.
  @Test func simpleUploadWithProvidedOptionsOverridingClientWriteObjectOptions() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-simple-override-client-threshold"
    let data = Data(repeating: 0xAD, count: 10 * 1024 * 1024)  // 10MB
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    // Client has lower threshold (4MB), but call-level options sets 16MB -> simple upload is chosen
    let client = try makeClient(registry: registry, uploadThreshold: 4 * 1024 * 1024)
    let uploadOptions = WriteObjectOptions().with {
      $0.resumableUploadThreshold = 16 * 1024 * 1024
    }
    let object = try await client.writeObject(
      source, to: bucket, as: objectName, options: uploadOptions)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests.first?.url?.absoluteString == simpleUploadUrl.absoluteString)
  }

  /// Tests a successful simple upload for a 0-byte payload using BytesSource.
  @Test func simpleUploadZeroByteSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-empty-object"
    let data = Data()
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    let req = requests.first!
    #expect(req.value(forHTTPHeaderField: "x-goog-hash") == "crc32c=AAAAAA==")
  }

  /// Tests convenience upload of in-memory Data with 0 bytes and preconditions.
  @Test func simpleUploadZeroByteDataWithPreconditions() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-empty-data"
    let data = Data()

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)&ifGenerationMatch=0"
    )

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.preconditions = StoragePreconditions().with {
        $0.ifGenerationMatch = 0
      }
    }
    let object = try await client.writeObject(data, to: bucket, as: objectName, options: options)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)
  }

  /// Tests uploading an empty local file via FileSource.
  @Test func simpleUploadZeroByteFileSource() async throws {
    let tempDirectory = FileManager.default.temporaryDirectory
    let fileURL = tempDirectory.appendingPathComponent("empty_\(UUID().uuidString).txt")
    try Data().write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-empty-file"

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200, data: makeObjectJSON(name: objectName, bucket: bucket, size: 0),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(fileURL, to: bucket, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == "projects/_/buckets/\(bucket)")
    #expect(object.size == 0)
  }

  /// Tests that uploading using a bucket resource name (e.g. `projects/_/buckets/my-bucket`) extracts the bucket ID for the request and returns the resource name.
  @Test func simpleUploadWithBucketResourceName() async throws {
    let registry = MockRegistry.create()
    let rawBucket = "my-bucket"
    let bucketResource = "projects/_/buckets/\(rawBucket)"
    let objectName = "test-resource-bucket-object"
    let data = Data("Hello Resource Name".utf8)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(rawBucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: rawBucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucketResource, as: objectName)

    #expect(object.name == objectName)
    #expect(object.bucket == bucketResource)
    #expect(object.size == Int64(data.count))

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    #expect(requests.first?.url?.absoluteString == simpleUploadUrl.absoluteString)
  }

  @Test(arguments: [
    // Uses client-level quota when upload and request quota are nil
    (
      clientQuota: "client-level-quota",
      uploadQuota: nil as String?,
      requestQuota: nil as String?,
      expected: "client-level-quota"
    ),
    // Uses upload-default-quota when per-request quotaProject is nil
    (
      clientQuota: "client-level-quota",
      uploadQuota: "upload-default-quota",
      requestQuota: nil,
      expected: "upload-default-quota"
    ),
    // Per-request quotaProject overrides upload-default-quota and client-level-quota
    (
      clientQuota: "client-level-quota",
      uploadQuota: "upload-default-quota",
      requestQuota: "request-level-quota",
      expected: "request-level-quota"
    ),
  ])
  func simpleUploadQuotaProjectPrecedence(
    clientQuota: String?,
    uploadQuota: String?,
    requestQuota: String?,
    expected: String
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "quota-upload"
    let data = Data("Quota Upload Content".utf8)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let clientOptions = StorageClientOptions().with {
      $0.client.endpoint = registry.endpoint
      $0.client.quotaProject = clientQuota
      $0.writeObject.quotaProject = uploadQuota
    }
    let client = try StorageClient(clientOptions, mock: registry)

    let reqOptions = WriteObjectOptions().with { $0.quotaProject = requestQuota }
    _ = try await client.writeObject(source, to: bucket, as: objectName, options: reqOptions)
    #expect(
      registry.lastRequest(for: simpleUploadUrl)?.value(forHTTPHeaderField: "x-goog-user-project")
        == expected)
  }

  /// Tests that task cancellation before or during simple upload throws `CancellationError`.
  @Test func simpleUploadTaskCancellationThrowsCancellationError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancelled-upload"
    let data = Data("Cancel Test".utf8)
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

  /// Tests that task cancellation during retry backoff in simple upload throws `CancellationError`.
  @Test func simpleUploadTaskCancellationDuringBackoffThrowsCancellationError() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancel-backoff-simple"
    let data = Data("Retry then cancel".utf8)
    let source = BytesSource(data: data)

    let uploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)")

    registry.register(
      response: .success(
        statusCode: 503, data: Data("Service Unavailable".utf8),
        headers: nil),
      for: uploadUrl)

    let client = try makeClient(registry: registry)
    let backoff = try ExponentialBackoff(initialDelay: .seconds(10), maximumDelay: .seconds(30))
    let options = WriteObjectOptions().with {
      $0.idempotent = true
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

  /// Tests that CancellationError wrapped in WriteObjectSourceError.readFailed propagates unwrapped.
  @Test func simpleUploadPropagatesCancellationFromSourceReadFailed() async throws {
    struct ReadFailedCancelSource: WriteObjectSource {
      var totalSize: UInt64? { 8 }
      mutating func read(maxBytes: Int) async throws -> ByteChunk? {
        throw WriteObjectSourceError.readFailed(underlyingError: CancellationError())
      }
    }

    let registry = MockRegistry.create()
    let client = try makeClient(registry: registry)

    await #expect(throws: CancellationError.self) {
      _ = try await client.writeObject(
        ReadFailedCancelSource(),
        to: "test-bucket",
        as: "cancel-source-read-failed"
      )
    }
  }

  /// Tests that CancellationError thrown during error-body decoding propagates unwrapped.
  @Test func simpleUploadPropagatesCancellationDuringErrorBodyDecoding() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancel-error-body"
    let uploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)"
    )
    registry.register(
      response: .stream(
        statusCode: 503,
        chunks: [],
        error: CancellationError(),
        headers: ["Content-Type": "application/json"]
      ),
      for: uploadUrl
    )

    let client = try makeClient(registry: registry)

    await #expect(throws: CancellationError.self) {
      _ = try await client.writeObject(
        BytesSource(data: Data("12345678".utf8)),
        to: bucket,
        as: objectName
      )
    }
  }

  /// Tests that client-level `StorageClientOptions.writeObject` defaults (e.g. `checksums`, `kmsKeyName`, `predefinedAcl`, `preconditions`, `metadata`) take effect when not overridden per call.
  @Test func simpleUploadAppliesClientWriteObjectOptionDefaults() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "client-defaults-object"
    let data = Data("Hello Client Defaults".utf8)
    let source = BytesSource(data: data)

    let simpleUploadUrl = registry.url(
      "/upload/storage/v1/b/\(bucket)/o?uploadType=multipart&name=\(objectName)&kmsKeyName=projects/p/locations/l/keyRings/r/cryptoKeys/k&predefinedAcl=publicRead&ifGenerationMatch=0"
    )

    registry.register(
      response: .success(
        statusCode: 200,
        data: makeObjectJSON(name: objectName, bucket: bucket, size: data.count),
        headers: nil),
      for: simpleUploadUrl)

    let clientOptions = StorageClientOptions().with {
      $0.client.endpoint = registry.endpoint
      $0.writeObject.checksums = .off
      $0.writeObject.kmsKeyName = "projects/p/locations/l/keyRings/r/cryptoKeys/k"
      $0.writeObject.predefinedAcl = .publicRead
      $0.writeObject.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
      $0.writeObject.metadata = WriteObjectMetadata().with { $0.contentType = "text/plain" }
    }
    let client = try StorageClient(clientOptions, mock: registry)

    let object = try await client.writeObject(source, to: bucket, as: objectName)
    #expect(object.name == objectName)

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
    let req = requests[0]
    #expect(req.url?.absoluteString == simpleUploadUrl.absoluteString)
    #expect(req.value(forHTTPHeaderField: "x-goog-hash") == nil)
    let bodyString = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
    #expect(bodyString.contains("\"contentType\":\"text/plain\""))
  }

  /// Tests that simple uploads reject CR, LF, and NUL bytes in `WriteObjectMetadata.contentType`
  /// with `WriteObjectError.invalidArgument` without reading the source or sending any HTTP request.
  @Test(
    arguments: [
      "text/plain\r\nX-Injected: evil",
      "text/plain\r\n\r\nInjectedBody",
      "text/plain\rX-Injected: evil",
      "text/plain\nX-Injected: evil",
      "text/plain\0; charset=utf-8",
    ]
  )
  func simpleUploadRejectsInvalidContentType(contentType: String) async throws {
    let registry = MockRegistry.create()
    let source = MockUploadSource(totalSize: 16)
    let client = try makeClient(
      registry: registry,
      uploadResumePolicy: AlwaysResume<WriteObjectDetails>()
    )
    let options = WriteObjectOptions().with {
      $0.metadata = WriteObjectMetadata().with {
        $0.contentType = contentType
      }
    }

    let error = await #expect(throws: WriteObjectError.self) {
      _ = try await client.writeObject(
        source, to: "test-bucket", as: "test-object", options: options
      )
    }
    if case .invalidArgument(let message) = error {
      #expect(message.contains("Content-Type"))
    } else {
      Issue.record("Expected WriteObjectError.invalidArgument, got \(String(describing: error))")
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  /// Tests that the non-seekable `WriteObjectSource` simple upload overload also rejects invalid
  /// `WriteObjectMetadata.contentType` before reading the stream or sending any HTTP request.
  @Test func simpleUploadNonSeekableSourceRejectsInvalidContentType() async throws {
    struct FailIfReadSource: WriteObjectSource {
      struct UnexpectedReadError: Error {}
      var totalSize: UInt64? { 16 }
      mutating func read(maxBytes: Int) async throws -> ByteChunk? {
        throw UnexpectedReadError()
      }
    }

    let registry = MockRegistry.create()
    let client = try makeClient(registry: registry)
    let options = WriteObjectOptions().with {
      $0.metadata = WriteObjectMetadata().with {
        $0.contentType = "text/plain\r\nX-Injected: evil"
      }
    }

    let error = await #expect(throws: WriteObjectError.self) {
      _ = try await client.writeObject(
        FailIfReadSource(), to: "test-bucket", as: "test-object", options: options
      )
    }
    if case .invalidArgument(let message) = error {
      #expect(message.contains("Content-Type"))
    } else {
      Issue.record("Expected WriteObjectError.invalidArgument, got \(String(describing: error))")
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  @Test(arguments: [
    ("projects/_/buckets/a?b#c", "a%3Fb%23c"),
    ("projects/_/buckets/%2e%2e", "%252e%252e"),
  ])
  func simpleUploadEncodesBucketPathSegment(
    bucket: String, encodedBucket: String
  ) async throws {
    let registry = MockRegistry.create()
    let objectName = "test-object"
    let payload = Data("bucket-encoded".utf8)
    let source = BytesSource(data: payload)
    let uploadUrl = registry.url(
      "/upload/storage/v1/b/\(encodedBucket)/o?uploadType=multipart&name=\(objectName)"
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
      for: uploadUrl
    )

    let client = try makeClient(registry: registry)
    let object = try await client.writeObject(source, to: bucket, as: objectName)
    #expect(object.name == objectName)
    #expect(registry.recordedRequests().count == 1)
    #expect(registry.recordedRequests()[0].url?.absoluteString == uploadUrl.absoluteString)
  }

  @Test(arguments: [
    "",
    "../other-bucket",
    "projects/_/buckets/..",
  ])
  func simpleUploadRejectsInvalidBucketWithoutReadingOrSending(bucket: String) async throws {
    let registry = MockRegistry.create()
    let source = MockUploadSource(totalSize: 16)
    let client = try makeClient(
      registry: registry,
      uploadResumePolicy: AlwaysResume<WriteObjectDetails>.unbounded()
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
}
