#!/usr/bin/env bash
# Each part of #686 (scripts/env.sh never prints text from env.local) is shown able to fail: each mutant below removes
# or breaks one part, and npm run smoke:env-sh-env-local must then fail at the named check (S1: the cases sourced
# straight through scripts/env.sh; S5: a checker whose answer isn't in the fixed shape; S7: NODE_OPTIONS; S8: the caller's own state; S9: stderr
# closed). A mutant that makes the smoke
# fail some other way, or end without its last line (a crash), is not a kill.
#
# Four mutants only matter on bash 3.2 (it hands the EXIT trap a status of 0 for an unset variable, splits a job list
# by the file's IFS, holds a dead job's report until the next command, and undoes a command's own redirects before
# the EXIT trap runs), and one only on
# bash 4.1 and later, which have BASH_XTRACEFD: on the other bash each is listed as not applicable, not as a kill.
# Each expectation names the case the mutant is aimed at (S1:CASE), so a failure of some other case isn't a kill. The working tree is never changed: mutants run in a temporary copy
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
# The expectation is a check id, or ID:CASE when the check runs per case: then a FAIL line of that id for that case
# is needed, not any FAIL of the id.
fail_pattern() { if [[ "$1" == *:* ]]; then printf '^FAIL %s: %s ' "${1%%:*}" "${1#*:}"; else printf '^FAIL %s: ' "$1"; fi; }
verdict() {
  if ! grep -q '^scripts/env.sh env.local smoke failed: ' "${WORK}/smoke.log"; then echo crash; return; fi
  grep -qE "$(fail_pattern "$1")" "${WORK}/smoke.log" && echo killed || echo other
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
env.local's stdout isn't hidden (a bare declare prints every variable)|S1:declare|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" 2>/dev/null
env.local's stderr isn't hidden (bash's message quotes the line)|S1:badcmd|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null
no trap: a stop while sourcing says nothing|S1:unbound|scripts/env.sh|  trap '{ _msa_env_local_status=$?; set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1; _msa_env_local_stopped "${_msa_env_local_status}"' EXIT\n|
the trap is traced when env.local turned on set -x|S1:setxfail|scripts/env.sh|  trap '{ _msa_env_local_status=$?; set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1; _msa_env_local_stopped|  trap '_msa_env_local_status=$?; _msa_env_local_disown_new; _msa_env_local_stopped
the trap ends a stop with exit 0|S1:unbound|scripts/env.sh|  if [[ "${_msa_env_local_exit_status}" == "bad" ]]; then|  builtin exit 0\n  if [[ "${_msa_env_local_exit_status}" == "bad" ]]; then
[bash 3.2] a status of 0 in the trap isn't turned into 1 (an unset variable exits 0)|S1:unbound|scripts/env.sh|  if ! [[ "${_msa_env_local_st}" =~ ^[0-9]+$ ]] {PIPE}{PIPE} [[ "${_msa_env_local_st}" -eq 0 ]]; then _msa_env_local_st=1; fi|  if ! [[ "${_msa_env_local_st}" =~ ^[0-9]+$ ]]; then _msa_env_local_st=1; fi
no exit function: an exit in env.local gets a stop message and exit 1|S1:exit0|scripts/env.sh|  exit() {\n    local _msa_env_local_rc=$?|  _msa_no_exit_function() {\n    local _msa_env_local_rc=$?
an exit with a word in it goes to bash's exit, which quotes it|S1:exitword|scripts/env.sh|    _msa_env_local_exit_status="bad"\n    builtin exit 1|    builtin exit "$@"
a bare exit loses the status before it|S1:exitbare5|scripts/env.sh|    if [[ $# -eq 0 ]]; then _msa_env_local_exit_status="${_msa_env_local_rc}"; builtin exit "${_msa_env_local_rc}"; fi|    if [[ $# -eq 0 ]]; then _msa_env_local_exit_status=1; builtin exit 1; fi
the trap passes any recorded exit to bash's exit|S1:exitword|scripts/env.sh|  if [[ "${_msa_env_local_exit_status}" =~ ^[-+]?[0-9]{1,9}$ ]]; then\n    _msa_env_local_restore_streams|  if [[ -n "${_msa_env_local_exit_status}" ]]; then\n    _msa_env_local_restore_streams
set -x stays on after env.local turned it on|S1:setx|scripts/env.sh|  { set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1|  { _msa_env_local_disown_new; } >/dev/null 2>&1
[bash 4+] turning the trace off is itself traced to a BASH_XTRACEFD of stdout|S1:xtracefd1|scripts/env.sh|  { set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1|  { set +xv; } 2>/dev/null\n  { _msa_env_local_disown_new; } >/dev/null 2>&1
the saved copy of stderr isn't closed after the source|S1:good|scripts/env.sh|  [[ -z "${_msa_env_local_caller_exit}" ]] {PIPE}{PIPE} eval "${_msa_env_local_caller_exit}"\n  _msa_env_local_close_saved|  [[ -z "${_msa_env_local_caller_exit}" ]] {PIPE}{PIPE} eval "${_msa_env_local_caller_exit}"
the exit function is left defined after the source|S1:good|scripts/env.sh|  unset -f exit\n  [[ -z "${_msa_env_local_caller_exit}" ]]|  [[ -z "${_msa_env_local_caller_exit}" ]]
a background job's end is still reported (its command line)|S1:bgjob|scripts/env.sh|      *) disown "${_msa_env_local_j}" 2>/dev/null {PIPE}{PIPE} true ;;|      *) : ;;
only the last job the file started is disowned|S1:bgjob2|scripts/env.sh|  _msa_env_local_pids="$(jobs -p 2>/dev/null)" {PIPE}{PIPE} _msa_env_local_pids=""|  _msa_env_local_pids="$(jobs -p 2>/dev/null {PIPE} tail -1)" {PIPE}{PIPE} _msa_env_local_pids=""
the caller's own jobs are disowned too|S8|scripts/env.sh|      *" ${_msa_env_local_j} "*) ;;|      *" ${_msa_env_local_j} "*) disown "${_msa_env_local_j}" ;;
the caller's EXIT trap isn't put back after the source|S8|scripts/env.sh|  trap - EXIT\n  [[ -z "${_msa_env_local_caller_trap}" ]] {PIPE}{PIPE} eval "${_msa_env_local_caller_trap}"\n  unset -f exit|  trap - EXIT\n  unset -f exit
the caller's EXIT trap doesn't run when bash stops|S8|scripts/env.sh|  _msa_env_local_run_caller_trap "${_msa_env_local_cmd}" "${_msa_env_local_st}"\n  builtin exit "${_msa_env_local_st}"|  builtin exit "${_msa_env_local_st}"
the caller's EXIT trap runs with stdout and stderr still hidden|S8|scripts/env.sh|  _msa_env_local_restore_streams\n  _msa_env_local_close_saved\n  _msa_env_local_run_caller_trap "${_msa_env_local_cmd}" "${_msa_env_local_st}"|  _msa_env_local_close_saved\n  _msa_env_local_run_caller_trap "${_msa_env_local_cmd}" "${_msa_env_local_st}"
the caller's set -x isn't put back|S8|scripts/env.sh|  [[ "${_msa_env_local_restore_flags}" != *x* ]] {PIPE}{PIPE} set -x\n|
the caller's exit function isn't put back|S8|scripts/env.sh|  [[ -z "${_msa_env_local_caller_exit}" ]] {PIPE}{PIPE} eval "${_msa_env_local_caller_exit}"\n|
the saved copy of stderr always takes fd 9, even one the caller holds open|S8|scripts/env.sh|    if ! { true >&"${_msa_env_local_try}"; } 2>/dev/null; then|    if true; then
stderr isn't checked before it is copied (closed stderr ends the start)|S9|scripts/env.sh|  if { :; } 3>&2; then _msa_env_local_stderr_open=1; fi|  _msa_env_local_stderr_open=1
an exit with more digits than bash takes goes to bash's exit|S1:exithuge|scripts/env.sh|    if [[ $# -eq 1 && "$1" =~ ^[-+]?[0-9]{1,9}$ ]]; then|    if [[ $# -eq 1 && "$1" =~ ^[-+]?[0-9]+$ ]]; then
an exit with a plus sign isn't taken as a number|S1:exitplus|scripts/env.sh|    if [[ $# -eq 1 && "$1" =~ ^[-+]?[0-9]{1,9}$ ]]; then|    if [[ $# -eq 1 && "$1" =~ ^-?[0-9]{1,9}$ ]]; then
[bash 3.2] the file's IFS splits the job list (bash 3.2 merges the PIDs)|S1:ifsjobs|scripts/env.sh|  while [[ -n "${_msa_env_local_pids}" ]]; do|  for _msa_env_local_j in ${_msa_env_local_pids}; do disown "${_msa_env_local_j}" 2>/dev/null {PIPE}{PIPE} true; done; _msa_env_local_pids=""\n  while [[ -n "${_msa_env_local_pids}" ]]; do
the stop handler doesn't disown the file's jobs before the caller's trap|S8|scripts/env.sh|set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1; _msa_env_local_stopped|set +xv; } >/dev/null 2>&1; _msa_env_local_stopped
the caller's trap doesn't get the status the start ends with as $?|S8|scripts/env.sh|  ( builtin exit "$2" ) 2>/dev/null\n|
the saved stdout copy isn't closed after the source|S1:good|scripts/env.sh|  [[ -z "${_msa_env_local_out_fd}" ]] {PIPE}{PIPE} eval "exec ${_msa_env_local_out_fd}>&-"\n|
the caller's set -v isn't put back|S8|scripts/env.sh|  [[ "${_msa_env_local_restore_flags}" != *v* ]] {PIPE}{PIPE} set -v\n|
[bash 3.2] the file's jobs are disowned only after the next command (bash 3.2 prints a held report)|S1:bgearly|scripts/env.sh|  { set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1\n  _msa_env_local_restore_streams|  { set +xv; } >/dev/null 2>&1\n  _msa_env_local_restore_streams\n  eval ":"\n  _msa_env_local_disown_new
the job loop uses plain names a file can make readonly|S1:rojobs|scripts/env.sh|  local _msa_env_local_j _msa_env_local_pids|  local job pids _msa_env_local_j _msa_env_local_pids
the job loop assigns IFS (a readonly IFS stops it)|S1:roifs|scripts/env.sh|  local _msa_env_local_j _msa_env_local_pids|  local _msa_env_local_j _msa_env_local_pids\n  IFS=" "
the exit function uses a plain name a file can make readonly|S1:roexit4|scripts/env.sh|    local _msa_env_local_rc=$?|    local rc=$? _msa_env_local_rc=$?
the job loop reads each PID with read, which trims it by the file's IFS|S1:ifsdigit|scripts/env.sh|    [[ -n "${_msa_env_local_j}" ]] {PIPE}{PIPE} continue\n    case "${_msa_env_local_caller_jobs}" in|    read -r _msa_env_local_j <<<"${_msa_env_local_j}"\n    [[ -n "${_msa_env_local_j}" ]] {PIPE}{PIPE} continue\n    case "${_msa_env_local_caller_jobs}" in
[bash 3.2] stdout and stderr are hidden only for the source command, not the whole source|S1:bgstop|scripts/env.sh|  [[ -z "${_msa_env_local_out_fd}" ]] {PIPE}{PIPE} exec 1>/dev/null\n  [[ -z "${_msa_env_local_fd}" ]] {PIPE}{PIPE} exec 2>/dev/null\n|
the streams aren't put back after a source that loads|S1:good|scripts/env.sh|  { set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1\n  _msa_env_local_restore_streams\n|  { set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1\n
the saved copies take fds 9 down to 3, where a file's own lock fd meets them|S1:lock9|scripts/env.sh|  for _msa_env_local_try in 59 58 57 56 55 54 53 52 51 50; do|  for _msa_env_local_try in 9 8 7 6 5 4 3; do
the copy-back doesn't check the saved copy is still open|S1:close59|scripts/env.sh|  if [[ -n "${_msa_env_local_fd}" ]] && { true >&"${_msa_env_local_fd}"; } 2>/dev/null; then|  if [[ -n "${_msa_env_local_fd}" ]]; then
the PID list drops all but the first line after the first job|S1:jobs3|scripts/env.sh|_msa_env_local_pids="${_msa_env_local_pids#*$'|_msa_env_local_pids="${_msa_env_local_pids##*$'
the PID list takes the wrong first line|S1:jobs3|scripts/env.sh|_msa_env_local_j="${_msa_env_local_pids%%$'|_msa_env_local_j="${_msa_env_local_pids%$'
a line bash doesn't treat as spaced isn't refused first|S1:nbsp|scripts/env.sh|    spaces\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }|    spaces-never\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }
a quote never closed isn't refused first|S1:unclosed|scripts/env.sh|    unclosed\ *)\n      _msa_env_local_say|    unclosed-never\ *)\n      _msa_env_local_say
an unreadable file isn't named as unreadable|S1:unreadable|scripts/env.sh|  if [[ ! -r "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then|  if false; then
the checker's answer is used whatever its shape|S5|scripts/env.sh|  if [[ "${verdict}" =~ ^(ok{PIPE}absent{PIPE}unreadable{PIPE}tooLarge{PIPE}(spaces{PIPE}unclosed{PIPE}unchecked)\ [1-9][0-9]{0,6})$ ]]; then|  if [[ -n "${verdict}" ]]; then
NODE_OPTIONS reaches the checker (a debugger flag holds the start)|S7|scripts/env.sh|    verdict="$(NODE_OPTIONS= node --input-type=module|    verdict="$(node --input-type=module
the checker ignores a quote never closed|S1:unclosed|packages/mindstone-core/src/doctor/env-local.ts|  if (status.unclosedQuoteLine !== undefined) stops.push(["unclosed", status.unclosedQuoteLine]);|
the checker names the last line bash stops on, not the first|S1:twostops|packages/mindstone-core/src/doctor/env-local.ts|stops.sort((a, b) => a[1] - b[1])[0]!|stops.sort((a, b) => b[1] - a[1])[0]!
the checker never names a stop line|S1:space|packages/mindstone-core/src/doctor/env-local.ts|  if (status.uncheckedFrom !== undefined) return `unchecked ${status.uncheckedFrom}`;|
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
  if [[ ( "${name}" == "[bash 3.2]"* && "${BASH_MAJOR}" != "3" ) || ( "${name}" == "[bash 4+]"* && "${BASH_MAJOR}" == "3" ) ]]; then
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
    echo "killed: ${name} [$(grep -m1 -E "$(fail_pattern "${expect}")" "${WORK}/smoke.log" | cut -c1-150)]"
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
