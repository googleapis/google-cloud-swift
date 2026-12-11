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

import GoogleAuth
import Synchronization
import Testing

/// Public-only API tests verifying that `EntityTag`, `CacheableResource`, and
/// `Credentials.headers(ifNoneMatch:)` are usable with plain `import GoogleAuth`
/// (never `@testable import`).
@Suite struct CacheableResourcePublicAPITests {
  private final class SequencedProvider: AccessTokenProvider, Sendable {
    private let tokens: Mutex<[AccessToken]>

    init(_ tokens: [AccessToken]) {
      self.tokens = Mutex(tokens)
    }

    func accessToken() async throws -> AccessToken {
      self.tokens.withLock { $0.removeFirst() }
    }
  }

  @Test func publicEntityTagAndCacheableResourceFlow() async throws {
    let standaloneTag1 = EntityTag()
    let standaloneTag2 = EntityTag()
    #expect(standaloneTag1 != standaloneTag2)

    let provider = SequencedProvider([
      AccessToken(token: "public-token-1"),
      AccessToken(token: "public-token-1"),
      AccessToken(token: "public-token-2"),
    ])
    let credentials = try Credentials(
      configuration: .accessToken(AccessTokenConfig(provider: provider))
    )

    var cachedTag: EntityTag?
    var cachedHeaders: AuthHeaders = []

    let first = try await credentials.headers(ifNoneMatch: cachedTag)
    switch first {
    case .notModified:
      Issue.record("Expected .new on initial call")
    case let .new(entityTag, headers):
      cachedTag = entityTag
      cachedHeaders = headers
    }
    #expect(cachedHeaders == [("Authorization", "Bearer public-token-1")])

    let second = try await credentials.headers(ifNoneMatch: cachedTag)
    #expect(second == .notModified)

    let third = try await credentials.headers(ifNoneMatch: cachedTag)
    switch third {
    case .notModified:
      Issue.record("Expected .new after token rotation")
    case let .new(entityTag, headers):
      #expect(entityTag != cachedTag)
      cachedTag = entityTag
      cachedHeaders = headers
    }
    #expect(cachedHeaders == [("Authorization", "Bearer public-token-2")])
  }

  @Test func anonymousAndAPIKeyCredentialsPublicConditionalFetch() async throws {
    let anonymous = try Credentials(configuration: .anonymous)
    guard case let .new(anonTag, anonHeaders) = try await anonymous.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for anonymous")
      return
    }
    #expect(anonHeaders.isEmpty)
    #expect(try await anonymous.headers(ifNoneMatch: anonTag) == .notModified)

    let apiKey = try Credentials(configuration: .apiKey("public-api-key"))
    guard case let .new(keyTag, keyHeaders) = try await apiKey.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for API key")
      return
    }
    #expect(keyHeaders == [("x-goog-api-key", "public-api-key")])
    #expect(try await apiKey.headers(ifNoneMatch: keyTag) == .notModified)
  }
}
