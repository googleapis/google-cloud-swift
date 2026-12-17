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
import Synchronization
import Testing
import struct Logging.Logger
@_spi(GoogleCloudInternal) @testable import GoogleGax
@_spi(GoogleCloudInternal) import GoogleAuth
import GoogleRpc
import struct GoogleWKT.WKTEmpty
import AsyncHTTPClient
import NIOCore
import NIOFoundationCompat
import NIOHTTP1

@Suite struct HTTPClientTests {
  @Test(arguments: [
    // A `?` in the path results in a percent-encoded `?` == %3F
    ("/path?$name=value", "path%3F$name=value"),
    // A percent-encoded `?` in the path results in a percent-encoded `%` == %25
    ("/path%3F$name=value", "path%253F$name=value"),
  ]) func escapePath(
    inputPath: String, wantPath: String
  ) async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let query = [URLQueryItem(name: "$alt", value: "json")]
    let request = try await client.newRequest(path: inputPath, query: query)
    // Note the percent-escaped `?`
    #expect(
      request.components.url?.absoluteString == "http://localhost:1234/\(wantPath)?$alt=json")
  }

  @Test func emptyQuery() async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let request = try await client.newRequest(path: "/path", query: [])
    #expect(request.components.url?.absoluteString == "http://localhost:1234/path")

    let percentEncodedRequest = try await client.newRequest(percentEncodedPath: "/path", query: [])
    #expect(percentEncodedRequest.components.url?.absoluteString == "http://localhost:1234/path")
  }

  @Test(arguments: [
    // Pre-encoded characters like %2F, %20, %3F are preserved without re-encoding
    (
      "/path/to/folder%2Ffile.json",
      "http://localhost:1234/path/to/folder%2Ffile.json?$alt=json"
    ),
    (
      "/path%20with%20spaces/item",
      "http://localhost:1234/path%20with%20spaces/item?$alt=json"
    ),
    (
      "/path%3Fname=value",
      "http://localhost:1234/path%3Fname=value?$alt=json"
    ),
  ]) func percentEncodedPath(
    inputPath: String, wantURL: String
  ) async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let query = [URLQueryItem(name: "$alt", value: "json")]
    let request = try await client.newRequest(percentEncodedPath: inputPath, query: query)
    #expect(request.components.url?.absoluteString == wantURL)
  }

  @Test func requestFromURI() async throws {
    let endpoint = "https://storage.googleapis.com"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let uri = "https://storage.googleapis.com/upload/storage/v1/b/my-bucket/o?upload_id=12345"
    var request = try await client.newRequest(uri: uri)
    request.setHeader(name: "X-Test-Header", value: "TestValue")
    request.setBody(data: Data("test".utf8))
    #expect(request.components.url?.absoluteString == uri)
    #expect(request.headers["X-Test-Header"] == ["TestValue"])
    guard case .byteBuffer(let buf) = request.body else {
      Issue.record("expected .byteBuffer body")
      return
    }
    #expect(Data(buffer: buf) == Data("test".utf8))

    var buffer = ByteBufferAllocator().buffer(capacity: 4)
    buffer.writeString("test2")
    request.setBody(buffer: buffer)
    guard case .byteBuffer(let buf) = request.body else {
      Issue.record("expected .byteBuffer body")
      return
    }
    #expect(buf == buffer)
  }

  @Test func requestOptionsHeaders() async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let reqOptions = RequestOptions().with {
      $0.headers = [
        ("x-multi-header", "first"),
        ("x-multi-header", "second"),
      ]
      $0.headers["x-goog-gcs-idempotency-token"] = "test-token"
      $0.headers["Custom-Header"] = "overridden-val"
      $0.headers["custom-header"] = "custom-val"
    }
    let request = try await client.newRequest(path: "/test", query: [], options: reqOptions)
    #expect(request.headers["x-goog-gcs-idempotency-token"] == ["test-token"])
    #expect(request.headers["custom-header"] == ["custom-val"])
    #expect(request.headers["x-multi-header"] == ["first", "second"])

    let percentEncodedRequest = try await client.newRequest(
      percentEncodedPath: "/test", query: [], options: reqOptions
    )
    #expect(percentEncodedRequest.headers["x-goog-gcs-idempotency-token"] == ["test-token"])
    #expect(percentEncodedRequest.headers["custom-header"] == ["custom-val"])
    #expect(percentEncodedRequest.headers["x-multi-header"] == ["first", "second"])

    let componentsRequest = try await client.newRequest(
      uri: "http://localhost:1234/test", options: reqOptions
    )
    #expect(componentsRequest.headers["x-goog-gcs-idempotency-token"] == ["test-token"])
    #expect(componentsRequest.headers["custom-header"] == ["custom-val"])
    #expect(componentsRequest.headers["x-multi-header"] == ["first", "second"])
  }

  @Test func requestOptionsHeadersReservedHeadersIgnored() async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let reqOptions = RequestOptions().with {
      $0.headers = [
        "authorization": "Bearer bad-token",
        "Authorization": "Bearer bad-token-upper",
        "x-goog-api-key": "bad-key",
        "x-goog-user-project": "bad-project",
        "x-goog-api-client": "bad-client",
        "x-goog-request-params": "bad-params",
        "Host": "evil.com",
        "host": "evil-lower.com",
        "user-agent": "bad-agent",
        "x-goog-gcs-idempotency-token": "valid-token",
      ]
    }
    let request = try await client.newRequest(path: "/test", query: [], options: reqOptions)
    #expect(request.headers["authorization"].isEmpty)
    #expect(request.headers["x-goog-api-key"].isEmpty)
    #expect(request.headers["x-goog-user-project"].isEmpty)
    #expect(request.headers["x-goog-api-client"] == [client.clientHeader.build()])
    #expect(request.headers["x-goog-request-params"].isEmpty)
    #expect(request.headers["user-agent"].isEmpty)
    #expect(request.headers["Host"] == ["localhost:1234"])
    #expect(request.headers["x-goog-gcs-idempotency-token"] == ["valid-token"])
  }

  @Test func requestOptionsHeadersAuthPrecedence() async throws {
    struct MockAuthCredentials: CredentialsProtocol {
      let authHeaders: AuthHeaders
      func headers() async throws -> AuthHeaders {
        self.authHeaders
      }
    }
    struct DummyHTTPClient: _HTTPClientProtocol {
      func execute(request: HTTPClientRequest, timeout: Duration) async throws
        -> HTTPClientResponse
      {
        fatalError("Not called during newRequest")
      }
    }
    let endpoint = "http://localhost:1234"
    let mockCreds = MockAuthCredentials(
      authHeaders: [
        ("authorization", "Bearer valid-auth-token"),
        ("x-custom-future-auth", "future-valid-token"),
      ]
    )
    let client = try _HTTPClient(
      DummyHTTPClient(),
      endpoint: endpoint,
      credentials: mockCreds
    )
    let reqOptions = RequestOptions().with {
      $0.headers["authorization"] = "Bearer bad-token"
      $0.headers["x-custom-future-auth"] = "bad-future-token"
      $0.headers["x-legitimate-custom"] = "legit-val"
    }
    let request = try await client.newRequest(path: "/test", query: [], options: reqOptions)
    #expect(request.headers["authorization"] == ["Bearer valid-auth-token"])
    #expect(request.headers["x-custom-future-auth"] == ["future-valid-token"])
    #expect(request.headers["x-legitimate-custom"] == ["legit-val"])
  }

  @Test(arguments: [
    "bad-bad-bad",
    "htt://localhost:1",
    "file:///etc/passwd",
    "http:///",
    "https:///",
  ]) func badEndpoint(input: String) throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
      $0.endpoint = input
    }
    let error = #expect(throws: ClientError.self) {
      let _ = try _HTTPClient(from: options, withDefaultEndpoint: "https://localhost:1234")
    }
    guard case let .invalidEndpoint(msg) = error else {
      Issue.record("Mismatched error type, want .invalidEndpoint, got=\(error).")
      return
    }
    #expect(msg.contains(input), "error=\(error)")
  }

  @Test(arguments: [
    "bad-bad-bad",
    "htt://localhost:1",
    "file:///etc/passwd",
    "http:///",
    "https:///",
  ]) func badDefaultEndpoint(input: String) throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
    }
    let error = #expect(throws: ClientError.self) {
      let _ = try _HTTPClient(from: options, withDefaultEndpoint: input)
    }
    guard case let .invalidEndpoint(msg) = error else {
      Issue.record("Mismatched error type, want .invalidEndpoint, got=\(error).")
      return
    }
    #expect(msg.contains(input), "error=\(error)")
  }

  @Test func postRequest() async throws {
    let mock = MockHTTPClient { (request, timeout) in
      #expect(timeout == .seconds(1))
      #expect(request.method == .POST)
      #expect(request.url == "http://localhost:8080/v1/projects/my-project/secrets?$alt=json")

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let endpoint = "http://localhost:8080"
    let path = "/v1/projects/my-project/secrets"
    let client = try _HTTPClient(mock, endpoint: endpoint)
    var request = try await client.newRequest(
      path: path,
      query: [URLQueryItem(name: "$alt", value: "json")],
    )
    request.setMethod(.POST)
    request.setBody(data: .init("{}".utf8), ofContentType: "application/json")
    let response = try await request.execute(timeout: .seconds(1))
    #expect(response.status == .ok)
    let data = try await response.data(upTo: 1024)
    #expect(data == .init("{}".utf8))
  }

  @Test(
    arguments: [
      (.GET, .GET),
      (.PUT, .PUT),
      (.POST, .POST),
      (.DELETE, .DELETE),
      (.PATCH, .PATCH),
      (.HEAD, .HEAD),
      (.OPTIONS, .OPTIONS),
    ] as [(_HTTPClientRequest.Method, NIOHTTP1.HTTPMethod)]
  )
  func setMethodMappings(
    _ method: _HTTPClientRequest.Method,
    _ want: NIOHTTP1.HTTPMethod
  ) {
    #expect(method.nioMethod == want)
  }

  @Test func postRequestBodyJSON() async throws {
    struct TestPayload: Encodable {
      var name: String
      var floatVal: Float32
      var doubleVal: Float64
    }

    let mock = MockHTTPClient { (request, timeout) in
      #expect(timeout == .seconds(1))
      #expect(request.method == .POST)
      #expect(request.url == "http://localhost:8080/v1/projects/my-project/secrets?$alt=json")
      #expect(request.headers["Content-Type"] == ["application/json"])

      let body = try #require(request.body)
      let collected = try await body.collect(upTo: 1024)
      let bodyString = String(buffer: collected)
      #expect(bodyString.contains(#""floatVal":"NaN""#))
      #expect(bodyString.contains(#""doubleVal":"Infinity""#))
      #expect(bodyString.contains(#""name":"test""#))

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let endpoint = "http://localhost:8080"
    let path = "/v1/projects/my-project/secrets"
    let client = try _HTTPClient(mock, endpoint: endpoint)
    var request = try await client.newRequest(
      path: path,
      query: [URLQueryItem(name: "$alt", value: "json")],
    )
    request.setMethod(.POST)
    try request.setBody(
      json: TestPayload(name: "test", floatVal: .nan, doubleVal: .infinity)
    )
    let response = try await request.execute(timeout: .seconds(1))
    #expect(response.status == .ok)
  }

  @Test func postRequestBodyJSONCustomContentType() async throws {
    struct TestPayload: Encodable {
      var name: String
    }

    let mock = MockHTTPClient { (request, _) in
      #expect(request.headers["Content-Type"] == ["application/merge-patch+json"])

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    var request = try await client.newRequest(path: "/v1/test", query: [])
    try request.setBody(
      json: TestPayload(name: "patch"),
      ofContentType: "application/merge-patch+json"
    )
    let response = try await request.execute(timeout: .seconds(1))
    #expect(response.status == .ok)
  }

  @Test func postRequestBodyJSONOmittingPathFields() async throws {
    struct Child: Encodable {
      var name: String
    }
    struct TestPayload: Encodable {
      var parent: String
      var name: String
      var child: Child
    }

    let mock = MockHTTPClient { (request, _) in
      let body = try #require(request.body)
      let collected = try await body.collect(upTo: 1024)
      let bodyString = String(buffer: collected)
      #expect(!bodyString.contains(#""parent""#))
      #expect(!bodyString.contains(#""child":{"name""#))
      #expect(bodyString.contains(#""name":"keep-me""#))

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    var request = try await client.newRequest(path: "/v1/test", query: [])
    request.setMethod(.POST)
    try request.setBody(
      json: TestPayload(
        parent: "projects/p", name: "keep-me", child: Child(name: "also-omitted")),
      omitting: ["parent", "child.name"]
    )
    let response = try await request.execute(timeout: .seconds(1))
    #expect(response.status == .ok)
  }

  @Test func rpcNoTimeout() async throws {
    let mock = MockHTTPClient { (request, timeout) in
      #expect(timeout == _HTTPClientRequest.defaultTimeout)
      #expect(request.method == .GET)
      #expect(request.url == "http://localhost:8080/v1/projects/my-project/secrets?$alt=json")

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: #"{"name":"test-name", "value":"test-value"}"#))
      )
    }

    let endpoint = "http://localhost:8080"
    let path = "/v1/projects/my-project/secrets"
    let client = try _HTTPClient(mock, endpoint: endpoint)
    var request = try await client.newRequest(
      path: path,
      query: [URLQueryItem(name: "$alt", value: "json")],
    )
    request.setMethod(.GET)
    guard case .success(let response) = await request.rpc(ResponseType.self) else {
      Issue.record("expected a successful RPC")
      return
    }
    #expect(response == ResponseType(name: "test-name", value: "test-value"))
  }

  @Test(arguments: [
    "",
    "not valid json",
    #"{"name": 123, "value": "test-value"}"#,
    #"[]"#,
  ]) func rpcMalformedResponse(body: String) async throws {
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: body))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    let request = try await client.newRequest(
      path: "/v1/projects/my-project/secrets",
      query: [URLQueryItem(name: "$alt", value: "json")]
    )
    let result = await request.rpc(ResponseType.self, timeout: .seconds(1))
    guard case .failure(.malformedResponse(let message)) = result else {
      Issue.record("expected .failure(.malformedResponse), got=\(result)")
      return
    }
    #expect(message.contains("ResponseType"))
  }

  @Test func getErrorDetails() async throws {
    let endpoint = "http://localhost:8080"
    let path = "/v1/projects/test-only-project/locations/us-central1/orchestrationClusters"
    let url = "\(endpoint)\(path)?$alt=json"

    let mock = MockHTTPClient { (request, timeout) in
      #expect(request.method == .GET)
      #expect(request.url == url)

      return HTTPClientResponse(
        version: .http1_1,
        status: .forbidden,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: errorResponseWithDetails))
      )
    }

    let client = try _HTTPClient(mock, endpoint: endpoint)
    let request = try await client.newRequest(
      path: path, query: [URLQueryItem(name: "$alt", value: "json")])
    let response = await request.rpc(ResponseType.self, timeout: .seconds(1))
    guard case let .failure(.service(serviceError)) = response else {
      Issue.record("expected an service error response, got=\(response)")
      return
    }
    #expect(serviceError.code == Code.permissionDenied, "\(serviceError)")
    #expect(serviceError.message.starts(with: "Telco Automation API"), "\(serviceError)")
    #expect(serviceError.details == wantDetails, "\(serviceError)")
  }

  @Test func getHttpError() async throws {
    let endpoint = "http://localhost:8080"
    let path = "/v1/projects//locations/us-central1/orchestrationClusters"
    let url = "\(endpoint)\(path)?$alt=json"

    let mock = MockHTTPClient { (request, _) in
      #expect(request.method == .GET)
      #expect(request.url == url)

      return HTTPClientResponse(
        version: .http1_1,
        status: .notFound,
        headers: .init([("Content-Type", "text/html; charset=UTF-8")]),
        body: .bytes(.init(string: "<!DOCTYPE html><html lang=en><title>Error 404</title></html>"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: endpoint)
    let request = try await client.newRequest(
      path: path, query: [URLQueryItem(name: "$alt", value: "json")])

    let response = await request.rpc(ResponseType.self)
    guard case let .failure(.http(httpError)) = response else {
      Issue.record("expected an http error response, got=\(response)")
      return
    }
    #expect(httpError.statusCode == 404)
  }

  @Test func getHttp300Error() async throws {
    let endpoint = "http://localhost:8080"
    let path = "/v1/projects/my-project/secrets"
    let url = "\(endpoint)\(path)?$alt=json"

    let mock = MockHTTPClient { (request, _) in
      #expect(request.method == .GET)
      #expect(request.url == url)

      return HTTPClientResponse(
        version: .http1_1,
        status: .multipleChoices,
        headers: .init([("Content-Type", "text/html; charset=UTF-8")]),
        body: .bytes(
          .init(string: "<!DOCTYPE html><html lang=en><title>300 Multiple Choices</title></html>"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: endpoint)
    let request = try await client.newRequest(
      path: path, query: [URLQueryItem(name: "$alt", value: "json")])

    let response = await request.rpc(ResponseType.self)
    guard case let .failure(.http(httpError)) = response else {
      Issue.record("expected an http error response, got=\(response)")
      return
    }
    #expect(httpError.statusCode == 300)
  }

  @Test(arguments: [
    (code: 199, wantIsError: true),
    (code: 200, wantIsError: false),
    (code: 299, wantIsError: false),
    (code: 300, wantIsError: true),
  ]) func responseIsErrorBoundary(code: Int, wantIsError: Bool) {
    let rawResponse = HTTPClientResponse(
      version: .http1_1,
      status: HTTPResponseStatus(statusCode: code),
      body: .bytes(.init(string: "{}"))
    )
    let response = _HTTPClientResponse(rawResponse)
    #expect(response.isError() == wantIsError)
  }

  @Test("verify the client when used as GAPICs do for Create-like operations")
  func useAsGAPICCreate() async throws {
    let clientHeader = GoogleGax._gapicApiClientHeader(packageVersion: "1.2.3")
    var wantURL = URLComponents()
    wantURL.scheme = "https"
    wantURL.host = "test-only.googleapis.com"
    wantURL.path = "/v1/projects/p/things"
    wantURL.percentEncodedQueryItems = [
      URLQueryItem(name: "$alt", value: "json%3Benum-encoding%3Dint"),
      URLQueryItem(name: "thingId", value: "test-only-thing-id"),
    ]
    let wantURLString = wantURL.url?.absoluteString
    let requestBody = Data(#"{"thingAttribute":"test-value"}"#.utf8)
    let responseBody = #"{"name":"projects/p/things/test-only-thing-id"}"#

    let mockCredentials = MockCredentials([
      {
        return [
          ("authorization", "test-only-auth"),
          ("x-goog-auth", "test-only-auth2"),
        ]
      }
    ])
    let mock = MockHTTPClient { @Sendable (request, _) in
      #expect(request.method == .POST)
      #expect(request.url == wantURLString)
      #expect(request.headers[_HeaderNames.apiClient] == [clientHeader])
      #expect(request.headers["authorization"] == ["test-only-auth"])
      #expect(request.headers["x-goog-auth"] == ["test-only-auth2"])
      #expect(request.headers["content-type"] == ["application/json"])

      let buffer = try await request.body!.collect(upTo: 1024)
      #expect(Data(buffer: buffer) == requestBody)

      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: responseBody))
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://test-only.googleapis.com",
      credentials: mockCredentials,
      clientHeader: .gapic(packageVersion: "1.2.3")
    )

    let path = "/v1/projects/p/things"
    var query = [
      URLQueryItem(name: "$alt", value: "json;enum-encoding=int")
    ]
    let encoder = GoogleGax._QueryParameterEncoder()
    query.append(contentsOf: try encoder.encode("test-only-thing-id", prefix: "thingId"))
    var req = try await client.newRequest(path: path, query: query)
    req.setMethod(.POST)
    req.setBody(data: requestBody, ofContentType: "application/json")
    let response = try await req.rpc(ResponseType.self).get()
    #expect(response == ResponseType(name: "projects/p/things/test-only-thing-id", value: ""))
  }

  @Test("verify the client when used as GAPICs do for Get-like operations")
  func useAsGAPICGet() async throws {
    let clientHeader = GoogleGax._gapicApiClientHeader(packageVersion: "1.2.3")
    var wantURL = URLComponents()
    wantURL.scheme = "https"
    wantURL.host = "test-only.googleapis.com"
    wantURL.path = "/v1/projects/p/things/test-only-thing-id"
    wantURL.percentEncodedQueryItems = [
      URLQueryItem(name: "$alt", value: "json%3Benum-encoding%3Dint")
    ]
    let wantURLString = wantURL.url?.absoluteString
    let responseBody = #"{"name":"projects/p/things/test-only-thing-id","value":"test-value"}"#

    let mockCredentials = MockCredentials([
      {
        return [
          ("authorization", "test-only-auth"),
          ("x-goog-auth", "test-only-auth2"),
        ]
      }
    ])
    let mock = MockHTTPClient { @Sendable (request, _) in
      #expect(request.method == .GET)
      #expect(request.url == wantURLString)
      #expect(request.headers[_HeaderNames.apiClient] == [clientHeader])
      #expect(request.headers["authorization"] == ["test-only-auth"])
      #expect(request.headers["x-goog-auth"] == ["test-only-auth2"])
      #expect(request.headers["content-type"] == [])
      #expect(request.body == nil)

      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: responseBody))
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://test-only.googleapis.com",
      credentials: mockCredentials,
      clientHeader: .gapic(packageVersion: "1.2.3")
    )

    let path = "/v1/projects/p/things/test-only-thing-id"
    let query = [
      URLQueryItem(name: "$alt", value: "json;enum-encoding=int")
    ]
    var req = try await client.newRequest(path: path, query: query)
    req.setMethod(.GET)
    let response = try await req.rpc(ResponseType.self).get()
    #expect(
      response == ResponseType(name: "projects/p/things/test-only-thing-id", value: "test-value"))
  }

  @Test("verify the client when used as GAPICs do for Delete-like operations")
  func useAsGAPICDelete() async throws {
    let clientHeader = GoogleGax._gapicApiClientHeader(packageVersion: "1.2.3")
    var wantURL = URLComponents()
    wantURL.scheme = "https"
    wantURL.host = "test-only.googleapis.com"
    wantURL.path = "/v1/projects/p/things/test-only-thing-id"
    wantURL.percentEncodedQueryItems = [
      URLQueryItem(name: "$alt", value: "json%3Benum-encoding%3Dint")
    ]
    let wantURLString = wantURL.url?.absoluteString

    let mockCredentials = MockCredentials([
      {
        return [
          ("authorization", "test-only-auth"),
          ("x-goog-auth", "test-only-auth2"),
        ]
      }
    ])
    let mock = MockHTTPClient { @Sendable (request, _) in
      #expect(request.method == .GET)
      #expect(request.url == wantURLString)
      #expect(request.headers[_HeaderNames.apiClient] == [clientHeader])
      #expect(request.headers["authorization"] == ["test-only-auth"])
      #expect(request.headers["x-goog-auth"] == ["test-only-auth2"])
      #expect(request.headers["content-type"] == [])
      #expect(request.body == nil)

      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: "{}")),
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://test-only.googleapis.com",
      credentials: mockCredentials,
      clientHeader: .gapic(packageVersion: "1.2.3")
    )

    let path = "/v1/projects/p/things/test-only-thing-id"
    let query = [
      URLQueryItem(name: "$alt", value: "json;enum-encoding=int")
    ]
    var req = try await client.newRequest(path: path, query: query)
    req.setMethod(.GET)
    _ = try await req.rpc(GoogleWKT.WKTEmpty.self).get()
  }

  @Test("verify the client when used as GAPICs do for Delete-like operations")
  func useAsGAPICDeleteWithError() async throws {
    let clientHeader = GoogleGax._gapicApiClientHeader(packageVersion: "1.2.3")
    var wantURL = URLComponents()
    wantURL.scheme = "https"
    wantURL.host = "test-only.googleapis.com"
    wantURL.path = "/v1/projects/p/things/test-only-thing-id"
    wantURL.percentEncodedQueryItems = [
      URLQueryItem(name: "$alt", value: "json%3Benum-encoding%3Dint")
    ]
    let wantURLString = wantURL.url?.absoluteString

    let mockCredentials = MockCredentials([
      {
        return [
          ("authorization", "test-only-auth"),
          ("x-goog-auth", "test-only-auth2"),
        ]
      }
    ])
    let mock = MockHTTPClient { @Sendable (request, _) in
      #expect(request.method == .GET)
      #expect(request.url == wantURLString)
      #expect(request.headers[_HeaderNames.apiClient] == [clientHeader])
      #expect(request.headers["authorization"] == ["test-only-auth"])
      #expect(request.headers["x-goog-auth"] == ["test-only-auth2"])
      #expect(request.headers["content-type"] == [])
      #expect(request.body == nil)

      return HTTPClientResponse(
        version: .http2,
        status: .forbidden,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: errorResponseWithDetails))
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://test-only.googleapis.com",
      credentials: mockCredentials,
      clientHeader: .gapic(packageVersion: "1.2.3")
    )

    let path = "/v1/projects/p/things/test-only-thing-id"
    let query = [
      URLQueryItem(name: "$alt", value: "json;enum-encoding=int")
    ]
    var req = try await client.newRequest(path: path, query: query)
    req.setMethod(.GET)
    let e = await #expect(throws: GoogleGax.RequestError.self) {
      _ = try (await req.rpc(GoogleWKT.WKTEmpty.self)).get()
    }
    guard case .service(let serviceError) = e else {
      Issue.record("expected service error , got \(e)")
      return
    }
    #expect(serviceError.code == Code.permissionDenied, "\(serviceError)")
    #expect(serviceError.message.starts(with: "Telco Automation API"), "\(serviceError)")
    #expect(serviceError.details == wantDetails, "\(serviceError)")
  }

  @Test("verify the client when used as GAPICs do for Delete-like operations")
  func useAsGAPICDeleteWithTransportError() async throws {
    let clientHeader = GoogleGax._gapicApiClientHeader(packageVersion: "1.2.3")
    var wantURL = URLComponents()
    wantURL.scheme = "https"
    wantURL.host = "test-only.googleapis.com"
    wantURL.path = "/invalid/path"
    wantURL.percentEncodedQueryItems = [
      URLQueryItem(name: "$alt", value: "json%3Benum-encoding%3Dint")
    ]
    let wantURLString = wantURL.url?.absoluteString
    let responsePayload = "<!DOCTYPE html><html lang=en><title>Error 404</title></html>"

    let mockCredentials = MockCredentials([
      {
        return [
          ("authorization", "test-only-auth"),
          ("x-goog-auth", "test-only-auth2"),
        ]
      }
    ])
    let mock = MockHTTPClient { @Sendable (request, _) in
      #expect(request.method == .GET)
      #expect(request.url == wantURLString)
      #expect(request.headers[_HeaderNames.apiClient] == [clientHeader])
      #expect(request.headers["authorization"] == ["test-only-auth"])
      #expect(request.headers["x-goog-auth"] == ["test-only-auth2"])
      #expect(request.headers["content-type"] == [])
      #expect(request.body == nil)

      return HTTPClientResponse(
        version: .http2,
        status: .forbidden,
        headers: .init([
          ("Content-Type", "text/html; charset=UTF-8"),
          ("x-goog-test-only", "test-header"),
          ("X-Goog-Duplicate", "first"),
          ("x-goog-duplicate", "second"),
        ]),
        body: .bytes(.init(string: responsePayload))
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://test-only.googleapis.com",
      credentials: mockCredentials,
      clientHeader: .gapic(packageVersion: "1.2.3")
    )

    let path = "/invalid/path"
    let query = [
      URLQueryItem(name: "$alt", value: "json;enum-encoding=int")
    ]
    var req = try await client.newRequest(path: path, query: query)
    req.setMethod(.GET)
    let e = await #expect(throws: GoogleGax.RequestError.self) {
      _ = try (await req.rpc(GoogleWKT.WKTEmpty.self)).get()
    }
    guard case .http(let httpError) = e else {
      Issue.record("expected service error , got \(e)")
      return
    }
    #expect(httpError.statusCode == HTTPResponseStatus.forbidden.code)
    #expect(httpError.payload == Data(responsePayload.utf8))
    #expect(httpError.headers["x-goog-test-only"] == "test-header")
    #expect(httpError.headers["X-Goog-Test-Only"] == "test-header")
    #expect(httpError.headers["content-type"] == "text/html; charset=UTF-8")
    #expect(httpError.headers.values(for: "x-goog-duplicate") == ["first", "second"])
  }

  @Test func streamingBodyByteBuffer() async throws {
    let chunks = ["Hello, ", "world", "!"].map { str -> NIOCore.ByteBuffer in
      var buf = ByteBufferAllocator().buffer(capacity: str.utf8.count)
      buf.writeString(str)
      return buf
    }

    let stream = AsyncStream<NIOCore.ByteBuffer> { continuation in
      for chunk in chunks {
        continuation.yield(chunk)
      }
      continuation.finish()
    }

    let mock = MockHTTPClient { (request, timeout) in
      #expect(request.method == .POST)
      #expect(request.url == "http://localhost:8080/upload")
      let body = try #require(request.body)
      let collected = try await body.collect(upTo: 1024)
      #expect(String(buffer: collected) == "Hello, world!")

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    var request = try await client.newRequest(uri: "http://localhost:8080/upload")
    request.setMethod(.POST)
    request.setBody(stream: stream, ofContentType: "application/octet-stream", length: 13)

    let response = try await request.execute()
    #expect(response.status == .ok)
  }

  @Test func streamingBodyData() async throws {
    let chunks = ["Chunk1", "Chunk2"].map { Data($0.utf8) }

    let stream = AsyncStream<Data> { continuation in
      for chunk in chunks {
        continuation.yield(chunk)
      }
      continuation.finish()
    }

    let mock = MockHTTPClient { (request, timeout) in
      #expect(request.method == .PUT)
      #expect(request.url == "http://localhost:8080/upload")
      let body = try #require(request.body)
      let collected = try await body.collect(upTo: 1024)
      #expect(String(buffer: collected) == "Chunk1Chunk2")

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    var request = try await client.newRequest(uri: "http://localhost:8080/upload")
    request.setMethod(.PUT)
    request.setBody(stream: stream)

    let response = try await request.execute()
    #expect(response.status == .ok)
  }

  @Test(arguments: [
    // Credentials quota project used when neither client nor request options set quotaProject
    (clientQuota: nil as String?, requestQuota: nil as String?, expected: "cred-project"),
    // ClientOptions.quotaProject overrides credential header without duplication
    (clientQuota: "client-project", requestQuota: nil, expected: "client-project"),
    // RequestOptions.quotaProject overrides both ClientOptions.quotaProject and credential header
    (clientQuota: "client-project", requestQuota: "request-project", expected: "request-project"),
  ])
  func quotaProjectPrecedence(
    clientQuota: String?,
    requestQuota: String?,
    expected: String
  ) async throws {
    let credentials = MockCredentials([
      { [("Authorization", "Bearer token"), ("x-goog-user-project", "cred-project")] }
    ])
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "http://localhost:8080",
      credentials: credentials,
      quotaProject: clientQuota
    )
    var options = RequestOptions()
    options.quotaProject = requestQuota

    let request = try await client.newRequest(path: "/test", query: [], options: options)
    #expect(request.headers[_HeaderNames.userProject] == [expected])
  }

  @Test func hostHeaderDefaultEndpoint() async throws {
    let mock = MockHTTPClient { (request, _) in
      #expect(request.headers.first(name: "Host") == "secretmanager.googleapis.com")
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.googleapis.com",
      defaultEndpoint: "https://secretmanager.googleapis.com"
    )
    let request = try await client.newRequest(path: "/v1/projects/p/secrets", query: [])
    let response = try await request.execute()
    #expect(response.status == .ok)
  }

  @Test func hostHeaderPrivateEndpointOverride() async throws {
    let mock = MockHTTPClient { (request, _) in
      #expect(request.headers.first(name: "Host") == "secretmanager.googleapis.com")
      #expect(request.url == "https://private.googleapis.com/v1/projects/p/secrets")
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://private.googleapis.com",
      defaultEndpoint: "https://secretmanager.googleapis.com"
    )
    let request = try await client.newRequest(path: "/v1/projects/p/secrets", query: [])
    let response = try await request.execute()
    #expect(response.status == .ok)
  }

  @Test func hostHeaderRegionalEndpointOverride() async throws {
    let mock = MockHTTPClient { (request, _) in
      #expect(request.headers.first(name: "Host") == "secretmanager.us-central1.rep.googleapis.com")
      #expect(
        request.url == "https://secretmanager.us-central1.rep.googleapis.com/v1/projects/p/secrets")
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.us-central1.rep.googleapis.com",
      defaultEndpoint: "https://secretmanager.googleapis.com"
    )
    let request = try await client.newRequest(path: "/v1/projects/p/secrets", query: [])
    let response = try await request.execute()
    #expect(response.status == .ok)
  }

  @Test func hostHeaderLocationalEndpointOverride() async throws {
    let mock = MockHTTPClient { (request, _) in
      #expect(request.headers.first(name: "Host") == "us-central1-secretmanager.googleapis.com")
      #expect(
        request.url == "https://us-central1-secretmanager.googleapis.com/v1/projects/p/secrets")
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://us-central1-secretmanager.googleapis.com",
      defaultEndpoint: "https://secretmanager.googleapis.com"
    )
    let request = try await client.newRequest(path: "/v1/projects/p/secrets", query: [])
    let response = try await request.execute()
    #expect(response.status == .ok)
  }

  @Test("verify query parameters with semicolons are percent-encoded")
  func percentEncodedQuerySemicolon() async throws {
    let mock = MockHTTPClient { @Sendable (request, _) in
      #expect(
        request.url
          == "https://test-only.googleapis.com/v1/test?$alt=json%3Benum-encoding%3Dint&filter=a%3Db%3Bc%3Dd"
      )
      return HTTPClientResponse(
        version: .http2,
        status: .ok,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: "{}"))
      )
    }
    let client = try _HTTPClient(mock, endpoint: "https://test-only.googleapis.com")
    let query = [
      URLQueryItem(name: "$alt", value: "json;enum-encoding=int"),
      URLQueryItem(name: "filter", value: "a=b;c=d"),
    ]
    var req = try await client.newRequest(path: "/v1/test", query: query)
    req.setMethod(.GET)
    _ = try await req.rpc(GoogleWKT.WKTEmpty.self).get()
  }

  @Test func clientHeaderDefault() async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let client = try _HTTPClient(from: options, withDefaultEndpoint: endpoint)
    let request = try await client.newRequest(path: "/test", query: [])
    let header = request.headers[_HeaderNames.apiClient].first
    #expect(header != nil)
    #expect(header?.contains("gl-swift/") == true)
    #expect(header?.contains("gax/") == true)
    #expect(header?.contains("rest/") == true)
    #expect(header?.contains("grpc/") == false)
  }

  @Test func clientHeaderCustom() async throws {
    let endpoint = "http://localhost:1234"
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with { $0.credentials = credentials }
    let customHeader = _ApiClientHeader.gapic(packageVersion: "1.2.3")
    let client = try _HTTPClient(
      from: options, withDefaultEndpoint: endpoint, clientHeader: customHeader
    )
    let request = try await client.newRequest(path: "/test", query: [])
    let header = request.headers[_HeaderNames.apiClient].first
    #expect(header?.contains("gapic/1.2.3") == true)
    #expect(header?.contains("rest/") == true)
    #expect(header?.contains("gl-swift/") == true)
  }

  @Test func rpcRawSuccess() async throws {
    let rawPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let mock = MockHTTPClient { (request, timeout) in
      #expect(timeout == .seconds(5))
      #expect(request.method == .POST)
      #expect(request.headers["Content-Type"] == ["image/png"])
      let body = try #require(request.body)
      let collected = try await body.collect(upTo: 1024)
      #expect(Data(buffer: collected) == rawPayload)

      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        headers: .init([("content-type", "text/csv; charset=utf-8")]),
        body: .bytes(.init(string: "col1,col2\n1,2\n"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    var request = try await client.newRequest(
      path: "/v1/projects/my-project/locations/us-central1/endpoints/123:rawPredict",
      query: [URLQueryItem(name: "$alt", value: "json;enum-encoding=int")]
    )
    request.setMethod(.POST)
    request.setBody(data: rawPayload, ofContentType: "image/png")

    let result = try await request.rpcRaw(timeout: .seconds(5)).get()
    #expect(result.data == Data("col1,col2\n1,2\n".utf8))
    #expect(result.contentType == "text/csv; charset=utf-8")
  }

  @Test func rpcRawMissingContentType() async throws {
    let mock = MockHTTPClient { (request, timeout) in
      #expect(timeout == _HTTPClientRequest.defaultTimeout)
      #expect(request.headers["Content-Type"].isEmpty)
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: #"{"predictions": [1, 2, 3]}"#))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    var request = try await client.newRequest(path: "/v1/raw", query: [])
    request.setMethod(.POST)
    request.setBody(data: Data("raw".utf8), ofContentType: "")

    let result = try await request.rpcRaw().get()
    #expect(result.data == Data(#"{"predictions": [1, 2, 3]}"#.utf8))
    #expect(result.contentType == "")
  }

  @Test func rpcRawError() async throws {
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(
        version: .http1_1,
        status: .forbidden,
        headers: .init([("Content-Type", "application/json; charset=UTF-8")]),
        body: .bytes(.init(string: errorResponseWithDetails))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    let request = try await client.newRequest(path: "/v1/raw", query: [])
    let response = await request.rpcRaw(timeout: .seconds(1))
    guard case let .failure(.service(serviceError)) = response else {
      Issue.record("expected a service error response, got=\(response)")
      return
    }
    #expect(serviceError.code == Code.permissionDenied)
  }

  @Test func rpcRawNonJSONHTTPError() async throws {
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(
        version: .http1_1,
        status: .badGateway,
        headers: .init([("Content-Type", "text/html")]),
        body: .bytes(.init(string: "<html>502 Bad Gateway</html>"))
      )
    }

    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    let request = try await client.newRequest(path: "/v1/raw", query: [])
    let response = await request.rpcRaw(timeout: .seconds(1))
    guard case let .failure(.http(details)) = response else {
      Issue.record("expected an HTTP error response, got=\(response)")
      return
    }
    #expect(details.statusCode == 502)
    #expect(details.payload == Data("<html>502 Bad Gateway</html>".utf8))
  }

  @Test func universeDomainResolvesEndpointAndHostHeader() async throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
      $0.universeDomain = "my-custom-universe.com"
    }
    let client = try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://secretmanager.googleapis.com",
      environment: [:]
    )
    let request = try await client.newRequest(path: "/v1/projects/p/secrets", query: [])
    #expect(
      request.components.url?.absoluteString
        == "https://secretmanager.my-custom-universe.com/v1/projects/p/secrets"
    )
    #expect(request.headers["Host"] == ["secretmanager.my-custom-universe.com"])
  }

  @Test func universeDomainFromEnvironmentVariable() async throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
    }
    let client = try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://secretmanager.googleapis.com",
      environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env-universe.com"]
    )
    let request = try await client.newRequest(path: "/v1/projects/p/secrets", query: [])
    #expect(
      request.components.url?.absoluteString
        == "https://secretmanager.env-universe.com/v1/projects/p/secrets"
    )
    #expect(request.headers["Host"] == ["secretmanager.env-universe.com"])
  }

  @Test(arguments: ["", "   \t "])
  func emptyOrWhitespaceEnvironmentUniverseDomainFallsBackToDefault(emptyEnv: String) throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
    }
    let client = try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://example.googleapis.com",
      environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": emptyEnv]
    )
    #expect(client.endpoint.universeDomain == .default)
    #expect(client.endpoint.host == "example.googleapis.com")
  }

  @Test(arguments: [
    // Default endpoint.
    ("", nil as String?),
    ("   \t ", nil),
    // Custom endpoint override still rejects empty/whitespace `universeDomain`.
    ("", "https://custom.proxy.internal"),
    ("   ", "https://custom.proxy.internal"),
  ])
  func explicitEmptyOrWhitespaceUniverseDomainRejected(
    badUniverse: String,
    customEndpoint: String?
  ) throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
      $0.universeDomain = badUniverse
      $0.endpoint = customEndpoint
    }
    let error = #expect(throws: ClientError.self) {
      _ = try _HTTPClient(
        from: options,
        withDefaultEndpoint: "https://example.googleapis.com",
        environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env-universe.com"]
      )
    }
    guard case .invalidEndpoint = error else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: error))")
      return
    }
  }

  @Test func universeDomainMismatchThrowsErrorBeforeFetchingAuthHeaders() async throws {
    struct CustomUniverseCredentials: CredentialsProtocol {
      let domain: String
      func _universeDomain() async throws -> _UniverseDomain {
        _UniverseDomain(domain)
      }
      func headers() async throws -> AuthHeaders {
        Issue.record("headers() must not be called when universe domains mismatch")
        return [("authorization", "Bearer secret-token")]
      }
    }
    let mock = MockHTTPClient { (_, _) in
      Issue.record("HTTP request must not be sent when universe domains mismatch")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.my-universe.com",
      credentials: CustomUniverseCredentials(domain: "googleapis.com"),
      defaultEndpoint: "https://secretmanager.googleapis.com",
      universeDomain: "my-universe.com"
    )

    let error = await #expect(throws: RequestError.self) {
      _ = try await client.newRequest(path: "/v1/test", query: [])
    }
    guard case let .io(underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(String(describing: underlying).contains("my-universe.com"))
    #expect(String(describing: underlying).contains("googleapis.com"))
  }

  @Test func universeDomainMatchSucceeds() async throws {
    struct CustomUniverseCredentials: CredentialsProtocol {
      let domain: String
      func _universeDomain() async throws -> _UniverseDomain {
        _UniverseDomain(domain)
      }
      func headers() async throws -> AuthHeaders {
        [("authorization", "Bearer valid-universe-token")]
      }
    }
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }

    let client = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.my-universe.com",
      credentials: CustomUniverseCredentials(domain: "my-universe.com"),
      defaultEndpoint: "https://secretmanager.googleapis.com",
      universeDomain: "my-universe.com"
    )

    let request = try await client.newRequest(path: "/v1/test", query: [])
    #expect(request.headers["authorization"] == ["Bearer valid-universe-token"])
    #expect(request.headers["Host"] == ["secretmanager.my-universe.com"])
  }

  @Test func universeDomainMismatchIsNotRetriedByRetryLoop() async throws {
    struct CustomUniverseCredentials: CredentialsProtocol {
      let domain: String
      func _universeDomain() async throws -> _UniverseDomain {
        _UniverseDomain(domain)
      }
      func headers() async throws -> AuthHeaders {
        [("authorization", "Bearer secret-token")]
      }
    }
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.my-universe.com",
      credentials: CustomUniverseCredentials(domain: "googleapis.com"),
      defaultEndpoint: "https://secretmanager.googleapis.com",
      universeDomain: "my-universe.com"
    )
    let retryLoop = _RetryLoop(
      options: RequestOptions(),
      withDefault: ClientOptions().with { $0.retryThrottler = CircuitBreaker() },
      idempotent: true
    )
    var attempts = 0
    let error = await #expect(throws: RequestError.self) {
      try await retryLoop.run(
        inner: { _ in
          attempts += 1
          _ = try await client.newRequest(path: "/v1/test", query: [])
        },
        sleep: { _ in
          Issue.record("RetryLoop must not sleep or retry on universe domain mismatch")
        }
      )
    }
    #expect(attempts == 1)
    guard case .io(let underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(underlying is CredentialsError)
  }

  @Test func transientCredentialsUniverseDomainErrorRetriedByRetryLoop() async throws {
    final class FlakyUniverseCredentials: CredentialsProtocol, Sendable {
      private let callCount = Mutex(0)

      func _universeDomain() async throws -> _UniverseDomain {
        let current = callCount.withLock { count -> Int in
          count += 1
          return count
        }
        if current == 1 {
          throw try await makeTransientCredentialsError()
        }
        return .default
      }

      func headers() async throws -> AuthHeaders {
        [("authorization", "Bearer recovered-token")]
      }
    }

    let httpCalls = Mutex(0)
    let mock = MockHTTPClient { (request, _) in
      httpCalls.withLock { $0 += 1 }
      #expect(request.headers.first(name: "authorization") == "Bearer recovered-token")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: FlakyUniverseCredentials()
    )
    let retryLoop = _RetryLoop(
      options: RequestOptions(),
      withDefault: ClientOptions().with { $0.retryThrottler = CircuitBreaker() },
      idempotent: true
    )
    var attempts = 0
    var sleepCalls = 0
    try await retryLoop.run(
      inner: { _ in
        attempts += 1
        let request = try await client.newRequest(path: "/v1/test", query: [])
        _ = try await request.execute()
      },
      sleep: { _ in
        sleepCalls += 1
      }
    )
    #expect(attempts == 2)
    #expect(sleepCalls == 1)
    #expect(httpCalls.withLock { $0 } == 1)
  }

  @Test func cancellationErrorFromCredentialsIsRethrownDirectly() async throws {
    struct CancellingUniverseCredentials: CredentialsProtocol {
      func _universeDomain() async throws -> _UniverseDomain {
        throw CancellationError()
      }
      func headers() async throws -> AuthHeaders {
        [("authorization", "Bearer secret-token")]
      }
    }
    struct CancellingHeaderCredentials: CredentialsProtocol {
      func _universeDomain() async throws -> _UniverseDomain {
        .default
      }
      func headers() async throws -> AuthHeaders {
        throw CancellationError()
      }
    }
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }

    let clientUniverseCancel = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.googleapis.com",
      credentials: CancellingUniverseCredentials()
    )
    await #expect(throws: CancellationError.self) {
      _ = try await clientUniverseCancel.newRequest(path: "/v1/test", query: [])
    }

    let clientHeaderCancel = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.googleapis.com",
      credentials: CancellingHeaderCredentials()
    )
    await #expect(throws: CancellationError.self) {
      _ = try await clientHeaderCancel.newRequest(path: "/v1/test", query: [])
    }
  }

  @Test func invalidUniverseDomainThrowsInvalidEndpoint() throws {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
      $0.universeDomain = "invalid/domain"
    }
    let error = #expect(throws: ClientError.self) {
      _ = try _HTTPClient(
        from: options,
        withDefaultEndpoint: "https://secretmanager.googleapis.com",
        environment: [:]
      )
    }
    guard case .invalidEndpoint(let msg) = error else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: error))")
      return
    }
    #expect(msg == "secretmanager.invalid/domain")
  }

  @Test func credentialsHeadersErrorWrappedInIOAndNotRetriedByRetryLoop() async throws {
    struct FailingHeaderCredentials: CredentialsProtocol {
      func _universeDomain() async throws -> _UniverseDomain {
        .default
      }
      func headers() async throws -> AuthHeaders {
        throw CredentialsError.cannotFetchToken(
          message: "source credentials universe mismatch",
          underlyingError: CredentialsError.parseError("universe domain mismatch")
        )
      }
    }
    let mock = MockHTTPClient { (_, _) in
      Issue.record("HTTP request must not be sent when credentials.headers() fails")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://secretmanager.googleapis.com",
      credentials: FailingHeaderCredentials()
    )
    let retryLoop = _RetryLoop(
      options: RequestOptions(),
      withDefault: ClientOptions().with { $0.retryThrottler = CircuitBreaker() },
      idempotent: true
    )
    var attempts = 0
    let error = await #expect(throws: RequestError.self) {
      try await retryLoop.run(
        inner: { _ in
          attempts += 1
          _ = try await client.newRequest(path: "/v1/test", query: [])
        },
        sleep: { _ in
          Issue.record("RetryLoop must not sleep or retry on CredentialsError from headers()")
        }
      )
    }
    #expect(attempts == 1)
    guard case .io(let underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(underlying is CredentialsError)
  }

  @Test func transientCredentialsHeadersErrorRetriedByRetryLoop() async throws {
    final class FlakyHeaderCredentials: CredentialsProtocol, Sendable {
      private let callCount = Mutex(0)

      func _universeDomain() async throws -> _UniverseDomain {
        .default
      }

      func headers() async throws -> AuthHeaders {
        let current = callCount.withLock { count -> Int in
          count += 1
          return count
        }
        if current == 1 {
          throw try await makeTransientCredentialsError()
        }
        return [("authorization", "Bearer recovered-token")]
      }
    }

    let httpCalls = Mutex(0)
    let mock = MockHTTPClient { (request, _) in
      httpCalls.withLock { $0 += 1 }
      #expect(request.headers.first(name: "authorization") == "Bearer recovered-token")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: FlakyHeaderCredentials()
    )
    let retryLoop = _RetryLoop(
      options: RequestOptions(),
      withDefault: ClientOptions().with { $0.retryThrottler = CircuitBreaker() },
      idempotent: true
    )
    var attempts = 0
    var sleepCalls = 0
    try await retryLoop.run(
      inner: { _ in
        attempts += 1
        let request = try await client.newRequest(path: "/v1/test", query: [])
        _ = try await request.execute()
      },
      sleep: { _ in
        sleepCalls += 1
      }
    )
    #expect(attempts == 2)
    #expect(sleepCalls == 1)
    #expect(httpCalls.withLock { $0 } == 1)
  }

  @Test func referenceSemantics() throws {
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(mock, endpoint: "http://localhost:8080")
    let alias = client
    #expect(client === alias)
  }

  @Test func customHTTPClientIsApplied() async throws {
    let credentials = try Credentials(configuration: .anonymous)
    let mock = MockHTTPClient { request, _ in
      #expect(request.url == "https://secretmanager.googleapis.com/v1/test")
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        headers: .init([("Content-Type", "application/json")]),
        body: .bytes(.init(string: #"{"name":"from-custom","value":"ok"}"#))
      )
    }
    let options = ClientOptions().with {
      $0.credentials = credentials
      $0._httpClient = mock
    }
    let client = try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://secretmanager.googleapis.com"
    )
    let req = try await client.newRequest(path: "/v1/test", query: [])
    let got = try await req.rpc(ResponseType.self).get()
    #expect(got == ResponseType(name: "from-custom", value: "ok"))
  }

  @Test(arguments: [
    "http://example.googleapis.com/upload?upload_id=1",
    "https://example.other-universe.com/upload?upload_id=1",
    "https://evil.example.com/upload?upload_id=1",
    "/upload?upload_id=1",
  ])
  func newRequestURIFailsBeforeFetchingCredentials(badURI: String) async throws {
    struct GuardedCredentials: CredentialsProtocol {
      func _universeDomain() async throws -> _UniverseDomain {
        Issue.record("_universeDomain() must not be called when URI validation fails")
        return .default
      }
      func headers() async throws -> AuthHeaders {
        Issue.record("headers() must not be called when URI validation fails")
        return [("authorization", "Bearer secret-token")]
      }
    }
    let mock = MockHTTPClient { (_, _) in
      Issue.record("HTTP request must not be sent when URI validation fails")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: GuardedCredentials(),
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: "googleapis.com"
    )
    let error = await #expect(throws: RequestError.self) {
      _ = try await client.newRequest(uri: badURI)
    }
    guard case .badURL(let rejected) = error else {
      Issue.record("Expected RequestError.badURL, got \(String(describing: error))")
      return
    }
    #expect(rejected == badURI)
  }

  @Test(arguments: [
    (
      endpoint: "https://example.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    (
      endpoint: "https://private.my-universe.com",
      universeDomain: "my-universe.com",
      uri: "https://example.my-universe.com/upload/v1/items?upload_id=2",
      wantURL: "https://private.my-universe.com/upload/v1/items?upload_id=2",
      wantHost: "example.my-universe.com"
    ),
  ])
  func newRequestURIResolvesRegionalHostAndVPCSCRouting(
    endpoint: String,
    universeDomain: String,
    uri: String,
    wantURL: String,
    wantHost: String
  ) async throws {
    let mock = MockHTTPClient { (_, _) in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: endpoint,
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: universeDomain
    )
    let req = try await client.newRequest(uri: uri)
    #expect(req.components.url?.absoluteString == wantURL)
    #expect(req.headers["Host"] == [wantHost])
  }

  @Test func newRequestURIWithValidURIButMismatchedCredentialsUniverseFailsBeforeHeaders()
    async throws
  {
    struct MismatchedCredentials: CredentialsProtocol {
      func _universeDomain() async throws -> _UniverseDomain {
        _UniverseDomain("other-universe.com")
      }
      func headers() async throws -> AuthHeaders {
        Issue.record("headers() must not be called when credential universe mismatches")
        return [("authorization", "Bearer secret-token")]
      }
    }
    let mock = MockHTTPClient { (_, _) in
      Issue.record("HTTP request must not be sent when credential universe mismatches")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.my-universe.com",
      credentials: MismatchedCredentials(),
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: "my-universe.com"
    )
    let error = await #expect(throws: RequestError.self) {
      _ = try await client.newRequest(
        uri: "https://example.my-universe.com/upload/v1/items?upload_id=1"
      )
    }
    guard case .io(let underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(underlying is CredentialsError)
  }

  @Test func defaultCredentialsIgnoreUniverseDomainEnvAndEnforceLegacyFileMismatch() async throws {
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      "legacy-gdu-adc-\(UUID().uuidString).json"
    )
    defer { try? FileManager.default.removeItem(at: tempFile) }
    // Legacy GDU credential JSON omitting `"universe_domain"` must default to `"googleapis.com"`,
    // even when `GOOGLE_CLOUD_UNIVERSE_DOMAIN` configures the client for a different universe.
    try Data(
      """
      {
        "type": "authorized_user",
        "client_id": "id",
        "client_secret": "secret",
        "refresh_token": "refresh"
      }
      """.utf8
    ).write(to: tempFile)

    let mock = MockHTTPClient { (_, _) in
      Issue.record("Transport must not execute HTTP request when universe domains mismatch")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let options = ClientOptions().with {
      $0._httpClient = mock
    }
    let client = try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://example.googleapis.com",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_UNIVERSE_DOMAIN": "apis-tpclp.goog",
      ]
    )
    #expect(client.endpoint.universeDomain.rawValue == "apis-tpclp.goog")
    #expect(client.endpoint.host == "example.apis-tpclp.goog")

    let error = await #expect(throws: RequestError.self) {
      _ = try await client.newRequest(path: "/v1/test", query: [])
    }
    guard case let .io(underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(underlying is CredentialsError)
    #expect(String(describing: underlying).contains("apis-tpclp.goog"))
    #expect(String(describing: underlying).contains("googleapis.com"))
  }

  @Test func ipv6EndpointRequestConstructionAndValidation() async throws {
    let capturedURL = Mutex<String?>(nil)
    let capturedHost = Mutex<String?>(nil)
    let mock = MockHTTPClient { (request, _) in
      capturedURL.withLock { $0 = request.url }
      capturedHost.withLock { $0 = request.headers.first(name: "Host") }
      return HTTPClientResponse(
        version: .http1_1,
        status: .ok,
        body: .bytes(.init(string: "{}"))
      )
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "http://[::1]:8080",
      defaultEndpoint: "https://example.googleapis.com"
    )
    #expect(client.endpoint.host == "::1")
    #expect(client.endpoint.port == 8080)
    #expect(client.endpoint.authority == "[::1]:8080")

    let pathRequest = try await client.newRequest(
      path: "/v1/items",
      query: [URLQueryItem(name: "pageSize", value: "10")]
    )
    let pathResponse = try await pathRequest.execute()
    #expect(pathResponse.status == .ok)
    #expect(capturedURL.withLock { $0 } == "http://[::1]:8080/v1/items?pageSize=10")
    #expect(capturedHost.withLock { $0 } == "[::1]:8080")

    let uriRequest = try await client.newRequest(uri: "http://[::1]:8080/upload?id=1")
    let uriResponse = try await uriRequest.execute()
    #expect(uriResponse.status == .ok)
    #expect(capturedURL.withLock { $0 } == "http://[::1]:8080/upload?id=1")
    #expect(capturedHost.withLock { $0 } == "[::1]:8080")

    for invalid in [
      "https://[private.googleapis.com]",
      "https://[]",
      "[::1]:8080",
      "http://[fe80::1%25eth0]:8080",
    ] {
      let options = try ClientOptions().with {
        $0.credentials = try Credentials(configuration: .anonymous)
        $0.endpoint = invalid
      }
      #expect(throws: ClientError.self) {
        _ = try _HTTPClient(
          from: options,
          withDefaultEndpoint: "https://example.googleapis.com",
          environment: [:]
        )
      }
    }
  }

  private func makeBasePathProxyClient() throws -> _HTTPClient {
    let credentials = try Credentials(configuration: .anonymous)
    let options = ClientOptions().with {
      $0.credentials = credentials
      $0.endpoint = "https://proxy.example.com:8443/prefix/"
    }
    return try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://example.googleapis.com",
      environment: [:]
    )
  }

  @Test(arguments: [
    // Leading slash with query parameters.
    (
      path: "/v1/projects/p/items",
      query: [URLQueryItem(name: "$alt", value: "json")],
      wantURL: "https://proxy.example.com:8443/prefix/v1/projects/p/items?$alt=json"
    ),
    // Relative path without leading slash.
    (
      path: "v1/items",
      query: [],
      wantURL: "https://proxy.example.com:8443/prefix/v1/items"
    ),
  ])
  func customEndpointBasePathPrefixWithPath(
    path: String,
    query: [URLQueryItem],
    wantURL: String
  ) async throws {
    let client = try makeBasePathProxyClient()
    let request = try await client.newRequest(path: path, query: query)
    #expect(request.components.url?.absoluteString == wantURL)
    #expect(request.headers["Host"] == ["proxy.example.com:8443"])
  }

  @Test func customEndpointBasePathPrefixWithPercentEncodedPath() async throws {
    let client = try makeBasePathProxyClient()
    let request = try await client.newRequest(
      percentEncodedPath: "/v1/folder%2Ffile",
      query: []
    )
    #expect(
      request.components.url?.absoluteString
        == "https://proxy.example.com:8443/prefix/v1/folder%2Ffile"
    )
  }

  @Test func customEndpointBasePathPrefixAcceptsMatchingSessionURI() async throws {
    let client = try makeBasePathProxyClient()
    let request = try await client.newRequest(
      uri: "https://proxy.example.com:8443/prefix/upload?upload_id=1"
    )
    #expect(
      request.components.url?.absoluteString
        == "https://proxy.example.com:8443/prefix/upload?upload_id=1"
    )
    #expect(request.headers["Host"] == ["proxy.example.com:8443"])
  }

  @Test func customEndpointBasePathPrefixRejectsEscapedSessionURI() async throws {
    let client = try makeBasePathProxyClient()
    await #expect(throws: RequestError.self) {
      _ = try await client.newRequest(
        uri: "https://proxy.example.com:8443/other/upload?upload_id=1"
      )
    }
  }

  @Test func authHeadersEntityTagCacheHitAndRefresh() async throws {
    final class SpyCacheableCredentials: CredentialsProtocol, Sendable {
      struct State {
        var currentTag: CachedAuthTag
        var currentHeaders: AuthHeaders
        var receivedTags: [CachedAuthTag?] = []
        var notModifiedCount = 0
        var newCount = 0
      }

      let state: Mutex<State>

      init(tag: CachedAuthTag, headers: AuthHeaders) {
        self.state = Mutex(State(currentTag: tag, currentHeaders: headers))
      }

      func rotate(tag: CachedAuthTag, headers: AuthHeaders) {
        self.state.withLock {
          $0.currentTag = tag
          $0.currentHeaders = headers
        }
      }

      func headers() async throws -> AuthHeaders {
        Issue.record("HTTPClient should call cachedHeaders(ifNoneMatch:), not headers()")
        return []
      }

      func cachedHeaders(ifNoneMatch tag: CachedAuthTag?) async throws -> CachedAuthHeadersResult {
        self.state.withLock { state in
          state.receivedTags.append(tag)
          if let tag, tag == state.currentTag {
            state.notModifiedCount += 1
            return .notModified
          }
          state.newCount += 1
          return .new(tag: state.currentTag, headers: state.currentHeaders)
        }
      }
    }

    let tag1 = CachedAuthTag.mock(1)
    let tag2 = CachedAuthTag.mock(2)
    let spy = SpyCacheableCredentials(
      tag: tag1,
      headers: [
        ("Authorization", "Bearer token-1"),
        ("x-goog-user-project", "cred-quota-project"),
        ("x-custom-auth", "auth-secret"),
      ]
    )
    let mock = MockHTTPClient { _, _ in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: spy,
      defaultEndpoint: "https://example.googleapis.com"
    )

    // 1. Initial call passes nil tag and populates cached NIOHTTP1.HTTPHeaders.
    let req1 = try await client.newRequest(path: "/v1/items", query: [])
    #expect(req1.headers["Authorization"] == ["Bearer token-1"])
    #expect(req1.headers["x-goog-user-project"] == ["cred-quota-project"])
    #expect(req1.headers["x-custom-auth"] == ["auth-secret"])
    #expect(req1.headers["Host"] == ["example.googleapis.com"])
    #expect(req1.headers["x-goog-api-client"] == [client.clientHeader.build()])

    // 2. Second call passes tag1 and reuses cached headers on .notModified.
    let req2 = try await client.newRequest(path: "/v1/items", query: [])
    #expect(req2.headers["Authorization"] == ["Bearer token-1"])
    #expect(req2.headers["x-goog-user-project"] == ["cred-quota-project"])

    // 3. Per-request overrides (custom headers, quotaProject, hostHeader) on cache hit
    //    must not mutate cached baseHeaders and must still sanitize auth headers.
    let overrideOptions = RequestOptions().with {
      $0.quotaProject = "request-quota-project"
      $0.headers["x-custom-auth"] = "spoofed-auth"
      $0.headers["authorization"] = "Bearer spoofed"
      $0.headers["x-legitimate"] = "ok"
    }
    let req3 = try await client.newRequest(
      uri: "https://example.us-central1.rep.googleapis.com/upload/v1/items?id=1",
      options: overrideOptions
    )
    #expect(req3.headers["Authorization"] == ["Bearer token-1"])
    #expect(req3.headers["x-custom-auth"] == ["auth-secret"])
    #expect(req3.headers["x-legitimate"] == ["ok"])
    #expect(req3.headers["x-goog-user-project"] == ["request-quota-project"])
    #expect(req3.headers["Host"] == ["example.us-central1.rep.googleapis.com"])

    // 4. Subsequent default request still observes unmodified cached baseHeaders.
    let req4 = try await client.newRequest(path: "/v1/items", query: [])
    #expect(req4.headers["x-goog-user-project"] == ["cred-quota-project"])
    #expect(req4.headers["Host"] == ["example.googleapis.com"])
    #expect(req4.headers["x-legitimate"].isEmpty)

    // 5. Token rotation advances EntityTag and refreshes cached headers.
    spy.rotate(
      tag: tag2,
      headers: [
        ("Authorization", "Bearer token-2"),
        ("x-goog-user-project", "cred-quota-project-2"),
      ]
    )
    let req5 = try await client.newRequest(path: "/v1/items", query: [])
    #expect(req5.headers["Authorization"] == ["Bearer token-2"])
    #expect(req5.headers["x-goog-user-project"] == ["cred-quota-project-2"])
    #expect(req5.headers["x-custom-auth"].isEmpty)

    // 6. Next call passes tag2 and hits .notModified again.
    let req6 = try await client.newRequest(path: "/v1/items", query: [])
    #expect(req6.headers["Authorization"] == ["Bearer token-2"])

    let snapshot = spy.state.withLock { $0 }
    #expect(snapshot.receivedTags == [nil, tag1, tag1, tag1, tag1, tag2])
    #expect(snapshot.newCount == 2)
    #expect(snapshot.notModifiedCount == 4)
  }

  @Test func authHeadersCacheDoesNotReturnStaleHeadersOnTransientErrorAndRecovers() async throws {
    final class FlakyRotatingCredentials: CredentialsProtocol, Sendable {
      let step = Mutex(0)
      let tag1 = CachedAuthTag.mock(1)
      let tag2 = CachedAuthTag.mock(2)

      func headers() async throws -> AuthHeaders {
        Issue.record("Expected cachedHeaders(ifNoneMatch:)")
        return []
      }

      func cachedHeaders(ifNoneMatch tag: CachedAuthTag?) async throws -> CachedAuthHeadersResult {
        let current = self.step.withLock { count -> Int in
          count += 1
          return count
        }
        switch current {
        case 1:
          return .new(tag: tag1, headers: [("Authorization", "Bearer token-1")])
        case 2:
          throw try await makeTransientCredentialsError()
        default:
          #expect(tag == tag1)
          return .new(tag: tag2, headers: [("Authorization", "Bearer token-2")])
        }
      }
    }

    let mock = MockHTTPClient { _, _ in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: FlakyRotatingCredentials()
    )

    let first = try await client.newRequest(path: "/v1/items", query: [])
    #expect(first.headers["Authorization"] == ["Bearer token-1"])

    await #expect(throws: RequestError.self) {
      _ = try await client.newRequest(path: "/v1/items", query: [])
    }

    let recovered = try await client.newRequest(path: "/v1/items", query: [])
    #expect(recovered.headers["Authorization"] == ["Bearer token-2"])
  }

  @Test func unexpectedNotModifiedOnEmptyCacheIsPermanentError() async throws {
    struct BrokenCacheCredentials: CredentialsProtocol {
      func headers() async throws -> AuthHeaders { [] }
      func cachedHeaders(ifNoneMatch tag: CachedAuthTag?) async throws -> CachedAuthHeadersResult {
        .notModified
      }
    }

    let mock = MockHTTPClient { _, _ in
      Issue.record("HTTP request must not be sent")
      return HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: BrokenCacheCredentials()
    )
    let retryLoop = _RetryLoop(
      options: RequestOptions(),
      withDefault: ClientOptions().with { $0.retryThrottler = CircuitBreaker() },
      idempotent: true
    )
    var attempts = 0
    let error = await #expect(throws: RequestError.self) {
      try await retryLoop.run(
        inner: { _ in
          attempts += 1
          _ = try await client.newRequest(path: "/v1/items", query: [])
        },
        sleep: { _ in
          Issue.record("Unexpected .notModified must not be retried")
        }
      )
    }
    #expect(attempts == 1)
    #expect(error?._isPermanentIOError == true)
  }

  @Test func realGoogleAuthCredentialsRotateThroughHTTPClientCache() async throws {
    final class RotatingProvider: AccessTokenProvider, Sendable {
      let tokens: Mutex<[AccessToken]>
      init(_ tokens: [AccessToken]) {
        self.tokens = Mutex(tokens)
      }
      func accessToken() async throws -> AccessToken {
        self.tokens.withLock { $0.removeFirst() }
      }
    }

    let provider = RotatingProvider([
      AccessToken(token: "real-token-1"),
      AccessToken(token: "real-token-1"),
      AccessToken(token: "real-token-2"),
    ])
    let credentials = try Credentials(
      configuration: .accessToken(AccessTokenConfig(provider: provider))
    )
    let mock = MockHTTPClient { _, _ in
      HTTPClientResponse(version: .http1_1, status: .ok)
    }
    let client = try _HTTPClient(
      mock,
      endpoint: "https://example.googleapis.com",
      credentials: credentials
    )

    let req1 = try await client.newRequest(path: "/v1/items", query: [])
    let req2 = try await client.newRequest(path: "/v1/items", query: [])
    let req3 = try await client.newRequest(path: "/v1/items", query: [])
    #expect(req1.headers["Authorization"] == ["Bearer real-token-1"])
    #expect(req2.headers["Authorization"] == ["Bearer real-token-1"])
    #expect(req3.headers["Authorization"] == ["Bearer real-token-2"])
  }

  /// A test response type.
  struct ResponseType: Codable, Equatable, Sendable {
    public let name: String
    public let value: String
  }
}

