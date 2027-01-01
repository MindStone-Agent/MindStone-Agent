#!/usr/bin/env bash
# The egress proxy per agent (#396, S3): sandbox/egress/proxy.mjs picks a sandbox's list by the network a connection
# arrives on and the sandbox's credential (rows EG1 to EG11, and S3′'s: the id alone never opens a list, the right id
# with the wrong credential gets 407); core's sandbox egress store and the gateway sync's version 2 from the build. It
# needs Linux (127.0.0.2 on loopback). The checks are scripts/smoke-egress-agent.mjs;
# scripts/smoke-egress-agent-mutation.sh shows each rule can fail. Ports: MINDSTONE_SMOKE_PORT_BASE + 95 to + 99.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Egress per agent smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-0}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
for port in $((BASE + 95)) $((BASE + 96)) $((BASE + 97)) $((BASE + 98)) $((BASE + 99)); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; exit 2; fi
done
export PROXY_MODULE="${PROXY_MODULE:-${PROJECT_ROOT}/sandbox/egress/proxy.mjs}"
export CORE_MODULE="${CORE_MODULE:-${PROJECT_ROOT}/packages/mindstone-core/dist/index.js}"
export SYNC_MODULE="${SYNC_MODULE:-${PROJECT_ROOT}/packages/mindstone-gateway/dist/egress-allow-sync.js}"
rc=0
out="$(node scripts/smoke-egress-agent.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Egress per agent smoke test failed (exit ${rc})."
  exit 1
fi
if ! grep -qF "PASS: the egress proxy picks a sandbox's list by the network it arrives on and its credential, and never another's (#396)" <<<"${out}"; then
  echo "Egress per agent smoke test failed: no pass line."
  exit 1
fi
echo "Egress per agent smoke test passed."
