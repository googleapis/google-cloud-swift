# BYOID (External Account) Live Integration Testing Guide

This guide explains how to configure and execute live integration tests for the **Bring Your Own Identity (BYOID) / External Account Credentials** implementations in `GoogleAuth` (`pkgs/swift-google-auth`).

______________________________________________________________________

## 1. Overview & Architecture

Google Cloud Workload and Workforce Identity Federation allow applications to authenticate to Google Cloud APIs using external identity providers (OIDC, SAML, AWS, Apple ID, Pluggable Auth executables) without long-lived service account keys ([AIP-4117](https://google.aip.dev/auth/4117)).

The live integration suite (`Tests/Auth/ExternalAccountIntegrationTests.swift`) exercises every external account credential source against Google's live Security Token Service (`https://sts.googleapis.com/v1/token`), IAM Credentials API (`:generateAccessToken`), and BigQuery REST API (`datasets.list`):

- **Programmatic (`SubjectTokenProvider`)**: Direct STS exchange, service account impersonation via `.principal(...)` and `.url(...)` (with custom `lifetime`), and `quotaProjectID` (`x-goog-user-project`) attribution.
- **File-sourced (`FileCredentialSource`)**: Plain-text and JSON token files, with and without service account impersonation.
- **URL-sourced (`URLCredentialSource`)**: Loopback HTTP server (`CaptureServer`) verifying custom request headers (`Metadata: True`) with plain-text and JSON responses, with and without impersonation.
- **JSON & ADC (`ExternalAccountConfig(configurationJSON:)` & `.adc()`)**: AIP-4117 `"type": "external_account"` JSON configs loaded directly and via `GOOGLE_APPLICATION_CREDENTIALS`, plus nested `"impersonated_service_account"` wrapping `"external_account"`.
- **Executable / Pluggable Auth (`ExecutableCredentialSource`)**: Real subprocess execution verifying injected `GOOGLE_EXTERNAL_ACCOUNT_*` environment variables, `output_file` caching, JSON/ADC loading, and the `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` security gate.
- **Apple ID**: Env-gated live OIDC exchange using an Apple ID JWT.

Following the pattern in `google-cloud-rust`, headless OIDC tests obtain fresh subject tokens via `IAMCredentialsClient.generateIdToken` using ambient Application Default Credentials (ADC), or via an optional `EXTERNAL_ACCOUNT_SUBJECT_TOKEN` override.

```text
┌───────────────────────────────────────────────────────────┐
│                 Swift Integration Test                    │
└─────────────┬───────────────────────────────┬─────────────┘
              │ 1. IAM generateIdToken REST   │ 2. Credential Source
              │    (authenticated via ADC)    │    (Programmatic / File /
              ▼                               │     URL / Executable / ADC)
┌───────────────────────────┐                 ▼
│ Google IAM Credentials    │   ┌───────────────────────────┐
│ (iamcredentials.googleapis)   │ GoogleAuth                │
└─────────────┬─────────────┘   │ (ExternalAccountCreds)    │
              │ Returns OIDC    └─────────────┬─────────────┘
              │ ID token (JWT)                │ 3. POST /v1/token (STS)
              └──────────────────────────────►│    [+ IAM :generateAccessToken]
                                              ▼
                                ┌───────────────────────────┐
                                │ Google STS / IAM          │
                                └─────────────┬─────────────┘
                                              │ 4. Access Token (Bearer ya29...)
                                              ▼
                                ┌───────────────────────────┐
                                │ BigQuery datasets.list    │
                                │ (verifies live API call)  │
                                └───────────────────────────┘
```

______________________________________________________________________

## 2. Test Environment

Headless OIDC, file, URL, JSON/ADC, impersonation, and executable tests run against the shared pre-provisioned test project:

- **Project ID**: `rust-external-account-joonix` (unbilled; BigQuery `datasets.list` does not require billing)
- **Project Number**: `1092239828259`
- **Workload Identity Pool**: `google-idp`
- **Workload Identity Provider**: `google-idp` (trusts `https://accounts.google.com`, restricted to `testsa@rust-external-account-joonix.iam.gserviceaccount.com`)
- **Audience URI**: `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp`
- **Token-Minting Service Account**: `testsa@rust-external-account-joonix.iam.gserviceaccount.com`
- **Impersonation Target Service Account**: `impersonation-target@rust-external-account-joonix.iam.gserviceaccount.com`

______________________________________________________________________

## 3. Prerequisites & One-Time Setup

### 3.1 Verify Access to the Test Project

Ensure your local `gcloud` CLI is authenticated and has access to the test project:

```bash
gcloud projects describe rust-external-account-joonix
```

Verify that the workload identity pool and provider exist:

```bash
gcloud iam workload-identity-pools describe google-idp \
    --project="rust-external-account-joonix" \
    --location="global"

gcloud iam workload-identity-pools providers describe google-idp \
    --project="rust-external-account-joonix" \
    --workload-identity-pool="google-idp" \
    --location="global"
```

### 3.2 Grant Token Creator Permission

To allow your user account to generate OIDC ID tokens via service account impersonation, bind `roles/iam.serviceAccountTokenCreator` on `testsa`:

```bash
USER_EMAIL=$(gcloud config get-value account)

gcloud iam service-accounts add-iam-policy-binding \
    testsa@rust-external-account-joonix.iam.gserviceaccount.com \
    --project="rust-external-account-joonix" \
    --role="roles/iam.serviceAccountTokenCreator" \
    --member="user:${USER_EMAIL}"
```

### 3.3 Ensure Application Default Credentials (ADC) are Configured

For the test suite to dynamically call the IAM Credentials API, ensure local ADC is active:

```bash
gcloud auth application-default login
```

______________________________________________________________________

## 4. Running the Integration Tests

### 4.1 Environment Variables

Each subset of tests checks for its required environment variables and is skipped when they are not set:

| Variable | Suite | Description | Example Value |
| :--- | :--- | :--- | :--- |
| `EXTERNAL_ACCOUNT_PROJECT` (or `GOOGLE_CLOUD_PROJECT`) | OIDC / Apple ID | GCP Project ID hosting the WIF pool and BigQuery metadata check | `rust-external-account-joonix` |
| `GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE` | OIDC / File / URL / JSON / ADC / Executable | Full Workload Identity Provider Audience URI | `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp` |
| `EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL` | OIDC / File / URL / JSON / ADC / Executable | Service account used to mint OIDC ID tokens via IAM API | `testsa@rust-external-account-joonix.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL` | Impersonation | *(Optional)* Target SA for impersonation tests (defaults to `impersonation-target@<project>.iam.gserviceaccount.com`) | `impersonation-target@rust-external-account-joonix.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_SUBJECT_TOKEN` | OIDC | *(Optional)* Static OIDC subject token override | `eyJhbGci...` |
| `APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE` | Apple ID | Apple OIDC provider audience URI | `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/apple-idp` |
| `APPLE_ID_TOKEN` | Apple ID | Short-lived Apple ID JWT from Sign in with Apple | `eyJhbGci...` |

### 4.2 Execute the Headless OIDC Suite (Programmatic, Impersonation, File, URL, JSON/ADC, Executable)

Run from the repository root with local package dependencies enabled:

```bash
GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true \
EXTERNAL_ACCOUNT_PROJECT="rust-external-account-joonix" \
GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp" \
EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL="testsa@rust-external-account-joonix.iam.gserviceaccount.com" \
EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL="impersonation-target@rust-external-account-joonix.iam.gserviceaccount.com" \
swift test -q --filter ExternalAccountIntegrationTests
```

### 4.3 Execute the Apple ID Test

```bash
GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true \
EXTERNAL_ACCOUNT_PROJECT="rust-external-account-joonix" \
APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/apple-idp" \
APPLE_ID_TOKEN="<PASTE_FRESH_APPLE_ID_TOKEN>" \
swift test -q --filter ExternalAccountIntegrationTests/testAppleIDWorkloadIdentityFederation
```

______________________________________________________________________

## 5. Troubleshooting & Common Pitfalls

| Error / Symptom | Root Cause | Solution |
| :--- | :--- | :--- |
| `PERMISSION_DENIED: Failed to impersonate testsa` | Missing `roles/iam.serviceAccountTokenCreator` binding on `testsa`. | Re-run Section 3.2 to grant the role to your authenticated `gcloud` user account. |
| STS HTTP 400: `Invalid value for "audience"` | Audience resource name misspelling (e.g., using `workloadPools` instead of `workloadIdentityPools`). | Workload Identity Federation uses `//iam.googleapis.com/projects/<NUM>/locations/global/workloadIdentityPools/<POOL>/providers/<PROV>`. |
| Executable test skipped or blocked | `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES` is unset in non-test environments. | The executable integration tests inject `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` automatically; in production apps, export `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1` explicitly. |
| Tests skipped with 0 executed | Required environment variables were not set in the shell running `swift test`. | Export `EXTERNAL_ACCOUNT_PROJECT`, `GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE`, and `EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL` before running `swift test`. |
