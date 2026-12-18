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

import Foundation
@_spi(GoogleCloudInternal) package import GoogleGax
import GoogleWKT
import NIOHTTP1

extension StorageClient {
  /// Starts an object download from Cloud Storage.
  ///
  /// Iterate over ``ReadObjectHandleProtocol/body`` on the returned ``ReadObjectHandleProtocol`` to stream the
  /// object's content as an asynchronous sequence of ``ByteChunk`` chunks, or `await`
  /// ``ReadObjectHandleProtocol/metadata`` to inspect the object's metadata.
  ///
  /// ```swift
  /// let download = client.readObject(from: "my-bucket", object: "file.txt")
  /// for try await chunk in download.body {
  ///   // Process ByteChunk chunk
  /// }
  /// ```
  ///
  /// - Parameters:
  ///   - bucket: The GCS bucket name.
  ///   - object: The GCS object name.
  ///   - options: Configuration options for the read operation.
  /// - Returns: A ``ReadObjectHandleProtocol`` providing access to the object's ``ReadObjectHandleProtocol/metadata`` and streaming ``ReadObjectHandleProtocol/body``.
  public func readObject(
    from bucket: String,
    object: String,
    options: ReadObjectOptions = .init()
  ) -> any ReadObjectHandleProtocol {
    let effectiveOptions = options.withDefaults(self.options.readObject)
    let resolvedAttemptTimeout =
      effectiveOptions.attemptTimeout ?? self.options.client.attemptTimeout
    let resolvedStallTimeout =
      effectiveOptions.stallTimeout ?? ReadObjectOptions.defaultStallTimeout
    return makeReadObjectHandle(
      from: bucket, object: object, effectiveOptions: effectiveOptions,
      attemptTimeout: resolvedAttemptTimeout, stallConfig: resolvedStallTimeout)
  }

  func readObject(
    from bucket: String, object: String, options: ReadObjectOptions,
    attemptTimeout: Duration?, stallConfig: TransferStallTimeout
  ) -> any ReadObjectHandleProtocol {
    makeReadObjectHandle(
      from: bucket, object: object, effectiveOptions: options.withDefaults(self.options.readObject),
      attemptTimeout: attemptTimeout, stallConfig: stallConfig)
  }

  private func makeReadObjectHandle(
    from bucket: String, object: String, effectiveOptions: ReadObjectOptions,
    attemptTimeout: Duration?, stallConfig: TransferStallTimeout
  ) -> any ReadObjectHandleProtocol {
    let resumeLoop = _ResumeLoop(
      resumePolicy: effectiveOptions.resumePolicy
        ?? StorageResumePolicy<ReadObjectDetails>.defaultPolicy,
      backoffPolicy: effectiveOptions.backoffPolicy ?? self.options.client.backoffPolicy,
      clock: self.clock
    )

    let coordinator = ReadObjectCoordinator(
      bucket: bucket,
      object: object,
      options: effectiveOptions,
      httpClient: inner,
      resumeLoop: resumeLoop,
      attemptTimeout: attemptTimeout,
      stallConfig: stallConfig,
      clock: self.clock,
      logger: self.options.client.logger
    )
    return ReadObjectHandle(coordinator: coordinator)
  }

  static func parseReadObjectMetadata(
    from headers: NIOHTTP1.HTTPHeaders,
    bucket: String,
    object: String
  ) throws -> ReadObjectMetadata {
    var metadata = ReadObjectMetadata()
    metadata.bucket = BucketName.formatResourceName(bucket)
    metadata.name = object

    if let contentRangeHeader = headers.first(name: "Content-Range") {
      let contentRange = try HttpContentRange.parse(contentRangeHeader)
      if let total = contentRange.totalSize {
        metadata.size = total
      }
    } else if let sizeStr = headers.first(name: "x-goog-stored-content-length")
      ?? headers.first(name: "Content-Length"),
      let size = UInt64(sizeStr)
    {
      metadata.size = size
    }

    if let storedLengthStr = headers.first(name: "x-goog-stored-content-length"),
      let storedLength = UInt64(storedLengthStr)
    {
      metadata.storedContentLength = storedLength
    }

    if let genStr = headers.first(name: "x-goog-generation"),
      let gen = Int64(genStr)
    {
      metadata.generation = gen
    }

    if let metaGenStr = headers.first(name: "x-goog-metageneration"),
      let metaGen = Int64(metaGenStr)
    {
      metadata.metageneration = metaGen
    }

    metadata.etag = headers.first(name: "ETag")
    metadata.contentType = headers.first(name: "Content-Type")
    metadata.contentEncoding = headers.first(name: "Content-Encoding")
    metadata.contentDisposition = headers.first(name: "Content-Disposition")
    metadata.storageClass = headers.first(name: "x-goog-storage-class")

    let (rawCrc, rawMd5) = extractExpectedChecksums(from: headers)
    var checksums = ObjectChecksums()
    var hasChecksums = false
    if let rawCrc, let val = crc32cFromBase64(rawCrc) {
      checksums.crc32C = val
      hasChecksums = true
    }
    if let rawMd5, let data = Data(base64Encoded: rawMd5), !data.isEmpty {
      checksums.md5Hash = data
      hasChecksums = true
    }
    if hasChecksums {
      metadata.checksums = checksums
    }

    if let dateStr = headers.first(name: "Last-Modified")
      ?? headers.first(name: "Date")
      ?? headers.first(name: "x-goog-date")
    {
      metadata.updateTime = parseHTTPDate(dateStr)
    }

    return metadata
  }

