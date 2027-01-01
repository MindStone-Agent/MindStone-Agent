#!/usr/bin/env bash
# Sandbox manager smoke (#396): sandbox/control/manager.mjs against a stub engine guard on a Unix socket
# (scripts/stub-sandbox-guard.mjs), rows MG1 to MG14, the capacity rows MGC (CAP4 among them), CAP1 to CAP3, CAP6 and CAP7, RC1 to RC3 and RC5 to RC8, SW1, and G3 and G8's image half. No Docker,
# no network but loopback, no build. The checks are scripts/smoke-sandbox-manager.mjs;
# scripts/smoke-sandbox-manager-mutation.sh shows each rule can fail. Ports: MINDSTONE_SMOKE_PORT_BASE + 90 to + 95.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Sandbox manager smoke test =="
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
for port in $((BASE + 90)) $((BASE + 91)) $((BASE + 92)) $((BASE + 93)) $((BASE + 94)) $((BASE + 95)); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; exit 2; fi
done
rc=0
out="$(node scripts/smoke-sandbox-manager.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Sandbox manager smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the sandbox manager takes only its one request, asks the guard only what it should, and keeps one sandbox per id current (#396)" <<<"${out}"; then
  echo "Sandbox manager smoke test failed: no pass line."
  exit 1
fi
echo "Sandbox manager smoke test passed."
