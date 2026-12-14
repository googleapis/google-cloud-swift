# Progress-Based Timeouts for Cloud Storage in Swift

## Problem Statement

Customers using `google-cloud-swift` need to upload and download multi-gigabyte objects reliably across networks of varying speeds, while still recovering quickly when a connection silently hangs or drops to a trickle. Today the Cloud Storage client ignores configured attempt timeouts and operation time limits on object transfers, falls back to a fixed 60-second header timeout that aborts healthy streaming uploads, and leaves download streams with no timeout at all. We need a progress-based timeout design that lets healthy transfers run as long as needed, detects stalled connections quickly, and gives callers control over handshake, stall, and total operation bounds.

### Non-Goals

- **Adaptive percentile tuning and speculative read hedging:** Automatically adjusting timeouts from observed latency histograms, or racing duplicate reads in parallel, is out of scope for this design.
- **Server-side commit deadline protocols:** Extending Cloud Storage HTTP or gRPC wire protocols with server-gossiped clocks or client-supplied commit deadlines is out of scope.
- **Control-plane timeout changes:** Generated `StorageControlClient` RPCs already honor `ClientOptions.attemptTimeout`, `RequestOptions.attemptTimeout`, and `RetryPolicy.remainingTime` through `GoogleGax`.

## Solution Overview

We are adding progress-based stall timeouts, handshake attempt timeouts, operation-wide time limits, and sticky-connection recycling to the Cloud Storage library, along with a small internal hook in the core runtime so the existing time-limit policy also works for resumable transfers. Every addition to the public API is optional and non-breaking.

Under this design, a transfer uses three distinct time bounds instead of one fixed request deadline. First, a short **attempt timeout** bounds metadata handshakes such as opening a download or starting a resumable upload session. Once payload bytes start moving, a **stall timeout** replaces the fixed deadline and monitors sustained throughput, firing only when active network transfer stays below a configured byte rate for longer than a grace period. An optional **operation time limit** caps the entire transfer across all retries and resumes.

When a transfer attempt stalls or a handshake times out, we mark the active connection slot for recycling, cancel the stuck attempt, and hand the failure to the resume loop. The resume loop swaps in a fresh HTTP connection for the next attempt while letting healthy sibling streams finish on the old connection, then resumes from the last acknowledged byte offset.

```mermaid
flowchart LR
    A["Start upload or download"] --> B["Handshake with attempt timeout"]
    B --> C["Transfer bytes under stall timeout"]
    C -- "Rate OK" --> D["Complete transfer"]
    C -- "Stalled" --> E["Recycle slot and resume"]
    E --> B
```

## Background

In `google-cloud-swift`, `StorageClient` implements object uploads (`writeObject`) and downloads (`readObject`) on top of the Cloud Storage JSON/REST v1 API, while generated control-plane clients (`StorageControlClient`) use gRPC. Both `writeObject` and `readObject` wrap retries and offset resumption in an internal resume loop driven by `ResumePolicy` and `BackoffPolicy`. Because `StorageClient` previously omitted the `timeout` parameter when executing HTTP requests, `GoogleGax` defaulted every request to 60 seconds, and `StorageClient` ignored the remaining time reported by `ResumePolicy`.

The underlying transport, `AsyncHTTPClient`, applies its per-request `timeout` only until the server sends HTTP response headers. For downloads, once headers arrive within 60 seconds, `AsyncHTTPClient` removes the request deadline and places no time limit on reading the response body stream. For streaming seekable uploads, by contrast, `AsyncHTTPClient` does not emit response headers until the client finishes sending the entire object body and the server commits it, so any streaming upload taking longer than 60 seconds hits `deadlineExceeded` even when moving at full link speed.

Connection pooling adds a second challenge. By default, `StorageClient` maintains one `AsyncHTTPClient` instance per pool slot, and each instance holds a single HTTP/2 connection to `storage.googleapis.com`. Cancelling a stalled HTTP/2 stream sends `RST_STREAM` and leaves the underlying TCP and TLS connection open in the pool, so a subsequent retry on the same slot often routes back to the same degraded Cloud Storage frontend task.

Other Cloud Storage clients inform our design choices. In `google-cloud-cpp`, `TransferStallTimeoutOption` and `DownloadStallTimeoutOption` default conservatively to 1 byte per second over 120 seconds, protecting users on slow networks while catching hung connections. For Cloud SDK resumable uploads, the Cloud SDK Scotty stall-control design solves the classic `libcurl` oscillation pitfall by accumulating positive lag across chunks so a single fast burst does not hide a chronically slow stream. Meanwhile, Cloud Storage SDK stall-detection and GCSFuse tail-read latency studies highlight why measuring active network wait separately from application pauses prevents false stall aborts and document when simple non-resumable writes can safely retry after sending their final byte.

