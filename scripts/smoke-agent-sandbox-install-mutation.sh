#!/usr/bin/env bash
# Mutation check for install-stack.sh's per-agent sandboxes (#396, S5b1): each mutant breaks one rule a security or
# correctness property rests on (an engine refusal or fallback, the memory rule, D7, the fresh install's record, the
# stored key, compose.override.yml's refusal in per-agent mode (its text, its order, a link, the fresh default's
# fallback, shared mode untouched), the sweep's label filters and order, option (b)'s trigger and its "none" exclusion,
# G11's refusal, its fail-closed answer and its checker's run flags, G5's owner and modes, the unset list, the project
# agent's id rule and its alias, the compose files' order, the recreate, the summary's Customise lines, the verdict,
# the updater's backup), in a copy of the file, and
# scripts/smoke-agent-sandbox-install.sh, run on that copy (INSTALLER, or UPDATER for the updater), must fail the row
# named for it: its "FAIL <row> <text>" anywhere in the smoke's output, with the smoke run to its end ("check(s)
# failed."). A failure of some other row only is not a kill. The working tree is never changed. No port is bound.
#
# Each mutant: its name, the row that must fail, the file, then pairs of a text to find (exactly once, each edit seeing
# the ones before it) and its replacement. Before anything runs every mutant's anchors are checked, and the unmutated
# files must pass the smoke first.
# MUTANT_FILTER=<regex>: only the mutants whose names match. MUTATION_EXPECT=<n> (default: every mutant run) fails a run
# that kills fewer; a run of none, or one that kills none, fails. MUTATION_JOBS=<n> (default 1): mutants run n at a time
# (the smoke binds no port, and each run has its own folders).
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): runs no smoke; only the anchor check.
set -euo pipefail
# first_fail LOG: the log's first FAIL line, or, when a smoke stopped without one, its last lines (under pipefail a grep
# that finds nothing would otherwise end this check without a word).
first_fail() { grep -m1 -E '^FAIL' "$1" | cut -c1-160 || { printf 'no FAIL line; it ends: '; tail -n 3 "$1" | tr '\n' ' ' | cut -c1-300; }; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-sandbox-install-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent sandbox install mutation check =="

M_NAMES=(); M_EXPECT=(); M_FILE=()
# mutant NAME EXPECT FILE FIND REPLACE [FIND REPLACE...]
mutant() {
  local name="$1" expect="$2" file="$3" idx
  shift 3
  if anchors_only; then
    while (( $# >= 2 )); do anchors_edit "${file}" "$1" "$2"; shift 2; done
    anchors_mutant "${name}"
    return 0
  fi
  idx=${#M_NAMES[@]}
  M_NAMES+=("${name}"); M_EXPECT+=("${expect}"); M_FILE+=("${file}")
  printf '%s\0' "$@" >"${WORK}/edits-${idx}"
}
I=install-stack.sh

# --- The engine -------------------------------------------------------------------------------------------------------
mutant "the socket's group not from stat" "FAIL IN4 the engine socket's gid in .env is stat's answer for it, read through a symlinked socket too (stat -L)" "${I}" \
  $')" || gid=""\n' $')" || gid=""\n    gid=999\n'
mutant "the socket path not from the endpoint" "FAIL IN4 an endpoint at /run/docker.sock: .env has that socket and stat's gid for it" "${I}" \
  '    socket="${endpoint#unix://}"' '    socket=/var/run/docker.sock'
mutant "stat without -L (a symlinked socket's own group)" "FAIL IN4 the engine socket's gid in .env is stat's answer for it, read through a symlinked socket too (stat -L)" "${I}" \
  "stat -L -c '%g' \"\${socket}\"" "stat -c '%g' \"\${socket}\""
mutant "the WSL check removed" "FAIL IN3 wsl: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '  elif in_wsl; then' '  elif false; then' \
  $'  [[ "${AGENT_ENGINE_CLASS}" != native-linux ]] || ! in_wsl || AGENT_ENGINE_CLASS=wsl2\n' ''
mutant "WSL's class not wsl2" "FAIL IN3 wsl: the refusal shows the engine's class as wsl2" "${I}" \
  $'  [[ "${AGENT_ENGINE_CLASS}" != native-linux ]] || ! in_wsl || AGENT_ENGINE_CLASS=wsl2\n' ''
mutant "WSL's class recorded as native-linux" "FAIL IN3 wsl: the fresh default's fallback records MINDSTONE_ENGINE_CLASS=wsl2" "${I}" \
  '  [[ "${AGENT_ENGINE_CLASS}" != native-linux ]] || ! in_wsl || AGENT_ENGINE_CLASS=wsl2' '  [[ "${AGENT_ENGINE_CLASS}" != native-linux ]] || ! in_wsl || AGENT_ENGINE_CLASS=native-linux'
mutant "an untested (VM) engine accepted" "FAIL IN3 vm-kernel: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  $'  elif [[ "${AGENT_ENGINE_CLASS}" != "native-linux" ]]; then\n    AGENT_ENGINE_REASON="${AGENT_ENGINE_UNTESTED}"\n' ''
mutant "rootless not named" "FAIL IN3 rootless: --agent-sandboxes refuses with its own reason, changing nothing" "${I}" \
  $'  elif [[ "${secopts}" == *\'name=rootless\'* ]]; then' '  elif false; then'
mutant "userns accepted" "FAIL IN3 userns: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  $'  elif [[ "${secopts}" == *\'name=userns\'* ]]; then' '  elif false; then'
mutant "a remote endpoint not named" "FAIL C1 c1-tcp: --agent-sandboxes refuses with its own reason, changing nothing" "${I}" \
  '  elif [[ "${endpoint}" != unix://* ]]; then' '  elif false; then'
mutant "DOCKER_HOST not read" "FAIL C1 c1-tcp: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '  endpoint="${DOCKER_HOST:-}"' '  endpoint=""'
mutant "another socket not named" "FAIL C1 c1-other-socket: --agent-sandboxes refuses with its own reason, changing nothing" "${I}" \
  '  elif [[ "${endpoint}" != "unix:///var/run/docker.sock" && "${endpoint}" != "unix:///run/docker.sock" ]]; then' '  elif false; then'
mutant "the bash floor lowered" "FAIL D6 the bash copy of the version floor (AGENT_ENGINE_MIN_VERSIONS) equals sandbox/control/guard.mjs's MIN_VERSIONS" "${I}" \
  'AGENT_ENGINE_MIN_VERSIONS="26.0.0 25.0.5 23.0.11"' 'AGENT_ENGINE_MIN_VERSIONS="26.0.0 25.0.4 23.0.11"'
mutant "a series without a floor accepted" "FAIL IN3 v24: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  $'    (( mi > fmi || ( mi == fmi && pa >= fpa ) ))\n    return\n  done\n  return 1\n}' $'    (( mi > fmi || ( mi == fmi && pa >= fpa ) ))\n    return\n  done\n  return 0\n}'
mutant "the API window's lower end not checked" "FAIL IN3 api-high: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '  elif (( $(api_number "${min_api}") > 10047 || $(api_number "${api}") < 10047 )); then' '  elif (( $(api_number "${api}") < 10047 )); then'
mutant "the pids and CPU limits not checked" "FAIL IN3 no-pids: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '  elif [[ "${memlimit}" != true || "${pidslimit}" != true || "${cpuquota}" != true ]]; then' '  elif [[ "${memlimit}" != true ]]; then'
mutant "swap accounting not checked" "FAIL IN3 no-swap: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '  elif [[ "${swaplimit}" != true ]]; then' '  elif false; then'
mutant "the seccomp profile not checked" "FAIL IN3 seccomp-unconfined: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '  elif [[ "${profile}" != builtin && "${profile}" != default ]]; then' '  elif false; then'

# --- The mode ---------------------------------------------------------------------------------------------------------
mutant "the memory rule not checked" "FAIL IN3 memory: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '    [[ -n "${agent_problem}" ]] || agent_problem="$(agent_memory_problem "${PROJECT_DIR}")"' '    :'
mutant "the project agent's memory rule not checked" "FAIL IN3 memory-project: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  $'  [[ -n "$1" ]] || return 0\n  sum=$(( 64 + 512 + 64 + scratch + 256 ))' $'  return 0\n  sum=$(( 64 + 512 + 64 + scratch + 256 ))'
mutant "a project name over 63 characters accepted" "FAIL IN3 d7: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  '    if [[ -z "${agent_problem}" && ! "${COMPOSE_PROJECT_NAME}" =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]]; then' '    if [[ -z "${agent_problem}" && ! "${COMPOSE_PROJECT_NAME}" =~ ^[a-z0-9][a-z0-9_-]{0,99}$ ]]; then'
mutant "--agent-sandboxes falls back instead of refusing" "FAIL IN3 desktop-mac: --agent-sandboxes refuses with its own reason, changing nothing" "${I}" \
  $'      if [[ -n "${agent_required}" ]]; then\n        if [[ "${agent_required}" == "--agent-sandboxes" ]]; then' $'      if false; then\n        if [[ "${agent_required}" == "--agent-sandboxes" ]]; then'
mutant "a fallback that doesn't say why" "FAIL IN3 desktop-mac: a fresh default falls back to the shared sandbox, saying why" "${I}" \
  $'  [[ -z "${agent_note}" ]] || warn "Per-agent sandboxes aren\'t set up, so this install uses the shared sandbox: ${agent_note}."' '  :'
mutant "the fresh install's decision not recorded" "FAIL C4 a fresh per-agent run stopped after the build (the Users' agents step failed): .env is put back with the decision recorded, per-agent" "${I}" \
  '    env_set "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}" <<<"${agent_fresh_record}"' '    :'
mutant "the flag's decision not recorded" "FAIL C4 a fresh --no-agent-sandboxes run that fails at the build, before the gateway has a config, then a re-run with no flag: still shared (no overlay, no guard)" "${I}" \
  $'    agent_fresh_record=shared\n' $'    :\n'
mutant "the fallback recorded" "FAIL C4 a fresh run that falls back (an untested engine) and fails at the build records nothing, so the next run on an accepted engine is per-agent" "${I}" \
  '  elif [[ -n "${agent_fresh}" && "${agent_mode}" == shared && -z "${agent_note}" ]] &&' '  elif [[ -n "${agent_fresh}" && "${agent_mode}" == shared ]] &&' \
  '    [[ "${agent_off_flag}" == 1 || ( "${agent_on_flag}" == 0 && "${agent_fresh_prev}" == shared ) ]]; then' '    true; then'
mutant "the flag's decision not recorded on an unknown fresh state" "FAIL C4 an unknown fresh state with --no-agent-sandboxes, a run that fails at the build: the flag's decision is recorded as shared, and said" "${I}" \
  '    [[ "${agent_off_flag}" == 1 || ( "${agent_on_flag}" == 0 && "${agent_fresh_prev}" == shared ) ]]; then' '    [[ ( "${agent_off_flag}" == 1 && ( "${agent_state}" == absent || -n "${agent_fresh_prev}" ) ) || ( "${agent_on_flag}" == 0 && "${agent_fresh_prev}" == shared ) ]]; then'
mutant "a shared run keeps an earlier per-agent record" "FAIL C4 a fresh run that falls back (an untested engine) clears an earlier per-agent record, even when it stops and .env is put back, and the next run isn't per-agent" "${I}" \
  $'  elif [[ -n "${agent_fresh_prev}" ]]; then\n    env_unset "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}"' $'  elif [[ -n "${agent_fresh_prev}" ]]; then\n    :'
mutant "the rollback message hides the kept record" "FAIL C4 the failed run's message says .env is as it was except the kept per-agent decision" "${I}" \
  "the stack's images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run\${AGENT_FRESH_KEPT}" "the stack's images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run"
mutant "the fresh-state read names the override's gateway image" "FAIL G11ORDER before the refusal, the gateway image the fresh-install state's read runs is never named by compose.override.yml: an images -q gateway read, none with the override, and no compose call reads it" "${I}" \
  '|| agent_state="$(DC_NO_OVERRIDE=1 gateway_config_state)"' '|| agent_state="$(gateway_config_state)"'
mutant "the Users' agents read before G11 names the override's gateway image" "FAIL G11ORDER every read in main before G11 that resolves the gateway image does it without compose.override.yml" "${I}" \
  '    users_agents="$(DC_NO_OVERRIDE="${agent_pre_g11}" users_agents_state)"' '    users_agents="$(users_agents_state)"'
mutant "the --users-agents state read before G11 names the override's gateway image" "FAIL G11ORDER every read in main before G11 that resolves the gateway image does it without compose.override.yml" "${I}" \
  '"$(DC_NO_OVERRIDE="${agent_pre_g11}" gateway_config_state)" == "present"' '"$(gateway_config_state)" == "present"'
# --- compose.override.yml with per-agent sandboxes (OVR) --------------------------------------------------------------
mutant "the override's refusal deleted" "FAIL OVR a per-agent re-run (the stored key) with a compose.override.yml: refused with the exact text, rc non-zero, .env byte for byte, nothing built, and no docker compose call reads the override" "${I}" \
  $'      [[ -z "${agent_required}" && "${agent_stored}" != 1 ]] || fail "${AGENT_OVERRIDE_REFUSED} Nothing was changed."\n' ''
mutant "the override's refusal after the build rollback's reads" "FAIL OVR a per-agent re-run (the stored key) with a compose.override.yml: refused with the exact text, rc non-zero, .env byte for byte, nothing built, and no docker compose call reads the override" "${I}" \
  $'    if [[ -e "${INSTALL_DIR}/compose.override.yml" || -L "${INSTALL_DIR}/compose.override.yml" ]]; then\n      [[ -z "${agent_required}" && "${agent_stored}" != 1 ]] || fail "${AGENT_OVERRIDE_REFUSED} Nothing was changed."\n' \
  $'    if [[ -z "${agent_required}" ]] && [[ -e "${INSTALL_DIR}/compose.override.yml" || -L "${INSTALL_DIR}/compose.override.yml" ]]; then\n' \
  '    DC_NO_OVERRIDE=1 dc build gateway ||' \
  $'    [[ ! -e "${INSTALL_DIR}/compose.override.yml" || -z "${agent_required}" ]] || fail "${AGENT_OVERRIDE_REFUSED} Nothing was changed."\n    DC_NO_OVERRIDE=1 dc build gateway ||'
mutant "a link as compose.override.yml not refused" "FAIL OVR a per-agent re-run with compose.override.yml a link to nothing: refused with the exact text, .env byte for byte, nothing built" "${I}" \
  ' || -L "${INSTALL_DIR}/compose.override.yml" ]]; then' ' ]]; then'
mutant "a fresh default with an override set up per-agent" "FAIL OVR a fresh install's default with a compose.override.yml already there: the shared sandbox, with the exact warning, the override in every compose call, MINDSTONE_AGENT_SANDBOXES not written" "${I}" \
  '      agent_problem="there is a compose.override.yml here' '      : "there is a compose.override.yml here'
mutant "the stored key with an override falls back to shared" "FAIL OVR the updater's run (the stored key) on a per-agent install with a compose.override.yml added since: refused with the exact text, .env byte for byte, nothing built, no compose call reads the override" "${I}" \
  '    agent_mode=per-agent; agent_required="MINDSTONE_AGENT_SANDBOXES=1 in ${ENV_FILE}, from an earlier run"' '    agent_mode=per-agent; agent_required=""'
mutant "the override refused in shared mode too" "FAIL OVR --no-agent-sandboxes with a compose.override.yml on a per-agent install: back to shared (the sweep ran), and every compose call reads compose.yml then the override, no overlay" "${I}" \
  $'  agent_engine_check\n  if [[ "${agent_mode}" == per-agent ]]; then\n' \
  $'  agent_engine_check\n  [[ ! -e "${INSTALL_DIR}/compose.override.yml" ]] || fail "${AGENT_OVERRIDE_REFUSED} Nothing was changed."\n  if [[ "${agent_mode}" == per-agent ]]; then\n'
mutant "the override left out of a shared run" "FAIL OVR a shared install's re-run with a compose.override.yml: rc 0, the stack's build and up read the override, no overlay, no refusal" "${I}" \
  $'  [[ -f "${INSTALL_DIR}/compose.override.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.override.yml")\n' ''
mutant "the recorded decision not read" "FAIL C4 the re-run is per-agent, not shared, though the volume now exists" "${I}" \
  $'  elif [[ -n "${agent_fresh_prev}" ]]; then\n    agent_mode="${agent_fresh_prev}"' $'  elif false; then\n    agent_mode="${agent_fresh_prev}"'
mutant "the record kept after the install completes" "FAIL C4 the fresh install's recorded decision is gone once the install completes" "${I}" \
  $'  # install\'s per-agent decision (2.24 C4).\n  env_unset "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}"' $'  # install\'s per-agent decision (2.24 C4).\n  :'
mutant "the stored key taken for shared" "FAIL UPD the installer run as the updater runs it (--dir, --ref, --console-ref) keeps per-agent mode: the stored key, the overlay, G11, the recreate" "${I}" \
  '    agent_mode=per-agent; agent_required="MINDSTONE_AGENT_SANDBOXES=1 in ${ENV_FILE}, from an earlier run"' '    agent_mode=shared; agent_required=""'

# --- The labeled sweep ------------------------------------------------------------------------------------------------
mutant "the sweep removes every sandbox container" "FAIL IN6 --uninstall: only containers and networks labeled with this install's id go; another install's stay" "${I}" \
  '  containers="$(docker ps -aq --filter "label=com.mindstone.install=${id}" 2>/dev/null </dev/null)" &&' '  containers="$(docker ps -aq --filter "label=com.mindstone.sandbox=1" 2>/dev/null </dev/null)" &&'
mutant "the sweep removes every sandbox network" "FAIL IN6 --uninstall: only containers and networks labeled with this install's id go; another install's stay" "${I}" \
  '    networks="$(docker network ls -q --filter "label=com.mindstone.install=${id}" 2>/dev/null </dev/null)" ||' '    networks="$(docker network ls -q --filter "label=com.mindstone.sandbox.id" 2>/dev/null </dev/null)" ||'
mutant "--uninstall sweeps after taking the stack down" "FAIL IN6 --uninstall: the manager and the guard are stopped, then this install's containers and networks are removed, before the stack is taken down" "${I}" \
  $'    [[ -z "${agent_install_id}" ]] || agent_sandbox_sweep "${agent_install_id}"\n' '' \
  $'    dc --profile ollama down --remove-orphans\n' $'    dc --profile ollama down --remove-orphans\n    [[ -z "${agent_install_id}" ]] || agent_sandbox_sweep "${agent_install_id}"\n'
mutant "the sweep doesn't stop the manager and the guard" "FAIL IN6 --uninstall: the manager and the guard are stopped, then this install's containers and networks are removed, before the stack is taken down" "${I}" \
  '  for service in sandbox-manager sandbox-guard; do' '  for service in; do'
mutant "a shared run with an install id doesn't sweep" "FAIL IN6 a shared run with an install id: only this install's labeled containers and networks go" "${I}" \
  '  elif [[ -n "${agent_install_id_now}" ]]; then' '  elif false; then'
mutant "the early sweep not said in the rollback" "FAIL IN6 --no-agent-sandboxes on a per-agent install whose build fails: the rollback says the sweep already removed the sandboxes and stopped the guard and the manager" "${I}" \
  '    AGENT_SWEPT="${AGENT_SWEPT_TEXT}"' '    :'
mutant "--no-agent-sandboxes sweeps only after file setup" "FAIL IN6 --no-agent-sandboxes: the sweep runs before anything is removed (the overlay and MINDSTONE_AGENT_SANDBOXES=1 still there)" "${I}" \
  $'  if [[ "${agent_off_flag}" == 1 && -n "$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)" ]]; then\n    agent_sandbox_sweep "$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)"\n    AGENT_SWEPT="${AGENT_SWEPT_TEXT}"\n  fi\n' ''
mutant "a non-hex install id swept as none" "FAIL IN6 an install id that isn't 32 lower-case hex: --uninstall fails naming MINDSTONE_INSTALL_ID, before anything is stopped or removed" "${I}" \
  $'  [[ "${id}" =~ ^[0-9a-f]{32}$ ]] ||\n    fail "Per-agent sandboxes: MINDSTONE_INSTALL_ID' $'  [[ "${id}" =~ ^[0-9a-f]{32}$ ]] || return 0\n  true ||\n    fail "Per-agent sandboxes: MINDSTONE_INSTALL_ID'
mutant "a failed re-list reads as clean" "FAIL IN6 the sweep's re-list of this install's containers fails: --uninstall fails, saying they couldn't be listed again, before the stack is taken down" "${I}" \
  $'|| left_c="(the containers couldn\'t be listed again)"' '|| left_c=""'
mutant "--no-agent-sandboxes keeps COMPOSE_FILE" "FAIL C6 --no-agent-sandboxes: .env drops the mode, COMPOSE_FILE and the verdict, keeps the install id and both groups" "${I}" \
  $'    env_unset "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES\n    [[ "$(env_get "${ENV_FILE}" COMPOSE_FILE)" != *"${AGENT_SANDBOX_OVERLAY}"* ]] || env_unset "${ENV_FILE}" COMPOSE_FILE\n  fi\n' \
  $'    env_unset "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES\n  fi\n'
mutant "--no-agent-sandboxes drops the install id" "FAIL C6 --no-agent-sandboxes: .env drops the mode, COMPOSE_FILE and the verdict, keeps the install id and both groups" "${I}" \
  $'    env_unset "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES\n    [[ "$(env_get "${ENV_FILE}" COMPOSE_FILE)" != *"${AGENT_SANDBOX_OVERLAY}"* ]] || env_unset "${ENV_FILE}" COMPOSE_FILE\n  fi\n' \
  $'    env_unset "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES\n    env_unset "${ENV_FILE}" MINDSTONE_INSTALL_ID\n    [[ "$(env_get "${ENV_FILE}" COMPOSE_FILE)" != *"${AGENT_SANDBOX_OVERLAY}"* ]] || env_unset "${ENV_FILE}" COMPOSE_FILE\n  fi\n'

# --- Option (b) -------------------------------------------------------------------------------------------------------
mutant "option (b) never triggered" "FAIL D4 the project agent: the manager and the guard stop, the gateway and egress leave the old project sandbox's network, the sandbox then its network are removed, then up" "${I}" \
  '    if [[ "$(env_get "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}")" == 1 || "$(agent_approval "${ENV_FILE}")" != "${agent_approval_before}" ]]; then' '    if false; then'
mutant "option (b)'s mark not read" "FAIL D4 a plain re-run after a failed reset removes the old project sandbox, then drops the mark" "${I}" \
  '"$(env_get "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}")" == 1 || ' ''
mutant "the mark never written" "FAIL D4 a reset whose docker rm fails: the run fails, and .env keeps the new approval with the mark" "${I}" \
  $'  if [[ "${agent_mode}" == per-agent ]]; then\n    env_set "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}" <<<"1"\n  fi\n' ''
mutant "the mark cleared before the reset" "FAIL D4 a reset whose docker rm fails: the run fails, and .env keeps the new approval with the mark" "${I}" \
  $'      agent_project_reset "${agent_install_id_now}"\n      env_unset "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}"\n' $'      env_unset "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}"\n      agent_project_reset "${agent_install_id_now}"\n'
mutant "the mark written after the approval keys" "FAIL D4 option (b)'s mark is written before the first approval key, so a signal between them can't leave a new approval unmarked" "${I}" \
  $'  if [[ "${agent_mode}" == per-agent ]]; then\n    env_set "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}" <<<"1"\n  fi\n' '' \
  $'  # Per-agent sandboxes (#396): the keys the overlay reads, all written' $'  [[ "${agent_mode}" != per-agent || "$(agent_approval "${ENV_FILE}")" == "${agent_approval_before}" ]] || env_set "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}" <<<"1"\n  # Per-agent sandboxes (#396): the keys the overlay reads, all written'
mutant "the project agent not an approval key" "FAIL D4 the project agent: the manager and the guard stop, the gateway and egress leave the old project sandbox's network, the sandbox then its network are removed, then up" "${I}" \
  'AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT_ID MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID MINDSTONE_PROJECT_AGENT)' \
  'AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT_ID MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID)'
mutant "the folder's id not an approval key" "FAIL D4 the folder's id: the manager and the guard stop, the gateway and egress leave the old project sandbox's network, the sandbox then its network are removed, then up" "${I}" \
  'AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT_ID MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID MINDSTONE_PROJECT_AGENT)' \
  'AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID MINDSTONE_PROJECT_AGENT)'
mutant "option (b) removes the none sandbox too" "FAIL D4 the project agent: the none sandbox and its network stay, and so do another install's" "${I}" \
  '    [[ -n "${cid}" && "${label}" != none ]] || continue' '    [[ -n "${cid}" ]] || continue'
mutant "option (b) removes the sandbox before disconnecting the gateway and egress" "FAIL D4 the project agent: the manager and the guard stop, the gateway and egress leave the old project sandbox's network, the sandbox then its network are removed, then up" "${I}" \
  $'    for net in ${nets}; do\n      for member in ${members}; do docker network disconnect -f "${net}" "${member}" >/dev/null 2>&1 </dev/null || true; done\n    done\n' ''

# --- G11 and G5 -------------------------------------------------------------------------------------------------------
mutant "G11 passes a checker that says nothing" "FAIL G11 a checker that prints nothing and exits 0: fails closed, before the stack's build and up, naming only the exit code (none of the checker's other output)" "${I}" \
  '  [[ "${rc}" == 0 ]] && grep -qx "G11_OK" <<<"${out}" ||' '  [[ "${rc}" == 0 ]] ||'
mutant "G11 ignores the checker's exit code" "FAIL G11 a checker that prints G11_OK but exits 3: fails closed, before the stack's build and up, naming only the exit code (none of the checker's other output)" "${I}" \
  '  [[ "${rc}" == 0 ]] && grep -qx "G11_OK" <<<"${out}" ||' '  grep -qx "G11_OK" <<<"${out}" ||'
mutant "G11's refusals not named" "FAIL G11 a .env value that binds the engine's data (MINDSTONE_MONGO_DATA=/var/lib/docker): refused before the stack's build and up, naming the rule, the service and the path" "${I}" \
  '      "G11_REFUSED "*) refused+="${refused:+; }${line#G11_REFUSED }" ;;' '      "G11_REFUSED "*) : ;;'
mutant "G11 not run" "FAIL G11 a .env value that binds the engine's data (MINDSTONE_MONGO_DATA=/var/lib/docker): refused before the stack's build and up, naming the rule, the service and the path" "${I}" \
  $'    agent_compose_check\n' ''
mutant "G11 after the stack's build" "FAIL G11 the compose files are checked (G11) after the gateway's build from the stack's own files, and before the stack's build, the sandbox image's build and up" "${I}" \
  $'    agent_compose_check\n  fi\n  dc build || fail "docker compose build failed (see above). Run this again."\n' $'  fi\n  dc build || fail "docker compose build failed (see above). Run this again."\n  ! agent_sandboxes_on || agent_compose_check\n'
mutant "the gateway for G11 not built first" "FAIL G11ORDER without compose.override.yml (a per-agent run has none): the gateway's build from the stack's own files, G11's two reads, the checker, and only then the stack's build and up" "${I}" \
  $'    DC_NO_OVERRIDE=1 dc build gateway || fail "docker compose build of the gateway image from the stack\'s own files (without compose.override.yml, for G11\'s check) failed (see above). Run this again."\n' ''
mutant "G11 resolves the env files" "FAIL C2 the real docker compose config: gateway.env's and console.env's values never reach the checker's stdin" "${I}" \
  '  if ! full="$(dc "${profiles[@]}" config --format json --no-env-resolution </dev/null 2>"${errfile}")" ||' '  if ! full="$(dc "${profiles[@]}" config --format json </dev/null 2>"${errfile}")" ||'
mutant "G11 reads the stack once" "FAIL G11BASE G11 reads the stack twice, with and without compose.override.yml; a per-agent run has none, so both reads name the same files, compose.yml then the overlay" "${I}" \
  '! base="$(DC_NO_OVERRIDE=1; dc "${profiles[@]}" config --format json --no-env-resolution </dev/null 2>"${errfile}")"; then' '! base="${full}"; then'
mutant "dc() ignores DC_NO_OVERRIDE" "FAIL G11ORDER before the refusal, the gateway image the fresh-install state's read runs is never named by compose.override.yml: an images -q gateway read, none with the override, and no compose call reads it" "${I}" \
  '      compose.override.yml) [[ -z "${DC_NO_OVERRIDE:-}" ]] || continue ;;' '      compose.override.yml) ;;'
mutant "the checker mounts the install folder" "FAIL C2 the checker's docker run is exactly run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node <image> scripts/agent-sandbox-compose-rules.mjs" "${I}" \
  '| docker run --rm -i --network none --read-only --cap-drop ALL' '| docker run --rm -i -v "${INSTALL_DIR}:/install:ro" --network none --read-only --cap-drop ALL'
mutant "the checker on a network" "FAIL C2 the checker's docker run is exactly run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node <image> scripts/agent-sandbox-compose-rules.mjs" "${I}" \
  '--rm -i --network none --read-only --cap-drop ALL' '--rm -i --read-only --cap-drop ALL'
mutant "the checker on the host's network after none" "FAIL C2 the checker's docker run is exactly run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node <image> scripts/agent-sandbox-compose-rules.mjs" "${I}" \
  '--network none --read-only --cap-drop ALL --security-opt no-new-privileges' '--network none --network host --read-only --cap-drop ALL --security-opt no-new-privileges'
mutant "the checker privileged" "FAIL C2 the checker's docker run is exactly run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node <image> scripts/agent-sandbox-compose-rules.mjs" "${I}" \
  '--security-opt no-new-privileges --entrypoint node "${image}" scripts/agent-sandbox-compose-rules.mjs' '--security-opt no-new-privileges --privileged --entrypoint node "${image}" scripts/agent-sandbox-compose-rules.mjs'
mutant "the resolved config in the installer's output" "FAIL C2 the real docker compose config: and never the checker's output or the installer's output" "${I}" \
  $'  rm -f "${errfile}"\n  # The checker needs node and stdin only' $'  rm -f "${errfile}"\n  log "G11 reads: ${full}"\n  # The checker needs node and stdin only'
mutant "the checker's output in the failure" "FAIL G11 a checker that exits 1 without G11_OK: fails closed, before the stack's build and up, naming only the exit code (none of the checker's other output)" "${I}" \
  'exited ${rc} without G11_OK), so the stack' $'exited ${rc} without G11_OK: $(tail -n 3 <<<"${out}" | tr \'\\n\' \' \')), so the stack'
mutant "G5 takes any owner" "FAIL G5 owned by root: the run fails naming the owner and mode, and stops the guard and the manager" "${I}" \
  '&& "${owner}" == "${AGENT_GUARD_UID}" &&' '&&'
mutant "G5 takes mode 0755" "FAIL G5 mode 0755: the run fails naming the owner and mode, and stops the guard and the manager" "${I}" \
  '( "${mode}" == 711 || "${mode}" == 750 )' '( "${mode}" == 711 || "${mode}" == 750 || "${mode}" == 755 )'
mutant "G5 leaves the guard and the manager running" "FAIL G5 owned by root: the run fails naming the owner and mode, and stops the guard and the manager" "${I}" \
  $'  dc stop sandbox-manager sandbox-guard >/dev/null 2>&1 </dev/null || true\n' ''

# --- E, --project-agent, the compose files ----------------------------------------------------------------------------
mutant "MINDSTONE_SANDBOX_MEMORY from the shell" "FAIL E the stack's variables exported in the shell never reach docker compose (dc unsets each)" "${I}" \
  '        MINDSTONE_SANDBOX_MEMORY | MINDSTONE_SANDBOX_CPUS |' '        MINDSTONE_SANDBOX_CPUS |'
mutant "the engine verdict keys from the shell" "FAIL E the stack's variables exported in the shell never reach docker compose (dc unsets each)" "${I}" \
  'MINDSTONE_PROJECT_AGENT | MINDSTONE_ENGINE_*) unset+=' 'MINDSTONE_PROJECT_AGENT) unset+='
mutant "a project agent id of 65 characters" "FAIL IN8 an id of 65 characters: refused, changing nothing" "${I}" \
  '[[ "${arg_project_agent}" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]' '[[ "${arg_project_agent}" =~ ^[a-z0-9][a-z0-9_-]{0,99}$ ]]'
mutant "a project agent id with upper case" "FAIL IN8 an id with upper case (Coder): refused, changing nothing" "${I}" \
  '[[ "${arg_project_agent}" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]' '[[ "${arg_project_agent}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]]'
mutant "the default agent's alias kept as its name" "FAIL IN8 the default agent's alias (routing.defaultAgentId) is kept as default, with its log line" "${I}" \
  $'the name its sandbox has."\n        agent_project_agent=default' $'the name its sandbox has."\n        :'
mutant "--project-agent in shared mode" "FAIL IN8 in shared mode: refused, changing nothing" "${I}" \
  '    [[ "${agent_mode}" == per-agent ]] || fail "--project-agent ${arg_project_agent}: it names' '    true || fail "--project-agent ${arg_project_agent}: it names'
mutant "the overlay after the project files" "FAIL IN5 every compose call: compose.yml, the overlay, then compose.project.yml" "${I}" \
  $'  agent_sandboxes_on && files+=(-f "${INSTALL_DIR}/${AGENT_SANDBOX_OVERLAY}")\n' '' \
  $'  [[ -f "${INSTALL_DIR}/compose.project-caseless.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project-caseless.yml")\n' \
  $'  [[ -f "${INSTALL_DIR}/compose.project-caseless.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project-caseless.yml")\n  agent_sandboxes_on && files+=(-f "${INSTALL_DIR}/${AGENT_SANDBOX_OVERLAY}")\n'
mutant "COMPOSE_FILE in another order" "FAIL IN5 COMPOSE_FILE in .env lists the same files in the same order" "${I}" \
  $'    compose_files+=":${AGENT_SANDBOX_OVERLAY}"\n    [[ -z "${PROJECT_DIR}" ]] || compose_files+=":compose.project.yml"\n' \
  $'    [[ -z "${PROJECT_DIR}" ]] || compose_files+=":compose.project.yml"\n    compose_files+=":${AGENT_SANDBOX_OVERLAY}"\n'
mutant "no force-recreate of the guard and the manager" "FAIL IN7 after up, the guard and the manager are force-recreated, then G5 reads the guard socket's folder" "${I}" \
  '    dc up -d --no-deps --force-recreate sandbox-guard sandbox-manager || fail' '    true || fail'
mutant "the sandbox image not built" "FAIL IN7 the sandbox image is built with the shared-sandbox profile, after the stack's build and before up" "${I}" \
  '    dc --profile shared-sandbox build sandbox || fail' '    true || fail'
mutant "the shared sandbox left running" "FAIL IN7 the shared sandbox container is stopped and removed before up" "${I}" \
  $'    dc --profile shared-sandbox rm --stop --force sandbox >/dev/null 2>&1 ||\n      fail "Per-agent sandboxes: the shared sandbox' $'    true ||\n      fail "Per-agent sandboxes: the shared sandbox'
mutant "a shared sandbox that can't be removed only warned about" "FAIL IN7 the shared sandbox can't be stopped and removed: the run fails before up, saying how to remove it" "${I}" \
  $'||\n      fail "Per-agent sandboxes: the shared sandbox couldn\'t be stopped' $'||\n      warn "Per-agent sandboxes: the shared sandbox couldn\'t be stopped'
mutant "the notice calls the guard not root" "FAIL UP3 a fresh default says what per-agent sandboxes change, before the build" "${I}" \
  $'The engine guard runs as uid ${AGENT_GUARD_UID} in the Docker socket\'s group (${AGENT_DOCKER_SOCKET_GID}), which gives it"' $'The engine guard runs as uid ${AGENT_GUARD_UID} (not root), in the Docker socket\'s group (${AGENT_DOCKER_SOCKET_GID})."'
mutant "the per-agent Customise lines left out" "FAIL C3 the per-agent summary's Customise lines say compose.override.yml isn't used with per-agent sandboxes, word for word" "${I}" \
  $'  # run while one exists, so per-agent mode never tells you to put changes there.\n  if [[ "${agent_mode}" == per-agent ]]; then' $'  # run while one exists, so per-agent mode never tells you to put changes there.\n  if false; then'
mutant "the per-agent Customise lines in shared mode too" "FAIL C3 the shared summary's Customise line, word for word, without the per-agent lines" "${I}" \
  $'  # run while one exists, so per-agent mode never tells you to put changes there.\n  if [[ "${agent_mode}" == per-agent ]]; then' $'  # run while one exists, so per-agent mode never tells you to put changes there.\n  if true; then'
mutant "the verdict never written" "FAIL C5 the next run of the shared install records the engine verdict (accepted)" "${I}" \
  $'  if [[ "${agent_off_flag}" == 1 ]]; then\n    for agent_key in "${ENGINE_VERDICT_KEYS[@]}"; do env_unset' $'  if true; then\n    for agent_key in "${ENGINE_VERDICT_KEYS[@]}"; do env_unset'

# --- The host updater -------------------------------------------------------------------------------------------------
mutant "the updater's backup leaves out the overlay" "FAIL UPD the updater's backup (its own loop, run on this install) copies compose.agent-sandboxes.yml with .env" deploy/updater/mindstone-updater.sh \
  ' compose.project-caseless.yml compose.agent-sandboxes.yml librechat.yaml' ' compose.project-caseless.yml librechat.yaml'

if anchors_only; then anchors_finish agent-sandbox-install "exactly once"; fi

total=${#M_NAMES[@]}
if [[ ${total} -eq 0 ]]; then echo "Agent sandbox install mutation check failed: no mutant is listed."; exit 1; fi
# apply SRC DST EDITS: DST is SRC with each FIND replaced (exactly once, in order); exit 3 when a FIND isn't there once.
apply() {
  python3 - "$1" "$2" "$3" <<'PY'
import sys
src, dst, edits = sys.argv[1:]
parts = open(edits, "rb").read().decode().split("\0")[:-1]
if len(parts) == 0 or len(parts) % 2:
    print(f"{len(parts)} texts: each text to find needs its replacement")
    sys.exit(3)
try:
    text = open(src).read()
except OSError as error:
    print(f"no file {src}: {error}")
    sys.exit(3)
for find, replace in zip(parts[0::2], parts[1::2]):
    if not find or text.count(find) != 1:
        print(f"found {text.count(find) if find else 0} times, wanted exactly 1: {find.splitlines()[0][:100] if find else ''!r}")
        sys.exit(3)
    text = text.replace(find, replace, 1)
open(dst, "w").write(text)
PY
}
# Every anchor, checked first, against the file as it is in the working tree (a copy is written, never the tree).
stale=0
mkdir -p "${WORK}/anchors"
for i in "${!M_NAMES[@]}"; do
  if ! why="$(apply "${PROJECT_ROOT}/${M_FILE[i]}" "${WORK}/anchors/check" "${WORK}/edits-${i}" 2>&1)"; then
    stale=$((stale + 1)); echo "STALE ANCHOR: ${M_NAMES[i]}: ${why}"
  fi
done
if [[ ${stale} -gt 0 ]]; then echo "Agent sandbox install mutation check failed: ${stale} of ${total} mutants have a stale anchor (nothing was run)."; exit 1; fi
echo "anchors: all ${total} mutants match exactly once"
# Full mode runs only inside a test lane on the test host, which sets MINDSTONE_TEST_LANE. Anchors-only mode (above)
# runs anywhere.
if [[ -z "${MINDSTONE_TEST_LANE:-}" ]]; then
  echo "Agent sandbox install mutation check refused: full mode runs only inside a test lane on the test host (which sets MINDSTONE_TEST_LANE). Elsewhere, run it with MUTATION_ANCHORS_ONLY=1."
  exit 2
fi

SMOKE="${PROJECT_ROOT}/scripts/smoke-agent-sandbox-install.sh"
FINAL="Agent sandbox install smoke passed:"
# run_smoke LOG [VAR=VALUE...]: the smoke, whole, with its output in LOG; prints its exit code.
run_smoke() { local log="$1" rc=0; shift; env "$@" bash "${SMOKE}" </dev/null >"${log}" 2>&1 || rc=$?; printf '%s' "${rc}"; }
base_rc="$(run_smoke "${WORK}/base.log")"
if [[ "${base_rc}" == 2 ]]; then echo "Agent sandbox install mutation check can't run here: $(grep -m1 '^SKIP' "${WORK}/base.log" || tail -n 1 "${WORK}/base.log")"; exit 2; fi
if [[ "${base_rc}" != 0 ]] || ! grep -qF "${FINAL}" "${WORK}/base.log"; then
  echo "the unmutated files fail the smoke (exit ${base_rc}):"; grep -E '^FAIL' "${WORK}/base.log" | head -20 || true; tail -5 "${WORK}/base.log"; exit 1
fi
echo "unmutated files: the smoke passes ($(grep -F "${FINAL}" "${WORK}/base.log"))"
if grep -q '^skip ' "${WORK}/base.log"; then
  echo "note: the base run skipped rows (their mutants can't be killed here):"; grep '^skip ' "${WORK}/base.log"
fi

# mutate I: the mutant's copy, its smoke run, and its verdict in WORK/verdict-I (killed, SURVIVED, BROKEN or NOT KILLED).
mutate() {
  local i="$1" file="${M_FILE[$1]}" copy var rc log="${WORK}/smoke-$1.log"
  copy="${WORK}/m-$1/$(basename "${file}")"
  mkdir -p "${WORK}/m-$1"
  if ! why="$(apply "${PROJECT_ROOT}/${file}" "${copy}" "${WORK}/edits-$1" 2>&1)"; then echo "BROKEN: ${why}" >"${WORK}/verdict-$1"; return 0; fi
  if cmp -s "${PROJECT_ROOT}/${file}" "${copy}"; then echo "BROKEN: the edit changed nothing" >"${WORK}/verdict-$1"; return 0; fi
  if ! bash -n "${copy}" 2>"${WORK}/parse-$1"; then echo "BROKEN: it doesn't parse: $(head -n 2 "${WORK}/parse-$1" | tr '\n' ' ')" >"${WORK}/verdict-$1"; return 0; fi
  case "${file}" in install-stack.sh) var=INSTALLER ;; *) var=UPDATER ;; esac
  rc="$(run_smoke "${log}" "${var}=${copy}")"
  if [[ "${rc}" == 0 ]]; then echo "SURVIVED" >"${WORK}/verdict-$1"
  elif ! grep -qF "check(s) failed," "${log}"; then echo "NOT KILLED: the smoke stopped before its end (exit ${rc}): $(tail -n 2 "${log}" | tr '\n' ' ' | cut -c1-200)" >"${WORK}/verdict-$1"
  elif grep -qF -- "${M_EXPECT[$1]}" "${log}"; then echo "killed" >"${WORK}/verdict-$1"
  else echo "NOT KILLED BY NAME: wanted \"${M_EXPECT[$1]}\", first failure: $(first_fail "${log}")" >"${WORK}/verdict-$1"
  fi
}

JOBS="${MUTATION_JOBS:-1}"
ran=(); filtered=0; pids=()
for i in "${!M_NAMES[@]}"; do
  if [[ -n "${MUTANT_FILTER:-}" && ! "${M_NAMES[i]}" =~ ${MUTANT_FILTER} ]]; then filtered=$((filtered + 1)); continue; fi
  ran+=("${i}")
  mutate "${i}" &
  pids+=("$!")
  if [[ ${#pids[@]} -ge ${JOBS} ]]; then wait "${pids[@]}" || true; pids=(); fi
done
[[ ${#pids[@]} -eq 0 ]] || wait "${pids[@]}" || true

killed=0; bad=()
for i in ${ran[@]+"${ran[@]}"}; do
  verdict="$(cat "${WORK}/verdict-${i}" 2>/dev/null || echo "NOT KILLED: no verdict (the run didn't finish)")"
  if [[ "${verdict}" == killed ]]; then killed=$((killed + 1)); echo "killed: ${M_NAMES[i]} [${M_EXPECT[i]}]"
  else bad+=("${M_NAMES[i]}: ${verdict}"); echo "${verdict%%:*}: ${M_NAMES[i]}"; fi
done
not_run_text="$((total - ${#ran[@]})) of ${total} listed mutants not run (${filtered} left out by MUTANT_FILTER)"
if [[ ${#ran[@]} -eq 0 ]]; then echo "Agent sandbox install mutation check failed: no mutant ran (check MUTANT_FILTER)."; exit 1; fi
if [[ ${killed} -eq 0 ]]; then echo "Agent sandbox install mutation check failed: no mutant was killed."; exit 1; fi
expect_kills="${MUTATION_EXPECT:-${#ran[@]}}"
if [[ ${#bad[@]} -gt 0 || ${killed} -lt ${expect_kills} ]]; then
  printf 'NOT A KILL: %s\n' "${bad[@]}"
  echo "Agent sandbox install mutation check failed: ${killed} of ${#ran[@]} killed by name (${expect_kills} expected); ${not_run_text}."
  exit 1
fi
echo "Agent sandbox install mutation check passed: all ${killed} mutants run were killed by the row named for them; ${not_run_text}."
