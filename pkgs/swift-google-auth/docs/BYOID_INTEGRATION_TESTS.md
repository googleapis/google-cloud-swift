# BYOID (External Account) Live Integration Testing Guide

This guide explains how to configure and execute live integration tests for the
**Bring Your Own Identity (BYOID) / External Account Credentials**
implementation in `GoogleAuth` (`pkgs/swift-google-auth`).

The integration test suite lives in the repository's root `Auth` test target at
`Tests/Auth/ExternalAccountIntegrationTests.swift`.

______________________________________________________________________

## 1. Overview & Architecture

Google Cloud Workload and Workforce Identity Federation allows applications to
authenticate to Google Cloud APIs using external identity providers (OIDC, SAML,
AWS, Apple ID) without long-lived service account keys
([AIP-4117](https://google.aip.dev/auth/4117)).

In the external account flow, `GoogleAuth` acquires a third-party subject token
from the configured credential source (a programmatic `SubjectTokenProvider`,
file, URL, or AWS SigV4-signed `GetCallerIdentity` request), exchanges it with
Google's Security Token Service (STS) at `https://sts.googleapis.com/v1/token`
for a federated access token (`Bearer ya29...`), and optionally exchanges that
token via IAM Credentials service account impersonation. The integration tests
then assert the generated `Authorization` / `x-goog-user-project` headers and
verify live access against BigQuery's `datasets.list` REST API (which works on
unbilled test projects).

```text
┌────────────────────────────────────────────────────────────────┐
│                 Swift Integration Test                         │
│  (Supplies OIDC / Apple ID token or AWS env / IMDSv2 server,   │
│   then verifies headers & BigQuery datasets.list)              │
└─────────────┬────────────────────────────────────┬─────────────┘
              │ 1. Configure ExternalAccountConfig │ 5. GET /bigquery/v2/...
              │    or ADC external_account JSON    │    (Bearer ya29...)
              ▼                                    ▼
┌─────────────────────────────┐      ┌─────────────────────────────┐
│ GoogleAuth                  │      │ BigQuery datasets.list      │
│ (ExternalAccountCredentials)│      │ (Unbilled project check)    │
└───────┬─────────────┬───────┘      └─────────────────────────────┘
        │             │
        │ 2. Resolve  │ 3. POST /v1/token (grant_type=token-exchange)
        ▼             ▼
┌──────────────┐  ┌─────────────────────────────┐
│ Source       │  │ Google STS                  │
│ (Provider /  │  │ (sts.googleapis.com)        │
│  File / URL  │  └──────────────┬──────────────┘
│  / AWS SigV4)│                 │ 4. (Optional) IAM
└──────────────┘                 │    generateAccessToken
                                 ▼
                  ┌─────────────────────────────┐
                  │ Access Token (Bearer ya29.) │
                  └─────────────────────────────┘
```

______________________________________________________________________

## 2. Test Environment

Cloud Build currently runs Google OIDC integration tests against the shared
unbilled test project:

- **Project ID**: `rust-external-account-joonix`
- **Project Number**: `1092239828259`
- **Workload Identity Pool**: `google-idp`
- **Workload Identity Provider**: `google-idp` (trusts issuer `https://accounts.google.com`)
- **Audience URI**: `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp`
- **Service Account**: `testsa@rust-external-account-joonix.iam.gserviceaccount.com`
- **Impersonation Target**: `impersonation-target@rust-external-account-joonix.iam.gserviceaccount.com`

To provision a dedicated or personal BYOID test project (including Google OIDC,
AWS WIF, and Sign in with Apple providers), use the standalone Terraform
configuration in `ci/gcb/external-account-test/`.

______________________________________________________________________

## 3. Prerequisites & One-Time Setup

### 3.1 Verify Access to the Test Project (Google OIDC)

Ensure your local `gcloud` CLI is authenticated and has access to the test
project:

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

### 3.2 Grant Token Creator Permission (Google OIDC)

To allow your user account to generate OIDC ID tokens via IAM Credentials
`generateIdToken`, bind `roles/iam.serviceAccountTokenCreator` on `testsa`:

```bash
USER_EMAIL=$(gcloud config get-value account)

gcloud iam service-accounts add-iam-policy-binding \
    testsa@rust-external-account-joonix.iam.gserviceaccount.com \
    --project="rust-external-account-joonix" \
    --role="roles/iam.serviceAccountTokenCreator" \
    --member="user:${USER_EMAIL}"
```

Ensure local Application Default Credentials (ADC) are active:

```bash
gcloud auth application-default login
```

### 3.3 AWS WIF Prerequisites

To run the live AWS Workload Identity Federation tests locally, you need:

1. An AWS Workload Identity Pool provider in a GCP test project (for example,
   provisioned with `ci/gcb/external-account-test/` by passing
   `aws_account_id` and `aws_role_name`).
2. Valid AWS credentials in your shell environment (`AWS_ACCESS_KEY_ID`,
   `AWS_SECRET_ACCESS_KEY`, `AWS_REGION` or `AWS_DEFAULT_REGION`, and
   `AWS_SESSION_TOKEN` if using temporary STS credentials). When using the
   `aws-idp` provider provisioned by `ci/gcb/external-account-test/`, its
   `attribute_condition` restricts exchange to assumed-role sessions
   (`arn:aws:sts::<aws_account_id>:assumed-role/<aws_role_name>/`), so you
   must supply temporary STS assumed-role credentials (`ASIA...` plus
   `AWS_SESSION_TOKEN`) rather than long-lived IAM user keys.
3. *(Optional)* If setting `EXTERNAL_ACCOUNT_AWS_PROJECT`, the federated AWS
   principal must have `roles/bigquery.metadataViewer` on that project.
4. *(Optional)* If setting `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL`,
   the federated AWS principal must have `roles/iam.serviceAccountTokenCreator`
   on that service account (and the target service account must have
   `roles/bigquery.metadataViewer` if `EXTERNAL_ACCOUNT_AWS_PROJECT` is also
   set).

### 3.4 Apple ID Prerequisites

To run the live Sign in with Apple integration test locally, you need:

1. An Apple ID OIDC Workload Identity Pool provider in a GCP test project (for
   example, provisioned with `ci/gcb/external-account-test/` by passing
   `apple_allowed_audiences` matching your Sign in with Apple Bundle/Services
   ID).
2. `roles/bigquery.metadataViewer` granted to the federated Apple ID principal
   on the target project.
3. A fresh Sign in with Apple identity token (JWT) exported in
   `APPLE_ID_TOKEN`.

______________________________________________________________________

## 4. Running the Integration Tests

### 4.1 Environment Variables

Each test group is gated with Swift Testing's `.enabled(if: ...)` trait. Any
group whose required environment variables are unset is safely skipped.

#### Google OIDC Tests

| Variable | Required | Description | Example Value |
| :--- | :--- | :--- | :--- |
| `EXTERNAL_ACCOUNT_PROJECT` | Yes (or `GOOGLE_CLOUD_PROJECT`) | GCP project ID for BigQuery verification | `rust-external-account-joonix` |
| `GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE` | Yes | Full Google OIDC WIF provider URI | `//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp` |
| `EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL` | Yes (or `EXTERNAL_ACCOUNT_SUBJECT_TOKEN`) | Service account used with IAM `generateIdToken` | `testsa@rust-external-account-joonix.iam.gserviceaccount.com` |
| `EXTERNAL_ACCOUNT_SUBJECT_TOKEN` | Optional | Static subject token override (bypasses `generateIdToken`) | `eyJhbGci...` |
| `EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL` | Optional | Target service account for impersonation tests (defaults to `impersonation-target@<project>.iam.gserviceaccount.com`) | `impersonation-target@rust-external-account-joonix.iam.gserviceaccount.com` |

#### AWS WIF Tests

| Variable | Required | Description | Example Value |
| :--- | :--- | :--- | :--- |
| `GOOGLE_WORKLOAD_IDENTITY_AWS_AUDIENCE` | Yes | Full AWS WIF provider URI | `//iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/<POOL_ID>/providers/aws-idp` |
| `AWS_ACCESS_KEY_ID` | Yes | AWS access key ID (temporary `ASIA...` STS key for assumed roles) | `ASIA...` |
| `AWS_SECRET_ACCESS_KEY` | Yes | AWS secret access key for SigV4 HMAC signing | `<secret>` |
| `AWS_REGION` | Yes (or `AWS_DEFAULT_REGION`) | AWS region for regional STS verification URL and SigV4 scope | `us-east-1` |
| `AWS_SESSION_TOKEN` | Optional | AWS STS session token (`x-amz-security-token`); required for temporary assumed-role credentials | `<session-token>` |
| `EXTERNAL_ACCOUNT_AWS_PROJECT` | Optional | GCP project ID for live BigQuery `datasets.list` verification | `swift-external-account-joonix` |
| `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL` | Optional | Target service account email; when set, runs both direct WIF (`false`) and impersonated WIF (`true`) | `impersonation-target@swift-external-account-joonix.iam.gserviceaccount.com` |

#### Apple ID Tests

| Variable | Required | Description | Example Value |
| :--- | :--- | :--- | :--- |
| `EXTERNAL_ACCOUNT_PROJECT` | Yes (or `GOOGLE_CLOUD_PROJECT`) | GCP project ID for BigQuery verification | `swift-external-account-joonix` |
| `APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE` | Yes | Full Apple ID OIDC WIF provider URI | `//iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/<POOL_ID>/providers/apple-idp` |
| `APPLE_ID_TOKEN` | Yes | Fresh Sign in with Apple identity token (JWT) | `eyJhbGci...` |

### 4.2 Execute the Tests

Run all commands from the repository root with local package dependencies
enabled:

```bash
export GOOGLE_CLOUD_SWIFT_LOCAL_DEPS=true
```

#### Run Google OIDC Tests

```bash
EXTERNAL_ACCOUNT_PROJECT="rust-external-account-joonix" \
GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp" \
EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL="testsa@rust-external-account-joonix.iam.gserviceaccount.com" \
swift test --filter ExternalAccountIntegrationTests
```

#### Run AWS WIF Tests

```bash
GOOGLE_WORKLOAD_IDENTITY_AWS_AUDIENCE="//iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/<POOL_ID>/providers/aws-idp" \
AWS_ACCESS_KEY_ID="<ACCESS_KEY_ID>" \
AWS_SECRET_ACCESS_KEY="<SECRET_ACCESS_KEY>" \
AWS_SESSION_TOKEN="<SESSION_TOKEN>" \
AWS_REGION="us-east-1" \
EXTERNAL_ACCOUNT_AWS_PROJECT="<PROJECT_ID>" \
EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL="impersonation-target@<PROJECT_ID>.iam.gserviceaccount.com" \
swift test --filter ExternalAccountIntegrationTests/testAWS
```

Omit `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL` to run only the direct
WIF (`withImpersonation: false`) cases.

#### Run Apple ID Test

```bash
EXTERNAL_ACCOUNT_PROJECT="<PROJECT_ID>" \
APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/<POOL_ID>/providers/apple-idp" \
APPLE_ID_TOKEN="<PASTE_FRESH_APPLE_ID_TOKEN>" \
swift test --filter ExternalAccountIntegrationTests/testAppleIDWorkloadIdentityFederation
```

### 4.3 Expected Output

```text
◇ Suite "External Account (BYOID) Integration Tests" started.
✔ Test "Exchanges Google OIDC token via STS and verifies BigQuery API access" passed after 0.558 seconds.
...
✔ Suite "External Account (BYOID) Integration Tests" passed after 2.410 seconds.
```

______________________________________________________________________

## 5. What the Integration Tests Validate

`Tests/Auth/ExternalAccountIntegrationTests.swift` validates:

- **Google OIDC**:
  - Programmatic `SubjectTokenProvider`, file-sourced (plain text & JSON),
    URL-sourced (plain text & JSON via loopback `CaptureServer`), raw
    `ExternalAccountConfig(configurationJSON:)`, ADC file loading, and nested
    `impersonated_service_account` wrapping `external_account`.
  - Direct STS exchange, service account impersonation (by `.principal` and
    `.url` with custom lifetime), and `quotaProjectID` (`x-goog-user-project`)
    header attachment without leaking the quota header to IAM.
- **AWS WIF**:
  - Environment-variable AWS credentials (`.aws()`) signed with SigV4 and
    exchanged against live Google STS.
  - Loopback IMDSv2 ADC JSON flow (`environment_id: "aws1"`), stripping ambient
    `AWS_*` variables so region and credentials must be fetched over IMDSv2
    (`PUT /latest/api/token` followed by authenticated `GET` metadata requests).
  - Parameterized over `withImpersonation: [false, true]` when
    `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL` is set (or `[false]`
    otherwise), with optional live BigQuery verification when
    `EXTERNAL_ACCOUNT_AWS_PROJECT` is set.
- **Apple ID**:
  - Programmatic Sign in with Apple JWT exchange via Google STS and live
    BigQuery `datasets.list` verification.

______________________________________________________________________

## 6. Troubleshooting & Common Pitfalls

| Error / Symptom | Root Cause | Solution |
| :--- | :--- | :--- |
| `PERMISSION_DENIED: Failed to impersonate testsa` | Missing `roles/iam.serviceAccountTokenCreator` binding on `testsa`. | Re-run Section 3.2 to grant the role to your authenticated `gcloud` account. |
| STS HTTP 400: `Invalid value for "audience"` | Audience resource name misspelling (for example, `workloadPools` instead of `workloadIdentityPools`). | Use `//iam.googleapis.com/projects/<NUM>/locations/global/workloadIdentityPools/<POOL>/providers/<PROV>`. |
| STS HTTP 400 / 403 on AWS exchange with temporary `ASIA...` keys | `AWS_SESSION_TOKEN` was omitted or the assumed role ARN does not match the provider's `attribute_condition`. | Export `AWS_SESSION_TOKEN` alongside `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, and verify the provider's `account_id` and `attribute_condition`. |
| `PERMISSION_DENIED` on AWS impersonation test | Federated AWS `principalSet` lacks `roles/iam.serviceAccountTokenCreator` on `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL`. | Grant `roles/iam.serviceAccountTokenCreator` on the target service account (or unset `EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL` to run direct WIF only). |
| Tests report `Test "..." skipped.` | Required environment variables for that provider group were not set in the shell running `swift test`. | Export the required variables from Section 4.1 (remember `AWS_REGION` or `AWS_DEFAULT_REGION` for AWS tests). |
