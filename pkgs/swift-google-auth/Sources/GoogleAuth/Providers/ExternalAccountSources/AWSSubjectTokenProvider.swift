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

/// AWS region and security credentials parsed from process environment variables at the
/// `Credentials` initialization boundary.
///
/// Both `description` and `debugDescription` redact credential secrets via
/// `AWSSecurityCredentials`.
struct AWSEnvironment: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// AWS region parsed from `AWS_REGION` (falling back to `AWS_DEFAULT_REGION`).
  let region: String?

  /// AWS security credentials parsed from `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and
  /// optional `AWS_SESSION_TOKEN`. Present only when both access key and secret key are non-empty.
  let credentials: AWSSecurityCredentials?

  init(region: String? = nil, credentials: AWSSecurityCredentials? = nil) {
    self.region = nonEmpty(region)
    if let credentials, !credentials.accessKeyID.isEmpty, !credentials.secretAccessKey.isEmpty {
      self.credentials = credentials
    } else {
      self.credentials = nil
    }
  }

  init(environment: [String: String]) {
    self.region =
      nonEmpty(environment["AWS_REGION"]) ?? nonEmpty(environment["AWS_DEFAULT_REGION"])
    if let accessKeyID = nonEmpty(environment["AWS_ACCESS_KEY_ID"]),
      let secretAccessKey = nonEmpty(environment["AWS_SECRET_ACCESS_KEY"])
    {
      self.credentials = AWSSecurityCredentials(
        accessKeyID: accessKeyID,
        secretAccessKey: secretAccessKey,
        sessionToken: nonEmpty(environment["AWS_SESSION_TOKEN"])
      )
    } else {
      self.credentials = nil
    }
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "AWSEnvironment(region: \(String(reflecting: region)), "
      + "credentials: \(String(reflecting: credentials)))"
  }
}

