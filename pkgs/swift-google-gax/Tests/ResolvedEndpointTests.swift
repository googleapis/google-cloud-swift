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

@_spi(GoogleCloudInternal) import GoogleAuth
@_spi(GoogleCloudInternal) @testable import GoogleGax

@Suite struct ResolvedEndpointTests {
  @Test(arguments: [
    ("http://www.googleapis.com", "test.googleapis.com"),
    ("http://private.googleapis.com", "test.googleapis.com"),
    ("http://restricted.googleapis.com", "test.googleapis.com"),
    ("http://test-my-private-ep.p.googleapis.com", "test.googleapis.com"),
    ("https://us-central1-test.googleapis.com", "us-central1-test.googleapis.com"),
    ("https://us-central1-wrong.googleapis.com", "test.googleapis.com"),
    ("https://us-central1test.googleapis.com", "test.googleapis.com"),
    ("https://-test.googleapis.com", "test.googleapis.com"),
    ("https://test.us-central1.rep.googleapis.com", "test.us-central1.rep.googleapis.com"),
    ("https://test.my-universe-domain.com", "test.my-universe-domain.com"),
    ("localhost:5678", "localhost"),
    ("https://localhost:5678", "localhost"),
  ]) func headerSuccess(input: String, want: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: input,
      defaultEndpoint: "https://test.googleapis.com",
      allowsBareHost: true
    )
    #expect(resolved.hostHeader == want)
  }

  @Test(arguments: [
    ("https://service.googleapis.com", "service.googleapis.com"),
    ("http://service.googleapis.com", "service.googleapis.com"),
    ("https://example.googleapis.com/", "example.googleapis.com"),
    ("http://example.googleapis.com/", "example.googleapis.com"),
    ("test.googleapis.com", "test.googleapis.com"),
    ("localhost:5678", "localhost"),
    ("https://localhost:5678", "localhost"),
  ]) func headerDefault(input: String, want: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: nil,
      defaultEndpoint: input,
      allowsBareHost: true
    )
    #expect(resolved.hostHeader == want)
  }

  @Test(arguments: [
    ("http://www.my-custom-universe.com", "test.my-custom-universe.com"),
    ("https://test.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://private.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://restricted.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://test-my-private-ep.p.my-custom-universe.com", "test.my-custom-universe.com"),
    ("https://us-central1-test.my-custom-universe.com", "us-central1-test.my-custom-universe.com"),
    (
      "https://test.us-central1.rep.my-custom-universe.com",
      "test.us-central1.rep.my-custom-universe.com"
    ),
    ("https://www.googleapis.com", "test.googleapis.com"),
    ("https://private.googleapis.com", "test.googleapis.com"),
    ("https://restricted.googleapis.com", "test.googleapis.com"),
    ("https://test.googleapis.com", "test.googleapis.com"),
    ("https://us-central1-test.googleapis.com", "us-central1-test.googleapis.com"),
  ]) func headerUniverseDomain(input: String, want: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: input,
      defaultEndpoint: "https://test.googleapis.com",
      universeDomain: _UniverseDomain("my-custom-universe.com"),
      allowsBareHost: true
    )
    #expect(resolved.hostHeader == want)
  }

  @Test(arguments: [
    ("http://www.googleapis.com", "test.googleapis.com"),
    ("http://private.googleapis.com", "test.googleapis.com"),
    ("http://restricted.googleapis.com", "test.googleapis.com"),
    ("http://test-my-private-ep.p.googleapis.com", "test.googleapis.com"),
    ("https://us-central1-test.googleapis.com", "us-central1-test.googleapis.com"),
    ("https://us-central1-wrong.googleapis.com", "test.googleapis.com"),
    ("https://us-central1test.googleapis.com", "test.googleapis.com"),
    ("https://-test.googleapis.com", "test.googleapis.com"),
    ("https://test.us-central1.rep.googleapis.com", "test.us-central1.rep.googleapis.com"),
    ("https://test.my-universe-domain.com", "test.my-universe-domain.com"),
    ("localhost:5678", "localhost:5678"),
    ("http://localhost:5678", "localhost:5678"),
  ]) func authoritySuccess(input: String, want: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: input,
      defaultEndpoint: "https://test.googleapis.com",
      allowsBareHost: true
    )
    #expect(resolved.authority == want)
  }

  @Test(arguments: [
    ("https://service.googleapis.com", "service.googleapis.com"),
    ("http://service.googleapis.com", "service.googleapis.com"),
    ("https://example.googleapis.com/", "example.googleapis.com"),
    ("http://example.googleapis.com/", "example.googleapis.com"),
    ("test.googleapis.com", "test.googleapis.com"),
    ("https://localhost:5678", "localhost:5678"),
    ("http://localhost:5678", "localhost:5678"),
  ]) func authorityDefault(input: String, want: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: nil,
      defaultEndpoint: input,
      allowsBareHost: true
    )
    #expect(resolved.authority == want)
  }

  @Test(arguments: [
    ("http://www.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://private.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://restricted.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://test-my-private-ep.p.my-custom-universe.com", "test.my-custom-universe.com"),
    ("https://us-central1-test.my-custom-universe.com", "us-central1-test.my-custom-universe.com"),
    (
      "https://test.us-central1.rep.my-custom-universe.com",
      "test.us-central1.rep.my-custom-universe.com"
    ),
  ]) func authorityUniverseDomain(input: String, want: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: input,
      defaultEndpoint: "https://test.googleapis.com",
      universeDomain: _UniverseDomain("my-custom-universe.com"),
      allowsBareHost: true
    )
    #expect(resolved.authority == want)
  }

  @Test func errors() {
    #expect(throws: ClientError.self) {
      _ = try _ResolvedEndpoint.resolve(
        endpoint: "https:///a/b/c",
        defaultEndpoint: "https://test.googleapis.com"
      )
    }

    #expect(throws: ClientError.self) {
      _ = try _ResolvedEndpoint.resolve(
        endpoint: "/a/b/c",
        defaultEndpoint: "https://test.googleapis.com",
        allowsBareHost: true
      )
    }

    #expect(throws: ClientError.self) {
      _ = try _ResolvedEndpoint.resolve(
        endpoint: "localhost:5678",
        defaultEndpoint: "https://test.googleapis.com",
        allowsBareHost: false
      )
    }

    #expect(throws: ClientError.self) {
      _ = try _ResolvedEndpoint.resolve(
        endpoint: nil,
        defaultEndpoint: "https:///"
      )
    }
  }

  @Test func endpointResolutionWithUniverseDomain() throws {
    let defaultUniverse = try _ResolvedEndpoint.resolve(
      endpoint: nil,
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: .default
    )
    #expect(defaultUniverse.universeDomain == .default)
    #expect(defaultUniverse.baseURL.string == "https://example.googleapis.com")
    #expect(defaultUniverse.service == "example")
    #expect(defaultUniverse.isSecure == true)
    #expect(defaultUniverse.port == 443)

    let customUniverse = try _ResolvedEndpoint.resolve(
      endpoint: nil,
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: _UniverseDomain("my-universe.com")
    )
    #expect(customUniverse.universeDomain == _UniverseDomain("my-universe.com"))
    #expect(customUniverse.baseURL.string == "https://example.my-universe.com")
    #expect(customUniverse.host == "example.my-universe.com")
    #expect(customUniverse.hostHeader == "example.my-universe.com")
    #expect(customUniverse.authority == "example.my-universe.com")

    let bareHostUniverse = try _ResolvedEndpoint.resolve(
      endpoint: nil,
      defaultEndpoint: "example.googleapis.com",
      universeDomain: _UniverseDomain("my-universe.com"),
      allowsBareHost: true
    )
    #expect(bareHostUniverse.baseURL.string == "https://example.my-universe.com")
    #expect(bareHostUniverse.authority == "example.my-universe.com")

    let customOverride = try _ResolvedEndpoint.resolve(
      endpoint: "http://custom.endpoint.com",
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: _UniverseDomain("my-universe.com")
    )
    #expect(customOverride.baseURL.string == "http://custom.endpoint.com")
    #expect(customOverride.isSecure == false)
    #expect(customOverride.port == 80)

    let localhostDefault = try _ResolvedEndpoint.resolve(
      endpoint: nil,
      defaultEndpoint: "http://localhost:8080",
      universeDomain: _UniverseDomain("my-universe.com")
    )
    #expect(localhostDefault.baseURL.string == "http://localhost:8080")
    #expect(localhostDefault.service == nil)

    let error = #expect(throws: ClientError.self) {
      _ = try _ResolvedEndpoint.resolve(
        endpoint: nil,
        defaultEndpoint: "https://example.googleapis.com",
        universeDomain: _UniverseDomain("invalid/domain")
      )
    }
    guard case .invalidEndpoint(let msg) = error else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: error))")
      return
    }
    #expect(msg == "example.invalid/domain")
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
  func rejectsInvalidUniverseDomain(badUniverse: String) {
    #expect(throws: ClientError.self) {
      _ = try _ResolvedEndpoint.resolve(
        endpoint: nil,
        defaultEndpoint: "https://example.googleapis.com",
        universeDomain: _UniverseDomain(badUniverse)
      )
    }
  }

  @Test(arguments: [
    // Default global endpoint -> global and regional hosts in same universe
    (
      endpoint: nil as String?,
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://example.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://us-central1-example.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://us-central1-example.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "us-central1-example.googleapis.com"
    ),
    // Custom universe default endpoint -> global and regional hosts in custom universe
    (
      endpoint: nil,
      universeDomain: "my-universe.com",
      uri: "https://example.my-universe.com/upload/v1/items?upload_id=1",
      wantURL: "https://example.my-universe.com/upload/v1/items?upload_id=1",
      wantHost: "example.my-universe.com"
    ),
    (
      endpoint: nil,
      universeDomain: "my-universe.com",
      uri: "https://example.us-central1.rep.my-universe.com/upload/v1/items?upload_id=1",
      wantURL: "https://example.us-central1.rep.my-universe.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.my-universe.com"
    ),
    // Regional endpoint -> matching regional host
    (
      endpoint: "https://example.us-central1.rep.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    // VPC-SC / PSC endpoints -> rewrites connection target to baseURL, preserves target Host header
    (
      endpoint: "https://private.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload/v1/items?upload_id=1;part=2",
      wantURL: "https://private.googleapis.com/upload/v1/items?upload_id=1%3Bpart=2",
      wantHost: "example.googleapis.com"
    ),
    (
      endpoint: "https://private.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://private.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://private.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    (
      endpoint: "https://restricted.my-universe.com",
      universeDomain: "my-universe.com",
      uri: "https://example.us-central1.rep.my-universe.com/upload/v1/items?upload_id=1",
      wantURL: "https://restricted.my-universe.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.my-universe.com"
    ),
    (
      endpoint: "https://my-psc.p.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://my-psc.p.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    // Default port normalization & case-insensitive scheme/host
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "HTTPS://EXAMPLE.GOOGLEAPIS.COM:443/upload?upload_id=1",
      wantURL: "https://example.googleapis.com/upload?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "HTTPS://EXAMPLE.US-CENTRAL1.REP.GOOGLEAPIS.COM:443/upload?upload_id=1",
      wantURL: "https://example.us-central1.rep.googleapis.com/upload?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    // Custom HTTPS proxy, HTTP localhost emulator, & IPv6 loopback emulator
    (
      endpoint: "https://my-proxy.example.com:8443",
      universeDomain: "googleapis.com",
      uri: "https://MY-PROXY.EXAMPLE.COM:8443/upload?upload_id=1",
      wantURL: "https://my-proxy.example.com:8443/upload?upload_id=1",
      wantHost: "my-proxy.example.com"
    ),
    (
      endpoint: "http://localhost:8080",
      universeDomain: "googleapis.com",
      uri: "http://localhost:8080/upload?upload_id=1",
      wantURL: "http://localhost:8080/upload?upload_id=1",
      wantHost: "localhost"
    ),
    (
      endpoint: "http://[::1]:8080",
      universeDomain: "googleapis.com",
      uri: "http://[::1]:8080/upload?upload_id=1",
      wantURL: "http://[::1]:8080/upload?upload_id=1",
      wantHost: "[::1]"
    ),
  ])
  func resolveRequestURISuccess(
    endpoint: String?,
    universeDomain: String,
    uri: String,
    wantURL: String,
    wantHost: String
  ) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: endpoint,
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: _UniverseDomain(universeDomain)
    )
    let result = try resolved.resolveRequestURI(uri)
    #expect(result.components.url?.absoluteString == wantURL)
    #expect(result.hostHeader == wantHost)
  }

  @Test(arguments: [
    // Plaintext HTTP downgrade on HTTPS endpoints
    (
      endpoint: nil as String?,
      universeDomain: "googleapis.com",
      uri: "http://example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: "https://private.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "http://example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: "https://my-proxy.example.com:8443",
      universeDomain: "googleapis.com",
      uri: "http://my-proxy.example.com:8443/upload?upload_id=1"
    ),
    // Cross-universe URIs
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://example.other-universe.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "my-universe.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: "https://private.my-universe.com",
      universeDomain: "my-universe.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    // Non-matching hosts in the same universe (other service, www, subdomain, other PSC)
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://other-service.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://www.googleapis.com/upload/v1/items?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://sub.example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: "https://my-psc.p.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://other-psc.p.googleapis.com/upload?upload_id=1"
    ),
    // Regional client isolation (rejects global or other-region host)
    (
      endpoint: "https://example.us-central1.rep.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.europe-west1.rep.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: "https://example.us-central1.rep.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    // Custom endpoint host/port/scheme mismatches
    (
      endpoint: "https://my-proxy.example.com:8443",
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: "https://my-proxy.example.com:8443",
      universeDomain: "googleapis.com",
      uri: "https://my-proxy.example.com:9443/upload?upload_id=1"
    ),
    (
      endpoint: "http://localhost:8080",
      universeDomain: "googleapis.com",
      uri: "https://localhost:8080/upload?upload_id=1"
    ),
    // Non-default port on default/VPC-SC endpoint
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com:8443/upload?upload_id=1"
    ),
    // Malformed, relative, non-HTTP, userinfo, fragment, and empty-region URIs
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "/upload/v1/items?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "ftp://example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://user:pass@example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1#frag"
    ),
    // Scheme mismatch (`https` session URI on an `http` endpoint)
    (
      endpoint: "http://private.googleapis.com",
      universeDomain: "googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    // Empty or malformed region labels in locational (`-<service>`) and regional (`.rep.`) hostnames
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://-example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://us-central1--example.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://example..rep.googleapis.com/upload?upload_id=1"
    ),
    (
      endpoint: nil,
      universeDomain: "googleapis.com",
      uri: "https://example.-us.rep.googleapis.com/upload?upload_id=1"
    ),
    // Case-sensitive `universeDomain` mismatch (`GOOGLEAPIS.COM` != `googleapis.com`)
    (
      endpoint: "https://private.googleapis.com",
      universeDomain: "GOOGLEAPIS.COM",
      uri: "https://example.us-central1.rep.googleapis.com/upload?upload_id=1"
    ),
  ])
  func resolveRequestURIFailure(
    endpoint: String?,
    universeDomain: String,
    uri: String
  ) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: endpoint,
      defaultEndpoint: "https://example.googleapis.com",
      universeDomain: _UniverseDomain(universeDomain)
    )
    let error = #expect(throws: RequestError.self) {
      _ = try resolved.resolveRequestURI(uri)
    }
    guard case .badURL(let bad) = error else {
      Issue.record("Expected RequestError.badURL, got \(String(describing: error))")
      return
    }
    #expect(bad == uri)
  }

  @Test func resolveRequestURIClearsBaseURLQueryWhenSessionHasNoQuery() throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: "https://example.googleapis.com?leaked=1",
      defaultEndpoint: "https://example.googleapis.com"
    )
    let result = try resolved.resolveRequestURI("https://example.googleapis.com/upload/v1/items")
    #expect(result.components.percentEncodedQuery == nil)
    #expect(
      result.components.url?.absoluteString == "https://example.googleapis.com/upload/v1/items"
    )
  }

  @Test func typedDefaultEndpointSeparatesTemplateFromFixedURL() throws {
    let customUniverse = _UniverseDomain("my-universe.com")

    // `.service` template substitutes `universeDomain` when no override is supplied.
    let fromTemplate = try _ResolvedEndpoint.resolve(
      endpoint: nil as _FixedEndpoint?,
      defaultEndpoint: .service("example"),
      universeDomain: customUniverse
    )
    #expect(fromTemplate.service == "example")
    #expect(fromTemplate.baseURL.string == "https://example.my-universe.com")
    #expect(fromTemplate.hostHeader == "example.my-universe.com")
    #expect(fromTemplate.authority == "example.my-universe.com")

    // `.fixed` default never substitutes `universeDomain`, even if its host ends in `.googleapis.com`.
    let fixedGDUDefault = try _DefaultEndpoint.fixed("https://example.googleapis.com")
    let fromFixed = try _ResolvedEndpoint.resolve(
      endpoint: nil as _FixedEndpoint?,
      defaultEndpoint: fixedGDUDefault,
      universeDomain: customUniverse
    )
    #expect(fromFixed.service == nil)
    #expect(fromFixed.baseURL.string == "https://example.googleapis.com")
    #expect(fromFixed.hostHeader == "example.googleapis.com")
    #expect(fromFixed.authority == "example.googleapis.com")

    // Overriding a `.fixed` default connects to the override and uses the override's host/authority.
    let overrideEndpoint = try _FixedEndpoint("http://127.0.0.1:9999")
    let overriddenFixed = try _ResolvedEndpoint.resolve(
      endpoint: overrideEndpoint,
      defaultEndpoint: try _DefaultEndpoint.fixed("https://localhost:7469"),
      universeDomain: customUniverse
    )
    #expect(overriddenFixed.service == nil)
    #expect(overriddenFixed.baseURL.string == "http://127.0.0.1:9999")
    #expect(overriddenFixed.hostHeader == "127.0.0.1")
    #expect(overriddenFixed.authority == "127.0.0.1:9999")

    // Overriding a `.template` default with a `.fixed` VPC-SC endpoint preserves GFE Host routing.
    let vpcOverride = try _FixedEndpoint("https://private.my-universe.com")
    let resolvedVPC = try _ResolvedEndpoint.resolve(
      endpoint: vpcOverride,
      defaultEndpoint: .service("example"),
      universeDomain: customUniverse
    )
    #expect(resolvedVPC.baseURL.string == "https://private.my-universe.com")
    #expect(resolvedVPC.hostHeader == "example.my-universe.com")
    #expect(resolvedVPC.authority == "example.my-universe.com")
  }

  @Test func parseLegacyClassifiesSingleLabelGoogleapisAsTemplateAndOthersAsFixed() throws {
    let template = try _DefaultEndpoint.parseLegacy("https://example.googleapis.com")
    #expect(template == .service("example"))

    let bareTemplate = try _DefaultEndpoint.parseLegacy(
      "example.googleapis.com",
      allowsBareHost: true
    )
    #expect(bareTemplate == .service("example"))

    let fixedLocal = try _DefaultEndpoint.parseLegacy("https://localhost:7469")
    #expect(fixedLocal.service == nil)

    // Multi-label `.googleapis.com` defaults are not treated as single-label service templates.
    let fixedMultiLabel = try _DefaultEndpoint.parseLegacy("https://a.b.googleapis.com")
    #expect(fixedMultiLabel.service == nil)
    let resolvedMultiLabel = try _ResolvedEndpoint.resolve(
      endpoint: nil as _FixedEndpoint?,
      defaultEndpoint: fixedMultiLabel,
      universeDomain: _UniverseDomain("my-universe.com")
    )
    #expect(resolvedMultiLabel.baseURL.string == "https://a.b.googleapis.com")
  }

  @Test(arguments: [
    "https://test..rep.googleapis.com",
    "https://test.-us.rep.googleapis.com",
    "https://us-central1--test.googleapis.com",
    "https://PRIVATE.GOOGLEAPIS.COM",
  ])
  func invalidRegionalLabelsAndUppercaseGatewayFallBackToServiceHost(input: String) throws {
    let resolved = try _ResolvedEndpoint.resolve(
      endpoint: input,
      defaultEndpoint: .service("test")
    )
    #expect(resolved.hostHeader == "test.googleapis.com")
    #expect(resolved.authority == "test.googleapis.com")
  }
}
