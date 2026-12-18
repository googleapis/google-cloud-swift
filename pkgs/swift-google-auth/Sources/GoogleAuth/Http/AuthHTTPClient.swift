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

import AsyncHTTPClient
import Foundation
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOSSL
import struct Logging.Logger
import struct NIOCore.ByteBuffer
import struct NIOCore.ByteBufferAllocator

/// Internal protocol abstracting an HTTP client to support testing and mocking.
protocol HTTPClientProtocol: Sendable {
  /// Executes an HTTP request with a specified timeout and logger.
  ///
  /// - Parameters:
  ///   - request: The HTTP request to dispatch.
  ///   - timeout: Execution timeout duration.
  ///   - logger: Optional logger for diagnostic messages.
  /// - Returns: The HTTP response.
  @concurrent
  func execute(
    request: HTTPClientRequest,
    timeout: Duration,
    logger: Logger?
  ) async throws -> HTTPClientResponse
}

/// Adapts a shared `AsyncHTTPClient.HTTPClient` to `HTTPClientProtocol`.
struct SharedHTTPClient: HTTPClientProtocol {
  /// Process-wide shared `HTTPClient` for authentication requests.
  ///
  /// Uses `HTTPClient.defaultEventLoopGroup` with `redirectConfiguration: .disallow`, explicit
  /// connect (`10s`) and read (`30s`) timeouts, and `decompression: .disabled` (unlike
  /// `HTTPClient.shared`, which injects `Accept-Encoding: deflate, gzip` via
  /// `.singletonConfiguration` and follows HTTP redirects by default). Disabling redirects
  /// prevents OAuth 2.0 / STS `POST` credential bodies and GCE Metadata Server headers from being
  /// forwarded to unvalidated redirect targets or downgraded across schemes.
  static let defaultClient = HTTPClient(
    configuration: .init(
      redirectConfiguration: .disallow,
      timeout: .init(connect: .seconds(10), read: .seconds(30))
    )
  )

  let inner: HTTPClient

  init(_ inner: HTTPClient = SharedHTTPClient.defaultClient) {
    self.inner = inner
  }

  @concurrent
  func execute(
    request: HTTPClientRequest,
    timeout: Duration,
    logger: Logger?
  ) async throws -> HTTPClientResponse {
    try await self.inner.execute(request, timeout: .init(timeout), logger: logger)
  }
}

/// A lightweight, portable, and secure HTTP request client dedicated to authentication requests.
///
/// Used internally across authentication providers to communicate with:
/// - Google Cloud OAuth 2.0 token endpoints (`https://oauth2.googleapis.com/token`)
/// - Google Cloud Security Token Service (`https://sts.googleapis.com/v1/token`)
/// - Google Compute Engine Metadata Service (`http://metadata.google.internal`)
///
/// Enforces a maximum response size limit to guard against memory exhaustion and provides
/// standardized error handling and snake_case JSON decoding.
struct AuthHTTPClient: Sendable {
  /// Maximum permitted HTTP response body size in bytes (1 MB) to guard against memory exhaustion.
  static let maxResponseSize: Int = 1024 * 1024

  /// Default per-request HTTP execution timeout when no explicit override is supplied.
  static let defaultTimeout: Duration = .seconds(30)

  /// The underlying HTTP execution engine conforming to `HTTPClientProtocol`.
  let inner: any HTTPClientProtocol

  /// Initializes the client with an `AsyncHTTPClient.HTTPClient` (defaulting to the shared pool).
  ///
  /// Requests carrying a per-request `TLSConfiguration` (such as mTLS token exchanges) bypass
  /// `httpClient` and execute on a request-scoped `MultiThreadedEventLoopGroup.singleton`-backed
  /// `HTTPClient` (NIOSSL) so client certificates work consistently across platforms without
  /// retaining rotated keys or connection pools.
  ///
  /// - Parameter httpClient: The underlying `HTTPClient` used to execute non-mTLS requests. When a
  ///   custom instance is supplied, the caller remains responsible for calling `shutdown()` on it.
  init(_ httpClient: HTTPClient = SharedHTTPClient.defaultClient) {
    self.inner = SharedHTTPClient(httpClient)
  }

