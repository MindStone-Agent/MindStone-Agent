#!/usr/bin/env bash
# The sandbox manager against the real engine guard (#396, S2b's integration run): sandbox/control/manager.mjs drives
# sandbox/control/guard.mjs over the guard's socket, and the guard drives the stub engine (scripts/stub-docker-engine.mjs).
# Rows IG1 to IG10 and RC4. No Docker, no network but loopback, no build. The checks are
# scripts/smoke-sandbox-manager-guard.mjs. Ports: MINDSTONE_SMOKE_PORT_BASE + 89 and + 90.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Sandbox manager with the real guard smoke test =="
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
for port in $((BASE + 89)) $((BASE + 90)); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; exit 2; fi
done
rc=0
out="$(node scripts/smoke-sandbox-manager-guard.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Sandbox manager with the real guard smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the sandbox manager drives the real engine guard: create, keep, recreate, retain, evict and stop, only this install's (#396)" <<<"${out}"; then
  echo "Sandbox manager with the real guard smoke test failed: no pass line."
  exit 1
fi
echo "Sandbox manager with the real guard smoke test passed."
