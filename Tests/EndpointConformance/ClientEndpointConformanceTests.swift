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

@Suite struct ClientEndpointConformanceTests {
  /// A single test case from `client_endpoint_tests.json`
  /// (`ClientEndpointTest` in `tests.proto`).
  struct ClientEndpointCase: Decodable, Sendable, CustomTestStringConvertible {
    /// Precomputed session-URI validation policy derived during endpoint resolution
    /// (`RoutingMode` in `tests.proto`).
    enum RoutingMode: String, Decodable, Sendable {
      /// Session URIs must match the exact resolved origin.
      case exactOriginOnly = "EXACT_ORIGIN_ONLY"
      /// Global service routing allowing universe-scoped service hosts.
      case globalService = "GLOBAL_SERVICE"
      /// Shared-gateway routing rewriting `Host` / `:authority`.
      case sharedGateway = "SHARED_GATEWAY"
    }

    /// Expected resolved endpoint components (`ExpectedResolvedEndpoint`).
    struct ExpectedEndpoint: Decodable, Sendable {
      /// Normalized URI scheme (`"http"` or `"https"`).
      let scheme: String
      /// Whether TLS transport security is enabled (`scheme == "https"`).
      let isSecure: Bool
      /// Unbracketed lowercase dial host.
      let host: String
      /// RFC 3986 URI host (bracketed for IPv6 literals).
      let uriHost: String
      /// Effective TCP port.
      let port: Int
      /// Normalized base path prefix (empty string for root `/`).
      let basePath: String
      /// Active universe domain associated with the resolved endpoint.
      let universeDomain: String
      /// Outbound `Host` / `:authority` header value.
      let authority: String
      /// Precomputed session-URI routing mode.
      let routingMode: RoutingMode
    }

    /// Language-neutral error category expected when client endpoint resolution fails.
    enum ExpectedError: String, Decodable, Sendable {
      /// Invalid or empty universe domain.
      case invalidUniverseDomain = "INVALID_UNIVERSE_DOMAIN"
      /// Malformed endpoint override, invalid IPv6, invalid DNS label, or gRPC non-root base path.
      case invalidEndpoint = "INVALID_ENDPOINT"
      /// Base path contains unsafe traversal or control sequences.
      case unsafeBasePath = "UNSAFE_BASE_PATH"
      /// GDU Private Google Access VIP (`private`/`restricted.googleapis.com`) used in a custom universe.
      case disallowedGduVipInCustomUniverse = "DISALLOWED_GDU_VIP_IN_CUSTOM_UNIVERSE"
    }

    /// Stable conformance test vector identifier (for example, `"EP-001"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["PARSE-01", "RES-01"]`).
    let ruleIds: [String]
    /// Client transport profile (`HTTP` or `GRPC`) governing scheme and base-path rules.
    let transportProfile: ConformanceFixture.TransportProfile
    /// Shared-gateway policy required for this case, or `nil` when ProtoJSON omits
    /// `SHARED_GATEWAY_POLICY_UNSPECIFIED` (meaning the outcome applies under every policy).
    let sharedGatewayPolicy: ConformanceFixture.SharedGatewayPolicy?
    /// Universe-parameterized service short name default (mutually exclusive with `fixedDefault`).
    let serviceTemplate: String?
    /// Legacy fixed default endpoint string (mutually exclusive with `serviceTemplate`).
    let fixedDefault: String?
    /// Active universe domain, or `nil` to default to `"googleapis.com"`. Explicit `""` tests
    /// empty-universe rejection.
    let universeDomain: String?
    /// Optional caller-supplied endpoint override string.
    let endpointOverride: String?
    /// Expected resolved endpoint components when resolution succeeds.
    let expectedEndpoint: ExpectedEndpoint?
    /// Expected error category when resolution must fail.
    let expectedError: ExpectedError?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let clientEndpointTests: [ClientEndpointCase]
  }

  private static func loadCases() -> [ClientEndpointCase] {
    let tests = ConformanceFixture.load("client_endpoint_tests", as: FixtureFile.self)
      .clientEndpointTests
    return tests.filter { tc in
      // ProtoJSON omits enum zero values (`SHARED_GATEWAY_POLICY_UNSPECIFIED`), so `nil` means
      // the case applies under every policy; otherwise it must match Swift's configured policy.
      tc.sharedGatewayPolicy == nil
        || tc.sharedGatewayPolicy == ConformanceFixture.sharedGatewayPolicy
    }
  }

  @Test(arguments: loadCases())
  func clientEndpointResolution(_ tc: ClientEndpointCase) async throws {
    let transport: _ServiceEndpoint.Transport =
      switch tc.transportProfile {
      case .http: .http
      case .grpc: .grpc
      }
    let universe = _UniverseDomain(tc.universeDomain ?? _UniverseDomain.defaultRawValue)

    let resolveEndpoint: () throws -> _ResolvedEndpoint = {
      let defaultEndpoint: _ServiceEndpoint
      if let svc = tc.serviceTemplate {
        defaultEndpoint = .service(svc)
      } else if let fixed = tc.fixedDefault {
        defaultEndpoint = try _ServiceEndpoint.parseLegacy(fixed, transport: transport)
      } else {
        preconditionFailure(
          "ClientEndpointCase \(tc.id) has neither serviceTemplate nor fixedDefault"
        )
      }
      return try defaultEndpoint.resolve(
        universeDomain: universe,
        endpoint: tc.endpointOverride,
        transport: transport
      )
    }

    if let expectedError = tc.expectedError {
      let error = #expect(throws: ClientError.self) {
        _ = try resolveEndpoint()
      }
      switch expectedError {
      case .invalidUniverseDomain, .invalidEndpoint, .unsafeBasePath,
        .disallowedGduVipInCustomUniverse:
        if let error {
          guard case .invalidEndpoint = error else {
            Issue.record("Expected \(expectedError), got \(error)")
            return
          }
        }
      }
      return
    }

    let got = try resolveEndpoint()
    let want = try #require(tc.expectedEndpoint)

    #expect(got.isSecure == want.isSecure)
    #expect(got.host == want.host)
    #expect(got.port == want.port)
    #expect(got.universeDomain.rawValue == want.universeDomain)
    #expect(got.authority == want.authority)

    let captured = try await CapturingHTTPClient.captureBaseRequest(for: got)
    let components = try #require(URLComponents(string: captured.url))
    #expect(components.scheme == want.scheme)
    #expect(components.percentEncodedHost == want.uriHost)
    #expect(components.percentEncodedPath == want.basePath)
    #expect(captured.hostHeaders == [want.authority])
  }
}
