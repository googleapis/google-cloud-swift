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
import enum NIOCore.SocketAddress

/// A validated fixed client endpoint (`http` or `https` scheme, non-empty `host`, normalized
/// base `percentEncodedPath` with trailing slashes stripped, and `nil` `queryItems`) that never
/// undergoes universe-domain substitution.
///
/// Used internally for caller-provided `ClientOptions.endpoint` overrides and for fixed
/// non-universe default endpoints (such as local emulators, Showcase servers, or custom proxies).
struct FixedEndpoint: Sendable, Equatable {
  /// Validated `URLComponents` with normalized scheme, host, port, optional base path prefix, and
  /// `nil` `queryItems`.
  let baseURL: URLComponents

  /// Validated target hostname or unbracketed IP address normalized to ASCII lowercase (for
  /// example, `"::1"` for `"http://[::1]:8080"` or `"storage.tpc.example"` for
  /// `"https://STORAGE.TPC.EXAMPLE"`), suitable for socket and DNS resolvers.
  let host: String

  /// RFC 3986 URI host normalized to ASCII lowercase and preserving brackets for IPv6 literals
  /// (for example, `"[::1]"`).
  let uriHost: String

  /// Whether this endpoint includes a non-root base path prefix (for example, `"/prefix"`).
  var hasBasePath: Bool {
    !baseURL.percentEncodedPath.isEmpty
  }

  /// Whether this endpoint uses TLS (`https`).
  var isSecure: Bool {
    baseURL.scheme == "https"
  }

  /// Default TCP port for this endpoint's scheme (`443` for `https`, `80` for `http`).
  var defaultPort: Int {
    isSecure ? 443 : 80
  }

  /// Target TCP port, defaulting to `443` for `https` and `80` for `http`.
  var port: Int {
    baseURL.port ?? defaultPort
  }

  /// RFC 3986 `host[:port]` authority for HTTP `Host` and gRPC `:authority`, preserving brackets
  /// for IPv6 literals and including `:port` only when non-default for the scheme.
  var authority: String {
    port == defaultPort ? uriHost : "\(uriHost):\(port)"
  }

  /// Parses and validates a raw fixed endpoint string into normalized `URLComponents`
  /// (preserving any non-root base path prefix with trailing slashes stripped and clearing query
  /// parameters).
  ///
  /// - Parameters:
  ///   - rawEndpoint: The endpoint string to parse (e.g. `"https://us-central1-storage.googleapis.com"`
  ///     or `"localhost:5678"` under `.grpc`).
  ///   - transport: Transport profile governing bare-host scheme omission and non-root base paths
  ///     (`.http` requires an explicit scheme and allows validated non-root base paths; `.grpc`
  ///     accepts bare `host[:port]` strings defaulting to `https` and rejects non-root base paths).
  /// - Throws: ``ClientError/invalidEndpoint(_:)`` if `rawEndpoint` is malformed, lacks a valid
  ///   `http`/`https` scheme and non-empty host, or carries a non-root base path under `.grpc`.
  init(_ rawEndpoint: String, transport: _ServiceEndpoint.Transport = .http) throws {
    guard !rawEndpoint.isEmpty, !rawEndpoint.hasPrefix("/") else {
      throw ClientError.invalidEndpoint(rawEndpoint)
    }
    let normalized: String
    if rawEndpoint.contains("://") {
      normalized = rawEndpoint
    } else if transport == .grpc {
      normalized = "https://\(rawEndpoint)"
    } else {
      throw ClientError.invalidEndpoint(rawEndpoint)
    }
    guard
      var parsed = URLComponents(string: normalized),
      parsed.user == nil,
      parsed.password == nil,
      parsed.fragment == nil,
      let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let parsedHost = Self.parseHost(from: parsed)
    else {
      throw ClientError.invalidEndpoint(rawEndpoint)
    }
    parsed.scheme = scheme
    parsed.percentEncodedHost = parsedHost.uriHost
    parsed.queryItems = nil
    var basePath = parsed.percentEncodedPath
    while basePath.hasSuffix("/") {
      basePath.removeLast()
    }
    if !basePath.isEmpty {
      guard transport == .http, Self.hasSafePathSegments(basePath) else {
        throw ClientError.invalidEndpoint(rawEndpoint)
      }
    }
    parsed.percentEncodedPath = basePath
    self.baseURL = parsed
    self.host = parsedHost.host
    self.uriHost = parsedHost.uriHost
  }

  /// Returns `true` when `percentEncodedPath` decodes as valid UTF-8 and contains no `.` or `..`
  /// dot segments (including across percent-encoded slashes or dots).
  static func hasSafePathSegments(_ percentEncodedPath: String) -> Bool {
    guard let decoded = percentEncodedPath.removingPercentEncoding else {
      return false
    }
    return !decoded.split(separator: "/").contains { $0 == "." || $0 == ".." }
  }

  /// Extracts and validates the target host from `components`, returning both the unbracketed
  /// `host` (for socket/DNS resolvers) and the RFC 3986 `uriHost` (bracketed for IPv6 literals,
  /// for HTTP `Host` and gRPC `:authority`), both normalized to ASCII lowercase per RFC 3986.
  static func parseHost(
    from components: URLComponents
  ) -> (host: String, uriHost: String)? {
    guard
      let rawHost = components.host,
      !rawHost.isEmpty,
      let encodedHost = components.percentEncodedHost,
      !encodedHost.contains("%")
    else {
      return nil
    }
    if encodedHost.hasPrefix("[") || encodedHost.hasSuffix("]")
      || rawHost.contains("[") || rawHost.contains("]") || rawHost.contains(":")
    {
      let inner: String
      if encodedHost.hasPrefix("[") && encodedHost.hasSuffix("]") {
        inner = String(encodedHost.dropFirst().dropLast())
      } else if !encodedHost.contains("[") && !encodedHost.contains("]") {
        // Defensive fallback if a platform's `URLComponents` strips brackets from IPv6 literals.
        inner = encodedHost
      } else {
        return nil
      }
      guard isValidIPv6Literal(inner) else {
        return nil
      }
      let lowered = asciiLowercased(inner)
      return (host: lowered, uriHost: "[\(lowered)]")
    }
    guard encodedHost == rawHost else {
      return nil
    }
    let lowered = asciiLowercased(rawHost)
    return (host: lowered, uriHost: lowered)
  }

  /// Normalizes ASCII uppercase bytes (`A`–`Z`) to lowercase (`a`–`z`) per RFC 3986 §6.2.2.1.
  private static func asciiLowercased(_ value: String) -> String {
    String(
      decoding: value.utf8.map { byte in
        (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ? byte &+ 32 : byte
      },
      as: UTF8.self
    )
  }

  /// Returns `true` when `candidate` is a valid, unbracketed RFC 4291 IPv6 address literal
  /// without a zone identifier.
  private static func isValidIPv6Literal(_ candidate: String) -> Bool {
    guard
      !candidate.isEmpty,
      !candidate.utf8.contains(0),
      case .v6 = try? SocketAddress(ipAddress: candidate, port: 0)
    else {
      return false
    }
    return true
  }
}
