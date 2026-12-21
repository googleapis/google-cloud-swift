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

import Testing
@_spi(GoogleCloudInternal) @testable import GoogleAuth

@Suite struct APIKeyCredentialsTests {
  @Test func debugDescriptionRedactsAPIKey() {
    let credentials = APIKeyCredentials(apiKey: "super-secret-api-key")
    let description = String(describing: credentials)
    let debugDescription = String(reflecting: credentials)

    #expect(!description.contains("super-secret-api-key"))
    #expect(description == "APIKeyCredentials(apiKey: \"[redacted]\")")
    #expect(debugDescription == "APIKeyCredentials(apiKey: \"[redacted]\")")
  }

  @Test func headersProducesExpectedAPIKeyHeader() async throws {
    let credentials = APIKeyCredentials(apiKey: "test-api-key")
    let headers = try await credentials.headers()

    #expect(headers == [("x-goog-api-key", "test-api-key")])
  }

  @Test(arguments: ["googleapis.com", "custom.universe.com", "apis-tpclp.goog"])
  func validateUniverseDomainSucceedsForAnyUniverse(expectedUniverse: String) async throws {
    let credentials = APIKeyCredentials(apiKey: "test-api-key")
    #expect(try await credentials.universeDomain() == .default)
    try await credentials.validateUniverseDomain(_UniverseDomain(expectedUniverse))
  }
}
