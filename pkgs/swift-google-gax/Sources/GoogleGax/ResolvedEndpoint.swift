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

public import Foundation
@_spi(GoogleCloudInternal) public import GoogleAuth

/// A validated, fixed origin-only client endpoint (`http` or `https` scheme, non-empty `host`,
/// empty `path`, and `nil` `queryItems`) that never undergoes universe-domain substitution.
///
/// Use `_FixedEndpoint` for caller-provided `ClientOptions.endpoint` overrides and for fixed
/// non-universe default endpoints (such as local emulators, Showcase servers, or custom proxies).
@_spi(GoogleCloudInternal)
public struct _FixedEndpoint: Sendable, Hashable {
  /// Validated origin-only `URLComponents`.
  public let baseURL: URLComponents

  /// Normalized URL scheme (`"http"` or `"https"`).
  public var scheme: String {
    baseURL.scheme ?? "https"
  }

  /// Validated target hostname.
  public var host: String {
    baseURL.host ?? ""
  }

  /// Whether this endpoint uses TLS (`https`).
  public var isSecure: Bool {
    scheme == "https"
  }

  /// Target TCP port, defaulting to `443` for `https` and `80` for `http`.
  public var port: Int {
    baseURL.port ?? (isSecure ? 443 : 80)
  }

  /// Default HTTP `Host` header for direct connections to this fixed endpoint.
  public var hostHeader: String {
    host
  }

  /// Default gRPC HTTP/2 `:authority` value for direct connections to this fixed endpoint.
  public var authority: String {
    baseURL.port.map { "\(host):\($0)" } ?? host
  }

  /// Parses and validates a raw fixed endpoint string into clean origin-only `URLComponents`.
  ///
  /// - Parameters:
  ///   - rawEndpoint: The endpoint string to parse (e.g. `"https://us-central1-storage.googleapis.com"`
  ///     or `"localhost:5678"` when `allowsBareHost` is `true`).
  ///   - allowsBareHost: When `true`, bare `host[:port]` strings without a scheme default to `https`.
  /// - Throws: ``ClientError/invalidEndpoint(_:)`` if `rawEndpoint` is malformed or lacks a valid
  ///   `http`/`https` scheme and non-empty host.
  public init(_ rawEndpoint: String, allowsBareHost: Bool = false) throws {
    guard !rawEndpoint.isEmpty, !rawEndpoint.hasPrefix("/") else {
      throw ClientError.invalidEndpoint(rawEndpoint)
    }
    let normalized: String
    if rawEndpoint.contains("://") {
      normalized = rawEndpoint
    } else if allowsBareHost {
      normalized = "https://\(rawEndpoint)"
    } else {
      throw ClientError.invalidEndpoint(rawEndpoint)
    }
    guard
      var parsed = URLComponents(string: normalized),
      let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = parsed.host,
      !host.isEmpty
    else {
      throw ClientError.invalidEndpoint(rawEndpoint)
    }
    parsed.scheme = scheme
    parsed.queryItems = nil
    parsed.path = ""
    self.baseURL = parsed
  }
}

/// A service client's default endpoint, explicitly distinguishing universe-substituted Google Cloud
/// service templates from fixed non-universe defaults.
@_spi(GoogleCloudInternal)
public enum _DefaultEndpoint: Sendable, Hashable {
  /// A universe-parameterized Google Cloud service endpoint (`<scheme>://<service>.<universeDomain>`).
  case template(_EndpointTemplate)

  /// A fixed default origin (for example, `https://localhost:7469` for Showcase or a local test
  /// server) that never undergoes universe-domain substitution.
  case fixed(_FixedEndpoint)

  /// Creates a universe-substituted default endpoint template for a single-label Google Cloud
  /// `service` (for example, `.service("storage")`).
  public static func service(
    _ service: String,
    scheme: String = "https",
    port: Int? = nil
  ) -> _DefaultEndpoint {
    .template(_EndpointTemplate(scheme: scheme, service: service, port: port))
  }

