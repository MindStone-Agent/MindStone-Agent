#!/usr/bin/env bash
# Mutation check for install-stack.ps1's per-agent sandbox rules (#396, S5b2): each mutant breaks one rule of plan 2.25
# part 5 in a copy of install-stack.ps1 (a flag's refusal and its reason by host, the refusal with -Uninstall, C8b's
# triggers, order and reach, -NoAgentSandboxes' line, the fallback line, the verdict keys and their .env form, the two
# clear lists, the Compose pattern), and scripts/test-install-project-rules.ps1, run on that copy (INSTALLER_PS1), must
# fail the row named for it: its "FAIL: <row>" line, with the test run to its end ("N check(s) failed."). A run that
# stops before its end is NOT KILLED, whatever it printed; so is a failure of some other row only. The working tree is
# never changed, and no row the test runs reaches docker.
#
# Each mutant: its name, the row that must fail, then pairs of a text to find in install-stack.ps1 (exactly once, each
# edit seeing the ones before it) and its replacement. A mutant line has no raw "|": a literal pipe is written {PIPE}.
# Before anything runs, every mutant's anchors are checked, and the unmutated file must pass the test whole first.
# MUTANT_FILTER=<regex>: only the mutants whose names match. MUTATION_EXPECT=<n> (default: every mutant run) fails a run
# that kills fewer; a run of none, or one that kills none, fails.
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): runs nothing; only the anchor check, which also checks that
# each named row is a row of the test. Full mode needs pwsh and runs only in a test lane (MINDSTONE_TEST_LANE).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-agent-sandboxes-ps1-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== install-stack.ps1 per-agent sandboxes mutation check =="
P=install-stack.ps1
TEST=scripts/test-install-project-rules.ps1

# row_in_test ROW: the test has a Row of that exact name (its quotes doubled, as PowerShell writes them).
row_in_test() {
  python3 -I - "$1" "${TEST}" <<'PY'
import sys
name = sys.argv[1].replace("'", "''")
sys.exit(0 if ("Row '" + name + "' {") in open(sys.argv[2]).read() else 1)
PY
}

