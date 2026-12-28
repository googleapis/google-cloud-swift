# GoogleAuth Architecture Design

This document captures the high-level architecture and enduring design decisions for `GoogleAuth` (`pkgs/swift-google-auth`). For specialized topics, see [universe_domain.md](universe_domain.md), [endpoint_resolution.md](endpoint_resolution.md), and [external_account_design.md](external_account_design.md).

## Goals & Package Boundaries

- **Pure Swift, cross-platform**: Native Swift 6 implementation for macOS and Linux using structured concurrency (`async`/`await`, `actor`, `Synchronization`) with no FFI bridges.
- **Acyclic dependency boundary**: `GoogleAuth` has zero dependency on `GoogleGax` so transport layers depend on auth, never the reverse. `GoogleAuth` therefore owns a lightweight internal HTTP client over `AsyncHTTPClient` (chosen for macOS/Linux portability, TLS/PQC support, mockability, and pre-body response header validation).
- **Target-API service-agnostic**: While `GoogleAuth` knows Google authentication infrastructure endpoints (such as OAuth2, STS, IAM Credentials, and Compute Engine Metadata Server), it never embeds target GCP API service hostnames, service emulator variables, or client transport routing logic.

### Non-Goals

- **OIDC ID token generation and verification**: Out of scope for the core access-token credentials facade.
- **Arbitrary payload / blob signing**: Local RSA signing of arbitrary data (such as GCS Signed URLs) is separate from bearer-token authentication.
- **GDCH service accounts & SPIFFE/mTLS provisioning**: Handled separately outside core ADC and metadata server flows.

## Public Facade & `AuthHeaders`

```mermaid
flowchart LR
    Callers["Credentials(configuration:)"] --> Providers["Internal Credential Providers"]
    Providers --> Cache["Shared Actor Token Cache"]
    Providers --> HTTP["Internal Auth HTTP Client"]
```

- **Single entry point**: Callers construct `Credentials(configuration:)` (defaulting to `.adc()`) and fetch request headers asynchronously via `headers()` (or extract tokens via `accessTokenProvider` where supported). Concrete credential providers remain internal behind a delegation protocol.
- **Ordered `AuthHeaders`**: Returned headers use an ordered collection of name-value pairs rather than `[String: String]`, supporting duplicate HTTP header names while staying `Equatable`.
- **In-memory key/config inputs**: Programmatic configurations accept in-memory `Data` or structs rather than file-path convenience variants for every credential type (except ADC and explicitly file-backed external sources), keeping file I/O choices with the caller.

## Application Default Credentials (ADC)

ADC follows [AIP-4110](https://google.aip.dev/auth/4110) resolution precedence:

1. `GOOGLE_APPLICATION_CREDENTIALS` environment variable (fails fast if set to a missing or unreadable path).
1. Standard platform `gcloud` well-known credentials path.
1. Lazy Compute Engine Metadata Server (MDS) fallback (probed at token fetch time to tolerate GCE/GKE startup delays, unless disabled via `NO_GCE_CHECK`).

### Key Decisions

- **Weak `"type"` dispatch + parser registry**: ADC decodes only the top-level JSON `"type"` discriminator and dispatches raw JSON bytes to a registered provider parser rather than decoding one monolithic `Codable` struct covering every credential type. This keeps the ADC core decoupled from individual provider schemas.
- **Synchronous bootstrap file I/O**: Loading the ADC credentials file happens synchronously at initialization because credential bootstrap runs once per client and avoids making initialization `async` for local disk reads.

## Caching, Refresh, and Retry Architecture

- **Proactive actor-based token caching**: Built-in token-producing providers delegate token storage to a shared, generic Swift `actor` cache that proactively refreshes expiring tokens in the background (beginning ~4 minutes before expiration, or falling back to a short ~10-second interval when a backend returns short-lived tokens expiring within 4 minutes, or ~1 second when expiring within 10 seconds, rather than tight-looping). The background task releases strong self references while sleeping so the cache cleans up on `deinit`, and concurrent callers deduplicate onto one in-flight fetch to prevent intra-process thundering herds. By contrast, `.accessToken(_:)` bypasses internal caching and delegates directly to the static token or caller-supplied `AccessTokenProvider` on each call (and unauthenticated / API-key credentials have no tokens to cache).
- **Cross-process jitter for MDS**: Metadata server credentials enable refresh jitter by default so multiple clients or processes on the same VM desynchronize refreshes against the local hypervisor metadata server.
- **Three-way error classification & retries**: Transient HTTP/network failures retry with internal exponential backoff and full jitter (defaulting to 3 attempts, 1-second initial delay, 2x multiplier, and 60-second cap, matching `google-cloud-rust`; ADC's MDS fallback disables retries when neither an explicit endpoint nor `GCE_METADATA_HOST` is configured so developer workstations outside GCP fail fast). Definitively permanent errors stop background refresh and latch in the cache so misconfigured credentials do not poll endlessly, whereas non-retryable uncached errors (such as cancellation) never latch so later calls can recover. On caller request paths, Swift `CancellationError` propagates directly without wrapping, caching, sleeping, or retrying; inside the background refresh loop, loop cancellation exits cleanly while an upstream `CancellationError` from an uncancelled refresh attempt is treated as transient rather than latching.

## Provider-Specific Design Invariants

- **Service Accounts (Self-Signed JWTs, [AIP-4111](https://google.aip.dev/auth/4111))**: Authenticate directly using locally signed RS256 JWTs as Bearer tokens rather than performing OAuth2 token-exchange roundtrips. Claims include mutually exclusive `scope` (space-separated OAuth2 scopes, defaulting to `cloud-platform` when neither is set) or `aud` (target service audience), never both. To tolerate clock skew while honoring IAM's strict 1-hour maximum lifetime, `iat` is backdated slightly (`now - 10s`) and `exp` is computed strictly as `iat + 3600` (not `now + 3600`). Both PKCS#8 and PKCS#1 RSA PEM keys are accepted (ECDSA keys are rejected), and private keys are redacted from debug output.
- **Compute Engine Metadata Server (MDS, [AIP-4115](https://google.aip.dev/auth/4115))**: Sends `Metadata-Flavor: Google` on all requests and validates that every present `Metadata-Flavor` header on 2xx responses matches `"Google"` (strict ASCII case-insensitive match, rejecting Unicode lookalikes, comma-smuggled values, and conflicting headers) **before** buffering the response body to defend against SSRF/proxy spoofing.

## Alternatives Considered

- **OAuth2 token exchange vs. Self-Signed JWTs for Service Accounts**: Chose direct Self-Signed JWTs (AIP-4111), eliminating an extra network roundtrip per token refresh and matching GCP's recommended server-to-server flow.
- **`jwt-kit` vs. raw `swift-crypto` or pure-Swift RSA (`CryptoSwift`)**: Chose Vapor's `jwt-kit` (which wraps `swift-crypto`/BoringSSL) over raw `swift-crypto` for built-in JWT serialization, Base64URL encoding, and PKCS#8 + PKCS#1 PEM support, and over pure-Swift `CryptoSwift` to avoid custom ASN.1/RSA arithmetic and side-channel risks.
- **Single monolithic ADC `Decodable` struct vs. parser registry**: Chose weak `"type"` inspection with per-provider parsers to decouple ADC resolution from provider-specific wire models.
