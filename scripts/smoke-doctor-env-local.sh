#!/usr/bin/env bash
# env.local doctor smoke (#641). `mindstone doctor` reports on the runtime's env.local by LINE NUMBER ONLY: no name,
# no value and no part of any line from the file ever reaches its output. It reports each line that looks like an
# assignment without `export`; a line that starts with a character bash doesn't treat as a space; the first line it
# can't read (here-documents, $(...), backticks, ${...}, $'...', a backslash continuation, arrays, set -a, two
# commands on a line, ...), with nothing past it checked; a quote never closed; a file that isn't a regular file, can't
# be read or is over 1 MiB. It passes when every assignment is exported and says nothing when there is no env.local.
#
# Every name in the fixtures holds "N641", every value "VAL641", and every line inside a value (a PEM key's body, a
# here-document, ...) a distinct "IN641..." sentinel, most shaped like NAME== (a base64 key's last line). The whole
# output of every doctor run is searched for all three (the CLI through scripts/env.sh, the bare CLI, the whole JSON
# report, and the whole body of GET /admin/doctor from a gateway on loopback, base+146): none may appear. The temp
# path is taken out first; it is ours, and a random name could hold those letters.
#
# It also checks the rules docs/operations/ISOLATION.md states against the two loaders (scripts/env.sh and the bare
# `mindstone` command, packages/mindstone-cli/bin/mindstone.js, which the launchd service runs), values compared by
# hash, and that the docs list every hosted key scripts/env.sh unsets.
#
# Every check prints "PASS <id>: ..." or "FAIL <id>: ...". A doctor run that gives no report, or a smoke that stops
# early, prints "CRASH <where>: ...": the mutation suite never counts a run with a CRASH line as a kill.
# SMOKE_KEEP_GOING=1 reports every failing check instead of stopping at the first; the run still exits non-zero, and its
# last line says how many checks failed. SMOKE_SKIP_BUILD=1 skips the build.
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
  chmod -R u+rwx "${TEMP}" 2>/dev/null || true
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
unset MINDSTONE_AGENT_GATEWAY_HOST MSA_ALLOW_HOST_PROVIDER_ENV PRESET_N641 EXPORTED_N641 2>/dev/null || true
ENV_LOCAL="${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"
FIX="${TEMP}/fixtures"
mkdir -p "${FIX}"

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

