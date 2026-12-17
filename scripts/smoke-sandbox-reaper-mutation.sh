#!/usr/bin/env bash
# Mutation check for the stray reaper (#659): each rule in sandbox/reap.mjs is broken in a copy, and part 1 of
# scripts/smoke-sandbox-reaper.sh (the made-up process tables) must fail on the check named for it. A mutant that leaves
# the test green, or fails it only some other way, fails this check. A mutant whose copy doesn't parse is an error,
# never a kill. The working tree is never changed. No server, no port, any OS.
# Not covered here: the server's wiring (its start-time read and the call when a command ends). Only the smoke's native
# legs on Linux check that.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-reaper-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Sandbox stray reaper mutation check (#659) =="
FILE="sandbox/reap.mjs"
COPY="${WORK}/reap.mjs"
run_test() { REAP_MODULE="${COPY}" SANDBOX_REAPER_SYNTHETIC_ONLY=1 ./scripts/smoke-sandbox-reaper.sh >"${WORK}/test.log" 2>&1; }

cp "${FILE}" "${COPY}"
anchors_only || run_test || { echo "the unmutated copy fails the test:"; tail -20 "${WORK}/test.log"; exit 1; }
anchors_only || grep -q '^Sandbox reaper smoke: synthetic checks passed.$' "${WORK}/test.log" || { echo "the unmutated copy didn't report a pass"; exit 1; }
anchors_only || echo "unmutated copy: test passes"

# name @@ text to find in reap.mjs (exactly once; \n is a line break) @@ replacement @@ the check that must fail (its name)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
R1 the parent rule is dropped@@    if (e.ppid !== 1) continue;\n@@@@T2 a docker exec process (parent 0) started during the command stays
R1b a parent of 0 is admitted@@    if (e.ppid !== 1) continue;@@    if (e.ppid > 1) continue;@@T2 a docker exec process (parent 0) started during the command stays
R2 the start-time guard is dropped@@    if (!(e.start >= commandStart)) continue;\n@@@@T3 an older child of init (parent 1, started before the command) stays
R2b the start boundary moves past the command's own tick@@e.start >= commandStart@@e.start > commandStart@@T7 a stray started in the command's own clock tick is reaped
R3 the server rule is dropped@@    if (e.pid === serverPid) continue;\n@@@@T6 the server stays
R4 running commands' groups are ignored@@    if (runningGroups.has(e.pgrp)) continue;\n@@@@T5 a running command's group stays
R5 an unknown start time reaps everything init adopted@@  if (!Number.isFinite(commandStart)) return [];@@  commandStart ??= 0;@@T9 without the command's start time nothing is reaped
P1 the name is cut at its first ")"@@  const close = text.lastIndexOf(")");@@  const close = text.indexOf(")");@@T11 stat parsing: a name with spaces and parentheses
P2 the start time is read from field 21@@  const start = Number(fields[19]);@@  const start = Number(fields[18]);@@T11 stat parsing: a name with spaces and parentheses
G1 zombies count as alive@@e.pgrp === pgrp && e.state !== "Z"@@e.pgrp === pgrp@@T12 a group whose members are all zombies is gone
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  name="${line%%@@*}"; rest="${line#*@@}"
  find="${rest%%@@*}"; rest="${rest#*@@}"
  replace="${rest%%@@*}"; expected="${rest#*@@}"
  cp "${FILE}" "${COPY}"
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${COPY}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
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
if anchors_only; then anchors_finish sandbox-reaper "exactly once"; fi

if [[ ${total} -eq 0 ]]; then echo "no mutant was run"; exit 1; fi
if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Sandbox stray reaper mutation check passed (${total} mutants)."
