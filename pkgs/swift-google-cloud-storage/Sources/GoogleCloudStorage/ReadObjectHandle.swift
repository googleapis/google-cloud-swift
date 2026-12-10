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
public import GoogleWKT
import struct Logging.Logger
import NIOCore
import NIOHTTP1
import Synchronization

/// A handle to an in-progress or deferred object download returned by ``StorageProtocol/readObject(from:object:options:)``.
///
/// `ReadObjectHandleProtocol` provides access to both the object's initial response metadata (``metadata``)
/// and its streaming payload (``body``). The network request is started lazily when either
/// ``metadata`` or ``body`` is first awaited.
///
/// The download automatically participates in structured concurrency cancellation: cancelling the
/// enclosing Swift `Task` while awaiting ``metadata`` or iterating ``body`` cancels the underlying
/// download and throws `CancellationError`. You can also call ``cancel()`` to terminate the
/// download early (for example, after inspecting ``metadata`` without consuming ``body``).
///
/// ```swift
/// let download = client.readObject(from: "my-bucket", object: "file.txt")
/// let metadata = try await download.metadata
/// for try await chunk in download.body {
///   // Process ByteChunk chunk
/// }
/// ```
public protocol ReadObjectHandleProtocol: Sendable {
  /// Object metadata extracted from initial HTTP response headers.
  var metadata: ReadObjectMetadata { get async throws }

  /// Asynchronous sequence yielding chunks of binary data payload.
  ///
  /// - Important: This sequence is single-pass and can only be iterated once. Creating a second
  ///   iterator and advancing it throws a ``ReadObjectError``.
  var body: any AsyncSequence<ByteChunk, any Error> & Sendable { get }

  /// Cancels the ongoing download.
  func cancel()
}

extension ReadObjectHandleProtocol {
  /// Object metadata extracted from initial HTTP response headers.
  public var metadata: ReadObjectMetadata {
    get async throws {
      throw GoogleGax.RequestError.unimplemented
    }
  }

  /// Asynchronous sequence yielding chunks of binary data payload.
  public var body: any AsyncSequence<ByteChunk, any Error> & Sendable {
    AsyncThrowingStream { continuation in
      continuation.finish(throwing: GoogleGax.RequestError.unimplemented)
    }
  }

  /// Cancels the ongoing download.
  public func cancel() {}
}

struct ReadObjectHandle: ReadObjectHandleProtocol, Sendable {
  private let coordinator: ReadObjectCoordinator

  init(coordinator: ReadObjectCoordinator) {
    self.coordinator = coordinator
  }

  var metadata: ReadObjectMetadata {
    get async throws {
      try await coordinator.getMetadata()
    }
  }

  var body: any AsyncSequence<ByteChunk, any Error> & Sendable {
    ReadObjectSequence(coordinator: coordinator)
  }

  func cancel() {
    coordinator.cancel()
  }
}

/// Metadata attributes for an object returned in response headers during a download.
public struct ReadObjectMetadata: Sendable, Hashable, Equatable {
  /// Name of the bucket containing the object.
  public var bucket: String = ""

  /// Name of the object.
  public var name: String = ""

  /// Content size of the object payload in bytes.
  public var size: UInt64 = 0

  /// Stored content length of the object before decompressive transcoding (if applicable).
  public var storedContentLength: UInt64?

  /// Generation revision number of the object.
  public var generation: Int64 = 0

  /// Metageneration revision number of the object metadata.
  public var metageneration: Int64?

  /// HTTP ETag representing the object's entity state.
  public var etag: String?

  /// Hashes for the data of the object.
  public var checksums: ObjectChecksums? = nil

  /// Content-Type MIME type of the object data (e.g., "text/plain", "image/png").
  public var contentType: String?

  /// Content-Encoding header of the object data (e.g., "gzip").
  public var contentEncoding: String?

  /// Content-Disposition header of the object data (e.g., "inline", "attachment; filename=...").
  public var contentDisposition: String?

