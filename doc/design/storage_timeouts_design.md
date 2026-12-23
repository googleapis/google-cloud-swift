# Progress-Based Timeouts for Cloud Storage in Swift

## Problem Statement

Applications uploading and downloading multi-gigabyte Cloud Storage objects need healthy transfers to run as long as necessary while still recovering quickly when a connection silently hangs or drops to a trickle. Previously, `StorageClient` fell back to a fixed 60-second header timeout (aborting healthy streaming uploads longer than 60s), ignored operation time limits, and applied no body timeout at all once download headers arrived.

### Non-Goals

- **Adaptive percentile tuning and speculative read hedging**: Automatically tuning timeouts from latency histograms or racing duplicate reads is out of scope.
- **Server-side commit deadline protocols**: Extending Cloud Storage wire protocols with client-supplied commit deadlines is out of scope.
- **Control-plane timeout changes**: Generated `StorageControlClient` RPCs already honor `attemptTimeout` and `RetryPolicy` time limits via `GoogleGax`.

## Solution Overview

We introduce a three-layer timeout model—handshake attempt timeouts, progress-based stall timeouts, and operation-wide time limits—along with sticky-connection recycling on stall. Every public API addition is optional and non-breaking, and `GoogleGax` remains strictly service-agnostic.

```mermaid
flowchart LR
    A["Start upload or download"] --> B["Handshake with attempt timeout"]
    B --> C["Transfer bytes under stall timeout"]
    C -- "Rate OK" --> D["Complete transfer"]
    C -- "Stalled" --> E["Recycle slot and resume"]
    E --> B
```

## Background

`AsyncHTTPClient` enforces its per-request `timeout` only until HTTP response headers arrive. For downloads, that leaves response body streaming unbounded; for streaming seekable uploads, response headers do not arrive until the entire body finishes committing, so a 60-second timeout kills healthy large uploads.

Additionally, each `StorageClient` pool slot holds a single HTTP/2 connection to `storage.googleapis.com`. Cancelling a stalled HTTP/2 stream sends `RST_STREAM` without closing the underlying TCP/TLS socket, so retrying on the same slot often routes back to the same degraded Cloud Storage frontend task.

Prior art in `google-cloud-cpp` (`TransferStallTimeoutOption` at `1 B/s` / `120s`), the Cloud SDK Scotty aggregate-lag stall detector (which prevents fast bursts from masking chronically slow transfers), and GCSFuse tail-latency studies (separating active network wait from local application pauses) inform this design.

## Key Design Decisions

For concise timeout precedence, stall edge-case, connection-recycling trigger, and error-mapping tables, see [storage_timeouts_spec.md](storage_timeouts_spec.md).

### Three-Layer Timeout Model

| Layer                    | Public Configuration                              | Default                                         | What It Bounds                                                                        |
| :----------------------- | :------------------------------------------------ | :---------------------------------------------- | :------------------------------------------------------------------------------------ |
| **Attempt timeout**      | `attemptTimeout: Duration?` on read/write options | Inherits `ClientOptions.attemptTimeout` (`15s`) | Handshakes: download headers, upload session init, status queries, empty finalization |
| **Stall timeout**        | `stallTimeout: TransferStallTimeout?`             | `10 MiB/s` over `120s` grace                    | Active payload streaming and post-final-byte commit waits                             |
| **Operation time limit** | `ResumePolicy.withTimeLimit(_:)`                  | Unbounded                                       | Total wall-clock time across all retries, backoffs, and resumes                       |

