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

/// Runner policy profile and fixture loader for endpoint computation conformance tests.
enum ConformanceFixture {
  static let precedencePolicy = "OPTIONS_FIRST"
  static let sharedGatewayPolicy = "REWRITE_AUTHORITY"

  static func load<T: Decodable>(_ name: String, as type: T.Type = T.self) -> T {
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
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      preconditionFailure("Failed to decode conformance fixture \(name).json: \(error)")
    }
  }
}
