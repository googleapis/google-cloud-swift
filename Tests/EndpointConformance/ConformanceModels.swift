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
import GoogleAuth
import Testing

/// Runner policy profile declared for `google-cloud-swift`.
enum ConformanceProfile {
  static let precedencePolicy = "OPTIONS_FIRST"
  static let sharedGatewayPolicy = "REWRITE_AUTHORITY"
}

struct ConformanceTestFile: Decodable, Sendable {
  let universeDomainTests: [UniverseDomainCase]?
  let delegatedAuthUniverseTests: [DelegatedAuthUniverseCase]?
  let authEndpointTests: [AuthEndpointCase]?
  let legacyDefaultHostTests: [LegacyDefaultHostCase]?
  let clientEndpointTests: [ClientEndpointCase]?
  let requestPathJoinTests: [RequestPathJoinCase]?
  let sessionUriTests: [SessionURICase]?
}

struct UniverseDomainCase: Decodable, Sendable, CustomTestStringConvertible {
  let id: String
  let description: String
  let ruleIds: [String]
  let layer: String
  let precedencePolicy: String?
  let configuredUniverseDomain: String?
  let credentialJsonUniverseDomain: String?
  let aliasUniverseDomain: String?
  let environment: [String: String]?
  let expectedUniverseDomain: String?
  let expectedError: String?

  var testDescription: String { "\(id): \(description)" }
}

struct DelegatedAuthUniverseCase: Decodable, Sendable, CustomTestStringConvertible {
  struct Layer: Decodable, Sendable {
    let kind: String
    let declaredUniverseDomain: String?
    let impersonationUrl: String?
  }

  struct ExpectedUniverse: Decodable, Sendable {
    let outerUniverseDomain: String
    let leafSourceUniverseDomain: String
  }

  let id: String
  let description: String
  let ruleIds: [String]
  let configuredUniverseDomain: String?
  let layers: [Layer]
  let environment: [String: String]?
  let expectedUniverse: ExpectedUniverse?
  let expectedError: String?

  var testDescription: String { "\(id): \(description)" }
}

struct AuthEndpointCase: Decodable, Sendable, CustomTestStringConvertible {
  struct ServiceTemplate: Decodable, Sendable {
    let service: String
    let path: String
  }

  struct FixedInput: Decodable, Sendable {
    let rawUrl: String
    let requireNonRootPath: Bool?
    let allowQuery: Bool?
  }

  let id: String
  let description: String
  let ruleIds: [String]
  let template: ServiceTemplate?
  let fixed: FixedInput?
  let universeDomain: String
  let expectedUrl: String?
  let expectedError: String?

  var testDescription: String { "\(id): \(description)" }
}

struct LegacyDefaultHostCase: Decodable, Sendable, CustomTestStringConvertible {
  struct ExpectedKind: Decodable, Sendable {
    let serviceTemplate: String?
    let fixedDefault: ExpectedFixed?
  }

  struct ExpectedFixed: Decodable, Sendable {
    let scheme: String
    let host: String
    let uriHost: String
    let port: Int
    let basePath: String
    let authority: String
  }

  let id: String
  let description: String
  let ruleIds: [String]
  let rawDefaultEndpoint: String
  let transportProfile: String
  let expectedKind: ExpectedKind?
  let expectedError: String?

  var testDescription: String { "\(id): \(description)" }
}

struct ClientEndpointCase: Decodable, Sendable, CustomTestStringConvertible {
  struct ExpectedEndpoint: Decodable, Sendable {
    let scheme: String
    let isSecure: Bool
    let host: String
    let uriHost: String
    let port: Int
    let basePath: String
    let universeDomain: String
    let authority: String
    let routingMode: String
  }

  let id: String
  let description: String
  let ruleIds: [String]
  let transportProfile: String
  let sharedGatewayPolicy: String?
  let serviceTemplate: String?
  let fixedDefault: String?
  let universeDomain: String?
  let endpointOverride: String?
  let expectedEndpoint: ExpectedEndpoint?
  let expectedError: String?

  var testDescription: String { "\(id): \(description)" }
}

