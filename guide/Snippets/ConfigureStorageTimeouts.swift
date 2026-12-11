// snippet.hide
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

// snippet.show [START swift_configure_storage_timeouts_full]
// snippet.imports [START swift_configure_storage_timeouts_imports]
import Foundation
import GoogleCloudStorage
import GoogleGax
import Logging

// snippet.end [END swift_configure_storage_timeouts_imports]

// snippet.function [START swift_configure_storage_timeouts_function]
func sample(bucketId: String, objectName: String) async throws {
  // snippet.end [END swift_configure_storage_timeouts_function]
  // snippet.client [START swift_configure_storage_timeouts_client]
  var clientOptions = StorageClientOptions()
  clientOptions.client.attemptTimeout = .seconds(10)
  clientOptions.readObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 20 * 1024 * 1024, timeout: .seconds(5))
  clientOptions.readObject.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy
    .withTimeLimit(.seconds(300))
  clientOptions.writeObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 10 * 1024 * 1024, timeout: .seconds(5))
  clientOptions.writeObject.resumePolicy = StorageResumePolicy<WriteObjectDetails>.defaultPolicy
    .withTimeLimit(.seconds(300))
  let client = try StorageClient(clientOptions)
  // snippet.end [END swift_configure_storage_timeouts_client]

  // snippet.perOperation [START swift_configure_storage_timeouts_per_operation]
  let bucket = "projects/_/buckets/\(bucketId)"
  var readOptions = ReadObjectOptions()
  readOptions.attemptTimeout = .seconds(10)
  readOptions.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 20 * 1024 * 1024, timeout: .seconds(10))
  let download = client.readObject(from: bucket, object: objectName, options: readOptions)
  for try await chunk in download.body { _ = chunk }

  var writeOptions = WriteObjectOptions()
  writeOptions.attemptTimeout = .seconds(10)
  writeOptions.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 5 * 1024 * 1024, timeout: .seconds(15))
  _ = try await client.writeObject(
    Data("payload".utf8), to: bucket, as: objectName, options: writeOptions)
  // snippet.end [END swift_configure_storage_timeouts_per_operation]

  // snippet.slowNetwork [START swift_configure_storage_timeouts_slow_network]
  var slowReadOptions = ReadObjectOptions()
  slowReadOptions.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 128 * 1024, timeout: .seconds(180))

  var disabledWriteOptions = WriteObjectOptions()
  disabledWriteOptions.stallTimeout = .disabled
  // snippet.end [END swift_configure_storage_timeouts_slow_network]
  _ = (slowReadOptions, disabledWriteOptions)

  // snippet.resumePolicy [START swift_configure_storage_timeouts_resume_policy]
  var boundedReadOptions = ReadObjectOptions()
  boundedReadOptions.resumePolicy = StorageResumePolicy<ReadObjectDetails>.unbounded()
    .stopOnConsecutiveErrors(5)
    .withTotalResumeLimit(20)
    .withTimeLimit(.seconds(300))
  // snippet.end [END swift_configure_storage_timeouts_resume_policy]
  _ = boundedReadOptions

  // snippet.forceResumable [START swift_configure_storage_timeouts_force_resumable]
  var safeCreateOptions = WriteObjectOptions()
  safeCreateOptions.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
  safeCreateOptions.resumableUploadThreshold = 0
  _ = try await client.writeObject(
    Data("unique-payload".utf8), to: bucket, as: objectName, options: safeCreateOptions)
  // snippet.end [END swift_configure_storage_timeouts_force_resumable]

  // snippet.errorHandling [START swift_configure_storage_timeouts_error_handling]
  func inspectTimeoutError(_ error: RequestError) {
    switch error {
    case .io(let ioError):
      if let stalled = ioError as? TransferStalledError {
        print("Stalled: \(stalled)")
      }
    case .exhausted(.elapsedTime(let limit, let underlying)):
      print("Transfer exceeded time limit \(String(describing: limit))")
      if case .io(let ioError) = underlying, let stalled = ioError as? TransferStalledError {
        print("Underlying stall: \(stalled)")
      }
    default:
      break
    }
  }

  do {
    let reader = client.readObject(from: bucket, object: objectName)
    for try await chunk in reader.body { _ = chunk }
  } catch let error as ReadObjectError {
    switch error {
    case .resumeFailed(let bytesReceived, let requestError):
      print("Download failed after \(bytesReceived) bytes")
      inspectTimeoutError(requestError)
    case .requestError(let requestError):
      inspectTimeoutError(requestError)
    default:
      throw error
    }
  } catch let error as WriteObjectError {
    if case .requestError(let requestError) = error {
      inspectTimeoutError(requestError)
    } else {
      throw error
    }
  }
  // snippet.end [END swift_configure_storage_timeouts_error_handling]

  // snippet.debugLogging [START swift_configure_storage_timeouts_debug_logging]
  var logger = Logger(label: "com.example.storage")
  logger.logLevel = .debug
  var debugOptions = StorageClientOptions()
  debugOptions.client.logger = logger
  let debugClient = try StorageClient(debugOptions)
  // snippet.end [END swift_configure_storage_timeouts_debug_logging]
  _ = debugClient
}
// snippet.hide [END swift_configure_storage_timeouts_full]

@main struct SnippetRunner {
  static func main() async throws {
    try await sample(bucketId: "[placeholder]", objectName: "example.bin")
  }
}
