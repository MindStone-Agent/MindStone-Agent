import { randomBytes } from "node:crypto";
import { chmodSync, closeSync, fsyncSync, mkdirSync, openSync, realpathSync, renameSync, rmSync, statSync, writeSync } from "node:fs";
import { dirname } from "node:path";

/**
 * Writes a file so that a reader never sees it partly written: the content goes to a new file in the same folder, is
 * flushed to disk, and is then renamed over the target (a rename within a folder replaces the name in one step). The
 * folder is flushed after the rename where the platform allows it. With `mode`, the file gets exactly that mode;
 * without, a new file gets the process's usual mode. The temporary file is removed if anything fails.
 */
export function writeFileAtomicSync(path: string, content: string, mode?: number): void {
  mkdirSync(dirname(path), { recursive: true });
  const temp = `${path}.tmp-${process.pid}-${randomBytes(4).toString("hex")}`;
  let fd: number | undefined;
  try {
    fd = openSync(temp, "wx", mode ?? 0o666);
    const bytes = Buffer.from(content, "utf8");
    let written = 0;
    while (written < bytes.length) written += writeSync(fd, bytes, written, bytes.length - written);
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
 * The file a config write lands in, and the mode it keeps: a config reached through a link is written at the link's
 * target (the link stays), and an existing file keeps its mode.
 */
export function configWriteTarget(path: string): { target: string; mode?: number } {
  let target = path;
  try {
    target = realpathSync(path);
  } catch {
    // No file yet: written where it was named.
  }
  try {
    return { target, mode: statSync(target).mode & 0o777 };
  } catch {
    return { target };
  }
}
