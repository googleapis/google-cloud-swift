# ``GoogleCloudStorage``

[buckets]: https://docs.cloud.google.com/storage/docs/buckets
[objects]: https://docs.cloud.google.com/storage/docs/objects

Cloud Storage is a managed service for storing unstructured data. Store any
amount of data and retrieve it as often as you like.

## Overview

This library implements types to work with Google Cloud Storage.

Use ``StorageClient`` to write (upload) and read (download) [objects]. A default
initialized `StorageClient` works in most cases, and you can tune connection pooling or
operation defaults with ``StorageClientOptions``. The client supports resumable
uploads, single-shot uploads, full and partial object reads. To provide data for
writes implement the ``SeekableWriteObjectSource`` or the ``WriteObjectSource``
protocols.

Use ``StorageControlClient`` for other operations, including listing, deleting,
updating object metadata, object rewrites, and object composition. The same
type can be used to perform all operations on [buckets].

Use ``StorageProtocol`` and ``StorageControlProtocol`` if you want
to mock the clients in your tests.

## Topics

### Client Configuration

- <doc:ConfiguringTimeoutsAndResumption>
- ``StorageClientOptions``
- ``StorageLoadBalancer``
- ``TransferStallTimeout``

### Troubleshooting and Error Handling

- <doc:Troubleshooting>
- ``ReadObjectError``
- ``WriteObjectError``
- ``WriteObjectSourceError``
- ``TransferStalledError``
- ``CustomerEncryptionKeyError``
