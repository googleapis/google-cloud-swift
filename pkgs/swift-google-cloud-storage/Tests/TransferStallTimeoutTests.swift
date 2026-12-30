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

import GoogleCloudStorage
import Testing

@Suite struct TransferStallTimeoutTests {
  @Test func defaultsAndDisabledPreset() {
    #expect(TransferStallTimeout.defaultMinimumRateBytesPerSecond == 10 * 1024 * 1024)
    #expect(TransferStallTimeout.defaultTimeout == .seconds(120))

    let defaults = TransferStallTimeout()
    #expect(defaults.minimumRateBytesPerSecond == 10 * 1024 * 1024)
    #expect(defaults.timeout == .seconds(120))
    #expect(defaults.isEnabled == true)

    let disabled = TransferStallTimeout.disabled
    #expect(disabled.minimumRateBytesPerSecond == 0)
    #expect(disabled.timeout == .zero)
    #expect(disabled.isEnabled == false)
  }

  struct EnabledCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let rate: Int
    let timeout: Duration
    let expectedEnabled: Bool
  }

  @Test(arguments: [
    EnabledCase(
      testDescription: "default values are enabled",
      rate: TransferStallTimeout.defaultMinimumRateBytesPerSecond,
      timeout: TransferStallTimeout.defaultTimeout,
      expectedEnabled: true
    ),
    EnabledCase(
      testDescription: "minimal positive values (1 B/s, 1ns) are enabled",
      rate: 1,
      timeout: .nanoseconds(1),
      expectedEnabled: true
    ),
    EnabledCase(
      testDescription: "zero rate disables without clamping",
      rate: 0,
      timeout: .seconds(30),
      expectedEnabled: false
    ),
    EnabledCase(
      testDescription: "negative rate disables without clamping",
      rate: -512,
      timeout: .seconds(30),
      expectedEnabled: false
    ),
    EnabledCase(
      testDescription: "zero timeout disables without clamping",
      rate: 1024,
      timeout: .zero,
      expectedEnabled: false
    ),
    EnabledCase(
      testDescription: "negative timeout disables without clamping",
      rate: 1024,
      timeout: .seconds(-5),
      expectedEnabled: false
    ),
    EnabledCase(
      testDescription: "negative rate and timeout disable without clamping",
      rate: -1,
      timeout: .seconds(-1),
      expectedEnabled: false
    ),
  ])
  func isEnabledAndPreservesNonPositiveValues(_ testCase: EnabledCase) {
    let config = TransferStallTimeout(
      minimumRateBytesPerSecond: testCase.rate,
      timeout: testCase.timeout
    )
    #expect(config.minimumRateBytesPerSecond == testCase.rate)
    #expect(config.timeout == testCase.timeout)
    #expect(config.isEnabled == testCase.expectedEnabled)
  }

  @Test func hashableAndEquatable() {
    let a = TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(15))
    let b = TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(15))
    let diffRate = TransferStallTimeout(minimumRateBytesPerSecond: 2048, timeout: .seconds(15))
    let diffTimeout = TransferStallTimeout(minimumRateBytesPerSecond: 1024, timeout: .seconds(30))

    #expect(a == b)
    #expect(a != diffRate)
    #expect(a != diffTimeout)

    let set: Set<TransferStallTimeout> = [a, b, diffRate, diffTimeout]
    #expect(set.count == 3)
  }

  @Test func withFluentBuilderAndThrowingPropagation() {
    struct BuilderError: Error, Equatable {}

    let original = TransferStallTimeout()
    let updated = original.with {
      $0.minimumRateBytesPerSecond = 512 * 1024
      $0.timeout = .seconds(60)
    }

    #expect(original.minimumRateBytesPerSecond == 10 * 1024 * 1024)
    #expect(original.timeout == .seconds(120))
    #expect(updated.minimumRateBytesPerSecond == 512 * 1024)
    #expect(updated.timeout == .seconds(60))

    #expect(throws: BuilderError.self) {
      _ = try original.with {
        $0.timeout = .seconds(1)
        throw BuilderError()
      }
    }
  }
}
