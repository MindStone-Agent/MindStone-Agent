#!/usr/bin/env bash
# Mutation check for the project folder (#613): each mutant breaks one refusal, one part of the confinement or one
# piece of the plumbing, and the smoke that guards it must fail a check named for its case. A mutant of
# install-stack.sh or sandbox/server.mjs runs as a copy (INSTALLER, SERVER); a mutant of the gateway, the doctor or the
# entrypoint is written into the source for a moment (rebuilt where it is TypeScript) and put back, checked by
# checksum, the built files too, however the run ends.
#   smoke-project-folder.sh       the installer's refusals, classification, ids, files, flags (I*)
#   smoke-sandbox-confinement.sh  the exec server's confinement and project mode, the gateway's tools (S*, G*)
#   smoke-docker-stack.sh         the entrypoint's token modes (E*), with a docker that never runs (no engine here)
#   smoke-doctor.sh               the doctor's project lines (D*)
#   smoke-git-seal.sh             the sealed git sink, each setting of the seal (IS* in install-stack.sh, SS* in
#                                 sandbox/git-sealed.mjs, IN* in install.sh)
# Not a kill, and an error here: a mutant that doesn't parse (bash -n, node --check, a TypeScript build), a mutant that
# doesn't reach the built files, a smoke that stops before its end (a crash, not a failed check), or a failed check
# named for another case. Each smoke a mutant uses must first pass whole on the real files, or the run is refused.
# ONLY=<regex of mutant ids> runs just those; MUTATION_EXPECT=<n> (default: every mutant this machine runs, when ONLY is
# unset) fails a run that kills fewer, and a run of none fails. Ports: the smokes' own (MINDSTONE_SMOKE_PORT_BASE).
# MUTATION_SMOKE_LIMIT=<seconds> (default 900): a smoke still running then is stopped, which is not a kill. After each
# smoke, and every few seconds while one runs, git's fsmonitor daemons holding a file in this run's folders are stopped:
# a mutant that lets git read the smoke's core.fsmonitor = true starts one, and git can wait on it without end.
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): builds nothing and runs no smoke; each mutant's texts are
# checked against the file its run copies from, exactly once each, in order (scripts/lib/mutation-anchors.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
# The confinement smoke it runs asks who holds a port through the helper (#705): with neither lsof nor ss, a full run
# stops here, before anything is made or built. Anchors mode runs no smoke, so it doesn't need either tool.
source "${ROOT}/scripts/lib/port-listeners.sh"
anchors_only || port_listeners_require
source "${ROOT}/scripts/lib/fsmonitor-daemons.sh"
T="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-project-folder-mutation.XXXXXX")" && pwd -P)"
# The installer smoke's folders, in a folder of this run's own (in the home, which the installer accepts as a parent).
if anchors_only; then MUT_PARENT="${T}/parent"; mkdir -p "${MUT_PARENT}"
else MUT_PARENT="$(cd -P "$(mktemp -d "${SMOKE_PROJECT_PARENT:-${HOME}}/mindstone-project-mutation.XXXXXX")" && pwd -P)"; fi
export SMOKE_PROJECT_PARENT="${MUT_PARENT}"
# stop_fsmonitors: stops each git fsmonitor daemon that holds a file in this run's folders (never another's).
stop_fsmonitors() {
  local pid
  for pid in $(fsmonitor_daemons_holding "${MUT_PARENT}" "${T}"); do kill "${pid}" 2>/dev/null || true; done
}
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
sum() { shasum -a 256 "$1" | cut -d' ' -f1; }
# The sources a mutant is written into, and what their clean builds hash to.
SOURCES=(packages/mindstone-gateway/src/sandbox-tools.ts packages/mindstone-gateway/src/index.ts packages/mindstone-core/src/doctor/doctor.ts scripts/docker-gateway-entrypoint.sh)
BUILT=(packages/mindstone-gateway/dist/sandbox-tools.js packages/mindstone-gateway/dist/index.js packages/mindstone-core/dist/doctor/doctor.js)
mkdir -p "${T}/orig"
for f in "${SOURCES[@]}"; do cp -p "${f}" "${T}/orig/$(basename "${f}")"; done
build() { npx tsc -b packages/mindstone-core packages/mindstone-gateway >/dev/null; }
anchors_only || build
declare -a SOURCE_SUMS=() BUILT_SUMS=()
for f in "${SOURCES[@]}"; do SOURCE_SUMS+=("$(sum "${f}")"); done
anchors_only || for f in "${BUILT[@]}"; do BUILT_SUMS+=("$(sum "${f}")"); done
completed=""
# A fresh mtime (no cp -p): tsc -b rebuilds only sources newer than their outputs, and a put-back source with its old
# time would leave the mutant's build in place.
put_back() {
  local i
  for i in "${!SOURCES[@]}"; do cp "${T}/orig/$(basename "${SOURCES[i]}")" "${SOURCES[i]}"; done
}
cleanup() {
  local status=$? i
  put_back
  for i in "${!SOURCES[@]}"; do
    [[ "$(sum "${SOURCES[i]}")" == "${SOURCE_SUMS[i]}" ]] || { echo "ERROR: ${SOURCES[i]} was not put back" >&2; status=1; }
  done
  build || status=1
  for i in "${!BUILT[@]}"; do
    [[ "$(sum "${BUILT[i]}")" == "${BUILT_SUMS[i]}" ]] || { echo "ERROR: ${BUILT[i]} differs from the clean build after the run" >&2; status=1; }
  done
  stop_fsmonitors
  chmod -R u+rwx "${MUT_PARENT}" 2>/dev/null || true
  rm -rf "${T}" "${MUT_PARENT}"
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  # Said whatever the status: bash 3.2 reports it as 0, newer bash as 1.
  if [[ -z "${completed}" ]]; then echo "ERROR: the mutation check stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
if anchors_only; then trap 'rm -rf "${T}"' EXIT; else trap cleanup EXIT; fi
# MUTATION_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if ! anchors_only && [[ "${MUTATION_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${MUTATION_SELFTEST_NOT_SET}"; fi

# A docker that never runs: the docker-stack smoke checks `docker compose config` only where an engine may be used.
mkdir -p "${T}/nodocker"
printf '#!/bin/sh\nexit 1\n' >"${T}/nodocker/docker"; chmod +x "${T}/nodocker/docker"

cat >"${T}/mutate.py" <<'PY'
import sys
src, dst, *pairs = sys.argv[1:]
s = open(src).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    if s.count(old) != 1:
        sys.exit("mutant text must occur exactly once (found %d): %s" % (s.count(old), old[:120]))
    s = s.replace(old, new, 1)
open(dst, "w").write(s)
PY

# --- The smokes, each run whole on the real files before its first mutant --------------------------------------------
LIMIT="${MUTATION_SMOKE_LIMIT:-900}"
run_smoke() { # run_smoke KIND [ENV=VALUE...]: sets out and mrc (142: stopped at the time limit)
  local kind="$1" watch smoke; shift
  mrc=0
  case "${kind}" in
    installer) smoke=(env "$@" bash scripts/smoke-project-folder.sh) ;;
    confinement) smoke=(env "$@" bash scripts/smoke-sandbox-confinement.sh) ;;
    stack) smoke=(env PATH="${T}/nodocker:${PATH}" "$@" bash scripts/smoke-docker-stack.sh) ;;
    doctor) smoke=(env "$@" bash scripts/smoke-doctor.sh) ;;
    seal) smoke=(env "$@" bash scripts/smoke-git-seal.sh) ;;
  esac
  # The watchdog ends with this run, however it ends.
  ( while kill -0 "$$" 2>/dev/null; do sleep 5; stop_fsmonitors; done ) >/dev/null 2>&1 &
  watch=$!
  out="$(perl -e 'alarm shift; exec @ARGV' "${LIMIT}" "${smoke[@]}" </dev/null 2>&1)" || mrc=$?
  kill "${watch}" 2>/dev/null || true
  wait "${watch}" 2>/dev/null || true
  stop_fsmonitors
}
FINAL_LINE_installer="Project folder smoke passed."
FINAL_LINE_confinement="Sandbox confinement smoke passed."
FINAL_LINE_stack="Docker stack smoke passed."
FINAL_LINE_doctor="doctor smoke passed"
FINAL_LINE_seal="Git seal smoke passed."
based=" "
base() { # base KIND: the smoke passes whole on the real files, once per run, or the run is refused
  local kind="$1" final extra=()
  [[ "${based}" != *" ${kind} "* ]] || return 0
  # MUTATION_BASE_DONE="<kind> ...": the caller ran that smoke whole on this same tree and it passed (a run split in
  # parts runs each base once, not once per part). Said, never silent.
  if [[ " ${MUTATION_BASE_DONE:-} " == *" ${kind} "* ]]; then echo "base: the ${kind} smoke was run whole on these files by the caller (MUTATION_BASE_DONE)"; based+="${kind} "; return 0; fi
  # MUTATION_SELFTEST_BROKEN_BASE=1 (the harness self-test): the installer smoke's base runs a missing installer.
  if [[ "${kind}" == installer && "${MUTATION_SELFTEST_BROKEN_BASE:-}" == "1" ]]; then extra=(INSTALLER="${T}/no-such-installer.sh"); fi
  run_smoke "${kind}" ${extra[@]+"${extra[@]}"}
  final="FINAL_LINE_${kind}"
  if [[ "${mrc}" != 0 || "${out}" != *"${!final}"* ]]; then
    printf '%s\n' "${out}" | tail -n 6 >&2
    echo "REFUSED: the ${kind} smoke does not pass whole on the real files (exit ${mrc}), so a killed mutant would prove nothing." >&2
    exit 1
  fi
  echo "base: the ${kind} smoke passes whole on the real files"
  based+="${kind} "
}

killed=0; total=0
# judge ID KIND TAG: a kill is a smoke that failed a check named "TAG..." and, for the smokes that count their failures,
# ran to its end. The docker-stack and doctor smokes stop at their first failed check, which must be the named one.
judge() {
  local id="$1" kind="$2" tag="$3"
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${id}" >&2; exit 1; fi
  case "${kind}" in
    installer | confinement | seal)
      if [[ "${mrc}" == 142 ]]; then echo "NOT A KILL: ${id} ran past the smoke's time limit (${LIMIT} s)" >&2; exit 1; fi
      if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 5 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end (exit ${mrc})" >&2; exit 1; fi
      grep -qF -- "FAIL: ${tag}" <<<"${out}" || { echo "WRONG KILL: ${id} should fail a check named '${tag}'; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1; } ;;
    stack | doctor)
      [[ "$(grep -m1 '^FAIL: ' <<<"${out}" || true)" == "FAIL: "*"${tag}"* ]] || { printf '%s\n' "${out}" | tail -n 4 >&2; echo "WRONG KILL: ${id} should stop at a check naming '${tag}'; it stopped at: $(grep -m1 '^FAIL' <<<"${out}" || echo 'no named check (a crash?)')" >&2; exit 1; } ;;
  esac
  echo "killed: ${id}  by  $(grep -m1 -F -- "FAIL: " <<<"$(grep -F -- "${tag}" <<<"${out}")" | cut -c1-150)"
  killed=$((killed + 1))
}
selected() { [[ -z "${ONLY:-}" ]] || [[ "$1" =~ ^(${ONLY})$ ]]; }

