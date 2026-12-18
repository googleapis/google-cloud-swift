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

#if canImport(Network)
  import AsyncHTTPClient
#endif
import Foundation
import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
import GoogleShowcaseV1Beta1
import NIOSSL
import Testing

/// Verifies that generated Swift client libraries negotiate the hybrid post-quantum TLS 1.3
/// key-exchange group `X25519MLKEM768` (IANA codepoint `0x11ec`) by default and support opt-in
/// pure post-quantum `ML-KEM-1024` (IANA codepoint `0x0202`) against `gapic-showcase`.
@Suite(
  .serialized,
  .enabled(
    if: ProcessInfo.processInfo.environment["GOOGLE_CLOUD_SWIFT_SHOWCASE_PATH"] != nil,
    "Showcase tests require GOOGLE_CLOUD_SWIFT_SHOWCASE_PATH"
  )
) struct PQCTests {
  /// IANA TLS Supported Group codepoint for pure ML-KEM-1024 (`SSL_GROUP_MLKEM1024`).
  private static let mlkem1024 = NIOTLSCurve(rawValue: 0x0202)

  private static func makeEchoClient(
    for server: ShowcaseServer,
    httpClient: ShowcaseHTTPClient
  ) throws -> EchoClient {
    let options = try ClientOptions().with {
      $0.endpoint = server.endpoint
      $0._httpClient = httpClient
      $0.credentials = try Credentials(configuration: .anonymous)
      $0.retryPolicy = NeverRetry()
    }
    return try EchoClient(options)
  }

  @Test func echoUnarySucceedsWithPQC() async throws {
    try await ShowcaseServer.withServer(tlsGroups: [.x25519_MLKEM768]) { server in
      let httpClient = try server.makeHTTPClient()
      let client = try Self.makeEchoClient(for: server, httpClient: httpClient)

      let testContent = "testing PQC transport compliance (HTTP unary)"
      let response = try await client.echo(
        request: .init().with { $0.response = .content(testContent) }
      )

      #expect(response.content == testContent)
      #expect(httpClient.lastTLSGroup == "X25519MLKEM768")
      let supportedGroups = try #require(httpClient.lastClientSupportedGroups)
      #expect(supportedGroups.split(separator: ",").contains("X25519MLKEM768"))
    }
  }

  @Test func echoUnaryFailsWhenClientDisablesPQC() async throws {
    try await ShowcaseServer.withServer(tlsGroups: [.x25519_MLKEM768]) { server in
      // Restrict the client to classical curves only (excluding X25519MLKEM768 / 0x11ec).
      let httpClient = try server.makeHTTPClient(curves: [.x25519, .secp256r1])
      let client = try Self.makeEchoClient(for: server, httpClient: httpClient)

      guard
        let error = await #expect(
          throws: RequestError.self,
          performing: {
            _ = try await client.echo(
              request: .init().with { $0.response = .content("should fail TLS handshake") }
            )
          })
      else {
        return
      }
      guard case .io(let underlying) = error else {
        Issue.record("Expected RequestError.io from TLS handshake failure, got \(error)")
        return
      }
      #expect(underlying is NIOSSLError)
    }
  }

  /// Verifies opt-in pure ML-KEM-1024 (`0x0202`) negotiation over HTTP/REST.
  ///
  /// Notes:
  /// - `google-cloud-swift` currently generates REST-only clients (no gRPC Showcase client).
  /// - On macOS, `AsyncHTTPClient`'s default `Network.framework` (`NIOTransportServices`) backend
  ///   ignores `tlsConfiguration.curves`; `ShowcaseHTTPClient` uses `NIOSSL`
  ///   (`MultiThreadedEventLoopGroup.singleton`) whenever explicit `curves` are configured.
  @Test func echoUnarySucceedsWithMLKEM1024OptIn() async throws {
    try await ShowcaseServer.withServer(tlsGroups: [Self.mlkem1024]) { server in
      let httpClient = try server.makeHTTPClient(curves: [Self.mlkem1024])
      let client = try Self.makeEchoClient(for: server, httpClient: httpClient)

      let testContent = "testing ML-KEM-1024 opt-in transport compliance (HTTP unary)"
      let response = try await client.echo(
        request: .init().with { $0.response = .content(testContent) }
      )

      #expect(response.content == testContent)
      #expect(httpClient.lastTLSGroup == "MLKEM1024")
      let supportedGroups = try #require(httpClient.lastClientSupportedGroups)
      #expect(supportedGroups.split(separator: ",").contains("MLKEM1024"))
    }
  }

  @Test func echoUnaryFailsWithDefaultCurvesAgainstMLKEM1024() async throws {
    try await ShowcaseServer.withServer(tlsGroups: [Self.mlkem1024]) { server in
      // Default TLS stack curves do not advertise pure ML-KEM-1024 (0x0202).
      let httpClient = try server.makeHTTPClient()
      let client = try Self.makeEchoClient(for: server, httpClient: httpClient)

      guard
        let error = await #expect(
          throws: RequestError.self,
          performing: {
            _ = try await client.echo(
              request: .init().with { $0.response = .content("should fail TLS handshake") }
            )
          })
      else {
        return
      }
      guard case .io(let underlying) = error else {
        Issue.record("Expected RequestError.io from TLS handshake failure, got \(error)")
        return
      }
      #if !canImport(Network)
        guard case NIOSSLError.handshakeFailed(let boringError) = underlying else {
          Issue.record("Expected NIOSSLError.handshakeFailed, got \(underlying)")
          return
        }
        #expect(
          String(describing: boringError).localizedCaseInsensitiveContains("HANDSHAKE_FAILURE")
        )
      #else
        // On macOS, AsyncHTTPClient's default Network.framework transport translates NWError.tls
        // into HTTPClient.NWTLSError with SecureTransport status -9824 (errSSLPeerHandshakeFail).
        guard let tlsError = underlying as? HTTPClient.NWTLSError else {
          Issue.record("Expected HTTPClient.NWTLSError, got \(underlying)")
          return
        }
        #expect(tlsError.status == -9824)
      #endif
    }
  }
}
