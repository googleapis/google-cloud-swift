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

@Suite struct AuthServiceEndpointTests {
  @Test func resolvesServiceEndpointsInUniverseDomain() throws {
    let custom = _UniverseDomain("apis-tpclp.goog")

    #expect(
      try AuthServiceEndpoint.service("sts", path: "/v1/token")
        .resolve(universeDomain: custom).absoluteString
        == "https://sts.apis-tpclp.goog/v1/token"
    )

    #expect(
      try AuthServiceEndpoint.service(
        "iamcredentials",
        path: "v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
      ).resolve(universeDomain: custom).absoluteString
        == "https://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
    )

    // Preserves case sensitivity in valid mixed-case universe domains.
    let upperUniverse = _UniverseDomain("MY-UNIVERSE.COM")
    #expect(
      try AuthServiceEndpoint.service("sts", path: "/v1/token")
        .resolve(universeDomain: upperUniverse).absoluteString
        == "https://sts.MY-UNIVERSE.COM/v1/token"
    )
  }

  @Test(arguments: [
    "",
    ".googleapis.com",
    "googleapis.com.",
    "a..b.com",
    "-evil.com",
    "evil-.com",
    "\(String(repeating: "a", count: 64)).com",
    "evil.com;x=1",
    "evil.com+1",
    "evil.com:8443",
    "evil.com/extra",
    "user@evil.com",
    "evil.com?x=1",
    "evil.com#frag",
    "evil.com%0D%0AX-Injected%3A%201",
    "evil.com%2Fextra",
    "evil.com%3A8443",
    "user%40evil.com",
  ])
  func rejectsMalformedUniverseDomain(malformed: String) {
    let domain = _UniverseDomain(malformed)
    let error = #expect(throws: CredentialsError.self) {
      _ = try AuthServiceEndpoint.service("sts", path: "/v1/token").resolve(universeDomain: domain)
    }
    guard case .parseError(let detail) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(detail.contains("universe_domain"))
  }

  @Test(arguments: [
    "",
    "a.b",
    "bad/service",
    "-sts",
    "sts-",
    String(repeating: "s", count: 64),
  ])
  func rejectsInvalidServiceLabel(service: String) {
    #expect(throws: CredentialsError.self) {
      _ = try AuthServiceEndpoint.service(service, path: "/v1/token").resolve(
        universeDomain: .default
      )
    }
  }

  @Test(arguments: [
    "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken?x=1",
    "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken#frag",
  ])
  func encodesReservedDelimitersInPath(path: String) throws {
    let url = try AuthServiceEndpoint.service("iamcredentials", path: path).resolve(
      universeDomain: .default
    )
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.query == nil)
    #expect(components.fragment == nil)
    #expect(components.path == path)
  }

  @Test(arguments: [
    "https://oauth2.googleapis.com/token",
    "https://www.googleapis.com/oauth2/v4/token",
    "https://sts.us-east1.googleapis.com/v1/token",
    "https://sts.us-central1.rep.apis-tpclp.goog/v1/token",
    "https://content-sts.us-central1.rep.apis-tpclp.goog/v1/token",
    "https://us-central1-sts.apis-tpclp.goog/v1/token",
    "https://private.apis-tpclp.goog/v1/token",
    "https://www.corp.example.com/oauth/token",
    "https://private.corp.example.com/token?foo=bar",
    "https://localhost:8443/token",
    "https://[::1]:8443/token",
    "HTTPS://oauth2.googleapis.com/token",
  ])
  func acceptsValidFixedHTTPSURLsVerbatim(rawURL: String) throws {
    let fixed = try AuthServiceEndpoint.fixed(rawURL, settingName: "token_uri")
    #expect(try fixed.resolve(universeDomain: .default).absoluteString == rawURL)
  }

  @Test(arguments: [
    "",
    "http://oauth2.googleapis.com/token",
    "ftp://sts.googleapis.com/v1/token",
    "//sts.googleapis.com/v1/token",
    "https:///v1/token",
    "https://[]/v1/token",
    "https://user:pass@oauth2.googleapis.com/token",
    "https://oauth2.googleapis.com/token#frag",
    "https://oauth2.googleapis.com/token#",
    "https://evil.com%0D%0AX-Injected%3A%201/token",
    "https://evil%2Fsts.googleapis.com/v1/token",
  ])
  func rejectsStructurallyInvalidOrNonHTTPSFixedURLs(rawURL: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try AuthServiceEndpoint.fixed(rawURL, settingName: "token_uri")
    }
    guard case .parseError(let detail) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(detail.contains("Invalid token_uri"))
  }

  @Test(arguments: [
    "https://iamcredentials.apis-tpclp.goog",
    "https://iamcredentials.apis-tpclp.goog/",
    "https://iamcredentials.apis-tpclp.goog/v1/test?foo=bar",
    "https://iamcredentials.apis-tpclp.goog/v1/test?",
  ])
  func enforcesNonRootPathAndNoQueryWhenRequested(rawURL: String) {
    #expect(throws: CredentialsError.self) {
      _ = try AuthServiceEndpoint.fixed(
        rawURL,
        settingName: "service_account_impersonation_url",
        requireNonRootPath: true,
        allowQuery: false
      )
    }
  }

  @Test func resolvesRelativeURLWithBaseAndRejectsBareRelativeURL() throws {
    let base = try #require(URL(string: "https://sts.corp.example.com"))
    let resolvedRelative = try #require(URL(string: "/v1/token", relativeTo: base))
    let fixedRelative = try AuthServiceEndpoint.fixed(
      resolvedRelative.absoluteString,
      settingName: "token_url"
    )
    #expect(
      try fixedRelative.resolve(universeDomain: .default).absoluteString
        == "https://sts.corp.example.com/v1/token"
    )

    let bareRelative = try #require(URL(string: "/v1/token"))
    #expect(throws: CredentialsError.self) {
      _ = try AuthServiceEndpoint.fixed(bareRelative.absoluteString, settingName: "token_url")
    }
  }

  @Test func serviceSubstitutesUniverseWhileFixedStaysVerbatim() throws {
    let serviceEndpoint = AuthServiceEndpoint.service(
      "iamcredentials",
      path: "/v1/test:generateAccessToken"
    )
    let customUniverse = _UniverseDomain("apis-tpclp.goog")
    #expect(
      try serviceEndpoint.resolve(universeDomain: .default).absoluteString
        == "https://iamcredentials.googleapis.com/v1/test:generateAccessToken"
    )
    #expect(
      try serviceEndpoint.resolve(universeDomain: customUniverse).absoluteString
        == "https://iamcredentials.apis-tpclp.goog/v1/test:generateAccessToken"
    )

    let fixedEndpoint = try AuthServiceEndpoint.fixed(
      "https://iamcredentials.googleapis.com/v1/test:generateAccessToken",
      settingName: "service_account_impersonation_url",
      requireNonRootPath: true,
      allowQuery: false
    )
    #expect(
      try fixedEndpoint.resolve(universeDomain: customUniverse).absoluteString
        == "https://iamcredentials.googleapis.com/v1/test:generateAccessToken"
    )
  }
}
