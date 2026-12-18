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
  struct UniverseResolutionCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var defaultEndpoint = "https://example.googleapis.com"
    var universeDomain = "my-universe.com"
    var override: String? = nil
    var transport: _ServiceEndpoint.Transport = .http
    let wantBaseURL: String
    let wantHost: String
    var wantAuthority: String? = nil
    var wantPort = 443
    var wantIsSecure = true
    var wantRoutingMode: _ResolvedEndpoint.RoutingMode = .globalService("example")
  }

  struct SessionURISuccessCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var endpoint: String? = nil
    var universeDomain = "googleapis.com"
    let uri: String
    var wantURL: String? = nil
    let wantHost: String
  }

  struct SessionURIFailureCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var endpoint: String? = nil
    var universeDomain = "googleapis.com"
    let uri: String
  }

  struct IPv6EndpointCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var endpoint: String? = nil
    var defaultEndpoint = "https://example.googleapis.com"
    var transport: _ServiceEndpoint.Transport = .http
    var wantHost = "::1"
    var wantPort = 443
    var wantIsSecure = true
    let wantAuthority: String
    let wantBaseURL: String
  }

  struct OverrideRoutingCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let endpoint: String
    var universeDomain = "my-universe.com"
    let wantAuthority: String
    let wantRoutingMode: _ResolvedEndpoint.RoutingMode
  }

  @Test(arguments: [
    // Shared gateways (www, private, restricted, PSC) rewrite to `<service>.googleapis.com`.
    ("http://www.googleapis.com", "test.googleapis.com"),
    ("http://private.googleapis.com", "test.googleapis.com"),
    ("http://restricted.googleapis.com", "test.googleapis.com"),
    ("http://test-my-private-ep.p.googleapis.com", "test.googleapis.com"),
    // Locational and regional universe hosts preserve their own hostname.
    ("https://us-central1-test.googleapis.com", "us-central1-test.googleapis.com"),
    ("https://test.us-central1.rep.googleapis.com", "test.us-central1.rep.googleapis.com"),
    // Non-GDU host and local emulator endpoints.
    ("https://test.my-universe-domain.com", "test.my-universe-domain.com"),
    ("localhost:5678", "localhost:5678"),
    ("https://localhost:5678", "localhost:5678"),
    ("http://localhost:5678", "localhost:5678"),
  ])
  func overrideAuthority(input: String, want: String) throws {
    let resolved = try _ServiceEndpoint.service("test").resolve(
      endpoint: input,
      transport: .grpc
    )
    #expect(resolved.authority == want)
  }

  @Test(arguments: [
    // Standard HTTPS/HTTP GDU defaults (with and without trailing slash).
    ("https://service.googleapis.com", "service.googleapis.com"),
    ("http://service.googleapis.com", "service.googleapis.com"),
    ("https://example.googleapis.com/", "example.googleapis.com"),
    ("http://example.googleapis.com/", "example.googleapis.com"),
    // Bare host and localhost emulator endpoints.
    ("test.googleapis.com", "test.googleapis.com"),
    ("localhost:5678", "localhost:5678"),
    ("https://localhost:5678", "localhost:5678"),
    ("http://localhost:5678", "localhost:5678"),
  ])
  func legacyDefaultAuthority(input: String, want: String) throws {
    let resolved = try _ServiceEndpoint.parseLegacy(input, transport: .grpc).resolve(
      endpoint: nil,
      transport: .grpc
    )
    #expect(resolved.authority == want)
  }

  @Test(arguments: [
    // Shared gateways and service hosts in the configured custom universe.
    ("http://www.my-custom-universe.com", "test.my-custom-universe.com"),
    ("https://test.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://private.my-custom-universe.com", "test.my-custom-universe.com"),
    ("http://restricted.my-custom-universe.com", "test.my-custom-universe.com"),
    ("https://RESTRICTED.MY-CUSTOM-UNIVERSE.COM", "test.my-custom-universe.com"),
    ("http://test-my-private-ep.p.my-custom-universe.com", "test.my-custom-universe.com"),
    ("https://us-central1-test.my-custom-universe.com", "us-central1-test.my-custom-universe.com"),
    (
      "https://test.us-central1.rep.my-custom-universe.com",
      "test.us-central1.rep.my-custom-universe.com"
    ),
    // Explicit non-VIP overrides outside `my-custom-universe.com` keep their own host verbatim
    // (no fallback to GDU shared-gateway rewriting).
    ("https://www.googleapis.com", "www.googleapis.com"),
    ("https://test.googleapis.com", "test.googleapis.com"),
    ("https://us-central1-test.googleapis.com", "us-central1-test.googleapis.com"),
  ])
  func universeDomainAuthority(input: String, want: String) throws {
    let resolved = try _ServiceEndpoint.service("test").resolve(
      universeDomain: _UniverseDomain("my-custom-universe.com"),
      endpoint: input,
      transport: .grpc
    )
    #expect(resolved.authority == want)
  }

  @Test(arguments: [
    // Empty authority and path-only inputs.
    ("https:///a/b/c", _ServiceEndpoint.Transport.http),
    ("/a/b/c", .grpc),
    // Bare host rejected under HTTP transport.
    ("localhost:5678", .http),
    // Non-root base paths rejected under gRPC transport.
    ("https://proxy.example.com:8443/prefix", .grpc),
    ("https://proxy.example.com:8443/prefix/", .grpc),
    ("proxy.example.com:8443/prefix", .grpc),
  ])
  func rejectsMalformedEndpointOverride(
    endpoint: String,
    transport: _ServiceEndpoint.Transport
  ) {
    let error = #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("test").resolve(
        endpoint: endpoint,
        transport: transport
      )
    }
    if case .invalidEndpoint(let bad)? = error {
      #expect(bad == endpoint)
    } else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: error))")
    }
  }

  @Test(arguments: [
    "https:///",
    "https://proxy.example.com/v1",
    "https://proxy.example.com:8443/prefix/",
    "proxy.example.com:8443/prefix",
  ])
  func rejectsMalformedLegacyDefaultEndpointForGRPC(input: String) {
    let error = #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.parseLegacy(input, transport: .grpc)
    }
    if case .invalidEndpoint(let bad)? = error {
      #expect(bad == input)
    } else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: error))")
    }
  }

  @Test(arguments: [
    ("https://example.googleapis.com/", "example.googleapis.com", 443),
    ("https://proxy.example.com:8443/", "proxy.example.com", 8443),
    ("proxy.example.com:8443/", "proxy.example.com", 8443),
  ])
  func grpcOverrideAcceptsTrailingRootSlash(
    endpoint: String,
    wantHost: String,
    wantPort: Int
  ) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      endpoint: endpoint,
      transport: .grpc
    )
    #expect(resolved.host == wantHost)
    #expect(resolved.port == wantPort)
    #expect(resolved.baseURL.percentEncodedPath == "")
  }

  @Test func grpcRejectsFixedDefaultWithNonRootBasePath() throws {
    let fixedEndpoint = try _ServiceEndpoint.fixed("https://proxy.example.com:8443/prefix")
    #expect(throws: ClientError.self) {
      _ = try fixedEndpoint.resolve(transport: .grpc)
    }

    let legacyEndpoint = try _ServiceEndpoint.parseLegacy(
      "https://proxy.example.com:8443/prefix",
      transport: .http
    )
    #expect(throws: ClientError.self) {
      _ = try legacyEndpoint.resolve(transport: .grpc)
    }
  }

  @Test func rejectsMalformedLegacyDefaultEndpoint() {
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.parseLegacy("https:///").resolve(endpoint: nil)
    }
  }

  @Test(arguments: [
    UniverseResolutionCase(
      testDescription: "default GDU universe",
      universeDomain: "googleapis.com",
      wantBaseURL: "https://example.googleapis.com",
      wantHost: "example.googleapis.com"
    ),
    UniverseResolutionCase(
      testDescription: "custom universe substitutes host",
      wantBaseURL: "https://example.my-universe.com",
      wantHost: "example.my-universe.com"
    ),
    UniverseResolutionCase(
      testDescription: "uppercase universe domain lowercases dial host while preserving authority",
      universeDomain: "MY-UNIVERSE.COM",
      wantBaseURL: "https://example.my-universe.com",
      wantHost: "example.my-universe.com",
      wantAuthority: "example.MY-UNIVERSE.COM"
    ),
    UniverseResolutionCase(
      testDescription: "uppercase global override lowercases dial host while preserving authority",
      universeDomain: "MY-UNIVERSE.COM",
      override: "https://EXAMPLE.MY-UNIVERSE.COM:443",
      wantBaseURL: "https://example.my-universe.com:443",
      wantHost: "example.my-universe.com",
      wantAuthority: "example.MY-UNIVERSE.COM"
    ),
    UniverseResolutionCase(
      testDescription: "uppercase shared gateway override lowercases dial host",
      universeDomain: "MY-UNIVERSE.COM",
      override: "https://RESTRICTED.MY-UNIVERSE.COM",
      wantBaseURL: "https://restricted.my-universe.com",
      wantHost: "restricted.my-universe.com",
      wantAuthority: "example.MY-UNIVERSE.COM",
      wantRoutingMode: .sharedGateway("example")
    ),
    UniverseResolutionCase(
      testDescription: "bare legacy default substitutes universe",
      defaultEndpoint: "example.googleapis.com",
      transport: .grpc,
      wantBaseURL: "https://example.my-universe.com",
      wantHost: "example.my-universe.com"
    ),
    UniverseResolutionCase(
      testDescription: "explicit HTTP override ignores universe",
      override: "http://custom.endpoint.com",
      wantBaseURL: "http://custom.endpoint.com",
      wantHost: "custom.endpoint.com",
      wantPort: 80,
      wantIsSecure: false,
      wantRoutingMode: .exactOriginOnly
    ),
    UniverseResolutionCase(
      testDescription: "fixed non-GDU default ignores universe",
      defaultEndpoint: "http://localhost:8080",
      wantBaseURL: "http://localhost:8080",
      wantHost: "localhost",
      wantPort: 8080,
      wantIsSecure: false,
      wantRoutingMode: .exactOriginOnly
    ),
  ])
  func endpointResolutionWithUniverseDomain(_ tc: UniverseResolutionCase) throws {
    let resolved = try _ServiceEndpoint.parseLegacy(
      tc.defaultEndpoint,
      transport: tc.transport
    ).resolve(
      universeDomain: _UniverseDomain(tc.universeDomain),
      endpoint: tc.override,
      transport: tc.transport
    )
    #expect(resolved.universeDomain == _UniverseDomain(tc.universeDomain))
    #expect(resolved.baseURL.string == tc.wantBaseURL)
    #expect(resolved.host == tc.wantHost)
    if let wantAuthority = tc.wantAuthority {
      #expect(resolved.authority == wantAuthority)
    }
    #expect(resolved.port == tc.wantPort)
    #expect(resolved.isSecure == tc.wantIsSecure)
    #expect(resolved.routingMode == tc.wantRoutingMode)
  }

  @Test func invalidUniverseDomainErrorIncludesHost() {
    let error = #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(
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
    // Empty, whitespace-only, leading/trailing, or consecutive dots.
    "",
    "   ",
    "\t\n",
    ".googleapis.com",
    "googleapis.com.",
    "a..b.com",
    // Invalid RFC 1123 DNS labels (leading/trailing hyphen, >63 bytes).
    "-evil.com",
    "evil-.com",
    "\(String(repeating: "a", count: 64)).com",
    // Disallowed URL components (port, path, userinfo, query, fragment).
    "evil.com:8443",
    "evil.com/extra",
    "user@evil.com",
    "evil.com?x=1",
    "evil.com#frag",
    // Percent-encoded CRLF and URL delimiter injection.
    "evil.com%0D%0AX-Injected%3A%201",
    "evil.com%2Fextra",
    "evil.com%3A8443",
    "user%40evil.com",
    // Leading/trailing whitespace.
    "  my-universe.com  ",
  ])
  func rejectsInvalidUniverseDomain(badUniverse: String) {
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(
        universeDomain: _UniverseDomain(badUniverse)
      )
    }
  }

  @Test(arguments: ["", "   ", "\t\n"])
  func rejectsEmptyOrWhitespaceUniverseDomainEvenWithCustomEndpoint(badUniverse: String) {
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(
        universeDomain: _UniverseDomain(badUniverse),
        endpoint: "https://custom.proxy.internal"
      )
    }
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.fixed("https://localhost:7469").resolve(
        universeDomain: _UniverseDomain(badUniverse)
      )
    }
  }

  @Test(arguments: [
    // Empty, multi-label, or slash-containing service names.
    "",
    "a.b",
    "bad/service",
    // Invalid RFC 1123 DNS labels (leading/trailing hyphen, >63 bytes).
    "-example",
    "example-",
    String(repeating: "s", count: 64),
  ])
  func rejectsInvalidServiceLabel(service: String) {
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service(service).resolve(universeDomain: .default)
    }
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service(service).resolve(
        universeDomain: .default,
        endpoint: "https://private.googleapis.com"
      )
    }
  }

  @Test(arguments: [
    SessionURISuccessCase(
      testDescription: "default global endpoint accepts global URI",
      uri: "https://example.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "default global endpoint accepts .rep. regional URI",
      uri: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "default global endpoint accepts locational URI",
      uri: "https://us-central1-example.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "us-central1-example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "custom universe default accepts global URI",
      universeDomain: "my-universe.com",
      uri: "https://example.my-universe.com/upload/v1/items?upload_id=1",
      wantHost: "example.my-universe.com"
    ),
    SessionURISuccessCase(
      testDescription: "custom universe default accepts .rep. regional URI",
      universeDomain: "my-universe.com",
      uri: "https://example.us-central1.rep.my-universe.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.my-universe.com"
    ),
    SessionURISuccessCase(
      testDescription: "regional override accepts matching regional URI",
      endpoint: "https://example.us-central1.rep.googleapis.com",
      uri: "https://example.us-central1.rep.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "private VIP rewrites target and preserves service Host",
      endpoint: "https://private.googleapis.com",
      uri: "https://example.googleapis.com/upload/v1/items?upload_id=1;part=2",
      wantURL: "https://private.googleapis.com/upload/v1/items?upload_id=1%3Bpart=2",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "private VIP accepts its own host and sets service Host",
      endpoint: "https://private.googleapis.com",
      uri: "https://private.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "custom universe restricted VIP routes regional URI",
      endpoint: "https://restricted.my-universe.com",
      universeDomain: "my-universe.com",
      uri: "https://example.us-central1.rep.my-universe.com/upload/v1/items?upload_id=1",
      wantURL: "https://restricted.my-universe.com/upload/v1/items?upload_id=1",
      wantHost: "example.us-central1.rep.my-universe.com"
    ),
    SessionURISuccessCase(
      testDescription: "PSC endpoint routes service URI via PSC host",
      endpoint: "https://my-psc.p.googleapis.com",
      uri: "https://example.googleapis.com/upload/v1/items?upload_id=1",
      wantURL: "https://my-psc.p.googleapis.com/upload/v1/items?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "normalizes uppercase scheme, host, and :443 on global URI",
      uri: "HTTPS://EXAMPLE.GOOGLEAPIS.COM:443/upload?upload_id=1",
      wantURL: "https://example.googleapis.com/upload?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "normalizes uppercase scheme, host, and :443 on regional URI",
      uri: "HTTPS://EXAMPLE.US-CENTRAL1.REP.GOOGLEAPIS.COM:443/upload?upload_id=1",
      wantURL: "https://example.us-central1.rep.googleapis.com/upload?upload_id=1",
      wantHost: "example.us-central1.rep.googleapis.com"
    ),
    // Case-insensitive DNS matching against mixed-case `universeDomain`.
    SessionURISuccessCase(
      testDescription: "private VIP matches mixed-case universeDomain and keeps its casing",
      endpoint: "https://private.my-universe.com",
      universeDomain: "MY-UNIVERSE.COM",
      uri: "https://private.my-universe.com/upload?upload_id=1",
      wantHost: "example.MY-UNIVERSE.COM"
    ),
    SessionURISuccessCase(
      testDescription: "private VIP routes regional URI under mixed-case universeDomain",
      endpoint: "https://private.my-universe.com",
      universeDomain: "MY-UNIVERSE.COM",
      uri: "https://example.us-central1.rep.my-universe.com/upload?upload_id=1",
      wantURL: "https://private.my-universe.com/upload?upload_id=1",
      wantHost: "example.us-central1.rep.my-universe.com"
    ),
    SessionURISuccessCase(
      testDescription: "custom HTTPS proxy matches host case-insensitively",
      endpoint: "https://my-proxy.example.com:8443",
      uri: "https://MY-PROXY.EXAMPLE.COM:8443/upload?upload_id=1",
      wantURL: "https://my-proxy.example.com:8443/upload?upload_id=1",
      wantHost: "my-proxy.example.com:8443"
    ),
    SessionURISuccessCase(
      testDescription: "HTTP localhost emulator matches exact origin",
      endpoint: "http://localhost:8080",
      uri: "http://localhost:8080/upload?upload_id=1",
      wantHost: "localhost:8080"
    ),
    SessionURISuccessCase(
      testDescription: "IPv6 loopback emulator matches exact origin",
      endpoint: "http://[::1]:8080",
      uri: "http://[::1]:8080/upload?upload_id=1",
      wantHost: "[::1]:8080"
    ),
    SessionURISuccessCase(
      testDescription: "IPv6 custom endpoint matches hex case-insensitively",
      endpoint: "http://[2001:DB8::1]:8080",
      uri: "http://[2001:db8::1]:8080/upload?upload_id=1",
      wantURL: "http://[2001:db8::1]:8080/upload?upload_id=1",
      wantHost: "[2001:db8::1]:8080"
    ),
    SessionURISuccessCase(
      testDescription: "IPv6 HTTPS endpoint normalizes explicit :443",
      endpoint: "https://[::1]",
      uri: "https://[::1]:443/upload?upload_id=1",
      wantURL: "https://[::1]/upload?upload_id=1",
      wantHost: "[::1]"
    ),
    SessionURISuccessCase(
      testDescription: "cross-universe override matches its exact origin",
      endpoint: "https://example.googleapis.com",
      universeDomain: "my-universe.com",
      uri: "https://example.googleapis.com/upload?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "www shared gateway accepts its own host and sets service Host",
      endpoint: "https://www.googleapis.com",
      uri: "https://www.googleapis.com/upload?upload_id=1",
      wantHost: "example.googleapis.com"
    ),
    SessionURISuccessCase(
      testDescription: "custom universe restricted VIP routes locational URI",
      endpoint: "https://restricted.my-universe.com",
      universeDomain: "my-universe.com",
      uri: "https://us-central1-example.my-universe.com/upload?upload_id=1",
      wantURL: "https://restricted.my-universe.com/upload?upload_id=1",
      wantHost: "us-central1-example.my-universe.com"
    ),
    // Custom proxy with non-root base path prefix.
    SessionURISuccessCase(
      testDescription: "base path prefix accepts nested session URI",
      endpoint: "https://proxy.example.com:8443/prefix/",
      uri: "https://proxy.example.com:8443/prefix/upload/v1/o?upload_id=1",
      wantHost: "proxy.example.com:8443"
    ),
    SessionURISuccessCase(
      testDescription: "base path prefix preserves percent-encoded slash in session URI",
      endpoint: "https://proxy.example.com:8443/prefix/",
      uri: "https://proxy.example.com:8443/prefix/folder%2Ffile?upload_id=1",
      wantHost: "proxy.example.com:8443"
    ),
    SessionURISuccessCase(
      testDescription: "base path prefix accepts exact base path session URI",
      endpoint: "https://proxy.example.com:8443/prefix/",
      uri: "https://proxy.example.com:8443/prefix",
      wantHost: "proxy.example.com:8443"
    ),
  ])
  func resolveRequestURISuccess(_ tc: SessionURISuccessCase) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      universeDomain: _UniverseDomain(tc.universeDomain),
      endpoint: tc.endpoint
    )
    let result = try resolved.resolveRequestURI(tc.uri)
    #expect(result.components.url?.absoluteString == (tc.wantURL ?? tc.uri))
    #expect(result.hostHeader == tc.wantHost)
  }

  @Test(arguments: [
    // Plaintext HTTP downgrades on HTTPS endpoints.
    SessionURIFailureCase(
      testDescription: "HTTP downgrade on default HTTPS endpoint",
      uri: "http://example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "HTTP downgrade on HTTPS private VIP",
      endpoint: "https://private.googleapis.com",
      uri: "http://example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "HTTP downgrade on custom HTTPS proxy",
      endpoint: "https://my-proxy.example.com:8443",
      uri: "http://my-proxy.example.com:8443/upload?upload_id=1"
    ),
    // Cross-universe URIs.
    SessionURIFailureCase(
      testDescription: "other-universe URI on default GDU client",
      uri: "https://example.other-universe.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "GDU URI on custom-universe client",
      universeDomain: "my-universe.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "GDU URI on custom-universe private VIP",
      endpoint: "https://private.my-universe.com",
      universeDomain: "my-universe.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    // Non-matching hosts in the same universe.
    SessionURIFailureCase(
      testDescription: "different service in same universe",
      uri: "https://other-service.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "www host on default global endpoint",
      uri: "https://www.googleapis.com/upload/v1/items?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "arbitrary subdomain of service host",
      uri: "https://sub.example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "different PSC endpoint host",
      endpoint: "https://my-psc.p.googleapis.com",
      uri: "https://other-psc.p.googleapis.com/upload?upload_id=1"
    ),
    // Regional client isolation.
    SessionURIFailureCase(
      testDescription: "regional override rejects other-region URI",
      endpoint: "https://example.us-central1.rep.googleapis.com",
      uri: "https://example.europe-west1.rep.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "regional override rejects global URI",
      endpoint: "https://example.us-central1.rep.googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    // Custom endpoint host, port, and scheme mismatches.
    SessionURIFailureCase(
      testDescription: "custom proxy rejects GDU service host",
      endpoint: "https://my-proxy.example.com:8443",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "custom proxy rejects different port",
      endpoint: "https://my-proxy.example.com:8443",
      uri: "https://my-proxy.example.com:9443/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "HTTP localhost emulator rejects HTTPS URI",
      endpoint: "http://localhost:8080",
      uri: "https://localhost:8080/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "default global endpoint rejects non-default port",
      uri: "https://example.googleapis.com:8443/upload?upload_id=1"
    ),
    // Malformed, relative, non-HTTP, userinfo, fragment, and scheme-mismatch URIs.
    SessionURIFailureCase(
      testDescription: "relative URI without scheme or host",
      uri: "/upload/v1/items?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "unsupported ftp scheme",
      uri: "ftp://example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "URI containing userinfo",
      uri: "https://user:pass@example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "URI containing fragment",
      uri: "https://example.googleapis.com/upload?upload_id=1#frag"
    ),
    SessionURIFailureCase(
      testDescription: "HTTPS URI on plaintext HTTP private VIP",
      endpoint: "http://private.googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    // Empty or malformed region labels.
    SessionURIFailureCase(
      testDescription: "empty locational prefix before hyphen",
      uri: "https://-example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "trailing hyphen in locational region label",
      uri: "https://us-central1--example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "empty .rep. region label",
      uri: "https://example..rep.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "leading hyphen in .rep. region label",
      uri: "https://example.-us.rep.googleapis.com/upload?upload_id=1"
    ),
    // IPv6 origin mismatches and invalid bracketed URIs.
    SessionURIFailureCase(
      testDescription: "IPv6 port mismatch",
      endpoint: "http://[::1]:8080",
      uri: "http://[::1]:9090/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "IPv6 HTTPS to HTTP downgrade",
      endpoint: "https://[::1]",
      uri: "http://[::1]/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "IPv6 address mismatch",
      endpoint: "http://[::1]:8080",
      uri: "http://[::2]:8080/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "bracketed non-IPv6 hostname",
      uri: "https://[example.googleapis.com]/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "empty IPv6 brackets",
      uri: "https://[]/upload?upload_id=1"
    ),
    // Cross-universe GDU override pins to exact origin.
    SessionURIFailureCase(
      testDescription: "cross-universe override rejects GDU regional URI",
      endpoint: "https://example.googleapis.com",
      universeDomain: "my-universe.com",
      uri: "https://example.us-central1.rep.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "cross-universe override rejects target-universe URI",
      endpoint: "https://example.googleapis.com",
      universeDomain: "my-universe.com",
      uri: "https://example.my-universe.com/upload?upload_id=1"
    ),
    // Locational override pins to exact origin.
    SessionURIFailureCase(
      testDescription: "locational override rejects global URI",
      endpoint: "https://us-central1-example.googleapis.com",
      uri: "https://example.googleapis.com/upload?upload_id=1"
    ),
    SessionURIFailureCase(
      testDescription: "locational override rejects other-region URI",
      endpoint: "https://us-central1-example.googleapis.com",
      uri: "https://europe-west1-example.googleapis.com/upload?upload_id=1"
    ),
    // Regional label exceeding the 63-octet RFC 1123 cap.
    SessionURIFailureCase(
      testDescription: "regional label exceeds 63-octet RFC 1123 cap",
      uri:
        "https://example.\(String(repeating: "a", count: 64)).rep.googleapis.com/upload?upload_id=1"
    ),
  ])
  func resolveRequestURIFailure(_ tc: SessionURIFailureCase) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      universeDomain: _UniverseDomain(tc.universeDomain),
      endpoint: tc.endpoint
    )
    let error = #expect(throws: RequestError.self) {
      _ = try resolved.resolveRequestURI(tc.uri)
    }
    guard case .badURL(let bad) = error else {
      Issue.record("Expected RequestError.badURL, got \(String(describing: error))")
      return
    }
    #expect(bad == tc.uri)
  }

  @Test func resolveRequestURIClearsBaseURLQueryWhenSessionHasNoQuery() throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      endpoint: "https://example.googleapis.com?leaked=1"
    )
    let result = try resolved.resolveRequestURI("https://example.googleapis.com/upload/v1/items")
    #expect(result.components.percentEncodedQuery == nil)
    #expect(
      result.components.url?.absoluteString == "https://example.googleapis.com/upload/v1/items"
    )
  }

  @Test(arguments: [
    IPv6EndpointCase(
      testDescription: "HTTP loopback with explicit port",
      endpoint: "http://[::1]:8080",
      wantPort: 8080,
      wantIsSecure: false,
      wantAuthority: "[::1]:8080",
      wantBaseURL: "http://[::1]:8080"
    ),
    IPv6EndpointCase(
      testDescription: "HTTPS loopback with explicit port",
      endpoint: "https://[::1]:8443",
      wantPort: 8443,
      wantAuthority: "[::1]:8443",
      wantBaseURL: "https://[::1]:8443"
    ),
    IPv6EndpointCase(
      testDescription: "HTTP loopback with implicit port 80",
      endpoint: "http://[::1]",
      wantPort: 80,
      wantIsSecure: false,
      wantAuthority: "[::1]",
      wantBaseURL: "http://[::1]"
    ),
    IPv6EndpointCase(
      testDescription: "HTTPS loopback with implicit port 443",
      endpoint: "https://[::1]",
      wantAuthority: "[::1]",
      wantBaseURL: "https://[::1]"
    ),
    IPv6EndpointCase(
      testDescription: "preserves base path prefix and strips query",
      endpoint: "https://[2001:db8::1]:8443/prefix?x=1",
      wantHost: "2001:db8::1",
      wantPort: 8443,
      wantAuthority: "[2001:db8::1]:8443",
      wantBaseURL: "https://[2001:db8::1]:8443/prefix"
    ),
    IPv6EndpointCase(
      testDescription: "normalizes uppercase hex address to lowercase",
      endpoint: "https://[2001:DB8::1]",
      wantHost: "2001:db8::1",
      wantAuthority: "[2001:db8::1]",
      wantBaseURL: "https://[2001:db8::1]"
    ),
    IPv6EndpointCase(
      testDescription: "IPv4-mapped IPv6 literal",
      endpoint: "https://[::ffff:127.0.0.1]:8080",
      wantHost: "::ffff:127.0.0.1",
      wantPort: 8080,
      wantAuthority: "[::ffff:127.0.0.1]:8080",
      wantBaseURL: "https://[::ffff:127.0.0.1]:8080"
    ),
    IPv6EndpointCase(
      testDescription: "unspecified IPv6 address (::)",
      endpoint: "https://[::]",
      wantHost: "::",
      wantAuthority: "[::]",
      wantBaseURL: "https://[::]"
    ),
    IPv6EndpointCase(
      testDescription: "bare bracketed override with port",
      endpoint: "[::1]:8080",
      transport: .grpc,
      wantPort: 8080,
      wantAuthority: "[::1]:8080",
      wantBaseURL: "https://[::1]:8080"
    ),
    IPv6EndpointCase(
      testDescription: "bare bracketed override without port",
      endpoint: "[::1]",
      transport: .grpc,
      wantAuthority: "[::1]",
      wantBaseURL: "https://[::1]"
    ),
    IPv6EndpointCase(
      testDescription: "HTTP IPv6 legacy default endpoint",
      defaultEndpoint: "http://[::1]:8080",
      wantPort: 8080,
      wantIsSecure: false,
      wantAuthority: "[::1]:8080",
      wantBaseURL: "http://[::1]:8080"
    ),
    IPv6EndpointCase(
      testDescription: "bare IPv6 legacy default endpoint",
      defaultEndpoint: "[::1]:8080",
      transport: .grpc,
      wantPort: 8080,
      wantAuthority: "[::1]:8080",
      wantBaseURL: "https://[::1]:8080"
    ),
  ])
  func ipv6EndpointResolution(_ tc: IPv6EndpointCase) throws {
    let resolved = try _ServiceEndpoint.parseLegacy(
      tc.defaultEndpoint,
      transport: tc.transport
    ).resolve(
      endpoint: tc.endpoint,
      transport: tc.transport
    )
    #expect(resolved.host == tc.wantHost)
    #expect(resolved.port == tc.wantPort)
    #expect(resolved.isSecure == tc.wantIsSecure)
    #expect(resolved.authority == tc.wantAuthority)
    #expect(resolved.baseURL.url?.absoluteString == tc.wantBaseURL)
  }

  @Test(arguments: [
    // Non-IPv6 hosts in brackets (hostnames, empty, IPv4, IPvFuture).
    (input: "https://[private.googleapis.com]", transport: _ServiceEndpoint.Transport.http),
    (input: "https://[private.googleapis.com]:8080", transport: .http),
    (input: "https://[]", transport: .http),
    (input: "https://[]:8080", transport: .http),
    (input: "https://[127.0.0.1]", transport: .http),
    (input: "https://[localhost]", transport: .http),
    (input: "https://[v1.fe80::a+en1]", transport: .http),
    // Malformed IPv6 syntax (multiple `::`, wrong group count, overflow, invalid IPv4 tail).
    (input: "https://[::1::2]", transport: .http),
    (input: "https://[2001:db8:::1]", transport: .http),
    (input: "https://[1:2:3:4:5:6:7:8:9]", transport: .http),
    (input: "https://[1:2:3:4:5:6:7]", transport: .http),
    (input: "https://[12345::1]", transport: .http),
    (input: "https://[::ffff:999.0.0.1]", transport: .http),
    // Unmatched or nested brackets.
    (input: "https://[::1", transport: .http),
    (input: "https://::1]:8080", transport: .http),
    (input: "https://::1", transport: .http),
    (input: "https://[[::1]]", transport: .http),
    // Zone identifiers and null bytes.
    (input: "http://[fe80::1%25eth0]:8080", transport: .http),
    (input: "http://[fe80::1%251]:8080", transport: .http),
    (input: "https://[::1%00]", transport: .http),
    (input: "https://[::1%25%00]", transport: .http),
    // Percent-encoded brackets and colons.
    (input: "https://%5Bprivate.googleapis.com%5D", transport: .http),
    (input: "https://%5B%3A%3A1%5D", transport: .http),
    (input: "https://%3A%3A1", transport: .http),
    // Bare host mode disabled or invalid bare IPv6 forms.
    (input: "[::1]:8080", transport: .http),
    (input: "[::1]", transport: .http),
    (input: "::1", transport: .grpc),
    (input: "[private.googleapis.com]", transport: .grpc),
    (input: "[]", transport: .grpc),
    (input: "[127.0.0.1]:8080", transport: .grpc),
    (input: "[fe80::1%25eth0]:8080", transport: .grpc),
  ])
  func rejectsInvalidBracketedOrIPv6Endpoints(
    input: String,
    transport: _ServiceEndpoint.Transport
  ) {
    let customError = #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(
        endpoint: input,
        transport: transport
      )
    }
    if case .invalidEndpoint(let bad)? = customError {
      #expect(bad == input)
    } else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: customError))")
    }

    let defaultError = #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.parseLegacy(input, transport: transport).resolve(
        endpoint: nil,
        transport: transport
      )
    }
    if case .invalidEndpoint(let bad)? = defaultError {
      #expect(bad == input)
    } else {
      Issue.record("Expected ClientError.invalidEndpoint, got \(String(describing: defaultError))")
    }
  }

  @Test func serviceTemplateSubstitutesUniverseDomain() throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      universeDomain: _UniverseDomain("my-universe.com")
    )
    #expect(resolved.baseURL.string == "https://example.my-universe.com")
    #expect(resolved.baseURL.path == "")
    #expect(resolved.authority == "example.my-universe.com")
    #expect(resolved.routingMode == .globalService("example"))
  }

  @Test func fixedDefaultIgnoresUniverseDomain() throws {
    let resolved = try _ServiceEndpoint.fixed("https://example.googleapis.com").resolve(
      universeDomain: _UniverseDomain("my-universe.com")
    )
    #expect(resolved.baseURL.string == "https://example.googleapis.com")
    #expect(resolved.authority == "example.googleapis.com")
    #expect(resolved.routingMode == .exactOriginOnly)
  }

  @Test func fixedDefaultOverrideUsesOverrideOrigin() throws {
    let resolved = try _ServiceEndpoint.fixed("https://localhost:7469").resolve(
      universeDomain: _UniverseDomain("my-universe.com"),
      endpoint: "http://127.0.0.1:9999"
    )
    #expect(resolved.baseURL.string == "http://127.0.0.1:9999")
    #expect(resolved.authority == "127.0.0.1:9999")
    #expect(resolved.routingMode == .exactOriginOnly)
  }

  @Test(arguments: [
    OverrideRoutingCase(
      testDescription: "shared gateway in custom universe",
      endpoint: "https://private.my-universe.com",
      wantAuthority: "example.my-universe.com",
      wantRoutingMode: .sharedGateway("example")
    ),
    OverrideRoutingCase(
      testDescription: "regional .rep. host pins to exact origin",
      endpoint: "https://example.us-central1.rep.my-universe.com",
      wantAuthority: "example.us-central1.rep.my-universe.com",
      wantRoutingMode: .exactOriginOnly
    ),
    OverrideRoutingCase(
      testDescription: "locational host pins to exact origin",
      endpoint: "https://us-central1-example.my-universe.com",
      wantAuthority: "us-central1-example.my-universe.com",
      wantRoutingMode: .exactOriginOnly
    ),
    OverrideRoutingCase(
      testDescription: "global service host allows regional redirects",
      endpoint: "https://example.my-universe.com",
      wantAuthority: "example.my-universe.com",
      wantRoutingMode: .globalService("example")
    ),
    OverrideRoutingCase(
      testDescription: "cross-universe host pins to exact origin",
      endpoint: "https://example.googleapis.com",
      wantAuthority: "example.googleapis.com",
      wantRoutingMode: .exactOriginOnly
    ),
    OverrideRoutingCase(
      testDescription: "global override with base path pins to exact origin",
      endpoint: "https://example.googleapis.com/prefix",
      universeDomain: "googleapis.com",
      wantAuthority: "example.googleapis.com",
      wantRoutingMode: .exactOriginOnly
    ),
    OverrideRoutingCase(
      testDescription: "shared gateway with base path pins to exact origin",
      endpoint: "https://private.googleapis.com/prefix",
      universeDomain: "googleapis.com",
      wantAuthority: "example.googleapis.com",
      wantRoutingMode: .exactOriginOnly
    ),
  ])
  func serviceOverrideRoutingMode(_ tc: OverrideRoutingCase) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      universeDomain: _UniverseDomain(tc.universeDomain),
      endpoint: tc.endpoint
    )
    #expect(resolved.baseURL.string == tc.endpoint)
    #expect(resolved.authority == tc.wantAuthority)
    #expect(resolved.routingMode == tc.wantRoutingMode)
  }

  @Test(arguments: [
    // Standard HTTPS GDU default (implicit or explicit :443).
    ("https://example.googleapis.com", _ServiceEndpoint.Transport.http, "example"),
    ("https://example.googleapis.com/", .http, "example"),
    ("https://example.googleapis.com/", .grpc, "example"),
    ("https://example.googleapis.com:443", .http, "example"),
    // Bare host and uppercase hostname.
    ("example.googleapis.com", .grpc, "example"),
    ("https://EXAMPLE.GOOGLEAPIS.COM", .http, "example"),
  ])
  func parseLegacyRecognizesServiceTemplate(
    input: String,
    transport: _ServiceEndpoint.Transport,
    wantService: String
  ) throws {
    let parsed = try _ServiceEndpoint.parseLegacy(input, transport: transport)
    #expect(parsed == .service(wantService))
  }

  @Test(arguments: [
    // Non-GDU host, plaintext HTTP, non-default port, and non-root base path.
    "https://localhost:7469",
    "http://example.googleapis.com",
    "https://example.googleapis.com:8443",
    "https://example.googleapis.com/custom",
    // Multi-label or invalid service prefix under googleapis.com.
    "https://a.b.googleapis.com",
    "https://-bad.googleapis.com",
  ])
  func parseLegacyKeepsFixedEndpoint(input: String) throws {
    let parsed = try _ServiceEndpoint.parseLegacy(input)
    #expect(parsed == (try _ServiceEndpoint.fixed(input)))
    let resolved = try parsed.resolve(universeDomain: _UniverseDomain("my-universe.com"))
    #expect(resolved.baseURL.string == input)
    #expect(resolved.routingMode == .exactOriginOnly)
  }

  @Test(arguments: [
    "https://PRIVATE.GOOGLEAPIS.COM",
    "https://RESTRICTED.GOOGLEAPIS.COM",
    "https://WWW.GOOGLEAPIS.COM",
    "https://MY-EP.P.GOOGLEAPIS.COM",
  ])
  func uppercaseSharedGatewaysRewriteToServiceHost(input: String) throws {
    let resolved = try _ServiceEndpoint.service("test").resolve(endpoint: input)
    #expect(resolved.authority == "test.googleapis.com")
    #expect(resolved.routingMode == .sharedGateway("test"))
  }

  @Test(arguments: [
    // Shared gateways match mixed-case `universeDomain` and preserve verbatim casing.
    OverrideRoutingCase(
      testDescription: "private VIP matches mixed-case universe",
      endpoint: "https://private.my-universe.com",
      universeDomain: "My-Universe.com",
      wantAuthority: "example.My-Universe.com",
      wantRoutingMode: .sharedGateway("example")
    ),
    OverrideRoutingCase(
      testDescription: "uppercase RESTRICTED VIP matches mixed-case universe",
      endpoint: "https://RESTRICTED.my-universe.com",
      universeDomain: "My-Universe.com",
      wantAuthority: "example.My-Universe.com",
      wantRoutingMode: .sharedGateway("example")
    ),
    OverrideRoutingCase(
      testDescription: "www gateway with uppercase domain matches mixed-case universe",
      endpoint: "https://www.MY-UNIVERSE.COM",
      universeDomain: "My-Universe.com",
      wantAuthority: "example.My-Universe.com",
      wantRoutingMode: .sharedGateway("example")
    ),
    OverrideRoutingCase(
      testDescription: "PSC endpoint matches mixed-case universe",
      endpoint: "https://my-ep.p.my-universe.com",
      universeDomain: "My-Universe.com",
      wantAuthority: "example.My-Universe.com",
      wantRoutingMode: .sharedGateway("example")
    ),
    // GDU PGA VIPs also match uppercase `"GOOGLEAPIS.COM"` case-insensitively.
    OverrideRoutingCase(
      testDescription: "GDU private VIP matches uppercase GOOGLEAPIS.COM",
      endpoint: "https://private.googleapis.com",
      universeDomain: "GOOGLEAPIS.COM",
      wantAuthority: "example.GOOGLEAPIS.COM",
      wantRoutingMode: .sharedGateway("example")
    ),
    OverrideRoutingCase(
      testDescription: "GDU restricted VIP matches uppercase GOOGLEAPIS.COM",
      endpoint: "https://restricted.googleapis.com",
      universeDomain: "GOOGLEAPIS.COM",
      wantAuthority: "example.GOOGLEAPIS.COM",
      wantRoutingMode: .sharedGateway("example")
    ),
    // Global override matches case-insensitively and preserves `universeDomain.rawValue`.
    OverrideRoutingCase(
      testDescription: "global override preserves mixed-case universeDomain",
      endpoint: "https://example.my-universe.com",
      universeDomain: "My-Universe.com",
      wantAuthority: "example.My-Universe.com",
      wantRoutingMode: .globalService("example")
    ),
    // Locational and regional overrides match case-insensitively and normalize host to lowercase.
    OverrideRoutingCase(
      testDescription: "uppercase GDU locational override pins to exact origin",
      endpoint: "https://US-CENTRAL1-EXAMPLE.googleapis.com",
      universeDomain: "googleapis.com",
      wantAuthority: "us-central1-example.googleapis.com",
      wantRoutingMode: .exactOriginOnly
    ),
    OverrideRoutingCase(
      testDescription: "uppercase custom-universe locational override pins to exact origin",
      endpoint: "https://US-CENTRAL1-EXAMPLE.my-universe.com",
      universeDomain: "My-Universe.com",
      wantAuthority: "us-central1-example.my-universe.com",
      wantRoutingMode: .exactOriginOnly
    ),
    OverrideRoutingCase(
      testDescription: "regional .rep. override matches mixed-case universe",
      endpoint: "https://example.us-central1.rep.my-universe.com",
      universeDomain: "My-Universe.com",
      wantAuthority: "example.us-central1.rep.my-universe.com",
      wantRoutingMode: .exactOriginOnly
    ),
  ])
  func matchesHostnamesCaseInsensitivelyAgainstUniverseDomain(_ tc: OverrideRoutingCase) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      universeDomain: _UniverseDomain(tc.universeDomain),
      endpoint: tc.endpoint
    )
    #expect(resolved.authority == tc.wantAuthority)
    #expect(resolved.routingMode == tc.wantRoutingMode)
  }

  @Test(arguments: [
    // Malformed region labels or missing locational delimiter.
    ("https://-test.googleapis.com", "-test.googleapis.com"),
    ("https://us-central1test.googleapis.com", "us-central1test.googleapis.com"),
    ("https://us-central1--test.googleapis.com", "us-central1--test.googleapis.com"),
    ("https://test.-us.rep.googleapis.com", "test.-us.rep.googleapis.com"),
    // Unrecognized service, prefix-modified, or extra-segment hostnames.
    ("https://us-central1-wrong.googleapis.com", "us-central1-wrong.googleapis.com"),
    (
      "https://content-test.us-central1.rep.googleapis.com",
      "content-test.us-central1.rep.googleapis.com"
    ),
    ("https://test.us-central1.p.rep.googleapis.com", "test.us-central1.p.rep.googleapis.com"),
    ("https://test.us-east1.googleapis.com", "test.us-east1.googleapis.com"),
  ])
  func unrecognizedUniverseHostsPreserveHostAndPinToExactOrigin(input: String, wantHost: String)
    throws
  {
    let resolved = try _ServiceEndpoint.service("test").resolve(endpoint: input)
    #expect(resolved.authority == wantHost)
    #expect(resolved.routingMode == .exactOriginOnly)
    #expect(throws: RequestError.self) {
      _ = try resolved.resolveRequestURI(
        "https://test.us-central1.rep.googleapis.com/upload?upload_id=1"
      )
    }
  }

  @Test(arguments: [
    // HTTPS private/restricted VIPs (mixed case and explicit :443).
    ("https://private.googleapis.com", _ServiceEndpoint.Transport.http),
    ("https://PRIVATE.GOOGLEAPIS.COM", .http),
    ("https://restricted.googleapis.com", .http),
    ("https://RESTRICTED.GOOGLEAPIS.COM:443", .http),
    // Plaintext HTTP and bare host forms.
    ("http://private.googleapis.com", .http),
    ("private.googleapis.com", .grpc),
    ("restricted.googleapis.com:443", .grpc),
  ])
  func rejectsGDUPGAVIPsInNonDefaultUniverse(
    input: String,
    transport: _ServiceEndpoint.Transport
  ) throws {
    let customUniverse = _UniverseDomain("apis-tpczero.goog")
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(
        universeDomain: customUniverse,
        endpoint: input,
        transport: transport
      )
    }
    let fixedDefault = try _ServiceEndpoint.fixed("https://localhost:7469")
    #expect(throws: ClientError.self) {
      _ = try fixedDefault.resolve(
        universeDomain: customUniverse,
        endpoint: input,
        transport: transport
      )
    }
  }

  @Test(arguments: [
    // Leading, consecutive, and empty regional DNS labels.
    "https://.googleapis.com",
    "https://a..googleapis.com",
    "https://test..rep.googleapis.com",
  ])
  func emptyDNSLabelsDoNotClassifyAsSharedGateway(input: String) throws {
    let resolved = try _ServiceEndpoint.service("test").resolve(endpoint: input)
    #expect(resolved.routingMode == .exactOriginOnly)
    #expect(throws: RequestError.self) {
      _ = try resolved.resolveRequestURI(
        "https://test.us-central1.rep.googleapis.com/upload?upload_id=1"
      )
    }
  }

  @Test(arguments: [
    // Empty IPv6 literal, userinfo, and fragment.
    ("https://[]", _ServiceEndpoint.Transport.http),
    ("https://user:pass@example.googleapis.com", .http),
    ("https://example.googleapis.com#frag", .http),
    // Percent-encoded CRLF/slash injection and unsupported scheme.
    ("https://evil.com%0D%0AX-Injected%3A%201", .http),
    ("https://evil%2Fexample.googleapis.com", .http),
    ("mailto:user@example.com", .grpc),
    // Non-root base paths under gRPC.
    ("https://proxy.example.com:8443/prefix", .grpc),
    ("proxy.example.com:8443/prefix", .grpc),
  ])
  func rejectsInvalidOriginComponentsInFixedEndpoint(
    badEndpoint: String,
    transport: _ServiceEndpoint.Transport
  ) {
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(
        endpoint: badEndpoint,
        transport: transport
      )
    }
    #expect(throws: ClientError.self) {
      _ = try FixedEndpoint(badEndpoint, transport: transport)
    }
  }

  @Test func nonDefaultPortGlobalOverridePinsToExactOriginOnly() throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      endpoint: "https://example.googleapis.com:8443"
    )
    #expect(resolved.authority == "example.googleapis.com:8443")
    #expect(resolved.routingMode == .exactOriginOnly)
    let exactMatch = try resolved.resolveRequestURI(
      "https://example.googleapis.com:8443/upload?upload_id=1"
    )
    #expect(
      exactMatch.components.url?.absoluteString
        == "https://example.googleapis.com:8443/upload?upload_id=1"
    )
    #expect(exactMatch.hostHeader == "example.googleapis.com:8443")
    #expect(throws: RequestError.self) {
      _ = try resolved.resolveRequestURI(
        "https://example.us-central1.rep.googleapis.com/upload?upload_id=1"
      )
    }
  }

  @Test func explicitDefaultPortGlobalOverrideAllowsRedirects() throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      endpoint: "https://example.googleapis.com:443"
    )
    #expect(resolved.authority == "example.googleapis.com")
    #expect(resolved.routingMode == .globalService("example"))
    let redirected = try resolved.resolveRequestURI(
      "https://example.us-central1.rep.googleapis.com/upload?upload_id=1"
    )
    #expect(
      redirected.components.url?.absoluteString
        == "https://example.us-central1.rep.googleapis.com/upload?upload_id=1"
    )
    #expect(redirected.hostHeader == "example.us-central1.rep.googleapis.com")
  }

  @Test func nonDefaultPortSharedGatewayRoutesByHost() throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      endpoint: "https://private.googleapis.com:8443"
    )
    #expect(resolved.authority == "example.googleapis.com")
    #expect(resolved.routingMode == .sharedGateway("example"))
    let routed = try resolved.resolveRequestURI(
      "https://example.us-central1.rep.googleapis.com/upload?upload_id=1"
    )
    #expect(
      routed.components.url?.absoluteString
        == "https://private.googleapis.com:8443/upload?upload_id=1"
    )
    #expect(routed.hostHeader == "example.us-central1.rep.googleapis.com")
  }

  @Test(arguments: [
    // Custom / non-universe endpoints preserve non-default ports and omit default ports
    ("http://localhost:8080", "googleapis.com", "localhost:8080"),
    ("https://my-proxy.example.com:8443", "googleapis.com", "my-proxy.example.com:8443"),
    ("https://localhost:80", "googleapis.com", "localhost:80"),
    ("http://localhost:443", "googleapis.com", "localhost:443"),
    ("http://localhost:80", "googleapis.com", "localhost"),
    ("https://my-proxy.example.com:443", "googleapis.com", "my-proxy.example.com"),
    ("https://[::1]:443", "googleapis.com", "[::1]"),
    ("http://[::1]:80", "googleapis.com", "[::1]"),
    // Non-gateway universe endpoints preserve non-default ports and omit default ports
    ("https://example.my-universe.com:8443", "My-Universe.com", "example.My-Universe.com:8443"),
    (
      "https://example.us-central1.rep.googleapis.com:8443",
      "googleapis.com",
      "example.us-central1.rep.googleapis.com:8443"
    ),
    (
      "https://example.us-central1.rep.googleapis.com:443",
      "googleapis.com",
      "example.us-central1.rep.googleapis.com"
    ),
    (
      "https://us-central1-example.googleapis.com:8443",
      "googleapis.com",
      "us-central1-example.googleapis.com:8443"
    ),
    (
      "https://us-central1-example.googleapis.com:443",
      "googleapis.com",
      "us-central1-example.googleapis.com"
    ),
    // Shared gateways always use logical `<service>.<universeDomain>` without the gateway port
    ("https://my-ep.p.googleapis.com:8443", "googleapis.com", "example.googleapis.com"),
    ("https://www.googleapis.com:8443", "googleapis.com", "example.googleapis.com"),
  ])
  func preservesNonDefaultPortsAndOmitsDefaultPortsInAuthority(
    endpoint: String,
    universeDomain: String,
    want: String
  ) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(
      universeDomain: _UniverseDomain(universeDomain),
      endpoint: endpoint
    )
    #expect(resolved.authority == want)
  }

  @Test(arguments: [
    // Non-default port is preserved.
    ("https://localhost:7469", "localhost:7469"),
    // Scheme-default ports (:443, :80) are omitted.
    ("https://example.googleapis.com:443", "example.googleapis.com"),
    ("http://localhost:80", "localhost"),
  ])
  func fixedDefaultAuthorityPortFormatting(endpoint: String, wantAuthority: String) throws {
    let resolved = try _ServiceEndpoint.fixed(endpoint).resolve()
    #expect(resolved.authority == wantAuthority)
  }

  @Test(arguments: [
    // Empty and root-only paths normalize to no path.
    ("https://proxy.example.com:8443", "https://proxy.example.com:8443"),
    ("https://proxy.example.com:8443/", "https://proxy.example.com:8443"),
    ("https://proxy.example.com:8443///", "https://proxy.example.com:8443"),
    // Non-root base paths strip trailing slashes and query strings.
    ("https://proxy.example.com:8443/prefix", "https://proxy.example.com:8443/prefix"),
    ("https://proxy.example.com:8443/prefix/", "https://proxy.example.com:8443/prefix"),
    ("https://proxy.example.com:8443/a/b//", "https://proxy.example.com:8443/a/b"),
    (
      "https://proxy.example.com:8443/my%20prefix/?x=1",
      "https://proxy.example.com:8443/my%20prefix"
    ),
  ])
  func preservesNormalizedBasePathPrefix(input: String, wantBaseURL: String) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(endpoint: input)
    #expect(resolved.baseURL.url?.absoluteString == wantBaseURL)
    #expect(resolved.authority == "proxy.example.com:8443")
    #expect(resolved.routingMode == .exactOriginOnly)
  }

  @Test(arguments: [
    // Joining paths onto a base path (leading slash, relative, empty, root, reserved chars).
    (
      endpoint: "https://proxy.example.com:8443/prefix/" as String?,
      path: "/v1/items",
      want: "https://proxy.example.com:8443/prefix/v1/items"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      path: "v1/items",
      want: "https://proxy.example.com:8443/prefix/v1/items"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      path: "",
      want: "https://proxy.example.com:8443/prefix"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      path: "/",
      want: "https://proxy.example.com:8443/prefix/"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      path: "/path?$name=value",
      want: "https://proxy.example.com:8443/prefix/path%3F$name=value"
    ),
    // Pre-encoded base path prefix is not double-encoded when joining an unencoded request path.
    (
      endpoint: "https://proxy.example.com:8443/my%20prefix",
      path: "/path?$name=value",
      want: "https://proxy.example.com:8443/my%20prefix/path%3F$name=value"
    ),
    // Endpoints without a base path prefix also normalize missing leading `/`.
    (
      endpoint: nil,
      path: "v1/items",
      want: "https://example.googleapis.com/v1/items"
    ),
  ])
  func requestURLWithPath(endpoint: String?, path: String, want: String) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(endpoint: endpoint)
    #expect(resolved.requestURL(path: path).url?.absoluteString == want)
  }

  @Test(arguments: [
    // Percent-encoded segments across base path joins (leading slash, relative, empty, root, encoded base).
    (
      endpoint: "https://proxy.example.com:8443/prefix/" as String?,
      percentEncodedPath: "/path/to/folder%2Ffile.json",
      want: "https://proxy.example.com:8443/prefix/path/to/folder%2Ffile.json"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      percentEncodedPath: "v1/folder%2Ffile.json",
      want: "https://proxy.example.com:8443/prefix/v1/folder%2Ffile.json"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      percentEncodedPath: "",
      want: "https://proxy.example.com:8443/prefix"
    ),
    (
      endpoint: "https://proxy.example.com:8443/prefix/",
      percentEncodedPath: "/",
      want: "https://proxy.example.com:8443/prefix/"
    ),
    (
      endpoint: "https://proxy.example.com:8443/my%20prefix",
      percentEncodedPath: "/a%2Fb",
      want: "https://proxy.example.com:8443/my%20prefix/a%2Fb"
    ),
    // Default endpoint without base path normalizes missing leading `/`.
    (
      endpoint: nil,
      percentEncodedPath: "v1/folder%2Ffile.json",
      want: "https://example.googleapis.com/v1/folder%2Ffile.json"
    ),
  ])
  func requestURLWithPercentEncodedPath(
    endpoint: String?,
    percentEncodedPath: String,
    want: String
  ) throws {
    let resolved = try _ServiceEndpoint.service("example").resolve(endpoint: endpoint)
    #expect(resolved.requestURL(percentEncodedPath: percentEncodedPath).url?.absoluteString == want)
  }

  @Test(arguments: [
    // Raw and percent-encoded dot-segments and invalid UTF-8 percent-escapes in base paths.
    "https://proxy.example.com:8443/prefix/..",
    "https://proxy.example.com:8443/prefix/..//",
    "https://proxy.example.com:8443/prefix/.",
    "https://proxy.example.com:8443/prefix/%2e%2e",
    "https://proxy.example.com:8443/prefix/..%2fother",
    "https://proxy.example.com:8443/prefix/%FF",
  ])
  func rejectsUnsafeBasePathSegments(badEndpoint: String) {
    #expect(throws: ClientError.self) {
      _ = try _ServiceEndpoint.service("example").resolve(endpoint: badEndpoint)
    }
    #expect(throws: ClientError.self) {
      _ = try FixedEndpoint(badEndpoint)
    }
  }

  @Test(arguments: [
    // Sibling path, prefix-collision path, and root path outside base prefix.
    "https://proxy.example.com:8443/other/upload?upload_id=1",
    "https://proxy.example.com:8443/prefix2/upload?upload_id=1",
    "https://proxy.example.com:8443/upload?upload_id=1",
    // Raw and percent-encoded `..` / `.` traversal segments and invalid UTF-8 escapes.
    "https://proxy.example.com:8443/prefix/../other?upload_id=1",
    "https://proxy.example.com:8443/prefix/%2e%2e/other?upload_id=1",
    "https://proxy.example.com:8443/prefix/.%2E/other?upload_id=1",
    "https://proxy.example.com:8443/prefix/..%2fother?upload_id=1",
    "https://proxy.example.com:8443/prefix/%2e%2e%2fother?upload_id=1",
    "https://proxy.example.com:8443/prefix/./upload?upload_id=1",
    "https://proxy.example.com:8443/prefix/%2e/upload?upload_id=1",
    "https://proxy.example.com:8443/prefix/%FF/upload?upload_id=1",
  ])
  func basePathPrefixRejectsEscapedSessionURI(uri: String) throws {
    let proxy = try _ServiceEndpoint.service("example").resolve(
      endpoint: "https://proxy.example.com:8443/prefix/"
    )
    #expect(throws: RequestError.self) {
      _ = try proxy.resolveRequestURI(uri)
    }
  }

  @Test(arguments: [
    "https://example.us-central1.rep.googleapis.com/upload?upload_id=1",
    "https://us-central1-example.googleapis.com/upload?upload_id=1",
  ])
  func fixedDefaultRejectsDifferentOriginSessionURI(uri: String) throws {
    let fixedDefault = try _ServiceEndpoint.fixed("https://example.googleapis.com").resolve(
      endpoint: nil
    )
    #expect(throws: RequestError.self) {
      _ = try fixedDefault.resolveRequestURI(uri)
    }
  }
}
