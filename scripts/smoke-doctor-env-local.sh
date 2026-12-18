#!/usr/bin/env bash
# env.local doctor smoke (#641): `mindstone doctor` reads the runtime's env.local as bash does and names every assignment
# bash wouldn't export, by name only, with the fix; passes when every assignment is exported; says nothing when there is
# no env.local; ignores comments, blank lines and lines that aren't assignments; never takes a line inside a multi-line
# quoted value (a PEM key) for an assignment; names, by line number only, a line that starts with a character bash
# doesn't treat as a space; and reports an env.local that isn't a regular file (a FIFO, a folder) without hanging.
#
# It also checks the rules docs/operations/ISOLATION.md states, against the two loaders as they are: scripts/env.sh
# (bash) and the bare `mindstone` command (packages/mindstone-cli/bin/mindstone.js, which the launchd service runs).
#
# A temp runtime only. The doctor is read four ways: the CLI through scripts/mindstone (env.sh), the bare CLI, the core
# report as JSON, and the gateway's GET /admin/doctor (a gateway on loopback, base+146, started through
# scripts/start-gateway.sh). Every value in env.local holds "envlocal-sentinel-641", and every line inside a quoted
# value holds "SENTINEL641"; no output may hold either. Values are compared by hash, never printed.
#
# Every check prints "PASS <id>: ..." or "FAIL <id>: ...". A doctor run that gives no report prints "CRASH <where>: ...":
# the mutation suite never counts a run with a CRASH line as a kill. SMOKE_KEEP_GOING=1 reports every failing check
# instead of stopping at the first (the mutation suite and a run on a base without the check use it); the run still
# exits non-zero, and its last line says how many checks failed. SMOKE_SKIP_BUILD=1 skips the build.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-doctor-env-local.XXXXXX")"
TEMP="$(cd "${TEMP}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 146))"
# Only the gateway this smoke started (start-gateway.sh execs it, so the pid is the gateway's own). A gateway stuck in
# a blocking read doesn't run its SIGTERM handler, so it gets SIGKILL after 5 s.
stop_gateway() {
  [[ -n "${gateway_pid:-}" ]] || return 0
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do kill -0 "${gateway_pid}" >/dev/null 2>&1 || break; sleep 0.1; done
  kill -9 "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  unset gateway_pid
}
# A run that stops anywhere but at its end or a named FAIL or CRASH (a syntax error, a command failing under set -e)
# says so and fails, even where bash would have exited 0.
completed=0
cleanup() {
  local rc=$?
  stop_gateway
  rm -rf "${TEMP}"
  if [[ "${completed}" != "1" ]]; then echo "CRASH smoke: the smoke stopped before its end (exit ${rc})" >&2; exit $(( rc == 0 ? 1 : rc )); fi
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== env.local doctor smoke =="

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP}/runtime"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export SMOKE_GW_TOKEN="env-local-smoke-service-token-641"
export SMOKE_ADMIN_TOKEN="env-local-smoke-admin-token-641"
unset EXPORTED_ONE MINDSTONE_LOCAL_SMOKE_API_KEY INDENTED_PLAIN exportGLUED TABBED ONLY_NAME NOT_ASSIGNED PRESET641 \
  MINDSTONE_AGENT_GATEWAY_HOST MSA_ALLOW_HOST_PROVIDER_ENV 2>/dev/null || true
ENV_LOCAL="${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"
SENTINEL="envlocal-sentinel-641"
INNER="SENTINEL641"

if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP}/init.log"

