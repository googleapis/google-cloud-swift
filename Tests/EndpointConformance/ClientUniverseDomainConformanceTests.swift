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
  /// A single test case from `client_universe_domain_tests.json`
  /// (`ClientUniverseDomainTest` in `tests.proto`).
  struct ClientUniverseDomainCase: Decodable, Sendable, CustomTestStringConvertible {
    /// Language-neutral error category expected when client universe domain resolution fails.
    enum ExpectedError: String, Decodable, Sendable {
      /// Explicit empty or whitespace-only universe domain, or conflicting option aliases.
      case invalidUniverseDomain = "INVALID_UNIVERSE_DOMAIN"
    }

    /// Stable conformance test vector identifier (for example, `"UD-006"`).
    let id: String
    /// Human-readable summary of the scenario under test.
    let description: String
    /// Normative rule identifiers exercised by this vector (for example, `["UD-03"]`).
    let ruleIds: [String]
    /// Precedence policy required for this case, or `nil` when ProtoJSON omits
    /// `PRECEDENCE_POLICY_UNSPECIFIED` (meaning the outcome applies under every policy).
    let precedencePolicy: ConformanceFixture.PrecedencePolicy?
    /// Optional explicit programmatic `universeDomain` option passed to client resolution.
    let configuredUniverseDomain: String?
    /// Optional second spelling for SDKs whose options accept both `universe_domain` and
    /// `universeDomain` simultaneously. Skipped in Swift, which exposes a single property.
    let aliasUniverseDomain: String?
    /// Process environment map injected into pure client resolution (for example,
    /// `GOOGLE_CLOUD_UNIVERSE_DOMAIN`).
    let environment: [String: String]?
    /// Expected resolved universe domain string when resolution succeeds.
    let expectedUniverseDomain: String?
    /// Expected error category when resolution must fail.
    let expectedError: ExpectedError?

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
      // ProtoJSON omits enum zero values (`PRECEDENCE_POLICY_UNSPECIFIED`), so `nil` means
      // the case is policy-independent and applies to every SDK; otherwise it must match Swift's
      // configured policy.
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
      switch expectedError {
      case .invalidUniverseDomain:
        if let error {
          guard case .invalidEndpoint = error else {
            Issue.record("Expected \(expectedError), got \(error)")
            return
          }
        }
      }
      return
    }
    let expected = try #require(tc.expectedUniverseDomain)
    #expect(resolved.rawValue == expected)
  }
}
