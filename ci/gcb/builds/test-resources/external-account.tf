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

# Secret container for the non-public Terraform variables (AWS account ID,
# AWS role name, developer group, Apple ID audiences) used when applying
# `ci/gcb/external-account-test/`.
#
# Secret versions are populated out-of-band via `gcloud secrets versions add`
# so non-public values stay out of git and Terraform state.
resource "google_secret_manager_secret" "external-account-test-tfvars" {
  project   = var.project
  secret_id = "external-account-test-tfvars"

  # Prevent Terraform from accidentally destroying out-of-band secret versions.
  lifecycle {
    prevent_destroy = true
  }

  replication {
    auto {}
  }
}

# Secret container for the AWS IAM role ARN assumed by Cloud Build during
# AWS Workload Identity Federation integration tests.
#
# Secret versions are populated out-of-band via `gcloud secrets versions add`
# so the AWS account ID stays out of public build configs and Terraform state.
resource "google_secret_manager_secret" "aws-wif-role-arn" {
  project   = var.project
  secret_id = "aws-wif-role-arn"

  # Prevent Terraform from accidentally destroying out-of-band secret versions.
  lifecycle {
    prevent_destroy = true
  }

  replication {
    auto {}
  }
}