  /// Storage class of the object (e.g., "STANDARD", "NEARLINE", "COLDLINE", "ARCHIVE").
  public var storageClass: String?

  /// Modification timestamp of the object.
  public var updateTime: GoogleWKT.WKTTimestamp? = nil

  /// Creates a new `ReadObjectMetadata` instance.
  public init() {}

  /// Builder pattern helper to modify configuration in place.
  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(bucket)
    hasher.combine(name)
    hasher.combine(size)
    hasher.combine(storedContentLength)
    hasher.combine(generation)
    hasher.combine(metageneration)
    hasher.combine(etag)
    hasher.combine(checksums != nil)
    hasher.combine(checksums?.crc32C)
    hasher.combine(checksums?.md5Hash)
    hasher.combine(contentType)
    hasher.combine(contentEncoding)
    hasher.combine(contentDisposition)
    hasher.combine(storageClass)
    hasher.combine(updateTime)
  }
}

struct ReadObjectBodyAlreadyConsumedError: Error, Sendable, CustomStringConvertible {
  var description: String {
    "ReadObjectHandle.body is a single-pass stream and cannot be iterated more than once."
  }
}

/// An asynchronous sequence of `ByteChunk` chunks representing an object payload being downloaded.
struct ReadObjectSequence: AsyncSequence, Sendable {
  typealias Element = ByteChunk

  private let coordinator: ReadObjectCoordinator

  init(coordinator: ReadObjectCoordinator) {
    self.coordinator = coordinator
  }

  /// An asynchronous iterator for iterating over chunks of downloaded object payload data.
  struct AsyncIterator: AsyncIteratorProtocol {
    typealias Element = ByteChunk

    private let coordinator: ReadObjectCoordinator
    private let isOwner: Bool

    init(coordinator: ReadObjectCoordinator, isOwner: Bool) {
      self.coordinator = coordinator
      self.isOwner = isOwner
    }

    /// Advances to the next `ByteChunk` chunk in the downloaded object payload stream.
    mutating func next() async throws -> ByteChunk? {
      guard isOwner else {
        throw ReadObjectError.requestError(.io(ReadObjectBodyAlreadyConsumedError()))
      }
      return try await coordinator.nextChunk()
    }
  }

  /// Creates an asynchronous iterator for iterating over object payload chunks.
  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(coordinator: coordinator, isOwner: coordinator.claimIterator())
  }
}

/// Coordinates the deferred initial request, metadata resolution, and streaming body consumption.
final class ReadObjectCoordinator: Sendable {
  let bucket: String
  let object: String
  let options: ReadObjectOptions
  let httpClient: GoogleGax._HTTPClient
  let resumeLoop: _ResumeLoop<ReadObjectDetails>

  let attemptTimeout: Duration?
  let stallConfig: TransferStallTimeout
  let clock: any StorageClock
  let logger: Logger?

  private struct State: Sendable {
    var hasCreatedIterator: Bool = false
    var isReading: Bool = false
    var isInitialFetched: Bool = false
    var initialFetchTask: Task<ReadObjectMetadata, any Error>?
    var metadata: ReadObjectMetadata?
    var expectedCrc32c: String?
    var expectedMd5: String?
    var bodyReader: BodyStreamReader?
    var attemptReporter: AttemptConnectionReporter?
    var stallDetector: StallDetector
    var bytesReceived: UInt64 = 0
    var resumeState: ResumeState<ReadObjectDetails>
    var isFinished: Bool = false
    var isCancelled: Bool = false
    var crc32cCalculator: CRC32CCalculator?
    var md5Calculator: MD5Calculator?
    var hasValidatedChecksums: Bool = false

    init(options: ReadObjectOptions, stallConfig: TransferStallTimeout, clock: any StorageClock) {
      let initialTotalBytes: UInt64? = options.range?.isZeroBytes == true ? 0 : nil
      self.resumeState = ResumeState(
        details: ReadObjectDetails(totalBytes: initialTotalBytes), start: clock.now())
      self.stallDetector = StallDetector(config: stallConfig)
      if options.checksums?.crc32c != nil {
        self.crc32cCalculator = CRC32CCalculator()
      }
      if options.checksums?.md5 != nil {
        self.md5Calculator = MD5Calculator()
      }
    }
  }

