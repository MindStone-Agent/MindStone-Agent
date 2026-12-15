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
# Not a kill, and an error here: a mutant that doesn't parse (bash -n, node --check, a TypeScript build), a mutant that
# doesn't reach the built files, a smoke that stops before its end (a crash, not a failed check), or a failed check
# named for another case. Each smoke a mutant uses must first pass whole on the real files, or the run is refused.
# ONLY=<regex of mutant ids> runs just those; MUTATION_EXPECT=<n> (default: every mutant this machine runs, when ONLY is
# unset) fails a run that kills fewer, and a run of none fails. Ports: the smokes' own (MINDSTONE_SMOKE_PORT_BASE).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-project-folder-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
sum() { shasum -a 256 "$1" | cut -d' ' -f1; }
# The sources a mutant is written into, and what their clean builds hash to.
SOURCES=(packages/mindstone-gateway/src/sandbox-tools.ts packages/mindstone-gateway/src/index.ts packages/mindstone-core/src/doctor/doctor.ts scripts/docker-gateway-entrypoint.sh)
BUILT=(packages/mindstone-gateway/dist/sandbox-tools.js packages/mindstone-gateway/dist/index.js packages/mindstone-core/dist/doctor/doctor.js)
mkdir -p "${T}/orig"
for f in "${SOURCES[@]}"; do cp -p "${f}" "${T}/orig/$(basename "${f}")"; done
build() { npx tsc -b packages/mindstone-core packages/mindstone-gateway >/dev/null; }
build
declare -a SOURCE_SUMS=() BUILT_SUMS=()
for f in "${SOURCES[@]}"; do SOURCE_SUMS+=("$(sum "${f}")"); done
for f in "${BUILT[@]}"; do BUILT_SUMS+=("$(sum "${f}")"); done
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
  rm -rf "${T}"
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the mutation check stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT
# MUTATION_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if [[ "${MUTATION_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${MUTATION_SELFTEST_NOT_SET}"; fi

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
run_smoke() { # run_smoke KIND [ENV=VALUE...]: sets out and mrc
  local kind="$1"; shift
  mrc=0
  case "${kind}" in
    installer) out="$(env "$@" bash scripts/smoke-project-folder.sh </dev/null 2>&1)" || mrc=$? ;;
    confinement) out="$(env "$@" bash scripts/smoke-sandbox-confinement.sh </dev/null 2>&1)" || mrc=$? ;;
    stack) out="$(env PATH="${T}/nodocker:${PATH}" "$@" bash scripts/smoke-docker-stack.sh </dev/null 2>&1)" || mrc=$? ;;
    doctor) out="$(env "$@" bash scripts/smoke-doctor.sh </dev/null 2>&1)" || mrc=$? ;;
  esac
}
FINAL_LINE_installer="Project folder smoke passed."
FINAL_LINE_confinement="Sandbox confinement smoke passed."
FINAL_LINE_stack="Docker stack smoke passed."
FINAL_LINE_doctor="doctor smoke passed"
based=" "
base() { # base KIND: the smoke passes whole on the real files, once per run, or the run is refused
  local kind="$1" final extra=()
  [[ "${based}" != *" ${kind} "* ]] || return 0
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
    installer | confinement)
      if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 5 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end (exit ${mrc})" >&2; exit 1; fi
      grep -qF -- "FAIL: ${tag}" <<<"${out}" || { echo "WRONG KILL: ${id} should fail a check named '${tag}'; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1; } ;;
    stack | doctor)
      [[ "$(grep -m1 '^FAIL: ' <<<"${out}" || true)" == "FAIL: "*"${tag}"* ]] || { printf '%s\n' "${out}" | tail -n 4 >&2; echo "WRONG KILL: ${id} should stop at a check naming '${tag}'; it stopped at: $(grep -m1 '^FAIL' <<<"${out}" || echo 'no named check (a crash?)')" >&2; exit 1; } ;;
  esac
  echo "killed: ${id}  by  $(grep -m1 -F -- "FAIL: " <<<"$(grep -F -- "${tag}" <<<"${out}")" | cut -c1-150)"
  killed=$((killed + 1))
}
selected() { [[ -z "${ONLY:-}" ]] || [[ "$1" =~ ^(${ONLY})$ ]]; }

