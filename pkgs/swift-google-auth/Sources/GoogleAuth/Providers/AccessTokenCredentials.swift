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

/// An authentication provider backed by an ``AccessTokenProvider``.
final class AccessTokenCredentials: CredentialsProvider, AccessTokenProvider, Sendable,
  CustomStringConvertible,
  CustomDebugStringConvertible
{
  private let provider: any AccessTokenProvider
  private let lastTaggedToken = Mutex<(token: AccessToken, entityTag: EntityTag)?>(nil)
  let quotaProjectID: String?
  let universeDomain: _UniverseDomain

  init(config: AccessTokenConfig) {
    self.provider = config.provider
    self.quotaProjectID = nonEmpty(config.quotaProjectID)
    self.universeDomain = _UniverseDomain.resolveAuth(configured: config.universeDomain)
  }

  func accessToken() async throws -> AccessToken {
    do {
      return try await provider.accessToken()
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as CredentialsError {
      throw error
    } catch {
      throw CredentialsError.cannotFetchToken(
        message: "Could not fetch access token from custom provider.",
        underlyingError: error
      )
    }
  }

  func headers(ifNoneMatch entityTag: EntityTag?) async throws -> CacheableResource<AuthHeaders> {
    let validToken = try await self.accessToken()
    let resolvedTag = self.lastTaggedToken.withLock { state -> EntityTag in
      if let existing = state, existing.token == validToken {
        return existing.entityTag
      }
      let newTag = EntityTag()
      state = (token: validToken, entityTag: newTag)
      return newTag
    }
    if let entityTag, entityTag == resolvedTag {
      return .notModified
    }
    var headers: AuthHeaders = [("Authorization", "\(validToken.tokenType) \(validToken.token)")]
    if let quotaProjectID = self.quotaProjectID {
      headers.append(name: "x-goog-user-project", value: quotaProjectID)
    }
    return .new(entityTag: resolvedTag, value: headers)
  }

  func universeDomain() async throws -> _UniverseDomain {
    return self.universeDomain
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    let quotaDescription = quotaProjectID.map(String.init(reflecting:)) ?? "nil"
    return
      "AccessTokenCredentials(provider: AccessTokenProvider, quotaProjectID: \(quotaDescription), universeDomain: \(String(reflecting: universeDomain.rawValue)))"
  }
}
