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

import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
import Testing

@Suite struct RequestPathJoinConformanceTests {
  struct RequestPathJoinCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let description: String
    let ruleIds: [String]
    let endpointOverride: String
    let rawPath: String?
    let percentEncodedPath: String?
    let expectedUrl: String

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let requestPathJoinTests: [RequestPathJoinCase]
  }

  private static func loadCases() -> [RequestPathJoinCase] {
    ConformanceFixture.load("request_path_join_tests", as: FixtureFile.self).requestPathJoinTests
  }

  @Test(arguments: loadCases())
  func requestPathJoining(_ tc: RequestPathJoinCase) async throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(endpoint: tc.endpointOverride)
    let mock = CapturingHTTPClient()
    let client = try _HTTPClient(
      mock,
      endpoint: resolved,
      credentials: try Credentials(configuration: .anonymous)
    )

    let request: _HTTPClientRequest
    if let rawPath = tc.rawPath {
      request = try await client.newRequest(path: rawPath, query: [])
    } else if let encodedPath = tc.percentEncodedPath {
      request = try await client.newRequest(percentEncodedPath: encodedPath, query: [])
    } else {
      Issue.record("RequestPathJoinCase \(tc.id) has neither rawPath nor percentEncodedPath")
      return
    }
    _ = try await request.execute()

    let captured = try #require(mock.lastRequest)
    #expect(captured.url == tc.expectedUrl)
  }
}
