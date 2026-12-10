#!/usr/bin/env bash
# Release checks (#322): the gateway asks the releases API for a newer release
# and the admin API reports it; nothing is downloaded or installed.
#   - units: version order (pre-releases, numeric parts), the newest release
#     (drafts and non-version tags skipped), the Console version from the notes,
#     the settings' defaults and bounds
#   - GET /admin/updates: this install's version (the root package.json), and
#     no release before a check
#   - POST /admin/updates/check: the newest release, its notes and tested Console
#     version, updateAvailable, an audit line; the request names the configured
#     repo and the gateway's version
#   - a failed check keeps the last good answer and says why
#   - an older or equal release is no update
#   - admin only: a regular user is refused
#   - the timer checks on its own, and with updates.check false nothing is ever
#     requested: not by the timer, not by Check now (409); the same with
#     "check": "false" (a string) and with a config that can't be read
#   - a configured repo is the one asked
#   - which installer made the install (#357): MINDSTONE_INSTALLER ps1 or sh is reported as `installer`, anything
#     else or unset is not; both installers write it to .env and compose passes it in
# Binds gateway port base+69 and a releases API stub on base+70; serialize per
# smoke protocol. Synthetic secrets only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-update-check-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 69))"
STUB_PORT="$((SMOKE_PORT_BASE + 70))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export UPD_TOKEN="update-check-smoke-service-token"
export UPD_ADMIN_TOKEN="update-check-smoke-admin-token"
export MINDSTONE_UPDATES_API_BASE="http://127.0.0.1:${STUB_PORT}"
cd "${PROJECT_ROOT}"
echo "== Update check smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
VERSION="$(node -p 'require("./package.json").version')"

# --- 0. Units.
npx tsx -e '
import { compareVersions, newestRelease, consoleVersionFromNotes, updatesSettings, parseVersion } from "./packages/mindstone-gateway/src/update-check.ts";
const fail = (message) => { console.error(message); process.exit(1); };
const older = [["0.2.0-beta", "0.2.0"], ["0.2.0-beta", "0.3.0-beta"], ["0.9.0", "0.10.0"], ["0.2.0-beta.1", "0.2.0-beta.2"], ["0.2.0-alpha", "0.2.0-beta"], ["0.2.0-beta", "0.2.0-beta.1"], ["v0.1.0-beta", "0.2.0-beta"], ["0.2.0-beta.9", "0.2.0-beta.10"]];
for (const [a, b] of older) {
  if (!(compareVersions(a, b) < 0)) fail(`${a} should be older than ${b}`);
  if (!(compareVersions(b, a) > 0)) fail(`${b} should be newer than ${a}`);
}
if (compareVersions("0.2.0-beta", "v0.2.0-beta") !== 0) fail("a v prefix should not change the version");
if (parseVersion("latest") !== null || parseVersion("0.2") !== null) fail("non-versions should not parse");
const releases = [
  { tag_name: "v0.3.0-beta", html_url: "https://example.test/r/3", published_at: "2026-12-20T00:00:00Z", prerelease: true, body: "Tested with **MindStone Console 0.2.0-beta**." },
  { tag_name: "v9.9.9", draft: true, body: "a draft" },
  { tag_name: "nightly", body: "not a version" },
  { tag_name: "v0.2.0-beta", html_url: "https://example.test/r/2", body: "MindStone Console v0.1.0-beta" },
];
const best = newestRelease(releases);
if (!best || best.version !== "0.3.0-beta" || best.tag !== "v0.3.0-beta" || best.consoleVersion !== "0.2.0-beta" || best.prerelease !== true) fail("the newest non-draft version release should be picked: " + JSON.stringify(best));
if (newestRelease([]) !== null) fail("no releases should give null");
let threw = false; try { newestRelease({ message: "Not Found" }); } catch { threw = true; }
if (!threw) fail("a non-list answer should be an error");
if (consoleVersionFromNotes("Tested with MindStone Console v0.1.0-beta (the stack journey).") !== "0.1.0-beta") fail("the Console version should be read from the notes");
if (consoleVersionFromNotes("no console here") !== null) fail("notes without a Console version should give null");
const d = updatesSettings(undefined);
if (d.check !== true || d.intervalHours !== 24 || d.repo !== "MindStone-Agent/MindStone-Agent") fail("defaults: " + JSON.stringify(d));
const c = updatesSettings({ updates: { check: false, intervalHours: 0.1, repo: "../../etc" } });
if (c.check !== false || c.intervalHours !== 1 || c.repo !== "MindStone-Agent/MindStone-Agent") fail("bounds and a malformed repo: " + JSON.stringify(c));
if (updatesSettings({ updates: { intervalHours: 1000 } }).intervalHours !== 168) fail("the interval is at most a week");
if (updatesSettings({ updates: { check: "false" } }).check !== false) fail("a string false should be off");
for (const off of [false, null, "off", 0, []]) if (updatesSettings({ updates: off }).check !== false) fail("an updates that is not an object should be off: " + JSON.stringify(off));
if (updatesSettings({ updates: {} }).check !== true) fail("control: an empty updates section is on");
if (updatesSettings({ updates: { repo: "../.." } }).repo !== "MindStone-Agent/MindStone-Agent" || updatesSettings({ updates: { repo: "a/.." } }).repo !== "MindStone-Agent/MindStone-Agent") fail("dot segments are not a repo");
if (updatesSettings({ updates: { repo: "acme/fork.agent" } }).repo !== "acme/fork.agent") fail("control: a dotted repo name is kept");
if (parseVersion("1.0.0-01") !== null) fail("a numeric identifier with a leading zero is not semver");
if (consoleVersionFromNotes("MindStone Console 0.3.0-rc-1.") !== "0.3.0-rc-1") fail("a hyphen in the pre-release should be kept");
const linked = newestRelease([{ tag_name: "v1.0.0", html_url: "https://evil.example/x", body: "" }]);
if (!linked || linked.url !== "") fail("a non-GitHub link should not be passed on: " + JSON.stringify(linked));
' || exit 1