  /// Initializes the client with a custom or mock `HTTPClientProtocol` implementation.
  ///
  /// - Parameter mock: The mock client implementation to use.
  init<T: HTTPClientProtocol>(mock: T) {
    self.inner = mock
  }

  /// Asynchronously dispatches a GET request and decodes the generic JSON response.
  ///
  /// - Parameters:
  ///   - url: The target URL of the request.
  ///   - headers: HTTP request headers.
  ///   - timeout: Optional execution timeout override (defaults to `defaultTimeout`).
  ///   - validateResponseHeaders: Optional validator invoked on 2xx response headers before collecting the body.
  /// - Returns: The parsed JSON response structure.
  @concurrent
  func get<T: Decodable>(
    url: URL,
    headers: [String: String] = [:],
    timeout: Duration? = nil,
    validateResponseHeaders: (@Sendable (HTTPHeaders) throws -> Void)? = nil
  ) async throws -> T {
    return try await self.mapError {
      var request = HTTPClientRequest(url: url.absoluteString)
      request.method = .GET
      request.headers = .init(headers.map { ($0.key, $0.value) })
      let buffer = try await self.executeAndCollectBody(
        request,
        timeout: timeout,
        validateResponseHeaders: validateResponseHeaders
      )

      do {
        return try self.makeDecoder().decode(T.self, from: Data(buffer: buffer))
      } catch {
        throw AuthHTTPError.decodingError(error: error)
      }
    }
  }

  /// Asynchronously dispatches a GET request and returns the raw response body as a plain-text string.
  ///
  /// Used for endpoints that return plain-text payloads rather than JSON, such as the Compute Engine
  /// Metadata Server token and identity endpoints.
  ///
  /// - Parameters:
  ///   - url: The target URL of the request.
  ///   - headers: Optional HTTP request headers.
  ///   - timeout: Optional execution timeout override (defaults to `defaultTimeout`).
  ///   - validateResponseHeaders: Optional validator invoked on 2xx response headers before collecting the body.
  /// - Returns: The plain-text UTF-8 string returned by the server.
  /// - Throws: `AuthHTTPError.unsuccessfulResponse` on non-2xx status, `AuthHTTPError.decodingError` if invalid UTF-8, or any error thrown by `validateResponseHeaders`.
  @concurrent
  func getString(
    url: URL,
    headers: [String: String] = [:],
    timeout: Duration? = nil,
    validateResponseHeaders: (@Sendable (HTTPHeaders) throws -> Void)? = nil
  ) async throws -> String {
    return try await self.mapError {
      var request = HTTPClientRequest(url: url.absoluteString)
      request.method = .GET
      request.headers = .init(headers.map { ($0.key, $0.value) })
      var buffer = try await self.executeAndCollectBody(
        request,
        timeout: timeout,
        validateResponseHeaders: validateResponseHeaders
      )

      do {
        guard let plainText = try buffer.readUTF8ValidatedString(length: buffer.readableBytes)
        else {
          throw AuthHTTPError.decodingError(error: AuthHTTPError.invalidUTF8Response)
        }
        return plainText
      } catch {
        throw AuthHTTPError.decodingError(error: error)
      }
    }
  }

