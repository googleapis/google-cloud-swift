# GCS Swift Client Library Upload API Design

## Goal

Provide an idiomatic, memory-safe, and resilient Swift API for uploading objects to Google Cloud Storage from files, in-memory buffers, and arbitrary async streams.

## 1. Unified Upload API

Callers use a single `writeObject` entry point rather than choosing manually between GCS upload protocols:

- **Known-size sources** (files, `Data`): Use **Simple/Multipart Upload** below `resumableUploadThreshold` (8 MiB by default) and **Resumable Upload** at or above the threshold.
- **Unknown-size sources** (async streams): Always use **Resumable Upload**.

### Alternatives Considered for Size Detection

- **Buffer the first N MiB of a stream**: Rejected because buffering arbitrary streams violates predictable memory usage.
- **Require a size hint for streams**: Rejected because callers streaming live data (e.g., audio/video or dynamic compression) often cannot know total size upfront.

## 2. Protocol-Based Input Sources & Compile-Time Seekability

Inspired by `google-cloud-rust`, uploads accept a two-level protocol hierarchy rather than enumerating concrete overloads:

- **`WriteObjectSource`**: Sequential chunk-based reading (`read(maxBytes:)`) with an optional `totalSize`. Used by all uploads; backed by built-in `FileSource`, `BytesSource`, and `StreamSource` (plus convenience overloads for `URL` and `Data`).
- **`SeekableWriteObjectSource`**: Inherits from `WriteObjectSource` and adds `seek(to:)`. Used during in-flight resumable recovery—and required at compile time for cross-process upload resumption (`resumeWriteObject`, tracked in [#1109](https://github.com/googleapis/google-cloud-swift/issues/1109))—so non-seekable streams cannot fail at runtime on a seek attempt.

Chunking to GCS's 256 KiB alignment requirement is handled internally by buffering reads from the source.

### Alternatives Considered for Input Types

- **Concrete type overloads only (no protocols)**: Rejected because callers couldn't plug in custom sources (e.g., encrypted or database-backed streams) and seekability constraints wouldn't generalize cleanly.
- **`AsyncSequence<UInt8>` (byte-by-byte streaming)**: Rejected due to severe per-byte async iteration overhead.
- **Unrelated protocols with runtime `as? Seekable` casting**: Rejected because casting a mutating protocol on a Swift value type copies the value (losing mutations) and defers seekability errors to runtime.
- **Protocol composition (`some WriteObjectSource & Seekable`)**: Considered, but inheritance (`SeekableWriteObjectSource: WriteObjectSource`) keeps generic signatures and documentation simpler since every seekable upload source is already a `WriteObjectSource`.

## 3. Resumption, Integrity, and Options

- **Resumable recovery**: On transient errors during a resumable upload, the client queries GCS for the last committed byte offset, seeks the source (when seekable) or replays the last buffered chunk, and resumes under the configured `ResumePolicy` and `BackoffPolicy`. Persistent cross-process resumption from a saved upload session URI (`resumeWriteObject`) builds on the same mechanism (currently internal, tracked in [#1109](https://github.com/googleapis/google-cloud-swift/issues/1109)).
- **Checksums**: Client-side CRC32C validation is enabled by default (with optional MD5) via `ChecksumOptions`, allowing GCS to reject corrupted transfers before committing the object.
- **Metadata & security**: `WriteObjectMetadata` separates object properties (`contentType`, `customMetadata`, etc.) from transfer configuration on `WriteObjectOptions` (chunk size, preconditions, CMEK/CSEK encryption, checksums, retry/resume policies, and timeouts; see [storage_timeouts_design.md](storage_timeouts_design.md)).

## 4. Concurrency & Cooperative Cancellation

All upload entry points are `async throws` and require `Sendable` inputs and options for Swift 6 data-race safety. Cancelling the calling `Task` aborts in-flight network requests and checks cancellation between chunks, propagating `CancellationError`. Unfinalized resumable sessions left on GCS expire automatically (typically after 7 days) at no storage cost.
