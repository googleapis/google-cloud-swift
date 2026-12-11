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
@_spi(GoogleCloudInternal) public import GoogleAuth

/// Encapsulates a validated client endpoint, its universe domain, HTTP `Host` header, gRPC
/// `:authority`, and session-URI routing mode resolved in a single pass.
@_spi(GoogleCloudInternal)
public struct _ResolvedEndpoint: Sendable, Equatable {
  /// Precomputed session-URI routing mode for ``resolveRequestURI(_:)``.
  enum RoutingMode: Sendable, Equatable {
    /// Only session URIs matching `baseURL`'s exact origin (`scheme`, `host`, effective `port`)
    /// are permitted (covers fixed defaults, emulators, custom proxies, pinned regional/locational
    /// endpoints, and overrides targeting a different universe).
    case exactOriginOnly

    /// `baseURL` is the global `<service>.<universeDomain>` endpoint on the scheme's default port.
    /// Session URIs targeting global, regional, or locational `<service>` hosts in `universeDomain`
    /// are permitted and update the outbound connection host (`components.host`) and `Host` header.
    case globalService(String)

    /// `baseURL` is a non-regional host in `universeDomain` (such as VPC-SC `private`/`restricted`
    /// or PSC `<endpoint>.p`). Session URIs targeting global, regional, or locational `<service>`
    /// hosts in `universeDomain` are permitted while keeping `baseURL` as the connection target
    /// and setting `Host` to the session URI's target service host.
    case sharedGateway(String)
  }

  /// The validated physical connection target (`scheme`, `host`, `port`, and origin `baseURL`).
  let target: FixedEndpoint

  /// The resolved universe domain for this client.
  public let universeDomain: _UniverseDomain

  /// Precomputed HTTP `Host` header value for requests to `baseURL` (preserving RFC 3986 brackets
  /// for IPv6 literals, such as `"[::1]"`).
  let hostHeader: String

  /// Precomputed gRPC HTTP/2 `:authority` value for connections to `baseURL` (preserving RFC 3986
  /// brackets for IPv6 literals, such as `"[::1]:8080"`).
  public let authority: String

  /// Precomputed session-URI routing policy derived once during endpoint resolution.
  let routingMode: RoutingMode

  /// Validated base `URLComponents` (`http` or `https` scheme, non-empty `host`, empty `path`,
  /// and `nil` `queryItems`).
  var baseURL: URLComponents { target.baseURL }

  /// The validated target hostname or unbracketed IP address from `baseURL` (for example, `"::1"`
  /// for `"http://[::1]:8080"`), suitable for socket and DNS resolvers.
  public var host: String { target.host }

  /// Whether `baseURL` uses TLS (`https`).
  public var isSecure: Bool { target.isSecure }

  /// Default TCP port for `baseURL`'s scheme (`443` for `https`, `80` for `http`).
  private var defaultPort: Int { target.defaultPort }

  /// The target TCP port from `baseURL`, defaulting to `443` for `https` and `80` for `http`.
  public var port: Int { target.port }

  /// Validates an absolute session `uri` against this endpoint's `baseURL`, `routingMode`, and
  /// `universeDomain`, returning the outbound request `URLComponents` and HTTP `Host` header.
  ///
  /// Routing rules:
  /// - **Exact origin match** (`scheme`, `host`, and effective `port` match `baseURL`): connects to
  ///   `baseURL` and sends `hostHeader` (covers default, regional, emulator, and custom proxy
  ///   endpoints).
  /// - **Same-universe service or regional host from a non-regional universe `baseURL`**:
  ///   - When `routingMode` is `.globalService`, updates the connection host (`components.host`) to
  ///     follow regional/locational hosts in the same universe.
  ///   - When `routingMode` is `.sharedGateway` (VPC-SC or PSC), keeps `baseURL` as the connection
  ///     target while setting `hostHeader` to the session URI's target service host.
  /// - **Regional and fixed isolation (`.exactOriginOnly`)**: rejects any session URI whose origin
  ///   differs from `baseURL`.
  ///
  /// - Parameter uri: The absolute session URI to validate (for example, from an HTTP `Location`
  ///   header).
  /// - Returns: The outbound request `URLComponents` and its HTTP `Host` header value.
  /// - Throws: `RequestError.badURL(uri)` if `uri` is malformed or relative, contains userinfo or a
  ///   fragment, uses a different scheme (such as an `https` to `http` downgrade) or disallowed
  ///   port, or targets an untrusted host, different service, different region (when pinned), or
  ///   different universe domain.
  func resolveRequestURI(
    _ uri: String
  ) throws -> (components: URLComponents, hostHeader: String) {
    // Reject relative or unparsable URIs, embedded credentials, fragments, and scheme mismatches
    // (preventing `https` to `http` downgrades).
    guard let parsed = URLComponents(string: uri),
      parsed.user == nil,
      parsed.password == nil,
      parsed.fragment == nil,
      let uriScheme = parsed.scheme?.lowercased(),
      uriScheme == self.baseURL.scheme,
      let parsedURIHost = FixedEndpoint.parseHost(from: parsed)
    else {
      throw RequestError.badURL(uri)
    }

    let uriHost = parsedURIHost.host.lowercased()
    let uriPort = parsed.port ?? self.defaultPort

    // Start from `baseURL` so custom endpoints, VPC-SC VIPs, and PSC endpoints preserve their
    // configured connection origin (`scheme`, `host`, `port`) unless explicitly redirected to a
    // regional service host below.
    var out = self.baseURL
    let resolvedHostHeader: String

    if uriHost == self.host.lowercased() && uriPort == self.port {
      // Same origin as `baseURL`: keep `baseURL`'s connection target and default `Host` header.
      resolvedHostHeader = self.hostHeader
    } else {
      switch self.routingMode {
      case .exactOriginOnly:
        throw RequestError.badURL(uri)
      case .globalService(let service), .sharedGateway(let service):
        guard
          let uriKind = Self.classifyHost(
            parsedURIHost.host,
            service: service,
            in: self.universeDomain.rawValue
          ),
          uriKind.isServiceHost,
          uriPort == self.defaultPort || uriPort == self.port
        else {
          throw RequestError.badURL(uri)
        }
        if case .globalService = self.routingMode {
          out.host = uriHost
          out.port = nil
        }
        resolvedHostHeader = uriHost
      }
    }

    // Replace `baseURL`'s path and query with the session URI's values, escaping `;` to match
    // `_HTTPClient`'s query encoding and clearing any query if the session URI has none.
    out.percentEncodedPath = parsed.percentEncodedPath
    out.percentEncodedQuery = parsed.percentEncodedQuery?.replacingOccurrences(
      of: ";",
      with: "%3B"
    )
    guard out.url != nil else {
      throw RequestError.badURL(uri)
    }
    return (components: out, hostHeader: resolvedHostHeader)
  }

