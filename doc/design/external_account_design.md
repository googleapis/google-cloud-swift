# External Account Credentials for Swift

## Problem Statement

Customers running Swift services outside Google Cloud (such as on AWS, Azure, Kubernetes, GitHub Actions, or on-premises identity brokers) need to authenticate without exporting long-lived service account keys. Google Cloud provides external account credentials ([AIP-4117](https://google.aip.dev/auth/4117)) to exchange third-party identities for short-lived Google access tokens. Previously, `GoogleAuth` only supported direct programmatic token exchange with caller-supplied callbacks, without `gcloud` JSON loading, ADC discovery, built-in credential sources, or post-STS service account impersonation.

### Non-Goals

- **Certificate-based (X.509 / mTLS) authentication**: Handled in a separate design/follow-up.
- **External account authorized user credentials**: Three-legged OAuth refresh tokens for interactive workforce users are a separate credential type.
- **Interactive prompts for external commands**: Interactive mode, interactive timeouts, and token revocation for pluggable executables are out of scope.
- **Trust Boundary / Regional Access Boundary lookups**: Belongs in a separate cross-provider design.
- **Custom programmatic AWS credential callbacks**: Deferred unless demand arises.

## Solution Overview

We extend `GoogleAuth` with built-in external account credential sources, `gcloud` JSON parsing, Application Default Credentials (ADC) discovery, and optional service account impersonation. Every external account credential follows the same pipeline:

```mermaid
flowchart LR
    Config["ADC, JSON, or code config"] --> Source["Obtain third-party token"]
    Source --> STS["Exchange at Google STS"]
    STS -- "Direct" --> Out["Attach request headers"]
    STS -- "With impersonation" --> IAM["Impersonate service account"]
    IAM --> Out
```

Five subject-token sources are covered across standard and custom universe domains: a caller callback, a local file, an HTTP endpoint, AWS credentials, and (planned, [#1660](https://github.com/googleapis/google-cloud-swift/issues/1660)) an external executable command.

## Background

[AIP-4117](https://google.aip.dev/auth/4117) defines two federation models over OAuth 2.0 Token Exchange ([RFC 8693](https://datatracker.ietf.org/doc/html/rfc8693)):

- **Workload Identity Federation**: Non-Google workloads (AWS, Azure, Kubernetes, CI) exchange host-provided tokens at Google STS.
- **Workforce Identity Federation**: External identity providers (e.g., Okta, Azure AD) authenticate users directly.

Optionally, the federated STS token is passed to the IAM Credentials API to mint a short-lived token for a specific Google Cloud service account. Previously, `GoogleAuth` also reused `workforcePoolUserProject` for the outgoing `x-goog-user-project` header because no separate quota project field existed; sibling SDKs (Go, Python, Java, Rust) keep those two concepts strictly separate.

## Key Design Decisions

For concise observable edge-case, precedence, and error-classification tables, see [external_account_spec.md](external_account_spec.md).

### Typed Configuration Surface

- **Struct-wrapped credential sources**: Each built-in source wraps its settings in a dedicated config struct (`FileCredentialSource`, `URLCredentialSource`, `AWSCredentialSource`, and planned `ExecutableCredentialSource`) rather than flat enum tuples, keeping future options source-compatible and giving each source a place to enforce redaction and defaults.
- **Mutually exclusive impersonation target**: Post-STS impersonation uses a `ServiceAccountImpersonation` struct with a `Target` enum (`.principal` or `.url`) and a single canonical `init(target:)`, making conflicting combinations unrepresentable.
- **Mutable `var` properties + no `Codable`**: All configuration properties support `.with { ... }` chaining. Programmatic initializers never throw (validation happens when building `Credentials`), whereas `ExternalAccountConfig(configurationJSON:)` parses and validates JSON eagerly without disk I/O or process execution. Configuration structs intentionally omit `Codable` to keep the public API decoupled from wire JSON schemas.

### JSON Loading & ADC Integration

- `ExternalAccountConfig(configurationJSON:)` decodes standard `gcloud` AIP-4117 JSON into the same struct used programmatically, letting callers adjust fields with `.with { ... }`.
- ADC recognizes `"external_account"` both at top level and nested inside `"impersonated_service_account"` `source_credentials`.
- Because AWS JSON configs reuse the `"url"` key for EC2 IMDS alongside `"environment_id": "aws1"`, `"environment_id"` and `"url"` are permitted together for AWS; all other combinations of mutually exclusive primary sources (such as `"file"` together with `"url"`) are rejected as ambiguous parse errors.

### Token Sources

- **File**: Re-reads from disk on each token refresh (picking up rotated projected tokens such as Kubernetes service account tokens) with a bounded read size.
- **URL**: Permits both `http` and `https` (required by link-local IMDS endpoints such as Azure), disables HTTP redirects, retries transient HTTP errors, and rejects header control characters. File and URL share plain-text and JSON-field extraction without echoing raw tokens in errors.
- **AWS (`aws1`)**: Checks standard AWS environment variables before lazily querying EC2 IMDS (reusing a single IMDSv2 session token per refresh when configured). Leaves IMDS URLs unset in programmatic `.aws()` so non-EC2 workloads never probe link-local addresses unexpectedly. Validates metadata URLs structurally (allowing container proxies like `kube2iam` and emulators), signs a regional AWS STS `GetCallerIdentity` request with SigV4 using `swift-crypto`, includes the Google audience in `x-goog-cloud-target-resource`, and sends the signed request envelope as the subject token.
- **Executable (Pluggable Auth; planned, [#1660](https://github.com/googleapis/google-cloud-swift/issues/1660))**: Security is the primary constraint. The `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` opt-in gate is enforced **before** reading any cached `output_file` or launching a process so untrusted JSON cannot probe local paths. Valid unexpired `output_file` responses are reused; stale/unsuccessful caches trigger execution; malformed caches fail permanently. Commands are parsed in Swift and launched directly without a shell (`/bin/sh`), off the cooperative thread pool, with bounded stdout/stderr draining, enforced timeout bounds, and process termination on timeout or task cancellation.

### Two-Tier Impersonation & Caching

Rather than collapsing STS and IAM behind one cache, impersonated external accounts compose two independent caches:

1. The inner layer exchanges the subject token at STS with the minimal `https://www.googleapis.com/auth/iam` scope and caches the STS token.
1. The outer layer wraps the inner provider in the existing IAM impersonation provider, caching the target service account token separately with caller scopes, delegates, and lifetime.

When a shorter-lived impersonated token refreshes or retries a transient IAM failure, the cached STS token is reused without re-running AWS IMDS calls, file reads, or external executables, and all existing impersonation endpoint/universe checks are reused without duplication.

### Universe Domains & Endpoints

Following [universe_domain.md](universe_domain.md) and [endpoint_resolution.md](endpoint_resolution.md):

- `GoogleAuth` never consults `GOOGLE_CLOUD_UNIVERSE_DOMAIN`. In ADC, an explicit ADC universe override takes precedence over JSON `"universe_domain"`, and nested impersonated configs reject conflicting universe domains.
- Omitting `tokenURL` (or empty JSON `"token_url"`) derives `https://sts.<universe>/v1/token`; explicit `tokenURL` and impersonation URLs are validated as `https` and sent verbatim without substitution or `Host` rewriting.
- External token URLs and AWS endpoints never undergo Google universe substitution, and impersonated email extraction for Pluggable Auth works independently of hostname so custom universes and proxies are supported.

### Quota Project vs. Workforce Pool User Project

We keep STS authorization billing and API quota attribution strictly separate (matching Go, Python, Java, and Rust):

- `workforcePoolUserProject` is validated against workforce pool audiences and sent only in the STS request body when OAuth client authentication is absent, never as `x-goog-user-project`.
- `quotaProjectID` controls the outgoing `x-goog-user-project` header on Google Cloud API requests (with ADC precedence: `GOOGLE_CLOUD_QUOTA_PROJECT` > `ADCConfig.quotaProjectID` > JSON `"quota_project_id"`), and is omitted on the intermediate STS→IAM hop.

### Error Caching & Secret Hygiene

- **Permanent vs. transient errors**: Misconfigurations (missing files, disabled executable gate, malformed JSON, non-retryable HTTP 3xx/4xx auth failures) are classified as permanent and latched in the token cache; transient HTTP errors (`408`, `429`, `5xx`) and runtime executable failures (non-zero exits, timeouts) remain retryable; task cancellation propagates as `CancellationError`.
- **Redaction**: Configuration types, credential sources, and internal providers redact secrets, configured external source/IMDS URLs, custom headers, callbacks, and process environments from `description`/`debugDescription`, and error messages never echo raw tokens, configured source URLs, or 2xx bodies. `ExternalAccountConfig(configurationJSON:)` warns callers to validate untrusted configs before loading them.

## Illustrative Usage

```swift
let config = try ExternalAccountConfig(configurationJSON: jsonData).with {
  $0.quotaProjectID = "my-billing-project"
  $0.scopes = ["https://www.googleapis.com/auth/devstorage.read_only"]
}
let credentials = try Credentials(configuration: .externalAccount(config))
```

## Alternatives Considered

| Option                                                                         | Pros                                       | Cons                                                                                                 | Verdict                                                                 |
| :----------------------------------------------------------------------------- | :----------------------------------------- | :--------------------------------------------------------------------------------------------------- | :---------------------------------------------------------------------- |
| **Separate `ExternalAccountJSONConfig` + new `CredentialsConfiguration` case** | Mirrors `ServiceAccountConfig(keyJSON:)`   | Splits external accounts across two enum cases and prevents tweaking decoded fields with `.with(_:)` | Rejected in favor of `ExternalAccountConfig(configurationJSON:)`        |
| **Flat tuple associated values on `CredentialSource`**                         | Slightly shorter call sites                | Adding optional fields later breaks source compatibility; no type owns redaction                     | Rejected in favor of struct-wrapped source configs                      |
| **Flat impersonation properties on `ExternalAccountConfig`**                   | Avoids a nested struct                     | Allows setting both principal and URL, or orphaned delegates/lifetimes                               | Rejected in favor of `ServiceAccountImpersonation` with a `Target` enum |
| **Expose `environmentID` on `AWSCredentialSource`**                            | Mirrors JSON `"environment_id"`            | Only `"aws1"` is valid, so a mutable `String` admits invalid states                                  | Rejected; validate during JSON decoding                                 |
| **Substitute `{universe_domain}` placeholders in JSON `"token_url"`**          | Matches internal defaults in Python/Go     | Non-standard `gcloud` JSON and conflicts with verbatim fixed-URL policy                              | Rejected; only omitted/empty `"token_url"` derives from universe        |
| **Read `"output_file"` before `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1`**  | Allows pre-populated caches without opt-in | Lets untrusted JSON probe arbitrary local files while executables are disabled                       | Rejected; enforce opt-in gate first per AIP-4117                        |
| **Restrict AWS IMDS URLs to link-local `169.254.169.254`**                     | Narrows metadata calls to standard EC2 IPs | Breaks container proxies (`kube2iam`) and emulators                                                  | Rejected in favor of structural URL validation                          |
| **Keep `workforcePoolUserProject` as fallback for `x-goog-user-project`**      | Preserves old pre-1.0 behavior             | Diverges from sibling SDKs and behaves inconsistently under impersonation                            | Rejected; separate cleanly pre-1.0                                      |