# The releases API stub: one line per request (path and user agent) in its log;
# the answer is the file named by mode.txt.
cat >"${TEMP_RUNTIME}/releases-newer.json" <<'JSON'
[
  { "tag_name": "v9.3.0-beta", "html_url": "https://github.com/MindStone-Agent/MindStone-Agent/releases/tag/v9.3.0-beta", "published_at": "2026-12-20T00:00:00Z", "prerelease": true, "body": "Beta, source-available under BSL 1.1. Tested with MindStone Console 0.2.0-beta." },
  { "tag_name": "v9.9.9", "draft": true, "body": "a draft" }
]
JSON
cat >"${TEMP_RUNTIME}/releases-older.json" <<'JSON'
[ { "tag_name": "v0.1.0-beta", "html_url": "https://example.test/old", "body": "old" } ]
JSON
echo newer > "${TEMP_RUNTIME}/mode.txt"
STUB_PORT="${STUB_PORT}" STUB_DIR="${TEMP_RUNTIME}" node <<'NODE' >>"${TEMP_RUNTIME}/stub.log" 2>&1 &
const { createServer } = require("node:http");
const { readFileSync } = require("node:fs");
createServer((req, res) => {
  if (req.url === "/ready") { res.end("ok"); return; }
  console.log(`request ${req.method} ${req.url} ua=${req.headers["user-agent"]}`);
  const mode = readFileSync(`${process.env.STUB_DIR}/mode.txt`, "utf8").trim();
  if (mode === "fail") { res.writeHead(500); res.end("{}"); return; }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(readFileSync(`${process.env.STUB_DIR}/releases-${mode}.json`));
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");
NODE
stub_pid=$!
for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:${STUB_PORT}/ready" && break; sleep 0.25; done
stub_requests() { grep -c '^request ' "${TEMP_RUNTIME}/stub.log" || true; }

configure() { # configure <check: true|false|string-false> [repo]
  CHECK="$1" REPO="${2:-}" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UPD_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "UPD_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock"}
check = {"true": True, "false": False, "string-false": "false"}[os.environ["CHECK"]]
c["updates"] = {"check": check, "intervalHours": 24}
if os.environ["REPO"]: c["updates"]["repo"] = os.environ["REPO"]
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}
start_gateway() {
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 30); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""; }

