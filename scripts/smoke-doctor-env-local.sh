#!/usr/bin/env bash
# env.local doctor smoke (#641): `mindstone doctor` names every assignment in the runtime's env.local that doesn't start
# with `export`, by name only, with the fix; passes when every assignment is exported; says nothing when there is no
# env.local; and ignores comments, blank lines and lines that aren't assignments. What counts as an assignment is the
# CLI loader's own pattern (packages/mindstone-cli/bin/mindstone.js, loadEnvLocal).
#
# It also checks the rules docs/operations/ISOLATION.md states, against the two loaders as they are: a gateway started
# through scripts/env.sh sees only exported lines, and env.local's value wins there; the bare `mindstone` command (the
# launchd service runs the same file) sees every assignment, and a value its environment already has wins.
#
# A temp runtime only. The doctor is read four ways: the CLI through scripts/mindstone (env.sh), the bare CLI
# (bin/mindstone.js), the core report as JSON, and the gateway's GET /admin/doctor (a gateway on loopback, base+146,
# started through scripts/start-gateway.sh). Every value in env.local holds "envlocal-sentinel-641"; no output may.
# Values are compared by hash, never printed.
#
# Every check prints "PASS <id>: ..." or "FAIL <id>: ...". SMOKE_KEEP_GOING=1 reports every failing check instead of
# stopping at the first (the mutation suite and a run on a base without the check use it); the run still exits non-zero.
# SMOKE_SKIP_BUILD=1 skips the build.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-doctor-env-local.XXXXXX")"
TEMP="$(cd "${TEMP}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 146))"
cleanup() {
  # Only the gateway this smoke started (start-gateway.sh execs it, so the pid is the gateway's own).
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP}"
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== env.local doctor smoke =="

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP}/runtime"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export SMOKE_GW_TOKEN="env-local-smoke-service-token-641"
export SMOKE_ADMIN_TOKEN="env-local-smoke-admin-token-641"
unset EXPORTED_ONE MINDSTONE_LOCAL_SMOKE_API_KEY INDENTED_PLAIN exportGLUED TABBED ONLY_NAME NOT_ASSIGNED 2>/dev/null || true
ENV_LOCAL="${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"
SENTINEL="envlocal-sentinel-641"

if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP}/init.log"

failures=0
pass() { echo "PASS $1: $2"; }
fail() {
  echo "FAIL $1: $2" >&2
  failures=$((failures + 1))
  if [[ "${SMOKE_KEEP_GOING:-}" != "1" ]]; then exit 1; fi
}
# has ID DESC TEXT NEEDLE / lacks ID DESC TEXT NEEDLE: a fixed-string check on one output.
has() { if grep -qF -- "$4" <<<"$3"; then pass "$1" "$2"; else fail "$1" "$2 (wanted: $4)"; fi; }
lacks() { if grep -qF -- "$4" <<<"$3"; then fail "$1" "$2"; else pass "$1" "$2"; fi; }

# A file of every kind of line. Flagged, in order: MINDSTONE_LOCAL_SMOKE_API_KEY (twice, named once), INDENTED_PLAIN
# (leading spaces), exportGLUED (bash reads it as an assignment to exportGLUED, unexported). Not flagged: comments, an
# indented comment, blank and whitespace-only lines, `export` with a space or a tab, and lines that aren't assignments
# by the loader's pattern (`export ONLY_NAME`, `: NOT_ASSIGNED=...`). Every line is one bash sources without error.
write_mixed() {
  {
    printf '# env.local for the doctor smoke (#641)\n'
    printf '# COMMENTED_OUT=%s-c\n' "${SENTINEL}"
    printf '   # INDENTED_COMMENT=%s-i\n' "${SENTINEL}"
    printf '\n'
    printf '   \n'
    printf 'export EXPORTED_ONE=%s-a\n' "${SENTINEL}"
    printf 'MINDSTONE_LOCAL_SMOKE_API_KEY=%s-b\n' "${SENTINEL}"
    printf '   INDENTED_PLAIN="%s-d"\n' "${SENTINEL}"
    printf 'exportGLUED=%s-e\n' "${SENTINEL}"
    printf 'export\tTABBED=%s-f\n' "${SENTINEL}"
    printf 'MINDSTONE_LOCAL_SMOKE_API_KEY=%s-g\n' "${SENTINEL}"
    printf 'export ONLY_NAME\n'
    printf ': NOT_ASSIGNED=%s-h\n' "${SENTINEL}"
  } >"${ENV_LOCAL}"
}
# Every assignment exported, with comments and blank lines around them.
write_exported() {
  {
    printf '# all exported\n'
    printf '\n'
    printf 'export EXPORTED_ONE=%s-a\n' "${SENTINEL}"
    printf '  export MINDSTONE_LOCAL_SMOKE_API_KEY=%s-b\n' "${SENTINEL}"
    printf '# PLAIN_IN_A_COMMENT=%s-x\n' "${SENTINEL}"
    printf 'export\tTABBED=%s-f\n' "${SENTINEL}"
  } >"${ENV_LOCAL}"
}
FLAGGED_FIX="Fix: add \"export \" in front of MINDSTONE_LOCAL_SMOKE_API_KEY, INDENTED_PLAIN, exportGLUED in ${ENV_LOCAL}"
FLAGGED_TITLE="[warn] runtime.envLocal: 3 assignments in env.local without \"export\": a gateway started through scripts/env.sh (npm run mindstone, start-gateway.sh, the Docker entrypoint) never sees them"
PASS_LINE="[pass] runtime.envLocal: Every assignment in env.local starts with \"export\""