  private let lock: Mutex<State>

  init(
    bucket: String, object: String, options: ReadObjectOptions, httpClient: GoogleGax._HTTPClient,
    resumeLoop: _ResumeLoop<ReadObjectDetails>, attemptTimeout: Duration? = nil,
    stallConfig: TransferStallTimeout = TransferStallTimeout(),
    clock: any StorageClock = SystemStorageClock(), logger: Logger? = nil
  ) {
    self.bucket = bucket; self.object = object; self.options = options
    self.httpClient = httpClient; self.resumeLoop = resumeLoop
    self.attemptTimeout = attemptTimeout; self.stallConfig = stallConfig
    self.clock = clock; self.logger = logger
    self.lock = Mutex(State(options: options, stallConfig: stallConfig, clock: clock))
  }

  deinit { cancel() }

  func claimIterator() -> Bool {
    lock.withLock { state in
      guard !state.hasCreatedIterator else { return false }
      state.hasCreatedIterator = true
      return true
    }
  }

  private var cancelled: Bool {
    lock.withLock { $0.isCancelled }
  }

  private func ensureInitialFetch() async throws -> ReadObjectMetadata {
    let task = lock.withLock { state -> Task<ReadObjectMetadata, any Error>? in
      if state.isCancelled {
        return nil
      }
      if let existing = state.initialFetchTask {
        return existing
      }
      let initialResumeState = state.resumeState
      let newTask = Task { () throws -> ReadObjectMetadata in
        // Track resume attempts made during the initial request on a local copy and
        // persist the updated state back to the coordinator on exit. This ensures
        // `totalResumeCount`, `consecutiveErrorCount`, and `details.totalBytes` carry
        // over to `nextChunkImpl()` if the response stream later fails mid-download.
        var localResumeState = initialResumeState
        defer {
          self.lock.withLock { $0.resumeState = localResumeState }
        }
        let (response, metadata, reporter) = try await self.fetchInitial(
          resumeState: &localResumeState
        )
        let (rawCrc, rawMd5) = StorageClient.extractExpectedChecksums(from: response.headers)
        let reader = BodyStreamReader(body: response.body)
        let wasCancelled = self.lock.withLock { state -> Bool in
          if state.isCancelled { return true }
          state.metadata = metadata
          state.expectedCrc32c = rawCrc
          state.expectedMd5 = rawMd5
          state.bodyReader = reader
          state.attemptReporter = reporter
          state.isInitialFetched = true
          return false
        }
        if wasCancelled {
          reader.cancel()
          throw CancellationError()
        }
        return metadata
      }
      state.initialFetchTask = newTask
      return newTask
    }
    guard let task else {
      throw CancellationError()
    }
    return try await task.value
  }

  func getMetadata() async throws -> ReadObjectMetadata {
    try await withTaskCancellationHandler {
      if cancelled || Task.isCancelled {
        throw CancellationError()
      }
      return try await ensureInitialFetch()
    } onCancel: {
      self.cancel()
    }
  }

  func nextChunk() async throws -> ByteChunk? {
    try await withTaskCancellationHandler {
      try await nextChunkImpl()
    } onCancel: {
      self.cancel()
    }
  }

