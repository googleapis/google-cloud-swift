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

import AsyncHTTPClient
import Foundation
import GoogleWKT
import NIOFoundationCompat
import NIOHTTP1
import Synchronization
import Testing

@_spi(GoogleCloudInternal) @testable import GoogleAuth

private actor SequencedTokenProvider: TokenProvider {
  private var responses: [Result<AccessToken, any Error>]
  private(set) var fetchCount = 0
  private var fetchStartedContinuations: [CheckedContinuation<Void, Never>] = []
  private var gateContinuation: CheckedContinuation<Void, Never>?
  private var shouldGate = false

  init(_ responses: [Result<AccessToken, any Error>]) {
    self.responses = responses
  }

  func enableGate() {
    self.shouldGate = true
  }

  func waitForFetchStart() async {
    if self.fetchCount > 0 {
      return
    }
    await withCheckedContinuation { continuation in
      self.fetchStartedContinuations.append(continuation)
    }
  }

  func releaseGate() {
    self.shouldGate = false
    self.gateContinuation?.resume()
    self.gateContinuation = nil
  }

  func fetchToken() async throws -> AccessToken {
    self.fetchCount += 1
    let waiters = self.fetchStartedContinuations
    self.fetchStartedContinuations.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    if self.shouldGate {
      await withCheckedContinuation { continuation in
        self.gateContinuation = continuation
      }
    }
    guard !self.responses.isEmpty else {
      throw URLError(.unknown)
    }
    return try self.responses.removeFirst().get()
  }
}

private final class RotatingAccessTokenProvider: AccessTokenProvider, Sendable {
  private let state: Mutex<(tokens: [AccessToken], calls: Int)>

  init(_ tokens: [AccessToken]) {
    self.state = Mutex((tokens: tokens, calls: 0))
  }

  var callCount: Int {
    self.state.withLock { $0.calls }
  }

  func accessToken() async throws -> AccessToken {
    self.state.withLock { state in
      state.calls += 1
      return state.tokens.removeFirst()
    }
  }
}

private struct BrokenNotModifiedProvider: CredentialsProvider {
  func headers(ifNoneMatch entityTag: EntityTag?) async throws -> CacheableResource<AuthHeaders> {
    .notModified
  }
}

private struct StaticSubjectProvider: SubjectTokenProvider {
  func subjectToken() async throws -> String {
    "subject-token"
  }
}

@Suite struct EntityTagTests {
  @Test func uniqueAcrossSequentialAndConcurrentCreations() async {
    let first = EntityTag()
    let second = EntityTag()
    #expect(first != second)
    #expect(first == first)
    #expect(first.description == first.debugDescription)
    #expect(first.description.hasPrefix("EntityTag("))

    let concurrentTags = await withTaskGroup(of: EntityTag.self) { group in
      for _ in 0..<64 {
        group.addTask { EntityTag() }
      }
      var collected: Set<EntityTag> = []
      for await tag in group {
        collected.insert(tag)
      }
      return collected
    }
    #expect(concurrentTags.count == 64)
  }

  @Test func cacheableResourceEqualityAndHashing() {
    let tag1 = EntityTag()
    let tag2 = EntityTag()

    let notModifiedA: CacheableResource<String> = .notModified
    let notModifiedB: CacheableResource<String> = .notModified
    let new1A: CacheableResource<String> = .new(entityTag: tag1, value: "alpha")
    let new1B: CacheableResource<String> = .new(entityTag: tag1, value: "alpha")
    let new2: CacheableResource<String> = .new(entityTag: tag2, value: "alpha")

    #expect(notModifiedA == notModifiedB)
    #expect(new1A == new1B)
    #expect(new1A != new2)
    #expect(new1A != notModifiedA)

    let set: Set<CacheableResource<String>> = [notModifiedA, notModifiedB, new1A, new1B, new2]
    #expect(set.count == 3)
  }
}

@Suite struct TokenCacheEntityTagTests {
  @Test func cacheHitReturnsNotModifiedAndMissReturnsSameTag() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let timeSource = MockTimeSource(currentDate: now)
    let clock = TestClock()
    let expected = AccessToken(token: "token-1", expirationDate: now.addingTimeInterval(3600))
    let provider = SequencedTokenProvider([.success(expected)])
    let cache = TokenCache(provider: provider, clock: clock, timeSource: timeSource)

