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

import Crypto
import Foundation

/// Temporary or permanent AWS IAM security credentials used to sign an AWS STS `GetCallerIdentity`
/// request under AWS Signature Version 4.
///
/// Both `description` and `debugDescription` redact `secretAccessKey` and `sessionToken`.
struct AWSSecurityCredentials: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  let accessKeyID: String
  let secretAccessKey: String
  let sessionToken: String?

  init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
    self.accessKeyID = accessKeyID
    self.secretAccessKey = secretAccessKey
    self.sessionToken = nonEmpty(sessionToken)
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    let tokenDesc = sessionToken == nil ? "nil" : "\"[redacted]\""
    return "AWSSecurityCredentials(accessKeyID: \(String(reflecting: accessKeyID)), "
      + "secretAccessKey: \"[redacted]\", sessionToken: \(tokenDesc))"
  }
}

/// Deterministic AWS Signature Version 4 (`AWS4-HMAC-SHA256`) signer that produces an AIP-4117
/// URL-encoded JSON subject token representing a signed `POST` request to AWS STS
/// `GetCallerIdentity`.
///
/// - SeeAlso: [AIP-4117: AWS Credentials](https://google.aip.dev/auth/4117)
/// - SeeAlso: [AWS Signature Version 4](https://docs.aws.amazon.com/general/latest/gr/signature-version-4.html)
struct AWSSigV4Signer: Sendable {
  static let defaultRegionalCredentialVerificationURLTemplate =
    "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
  static let algorithm = "AWS4-HMAC-SHA256"
  static let requestType = "aws4_request"

  private static let emptyPayloadSHA256 =
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  private static let uppercaseHexDigits = Array("0123456789ABCDEF".utf8)
  private static let lowercaseHexDigits = Array("0123456789abcdef".utf8)

  let timeSource: any TimeSource

  init(timeSource: any TimeSource = SystemTimeSource()) {
    self.timeSource = timeSource
  }

  struct ResolvedVerificationEndpoint: Sendable {
    let url: URL
    let components: URLComponents
    let hostHeader: String
    let serviceName: String
  }

  /// Validates and resolves `regional_cred_verification_url` for a concrete AWS `region`.
  ///
  /// Errors intentionally omit raw URL values so embedded credentials or query secrets are never
  /// leaked into logs or exception messages.
  static func resolveVerificationEndpoint(
    template: String,
    region: String
  ) throws -> ResolvedVerificationEndpoint {
    guard !region.isEmpty else {
      throw CredentialsError.parseError("AWS region must not be empty")
    }
    guard !template.isEmpty else {
      throw CredentialsError.parseError(
        "AWS regionalCredentialVerificationURLTemplate must not be empty"
      )
    }
    let resolvedURLString = template.replacingOccurrences(of: "{region}", with: region)
    let resolvedURL: URL
    do {
      resolvedURL = try AuthServiceEndpoint.fixed(
        resolvedURLString,
        settingName: "regional_cred_verification_url"
      ).resolve()
    } catch {
      throw CredentialsError.parseError("Invalid regional_cred_verification_url")
    }

    guard
      let components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false),
      let rawHost = components.host,
      !rawHost.isEmpty
    else {
      throw CredentialsError.parseError("Invalid regional_cred_verification_url")
    }

    // AWS SigV4 requires a lowercased `host` header that omits the default HTTPS port (443)
    // while preserving any non-default port.
    let normalizedHost = (components.percentEncodedHost ?? rawHost).lowercased()
    let hostHeader: String
    if let port = components.port, port != 443 {
      hostHeader = "\(normalizedHost):\(port)"
    } else {
      hostHeader = normalizedHost
    }

