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
@_spi(GoogleCloudInternal) import GoogleAuth
import GoogleCloudTestHelpers
@_spi(GoogleCloudInternal) import GoogleGax
import GoogleIAMCredentialsV1
import NIOHTTP1
import Testing

private struct StaticSubjectTokenProvider: SubjectTokenProvider {
  let token: String

  func subjectToken() async throws -> String {
    token
  }
}

private struct BigQueryDatasetList: Decodable, Sendable {
  let kind: String
}

private func externalAccountProject(env: [String: String]) -> String? {
  if let project = env["EXTERNAL_ACCOUNT_PROJECT"], !project.isEmpty {
    return project
  }
  if let project = env["GOOGLE_CLOUD_PROJECT"], !project.isEmpty {
    return project
  }
  return nil
}

private func impersonationTargetEmail(env: [String: String]) -> String? {
  if let target = env["EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL"], !target.isEmpty {
    return target
  }
  if let project = externalAccountProject(env: env) {
    return "impersonation-target@\(project).iam.gserviceaccount.com"
  }
  return nil
}

private func impersonationURL(for targetEmail: String) -> URL {
  URL(
    string:
      "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/\(targetEmail):generateAccessToken"
  )!
}

private func googleOIDCIntegrationEnabled() -> Bool {
  let env = ProcessInfo.processInfo.environment
  return externalAccountProject(env: env) != nil
    && !(env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"] ?? "").isEmpty
    && (!(env["EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL"] ?? "").isEmpty
      || !(env["EXTERNAL_ACCOUNT_SUBJECT_TOKEN"] ?? "").isEmpty)
}

private func appleIDIntegrationEnabled() -> Bool {
  let env = ProcessInfo.processInfo.environment
  return externalAccountProject(env: env) != nil
    && !(env["APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"] ?? "").isEmpty
    && !(env["APPLE_ID_TOKEN"] ?? "").isEmpty
}

private func x509CertificateConfigPath(env: [String: String]) -> String? {
  if let path = env["EXTERNAL_ACCOUNT_X509_CERTIFICATE_CONFIG"], !path.isEmpty {
    return path
  }
  if let path = env["GOOGLE_API_CERTIFICATE_CONFIG"], !path.isEmpty {
    return path
  }
  return nil
}

private func x509IntegrationEnabled() -> Bool {
  let env = ProcessInfo.processInfo.environment
  return !(env["GOOGLE_WORKLOAD_IDENTITY_X509_AUDIENCE"] ?? "").isEmpty
    && x509CertificateConfigPath(env: env) != nil
}
@Suite("External Account (BYOID) Integration Tests")
struct ExternalAccountIntegrationTests {
  private func makeTempFileURL(prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "swift-auth-it-\(prefix)-\(UUID().uuidString)"
    )
  }

  private func writeOwnerOnlyTempFile(_ data: Data, to url: URL) throws {
    let created = FileManager.default.createFile(
      atPath: url.path,
      contents: data,
      attributes: [.posixPermissions: 0o600]
    )
    try #require(created, "Failed to create temporary token file at \(url.path)")
  }

  private func encodeJSON(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
  }

  private func sanitizedADCEnvironment(credentialsPath: String) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env.removeValue(forKey: "GOOGLE_CLOUD_QUOTA_PROJECT")
    env["GOOGLE_APPLICATION_CREDENTIALS"] = credentialsPath
    return env
  }

  private func fetchGoogleOIDCSubjectToken(
    env: [String: String],
    audience: String
  ) async throws -> String {
    if let staticToken = env["EXTERNAL_ACCOUNT_SUBJECT_TOKEN"], !staticToken.isEmpty {
      return staticToken
    }
    let saEmail = env["EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL"]!
    let iamClient = try IAMCredentialsClient(testClientOptions)
    let response = try await iamClient.generateIdToken(
      request: GenerateIdTokenRequest().with {
        $0.name = "projects/-/serviceAccounts/\(saEmail)"
        $0.audience = audience
        $0.includeEmail = true
      },
      options: testRetryOptions
    )
    return response.token
  }

  private func verifyAccessTokenHeaders(
    _ credentials: Credentials,
    expectedQuotaProject: String? = nil
  ) async throws {
    let headers = try await credentials.headers()
    let authHeader = headers.first(where: { $0.0.lowercased() == "authorization" })
    #expect(authHeader != nil)
    #expect(authHeader?.1.hasPrefix("Bearer ya29.") == true)

    let quotaHeader = headers.first(where: { $0.0.lowercased() == "x-goog-user-project" })
    #expect(quotaHeader?.1 == expectedQuotaProject)
  }

  // Uses BigQuery's `datasets.list` REST API (matching `google-cloud-rust`) because the shared
  // external-account test project does not have a billing account attached, and BigQuery metadata
  // listing works without billing. Going through `GoogleGax._HTTPClient` exercises end-to-end
  // universe-domain validation, header attachment, and live server-side token verification without
  // requiring a generated BigQuery v2 client.
  private func verifyBigQueryDatasetsAccess(
    _ credentials: Credentials,
    project: String
  ) async throws {
    let options = testClientOptions.with {
      $0.credentials = credentials
      $0.universeDomain = Credentials.defaultUniverseDomain
    }
    let client = try _HTTPClient(
      from: options,
      withDefaultEndpoint: "https://bigquery.googleapis.com"
    )
    let loop = _RetryLoop(options: testRetryOptions, withDefault: options, idempotent: true)
    let raw = try await loop.run { timeout in
      let request = try await client.newRequest(
        path: "/bigquery/v2/projects/\(project)/datasets",
        query: []
      )
      return try await request.rpcRaw(timeout: timeout ?? .seconds(15)).get()
    }
    let list = try JSONDecoder().decode(BigQueryDatasetList.self, from: raw.data)
    #expect(list.kind == "bigquery#datasetList")
  }

  @Test(
    "Exchanges Google OIDC token via STS and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled())
  )
  func testGoogleOIDCWorkloadIdentityFederation() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: StaticSubjectTokenProvider(token: idToken)
      ),
      audience: audience,
      subjectTokenType: .idToken
    )
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Exchanges Google OIDC token with service account impersonation by principal",
    .enabled(if: googleOIDCIntegrationEnabled())
  )
  func testGoogleOIDCImpersonationByPrincipal() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: StaticSubjectTokenProvider(token: idToken)
      ),
      audience: audience,
      subjectTokenType: .idToken
    ).with {
      $0.serviceAccountImpersonation = .init(target: .principal(targetEmail))
    }
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Exchanges Google OIDC token with service account impersonation by URL and custom lifetime",
    .enabled(if: googleOIDCIntegrationEnabled())
  )
  func testGoogleOIDCImpersonationByURLWithCustomLifetime() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: StaticSubjectTokenProvider(token: idToken)
      ),
      audience: audience,
      subjectTokenType: .idToken
    ).with {
      $0.serviceAccountImpersonation = .init(target: .url(impersonationURL(for: targetEmail))).with
      {
        $0.lifetime = .seconds(600)
      }
    }
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    let tokenProvider = try #require(credentials.accessTokenProvider)
    let token = try await tokenProvider.accessToken()
    #expect(token.token.hasPrefix("ya29."))
    let expirationDate = try #require(token.expirationDate)
    let remaining = expirationDate.timeIntervalSinceNow
    #expect(remaining > 0 && remaining <= 660)

    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Attaches x-goog-user-project header from quotaProjectID without leaking it to IAM",
    .enabled(if: googleOIDCIntegrationEnabled()),
    arguments: [false, true]
  )
  func testGoogleOIDCQuotaProjectHeader(withImpersonation: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)
    let quotaProject = "swift-sdk-test-quota-project"

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: StaticSubjectTokenProvider(token: idToken)
      ),
      audience: audience,
      subjectTokenType: .idToken
    ).with {
      $0.quotaProjectID = quotaProject
      if withImpersonation {
        $0.serviceAccountImpersonation = .init(target: .principal(targetEmail))
      }
    }
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials, expectedQuotaProject: quotaProject)
  }

  @Test(
    "Exchanges file-sourced text OIDC token via STS and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled()),
    arguments: [false, true]
  )
  func testFileSourcedText(withImpersonation: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let tokenFileURL = makeTempFileURL(prefix: "file-text")
    defer { try? FileManager.default.removeItem(at: tokenFileURL) }
    try writeOwnerOnlyTempFile(Data("\(idToken)\n".utf8), to: tokenFileURL)

    let config = ExternalAccountConfig(
      credentialSource: .file(.init(path: tokenFileURL.path)),
      audience: audience,
      subjectTokenType: .jwt
    ).with {
      if withImpersonation {
        $0.serviceAccountImpersonation = .init(target: .principal(targetEmail))
      }
    }
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Exchanges file-sourced JSON OIDC token via STS and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled())
  )
  func testFileSourcedJSON() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let tokenFileURL = makeTempFileURL(prefix: "file-json")
    defer { try? FileManager.default.removeItem(at: tokenFileURL) }
    try writeOwnerOnlyTempFile(try JSONEncoder().encode(["id_token": idToken]), to: tokenFileURL)

    let config = ExternalAccountConfig(
      credentialSource: .file(
        .init(path: tokenFileURL.path).with {
          $0.format = .json(subjectTokenFieldName: "id_token")
        }
      ),
      audience: audience,
      subjectTokenType: .jwt
    )
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Exchanges URL-sourced JSON OIDC token via STS and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled()),
    arguments: [false, true]
  )
  func testURLSourcedJSON(withImpersonation: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)
    let responseBody = try JSONEncoder().encode(["id_token": idToken])

    try await CaptureServer.withServer(
      handler: { request in
        guard request.method == .GET,
          request.uri == "/source_token",
          request.headers.first(name: "Metadata") == "True"
        else {
          return CaptureServer.Response(status: .unauthorized)
        }
        return CaptureServer.Response(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: responseBody
        )
      }
    ) { server in
      let config = ExternalAccountConfig(
        credentialSource: .url(
          .init(url: URL(string: server.url("/source_token"))!).with {
            $0.headers = ["Metadata": "True"]
            $0.format = .json(subjectTokenFieldName: "id_token")
          }
        ),
        audience: audience,
        subjectTokenType: .jwt
      ).with {
        if withImpersonation {
          $0.serviceAccountImpersonation = .init(target: .principal(targetEmail))
        }
      }
      let credentials = try Credentials(configuration: .externalAccount(config))

      try await verifyAccessTokenHeaders(credentials)
      try await verifyBigQueryDatasetsAccess(credentials, project: project)
      #expect(server.requests.count == 1)
    }
  }

  @Test(
    "Exchanges URL-sourced plain text OIDC token via STS and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled())
  )
  func testURLSourcedText() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)
    let responseBody = Data("\(idToken)\n".utf8)

    try await CaptureServer.withServer(
      handler: { request in
        guard request.method == .GET, request.uri == "/token" else {
          return CaptureServer.Response(status: .notFound)
        }
        return CaptureServer.Response(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "text/plain")]),
          body: responseBody
        )
      }
    ) { server in
      let config = ExternalAccountConfig(
        credentialSource: .url(.init(url: URL(string: server.url("/token"))!)),
        audience: audience,
        subjectTokenType: .jwt
      )
      let credentials = try Credentials(configuration: .externalAccount(config))

      try await verifyAccessTokenHeaders(credentials)
      try await verifyBigQueryDatasetsAccess(credentials, project: project)
      #expect(server.requests.count == 1)
    }
  }

  @Test(
    "Parses external_account JSON configuration and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled()),
    arguments: [false, true]
  )
  func testJSONFileSourced(withImpersonation: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let tokenFileURL = makeTempFileURL(prefix: "json-file")
    defer { try? FileManager.default.removeItem(at: tokenFileURL) }
    try writeOwnerOnlyTempFile(Data(idToken.utf8), to: tokenFileURL)

    var jsonObject: [String: Any] = [
      "type": "external_account",
      "audience": audience,
      "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
      "token_url": "https://sts.googleapis.com/v1/token",
      "credential_source": [
        "file": tokenFileURL.path
      ],
    ]
    if withImpersonation {
      jsonObject["service_account_impersonation_url"] =
        impersonationURL(for: targetEmail)
        .absoluteString
      jsonObject["service_account_impersonation"] = [
        "token_lifetime_seconds": 600
      ]
    }

    let config = try ExternalAccountConfig(configurationJSON: try encodeJSON(jsonObject))
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    if withImpersonation {
      let tokenProvider = try #require(credentials.accessTokenProvider)
      let token = try await tokenProvider.accessToken()
      let expirationDate = try #require(token.expirationDate)
      let remaining = expirationDate.timeIntervalSinceNow
      #expect(remaining > 0 && remaining <= 660)
    }
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Loads URL-sourced external_account JSON via ADC and verifies BigQuery API access",
    .enabled(if: googleOIDCIntegrationEnabled()),
    arguments: [false, true]
  )
  func testADCExternalAccount(withImpersonation: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)
    let responseBody = try encodeJSON(["id_token": idToken])

    try await CaptureServer.withServer(
      handler: { request in
        guard request.method == .GET,
          request.uri == "/source_token",
          request.headers.first(name: "Metadata") == "True"
        else {
          return CaptureServer.Response(status: .unauthorized)
        }
        return CaptureServer.Response(
          status: .ok,
          headers: HTTPHeaders([("Content-Type", "application/json")]),
          body: responseBody
        )
      }
    ) { server in
      var jsonObject: [String: Any] = [
        "type": "external_account",
        "audience": audience,
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "token_url": "https://sts.googleapis.com/v1/token",
        "credential_source": [
          "url": server.url("/source_token"),
          "headers": ["Metadata": "True"],
          "format": [
            "type": "json",
            "subject_token_field_name": "id_token",
          ],
        ],
      ]
      if withImpersonation {
        jsonObject["service_account_impersonation_url"] =
          impersonationURL(for: targetEmail)
          .absoluteString
      }

      let adcFileURL = makeTempFileURL(prefix: "adc-external-account")
      defer { try? FileManager.default.removeItem(at: adcFileURL) }
      try writeOwnerOnlyTempFile(try encodeJSON(jsonObject), to: adcFileURL)

      let credentials = try Credentials(
        configuration: .adc(),
        environment: sanitizedADCEnvironment(credentialsPath: adcFileURL.path)
      )

      try await verifyAccessTokenHeaders(credentials)
      try await verifyBigQueryDatasetsAccess(credentials, project: project)
      #expect(server.requests.count == 1)
    }
  }

  @Test(
    "Loads nested impersonated_service_account wrapping external_account via ADC",
    .enabled(if: googleOIDCIntegrationEnabled())
  )
  func testADCNestedImpersonatedServiceAccountWrappingExternalAccount() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let targetEmail = impersonationTargetEmail(env: env)!
    let idToken = try await fetchGoogleOIDCSubjectToken(env: env, audience: audience)

    let tokenFileURL = makeTempFileURL(prefix: "adc-nested-token")
    defer { try? FileManager.default.removeItem(at: tokenFileURL) }
    try writeOwnerOnlyTempFile(Data(idToken.utf8), to: tokenFileURL)

    let adcJSON: [String: Any] = [
      "type": "impersonated_service_account",
      "service_account_impersonation_url": impersonationURL(for: targetEmail).absoluteString,
      "source_credentials": [
        "type": "external_account",
        "audience": audience,
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "token_url": "https://sts.googleapis.com/v1/token",
        "credential_source": [
          "file": tokenFileURL.path
        ],
      ],
    ]
    let adcFileURL = makeTempFileURL(prefix: "adc-nested-impersonated")
    defer { try? FileManager.default.removeItem(at: adcFileURL) }
    try writeOwnerOnlyTempFile(try encodeJSON(adcJSON), to: adcFileURL)

    let credentials = try Credentials(
      configuration: .adc(),
      environment: sanitizedADCEnvironment(credentialsPath: adcFileURL.path)
    )

    try await verifyAccessTokenHeaders(credentials)
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Exchanges Apple ID token via STS and verifies BigQuery API access",
    .enabled(if: appleIDIntegrationEnabled())
  )
  func testAppleIDWorkloadIdentityFederation() async throws {
    let env = ProcessInfo.processInfo.environment
    let project = externalAccountProject(env: env)!
    let audience = env["APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE"]!
    let idToken = env["APPLE_ID_TOKEN"]!

    let config = ExternalAccountConfig(
      credentialSource: .programmatic(
        subjectTokenProvider: StaticSubjectTokenProvider(token: idToken)
      ),
      audience: audience,
      subjectTokenType: .idToken
    )
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    try await verifyBigQueryDatasetsAccess(credentials, project: project)
  }

  @Test(
    "Exchanges X.509 workload certificate over live mTLS STS",
    .enabled(if: x509IntegrationEnabled())
  )
  func testX509CertificateWorkloadIdentityFederation() async throws {
    let env = ProcessInfo.processInfo.environment
    let audience = env["GOOGLE_WORKLOAD_IDENTITY_X509_AUDIENCE"]!
    let certConfigPath = x509CertificateConfigPath(env: env)!
    let mtlsTokenURL = try #require(URL(string: "https://sts.mtls.googleapis.com/v1/token"))

    let certSource = ExternalAccountConfig.CertificateCredentialSource(
      configurationSource: .file(certConfigPath)
    ).with {
      if let trustChainPath = env["EXTERNAL_ACCOUNT_X509_TRUST_CHAIN_PATH"],
        !trustChainPath.isEmpty
      {
        $0.trustChainPath = trustChainPath
      }
    }
    let config = try ExternalAccountConfig(
      credentialSource: .certificate(certSource),
      audience: audience,
      subjectTokenType: .mtls,
      tokenURL: mtlsTokenURL
    ).with {
      if let targetEmail = env["EXTERNAL_ACCOUNT_X509_IMPERSONATION_TARGET_EMAIL"],
        !targetEmail.isEmpty
      {
        let mtlsImpURL = try #require(
          URL(
            string:
              "https://iamcredentials.mtls.googleapis.com/v1/projects/-/serviceAccounts/\(targetEmail):generateAccessToken"
          )
        )
        $0.serviceAccountImpersonation = .init(target: .url(mtlsImpURL))
      }
    }
    let credentials = try Credentials(configuration: .externalAccount(config))

    try await verifyAccessTokenHeaders(credentials)
    if let x509Project = env["EXTERNAL_ACCOUNT_X509_PROJECT"], !x509Project.isEmpty {
      try await verifyBigQueryDatasetsAccess(credentials, project: x509Project)
    }
  }
}
