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

/// Encapsulates a validated client endpoint, its universe domain, HTTP `Host` header, and gRPC
/// `:authority` resolved in a single pass.
@_spi(GoogleCloudInternal)
public struct _ResolvedEndpoint: Sendable, Equatable {
  /// Validated base `URLComponents` (`http` or `https` scheme, non-empty `host`, empty `path`,
  /// and `nil` `queryItems`).
  public let baseURL: URLComponents

  /// The canonical default endpoint supplied by the service client (for example,
  /// `"https://storage.googleapis.com"`).
  public let defaultEndpoint: String

  /// The `<service>` prefix extracted when `defaultEndpoint`'s host ends in `.googleapis.com`,
  /// or `nil` for non-universe default endpoints (such as `localhost`).
  public let service: String?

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
    defaultEndpoint: String,
    service: String?,
    universeDomain: _UniverseDomain,
    hostHeader: String,
    authority: String
  ) {
    self.baseURL = baseURL
    self.defaultEndpoint = defaultEndpoint
    self.service = service
    self.universeDomain = universeDomain
    self.hostHeader = hostHeader
    self.authority = authority
  }

  /// Resolves and validates `baseURL`, `hostHeader`, and `authority` from an optional custom
  /// `endpoint`, the service's `defaultEndpoint`, and the resolved `universeDomain`.
  public static func resolve(
    endpoint: String?,
    defaultEndpoint: String,
    universeDomain: _UniverseDomain = .default,
    allowsBareHost: Bool = false
  ) throws -> _ResolvedEndpoint {
    guard !universeDomain.rawValue.isEmpty else {
      throw ClientError.invalidEndpoint("The universe_domain cannot be empty")
    }
    let parsedDefault = try parseEndpoint(
      defaultEndpoint,
      allowsBareHost: allowsBareHost
    )
    let defaultSuffix = ".\(_UniverseDomain.defaultRawValue)"
    let extractedService: String?
    if parsedDefault.host.hasSuffix(defaultSuffix) {
      let candidate = String(parsedDefault.host.dropLast(defaultSuffix.count))
      extractedService = candidate.isEmpty ? nil : candidate
    } else {
      extractedService = nil
    }

    let resolvedBaseURL: URLComponents
    if let endpoint {
      resolvedBaseURL = try parseEndpoint(
        endpoint,
        allowsBareHost: allowsBareHost
      ).components
    } else if !universeDomain.isDefault, let extractedService {
      let targetHost = "\(extractedService).\(universeDomain.rawValue)"
      var substituted = URLComponents()
      substituted.scheme = parsedDefault.components.scheme ?? "https"
      substituted.host = targetHost
      substituted.port = parsedDefault.components.port
      guard
        substituted.host == targetHost,
        substituted.percentEncodedHost == targetHost,
        substituted.url != nil
      else {
        throw ClientError.invalidEndpoint(targetHost)
      }
      resolvedBaseURL = substituted
    } else {
      resolvedBaseURL = parsedDefault.components
    }

    let resolvedOrigin = originAndHeader(
      hasCustomEndpoint: endpoint != nil,
      defaultURL: parsedDefault.components,
      baseURL: resolvedBaseURL,
      service: extractedService,
      universeDomain: universeDomain
    )

    return _ResolvedEndpoint(
      baseURL: resolvedBaseURL,
      defaultEndpoint: defaultEndpoint,
      service: extractedService,
      universeDomain: universeDomain,
      hostHeader: resolvedOrigin.header,
      authority: resolvedOrigin.authority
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
  /// - Throws: `RequestError.badURL(uri)` if `uri` is malformed or relative, contains userinfo, a
  ///   fragment, percent-encoded hostnames, or invalid DNS host labels, uses a different scheme
  ///   (such as an `https` to `http` downgrade) or disallowed port, or targets an untrusted host,
  ///   different service, different region (when pinned), or different universe domain.
  public func resolveRequestURI(
    _ uri: String
  ) throws -> (components: URLComponents, hostHeader: String) {
    // Reject relative or unparsable URIs, embedded credentials, fragments, percent-encoded
    // hostnames, and scheme mismatches (preventing `https` to `http` downgrades).
    guard let parsed = URLComponents(string: uri),
      parsed.user == nil,
      parsed.password == nil,
      parsed.fragment == nil,
      let uriScheme = parsed.scheme?.lowercased(),
      let rawHost = parsed.host,
      !rawHost.isEmpty,
      parsed.percentEncodedHost == rawHost,
      !rawHost.contains("%"),
      parsed.url != nil,
      let baseScheme = self.baseURL.scheme?.lowercased(),
      let baseHost = self.baseURL.host?.lowercased(),
      uriScheme == baseScheme
    else {
      throw RequestError.badURL(uri)
    }
    let uriHost = rawHost.lowercased()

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
    } else if !universeRaw.isEmpty,
      let service = self.service?.lowercased(),
      Self.isValidDNSLabel(service),
      Self.isValidDNSName(baseHost),
      Self.isValidDNSName(uriHost),
      baseHost.hasSuffix(".\(universeRaw)"),
      !Self.isRegionalServiceHost(baseHost, service: service, universeDomain: universeRaw),
      uriHost == "\(service).\(universeRaw)"
        || Self.isRegionalServiceHost(uriHost, service: service, universeDomain: universeRaw),
      uriPort == defaultPort || uriPort == basePort
    {
      // `baseURL` is a non-regional host in `universeDomain` (either `<service>.<universeDomain>`
      // or a VPC-SC / PSC endpoint), and `uri` targets the global or regional `<service>` host in
      // that same universe. Connect directly to `uriHost` only from the global service endpoint;
      // VPC-SC and PSC clients keep connecting via `baseURL` while sending `uriHost` in `Host`.
      if baseHost == "\(service).\(universeRaw)" {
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

  /// Returns `true` when `host` matches a regional (`<service>.<region>.rep.<universeDomain>`) or
  /// locational (`<region>-<service>.<universeDomain>`) hostname for `service` in `universeDomain`.
  private static func isRegionalServiceHost(
    _ host: String,
    service: String,
    universeDomain: String
  ) -> Bool {
    let suffix = ".\(universeDomain)"
    guard !universeDomain.isEmpty, host.hasSuffix(suffix) else { return false }
    let prefix = host.dropLast(suffix.count)
    let parts = prefix.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 3 && parts[0] == service && parts[2] == "rep" {
      return isValidDNSLabel(parts[1])
    }
    if parts.count == 1 && parts[0].hasSuffix("-\(service)") {
      return isValidDNSLabel(parts[0].dropLast(service.count + 1))
    }
    return false
  }

  /// Returns `true` when `host` consists of one or more dot-separated valid ASCII DNS labels.
  private static func isValidDNSName(_ host: String) -> Bool {
    guard !host.isEmpty else { return false }
    return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
      isValidDNSLabel($0)
    }
  }

  /// Returns `true` when `label` is a non-empty ASCII DNS label (`[A-Za-z0-9-]`) without a
  /// leading or trailing hyphen.
  private static func isValidDNSLabel(_ label: some StringProtocol) -> Bool {
    guard !label.isEmpty, !label.hasPrefix("-"), !label.hasSuffix("-") else {
      return false
    }
    return label.utf8.allSatisfy { byte in
      (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
        || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
        || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        || byte == UInt8(ascii: "-")
    }
  }

  /// Parses and normalizes a raw endpoint string into clean origin-only `URLComponents` (`http` or
  /// `https` scheme, non-empty `host`, `nil` `queryItems`, and empty `path`).
  private static func parseEndpoint(
    _ endpoint: String,
    allowsBareHost: Bool
  ) throws -> (components: URLComponents, host: String) {
    guard !endpoint.isEmpty, !endpoint.hasPrefix("/") else {
      throw ClientError.invalidEndpoint(endpoint)
    }
    let normalized: String
    if endpoint.contains("://") {
      normalized = endpoint
    } else if allowsBareHost {
      normalized = "https://\(endpoint)"
    } else {
      throw ClientError.invalidEndpoint(endpoint)
    }
    guard
      var parsed = URLComponents(string: normalized),
      let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = parsed.host,
      !host.isEmpty,
      parsed.percentEncodedHost == host,
      !host.contains("%")
    else {
      throw ClientError.invalidEndpoint(endpoint)
    }
    parsed.scheme = scheme
    parsed.queryItems = nil
    parsed.path = ""
    guard parsed.url != nil else {
      throw ClientError.invalidEndpoint(endpoint)
    }
    return (components: parsed, host: host)
  }

  /// Computes the gRPC `:authority` pseudo-header and HTTP `Host` header for `baseURL`.
  private static func originAndHeader(
    hasCustomEndpoint: Bool,
    defaultURL: URLComponents,
    baseURL: URLComponents,
    service: String?,
    universeDomain: _UniverseDomain
  ) -> (authority: String, header: String) {
    guard let service else {
      // Emulators, endpoint showcase, and test servers pass non-googleapis.com defaults (such as
      // `localhost`) and fall back to the default endpoint's host and port.
      let defaultHost = defaultURL.host ?? ""
      let authority = defaultURL.port.map { "\(defaultHost):\($0)" } ?? defaultHost
      return (authority: authority, header: defaultHost)
    }

    guard hasCustomEndpoint else {
      // No endpoint override provided: use `<service>.<universeDomain>`.
      let host = "\(service).\(universeDomain.rawValue)"
      return (authority: host, header: host)
    }

    let customHost = baseURL.host ?? ""
    let universeSuffix = ".\(universeDomain.rawValue)"
    let defaultSuffix = ".\(_UniverseDomain.defaultRawValue)"
    let prefix: String
    let effectiveUniverseDomain: String

    if customHost.hasSuffix(universeSuffix) {
      prefix = String(customHost.dropLast(universeSuffix.count))
      effectiveUniverseDomain = universeDomain.rawValue
    } else if customHost.hasSuffix(defaultSuffix) {
      prefix = String(customHost.dropLast(defaultSuffix.count))
      effectiveUniverseDomain = _UniverseDomain.defaultRawValue
    } else {
      // Not a GCP universe domain: use the custom endpoint override.
      let authority = baseURL.port.map { "\(customHost):\($0)" } ?? customHost
      return (authority: authority, header: customHost)
    }

    let parts = prefix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    switch parts.count {
    case 3 where parts[2] == "rep" && parts[0] == service:
      // Regional endpoint: `{service}.{region}.rep.<universeDomain>`.
      return (authority: customHost, header: customHost)
    case 1:
      // Locational endpoint: `{region}-{service}.<universeDomain>`.
      let location = parts[0]
      if location.hasSuffix("-\(service)") {
        let region = String(location.dropLast("-\(service)".count))
        if !region.isEmpty {
          return (authority: customHost, header: customHost)
        }
      }
      // Fallback for VPC-SC / PSC or non-matching service.
      let fallback = "\(service).\(effectiveUniverseDomain)"
      return (authority: fallback, header: fallback)
    default:
      // Fallback for VPC-SC / PSC.
      let fallback = "\(service).\(effectiveUniverseDomain)"
      return (authority: fallback, header: fallback)
    }
  }
}
