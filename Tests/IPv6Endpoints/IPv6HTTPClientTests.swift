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

@Suite struct IPv6HTTPClientTests {
  private struct ResponseType: Codable, Equatable, Sendable {
    let name: String
    let value: String
  }

  @Test(.enabled(if: CaptureServer.supportsIPv6Loopback))
  func ipv6LoopbackExecution() async throws {
    try await CaptureServer.withServer(
      host: "::1",
      handler: { _ in .json(#"{"name": "ipv6", "value": "ok"}"#) }
    ) { server in
      let options = try ClientOptions().with {
        $0.endpoint = server.endpoint
        $0.universeDomain = Credentials.defaultUniverseDomain
        $0.credentials = try Credentials(configuration: .anonymous)
      }
      let client = try _HTTPClient(
        from: options,
        withDefaultEndpoint: "https://example.googleapis.com"
      )
      #expect(server.endpoint == "http://[::1]:\(server.port)")

      let pathRequest = try await client.newRequest(path: "/v1/items", query: [])
      let pathResult = try await pathRequest.rpc(ResponseType.self, timeout: .seconds(10))
      #expect(try pathResult.get() == ResponseType(name: "ipv6", value: "ok"))

      let uriRequest = try await client.newRequest(uri: server.url("/upload?id=1"))
      let uriResult = try await uriRequest.rpc(ResponseType.self, timeout: .seconds(10))
      #expect(try uriResult.get() == ResponseType(name: "ipv6", value: "ok"))

      let recorded = server.requests
      #expect(recorded.count == 2)
      #expect(recorded[0].uri == "/v1/items")
      #expect(recorded[0].headers["Host"] == ["[::1]"])
      #expect(recorded[1].uri == "/upload?id=1")
      #expect(recorded[1].headers["Host"] == ["[::1]"])
    }
  }
}
