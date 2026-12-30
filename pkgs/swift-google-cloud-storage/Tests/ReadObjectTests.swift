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
import GoogleWKT
import NIOHTTP1
@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import Testing

@Suite struct ReadObjectTests {
  private static func sampleKey() -> CustomerEncryptionKeyOptions {
    let keyData = Data(repeating: 0x42, count: 32)
    return try! CustomerEncryptionKeyOptions(key: keyData)
  }

  private static let sampleCsek = sampleKey()

  private func makeClient(
    registry: MockRegistry,
    retryPolicy: (any RetryPolicy)? = nil,
    readObjectOptions: ReadObjectOptions? = nil
  ) throws -> StorageClient {
    let options = StorageClientOptions().with {
      $0.client = .init().with {
        $0.endpoint = registry.endpoint
        $0.credentials = try! Credentials(configuration: .anonymous)
        if let retryPolicy {
          $0.retryPolicy = retryPolicy
        }
      }
      if let readObjectOptions {
        $0.readObject = readObjectOptions
      }
    }
    return try StorageClient(options, mock: registry)
  }

  @Test func downloadObjectSuccess() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "my-object.txt"
    let payload = Data("Hello, Cloud Storage download!".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let computedCrc = _CRC32C.compute(payload)
    let crcBase64 = crc32cBase64(computedCrc)
    let md5Digest = Data(Insecure.MD5.hash(data: payload))
    let md5Base64 = md5Digest.base64EncodedString()

    let headers = [
      "Content-Type": "text/plain; charset=utf-8",
      "Content-Length": String(payload.count),
      "x-goog-generation": "17123456789",
      "x-goog-metageneration": "3",
      "ETag": "\"CPv1234\"",
      "x-goog-hash": "crc32c=\(crcBase64), md5=\(md5Base64)",
      "x-goog-storage-class": "STANDARD",
      "Last-Modified": "Fri, 07 Aug 2026 01:00:00 GMT",
    ]

    registry.register(
      response: .success(statusCode: 200, data: payload, headers: headers),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.bucket == "projects/_/buckets/\(bucket)")
    #expect(metadata.name == objectName)
    #expect(metadata.size == UInt64(payload.count))
    #expect(metadata.generation == 17123456789)
    #expect(metadata.metageneration == 3)
    #expect(metadata.etag == "\"CPv1234\"")
    #expect(metadata.checksums?.crc32C == computedCrc)
    #expect(metadata.checksums?.md5Hash == md5Digest)
    #expect(metadata.contentType == "text/plain; charset=utf-8")
    #expect(metadata.storageClass == "STANDARD")
    #expect(metadata.updateTime == (try? GoogleWKT.WKTTimestamp(seconds: 1_786_064_400, nanos: 0)))

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test func downloadObjectWithCustomerSuppliedEncryptionKey() async throws {
    let registry = MockRegistry.create()
    let bucket = "csek-bucket"
    let objectName = "secret-file.dat"
    let rawKey = Data((0..<32).map { UInt8($0) })
    let csek = try CustomerEncryptionKeyOptions(key: rawKey)
    let payload = Data("encrypted secret content".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: [
          "Content-Length": String(payload.count),
          "Content-Type": "application/octet-stream",
          "x-goog-generation": "42",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.customerEncryptionKey = csek
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata
    #expect(metadata.bucket == "projects/_/buckets/\(bucket)")
    #expect(metadata.name == objectName)
    #expect(metadata.size == UInt64(payload.count))
    #expect(metadata.generation == 42)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq != nil)
    #expect(lastReq?.value(forHTTPHeaderField: "x-goog-encryption-algorithm") == "AES256")
    #expect(lastReq?.value(forHTTPHeaderField: "x-goog-encryption-key") == csek.keyBase64)
    #expect(
      lastReq?.value(forHTTPHeaderField: "x-goog-encryption-key-sha256") == csek.keyHashBase64)

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test(arguments: [
    (
      ReadObjectOptions().with { $0.generation = 999 },
      "generation=999",
      [:] as [String: String]
    ),
    (
      ReadObjectOptions().with {
        $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 888 }
      },
      "ifGenerationMatch=888",
      [:] as [String: String]
    ),
    (
      ReadObjectOptions().with {
        $0.preconditions = StoragePreconditions().with { $0.ifGenerationNotMatch = 777 }
      },
      "ifGenerationNotMatch=777",
      [:] as [String: String]
    ),
    (
      ReadObjectOptions().with {
        $0.preconditions = StoragePreconditions().with { $0.ifMetagenerationMatch = 666 }
      },
      "ifMetagenerationMatch=666",
      [:] as [String: String]
    ),
    (
      ReadObjectOptions().with {
        $0.preconditions = StoragePreconditions().with { $0.ifMetagenerationNotMatch = 555 }
      },
      "ifMetagenerationNotMatch=555",
      [:] as [String: String]
    ),
    (
      ReadObjectOptions().with {
        $0.generation = 999
        $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 888 }
        $0.customerEncryptionKey = sampleCsek
      },
      "generation=999&ifGenerationMatch=888",
      [
        "x-goog-encryption-algorithm": "AES256",
        "x-goog-encryption-key": sampleCsek.keyBase64,
        "x-goog-encryption-key-sha256": sampleCsek.keyHashBase64,
      ] as [String: String]
    ),
    (
      ReadObjectOptions().with {
        $0.generation = 12345
        $0.preconditions = StoragePreconditions().with {
          $0.ifGenerationMatch = 12345
          $0.ifGenerationNotMatch = 11111
          $0.ifMetagenerationMatch = 2
          $0.ifMetagenerationNotMatch = 1
        }
      },
      "generation=12345&ifGenerationMatch=12345&ifGenerationNotMatch=11111&ifMetagenerationMatch=2&ifMetagenerationNotMatch=1",
      [:] as [String: String]
    ),
  ])
  func downloadObjectWithOptions(
    options: ReadObjectOptions,
    expectedQuery: String,
    expectedHeaders: [String: String]
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "encrypted.bin"
    let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])

