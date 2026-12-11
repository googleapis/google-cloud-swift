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
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import GoogleAuth
@_spi(GoogleCloudInternal) import GoogleGax
@_spi(GoogleCloudInternal) @testable import GoogleGaxGRPC
import GoogleRpc
import SwiftProtobuf
import Synchronization
import Testing

@Suite struct GRPCClientExecuteTests {
  // A simple test service implementing mock gRPC methods.
  private struct EchoService: RegistrableRPCService {
    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
      router.registerHandler(
        forMethod: MethodDescriptor(
          service: ServiceDescriptor(package: "test", service: "Echo"),
          method: "Echo"
        ),
        deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
        serializer: ProtobufSerializer<Google_Protobuf_Empty>()
      ) { _, _ in
        StreamingServerResponse(metadata: [:]) { writer in
          try await writer.write(Google_Protobuf_Empty())
          return [:]
        }
      }

      router.registerHandler(
        forMethod: MethodDescriptor(
          service: ServiceDescriptor(package: "test", service: "Echo"),
          method: "FailWithDetails"
        ),
        deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
        serializer: ProtobufSerializer<Google_Protobuf_Empty>()
      ) { _, _ in
        let status = GoogleRPCStatus(
          code: .notFound,
          message: "The requested bucket does not exist",
          details: [
            .errorInfo(
              reason: "RESOURCE_NOT_FOUND",
              domain: "googleapis.com"
            )
          ]
        )

        var metadata = Metadata()
        metadata.replaceOrAddBinary(
          try status.serializedBytes(),
          forKey: "grpc-status-details-bin"
        )
        metadata.replaceOrAddString("application/grpc", forKey: "content-type")

        throw RPCError(
          code: .notFound,
          message: "The requested bucket does not exist",
          metadata: metadata
        )
      }

