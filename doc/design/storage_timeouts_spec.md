# Cloud Storage Progress-Based Timeouts Behavioral Cases

This document records the observable timeout precedence rules, stall-detection edge cases, connection-recycling triggers, and error-mapping contract for `GoogleCloudStorage`. For high-level architecture, diagrams, rationale, and alternatives considered, see [storage_timeouts_design.md](storage_timeouts_design.md).

## 1. Timeout Precedence & Request-Type Matrix

Every request phase resolves its timeout as follows and clamps any active step timeout to `min(stepTimeout, remainingTime)` when `ResumePolicy.withTimeLimit(_:)` is configured:

| Operation & Request Phase                                           | Timeout Mechanism                                | Precedence Chain                                                                                         |
| :------------------------------------------------------------------ | :----------------------------------------------- | :------------------------------------------------------------------------------------------------------- |
| Upload session start (`POST ?uploadType=resumable`)                 | Handshake `attemptTimeout`                       | Request `attemptTimeout` → client `writeObject.attemptTimeout` → `client.attemptTimeout` (`15s` default) |
| Upload status query (`bytes */*`) & empty finalization chunk        | Handshake `attemptTimeout`                       | Same as above                                                                                            |
| Download initial & resumed `GET` (response headers / TTFB)          | Handshake `attemptTimeout`                       | Request `attemptTimeout` → client `readObject.attemptTimeout` → `client.attemptTimeout` (`15s` default)  |
| Download streaming body                                             | Progress `stallTimeout`                          | Request `stallTimeout` → client `readObject.stallTimeout` → default (`10 MiB/s`, `120s`)                 |
| Streaming & chunked resumable upload `PUT`, simple multipart `POST` | Progress `stallTimeout` (+ post-final-byte wait) | Request `stallTimeout` → client `writeObject.stallTimeout` → default (`10 MiB/s`, `120s`)                |

Additional precedence rules:

- **No 60-second upload ceiling**: Data-carrying uploads never fall back to a 60-second default request timeout; when unbounded, an explicit long ceiling is passed rather than an overflowing `Int64.max` deadline.
- **Handshake fallback when `attemptTimeout == nil`**: Falls back to `stallTimeout.timeout` when stall detection is enabled, or unbounded otherwise (still clamped to operation `remainingTime`).
- **Operation time-limit attribution**: If `remainingTime <= 0` before an attempt starts or when a timeout fires, the operation fails immediately with elapsed-time exhaustion (`RequestError.exhausted(.elapsedTime(...))`), never as `TransferStalledError`, without recycling or retrying.

## 2. Stall Detection Cases

| Case                                                                         | Expected Behavior                                                                                                                                               |
| :--------------------------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Fast burst (`elapsed < bytes / R`)                                           | Aggregate lag clamps at `0` (fast bursts never build negative credit for later stalls)                                                                          |
| Zero-byte hang at any rate (including `1 B/s`)                               | Aborts in grace duration `T`                                                                                                                                    |
| Steady sub-threshold transfer (e.g., `9 MiB/s` vs. `10 MiB/s`)               | Aborts in `T` because active stall duration advances continuously while aggregate lag `> 0`                                                                     |
| Oscillating slow/fast transfer                                               | Recovers only once aggregate lag drains back to `0`; otherwise active stall duration continues advancing                                                        |
| Consumer pause between download chunks                                       | Excluded from active network wait time (never triggers stall); body pulls stay strictly demand-driven with no read-ahead                                        |
| Slow local `WriteObjectSource` read or seek                                  | Excluded from active network wait time (never triggers stall)                                                                                                   |
| Download EOF or final chunk completing known object size                     | Treated as healthy; completed downloads never fail with a stall error                                                                                           |
| Zero-byte download (`0`-byte object or zero-length range)                    | Enforces handshake `attemptTimeout`, then returns EOF immediately without stall monitoring                                                                      |
| Chunked resumable upload                                                     | Aggregate lag persists across consecutive successful chunks on the same session and resets on resume after an error                                             |
| Post-final-byte upload commit wait                                           | Adds bounded kernel TCP send-buffer drain allowance (`min(bodyBytes, 4 MiB) / R`, capped at `60s`) on top of remaining stall grace (clamped to `remainingTime`) |
| `stallTimeout` disabled (`minimumRateBytesPerSecond <= 0` or `timeout <= 0`) | Stall monitoring and upload sub-chunk slicing are bypassed                                                                                                      |
| Download stall mid-stream                                                    | Discarded stalled chunk does not advance `bytesReceived` or checksum state; resumes from last yielded offset with `generation` pinned                           |

