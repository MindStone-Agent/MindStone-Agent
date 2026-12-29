#!/usr/bin/env bash
# Mutation check for the stray reaper (#659, #848). Each keep rule, the walk's guards, the passes, the parser, each
# condition of where it reaps (rule 0) and the test-only /proc root's guards are broken in a copy, and
# scripts/smoke-sandbox-reaper.sh must fail on the check named for it. A mutant that leaves the test green, or fails
# it only some other way, fails this check. A mutant whose copy doesn't parse is an error, not a kill. The working
# tree is left as it is.
#   - K, R and P (sandbox/reap.mjs: the keep rules, the passes, the parser) run part 1 of the smoke (made-up tables):
#     no server, no port, any OS.
#   - G1 to G6 and W1 run part 2: the real server copy against a made-up /proc root, one port (base+90), any OS (W1
#     needs Linux: it reads the command's start from the real /proc). The rule 0 mutants of reap.mjs also run part 1,
#     and must fail on their D row there too. Under that root the server records the stops it would make and signals nothing, so a
#     mutant that turns reaping on (G1 to G4) is judged there without stopping anything real. G6 makes that root signal
#     for real; the tables name only the smoke's own canaries, held so a signaled one stays a zombie.
#   - Part 3 (the server on this host) isn't run with a mutant here: on a bare host, a mutant that reaps would stop
#     other people's processes. Its host rows judge the mutants that turn reaping on only inside the image script's
#     host-analog container (I4, PID 1 bash). With SANDBOX_REAPER_MUTATION_DOCKER=1 on a machine with Docker, each
#     mutant with a container row also runs scripts/smoke-sandbox-reaper-image.sh with its server copy mounted, and
#     must fail there too; without it those container rows are listed by name as not run here.
#   G1 the self check (a) dropped              F1, D1        container: I1's reaping-on control
#   G1b no self check: (a) accepts any pid     F4, D4        container: I4 (host-analog)
#   G2 the parent check of (b) dropped         F5, D5        container: I3
#   G3a the init-name list accepts any name    F4, D4        container: I4 (host-analog)
#   G3b docker-init dropped from the list      F2, D2        container: I2's reaping-on control
#   G3c tini dropped from the list             F3, D3
#   G4 always on: the gate removed, the "off" line left       F4 (a stop recorded)   container: I4 (host-analog)
#   G5 the made-up root honored without the test variable     F6
#   K7f rule 4's "started before the server" keep dropped, with the real server     F1b, T3
#   G6 the made-up root signals for real                      F7 (the canary C1 is gone)
#   W1 the bound back to the finishing command's start        F1 (C1 started after the server, before the command,
#                                                             isn't recorded)            container: I1's L5
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-reaper-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Sandbox stray reaper mutation check (#659, #848) =="
COPY="${WORK}/reap.mjs"
SERVER_DIR="${WORK}/server"
run_test() { REAP_MODULE="${COPY}" SANDBOX_REAPER_SYNTHETIC_ONLY=1 ./scripts/smoke-sandbox-reaper.sh >"${WORK}/test.log" 2>&1; }
# Part 2 only, not part 3: the server copy runs only against the made-up /proc root.
run_fake() { SERVER="${SERVER_DIR}/server.mjs" SANDBOX_REAPER_PARTS="2" ./scripts/smoke-sandbox-reaper.sh >"${WORK}/test.log" 2>&1; }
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
# failed_on LOG CHECK: the log has the check's FAIL line ("FAIL <check>" alone, or followed by ": <detail>").
failed_on() { grep -qxF "FAIL $2" "$1" || grep -qF "FAIL $2: " "$1"; }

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

# The rule 0, made-up root and wiring mutants: a copy of sandbox/*.mjs with one file edited. Each is judged by part 2
# (the server copy against the made-up root) on the F row named, and, where a D row is named, by part 1 on it too.
# name @@ file @@ find @@ replace @@ F row that must fail @@ D row that must fail ("" for none) @@ container row ("" for none)
# A container row written ROW::LINE also needs LINE in the row's inner output (I4 prints it as "  I4: LINE"): the reason
# the row failed, not just that it did.
SERVER_MUTANTS=""
IFS= read -r -d '' SERVER_MUTANTS <<'EOT' || true
G1 the self check (a) is dropped@@reap.mjs@@  if (self.pid === 1) return { on: true, reason: "PID 1 of this process namespace" };\n@@@@F1 (a) its own entry says pid 1: reaping on, C1 recorded, C2 not@@D1 the server as PID 1 of its namespace reaps@@I1
G1b no self check: (a) accepts any pid, so reaping is always on@@reap.mjs@@  if (self.pid === 1) return@@  if (true) return@@F4 parent 1 and PID 1 is systemd: reaping off, nothing recorded@@D4 a child of PID 1 named systemd doesn't reap@@I4::  server: [mindstone-sandbox] reaping on (PID 1 of this process namespace)
G2 the parent check of (b) is dropped@@reap.mjs@@  if (self.ppid === 1 && INITS.has(init))@@  if (INITS.has(init))@@F5 parent 7 under docker-init: reaping off, nothing recorded@@D5 under docker-init, a server whose parent isn't PID 1 doesn't reap@@I3
G3a the init-name list accepts any name@@reap.mjs@@  if (self.ppid === 1 && INITS.has(init))@@  if (self.ppid === 1 && true)@@F4 parent 1 and PID 1 is systemd: reaping off, nothing recorded@@D4 a child of PID 1 named systemd doesn't reap@@I4::  server: [mindstone-sandbox] reaping on (a child of bash, which is PID 1)
G3b docker-init is dropped from the init list@@reap.mjs@@export const INITS = new Set(["docker-init", "tini"]);@@export const INITS = new Set(["tini"]);@@F2 (b) parent 1 and PID 1 is docker-init: reaping on, C1 recorded@@D2 a child of docker-init (PID 1) reaps@@I2
G3c tini is dropped from the init list@@reap.mjs@@export const INITS = new Set(["docker-init", "tini"]);@@export const INITS = new Set(["docker-init"]);@@F3 (b) parent 1 and PID 1 is tini: reaping on, C1 recorded@@D3 a child of tini (PID 1) reaps@@
G4 always on: the gate is removed and the "off" line left as it is@@server.mjs@@  if (!REAPING.on) return;\n@@@@F4 parent 1 and PID 1 is systemd: reaping off, nothing recorded@@@@I4::FAIL H1 a same-uid decoy started after the server, adopted by pid 1, is still running after a command ends
G5 the made-up root is honored without the test variable@@server.mjs@@  if (process.env.MINDSTONE_SANDBOX_FAKE_PROC_TEST !== "1") {@@  if (false) {@@F6 the made-up root without the test variable: exit 1, "test-only", nothing listening@@@@
K7f starting before the server doesn't keep, with the real server@@reap.mjs@@      if (!(cur.start >= serverStart)) return true;\n@@@@F1b kept under the made-up root: C2 (started before the server) and C3 (whose parent started before it)@@T3 a child of init started before the server stays@@
G6 the made-up root signals for real@@server.mjs@@      : (pid) => console.log(`[mindstone-sandbox] test: would stop pid ${pid}`),@@      : (pid) => { try { process.kill(pid, "SIGKILL"); } catch { /* gone */ } },@@F7 C1, recorded under the made-up root, is still running: nothing was signaled@@@@
EOT
DOCKER_JUDGE="${SANDBOX_REAPER_MUTATION_DOCKER:-0}"
container_rows=()
# judge NAME F_ROW D_ROW CONTAINER_ROW: part 2 against ${SERVER_DIR} must fail on F_ROW; part 1 on its reap.mjs must
# fail on D_ROW when one is named; then the container row, when asked for.
judge() {
  local name="$1" expected="$2" synthetic="$3" row="$4" status inner=""
  if [[ "${row}" == *::* ]]; then inner="${row#*::}"; row="${row%%::*}"; fi
  if ! node --check "${SERVER_DIR}/server.mjs" 2>"${WORK}/parse.log" || ! node --check "${SERVER_DIR}/reap.mjs" 2>>"${WORK}/parse.log"; then
    echo "ERROR: ${name} does not parse"; cat "${WORK}/parse.log"; survivors+=("${name} (does not parse)"); return 0
  fi
  set +e; run_fake; status=$?; set -e
  if [[ "${status}" -eq 2 ]]; then
    echo "ERROR: ${name}: the smoke's port is in use"; survivors+=("${name} (port in use, not run)"); return 0
  elif [[ "${status}" -eq 0 ]]; then
    echo "SURVIVED: ${name}"; survivors+=("${name}"); return 0
  elif failed_on "${WORK}/test.log" "${expected}"; then
    echo "killed: ${name} (FAIL ${expected})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; tail -8 "${WORK}/test.log"
    survivors+=("${name} (not killed by its check)"); return 0
  fi
  if [[ -n "${synthetic}" ]]; then
    cp "${SERVER_DIR}/reap.mjs" "${COPY}"
    if run_test; then
      echo "SURVIVED part 1: ${name}"; survivors+=("${name} (survived part 1)"); return 0
    elif failed_on "${WORK}/test.log" "${synthetic}"; then
      echo "killed: ${name} (FAIL ${synthetic})"
    else
      echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${synthetic})"; tail -5 "${WORK}/test.log"
      survivors+=("${name} (not killed by ${synthetic%% *})"); return 0
    fi
  fi
  [[ -n "${row}" ]] || return 0
  if [[ "${DOCKER_JUDGE}" != "1" ]]; then container_rows+=("${name}: ${row}"); return 0; fi
  set +e
  SANDBOX_SERVER_DIR="${SERVER_DIR}" SANDBOX_REAPER_IMAGE_ROWS="${row}" ./scripts/smoke-sandbox-reaper-image.sh >"${WORK}/image.log" 2>&1
  status=$?
  set -e
  if [[ "${status}" -eq 0 ]]; then
    echo "SURVIVED in the container: ${name} (${row})"; survivors+=("${name} (survived ${row})")
  elif grep -q "^FAIL ${row} " "${WORK}/image.log" && { [[ -z "${inner}" ]] || grep -qF "  ${row}: ${inner}" "${WORK}/image.log"; }; then
    echo "killed in the container: ${name} ($(grep -m1 "^FAIL ${row} " "${WORK}/image.log")${inner:+; inside: ${inner#"${inner%%[! ]*}"}})"
  else
    echo "FAILED ANOTHER WAY in the container: ${name} (expected a FAIL ${row} line${inner:+ with \"${inner}\" inside}, exit ${status})"; tail -8 "${WORK}/image.log"
    survivors+=("${name} (not killed by ${row})")
  fi
}
# Readable by any uid: a container row mounts the copy and runs it as the image's user, whatever this host's uid is.
fresh_copy() { rm -rf "${SERVER_DIR}"; mkdir -p "${SERVER_DIR}"; cp sandbox/*.mjs "${SERVER_DIR}/"; chmod 755 "${SERVER_DIR}"; chmod 644 "${SERVER_DIR}"/*.mjs; }

# The unmutated copy first: a kill only counts where part 2 passes without the mutant (part 1 passed above).
if ! anchors_only; then
  fresh_copy
  set +e; run_fake; baseline=$?; set -e
  if [[ "${baseline}" -ne 0 ]] || ! grep -q '^Sandbox reaper smoke: made-up /proc root checks passed.$' "${WORK}/test.log"; then
    echo "the unmutated server copy fails part 2 (exit ${baseline}):"; tail -20 "${WORK}/test.log"; exit 1
  fi
  echo "unmutated server copy: part 2 passes"
  # And through the container rows, mounted as each mutant is: a container kill only counts where these rows pass.
  if [[ "${DOCKER_JUDGE}" == "1" ]]; then
    set +e; SANDBOX_SERVER_DIR="${SERVER_DIR}" SANDBOX_REAPER_IMAGE_ROWS="I1 I2 I3 I4" ./scripts/smoke-sandbox-reaper-image.sh >"${WORK}/image.log" 2>&1; baseline=$?; set -e
    if [[ "${baseline}" -ne 0 ]]; then echo "the unmutated server copy fails the container rows (exit ${baseline}):"; tail -20 "${WORK}/image.log"; exit 1; fi
    echo "unmutated server copy: container rows I1 to I4 pass"
  fi
fi
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  name="${line%%@@*}"; rest="${line#*@@}"
  file="${rest%%@@*}"; rest="${rest#*@@}"
  find="${rest%%@@*}"; rest="${rest#*@@}"
  replace="${rest%%@@*}"; rest="${rest#*@@}"
  expected="${rest%%@@*}"; rest="${rest#*@@}"
  synthetic="${rest%%@@*}"; row="${rest#*@@}"
  fresh_copy
  if ! edit "${SERVER_DIR}/${file}" "${find}" "${replace}"; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  judge "${name}" "${expected}" "${synthetic}" "${row}"
done <<<"${SERVER_MUTANTS}"

# W1: the server passes the finishing command's start (read after spawn) as the bound, instead of its own start.
W1_NAME="W1 the bound is back to the finishing command's start"
total=$((total + 1))
fresh_copy
w1_ok=1
edit "${SERVER_DIR}/server.mjs" '    child = spawn("/bin/bash", ["-c", body.command], { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });\n' '    child = spawn("/bin/bash", ["-c", body.command], { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });\n    child.startTicks = parseStat(readFileSync(`/proc/${child.pid}/stat`, "utf8"))?.start;\n' || w1_ok=0
edit "${SERVER_DIR}/server.mjs" 'async function reapStrays() {' 'async function reapStrays(commandStart) {' || w1_ok=0
edit "${SERVER_DIR}/server.mjs" '    serverStart: SERVER_START,' '    serverStart: commandStart,' || w1_ok=0
edit "${SERVER_DIR}/server.mjs" '    reapStrays().catch(' '    reapStrays(child.startTicks).catch(' || w1_ok=0
if [[ "${w1_ok}" -ne 1 ]]; then
  anchors_only && anchors_stale "${W1_NAME}" "anchor not found once"; echo "BROKEN ANCHOR: ${W1_NAME}"; survivors+=("${W1_NAME} (anchor not found once)")
elif anchors_only; then
  anchors_ok
elif [[ ! -r /proc/self/stat ]]; then
  # W1 reads the command's start from the real /proc; without one its copy fails every command another way.
  echo "NOT JUDGED here: ${W1_NAME}: no /proc on this OS ($(uname -s)); it needs F1 on Linux, or I1's L5 in the image"
  total=$((total - 1))
else
  judge "${W1_NAME}" "F1 (a) its own entry says pid 1: reaping on, C1 recorded, C2 not" "" "I1"
fi
if anchors_only; then anchors_finish sandbox-reaper "exactly once"; fi

if [[ ${total} -eq 0 ]]; then echo "no mutant was run"; exit 1; fi
if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
if [[ ${#container_rows[@]} -gt 0 ]]; then
  echo "Container rows not run here (they need Docker; SANDBOX_REAPER_MUTATION_DOCKER=1 runs them):"
  printf ' - %s\n' "${container_rows[@]}"
fi
echo "Sandbox stray reaper mutation check passed (${total} mutants killed by their named check)."
