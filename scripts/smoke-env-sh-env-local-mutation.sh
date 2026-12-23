#!/usr/bin/env bash
# Each part of #686 (scripts/env.sh never prints text from env.local) is shown able to fail: each mutant below removes
# or breaks one part, and npm run smoke:env-sh-env-local must then fail at the named check (S1: the cases sourced
# straight through scripts/env.sh; S5: a checker whose answer isn't in the fixed shape; S7: NODE_OPTIONS; S11: the values and names that cross; S12: a background
# subshell and a caller's trace; S13: a load that hands back a bad line or no END; S14 to S19: the load file's mode,
# $BASH, a caller's BASH_XTRACEFD, a Turkish locale, a caller's IFS and arrays, a relative runtime folder; S27 to S32:
# non-ASCII names, a missing locale, a caller's readonly LC_ALL or IFS, a runtime folder that can't be written to, a
# caller's BASH_ENV, a caller's OPTIND). A mutant that makes the smoke
# fail some other way, or end without its last line (a crash), is not a kill.
#
# Some rows can only be judged in some places, and elsewhere are reported NOT RUN with the reason, never as a kill or
# a survivor: five only matter on bash 4.1 and later (BASH_XTRACEFD, reading in a multibyte locale, and a missing
# locale's warning); one needs bash 4 or later and a Turkish UTF-8 locale (glibc's regex ranges leave out I and i
# there, which reaches the name check only for a caller whose readonly LC_ALL keeps that locale); three need an
# ISO-8859-1 locale (where a non-ASCII letter is a valid bash name); two need a user other than root (an unreadable
# file, a runtime folder that can't be written to). Removing `{ set +xv; }` alone is not a row: the
# next line unsets BASH_XTRACEFD, so a trace left on goes to the child's stderr (/dev/null); the row removes both.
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
the child itself runs with the start's own stdout and stderr (a trap the file set prints at the child's end)|S1:filetrap|scripts/env.sh|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null
the child isn't $BASH but whatever bash PATH finds|S15|scripts/env.sh|{ BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}"|{ BASH_ENV= bash "${_msa_env_local_args[@]}"
[bash 4+] the child leaves a file's set -x on, and its BASH_XTRACEFD set, while it writes its list (BASH_XTRACEFD=1 puts trace lines in it)|S1:xtracefd1|scripts/env.sh|{ set +xv; } >/dev/null 2>&1\nunset IFS BASH_XTRACEFD|unset IFS
a readonly IFS stops the child|S1:roifs|scripts/env.sh|unset IFS BASH_XTRACEFD 2>/dev/null {PIPE}{PIPE} true|unset IFS BASH_XTRACEFD
the child writes its list to "$2", which a `set --` in the file moves|S1:setdash|scripts/env.sh|} >{PIPE}"${_msa_d}"|} >{PIPE}"$2"
the child's list can't be written under the file's set -C|S1:noclob|scripts/env.sh|} >{PIPE}"${_msa_d}"|} >"${_msa_d}"
the load file's path is left relative (a cd in the file loses it)|S19|scripts/env.sh|  [[ -z "${_msa_env_local_dump}" {PIPE}{PIPE} "${_msa_env_local_dump}" == /* ]] {PIPE}{PIPE} _msa_env_local_dump="${PWD}/${_msa_env_local_dump}"\n|
a stop in the child is taken as a load|S1:unbound|scripts/env.sh|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} _msa_env_local_rc=$?;|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} true;
a load with no END is taken in (an exit 0 in the file no longer stops the start)|S1:exit0|scripts/env.sh|      if [[ "${_msa_env_local_end}" != "1" ]]; then\n        _msa_env_local_result="early"|      if false; then\n        _msa_env_local_result="early"
a record that doesn't parse is taken in anyway|S13|scripts/env.sh|      elif [[ "${_msa_env_local_bad}" -ne 0 ]]; then|      elif false; then
[tr_TR] the name check uses a range regex, which leaves out I and i for a caller that keeps a Turkish LC_ALL (readonly)|S17|scripts/env.sh|      ""{PIPE}[0123456789]*{PIPE}*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]*)\n        _msa_env_local_bad|      *)\n        [[ "${_msa_env_local_name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && { _msa_env_local_kinds[${#_msa_env_local_kinds[@]}]="${_msa_env_local_kind}"; _msa_env_local_names[${#_msa_env_local_names[@]}]="${_msa_env_local_name}"; _msa_env_local_values[${#_msa_env_local_values[@]}]="${_msa_env_local_value}"; continue; }\n        _msa_env_local_bad
nothing is taken in after a load|S1:good|scripts/env.sh|            x) export "${_msa_env_local_name}=${_msa_env_local_value}" {PIPE}{PIPE} true ;;|            x) : ;;
an unset in the file doesn't reach the start|S11|scripts/env.sh|            u) unset -v "${_msa_env_local_name}" {PIPE}{PIPE} true ;;|            u) : ;;
an export -n in the file doesn't reach the start|S11|scripts/env.sh|            n) export -n "${_msa_env_local_name}" {PIPE}{PIPE} true ;;|            n) : ;;
the child doesn't hand back non-exported MINDSTONE_, MSA_ and PI_ names|S11|scripts/env.sh|      MINDSTONE_*{PIPE}MSA_*{PIPE}PI_*)\n|      MINDSTONE_NEVER_*)\n
the child records an un-export as an unset (a caller's array is dropped, export -n HOME unsets HOME)|S11|scripts/env.sh|    if declare -p "${_msa_n}" >/dev/null 2>&1; then printf "n\0%s\0\0" "${_msa_n}"; else printf "u\0%s\0\0" "${_msa_n}"; fi|    printf "u\0%s\0\0" "${_msa_n}"
SHLVL, _, PWD and BASH* cross over from the file|S11|scripts/env.sh|            SHLVL{PIPE}_{PIPE}PWD{PIPE}OLDPWD{PIPE}SHELLOPTS{PIPE}BASHOPTS{PIPE}BASH{PIPE}BASH_*{PIPE}PPID{PIPE}UID{PIPE}EUID{PIPE}IFS{PIPE}PS1{PIPE}PS2{PIPE}PS4{PIPE}OPTIND{PIPE}OPTARG{PIPE}OPTERR{PIPE}_msa_*) continue ;;|            _msa_*) continue ;;
each value is read with IFS, which trims its trailing spaces|S11|scripts/env.sh|    IFS= read -r -d '' _msa_env_local_value {PIPE}{PIPE} {|    read -r -d '' _msa_env_local_value {PIPE}{PIPE} {
[bash 4+] this shell's own trace stays on while the values are taken in (a caller's BASH_XTRACEFD gets them)|S16|scripts/env.sh|    [[ "$-" != *x* ]] {PIPE}{PIPE} { _msa_env_local_traced=1; set +x; }|    [[ "$-" != *x* ]] {PIPE}{PIPE} { _msa_env_local_traced=1; }
the caller's own trace isn't turned back on after the load|S8|scripts/env.sh|    [[ "${_msa_env_local_traced}" != "1" ]] {PIPE}{PIPE} set -x\n|
the private load file is left in the runtime folder|S11|scripts/env.sh|    rm -f "${_msa_env_local_dump}"\n|
a name readonly in the sourcing shell is assigned anyway (that ends the shell)|S20|scripts/env.sh|          [[ "${_msa_env_local_ro}" != *" ${_msa_env_local_name} "* ]] {PIPE}{PIPE} continue\n|
[bash 4+] the child keeps a caller's exported BASH_XTRACEFD (the file's set -x traces into it)|S23|scripts/env.sh|unset BASH_XTRACEFD 2>/dev/null {PIPE}{PIPE} true\n_msa_nl=|_msa_nl=
[bash 4+] the records are read in the caller's locale (a lone multibyte lead byte swallows the NUL after it)|S22|scripts/env.sh|  local LC_ALL=C\n|
[ISO-8859-1] the child hands back names that aren't plain ASCII (the parent then refuses the whole load)|S27|scripts/env.sh|    _msa_plain "${_msa_n}" {PIPE}{PIPE} continue\n    [[ "${_msa_arr}"|    [[ "${_msa_arr}"
the child hands back a non-exported MSA_ array as its first element|S1:msaarr|scripts/env.sh|        case "$(declare -p "${_msa_n}" 2>/dev/null)" in "declare -a"*{PIPE}"declare -A"*) continue ;; esac\n|
IFS and the prompt names cross over (the caller's exported IFS is unset)|S18|scripts/env.sh|BASH_*{PIPE}PPID{PIPE}UID{PIPE}EUID{PIPE}IFS{PIPE}PS1{PIPE}PS2{PIPE}PS4{PIPE}OPTIND|BASH_*{PIPE}PPID{PIPE}UID{PIPE}EUID{PIPE}OPTIND
the child builds its name lists with tr (a PATH the file sets breaks them)|S24|scripts/env.sh|_msa_now="${_msa_nl}$(compgen -e)${_msa_nl}"|_msa_now=" $(compgen -e {PIPE} tr "\n" " ") "
the file sees the child's positional parameters|S1:posparams|scripts/env.sh|readonly _msa_f="$1" _msa_d="$2"\nset --\n|readonly _msa_f="$1" _msa_d="$2"\n
the child reads the start's input|S25|scripts/env.sh|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" >/dev/null
a record after END is taken in|S13|scripts/env.sh|    if [[ "${_msa_env_local_end}" == "1" ]]; then _msa_env_local_bad=$((_msa_env_local_bad + 1)); continue; fi\n|
a line bash doesn't treat as spaced isn't refused first|S1:nbsp|scripts/env.sh|    spaces\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }|    spaces-never\ *)\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }
a quote never closed isn't refused first|S1:unclosed|scripts/env.sh|    unclosed\ *)\n      _msa_env_local_say|    unclosed-never\ *)\n      _msa_env_local_say
[non-root] an unreadable file isn't named as unreadable|S1:unreadable|scripts/env.sh|  if [[ ! -r "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then|  if false; then
the checker's answer is used whatever its shape|S5|scripts/env.sh|  if [[ "${verdict}" =~ ^(ok{PIPE}absent{PIPE}unreadable{PIPE}tooLarge{PIPE}(spaces{PIPE}unclosed{PIPE}unchecked)\ [123456789][0123456789]{0,6})$ ]]; then|  if [[ -n "${verdict}" ]]; then
NODE_OPTIONS reaches the checker (a preload prints and changes the verdict)|S7|scripts/env.sh|    verdict="$(NODE_OPTIONS= node --input-type=module|    verdict="$(node --input-type=module
the checker ignores a quote never closed|S1:unclosed|packages/mindstone-core/src/doctor/env-local.ts|  if (status.unclosedQuoteLine !== undefined) stops.push(["unclosed", status.unclosedQuoteLine]);|
the checker names the last line bash stops on, not the first|S1:twostops|packages/mindstone-core/src/doctor/env-local.ts|stops.sort((a, b) => a[1] - b[1])[0]!|stops.sort((a, b) => b[1] - a[1])[0]!
the checker never names a stop line|S1:space|packages/mindstone-core/src/doctor/env-local.ts|  if (status.uncheckedFrom !== undefined) return `unchecked ${status.uncheckedFrom}`;|
a caller's exported BASH_ENV runs in the child (a key env.sh unset comes back)|S31|scripts/env.sh|{ BASH_ENV= "${BASH}"|{ "${BASH}"
the file sees the child's own $0, not the sourcing shell's|S1:zero|scripts/env.sh|-c "${_msa_env_local_child}" "${0}" "${MINDSTONE|-c "${_msa_env_local_child}" _msa_env_local "${MINDSTONE
the child hands back an exported array as its first element|S1:xarr|scripts/env.sh|    [[ "${_msa_arr}" == *"${_msa_nl}${_msa_n}${_msa_nl}"* ]] && continue\n|
a child killed by a signal leaves this shell's job report|S1:segv|scripts/env.sh|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} _msa_env_local_rc=$?; } 2>/dev/null|BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null {PIPE}{PIPE} _msa_env_local_rc=$?; }
[non-root] a runtime folder that can't be written to stops the start (no private file in TMPDIR instead)|S30|scripts/env.sh|    {PIPE}{PIPE} _msa_env_local_dump="$(mktemp 2>/dev/null)" {PIPE}{PIPE}|    {PIPE}{PIPE}
the records aren't read as a condition (a caller's readonly LC_ALL ends the shell and leaves the load file)|S29|scripts/env.sh|_msa_env_local_read <"${_msa_env_local_dump}" {PIPE}{PIPE} true|_msa_env_local_read <"${_msa_env_local_dump}"
a caller's readonly IFS isn't caught before the read|S29|scripts/env.sh|    if ( IFS= ) 2>/dev/null; then|    if true; then
the readonly list is read with the caller's IFS (a letter in it hides a readonly name)|S29|scripts/env.sh|      while IFS= read -r _msa_env_local_line; do|      while read -r _msa_env_local_line; do
a caller's readonly BASH_ENV is emptied anyway (that ends the shell)|S31|scripts/env.sh|    if [[ "${_msa_env_local_ro}" == *" BASH_ENV "* ]]; then|    if false; then
the caller's exported OPTIND is reassigned|S32|scripts/env.sh|PS4{PIPE}OPTIND{PIPE}OPTARG{PIPE}OPTERR{PIPE}_msa_*) continue ;;|PS4{PIPE}_msa_*) continue ;;
[ISO-8859-1] the child hands back a non-exported MSA_ name that isn't plain ASCII (the parent then refuses the whole load)|S27|scripts/env.sh|        _msa_plain "${_msa_n}" {PIPE}{PIPE} continue\n|
[ISO-8859-1] the child hands back an unset of a name that isn't plain ASCII (the parent then refuses the whole load)|S27|scripts/env.sh|  for _msa_n in ${_msa_before}; do\n    _msa_plain "${_msa_n}" {PIPE}{PIPE} continue\n|  for _msa_n in ${_msa_before}; do\n
[bash 4+] the values are taken in with stderr shown (bash's warning for a missing locale quotes the value)|S28|scripts/env.sh|  } 2>/dev/null\n  if [[ "${_msa_env_local_rc}" -ne 0 ]]; then|  }\n  if [[ "${_msa_env_local_rc}" -ne 0 ]]; then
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
  # A row that can't be judged here is reported NOT RUN with its reason, never as a kill or a survivor.
  not_run=""
  case "${name}" in
    "[bash 3.2]"*) [[ "${BASH_MAJOR}" == "3" ]] || not_run="it needs bash 3.2; this is bash ${BASH_MAJOR}" ;;
    "[bash 4+]"*) [[ "${BASH_MAJOR}" != "3" ]] || not_run="it needs bash 4.1 or later; this is bash 3.2" ;;
    "[tr_TR]"*)
      if [[ "${BASH_MAJOR}" == "3" ]]; then not_run="it needs bash 4 or later; this is bash 3.2"
      elif [[ -z "$(locale -a 2>/dev/null | grep -i -m1 '^tr_TR\.utf' || true)" ]]; then not_run="this machine has no tr_TR UTF-8 locale, so S17 is left out"; fi ;;
    "[ISO-8859-1]"*)
      [[ -n "$(locale -a 2>/dev/null | grep -i -m1 -E '\.(iso8859-1|iso88591)$' || true)" ]] || not_run="this machine has no ISO-8859-1 locale, so S27 is left out" ;;
    "[non-root]"*) [[ "$(id -u)" != "0" ]] || not_run="this runs as root, which reads and writes past any mode, so the smoke leaves the case out" ;;
  esac
  if [[ -n "${not_run}" ]]; then
    not_applicable=$((not_applicable + 1))
    echo "NOT RUN (${not_run}): ${name}"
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
echo "scripts/env.sh env.local mutation check passed: all ${killed} mutants killed by name on bash ${BASH_MAJOR}$([[ ${not_applicable} -gt 0 ]] && echo ", ${not_applicable} not run here (each NOT RUN line above gives the reason)")."
