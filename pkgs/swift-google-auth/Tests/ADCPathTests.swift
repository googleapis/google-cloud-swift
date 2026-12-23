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
import SystemPackage
import Testing

@testable import GoogleAuth

@Suite("ADC Path Resolution Tests")
struct ADCPathTests {
  @Test("ADC well-known path Windows")
  func wellKnownPathWindows() {
    let env = ["APPDATA": "C:/Users/foo"]
    let path = resolveWellKnownADCPathWindows(environment: env)

    // Check the string directly as FilePath normalizes to the OS
    var expected = FilePath("C:/Users/foo")
    expected.append("gcloud")
    expected.append("application_default_credentials.json")
    #expect(path == expected)
  }

  @Test("ADC well-known path Windows no APPDATA")
  func wellKnownPathWindowsNoAppData() {
    let env: [String: String] = [:]
    let path = resolveWellKnownADCPathWindows(environment: env)
    #expect(path == nil)
  }

  @Test("ADC well-known path Windows empty APPDATA")
  func wellKnownPathWindowsEmptyAppData() {
    let env = ["APPDATA": ""]
    let path = resolveWellKnownADCPathWindows(environment: env)
    #expect(path == nil)
  }

  @Test("ADC well-known path POSIX")
  func wellKnownPathPOSIX() {
    let env = ["HOME": "/home/foo"]
    let path = resolveWellKnownADCPathPOSIX(environment: env)

    var expected = FilePath("/home/foo")
    expected.append(".config")
    expected.append("gcloud")
    expected.append("application_default_credentials.json")
    #expect(path == expected)
  }

  @Test("ADC well-known path POSIX no HOME")
  func wellKnownPathPOSIXNoHome() {
    let env: [String: String] = [:]
    let path = resolveWellKnownADCPathPOSIX(environment: env)
    #expect(path == nil)
  }

  @Test("ADC well-known path POSIX empty HOME")
  func wellKnownPathPOSIXEmptyHome() {
    let env = ["HOME": ""]
    let path = resolveWellKnownADCPathPOSIX(environment: env)
    #expect(path == nil)
  }

  @Test("ADC path from environment")
  func pathFromEnv() {
    let env = ["GOOGLE_APPLICATION_CREDENTIALS": "/foo/bar.json"]
    let path = resolveADCPath(environment: env)
    #expect(path == .environmentVariable(FilePath("/foo/bar.json")))
  }

  @Test("ADC path empty environment variable falls back to well-known path")
  func pathFromEmptyEnvFallsBackToWellKnown() {
    #if os(Windows)
      let env = [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "APPDATA": "C:/Users/foo",
      ]
      var expected = FilePath("C:/Users/foo")
      expected.append("gcloud")
      expected.append("application_default_credentials.json")
    #else
      let env = [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "HOME": "/home/foo",
      ]
      var expected = FilePath("/home/foo")
      expected.append(".config")
      expected.append("gcloud")
      expected.append("application_default_credentials.json")
    #endif

    let path = resolveADCPath(environment: env)
    #expect(path == .wellKnown(expected))
  }

