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
@_spi(GoogleCloudInternal) import GoogleWKT
import Testing

@Suite struct WKTDurationTests {
  @Test(
    "Duration initializer",
    arguments: [
      (Int64(123), Int32(456)),
      (Int64(-123), Int32(-456)),
      (Int64(123), Int32(0)),
      (Int64(-123), Int32(0)),
      (Int64(0), Int32(456)),
      (Int64(0), Int32(-456)),
    ])
  func initNormal(_ args: (Int64, Int32)) throws {
    let got = try GoogleWKT.WKTDuration(seconds: args.0, nanos: args.1)
    #expect(got.seconds == args.0)
    #expect(got.nanos == args.1)
  }

  @Test("Duration default nanos is 0")
  func defaultNanos() throws {
    let d = try GoogleWKT.WKTDuration(seconds: 42)
    #expect(d.seconds == 42)
    #expect(d.nanos == 0)
  }

  @Test(
    "Duration boundary nanos",
    arguments: [
      (Int64(1), GoogleWKT.WKTDuration.maxNanos),
      (Int64(-1), GoogleWKT.WKTDuration.minNanos),
    ])
  func boundaryNanos(_ args: (Int64, Int32)) throws {
    let d = try GoogleWKT.WKTDuration(seconds: args.0, nanos: args.1)
    #expect(d.seconds == args.0)
    #expect(d.nanos == args.1)
  }

