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

/// Represents any error occurring during credentials resolution, initialization, or token retrieval.
///
/// - Note: As Google Cloud APIs and client libraries evolve, new error cases may be added to this
///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
///   clause in `switch` statements.
public enum CredentialsError: Error, Sendable {
  /// Indicates that the requested operation or credential type is not supported by the current backend.
  ///
  /// Examples include attempting to use Authorized User credentials in a custom universe domain
  /// (user accounts are only supported in the default `googleapis.com` universe) or requesting unsupported
  /// external credential source types.
  case notSupported(String)

  /// Indicates a failure while parsing, decoding, or validating configuration data.
  ///
  /// Examples include malformed Service Account or Authorized User JSON key files, missing required fields
  /// (such as `client_email` or `private_key`), invalid RSA private key PEM formatting, or invalid STS response payloads.
  case parseError(String)

  /// The credentials file could not be loaded or read from disk.
  ///
  /// ## Troubleshooting
  ///
  /// This error occurs when the `GOOGLE_APPLICATION_CREDENTIALS` environment variable is set to a
  /// path that does not exist or cannot be read.
  ///
  /// The `message` value identifies the file path that could not be loaded, and `underlyingError`
  /// provides the underlying filesystem error. Verify that the path in
  /// `GOOGLE_APPLICATION_CREDENTIALS` is accurate and that the process has read permissions for
  /// the file.
  ///
  /// - Important: The `message` wording is intended for humans and may change between releases.
  ///   Do not parse it or branch on its contents.
  case cannotLoadFile(message: String, underlyingError: any Error)

  /// The credentials could not obtain an access token.
  ///
  /// ## Troubleshooting
  ///
  /// The `message` value explains how the credentials were configured and what to verify next. The
  /// `underlyingError` value is the underlying failure, such as a transport error or an unsuccessful
  /// response from the token endpoint.
  ///
  /// Credentials may be configured to use a metadata server explicitly via
  /// ``CredentialsConfiguration/mds(_:)`` or implicitly when Application Default
  /// Credentials fall back to the metadata server after finding no local
  /// credentials. In most Google Cloud environments (GCE, GKE, Cloud Run) the metadata server is
  /// always available and issues the access tokens that authenticate the workload. Outside those
  /// environments, contacting the metadata server fails unless `GCE_METADATA_HOST` points to a
  /// reachable metadata server or emulator.
  ///
  /// To set up local credentials, run `gcloud auth application-default login`. More information
  /// on how to authenticate client libraries can be found at
  /// https://cloud.google.com/docs/authentication/client-libraries
  ///
  /// - Important: The `message` wording is intended for humans and may change between releases.
  ///   Do not parse it or branch on its contents.
  case cannotFetchToken(message: String, underlyingError: any Error)

  /// Application Default Credentials could not locate any credentials in the environment.
  ///
  /// Unlike ``cannotLoadFile(message:underlyingError:)``, which reports a filesystem failure when
  /// reading an explicitly configured credential file (such as `GOOGLE_APPLICATION_CREDENTIALS`),
  /// `credentialsNotFound` indicates that no credential source was configured or discovered at all.
  ///
  /// ## Troubleshooting
  ///
  /// This error occurs during Application Default Credentials (ADC) discovery when
  /// `GOOGLE_APPLICATION_CREDENTIALS` is not set, no well-known `gcloud` credentials file is
  /// present, and probing the Compute Engine metadata server is disabled via the `NO_GCE_CHECK`
  /// environment variable.
  ///
  /// To set up local credentials, run `gcloud auth application-default login` or set
  /// `GOOGLE_APPLICATION_CREDENTIALS` to the path of a credential file. More information on how
  /// to authenticate client libraries can be found at
  /// https://cloud.google.com/docs/authentication/client-libraries
  ///
  /// - Important: The associated detail string is intended for humans and may change between
  ///   releases. Do not parse it or branch on its contents.
  case credentialsNotFound(String)
}

extension CredentialsError: CustomDebugStringConvertible {
  public var debugDescription: String {
    switch self {
    case .notSupported(let detail):
      return "CredentialsError.notSupported(\(String(reflecting: detail))): \(description)"
    case .parseError(let detail):
      return "CredentialsError.parseError(\(String(reflecting: detail))): \(description)"
    case .cannotLoadFile(let message, let underlyingError):
      return
        """
        CredentialsError.cannotLoadFile: \(message)
        Underlying error: \(String(reflecting: underlyingError))
        """
    case .cannotFetchToken(let message, let underlyingError):
      return
        """
        CredentialsError.cannotFetchToken: \(message)
        Underlying error: \(String(reflecting: underlyingError))
        """
    case .credentialsNotFound(let detail):
      return "CredentialsError.credentialsNotFound(\(String(reflecting: detail))): \(description)"
    }
  }
}

extension CredentialsError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .notSupported(let detail):
      return "Operation not supported: \(detail)"
    case .parseError(let detail):
      return "Configuration parse error: \(detail)"
    case .cannotLoadFile(let message, let underlyingError):
      return "\(message): \(underlyingError)"
    case .cannotFetchToken(let message, let underlyingError):
      return "\(message): \(underlyingError)"
    case .credentialsNotFound(let detail):
      return "Credentials not found: \(detail)"
    }
  }
}

extension CredentialsError: ClassifiedAuthError {
  var errorDisposition: TokenErrorDisposition {
    switch self {
    case .parseError, .notSupported, .cannotLoadFile, .credentialsNotFound:
      return .permanent
    case .cannotFetchToken(_, let underlyingError):
      return TokenErrorDisposition.classify(underlyingError)
    }
  }
}

@_spi(GoogleCloudInternal)
extension CredentialsError {
  /// Indicates whether this credentials error represents a transient token-fetch failure that is
  /// eligible for transport-level retry or stream resumption.
  ///
  /// Returns `false` for configuration, file-loading, discovery, and universe-domain mismatch
  /// cases, as well as `.cannotFetchToken` failures wrapping permanent HTTP responses (status codes
  /// other than 408, 429, and 5xx), payload decoding errors, permanent local/URL `URLError`s,
  /// expired static tokens, or task cancellation. Returns `true` for transient and unclassified
  /// `.cannotFetchToken` failures so ambiguous transport or custom-provider errors err on retrying.
  public var _isRetryable: Bool {
    self.errorDisposition == .retryable
  }

  /// Creates a non-retryable ``CredentialsError/cannotFetchToken(message:underlyingError:)``
  /// indicating that a credential provider returned `.notModified` without a cached ``EntityTag``.
  public static func _unexpectedNotModified() -> CredentialsError {
    .cannotFetchToken(
      message: "Credential provider returned notModified when no entity tag was supplied.",
      underlyingError: UnexpectedNotModifiedError()
    )
  }
}
