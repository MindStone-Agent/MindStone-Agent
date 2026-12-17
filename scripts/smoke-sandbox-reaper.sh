#!/usr/bin/env bash
# The exec server's stray reaper (#659): when a command ends, it kills only what that command left behind.
#
# Part 1, any OS, no ports: sandbox/reap.mjs on made-up process tables (REAP_MODULE points at another copy; the mutation
# check uses that). Each check is named; scripts/smoke-sandbox-reaper-mutation.sh breaks one rule at a time and needs
# the check named for it to fail.
#   T1  a command's setsid stray is reaped                    T7  a stray started in the command's own clock tick is reaped
#   T2  a docker exec process (parent 0) stays                T8  PID 1 stays
#   T3  an older child of init stays                          T9  without the command's start time nothing is reaped
#   T4  a harness process outside the server stays           T10 the whole table selects exactly the strays
#   T5  a running command's group stays                       T11 stat parsing: a name with spaces and parentheses
#   T6  the server stays                                      T12 a group whose members are all zombies is gone
#
# Part 2, Linux only (needs /proc): the real sandbox/server.mjs run with node, sharing this script's PID namespace.
#   L1  a command's setsid stray is reaped after the command ends
#   L1b so is one whose parent is a background job that dies only in the group kill (the reaper waits for the group)
#   L2  canaries outside the server are kept: a child of this script, and an older child of init started before the
#       command
#   L3  this script survives the command (it reaches its end)
# L1 and L1b need orphans adopted by PID 1, as in the sandbox container. Where a subreaper adopts them instead (a
# desktop session under systemd --user), they print a SKIP naming the adopting pid, and the other legs still run.
# On macOS there is no /proc: the reaper does nothing there, and part 2 prints a SKIP.
# The server's wiring (its start-time read, the call at the end of a command) is checked only by part 2.
#
# Ports: base+90 (MINDSTONE_SMOKE_PORT_BASE). Exit 0: passed. Exit 2: SKIP, the port is in use. Anything else: failed.
# SANDBOX_REAPER_SYNTHETIC_ONLY=1 runs part 1 only.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
export REAP_MODULE="${REAP_MODULE:-${ROOT}/sandbox/reap.mjs}"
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

