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

/// Runner policy profile and fixture loader for endpoint computation conformance tests.
///
/// Fixture schemas are defined in
/// `conformance/endpoints/v1/proto/google/cloud/conformance/endpoints/v1/tests.proto`
/// (https://github.com/googleapis/gapic-showcase/pull/1729). Swift's universe domain and endpoint
/// resolution semantics are documented in `doc/design/universe_domain.md` and
/// `doc/design/endpoint_resolution.md`.
enum ConformanceFixture {
  /// Ecosystem precedence policy for resolving `GOOGLE_CLOUD_UNIVERSE_DOMAIN` against a
  /// programmatic client option (`PrecedencePolicy` in `tests.proto`).
  ///
  /// Test cases whose `precedencePolicy` field is omitted (`nil`, representing ProtoJSON
  /// `PRECEDENCE_POLICY_UNSPECIFIED`) apply to every policy; cases with a specific value run only
  /// on SDKs matching that policy.
  enum PrecedencePolicy: String, Decodable, Sendable, Equatable {
    /// Programmatic client option overrides `GOOGLE_CLOUD_UNIVERSE_DOMAIN`
    /// (Go, Java, Python, .NET, Node.js, PHP, Ruby, Dart, Swift).
    case optionsFirst = "OPTIONS_FIRST"
    /// `GOOGLE_CLOUD_UNIVERSE_DOMAIN` overrides a programmatic client option (C++, Rust).
    case envFirst = "ENV_FIRST"
  }

  /// Swift resolves an explicit `ClientOptions.universeDomain` before falling back to
  /// `GOOGLE_CLOUD_UNIVERSE_DOMAIN` (see `doc/design/universe_domain.md`).
  static let precedencePolicy: PrecedencePolicy = .optionsFirst

  /// Client transport profile governing scheme omission and base-path handling
  /// (`TransportProfile` in `tests.proto`).
  enum TransportProfile: String, Decodable, Sendable, Equatable {
    /// Explicit `http://` or `https://` scheme required; non-root base paths are preserved.
    case http = "HTTP"
    /// Bare `host[:port]` accepted (defaults to `https`); non-root base paths are rejected.
    case grpc = "GRPC"
  }

  /// Policy for direct shared-gateway endpoint overrides (`private.<ud>`, `restricted.<ud>`,
  /// `www.<ud>`, and `<ep>.p.<ud>`; `SharedGatewayPolicy` in `tests.proto`).
  ///
  /// Test cases whose `sharedGatewayPolicy` field is omitted (`nil`, representing ProtoJSON
  /// `SHARED_GATEWAY_POLICY_UNSPECIFIED`) apply under every policy; cases with a specific value
  /// run only on SDKs matching that policy.
  enum SharedGatewayPolicy: String, Decodable, Sendable, Equatable {
    /// Dial the shared gateway while sending the logical `<service>.<ud>` `Host` / `:authority`.
    case rewriteAuthority = "REWRITE_AUTHORITY"
    /// Legacy DNS-only posture: preserve the gateway authority verbatim and pin the exact origin.
    case verbatimPassthrough = "VERBATIM_PASSTHROUGH"
  }

  /// Swift rewrites `Host` / `:authority` to `<service>.<universeDomain>` when dialing a shared
  /// gateway (see `doc/design/endpoint_resolution.md`).
  static let sharedGatewayPolicy: SharedGatewayPolicy = .rewriteAuthority

  /// Loads and decodes a JSON fixture bundled under `Tests/EndpointConformance/Fixtures/`.
  static func load<T: Decodable>(_ name: String, as type: T.Type = T.self) -> T {
    guard
      let url = Bundle.module.url(
        forResource: name,
        withExtension: "json",
        subdirectory: "Fixtures"
      )
    else {
      preconditionFailure("Missing conformance fixture \(name).json in Bundle.module")
    }
    do {
      let data = try Data(contentsOf: url)
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      preconditionFailure("Failed to decode conformance fixture \(name).json: \(error)")
    }
  }
}
