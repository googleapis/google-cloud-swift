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

output "project_id" {
  description = "External-account test project ID (EXTERNAL_ACCOUNT_PROJECT / EXTERNAL_ACCOUNT_AWS_PROJECT)."
  value       = var.project
}

output "project_number" {
  description = "Numeric project number for the external-account test project."
  value       = data.google_project.external_account.number
}

output "service_account_email" {
  description = "OIDC subject service account email (EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL)."
  value       = google_service_account.testsa.email
}

output "impersonation_target_email" {
  description = "Impersonation target service account email (EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL / EXTERNAL_ACCOUNT_AWS_IMPERSONATION_TARGET_EMAIL)."
  value       = google_service_account.impersonation_target.email
}

output "google_oidc_audience" {
  description = "Google OIDC WIF provider URI (GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE)."
  value       = "//iam.googleapis.com/${google_iam_workload_identity_pool.pool.name}/providers/${google_iam_workload_identity_pool_provider.google_oidc.workload_identity_pool_provider_id}"
}

output "aws_audience" {
  description = "AWS WIF provider URI (GOOGLE_WORKLOAD_IDENTITY_AWS_AUDIENCE), or null when AWS WIF is not configured."
  value       = length(google_iam_workload_identity_pool_provider.aws) > 0 ? "//iam.googleapis.com/${google_iam_workload_identity_pool.pool.name}/providers/${google_iam_workload_identity_pool_provider.aws[0].workload_identity_pool_provider_id}" : null
}

output "apple_oidc_audience" {
  description = "Apple ID WIF provider URI (APPLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE), or null when Apple ID WIF is not configured."
  value       = length(google_iam_workload_identity_pool_provider.apple_oidc) > 0 ? "//iam.googleapis.com/${google_iam_workload_identity_pool.pool.name}/providers/${google_iam_workload_identity_pool_provider.apple_oidc[0].workload_identity_pool_provider_id}" : null
}
