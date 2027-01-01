#!/usr/bin/env bash
# Sandbox contract smoke (#396): the engine guard's frozen call schema (sandbox/control/guard-rpc.schema.json), the
# engine requests it may send (sandbox/control/engine-requests.schema.json), the validator both sides use
# (sandbox/control/contract.mjs) and the configured agents' id rule (sandbox/control/ca-test-vector.json). No Docker,
# no network, no build. The checks are scripts/smoke-sandbox-contract.mjs; scripts/smoke-sandbox-contract-mutation.sh
# shows each kind can fail.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Sandbox contract smoke test =="
rc=0
out="$(node scripts/smoke-sandbox-contract.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Sandbox contract smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the sandbox contract refuses every guard call and engine request outside its schemas (#396)" <<<"${out}"; then
  echo "Sandbox contract smoke test failed: no pass line."
  exit 1
fi
echo "Sandbox contract smoke test passed."
