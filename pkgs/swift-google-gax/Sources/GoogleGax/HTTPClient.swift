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
@_spi(GoogleCloudInternal) public import GoogleAuth
@_spi(GoogleCloudInternal) public import Logging
import NIOHTTP1
import Synchronization

/// Implements a HTTP-only client for the Swift SDK client libraries.
@_spi(GoogleCloudInternal) public final class _HTTPClient: Sendable {
  private struct CachedAuthHeaders: Sendable {
    let entityTag: EntityTag
    let authHeaders: AuthHeaders
    let baseHeaders: NIOHTTP1.HTTPHeaders
  }

  let endpoint: _ResolvedEndpoint
  let credentials: any CredentialsProtocol
  let logger: Logger?
  let quotaProject: String?
  let inner: any _HTTPClientProtocol
  public let clientHeader: _ApiClientHeader
  private let apiClientHeaderValue: String
  private let cachedAuthHeaders = Mutex<CachedAuthHeaders?>(nil)

  public convenience init(
    from: ClientOptions,
    withDefaultEndpoint: String,
    clientHeader: _ApiClientHeader = .init()
  ) throws {
    try self.init(
      from: from,
      withDefaultEndpoint: withDefaultEndpoint,
      clientHeader: clientHeader,
      environment: ProcessInfo.processInfo.environment
    )
  }

  convenience init(
    from: ClientOptions,
    withDefaultEndpoint: String,
    clientHeader: _ApiClientHeader = .init(),
    environment: [String: String]
  ) throws {
    let defaultEndpoint = try _ServiceEndpoint.parseLegacy(withDefaultEndpoint)
    let universeDomain = _UniverseDomain.resolveClient(
      configured: from.universeDomain,
      environment: environment
    )
    let resolvedEndpoint = try defaultEndpoint.resolve(
      universeDomain: universeDomain,
      endpoint: from.endpoint
    )
    let credentials = try from.credentials ?? GoogleAuth.Credentials(environment: environment)
    self.init(
      from._httpClient ?? HTTPClientHolder(),
      endpoint: resolvedEndpoint,
      credentials: credentials,
      logger: from.logger,
      quotaProject: from.quotaProject,
      clientHeader: clientHeader
    )
  }

  public convenience init(
    _ inner: any _HTTPClientProtocol,
    endpoint: _ResolvedEndpoint,
    credentials: GoogleAuth.Credentials? = nil,
    logger: Logging.Logger? = nil,
    quotaProject: String? = nil,
    clientHeader: _ApiClientHeader = .init()
  ) throws {
    let resolvedCredentials = try credentials ?? GoogleAuth.Credentials(configuration: .anonymous)
    self.init(
      inner,
      endpoint: endpoint,
      credentials: resolvedCredentials as any CredentialsProtocol,
      logger: logger,
      quotaProject: quotaProject,
      clientHeader: clientHeader
    )
  }

  // Creates a new testing client.
  convenience init(
    _ inner: any _HTTPClientProtocol,
    endpoint: String,
    credentials: (any CredentialsProtocol)? = nil,
    logger: Logging.Logger? = nil,
    quotaProject: String? = nil,
    defaultEndpoint: String? = nil,
    universeDomain: String = _UniverseDomain.defaultRawValue,
    clientHeader: _ApiClientHeader = .init()
  ) throws {
    let resolvedCredentials: any CredentialsProtocol =
      try credentials ?? GoogleAuth.Credentials(configuration: .anonymous)
    let resolvedUniverse = _UniverseDomain.resolveClient(
      configured: universeDomain,
      environment: [:]
    )
    let resolvedEndpoint = try _ServiceEndpoint.parseLegacy(defaultEndpoint ?? endpoint).resolve(
      universeDomain: resolvedUniverse,
      endpoint: endpoint
    )
    self.init(
      inner,
      endpoint: resolvedEndpoint,
      credentials: resolvedCredentials,
      logger: logger,
      quotaProject: quotaProject,
      clientHeader: clientHeader
    )
  }

  init(
    _ inner: any _HTTPClientProtocol,
    endpoint: _ResolvedEndpoint,
    credentials: any CredentialsProtocol,
    logger: Logging.Logger? = nil,
    quotaProject: String? = nil,
    clientHeader: _ApiClientHeader = .init()
  ) {
    self.endpoint = endpoint
    self.credentials = credentials
    self.logger = logger
    self.quotaProject = quotaProject
    self.inner = inner
    var header = clientHeader
    header.setToken(.rest, version: gaxVersion())
    self.clientHeader = header
    self.apiClientHeaderValue = header.build()
  }

