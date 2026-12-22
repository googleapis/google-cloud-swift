# GCS Swift Client Library Rewrite Object Helpers Design

## Goal

Provide an ergonomic, resilient Swift API for driving multi-step Cloud Storage object rewrites (`RewriteObject`) to completion while clearly distinguishing active client-driven rewrite loops from server-side long-running operations (LROs).

## 1. Background: How `RewriteObject` Works

Copying or transforming an object across locations, storage classes, or encryption keys may require multiple `RewriteObject` RPCs:

- **Single-step completion**: Same-location, same-class rewrites typically complete in one RPC (`done == true`) returning the new `Object`.
- **Multi-step loop**: Larger or cross-location rewrites return `done == false` along with a `rewriteToken` and byte progress.
- **Active client-driven execution**: Unlike `google.longrunning.Operation` LROs, **rewrites do not progress in the background on the server**. Each RPC actively rewrites the next chunk; cancelling the task halts work until resumed with the latest `rewriteToken` (valid for up to 1 week).

## 2. Client Placement & Surface Area

Although `RewriteObject` lives in `google.storage.v2.Storage`, it moves data server-side with no client payload streaming. Consistent with [storage.md](storage.md) and `google-cloud-rust`, unary metadata/lifecycle RPCs belong on the generated `StorageControlProtocol` / `StorageControlClient`, while `StorageClient` handles streaming data-plane uploads and downloads.

We provide two protocol extension helpers on `StorageControlProtocol`:

- **`rewriteObjectUntilDone(request:options:onProgress:)`**: Drives the rewrite loop to completion and returns the destination `Object`, optionally invoking an async progress callback after each step.
- **`rewriteObjectProgress(request:options:)`**: Returns a `Sendable` `AsyncSequence` that executes one `rewriteObject` RPC per iteration and yields each `RewriteResponse` for step-by-step progress tracking or token checkpointing.

```swift
let destination = try await controlClient.rewriteObjectUntilDone(request: request) { progress in
  print("Rewrote \(progress.totalBytesRewritten) / \(progress.objectSize) bytes")
}
```

## 3. Naming Rationale: `rewriteObjectUntilDone` vs. `rewriteObjectPollingUntilDone`

Generated LRO helpers use the `*PollingUntilDone` suffix. We deliberately omit `Polling` while keeping `UntilDone`:

1. **Active work vs. passive polling**: Cancelling `rewriteObjectUntilDone` stops server-side progress immediately, unlike an LRO that keeps running in the background.
1. **No artificial polling delay**: Rewrite steps issue back-to-back without `pollingBackoffPolicy` sleep intervals.
1. **Policy expectations**: Naming it `*PollingUntilDone` would imply governance by `pollingErrorPolicy` and `pollingBackoffPolicy`, whereas each rewrite step uses standard RPC `retryPolicy` and `backoffPolicy`.
1. **Discoverability**: Keeping `UntilDone` stays discoverable alongside `*PollingUntilDone` methods while signaling the difference.

## 4. Retry, Idempotency, and Sequence Invariants

- **Per-step retries (no outer resume loop)**: Each `rewriteObject` step runs through the control client's standard RPC retry and backoff policies. Retry attempt counts and time limits therefore apply **per step** (so multi-minute cross-region rewrites do not hit a single-RPC timeout), and all retries of a step reuse the same idempotency token while advancing steps receive fresh tokens.
- **Strict idempotency preconditions**: Retries require destination-object idempotency (`ifGenerationMatch` or explicit `options.idempotent = true`); source preconditions alone do not protect against overwriting a concurrently modified destination.
- **Checkpointing**: Yielding every intermediate `RewriteResponse` lets callers save `rewriteToken` and resume manually if a later step exhausts retries.
- **Defensive termination**: Iterators are independent per `makeAsyncIterator()` call, terminate cleanly (`nil`) after completion or any thrown error, and fail with `RequestError.malformedResponse` if the server violates the protocol (e.g., `done == false` with an empty `rewriteToken`, or `done == true` without a destination object).

## 5. Extension-Only Mocking Design

Both helpers live as protocol extensions on `StorageControlProtocol` delegating directly to the primitive `rewriteObject(request:options:)` requirement (matching generated `*ByItems` pagination helpers). Mocking `rewriteObject` automatically mocks both helpers and exercises the real loop behavior without modifying generated protocol declarations, and returning `some AsyncSequence` avoids existential boxing and unnecessary public iterator types.

## 6. Alternatives Considered

### Option A: Name the Helper `rewriteObjectPollingUntilDone`

- **Rejected:** Misleads callers into treating rewrites as background LROs governed by polling policies.

### Option B: Add an Outer `ResumePolicy` / Polling Loop Around `rewriteObject`

- **Rejected:** Causes nested retry amplification on top of per-step RPC retries, breaks per-step idempotency token reuse, and mixes data-plane (`StorageClient`) `ResumePolicy` concepts into `StorageControlClient`.

### Option C: Expose a Public Concrete `RewriteObjectSequence` Type

- **Rejected:** Expands public API surface unnecessarily since every yielded `RewriteResponse` already exposes `rewriteToken`.

### Option D: Add Helper Requirements Directly to `StorageControlProtocol`

- **Rejected:** Requires storage-specific generator customizations, breaks consistency with extension-only pagination helpers, and is unnecessary when mocking `rewriteObject(request:options:)` is already trivial.
