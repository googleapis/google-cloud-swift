# Configuring Timeouts and Resumption

Understand how handshake, progress-based stall, and total elapsed-time timeouts interact on ``StorageClient`` uploads and downloads, and configure them for your network environment.

## Overview

``StorageClient`` separates Cloud Storage data-plane timeouts into three complementary layers so that multi-gigabyte transfers can finish reliably while hung sockets are recycled promptly:

| Layer | Option | Default | Scope | On Expiration |
| :--- | :--- | :--- | :--- | :--- |
| **Handshake / Control** | `attemptTimeout` | `15` seconds (`ClientOptions`) | Initial/resumed `GET` headers; resumable session init, status query, and zero-byte finalization | Retried if idempotent; counts as stall/timeout |
| **Progress Stall** | ``TransferStallTimeout`` (`stallTimeout`) | `10 MiB/s` over `120` seconds | Active streaming network I/O on downloads and data-carrying uploads | Recycles connection slot; resumes if idempotent |
| **Wall-Clock Limit** | ``ResumePolicy/withTimeLimit(_:)`` | Unbounded | Total elapsed time across all attempts and backoff delays | Stops immediately with `elapsedTime`; no recycle |

> Note: Progress-based stall detection measures **active network I/O time** only. Time spent reading from your local ``WriteObjectSource`` or waiting while your application pauses between ``ReadObjectHandleProtocol/body`` chunks is not charged against ``TransferStallTimeout``.

### Option Precedence

When resolving effective timeouts for an operation, ``StorageClient`` applies the first non-`nil` value in this order:

1. Per-call ``ReadObjectOptions`` or ``WriteObjectOptions`` passed to `readObject` or `writeObject`.
2. Client defaults on ``StorageClientOptions/readObject`` or ``StorageClientOptions/writeObject``.
3. For `attemptTimeout`: ``StorageClientOptions/client``'s `attemptTimeout` (`15` seconds by default; set to `nil` to disable handshake timeouts). For `stallTimeout`: ``ReadObjectOptions/defaultStallTimeout`` or ``WriteObjectOptions/defaultStallTimeout`` (`10 MiB/s` over `120` seconds).

---

## Configuring Client Defaults

Set timeouts on ``StorageClientOptions`` when all operations on a ``StorageClient`` share the same network profile—for example, tightening thresholds on Compute Engine or datacenter hosts where bandwidth is high and connections recover quickly:

@Snippet(path: "ConfigureTimeouts", slice: "client")

---

## Overriding Timeouts per Operation

Pass ``ReadObjectOptions`` or ``WriteObjectOptions`` directly to a single call to override client defaults for unusually large, small, or latency-sensitive objects:

@Snippet(path: "ConfigureTimeouts", slice: "perOperation")

---

## Tuning for Constrained Networks or Disabling Stall Detection

The default `10 MiB/s` threshold suits cloud and datacenter links, but mobile clients, edge deployments, or throttled WAN links can fall below `10 MiB/s` during normal operation and trigger ``TransferStalledError``. Lower ``TransferStallTimeout/minimumRateBytesPerSecond`` and increase ``TransferStallTimeout/timeout``, or pass ``TransferStallTimeout/disabled`` to opt out:

> Important: The default ``TransferStallTimeout`` (`10 MiB/s` over `120` seconds) is tuned for server and cloud deployments where sustained high bandwidth is expected. If your application runs on slower, edge, or heavily multiplexed connections, lower ``TransferStallTimeout/minimumRateBytesPerSecond``, increase ``TransferStallTimeout/timeout``, or pass ``TransferStallTimeout/disabled``—otherwise normal network slowness can trigger ``TransferStalledError``.

@Snippet(path: "ConfigureTimeouts", slice: "constrainedNetwork")

---

## Bounding Total Elapsed Time

Compose ``ResumePolicy/withTimeLimit(_:)`` with ``StorageResumePolicy`` decorators to place a hard wall-clock ceiling on total retry and transfer duration:

@Snippet(path: "ConfigureTimeouts", slice: "resumePolicy")

> Important: Keep individual `attemptTimeout` and ``TransferStallTimeout/timeout`` values significantly shorter than the wall-clock limit passed to ``ResumePolicy/withTimeLimit(_:)`` (for example, `5`–`15` second attempt/stall timeouts inside a `300`-second wall-clock budget) so transient stalls have room to resume on a fresh connection before the overall budget expires.

Unlike per-attempt stalls—which recycle the affected connection slot and resume idempotent transfers—expiring ``ResumePolicy/withTimeLimit(_:)`` stops the resume loop cleanly without tearing down pooled connections.

---

## Non-Idempotent Single-Shot Uploads Fail Without Retrying

> Important: Small uploads below ``WriteObjectOptions/resumableUploadThreshold`` (`8 MB` by default) that omit `ifGenerationMatch` and leave ``WriteObjectOptions/idempotent`` as `nil` are treated as **non-idempotent**. When a stall is detected on such an upload, ``StorageClient`` fails immediately with ``TransferStalledError`` (wrapped in ``WriteObjectError/requestError(_:)``) and does **not** retry, so the SDK never silently duplicates an unconditioned upload.
>
> To opt in to automatic stall recovery for small uploads, do any of the following:
> - Set an `ifGenerationMatch` precondition on ``WriteObjectOptions/preconditions`` (which makes single-shot uploads conditionally idempotent by default).
> - Set ``WriteObjectOptions/idempotent`` to `true`.
> - Set ``WriteObjectOptions/resumableUploadThreshold`` to `0` so uploads use resumable upload sessions.

---

## Avoiding the Simple-Upload `ifGenerationMatch = 0` Race

Single-shot multipart uploads (payloads with known size smaller than ``WriteObjectOptions/resumableUploadThreshold``, `8 MB` by default) cannot preempt a stalled HTTP request server-side. If a stalled single-shot upload with `ifGenerationMatch = 0` commits just as the client cancels and retries, a concurrent delete between retries could allow a later retry to recreate the object.

Set ``WriteObjectOptions/resumableUploadThreshold`` to `0` to force resumable upload sessions whenever strict single-create semantics are required:

@Snippet(path: "ConfigureTimeouts", slice: "forceResumable")

---

## Handling Stall and Time-Limit Errors

When a transfer stops because of a stall or wall-clock limit:

- **No active time limit (or non-idempotent simple upload)**: ``TransferStalledError`` is wrapped directly inside `GoogleGax.RequestError.io(_:)` within ``ReadObjectError/resumeFailed(bytesReceived:underlyingError:)``, ``ReadObjectError/requestError(_:)``, or ``WriteObjectError/requestError(_:)``.
- **With ``ResumePolicy/withTimeLimit(_:)``**: Exceeding the wall-clock deadline produces `GoogleGax.RequestError.exhausted(.elapsedTime(maximumDuration:underlyingError:))`, whose `underlyingError` may contain `.io(TransferStalledError)` if a stall was the last failure before the deadline expired.

@Snippet(path: "ConfigureTimeouts", slice: "errorHandling")

---

## Enabling Debug Logging

Configure a `Logging.Logger` with `.debug` log level on ``StorageClientOptions/client`` to inspect stall detections (`phase`, `bytesTransferred`, `elapsed`, `minimumRateBytesPerSecond`, `stallTimeout`) and connection-slot recycling (`oldGeneration`, `newGeneration`, `cooldownSuppressed`, `cooldownRemaining`):

@Snippet(path: "ConfigureTimeouts", slice: "debugLogging")

For additional error recovery patterns, see <doc:Troubleshooting>.
