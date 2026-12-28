#!/usr/bin/env bash
# Removed agents (#675): a turn that still names an agent an Admin removed gets one readable refusal (agent_removed,
# "<Name> was removed. Start a new chat with another agent."), with nothing stored and no model asked, on every turn
# entry point. One gateway on the pi-session route with the tool-turns stub model and the loopback connector; stub
# models only, no Docker, no live model. The checks are in scripts/smoke-agent-removed-checks.mjs:
#   T1  the Console's chat (an Admin): 200 reply, streamed and not; T1b a User, for an agent Users could use; T1c a
#       direct caller: 410; T1e a request that fails its own identity check learns nothing; T1f a User, for an agent
#       only Admins could use (and an entry recorded before usersCouldAsk): "That agent isn't available to you." (#779), the name nowhere;
#       T1g an Admin, for that agent: the refusal
#   T2  POST /v1/responses: 410   T3  POST /chat/send: 410   T4  RPC chat.send: 410   T5  App Engine runs: 410
#   T6  a connector whose routing.defaultAgentId names a removed agent: the reply to each admitted sender, nothing
#       for an untriggered message, nothing stored, the runtime status names the removal
#   T7  the delegate tool, for an agent removed while the asking turn ran: the tool's sentence, no child session
#   T8a an id not removed gets a User the same answer as any id they can't use (#779), before and after a removal,
#       and a missing record logs nothing;
#   T8b configured wins (a raw re-add runs); T8c made again on the Agents page: out of the record, runs;
#   T8d ids are matched exactly; T8e a title request is never refused
#   T9  an unreadable record: read as none, one warning line, the doctor names its path only
#   T10 the reference documents the code, the text and the log line as the gateway gives them
#   T11 one log line per refusal   T12 the name at every entry point; T12b an unsafe name bounded; T12c no name
# Ports: the gateway on base+160 and the stub model on base+161 (MINDSTONE_SMOKE_PORT_BASE). Each port must be free
# before every gateway start; with MINDSTONE_SMOKE_PORT_LO and MINDSTONE_SMOKE_PORT_HI set, each must also be inside
# that range. Failures print "FAIL <id>: ...". AG5_CONTINUE=1 records every failing check and goes on (the mutation
# check reads which ones failed). SMOKE_SKIP_BUILD=1 skips the build. Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
export AG5_GATEWAY_PORT="$((SMOKE_PORT_BASE + 160))" AG5_STUB_PORT="$((SMOKE_PORT_BASE + 161))"
for port in "${AG5_GATEWAY_PORT}" "${AG5_STUB_PORT}"; do
  if [[ -n "${MINDSTONE_SMOKE_PORT_LO:-}" || -n "${MINDSTONE_SMOKE_PORT_HI:-}" ]]; then
    (( port >= ${MINDSTONE_SMOKE_PORT_LO:-0} && port <= ${MINDSTONE_SMOKE_PORT_HI:-65535} )) || { echo "FAIL setup: port ${port} is outside ${MINDSTONE_SMOKE_PORT_LO:-0}-${MINDSTONE_SMOKE_PORT_HI:-65535}" >&2; exit 1; }
  fi
  require_port_free "${port}"
done
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-removed.XXXXXX")"
export AG5_PIDS="${TEMP_RUNTIME}/pids"
cleanup() {
  if [[ -f "${AG5_PIDS}" ]]; then
    while IFS= read -r pid; do kill "${pid}" >/dev/null 2>&1 || true; done <"${AG5_PIDS}"
  fi
  rm -rf "${TEMP_RUNTIME}"
}
# A run that never reached its end exits 1 even when bash reports 0, so a stop part way is never read as a pass.
completed=""
trap 'status=$?; cleanup; [[ ${status} -ne 0 || -n "${completed}" ]] || status=1; exit "${status}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" PROJECT_ROOT
cd "${PROJECT_ROOT}"
echo "== Removed agents smoke test =="
[[ -n "${SMOKE_SKIP_BUILD:-}" ]] || npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
node "${SCRIPT_DIR}/smoke-agent-removed-checks.mjs"
completed=1
