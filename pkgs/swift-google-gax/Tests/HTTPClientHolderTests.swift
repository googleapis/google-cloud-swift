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
import NIOHTTP1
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
    // Nest two loopback servers so `target` binds a distinct port (cross-origin) before `origin`
    // builds its `Location` header, and so we can assert no redirected request reaches `target`.
    try await LoopbackHTTPServer.withServer(
      handler: { _ in .json(#"{"message": "leaked"}"#) }
    ) { target in
      let redirectLocation = target.url("/captured")
      try await LoopbackHTTPServer.withServer(
        handler: { _ in .redirect(status, to: redirectLocation) }
      ) { origin in
        let options = try ClientOptions().with {
          $0.endpoint = origin.baseURL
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
          return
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
          return
        }
        #expect(postDetails.statusCode == Int(status.code))
        #expect(postDetails.headers["Location"] == redirectLocation)
        #expect(origin.requests.count == 2)
        #expect(target.requests.isEmpty)
      }
    }
  }

  @Test func returns308WithSelfReferencingLocationWithoutCycleError() async throws {
    try await LoopbackHTTPServer.withServer(
      handler: { request in
        LoopbackHTTPResponse(
          status: .permanentRedirect,
          headers: NIOHTTP1.HTTPHeaders([
            ("Location", "http://127.0.0.1:\(request.port)\(request.uri)"),
            ("Range", "bytes=0-9"),
          ])
        )
      }
    ) { origin in
      let sessionURL = origin.url("/upload/session/123")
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
      #expect(origin.requests.count == 1)
    }
  }
}
