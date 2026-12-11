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
  static let algorithm = "AWS4-HMAC-SHA256"
  static let requestType = "aws4_request"

  private static let emptyPayloadSHA256 =
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  let timeSource: any TimeSource

  init(timeSource: any TimeSource = SystemTimeSource()) {
    self.timeSource = timeSource
  }

  /// Creates the RFC 3986 percent-encoded JSON subject token for Google Cloud STS exchange.
  func createSubjectToken(
    credentials: AWSSecurityCredentials,
    region: String,
    regionalCredVerificationURLTemplate: String,
    audience: String
  ) throws -> String {
    guard Self.isValidAWSRegion(region) else {
      throw CredentialsError.parseError("Invalid AWS region: '\(region)'")
    }
    guard !credentials.accessKeyID.isEmpty, !credentials.secretAccessKey.isEmpty else {
      throw CredentialsError.parseError(
        "AWS security credentials must include access key and secret"
      )
    }

    let resolvedURLString = regionalCredVerificationURLTemplate.replacingOccurrences(
      of: "{region}",
      with: region
    )
    let resolvedURL = try AuthServiceEndpoint.fixed(
      resolvedURLString,
      settingName: "regional_cred_verification_url"
    ).resolve()

    guard
      let components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false),
      let rawHost = components.host,
      !rawHost.isEmpty
    else {
      throw CredentialsError.parseError(
        "Invalid regional_cred_verification_url: '\(resolvedURLString)'"
      )
    }

    let hostHeader: String
    if let port = components.port, port != 443 {
      hostHeader = "\(rawHost):\(port)"
    } else {
      hostHeader = rawHost
    }

    let firstLabel =
      rawHost.lowercased().split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
    let serviceName =
      firstLabel.hasSuffix("-fips") ? String(firstLabel.dropLast(5)) : firstLabel
    guard !serviceName.isEmpty else {
      throw CredentialsError.parseError(
        "Could not determine AWS service name from host '\(rawHost)'"
      )
    }

    let (dateStamp, amzDate) = Self.formatUTCTimestamps(timeSource.now)
    let canonicalURI = Self.normalizeCanonicalPath(components.percentEncodedPath)
    let canonicalQuery = Self.canonicalQueryString(from: components.queryItems)

    var headersToSign: [(key: String, value: String)] = [
      ("host", hostHeader),
      ("x-amz-date", amzDate),
      ("x-goog-cloud-target-resource", audience),
    ]
    if let sessionToken = credentials.sessionToken {
      headersToSign.append(("x-amz-security-token", sessionToken))
    }
    headersToSign.sort { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }

    let canonicalHeaders = headersToSign.map { header in
      "\(header.key):\(Self.canonicalHeaderValue(header.value))\n"
    }.joined()
    let signedHeaders = headersToSign.map(\.key).joined(separator: ";")

    let canonicalRequest = [
      "POST",
      canonicalURI,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      Self.emptyPayloadSHA256,
    ].joined(separator: "\n")

    let credentialScope = "\(dateStamp)/\(region)/\(serviceName)/\(Self.requestType)"
    let canonicalRequestHash = Self.sha256Hex(canonicalRequest)
    let stringToSign = [
      Self.algorithm,
      amzDate,
      credentialScope,
      canonicalRequestHash,
    ].joined(separator: "\n")

    let kDate = Self.hmacSHA256(
      key: Data("AWS4\(credentials.secretAccessKey)".utf8),
      message: dateStamp
    )
    let kRegion = Self.hmacSHA256(key: kDate, message: region)
    let kService = Self.hmacSHA256(key: kRegion, message: serviceName)
    let kSigning = Self.hmacSHA256(key: kService, message: Self.requestType)
    let signature = Self.hexEncode(Self.hmacSHA256(key: kSigning, message: stringToSign))

    let authorizationHeader =
      "\(Self.algorithm) Credential=\(credentials.accessKeyID)/\(credentialScope), "
      + "SignedHeaders=\(signedHeaders), Signature=\(signature)"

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
      url: resolvedURL.absoluteString,
      method: "POST",
      headers: serializedHeaders
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let jsonData: Data
    do {
      jsonData = try encoder.encode(payload)
    } catch {
      throw CredentialsError.parseError("Failed to serialize signed AWS request token")
    }
    guard let jsonString = String(data: jsonData, encoding: .utf8) else {
      throw CredentialsError.parseError("Failed to encode signed AWS request token as UTF-8")
    }
    return Self.rfc3986PercentEncode(jsonString)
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

  /// Validates that `region` contains only valid AWS region characters (RFC 1123 DNS label).
  static func isValidAWSRegion(_ region: String) -> Bool {
    guard
      !region.isEmpty,
      region.utf8.count <= 63,
      let first = region.first,
      let last = region.last,
      first != "-",
      last != "-"
    else {
      return false
    }
    return region.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "A" && scalar <= "Z")
        || (scalar >= "0" && scalar <= "9")
        || scalar == "-"
    }
  }

  /// Formats `date` as UTC `(YYYYMMDD, YYYYMMDD'T'HHMMSS'Z')` using a Gregorian UTC calendar.
  static func formatUTCTimestamps(_ date: Date) -> (dateStamp: String, amzDate: String) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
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

  private static func normalizeCanonicalPath(_ percentEncodedPath: String) -> String {
    guard !percentEncodedPath.isEmpty else {
      return "/"
    }
    let hasTrailingSlash = percentEncodedPath.count > 1 && percentEncodedPath.hasSuffix("/")
    var stack: [Substring] = []
    for segment in percentEncodedPath.split(separator: "/") {
      if segment == "." {
        continue
      } else if segment == ".." {
        if !stack.isEmpty {
          stack.removeLast()
        }
      } else {
        stack.append(segment)
      }
    }
    if stack.isEmpty {
      return "/"
    }
    let joined = "/" + stack.joined(separator: "/")
    return hasTrailingSlash ? joined + "/" : joined
  }

  private static func canonicalQueryString(from queryItems: [URLQueryItem]?) -> String {
    guard let queryItems, !queryItems.isEmpty else {
      return ""
    }
    var encodedPairs: [(key: String, value: String)] = queryItems.map { item in
      (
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

  /// Trims leading/trailing ASCII whitespace and collapses internal runs of spaces per AWS SigV4.
  private static func canonicalHeaderValue(_ value: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    var result = ""
    result.reserveCapacity(trimmed.count)
    var previousWasSpace = false
    for scalar in trimmed.unicodeScalars {
      if scalar == " " || scalar == "\t" {
        if !previousWasSpace {
          result.append(" ")
          previousWasSpace = true
        }
      } else {
        result.unicodeScalars.append(scalar)
        previousWasSpace = false
      }
    }
    return result
  }

  /// Encodes UTF-8 bytes leaving only RFC 3986 unreserved characters (`A-Z`, `a-z`, `0-9`, `-`,
  /// `_`, `.`, `~`) unescaped, with uppercase hex digits.
  static func rfc3986PercentEncode(_ string: String) -> String {
    let hexDigits = Array("0123456789ABCDEF".utf8)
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
        output.append(hexDigits[Int(byte >> 4)])
        output.append(hexDigits[Int(byte & 0x0F)])
      }
    }
    return String(decoding: output, as: UTF8.self)
  }

  private static func sha256Hex(_ message: String) -> String {
    let digest = SHA256.hash(data: Data(message.utf8))
    return hexEncode(Data(digest))
  }

  private static func hmacSHA256(key: Data, message: String) -> Data {
    let symmetricKey = SymmetricKey(data: key)
    let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: symmetricKey)
    return Data(mac)
  }

  private static func hexEncode(_ data: Data) -> String {
    let hexDigits = Array("0123456789abcdef".utf8)
    var output: [UInt8] = []
    output.reserveCapacity(data.count * 2)
    for byte in data {
      output.append(hexDigits[Int(byte >> 4)])
      output.append(hexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: output, as: UTF8.self)
  }
}