struct RequestPathJoinCase: Decodable, Sendable, CustomTestStringConvertible {
  let id: String
  let description: String
  let ruleIds: [String]
  let endpointOverride: String
  let rawPath: String?
  let percentEncodedPath: String?
  let expectedUrl: String

  var testDescription: String { "\(id): \(description)" }
}

struct SessionURICase: Decodable, Sendable, CustomTestStringConvertible {
  struct ExpectedRequest: Decodable, Sendable {
    let scheme: String
    let dialHost: String
    let dialPort: Int
    let percentEncodedPath: String
    let percentEncodedQuery: String
    let hostHeader: String
  }

  let id: String
  let description: String
  let ruleIds: [String]
  let sharedGatewayPolicy: String?
  let serviceTemplate: String?
  let fixedDefault: String?
  let universeDomain: String
  let endpointOverride: String?
  let sessionUri: String
  let expectedRequest: ExpectedRequest?
  let expectedError: String?

  var testDescription: String { "\(id): \(description)" }
}

func loadConformanceFixture(_ name: String) -> ConformanceTestFile {
  guard
    let url = Bundle.module.url(
      forResource: name,
      withExtension: "json",
      subdirectory: "Fixtures"
    )
  else {
    preconditionFailure("Missing conformance fixture \(name).json in Bundle.module")
  }
  do {
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(ConformanceTestFile.self, from: data)
  } catch {
    preconditionFailure("Failed to decode conformance fixture \(name).json: \(error)")
  }
}

struct StaticSubjectTokenProvider: SubjectTokenProvider {
  func subjectToken() async throws -> String {
    "synthetic-subject-token"
  }
}

enum SyntheticAuthFixtures {
  /// Synthetic 2048-bit PKCS#8 RSA private key for deterministic offline credential construction.
  private static let pkcs8PEM = """
    -----BEGIN PRIVATE KEY-----
    MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCcPLcw48+yRt5f
    CXKKIHnvNZHuiriD1nrP17OQpHDTkWTq5+ynEDusFXkauFCbUJHrSOTokXDFHZlu
    3HRWM2tRxg8IZODpExgKtqYhS5peJ5iY8Q6Ur1+WvhBln4M5VMtjW2YiN+zrkiCY
    p04KygGo1UZ92ocBpiSOSkqqXoQj+AqBHRGLK3GPmCLqxgzMk2VGGmpTU1mTLN6O
    2CtFkqPmcadypG0vlEbkUYunQud/MhyDb6ArhwrJQa6X6iOvbar7yxaOy0xix/Xk
    s/hcMyVySrjv2/K/LbaVuEOhhseL/gcI0bP8qvn0dZ8c5l9KcdX/fr6aFcrTcqlu
    u4wdNMv5AgMBAAECggEAMTB2dqiK2DSyx1Yony9ZZIRHtUQskqmA0hY13SjAswOY
    M9MgMXsNZoD+N3jnO/cScfLpywUbbZwDliFHaWpX9A945Sopm4gc7iaSSHJOoC00
    QJbIgexzGnktnWkqve6h+F6q2cQkzggcRiOKkSAHhLndLzuRfOXrpXbjah9G2DG9
    5CIWjY/VdZQrwWrmzkY2WJVoW52Cfj5TBmCbpNk0Rdbv5q1957TGscQKELxp3wt9
    ash4KGg2NlAP/fjRLs+X+9/dSxV8RHnovxPnXVy5XDcGisSX8rHjsjV3rZTs2Nls
    ug1kJcAgg9i51wgsvE8Fu3lzLC3ewYmpilI5O8XA9wKBgQDafd7Hu7LMP9UisX4y
    FTuxLZUoeN7erutAWzO8deyTFM/BW1blzQBHCAUA1cMPftdFaFPfgBaz6CkikhMv
    0ySPjyyKsVDVObKCKo0XxISrdiuqE1K62Yn/gfyh8ZdEv+qkJvz1XaBb8DrlbpqK
    EAXeLsckPV6lUqcv7BhojdeTmwKBgQC3Duy9rw8yxWpvfRubsuT7CQ7p6YTM1KAx
    egNiKBGx6sj3KWGVcJPCPZkaD1+XJO6zhOqyL5/syviFTDuyEIWYBaY0odJwb7Vg
    KVXdBa5UwI6DYmsZAAAOP1wywwQrYuqwuVhy3+09iKPkGOJ4I32Kw5HYvJ79qL19
    sRE0/e3p+wKBgFG/8MAYuaB0bcHKWWZRzYDQhlObTgBRwFHXDfeAw+CQU9+L1mqr
    FmR9WqniUVaV5ePhUih424W64tE9iJJHVRGlx0upZo4xRVowo5P2ApHI6DN9gWHK
    DTkdoLHTG/8sM5XxxInl2x8rNk4r4QSxVBC6veYQVD5VO5rRopxUHgnrAoGAeHZq
    1hw4PSnqc7l5jIk54/S/CrDwAja9wDFRvqstkc42N2fU3pl5sq4EbUDGn9je9+W0
    6FMsw4+B4X4cHn5+216EVEhVCkaIreIlrc/KO92HKvB+F7KHVtjdHE53FPIADRG7
    IcU4AnFDoJu7lGGOgN1Xwa/GVJhRMkBuWVfs0zcCgYEAlP9KCxjRXtcJEnB81uHx
    sjUYPwyP5KbyYnl9LRbqfvZPIMgV2BIl+wOLUhSFYpxsDK3Otf/SyKm3qkifT4E2
    TEsACTOH4L3aH53EIDbugMPAyMbsTZfR4EK2zGi1QOl0hjZ+kUSNcPlDAUK9vXfF
    1ARUsyX+ffQ++dMyCItdcEg=
    -----END PRIVATE KEY-----
    """