    let first = try await cache.token(ifNoneMatch: nil)
    guard case let .new(tag1, token1) = first else {
      Issue.record("Expected .new on initial fetch, got \(first)")
      return
    }
    #expect(token1 == expected)
    #expect(await provider.fetchCount == 1)

    // Matching tag returns .notModified without calling provider.
    let cachedHit = try await cache.token(ifNoneMatch: tag1)
    #expect(cachedHit == .notModified)
    #expect(await provider.fetchCount == 1)

    // Passing nil or an unrelated tag returns the cached token with the same tag.
    #expect(try await cache.token(ifNoneMatch: nil) == .new(entityTag: tag1, value: expected))
    #expect(
      try await cache.token(ifNoneMatch: EntityTag()) == .new(entityTag: tag1, value: expected)
    )
    #expect(await provider.fetchCount == 1)
  }

  @Test func concurrentColdCallersShareIdenticalEntityTag() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let timeSource = MockTimeSource(currentDate: now)
    let clock = TestClock()
    let expected = AccessToken(token: "shared-token", expirationDate: now.addingTimeInterval(3600))
    let provider = SequencedTokenProvider([.success(expected)])
    await provider.enableGate()
    let cache = TokenCache(provider: provider, clock: clock, timeSource: timeSource)

    let task1 = Task { try await cache.token(ifNoneMatch: nil) }
    await provider.waitForFetchStart()
    let task2 = Task { try await cache.token(ifNoneMatch: nil) }
    await Task.yield()
    await provider.releaseGate()

    let first = try await task1.value
    let second = try await task2.value

    guard case let .new(tag1, token1) = first, case let .new(tag2, token2) = second else {
      Issue.record("Expected .new for both concurrent callers")
      return
    }
    #expect(token1 == expected)
    #expect(token2 == expected)
    #expect(tag1 == tag2)
    #expect(await provider.fetchCount == 1)
    #expect(try await cache.token(ifNoneMatch: tag1) == .notModified)
  }

  @Test func lazyRefreshAfterExpiryAdvancesEntityTag() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let timeSource = MockTimeSource(currentDate: now)
    let clock = TestClock()
    let token1 = AccessToken(token: "token-1", expirationDate: now.addingTimeInterval(600))
    let token2 = AccessToken(token: "token-2", expirationDate: now.addingTimeInterval(3600))
    let provider = SequencedTokenProvider([.success(token1), .success(token2)])
    let cache = TokenCache(provider: provider, clock: clock, timeSource: timeSource)

    guard case let .new(tag1, got1) = try await cache.token(ifNoneMatch: nil) else {
      Issue.record("Expected .new on initial fetch")
      return
    }
    #expect(got1 == token1)
    #expect(try await cache.token(ifNoneMatch: tag1) == .notModified)

    // Advance past expiration without waking the background refresh task.
    timeSource.advance(by: 601)

    guard case let .new(tag2, got2) = try await cache.token(ifNoneMatch: tag1) else {
      Issue.record("Expected .new after token expiration")
      return
    }
    #expect(got2 == token2)
    #expect(tag2 != tag1)
    #expect(await provider.fetchCount == 2)
    #expect(try await cache.token(ifNoneMatch: tag2) == .notModified)
  }

  @Test func proactiveBackgroundRefreshAdvancesEntityTag() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let timeSource = MockTimeSource(currentDate: now)
    let clock = TestClock()
    let token1 = AccessToken(token: "token-1", expirationDate: now.addingTimeInterval(600))
    let token2 = AccessToken(token: "token-2", expirationDate: now.addingTimeInterval(3600))
    let provider = SequencedTokenProvider([.success(token1), .success(token2)])
    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(240)
    )

    guard case let .new(tag1, got1) = try await cache.token(ifNoneMatch: nil) else {
      Issue.record("Expected .new on initial fetch")
      return
    }
    #expect(got1 == token1)

    // Wait for background task to register its sleep, then advance into the refresh window.
    await clock.sleeperWaiting()
    timeSource.advance(by: 361)
    clock.advance(by: .seconds(361))
    await clock.sleeperWaiting()

    guard case let .new(tag2, got2) = try await cache.token(ifNoneMatch: tag1) else {
      Issue.record("Expected .new after proactive background refresh")
      return
    }
    #expect(got2 == token2)
    #expect(tag2 != tag1)
    #expect(await provider.fetchCount == 2)
    #expect(try await cache.token(ifNoneMatch: tag2) == .notModified)
  }

  @Test func expiredTokenRefreshFailureThrowsInsteadOfReturningNotModified() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let timeSource = MockTimeSource(currentDate: now)
    let clock = TestClock()
    let token1 = AccessToken(token: "token-1", expirationDate: now.addingTimeInterval(60))
    let provider = SequencedTokenProvider([
      .success(token1),
      .failure(URLError(.timedOut)),
    ])
    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      isRetryable: { _ in false },
      shouldCachePermanentError: { _ in false }
    )

    guard case let .new(tag1, _) = try await cache.token(ifNoneMatch: nil) else {
      Issue.record("Expected .new on initial fetch")
      return
    }
    timeSource.advance(by: 61)

    await #expect(throws: URLError.self) {
      _ = try await cache.token(ifNoneMatch: tag1)
    }
  }
}

