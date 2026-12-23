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

import AsyncHTTPClient
import Foundation
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) import GoogleWKT
import struct Logging.Logger
import struct NIOCore.ByteBuffer
import NIOHTTP1

package enum ResumableUploadStatus: Sendable {
  case unknown
  case inprogress(UInt64)
  case done(Object)
}

extension StorageClient {
  fileprivate struct WriteTimeoutContext: Sendable {
    let attemptTimeout: Duration?
    let stallConfig: TransferStallTimeout
    let clock: any StorageClock
    let logger: Logger?
  }

  /// Core write method accepting any write object source.
  ///
  /// - Parameters:
  ///   - source: The write object source containing the data.
  ///   - bucket: The destination GCS bucket name.
  ///   - objectName: The destination GCS object name.
  ///   - options: Configuration options for the write operation.
  /// - Returns: The created `Object`.
  public func writeObject(
    _ source: some WriteObjectSource,
    to bucket: String,
    as objectName: String,
    options: WriteObjectOptions = .default
  ) async throws -> Object {
    let effectiveOptions = options.withDefaults(self.options.writeObject)
    let resolvedAttemptTimeout =
      effectiveOptions.attemptTimeout ?? self.options.client.attemptTimeout
    let resolvedStallTimeout =
      effectiveOptions.stallTimeout ?? WriteObjectOptions.defaultStallTimeout
    return try await writeObjectImpl(
      source, to: bucket, as: objectName, effectiveOptions: effectiveOptions,
      attemptTimeout: resolvedAttemptTimeout, stallConfig: resolvedStallTimeout)
  }

  func writeObject(
    _ source: some WriteObjectSource, to bucket: String, as objectName: String,
    options: WriteObjectOptions, attemptTimeout: Duration?, stallConfig: TransferStallTimeout
  ) async throws -> Object {
    try await writeObjectImpl(
      source, to: bucket, as: objectName,
      effectiveOptions: options.withDefaults(self.options.writeObject),
      attemptTimeout: attemptTimeout, stallConfig: stallConfig)
  }

