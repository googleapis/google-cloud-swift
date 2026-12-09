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
/// For credentials, ``resolveAuth(configured:fallback:)`` treats `nil` and empty strings (`""`) as
/// unset and falls back to ``default``. For client transports, ``resolveClient(configured:environment:)``
/// preserves any non-`nil` `configured` value verbatim (so explicit empty or whitespace-only values
/// fail fast during endpoint resolution), while treating `nil` and empty/whitespace-only
/// `GOOGLE_CLOUD_UNIVERSE_DOMAIN` values as unset. Non-empty values are preserved verbatim for
/// exact case-sensitive comparison and validated when materializing endpoint templates.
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

  /// Creates a universe domain from a non-empty optional string, returning `nil` for `nil` or `""`.
  init?(nonEmpty rawValue: String?) {
    guard let rawValue, !rawValue.isEmpty else {
      return nil
    }
    self.rawValue = rawValue
  }

  /// Resolves a credential's universe domain in precedence order:
  /// 1. `configured` (when non-empty)
  /// 2. `fallback` (when non-empty, such as a credential file's `"universe_domain"`)
  /// 3. ``default`` (`"googleapis.com"`)
  ///
  /// Intentionally does not consult `GOOGLE_CLOUD_UNIVERSE_DOMAIN`; that environment variable
  /// configures client transports only (see ``resolveClient(configured:environment:)``).
  static func resolveAuth(configured: String?, fallback: String? = nil) -> _UniverseDomain {
    Self(nonEmpty: configured) ?? Self(nonEmpty: fallback) ?? .default
  }

  /// Resolves a client's effective universe domain in precedence order:
  /// 1. `configured` (when non-`nil`, preserved verbatim; empty or whitespace-only strings are
  ///    rejected during endpoint resolution rather than falling back)
  /// 2. `environment["GOOGLE_CLOUD_UNIVERSE_DOMAIN"]` (when non-empty and not whitespace-only,
  ///    preserved verbatim; defaults to `ProcessInfo.processInfo.environment` when `environment`
  ///    is `nil`)
  /// 3. ``default`` (`"googleapis.com"`)
  public static func resolveClient(
    configured: String?,
    environment: [String: String]? = nil
  ) -> _UniverseDomain {
    if let configured {
      return _UniverseDomain(configured)
    }
    let effectiveEnvironment = environment ?? ProcessInfo.processInfo.environment
    if let envValue = effectiveEnvironment[environmentVariable],
      !envValue.allSatisfy(\.isWhitespace)
    {
      return _UniverseDomain(envValue)
    }
    return .default
  }

  public var description: String {
    rawValue
  }

  public var debugDescription: String {
    "_UniverseDomain(\(String(reflecting: rawValue)))"
  }
}
