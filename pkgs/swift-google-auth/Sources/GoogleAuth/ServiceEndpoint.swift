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

/// A universe-domain-parameterized endpoint template for a Google Cloud service.
///
/// Unlike a fixed endpoint URL (which is used verbatim regardless of the active universe domain),
/// an endpoint template constructs its hostname by combining a single-label ``service`` name with
/// a ``_UniverseDomain`` (`<service>.<universeDomain>`).
@_spi(GoogleCloudInternal)
public struct _EndpointTemplate: Sendable, Hashable {
  /// The normalized URL scheme (`"http"` or `"https"`).
  public let scheme: String

  /// The single-label Google Cloud service name (for example, `"storage"`, `"sts"`,
  /// `"iamcredentials"`, or `"oauth2"`).
  public let service: String

  /// Optional explicit TCP port (typically `nil`).
  public let port: Int?

  /// Optional URL path (empty for origin-only client endpoints, or a service path such as
  /// `"/v1/token"` for auth endpoints).
  public let path: String

  /// Creates an endpoint template for `service`.
  public init(
    scheme: String = "https",
    service: String,
    port: Int? = nil,
    path: String = ""
  ) {
    self.scheme = scheme.lowercased()
    self.service = service
    self.port = port
    self.path = path
  }

  /// Materializes `<scheme>://<service>.<universeDomain>[:port][path]` into validated
  /// `URLComponents`, or returns `nil` if `scheme`, `service`, or `universeDomain` cannot form a
  /// valid, unescaped host component.
  public func resolveComponents(in universeDomain: _UniverseDomain) -> URLComponents? {
    guard
      scheme == "http" || scheme == "https",
      !service.isEmpty,
      !service.contains("."),
      !universeDomain.rawValue.isEmpty
    else {
      return nil
    }
    let targetHost = "\(service).\(universeDomain.rawValue)"
    var components = URLComponents()
    components.scheme = scheme
    components.host = targetHost
    components.port = port
    if !path.isEmpty {
      components.path = path.hasPrefix("/") ? path : "/\(path)"
    }
    guard
      components.host == targetHost,
      components.percentEncodedHost == targetHost,
      components.url != nil
    else {
      return nil
    }
    return components
  }

  /// Materializes this template into a concrete `URL` in `universeDomain`.
  public func resolveURL(in universeDomain: _UniverseDomain) -> URL? {
    resolveComponents(in: universeDomain)?.url
  }

  /// Materializes this template into a concrete `URL` in `universeDomain`, throwing
  /// ``CredentialsError/parseError(_:)`` if a valid URL cannot be constructed.
  func url(in universeDomain: _UniverseDomain) throws -> URL {
    guard let url = resolveURL(in: universeDomain) else {
      throw CredentialsError.parseError(
        "Invalid \(service) endpoint URL for universe_domain: '\(universeDomain.rawValue)'"
      )
    }
    return url
  }
}

/// A validated, fixed `https` URL supplied by a credential configuration or caller.
///
/// Fixed auth URLs are used verbatim without universe-domain substitution, hostname pattern
/// classification, or `Host` header rewriting.
struct FixedAuthURL: Sendable, Hashable {
  let url: URL

  init(
    _ rawURL: String,
    settingName: String,
    requireNonRootPath: Bool = false,
    allowQuery: Bool = true
  ) throws {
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
      !requireNonRootPath || (!parsed.path.isEmpty && parsed.path != "/"),
      let canonicalURL = parsed.url
    else {
      throw CredentialsError.parseError("Invalid \(settingName): '\(rawURL)'")
    }
    self.url = canonicalURL
  }

  init(
    _ url: URL,
    settingName: String,
    requireNonRootPath: Bool = false,
    allowQuery: Bool = true
  ) throws {
    try self.init(
      url.absoluteString,
      settingName: settingName,
      requireNonRootPath: requireNonRootPath,
      allowQuery: allowQuery
    )
  }
}

/// An authentication service endpoint that is either a universe-parameterized template or a fixed
/// caller/credential-provided URL.
enum AuthServiceEndpoint: Sendable, Hashable {
  case template(_EndpointTemplate)
  case fixed(FixedAuthURL)

  func resolveURL(in universeDomain: _UniverseDomain) throws -> URL {
    switch self {
    case .template(let template):
      return try template.url(in: universeDomain)
    case .fixed(let fixed):
      return fixed.url
    }
  }
}