M_NAMES=(); M_EXPECT=()
# mutant NAME ROW FIND REPLACE [FIND REPLACE...]
mutant() {
  local name="$1" row="$2" arg raw=""
  shift 2
  for arg in "$@"; do [[ "${arg}" != *"|"* ]] || raw=1; done
  if anchors_only; then
    if [[ -n "${raw}" ]]; then anchors_stale "${name}" "a text has a raw | (write it as {PIPE})"; return 0; fi
    if ! row_in_test "${row}"; then anchors_stale "${name}" "no row named \"${row}\" in ${TEST}"; return 0; fi
    while (( $# >= 2 )); do anchors_edit "${P}" "${1//\{PIPE\}/|}" "${2//\{PIPE\}/|}"; shift 2; done
    anchors_mutant "${name}"
    return 0
  fi
  local idx=${#M_NAMES[@]}
  M_NAMES+=("${name}"); M_EXPECT+=("${row}")
  if [[ -n "${raw}" ]]; then printf 'RAW\0' >"${WORK}/edits-${idx}"; return 0; fi
  : >"${WORK}/edits-${idx}"
  for arg in "$@"; do printf '%s\0' "${arg//\{PIPE\}/|}" >>"${WORK}/edits-${idx}"; done
}

# --- The flags and the host's reason (A2, A4) ------------------------------------------------------------------------
mutant "the reason on Windows is C8a's line" "per-agent: on Windows the reason is the untested-engine text, in both flags' refusals" \
  '        if ($OnWindows) { return $AgentEngineUntested }' '        if ($OnWindows) { return $AgentPs1NotHere }'
mutant "the untested text reworded" "per-agent: on Windows the reason is the untested-engine text, in both flags' refusals" \
  "\$AgentEngineUntested = \"per-agent sandboxes haven't been tested on this engine yet\"" "\$AgentEngineUntested = \"per-agent sandboxes haven't been tested yet\""
mutant "the refusal without Nothing was changed" "per-agent: on Windows the reason is the untested-engine text, in both flags' refusals" \
  'return "${Flag}: $(Get-AgentSandboxesReason). Nothing was changed."' 'return "${Flag}: $(Get-AgentSandboxesReason)."'
mutant "the reason off Windows is the untested text" "per-agent: off Windows the reason is C8a's line, in both flags' refusals" \
  $'        return $AgentPs1NotHere\n    }' $'        return $AgentEngineUntested\n    }'
mutant "C8a's line reworded" "per-agent: off Windows the reason is C8a's line, in both flags' refusals" \
  "on macOS and Linux install-stack.sh does\"" "use install-stack.sh on macOS and Linux\""
mutant "-AgentSandboxes accepted" "per-agent: -AgentSandboxes is refused here with this host's reason, and .env is unchanged" \
  "        if (\$AgentSandboxes) { Exit-Install (Get-AgentSandboxesRefusal '-AgentSandboxes') }" "        if (\$false) { Exit-Install (Get-AgentSandboxesRefusal '-AgentSandboxes') }"
mutant "-ProjectAgent accepted" "per-agent: -ProjectAgent is refused here with this host's reason, and .env is unchanged" \
  "        if (\$PSBoundParameters.ContainsKey('ProjectAgent')) { Exit-Install" "        if (\$false) { Exit-Install"
mutant "the flags with -Uninstall not refused" "per-agent: -AgentSandboxes, -NoAgentSandboxes and -ProjectAgent are each refused with -Uninstall" \
  "        if ((\$Uninstall -or (Test-TruthyEnv 'MINDSTONE_UNINSTALL')) -and (" "        if (\$false -and ("
mutant "-NoAgentSandboxes with -Uninstall not refused" "per-agent: -AgentSandboxes, -NoAgentSandboxes and -ProjectAgent are each refused with -Uninstall" \
  '($AgentSandboxes -or $NoAgentSandboxes -or $PSBoundParameters' '($AgentSandboxes -or $PSBoundParameters'
mutant "-ProjectAgent with -Uninstall not refused" "per-agent: -AgentSandboxes, -NoAgentSandboxes and -ProjectAgent are each refused with -Uninstall" \
  "(\$AgentSandboxes -or \$NoAgentSandboxes -or \$PSBoundParameters.ContainsKey('ProjectAgent'))) {" "(\$AgentSandboxes -or \$NoAgentSandboxes)) {"
mutant "MINDSTONE_UNINSTALL not read with the flags" "per-agent: each of the three is refused with MINDSTONE_UNINSTALL=1 too" \
  "        if ((\$Uninstall -or (Test-TruthyEnv 'MINDSTONE_UNINSTALL')) -and (" "        if ((\$Uninstall) -and ("

# --- C8b, C8c (A3, A6) -----------------------------------------------------------------------------------------------
C8B=$'        if (Test-AgentSandboxesStored $S.EnvFile) { Exit-Install $AgentSandboxesStored }\n'
STORED_END=$'            Exit-Install "$ProjectNotYet MINDSTONE_PROJECT_DIR is set in $($S.EnvFile): run with -NoProject to remove it."\n        }\n'
mutant "C8b removed" "per-agent: C8b: MINDSTONE_AGENT_SANDBOXES=1 is refused with C8b's text, before the stored-project refusal" \
  "${C8B}" ''
mutant "C8b after the stored-project refusal" "per-agent: C8b: MINDSTONE_AGENT_SANDBOXES=1 is refused with C8b's text, before the stored-project refusal" \
  "${C8B}" '' "${STORED_END}" "${STORED_END}${C8B}"
mutant "C8b's text reworded" "per-agent: C8b: MINDSTONE_AGENT_SANDBOXES=1 is refused with C8b's text, before the stored-project refusal" \
  'or remove them with install-stack.sh --no-agent-sandboxes.'"'" 'or remove them with --no-agent-sandboxes.'"'"
mutant "the fresh per-agent record not read" "per-agent: C8b: MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent is refused with C8b's text" \
  " -or ((Get-EnvValue \$EnvFile 'MINDSTONE_AGENT_SANDBOXES_FRESH') -ceq 'per-agent')" ''
mutant "a bare install id taken for C8b" "per-agent: a bare MINDSTONE_INSTALL_ID, or a fresh record of shared, isn't C8b" \
  "-ceq '1') -or (" "-ceq '1') -or (Get-EnvValue \$EnvFile 'MINDSTONE_INSTALL_ID') -or ("
mutant "any fresh record taken for C8b" "per-agent: a bare MINDSTONE_INSTALL_ID, or a fresh record of shared, isn't C8b" \
  "-ceq 'per-agent'))" "-cne ''))"
mutant "C8b skipped for -NoAgentSandboxes" "per-agent: C8c: -NoAgentSandboxes with the key set is refused with C8b's text" \
  '        if (Test-AgentSandboxesStored $S.EnvFile) {' '        if (-not $NoAgentSandboxes -and (Test-AgentSandboxesStored $S.EnvFile)) {'
mutant "C8b skipped for an uninstall" "per-agent: C8c: -Uninstall and MINDSTONE_UNINSTALL=1 with the key set are refused with C8b's text" \
  '        if (Test-AgentSandboxesStored $S.EnvFile) {' '        if (-not $uninstallMode -and (Test-AgentSandboxesStored $S.EnvFile)) {'
mutant "-NoAgentSandboxes says nothing" "per-agent: -NoAgentSandboxes without the key only logs that there is nothing to remove" \
  "        if (\$NoAgentSandboxes) { Write-InstallLog '-NoAgentSandboxes:" "        if (\$false) { Write-InstallLog '-NoAgentSandboxes:"
mutant "-NoAgentSandboxes' line on every run" "per-agent: -NoAgentSandboxes without the key only logs that there is nothing to remove" \
  "        if (\$NoAgentSandboxes) { Write-InstallLog '-NoAgentSandboxes:" "        if (\$true) { Write-InstallLog '-NoAgentSandboxes:"

# --- The fallback line (A2) ------------------------------------------------------------------------------------------
mutant "the fallback with C8a's line on Windows" "per-agent: a fresh install on Windows says it uses the shared sandbox, with the untested text" \
  'so this install uses the shared sandbox: $(Get-AgentSandboxesReason)."' 'so this install uses the shared sandbox: $AgentPs1NotHere."'
mutant "the fallback with the untested text off Windows" "per-agent: a fresh install off Windows says it uses the shared sandbox, with C8a's line" \
  'so this install uses the shared sandbox: $(Get-AgentSandboxesReason)."' 'so this install uses the shared sandbox: $AgentEngineUntested."'
mutant "the fallback unless a config is present" "per-agent: no fallback line when the gateway volume holds a config, or can't be read" \
  "        if (\$ConfigState -ceq 'absent') {" "        if (\$ConfigState -cne 'present') {"

# --- The verdict keys (A1) -------------------------------------------------------------------------------------------
mutant "the verdict's class inferred" "per-agent: the verdict on Windows: class unknown, refused with the untested text, the time; five cleared" \
  "Write-EnvValue \$EnvFile 'MINDSTONE_ENGINE_CLASS' 'unknown'" "Write-EnvValue \$EnvFile 'MINDSTONE_ENGINE_CLASS' 'windows'"
mutant "the verdict without refused:" "per-agent: the verdict on Windows: class unknown, refused with the untested text, the time; five cleared" \
  '(ConvertTo-EnvSafe "refused:$(Get-AgentSandboxesReason)")' '(ConvertTo-EnvSafe "$(Get-AgentSandboxesReason)")'
mutant "the verdict's time not in install-stack.sh's format" "per-agent: the verdict on Windows: class unknown, refused with the untested text, the time; five cleared" \
  "[DateTime]::UtcNow.ToString(\"yyyy-MM-dd'T'HH:mm:ss'Z'\"" "[DateTime]::UtcNow.ToString(\"yyyy-MM-dd HH:mm:ss\""
mutant "the verdict's LSM key kept" "per-agent: the verdict on Windows: class unknown, refused with the untested text, the time; five cleared" \
  "'MINDSTONE_ENGINE_SECCOMP', 'MINDSTONE_ENGINE_LSM')) { Clear-EnvValue \$EnvFile \$key }" "'MINDSTONE_ENGINE_SECCOMP')) { Clear-EnvValue \$EnvFile \$key }"
mutant "the verdict clears the install id" "per-agent: the verdict on Windows: class unknown, refused with the untested text, the time; five cleared" \
  "        Write-EnvValue \$EnvFile 'MINDSTONE_ENGINE_CLASS' 'unknown'" "        Write-EnvValue \$EnvFile 'MINDSTONE_ENGINE_CLASS' 'unknown'; Clear-EnvValue \$EnvFile 'MINDSTONE_INSTALL_ID'"
mutant "the verdict always the untested text" "per-agent: the verdict off Windows: class unknown, refused with C8a's line, the time; five cleared" \
  '(ConvertTo-EnvSafe "refused:$(Get-AgentSandboxesReason)")' '(ConvertTo-EnvSafe "refused:$AgentEngineUntested")'
mutant "env_safe lets a dollar through" "per-agent: the verdict is written as install-stack.sh's env_safe writes a value" \
  "'[^A-Za-z0-9 ._:,;()/+=@''-]'" "'[^A-Za-z0-9 ._:,;()/+=@''\$-]'"
mutant "env_safe keeps line breaks" "per-agent: the verdict is written as install-stack.sh's env_safe writes a value" \
  "(\$Text -replace \"[\`r\`n]\", '')" '($Text)'
mutant "env_safe without its 200-character cap" "per-agent: the verdict is written as install-stack.sh's env_safe writes a value" \
  '        if ($safe.Length -gt 200) {' '        if ($safe.Length -gt 300) {'

# --- The clear lists (C6, B2) ----------------------------------------------------------------------------------------
mutant "-Uninstall keeps MINDSTONE_PROJECT_AGENT" "per-agent: -Uninstall clears MINDSTONE_PROJECT_AGENT and the eight verdict keys, keeping the id and gids" \
  $'\'MINDSTONE_PROJECT_ID\', \'MINDSTONE_PROJECT_AGENT\')) { Clear-EnvValue $S.EnvFile $key }\n            # The engine verdict goes too' \
  $'\'MINDSTONE_PROJECT_ID\')) { Clear-EnvValue $S.EnvFile $key }\n            # The engine verdict goes too'
mutant "-Uninstall keeps the verdict keys" "per-agent: -Uninstall clears MINDSTONE_PROJECT_AGENT and the eight verdict keys, keeping the id and gids" \
  $'            foreach ($key in $EngineVerdictKeys) { Clear-EnvValue $S.EnvFile $key }\n' ''
mutant "-NoProject keeps MINDSTONE_PROJECT_AGENT" "per-agent: -NoProject's clear list clears MINDSTONE_PROJECT_AGENT with the project keys" \
  $'\'MINDSTONE_PROJECT_ID\', \'MINDSTONE_PROJECT_AGENT\')) { Clear-EnvValue $S.EnvFile $key }\n        }' \
  $'\'MINDSTONE_PROJECT_ID\')) { Clear-EnvValue $S.EnvFile $key }\n        }'

# --- The Compose pattern (E, A7) -------------------------------------------------------------------------------------
mutant "MINDSTONE_UPDATER reaches docker compose" "per-agent: MINDSTONE_UPDATER from the session is kept out of docker compose (A7)" \
  '{PIPE}MINDSTONE_LOCAL_SOURCE{PIPE}MINDSTONE_UPDATER{PIPE}' '{PIPE}MINDSTONE_LOCAL_SOURCE{PIPE}'
mutant "the engine keys reach docker compose" "per-agent: the per-agent and engine keys are kept out of docker compose, and the pattern is anchored" \
  "{PIPE}MINDSTONE_ENGINE_.*)\$'" ")\$'"
mutant "the pattern unanchored at its start" "per-agent: the per-agent and engine keys are kept out of docker compose, and the pattern is anchored" \
  "\$ComposeEnvPattern = '^(" "\$ComposeEnvPattern = '("

if anchors_only; then anchors_finish install-agent-sandboxes-ps1 "exactly once"; fi

total=${#M_NAMES[@]}
if [[ ${total} -eq 0 ]]; then echo "install-stack.ps1 per-agent sandboxes mutation check failed: no mutant is listed."; exit 1; fi
# apply SRC DST EDITS: DST is SRC with each FIND replaced (exactly once, in order); exit 3 when a FIND isn't there once,
# or when the mutant line had a raw |.
apply() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import sys
src, dst, edits = sys.argv[1:]
parts = open(edits, "rb").read().decode().split("\0")[:-1]
if parts == ["RAW"]:
    print("a text has a raw | (write it as {PIPE})")
    sys.exit(3)
if len(parts) == 0 or len(parts) % 2:
    print(f"{len(parts)} texts: each text to find needs its replacement")
    sys.exit(3)
text = open(src).read()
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
for i in "${!M_NAMES[@]}"; do
  why=""
  if ! why="$(apply "${PROJECT_ROOT}/${P}" "${WORK}/anchors-check" "${WORK}/edits-${i}" 2>&1)"; then
    stale=$((stale + 1)); echo "STALE ANCHOR: ${M_NAMES[i]}: ${why}"
  elif ! row_in_test "${M_EXPECT[i]}"; then
    stale=$((stale + 1)); echo "STALE ANCHOR: ${M_NAMES[i]}: no row named \"${M_EXPECT[i]}\" in ${TEST}"
  fi
done
if [[ ${stale} -gt 0 ]]; then echo "install-stack.ps1 per-agent sandboxes mutation check failed: ${stale} of ${total} mutants have a stale anchor (nothing was run)."; exit 1; fi
echo "anchors: all ${total} mutants match exactly once"
# Full mode runs only inside a test lane on the test host, which sets MINDSTONE_TEST_LANE. Anchors-only mode (above)
# runs anywhere.
if [[ -z "${MINDSTONE_TEST_LANE:-}" ]]; then
  echo "install-stack.ps1 per-agent sandboxes mutation check refused: full mode runs only inside a test lane on the test host (which sets MINDSTONE_TEST_LANE). Elsewhere, run it with MUTATION_ANCHORS_ONLY=1."
  exit 2
fi
if ! command -v pwsh >/dev/null 2>&1; then
  echo "install-stack.ps1 per-agent sandboxes mutation check can't run here: pwsh isn't installed (the test host installs it in user space)."
  exit 2
fi

# run_test LOG [INSTALLER_PS1]: the test, whole, with its output in LOG; prints its exit code.
run_test() {
  local log="$1" rc=0
  if [[ $# -ge 2 ]]; then
    env INSTALLER_PS1="$2" perl -e 'alarm 600; exec @ARGV' pwsh -NoProfile -File "${PROJECT_ROOT}/${TEST}" </dev/null >"${log}" 2>&1 || rc=$?
  else
    perl -e 'alarm 600; exec @ARGV' pwsh -NoProfile -File "${PROJECT_ROOT}/${TEST}" </dev/null >"${log}" 2>&1 || rc=$?
  fi
  printf '%s' "${rc}"
}
# verdict LOG ROW: killed (the row's own FAIL line, in a test that reached its end), or what it was instead.
verdict() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys
log, row = sys.argv[1], sys.argv[2]
lines = [line.rstrip("\r\n") for line in open(log, errors="replace")]
ended = any(re.fullmatch(r"[0-9]+ check\(s\) failed\.", line) for line in lines)
fails = [line for line in lines if line.startswith("FAIL: ")]
named = any(line == "FAIL: " + row or line.startswith("FAIL: " + row + " (") for line in fails)
if not ended:
    print("NOT KILLED: the test stopped before its end; it ends: " + " / ".join(lines[-3:])[:300])
elif named:
    print("killed")
else:
    print("NOT KILLED BY NAME: first failure: " + (fails[0][:160] if fails else "none"))
PY
}

base_rc="$(run_test "${WORK}/base.log")"
if [[ "${base_rc}" != 0 ]] || ! grep -q '^Install project rules test passed: [0-9]* checks\.$' "${WORK}/base.log"; then
  echo "REFUSED: the unmutated file fails the test (exit ${base_rc}), so a killed mutant would prove nothing:"
  grep -E '^FAIL' "${WORK}/base.log" | head -20 || true
  tail -n 5 "${WORK}/base.log" || true
  exit 1
fi
echo "unmutated file: $(grep '^Install project rules test passed:' "${WORK}/base.log")"

killed=0; bad=(); ran=0; filtered=0
for i in "${!M_NAMES[@]}"; do
  if [[ -n "${MUTANT_FILTER:-}" && ! "${M_NAMES[i]}" =~ ${MUTANT_FILTER} ]]; then filtered=$((filtered + 1)); continue; fi
  ran=$((ran + 1))
  mkdir -p "${WORK}/m-${i}"
  copy="${WORK}/m-${i}/install-stack.ps1"
  result=""
  if ! why="$(apply "${PROJECT_ROOT}/${P}" "${copy}" "${WORK}/edits-${i}" 2>&1)"; then
    result="BROKEN: ${why}"
  elif cmp -s "${PROJECT_ROOT}/${P}" "${copy}"; then
    result="BROKEN: the edit changed nothing"
  else
    rc="$(run_test "${WORK}/test-${i}.log" "${copy}")"
    if [[ "${rc}" == 0 ]]; then result="SURVIVED"; else result="$(verdict "${WORK}/test-${i}.log" "${M_EXPECT[i]}")" || result="NOT KILLED: the verdict couldn't be read from the test's log"; fi
  fi
  if [[ "${result}" == killed ]]; then
    killed=$((killed + 1)); echo "killed: ${M_NAMES[i]} [FAIL: ${M_EXPECT[i]}]"
  else
    bad+=("${M_NAMES[i]}: ${result}"); echo "${result%%:*}: ${M_NAMES[i]}"
  fi
done
not_run_text="$((total - ran)) of ${total} listed mutants not run (${filtered} left out by MUTANT_FILTER)"
if [[ ${ran} -eq 0 ]]; then echo "install-stack.ps1 per-agent sandboxes mutation check failed: no mutant ran (check MUTANT_FILTER)."; exit 1; fi
if [[ ${killed} -eq 0 ]]; then printf 'NOT A KILL: %s\n' "${bad[@]}"; echo "install-stack.ps1 per-agent sandboxes mutation check failed: no mutant was killed."; exit 1; fi
expect_kills="${MUTATION_EXPECT:-${ran}}"
if [[ ${#bad[@]} -gt 0 || ${killed} -lt ${expect_kills} ]]; then
  [[ ${#bad[@]} -eq 0 ]] || printf 'NOT A KILL: %s\n' "${bad[@]}"
  echo "install-stack.ps1 per-agent sandboxes mutation check failed: ${killed} of ${ran} killed by name (${expect_kills} expected); ${not_run_text}."
  exit 1
fi
echo "install-stack.ps1 per-agent sandboxes mutation check passed: all ${killed} mutants run were killed by the row named for them; ${not_run_text}."