ADMIN=(-H "Authorization: Bearer ${UPD_TOKEN}" -H "x-mindstone-admin-token: ${UPD_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
get() { curl -s -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
post() { local body="${2:-}"; [[ -n "${body}" ]] || body='{}'; curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "${body}" "${BASE}$1"; }
expect() { local got="$1" want="$2" label="$3"; [[ "${got}" == "${want}" ]] || { echo "${label}: expected ${want}, got ${got}: $(cat "${BODY}")" >&2; exit 1; }; }
field() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); let v=b; for (const k of process.argv[2].split(".")) v=v?.[k]; console.log(typeof v==="object"&&v!==null?JSON.stringify(v):String(v))' "${BODY}" "$1"; }
want() { local got; got="$(field "$1")"; [[ "${got}" == "$2" ]] || { echo "$3: ${1} is ${got}, expected $2: $(cat "${BODY}")" >&2; exit 1; }; }

# --- 1. Checks on, with the timer's first check two seconds after start, and a configured repo.
# Started without MINDSTONE_INSTALLER (a stack not made by an installer): the installer is unknown (#357).
unset MINDSTONE_INSTALLER MINDSTONE_LOCAL_SOURCE
configure true acme/fork-agent
export MINDSTONE_UPDATES_FIRST_CHECK_MS=2000
start_gateway
# /health and /status report the release this install runs, the root package.json's version (#461), not 0.0.0.
health_version="$(curl -sf "${BASE}/health" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>process.stdout.write(String(JSON.parse(s).version)))')"
[[ "${health_version}" == "${VERSION}" && "${VERSION}" != 0.0.0 ]] || { echo "/health should report version ${VERSION}, not ${health_version}" >&2; exit 1; }
status_version="$(curl -sf -H "Authorization: Bearer ${UPD_TOKEN}" "${BASE}/status" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>process.stdout.write(String(JSON.parse(s).version)))' || true)"
[[ "${status_version}" == "${VERSION}" ]] || { echo "/status should report version ${VERSION}, not ${status_version}" >&2; exit 1; }
expect "$(get /admin/updates)" 200 "updates before any check"
want current.version "${VERSION}" "this install's version"
want checkedAt null "no check yet"
want latest null "no release yet"
want updateAvailable false "no update before a check"
want check.check true "checks are on"
want check.repo acme/fork-agent "the configured repo"
want installer undefined "no installer named: none reported"
want localSource undefined "no local-source flag: not reported (#375)"
# The timer's own check.
for _ in $(seq 1 20); do [[ "$(stub_requests)" -ge 1 ]] && break; sleep 0.5; done
[[ "$(stub_requests)" -ge 1 ]] || { echo "the timer should check on its own" >&2; exit 1; }
grep -q "^request GET /repos/acme/fork-agent/releases?per_page=30 ua=MindStone-Agent/${VERSION}$" "${TEMP_RUNTIME}/stub.log" || { echo "the request should name the repo and this version: $(cat "${TEMP_RUNTIME}/stub.log")" >&2; exit 1; }

# --- 2. Check now: the newest release, its notes and Console version.
expect "$(post /admin/updates/check)" 200 "check now"
want latest.version 9.3.0-beta "the newest non-draft release"
want latest.consoleVersion 0.2.0-beta "the Console version from the notes"
want latest.prerelease true "a beta is a pre-release"
want latest.notes "Beta, source-available under BSL 1.1. Tested with MindStone Console 0.2.0-beta." "the release notes"
want latest.url "https://github.com/MindStone-Agent/MindStone-Agent/releases/tag/v9.3.0-beta" "the release link"
want updateAvailable true "a newer release is an update"
want error null "a good check has no error"
grep -q '"action":"updates_checked".*"latest":"9.3.0-beta"' "${DATA}/admin/audit.jsonl" || { echo "check now should be audited" >&2; exit 1; }

# --- 3. A failed check keeps the last good answer.
echo fail > "${TEMP_RUNTIME}/mode.txt"
expect "$(post /admin/updates/check)" 200 "a failing check"
want error "the releases API answered 500" "the failure is said"
want latest.version 9.3.0-beta "the last good answer is kept"

# --- 4. An older release is no update.
echo older > "${TEMP_RUNTIME}/mode.txt"
expect "$(post /admin/updates/check)" 200 "older release"
want latest.version 0.1.0-beta "the older release is reported"
want updateAvailable false "an older release is no update"
node -e 'const v=require("./package.json").version; require("fs").writeFileSync(process.argv[1], JSON.stringify([{ tag_name: "v"+v, html_url: "https://github.com/x/y", body: "same" }]))' "${TEMP_RUNTIME}/releases-equal.json"
echo equal > "${TEMP_RUNTIME}/mode.txt"
expect "$(post /admin/updates/check)" 200 "equal release"
want latest.version "${VERSION}" "the equal release is reported"
want updateAvailable false "the same version is no update"

# --- 5. Admin only.
code="$(curl -s -o "${BODY}" -w '%{http_code}' -H "Authorization: Bearer ${UPD_TOKEN}" -H "x-mindstone-admin-token: ${UPD_ADMIN_TOKEN}" -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user' "${BASE}/admin/updates")"
expect "${code}" 403 "a regular user"
code="$(curl -s -o "${BODY}" -w '%{http_code}' -H "Authorization: Bearer ${UPD_TOKEN}" -H 'x-mindstone-user-role: admin' "${BASE}/admin/updates")"
expect "${code}" 401 "no admin credential"
stop_gateway

# --- 6. Checks off: nothing is ever requested.
configure false
echo newer > "${TEMP_RUNTIME}/mode.txt"
before="$(stub_requests)"
start_gateway
expect "$(get /admin/updates)" 200 "updates with checks off"
want check.check false "checks are off"
expect "$(post /admin/updates/check)" 409 "check now with checks off"
sleep 4  # past the timer's first check
[[ "$(stub_requests)" == "${before}" ]] || { echo "with checks off nothing should be requested: $(tail -3 "${TEMP_RUNTIME}/stub.log")" >&2; exit 1; }
want_last_audit() { tail -1 "${DATA}/admin/audit.jsonl" | grep -q "$1" || { echo "$2: $(tail -1 "${DATA}/admin/audit.jsonl")" >&2; exit 1; }; }
want_last_audit '"reason":"updates_check_off"' "the refused check should be audited"
stop_gateway

# --- 7. "check": "false" (a string) is off too, and a config that can't be read
# fails closed. The broken case starts on a good config (checks on) and breaks
# the file before the timer's first check, as an edit gone wrong would.
configure string-false
before="$(stub_requests)"
start_gateway
sleep 4  # past the timer's first check
[[ "$(stub_requests)" == "${before}" ]] || { echo "string false: nothing should be requested: $(tail -2 "${TEMP_RUNTIME}/stub.log")" >&2; exit 1; }
stop_gateway
configure true
export MINDSTONE_UPDATES_FIRST_CHECK_MS=6000
before="$(stub_requests)"
start_gateway
CFG="${MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json"
cp "${CFG}" "${CFG}.good"
python3 -c 'import sys; p=sys.argv[1]; t=open(p).read(); open(p,"w").write(t[:-3])' "${CFG}"
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "${CFG}" 2>/dev/null && { echo "the smoke should have broken the config" >&2; exit 1; }
sleep 8  # past the timer's first check
curl -sf "${BASE}/health" >/dev/null || { echo "the gateway should still be running with a broken config" >&2; exit 1; }
[[ "$(stub_requests)" == "${before}" ]] || { echo "a config that can't be read should make no request: $(tail -2 "${TEMP_RUNTIME}/stub.log")" >&2; exit 1; }
stop_gateway
mv "${CFG}.good" "${CFG}"

# --- 8. Apply (#322 part C): an admin's update request for the host updater.
#   - refused without the advanced-settings permission, without a running updater (no status
#     folder, or a stale heartbeat), and for anything but the newer release the check found
#   - recorded as exactly {version, requestedBy, at}, audited; a second one is refused while it
#     waits, and it can be withdrawn
#   - the updater's status is shown, its known fields only; a status of an unknown state is not
#   - an update under way refuses a new one
STATUS="${TEMP_RUNTIME}/update-status"
mkdir -p "${STATUS}"
export MINDSTONE_UPDATE_STATUS_DIR="${STATUS}"
configure true
echo newer > "${TEMP_RUNTIME}/mode.txt"
start_gateway
apply() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$1" "${BASE}/admin/updates/apply"; }
REQ_FILE="${DATA}/admin/update-request.json"
heartbeat() { node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ lastSeen: new Date(Date.now() - Number(process.argv[2]) * 60000).toISOString() }))' "${STATUS}/updater.json" "$1"; }
expect "$(post /admin/updates/check)" 200 "check before apply"
want updateAvailable true "a newer release is there to apply"
want updater.installed false "no heartbeat: no updater"
expect "$(apply '{"version":"9.3.0-beta"}')" 403 "apply without the advanced permission"
expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "grant advanced"
expect "$(apply '{"version":"9.3.0-beta"}')" 409 "apply with no updater"
want error "no host updater is running for this install; run install-stack.sh --with-updater on the host, or update with install-stack.sh" "no updater"
heartbeat 30
expect "$(apply '{"version":"9.3.0-beta"}')" 409 "apply with a stale heartbeat"
heartbeat 1
expect "$(get /admin/updates)" 200 "updates with a fresh heartbeat"
want updater.installed true "a fresh heartbeat is a running updater"
for bad in '{"version":"v9.3.0-beta"}' '{"version":"0.3"}' '{"version":7}' '{}'; do
  expect "$(apply "${bad}")" 400 "apply ${bad}"
