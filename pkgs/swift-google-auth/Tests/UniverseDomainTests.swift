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

  @Test func resolveClientFromEnvironmentPrecedence() {
    #expect(_UniverseDomain.resolveClient(configured: nil, environment: [:]) == .default)
    #expect(
      _UniverseDomain.resolveClient(
        configured: "",
        environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": ""]
      ) == .default
    )
    #expect(
      _UniverseDomain.resolveClient(
        configured: nil,
        environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"]
      ).rawValue == "env.universe.com"
    )
    #expect(
      _UniverseDomain.resolveClient(
        configured: "",
        environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"]
      ).rawValue == "env.universe.com"
    )
    #expect(
      _UniverseDomain.resolveClient(
        configured: "options.universe.com",
        environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"]
      ).rawValue == "options.universe.com"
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
