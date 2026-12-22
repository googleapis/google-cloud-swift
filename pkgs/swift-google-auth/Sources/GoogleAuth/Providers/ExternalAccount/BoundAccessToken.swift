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
import NIOSSL

/// An OAuth 2.0 access token paired atomically with the optional mTLS client `TLSConfiguration`
/// presented when minting it.
///
/// Storing the token and its bound client certificate together inside `TokenCache` guarantees that
/// downstream callers (such as `ImpersonatedTokenProvider` calling `iamcredentials.mtls.*`) always
/// present the exact client certificate that minted the cached STS token, even if the on-disk
/// certificate rotates while the STS token remains cached.
struct BoundAccessToken: ExpiringToken, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The minted OAuth 2.0 access token.
  let accessToken: AccessToken

  /// The client `TLSConfiguration` presented during the mTLS token exchange, or `nil` for
  /// non-mTLS token exchanges.
  let tlsConfiguration: TLSConfiguration?

  var expirationDate: Date? {
    accessToken.expirationDate
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "BoundAccessToken(accessToken: \(accessToken.debugDescription), "
      + "hasTLSConfiguration: \(tlsConfiguration != nil))"
  }
}
