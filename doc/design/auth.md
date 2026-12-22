# GoogleAuth Architecture Design

This document captures the high-level architecture and enduring design decisions for `GoogleAuth` (`pkgs/swift-google-auth`). For specialized topics, see [universe_domain.md](universe_domain.md), [endpoint_resolution.md](endpoint_resolution.md), and [external_account_design.md](external_account_design.md).

## 1. Goals & Package Boundaries

- **Pure Swift, cross-platform**: Native Swift 6 implementation for macOS and Linux using structured concurrency (`async`/`await`, `actor`, `Synchronization`) with no FFI bridges.
- **Acyclic dependency boundary**: `GoogleAuth` has zero dependency on `GoogleGax` so transport layers depend on auth, never the reverse. `GoogleAuth` therefore owns a lightweight internal HTTP client over `AsyncHTTPClient` (chosen for macOS/Linux portability, TLS/PQC support, mockability, and pre-body response header validation).
- **Service-agnostic**: `GoogleAuth` never embeds GCP service-specific hostnames or client transport routing logic.

## 2. Public Facade & `AuthHeaders`

- **Single entry point**: Callers construct `Credentials(configuration:)` (defaulting to `.adc()`) and fetch request headers asynchronously via `headers()`. Concrete credential providers remain internal behind a delegation protocol.
- **Ordered `AuthHeaders`**: Returned headers use an ordered collection of name-value pairs rather than `[String: String]`, supporting duplicate HTTP header names while staying `Equatable`.
- **In-memory key/config inputs**: Programmatic configurations accept in-memory `Data` / structs rather than file-path convenience variants for every credential type (except ADC and explicitly file-backed external sources), keeping file I/O choices with the caller.

## 3. Application Default Credentials (ADC)

ADC follows [AIP-4110](https://google.aip.dev/auth/4110) resolution precedence:

1. `GOOGLE_APPLICATION_CREDENTIALS` environment variable (fails fast if set to a missing or unreadable path).
1. Standard platform `gcloud` well-known credentials path.
1. Lazy Compute Engine Metadata Server (MDS) fallback (probed at token fetch time to tolerate GCE/GKE startup delays).

### Key Decisions

- **Weak `"type"` dispatch + parser registry**: ADC inspects the JSON `"type"` field and dispatches raw JSON bytes to a registered provider parser rather than decoding one monolithic `Codable` struct covering every credential type. This keeps the ADC core decoupled from individual provider schemas.
- **Synchronous bootstrap file I/O**: Loading the ADC credentials file happens synchronously at initialization because credential bootstrap runs once per client and avoids making initialization `async` for local disk reads.

## 4. Caching, Refresh, and Retry Architecture

- **Proactive actor-based `TokenCache`**: Providers delegate token storage to a shared, generic Swift `actor` cache that proactively refreshes expiring tokens in the background (beginning ~4 minutes before expiration) and deduplicates concurrent `token()` callers onto one in-flight fetch to prevent intra-process thundering herds.
- **Cross-process jitter for MDS**: Metadata server credentials enable refresh jitter by default so multiple clients or processes on the same VM desynchronize refreshes against the local hypervisor metadata server.
- **Permanent vs. transient errors**: Transient HTTP/network failures retry with exponential backoff and full jitter (configurable per provider; disabled during ADC MDS probing so local developer machines outside GCP fail fast rather than hanging). Permanent errors stop background refresh loops and latch so misconfigured credentials do not poll endlessly. Swift `CancellationError` propagates immediately without sleeping or retrying.

## 5. Provider-Specific Design Invariants

- **Service Accounts (Self-Signed JWTs, [AIP-4111](https://google.aip.dev/auth/4111))**: Authenticate directly using locally signed RS256 JWTs as Bearer tokens rather than performing OAuth2 token-exchange roundtrips. To tolerate clock skew while honoring IAM's strict 1-hour maximum lifetime, `iat` is backdated slightly (`now - 10s`) and `exp` is computed strictly as `iat + 3600` (not `now + 3600`). Private keys are redacted from debug output.
- **Compute Engine Metadata Server (MDS)**: Sends `Metadata-Flavor: Google` on all requests and validates `Metadata-Flavor: Google` (case-insensitively) on 2xx responses **before** buffering the response body to defend against SSRF/proxy spoofing.

## 6. Alternatives Considered

- **OAuth2 token exchange vs. Self-Signed JWTs for Service Accounts**: Chose direct Self-Signed JWTs (AIP-4111), eliminating an extra network roundtrip per token refresh and matching GCP's recommended server-to-server flow.
- **`jwt-kit` vs. raw `swift-crypto` or pure-Swift RSA (`CryptoSwift`)**: Chose Vapor's `jwt-kit` (which wraps `swift-crypto`/BoringSSL) over raw `swift-crypto` for built-in JWT serialization, Base64URL encoding, and PKCS#8 + PKCS#1 PEM support, and over pure-Swift `CryptoSwift` to avoid custom ASN.1/RSA arithmetic and side-channel risks.
- **Single monolithic ADC `Decodable` struct vs. parser registry**: Chose weak `"type"` inspection with per-provider parsers to decouple ADC resolution from provider-specific wire models.