  private func writeObjectImpl(
    _ source: some WriteObjectSource, to bucket: String, as objectName: String,
    effectiveOptions: WriteObjectOptions, attemptTimeout: Duration?,
    stallConfig: TransferStallTimeout
  ) async throws -> Object {
    let timeout = WriteTimeoutContext(
      attemptTimeout: attemptTimeout, stallConfig: stallConfig, clock: self.clock,
      logger: self.options.client.logger)
    let resumeLoop = _ResumeLoop(
      resumePolicy: effectiveOptions.resumePolicy
        ?? StorageResumePolicy<WriteObjectDetails>.defaultPolicy,
      backoffPolicy: effectiveOptions.backoffPolicy ?? self.options.client.backoffPolicy,
      clock: self.clock
    )
    let effectiveThreshold =
      effectiveOptions.resumableUploadThreshold
      ?? WriteObjectOptions.defaultResumableUploadThreshold
    let httpClient = self.inner

    var source = source

    do {
      // Determine if simple or resumable
      if let totalSize = source.totalSize, effectiveThreshold > 0,
        totalSize < UInt64(effectiveThreshold)
      {
        return try await Self.performSimpleUpload(
          httpClient: httpClient,
          source: &source,
          bucket: bucket,
          objectName: objectName,
          metadata: effectiveOptions.metadata,
          options: effectiveOptions,
          totalSize: totalSize,
          resumeLoop: resumeLoop,
          timeout: timeout
        )
      } else {
        return try await Self.continueStreamingUpload(
          httpClient: httpClient,
          source: &source,
          bucket: bucket,
          objectName: objectName,
          metadata: effectiveOptions.metadata,
          uploadId: nil,
          initialStatus: .inprogress(0),
          chunkSize: effectiveOptions.chunkSize ?? WriteObjectOptions.defaultChunkSize,
          totalSize: source.totalSize,
          options: effectiveOptions,
          resumeLoop: resumeLoop,
          timeout: timeout
        )
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as WriteObjectError {
      if case .sourceError(let underlying) = error, underlying is CancellationError {
        throw CancellationError()
      }
      throw error
    } catch let error as RequestError {
      throw WriteObjectError.requestError(error)
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }
  }

  /// Write method specialized for seekable write object sources.
  ///
  /// - Parameters:
  ///   - source: The seekable write object source containing the data.
  ///   - bucket: The destination GCS bucket name.
  ///   - objectName: The destination GCS object name.
  ///   - options: Configuration options for the write operation.
  /// - Returns: The created `Object`.
  public func writeObject(
    _ source: some SeekableWriteObjectSource,
    to bucket: String,
    as objectName: String,
    options: WriteObjectOptions = .default
  ) async throws -> Object {
    let effectiveOptions = options.withDefaults(self.options.writeObject)
    let resolvedAttemptTimeout =
      effectiveOptions.attemptTimeout ?? self.options.client.attemptTimeout
    let resolvedStallTimeout =
      effectiveOptions.stallTimeout ?? WriteObjectOptions.defaultStallTimeout
    return try await writeObjectImpl(
      source, to: bucket, as: objectName, effectiveOptions: effectiveOptions,
      attemptTimeout: resolvedAttemptTimeout, stallConfig: resolvedStallTimeout)
  }

  func writeObject(
    _ source: some SeekableWriteObjectSource, to bucket: String, as objectName: String,
    options: WriteObjectOptions, attemptTimeout: Duration?, stallConfig: TransferStallTimeout
  ) async throws -> Object {
    try await writeObjectImpl(
      source, to: bucket, as: objectName,
      effectiveOptions: options.withDefaults(self.options.writeObject),
      attemptTimeout: attemptTimeout, stallConfig: stallConfig)
  }

  private func writeObjectImpl(
    _ source: some SeekableWriteObjectSource, to bucket: String, as objectName: String,
    effectiveOptions: WriteObjectOptions, attemptTimeout: Duration?,
    stallConfig: TransferStallTimeout
  ) async throws -> Object {
    let timeout = WriteTimeoutContext(
      attemptTimeout: attemptTimeout, stallConfig: stallConfig, clock: self.clock,
      logger: self.options.client.logger)
    let resumeLoop = _ResumeLoop(
      resumePolicy: effectiveOptions.resumePolicy
        ?? StorageResumePolicy<WriteObjectDetails>.defaultPolicy,
      backoffPolicy: effectiveOptions.backoffPolicy ?? self.options.client.backoffPolicy,
      clock: self.clock
    )
    let effectiveThreshold =
      effectiveOptions.resumableUploadThreshold
      ?? WriteObjectOptions.defaultResumableUploadThreshold
    let httpClient = self.inner

    var source = source

    do {
      // Determine if simple or resumable
      if let totalSize = source.totalSize, effectiveThreshold > 0,
        totalSize < UInt64(effectiveThreshold)
      {
        return try await Self.performSimpleUpload(
          httpClient: httpClient,
          source: &source,
          bucket: bucket,
          objectName: objectName,
          metadata: effectiveOptions.metadata,
          options: effectiveOptions,
          totalSize: totalSize,
          resumeLoop: resumeLoop,
          timeout: timeout
        )
      } else {
        return try await Self.continueResumableSeekableUpload(
          httpClient: httpClient,
          source: &source,
          bucket: bucket,
          objectName: objectName,
          metadata: effectiveOptions.metadata,
          uploadId: nil,
          initialStatus: .inprogress(0),
          chunkSize: effectiveOptions.chunkSize,
          totalSize: source.totalSize,
          options: effectiveOptions,
          resumeLoop: resumeLoop,
          timeout: timeout
        )
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as WriteObjectError {
      if case .sourceError(let underlying) = error, underlying is CancellationError {
        throw CancellationError()
      }
      throw error
    } catch let error as RequestError {
      throw WriteObjectError.requestError(error)
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }
  }

  fileprivate static func executeControlRequest(
    timeout ctx: WriteTimeoutContext,
    remainingTime: Duration?,
    buildRequest: () async throws -> GoogleGax._HTTPClientRequest
  ) async throws -> _HTTPClientResponse {
    if let remainingTime, remainingTime <= .zero {
      throw RequestError.exhausted(.elapsedTime(underlyingError: nil))
    }
    let base: Duration =
      ctx.attemptTimeout
      ?? (ctx.stallConfig.isEnabled ? ctx.stallConfig.timeout : unboundedExecuteTimeout)
    let timeout = remainingTime.map { max(.zero, min(base, $0)) } ?? max(.zero, base)
    let reporter = AttemptConnectionReporter()
    let attemptStart = ctx.clock.now()
    do {
      return try await StorageAttemptContext.$current.withValue(reporter) {
        let request = try await buildRequest()
        return try await request.execute(timeout: timeout)
      }
    } catch {
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      if let uploadError = error as? WriteObjectError { throw uploadError }
      if let httpError = error as? HTTPClientError, httpError == .deadlineExceeded {
        if let remainingTime, remainingTime - (ctx.clock.now() - attemptStart) <= .zero {
          throw RequestError.exhausted(.elapsedTime(underlyingError: .io(httpError)))
        }
        reporter.reportStall()
        throw RequestError.io(httpError)
      }
      throw (error as? RequestError) ?? .io(error)
    }
  }

  fileprivate static func executeMonitoredUpload<Body: AsyncSequence & Sendable>(
    body: Body,
    totalBodyBytes: UInt64,
    stallDetector: inout StallDetector,
    timeout ctx: WriteTimeoutContext,
    remainingTime: Duration?,
    buildRequest: @escaping @Sendable () async throws -> GoogleGax._HTTPClientRequest
  ) async throws -> _HTTPClientResponse where Body.Element == ByteBuffer {
    if let remainingTime, remainingTime <= .zero {
      throw RequestError.exhausted(.elapsedTime(underlyingError: nil))
    }
    let executeTimeout =
      remainingTime.map { max(.zero, min(unboundedExecuteTimeout, $0)) } ?? unboundedExecuteTimeout
    let reporter = AttemptConnectionReporter()
    let attemptStart = ctx.clock.now()
    do {
      if !ctx.stallConfig.isEnabled {
        let sendRaw: @Sendable () async throws -> _HTTPClientResponse = {
          try await StorageAttemptContext.$current.withValue(reporter) {
            var request = try await buildRequest()
            request.setBody(stream: body, length: Int64(totalBodyBytes))
            return try await request.execute(timeout: executeTimeout)
          }
        }
        guard remainingTime != nil else { return try await sendRaw() }
        let monitor = UploadStallMonitor(
          stallDetector: stallDetector, totalBodyBytes: totalBodyBytes, clock: ctx.clock)
        return try await withUploadStallWatchdog(
          monitor: monitor, remainingTime: remainingTime, clock: ctx.clock, operation: sendRaw)
      }
      let monitor = UploadStallMonitor(
        stallDetector: stallDetector, totalBodyBytes: totalBodyBytes, clock: ctx.clock)
      let trackedBody = ProgressTrackedUploadBody(body, monitor: monitor)
      let response = try await withUploadStallWatchdog(
        monitor: monitor, remainingTime: remainingTime, clock: ctx.clock
      ) {
        try await StorageAttemptContext.$current.withValue(reporter) {
          var request = try await buildRequest()
          request.setBody(stream: trackedBody, length: Int64(totalBodyBytes))
          return try await request.execute(timeout: executeTimeout)
        }
      }
      stallDetector = monitor.snapshotStallDetector()
      return response
    } catch {
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      if let uploadError = error as? WriteObjectError { throw uploadError }
      if let stallError = error as? TransferStalledError {
        if let remainingTime, remainingTime - (ctx.clock.now() - attemptStart) <= .zero {
          throw RequestError.exhausted(.elapsedTime(underlyingError: nil))
        }
        logTransferStall(logger: ctx.logger, phase: "write", error: stallError)
        reporter.reportStall()
        throw RequestError.io(stallError)
      }
      if let httpError = error as? HTTPClientError, httpError == .deadlineExceeded {
        if let remainingTime, remainingTime - (ctx.clock.now() - attemptStart) <= .zero {
          throw RequestError.exhausted(.elapsedTime(underlyingError: .io(httpError)))
        }
        reporter.reportStall()
        throw RequestError.io(httpError)
      }
      throw (error as? RequestError) ?? .io(error)
    }
  }

  fileprivate static func performSimpleUpload<S: WriteObjectSource>(
    httpClient: GoogleGax._HTTPClient,
    source: inout S,
    bucket: String,
    objectName: String,
    metadata: WriteObjectMetadata?,
    options: WriteObjectOptions,
    totalSize: UInt64,
    resumeLoop: _ResumeLoop<WriteObjectDetails>,
    timeout: WriteTimeoutContext
  ) async throws -> Object {
    let encodedBucket = try BucketName.encodedBucketID(bucket)
    let queryItems = buildUploadQueryItems(
      uploadType: "multipart",
      objectName: objectName,
      options: options
    )

    let boundary = "Boundary-\(UUID().uuidString)"
    let metadataJson = try GoogleWKT._ProtoJSONEncoder().encode(metadata ?? WriteObjectMetadata())
    let dataPartContentType = metadata?.contentType ?? "application/octet-stream"
    let prepared =
      try await MultipartUploadStream.prepare(
        source: source,
        boundary: boundary,
        metadataJson: metadataJson,
        contentType: dataPartContentType,
        totalSize: totalSize,
        options: options.checksums ?? .default
      )
    var stream = prepared.stream
    let checksum = prepared.checksum

    let requestOptions = resolveStorageIdempotency(
      isIdempotent: options.isConditionallyIdempotent,
      isMutating: true,
      options: options.requestOptions.with { $0.idempotent = options.idempotent }
    )
    let resumeState = ResumeState(
      details: WriteObjectDetails(bytesWritten: 0, totalBytes: totalSize),
      start: timeout.clock.now(),
      idempotent: requestOptions.idempotent ?? false
    )
    return try await resumeLoop.run(state: resumeState) { remainingTime in
      try await stream.rewind()
      let currentStream = stream
      var detector = StallDetector(config: timeout.stallConfig)
      let response = try await executeMonitoredUpload(
        body: currentStream, totalBodyBytes: currentStream.bodyLength, stallDetector: &detector,
        timeout: timeout, remainingTime: remainingTime
      ) {
        var request = try await httpClient.newRequest(
          percentEncodedPath: "/upload/storage/v1/b/\(encodedBucket)/o", query: queryItems,
          options: requestOptions)
        request.setMethod(.POST)
        if let checksum = checksum {
          request.setHeader(name: "x-goog-hash", value: checksum)
        }
        request.applyCustomerSuppliedEncryptionHeaders(options.customerEncryptionKey)
        request.setHeader(name: "Content-Type", value: "multipart/related; boundary=\(boundary)")
        return request
      }
      return try await handleObjectResponse(response: response)
    }
  }

  fileprivate static func startResumableSession(
    httpClient: GoogleGax._HTTPClient,
    bucket: String,
    objectName: String,
    metadata: WriteObjectMetadata?,
    options: WriteObjectOptions,
    requestOptions: RequestOptions,
    timeout: WriteTimeoutContext,
    remainingTime: Duration?
  ) async throws -> String {
    let startResponse = try await executeControlRequest(
      timeout: timeout, remainingTime: remainingTime
    ) {
      try await buildStartResumableUploadRequest(
        httpClient: httpClient, bucket: bucket, objectName: objectName, metadata: metadata,
        options: options, requestOptions: requestOptions)
    }
    let statusCode = Int(startResponse.status.code)
    guard statusCode == 200,
      let location = startResponse.headers.first(name: "Location")
    else {
      if startResponse.isError() {
        throw await startResponse.decodeError()
      }
      let startData = try await startResponse.data()
      throw WriteObjectError.unexpectedServerResponse(
        statusCode: statusCode,
        message: String(data: startData, encoding: .utf8) ?? "")
    }
    // We need to drain the data in the response to release the underlying resources. We can ignore
    // any errors because the the information we wanted is already captured.
    await startResponse.drain()
    return location
  }

  fileprivate static func queryUploadStatus(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    options: WriteObjectOptions,
    timeout: WriteTimeoutContext,
    remainingTime: Duration?
  ) async throws -> (status: ResumableUploadStatus, crc32cSeed: UInt32?) {
    let queryResponse = try await executeControlRequest(
      timeout: timeout, remainingTime: remainingTime
    ) {
      try await buildQueryResumableUploadRequest(
        httpClient: httpClient, uploadId: uploadId, options: options)
    }

    let statusCode = Int(queryResponse.status.code)
    if statusCode == 200 || statusCode == 201 {
      let object = try await handleObjectResponse(response: queryResponse)
      return (.done(object), nil)
    } else if statusCode == 308 {
      if hasDisallowedRedirectLocation(httpClient: httpClient, headers: queryResponse.headers) {
        throw await queryResponse.decodeError()
      }
      let queryStatus = try parseResumableUploadQueryStatus(from: queryResponse.headers)
      // We need to drain the data in the response to release the underlying resources. We can ignore
      // any errors because the the information we wanted is already captured.
      await queryResponse.drain()
      return (.inprogress(queryStatus.nextOffset), queryStatus.crc32cSeed)
    } else if queryResponse.isError() {
      throw await queryResponse.decodeError()
    } else {
      let queryData = try await queryResponse.data()
      throw WriteObjectError.unexpectedServerResponse(
        statusCode: statusCode,
        message: String(data: queryData, encoding: .utf8) ?? "")
    }
  }

  fileprivate static func sendChunk(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    data: ByteChunk,
    offset: UInt64,
    totalSize: UInt64?,
    options: WriteObjectOptions,
    checksum: String?,
    stallDetector: inout StallDetector,
    timeout: WriteTimeoutContext,
    remainingTime: Duration?
  ) async throws -> (status: ResumableUploadStatus, crc32cSeed: UInt32?) {
    let uploadResponse: _HTTPClientResponse
    if data.isEmpty {
      uploadResponse = try await executeControlRequest(
        timeout: timeout, remainingTime: remainingTime
      ) {
        try await buildUploadChunkRequest(
          httpClient: httpClient, uploadId: uploadId, data: data, offset: offset,
          totalSize: totalSize, options: options, checksum: checksum)
      }
    } else {
      let body = SingleByteBufferSequence(buffer: data.byteBuffer)
      uploadResponse = try await executeMonitoredUpload(
        body: body, totalBodyBytes: UInt64(data.count), stallDetector: &stallDetector,
        timeout: timeout, remainingTime: remainingTime
      ) {
        try await buildUploadChunkRequest(
          httpClient: httpClient, uploadId: uploadId, data: data, offset: offset,
          totalSize: totalSize, options: options, checksum: checksum, includeBody: false)
      }
    }

    let statusCode = Int(uploadResponse.status.code)
    if statusCode == 200 || statusCode == 201 {
      let object = try await handleObjectResponse(response: uploadResponse)
      return (.done(object), nil)
    } else if statusCode == 308 {
      if hasDisallowedRedirectLocation(httpClient: httpClient, headers: uploadResponse.headers) {
        throw await uploadResponse.decodeError()
      }
      let chunkEnd = offset + UInt64(data.count)
      let queryStatus = try parseResumableUploadQueryStatus(
        from: uploadResponse.headers,
        defaultOffset: chunkEnd
      )
      guard queryStatus.nextOffset >= offset && queryStatus.nextOffset <= chunkEnd else {
        await uploadResponse.drain()
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: statusCode,
          message:
            "Server reported committed offset \(queryStatus.nextOffset) outside chunk range [\(offset), \(chunkEnd)]"
        )
      }
      // Reject a 308 on an empty finalization PUT, a Range-less 308 on a finalizing chunk (which
      // indicates an RFC 7538 308 Permanent Redirect rather than a partial commit), or a
      // zero-progress 308 on a non-empty chunk so intermediary 308 responses cannot spin the
      // upload loop indefinitely.
      let isRangelessFinalizing308 =
        totalSize.map {
          chunkEnd >= $0 && uploadResponse.headers.first(name: "Range") == nil
        } ?? false
      if data.isEmpty || isRangelessFinalizing308 || queryStatus.nextOffset == offset {
        await uploadResponse.drain()
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: statusCode,
          message:
            "Server returned HTTP 308 without advancing or finalizing upload at offset \(offset)"
        )
      }
      // We need to drain the data in the response to release the underlying resources. We can ignore
      // any errors because the the information we wanted is already captured.
      await uploadResponse.drain()
      return (.inprogress(queryStatus.nextOffset), queryStatus.crc32cSeed)
    } else if uploadResponse.isError() {
      throw await uploadResponse.decodeError()
    } else {
      let uploadData = try await uploadResponse.data()
      throw WriteObjectError.unexpectedServerResponse(
        statusCode: statusCode,
        message: String(data: uploadData, encoding: .utf8) ?? ""
      )
    }
  }

  fileprivate static func sendNextChunk<S: WriteObjectSource>(
    httpClient: GoogleGax._HTTPClient,
    checksummedSource: inout ChecksummedSource<S>,
    uploadId: String,
    committedBytes: UInt64,
    chunkSize: Int,
    totalSize: UInt64?,
    options: WriteObjectOptions,
    maxBytesSent: inout UInt64,
    stallDetector: inout StallDetector,
    timeout: WriteTimeoutContext,
    remainingTime: Duration?
  ) async throws -> (status: ResumableUploadStatus, crc32cSeed: UInt32?) {
    let chunkInfo = try await checksummedSource.readChunk(maxBytes: chunkSize)
    let chunk: ByteChunk
    let effectiveTotalSize: UInt64?
    let checksum: String?

    if let chunkInfo = chunkInfo, !chunkInfo.data.isEmpty {
      chunk = chunkInfo.data
      let isLast = chunkInfo.isLast
      checksum = isLast ? chunkInfo.checksum : nil
      effectiveTotalSize =
        (isLast && totalSize == nil) ? (committedBytes + UInt64(chunk.count)) : totalSize
    } else {
      chunk = ByteChunk()
      effectiveTotalSize = totalSize ?? committedBytes
      checksum = checksummedSource.finalizeChecksum()
    }
    let chunkEnd = committedBytes + UInt64(chunk.count)
    maxBytesSent = max(maxBytesSent, chunkEnd)

    return try await sendChunk(
      httpClient: httpClient,
      uploadId: uploadId,
      data: chunk,
      offset: committedBytes,
      totalSize: effectiveTotalSize,
      options: options,
      checksum: checksum,
      stallDetector: &stallDetector,
      timeout: timeout,
      remainingTime: remainingTime
    )
  }

  fileprivate static func sendStreamAttempt<S: SeekableWriteObjectSource>(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    source: ChecksummedSource<S>,
    offset: UInt64,
    totalSize: UInt64,
    options: WriteObjectOptions,
    stallDetector: inout StallDetector,
    timeout: WriteTimeoutContext,
    remainingTime: Duration?
  ) async throws -> (status: ResumableUploadStatus, crc32cSeed: UInt32?) {
    let contentLength = totalSize > offset ? totalSize - offset : 0
    var streamSource = source
    streamSource.configureStream(bytesToRead: contentLength, chunkSize: defaultStreamChunkSize)
    let uploadResponse = try await executeMonitoredUpload(
      body: streamSource, totalBodyBytes: contentLength, stallDetector: &stallDetector,
      timeout: timeout, remainingTime: remainingTime
    ) {
      try await buildUploadStreamRequest(
        httpClient: httpClient, uploadId: uploadId, offset: offset, totalSize: totalSize,
        options: options)
    }

    let statusCode = Int(uploadResponse.status.code)
    if statusCode == 200 || statusCode == 201 {
      let object = try await handleObjectResponse(response: uploadResponse)
      try source.validate(object: object)
      return (.done(object), nil)
    } else if statusCode == 308 {
      if hasDisallowedRedirectLocation(httpClient: httpClient, headers: uploadResponse.headers) {
        throw await uploadResponse.decodeError()
      }
      let queryStatus = try parseResumableUploadQueryStatus(from: uploadResponse.headers)
      guard queryStatus.nextOffset > offset && queryStatus.nextOffset <= totalSize else {
        await uploadResponse.drain()
        throw WriteObjectError.unexpectedServerResponse(
          statusCode: statusCode,
          message:
            "Server returned HTTP 308 without advancing stream upload (reported offset \(queryStatus.nextOffset), expected (\(offset), \(totalSize)])"
        )
      }
      await uploadResponse.drain()
      return (.inprogress(queryStatus.nextOffset), queryStatus.crc32cSeed)
    } else if uploadResponse.isError() {
      throw await uploadResponse.decodeError()
    } else {
      let uploadData = try await uploadResponse.data()
      throw WriteObjectError.unexpectedServerResponse(
        statusCode: statusCode,
        message: String(data: uploadData, encoding: .utf8) ?? ""
      )
    }
  }

  private struct PendingChunk {
    var data: ByteChunk
    let isLast: Bool
    let checksum: String?
    var chunkStartOffset: UInt64
    let effectiveTotalSize: UInt64?
  }

  /// Returns the existing resumable upload session URI, or starts a new session through
  /// `resumeLoop`, validates the returned `Location` URI against `httpClient`'s endpoint and
  /// universe domain, and records it in `currentUploadId`.
  ///
  /// - Throws: `RequestError.badURL` (surfaced by `writeObject` as
  ///   `WriteObjectError.requestError(.badURL(...))`) if the server's `Location` header fails
  ///   endpoint or universe domain validation, or any `WriteObjectError` / `RequestError` from
  ///   starting the session.
  fileprivate static func ensureUploadSession(
    currentUploadId: inout String?,
    httpClient: GoogleGax._HTTPClient,
    bucket: String?,
    objectName: String?,
    metadata: WriteObjectMetadata?,
    options: WriteObjectOptions,
    resumeLoop: _ResumeLoop<WriteObjectDetails>,
    resumeState: inout ResumeState<WriteObjectDetails>,
    timeout: WriteTimeoutContext
  ) async throws -> String {
    if let id = currentUploadId {
      return id
    }
    guard let bucket = bucket, let objectName = objectName else {
      throw WriteObjectError.internalError(
        "Missing bucket or object name to start resumable upload")
    }
    // Validate the destination bucket path segment upfront before entering `resumeLoop` (which
    // would otherwise retry `RequestError.binding` under unconstrained policies such as
    // `AlwaysResume`).
    _ = try BucketName.encodedBucketID(bucket)
    // Resumable uploads are always treated as idempotent (regardless of preconditions or
    // `options.idempotent`), so stamp the deduplication token once before the retry loop to
    // ensure every attempt at creating the session reuses the same `x-goog-gcs-idempotency-token`.
    let requestOptions = addIdempotencyToken(options.requestOptions)
    let location = try await resumeLoop.run(state: &resumeState) { remainingTime in
      try await startResumableSession(
        httpClient: httpClient,
        bucket: bucket,
        objectName: objectName,
        metadata: metadata,
        options: options,
        requestOptions: requestOptions,
        timeout: timeout,
        remainingTime: remainingTime
      )
    }
    // Validate the session URI upfront before reading/seeking `source` or entering the chunk/status
    // `resumeLoop` (which would otherwise treat `RequestError.badURL` as retryable under policies
    // such as `AlwaysResume`). Throws `RequestError.badURL(location)`, mapped to
    // `WriteObjectError.requestError(.badURL(location))` by `writeObject`.
    try httpClient.validateRequestURI(location)
    currentUploadId = location
    return location
  }

  /// Queries the server for the current progress of a resumable upload and validates the
  /// reported committed byte offset against `maxBytesSent` and `lastCommittedBytes`.
  ///
  /// When recovering an externally resumed session (`isResumedSession == true`), the server's
  /// first reported offset initializes `maxBytesSent` and `lastCommittedBytes`. On subsequent
  /// status queries, throws `.unexpectedServerResponse` if the server reports an offset ahead
  /// of `maxBytesSent` or behind `lastCommittedBytes`.
  fileprivate static func recoverUploadStatus(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    options: WriteObjectOptions,
    isResumedSession: inout Bool,
    maxBytesSent: inout UInt64,
    lastCommittedBytes: inout UInt64,
    timeout: WriteTimeoutContext,
    remainingTime: Duration?
  ) async throws -> (status: ResumableUploadStatus, crc32cSeed: UInt32?) {
    let queryResult = try await queryUploadStatus(
      httpClient: httpClient, uploadId: uploadId, options: options,
      timeout: timeout, remainingTime: remainingTime)
    if case .inprogress(let committedBytes) = queryResult.status {
      if isResumedSession {
        maxBytesSent = committedBytes
        lastCommittedBytes = committedBytes
        isResumedSession = false
      } else {
        guard committedBytes <= maxBytesSent else {
          throw WriteObjectError.unexpectedServerResponse(
            statusCode: 308,
            message:
              "Server reported committed offset \(committedBytes) exceeding bytes sent (\(maxBytesSent))"
          )
        }
        guard committedBytes >= lastCommittedBytes else {
          throw WriteObjectError.unexpectedServerResponse(
            statusCode: 308,
            message:
              "Server reported committed offset \(committedBytes) prior to last committed offset (\(lastCommittedBytes))"
          )
        }
        lastCommittedBytes = committedBytes
      }
    }
    return queryResult
  }

  /// Advances `resumeState.details.bytesWritten` and notifies `resumeLoop` when the server
  /// acknowledges newly committed bytes.
  fileprivate static func recordUploadProgress(
    committedBytes: UInt64,
    resumeLoop: _ResumeLoop<WriteObjectDetails>,
    resumeState: inout ResumeState<WriteObjectDetails>
  ) {
    if committedBytes > resumeState.details.bytesWritten {
      resumeState.details.bytesWritten = committedBytes
      resumeLoop.onProgress(state: &resumeState)
    }
  }

  fileprivate static func continueStreamingUpload<S: WriteObjectSource>(
    httpClient: GoogleGax._HTTPClient,
    source: inout S,
    bucket: String? = nil,
    objectName: String? = nil,
    metadata: WriteObjectMetadata? = nil,
    uploadId: String?,
    initialStatus: ResumableUploadStatus,
    chunkSize: Int,
    totalSize: UInt64?,
    options: WriteObjectOptions,
    resumeLoop: _ResumeLoop<WriteObjectDetails>,
    timeout: WriteTimeoutContext
  ) async throws -> Object {
    var uploadStatus = initialStatus
    var currentUploadId = uploadId
    // Non-seekable streaming uploads always read sequentially from byte 0, so checksum
    // calculators can be initialized upfront and fed every chunk in order.
    var checksummedSource = ChecksummedSource(
      source: source, options: options.checksums ?? .default)
    var pendingChunk: PendingChunk? = nil
    var sourceBytesRead: UInt64 = 0
    let initialBytes: UInt64
    var isResumedSession = false
    if case .inprogress(let b) = initialStatus {
      initialBytes = b
    } else {
      initialBytes = 0
      isResumedSession = true
    }
    var maxBytesSent = initialBytes
    // Track the highest committed offset (`pendingChunk?.chunkStartOffset ?? sourceBytesRead`)
    // so `recoverUploadStatus` can reject server-reported offset rewinds consistently across
    // seekable and non-seekable uploads.
    var lastCommittedBytes = initialBytes
    var stallDetector = StallDetector(config: timeout.stallConfig)
    var resumeState = ResumeState(
      details: WriteObjectDetails(
        bytesWritten: initialBytes,
        totalBytes: totalSize
      ),
      start: timeout.clock.now()
    )

    while true {
      let activeUploadId = try await ensureUploadSession(
        currentUploadId: &currentUploadId,
        httpClient: httpClient,
        bucket: bucket,
        objectName: objectName,
        metadata: metadata,
        options: options,
        resumeLoop: resumeLoop,
        resumeState: &resumeState,
        timeout: timeout
      )

      if case .unknown = uploadStatus {
        do {
          let queryResult = try await recoverUploadStatus(
            httpClient: httpClient,
            uploadId: activeUploadId,
            options: options,
            isResumedSession: &isResumedSession,
            maxBytesSent: &maxBytesSent,
            lastCommittedBytes: &lastCommittedBytes,
            timeout: timeout,
            remainingTime: resumeLoop.remainingTime(state: resumeState)
          )
          uploadStatus = queryResult.status
        } catch {
          try await resumeLoop.handleError(state: &resumeState, error: error)
          continue
        }
      }

      switch uploadStatus {
      case .unknown:
        throw WriteObjectError.internalError("queryUploadStatus returned unknown status")
      case .done(let object):
        return object
      case .inprogress(let committedBytes):
        if let total = totalSize, committedBytes > total {
          throw WriteObjectError.sourceError(
            WriteObjectSourceError.offsetOutOfBounds(offset: committedBytes, size: total))
        }

        // Reconcile the server's committed offset with the buffered in-flight chunk (if any)
        // or the current stream read position. Because `source` is not seekable, we can only
        // resume from offsets still buffered in `pendingChunk` or equal to `sourceBytesRead`
        // (which is 0 on the initial iteration, rejecting any non-zero initial offset).
        if var pending = pendingChunk {
          let chunkStart = pending.chunkStartOffset
          let chunkEnd = chunkStart + UInt64(pending.data.count)

          if committedBytes < chunkStart {
            throw WriteObjectError.internalError(
              "Cannot resume non-seekable source at offset \(committedBytes); expected at least \(chunkStart)"
            )
          } else if committedBytes > chunkEnd {
            throw WriteObjectError.internalError(
              "Cannot resume non-seekable source at offset \(committedBytes); expected at most \(chunkEnd)"
            )
          } else if pending.data.isEmpty {
            // An empty chunk was sent to finalize the upload. Keep pendingChunk to retry if needed.
          } else if committedBytes == chunkEnd {
            pendingChunk = nil
          } else {
            let consumed = Int(committedBytes - chunkStart)
            if consumed > 0 {
              pending.data = pending.data.subdata(in: consumed..<pending.data.count)
              pending.chunkStartOffset = committedBytes
              pendingChunk = pending
            }
          }
        } else if committedBytes != sourceBytesRead {
          throw WriteObjectError.internalError(
            "Cannot resume non-seekable source at offset \(committedBytes); expected \(sourceBytesRead)"
          )
        }

        recordUploadProgress(
          committedBytes: committedBytes,
          resumeLoop: resumeLoop,
          resumeState: &resumeState
        )

        // Reuse the buffered chunk when retrying an uncommitted or partially committed send;
        // otherwise read the next chunk from `checksummedSource` and retain it in `pendingChunk`
        // until the server acknowledges all of its bytes.
        let chunkToSend: PendingChunk
        if let existingChunk = pendingChunk {
          chunkToSend = existingChunk
        } else {
          let chunkInfo = try await checksummedSource.readChunk(maxBytes: chunkSize)
          let chunk: ByteChunk
          let isLast: Bool
          let checksum: String?
          let effectiveTotalSize: UInt64?

          if let chunkInfo = chunkInfo, !chunkInfo.data.isEmpty {
            chunk = chunkInfo.data
            isLast = chunkInfo.isLast
            checksum = isLast ? chunkInfo.checksum : nil
            effectiveTotalSize =
              (isLast && totalSize == nil) ? (sourceBytesRead + UInt64(chunk.count)) : totalSize
          } else {
            chunk = ByteChunk()
            isLast = true
            effectiveTotalSize = totalSize ?? sourceBytesRead
            checksum = checksummedSource.finalizeChecksum()
          }

          let newChunk = PendingChunk(
            data: chunk,
            isLast: isLast,
            checksum: checksum,
            chunkStartOffset: sourceBytesRead,
            effectiveTotalSize: effectiveTotalSize
          )
          pendingChunk = newChunk
          chunkToSend = newChunk
          sourceBytesRead += UInt64(chunk.count)
        }

        let chunkEnd = chunkToSend.chunkStartOffset + UInt64(chunkToSend.data.count)
        maxBytesSent = max(maxBytesSent, chunkEnd)

        uploadStatus = .unknown
        let chunkResult: (status: ResumableUploadStatus, crc32cSeed: UInt32?)
        do {
          chunkResult = try await sendChunk(
            httpClient: httpClient,
            uploadId: activeUploadId,
            data: chunkToSend.data,
            offset: chunkToSend.chunkStartOffset,
            totalSize: chunkToSend.effectiveTotalSize,
            options: options,
            checksum: chunkToSend.checksum,
            stallDetector: &stallDetector,
            timeout: timeout,
            remainingTime: resumeLoop.remainingTime(state: resumeState)
          )
        } catch {
          try await resumeLoop.handleError(state: &resumeState, error: error)
          stallDetector.reset()
          continue
        }

        if case .done(let object) = chunkResult.status {
          return object
        }
        uploadStatus = chunkResult.status
        if case .inprogress(let nextBytes) = chunkResult.status {
          lastCommittedBytes = nextBytes
          let chunkStart = chunkToSend.chunkStartOffset
          let chunkEnd = chunkStart + UInt64(chunkToSend.data.count)

          if chunkToSend.data.isEmpty {
            // Empty finalization chunk that didn't complete (308 response).
          } else if nextBytes >= chunkEnd {
            pendingChunk = nil
          } else if nextBytes > chunkStart {
            let consumed = Int(nextBytes - chunkStart)
            var pending = chunkToSend
            pending.data = pending.data.subdata(in: consumed..<pending.data.count)
            pending.chunkStartOffset = nextBytes
            pendingChunk = pending
          }

          recordUploadProgress(
            committedBytes: nextBytes,
            resumeLoop: resumeLoop,
            resumeState: &resumeState
          )
        }
      }
    }
  }

  fileprivate static func prepareChecksummedSource<S: SeekableWriteObjectSource>(
    existing: inout ChecksummedSource<S>?,
    source: S,
    options: WriteObjectOptions,
    crc32cSeed: UInt32?,
    committedBytes: UInt64
  ) async throws -> ChecksummedSource<S> {
    var cs =
      existing
      ?? ChecksummedSource(source: source, options: options.checksums ?? .default)
    if let seed = crc32cSeed {
      cs.seedCRC32C(seed: seed, bytesHashed: committedBytes)
    }
    try await cs.seek(to: committedBytes)
    existing = cs
    return cs
  }

  fileprivate static func continueResumableSeekableUpload<S: SeekableWriteObjectSource>(
    httpClient: GoogleGax._HTTPClient,
    source: inout S,
    bucket: String? = nil,
    objectName: String? = nil,
    metadata: WriteObjectMetadata? = nil,
    uploadId: String?,
    initialStatus: ResumableUploadStatus,
    initialCrc32cSeed: UInt32? = nil,
    chunkSize: Int?,
    totalSize: UInt64?,
    options: WriteObjectOptions,
    resumeLoop: _ResumeLoop<WriteObjectDetails>,
    timeout: WriteTimeoutContext
  ) async throws -> Object {
    var options = options
    var uploadStatus = initialStatus
    var currentUploadId = uploadId
    var crc32cSeed = initialCrc32cSeed
    var checksummedSource: ChecksummedSource<S>? = nil
    let initialBytes: UInt64
    var isResumedSession = false
    if case .inprogress(let b) = initialStatus {
      initialBytes = b
    } else {
      initialBytes = 0
      isResumedSession = true
    }
    var maxBytesSent = initialBytes
    var lastCommittedBytes = initialBytes
    var stallDetector = StallDetector(config: timeout.stallConfig)
    var resumeState = ResumeState(
      details: WriteObjectDetails(
        bytesWritten: initialBytes,
        totalBytes: totalSize
      ),
      start: timeout.clock.now()
    )

    while true {
      let activeUploadId = try await ensureUploadSession(
        currentUploadId: &currentUploadId,
        httpClient: httpClient,
        bucket: bucket,
        objectName: objectName,
        metadata: metadata,
        options: options,
        resumeLoop: resumeLoop,
        resumeState: &resumeState,
        timeout: timeout
      )

      if case .unknown = uploadStatus {
        do {
          let queryResult = try await recoverUploadStatus(
            httpClient: httpClient,
            uploadId: activeUploadId,
            options: options,
            isResumedSession: &isResumedSession,
            maxBytesSent: &maxBytesSent,
            lastCommittedBytes: &lastCommittedBytes,
            timeout: timeout,
            remainingTime: resumeLoop.remainingTime(state: resumeState)
          )
          uploadStatus = queryResult.status
          crc32cSeed = queryResult.crc32cSeed
          if case .inprogress(let committedBytes) = uploadStatus {
            recordUploadProgress(
              committedBytes: committedBytes,
              resumeLoop: resumeLoop,
              resumeState: &resumeState
            )
          }
        } catch {
          try await resumeLoop.handleError(state: &resumeState, error: error)
          continue
        }
      }

      switch uploadStatus {
      case .unknown:
        throw WriteObjectError.internalError("queryUploadStatus returned unknown status")
      case .done(let object):
        return object
      case .inprogress(let committedBytes):
        if let total = totalSize, committedBytes > total {
          throw WriteObjectError.sourceError(
            WriteObjectSourceError.offsetOutOfBounds(offset: committedBytes, size: total))
        }
        if committedBytes > 0 && options.checksums?.md5 == .auto {
          options.checksums?.md5 = nil
        }

        uploadStatus = .unknown
        var cs = try await prepareChecksummedSource(
          existing: &checksummedSource,
          source: source,
          options: options,
          crc32cSeed: crc32cSeed,
          committedBytes: committedBytes
        )
        let uploadResult: (status: ResumableUploadStatus, crc32cSeed: UInt32?)
        do {
          if chunkSize == nil, let total = totalSize {
            if committedBytes == total {
              uploadResult = try await sendChunk(
                httpClient: httpClient,
                uploadId: activeUploadId,
                data: ByteChunk(),
                offset: committedBytes,
                totalSize: total,
                options: options,
                checksum: cs.finalizeChecksum(),
                stallDetector: &stallDetector,
                timeout: timeout,
                remainingTime: resumeLoop.remainingTime(state: resumeState)
              )
            } else {
              maxBytesSent = max(maxBytesSent, total)
              uploadResult = try await sendStreamAttempt(
                httpClient: httpClient,
                uploadId: activeUploadId,
                source: cs,
                offset: committedBytes,
                totalSize: total,
                options: options,
                stallDetector: &stallDetector,
                timeout: timeout,
                remainingTime: resumeLoop.remainingTime(state: resumeState)
              )
            }
          } else {
            let effectiveChunkSize = chunkSize ?? WriteObjectOptions.defaultChunkSize
            uploadResult = try await sendNextChunk(
              httpClient: httpClient,
              checksummedSource: &cs,
              uploadId: activeUploadId,
              committedBytes: committedBytes,
              chunkSize: effectiveChunkSize,
              totalSize: totalSize,
              options: options,
              maxBytesSent: &maxBytesSent,
              stallDetector: &stallDetector,
              timeout: timeout,
              remainingTime: resumeLoop.remainingTime(state: resumeState)
            )
            checksummedSource = cs
          }
        } catch {
          try await resumeLoop.handleError(state: &resumeState, error: error)
          stallDetector.reset()
          continue
        }

        if case .done(let object) = uploadResult.status {
          return object
        }
        uploadStatus = uploadResult.status
        if case .inprogress(let nextBytes) = uploadResult.status {
          lastCommittedBytes = nextBytes
          recordUploadProgress(
            committedBytes: nextBytes,
            resumeLoop: resumeLoop,
            resumeState: &resumeState
          )
        }
        crc32cSeed = uploadResult.crc32cSeed
      }
    }
  }

  /// Resumes a previously interrupted file upload using a saved upload ID.
  ///
  /// - Parameters:
  ///   - source: The seekable write object source (must match the original source).
  ///   - uploadId: The saved GCS Upload ID (Session URI).
  ///   - options: Configuration options for the write operation.
  /// - Returns: The created `Object`.
  /// - Throws: `WriteObjectError` (including `.requestError(.badURL(uploadId))` if `uploadId`
  ///   fails scheme, host, or universe domain validation), or `CancellationError`.
  // TODO(https://github.com/googleapis/google-cloud-swift/issues/1109) - make this public
  func resumeWriteObject(
    _ source: some SeekableWriteObjectSource,
    uploadId: String,
    options: WriteObjectOptions = .default
  ) async throws -> Object {
    let effectiveOptions = options.withDefaults(self.options.writeObject)
    let resolvedAttemptTimeout =
      effectiveOptions.attemptTimeout ?? self.options.client.attemptTimeout
    let resolvedStallTimeout =
      effectiveOptions.stallTimeout ?? WriteObjectOptions.defaultStallTimeout
    return try await resumeWriteObjectImpl(
      source, uploadId: uploadId, effectiveOptions: effectiveOptions,
      attemptTimeout: resolvedAttemptTimeout, stallConfig: resolvedStallTimeout)
  }

  func resumeWriteObject(
    _ source: some SeekableWriteObjectSource, uploadId: String,
    options: WriteObjectOptions, attemptTimeout: Duration?, stallConfig: TransferStallTimeout
  ) async throws -> Object {
    try await resumeWriteObjectImpl(
      source, uploadId: uploadId, effectiveOptions: options.withDefaults(self.options.writeObject),
      attemptTimeout: attemptTimeout, stallConfig: stallConfig)
  }

  private func resumeWriteObjectImpl(
    _ source: some SeekableWriteObjectSource, uploadId: String,
    effectiveOptions: WriteObjectOptions, attemptTimeout: Duration?,
    stallConfig: TransferStallTimeout
  ) async throws -> Object {
    let timeout = WriteTimeoutContext(
      attemptTimeout: attemptTimeout, stallConfig: stallConfig, clock: self.clock,
      logger: self.options.client.logger)
    let resumeLoop = _ResumeLoop(
      resumePolicy: effectiveOptions.resumePolicy
        ?? StorageResumePolicy<WriteObjectDetails>.defaultPolicy,
      backoffPolicy: effectiveOptions.backoffPolicy ?? self.options.client.backoffPolicy,
      clock: self.clock
    )
    let httpClient = self.inner
    var source = source
    let totalSize = source.totalSize

    do {
      // Validate `uploadId` upfront before seeking `source` or entering `resumeLoop` (which would
      // otherwise retry `RequestError.badURL` under `AlwaysResume`). Throws
      // `RequestError.badURL(uploadId)`, caught below as `WriteObjectError.requestError(.badURL(uploadId))`.
      try httpClient.validateRequestURI(uploadId)
      return try await Self.continueResumableSeekableUpload(
        httpClient: httpClient,
        source: &source,
        bucket: nil,
        objectName: nil,
        metadata: nil,
        uploadId: uploadId,
        initialStatus: .unknown,
        chunkSize: effectiveOptions.chunkSize,
        totalSize: totalSize,
        options: effectiveOptions,
        resumeLoop: resumeLoop,
        timeout: timeout
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as WriteObjectError {
      if case .sourceError(let underlying) = error, underlying is CancellationError {
        throw CancellationError()
      }
      throw error
    } catch let error as RequestError {
      throw WriteObjectError.requestError(error)
    } catch {
      throw WriteObjectError.fromSourceError(error)
    }
  }
}

// --- Helper Methods Extension ---

/// Status returned by GCS when querying an in-progress resumable upload.
struct ResumableUploadQueryStatus: Sendable {
  let nextOffset: UInt64
  let crc32cSeed: UInt32?
}

extension StorageClient {
  /// Builds the common URL query items for object upload initiation requests (`media`,
  /// `multipart`, and `resumable`), including `kmsKeyName`, `predefinedAcl`, and preconditions.
  fileprivate static func buildUploadQueryItems(
    uploadType: String,
    objectName: String,
    options: WriteObjectOptions
  ) -> [URLQueryItem] {
    var queryItems = [
      URLQueryItem(name: "uploadType", value: uploadType),
      URLQueryItem(name: "name", value: objectName),
    ]
    if let kmsKeyName = options.kmsKeyName {
      queryItems.append(URLQueryItem(name: "kmsKeyName", value: kmsKeyName))
    }
    if let predefinedAcl = options.predefinedAcl {
      queryItems.append(URLQueryItem(name: "predefinedAcl", value: predefinedAcl.rawValue))
    }
    if let preconditions = options.preconditions {
      queryItems.append(contentsOf: preconditions.queryItems)
    }
    return queryItems
  }

  fileprivate static func buildStartResumableUploadRequest(
    httpClient: GoogleGax._HTTPClient,
    bucket: String,
    objectName: String,
    metadata: WriteObjectMetadata?,
    options: WriteObjectOptions,
    requestOptions: RequestOptions
  ) async throws -> GoogleGax._HTTPClientRequest {
    let encodedBucket = try BucketName.encodedBucketID(bucket)
    let queryItems = buildUploadQueryItems(
      uploadType: "resumable",
      objectName: objectName,
      options: options
    )

    var request = try await httpClient.newRequest(
      percentEncodedPath: "/upload/storage/v1/b/\(encodedBucket)/o", query: queryItems,
      options: requestOptions
    )
    request.setMethod(.POST)
    request.setHeader(name: "Content-Type", value: "application/json; charset=UTF-8")

    request.applyCustomerSuppliedEncryptionHeaders(options.customerEncryptionKey)

    let metadataJson = try GoogleWKT._ProtoJSONEncoder().encode(metadata ?? WriteObjectMetadata())
    request.setBody(data: metadataJson)
    return request
  }

  fileprivate static func buildQueryResumableUploadRequest(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    options: WriteObjectOptions? = nil
  ) async throws -> GoogleGax._HTTPClientRequest {
    var request = try await httpClient.newRequest(
      uri: uploadId, options: options?.requestOptions ?? .init())
    request.setMethod(.PUT)
    request.setHeader(name: "Content-Type", value: "application/octet-stream")
    request.setHeader(name: "Content-Range", value: "bytes */*")
    request.setHeader(name: "Content-Length", value: "0")

    request.applyCustomerSuppliedEncryptionHeaders(options?.customerEncryptionKey)

    return request
  }

  fileprivate static func buildUploadChunkRequest(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    data: ByteChunk,
    offset: UInt64,
    totalSize: UInt64?,
    options: WriteObjectOptions,
    checksum: String? = nil,
    includeBody: Bool = true
  ) async throws -> GoogleGax._HTTPClientRequest {
    var request = try await httpClient.newRequest(uri: uploadId, options: options.requestOptions)
    request.setMethod(.PUT)
    request.setHeader(name: "Content-Type", value: "application/octet-stream")

    if let checksum = checksum {
      request.setHeader(name: "x-goog-hash", value: checksum)
    }

    request.applyCustomerSuppliedEncryptionHeaders(options.customerEncryptionKey)

    let totalStr = totalSize.map { String($0) } ?? "*"
    if data.isEmpty {
      request.setHeader(name: "Content-Range", value: "bytes */\(totalStr)")
    } else {
      let end = offset + UInt64(data.count) - 1
      request.setHeader(name: "Content-Range", value: "bytes \(offset)-\(end)/\(totalStr)")
    }
    if includeBody {
      request.setBody(byteChunk: data)
    }
    return request
  }

  private static let defaultStreamChunkSize = 2 * 1024 * 1024

  fileprivate static func buildUploadStreamRequest(
    httpClient: GoogleGax._HTTPClient,
    uploadId: String,
    offset: UInt64,
    totalSize: UInt64,
    options: WriteObjectOptions
  ) async throws -> GoogleGax._HTTPClientRequest {
    var request = try await httpClient.newRequest(uri: uploadId, options: options.requestOptions)
    request.setMethod(.PUT)
    request.setHeader(name: "Content-Type", value: "application/octet-stream")

    var precomputedHashes: [String] = []
    if case .value(let val) = options.checksums?.crc32c {
      precomputedHashes.append(
        "crc32c=\(ProvidedChecksumCalculator(algorithmName: "crc32c", value: val).finalize())")
    }
    if case .value(let val) = options.checksums?.md5 {
      precomputedHashes.append(
        "md5=\(ProvidedChecksumCalculator(algorithmName: "md5", value: val).finalize())")
    }
    if !precomputedHashes.isEmpty {
      request.setHeader(name: "x-goog-hash", value: precomputedHashes.joined(separator: ", "))
    }

    request.applyCustomerSuppliedEncryptionHeaders(options.customerEncryptionKey)

    let end = totalSize > 0 ? totalSize - 1 : 0
    let contentLength = Int64(totalSize > offset ? totalSize - offset : 0)
    request.setHeader(name: "Content-Range", value: "bytes \(offset)-\(end)/\(totalSize)")
    request.setHeader(name: "Content-Length", value: String(contentLength))
    return request
  }

  /// Returns `true` if `headers` contains a `Location` header targeting a scheme, host, port, or
  /// universe domain outside the client's validated endpoint (indicating an RFC 7538 `308 Permanent
  /// Redirect` rather than a GCS `308 Resume Incomplete` response).
  fileprivate static func hasDisallowedRedirectLocation(
    httpClient: GoogleGax._HTTPClient,
    headers: NIOHTTP1.HTTPHeaders
  ) -> Bool {
    guard let location = headers.first(name: "Location") else {
      return false
    }
    do {
      // Throws unless `location` is an absolute URI matching the client's scheme, port, host, and
      // universe-domain rules, distinguishing a disallowed redirect from a GCS `308 Resume
      // Incomplete` that echoes the upload session URI.
      try httpClient.validateRequestURI(location)
      return false
    } catch {
      return true
    }
  }

  /// Parses the next expected upload byte offset and optional running CRC32C seed from a `308
  /// Resume Incomplete` response's `Range` and `x-goog-running-hash` headers.
  ///
  /// Uses `defaultOffset` when the `Range` header is absent (e.g., `0` when no bytes have been
  /// committed yet, or the chunk's starting offset during chunk upload recovery).
  static func parseResumableUploadQueryStatus(
    from headers: NIOHTTP1.HTTPHeaders,
    defaultOffset: UInt64 = 0
  ) throws
    -> ResumableUploadQueryStatus
  {
    let nextOffset: UInt64
    if let rangeHeader = headers.first(name: "Range") {
      nextOffset = try HttpRange.parseNextRangeStart(rangeHeader)
    } else {
      nextOffset = defaultOffset
    }

    var crc32cSeed: UInt32? = nil
    if let runningHashHeader = headers.first(name: "x-goog-running-hash") {
      crc32cSeed = parseCRC32CFromRunningHash(runningHashHeader)
    }

    return ResumableUploadQueryStatus(nextOffset: nextOffset, crc32cSeed: crc32cSeed)
  }

  static func parseCRC32CFromRunningHash(_ headerValue: String) -> UInt32? {
    let parts = headerValue.split(separator: ",")
    for part in parts {
      let trimmed = part.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("crc32c=") {
        let b64 = String(trimmed.dropFirst("crc32c=".count))
        return crc32cFromBase64(b64)
      }
    }
    return nil
  }

  fileprivate static func handleObjectResponse(response: GoogleGax._HTTPClientResponse)
    async throws
    -> Object
  {
    if response.isError() {
      throw await response.decodeError()
    }
    let data = try await response.data()
    let decoder = GoogleWKT._ProtoJSONDecoder()
    do {
      let v1Object = try decoder.decode(ObjectV1Response.self, from: data)
      return v1Object.toObject()
    } catch {
      throw RequestError.malformedResponse("\(error)")
    }
  }
}

extension GoogleGax._HTTPClientRequest {
  mutating func setBody(byteChunk: ByteChunk) {
    switch byteChunk.storage {
    case .data(let data):
      self.setBody(data: data)
    case .byteBuffer(let buffer):
      self.setBody(buffer: buffer)
    }
  }
}
