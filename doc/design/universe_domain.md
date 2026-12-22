# Universe Domain Support

## Intent

This design defines end-to-end support for Google Cloud universe domains across `GoogleAuth`, `GoogleGax`, `GoogleGaxGRPC`, and `GoogleCloudStorage`. It enables applications to authenticate and communicate with Google Cloud Dedicated (GCD) and Sovereign Cloud environments while defaulting to `googleapis.com` for standard Google Cloud deployments (Google Default Universe, or GDU).

### Goals

- Resolve universe domains consistently across credential providers ([AIP-4110](https://google.aip.dev/auth/4110), [AIP-4111](https://google.aip.dev/auth/4111), [AIP-4115](https://google.aip.dev/auth/4115), [AIP-4117](https://google.aip.dev/auth/4117)) and client transport configuration.
- Construct default global service endpoints from the configured universe domain when no custom endpoint override is supplied.
- Prevent cross-universe token exfiltration by verifying that the active credentials' universe domain matches the transport client's universe domain before attaching authentication headers.
- Fail fast on permanent credential and universe-mismatch errors without triggering transport retry or stream resume loops.

### Non-Goals

- Supporting user account (`authorized_user`) credentials outside the default universe domain (`googleapis.com`).
- Modifying generated service client interfaces outside the shared `GoogleGax` and `GoogleGaxGRPC` transport layers.

## 1. Separation Between Auth and Client Configuration

`GoogleAuth` resolves the universe domain where **credentials originate**, whereas client transports resolve the universe domain of the **target service**:

- **`GoogleAuth` never reads `GOOGLE_CLOUD_UNIVERSE_DOMAIN`**, and client transports never forward their configured universe domain into `GoogleAuth`. This strict separation ensures that legacy GDU credential files omitting `"universe_domain"` still fail mismatch validation if `GOOGLE_CLOUD_UNIVERSE_DOMAIN` targets a custom universe.
- **Client precedence**: Transports resolve the effective universe domain in order: explicit `ClientOptions.universeDomain` override, then `GOOGLE_CLOUD_UNIVERSE_DOMAIN`, then `"googleapis.com"`. An explicit empty or whitespace-only `ClientOptions.universeDomain` fails client initialization rather than silently falling back.
- **Lazy hostname validation**: Universe domain strings are not pre-validated against DNS hostname syntax at configuration time; malformed values fail when materializing a service endpoint.

## 2. Credential Categories

Rather than treating every credential identically, `GoogleAuth` groups credentials into five universe-domain behaviors:

- **Universe-bound credentials**: Most credentials (such as service accounts, static access tokens, and external accounts) belong to a single universe domain—resolved from explicit configuration, credential JSON, or defaulting to `"googleapis.com"`—and are checked against the client's universe domain on every request. In Application Default Credentials (ADC), an explicit ADC universe override takes precedence over the credential JSON.
- **Universe-agnostic credentials**: Credentials that carry no embedded universe metadata (such as anonymous credentials and opaque API keys) are not bound to a universe domain and skip client-side mismatch validation.
- **GDU-only credentials**: User account (`authorized_user`) credentials are only supported in `"googleapis.com"` and fail initialization immediately if configured for another universe.
- **Delegated / impersonated credentials**: Impersonated credentials inherit the source credential's universe domain unless explicitly overridden, reject conflicting universe settings across nested configurations, and validate the source credential against any explicit override before sending source tokens to IAM.
- **Metadata server credentials**: When not explicitly overridden, metadata server credentials query the Compute Engine metadata endpoint for the instance's universe domain (verifying `Metadata-Flavor: Google`), fall back to `"googleapis.com"` on HTTP 404 or an empty body, and cache both resolved domains and permanent errors without caching transient failures or task cancellation.

## 3. Transport Integration and Endpoint Resolution

`GoogleGax` (HTTP), `GoogleGaxGRPC` (gRPC), and `GoogleCloudStorage` share the same universe-domain and endpoint resolution rules:

- Default service endpoints substitute the client's resolved universe domain (`https://<service>.<universe>`), while explicit endpoint overrides are used verbatim without substitution.
- Shared gateway routing (`Host` / `:authority`) and Cloud Storage resumable-upload session-URI validation are scoped to the client's universe domain; see [endpoint_resolution.md](endpoint_resolution.md) for the full endpoint and hostname design.

## 4. Validation and Retry Semantics

- **Pre-header validation**: Before requesting or attaching authentication headers on HTTP or gRPC requests, transports validate the credentials against the client's universe domain using exact case-sensitive comparison. Any mismatch fails before network headers leave the client.
- **Fail-fast error handling**: Cross-universe mismatches and other permanent credential failures are classified as non-retryable across RPC retry policies, long-running operation pollers, and Cloud Storage upload/download resume policies. Transient token-fetch failures remain retryable on idempotent operations, and Swift task cancellation (`CancellationError`) propagates directly without being retried.
