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

import Synchronization

/// Records connection-slot callbacks for an HTTP attempt and triggers recycling on stall.
///
/// `StorageClient` binds an instance to ``StorageAttemptContext/current`` around each attempt so
/// the ``StorageHTTPClientHolder`` slot selected by `P2CHTTPClient` or `RoundRobinHTTPClient` can
/// register its generation-tagged recycle callback without changing `GoogleGax._HTTPClientProtocol`.
/// If the attempt later stalls or times out during handshake, calling ``reportStall()`` invokes and
/// clears the registered callbacks once. See `doc/design/storage_timeouts_design.md` ("Recycling
/// Sticky Connections") and `doc/design/storage_timeouts_spec.md` ("Connection Recycling Cases").
final class AttemptConnectionReporter: Sendable {
  private let callbacks = Mutex<[@Sendable () -> Void]>([])

  func register(_ callback: @escaping @Sendable () -> Void) {
    callbacks.withLock { $0.append(callback) }
  }

  func reportStall() {
    let toInvoke = callbacks.withLock { list in
      let copy = list
      list.removeAll()
      return copy
    }
    for callback in toInvoke {
      callback()
    }
  }
}

/// Task-local attempt reporter propagating stall signals through pooled HTTP clients.
enum StorageAttemptContext {
  @TaskLocal static var current: AttemptConnectionReporter? = nil
}
