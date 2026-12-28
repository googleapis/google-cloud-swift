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

@Suite struct ClientUniverseDomainConformanceTests {
  struct ClientUniverseDomainCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let description: String
    let ruleIds: [String]
    let precedencePolicy: String?
    let configuredUniverseDomain: String?
    let aliasUniverseDomain: String?
    let environment: [String: String]?
    let expectedUniverseDomain: String?
    let expectedError: String?

    var testDescription: String { "\(id): \(description)" }
  }

  private struct FixtureFile: Decodable {
    let clientUniverseDomainTests: [ClientUniverseDomainCase]
  }

  private static func loadCases() -> [ClientUniverseDomainCase] {
    let tests = ConformanceFixture.load("client_universe_domain_tests", as: FixtureFile.self)
      .clientUniverseDomainTests
    return tests.filter { tc in
      // Swift has a single statically typed `universeDomain` property (no dual-case alias).
      guard tc.aliasUniverseDomain == nil else { return false }
      return tc.precedencePolicy == nil
        || tc.precedencePolicy == ConformanceFixture.precedencePolicy
    }
  }

  @Test(arguments: loadCases())
  func clientUniverseDomainResolution(_ tc: ClientUniverseDomainCase) throws {
    let resolved = _UniverseDomain.resolveClient(
      configured: tc.configuredUniverseDomain,
      environment: tc.environment ?? [:]
    )
    if let expectedError = tc.expectedError {
      let error = #expect(throws: ClientError.self) {
        _ = try _ServiceEndpoint.service("example").resolve(universeDomain: resolved)
      }
      if let error {
        guard case .invalidEndpoint = error else {
          Issue.record("Expected \(expectedError), got \(error)")
          return
        }
      }
      return
    }
    let expected = try #require(tc.expectedUniverseDomain)
    #expect(resolved.rawValue == expected)
  }
}
