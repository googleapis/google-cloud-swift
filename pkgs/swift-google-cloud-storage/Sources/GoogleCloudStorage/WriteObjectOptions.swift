// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

public import Crypto
public import Foundation
public import GoogleGax
public import GoogleWKT

/// Errors thrown when validating or creating a `CustomerEncryptionKeyOptions`.
///
/// - Note: As Google Cloud APIs and client libraries evolve, new error cases may be added to this
///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
///   clause in `switch` statements.
public enum CustomerEncryptionKeyError: Error, Sendable, Equatable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  /// The key length in bytes does not match the expected length required by the algorithm.
  case invalidKeyLength(actual: Int, expected: Int)

  /// The provided key string is not a valid Base64-encoded string.
  case invalidBase64Key

  public var description: String {
    switch self {
    case .invalidKeyLength(let actual, let expected):
      return
        "Invalid customer encryption key length: got \(actual) bytes, expected \(expected) bytes."
    case .invalidBase64Key:
      return "Customer encryption key is not a valid base64-encoded string."
    }
  }

  public var debugDescription: String {
    switch self {
    case .invalidKeyLength(let actual, let expected):
      return
        "CustomerEncryptionKeyError.invalidKeyLength(actual: \(actual), expected: \(expected)): \(description)"
    case .invalidBase64Key:
      return "CustomerEncryptionKeyError.invalidBase64Key: \(description)"
    }
  }
}

/// Encryption algorithm used for Customer-Supplied Encryption Keys (CSEK).
///
/// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
///   clause in `switch` statements.
public enum CustomerEncryptionAlgorithm: String, Sendable, Equatable, CustomStringConvertible {
  /// AES-256 encryption algorithm (default and currently the only supported algorithm in Cloud Storage).
  case aes256 = "AES256"

  public var description: String {
    rawValue
  }
}

/// Options for [Customer-Supplied Encryption Keys] (CSEK).
///
/// As an additional layer on top of [standard Cloud Storage encryption], you can choose to provide
/// your own AES-256 encryption key, encoded in [standard Base64]. This key is known as a
/// customer-supplied encryption key. If you provide a customer-supplied encryption key,
/// Cloud Storage does not permanently store your key in its servers or otherwise manage your key.
///
/// [standard Cloud Storage encryption]: https://docs.cloud.google.com/storage/docs/encryption/default-keys
/// [standard Base64]: https://datatracker.ietf.org/doc/html/rfc4648#section-4
/// [Customer-Supplied Encryption Keys]: https://docs.cloud.google.com/storage/docs/encryption/customer-supplied-keys
public struct CustomerEncryptionKeyOptions: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The encryption algorithm used (e.g. `.aes256`).
  public let algorithm: CustomerEncryptionAlgorithm

  /// The raw symmetric key material.
  public let key: SymmetricKey

  /// The Base64-encoded string representation of the encryption key.
  public var keyBase64: String {
    // SAFETY: `SymmetricKey.withUnsafeBytes` and `Data.init(_: UnsafeRawBufferPointer)` are
    // implicitly `@unsafe` under SE-0458; `Data($0)` copies the bytes before the closure returns.
    unsafe key.withUnsafeBytes { unsafe Data($0).base64EncodedString() }
  }

  /// The Base64-encoded SHA-256 digest of the key material used for header validation.
  public var keyHashBase64: String {
    // SAFETY: `Data($0)` copies the key bytes before the closure returns.
    let data = unsafe key.withUnsafeBytes { unsafe Data($0) }
    let hash = SHA256.hash(data: data)
    return Data(hash).base64EncodedString()
  }

  public var description: String {
    "CustomerEncryptionKeyOptions(algorithm: \(algorithm.rawValue), keyHashBase64: \(keyHashBase64))"
  }

  public var debugDescription: String {
    description
  }

  /// Creates a `CustomerEncryptionKeyOptions` from a `SymmetricKey`.
  ///
  /// For the default `.aes256` algorithm, the key must be exactly 32 bytes (256 bits).
  public init(key: SymmetricKey, algorithm: CustomerEncryptionAlgorithm = .aes256) throws {
    let count = key.bitCount / 8
    if algorithm == .aes256 && count != 32 {
      throw CustomerEncryptionKeyError.invalidKeyLength(actual: count, expected: 32)
    }
    self.algorithm = algorithm
    self.key = key
  }

  /// Creates a `CustomerEncryptionKeyOptions` from raw key bytes (`Data`).
  ///
  /// For the default `.aes256` algorithm, the key must be exactly 32 bytes (256 bits).
  /// The key and its SHA-256 hash are automatically Base64-encoded.
  public init(key: Data, algorithm: CustomerEncryptionAlgorithm = .aes256) throws {
    if algorithm == .aes256 && key.count != 32 {
      throw CustomerEncryptionKeyError.invalidKeyLength(actual: key.count, expected: 32)
    }
    self.algorithm = algorithm
    self.key = SymmetricKey(data: key)
  }

  /// Creates a `CustomerEncryptionKeyOptions` from raw key bytes (`[UInt8]`).
  public init(keyBytes: [UInt8], algorithm: CustomerEncryptionAlgorithm = .aes256) throws {
    try self.init(key: Data(keyBytes), algorithm: algorithm)
  }

  /// Creates a `CustomerEncryptionKeyOptions` from a Base64-encoded key string.
  ///
  /// For the default `.aes256` algorithm, the decoded key must be exactly 32 bytes (256 bits).
  /// The SHA-256 hash is automatically computed and Base64-encoded.
  public init(keyBase64: String, algorithm: CustomerEncryptionAlgorithm = .aes256) throws {
    guard let keyData = Data(base64Encoded: keyBase64) else {
      throw CustomerEncryptionKeyError.invalidBase64Key
    }
    try self.init(key: keyData, algorithm: algorithm)
  }
}