# --- Fixtures (fake values only) ---
# The mixed file: syntax the doctor reads. Lines 8, 10, 11, 13 and 20 are assignments bash doesn't export. Not
# reported: comments (one with an apostrophe), blank and whitespace-only lines, `export` with a space or a tab, a
# single-quoted value ending in a backslash, LATER_N641 (exported by a later `export`), every line inside the
# multi-line values (a PEM-like key in double quotes and in single quotes, each with a NAME== line, and a double-quoted
# value with an escaped quote before its line break).
{
  printf '# env.local for the doctor smoke (#641): don'"'"'t put real keys here\n'
  printf '# COMMENTED_N641=VAL641-c\n'
  printf '   # INDENTED_COMMENT_N641=VAL641-i\n'
  printf '\n'
  printf '   \n'
  printf 'export EXPORTED_N641=VAL641-a\n'
  printf "export SQBACKSLASH_N641='VAL641-ends-with-a-backslash\\\\'\n"
  printf 'LOCALKEY_N641=VAL641-b\n'
  printf "# the next key isn't exported, on purpose\n"
  printf '   INDENTED_N641="VAL641-d"\n'
  printf 'exportGLUED_N641=VAL641-e\n'
  printf 'export\tTABBED_N641=VAL641-f\n'
  printf 'LOCALKEY_N641=VAL641-g\n'
  printf 'LATER_N641=VAL641-l\n'
  printf 'export LATER_N641 ONLY_N641\n'
  printf 'export GHKEY_N641="-----BEGIN RSA PRIVATE KEY-----\n'
  printf 'IN641PEMDQTAILb3Rpbm==\n'
  printf 'MIIEpemIN641PEMDQBODYAbCdEf\n'
  printf -- '-----END RSA PRIVATE KEY-----"\n'
  printf "SINGLE_N641='-----BEGIN KEY-----\n"
  printf 'IN641PEMSQTAILQ==\n'
  printf -- "-----END KEY-----'\n"
  printf 'export ESCAPED_N641="VAL641-esc\\"\n'
  printf 'IN641ESC=1"\n'
} >"${FIX}/mixed"
{
  printf '# all exported\n\n'
  printf 'export EXPORTED_N641=VAL641-a\n'
  printf '  export LOCALKEY_N641=VAL641-b\n'
  printf '# PLAIN_IN_A_COMMENT_N641=VAL641-x\n'
  printf 'export\tTABBED_N641=VAL641-f\n'
} >"${FIX}/exported"
# Lines 1, 2, 3 and 5 start with a character bash doesn't treat as a space (a byte order mark before `export`, a
# no-break space and a form feed after it, a carriage return alone); line 4 is fine.
{
  printf '\xef\xbb\xbfexport BOMMED_N641=VAL641-1\n'
  printf 'export\xc2\xa0NBSPD_N641=VAL641-2\n'
  printf 'export\fFFD_N641=VAL641-3\n'
  printf 'export OK_N641=VAL641-4\n'
  printf '\r\n'
} >"${FIX}/spaces"
# Fail closed: line 1 is an unexported assignment (reported), line 2 opens syntax the doctor doesn't read, and a line
# inside it holds that case's own sentinel; POST_N641 after it isn't reported.
fixture() { local name="$1"; shift; { printf 'PRE_N641=VAL641-pre\n'; printf "$@"; printf 'POST_N641=VAL641-post\n'; } >"${FIX}/closed-${name}"; }
fixture dollarq      "export DQ_N641=\$'VAL641\\\\'\nIN641DOLLARQ==\n'\n"
fixture contin       'export CONT_N641=VAL641\\\nIN641CONTIN==\n'
fixture heredocsubst 'export HS_N641=$(cat <<EOF\nIN641HEREDOCSUBST==\nEOF\n)\n'
fixture readheredoc  "read -r -d \"\" RH_N641 <<'EOF' || true\nIN641READHEREDOC==\nEOF\nexport RH_N641\n"
fixture nesteddq     'export ND_N641="$(printf %%s "\nIN641NESTEDDQ==\n")"\n'
fixture paramsq      "export PS_N641=\"\${X:-'}\"\nIN641PARAMSQ==\n'}\"\n"
fixture array        'ARR_N641=(\nIN641ARRAY==\n)\n'
fixture backtick     'export BT_N641=`printf "%%s" "\nIN641BACKTICK==\n"`\n'
CLOSED_CASES="dollarq contin heredocsubst readheredoc nesteddq paramsq array backtick"
# A quote never closed: bash fails at line 2 ("unexpected EOF"); nothing after it is a command.
{ printf 'PRE_N641=VAL641-pre\n'; printf 'export UC_N641="VAL641\n'; printf 'IN641UNCLOSED==\n'; printf 'POST_N641=VAL641-post\n'; } >"${FIX}/unclosed"
# Correct files the doctor mustn't call wrong: `export` later on the same line, and `set -a`. Both export every name.
printf 'A_N641=VAL641-1\nexport A_N641\nB_N641=VAL641-2; export B_N641\n' >"${FIX}/exportlater"
printf 'set -a\nA_N641=VAL641-1\nB_N641=VAL641-2\n' >"${FIX}/seta"
# More correct files: `declare -x` and `typeset -x` export; an `export` past the line the doctor stops at; a name
# scripts/env.sh exports itself before it reads env.local (its default value, so the doctor's other checks don't change).
printf 'FAKEA_N641=VAL641-1\ndeclare -x FAKEA_N641\n' >"${FIX}/declarex"
printf 'FAKED_N641=VAL641-1\ntypeset -x FAKED_N641\n' >"${FIX}/typesetx"
printf 'FAKEB_N641=VAL641-1\nFAKEX_N641=$(true)\nexport FAKEB_N641\n' >"${FIX}/paststop"
printf 'PI_SKIP_VERSION_CHECK=1\n' >"${FIX}/envshname"
# A value that spans lines (the bare CLI and the launchd service read only its first line), and a CRLF file.
printf 'export PEM_N641="-----BEGIN KEY-----\nIN641MULTILINE==\n-----END KEY-----"\n' >"${FIX}/multiline"
printf 'export A_N641=VAL641-1\r\nB_N641=VAL641-2\r\n' >"${FIX}/crlf"
# Over the 1 MiB cap: comment lines, 1 MiB and a byte.
python3 -c 'import sys; data = ("# VAL641 filler line for the size cap\n" * 30000).encode()[:1048577]; data += b"#" * (1048577 - len(data)); open(sys.argv[1], "wb").write(data)' "${FIX}/large"

# --- Expected env.local lines (severity|id|title), one per check, sorted ---
L_ONE='warn|runtime.envLocal|env.local line 1 looks like an assignment without export; add export at the start of that line'
L_PASS='pass|runtime.envLocal|Every assignment in env.local starts with "export"'
L_MULTI_OF="the launchd service and the bare mindstone command read only"
E_MIXED="warn|runtime.envLocal|lines 8, 10, 11, 13 and 20 of env.local look like assignments without export; add export at the start of each
warn|runtime.envLocal.multiline|lines 16, 20 and 23 of env.local start values that span lines; ${L_MULTI_OF} their first line"
E_MULTILINE="${L_PASS:-pass|runtime.envLocal|Every assignment in env.local starts with \"export\"}
warn|runtime.envLocal.multiline|env.local line 1 starts a value that spans lines; ${L_MULTI_OF} its first line"
E_CRLF="warn|runtime.envLocal|env.local line 2 looks like an assignment without export; add export at the start of that line
warn|runtime.envLocal.crlf|env.local has Windows (CRLF) line endings; under scripts/env.sh every value ends in a carriage return"
E_PASTSTOP="warn|runtime.envLocal.unchecked|env.local line 2 onward not checked: the doctor doesn't read the shell syntax there; check by hand that each assignment from line 2 on starts with export"
E_SPACES="${L_PASS}
warn|runtime.envLocal.spaces|lines 1, 2, 3 and 5 of env.local have a character bash doesn't treat as a space; every scripts/env.sh start fails"
# Line 1 isn't claimed: past the stop at line 2, a later line could export it.
E_CLOSED="${E_PASTSTOP}"
E_UNCLOSED="${L_ONE}
warn|runtime.envLocal.unclosed|env.local line 2 opens a quote that is never closed; bash stops there, so every scripts/env.sh start fails"
E_EXPORTLATER="warn|runtime.envLocal.unchecked|env.local line 3 onward not checked: the doctor doesn't read the shell syntax there; check by hand that each assignment from line 3 on starts with export"
E_SETA="warn|runtime.envLocal.unchecked|env.local line 1 onward not checked: the doctor doesn't read the shell syntax there; check by hand that each assignment from line 1 on starts with export"
E_NOTFILE="warn|runtime.envLocal|env.local can't be read as a file"
E_LARGE="warn|runtime.envLocal|env.local is over 1 MiB, so the doctor doesn't read it"

