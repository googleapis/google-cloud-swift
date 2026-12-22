# GCS Swift Client Library Download API Design

## Goal

Provide an idiomatic, memory-safe, high-performance, and resilient Swift API for streaming object downloads from Google Cloud Storage.

## 1. Handle + Lazy Async Streaming Interface

`StorageClient.readObject` returns a handle (`ReadObjectHandleProtocol`) rather than a bare `AsyncSequence` or an in-memory `Data` buffer:

- **Metadata before payload**: Awaiting `handle.metadata` resolves initial HTTP response headers (`size`, `generation`, `contentType`, hashes, etc.) before the caller begins iterating `handle.body`.
- **Lazy, bounded-memory streaming**: `handle.body` streams buffer chunks (`ByteChunk`) on demand as the caller iterates, supporting arbitrarily large objects without buffering them in memory.
- **Explicit cancellation**: The handle exposes `cancel()` in addition to cooperative Swift `Task` cancellation.

```swift
let download = client.readObject(from: "my-bucket", object: "file.txt")
let metadata = try await download.metadata
for try await chunk in download.body {
  // process chunk
}
```

## 2. Key Download Capabilities

- **Target selection & preconditions**: `ReadObjectOptions` supports reading a specific object `generation`, GCS preconditions (generation/metageneration match and non-match), and Customer-Supplied Encryption Keys (CSEK).
- **Ranged reads**: A dedicated `ReadObjectRange` value type models full-object reads, bounded slices, offsets, prefixes, and suffixes (supporting parallel downloads and footer reads such as Parquet metadata).
- **Decompressive transcoding**: Enabled by default (`enableDecompressiveTranscoding = true`), matching GCS behavior for `Content-Encoding: gzip` objects. Disabling it requests the raw compressed bytes verbatim.
- **Checksum validation**: Reuses the same `ChecksumOptions` type as uploads. Full-object downloads validate CRC32C against `x-goog-hash` by default (with optional MD5 validation). Automatic (`.auto`) checksum verification is bypassed for ranged reads and decompressive transcoding, where server hashes describe the full raw object rather than the transferred slice, while caller-supplied expected values (`.value(...)`) remain enforced.

## 3. Transparent Resumption & Generation Pinning

Large downloads should survive transient network failures without restarting from byte 0:

1. **Offset tracking**: The download stream tracks total bytes delivered to the caller and transparently issues ranged `GET` requests from the next unread offset when permitted by the configured `ResumePolicy` and `BackoffPolicy`.
1. **Generation pinning**: After receiving the initial response, the client pins the object's `generation` on all resumed requests. If the object is overwritten or soft-deleted mid-transfer, the client continues reading a consistent snapshot of the original generation rather than mixing bytes from two object versions.
1. **Failure surfacing**: Non-retryable errors, purged generations, or exhausted resume budgets terminate the stream with `ReadObjectError`.

See [storage_timeouts_design.md](storage_timeouts_design.md) for handshake timeouts, progress-based stall detection, and connection recycling during downloads.

## 4. Alternatives Considered

### Option A: `AsyncSequence<UInt8>` (Byte-by-Byte Streaming)

- **Rejected:** Severe scheduling and context-switching overhead per byte compared to streaming buffer chunks.

### Option B: Buffer Entire Object (`readObject(...) -> Data`)

- **Rejected:** Unbounded memory usage on multi-gigabyte objects; callers needing `Data` can trivially accumulate chunks from the stream.

### Option C: Manual Resume Tokens

- **Rejected:** Forces boilerplate on every caller; encapsulating transparent resumption behind `ResumePolicy` makes resilience the default while still allowing callers to opt out (`NeverResume`).

### Option D: Opaque Return Type (`some AsyncSequence`) Directly on `StorageProtocol`

- **Rejected:** Opaque return types on protocol requirements restrict mocking flexibility unless paired with `associatedtype` constraints. Returning a handle protocol (`ReadObjectHandleProtocol`) lets applications mock and decorate downloads using only public API.

### Option E: Returning a Stream Directly Without a Metadata Handle

- **Rejected:** Prevents callers from inspecting metadata (`size`, `generation`, `contentType`) before starting payload iteration.