/// Preconditions for GCS operations.
public struct StoragePreconditions: Sendable, Hashable, Equatable {
  /// Makes the operation succeed only if the object's current generation matches this value.
  public var ifGenerationMatch: Int64?

  /// Makes the operation succeed only if the object's current generation does not match this value.
  public var ifGenerationNotMatch: Int64?

  /// Makes the operation succeed only if the object's current metageneration matches this value.
  public var ifMetagenerationMatch: Int64?

  /// Makes the operation succeed only if the object's current metageneration does not match this value.
  public var ifMetagenerationNotMatch: Int64?

  public init() {}

  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }
}

extension StoragePreconditions {
  /// Converts non-nil precondition fields into URL query items.
  package var queryItems: [URLQueryItem] {
    var items: [URLQueryItem] = []
    if let ifGenerationMatch {
      items.append(URLQueryItem(name: "ifGenerationMatch", value: String(ifGenerationMatch)))
    }
    if let ifGenerationNotMatch {
      items.append(URLQueryItem(name: "ifGenerationNotMatch", value: String(ifGenerationNotMatch)))
    }
    if let ifMetagenerationMatch {
      items.append(
        URLQueryItem(name: "ifMetagenerationMatch", value: String(ifMetagenerationMatch)))
    }
    if let ifMetagenerationNotMatch {
      items.append(
        URLQueryItem(name: "ifMetagenerationNotMatch", value: String(ifMetagenerationNotMatch)))
    }
    return items
  }
}

/// Predefined ACL options for object uploads.
///
/// - Note: As Google Cloud APIs and client libraries evolve, new cases may be added to this
///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
///   clause in `switch` statements.
public enum PredefinedAcl: String, Sendable, Equatable {
  case authenticatedRead
  case bucketOwnerFullControl
  case bucketOwnerRead
  case `private`
  case projectPrivate
  case publicRead
}

/// Payload for a custom context entry on a Cloud Storage object.
extension ObjectCustomContextPayload: ExpressibleByStringLiteral {
  public init(
    value: String? = nil,
    createTime: GoogleWKT.WKTTimestamp? = nil,
    updateTime: GoogleWKT.WKTTimestamp? = nil
  ) {
    self.init()
    if let value = value { self.value = value }
    self.createTime = createTime
    self.updateTime = updateTime
  }

  public init(stringLiteral value: String) {
    self.init(value: value)
  }
}

/// Container for object contexts on a Cloud Storage object.
extension ObjectContexts: ExpressibleByDictionaryLiteral {
  public init(custom: [String: ObjectCustomContextPayload] = [:]) {
    self.init()
    self.custom = custom
  }

  public init(customValues: [String: String]) {
    self.init()
    self.custom = customValues.mapValues { val in ObjectCustomContextPayload(value: val) }
  }

  public init(dictionaryLiteral elements: (String, ObjectCustomContextPayload)...) {
    self.init(custom: Dictionary(uniqueKeysWithValues: elements))
  }
}