  /// Asynchronously dispatches a POST request sending an encodable JSON body and decodes the JSON response.
  ///
  /// Encodable bodies are automatically converted using snake_case key encoding, and responses are
  /// decoded using snake_case key decoding.
  ///
  /// - Parameters:
  ///   - url: The target URL of the request.
  ///   - body: The encodable JSON body structure.
  ///   - headers: Optional HTTP request headers.
  ///   - timeout: Optional execution timeout override (defaults to `defaultTimeout`).
  ///   - tlsConfiguration: Optional per-request `TLSConfiguration` (for example, mTLS client
  ///     certificates).
  /// - Returns: The parsed JSON response structure.
  /// - Throws: `AuthHTTPError.unsuccessfulResponse` on non-2xx status, or `AuthHTTPError.decodingError` on parse failure.
  @concurrent
  func post<Body: Encodable, Response: Decodable>(
    url: URL,
    body: Body,
    headers: [String: String] = [:],
    timeout: Duration? = nil,
    tlsConfiguration: TLSConfiguration? = nil
  ) async throws -> Response {
    return try await self.mapError {
      var request = HTTPClientRequest(url: url.absoluteString)
      request.method = .POST
      request.headers = .init(headers.map { ($0.key, $0.value) })
      request.headers.add(name: "Content-Type", value: "application/json")
      let encoder = self.makeEncoder()
      let buffer = try encoder.encodeAsByteBuffer(body, allocator: ByteBufferAllocator())
      request.body = .bytes(buffer)

      let recvBuffer = try await self.executeAndCollectBody(
        request,
        timeout: timeout,
        tlsConfiguration: tlsConfiguration
      )

      do {
        return try self.makeDecoder().decode(Response.self, from: recvBuffer)
      } catch {
        throw AuthHTTPError.decodingError(error: error)
      }
    }
  }

  /// Asynchronously dispatches a POST request sending raw byte data and decodes the JSON response.
  ///
  /// Typically used when posting `application/x-www-form-urlencoded` payloads during STS token exchange.
  ///
  /// - Parameters:
  ///   - url: The target URL of the request.
  ///   - bodyData: The raw data to send as the HTTP body.
  ///   - contentType: The `Content-Type` header value (e.g. `application/x-www-form-urlencoded`).
  ///   - headers: Optional HTTP request headers.
  ///   - timeout: Optional execution timeout override (defaults to `defaultTimeout`).
  ///   - tlsConfiguration: Optional per-request `TLSConfiguration` (for example, mTLS client
  ///     certificates).
  /// - Returns: The parsed JSON response structure.
  /// - Throws: `AuthHTTPError.unsuccessfulResponse` on non-2xx status, or `AuthHTTPError.decodingError` on parse failure.
  @concurrent
  func postData<Response: Decodable>(
    url: URL,
    bodyData: Data,
    contentType: String,
    headers: [String: String] = [:],
    timeout: Duration? = nil,
    tlsConfiguration: TLSConfiguration? = nil
  ) async throws -> Response {
    return try await self.mapError {
      var request = HTTPClientRequest(url: url.absoluteString)
      request.method = .POST
      request.headers = .init(headers.map { ($0.key, $0.value) })
      request.headers.add(name: "Content-Type", value: contentType)
      request.body = .bytes(bodyData)

      let buffer = try await self.executeAndCollectBody(
        request,
        timeout: timeout,
        tlsConfiguration: tlsConfiguration
      )

      do {
        return try self.makeDecoder().decode(Response.self, from: Data(buffer: buffer))
      } catch {
        throw AuthHTTPError.decodingError(error: error)
      }
    }
  }

  /// Centralizes error mapping logic to wrap any transport or unknown failures in AuthHTTPError.
  private func mapError<T>(
    _ operation: () async throws -> T
  ) async throws -> T {
    do {
      return try await operation()
    } catch let error as AuthHTTPError {
      throw error
    } catch let error as CredentialsError {
      throw error
    } catch let error as CancellationError {
      throw error
    } catch  where Task.isCancelled {
      throw CancellationError()
    } catch let error as URLError {
      throw AuthHTTPError.transportError(error)
    } catch {
      throw AuthHTTPError.unknown(error)
    }
  }

