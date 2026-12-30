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
import GoogleAuth
import GoogleCloudTestHelpers
@_spi(GoogleCloudInternal) import GoogleGax
import NIOHTTP1
import Testing

@Suite struct GaxRedirectTests {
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
    try await CaptureServer.withServer(
      handler: { _ in .json(#"{"message": "leaked"}"#) }
    ) { target in
      let redirectLocation = target.url("/captured")
      try await CaptureServer.withServer(
        handler: { _ in .redirect(status, to: redirectLocation) }
      ) { origin in
        let options = try ClientOptions().with {
          $0.endpoint = origin.endpoint
          $0.universeDomain = Credentials.defaultUniverseDomain
          $0.credentials = try Credentials(configuration: .apiKey("test-secret-api-key"))
          $0.quotaProject = "test-quota-project"
        }
        let client = try _HTTPClient(
          from: options,
          withDefaultEndpoint: "https://example.googleapis.com"
        )

        let getRequest = try await client.newRequest(path: "/v1/items", query: [])
        let getResult = try await getRequest.rpc(TestPayload.self, timeout: .seconds(10))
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
        let postResult = try await postRequest.rpc(TestPayload.self, timeout: .seconds(10))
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
    try await CaptureServer.withServer(
      handler: { request in
        CaptureServer.Response(
          status: .permanentRedirect,
          headers: NIOHTTP1.HTTPHeaders([
            ("Location", request.url(request.uri)),
            ("Range", "bytes=0-9"),
          ])
        )
      }
    ) { origin in
      let options = try ClientOptions().with {
        $0.endpoint = origin.endpoint
        $0.universeDomain = Credentials.defaultUniverseDomain
        $0.credentials = try Credentials(configuration: .anonymous)
      }
      let client = try _HTTPClient(
        from: options,
        withDefaultEndpoint: "https://example.googleapis.com"
      )
      var request = try await client.newRequest(path: "/upload/session/123", query: [])
      request.setMethod(.PUT)
      request.setBody(data: Data("chunk-data".utf8))

      let response = try await request.execute(timeout: .seconds(10))
      #expect(response.status == .permanentRedirect)
      #expect(response.headers.first(name: "Location") == origin.url("/upload/session/123"))
      #expect(response.headers.first(name: "Range") == "bytes=0-9")
      let body = try await response.data(upTo: 1024)
      #expect(body.isEmpty)
      #expect(origin.requests.count == 1)
    }
  }
}