  private func nextChunkImpl() async throws -> ByteChunk? {
    if cancelled || Task.isCancelled {
      throw CancellationError()
    }
    let canStartRead = lock.withLock { state -> Bool? in
      guard !state.isReading else { return nil }
      guard !state.isFinished else { return false }
      state.isReading = true
      return true
    }
    guard let canStartRead else {
      throw ReadObjectError.requestError(.io(ReadObjectBodyAlreadyConsumedError()))
    }
    guard canStartRead else { return nil }
    defer {
      lock.withLock { $0.isReading = false }
    }

    _ = try await ensureInitialFetch()
    let isZeroRange = options.range?.isZeroBytes == true
    let expectedTotal = lock.withLock { $0.resumeState.details.totalBytes }
    if isZeroRange || expectedTotal == 0 {
      lock.withLock { s -> BodyStreamReader? in
        s.isFinished = true; s.attemptReporter = nil
        defer { s.bodyReader = nil }; return s.bodyReader
      }?.cancel()
      if cancelled || Task.isCancelled { throw CancellationError() }
      if expectedTotal == 0 && !isZeroRange {
        try lock.withLock { try validateChecksumsAtEOFLocked(state: &$0) }
      }
      return nil
    }

    while !lock.withLock({ $0.isFinished }) {
      if cancelled || Task.isCancelled {
        throw CancellationError()
      }
      do {
        if let chunk = try await pullNextChunk() {
          return chunk
        }
        if cancelled || Task.isCancelled {
          throw CancellationError()
        }
        try lock.withLock { state in
          if state.isCancelled { throw CancellationError() }
          try validateChecksumsAtEOFLocked(state: &state)
          state.isFinished = true
        }
        return nil
      } catch {
        let oldReader = lock.withLock { state -> BodyStreamReader? in
          let r = state.bodyReader
          state.bodyReader = nil
          return r
        }
        oldReader?.cancel()
        if error is CancellationError || cancelled || Task.isCancelled {
          lock.withLock { $0.isFinished = true }
          throw CancellationError()
        }
        if error is ReadObjectError {
          lock.withLock { $0.isFinished = true }
          throw error
        }

        let reqError = (error as? RequestError) ?? .io(error)
        var localResumeState = lock.withLock { $0.resumeState }
        do {
          try await resumeLoop.handleError(state: &localResumeState, error: reqError)
          lock.withLock {
            $0.resumeState = localResumeState
            $0.stallDetector.reset()
          }
        } catch let err as RequestError {
          let received = lock.withLock { state -> UInt64 in
            state.resumeState = localResumeState
            state.isFinished = true
            return state.bytesReceived
          }
          if case .http = err {
            throw ReadObjectError.requestError(err)
          } else if case .service = err {
            throw ReadObjectError.requestError(err)
          }
          throw ReadObjectError.resumeFailed(
            bytesReceived: received, underlyingError: err)
        } catch {
          lock.withLock { state in
            state.resumeState = localResumeState
            state.isFinished = true
          }
          throw error
        }

        try await resumeDownload(underlyingError: reqError)
      }
    }

    if cancelled || Task.isCancelled {
      throw CancellationError()
    }
    return nil
  }

  private func recordReceivedChunkLocked(_ chunk: ByteChunk, state: inout State) {
    state.bytesReceived += UInt64(chunk.count)
    state.resumeState.details.bytesRead = state.bytesReceived
    resumeLoop.onProgress(state: &state.resumeState)
    state.crc32cCalculator?.update(chunk)
    state.md5Calculator?.update(chunk)
  }

