#!/usr/bin/env bash
# The exec server's stray reaper (#659): when a command ends, it kills every process except those on its keep list
# (sandbox/reap.mjs): PID 1, running commands' groups, the server's own group, and processes whose ancestry below PID 1
# reaches one that started before the server or one whose parent is 0 (`docker exec`).
#
# Where it reaps (#848, rule 0 in sandbox/reap.mjs): only inside its own container. The server decides once at start,
# from /proc/self/stat and /proc/1/comm, and logs one line. It reaps when it is PID 1 of its process namespace, or when
# its parent is PID 1 and PID 1 is docker-init (the stack's `init: true`) or tini. Run directly on a host (PID 1 is
# systemd), it reaps nothing and logs "reaping off: not the sandbox container's process". So this script's host legs
# (part 3) expect reaping off, and the legs that need a reaping server run in the sandbox image instead, in
# scripts/smoke-sandbox-reaper-image.sh (needs Docker). Anyone running their own sandbox container should run it with
# `--init`: without one the server is PID 1, still reaps, but doesn't collect the processes it adopts.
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
# Rule 0, the decision (reapingMode), on made-up inputs:
#   D1   the server as PID 1 reaps                          D6   an unreadable PID 1 name doesn't reap
#   D2   a child of docker-init (PID 1) reaps               D7   an unreadable own entry doesn't reap
#   D3   a child of tini (PID 1) reaps                      D8   `unshare --pid --fork` without its own /proc: /proc/self
#   D4   a child of PID 1 named systemd doesn't reap;            shows the host pid, so it doesn't reap (it stands for a
#        D4b nor init, nor launchd                                real unshare row, which needs privileges)
#   D5   under docker-init, a server whose parent isn't     D9   catatonit, podman-init and dumb-init don't reap
#        PID 1 doesn't reap                                 D10  without /proc nothing reaps
# Static checks of this checkout:
#   S1   no deploy file, installer or Dockerfile sets the test-only /proc root or its test variable
#   S2   the sandbox image runs the server as its exec-form CMD with no ENTRYPOINT of its own, and the stack's sandbox
#        keeps `init: true`: what rule 0 relies on in the image (the image script's rows check it at run time)
#
# Part 2, any OS, one port: the real server (sandbox/server.mjs, or SERVER) against a made-up /proc root. The root is
# test-only: SANDBOX_PROC_ROOT is refused unless MINDSTONE_SANDBOX_FAKE_PROC_TEST=1 is set too, and under it the
# server logs "test: would stop pid N" instead of signalling, since a made-up table's pids can be real processes. Each
# table lists C1, a real sleep this script owns, as an orphan started after the server, and C2, one started before it;
# also C3, started after the server but the child of a holder (their parent, another of this script's processes) that
# is listed as started before it. Before each row's command, the log must show the made-up root in use, and every
# process a table names must still be running; otherwise the row stops and fails.
#   F1   (a) its own entry says pid 1: reaping on, C1 recorded, C2 not
#   F1b  the keep list with the real server: C2 (older) and C3 (an older parent) are not recorded, nor the holder
#   F2   (b) parent 1 and PID 1 is docker-init: on, C1 recorded     F5   parent 7 under docker-init: off
#   F3   the same under tini                                        F5b  no PID 1 name: off
#   F4   parent 1 and PID 1 is systemd: off, and nothing recorded   F6   the root without the test variable: exit 1,
#   F7   C1 is still running after F1: nothing was signalled             "test-only", nothing listening
#
# Part 3, Linux only (needs /proc), the unmodified server only: the real server run with node on this host. Before its
# first command, each server's log must say "reaping off"; otherwise the script stops it and fails, before any command
# can reach the reaper. A server copy (SERVER) is refused here unless SANDBOX_REAPER_HOST_MUTANT_OK=1 is set and PID 1
# is bash: only the image script's host-analog container (I4) does that, so no modified server runs on a bare host.
#   H1   a same-uid decoy started after the server, in a session of its own, adopted by PID 1, is still running after a
#        command ends
#   H1b  the command's own setsid stray is running too: on a host nothing outside the command's group is stopped
#   H2   the log has exactly one reaping line, and no reap or "would stop" lines
#   H3   a server started orphaned (its parent is PID 1, which is systemd or init): reaping off, and H1 holds for it
#   controls: a child of this script, and an orphan in a session of its own started before the server, still run. With
#        reaping off these can't fail for a reaper reason; the keep rules run in F1b with the real server, on tables in
#        part 1 (T3, T23), and in the image script's I1 and I2
#   L3   this script survives the commands (it reaches its end)
# H1 and H3 need orphans adopted by PID 1. Where a subreaper adopts them instead (a desktop session under systemd
# --user), H3 is skipped, and the SKIP line and the last line say H1 can't tell the old reaper from the new there.
# On macOS there is no /proc: the server logs "reaping off: no /proc", and part 3 prints a SKIP.
# The legs that need a reaping server (L1, L1b, L1c, L5, L6, L6b, and the `docker exec` legs) are in
# scripts/smoke-sandbox-reaper-image.sh, run in the sandbox image without and with --init.
#
# Ports: base+90 (MINDSTONE_SMOKE_PORT_BASE). Exit 0: every check that ran passed. Exit 2: SKIP, the port is in use.
# Anything else: failed. SANDBOX_REAPER_PARTS picks the parts (default "1 2 3"); SANDBOX_REAPER_SYNTHETIC_ONLY=1 is
# part 1 only.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
export REAP_MODULE="${REAP_MODULE:-${ROOT}/sandbox/reap.mjs}"
SERVER="${SERVER:-${ROOT}/sandbox/server.mjs}"
PARTS="${SANDBOX_REAPER_PARTS:-1 2 3}"
[[ "${SANDBOX_REAPER_SYNTHETIC_ONLY:-}" == "1" ]] && PARTS="1"
has_part() { [[ " ${PARTS} " == *" $1 "* ]]; }
export SMOKE_ROOT="${ROOT}"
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