/// Represents the metadata of the object to be created.
public struct WriteObjectMetadata: Sendable, Codable, Equatable {
  /// Content-Type header of the object data (e.g. "application/json", "image/png").
  public var contentType: String?

  /// Content-Encoding header of the object data (e.g. "gzip").
  public var contentEncoding: String?

  /// Content-Disposition header of the object data (e.g. "inline", "attachment; filename=filename.ext").
  public var contentDisposition: String?

  /// Content-Language header of the object data (e.g. "en", "es").
  public var contentLanguage: String?

  /// Cache-Control header of the object data (e.g. "public, max-age=3600").
  public var cacheControl: String?

  /// Custom key-value metadata pairs associated with the object.
  public var customMetadata: [String: String]?

  /// Storage class of the object (e.g., "STANDARD", "NEARLINE", "COLDLINE", "ARCHIVE").
  public var storageClass: String?

  /// Custom time set by user for the object.
  public var customTime: GoogleWKT.WKTTimestamp?

  /// Event-based hold status for the object.
  public var eventBasedHold: Bool?

  /// Temporary hold status for the object.
  public var temporaryHold: Bool?

  /// Access Control List (ACL) entries for the object.
  public var acl: [ObjectAccessControl]?

  /// Object retention configuration.
  public var retention: Object.Retention?

  /// Owner information for the object.
  public var owner: Owner?

  /// Object contexts associated with the object.
  public var contexts: ObjectContexts?

  enum CodingKeys: String, CodingKey {
    case contentType
    case contentEncoding
    case contentDisposition
    case contentLanguage
    case cacheControl
    case customMetadata = "metadata"
    case storageClass
    case customTime
    case eventBasedHold
    case temporaryHold
    case acl
    case retention
    case owner
    case contexts
  }

  public init() {}

  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }
}

/// Configuration options for object write operations in Google Cloud Storage.
///
/// Use `WriteObjectOptions` to customize write behaviors when calling `StorageClient.writeObject(...)`.
/// Options include setting chunk size for resumable uploads, object metadata, preconditions (such as generation matches),
/// encryption settings (CMEK and CSEK), checksum validation strategies, and access control presets (Predefined ACLs).
///
/// ## Configuration Styles
///
/// Configure `WriteObjectOptions` by using the `.with` closure builder.
///
/// ```swift
/// let options = WriteObjectOptions().with {
///   $0.chunkSize = 16 * 1024 * 1024  // 16 MiB
///   $0.predefinedAcl = .publicRead
///   $0.metadata = WriteObjectMetadata().with { meta in
///     meta.contentType = "application/json"
///     meta.customMetadata = ["env": "prod"]
///   }
/// }
/// ```
///
/// ## Key Configuration Features
///
/// ### Object Metadata
///
/// Attach fixed key metadata (such as `Content-Type` or `Cache-Control`) and custom key-value pairs to the uploaded object:
///
/// ```swift
/// let options = WriteObjectOptions().with {
///   $0.metadata = WriteObjectMetadata().with { meta in
///     meta.contentType = "image/png"
///     meta.cacheControl = "public, max-age=3600"
///     meta.customMetadata = ["author": "Jane Doe", "department": "Engineering"]
///   }
/// }
/// ```
///
/// ### Object Contexts
///
/// Attach object contexts to improve how you categorize, track, and search your data:
///
/// ```swift
/// let options = WriteObjectOptions().with {
///   $0.metadata = WriteObjectMetadata().with { meta in
///     meta.contexts = ObjectContexts(custom: [
///       "environment": ObjectCustomContextPayload(value: "production"),
///       "team": "Engineering"
///     ])
///   }
/// }
/// ```
///
/// ### Preconditions
///
/// Apply preconditions to the upload. For example, guaranteeing an object is only created if it does not already exist:
///
/// ```swift
/// let options = WriteObjectOptions().with {
///   $0.preconditions = StoragePreconditions().with {
///     $0.ifGenerationMatch = 0  // Succeeds only if the object does not exist
///   }
/// }
/// ```
///
/// ### Checksum Validation
///
/// Configure client-side data integrity verification (CRC32C and/or MD5):
///
/// ```swift
/// // Use automatic CRC32C calculation (default)
/// let options = WriteObjectOptions().with {
///   $0.checksums = .default
/// }
///
/// // Pass a pre-computed CRC32C checksum
/// let options = WriteObjectOptions().with {
///   $0.checksums = ChecksumOptions(crc32c: "AAAAAA==")
/// }
/// ```
///
/// ### Encryption (CMEK / CSEK)
///
/// Protect uploaded objects with Customer-Managed Encryption Keys (CMEK) or Customer-Supplied Encryption Keys (CSEK):
///
/// ```swift
/// // Customer-Managed Encryption Key (CMEK) via Cloud KMS
/// let options = WriteObjectOptions().with {
///   $0.kmsKeyName = "projects/my-project/locations/global/keyRings/my-ring/cryptoKeys/my-key"
/// }
///
/// // Customer-Supplied Encryption Key (CSEK)
/// let csek = try CustomerEncryptionKeyOptions(keyBase64: "your-base64-encoded-256bit-key==")
/// let options = WriteObjectOptions().with {
///   $0.customerEncryptionKey = csek
/// }
/// ```
///
/// ### Predefined Access Control Lists (ACLs)
///
/// Set predefined permissions for the object upon upload:
///
/// ```swift
/// let options = WriteObjectOptions().with {
///   $0.predefinedAcl = .publicRead
/// }
/// ```
///
/// ## Writing an Object with Options
///
/// Pass your configured options to `StorageClient.writeObject(...)`:
///
/// ```swift
/// let options = WriteObjectOptions().with {
///   $0.chunkSize = 16 * 1024 * 1024
///   $0.metadata = WriteObjectMetadata().with {
///     $0.contentType = "text/csv"
///   }
/// }
///
/// let object = try await storageClient.writeObject(
///   fileURL,
///   to: "my-bucket",
///   as: "data/report.csv",
///   options: options
/// )
/// ```
public struct WriteObjectOptions: Sendable {
  /// The default chunk size in bytes (8 MB) for resumable uploads.
  public static let defaultChunkSize: Int = 8 * 1024 * 1024

