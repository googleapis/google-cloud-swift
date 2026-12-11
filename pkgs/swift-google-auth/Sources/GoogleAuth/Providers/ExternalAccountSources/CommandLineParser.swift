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

/// Parsed executable command line split into its program name/path and argument list without
/// invoking a shell.
struct ParsedCommandLine: Sendable, Equatable {
  let executable: String
  let arguments: [String]
}

/// Shell-free POSIX quote-aware command line parser and `PATH` resolver for AIP-4117 executable
/// credential sources.
enum CommandLineParser {
  /// Splits `command` into an executable token and arguments using POSIX quoting rules (single
  /// quotes, double quotes, and backslash escapes) without invoking `/bin/sh`.
  static func split(_ command: String) throws -> ParsedCommandLine {
    var tokens: [String] = []
    var current = ""
    var inToken = false
    var inSingleQuotes = false
    var inDoubleQuotes = false
    var escaped = false

    for scalar in command.unicodeScalars {
      if escaped {
        if inDoubleQuotes {
          // Inside double quotes, backslash escapes ", \, $, `, and newline; otherwise literal.
          if scalar == "\"" || scalar == "\\" || scalar == "$" || scalar == "`" {
            current.unicodeScalars.append(scalar)
          } else if scalar == "\n" {
            // Line continuation inside double quotes.
          } else {
            current.append("\\")
            current.unicodeScalars.append(scalar)
          }
        } else if scalar != "\n" {
          current.unicodeScalars.append(scalar)
        }
        escaped = false
        inToken = true
        continue
      }

      if inSingleQuotes {
        if scalar == "'" {
          inSingleQuotes = false
        } else {
          current.unicodeScalars.append(scalar)
        }
        continue
      }

      if inDoubleQuotes {
        if scalar == "\"" {
          inDoubleQuotes = false
        } else if scalar == "\\" {
          escaped = true
        } else {
          current.unicodeScalars.append(scalar)
        }
        continue
      }

      if scalar == "'" {
        inSingleQuotes = true
        inToken = true
      } else if scalar == "\"" {
        inDoubleQuotes = true
        inToken = true
      } else if scalar == "\\" {
        escaped = true
        inToken = true
      } else if scalar.properties.isWhitespace {
        if inToken {
          tokens.append(current)
          current = ""
          inToken = false
        }
      } else {
        current.unicodeScalars.append(scalar)
        inToken = true
      }
    }

    if escaped {
      throw CredentialsError.parseError(
        "Invalid executable command: trailing escape character"
      )
    }
    if inSingleQuotes || inDoubleQuotes {
      throw CredentialsError.parseError(
        "Invalid executable command: unterminated quote"
      )
    }
    if inToken {
      tokens.append(current)
    }

    guard let executable = tokens.first, !executable.isEmpty else {
      throw CredentialsError.parseError("Executable command must not be empty")
    }
    return ParsedCommandLine(executable: executable, arguments: Array(tokens.dropFirst()))
  }

  /// Resolves `executable` to an executable file URL, searching `environment["PATH"]` when
  /// `executable` does not contain a path separator (`/`).
  static func resolveExecutableURL(
    _ executable: String,
    environment: [String: String]
  ) throws -> URL {
    let fileManager = FileManager.default
    if executable.contains("/") {
      let url = URL(fileURLWithPath: executable)
      guard fileManager.isExecutableFile(atPath: url.path) else {
        throw ExecutableError.launchFailed(
          "Executable not found or not executable: '\(executable)'"
        )
      }
      return url
    }

    let pathValue = environment["PATH"] ?? ""
    for rawDir in pathValue.split(separator: ":", omittingEmptySubsequences: false) {
      let dir = rawDir.isEmpty ? "." : String(rawDir)
      let candidate = URL(fileURLWithPath: dir).appendingPathComponent(executable)
      if fileManager.isExecutableFile(atPath: candidate.path) {
        return candidate
      }
    }

    throw ExecutableError.launchFailed(
      "Could not locate executable '\(executable)' in PATH"
    )
  }
}