  @Test("ADC path empty environment variable returns nil when well-known env is unset or empty")
  func pathFromEmptyEnvReturnsNilWhenWellKnownUnsetOrEmpty() {
    #expect(resolveADCPath(environment: ["GOOGLE_APPLICATION_CREDENTIALS": ""]) == nil)
    #expect(
      resolveADCPath(environment: [
        "GOOGLE_APPLICATION_CREDENTIALS": "",
        "HOME": "",
        "APPDATA": "",
      ]) == nil
    )
  }

  struct CertificateConfigPathCase: Sendable, CustomTestStringConvertible {
    let name: String
    let environment: [String: String]
    let expected: String?

    var testDescription: String { name }
  }

  @Test(
    "Resolves well-known certificate_config.json path with env precedence",
    arguments: [
      CertificateConfigPathCase(
        name: "GOOGLE_API_CERTIFICATE_CONFIG takes precedence verbatim",
        environment: [
          "GOOGLE_API_CERTIFICATE_CONFIG": "/etc/custom/certificate_config.json",
          "CLOUDSDK_CONFIG": "/etc/gcloud",
          "HOME": "/home/alice",
          "APPDATA": "/home/alice/appdata",
        ],
        expected: "/etc/custom/certificate_config.json"
      ),
      CertificateConfigPathCase(
        name: "GOOGLE_API_CERTIFICATE_CONFIG preserves tilde paths verbatim without expansion",
        environment: [
          "GOOGLE_API_CERTIFICATE_CONFIG": "~/custom/certificate_config.json",
          "HOME": "/home/alice",
        ],
        expected: "~/custom/certificate_config.json"
      ),
      CertificateConfigPathCase(
        name: "CLOUDSDK_CONFIG takes precedence when GOOGLE_API_CERTIFICATE_CONFIG is empty",
        environment: [
          "GOOGLE_API_CERTIFICATE_CONFIG": "",
          "CLOUDSDK_CONFIG": "/etc/gcloud-cfg",
          "HOME": "/home/alice",
          "APPDATA": "/home/alice/appdata",
        ],
        expected: FilePath("/etc/gcloud-cfg").appending("certificate_config.json").string
      ),
      CertificateConfigPathCase(
        name: "empty CLOUDSDK_CONFIG falls back to well-known location",
        environment: [
          "GOOGLE_API_CERTIFICATE_CONFIG": "",
          "CLOUDSDK_CONFIG": "",
          "HOME": "/home/alice",
          "APPDATA": "C:/Users/alice",
        ],
        expected: {
          #if os(Windows)
            var path = FilePath("C:/Users/alice")
            path.append("gcloud")
            path.append("certificate_config.json")
            return path.string
          #else
            var path = FilePath("/home/alice")
            path.append(".config")
            path.append("gcloud")
            path.append("certificate_config.json")
            return path.string
          #endif
        }()
      ),
      CertificateConfigPathCase(
        name: "returns nil when all certificate discovery env vars are unset or empty",
        environment: [
          "GOOGLE_API_CERTIFICATE_CONFIG": "",
          "CLOUDSDK_CONFIG": "",
          "HOME": "",
          "APPDATA": "",
        ],
        expected: nil
      ),
    ]
  )
  func resolvesWellKnownCertificateConfigPath(testCase: CertificateConfigPathCase) {
    #expect(
      resolveWellKnownCertificateConfigPath(environment: testCase.environment) == testCase.expected
    )
  }

  @Test(
    "Resolves well-known Windows certificate_config.json path",
    arguments: [
      CertificateConfigPathCase(
        name: "APPDATA set",
        environment: ["APPDATA": "C:/Users/alice"],
        expected: {
          var path = FilePath("C:/Users/alice")
          path.append("gcloud")
          path.append("certificate_config.json")
          return path.string
        }()
      ),
      CertificateConfigPathCase(
        name: "APPDATA empty",
        environment: ["APPDATA": ""],
        expected: nil
      ),
      CertificateConfigPathCase(
        name: "APPDATA unset",
        environment: [:],
        expected: nil
      ),
    ]
  )
  func resolvesWellKnownCertificateConfigPathWindows(testCase: CertificateConfigPathCase) {
    #expect(
      resolveWellKnownCertificateConfigPathWindows(environment: testCase.environment)?.string
        == testCase.expected
    )
  }

  @Test(
    "Resolves well-known POSIX certificate_config.json path",
    arguments: [
      CertificateConfigPathCase(
        name: "HOME set",
        environment: ["HOME": "/home/alice"],
        expected: {
          var path = FilePath("/home/alice")
          path.append(".config")
          path.append("gcloud")
          path.append("certificate_config.json")
          return path.string
        }()
      ),
      CertificateConfigPathCase(
        name: "HOME empty",
        environment: ["HOME": ""],
        expected: nil
      ),
      CertificateConfigPathCase(
        name: "HOME unset",
        environment: [:],
        expected: nil
      ),
    ]
  )
  func resolvesWellKnownCertificateConfigPathPOSIX(testCase: CertificateConfigPathCase) {
    #expect(
      resolveWellKnownCertificateConfigPathPOSIX(environment: testCase.environment)?.string
        == testCase.expected
    )
  }
}
