// Which processes the exec server kills when a command ends (#659). Pure functions over parsed /proc entries: no I/O,
// nothing runs on import, so scripts/smoke-sandbox-reaper.sh tests them on made-up process tables on any OS.
//
// A stray is a process a command started that left the command's process group (setsid, a new group), so the group
// kill at the end of the command missed it. Once the process that started it has exited, it is a child of PID 1, and it
// started at or after the command did, since it descends from the command's shell. A process with any other parent, or
// one that started before the command, is not the command's: a `docker exec` process (its parent is 0, outside the
// container), the image's health check, a harness that shares the PID namespace, or init's older children.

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
 * The pids to kill when a command ends, in table order. A process is selected only when all four hold:
 *   - its parent is PID 1 (a parent of 0, a `docker exec` process, never matches);
 *   - it started at or after the command that just ended (commandStart, in the same clock ticks as `start`);
 *   - it is not the server;
 *   - it is not in a running command's process group.
 * Without a known commandStart (no /proc, or the read failed) nothing is selected.
 */
export function selectStrays(entries, { commandStart, serverPid, runningGroups }) {
  if (!Number.isFinite(commandStart)) return [];
  const selected = [];
  for (const e of entries) {
    if (e.ppid !== 1) continue;
    if (!(e.start >= commandStart)) continue;
    if (e.pid === serverPid) continue;
    if (runningGroups.has(e.pgrp)) continue;
    selected.push(e.pid);
  }
  return selected;
}

/** True while some process in the group is still alive: a zombie (state Z) has already exited and doesn't count. */
export function groupAlive(entries, pgrp) {
  return entries.some((e) => e.pgrp === pgrp && e.state !== "Z");
}
