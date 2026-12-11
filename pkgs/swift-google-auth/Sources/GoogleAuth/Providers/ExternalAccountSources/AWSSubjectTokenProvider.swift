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

/// A `SubjectTokenProvider` implementing [AIP-4117](https://google.aip.dev/auth/4117) AWS
/// (`aws1`) Workload Identity Federation via environment variables or EC2 IMDS (including IMDSv2)
/// and AWS Signature Version 4 signing.
///
/// Both `description` and `debugDescription` omit `environment` so process AWS secrets are never
/// leaked through Swift reflection.
struct AWSSubjectTokenProvider: SubjectTokenProvider, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  private static let imdsv2TokenTTLHeader = "x-aws-ec2-metadata-token-ttl-seconds"
  private static let imdsv2TokenTTLValue = "300"
  private static let imdsv2TokenHeader = "x-aws-ec2-metadata-token"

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

  let environmentID: String
  let regionalCredVerificationURLTemplate: String
  let regionURL: URL?
  let securityCredentialsURL: URL?
  let imdsv2SessionTokenURL: URL?
  let audience: String

  private let environment: [String: String]
  private let retryConfiguration: RetryConfiguration?
  private let httpClient: AuthHTTPClient
  private let signer: AWSSigV4Signer

  init(
    source: ExternalAccountConfig.AWSCredentialSource,
    audience: String,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    retryConfiguration: RetryConfiguration? = nil,
    httpClient: AuthHTTPClient = AuthHTTPClient(),
    timeSource: any TimeSource = SystemTimeSource()
  ) throws {
    if source.environmentID != "aws1" {
      if source.environmentID.hasPrefix("aws"), source.environmentID.count > 3 {
        throw CredentialsError.notSupported(
          "Unsupported AWS external_account environment_id '\(source.environmentID)'; "
            + "upgrade swift-google-auth to a newer version"
        )
      }
      throw CredentialsError.parseError(
        "Invalid AWS credential source environmentID: '\(source.environmentID)'"
      )
    }
    guard !source.regionalCredVerificationURLTemplate.isEmpty else {
      throw CredentialsError.parseError(
        "AWS regionalCredVerificationURLTemplate must not be empty"
      )
    }
    let sampleResolvedURL = source.regionalCredVerificationURLTemplate.replacingOccurrences(
      of: "{region}",
      with: "us-east-1"
    )
    _ = try AuthServiceEndpoint.fixed(
      sampleResolvedURL,
      settingName: "regional_cred_verification_url"
    ).resolve()

    let validatedRegionURL = try source.regionURL.map {
      try URLSubjectTokenProvider.validateExternalHTTPURL($0, settingName: "AWS regionURL")
    }
    let validatedSecurityCredsURL = try source.securityCredentialsURL.map {
      try URLSubjectTokenProvider.validateExternalHTTPURL(
        $0,
        settingName: "AWS securityCredentialsURL"
      )
    }
    let validatedIMDSv2URL = try source.imdsv2SessionTokenURL.map {
      try URLSubjectTokenProvider.validateExternalHTTPURL(
        $0,
        settingName: "AWS imdsv2SessionTokenURL"
      )
    }

    self.environmentID = source.environmentID
    self.regionalCredVerificationURLTemplate = source.regionalCredVerificationURLTemplate
    self.regionURL = validatedRegionURL
    self.securityCredentialsURL = validatedSecurityCredsURL
    self.imdsv2SessionTokenURL = validatedIMDSv2URL
    self.audience = audience
    self.environment = environment
    self.retryConfiguration = retryConfiguration
    self.httpClient = httpClient
    self.signer = AWSSigV4Signer(timeSource: timeSource)
  }

  func subjectToken() async throws -> String {
    let envRegion =
      nonEmpty(environment["AWS_REGION"]) ?? nonEmpty(environment["AWS_DEFAULT_REGION"])
    let envAccessKey = nonEmpty(environment["AWS_ACCESS_KEY_ID"])
    let envSecretKey = nonEmpty(environment["AWS_SECRET_ACCESS_KEY"])
    let envSessionToken = nonEmpty(environment["AWS_SESSION_TOKEN"])
    let hasEnvCredentials = envAccessKey != nil && envSecretKey != nil

    // Fetch a single IMDSv2 session token lazily only when at least one IMDS call is needed.
    var imdsHeaders: [String: String] = [:]
    if (envRegion == nil || !hasEnvCredentials), let imdsv2URL = imdsv2SessionTokenURL {
      let token = try await fetchIMDSv2SessionToken(url: imdsv2URL)
      imdsHeaders[Self.imdsv2TokenHeader] = token
    }

    let region: String
    if let envRegion {
      region = envRegion
    } else {
      region = try await fetchRegionFromIMDS(headers: imdsHeaders)
    }

    let credentials: AWSSecurityCredentials
    if let envAccessKey, let envSecretKey {
      credentials = AWSSecurityCredentials(
        accessKeyID: envAccessKey,
        secretAccessKey: envSecretKey,
        sessionToken: envSessionToken
      )
    } else {
      credentials = try await fetchSecurityCredentialsFromIMDS(headers: imdsHeaders)
    }

    return try signer.createSubjectToken(
      credentials: credentials,
      region: region,
      regionalCredVerificationURLTemplate: regionalCredVerificationURLTemplate,
      audience: audience
    )
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "AWSSubjectTokenProvider(environmentID: \(String(reflecting: environmentID)), "
      + "regionalCredVerificationURLTemplate: "
      + "\(String(reflecting: regionalCredVerificationURLTemplate)), "
      + "regionURL: \(String(reflecting: regionURL?.absoluteString)), "
      + "securityCredentialsURL: \(String(reflecting: securityCredentialsURL?.absoluteString)), "
      + "imdsv2SessionTokenURL: \(String(reflecting: imdsv2SessionTokenURL?.absoluteString)))"
  }

  private func fetchIMDSv2SessionToken(url: URL) async throws -> String {
    let rawToken = try await RetryEngine.retry(
      configuration: retryConfiguration ?? .defaultConfiguration,
      isRetryable: AuthHTTPError.isRetryable
    ) {
      try await httpClient.putString(
        url: url,
        headers: [Self.imdsv2TokenTTLHeader: Self.imdsv2TokenTTLValue]
      )
    }
    let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw CredentialsError.parseError("AWS IMDSv2 session token response was empty")
    }
    return trimmed
  }

  private func fetchRegionFromIMDS(headers: [String: String]) async throws -> String {
    guard let regionURL else {
      throw CredentialsError.parseError(
        "Unable to determine AWS region: set AWS_REGION/AWS_DEFAULT_REGION or configure regionURL"
      )
    }
    let rawZone = try await RetryEngine.retry(
      configuration: retryConfiguration ?? .defaultConfiguration,
      isRetryable: AuthHTTPError.isRetryable
    ) {
      try await httpClient.getString(url: regionURL, headers: headers)
    }
    guard let region = Self.parseRegion(fromAvailabilityZone: rawZone) else {
      throw CredentialsError.parseError("AWS IMDS returned an empty region/availability zone")
    }
    return region
  }

  private func fetchSecurityCredentialsFromIMDS(
    headers: [String: String]
  ) async throws -> AWSSecurityCredentials {
    guard let securityCredentialsURL else {
      throw CredentialsError.parseError(
        "Unable to determine AWS security credentials: set AWS_ACCESS_KEY_ID and "
          + "AWS_SECRET_ACCESS_KEY or configure securityCredentialsURL"
      )
    }

    let rawRoleName = try await RetryEngine.retry(
      configuration: retryConfiguration ?? .defaultConfiguration,
      isRetryable: AuthHTTPError.isRetryable
    ) {
      try await httpClient.getString(url: securityCredentialsURL, headers: headers)
    }
    let roleName = rawRoleName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard Self.isValidRoleName(roleName) else {
      throw CredentialsError.parseError("AWS IMDS returned an invalid IAM role name")
    }

    let roleCredsURL = try Self.makeRoleCredentialsURL(
      baseURL: securityCredentialsURL,
      roleName: roleName
    )
    let rawJSON = try await RetryEngine.retry(
      configuration: retryConfiguration ?? .defaultConfiguration,
      isRetryable: AuthHTTPError.isRetryable
    ) {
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
    if trimmed.count > 1,
      let lastScalar = trimmed.unicodeScalars.last,
      (lastScalar >= "a" && lastScalar <= "z") || (lastScalar >= "A" && lastScalar <= "Z")
    {
      let prefix = trimmed.dropLast()
      if let digitScalar = prefix.unicodeScalars.last,
        digitScalar >= "0" && digitScalar <= "9"
      {
        return String(prefix)
      }
    }
    return trimmed
  }

  private static func isValidRoleName(_ roleName: String) -> Bool {
    guard !roleName.isEmpty, roleName != ".", roleName != "..", !roleName.contains("..") else {
      return false
    }
    return !roleName.unicodeScalars.contains { scalar in
      scalar == "/" || scalar == "\\" || scalar == "?" || scalar == "#"
        || scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F
    }
  }

  private static func makeRoleCredentialsURL(baseURL: URL, roleName: String) throws -> URL {
    let encodedRole = AWSSigV4Signer.rfc3986PercentEncode(roleName)
    var baseString = baseURL.absoluteString
    while baseString.hasSuffix("/") {
      baseString.removeLast()
    }
    guard let combined = URL(string: "\(baseString)/\(encodedRole)") else {
      throw CredentialsError.parseError("Could not construct AWS IMDS role credentials URL")
    }
    return combined
  }
}