fileprivate let errorResponseWithDetails = """
  {
    "error": {
      "code": 403,
      "message": "Telco Automation API has not been used in project test-only-project before or it is disabled. Enable it by visiting https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project then retry. If you enabled this API recently, wait a few minutes for the action to propagate to our systems and retry.",
      "status": "PERMISSION_DENIED",
      "details": [
        {
          "@type": "type.googleapis.com/google.rpc.ErrorInfo",
          "reason": "SERVICE_DISABLED",
          "domain": "googleapis.com",
          "metadata": {
            "activationUrl": "https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project",
            "service": "telcoautomation.googleapis.com",
            "consumer": "projects/test-only-project",
            "containerInfo": "test-only-project",
            "serviceTitle": "Telco Automation API"
          }
        },
        {
          "@type": "type.googleapis.com/google.rpc.LocalizedMessage",
          "locale": "en-US",
          "message": "Telco Automation API has not been used in project test-only-project before or it is disabled. Enable it by visiting https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project then retry. If you enabled this API recently, wait a few minutes for the action to propagate to our systems and retry."
        },
        {
          "@type": "type.googleapis.com/google.rpc.Help",
          "links": [
            {
              "description": "Google developers console API activation",
              "url": "https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project"
            }
          ]
        }
      ]
    }
  }
  """

fileprivate let wantDetails: [StatusDetail] = [
  .errorInfo(
    ErrorInfo().with {
      $0.reason = "SERVICE_DISABLED"
      $0.domain = "googleapis.com"
      $0.metadata = [
        "activationUrl":
          "https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project",
        "service": "telcoautomation.googleapis.com",
        "consumer": "projects/test-only-project",
        "containerInfo": "test-only-project",
        "serviceTitle": "Telco Automation API",
      ]
    }),
  .localizedMessage(
    LocalizedMessage().with {
      $0.locale = "en-US"
      $0.message =
        "Telco Automation API has not been used in project test-only-project before or it is disabled. Enable it by visiting https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project then retry. If you enabled this API recently, wait a few minutes for the action to propagate to our systems and retry."
    }),
  .help(
    Help().with {
      $0.links = [
        Help.Link().with {
          $0.description = "Google developers console API activation"
          $0.url =
            "https://console.developers.google.com/apis/api/telcoautomation.googleapis.com/overview?project=test-only-project"
        }
      ]
    }),
]
