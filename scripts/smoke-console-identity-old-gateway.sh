#!/usr/bin/env bash
# A gateway from before signed identity (#394) loads gateway.consoleIdentity (docs/gateway/SIGNED_IDENTITY.md): an
# install whose config has the Console's public key and then runs an older release (by hand; the installer's guard
# refuses one while Users' agents are on) keeps working, trusting forwarded identity as that release did.
# OLD_REF (default v0.3.9-beta) is exported with git archive into a temporary folder, installed (npm ci) and built
# there, then:
#   (validate) its config validation and its doctor raise nothing about gateway.consoleIdentity
#   (start)    its gateway starts with the setting and answers /health
#   (forward)  a request with the service token, identity headers and a signature header is answered (200), as before
# Uses one port, MINDSTONE_SMOKE_PORT_BASE + 60 (default 45860). Takes a few minutes (the install and build).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OLD_REF="${OLD_REF:-v0.3.9-beta}"
PORT=$(( ${MINDSTONE_SMOKE_PORT_BASE:-45800} + 60 ))
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-old-gateway.XXXXXX")"
gateway_pid=""
completed=""
cleanup() {
  local status=$?
  if [[ -n "${gateway_pid}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${T}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the smoke stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT
if (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null; then echo "SKIP: port ${PORT} is in use; nothing was checked." >&2; completed=1; exit 2; fi
FAILED=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; FAILED=$((FAILED + 1)); fi; }

echo "== ${OLD_REF}: export, install, build =="
OLD="${T}/old"; mkdir -p "${OLD}"
git -C "${ROOT}" archive "${OLD_REF}" | tar -x -C "${OLD}"
[[ ! -e "${OLD}/deploy/markers/signed-identity-v1" ]] || { echo "${OLD_REF} already has the signed identity marker: not an older release" >&2; exit 1; }
(cd "${OLD}" && npm ci --no-audit --no-fund >"${T}/npm.log" 2>&1 && npm run build:pi >>"${T}/npm.log" 2>&1 && npm run build:mindstone >>"${T}/npm.log" 2>&1) || { tail -n 20 "${T}/npm.log" >&2; exit 1; }

RUNTIME="${T}/runtime"
export MINDSTONE_AGENT_RUNTIME_DIR="${RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${PORT}" PI_CODING_AGENT_DIR="${RUNTIME}/pi-agent"
(cd "${OLD}" && ./scripts/init-runtime.sh >"${T}/init.log")
KEY="$(node --input-type=module -e 'import { generateIdentityKeys } from "'"${ROOT}"'/scripts/lib/sign-identity.mjs"; console.log(generateIdentityKeys().publicKey)')"
CONFIG="${RUNTIME}/mindstone/config.json"
mkdir -p "${RUNTIME}/mindstone/secrets"
printf 'old-gateway-smoke-service-token\n' >"${RUNTIME}/mindstone/secrets/gateway-token"; chmod 600 "${RUNTIME}/mindstone/secrets/gateway-token"
KEY="${KEY}" node -e '
  const fs = require("fs"), f = process.argv[1], c = JSON.parse(fs.readFileSync(f, "utf8"));
  c.gateway = { ...(c.gateway || {}), auth: { mode: "token", tokenFile: "secrets/gateway-token" }, http: { ...((c.gateway || {}).http || {}), chatCompletions: { enabled: true } }, consoleIdentity: { publicKeys: [process.env.KEY] } };
  fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n");' "${CONFIG}"

echo "== (validate) =="
validate="$(cd "${OLD}" && node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const core = await import(process.cwd() + "/packages/mindstone-core/dist/index.js");
  const config = JSON.parse(readFileSync(process.argv[1], "utf8"));
  const all = core.validateMindStoneConfig(config);
  // The control: the same validator refuses a blank gateway.host, so an empty answer below is its answer, not silence.
  const control = core.validateMindStoneConfig({ ...config, gateway: { ...config.gateway, host: " " } });
  const issues = all.filter((issue) => typeof issue !== "string" || /console/i.test(issue));
  const report = core.getMindStoneDoctorReport({ inContainer: false });
  const lines = report.checks.filter((entry) => entry.severity !== "pass" && /consoleIdentity/i.test(`${entry.title} ${entry.detail ?? ""}`));
  console.log(JSON.stringify({ issues, lines, control: control.some((issue) => /gateway\.host/.test(String(issue))) }));' "${CONFIG}")"
check "(validate) ${OLD_REF}'s config validation and doctor raise nothing about gateway.consoleIdentity" '[[ "${validate}" == "{\"issues\":[],\"lines\":[],\"control\":true}" ]]'

echo "== (start) and (forward) =="
(cd "${OLD}" && exec node packages/mindstone-gateway/dist/main.js >"${T}/gateway.log" 2>&1) &
gateway_pid=$!
for _ in $(seq 1 60); do curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/health" 2>/dev/null && break; sleep 0.5; done
check "(start) ${OLD_REF}'s gateway starts with the setting and answers /health" 'curl -fsS -o /dev/null "http://127.0.0.1:${PORT}/health"'
code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer old-gateway-smoke-service-token' -H 'x-mindstone-user-id: 6650f1c2a9b3e4d5f6a7b802' -H 'x-mindstone-user-role: USER' -H 'x-mindstone-identity-signature: v1;kid=0000000000000000;ts=1;scope=chat;nonce=;model=;sig=x' "http://127.0.0.1:${PORT}/v1/models")"
check "(forward) a request with identity headers and a signature header is answered as before (200)" '[[ "${code}" == 200 ]]'
check "(start) the setting is still in its config after the start" 'grep -q "consoleIdentity" "${CONFIG}"'

[[ "${FAILED}" == 0 ]] || { echo "${FAILED} check(s) failed." >&2; exit 1; }
echo "Old gateway console identity smoke passed (${OLD_REF})."
completed=1