  @Test(
    "Duration detect mismatched signs",
    arguments: [
      (Int64(123), Int32(-456)),
      (Int64(-123), Int32(456)),
    ])
  func mismatchedSigns(_ args: (Int64, Int32)) throws {
    #expect(throws: GoogleWKT.WKTDurationError.mismatchedSigns) {
      try GoogleWKT.WKTDuration(seconds: args.0, nanos: args.1)
    }
  }

  @Test(
    "Duration detect out of range seconds",
    arguments: [GoogleWKT.WKTDuration.maxSeconds + 1, GoogleWKT.WKTDuration.minSeconds - 1])
  func outOfRangeSeconds(_ seconds: Int64) throws {
    #expect(throws: GoogleWKT.WKTDurationError.outOfRange) {
      try GoogleWKT.WKTDuration(seconds: seconds, nanos: 0)
    }
  }

  @Test(
    "Duration detect out of range nanos",
    arguments: [Int32(1_000_000_000), Int32(-1_000_000_000)])
  func outOfRangeNanos(_ nanos: Int32) throws {
    #expect(throws: GoogleWKT.WKTDurationError.outOfRange) {
      try GoogleWKT.WKTDuration(seconds: 0, nanos: nanos)
    }
  }

  struct WrappedDuration: Encodable {
    let value: GoogleWKT.WKTDuration
  }

  @Test(
    "Duration JSON Encoding",
    arguments: [
      (Int64(1), Int32(0), "{\"value\":\"1s\"}"),
      (Int64(1), Int32(1000), "{\"value\":\"1.000001s\"}"),
      (Int64(1), Int32(1_000_000), "{\"value\":\"1.001s\"}"),
      (Int64(1), Int32(70_000_000), "{\"value\":\"1.070s\"}"),
      (Int64(1), Int32(70_000), "{\"value\":\"1.000070s\"}"),
      (Int64(1), Int32(70), "{\"value\":\"1.000000070s\"}"),
      (Int64(0), Int32(1), "{\"value\":\"0.000000001s\"}"),
      (Int64(-1), Int32(0), "{\"value\":\"-1s\"}"),
      (Int64(-1), Int32(-1_000_000), "{\"value\":\"-1.001s\"}"),
      (Int64(-1), Int32(-70_000_000), "{\"value\":\"-1.070s\"}"),
      (Int64(-1), Int32(-70_000), "{\"value\":\"-1.000070s\"}"),
      (Int64(-1), Int32(-70), "{\"value\":\"-1.000000070s\"}"),
      (Int64(0), Int32(-1_000_000), "{\"value\":\"-0.001s\"}"),
      (Int64(42), Int32(0), "{\"value\":\"42s\"}"),
      (Int64(-42), Int32(0), "{\"value\":\"-42s\"}"),
      (Int64(42), Int32(1_000_000), "{\"value\":\"42.001s\"}"),
      (Int64(-42), Int32(-1_000_000), "{\"value\":\"-42.001s\"}"),
      (Int64(315_576_000_000), Int32(0), "{\"value\":\"315576000000s\"}"),
      (Int64(-315_576_000_000), Int32(0), "{\"value\":\"-315576000000s\"}"),
      (Int64(315_576_000_000), Int32(999_999_999), "{\"value\":\"315576000000.999999999s\"}"),
      (Int64(-315_576_000_000), Int32(-999_999_999), "{\"value\":\"-315576000000.999999999s\"}"),
    ])
  func encodeJSON(_ args: (Int64, Int32, String)) throws {
    let duration = try GoogleWKT.WKTDuration(seconds: args.0, nanos: args.1)
    let wrapped = WrappedDuration(value: duration)
    let encoder = _ProtoJSONEncoder()
    let data = try encoder.encode(wrapped)
    let got = String(data: data, encoding: .utf8)!
    #expect(got == args.2)
  }

  struct WrappedDurationDecode: Decodable {
    let value: GoogleWKT.WKTDuration
  }

  @Test(
    "Duration JSON Decoding",
    arguments: [
      ("{\"value\":\"1s\"}", Int64(1), Int32(0)),
      ("{\"value\":\"1.001s\"}", Int64(1), Int32(1_000_000)),
      ("{\"value\":\"1.070s\"}", Int64(1), Int32(70_000_000)),
      ("{\"value\":\"1.07s\"}", Int64(1), Int32(70_000_000)),
      ("{\"value\":\"1.1s\"}", Int64(1), Int32(100_000_000)),
      ("{\"value\":\"1.12s\"}", Int64(1), Int32(120_000_000)),
      ("{\"value\":\"1.1234s\"}", Int64(1), Int32(123_400_000)),
      ("{\"value\":\"1.12345s\"}", Int64(1), Int32(123_450_000)),
      ("{\"value\":\"1.1234567s\"}", Int64(1), Int32(123_456_700)),
      ("{\"value\":\"1.12345678s\"}", Int64(1), Int32(123_456_780)),
      ("{\"value\":\"0.000000001s\"}", Int64(0), Int32(1)),
      ("{\"value\":\"-1s\"}", Int64(-1), Int32(0)),
      ("{\"value\":\"-1.070s\"}", Int64(-1), Int32(-70_000_000)),
      ("{\"value\":\"-1.001s\"}", Int64(-1), Int32(-1_000_000)),
      ("{\"value\":\"-0.001s\"}", Int64(0), Int32(-1_000_000)),
      ("{\"value\":\"42s\"}", Int64(42), Int32(0)),
      ("{\"value\":\"-42s\"}", Int64(-42), Int32(0)),
      ("{\"value\":\"42.001s\"}", Int64(42), Int32(1_000_000)),
      ("{\"value\":\"-42.001s\"}", Int64(-42), Int32(-1_000_000)),
      ("{\"value\":\"315576000000s\"}", Int64(315_576_000_000), Int32(0)),
      ("{\"value\":\"-315576000000s\"}", Int64(-315_576_000_000), Int32(0)),
      ("{\"value\":\"315576000000.999999999s\"}", Int64(315_576_000_000), Int32(999_999_999)),
      ("{\"value\":\"-315576000000.999999999s\"}", Int64(-315_576_000_000), Int32(-999_999_999)),
    ])
  func decodeJSON(_ args: (String, Int64, Int32)) throws {
    let data = Data(args.0.utf8)
    let decoder = _ProtoJSONDecoder()
    let wrapped = try decoder.decode(WrappedDurationDecode.self, from: data)
    #expect(wrapped.value.seconds == args.1)
    #expect(wrapped.value.nanos == args.2)
  }

  @Test(
    "Duration detect invalid format",
    arguments: [
      "{\"value\":\"1.1234567890s\"}",
      "{\"value\":\"1.1234567899s\"}",
      "{\"value\":\"-0.1234567891s\"}",
      "{\"value\":\"1.s\"}",
      "{\"value\":\"-1.s\"}",
    ])
  func invalidFormat(_ json: String) throws {
    let data = Data(json.utf8)
    let decoder = _ProtoJSONDecoder()
    #expect(throws: GoogleWKT.WKTDurationError.invalidFormat) {
      try decoder.decode(WrappedDurationDecode.self, from: data)
    }
  }

  @Test("Unpack Duration from Any")
  func durationAnyUnpack() throws {
    let jsonString =
      #"{"content":{"@type":"type.googleapis.com/google.protobuf.Duration","value":"123.45s"}}"#
    let data = Data(jsonString.utf8)
    let decoder = _ProtoJSONDecoder()
    let wrapped = try decoder.decode(WKTAnyTests.WrappedAny.self, from: data)
    let any = wrapped.content
    #expect(any.typeURL == "type.googleapis.com/google.protobuf.Duration")

    let got = try WKTDuration(fromAny: any)
    let want = try WKTDuration(seconds: 123, nanos: 450_000_000)
    #expect(got == want)
  }

  @Test func durationAnyUnpackMismatchedUrl() throws {
    let jsonString =
      #"{"content":{"@type":"bad","value":"123.45s"}}"#
    let data = Data(jsonString.utf8)
    let decoder = _ProtoJSONDecoder()
    let wrapped = try decoder.decode(WKTAnyTests.WrappedAny.self, from: data)
    let any = wrapped.content
    let error = #expect(throws: WKTAnyError.self) { let _ = try WKTDuration(fromAny: any) }
    #expect(error == .mismatchedTypeURL)
  }

  @Test func durationAnyUnpackMissingValue() throws {
    let jsonString =
      #"{"content":{"@type":"type.googleapis.com/google.protobuf.Duration"}}"#
    let data = Data(jsonString.utf8)
    let decoder = _ProtoJSONDecoder()
    let wrapped = try decoder.decode(WKTAnyTests.WrappedAny.self, from: data)
    let any = wrapped.content
    #expect(throws: WKTAnyError.missingValueField) {
      let _ = try WKTDuration(fromAny: any)
    }
  }

  @Test func durationAnyUnpackInvalidValue() throws {
    let jsonString =
      #"{"content":{"@type":"type.googleapis.com/google.protobuf.Duration","value":123}}"#
    let data = Data(jsonString.utf8)
    let decoder = _ProtoJSONDecoder()
    let wrapped = try decoder.decode(WKTAnyTests.WrappedAny.self, from: data)
    let any = wrapped.content
    #expect(throws: WKTAnyError.invalidValueField) {
      let _ = try WKTDuration(fromAny: any)
    }
  }

  @Test("Pack Duration into Any")
  func durationAnyPack() throws {
    let input = try WKTDuration(seconds: 123, nanos: 450_000_000)
    let any = try WKTAny(fromMessage: input)
    let wrapped = WKTAnyTests.WrappedAny(content: any)
    let encoder = _ProtoJSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(wrapped)
    let got = String(data: data, encoding: .utf8)!

    let want =
      #"{"content":{"@type":"type.googleapis.com/google.protobuf.Duration","value":"123.450s"}}"#
    #expect(got == want)
  }

  @Test("Duration Comparable")
  func comparable() throws {
    let d1 = try GoogleWKT.WKTDuration(seconds: -2, nanos: -100)
    let d2 = try GoogleWKT.WKTDuration(seconds: -1, nanos: -900_000_000)
    let d3 = try GoogleWKT.WKTDuration(seconds: -1, nanos: -100)
    let d4 = try GoogleWKT.WKTDuration(seconds: -1, nanos: 0)
    let d5 = try GoogleWKT.WKTDuration(seconds: 0, nanos: -500)
    let d6 = try GoogleWKT.WKTDuration(seconds: 0, nanos: -1)
    let d7 = try GoogleWKT.WKTDuration(seconds: 0, nanos: 0)
    let d8 = try GoogleWKT.WKTDuration(seconds: 0, nanos: 1)
    let d9 = try GoogleWKT.WKTDuration(seconds: 0, nanos: 500)
    let d10 = try GoogleWKT.WKTDuration(seconds: 0, nanos: 999_999_999)
    let d11 = try GoogleWKT.WKTDuration(seconds: 1, nanos: 0)
    let d12 = try GoogleWKT.WKTDuration(seconds: 1, nanos: 500)
    let d13 = try GoogleWKT.WKTDuration(seconds: 2, nanos: 0)

    #expect(d1 < d2)
    #expect(d2 < d3)
    #expect(d3 < d4)
    #expect(d4 < d5)
    #expect(d5 < d6)
    #expect(d6 < d7)
    #expect(d7 < d8)
    #expect(d8 < d9)
    #expect(d9 < d10)
    #expect(d10 < d11)
    #expect(d11 < d12)
    #expect(d12 < d13)

    #expect(d13 > d12)
    #expect(d12 >= d11)
    #expect(d1 <= d2)
    #expect(d1 <= d1)
    #expect(d1 >= d1)
    #expect(!(d1 < d1))
    #expect(!(d1 > d1))

    let unsorted = [d10, d3, d1, d13, d7, d2, d11, d6, d8, d4, d12, d5, d9]
    let sorted = unsorted.sorted()
    #expect(sorted == [d1, d2, d3, d4, d5, d6, d7, d8, d9, d10, d11, d12, d13])

    let range = d4...d11
    #expect(!range.contains(d3))
    #expect(range.contains(d4))
    #expect(range.contains(d7))
    #expect(range.contains(d11))
    #expect(!range.contains(d12))
  }

  @Test("Duration Hashable")
  func hashable() throws {
    let d1 = try GoogleWKT.WKTDuration(seconds: 1234, nanos: 5678)
    let d2 = try GoogleWKT.WKTDuration(seconds: 1234, nanos: 5678)
    let d3 = try GoogleWKT.WKTDuration(seconds: 1234, nanos: 9999)
    let d4 = try GoogleWKT.WKTDuration(seconds: -1234, nanos: -5678)

    #expect(d1 == d2)
    #expect(d1.hashValue == d2.hashValue)

    var set: Set<GoogleWKT.WKTDuration> = []
    set.insert(d1)
    set.insert(d2)
    set.insert(d3)
    set.insert(d4)
    #expect(set.count == 3)
    #expect(set.contains(d1))
    #expect(set.contains(d3))
    #expect(set.contains(d4))

    var dict: [GoogleWKT.WKTDuration: String] = [:]
    dict[d1] = "first"
    dict[d2] = "second"
    dict[d3] = "third"
    #expect(dict.count == 2)
    #expect(dict[d1] == "second")
    #expect(dict[d3] == "third")
  }

  @Test(
    "Duration from Swift.Duration",
    arguments: [
      (Duration.zero, Int64(0), Int32(0)),
      (Duration.seconds(42), Int64(42), Int32(0)),
      (Duration.seconds(-42), Int64(-42), Int32(0)),
      (Duration.seconds(1) + .milliseconds(500), Int64(1), Int32(500_000_000)),
      (Duration.seconds(-1) - .milliseconds(500), Int64(-1), Int32(-500_000_000)),
      (Duration.milliseconds(-500), Int64(0), Int32(-500_000_000)),
      (Duration.seconds(-1) + .milliseconds(250), Int64(0), Int32(-750_000_000)),
      (Duration.nanoseconds(1), Int64(0), Int32(1)),
      (Duration.nanoseconds(-1), Int64(0), Int32(-1)),
      // Sub-nanosecond attoseconds truncate toward zero.
      (Duration(secondsComponent: 0, attosecondsComponent: 1), Int64(0), Int32(0)),
      (Duration(secondsComponent: 0, attosecondsComponent: -1), Int64(0), Int32(0)),
      (Duration(secondsComponent: 0, attosecondsComponent: 999_999_999), Int64(0), Int32(0)),
      (Duration(secondsComponent: 0, attosecondsComponent: -999_999_999), Int64(0), Int32(0)),
      (Duration(secondsComponent: 1, attosecondsComponent: 1_500_000_000), Int64(1), Int32(1)),
      (Duration(secondsComponent: -1, attosecondsComponent: -1_500_000_000), Int64(-1), Int32(-1)),
      (Duration(secondsComponent: -1, attosecondsComponent: 1), Int64(0), Int32(-999_999_999)),
      // Exact valid range boundaries.
      (
        Duration(
          secondsComponent: GoogleWKT.WKTDuration.maxSeconds,
          attosecondsComponent: 999_999_999_999_999_999
        ),
        GoogleWKT.WKTDuration.maxSeconds,
        GoogleWKT.WKTDuration.maxNanos
      ),
      (
        Duration(
          secondsComponent: GoogleWKT.WKTDuration.minSeconds,
          attosecondsComponent: -999_999_999_999_999_999
        ),
        GoogleWKT.WKTDuration.minSeconds,
        GoogleWKT.WKTDuration.minNanos
      ),
    ])
  func initFromSwiftDuration(_ args: (Duration, Int64, Int32)) throws {
    let got = try GoogleWKT.WKTDuration(args.0)
    #expect(got.seconds == args.1)
    #expect(got.nanos == args.2)
  }

  @Test(
    "Duration from out-of-range Swift.Duration throws outOfRange",
    arguments: [
      Duration(secondsComponent: GoogleWKT.WKTDuration.maxSeconds + 1, attosecondsComponent: 0),
      Duration(secondsComponent: GoogleWKT.WKTDuration.minSeconds - 1, attosecondsComponent: 0),
      Duration(
        secondsComponent: GoogleWKT.WKTDuration.maxSeconds,
        attosecondsComponent: 1_000_000_000_000_000_000
      ),
      Duration(
        secondsComponent: GoogleWKT.WKTDuration.minSeconds,
        attosecondsComponent: -1_000_000_000_000_000_000
      ),
      Duration(secondsComponent: Int64.max, attosecondsComponent: 0),
      Duration(secondsComponent: Int64.min, attosecondsComponent: 0),
      Duration(secondsComponent: Int64.max, attosecondsComponent: 1_000_000_000_000_000_000),
      Duration(secondsComponent: Int64.min, attosecondsComponent: -1_000_000_000_000_000_000),
      Duration(attoseconds: Int128.max),
      Duration(attoseconds: Int128.min),
    ])
  func initFromSwiftDurationOutOfRange(_ duration: Duration) {
    #expect(throws: GoogleWKT.WKTDurationError.outOfRange) {
      try GoogleWKT.WKTDuration(duration)
    }
  }
}
