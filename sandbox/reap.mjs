// Which processes the exec server kills when a command ends (#659). No I/O of its own and nothing runs on import:
// selectStrays works on parsed /proc entries, and reapLeftovers is handed its reads, kills, pauses and log, so
// scripts/smoke-sandbox-reaper.sh tests both on made-up process tables on any OS.
//
// A stray is a process a command started that left the command's process group (setsid, a new group), so the group
// kill at the end of the command missed it. Once the process that started it has exited, its parent is PID 1. Its own
// children still name it as their parent until it dies, so they are selected with it, and so are theirs. A process
// whose parent is 0 (a `docker exec` process, the health check) is never a root, nor is one that started before the
// server (init's older children). The bound is the server's start, not the command's: anything one command's reap
// misses (a fork between a read and the kill past the last pass) is still taken when the next command ends.

/**
 * Parses /proc/<pid>/stat. The name (field 2) is cut at the LAST ")", since a name may hold spaces and parentheses.
 * After it: field 3 state, 4 ppid, 5 pgrp, 22 starttime (clock ticks since boot). Returns null for a line it can't read.
 */
export function parseStat(text) {
  if (typeof text !== "string") return null;
  const open = text.indexOf(" (");
  const close = text.lastIndexOf(")");
  if (open < 0 || close < open) return null;
  const pid = Number(text.slice(0, open));
  const fields = text.slice(close + 2).trim().split(" ");
  // fields[0] is field 3, so field N is fields[N - 3].
  const state = fields[0];
  const ppid = Number(fields[1]);
  const pgrp = Number(fields[2]);
  const start = Number(fields[19]);
  if (![pid, ppid, pgrp, start].every(Number.isInteger) || !state) return null;
  return { pid, ppid, pgrp, state, start };
}

/**
 * The pids to kill, in table order: every stray, and every process it started. A process is kept (never selected,
 * and the walk doesn't go through it) when it is the server, is in a running command's group, or started before the
 * server. A root is a process that isn't kept and either
 *   - has PID 1 as its parent (a parent of 0, a `docker exec` process, never matches), or
 *   - while the finished command's group is still dying, has a parent in that group and is not in it itself.
 * Then every descendant of a root (by parent, in this table) that isn't kept is selected with it.
 * Without a known serverStart (no /proc, or the read failed) nothing is selected.
 */
export function selectStrays(entries, { serverStart, serverPid, runningGroups, finishedGroup }) {
  if (!Number.isFinite(serverStart)) return [];
  const byPid = new Map(entries.map((e) => [e.pid, e]));
  const kept = (e) => e.pid === serverPid || runningGroups.has(e.pgrp) || !(e.start >= serverStart);
  const isRoot = (e) => {
    if (kept(e)) return false;
    if (e.ppid === 1) return true;
    const parent = byPid.get(e.ppid);
    return finishedGroup !== undefined && parent !== undefined && parent.pgrp === finishedGroup && e.pgrp !== finishedGroup;
  };
  const children = new Map();
  for (const e of entries) children.set(e.ppid, [...(children.get(e.ppid) ?? []), e]);
  const selected = new Set();
  const stack = entries.filter(isRoot);
  while (stack.length) {
    const e = stack.pop();
    if (selected.has(e.pid)) continue;
    selected.add(e.pid);
    for (const child of children.get(e.pid) ?? []) if (!kept(child)) stack.push(child);
  }
  return entries.filter((e) => selected.has(e.pid)).map((e) => e.pid);
}

/** True while some process in the group is still alive: a zombie (state Z) has already exited and doesn't count. */
export function groupAlive(entries, pgrp) {
  return entries.some((e) => e.pgrp === pgrp && e.state !== "Z");
}

/**
 * One reap, when a command ends. io: read() -> entries or null (no /proc), kill(pid), pause(), log(line).
 * First it waits, up to waitPolls pauses, for the finished command's group to die: the group was just sent SIGKILL,
 * and a stray whose parent is still dying in it shows that parent, not PID 1, until the parent has exited. At the cap
 * it goes on with what it sees.
 * Then it selects and kills, and reads again, until a pass selects nothing: a process can fork between a read and the
 * kill. After `passes` passes that each killed something it stops, and if processes are still selected it logs how
 * many; they started after the server, so the next command's reap takes them. Returns what it killed and left.
 */
export async function reapLeftovers(io, { serverStart, serverPid, runningGroups, finishedGroup, waitPolls, passes }) {
  if (!Number.isFinite(serverStart)) return { killed: [], left: [] };
  let entries = await io.read();
  if (!entries) return { killed: [], left: [] };
  for (let i = 0; i < waitPolls && groupAlive(entries, finishedGroup); i += 1) {
    await io.pause();
    entries = (await io.read()) ?? [];
  }
  const killed = [];
  for (let pass = 0; ; pass += 1) {
    const pids = selectStrays(entries, { serverStart, serverPid, runningGroups: runningGroups(), finishedGroup });
    if (pids.length === 0) return { killed, left: [] };
    if (pass >= passes) {
      io.log(`reap stopped at its bound of ${passes} passes with ${pids.length} still selected; the next command's reap takes them`);
      return { killed, left: pids };
    }
    for (const pid of pids) { io.kill(pid); killed.push(pid); }
    await io.pause();
    const next = await io.read();
    entries = next ?? [];
  }
}