  /// The default threshold in bytes (8 MB) between simple and resumable uploads.
  public static let defaultResumableUploadThreshold: Int = 8 * 1024 * 1024

  /// Default progress-based stall timeout for object uploads (`10 MiB/s` over `120` seconds).
  public static let defaultStallTimeout = TransferStallTimeout()

  /// The chunk size in bytes for resumable uploads.
  ///
  /// When `nil`, seekable uploads with a known total size stream the full payload in a single PUT request.
  /// Non-seekable uploads or uploads of unknown size fall back to
  /// `StorageClientOptions.writeObject.chunkSize` or the default chunk size (`defaultChunkSize`, 8 MB).
  public var chunkSize: Int?

  /// The threshold in bytes between simple and resumable uploads.
  ///
  /// Uploads of known size strictly less than this threshold use simple (multipart) upload;
  /// uploads greater than or equal to this threshold (or of unknown size) use resumable upload.
  /// When `nil`, the upload operation falls back to `StorageClientOptions.writeObject.resumableUploadThreshold`
  /// or the default threshold (`defaultResumableUploadThreshold`, 8 MB). Set to `0` to force
  /// resumable upload sessions when avoiding the `ifGenerationMatch = 0` simple-upload retry race
  /// (see <doc:ConfiguringTimeoutsAndResumption>).
  public var resumableUploadThreshold: Int?

  /// Preconditions (e.g. `ifGenerationMatch`) for the upload operation.
  public var preconditions: StoragePreconditions?

  /// Resource name of the Cloud KMS key used to encrypt the object (Customer-Managed Encryption Keys / CMEK).
  public var kmsKeyName: String?

  /// Options for Customer-Supplied Encryption Keys (CSEK).
  public var customerEncryptionKey: CustomerEncryptionKeyOptions?

  /// Configuration options for upload checksum validation.
  ///
  /// When `nil`, the upload operation falls back to `StorageClientOptions.writeObject.checksums`
  /// or `.default` (automatic CRC32C calculation).
  public var checksums: ChecksumOptions?

  /// Metadata associated with the object to be created.
  public var metadata: WriteObjectMetadata?

  /// Predefined ACL to apply to the uploaded object (e.g. `.publicRead`, `.private`).
  public var predefinedAcl: PredefinedAcl?

  /// Overrides the resume policy for this upload.
  public var resumePolicy: (any ResumePolicy<WriteObjectDetails>)? = nil

  /// Overrides the backoff policy for this upload.
  public var backoffPolicy: (any BackoffPolicy)? = nil