  /// Classification of a recognized Google Cloud hostname within a target universe domain.
  private enum UniverseHost: Equatable {
    /// Global service endpoint: `<service>.<universeDomain>`.
    case global
    /// Regional or multi-regional service endpoint: `<service>.<region>.rep.<universeDomain>`.
    case regional
    /// Locational service endpoint: `<region>-<service>.<universeDomain>`.
    case locational
    /// Shared multi-service GFE gateway: `private.<universeDomain>`, `restricted.<universeDomain>`,
    /// `www.<universeDomain>`, or `<endpoint>.p.<universeDomain>`.
    case sharedGateway

    var isServiceHost: Bool {
      switch self {
      case .global, .regional, .locational:
        true
      case .sharedGateway:
        false
      }
    }
  }

  /// Classifies `host` relative to `service` within `universeDomain`, returning `nil` if `host`
  /// is not a recognized global, regional, locational, or shared-gateway host in `universeDomain`.
  ///
  /// Preserves exact case-sensitive matching on `universeDomain` while normalizing DNS hostnames.
  private static func classifyHost(
    _ host: String,
    service: String,
    in universeDomain: String
  ) -> UniverseHost? {
    let suffix = ".\(universeDomain)"
    let hostLower = host.lowercased()
    let prefix: Substring
    if host.hasSuffix(suffix) {
      prefix = host.dropLast(suffix.count).lowercased()[...]
    } else if hostLower.hasSuffix(suffix) {
      prefix = hostLower.dropLast(suffix.count)
    } else {
      return nil
    }

    let serviceLower = service.lowercased()
    let parts = prefix.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.contains("") else {
      return nil
    }
    switch parts.count {
    case 1:
      switch parts[0] {
      case serviceLower:
        return .global
      case "private", "restricted", "www":
        return .sharedGateway
      case let label
      where label.hasSuffix("-\(serviceLower)")
        && isValidDNSLabel(label.dropLast(serviceLower.count + 1)):
        return .locational
      default:
        return nil
      }
    case 2 where parts[1] == "p" && isValidDNSLabel(parts[0]):
      return .sharedGateway
    case 3 where parts[0] == serviceLower && parts[2] == "rep" && isValidDNSLabel(parts[1]):
      return .regional
    default:
      return nil
    }
  }

  /// Returns `true` when `label` is a valid RFC 1123 DNS label (1–63 ASCII alphanumeric or `-`
  /// characters, with no leading or trailing `-`), preserving case sensitivity on the caller's
  /// original string.
  static func isValidDNSLabel(_ label: Substring) -> Bool {
    let utf8 = label.utf8
    guard utf8.count <= 63,
      let first = utf8.first, let last = utf8.last,
      first != UInt8(ascii: "-"), last != UInt8(ascii: "-")
    else {
      return false
    }
    return utf8.allSatisfy { byte in
      (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
        || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
        || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        || byte == UInt8(ascii: "-")
    }
  }

  /// Resolves a fixed caller `override` applied to a Google Cloud `service` template in a single
  /// pass, computing its gRPC `:authority`, HTTP `Host` header, and session-URI `RoutingMode`.
  static func resolveOverride(
    _ override: FixedEndpoint,
    service: String,
    universeDomain: _UniverseDomain
  ) -> _ResolvedEndpoint {
    let customHost = override.uriHost
    let serviceHost = "\(service).\(universeDomain.rawValue)"
    let (hostHeader, authority, routingMode): (String, String, RoutingMode)
    switch classifyHost(customHost, service: service, in: universeDomain.rawValue) {
    case .regional, .locational:
      (hostHeader, authority, routingMode) = (customHost, customHost, .exactOriginOnly)
    case .global:
      let mode: RoutingMode =
        override.port == override.defaultPort ? .globalService(service) : .exactOriginOnly
      (hostHeader, authority, routingMode) = (serviceHost, serviceHost, mode)
    case .sharedGateway:
      // Shared VPC-SC / PSC / `www` gateway in `universeDomain`: route to `<service>.<universeDomain>`.
      (hostHeader, authority, routingMode) = (serviceHost, serviceHost, .sharedGateway(service))
    case nil:
      // Not a recognized host in `universeDomain` (e.g., emulator, custom proxy, `content-*` media
      // REP, or explicit cross-universe host): preserve override host and port verbatim.
      (hostHeader, authority, routingMode) = (customHost, override.authority, .exactOriginOnly)
    }
    return _ResolvedEndpoint(
      target: override,
      universeDomain: universeDomain,
      hostHeader: hostHeader,
      authority: authority,
      routingMode: routingMode
    )
  }
}
