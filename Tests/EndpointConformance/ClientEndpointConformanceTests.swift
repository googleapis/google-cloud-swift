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
  private static func loadLegacyCases() -> [LegacyDefaultHostCase] {
    loadConformanceFixture("legacy_default_host_tests").legacyDefaultHostTests ?? []
  }

  private static func loadClientCases() -> [ClientEndpointCase] {
    let tests = loadConformanceFixture("client_endpoint_tests").clientEndpointTests ?? []
    return tests.filter { tc in
      tc.sharedGatewayPolicy == nil
        || tc.sharedGatewayPolicy == ConformanceProfile.sharedGatewayPolicy
    }
  }

  private static func loadPathJoinCases() -> [RequestPathJoinCase] {
    loadConformanceFixture("request_path_join_tests").requestPathJoinTests ?? []
  }

  @Test(arguments: loadLegacyCases())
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

      let captured = try await captureBaseRequest(for: resolved)
      let components = try #require(URLComponents(string: captured.url))
      #expect(components.scheme == wantFixed.scheme)
      #expect(components.percentEncodedPath == wantFixed.basePath)
    } else {
      Issue.record("LegacyDefaultHostCase \(tc.id) has empty expectedKind")
    }
  }

  @Test(arguments: loadClientCases())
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
          "ClientEndpointCase \(tc.id) has neither serviceTemplate nor fixedDefault")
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

    let captured = try await captureBaseRequest(for: got)
    let components = try #require(URLComponents(string: captured.url))
    #expect(components.scheme == want.scheme)
    #expect(components.percentEncodedHost == want.uriHost)
    #expect(components.percentEncodedPath == want.basePath)
    #expect(captured.hostHeaders == [want.authority])
  }

  @Test(arguments: loadPathJoinCases())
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

  private func captureBaseRequest(for endpoint: _ResolvedEndpoint) async throws
    -> CapturedHTTPRequest
  {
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