failures=0
crashes=0
pass() { echo "PASS $1: $2"; }
fail() {
  echo "FAIL $1: $2" >&2
  failures=$((failures + 1))
  if [[ "${SMOKE_KEEP_GOING:-}" != "1" ]]; then completed=1; exit 1; fi
}
crash() {
  echo "CRASH $1: $2" >&2
  crashes=$((crashes + 1))
  if [[ "${SMOKE_KEEP_GOING:-}" != "1" ]]; then completed=1; exit 1; fi
}
# has ID DESC TEXT NEEDLE / lacks ID DESC TEXT NEEDLE: a fixed-string check on one output.
has() { if grep -qF -- "$4" <<<"$3"; then pass "$1" "$2"; else fail "$1" "$2 (wanted: $4)"; fi; }
lacks() { if grep -qF -- "$4" <<<"$3"; then fail "$1" "$2"; else pass "$1" "$2"; fi; }
# A CLI doctor run that printed no result gave no report: a crash, never a check failing.
reported() { grep -q "^Result: " <<<"$2" || crash "$1" "the doctor printed no result: $(grep -v '^$' <<<"$2" | tail -1 | cut -c1-160)"; }
# with_timeout SECONDS CMD...: the command's exit code, or 142 when it took longer (macOS has no timeout(1)). The
# command gets SIGKILL from a parent: a SIGALRM of its own isn't enough, since the CLI catches SIGALRM and its handler
# never runs while a blocking read holds the event loop.
with_timeout() {
  perl -e '
    my $limit = shift; my $pid = fork; die "fork: $!" unless defined $pid;
    if ($pid == 0) { exec @ARGV or die "exec: $!"; }
    local $SIG{ALRM} = sub { kill "KILL", $pid; waitpid($pid, 0); exit 142; };
    alarm $limit; waitpid($pid, 0); alarm 0;
    exit(($? & 127) ? 128 + ($? & 127) : ($? >> 8));' "$@"
}
# The lines of the env.local checks in a CLI doctor output (the line and its detail).
envlocal_lines() { grep -F -A1 "runtime.envLocal" <<<"$1" || true; }

