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

import struct Logging.Logger

/// Finite 1-year ceiling passed to `HTTPClientRequest.execute(timeout:)` when no shorter
/// handshake or operation deadline applies (avoiding `NIODeadline` nanosecond overflow).
let unboundedExecuteTimeout: Duration = .seconds(86_400 * 365)

/// Continuous aggregate-lag progress detector for Cloud Storage data transfers.
struct StallDetector: Sendable {
  /// Outcome of recording a single active network I/O progress step.
  enum ProgressResult: Sendable, Equatable {
    case healthy
    case stalled(TransferStalledError)
  }

  let config: TransferStallTimeout
  private var lag: Duration = .zero
  private var activeStallElapsed: Duration = .zero
  private var bytesInStallWindow: Int = 0

  /// Bytes transferred during the active lagging interval (`lag > .zero`).
  var currentBytesInStallWindow: Int { bytesInStallWindow }

  init(config: TransferStallTimeout = TransferStallTimeout()) { self.config = config }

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
      TransferStalledError(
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

/// Emits a `.debug` log event when a read or write transfer stall is detected.
func logTransferStall(logger: Logger?, phase: String, error: TransferStalledError) {
  guard var logger else { return }
  logger[metadataKey: "gcp.artifact.id"] = "google-cloud-storage"
  logger[metadataKey: "gcp.client.service"] = "storage"
  logger.debug(
    "Transfer stalled",
    metadata: [
      "phase": .string(phase),
      "bytesTransferred": .string("\(error.bytesTransferred)"),
      "elapsed": .string("\(error.elapsed)"),
      "minimumRateBytesPerSecond": .string("\(error.minimumRateBytesPerSecond)"),
      "stallTimeout": .string("\(error.stallTimeout)"),
    ])
}
