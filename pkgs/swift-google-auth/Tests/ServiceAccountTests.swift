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
import JWTKit

@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite("Service Account Key & Credentials Tests")
struct ServiceAccountTests {
  // Returns a mock Service Account JSON key string containing a statically embedded 2048-bit PKCS#8 RSA key for determinism.
  static func generateMockKeyJSON() throws -> Data {
    let json = """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "universe_domain": "test-universe-domain"
      }
      """
    return Data(json.utf8)
  }

  @Test("Service Account Key debug representation redacts the private key")
  func dataDebugRepresentation() throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)
    #expect(key.quotaProjectID == nil)
    let description = String(describing: key)
    let debugDescription = String(reflecting: key)
    #expect(description == debugDescription)
    #expect(!debugDescription.contains("MIIEvQIBADANBgkq"))
    #expect(debugDescription.contains("privateKey: \"[redacted]\""))
    #expect(debugDescription.contains("quotaProjectID: nil"))
    #expect(debugDescription.contains("universeDomain: \"test-universe-domain\""))

    let keyWithQuotaJSON = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "quota_project_id": "json-quota-proj"
      }
      """.utf8)
    let keyWithQuota = try JSONDecoder().decode(ServiceAccountData.self, from: keyWithQuotaJSON)
    #expect(keyWithQuota.quotaProjectID == "json-quota-proj")
    let quotaDescription = String(describing: keyWithQuota)
    let quotaDebugDescription = String(reflecting: keyWithQuota)
    #expect(quotaDescription == quotaDebugDescription)
    #expect(!quotaDebugDescription.contains("MIIEvQIBADANBgkq"))
    #expect(quotaDebugDescription.contains("privateKey: \"[redacted]\""))
    #expect(quotaDebugDescription.contains("quotaProjectID: \"json-quota-proj\""))
    #expect(quotaDebugDescription.contains("universeDomain: nil"))
  }

  @Test("Service Account Credentials returns standard headers successfully")
  func successWithoutQuotaProject() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let credentials = try ServiceAccountCredentials(keyJSON: mockKeyJSON)
    let headers = try await credentials.headers()
    let accessToken = try await credentials.accessToken()

    #expect(headers.count == 1)
    #expect(headers["Authorization"] == "Bearer \(accessToken.token)")
    #expect(!accessToken.token.isEmpty)
    #expect(accessToken.expirationDate != nil)
  }

  @Test("Service Account Credentials injects custom billing quota project header")
  func headersSuccessWithQuotaProject() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let credentials = try ServiceAccountCredentials(
      keyJSON: mockKeyJSON, quotaProjectID: "quota-proj-123")
    let headers = try await credentials.headers()

    #expect(headers.count == 2)
    #expect(headers["Authorization"]?.hasPrefix("Bearer ") == true)
    #expect(headers["x-goog-user-project"] == "quota-proj-123")
  }

  @Test("Service Account Credentials includes quota_project_id from key JSON when not overridden")
  func headersIncludesQuotaProjectFromKeyJSON() async throws {
    let keyJSON = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "quota_project_id": "sa-json-quota-proj"
      }
      """.utf8)

    let credentials = try ServiceAccountCredentials(keyJSON: keyJSON)
    let headers = try await credentials.headers()

    #expect(headers.count == 2)
    #expect(headers["Authorization"]?.hasPrefix("Bearer ") == true)
    #expect(headers.values(for: "x-goog-user-project") == ["sa-json-quota-proj"])
  }

  @Test("Service Account Credentials quotaProjectID parameter overrides key JSON quota_project_id")
  func headersQuotaProjectParameterOverridesKeyJSON() async throws {
    let keyJSON = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "quota_project_id": "sa-json-quota-proj"
      }
      """.utf8)

    let credentials = try ServiceAccountCredentials(
      keyJSON: keyJSON, quotaProjectID: "override-quota-proj")
    let headers = try await credentials.headers()

    #expect(headers.count == 2)
    #expect(headers["Authorization"]?.hasPrefix("Bearer ") == true)
    #expect(headers.values(for: "x-goog-user-project") == ["override-quota-proj"])
  }

  @Test("Service Account Credentials normalizes empty and null quota_project_id values")
  func headersNormalizesEmptyQuotaProjectStrings() async throws {
    let emptyJSONQuotaKey = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "quota_project_id": ""
      }
      """.utf8)

    let credsFromEmptyJSON = try ServiceAccountCredentials(keyJSON: emptyJSONQuotaKey)
    let headersFromEmptyJSON = try await credsFromEmptyJSON.headers()
    #expect(headersFromEmptyJSON["x-goog-user-project"] == nil)

    let credsWithBothEmpty = try ServiceAccountCredentials(
      keyJSON: emptyJSONQuotaKey, quotaProjectID: "")
    let headersWithBothEmpty = try await credsWithBothEmpty.headers()
    #expect(headersWithBothEmpty["x-goog-user-project"] == nil)

    let credsOverrideOverEmptyJSON = try ServiceAccountCredentials(
      keyJSON: emptyJSONQuotaKey, quotaProjectID: "override-proj")
    let headersOverrideOverEmptyJSON = try await credsOverrideOverEmptyJSON.headers()
    #expect(headersOverrideOverEmptyJSON.values(for: "x-goog-user-project") == ["override-proj"])

    let nonEmptyJSONQuotaKey = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "quota_project_id": "sa-json-quota-proj"
      }
      """.utf8)
    let credsEmptyParamFallsBackToJSON = try ServiceAccountCredentials(
      keyJSON: nonEmptyJSONQuotaKey, quotaProjectID: "")
    let headersEmptyParamFallsBackToJSON = try await credsEmptyParamFallsBackToJSON.headers()
    #expect(
      headersEmptyParamFallsBackToJSON.values(for: "x-goog-user-project") == ["sa-json-quota-proj"]
    )

    let nullJSONQuotaKey = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "quota_project_id": null
      }
      """.utf8)
    let credsFromNullJSON = try ServiceAccountCredentials(keyJSON: nullJSONQuotaKey)
    let headersFromNullJSON = try await credsFromNullJSON.headers()
    #expect(headersFromNullJSON["x-goog-user-project"] == nil)
  }

  @Test(
    "ServiceAccount initialization successfully accepts PKCS#1 private keys natively")
  func pkcs1KeyBuildSucceeds() async throws {
    let pkcs1PEM = """
      -----BEGIN RSA PRIVATE KEY-----
      MIIEowIBAAKCAQEAo5bIphEnhUMJwrj0fgIFfdMfFcCu45iwbiGcRQj+DNcCAhA3
      Yf5N/HXEeEhEs1npMzD2wx4v96eZ8KtItMJDtd1v1hUeoRmRK14zPABy28uIO1AS
      kRSdSkKAskTe8FuIOBBwih9w8JWefOIiBj2EgH2V80hukvTTdSn8ShZ17GuDp8eu
      E01Va181a1nqzWRddi1Jbok74IMvDLzyVzT+AmND1sPyqPOZjFaZihybVeheIKXk
      wg6vFiP1WHF2jI9pZ0wG9u4s16k7uSLRyG8N2ePMlzrr1nVWi5zQ+I8BPZbuXqwt
      v+hyZhpGswpiiNCOTvtfTEGEr1546XL4QqKIrwIDAQABAoIBAAzx55rMjLYM4f7Y
      p/A4tLqKNFGCV9SGxp9QZY9I8OGPOgdzxQ4qE33Ay/VAsr8GhF+apkw2XVFZn+Ld
      ivlSzgzcIvdr4GqbHVOzNpau6mfeKT+YTH/Sg8fWj1yL+qBGffcBxgYICuXe0RXM
      xyh7QbrxNSZ1OtrCKOGCmwY51McKcoz1iKsKdqGCor7g3ojNsK3kqIwtSbNslkbK
      IeNvuVcrJ4v9iNZwD88EwxOi5595dy5RzN88hJNSEBQ146LCSb4wlOKeO5bFVLUW
      p4kUSfzlkFdYHfh+W5e1yoW6JFyeAiYM9dnyZaPM650EWbUyDaq3S6iNtiMCNkvD
      QhbDWjECgYEA1Ng0H+dduEfs4snPwYKxzPF1bP4cLqRp8LLVTh7EggAwi4+r/kMg
      eDKVLIQ8RFj1C2OkNT+xOqPgSIdEE7kOs/yYvmGQhCkn4wbXB6SnX7f8E9bp4qsq
      1BQAi6Q74iBj9YphXkDi8gdSM0svX+o5JrSs92i/wk9EQsw6A7R9qb0CgYEAxMHy
      pe/BU6/GOneAOASwUb+Xp3rmMjjs1L5jnAwhREhFJYMqRu9n/7rgBtILnnKtsCUd
      kQzPl8x4Okem1AjRvTFS32EuwNIAby+Dii12xRPPLRsfgi2+Nr1w6wSFLAKGQpNf
      pZdL0NLCLlyA72PcRhihODX5rc33/ME7CTAu5NsCgYEApKvhKA3I5JpBG/UnV3/W
      L8lgIEM5apypmh/CB/6l6i5bYJ53YvBsXpJD930XY4mvjHA6yzfL1qKTE4oTkW7L
      gVUcl67EMHvm8C6Kjs9E7zlZPcA4k7X6HLqc8WzPJ9QHgiDd1B4/dyFS53xz2rFM
      JjYC3CeetKa/GS8Ic3VhA8ECgYBxQaLG2YdTAK7+IKNxm2FS7RICmb+/0PyiSSVV
      QbY0c9U5jpLbWhtnHM6vnmCJyEEqT3MBd3pXSp86DNx+2MTCPo4RfwNGgps1ZQg2
      lYz0TD7JG/+7E1GWeN1yqptthdZ6pBI+YySFA4w624xsP/MfdjX3ATrDTPgeSawN
      0epsWQKBgBKtcgcDMPmU6u5K4mDWP6UmGkx6Op6CltYMTLUztYcNnYGdSWe0koVD
      qKujOPHbJYqjTJxrkUltv/uzkG8wU/lDNLxnDki1LXk8A8rTDaTORzjNfpZmelJU
      Z9TAOg3RmWJPYvfJWUBWWwUBBe0VpDtwaOnyJzApHW/c49sDqvr7
      -----END RSA PRIVATE KEY-----
      """
    let escapedPEM = pkcs1PEM.replacingOccurrences(of: "\n", with: "\\n")

    let pkcs1KeyJSON = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(escapedPEM)",
        "client_email": "test-client-email@gserviceaccount.com",
        "universe_domain": "test-universe-domain"
      }
      """.utf8)

    let credentials = try ServiceAccountCredentials(keyJSON: pkcs1KeyJSON)
    do {
      let _ = try await credentials.headers()
    }
  }

  @Test(
    "JWS JWT Token assertion is generated successfully with correct RS256 headers and strict 3600s lifetime"
  )
  func pkcs8KeyGenerationSuccess() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let credentials = try ServiceAccountCredentials(keyJSON: mockKeyJSON)
    let headers = try await credentials.headers()

    guard let token = headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
    else {
      Issue.record("Authorization header missing")
      return
    }

    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)
    let privateKey = try Insecure.RSA.PrivateKey(pem: key.privateKey)
    let keys = JWTKeyCollection()
    await keys.add(rsa: privateKey, digestAlgorithm: .sha256)
    let decodedClaims = try await keys.verify(token, as: ServiceAccountClaims.self)

    #expect(decodedClaims.iss.value == "test-client-email@gserviceaccount.com")
    #expect(decodedClaims.sub.value == "test-client-email@gserviceaccount.com")
    #expect(decodedClaims.scope == "https://www.googleapis.com/auth/cloud-platform")
    #expect(
      decodedClaims.aud == nil, "Audience claim MUST be omitted/null when scopes are configured!")
    #expect(
      decodedClaims.exp.value.timeIntervalSince(decodedClaims.iat.value) == 3600,
      "JWT token claims expiration MUST be exactly 3600 seconds after iat!")
  }

  @Test("Access tokens are successfully cached in memory to prevent redundant regenerations")
  func tokenAndHeaderCaching() async throws {
    let clock = TestClock()
    let now = Date()
    let timeSource = MockTimeSource(currentDate: now)

    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()

    let provider = try ServiceAccountTokenProvider(
      key: try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)
    )
    let cache = TokenCache(
      provider: provider,
      clock: clock,
      timeSource: timeSource,
      normalRefreshSlack: .seconds(240),
      shortRefreshSlack: .seconds(10)
    )

    // First request triggers a fetch on provider
    let token1 = try await cache.token()
    #expect(!token1.token.isEmpty)

    // Wait for background loop to sleep
    await clock.sleeperWaiting()

    // Second request instantly returns cached token
    let token2 = try await cache.token()
    #expect(token2.token == token1.token)
  }

  @Test(
    "Service Account credentials initialization fails fast when given invalid private key PEM format"
  )
  func invalidKeySigningFailure() throws {
    let badKeyJSON = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "this-is-completely-invalid-garbage-pem-string",
        "client_email": "test-client-email@gserviceaccount.com",
        "universe_domain": "test-universe-domain"
      }
      """.utf8)

    #expect {
      _ = try ServiceAccountCredentials(keyJSON: badKeyJSON)
    } throws: { error in
      guard case CredentialsError.parseError = error else { return false }
      return true
    }
  }

  @Test("Service Account credentials initialization throws decoding error when given invalid JSON")
  func invalidJSONParsingFailure() async throws {
    let invalidJSON = Data("{ \"invalid\": \"json\" }".utf8)
    let error = #expect(throws: CredentialsError.self) {
      _ = try ServiceAccountCredentials(keyJSON: invalidJSON)
    }
    guard case .parseError = error else {
      Issue.record("Expected parseError, got \(error)")
      return
    }
  }

  @Test(
    "JWS assertion contains correct audience claim and omits scopes claim when configured with custom target audience"
  )
  func jwsAssertionWithAudience() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let customAud = "https://pubsub.googleapis.com/"
    let credentials = try ServiceAccountCredentials(
      keyJSON: mockKeyJSON, accessSpecifier: .audience(customAud))
    let headers = try await credentials.headers()

    guard let token = headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
    else {
      Issue.record("Authorization header missing")
      return
    }

    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)
    let privateKey = try Insecure.RSA.PrivateKey(pem: key.privateKey)
    let keys = JWTKeyCollection()
    await keys.add(rsa: privateKey, digestAlgorithm: .sha256)
    let decodedClaims = try await keys.verify(token, as: ServiceAccountClaims.self)

    #expect(decodedClaims.aud?.value.first == "https://pubsub.googleapis.com/")
    #expect(
      decodedClaims.scope == nil, "Scopes claim MUST be omitted/null when audience is configured!")
  }

  @Test(
    "JWS assertion contains space-separated scope claim and omits audience claim when configured with scopes list"
  )
  func jwsAssertionWithCustomScopes() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let credentials = try ServiceAccountCredentials(
      keyJSON: mockKeyJSON, accessSpecifier: .scopes(["scopeA", "scopeB"]))
    let headers = try await credentials.headers()

    guard let token = headers["Authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
    else {
      Issue.record("Authorization header missing")
      return
    }

    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)
    let privateKey = try Insecure.RSA.PrivateKey(pem: key.privateKey)
    let keys = JWTKeyCollection()
    await keys.add(rsa: privateKey, digestAlgorithm: .sha256)
    let decodedClaims = try await keys.verify(token, as: ServiceAccountClaims.self)

    #expect(decodedClaims.scope == "scopeA scopeB")
    #expect(
      decodedClaims.aud == nil, "Audience claim MUST be omitted/null when scopes are configured!")
  }

  @Test(
    "Service Account Token Provider defaults to cloud-platform scope when scopes array is empty")
  func defaultScopesWhenEmpty() throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)

    let provider = try ServiceAccountTokenProvider(key: key, accessSpecifier: .scopes([]))
    #expect(provider.scopes == ["https://www.googleapis.com/auth/cloud-platform"])
    #expect(provider.audience == nil)
  }

  @Test("Service Account Token Provider returns token with correct expiration date")
  func serviceAccountTokenVerifyExpiryTime() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)

    let mockDate = Date(timeIntervalSince1970: 1700000000)
    let timeSource = MockTimeSource(currentDate: mockDate)

    let provider = try ServiceAccountTokenProvider(key: key, timeSource: timeSource)
    let token = try await provider.fetchToken()

    // iat is now - 10s. exp is iat + 3600s.
    // So exp is now - 10s + 3600s = now + 3590s.
    let expectedExpiry = mockDate.addingTimeInterval(-10).addingTimeInterval(3600)

    #expect(
      token.expirationDate == expectedExpiry,
      "Expected expiration date \(expectedExpiry), got \(String(describing: token.expirationDate))")
  }

  @Test("Service Account Credentials resolves universe domain from JSON or override")
  func universeDomainResolution() async throws {
    let keyWithUniverse = try ServiceAccountTests.generateMockKeyJSON()
    let credsFromKey = try ServiceAccountCredentials(keyJSON: keyWithUniverse)
    #expect(try await credsFromKey.universeDomain().rawValue == "test-universe-domain")

    let credsWithOverride = try ServiceAccountCredentials(
      keyJSON: keyWithUniverse, universeDomain: "override.universe.com")
    #expect(try await credsWithOverride.universeDomain().rawValue == "override.universe.com")

    let credsWithEmptyOverride = try ServiceAccountCredentials(
      keyJSON: keyWithUniverse, universeDomain: "")
    #expect(try await credsWithEmptyOverride.universeDomain().rawValue == "test-universe-domain")

    let keyWithoutUniverse = Data(
      """
      {
        "type": "service_account",
        "project_id": "test-project-id",
        "private_key_id": "test-private-key-id",
        "private_key": "\(TestKeys.escapedPKCS8PEM)",
        "client_email": "test-client-email@gserviceaccount.com"
      }
      """.utf8)
    let credsDefault = try ServiceAccountCredentials(keyJSON: keyWithoutUniverse)
    #expect(try await credsDefault.universeDomain() == .default)

    let credsEmptyParamAndNoJSONUniverse = try ServiceAccountCredentials(
      keyJSON: keyWithoutUniverse, universeDomain: "")
    #expect(try await credsEmptyParamAndNoJSONUniverse.universeDomain() == .default)
  }

  @Test(
    "Service Account Token Provider propagates CancellationError without converting to parseError")
  func cancellationPropagatesUnwrapped() async throws {
    let mockKeyJSON = try ServiceAccountTests.generateMockKeyJSON()
    let key = try JSONDecoder().decode(ServiceAccountData.self, from: mockKeyJSON)
    let provider = try ServiceAccountTokenProvider(key: key)

    let cancelledTask = Task { () throws -> AccessToken in
      while !Task.isCancelled {
        await Task.yield()
      }
      return try await provider.fetchToken()
    }
    cancelledTask.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }

    // Subsequent non-cancelled call succeeds normally.
    let token = try await provider.fetchToken()
    #expect(!token.token.isEmpty)
  }
}