  static func extractExpectedChecksums(
    from headers: NIOHTTP1.HTTPHeaders
  ) -> (crc32c: String?, md5: String?) {
    var crc32c: String?
    var md5: String?
    if let hashHeader = headers.first(name: "x-goog-hash") {
      (crc32c, md5) = parseGoogHash(hashHeader)
    }
    if md5 == nil, let contentMd5 = headers.first(name: "Content-MD5") {
      md5 = contentMd5
    }
    return (crc32c, md5)
  }

  fileprivate static func parseGoogHash(_ headerValue: String) -> (crc32c: String?, md5: String?) {
    var crc32c: String?
    var md5: String?
    let parts = headerValue.split(separator: ",")
    for part in parts {
      let trimmed = part.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("crc32c=") {
        crc32c = String(trimmed.dropFirst("crc32c=".count))
      } else if trimmed.hasPrefix("md5=") {
        md5 = String(trimmed.dropFirst("md5=".count))
      }
    }
    return (crc32c, md5)
  }

  // Reuse a single DateFormatter for RFC 9110 IMF-fixdate headers (e.g.
  // "Fri, 07 Aug 2026 01:00:00 GMT") to avoid expensive per-call initialization. DateFormatter
  // conforms to Sendable and is internally synchronized once configured.
  private static let httpDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .iso8601)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter
  }()

  private static let validHTTPDateRange: Range<TimeInterval> = {
    let lower = TimeInterval(GoogleWKT.WKTTimestamp.minSeconds)
    let upper = TimeInterval(GoogleWKT.WKTTimestamp.maxSeconds) + 1.0
    return lower..<upper
  }()

  /// Parses an HTTP date header value into a ``GoogleWKT/WKTTimestamp``.
  ///
  /// Attempts RFC 9110 IMF-fixdate parsing first (rejecting dates outside the valid
  /// ``GoogleWKT/WKTTimestamp`` range rather than clamping), then falls back to
  /// ``GoogleWKT/WKTTimestamp/init(rfc3339:)`` for ISO 8601 / RFC 3339 strings without allocating
  /// an `ISO8601DateFormatter` or losing sub-millisecond precision.
  static func parseHTTPDate(_ string: String) -> GoogleWKT.WKTTimestamp? {
    if let date = httpDateFormatter.date(from: string) {
      guard validHTTPDateRange.contains(date.timeIntervalSince1970) else {
        return nil
      }
      return GoogleWKT.WKTTimestamp(date)
    }
    return GoogleWKT.WKTTimestamp(rfc3339: string)
  }

  /// Percent-encodes an object name for use as a single URL path segment.
  ///
  /// Throws `GoogleGax.RequestError.binding` if `object` is empty, `.`, or `..`. This is a URL
  /// path-construction check rather than service-side object validation: URL parsers resolve `.`
  /// and `..` as dot segments, and an empty name leaves the path ending in `/o/`. Unlike bucket
  /// IDs, object names may contain `/` and other special characters, which are percent-encoded
  /// using RFC 3986 unreserved rules (`ALPHA`, `DIGIT`, `-`, `.`, `_`, `~`) so the encoded value
  /// remains a single path segment.
  static func encodedObjectName(_ object: String) throws -> String {
    guard !object.isEmpty else {
      throw RequestError.binding(
        BindingError(paths: [
          PathMismatch(substitutions: [
            SubstitutionMismatch(fieldName: "object", problem: .unset)
          ])
        ])
      )
    }
    try GoogleGax._RoutingMatcher.validateSingleSegment(value: object, fieldName: "object")
    return GoogleGax._RoutingMatcher.encode(object)
  }
}

extension GoogleGax._HTTPClient {
  package func buildReadObjectRequest(
    bucket: String,
    object: String,
    options: ReadObjectOptions
  ) async throws -> GoogleGax._HTTPClientRequest {
    var queryItems = [URLQueryItem(name: "alt", value: "media")]

    if let generation = options.generation {
      queryItems.append(URLQueryItem(name: "generation", value: String(generation)))
    }
    if let preconditions = options.preconditions {
      queryItems.append(contentsOf: preconditions.queryItems)
    }

    let encodedBucket = try BucketName.encodedBucketID(bucket)
    let encodedObject = try StorageClient.encodedObjectName(object)
    var request = try await self.newRequest(
      percentEncodedPath: "/storage/v1/b/\(encodedBucket)/o/\(encodedObject)",
      query: queryItems,
      options: options.requestOptions)
    request.setMethod(.GET)

    if let rangeHeader = options.range?.headerValue {
      request.setHeader(name: "Range", value: rangeHeader)
    }

    if options.enableDecompressiveTranscoding != true {
      request.setHeader(name: "Accept-Encoding", value: "gzip")
    }

    request.applyCustomerSuppliedEncryptionHeaders(options.customerEncryptionKey)

    return request
  }
}

extension GoogleGax._HTTPClientRequest {
  package mutating func applyCustomerSuppliedEncryptionHeaders(
    _ key: CustomerEncryptionKeyOptions?
  ) {
    guard let key else { return }
    setHeader(name: "x-goog-encryption-algorithm", value: key.algorithm.rawValue)
    setHeader(name: "x-goog-encryption-key", value: key.keyBase64)
    setHeader(name: "x-goog-encryption-key-sha256", value: key.keyHashBase64)
  }
}
