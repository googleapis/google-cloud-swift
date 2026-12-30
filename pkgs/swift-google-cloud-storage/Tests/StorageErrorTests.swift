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
import GoogleRpc
import Testing

@Suite struct ReadObjectErrorTests {
  @Test func checksumMismatch() {
    let error = ReadObjectError.checksumMismatch(
      expected: "abc",
      actual: "xyz",
      algorithm: "crc32c"
    )
    #expect(error.description == "Checksum mismatch using crc32c: expected 'abc', got 'xyz'")
    #expect(
      error.debugDescription
        == "ReadObjectError.checksumMismatch(expected: \"abc\", actual: \"xyz\", algorithm: \"crc32c\")"
    )
  }

  @Test func invalidRangeHeader() {
    let error = ReadObjectError.invalidRangeHeader("bytes=invalid")
    #expect(error.description == "Invalid range header: 'bytes=invalid'")
    #expect(error.debugDescription == "ReadObjectError.invalidRangeHeader(\"bytes=invalid\")")
  }

  @Test func resumeFailed() {
    let underlying = RequestError.service(
      ServiceError(
        code: .unavailable,
        message: "Service Unavailable",
        httpStatusCode: 503
      )
    )
    let error = ReadObjectError.resumeFailed(bytesReceived: 1024, underlyingError: underlying)
    #expect(
      error.description
        == "Resume download failed after receiving 1024 bytes: \(underlying)"
    )
    #expect(
      error.debugDescription
        == "ReadObjectError.resumeFailed(bytesReceived: 1024, underlyingError: \(String(reflecting: underlying)))"
    )

    if case .resumeFailed(let bytesReceived, _) = error,
      let resumeRange = ReadObjectRange(fromOffset: bytesReceived)
    {
      let resumeOptions = ReadObjectOptions().with {
        $0.range = resumeRange
        $0.generation = 42
      }
      #expect(resumeOptions.range == ReadObjectRange(fromOffset: 1024))
      #expect(resumeOptions.generation == 42)
    } else {
      Issue.record("Expected ReadObjectRange(fromOffset: bytesReceived) to succeed")
    }
  }

  @Test func unexpectedServerResponse() {
    let error = ReadObjectError.unexpectedServerResponse(statusCode: 418, message: "Teapot")
    #expect(error.description == "Unexpected server response with status code 418: Teapot")
    #expect(
      error.debugDescription
        == "ReadObjectError.unexpectedServerResponse(statusCode: 418, message: \"Teapot\")"
    )
  }

  @Test func requestError() {
    let requestError = RequestError.service(
      ServiceError(
        code: .notFound,
        message: "Not Found",
        httpStatusCode: 404
      )
    )
    let error = ReadObjectError.requestError(requestError)
    let anyError: any Error = error
    #expect(error.description == "\(requestError)")
    #expect(
      error.debugDescription
        == "ReadObjectError.requestError(\(String(reflecting: requestError)))"
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }
}

@Suite struct WriteObjectErrorTests {
  @Test func unexpectedServerResponse() {
    let error = WriteObjectError.unexpectedServerResponse(statusCode: 500, message: "Server Error")
    let anyError: any Error = error
    #expect(error.description == "Unexpected server response with status code 500: Server Error")
    #expect(
      error.debugDescription
        == "WriteObjectError.unexpectedServerResponse(statusCode: 500, message: \"Server Error\")"
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }

  @Test func internalError() {
    let error = WriteObjectError.internalError("buffer overflow")
    #expect(error.description == "Internal error in upload library: buffer overflow")
    #expect(error.debugDescription == "WriteObjectError.internalError(\"buffer overflow\")")
  }

  @Test func invalidRangeHeader() {
    let error = WriteObjectError.invalidRangeHeader("invalid")
    #expect(error.description == "Invalid range header: 'invalid'")
    #expect(error.debugDescription == "WriteObjectError.invalidRangeHeader(\"invalid\")")
  }

  @Test func invalidArgument() {
    let error = WriteObjectError.invalidArgument("invalid content type")
    let anyError: any Error = error
    #expect(error.description == "Invalid upload argument: invalid content type")
    #expect(
      error.debugDescription == "WriteObjectError.invalidArgument(\"invalid content type\")"
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }

