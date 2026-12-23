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

import Dispatch
import Foundation

/// A `SubjectTokenProvider` that reads a fresh third-party subject token from a local file on
/// every token acquisition attempt.
///
/// Re-reading on each call ensures rotated credentials (such as Kubernetes projected service
/// account tokens) are picked up automatically when STS tokens refresh.
struct FileSubjectTokenProvider: SubjectTokenProvider {
  /// Default maximum allowed token file size in bytes (1 MB).
  static let defaultMaxFileSize = 1024 * 1024

  /// The filesystem path to the subject token file.
  let path: String

  /// The format used to extract the subject token from the file contents.
  let format: ExternalAccountConfig.CredentialSourceFormat

  /// Maximum allowed file size in bytes to guard against unbounded memory allocation.
  let maxFileSize: Int

  init(
    path: String,
    format: ExternalAccountConfig.CredentialSourceFormat = .text,
    maxFileSize: Int = Self.defaultMaxFileSize
  ) throws {
    guard !path.isEmpty else {
      throw CredentialsError.parseError("File credential source path must not be empty")
    }
    guard maxFileSize > 0 else {
      throw CredentialsError.parseError("File credential source maxFileSize must be positive")
    }
    try SubjectTokenFormatParser.validate(format)
    self.path = path
    self.format = format
    self.maxFileSize = maxFileSize
  }

  func subjectToken() async throws -> String {
    let data = try await Self.readBoundedFileAsync(
      atPath: path,
      maxFileSize: maxFileSize,
      description: "subject token file"
    )
    return try SubjectTokenFormatParser.extractToken(from: data, format: format)
  }

  /// Reads at most `maxFileSize` bytes from a local file off Swift's cooperative thread pool,
  /// rejecting missing/unreadable files with `CredentialsError.cannotLoadFile` and oversized files
  /// with `CredentialsError.parseError`.
  static func readBoundedFileAsync(
    atPath path: String,
    maxFileSize: Int,
    description: String
  ) async throws -> Data {
    try Task.checkCancellation()
    let data: Data
    do {
      data = try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            continuation.resume(
              returning: try Self.readBoundedFile(
                atPath: path,
                maxFileSize: maxFileSize,
                description: description
              )
            )
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    } catch {
      try Task.checkCancellation()
      throw error
    }
    try Task.checkCancellation()
    return data
  }

  private static func readBoundedFile(
    atPath path: String,
    maxFileSize: Int,
    description: String
  ) throws -> Data {
    let handle: FileHandle
    do {
      handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    } catch {
      throw CredentialsError.cannotLoadFile(
        message: "Could not open \(description) at '\(path)'",
        underlyingError: error
      )
    }
    defer { try? handle.close() }

    let readLimit = maxFileSize == .max ? .max : maxFileSize + 1
    var data = Data()
    do {
      while data.count < readLimit {
        let remaining = readLimit - data.count
        guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
          break
        }
        data.append(chunk)
      }
    } catch {
      throw CredentialsError.cannotLoadFile(
        message: "Could not read \(description) at '\(path)'",
        underlyingError: error
      )
    }

    if data.count > maxFileSize {
      throw CredentialsError.parseError(
        "The \(description) '\(path)' exceeds maximum allowed size of \(maxFileSize) bytes"
      )
    }
    return data
  }
}