/// A `SubjectTokenProvider` implementing [AIP-4117](https://google.aip.dev/auth/4117) AWS
/// (`aws1`) Workload Identity Federation via pre-parsed environment credentials or EC2 IMDS
/// (including IMDSv2) and AWS Signature Version 4 signing.
///
/// Both `description` and `debugDescription` redact AWS secrets via `AWSSecurityCredentials`.
struct AWSSubjectTokenProvider: SubjectTokenProvider,
  CustomStringConvertible, CustomDebugStringConvertible
{
  private static let imdsV2TokenTTLHeader = "x-aws-ec2-metadata-token-ttl-seconds"
  private static let imdsV2TokenTTLValue = "300"
  private static let imdsV2TokenHeader = "x-aws-ec2-metadata-token"

  /// Resolved source for the AWS region used in SigV4 signing and regional STS verification.
  enum RegionSource: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    case fixed(String)
    case imds(URL)

    var description: String { debugDescription }

    var debugDescription: String {
      switch self {
      case let .fixed(region):
        "RegionSource.fixed(\(String(reflecting: region)))"
      case .imds:
        #"RegionSource.imds("[redacted]")"#
      }
    }
  }

  /// Resolved source for AWS IAM security credentials used for SigV4 signing.
  enum CredentialsSource: Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible
  {
    case fixed(AWSSecurityCredentials)
    case imds(URL)

    var description: String { debugDescription }

    var debugDescription: String {
      switch self {
      case let .fixed(credentials):
        "CredentialsSource.fixed(\(String(reflecting: credentials)))"
      case .imds:
        #"CredentialsSource.imds("[redacted]")"#
      }
    }
  }

  /// PascalCase JSON payload returned by EC2 IMDS `/iam/security-credentials/<role>`.
  private struct IMDSCredentialsResponse: Decodable {
    let accessKeyID: String?
    let secretAccessKey: String?
    let token: String?

    enum CodingKeys: String, CodingKey {
      case accessKeyID = "AccessKeyId"
      case secretAccessKey = "SecretAccessKey"
      case token = "Token"
    }
  }

  let regionalCredentialVerificationURLTemplate: String
  let regionSource: RegionSource
  let credentialsSource: CredentialsSource
  let imdsV2SessionTokenURL: URL?
  let audience: String

  private let retryConfiguration: RetryConfiguration?
  private let httpClient: AuthHTTPClient
  private let signer: AWSSigV4Signer

  init(
    regionalCredentialVerificationURLTemplate: String =
      AWSSigV4Signer.defaultRegionalCredentialVerificationURLTemplate,
    regionURL: URL? = nil,
    securityCredentialsURL: URL? = nil,
    imdsV2SessionTokenURL: URL? = nil,
    audience: String,
    awsEnvironment: AWSEnvironment = AWSEnvironment(),
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    timeSource: any TimeSource = SystemTimeSource()
  ) throws {
    guard !audience.isEmpty else {
      throw CredentialsError.parseError("AWS audience must not be empty")
    }
    guard !audience.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
      throw CredentialsError.parseError("AWS audience must not contain control characters")
    }

    // Validate the verification URL template (and any pre-parsed environment region) up front
    // so misconfigured endpoints or malformed `AWS_REGION` values fail before touching IMDS.
    _ = try AWSSigV4Signer.resolveVerificationEndpoint(
      template: regionalCredentialVerificationURLTemplate,
      region: awsEnvironment.region ?? "us-east-1"
    )

    let validatedRegionURL = try regionURL.map {
      try URLSubjectTokenProvider.validateExternalHTTPURL($0, settingName: "AWS regionURL")
    }
    let validatedSecurityCredsURL = try securityCredentialsURL.map {
      try URLSubjectTokenProvider.validateExternalHTTPURL(
        $0,
        settingName: "AWS securityCredentialsURL"
      )
    }
    let validatedIMDSV2URL = try imdsV2SessionTokenURL.map {
      try URLSubjectTokenProvider.validateExternalHTTPURL(
        $0,
        settingName: "AWS imdsV2SessionTokenURL"
      )
    }

    let resolvedRegionSource: RegionSource
    if let envRegion = awsEnvironment.region {
      resolvedRegionSource = .fixed(envRegion)
    } else if let validatedRegionURL {
      resolvedRegionSource = .imds(validatedRegionURL)
    } else {
      throw CredentialsError.parseError(
        "Unable to determine AWS region: set AWS_REGION/AWS_DEFAULT_REGION or configure regionURL"
      )
    }

    let resolvedCredentialsSource: CredentialsSource
    if let envCredentials = awsEnvironment.credentials {
      resolvedCredentialsSource = .fixed(envCredentials)
    } else if let validatedSecurityCredsURL {
      resolvedCredentialsSource = .imds(validatedSecurityCredsURL)
    } else {
      throw CredentialsError.parseError(
        "Unable to determine AWS security credentials: set AWS_ACCESS_KEY_ID and "
          + "AWS_SECRET_ACCESS_KEY or configure securityCredentialsURL"
      )
    }

    self.regionalCredentialVerificationURLTemplate = regionalCredentialVerificationURLTemplate
    self.regionSource = resolvedRegionSource
    self.credentialsSource = resolvedCredentialsSource
    self.imdsV2SessionTokenURL = validatedIMDSV2URL
    self.audience = audience
    self.retryConfiguration = retryConfiguration
    self.httpClient = httpClient
    self.signer = AWSSigV4Signer(timeSource: timeSource)
  }

  func subjectToken() async throws -> String {
    // Fetch a single IMDSv2 session token lazily only when at least one IMDS call is needed.
    var imdsHeaders: [String: String] = [:]
    let needsIMDS: Bool =
      switch (regionSource, credentialsSource) {
      case (.fixed, .fixed):
        false
      default:
        true
      }
    if needsIMDS, let imdsV2URL = imdsV2SessionTokenURL {
      let token = try await fetchIMDSV2SessionToken(url: imdsV2URL)
      imdsHeaders[Self.imdsV2TokenHeader] = token
    }

    let region: String =
      switch regionSource {
      case let .fixed(value):
        value
      case let .imds(url):
        try await fetchRegionFromIMDS(url: url, headers: imdsHeaders)
      }

    let credentials: AWSSecurityCredentials =
      switch credentialsSource {
      case let .fixed(value):
        value
      case let .imds(url):
        try await fetchSecurityCredentialsFromIMDS(url: url, headers: imdsHeaders)
      }

    return try signer.createSubjectToken(
      credentials: credentials,
      region: region,
      regionalCredentialVerificationURLTemplate: regionalCredentialVerificationURLTemplate,
      audience: audience
    )
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    let imdsV2Desc = imdsV2SessionTokenURL == nil ? "nil" : "\"[redacted]\""
    return "AWSSubjectTokenProvider(regionalCredentialVerificationURLTemplate: \"[redacted]\", "
      + "regionSource: \(String(reflecting: regionSource)), "
      + "credentialsSource: \(String(reflecting: credentialsSource)), "
      + "imdsV2SessionTokenURL: \(imdsV2Desc))"
  }

  private func executeIMDSRequest(
    _ operation: @Sendable () async throws -> String
  ) async throws -> String {
    try await RetryEngine.retry(
      configuration: retryConfiguration ?? .defaultConfiguration,
      isRetryable: AuthHTTPError.isRetryable
    ) {
      do {
        return try await operation()
      } catch AuthHTTPError.unknown(let inner) where inner is NIOTooManyBytesError {
        throw CredentialsError.parseError(
          "AWS IMDS HTTP response exceeds maximum allowed size of \(AuthHTTPClient.maxResponseSize) bytes"
        )
      }
    }
  }

  private func fetchIMDSV2SessionToken(url: URL) async throws -> String {
    let rawToken = try await executeIMDSRequest {
      try await httpClient.putString(
        url: url,
        headers: [Self.imdsV2TokenTTLHeader: Self.imdsV2TokenTTLValue]
      )
    }
    let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw CredentialsError.parseError("AWS IMDSv2 session token response was empty")
    }
    guard
      !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    else {
      throw CredentialsError.parseError(
        "AWS IMDSv2 session token response contained invalid header characters"
      )
    }
    return trimmed
  }

  private func fetchRegionFromIMDS(url: URL, headers: [String: String]) async throws -> String {
    let rawZone = try await executeIMDSRequest {
      try await httpClient.getString(url: url, headers: headers)
    }
    guard let region = Self.parseRegion(fromAvailabilityZone: rawZone) else {
      throw CredentialsError.parseError("AWS IMDS returned an empty region/availability zone")
    }
    // Validate the substituted endpoint before fetching security credentials so a malformed
    // IMDS response fails fast without echoing its body or issuing extra IMDS calls.
    _ = try AWSSigV4Signer.resolveVerificationEndpoint(
      template: regionalCredentialVerificationURLTemplate,
      region: region
    )
    return region
  }

  private func fetchSecurityCredentialsFromIMDS(
    url: URL,
    headers: [String: String]
  ) async throws -> AWSSecurityCredentials {
    let rawRoleName = try await executeIMDSRequest {
      try await httpClient.getString(url: url, headers: headers)
    }
    let roleName = rawRoleName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard Self.isValidRoleName(roleName) else {
      throw CredentialsError.parseError("AWS IMDS returned an invalid IAM role name")
    }

    let roleCredsURL = try Self.makeRoleCredentialsURL(
      baseURL: url,
      roleName: roleName
    )
    let rawJSON = try await executeIMDSRequest {
      try await httpClient.getString(url: roleCredsURL, headers: headers)
    }

    // Use a standard JSONDecoder (not convertFromSnakeCase) because EC2 IMDS returns PascalCase
    // keys: AccessKeyId, SecretAccessKey, and Token.
    let decoded: IMDSCredentialsResponse
    do {
      decoded = try JSONDecoder().decode(IMDSCredentialsResponse.self, from: Data(rawJSON.utf8))
    } catch {
      throw CredentialsError.parseError("Failed to parse AWS IMDS security credentials JSON")
    }
    guard
      let accessKeyID = nonEmpty(decoded.accessKeyID),
      let secretAccessKey = nonEmpty(decoded.secretAccessKey)
    else {
      throw CredentialsError.parseError(
        "AWS IMDS security credentials JSON is missing AccessKeyId or SecretAccessKey"
      )
    }
    return AWSSecurityCredentials(
      accessKeyID: accessKeyID,
      secretAccessKey: secretAccessKey,
      sessionToken: decoded.token
    )
  }

  /// Strips a trailing ASCII alphabetic availability-zone suffix when preceded by an ASCII digit
  /// (for example, `us-east-1b` -> `us-east-1`, `us-gov-west-1a` -> `us-gov-west-1`), leaving
  /// plain regions like `us-east-1` intact.
  static func parseRegion(fromAvailabilityZone raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return nil
    }
    let scalars = trimmed.unicodeScalars
    if scalars.count > 1,
      let lastScalar = scalars.last,
      (lastScalar >= "a" && lastScalar <= "z") || (lastScalar >= "A" && lastScalar <= "Z")
    {
      let prefix = scalars.dropLast()
      if let digitScalar = prefix.last,
        digitScalar >= "0" && digitScalar <= "9"
      {
        return String(prefix)
      }
    }
    return trimmed
  }

  private static func isValidRoleName(_ roleName: String) -> Bool {
    guard !roleName.isEmpty, roleName != ".", roleName != ".." else {
      return false
    }
    return !roleName.unicodeScalars.contains { scalar in
      scalar == "/" || scalar == "\\" || scalar == "?" || scalar == "#"
        || scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F
    }
  }

  private static func makeRoleCredentialsURL(baseURL: URL, roleName: String) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
      throw CredentialsError.parseError("Could not construct AWS IMDS role credentials URL")
    }
    let encodedRole = AWSSigV4Signer.rfc3986PercentEncode(roleName)
    var encodedPath = components.percentEncodedPath
    while encodedPath.hasSuffix("/") {
      encodedPath.removeLast()
    }
    components.percentEncodedPath = "\(encodedPath)/\(encodedRole)"
    guard let combined = components.url else {
      throw CredentialsError.parseError("Could not construct AWS IMDS role credentials URL")
    }
    return combined
  }
}
