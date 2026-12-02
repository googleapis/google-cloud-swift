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

/// Represents a normalized [Google Cloud universe domain](https://docs.cloud.google.com/docs/overview#universes_regions_and_zones)
/// (such as `"googleapis.com"`).
///
/// A universe is an isolated Google Cloud environment, such as the standard universe
/// (`googleapis.com`) or a sovereign, air-gapped, or partner deployment.
///
/// Empty strings (`""`) and `nil` configuration values fall back to ``default`` via
/// ``resolveAuth(_:)`` (for credentials) or ``resolveClient(configured:environment:)`` (for client
/// transports). Non-empty values are preserved verbatim for exact case-sensitive comparison per
/// AIP-4110 and validated when constructing endpoint URLs.
@_spi(GoogleCloudInternal)
public struct _UniverseDomain: Sendable, Hashable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The default Google Cloud universe domain string (`"googleapis.com"`).
  public static let defaultRawValue = "googleapis.com"

  /// The environment variable name inspected by client transports (`"GOOGLE_CLOUD_UNIVERSE_DOMAIN"`).
  public static let environmentVariable = "GOOGLE_CLOUD_UNIVERSE_DOMAIN"

  /// The default Google Cloud universe domain (`"googleapis.com"`).
  public static let `default` = _UniverseDomain(defaultRawValue)

  /// The universe domain string.
  public let rawValue: String

  /// Whether this universe domain equals the standard Google Cloud universe (`"googleapis.com"`).
  public var isDefault: Bool {
    rawValue == Self.defaultRawValue
  }

  /// Creates a universe domain wrapping `rawValue` verbatim.
  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  /// Resolves a credential's universe domain from the first non-empty candidate, falling back to
  /// ``default`` (`"googleapis.com"`).
  ///
  /// Intentionally does not consult `GOOGLE_CLOUD_UNIVERSE_DOMAIN`; that environment variable
  /// configures client transports only (see ``resolveClient(configured:environment:)``).
  static func resolveAuth(_ candidates: String?...) -> _UniverseDomain {
    for candidate in candidates {
      if let value = nonEmpty(candidate) {
        return _UniverseDomain(value)
      }
    }
    return .default
  }

  /// Resolves a client's effective universe domain from an explicit configuration option or
  /// `GOOGLE_CLOUD_UNIVERSE_DOMAIN` in `ProcessInfo.processInfo.environment`.
  public static func resolveClient(configured: String?) -> _UniverseDomain {
    resolveClient(configured: configured, environment: ProcessInfo.processInfo.environment)
  }

  /// Resolves a client's effective universe domain in precedence order:
  /// 1. `configured` (when non-empty)
  /// 2. `environment["GOOGLE_CLOUD_UNIVERSE_DOMAIN"]` (when non-empty)
  /// 3. ``default`` (`"googleapis.com"`)
  public static func resolveClient(
    configured: String?,
    environment: [String: String]
  ) -> _UniverseDomain {
    resolveAuth(configured, environment[environmentVariable])
  }

  /// Constructs an `https://<service>.<universeDomain><path>` URL.
  ///
  /// - Throws: ``CredentialsError/parseError(_:)`` if a valid service URL cannot be constructed.
  func serviceURL(service: String, path: String) throws -> URL {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "\(service).\(rawValue)"
    components.path = path.hasPrefix("/") ? path : "/\(path)"
    guard !rawValue.isEmpty, let url = components.url else {
      throw CredentialsError.parseError(
        "Invalid \(service) endpoint URL for universe_domain: '\(rawValue)'"
      )
    }
    return url
  }

  /// Resolves an optional `https` service endpoint URL override against this universe domain, or
  /// constructs `https://<service>.<universeDomain><defaultPath>` when `override` is `nil`,
  /// returning any required `Host` header override for shared multi-service / PSC gateways.
  func resolveServiceEndpoint(
    override: String?,
    service: String,
    defaultPath: String,
    settingName: String,
    requireNonRootPath: Bool = false,
    allowQuery: Bool = true,
    allowCustomHosts: Bool = true
  ) throws -> (url: URL, hostHeader: String?) {
    if let override {
      return try validateServiceEndpoint(
        override,
        service: service,
        settingName: settingName,
        requireNonRootPath: requireNonRootPath,
        allowQuery: allowQuery,
        allowCustomHosts: allowCustomHosts
      )
    }
    return (url: try serviceURL(service: service, path: defaultPath), hostHeader: nil)
  }

  /// Parses and validates an explicit `https` service endpoint URL against this universe domain,
  /// returning both the canonical URL and any `Host` header override required for shared gateways.
  func validateServiceEndpoint(
    _ rawURL: String,
    service: String,
    settingName: String,
    requireNonRootPath: Bool = false,
    allowQuery: Bool = true,
    allowCustomHosts: Bool = true
  ) throws -> (url: URL, hostHeader: String?) {
    guard
      !rawURL.isEmpty,
      let parsed = URLComponents(string: rawURL),
      parsed.scheme?.lowercased() == "https",
      parsed.user == nil,
      parsed.password == nil,
      allowQuery || parsed.query == nil,
      parsed.fragment == nil,
      let host = parsed.host,
      !host.isEmpty,
      !requireNonRootPath || (!parsed.path.isEmpty && parsed.path != "/"),
      let canonicalURL = parsed.url
    else {
      throw CredentialsError.parseError("Invalid \(settingName): '\(rawURL)'")
    }
    let hostHeader = try validateServiceEndpointHost(
      host,
      service: service,
      settingName: settingName,
      allowCustomHosts: allowCustomHosts
    )
    return (url: canonicalURL, hostHeader: hostHeader)
  }

  /// Validates that `host` does not target a conflicting Google Cloud universe domain for `service`,
  /// returning `<service>.<universeDomain>` when `host` is a shared gateway requiring a `Host` override.
  @discardableResult
  func validateServiceEndpointHost(
    _ host: String,
    service: String,
    settingName: String,
    allowCustomHosts: Bool = true
  ) throws -> String? {
    let bareHost =
      (host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2)
      ? String(host.dropFirst().dropLast()) : host
    let bareHostLower = bareHost.lowercased()
    if bareHostLower == "localhost" || bareHost == "127.0.0.1" || bareHost == "::1" {
      return nil
    }
    guard !bareHost.isEmpty else {
      throw CredentialsError.parseError(
        "The \(settingName) host (\(host)) does not match universe_domain (\(rawValue))."
      )
    }

    let hostLower = host.lowercased()
    let serviceLower = service.lowercased()
    let universeSuffix = ".\(rawValue)"

    if host.hasSuffix(universeSuffix) || hostLower.hasSuffix(universeSuffix) {
      let prefixLower = String(hostLower.dropLast(universeSuffix.count))
      guard
        !prefixLower.isEmpty,
        Self.isValidServiceOrGatewayPrefix(
          prefixLower,
          serviceLower: serviceLower,
          isDefaultUniverse: isDefault,
          allowServiceHyphenPrefix: allowCustomHosts
        )
      else {
        throw CredentialsError.parseError(
          "The \(settingName) host (\(host)) does not match universe_domain (\(rawValue))."
        )
      }
      if Self.isSharedGatewayPrefix(prefixLower) {
        return "\(serviceLower).\(rawValue)"
      }
      return nil
    }

    guard allowCustomHosts else {
      throw CredentialsError.parseError(
        "The \(settingName) host (\(host)) does not match universe_domain (\(rawValue))."
      )
    }

    if !isDefault
      && (hostLower == Self.defaultRawValue
        || hostLower.hasSuffix(".\(Self.defaultRawValue)"))
    {
      throw CredentialsError.parseError(
        "The \(settingName) host (\(host)) does not match universe_domain (\(rawValue))."
      )
    }

    if hostLower.contains(".p.") || hostLower.contains(".rep.") {
      throw CredentialsError.parseError(
        "The \(settingName) host (\(host)) does not match universe_domain (\(rawValue))."
      )
    }

    if let firstDot = hostLower.firstIndex(of: ".") {
      let firstLabel = hostLower[..<firstDot]
      if firstLabel == serviceLower
        || firstLabel.hasSuffix("-\(serviceLower)")
        || firstLabel == "private"
        || firstLabel == "restricted"
        || firstLabel == "www"
      {
        throw CredentialsError.parseError(
          "The \(settingName) host (\(host)) does not match universe_domain (\(rawValue))."
        )
      }
    }
    return nil
  }

  /// Returns `true` when `prefixLower` (the subdomain before `.<universeDomain>`) is a shared
  /// multi-service VIP whose requests require an explicit `Host: <service>.<universeDomain>`
  /// header so Google Front End can route them to the target service.
  ///
  /// Matches VPC Service Controls (`private`, `restricted`) and Private Service Connect consumer
  /// endpoints (`<endpoint>.p`, requiring non-empty dot-separated labels before `.p`).
  /// Intentionally excludes `www`, which serves legacy paths such as `/oauth2/v4/token` under its
  /// own `Host` header rather than `oauth2.googleapis.com`.
  private static func isSharedGatewayPrefix(_ prefixLower: String) -> Bool {
    // VPC-SC private/restricted Google Access VIPs.
    if prefixLower == "private" || prefixLower == "restricted" {
      return true
    }
    // Private Service Connect consumer endpoints (`<endpoint>.p.<universeDomain>`):
    // strip the trailing `.p` and ensure every preceding DNS label is non-empty.
    if prefixLower.hasSuffix(".p") {
      let psc = prefixLower.dropLast(2)
      return !psc.isEmpty
        && !psc.split(separator: ".", omittingEmptySubsequences: false).contains("")
    }
    return false
  }

  private static func isValidServiceOrGatewayPrefix(
    _ prefixLower: String,
    serviceLower: String,
    isDefaultUniverse: Bool,
    allowServiceHyphenPrefix: Bool
  ) -> Bool {
    if prefixLower == serviceLower
      || (isDefaultUniverse && prefixLower == "www")
      || isSharedGatewayPrefix(prefixLower)
    {
      return true
    }
    if !prefixLower.contains(".") {
      if prefixLower.hasSuffix("-\(serviceLower)") && prefixLower.count > serviceLower.count + 1 {
        return true
      }
      if allowServiceHyphenPrefix
        && prefixLower.hasPrefix("\(serviceLower)-")
        && prefixLower.count > serviceLower.count + 1
      {
        return true
      }
      return false
    }
    let parts = prefixLower.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 3 && parts[2] == "rep" && !parts[1].isEmpty {
      return parts[0] == serviceLower
        || (parts[0].hasSuffix("-\(serviceLower)") && parts[0].count > serviceLower.count + 1)
    }
    if isDefaultUniverse && parts.count == 2 && parts[0] == serviceLower && !parts[1].isEmpty {
      return true
    }
    return false
  }

  public var description: String {
    rawValue
  }

  public var debugDescription: String {
    "_UniverseDomain(\(String(reflecting: rawValue)))"
  }
}