  /// Parses and validates a fixed default endpoint string.
  public static func fixed(
    _ rawEndpoint: String,
    allowsBareHost: Bool = false
  ) throws -> _DefaultEndpoint {
    .fixed(try _FixedEndpoint(rawEndpoint, allowsBareHost: allowsBareHost))
  }

  /// Compatibility adapter for generated clients that still supply a legacy default endpoint string
  /// (such as `"https://secretmanager.googleapis.com"` or `"https://localhost:7469"`).
  ///
  /// Single-label `<service>.googleapis.com` defaults map to ``template(_:)``; all other valid
  /// origins (including `localhost` and multi-label hosts) map to ``fixed(_:)``.
  public static func parseLegacy(
    _ rawDefaultEndpoint: String,
    allowsBareHost: Bool = false
  ) throws -> _DefaultEndpoint {
    let parsed = try _FixedEndpoint(rawDefaultEndpoint, allowsBareHost: allowsBareHost)
    let defaultSuffix = ".\(_UniverseDomain.defaultRawValue)"
    if parsed.host.hasSuffix(defaultSuffix) {
      let candidate = String(parsed.host.dropLast(defaultSuffix.count))
      if !candidate.isEmpty, !candidate.contains(".") {
        return .template(
          _EndpointTemplate(
            scheme: parsed.scheme,
            service: candidate,
            port: parsed.baseURL.port
          )
        )
      }
    }
    return .fixed(parsed)
  }

  /// The Google Cloud service label if this default is a ``template(_:)``, or `nil` for
  /// ``fixed(_:)`` defaults.
  public var service: String? {
    switch self {
    case .template(let template):
      return template.service
    case .fixed:
      return nil
    }
  }
}

/// Encapsulates a validated client endpoint, its universe domain, HTTP `Host` header, and gRPC
/// `:authority` resolved in a single pass.
@_spi(GoogleCloudInternal)
public struct _ResolvedEndpoint: Sendable, Equatable {
  /// Validated base `URLComponents` (`http` or `https` scheme, non-empty `host`, empty `path`,
  /// and `nil` `queryItems`).
  public let baseURL: URLComponents

  /// The typed default endpoint supplied by the service client (either a universe-substituted
  /// template or a fixed default origin).
  public let defaultEndpoint: _DefaultEndpoint

  /// The `<service>` label when `defaultEndpoint` is a `.template`, or `nil` for fixed defaults.
  public var service: String? {
    defaultEndpoint.service
  }

  /// The resolved universe domain for this client.
  public let universeDomain: _UniverseDomain

  /// Precomputed HTTP `Host` header value for requests to `baseURL`.
  public let hostHeader: String

  /// Precomputed gRPC HTTP/2 `:authority` value for connections to `baseURL`.
  public let authority: String

  /// Whether `baseURL` uses TLS (`https`).
  public var isSecure: Bool {
    baseURL.scheme == "https"
  }

  /// The validated target hostname from `baseURL`.
  public var host: String {
    baseURL.host ?? ""
  }

  /// The target TCP port from `baseURL`, defaulting to `443` for `https` and `80` for `http`.
  public var port: Int {
    baseURL.port ?? (isSecure ? 443 : 80)
  }

  /// Creates a resolved endpoint from already-validated components.
  init(
    baseURL: URLComponents,
    defaultEndpoint: _DefaultEndpoint,
    universeDomain: _UniverseDomain,
    hostHeader: String,
    authority: String
  ) {
    self.baseURL = baseURL
    self.defaultEndpoint = defaultEndpoint
    self.universeDomain = universeDomain
    self.hostHeader = hostHeader
    self.authority = authority
  }