# MUTATION_JOBS=N: run up to N copy mutants (installer, server) at once, each smoke on a port base of its own
# (base + 100 per slot). Mutants written into the source wait for those to finish and run alone.
JOBS="${MUTATION_JOBS:-1}"
pending_pids=(); pending_ids=(); pending_kinds=(); pending_tags=()
judge_or_queue() { # judge_or_queue ID KIND TAG [ENV=VALUE...]: runs the smoke for a copy mutant, now or queued
  local id="$1" kind="$2" tag="$3" slot; shift 3
  if [[ "${JOBS}" -le 1 ]]; then run_smoke "${kind}" "$@"; judge "${id}" "${kind}" "${tag}"; return 0; fi
  slot=${#pending_pids[@]}
  ( run_smoke "${kind}" MINDSTONE_SMOKE_PORT_BASE=$((MINDSTONE_SMOKE_PORT_BASE + 100 * (slot + 1))) "$@"
    printf '%s' "${out}" >"${T}/job-${id}.out"; printf '%s' "${mrc}" >"${T}/job-${id}.rc" ) &
  pending_pids+=("$!"); pending_ids+=("${id}"); pending_kinds+=("${kind}"); pending_tags+=("${tag}")
  [[ ${#pending_pids[@]} -lt "${JOBS}" ]] || drain
}
drain() { # drain: waits for the queued smokes and judges each
  local i
  [[ ${#pending_pids[@]} -gt 0 ]] || return 0
  for i in "${!pending_pids[@]}"; do
    wait "${pending_pids[i]}" || true
    out="$(cat "${T}/job-${pending_ids[i]}.out" 2>/dev/null || true)"; mrc="$(cat "${T}/job-${pending_ids[i]}.rc" 2>/dev/null || echo 99)"
    judge "${pending_ids[i]}" "${pending_kinds[i]}" "${pending_tags[i]}"
  done
  pending_pids=(); pending_ids=(); pending_kinds=(); pending_tags=()
}

installer_mutant() { # installer_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/install-stack-$1.sh"; shift 2
  selected "${id}" || return 0
  base installer
  total=$((total + 1))
  python3 "${T}/mutate.py" install-stack.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  judge_or_queue "${id}" installer "${tag}" INSTALLER="${file}"
}
server_mutant() { # server_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/server-$1/server.mjs"; shift 2
  selected "${id}" || return 0
  base confinement
  total=$((total + 1))
  mkdir -p "$(dirname "${file}")"
  python3 "${T}/mutate.py" sandbox/server.mjs "${file}" "$@"
  # The server's own modules beside it, as sandbox/Dockerfile copies them.
  cp sandbox/git-sealed.mjs "$(dirname "${file}")/git-sealed.mjs"
  cp sandbox/reap.mjs "$(dirname "${file}")/reap.mjs"
  node --check "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  judge_or_queue "${id}" confinement "${tag}" SERVER="${file}"
}
# Hooks set in configuration (hook.<name>.command) run from git 2.54.0, and scripts/smoke-git-seal.sh skips the forms
# that need them (confighook, envconfig, envparams) on an older git, with the same probe as here. A seal mutant judged
# by one of those forms is then not applicable: said by name, left out of the total and never counted as killed.
CONFIG_HOOK_FORMS="confighook envconfig envparams"
GIT_V="$(git --version 2>/dev/null || true)"; GIT_V="${GIT_V#git version }"
config_hooks_run() {
  local d="${T}/hook-probe"
  rm -rf "${d}"; mkdir -p "${d}"; printf '#!/bin/sh\n: >"%s/ran"\n' "${d}" >"${d}/hook"; chmod +x "${d}/hook"
  env -u GIT_DIR -u GIT_WORK_TREE GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TEMPLATE_DIR= git init -q "${d}/r" >/dev/null 2>&1 || return 1
  env -u GIT_DIR -u GIT_WORK_TREE GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "${d}/r" -c hook.sealprobe.command="${d}/hook" -c hook.sealprobe.event=pre-commit hook run --ignore-missing pre-commit </dev/null >/dev/null 2>&1 || true
  [[ -e "${d}/ran" ]]
}
CONFIG_HOOKS=""
if anchors_only || config_hooks_run; then CONFIG_HOOKS=1; fi
# The sshF form's control runs ssh, so the seal smoke skips it without an ssh client on PATH, and its mutants with it.
SSH_FORMS="sshF"
SSH_CLIENT=""
if anchors_only || command -v ssh >/dev/null 2>&1; then SSH_CLIENT=1; fi
not_applicable=0
# not_applicable_here ID TAG: 0, saying so, when TAG is a (Z) check of a form this host can't run.
not_applicable_here() {
  [[ "$2" == "(Z) "* ]] || return 1
  local f="${2#*: }"; f="${f%% in *}"
  if [[ -z "${CONFIG_HOOKS}" && " ${CONFIG_HOOK_FORMS} " == *" ${f} "* ]]; then
    echo "${1} not applicable on git ${GIT_V} (config-set hooks need 2.54.0)"
  elif [[ -z "${SSH_CLIENT}" && " ${SSH_FORMS} " == *" ${f} "* ]]; then
    echo "${1} not applicable (no ssh client on PATH)"
  else
    return 1
  fi
  not_applicable=$((not_applicable + 1))
}
# seal_forms TAG: with MUTATION_SEAL_FORMS_FROM_TAG=1, SEAL_FORMS=<the form TAG names> (none for an (A) or (F) check),
# so the seal smoke runs that form's legs and its (A), (F) and (N) checks only; else nothing (the whole smoke).
seal_forms() {
  [[ "${MUTATION_SEAL_FORMS_FROM_TAG:-}" == 1 ]] || return 0
  case "$1" in
    "(Z) "*) local f="${1#*: }"; printf 'SEAL_FORMS=%s' "${f%% in *}" ;;
    *) printf 'SEAL_FORMS=none' ;;
  esac
}
seal_installer_mutant() { # seal_installer_mutant ID TAG OLD NEW [OLD NEW...]: install-stack.sh, judged by the seal smoke
  local id="$1" tag="$2" file="${T}/install-stack-$1.sh"; shift 2
  selected "${id}" || return 0
  ! not_applicable_here "${id}" "${tag}" || return 0
  base seal
  total=$((total + 1))
  python3 "${T}/mutate.py" install-stack.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  judge_or_queue "${id}" seal "${tag}" INSTALLER="${file}" $(seal_forms "${tag}")
}
seal_server_mutant() { # seal_server_mutant ID TAG OLD NEW [OLD NEW...]: sandbox/git-sealed.mjs, judged by the seal smoke
  local id="$1" tag="$2" dir="${T}/seal-$1"; shift 2
  selected "${id}" || return 0
  ! not_applicable_here "${id}" "${tag}" || return 0
  base seal
  total=$((total + 1))
  mkdir -p "${dir}"
  cp sandbox/server.mjs sandbox/reap.mjs "${dir}/"
  python3 "${T}/mutate.py" sandbox/git-sealed.mjs "${dir}/git-sealed.mjs" "$@"
  node --check "${dir}/git-sealed.mjs" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  judge_or_queue "${id}" seal "${tag}" SERVER="${dir}/server.mjs" $(seal_forms "${tag}")
}
seal_native_mutant() { # seal_native_mutant ID TAG OLD NEW [OLD NEW...]: install.sh, judged by the seal smoke
  local id="$1" tag="$2" file="${T}/install-$1.sh"; shift 2
  selected "${id}" || return 0
  base seal
  total=$((total + 1))
  python3 "${T}/mutate.py" install.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  judge_or_queue "${id}" seal "${tag}" NATIVE_INSTALLER="${file}" $(seal_forms "${tag}")
}
source_mutant() { # source_mutant ID KIND TAG FILE OLD NEW: written into FILE, built when TypeScript, put back
  local id="$1" kind="$2" tag="$3" file="$4" built_before="" i; shift 4
  selected "${id}" || return 0
  drain
  base "${kind}"
  total=$((total + 1))
  for i in "${!BUILT[@]}"; do built_before+="$(sum "${BUILT[i]}")"; done
  python3 "${T}/mutate.py" "${T}/orig/$(basename "${file}")" "${file}" "$@"
  case "${file}" in
    *.ts)
      build || { put_back; echo "INVALID: ${id} does not build" >&2; exit 1; }
      local built_after=""
      for i in "${!BUILT[@]}"; do built_after+="$(sum "${BUILT[i]}")"; done
      [[ "${built_after}" != "${built_before}" ]] || { put_back; echo "INVALID: ${id} didn't reach the built files" >&2; exit 1; } ;;
    *.sh)
      bash -n "${file}" || { put_back; echo "INVALID: ${id} does not parse" >&2; exit 1; }
      awk '/^node - <<.NODE.$/ { on = 1; next } /^NODE$/ { on = 0 } on' "${file}" >"${T}/entry-node.js"
      [[ -s "${T}/entry-node.js" ]] && node --check "${T}/entry-node.js" || { put_back; echo "INVALID: ${id}'s node block does not parse" >&2; exit 1; } ;;
  esac
  run_smoke "${kind}"
  put_back
  [[ "${file}" != *.ts ]] || build
  judge "${id}" "${kind}" "${tag}"
}
if anchors_only; then
  # Each kind's OLD NEW pairs, in order, on the file its real run copies from (a source mutant's saved copy is that file).
  anchors_pairs() { local file="$1" id="$2"; shift 3; while (( $# >= 2 )); do anchors_edit "${file}" "$1" "$2"; shift 2; done; anchors_mutant "${id}"; }
  installer_mutant() { selected "$1" || return 0; anchors_pairs install-stack.sh "$@"; }
  seal_installer_mutant() { selected "$1" || return 0; anchors_pairs install-stack.sh "$@"; }
  seal_native_mutant() { selected "$1" || return 0; anchors_pairs install.sh "$@"; }
  server_mutant() { selected "$1" || return 0; anchors_pairs sandbox/server.mjs "$@"; }
  seal_server_mutant() { selected "$1" || return 0; anchors_pairs sandbox/git-sealed.mjs "$@"; }
  source_mutant() { local id="$1" file="$4"; selected "${id}" || return 0; shift 4; while (( $# >= 2 )); do anchors_edit "${file}" "$1" "$2"; shift 2; done; anchors_mutant "${id}"; }
fi

# === install-stack.sh: one mutant per refusal, then classification, ids, files and flags =============================
installer_mutant I1 "(P6) missing: refused" $'  [[ -e "${given}" ]] || project_refuse "it doesn\'t exist"' '  :'
installer_mutant I2 "(P6) file: refused" $'  [[ -d "${given}" ]] || project_refuse "it isn\'t a folder"' '  :'
installer_mutant I3 "(P6) unreadable: refused" \
  '  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || project_refuse "it can'"'"'t be read by ${user}"' '  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || dir="${given}"' \
  '  [[ -r "${dir}" && -x "${dir}" ]] || project_refuse "it can'"'"'t be read by ${user}"' '  :'
installer_mutant I4 "(P6) characters: refused" '  [[ "${dir}" =~ ^/[A-Za-z0-9._/@+\ -]*$ ]] || project_refuse' '  [[ "${dir}" =~ ^/.*$ ]] || project_refuse'
installer_mutant I5 "(P6) root: refused" '  [[ "${dir}" != "/" ]] || project_refuse "it is the root folder"' '  :'
installer_mutant I6 "(P6) usr-bin: refused" $'      printf \'/%s\' "${shown}" ;;' '      : ;;'
installer_mutant I7 "(P6s) /private/etc and what" $'        if inside_or_at "${lower}" "${h}"; then printf \'%s\' "${h}"; return 0; fi' '        :' 
installer_mutant I8 "(P6) home: refused" '    if is_or_under "${home}" "${dir}"; then' '    if false; then'
installer_mutant I9 "(P6) contains-home: refused" '    if is_or_under "${home}" "${dir}"; then' '    if [[ "${home}" -ef "${dir}" ]]; then'
installer_mutant I10 "(P6) account-home: refused" '  for h in "${HOME}" "$(account_home "$(id -u)" || true)" "$(account_home "${PROJECT_UID}" || true)"; do' '  for h in "${HOME}"; do'
installer_mutant I11 "(P6) ssh: refused" $'      if [[ "$(basename "${a}")" == .* && "$(dirname "${a}")" -ef "${home}" ]]; then' '      if false; then'
installer_mutant I12 "(P6) workspaces-itself: on a re-run" '  workspaces="${INSTALL_DIR}/data/workspaces"' '  workspaces="${INSTALL_DIR}/data"'
installer_mutant I13 "(P6) a folder strictly inside the default install folder's data/workspaces/ is allowed" '  if is_or_under "${dir}" "${workspaces}" && [[ ! "${dir}" -ef "${workspaces}" ]]; then in_workspaces=1; fi' '  :'
installer_mutant I14 "(P6) library: refused" '    if [[ "$(uname -s)" == "Darwin" ]] && is_or_under "${dir}" "${home}/Library"; then' '    if false; then'
installer_mutant I15 "(P6) install-folder: refused" '  if is_or_under "${INSTALL_DIR}" "${dir}"; then' '  if false; then'
installer_mutant I16 "(P6) inside-install: on a re-run" '  if is_or_under "${dir}" "${INSTALL_DIR}" && [[ -z "${in_workspaces}" ]]; then' '  if false; then'
installer_mutant I17 "(P6) root-owned: refused" '  [[ "${PROJECT_UID}" != 0 ]] || project_refuse "it is owned by root (uid 0)"' '  :'
installer_mutant I18 "(P6) root-group: refused" $'  [[ "${PROJECT_GID}" != 0 ]] || project_refuse "its group is root\'s (gid 0)"' '  :'
installer_mutant I19 "(P6) no-account: refused" '  account_home "${PROJECT_UID}" >/dev/null || project_refuse' '  true || project_refuse'
installer_mutant I20 "(P6) below-uid-min: refused" '    (( PROJECT_UID >= uid_min )) || project_refuse' '    true || project_refuse'
installer_mutant I21 "(P6) above-uid-max: refused" '    (( PROJECT_UID <= uid_max )) || project_refuse' '    true || project_refuse'
installer_mutant I22 "(P6) no-git: refused" '  [[ -e "${dir}/.git" ]] || project_refuse "it has no .git: run git init there first"' '  :'
installer_mutant I23 "(P6) git-file: refused" '  [[ -d "${dir}/.git" ]] || project_refuse "its .git is a file' '  true || project_refuse "its .git is a file'
installer_mutant I24 "(P6) git-link: refused" '  [[ ! -L "${dir}/.git" ]] || project_refuse' '  true || project_refuse'
installer_mutant I25 "(P6) git-unreadable: refused" '  [[ -r "${dir}/.git" && -x "${dir}/.git" ]] || project_refuse' '  true || project_refuse'
installer_mutant I26 "(P6) rootless: refused" $'  [[ "${rest}" != *\'name=rootless\'* ]] || project_refuse' '  true || project_refuse'
installer_mutant I27 "(P6) userns: refused" $'  [[ "${rest}" != *\'name=userns\'* ]] || project_refuse' '  true || project_refuse'
installer_mutant I28 "(P6) remote-tcp: refused" '    *) project_refuse "Docker runs on another machine (${endpoint})' '    *) : "Docker runs on another machine (${endpoint})'
installer_mutant I29 "(P6) docker-host: refused" '  if [[ -n "${DOCKER_HOST:-}" ]]; then endpoint="${DOCKER_HOST}"' '  if false; then endpoint="${DOCKER_HOST}"'
installer_mutant I30 "(P6) engine-unreadable: refused" $'  [[ -n "${info}" ]] || project_refuse "Docker\'s engine couldn\'t be described' $'  [[ -n "${info}" ]] || info="linux|||||"; : "Docker\'s engine couldn\'t be described'
installer_mutant I31 "(P6) windows-containers: refused" '  [[ "${ostype}" == "linux" ]] || project_refuse' '  true || project_refuse'
installer_mutant I32 "(P8) desktop-mac: classified vm" '  if [[ "$(uname -s)" != "Linux" ]]; then
    ENGINE_CLASS=vm
  elif [[ "${os}" == "Docker Desktop"' '  if false; then
    ENGINE_CLASS=vm
  elif false && [[ "${os}" == "Docker Desktop"'
installer_mutant I33 "(P8) native: classified native-linux" '    ENGINE_CLASS=native-linux' '    ENGINE_CLASS=vm'
installer_mutant I34 "(P8) kernel-differs: classified vm" ' || "${kernel}" != "$(uname -r)"' ''
installer_mutant I35 "(P8) name-differs: classified vm" ' || "${name}" != "$(uname -n)"' ''
installer_mutant I36 "(P8) desktop-marks: classified vm" $'"${os}" == "Docker Desktop" || "${rest}" == *\'com.docker.desktop.\'* || ' ''
installer_mutant I37 "(P6) missing: the fresh install folder is left empty" '    check_project_dir "${arg_project}"' '    make_install_dir; : >>"${ENV_FILE}"; check_project_dir "${arg_project}"'
installer_mutant I38 "(P12) a re-run is refused" '      check_project_dir "${stored_project}"' '      PROJECT_DIR="${stored_project}"; PROJECT_UID=1; PROJECT_GID=1'
installer_mutant I39 "(P7) --no-project removes" '  else
    rm -f "${INSTALL_DIR}/compose.project.yml" "${INSTALL_DIR}/compose.project-caseless.yml"
  fi' '  else
    :
  fi'
installer_mutant I40 "(P3) every docker compose call" '  [[ -f "${INSTALL_DIR}/compose.project.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project.yml")' '  :'
# compose.override.yml after the project folder's file (per-agent sandboxes' overlay, #396, stays between them in dc()):
# the override's binds would then win.
installer_mutant I41 "(P3) with compose.override.yml" '  [[ -f "${INSTALL_DIR}/compose.override.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.override.yml")
  # Per-agent sandboxes (#396)' '  # Per-agent sandboxes (#396)' '  # The project folder (#613) last, so its binds win over a same-target entry in compose.override.yml.
  [[ -f "${INSTALL_DIR}/compose.project.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project.yml")' '  [[ -f "${INSTALL_DIR}/compose.project.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project.yml")
  [[ -f "${INSTALL_DIR}/compose.override.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.override.yml")'
installer_mutant I42 "(P3) the new keys exported" 'MINDSTONE_PROJECT_DIR | MINDSTONE_SANDBOX_UID | MINDSTONE_SANDBOX_GID |' 'MINDSTONE_PROJECT_DIR | MINDSTONE_SANDBOX_GID |'
# Docker's build asking the host's git for each context's commit.
installer_mutant IB1 "(P15) and no git runs during the build" ' BUILDX_GIT_INFO=0 BUILDX_GIT_LABELS=0 docker compose' ' docker compose'
installer_mutant I45 "(P7) --uninstall removes compose.project.yml" '    rm -f "${INSTALL_DIR}/compose.project.yml" "${INSTALL_DIR}/compose.project-caseless.yml"
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_DIR' '    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_DIR'
# The hidden folder itself, the system list's entries, the spaces rule and comparing without case.
installer_mutant I50 "(P6) ssh-itself: refused" '    a="${dir}"' $'    a="$(dirname "${dir}")"'
installer_mutant I51 "(P6s) /opt and what" '    etc | usr | var | opt | bin | sbin | lib | lib[0-9]* | libx32 | boot | proc | sys | dev | run | system | library | applications)' '    etc | usr | var | bin | sbin | system | library | applications)'
installer_mutant I52 "(P6s) /System and what" '    etc | usr | var | opt | bin | sbin | lib | lib[0-9]* | libx32 | boot | proc | sys | dev | run | system | library | applications)' '    etc | usr | var | opt | bin | sbin | lib | lib[0-9]* | libx32 | boot | proc | sys | dev | run)'
installer_mutant I53 "(P6) trailing-space: refused" '  [[ "${dir}/" != *"/ "* && "${dir}/" != *" /"* ]] || project_refuse' '  true || project_refuse'
installer_mutant I54 "(P6) leading-space: refused" '  [[ "${dir}/" != *"/ "* && "${dir}/" != *" /"* ]] || project_refuse' '  [[ "${dir}/" != *" /"* ]] || project_refuse'
installer_mutant I55 "(P6s) without regard to case" $'  lower="$(printf \'%s\' "$1" | tr \'[:upper:]\' \'[:lower:]\')"' '  lower="$1"'
installer_mutant I59 "(P6) endpoint-unreadable: refused" $'    "") project_refuse "Docker\'s endpoint couldn\'t be read' $'    "") : "Docker\'s endpoint couldn\'t be read'
installer_mutant I60 "(P6) realpath-fails: refused" '    dir="$(realpath "${dir}" 2>/dev/null)" || project_refuse "its real name' '    dir="$(realpath "${dir}" 2>/dev/null)" || true "its real name'
installer_mutant I61 "(P6) owner-unreadable: refused" $'  owner="$(owner_ids "${dir}")" || project_refuse "its owner can\'t be read"' '  owner="$(owner_ids "${dir}")" || owner="0 0"'
# File systems measured for names that reach .git, submodules, WSL, and what .env records.
installer_mutant I65 "(P6) fs-exfat: refused" '  [[ -z "${why}" ]] || project_refuse "${why}"' '  :'
installer_mutant I66 "(P6) fs-exfat: refused" '    apfs | xfs | btrfs) return 0 ;;' '    apfs | xfs | btrfs | exfat) return 0 ;;'
installer_mutant I67 "(P6) fs-hfs: refused" '    apfs | xfs | btrfs) return 0 ;;' '    apfs | xfs | btrfs | hfs) return 0 ;;'
installer_mutant I68 "(P6) fs-zfs: refused" $'    *) printf "this folder is on %s, which a project folder hasn\'t been checked on; %s" "${t}" "${use}" ;;' '    *) return 0 ;;'
installer_mutant I69 "(P6) fs-UNREADABLE: refused" $'    "") printf "this folder\'s file system' $'    "") return 0; printf "this folder\'s file system'
installer_mutant I70 "(P6) fs-nfs: refused" '    nfs | nfs4 | smbfs | cifs | smb3 | afpfs | webdav | fuse.sshfs)' '    nfs | nfs4 | smbfs | cifs | smb3 | afpfs | webdav | fuse.sshfs) return 0 ;;
    __never)'
# fs_type's mount-table reading gives no type. P6m drives that reading with findmnt stubbed out, on every host; a
# real install reaches it only where there's no findmnt (macOS), so P1 sees the mutant there and not on Linux.
installer_mutant I71 "(P6m) a mount whose path starts with this one's" '  [[ -n "${mp}" ]] || return 0' '  return 0'
installer_mutant I72 "(P6) fs-linux-exfat: refused" '  if [[ "$(uname -s)" == "Darwin" ]]; then use="use a folder on an APFS volume"; else' '  if true; then use="use a folder on an APFS volume"; else'
installer_mutant I73 "(P6) sub-real: refused" '  rc=0; submodules "${dir}" || rc=$?' '  rc=1'
installer_mutant I74 "(P6) sub-gitmodules: refused" '  if [[ -f "${dir}/.gitmodules" ]] && grep' '  if false && [[ -f "${dir}/.gitmodules" ]] && grep'
installer_mutant I75 "(P6) sub-config: refused" '  if [[ -f "${dir}/.git/config" ]] && grep' '  if false && [[ -f "${dir}/.git/config" ]] && grep'
installer_mutant I76 "(P6) sub-modules: refused" '  [[ ! -e "${dir}/.git/modules" ]] || return 0' '  :'
installer_mutant I77 "(P6) sub-gitlink: refused" $'  if grep -q \'^160000 \' <<<"${staged}"; then return 0; fi' '  :'
installer_mutant I78 "(P6) sub-index-unreadable: refused" $'    2) project_refuse "its git index can\'t be read' $'    2) : "its git index can\'t be read'
# fsmonitor off in the sealed helper (sgit), which every git call that reads the folder goes through (#613).
installer_mutant I79 "(P2) nothing in the folder" ' -c core.fsmonitor=false -c credential.helper= -c core.sshCommand=' ' -c credential.helper= -c core.sshCommand='
installer_mutant I80 "(P6) wsl: refused" '  elif in_wsl && [[' '  elif false && [['
installer_mutant I81 "(P6) wsl: a stored folder" '[[ -n "${arg_project}" || -n "$(env_get "${ENV_FILE}" MINDSTONE_PROJECT_DIR)" ]]; then
    fail "${wsl_hold}"' '[[ -n "${arg_project}" ]]; then
    fail "${wsl_hold}"'
installer_mutant I82 "(P1) .env records" '    env_set "${ENV_FILE}" MINDSTONE_PROJECT_ID <<<"${PROJECT_ID}"' '    :'
# Another repository inside the folder, git settings that point into it, the mount table read exactly, a linked home and
# ext4 casefold.
installer_mutant I83 "(P6) nested-dir: refused" '    0) project_refuse "it holds another git repository' '    0) : "it holds another git repository'
installer_mutant I84 "(P6) nested-upper: refused" ' \( -iname .git -exec printf' ' \( -name .git -exec printf'
installer_mutant I85 "(P6) nested-file: refused" ' \( -iname .git -exec printf' ' \( -type d -iname .git -exec printf'
installer_mutant I86 "(P6) nested-deep: refused" '  found="$(find "${dir}" -path' '  found="$(find "${dir}" -maxdepth 2 -path'
installer_mutant I87 "(P6) nested-unreadable: refused" '    printf '"'"'%s'"'"' "${found#"${dir}"/}"; return 0
  fi
  [[ "${rc}" == 0 ]] || return 2' '    printf '"'"'%s'"'"' "${found#"${dir}"/}"; return 0
  fi'
installer_mutant I88 "(P6) cfg-hookspath: refused" $'    0) project_refuse "${why}, which a project folder doesn\'t support yet' $'    0) : "${why}, which a project folder doesn\'t support yet'
installer_mutant I89 "(P6) cfg-husky: refused" '      core.hookspath)' '      core.hookspath-never)'
installer_mutant I90 "(P6) cfg-include: refused" '      include.path | includeif.*.path)' '      includeif.*.path)'
installer_mutant I91 "(P6) cfg-includeif: refused" '      include.path | includeif.*.path)' '      include.path)'
installer_mutant I92 "(P6) cfg-fsmonitor: refused" '      core.fsmonitor | core.sshcommand |' '      core.sshcommand |'
installer_mutant I93 "(P6) cfg-sshcommand: refused" '      core.fsmonitor | core.sshcommand |' '      core.fsmonitor |'
installer_mutant I94 "(P6) cfg-diff-external: refused" 'sequence.editor | diff.external | gpg.program' 'sequence.editor | gpg.program'
installer_mutant I95 "(P6) cfg-filter: refused" 'filter.*.clean | filter.*.smudge | filter.*.process | ' ''
installer_mutant I96 "(P6) cfg-merge: refused" 'diff.*.textconv | merge.*.driver | ' 'diff.*.textconv | '
# The one rule (#613): a link at the last part followed; I97 named the old parent walk's link case.
installer_mutant I97 "(P6) cfg-global-file-link: refused" '    if [[ -L "${out}/${part}" ]]; then' '    if false; then'
# A configuration file is checked twice (#613): each file git would read, before the list, and each file as git
# lists it. Either alone refuses a file in the folder, so I98 takes out both; I130 takes out the first alone (a file not
# made yet, which git doesn't list).
installer_mutant I98 "(P6) cfg-global-file: refused" '      if in_folder "${dir}" "${file}" "${dir}"; then why=' '      if false; then why=' '  done <<<"$(config_files "${dir}")"' '  done <<<""'
installer_mutant I99 "(P6) cfg-unreadable: refused" $'      project_refuse "its git configuration can\'t be read (git config' $'      : "its git configuration can\'t be read (git config'
installer_mutant I100 "(P6) cfg-global-hooks: refused" 'in_folder "${dir}" "${value%/}/pre-commit" "${dir}"' 'in_folder "${dir}" "${value%/}/pre-commit" "$(dirname "${file}")"'
installer_mutant I101 "(P6c) settings that point outside" '    "~/"*) p="${HOME}/${p#"~/"}" ;;' '    "~/"*) p="${base}/${p#"~/"}" ;;'
installer_mutant I102 "(P6) home-link: refused" '    if [[ -n "${real}" && "${real}" != "${h}" ]]; then homes+=("${real}"); fi' '    :'
installer_mutant I103 "(P6m) a mount whose path starts" '        if (length(head) > length(want) && substr(head, length(head) - length(want) + 1) == want) {' '        if (index(head, want) > 0) {'
installer_mutant I104 "(P6m) two lines for the same mount point" '    END { if (n == 1) print tolower(t) }' '    END { print tolower(t) }'
installer_mutant I105 "(P6) fs-casefold: refused" '        0) printf "this folder is on ext4 with casefold' '        0) : "this folder is on ext4 with casefold'
installer_mutant I106 "(P6) fs-casefold-parent: refused" '    a="$(dirname "${a}")"
    here=' '    return 1
    here='
installer_mutant I107 "(P6) fs-casefold-unreadable: refused" '        2) printf "this folder is on ext4, and whether' '        2) : "this folder is on ext4, and whether'
# (I108, fsmonitor off on the configuration listing, is now the helper's: I79 and IS5.)
# A folder git would use as a repository without a .git.
installer_mutant I109 "(P6) nested-bare-refs: refused" ' && printf "%s/HEAD//" "$d"' ''
# Aliases with "!", shell syntax beyond one simple command, and quotes taken out as the shell does.
installer_mutant I110 "(P6) cfg-alias-plain: refused" '        case "${key}" in alias.*) why="git runs an alias' '        case "${key}" in alias-never.*) why="git runs an alias'
installer_mutant I111 "(P6) cfg-shell-list: refused" '        if shell_syntax "${value}"; then why=' '        if false; then why='
installer_mutant I112 "(P6) cfg-quote-join: refused" '      q="${c}"; have=1' '      if [[ -n "${have}" ]]; then word="${w#!}"; [[ -z "${word}" ]] || WORDS+=("${word}"); fi; w=""; have=""'
# The scope split: yours and the system's read for what git runs on its own.
installer_mutant I113 "(P6c) cfg-global-alias-ok" '        case "${key}" in alias.*) [[ -n "${strict}" ]] || continue ;; esac' '        :'
installer_mutant I114 "(P6) cfg-global-hookspath-abs: refused" '    case "${scope}" in system | global) strict="" ;; *) strict=1 ;; esac' '    case "${scope}" in system | global) continue ;; *) strict=1 ;; esac'
# Hooks set in configuration, the SSH signing key command, the interactive diff filter and trailer commands.
installer_mutant I116 "(P6) cfg-hook-command: refused" 'hook.*.command | gpg.ssh' 'gpg.ssh'
installer_mutant I117 "(P6) cfg-gpg-ssh-keycommand: refused" 'gpg.ssh.defaultkeycommand | ' ''
installer_mutant I118 "(P6) cfg-interactive-difffilter: refused" 'interactive.difffilter | ' ''
installer_mutant I119 "(P6) cfg-trailer-cmd: refused" 'trailer.*.cmd | trailer.*.command | ' ''
# Words the shell builds by expansion, $'...' quotes; each kind of shell syntax and quote on its own, so that each can be
# shown to fail.
installer_mutant I120 "(P6) cfg-shell-ifs: refused" '    [[ "${word}" != *'"'"'$'"'"'* || "${word}" =~ ${PLAIN_PARAM_RE} ]] || return 0' '    :'
installer_mutant I121 "(P6) cfg-shell-ansi-c-plain: refused" $'  [[ "$1" != *\'$\'[\\\'\\"]* ]] || return 0' '  :'
installer_mutant I122 "(P6) cfg-shell-subshell: refused" ';&|<>()' ';&|<>'
installer_mutant I123 "(P6) cfg-quote-join-single: refused" $'    elif [[ "${c}" == "\'" || "${c}" == \'"\' ]]; then' $'    elif [[ "${c}" == \'"\' ]]; then'
installer_mutant I124 "(P6) cfg-shell-newline: refused" $'  [[ "$1" != *$\'\\n\'* && "$1" != *$\'\\r\'* ]] || return 0' '  :'
installer_mutant I125 "(P6) cfg-shell-param-default: refused" "SHELL_PARAM_BRACED='[\$][{][A-Za-z_][A-Za-z0-9_]*[}]'" "SHELL_PARAM_BRACED='[\$][{][^}]*[}]'"
# A pipeline in yours or the system's, read a part at a time.
installer_mutant I127 "(P6) cfg-global-pager-pipe-in: refused" '            [[ "${rest}" == *"|"* ]] || break' '            break'
# Hook managers in .git/hooks named at approval, not refused.
installer_mutant I126 "(P6h) hooks-pre-commit" '    [[ "${GIT_HOOK_NAMES}" == *" ${name} "* && -f "${f}" && -x "${f}" ]] || continue' '    continue'
# The one rule for every path the installer trusts (#613), and what it reads.
installer_mutant I129 "(P6) cfg-global-path-program: refused" '    if in_folder "${dir}" "${e}/${name}" "${dir}"; then PATH_ENTRY=' '    if false; then PATH_ENTRY='
installer_mutant I130 "(P6) cfg-global-file-dangling: refused" '  done <<<"$(config_files "${dir}")"' '  done <<<""'
installer_mutant I131 "(P6) cfg-diff-external: refused" '  [[ "$2" == */* && "${2%%/*}" != *=* ]]' '  false'
installer_mutant I132 "(P6c) cfg-global-ssh-controlpath" '  [[ "$2" == */* && "${2%%/*}" != *=* ]]' '  [[ "$2" == */* ]]'
installer_mutant I133 "(P6c) cfg-global-editor-quoted" '      if [[ "${c}" == "${q}" ]]; then q=""; else w+="${c}"; fi' '      if [[ "${c}" == "${q}" ]]; then q=""; elif [[ "${c}" == [[:space:]] ]]; then WORDS+=("${w}"); w=""; else w+="${c}"; fi'
installer_mutant I134 "(P6c) cfg-global-credential-args" 'PLAIN_PARAM_RE="^(${SHELL_PARAM_BRACED}|[$][A-Za-z_][A-Za-z0-9_]*|${SHELL_PARAM_SPECIAL})' 'PLAIN_PARAM_RE="^(${SHELL_PARAM_BRACED}|[$][A-Za-z_][A-Za-z0-9_]*'
installer_mutant I135 "(P6c) cfg-global-credential-helper" '|| prefix="git-credential-" ;;' '|| prefix="" ;;'
installer_mutant I136 "(P6) hooks-link: refused" '    if in_folder "${dir}" "${hooks}${a:+/${a}}" "${dir}"; then' '    if false; then'
installer_mutant I137 "(P6h) hooks-global-hookspath" '  rc=0; notices="$(hook_notices "${dir}" "${hooks}")" || rc=$?' '  rc=0; notices="$(hook_notices "${dir}")" || rc=$?'
installer_mutant I138 "(P6h) hooks-npm-pre-commit" '    for manager in pre-commit lefthook husky lint-staged pre-commit-npm yorkie captainhook hk; do' '    for manager in pre-commit lefthook husky lint-staged; do'
installer_mutant I139 "(P6h) hooks-exec-script" '    done <<<"$(hook_runs "${dir}" "${content}")"' '    done <<<""'
installer_mutant I140 "(P6h) hooks-lfs-only" 'then echo lfs; return 0; fi' 'then :; fi'
installer_mutant I141 "(P6h) hooks-plain" '    [[ -n "${found}" ]] || lines+="14"' '    [[ -n "x" ]] || lines+="14"'
installer_mutant I147 "(P6) cfg-worktree-file-link: refused" $'printf \'local\\t%s\\nworktree\\t%s\\n\' "${dir}/.git/config" "${dir}/.git/config.worktree"' $'printf \'local\\t%s\\n\' "${dir}/.git/config"'
# Hand mutants that survived on earlier code: the pager pipeline's parts, the worktree scope, pre-commit's --config, the
# locale quote and a bare repository's HEAD as a link.
installer_mutant I142 "(P6) cfg-global-pager-pipe-unchecked: refused" '            if [[ -z "${part//[[:space:]]/}" ]] || shell_syntax "${part}"; then why=' '            if [[ -z "${part//[[:space:]]/}" ]]; then why='
installer_mutant I143 "(P6) cfg-worktree-alias: refused" '    case "${scope}" in system | global) strict="" ;; *) strict=1 ;; esac' '    case "${scope}" in system | global | worktree) strict="" ;; *) strict=1 ;; esac'
installer_mutant I144 "(P6h) hooks-pre-commit-config" '          file="${file#--config=}"; file="${file:-.pre-commit-config.yaml}" ;;' '          file=.pre-commit-config.yaml ;;'
installer_mutant I145 "(P6) cfg-shell-locale-quote: refused" $'  [[ "$1" != *\'$\'[\\\'\\"]* ]] || return 0' $'  [[ "$1" != *\'$\'[\\\']* ]] || return 0'
installer_mutant I146 "(P6) nested-bare-head-link: refused" '{ [ -e "$d/HEAD" ] || [ -L "$d/HEAD" ]; }' '[ -e "$d/HEAD" ]'
# The case-insensitive probe: on such a folder (the macOS default) taking it out must fail; on a case-sensitive one,
# forcing it on must.
PROBE="${T}/probe"; mkdir -p "${PROBE}/.git"
CASELESS_HERE=""
if [[ -e "${PROBE}/.GIT" && "${PROBE}/.GIT" -ef "${PROBE}/.git" ]]; then
  CASELESS_HERE=1
  installer_mutant I46 "(P1) a case-insensitive folder" '  if [[ -e "${dir}/.GIT" && "${dir}/.GIT" -ef "${dir}/.git" ]]; then PROJECT_CASELESS=1; fi' '  :'
else
  # Only a case-sensitive folder can hold a spelling of .git that stat can't follow (a link loop).
  server_mutant S31 "(C12) spelling-unreadable" '      if (error?.code === "ENOENT" || error?.code === "ENOTDIR") continue;' '      continue;'
  # Only a case-sensitive folder has a spelling of .git that is another name (#618): the mount table's entry there isn't
  # .git's mount.
  server_mutant S87 "(C12) git-variant-case-sensitive:" '    if (mountPath === gitPath) {' '    if (true) {'
  # A spelling the folder lists as a name of its own (here a link to .git) isn't .git's mount, even with .git's device
  # and inode: only a case-sensitive folder lists one.
  server_mutant S89 "(C12) git-variant-case-sensitive-link:" '    if (listed.has(basename(mountPath))) continue;' '    if (false) continue;'
  installer_mutant I46 "(P1) a case-sensitive folder" '  if [[ -e "${dir}/.GIT" && "${dir}/.GIT" -ef "${dir}/.git" ]]; then PROJECT_CASELESS=1; fi' '  PROJECT_CASELESS=1'
fi
# Real names, which only a case-insensitive disk can tell from the names given.
if [[ -n "${CASELESS_HERE}" ]]; then
  installer_mutant I56 "(P6) case-library: refused" '    dir="$(realpath "${dir}" 2>/dev/null)" || project_refuse' '    true || project_refuse'
  # Identity, not text: another path to a home (which realpath keeps), or another case of the install folder, is the same
  # folder. (Another case of a home is now also caught by the home's real name, added for a home that is a link.)
  installer_mutant I57 "(P6) home-other-path-itself: refused" '    if is_or_under "${home}" "${dir}"; then' '    if [[ "${dir}" == "${home}" || "${home}/" == "${dir}/"* ]]; then'
  installer_mutant I58 "(P6) case-install:" '  if is_or_under "${dir}" "${INSTALL_DIR}" && [[ -z "${in_workspaces}" ]]; then' '  if [[ "${dir}" == "${INSTALL_DIR}/"* && -z "${in_workspaces}" ]]; then'
  installer_mutant I62 "(P6) case-install-contains" '  if is_or_under "${INSTALL_DIR}" "${dir}"; then' '  if [[ "${INSTALL_DIR}" == "${dir}" || "${INSTALL_DIR}/" == "${dir}/"* ]]; then'
  installer_mutant I63 "(P6) home-other-path-hidden: refused" '"$(dirname "${a}")" -ef "${home}"' '"$(dirname "${a}")" == "${home}"'
  installer_mutant I64 "(P6) home-other-path-library: refused" 'is_or_under "${dir}" "${home}/Library"; then' 'inside_or_at "${dir}" "${home}/Library"; then'
  # Names looked up as git looks them up: matched by name instead (ASCII case only), objectſ is missed.
  # The one rule's identity test (#613): the folder named in another case is the folder.
  installer_mutant I128 "(P6) cfg-hookspath-case: refused" '    if [[ "${out:-/}" -ef "${dir}" && "${part}" != .git' '    if [[ "${out:-/}" == "${dir}" && "${part}" != .git'
  server_mutant S72 "(C17) hookspath-case: a write" '    if (part !== ".git" && sameFile(await statOrNone(out || "/"), project)' '    if (part !== ".git" && (out || "/") === PROJECT_DIR'
  installer_mutant I115 "(P6) nested-bare-long-s: refused" '{ [ -e "$d/refs" ] || [ -e "$d/objects" ] || [ -e "$d/commondir" ]; }' '[ -n "$(find "$d" -mindepth 1 -maxdepth 1 \( -iname refs -o -iname objects -o -iname commondir \) -print)" ]'
fi
installer_mutant I47 "(P9) a folder another account owns" '    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_UID <<<"${PROJECT_UID}"' '    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_UID <<<"1000"'
# Links not followed at all: neither cd -P nor realpath (each alone would still follow them).
installer_mutant I48 "(P1) .env holds the resolved folder" '  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || project_refuse' '  dir="$(cd "${given}" 2>/dev/null && pwd -L)" || project_refuse' '    dir="$(realpath "${dir}" 2>/dev/null)" || project_refuse "its real name' '    true || project_refuse "its real name'
installer_mutant I49 "(P13) MINDSTONE_PROJECT_DIR in the shell" '  [[ -z "${arg_project}" || "${no_project}" == 0 ]] || fail' '  [[ -n "${arg_project}" || "${no_project}" == 1 ]] || arg_project="${MINDSTONE_PROJECT_DIR:-}"
  [[ -z "${arg_project}" || "${no_project}" == 0 ]] || fail'
# A stop after the fetch and before the build (#612's put-back) brings the project files back too.
installer_mutant I150 "(P16) no folder: .env" 'ROLLBACK_FILES=(compose.yml librechat.yaml console.env.example compose.project.yml compose.project-caseless.yml compose.agent-sandboxes.yml)' 'ROLLBACK_FILES=(compose.yml librechat.yaml console.env.example compose.agent-sandboxes.yml)'
# --no-project leaves the stored folder as it was (P7): a copy that writes into it must fail the row.
installer_mutant I153 "(P7) --no-project never touches the folder" '  if [[ "${no_project}" == "1" ]]; then
    PROJECT_DIR=""' '  if [[ "${no_project}" == "1" ]]; then
    PROJECT_DIR=""; d="$(env_get "${ENV_FILE}" MINDSTONE_PROJECT_DIR)"; [[ ! -d "${d}" ]] || : >"${d}/.touched"'
# The folder's device and inode that can't be read: a refusal naming it, not a stop without a reason.
installer_mutant I154 "(P6) ino-unreadable: refused" ' || project_refuse "its device and inode can'"'"'t be read"' ''
# A --no-project run whose compose calls keep the project folder's files (#396: the fresh-install read of the gateway's
# image runs dc before the files step removes them).
installer_mutant I155 "(P7) and the compose calls no longer carry it" '  [[ "${no_project}" != 1 ]] || DC_NO_PROJECT=1' '  :'
# A git that can't say its version (P17): each read of it falls back to no version, or the run stops without a reason.
installer_mutant I151 "(P17) git-no-version:" "\\3/p')\" || v=\"\"" "\\3/p')\""
installer_mutant I152 "(P6) cfg-unreadable-no-version: refused" "\\2/p')\" || a=\"\"" "\\2/p')\""

# The loop of links (40 hops fail closed) and an option's NAME=value read by its value (I148, I149, below).
# The warning that git before 2.44 ignores GIT_NO_LAZY_FETCH (a warning, not a refusal).
installer_mutant IW1 "(P14) git-2.40.0:" '  [[ -z "${MINDSTONE_SOURCE}${CONSOLE_SOURCE}" ]] || git_lazy_fetch_warning' '  :'
# Its version rule, from git's source: each boundary.
installer_mutant IW2 "(P14) git-2.44.0:" '  (( ma < 2 || ( ma == 2 && mi < 45 ) )) || return 0' '  (( ma < 2 || ( ma == 2 && mi < 44 ) )) || return 0'
installer_mutant IW3 "(P14) git-2.44.1:" ' 2.44) min=1 ;;' ' 2.44) min=2 ;;'
installer_mutant IW4 "(P14) git-2.40.2:" ' 2.40) min=2 ;;' ' 2.40) min=3 ;;'
installer_mutant IW5 "(P14) git-2.40.0-windows:" '([0-9]+)\.([0-9]+)\.([0-9]+).*/\1 \2 \3/p' '([0-9]+)\.([0-9]+)\.([0-9]+)$/\1 \2 \3/p'
installer_mutant I148 "(P6) cfg-global-file-loop: refused" '      if (( hops > 40 )); then IN_FOLDER_HIT="${out}/${part}"; return 0; fi' '      if (( hops > 40 )); then return 1; fi'
installer_mutant I149 "(P6) cfg-global-ssh-option-value: refused" '        [[ "${word}" == *=* ]] || break' '        break'

# === The sealed git sink: each setting of the seal (#613) ============================================================
seal_installer_mutant IS1 "(Z) installer: confighook in system" ' GIT_CONFIG_NOSYSTEM=1 GIT_TEMPLATE_DIR=' ' GIT_TEMPLATE_DIR='
seal_installer_mutant IS2 "(Z) installer: confighook in global" ' GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1' ' GIT_CONFIG_NOSYSTEM=1'
seal_installer_mutant IS3 "(Z) installer: envtemplate in env" ' GIT_TEMPLATE_DIR= GIT_TERMINAL_PROMPT=0' ' GIT_TERMINAL_PROMPT=0'
seal_installer_mutant IS4 "(Z) installer: hooklink in hooks" ' git -c core.hooksPath=/dev/null -c core.fsmonitor=false' ' git -c core.fsmonitor=false'
seal_installer_mutant IS5 "(Z) installer: fsmonitor in local" ' -c core.fsmonitor=false -c credential.helper= -c core.sshCommand=' ' -c credential.helper= -c core.sshCommand='
seal_installer_mutant IS6 "(Z) installer: credhelper in local" ' -c credential.helper= -c core.sshCommand=' ' -c core.sshCommand='
seal_installer_mutant IS7 "(Z) installer: sshF in local" ' -c core.sshCommand= -c protocol.ext.allow=never' ' -c protocol.ext.allow=never'
seal_installer_mutant IS8 "(Z) installer: envssh in env" ' -u GIT_SSH_COMMAND -u GIT_PROXY_COMMAND' ' -u GIT_PROXY_COMMAND'
# GIT_PROXY_COMMAND from the environment.
seal_installer_mutant IS21 "(Z) installer: envproxy in env" ' -u GIT_PROXY_COMMAND GIT_CONFIG_GLOBAL=/dev/null' ' GIT_CONFIG_GLOBAL=/dev/null'
# GIT_ALLOW_PROTOCOL from the environment, which git takes before protocol.ext.allow.
seal_installer_mutant IS22 "(Z) installer: envallowproto in env" ' -u GIT_CEILING_DIRECTORIES -u GIT_ALLOW_PROTOCOL' ' -u GIT_CEILING_DIRECTORIES'
seal_installer_mutant IS9 "(Z) installer: envconfig in env" ' -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_SSH_COMMAND' ' -u GIT_CONFIG_PARAMETERS -u GIT_SSH_COMMAND'
seal_installer_mutant IS10 "(Z) installer: askpass in local" ' GIT_ASKPASS= GIT_NO_LAZY_FETCH=1' ' GIT_NO_LAZY_FETCH=1'
seal_installer_mutant IS11 "(Z) installer: pager in local" ' GIT_PAGER=cat git -c' ' git -c'
seal_installer_mutant IS12 "(Z) installer: ext in local" ' -c protocol.ext.allow=never "$@" ); }' ' "$@" ); }'
seal_installer_mutant IS13 "(Z) installer: gitproxy in local" 'sgit() { ( cd / && exec env' 'sgit() { ( exec env'
seal_installer_mutant IS14 "(F) submodules: found on a repository another user owns" 'staged="$(sgit -C "${dir}" -c safe.directory="${dir}" ls-files --stage' 'staged="$(sgit -C "${dir}" ls-files --stage'
seal_installer_mutant IS15 "(F) describe_source: shown on a repository another user owns" 'commit="$(sgit -C "$1" -c safe.directory="$1" rev-parse' 'commit="$(sgit -C "$1" rev-parse'
# describe_source asking git about changes again: git status (contents compared through a clean filter) and git
# diff-index (a file dated past the index's own date compared the same way).
seal_installer_mutant IS16 "(Z) installer: filter in local" $'    printf \'%s (local checkout at %s)\' "$1" "${commit}"' $'    sgit -C "$1" -c safe.directory="$1" status --porcelain >/dev/null 2>&1; printf \'%s (local checkout at %s)\' "$1" "${commit}"'
seal_installer_mutant IS17 "(Z) installer: filterfuture in local" $'    printf \'%s (local checkout at %s)\' "$1" "${commit}"' $'    sgit -C "$1" -c safe.directory="$1" diff-index --quiet HEAD -- >/dev/null 2>&1; printf \'%s (local checkout at %s)\' "$1" "${commit}"'
# A partial clone's missing objects fetched, git's own folder from the environment, and settings given in
# GIT_CONFIG_PARAMETERS alone.
seal_installer_mutant IS18 "(Z) installer: partialclone in local" ' GIT_NO_LAZY_FETCH=1 GIT_PAGER=cat' ' GIT_PAGER=cat'
seal_installer_mutant IS19 "(Z) installer: envexecpath in env" ' -u GIT_EXEC_PATH -u GIT_CONFIG ' ' -u GIT_CONFIG '
seal_installer_mutant IS20 "(Z) installer: envparams in env" ' -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_SSH_COMMAND' ' -u GIT_CONFIG_COUNT -u GIT_SSH_COMMAND'
# install.sh's copy of sgit, which must be install-stack.sh's.
seal_native_mutant IN1 "(A) install.sh runs git through the same sealed sgit" ' git -c core.hooksPath=/dev/null -c core.fsmonitor=false' ' git -c core.fsmonitor=false'
seal_server_mutant SS1 "(Z) server: confighook in system" '  GIT_CONFIG_NOSYSTEM: "1",
' ''
seal_server_mutant SS2 "(Z) server: confighook in global" '  GIT_CONFIG_GLOBAL: "/dev/null",
' ''
seal_server_mutant SS3 "(Z) server: envtemplate in env" '  GIT_TEMPLATE_DIR: "",
' ''
seal_server_mutant SS4 "(Z) server: hooklink in hooks" '"-c", "core.hooksPath=/dev/null", ' ''
seal_server_mutant SS5 "(Z) server: fsmonitor in local" '"-c", "core.fsmonitor=false", ' ''
seal_server_mutant SS6 "(Z) server: credhelper in local" '"-c", "credential.helper=", ' ''
seal_server_mutant SS7 "(Z) server: sshF in local" '"-c", "core.sshCommand=", ' ''
seal_server_mutant SS8 "(Z) server: envssh in env" '  delete env.GIT_SSH_COMMAND;
' ''
seal_server_mutant SS9 "(Z) server: envconfig in env" '"GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"]' '"GIT_CONFIG", "GIT_CONFIG_PARAMETERS"]'
seal_server_mutant SS14 "(Z) server: envparams in env" '"GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"]' '"GIT_CONFIG", "GIT_CONFIG_COUNT"]'
seal_server_mutant SS12 "(Z) server: partialclone in local" '  GIT_NO_LAZY_FETCH: "1",
' ''
seal_server_mutant SS15 "(Z) server: envproxy in env" '  delete env.GIT_PROXY_COMMAND;
' ''
seal_server_mutant SS16 "(Z) server: envallowproto in env" '"GIT_CEILING_DIRECTORIES", "GIT_ALLOW_PROTOCOL", ' '"GIT_CEILING_DIRECTORIES", '
seal_server_mutant SS13 "(Z) server: envexecpath in env" '"GIT_NAMESPACE", "GIT_EXEC_PATH", ' '"GIT_NAMESPACE", '
seal_server_mutant SS10 "(Z) server: askpass in local" '  GIT_ASKPASS: "",
' ''
seal_server_mutant SS11 "(Z) server: ext in local" ', "-c", "protocol.ext.allow=never"]' ']'

# === sandbox/server.mjs: the confinement and project mode ============================================================
server_mutant S1 "(C2) write" 'async function confineWrite(path) {
  if (!PROJECT_DIR) {' 'async function confineWrite(path) {
  return;
  if (!PROJECT_DIR) {'
server_mutant S2 "(C5) write" '    real = await realpath(existing);' '    real = normalize(existing);'
server_mutant S3 "(C5) write" 'async function resolveForWrite(path) {' 'async function resolveForWrite(path) {
  try { return await realpath(path); } catch { return path; }'
server_mutant S4 "(C3b) write" 'const inside = (path, root) => path === root || path.startsWith(`${root}/`);' 'const inside = (path, root) => path === root || path.startsWith(root);'
server_mutant S5 "(C3) write" '    state.roots = [await realpath(PROJECT_DIR), await realpath(SCRATCH_DIR), await realpath(TMP_DIR)];' '    state.roots = [await realpath(PROJECT_DIR), await realpath(SCRATCH_DIR), await realpath(TMP_DIR), await realpath(WORKSPACE)];'
server_mutant S6 "(C8) write" '  if (inside(resolved, project) && resolved.slice(project.length).split("/").some(isDotGitName)) {' '  if (false) {'
server_mutant S7 "(C8f) write" '  name = name.replace(/[. ]+$/, "").toUpperCase().toLowerCase();' '  name = name.replace(/[. ]+$/, "");'
server_mutant S8 "(C8g) write" '  let name = String(segment).replace(IGNORABLE, "").normalize("NFKC");' '  let name = String(segment).normalize("NFKC");'
server_mutant S9 "(C8h) write" '  name = name.replace(/[. ]+$/, "").toUpperCase().toLowerCase();' '  name = name.toUpperCase().toLowerCase();'
server_mutant S10 "(C8i) write" '  return name === ".git" || /^git~[0-9]+$/.test(name);' '  return name === ".git";'
server_mutant S11 "(C7) write" "    throw refusal(403, \"EOUTSIDE\", \`sandbox confinement: \${path} can't be resolved" "    real = existing; if (false) throw refusal(403, \"EOUTSIDE\", \`sandbox confinement: \${path} can't be resolved"
server_mutant S12 "(C2) exec" '  try {
    await confineWrite(cwd);' '  try {'
server_mutant S13 "(C11) a write to /workspace/project" '    if (inside(path, RESERVED_PROJECT)) throw refusal(503, "ENOPROJECT"' '    if (false) throw refusal(503, "ENOPROJECT"'
server_mutant S14 "(C10) HOME" 'const HOME_DIR = PROJECT_DIR ? SCRATCH_DIR : WORKSPACE;' 'const HOME_DIR = WORKSPACE;'
server_mutant S15 "(C10) a long output" '  const logDir = join(HOME_DIR, ".mindstone", "output");' '  const logDir = join(PROJECT_DIR || WORKSPACE, ".mindstone", "output");'
server_mutant S16 "(C10) HOME" '  ...(PROJECT_DIR ? { GIT_OPTIONAL_LOCKS: "0" } : {}),' ''
server_mutant S17 "(C12) no-project" '  state.mounted = mounts.has(PROJECT_DIR);' '  state.mounted = true;'
server_mutant S18 "(C12) git-rw" '  const writableMount = gitMounts.find((path) => !mounts.get(path).includes("ro"));' '  const writableMount = undefined;'
# The .git mount named by another spelling on a case-insensitive folder (the colima host, #618): found at any spelling
# that is the same folder as .git, and read-only at every spelling.
server_mutant S86 "(C12) git-variant-upper:" '  const gitMounts = GIT_SPELLINGS.map((spelling) => join(PROJECT_DIR, spelling)).filter((path) => mounts.has(path));' '  const gitMounts = [gitPath].filter((path) => mounts.has(path));'
server_mutant S88 "(C12) git-variant-rw:" '  const writableMount = gitMounts.find((path) => !mounts.get(path).includes("ro"));' '  const writableMount = [gitPath].filter((path) => mounts.has(path)).find((path) => !mounts.get(path).includes("ro"));'
server_mutant S19 "(C12) git-writable" '  for (const spelling of GIT_SPELLINGS) {' '  for (const spelling of []) {'
server_mutant S20 "(C13) as uid 0" 'if (typeof process.getuid === "function" && (process.getuid() === 0 || process.getgid() === 0 || process.getgroups().includes(0))) {' 'if (typeof process.getuid === "function" && (process.getgid() === 0 || process.getgroups().includes(0))) {'
server_mutant S21 "(C13) as gid 0" 'process.getuid() === 0 || process.getgid() === 0 || process.getgroups().includes(0)' 'process.getuid() === 0 || process.getgroups().includes(0)'
server_mutant S22 "(C13) as groups 0" ' || process.getgroups().includes(0))) {' ')) {'
server_mutant S23 "(C12) no-project: a command" '  if (state.problem) throw refusal(503, "ENOPROJECT"' '  if (false) throw refusal(503, "ENOPROJECT"'
# A submodule in the project stops writes and commands, however it is marked.
server_mutant S24 "(C15) gitmodules: a write" '  if (submodule) {' '  if (false) {'
server_mutant S25 "(C15) gitmodules: a write" '  if (gitmodules !== undefined && SUBMODULE_SECTION.test(gitmodules)) return ".gitmodules";' ''
server_mutant S26 "(C15) config: a write" '  if (config !== undefined && SUBMODULE_SECTION.test(config)) return "a [submodule] section in .git/config";' ''
server_mutant S27 "(C15) modules: a write" '    return ".git/modules";' '    void 0;'
server_mutant S28 "(C15) gitlink: a write" '  if (await indexHasGitlink()) return "a submodule in the index";' ''
# (S29 and S30 broke the hand-written index parser, which git itself now replaces: split and SHA-256 indexes are legs.)
server_mutant S32 "(C15) /v1/project gives" '          identity = { dev: String(info.dev), ino: String(info.ino) };' ''
# The index read through git, another repository inside the project, git settings that point into it, and commands
# already running when one of those appears.
server_mutant S33 "(C15) git-fails: git that can't read the index" "  if (!answer.ok) throw new Error(\`git can't read the index: \${answer.why}\`);" '  if (!answer.ok) return false;'
server_mutant S34 "(C16) nested-dir: a write" '  if (nested) {' '  if (false) {'
server_mutant S35 "(C16) nested-upper: a write" '          if (isDotGitName(entry.name)) return {' '          if (entry.name === ".git") return {'
server_mutant S36 "(C16) nested-file: a write" '          if (isDotGitName(entry.name)) return {' '          if (isDotGitName(entry.name) && entry.isDirectory()) return {'
server_mutant S37 "(C16) nested-deep: a write" '          if (entry.isDirectory()) next.push(path);' '          if (entry.isDirectory() && dir === PROJECT_DIR) next.push(path);'
server_mutant S38 "(C16) nested-unreadable: a write" "          throw new Error(\`\${dir} can't be read (\${error?.code ?? \"error\"})\`);" '          return [dir, []];'
server_mutant S39 "(C17) hookspath: a write" '  if (config) {' '  if (false) {'
server_mutant S40 "(C17) husky: a write" '    if (key === "core.hookspath") {' '    if (key === "core.hookspath-never") {'
server_mutant S41 "(C17) include: a write" '    } else if (key === "include.path" || /^includeif\..+\.path$/.test(key)) {' '    } else if (/^includeif\..+\.path$/.test(key)) {'
server_mutant S42 "(C17) includeif: a write" '    } else if (key === "include.path" || /^includeif\..+\.path$/.test(key)) {' '    } else if (key === "include.path") {'
server_mutant S43 "(C17) fsmonitor: a write" 'core\.(fsmonitor|sshcommand|' 'core\.(sshcommand|'
server_mutant S44 "(C17) sshcommand: a write" 'core\.(fsmonitor|sshcommand|' 'core\.(fsmonitor|'
server_mutant S45 "(C17) diff-external: a write" '|diff\.external|' '|'
server_mutant S46 "(C17) filter: a write" '|filter\..+\.(clean|smudge|process)|' '|'
server_mutant S47 "(C17) merge: a write" '|merge\..+\.driver|' '|'
server_mutant S48 "(C17) hookspath-host: a write" '  if (lower === host || lower.startsWith(`${host}/`)) return' '  if (false) return'
server_mutant S49 "(C17) hookspath-tilde: a write" '    if (!PROJECT_HOST_DIR) return false;
    // "." and ".." folded' '    return false;
    // "." and ".." folded'
# The one rule (#613): a link followed where the server can see it; S50 named the old parent walk's link case.
server_mutant S50 "(C17) fsmonitor-git-link: a write" '    if (info?.isSymbolicLink()) {' '    if (false) {'
server_mutant S51 "(C17) config-fails: git that can't list" '  if (!answer.ok) return { why:' '  if (!answer.ok) return undefined; if (false) return { why:'
server_mutant S52 "(C17) outside: settings that point outside" '  return word.includes("/") && !first.includes("=");' '  return true;'
server_mutant S53 "(C18) a running command is stopped" '        if (problem) for (const child of running) child.stopFor?.(problem);' '        void problem;'
# A folder git would use as a repository without a .git.
server_mutant S54 "(C16) nested-bare-refs: a write" '        if (head && parts && dir !== PROJECT_DIR) return' '        if (false) return'
# The scan's width: a level of more than 32 folders is read whole.
server_mutant S55 "(C16) nested-wide: a write" '    for (let i = 0; i < level.length; i += 32) {' '    for (let i = 0; i < Math.min(level.length, 32); i += 32) {'
# The worktree's configuration file read as host git reads it.
server_mutant S56 "(C17) worktree-config: a write" '  const answer = await gitRead(["config", "--includes",' '  const answer = await gitRead(["config", "--local", "--includes",'
# Aliases with "!", shell syntax beyond one simple command, and quotes taken out as the shell does.
server_mutant S57 "(C17) alias-plain: a write" '        return { why: `git runs an alias through the shell' '        if (false) return { why: `git runs an alias through the shell'
server_mutant S58 "(C17) shell-list: a write" '      if (shellSyntax(value)) return' '      if (false) return'
server_mutant S59 "(C17) quote-join: a write" '      quote = c;
      have = true;' '      if (have) words.push(word);
      word = "";
      have = false;'
# Names folded as APFS folds them.
server_mutant S60 "(C16) nested-bare-long-s: a write" '          const folded = entry.name.normalize("NFKC").toLowerCase();' '          const folded = entry.name.toLowerCase();'
# Hooks set in configuration, the SSH signing key command, the interactive diff filter and trailer commands.
server_mutant S61 "(C17) hook-command: a write" '|hook\..+\.command|' '|'
server_mutant S62 "(C17) gpg-ssh-keycommand: a write" '|gpg\.ssh\.defaultkeycommand|' '|'
server_mutant S63 "(C17) interactive-difffilter: a write" '|interactive\.difffilter|' '|'
server_mutant S64 "(C17) trailer-cmd: a write" '|trailer\..+\.(cmd|command)|' '|'
# Words the shell builds by expansion, $'...' quotes; each kind of shell syntax and quote on its own, so that each can be
# shown to fail.
server_mutant S65 "(C17) shell-ifs: a write" '  commandWords(value).some((word) => word.includes("$") && !PLAIN_PARAM.test(word));' '  false;'
server_mutant S66 "(C17) shell-ansi-c-plain: a write" $'  /\\$[\'"]/.test(value) ||' '  false ||'
server_mutant S67 "(C17) shell-subshell: a write" '<>()`' '<>'
server_mutant S68 "(C17) quote-join-single: a write" $'    } else if (c === "\'" || c === \'"\') {' $'    } else if (c === \'"\') {'
server_mutant S69 "(C17) shell-param-default: a write" 'const PARAM_BRACED = /\$\{[A-Za-z_][A-Za-z0-9_]*\}/;' 'const PARAM_BRACED = /\$\{[^}]*\}/;'
# An alias is a shell command only when "!" is its first character, as git and the installer read it.
server_mutant S70 "(C19) parity alias-leading-space" '        if (!value.startsWith("!")) continue;' '        if (!value.trimStart().startsWith("!")) continue;'
# Hook managers in .git/hooks named in /v1/project, not refused.
server_mutant S71 "(C20) hooks-pre-commit" '    const managers = await hookManagersOf(content, name);' '    const managers = [];'
# The one rule where the server can see the path, its hook refusal and notices (#613).
server_mutant S74 "(C17) worktree-file-link: a write" '  for (const [scope, name] of [["local", "config"], ["worktree", "config.worktree"]]) {' '  for (const [scope, name] of []) {'
server_mutant S75 "(C21) hooks-link: a write" '    if (hit) return `git runs its hooks from the folder' '    if (false) return `git runs its hooks from the folder'
server_mutant S76 "(C20) hooks-npm-pre-commit" $'  if (content.includes("require.resolve(\'pre-commit\')")' '  if (false'
server_mutant S77 "(C20) hooks-exec-script" '    const runs = await hookRuns(content);' '    const runs = [];'
server_mutant S78 "(C19) parity credential-args" '|\\$[@*#?0-9]|\\$\\{[@*#?0-9]\\})$`);' ')$`);'
server_mutant S79 "(C19) parity ssh-controlpath" '  return word.includes("/") && !first.includes("=");' '  return word.includes("/");'
server_mutant S80 "(C19) parity editor-quoted" '      if (c === quote) quote = "";
      else word += c;' '      if (c === quote) quote = "";
      else if (/\s/.test(c)) { words.push(word); word = ""; }
      else word += c;'
# Host paths with "//", "/./" or "x/..", and "~/./", mapped into the mount.
server_mutant S81 "(C17) hookspath-host-doubleslash: a write" '  const folded = posix.normalize(path);' '  const folded = path;'
server_mutant S83 "(C17) hookspath-tilde-dot: a write" '    const rest = posix.normalize(path.slice(2) || ".").split("/").filter((part) => part && part !== ".");' '    const rest = path.slice(2).split("/").filter(Boolean);'
# The loop of links (40 hops fail closed) and an option's NAME=value read by its value.
server_mutant S82 "(C21) hooks-link-loop: a write" '      if (++links.hops > 40) return at;' '      if (++links.hops > 40) return false;'
# The stricter of a host path's two readings wins.
server_mutant S85 "(C17) include-host-link-dotdot: a write" '  return mapped !== folded && mapped !== raw ? [raw, mapped] : [raw];' '  return mapped !== folded ? [mapped] : [raw];'
server_mutant S84 "(C17) ssh-option-value: a write" '        const candidates = word.includes("=") ? [word, word.slice(word.indexOf("=") + 1)] : [word];' '        const candidates = [word];'
# A hand mutant that survived on earlier code: the server's $"..." test.
server_mutant S73 "(C17) shell-locale-quote: a write" $'  /\\$[\'"]/.test(value) ||' $'  /\\$[\']/.test(value) ||'

# === The gateway's sandbox tools: working folder, home, and where project mode comes from ============================
source_mutant G1 confinement "(G2) every session key" packages/mindstone-gateway/src/sandbox-tools.ts '  const cwd = input.sandbox.project ? roots.project : sandboxWorkdirForSession(input.sessionKey);' '  const cwd = sandboxWorkdirForSession(input.sessionKey);'
source_mutant G2 confinement "(G1) with a project, \`~\` in a file tool is /scratch" packages/mindstone-gateway/src/sandbox-tools.ts '  const home = input.sandbox.project ? roots.scratch : SANDBOX_WORKSPACE_ROOT;' '  const home = SANDBOX_WORKSPACE_ROOT;'
source_mutant G3 confinement "(G2) without it there is no project" packages/mindstone-gateway/src/index.ts '    ...(env.MINDSTONE_PROJECT_DIR ? { project: true as const } : {}),' '    ...(env.MINDSTONE_PROJECT_DIR || (config?.sandbox as { project?: unknown } | undefined)?.project ? { project: true as const } : {}),'
# The gateway's project view carries the sandbox's hook managers.
source_mutant G5 confinement "(G5) the gateway's project view names the hook managers" packages/mindstone-gateway/src/index.ts '...(result.hookManagers !== undefined ? { hookManagers: result.hookManagers } : {})' '...({})'
source_mutant G4 confinement "(G3) the tools are told the folder is the developer's" packages/mindstone-gateway/src/sandbox-tools.ts '  const toolNote = input.sandbox.project ? projectNote(note, roots) : note;' '  const toolNote = note;'

# === The entrypoint: the sandbox token readable through the gateway's group ==========================================
source_mutant E1 stack "640" scripts/docker-gateway-entrypoint.sh '    for (const [target, mode] of [[tokenDir, 0o750], [sandboxTokenFile, 0o640]]) {' '    for (const [target, mode] of [[tokenDir, 0o700], [sandboxTokenFile, 0o600]]) {'
# Only where this user has a second group to put the token in.
if [[ "$(id -G | wc -w | tr -d ' ')" -gt 1 ]]; then
  source_mutant E2 stack "gateway's group again" scripts/docker-gateway-entrypoint.sh $'    for (const [target, mode] of [[tokenDir, 0o750], [sandboxTokenFile, 0o640]]) {\n      if (fs.statSync(target).gid !== gid) fs.chownSync(target, -1, gid);' $'    for (const [target, mode] of [[tokenDir, 0o750], [sandboxTokenFile, 0o640]]) {\n      void gid;'
fi

# === The doctor: the project lines' severity ==========================================================================
source_mutant D1 doctor "(D2) set but not mounted" packages/mindstone-core/src/doctor/doctor.ts '        check(checks, "fail", "sandbox.project", `A project folder is set (${projectDir}) but the sandbox' '        check(checks, "pass", "sandbox.project", `A project folder is set (${projectDir}) but the sandbox'
source_mutant D2 doctor "(D3) mounted with a problem" packages/mindstone-core/src/doctor/doctor.ts '      } else if (result.problem || !result.mounted || !result.gitReadOnly) {' '      } else if (result.problem !== result.problem) {'
source_mutant D4 doctor "(D8) another folder at the approved path" packages/mindstone-core/src/doctor/doctor.ts '  return match[1] !== result.dev || match[2] !== result.ino;' '  return false;'
# The doctor's warning for each hook manager in .git/hooks.
source_mutant D5 doctor "(D9) a hook manager in .git/hooks" packages/mindstone-core/src/doctor/doctor.ts '      for (const [i, hooks] of (result.hookManagers ?? []).entries()) {' '      for (const [i, hooks] of (result.hookManagers ?? []).slice(0, 0).entries()) {'
source_mutant D3 doctor "(D6) a sandbox that doesn't answer" packages/mindstone-core/src/doctor/doctor.ts '        check(checks, "warn", "sandbox.project", `A project folder is set (${projectDir}), but whether the sandbox has it mounted can'"'"'t be checked`, result.error);' '        check(checks, "pass", "sandbox.project", `A project folder is set (${projectDir}), but whether the sandbox has it mounted can'"'"'t be checked`, result.error);'

if anchors_only; then anchors_finish project-folder "exactly once"; fi
drain
expect="${MUTATION_EXPECT:-}"
[[ -n "${expect}" || -n "${ONLY:-}" ]] || expect="${total}"
# Every mutant written above that this machine runs: 283 everywhere (I155, #396, the 283rd); on a case-insensitive disk the 9 that only it can
# tell apart (I56-I58, I62-I64, I115, I128, S72), on a case-sensitive one S31, S87 and S89; and E2 where this user has
# a second group.
all=283
if [[ -n "${CASELESS_HERE}" ]]; then all=$((all + 9)); else all=$((all + 3)); fi
[[ "$(id -G | wc -w | tr -d ' ')" -le 1 ]] || all=$((all + 1))
# The mutants not applicable on this git (above) are out of every count: the machine's total and a given expectation.
all=$((all - not_applicable))
[[ -z "${MUTATION_EXPECT:-}" ]] || expect=$((expect - not_applicable))
if [[ "${total}" -eq 0 && "${not_applicable}" -gt 0 ]]; then
  echo "Project folder mutation check: none of the ${not_applicable} mutants selected applies here (git ${GIT_V}); none ran, none counted."; completed=1; exit 0
fi
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
if [[ -z "${ONLY:-}" && "${total}" -ne "${all}" ]]; then echo "ERROR: ${total} mutants ran, ${all} expected on this machine" >&2; exit 1; fi
if [[ -n "${expect}" && "${killed}" -lt "${expect}" ]]; then echo "ERROR: ${killed} mutants killed, ${expect} expected" >&2; exit 1; fi
echo "Project folder mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
[[ "${not_applicable}" == 0 ]] || echo "Not applicable here (git ${GIT_V}), not run and not counted: ${not_applicable} (each named above)."
completed=1