installer_mutant() { # installer_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/install-stack-$1.sh"; shift 2
  selected "${id}" || return 0
  base installer
  total=$((total + 1))
  python3 "${T}/mutate.py" install-stack.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  run_smoke installer INSTALLER="${file}"
  judge "${id}" installer "${tag}"
}
server_mutant() { # server_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/server-$1/server.mjs"; shift 2
  selected "${id}" || return 0
  base confinement
  total=$((total + 1))
  mkdir -p "$(dirname "${file}")"
  python3 "${T}/mutate.py" sandbox/server.mjs "${file}" "$@"
  node --check "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  run_smoke confinement SERVER="${file}"
  judge "${id}" confinement "${tag}"
}
source_mutant() { # source_mutant ID KIND TAG FILE OLD NEW: written into FILE, built when TypeScript, put back
  local id="$1" kind="$2" tag="$3" file="$4" built_before="" i; shift 4
  selected "${id}" || return 0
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

# === install-stack.sh: one mutant per refusal, then classification, ids, files and flags =============================
installer_mutant I1 "(P6) missing: refused" $'  [[ -e "${given}" ]] || project_refuse "it doesn\'t exist"' '  :'
installer_mutant I2 "(P6) file: refused" $'  [[ -d "${given}" ]] || project_refuse "it isn\'t a folder"' '  :'
installer_mutant I3 "(P6) unreadable: refused" \
  '  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || project_refuse "it can'"'"'t be read by ${user}"' '  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || dir="${given}"' \
  '  [[ -r "${dir}" && -x "${dir}" ]] || project_refuse "it can'"'"'t be read by ${user}"' '  :'
installer_mutant I4 "(P6) characters: refused" '  [[ "${dir}" =~ ^/[A-Za-z0-9._/@+\ -]*$ ]] || project_refuse' '  [[ "${dir}" =~ ^/.*$ ]] || project_refuse'
installer_mutant I5 "(P6) root: refused" '  [[ "${dir}" != "/" ]] || project_refuse "it is the root folder"' '  :'
installer_mutant I6 "(P6) usr-bin: refused" '      project_refuse "it is a system folder (/${first}), or inside one" ;;' '      : ;;'
if [[ "$(uname -s)" == "Darwin" ]]; then
  installer_mutant I7 "(P6) etc: refused" '        ! inside_or_at "${dir}" "${h}" || project_refuse "it is a system folder (${h}), or inside one"' '        :'
fi
installer_mutant I8 "(P6) home: refused" '    [[ "${dir}" != "${home}" && "${home}/" != "${dir}/"* ]] || project_refuse "it is a home folder (${home}), or contains one"' '    :'
installer_mutant I9 "(P6) contains-home: refused" '    [[ "${dir}" != "${home}" && "${home}/" != "${dir}/"* ]] || project_refuse' '    [[ "${dir}" != "${home}" ]] || project_refuse'
installer_mutant I10 "(P6) account-home: refused" '  for h in "${HOME}" "$(account_home "$(id -u)" || true)" "$(account_home "${PROJECT_UID}" || true)"; do' '  for h in "${HOME}"; do'
installer_mutant I11 "(P6) ssh: refused" '    if [[ "${dir}" == "${home}/."* && "${dir}" != "${workspaces}/"* ]]; then' '    if false; then'
installer_mutant I12 "(P6) workspaces-itself: on a re-run" '  workspaces="${INSTALL_DIR}/data/workspaces"' '  workspaces="${INSTALL_DIR}/data"'
installer_mutant I13 "(P6) a folder strictly inside the default install folder's data/workspaces/ is allowed" '    if [[ "${dir}" == "${home}/."* && "${dir}" != "${workspaces}/"* ]]; then' '    if [[ "${dir}" == "${home}/."* ]]; then'
installer_mutant I14 "(P6) library: refused" '    if [[ "$(uname -s)" == "Darwin" ]] && inside_or_at "${dir}" "${home}/Library"; then' '    if false; then'
installer_mutant I15 "(P6) install-folder: refused" '  if [[ "${dir}" == "${INSTALL_DIR}" || "${INSTALL_DIR}/" == "${dir}/"* ]]; then' '  if false; then'
installer_mutant I16 "(P6) inside-install: on a re-run" '  if [[ "${dir}" == "${INSTALL_DIR}/"* && "${dir}" != "${workspaces}/"* ]]; then' '  if false; then'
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
installer_mutant I41 "(P3) with compose.override.yml" '  [[ -f "${INSTALL_DIR}/compose.override.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.override.yml")
  # The project folder (#613) last, so its binds win over a same-target entry in compose.override.yml.
  [[ -f "${INSTALL_DIR}/compose.project.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project.yml")' '  [[ -f "${INSTALL_DIR}/compose.project.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project.yml")
  [[ -f "${INSTALL_DIR}/compose.override.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.override.yml")'
installer_mutant I42 "(P3) the new keys exported" 'MINDSTONE_PROJECT_DIR | MINDSTONE_SANDBOX_UID | MINDSTONE_SANDBOX_GID |' 'MINDSTONE_PROJECT_DIR | MINDSTONE_SANDBOX_GID |'
installer_mutant I43 "(P11) --with-godot '4.8-stable' is refused" "GODOT_VERSION_RE='^[0-9]+\\.[0-9]+(\\.[0-9]+)?\$'" "GODOT_VERSION_RE='^[0-9]+\\.[0-9]+'"
installer_mutant I44 "(P11) --with-godot 4.8 is stored" '  if [[ -n "${godot_version}" ]]; then env_set "${ENV_FILE}" MINDSTONE_GODOT_VERSION' '  if false; then env_set "${ENV_FILE}" MINDSTONE_GODOT_VERSION'
installer_mutant I45 "(P7) --uninstall removes compose.project.yml" '    rm -f "${INSTALL_DIR}/compose.project.yml" "${INSTALL_DIR}/compose.project-caseless.yml"
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_DIR' '    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_DIR'
# The case-insensitive probe: on such a folder (the macOS default) taking it out must fail; on a case-sensitive one,
# forcing it on must.
PROBE="${T}/probe"; mkdir -p "${PROBE}/.git"
if [[ -e "${PROBE}/.GIT" && "${PROBE}/.GIT" -ef "${PROBE}/.git" ]]; then
  installer_mutant I46 "(P1) a case-insensitive folder" '  if [[ -e "${dir}/.GIT" && "${dir}/.GIT" -ef "${dir}/.git" ]]; then PROJECT_CASELESS=1; fi' '  :'
else
  installer_mutant I46 "(P1) a case-sensitive folder" '  if [[ -e "${dir}/.GIT" && "${dir}/.GIT" -ef "${dir}/.git" ]]; then PROJECT_CASELESS=1; fi' '  PROJECT_CASELESS=1'
fi
installer_mutant I47 "(P9) a folder another account owns" '    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_UID <<<"${PROJECT_UID}"' '    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_UID <<<"1000"'
installer_mutant I48 "(P1) .env holds the resolved folder" '  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || project_refuse' '  dir="$(cd "${given}" 2>/dev/null && pwd -L)" || project_refuse'
installer_mutant I49 "(P13) MINDSTONE_PROJECT_DIR in the shell" '  [[ -z "${arg_project}" || "${no_project}" == 0 ]] || fail' '  [[ -n "${arg_project}" || "${no_project}" == 1 ]] || arg_project="${MINDSTONE_PROJECT_DIR:-}"
  [[ -z "${arg_project}" || "${no_project}" == 0 ]] || fail'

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
server_mutant S18 "(C12) git-rw" '  state.gitReadOnly = Boolean(gitOptions && gitOptions.includes("ro"));' '  state.gitReadOnly = Boolean(gitOptions);'
server_mutant S19 "(C12) git-writable" '  for (const spelling of GIT_SPELLINGS) {' '  for (const spelling of []) {'
server_mutant S20 "(C13) as uid 0" 'if (typeof process.getuid === "function" && (process.getuid() === 0 || process.getgid() === 0 || process.getgroups().includes(0))) {' 'if (typeof process.getuid === "function" && (process.getgid() === 0 || process.getgroups().includes(0))) {'
server_mutant S21 "(C13) as gid 0" 'process.getuid() === 0 || process.getgid() === 0 || process.getgroups().includes(0)' 'process.getuid() === 0 || process.getgroups().includes(0)'
server_mutant S22 "(C13) as groups 0" ' || process.getgroups().includes(0))) {' ')) {'
server_mutant S23 "(C12) no-project: a command" '  if (state.problem) throw refusal(503, "ENOPROJECT"' '  if (false) throw refusal(503, "ENOPROJECT"'

# === The gateway's sandbox tools: working folder, home, and where project mode comes from ============================
source_mutant G1 confinement "(G2) every session key" packages/mindstone-gateway/src/sandbox-tools.ts '  const cwd = input.sandbox.project ? roots.project : sandboxWorkdirForSession(input.sessionKey);' '  const cwd = sandboxWorkdirForSession(input.sessionKey);'
source_mutant G2 confinement "(G1) with a project, \`~\` in a file tool is /scratch" packages/mindstone-gateway/src/sandbox-tools.ts '  const home = input.sandbox.project ? roots.scratch : SANDBOX_WORKSPACE_ROOT;' '  const home = SANDBOX_WORKSPACE_ROOT;'
source_mutant G3 confinement "(G2) without it there is no project" packages/mindstone-gateway/src/index.ts '    ...(env.MINDSTONE_PROJECT_DIR ? { project: true as const } : {}),' '    ...(env.MINDSTONE_PROJECT_DIR || (config?.sandbox as { project?: unknown } | undefined)?.project ? { project: true as const } : {}),'
source_mutant G4 confinement "(G3) the tools are told the folder is the developer's" packages/mindstone-gateway/src/sandbox-tools.ts '  const toolNote = input.sandbox.project ? projectNote(note, roots) : note;' '  const toolNote = note;'

# === The entrypoint: the sandbox token readable through the gateway's group ==========================================
source_mutant E1 stack "640" scripts/docker-gateway-entrypoint.sh '    for (const [target, mode] of [[tokenDir, 0o750], [sandboxTokenFile, 0o640]]) {' '    for (const [target, mode] of [[tokenDir, 0o700], [sandboxTokenFile, 0o600]]) {'
# Only where this user has a second group to put the token in.
if [[ "$(id -G | wc -w | tr -d ' ')" -gt 1 ]]; then
  source_mutant E2 stack "gateway's group again" scripts/docker-gateway-entrypoint.sh '      if (fs.statSync(target).gid !== gid) fs.chownSync(target, -1, gid);' '      void gid;'
fi

# === The doctor: the project lines' severity ==========================================================================
source_mutant D1 doctor "(D2) set but not mounted" packages/mindstone-core/src/doctor/doctor.ts '        check(checks, "fail", "sandbox.project", `A project folder is set (${projectDir}) but the sandbox' '        check(checks, "pass", "sandbox.project", `A project folder is set (${projectDir}) but the sandbox'
source_mutant D2 doctor "(D3) mounted with a problem" packages/mindstone-core/src/doctor/doctor.ts '      } else if (result.problem || !result.mounted || !result.gitReadOnly) {' '      } else if (result.problem !== result.problem) {'
source_mutant D3 doctor "(D6) a sandbox that doesn't answer" packages/mindstone-core/src/doctor/doctor.ts '        check(checks, "warn", "sandbox.project", `A project folder is set (${projectDir}), but whether the sandbox has it mounted can'"'"'t be checked`, result.error);' '        check(checks, "pass", "sandbox.project", `A project folder is set (${projectDir}), but whether the sandbox has it mounted can'"'"'t be checked`, result.error);'

expect="${MUTATION_EXPECT:-}"
[[ -n "${expect}" || -n "${ONLY:-}" ]] || expect="${total}"
# Every mutant written above, less the ones this machine can't run (I7 off macOS, E2 with one group).
all=$((49 + 23 + 4 + 2 + 3))
[[ "$(uname -s)" == "Darwin" ]] || all=$((all - 1))
[[ "$(id -G | wc -w | tr -d ' ')" -gt 1 ]] || all=$((all - 1))
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
if [[ -z "${ONLY:-}" && "${total}" -ne "${all}" ]]; then echo "ERROR: ${total} mutants ran, ${all} expected on this machine" >&2; exit 1; fi
if [[ -n "${expect}" && "${killed}" -lt "${expect}" ]]; then echo "ERROR: ${killed} mutants killed, ${expect} expected" >&2; exit 1; fi
echo "Project folder mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
completed=1