  private func validateChecksumsAtEOFLocked(state: inout State) throws {
    guard !state.hasValidatedChecksums else { return }
    state.hasValidatedChecksums = true

    let currentMetadata = state.metadata ?? ReadObjectMetadata()
    let rawCrc = state.expectedCrc32c
    let rawMd5 = state.expectedMd5
    let isRangedRead = (options.range ?? .entire) != .entire
    let isDecompressedTranscoding =
      (currentMetadata.storedContentLength != nil && currentMetadata.contentEncoding == nil)

    if let crcOption = options.checksums?.crc32c, let calc = state.crc32cCalculator {
      let actual = calc.finalize()
      switch crcOption {
      case .auto:
        let expected =
          currentMetadata.checksums?.crc32C.map(crc32cBase64) ?? rawCrc
        if !isRangedRead && !isDecompressedTranscoding, let expected {
          if actual != expected {
            throw ReadObjectError.checksumMismatch(
              expected: expected,
              actual: actual,
              algorithm: calc.algorithmName
            )
          }
        }
      case .value(let expected):
        if actual != expected {
          throw ReadObjectError.checksumMismatch(
            expected: expected,
            actual: actual,
            algorithm: calc.algorithmName
          )
        }
      }
    }

    if let md5Option = options.checksums?.md5, let calc = state.md5Calculator {
      let actual = calc.finalize()
      switch md5Option {
      case .auto:
        let expected =
          currentMetadata.checksums.flatMap({
            $0.md5Hash.isEmpty ? nil : $0.md5Hash.base64EncodedString()
          }) ?? rawMd5
        if !isRangedRead && !isDecompressedTranscoding, let expected {
          if actual != expected {
            throw ReadObjectError.checksumMismatch(
              expected: expected,
              actual: actual,
              algorithm: calc.algorithmName
            )
          }
        }
      case .value(let expected):
        if actual != expected {
          throw ReadObjectError.checksumMismatch(
            expected: expected,
            actual: actual,
            algorithm: calc.algorithmName
          )
        }
      }
    }
  }

  private func resumeDownload(underlyingError: any Error) async throws {
    let (currentMetadata, currentBytesReceived, initialResumeState) = lock.withLock {
      (
        $0.metadata ?? ReadObjectMetadata(), $0.bytesReceived, $0.resumeState
      )
    }
    guard
      let resumeRange = calculateResumeRange(
        originalRange: options.range ?? .entire,
        bytesReceived: currentBytesReceived,
        totalSize: currentMetadata.size > 0 ? currentMetadata.size : nil
      )
    else {
      lock.withLock { $0.isFinished = true }
      return
    }

    var resumeOptions = options
    resumeOptions.range = resumeRange
    if resumeOptions.generation == nil && currentMetadata.generation > 0 {
      resumeOptions.generation = currentMetadata.generation
    }

    var localResumeState = initialResumeState

    do {
      let (response, reporter) = try await resumeLoop.run(state: &localResumeState) {
        try await self.executeReadAttempt(options: resumeOptions, remainingTime: $0)
      }
      let reader = BodyStreamReader(body: response.body)
      let wasCancelled = lock.withLock { state -> Bool in
        state.resumeState = localResumeState
        if state.isCancelled { return true }
        state.bodyReader = reader
        state.attemptReporter = reporter
        return false
      }
      if wasCancelled {
        reader.cancel()
        throw CancellationError()
      }
    } catch {
      let received = lock.withLock { state -> UInt64 in
        state.resumeState = localResumeState
        state.isFinished = true
        return state.bytesReceived
      }
      if error is CancellationError || cancelled || Task.isCancelled {
        throw CancellationError()
      }
      if let downloadError = error as? ReadObjectError {
        throw downloadError
      }
      let reqError = (error as? RequestError) ?? .io(error)
      if case .http = reqError {
        throw ReadObjectError.requestError(reqError)
      } else if case .service = reqError {
        throw ReadObjectError.requestError(reqError)
      }
      throw ReadObjectError.resumeFailed(
        bytesReceived: received, underlyingError: reqError)
    }
  }

  func cancel() {
    let (taskToCancel, readerToCancel) = lock.withLock {
      state -> (Task<ReadObjectMetadata, any Error>?, BodyStreamReader?) in
      state.isCancelled = true
      state.isFinished = true
      state.attemptReporter = nil
      let t = state.initialFetchTask
      let r = state.bodyReader
      state.bodyReader = nil
      return (t, r)
    }
    taskToCancel?.cancel()
    readerToCancel?.cancel()
  }

  private func reportStallOnAttempt() {
    lock.withLock { s -> AttemptConnectionReporter? in
      defer { s.attemptReporter = nil }; return s.attemptReporter
    }?.reportStall()
  }

