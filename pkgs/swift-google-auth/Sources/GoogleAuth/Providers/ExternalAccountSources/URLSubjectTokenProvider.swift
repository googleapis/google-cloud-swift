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
import struct NIOCore.NIOTooManyBytesError

/// A `SubjectTokenProvider` that fetches a fresh third-party subject token via HTTP `GET`.
///
/// Used for external identity endpoints such as Azure Instance Metadata Service (IMDS) and GitHub
/// Actions OIDC token URLs. Both `description` and `debugDescription` redact the URL and header
/// values so secrets are never leaked through container reflection.
struct URLSubjectTokenProvider: SubjectTokenProvider,
  CustomStringConvertible, CustomDebugStringConvertible
{
  /// The validated `http` or `https` endpoint URL.
  let url: URL

  /// Custom HTTP headers attached to each subject token `GET` request.
  let headers: [String: String]

  /// The format used to extract the subject token from the HTTP response body.
  let format: ExternalAccountConfig.CredentialSourceFormat

  /// Retry configuration applied to transient HTTP or transport errors.
  private let retryConfiguration: RetryConfiguration?

  /// HTTP client used to execute the `GET` request.
  private let httpClient: AuthHTTPClient

  init(
    url: URL,
    headers: [String: String] = [:],
    format: ExternalAccountConfig.CredentialSourceFormat = .text,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient()
  ) throws {
    let validatedURL = try Self.validateExternalHTTPURL(url, settingName: "credential source URL")
    try SubjectTokenFormatParser.validate(format)
    try Self.validateHeaders(headers)
    self.url = validatedURL
    self.headers = headers
    self.format = format
    self.retryConfiguration = retryConfiguration
    self.httpClient = httpClient
  }

  func subjectToken() async throws -> String {
    let responseBody = try await RetryEngine.retry(
      configuration: retryConfiguration ?? .defaultConfiguration,
      isRetryable: AuthHTTPError.isRetryable
    ) {
      do {
        return try await httpClient.getString(
          url: url,
          headers: headers
        )
      } catch AuthHTTPError.unknown(let inner) where inner is NIOTooManyBytesError {
        throw CredentialsError.parseError(
          "Subject token HTTP response exceeds maximum allowed size of \(AuthHTTPClient.maxResponseSize) bytes"
        )
      }
    }
    return try SubjectTokenFormatParser.extractToken(from: responseBody, format: format)
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    let headersDesc: String
    if headers.isEmpty {
      headersDesc = "[:]"
    } else {
      let pairs = headers.keys.sorted().map {
        "\(String(reflecting: $0)): \"[redacted]\""
      }.joined(separator: ", ")
      headersDesc = "[\(pairs)]"
    }
    return "URLSubjectTokenProvider(url: \"[redacted]\", "
      + "headers: \(headersDesc), format: \(String(reflecting: format)))"
  }

  /// Structurally validates an external or local `http`/`https` URL (rejecting other schemes,
  /// empty/malformed/percent-encoded hosts, embedded userinfo, and fragments).
  static func validateExternalHTTPURL(_ url: URL, settingName: String) throws -> URL {
    guard
      let parsed = URLComponents(url: url, resolvingAgainstBaseURL: true),
      let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      parsed.percentEncodedUser == nil,
      parsed.percentEncodedPassword == nil,
      parsed.percentEncodedFragment == nil,
      let host = parsed.host,
      !host.isEmpty,
      host != "[]",
      let encodedHost = parsed.percentEncodedHost,
      !encodedHost.contains("%"),
      encodedHost == host || encodedHost == "[\(host)]",
      let canonicalURL = parsed.url
    else {
      throw CredentialsError.parseError("Invalid \(settingName)")
    }
    return canonicalURL
  }

  /// Validates custom HTTP headers attached to a URL credential source request.
  static func validateHeaders(_ headers: [String: String]) throws {
    for (name, value) in headers {
      guard
        !name.isEmpty,
        !Self.containsInvalidHeaderScalar(name),
        !Self.containsInvalidHeaderScalar(value)
      else {
        throw CredentialsError.parseError("Invalid HTTP header in URL credential source")
      }
    }
  }

  private static func containsInvalidHeaderScalar(_ string: String) -> Bool {
    string.unicodeScalars.contains { scalar in
      scalar == "\r" || scalar == "\n" || scalar == "\0"
    }
  }
}