## Detailed Design

We organize the design in the order a request moves through `StorageClient`, introducing each mechanism before explaining how uploads, downloads, and connection recycling use it. The exhaustive Swift signatures, state transitions, and test matrix live in the accompanying specification at `doc/design/storage_timeouts_spec.md`.

### Three-Layer Timeout Model

A single timeout value cannot serve both a 1 KB metadata query and a 50 GB upload. We separate timeout configuration into three layers on `ReadObjectOptions` and `WriteObjectOptions`:

| Layer | Public Configuration | Default Behavior | What It Bounds |
| :--- | :--- | :--- | :--- |
| **Attempt timeout** | `attemptTimeout: Duration?` | Inherits `ClientOptions.attemptTimeout` (`15s`) | Metadata handshakes, upload session init, status queries, initial download headers |
| **Stall timeout** | `stallTimeout: TransferStallTimeout?` | `10 MiB/s` sustained over `120s` grace | Active payload streaming and post-final-byte commit waits |
| **Operation time limit** | `resumePolicy` with `.withTimeLimit(_:)` | Unbounded unless configured | Total wall-clock time across all retries, backoffs, and resumes |

We enable `TransferStallTimeout` by default at `10 MiB/s` (`10 * 1024 * 1024` bytes per second) over a `120`-second grace period. This deviates from `google-cloud-cpp`'s `1` byte per second precedent because we target server-side environments where Swift is deployed, and a higher default rate detects degraded paths much sooner. Callers on constrained networks or low-throughput links can lower the threshold through `StorageClientOptions` or per-request options, or pass `TransferStallTimeout.disabled` to opt out. Because this `10 MiB/s` default may surprise callers on slower, edge, or heavily multiplexed links, our user guides and API docstrings will highlight the default prominently and recommend tuning `stallTimeout` appropriately for each workload.

Each layer respects the operation time limit when `ResumePolicy.withTimeLimit(_:)` is active. Before starting any attempt or read step, the client clamps the step timeout to the policy's remaining time. If the operation time limit runs out before a step completes, the client stops immediately with an elapsed-time exhaustion error instead of treating the expiry as a stall or retrying.

### Continuous Aggregate-Lag Stall Detection

A naive idle timer resets whenever a single byte arrives, so a broken path trickling one packet every few seconds never times out. Conversely, requiring every short read or chunk to hit a rate threshold without smoothing triggers false aborts on normal network jitter, and setting a coarse chunk-level timeout at a low rate such as `1 B/s` would wait days for an 8 MiB chunk. We solve all three issues with a continuous **aggregate-lag** state machine inspired by the Cloud SDK Scotty stall-control algorithm.

For each active network I/O step that transfers `bytes` in `elapsed` time against minimum rate `R` and grace duration `T`, we compute the step lag relative to the expected transfer time:

```text
expected = bytes / R
step_lag = elapsed - expected
lag      = max(0, lag + step_lag)
```

Aggregate `lag` represents how far behind schedule the transfer has fallen, clamped at zero so fast bursts never build unbounded negative credit for future stalls. When `lag` is zero, the transfer is healthy and `activeStallElapsed` resets to zero. When `lag` becomes positive, we enter the stall window and advance `activeStallElapsed` by the active network time spent while lagging. Once `activeStallElapsed` reaches `T`, the detector declares a stall and raises `TransferStalledError`.

Tracking `activeStallElapsed` separately from `lag` solves two edge cases. First, if a network drops to zero bytes, `activeStallElapsed` reaches `T` in exactly `T` seconds even when a caller configures `R` as low as `1 B/s`. Second, if a transfer runs steadily at `9 MiB/s` against a `10 MiB/s` minimum, `lag` grows at only `0.1` seconds per second, yet `activeStallElapsed` reaches `T` on time because the connection remained behind schedule throughout the grace window.

Crucially, we measure `elapsed` only while waiting on the network. Time the application spends processing a downloaded chunk or generating upload bytes from a slow local `WriteObjectSource` never feeds the stall detector.

### Monitoring Downloads

In `readObject`, the initial and resumed `GET` requests pass the handshake `attemptTimeout` into `HTTPClientRequest.execute(timeout:)`, bounding DNS, TLS, and time to first response header. Once headers arrive, we take control of body reads with a demand-driven stream reader that pulls one buffer at a time from `AsyncHTTPClient` without speculative read-ahead, preserving HTTP/2 backpressure.

