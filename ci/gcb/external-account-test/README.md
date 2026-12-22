# Terraform for External Account (BYOID) Integration Tests

This directory manages the dedicated GCP project (`swift-external-account-joonix`)
used by `Tests/Auth/ExternalAccountIntegrationTests.swift` for Workload Identity
Federation (Google OIDC, AWS WIF, and Sign in with Apple).

It is kept separate from `ci/gcb/builds/` because it targets a different GCP
project in an external test organization with separate permissions, while
storing its state in the shared `swift-sdk-testing-terraform` GCS bucket under
the `external-account-test` prefix.

## Prerequisites

The target project (`swift-external-account-joonix`) must already exist and
grant the operator (or `terraform-runner@swift-sdk-testing.iam.gserviceaccount.com`)
these roles:

- `roles/iam.workloadIdentityPoolAdmin`
- `roles/iam.serviceAccountAdmin`
- `roles/resourcemanager.projectIamAdmin`
- `roles/serviceusage.serviceUsageAdmin`

When using the default shared backend and Cloud Build runner lookup, the
operator also needs these permissions in `swift-sdk-testing`:

- Object read/write access on `gs://swift-sdk-testing-terraform` (for Terraform
  remote state)
- `iam.serviceAccounts.get` (for example, `roles/iam.serviceAccountViewer`) on
  `swift-sdk-testing` to look up `integration-test-runner` (not needed if
  `-var="runner_project_id="` is passed)

No billing account is required: live integration tests verify access via
BigQuery `datasets.list` (`roles/bigquery.metadataViewer`), which works on an
unbilled project.

## Usage

```bash
cd ci/gcb/external-account-test
terraform init
terraform plan \
  -var="aws_account_id=<12-digit-aws-account-id>" \
  -var="aws_role_name=swift-sdk-ci-wif-test" \
  -out /tmp/external-account-test.tplan
terraform apply /tmp/external-account-test.tplan
```

Optional providers and grants can be toggled via variables:

- `aws_account_id` + `aws_role_name`: enables the `aws-idp` provider and grants
  it `roles/bigquery.metadataViewer` and `roles/iam.serviceAccountTokenCreator`
  on `impersonation-target`.
- `apple_allowed_audiences`: enables the `apple-idp` OIDC provider for the
  given Sign in with Apple Bundle/Services IDs and grants it
  `roles/bigquery.metadataViewer` (pass via CLI as
  `-var='apple_allowed_audiences=["com.example.app"]'`).
- `developer_group`: grants a team group `roles/iam.serviceAccountTokenCreator`
  on `testsa` for local BYOID integration testing.

> [!WARNING]
> All optional variables (`aws_account_id`, `aws_role_name`,
> `apple_allowed_audiences`, and `developer_group`) default to empty. Running
> `terraform plan` or `terraform apply` against the shared state without passing
> **all** currently active optional variables (for example, via `-var` flags or
> an untracked `.tfvars` file) will plan to destroy omitted providers and IAM
> bindings. Destroying a Workload Identity Pool Provider (`aws-idp` or
> `apple-idp`) triggers GCP's 30-day soft-delete period, causing recreate
> attempts to fail with `409 Already Exists` until the provider is manually
> undeleted with `gcloud` and re-imported. Always review the `terraform plan`
> output for unintended destroys before applying.

Print the environment-variable values for `ci/gcb/scripts/integration-tests.sh`
or local testing:

```bash
terraform output
```

## Safe Usage for Personal Test Projects

Do **not** run `terraform apply` with the shared GCS backend when targeting a
personal project. Create an untracked `backend_override.tf` file first (do not
commit it) and pass `-var="runner_project_id="` to skip the shared Cloud Build
runner lookup:

```bash
cd ci/gcb/external-account-test
PERSONAL_PROJECT=$(gcloud config get project)
cat > backend_override.tf <<EOF
terraform {
  backend "local" {
    path = "${HOME}/${PERSONAL_PROJECT}-external-account-test.tfstate"
  }
}
EOF
terraform init -reconfigure
terraform plan \
  -var="project=${PERSONAL_PROJECT}" \
  -var="runner_project_id=" \
  -out /tmp/personal.tplan
terraform apply /tmp/personal.tplan
```
