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
/// AIP-4110 and validated when materializing endpoint templates.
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

  public var description: String {
    rawValue
  }

  public var debugDescription: String {
    "_UniverseDomain(\(String(reflecting: rawValue)))"
  }
}
