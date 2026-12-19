# External Account Credentials for Swift

## Problem Statement

Customers running Swift services outside Google Cloud, such as on AWS, Azure, Kubernetes clusters, GitHub Actions, or on-premises identity brokers, need to authenticate with Google Cloud without exporting and managing long-lived service account keys. Google Cloud provides external account credentials to exchange third-party identities for short-lived Google access tokens. Right now, `google-cloud-swift` can only exchange a token when an application writes its own token-fetching code, and it cannot load standard `gcloud` configuration files or impersonate service accounts afterward. We need complete native Swift support for external account credentials so customers can authenticate out of the box across external environments and custom Google Cloud deployments.

### Non-Goals

- **Enterprise Certificate Proxy (ECP) authentication:** Hardware/keychain certificate proxies (`pkcs11`, `macos_keychain`, `windows_store`, `libs`) are out of scope (file-based workload X.509 mTLS certificates via `cert_configs.workload` are supported per [#1811](https://github.com/googleapis/google-cloud-swift/issues/1811)).
- **External account authorized user credentials:** Three-legged OAuth refresh tokens for interactive workforce users are a separate credential type and out of scope here.
- **Interactive prompts for external commands:** Running external credential commands in interactive mode, along with interactive timeouts and token revocation, is out of scope.
- **Trust Boundary and Regional Access Boundary lookups:** Fetching and enforcing access-boundary rules that restrict tokens to specific cloud resource hierarchies belongs in a separate cross-provider design.
- **Custom programmatic AWS credential providers:** Letting callers plug a custom Swift callback into the AWS source is left for future work if demand arises.

## Solution Overview

We are extending `GoogleAuth`, the authentication package in `google-cloud-swift`, with built-in external account credential sources, JSON configuration parsing, Application Default Credentials (ADC) discovery, and optional service account impersonation.

Applications can supply a standard external account JSON file through ADC, load that JSON directly in code, or build a configuration programmatically. Regardless of how it is configured, every credential follows the same pipeline: obtain a third-party identity token, exchange it at Google's Security Token Service (STS) for a federated Google token, and optionally use that federated token to impersonate a Google Cloud service account.

```mermaid
flowchart LR
    Config["ADC, JSON, or code config"] --> Source["Obtain third-party token"]
    Source --> STS["Exchange at Google STS"]
    STS -- "Direct" --> Out["Attach request headers"]
    STS -- "With impersonation" --> IAM["Impersonate service account"]
    IAM --> Out
```

We support six ways to obtain the third-party token: a caller-supplied callback, a local file, an HTTP endpoint, AWS credentials, an external executable command, or an X.509 workload certificate chain exchanged over mutual TLS. All six work across custom Google Cloud deployments and honor project-level billing attribution.

## Background

Google Cloud offers two federation models under [AIP-4117](https://google.aip.dev/auth/4117), the standard specification for external account credentials:

- **Workload Identity Federation** lets non-Google workloads (such as AWS compute instances, Azure VMs, Kubernetes pods, or CI runners) authenticate using tokens from their host environment.
- **Workforce Identity Federation** lets external corporate identity providers (such as Okta or Azure AD) authenticate users directly.

In both models, the client sends a third-party "subject token" to Google's Security Token Service using OAuth 2.0 Token Exchange ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693)). Optionally, the client then passes the federated STS token to the Identity and Access Management (IAM) Credentials API to mint a short-lived token for a specific Google Cloud service account.

A Google Cloud **universe domain** identifies an isolated cloud deployment, such as the default `googleapis.com` or a sovereign cloud like `apis-tpclp.goog`. In `google-cloud-swift`, `GoogleAuth` already provides programmatic direct STS exchange through `ExternalAccountConfig`, along with shared plumbing for universe-aware endpoints (see [universe_domain.md](universe_domain.md) and [endpoint_resolution.md](endpoint_resolution.md)), service account impersonation, HTTP retries, and token caching. Today, ADC doesn't recognize `"external_account"` JSON files, no built-in credential sources exist, and post-STS impersonation isn't wired up.

Existing `GoogleAuth` code also emits `workforcePoolUserProject` as the `x-goog-user-project` HTTP header because no separate quota project field existed yet. All four sibling Google Cloud auth libraries (Go, Python, Java, and Rust) keep those two concepts strictly separate.

## Detailed Design

We organize the design in the order a request moves through `GoogleAuth`, starting with how callers configure credentials, moving through each token source and impersonation, and ending with universe domains, project attribution, and error handling. The exhaustive Swift 6 type signatures, wire schemas, signing steps, and verification matrix live in [doc/design/external_account_spec.md](external_account_spec.md).

### Configuring External Accounts

External account credentials are easy to misconfigure if callers can combine conflicting options. We extend `ExternalAccountConfig` with typed structs and enums so invalid combinations cannot be represented in Swift.

Each new credential source wraps its settings in a dedicated struct—`FileCredentialSource`, `URLCredentialSource`, `AWSCredentialSource`, `ExecutableCredentialSource`, or `CertificateCredentialSource`—instead of flat enum tuple payloads. That keeps future optional fields source-compatible and gives each source a place to enforce redaction and defaults. For AWS workloads using environment variables and X.509 workloads using default certificate config discovery, `.aws()` and `.certificate()` default to `AWSCredentialSource()` and `CertificateCredentialSource()`, matching `.adc()` and `.mds()` elsewhere in `GoogleAuth`.

Similarly, we model post-STS impersonation with a nested `ServiceAccountImpersonation` struct whose `Target` enum accepts either a service account principal or an explicit endpoint URL, never both. It exposes a single `init(target: Target)` initializer matching `ExternalAccountConfig(credentialSource:...)` so call sites stay consistent and callers holding a `Target` value never need to switch over a non-frozen enum just to construct it.

All configuration properties are mutable `var` properties so callers can adjust any field inside `.with { ... }`. Programmatic initializers never throw, and we validate programmatic settings when constructing `Credentials`. By contrast, the JSON initializer `ExternalAccountConfig(configurationJSON:)` throws eagerly on malformed or unsupported payloads while performing no disk I/O or process execution, so callers can inspect the parsed config before building credentials. None of the new configuration structs conform to `Codable`, keeping our public API decoupled from wire JSON formats.

### Loading JSON Files and ADC

Most customers generate external account configs with `gcloud iam workload-identity-pools create-cred-config` and supply the JSON file through `GOOGLE_APPLICATION_CREDENTIALS`. We support both automatic ADC discovery (`Credentials(configuration: .adc())`) and explicit loading with a single parser.

We add `ExternalAccountConfig(configurationJSON:)` to parse standard AIP-4117 JSON files into the same struct used programmatically, letting callers inspect or adjust decoded fields with `.with { ... }`. We also register an `"external_account"` parser in ADC so it resolves top-level files as well as `"impersonated_service_account"` files that embed an external account as their `source_credentials`.

Because AWS JSON configs reuse the JSON `"url"` key for the EC2 metadata credentials endpoint alongside `"environment_id": "aws1"`, we reject any JSON `credential_source` that mixes more than one primary source kind (`environment_id`, `executable`, `certificate`, `file`, or standalone `url`) rather than silently prioritizing one over another.

### File and URL Token Sources

Workloads on Kubernetes typically receive short-lived OpenID Connect (OIDC) tokens written to a projected volume on disk, while Azure VMs and GitHub Actions fetch tokens over HTTP from a local metadata or OIDC endpoint.

For local files, we re-read the file from disk on every token refresh so rotated tokens are picked up automatically. We cap reads at 1 MB to avoid unbounded memory use on misconfigured paths.

For HTTP endpoints, we allow both `http` and `https` (since Azure's Instance Metadata Service uses link-local HTTP), disable redirects, retry transient HTTP failures, and reject malformed URLs or headers containing control characters. Both file and URL sources share a format parser that extracts either trimmed plain text or a named string field from a JSON object without echoing raw payloads in error messages.

### AWS Credentials

Workloads on EC2, EKS, and Lambda do not receive an OIDC token file. Instead, Google Cloud accepts a signed AWS `GetCallerIdentity` request as the subject token so Google STS can verify the caller's AWS identity directly.

We check standard AWS environment variables first for the region and temporary AWS credentials. Only when at least one value is missing do we query the EC2 Instance Metadata Service (IMDS). Programmatic `.aws()` leaves the IMDS URLs unset so non-EC2 workloads never probe link-local addresses unexpectedly. EC2 callers configure the IMDS URLs or load a `gcloud` JSON file. When an IMDS call is needed and an IMDSv2 session token URL is configured, we lazily fetch one session token and reuse it across the region, IAM role, and credential requests in that refresh.

We validate metadata URL structure only, matching Go, Python, and Rust. Restricting metadata URLs to link-local IP addresses would break container proxies like `kube2iam` and local emulators.

When IMDS returns an availability zone like `us-east-1b`, we strip the trailing zone letter to obtain the AWS region (`us-east-1`). We then sign a `POST` request to the regional AWS STS endpoint using AWS Signature Version 4 (SigV4) via `apple/swift-crypto`—adding zero new transitive dependencies because `jwt-kit` already brings it in—and include the Google audience in the `x-goog-cloud-target-resource` signed header. Finally, we serialize the signed URL, method, and headers into a deterministic JSON envelope and percent-encode it as the STS subject token.

### Executable Credentials (Pluggable Auth)

Customers using custom on-premises identity brokers rely on Pluggable Auth, where the SDK runs a local command that prints a version 1 JSON token response to stdout. Because executing arbitrary commands from a JSON file carries real security risk, we treat safety as the primary constraint.

Before touching any cached output file or launching a process, we check whether the `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES` environment variable is set to `"1"`. Checking this gate first prevents an untrusted JSON file from probing local paths while executables are disabled.

If a cached output file (`output_file` in JSON) is configured and already holds a valid, unexpired v1 token, we reuse it without spawning the command. We treat expired or unsuccessful cache files as stale and run the command again, while malformed cache files fail permanently per AIP-4117.

When we do run the command, we split quoted arguments in Swift and launch the binary directly via `Foundation.Process`—never through `/bin/sh`—passing the standard AIP-4117 environment variables.

We run the process off the Swift cooperative thread pool, drain stdout and stderr concurrently up to 1 MB each to avoid pipe deadlocks, and enforce timeouts between 5 and 120 seconds. On timeout or Swift task cancellation, we send `SIGTERM` and escalate to `SIGKILL` after 100 ms so a child process that ignores or inherits a masked `SIGTERM` on Linux still exits promptly.

### X.509 Certificate Credentials (mTLS)

Workloads provisioned with X.509 client certificates authenticate to Google Cloud by presenting their leaf certificate and private key over mutual TLS and sending a JSON array of Base64-encoded DER certificates (`[leaf, ...intermediates]`) as the STS subject token (`urn:ietf:params:oauth:token-type:mtls`).

`CertificateCredentialSource` models certificate config resolution as a nested `ConfigurationSource` enum (`.defaultConfiguration` or `.file(String)`) rather than mutually exclusive raw booleans and strings. On each STS refresh, `CertificateSubjectTokenProvider` reads `certificate_config.json` (`cert_configs.workload.{cert_path, key_path}`), the leaf PEM, private key PEM (failing fast on empty or encrypted keys without prompting stdin), and optional `trust_chain_path` in a single atomic pass, rejecting Enterprise Certificate Proxy (ECP) configs with `.notSupported`.

On real network calls, `AuthHTTPClient` executes mTLS requests using a request-scoped ephemeral `HTTPClient` sharing `MultiThreadedEventLoopGroup.singleton` (NIOSSL/BoringSSL on both Linux and macOS) and shuts it down immediately afterward so rotated private keys are never retained in long-lived connection pools. Each minted STS access token is paired with the `TLSConfiguration` that produced it so chained IAM `:generateAccessToken` calls always present the exact client certificate bound to the cached STS token even if certificates rotate on disk mid-lifetime.

### Two-Tier Impersonation and Caching

Many workloads cannot access Google Cloud resources directly as a federated identity. Instead, they exchange their external token for a federated STS token and then impersonate a Google Cloud service account.

Rather than combining STS and IAM calls behind a single cache, we compose two independent caches. The inner layer exchanges the subject token at STS using only the least-privilege `https://www.googleapis.com/auth/iam` scope and caches that STS token (usually valid for an hour). The outer layer wraps the inner STS provider in our existing impersonation provider, which caches the target service account token separately with the caller's scopes, delegates, and configured lifetime.

This two-tier design has two clear benefits. First, when a shorter-lived impersonated token expires or retries a transient IAM error, we reuse the cached STS token instead of repeating AWS metadata calls, file reads, or executable runs. Second, we reuse all existing impersonation endpoint validation, retries, and universe checks without duplicating them.

### Universe Domains and Endpoints

In Sovereign Cloud and Google Cloud Dedicated (GCD) environments, credentials and APIs live outside `googleapis.com`, and sending a token to the wrong universe risks credential leakage.

`GoogleAuth` never reads the `GOOGLE_CLOUD_UNIVERSE_DOMAIN` environment variable, which belongs strictly to client transports per [universe_domain.md](universe_domain.md). Programmatic configs resolve their universe domain directly (defaulting to `googleapis.com`), while ADC lets an explicit `ADCConfig.universeDomain` override the JSON `"universe_domain"` field and rejects conflicts in `"impersonated_service_account"` files that embed an external account.

When a caller omits `tokenURL` or leaves a JSON `"token_url"` empty, we construct `https://sts.<universe>/v1/token` dynamically. We validate any explicit `tokenURL` or JSON `"service_account_impersonation_url"` as an `https` URL and send it verbatim without universe substitution or `Host` rewriting.

External token URLs and AWS endpoints never undergo Google universe substitution. For Pluggable Auth, AIP-4117 passes the target service account email to the executable via the `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL` environment variable. We extract that email from the impersonation URL path without assuming a `googleapis.com` host so custom universes and proxies work cleanly.

### Quota Project vs. Workforce Pool User Project

Workforce identity pools without OAuth client credentials require a Google Cloud project for STS to authorize and bill the token exchange (`workforcePoolUserProject`). Separately, outgoing Google Cloud API requests may specify a billing and quota project via the `x-goog-user-project` HTTP header (`quotaProjectID`). We keep these two responsibilities strictly separate:

- We validate `workforcePoolUserProject` against workforce pool audiences and send it only inside the STS request body when OAuth client authentication is absent. We never send it as an HTTP header.
- `quotaProjectID` controls the outgoing `x-goog-user-project` HTTP header on Google Cloud API calls in both direct and impersonated modes. In ADC, `GOOGLE_CLOUD_QUOTA_PROJECT` overrides `ADCConfig.quotaProjectID`, which overrides JSON `"quota_project_id"`.
- The intermediate STS-to-IAM impersonation request sends only the `Authorization` header and never attaches `x-goog-user-project`.

### Error Caching

A misconfigured credential will not succeed on retry. Missing files, a disabled executable gate, malformed JSON, and HTTP `403` responses from IMDS, STS, or IAM are all permanent failures. We classify them as permanent so the token cache remembers the failure for the lifetime of the credentials instance, letting subsequent calls fail immediately without repeating disk, network, or subprocess work.

Transient HTTP errors (`408`, `429`, `5xx`) and runtime executable failures such as timeouts, non-zero exits, or expired output stay retryable and are never cached. Task cancellation propagates directly as `CancellationError`.

### Secret Hygiene

Credential configurations often hold OAuth client secrets, bearer tokens in custom HTTP headers, custom callback providers, PEM private keys, or environment maps containing unrelated process secrets. To keep these values out of logs and crash dumps, `CredentialSource`, our configuration structs, and all internal providers (including AWS, executable, and certificate providers) implement custom `description` and `debugDescription` strings that redact secret values and omit process environments.

Error messages never include raw subject tokens, PEM certificate or private key bytes, or 2xx response bodies. We also warn callers on `ExternalAccountConfig(configurationJSON:)` to validate URLs, file paths, and commands before loading configs from untrusted sources.

## Worked Examples

### Sample `gcloud` External Account JSON Configuration

```json
{
  "universe_domain": "googleapis.com",
  "type": "external_account",
  "audience": "//iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/my-pool/providers/my-provider",
  "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
  "token_url": "https://sts.googleapis.com/v1/token",
  "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/workload-sa@my-project.iam.gserviceaccount.com:generateAccessToken",
  "credential_source": {
    "file": "/var/run/secrets/tokens/gcp-ksa",
    "format": { "type": "text" }
  }
}
```

### Loading a `gcloud` External Account File with Overrides

```swift
let jsonData = try Data(contentsOf: configFileURL)
let config = try ExternalAccountConfig(configurationJSON: jsonData).with {
  $0.quotaProjectID = "my-billing-project"
  $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
}
let credentials = try Credentials(configuration: .externalAccount(config))
```

### Kubernetes Projected Token with Impersonation in a Custom Universe

```swift
let config = ExternalAccountConfig(
  credentialSource: .file(.init(path: "/var/run/secrets/tokens/gcp-ksa")),
  audience: "//iam.apis-tpclp.goog/projects/123/locations/global/workloadIdentityPools/p/providers/id",
  subjectTokenType: .jwt
).with {
  $0.universeDomain = "apis-tpclp.goog"
  $0.serviceAccountImpersonation = .init(
    targetPrincipal: "workload-sa@my-project.iam.gserviceaccount.com"
  ).with {
    $0.lifetime = .seconds(1800)
  }
}
let credentials = try Credentials(configuration: .externalAccount(config))
```

### Endpoint and Project Attribution Trace

| Configuration | Resolved STS URL | Resolved IAM URL | STS `options.userProject` | Outgoing `x-goog-user-project` |
| :--- | :--- | :--- | :--- | :--- |
| Direct workload pool, default universe, `quotaProjectID = "q"` | `https://sts.googleapis.com/v1/token` | N/A | None | `"q"` |
| Impersonated workload pool (`.principal`), universe `"apis-tpclp.goog"`, `quotaProjectID = "q"` | `https://sts.apis-tpclp.goog/v1/token` | `https://iamcredentials.apis-tpclp.goog/v1/...:generateAccessToken` | None | `"q"` (omitted on STS→IAM hop) |
| Workforce pool, `workforcePoolUserProject = "wp"`, `quotaProjectID = nil` | `https://sts.googleapis.com/v1/token` | N/A | `"wp"` (without client auth) | None |
| Custom `tokenURL = https://sts.proxy.example/v1/token`, universe `"apis-tpclp.goog"`, `quotaProjectID = "q"` | `https://sts.proxy.example/v1/token` (verbatim) | Per impersonation target | Per workforce rules | `"q"` |

## Alternatives Considered

| Option | Pros | Cons | Verdict |
| :--- | :--- | :--- | :--- |
| **Separate `ExternalAccountJSONConfig` + new `CredentialsConfiguration` case** | Mirrors `ServiceAccountConfig(keyJSON:)` | Splits external accounts across two enum cases and prevents tweaking decoded fields with `.with(_:)` | Rejected in favor of `ExternalAccountConfig(configurationJSON:)` |
| **Flat tuple associated values on `CredentialSource`** | Slightly shorter call sites for `.file` and `.url` | Adding optional fields later becomes a breaking change, and there is no type to own header redaction | Rejected in favor of struct-wrapped source configs |
| **Flat impersonation properties on `ExternalAccountConfig`** | Avoids a nested struct | Lets callers set both a principal and a URL, or orphaned delegates and lifetimes | Rejected in favor of `ServiceAccountImpersonation` with a `Target` enum |
| **Expose `environmentID` on `AWSCredentialSource`** | Mirrors JSON `"environment_id"` directly | Only `"aws1"` is valid, so a mutable `String` allows invalid states | Rejected. Validate `"environment_id"` during JSON decoding |
| **Substitute `{universe_domain}` templates in JSON `"token_url"`** | Matches internal constructor defaults in Python and Go | Not a standard `gcloud` JSON format, and conflicts with our verbatim fixed-URL policy | Rejected. Only omitted or empty `"token_url"` derives from the universe domain |
| **Check `"output_file"` before `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1`** | Lets callers read pre-populated caches without opting into executables | Lets untrusted JSON probe arbitrary local files while executables are disabled | Rejected. Enforce the opt-in gate first per AIP-4117 |
| **Restrict AWS IMDS URLs to link-local hosts (`169.254.169.254`)** | Narrows metadata calls to standard EC2 IPs | Breaks container proxies and emulators | Rejected in favor of structural URL validation |
| **Keep `workforcePoolUserProject` as a fallback for `x-goog-user-project`** | Preserves existing pre-1.0 behavior | Diverges from sibling SDKs and behaves inconsistently under impersonation | Rejected. Separate them cleanly pre-1.0 |
