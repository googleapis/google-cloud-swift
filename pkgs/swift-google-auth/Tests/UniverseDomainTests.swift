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
import Testing

@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite struct UniverseDomainTests {
  @Test func initializationAndDescriptions() {
    let standard = _UniverseDomain("googleapis.com")
    #expect(standard == .default)
    #expect(standard.isDefault == true)

    let custom = _UniverseDomain("apis-tpclp.goog")
    #expect(custom.rawValue == "apis-tpclp.goog")
    #expect(custom.isDefault == false)
    #expect(String(describing: custom) == "apis-tpclp.goog")
    #expect(String(reflecting: custom) == "_UniverseDomain(\"apis-tpclp.goog\")")
  }

  @Test func resolveAuthCandidateChain() {
    #expect(_UniverseDomain.resolveAuth(configured: nil, fallback: "") == .default)
    #expect(
      _UniverseDomain.resolveAuth(configured: "", fallback: "key.universe.com")
        == _UniverseDomain("key.universe.com"))
    #expect(
      _UniverseDomain.resolveAuth(configured: "override.universe.com", fallback: "key.universe.com")
        == _UniverseDomain("override.universe.com")
    )
  }

  @Test(arguments: [
    // Unset, empty, or whitespace-only env falls back to default `"googleapis.com"`.
    (configured: nil as String?, env: [String: String](), want: "googleapis.com"),
    (configured: nil, env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": ""], want: "googleapis.com"),
    (configured: nil, env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "   \t\n "], want: "googleapis.com"),
    // Non-empty env values are used and preserved verbatim (matching `resolveAuth`).
    (
      configured: nil,
      env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"],
      want: "env.universe.com"
    ),
    (
      configured: nil,
      env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "  env.universe.com  "],
      want: "  env.universe.com  "
    ),
    // Explicit empty or whitespace-only configured option is preserved verbatim (never falls back).
    (configured: "", env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"], want: ""),
    (
      configured: "   \t ",
      env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"],
      want: "   \t "
    ),
    // Explicit non-empty configured option takes precedence over env and is preserved verbatim.
    (
      configured: "options.universe.com",
      env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"],
      want: "options.universe.com"
    ),
    (
      configured: "  options.universe.com  ",
      env: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"],
      want: "  options.universe.com  "
    ),
  ])
  func resolveClientFromEnvironmentPrecedence(
    configured: String?,
    env: [String: String],
    want: String
  ) {
    #expect(
      _UniverseDomain.resolveClient(configured: configured, environment: env).rawValue == want
    )
  }

  @Test func equalityIsExactCaseSensitive() {
    let custom = _UniverseDomain("my-universe.com")
    let same = _UniverseDomain("my-universe.com")
    let upper = _UniverseDomain("MY-UNIVERSE.COM")

    #expect(custom == same)
    #expect(custom != upper)
    #expect(custom != .default)
  }

  @Test func validateUniverseDomainMismatchIncludesDefaultUniverseHint() async throws {
    let creds = try Credentials(
      configuration: .accessToken(
        AccessTokenConfig(token: "tok").with { $0.universeDomain = "apis-tpclp.goog" }
      )
    )
    for invalidExpected in ["googleapis.com", ""] {
      let error = await #expect(throws: CredentialsError.self) {
        try await creds.validateUniverseDomain(invalidExpected)
      }
      guard let error, case let .parseError(detail) = error else {
        Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
        return
      }
      #expect(
        detail.contains(
          "If you haven't configured the universe domain explicitly, `googleapis.com` is the default."
        )
      )
    }
  }
}