# --- Part 1: the decision, the selection and the passes, on made-up tables -------------------------------------------
if has_part 1; then
node --input-type=module <<'NODE'
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
const { parseStat, selectStrays, reapLeftovers, reapingMode } = await import(process.env.REAP_MODULE);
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

// Rule 0: reapingMode on made-up reads. self is the server's own /proc entry, initComm /proc/1/comm as read.
const me = (pid, ppid) => ({ pid, ppid, pgrp: pid, session: pid, state: "S", start: 1000 });
const mode = (name, input, on, reasonHas) => {
  let got;
  try { got = reapingMode(input); } catch (error) { got = { error: String(error) }; }
  const ok = got?.on === on && typeof got.reason === "string" && got.reason.includes(reasonHas);
  check(name, ok, `got ${show(got)}, wanted on=${on} with a reason holding ${show(reasonHas)}`);
};
mode("D1 the server as PID 1 of its namespace reaps", { hasProc: true, self: me(1, 0), initComm: "node\n" }, true, "PID 1 of this process namespace");
mode("D2 a child of docker-init (PID 1) reaps", { hasProc: true, self: me(7, 1), initComm: "docker-init\n" }, true, "a child of docker-init");
mode("D3 a child of tini (PID 1) reaps", { hasProc: true, self: me(7, 1), initComm: "tini\n" }, true, "a child of tini");
mode("D4 a child of PID 1 named systemd doesn't reap", { hasProc: true, self: me(4242, 1), initComm: "systemd\n" }, false, "not the sandbox container's process (pid 4242, parent 1, PID 1 is systemd)");
mode("D4b a child of PID 1 named init doesn't reap", { hasProc: true, self: me(4242, 1), initComm: "init\n" }, false, "not the sandbox container's process");
mode("D4b a child of PID 1 named launchd doesn't reap", { hasProc: true, self: me(4242, 1), initComm: "launchd\n" }, false, "not the sandbox container's process");
mode("D5 under docker-init, a server whose parent isn't PID 1 doesn't reap", { hasProc: true, self: me(9, 7), initComm: "docker-init\n" }, false, "parent 7, PID 1 is docker-init");
mode("D6 an unreadable PID 1 name doesn't reap", { hasProc: true, self: me(7, 1), initComm: undefined }, false, "PID 1 is unreadable");
mode("D7 an unreadable own /proc entry doesn't reap", { hasProc: true, self: undefined, initComm: "docker-init\n" }, false, "can't be read");
// unshare --pid --fork without --mount-proc: process.pid is 1, but /proc is the host's, so /proc/self/stat gives the
// host pid and its host parent (the unshare process), and PID 1 is the host's systemd.
mode("D8 unshare --pid without its own /proc: the host pid from /proc/self, so it doesn't reap", { hasProc: true, self: me(48213, 48212), initComm: "systemd\n" }, false, "pid 48213, parent 48212");
for (const name of ["catatonit", "podman-init", "dumb-init"]) {
  mode(`D9 a child of ${name} (PID 1) doesn't reap`, { hasProc: true, self: me(7, 1), initComm: `${name}\n` }, false, `PID 1 is ${name}`);
}
mode("D10 without /proc nothing reaps", { hasProc: false, self: undefined, initComm: undefined }, false, "no /proc");