done
expect "$(apply '{"version":"0.2.9"}')" 409 "apply a version that isn't the newer release"
[[ ! -f "${REQ_FILE}" ]] || { echo "a refused apply should write no request" >&2; exit 1; }
expect "$(apply '{"version":"9.3.0-beta"}')" 202 "apply"
want updater.pending.version 9.3.0-beta "the request is pending"
node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const k=Object.keys(d).sort().join(","); if (k!=="at,requestedBy,version"||d.version!=="9.3.0-beta"||d.requestedBy!=="smoke-admin") { console.error("the request should be exactly version, requestedBy, at: "+JSON.stringify(d)); process.exit(1); }' "${REQ_FILE}"
[[ "$(stat -f '%Lp' "${REQ_FILE}" 2>/dev/null || stat -c '%a' "${REQ_FILE}")" == 600 ]] || { echo "the request should be mode 600" >&2; exit 1; }
grep -q '"action":"update_requested","version":"9.3.0-beta"' "${DATA}/admin/audit.jsonl" || { echo "apply should be audited" >&2; exit 1; }
expect "$(apply '{"version":"9.3.0-beta"}')" 409 "a second apply while one waits"
code="$(curl -s -o "${BODY}" -w '%{http_code}' -X DELETE "${ADMIN[@]}" "${BASE}/admin/updates/request")"
expect "${code}" 200 "withdraw"
[[ ! -f "${REQ_FILE}" ]] || { echo "withdrawing should remove the request" >&2; exit 1; }
grep -q '"action":"update_request_withdrawn"' "${DATA}/admin/audit.jsonl" || { echo "withdrawing should be audited" >&2; exit 1; }
code="$(curl -s -o "${BODY}" -w '%{http_code}' -X DELETE "${ADMIN[@]}" "${BASE}/admin/updates/request")"
expect "${code}" 404 "withdraw with nothing waiting"
# The updater's status: known fields only, as text.
printf '%s' '{"state":"running","version":"9.3.0-beta","backup":"/x/backups/1","secret":"leak","error":"e"}' > "${STATUS}/status.json"
expect "$(get /admin/updates)" 200 "updates with a status"
want updater.status.state running "the updater's state"
want updater.status.backup /x/backups/1 "the backup's path"
want updater.status.secret undefined "an unknown field is not passed on"
expect "$(apply '{"version":"9.3.0-beta"}')" 409 "apply while an update is under way"
printf '%s' '{"state":"pwned","version":"x"}' > "${STATUS}/status.json"
expect "$(get /admin/updates)" 200 "updates with an unknown state"
want updater.status null "a status of an unknown state is not shown"
# #453: the installer's choice reaches the card. No MINDSTONE_UPDATER (a stack the installer didn't make): null.
want updater.mode null "no MINDSTONE_UPDATER: no mode (#453)"
stop_gateway
export MINDSTONE_UPDATER=off
start_gateway
expect "$(get /admin/updates)" 200 "updates with MINDSTONE_UPDATER=off"
want updater.mode off "the installer's choice, from MINDSTONE_UPDATER (#453)"
# A heartbeat still fresh after --without-updater isn't an updater (#453 review): no button, apply refused.
heartbeat 1
expect "$(get /admin/updates)" 200 "updates, off, with a fresh heartbeat"
want updater.installed false "turned off: not installed, whatever the heartbeat (#453)"
expect "$(apply '{"version":"9.3.0-beta"}')" 409 "apply while turned off"
# Lingering (#453): passed on only when the heartbeat says false. macOS writes no field; true says nothing.
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ lastSeen: new Date().toISOString(), linger: false }))' "${STATUS}/updater.json"
expect "$(get /admin/updates)" 200 "updates with linger false"
want updater.linger false "a Linux user who doesn't linger (#453)"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ lastSeen: new Date().toISOString(), linger: true }))' "${STATUS}/updater.json"
expect "$(get /admin/updates)" 200 "updates with linger true"
want updater.linger undefined "linger true says nothing (#453)"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ lastSeen: new Date().toISOString(), linger: "false" }))' "${STATUS}/updater.json"
expect "$(get /admin/updates)" 200 "updates with a string linger"
want updater.linger undefined "only a real false counts, never a string (#453)"
heartbeat 1
expect "$(get /admin/updates)" 200 "updates with a heartbeat without linger (macOS)"
want updater.linger undefined "no field, no warning (#453)"
# update_finished (#453): once per finished run, with the updater's own fields; a run still going isn't one.
finished_count() { grep -c '"action":"update_finished"' "${DATA}/admin/audit.jsonl" || true; }
before="$(finished_count)"
printf '%s' '{"state":"running","version":"9.3.0-beta","requestedBy":"admin1","startedAt":"2026-12-09T21:59:00Z"}' > "${STATUS}/status.json"
expect "$(get /admin/updates)" 200 "updates while a run is going"
[[ "$(finished_count)" == "${before}" ]] || { echo "a run still going should not be audited as finished" >&2; exit 1; }
printf '%s' '{"state":"succeeded","version":"9.3.0-beta","fromVersion":"9.2.0","requestedBy":"admin1","finishedAt":"2026-12-09T22:00:00Z","backup":"/x/backups/2"}' > "${STATUS}/status.json"
expect "$(get /admin/updates)" 200 "updates after a run finished"
want updater.status.fromVersion 9.2.0 "the version updated from is passed on (#453)"
expect "$(get /admin/updates)" 200 "updates read again"
[[ "$(finished_count)" == "$(( before + 1 ))" ]] || { echo "a finished run should be audited exactly once, not $(( $(finished_count) - before )) times" >&2; exit 1; }
want_last_audit '"userId":"admin1","action":"update_finished","version":"9.3.0-beta","fromVersion":"9.2.0","outcome":"succeeded","backup":"/x/backups/2"' "update_finished carries who asked, both versions, the outcome and the backup (#453)"
printf '%s' '{"state":"refused","version":"9.4.0-beta","requestedBy":"admin1","finishedAt":"2026-12-09T23:00:00Z","error":"a request was refused less than 5 minutes ago"}' > "${STATUS}/status.json"
expect "$(get /admin/updates)" 200 "updates after the next run"
[[ "$(finished_count)" == "$(( before + 2 ))" ]] || { echo "the next finished run should be audited too" >&2; exit 1; }
want_last_audit '"outcome":"refused"' "a refusal is an outcome too (#453)"
stop_gateway
# The once-a-minute check audits a run even when nobody reads the card (shortened here to 1 s).
MINDSTONE_UPDATE_AUDIT_POLL_MS=1000 start_gateway
printf '%s' '{"state":"rolled_back","version":"9.5.0-beta","requestedBy":"admin1","finishedAt":"2026-12-10T01:00:00Z"}' > "${STATUS}/status.json"
for _ in $(seq 1 20); do grep -q '"outcome":"rolled_back"' "${DATA}/admin/audit.jsonl" && break; sleep 0.5; done
grep -q '"action":"update_finished","version":"9.5.0-beta","outcome":"rolled_back"' "${DATA}/admin/audit.jsonl" \
  || { echo "a finished run should be audited with no one reading the card: $(tail -2 "${DATA}/admin/audit.jsonl")" >&2; exit 1; }
