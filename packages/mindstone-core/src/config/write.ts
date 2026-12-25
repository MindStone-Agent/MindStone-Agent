import { randomBytes } from "node:crypto";
import { chmodSync, closeSync, fchownSync, fsyncSync, mkdirSync, openSync, realpathSync, renameSync, rmSync, statSync, writeSync } from "node:fs";
import { dirname } from "node:path";

/**
 * Writes a file so that a reader never sees it partly written: the content goes to a new file in the same folder, is
 * flushed to disk, and is then renamed over the target (a rename within a folder replaces the name in one step). The
 * folder is flushed after the rename where the platform allows it. With `mode`, the file gets exactly that mode;
 * without, a new file gets the process's usual mode. With `owner`, a process running as root gives the new file that
 * owner before the rename, so a write as root keeps the file's owner. The temporary file is removed if anything fails.
 * `content` is text (written as UTF-8) or bytes (written as they are).
 */
export function writeFileAtomicSync(path: string, content: string | Buffer, mode?: number, owner?: { uid: number; gid: number }): void {
  mkdirSync(dirname(path), { recursive: true });
  const temp = `${path}.tmp-${process.pid}-${randomBytes(4).toString("hex")}`;
  let fd: number | undefined;
  try {
    fd = openSync(temp, "wx", mode ?? 0o666);
    const bytes = typeof content === "string" ? Buffer.from(content, "utf8") : content;
    let written = 0;
    while (written < bytes.length) written += writeSync(fd, bytes, written, bytes.length - written);
    if (owner && process.getuid?.() === 0) fchownSync(fd, owner.uid, owner.gid);
    fsyncSync(fd);
    closeSync(fd);
    fd = undefined;
    if (mode !== undefined) chmodSync(temp, mode);
    renameSync(temp, path);
  } catch (error) {
    if (fd !== undefined) {
      try {
        closeSync(fd);
      } catch {
        // Already closed.
      }
    }
    rmSync(temp, { force: true });
    throw error;
  }
  try {
    const folder = openSync(dirname(path), "r");
    try {
      fsyncSync(folder);
    } finally {
      closeSync(folder);
    }
  } catch {
    // Not every platform can open or flush a folder (Windows); the rename has still replaced the file whole.
  }
}

/**
 * The file a config write lands in, and the mode and owner it keeps: a config reached through a link is written at the
 * link's target (the link stays), and an existing file keeps its mode and its owner.
 */
export function configWriteTarget(path: string): { target: string; mode?: number; owner?: { uid: number; gid: number } } {
  let target = path;
  try {
    target = realpathSync(path);
  } catch {
    // No file yet: written where it was named.
  }
  try {
    const stat = statSync(target);
    return { target, mode: stat.mode & 0o777, owner: { uid: stat.uid, gid: stat.gid } };
  } catch {
    return { target };
  }
}
