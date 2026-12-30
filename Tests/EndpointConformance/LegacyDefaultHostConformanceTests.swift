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

@Suite struct LegacyDefaultHostConformanceTests {
  /// A single test case from `legacy_default_host_tests.json`
  /// (`LegacyDefaultHostTest` in `tests.proto`).
  struct LegacyDefaultHostCase: Decodable, Sendable, CustomTestStringConvertible {
    /// Expected bridged representation of the legacy default endpoint (`ExpectedDefaultKind`).
    struct ExpectedKind: Decodable, Sendable {
      /// Service short name when the legacy host bridges to a universe-parameterized template.
      let serviceTemplate: String?
      /// Fixed endpoint fields when the legacy host bridges to a non-templated fixed default.
      let fixedDefault: ExpectedFixed?
    }

    /// Expected parsed components for a fixed default endpoint (`ExpectedFixedEndpoint`).
    struct ExpectedFixed: Decodable, Sendable {
      /// Normalized URI scheme (`"http"` or `"https"`).
      let scheme: String
      /// Unbracketed lowercase dial host.
      let host: String
      /// RFC 3986 URI host (bracketed for IPv6 literals).
      let uriHost: String
      /// Effective TCP port.
      let port: Int
      /// Normalized base path prefix (empty string for root `/`).
      let basePath: String
      /// Outbound `Host` / `:authority` value.
      let authority: String
    }

    /// Language-neutral error category expected when legacy host parsing fails.
    enum ExpectedError: String, Decodable, Sendable {
      /// Malformed or unsupported legacy default endpoint string.
      case invalidEndpoint = "INVALID_ENDPOINT"
    }

    /// Stable conformance test vector identifier (for example, `"LEG-001"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["LEG-01"]`).
    let ruleIds: [String]
    /// Raw legacy `google.api.default_host` or `rootUrl` string to bridge.
    let rawDefaultEndpoint: String
    /// Client transport profile (`HTTP` or `GRPC`) governing scheme and base-path rules.
    let transportProfile: ConformanceFixture.TransportProfile
    /// Expected bridged endpoint kind when parsing succeeds.
    let expectedKind: ExpectedKind?
    /// Expected error category when parsing must fail.
    let expectedError: ExpectedError?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let legacyDefaultHostTests: [LegacyDefaultHostCase]
  }

  private static func loadCases() -> [LegacyDefaultHostCase] {
    ConformanceFixture.load("legacy_default_host_tests", as: FixtureFile.self)
      .legacyDefaultHostTests
  }

  @Test(arguments: loadCases())
  func legacyDefaultHostBridging(_ tc: LegacyDefaultHostCase) async throws {
    let transport: _ServiceEndpoint.Transport =
      switch tc.transportProfile {
      case .http: .http
      case .grpc: .grpc
      }

    if let expectedError = tc.expectedError {
      let error = #expect(throws: ClientError.self) {
        _ = try _ServiceEndpoint.parseLegacy(
          tc.rawDefaultEndpoint,
          transport: transport
        )
      }
      switch expectedError {
      case .invalidEndpoint:
        if let error {
          guard case .invalidEndpoint = error else {
            Issue.record("Expected \(expectedError), got \(error)")
            return
          }
        }
      }
      return
    }

    let parsed = try _ServiceEndpoint.parseLegacy(
      tc.rawDefaultEndpoint,
      transport: transport
    )
    let wantKind = try #require(tc.expectedKind)

    if let wantService = wantKind.serviceTemplate {
      // Probe with a synthetic universe domain to confirm template substitution occurs.
      let probe = _UniverseDomain("probe.example")
      let resolved = try parsed.resolve(universeDomain: probe)
      #expect(resolved.host == "\(wantService).probe.example")
      #expect(resolved.port == 443)
      #expect(resolved.isSecure)
      #expect(resolved.authority == "\(wantService).probe.example")
    } else if let wantFixed = wantKind.fixedDefault {
      let probe = _UniverseDomain("probe.example")
      let resolved = try parsed.resolve(universeDomain: probe)
      #expect(resolved.host == wantFixed.host)
      #expect(resolved.port == wantFixed.port)
      #expect(resolved.isSecure == (wantFixed.scheme == "https"))
      #expect(resolved.authority == wantFixed.authority)

      let captured = try await CapturingHTTPClient.captureBaseRequest(for: resolved)
      let components = try #require(URLComponents(string: captured.url))
      #expect(components.scheme == wantFixed.scheme)
      #expect(components.percentEncodedPath == wantFixed.basePath)
    } else {
      Issue.record("LegacyDefaultHostCase \(tc.id) has empty expectedKind")
    }
  }
}