# A file of every kind of line. Flagged, in order: MINDSTONE_LOCAL_SMOKE_API_KEY (twice, named once), INDENTED_PLAIN
# (leading spaces), exportGLUED (bash reads it as an assignment to exportGLUED, unexported), SINGLE_KEY (a multi-line
# single-quoted value). Not flagged: comments (one with an apostrophe), an indented comment, blank and whitespace-only
# lines, `export` with a space or a tab, lines that aren't assignments by the loader's pattern (`export ONLY_NAME`,
# `: NOT_ASSIGNED=...`), a single-quoted value ending in a backslash (no escapes inside '...'), and every line inside a
# multi-line value: a PEM-like key in double quotes and in single quotes, with a base64 line shaped like NAME== (the
# shape a key's last line often has), and a double-quoted value with an escaped quote before its line break. Every
# line is one bash sources without error.
write_mixed() {
  {
    printf '# env.local for the doctor smoke (#641): don'"'"'t put real keys here\n'
    printf '# COMMENTED_OUT=%s-c\n' "${SENTINEL}"
    printf '   # INDENTED_COMMENT=%s-i\n' "${SENTINEL}"
    printf '\n'
    printf '   \n'
    printf 'export EXPORTED_ONE=%s-a\n' "${SENTINEL}"
    # A backslash inside '...' escapes nothing: read as an escape, the quote would stay open and hide the next line.
    printf "export SQ_BACKSLASH='%s-ends-with-a-backslash\\\\'\n" "${SENTINEL}"
    printf 'MINDSTONE_LOCAL_SMOKE_API_KEY=%s-b\n' "${SENTINEL}"
    # An apostrophe in a comment opens no quote: read as one, it would hide the next lines up to SINGLE_KEY's quote.
    printf "# the next key isn't exported, on purpose\n"
    printf '   INDENTED_PLAIN="%s-d"\n' "${SENTINEL}"
    printf 'exportGLUED=%s-e\n' "${SENTINEL}"
    printf 'export\tTABBED=%s-f\n' "${SENTINEL}"
    printf 'MINDSTONE_LOCAL_SMOKE_API_KEY=%s-g\n' "${SENTINEL}"
    printf 'export ONLY_NAME\n'
    printf ': NOT_ASSIGNED=%s-h\n' "${SENTINEL}"
    printf 'export GH_APP_KEY="-----BEGIN RSA PRIVATE KEY-----\n'
    printf 'MIIEpem%sAbCdEf\n' "${INNER}"
    printf 'PEM%sTAILb3Rpbm==\n' "${INNER}"
    printf -- '-----END RSA PRIVATE KEY-----"\n'
    printf "SINGLE_KEY='-----BEGIN KEY-----\n"
    printf 'PEM%sSINGLEQ==\n' "${INNER}"
    printf -- "-----END KEY-----'\n"
    printf 'export ESCAPED="%s-a\\"\n' "${SENTINEL}"
    printf 'ESC%s=1"\n' "${INNER}"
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
# Lines 1, 2, 3 and 5 start with a character bash doesn't treat as a space (a byte order mark before `export`, a
# no-break space and a form feed after it, a carriage return alone); line 4 is fine. Each value holds the sentinel.
write_bad_spaces() {
  {
    printf '\xef\xbb\xbfexport BOMMED=%s-1\n' "${SENTINEL}"
    printf 'export\xc2\xa0NBSPD=%s-2\n' "${SENTINEL}"
    printf 'export\fFFD=%s-3\n' "${SENTINEL}"
    printf 'export OK_ONE=%s-4\n' "${SENTINEL}"
    printf '\r\n'
  } >"${ENV_LOCAL}"
}
STALE_TITLE="never sees"
FLAGGED_TITLE="[warn] runtime.envLocal: 4 assignments in env.local without \"export\": scripts/env.sh doesn't export them, so a gateway started through it (npm run mindstone, start-gateway.sh, the Docker entrypoint) sees them only if the name is already in its environment"
FLAGGED_FIX="Fix: add \"export \" in front of MINDSTONE_LOCAL_SMOKE_API_KEY, INDENTED_PLAIN, exportGLUED, SINGLE_KEY in ${ENV_LOCAL}"
PASS_LINE="[pass] runtime.envLocal: Every assignment in env.local starts with \"export\""
SPACES_TITLE="[warn] runtime.envLocal.spaces: lines 1, 2, 3, 5 of env.local have a character bash doesn't treat as a space; every scripts/env.sh start fails"
UNREADABLE_TITLE="[warn] runtime.envLocal: env.local can't be read as a file"
NOT_A_FILE="${ENV_LOCAL}: not a regular file"

# --- The CLI through scripts/mindstone (scripts/env.sh) and the bare CLI (bin/mindstone.js) ---
write_mixed
cli_envsh="$(./scripts/mindstone doctor 2>&1 || true)"
cli_bare="$(node packages/mindstone-cli/bin/mindstone.js doctor 2>&1 || true)"
reported cli-envsh "${cli_envsh}"
reported cli-bare "${cli_bare}"
envlocal_lines "${cli_envsh}"
flag_lines="$(envlocal_lines "${cli_envsh}")"
has E1 "unexported lines are flagged as a warning that says what holds (CLI through env.sh)" "${cli_envsh}" "${FLAGGED_TITLE}"
lacks E1 "the warning doesn't say a gateway never sees them (an exported name does)" "${flag_lines}" "${STALE_TITLE}"
has E1 "the flag names each unexported variable once, in order, with the fix (CLI through env.sh)" "${cli_envsh}" "${FLAGGED_FIX}"
has E1 "unexported lines are flagged, with the fix (bare CLI)" "${cli_bare}" "${FLAGGED_FIX}"
lacks E2 "no value from env.local is printed (CLI through env.sh)" "${cli_envsh}" "${SENTINEL}"
lacks E2 "no value from env.local is printed (bare CLI)" "${cli_bare}" "${SENTINEL}"
lacks E10 "no line inside a multi-line quoted value is named (CLI through env.sh)" "${cli_envsh}" "${INNER}"
lacks E10 "no line inside a multi-line quoted value is named (bare CLI)" "${cli_bare}" "${INNER}"
lacks E3 "an exported line isn't named (export and a space)" "${flag_lines}" "EXPORTED_ONE"
lacks E3 "an exported line isn't named (export and a tab)" "${flag_lines}" "TABBED"
lacks E3 "an exported multi-line value isn't named" "${flag_lines}" "GH_APP_KEY"
lacks E4 "a commented-out assignment isn't named" "${flag_lines}" "COMMENTED_OUT"
lacks E4 "an indented comment isn't named" "${flag_lines}" "INDENTED_COMMENT"
lacks E4 "a line that isn't an assignment isn't named" "${flag_lines}" "NOT_ASSIGNED"
lacks E4 "export without a value isn't named" "${flag_lines}" "ONLY_NAME"

write_exported
cli_ok="$(./scripts/mindstone doctor 2>&1 || true)"
reported cli-exported "${cli_ok}"
has E5 "every assignment exported, with comments and blank lines: the line passes" "${cli_ok}" "${PASS_LINE}"
lacks E5 "every assignment exported: no warning" "${cli_ok}" "[warn] runtime.envLocal"
lacks E2 "no value from env.local is printed (passing file)" "${cli_ok}" "${SENTINEL}"

rm -f "${ENV_LOCAL}"
cli_none="$(./scripts/mindstone doctor 2>&1 || true)"
cli_none_bare="$(node packages/mindstone-cli/bin/mindstone.js doctor 2>&1 || true)"
reported cli-none "${cli_none}"
reported cli-none-bare "${cli_none_bare}"
lacks E6 "no env.local: no runtime.envLocal line (CLI through env.sh)" "${cli_none}" "runtime.envLocal"
lacks E6 "no env.local: no runtime.envLocal line (bare CLI)" "${cli_none_bare}" "runtime.envLocal"

# A line bash doesn't split as the loader does: scripts/env.sh fails on it, the doctor names its line number only.
write_bad_spaces
cli_bad_bare="$(node packages/mindstone-cli/bin/mindstone.js doctor 2>&1 || true)"
reported cli-bad-spaces-bare "${cli_bad_bare}"
envlocal_lines "${cli_bad_bare}"
has E12 "a byte order mark, a no-break space, a form feed and a lone carriage return are named by line number" "${cli_bad_bare}" "${SPACES_TITLE}"
bad_lines="$(envlocal_lines "${cli_bad_bare}")"
lacks E12 "the line with a byte order mark isn't named as an unexported variable" "${bad_lines}" "BOMMED"
lacks E12 "the line with a no-break space isn't named as an unexported variable" "${bad_lines}" "NBSPD"
lacks E2 "no value from env.local is printed (bad spaces)" "${cli_bad_bare}" "${SENTINEL}"
envsh_rc=0
cli_bad_envsh="$(./scripts/mindstone doctor 2>&1)" || envsh_rc=$?
if [[ ${envsh_rc} -ne 0 ]] && grep -q "command not found" <<<"${cli_bad_envsh}"; then pass E12 "the same file stops every start through scripts/env.sh (exit ${envsh_rc})"; else fail E12 "the same file stops every start through scripts/env.sh (exit ${envsh_rc})"; fi

# An env.local that isn't a regular file: a folder, and a FIFO with no writer (reading it would block).
rm -f "${ENV_LOCAL}"; mkdir "${ENV_LOCAL}"
cli_dir="$(./scripts/mindstone doctor 2>&1 || true)"
reported cli-folder "${cli_dir}"
has E11 "an env.local that is a folder is reported as not a regular file" "${cli_dir}" "${UNREADABLE_TITLE}"
has E11 "the folder's line says why" "${cli_dir}" "${NOT_A_FILE}"
rmdir "${ENV_LOCAL}"; mkfifo "${ENV_LOCAL}"
fifo_rc=0
cli_fifo="$(with_timeout 20 ./scripts/mindstone doctor 2>&1)" || fifo_rc=$?
if [[ ${fifo_rc} -eq 142 ]]; then
  fail E11 "the doctor returns within 20 s when env.local is a FIFO (it hung)"
else
  pass E11 "the doctor returns within 20 s when env.local is a FIFO"
  reported cli-fifo "${cli_fifo}"
  has E11 "an env.local that is a FIFO is reported as not a regular file" "${cli_fifo}" "${NOT_A_FILE}"
fi
rm -f "${ENV_LOCAL}"

# --- The core report as JSON, and the scanner on CRLF line endings ---
# The check is a file of its own: bash 3.2 reads a here-document inside $(...) for quotes, and an apostrophe breaks it.
cat >"${TEMP}/json-check.mjs" <<'NODE'
import { pathToFileURL } from "node:url";
const core = await import(pathToFileURL(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`).href);
const { LABEL, WANT, SENTINEL, INNER } = process.env;
const say = (ok, id, text) => console.log(`${ok ? "PASS" : "FAIL"} ${id}: ${text}`);
let report;
try { report = core.getMindStoneDoctorReport({ env: process.env }); } catch (error) { console.log(`CRASH json-${LABEL}: ${String(error?.message).slice(0, 160)}`); process.exit(0); }
const text = JSON.stringify(report);
const lines = report.checks.filter((entry) => entry.id === "runtime.envLocal");
if (LABEL === "mixed") {
  say(lines.length === 1 && lines[0].severity === "warn", "E7", `the JSON report carries one runtime.envLocal warning (found ${lines.length}${lines[0] ? `, ${lines[0].severity}` : ""})`);
  say(lines[0]?.detail === WANT, "E7", "the JSON line's detail names the four variables with the fix");
  say(!text.includes(SENTINEL), "E2", "no value from env.local is in the JSON report");
  say(!text.includes(INNER), "E10", "no line inside a multi-line quoted value is in the JSON report");
  // CRLF: bash keeps the \r, so a CRLF file's blank line is the command "\r" and fails; B=2 is unexported.
  const scan = typeof core.scanEnvLocal === "function" ? core.scanEnvLocal("export A=1\r\nB=2\r\n\r\nexport C=3\r\n") : undefined;
  say(JSON.stringify(scan) === JSON.stringify({ unexported: ["B"], badSpaceLines: [3] }), "E8", `CRLF: B is unexported and the blank CRLF line 3 is named (got ${JSON.stringify(scan)})`);
} else {
  say(lines.length === 1 && lines[0].severity === "warn" && lines[0].detail?.startsWith(WANT), "E11", `the JSON report says a FIFO isn't a regular file (got ${lines[0]?.severity ?? "none"})`);
}
console.log(`DONE json-${LABEL}`);
NODE
json_check() {
  local label="$1" want="$2" out rc=0
  out="$(PROJECT_ROOT="${PROJECT_ROOT}" LABEL="${label}" WANT="${want}" SENTINEL="${SENTINEL}" INNER="${INNER}" with_timeout 20 node "${TEMP}/json-check.mjs" 2>&1)" || rc=$?
  printf '%s\n' "${out}"
  if [[ ${rc} -eq 142 ]]; then fail E11 "the JSON doctor returns within 20 s (${label}: it hung)"; return 0; fi
  while IFS= read -r line; do
    case "${line}" in
      "FAIL "*) id="${line#FAIL }"; id="${id%%:*}"; fail "${id}" "${line#*: }" ;;
      "CRASH "*) id="${line#CRASH }"; id="${id%%:*}"; crash "${id}" "${line#*: }" ;;
    esac
  done <<<"${out}"
  grep -q "^DONE json-${label}$" <<<"${out}" || crash "json-${label}" "the JSON check stopped: $(tail -2 <<<"${out}" | tr '\n' ' ' | cut -c1-200)"
}
write_mixed
json_check mixed "${FLAGGED_FIX}"
rm -f "${ENV_LOCAL}"; mkfifo "${ENV_LOCAL}"
json_check fifo "${NOT_A_FILE}"
rm -f "${ENV_LOCAL}"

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
# route_doctor LABEL: GET /admin/doctor into $route, and "severity|detail" of each env.local line into $route_lines.
# Right after /health answers, a request can still be refused while the gateway finishes starting: an answer with no
# report is asked again (up to 5 s), and each one is noted with the gateway's error. A request that times out isn't.
route_doctor() {
  local status curl_rc
  route=""
  for _ in $(seq 1 10); do
    curl_rc=0
    route="$(curl -s --max-time 15 -H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" \
      -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" -w '\n%{http_code}' "http://127.0.0.1:${GATEWAY_PORT}/admin/doctor")" || curl_rc=$?
    [[ ${curl_rc} -eq 28 ]] && { route="timeout"; break; }
    status="${route##*$'\n'}"; route="${route%$'\n'*}"
    grep -q '"report"' <<<"${route}" && break
    echo "note: GET /admin/doctor answered ${status} with no report: $(node -e 'let b = ""; process.stdin.on("data", (d) => (b += d)).on("end", () => { try { console.log(String(JSON.parse(b).error).slice(0, 160)); } catch { console.log("(not JSON)"); } });' <<<"${route}")"
    sleep 0.5
  done
  route_lines="$(node -e '
let body = ""; process.stdin.on("data", (d) => (body += d)).on("end", () => {
  try {
    const checks = JSON.parse(body).report?.checks;
    if (!Array.isArray(checks)) { console.log("NO-REPORT"); return; }
    for (const entry of checks.filter((entry) => entry.id.startsWith("runtime.envLocal"))) console.log(`${entry.id}|${entry.severity}|${entry.detail}`);
  } catch { console.log("NO-REPORT"); }
});' <<<"${route}")"
}
write_exported
./scripts/start-gateway.sh >"${TEMP}/gateway.log" 2>&1 &
gateway_pid=$!
up=0
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
if [[ "${up}" == "1" ]]; then
  write_mixed
  route_doctor mixed
  if [[ "${route}" == "timeout" || "${route_lines}" == "NO-REPORT" ]]; then
    crash route-mixed "GET /admin/doctor gave no report"
  else
    if grep -qxF "runtime.envLocal|warn|${FLAGGED_FIX}" <<<"${route_lines}"; then pass E9 "GET /admin/doctor carries the runtime.envLocal warning with the fix"; else fail E9 "GET /admin/doctor carries the runtime.envLocal warning with the fix (got: $(cut -d'|' -f1,2 <<<"${route_lines}" | tr '\n' ' '))"; fi
    lacks E2 "no value from env.local is in GET /admin/doctor" "${route}" "${SENTINEL}"
    lacks E10 "no line inside a multi-line quoted value is in GET /admin/doctor" "${route}" "${INNER}"
  fi
  write_bad_spaces
  route_doctor spaces
  if [[ "${route}" == "timeout" || "${route_lines}" == "NO-REPORT" ]]; then
    crash route-spaces "GET /admin/doctor gave no report"
  else
    if grep -q "^runtime.envLocal.spaces|warn|" <<<"${route_lines}"; then pass E12 "GET /admin/doctor carries the line-number warning"; else fail E12 "GET /admin/doctor carries the line-number warning"; fi
    lacks E2 "no value from env.local is in GET /admin/doctor (bad spaces)" "${route}" "${SENTINEL}"
  fi
  rm -f "${ENV_LOCAL}"; mkfifo "${ENV_LOCAL}"
  route_doctor fifo
  if [[ "${route}" == "timeout" ]]; then
    fail E11 "GET /admin/doctor answers within 15 s when env.local is a FIFO (it hung)"
  elif [[ "${route_lines}" == "NO-REPORT" ]]; then
    crash route-fifo "GET /admin/doctor gave no report"
  elif grep -qxF "runtime.envLocal|warn|${NOT_A_FILE}. Fix: make it a regular file the gateway's user can read, or remove it" <<<"${route_lines}"; then
    pass E11 "GET /admin/doctor says a FIFO isn't a regular file"
  else
    fail E11 "GET /admin/doctor says a FIFO isn't a regular file (got: $(cut -d'|' -f1,2 <<<"${route_lines}" | tr '\n' ' '))"
  fi
  if curl -sf --max-time 5 "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1; then pass E11 "the gateway still answers after a doctor with a FIFO"; else fail E11 "the gateway still answers after a doctor with a FIFO"; fi
  rm -f "${ENV_LOCAL}"
else
  crash gateway "the gateway did not start: $(tail -3 "${TEMP}/gateway.log" | tr '\n' ' ' | cut -c1-200)"
fi
stop_gateway

# --- The rules the docs state, against the two loaders as they are (values compared by hash) ---
# A preload in the CLI's process records, when it exits, whether each name is set and the sha256 of its value.
cat >"${TEMP}/probe.mjs" <<'MJS'
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
process.on("exit", () => {
  const seen = {};
  for (const name of ["EXPORTED_ONE", "MINDSTONE_LOCAL_SMOKE_API_KEY", "PRESET641", "MINDSTONE_AGENT_GATEWAY_HOST", "OPENAI_API_KEY"]) {
    const value = process.env[name];
    seen[name] = value === undefined ? "absent" : createHash("sha256").update(value).digest("hex");
  }
  writeFileSync(process.env.PROBE_OUT, JSON.stringify(seen));
});
MJS
sha() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
seen() { node -e 'const s = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); console.log(s[process.argv[2]]);' "$1" "$2"; }
probe() { # probe OUT VIA [VAR=VALUE...]: run `mindstone help` through env.sh or the bare CLI with the preload
  local out="$1" via="$2"; shift 2
  if [[ "${via}" == "envsh" ]]; then
    env "$@" PROBE_OUT="${TEMP}/${out}.json" NODE_OPTIONS="--import=${TEMP}/probe.mjs" ./scripts/mindstone help >/dev/null 2>&1 || true
  else
    env "$@" PROBE_OUT="${TEMP}/${out}.json" NODE_OPTIONS="--import=${TEMP}/probe.mjs" node packages/mindstone-cli/bin/mindstone.js help >/dev/null 2>&1 || true
  fi
  [[ -s "${TEMP}/${out}.json" ]] || crash "probe-${out}" "the probe wrote nothing"
}
# The rules file: MINDSTONE_LOCAL_SMOKE_API_KEY twice and unexported; PRESET641 unexported (the terminal sets it in
# some runs); MINDSTONE_AGENT_GATEWAY_HOST, a name the bare CLI gives a default before it reads env.local
# (bin/mindstone.js, setDefault); OPENAI_API_KEY, a hosted key the bare CLI removes from its environment before it
# reads env.local unless MSA_ALLOW_HOST_PROVIDER_ENV=1. Fake values only.
{
  printf 'export EXPORTED_ONE=%s-a\n' "${SENTINEL}"
  printf 'MINDSTONE_LOCAL_SMOKE_API_KEY=%s-b\n' "${SENTINEL}"
  printf 'MINDSTONE_LOCAL_SMOKE_API_KEY=%s-g\n' "${SENTINEL}"
  printf 'PRESET641=%s-preset-local\n' "${SENTINEL}"
  printf 'export MINDSTONE_AGENT_GATEWAY_HOST=%s-host\n' "${SENTINEL}"
  printf 'export OPENAI_API_KEY=%s-openai-local\n' "${SENTINEL}"
} >"${ENV_LOCAL}"
A_LOCAL="$(sha "${SENTINEL}-a")"; B_FIRST="$(sha "${SENTINEL}-b")"; A_ENV="$(sha "${SENTINEL}-from-environment")"
P_LOCAL="$(sha "${SENTINEL}-preset-local")"; H_LOCAL="$(sha "${SENTINEL}-host")"; H_DEFAULT="$(sha "127.0.0.1")"
O_LOCAL="$(sha "${SENTINEL}-openai-local")"; O_ENV="$(sha "${SENTINEL}-openai-from-terminal")"
probe envsh envsh
probe bare bare
probe envsh-set envsh EXPORTED_ONE="${SENTINEL}-from-environment" PRESET641="${SENTINEL}-from-environment"
probe bare-set bare EXPORTED_ONE="${SENTINEL}-from-environment"
probe bare-openai bare OPENAI_API_KEY="${SENTINEL}-openai-from-terminal"
probe bare-openai-allow bare OPENAI_API_KEY="${SENTINEL}-openai-from-terminal" MSA_ALLOW_HOST_PROVIDER_ENV=1
rule() { if [[ "$(seen "${TEMP}/$2.json" "$3")" == "$4" ]]; then pass "$1" "$5"; else fail "$1" "$5"; fi; }
rule D1 envsh MINDSTONE_LOCAL_SMOKE_API_KEY absent "through scripts/env.sh, an unexported line whose name isn't in the environment never reaches the process"
rule D1 envsh EXPORTED_ONE "${A_LOCAL}" "through scripts/env.sh, an exported line reaches the process"
rule D1b envsh-set PRESET641 "${P_LOCAL}" "through scripts/env.sh, an unexported line whose name is already in the environment reaches the process, with env.local's value"
rule D2 bare MINDSTONE_LOCAL_SMOKE_API_KEY "${B_FIRST}" "the bare CLI loads an unexported line (a name set twice keeps its first value)"
rule D2 bare EXPORTED_ONE "${A_LOCAL}" "the bare CLI loads an exported line"
rule D3 bare-set EXPORTED_ONE "${A_ENV}" "under the bare CLI, a value the environment already has wins over env.local"
rule D3 envsh-set EXPORTED_ONE "${A_LOCAL}" "through scripts/env.sh, env.local's value wins over the environment"
rule D4 bare MINDSTONE_AGENT_GATEWAY_HOST "${H_DEFAULT}" "under the bare CLI, env.local can't set a name the CLI gives a default first (MINDSTONE_AGENT_GATEWAY_HOST)"
rule D4 envsh MINDSTONE_AGENT_GATEWAY_HOST "${H_LOCAL}" "through scripts/env.sh, env.local sets MINDSTONE_AGENT_GATEWAY_HOST"
rule D5 bare-openai OPENAI_API_KEY "${O_LOCAL}" "under the bare CLI, env.local's hosted provider key wins over the terminal's (the CLI removes the terminal's first)"
rule D5 bare-openai-allow OPENAI_API_KEY "${O_ENV}" "with MSA_ALLOW_HOST_PROVIDER_ENV=1, the terminal's hosted provider key wins under the bare CLI"
rm -f "${ENV_LOCAL}"

completed=1
if [[ ${failures} -gt 0 || ${crashes} -gt 0 ]]; then
  echo "env.local doctor smoke failed: ${failures} check(s), ${crashes} crash(es)."
  exit 1
fi
echo "env.local doctor smoke passed"
