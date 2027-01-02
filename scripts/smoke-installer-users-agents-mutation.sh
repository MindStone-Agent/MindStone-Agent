#!/usr/bin/env bash
# Mutation check for the stack installer's Users' agents option (#555): each guarantee is turned off in a copy of the
# files (scripts/stack-users-agents.mjs, install-stack.sh), and scripts/smoke-installer-users-agents.sh, run on that
# copy (TREE), must fail on the check named for that mutant: its first FAIL line must contain the mutant's expected
# text. A mutant that leaves the smoke green, or that fails some other check first, fails this check. Every mutated file
# must parse (node --check for .mjs, bash -n for .sh): a mutant that doesn't is broken, not killed. The working tree
# stays as it is: the copy links packages/ (the built core) and holds its own scripts/, deploy/ and installers. No
# build; one mutant at a time. install-stack.ps1 is held to install-stack.sh by check-install-signing-key-parity.mjs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-installer-users-agents-mutation.XXXXXX")"
# The exit status survives the trap, and a run that didn't reach its end fails (bash 3.2 exits 0 after an
# unbound-variable error under an EXIT trap).
trap 'status=$?; rm -rf "${WORK}"; if [[ "${status}" -eq 0 && "${REACHED_END:-}" != "1" ]]; then echo "Installer users agents mutation check stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Installer users agents mutation check =="

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the FAIL text that must
# kill it (the smoke's first failure must contain it).
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
MI1 the check doesn't plan (no key test before the change)|scripts/stack-users-agents.mjs|      const plan = core.planUsersAgentsChange(config, change, facts, paths.dataDir);|      const plan = { ok: true, after: { enabled: change.enabled }, actions: change.enabled ? ["turned_on"] : [], migrate: change.enabled };|FAIL I3: the check, key (empty): core's sentence
MI2 an existing config not refused|scripts/stack-users-agents.mjs|    if (present) {|    if (false) {|FAIL I4: on on a volume with a config
MI3 the change made as the CLI, not the installer|scripts/stack-users-agents.mjs|const facts = { source: "installer", env: process.env };|const facts = { source: "cli", env: process.env };|FAIL I1: one audit line
MI4 the check ignores the Console's key it is given|scripts/stack-users-agents.mjs|      const config = entries.length > 0 ? { gateway: { consoleIdentity: { publicKeys: entries } } } : {};|      const config = {};|FAIL I1: the check passes with the Console's key
MI5 off taken as on|scripts/stack-users-agents.mjs|const change = { enabled: value === "on" };|const change = { enabled: true };|FAIL I2: the check passes without a key
MI6 a refused change answered as done|scripts/stack-users-agents.mjs|    if (!result.ok) refuse(result.code, result.text);|    if (!result.ok) answer("USERS_AGENTS_OK {}", 0);|FAIL I3: the change without a key: core's sentence
MI7 a link where the config would be not counted as one|scripts/stack-users-agents.mjs|      lstatSync(configPath);|      if (lstatSync(configPath).isSymbolicLink()) throw Object.assign(new Error("a link"), { code: "ENOENT" });|FAIL I4: a dangling link
MI8 the installer's early refusal of an existing config dropped|install-stack.sh|  if [[ -n "${users_agents_flag}" && "$(DC_NO_OVERRIDE="${agent_pre_g11}" gateway_config_state)" == "present" ]]; then|  if false; then|FAIL I6: before anything is written
MI9 the installer takes any value|install-stack.sh|        [[ $# -ge 2 && ( "$2" == on {PIPE}{PIPE} "$2" == off ) ]] {PIPE}{PIPE} fail "--users-agents takes on or off"|        [[ $# -ge 2 ]] {PIPE}{PIPE} fail "--users-agents takes on or off"|FAIL I5: --users-agents maybe
MI10 the installer skips the change|install-stack.sh|      users_agents_step apply "${users_agents_flag}" "${identity_public_key}"\n|      :\n|FAIL I7: the check, then the change
MI11 the installer skips the check|install-stack.sh|    users_agents_step check "${users_agents_flag}" "${identity_public_key}"\n|    :\n|FAIL I7: the check, then the change
MI12 the installer goes on past a refusal|install-stack.sh|      fail "--users-agents $2: ${line#* }${volume_note}" ;;|      return 0 ;;|FAIL I8: refused with core's sentence
MI13 an image without the step taken as done|install-stack.sh|  fail "--users-agents $2: the MindStone-Agent image just built couldn't set Users' agents|  return 0; fail "--users-agents $2: the MindStone-Agent image just built couldn't set Users' agents|FAIL I9: an image without the step
MI14 the installer doesn't say what changes|install-stack.sh|      users_agents_say "${users_agents_flag}"\n      users_agents_step apply|      users_agents_step apply|FAIL I7: it says what turning on changes
MI15 the installer says what changes after the change is applied|install-stack.sh|      users_agents_say "${users_agents_flag}"\n      users_agents_step apply "${users_agents_flag}" "${identity_public_key}"\n|      users_agents_step apply "${users_agents_flag}" "${identity_public_key}"\n      users_agents_say "${users_agents_flag}"\n|FAIL I7: it says what turning on changes
MI16 the check says what changes on a refusal too|scripts/stack-users-agents.mjs|      if (!plan.ok) {\n        refuse(plan.code, plan.text);|      if (!plan.ok) {\n        for (const line of core.USERS_AGENTS_TEXT.turnOn) console.log(`USERS_AGENTS_SAYS ${line}`);\n        refuse(plan.code, plan.text);|FAIL I3: the check, key (empty): says nothing of a change
MI17 the installer takes the option with --uninstall|install-stack.sh|    [[ -z "${users_agents_flag}" ]] {PIPE}{PIPE} fail "--users-agents is for installing, not with --uninstall."\n||FAIL I5: --users-agents with --uninstall
MI18 gateway.env gets the key before the step (the old order)|install-stack.sh|    users_agents_step check "${users_agents_flag}" "${identity_public_key}"\n|    printf '%s' "${identity_public_key}" {PIPE} env_set "${gateway_env}" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS\n    users_agents_step check "${users_agents_flag}" "${identity_public_key}"\n|FAIL I12: the refused run leaves gateway.env as it was
MI19 off with no change says turnOff anyway|scripts/stack-users-agents.mjs|plan.actions.includes("turned_off") ? core.USERS_AGENTS_TEXT.turnOff : []|value === "off" ? core.USERS_AGENTS_TEXT.turnOff : []|FAIL I2: the check says nothing of a change
MI20 turning on before the first start says the restart too (the full turnOn)|scripts/stack-users-agents.mjs|core.USERS_AGENTS_TEXT.turnOnBeforeFirstStart|core.USERS_AGENTS_TEXT.turnOn|FAIL I1: the check says what turning on changes before the first start
MI21 an unchanged check treated as a change (the apply runs)|install-stack.sh|    if [[ -n "${USERS_AGENTS_UNCHANGED}" ]]; then|    if false; then|FAIL I13: a rerun with the same value goes ahead
MI22 a rerun that changes nothing refused by the check|scripts/stack-users-agents.mjs|      if (current && current.ok && current.actions.length === 0) {|      if (false) {|FAIL I4: a rerun with the value the config has (off)
MI23 a real change on an existing config taken as unchanged|scripts/stack-users-agents.mjs|current && current.ok && current.actions.length === 0|current && current.ok|FAIL I4: on on a volume with a config
MI24 the early read refuses a rerun with the value already set|install-stack.sh|    [[ "${users_agents}" == "${users_agents_flag}" ]] {PIPE}{PIPE} fail "--users-agents ${users_agents_flag}: ${USERS_AGENTS_EXISTING_TEXT}"|    fail "--users-agents ${users_agents_flag}: ${USERS_AGENTS_EXISTING_TEXT}"|FAIL I13: a rerun with the same value goes ahead
MI25 a failed apply doesn't say what the volume holds|install-stack.sh|  [[ "$1" != apply ]] {PIPE}{PIPE} volume_note="|  [[ "$1" != apply ]] {PIPE}{PIPE} : "|FAIL I14: the run stops, naming what the volume now holds
MI26 on with no key from an unchecked verifier goes to the step|install-stack.sh|    if [[ "${users_agents_flag}" == on && "${gateway_built}" == unchecked && -z "${identity_public_key}" ]]; then|    if false; then|FAIL I15: refused with its own sentence
MI27 the check isn't given the key just set up|install-stack.sh|-e "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$3" -T --entrypoint node gateway|-T --entrypoint node gateway|FAIL I7: the install finishes
MI28 the apply isn't given the key just set up|install-stack.sh|-e "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$3" -T gateway node|-T gateway node|FAIL I7: the install finishes
MI29 a config that doesn't parse planned as an empty one|scripts/stack-users-agents.mjs|loaded.exists && !loaded.error ? core.planUsersAgentsChange|loaded.exists ? core.planUsersAgentsChange|FAIL I4: a config that isn't JSON, off
MI30 an apply that fails given the old sentence (an image older than the option)|install-stack.sh|the change didn't finish in the MindStone-Agent image just built (docker compose run gateway exited ${rc}): |the MindStone-Agent image just built couldn't set Users' agents (docker compose run gateway exited ${rc}; it may be older than this option): |FAIL I14: the run stops, naming what the volume now holds
MI31 Users' agents that are on read as unknown (the early read then refuses a same-value rerun)|install-stack.sh|    on {PIPE} off {PIPE} "unknown: "*) printf '%s' "${out}" ;;|    off {PIPE} "unknown: "*) printf '%s' "${out}" ;;|FAIL I13: a rerun with the same value goes ahead
MI32 the existing-install refusal after the build skips the put-back of .env and the stack's files|install-stack.sh|      line="${line#USERS_AGENTS_REFUSED }"\n      fail "--users-agents $2: ${line#* }${volume_note}" ;;|      line="${line#USERS_AGENTS_REFUSED }"\n      [[ "${line}" != "existing_install "* ]] {PIPE}{PIPE} ROLLBACK_FILES_DIR=""\n      fail "--users-agents $2: ${line#* }${volume_note}" ;;|FAIL I16: .env (its byte order mark and CRLF included)
MI33 the gateway's volume read without the override's image name (only <project>-gateway) (#842)|install-stack.sh|  name="$(service_image gateway <<<"${config_json}")"|  name=""|FAIL I17: Users' agents read as off with the override's image
EOT

# edit FILE FIND REPLACE: FIND (escaped as above) must be in FILE exactly once; it is replaced. Exit 1 otherwise.
edit() {
  node -e '
const fs = require("fs");
const unescape = (value) => value.replace(/\\n/g, "\n").replace(/\{PIPE\}/g, "|");
const [path, find, replace] = [process.argv[1], unescape(process.argv[2]), unescape(process.argv[3])];
const text = fs.readFileSync(path, "utf8");
const count = text.split(find).length - 1;
if (count !== 1) { console.error(`found ${count} times in ${path}`); process.exit(1); }
fs.writeFileSync(path, text.replace(find, () => replace));
' "$1" "$2" "$3"
}

# The copy: its own scripts/, deploy/, Dockerfile and installers; packages/ linked (the built core, read only).
mkdir -p "${WORK}/tree"
rsync -a "${PROJECT_ROOT}/scripts" "${PROJECT_ROOT}/deploy" "${WORK}/tree/"
cp "${PROJECT_ROOT}/install-stack.sh" "${PROJECT_ROOT}/install-stack.ps1" "${PROJECT_ROOT}/Dockerfile" "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/packages" "${WORK}/tree/packages"
restore() { cp "${PROJECT_ROOT}/$1" "${WORK}/tree/$1"; }

# The parse sweep, before anything runs: every mutant's text is found exactly once, each has an expected failure, and
# no name is used twice. A mutant that fails here doesn't count as killed.
sweep_bad=0
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  cp "${PROJECT_ROOT}/${file}" "${WORK}/sweep"
  edit "${WORK}/sweep" "${find}" "${replace}" 2>/dev/null || { echo "SWEEP: ${name}: its text is not found exactly once in ${file}"; sweep_bad=$((sweep_bad + 1)); }
  [[ -n "${expect}" ]] || { echo "SWEEP: ${name}: no expected failure"; sweep_bad=$((sweep_bad + 1)); }
done <<<"${MUTANTS}"
dupes="$(printf '%s\n' "${MUTANTS}" | awk -F'|' 'NF > 1 { split($1, w, " "); print w[1] }' | sort | uniq -d)"
[[ -z "${dupes}" ]] || { echo "SWEEP: mutant names used twice: ${dupes}"; sweep_bad=$((sweep_bad + 1)); }
[[ ${sweep_bad} -eq 0 ]] || anchors_only || { echo "Installer users agents mutation check failed: the parse sweep found ${sweep_bad} problem(s)."; exit 1; }
anchors_only || echo "parse sweep: $(printf '%s\n' "${MUTANTS}" | grep -c '|') mutants, each found once"
if [[ "${MUTANT_SWEEP_ONLY:-}" == "1" ]]; then REACHED_END=1; exit 0; fi

run_smoke() {
  (TREE="${WORK}/tree" "${BASH}" "${WORK}/tree/scripts/smoke-installer-users-agents.sh" </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  [[ "$(tail -n 1 "${WORK}/smoke.log")" == "Installer users agents smoke test passed." ]]
}
if ! anchors_only; then
  if ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -E '^FAIL' "${WORK}/smoke.log" | head -20; tail -5 "${WORK}/smoke.log"; exit 1; fi
  echo "unmutated copy: smoke passes ($(grep -c '^ok: ' "${WORK}/smoke.log") checks)"
fi

parsed=()
killed=0
ran=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if ! anchors_only && [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  ran=$((ran + 1))
  restore "${file}"
  if ! edit "${WORK}/tree/${file}" "${find}" "${replace}" 2>"${WORK}/edit.log"; then
    anchors_only && anchors_stale "${name}" "text not found once"
    broken+=("${name} (text not found once)"); restore "${file}"; continue
  fi
  if anchors_only; then anchors_ok; restore "${file}"; continue; fi
  # The mutated file parses: a mutant that breaks the syntax doesn't count as killed.
  case "${file}" in
    *.mjs) node --check "${WORK}/tree/${file}" 2>"${WORK}/check.log" || { broken+=("${name} (node --check fails)"); restore "${file}"; continue; } ;;
    *.sh) bash -n "${WORK}/tree/${file}" 2>"${WORK}/check.log" || { broken+=("${name} (bash -n fails)"); restore "${file}"; continue; } ;;
  esac
  parsed+=("${name}")
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif ! grep -m1 -E '^FAIL' "${WORK}/smoke.log" | grep -qF -- "${expect}"; then
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "WRONG CHECK: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  else
    killed=$((killed + 1))
    echo "killed: ${name} [$(grep -oE '^FAIL I[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
  restore "${file}"
done <<<"${MUTANTS}"
# anchors_finish exits; the EXIT trap above counts a run that stopped before REACHED_END as a failure.
if anchors_only; then REACHED_END=1; anchors_finish installer-users-agents "exactly once"; fi
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "Installer users agents mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
REACHED_END=1
echo "parsed (node --check or bash -n): ${#parsed[@]} of ${ran}"
echo "Installer users agents mutation check passed: all ${killed} mutants killed."
