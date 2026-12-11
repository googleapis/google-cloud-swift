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

import Testing
@testable import GoogleCloudStorage

@Suite struct StallDetectorTests {
  struct ConfigEnabledCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let rate: Int
    let timeout: Duration
    let expectedEnabled: Bool
  }

  @Test(arguments: [
    ConfigEnabledCase(
      testDescription: "default rate and timeout is enabled",
      rate: 10 * 1024 * 1024,
      timeout: .seconds(120),
      expectedEnabled: true
    ),
    ConfigEnabledCase(
      testDescription: "1 B/s and 1ns timeout is enabled",
      rate: 1,
      timeout: .nanoseconds(1),
      expectedEnabled: true
    ),
    ConfigEnabledCase(
      testDescription: "zero rate disables detector",
      rate: 0,
      timeout: .seconds(10),
      expectedEnabled: false
    ),
    ConfigEnabledCase(
      testDescription: "negative rate disables detector",
      rate: -1024,
      timeout: .seconds(10),
      expectedEnabled: false
    ),
    ConfigEnabledCase(
      testDescription: "zero timeout disables detector",
      rate: 1024,
      timeout: .zero,
      expectedEnabled: false
    ),
    ConfigEnabledCase(
      testDescription: "negative timeout disables detector",
      rate: 1024,
      timeout: .seconds(-5),
      expectedEnabled: false
    ),
    ConfigEnabledCase(
      testDescription: "disabled preset is disabled",
      rate: TransferStallTimeout.disabled.minimumRateBytesPerSecond,
      timeout: TransferStallTimeout.disabled.timeout,
      expectedEnabled: false
    ),
  ])
  func configIsEnabled(_ testCase: ConfigEnabledCase) {
    let config = TransferStallTimeout(
      minimumRateBytesPerSecond: testCase.rate, timeout: testCase.timeout)
    #expect(config.isEnabled == testCase.expectedEnabled)

    var detector = StallDetector(config: config)
    if !testCase.expectedEnabled {
      #expect(detector.timeUntilStall() == unboundedExecuteTimeout)
      #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(1000)) == .healthy)
      #expect(detector.currentBytesInStallWindow == 0)
    } else {
      #expect(detector.timeUntilStall() == testCase.timeout)
    }
  }

  @Test func healthyFastTransferBuildsNoNegativeCredit() {
    let rate = 1_000_000
    let timeout = Duration.seconds(10)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    // Fast bursts at 10x minimum rate must not bank negative lag credit.
    for _ in 0..<5 {
      let result = detector.recordProgress(bytes: 10 * rate, elapsed: .seconds(1))
      #expect(result == .healthy)
      #expect(detector.timeUntilStall() == timeout)
      #expect(detector.currentBytesInStallWindow == 0)
    }

    // Immediately following fast bursts, a zero-byte hang of T stalls at T (not 10 * T).
    #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(9)) == .healthy)
    #expect(detector.timeUntilStall() == .seconds(1))
    let stalled = detector.recordProgress(bytes: 0, elapsed: .seconds(1))
    #expect(
      stalled
        == .stalled(
          TransferStalledError(
            minimumRateBytesPerSecond: rate,
            stallTimeout: timeout,
            bytesTransferred: 0,
            elapsed: .seconds(10)
          )))
  }

  @Test(arguments: [1, 1024, 10 * 1024 * 1024])
  func zeroByteBlackholeStallsAtTimeout(rate: Int) {
    let timeout = Duration.seconds(10)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    #expect(detector.timeUntilStall() == timeout)
    #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(4)) == .healthy)
    #expect(detector.timeUntilStall() == .seconds(6))
    #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(5)) == .healthy)
    #expect(detector.timeUntilStall() == .seconds(1))

    let result = detector.recordProgress(bytes: 0, elapsed: .seconds(1))
    #expect(
      result
        == .stalled(
          TransferStalledError(
            minimumRateBytesPerSecond: rate,
            stallTimeout: timeout,
            bytesTransferred: 0,
            elapsed: timeout
          )))
  }

  @Test func trickleSinkholeStallsAtTimeout() {
    let rate = 1000
    let timeout = Duration.seconds(30)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    // 1 byte every 10 seconds -> expected is 1ms per step, so lag > 0 on step 1.
    // Step 1: lag = 9.999s, activeStallElapsed = 9.999s.
    #expect(detector.recordProgress(bytes: 1, elapsed: .seconds(10)) == .healthy)
    #expect(detector.currentBytesInStallWindow == 1)

    // Step 2: activeStallElapsed = 19.999s (< 30s).
    #expect(detector.recordProgress(bytes: 1, elapsed: .seconds(10)) == .healthy)
    #expect(detector.currentBytesInStallWindow == 2)

    // Step 3: activeStallElapsed = 29.999s (< 30s); remaining budget is 1ms.
    #expect(detector.recordProgress(bytes: 1, elapsed: .seconds(10)) == .healthy)
    #expect(detector.timeUntilStall() == .milliseconds(1))

    // Completing the final 1ms triggers the stall at T with 4 bytes in window.
    let result = detector.recordProgress(bytes: 1, elapsed: .milliseconds(1))
    #expect(
      result
        == .stalled(
          TransferStalledError(
            minimumRateBytesPerSecond: rate,
            stallTimeout: timeout,
            bytesTransferred: 4,
            elapsed: .seconds(30)
          )))
  }

  @Test func sustainedSlowRateStallsNearTimeout() {
    let rate = 1000
    let timeout = Duration.seconds(10)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    // Sustained 0.9 * R (900 B/s). Naive lag accumulation would take 10 * T (100s);
    // activeStallElapsed stalls on step 11 (~10.1s).
    for step in 1...10 {
      let result = detector.recordProgress(bytes: 900, elapsed: .seconds(1))
      #expect(result == .healthy, "Expected healthy at step \(step)")
    }
    #expect(detector.currentBytesInStallWindow == 9000)

    let result = detector.recordProgress(bytes: 900, elapsed: .seconds(1))
    guard case .stalled(let details) = result else {
      Issue.record("Expected stall on step 11, got \(result)")
      return
    }
    #expect(details.minimumRateBytesPerSecond == rate)
    #expect(details.stallTimeout == timeout)
    #expect(details.bytesTransferred == 9900)
    #expect(details.elapsed >= timeout)
    #expect(details.elapsed < .seconds(11))
  }

  @Test func oscillatingBurstsBehindScheduleStall() {
    let rate = 1000
    let timeout = Duration.seconds(10)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    // Step 1: 0 B in 5s -> lag = 5s, activeStallElapsed = 5s.
    #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(5)) == .healthy)
    // Step 2: fast burst of 2000 B in 1s (expected 2s, stepLag = -1s) -> lag = 4s > 0,
    // so activeStallElapsed advances to 6s and bytesInStallWindow = 2000.
    #expect(detector.recordProgress(bytes: 2000, elapsed: .seconds(1)) == .healthy)
    #expect(detector.currentBytesInStallWindow == 2000)
    #expect(detector.timeUntilStall() == .seconds(4))

    // Step 3: 0 B in 4s -> activeStallElapsed = 10s >= T -> stalled.
    let result = detector.recordProgress(bytes: 0, elapsed: .seconds(4))
    #expect(
      result
        == .stalled(
          TransferStalledError(
            minimumRateBytesPerSecond: rate,
            stallTimeout: timeout,
            bytesTransferred: 2000,
            elapsed: .seconds(10)
          )))
  }

  @Test func oscillatingBurstsRecoveringToZeroLagResetStall() {
    let rate = 1000
    let timeout = Duration.seconds(10)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    // Enter stall window: lag = 8s, activeStallElapsed = 8s.
    #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(8)) == .healthy)
    #expect(detector.timeUntilStall() == .seconds(2))

    // Recovery burst: 10_000 B in 1s (expected 10s, stepLag = -9s) -> lag resets to 0.
    #expect(detector.recordProgress(bytes: 10_000, elapsed: .seconds(1)) == .healthy)
    #expect(detector.timeUntilStall() == timeout)
    #expect(detector.currentBytesInStallWindow == 0)

    // Subsequent 8s hang stays healthy because stall window was reset.
    #expect(detector.recordProgress(bytes: 0, elapsed: .seconds(8)) == .healthy)
    #expect(detector.timeUntilStall() == .seconds(2))
  }

  @Test func negativeInputsAreClamped() {
    let rate = 1000
    let timeout = Duration.seconds(10)
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    #expect(detector.recordProgress(bytes: -500, elapsed: .seconds(-5)) == .healthy)
    #expect(detector.timeUntilStall() == timeout)
    #expect(detector.currentBytesInStallWindow == 0)

    // Negative bytes clamped to 0, positive elapsed still counts as 0-byte wait.
    #expect(detector.recordProgress(bytes: -500, elapsed: .seconds(4)) == .healthy)
    #expect(detector.timeUntilStall() == .seconds(6))
    #expect(detector.currentBytesInStallWindow == 0)
  }

  @Test func overflowClampingOnLargeByteCounts() {
    // Case 1: single Int.max byte count clamps expected duration without crashing.
    var smallRateDetector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1, timeout: .seconds(10)))
    #expect(smallRateDetector.recordProgress(bytes: Int.max, elapsed: .seconds(1)) == .healthy)
    #expect(smallRateDetector.timeUntilStall() == .seconds(10))

    // Case 2: bytesInStallWindow saturates to Int.max via addingReportingOverflow.
    let rate = Int.max
    let timeout = Duration.seconds(100)
    var saturatingDetector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: rate, timeout: timeout))

    // Enter stall window: 0 B in 1s -> lag = 1s, activeStallElapsed = 1s.
    #expect(saturatingDetector.recordProgress(bytes: 0, elapsed: .seconds(1)) == .healthy)
    // Add (Int.max - 5) bytes over 2s: expected ~1s, stepLag ~1s, lag > 0, window = Int.max - 5.
    #expect(saturatingDetector.recordProgress(bytes: Int.max - 5, elapsed: .seconds(2)) == .healthy)
    #expect(saturatingDetector.currentBytesInStallWindow == Int.max - 5)

    // Add 100 more bytes over 97s: activeStallElapsed reaches 100s and bytesTransferred saturates to Int.max.
    let result = saturatingDetector.recordProgress(bytes: 100, elapsed: .seconds(97))
    #expect(
      result
        == .stalled(
          TransferStalledError(
            minimumRateBytesPerSecond: rate,
            stallTimeout: timeout,
            bytesTransferred: Int.max,
            elapsed: .seconds(100)
          )))
  }

  @Test func resetClearsActiveStallState() {
    var detector = StallDetector(
      config: TransferStallTimeout(minimumRateBytesPerSecond: 1000, timeout: .seconds(10)))

    #expect(detector.recordProgress(bytes: 10, elapsed: .seconds(8)) == .healthy)
    #expect(detector.currentBytesInStallWindow == 10)
    #expect(detector.timeUntilStall() < .seconds(3))

    detector.reset()
    #expect(detector.currentBytesInStallWindow == 0)
    #expect(detector.timeUntilStall() == .seconds(10))
  }
}
