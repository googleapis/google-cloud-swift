#!/usr/bin/env bash
#
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

# Load temporary AWS STS credentials handed off by the official AWS CLI step
# in ci/gcb/integration-tests.yaml (when present) into unexported shell
# variables and delete the file immediately before running `fetch.sh` /
# `swift package resolve`.
aws_sts_creds_file="${AWS_STS_CREDS_FILE:-/workspace/.aws-sts-creds}"
cleanup_aws_sts_creds() {
    rm -f "${aws_sts_creds_file}"
}
trap cleanup_aws_sts_creds EXIT

aws_sts_creds_loaded=0
aws_loaded_access_key_id=""
aws_loaded_secret_access_key=""
aws_loaded_session_token=""

if [[ -f "${aws_sts_creds_file}" ]]; then
    echo "--- Loading temporary AWS STS credentials ---"
    aws_xtrace_was_on=0
    if [[ $- == *x* ]]; then
        aws_xtrace_was_on=1
        set +x
    fi
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" != *=* ]]; then
            echo "✗ malformed line in ${aws_sts_creds_file}" >&2
            exit 1
        fi
        key="${line%%=*}"
        value="${line#*=}"
        case "${key}" in
            AWS_ACCESS_KEY_ID)
                aws_loaded_access_key_id="${value}"
                ;;
            AWS_SECRET_ACCESS_KEY)
                aws_loaded_secret_access_key="${value}"
                ;;
            AWS_SESSION_TOKEN)
                aws_loaded_session_token="${value}"
                ;;
            *)
                echo "✗ unexpected key in ${aws_sts_creds_file}" >&2
                exit 1
                ;;
        esac
    done < "${aws_sts_creds_file}"
    rm -f "${aws_sts_creds_file}"
    unset line key value
    if [[ -z "${aws_loaded_access_key_id}" || -z "${aws_loaded_secret_access_key}" || -z "${aws_loaded_session_token}" ]]; then
        echo "✗ ${aws_sts_creds_file} did not contain complete AWS credentials" >&2
        exit 1
    fi
    aws_sts_creds_loaded=1
    if (( aws_xtrace_was_on )); then
        set -x
    fi
    unset aws_xtrace_was_on
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

source "${SCRIPT_DIR}/fetch.sh"
source "${SCRIPT_DIR}/build-flags.sh"

flags=("${build_flags[@]}")
if [[ -z "${PROJECT_ID:-}" ]]; then
    echo "✗ missing PROJECT_ID environment variable"
    exit 1
fi
export GOOGLE_CLOUD_PROJECT="${PROJECT_ID}"
export GOOGLE_CLOUD_SWIFT_TEST_SERVICE_ACCOUNT=swift-sdk-test@${GOOGLE_CLOUD_PROJECT}.iam.gserviceaccount.com
export GOOGLE_CLOUD_SWIFT_TEST_BUCKET=${GOOGLE_CLOUD_PROJECT}-test-bucket
export GOOGLE_CLOUD_SWIFT_TEST_STORAGE_KMS_KEY_RING=us-central1
export GOOGLE_CLOUD_SWIFT_TEST_STORAGE_KMS_RING=us-central1

# Workload Identity Federation (BYOID) integration test configuration
export EXTERNAL_ACCOUNT_PROJECT="rust-external-account-joonix"
export EXTERNAL_ACCOUNT_SERVICE_ACCOUNT_EMAIL="testsa@${EXTERNAL_ACCOUNT_PROJECT}.iam.gserviceaccount.com"
export EXTERNAL_ACCOUNT_IMPERSONATION_TARGET_EMAIL="impersonation-target@${EXTERNAL_ACCOUNT_PROJECT}.iam.gserviceaccount.com"
# The STS audience URI is constructed as:
#   //iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/${LOCATION}/workloadIdentityPools/${POOL_ID}/providers/${PROVIDER_ID}
# where:
#   - PROJECT_NUMBER: 1092239828259 (numeric ID of rust-external-account-joonix, retrieved via:
#       gcloud projects describe rust-external-account-joonix --format='value(projectNumber)')
#   - LOCATION: global
#   - POOL_ID: google-idp
#   - PROVIDER_ID: google-idp
export GOOGLE_WORKLOAD_IDENTITY_OIDC_AUDIENCE="//iam.googleapis.com/projects/1092239828259/locations/global/workloadIdentityPools/google-idp/providers/google-idp"

if (( aws_sts_creds_loaded )); then
    aws_xtrace_was_on=0
    if [[ $- == *x* ]]; then
        aws_xtrace_was_on=1
        set +x
    fi
    export AWS_ACCESS_KEY_ID="${aws_loaded_access_key_id}"
    export AWS_SECRET_ACCESS_KEY="${aws_loaded_secret_access_key}"
    export AWS_SESSION_TOKEN="${aws_loaded_session_token}"
    export AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
    unset aws_loaded_access_key_id aws_loaded_secret_access_key aws_loaded_session_token
    if (( aws_xtrace_was_on )); then
        set -x
    fi
    unset aws_xtrace_was_on
fi

errors=0
count=1
echo "--- Running top-level integration tests ---"
if swift test "${flags[@]}" --quiet; then
    echo; echo "✓ integration tests passed"
else
    echo; echo "✗ integration tests failed"
    errors=$((errors + 1))
fi
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

for dir in pkgs/*; do
    [[ -f "${dir}/Package.swift" ]] || continue
    [[ -d "${dir}/Tests/IntegrationTests" ]] || continue
    count=$((count + 1))
    echo "--- Running ${dir} integration tests ---"
    # Pass `--enable-all-traits` to `resolve_package` so the resolved workspace
    # state matches `swift test` and does not re-trigger resolution without retries.
    if resolve_package "${dir}" --enable-all-traits && swift test "${flags[@]}" --quiet --package-path "${dir}" --enable-all-traits; then
        echo; echo "✓ ${dir} passed"
    else
        echo; echo "✗ ${dir} failed"
        errors=$((errors + 1))
    fi
done

echo; echo; echo "${count} local package(s) tested, ${errors} failure(s)."

if [[ ${errors} -gt 0 ]]; then
    exit 1
fi
