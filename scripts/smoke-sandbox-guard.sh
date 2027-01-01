#!/usr/bin/env bash
# Engine guard smoke (#396): sandbox/control/guard.mjs against a stub engine on a Unix socket
# (scripts/stub-docker-engine.mjs), rows GU1 to GU20. No Docker, no network, no build. The checks are
# scripts/smoke-sandbox-guard.mjs; scripts/smoke-sandbox-guard-mutation.sh shows each rule can fail.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Engine guard smoke test =="
rc=0
out="$(node scripts/smoke-sandbox-guard.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Engine guard smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the engine guard sends the engine only its templates, for this install, checked before every act (#396)" <<<"${out}"; then
  echo "Engine guard smoke test failed: no pass line."
  exit 1
fi
echo "Engine guard smoke test passed."
