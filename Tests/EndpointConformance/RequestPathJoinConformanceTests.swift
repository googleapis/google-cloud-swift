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
  /// A single test case from `request_path_join_tests.json`
  /// (`RequestPathJoinTest` in `tests.proto`).
  struct RequestPathJoinCase: Decodable, Sendable, CustomTestStringConvertible {
    /// Stable conformance test vector identifier (for example, `"PATH-001"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["PATH-01"]`).
    let ruleIds: [String]
    /// Endpoint override string carrying the proxy or custom base path prefix.
    let endpointOverride: String
    /// Unencoded request path passed to `newRequest(path:query:)` (mutually exclusive with
    /// `percentEncodedPath`).
    let rawPath: String?
    /// Pre-encoded request path passed to `newRequest(percentEncodedPath:query:)` (mutually
    /// exclusive with `rawPath`).
    let percentEncodedPath: String?
    /// Expected full outbound URL string after joining the endpoint base path and request path.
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
