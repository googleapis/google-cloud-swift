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

import Synchronization

/// An opaque entity tag identifying a specific version of a cached authentication resource.
///
/// Inspired by HTTP entity tags (`ETag`), an `EntityTag` allows callers that derive
/// transport-specific header representations from ``AuthHeaders`` to detect whether the
/// underlying authentication data has changed since the last call to
/// ``Credentials/headers(ifNoneMatch:)``.
///
/// An `EntityTag` is valid only within the lifetime of the current process and must not be
/// persisted across process launches or sent over the network.
@_spi(GoogleCloudInternal)
public struct EntityTag: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
  private static let generator = Atomic<UInt64>(1)
  private let rawValue: UInt64

  /// Creates a new, process-unique entity tag.
  init() {
    let (oldValue, _) = Self.generator.wrappingAdd(1, ordering: .relaxed)
    self.rawValue = oldValue
  }

  /// A textual representation of the entity tag.
  public var description: String {
    debugDescription
  }

  /// A debug textual representation of the entity tag.
  public var debugDescription: String {
    "EntityTag(\(self.rawValue))"
  }
}

/// A resource returned by a caching provider that may be unchanged since a caller's last fetch.
///
/// Pass the ``EntityTag`` returned by a previous call into ``Credentials/headers(ifNoneMatch:)``
/// to avoid re-encoding or reallocating derived request headers when the underlying cached
/// credentials have not changed:
///
/// ```swift
/// switch try await credentials.headers(ifNoneMatch: cachedEntityTag) {
/// case .notModified:
///   // Reuse the previously converted headers.
///   break
/// case let .new(entityTag, headers):
///   cachedEntityTag = entityTag
///   cachedTransportHeaders = convert(headers)
/// @unknown default:
///   break
/// }
/// ```
///
/// - Note: As `GoogleAuth` evolves, new cases may be added to this enumeration in minor or patch
///   releases. Always include an `@unknown default:` clause when switching over `CacheableResource`.
@_spi(GoogleCloudInternal)
public enum CacheableResource<Value> {
  /// The resource has not changed since the supplied ``EntityTag`` was issued, so any cached
  /// representation derived from the previous value remains valid.
  case notModified

  /// The resource is new or has changed since the supplied ``EntityTag`` was issued.
  ///
  /// - Parameters:
  ///   - entityTag: The opaque tag identifying this version of `value`. Pass this tag on subsequent
  ///     calls to detect whether the resource has changed.
  ///   - value: The current resource value.
  case new(entityTag: EntityTag, value: Value)
}

extension CacheableResource: Sendable where Value: Sendable {}
extension CacheableResource: Equatable where Value: Equatable {}
extension CacheableResource: Hashable where Value: Hashable {}

extension CacheableResource where Value == AccessToken {
  /// Converts a cacheable access token into cacheable authentication headers without allocating
  /// headers when the token is unmodified.
  func makeAuthHeaders(quotaProjectID: String?) -> CacheableResource<AuthHeaders> {
    switch self {
    case .notModified:
      return .notModified
    case let .new(entityTag, token):
      var headers: AuthHeaders = [("Authorization", "\(token.tokenType) \(token.token)")]
      if let quotaProjectID, !quotaProjectID.isEmpty {
        headers.append(name: "x-goog-user-project", value: quotaProjectID)
      }
      return .new(entityTag: entityTag, value: headers)
    }
  }
}

/// Internal permanent error used when a credential provider violates the `ifNoneMatch: nil`
/// contract by returning `.notModified`.
struct UnexpectedNotModifiedError: ClassifiedAuthError, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  var errorDisposition: TokenErrorDisposition { .permanent }

  var description: String {
    "Credential provider returned notModified when no entity tag was supplied."
  }

  var debugDescription: String {
    "UnexpectedNotModifiedError()"
  }
}