// Static checks of this checkout.
{
  const root = process.env.SMOKE_ROOT;
  const files = [];
  const walk = (dir) => {
    let names = [];
    try { names = readdirSync(dir); } catch { return; }
    for (const name of names) {
      const path = join(dir, name);
      let info;
      try { info = statSync(path); } catch { continue; }
      if (info.isDirectory()) walk(path);
      else if (info.isFile()) files.push(path);
    }
  };
  walk(join(root, "deploy"));
  for (const name of ["sandbox/Dockerfile", "Dockerfile", "docker-compose.yml", "install.sh", "install-stack.sh", "install-stack.ps1"]) files.push(join(root, name));
  // Only files that are there count as read; the stack's compose file and the sandbox's Dockerfile must be among them.
  const read = files.filter((path) => { try { return statSync(path).isFile(); } catch { return false; } });
  const setters = read.filter((path) => {
    let text = "";
    try { text = readFileSync(path, "utf8"); } catch { return false; }
    return text.includes("SANDBOX_PROC_ROOT") || text.includes("MINDSTONE_SANDBOX_FAKE_PROC_TEST");
  });
  const core = read.includes(join(root, "deploy/docker/compose.yml")) && read.includes(join(root, "sandbox/Dockerfile"));
  check("S1 no deploy file, installer or Dockerfile sets the test-only /proc root or its test variable", core && setters.length === 0,
    `${read.length} files read (the compose file and the sandbox Dockerfile among them: ${core}); set in ${show(setters)}`);
  let dockerfile = "";
  let compose = "";
  try { dockerfile = readFileSync(join(root, "sandbox/Dockerfile"), "utf8"); } catch { /* checked below */ }
  try { compose = readFileSync(join(root, "deploy/docker/compose.yml"), "utf8"); } catch { /* checked below */ }
  const lines = dockerfile.split("\n");
  // At the start of a line only: the HEALTHCHECK's own CMD is a continuation line, indented.
  const cmds = lines.filter((l) => /^CMD\b/i.test(l));
  const entrypoints = lines.filter((l) => /^\s*ENTRYPOINT\b/i.test(l));
  // The compose sandbox service: from "  sandbox:" to the next service at the same indent.
  const svc = compose.split("\n");
  const at = svc.indexOf("  sandbox:");
  let end = at + 1;
  while (at >= 0 && end < svc.length && !/^ {2}\S/.test(svc[end]) && !/^\S/.test(svc[end])) end += 1;
  const sandboxInit = at >= 0 && svc.slice(at + 1, end).includes("    init: true");
  check("S2 the sandbox image's CMD is the server, exec form, with no ENTRYPOINT of its own, and the stack keeps init: true",
    cmds.length === 1 && cmds[0] === 'CMD ["node", "/opt/mindstone-sandbox/server.mjs"]' && entrypoints.length === 0 && sandboxInit,
    `CMD lines ${show(cmds)}, ENTRYPOINT lines ${show(entrypoints)}, sandbox service init: true ${sandboxInit}`);
}
if (failed) { console.log(`${failed} synthetic check(s) failed`); process.exit(1); }
console.log("Sandbox reaper smoke: synthetic checks passed.");
NODE
fi

