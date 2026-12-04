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
import NIOHTTP1
import Testing

@Suite struct StorageHTTPClientHolderTests {
  private static func sampleCSEK() throws -> CustomerEncryptionKeyOptions {
    try CustomerEncryptionKeyOptions(key: SymmetricKey(data: Data(repeating: 0x42, count: 32)))
  }

  private static func makeClient(endpoint: String) throws -> StorageClient {
    let options = try StorageClientOptions().with {
      $0.connectionPoolSize = 1
      $0.client = try .init().with {
        $0.endpoint = endpoint
        $0.credentials = try Credentials(configuration: .anonymous)
      }
    }
    return try StorageClient(options)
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
    // Nest two loopback servers so `target` binds a distinct port (cross-origin) before `origin`
    // builds its `Location` header, and so we can assert no redirected request reaches `target`.
    try await LoopbackHTTPServer.withServer(
      handler: { _ in .json(#"{"name": "leaked"}"#) }
    ) { target in
      let redirectLocation = target.url("/leaked")
      try await LoopbackHTTPServer.withServer(
        handler: { _ in .redirect(status, to: redirectLocation) }
      ) { origin in
        let client = try Self.makeClient(endpoint: origin.baseURL)
        let csek = try Self.sampleCSEK()
        let readOptions = ReadObjectOptions().with { $0.customerEncryptionKey = csek }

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
        #expect(origin.requests.count == 1)
        #expect(target.requests.isEmpty)
      }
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
    // Nest two loopback servers so `target` binds a distinct port (cross-origin) before `origin`
    // builds its `Location` header, and so we can assert no redirected request reaches `target`.
    try await LoopbackHTTPServer.withServer(
      handler: { _ in .json(#"{"name": "leaked"}"#) }
    ) { target in
      let redirectLocation = target.url("/leaked")
      try await LoopbackHTTPServer.withServer(
        handler: { _ in .redirect(status, to: redirectLocation) }
      ) { origin in
        let client = try Self.makeClient(endpoint: origin.baseURL)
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
        #expect(origin.requests.count == 1)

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
        #expect(origin.requests.count == 2)
        #expect(target.requests.isEmpty)
      }
    }
  }

  @Test func resumableUploadHandles308WithSelfReferencingLocation() async throws {
    let chunkSize = 256 * 1024
    try await LoopbackHTTPServer.withServer(
      maxContentLength: 1 << 20,
      handler: { request in
        let sessionURL =
          "http://127.0.0.1:\(request.port)/upload/storage/v1/b/test-bucket/o?upload_id=session-123"
        if request.method == .POST {
          return LoopbackHTTPResponse(
            status: .ok,
            headers: NIOHTTP1.HTTPHeaders([("Location", sessionURL)])
          )
        }
        if request.body.count == chunkSize {
          // Echo the same session URI in `Location` on `308 Resume Incomplete`. With redirects
          // enabled, `AsyncHTTPClient` treated this as RFC 7538 `308 Permanent Redirect` and threw
          // `HTTPClientError.redirectCycleDetected`.
          return LoopbackHTTPResponse(
            status: .permanentRedirect,
            headers: NIOHTTP1.HTTPHeaders([
              ("Location", sessionURL),
              ("Range", "bytes=0-\(request.body.count - 1)"),
            ])
          )
        }
        return .json(#"{"name": "chunked.bin", "bucket": "test-bucket"}"#)
      }
    ) { origin in
      let client = try Self.makeClient(endpoint: origin.baseURL)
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
      #expect(origin.requests.map(\.method) == [.POST, .PUT, .PUT])
      let totalBytes = origin.requests.filter { $0.method == .PUT }.map(\.body.count).reduce(0, +)
      #expect(totalBytes == payload.count)
    }
  }

  @Test(arguments: [nil as Int?, 256 * 1024 as Int?])
  func resumableUploadChunkDoesNotFollowCrossOrigin307Redirect(chunkSize: Int?) async throws {
    // Nest two loopback servers so `target` binds a distinct port (cross-origin) before `origin`
    // builds its `Location` header, and so we can assert no redirected request reaches `target`.
    try await LoopbackHTTPServer.withServer(
      handler: { _ in .json(#"{"name": "leaked"}"#) }
    ) { target in
      let redirectLocation = target.url("/leaked")
      try await LoopbackHTTPServer.withServer(
        maxContentLength: 1 << 20,
        handler: { request in
          if request.method == .POST {
            let sessionURL =
              "http://127.0.0.1:\(request.port)/upload/storage/v1/b/test-bucket/o?upload_id=session-redirect"
            return LoopbackHTTPResponse(
              status: .ok,
              headers: NIOHTTP1.HTTPHeaders([("Location", sessionURL)])
            )
          }
          return .redirect(.temporaryRedirect, to: redirectLocation)
        }
      ) { origin in
        let client = try Self.makeClient(endpoint: origin.baseURL)
        let csek = try Self.sampleCSEK()
        let writeOptions = WriteObjectOptions().with {
          $0.resumableUploadThreshold = 0
          $0.chunkSize = chunkSize
          $0.customerEncryptionKey = csek
          $0.checksums = .off
        }

        let error = await #expect(throws: WriteObjectError.self) {
          _ = try await client.writeObject(
            BytesSource(data: Data(repeating: 0xCD, count: 4096)),
            to: "test-bucket",
            as: "redirected-chunk.bin",
            options: writeOptions
          )
        }
        if case .requestError(.http(let details)) = error {
          #expect(details.statusCode == 307)
          #expect(details.headers["Location"] == redirectLocation)
        } else {
          Issue.record(
            "Expected WriteObjectError.requestError(.http), got \(String(describing: error))"
          )
        }
        #expect(origin.requests.map(\.method) == [.POST, .PUT])
        #expect(target.requests.isEmpty)
      }
    }
  }
}
