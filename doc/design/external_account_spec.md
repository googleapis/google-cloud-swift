# External Account Credentials Behavioral Cases

This document records the observable edge cases, precedence rules, and error-classification matrix for External Account Credentials in `GoogleAuth` ([AIP-4117](https://google.aip.dev/auth/4117)). For high-level architecture, rationale, and alternatives considered, see [external_account_design.md](external_account_design.md), [universe_domain.md](universe_domain.md), and [endpoint_resolution.md](endpoint_resolution.md).

## 1. JSON Configuration & `credential_source` Cases

Empty string fields (`""`) in JSON are treated as unset.

| Condition                                                                                                                   | Expected Behavior                                                                                                      |
| :-------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------- |
| `type` missing or `!= "external_account"`                                                                                   | Permanent parse error at init                                                                                          |
| `audience`, `subject_token_type`, or `credential_source` missing/empty                                                      | Permanent parse error at init                                                                                          |
| `client_secret` set without `client_id`                                                                                     | Permanent parse error at init                                                                                          |
| `workforce_pool_user_project` set with a non-workforce `audience`                                                           | Permanent parse error at init                                                                                          |
| `service_account_impersonation.token_lifetime_seconds` outside `1...43_200` when `service_account_impersonation_url` is set | Permanent parse error at init (ignored when impersonation URL is omitted/empty)                                        |
| Multiple primary sources in `credential_source` (e.g., `file` + `url`, `executable` + `file`)                               | Permanent parse error at init (sole allowed combination: `environment_id` + `url` for AWS EC2 IMDS)                    |
| `environment_id == "aws1"`                                                                                                  | Decodes as AWS source (`url` maps to IMDS security-credentials endpoint)                                               |
| Other `environment_id` (e.g., `aws2`) or `certificate` source                                                               | Permanent unsupported error at init                                                                                    |
| `format.type` omitted/empty on `file`/`url`                                                                                 | Defaults to plain text; `"json"` requires non-empty `subject_token_field_name`; any other value fails with parse error |

## 2. Universe Domain, Endpoint, & Project Attribution Cases

| Case                                                                                 | Expected Behavior                                                                                                                                                                                 |
| :----------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `GOOGLE_CLOUD_UNIVERSE_DOMAIN` set in environment                                    | Ignored by `GoogleAuth` (governs client transports only)                                                                                                                                          |
| Programmatic `universeDomain` omitted or empty                                       | Defaults to `"googleapis.com"`                                                                                                                                                                    |
| Top-level ADC `universeDomain` override + JSON `"universe_domain"`                   | ADC override takes precedence                                                                                                                                                                     |
| `"external_account"` nested in `"impersonated_service_account"`                      | Conflicting explicit universe domains fail at init; omitted outer universe inherits from nested external account                                                                                  |
| `tokenURL` / JSON `"token_url"` omitted or empty                                     | Derives `https://sts.<universe>/v1/token`                                                                                                                                                         |
| Explicit `tokenURL` / JSON `"token_url"`                                             | Validated as `https` (no userinfo/fragment/percent-encoded host) and sent verbatim without universe substitution or `Host` rewrite                                                                |
| Impersonation `.principal` vs. `.url`                                                | `.principal` targets `https://iamcredentials.<universe>/...`; `.url` validated as `https` with non-root path and no query, sent verbatim                                                          |
| External token URLs & AWS endpoints                                                  | Never undergo Google universe-domain substitution; AWS signed `x-goog-cloud-target-resource` carries `audience` verbatim                                                                          |
| `workforcePoolUserProject`                                                           | Sent only inside STS request body when OAuth client authentication is absent; never sent as `x-goog-user-project`                                                                                 |
| `quotaProjectID` (ADC precedence: `GOOGLE_CLOUD_QUOTA_PROJECT` > `ADCConfig` > JSON) | Sent as `x-goog-user-project` on outgoing GCP API calls in both direct and impersonated modes; omitted on intermediate STS→IAM hop                                                                |
| Two-tier impersonation caching                                                       | Inner STS exchange requests only `https://www.googleapis.com/auth/iam`; refreshing or retrying an impersonated token reuses a valid cached STS token without re-invoking the subject-token source |

## 3. Credential Source Edge Cases

### File & URL Sources

| Case                                                        | Expected Behavior                                                                                                              |
| :---------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------- |
| Local token file rotated on disk                            | Re-read on every token refresh (not cached across refreshes)                                                                   |
| Local file > `1 MB` or invalid UTF-8 / empty token          | Permanent parse error (no unbounded memory read)                                                                               |
| Missing or unreadable local file                            | Permanent file-load error                                                                                                      |
| URL scheme `http` or `https`                                | Both allowed (supports link-local IMDS such as Azure); other schemes, userinfo, fragments, or HTTP redirects rejected/disabled |
| Custom URL header name/value containing `\r`, `\n`, or `\0` | Rejected eagerly at init as parse error (checked at Unicode scalar level)                                                      |

### AWS (`aws1`) Source

| Case                                                                                 | Expected Behavior                                                                                                                                                                       |
| :----------------------------------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Region discovery precedence                                                          | `AWS_REGION` → `AWS_DEFAULT_REGION` → EC2 IMDS `region_url` → permanent parse error                                                                                                     |
| Availability zone returned by IMDS (e.g., `us-east-1b`)                              | Strips trailing ASCII letter immediately preceded by an ASCII digit (`us-east-1`); plain region strings preserved                                                                       |
| AWS credentials precedence                                                           | `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY` (+ optional `AWS_SESSION_TOKEN`) → EC2 IMDS `security_credentials_url` → permanent parse error                                            |
| IMDS role name containing path traversal (`.`, `..`, `/`, `\`, `?`, `#`, whitespace) | Rejected as permanent parse error                                                                                                                                                       |
| Lazy IMDSv2 session token                                                            | Fetched once (`PUT` with 300s TTL) and reused across IMDS `GET`s only when at least one IMDS call is needed and `imdsV2SessionTokenURL` is set                                          |
| SigV4 signing (`AWS4-HMAC-SHA256`)                                                   | Strips trailing `-fips` from service host label; lowercases `host` omitting default `:443`; signs `x-goog-cloud-target-resource` (`audience`) and `x-amz-security-token` (when present) |

### Executable (Pluggable Auth) Source

| Case                                                                                                           | Expected Behavior                                                                                                                                                                                                                                                                                   |
| :------------------------------------------------------------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES != "1"`                                                             | Permanent unsupported error checked **before** reading `output_file` or launching any command                                                                                                                                                                                                       |
| Command syntax & timeout bounds                                                                                | Quotes/escapes parsed in Swift without `/bin/sh`; empty command, malformed quotes, or timeout outside `5s...120s` (default `30s`) fail at init                                                                                                                                                      |
| `output_file` valid unexpired v1 JSON                                                                          | Returned directly without spawning command                                                                                                                                                                                                                                                          |
| `output_file` missing, empty, expired, or v1 `success: false`                                                  | Treated as stale; executes command                                                                                                                                                                                                                                                                  |
| `output_file` > `1 MB`, malformed JSON, `version != 1`, missing `expiration_time`, or unsupported `token_type` | Permanent parse error without launching command                                                                                                                                                                                                                                                     |
| Environment variables passed to executable                                                                     | Sets `GOOGLE_EXTERNAL_ACCOUNT_AUDIENCE`, `GOOGLE_EXTERNAL_ACCOUNT_TOKEN_TYPE`, `GOOGLE_EXTERNAL_ACCOUNT_INTERACTIVE=0`, plus `GOOGLE_EXTERNAL_ACCOUNT_IMPERSONATED_EMAIL` (host-agnostic, when impersonating) and `GOOGLE_EXTERNAL_ACCOUNT_OUTPUT_FILE` (when set)                                  |
| Timeout or Swift task cancellation while command runs                                                          | Terminates child process with bounded escalation (`SIGTERM` → `SIGKILL`); stdout/stderr drained concurrently up to `1 MB` each                                                                                                                                                                      |
| Stdout v1 validation                                                                                           | Non-zero exit, `success: false` (with required `code` & `message`), or expired `expiration_time` → retryable; stdout > `1 MB`, wrong `version`, missing `expiration_time` when `output_file` is configured, or unsupported `token_type` (only JWT, ID token, SAML2 allowed) → permanent parse error |

## 4. Error Classification & Cache-Latching Matrix

| Failure Category                                                                                         | Disposition      | Latched in Token Cache?                     |
| :------------------------------------------------------------------------------------------------------- | :--------------- | :------------------------------------------ |
| Invalid config/JSON, unsupported source/version, malformed URL, bad bounds                               | Permanent (init) | N/A                                         |
| Disabled executable gate (`GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES != "1"`)                            | Permanent        | **Yes**                                     |
| Missing/unreadable token file                                                                            | Permanent        | **Yes**                                     |
| Malformed JSON/schema, missing token field, or > `1 MB` payload (file, URL, IMDS, `output_file`, stdout) | Permanent        | **Yes**                                     |
| HTTP 4xx (except 408, 429) from URL source, AWS IMDS, STS, or IAM                                        | Permanent        | **Yes**                                     |
| HTTP 408, 429, 5xx, or transient network errors                                                          | Retryable        | **No**                                      |
| Executable launch error, timeout, non-zero exit, `success: false`, or expired fresh token                | Retryable        | **No**                                      |
| Swift `Task` cancellation (`CancellationError`)                                                          | Uncached         | **No** (propagated directly, never wrapped) |

**Secret hygiene invariant:** `description`, `debugDescription`, and error messages must never expose client secrets, custom HTTP header values, process environments, AWS secret/session keys, raw subject tokens, or raw 2xx response bodies.