## 3. Connection Recycling Cases

| Failure / Event                                                          | Recycle Slot? | Rationale                                            |
| :----------------------------------------------------------------------- | :------------ | :--------------------------------------------------- |
| `TransferStalledError` (read or write stall)                             | **Yes**       | Suspected degraded frontend or sticky TCP/HTTP2 path |
| Handshake timeout (`deadlineExceeded`, operation time limit not expired) | **Yes**       | Stuck TCP/TLS/header path on pooled connection       |
| Operation `withTimeLimit` expiry                                         | **No**        | Caller budget elapsed; connection may be healthy     |
| `CancellationError` (task cancellation or `handle.cancel()`)             | **No**        | Application-initiated cancellation                   |
| HTTP 4xx/5xx, service error, checksum mismatch, local source error       | **No**        | Connection is framing responses or failure is local  |

Recycling invariants:

- **Deduplication & cooldown**: Concurrent stalls on the same connection generation trigger at most one replacement, and a `5s` per-slot cooldown prevents replacement storms during local network blackouts.
- **Sibling stream isolation**: Replacing a slot opens a fresh connection for subsequent attempts while healthy sibling HTTP/2 streams continue draining on the prior connection until their response bodies finish (or are dropped/cancelled), at which point the old client shuts down cleanly.
- **Redirect policy preserved**: Recycled clients keep HTTP 3xx redirect following disabled.

## 4. Error Contract & Simple-Upload Safety Cases

| Scenario                                           | Caller-Visible Error                                                                       | Resumable?                                 |
| :------------------------------------------------- | :----------------------------------------------------------------------------------------- | :----------------------------------------- |
| Read handshake timeout exhausted                   | `ReadObjectError.requestError(.io(deadlineExceeded))`                                      | Yes (when idempotent)                      |
| Read mid-stream stall exhausted                    | `ReadObjectError.resumeFailed(bytesReceived:, underlyingError: .io(TransferStalledError))` | Yes (when idempotent)                      |
| Read `withTimeLimit` expired (pre-body / mid-body) | `ReadObjectError.requestError` / `.resumeFailed` wrapping `.exhausted(.elapsedTime)`       | No                                         |
| Write handshake timeout or stall exhausted         | `WriteObjectError.requestError(.io(...))`                                                  | Resumable & idempotent simple uploads only |
| Write `withTimeLimit` expired                      | `WriteObjectError.requestError(.exhausted(.elapsedTime))`                                  | No                                         |
| Local source read/seek failure                     | `WriteObjectError.sourceError`                                                             | No (does not recycle)                      |
| Task cancellation / `handle.cancel()`              | `CancellationError` (never wrapped in `.io`)                                               | No (does not recycle)                      |

Simple-upload safety & observability invariants:

- **Non-idempotent simple uploads** (under `resumableUploadThreshold` without `ifGenerationMatch` or `idempotent = true`) fail immediately on stall without retrying to avoid silent duplicate writes.
- **Idempotent simple uploads** retry with the same `x-goog-gcs-idempotency-token`. Workloads sensitive to the rare `ifGenerationMatch == 0` orphaned-write race after a concurrent delete can set `resumableUploadThreshold = 0`.
- **Observability**: Stall detection and connection recycling emit `.debug` logs using standard Cloud Storage logging metadata keys, never logging payload data, encryption keys, or credentials.