We default `TransferStallTimeout` to `10 MiB/s` over `120s` (higher than `google-cloud-cpp`'s `1 B/s`) because server-side Swift deployments benefit from faster degraded-path detection. Callers on constrained or edge links can lower the threshold or pass `TransferStallTimeout.disabled`, and API documentation highlights this default prominently. When an operation time limit is active, every step timeout is clamped to the remaining budget and expiry fails immediately without recycling or retrying.

### Continuous Aggregate-Lag Stall Detection

A simple idle timer is fooled by 1-byte trickles, whereas per-chunk rate checks trigger false aborts on normal jitter or wait far too long at low custom rates. Instead, we track continuous **aggregate lag** plus active stall duration:

```text
expected = bytes / R
lag      = max(0, lag + elapsed - expected)
```

- `lag` clamps at zero so fast bursts never build unbounded negative credit.
- Whenever `lag > 0`, active stall duration advances by active network wait time and resets when `lag` returns to zero. Reaching grace duration `T` raises `TransferStalledError`.
- Tracking active stall duration separately ensures both zero-byte hangs (even at `1 B/s`) and steady sub-threshold trickles (e.g., `9 MiB/s` against a `10 MiB/s` floor) abort on time in `T` seconds.
- **Active network time only**: Application time spent consuming downloaded chunks or reading from a slow local `WriteObjectSource` never counts toward stall time.

### Download & Upload Execution Semantics

- **Downloads**: Initial and resumed `GET` handshakes use `attemptTimeout`. Body reads are demand-driven (no speculative read-ahead, preserving HTTP/2 backpressure), racing each pull against the remaining stall budget. On stall, the client discards partial stall state, recycles the connection slot, and resumes from the last yielded offset with object `generation` pinned. Consumer pauses and caller task cancellations never trigger stalls or connection recycling.
- **Uploads**: Control requests (session start, status query, empty finalize) use `attemptTimeout`. Data-carrying uploads drop the 60-second ceiling and slice outgoing payload into bounded sub-chunks while stall detection is enabled so large chunks report socket-writability progress. For chunked resumable uploads, stall lag persists across consecutive chunks on the same session and resets on error recovery. Once the final byte is handed to the socket, the watchdog enters a response-wait phase that adds a bounded kernel TCP send-buffer drain allowance on top of remaining grace so slower links don't falsely stall while buffered final bytes flush to the wire.

### Recycling Sticky Connections

When a stall or handshake timeout fires, the affected pool slot swaps in a fresh `HTTPClient` (new TCP/TLS connection and DNS lookup) while letting healthy sibling HTTP/2 streams drain on the previous client until their response bodies close and `deinit` shuts it down cleanly.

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

Each slot tags its active client with a monotonic generation and enforces a short per-slot cooldown (5s) so concurrent stalls or transient local network blips cannot trigger a connection-creation storm. Task cancellations, global operation time limits, and normal HTTP error responses never recycle slots.

### Retries & Simple-Upload Safety

- Stall errors and handshake timeouts are classified as transient and resumable on idempotent operations; exhausted resume budgets surface the underlying `TransferStalledError` with diagnostic rate/grace/progress details.
- **Simple multipart uploads** preserve strict idempotency: unconditioned simple uploads (without `ifGenerationMatch` or `idempotent = true`) fail immediately on stall without retrying so they are never silently duplicated. Idempotent simple uploads retry with the same idempotency token. Callers sensitive to the small `ifGenerationMatch == 0` orphaned-write race can set `resumableUploadThreshold = 0` so resumable status queries preempt prior attempts cleanly.

## Illustrative Usage

```swift
let storageOptions = StorageClientOptions().with {
  $0.client.attemptTimeout = .seconds(10)
  $0.readObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 20 * 1024 * 1024,
    timeout: .seconds(5)
  )
  $0.readObject.resumePolicy = StorageResumePolicy<ReadObjectDetails>
    .defaultPolicy
    .withTimeLimit(.seconds(300))
}
let client = try StorageClient(storageOptions)
```

## Alternatives Considered

| Option                                         | Pros                            | Cons                                                                            | Verdict                                                |
| :--------------------------------------------- | :------------------------------ | :------------------------------------------------------------------------------ | :----------------------------------------------------- |
| **Fixed per-request deadline**                 | Simple to implement             | Breaks large uploads or forces multi-hour deadlines that never catch stalls     | Rejected                                               |
| **Adaptive `DynamicDelay`**                    | Auto-tunes without rate knobs   | Adds histogram state and unpredictable timeouts across varied workloads         | Deferred (can layer onto `TransferStallTimeout` later) |
| **`AsyncHTTPClient` `Timeout.read` / `write`** | Zero custom watchdog code       | Pure idle timer fooled by 1-byte trickles; couples write timeout to pool config | Rejected                                               |
| **Immediate `HTTPClient.shutdown()` on stall** | Drops bad TCP socket right away | Fails healthy sibling HTTP/2 streams sharing the same connection                | Rejected in favor of reference-counted slot swap       |
