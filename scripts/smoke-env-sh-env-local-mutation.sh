#!/usr/bin/env bash
# Each part of #686 (scripts/env.sh never prints text from env.local) is shown able to fail: each mutant below removes
# or breaks one part, and npm run smoke:env-sh-env-local must then fail at the named check (S1: the cases sourced
# straight through scripts/env.sh; S5: a checker whose answer isn't in the fixed shape; S7: NODE_OPTIONS; S11: the values and names that cross; S12: a background
# subshell and a caller's trace; S13: a load that hands back a bad line or no END). A mutant that makes the smoke
# fail some other way, or end without its last line (a crash), is not a kill.
#
# One mutant only matters on bash 4.1 and later, which have BASH_XTRACEFD: on bash 3.2 it is listed as not applicable,
# not as a kill.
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
the child's source doesn't hide stdout (a bare declare prints every variable)|S1:declare|scripts/env.sh|source "$1" </dev/null >/dev/null 2>/dev/null|source "$1" </dev/null 2>/dev/null
the child's source doesn't hide stderr (bash's message quotes the line)|S1:badcmd|scripts/env.sh|source "$1" </dev/null >/dev/null 2>/dev/null|source "$1" </dev/null >/dev/null
the child itself runs with the start's own stdout and stderr (a trap the file set prints at the child's end)|S1:filetrap|scripts/env.sh|    </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} _msa_env_local_rc=$?|    </dev/null {PIPE}{PIPE} _msa_env_local_rc=$?
[bash 4+] the child leaves a file's set -x on while it writes its list (BASH_XTRACEFD=1 puts trace lines in it)|S1:xtracefd1|scripts/env.sh|{ set +xv; } >/dev/null 2>&1\nunset IFS|unset IFS
a readonly IFS stops the child|S1:roifs|scripts/env.sh|unset IFS 2>/dev/null {PIPE}{PIPE} true|unset IFS
a stop in the child is taken as a load|S1:unbound|scripts/env.sh|    </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} _msa_env_local_rc=$?|    </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} true
a load with no END is taken in (an exit 0 in the file no longer stops the start)|S1:exit0|scripts/env.sh|      if [[ "${_msa_env_local_end}" != "1" ]]; then\n        _msa_env_local_result="early"|      if false; then\n        _msa_env_local_result="early"
a line that doesn't parse is taken in anyway|S13|scripts/env.sh|      elif [[ "${_msa_env_local_bad}" -ne 0 ]]; then|      elif false; then
nothing is taken in after a load|S1:good|scripts/env.sh|              eval "export ${_msa_env_local_name}=${_msa_env_local_value}" {PIPE}{PIPE} true ;;|              : ;;
an unset in the file doesn't reach the start|S11|scripts/env.sh|          unset -v "${_msa_env_local_name}" {PIPE}{PIPE} true|          :
an export -n in the file doesn't reach the start|S11|scripts/env.sh|              if [[ "${_msa_env_local_before}" == *" ${_msa_env_local_name} "* ]]; then export -n "${_msa_env_local_name}" {PIPE}{PIPE} true; fi|              :
the child doesn't hand back non-exported MINDSTONE_, MSA_ and PI_ names|S11|scripts/env.sh|      MINDSTONE_*{PIPE}MSA_*{PIPE}PI_*) [[|      MINDSTONE_NEVER_*) [[
SHLVL, _, PWD and BASH* cross over from the file|S11|scripts/env.sh|          case "${_msa_env_local_name}" in\n            SHLVL{PIPE}_{PIPE}PWD{PIPE}OLDPWD{PIPE}SHELLOPTS{PIPE}BASHOPTS{PIPE}BASH{PIPE}BASH_*{PIPE}PPID{PIPE}UID{PIPE}EUID) continue ;;\n          esac\n          case "${_msa_env_local_kind}" in|          case "${_msa_env_local_kind}" in
each line is read with IFS, which trims a value's trailing spaces|S11|scripts/env.sh|        while IFS= read -r _msa_env_local_line; do\n          [[ "${_msa_env_local_line}" != "END" ]] {PIPE}{PIPE} continue|        while read -r _msa_env_local_line; do\n          [[ "${_msa_env_local_line}" != "END" ]] {PIPE}{PIPE} continue
the values pass through the caller's trace (bash -x)|S12|scripts/env.sh|    fi\n  } 2>/dev/null\n  if [[ "${_msa_env_local_rc}" -ne 0 ]]; then|    fi\n  }\n  if [[ "${_msa_env_local_rc}" -ne 0 ]]; then
the private load file is left in the runtime folder|S11|scripts/env.sh|    rm -f "${_msa_env_local_dump}"\n|
a line bash doesn't treat as spaced isn't refused first|S1:nbsp|scripts/env.sh|    spaces\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }|    spaces-never\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }
a quote never closed isn't refused first|S1:unclosed|scripts/env.sh|    unclosed\ *)\n      _msa_env_local_say|    unclosed-never\ *)\n      _msa_env_local_say
an unreadable file isn't named as unreadable|S1:unreadable|scripts/env.sh|  if [[ ! -r "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then|  if false; then
the checker's answer is used whatever its shape|S5|scripts/env.sh|  if [[ "${verdict}" =~ ^(ok{PIPE}absent{PIPE}unreadable{PIPE}tooLarge{PIPE}(spaces{PIPE}unclosed{PIPE}unchecked)\ [1-9][0-9]{0,6})$ ]]; then|  if [[ -n "${verdict}" ]]; then
NODE_OPTIONS reaches the checker (a preload prints and changes the verdict)|S7|scripts/env.sh|    verdict="$(NODE_OPTIONS= node --input-type=module|    verdict="$(node --input-type=module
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