  private func elapsedError(_ bytes: UInt64) -> ReadObjectError {
    .resumeFailed(
      bytesReceived: bytes, underlyingError: .exhausted(.elapsedTime(underlyingError: nil)))
  }

  private func pullNextChunk() async throws -> ByteChunk? {
    let snap = lock.withLock {
      (
        reader: $0.bodyReader, resume: $0.resumeState, bytes: $0.bytesReceived,
        stall: $0.stallDetector.config.isEnabled ? $0.stallDetector.timeUntilStall() : nil,
        isCancelled: $0.isCancelled
      )
    }
    if snap.isCancelled || Task.isCancelled { throw CancellationError() }
    guard let reader = snap.reader else { return nil }
    let remainingTime = resumeLoop.remainingTime(state: snap.resume)
    if let remaining = remainingTime, remaining <= .zero { throw elapsedError(snap.bytes) }
    let stepTimeout = snap.stall.map { s in remainingTime.map { min(s, $0) } ?? s } ?? remainingTime
    let pullStart = clock.now()
    let buffer: NIOCore.ByteBuffer?
    if let stepTimeout {
      enum Outcome: Sendable { case chunk(NIOCore.ByteBuffer?), timedOut }
      let clock = self.clock
      let first = try await withThrowingTaskGroup(of: Outcome.self) { group in
        group.addTask { .chunk(try await reader.pullOne()) }
        group.addTask {
          try await clock.sleep(for: stepTimeout); return .timedOut
        }
        defer { group.cancelAll() }
        return try await group.next() ?? .timedOut
      }
      if case .chunk(let buf) = first {
        buffer = buf
      } else {
        reader.cancel()
        lock.withLock { $0.bodyReader = nil }
        if cancelled || Task.isCancelled { throw CancellationError() }
        let expired = resumeLoop.remainingTime(state: snap.resume).map { $0 <= .zero } ?? false
        if expired || (remainingTime.map { clock.now() - pullStart >= $0 } ?? false) {
          throw elapsedError(snap.bytes)
        }
        let stallError = lock.withLock { s in
          TransferStalledError(
            minimumRateBytesPerSecond: s.stallDetector.config.minimumRateBytesPerSecond,
            stallTimeout: s.stallDetector.config.timeout,
            bytesTransferred: s.stallDetector.currentBytesInStallWindow,
            elapsed: s.stallDetector.config.timeout)
        }
        logTransferStall(logger: logger, phase: "read", error: stallError)
        reportStallOnAttempt()
        throw RequestError.io(stallError)
      }
    } else {
      buffer = try await reader.pullOne()
    }
    if cancelled || Task.isCancelled { reader.cancel(); throw CancellationError() }
    guard let buffer else { return nil }
    let storage = ByteChunk(buffer)
    if let stallError = lock.withLock({ s -> TransferStalledError? in
      let total = s.resumeState.details.totalBytes
      let isComplete = total.map { s.bytesReceived + UInt64(storage.count) == $0 } ?? false
      if s.stallDetector.config.isEnabled && !isComplete,
        case .stalled(let err) = s.stallDetector.recordProgress(
          bytes: storage.count, elapsed: clock.now() - pullStart)
      {
        return err
      }
      recordReceivedChunkLocked(storage, state: &s)
      return nil
    }) {
      if let rem = resumeLoop.remainingTime(state: snap.resume), rem <= .zero {
        reader.cancel()
        lock.withLock { s in
          s.bodyReader = nil; s.isFinished = true
        }
        throw elapsedError(snap.bytes)
      }
      logTransferStall(logger: logger, phase: "read", error: stallError)
      reportStallOnAttempt()
      throw RequestError.io(stallError)
    }
    return storage
  }

