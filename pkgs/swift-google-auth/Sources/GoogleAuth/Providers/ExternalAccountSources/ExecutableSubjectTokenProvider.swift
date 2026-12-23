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

/// A `SubjectTokenProvider` implementing [AIP-4117](https://google.aip.dev/auth/4117)
/// Executable-Sourced (Pluggable Auth) credentials.
///
/// Enforces the `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` opt-in guard before reading any
/// cached `output_file` or launching a subprocess, validates v1 JSON responses without exposing
/// raw token payloads in errors, and omits `environment` from `description`/`debugDescription`.
struct ExecutableSubjectTokenProvider: SubjectTokenProvider,
  CustomStringConvertible, CustomDebugStringConvertible
{
  static let allowExecutablesEnvVar = "GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES"
  static let supportedVersion = 1

  /// Default execution timeout (30 seconds).
  static let defaultTimeout: Duration = .seconds(30)

  /// Minimum allowed execution timeout (5 seconds).
  static let minimumTimeout: Duration = .seconds(5)

  /// Maximum allowed execution timeout (120 seconds).
  static let maximumTimeout: Duration = .seconds(120)

  /// AIP-4117 version 1 JSON response schema emitted by pluggable auth executables.
  private struct ExecutableResponse: Decodable {
    let version: Int?
    let success: Bool?
    let tokenType: String?
    let expirationTime: Int64?
    let idToken: String?
    let samlResponse: String?
    let code: String?
    let message: String?

    enum CodingKeys: String, CodingKey {
      case version
      case success
      case tokenType = "token_type"
      case expirationTime = "expiration_time"
      case idToken = "id_token"
      case samlResponse = "saml_response"
      case code
      case message
    }
  }

  let parsedCommand: ParsedCommandLine
  let timeout: Duration
  let outputFile: String?
  let audience: String
  let subjectTokenType: ExternalAccountConfig.SubjectTokenType
  let impersonatedEmail: String?

  private let environment: [String: String]
  private let runner: any ExecutableRunner
  private let timeSource: any TimeSource
  private let maxFileSize: Int

  init(
    command: String,
    timeout: Duration = defaultTimeout,
    outputFile: String? = nil,
    audience: String,
    subjectTokenType: ExternalAccountConfig.SubjectTokenType,
    serviceAccountImpersonation: ExternalAccountConfig.ServiceAccountImpersonation? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    runner: any ExecutableRunner = ProcessExecutableRunner(),
    timeSource: any TimeSource = SystemTimeSource(),
    maxFileSize: Int = FileSubjectTokenProvider.defaultMaxFileSize
  ) throws {
    let parsed = try CommandLineParser.split(command)
    guard timeout >= Self.minimumTimeout, timeout <= Self.maximumTimeout else {
      throw CredentialsError.parseError(
        "Executable timeout must be between 5 and 120 seconds"
      )
    }

    self.parsedCommand = parsed
    self.timeout = timeout
    self.outputFile = nonEmpty(outputFile)
    self.audience = audience
    self.subjectTokenType = subjectTokenType
    self.impersonatedEmail = Self.extractImpersonatedEmail(from: serviceAccountImpersonation)
    self.environment = environment
    self.runner = runner
    self.timeSource = timeSource
    self.maxFileSize = maxFileSize
  }

  func subjectToken() async throws -> String {
    try Task.checkCancellation()

    // Check opt-in security gate first before touching outputFile or spawning any subprocess.
    guard environment[Self.allowExecutablesEnvVar] == "1" else {
      throw CredentialsError.notSupported(
        "Executable credential sources are disabled by default; set "
          + "\(Self.allowExecutablesEnvVar)=1 to allow running external commands"
      )
    }

    if let outputFile, let cachedToken = try readValidCachedOutputFile(at: outputFile) {
      return cachedToken
    }

    var childEnv = environment
    childEnv["GOOGLE_EXTERNAL_ACCOUNT_AUDIENCE"] = audience
    childEnv["GOOGLE_EXTERNAL_ACCOUNT_TOKEN_TYPE"] = subjectTokenType.rawValue
    childEnv["GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE"] = "0"
    if let impersonatedEmail {
      childEnv["GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL"] = impersonatedEmail
    }
    if let outputFile {
      childEnv["GOOGLE_EXTERNAL_ACCOUNT_OUTPUT_FILE"] = outputFile
    }

    let result = try await runner.run(
      executable: parsedCommand.executable,
      arguments: parsedCommand.arguments,
      environment: childEnv,
      timeout: timeout
    )

    guard result.exitCode == 0 else {
      throw ExecutableError.nonZeroExitCode(result.exitCode)
    }

    return try parseExecutableResponse(result.stdout, isOutputFile: false)
  }

  var description: String {
    debugDescription
  }

  var debugDescription: String {
    "ExecutableSubjectTokenProvider(executable: \(String(reflecting: parsedCommand.executable)), "
      + "timeout: \(timeout), outputFile: \(String(reflecting: outputFile)), "
      + "impersonatedEmail: \(String(reflecting: impersonatedEmail)))"
  }

  /// Reads and validates a cached v1 response from `outputFile`.
  ///
  /// Returns `nil` when the file is missing, unreadable, empty, expired, or records `success: false`
  /// so the caller proceeds to execute the command. Throws permanent `CredentialsError.parseError`
  /// if the file exists with malformed JSON or invalid schema fields (per AIP-4117).
  private func readValidCachedOutputFile(at path: String) throws -> String? {
    guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
      return nil
    }
    defer { try? handle.close() }

    var data = Data()
    while data.count <= maxFileSize {
      let remaining = (maxFileSize + 1) - data.count
      guard let chunk = try? handle.read(upToCount: remaining), !chunk.isEmpty else {
        break
      }
      data.append(chunk)
    }

    if data.count > maxFileSize {
      throw CredentialsError.parseError(
        "Executable output_file '\(path)' exceeds maximum allowed size of \(maxFileSize) bytes"
      )
    }
    if data.isEmpty {
      return nil
    }
    if let text = String(data: data, encoding: .utf8),
      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return nil
    }

    do {
      return try parseExecutableResponse(data, isOutputFile: true)
    } catch is ExecutableError {
      // Expired or `success: false` entries in output_file are stale; proceed to execute command.
      return nil
    }
  }

  private func parseExecutableResponse(_ data: Data, isOutputFile: Bool) throws -> String {
    let sourceLabel = isOutputFile ? "output_file" : "executable stdout"
    let response: ExecutableResponse
    do {
      response = try JSONDecoder().decode(ExecutableResponse.self, from: data)
    } catch {
      throw CredentialsError.parseError("Failed to parse JSON from \(sourceLabel)")
    }

    guard let version = response.version else {
      throw CredentialsError.parseError("Missing 'version' field in \(sourceLabel)")
    }
    guard version == Self.supportedVersion else {
      throw CredentialsError.parseError(
        "Unsupported executable response version \(version) in \(sourceLabel); "
          + "only version \(Self.supportedVersion) is supported"
      )
    }
    guard let success = response.success else {
      throw CredentialsError.parseError("Missing 'success' field in \(sourceLabel)")
    }

    if !success {
      if isOutputFile {
        // Treat unsuccessful cached output_file responses as stale so the command re-runs.
        throw ExecutableError.unsuccessfulResponse(
          code: response.code ?? "",
          message: response.message ?? ""
        )
      }
      guard let code = nonEmpty(response.code), let message = nonEmpty(response.message) else {
        throw CredentialsError.parseError(
          "Unsuccessful executable response must include non-empty 'code' and 'message' fields"
        )
      }
      throw ExecutableError.unsuccessfulResponse(code: code, message: message)
    }

    if isOutputFile || outputFile != nil {
      guard response.expirationTime != nil else {
        throw CredentialsError.parseError(
          "Missing required 'expiration_time' field in \(sourceLabel) when output_file is set"
        )
      }
    }

    guard let rawTokenType = nonEmpty(response.tokenType) else {
      throw CredentialsError.parseError("Missing 'token_type' field in \(sourceLabel)")
    }

    let token: String
    switch rawTokenType {
    case ExternalAccountConfig.SubjectTokenType.jwt.rawValue,
      ExternalAccountConfig.SubjectTokenType.idToken.rawValue:
      guard let idToken = nonEmpty(response.idToken) else {
        throw CredentialsError.parseError("Missing 'id_token' field in \(sourceLabel)")
      }
      token = idToken
    case ExternalAccountConfig.SubjectTokenType.saml2.rawValue:
      guard let samlResponse = nonEmpty(response.samlResponse) else {
        throw CredentialsError.parseError("Missing 'saml_response' field in \(sourceLabel)")
      }
      token = samlResponse
    default:
      throw CredentialsError.parseError(
        "Unsupported 'token_type' '\(rawTokenType)' in \(sourceLabel)"
      )
    }

    if let expirationTime = response.expirationTime {
      let nowEpochSeconds = Int64(timeSource.now.timeIntervalSince1970)
      if expirationTime <= nowEpochSeconds {
        throw ExecutableError.tokenExpired
      }
    }

    return token
  }

  /// Extracts the target service account email/principal from `ServiceAccountImpersonation` in a
  /// host-agnostic way (working across `googleapis.com`, custom universes, regional `.rep.`, PSC,
  /// and proxy URLs).
  static func extractImpersonatedEmail(
    from impersonation: ExternalAccountConfig.ServiceAccountImpersonation?
  ) -> String? {
    guard let impersonation else {
      return nil
    }
    switch impersonation.target {
    case .principal(let rawPrincipal):
      if let normalized = try? ImpersonatedCredentials.normalizeServiceAccountResourceName(
        rawPrincipal
      ),
        let lastSegment = normalized.split(separator: "/").last
      {
        return String(lastSegment)
      }
      return nonEmpty(rawPrincipal)
    case .url(let url):
      guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return nil
      }
      let segments = components.path.split(separator: "/", omittingEmptySubsequences: true)
      for index in segments.indices {
        guard
          segments[index] == "projects",
          index + 3 < segments.count,
          segments[index + 2] == "serviceAccounts"
        else {
          continue
        }
        let targetSegment = segments[index + 3]
        if targetSegment.hasSuffix(":generateAccessToken") {
          let email = targetSegment.dropLast(":generateAccessToken".count)
          if !email.isEmpty {
            return String(email)
          }
        }
      }
      return nil
    }
  }
}