stop_gateway
# A machine that can't run it (#453 review): unavailable, and never installed.
export MINDSTONE_UPDATER=unavailable
start_gateway
heartbeat 1
expect "$(get /admin/updates)" 200 "updates with MINDSTONE_UPDATER=unavailable"
want updater.mode unavailable "a machine that can't run it (#453)"
want updater.installed false "unavailable: not installed, whatever the heartbeat (#453)"
stop_gateway
unset MINDSTONE_UPDATE_STATUS_DIR MINDSTONE_UPDATER

# Which installer made the install (#357): install-stack.ps1 writes ps1 to .env, compose passes it in, and the
# Updates view reports it, so the Console shows the PowerShell command; anything else is unknown.
for kind in ps1 sh windows; do
  configure true
  MINDSTONE_INSTALLER="${kind}" start_gateway
  expect "$(get /admin/updates)" 200 "updates with MINDSTONE_INSTALLER=${kind}"
  case "${kind}" in
    ps1|sh) want installer "${kind}" "the installer that made the install" ;;
    *) want installer undefined "an unknown installer name is not reported" ;;
  esac
  stop_gateway
done
# Which half is built from a local checkout (#375): the installers write MINDSTONE_LOCAL_SOURCE (both, msa, console or
# 0), compose passes it in, and the Updates view reports it, so the Console gives each case its own update command.
for flag in both msa console 0 1 true; do
  configure true
  MINDSTONE_INSTALLER=sh MINDSTONE_LOCAL_SOURCE="${flag}" start_gateway
  expect "$(get /admin/updates)" 200 "updates with MINDSTONE_LOCAL_SOURCE=${flag}"
  case "${flag}" in
    both|msa|console) want localSource "${flag}" "which half is built from a local checkout" ;;
    *) want localSource undefined "only both, msa or console is reported" ;;
  esac
  want installer sh "the installer is still reported"
  stop_gateway