  @Test func requestError() {
    let requestError = RequestError.service(
      ServiceError(
        code: .unavailable,
        message: "Unavailable",
        httpStatusCode: 503
      )
    )
    let error = WriteObjectError.requestError(requestError)
    #expect(error.description == "\(requestError)")
    #expect(
      error.debugDescription
        == "WriteObjectError.requestError(\(String(reflecting: requestError)))"
    )
  }

  @Test func sourceError() {
    struct TestSourceError: Error, CustomStringConvertible {
      var description: String { "custom source failure" }
    }
    let error = WriteObjectError.sourceError(TestSourceError())
    #expect(error.description == "Source error: custom source failure")
  }

  @Test func fromSourceError() throws {
    let writeError = WriteObjectError.internalError("already write error")
    let resolved = try WriteObjectError.fromSourceError(writeError)
    switch resolved {
    case .internalError(let msg):
      #expect(msg == "already write error")
    default:
      Issue.record("Expected internalError")
    }

    struct GenericErr: Error {}
    let fromGeneric = try WriteObjectError.fromSourceError(GenericErr())
    switch fromGeneric {
    case .sourceError(let err):
      #expect(err is GenericErr)
    default:
      Issue.record("Expected sourceError")
    }
  }

  enum CancellationSourceInput: CaseIterable, Sendable {
    case directCancellation
    case readFailedWrappingCancellation
    case sourceErrorWrappingCancellation
    case sourceErrorWrappingReadFailedCancellation

    var error: any Error {
      switch self {
      case .directCancellation:
        CancellationError()
      case .readFailedWrappingCancellation:
        WriteObjectSourceError.readFailed(underlyingError: CancellationError())
      case .sourceErrorWrappingCancellation:
        WriteObjectError.sourceError(CancellationError())
      case .sourceErrorWrappingReadFailedCancellation:
        WriteObjectError.sourceError(
          WriteObjectSourceError.readFailed(underlyingError: CancellationError())
        )
      }
    }
  }

  @Test(arguments: CancellationSourceInput.allCases)
  func fromSourceErrorRethrowsCancellation(_ input: CancellationSourceInput) {
    #expect(throws: CancellationError.self) {
      _ = try WriteObjectError.fromSourceError(input.error)
    }
  }
}

@Suite struct CustomerEncryptionKeyErrorTests {
  @Test func invalidKeyLength() {
    let error = CustomerEncryptionKeyError.invalidKeyLength(actual: 16, expected: 32)
    let anyError: any Error = error
    #expect(
      error.description
        == "Invalid customer encryption key length: got 16 bytes, expected 32 bytes."
    )
    #expect(
      error.debugDescription
        == "CustomerEncryptionKeyError.invalidKeyLength(actual: 16, expected: 32): Invalid customer encryption key length: got 16 bytes, expected 32 bytes."
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }

  @Test func invalidBase64Key() {
    let error = CustomerEncryptionKeyError.invalidBase64Key
    let anyError: any Error = error
    #expect(
      error.description
        == "Customer encryption key is not a valid base64-encoded string."
    )
    #expect(
      error.debugDescription
        == "CustomerEncryptionKeyError.invalidBase64Key: Customer encryption key is not a valid base64-encoded string."
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }
}

@Suite struct WriteObjectSourceErrorTests {
  @Test func offsetOutOfBounds() {
    let error = WriteObjectSourceError.offsetOutOfBounds(offset: 200, size: 100)
    let anyError: any Error = error
    #expect(error.description == "Seek offset out of bounds: offset 200 exceeds size 100")
    #expect(
      error.debugDescription
        == "WriteObjectSourceError.offsetOutOfBounds(offset: 200, size: 100)"
    )
    #expect(String(reflecting: anyError) == error.debugDescription)
  }

  @Test func readFailed() {
    struct TestUnderlyingError: Error, CustomStringConvertible {
      var description: String { "disk read failure" }
    }
    let error = WriteObjectSourceError.readFailed(underlyingError: TestUnderlyingError())
    let anyError: any Error = error
    #expect(error.description == "Read from source failed: disk read failure")
    #expect(String(reflecting: anyError) == error.debugDescription)
  }
}
