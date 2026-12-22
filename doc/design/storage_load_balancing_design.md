# Google Cloud Storage HTTP Connection Pool & Load Balancing Design

**Issue:** [#651](https://github.com/googleapis/google-cloud-swift/issues/651)
**Package:** `GoogleCloudStorage`

## 1. Problem Statement

`StorageClient` executes JSON/REST data-plane requests through `AsyncHTTPClient`, which maintains **at most one active HTTP/2 TCP+TLS connection per remote host** per `HTTPClient` instance. Under high concurrency or large transfers on high-bandwidth Compute Engine VMs (25–100+ Gbps), a single HTTP/2 connection encounters three bottlenecks:

1. **Stream concurrency cap**: Servers typically advertise `SETTINGS_MAX_CONCURRENT_STREAMS` around 100; additional concurrent transfers queue waiting for a stream ID.
1. **Per-connection flow control**: A single TCP socket and HTTP/2 flow-control window serialize packet-loss recovery and cap throughput.
1. **Single-event-loop affinity**: All TLS encryption, frame parsing, and buffer copies for one HTTP/2 connection run on a single NIO `EventLoop` thread, saturating one CPU core.

## 2. Architecture Overview

Rather than forcing applications to juggle multiple `StorageClient` instances—which would duplicate OAuth2 token caches, credentials, and retry policies—`GoogleCloudStorage` pools multiple HTTP connections behind a single shared transport layer:

```text
StorageClient
  └─ Shared GAX HTTP client (single Credentials / TokenCache, endpoint, headers, logger)
       └─ Pooled HTTP transport (Round-Robin or P2C when poolSize > 1; single slot when poolSize == 1)
            └─ N independent HTTPClient slots (sharing the default EventLoopGroup, redirects disabled)
```

### Key Design Decisions

- **Shared auth and endpoint validation**: `StorageClient` resolves credentials and validates the target endpoint once before creating pool slots, so all slots share one token cache and invalid endpoints fail fast without allocating connections.
- **Shared `EventLoopGroup`, independent HTTP/2 pools**: Each slot owns an independent `AsyncHTTPClient.HTTPClient` (opening its own HTTP/2 connection with HTTP 3xx redirects disabled) while reusing the shared `defaultEventLoopGroup` so thread count stays bounded.
- **Logarithmic default pool sizing**: By default, pool size scales logarithmically with host CPU core count (`max(1, floor(log2(coreCount)))`), avoiding connection explosions on large machines while scaling beyond a single socket on multi-core hosts. Callers can override this via `StorageClientOptions.connectionPoolSize`.
- **Public strategy selection**: Because load-balancing algorithms trade off median vs. tail latency differently across workloads, `StorageClientOptions` exposes `loadBalancer` (`StorageLoadBalancer`) without leaking `AsyncHTTPClient` types.

## 3. Load Balancing Strategies

When the resolved pool size is `1`, the balancer wrapper is bypassed. For larger pools, two strategies are supported:

### Round-Robin (Default)

Dispatches requests across slots sequentially using a lock-free atomic counter.

- **Strengths**: Zero lock contention, zero per-response wrapper overhead, and uniform distribution for homogeneous workloads.
- **Weaknesses**: Blind to in-flight load; under mixed object sizes or heterogeneous transfers, long-lived transfers can pile onto the same slot and increase tail latency.

### Power of Two Random Choices (P2C)

Inspired by `tower::balance::p2c`, P2C samples two distinct slots at random and picks the one with fewer **active in-flight requests (`PendingRequests`)**:

- **Why `PendingRequests` over latency EWMA**: Active concurrency directly avoids piling onto connections busy with slow or stalled streams without tuning decay windows or mis-measuring header-vs-body latency.
- **Full response-body lifetime tracking**: Because HTTP `execute` returns as soon as response headers arrive, each slot's in-flight count stays incremented until the response body stream finishes, errors, or is cancelled/dropped—ensuring multi-megabyte streaming downloads are accurately accounted for without leaking counts.

## 4. Benchmarking & Default Selection

Interleaved A/B benchmarks on Compute Engine VMs (`StorageW1R3`, sharing credentials and pool size within the same process to avoid time-of-day or topology bias) showed:

- **`.p2c`** improves median upload latency and tail latency (`p95`/`p99`) for both uploads and downloads.
- **`.roundRobin`** achieves slightly better median download latency due to zero per-response tracking overhead.

Both strategies are therefore retained in `StorageLoadBalancer`, with `.roundRobin` as the default and `.p2c` selectable via `StorageClientOptions`.