  /// Overrides the quota project for this upload operation.
  ///
  /// By default, Google Cloud Storage attributes quota and billing usage to the project associated
  /// with the credentials, the project configured on `StorageClientOptions.client.quotaProject`,
  /// or the project owning the bucket. Setting `quotaProject` instructs the service to charge
  /// quota and billing for this upload to the specified project ID or project number instead.
  ///
  /// This is commonly used when:
  /// - Uploading to a [Requester Pays] bucket where the caller's project must be billed for the
  ///   operation.
  /// - Authenticating with user credentials (such as those created by
  ///   `gcloud auth application-default login`), which are not inherently tied to a project.
  /// - Multiplexing uploads across multiple consumer projects using a single `StorageClient`.
  ///
  /// The authenticated principal must have the `serviceusage.services.use` IAM permission
  /// (granted by the [Service Usage Consumer] role, `roles/serviceusage.serviceUsageConsumer`) on
  /// the specified project.
  ///
  /// When set, the `x-goog-user-project` header is sent with this value across all requests for
  /// this upload (including resumable upload session initiation, chunk uploads, and status
  /// queries), taking precedence over any client-level or credential-level quota project.
  ///
  /// [Requester Pays]: https://cloud.google.com/storage/docs/requester-pays
  /// [Service Usage Consumer]: https://cloud.google.com/service-usage/docs/access-control
  public var quotaProject: String? = nil

  /// Overrides whether the upload operation is treated as idempotent.
  ///
  /// Resumable uploads are always treated as idempotent (they can succeed at most once), and
  /// therefore ignore this setting.
  ///
  /// Single-shot (multipart) uploads are treated as idempotent by default only when an
  /// `ifGenerationMatch` precondition is provided. Without `ifGenerationMatch`, single-shot
  /// uploads are non-idempotent by default to prevent unintended overwrites or version
  /// duplication on retried transient errors.
  ///
  /// Set this property to `true` to force single-shot uploads without preconditions to be
  /// retried on transient errors with an idempotency token, or `false` to suppress retries even
  /// when `ifGenerationMatch` is present.
  ///
  /// > Important: If a single-shot (multipart) upload stalls—for example because it is below
  /// > ``resumableUploadThreshold``, has no `ifGenerationMatch` precondition, and leaves
  /// > `idempotent` as `nil`—stall detection throws ``TransferStalledError`` immediately without
  /// > retrying so the SDK never silently duplicates an unconditioned upload. To enable automatic
  /// > retry on stalls for small uploads, provide an `ifGenerationMatch` precondition, set
  /// > `idempotent = true`, or lower ``resumableUploadThreshold`` (for example, to `0`).
  public var idempotent: Bool? = nil

  /// Overrides the per-attempt timeout for upload handshake and control requests.
  ///
  /// Applies to resumable session initiation, upload status queries, and zero-byte finalization
  /// requests. Data-carrying upload requests are governed by ``stallTimeout`` instead.
  ///
  /// When `nil` (the default), the operation inherits ``StorageClientOptions/writeObject``'s
  /// `attemptTimeout`, and then ``StorageClientOptions/client``'s `attemptTimeout` (which defaults
  /// to `15` seconds).
  public var attemptTimeout: Duration? = nil

  /// Overrides the progress-based stall timeout for data-carrying upload requests.
  ///
  /// Applies to simple multipart uploads, chunked resumable uploads, and streaming resumable
  /// uploads.
  ///
  /// When `nil` (the default), the operation inherits ``StorageClientOptions/writeObject``'s
  /// `stallTimeout`, or ``defaultStallTimeout`` (`10 MiB/s` over `120` seconds).
  /// Pass ``TransferStallTimeout/disabled`` to disable stall detection for this write. See
  /// <doc:ConfiguringTimeoutsAndResumption>:
  ///
  /// > Note: The default `10 MiB/s` floor targets server and cloud deployments. On slower, edge,
  /// > or heavily multiplexed connections where uploads legitimately sustain lower throughput,
  /// > customize ``TransferStallTimeout/minimumRateBytesPerSecond`` and
  /// > ``TransferStallTimeout/timeout``, or pass ``TransferStallTimeout/disabled`` to opt out.
  ///
  /// > Important: When a non-idempotent single-shot upload (below ``resumableUploadThreshold``,
  /// > without `ifGenerationMatch` and without `idempotent = true`) detects a stall, it fails
  /// > immediately with ``TransferStalledError`` and is **not** retried. Provide
  /// > `ifGenerationMatch`, set `idempotent = true`, or force resumable uploads
  /// > (`resumableUploadThreshold = 0`) if automatic stall recovery is required.
  ///
  /// @Snippet(path: "ConfigureTimeouts", slice: "perOperation")
  public var stallTimeout: TransferStallTimeout? = nil

