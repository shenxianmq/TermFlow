#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

setup_standalone_e2e_context

REPORT_OUT="${1:-${E2E_TMP_ROOT}/tier2-report.json}"

echo "==> Running Tier 2 Boundary & Corner Cases (43 tests across F-A..F-H)..."
"${E2E_HARNESS_BIN}" tier2 \
    --sshd-env "${E2E_PRIMARY_ENV_JSON}" \
    --bastion-env "${E2E_BASTION_ENV_JSON}" \
    --tmp-root "${E2E_TMP_ROOT}" \
    --data-dir "${E2E_DATA_DIR}" \
    --ephemeral-root "${E2E_EPHEMERAL_ROOT}" \
    --known-hosts "${E2E_KNOWN_HOSTS}" \
    --project-root "${PROJECT_ROOT}" \
    --mock-responders "${MOCK_RESPONDERS}" \
    --app-bundle "${APP_BUNDLE}" \
    --report "${REPORT_OUT}"