@Suite struct CredentialsEntityTagTests {
  @Test func anonymousAndAPIKeyCredentialsSupportNotModified() async throws {
    let anon = try Credentials(configuration: .anonymous)
    guard case let .new(anonTag, anonHeaders) = try await anon.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for anonymous credentials")
      return
    }
    #expect(anonHeaders.isEmpty)
    #expect(try await anon.headers(ifNoneMatch: anonTag) == .notModified)
    #expect(
      try await anon.headers(ifNoneMatch: EntityTag()) == .new(entityTag: anonTag, value: [])
    )

    let apiKey = try Credentials(configuration: .apiKey("my-secret-key"))
    guard case let .new(keyTag, keyHeaders) = try await apiKey.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for API key credentials")
      return
    }
    #expect(keyHeaders == [("x-goog-api-key", "my-secret-key")])
    #expect(try await apiKey.headers(ifNoneMatch: keyTag) == .notModified)
    #expect(
      try await apiKey.headers(ifNoneMatch: EntityTag())
        == .new(entityTag: keyTag, value: [("x-goog-api-key", "my-secret-key")])
    )
    #expect(anonTag != keyTag)
  }

  @Test func serviceAccountCredentialsCacheHeadersByEntityTag() async throws {
    let saJSON = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project",
        "private_key_id": "key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "sa@test-project.iam.gserviceaccount.com",
        "quota_project_id": "sa-quota"
      }
      """.utf8)
    let creds = try Credentials(
      configuration: .serviceAccount(ServiceAccountConfig(keyJSON: saJSON))
    )

    guard case let .new(tag1, headers1) = try await creds.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for service account credentials")
      return
    }
    #expect(headers1["Authorization"]?.hasPrefix("Bearer ") == true)
    #expect(headers1["x-goog-user-project"] == "sa-quota")
    #expect(try await creds.headers(ifNoneMatch: tag1) == .notModified)
    #expect(
      try await creds.headers(ifNoneMatch: EntityTag()) == .new(entityTag: tag1, value: headers1)
    )
  }

  @Test func userCredentialsCacheHeadersByEntityTag() async throws {
    let responseBody = Data(
      #"{"access_token":"user-token-1","expires_in":3600,"token_type":"Bearer"}"#.utf8
    )
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http1_1,
          status: .ok,
          body: .bytes(.init(data: responseBody))
        )
      }
    ])
    let user = UserAccountData(
      type: "authorized_user",
      clientId: "cid",
      clientSecret: "csecret",
      refreshToken: "rtoken",
      quotaProjectId: "user-quota"
    )
    let provider = try UserCredentials(user: user, httpClient: AuthHTTPClient(mock: mock))

    guard case let .new(tag1, headers1) = try await provider.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for user credentials")
      return
    }
    #expect(
      headers1 == [
        ("Authorization", "Bearer user-token-1"),
        ("x-goog-user-project", "user-quota"),
      ]
    )
    #expect(try await provider.headers(ifNoneMatch: tag1) == .notModified)
  }

  @Test func mdsCredentialsCacheHeadersByEntityTag() async throws {
    let responseBody = Data(
      #"{"access_token":"mds-token-1","expires_in":3600,"token_type":"Bearer"}"#.utf8
    )
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http1_1,
          status: .ok,
          headers: ["Metadata-Flavor": "Google"],
          body: .bytes(.init(data: responseBody))
        )
      }
    ])
    let provider = MDSCredentials(
      quotaProjectID: "mds-quota",
      client: AuthHTTPClient(mock: mock),
      environment: [:]
    )

    guard case let .new(tag1, headers1) = try await provider.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for MDS credentials")
      return
    }
    #expect(
      headers1 == [
        ("Authorization", "Bearer mds-token-1"),
        ("x-goog-user-project", "mds-quota"),
      ]
    )
    #expect(try await provider.headers(ifNoneMatch: tag1) == .notModified)
  }

  @Test func impersonatedCredentialsCacheHeadersByEntityTag() async throws {
    let payload = IAMGenerateAccessTokenResponse(
      accessToken: "imp-token-1",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let responseBody = try JSONEncoder().encode(payload)
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http1_1,
          status: .ok,
          body: .bytes(.init(data: responseBody))
        )
      }
    ])
    let source = APIKeyCredentials(apiKey: "source-key")
    let provider = try ImpersonatedCredentials(
      sourceCredentials: source,
      targetPrincipal: "target@project.iam.gserviceaccount.com",
      quotaProjectID: "imp-quota",
      httpClient: AuthHTTPClient(mock: mock)
    )

    guard case let .new(tag1, headers1) = try await provider.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for impersonated credentials")
      return
    }
    #expect(
      headers1 == [
        ("Authorization", "Bearer imp-token-1"),
        ("x-goog-user-project", "imp-quota"),
      ]
    )
    #expect(try await provider.headers(ifNoneMatch: tag1) == .notModified)
  }

  @Test func externalAccountCredentialsCacheHeadersByEntityTag() async throws {
    let responseBody = Data(
      #"{"access_token":"ext-token-1","expires_in":3600,"token_type":"Bearer"}"#.utf8
    )
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http1_1,
          status: .ok,
          body: .bytes(.init(data: responseBody))
        )
      }
    ])
    let provider = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: StaticSubjectProvider()),
      audience: "//iam.googleapis.com/locations/global/workforcePools/pool/providers/prov",
      subjectTokenType: .idToken,
      quotaProjectID: "ext-quota",
      workforcePoolUserProject: "wf-user-project",
      httpClient: AuthHTTPClient(mock: mock)
    )

    guard case let .new(tag1, headers1) = try await provider.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for external account credentials")
      return
    }
    #expect(
      headers1 == [
        ("Authorization", "Bearer ext-token-1"),
        ("x-goog-user-project", "ext-quota"),
      ]
    )
    #expect(try await provider.headers(ifNoneMatch: tag1) == .notModified)
  }

  @Test func impersonatedExternalAccountCredentialsCacheHeadersByEntityTag() async throws {
    let stsBody = Data(
      #"{"access_token":"sts-iam-token","expires_in":3600,"token_type":"Bearer"}"#.utf8
    )
    let iamPayload = IAMGenerateAccessTokenResponse(
      accessToken: "wif-imp-token-1",
      expireTime: try #require(WKTTimestamp(rfc3339: "2099-01-01T01:00:00Z"))
    )
    let iamBody = try JSONEncoder().encode(iamPayload)
    let mock = MockHTTPClient([
      { _ in
        HTTPClientResponse(
          version: .http1_1,
          status: .ok,
          body: .bytes(.init(data: stsBody))
        )
      },
      { request in
        #expect(request.headers["Authorization"] == ["Bearer sts-iam-token"])
        #expect(request.headers["x-goog-user-project"].isEmpty)
        return HTTPClientResponse(
          version: .http1_1,
          status: .ok,
          body: .bytes(.init(data: iamBody))
        )
      },
    ])
    let provider = try ExternalAccountCredentials(
      credentialSource: .programmatic(subjectTokenProvider: StaticSubjectProvider()),
      audience:
        "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/p/providers/pr",
      subjectTokenType: .idToken,
      quotaProjectID: "wif-imp-quota",
      serviceAccountImpersonation: .init(
        target: .principal("target@project.iam.gserviceaccount.com")
      ),
      httpClient: AuthHTTPClient(mock: mock)
    )

    guard case let .new(tag1, headers1) = try await provider.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for impersonated external account credentials")
      return
    }
    #expect(
      headers1 == [
        ("Authorization", "Bearer wif-imp-token-1"),
        ("x-goog-user-project", "wif-imp-quota"),
      ]
    )
    #expect(try await provider.headers(ifNoneMatch: tag1) == .notModified)
  }

  @Test func staticAccessTokenCredentialsReturnNotModifiedUntilExpired() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let timeSource = MockTimeSource(currentDate: now)
    let token = AccessToken(token: "static-1", expirationDate: now.addingTimeInterval(60))
    let config = AccessTokenConfig(token: token, timeSource: timeSource).with {
      $0.quotaProjectID = "static-quota"
    }
    let creds = try Credentials(configuration: .accessToken(config))

    guard case let .new(tag1, headers1) = try await creds.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for static access token")
      return
    }
    #expect(
      headers1 == [
        ("Authorization", "Bearer static-1"),
        ("x-goog-user-project", "static-quota"),
      ]
    )
    #expect(try await creds.headers(ifNoneMatch: tag1) == .notModified)

    // Once expired, passing the matching tag must still fail instead of returning .notModified.
    timeSource.advance(by: 61)
    let error = await #expect(throws: CredentialsError.self) {
      _ = try await creds.headers(ifNoneMatch: tag1)
    }
    #expect(error?._isRetryable == false)
  }

  @Test func customAccessTokenProviderReusesTagWhenUnchangedAndAdvancesOnRotation() async throws {
    let tokenA = AccessToken(token: "token-a")
    let tokenB = AccessToken(token: "token-b")
    let provider = RotatingAccessTokenProvider([tokenA, tokenA, tokenB, tokenB, tokenA])
    let creds = try Credentials(
      configuration: .accessToken(AccessTokenConfig(provider: provider))
    )

    guard case let .new(tag1, headers1) = try await creds.headers(ifNoneMatch: nil) else {
      Issue.record("Expected .new for initial token A")
      return
    }
    #expect(headers1 == [("Authorization", "Bearer token-a")])
    #expect(provider.callCount == 1)

    // Same token returned again -> provider is still invoked, but .notModified is returned.
    #expect(try await creds.headers(ifNoneMatch: tag1) == .notModified)
    #expect(provider.callCount == 2)

    // Rotation to token B -> advances EntityTag.
    guard case let .new(tag2, headers2) = try await creds.headers(ifNoneMatch: tag1) else {
      Issue.record("Expected .new after rotation to token B")
      return
    }
    #expect(headers2 == [("Authorization", "Bearer token-b")])
    #expect(tag2 != tag1)
    #expect(provider.callCount == 3)

    // Same token B -> .notModified.
    #expect(try await creds.headers(ifNoneMatch: tag2) == .notModified)
    #expect(provider.callCount == 4)

    // Rotating back to token A mints a fresh tag (never collides with tag1).
    guard case let .new(tag3, headers3) = try await creds.headers(ifNoneMatch: tag2) else {
      Issue.record("Expected .new after rotation back to token A")
      return
    }
    #expect(headers3 == [("Authorization", "Bearer token-a")])
    #expect(tag3 != tag1)
    #expect(tag3 != tag2)
    #expect(provider.callCount == 5)
  }

  @Test func unexpectedNotModifiedWithNilEntityTagThrowsPermanentCredentialsError() async throws {
    let broken = Credentials(credentialsProvider: BrokenNotModifiedProvider())

    let conditionalError = await #expect(throws: CredentialsError.self) {
      _ = try await broken.headers(ifNoneMatch: nil)
    }
    #expect(conditionalError?._isRetryable == false)

    let unconditionalError = await #expect(throws: CredentialsError.self) {
      _ = try await broken.headers()
    }
    #expect(unconditionalError?._isRetryable == false)
  }
}