if [[ "${PARTS}" == "1" ]]; then completed=1; exit 0; fi

FAILED=0
check() {
  if eval "$2"; then echo "ok $1"; return 0; fi
  echo "FAIL $1"
  FAILED=$((FAILED + 1))
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
PORT=$((BASE + 90))
if in_use "${PORT}"; then echo "SKIP: port ${PORT} is in use on this machine; parts 2 and 3 were not run." >&2; completed=1; exit 2; fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-reaper.XXXXXX")"
mkdir -p "${TMP_DIR}/workspace"
TOKEN="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
printf '%s\n' "${TOKEN}" >"${TMP_DIR}/token"
call_exec() { # call_exec COMMAND: the NDJSON response, decoded output lines then the result line
  local body
  body="$(node -e 'process.stdout.write(JSON.stringify({ command: process.argv[1], cwd: process.argv[2] }))' "$1" "${TMP_DIR}/workspace")"
  curl -s -m 30 -H "authorization: Bearer ${TOKEN}" -H 'content-type: application/json' --data-binary "${body}" "http://127.0.0.1:${PORT}/v1/exec" \
    | node -e 'let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => { for (const l of s.split("\n").filter(Boolean)) { const v = JSON.parse(l); if (v.o) process.stdout.write(Buffer.from(v.o, "base64")); else if (!v.k) console.log(JSON.stringify(v)); } });'
}
# wait_health LOG: the server answers /health, or the script fails with its log.
wait_health() {
  for _ in $(seq 1 100); do curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.05; done
  curl -fs "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 || { echo "the exec server did not start: $(cat "$1")" >&2; exit 1; }
}
# stop_server PID: stops a server this script started (only that pid) and waits until the port is free again.
stop_server() {
  kill "$1" >/dev/null 2>&1 || true
  for _ in $(seq 1 100); do kill -0 "$1" >/dev/null 2>&1 || break; sleep 0.05; done
  kill -9 "$1" >/dev/null 2>&1 || true
  for _ in $(seq 1 100); do in_use "${PORT}" || return 0; sleep 0.05; done
  echo "the port ${PORT} is still in use after stopping pid $1" >&2
  exit 1
}
# running PID: PID exists and isn't a zombie (ps works on Linux and macOS).
running() { local s; s="$(ps -o stat= -p "$1" 2>/dev/null)" || return 1; [[ -n "${s}" && "${s}" != Z* ]]; }
TAG=$((RANDOM % 9000 + 1000))

# --- Part 2: the real server against a made-up /proc root (any OS) ---------------------------------------------------
if has_part 2; then
  # C1 and C2: real sleeps this script owns, named in each made-up table (C1 started after the server, C2 before).
  # Their parent is a holder that doesn't wait (it becomes a sleep), so if something did signal one, it would stay a
  # zombie: its pid can't be handed to another process while a later row's table still names it.
  # C3, a third, is listed as started after the server but as the child of the holder, which is listed as started
  # before it: rule 4 keeps it (its ancestry reaches an older process), as it keeps C2 (older itself).
  ( sleep "8${TAG}1" </dev/null >/dev/null 2>&1 & echo $! >"${TMP_DIR}/c1.pid"
    sleep "8${TAG}2" </dev/null >/dev/null 2>&1 & echo $! >"${TMP_DIR}/c2.pid"
    sleep "8${TAG}4" </dev/null >/dev/null 2>&1 & echo $! >"${TMP_DIR}/c3.pid"
    exec sleep "8${TAG}3" ) </dev/null >/dev/null 2>&1 &
  HOLDER=$!
  PIDS+=("${HOLDER}")
  disown "${HOLDER}" # no job notice when cleanup stops it
  for _ in $(seq 1 100); do [[ -s "${TMP_DIR}/c1.pid" && -s "${TMP_DIR}/c2.pid" && -s "${TMP_DIR}/c3.pid" ]] && break; sleep 0.02; done
  C1="$(cat "${TMP_DIR}/c1.pid")"
  C2="$(cat "${TMP_DIR}/c2.pid")"
  C3="$(cat "${TMP_DIR}/c3.pid")"
  PIDS+=("${C1}" "${C2}" "${C3}")
  # stat_line PID NAME PPID PGRP SESSION START: a /proc/PID/stat line, 52 fields, starttime (field 22) as given.
  stat_line() { printf '%s (%s) S %s %s %s 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' "$@"; }
  # fake_root DIR SELF_PID SELF_PPID INIT_NAME: the server's own entry, PID 1 (named INIT_NAME, or no comm file for
  # "-"), C1 (parent 1, its own session, started at tick 200, after the server's 100) and C2 (started at tick 50).
  fake_root() {
    local dir="$1" init_name="$4"
    [[ "${init_name}" != "-" ]] || init_name="init"
    mkdir -p "${dir}/self" "${dir}/1" "${dir}/${C1}" "${dir}/${C2}" "${dir}/${C3}" "${dir}/${HOLDER}"
    stat_line "$2" node "$3" "$2" "$2" 100 >"${dir}/self/stat"
    if [[ "$2" == "1" ]]; then cp "${dir}/self/stat" "${dir}/1/stat"; else stat_line 1 "${init_name}" 0 1 1 1 >"${dir}/1/stat"; fi
    [[ "$4" == "-" ]] || printf '%s\n' "$4" >"${dir}/1/comm"
    stat_line "${C1}" sleep 1 "${C1}" "${C1}" 200 >"${dir}/${C1}/stat"
    stat_line "${C2}" sleep 1 "${C2}" "${C2}" 50 >"${dir}/${C2}/stat"
    stat_line "${HOLDER}" sleep 1 "${HOLDER}" "${HOLDER}" 50 >"${dir}/${HOLDER}/stat"
    stat_line "${C3}" sleep "${HOLDER}" "${C3}" "${C3}" 300 >"${dir}/${C3}/stat"
  }
  # fake_row NAME SELF_PID SELF_PPID INIT_NAME: starts the server on the made-up root, checks the root is in use before
  # its one command, sends the command, and leaves the log in ${TMP_DIR}/NAME.log.
  fake_row() {
    local name="$1" root="${TMP_DIR}/proc-$1" log="${TMP_DIR}/$1.log" pid out
    # A table names only processes this script owns that are still running.
    if ! running "${C1}" || ! running "${C2}" || ! running "${C3}" || ! running "${HOLDER}"; then
      echo "FAIL ${name}: a process a made-up table names (C1, C2, C3 or the holder) is no longer running; part 2 stops here"
      exit 1
    fi
    fake_root "${root}" "$2" "$3" "$4"
    env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" \
      MINDSTONE_SANDBOX_FAKE_PROC_TEST=1 SANDBOX_PROC_ROOT="${root}" node "${SERVER}" >"${log}" 2>&1 &
    pid=$!
    PIDS+=("${pid}")
    wait_health "${log}"
    if ! grep -qF "[mindstone-sandbox] test: the /proc root is ${root};" "${log}"; then
      echo "FAIL ${name}: the server doesn't log the made-up /proc root in use; stopped before any command: $(cat "${log}")"
      stop_server "${pid}"
      exit 1
    fi
    out="$(call_exec "echo ${name}-DONE")"
    [[ "${out}" == *"${name}-DONE"* && "${out}" == *'"exit":0'* ]] || echo "  ${name}: the command did not run to its end: ${out}"
    sleep 1.2 # past the reaper's passes
    stop_server "${pid}"
  }
  # Lines a row's log holds: the reaping decision, and a recorded stop of C1 or C2.
  logged() { grep -qxF "[mindstone-sandbox] $2" "${TMP_DIR}/$1.log"; } # the whole line
  logged_any() { grep -qF "[mindstone-sandbox] $2" "${TMP_DIR}/$1.log"; } # any line holding it
  fake_row F1 1 0 node
  check "F1 (a) its own entry says pid 1: reaping on, C1 recorded, C2 not" 'logged F1 "reaping on (PID 1 of this process namespace)" && logged F1 "test: would stop pid ${C1}" && ! logged F1 "test: would stop pid ${C2}"'
  check "F1b kept under the made-up root: C2 (started before the server) and C3 (whose parent started before it)" 'logged F1 "reaping on (PID 1 of this process namespace)" && logged F1 "test: would stop pid ${C1}" && ! logged F1 "test: would stop pid ${C2}" && ! logged F1 "test: would stop pid ${C3}" && ! logged F1 "test: would stop pid ${HOLDER}"'
  check "F7 C1, recorded under the made-up root, is still running: nothing was signalled" 'running "${C1}" && running "${C2}" && running "${C3}"'
  fake_row F2 2 1 docker-init
  check "F2 (b) parent 1 and PID 1 is docker-init: reaping on, C1 recorded" 'logged F2 "reaping on (a child of docker-init, which is PID 1)" && logged F2 "test: would stop pid ${C1}" && ! logged F2 "test: would stop pid ${C2}"'
  fake_row F3 2 1 tini
  check "F3 (b) parent 1 and PID 1 is tini: reaping on, C1 recorded" 'logged F3 "reaping on (a child of tini, which is PID 1)" && logged F3 "test: would stop pid ${C1}"'
  fake_row F4 4242 1 systemd
  check "F4 parent 1 and PID 1 is systemd: reaping off, nothing recorded" 'logged F4 "reaping off: not the sandbox container'"'"'s process (pid 4242, parent 1, PID 1 is systemd)" && ! logged_any F4 "test: would stop" && ! logged_any F4 "reaping on"'
  fake_row F5 9 7 docker-init
  check "F5 parent 7 under docker-init: reaping off, nothing recorded" 'logged F5 "reaping off: not the sandbox container'"'"'s process (pid 9, parent 7, PID 1 is docker-init)" && ! logged_any F5 "test: would stop"'
  fake_row F5b 2 1 -
  check "F5b no PID 1 name: reaping off, nothing recorded" 'logged F5b "reaping off: not the sandbox container'"'"'s process (pid 2, parent 1, PID 1 is unreadable)" && ! logged_any F5b "test: would stop"'
  check "control: C1 and C2 are still running after F2 to F5b" 'running "${C1}" && running "${C2}"'
  # F6: the root without the test variable. The server must exit 1 before it listens.
  fake_root "${TMP_DIR}/proc-F6" 1 0 node
  env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" \
    SANDBOX_PROC_ROOT="${TMP_DIR}/proc-F6" node "${SERVER}" >"${TMP_DIR}/F6.log" 2>&1 &
  F6_PID=$!
  PIDS+=("${F6_PID}")
  for _ in $(seq 1 60); do kill -0 "${F6_PID}" >/dev/null 2>&1 || break; sleep 0.05; done
  if kill -0 "${F6_PID}" >/dev/null 2>&1; then F6_STATUS="running"; stop_server "${F6_PID}"; else set +e; wait "${F6_PID}"; F6_STATUS=$?; set -e; fi
  check "F6 the made-up root without the test variable: exit 1, \"test-only\", nothing listening" '[[ "${F6_STATUS}" == "1" ]] && grep -q "test-only" "${TMP_DIR}/F6.log" && ! grep -q "listening on" "${TMP_DIR}/F6.log" && ! in_use "${PORT}"'
  [[ "${FAILED}" -eq 0 ]] || { echo "${FAILED} made-up root check(s) failed"; exit 1; }
  echo "Sandbox reaper smoke: made-up /proc root checks passed."
fi
if ! has_part 3; then completed=1; exit 0; fi

# --- Part 3: the unmodified server on this host, reaping off ---------------------------------------------------------
if [[ ! -r /proc/self/stat ]]; then
  echo "SKIP host legs (H1, H1b, H2, H3, L3): no /proc on this OS ($(uname -s)); the server logs \"reaping off: no /proc\" here."
  completed=1
  exit 0
fi
if [[ "${SERVER}" != "${ROOT}/sandbox/server.mjs" ]] && ! [[ "${SANDBOX_REAPER_HOST_MUTANT_OK:-}" == "1" && "$(cat /proc/1/comm 2>/dev/null)" == "bash" ]]; then
  echo "REFUSED: part 3 runs only the checkout's own server on a host (SERVER is ${SERVER}). A server copy runs here only in the image script's host-analog container (SANDBOX_REAPER_HOST_MUTANT_OK=1, PID 1 bash)." >&2
  exit 1
fi
# Field N of /proc/PID/stat (N >= 3), read after the name's last ")".
field() { local s; s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1; s="${s##*) }"; local -a f; read -r -a f <<<"${s}"; echo "${f[$(($2 - 3))]}"; }
cmdline_is() { [[ "$(tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null)" == "$2 " ]]; }
# alive PID ARGS: PID is running (not a zombie) with exactly that command line.
alive() { cmdline_is "$1" "$2" && [[ "$(field "$1" 3)" != "Z" ]]; }
# orphan ARGS...: starts the command in a subshell that exits at once, and prints its pid.
orphan() { ( "$@" </dev/null >/dev/null 2>&1 & echo $! >"${TMP_DIR}/orphan.pid" ); cat "${TMP_DIR}/orphan.pid"; }
# require_reaping_off LOG PID: before any command reaches the server, its log must say reaping is off. Otherwise the
# server is stopped and the script fails: a host server that would reap gets no command.
require_reaping_off() {
  if grep -q '^\[mindstone-sandbox\] reaping off: ' "$1" && ! grep -q '^\[mindstone-sandbox\] reaping on' "$1"; then
    echo "ok control: the server logs reaping off before its first command: $(grep '^\[mindstone-sandbox\] reaping off: ' "$1")"
    return 0
  fi
  echo "FAIL the host server does not log \"reaping off\": stopped before any command was sent"
  sed 's/^/  server: /' "$1"
  stop_server "$2"
  exit 1
}
# host_round NAME DECOY DECOY_ARGS STRAY_ARGS: one command that leaves a setsid stray (it waits until setsid has run, or
# the command's group kill could beat it), then checks the decoy started after the server and the stray both still run.
host_round() {
  local name="$1" decoy="$2" decoy_args="$3" stray_args="$4" out stray
  out="$(call_exec "setsid ${stray_args} >/dev/null 2>&1 </dev/null & echo \"STRAY \$!\"; sleep 0.5; echo ${name}-DONE")"
  echo "${out}" | sed 's/^/  command: /'
  stray="$(echo "${out}" | awk '$1 == "STRAY" { print $2 }')"
  [[ -n "${stray}" ]] && PIDS+=("${stray}")
  check "control: the ${name} command ran to its end" '[[ "${out}" == *"${name}-DONE"* && "${out}" == *"\"exit\":0"* && -n "${stray}" ]]'
  sleep 1.2 # past the passes a reaping server would make
  check "${name} a same-uid decoy started after the server, adopted by pid ${ADOPTER}, is still running after a command ends" 'alive "${decoy}" "${decoy_args}"'
  check "${name}b the command's own setsid stray is still running: on a host nothing outside the command's group is stopped" '[[ -n "${stray}" ]] && alive "${stray}" "${stray_args}"'
}