# --- Part 1: the selection, on made-up tables ----------------------------------------------------------------------
node --input-type=module <<'NODE'
const { parseStat, selectStrays, groupAlive } = await import(process.env.REAP_MODULE);
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
// The server (pid 500) started before the command; the command started at tick 2000; command 700 is still running;
// the harness (pid 400) shares the PID namespace.
const C = 2000;
const p = (pid, ppid, pgrp, start, state = "S") => ({ pid, ppid, pgrp, start, state });
const opts = { commandStart: C, serverPid: 500, runningGroups: new Set([700]) };
const server = p(500, 1, 500, 1000);
const harness = p(400, 300, 400, 900);
const stray = p(801, 1, 801, 2050);
const dockerExec = p(802, 0, 802, 2050);
const olderInitChild = p(803, 1, 803, 1999);
const harnessChild = p(804, 400, 400, 2050);
const runningMember = p(805, 1, 700, 2050);
const sameTick = p(807, 1, 807, 2000);
const init = p(1, 0, 1, 1);
const sel = (entries, o = opts) => selectStrays(entries, o);
const one = (name, entry, want, o) => {
  const got = sel([server, harness, entry], o);
  check(name, same(got, want), `selected ${JSON.stringify(got)} from ${JSON.stringify(entry)}, wanted ${JSON.stringify(want)}`);
};
one("T1 a command's setsid stray is reaped", stray, [801]);
one("T2 a docker exec process (parent 0) started during the command stays", dockerExec, []);
one("T3 an older child of init (parent 1, started before the command) stays", olderInitChild, []);
one("T4 a harness process outside the server stays", harnessChild, []);
one("T5 a running command's group stays", runningMember, []);
{
  // The server in the command's own clock tick: only the server rule keeps it.
  const got = sel([p(500, 1, 500, C)]);
  check("T6 the server stays", same(got, []), `selected ${JSON.stringify(got)}`);
}
one("T7 a stray started in the command's own clock tick is reaped", sameTick, [807]);
one("T8 PID 1 stays", init, []);
{
  const got = sel([server, harness, stray, sameTick], { ...opts, commandStart: undefined });
  check("T9 without the command's start time nothing is reaped", same(got, []), `selected ${JSON.stringify(got)}`);
}
{
  const table = [init, harness, server, stray, dockerExec, olderInitChild, harnessChild, runningMember, sameTick];
  const got = sel(table);
  check("T10 the whole table selects exactly the strays", same(got, [801, 807]), `selected ${JSON.stringify(got)}`);
}
{
  // A full 52-field line; the name holds spaces and parentheses. starttime (field 22) is 98765.
  const after = ["S", "1", "123", "123", "0", "-1", "4194560", "0", "0", "0", "0", "0", "0", "0", "0", "20", "0", "1", "0", "98765"];
  while (after.length < 50) after.push("0");
  const line = `123 (a) (b c) ${after.join(" ")}\n`;
  const got = parseStat(line);
  const want = { pid: 123, ppid: 1, pgrp: 123, state: "S", start: 98765 };
  check("T11 stat parsing: a name with spaces and parentheses", same(got, want), `parsed ${JSON.stringify(got)}, wanted ${JSON.stringify(want)}`);
}
{
  const zombies = [p(900, 1, 900, 2050, "Z"), p(901, 1, 900, 2050, "Z"), stray];
  const live = [...zombies, p(902, 1, 900, 2050, "S")];
  const gone = !groupAlive(zombies, 900);
  const alive = groupAlive(live, 900);
  check("T12 a group whose members are all zombies is gone", gone && alive, `all zombies alive=${!gone}, with a sleeping member alive=${alive}`);
}
if (failed) { console.log(`${failed} synthetic check(s) failed`); process.exit(1); }
console.log("Sandbox reaper smoke: synthetic checks passed.");
NODE

if [[ "${SANDBOX_REAPER_SYNTHETIC_ONLY:-}" == "1" ]]; then completed=1; exit 0; fi

# --- Part 2: the real server, on Linux -------------------------------------------------------------------------------
if [[ ! -r /proc/self/stat ]]; then
  echo "SKIP native legs (L1, L1b, L2, L3): no /proc on this OS ($(uname -s)); the reaper does nothing here."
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
call_exec() { # call_exec COMMAND: the NDJSON response, decoded output lines then the result line
  local body
  body="$(node -e 'process.stdout.write(JSON.stringify({ command: process.argv[1], cwd: process.argv[2] }))' "$1" "${TMP_DIR}/workspace")"
  curl -s -m 30 -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "${body}" "http://127.0.0.1:${PORT}/v1/exec" \
    | node -e 'let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => { for (const l of s.split("\n").filter(Boolean)) { const v = JSON.parse(l); if (v.o) process.stdout.write(Buffer.from(v.o, "base64")); else if (!v.k) console.log(JSON.stringify(v)); } });'
}

env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" node sandbox/server.mjs >"${TMP_DIR}/server.log" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
for _ in $(seq 1 100); do curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && break; sleep 0.05; done
curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null || { echo "the exec server did not start: $(cat "${TMP_DIR}/server.log")" >&2; exit 1; }