Around each pull from the network stream, we race the read against the remaining stall budget (`T - activeStallElapsed`, clamped to the operation time limit). When a chunk arrives, we update the stall detector with the chunk byte count and wait time, then verify object checksums and advance the delivered byte offset. If the wait times out or the detector flags a stall while bytes still remain, we cancel the stream immediately, discard the partial stall state, recycle the connection slot, and resume from the last yielded byte offset with the object generation pinned.

If the consumer pauses between iterations of `download.body`, no read is in flight and no stall timer runs. Similarly, if the caller cancels the enclosing Swift `Task` or calls `cancel()`, cancellation propagates immediately without triggering connection recycling or resume retries.

### Monitoring Uploads and Commit Waits

In `writeObject`, we remove all parameterless 60-second `execute()` calls and split operations by role. Control requests (`startResumableSession`, `queryUploadStatus`, and empty finalization requests) use the handshake `attemptTimeout`, clamped to any operation time limit.

Data-carrying uploads (simple multipart uploads, chunked resumable uploads, and single-PUT streaming resumable uploads) pass a long ceiling to `AsyncHTTPClient` and run under a concurrent stall watchdog. To prevent large 8 MiB chunks or streaming uploads from looking idle while `AsyncHTTPClient` writes them out, we wrap the upload body in a zero-copy slicer (`ByteBuffer.getSlice`) that yields at most `256 KiB` per step as an initial internal ceiling. When `stallTimeout` is disabled, slicing is unnecessary, and the internal slice ceiling may be tuned upward if needed so slicing never reduces throughput. Each time `AsyncHTTPClient` demands the next slice, the wrapper records the time spent waiting on socket writability since the previous slice and resets any local-source read pause flag while reading from `WriteObjectSource`. We will benchmark both upload slicing and active-network-time tracking against `main` using `StorageW1R3Benchmark`, requiring that median (`p50`) single-stream throughput for streaming uploads, chunked uploads, and downloads does not drop by more than `5%` under back-to-back A/B runs.

For chunked resumable uploads, the stall detector persists across consecutive successful chunks on the same session so oscillating small chunks cannot hide a degraded path, and resets whenever an error forces a resume on a new connection. Once an upload request finishes yielding its final byte, the client can no longer observe wire progress because the OS kernel TCP send buffer (`tcp_wmem`, typically up to `4 MiB` on Linux/GCE) may accept the final bytes almost immediately before the NIC finishes transmitting them on the wire. We therefore switch the watchdog to a **response wait phase** that adds an explicit kernel-buffer drain allowance (up to `4 MiB` at the configured rate, capped at 60 seconds for low custom rates) on top of the remaining stall grace before expecting the server's `200`, `201`, or `308` response; without that drain allowance, a healthy slower link using a short grace period could falsely trigger a stall while waiting for buffered final bytes to leave the socket.

### Recycling Sticky Connections

When a stall or handshake timeout triggers, retrying on the same pooled HTTP/2 connection often fails again against the same unhealthy Cloud Storage frontend. Each pool slot wraps a managed `AsyncHTTPClient` instance tagged with a monotonic generation counter. When a stall happens, the active attempt reports the stall through a task-local reporter attached to the slot generation that ran the request.

```mermaid
sequenceDiagram
    autonumber
    participant S1 as Stream 1 (Stalled)
    participant S2 as Stream 2 (Healthy)
    participant Slot as Connection Slot (Gen 1 to Gen 2)
    participant Old as Old HTTPClient (Gen 1)
    participant New as Fresh HTTPClient (Gen 2)

    S1->>Old: Stalls past grace T
    S2->>Old: Reads normally
    S1->>Slot: Report stall (Gen 1)
    Slot->>Slot: Swap to Gen 2
    S1->>Slot: Resume attempt
    Slot->>New: Open fresh connection
    S2->>Old: Finish EOF, drop ref
    Old-->>Old: Shutdown in deinit
```

Replacing the slot swaps in a new `HTTPClient` (opening a fresh TCP connection and DNS lookup) while leaving the old `HTTPClient` alive through reference counting on active response bodies. Healthy sibling streams keep draining on the old client until their last response body closes, at which point `deinit` shuts it down cleanly. Checking the generation tag and enforcing a 5-second per-slot cooldown prevents a burst of concurrent stalls or a local network drop from triggering a connection-creation storm. Task cancellations, global operation time limits, and normal HTTP error responses never recycle slots. Because missed `deinit` shutdowns or retained streams would manifest as resource leaks, we will also validate the full implementation with a long-running soak run monitoring open sockets/file descriptors, memory, and active tasks/threads in addition to deterministic unit tests.

### Retries, Errors, and Simple-Upload Safety

