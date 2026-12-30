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
import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) @testable import GoogleCloudStorage
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Synchronization
import Testing

private struct ZeroBackoffPolicy: BackoffPolicy {
  func backoffDelay(for state: RetryState) -> Duration { .zero }
}

private struct RecordedAttempt: Sendable {
  let clientID: Int
  let url: String
  let rangeHeader: String?
  let timeout: Duration
}

private final class TimeoutTestHTTPMock: Sendable {
  private final class InnerClient: _HTTPClientProtocol, Sendable {
    let id: Int
    let owner: TimeoutTestHTTPMock

    init(id: Int, owner: TimeoutTestHTTPMock) {
      self.id = id
      self.owner = owner
    }

    @concurrent
    func execute(request: HTTPClientRequest, timeout: Duration) async throws -> HTTPClientResponse {
      try await owner.handle(clientID: id, request: request, timeout: timeout)
    }
  }

  typealias Handler =
    @Sendable (Int, Int, HTTPClientRequest, Duration) async throws -> HTTPClientResponse

  private struct State: Sendable {
    var nextClientID = 0
    var requestIndex = 0
    var attempts: [RecordedAttempt] = []
  }

  private let state = Mutex(State())
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var attempts: [RecordedAttempt] {
    state.withLock { $0.attempts }
  }

  func makeManagedClient() -> ManagedHTTPClient {
    let id = state.withLock { s in
      let id = s.nextClientID
      s.nextClientID += 1
      return id
    }
    return ManagedHTTPClient(client: InnerClient(id: id, owner: self)) {}
  }

  private func handle(
    clientID: Int,
    request: HTTPClientRequest,
    timeout: Duration
  ) async throws -> HTTPClientResponse {
    let idx = state.withLock { s in
      let current = s.requestIndex
      s.requestIndex += 1
      s.attempts.append(
        RecordedAttempt(
          clientID: clientID,
          url: request.url,
          rangeHeader: request.headers.first(name: "Range"),
          timeout: timeout
        )
      )
      return current
    }
    return try await handler(idx, clientID, request, timeout)
  }
}

private func makeTimeoutTestClient(
  clock: any StorageClock,
  attemptTimeout: Duration? = .seconds(15),
  mock: TimeoutTestHTTPMock
) throws -> (StorageClient, StorageHTTPClientHolder) {
  let holder = StorageHTTPClientHolder(
    recycleCooldown: .zero,
    clock: clock,
    makeClient: { mock.makeManagedClient() }
  )
  let options = StorageClientOptions().with {
    $0.client = .init().with {
      $0.endpoint = "http://mock-storage.local"
      $0.credentials = try! Credentials(configuration: .anonymous)
      $0.attemptTimeout = attemptTimeout
      $0.backoffPolicy = ZeroBackoffPolicy()
    }
  }
  let client = try StorageClient(options, mock: holder, clock: clock, environment: [:])
  return (client, holder)
}

private func crc32cBase64String(for data: Data) -> String {
  var calc = CRC32CCalculator()
  calc.update(data)
  return calc.finalize()
}

private func readAll(_ handle: any ReadObjectHandleProtocol) async throws -> Data {
  var out = Data()
  for try await chunk in handle.body {
    out.append(contentsOf: chunk)
  }
  return out
}