  /// Executes `request` and collects the validated response body within a single overall deadline.
  @concurrent
  private func executeAndCollectBody(
    _ request: HTTPClientRequest,
    timeout: Duration? = nil,
    validateResponseHeaders: (@Sendable (HTTPHeaders) throws -> Void)? = nil,
    tlsConfiguration: TLSConfiguration? = nil
  ) async throws -> ByteBuffer {
    let effectiveTimeout = timeout ?? Self.defaultTimeout
    let deadline = ContinuousClock.now.advanced(by: effectiveTimeout)

    if let tlsConfiguration, inner is SharedHTTPClient {
      return try await self.executeEphemeralMTLSRequest(
        request,
        tlsConfiguration: tlsConfiguration,
        effectiveTimeout: effectiveTimeout,
        deadline: deadline,
        validateResponseHeaders: validateResponseHeaders
      )
    }

    var outgoingRequest = request
    if let tlsConfiguration {
      outgoingRequest.tlsConfiguration = tlsConfiguration
    }
    let response = try await self.performRequest(outgoingRequest, timeout: effectiveTimeout)
    return try await self.collectBody(
      response,
      deadline: deadline,
      validateResponseHeaders: validateResponseHeaders
    )
  }

  /// Executes a single mTLS request on a request-scoped `HTTPClient` backed by
  /// `MultiThreadedEventLoopGroup.singleton` (NIOSSL/BoringSSL).
  ///
  /// Using an ephemeral NIOSSL client ensures client certificates work identically on Linux and
  /// macOS (avoiding `NIOTransportServices`' `preconditionFailure` on client certificates),
  /// prevents retaining rotated client keys or connection pools, disables pool-level connection
  /// retries so `RetryEngine` remains the single retry layer, and avoids blocking cancellation on
  /// an in-flight TCP/TLS connect during shutdown.
  @concurrent
  private func executeEphemeralMTLSRequest(
    _ request: HTTPClientRequest,
    tlsConfiguration: TLSConfiguration,
    effectiveTimeout: Duration,
    deadline: ContinuousClock.Instant,
    validateResponseHeaders: (@Sendable (HTTPHeaders) throws -> Void)?
  ) async throws -> ByteBuffer {
    try Task.checkCancellation()

    let boundedTimeout = max(effectiveTimeout, .zero)
    let connectTimeout = min(Duration.seconds(10), boundedTimeout)
    var connectionPool = HTTPClient.Configuration.ConnectionPool()
    connectionPool.retryConnectionEstablishment = false

    let ephemeralClient = HTTPClient(
      eventLoopGroup: MultiThreadedEventLoopGroup.singleton,
      configuration: .init(
        tlsConfiguration: tlsConfiguration,
        redirectConfiguration: .disallow,
        timeout: .init(connect: .init(connectTimeout), read: .init(boundedTimeout)),
        connectionPool: connectionPool
      )
    )

    let result: Result<ByteBuffer, any Error>
    do {
      let response = try await ephemeralClient.execute(
        request,
        timeout: .init(boundedTimeout),
        logger: nil
      )
      let buffer = try await self.collectBody(
        response,
        deadline: deadline,
        validateResponseHeaders: validateResponseHeaders
      )
      result = .success(buffer)
    } catch {
      result = .failure(error)
    }

    let shutdownInline: Bool
    if case .success = result, !Task.isCancelled {
      shutdownInline = true
    } else {
      shutdownInline = false
    }

    if shutdownInline {
      try? await ephemeralClient.shutdown()
    } else {
      // AsyncHTTPClient cannot abort an in-flight `.starting` TCP/TLS connect during shutdown,
      // and NIOSSL waits up to 5 seconds for a stalled peer's TLS `close_notify` reply on
      // failed/timed-out sockets. Shut down asynchronously on a detached task so timeouts and
      // cancellations propagate immediately while still retaining `ephemeralClient` until
      // teardown finishes cleanly.
      Task.detached {
        try? await ephemeralClient.shutdown()
      }
    }
    return try result.get()
  }

