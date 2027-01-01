#!/usr/bin/env bash
# The exec server's per-agent mode (#396): sandbox/server.mjs run with node on this machine in the environment the
# engine guard's template gives each kind of sandbox, rows EX1 to EX4 and PJL2. No Docker, no build. It needs Linux
# (/proc, for the OOM score rows). The checks are scripts/smoke-sandbox-exec-agent.mjs;
# scripts/smoke-sandbox-exec-agent-mutation.sh shows each rule can fail. Port: MINDSTONE_SMOKE_PORT_BASE + 94.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Exec server per-agent smoke test =="
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
for port in $((BASE + 94)); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; exit 2; fi
done
rc=0
out="$(node scripts/smoke-sandbox-exec-agent.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Exec server per-agent smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the exec server's per-agent mode checks its token by hash, names its sandbox to egress, aims the OOM killer at commands and checks the project folder's identity first (#396)" <<<"${out}"; then
  echo "Exec server per-agent smoke test failed: no pass line."
  exit 1
fi
echo "Exec server per-agent smoke test passed."
