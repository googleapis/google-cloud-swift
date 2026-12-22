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

variable "project" {
  description = "The dedicated external-account (BYOID) test project ID."
  type        = string
  default     = "swift-external-account-joonix"
}

variable "runner_project_id" {
  description = "The GCP project ID hosting the Cloud Build integration-test runner service account. Set to empty string to skip the runner binding."
  type        = string
  default     = "swift-sdk-testing"
}

variable "build_runner_account_id" {
  description = "The account ID of the Cloud Build integration-test runner service account."
  type        = string
  default     = "integration-test-runner"
}

variable "developer_group" {
  description = "Optional group email granted Service Account Token Creator on testsa for local BYOID integration testing."
  type        = string
  default     = ""
}

variable "service_account_id" {
  description = "The account ID for the external-account OIDC subject service account."
  type        = string
  default     = "testsa"
}

variable "impersonation_target_account_id" {
  description = "The account ID for the service account impersonation target."
  type        = string
  default     = "impersonation-target"
}

variable "workload_identity_pool_id" {
  description = "The Workload Identity Pool ID for Swift BYOID integration tests."
  type        = string
  default     = "swift-idp"
}

variable "aws_account_id" {
  description = "Optional 12-digit AWS account ID trusted by the AWS Workload Identity Pool provider (must be paired with aws_role_name)."
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^$|^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id must be empty or a 12-digit AWS account ID."
  }
}

variable "aws_role_name" {
  description = "Optional AWS IAM role name assumed during AWS WIF integration tests (must be paired with aws_account_id)."
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^$|^[A-Za-z0-9+=,.@_-]+$", var.aws_role_name))
    error_message = "aws_role_name must be empty or a valid AWS IAM role name."
  }
}

variable "apple_allowed_audiences" {
  description = "Optional Sign in with Apple client IDs (Bundle/Services IDs) for the apple-idp OIDC provider."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for aud in var.apple_allowed_audiences : can(regex("^[A-Za-z0-9._-]+$", aud))])
    error_message = "Each entry in apple_allowed_audiences must be a valid non-empty Bundle or Services ID."
  }
}
