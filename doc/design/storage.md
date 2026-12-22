# Google Cloud Storage Swift Client Surface Area Design

This document outlines the high-level client surface area for Google Cloud Storage in Swift: client organization, transport choices, configuration structure, and package layout, drawing on patterns established in `google-cloud-rust`.

## 1. Transport Layer

Google Cloud Storage exposes JSON/REST (v1), gRPC (v2), and XML APIs.

### Decision: Hybrid JSON/REST + gRPC

Aligned with `google-cloud-rust`, we split transports by workload:

- **Control plane (`StorageControlClient`) uses gRPC**: Bucket, folder, IAM, and unary object management operations do not all exist on JSON/REST v1 (for example, hierarchical namespace folders require `google.storage.control.v2`), and gRPC lets us serve them directly from generated clients without a handwritten wrapper.
- **Data plane (`StorageClient`) uses JSON/REST**: Streaming object uploads and downloads use the JSON/REST v1 API to support the resumable upload protocol and ranged download resumption cleanly. Internally, `StorageClient` distributes JSON/REST traffic across a load-balanced HTTP connection pool (see [storage_load_balancing_design.md](storage_load_balancing_design.md)).

## 2. Client Organization

We provide a handwritten veneer only where protocol complexity warrants it:

- **`StorageClient` (handwritten veneer)**: Dedicated to streaming object payload transfers (`readObject`, `writeObject`), encapsulating resumable uploads, checksum validation, stall timeouts, and transparent download resumption.
- **`StorageControlClient` (generated)**: Used directly for bucket, folder, IAM, and unary object metadata/lifecycle operations (delete, get, list, update, compose, rewrite, move), avoiding handwritten boilerplate for standard request-response RPCs.

| Scope                                              | Operations                                                                                                            | Client                 | Type                                                           |
| :------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------- | :--------------------- | :------------------------------------------------------------- |
| **Data plane (objects)**                           | `readObject`, `writeObject`                                                                                           | `StorageClient`        | Handwritten veneer                                             |
| **Control plane (objects, buckets, folders, IAM)** | `getObject`, `listObjects`, `deleteObject`, `updateObject`, `composeObject`, `rewriteObject`, bucket/folder CRUD, IAM | `StorageControlClient` | Generated (with small helper extensions such as rewrite loops) |

## 3. Initialization and Configuration

Rather than a builder chain (as in Rust), Swift clients use initializers backed by categorized configuration structs supporting fluent `.with { ... }` updates.

### Decision: Categorized `StorageClientOptions`

Generated control-plane clients accept standard `GoogleGax.ClientOptions`, while `StorageClient` requires data-plane settings (default upload/download options, connection pool sizing, load balancing). Grouping these under categorized fields on `StorageClientOptions` (such as `.client`, `.readObject`, and `.writeObject`) prevents a flat "junk drawer" of unrelated knobs and allows per-operation defaults to be overridden on individual calls:

```swift
let storageOptions = StorageClientOptions().with {
  $0.client.credentials = credentials
  $0.writeObject.checksums = .default
}
let storage = try StorageClient(storageOptions)
```

## 4. Package Layout and Namespace

Both the handwritten data-plane veneer and the generated control-plane client live in a single Swift package (`pkgs/swift-google-cloud-storage`) exporting one module (`GoogleCloudStorage`). Callers need only `import GoogleCloudStorage` to access both `StorageClient` and `StorageControlClient`, while internal generated wire types stay hidden from the public API.
