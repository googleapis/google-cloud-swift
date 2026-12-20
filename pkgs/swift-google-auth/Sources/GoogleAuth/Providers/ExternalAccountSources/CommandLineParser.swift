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
    guard !command.unicodeScalars.contains("\0") else {
      throw CredentialsError.parseError(
        "Invalid executable command: must not contain NUL characters"
      )
    }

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
          inToken = true
        }
        // Unquoted `\<newline>` is a POSIX line continuation and does not start or emit a token.
        escaped = false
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
      } else if Self.isPOSIXWhitespace(scalar) {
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

  /// Resolves `executable` to a non-directory executable file URL, searching non-empty entries in
  /// `environment["PATH"]` when `executable` does not contain a path separator (`/`).
  ///
  /// Never falls back to the current working directory (`.`) when `PATH` is unset, empty, or
  /// contains empty segments.
  static func resolveExecutableURL(
    _ executable: String,
    environment: [String: String]
  ) throws -> URL {
    guard
      !executable.isEmpty,
      executable != ".",
      executable != "..",
      !executable.hasSuffix("/"),
      !executable.unicodeScalars.contains("\0")
    else {
      throw ExecutableError.launchFailed(
        "Executable not found or not executable: '\(executable)'"
      )
    }

    let fileManager = FileManager.default
    if executable.contains("/") {
      let url = URL(fileURLWithPath: executable)
      guard Self.isExecutableRegularFile(url, fileManager: fileManager) else {
        throw ExecutableError.launchFailed(
          "Executable not found or not executable: '\(executable)'"
        )
      }
      return url
    }

    guard let pathValue = environment["PATH"], !pathValue.isEmpty else {
      throw ExecutableError.launchFailed(
        "Could not locate executable '\(executable)' in PATH"
      )
    }

    for rawDir in pathValue.split(separator: ":", omittingEmptySubsequences: true) {
      guard !rawDir.unicodeScalars.contains("\0") else {
        continue
      }
      let candidate = URL(fileURLWithPath: String(rawDir), isDirectory: true)
        .appendingPathComponent(executable, isDirectory: false)
      if Self.isExecutableRegularFile(candidate, fileManager: fileManager) {
        return candidate
      }
    }

    throw ExecutableError.launchFailed(
      "Could not locate executable '\(executable)' in PATH"
    )
  }

  private static func isPOSIXWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
  }

  /// Checks that `url` is an executable regular file (POSIX `access(X_OK)` returns true for
  /// searchable directories, and `execve` only executes regular files). Resolves symlinks so
  /// symlinks to directories or broken symlinks fail closed, while callers keep the original
  /// `url` so multi-call symlinked binaries preserve `argv[0]`.
  private static func isExecutableRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
    guard fileManager.isExecutableFile(atPath: url.path) else {
      return false
    }
    let resolved = url.resolvingSymlinksInPath()
    return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
  }
}
