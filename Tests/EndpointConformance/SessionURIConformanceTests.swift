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
  /// A single test case from `session_uri_tests.json` (`SessionUriTest` in `tests.proto`).
  struct SessionURICase: Decodable, Sendable, CustomTestStringConvertible {
    /// Expected outbound request components after validating a session URI
    /// (`ExpectedSessionRequest`).
    struct ExpectedRequest: Decodable, Sendable {
      /// Expected request URI scheme (`"http"` or `"https"`).
      let scheme: String
      /// Expected unbracketed dial host.
      let dialHost: String
      /// Expected effective TCP dial port.
      let dialPort: Int
      /// Expected percent-encoded request path.
      let percentEncodedPath: String
      /// Expected percent-encoded query string (empty string when absent).
      let percentEncodedQuery: String
      /// Expected outbound `Host` header value.
      let hostHeader: String
    }

    /// Language-neutral error category expected when session URI validation fails.
    enum ExpectedError: String, Decodable, Sendable {
      /// Session URI violates scheme, origin, base-path containment, traversal, or routing-mode
      /// rules.
      case badSessionUri = "BAD_SESSION_URI"
    }

    /// Stable conformance test vector identifier (for example, `"URI-001"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["URI-01"]`).
    let ruleIds: [String]
    /// Shared-gateway policy required for this case, or `nil` when ProtoJSON omits
    /// `SHARED_GATEWAY_POLICY_UNSPECIFIED` (meaning the outcome applies under every policy).
    let sharedGatewayPolicy: ConformanceFixture.SharedGatewayPolicy?
    /// Universe-parameterized service short name default (mutually exclusive with `fixedDefault`).
    let serviceTemplate: String?
    /// Legacy fixed default endpoint string (mutually exclusive with `serviceTemplate`).
    let fixedDefault: String?
    /// Active universe domain for the client endpoint.
    let universeDomain: String
    /// Optional caller-supplied endpoint override string.
    let endpointOverride: String?
    /// Resumable-upload or redirect session URI to validate against the resolved endpoint.
    let sessionUri: String
    /// Expected outbound request components when validation succeeds.
    let expectedRequest: ExpectedRequest?
    /// Expected error category when validation must fail.
    let expectedError: ExpectedError?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let sessionUriTests: [SessionURICase]
  }

  private static func loadCases() -> [SessionURICase] {
    let tests = ConformanceFixture.load("session_uri_tests", as: FixtureFile.self).sessionUriTests
    return tests.filter { tc in
      // ProtoJSON omits enum zero values (`SHARED_GATEWAY_POLICY_UNSPECIFIED`), so `nil` means
      // the case applies under every policy; otherwise it must match Swift's configured policy.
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
      switch expectedError {
      case .badSessionUri:
        if let error {
          guard case .badURL = error else {
            Issue.record("Expected RequestError.badURL for \(expectedError), got \(error)")
            return
          }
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
