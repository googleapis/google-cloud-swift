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
  struct ClientEndpointCase: Decodable, Sendable, CustomTestStringConvertible {
    struct ExpectedEndpoint: Decodable, Sendable {
      let scheme: String
      let isSecure: Bool
      let host: String
      let uriHost: String
      let port: Int
      let basePath: String
      let universeDomain: String
      let authority: String
      let routingMode: String
    }

    let id: String
    let description: String
    let ruleIds: [String]
    let transportProfile: String
    let sharedGatewayPolicy: String?
    let serviceTemplate: String?
    let fixedDefault: String?
    let universeDomain: String?
    let endpointOverride: String?
    let expectedEndpoint: ExpectedEndpoint?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let clientEndpointTests: [ClientEndpointCase]
  }

  private static func loadCases() -> [ClientEndpointCase] {
    let tests = ConformanceFixture.load("client_endpoint_tests", as: FixtureFile.self)
      .clientEndpointTests
    return tests.filter { tc in
      tc.sharedGatewayPolicy == nil
        || tc.sharedGatewayPolicy == ConformanceFixture.sharedGatewayPolicy
    }
  }

  @Test(arguments: loadCases())
  func clientEndpointResolution(_ tc: ClientEndpointCase) async throws {
    let transport: _ServiceEndpoint.Transport = tc.transportProfile == "GRPC" ? .grpc : .http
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
      if let error {
        guard case .invalidEndpoint = error else {
          Issue.record("Expected \(expectedError), got \(error)")
          return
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
