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
package import SystemPackage

/// Represents the location of an Application Default Credentials (ADC) file.
package enum ADCPath: Equatable, Sendable {
  /// The path specified explicitly by the `GOOGLE_APPLICATION_CREDENTIALS` environment variable.
  case environmentVariable(FilePath)
  /// The well-known file location managed by `gcloud auth application-default login`.
  case wellKnown(FilePath)
}

/// Resolves the candidate ADC file path based on environment variables and platform conventions.
///
/// Follows the discovery order defined for [Application Default Credentials](https://cloud.google.com/docs/authentication/application-default-credentials):
/// 1. If `GOOGLE_APPLICATION_CREDENTIALS` is set to a non-empty value in `environment`, returns `.environmentVariable`.
///    An empty value is treated as unset.
/// 2. Otherwise, returns `.wellKnown` if the platform-specific well-known directory can be resolved.
///
/// - Parameter environment: The environment variable dictionary to inspect.
/// - Returns: An `ADCPath` if a path is resolved, or `nil` if no candidate file path is available.
package func resolveADCPath(
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> ADCPath? {
  if let envCreds = nonEmpty(environment["GOOGLE_APPLICATION_CREDENTIALS"]) {
    return .environmentVariable(FilePath(envCreds))
  }

  #if os(Windows)
    if let wellKnown = resolveWellKnownADCPathWindows(environment: environment) {
      return .wellKnown(wellKnown)
    }
  #else
    if let wellKnown = resolveWellKnownADCPathPOSIX(environment: environment) {
      return .wellKnown(wellKnown)
    }
  #endif

  return nil
}

/// Resolves the well-known ADC file path on Windows according to [AIP-4113](https://google.aip.dev/auth/4113).
///
/// Expected path: `%APPDATA%\gcloud\application_default_credentials.json`.
///
/// - Parameter environment: The environment variable dictionary containing `%APPDATA%`.
/// - Returns: The resolved `FilePath`, or `nil` if `APPDATA` is unset or empty.
package func resolveWellKnownADCPathWindows(
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> FilePath? {
  guard let appData = nonEmpty(environment["APPDATA"]) else {
    return nil
  }
  var path = FilePath(appData)
  path.append("gcloud")
  path.append("application_default_credentials.json")
  return path
}

/// Resolves the well-known ADC file path on POSIX platforms according to [AIP-4110](https://google.aip.dev/auth/4110) and [AIP-4113](https://google.aip.dev/auth/4113).
///
/// Expected path: `$HOME/.config/gcloud/application_default_credentials.json`.
///
/// - Parameter environment: The environment variable dictionary containing `$HOME`.
/// - Returns: The resolved `FilePath`, or `nil` if `HOME` is unset or empty.
package func resolveWellKnownADCPathPOSIX(
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> FilePath? {
  guard let home = nonEmpty(environment["HOME"]) else {
    return nil
  }
  var path = FilePath(home)
  path.append(".config")
  path.append("gcloud")
  path.append("application_default_credentials.json")
  return path
}

/// Resolves the default workload certificate configuration file path (`certificate_config.json`).
///
/// Discovery order:
/// 1. `GOOGLE_API_CERTIFICATE_CONFIG` environment variable, if non-empty.
/// 2. `$CLOUDSDK_CONFIG/certificate_config.json`, if `CLOUDSDK_CONFIG` is non-empty
///    (matching `gcloud`, `google-auth-library-java`, and `google-auth-library-nodejs`).
/// 3. Platform well-known `gcloud` location:
///    - Windows: `%APPDATA%\gcloud\certificate_config.json`
///    - POSIX: `$HOME/.config/gcloud/certificate_config.json`
func resolveWellKnownCertificateConfigPath(
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> String? {
  if let envConfigPath = nonEmpty(environment["GOOGLE_API_CERTIFICATE_CONFIG"]) {
    return envConfigPath
  }

  if let cloudSDKConfig = nonEmpty(environment["CLOUDSDK_CONFIG"]) {
    var path = FilePath(cloudSDKConfig)
    path.append("certificate_config.json")
    return path.string
  }

  #if os(Windows)
    return resolveWellKnownCertificateConfigPathWindows(environment: environment)?.string
  #else
    return resolveWellKnownCertificateConfigPathPOSIX(environment: environment)?.string
  #endif
}

/// Resolves the well-known workload certificate configuration file path on Windows.
///
/// Expected path: `%APPDATA%\gcloud\certificate_config.json`.
///
/// - Parameter environment: The environment variable dictionary containing `%APPDATA%`.
/// - Returns: The resolved `FilePath`, or `nil` if `APPDATA` is unset or empty.
func resolveWellKnownCertificateConfigPathWindows(
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> FilePath? {
  guard let appData = nonEmpty(environment["APPDATA"]) else {
    return nil
  }
  var path = FilePath(appData)
  path.append("gcloud")
  path.append("certificate_config.json")
  return path
}

/// Resolves the well-known workload certificate configuration file path on POSIX platforms.
///
/// Expected path: `$HOME/.config/gcloud/certificate_config.json`.
///
/// - Parameter environment: The environment variable dictionary containing `$HOME`.
/// - Returns: The resolved `FilePath`, or `nil` if `HOME` is unset or empty.
func resolveWellKnownCertificateConfigPathPOSIX(
  environment: [String: String] = ProcessInfo.processInfo.environment
) -> FilePath? {
  guard let home = nonEmpty(environment["HOME"]) else {
    return nil
  }
  var path = FilePath(home)
  path.append(".config")
  path.append("gcloud")
  path.append("certificate_config.json")
  return path
}
