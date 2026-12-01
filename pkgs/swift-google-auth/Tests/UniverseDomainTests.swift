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
    #expect(_UniverseDomain.resolveAuth(nil, "") == .default)
    #expect(
      _UniverseDomain.resolveAuth("", "key.universe.com")
        == _UniverseDomain("key.universe.com"))
    #expect(
      _UniverseDomain.resolveAuth("override.universe.com", "key.universe.com")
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

  @Test func serviceURLConstructsValidEndpoints() throws {
    let custom = _UniverseDomain("apis-tpclp.goog")
    let stsURL = try custom.serviceURL(service: "sts", path: "/v1/token")
    #expect(stsURL.absoluteString == "https://sts.apis-tpclp.goog/v1/token")

    let iamURL = try custom.serviceURL(
      service: "iamcredentials",
      path: "v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
    )
    #expect(
      iamURL.absoluteString
        == "https://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
    )
  }

  @Test(arguments: [
    "",
    "evil.com:8443",
    "evil.com/extra",
    "user@evil.com",
    "evil.com?x=1",
    "evil.com#frag",
  ])
  func serviceURLRejectsMalformedUniverseDomain(malformed: String) {
    let domain = _UniverseDomain(malformed)
    let error = #expect(throws: CredentialsError.self) {
      _ = try domain.serviceURL(service: "sts", path: "/v1/token")
    }
    guard case .parseError(let detail) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(detail.contains("universe_domain"))
  }

  @Test(arguments: [
    "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken?x=1",
    "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken#frag",
  ])
  func serviceURLEncodesReservedDelimitersInPath(path: String) throws {
    let url = try _UniverseDomain.default.serviceURL(service: "iamcredentials", path: path)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.query == nil)
    #expect(components.fragment == nil)
    #expect(components.path == path)
  }

  @Test func equalityIsExactCaseSensitive() {
    let custom = _UniverseDomain("my-universe.com")
    let same = _UniverseDomain("my-universe.com")
    let upper = _UniverseDomain("MY-UNIVERSE.COM")

    #expect(custom == same)
    #expect(custom != upper)
    #expect(custom != .default)
  }

  @Test func validateServiceEndpointHostCoversAllPatternsAndEdgeCases() throws {
    let tpc = _UniverseDomain("apis-tpclp.goog")
    let gdu = _UniverseDomain.default

    // Accepted hosts in custom universe (global, REP regional, purpose-regional, locational, PSC/custom proxy, loopback).
    for validTPCHost in [
      "sts.apis-tpclp.goog",
      "STS.apis-tpclp.goog",
      "STS.APIS-TPCLP.GOOG",
      "sts.us-central1.rep.apis-tpclp.goog",
      "STS.US-CENTRAL1.REP.apis-tpclp.goog",
      "content-sts.us-central1.rep.apis-tpclp.goog",
      "us-central1-sts.apis-tpclp.goog",
      "US-CENTRAL1-STS.apis-tpclp.goog",
      "US-CENTRAL1-STS.APIS-TPCLP.GOOG",
      "sts-psc.apis-tpclp.goog",
      "my-psc.p.apis-tpclp.goog",
      "private.apis-tpclp.goog",
      "PRIVATE.APIS-TPCLP.GOOG",
      "restricted.apis-tpclp.goog",
      "localhost",
      "127.0.0.1",
      "[::1]",
    ] {
      try tpc.validateServiceEndpointHost(validTPCHost, service: "sts", settingName: "token_url")
    }

    // Accepted hosts in default universe (including GDU regional `<service>.<region>.googleapis.com`).
    for validGDUHost in [
      "sts.googleapis.com",
      "STS.GOOGLEAPIS.COM",
      "sts.us-east1.googleapis.com",
      "sts.us-central1.rep.googleapis.com",
      "content-sts.us-central1.rep.googleapis.com",
      "us-central1-sts.googleapis.com",
      "private.googleapis.com",
      "my-psc.p.googleapis.com",
      "sts-proxy.corp.example.com",
    ] {
      try gdu.validateServiceEndpointHost(validGDUHost, service: "sts", settingName: "token_url")
    }

    // Rejected hosts in custom universe (cross-universe gateways/PSC, non-STS universe services/buckets,
    // and non-REP single-label regional patterns).
    for rejectedTPCHost in [
      "",
      "[]",
      "sts.googleapis.com",
      "sts.us-east1.apis-tpclp.goog",
      "sts..rep.apis-tpclp.goog",
      "content-sts.us-central1.rep.apis-s3ns.fr",
      "us-central1-sts.googleapis.com",
      "-sts.apis-tpclp.goog",
      "attacker-bucket.storage.apis-tpclp.goog",
      "storage.apis-tpclp.goog",
      "evil.sts.apis-tpclp.goog",
      "private.googleapis.com",
      "private.apis-s3ns.fr",
      "restricted.apis-s3ns.fr",
      "www.apis-s3ns.fr",
      "my-psc.p.apis-s3ns.fr",
      ".p.apis-tpclp.goog",
      "..p.apis-tpclp.goog",
      "a..p.apis-tpclp.goog",
      ".a.p.apis-tpclp.goog",
      "sts.mtls.apis-s3ns.fr",
    ] {
      #expect(throws: CredentialsError.self) {
        try tpc.validateServiceEndpointHost(
          rejectedTPCHost,
          service: "sts",
          settingName: "token_url"
        )
      }
    }

    // Rejected hosts in default universe (cross-universe gateways/PSC and non-STS universe services/buckets).
    for rejectedGDUHost in [
      "sts.apis-tpclp.goog",
      "us-central1-sts.apis-tpclp.goog",
      "content-sts.us-central1.rep.apis-tpclp.goog",
      "attacker-bucket.storage.googleapis.com",
      "storage.googleapis.com",
      "evil.sts.googleapis.com",
      "private.apis-tpclp.goog",
      "restricted.apis-tpclp.goog",
      "www.apis-tpclp.goog",
      "my-psc.p.apis-tpclp.goog",
      "sts.mtls.apis-tpclp.goog",
      "-sts.googleapis.com",
    ] {
      #expect(throws: CredentialsError.self) {
        try gdu.validateServiceEndpointHost(
          rejectedGDUHost,
          service: "sts",
          settingName: "token_url"
        )
      }
    }

    // Strict mode (`allowCustomHosts: false`) rejects third-party and non-service universe hosts
    // (such as `{bucket}.storage.<universe>` and `iamcredentials-psc.<universe>`) while allowing loopback & service hosts.
    try gdu.validateServiceEndpointHost(
      "localhost",
      service: "iamcredentials",
      settingName: "service_account_impersonation_url",
      allowCustomHosts: false
    )
    for rejectedStrictHost in [
      "attacker.example",
      "attacker-bucket.storage.googleapis.com",
      "storage.googleapis.com",
      "iamcredentials-psc.googleapis.com",
    ] {
      #expect(throws: CredentialsError.self) {
        try gdu.validateServiceEndpointHost(
          rejectedStrictHost,
          service: "iamcredentials",
          settingName: "service_account_impersonation_url",
          allowCustomHosts: false
        )
      }
    }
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

  @Test(arguments: [
    // `nil` override falls back to `serviceURL` with no `Host` override.
    (
      universe: "apis-tpclp.goog",
      override: nil as String?,
      service: "sts",
      defaultPath: "/v1/token",
      allowCustomHosts: true,
      wantURL: "https://sts.apis-tpclp.goog/v1/token",
      wantHostHeader: nil as String?
    ),
    // Valid override with query allowed succeeds when `allowQuery: true`.
    (
      universe: "apis-tpclp.goog",
      override: "https://sts.apis-tpclp.goog/v1/token?foo=bar",
      service: "sts",
      defaultPath: "/v1/token",
      allowCustomHosts: true,
      wantURL: "https://sts.apis-tpclp.goog/v1/token?foo=bar",
      wantHostHeader: nil
    ),
    // Shared gateway override returns `<service>.<universeDomain>` as `hostHeader`.
    (
      universe: "apis-tpclp.goog",
      override: "https://private.apis-tpclp.goog/v1/token",
      service: "sts",
      defaultPath: "/v1/token",
      allowCustomHosts: false,
      wantURL: "https://private.apis-tpclp.goog/v1/token",
      wantHostHeader: "sts.apis-tpclp.goog"
    ),
    // Legacy `www.googleapis.com` does not rewrite `Host` to `oauth2.googleapis.com`.
    (
      universe: "googleapis.com",
      override: "https://www.googleapis.com/oauth2/v4/token",
      service: "oauth2",
      defaultPath: "/token",
      allowCustomHosts: false,
      wantURL: "https://www.googleapis.com/oauth2/v4/token",
      wantHostHeader: nil
    ),
    // Mixed-case universe matches DNS-lowercased/uppercased hosts and preserves `rawValue` casing in `hostHeader`.
    (
      universe: "My-Universe.com",
      override: "https://sts.my-universe.com/v1/token",
      service: "sts",
      defaultPath: "/v1/token",
      allowCustomHosts: false,
      wantURL: "https://sts.my-universe.com/v1/token",
      wantHostHeader: nil
    ),
    (
      universe: "My-Universe.com",
      override: "https://STS.MY-UNIVERSE.COM/v1/token",
      service: "sts",
      defaultPath: "/v1/token",
      allowCustomHosts: false,
      wantURL: "https://STS.MY-UNIVERSE.COM/v1/token",
      wantHostHeader: nil
    ),
    (
      universe: "My-Universe.com",
      override: "https://private.my-universe.com/v1/token",
      service: "sts",
      defaultPath: "/v1/token",
      allowCustomHosts: false,
      wantURL: "https://private.my-universe.com/v1/token",
      wantHostHeader: "sts.My-Universe.com"
    ),
  ])
  func resolveServiceEndpointSuccess(
    universe: String,
    override: String?,
    service: String,
    defaultPath: String,
    allowCustomHosts: Bool,
    wantURL: String,
    wantHostHeader: String?
  ) throws {
    let endpoint = try _UniverseDomain(universe).resolveServiceEndpoint(
      override: override,
      service: service,
      defaultPath: defaultPath,
      settingName: "tokenURL",
      allowCustomHosts: allowCustomHosts
    )
    #expect(endpoint.url.absoluteString == wantURL)
    #expect(endpoint.hostHeader == wantHostHeader)
  }

  @Test(arguments: [
    "https://iamcredentials.apis-tpclp.goog",
    "https://iamcredentials.apis-tpclp.goog/",
    "https://iamcredentials.apis-tpclp.goog/v1/test?foo=bar",
    "https://[]/v1/test",
  ])
  func validateServiceEndpointRejectsStrictURLs(rawURL: String) {
    let tpc = _UniverseDomain("apis-tpclp.goog")
    #expect(throws: CredentialsError.self) {
      _ = try tpc.validateServiceEndpoint(
        rawURL,
        service: "iamcredentials",
        settingName: "service_account_impersonation_url",
        requireNonRootPath: true,
        allowQuery: false
      )
    }
  }

  @Test func validateServiceEndpointHostRejectsEmptyUniverseDomain() {
    #expect(throws: CredentialsError.self) {
      try _UniverseDomain("").validateServiceEndpointHost(
        "sts.",
        service: "sts",
        settingName: "tokenURL"
      )
    }
  }
}