  /// Resolves and validates `baseURL`, `hostHeader`, and `authority` from an optional fixed
  /// caller `endpoint` override, a typed `defaultEndpoint`, and the active `universeDomain`.
  public static func resolve(
    endpoint: _FixedEndpoint?,
    defaultEndpoint: _DefaultEndpoint,
    universeDomain: _UniverseDomain = .default
  ) throws -> _ResolvedEndpoint {
    guard !universeDomain.rawValue.isEmpty else {
      throw ClientError.invalidEndpoint("The universe_domain cannot be empty")
    }

    switch (defaultEndpoint, endpoint) {
    case (.template(let template), nil):
      let targetHost = "\(template.service).\(universeDomain.rawValue)"
      guard let resolvedBaseURL = template.resolveComponents(in: universeDomain) else {
        throw ClientError.invalidEndpoint(targetHost)
      }
      let authority = resolvedBaseURL.port.map { "\(targetHost):\($0)" } ?? targetHost
      return _ResolvedEndpoint(
        baseURL: resolvedBaseURL,
        defaultEndpoint: defaultEndpoint,
        universeDomain: universeDomain,
        hostHeader: targetHost,
        authority: authority
      )

    case (.template(let template), let override?):
      guard template.resolveComponents(in: .default) != nil else {
        throw ClientError.invalidEndpoint("\(template.service).\(_UniverseDomain.defaultRawValue)")
      }
      let resolvedOrigin = originAndHeader(
        override: override,
        service: template.service,
        universeDomain: universeDomain
      )
      return _ResolvedEndpoint(
        baseURL: override.baseURL,
        defaultEndpoint: defaultEndpoint,
        universeDomain: universeDomain,
        hostHeader: resolvedOrigin.header,
        authority: resolvedOrigin.authority
      )

    case (.fixed(let fixedDefault), nil):
      return _ResolvedEndpoint(
        baseURL: fixedDefault.baseURL,
        defaultEndpoint: defaultEndpoint,
        universeDomain: universeDomain,
        hostHeader: fixedDefault.hostHeader,
        authority: fixedDefault.authority
      )

    case (.fixed, let override?):
      return _ResolvedEndpoint(
        baseURL: override.baseURL,
        defaultEndpoint: defaultEndpoint,
        universeDomain: universeDomain,
        hostHeader: override.hostHeader,
        authority: override.authority
      )
    }
  }

  /// Resolves and validates `baseURL`, `hostHeader`, and `authority` from an optional raw `endpoint`
  /// override string, a typed `defaultEndpoint`, and the active `universeDomain`.
  public static func resolve(
    endpoint: String?,
    defaultEndpoint: _DefaultEndpoint,
    universeDomain: _UniverseDomain = .default,
    allowsBareHost: Bool = false
  ) throws -> _ResolvedEndpoint {
    let parsedOverride = try endpoint.map {
      try _FixedEndpoint($0, allowsBareHost: allowsBareHost)
    }
    return try resolve(
      endpoint: parsedOverride,
      defaultEndpoint: defaultEndpoint,
      universeDomain: universeDomain
    )
  }

  /// Compatibility overload accepting a legacy raw `defaultEndpoint` string.
  public static func resolve(
    endpoint: String?,
    defaultEndpoint: String,
    universeDomain: _UniverseDomain = .default,
    allowsBareHost: Bool = false
  ) throws -> _ResolvedEndpoint {
    guard !universeDomain.rawValue.isEmpty else {
      throw ClientError.invalidEndpoint("The universe_domain cannot be empty")
    }
    let parsedDefault = try _DefaultEndpoint.parseLegacy(
      defaultEndpoint,
      allowsBareHost: allowsBareHost
    )
    return try resolve(
      endpoint: endpoint,
      defaultEndpoint: parsedDefault,
      universeDomain: universeDomain,
      allowsBareHost: allowsBareHost
    )
  }