  private func buildCachedAuthHeaders(
    entityTag: EntityTag,
    authHeaders: AuthHeaders
  ) -> CachedAuthHeaders {
    var baseHeaders = NIOHTTP1.HTTPHeaders()
    for (key, value) in authHeaders {
      baseHeaders.add(name: key, value: value)
    }
    if let quotaProject = self.quotaProject {
      baseHeaders.replaceOrAdd(name: _HeaderNames.userProject, value: quotaProject)
    }
    baseHeaders.replaceOrAdd(name: _HeaderNames.host, value: self.endpoint.authority)
    baseHeaders.replaceOrAdd(name: _HeaderNames.apiClient, value: self.apiClientHeaderValue)
    return CachedAuthHeaders(
      entityTag: entityTag,
      authHeaders: authHeaders,
      baseHeaders: baseHeaders
    )
  }

  private func makeHeaders(
    options: RequestOptions,
    hostHeader: String? = nil
  ) async throws -> NIOHTTP1.HTTPHeaders {
    let resolved: CachedAuthHeaders
    do {
      try await self.credentials._validateUniverseDomain(self.endpoint.universeDomain)
      let cached = self.cachedAuthHeaders.withLock { $0 }
      switch try await self.credentials.headers(ifNoneMatch: cached?.entityTag) {
      case .notModified:
        guard let cached else {
          throw CredentialsError._unexpectedNotModified()
        }
        resolved = cached
      case let .new(entityTag, authHeaders):
        let updated = self.buildCachedAuthHeaders(
          entityTag: entityTag,
          authHeaders: authHeaders
        )
        self.cachedAuthHeaders.withLock { state in
          if state?.entityTag == cached?.entityTag {
            state = updated
          }
        }
        resolved = updated
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RequestError.io(error)
    }

    var headers = resolved.baseHeaders
    if !options.headers.isEmpty {
      let customHeaders = _sanitizeCustomHeaders(
        options.headers,
        excluding: resolved.authHeaders
      )
      for (key, value) in customHeaders {
        headers.add(name: key, value: value)
      }
    }
    if let requestQuotaProject = options.quotaProject {
      headers.replaceOrAdd(name: _HeaderNames.userProject, value: requestQuotaProject)
    }
    if let hostHeader {
      headers.replaceOrAdd(name: _HeaderNames.host, value: hostHeader)
    }
    return headers
  }

  /// Validates that an absolute session `uri` is compatible with the client's configured endpoint
  /// and universe domain.
  ///
  /// - Throws: `RequestError.badURL(uri)` if `uri` fails scheme, port, host, or universe domain
  ///   validation.
  public func validateRequestURI(_ uri: String) throws {
    _ = try self.endpoint.resolveRequestURI(uri)
  }

  public func newRequest(
    path: String,
    query: [URLQueryItem],
    options: RequestOptions = .init()
  ) async throws -> _HTTPClientRequest {
    var components = self.endpoint.baseURL
    components.path = path
    components.encodeQuery(query)
    let headers = try await self.makeHeaders(options: options)
    return _HTTPClientRequest(self.inner, url: components, headers: headers)
  }

  public func newRequest(
    percentEncodedPath: String,
    query: [URLQueryItem],
    options: RequestOptions = .init()
  ) async throws
    -> _HTTPClientRequest
  {
    var components = self.endpoint.baseURL
    components.encodeQuery(query)
    components.percentEncodedPath = percentEncodedPath
    let headers = try await self.makeHeaders(options: options)
    return _HTTPClientRequest(self.inner, url: components, headers: headers)
  }

  /// Creates a new authenticated request for an absolute session `uri`, validating its scheme,
  /// port, host, and universe domain before resolving credential headers.
  ///
  /// - Throws: `RequestError.badURL(uri)` if `uri` fails endpoint/universe validation,
  ///   `CancellationError` if the current task is cancelled while resolving credentials, or
  ///   `RequestError.io` wrapping credential or universe domain mismatch errors.
  public func newRequest(
    uri: String,
    options: RequestOptions = .init()
  ) async throws -> _HTTPClientRequest {
    let resolved = try self.endpoint.resolveRequestURI(uri)
    let headers = try await self.makeHeaders(
      options: options,
      hostHeader: resolved.hostHeader
    )
    return _HTTPClientRequest(self.inner, url: resolved.components, headers: headers)
  }
}

private let queryItemAllowedCharacters: CharacterSet = {
  var set = CharacterSet.urlQueryAllowed
  set.remove(charactersIn: ";&=")
  return set
}()

extension URLComponents {
  fileprivate mutating func encodeQuery(_ query: [URLQueryItem]) {
    guard !query.isEmpty else { return }
    self.percentEncodedQueryItems = query.map { item in
      let name =
        item.name.addingPercentEncoding(withAllowedCharacters: queryItemAllowedCharacters)
        ?? item.name
      // `value` is optional, unlike `name`. We do not fall back to `item.value`
      // because passing unencoded characters to `percentEncodedQueryItems` causes a runtime fatal error.
      let value = item.value?.addingPercentEncoding(
        withAllowedCharacters: queryItemAllowedCharacters)
      return URLQueryItem(name: name, value: value)
    }
  }
}
