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

@Suite struct TransferStalledErrorTests {
  @Test func initAndProperties() {
    let error = TransferStalledError(
      minimumRateBytesPerSecond: 1024,
      stallTimeout: .seconds(30),
      bytesTransferred: 4096,
      elapsed: .seconds(31)
    )
    let anyError: any Error & Sendable = error
    #expect(anyError is TransferStalledError)
    #expect(error.minimumRateBytesPerSecond == 1024)
    #expect(error.stallTimeout == .seconds(30))
    #expect(error.bytesTransferred == 4096)
    #expect(error.elapsed == .seconds(31))
  }

  @Test func equatable() {
    let base = TransferStalledError(
      minimumRateBytesPerSecond: 1024,
      stallTimeout: .seconds(30),
      bytesTransferred: 4096,
      elapsed: .seconds(30)
    )
    let same = TransferStalledError(
      minimumRateBytesPerSecond: 1024,
      stallTimeout: .seconds(30),
      bytesTransferred: 4096,
      elapsed: .seconds(30)
    )
    let diffRate = TransferStalledError(
      minimumRateBytesPerSecond: 2048,
      stallTimeout: .seconds(30),
      bytesTransferred: 4096,
      elapsed: .seconds(30)
    )
    let diffTimeout = TransferStalledError(
      minimumRateBytesPerSecond: 1024,
      stallTimeout: .seconds(60),
      bytesTransferred: 4096,
      elapsed: .seconds(30)
    )
    let diffBytes = TransferStalledError(
      minimumRateBytesPerSecond: 1024,
      stallTimeout: .seconds(30),
      bytesTransferred: 0,
      elapsed: .seconds(30)
    )
    let diffElapsed = TransferStalledError(
      minimumRateBytesPerSecond: 1024,
      stallTimeout: .seconds(30),
      bytesTransferred: 4096,
      elapsed: .seconds(31)
    )

    #expect(base == same)
    #expect(base != diffRate)
    #expect(base != diffTimeout)
    #expect(base != diffBytes)
    #expect(base != diffElapsed)
  }

  @Test func descriptionAndDebugDescription() {
    let error = TransferStalledError(
      minimumRateBytesPerSecond: 10 * 1024 * 1024,
      stallTimeout: .seconds(120),
      bytesTransferred: 4096,
      elapsed: .seconds(120)
    )
    let anyError: any Error = error

    #expect(
      error.description
        == "Transfer stalled after transferring 4096 bytes in \(Duration.seconds(120)) "
        + "(minimum rate: \(10 * 1024 * 1024) B/s, stall timeout: \(Duration.seconds(120)))."
    )
    #expect(
      error.debugDescription
        == "TransferStalledError(minimumRateBytesPerSecond: \(10 * 1024 * 1024), "
        + "stallTimeout: \(Duration.seconds(120)), bytesTransferred: 4096, "
        + "elapsed: \(Duration.seconds(120))): \(error.description)"
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }
}
