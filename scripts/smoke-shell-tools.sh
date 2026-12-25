#!/usr/bin/env bash
# Shell tools for the agent: GET/PUT /admin/tools/shell and the doctor's carry-over warning.
# A real gateway with the admin API on, a mock route, and no sandbox until the last legs give it a token file.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-shell-tools-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 61))"
stop_gateway() { if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi; }
cleanup() { stop_gateway; rm -rf "${TEMP_RUNTIME}"; }
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export SHELL_SMOKE_TOKEN="shell-smoke-service-token"
export SHELL_SMOKE_ADMIN_TOKEN="shell-smoke-admin-token"
unset MINDSTONE_SANDBOX_TOKEN_FILE MINDSTONE_SANDBOX_URL
cd "${PROJECT_ROOT}"
echo "== Shell tools smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
AUDIT="${TEMP_RUNTIME}/mindstone/admin/audit.jsonl"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
fail() { echo "FAIL: $*" >&2; exit 1; }

python3 - "${CONFIG}" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1]); c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SHELL_SMOKE_TOKEN"}
gw["admin"] = {"tokenEnv": "SHELL_SMOKE_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "pi": {"builtinTools": ["read"]}}
p.write_text(json.dumps(c, indent=2))
PY

start_gateway() {
  ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  fail "the gateway didn't start; see ${TEMP_RUNTIME}/gateway.log"
}
H=(-H "Authorization: Bearer ${SHELL_SMOKE_TOKEN}" -H "x-mindstone-admin-token: ${SHELL_SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: admin-1' -H 'content-type: application/json')
get() { curl -s "${H[@]}" "${BASE}/admin/tools/shell"; }
put() { curl -s -o "${TEMP_RUNTIME}/put.json" -w '%{http_code}' -X PUT "${H[@]}" --data "$1" "${BASE}/admin/tools/shell"; }
field() { node -e 'const v = JSON.parse(require("fs").readFileSync(0, "utf8")); const path = process.argv[1].split("."); let x = v; for (const k of path) x = x?.[k]; console.log(typeof x === "object" ? JSON.stringify(x) : String(x));' "$1"; }
cfg() { node -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); console.log(JSON.stringify({ sandbox: c.sandbox?.enabled ?? null, gateway: c.routing?.pi?.gatewayBuiltinTools ?? "unset", terminal: c.routing?.pi?.builtinTools ?? "unset" }));' "${CONFIG}"; }

start_gateway

# 1. Admin only: no admin credential, no route.
code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${SHELL_SMOKE_TOKEN}" "${BASE}/admin/tools/shell")"
[[ "${code}" == "401" ]] || fail "admin route without the admin credential: expected 401, got ${code}"
echo "ok: needs the admin credential"

# 2. A fresh install: off; this gateway has no sandbox.
view="$(get)"
[[ "$(echo "${view}" | field mode)" == "off" ]] || fail "fresh install should read off: ${view}"
[[ "$(echo "${view}" | field sandbox.available)" == "false" ]] || fail "no sandbox token file, so the sandbox isn't available: ${view}"
[[ "$(echo "${view}" | field terminalTools)" == '["read"]' ]] || fail "terminal tools should be reported: ${view}"
[[ "$(echo "${view}" | field project)" == '{"folder":null,"mounted":null}' ]] || fail "no project folder (#613) without MINDSTONE_PROJECT_DIR: ${view}"
echo "ok: fresh install reads off, sandbox unavailable, no project folder"

# 3. Without the advanced-settings permission: refused, audited, nothing written.
before="$(cfg)"
code="$(put '{"mode":"server"}')"
[[ "${code}" == "403" ]] || fail "server mode without advanced settings: expected 403, got ${code}"
grep -Eq '"path": ?"tools.shell"' "${TEMP_RUNTIME}/put.json" || fail "the refusal should name tools.shell, so the Console can ask for advanced settings inline: $(cat "${TEMP_RUNTIME}/put.json")"
[[ "$(cfg)" == "${before}" ]] || fail "a refused change must not touch the config: $(cfg)"
tail -n 1 "${AUDIT}" | grep -q '"action":"refused"' || fail "the refusal should be audited: $(tail -n 1 "${AUDIT}")"
tail -n 1 "${AUDIT}" | grep -q '"target":"shell_tools"' || fail "the refusal should name shell tools: $(tail -n 1 "${AUDIT}")"
echo "ok: needs advanced settings, refusal audited"

# 4. Grant advanced settings, then bad bodies are refused.
curl -sf -X POST "${H[@]}" --data '{"enabled":true,"confirm":"enable advanced settings"}' "${BASE}/admin/permissions/advanced" >/dev/null
for body in '{"mode":"on"}' '{}' '{"mode":"server","extra":1}' '{"mode":["server"]}'; do
  code="$(put "${body}")"
  [[ "${code}" == "400" ]] || fail "body ${body}: expected 400, got ${code}"
  tail -n 1 "${AUDIT}" | grep -q '"reason":"invalid"' || fail "a refused body should be audited: $(tail -n 1 "${AUDIT}")"
done
echo "ok: only { mode: off | sandbox | server } is accepted"

# 5. On the server: all four built-ins, sandbox off, the terminal's setting untouched, audited.
code="$(put '{"mode":"server"}')"
[[ "${code}" == "200" ]] || fail "server mode: expected 200, got ${code}: $(cat "${TEMP_RUNTIME}/put.json")"
[[ "$(cfg)" == '{"sandbox":false,"gateway":["read","bash","edit","write"],"terminal":["read"]}' ]] || fail "server mode config: $(cfg)"
[[ "$(field mode < "${TEMP_RUNTIME}/put.json")" == "server" ]] || fail "the answer should read server: $(cat "${TEMP_RUNTIME}/put.json")"
tail -n 1 "${AUDIT}" | grep -q '"action":"shell_tools_changed","from":"off","to":"server"' || fail "the change should be audited with from and to: $(tail -n 1 "${AUDIT}")"
echo "ok: on the server writes all four built-ins, audited off -> server"

# 6. In the sandbox, on a gateway with no sandbox: refused (409), audited, nothing written.
before="$(cfg)"
code="$(put '{"mode":"sandbox"}')"
[[ "${code}" == "409" ]] || fail "sandbox mode with no sandbox: expected 409, got ${code}"
[[ "$(cfg)" == "${before}" ]] || fail "a refused sandbox change must not touch the config: $(cfg)"
tail -n 1 "${AUDIT}" | grep -q '"reason":"no_sandbox"' || fail "the refusal should say no sandbox: $(tail -n 1 "${AUDIT}")"
echo "ok: in the sandbox is refused without a sandbox"

# 7. Off: no built-ins on gateway turns.
code="$(put '{"mode":"off"}')"
[[ "${code}" == "200" ]] || fail "off: expected 200, got ${code}"
[[ "$(cfg)" == '{"sandbox":false,"gateway":[],"terminal":["read"]}' ]] || fail "off config: $(cfg)"
echo "ok: off writes no built-ins"
stop_gateway

# 8. A gateway with a sandbox token: in the sandbox turns it on and removes the gateway list.
SANDBOX_TOKEN="${TEMP_RUNTIME}/sandbox-token"
printf '%s' "0123456789abcdef0123456789abcdef0123" > "${SANDBOX_TOKEN}"
export MINDSTONE_SANDBOX_TOKEN_FILE="${SANDBOX_TOKEN}"
start_gateway
[[ "$(get | field sandbox.available)" == "true" ]] || fail "with a token file the sandbox is available: $(get)"
code="$(put '{"mode":"sandbox"}')"
[[ "${code}" == "200" ]] || fail "sandbox mode: expected 200, got ${code}: $(cat "${TEMP_RUNTIME}/put.json")"
[[ "$(cfg)" == '{"sandbox":true,"gateway":"unset","terminal":["read"]}' ]] || fail "sandbox mode config: $(cfg)"
[[ "$(get | field mode)" == "sandbox" ]] || fail "should read sandbox: $(get)"
[[ "$(get | field tools)" == '["read","bash","edit","write"]' ]] || fail "sandbox mode runs all four: $(get)"
echo "ok: in the sandbox sets sandbox.enabled and removes the gateway list"
stop_gateway
# 8b. The approved project folder (#613): shown read-only from the gateway's environment, with whether the sandbox
# has it mounted (here no sandbox answers, so that is unknown). No admin request sets or changes it.
export MINDSTONE_PROJECT_DIR=/home/dev/game MINDSTONE_SANDBOX_URL="http://127.0.0.1:$((SMOKE_PORT_BASE + 63))"
start_gateway
[[ "$(get | field project)" == '{"folder":"/home/dev/game","mounted":null}' ]] || fail "the approved folder is shown, its mount unknown with no sandbox answering: $(get)"
before="$(cfg)"
code="$(put '{"mode":"sandbox","project":"/etc"}')"
[[ "${code}" == "400" && "$(cfg)" == "${before}" ]] || fail "a PUT naming a project folder is refused and changes nothing: ${code} $(cat "${TEMP_RUNTIME}/put.json")"
code="$(curl -s -o /dev/null -w '%{http_code}' -X PATCH "${H[@]}" --data '{"set":{"workspace.projectDir":"/etc"}}' "${BASE}/admin/config")"
[[ "$(get | field project.folder)" == "/home/dev/game" ]] || fail "nothing in the admin API changes the folder: $(get)"
! grep -q "/etc" <(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).workspace ?? {}))' "${CONFIG}") || fail "a config write named a folder"
echo "ok: the project folder is shown read-only (${code} for a config write naming one), and no admin request sets it"
stop_gateway
unset MINDSTONE_SANDBOX_TOKEN_FILE MINDSTONE_PROJECT_DIR MINDSTONE_SANDBOX_URL

