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

/// An authentication service endpoint that is either a universe-parameterized Google Cloud service
/// path (`https://<service>.<universeDomain><path>`) or a validated fixed `https` URL supplied by
/// a credential configuration or caller.
///
/// Fixed auth URLs are used verbatim without universe-domain substitution, hostname pattern
/// classification, or `Host` header rewriting.
struct AuthServiceEndpoint: Sendable, Hashable {
  private enum Kind: Sendable, Hashable {
    case service(String, path: String)
    case fixed(URL)
  }

  private let kind: Kind

  private init(_ kind: Kind) {
    self.kind = kind
  }

  /// Creates a universe-parameterized Google Cloud auth service endpoint
  /// (`https://<service>.<universeDomain><path>`).
  static func service(_ service: String, path: String) -> AuthServiceEndpoint {
    AuthServiceEndpoint(.service(service, path: path))
  }

  /// Parses and validates a fixed `https` auth endpoint URL string.
  static func fixed(
    _ rawURL: String,
    settingName: String,
    requireNonRootPath: Bool = false,
    allowQuery: Bool = true
  ) throws -> AuthServiceEndpoint {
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
      host != "[]",
      let encodedHost = parsed.percentEncodedHost,
      !encodedHost.contains("%"),
      encodedHost == host || encodedHost == "[\(host)]",
      !requireNonRootPath || (!parsed.path.isEmpty && parsed.path != "/"),
      let canonicalURL = parsed.url
    else {
      throw CredentialsError.parseError("Invalid \(settingName): '\(rawURL)'")
    }
    return AuthServiceEndpoint(.fixed(canonicalURL))
  }

  /// Resolves this endpoint into a concrete `https` URL for `universeDomain`, throwing
  /// ``CredentialsError/parseError(_:)`` if a valid service URL cannot be constructed.
  func resolve(universeDomain: _UniverseDomain = .default) throws -> URL {
    switch kind {
    case .service(let service, let path):
      let universeLabels = universeDomain.rawValue.split(
        separator: ".",
        omittingEmptySubsequences: false
      )
      guard
        Self.isValidDNSLabel(service[...]),
        universeLabels.allSatisfy(Self.isValidDNSLabel)
      else {
        throw CredentialsError.parseError(
          "Invalid \(service) endpoint URL for universe_domain: '\(universeDomain.rawValue)'"
        )
      }
      let targetHost = "\(service).\(universeDomain.rawValue)"
      var components = URLComponents()
      components.scheme = "https"
      components.host = targetHost
      if !path.isEmpty {
        components.path = path.hasPrefix("/") ? path : "/\(path)"
      }
      guard
        components.host == targetHost,
        components.percentEncodedHost == targetHost,
        let url = components.url
      else {
        throw CredentialsError.parseError(
          "Invalid \(service) endpoint URL for universe_domain: '\(universeDomain.rawValue)'"
        )
      }
      return url
    case .fixed(let url):
      return url
    }
  }

  /// Returns `true` when `label` is a valid RFC 1123 DNS label (1–63 ASCII alphanumeric or `-`
  /// characters, with no leading or trailing `-`), preserving case sensitivity on the caller's
  /// original string.
  private static func isValidDNSLabel(_ label: Substring) -> Bool {
    guard !label.isEmpty, label.utf8.count <= 63,
      let first = label.first, let last = label.last,
      first != "-", last != "-"
    else {
      return false
    }
    return label.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "A" && scalar <= "Z")
        || (scalar >= "0" && scalar <= "9")
        || scalar == "-"
    }
  }
}
