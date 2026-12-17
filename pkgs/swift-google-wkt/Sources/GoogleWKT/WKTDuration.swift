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

/// A time duration type for Google APIs.
///
/// A `WKTDuration` represents a signed, fixed-length span of time represented
/// as a count of seconds and fractions of seconds at nanosecond
/// resolution. It is independent of any calendar and concepts like "day"
/// or "month". It is related to ``WKTTimestamp`` in that the
/// difference between two `WKTTimestamp` values is a `WKTDuration` and it can be added
/// or subtracted from a `WKTTimestamp`. Range is approximately +-10,000 years.
///
/// # JSON Mapping
///
/// In JSON format, the Duration type is encoded as a string rather than an
/// object, where the string ends in the suffix "s" (indicating seconds) and
/// is preceded by the number of seconds, with nanoseconds expressed as
/// fractional seconds. For example, 3 seconds with 0 nanoseconds should be
/// encoded in JSON format as "3s", while 3 seconds and 1 nanosecond should
/// be expressed in JSON format as "3.000000001s", and 3 seconds and 1
/// microsecond should be expressed in JSON format as "3.000001s".
public struct WKTDuration: Codable, Comparable, Equatable, Hashable, Sendable {
  /// The maximum value for the `seconds` component, approximately 10,000 years.
  public static let maxSeconds: Int64 = 315_576_000_000

  /// The minimum value for the `seconds` component, approximately -10,000 years.
  public static let minSeconds: Int64 = -maxSeconds

  /// The maximum value for the `nanos` component.
  public static let maxNanos: Int32 = nanosPerSecond - 1

  /// The minimum value for the `nanos` component.
  public static let minNanos: Int32 = -maxNanos

  public let seconds: Int64
  public let nanos: Int32

  /// Create a new instance, validating the inputs.
  ///
  /// - Parameters:
  ///   - seconds: the number of seconds in the span of time.
  ///   - nanos: the number of nanoseconds in the span of time. The sign must
  ///     match the sign in the seconds. Defaults to 0.
  ///
  /// - Throws: `WKTDurationError.mismatchedSigns` if the seconds and nanoseconds
  ///     do not have matching signs.
  /// - Throws: `WKTDurationError.outOfRange` if the seconds are outside the
  ///   [`minSeconds`, `maxSeconds`] range **or** the nanoseconds are
  ///   outside the [`minNanos`, `maxNanos`] range.
  public init(seconds: Int64, nanos: Int32 = 0) throws {
    if (seconds < 0 && nanos > 0) || (seconds > 0 && nanos < 0) {
      throw WKTDurationError.mismatchedSigns
    }
    if seconds < Self.minSeconds || seconds > Self.maxSeconds {
      throw WKTDurationError.outOfRange
    }
    if nanos < Self.minNanos || nanos > Self.maxNanos {
      throw WKTDurationError.outOfRange
    }
    self.seconds = seconds
    self.nanos = nanos
  }

  private static let minSwiftDuration = Duration(
    secondsComponent: minSeconds,
    attosecondsComponent: -maxAttoseconds
  )

  private static let maxSwiftDuration = Duration(
    secondsComponent: maxSeconds,
    attosecondsComponent: maxAttoseconds
  )

  /// Creates a new instance from a Swift standard-library `Duration`.
  ///
  /// Sub-nanosecond precision (attoseconds below one nanosecond) is truncated toward zero.
  ///
  /// - Parameter duration: The `Duration` to convert.
  /// - Throws: ``WKTDurationError/outOfRange`` if the converted duration's seconds component
  ///   falls outside [``minSeconds``, ``maxSeconds``].
  public init(_ duration: Duration) throws {
    guard (Self.minSwiftDuration...Self.maxSwiftDuration).contains(duration) else {
      throw WKTDurationError.outOfRange
    }
    let (seconds, attoseconds) = duration.components
    let nanos = Int32(attoseconds / attosecondsPerNanosecond)
    try self.init(seconds: seconds, nanos: nanos)
  }

  public static func < (lhs: WKTDuration, rhs: WKTDuration) -> Bool {
    if lhs.seconds != rhs.seconds {
      return lhs.seconds < rhs.seconds
    }
    return lhs.nanos < rhs.nanos
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let string = try container.decode(String.self)
    self = try WKTDuration.fromString(string: string)
  }

  public func encode(to encoder: any Encoder) throws {
    try toString().encode(to: encoder)
  }

  func toString() throws -> String {
    if nanos == 0 {
      return String("\(seconds)s")
    }
    if seconds < 0 || (seconds == 0 && nanos < 0) {
      let nanosStr = formatNanos(nanos: abs(nanos))
      return "-\(abs(seconds)).\(nanosStr)s"
    }
    let nanosStr = formatNanos(nanos: nanos)
    return "\(seconds).\(nanosStr)s"
  }

