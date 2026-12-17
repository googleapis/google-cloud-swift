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

@_spi(GoogleCloudInternal) import GoogleGax

/// Utility namespace for working with Google Cloud Storage bucket resource names and identifiers.
package enum BucketName: Sendable {
  private static let resourcePrefix = "projects/_/buckets/"

  /// Formats a bucket name or resource path into the canonical resource name format
  /// (`projects/_/buckets/<bucket>`).
  ///
  /// If `bucket` is empty, this returns an empty string. If `bucket` is already in a
  /// `projects/_/buckets/` format, it is returned unmodified. Otherwise, `projects/_/buckets/`
  /// is prepended.
  package static func formatResourceName(_ bucket: String) -> String {
    guard !bucket.isEmpty else { return "" }
    if bucket.hasPrefix(resourcePrefix) {
      return bucket
    }
    return "\(resourcePrefix)\(bucket)"
  }

  /// Extracts the bucket ID from a plain bucket name (`<bucket>`) or canonical bucket resource
  /// name (`projects/_/buckets/<bucket>`).
  ///
  /// Throws `GoogleGax.RequestError.binding` if `bucket` is empty, or if the extracted bucket ID
  /// is empty, `.`, `..`, or contains `/`. This is a URL path-construction check rather than
  /// service-side bucket validation: valid domain-named buckets containing `.` (such as
  /// `example.com`) remain accepted.
  package static func extractBucketName(_ bucket: String) throws -> String {
    guard !bucket.isEmpty else {
      throw RequestError.binding(
        BindingError(paths: [
          PathMismatch(substitutions: [
            SubstitutionMismatch(fieldName: "bucket", problem: .unset)
          ])
        ])
      )
    }
    let bucketID: Substring
    if bucket.hasPrefix(resourcePrefix) {
      bucketID = bucket.dropFirst(resourcePrefix.count)
    } else {
      bucketID = Substring(bucket)
    }
    guard !bucketID.isEmpty, bucketID != ".", bucketID != "..",
      !bucketID.utf8.contains(UInt8(ascii: "/"))
    else {
      throw RequestError.binding(BindingError(fieldName: "bucket", invalidValue: bucket))
    }
    return String(bucketID)
  }

  /// Extracts and percent-encodes the bucket ID for use as a single URL path segment.
  ///
  /// Throws `GoogleGax.RequestError.binding` if `bucket` cannot form a valid single path segment.
  /// Remaining non-unreserved characters are percent-encoded using RFC 3986 unreserved rules
  /// (`ALPHA`, `DIGIT`, `-`, `.`, `_`, `~`).
  static func encodedBucketID(_ bucket: String) throws -> String {
    let bucketID = try extractBucketName(bucket)
    return GoogleGax._RoutingMatcher.encode(bucketID)
  }
}