`StorageResumePolicy` treats `TransferStalledError` and handshake `HTTPClientError.deadlineExceeded` errors wrapped in `RequestError.io` as transient and resumable on idempotent operations. When consecutive errors or total resumes run out, downloads throw `ReadObjectError.resumeFailed` (or `ReadObjectError.requestError` before headers) and uploads throw `WriteObjectError.requestError`, carrying the `TransferStalledError` with diagnostic rate, grace, byte count, and elapsed values.

For simple multipart uploads (under `resumableUploadThreshold`, 8 MiB by default), we keep the existing idempotency contract. Uploads without an `ifGenerationMatch` precondition and without `WriteObjectOptions.idempotent = true` fail immediately on stall detection without retrying so we never silently duplicate an unconditioned upload. Idempotent simple uploads retry with the same `x-goog-gcs-idempotency-token`. Callers using `ifGenerationMatch == 0` with an aggressive short stall timeout on simple uploads face a small race window: if an orphaned simple upload commits after a retry observes `412 Precondition Failed` and a concurrent delete occurs, the orphaned write could succeed later. Applications sensitive to that race can set `resumableUploadThreshold` to `0`, since resumable upload queries preempt prior attempts cleanly. User guides and API docstrings must prominently document both behaviors: non-idempotent simple uploads fail immediately on a stall without retrying, and callers should configure `stallTimeout` appropriately for their environment (or enable idempotency via `ifGenerationMatch`, `idempotent = true`, or `resumableUploadThreshold = 0`) because the server-oriented default stall detection may not match every use case.

### Formal Specification

The complete normative specification is committed in the repository at `doc/design/storage_timeouts_spec.md`. It defines exact Swift 6 type signatures, internal runtime hooks, timeout precedence tables, stall-detector arithmetic invariants, error mapping, and the deterministic test matrix.

## Worked Examples

### Configuring Separate GCE Rates and a Total Time Limit

A Compute Engine service needing faster stall recovery can tighten the grace period to five seconds, raise the read threshold to `20 MiB/s`, and cap total operation time at five minutes:

```swift
let storageOptions = StorageClientOptions().with {
  $0.client.attemptTimeout = .seconds(10)
  $0.readObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 20 * 1024 * 1024,  // 20 MiB/s
    timeout: .seconds(5)
  )
  $0.readObject.resumePolicy = StorageResumePolicy<ReadObjectDetails>
    .defaultPolicy
    .withTimeLimit(.minutes(5))
  $0.writeObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 10 * 1024 * 1024,  // 10 MiB/s
    timeout: .seconds(5)
  )
}
let client = try StorageClient(storageOptions)
```

### Oscillating Transfer Trace (`R = 10 MiB/s`, `T = 5s`)

The table below shows how the stall detector tracks an oscillating upload using `10 MiB` chunks:

| Step | Network Result | `step_lag` | Aggregate `lag` | `activeStallElapsed` | Outcome |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **1** | 10 MiB in `0.5s` (`20 MiB/s`) | `-0.5s` | `0.0s` | `0.0s` | Healthy (`lag` stays `0`, no negative credit) |
| **2** | 10 MiB in `3.0s` (`3.3 MiB/s`) | `+2.0s` | `2.0s` | `2.0s` | Enters stall window; `3.0s` grace left |
| **3** | 10 MiB in `0.8s` (`12.5 MiB/s`) | `-0.2s` | `1.8s` | `2.8s` | Still behind schedule (`lag > 0`); clock keeps ticking |
| **4** | 10 MiB in `2.5s` (`4.0 MiB/s`) | `+1.5s` | `3.3s` | `5.3s` | `5.3s >= 5.0s` → aborts with `TransferStalledError` |
| **4 (alt)** | 10 MiB in `0.1s` (`100 MiB/s`) | `-0.9s` | `0.9s` | `2.9s` | Partial recovery (`lag` drops to `0.9s`; needs another fast burst to clear to `0.0s`) |

## Alternatives Considered

| Option | Pros | Cons | Verdict |
| :--- | :--- | :--- | :--- |
| **Fixed per-request deadline** | Simple to implement | Breaks large uploads or forces multi-hour deadlines that never catch stalls | Rejected |
| **Adaptive `DynamicDelay`** | Auto-tunes without rate knobs | Adds histogram state and unpredictable timeouts across varied workloads | Deferred (can be layered onto `TransferStallTimeout` later) |
| **`AsyncHTTPClient` `Timeout.read` / `write`** | Zero custom watchdog code | Pure idle timer fooled by 1-byte trickles; couples write timeout to client pool config | Rejected |
| **Immediate `HTTPClient.shutdown()` on stall** | Drops bad TCP socket right away | Fails healthy sibling HTTP/2 streams sharing the same connection | Rejected in favor of reference-counted slot swap |