# 9. Carry-over: a config from before the split (terminal built-ins, no gateway list, no sandbox).
python3 - "${CONFIG}" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1]); c = json.loads(p.read_text())
c.pop("sandbox", None)
c["routing"]["mode"] = "pi-session"  # the doctor reports built-ins for the pi-session route
c["routing"]["pi"] = {"builtinTools": ["read", "bash"]}
p.write_text(json.dumps(c, indent=2))
PY
start_gateway
view="$(get)"
[[ "$(echo "${view}" | field carryOver)" == "true" ]] || fail "should report carry-over: ${view}"
[[ "$(echo "${view}" | field mode)" == "off" ]] || fail "carry-over is not widened: still off: ${view}"
doctor="$(curl -s "${H[@]}" "${BASE}/admin/doctor")"
echo "${doctor}" | node -e '
const r = JSON.parse(require("fs").readFileSync(0, "utf8"));
const checks = r.checks ?? r.report?.checks ?? [];
const c = checks.find((x) => x.id === "piSession.localBuiltinTools");
if (!c) { console.error("FAIL: no piSession.localBuiltinTools line in the doctor"); process.exit(1); }
if (c.severity !== "warn") { console.error("FAIL: carry-over should warn, got " + c.severity); process.exit(1); }
if (!c.detail.includes("Shell tools in the Console") || !c.detail.includes(String.raw`routing.pi.gatewayBuiltinTools to ["read","bash"]`)) { console.error("FAIL: the warning should say how to restore: " + c.detail); process.exit(1); }
console.log("ok: doctor warns on carry-over and says how to restore");'
[[ "$(cfg)" == '{"sandbox":null,"gateway":"unset","terminal":["read","bash"]}' ]] || fail "the doctor and GET must not change the config: $(cfg)"
echo "ok: carry-over left as it is"
stop_gateway

# 10. The sandbox on with an empty list gives the Admin no tools: it reads as off, not custom.
python3 - "${CONFIG}" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1]); c = json.loads(p.read_text())
c["sandbox"] = {"enabled": True}
c["routing"]["pi"] = {"gatewayBuiltinTools": []}
p.write_text(json.dumps(c, indent=2))
PY
start_gateway
[[ "$(get | field mode)" == "off" ]] || fail "sandbox on with no tools should read off: $(get)"
echo "ok: sandbox on with no tools reads off"
stop_gateway
echo "== Shell tools smoke test passed =="
