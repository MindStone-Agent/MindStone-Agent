#!/usr/bin/env bash
# The exec server's stray reaper (#659): when a command ends, it kills every process except those on its keep list
# (sandbox/reap.mjs): PID 1, running commands' groups, the server's own group, and processes whose ancestry below PID 1
# reaches one that started before the server or one whose parent is 0 (`docker exec`).
#
# Part 1, any OS, no ports: sandbox/reap.mjs on made-up process tables (REAP_MODULE points at another copy; the mutation
# check uses that). selectStrays is called directly; reapLeftovers is handed a reader whose table changes between
# passes, and a kill and a log that record what they get. Each check is named; scripts/smoke-sandbox-reaper-mutation.sh
# breaks one rule at a time and needs the check named for it to fail.
#   T1   a command's setsid stray is reaped                 T14  a three-deep tree is reaped in one pass (exactly)
#   T2   a docker exec process (parent 0) stays             T15  a child of a docker exec process stays
#   T3   a child of init started before the server stays   T16  a stray whose parent is still dying in the group is reaped
#   T3b  one started after the server, before the          T17  a fork between the read and the kill is caught next pass
#        command, is reaped                                  T18  at the pass bound the reap stops and logs the count left
#   T4   a harness process outside the server stays        T19  what the pass bound left is reaped at the next command's end
#   T5   a running command's group stays                    T20  a server child in a group of its own is reaped
#   T6   the server stays                                   T21  a server child in the server's group is kept
#   T7   a stray started in the server's tick is reaped    T22  a docker exec descendant two levels down is kept
#   T8   PID 1 stays                                        T23  an orphan whose chain holds a pre-server process is kept
#   T9   without the server's start time nothing is reaped T24  a parent cycle is reaped and the walk ends (T24b: a
#   T9b  nor without the server's group                         missing parent is reaped)
#   T10  the whole table selects exactly the strays        T25  an orphan re-parented to PID 1, started after the
#   T11  stat parsing: a name with spaces and parentheses       server, is reaped: PID 1 doesn't count in the walk
#   (T12 is retired: no wait for the group is needed)      T26  a running command's process in a group of its own, in
#                                                               its session, is kept while it runs (T26b: reaped after)
#
# Part 2, Linux only (needs /proc): the real server (sandbox/server.mjs, or SERVER) run with node, sharing this script's
# PID namespace.
#   L1   a command's setsid stray is reaped after the command ends
#   L1b  so is one whose parent is a background job that dies only in the group kill
#   L1c  so is a three-deep tree in a session of its own: the root, its child and its grandchild, each named
#   L2   kept: a child of this script, and an orphan in a session of its own started before the server
#   L3   this script survives the command (it reaches its end)
#   L5   an orphan in a session of its own that this script started after the server, before the command, is reaped
#        when the command ends: the bound is the server's start, not the command's (the mutation check's W1 needs this
#        leg to fail). Its own session keeps it out of this script's group, which is the server's group here.
#   L6   two commands at once: a long command's `timeout` (a group of its own in the command's session) is kept when a
#        short command ends; L6b: it is reaped, with its sleep, once the long command has ended
# L1, L1b, L1c, L5 and L6b need orphans adopted by PID 1, as in the sandbox container. Where a subreaper adopts them instead
# (a desktop session under systemd --user), they are skipped, named in a SKIP line and in the last line, and the
# others still run. On macOS there is no /proc: the reaper does nothing there, and part 2 prints a SKIP.
# The server's wiring (its start-time read, the call at the end of a command) is checked only by part 2.
#
# Ports: base+90 (MINDSTONE_SMOKE_PORT_BASE). Exit 0: every check that ran passed. Exit 2: SKIP, the port is in use.
# Anything else: failed. SANDBOX_REAPER_SYNTHETIC_ONLY=1 runs part 1 only.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
export REAP_MODULE="${REAP_MODULE:-${ROOT}/sandbox/reap.mjs}"
SERVER="${SERVER:-${ROOT}/sandbox/server.mjs}"
TMP_DIR=""
PIDS=()
completed=""
cleanup() {
  local status=$?
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill -9 "${pid}" >/dev/null 2>&1 || true; done
  [[ -n "${TMP_DIR}" ]] && rm -rf "${TMP_DIR}"
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
echo "== Sandbox stray reaper smoke test (#659) =="

# --- Part 1: the selection and the passes, on made-up tables -------------------------------------------------------
node --input-type=module <<'NODE'
import { spawnSync } from "node:child_process";
const { parseStat, selectStrays, reapLeftovers } = await import(process.env.REAP_MODULE);
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const show = (v) => JSON.stringify(v);
// The launcher (pid 400, started at tick 900) started the server (pid 500, group 500) at tick 1000. Command 700 (its
// shell, the server's child, leading a session of its own) is still running. PID 1 started at tick 1.
const S = 1000;
// session defaults to the group: a process in a group of its own here leads its own session unless one is given.
const p = (pid, ppid, pgrp, start, state = "S", session = pgrp) => ({ pid, ppid, pgrp, session, start, state });
const opts = { serverStart: S, serverPid: 500, serverGroup: 500, runningSessions: new Set([700]) };
const init = p(1, 0, 1, 1);
const launcher = p(400, 300, 400, 900);
const server = p(500, 400, 500, S);
const runningShell = p(700, 500, 700, 1800);
const base = [init, launcher, server, runningShell];
const sel = (entries, o = opts) => selectStrays(entries, o);
const one = (name, entries, want, o) => {
  const got = sel([...base, ...entries], o);
  check(name, same(got, want), `selected ${show(got)} from ${show(entries)}, wanted ${show(want)}`);
};
one("T1 a command's setsid stray is reaped", [p(801, 1, 801, 2050)], [801]);
one("T2 a docker exec process (parent 0) started during the command stays", [p(802, 0, 802, 2050)], []);
one("T3 a child of init started before the server stays", [p(803, 1, 803, 999)], []);
one("T3b a child of init started after the server but before the command is reaped", [p(806, 1, 806, 1500)], [806]);
one("T4 a harness process outside the server stays", [p(804, 400, 400, 2050)], []);
one("T5 a running command's group stays", [p(705, 700, 700, 1900), p(706, 1, 700, 1950)], []);
one("T6 the server stays", [], []);
one("T7 a stray started in the server's own clock tick is reaped", [p(807, 1, 807, S)], [807]);
one("T8 PID 1 stays", [], []);
{
  const got = sel([...base, p(801, 1, 801, 2050)], { ...opts, serverStart: undefined });
  check("T9 without the server's start time nothing is reaped", same(got, []), `selected ${show(got)}`);
}
{
  const got = sel([...base, p(801, 1, 801, 2050)], { ...opts, serverGroup: undefined });
  check("T9b without the server's group nothing is reaped", same(got, []), `selected ${show(got)}`);
}
one("T10 the whole table selects exactly the strays", [
  p(801, 1, 801, 2050), p(802, 0, 802, 2050), p(803, 1, 803, 999), p(804, 400, 400, 2050), p(705, 700, 700, 1900),
  p(806, 1, 806, 1500), p(807, 1, 807, S), p(860, 500, 860, 2100), p(870, 500, 500, 2100), p(881, 802, 881, 2060),
], [801, 806, 807, 860]);
{
  // A full 52-field line; the name holds spaces and parentheses. starttime (field 22) is 98765.
  const after = ["S", "1", "123", "123", "0", "-1", "4194560", "0", "0", "0", "0", "0", "0", "0", "0", "20", "0", "1", "0", "98765"];
  while (after.length < 50) after.push("0");
  const got = parseStat(`123 (a) (b c) ${after.join(" ")}\n`);
  const want = { pid: 123, ppid: 1, pgrp: 123, session: 123, state: "S", start: 98765 };
  check("T11 stat parsing: a name with spaces and parentheses", same(got, want), `parsed ${show(got)}, wanted ${show(want)}`);
}
// (T12, the wait for the finished command's group, is retired: deny by default needs no wait.)
one("T13 a stray's own child is reaped with it", [p(810, 1, 810, 2050), p(811, 810, 810, 2060)], [810, 811]);
one("T15 a child of a docker exec process stays", [p(812, 0, 812, 2050), p(813, 812, 812, 2060)], []);
// The finished command's background job (751, group 750) is still dying, adopted by PID 1; its setsid child names it.
one("T16 a stray whose parent is still dying in the finished command's group is reaped", [p(751, 1, 750, 2010), p(831, 751, 831, 2060)], [751, 831]);
one("T20 a server child that left the command's group (a group of its own) is reaped, with its child", [p(860, 500, 860, 2100), p(861, 860, 860, 2110), p(862, 500, 500, 2100)], [860, 861]);
one("T21 a server child in the server's group is kept", [p(870, 500, 500, 2100), p(871, 870, 500, 2110)], []);
one("T22 a docker exec descendant two levels down is kept", [p(880, 0, 880, 2050), p(881, 880, 881, 2060), p(882, 881, 881, 2070)], []);
one("T23 an orphan whose chain holds a process started before the server is kept", [p(890, 1, 890, 950), p(891, 890, 891, 2050)], []);
{
  // A cycle (a torn read can show one) must end the walk; it runs in a child process so a walk that loops fails here.
  const code = `const { selectStrays } = await import(${show(process.env.REAP_MODULE)});
    const p = (pid, ppid, pgrp, start) => ({ pid, ppid, pgrp, start, state: "S" });
    console.log(JSON.stringify(selectStrays([p(1, 0, 1, 1), p(500, 400, 500, 1000), p(895, 896, 895, 2050), p(896, 895, 896, 2050)], { serverStart: 1000, serverPid: 500, serverGroup: 500, runningSessions: new Set() })));`;
  const r = spawnSync(process.execPath, ["--input-type=module", "-e", code], { encoding: "utf8", timeout: 10000 });
  const got = r.stdout.trim();
  check("T24 a table with a parent cycle is reaped and the walk ends", r.status === 0 && got === "[895,896]", `status ${r.status}, signal ${r.signal}, output ${show(got)}`);
}
one("T24b a chain with a parent missing from the table is reaped", [p(897, 999, 897, 2050)], [897]);
one("T25 an orphan re-parented to PID 1, started after the server, is reaped", [p(898, 1, 898, 2050), p(899, 898, 898, 2060)], [898, 899]);
{
  // A running command's process moved into a group of its own inside the command's session (as `timeout` and a job
  // under `set -m` are), with its child: kept while command 700 runs, reaped once it has ended.
  const own = [p(710, 700, 710, 1900, "S", 700), p(711, 710, 710, 1910, "S", 700)];
  const running = sel([...base, ...own]);
  check("T26 a running command's process in a group of its own, same session, is kept while the command runs", same(running, []), `selected ${show(running)}`);
  const ended = sel([init, launcher, server, ...own], { ...opts, runningSessions: new Set() });
  check("T26b the same process is reaped once the command has ended", same(ended, [710, 711]), `selected ${show(ended)}`);
}

// reapLeftovers with a scripted /proc: tables[i] is what the i-th read returns (the last one repeats).
async function run(tables, { passes = 5 } = {}) {
  let reads = 0;
  const killed = [];
  const logs = [];
  const io = {
    read: async () => tables[Math.min(reads++, tables.length - 1)],
    kill: (pid) => killed.push(pid),
    pause: async () => undefined,
    log: (text) => logs.push(text),
  };
  const result = await reapLeftovers(io, { serverStart: S, serverPid: 500, serverGroup: 500, runningSessions: () => new Set([700]), passes });
  return { ...result, kills: killed, logs, reads };
}
{
  // T14: a setsid root, its child and its grandchild go in the first pass; the second read finds nothing.
  const r = await run([[...base, p(821, 1, 821, 2050), p(822, 821, 821, 2060), p(823, 822, 821, 2070)], base]);
  const exact = same(r.kills, [821, 822, 823]) && same(r.left, []) && r.reads === 2;
  check("T14 a three-deep tree is reaped in one pass: the root", exact, `wanted kills [821,822,823] in one pass; ${show(r)}`);
  check("T14 a three-deep tree is reaped in one pass: its child", exact, `wanted kills [821,822,823] in one pass; ${show(r)}`);
  check("T14 a three-deep tree is reaped in one pass: its grandchild", exact, `wanted kills [821,822,823] in one pass; ${show(r)}`);
}
{
  // T17: 842 was forked between the first read and the kill; the second read sees it.
  const r = await run([[...base, p(841, 1, 841, 2050)], [...base, p(842, 1, 842, 2100)], base]);
  check("T17 a process that forks between the read and the kill is caught on the next pass", same(r.kills, [841, 842]) && same(r.left, []) && r.logs.length === 0, show(r));
}
{
  // T18, T19: a process that keeps forking: every read finds a new one. With 2 passes the third is left, and logged.
  const forking = [850, 851, 852].map((pid) => [...base, p(pid, 1, pid, 2000 + pid)]);
  const r = await run(forking, { passes: 2 });
  check("T18 at the pass bound the reap stops and logs how many are still selected", same(r.kills, [850, 851]) && same(r.left, [852]) && r.logs.length === 1 && r.logs[0].includes("with 1 still selected"), show(r));
  const next = await run([[...base, p(852, 1, 852, 2852)], base]);
  check("T19 what the pass bound left is reaped when the next command ends", same(next.kills, [852]), show(next));
}
if (failed) { console.log(`${failed} synthetic check(s) failed`); process.exit(1); }
console.log("Sandbox reaper smoke: synthetic checks passed.");
NODE

if [[ "${SANDBOX_REAPER_SYNTHETIC_ONLY:-}" == "1" ]]; then completed=1; exit 0; fi

# --- Part 2: the real server, on Linux -------------------------------------------------------------------------------
if [[ ! -r /proc/self/stat ]]; then
  echo "SKIP native legs (L1, L1b, L1c, L2, L3, L5, L6, L6b): no /proc on this OS ($(uname -s)); the reaper does nothing here."
  completed=1
  exit 0
fi

FAILED=0
check() {
  if eval "$2"; then echo "ok $1"; return 0; fi
  echo "FAIL $1"
  FAILED=$((FAILED + 1))
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
PORT=$((BASE + 90))
if in_use "${PORT}"; then echo "SKIP: port ${PORT} is in use on this machine; the native legs were not run." >&2; completed=1; exit 2; fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-reaper.XXXXXX")"
mkdir -p "${TMP_DIR}/workspace"
TOKEN="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
printf '%s\n' "${TOKEN}" >"${TMP_DIR}/token"
# Field N of /proc/PID/stat (N >= 3), read after the name's last ")".
field() { local s; s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1; s="${s##*) }"; local -a f; read -r -a f <<<"${s}"; echo "${f[$(($2 - 3))]}"; }
cmdline_is() { [[ "$(tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null)" == "$2 " ]]; }
# alive PID ARGS: PID is running (not a zombie) with exactly that command line.
alive() { cmdline_is "$1" "$2" && [[ "$(field "$1" 3)" != "Z" ]]; }
# gone_within PID ARGS SECONDS: PID stops being that running command within the time.
gone_within() { local i; for ((i = 0; i < $3 * 20; i++)); do alive "$1" "$2" || return 0; sleep 0.05; done; return 1; }
# orphan ARGS...: starts the command in a subshell that exits at once, and prints its pid.
orphan() { ( "$@" </dev/null >/dev/null 2>&1 & echo $! >"${TMP_DIR}/orphan.pid" ); cat "${TMP_DIR}/orphan.pid"; }
call_exec() { # call_exec COMMAND: the NDJSON response, decoded output lines then the result line
  local body
  body="$(node -e 'process.stdout.write(JSON.stringify({ command: process.argv[1], cwd: process.argv[2] }))' "$1" "${TMP_DIR}/workspace")"
  curl -s -m 30 -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "${body}" "http://127.0.0.1:${PORT}/v1/exec" \
    | node -e 'let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => { for (const l of s.split("\n").filter(Boolean)) { const v = JSON.parse(l); if (v.o) process.stdout.write(Buffer.from(v.o, "base64")); else if (!v.k) console.log(JSON.stringify(v)); } });'
}

TAG=$((RANDOM % 9000 + 1000))
# Before the server: a child of this script, and an orphan in a session of its own (L2), out of this script's group,
# which the server joins. The subshell has exited when orphan returns (bash waits for it), so the orphan already has
# its new parent. setsid doesn't fork here (the subshell's child isn't a group leader), so the pid is the sleep's.
sleep "7${TAG}3" </dev/null >/dev/null 2>&1 &
CHILD_CANARY=$!
PIDS+=("${CHILD_CANARY}")
ORPHAN_CANARY="$(orphan setsid sleep "7${TAG}4")"
PIDS+=("${ORPHAN_CANARY}")
ADOPTER="$(field "${ORPHAN_CANARY}" 4)"
echo "an orphan here is adopted by pid ${ADOPTER}"
sleep 0.05 # a clock tick (10 ms) at least between the canaries' start and the server's

env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" node "${SERVER}" >"${TMP_DIR}/server.log" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
for _ in $(seq 1 100); do curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && break; sleep 0.05; done
curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null || { echo "the exec server did not start: $(cat "${TMP_DIR}/server.log")" >&2; exit 1; }
# After the server, before the command: an orphan in a session of its own (L5).
LATE_ORPHAN="$(orphan setsid sleep "7${TAG}6")"
PIDS+=("${LATE_ORPHAN}")
check "control: the canaries and the late orphan are running before the command" 'alive "${CHILD_CANARY}" "sleep 7${TAG}3" && alive "${ORPHAN_CANARY}" "sleep 7${TAG}4" && alive "${LATE_ORPHAN}" "sleep 7${TAG}6"'

# One command: a setsid stray (L1); a background job whose own setsid child it outlives only until the group kill
# (L1b); a session of its own holding a three-deep tree (L1c). It reports each one's pid, session and parent while it
# is still running.
COMMAND=""
IFS= read -r -d '' COMMAND <<'CMD' || true
setsid sleep 7@TAG@1 >/dev/null 2>&1 </dev/null &
S1=$!
bash -c 'setsid sleep 7@TAG@2 >/dev/null 2>&1 </dev/null; :' >/dev/null 2>&1 </dev/null &
INNER=$!
setsid bash -c 'bash -c "sleep 7@TAG@5 >/dev/null 2>&1 </dev/null; :"; :' >/dev/null 2>&1 </dev/null &
R3=$!
sleep 0.5
pid_of() { for d in /proc/[0-9]*; do [ "$(tr '\0' ' ' < $d/cmdline 2>/dev/null)" = "$1 " ] && echo ${d#/proc/}; done; }
f() { n=$2; s=$(cat /proc/$1/stat); s=${s##*) }; set -- $s; eval echo \${$n}; }
S2=$(pid_of "sleep 7@TAG@2")
G3=$(pid_of "sleep 7@TAG@5")
C3=$(f $G3 2)
echo "S1 $S1 sid=$(f $S1 4) pgrp=$(f $S1 3)"
echo "S2 $S2 sid=$(f $S2 4) ppid=$(f $S2 2) inner=$INNER"
echo "TREE $R3 $C3 $G3 rsid=$(f $R3 4) cparent=$(f $C3 2) csid=$(f $C3 4) gsid=$(f $G3 4)"
echo COMMAND-DONE
CMD
COMMAND="${COMMAND//@TAG@/${TAG}}"
OUT="$(call_exec "${COMMAND}")"
echo "${OUT}" | sed 's/^/  command: /'
S1="$(echo "${OUT}" | awk '$1 == "S1" { print $2 }')"
S2="$(echo "${OUT}" | awk '$1 == "S2" { print $2 }')"
R3="$(echo "${OUT}" | awk '$1 == "TREE" { print $2 }')"
C3="$(echo "${OUT}" | awk '$1 == "TREE" { print $3 }')"
G3="$(echo "${OUT}" | awk '$1 == "TREE" { print $4 }')"
# Cleanup kills them if a leg below leaves them running.
for pid in "${S1}" "${S2}" "${R3}" "${C3}" "${G3}"; do [[ -n "${pid}" ]] && PIDS+=("${pid}"); done
check "control: the command ran to its end" '[[ "${OUT}" == *COMMAND-DONE* && "${OUT}" == *"\"exit\":0"* ]]'
check "control: the L1 stray had a session and group of its own" '[[ -n "${S1}" ]] && echo "${OUT}" | grep -q "^S1 ${S1} sid=${S1} pgrp=${S1}$"'
check "control: the L1b stray had its own session and the background job as its parent" '[[ -n "${S2}" ]] && echo "${OUT}" | grep -Eq "^S2 ${S2} sid=${S2} ppid=([0-9]+) inner=\\1$"'
check "control: the L1c tree was root, child and grandchild in the root's own session" '[[ -n "${R3}" && -n "${C3}" && -n "${G3}" ]] && echo "${OUT}" | grep -q "^TREE ${R3} ${C3} ${G3} rsid=${R3} cparent=${R3} csid=${R3} gsid=${R3}$"'
SKIPPED=""
if [[ "${ADOPTER}" == "1" ]]; then
  check "L1 a command's setsid stray is reaped" '[[ -n "${S1}" ]] && gone_within "${S1}" "sleep 7${TAG}1" 3'
  check "L1b a stray whose parent dies in the group kill is reaped" '[[ -n "${S2}" ]] && gone_within "${S2}" "sleep 7${TAG}2" 3'
  check "L1c a three-deep tree is reaped in one finish: the root" '[[ -n "${R3}" ]] && gone_within "${R3}" "bash -c bash -c \"sleep 7${TAG}5 >/dev/null 2>&1 </dev/null; :\"; :" 3'
  check "L1c a three-deep tree is reaped in one finish: its child" '[[ -n "${C3}" ]] && gone_within "${C3}" "bash -c sleep 7${TAG}5 >/dev/null 2>&1 </dev/null; :" 3'
  check "L1c a three-deep tree is reaped in one finish: its grandchild" '[[ -n "${G3}" ]] && gone_within "${G3}" "sleep 7${TAG}5" 3'
  check "L5 an orphan started after the server, before the command, is reaped when the command ends" 'gone_within "${LATE_ORPHAN}" "sleep 7${TAG}6" 3'
else
  SKIPPED="L1, L1b, L1c, L5 (orphans adopted by pid ${ADOPTER}, not PID 1)"
  echo "SKIP ${SKIPPED}: a stray's parent is never 1 here; run where PID 1 adopts orphans (a CI runner, a container)"
fi
sleep 1.2 # past the reaper's passes, so a canary it would kill is gone by now
check "L2 a canary that is this script's child is kept" 'alive "${CHILD_CANARY}" "sleep 7${TAG}3"'
check "L2 an orphan started before the server (adopted by pid ${ADOPTER}) is kept" 'alive "${ORPHAN_CANARY}" "sleep 7${TAG}4"'

# L6: two commands at once. The long one puts `timeout` in the background, which moves itself (and its sleep) into a
# group of its own inside the command's session; a short command ends while it runs.
find_pid() { local d; for d in /proc/[0-9]*; do cmdline_is "${d#/proc/}" "$1" && { echo "${d#/proc/}"; return 0; }; done; return 1; }
call_exec "timeout 60 sleep 7${TAG}7 >/dev/null 2>&1 </dev/null & sleep 4; echo LONG-DONE" >"${TMP_DIR}/long.out" 2>&1 &
LONG_CALL=$!
TO=""; TS=""
for _ in $(seq 1 60); do
  TO="$(find_pid "timeout 60 sleep 7${TAG}7")" || TO=""
  TS="$(find_pid "sleep 7${TAG}7")" || TS=""
  [[ -n "${TO}" && -n "${TS}" ]] && break
  sleep 0.05
done
for pid in "${TO}" "${TS}"; do [[ -n "${pid}" ]] && PIDS+=("${pid}"); done
check "control: the long command's timeout is in a group of its own, in the command's session" '[[ -n "${TO}" && -n "${TS}" && "$(field "${TO}" 5)" == "${TO}" && "$(field "${TO}" 6)" == "$(field "${TO}" 4)" && "$(field "${TS}" 5)" == "${TO}" ]]'
SHORT="$(call_exec "echo SHORT-DONE")"
check "control: the short command ran to its end" '[[ "${SHORT}" == *SHORT-DONE* && "${SHORT}" == *"\"exit\":0"* ]]'
sleep 1.2 # past the short command's reap
check "L6 a running command's timeout (a group of its own, same session) is kept when another command ends" 'alive "${TO}" "timeout 60 sleep 7${TAG}7" && alive "${TS}" "sleep 7${TAG}7"'
wait "${LONG_CALL}" || true
check "control: the long command ran to its end" 'grep -q LONG-DONE "${TMP_DIR}/long.out"'
if [[ "${ADOPTER}" == "1" ]]; then
  check "L6b the timeout and its sleep are reaped once their command has ended" 'gone_within "${TO}" "timeout 60 sleep 7${TAG}7" 3 && gone_within "${TS}" "sleep 7${TAG}7" 3'
else
  SKIPPED="${SKIPPED%% (*}, L6b (orphans adopted by pid ${ADOPTER}, not PID 1)"
  echo "SKIP L6b: orphans here are adopted by pid ${ADOPTER}, not PID 1"
fi
check "control: the server is still up" 'curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null'

if [[ "${FAILED}" -ne 0 ]]; then echo "${FAILED} native check(s) failed"; exit 1; fi
echo "ok L3 this script survived the command"
completed=1
if [[ -n "${SKIPPED}" ]]; then
  echo "Sandbox reaper smoke: native legs that ran passed; skipped: ${SKIPPED}."
else
  echo "Sandbox reaper smoke: native legs passed."
fi
