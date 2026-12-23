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
  struct LegacyDefaultHostCase: Decodable, Sendable, CustomTestStringConvertible {
    struct ExpectedKind: Decodable, Sendable {
      let serviceTemplate: String?
      let fixedDefault: ExpectedFixed?
    }

    struct ExpectedFixed: Decodable, Sendable {
      let scheme: String
      let host: String
      let uriHost: String
      let port: Int
      let basePath: String
      let authority: String
    }

    let id: String
    let description: String
    let ruleIds: [String]
    let rawDefaultEndpoint: String
    let transportProfile: String
    let expectedKind: ExpectedKind?
    let expectedError: String?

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
    let transport: _ServiceEndpoint.Transport = tc.transportProfile == "GRPC" ? .grpc : .http

    if let expectedError = tc.expectedError {
      let error = #expect(throws: ClientError.self) {
        _ = try _ServiceEndpoint.parseLegacy(
          tc.rawDefaultEndpoint,
          transport: transport
        )
      }
      if let error {
        guard case .invalidEndpoint = error else {
          Issue.record("Expected \(expectedError), got \(error)")
          return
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
