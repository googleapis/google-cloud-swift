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
@testable import GoogleCloudStorage
import GoogleGax
import Testing

@Suite struct BucketNameTests {
  @Test(arguments: [
    ("", ""),
    ("my-bucket", "projects/_/buckets/my-bucket"),
    ("projects/_/buckets/my-bucket", "projects/_/buckets/my-bucket"),
  ])
  func formatResourceNameTests(input: String, expected: String) {
    #expect(BucketName.formatResourceName(input) == expected)
  }

  @Test(arguments: [
    ("my-bucket", "my-bucket"),
    ("my.bucket_1~a", "my.bucket_1~a"),
    ("a..b", "a..b"),
    ("...", "..."),
    ("projects/_/buckets/my-bucket", "my-bucket"),
    ("projects/_/buckets/my.bucket_1~a", "my.bucket_1~a"),
  ])
  func extractBucketNameValidTests(input: String, expected: String) throws {
    #expect(try BucketName.extractBucketName(input) == expected)
  }

  @Test func extractBucketNameRejectsEmpty() {
    let error = #expect(throws: RequestError.self) {
      _ = try BucketName.extractBucketName("")
    }
    guard case .binding(let bindingError) = error else {
      Issue.record("Expected RequestError.binding, got \(String(describing: error))")
      return
    }
    #expect(
      bindingError
        == BindingError(paths: [
          PathMismatch(substitutions: [
            SubstitutionMismatch(fieldName: "bucket", problem: .unset)
          ])
        ])
    )
  }

  @Test(arguments: [
    "projects/_/buckets/",
    ".",
    "..",
    "projects/_/buckets/.",
    "projects/_/buckets/..",
    "a/b",
    "a/\u{0301}b",
    "a/",
    "/a",
    "../other-bucket",
    "other/prefix/my-bucket",
    "projects/my-project/buckets/my-bucket",
    "projects/_/buckets/a/b",
    "projects/_/buckets/a/\u{0301}b",
    "projects/_/buckets/\u{0301}foo",
    "projects/_/buckets/a/",
    "projects/_/buckets/../other-bucket",
    "projects/_/buckets/my-bucket/objects/file.txt",
  ])
  func extractBucketNameRejectsInvalidSegments(input: String) {
    let error = #expect(throws: RequestError.self) {
      _ = try BucketName.extractBucketName(input)
    }
    guard case .binding(let bindingError) = error else {
      Issue.record("Expected RequestError.binding, got \(String(describing: error))")
      return
    }
    #expect(bindingError == BindingError(fieldName: "bucket", invalidValue: input))
  }

  @Test(arguments: [
    ("my-bucket", "my-bucket"),
    ("projects/_/buckets/my-bucket", "my-bucket"),
    ("projects/_/buckets/my.bucket_1~a", "my.bucket_1~a"),
    ("projects/_/buckets/a..b", "a..b"),
    ("projects/_/buckets/...", "..."),
    ("projects/_/buckets/a\\..\\b", "a%5C..%5Cb"),
    ("projects/_/buckets/a?b=c#d", "a%3Fb%3Dc%23d"),
    ("projects/_/buckets/%2e%2e", "%252e%252e"),
    ("projects/_/buckets/a%2Fb", "a%252Fb"),
    ("projects/_/buckets/bucket name", "bucket%20name"),
    ("projects/_/buckets/bucket\r\n", "bucket%0D%0A"),
    ("projects/_/buckets/test-\u{e9}", "test-%C3%A9"),
  ])
  func encodedBucketIDValidTests(input: String, expected: String) throws {
    #expect(try BucketName.encodedBucketID(input) == expected)
  }
}
