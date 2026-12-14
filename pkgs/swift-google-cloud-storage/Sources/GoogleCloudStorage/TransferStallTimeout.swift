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

/// Progress-based stall timeout configuration for Cloud Storage data-plane transfers.
///
/// A transfer attempt is considered stalled if its sustained network transfer rate falls below
/// ``minimumRateBytesPerSecond`` for an active I/O interval of at least ``timeout``.
///
/// Default configuration (`10 MiB/s` over `120` seconds) targets server and cloud deployments
/// where high bandwidth is expected. Callers on slower, edge, or heavily multiplexed links should
/// configure ``minimumRateBytesPerSecond`` and ``timeout`` for their workload, or pass ``disabled``
/// to opt out:
/// ```swift
/// let stallTimeout = TransferStallTimeout(
///   minimumRateBytesPerSecond: 512 * 1024,
///   timeout: .seconds(60)
/// )
/// ```
public struct TransferStallTimeout: Sendable, Hashable {
  /// Default minimum sustained transfer rate (`10 MiB/s`, `10 * 1024 * 1024` bytes/second).
  ///
  /// This intentionally deviates from `google-cloud-cpp`'s `1` byte/second precedent to favor
  /// server-side Swift deployments.
  public static let defaultMinimumRateBytesPerSecond: Int = 10 * 1024 * 1024

  /// Default stall grace period (`120` seconds).
  public static let defaultTimeout: Duration = .seconds(120)

  /// Preset that disables progress-based stall detection.
  public static var disabled: Self {
    Self(minimumRateBytesPerSecond: 0, timeout: .zero)
  }

  /// Minimum sustained transfer rate in bytes per second.
  ///
  /// Values less than or equal to `0` disable progress-based stall detection.
  public var minimumRateBytesPerSecond: Int

  /// Grace duration a transfer may remain below ``minimumRateBytesPerSecond`` before the
  /// attempt is aborted as stalled.
  ///
  /// Values less than or equal to `.zero` disable progress-based stall detection.
  public var timeout: Duration

  /// Returns `true` when both ``minimumRateBytesPerSecond`` is positive and ``timeout`` is
  /// greater than `.zero`.
  public var isEnabled: Bool {
    minimumRateBytesPerSecond > 0 && timeout > .zero
  }

  /// Creates a new progress-based stall timeout configuration.
  ///
  /// - Parameters:
  ///   - minimumRateBytesPerSecond: Minimum sustained rate in bytes per second.
  ///     Defaults to ``defaultMinimumRateBytesPerSecond`` (`10 MiB/s`).
  ///   - timeout: Grace period before declaring a stall.
  ///     Defaults to ``defaultTimeout`` (`120` seconds).
  public init(
    minimumRateBytesPerSecond: Int = Self.defaultMinimumRateBytesPerSecond,
    timeout: Duration = Self.defaultTimeout
  ) {
    self.minimumRateBytesPerSecond = minimumRateBytesPerSecond
    self.timeout = timeout
  }

  /// Returns a copy configured by `config`.
  ///
  /// - Parameter config: A closure that mutates the copied configuration.
  /// - Returns: The modified configuration.
  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }
}
