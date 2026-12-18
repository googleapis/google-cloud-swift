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

@_spi(GoogleCloudInternal) public import GoogleAuth

/// A service client's default endpoint, explicitly distinguishing universe-substituted Google Cloud
/// service templates from validated fixed non-universe defaults.
@_spi(GoogleCloudInternal)
public struct _ServiceEndpoint: Sendable, Equatable {
  /// Transport profile governing fixed endpoint parsing rules (scheme omission and base path
  /// handling).
  public enum Transport: Sendable, Equatable {
    /// HTTP/REST transport: requires an explicit `http://` or `https://` scheme and preserves
    /// validated non-root base path prefixes.
    case http

    /// gRPC transport: accepts bare `host[:port]` strings (defaulting to `https`) and rejects
    /// non-root base path prefixes.
    case grpc

    var allowsBareHost: Bool {
      switch self {
      case .http: false
      case .grpc: true
      }
    }

    var allowsBasePath: Bool {
      switch self {
      case .http: true
      case .grpc: false
      }
    }
  }

  private enum Kind: Sendable, Equatable {
    /// A universe-parameterized Google Cloud service origin (`https://<service>.<universeDomain>`).
    case service(String)

    /// A fixed default endpoint (for example, `https://localhost:7469` for Showcase or a local test
    /// server) that never undergoes universe-domain substitution.
    case fixed(FixedEndpoint)
  }

  private let kind: Kind

  private init(_ kind: Kind) {
    self.kind = kind
  }

  /// Creates a universe-substituted default endpoint for a single-label Google Cloud `service`
  /// (for example, `.service("storage")`), resolving to `https://<service>.<universeDomain>`.
  public static func service(_ service: String) -> _ServiceEndpoint {
    _ServiceEndpoint(.service(service))
  }

  /// Parses and validates a fixed default endpoint string.
  static func fixed(_ rawEndpoint: String) throws -> _ServiceEndpoint {
    _ServiceEndpoint(.fixed(try FixedEndpoint(rawEndpoint)))
  }

  /// Compatibility adapter for generated clients that still supply a legacy default endpoint string
  /// (such as `"https://secretmanager.googleapis.com"` or `"https://localhost:7469"`).
  ///
  /// Single-label `https://<service>.googleapis.com` defaults on port 443 with no non-root path
  /// prefix map to a service template; all other valid endpoints (including `http://`, custom
  /// ports, `localhost`, multi-label hosts, and—under `.http`—non-root path prefixes) map to a
  /// fixed default.
  ///
  /// - Parameters:
  ///   - rawDefaultEndpoint: The legacy default endpoint string to parse.
  ///   - transport: Transport profile governing bare-host scheme omission and non-root base path
  ///     handling (defaults to `.http`; `.grpc` accepts bare `host[:port]` and rejects non-root
  ///     base paths).
  public static func parseLegacy(
    _ rawDefaultEndpoint: String,
    transport: Transport = .http
  ) throws -> _ServiceEndpoint {
    let parsed = try FixedEndpoint(rawDefaultEndpoint, transport: transport)
    let hostLower = parsed.host.lowercased()
    let defaultSuffix = ".\(_UniverseDomain.defaultRawValue)"
    if parsed.isSecure,
      parsed.port == 443,
      !parsed.hasBasePath,
      hostLower.hasSuffix(defaultSuffix)
    {
      let candidate = hostLower.dropLast(defaultSuffix.count)
      if _ResolvedEndpoint.isValidDNSLabel(candidate) {
        return .service(String(candidate))
      }
    }
    return _ServiceEndpoint(.fixed(parsed))
  }

  /// Resolves and validates `host`, `port`, `isSecure`, `authority`, and session-URI routing
  /// policy for `universeDomain` with an optional caller `endpoint` override string.
  ///
  /// - Parameters:
  ///   - universeDomain: The resolved client universe domain (defaults to `.default`).
  ///   - endpoint: Optional caller-provided endpoint override string.
  ///   - transport: Transport profile governing bare-host scheme omission and non-root base path
  ///     handling (defaults to `.http`; `.grpc` accepts bare `host[:port]` and rejects non-root
  ///     base paths on both overrides and fixed defaults).
  public func resolve(
    universeDomain: _UniverseDomain = .default,
    endpoint: String? = nil,
    transport: Transport = .http
  ) throws -> _ResolvedEndpoint {
    let parsedOverride = try endpoint.map {
      try FixedEndpoint($0, transport: transport)
    }
    guard !universeDomain.rawValue.allSatisfy(\.isWhitespace) else {
      throw ClientError.invalidEndpoint("The universe_domain cannot be empty")
    }
    if let override = parsedOverride,
      universeDomain.rawValue.lowercased() != _UniverseDomain.defaultRawValue
    {
      let overrideHostLower = override.host.lowercased()
      if overrideHostLower == "private.\(_UniverseDomain.defaultRawValue)"
        || overrideHostLower == "restricted.\(_UniverseDomain.defaultRawValue)"
      {
        throw ClientError.invalidEndpoint(
          "GDU PGA endpoint '\(override.host)' cannot be used with universe_domain '\(universeDomain.rawValue)'"
        )
      }
    }

    switch kind {
    case .service(let service):
      guard _ResolvedEndpoint.isValidDNSLabel(service[...]) else {
        throw ClientError.invalidEndpoint("\(service).\(universeDomain.rawValue)")
      }
      if let override = parsedOverride {
        return _ResolvedEndpoint.resolveOverride(
          override,
          service: service,
          universeDomain: universeDomain
        )
      }
      let universeLabels = universeDomain.rawValue.split(
        separator: ".",
        omittingEmptySubsequences: false
      )
      let validatedHost = "\(service).\(universeDomain.rawValue)"
      guard universeLabels.allSatisfy(_ResolvedEndpoint.isValidDNSLabel) else {
        throw ClientError.invalidEndpoint(validatedHost)
      }
      let target = try FixedEndpoint("https://\(validatedHost)")
      return _ResolvedEndpoint(
        target: target,
        universeDomain: universeDomain,
        authority: validatedHost,
        routingMode: .globalService(service)
      )

    case .fixed(let fixedDefault):
      let target = parsedOverride ?? fixedDefault
      guard transport.allowsBasePath || !target.hasBasePath else {
        throw ClientError.invalidEndpoint(target.urlString)
      }
      return _ResolvedEndpoint(
        target: target,
        universeDomain: universeDomain,
        authority: target.authority,
        routingMode: .exactOriginOnly
      )
    }
  }
}