  /// Validates an absolute session `uri` against this endpoint's `baseURL`, `service`, and
  /// `universeDomain`, returning the outbound request `URLComponents` and HTTP `Host` header.
  ///
  /// Routing rules:
  /// - **Exact origin match** (`scheme`, `host`, and effective `port` match `baseURL`): connects to
  ///   `baseURL` and sends `hostHeader` (covers default, regional, emulator, and custom proxy
  ///   endpoints).
  /// - **Same-universe service or regional host from a non-regional universe `baseURL`**:
  ///   - When `baseURL` is the global `<service>.<universeDomain>` endpoint, updates the connection
  ///     host (`components.host`) to follow regional/locational hosts in the same universe.
  ///   - When `baseURL` is a VPC-SC or PSC endpoint (such as `private.<universeDomain>`,
  ///     `restricted.<universeDomain>`, or `<psc>.p.<universeDomain>`), keeps `baseURL` as the
  ///     connection target while setting `hostHeader` to the session URI's target service host.
  /// - **Regional `baseURL` isolation**: a client pinned to a regional/locational endpoint rejects
  ///   session URIs targeting the global host or a different region.
  ///
  /// - Parameter uri: The absolute session URI to validate (for example, from an HTTP `Location`
  ///   header).
  /// - Returns: The outbound request `URLComponents` and its HTTP `Host` header value.
  /// - Throws: `RequestError.badURL(uri)` if `uri` is malformed or relative, contains userinfo or a
  ///   fragment, uses a different scheme (such as an `https` to `http` downgrade) or disallowed
  ///   port, or targets an untrusted host, different service, different region (when pinned), or
  ///   different universe domain.
  public func resolveRequestURI(
    _ uri: String
  ) throws -> (components: URLComponents, hostHeader: String) {
    // Reject relative or unparsable URIs, embedded credentials, fragments, and scheme mismatches
    // (preventing `https` to `http` downgrades).
    guard let parsed = URLComponents(string: uri),
      parsed.user == nil,
      parsed.password == nil,
      parsed.fragment == nil,
      let uriScheme = parsed.scheme?.lowercased(),
      let rawURIHost = parsed.host,
      !rawURIHost.isEmpty,
      let baseScheme = self.baseURL.scheme?.lowercased(),
      let rawBaseHost = self.baseURL.host,
      uriScheme == baseScheme
    else {
      throw RequestError.badURL(uri)
    }

    let uriHost = rawURIHost.lowercased()
    let baseHost = rawBaseHost.lowercased()
    let defaultPort = (uriScheme == "https") ? 443 : 80
    let uriPort = parsed.port ?? defaultPort
    let basePort = self.baseURL.port ?? defaultPort

    // Start from `baseURL` so custom endpoints, VPC-SC VIPs, and PSC endpoints preserve their
    // configured connection origin (`scheme`, `host`, `port`) unless explicitly redirected to a
    // regional service host below.
    var out = self.baseURL
    let resolvedHostHeader: String
    let universeRaw = self.universeDomain.rawValue

    if uriHost == baseHost && uriPort == basePort {
      // Same origin as `baseURL`: keep `baseURL`'s connection target and default `Host` header.
      resolvedHostHeader = self.hostHeader
    } else if let service = self.service,
      let baseKind = Self.classifyHost(rawBaseHost, service: service, in: universeRaw),
      baseKind == .global || baseKind == .other,
      let uriKind = Self.classifyHost(rawURIHost, service: service, in: universeRaw),
      uriKind == .global || uriKind == .regional || uriKind == .locational,
      uriPort == defaultPort || uriPort == basePort
    {
      // `baseURL` is a non-regional host in `universeDomain` (either `<service>.<universeDomain>`
      // or a VPC-SC / PSC endpoint), and `uri` targets the global, regional, or locational
      // `<service>` host in that same universe. Connect directly to `uriHost` only from the global
      // service endpoint; VPC-SC and PSC clients keep connecting via `baseURL` while sending
      // `uriHost` in `Host`.
      if baseKind == .global {
        out.host = uriHost
      }
      resolvedHostHeader = uriHost
    } else {
      throw RequestError.badURL(uri)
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

  /// Classification of a hostname within a Google Cloud universe domain.
  private enum UniverseHost: Equatable {
    /// Global service endpoint: `<service>.<universeDomain>`.
    case global
    /// Regional service endpoint: `<service>.<region>.rep.<universeDomain>`.
    case regional
    /// Locational service endpoint: `<region>-<service>.<universeDomain>`.
    case locational
    /// Any other host inside `<universeDomain>` (e.g., VPC-SC `private`/`restricted`, PSC
    /// `<endpoint>.p`, or `www`).
    case other
  }

  /// Classifies `host` relative to `service` within `universeDomain`, returning `nil` if `host`
  /// does not belong to `universeDomain`.
  ///
  /// Preserves AIP-4110 exact case-sensitive matching on `universeDomain` while normalizing DNS
  /// hostnames.
  private static func classifyHost(
    _ host: String,
    service: String,
    in universeDomain: String
  ) -> UniverseHost? {
    guard !universeDomain.isEmpty else { return nil }
    let suffix = ".\(universeDomain)"
    let hostLower = host.lowercased()
    let prefix: String
    if host.hasSuffix(suffix) {
      prefix = host.dropLast(suffix.count).lowercased()
    } else if hostLower.hasSuffix(suffix) {
      prefix = String(hostLower.dropLast(suffix.count))
    } else {
      return nil
    }

    let serviceLower = service.lowercased()
    let parts = prefix.split(separator: ".", omittingEmptySubsequences: false)
    switch parts.count {
    case 1:
      let label = parts[0]
      if label == serviceLower {
        return .global
      }
      if label.hasSuffix("-\(serviceLower)") {
        let region = label.dropLast(serviceLower.count + 1)
        if isValidDNSLabel(region) {
          return .locational
        }
      }
      return .other
    case 3 where parts[0] == serviceLower && parts[2] == "rep" && isValidDNSLabel(parts[1]):
      return .regional
    default:
      return .other
    }
  }

  /// Returns `true` when `label` (already lowercased) is a valid RFC 1123 DNS label (non-empty
  /// ASCII alphanumeric or `-`, with no leading or trailing `-`).
  private static func isValidDNSLabel(_ label: Substring) -> Bool {
    guard !label.isEmpty, let first = label.first, let last = label.last,
      first != "-", last != "-"
    else {
      return false
    }
    return label.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "0" && scalar <= "9")
        || scalar == "-"
    }
  }