  public static var `default`: WriteObjectOptions { WriteObjectOptions() }

  public init() {}

  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }
}

extension WriteObjectOptions {
  func withDefaults(_ defaults: Self) -> Self {
    var copy = self
    copy.chunkSize = self.chunkSize ?? defaults.chunkSize
    copy.resumableUploadThreshold =
      self.resumableUploadThreshold ?? defaults.resumableUploadThreshold
      ?? Self.defaultResumableUploadThreshold
    copy.preconditions = self.preconditions ?? defaults.preconditions
    copy.kmsKeyName = self.kmsKeyName ?? defaults.kmsKeyName
    copy.customerEncryptionKey = self.customerEncryptionKey ?? defaults.customerEncryptionKey
    copy.checksums = self.checksums ?? defaults.checksums ?? .default
    copy.metadata = self.metadata ?? defaults.metadata
    copy.predefinedAcl = self.predefinedAcl ?? defaults.predefinedAcl
    copy.resumePolicy = self.resumePolicy ?? defaults.resumePolicy
    copy.backoffPolicy = self.backoffPolicy ?? defaults.backoffPolicy
    copy.quotaProject = self.quotaProject ?? defaults.quotaProject
    copy.idempotent = self.idempotent ?? defaults.idempotent
    copy.attemptTimeout = self.attemptTimeout ?? defaults.attemptTimeout
    copy.stallTimeout = self.stallTimeout ?? defaults.stallTimeout ?? Self.defaultStallTimeout
    return copy
  }

  /// Returns `true` if the upload is protected by an `ifGenerationMatch` precondition.
  var isConditionallyIdempotent: Bool {
    self.preconditions?.ifGenerationMatch != nil
  }

  var requestOptions: RequestOptions {
    RequestOptions().with {
      $0.quotaProject = self.quotaProject
    }
  }
}

/// Customer encryption metadata returned in object responses.
extension CustomerEncryption {
  /// Base64-encoded string representation of `keySha256Bytes`.
  public var keySha256: String? {
    get {
      guard !keySha256Bytes.isEmpty else { return nil }
      return keySha256Bytes.base64EncodedString()
    }
    set {
      keySha256Bytes = newValue.flatMap { Data(base64Encoded: $0) } ?? Data()
    }
  }
}

/// Represents a parsed HTTP `Range` header (e.g. `bytes=0-1999`).
struct HttpRange: Sendable, Hashable, Equatable {
  let start: UInt64?
  let end: UInt64?

  init(start: UInt64? = nil, end: UInt64? = nil) {
    self.start = start
    self.end = end
  }

  /// Parses an HTTP `Range` header and returns the next byte offset (`end + 1`).
  static func parseNextRangeStart(_ header: String) throws -> UInt64 {
    let range = try parse(header)
    guard let end = range.end else {
      throw WriteObjectError.invalidRangeHeader(header)
    }
    return end + 1
  }

  /// Parses an HTTP `Range` header value (e.g., `"bytes=0-1999"`).
  static func parse(_ header: String) throws -> HttpRange {
    let trimmed = header.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("bytes=") else {
      throw WriteObjectError.invalidRangeHeader(header)
    }
    let rangeStr = trimmed.dropFirst("bytes=".count).trimmingCharacters(in: .whitespaces)
    let parts = rangeStr.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2 else {
      throw WriteObjectError.invalidRangeHeader(header)
    }

    let startStr = parts[0]
    let endStr = parts[1]

    let start = startStr.isEmpty ? nil : UInt64(startStr)
    let end = endStr.isEmpty ? nil : UInt64(endStr)

    if startStr.isEmpty && endStr.isEmpty {
      throw WriteObjectError.invalidRangeHeader(header)
    }
    if !startStr.isEmpty && start == nil {
      throw WriteObjectError.invalidRangeHeader(header)
    }
    if !endStr.isEmpty && end == nil {
      throw WriteObjectError.invalidRangeHeader(header)
    }
    if start == nil && end == nil {
      throw WriteObjectError.invalidRangeHeader(header)
    }
    if let s = start, let e = end, s > e {
      throw WriteObjectError.invalidRangeHeader(header)
    }

    return HttpRange(start: start, end: end)
  }
}
