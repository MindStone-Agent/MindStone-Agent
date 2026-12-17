#!/usr/bin/env bash
# The exec server's stray reaper (#659): when a command ends, it kills what commands left behind, and nothing else.
#
# Part 1, any OS, no ports: sandbox/reap.mjs on made-up process tables (REAP_MODULE points at another copy; the mutation
# check uses that). selectStrays is called directly; reapLeftovers is handed a reader whose table changes between
# passes, and a kill and a log that record what they get. Each check is named; scripts/smoke-sandbox-reaper-mutation.sh
# breaks one rule at a time and needs the check named for it to fail.
#   T1   a command's setsid stray is reaped               T10  the whole table selects exactly the strays
#   T2   a docker exec process (parent 0) stays           T11  stat parsing: a name with spaces and parentheses
#   T3   a child of init started before the server stays T12  a group whose members are all zombies is gone
#   T3b  one started after the server, before the        T13  a stray's own child is reaped with it
#        command, is reaped                                T14  a three-deep tree is reaped in one finish (each named)
#   T4   a harness process outside the server stays      T15  a child of a docker exec process stays
#   T5   a running command's group stays                  T16  a stray whose parent is still dying in the group is reaped
#   T6   the server stays                                 T17  a fork between the read and the kill is caught next pass
#   T7   a stray started in the server's tick is reaped  T18  at the pass bound the reap stops and logs the count left
#   T8   PID 1 stays                                      T19  what the pass bound left is reaped at the next command's end
#   T9   without the server's start time nothing is reaped
#
# Part 2, Linux only (needs /proc): the real server (sandbox/server.mjs, or SERVER) run with node, sharing this script's
# PID namespace.
#   L1   a command's setsid stray is reaped after the command ends
#   L1b  so is one whose parent is a background job that dies only in the group kill
#   L1c  so is a three-deep tree in a session of its own: the root, its child and its grandchild, each named
#   L2   kept: a child of this script, and an orphan started before the server
#   L3   this script survives the command (it reaches its end)
#   L5   an orphan this script started after the server, before the command, is reaped when the command ends: the
#        bound is the server's start, not the command's (the mutation check's W1 needs this leg to fail)
# L1, L1b, L1c and L5 need orphans adopted by PID 1, as in the sandbox container. Where a subreaper adopts them instead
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
const { parseStat, selectStrays, groupAlive, reapLeftovers } = await import(process.env.REAP_MODULE);
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const show = (v) => JSON.stringify(v);
// The server (pid 500) started at tick 1000; the command that just ended (group 750) started at tick 2000; command 700
// is still running; the harness (pid 400) shares the PID namespace.
const S = 1000;
const p = (pid, ppid, pgrp, start, state = "S") => ({ pid, ppid, pgrp, start, state });
const opts = { serverStart: S, serverPid: 500, runningGroups: new Set([700]), finishedGroup: 750 };
const server = p(500, 1, 500, S);
const harness = p(400, 300, 400, 900);
const stray = p(801, 1, 801, 2050);
const dockerExec = p(802, 0, 802, 2050);
const beforeServer = p(803, 1, 803, 999);
const harnessChild = p(804, 400, 400, 2050);
const runningMember = p(805, 1, 700, 2050);
const afterServer = p(806, 1, 806, 1500);
const sameTick = p(807, 1, 807, S);
const init = p(1, 0, 1, 1);
const sel = (entries, o = opts) => selectStrays(entries, o);
const one = (name, entries, want, o) => {
  const got = sel([server, harness, ...entries], o);
  check(name, same(got, want), `selected ${show(got)} from ${show(entries)}, wanted ${show(want)}`);
};
one("T1 a command's setsid stray is reaped", [stray], [801]);
one("T2 a docker exec process (parent 0) started during the command stays", [dockerExec], []);
one("T3 a child of init started before the server stays", [beforeServer], []);
one("T3b a child of init started after the server but before the command is reaped", [afterServer], [806]);
one("T4 a harness process outside the server stays", [harnessChild], []);
one("T5 a running command's group stays", [runningMember], []);
{
  // Only the server rule keeps the server here: its parent is 1 and it started in its own tick.
  const got = sel([server]);
  check("T6 the server stays", same(got, []), `selected ${show(got)}`);
}
one("T7 a stray started in the server's own clock tick is reaped", [sameTick], [807]);
one("T8 PID 1 stays", [init], []);
{
  const got = sel([server, harness, stray, sameTick, afterServer], { ...opts, serverStart: undefined });
  check("T9 without the server's start time nothing is reaped", same(got, []), `selected ${show(got)}`);
}
{
  const table = [init, harness, server, stray, dockerExec, beforeServer, harnessChild, runningMember, afterServer, sameTick];
  const got = sel(table);
  check("T10 the whole table selects exactly the strays", same(got, [801, 806, 807]), `selected ${show(got)}`);
}
{
  // A full 52-field line; the name holds spaces and parentheses. starttime (field 22) is 98765.
  const after = ["S", "1", "123", "123", "0", "-1", "4194560", "0", "0", "0", "0", "0", "0", "0", "0", "20", "0", "1", "0", "98765"];
  while (after.length < 50) after.push("0");
  const got = parseStat(`123 (a) (b c) ${after.join(" ")}\n`);
  const want = { pid: 123, ppid: 1, pgrp: 123, state: "S", start: 98765 };
  check("T11 stat parsing: a name with spaces and parentheses", same(got, want), `parsed ${show(got)}, wanted ${show(want)}`);
}
{
  const zombies = [p(900, 1, 900, 2050, "Z"), p(901, 1, 900, 2050, "Z"), stray];
  const gone = !groupAlive(zombies, 900);
  const alive = groupAlive([...zombies, p(902, 1, 900, 2050)], 900);
  check("T12 a group whose members are all zombies is gone", gone && alive, `all zombies alive=${!gone}, with a sleeping member alive=${alive}`);
}
one("T13 a stray's own child is reaped with it", [p(810, 1, 810, 2050), p(811, 810, 810, 2060)], [810, 811]);
one("T15 a child of a docker exec process stays", [p(812, 0, 812, 2050), p(813, 812, 812, 2060)], []);
{
  // The finished command's shell (750, the server's child) still dying at the cap; its setsid child names it as parent.
  const got = sel([server, p(750, 500, 750, 2000), p(831, 750, 831, 2060)]);
  check("T16 a stray whose parent is still dying in the finished command's group is reaped", same(got, [831]), `selected ${show(got)}`);
}