# Before the server: a child of this script, and an orphan in a session of its own (controls). The subshell has exited when
# orphan returns (bash waits for it), so the orphan already has its new parent. setsid doesn't fork here (the
# subshell's child isn't a group leader), so the pid is the sleep's.
sleep "7${TAG}3" </dev/null >/dev/null 2>&1 &
CHILD_CANARY=$!
PIDS+=("${CHILD_CANARY}")
disown "${CHILD_CANARY}" # no job notice when cleanup stops it
ORPHAN_CANARY="$(orphan setsid sleep "7${TAG}4")"
PIDS+=("${ORPHAN_CANARY}")
ADOPTER="$(field "${ORPHAN_CANARY}" 4)"
echo "an orphan here is adopted by pid ${ADOPTER} ($(cat "/proc/${ADOPTER}/comm" 2>/dev/null))"
sleep 0.05 # a clock tick (10 ms) at least between the canaries' start and the server's

HOST_LOG="${TMP_DIR}/server.log"
env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" node "${SERVER}" >"${HOST_LOG}" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
wait_health "${HOST_LOG}"
require_reaping_off "${HOST_LOG}" "${SERVER_PID}"
# After the server, before the command: the decoy, same uid, in a session of its own, adopted like any orphan.
DECOY="$(orphan setsid sleep "7${TAG}8")"
PIDS+=("${DECOY}")
check "control: the decoy is running, adopted by pid ${ADOPTER}, before the command" 'alive "${DECOY}" "sleep 7${TAG}8" && [[ "$(field "${DECOY}" 4)" == "${ADOPTER}" ]]'
host_round H1 "${DECOY}" "sleep 7${TAG}8" "sleep 7${TAG}1"
check "H2 the log has exactly one reaping line, and no reap or \"would stop\" lines" '[[ "$(grep -c "^\[mindstone-sandbox\] reaping \(on\|off\)" "${HOST_LOG}")" == 1 ]] && ! grep -q "reap stopped\|would stop" "${HOST_LOG}"'
check "control: a canary that is this script's child is still running" 'alive "${CHILD_CANARY}" "sleep 7${TAG}3"'
check "control: an orphan started before the server (adopted by pid ${ADOPTER}) is still running" 'alive "${ORPHAN_CANARY}" "sleep 7${TAG}4"'
stop_server "${SERVER_PID}"