  @concurrent
  private func performRequest(
    _ request: HTTPClientRequest,
    timeout: Duration
  ) async throws -> HTTPClientResponse {
    return try await inner.execute(request: request, timeout: timeout, logger: nil)
  }

  /// Collects `response.body` up to `Self.maxResponseSize` within the remaining `deadline`.
  ///
  /// `AsyncHTTPClient`'s per-request `timeout` only bounds arrival of the HTTP response head, so
  /// racing body collection against `ContinuousClock` ensures a stalled response stream cannot
  /// exceed the overall request timeout.
  @concurrent
  private func collectBodyBytes(
    _ response: HTTPClientResponse,
    deadline: ContinuousClock.Instant
  ) async throws -> ByteBuffer {
    // Check cancellation before `deadline` so a cancelled caller always sees
    // `CancellationError` rather than `URLError(.timedOut)`.
    try Task.checkCancellation()
    if ContinuousClock.now >= deadline {
      throw URLError(.timedOut)
    }

    // Race body collection against `deadline`: the first child task to finish wins,
    // and `cancelAll()` (or unwinding on throw) cancels the loser.
    return try await withThrowingTaskGroup(of: ByteBuffer.self) { group in
      group.addTask {
        try await response.body.collect(upTo: Self.maxResponseSize)
      }
      group.addTask {
        try await ContinuousClock().sleep(until: deadline)
        throw URLError(.timedOut)
      }

      // `group.next()` only returns `nil` on an empty group; two tasks were added above.
      let buffer = try await group.next()!
      group.cancelAll()

      // Non-throwing `AsyncStream`-backed bodies finish cleanly (`nil`) instead of
      // throwing when cancelled, so verify the caller task wasn't cancelled before
      // returning potentially truncated bytes.
      try Task.checkCancellation()
      return buffer
    }
  }

  private func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }

  private func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return encoder
  }

  /// Validates that the HTTP status code is in the 200–299 range and collects the response body.
  ///
  /// For 2xx responses, collects `response.body` up to `Self.maxResponseSize` without copying into
  /// `Data`. For non-2xx responses, attempts to collect `response.body` on a best-effort basis so
  /// structured error payloads are preserved on `AuthHTTPError.unsuccessfulResponse` and small
  /// error bodies are drained for connection reuse; if collecting the error body fails or exceeds
  /// `deadline` (for example, `NIOTooManyBytesError` on an oversized error page, a mid-stream read
  /// error, or a stalled error stream), `AuthHTTPError.unsuccessfulResponse` is still thrown with
  /// empty `Data` so the HTTP status code and retryability classification are preserved.
  /// `CancellationError` is rethrown directly, and any error thrown after task cancellation is
  /// propagated as `CancellationError` without wrapping.
  ///
  /// Only response metadata (`version`, `status`, `headers`) is retained on the thrown error so
  /// `response.body` (and any underlying `AsyncHTTPClient` stream/transaction or request history)
  /// is released immediately upon unwinding.
  private func collectBody(
    _ response: HTTPClientResponse,
    deadline: ContinuousClock.Instant,
    validateResponseHeaders: (@Sendable (HTTPHeaders) throws -> Void)? = nil
  ) async throws -> ByteBuffer {
    guard (200...299).contains(response.status.code) else {
      let data: Data
      do {
        let buffer = try await self.collectBodyBytes(response, deadline: deadline)
        data = Data(buffer: buffer)
      } catch let error as CancellationError {
        throw error
      } catch  where Task.isCancelled {
        throw CancellationError()
      } catch {
        data = Data()
      }
      let metadataResponse = HTTPClientResponse(
        version: response.version,
        status: response.status,
        headers: response.headers
      )
      throw AuthHTTPError.unsuccessfulResponse(response: metadataResponse, data: data)
    }
    try validateResponseHeaders?(response.headers)
    return try await self.collectBodyBytes(response, deadline: deadline)
  }
}