@Suite struct ReadObjectTimeoutTests {
  struct HandshakeCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let attemptTimeout: Duration?
    let stallConfig: StallConfig
    let expectedTimeout: Duration
  }

  @Test(arguments: [
    HandshakeCase(
      testDescription: "explicit attemptTimeout overrides stallConfig",
      attemptTimeout: .seconds(12),
      stallConfig: StallConfig(minimumRateBytesPerSecond: 1024, timeout: .seconds(45)),
      expectedTimeout: .seconds(12)
    ),
    HandshakeCase(
      testDescription: "nil attemptTimeout falls back to enabled stallConfig.timeout",
      attemptTimeout: nil,
      stallConfig: StallConfig(minimumRateBytesPerSecond: 1024, timeout: .seconds(45)),
      expectedTimeout: .seconds(45)
    ),
    HandshakeCase(
      testDescription: "nil attemptTimeout with disabled stallConfig uses unboundedExecuteTimeout",
      attemptTimeout: nil,
      stallConfig: .disabled,
      expectedTimeout: unboundedExecuteTimeout
    ),
  ])
  func handshakeTimeoutResolutionAndFallbacks(_ testCase: HandshakeCase) async throws {
    let clock = TestClock()
    let payload = Data("hello".utf8)
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let (client, _) = try makeTimeoutTestClient(clock: clock, mock: mock)
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: testCase.attemptTimeout,
      stallConfig: testCase.stallConfig
    )

    let data = try await readAll(handle)
    #expect(data == payload)
    #expect(mock.attempts.count == 1)
    #expect(mock.attempts[0].timeout == testCase.expectedTimeout)
  }

  @Test func publicReadObjectInheritsClientAttemptTimeout() async throws {
    let clock = TestClock()
    let payload = Data("ok".utf8)
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let (client, _) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(9), mock: mock)

    let data = try await readAll(client.readObject(from: "bucket", object: "obj"))
    #expect(data == payload)
    #expect(mock.attempts.map(\.timeout) == [.seconds(9)])
  }

  @Test func handshakeDeadlineExceededRetriesAndRecyclesSlot() async throws {
    let clock = TestClock()
    let payload = Data("recovered".utf8)
    let mock = TimeoutTestHTTPMock { idx, _, _, _ in
      if idx == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      return HTTPClientResponse(
        status: .ok,
        headers: [
          "Content-Length": "\(payload.count)",
          "x-goog-hash": "crc32c=\(crc32cBase64String(for: payload))",
        ],
        body: .bytes(ByteBuffer(data: payload))
      )
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(5), mock: mock)

    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions(),
      attemptTimeout: .seconds(5),
      stallConfig: .disabled
    )
    let data = try await readAll(handle)

    #expect(data == payload)
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.count == 2)
    #expect(mock.attempts[0].clientID == 0)
    #expect(mock.attempts[1].clientID == 1)
  }

  @Test func remainingTimeClampsHandshakeTimeoutAndAttributesPreBodyExpiry() async throws {
    let clock = TestClock()
    let mock = TimeoutTestHTTPMock { _, _, _, _ in
      clock.advance(by: .seconds(3))
      throw HTTPClientError.deadlineExceeded
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(15), mock: mock)
    let policy = MockResumePolicy<ReadObjectDetails>(
      onError: { _, e in .resume(e) },
      remainingTime: { _ in .seconds(3) }
    )
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: ReadObjectOptions().with { $0.resumePolicy = policy },
      attemptTimeout: .seconds(15),
      stallConfig: StallConfig(minimumRateBytesPerSecond: 1000, timeout: .seconds(120))
    )

    let err = await expectError(ReadObjectError.self) {
      try await readAll(handle)
    }
    #expect(mock.attempts.map(\.timeout) == [.seconds(3)])
    #expect(holder.currentGeneration == 0)
    if case .requestError(.exhausted(.elapsedTime(_, .io(let inner)))) = err {
      #expect((inner as? HTTPClientError) == .deadlineExceeded)
    } else {
      Issue.record("Expected pre-body .requestError(.exhausted), got \(String(describing: err))")
    }
  }

  @Test func zeroByteReadEnforcesHandshakeAttemptTimeout() async throws {
    let clock = TestClock()
    let mock = TimeoutTestHTTPMock { idx, _, _, _ in
      if idx == 0 {
        throw HTTPClientError.deadlineExceeded
      }
      return HTTPClientResponse(
        status: .ok,
        headers: ["Content-Length": "0"],
        body: .bytes(ByteBuffer())
      )
    }
    let (client, holder) = try makeTimeoutTestClient(
      clock: clock, attemptTimeout: .seconds(7), mock: mock)
    let options = ReadObjectOptions().with {
      $0.range = ReadObjectRange(prefix: 0)
    }
    let handle = client.readObject(
      from: "bucket",
      object: "obj",
      options: options,
      attemptTimeout: .seconds(7),
      stallConfig: StallConfig(minimumRateBytesPerSecond: 1000, timeout: .seconds(10))
    )

    let data = try await readAll(handle)
    #expect(data.isEmpty)
    #expect(holder.currentGeneration == 1)
    #expect(mock.attempts.map(\.timeout) == [.seconds(7), .seconds(7)])
  }
}