# The env.local lines of a doctor output, as severity|id|title, sorted: from the CLI's printed lines, or from a JSON
# report (a file holding the report, or GET /admin/doctor's body with the report inside).
cli_lines() { sed $'s/\x1b\\[[0-9;]*m//g' <<<"$1" | LC_ALL=C sed -nE 's/^[^[]*\[([a-z]+)\] (runtime\.envLocal[A-Za-z.]*): (.*)$/\1|\2|\3/p' | LC_ALL=C sort; }
json_lines() {
  node -e '
const body = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const checks = (body.report ?? body).checks;
if (!Array.isArray(checks)) { console.log("NO-REPORT"); process.exit(0); }
console.log(checks.filter((c) => String(c.id).startsWith("runtime.envLocal")).map((c) => `${c.severity}|${c.id}|${c.title}`).sort().join("\n"));' "$1" 2>/dev/null || echo "NO-REPORT"
}
# same ID DESC ACTUAL EXPECTED
same() {
  local want=""
  [[ -z "$4" ]] || want="$(LC_ALL=C sort <<<"$4")"
  if [[ "$3" == "${want}" ]]; then pass "$1" "$2"; else fail "$1" "$2 (got: $(tr '\n' '/' <<<"$3" | cut -c1-240))"; fi
}
# clean ID WHERE TEXT: nothing from env.local in a whole output (names hold N641, values VAL641, inner lines IN641).
# The temp path is taken out with sed, not ${var//...}: bash 3.2 takes minutes over a large output (a mutant that puts
# the 1 MiB fixture into the route's answer).
clean() {
  local found
  found="$(printf '%s' "$3" | LC_ALL=C sed "s|${TEMP}|<temp>|g" | LC_ALL=C grep -oE '[A-Za-z0-9_]*(N641|VAL641|IN641)[A-Za-z0-9_=-]*' | head -1 || true)"
  if [[ -z "${found}" ]]; then pass "$1" "nothing from env.local in $2"; else fail "$1" "nothing from env.local in $2 (found a fixture token of ${#found} characters)"; fi
}
# The template check (T1) and the other-checks check (T2), the main net (clean() is the second): every
# runtime.envLocal* check, title AND detail, must match one fixed template, in which only digits, our own path, an
# error code (E[A-Z0-9]+) and a byte count may vary; in JSON its keys must be exactly id, severity, title and detail.
# Every other check must equal the same path's run with no env.local. It prints counts and check ids only, never a
# title or a detail. Usage: node templates.mjs cli|json FILE ENV_LOCAL_PATH save|compare BASELINE_FILE
cat >"${TEMP}/templates.mjs" <<'NODE'
import { readFileSync, writeFileSync } from "node:fs";
const [mode, file, envLocalPath, action, baselineFile] = process.argv.slice(2);
const text = readFileSync(file, "utf8");
let checks;
if (mode === "cli") {
  checks = [];
  for (const line of text.replace(/\x1b\[[0-9;]*m/g, "").split("\n")) {
    const head = line.match(/^(?:\S+ )?\[(pass|warn|fail|info)\] (.+?): (.*)$/);
    if (head) checks.push({ severity: head[1], id: head[2], title: head[3] });
    else if (line.startsWith("    ") && checks.length) {
      const last = checks[checks.length - 1];
      last.detail = last.detail === undefined ? line.slice(4) : `${last.detail}\n${line.slice(4)}`;
    }
  }
} else {
  const body = JSON.parse(text);
  checks = (body.report ?? body).checks;
}
const P = envLocalPath.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const N = "(?:\\d+(?:, \\d+)* and \\d+|\\d+)";
const ENVSH_DETAIL = `${P}: through scripts/env\\.sh \\(npm run mindstone, start-gateway\\.sh, the Docker entrypoint\\) a gateway gets such a variable only if its name is already exported, and never a hosted provider key unless MSA_ALLOW_HOST_PROVIDER_ENV=1 \\(docs/operations/ISOLATION\\.md\\)`;
const MULTI = "the launchd service and the bare mindstone command read only";
const templates = [
  `warn\\|runtime\\.envLocal\\|env\\.local line \\d+ looks like an assignment without export; add export at the start of that line\\|${ENVSH_DETAIL}`,
  `warn\\|runtime\\.envLocal\\|lines ${N} of env\\.local look like assignments without export; add export at the start of each\\|${ENVSH_DETAIL}`,
  `pass\\|runtime\\.envLocal\\|Every assignment in env\\.local starts with "export"\\|${P}`,
  `warn\\|runtime\\.envLocal\\.unchecked\\|env\\.local line (\\d+) onward not checked: the doctor doesn't read the shell syntax there; check by hand that each assignment from line \\1 on starts with export\\|${P}`,
  `warn\\|runtime\\.envLocal\\.unclosed\\|env\\.local line \\d+ opens a quote that is never closed; bash stops there, so every scripts/env\\.sh start fails\\|Fix: close the quote in ${P}`,
  `warn\\|runtime\\.envLocal\\.spaces\\|(?:env\\.local line \\d+ has|lines ${N} of env\\.local have) a character bash doesn't treat as a space; every scripts/env\\.sh start fails\\|Fix: replace it with a plain space or remove it \\(a byte order mark, a no-break space, a form feed, a carriage return\\) in ${P}`,
  `warn\\|runtime\\.envLocal\\.multiline\\|(?:env\\.local line \\d+ starts a value that spans lines; ${MULTI} its first line|lines ${N} of env\\.local start values that span lines; ${MULTI} their first line)\\|Fix: put each value on one line in ${P}`,
  `warn\\|runtime\\.envLocal\\.crlf\\|env\\.local has Windows \\(CRLF\\) line endings; under scripts/env\\.sh every value ends in a carriage return\\|Fix: save it with Unix \\(LF\\) line endings: ${P}`,
  `warn\\|runtime\\.envLocal\\|env\\.local can't be read as a file\\|${P}: (?:E[A-Z0-9]+|not a regular file|unknown error)\\. Fix: make it a regular file the gateway's user can read, or remove it`,
  `warn\\|runtime\\.envLocal\\|env\\.local is over 1 MiB, so the doctor doesn't read it\\|${P}: \\d+ bytes`,
].map((source) => new RegExp(`^${source}$`));
const envLocal = checks.filter((c) => String(c.id).startsWith("runtime.envLocal"));
const offTemplate = envLocal.filter((c) => {
  if (mode === "json" && Object.keys(c).sort().join(",") !== "detail,id,severity,title") return true;
  return !templates.some((t) => t.test(`${c.severity}|${c.id}|${c.title}|${c.detail}`));
});
console.log(offTemplate.length === 0 ? `T1 ok ${envLocal.length}` : `T1 bad ${offTemplate.length} of ${envLocal.length} env.local line(s) match no template: ${offTemplate.map((c) => String(c.id).slice(0, 40)).join(", ")}`);
const others = checks.filter((c) => !String(c.id).startsWith("runtime.envLocal")).map((c) => JSON.stringify([c.id, c.severity, c.title, c.detail ?? null]));
if (action === "save") writeFileSync(baselineFile, JSON.stringify(others));
else {
  const base = JSON.parse(readFileSync(baselineFile, "utf8"));
  const differ = [...others.filter((o) => !base.includes(o)), ...base.filter((b) => !others.includes(b))].map((o) => JSON.parse(o)[0]);
  console.log(differ.length === 0 && others.length === base.length ? `T2 ok ${others.length}` : `T2 bad ${differ.length} other check(s) differ from the run with no env.local: ${[...new Set(differ)].join(", ").slice(0, 200)}`);
}
NODE
# tcheck LABEL MODE FILE BASELINE: run the template and other-checks checks on one doctor output.
# Its loop variable is local: bash scoping is dynamic, and a plain `id` here would overwrite the caller's.
tcheck() {
  local out line tid
  out="$(node "${TEMP}/templates.mjs" "$2" "$3" "${ENV_LOCAL}" compare "$4" 2>&1 || true)"
  for tid in T1 T2; do
    line="$(grep -m1 "^${tid} " <<<"${out}" || true)"
    case "${line}" in
      "${tid} ok "*) pass "${tid}" "$1: ${line#"${tid} ok "} line(s) checked" ;;
      "${tid} bad "*) fail "${tid}" "$1: ${line#"${tid} bad "}" ;;
      *) crash "${tid}-$1" "the template check gave no verdict: $(tail -1 <<<"${out}" | cut -c1-120)" ;;
    esac
  done
}
reported() { grep -q "^Result: " <<<"$2" || crash "$1" "the doctor printed no result: $(grep -v '^$' <<<"$2" | tail -1 | cut -c1-160)"; }
# doctor_cli WHERE VIA: run the doctor through scripts/env.sh ("envsh") or the bare CLI ("bare") on the current
# env.local, with a 20 s limit; sets $cli_out and $cli_rc.
doctor_cli() {
  cli_rc=0
  if [[ "$2" == "envsh" ]]; then cli_out="$(with_timeout 20 ./scripts/mindstone doctor 2>&1)" || cli_rc=$?
  else cli_out="$(with_timeout 20 node packages/mindstone-cli/bin/mindstone.js doctor 2>&1)" || cli_rc=$?; fi
  if [[ ${cli_rc} -eq 142 ]]; then cli_out=""; return 0; fi
  reported "$1" "${cli_out}"
}
use() { rm -rf "${ENV_LOCAL}"; [[ -z "$1" ]] || cp "${FIX}/$1" "${ENV_LOCAL}"; }
# cli_case ID DESC FIXTURE EXPECTED VIA...: the CLI's env.local lines and the whole output, for each way given.
cli_case() {
  local id="$1" desc="$2" fixture="$3" expected="$4" via
  shift 4
  use "${fixture}"
  for via in "$@"; do
    doctor_cli "cli-${fixture:-none}-${via}" "${via}"
    if [[ ${cli_rc} -eq 142 ]]; then fail "${id}" "${desc} (${via}: the doctor hung)"; continue; fi
    same "${id}" "${desc} (CLI, ${via})" "$(cli_lines "${cli_out}")" "${expected}"
    clean E10 "the CLI output (${fixture:-no file}, ${via})" "${cli_out}"
    printf '%s\n' "${cli_out}" >"${TEMP}/cli.txt"
    tcheck "CLI ${via}, ${fixture:-no file}" cli "${TEMP}/cli.txt" "${TEMP}/base-cli-${via}.json"
  done
}

