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

public import GoogleAuth
public import Logging

/// The configuration for a new client.
///
/// Use this type to configure clients in the Google Cloud client libraries for Swift.
///
/// Clients and their underlying `Credentials` are thread-safe (`Sendable`) and
/// intended to be initialized at application startup and reused across requests. When ``credentials``
/// is `nil`, initializing a client resolves [Application Default Credentials] synchronously (including
/// reading local credential files from disk).
///
/// [Application Default Credentials]: https://docs.cloud.google.com/docs/authentication/client-libraries
public struct ClientOptions: Sendable {
  /// Create an instance without any overrides.
  public init() {}

  /// Override specific values using the `Then` idiom.
  ///
  /// ## Example
  /// ```
  /// let options = ClientOptions().with { $0.endpoint = "https://private.googleapis.com" }
  /// ```
  @inlinable
  public func with(_ config: (inout Self) throws -> Void) rethrows -> Self {
    var copy = self
    try config(&copy)
    return copy
  }

  /// Overrides the default endpoint for the client.
  ///
  /// Each client defines a default endpoint (typically `https://${service}.googleapis.com`), applications may need to
  /// override in many circumstances, including:
  /// - Using a regional endpoint, such as `https://${service}.${region}.rep.googleapis.com`.
  /// - Using a locational endpoint, such as `https://${region}-${service}.googleapis.com`.
  /// - Using the API in a VPC-SC environment, where `https://private.googleapis.com` serves as the endpoint for all
  ///   APIs.
  /// - Using the API against an emulator or some other test environment.
  ///
  /// For REST clients, any non-root base path prefix (for example,
  /// `https://proxy.example.com:8443/prefix`) is preserved and prepended to request paths
  /// (normalizing `/` boundaries), while trailing slashes and query parameters are ignored. For
  /// gRPC clients, bare `host[:port]` strings default to `https`, trailing root slashes normalize
  /// to empty, query parameters are ignored, and non-root base path prefixes throw
  /// ``ClientError/invalidEndpoint(_:)``.
  public var endpoint: String? = nil

  /// Overrides the default universe domain (`googleapis.com`) for the client.
  ///
  /// When `nil`, the client checks the `GOOGLE_CLOUD_UNIVERSE_DOMAIN` environment variable
  /// (ignoring empty or whitespace-only values), and defaults to `googleapis.com` if neither is
  /// configured. Setting `universeDomain` to an empty or whitespace-only string throws
  /// ``ClientError/invalidEndpoint(_:)`` during client initialization (even when ``endpoint`` is
  /// also configured).
  ///
  /// Setting `universeDomain` on `ClientOptions` does not override the universe domain of
  /// ``credentials`` (or default [Application Default Credentials]); universe-bound credentials
  /// (all credential types other than `.anonymous` and `.apiKey(_:)`) must belong to the same
  /// universe domain or requests fail with a `CredentialsError`.
  ///
  /// [Application Default Credentials]: https://docs.cloud.google.com/docs/authentication/client-libraries
  public var universeDomain: String? = nil

  /// Overrides the default credentials for the client.
  ///
  /// `Credentials` defines how the client authenticates to Google Cloud APIs. Without an override, the client uses
  /// [Application Default Credentials]. This works well in most deployment and development environments; use this
  /// override if your application cannot use the default or if you want to share a single pre-initialized
  /// `Credentials` instance across multiple clients.
  ///
  /// Note that resolving default credentials performs synchronous filesystem I/O to read local ADC configuration
  /// files (assumed to be small JSON files). Prefer initializing clients (or shared `Credentials`) at application
  /// startup rather than inside asynchronous request handlers.
  ///
  /// [Application Default Credentials]: https://docs.cloud.google.com/docs/authentication/client-libraries
  public var credentials: Credentials? = nil

  /// Overrides the quota project for all requests sent by the client.
  ///
  /// By default, Google Cloud APIs attribute quota and billing usage to the project associated
  /// with the credentials (for example, the project where a service account was created) or to
  /// the project owning the accessed resource. Setting `quotaProject` instructs the service to
  /// charge quota and billing to the specified project ID or project number instead.
  ///
  /// Common scenarios for setting a quota project include:
  /// - Authenticating with user credentials (such as those created by
  ///   `gcloud auth application-default login`), which are not inherently tied to a project.
  /// - Accessing resources in another project (such as Cloud Storage Requester Pays buckets)
  ///   where the caller's project must be billed for the request.
  /// - Using a centralized service account across multiple projects where APIs and quotas are
  ///   managed separately.
  ///
  /// The authenticated principal must have the `serviceusage.services.use` IAM permission
  /// (granted by the [Service Usage Consumer] role, `roles/serviceusage.serviceUsageConsumer`) on
  /// the specified project.
  ///
  /// When set, the `x-goog-user-project` header is sent with this value on every request,
  /// overriding any credential-level quota project unless overridden per request by
  /// ``RequestOptions/quotaProject``.
  ///
  /// [Service Usage Consumer]: https://cloud.google.com/service-usage/docs/access-control
  public var quotaProject: String? = nil

