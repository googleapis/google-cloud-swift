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

/// Error reported when a Cloud Storage upload or download stalls below its configured minimum rate.
///
/// When a data-plane transfer exhausts its resume policy after stalling, this error appears as the
/// underlying error inside `GoogleGax.RequestError.io(_:)` (or nested inside
/// `GoogleGax.RequestError.exhausted(.elapsedTime(maximumDuration:underlyingError:))` when
/// ``ResumePolicy/withTimeLimit(_:)`` is active) wrapped by
/// ``ReadObjectError/resumeFailed(bytesReceived:underlyingError:)``,
/// ``ReadObjectError/requestError(_:)``, or ``WriteObjectError/requestError(_:)``:
///
/// @Snippet(path: "ConfigureTimeouts", slice: "errorHandling")
public struct TransferStalledError: Error, Sendable, Equatable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  /// Configured minimum sustained transfer rate in bytes per second.
  public let minimumRateBytesPerSecond: Int

  /// Configured stall grace duration.
  public let stallTimeout: Duration

  /// Total bytes transferred during the stalled window or attempt phase.
  public let bytesTransferred: Int

  /// Active network I/O duration elapsed while below ``minimumRateBytesPerSecond``.
  public let elapsed: Duration

  /// Creates a new `TransferStalledError`.
  ///
  /// - Parameters:
  ///   - minimumRateBytesPerSecond: Configured minimum sustained rate in bytes per second.
  ///   - stallTimeout: Configured stall grace duration.
  ///   - bytesTransferred: Total bytes transferred during the stalled window or attempt phase.
  ///   - elapsed: Active network I/O duration elapsed while below `minimumRateBytesPerSecond`.
  public init(
    minimumRateBytesPerSecond: Int,
    stallTimeout: Duration,
    bytesTransferred: Int,
    elapsed: Duration
  ) {
    self.minimumRateBytesPerSecond = minimumRateBytesPerSecond
    self.stallTimeout = stallTimeout
    self.bytesTransferred = bytesTransferred
    self.elapsed = elapsed
  }

  /// A human-readable description of the stall failure.
  public var description: String {
    "Transfer stalled after transferring \(bytesTransferred) bytes in \(elapsed) "
      + "(minimum rate: \(minimumRateBytesPerSecond) B/s, stall timeout: \(stallTimeout))."
  }

  /// A detailed debug representation of the stall failure.
  public var debugDescription: String {
    "TransferStalledError(minimumRateBytesPerSecond: \(minimumRateBytesPerSecond), "
      + "stallTimeout: \(stallTimeout), bytesTransferred: \(bytesTransferred), "
      + "elapsed: \(elapsed)): \(description)"
  }
}
