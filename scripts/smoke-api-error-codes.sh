#!/usr/bin/env bash
set -euo pipefail

# The codes on the gateway's /admin/* and /user/* error answers (#845). Non-live: the real gateway, with token auth, the
# admin credential, the Console's signed identity and Users' agents on. Each row sends answers that are refused, and
# checks the status, the message (as it was before #845) and the code, as docs/gateway/API_REFERENCE.md lists it.
# The rows are in scripts/smoke-api-error-codes.mjs (one per route family; EC15 checks every answer the run saw).
# Binds gateway port base+174.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-api-error-codes.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-api-error-codes-logs.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 174))"
export BASE="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}" "${LOG_DIR}"
}
trap cleanup EXIT
fail() { echo "FAIL $1: $2" >&2; exit 1; }

require_port_free "${GATEWAY_PORT}"

# Per-run, made-up values: nothing here is a real credential.
RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export EC_GATEWAY_TOKEN="api-error-codes-gateway-${RAND}"
export EC_ADMIN_TOKEN="api-error-codes-admin-${RAND}"
export LOG_DIR PROJECT_ROOT

cd "${PROJECT_ROOT}"
echo "== API error codes smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
export DATA="${TEMP_RUNTIME}/mindstone"
export CONFIG="${DATA}/config.json"

EC_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export EC_IDENTITY_KEYS

python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
c = json.load(open(p))
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "EC_GATEWAY_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["EC_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["admin"] = {"tokenEnv": "EC_ADMIN_TOKEN"}
json.dump(c, open(p, "w"), indent=2)
d = os.environ["DATA"]
os.makedirs(d + "/agents/ua-e1", exist_ok=True)
json.dump({"version": 2, "agents": [
  {"id": "ua-e1", "ownerKey": "console:user-e", "name": "Echo one", "description": "", "model": None, "rankedRecall": False,
   "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-01T00:00:00Z"},
]}, open(d + "/agents/index.json", "w"))
open(d + "/agents/ua-e1/IDENTITY.md", "w").write("# ua-e1\n")
PY

# EC27 asks for a restart: with no supervisor declared it is refused, and nothing exits.
unset MINDSTONE_AGENT_SUPERVISOR
./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s "${BASE}/health" >/dev/null || fail setup "the gateway did not start: $(tail -5 "${LOG_DIR}/gateway.log")"
# A request signature dated within 2 s of the gateway process's start is refused (#394): wait 3 s past its first answer.
up="$(date +%s)"
while [[ "$(date +%s)" -le "$((up + 3))" ]]; do sleep 0.25; done

node scripts/smoke-api-error-codes.mjs || fail EC "see above"

echo "API error codes smoke test passed"
