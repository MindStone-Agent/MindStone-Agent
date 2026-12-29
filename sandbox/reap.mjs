// Which processes the exec server kills when a command ends (#659). No I/O of its own and nothing runs on import:
// reapingMode, selectStrays and reapLeftovers work on parsed /proc entries and are handed their reads, kills, pauses
// and log, so scripts/smoke-sandbox-reaper.sh tests them on made-up process tables on any OS.
//
// Rule 0 (#848): the reaper acts only inside its own container. The server decides once, when it starts, from its own
// /proc entry (/proc/self/stat) and PID 1's name (/proc/1/comm), and logs one line, "reaping on (...)" or
// "reaping off: ...". It reaps only when
//   (a) it is PID 1 of the process namespace /proc shows (a container run without an init), or
//   (b) its parent is PID 1 and PID 1 is docker-init (the stack's `init: true`) or tini.
// Anywhere else (run directly on a host, where PID 1 is systemd, or under another init) it reaps nothing. The pid is
// read from /proc/self/stat, never process.pid: in a PID namespace made without mounting its own /proc (`unshare
// --pid --fork`), process.pid is 1 while /proc still lists the host's processes, and the decision must come from the
// same view as the table the reaper would act on. There, /proc/self shows the host pid, so the server isn't PID 1.
//
// Deny by default: when a command ends, every process is killed except those on a keep list. What a command leaves
// behind is whatever it started that outlived it, however it got there; listing that would mean listing every way out,
// so the list is of what to keep instead:
//   1. PID 1.
//   2. A process in a running command's session. Each command is spawned detached, so its shell leads a session of its
//      own and the session id is the command's pid. The session, not the process group, so that what a running command
//      moves into a group of its own inside its session (`timeout`, a job under `set -m`) is kept while it runs. This
//      lets nothing new in: a finished command's session is no longer a running one, a process that calls setsid
//      leaves the session (and stays reapable), and no process can join another session.
//   3. A process in the server's own process group: the server itself and its helpers. A command can't join it: each
//      command is spawned detached, in a session of its own, and a process can only join a group in its own session.
//   4. A process whose ancestry reaches a process that started before the server, or one whose parent is 0 (a
//      `docker exec` process: the health check, an admin's shell, and everything they start). The walk goes by parent
//      from the process itself upward and stops at the server and at PID 1 without counting either: every orphan's
//      parent is PID 1, and PID 1 always started before the server, so counting it would keep every orphaned stray.
//      Only a real ancestor below PID 1 counts.
// Everything else is reaped: what the server started outside rules 2 and 3, what a finished command left behind, and
// orphans whose whole chain up to PID 1 started after the server. The bound is the server's start, not the command's: whatever one command's reap misses is
// tried again when the next command ends.

/**
 * Parses /proc/<pid>/stat. The name (field 2) is cut at the LAST ")", since a name may hold spaces and parentheses.
 * After it: field 3 state, 4 ppid, 5 pgrp, 6 session, 22 starttime (clock ticks since boot). Returns null for a line it
 * can't read.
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
  const session = Number(fields[3]);
  const start = Number(fields[19]);
  if (![pid, ppid, pgrp, session, start].every(Number.isInteger) || !state) return null;
  return { pid, ppid, pgrp, session, state, start };
}

/** The inits whose child may reap (rule 0, b). Another init (podman's catatonit, dumb-init) turns reaping off. */
export const INITS = new Set(["docker-init", "tini"]);

/**
 * Rule 0: whether the reaper may act, and why, from what the server read once at start. hasProc: the /proc root exists.
 * self: the server's own /proc entry (parseStat of /proc/self/stat), or undefined when it can't be read. initComm:
 * /proc/1/comm as read (a trailing newline is ignored), or undefined. Returns { on, reason }; the server logs
 * "reaping on (<reason>)" or "reaping off: <reason>".
 */
export function reapingMode({ hasProc, self, initComm }) {
  if (!hasProc) return { on: false, reason: "no /proc" };
  if (!self) return { on: false, reason: "the server's own /proc entry can't be read" };
  const init = typeof initComm === "string" ? initComm.trim() : "";
  if (self.pid === 1) return { on: true, reason: "PID 1 of this process namespace" };
  if (self.ppid === 1 && INITS.has(init)) return { on: true, reason: `a child of ${init}, which is PID 1` };
  return { on: false, reason: `not the sandbox container's process (pid ${self.pid}, parent ${self.ppid}, PID 1 is ${init || "unreadable"})` };
}

/**
 * The pids to kill, in table order: every process not on the keep list above. The ancestry walk (rule 4) uses only this
 * table. A parent missing from it (it exited between the reads, or the server can't see it) or a cycle (a torn read can
 * show one) ends the walk with nothing found: the chain is then treated as started after the server, and reaped.
 * Without a known serverStart and serverGroup (no /proc, or the read failed) nothing is selected.
 */
export function selectStrays(entries, { serverStart, serverPid, serverGroup, runningSessions }) {
  if (!Number.isFinite(serverStart) || !Number.isFinite(serverGroup)) return [];
  const byPid = new Map(entries.map((e) => [e.pid, e]));
  const anchored = (e) => {
    const seen = new Set();
    for (let cur = e; cur !== undefined; cur = byPid.get(cur.ppid)) {
      if (cur.pid === serverPid || cur.pid === 1) return false;
      if (seen.has(cur.pid)) return false;
      seen.add(cur.pid);
      if (!(cur.start >= serverStart)) return true;
      if (cur.ppid === 0) return true;
    }
    return false;
  };
  const keep = (e) => e.pid === 1 || runningSessions.has(e.session) || e.pgrp === serverGroup || anchored(e);
  return entries.filter((e) => !keep(e)).map((e) => e.pid);
}

/**
 * One reap, when a command ends. io: read() -> entries or null (no /proc), kill(pid), pause(), log(line).
 * It selects and kills, and reads again, until a pass selects nothing: a process can fork between a read and the kill.
 * After `passes` passes that each killed something it stops, and if processes are still selected it logs how many;
 * they started after the server, so each later command's reap tries them again. A process the server can't signal
 * (one run as root) that isn't kept is selected at every pass and logged at every command's end. Returns what it killed
 * and left.
 */
export async function reapLeftovers(io, { serverStart, serverPid, serverGroup, runningSessions, passes }) {
  let entries = await io.read();
  const killed = [];
  for (let pass = 0; entries; pass += 1) {
    const pids = selectStrays(entries, { serverStart, serverPid, serverGroup, runningSessions: runningSessions() });
    if (pids.length === 0) break;
    if (pass >= passes) {
      io.log(`reap stopped at its bound of ${passes} passes with ${pids.length} still selected; each command's end tries again`);
      return { killed, left: pids };
    }
    for (const pid of pids) { io.kill(pid); killed.push(pid); }
    await io.pause();
    const next = await io.read();
    entries = next ?? [];
  }
  return { killed, left: [] };
}