  /// Enables logging and sets the logger.
  ///
  /// When logging is enabled, the client will log the full contents of each request, response, and
  /// error using the this logger. The `Logger` type is defined in Apple's [swift-log] package.
  /// Consult the documentation of this package for details on how to initialize and configure a
  /// logger.
  ///
  /// > Warning: Consider the contents of these requests and responses before enabling them in
  /// production environments, as the request or responses may include sensitive data.
  ///
  /// The requests, responses, and errors are all logged as the `.debug` level. The in addition
  /// to any metadata already set by the application
  ///
  /// [swift-log]: https://swiftpackageindex.com/apple/swift-log/
  public var logger: Logger? = nil

  /// Overrides the underlying HTTP transport client for internal testing.
  @_spi(GoogleCloudInternal)
  public var _httpClient: (any _HTTPClientProtocol)? = nil

  /// Configures the client's per-attempt timeout for all requests.
  ///
  /// By default the clients use a per-attempt timeout of 15 seconds (approximately 1/4 of the
  /// default 60-second retry loop maximum duration). Setting this to `nil` disables the per-attempt
  /// timeout, leaving the attempt duration bounded only by the overall retry policy.
  ///
  /// Individual requests can override this timeout using ``RequestOptions/attemptTimeout``. Note that
  /// setting ``RequestOptions/attemptTimeout`` to `nil` inherits this client-level configuration rather
  /// than disabling it. Setting a very long timeout (such as days or `.seconds(Int64.max)`) on
  /// `RequestOptions` is effectively the same as disabling the timeout.
  public var attemptTimeout: Duration? = defaultAttemptTimeout()

  /// Configures the client's retry policy.
  ///
  /// By default the clients use ``BaseRetryPolicy`` with a limit of 60 seconds or 10 attempts.
  /// Whichever limit is reached first stops the retry loop.
  //
  // Unlike its siblings, this is optional. We use this to override the default policy for the
  // storage client and, in the future, other handcrafted clients may need an override too. The
  // alternative was to create a different `ClientOptions` for each library, which seemed like
  // overengineering and hard to understand.
  public var retryPolicy: (any RetryPolicy)? = nil

  /// Configures the client's backoff policy.
  ///
  /// By default the clients use ``ExponentialBackoff`` with the default initialization.
  public var backoffPolicy: any BackoffPolicy = defaultBackoffPolicy()

  /// Configures the client's retry throttler.
  ///
  /// By default the clients use an ``AdaptiveThrottler`` with the default configuration.
  public var retryThrottler: any RetryThrottler = defaultRetryThrottler()

  /// Configures the client's polling error policy.
  ///
  /// By default the clients use ``BasePollingErrorPolicy`` with a limit of 30 minutes.
  public var pollingErrorPolicy: any PollingErrorPolicy = defaultPollingErrorPolicy()

  /// Configures the client's polling backoff policy.
  ///
  /// By default the clients use ``ExponentialBackoff`` with an initial backoff of 1 seconds,
  /// doubling each time the default initialization.
  public var pollingBackoffPolicy: any PollingBackoffPolicy = defaultPollingBackoffPolicy()
}

func defaultAttemptTimeout() -> Duration? {
  .seconds(15)
}

func defaultRetryPolicy() -> any RetryPolicy {
  BaseRetryPolicy.defaultPolicy
}

func defaultBackoffPolicy() -> any BackoffPolicy {
  ExponentialBackoff()
}

func defaultRetryThrottler() -> any RetryThrottler {
  AdaptiveThrottler()
}

func defaultPollingErrorPolicy() -> some PollingErrorPolicy {
  BasePollingErrorPolicy.defaultPolicy
}

func defaultPollingBackoffPolicy() -> some PollingBackoffPolicy {
  ExponentialBackoff(clamping: .seconds(1), maximumDelay: .seconds(300))
}