  /// Computes the gRPC `:authority` pseudo-header and HTTP `Host` header for a fixed caller
  /// `override` applied to a Google Cloud `service` template.
  private static func originAndHeader(
    override: _FixedEndpoint,
    service: String,
    universeDomain: _UniverseDomain
  ) -> (authority: String, header: String) {
    let customHost = override.host
    let match: (kind: UniverseHost, domain: String)?
    if let kind = classifyHost(customHost, service: service, in: universeDomain.rawValue) {
      match = (kind, universeDomain.rawValue)
    } else if !universeDomain.isDefault,
      let kind = classifyHost(customHost, service: service, in: _UniverseDomain.defaultRawValue)
    {
      match = (kind, _UniverseDomain.defaultRawValue)
    } else {
      match = nil
    }

    guard let (kind, effectiveUniverseDomain) = match else {
      // Not a GCP universe host (e.g., emulator or custom proxy): preserve override host and port.
      return (authority: override.authority, header: override.hostHeader)
    }

    switch kind {
    case .regional, .locational:
      return (authority: customHost, header: customHost)
    case .global, .other:
      // Global service endpoint or shared VPC-SC / PSC gateway: route to `<service>.<domain>`.
      let fallback = "\(service).\(effectiveUniverseDomain)"
      return (authority: fallback, header: fallback)
    }
  }
}