# Baselines: each CLI path's run with no env.local (T2 compares every other check with these).
for via in envsh bare; do
  use ""
  doctor_cli "baseline-${via}" "${via}"
  printf '%s\n' "${cli_out}" >"${TEMP}/cli.txt"
  node "${TEMP}/templates.mjs" cli "${TEMP}/cli.txt" "${ENV_LOCAL}" save "${TEMP}/base-cli-${via}.json" >/dev/null
done

# --- The CLI through scripts/env.sh and the bare CLI ---
cli_case E1 "unexported lines are reported by number only" mixed "${E_MIXED}" envsh bare
cli_case E5 "every assignment exported, with comments and blank lines: the line passes" exported "${L_PASS}" envsh
cli_case E6 "no env.local: no env.local line" "" "" envsh bare
cli_case E12 "lines that start with a character bash doesn't treat as a space are named by number" spaces "${E_SPACES}" bare
# Through scripts/env.sh this file never reaches the doctor: bash itself stops on it, and bash's own error output
# (which can quote the line, #686) is NOT checked by the template check or clean(). The doctor's part is checked: it
# printed nothing at all.
use spaces
envsh_rc=0
envsh_out="$(./scripts/mindstone doctor 2>&1)" || envsh_rc=$?
if [[ ${envsh_rc} -ne 0 ]] && grep -q "command not found" <<<"${envsh_out}"; then pass E12 "the same file stops every start through scripts/env.sh (exit ${envsh_rc})"; else fail E12 "the same file stops every start through scripts/env.sh (exit ${envsh_rc})"; fi
same E12 "through scripts/env.sh the doctor printed no line of its own" "$(cli_lines "${envsh_out}")$(grep -c '^Result: ' <<<"${envsh_out}" | grep -v '^0$' || true)" ""
for case in ${CLOSED_CASES}; do
  cli_case E14 "${case}: the doctor stops at line 2 and reports only line 1" "closed-${case}" "${E_CLOSED}" envsh bare
