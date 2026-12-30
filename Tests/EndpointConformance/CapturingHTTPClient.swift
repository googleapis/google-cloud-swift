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
import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
import NIOHTTP1
import Synchronization
import Testing

/// Offline `_HTTPClientProtocol` stub that records the outbound request URL and `Host` headers
/// without opening sockets or performing network I/O.
final class CapturingHTTPClient: _HTTPClientProtocol, Sendable {
  struct CapturedRequest: Sendable {
    let url: String
    let hostHeaders: [String]
  }

  private let captured = Mutex<CapturedRequest?>(nil)

  var lastRequest: CapturedRequest? {
    captured.withLock { $0 }
  }

  @concurrent
  func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
    let record = CapturedRequest(
      url: request.url,
      hostHeaders: request.headers["Host"]
    )
    captured.withLock { $0 = record }
    return HTTPClientResponse(version: .http1_1, status: .ok)
  }

  static func captureBaseRequest(for endpoint: _ResolvedEndpoint) async throws -> CapturedRequest {
    let mock = CapturingHTTPClient()
    let client = try _HTTPClient(
      mock,
      endpoint: endpoint,
      credentials: try Credentials(configuration: .anonymous)
    )
    let request = try await client.newRequest(path: "", query: [])
    _ = try await request.execute()
    return try #require(mock.lastRequest)
  }
}