SKIPPED=""
if [[ "${ADOPTER}" == "1" ]]; then
  # H3: a server whose parent is PID 1 when it starts, as one started with nohup and left behind would be. The subshell
  # exits as soon as it has started the server, before node has read its own entry.
  ORPHAN_LOG="${TMP_DIR}/orphan-server.log"
  ( env -i PATH="${PATH}" SANDBOX_PORT="${PORT}" SANDBOX_TOKEN_FILE="${TMP_DIR}/token" SANDBOX_WORKSPACE="${TMP_DIR}/workspace" node "${SERVER}" \
      </dev/null >"${ORPHAN_LOG}" 2>&1 & echo $! >"${TMP_DIR}/orphan-server.pid" )
  ORPHAN_SERVER="$(cat "${TMP_DIR}/orphan-server.pid")"
  PIDS+=("${ORPHAN_SERVER}")
  wait_health "${ORPHAN_LOG}"
  require_reaping_off "${ORPHAN_LOG}" "${ORPHAN_SERVER}"
  # PID 1 is systemd or init on a host, bash in the image script's host-analog container; not an init that reaps.
  INIT_NAME="$(cat /proc/1/comm)"
  check "control: H3's server logged parent 1 and PID 1 named ${INIT_NAME}" '[[ "${INIT_NAME}" != docker-init && "${INIT_NAME}" != tini ]] && grep -qxF "[mindstone-sandbox] reaping off: not the sandbox container'"'"'s process (pid ${ORPHAN_SERVER}, parent 1, PID 1 is ${INIT_NAME})" "${ORPHAN_LOG}"'
  DECOY3="$(orphan setsid sleep "7${TAG}9")"
  PIDS+=("${DECOY3}")
  check "control: H3's decoy is running, adopted by PID 1, before the command" 'alive "${DECOY3}" "sleep 7${TAG}9" && [[ "$(field "${DECOY3}" 4)" == 1 ]]'
  host_round H3 "${DECOY3}" "sleep 7${TAG}9" "sleep 7${TAG}2"
  stop_server "${ORPHAN_SERVER}"
else
  SKIPPED="H3 (orphans adopted by pid ${ADOPTER}, not PID 1; H1 can't tell the old reaper from the new here)"
  echo "SKIP ${SKIPPED}: run where PID 1 adopts orphans (a CI runner, a container)"
fi

if [[ "${FAILED}" -ne 0 ]]; then echo "${FAILED} host check(s) failed"; exit 1; fi
echo "ok L3 this script survived the commands"
completed=1
if [[ -n "${SKIPPED}" ]]; then
  echo "Sandbox reaper smoke: host legs that ran passed; skipped: ${SKIPPED}."
else
  echo "Sandbox reaper smoke: host legs passed."
fi