// reapLeftovers with a scripted /proc: tables[i] is what the i-th read returns (the last one repeats).
async function run(tables, { passes = 5, finishedGroup = 750 } = {}) {
  let reads = 0;
  const killed = [];
  const logs = [];
  const io = {
    read: async () => tables[Math.min(reads++, tables.length - 1)],
    kill: (pid) => killed.push(pid),
    pause: async () => undefined,
    log: (text) => logs.push(text),
  };
  const result = await reapLeftovers(io, { serverStart: S, serverPid: 500, runningGroups: () => new Set([700]), finishedGroup, waitPolls: 50, passes });
  return { ...result, kills: killed, logs, reads };
}
{
  // T14: a setsid root, its child and its grandchild, all in one finish; the next read finds nothing.
  const r = await run([[server, harness, p(821, 1, 821, 2050), p(822, 821, 821, 2060), p(823, 822, 821, 2070)], [server, harness]]);
  check("T14 a three-deep tree is reaped in one finish: the root", r.kills.includes(821), show(r));
  check("T14 a three-deep tree is reaped in one finish: its child", r.kills.includes(822), show(r));
  check("T14 a three-deep tree is reaped in one finish: its grandchild", r.kills.includes(823), show(r));
}
{
  // T17: 842 was forked between the first read and the kill; by the second read init has it.
  const r = await run([[server, harness, p(841, 1, 841, 2050)], [server, harness, p(842, 1, 842, 2100)], [server, harness]]);
  check("T17 a process that forks between the read and the kill is caught on the next pass", same(r.kills, [841, 842]) && same(r.left, []) && r.logs.length === 0, show(r));
}
{
  // T18, T19: a process that keeps forking: every read finds a new one. With 2 passes, the third is left, and logged.
  const forking = [850, 851, 852].map((pid) => [server, harness, p(pid, 1, pid, 2000 + pid)]);
  const r = await run(forking, { passes: 2 });
  check("T18 at the pass bound the reap stops and logs how many are still selected", same(r.kills, [850, 851]) && same(r.left, [852]) && r.logs.length === 1 && r.logs[0].includes("with 1 still selected"), show(r));
  // The next command (group 760) ends: 852 started after the server, so its reap takes it.
  const next = await run([[server, harness, p(852, 1, 852, 2852)], [server, harness]], { finishedGroup: 760 });
  check("T19 what the pass bound left is reaped when the next command ends", same(next.kills, [852]), show(next));
}
if (failed) { console.log(`${failed} synthetic check(s) failed`); process.exit(1); }
console.log("Sandbox reaper smoke: synthetic checks passed.");
NODE

if [[ "${SANDBOX_REAPER_SYNTHETIC_ONLY:-}" == "1" ]]; then completed=1; exit 0; fi

# --- Part 2: the real server, on Linux -------------------------------------------------------------------------------
if [[ ! -r /proc/self/stat ]]; then
  echo "SKIP native legs (L1, L1b, L1c, L2, L3, L5): no /proc on this OS ($(uname -s)); the reaper does nothing here."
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
# Before the server: a child of this script, and an orphan (L2). The subshell has exited when orphan returns (bash
# waits for it), so the orphan already has its new parent.
sleep "7${TAG}3" </dev/null >/dev/null 2>&1 &
CHILD_CANARY=$!
PIDS+=("${CHILD_CANARY}")
ORPHAN_CANARY="$(orphan sleep "7${TAG}4")"
PIDS+=("${ORPHAN_CANARY}")
ADOPTER="$(field "${ORPHAN_CANARY}" 4)"
echo "an orphan here is adopted by pid ${ADOPTER}"
sleep 0.05 # a clock tick (10 ms) at least between the canaries' start and the server's

env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" node "${SERVER}" >"${TMP_DIR}/server.log" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
for _ in $(seq 1 100); do curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && break; sleep 0.05; done
curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null || { echo "the exec server did not start: $(cat "${TMP_DIR}/server.log")" >&2; exit 1; }
# After the server, before the command: an orphan of this script's own (L5).
LATE_ORPHAN="$(orphan sleep "7${TAG}6")"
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
sleep 1.2 # past the reaper's wait, so a canary it would kill is gone by now
check "L2 a canary that is this script's child is kept" 'alive "${CHILD_CANARY}" "sleep 7${TAG}3"'
check "L2 an orphan started before the server (adopted by pid ${ADOPTER}) is kept" 'alive "${ORPHAN_CANARY}" "sleep 7${TAG}4"'
check "control: the server is still up" 'curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null'

if [[ "${FAILED}" -ne 0 ]]; then echo "${FAILED} native check(s) failed"; exit 1; fi
echo "ok L3 this script survived the command"
completed=1
if [[ -n "${SKIPPED}" ]]; then
  echo "Sandbox reaper smoke: native legs that ran passed; skipped: ${SKIPPED}."
else
  echo "Sandbox reaper smoke: native legs passed."
fi