TAG=$((RANDOM % 9000 + 1000))
# The canaries, started before any command: a child of this script, and an orphan (its subshell exits at once).
sleep "7${TAG}3" </dev/null >/dev/null 2>&1 &
CHILD_CANARY=$!
PIDS+=("${CHILD_CANARY}")
( sleep "7${TAG}4" </dev/null >/dev/null 2>&1 & echo $! >"${TMP_DIR}/orphan.pid" )
ORPHAN_CANARY="$(cat "${TMP_DIR}/orphan.pid")"
PIDS+=("${ORPHAN_CANARY}")
# The subshell has exited by now (bash waits for it), so the orphan already has its new parent.
ADOPTER="$(field "${ORPHAN_CANARY}" 4)"
echo "an orphan here is adopted by pid ${ADOPTER}"
check "control: both canaries are running before the command" 'alive "${CHILD_CANARY}" "sleep 7${TAG}3" && alive "${ORPHAN_CANARY}" "sleep 7${TAG}4"'

# One command: a setsid stray (L1), and a background job whose own setsid child it outlives only until the group kill
# (L1b). The command reports each stray's pid, session, group and parent while it is still running.
COMMAND="setsid sleep 7${TAG}1 >/dev/null 2>&1 </dev/null &
S1=\$!
bash -c 'setsid sleep 7${TAG}2 >/dev/null 2>&1 </dev/null; :' >/dev/null 2>&1 </dev/null &
INNER=\$!
sleep 0.5
for d in /proc/[0-9]*; do [ \"\$(tr '\\0' ' ' < \$d/cmdline 2>/dev/null)\" = \"sleep 7${TAG}2 \" ] && S2=\${d#/proc/}; done
f() { n=\$2; s=\$(cat /proc/\$1/stat); s=\${s##*) }; set -- \$s; eval echo \\\${\$n}; }
echo \"S1 \$S1 sid=\$(f \$S1 4) pgrp=\$(f \$S1 3)\"
echo \"S2 \$S2 sid=\$(f \$S2 4) ppid=\$(f \$S2 2) inner=\$INNER\"
echo COMMAND-DONE"
OUT="$(call_exec "${COMMAND}")"
echo "${OUT}" | sed 's/^/  command: /'
S1="$(echo "${OUT}" | awk '$1 == "S1" { print $2 }')"
S2="$(echo "${OUT}" | awk '$1 == "S2" { print $2 }')"
# Cleanup kills them if a leg below leaves them running.
[[ -n "${S1}" ]] && PIDS+=("${S1}")
[[ -n "${S2}" ]] && PIDS+=("${S2}")
check "control: the command ran to its end" '[[ "${OUT}" == *COMMAND-DONE* && "${OUT}" == *"\"exit\":0"* ]]'
check "control: the L1 stray had a session and group of its own" '[[ -n "${S1}" ]] && echo "${OUT}" | grep -q "^S1 ${S1} sid=${S1} pgrp=${S1}$"'
check "control: the L1b stray had its own session and the background job as its parent" '[[ -n "${S2}" ]] && echo "${OUT}" | grep -Eq "^S2 ${S2} sid=${S2} ppid=([0-9]+) inner=\\1$"'
if [[ "${ADOPTER}" == "1" ]]; then
  check "L1 a command's setsid stray is reaped" '[[ -n "${S1}" ]] && gone_within "${S1}" "sleep 7${TAG}1" 3'
  check "L1b a stray whose parent dies in the group kill is reaped" '[[ -n "${S2}" ]] && gone_within "${S2}" "sleep 7${TAG}2" 3'
else
  echo "SKIP L1, L1b: orphans here are adopted by pid ${ADOPTER} (a subreaper), not PID 1, so a stray's parent is never 1; run where PID 1 adopts orphans (a CI runner, a container)"
fi
sleep 1.2 # past the reaper's wait, so a canary it would kill is gone by now
check "L2 a canary that is this script's child is kept" 'alive "${CHILD_CANARY}" "sleep 7${TAG}3"'
check "L2 an older child of init, started before the command, is kept" 'alive "${ORPHAN_CANARY}" "sleep 7${TAG}4"'
check "control: the server is still up" 'curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null'

if [[ "${FAILED}" -ne 0 ]]; then echo "${FAILED} native check(s) failed"; exit 1; fi
echo "ok L3 this script survived the command"
completed=1
echo "Sandbox reaper smoke: native legs passed."