done
cli_case E15 "a quote never closed is reported by its line, with no pass" unclosed "${E_UNCLOSED}" bare
use unclosed
envsh_rc=0
envsh_out="$(./scripts/mindstone doctor 2>&1)" || envsh_rc=$?
if [[ ${envsh_rc} -ne 0 ]] && grep -q "unexpected EOF" <<<"${envsh_out}"; then pass E15 "the same file stops every start through scripts/env.sh (exit ${envsh_rc})"; else fail E15 "the same file stops every start through scripts/env.sh (exit ${envsh_rc})"; fi
# As for E12: bash's own error output on this path is excluded (#686); the doctor printed nothing.
same E15 "through scripts/env.sh the doctor printed no line of its own" "$(cli_lines "${envsh_out}")$(grep -c '^Result: ' <<<"${envsh_out}" | grep -v '^0$' || true)" ""
cli_case E16 "export later on the same line: no false claim, the doctor stops at line 3" exportlater "${E_EXPORTLATER}" envsh bare
cli_case E16 "set -a: no false claim, the doctor stops at line 1" seta "${E_SETA}" envsh bare
cli_case E16 "declare -x exports: no false claim" declarex "${L_PASS}" envsh bare
cli_case E16 "typeset -x exports: no false claim" typesetx "${L_PASS}" envsh bare
cli_case E16 "an export past the stop: no claim about line 1" paststop "${E_PASTSTOP}" envsh bare
cli_case E16 "a name scripts/env.sh exports itself: no false claim" envshname "${L_PASS}" envsh bare
cli_case E17 "a value that spans lines is reported by its first line" multiline "${E_MULTILINE}" envsh bare
cli_case E18 "a CRLF file is reported, with no line number" crlf "${E_CRLF}" envsh bare
cli_case E13 "an env.local over 1 MiB is reported and not read" large "${E_LARGE}" envsh bare
rm -rf "${ENV_LOCAL}"; mkdir "${ENV_LOCAL}"
doctor_cli cli-folder envsh
same E11 "an env.local that is a folder can't be read as a file (CLI, envsh)" "$(cli_lines "${cli_out}")" "${E_NOTFILE}"
printf '%s\n' "${cli_out}" >"${TEMP}/cli.txt"
tcheck "CLI envsh, folder" cli "${TEMP}/cli.txt" "${TEMP}/base-cli-envsh.json"
if grep -qF "${ENV_LOCAL}: not a regular file" <<<"${cli_out}"; then pass E11 "the folder's line says why"; else fail E11 "the folder's line says why"; fi
rmdir "${ENV_LOCAL}"; mkfifo "${ENV_LOCAL}"
doctor_cli cli-fifo envsh
if [[ ${cli_rc} -eq 142 ]]; then fail E11 "the doctor returns within 20 s when env.local is a FIFO (it hung)"; else
  pass E11 "the doctor returns within 20 s when env.local is a FIFO"
  same E11 "an env.local that is a FIFO can't be read as a file (CLI, envsh)" "$(cli_lines "${cli_out}")" "${E_NOTFILE}"
  printf '%s\n' "${cli_out}" >"${TEMP}/cli.txt"
  tcheck "CLI envsh, FIFO" cli "${TEMP}/cli.txt" "${TEMP}/base-cli-envsh.json"
