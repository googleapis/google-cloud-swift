# BYOID (External Account) Live Integration Testing Guide

This guide explains how to configure and execute live integration tests for the **Bring Your Own Identity (BYOID) / External Account Credentials** implementation in `GoogleAuth` (`packages/swift-google-auth`).

______________________________________________________________________

## 1. Overview & Architecture

Google Cloud Workload and Workforce Identity Federation allows applications to authenticate to Google Cloud APIs using external identity providers (OIDC, SAML, AWS, Apple ID, X.509 mTLS certificates) without long-lived service account keys ([AIP-4117](https://google.aip.dev/auth/4117)).

In the programmatic external account flow, the SDK delegates third-party identity token retrieval to a `SubjectTokenProvider` callback, then exchanges that token with Google's Security Token Service (STS) at `https://sts.googleapis.com/v1/token` for a short-lived Google Cloud access token (`Bearer ya29...`).

- **Programmatic (`SubjectTokenProvider`)**: Direct STS exchange, service account impersonation via `.principal(...)` and `.url(...)` (with custom `lifetime`), and `quotaProjectID` (`x-goog-user-project`) attribution.
- **File-sourced (`FileCredentialSource`)**: Plain-text and JSON token files, with and without service account impersonation.
- **URL-sourced (`URLCredentialSource`)**: Loopback HTTP server (`CaptureServer`) verifying custom request headers (`Metadata: True`) with plain-text and JSON responses, with and without impersonation.
- **JSON & ADC (`ExternalAccountConfig(configurationJSON:)` & `.adc()`)**: AIP-4117 `"type": "external_account"` JSON configs loaded directly and via `GOOGLE_APPLICATION_CREDENTIALS`, plus nested `"impersonated_service_account"` wrapping `"external_account"`.
- **AWS (`AWSCredentialSource`)**: Env-gated live AWS Signature Version 4 exchange via environment credentials (`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`AWS_REGION`) and loopback EC2 IMDSv2 ADC JSON.
- **X.509 Certificate / mTLS (`CertificateCredentialSource`)**: Env-gated live mTLS exchange against `https://sts.mtls.googleapis.com/v1/token` (and optional mTLS IAM impersonation) via programmatic configuration.
- **Apple ID**: Env-gated live OIDC exchange using an Apple ID JWT.

Following the architecture in `google-cloud-rust`, the Swift integration tests obtain test OIDC identity tokens directly via the **IAM Credentials `generateIdToken` REST API** using ambient Application Default Credentials (ADC), or via an injected `EXTERNAL_ACCOUNT_SUBJECT_TOKEN` environment variable.

```text
┌───────────────────────────────────────────────────────────┐
│                 Swift Integration Test                    │
└─────────────┬───────────────────────────────┬─────────────┘
              │ 1. IAM generateIdToken REST   │ 2. SubjectTokenProvider
              │    (authenticated via ADC)    │
              ▼                               ▼
┌───────────────────────────┐   ┌───────────────────────────┐
│ Google IAM Credentials    │   │ GoogleAuth           │
│ (iamcredentials.googleapis)   │ (ExternalAccountCreds)    │
└─────────────┬─────────────┘   └─────────────┬─────────────┘
              │ Returns raw ID token (JWT)    │ 3. POST /v1/token
              └──────────────────────────────►│    grant_type=token-exchange
                                              ▼
                                ┌───────────────────────────┐
                                │ Google STS                │
                                │ (sts.googleapis.com)      │
                                └─────────────┬─────────────┘
                                              │ Returns TokenResponse
                                              ▼
                                ┌───────────────────────────┐
                                │ Access Token              │
                                │ (Bearer ya29...)          │
                                └───────────────────────────┘
```

______________________________________________________________________

## 2. Test Environment

Tests run against the pre-provisioned test project:

- **Project ID**: `rust-external-account-joonix`
- **Project Number**: `1092239828259`
- **Workload Identity Pool**: `google-idp`
- **Workload Identity Provider**: `google-idp` (trusts issuer `https://accounts.google.com`)
- **Audience URI**: `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp`
- **Service Account**: `testsa@rust-external-account-joonix.iam.gserviceaccount.com`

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

To allow your user account to generate OIDC ID tokens via service account impersonation, bind the `roles/iam.serviceAccountTokenCreator` role on `testsa`:

```bash
USER_EMAIL=$(gcloud config get-value account)

gcloud iam service-accounts add-iam-policy-binding \
    testsa@rust-external-account-joonix.iam.gserviceaccount.com \
    --project="rust-external-account-joonix" \
    --role="roles/iam.serviceAccountTokenCreator" \
    --member="user:${USER_EMAIL}"
```

### 3.3 Ensure Application Default Credentials (ADC) are Configured

For the test to dynamically call the IAM Credentials API, ensure local ADC is active:

```bash
gcloud auth application-default login
```

______________________________________________________________________

## 4. Running the Integration Tests

### 4.1 Required Environment Variables

The integration tests check for the presence of the following environment variables. If they are not set, the tests are safely skipped:

| Variable | Suite | Description | Example Value |
| :--- | :--- | :--- | :--- |
| `EXTERNAL_ACCOUNT_PROJECT` (or `GOOGLE_CLOUD_PROJECT`) | OIDC / Apple ID | GCP Project ID hosting the WIF pool and BigQuery metadata check | `rust-external-account-joonix` |
| `GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE` | OIDC / File / URL / JSON / ADC | Full Workload Identity Provider Audience URI | `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp` |
| `EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL` | OIDC / File / URL / JSON / ADC | Service account used to mint OIDC ID tokens via IAM API | `testsa@rust-external-account-joonix.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL` | Impersonation | *(Optional)* Target SA for impersonation tests (defaults to `impersonation-target@<project>.iam.gserviceaccount.com`) | `impersonation-target@rust-external-account-joonix.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_SUBJECT_TOKEN` | OIDC | *(Optional)* Static OIDC subject token override | `eyJhbGci...` |
| `APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE` | Apple ID | Apple OIDC provider audience URI | `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/apple-idp` |
| `APPLE_ID_TOKEN` | Apple ID | Short-lived Apple ID JWT from Sign in with Apple | `eyJhbGci...` |
| `GOOGLE_WORKLOAD_IDENTITY_AWS_AUDIENCE` | AWS | Full AWS Workload Identity Provider audience URI | `//iam.googleapis.com/projects/<NUM>/locations/global/workloadIdentityPools/<POOL>/providers/<AWS_PROV>` |
| `AWS_ACCESS_KEY_ID` | AWS | AWS IAM access key ID for SigV4 signing | `<aws-access-key-id>` |
| `AWS_SECRET_ACCESS_KEY` | AWS | AWS IAM secret access key for SigV4 signing | `<aws-secret-key>` |
| `AWS_REGION` (or `AWS_DEFAULT_REGION`) | AWS | AWS region for SigV4 signing and regional STS endpoint | `us-east-1` |
| `AWS_SESSION_TOKEN` | AWS | *(Optional)* AWS STS temporary session token | `<aws-session-token>` |
| `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL` | AWS | *(Optional)* Target GCP SA to impersonate after AWS STS exchange | `impersonation-target@<project>.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_AWS_PROJECT` | AWS | *(Optional)* GCP project ID for live BigQuery `datasets.list` verification | `<project-id>` |
| `GOOGLE_WORKLOAD_IDENTITY_X509_AUDIENCE` | X.509 (mTLS) | Full X.509 Workload Identity Provider audience URI | `//iam.googleapis.com/projects/<NUM>/locations/global/workloadIdentityPools/<POOL>/providers/<X509_PROV>` |
| `EXTERNAL_ACCOUNT_X509_CERTIFICATE_CONFIG` (or `GOOGLE_API_CERTIFICATE_CONFIG`) | X.509 (mTLS) | Path to `certificate_config.json` with `cert_configs.workload.{cert_path, key_path}` | `/path/to/certificate_config.json` |
| `EXTERNAL_ACCOUNT_X509_TRUST_CHAIN_PATH` | X.509 (mTLS) | *(Optional)* Path to PEM intermediate trust chain file | `/path/to/trust_chain.pem` |
| `EXTERNAL_ACCOUNT_X509_IMPERSONATION_TARGET_EMAIL` | X.509 (mTLS) | *(Optional)* Target GCP SA to impersonate via `iamcredentials.mtls.googleapis.com` | `impersonation-target@<project>.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_X509_PROJECT` | X.509 (mTLS) | *(Optional)* GCP project ID for live BigQuery `datasets.list` verification | `<project-id>` |

### 4.2 Execute the Test

Before running root tests, enable local package dependencies:

```bash
export GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true
```

#### Run Google OIDC Test:
```bash
GOOGLE_CLOUD_PROJECT="rust-external-account-joonix" \
GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp" \
EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL="testsa@rust-external-account-joonix.iam.gserviceaccount.com" \
swift test -q --filter ExternalAccountIntegrationTests/testGoogleOIDCWorkloadIdentityFederation
```

#### Run Apple ID Test:
```bash
GOOGLE_CLOUD_PROJECT="rust-external-account-joonix" \
APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/apple-idp" \
APPLE_ID_TOKEN="<PASTE_FRESH_APPLE_ID_TOKEN>" \
swift test -q --filter ExternalAccountIntegrationTests/testAppleIDWorkloadIdentityFederation
```

### 4.3 Expected Output

```text
◇ Suite "External Account (BYOID) Integration Tests" started.
◇ Test "Exchanges Google OIDC token via STS and verifies access token" started.
✔ Test "Exchanges Google OIDC token via STS and verifies access token" passed after 0.558 seconds.
✔ Suite "External Account (BYOID) Integration Tests" passed after 0.560 seconds.
✔ Test run with 1 test in 1 suite passed after 0.560 seconds.
```

### 4.4 Execute the X.509 Certificate (mTLS) Tests

Live X.509 mTLS tests require an X.509 Workload Identity Pool Provider configured with a trust store trusting your workload certificate chain, along with a local `certificate_config.json` defining `cert_configs.workload.{cert_path, key_path}`:

```bash
GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true \
GOOGLE_WORKLOAD_IDENTITY_X509_AUDIENCE="//iam.googleapis.com/projects/<PROJECT_NUM>/locations/global/workloadIdentityPools/<YOUR_POOL>/providers/<X509_PROV>" \
EXTERNAL_ACCOUNT_X509_CERTIFICATE_CONFIG="/path/to/certificate_config.json" \
swift test -q --filter ExternalAccountIntegrationTests/testX509
```

Optionally export `EXTERNAL_ACCOUNT_X509_TRUST_CHAIN_PATH`, `EXTERNAL_ACCOUNT_X509_IMPERSONATION_TARGET_EMAIL`, and `EXTERNAL_ACCOUNT_X509_PROJECT`.

______________________________________________________________________

## 5. What the Integration Test Validates

The test (`Tests/Auth/ExternalAccountIntegrationTests.swift`):

1. Invokes the IAM Credentials client (`GoogleIAMCredentialsV1.IAMCredentialsClient().generateIdToken(...)`) via ambient ADC (or uses `EXTERNAL_ACCOUNT_SUBJECT_TOKEN`) to obtain a fresh OIDC ID token (JWT).
1. Instantiates `ExternalAccountCredentials` using the programmatic credential source and the returned subject token.
1. Invokes `creds.headers()` to trigger a live HTTP POST exchange with Google STS (`https://sts.googleapis.com/v1/token`).
1. Asserts that the response headers contain an `Authorization` header with a valid Google Cloud access token starting with `Bearer ya29.`.
1. Also instantiates the top-level public `Credentials(configuration: .externalAccount(config))` entry point and verifies that public API resolution succeeds.

______________________________________________________________________

## 6. Troubleshooting & Common Pitfalls

| Error / Symptom | Root Cause | Solution |
| :--- | :--- | :--- |
| `PERMISSION_DENIED: Failed to impersonate testsa` | Missing `roles/iam.serviceAccountTokenCreator` binding on `testsa`. | Re-run Section 3.2 to grant the role to your authenticated gcloud user account. |
| STS HTTP 400: `Invalid value for "audience"` | Audience resource name misspelling (e.g., using `workloadPools` instead of `workloadIdentityPools`). | Workload Identity Federation uses `//iam.googleapis.com/projects/<NUM>/locations/global/workloadIdentityPools/<POOL>/providers/<PROV>`. Ensure `workloadIdentityPools` is used. |
| STS HTTP 400: `Scope(s) must be provided` | Scopes parameter omitted during token exchange. | In `GoogleAuth`, scopes default to `["https://www.googleapis.com/auth/cloud-platform"]` per AIP-4117. Ensure non-empty scopes are provided if overriding. |
| Test skipped with message `Skipping M1 test: Missing ...` | Required environment variables were not set in the shell running `swift test`. | Export `GOOGLE_CLOUD_PROJECT`, `GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE`, and `EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL` prior to executing the test. |