  static func fromString(string: String) throws -> Self {
    guard string.hasSuffix("s") else {
      throw WKTDurationError.invalidFormat
    }
    let withoutSuffix = string.dropLast()

    let isNegative = withoutSuffix.hasPrefix("-")
    let unsignedStr = isNegative ? withoutSuffix.dropFirst() : withoutSuffix

    if unsignedStr.isEmpty {
      throw WKTDurationError.invalidFormat
    }

    let parts = unsignedStr.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count <= 2 else {
      throw WKTDurationError.invalidFormat
    }

    let secondsStr = parts[0].isEmpty ? "0" : String(parts[0])
    guard let seconds = Int64(secondsStr) else {
      throw WKTDurationError.invalidFormat
    }

    var nanos: Int32 = 0
    if parts.count == 2 {
      guard let pNanos = parseNanos(from: parts[1]) else {
        throw WKTDurationError.invalidFormat
      }
      nanos = pNanos
    }

    return try self.init(
      seconds: isNegative ? -seconds : seconds, nanos: isNegative ? -nanos : nanos)
  }
}

private let nanosFormatStyle = IntegerFormatStyle<Int32>(locale: Locale(identifier: "en_US_POSIX"))
  .grouping(.never)
  .precision(.integerLength(9))

func formatNanos(nanos: Int32) -> String {
  var result = nanos.formatted(nanosFormatStyle)
  // ProtoJSON requires either millisecond, microsecond, or nanosecond precision.
  if result.hasSuffix("000") {
    result.removeLast(3)
  }
  if result.hasSuffix("000") {
    result.removeLast(3)
  }
  return result
}

func parseNanos(from frac: Substring) -> Int32? {
  guard !frac.isEmpty && frac.count <= 9 else {
    return nil
  }
  let padded = frac.padding(toLength: 9, withPad: "0", startingAt: 0)
  return Int32(padded)
}

// Makes `WKTDuration` conform to the `_AnyPackable` protocol, so we can pack and unpack them from `WKTAny`.
extension WKTDuration: _AnyPackable {
  /// The type URL for `WKTDuration`: `"type.googleapis.com/google.protobuf.Duration"`.
  public static var _anyTypeUrl: String {
    return "type.googleapis.com/google.protobuf.Duration"
  }

  /// Initialize an instance of `WKTDuration` by unpacking from a `WKTAny`.
  ///
  /// - Parameter any: The `WKTAny` instance to unpack.
  /// - Throws: An error if the type URL in `any` does not match `"type.googleapis.com/google.protobuf.Duration"`,
  ///   or if deserialization fails.
  public init(fromAny any: WKTAny) throws {
    if Self._anyTypeUrl != any._type {
      throw WKTAnyError.mismatchedTypeURL
    }
    // Duration uses custom JSON encoding and is packed under the "value" field as a JSON
    // string. Check for the presence of "value" first before validating that it is a string.
    guard let v = any.fields[WKTAny.valueField] else {
      throw WKTAnyError.missingValueField
    }
    guard case let .string(s) = v else {
      throw WKTAnyError.invalidValueField
    }
    self = try Self.fromString(string: s)
  }

  /// Packs this `WKTDuration` into a `WKTStruct` representation.
  public func _pack() throws -> WKTStruct {
    return [WKTAny.valueField: .string(try self.toString())]
  }
}

/// An error type for the `WKTDuration` initializer.
///
/// - Note: As Google Cloud APIs and client libraries evolve, new error cases may be added to this
///   enumeration in minor or patch releases. Always handle unexpected cases using an `@unknown default:`
///   clause in `switch` statements.
public enum WKTDurationError: Error, Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  /// The seconds and nanosecond signs did no match.
  case mismatchedSigns
  /// The seconds or nanosecond components are out of range.
  case outOfRange
  /// Invalid format when parsing a duration from a string.
  case invalidFormat

  public var description: String {
    switch self {
    case .mismatchedSigns:
      return "The seconds and nanosecond signs did not match."
    case .outOfRange:
      return "The seconds or nanosecond components are out of range."
    case .invalidFormat:
      return "Invalid format when parsing a duration from a string."
    }
  }

  public var debugDescription: String {
    switch self {
    case .mismatchedSigns:
      return "WKTDurationError.mismatchedSigns: \(description)"
    case .outOfRange:
      return "WKTDurationError.outOfRange: \(description)"
    case .invalidFormat:
      return "WKTDurationError.invalidFormat: \(description)"
    }
  }
}

/// The number of nanoseconds in a second.
let nanosPerSecond: Int32 = 1_000_000_000

/// The number of attoseconds in a nanosecond.
private let attosecondsPerNanosecond: Int64 = 1_000_000_000

/// The maximum sub-second attoseconds magnitude (`10^18 - 1`).
private let maxAttoseconds: Int64 = 999_999_999_999_999_999