done
grep -qF 'MINDSTONE_LOCAL_SOURCE: ${MINDSTONE_LOCAL_SOURCE:-}' deploy/docker/compose.yml || { echo "compose must pass MINDSTONE_LOCAL_SOURCE to the gateway" >&2; exit 1; }
# install-stack.sh's decision is run by smoke-docker-stack.sh; install-stack.ps1's is checked here by its text.
node -e '
const s = require("fs").readFileSync("install-stack.ps1", "utf8");
const block = /\$localSource = .0.\s*if \(\$msaCheckout -and \$consoleCheckout\) \{ \$localSource = .both. \} elseif \(\$msaCheckout\) \{ \$localSource = .msa. \} elseif \(\$consoleCheckout\) \{ \$localSource = .console. \}\s*Write-EnvValue \$S\.EnvFile .MINDSTONE_LOCAL_SOURCE. \$localSource/;
if (!block.test(s)) { console.error("install-stack.ps1 must write MINDSTONE_LOCAL_SOURCE as both, msa, console or 0 from its checkouts"); process.exit(1); }
if (!/\$ComposeEnvPattern = .*\|MINDSTONE_LOCAL_SOURCE\|/.test(s)) { console.error("install-stack.ps1 must keep MINDSTONE_LOCAL_SOURCE from the shell out of its docker compose runs"); process.exit(1); }
' || exit 1
grep -qE '^ +COMPOSE_\* \|.*\| MINDSTONE_LOCAL_SOURCE \|' install-stack.sh || { echo "install-stack.sh must keep MINDSTONE_LOCAL_SOURCE from the shell out of its docker compose runs" >&2; exit 1; }
grep -qF 'MINDSTONE_INSTALLER: ${MINDSTONE_INSTALLER:-}' deploy/docker/compose.yml || { echo "compose must pass MINDSTONE_INSTALLER to the gateway" >&2; exit 1; }
grep -qF "Write-EnvValue \$S.EnvFile 'MINDSTONE_INSTALLER' 'ps1'" install-stack.ps1 || { echo "install-stack.ps1 must write MINDSTONE_INSTALLER=ps1 to .env" >&2; exit 1; }
grep -qF 'env_set "${ENV_FILE}" MINDSTONE_INSTALLER <<<"sh"' install-stack.sh || { echo "install-stack.sh must write MINDSTONE_INSTALLER=sh to .env" >&2; exit 1; }

echo "Update check smoke test passed."
