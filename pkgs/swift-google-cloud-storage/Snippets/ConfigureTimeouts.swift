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

// snippet.show
import Foundation
import GoogleCloudStorage
import GoogleGax
import Logging

func configureClientTimeouts() throws -> StorageClient {
  // snippet.client
  var options = StorageClientOptions()
  options.client.attemptTimeout = .seconds(10)
  options.readObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 20 * 1024 * 1024, timeout: .seconds(5))
  options.readObject.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy
    .withTimeLimit(.seconds(300))
  options.writeObject.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 10 * 1024 * 1024, timeout: .seconds(5))
  options.writeObject.resumePolicy = StorageResumePolicy<WriteObjectDetails>.defaultPolicy
    .withTimeLimit(.seconds(300))
  let client = try StorageClient(options)
  // snippet.end
  return client
}

func configurePerOperationTimeouts(
  client: StorageClient, bucket: String, objectName: String
) async throws {
  // snippet.perOperation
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
  // snippet.end
}

func configureConstrainedNetworkOptions() {
  // snippet.constrainedNetwork
  var slowOptions = ReadObjectOptions()
  slowOptions.stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 128 * 1024, timeout: .seconds(180))

  var disabledOptions = WriteObjectOptions()
  disabledOptions.stallTimeout = .disabled
  // snippet.end
  _ = (slowOptions, disabledOptions)
}

func composeResumePolicy() -> any ResumePolicy<ReadObjectDetails> {
  // snippet.resumePolicy
  let policy = StorageResumePolicy<ReadObjectDetails>.unbounded()
    .stopOnConsecutiveErrors(5)
    .withTotalResumeLimit(20)
    .withTimeLimit(.seconds(300))
  // snippet.end
  return policy
}

func uploadNewObjectSafely(
  client: StorageClient, data: Data, bucket: String, objectName: String
) async throws -> Object {
  // snippet.forceResumable
  var options = WriteObjectOptions()
  options.preconditions = StoragePreconditions().with { $0.ifGenerationMatch = 0 }
  options.resumableUploadThreshold = 0
  let object = try await client.writeObject(
    data, to: bucket, as: objectName, options: options)
  // snippet.end
  return object
}

// snippet.errorHandling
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

func handleTransferErrors(
  client: StorageClient, bucket: String, objectName: String
) async throws {
  do {
    let download = client.readObject(from: bucket, object: objectName)
    for try await chunk in download.body {
      _ = chunk
    }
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
}
// snippet.end

func configureDebugLogging() throws -> StorageClient {
  // snippet.debugLogging
  var logger = Logger(label: "com.example.storage")
  logger.logLevel = .debug
  var options = StorageClientOptions()
  options.client.logger = logger
  let client = try StorageClient(options)
  // snippet.end
  return client
}
// snippet.hide

@main struct SnippetRunner {
  static func main() async throws {
    let client = try configureClientTimeouts()
    configureConstrainedNetworkOptions()
    _ = composeResumePolicy()
    _ = try configureDebugLogging()
    try await configurePerOperationTimeouts(
      client: client, bucket: "example-bucket", objectName: "example.bin")
    _ = try await uploadNewObjectSafely(
      client: client, data: Data(), bucket: "example-bucket", objectName: "example.bin")
    try await handleTransferErrors(
      client: client, bucket: "example-bucket", objectName: "example.bin")
  }
}