# --- The CLI through scripts/mindstone (scripts/env.sh) and the bare CLI (bin/mindstone.js) ---
write_mixed
cli_envsh="$(./scripts/mindstone doctor 2>&1 || true)"
cli_bare="$(node packages/mindstone-cli/bin/mindstone.js doctor 2>&1 || true)"
grep -F "runtime.envLocal" -A1 <<<"${cli_envsh}" || true
has E1 "an unexported line is flagged as a warning (CLI through env.sh)" "${cli_envsh}" "${FLAGGED_TITLE}"
has E1 "the flag names each unexported variable once, in order, with the fix (CLI through env.sh)" "${cli_envsh}" "${FLAGGED_FIX}"
has E1 "an unexported line is flagged, with the fix (bare CLI)" "${cli_bare}" "${FLAGGED_FIX}"
lacks E2 "no value from env.local is printed (CLI through env.sh)" "${cli_envsh}" "${SENTINEL}"
lacks E2 "no value from env.local is printed (bare CLI)" "${cli_bare}" "${SENTINEL}"
lacks E3 "an exported line isn't named (export and a space)" "$(grep -F 'runtime.envLocal' -A1 <<<"${cli_envsh}")" "EXPORTED_ONE"
lacks E3 "an exported line isn't named (export and a tab)" "$(grep -F 'runtime.envLocal' -A1 <<<"${cli_envsh}")" "TABBED"
lacks E4 "a commented-out assignment isn't named" "$(grep -F 'runtime.envLocal' -A1 <<<"${cli_envsh}")" "COMMENTED_OUT"
lacks E4 "an indented comment isn't named" "$(grep -F 'runtime.envLocal' -A1 <<<"${cli_envsh}")" "INDENTED_COMMENT"
lacks E4 "a line that isn't an assignment isn't named" "$(grep -F 'runtime.envLocal' -A1 <<<"${cli_envsh}")" "NOT_ASSIGNED"
lacks E4 "export without a value isn't named" "$(grep -F 'runtime.envLocal' -A1 <<<"${cli_envsh}")" "ONLY_NAME"

write_exported
cli_ok="$(./scripts/mindstone doctor 2>&1 || true)"
has E5 "every assignment exported, with comments and blank lines: the line passes" "${cli_ok}" "${PASS_LINE}"
lacks E5 "every assignment exported: no warning" "${cli_ok}" "[warn] runtime.envLocal"
lacks E2 "no value from env.local is printed (passing file)" "${cli_ok}" "${SENTINEL}"

rm -f "${ENV_LOCAL}"
cli_none="$(./scripts/mindstone doctor 2>&1 || true)"
cli_none_bare="$(node packages/mindstone-cli/bin/mindstone.js doctor 2>&1 || true)"
has E6 "the doctor still runs with no env.local" "${cli_none}" "runtime.dir"
lacks E6 "no env.local: no runtime.envLocal line (CLI through env.sh)" "${cli_none}" "runtime.envLocal"
lacks E6 "no env.local: no runtime.envLocal line (bare CLI)" "${cli_none_bare}" "runtime.envLocal"