    let downloadUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&\(expectedQuery)"
    )

    registry.register(
      response: .success(statusCode: 200, data: payload, headers: ["Content-Length": "4"]),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata
    #expect(metadata.size == 4)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq != nil)

    for (header, expectedValue) in expectedHeaders {
      #expect(lastReq?.value(forHTTPHeaderField: header) == expectedValue)
    }

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test func downloadObjectPreconditionFailed() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "data.bin"

    let downloadUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&ifGenerationMatch=999"
    )

    registry.register(
      response: .success(statusCode: 412, data: Data("Precondition Failed".utf8), headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 999 }
    }

    let err = await expectError(ReadObjectError.self) {
      try await client.readObject(from: bucket, object: objectName, options: options).metadata
    }

    if case .requestError(.http(let details)) = err {
      #expect(details.statusCode == 412)
      #expect(String(data: details.payload, encoding: .utf8) == "Precondition Failed")
    } else {
      Issue.record(
        "Expected requestError(.http) with 412 status code, got \(String(describing: err))")
    }
  }

  @Test(arguments: [
    ("folder/subfolder/file.json", "folder%2Fsubfolder%2Ffile.json"),
    ("file with spaces.txt", "file%20with%20spaces.txt"),
    ("file&name.txt", "file%26name.txt"),
    ("file?name.txt", "file%3Fname.txt"),
    ("file#name.txt", "file%23name.txt"),
    (
      "folder/subfolder/file with & and ?.json",
      "folder%2Fsubfolder%2Ffile%20with%20%26%20and%20%3F.json"
    ),
  ])
  func downloadObjectWithSpecialCharactersInPath(
    objectName: String, encodedObjectName: String
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let payload = Data("{}".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(encodedObjectName)?alt=media")

    registry.register(
      response: .success(statusCode: 200, data: payload, headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.bucket == "projects/_/buckets/\(bucket)")
    #expect(metadata.name == objectName)

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test func downloadObjectErrorHandling() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "missing.txt"

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(statusCode: 404, data: Data("Object not found".utf8), headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)

    let err = await expectError(ReadObjectError.self) {
      try await client.readObject(from: bucket, object: objectName).metadata
    }

    if case .requestError(.http(let details)) = err {
      #expect(details.statusCode == 404)
      #expect(String(data: details.payload, encoding: .utf8) == "Object not found")
    } else {
      Issue.record("Expected requestError(.http) error, got \(String(describing: err))")
    }
  }

  @Test func downloadObjectWithRangeFromOffset() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "range-offset.txt"
    let fullPayload = Data((0..<50).map { UInt8($0) })
    let rangePayload = fullPayload.subdata(in: 10..<50)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 206,
        data: rangePayload,
        headers: [
          "Content-Range": "bytes 10-49/50",
          "Content-Length": String(rangePayload.count),
          "x-goog-generation": "123",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(fromOffset: 10)!
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata
    #expect(metadata.size == 50)
    #expect(metadata.generation == 123)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq?.value(forHTTPHeaderField: "Range") == "bytes=10-")

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == rangePayload)
  }

  @Test func downloadObjectWithRangePrefix() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "range-prefix.txt"
    let fullPayload = Data((0..<50).map { UInt8($0) })
    let rangePayload = fullPayload.subdata(in: 0..<20)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 206,
        data: rangePayload,
        headers: [
          "Content-Range": "bytes 0-19/50",
          "Content-Length": String(rangePayload.count),
          "x-goog-generation": "124",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(prefix: 20)!
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata
    #expect(metadata.size == 50)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq?.value(forHTTPHeaderField: "Range") == "bytes=0-19")

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == rangePayload)
  }

  @Test func downloadObjectWithRangeSuffix() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "range-suffix.txt"
    let fullPayload = Data((0..<50).map { UInt8($0) })
    let rangePayload = fullPayload.subdata(in: 35..<50)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 206,
        data: rangePayload,
        headers: [
          "Content-Range": "bytes 35-49/50",
          "Content-Length": String(rangePayload.count),
          "x-goog-generation": "125",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(suffix: 15)!
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata
    #expect(metadata.size == 50)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq?.value(forHTTPHeaderField: "Range") == "bytes=-15")

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == rangePayload)
  }

  @Test func downloadObjectWithRangeBounded() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "range-bounded.txt"
    let fullPayload = Data((0..<50).map { UInt8($0) })
    let rangePayload = fullPayload.subdata(in: 10..<30)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 206,
        data: rangePayload,
        headers: [
          "Content-Range": "bytes 10-29/50",
          "Content-Length": String(rangePayload.count),
          "x-goog-generation": "126",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(range: 10...29)!
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata
    #expect(metadata.size == 50)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq?.value(forHTTPHeaderField: "Range") == "bytes=10-29")

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == rangePayload)
  }

  @Test func downloadObjectWithClosedRange() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "range-closed.txt"
    let payload = Data("0123456789".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let client = try makeClient(registry: registry)

    registry.register(
      response: .success(
        statusCode: 206,
        data: payload,
        headers: ["Content-Range": "bytes 0-9/10"]
      ),
      for: downloadUrl
    )

    _ = try await client.readObject(
      from: bucket, object: objectName,
      options: ReadObjectOptions().with { $0.range = ReadObjectRange(range: 10...29)! }
    ).metadata
    #expect(
      registry.lastRequest(for: downloadUrl)?.value(forHTTPHeaderField: "Range") == "bytes=10-29")
  }

  @Test func rangedDownloadZeroCountRanges() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let client = try makeClient(registry: registry)

    // Prefix 0
    let prefixObject = "test-prefix.txt"
    let prefixUrl = registry.url("/storage/v1/b/\(bucket)/o/\(prefixObject)?alt=media")
    registry.register(
      response: .success(
        statusCode: 206,
        data: Data([0x42]),
        headers: [
          "Content-Range": "bytes 0-0/50",
          "x-goog-generation": "123",
        ]
      ),
      for: prefixUrl
    )

    let prefixResult = client.readObject(
      from: bucket,
      object: prefixObject,
      options: ReadObjectOptions().with { $0.range = ReadObjectRange(prefix: 0)! }
    )
    let prefixMeta = try await prefixResult.metadata
    #expect(prefixMeta.size == 50)
    #expect(prefixMeta.generation == 123)
    #expect(
      registry.lastRequest(for: prefixUrl)?.value(forHTTPHeaderField: "Range") == "bytes=0-0")

    var prefixData = Data()
    for try await chunk in prefixResult.body {
      prefixData.append(contentsOf: chunk)
    }
    #expect(prefixData.isEmpty)

    // Suffix 0
    let suffixObject = "test-suffix.txt"
    let suffixUrl = registry.url("/storage/v1/b/\(bucket)/o/\(suffixObject)?alt=media")
    registry.register(
      response: .success(
        statusCode: 206,
        data: Data([0x42]),
        headers: [
          "Content-Range": "bytes 0-0/50",
          "x-goog-generation": "123",
        ]
      ),
      for: suffixUrl
    )

    let suffixResult = client.readObject(
      from: bucket,
      object: suffixObject,
      options: ReadObjectOptions().with { $0.range = ReadObjectRange(suffix: 0)! }
    )
    let suffixMeta = try await suffixResult.metadata
    #expect(suffixMeta.size == 50)
    #expect(suffixMeta.generation == 123)
    #expect(
      registry.lastRequest(for: suffixUrl)?.value(forHTTPHeaderField: "Range") == "bytes=0-0")

    var suffixData = Data()
    for try await chunk in suffixResult.body {
      suffixData.append(contentsOf: chunk)
    }
    #expect(suffixData.isEmpty)

    // 0-byte read on non-existent object throws 404
    let notFoundUrl = registry.url("/storage/v1/b/\(bucket)/o/nonexistent.txt?alt=media")
    registry.register(
      response: .success(statusCode: 404, data: Data("Not Found".utf8), headers: nil),
      for: notFoundUrl
    )
    do {
      _ = try await client.readObject(
        from: bucket,
        object: "nonexistent.txt",
        options: ReadObjectOptions().with { $0.range = ReadObjectRange(prefix: 0)! }
      ).metadata
      Issue.record("Expected requestError(.http) error to be thrown for 404")
    } catch ReadObjectError.requestError(.http(let details)) {
      #expect(details.statusCode == 404)
    } catch {
      Issue.record("Expected requestError(.http), got \(error)")
    }
  }

  @Test func downloadObjectWithDecompressiveTranscodingDisabledSendsAcceptEncodingGzip()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "compressed-file.txt.gz"
    let payload = Data([
      0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xFF, 0x55, 0x8C, 0xB1, 0x0D, 0x02,
      0x41, 0x0C, 0x04, 0x5B, 0x59, 0x1A, 0xA0, 0x09, 0x02, 0xC8, 0xA1, 0x01, 0xF3, 0xE7, 0x3F,
      0x2C, 0x1D, 0xDE, 0x93, 0x6D, 0x5E, 0x82, 0xEA, 0xE1, 0x43, 0x92, 0x49, 0x46, 0x33, 0x17,
      0x1D, 0x83, 0x38, 0x93, 0x7D, 0x28, 0x4E, 0x83, 0xAF, 0x86, 0x6B, 0x31, 0xA4, 0x2B, 0x9A,
      0x2E, 0x7C, 0xCE, 0xD0, 0x4C, 0xDB, 0x14, 0x15, 0xE2, 0xB9, 0xB0, 0x99, 0x77, 0x98, 0x97,
      0xF6, 0x90, 0x32, 0x3A, 0x4A, 0xB3, 0x0E, 0xB8, 0xFD, 0xB8, 0x9B, 0xFE, 0xB1, 0x89, 0x29,
      0xEF, 0x41, 0x69, 0x10, 0x6F, 0x7F, 0xD9, 0x5D, 0x1F, 0xB2, 0x19, 0x03, 0xB2, 0x04, 0x33,
      0xD1, 0x6C, 0x5D, 0x35, 0xD4, 0x0B, 0x9C, 0xFB, 0x2B, 0x8F, 0x5F, 0xA4, 0x83, 0xBE, 0x71,
      0x8E, 0x00, 0x00, 0x00,
    ])

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    let headers = [
      "Content-Type": "text/plain",
      "Content-Encoding": "gzip",
      "Content-Length": String(payload.count),
      "x-goog-generation": "12345",
      "x-goog-metageneration": "1",
    ]

    registry.register(
      response: .success(statusCode: 200, data: payload, headers: headers),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.enableDecompressiveTranscoding = false
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata

    #expect(metadata.bucket == "projects/_/buckets/\(bucket)")
    #expect(metadata.name == objectName)
    #expect(metadata.contentEncoding == "gzip")
    #expect(metadata.size == UInt64(payload.count))

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq != nil)
    #expect(lastReq?.value(forHTTPHeaderField: "Accept-Encoding") == "gzip")

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test func downloadObjectWithDecompressiveTranscodingEnabledDoesNotSendAcceptEncoding()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "uncompressed-file.txt"
    let payload = Data("Hello, uncompressed content!".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    let headers = [
      "Content-Type": "text/plain; charset=utf-8",
      "Content-Length": String(payload.count),
      "x-goog-generation": "12345",
      "x-goog-metageneration": "1",
    ]

    registry.register(
      response: .success(statusCode: 200, data: payload, headers: headers),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.enableDecompressiveTranscoding = true
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await result.metadata

    #expect(metadata.bucket == "projects/_/buckets/\(bucket)")
    #expect(metadata.name == objectName)
    #expect(metadata.size == UInt64(payload.count))

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq != nil)
    #expect(lastReq?.value(forHTTPHeaderField: "Accept-Encoding") == nil)

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test func downloadObjectStreaming() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "stream-object.bin"
    let chunk1 = Data("Chunk-1-".utf8)
    let chunk2 = Data("Chunk-2-".utf8)
    let chunk3 = Data("Chunk-3".utf8)
    let fullPayload = chunk1 + chunk2 + chunk3
    let computedCrc = _CRC32C.compute(fullPayload)
    let crcBase64 = crc32cBase64(computedCrc)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let headers = [
      "Content-Type": "application/octet-stream",
      "Content-Length": String(fullPayload.count),
      "x-goog-generation": "999",
      "x-goog-hash": "crc32c=\(crcBase64)",
    ]

    registry.register(
      response: .stream(statusCode: 200, chunks: [chunk1, chunk2, chunk3], headers: headers),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.size == UInt64(fullPayload.count))
    #expect(metadata.generation == 999)

    var receivedChunks: [Data] = []
    for try await chunk in result.body {
      receivedChunks.append(chunk.data)
    }

    #expect(receivedChunks.count == 3)
    #expect(receivedChunks[0] == chunk1)
    #expect(receivedChunks[1] == chunk2)
    #expect(receivedChunks[2] == chunk3)
    #expect(receivedChunks.reduce(Data(), +) == fullPayload)
  }

  @Test func downloadObjectTransientFailureRetriesAndSucceeds() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-retry.txt"
    let payload = Data("Download retry success payload".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(statusCode: 503, data: Data("Service Unavailable".utf8), headers: nil),
      for: downloadUrl
    )
    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: [
          "Content-Length": String(payload.count),
          "x-goog-generation": "100",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(
      registry: registry, retryPolicy: BaseRetryPolicy.unbounded().withAttemptLimit(3))
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.generation == 100)
    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
  }

  @Test func downloadObjectTransientFailureWithNeverResumeFails() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-never-resume.txt"

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(statusCode: 503, data: Data("Service Unavailable".utf8), headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(
      registry: registry,
      readObjectOptions: ReadObjectOptions().with {
        $0.resumePolicy = NeverResume<ReadObjectDetails>()
      }
    )

    let err = await expectError(ReadObjectError.self) {
      try await client.readObject(from: bucket, object: objectName).metadata
    }
    #expect(err != nil)

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  @Test func downloadObjectWithCustomReadObjectOptionsResumePolicyOverridesClient() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-override-resume.txt"

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(statusCode: 503, data: Data("Service Unavailable".utf8), headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = NeverResume<ReadObjectDetails>()
    }

    let err = await expectError(ReadObjectError.self) {
      try await client.readObject(from: bucket, object: objectName, options: options).metadata
    }
    #expect(err != nil)

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  @Test func downloadObjectWithClientReadObjectOptionsResumePolicyOverridesDefault() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "test-client-override.txt"

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(statusCode: 503, data: Data("Service Unavailable".utf8), headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(
      registry: registry,
      readObjectOptions: ReadObjectOptions().with {
        $0.resumePolicy = NeverResume<ReadObjectDetails>()
      }
    )

    let err = await expectError(ReadObjectError.self) {
      try await client.readObject(from: bucket, object: objectName).metadata
    }
    #expect(err != nil)

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  @Test func downloadObjectStreamingTransientFailureResumesFromLatestByte() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "streaming-resume.bin"
    let chunk1 = Data("FirstPart-".utf8)
    let chunk2 = Data("SecondPart".utf8)
    let fullPayload = chunk1 + chunk2

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=888")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": String(fullPayload.count),
          "x-goog-generation": "888",
        ]
      ),
      for: initialUrl
    )

    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk2],
        headers: [
          "Content-Range": "bytes \(chunk1.count)-\(fullPayload.count - 1)/\(fullPayload.count)",
          "Content-Length": String(chunk2.count),
          "x-goog-generation": "888",
        ]
      ),
      for: resumeUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.size == UInt64(fullPayload.count))
    #expect(metadata.generation == 888)

    var receivedData = Data()
    for try await chunk in result.body {
      receivedData.append(contentsOf: chunk)
    }

    #expect(receivedData == fullPayload)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].value(forHTTPHeaderField: "Range") == nil)
    #expect(requests[1].value(forHTTPHeaderField: "Range") == "bytes=\(chunk1.count)-")
  }

  @Test func downloadObjectStreamingMultipleTransientFailuresResumesAndRecovers() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "multi-resume.bin"
    let chunk1 = Data("1111111111".utf8)
    let chunk2 = Data("2222222222".utf8)
    let chunk3 = Data("3333333333".utf8)
    let fullPayload = chunk1 + chunk2 + chunk3

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=777")

    // Attempt 1: Yields chunk1, then network fails
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": String(fullPayload.count),
          "x-goog-generation": "777",
        ]
      ),
      for: initialUrl
    )

    // Attempt 2 (Resume at 10): Yields chunk2, then network fails again
    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk2],
        error: MockNetworkError(),
        headers: [
          "Content-Range": "bytes 10-\(fullPayload.count - 1)/\(fullPayload.count)",
          "Content-Length": String(chunk2.count + chunk3.count),
          "x-goog-generation": "777",
        ]
      ),
      for: resumeUrl
    )

    // Attempt 3 (Resume at 20): Yields chunk3 and finishes cleanly
    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk3],
        headers: [
          "Content-Range": "bytes 20-\(fullPayload.count - 1)/\(fullPayload.count)",
          "Content-Length": String(chunk3.count),
          "x-goog-generation": "777",
        ]
      ),
      for: resumeUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)

    var receivedData = Data()
    for try await chunk in result.body {
      receivedData.append(contentsOf: chunk)
    }

    #expect(receivedData == fullPayload)

    let requests = registry.recordedRequests()
    #expect(requests.count == 3)
    #expect(requests[0].value(forHTTPHeaderField: "Range") == nil)
    #expect(requests[1].value(forHTTPHeaderField: "Range") == "bytes=10-")
    #expect(requests[2].value(forHTTPHeaderField: "Range") == "bytes=20-")
  }

  @Test func downloadObjectStreamingWithBoundedRangeResumesFromOffset() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "bounded-resume.bin"
    let chunk1 = Data("0123456789".utf8)
    let chunk2 = Data("abcdefghij".utf8)
    let expectedPayload = chunk1 + chunk2

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=555")

    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Range": "bytes 10-29/100",
          "Content-Length": "20",
          "x-goog-generation": "555",
        ]
      ),
      for: initialUrl
    )

    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk2],
        headers: [
          "Content-Range": "bytes 20-29/100",
          "Content-Length": "10",
          "x-goog-generation": "555",
        ]
      ),
      for: resumeUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(range: 10...29)!
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)

    var receivedData = Data()
    for try await chunk in result.body {
      receivedData.append(contentsOf: chunk)
    }

    #expect(receivedData == expectedPayload)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[0].value(forHTTPHeaderField: "Range") == "bytes=10-29")
    #expect(requests[1].value(forHTTPHeaderField: "Range") == "bytes=20-29")
  }

  @Test func downloadObjectStreamingWithNeverResumeThrowsOnStreamInterruption() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "no-resume.bin"
    let chunk1 = Data("FirstPart-".utf8)

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": "100",
          "x-goog-generation": "333",
        ]
      ),
      for: initialUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = NeverResume<ReadObjectDetails>()
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)

    do {
      for try await _ in result.body {}
      Issue.record("Expected error to be thrown when resumePolicy is NeverResume")
    } catch ReadObjectError.resumeFailed(let bytesReceived, let underlyingError) {
      #expect(bytesReceived == UInt64(chunk1.count))
      if case .io(let underlying) = underlyingError {
        #expect(underlying is MockNetworkError)
      } else {
        Issue.record("Expected underlyingError to be .io(MockNetworkError), got \(underlyingError)")
      }
    } catch {
      Issue.record("Expected ReadObjectError.resumeFailed, but got \(error)")
    }

    let requests = registry.recordedRequests()
    #expect(requests.count == 1)
  }

  @Test func downloadObjectStreamingResumePermanentErrorThrows() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "resume-404.bin"
    let chunk1 = Data("InitialData".utf8)

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=222")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": "50",
          "x-goog-generation": "222",
        ]
      ),
      for: initialUrl
    )

    registry.register(
      response: .success(statusCode: 404, data: Data("Object deleted".utf8), headers: nil),
      for: resumeUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)

    do {
      for try await _ in result.body {}
      Issue.record("Expected error when resume fails with 404")
    } catch ReadObjectError.requestError(.http(let details)) {
      #expect(details.statusCode == 404)
      #expect(String(data: details.payload, encoding: .utf8) == "Object deleted")
    } catch {
      Issue.record("Expected ReadObjectError.requestError(.http) 404, got \(error)")
    }
  }

  @Test func downloadObjectStreamingResumeRequestFailureThrowsResumeFailed() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "resume-io-error.bin"
    let chunk1 = Data("InitialData".utf8)

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=222")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": "50",
          "x-goog-generation": "222",
        ]
      ),
      for: initialUrl
    )

    registry.register(
      response: .failure(MockNetworkError()),
      for: resumeUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.unbounded().withTotalResumeLimit(1)
    }
    let result = client.readObject(from: bucket, object: objectName, options: options)

    do {
      for try await _ in result.body {}
      Issue.record("Expected error when resume request fails")
    } catch ReadObjectError.resumeFailed(let bytesReceived, let underlyingError) {
      #expect(bytesReceived == UInt64(chunk1.count))
      if case .io(let underlying) = underlyingError {
        #expect(underlying is MockNetworkError)
      } else {
        Issue.record("Expected underlyingError to be .io(MockNetworkError), got \(underlyingError)")
      }
    } catch {
      Issue.record("Expected ReadObjectError.resumeFailed, got \(error)")
    }
  }

  @Test func downloadObjectStreamingWithCustomerSuppliedEncryptionKeyPreservesHeadersOnResume()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "csek-bucket"
    let objectName = "csek-resume.bin"
    let chunk1 = Data("encrypted-part1".utf8)
    let chunk2 = Data("encrypted-part2".utf8)
    let fullPayload = chunk1 + chunk2
    let csek = Self.sampleCsek

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=111")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": String(fullPayload.count),
          "x-goog-generation": "111",
        ]
      ),
      for: initialUrl
    )

    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk2],
        headers: [
          "Content-Range": "bytes \(chunk1.count)-\(fullPayload.count - 1)/\(fullPayload.count)",
          "Content-Length": String(chunk2.count),
          "x-goog-generation": "111",
        ]
      ),
      for: resumeUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.customerEncryptionKey = csek
    }

    let result = client.readObject(from: bucket, object: objectName, options: options)

    var receivedData = Data()
    for try await chunk in result.body {
      receivedData.append(contentsOf: chunk)
    }

    #expect(receivedData == fullPayload)

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "x-goog-encryption-algorithm") == "AES256")
    #expect(requests[1].value(forHTTPHeaderField: "x-goog-encryption-key") == csek.keyBase64)
    #expect(
      requests[1].value(forHTTPHeaderField: "x-goog-encryption-key-sha256") == csek.keyHashBase64)
  }

  @Test func downloadObjectDeferredExecutionOnlyAwaitsMetadata() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "meta-only.txt"
    let payload = Data("Only read metadata".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: [
          "Content-Length": String(payload.count),
          "x-goog-generation": "999",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.size == UInt64(payload.count))
    #expect(metadata.generation == 999)

    // Result body was never consumed, download finishes or cancels cleanly
    result.cancel()
  }

  @Test func downloadObjectDeferredExecutionOnlyConsumesBody() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "body-only.txt"
    let payload = Data("Direct stream consumption without metadata read".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: [
          "Content-Length": String(payload.count),
          "x-goog-generation": "888",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)

    var receivedData = Data()
    for try await chunk in result.body {
      receivedData.append(contentsOf: chunk)
    }

    #expect(receivedData == payload)
  }

  /// Tests downloading an object when bucket is specified as a canonical resource name (e.g. `projects/_/buckets/my-bucket`).
  @Test func downloadObjectWithBucketResourceName() async throws {
    let registry = MockRegistry.create()
    let rawBucket = "download-resource-bucket"
    let bucketResource = "projects/_/buckets/\(rawBucket)"
    let objectName = "file.txt"
    let payload = Data("Resource Name Download Content".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(rawBucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: [
          "Content-Length": String(payload.count),
          "Content-Type": "text/plain",
          "x-goog-generation": "999",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucketResource, object: objectName)
    let metadata = try await result.metadata

    #expect(metadata.bucket == bucketResource)
    #expect(metadata.name == objectName)
    #expect(metadata.size == UInt64(payload.count))
    #expect(metadata.generation == 999)

    var receivedData = Data()
    for try await chunk in result.body {
      receivedData.append(contentsOf: chunk)
    }
    #expect(receivedData == payload)

    let lastReq = registry.lastRequest(for: downloadUrl)
    #expect(lastReq != nil)
  }

  @Test(arguments: [
    // Uses client-level quota when download and request quota are nil
    (
      clientQuota: "client-level-quota",
      downloadQuota: nil as String?,
      requestQuota: nil as String?,
      expected: "client-level-quota"
    ),
    // Uses download-default-quota when per-request quotaProject is nil
    (
      clientQuota: "client-level-quota",
      downloadQuota: "download-default-quota",
      requestQuota: nil,
      expected: "download-default-quota"
    ),
    // Per-request quotaProject overrides download-default-quota and client-level-quota
    (
      clientQuota: "client-level-quota",
      downloadQuota: "download-default-quota",
      requestQuota: "request-level-quota",
      expected: "request-level-quota"
    ),
  ])
  func downloadObjectQuotaProjectPrecedence(
    clientQuota: String?,
    downloadQuota: String?,
    requestQuota: String?,
    expected: String
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "quota.txt"
    let payload = Data("Quota Content".utf8)
    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: ["Content-Length": String(payload.count)]
      ),
      for: downloadUrl
    )

    let clientOptions = StorageClientOptions().with {
      $0.client.endpoint = registry.endpoint
      $0.client.quotaProject = clientQuota
      $0.readObject.quotaProject = downloadQuota
    }
    let client = try StorageClient(clientOptions, mock: registry)

    let reqOptions = ReadObjectOptions().with { $0.quotaProject = requestQuota }
    let download = client.readObject(from: bucket, object: objectName, options: reqOptions)
    for try await _ in download.body {}
    #expect(
      registry.lastRequest(for: downloadUrl)?.value(forHTTPHeaderField: "x-goog-user-project")
        == expected)
  }

  @Test func downloadObjectTaskCancellationBeforeMetadata() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancel-before-meta.txt"
    let payload = Data("Never downloaded".utf8)
    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: ["Content-Length": String(payload.count)]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let download: any ReadObjectHandleProtocol = client.readObject(from: bucket, object: objectName)

    let task = Task {
      // SAFETY: The `UnsafeCurrentTask` reference is only used synchronously to cancel the current
      // task and does not escape the closure.
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try await download.metadata
    }

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(registry.lastRequest(for: downloadUrl) == nil)
  }

  @Test func downloadObjectTaskCancellationDuringBodyIteration() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancel-mid-stream.txt"
    let chunk1 = Data("Chunk 1 ".utf8)
    let chunk2 = Data("Chunk 2 ".utf8)
    let chunk3 = Data("Chunk 3".utf8)
    let totalSize = chunk1.count + chunk2.count + chunk3.count
    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1, chunk2, chunk3],
        headers: ["Content-Length": String(totalSize)]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let download = client.readObject(from: bucket, object: objectName)

    let task = Task { () -> Data in
      var received = Data()
      for try await chunk in download.body {
        received.append(contentsOf: chunk)
        // SAFETY: The `UnsafeCurrentTask` reference is only used synchronously to cancel the
        // current task and does not escape the closure.
        unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      }
      return received
    }

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  @Test func downloadObjectManualCancelDuringBodyIteration() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "manual-cancel-stream.txt"
    let chunk1 = Data("Chunk 1 ".utf8)
    let chunk2 = Data("Chunk 2 ".utf8)
    let chunk3 = Data("Chunk 3".utf8)
    let totalSize = chunk1.count + chunk2.count + chunk3.count
    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1, chunk2, chunk3],
        headers: ["Content-Length": String(totalSize)]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let download = client.readObject(from: bucket, object: objectName)

    var received = Data()
    await #expect(throws: CancellationError.self) {
      for try await chunk in download.body {
        received.append(contentsOf: chunk)
        download.cancel()
      }
    }
    #expect(received == chunk1)
  }

  @Test func downloadObjectCancellationDuringErrorBodyDecodingPropagatesUnwrapped() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "cancel-error-body.txt"
    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .stream(
        statusCode: 503,
        chunks: [],
        error: CancellationError(),
        headers: ["Content-Type": "application/json"]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let download = client.readObject(from: bucket, object: objectName)

    await #expect(throws: CancellationError.self) {
      _ = try await download.metadata
    }
  }

  @Test func downloadObjectAppliesClientReadObjectOptionDefaults() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "client-read-defaults.txt"
    let payload = Data("0123456789".utf8)
    let downloadUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=42&ifGenerationMatch=42"
    )

    // Register response with mismatched CRC32C to verify client-level checksums = .off is honored
    registry.register(
      response: .success(
        statusCode: 206,
        data: payload,
        headers: [
          "Content-Length": String(payload.count),
          "Content-Range": "bytes 0-9/100",
          "x-goog-hash": "crc32c=//////==",
        ]
      ),
      for: downloadUrl
    )

    let clientOptions = StorageClientOptions().with {
      $0.client.endpoint = registry.endpoint
      $0.readObject.generation = 42
      $0.readObject.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 42 }
      $0.readObject.range = ReadObjectRange(prefix: 10)
      $0.readObject.enableDecompressiveTranscoding = false
      $0.readObject.checksums = .off
    }
    let client = try StorageClient(clientOptions, mock: registry)

    let download = client.readObject(from: bucket, object: objectName)
    var received = Data()
    for try await chunk in download.body {
      received.append(contentsOf: chunk)
    }
    #expect(received == payload)

    let req = registry.lastRequest(for: downloadUrl)
    #expect(req != nil)
    #expect(req?.value(forHTTPHeaderField: "Range") == "bytes=0-9")
    #expect(req?.value(forHTTPHeaderField: "Accept-Encoding") == "gzip")
  }

  @Test func downloadObjectSecondBodyIterationThrows() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "single-pass.txt"
    let payload = Data("Single pass payload".utf8)
    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(
        statusCode: 200,
        data: payload,
        headers: ["Content-Length": String(payload.count)]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let download = client.readObject(from: bucket, object: objectName)
    let sequence = download.body

    var firstRead = Data()
    for try await chunk in sequence {
      firstRead.append(contentsOf: chunk)
    }
    #expect(firstRead == payload)

    // Iterating the same sequence a second time must throw instead of silently returning 0 bytes
    let err1 = await expectError(ReadObjectError.self) { () -> Void in
      for try await _ in sequence {}
    }
    if case .requestError(.io(let underlying)) = err1 {
      #expect(
        String(describing: underlying)
          == "ReadObjectHandle.body is a single-pass stream and cannot be iterated more than once."
      )
    } else {
      Issue.record("Expected ReadObjectError.requestError(.io), got \(String(describing: err1))")
    }

    // Accessing `download.body` again to create another sequence also throws on iteration
    let err2 = await expectError(ReadObjectError.self) { () -> Void in
      for try await _ in download.body {}
    }
    if case .requestError(.io(let underlying)) = err2 {
      #expect(underlying is ReadObjectBodyAlreadyConsumedError)
    } else {
      Issue.record("Expected ReadObjectError.requestError(.io), got \(String(describing: err2))")
    }
  }

  @Test func downloadObjectConcurrentIteratorsPreserveOwnerAndRejectSecond() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "concurrent-iterators.bin"
    let chunk1 = Data("Chunk-1-".utf8)
    let chunk2 = Data("Chunk-2-".utf8)
    let chunk3 = Data("Chunk-3".utf8)
    let fullPayload = chunk1 + chunk2 + chunk3
    let computedCrc = _CRC32C.compute(fullPayload)
    let crcBase64 = crc32cBase64(computedCrc)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1, chunk2, chunk3],
        headers: [
          "Content-Length": String(fullPayload.count),
          "x-goog-hash": "crc32c=\(crcBase64)",
        ]
      ),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let download = client.readObject(from: bucket, object: objectName)

    await withTaskGroup(of: Result<Data, any Error>.self) { group in
      for _ in 0..<4 {
        group.addTask {
          do {
            var data = Data()
            for try await chunk in download.body {
              data.append(contentsOf: chunk)
            }
            return .success(data)
          } catch {
            return .failure(error)
          }
        }
      }

      var successes: [Data] = []
      var failures: [any Error] = []
      for await res in group {
        switch res {
        case .success(let data):
          successes.append(data)
        case .failure(let error):
          failures.append(error)
        }
      }

      #expect(successes.count == 1)
      #expect(successes.first == fullPayload)
      #expect(failures.count == 3)
      for failure in failures {
        if case ReadObjectError.requestError(.io(let underlying)) = failure {
          #expect(underlying is ReadObjectBodyAlreadyConsumedError)
        } else {
          Issue.record("Expected ReadObjectBodyAlreadyConsumedError, got \(failure)")
        }
      }
    }
  }

  /// Verifies that retries occurring during `fetchInitial()` update `totalResumeCount` on the
  /// coordinator's `ResumeState` so subsequent stream failures enforce `LimitedTotalResumes`
  /// across the entire download.
  @Test func downloadObjectInitialRetryCountsTowardTotalResumeLimitOnStreamFailure() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "initial-retry-total-limit.bin"
    let chunk1 = Data("FirstPart-".utf8)

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    // Attempt 1: Initial fetch fails with a transient 503 error (totalResumeCount becomes 1).
    registry.register(
      response: .success(statusCode: 503, data: Data("Service Unavailable".utf8), headers: nil),
      for: initialUrl
    )

    // Attempt 2: Initial fetch succeeds (200 OK), yields chunk1, then fails mid-stream.
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": "100",
          "x-goog-generation": "444",
        ]
      ),
      for: initialUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      // `LimitedTotalResumes` halts when `totalResumeCount >= maxTotalResumes` (which is checked
      // after incrementing on each error), so a limit of 2 allows 1 retry and halts on the 2nd error.
      $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.unbounded().withTotalResumeLimit(2)
    }
    let result = client.readObject(from: bucket, object: objectName, options: options)

    var received = Data()
    do {
      for try await chunk in result.body {
        received.append(contentsOf: chunk)
      }
      Issue.record("Expected ReadObjectError.resumeFailed when total resume limit is exhausted")
    } catch ReadObjectError.resumeFailed(let bytesReceived, let underlyingError) {
      #expect(bytesReceived == UInt64(chunk1.count))
      if case .io(let underlying) = underlyingError {
        #expect(underlying is MockNetworkError)
      } else {
        Issue.record("Expected underlyingError to be .io(MockNetworkError), got \(underlyingError)")
      }
    } catch {
      Issue.record("Expected ReadObjectError.resumeFailed, got \(error)")
    }

    #expect(received == chunk1)
    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
  }

  /// Verifies that `consecutiveErrorCount` accumulated during `fetchInitial()` is preserved until
  /// actual byte progress is made, halting immediately if the response stream fails before yielding
  /// any bytes.
  @Test
  func downloadObjectInitialRetryCountsTowardConsecutiveErrorLimitWhenStreamFailsImmediately()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "initial-retry-consecutive-limit.bin"

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")

    // Attempt 1: Initial fetch fails with a transient 503 error (consecutiveErrorCount becomes 1).
    registry.register(
      response: .success(statusCode: 503, data: Data("Service Unavailable".utf8), headers: nil),
      for: initialUrl
    )

    // Attempt 2: Initial fetch succeeds (200 OK), but stream fails before yielding any bytes.
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [],
        error: MockNetworkError(),
        headers: [
          "Content-Length": "100",
          "x-goog-generation": "555",
        ]
      ),
      for: initialUrl
    )

    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      // `StopOnConsecutiveErrors` halts when `consecutiveErrorCount >= maxConsecutiveErrors`
      // (checked after incrementing on each error), so a limit of 2 allows 1 retry and halts on the
      // 2nd consecutive error without forward byte progress.
      $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.unbounded().stopOnConsecutiveErrors(
        2)
    }
    let result = client.readObject(from: bucket, object: objectName, options: options)

    do {
      for try await _ in result.body {}
      Issue.record(
        "Expected ReadObjectError.resumeFailed when consecutive error limit is exhausted")
    } catch ReadObjectError.resumeFailed(let bytesReceived, let underlyingError) {
      #expect(bytesReceived == 0)
      if case .io(let underlying) = underlyingError {
        #expect(underlying is MockNetworkError)
      } else {
        Issue.record("Expected underlyingError to be .io(MockNetworkError), got \(underlyingError)")
      }
    } catch {
      Issue.record("Expected ReadObjectError.resumeFailed, got \(error)")
    }

    let requests = registry.recordedRequests()
    #expect(requests.count == 2)
  }

  private final class RecordingResumePolicy: ResumePolicy, @unchecked Sendable {
    typealias Details = ReadObjectDetails

    private let lock = NSLock()
    private let base: any ResumePolicy<ReadObjectDetails> =
      StorageResumePolicy<ReadObjectDetails>.defaultPolicy
    private var _progressDetails: [ReadObjectDetails] = []
    private var _errorDetails: [ReadObjectDetails] = []

    var progressDetails: [ReadObjectDetails] {
      lock.withLock { _progressDetails }
    }

    var errorDetails: [ReadObjectDetails] {
      lock.withLock { _errorDetails }
    }

    func onError(state: ResumeState<ReadObjectDetails>, error: RequestError) -> ResumeResult {
      lock.withLock { _errorDetails.append(state.details) }
      return base.onError(state: state, error: error)
    }

    func onProgress(state: inout ResumeState<ReadObjectDetails>) {
      base.onProgress(state: &state)
      lock.withLock { _progressDetails.append(state.details) }
    }
  }

  @Test func downloadObjectPopulatesReadObjectDetailsTotalBytes() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "details-total-bytes.bin"
    let chunk1 = Data("Hello-".utf8)
    let chunk2 = Data("World!".utf8)
    let fullPayload = chunk1 + chunk2

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=555"
    )

    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": String(fullPayload.count),
          "x-goog-generation": "555",
        ]
      ),
      for: initialUrl
    )

    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk2],
        headers: [
          "Content-Range": "bytes \(chunk1.count)-\(fullPayload.count - 1)/\(fullPayload.count)",
          "Content-Length": String(chunk2.count),
          "x-goog-generation": "555",
        ]
      ),
      for: resumeUrl
    )

    let policy = RecordingResumePolicy()
    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = policy
    }

    let download = client.readObject(from: bucket, object: objectName, options: options)
    var received = Data()
    for try await chunk in download.body {
      received.append(contentsOf: chunk)
    }

    #expect(received == fullPayload)
    #expect(
      policy.progressDetails == [
        ReadObjectDetails(bytesRead: UInt64(chunk1.count), totalBytes: UInt64(fullPayload.count)),
        ReadObjectDetails(
          bytesRead: UInt64(fullPayload.count), totalBytes: UInt64(fullPayload.count)),
      ]
    )
    #expect(
      policy.errorDetails == [
        ReadObjectDetails(bytesRead: UInt64(chunk1.count), totalBytes: UInt64(fullPayload.count))
      ]
    )
  }

  @Test func downloadObjectRangedPopulatesReadObjectDetailsTotalBytesForRange() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "ranged-details-total-bytes.bin"
    let chunk1 = Data("0123456789".utf8)
    let chunk2 = Data("abcdefghij".utf8)
    let rangePayload = chunk1 + chunk2

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk1, chunk2],
        headers: [
          "Content-Range": "bytes 10-29/100",
          "Content-Length": String(rangePayload.count),
          "x-goog-generation": "777",
        ]
      ),
      for: downloadUrl
    )

    let policy = RecordingResumePolicy()
    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(range: 10...29)!
      $0.resumePolicy = policy
    }

    let download = client.readObject(from: bucket, object: objectName, options: options)
    let metadata = try await download.metadata
    #expect(metadata.size == 100)

    var received = Data()
    for try await chunk in download.body {
      received.append(contentsOf: chunk)
    }

    #expect(received == rangePayload)
    #expect(
      policy.progressDetails == [
        ReadObjectDetails(bytesRead: 10, totalBytes: 20),
        ReadObjectDetails(bytesRead: 20, totalBytes: 20),
      ]
    )
  }

  @Test(arguments: [
    // No size headers at all (e.g., chunked transfer encoding without Content-Length).
    [:] as [String: String],
    // Decompressive transcoding: GCS strips Content-Encoding, omits Content-Length, and sends
    // the compressed size in x-goog-stored-content-length, so the uncompressed stream size is unknown.
    ["x-goog-stored-content-length": "42"],
  ])
  func downloadObjectWithoutSizeHeadersLeavesReadObjectDetailsTotalBytesNil(
    headers: [String: String]
  ) async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "unknown-size.bin"
    let payload = Data("chunked stream".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [payload],
        headers: headers
      ),
      for: downloadUrl
    )

    let policy = RecordingResumePolicy()
    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = policy
    }

    let download = client.readObject(from: bucket, object: objectName, options: options)
    var received = Data()
    for try await chunk in download.body {
      received.append(contentsOf: chunk)
    }

    #expect(received == payload)
    #expect(
      policy.progressDetails == [
        ReadObjectDetails(bytesRead: UInt64(payload.count), totalBytes: nil)
      ]
    )
  }

  @Test func downloadObjectPopulatesTotalBytesFromStoredContentLengthWhenContentEncodingPresent()
    async throws
  {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "compressed-stored-length.bin"
    let payload = Data("compressed-bytes".utf8)

    let downloadUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [payload],
        headers: [
          "x-goog-stored-content-length": String(payload.count),
          "Content-Encoding": "gzip",
        ]
      ),
      for: downloadUrl
    )

    let policy = RecordingResumePolicy()
    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.enableDecompressiveTranscoding = false
      $0.resumePolicy = policy
    }

    let download = client.readObject(from: bucket, object: objectName, options: options)
    var received = Data()
    for try await chunk in download.body {
      received.append(contentsOf: chunk)
    }

    #expect(received == payload)
    #expect(
      policy.progressDetails == [
        ReadObjectDetails(bytesRead: UInt64(payload.count), totalBytes: UInt64(payload.count))
      ]
    )
  }

  @Test func downloadObjectPreservesInitialFetchResumeStateAcrossStreamResumes() async throws {
    let registry = MockRegistry.create()
    let bucket = "test-bucket"
    let objectName = "initial-and-stream-resume.bin"
    let chunk1 = Data("Part1-".utf8)
    let chunk2 = Data("Part2".utf8)
    let fullPayload = chunk1 + chunk2

    let initialUrl = registry.url("/storage/v1/b/\(bucket)/o/\(objectName)?alt=media")
    let resumeUrl = registry.url(
      "/storage/v1/b/\(bucket)/o/\(objectName)?alt=media&generation=888"
    )

    // Attempt 1: 503 transient failure before headers
    registry.register(
      response: .success(statusCode: 503, data: Data("Unavailable".utf8), headers: nil),
      for: initialUrl
    )

    // Attempt 2: 200 OK yielding chunk1, then network failure
    registry.register(
      response: .stream(
        statusCode: 200,
        chunks: [chunk1],
        error: MockNetworkError(),
        headers: [
          "Content-Length": String(fullPayload.count),
          "x-goog-generation": "888",
        ]
      ),
      for: initialUrl
    )

    // Attempt 3: 206 Partial Content yielding chunk2
    registry.register(
      response: .stream(
        statusCode: 206,
        chunks: [chunk2],
        headers: [
          "Content-Range": "bytes \(chunk1.count)-\(fullPayload.count - 1)/\(fullPayload.count)",
          "Content-Length": String(chunk2.count),
          "x-goog-generation": "888",
        ]
      ),
      for: resumeUrl
    )

    let policy = RecordingResumePolicy()
    let client = try makeClient(registry: registry)
    let options = ReadObjectOptions().with {
      $0.resumePolicy = policy
    }

    let download = client.readObject(from: bucket, object: objectName, options: options)
    var received = Data()
    for try await chunk in download.body {
      received.append(contentsOf: chunk)
    }

    #expect(received == fullPayload)
    #expect(
      policy.errorDetails == [
        ReadObjectDetails(bytesRead: 0, totalBytes: nil),
        ReadObjectDetails(bytesRead: UInt64(chunk1.count), totalBytes: UInt64(fullPayload.count)),
      ]
    )
    #expect(
      policy.progressDetails == [
        ReadObjectDetails(bytesRead: UInt64(chunk1.count), totalBytes: UInt64(fullPayload.count)),
        ReadObjectDetails(
          bytesRead: UInt64(fullPayload.count), totalBytes: UInt64(fullPayload.count)),
      ]
    )
  }

  @Test(
    "parseHTTPDate parses RFC 9110 HTTP-date and RFC 3339 strings",
    arguments: [
      // RFC 9110 HTTP-date variants (GMT, UTC, single-digit day, and numeric offsets).
      ("Thu, 01 Jan 1970 00:00:00 GMT", Int64(0), Int32(0)),
      ("Sun, 06 Nov 1994 08:49:37 GMT", Int64(784_111_777), Int32(0)),
      ("Fri, 07 Aug 2026 01:00:00 GMT", Int64(1_786_064_400), Int32(0)),
      ("Fri, 7 Aug 2026 01:00:00 GMT", Int64(1_786_064_400), Int32(0)),
      ("Fri, 07 Aug 2026 01:00:00 UTC", Int64(1_786_064_400), Int32(0)),
      ("Fri, 07 Aug 2026 03:00:00 +0200", Int64(1_786_064_400), Int32(0)),
      ("Thu, 06 Aug 2026 18:00:00 -0700", Int64(1_786_064_400), Int32(0)),
      // RFC 3339 fallback variants, including sub-millisecond nanosecond precision.
      ("2026-08-07T01:00:00Z", Int64(1_786_064_400), Int32(0)),
      ("2026-08-07T03:00:00+02:00", Int64(1_786_064_400), Int32(0)),
      ("2026-08-07T01:00:00.5Z", Int64(1_786_064_400), Int32(500_000_000)),
      ("2026-08-07T01:00:00.123456789Z", Int64(1_786_064_400), Int32(123_456_789)),
    ]
  )
  func parseHTTPDateValidInputs(input: String, expectedSeconds: Int64, expectedNanos: Int32) throws
  {
    let expected = try GoogleWKT.WKTTimestamp(seconds: expectedSeconds, nanos: expectedNanos)
    #expect(StorageClient.parseHTTPDate(input) == expected)
  }

  @Test(
    "parseHTTPDate returns nil for malformed or out-of-range strings",
    arguments: [
      "",
      "not-a-date",
      "Fri, 32 Aug 2026 01:00:00 GMT",
      "Fri, 07 Aug 2026 25:00:00 GMT",
      // Out-of-range >4-digit HTTP-date years must return nil rather than clamp.
      "Fri, 07 Aug 10000 01:00:00 GMT",
      // Trailing characters after a valid date must be rejected rather than prefix-matched.
      "Fri, 07 Aug 2026 01:00:00 GMT trailing",
      "2026-08-07T01:00:00Z trailing",
      "2026-13-07T01:00:00Z",
      "10000-01-01T00:00:00Z",
      "2026-08-07 01:00:00Z",
    ]
  )
  func parseHTTPDateInvalidInputs(input: String) {
    #expect(StorageClient.parseHTTPDate(input) == nil)
  }

  // Verifies header fallback order: Last-Modified -> Date -> x-goog-date -> nil.
  @Test func parseReadObjectMetadataUpdateTimeHeaderPrecedence() throws {
    let lastModifiedOnly = try StorageClient.parseReadObjectMetadata(
      from: NIOHTTP1.HTTPHeaders([
        ("Last-Modified", "Fri, 07 Aug 2026 01:00:00 GMT"),
        ("Date", "Thu, 01 Jan 1970 00:00:00 GMT"),
        ("x-goog-date", "Sun, 06 Nov 1994 08:49:37 GMT"),
      ]),
      bucket: "test-bucket",
      object: "obj"
    )
    #expect(
      lastModifiedOnly.updateTime
        == (try GoogleWKT.WKTTimestamp(seconds: 1_786_064_400, nanos: 0))
    )

    let dateFallback = try StorageClient.parseReadObjectMetadata(
      from: NIOHTTP1.HTTPHeaders([
        ("Date", "Sun, 06 Nov 1994 08:49:37 GMT"),
        ("x-goog-date", "Thu, 01 Jan 1970 00:00:00 GMT"),
      ]),
      bucket: "test-bucket",
      object: "obj"
    )
    #expect(
      dateFallback.updateTime == (try GoogleWKT.WKTTimestamp(seconds: 784_111_777, nanos: 0))
    )

    let googDateFallback = try StorageClient.parseReadObjectMetadata(
      from: NIOHTTP1.HTTPHeaders([
        ("x-goog-date", "2026-08-07T01:00:00.5Z")
      ]),
      bucket: "test-bucket",
      object: "obj"
    )
    #expect(
      googDateFallback.updateTime
        == (try GoogleWKT.WKTTimestamp(seconds: 1_786_064_400, nanos: 500_000_000))
    )

    let noDateHeaders = try StorageClient.parseReadObjectMetadata(
      from: NIOHTTP1.HTTPHeaders(),
      bucket: "test-bucket",
      object: "obj"
    )
    #expect(noDateHeaders.updateTime == nil)
  }

  // Exercises concurrent access (interleaving valid and invalid inputs) against the shared
  // DateFormatter.
  @Test func parseHTTPDateConcurrentAccess() async throws {
    let cases: [(String, GoogleWKT.WKTTimestamp?)] = [
      (
        "Fri, 07 Aug 2026 01:00:00 GMT",
        try GoogleWKT.WKTTimestamp(seconds: 1_786_064_400, nanos: 0)
      ),
      ("not-a-date", nil),
      (
        "Sun, 06 Nov 1994 08:49:37 GMT",
        try GoogleWKT.WKTTimestamp(seconds: 784_111_777, nanos: 0)
      ),
      (
        "2026-08-07T01:00:00.123456789Z",
        try GoogleWKT.WKTTimestamp(seconds: 1_786_064_400, nanos: 123_456_789)
      ),
      (
        "Thu, 01 Jan 1970 00:00:00 GMT",
        try GoogleWKT.WKTTimestamp(seconds: 0, nanos: 0)
      ),
    ]

    await withTaskGroup(of: Bool.self) { group in
      for worker in 0..<8 {
        group.addTask {
          for i in 0..<100 {
            let (input, expected) = cases[(worker + i) % cases.count]
            if StorageClient.parseHTTPDate(input) != expected {
              return false
            }
          }
          return true
        }
      }
      for await passed in group {
        #expect(passed)
      }
    }
  }

  @Test(arguments: [
    ("projects/_/buckets/bucket%2Fb", "bucket%252Fb"),
    ("projects/_/buckets/a?b#c", "a%3Fb%23c"),
  ])
  func downloadObjectEncodesBucketPathSegment(
    bucket: String, encodedBucket: String
  ) async throws {
    let registry = MockRegistry.create()
    let objectName = "file.txt"
    let payload = Data("bucket-encoded".utf8)
    let downloadUrl = registry.url("/storage/v1/b/\(encodedBucket)/o/\(objectName)?alt=media")

    registry.register(
      response: .success(statusCode: 200, data: payload, headers: nil),
      for: downloadUrl
    )

    let client = try makeClient(registry: registry)
    let result = client.readObject(from: bucket, object: objectName)
    let metadata = try await result.metadata
    #expect(metadata.bucket == BucketName.formatResourceName(bucket))

    var downloaded = Data()
    for try await chunk in result.body {
      downloaded.append(contentsOf: chunk)
    }
    #expect(downloaded == payload)
  }

  @Test(arguments: [
    "",
    "../other-bucket",
    "projects/_/buckets/..",
  ])
  func downloadObjectRejectsInvalidBucketWithoutHTTPRequest(bucket: String) async throws {
    let registry = MockRegistry.create()
    let readOptions = ReadObjectOptions().with {
      $0.resumePolicy = AlwaysResume<ReadObjectDetails>.unbounded()
    }
    let client = try makeClient(registry: registry, readObjectOptions: readOptions)

    let handleForMetadata = client.readObject(from: bucket, object: "file.txt")
    let metadataError = await #expect(throws: ReadObjectError.self) {
      _ = try await handleForMetadata.metadata
    }
    guard case .requestError(.binding) = metadataError else {
      Issue.record(
        "Expected ReadObjectError.requestError(.binding), got \(String(describing: metadataError))"
      )
      return
    }

    let handleForBody = client.readObject(from: bucket, object: "file.txt")
    let bodyError = await #expect(throws: ReadObjectError.self) {
      for try await _ in handleForBody.body {}
    }
    guard case .requestError(.binding) = bodyError else {
      Issue.record(
        "Expected ReadObjectError.requestError(.binding), got \(String(describing: bodyError))"
      )
      return
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  @Test(arguments: ["", ".", ".."])
  func downloadObjectRejectsInvalidObjectWithoutHTTPRequest(object: String) async throws {
    let registry = MockRegistry.create()
    let readOptions = ReadObjectOptions().with {
      $0.resumePolicy = AlwaysResume<ReadObjectDetails>.unbounded()
    }
    let client = try makeClient(registry: registry, readObjectOptions: readOptions)

    let handleForMetadata = client.readObject(from: "test-bucket", object: object)
    let metadataError = await #expect(throws: ReadObjectError.self) {
      _ = try await handleForMetadata.metadata
    }
    guard case .requestError(.binding) = metadataError else {
      Issue.record(
        "Expected ReadObjectError.requestError(.binding), got \(String(describing: metadataError))"
      )
      return
    }

    let handleForBody = client.readObject(from: "test-bucket", object: object)
    let bodyError = await #expect(throws: ReadObjectError.self) {
      for try await _ in handleForBody.body {}
    }
    guard case .requestError(.binding) = bodyError else {
      Issue.record(
        "Expected ReadObjectError.requestError(.binding), got \(String(describing: bodyError))"
      )
      return
    }
    #expect(registry.recordedRequests().isEmpty)
  }

  @Test func encodedObjectNameOnlyKeepsUnreservedASCII() throws {
    let unreserved = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~".utf8)
    let input = String((UInt8(0)...0x7F).map { Character(UnicodeScalar($0)) })
    let expected = (UInt8(0)...0x7F).map { byte in
      if unreserved.contains(byte) {
        return String(UnicodeScalar(byte))
      }
      let hex = String(byte, radix: 16, uppercase: true)
      return hex.count == 1 ? "%0\(hex)" : "%\(hex)"
    }.joined()

    #expect(try StorageClient.encodedObjectName(input) == expected)
  }

  @Test(arguments: [
    ("my-object", "my-object"),
    ("/", "%2F"),
    ("./foo", ".%2Ffoo"),
    ("../foo", "..%2Ffoo"),
    ("a/./b", "a%2F.%2Fb"),
    ("a/../b", "a%2F..%2Fb"),
    ("a/.", "a%2F."),
    ("a/..", "a%2F.."),
    ("...", "..."),
    (".hidden", ".hidden"),
    ("a.", "a."),
    ("..a", "..a"),
    ("a..", "a.."),
    ("a..b", "a..b"),
    ("%2e", "%252e"),
    (".%2e", ".%252e"),
    ("%2e%2e", "%252e%252e"),
    (".\t.", ".%09."),
    (".\n.", ".%0A."),
    ("..\r", "..%0D"),
    ("test-\u{e9} \u{1F600}", "test-%C3%A9%20%F0%9F%98%80"),
  ])
  func encodedObjectNameValidTests(input: String, expected: String) throws {
    #expect(try StorageClient.encodedObjectName(input) == expected)
  }

  @Test func encodedObjectNameRejectsEmpty() {
    let error = #expect(throws: RequestError.self) {
      _ = try StorageClient.encodedObjectName("")
    }
    guard case .binding(let bindingError) = error else {
      Issue.record("Expected RequestError.binding, got \(String(describing: error))")
      return
    }
    #expect(
      bindingError
        == BindingError(paths: [
          PathMismatch(substitutions: [
            SubstitutionMismatch(fieldName: "object", problem: .unset)
          ])
        ])
    )
  }

  @Test(arguments: [".", ".."])
  func encodedObjectNameRejectsDotSegments(input: String) {
    let error = #expect(throws: RequestError.self) {
      _ = try StorageClient.encodedObjectName(input)
    }
    guard case .binding(let bindingError) = error else {
      Issue.record("Expected RequestError.binding, got \(String(describing: error))")
      return
    }
    #expect(bindingError == BindingError(fieldName: "object", invalidValue: input))
  }
}
