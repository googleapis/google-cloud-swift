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

/// Finite 1-year ceiling passed to `HTTPClientRequest.execute(timeout:)` when no shorter
/// handshake or operation deadline applies (avoiding `NIODeadline` nanosecond overflow).
let unboundedExecuteTimeout: Duration = .seconds(86_400 * 365)

/// Internal stall timeout configuration (replaced by `TransferStallTimeout` in a later PR).
struct StallConfig: Sendable, Hashable {
  static var disabled: Self { Self(minimumRateBytesPerSecond: 0, timeout: .zero) }
  var minimumRateBytesPerSecond: Int
  var timeout: Duration
  var isEnabled: Bool { minimumRateBytesPerSecond > 0 && timeout > .zero }

  init(minimumRateBytesPerSecond: Int = 10 * 1024 * 1024, timeout: Duration = .seconds(120)) {
    self.minimumRateBytesPerSecond = minimumRateBytesPerSecond
    self.timeout = timeout
  }
}

/// Internal stall error payload (replaced by `TransferStalledError` in a later PR).
struct StallDetails: Error, Sendable, Equatable {
  let minimumRateBytesPerSecond: Int
  let stallTimeout: Duration
  let bytesTransferred: Int
  let elapsed: Duration
}

/// Continuous aggregate-lag progress detector for Cloud Storage data transfers.
struct StallDetector: Sendable {
  /// Outcome of recording a single active network I/O progress step.
  enum ProgressResult: Sendable, Equatable {
    case healthy
    case stalled(StallDetails)
  }

  let config: StallConfig
  private var lag: Duration = .zero
  private var activeStallElapsed: Duration = .zero
  private var bytesInStallWindow: Int = 0

  /// Bytes transferred during the active lagging interval (`lag > .zero`).
  var currentBytesInStallWindow: Int { bytesInStallWindow }

  init(config: StallConfig = StallConfig()) { self.config = config }

  /// Evaluates `bytes` transferred during `elapsed` active network I/O time.
  mutating func recordProgress(bytes: Int, elapsed: Duration) -> ProgressResult {
    guard config.isEnabled else { return .healthy }
    let clampedBytes = max(0, bytes)
    let clampedElapsed = max(.zero, elapsed)
    let expectedSec = Double(clampedBytes) / Double(config.minimumRateBytesPerSecond)
    let expected: Duration =
      (!expectedSec.isFinite || expectedSec > Double(unboundedExecuteTimeout.components.seconds))
      ? unboundedExecuteTimeout : .seconds(expectedSec)
    let nextLag = max(.zero, lag + (clampedElapsed - expected))
    if nextLag == .zero {
      reset()
      return .healthy
    }
    if lag == .zero {
      activeStallElapsed = nextLag
      bytesInStallWindow = clampedBytes
    } else {
      activeStallElapsed += clampedElapsed
      let (sum, overflow) = bytesInStallWindow.addingReportingOverflow(clampedBytes)
      bytesInStallWindow = overflow ? Int.max : sum
    }
    lag = nextLag
    guard activeStallElapsed >= config.timeout else { return .healthy }
    return .stalled(
      StallDetails(
        minimumRateBytesPerSecond: config.minimumRateBytesPerSecond,
        stallTimeout: config.timeout, bytesTransferred: bytesInStallWindow,
        elapsed: activeStallElapsed))
  }

  /// Returns the remaining active network wait budget before declaring a stall.
  func timeUntilStall() -> Duration {
    config.isEnabled ? max(.zero, config.timeout - activeStallElapsed) : unboundedExecuteTimeout
  }

  /// Resets lag and active stall counters for a fresh connection attempt.
  mutating func reset() {
    lag = .zero
    activeStallElapsed = .zero
    bytesInStallWindow = 0
  }
}