# --- The core report as JSON, and the parser on CRLF line endings ---
write_mixed
json_out="$(SENTINEL="${SENTINEL}" ENV_LOCAL="${ENV_LOCAL}" node --input-type=module 2>&1 <<'NODE' || true
import * as core from "./packages/mindstone-core/dist/index.js";
const say = (ok, id, text) => console.log(`${ok ? "PASS" : "FAIL"} ${id}: ${text}`);
const report = core.getMindStoneDoctorReport({ env: process.env });
const text = JSON.stringify(report);
const lines = report.checks.filter((entry) => entry.id === "runtime.envLocal");
say(lines.length === 1 && lines[0].severity === "warn", "E7", `the JSON report carries one runtime.envLocal warning (found ${lines.length}${lines[0] ? `, ${lines[0].severity}` : ""})`);
say(lines[0]?.detail === `Fix: add "export " in front of MINDSTONE_LOCAL_SMOKE_API_KEY, INDENTED_PLAIN, exportGLUED in ${process.env.ENV_LOCAL}`, "E7", "the JSON line's detail names the three variables with the fix");
say(!text.includes(process.env.SENTINEL), "E2", "no value from env.local is in the JSON report");
const parse = typeof core.unexportedEnvLocalNames === "function" ? core.unexportedEnvLocalNames : undefined;
const crlf = "# c\r\n\r\nexport A=1\r\nB=2\r\n  C=3\r\nexport\tD=4\r\n";
const got = parse ? parse(crlf) : undefined;
say(JSON.stringify(got) === JSON.stringify(["B", "C"]), "E8", `CRLF line endings: only B and C are unexported (got ${JSON.stringify(got)})`);
NODE
)"
printf '%s\n' "${json_out}"
while IFS= read -r line; do
  case "${line}" in
    "PASS "*) ;;
    "FAIL "*) id="${line#FAIL }"; id="${id%%:*}"; fail "${id}" "${line#*: }" ;;
  esac
done <<<"${json_out}"
grep -qE '^(PASS|FAIL) E8:' <<<"${json_out}" || fail E7 "the JSON check didn't run: $(tail -2 <<<"${json_out}" | tr '\n' ' ' | cut -c1-200)"

# --- The gateway's GET /admin/doctor (started through scripts/start-gateway.sh, so through scripts/env.sh) ---
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
./scripts/start-gateway.sh >"${TEMP}/gateway.log" 2>&1 &
gateway_pid=$!
up=0
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
if [[ "${up}" == "1" ]]; then
  # Right after /health answers, a request can still be refused while the gateway finishes starting; an answer with
  # no report is asked again (up to 5 s), and each one is noted with the gateway's error, so it stays visible.
  for _ in $(seq 1 10); do
    route="$(curl -s --max-time 30 -H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" \
      -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" -w '\n%{http_code}' "http://127.0.0.1:${GATEWAY_PORT}/admin/doctor" || true)"
    status="${route##*$'\n'}"; route="${route%$'\n'*}"
    grep -q '"report"' <<<"${route}" && break
    echo "note: GET /admin/doctor answered ${status} with no report: $(node -e 'let b = ""; process.stdin.on("data", (d) => (b += d)).on("end", () => { try { console.log(String(JSON.parse(b).error).slice(0, 160)); } catch { console.log("(not JSON)"); } });' <<<"${route}")"
    sleep 0.5
  done
  route_line="$(ENV_LOCAL="${ENV_LOCAL}" node -e '
let body = ""; process.stdin.on("data", (d) => (body += d)).on("end", () => {
  try {
    const checks = JSON.parse(body).report?.checks ?? [];
    const line = checks.find((entry) => entry.id === "runtime.envLocal");
    const parsed = JSON.parse(body);
    console.log(line ? `${line.severity}|${line.detail}` : `none among ${checks.length} checks (keys ${Object.keys(parsed).join(",")}, error ${String(parsed.error ?? "-").slice(0, 80)})`);
  } catch { console.log("unparsable"); }
});' <<<"${route}")"
  if [[ "${route_line}" == "warn|${FLAGGED_FIX}" ]]; then pass E9 "GET /admin/doctor carries the runtime.envLocal warning with the fix"; else fail E9 "GET /admin/doctor carries the runtime.envLocal warning with the fix (got: ${route_line%%|*})"; fi
  lacks E2 "no value from env.local is in GET /admin/doctor" "${route}" "${SENTINEL}"
