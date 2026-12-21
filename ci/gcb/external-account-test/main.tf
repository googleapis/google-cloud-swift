# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.11.0"
    }
  }
}

provider "google" {
  project = var.project
}

locals {
  services = toset([
    "bigquery.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
  ])
  runner_enabled = var.runner_project_id != "" && var.build_runner_account_id != ""
  aws_enabled    = var.aws_account_id != "" || var.aws_role_name != ""
  apple_enabled  = length(var.apple_allowed_audiences) > 0
}

resource "google_project_service" "services" {
  for_each = local.services

  project            = var.project
  service            = each.value
  disable_on_destroy = false
}

# Wait for newly enabled APIs to propagate before creating IAM/WIF resources.
resource "time_sleep" "wait_for_services" {
  create_duration = "60s"

  triggers = {
    services = join(",", sort(local.services))
  }

  depends_on = [google_project_service.services]
}

data "google_project" "external_account" {
  project_id = var.project

  depends_on = [time_sleep.wait_for_services]
}

data "google_service_account" "build_runner" {
  count = local.runner_enabled ? 1 : 0

  project    = var.runner_project_id
  account_id = var.build_runner_account_id
}

resource "google_service_account" "testsa" {
  project      = var.project
  account_id   = var.service_account_id
  display_name = "External Account Test Service Account"

  depends_on = [time_sleep.wait_for_services]
}

resource "google_service_account" "impersonation_target" {
  project      = var.project
  account_id   = var.impersonation_target_account_id
  display_name = "Impersonation Target Service Account"

  depends_on = [time_sleep.wait_for_services]
}

# Allow the Cloud Build integration-test runner to mint OIDC ID tokens for testsa.
resource "google_service_account_iam_member" "build_runner_token_creator" {
  count = local.runner_enabled ? 1 : 0

  service_account_id = google_service_account.testsa.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${data.google_service_account.build_runner[0].email}"
}

# Allow Swift SDK developers to mint OIDC ID tokens for local BYOID integration tests.
resource "google_service_account_iam_member" "developer_token_creator" {
  count = var.developer_group != "" ? 1 : 0

  service_account_id = google_service_account.testsa.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "group:${var.developer_group}"
}

# Allow testsa to mint OIDC tokens for itself.
resource "google_service_account_iam_member" "self_token_creator" {
  service_account_id = google_service_account.testsa.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.testsa.email}"
}

resource "google_iam_workload_identity_pool" "pool" {
  project                   = var.project
  workload_identity_pool_id = var.workload_identity_pool_id
  display_name              = "Swift External Account Test Pool"
  description               = "Workload Identity Pool for google-cloud-swift BYOID integration tests"

  depends_on = [time_sleep.wait_for_services]
}

resource "google_iam_workload_identity_pool_provider" "google_oidc" {
  project                            = var.project
  workload_identity_pool_id          = google_iam_workload_identity_pool.pool.workload_identity_pool_id
  workload_identity_pool_provider_id = "google-idp"
  display_name                       = "Google OIDC Test Provider"
  description                        = "Trust Google OIDC tokens issued exclusively for testsa"

  oidc {
    issuer_uri = "https://accounts.google.com"
  }

  attribute_mapping = {
    "google.subject" = "assertion.sub"
  }

  attribute_condition = "assertion.email == '${google_service_account.testsa.email}'"
}

