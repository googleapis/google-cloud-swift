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
import GoogleWKT

/// Parses third-party subject tokens from plain-text or JSON payloads according to
/// ``ExternalAccountConfig/CredentialSourceFormat``.
///
/// Error messages intentionally omit raw payload bytes so partially-malformed files or HTTP
/// responses never expose live tokens in logs or error descriptions.
enum SubjectTokenFormatParser {
  /// Eagerly validates that `format` is well-formed (for example, that JSON formats specify a
  /// non-empty field name).
  static func validate(_ format: ExternalAccountConfig.CredentialSourceFormat) throws {
    switch format {
    case .text:
      break
    case .json(let fieldName):
      guard !fieldName.isEmpty else {
        throw CredentialsError.parseError(
          "subjectTokenFieldName must not be empty for JSON credential source format"
        )
      }
    }
  }

  /// Extracts a non-empty subject token string from raw UTF-8 `data`.
  static func extractToken(
    from data: Data,
    format: ExternalAccountConfig.CredentialSourceFormat
  ) throws -> String {
    try validate(format)
    switch format {
    case .text:
      guard let rawText = String(data: data, encoding: .utf8) else {
        throw CredentialsError.parseError("Subject token payload is not valid UTF-8")
      }
      return try extractPlainTextToken(from: rawText)
    case .json(let fieldName):
      return try extractJSONToken(from: data, fieldName: fieldName)
    }
  }

  /// Extracts a non-empty subject token string from an already UTF-8 validated `text` payload.
  static func extractToken(
    from text: String,
    format: ExternalAccountConfig.CredentialSourceFormat
  ) throws -> String {
    try validate(format)
    switch format {
    case .text:
      return try extractPlainTextToken(from: text)
    case .json(let fieldName):
      return try extractJSONToken(from: Data(text.utf8), fieldName: fieldName)
    }
  }

  private static func extractPlainTextToken(from rawText: String) throws -> String {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw CredentialsError.parseError("Subject token payload is empty")
    }
    return trimmed
  }

  private static func extractJSONToken(from data: Data, fieldName: String) throws -> String {
    let payload: WKTStruct
    do {
      payload = try JSONDecoder().decode(WKTStruct.self, from: data)
    } catch {
      throw CredentialsError.parseError("Failed to parse JSON subject token payload")
    }

    guard let value = payload[fieldName] else {
      throw CredentialsError.parseError(
        "Subject token field '\(fieldName)' was not found in JSON payload"
      )
    }
    guard case let .string(token) = value else {
      throw CredentialsError.parseError(
        "Subject token field '\(fieldName)' must be a string in JSON payload"
      )
    }
    guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw CredentialsError.parseError(
        "Subject token field '\(fieldName)' is empty in JSON payload"
      )
    }
    return token
  }
}
