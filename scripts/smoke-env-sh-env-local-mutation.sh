#!/usr/bin/env bash
# Each part of #686 (scripts/env.sh never prints text from env.local) is shown able to fail: each mutant below removes
# or breaks one part, and npm run smoke:env-sh-env-local must then fail at the named check (S1: the cases sourced
# straight through scripts/env.sh; S5: a checker whose answer isn't in the fixed shape). A mutant that makes the smoke
# fail some other way, or end without its last line (a crash), is not a kill.
#
# One mutant only matters on bash 3.2, which hands the EXIT trap a status of 0 for an unset variable: on a newer bash
# it is listed as not applicable, not as a kill. The working tree is never changed: mutants run in a temporary copy
# that links node_modules and vendor; a TypeScript mutant is built there.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-env-sh-env-local-mutation.XXXXXX")"
trap 'chmod -R u+rwX "${WORK}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BASH_BIN="${ENV_SH_SMOKE_BASH:-$(command -v bash)}"
BASH_MAJOR="$("${BASH_BIN}" -c 'echo "${BASH_VERSINFO[0]}"')"
echo "== scripts/env.sh env.local mutation check (#686): bash ${BASH_MAJOR} =="

rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
# The fuzz (S6) is cut short here: the named checks are S1 and S5.
run_smoke() {
  (cd "${WORK}/tree" && ENV_SH_SMOKE_BASH="${BASH_BIN}" ENV_SH_SMOKE_FUZZ=10 ./scripts/smoke-env-sh-env-local.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^scripts/env.sh env.local smoke passed" "${WORK}/smoke.log"
}
verdict() {
  if ! grep -q '^scripts/env.sh env.local smoke failed: ' "${WORK}/smoke.log"; then echo crash; return; fi
  grep -qE "^FAIL $1: " "${WORK}/smoke.log" && echo killed || echo other
}
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep '^FAIL' "${WORK}/smoke.log" | head; tail -3 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail | file | text to find (exactly once; \n is a line break, {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
env.local's stdout isn't hidden (a bare declare prints every variable)|S1|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" 2>/dev/null
env.local's stderr isn't hidden (bash's message quotes the line)|S1|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null
no trap: a stop while sourcing says nothing|S1|scripts/env.sh|  trap '{ _msa_env_local_status=$?; set +xv; } 2>/dev/null; _msa_env_local_stopped "${_msa_env_local_status}"' EXIT\n|
the trap is traced when env.local turned on set -x|S1|scripts/env.sh|  trap '{ _msa_env_local_status=$?; set +xv; } 2>/dev/null; _msa_env_local_stopped|  trap '_msa_env_local_status=$?; _msa_env_local_stopped
the trap ends a stop with exit 0|S1|scripts/env.sh|  _msa_env_local_say_saved "bash stopped loading env.local (exit ${status}). Its message is hidden because it can print values. Run mindstone doctor|  builtin exit 0\n  _msa_env_local_say_saved "bash stopped loading env.local (exit ${status}). Its message is hidden because it can print values. Run mindstone doctor
[bash 3.2] a status of 0 in the trap isn't turned into 1 (an unset variable exits 0)|S1|scripts/env.sh|  if ! [[ "${status}" =~ ^[0-9]+$ ]] {PIPE}{PIPE} [[ "${status}" -eq 0 ]]; then status=1; fi|  if ! [[ "${status}" =~ ^[0-9]+$ ]]; then status=1; fi
no exit function: an exit in env.local gets a stop message and exit 1|S1|scripts/env.sh|  exit() { _msa_env_local_exit_status="${1:-$?}"; builtin exit "$@"; }\n|
set -x stays on after env.local turned it on|S1|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null\n  { set +xv; } 2>/dev/null|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null
the saved copy of stderr isn't closed after the source|S1|scripts/env.sh|  unset -f exit\n  exec 9>&-|  unset -f exit
the exit function is left defined after the source|S1|scripts/env.sh|  trap - EXIT\n  unset -f exit|  trap - EXIT
a line bash doesn't treat as spaced isn't refused first|S1|scripts/env.sh|    spaces\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }|    spaces-never\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }
a quote never closed isn't refused first|S1|scripts/env.sh|    unclosed\ *)\n      _msa_env_local_say|    unclosed-never\ *)\n      _msa_env_local_say
no bash -n: a file bash can't parse gets the stop message|S1|scripts/env.sh|  if ! "${BASH}" -n "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>&1; then|  if false; then
an unreadable file isn't named as unreadable|S1|scripts/env.sh|  if [[ ! -r "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then|  if false; then
the checker's answer is used whatever its shape|S5|scripts/env.sh|  if [[ "${verdict}" =~ ^(ok{PIPE}absent{PIPE}unreadable{PIPE}tooLarge{PIPE}(spaces{PIPE}unclosed{PIPE}unchecked)\ [1-9][0-9]{0,6})$ ]]; then|  if [[ -n "${verdict}" ]]; then
the checker ignores a quote never closed|S1|packages/mindstone-core/src/doctor/env-local.ts|  if (status.unclosedQuoteLine !== undefined) stops.push(["unclosed", status.unclosedQuoteLine]);|
the checker names the last line bash stops on, not the first|S1|packages/mindstone-core/src/doctor/env-local.ts|stops.sort((a, b) => a[1] - b[1])[0]!|stops.sort((a, b) => b[1] - a[1])[0]!
the checker never names a stop line|S1|packages/mindstone-core/src/doctor/env-local.ts|  if (status.uncheckedFrom !== undefined) return `unchecked ${status.uncheckedFrom}`;|
EOT

killed=0
not_applicable=0
dist_dirty=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  restore
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if [[ "${name}" == "[bash 3.2]"* && "${BASH_MAJOR}" != "3" ]]; then
    not_applicable=$((not_applicable + 1))
    echo "not applicable on bash ${BASH_MAJOR}: ${name}"
    continue
  fi
  if [[ "${file}" == *.ts || "${dist_dirty}" == "1" ]]; then
    if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
    dist_dirty=0
    [[ "${file}" == *.ts ]] && dist_dirty=1
  fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
    continue
  fi
  result="$(verdict "${expect}")"
  if [[ "${result}" == "killed" ]]; then
    killed=$((killed + 1))
    echo "killed: ${name} [$(grep -m1 -E "^FAIL ${expect}: " "${WORK}/smoke.log" | cut -c1-150)]"
  elif [[ "${result}" == "crash" ]]; then
    survived+=("${name} (crashed: a crash is never a kill)")
    echo "NOT KILLED (crashed): ${name}: $(tail -1 "${WORK}/smoke.log" | cut -c1-160)"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish env-sh-env-local "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "scripts/env.sh env.local mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "scripts/env.sh env.local mutation check passed: all ${killed} mutants killed by name$([[ ${not_applicable} -gt 0 ]] && echo ", ${not_applicable} not applicable on bash ${BASH_MAJOR}")."