  /// Computes the expected number of payload bytes to be transferred in this read operation,
  /// or `nil` if the transfer size is unknown (such as chunked decompressive transcoding).
  fileprivate static func parseExpectedReadBytes(
    from headers: NIOHTTP1.HTTPHeaders,
    metadata: ReadObjectMetadata,
    options: ReadObjectOptions
  ) -> UInt64? {
    if options.range?.isZeroBytes == true {
      return 0
    }
    // For ranged responses (`206 Partial Content`), `Content-Range` specifies the exact
    // inclusive byte span (`start-end`) being transferred in this download.
    if let contentRangeHeader = headers.first(name: "Content-Range"),
      let contentRange = try? HttpContentRange.parse(contentRangeHeader)
    {
      let (count, overflow) = (contentRange.end - contentRange.start).addingReportingOverflow(1)
      return overflow ? nil : count
    }
    if let contentLengthStr = headers.first(name: "Content-Length"),
      let contentLength = UInt64(contentLengthStr)
    {
      return contentLength
    }
    // When GCS performs decompressive transcoding on a compressed object, it strips
    // `Content-Encoding` (`metadata.contentEncoding == nil`), omits `Content-Length`, and
    // reports the compressed size on disk in `x-goog-stored-content-length`. Only fall back
    // to `storedContentLength` for full-object reads when `Content-Encoding` is present
    // (meaning raw compressed bytes are being served without transcoding).
    if (options.range ?? .entire) == .entire,
      let storedLength = metadata.storedContentLength,
      metadata.contentEncoding != nil
    {
      return storedLength
    }
    return nil
  }

  private func executeReadAttempt(
    options: ReadObjectOptions, remainingTime: Duration?
  ) async throws -> (_HTTPClientResponse, AttemptConnectionReporter) {
    let base: Duration =
      attemptTimeout ?? (stallConfig.isEnabled ? stallConfig.timeout : unboundedExecuteTimeout)
    let timeout = remainingTime.map { max(.zero, min(base, $0)) } ?? max(.zero, base)
    let reporter = AttemptConnectionReporter()
    let attemptStart = clock.now()
    let response: _HTTPClientResponse
    do {
      response = try await StorageAttemptContext.$current.withValue(reporter) {
        let req = try await httpClient.buildReadObjectRequest(
          bucket: bucket, object: object, options: options)
        return try await req.execute(timeout: timeout)
      }
    } catch {
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      if let httpError = error as? HTTPClientError, httpError == .deadlineExceeded {
        if let remainingTime, remainingTime - (clock.now() - attemptStart) <= .zero {
          throw RequestError.exhausted(.elapsedTime(underlyingError: .io(httpError)))
        }
        reporter.reportStall()
        throw RequestError.io(httpError)
      }
      throw (error as? RequestError) ?? .io(error)
    }
    let statusCode = Int(response.status.code)
    if (200..<300).contains(statusCode) { return (response, reporter) }
    if response.isError() { throw await response.decodeError() }
    let message = String(data: try await response.data(), encoding: .utf8) ?? ""
    throw ReadObjectError.unexpectedServerResponse(statusCode: statusCode, message: message)
  }

  /// Executes the initial GET request to retrieve object headers and open the response body stream,
  /// updating `resumeState` in place if transient errors require retries before headers are received
  /// and populating `details.totalBytes` once headers arrive.
  private func fetchInitial(
    resumeState: inout ResumeState<ReadObjectDetails>
  ) async throws -> (_HTTPClientResponse, ReadObjectMetadata, AttemptConnectionReporter) {
    do {
      let (response, metadata, reporter) = try await resumeLoop.run(state: &resumeState) {
        let (response, reporter) = try await self.executeReadAttempt(
          options: self.options, remainingTime: $0)
        let metadata = try StorageClient.parseReadObjectMetadata(
          from: response.headers, bucket: self.bucket, object: self.object)
        return (response, metadata, reporter)
      }
      resumeState.details.totalBytes = Self.parseExpectedReadBytes(
        from: response.headers, metadata: metadata, options: options)
      return (response, metadata, reporter)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as ReadObjectError {
      throw error
    } catch let error as RequestError {
      throw ReadObjectError.requestError(error)
    } catch {
      throw ReadObjectError.requestError(.io(error))
    }
  }
}
