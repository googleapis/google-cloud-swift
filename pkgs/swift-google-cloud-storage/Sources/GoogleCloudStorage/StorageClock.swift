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

/// Clock abstraction for deterministic time queries and sleeps in Cloud Storage transfers.
protocol StorageClock: Sendable {
  /// Returns the current instant on the monotonic clock.
  func now() -> ContinuousClock.Instant

  /// Suspends the current task for at least the given duration.
  func sleep(for duration: Duration) async throws

  /// Executes `body` with this clock visible via ``StorageClockContext/current``.
  func withCurrentContext<T>(_ body: () throws -> T) rethrows -> T

  /// Executes an async `body` with this clock visible via ``StorageClockContext/current``.
  func withCurrentContext<T>(_ body: () async throws -> T) async rethrows -> T
}

extension StorageClock {
  func withCurrentContext<T>(_ body: () throws -> T) rethrows -> T {
    try StorageClockContext.$current.withValue(self, operation: body)
  }

  func withCurrentContext<T>(_ body: () async throws -> T) async rethrows -> T {
    try await StorageClockContext.$current.withValue(self, operation: body)
  }
}

/// Default production clock backed by `ContinuousClock`.
struct SystemStorageClock: StorageClock {
  func now() -> ContinuousClock.Instant {
    ContinuousClock.now
  }

  func sleep(for duration: Duration) async throws {
    try await ContinuousClock().sleep(for: duration)
  }

  func withCurrentContext<T>(_ body: () throws -> T) rethrows -> T {
    try body()
  }

  func withCurrentContext<T>(_ body: () async throws -> T) async rethrows -> T {
    try await body()
  }
}

/// Task-local clock context propagated by `_ResumeLoop` when a non-system clock is injected.
enum StorageClockContext {
  @TaskLocal static var current: (any StorageClock)? = nil
}