resource "google_iam_workload_identity_pool_provider" "aws" {
  count = local.aws_enabled ? 1 : 0

  project                            = var.project
  workload_identity_pool_id          = google_iam_workload_identity_pool.pool.workload_identity_pool_id
  workload_identity_pool_provider_id = "aws-idp"
  display_name                       = "AWS WIF Test Provider"
  description                        = "Trust assumed-role credentials for the Swift SDK CI AWS test role"

  aws {
    account_id = var.aws_account_id
  }

  attribute_mapping = {
    "google.subject"     = "assertion.arn"
    "attribute.aws_role" = "assertion.arn.contains('assumed-role') ? assertion.arn.extract('{account_arn}assumed-role/') + 'assumed-role/' + assertion.arn.extract('assumed-role/{role_name}/') : assertion.arn"
  }

  attribute_condition = "assertion.arn.startsWith('arn:aws:sts::${var.aws_account_id}:assumed-role/${var.aws_role_name}/')"

  lifecycle {
    precondition {
      condition     = var.aws_account_id != "" && var.aws_role_name != ""
      error_message = "Both aws_account_id and aws_role_name must be set together to enable the AWS WIF provider."
    }
  }
}

resource "google_iam_workload_identity_pool_provider" "apple_oidc" {
  count = local.apple_enabled ? 1 : 0

  project                            = var.project
  workload_identity_pool_id          = google_iam_workload_identity_pool.pool.workload_identity_pool_id
  workload_identity_pool_provider_id = "apple-idp"
  display_name                       = "Apple ID Test Provider"
  description                        = "Trust Sign in with Apple OIDC tokens for allowed test audiences"

  oidc {
    issuer_uri        = "https://appleid.apple.com"
    allowed_audiences = var.apple_allowed_audiences
  }

  attribute_mapping = {
    "google.subject" = "assertion.sub"
    "attribute.idp"  = "'apple'"
  }

  attribute_condition = join(" || ", [for aud in var.apple_allowed_audiences : "assertion.aud == '${aud}'"])
}

locals {
  google_oidc_principal = "principal://iam.googleapis.com/${google_iam_workload_identity_pool.pool.name}/subject/${google_service_account.testsa.unique_id}"
  aws_role_principal    = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.pool.name}/attribute.aws_role/arn:aws:sts::${var.aws_account_id}:assumed-role/${var.aws_role_name}"
  apple_idp_principal   = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.pool.name}/attribute.idp/apple"
}

# Allow testsa's federated principal to impersonate testsa.
resource "google_service_account_iam_member" "google_oidc_workload_identity_user" {
  service_account_id = google_service_account.testsa.name
  role               = "roles/iam.workloadIdentityUser"
  member             = local.google_oidc_principal
}

# Allow Google OIDC and AWS federated principals to impersonate impersonation-target.
resource "google_service_account_iam_member" "google_oidc_impersonation_token_creator" {
  service_account_id = google_service_account.impersonation_target.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = local.google_oidc_principal
}

resource "google_service_account_iam_member" "aws_impersonation_token_creator" {
  count = local.aws_enabled ? 1 : 0

  service_account_id = google_service_account.impersonation_target.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = local.aws_role_principal

  depends_on = [google_iam_workload_identity_pool_provider.aws]
}

# Grant least-privilege BigQuery metadataViewer for live API verification on an unbilled project.
resource "google_project_iam_member" "google_oidc_bigquery_metadata_viewer" {
  project = var.project
  role    = "roles/bigquery.metadataViewer"
  member  = local.google_oidc_principal
}

resource "google_project_iam_member" "aws_bigquery_metadata_viewer" {
  count = local.aws_enabled ? 1 : 0

  project = var.project
  role    = "roles/bigquery.metadataViewer"
  member  = local.aws_role_principal

  depends_on = [google_iam_workload_identity_pool_provider.aws]
}

resource "google_project_iam_member" "apple_bigquery_metadata_viewer" {
  count = local.apple_enabled ? 1 : 0

  project = var.project
  role    = "roles/bigquery.metadataViewer"
  member  = local.apple_idp_principal

  depends_on = [google_iam_workload_identity_pool_provider.apple_oidc]
}

resource "google_project_iam_member" "impersonation_target_bigquery_metadata_viewer" {
  project = var.project
  role    = "roles/bigquery.metadataViewer"
  member  = "serviceAccount:${google_service_account.impersonation_target.email}"
}