    // Derive the AWS signing service name from the first hostname label (e.g. `sts` from
    // `sts.us-east-1.amazonaws.com`). FIPS endpoints use `<service>-fips.<region>.amazonaws.com`,
    // but SigV4's credential scope and signing key always use the base service name without `-fips`.
    let firstLabel =
      rawHost.lowercased().split(
        separator: ".",
        maxSplits: 1,
        omittingEmptySubsequences: false
      ).first.map(String.init) ?? ""
    let serviceName =
      firstLabel.hasSuffix("-fips") ? String(firstLabel.dropLast(5)) : firstLabel
    guard !serviceName.isEmpty else {
      throw CredentialsError.parseError(
        "Could not determine AWS service name from regional_cred_verification_url host"
      )
    }

    return ResolvedVerificationEndpoint(
      url: resolvedURL,
      components: components,
      hostHeader: hostHeader,
      serviceName: serviceName
    )
  }

  /// Creates the RFC 3986 percent-encoded JSON subject token for Google Cloud STS exchange.
  ///
  /// Per AIP-4117, instead of calling AWS STS directly, the client signs a `POST`
  /// `GetCallerIdentity` request locally and serializes the signed request (URL, method, and
  /// headers including `Authorization`) as a URL-encoded JSON string. Google STS then replays that
  /// request against AWS STS to verify the caller's AWS identity.
  func createSubjectToken(
    credentials: AWSSecurityCredentials,
    region: String,
    regionalCredentialVerificationURLTemplate: String,
    audience: String
  ) throws -> String {
    guard !region.isEmpty else {
      throw CredentialsError.parseError("AWS region must not be empty")
    }
    guard !audience.isEmpty, !Self.containsHeaderControlScalar(audience) else {
      throw CredentialsError.parseError(
        "AWS audience must be non-empty and must not contain control characters"
      )
    }
    guard !credentials.accessKeyID.isEmpty, !credentials.secretAccessKey.isEmpty else {
      throw CredentialsError.parseError(
        "AWS security credentials must include access key and secret"
      )
    }
    guard
      !Self.containsHeaderControlScalar(credentials.accessKeyID),
      !credentials.accessKeyID.unicodeScalars.contains(where: {
        $0 == "/" || $0 == "," || $0 == " " || $0 == "\t"
      })
    else {
      throw CredentialsError.parseError(
        "AWS access key ID contains invalid characters for SigV4 Authorization header"
      )
    }
    if let sessionToken = credentials.sessionToken, Self.containsHeaderControlScalar(sessionToken) {
      throw CredentialsError.parseError(
        "AWS session token must not contain control characters"
      )
    }

    let endpoint = try Self.resolveVerificationEndpoint(
      template: regionalCredentialVerificationURLTemplate,
      region: region
    )
    let (dateStamp, amzDate) = Self.formatUTCTimestamps(timeSource.now)
    let headersToSign = Self.headersToSign(
      hostHeader: endpoint.hostHeader,
      amzDate: amzDate,
      audience: audience,
      sessionToken: credentials.sessionToken
    )

    // Step 1 (AWS SigV4): Build the canonical request and semicolon-delimited signed header list.
    let (canonicalRequest, signedHeaders) = Self.makeCanonicalRequest(
      endpoint: endpoint,
      headersToSign: headersToSign
    )

    // Step 2 (AWS SigV4): Build the string to sign
    // (`Algorithm\nRequestDateTime\nCredentialScope\nHashedCanonicalRequest`).
    let credentialScope = "\(dateStamp)/\(region)/\(endpoint.serviceName)/\(Self.requestType)"
    let stringToSign = [
      Self.algorithm,
      amzDate,
      credentialScope,
      Self.sha256Hex(canonicalRequest),
    ].joined(separator: "\n")

    // Step 3 (AWS SigV4): Derive the scoped signing key and compute the signature.
    let signingKey = Self.deriveSigningKey(
      secretAccessKey: credentials.secretAccessKey,
      dateStamp: dateStamp,
      region: region,
      serviceName: endpoint.serviceName
    )
    let signature = Self.hexEncode(Self.hmacSHA256(key: signingKey, message: stringToSign))
    let authorizationHeader =
      "\(Self.algorithm) Credential=\(credentials.accessKeyID)/\(credentialScope), "
      + "SignedHeaders=\(signedHeaders), Signature=\(signature)"

    // Step 4 (AIP-4117): Wrap the signed request in a URL-encoded JSON subject token.
    return try Self.encodeSignedRequestToken(
      url: endpoint.url,
      headersToSign: headersToSign,
      authorizationHeader: authorizationHeader
    )
  }

  private struct SignedRequestPayload: Encodable {
    struct Header: Encodable {
      let key: String
      let value: String
    }

    let url: String
    let method: String
    let headers: [Header]
  }

  /// Builds the SigV4 signed request headers sorted by UTF-8/ASCII code point order.
  ///
  /// AIP-4117 requires signing `x-goog-cloud-target-resource` (`audience`) so Google STS can
  /// confirm this signed AWS request was minted specifically for this Workload Identity Provider.
  private static func headersToSign(
    hostHeader: String,
    amzDate: String,
    audience: String,
    sessionToken: String?
  ) -> [(key: String, value: String)] {
    var headers: [(key: String, value: String)] = [
      ("host", hostHeader),
      ("x-amz-date", amzDate),
      ("x-goog-cloud-target-resource", audience),
    ]
    if let sessionToken {
      headers.append(("x-amz-security-token", sessionToken))
    }
    // SigV4 mandates sorting headers by ASCII/UTF-8 code point order (not locale collation).
    headers.sort { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
    return headers
  }

  /// Builds the 6-line AWS SigV4 canonical request and its semicolon-delimited `SignedHeaders`
  /// list for a `POST` request with an empty body.
  ///
  /// Format:
  /// `HTTPMethod\nCanonicalURI\nCanonicalQueryString\nCanonicalHeaders\nSignedHeaders\nHashedPayload`
  /// (`CanonicalHeaders` ends with `\n`, producing the required blank line before `SignedHeaders`.)
  private static func makeCanonicalRequest(
    endpoint: ResolvedVerificationEndpoint,
    headersToSign: [(key: String, value: String)]
  ) -> (canonicalRequest: String, signedHeaders: String) {
    let canonicalURI = normalizeCanonicalPath(
      endpoint.components.percentEncodedPath,
      doubleEncode: endpoint.serviceName != "s3"
    )
    let canonicalQuery = canonicalQueryString(from: endpoint.components.queryItems)
    let canonicalHeaders = headersToSign.map { header in
      "\(header.key):\(canonicalHeaderValue(header.value))\n"
    }.joined()
    let signedHeaders = headersToSign.map(\.key).joined(separator: ";")

    // The `GetCallerIdentity` POST carries query parameters in the URL and an empty body, so the
    // payload hash is the constant SHA-256 of `""`.
    let canonicalRequest = [
      "POST",
      canonicalURI,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      emptyPayloadSHA256,
    ].joined(separator: "\n")
    return (canonicalRequest, signedHeaders)
  }

  /// Derives the scoped AWS SigV4 signing key via the 4-stage HMAC-SHA256 chain:
  /// `AWS4<secret>` -> `dateStamp` -> `region` -> `serviceName` -> `aws4_request`.
  private static func deriveSigningKey(
    secretAccessKey: String,
    dateStamp: String,
    region: String,
    serviceName: String
  ) -> Data {
    let kDate = hmacSHA256(key: Data("AWS4\(secretAccessKey)".utf8), message: dateStamp)
    let kRegion = hmacSHA256(key: kDate, message: region)
    let kService = hmacSHA256(key: kRegion, message: serviceName)
    return hmacSHA256(key: kService, message: requestType)
  }

  /// Attaches `Authorization` after signing, serializes `{url, method, headers}` deterministically
  /// as JSON, and RFC 3986 percent-encodes the JSON payload into an AIP-4117 `subject_token`.
  private static func encodeSignedRequestToken(
    url: URL,
    headersToSign: [(key: String, value: String)],
    authorizationHeader: String
  ) throws -> String {
    var serializedHeaders = headersToSign.map {
      SignedRequestPayload.Header(key: $0.key, value: $0.value)
    }
    serializedHeaders.append(.init(key: "Authorization", value: authorizationHeader))
    serializedHeaders.sort { lhs, rhs in
      if lhs.key == rhs.key {
        return lhs.value.utf8.lexicographicallyPrecedes(rhs.value.utf8)
      }
      return lhs.key.utf8.lexicographicallyPrecedes(rhs.key.utf8)
    }

    let payload = SignedRequestPayload(
      url: url.absoluteString,
      method: "POST",
      headers: serializedHeaders
    )
    let encoder = JSONEncoder()
    // `.withoutEscapingSlashes` avoids escaping `/` as `\/` in `url` and `audience`; `.sortedKeys`
    // keeps serialized output deterministic across runs.
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let jsonData = try encoder.encode(payload)
    return rfc3986PercentEncode(String(decoding: jsonData, as: UTF8.self))
  }

  /// Formats `date` as UTC `(YYYYMMDD, YYYYMMDD'T'HHMMSS'Z')`.
  ///
  /// Uses a Gregorian UTC `Calendar` with explicit zero-padding instead of `DateFormatter` to
  /// remain `Sendable` and avoid locale/12-hour-clock formatting differences.
  static func formatUTCTimestamps(_ date: Date) -> (dateStamp: String, amzDate: String) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let parts = calendar.dateComponents(
      [.year, .month, .day, .hour, .minute, .second],
      from: date
    )
    let year = Self.padDigits(parts.year ?? 1970, width: 4)
    let month = Self.padDigits(parts.month ?? 1, width: 2)
    let day = Self.padDigits(parts.day ?? 1, width: 2)
    let hour = Self.padDigits(parts.hour ?? 0, width: 2)
    let minute = Self.padDigits(parts.minute ?? 0, width: 2)
    let second = Self.padDigits(parts.second ?? 0, width: 2)
    let dateStamp = "\(year)\(month)\(day)"
    let amzDate = "\(dateStamp)T\(hour)\(minute)\(second)Z"
    return (dateStamp, amzDate)
  }

  private static func padDigits(_ value: Int, width: Int) -> String {
    let raw = String(value)
    if raw.count >= width {
      return raw
    }
    return String(repeating: "0", count: width - raw.count) + raw
  }

  /// Normalizes a percent-encoded wire URL path into an AWS SigV4 canonical URI.
  ///
  /// For non-S3 services (`doubleEncode == true`), performs RFC 3986 §5.2.4 dot-segment
  /// resolution (`.` and `..`), collapses empty paths to `"/"`, preserves trailing slashes
  /// (including paths ending in `/.` or `/..`), and RFC 3986-encodes each already-percent-encoded
  /// wire segment once (for example, wire `%20` becomes `%2520`, wire `%3A` becomes `%253A`, and
  /// unescaped wire `:` becomes `%3A`).
  ///
  /// For S3 (`doubleEncode == false`), AWS SigV4 neither normalizes dot segments nor re-encodes
  /// the wire path, returning `"/"` only when empty.
  static func normalizeCanonicalPath(
    _ percentEncodedPath: String,
    doubleEncode: Bool = true
  ) -> String {
    guard !percentEncodedPath.isEmpty else {
      return "/"
    }
    guard doubleEncode else {
      return percentEncodedPath
    }
    let rawSegments = percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true)
    let lastSegment = rawSegments.last
    // Per RFC 3986 §5.2.4, trailing `.` or `..` resolves to a directory path with a trailing `/`.
    let hasTrailingSlash =
      (percentEncodedPath.count > 1 && percentEncodedPath.hasSuffix("/"))
      || lastSegment == "."
      || lastSegment == ".."
    var stack: [String] = []
    for segment in rawSegments {
      if segment == "." {
        continue
      } else if segment == ".." {
        if !stack.isEmpty {
          stack.removeLast()
        }
      } else {
        // Encode the wire segment once so existing percent-escapes are double-encoded (`%20` ->
        // `%2520`) while unescaped wire pchars (`:`) are single-encoded (`%3A`), matching AWS SDKs.
        stack.append(rfc3986PercentEncode(String(segment)))
      }
    }
    if stack.isEmpty {
      return "/"
    }
    let joined = "/" + stack.joined(separator: "/")
    return hasTrailingSlash ? joined + "/" : joined
  }

  /// Builds the AWS SigV4 canonical query string: skips empty query segments (`&&` or trailing
  /// `&`), RFC 3986-encodes each parameter name and value (retaining `=` with an empty value for
  /// valueless parameters), sorts by encoded key UTF-8 byte order (breaking duplicate-key ties by
  /// encoded value byte order), and joins with `&`.
  static func canonicalQueryString(from queryItems: [URLQueryItem]?) -> String {
    guard let queryItems, !queryItems.isEmpty else {
      return ""
    }
    var encodedPairs: [(key: String, value: String)] = queryItems.compactMap { item in
      // Foundation emits `(name: "", value: nil)` for empty segments like `&&` or trailing `&`.
      if item.name.isEmpty && item.value == nil {
        return nil
      }
      return (
        key: rfc3986PercentEncode(item.name),
        value: rfc3986PercentEncode(item.value ?? "")
      )
    }
    encodedPairs.sort { lhs, rhs in
      if lhs.key == rhs.key {
        return lhs.value.utf8.lexicographicallyPrecedes(rhs.value.utf8)
      }
      return lhs.key.utf8.lexicographicallyPrecedes(rhs.key.utf8)
    }
    return encodedPairs.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
  }

  /// Applies AWS SigV4's `Trimall` rule to a header value: trims leading/trailing ASCII space/tab
  /// (HTTP OWS) and collapses internal runs of spaces or tabs into a single ASCII space.
  private static func canonicalHeaderValue(_ value: String) -> String {
    var result = ""
    result.reserveCapacity(value.count)
    var pendingSpace = false
    for scalar in value.unicodeScalars {
      if scalar == " " || scalar == "\t" {
        if !result.isEmpty {
          pendingSpace = true
        }
      } else {
        if pendingSpace {
          result.append(" ")
          pendingSpace = false
        }
        result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  private static func containsHeaderControlScalar(_ value: String) -> Bool {
    value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
  }

  /// Encodes UTF-8 bytes leaving only RFC 3986 unreserved characters (`A-Z`, `a-z`, `0-9`, `-`,
  /// `_`, `.`, `~`) unescaped, with uppercase hex digits.
  ///
  /// Implemented directly over UTF-8 bytes rather than `String.addingPercentEncoding` to guarantee
  /// AWS SigV4's exact unreserved set and uppercase hex output identically across platforms.
  static func rfc3986PercentEncode(_ string: String) -> String {
    var output: [UInt8] = []
    output.reserveCapacity(string.utf8.count)
    for byte in string.utf8 {
      let isUnreserved =
        (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
        || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
        || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        || byte == UInt8(ascii: "-")
        || byte == UInt8(ascii: "_")
        || byte == UInt8(ascii: ".")
        || byte == UInt8(ascii: "~")
      if isUnreserved {
        output.append(byte)
      } else {
        output.append(UInt8(ascii: "%"))
        output.append(uppercaseHexDigits[Int(byte >> 4)])
        output.append(uppercaseHexDigits[Int(byte & 0x0F)])
      }
    }
    return String(decoding: output, as: UTF8.self)
  }

  private static func sha256Hex(_ message: String) -> String {
    let digest = SHA256.hash(data: Data(message.utf8))
    return hexEncode(digest)
  }

  private static func hmacSHA256(key: Data, message: String) -> Data {
    let symmetricKey = SymmetricKey(data: key)
    let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: symmetricKey)
    return Data(mac)
  }

  private static func hexEncode(_ bytes: some Sequence<UInt8>) -> String {
    var output: [UInt8] = []
    output.reserveCapacity(bytes.underestimatedCount * 2)
    for byte in bytes {
      output.append(lowercaseHexDigits[Int(byte >> 4)])
      output.append(lowercaseHexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: output, as: UTF8.self)
  }
}
