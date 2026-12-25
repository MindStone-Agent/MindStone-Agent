#!/usr/bin/env bash
# Mutation check for the stray reaper (#659). Each keep rule, the walk's guards, the passes and the parser are broken
# in a copy, and scripts/smoke-sandbox-reaper.sh must fail on the check named for it. A mutant that leaves the test green, or fails it only some other way, fails this
# check. A mutant whose copy doesn't parse is an error, never a kill. The working tree is never changed.
#   - sandbox/reap.mjs mutants run part 1 of the smoke (made-up tables): no server, no port, any OS.
#   - W1, a mutant of the server's wiring (the bound back to the finishing command's start), needs part 2 of the smoke,
#     on Linux: the real server copy, one port (base+90). Where there is no /proc, or orphans aren't adopted by PID 1
#     (so L5, its check, is skipped), W1 is reported NOT JUDGED with the reason, by name.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-reaper-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Sandbox stray reaper mutation check (#659) =="
COPY="${WORK}/reap.mjs"
SERVER_DIR="${WORK}/server"
run_test() { REAP_MODULE="${COPY}" SANDBOX_REAPER_SYNTHETIC_ONLY=1 ./scripts/smoke-sandbox-reaper.sh >"${WORK}/test.log" 2>&1; }
run_native() { SERVER="${SERVER_DIR}/server.mjs" ./scripts/smoke-sandbox-reaper.sh >"${WORK}/test.log" 2>&1; }
# edit FILE FIND REPLACE: FIND (\n is a line break) must occur exactly once.
edit() {
  FIND="$2" REPLACE="$3" TARGET="$1" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times: ${process.env.FIND}`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'
}

cp sandbox/reap.mjs "${COPY}"
anchors_only || run_test || { echo "the unmutated copy fails the test:"; tail -20 "${WORK}/test.log"; exit 1; }
anchors_only || grep -q '^Sandbox reaper smoke: synthetic checks passed.$' "${WORK}/test.log" || { echo "the unmutated copy didn't report a pass"; exit 1; }
anchors_only || echo "unmutated copy: test passes"

# name @@ text to find in reap.mjs (exactly once; \n is a line break) @@ replacement @@ the check that must fail (its name)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
K1 the PID 1 keep is dropped@@  const keep = (e) => e.pid === 1 || @@  const keep = (e) => @@T8 PID 1 stays
K2 running commands' sessions are not kept (rule 2)@@runningSessions.has(e.session) || @@@@T5 a running command's group stays
K2b rule 2 keeps running commands' groups only, not their sessions@@runningSessions.has(e.session) || @@runningSessions.has(e.pgrp) || @@T26 a running command's process in a group of its own, same session, is kept while the command runs
K3 the server's group is not kept (rule 3)@@e.pgrp === serverGroup || @@@@T21 a server child in the server's group is kept
K4 the walk doesn't stop at the server@@      if (cur.pid === serverPid || cur.pid === 1) return false;@@      if (cur.pid === 1) return false;@@T20 a server child that left the command's group (a group of its own) is reaped, with its child
K5 PID 1 counts in the walk as started before the server@@      if (cur.pid === serverPid || cur.pid === 1) return false;@@      if (cur.pid === serverPid) return false;@@T25 an orphan re-parented to PID 1, started after the server, is reaped
K6 a parent of 0 doesn't keep (docker exec)@@      if (cur.ppid === 0) return true;\n@@@@T2 a docker exec process (parent 0) started during the command stays
K6b a parent of 0 keeps only the process itself@@      if (cur.ppid === 0) return true;@@      if (cur.ppid === 0 && cur === e) return true;@@T15 a child of a docker exec process stays
K6c a parent of 0 keeps only the process and its child@@      if (cur.ppid === 0) return true;@@      if (cur.ppid === 0 && (cur === e || cur.pid === e.ppid)) return true;@@T22 a docker exec descendant two levels down is kept
K7 starting before the server doesn't keep@@      if (!(cur.start >= serverStart)) return true;\n@@@@T3 a child of init started before the server stays
K7b the start bound moves past the server's own tick@@!(cur.start >= serverStart)@@!(cur.start > serverStart)@@T7 a stray started in the server's own clock tick is reaped
K8 an unknown server start reaps everything@@  if (!Number.isFinite(serverStart) || !Number.isFinite(serverGroup)) return [];@@  serverStart ??= 0;@@T9 without the server's start time nothing is reaped
K8b an unknown server group falls through to the other rules@@  if (!Number.isFinite(serverStart) || !Number.isFinite(serverGroup)) return [];@@  if (!Number.isFinite(serverStart)) return [];@@T9b without the server's group nothing is reaped
K9 the cycle guard is dropped@@      if (seen.has(cur.pid)) return false;\n@@@@T24 a table with a parent cycle is reaped and the walk ends
K11 the walk doesn't go above the process itself@@for (let cur = e; cur !== undefined; cur = byPid.get(cur.ppid))@@for (let cur = e; cur !== undefined; cur = undefined)@@T23 an orphan whose chain holds a process started before the server is kept
K10 a missing parent keeps the chain@@    }\n    return false;\n  };@@    }\n    return true;\n  };@@T24b a chain with a parent missing from the table is reaped
R9 a single pass@@    const next = await io.read();\n    entries = next ?? [];@@    return { killed, left: [] };@@T17 a process that forks between the read and the kill is caught on the next pass
R10 the pass bound stops without a log@@      io.log(`reap stopped at its bound of ${passes} passes with ${pids.length} still selected; each command's end tries again`);\n@@@@T18 at the pass bound the reap stops and logs how many are still selected
P1 the name is cut at its first ")"@@  const close = text.lastIndexOf(")");@@  const close = text.indexOf(")");@@T11 stat parsing: a name with spaces and parentheses
P2 the start time is read from field 21@@  const start = Number(fields[19]);@@  const start = Number(fields[18]);@@T11 stat parsing: a name with spaces and parentheses
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  name="${line%%@@*}"; rest="${line#*@@}"
  find="${rest%%@@*}"; rest="${rest#*@@}"
  replace="${rest%%@@*}"; expected="${rest#*@@}"
  cp sandbox/reap.mjs "${COPY}"
  if ! edit "${COPY}" "${find}" "${replace}"; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! node --check "${COPY}" 2>"${WORK}/parse.log"; then
    echo "ERROR: ${name} does not parse"; cat "${WORK}/parse.log"; survivors+=("${name} (does not parse)"); continue
  fi
  if run_test; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif grep -qF "FAIL ${expected}:" "${WORK}/test.log"; then
    echo "killed: ${name} (FAIL ${expected})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; tail -5 "${WORK}/test.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"
reap_total=${total}
if [[ ${reap_total} -eq 0 ]] && ! anchors_only; then echo "no reap.mjs mutant was run"; exit 1; fi

# W1: the server passes the finishing command's start (read after spawn) as the bound, instead of its own start.
W1_NAME="W1 the bound is back to the finishing command's start"
W1_CHECK="L5 an orphan started after the server, before the command, is reaped when the command ends"
total=$((total + 1))
not_judged=""
rm -rf "${SERVER_DIR}"; mkdir -p "${SERVER_DIR}"
# The server with every module it imports beside it, as sandbox/Dockerfile copies them (git-sealed.mjs, #613).
cp sandbox/server.mjs sandbox/reap.mjs sandbox/git-sealed.mjs "${SERVER_DIR}/"
w1_ok=1
edit "${SERVER_DIR}/server.mjs" '    child = spawn("/bin/bash", ["-c", body.command], { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });\n' '    child = spawn("/bin/bash", ["-c", body.command], { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });\n    child.startTicks = parseStat(readFileSync(`/proc/${child.pid}/stat`, "utf8"))?.start;\n' || w1_ok=0
edit "${SERVER_DIR}/server.mjs" 'async function reapStrays() {' 'async function reapStrays(commandStart) {' || w1_ok=0
edit "${SERVER_DIR}/server.mjs" '    serverStart: SERVER_START,' '    serverStart: commandStart,' || w1_ok=0
edit "${SERVER_DIR}/server.mjs" '    reapStrays().catch(' '    reapStrays(child.startTicks).catch(' || w1_ok=0
if [[ "${w1_ok}" -ne 1 ]]; then
  anchors_only && anchors_stale "${W1_NAME}" "anchor not found once"; echo "BROKEN ANCHOR: ${W1_NAME}"; survivors+=("${W1_NAME} (anchor not found once)")
elif anchors_only; then
  anchors_ok
elif ! node --check "${SERVER_DIR}/server.mjs" 2>"${WORK}/parse.log"; then
  echo "ERROR: ${W1_NAME} does not parse"; cat "${WORK}/parse.log"; survivors+=("${W1_NAME} (does not parse)")
elif [[ ! -r /proc/self/stat ]]; then
  not_judged="${W1_NAME}: no /proc on this OS ($(uname -s)); it needs part 2 of the smoke on Linux"
else
  # The unmutated server first: a kill only counts where the native smoke passes without the mutant, L5 included.
  set +e; SERVER="${PROJECT_ROOT}/sandbox/server.mjs" ./scripts/smoke-sandbox-reaper.sh >"${WORK}/baseline.log" 2>&1; baseline=$?; set -e
  if [[ "${baseline}" -ne 0 ]] || grep -q '^SKIP L1, L1b, L1c, L5' "${WORK}/baseline.log"; then
    not_judged="${W1_NAME}: the unmutated native smoke did not pass with L5 run (exit ${baseline}); its last lines are above"
    tail -8 "${WORK}/baseline.log"
  else
    set +e; run_native; status=$?; set -e
    if [[ "${status}" -eq 2 ]]; then
      echo "ERROR: ${W1_NAME}: the smoke's port is in use"; survivors+=("${W1_NAME} (port in use, not run)")
    elif grep -q '^SKIP L1, L1b, L1c, L5' "${WORK}/test.log"; then
      not_judged="${W1_NAME}: L5 was skipped (orphans here aren't adopted by PID 1)"
    elif [[ "${status}" -eq 0 ]]; then
      echo "SURVIVED: ${W1_NAME}"; survivors+=("${W1_NAME}")
    elif grep -qxF "FAIL ${W1_CHECK}" "${WORK}/test.log"; then
      echo "killed: ${W1_NAME} (FAIL ${W1_CHECK})"
    else
      echo "FAILED ANOTHER WAY: ${W1_NAME} (expected FAIL ${W1_CHECK})"; tail -8 "${WORK}/test.log"
      survivors+=("${W1_NAME} (not killed by its check)")
    fi
  fi
fi
if anchors_only; then anchors_finish sandbox-reaper "exactly once"; fi

if [[ ${total} -eq 0 ]]; then echo "no mutant was run"; exit 1; fi
if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
if [[ -n "${not_judged}" ]]; then
  echo "NOT JUDGED: ${not_judged}"
  echo "Sandbox stray reaper mutation check passed ($((total - 1)) of ${total} mutants killed; 1 not judged here, named above)."
else
  echo "Sandbox stray reaper mutation check passed (${total} mutants)."
fi
