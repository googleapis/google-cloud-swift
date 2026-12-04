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

@Suite struct EndpointTemplateTests {
  @Test func resolvesOriginAndPathTemplatesInUniverseDomain() throws {
    let custom = _UniverseDomain("apis-tpclp.goog")

    let originTemplate = _EndpointTemplate(service: "storage")
    #expect(
      originTemplate.resolveURL(in: .default)?.absoluteString == "https://storage.googleapis.com")
    #expect(
      originTemplate.resolveURL(in: custom)?.absoluteString == "https://storage.apis-tpclp.goog")

    let stsTemplate = _EndpointTemplate(service: "sts", path: "/v1/token")
    #expect(
      try stsTemplate.url(in: custom).absoluteString == "https://sts.apis-tpclp.goog/v1/token")

    let iamTemplate = _EndpointTemplate(
      service: "iamcredentials",
      path: "v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
    )
    #expect(
      try iamTemplate.url(in: custom).absoluteString
        == "https://iamcredentials.apis-tpclp.goog/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken"
    )

    let httpPortTemplate = _EndpointTemplate(scheme: "HTTP", service: "example", port: 8443)
    #expect(httpPortTemplate.scheme == "http")
    #expect(
      httpPortTemplate.resolveURL(in: custom)?.absoluteString
        == "http://example.apis-tpclp.goog:8443"
    )
  }

  @Test(arguments: [
    "",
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
    let template = _EndpointTemplate(service: "sts", path: "/v1/token")
    let domain = _UniverseDomain(malformed)
    #expect(template.resolveComponents(in: domain) == nil)
    let error = #expect(throws: CredentialsError.self) {
      _ = try template.url(in: domain)
    }
    guard case .parseError(let detail) = error else {
      Issue.record("Expected CredentialsError.parseError, got \(String(describing: error))")
      return
    }
    #expect(detail.contains("universe_domain"))
  }

  @Test(arguments: [
    ("https", ""),
    ("https", "a.b"),
    ("https", "bad/service"),
    ("ftp", "sts"),
    ("", "sts"),
  ])
  func rejectsInvalidSchemeOrService(scheme: String, service: String) {
    let template = _EndpointTemplate(scheme: scheme, service: service)
    #expect(template.resolveComponents(in: .default) == nil)
  }

  @Test(arguments: [
    "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken?x=1",
    "/v1/projects/-/serviceAccounts/sa@proj.iam.gserviceaccount.com:generateAccessToken#frag",
  ])
  func encodesReservedDelimitersInPath(path: String) throws {
    let template = _EndpointTemplate(service: "iamcredentials", path: path)
    let url = try template.url(in: .default)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.query == nil)
    #expect(components.fragment == nil)
    #expect(components.path == path)
  }
}

@Suite struct FixedAuthURLTests {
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
  ])
  func acceptsValidHTTPSURLsVerbatim(rawURL: String) throws {
    let fixed = try FixedAuthURL(rawURL, settingName: "token_uri")
    #expect(fixed.url.absoluteString == rawURL)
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
  ])
  func rejectsStructurallyInvalidOrNonHTTPSURLs(rawURL: String) {
    let error = #expect(throws: CredentialsError.self) {
      _ = try FixedAuthURL(rawURL, settingName: "token_uri")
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
  ])
  func enforcesNonRootPathAndNoQueryWhenRequested(rawURL: String) {
    #expect(throws: CredentialsError.self) {
      _ = try FixedAuthURL(
        rawURL,
        settingName: "service_account_impersonation_url",
        requireNonRootPath: true,
        allowQuery: false
      )
    }
  }
}

@Suite struct AuthServiceEndpointTests {
  @Test func templateSubstitutesUniverseWhileFixedStaysVerbatim() throws {
    let templateEndpoint = AuthServiceEndpoint.template(
      _EndpointTemplate(service: "iamcredentials", path: "/v1/test:generateAccessToken")
    )
    let customUniverse = _UniverseDomain("apis-tpclp.goog")
    #expect(
      try templateEndpoint.resolveURL(in: .default).absoluteString
        == "https://iamcredentials.googleapis.com/v1/test:generateAccessToken"
    )
    #expect(
      try templateEndpoint.resolveURL(in: customUniverse).absoluteString
        == "https://iamcredentials.apis-tpclp.goog/v1/test:generateAccessToken"
    )

    let fixedURL = try FixedAuthURL(
      "https://iamcredentials.googleapis.com/v1/test:generateAccessToken",
      settingName: "service_account_impersonation_url",
      requireNonRootPath: true,
      allowQuery: false
    )
    let fixedEndpoint = AuthServiceEndpoint.fixed(fixedURL)
    #expect(
      try fixedEndpoint.resolveURL(in: customUniverse).absoluteString
        == "https://iamcredentials.googleapis.com/v1/test:generateAccessToken"
    )
  }
}