fi
rm -f "${ENV_LOCAL}"

# --- The core report as JSON (the whole report searched), and the scanner on CRLF line endings ---
cat >"${TEMP}/report.mjs" <<'NODE'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const core = await import(pathToFileURL(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`).href);
if (process.argv[2] === "crlf") {
  // bash keeps the \r, so a CRLF file's blank line is the command "\r"; line 2 is unexported.
  const scan = typeof core.scanEnvLocal === "function" ? core.scanEnvLocal("export A=1\r\nB=2\r\n\r\nexport C=3\r\n") : undefined;
  console.log(JSON.stringify(scan));
  process.exit(0);
}
let report;
try { report = core.getMindStoneDoctorReport({ env: process.env }); } catch (error) { console.log(`CRASH ${String(error?.message).slice(0, 120)}`); process.exit(0); }
writeFileSync(process.argv[2], JSON.stringify(report));
console.log("DONE");
NODE
# json_case ID DESC FIXTURE EXPECTED: the core report's env.local lines, and the whole report searched.
json_case() {
  local id="$1" desc="$2" fixture="$3" expected="$4" out rc=0
  [[ "${fixture}" == "-" ]] || use "${fixture}"
  out="$(PROJECT_ROOT="${PROJECT_ROOT}" with_timeout 20 node "${TEMP}/report.mjs" "${TEMP}/report.json" 2>&1)" || rc=$?
  if [[ ${rc} -eq 142 ]]; then fail "${id}" "${desc} (JSON: the doctor hung)"; return 0; fi
  if [[ "${out}" != "DONE" ]]; then crash "json-${fixture}" "the JSON doctor gave no report: $(cut -c1-120 <<<"${out}")"; return 0; fi
  same "${id}" "${desc} (JSON)" "$(json_lines "${TEMP}/report.json")" "${expected}"
  clean E10 "the JSON report (${fixture})" "$(cat "${TEMP}/report.json")"
  tcheck "JSON, ${fixture}" json "${TEMP}/report.json" "${TEMP}/base-json.json"
}
use ""
PROJECT_ROOT="${PROJECT_ROOT}" with_timeout 20 node "${TEMP}/report.mjs" "${TEMP}/report.json" >/dev/null 2>&1 || crash json-baseline "the JSON doctor gave no report with no env.local"
node "${TEMP}/templates.mjs" json "${TEMP}/report.json" "${ENV_LOCAL}" save "${TEMP}/base-json.json" >/dev/null
json_case E7 "unexported lines are reported by number only" mixed "${E_MIXED}"
json_case E16 "declare -x" declarex "${L_PASS}"
json_case E16 "typeset -x" typesetx "${L_PASS}"
json_case E16 "an export past the stop" paststop "${E_PASTSTOP}"
json_case E16 "a name scripts/env.sh exports itself" envshname "${L_PASS}"
json_case E17 "a value that spans lines" multiline "${E_MULTILINE}"
json_case E18 "a CRLF file" crlf "${E_CRLF}"
json_case E12 "lines with a character bash doesn't treat as a space" spaces "${E_SPACES}"
for case in ${CLOSED_CASES}; do json_case E14 "${case}: the doctor stops at line 2" "closed-${case}" "${E_CLOSED}"; done
json_case E15 "a quote never closed" unclosed "${E_UNCLOSED}"
json_case E13 "an env.local over 1 MiB" large "${E_LARGE}"
rm -rf "${ENV_LOCAL}"; mkfifo "${ENV_LOCAL}"
json_case E11 "an env.local that is a FIFO" - "${E_NOTFILE}"
rm -f "${ENV_LOCAL}"; cp "${FIX}/exported" "${ENV_LOCAL}"; chmod 000 "${ENV_LOCAL}"
json_case E11 "an env.local that can't be read (mode 000)" - "${E_NOTFILE}"
if grep -qF "${ENV_LOCAL}: EACCES" "${TEMP}/report.json"; then pass E11 "the unreadable file's line gives the error code"; else fail E11 "the unreadable file's line gives the error code"; fi
chmod 600 "${ENV_LOCAL}"; rm -f "${ENV_LOCAL}"
crlf="$(PROJECT_ROOT="${PROJECT_ROOT}" node "${TEMP}/report.mjs" crlf 2>&1 || true)"
same E8 "CRLF: line 2 is unexported and the blank CRLF line 3 is named" "${crlf}" '{"unexportedLines":[2],"multilineLines":[],"crlf":true,"badSpaceLines":[3]}'

# --- The gateway's GET /admin/doctor (started through scripts/start-gateway.sh), the whole body searched ---
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
# route_doctor: GET /admin/doctor into ${TEMP}/route.json; $route_state is "ok", "timeout" or "no-report". Right after
# /health answers, a request can still be refused while the gateway finishes starting: an answer with no report is
# asked again (up to 5 s), and each is noted with its status. A request that times out isn't.
route_doctor() {
  local status curl_rc
  route_state="no-report"
  for _ in $(seq 1 10); do
    curl_rc=0
    status="$(curl -s -o "${TEMP}/route.json" -w '%{http_code}' --max-time 15 -H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" \
      -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" "http://127.0.0.1:${GATEWAY_PORT}/admin/doctor")" || curl_rc=$?
    if [[ ${curl_rc} -eq 28 ]]; then route_state="timeout"; return 0; fi
    if grep -q '"report"' "${TEMP}/route.json" 2>/dev/null; then route_state="ok"; return 0; fi
    echo "note: GET /admin/doctor answered ${status} with no report"
    sleep 0.5
  done
}
# route_case ID DESC FIXTURE EXPECTED
route_case() {
  local id="$1" desc="$2" fixture="$3" expected="$4"
  [[ "${fixture}" == "-" ]] || use "${fixture}"
  route_doctor
  if [[ "${route_state}" == "timeout" ]]; then fail "${id}" "${desc} (route: no answer within 15 s)"; return 0; fi
  if [[ "${route_state}" != "ok" ]]; then crash "route-${fixture}" "GET /admin/doctor gave no report"; return 0; fi
  same "${id}" "${desc} (GET /admin/doctor)" "$(json_lines "${TEMP}/route.json")" "${expected}"
  clean E10 "the body of GET /admin/doctor (${fixture})" "$(cat "${TEMP}/route.json")"
  tcheck "route, ${fixture}" json "${TEMP}/route.json" "${TEMP}/base-route.json"
}
use exported
./scripts/start-gateway.sh >"${TEMP}/gateway.log" 2>&1 &
gateway_pid=$!
up=0
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
if [[ "${up}" == "1" ]]; then
  use ""
  route_doctor
  if [[ "${route_state}" == "ok" ]]; then node "${TEMP}/templates.mjs" json "${TEMP}/route.json" "${ENV_LOCAL}" save "${TEMP}/base-route.json" >/dev/null
  else crash route-baseline "GET /admin/doctor gave no report with no env.local"; fi
  route_case E9 "unexported lines are reported by number only" mixed "${E_MIXED}"
  route_case E17 "a value that spans lines" multiline "${E_MULTILINE}"
  route_case E18 "a CRLF file" crlf "${E_CRLF}"
  route_case E16 "an export past the stop" paststop "${E_PASTSTOP}"
  route_case E12 "lines with a character bash doesn't treat as a space" spaces "${E_SPACES}"
  for case in ${CLOSED_CASES}; do route_case E14 "${case}: the doctor stops at line 2" "closed-${case}" "${E_CLOSED}"; done
  route_case E15 "a quote never closed" unclosed "${E_UNCLOSED}"
  route_case E13 "an env.local over 1 MiB" large "${E_LARGE}"
  rm -f "${ENV_LOCAL}"; cp "${FIX}/exported" "${ENV_LOCAL}"; chmod 000 "${ENV_LOCAL}"
  route_case E11 "an env.local that can't be read (mode 000)" - "${E_NOTFILE}"
  chmod 600 "${ENV_LOCAL}"; rm -f "${ENV_LOCAL}"; mkfifo "${ENV_LOCAL}"
  route_case E11 "an env.local that is a FIFO" - "${E_NOTFILE}"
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
  for (const name of ["EXPORTED_N641", "LOCALKEY_N641", "PRESET_N641", "MINDSTONE_AGENT_GATEWAY_HOST", "OPENAI_API_KEY"]) {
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
# The rules file: LOCALKEY_N641 twice and unexported; PRESET_N641 unexported (the terminal sets it in some runs);
# MINDSTONE_AGENT_GATEWAY_HOST, a name the bare CLI gives a default before it reads env.local (setDefault); and
# OPENAI_API_KEY unexported, a hosted key that both loaders remove from their environment before reading env.local
# unless MSA_ALLOW_HOST_PROVIDER_ENV=1. The terminal's fake OPENAI_API_KEY is exported in some runs.
{
  printf 'export EXPORTED_N641=VAL641-a\n'
  printf 'LOCALKEY_N641=VAL641-b\n'
  printf 'LOCALKEY_N641=VAL641-g\n'
  printf 'PRESET_N641=VAL641-preset-local\n'
  printf 'export MINDSTONE_AGENT_GATEWAY_HOST=VAL641-host\n'
  printf 'OPENAI_API_KEY=VAL641-openai-local\n'
} >"${ENV_LOCAL}"
A_LOCAL="$(sha VAL641-a)"; B_FIRST="$(sha VAL641-b)"; A_ENV="$(sha VAL641-from-environment)"
P_LOCAL="$(sha VAL641-preset-local)"; H_LOCAL="$(sha VAL641-host)"; H_DEFAULT="$(sha 127.0.0.1)"
O_LOCAL="$(sha VAL641-openai-local)"; O_ENV="$(sha VAL641-openai-from-terminal)"
probe envsh envsh
probe bare bare
probe envsh-set envsh EXPORTED_N641=VAL641-from-environment PRESET_N641=VAL641-from-environment
probe bare-set bare EXPORTED_N641=VAL641-from-environment
probe envsh-openai envsh OPENAI_API_KEY=VAL641-openai-from-terminal
probe envsh-openai-allow envsh OPENAI_API_KEY=VAL641-openai-from-terminal MSA_ALLOW_HOST_PROVIDER_ENV=1
probe bare-openai bare OPENAI_API_KEY=VAL641-openai-from-terminal
probe bare-openai-allow bare OPENAI_API_KEY=VAL641-openai-from-terminal MSA_ALLOW_HOST_PROVIDER_ENV=1
rule() { if [[ "$(seen "${TEMP}/$2.json" "$3")" == "$4" ]]; then pass "$1" "$5"; else fail "$1" "$5"; fi; }
rule D1 envsh LOCALKEY_N641 absent "through scripts/env.sh, an unexported line whose name isn't in the environment never reaches the process"
rule D1 envsh EXPORTED_N641 "${A_LOCAL}" "through scripts/env.sh, an exported line reaches the process"
rule D1b envsh-set PRESET_N641 "${P_LOCAL}" "through scripts/env.sh, an unexported line whose name is already exported reaches the process, with env.local's value"
rule D1c envsh-openai OPENAI_API_KEY absent "through scripts/env.sh, an unexported hosted key never reaches the process, though the terminal exports that key"
rule D1c envsh-openai-allow OPENAI_API_KEY "${O_LOCAL}" "with MSA_ALLOW_HOST_PROVIDER_ENV=1 and the key exported by the terminal, env.local's unexported hosted key reaches the process"
rule D2 bare LOCALKEY_N641 "${B_FIRST}" "the bare CLI loads an unexported line (a name set twice keeps its first value)"
rule D2 bare EXPORTED_N641 "${A_LOCAL}" "the bare CLI loads an exported line"
rule D3 bare-set EXPORTED_N641 "${A_ENV}" "under the bare CLI, a value the environment already has wins over env.local"
rule D3 envsh-set EXPORTED_N641 "${A_LOCAL}" "through scripts/env.sh, env.local's value wins over the environment"
rule D4 bare MINDSTONE_AGENT_GATEWAY_HOST "${H_DEFAULT}" "under the bare CLI, env.local can't set a name the CLI gives a default first (MINDSTONE_AGENT_GATEWAY_HOST)"
rule D4 envsh MINDSTONE_AGENT_GATEWAY_HOST "${H_LOCAL}" "through scripts/env.sh, env.local sets MINDSTONE_AGENT_GATEWAY_HOST"
rule D5 bare-openai OPENAI_API_KEY "${O_LOCAL}" "under the bare CLI, env.local's hosted key wins over the terminal's (the CLI removes the terminal's first)"
rule D5 bare-openai-allow OPENAI_API_KEY "${O_ENV}" "with MSA_ALLOW_HOST_PROVIDER_ENV=1, the terminal's hosted key wins under the bare CLI"
rm -f "${ENV_LOCAL}"

# The doctor's list of names scripts/env.sh exports before it reads env.local is scripts/env.sh's own list.
envsh_exports="$(awk '/source "\$\{MINDSTONE_AGENT_RUNTIME_DIR\}\/env.local"/{exit} /^export [A-Z_]+=/{sub(/^export /,""); sub(/=.*/,""); print}' scripts/env.sh | LC_ALL=C sort | tr '\n' ' ')"
core_exports="$(PROJECT_ROOT="${PROJECT_ROOT}" node --input-type=module -e 'import { pathToFileURL } from "node:url"; const core = await import(pathToFileURL(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`).href); console.log([...(core.ENV_SH_EXPORTED_NAMES ?? [])].sort().join("\n"));' | LC_ALL=C sort | tr '\n' ' ')"
if [[ -n "${envsh_exports// /}" && "${envsh_exports}" == "${core_exports}" ]]; then pass DOC2 "the doctor's list of names scripts/env.sh exports matches scripts/env.sh ($(wc -w <<<"${envsh_exports}" | tr -d ' ') names)"; else fail DOC2 "the doctor's list of names scripts/env.sh exports matches scripts/env.sh"; fi

# The docs list every hosted key scripts/env.sh unsets before it reads env.local.
missing=""
for name in $(grep -oE '^  unset [A-Z_]+' scripts/env.sh | cut -d' ' -f4); do grep -qF "\`${name}\`" docs/operations/ISOLATION.md || missing="${missing} ${name}"; done
count="$(grep -cE '^  unset [A-Z_]+' scripts/env.sh)"
if [[ -z "${missing}" && "${count}" -gt 0 ]]; then pass DOC1 "ISOLATION.md lists all ${count} hosted keys scripts/env.sh unsets"; else fail DOC1 "ISOLATION.md lists all ${count} hosted keys scripts/env.sh unsets (missing:${missing})"; fi

completed=1
if [[ ${failures} -gt 0 || ${crashes} -gt 0 ]]; then
  echo "env.local doctor smoke failed: ${failures} check(s), ${crashes} crash(es)."
  exit 1
fi
echo "env.local doctor smoke passed"
