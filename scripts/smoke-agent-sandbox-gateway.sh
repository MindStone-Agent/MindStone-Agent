#!/usr/bin/env bash
# The gateway's per-agent sandbox client smoke (#396, S4; plan v1.2 5.1, v2.2 2.21 and 2.22): the built gateway and
# core against scripts/stub-sandbox-manager.mjs (the real manager's server and request checks, REAL exec servers per
# agent), plus one real gateway (scripts/start-gateway.sh) for CL6's and CL5's routes, and the CLI's doctor for DR3.
# Rows GW3, GW5, GW7, GW8, GW9, DR1 to DR4, CL5, CL6, the 2.22 point 7 rows (P7i to P7iv), the lease, lazy start,
# retain, limits, validator, audit, egress, credential and "not installed" rows: the list, with the state each row sets
# up, is at the top of scripts/smoke-agent-sandbox-gateway.mjs. scripts/smoke-agent-sandbox-gateway-mutation.sh shows
# each rule can fail.
# Ports: MINDSTONE_SMOKE_PORT_BASE (default 45800) + 101 to + 114, a range no other smoke uses (the others take + 1 to
# + 100 and + 120 to + 309): the stub manager (+101), the live gateway's stub manager (+102), a port nothing listens on
# (+103, DR1), exec servers (+104 to +111), the live gateway (+112), the inbound rule's two servers (+113, +114).
# SMOKE_SKIP_BUILD=1 skips `npm run build:mindstone` (the mutation check builds first).
# Exit 0: passed. Exit 2: SKIP, a port it needs is in use. Anything else: a row failed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Agent sandbox gateway smoke test =="
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
for offset in $(seq 101 114); do
  port=$((BASE + offset))
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; exit 2; fi
done
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
rc=0
out="$(node scripts/smoke-agent-sandbox-gateway.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Agent sandbox gateway smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the gateway's per-agent sandbox client keeps each configured agent in its own sandbox with its own token, asks the manager only as it should, and never loses the Admin's data (#396, S4)" <<<"${out}"; then
  echo "Agent sandbox gateway smoke test failed: no pass line."
  exit 1
fi
# A leg that couldn't run here printed SKIP: the pass says how many, so it never reads as covering them.
skipped="$(grep -c '^SKIP ' <<<"${out}" || true)"
if [[ "${skipped}" -gt 0 ]]; then
  echo "Agent sandbox gateway smoke test passed. ${skipped} legs were skipped (the SKIP lines above) and are not covered by this pass."
else
  echo "Agent sandbox gateway smoke test passed."
fi