      router.registerHandler(
        forMethod: MethodDescriptor(
          service: ServiceDescriptor(package: "test", service: "Echo"),
          method: "FailWithoutDetails"
        ),
        deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
        serializer: ProtobufSerializer<Google_Protobuf_Empty>()
      ) { _, _ in
        var metadata = Metadata()
        metadata.replaceOrAddString("application/grpc", forKey: "content-type")

        throw RPCError(
          code: .unauthenticated,
          message: "Missing authentication token",
          metadata: metadata
        )
      }
    }
  }

  @Test func executeSuccess() async throws {
    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [EchoService()]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
    }
  }

  @Test func executeRpcErrorWithStatusDetails() async throws {
    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [EchoService()]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      do {
        let _: Google_Protobuf_Empty = try await client.execute(
          path: "/test.Echo/FailWithDetails",
          request: Google_Protobuf_Empty(),
          options: RequestOptions()
        )
        Issue.record("Expected execute to throw RequestError")
      } catch let requestError as RequestError {
        guard case let .service(serviceError) = requestError else {
          Issue.record("Expected .service error, got \(requestError)")
          return
        }
        #expect(serviceError.code == .notFound)
        #expect(serviceError.message == "The requested bucket does not exist")
        #expect(serviceError.details.count == 1)
        guard case let .errorInfo(info) = serviceError.details[0] else {
          Issue.record("Expected .errorInfo detail, got \(serviceError.details[0])")
          return
        }
        #expect(info.reason == "RESOURCE_NOT_FOUND")
        #expect(info.domain == "googleapis.com")
      } catch {
        Issue.record("Expected RequestError, got \(error)")
      }
    }
  }

  @Test func executeRpcErrorWithoutStatusDetails() async throws {
    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [EchoService()]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      do {
        let _: Google_Protobuf_Empty = try await client.execute(
          path: "/test.Echo/FailWithoutDetails",
          request: Google_Protobuf_Empty(),
          options: RequestOptions()
        )
        Issue.record("Expected execute to throw RequestError")
      } catch let requestError as RequestError {
        guard case let .service(serviceError) = requestError else {
          Issue.record("Expected .service error, got \(requestError)")
          return
        }
        #expect(serviceError.code == .unauthenticated)
        #expect(serviceError.message == "Missing authentication token")
        #expect(serviceError.details.isEmpty)
      } catch {
        Issue.record("Expected RequestError, got \(error)")
      }
    }
  }

  @Test func executeConnectionFailure() async throws {
    // Attempting to connect to an unopened port on localhost with plaintext
    let endpoint = "http://127.0.0.1:1"
    var clientOptions = ClientOptions()
    clientOptions.endpoint = endpoint
    clientOptions.credentials = try Credentials(configuration: .anonymous)

    let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
    defer {
      client.close()
    }

    do {
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
      Issue.record("Expected execute to fail")
    } catch let requestError as RequestError {
      // Must be mapped to .io error
      guard case .io = requestError else {
        Issue.record("Expected .io error for connection failure, got \(requestError)")
        return
      }
    } catch {
      Issue.record("Expected RequestError, got \(error)")
    }
  }

  @Test(arguments: [
    // Uses ClientOptions.quotaProject when RequestOptions.quotaProject is nil
    (clientQuota: "client-quota-proj", requestQuota: nil as String?, expected: "client-quota-proj"),
    // RequestOptions.quotaProject overrides ClientOptions.quotaProject
    (
      clientQuota: "client-quota-proj",
      requestQuota: "request-quota-proj",
      expected: "request-quota-proj"
    ),
  ])
  func executeQuotaProjectPrecedence(
    clientQuota: String?,
    requestQuota: String?,
    expected: String
  ) async throws {
    actor MetadataCollector {
      var userProjects: [String] = []
      func record(_ values: [String]) {
        userProjects = values
      }
    }
    let collector = MetadataCollector()

    struct InspectingEchoService: RegistrableRPCService {
      let collector: MetadataCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let values = request.metadata[stringValues: _HeaderNames.userProject].map { String($0) }
          await collector.record(values)
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [InspectingEchoService(collector: collector)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)
      clientOptions.quotaProject = clientQuota

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let requestOptions = RequestOptions().with { $0.quotaProject = requestQuota }
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: requestOptions
      )
      #expect(await collector.userProjects == [expected])
    }
  }

  @Test func executeRequestOptionsHeaders() async throws {
    actor MetadataCollector {
      var idempotencyTokens: [String] = []
      var customHeaders: [String] = []
      var multiHeaders: [String] = []
      var authorizations: [String] = []
      var apiKeys: [String] = []
      var userProjects: [String] = []
      var apiClients: [String] = []
      var requestParams: [String] = []

      func record(
        token: [String], custom: [String], multi: [String], auth: [String], key: [String],
        userProject: [String], apiClient: [String], params: [String]
      ) {
        idempotencyTokens = token
        customHeaders = custom
        multiHeaders = multi
        authorizations = auth
        apiKeys = key
        userProjects = userProject
        apiClients = apiClient
        requestParams = params
      }
    }
    let collector = MetadataCollector()

    struct InspectingEchoService: RegistrableRPCService {
      let collector: MetadataCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let tokenValues = request.metadata[stringValues: "x-goog-gcs-idempotency-token"].map {
            String($0)
          }
          let customValues = request.metadata[stringValues: "x-custom-header"].map { String($0) }
          let multiValues = request.metadata[stringValues: "x-multi-header"].map { String($0) }
          let authValues = request.metadata[stringValues: "authorization"].map { String($0) }
          let keyValues = request.metadata[stringValues: "x-goog-api-key"].map { String($0) }
          let projectValues = request.metadata[stringValues: "x-goog-user-project"].map {
            String($0)
          }
          let clientValues = request.metadata[stringValues: "x-goog-api-client"].map { String($0) }
          let paramValues = request.metadata[stringValues: "x-goog-request-params"].map {
            String($0)
          }
          await collector.record(
            token: tokenValues,
            custom: customValues,
            multi: multiValues,
            auth: authValues,
            key: keyValues,
            userProject: projectValues,
            apiClient: clientValues,
            params: paramValues
          )
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [InspectingEchoService(collector: collector)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let requestOptions = RequestOptions().with {
        $0.headers = [
          ("x-multi-header", "first"),
          ("x-multi-header", "second"),
        ]
        $0.headers["x-goog-gcs-idempotency-token"] = "token-12345"
        $0.headers["X-Custom-Header"] = "overridden-val"
        $0.headers["x-custom-header"] = "custom-val"
        $0.headers["authorization"] = "Bearer bad-token"
        $0.headers["x-goog-api-key"] = "bad-key"
        $0.headers["x-goog-user-project"] = "bad-project"
        $0.headers["x-goog-api-client"] = "bad-client"
        $0.headers["x-goog-request-params"] = "bad-params"
      }
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: requestOptions,
        routingParams: ["foo=bar"]
      )
      #expect(await collector.idempotencyTokens == ["token-12345"])
      #expect(await collector.customHeaders == ["custom-val"])
      #expect(await collector.multiHeaders == ["first", "second"])
      #expect(await collector.authorizations.isEmpty)
      #expect(await collector.apiKeys.isEmpty)
      #expect(await collector.userProjects.isEmpty)
      #expect(await collector.apiClients == [client.clientHeader.build()])
      #expect(await collector.requestParams == ["foo=bar"])
    }
  }

  @Test func executeDefaultClientHeader() async throws {
    actor MetadataCollector {
      var apiClients: [String] = []
      func record(_ values: [String]) {
        apiClients = values
      }
    }
    let collector = MetadataCollector()

    struct InspectingEchoService: RegistrableRPCService {
      let collector: MetadataCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let values = request.metadata[stringValues: GoogleGax._HeaderNames.apiClient].map {
            String($0)
          }
          await collector.record(values)
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [InspectingEchoService(collector: collector)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
      let recorded = await collector.apiClients
      #expect(recorded.count == 1)
      if let header = recorded.first {
        #expect(header.contains("gl-swift/"))
        #expect(header.contains("gax/"))
        #expect(header.contains("grpc/"))
        #expect(header.contains("pb/"))
        #expect(!header.contains("rest/"))
      }
    }
  }

  @Test func executeClientHeaderConfiguredAtInit() async throws {
    actor MetadataCollector {
      var apiClients: [String] = []
      func record(_ values: [String]) {
        apiClients = values
      }
    }
    let collector = MetadataCollector()

    struct InspectingEchoService: RegistrableRPCService {
      let collector: MetadataCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let values = request.metadata[stringValues: GoogleGax._HeaderNames.apiClient].map {
            String($0)
          }
          await collector.record(values)
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [InspectingEchoService(collector: collector)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(
        from: clientOptions,
        withDefaultEndpoint: endpoint,
        clientHeader: .gapic(packageVersion: "2.3.4")
      )
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
      let recorded = await collector.apiClients
      #expect(recorded.count == 1)
      if let header = recorded.first {
        #expect(header.contains("gapic/2.3.4"))
        #expect(header.contains("gl-swift/"))
        #expect(header.contains("gax/"))
        #expect(header.contains("grpc/"))
        #expect(header.contains("pb/"))
        #expect(!header.contains("rest/"))
      }
    }
  }

  @Test(arguments: [
    (
      optionUniverse: "my-custom-universe.com" as String?,
      environment: [:] as [String: String],
      expectedUniverse: "my-custom-universe.com"
    ),
    (
      optionUniverse: nil,
      environment: ["GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com"],
      expectedUniverse: "env.universe.com"
    ),
  ])
  func executeUniverseDomainMismatch(
    optionUniverse: String?,
    environment: [String: String],
    expectedUniverse: String
  ) async throws {
    let endpoint = "http://127.0.0.1:1"
    var options = ClientOptions()
    options.endpoint = endpoint
    options.universeDomain = optionUniverse
    options.credentials = try Credentials(configuration: .apiKey("test-api-key"))

    let client = try _GRPCClient(
      from: options,
      withDefaultEndpoint: endpoint,
      environment: environment
    )
    defer { client.close() }

    let error = await #expect(throws: RequestError.self) {
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
    }
    guard case let .io(underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(underlying is CredentialsError)
    #expect(String(describing: underlying).contains(expectedUniverse))
    #expect(String(describing: underlying).contains("googleapis.com"))
  }

  @Test func defaultCredentialsIgnoreUniverseDomainEnvAndCatchLegacyFileMismatch() async throws {
    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent(
      "legacy-gdu-grpc-adc-\(UUID().uuidString).json"
    )
    defer { try? FileManager.default.removeItem(at: tempFile) }
    // Omitting `"universe_domain"` in the credential file must resolve to `"googleapis.com"` in
    // `GoogleAuth` so `_GRPCClient` rejects the mismatch against `GOOGLE_CLOUD_UNIVERSE_DOMAIN`.
    try Data(
      """
      {
        "type": "authorized_user",
        "client_id": "id",
        "client_secret": "secret",
        "refresh_token": "refresh"
      }
      """.utf8
    ).write(to: tempFile)

    var options = ClientOptions()
    options.endpoint = "http://127.0.0.1:1"
    let client = try _GRPCClient(
      from: options,
      withDefaultEndpoint: "https://example.googleapis.com",
      environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": tempFile.path,
        "GOOGLE_CLOUD_UNIVERSE_DOMAIN": "env.universe.com",
      ]
    )
    defer { client.close() }

    let error = await #expect(throws: RequestError.self) {
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
    }
    guard case let .io(underlying) = error else {
      Issue.record("Expected RequestError.io, got \(String(describing: error))")
      return
    }
    #expect(underlying is CredentialsError)
    #expect(String(describing: underlying).contains("env.universe.com"))
    #expect(String(describing: underlying).contains("googleapis.com"))
  }

  @Test(arguments: [
    (
      universeDomain: "googleapis.com",
      credentials: CredentialsConfiguration.apiKey("test-api-key")
    ),
    (
      universeDomain: "my-custom-universe.com",
      credentials: .anonymous
    ),
  ])
  func executeUniverseDomainSuccess(
    universeDomain: String,
    credentials: CredentialsConfiguration
  ) async throws {
    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [EchoService()]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var options = ClientOptions()
      options.endpoint = endpoint
      options.universeDomain = universeDomain
      options.credentials = try Credentials(configuration: credentials)

      let client = try _GRPCClient(
        from: options,
        withDefaultEndpoint: endpoint,
        environment: [:]
      )
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )
    }
  }

  @Test func executeMultipleAndEmptyRoutingParams() async throws {
    actor RequestParamsCollector {
      var recorded: [[String]] = []
      func record(_ values: [String]) {
        recorded.append(values)
      }
    }
    let collector = RequestParamsCollector()

    struct InspectingEchoService: RegistrableRPCService {
      let collector: RequestParamsCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let paramValues = request.metadata[stringValues: "x-goog-request-params"].map {
            String($0)
          }
          await collector.record(paramValues)
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [InspectingEchoService(collector: collector)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      let listeningAddress = try await server.listeningAddress?.ipv4
      guard let port = listeningAddress?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint
      clientOptions.credentials = try Credentials(configuration: .anonymous)

      let client = try _GRPCClient(from: clientOptions, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let testCases: [(routingParams: [String], expectedHeader: [String])] = [
        (
          _RoutingMatcher.format([
            ("name", _RoutingMatcher.value("billingAccounts/012345", matching: [.multiWildcard])),
            (
              "destination_parent",
              _RoutingMatcher.value("organizations/67890", matching: [.multiWildcard])
            ),
          ]),
          ["name=billingAccounts%2F012345&destination_parent=organizations%2F67890"]
        ),
        (
          _RoutingMatcher.format([
            ("primary_empty", _RoutingMatcher.value("", matching: [.multiWildcard])),
            ("parent", _RoutingMatcher.value("organizations/67890", matching: [.multiWildcard])),
          ]),
          ["parent=organizations%2F67890"]
        ),
        (
          _RoutingMatcher.format([
            ("primary_empty", _RoutingMatcher.value("", matching: [.multiWildcard])),
            ("parent", _RoutingMatcher.value(nil, matching: [.multiWildcard])),
          ]),
          []
        ),
      ]
      for testCase in testCases {
        let _: Google_Protobuf_Empty = try await client.execute(
          path: "/test.Echo/Echo",
          request: Google_Protobuf_Empty(),
          options: RequestOptions(),
          routingParams: testCase.routingParams
        )
      }
      #expect(await collector.recorded == testCases.map(\.expectedHeader))
    }
  }

  @Test func executePermanentCredentialsErrorNotRetriedByRetryLoop() async throws {
    let endpoint = "http://127.0.0.1:1"
    var options = ClientOptions()
    options.endpoint = endpoint
    options.universeDomain = "custom-universe.com"
    options.credentials = try Credentials(configuration: .apiKey("test-api-key"))
    options.retryThrottler = CircuitBreaker()

    let client = try _GRPCClient(
      from: options,
      withDefaultEndpoint: endpoint,
      environment: [:]
    )
    defer { client.close() }

    let retryLoop = _RetryLoop(options: RequestOptions(), withDefault: options, idempotent: true)
    var attempts = 0
    let error = await #expect(throws: RequestError.self) {
      let _: Google_Protobuf_Empty = try await retryLoop.run(
        inner: { _ in
          attempts += 1
          return try await client.execute(
            path: "/test.Echo/Echo",
            request: Google_Protobuf_Empty(),
            options: RequestOptions()
          )
        },
        sleep: { _ in
          Issue.record("RetryLoop must not sleep on permanent CredentialsError")
        }
      )
    }
    #expect(attempts == 1)
    if case let .io(underlying)? = error {
      #expect(underlying is CredentialsError)
    } else {
      Issue.record("Expected RequestError.io(CredentialsError), got \(String(describing: error))")
    }
  }

  @Test func executeTransientCredentialsErrorRetriedByRetryLoop() async throws {
    struct TransientSubjectProvider: SubjectTokenProvider {
      func subjectToken() async throws -> String {
        throw URLError(.networkConnectionLost)
      }
    }
    final class FlakyAccessTokenProvider: AccessTokenProvider, Sendable {
      let transientError: CredentialsError
      private let calls = Mutex(0)

      init(transientError: CredentialsError) {
        self.transientError = transientError
      }

      var callCount: Int {
        calls.withLock { $0 }
      }

      func accessToken() async throws -> AccessToken {
        let current = calls.withLock { count -> Int in
          count += 1
          return count
        }
        if current == 1 {
          throw transientError
        }
        return AccessToken(token: "recovered-grpc-token")
      }
    }

    let extConfig = ExternalAccountConfig(
      credentialSource: .programmatic(subjectTokenProvider: TransientSubjectProvider()),
      audience:
        "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/p/providers/pr",
      subjectTokenType: .idToken,
      tokenURL: URL(string: "https://sts.googleapis.com/v1/token")!
    )
    let extCreds = try Credentials(configuration: .externalAccount(extConfig))
    let transientError: CredentialsError
    do {
      _ = try await extCreds.headers()
      Issue.record("Expected transient CredentialsError")
      return
    } catch let err as CredentialsError {
      transientError = err
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [EchoService()]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      guard let port = try await server.listeningAddress?.ipv4?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      let flakyProvider = FlakyAccessTokenProvider(transientError: transientError)
      var options = ClientOptions()
      options.endpoint = endpoint
      options.credentials = try Credentials(
        configuration: .accessToken(AccessTokenConfig(provider: flakyProvider))
      )
      options.retryThrottler = CircuitBreaker()

      let client = try _GRPCClient(
        from: options,
        withDefaultEndpoint: endpoint,
        environment: [:]
      )
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      let retryLoop = _RetryLoop(options: RequestOptions(), withDefault: options, idempotent: true)
      var attempts = 0
      var sleepCalls = 0
      let _: Google_Protobuf_Empty = try await retryLoop.run(
        inner: { _ in
          attempts += 1
          return try await client.execute(
            path: "/test.Echo/Echo",
            request: Google_Protobuf_Empty(),
            options: RequestOptions()
          )
        },
        sleep: { _ in
          sleepCalls += 1
        }
      )
      #expect(attempts == 2)
      #expect(sleepCalls == 1)
      #expect(flakyProvider.callCount == 2)
    }
  }

  @Test func executeIPv6LoopbackSuccess() async throws {
    actor AuthorityCollector {
      var authorities: [String] = []
      func record(_ values: [String]) {
        self.authorities = values
      }
    }
    let collector = AuthorityCollector()

    struct AuthorityInspectingEchoService: RegistrableRPCService {
      let collector: AuthorityCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let values = request.metadata[stringValues: ":authority"].map { String($0) }
          await self.collector.record(values)
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv6(host: "::1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [AuthorityInspectingEchoService(collector: collector)]
    )

    let serveTask = Task {
      try await server.serve()
    }

    let port: Int
    if let listeningPort = try? await server.listeningAddress?.ipv6?.port {
      port = listeningPort
    } else {
      server.beginGracefulShutdown()
      _ = await serveTask.result
      #if compiler(>=6.3)
        try Test.cancel("IPv6 loopback (::1) is not available in this environment")
      #else
        return
      #endif
    }

    let endpoint = "http://[::1]:\(port)"
    var clientOptions = ClientOptions()
    clientOptions.endpoint = endpoint
    clientOptions.credentials = try Credentials(configuration: .anonymous)

    let client = try _GRPCClient(
      from: clientOptions,
      withDefaultEndpoint: "https://example.googleapis.com",
      environment: [:]
    )
    #expect(client.endpoint.host == "::1")
    #expect(client.endpoint.port == port)
    #expect(client.endpoint.authority == "[::1]:\(port)")

    let rpcResult: Result<Google_Protobuf_Empty, any Error>
    do {
      rpcResult = .success(
        try await client.execute(
          path: "/test.Echo/Echo",
          request: Google_Protobuf_Empty(),
          options: RequestOptions()
        )
      )
    } catch {
      rpcResult = .failure(error)
    }

    client.close()
    server.beginGracefulShutdown()
    switch rpcResult {
    case .success:
      try await serveTask.value
    case .failure(let error):
      _ = await serveTask.result
      throw error
    }
    #expect(await collector.authorities == ["[::1]:\(port)"])
  }

  @Test func executeAuthMetadataEntityTagCacheHitOverridesAndRefresh() async throws {
    final class SpyGRPCCredentials: GRPCCredentialsProtocol, Sendable {
      struct State {
        var currentTag: EntityTag
        var currentHeaders: AuthHeaders
        var receivedTags: [EntityTag?] = []
        var notModifiedCount = 0
        var newCount = 0
      }

      let state: Mutex<State>

      init(tag: EntityTag, headers: AuthHeaders) {
        self.state = Mutex(State(currentTag: tag, currentHeaders: headers))
      }

      func rotate(tag: EntityTag, headers: AuthHeaders) {
        self.state.withLock {
          $0.currentTag = tag
          $0.currentHeaders = headers
        }
      }

      func headers(ifNoneMatch entityTag: EntityTag?) async throws -> CacheableResource<AuthHeaders>
      {
        self.state.withLock { state in
          state.receivedTags.append(entityTag)
          if let entityTag, entityTag == state.currentTag {
            state.notModifiedCount += 1
            return .notModified
          }
          state.newCount += 1
          return .new(entityTag: state.currentTag, value: state.currentHeaders)
        }
      }
    }

    struct CapturedMetadata: Sendable, Equatable {
      let authorization: [String]
      let userProject: [String]
      let customAuth: [String]
      let customHeader: [String]
      let requestParams: [String]
    }

    actor MetadataRecorder {
      var calls: [CapturedMetadata] = []
      func record(_ entry: CapturedMetadata) {
        self.calls.append(entry)
      }
    }

    let recorder = MetadataRecorder()

    struct RecordingEchoService: RegistrableRPCService {
      let recorder: MetadataRecorder
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let auth = request.metadata[stringValues: "authorization"].map { String($0) }
          let userProject = request.metadata[stringValues: _HeaderNames.userProject].map {
            String($0)
          }
          let customAuth = request.metadata[stringValues: "x-custom-auth"].map { String($0) }
          let customHeader = request.metadata[stringValues: "x-legitimate"].map { String($0) }
          let requestParams = request.metadata[stringValues: _HeaderNames.requestParams].map {
            String($0)
          }
          await self.recorder.record(
            CapturedMetadata(
              authorization: auth,
              userProject: userProject,
              customAuth: customAuth,
              customHeader: customHeader,
              requestParams: requestParams
            )
          )
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [RecordingEchoService(recorder: recorder)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      guard let port = try await server.listeningAddress?.ipv4?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      let tag1 = EntityTag()
      let tag2 = EntityTag()
      let spy = SpyGRPCCredentials(
        tag: tag1,
        headers: [
          ("Authorization", "Bearer grpc-token-1"),
          ("X-Goog-User-Project", "cred-grpc-project"),
          ("x-custom-auth", "grpc-secret"),
        ]
      )
      var clientOptions = ClientOptions()
      clientOptions.endpoint = endpoint

      let client = try _GRPCClient(
        from: clientOptions,
        withDefaultEndpoint: endpoint,
        credentials: spy
      )
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      // 1. Initial call passes nil tag.
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )

      // 2. Second call hits .notModified and reuses cached metadata.
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )

      // 3. Cache hit with per-request quotaProject, custom headers (sanitized), and routingParams.
      let overrideOptions = RequestOptions().with {
        $0.quotaProject = "request-grpc-project"
        $0.headers["x-custom-auth"] = "spoofed"
        $0.headers["authorization"] = "Bearer spoofed"
        $0.headers["x-legitimate"] = "allowed"
      }
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: overrideOptions,
        routingParams: ["bucket=my-bucket"]
      )

      // 4. Subsequent default request still observes unmodified cached baseMetadata.
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )

      // 5. Token rotation advances EntityTag and refreshes cached metadata.
      spy.rotate(
        tag: tag2,
        headers: [
          ("Authorization", "Bearer grpc-token-2"),
          ("x-goog-user-project", "cred-grpc-project-2"),
        ]
      )
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )

      // 6. Follow-up call passes tag2 and hits .notModified.
      let _: Google_Protobuf_Empty = try await client.execute(
        path: "/test.Echo/Echo",
        request: Google_Protobuf_Empty(),
        options: RequestOptions()
      )

      let recorded = await recorder.calls
      #expect(
        recorded == [
          CapturedMetadata(
            authorization: ["Bearer grpc-token-1"],
            userProject: ["cred-grpc-project"],
            customAuth: ["grpc-secret"],
            customHeader: [],
            requestParams: []
          ),
          CapturedMetadata(
            authorization: ["Bearer grpc-token-1"],
            userProject: ["cred-grpc-project"],
            customAuth: ["grpc-secret"],
            customHeader: [],
            requestParams: []
          ),
          CapturedMetadata(
            authorization: ["Bearer grpc-token-1"],
            userProject: ["request-grpc-project"],
            customAuth: ["grpc-secret"],
            customHeader: ["allowed"],
            requestParams: ["bucket=my-bucket"]
          ),
          CapturedMetadata(
            authorization: ["Bearer grpc-token-1"],
            userProject: ["cred-grpc-project"],
            customAuth: ["grpc-secret"],
            customHeader: [],
            requestParams: []
          ),
          CapturedMetadata(
            authorization: ["Bearer grpc-token-2"],
            userProject: ["cred-grpc-project-2"],
            customAuth: [],
            customHeader: [],
            requestParams: []
          ),
          CapturedMetadata(
            authorization: ["Bearer grpc-token-2"],
            userProject: ["cred-grpc-project-2"],
            customAuth: [],
            customHeader: [],
            requestParams: []
          ),
        ]
      )

      let snapshot = spy.state.withLock { $0 }
      #expect(snapshot.receivedTags == [nil, tag1, tag1, tag1, tag1, tag2])
      #expect(snapshot.newCount == 2)
      #expect(snapshot.notModifiedCount == 4)
    }
  }

  @Test func executeUnexpectedNotModifiedOnEmptyCacheIsNotRetried() async throws {
    struct BrokenGRPCCredentials: GRPCCredentialsProtocol {
      func headers(ifNoneMatch entityTag: EntityTag?) async throws -> CacheableResource<AuthHeaders>
      {
        .notModified
      }
    }

    let endpoint = "http://127.0.0.1:1"
    var options = ClientOptions()
    options.endpoint = endpoint
    options.retryThrottler = CircuitBreaker()

    let client = try _GRPCClient(
      from: options,
      withDefaultEndpoint: endpoint,
      credentials: BrokenGRPCCredentials()
    )
    defer { client.close() }

    let retryLoop = _RetryLoop(options: RequestOptions(), withDefault: options, idempotent: true)
    var attempts = 0
    let error = await #expect(throws: RequestError.self) {
      let _: Google_Protobuf_Empty = try await retryLoop.run(
        inner: { _ in
          attempts += 1
          return try await client.execute(
            path: "/test.Echo/Echo",
            request: Google_Protobuf_Empty(),
            options: RequestOptions()
          )
        },
        sleep: { _ in
          Issue.record("Unexpected .notModified must not be retried")
        }
      )
    }
    #expect(attempts == 1)
    #expect(error?._isPermanentIOError == true)
  }

  @Test func executeRealCredentialsRotateThroughGRPCMetadataCache() async throws {
    final class RotatingProvider: AccessTokenProvider, Sendable {
      let tokens: Mutex<[AccessToken]>
      init(_ tokens: [AccessToken]) {
        self.tokens = Mutex(tokens)
      }
      func accessToken() async throws -> AccessToken {
        self.tokens.withLock { $0.removeFirst() }
      }
    }

    actor AuthCollector {
      var authorizations: [String] = []
      func record(_ value: String) {
        self.authorizations.append(value)
      }
    }
    let collector = AuthCollector()

    struct AuthRecordingEchoService: RegistrableRPCService {
      let collector: AuthCollector
      func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
          forMethod: MethodDescriptor(
            service: ServiceDescriptor(package: "test", service: "Echo"),
            method: "Echo"
          ),
          deserializer: ProtobufDeserializer<Google_Protobuf_Empty>(),
          serializer: ProtobufSerializer<Google_Protobuf_Empty>()
        ) { request, _ in
          let authValues = request.metadata[stringValues: "authorization"].map { String($0) }
          if let auth = authValues.first {
            await self.collector.record(auth)
          }
          return StreamingServerResponse(metadata: [:]) { writer in
            try await writer.write(Google_Protobuf_Empty())
            return [:]
          }
        }
      }
    }

    let server = GRPCServer(
      transport: .http2NIOPosix(
        address: .ipv4(host: "127.0.0.1", port: 0),
        transportSecurity: .plaintext
      ),
      services: [AuthRecordingEchoService(collector: collector)]
    )

    try await withThrowingDiscardingTaskGroup { group in
      group.addTask {
        try await server.serve()
      }

      guard let port = try await server.listeningAddress?.ipv4?.port else {
        Issue.record("Failed to get listening port")
        server.beginGracefulShutdown()
        return
      }

      let endpoint = "http://127.0.0.1:\(port)"
      let provider = RotatingProvider([
        AccessToken(token: "real-grpc-1"),
        AccessToken(token: "real-grpc-1"),
        AccessToken(token: "real-grpc-2"),
      ])
      var options = ClientOptions()
      options.endpoint = endpoint
      options.credentials = try Credentials(
        configuration: .accessToken(AccessTokenConfig(provider: provider))
      )

      let client = try _GRPCClient(from: options, withDefaultEndpoint: endpoint)
      defer {
        client.close()
        server.beginGracefulShutdown()
      }

      for _ in 0..<3 {
        let _: Google_Protobuf_Empty = try await client.execute(
          path: "/test.Echo/Echo",
          request: Google_Protobuf_Empty(),
          options: RequestOptions()
        )
      }

      #expect(
        await collector.authorizations == [
          "Bearer real-grpc-1",
          "Bearer real-grpc-1",
          "Bearer real-grpc-2",
        ]
      )
    }
  }
}
