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
import GoogleCloudStorage

func configureClientTimeouts() throws -> StorageClient {
  let stallTimeout = TransferStallTimeout(
    minimumRateBytesPerSecond: 10 * 1024 * 1024,
    timeout: .seconds(120)
  )
  let options = StorageClientOptions().with {
    $0.client.attemptTimeout = .seconds(15)
    $0.readObject = ReadObjectOptions().with {
      $0.stallTimeout = stallTimeout
      $0.resumePolicy = StorageResumePolicy<ReadObjectDetails>.defaultPolicy
        .withTimeLimit(.seconds(300))
    }
    $0.writeObject = WriteObjectOptions().with {
      $0.stallTimeout = stallTimeout
    }
  }
  return try StorageClient(options)
}
// snippet.hide

@main struct SnippetRunner {
  static func main() throws {
    _ = try configureClientTimeouts()
  }
}
