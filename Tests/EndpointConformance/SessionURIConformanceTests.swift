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
@_spi(GoogleCloudInternal) import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
import Testing

@Suite struct SessionURIConformanceTests {
  struct SessionURICase: Decodable, Sendable, CustomTestStringConvertible {
    struct ExpectedRequest: Decodable, Sendable {
      let scheme: String
      let dialHost: String
      let dialPort: Int
      let percentEncodedPath: String
      let percentEncodedQuery: String
      let hostHeader: String
    }

    let id: String
    let description: String
    let ruleIds: [String]
    let sharedGatewayPolicy: String?
    let serviceTemplate: String?
    let fixedDefault: String?
    let universeDomain: String
    let endpointOverride: String?
    let sessionUri: String
    let expectedRequest: ExpectedRequest?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let sessionUriTests: [SessionURICase]
  }

  private static func loadCases() -> [SessionURICase] {
    let tests = ConformanceFixture.load("session_uri_tests", as: FixtureFile.self).sessionUriTests
    return tests.filter { tc in
      tc.sharedGatewayPolicy == nil
        || tc.sharedGatewayPolicy == ConformanceFixture.sharedGatewayPolicy
    }
  }

  @Test(arguments: loadCases())
  func sessionURIValidation(_ tc: SessionURICase) async throws {
    let defaultEndpoint: _ServiceEndpoint
    if let svc = tc.serviceTemplate {
      defaultEndpoint = .service(svc)
    } else if let fixed = tc.fixedDefault {
      defaultEndpoint = try _ServiceEndpoint.parseLegacy(fixed)
    } else {
      Issue.record("SessionURICase \(tc.id) has neither serviceTemplate nor fixedDefault")
      return
    }

    let resolved = try defaultEndpoint.resolve(
      universeDomain: _UniverseDomain(tc.universeDomain),
      endpoint: tc.endpointOverride
    )
    let mock = CapturingHTTPClient()
    let client = try _HTTPClient(
      mock,
      endpoint: resolved,
      credentials: try Credentials(configuration: .anonymous)
    )

    if let expectedError = tc.expectedError {
      let error = await #expect(throws: RequestError.self) {
        _ = try await client.newRequest(uri: tc.sessionUri)
      }
      if let error {
        guard case .badURL = error else {
          Issue.record("Expected RequestError.badURL for \(expectedError), got \(error)")
          return
        }
      }
      return
    }

    let request = try await client.newRequest(uri: tc.sessionUri)
    _ = try await request.execute()

    let captured = try #require(mock.lastRequest)
    let components = try #require(URLComponents(string: captured.url))
    let want = try #require(tc.expectedRequest)

    let scheme = try #require(components.scheme)
    let defaultPort = scheme == "https" ? 443 : 80
    let dialPort = components.port ?? defaultPort
    let rawHost = try #require(components.host)
    let unbracketedHost =
      rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
      ? String(rawHost.dropFirst().dropLast())
      : rawHost

    #expect(scheme == want.scheme)
    #expect(unbracketedHost == want.dialHost)
    #expect(dialPort == want.dialPort)
    #expect(components.percentEncodedPath == want.percentEncodedPath)
    #expect((components.percentEncodedQuery ?? "") == want.percentEncodedQuery)
    #expect(captured.hostHeaders == [want.hostHeader])
  }
}