  static let defaultImpersonationURL =
    "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/target@proj.iam.gserviceaccount.com:generateAccessToken"

  static func serviceAccountDictionary(universeDomain: String? = nil) -> [String: Any] {
    var dict: [String: Any] = [
      "type": "service_account",
      "project_id": "test-project-id",
      "private_key_id": "test-private-key-id",
      "private_key": pkcs8PEM,
      "client_email": "source@test-project.iam.gserviceaccount.com",
    ]
    if let universeDomain {
      dict["universe_domain"] = universeDomain
    }
    return dict
  }

  static func authorizedUserDictionary(universeDomain: String? = nil) -> [String: Any] {
    var dict: [String: Any] = [
      "type": "authorized_user",
      "client_id": "test-client-id",
      "client_secret": "test-client-secret",
      "refresh_token": "test-refresh-token",
    ]
    if let universeDomain {
      dict["universe_domain"] = universeDomain
    }
    return dict
  }

  static func makeJSONData(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  static func withTempJSONFile<T>(
    _ object: [String: Any],
    body: (String) async throws -> T
  ) async throws -> T {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("endpoint-conformance-\(UUID().uuidString).json")
    try makeJSONData(object).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url.path)
  }

  static func makeDelegatedJSONDictionary(
    layers: ArraySlice<DelegatedAuthUniverseCase.Layer>
  ) throws -> [String: Any] {
    guard let first = layers.first else {
      preconditionFailure("Delegated auth test must include at least one layer")
    }
    switch first.kind {
    case "SERVICE_ACCOUNT":
      return serviceAccountDictionary(universeDomain: first.declaredUniverseDomain)
    case "AUTHORIZED_USER":
      return authorizedUserDictionary(universeDomain: first.declaredUniverseDomain)
    case "IMPERSONATED_FIXED_URL":
      let source = try makeDelegatedJSONDictionary(layers: layers.dropFirst())
      var dict: [String: Any] = [
        "type": "impersonated_service_account",
        "service_account_impersonation_url": first.impersonationUrl ?? defaultImpersonationURL,
        "source_credentials": source,
      ]
      if let declared = first.declaredUniverseDomain {
        dict["universe_domain"] = declared
      }
      return dict
    default:
      preconditionFailure("Unsupported ADC JSON layer kind: \(first.kind)")
    }
  }
}