else
  fail E9 "the gateway did not start: $(tail -3 "${TEMP}/gateway.log" | tr '\n' ' ' | cut -c1-200)"
fi
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid

# --- The rules the docs state, against the two loaders as they are (values compared by hash) ---
# A preload in the CLI's process records, when it exits, whether each name is set and the sha256 of its value.
cat >"${TEMP}/probe.mjs" <<'MJS'
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
process.on("exit", () => {
  const seen = {};
  for (const name of ["EXPORTED_ONE", "MINDSTONE_LOCAL_SMOKE_API_KEY"]) {
    const value = process.env[name];
    seen[name] = value === undefined ? "absent" : createHash("sha256").update(value).digest("hex");
  }
  writeFileSync(process.env.PROBE_OUT, JSON.stringify(seen));
});
MJS
sha() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
seen() { node -e 'const s = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); console.log(s[process.argv[2]]);' "$1" "$2"; }
write_mixed
# MINDSTONE_LOCAL_SMOKE_API_KEY is set twice (-b, then -g): the bare CLI keeps the first, since a value already set wins.
A_LOCAL="$(sha "${SENTINEL}-a")"; B_FIRST="$(sha "${SENTINEL}-b")"; A_ENV="$(sha "${SENTINEL}-from-environment")"
PROBE_OUT="${TEMP}/envsh.json" NODE_OPTIONS="--import=${TEMP}/probe.mjs" ./scripts/mindstone help >/dev/null 2>&1 || true
PROBE_OUT="${TEMP}/bare.json" NODE_OPTIONS="--import=${TEMP}/probe.mjs" node packages/mindstone-cli/bin/mindstone.js help >/dev/null 2>&1 || true
PROBE_OUT="${TEMP}/envsh-set.json" EXPORTED_ONE="${SENTINEL}-from-environment" NODE_OPTIONS="--import=${TEMP}/probe.mjs" ./scripts/mindstone help >/dev/null 2>&1 || true
PROBE_OUT="${TEMP}/bare-set.json" EXPORTED_ONE="${SENTINEL}-from-environment" NODE_OPTIONS="--import=${TEMP}/probe.mjs" node packages/mindstone-cli/bin/mindstone.js help >/dev/null 2>&1 || true
[[ "$(seen "${TEMP}/envsh.json" MINDSTONE_LOCAL_SMOKE_API_KEY)" == "absent" ]] && pass D1 "through scripts/env.sh, an unexported line never reaches the process" || fail D1 "through scripts/env.sh, an unexported line never reaches the process"
[[ "$(seen "${TEMP}/envsh.json" EXPORTED_ONE)" == "${A_LOCAL}" ]] && pass D1 "through scripts/env.sh, an exported line reaches the process" || fail D1 "through scripts/env.sh, an exported line reaches the process"
[[ "$(seen "${TEMP}/bare.json" MINDSTONE_LOCAL_SMOKE_API_KEY)" == "${B_FIRST}" ]] && pass D2 "the bare CLI loads an unexported line (a name set twice keeps its first value)" || fail D2 "the bare CLI loads an unexported line (a name set twice keeps its first value)"
[[ "$(seen "${TEMP}/bare.json" EXPORTED_ONE)" == "${A_LOCAL}" ]] && pass D2 "the bare CLI loads an exported line" || fail D2 "the bare CLI loads an exported line"
[[ "$(seen "${TEMP}/bare-set.json" EXPORTED_ONE)" == "${A_ENV}" ]] && pass D3 "under the bare CLI, a value the environment already has wins over env.local" || fail D3 "under the bare CLI, a value the environment already has wins over env.local"
[[ "$(seen "${TEMP}/envsh-set.json" EXPORTED_ONE)" == "${A_LOCAL}" ]] && pass D3 "through scripts/env.sh, env.local's value wins over the environment" || fail D3 "through scripts/env.sh, env.local's value wins over the environment"

if [[ ${failures} -gt 0 ]]; then
  echo "env.local doctor smoke failed: ${failures} check(s)."
  exit 1
fi
echo "env.local doctor smoke passed"
