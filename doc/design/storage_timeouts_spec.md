# Specification: Progress-Based Timeouts and Connection Recycling for `GoogleCloudStorage`

**Issue:** [googleapis/google-cloud-swift#1200](https://github.com/googleapis/google-cloud-swift/issues/1200)
**Status:** Proposed
**Related Documents:**
- [Storage Timeouts Design](storage_timeouts_design.md)
- [Storage Client Surface Area Design](storage.md)
- [Storage Download API Design](storage_download_api_design.md)
- [Storage Upload API Design](storage_upload_api_design.md)
- [Storage Connection Pool & Load Balancing Design](storage_load_balancing_design.md)

---

## 1. Scope, Normative Conventions, and Compatibility

This specification defines the normative public API, timeout precedence, progress-based stall detection algorithm, connection-recycling behavior, error contract, and required test matrix for data-plane operations (`readObject`, `writeObject`, and `resumeWriteObject`) in `GoogleCloudStorage` (`pkgs/swift-google-cloud-storage`), together with minimal service-agnostic `@_spi(GoogleCloudInternal)` support in `GoogleGax` (`pkgs/swift-google-gax`).

The key words `MUST`, `MUST NOT`, `REQUIRED`, `SHALL`, `SHALL NOT`, `SHOULD`, `SHOULD NOT`, `RECOMMENDED`, `MAY`, and `OPTIONAL` in this document are to be interpreted as described in [RFC 2119](https://datatracker.ietf.org/doc/html/rfc2119).

### 1.1 Swift 6 and Safety Constraints

1. All modified and newly added Swift files MUST compile under Swift 6 (`swift-tools-version: 6.2`) with `ExistentialAny`, `InternalImportsByDefault`, `MemberImportVisibility`, `NonisolatedNonsendingByDefault`, `.strictMemorySafety()`, and `-warnings-as-errors`.
2. Thread-safe mutable state in `Sendable` reference types MUST use `Synchronization.Mutex` or `Synchronization.Atomic` (or Swift `actor`s). Implementations MUST NOT introduce `NSLock`, `NIOConcurrencyHelpers.NIOLockedValueBox`, `DispatchQueue` locks, or `@unchecked Sendable`.
3. Because this feature modifies `ReadObjectCoordinator`, the implementation MUST migrate `ReadObjectCoordinator` off its legacy `NSLock` and `@unchecked Sendable` conformance to `Synchronization.Mutex` and strict `Sendable` checking.

### 1.2 Public API and Service-Agnostic Boundaries

1. All public API additions MUST be purely additive and non-breaking under `doc/public-api.md`:
   - Existing `StorageProtocol` and `ReadObjectHandleProtocol` requirements MUST NOT change signatures.
   - Existing public initializers on `StorageClientOptions`, `ReadObjectOptions`, and `WriteObjectOptions` MUST preserve source and behavioral compatibility.
2. Behavioral fix: Data-carrying upload requests MUST NOT fall back to `_HTTPClientRequest.defaultTimeout` (`60` seconds). Removing this latent 60-second failure on streaming resumable uploads (`chunkSize == nil`) is an intentional bug fix.
3. `GoogleGax` MUST remain strictly service-agnostic per `pkgs/swift-google-gax/AGENTS.md`. `GoogleGax` MUST NOT contain Cloud Storage service names, endpoints, headers, `ResumePolicy`, or stall-timeout logic.

---

## 2. Public API Surface

All new public APIs MUST comply with `doc/contributor/howto-guide-handwritten-client-api.md` (`E1`–`E10`, `I1`–`I7`, `K1`–`K4`, `O1`–`O4`, `Doc1`–`Doc7`).

### 2.1 `TransferStallTimeout`

Add `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/TransferStallTimeout.swift`:

```swift
/// Progress-based stall timeout configuration for Cloud Storage data-plane transfers.
///
/// A transfer attempt is considered stalled if its sustained network transfer rate falls below
/// ``minimumRateBytesPerSecond`` for an active I/O interval of at least ``timeout``.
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
  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }
}
```

Normative requirements for `TransferStallTimeout`:
- `TransferStallTimeout` MUST NOT conform to `Codable` (`E5`).
- `TransferStallTimeout.init` MUST NOT `throw` (`E3`, `E4`). Non-positive values (`minimumRateBytesPerSecond <= 0` or `timeout <= .zero`) MUST NOT be clamped to errors; they MUST evaluate to `isEnabled == false` and disable stall detection.
- `minimumRateBytesPerSecond` MUST use `Int` (`I3`).
- Docstrings on `TransferStallTimeout` MUST note that the `10 MiB/s` over `120` seconds default targets cloud and server deployments, and that callers on slower, edge, or heavily multiplexed links SHOULD configure `minimumRateBytesPerSecond` and `timeout` for their workload (or pass `TransferStallTimeout.disabled`).

### 2.2 `TransferStalledError`

Add `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/TransferStalledError.swift`:

```swift
/// Error reported when a Cloud Storage upload or download stalls below its configured minimum rate.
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

  public var description: String {
    "Transfer stalled after transferring \(bytesTransferred) bytes in \(elapsed) "
      + "(minimum rate: \(minimumRateBytesPerSecond) B/s, stall timeout: \(stallTimeout))."
  }

  public var debugDescription: String {
    "TransferStalledError(minimumRateBytesPerSecond: \(minimumRateBytesPerSecond), "
      + "stallTimeout: \(stallTimeout), bytesTransferred: \(bytesTransferred), "
      + "elapsed: \(elapsed)): \(description)"
  }
}
```

Normative requirements for `TransferStalledError`:
- `TransferStalledError` MUST conform to `Error`, `Sendable`, `Equatable`, `CustomStringConvertible`, and `CustomDebugStringConvertible` (`AGENTS.md`).
- `init(...)` MUST be `public` so downstream mocks can construct `TransferStalledError` without `@testable import` (`K2`).

### 2.3 `ReadObjectOptions` Additions

In `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/ReadObjectOptions.swift`, add:

```swift
/// Default progress-based stall timeout for object downloads (`10 MiB/s` over `120` seconds).
public static let defaultStallTimeout = TransferStallTimeout()

/// Overrides the per-attempt timeout for initial and resumed HTTP `GET` handshake requests.
///
/// This timeout covers connection setup and waiting for the initial HTTP response headers.
/// Once headers arrive, streaming body reads are governed by ``stallTimeout`` instead.
///
/// When `nil` (the default), the operation inherits ``StorageClientOptions/readObject``'s
/// `attemptTimeout`, and then ``StorageClientOptions/client``'s `attemptTimeout` (which defaults
/// to `15` seconds).
public var attemptTimeout: Duration? = nil

/// Overrides the progress-based stall timeout for streaming download payload reads.
///
/// When `nil` (the default), the operation inherits ``StorageClientOptions/readObject``'s
/// `stallTimeout`, or ``defaultStallTimeout`` (`10 MiB/s` over `120` seconds).
/// Pass ``TransferStallTimeout/disabled`` to disable stall detection for this read.
public var stallTimeout: TransferStallTimeout? = nil
```

`ReadObjectOptions.withDefaults(_ defaults: Self)` MUST resolve:
- `copy.attemptTimeout = self.attemptTimeout ?? defaults.attemptTimeout`
- `copy.stallTimeout = self.stallTimeout ?? defaults.stallTimeout ?? Self.defaultStallTimeout`

`ReadObjectOptions` MUST keep a single flat level of options (`I5`).

### 2.4 `WriteObjectOptions` Additions

In `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/WriteObjectOptions.swift`, add:

```swift
/// Default progress-based stall timeout for object uploads (`10 MiB/s` over `120` seconds).
public static let defaultStallTimeout = TransferStallTimeout()

/// Overrides the per-attempt timeout for upload handshake and control requests.
///
/// Applies to resumable session initiation, upload status queries, and zero-byte finalization
/// requests. Data-carrying upload requests are governed by ``stallTimeout`` instead.
///
/// When `nil` (the default), the operation inherits ``StorageClientOptions/writeObject``'s
/// `attemptTimeout`, and then ``StorageClientOptions/client``'s `attemptTimeout` (which defaults
/// to `15` seconds).
public var attemptTimeout: Duration? = nil

/// Overrides the progress-based stall timeout for data-carrying upload requests.
///
/// Applies to simple multipart uploads, chunked resumable uploads, and streaming resumable
/// uploads.
///
/// When `nil` (the default), the operation inherits ``StorageClientOptions/writeObject``'s
/// `stallTimeout`, or ``defaultStallTimeout`` (`10 MiB/s` over `120` seconds).
/// Pass ``TransferStallTimeout/disabled`` to disable stall detection for this write.
public var stallTimeout: TransferStallTimeout? = nil
```

`WriteObjectOptions.withDefaults(_ defaults: Self)` MUST resolve:
- `copy.attemptTimeout = self.attemptTimeout ?? defaults.attemptTimeout`
- `copy.stallTimeout = self.stallTimeout ?? defaults.stallTimeout ?? Self.defaultStallTimeout`

Normative documentation requirements for `WriteObjectOptions`:
- Docstrings on `WriteObjectOptions.stallTimeout` (and `WriteObjectOptions.idempotent`) MUST note that non-idempotent simple uploads (`totalSize < resumableUploadThreshold` without `ifGenerationMatch` or `idempotent = true`) fail immediately with `TransferStalledError` without retrying on stall, and that callers should configure `stallTimeout` appropriately for their network environment.

### 2.5 `GoogleGax.LimitedElapsedTime` Conformance to `ResumePolicy`

1. In `pkgs/swift-google-gax/Sources/GoogleGax/LimitedElapsedTime.swift`, add service-agnostic `@_spi(GoogleCloudInternal)` members:

```swift
@_spi(GoogleCloudInternal) public var _inner: P { inner }
@_spi(GoogleCloudInternal) public var _maximumDuration: Duration { maximumDuration }

@_spi(GoogleCloudInternal) public init(_inner: P, maximumDuration: Duration) {
  self.inner = _inner
  self.maximumDuration = maximumDuration
}
```

2. Add `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/LimitedElapsedTime+ResumePolicy.swift`:

```swift
@_spi(GoogleCloudInternal) public import GoogleGax

extension LimitedElapsedTime: ResumePolicy where P: ResumePolicy {
  public typealias Details = P.Details

  public func onError(state: ResumeState<Details>, error: RequestError) -> ResumeResult {
    switch _inner.onError(state: state, error: error) {
    case .permanent(let e):
      return .permanent(e)
    case .exhausted(let e):
      return .exhausted(e)
    case .resume(let e):
      if ContinuousClock.now >= state.start + _maximumDuration {
        return .exhausted(
          .exhausted(.elapsedTime(maximumDuration: _maximumDuration, underlyingError: e)))
      }
      return .resume(e)
    }
  }

  public func onProgress(state: inout ResumeState<Details>) {
    _inner.onProgress(state: &state)
  }

  public func remainingTime(state: ResumeState<Details>) -> Duration? {
    let deadline = state.start + _maximumDuration
    let now = ContinuousClock.now
    let remaining = now < deadline ? (deadline - now) : .zero
    if let innerRemaining = _inner.remainingTime(state: state) {
      return min(remaining, innerRemaining)
    }
    return remaining
  }
}

extension ResumePolicy {
  /// Decorates a ``ResumePolicy`` to cap the total wall-clock elapsed time of the transfer.
  ///
  /// - Parameter maximumDuration: The maximum duration allowed from `ResumeState.start`.
  /// - Returns: A decorated resume policy.
  public func withTimeLimit(_ maximumDuration: Duration) -> LimitedElapsedTime<Self> {
    LimitedElapsedTime(_inner: self, maximumDuration: maximumDuration)
  }
}
```

Normative requirements for `LimitedElapsedTime: ResumePolicy`:
- `onProgress(state:)` MUST forward to `_inner.onProgress(state:)` and MUST NOT alter `state.start`.
- When `ContinuousClock.now >= state.start + _maximumDuration`, `onError` MUST return `.exhausted(.exhausted(.elapsedTime(maximumDuration: _maximumDuration, underlyingError: e)))` (matching `LimitedElapsedTime+RetryPolicy.swift` semantics).
- Because `GoogleCloudStorage` owns `ResumePolicy`, this extension is non-retroactive under Swift 6.

---

## 3. Timeout Resolution, Precedence, and Operation-Wide Deadline Rules

### 3.1 Request-Type Timeout Mapping

Every HTTP request issued by `StorageClient` MUST resolve its effective timeout according to the table below:

| Operation & HTTP Request | Timeout Mechanism | Precedence Chain | Clamped by `remainingTime`? |
| :--- | :--- | :--- | :--- |
| `startResumableSession` (`POST ?uploadType=resumable`) | Handshake `attemptTimeout` | `options.attemptTimeout` → `clientOptions.writeObject.attemptTimeout` → `clientOptions.client.attemptTimeout` (`15s` default) | Yes |
| `queryUploadStatus` (`PUT <sessionURI>`, `Content-Range: bytes */*`, `Content-Length: 0`) | Handshake `attemptTimeout` | Same as above | Yes |
| Empty finalization chunk (`PUT <sessionURI>`, `Content-Range: bytes */N`, `Content-Length: 0`) | Handshake `attemptTimeout` | Same as above | Yes |
| `readObject` initial `GET` (headers / TTFB) | Handshake `attemptTimeout` | `options.attemptTimeout` → `clientOptions.readObject.attemptTimeout` → `clientOptions.client.attemptTimeout` (`15s` default) | Yes |
| `readObject` resumed `GET` (headers / TTFB) | Handshake `attemptTimeout` | Same as above | Yes |
| `readObject` streaming body (`nextChunk`) | Progress `stallTimeout` | `options.stallTimeout` → `clientOptions.readObject.stallTimeout` → `ReadObjectOptions.defaultStallTimeout` (`10 MiB/s`, `120s`) | Yes |
| `writeObject` streaming resumable `PUT` (`chunkSize == nil`, seekable) | Progress `stallTimeout` (watchdog + post-final-byte wait) | `options.stallTimeout` → `clientOptions.writeObject.stallTimeout` → `WriteObjectOptions.defaultStallTimeout` (`10 MiB/s`, `120s`) | Yes |
| `writeObject` chunked resumable `PUT` (`chunkSize != nil` or non-seekable) | Progress `stallTimeout` (cross-chunk lag + post-final-byte wait) | Same as above | Yes |
| `writeObject` simple multipart `POST` (`totalSize < resumableUploadThreshold`) | Progress `stallTimeout` (watchdog + post-final-byte wait) | Same as above | Yes |

### 3.2 Unbounded Execute Ceiling and Handshake Fallback

1. **Unbounded Fallback Ceiling (`unboundedExecuteTimeout`):** Whenever `StorageClient` invokes `_HTTPClientRequest.execute(timeout:)` without a finite handshake or `remainingTime` cap (such as data-carrying upload requests controlled by the stall watchdog, or handshakes when both `attemptTimeout` and `stallTimeout` are disabled and `remainingTime == nil`), `StorageClient` MUST pass `unboundedExecuteTimeout = Duration.seconds(86_400 * 365)` (`1` year) and MUST NOT call parameterless `request.execute()` (which defaults to `60` seconds). `StorageClient` MUST NOT pass `Duration.seconds(Int64.max)`, because `NIODeadline.now() + TimeAmount(duration)` clamps or overflows when converted to nanosecond deadlines.
2. **Handshake Fallback when `attemptTimeout == nil`:** If the resolved handshake `attemptTimeout` is `nil` (for example, `StorageClientOptions.client.attemptTimeout = nil` and operation `attemptTimeout == nil`), handshake requests MUST use `stallTimeout.timeout` if `stallTimeout.isEnabled` is `true`, and otherwise MUST use `unboundedExecuteTimeout`, clamped to `remainingTime` in both cases.

### 3.3 `_ResumeLoop` Pre-Attempt Expiry Check

In `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/ResumeLoop.swift`, before executing every `attempt(remainingTime)` closure inside `_ResumeLoop.run(state:attempt:sleep:)`:
- `_ResumeLoop` MUST query `let remainingTime = resumePolicy.remainingTime(state: state)`.
- If `let remaining = remainingTime, remaining <= .zero`, `_ResumeLoop` MUST immediately throw `RequestError.exhausted(.elapsedTime(underlyingError: lastError))` without invoking `attempt`.
- `_ResumeLoop` MUST retain `lastError: RequestError?` across loop iterations so exhaustion preserves the preceding error when available.

### 3.4 Clamping and Global-Deadline Attribution

1. Whenever both a step timeout ($t_{\text{step}}$, from handshake `attemptTimeout` or `stallTimeout`) and `remainingTime` ($t_{\text{rem}}$) are active, the effective timeout MUST be $\min(t_{\text{step}}, t_{\text{rem}})$.
2. If an operation's global `ResumePolicy.remainingTime` reaches $\le \text{.zero}$ at the time a timeout fires, the failure MUST be attributed to global deadline exhaustion (`RequestError.exhausted(.elapsedTime(...))`), MUST NOT be converted to `TransferStalledError`, MUST NOT trigger connection recycling, and MUST NOT trigger another resume attempt.

---

## 4. Continuous Aggregate-Lag Stall Detection Algorithm (`StallDetector`)

Implement `internal struct StallDetector: Sendable` in `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/StallDetector.swift`.

### 4.1 Configuration and State

- Configuration (when `stallTimeout.isEnabled == true`):
  - `minimumRateBytesPerSecond`: $R > 0$ (`Int`)
  - `timeout`: $T > \text{.zero}$ (`Duration`)
- Mutable state:
  - `lag: Duration = .zero` (aggregate schedule lag, always $\ge \text{.zero}$; fast bursts MUST NOT build negative credit)
  - `activeStallElapsed: Duration = .zero` (active network I/O duration elapsed while `lag > .zero`)
  - `bytesInStallWindow: Int = 0` (bytes transferred during the active `lag > .zero` interval, reported in `TransferStalledError.bytesTransferred`)

### 4.2 Step Update (`recordProgress(bytes:elapsed:)`)

Define `enum ProgressResult: Sendable, Equatable { case healthy; case stalled(TransferStalledError) }`.

Given `(bytes: Int, elapsed: Duration)`:
1. Clamp inputs: `clampedBytes = max(0, bytes)` and `clampedElapsed = max(.zero, elapsed)`.
2. Compute expected duration at rate $R$:
   $$\Delta t_{\text{expected}} = \text{Duration.seconds}\!\left(\frac{\text{Double}(\text{clampedBytes})}{\text{Double}(R)}\right)$$
   If `Double(clampedBytes) / Double(R)` is non-finite or exceeds `Double(Int64.max / 2)` seconds, clamp $\Delta t_{\text{expected}}$ to a finite representable `Duration` (`Duration.seconds(86_400 * 365)`).
3. Compute step lag:
   $$\Delta\text{lag} = \text{clampedElapsed} - \Delta t_{\text{expected}}$$
4. Compute updated aggregate lag:
   $$\text{lag}' = \max(\text{.zero},\; \text{lag} + \Delta\text{lag})$$
5. Update state:
   - **Case 1 ($\text{lag}' == \text{.zero}$):**
     - `lag = .zero`
     - `activeStallElapsed = .zero`
     - `bytesInStallWindow = 0`
     - Return `.healthy`.
   - **Case 2 ($\text{lag}' > \text{.zero}$ and previous `lag == .zero`, entering stall):**
     - `lag = lag'`
     - `activeStallElapsed = lag'` (the portion of `clampedElapsed` spent below rate $R$; when `clampedBytes == 0`, this equals `clampedElapsed`)
     - `bytesInStallWindow = clampedBytes`
   - **Case 3 ($\text{lag}' > \text{.zero}$ and previous `lag > .zero`, continuing stall):**
     - `lag = lag'`
     - `activeStallElapsed += clampedElapsed` (advances by the full active network wait duration while `lag > .zero`, ensuring sustained slow transfers at rate $r < R$ stall in $T$ rather than $T / (1 - r/R)$)
     - `let (sum, overflow) = bytesInStallWindow.addingReportingOverflow(clampedBytes)`
     - `bytesInStallWindow = overflow ? Int.max : sum`
6. Check stall threshold:
   - If `activeStallElapsed >= timeout`, return:
     `.stalled(TransferStalledError(minimumRateBytesPerSecond: R, stallTimeout: T, bytesTransferred: bytesInStallWindow, elapsed: activeStallElapsed))`.
   - Otherwise, return `.healthy`.

### 4.3 Blocking Wait Budget (`timeUntilStall()`)

`func timeUntilStall() -> Duration` MUST return `max(.zero, timeout - activeStallElapsed)`. Because `timeUntilStall()` depends strictly on `timeout - activeStallElapsed`, a zero-byte blackhole MUST abort in at most $T$ regardless of how small $R$ is configured (including low custom rates such as `1` byte/second).

### 4.4 Active Network Time Only Invariant

1. **Downloads:** `StallDetector` MUST ONLY measure time elapsed inside active network pulls (`BodyStreamReader.pullOne()`). Time elapsed between successive consumer calls to `AsyncIterator.next()` MUST NOT be charged to `StallDetector`.
2. **Uploads:** `StallDetector` MUST ONLY measure time elapsed while waiting on HTTP transport writability or waiting for the HTTP response after the final slice is yielded. Time elapsed inside `WriteObjectSource.read(maxBytes:)` or `SeekableWriteObjectSource.seek(to:)` MUST NOT be charged to `StallDetector`.
3. **Hot-Path Throughput Overhead:** Active-network-time tracking SHOULD minimize per-chunk and per-slice lock acquisitions, clock reads, and timer or task allocations so single-stream data-plane throughput meets the `≤ 5%` regression bound in Section 9. When `stallTimeout.isEnabled == false` and `remainingTime == nil`, implementations SHOULD bypass stall-monitoring wrappers and timing hooks altogether.

### 4.5 Upload Sub-Chunk Slicing and Post-Final-Byte Response Wait

1. **Sub-Chunk Slicing:** Data-carrying upload bodies under active stall monitoring MUST be wrapped in an internal `ProgressTrackedUploadBody` (`AsyncSequence<NIOCore.ByteBuffer, any Error> & Sendable`) that slices outgoing buffers using zero-copy `ByteBuffer.getSlice(at:length:)` (with an initial internal ceiling of `uploadProgressSliceSize = 256 * 1024` bytes, or `256 KiB`) so `AsyncHTTPClient` emits flow-control demand signals periodically even on multi-megabyte chunks or single-`PUT` streaming uploads. The `256 KiB` value is an internal tuning constant rather than a public contract: implementations MAY scale the slice size adaptively from `minimumRateBytesPerSecond * timeout` (up to `defaultStreamChunkSize`) and SHOULD bypass slicing when `stallTimeout.isEnabled == false`, validated with `StorageW1R3Benchmark` against the `≤ 5%` single-stream throughput gate in Section 9.
2. **Post-Final-Byte Response Wait:** Once `ProgressTrackedUploadBody` finishes yielding its final slice and returns `nil`, the client can no longer observe wire progress even though the OS kernel TCP send buffer (`net.ipv4.tcp_wmem`, typically up to `4 MiB` on Linux/GCE) may have accepted the final several megabytes long before the NIC finishes transmitting them on the wire. Without an allowance for those kernel-buffered bytes to drain, a healthy slower link configured with a short grace window can hit a false-positive `TransferStalledError` while waiting for GCS's `200`, `201`, or `308` response. Therefore, the upload monitor MUST transition to the **response wait phase** with remaining timeout budget:
   $$B_{\text{tail}} = \min(\text{requestBodyBytes},\; 4 \times 1024 \times 1024)$$
   $$t_{\text{drain}} = \min\!\left(\text{Duration.seconds}\!\left(\frac{\text{Double}(B_{\text{tail}})}{\text{Double}(R)}\right),\; \text{Duration.seconds}(60)\right)$$
   $$t_{\text{response}} = t_{\text{drain}} + \text{stallDetector.timeUntilStall()}$$
   clamped to `remainingTime` if bounded.
   - The `60`-second ceiling prevents low custom rates (such as `1 B/s`) from waiting $4 \times 10^6$ seconds (~48 days) on a dead connection while preserving the full `4 MiB` drain allowance for rates $\ge 68\text{ KiB/s}$:

   | Config ($R$, $T$, body $\ge 4\text{ MiB}$) | $t_{\text{drain}}$ | $t_{\text{response}}$ (from healthy state) | Effect |
   | :--- | :--- | :--- | :--- |
   | `10 MiB/s`, `120s` (default) | `0.4s` | `120.4s` | Negligible (`+0.3%`) |
   | `512 KiB/s`, `5s` (slower link, tight grace) | `8.0s` | `13.0s` | Prevents false stall while a healthy `600 KiB/s` link drains `4 MiB` buffered in kernel memory (~`6.8s`) |
   | `1 B/s`, `120s` (very low custom rate) | `60.0s` (capped) | `180.0s` | Bounds dead-connection wait while still giving full `60s` drain headroom |

### 4.6 Cross-Chunk State Persistence in Chunked Resumable Uploads

For chunked resumable uploads (`chunkSize != nil` or non-seekable `WriteObjectSource`), the `StallDetector` instance MUST persist across consecutive successful chunks within the same upload attempt sequence so oscillating or steadily slow chunks accumulate lag across chunk boundaries. Whenever any error or stall triggers a resume via `_ResumeLoop`, `StallDetector` MUST be reset to a fresh state for the resumed connection.

---

## 5. Download Execution Mechanics (`ReadObjectCoordinator`)

### 5.1 State Synchronization and `BodyStreamReader`

1. `ReadObjectCoordinator` MUST replace `NSLock` and `@unchecked Sendable` with `Synchronization.Mutex<State>` and `final class ReadObjectCoordinator: Sendable`.
2. `_HTTPResponseBody.AsyncIterator` MUST NOT be stored across `Mutex` locks or moved across concurrency domains. Instead, `ReadObjectCoordinator` MUST wrap `response.body` in an internal `BodyStreamReader` actor or `Sendable` coordinator that owns `var iterator = response.body.makeAsyncIterator()` exclusively inside a single long-lived stream-reader `Task`:
   - `BodyStreamReader.pullOne()` MUST be strictly demand-driven: it pulls at most one `NIOCore.ByteBuffer?` per `pullOne()` call (zero speculative buffering or read-ahead) so HTTP/2 window backpressure is preserved when the application pauses iteration.
   - `BodyStreamReader.cancel()` MUST cancel its internal reader `Task` and fail any pending `pullOne()` waiter with `CancellationError`. Cancelling the `Task` drops `TransactionBody.AsyncIterator`, triggering `NIOAsyncSequenceProducer.didTerminate()` and closing the HTTP/2 stream (`RST_STREAM`) or HTTP/1.1 connection.
3. On `ReadObjectCoordinator.cancel()` or enclosing task cancellation, `ReadObjectCoordinator` MUST cancel `BodyStreamReader` immediately and throw `CancellationError` without recycling the connection slot or invoking `_ResumeLoop`.

### 5.2 Chunk Read Loop (`nextChunkImpl`)

When `options.stallTimeout` is enabled (`stallTimeout.isEnabled == true`) or `resumePolicy.remainingTime` is non-nil:

1. Before calling `pullOne()`, compute `remainingTime = resumeLoop.resumePolicy.remainingTime(state: state)`. If `let remaining = remainingTime, remaining <= .zero`, cancel `BodyStreamReader`, mark finished, and pass `RequestError.exhausted(.elapsedTime(underlyingError: nil))` through the `ReadObjectError` mapping rules (Section 8).
2. Compute `stepTimeout`:
   - If `stallTimeout.isEnabled`: `min(stallDetector.timeUntilStall(), remainingTime ?? .seconds(86_400 * 365))` (or `stallDetector.timeUntilStall()` when `remainingTime == nil`).
   - If `!stallTimeout.isEnabled` and `let remaining = remainingTime`: `remaining`.
   - If neither is bounded: call `reader.pullOne()` directly without a timeout race.
3. When `stepTimeout` is active, enforce `stepTimeout` on each active `reader.pullOne()` call without charging inter-call consumer pauses. To avoid per-chunk `TaskGroup` or sleep-timer allocation overhead on high-throughput downloads, implementations SHOULD use a single persistent per-attempt watchdog task (matching uploads) or amortized deadline checks rather than spawning a timer task per chunk:
   - Record `pullStart = clock.now` immediately before starting `reader.pullOne()`.
   - **Case A — EOF (`chunk == nil`):** Cancel or disarm any active wait timer for the step, validate checksums (`validateChecksumsAtEOFLocked`), mark finished, and return `nil`. An EOF MUST NEVER fail with a stall error.
   - **Case B — Chunk received (`chunk` of $B$ bytes):**
     - Cancel or disarm any active wait timer for the step and compute `waitElapsed = clock.now - pullStart`.
     - If `stallTimeout.isEnabled`: evaluate `stallDetector.recordProgress(bytes: B, elapsed: waitElapsed)`.
     - Check completion exception: if `expectedTotalBytes` is known (`ReadObjectDetails.totalBytes`) and `bytesReceived + UInt64(B) == expectedTotalBytes`, the entire payload has already arrived; treat the chunk as `.healthy` rather than discarding a completed download.
     - If `.healthy` (or completed): record chunk progress (`bytesReceived += UInt64(B)`, `resumeState.details.bytesRead = bytesReceived`, `resumeLoop.onProgress(state: &resumeState)`, update CRC32C/MD5 calculators) and return `ByteChunk(chunk)`.
     - If `.stalled(stallError)`: MUST NOT increment `bytesReceived`, MUST NOT update `resumeState.details.bytesRead`, and MUST NOT update checksum calculators for the discarded chunk. Cancel `BodyStreamReader`, call `attemptReporter.reportStall()`, pass `RequestError.io(stallError)` to `resumeLoop.handleError`, reset `stallDetector`, and call `resumeDownload` (which pins `generation` and requests `Range: bytes=<bytesReceived>-`).
   - **Case C — Timeout task finishes first:**
     - Cancel `reader.pullOne()` and `BodyStreamReader`.
     - Check whether global `remainingTime` has expired (`resumeLoop.resumePolicy.remainingTime(state: state) <= .zero`):
       - If expired: MUST NOT recycle the connection slot and MUST NOT resume; pass `RequestError.exhausted(.elapsedTime(underlyingError: nil))` through `ReadObjectError` mapping.
       - Otherwise: construct `TransferStalledError(minimumRateBytesPerSecond: R, stallTimeout: T, bytesTransferred: currentBytesInStallWindow, elapsed: T)`, call `attemptReporter.reportStall()`, pass `RequestError.io(stallError)` to `resumeLoop.handleError`, reset `stallDetector`, and call `resumeDownload`.

### 5.3 Initial and Resumed `GET` Requests and Zero-Byte Reads

1. `fetchInitial` and `resumeDownload` MUST pass the resolved handshake timeout (Section 3.1 & 3.2) to `request.execute(timeout:)`, wrapped with `StorageAttemptContext.$current` bound to a fresh `AttemptConnectionReporter`.
2. If `request.execute(timeout:)` throws `HTTPClientError.deadlineExceeded`:
   - If `resumePolicy.remainingTime` has expired ($\le \text{.zero}$), convert to `RequestError.exhausted(.elapsedTime(underlyingError: .io(error)))` without recycling the connection slot.
   - Otherwise, call `attemptReporter.reportStall()` and throw `RequestError.io(error)` into `_ResumeLoop`.
3. Zero-byte reads (`ReadObjectRange.zero` or `0`-byte objects) MUST still enforce handshake `attemptTimeout` on `GET` headers and return `nil` immediately from `body` without invoking `StallDetector`.

---

## 6. Upload Execution Mechanics (`StorageClient+WriteObject`)

All five parameterless `request.execute()` calls in `StorageClient+WriteObject.swift` (`performSimpleUpload`, `startResumableSession`, `queryUploadStatus`, `sendChunk`, `sendStreamAttempt`) MUST be replaced with explicit timeout-aware execution.

### 6.1 Handshake and Control Requests

`startResumableSession`, `queryUploadStatus`, and zero-byte finalization `sendChunk` (`data.isEmpty`) MUST:
1. Resolve `effectiveHandshakeTimeout` from `WriteObjectOptions.attemptTimeout` → `StorageClientOptions.writeObject.attemptTimeout` → `StorageClientOptions.client.attemptTimeout` (falling back per Section 3.2) and clamp to `remainingTime`.
2. Bind `StorageAttemptContext.$current` to a fresh `AttemptConnectionReporter` during `request.execute(timeout: effectiveHandshakeTimeout)`.
3. On `HTTPClientError.deadlineExceeded`: if `remainingTime <= .zero`, throw `RequestError.exhausted(.elapsedTime(underlyingError: .io(error)))` without recycling; otherwise call `attemptReporter.reportStall()` and throw `RequestError.io(error)` into `_ResumeLoop`.

### 6.2 Data-Carrying Upload Requests (`sendStreamAttempt`, non-empty `sendChunk`, `performSimpleUpload`)

1. **Pre-Attempt Deadline Check:** Before building/executing the HTTP request, if `remainingTime <= .zero`, throw `RequestError.exhausted(.elapsedTime(underlyingError: nil))`.
2. **Progress-Tracked Request Body & Shared `UploadStallMonitor`:**
   - Wrap the outgoing payload (`ChecksummedSource`, `ByteChunk`, or `MultipartUploadStream`) in `ProgressTrackedUploadBody` (`uploadProgressSliceSize = 256 * 1024`).
   - `ProgressTrackedUploadBody` shares a `Mutex`-backed `UploadStallMonitor` (holding `StallDetector`, `clock`, `inLocalSourceRead: Bool`, `lastYieldTime`, `isInResponsePhase: Bool`, and `totalBodyBytes`) with a concurrent watchdog child task inside `withThrowingTaskGroup`:
     - Immediately before `underlying.next()` (reading from `WriteObjectSource`), `ProgressTrackedUploadBody` sets `inLocalSourceRead = true` so local disk or application stream delays never charge `StallDetector`.
     - Upon `underlying.next()` returning a buffer, `ProgressTrackedUploadBody` sets `inLocalSourceRead = false` and slices it into $\le 256\text{ KiB}$ sub-buffers.
     - Whenever `AsyncHTTPClient` calls `next()` for the next slice (signaling transport writability for the previous slice), if a previous slice was pending acknowledgment (`pendingSliceBytes > 0`), the monitor computes `networkWait = clock.now - lastYieldTime` and invokes `stallDetector.recordProgress(bytes: pendingSliceBytes, elapsed: networkWait)`. If `.stalled(err)` is returned, `ProgressTrackedUploadBody` throws `err` (terminating the upload stream immediately).
     - When `underlying` finishes and all slices are yielded, `ProgressTrackedUploadBody.next()` transitions the monitor to `isInResponsePhase = true` and returns `nil`.
   - Meanwhile, the watchdog task sleeps in a loop until `monitor.nextDeadline(remainingTime:)` (considering `inLocalSourceRead`, `isInResponsePhase` per Section 4.5, and `remainingTime`):
     - If `UploadStallMonitor` detects a stall or global `remainingTime` expiry, the watchdog cancels the `request.execute(timeout:)` child task and reports the terminal cause (`TransferStalledError` or `RequestError.exhausted(.elapsedTime(...))`).
3. **Resumable vs. Simple Upload Recovery:**
   - On `TransferStalledError` during `sendStreamAttempt` or non-empty `sendChunk`: call `attemptReporter.reportStall()`, reset `StallDetector`, and pass `RequestError.io(stallError)` to `_ResumeLoop.handleError`, which backs off, executes `queryUploadStatus`, seeks/reconciles to the server's committed offset, and resumes on a fresh connection.
   - On `TransferStalledError` during `performSimpleUpload`: call `attemptReporter.reportStall()` and pass `RequestError.io(stallError)` to `_ResumeLoop.handleError`. Non-idempotent simple uploads (`idempotent == false`) fail immediately via `StorageResumePolicy`; idempotent simple uploads (`ifGenerationMatch != nil` or `options.idempotent == true`) rewind and retry with the same `x-goog-gcs-idempotency-token`.
   - **Non-Idempotent Simple-Upload & Default-Tuning Documentation:** User guides and API docstrings MUST prominently explain that non-idempotent simple uploads (`totalSize < resumableUploadThreshold` without `ifGenerationMatch` or `idempotent = true`) fail immediately with `TransferStalledError` without retrying on stall, and that callers SHOULD configure `stallTimeout` (or pass `TransferStallTimeout.disabled`) when the `10 MiB/s` / `120s` default does not fit their workload.
   - **Simple-Upload Precondition Caveat:** Because GCS JSON simple uploads lack server-side client deadline clamping, a stalled simple upload using `ifGenerationMatch == 0` that commits as an orphan after a retry receives `412 Precondition Failed` and a concurrent delete occurs can create an unexpected object. Documentation MUST note that workloads sensitive to this race can set `WriteObjectOptions.resumableUploadThreshold = 0` so all uploads use resumable sessions (which preempt prior attempts).
4. **Local Source Errors and Cancellation:** `WriteObjectError.sourceError` (and underlying `WriteObjectSourceError`) and `CancellationError` MUST propagate directly without recycling the connection slot or consuming `_ResumeLoop` attempts.

---

## 7. Connection Recycling on Stall (`StorageHTTPClientHolder`)

### 7.1 `StorageHTTPClientHolder` and `ManagedHTTPClient`

Refactor `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/StorageHTTPClientHolder.swift` to support graceful connection slot replacement:

1. `ManagedHTTPClient` (internal `final class`) MUST own a single `AsyncHTTPClient.HTTPClient` configured with:
   - `redirectConfiguration: .disallow` (preserving existing security invariant for CSEK/API keys and HTTP `308 Resume Incomplete`), and
   - the default `.system` DNS resolver (`dnsResolver: .randomized` MUST NOT be enabled with `async-http-client` `1.36.0` / `swift-nio` `2.101.0` because `NIORandomizedDNSResolver` eagerly allocates `GetaddrinfoResolver` `EventLoopPromise`s that leak and fatal-error when connecting to IP-literal endpoints; swapping in a fresh `HTTPClient` still opens a new TCP socket / 5-tuple and performs a fresh `getaddrinfo` lookup).
2. `ManagedHTTPClient.deinit` MUST trigger `copy.shutdown()` asynchronously in a detached `Task` (matching existing behavior). To make refcount-to-zero shutdown deterministically testable without wall-clock `Task.sleep`, `ManagedHTTPClient` MUST support an injectable internal `onShutdown` completion callback (invoked synchronously in mock `deinit` and after `try? await client.shutdown()` completes on live `AsyncHTTPClient.HTTPClient` backends).
3. `StorageHTTPClientHolder` MUST store mutable state inside `Synchronization.Mutex<State>`:
   - `generation: UInt64` (starts at `0`)
   - `client: ManagedHTTPClient`
   - `lastRecycledAt: ContinuousClock.Instant?`
   plus an injectable `makeClient: @Sendable () -> any _HTTPClientProtocol` (or `ManagedHTTPClient`) factory, `recycleCooldown: Duration` (default `.seconds(5)`), and `clock` for deterministic testing.
4. `StorageHTTPClientHolder.execute(request:timeout:)` MUST snapshot `(generation, client)` under the lock, register `{ [weak self] in self?.recycleIfCurrent(generation: generation) }` on `StorageAttemptContext.current`, call `client.execute(request:timeout:)`, and wrap the returned `HTTPClientResponse.body` in `RetainingResponseBody` holding a strong reference to `client` until EOF, stream error, or `RetainingResponseBody` deallocation.
   - **Deterministic Reference Release:** `RetainingResponseBody` MUST drop its strong reference to `ManagedHTTPClient` deterministically via an explicit `ClientRetainer.release()` call on EOF or stream error (and via deallocation when dropped unread or cancelled mid-stream), rather than relying on ARC lifetime shortening.
   - **Sibling Stream Isolation Guarantee:** Because `ManagedHTTPClient.shutdown()` is only invoked in `ManagedHTTPClient.deinit`, healthy sibling HTTP/2 streams already executing on the old `ManagedHTTPClient` MUST continue draining to completion unimpeded while new requests after slot swap route to the fresh `ManagedHTTPClient`.

### 7.2 Generation-Tagged Cooldown Recycling and `@TaskLocal` Propagation

1. `recycleIfCurrent(generation: UInt64)` MUST acquire `Mutex<State>` and:
   - Return immediately if `state.generation != generation` (prevents N concurrent stalled streams on the same bad connection from spawning N new `HTTPClient` instances).
   - Return immediately if `state.lastRecycledAt != nil && now < state.lastRecycledAt! + recycleCooldown` (default `5` seconds, preventing TCP/TLS handshake storms during local network blackouts).
   - Otherwise, set `state.client = makeClient()`, `state.generation &+= 1`, and `state.lastRecycledAt = now`.
2. Define internal `@TaskLocal` `StorageAttemptContext.$current: AttemptConnectionReporter?` in `pkgs/swift-google-cloud-storage/Sources/GoogleCloudStorage/StorageAttemptContext.swift`:
   - `AttemptConnectionReporter` holds a `Mutex<[() -> Void]>` of recycle callbacks registered by `StorageHTTPClientHolder.execute`.
   - `StorageClient` binds `StorageAttemptContext.$current` around each attempt (both handshakes and data transfers), allowing stall reporting to flow transparently through `RoundRobinHTTPClient`, `P2CHTTPClient`, and single-slot `StorageHTTPClientHolder` without modifying `GoogleGax._HTTPClientProtocol` or `GoogleGax._HTTPClient`.

### 7.3 Normative Recycle Trigger Table

| Failure / Event | Recycle Slot? | Rationale |
| :--- | :--- | :--- |
| `TransferStalledError` (read or write stall) | **Yes** | Suspected sinkhole/degraded CFE or API FE on sticky TCP/HTTP2 connection |
| Handshake `HTTPClientError.deadlineExceeded` (global deadline not expired) | **Yes** | Stuck TCP/TLS/header path on pooled connection |
| Global `ResumePolicy` `remainingTime` expired | **No** | Caller budget elapsed; connection may be healthy |
| `CancellationError` (consumer task or `handle.cancel()`) | **No** | Application-initiated cancellation |
| HTTP 4xx / 5xx responses, `ServiceError`, checksum mismatch, `WriteObjectSourceError` | **No** | Connection is delivering framed HTTP responses or local I/O failed |

---

## 8. Error Contract and Observability (`E8`, `O1`–`O4`)

### 8.1 Error Mapping

| Scenario | Error Thrown to Caller | Resumable by `StorageResumePolicy`? |
| :--- | :--- | :--- |
| Read handshake `attemptTimeout` exhausted | `ReadObjectError.requestError(.io(HTTPClientError.deadlineExceeded))` (or `.exhausted(...)` if time-limited) | Yes (when idempotent) |
| Read mid-stream stall (`bytesReceived == 0` or `> 0`) exhausted | `ReadObjectError.resumeFailed(bytesReceived:, underlyingError: .io(TransferStalledError(...)))` | Yes (when idempotent) |
| Read global `withTimeLimit` expired pre-body | `ReadObjectError.requestError(.exhausted(.elapsedTime(...)))` | No (exhausted) |
| Read global `withTimeLimit` expired mid-body | `ReadObjectError.resumeFailed(bytesReceived:, underlyingError: .exhausted(.elapsedTime(...)))` | No (exhausted) |
| Write handshake `attemptTimeout` exhausted | `WriteObjectError.requestError(.io(HTTPClientError.deadlineExceeded))` (or `.exhausted(...)`) | Yes (for resumable & idempotent simple uploads) |
| Write data-transfer or commit stall exhausted | `WriteObjectError.requestError(.io(TransferStalledError(...)))` | Yes (for resumable & idempotent simple uploads) |
| Write global `withTimeLimit` expired | `WriteObjectError.requestError(.exhausted(.elapsedTime(...)))` | No (exhausted) |
| Task cancellation / `ReadObjectHandle.cancel()` | `CancellationError` | No (never wrapped in `.io`) |

### 8.2 Observability (`swift-log`)

When `StorageClientOptions.client.logger` is configured, `StorageClient` SHOULD emit `.debug` log events when:
- A read or write stall is detected (including `gcp.artifact.id = "google-cloud-storage"`, `gcp.client.service = "storage"`, transfer phase, `bytesTransferred`, `elapsed`, `minimumRateBytesPerSecond`, `stallTimeout`), and
- A `StorageHTTPClientHolder` slot is recycled (old generation, new generation, cooldown status).

Logs MUST NOT include payload data, encryption keys, or credentials (`AGENTS.md`, `O1`–`O4`).

---

## 9. Required Verification and Test Matrix (`T1`–`T7`, `Doc1`–`Doc7`)

Unit tests MUST inject a virtual `TestClock` and mock/factory HTTP clients so every timeout, stall, cooldown, and time-limit scenario runs deterministically in milliseconds without wall-clock `Task.sleep` flakiness. All unit test suites MUST use Swift Testing (`import Testing`, `@Suite struct`).

| Suite / Artifact | Required Test Cases & Coverage |
| :--- | :--- |
| **`StallDetectorTests`** | Parameterized (`@Test(arguments: ...)`): healthy fast transfer (no negative credit); zero-byte blackhole stalls at `T`; trickle sinkhole (1 B/10s) stalls at `T`; sustained slow rate (`0.9 * R`) stalls at `T` (not `10 * T`); oscillating bursts that stay behind schedule stall vs. bursts that recover to `lag == 0`; overflow clamping on large byte counts; `TransferStallTimeout.isEnabled == false` for `rate <= 0` or `timeout <= .zero`. |
| **`LimitedElapsedTimeResumePolicyTests`** | `withTimeLimit` bounds `_ResumeLoop` total elapsed time; `remainingTime` returns `min(local, inner)` and `.zero` after expiry; `onProgress` preserves `state.start`; composes with `StopOnConsecutiveErrors` and `LimitedTotalResumes`; `_ResumeLoop` throws immediately without calling `attempt` when `remainingTime <= .zero`. |
| **`ReadObjectTimeoutTests`** | `T1`: `ReadObjectOptions.attemptTimeout` & `stallTimeout` inheritance (`op -> clientOptions.readObject -> clientOptions.client / default`); handshake `attemptTimeout` triggers retry and recycles slot; mid-stream silence & trickle stall triggers `TransferStalledError`, discards stalled state, pins `generation`, and resumes from `bytesReceived`; slow consumer pausing between `next()` iterations does NOT trigger stall; `withTimeLimit` clamps step timeouts and attributes expiry to `.exhausted(.elapsedTime(...))` without recycling; task cancellation throws `CancellationError`; `NeverResume` surfaces `TransferStalledError`. |
| **`WriteObjectTimeoutTests`** | `T1`: `WriteObjectOptions.attemptTimeout` & `stallTimeout` inheritance; `startResumableSession` & `queryUploadStatus` honor `attemptTimeout`; streaming resumable upload (`chunkSize == nil`) > 60s virtual time succeeds without hitting `_HTTPClientRequest.defaultTimeout`; streaming stall triggers `TransferStalledError`, recycles slot, queries `bytes */*`, seeks, and resumes; chunked resumable upload persists `StallDetector` lag across consecutive chunks; slow `WriteObjectSource.read` does NOT trigger stall; post-final-byte wait honors 4 MiB drain ceiling (capped at 60s); non-idempotent simple upload fails immediately on stall while idempotent simple upload retries with same idempotency token; `withTimeLimit` clamps and attributes expiry cleanly. |
| **`ConnectionRecyclingTests`** | Concurrent stalls on the same generation trigger exactly 1 slot replacement; healthy sibling stream continues reading old `ManagedHTTPClient` to EOF before `deinit`; deterministic `ManagedHTTPClient.deinit` shutdown verification via `ClientRetainer` + `onShutdown` across sibling EOF, mid-stream error, mid-stream cancellation, unread body drop, and `P2CHTTPClient` nesting; live `ManagedHTTPClient` recycle test verifying real `AsyncHTTPClient.HTTPClient.shutdown()` completes cleanly on `deinit`; 5s cooldown suppresses rapid repeated recycles; `CancellationError`, global deadline expiry, and HTTP 4xx/5xx responses do NOT recycle slots. |
| **`Throughput Verification (StorageW1R3Benchmark)`** | Single-stream throughput gate: run back-to-back A/B single-worker large-object `StorageW1R3Benchmark` comparisons (`main` vs. feature branch with default `TransferStallTimeout` enabled) on the same host and bucket. Median (`p50`) single-stream throughput for streaming uploads, chunked uploads, and downloads MUST NOT drop by more than `5%` relative to `main`. Record the environment, command, and before/after results on issue `#1200` before closing. |
| **`Long-Running Soak & Leak Verification`** | Run an extended long-running storage workload (e.g., high-iteration `StorageW1R3Benchmark` / endurance soak run exercising uploads, downloads, and connection-slot recycling) while monitoring steady-state open sockets/file descriptors, memory (RSS), and active Swift tasks/threads. Steady-state resource usage MUST remain bounded with no socket, memory, or task leaks from missed `ManagedHTTPClient.deinit` shutdowns, response retainers, or watchdog tasks. Record the soak duration, configuration, and monitoring observations on issue `#1200` before closing. |
| **Downstream Mocking Test (`T2`)** | Plain `import GoogleCloudStorage` (no `@testable`) verifying `TransferStallTimeout`, `TransferStalledError`, `ReadObjectOptions`, `WriteObjectOptions`, and `ResumePolicy.withTimeLimit(_:)` can be constructed and returned from a mock and forwarding decorator. |
| **Documentation (`Doc1`–`Doc7`)** | Docstrings on all new public types, properties, and initializers; prominently document immediate fail-fast without retry on stall for non-idempotent simple uploads and advise callers to configure or disable `TransferStallTimeout` when the `10 MiB/s` / `120s` default does not match their environment (across docstrings, `ConfiguringTimeoutsAndResumption.md`, `Troubleshooting.md`, and snippets); `@Snippet` demonstrating GCE-tuned `TransferStallTimeout` and `withTimeLimit`; `GoogleCloudStorage.docc/Troubleshooting.md` updated with stall troubleshooting and `resumableUploadThreshold = 0` guidance for `ifGenerationMatch == 0`. |
