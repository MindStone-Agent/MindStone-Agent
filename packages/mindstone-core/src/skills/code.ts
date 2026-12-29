/**
 * Skill code and files (#403, slice 1): a skill can carry a `files/` folder (references, scripts, small
 * data) beside its skill.json and SKILL.md, and the sandbox gets them read-only at /skills/<id>/.
 *
 * EVERY check on a skill's files lives in this module, and every path that reads, keeps or serves them
 * calls it, never a copy of its rules (#403, relied on by #395):
 * - validateSkillFilePath: what a path may look like (ASCII, no hidden or option-like names, no `..`,
 *   bounded depth and length, SKILL.md and skill.json reserved at the top).
 * - checkSkillFileSet: a whole set (count, per-file and total size, case and file-versus-folder clashes),
 *   with each file's size and sha256 worked out here. Every way in ends in it.
 * - readSkillFilesDir: the only code that reads a files tree from disk. It refuses anything but regular
 *   files and folders and refuses hard links; it holds each folder open while it reads and checks it is
 *   the folder it listed, and reads each file through one file descriptor that must be the very file the
 *   walk saw, so the bytes hashed are the bytes later written (see its comment for exactly what holds).
 *   With a manifest, the set read must be exactly the manifest's.
 * - decodeSkillFilesUpload: the admin API's base64 upload, canonical base64 only (it must round-trip).
 * - readSkillSourceDir: a skill's source folder for the CLI's --from-dir (MindStone's or Claude's layout).
 * - writeSkillFilesTree / writeSkillFileEntriesInto: write a checked set, checking each path again.
 * - copySkillForSandbox: the sandbox's copy of one installed skill, verified against its manifest.
 * - parseSkillFilesManifest: the `files` list in skill.json, checked on every load without hashing.
 * - packSkillFileProblem: what a pack may not carry (skill files aren't supported in packs yet).
 * - installedSkillHasFiles: whether a write without files would drop an installed skill's files.
 *
 * The paths that use it, and the test that fails if one skips it: scripts/smoke-skill-files-core.mjs, F6.
 */
import { createHash, randomBytes } from "node:crypto";
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  fchmodSync,
  fstatSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  readSync,
  readdirSync,
  realpathSync,
  writeFileSync,
  renameSync,
  rmSync,
  chmodSync,
  writeSync,
  type Stats,
} from "node:fs";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { parseSkillProposal } from "../channels/approval.js";

/** The limits on a skill's files, with the reasons in docs/operations/SKILLS.md ("Skills with files"). */
export const SKILL_FILES_LIMITS = {
  /** Files in one skill. */
  maxFiles: 200,
  /** Bytes in one file. */
  maxFileBytes: 2 * 1024 * 1024,
  /** Bytes in all of one skill's files. */
  maxTotalBytes: 8 * 1024 * 1024,
  /** Parts in one path, the file name included. */
  maxDepth: 8,
  /** Bytes in one whole path. */
  maxPathBytes: 240,
  /** Folders one walk visits before it gives up. */
  maxDirs: 256,
  /** The admin API's body when it carries files: 8 MiB as base64 is about 10.7 MiB, plus JSON. */
  maxRequestBytes: 12 * 1024 * 1024,
  /** Characters of SKILL.md the CLI's --from-dir takes (the admin API keeps its own instructions limit). */
  maxSkillMarkdownChars: 200_000,
} as const;

/** The folder in a skill (draft or installed) that holds its files. */
export const SKILL_FILES_DIRNAME = "files";
/** Where the sandbox sees installed skills' files: /skills/<id>/ holds SKILL.md and the files. */
export const SKILL_FILES_SANDBOX_ROOT = "/skills";

export type SkillFileManifestEntry = { path: string; size: number; sha256: string };
export type SkillFileEntry = { path: string; bytes: Buffer };

export type SkillFilesFailure = { ok: false; code: "invalid_files"; error: string; path?: string };
export type SkillFilesCheck =
  | { ok: true; entries: SkillFileEntry[]; manifest: SkillFileManifestEntry[]; totalBytes: number }
  | SkillFilesFailure;

/** A refusal thrown by the writers: `invalid_files` (a path or set breaks a rule), `skill_has_files` (a write would drop them). */
export class SkillFilesError extends Error {
  constructor(message: string, readonly code: "invalid_files" | "skill_has_files", readonly path?: string) {
    super(message);
    this.name = "SkillFilesError";
  }
}

/**
 * One part of a path: ASCII letters, digits and `_ . + -`, starting with a letter, digit or `_` (so no `.`,
 * `..`, hidden file or `-option`), not ending in a dot (Windows drops it), at most 100 bytes. ASCII only:
 * no NFC/NFD twins or lookalikes. One pattern, so the whole rule is in one place.
 */
const SKILL_FILE_PART = /^[A-Za-z0-9_](?:[A-Za-z0-9._+-]{0,98}[A-Za-z0-9_+-])?$/;
/** Names the sandbox's /skills/<id>/ keeps for itself (compared ignoring case): MindStone puts SKILL.md there. */
const RESERVED_TOP_LEVEL = new Set(["skill.md", "skill.json"]);

const SKILL_ID_PATTERN = /^[a-z0-9][a-z0-9-]*$/;

/** Why `id` can't be a skill id (lowercase letters, digits and hyphens; not "drafts"), or undefined when it can. */
export function validateSkillId(id: string): string | undefined {
  if (typeof id !== "string" || !SKILL_ID_PATTERN.test(id)) return `Invalid skill id "${id}": expected lowercase letters, digits, and hyphens`;
  if (id === "drafts") return `Invalid skill id "drafts": reserved for the draft area`;
  return undefined;
}

/** The path as it may be quoted in an error: JSON-escaped, at most 100 characters of it. */
export function quoteSkillFilePath(path: unknown): string {
  const text = typeof path === "string" ? path : String(path);
  return JSON.stringify(text.length > 100 ? `${text.slice(0, 100)}...` : text);
}

/** Why `path` can't be a skill file's path, or undefined when it can. */
export function validateSkillFilePath(path: unknown): string | undefined {
  if (typeof path !== "string" || path.length === 0) return "a file path must be a non-empty string";
  if (Buffer.byteLength(path, "utf8") > SKILL_FILES_LIMITS.maxPathBytes) return `the path ${quoteSkillFilePath(path)} is longer than ${SKILL_FILES_LIMITS.maxPathBytes} bytes`;
  const parts = path.split("/");
  if (parts.length > SKILL_FILES_LIMITS.maxDepth) return `the path ${quoteSkillFilePath(path)} is more than ${SKILL_FILES_LIMITS.maxDepth} levels deep`;
  for (const part of parts) {
    if (!SKILL_FILE_PART.test(part)) {
      return `the path ${quoteSkillFilePath(path)} has a part that isn't allowed: each part is ASCII letters, digits and _ . + -, starts with a letter, digit or _, doesn't end in a dot, and is at most 100 bytes (no empty parts, so no leading, trailing or double slash)`;
    }
  }
  if (parts.length === 1 && RESERVED_TOP_LEVEL.has(path.toLowerCase())) return `the path ${quoteSkillFilePath(path)} is reserved: the sandbox puts the skill's own SKILL.md there`;
  return undefined;
}

/**
 * Clashes in a set of paths: the same path twice, two paths equal once lowercased (one would overwrite the
 * other on a file system that ignores case), or a path that is also a folder of another (`a` and `a/b`).
 */
function pathSetProblem(paths: string[]): { error: string; path: string } | undefined {
  const lowered = new Map<string, string>();
  for (const path of paths) {
    const key = path.toLowerCase();
    const other = lowered.get(key);
    if (other !== undefined) return { error: `the paths ${quoteSkillFilePath(other)} and ${quoteSkillFilePath(path)} are the same once case is ignored`, path };
    lowered.set(key, path);
  }
  for (const path of paths) {
    const parts = path.toLowerCase().split("/");
    for (let i = 1; i < parts.length; i += 1) {
      const folder = lowered.get(parts.slice(0, i).join("/"));
      if (folder !== undefined) return { error: `${quoteSkillFilePath(folder)} is a file and also a folder of ${quoteSkillFilePath(path)}`, path };
    }
  }
  return undefined;
}

function sha256Hex(bytes: Buffer): string {
  return createHash("sha256").update(bytes).digest("hex");
}

function byPath(a: { path: string }, b: { path: string }): number {
  // Paths are ASCII, so code-unit order is byte order.
  return a.path < b.path ? -1 : a.path > b.path ? 1 : 0;
}

/** The whole check on a set of files, with their bytes in memory. Every way in ends here. */
export function checkSkillFileSet(entries: SkillFileEntry[]): SkillFilesCheck {
  if (!Array.isArray(entries)) return { ok: false, code: "invalid_files", error: "files must be a list" };
  if (entries.length > SKILL_FILES_LIMITS.maxFiles) return { ok: false, code: "invalid_files", error: `a skill has at most ${SKILL_FILES_LIMITS.maxFiles} files (got ${entries.length})` };
  let totalBytes = 0;
  for (const entry of entries) {
    const pathError = validateSkillFilePath(entry?.path);
    if (pathError) return { ok: false, code: "invalid_files", error: pathError, path: typeof entry?.path === "string" ? entry.path : undefined };
    if (!Buffer.isBuffer(entry.bytes)) return { ok: false, code: "invalid_files", error: `the file ${quoteSkillFilePath(entry.path)} has no content`, path: entry.path };
    if (entry.bytes.length > SKILL_FILES_LIMITS.maxFileBytes) {
      return { ok: false, code: "invalid_files", error: `the file ${quoteSkillFilePath(entry.path)} is larger than ${SKILL_FILES_LIMITS.maxFileBytes} bytes`, path: entry.path };
    }
    totalBytes += entry.bytes.length;
  }
  if (totalBytes > SKILL_FILES_LIMITS.maxTotalBytes) return { ok: false, code: "invalid_files", error: `a skill's files hold at most ${SKILL_FILES_LIMITS.maxTotalBytes} bytes in all (got ${totalBytes})` };
  const clash = pathSetProblem(entries.map((entry) => entry.path));
  if (clash) return { ok: false, code: "invalid_files", error: clash.error, path: clash.path };
  const sorted = [...entries].sort(byPath);
  return {
    ok: true,
    entries: sorted,
    manifest: sorted.map((entry) => ({ path: entry.path, size: entry.bytes.length, sha256: sha256Hex(entry.bytes) })),
    totalBytes,
  };
}

/**
 * The `files` list in a skill.json, checked on every load (the loader runs on every turn, so nothing is
 * hashed here): its shape, every path through validateSkillFilePath, the declared sizes against the
 * limits, sorted with no clashes. Absent is a text-only skill. A bad list is the skill's load error.
 */
export function parseSkillFilesManifest(value: unknown): { ok: true; manifest: SkillFileManifestEntry[] } | { ok: false; error: string } {
  if (value === undefined) return { ok: true, manifest: [] };
  if (!Array.isArray(value)) return { ok: false, error: "skill.json files must be a list" };
  if (value.length > SKILL_FILES_LIMITS.maxFiles) return { ok: false, error: `skill.json lists more than ${SKILL_FILES_LIMITS.maxFiles} files` };
  const manifest: SkillFileManifestEntry[] = [];
  let total = 0;
  for (const item of value) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return { ok: false, error: "each entry in skill.json files must be an object" };
    const record = item as Record<string, unknown>;
    if (Object.keys(record).sort().join(",") !== "path,sha256,size") return { ok: false, error: "each entry in skill.json files has exactly path, size and sha256" };
    const pathError = validateSkillFilePath(record.path);
    if (pathError) return { ok: false, error: `skill.json files: ${pathError}` };
    const size = record.size;
    if (typeof size !== "number" || !Number.isInteger(size) || size < 0 || size > SKILL_FILES_LIMITS.maxFileBytes) return { ok: false, error: `skill.json files: the size of ${quoteSkillFilePath(record.path)} is not a whole number within the limit` };
    if (typeof record.sha256 !== "string" || !/^[0-9a-f]{64}$/.test(record.sha256)) return { ok: false, error: `skill.json files: the sha256 of ${quoteSkillFilePath(record.path)} is not 64 lowercase hex characters` };
    total += size;
    manifest.push({ path: record.path as string, size, sha256: record.sha256 });
  }
  if (total > SKILL_FILES_LIMITS.maxTotalBytes) return { ok: false, error: `skill.json files add up to more than ${SKILL_FILES_LIMITS.maxTotalBytes} bytes` };
  for (let i = 1; i < manifest.length; i += 1) {
    if (byPath(manifest[i - 1]!, manifest[i]!) >= 0) return { ok: false, error: "skill.json files must be sorted by path, with no path twice" };
  }
  const clash = pathSetProblem(manifest.map((entry) => entry.path));
  if (clash) return { ok: false, error: `skill.json files: ${clash.error}` };
  return { ok: true, manifest };
}

/**
 * What may not be read as a skill file, from its lstat (in the walk) or fstat (once open): anything but a
 * regular file or a folder (a link, a FIFO, a socket, a device), and a file with another hard link.
 */
function entryKindProblem(stat: Stats): string | undefined {
  if (!stat.isFile() && !stat.isDirectory()) return stat.isSymbolicLink() ? "is a link" : "is not a regular file or a folder";
  if (stat.isFile() && stat.nlink > 1) return "has another hard link";
  return undefined;
}

const O_NOFOLLOW = fsConstants.O_NOFOLLOW ?? 0;
const O_NONBLOCK = fsConstants.O_NONBLOCK ?? 0;
const O_DIRECTORY = fsConstants.O_DIRECTORY ?? 0;

/**
 * Where an open folder's entries can be named relative to the folder itself, not its path: Linux's
 * /proc/self/fd/<fd>/<name> resolves through the open descriptor, so a folder renamed or replaced after it
 * was opened is not followed. Elsewhere (macOS) names go through the folder's path, and the walk instead
 * checks that every folder still is the one it opened (device and inode) after it has read everything.
 */
function fdRelativeRoot(): string | undefined {
  try {
    return lstatSync("/proc/self/fd").isDirectory() ? "/proc/self/fd" : undefined;
  } catch {
    return undefined;
  }
}

/**
 * Where entries can't be named through the open folder (macOS), a folder is read only when no other user
 * can change it: it is owned by this user (or root), and not writable by group or others unless it is
 * sticky (as /tmp is). On Linux the walk names entries through the open folder and needs no such rule.
 */
function writableByAnother(stat: Stats): boolean {
  const uid = process.getuid?.();
  if (uid === undefined) return false;
  const sticky = (stat.mode & 0o1000) !== 0;
  return (stat.uid !== uid && stat.uid !== 0) || ((stat.mode & 0o022) !== 0 && !sticky);
}

/** The refusal for a folder another user can change. */
function writableByAnotherProblem(label: string): string {
  return `${label} can be changed by another user; build from a folder only you can write`;
}

/**
 * Without fd-relative names: the first folder above `path` (up to /) that another user can change, if any.
 * The folders judged are the real ones: `path` is resolved to its real path first, so a folder reached
 * through a link is judged where it really is.
 */
function ancestorWritableByAnother(path: string): string | undefined {
  let current = realOrResolvedFromParent(path);
  for (;;) {
    const parent = dirname(current);
    if (parent === current) return undefined;
    current = parent;
    let stat: Stats;
    try {
      stat = lstatSync(current);
    } catch {
      return undefined;
    }
    if (stat.isDirectory() && writableByAnother(stat)) return current;
  }
}

export type ReadNoFollowResult = { ok: true; bytes: Buffer } | { ok: false; error: string };

/**
 * One regular file read through one descriptor, never following a link: opened O_NOFOLLOW (and
 * O_NONBLOCK, so a FIFO swapped in can't hang the read), then the descriptor itself must be a regular
 * file with one link and, when `expect` is given, the very file (device and inode) a walk saw. At most
 * `maxBytes` are read; more is refused. `label` names the file in errors.
 */
export function readRegularFileNoFollow(path: string, maxBytes: number, label: string, expect?: { dev: number; ino: number }): ReadNoFollowResult {
  let fd: number;
  try {
    fd = openSync(path, fsConstants.O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    // With `expect`, a walk saw a regular file here a moment ago; without it, the file is a link.
    if (code === "ELOOP" || code === "EMLINK") return { ok: false, error: expect ? `${label} became a link while it was read` : `${label} is a link` };
    if (code === "ENOENT") return { ok: false, error: `${label} is missing` };
    return { ok: false, error: `${label} can't be opened (${code ?? "error"})` };
  }
  try {
    const stat = fstatSync(fd);
    const kind = entryKindProblem(stat);
    if (kind) return { ok: false, error: `${label} ${kind}` };
    if (stat.isDirectory()) return { ok: false, error: `${label} is a folder, not a file` };
    if (expect && (stat.dev !== expect.dev || stat.ino !== expect.ino)) return { ok: false, error: `${label} changed while it was read (it is not the file that was checked)` };
    if (stat.size > maxBytes) return { ok: false, error: `${label} is larger than ${maxBytes} bytes` };
    const chunks: Buffer[] = [];
    let total = 0;
    const buffer = Buffer.alloc(64 * 1024);
    for (;;) {
      let read: number;
      try {
        read = readSync(fd, buffer, 0, buffer.length, null);
      } catch (error) {
        // A FIFO with nothing written: EAGAIN. It isn't a regular file, and never gets this far.
        return { ok: false, error: `${label} can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})` };
      }
      if (read === 0) break;
      total += read;
      if (total > maxBytes) return { ok: false, error: `${label} is larger than ${maxBytes} bytes` };
      chunks.push(Buffer.from(buffer.subarray(0, read)));
    }
    return { ok: true, bytes: Buffer.concat(chunks, total) };
  } finally {
    closeSync(fd);
  }
}

/** Internal, for the smoke's deterministic swap tests only (not part of the API). */
export type SkillFilesReadHooks = {
  /** After a folder is open and before it is listed. */
  afterOpenDir?: (folder: { path: string; full: string }) => void;
  /** After the walk, before any file is read. */
  afterWalk?: (walked: Array<{ path: string; full: string }>) => void;
  /** After every file is read, just before the folders are checked again. */
  beforeFolderCheck?: () => void;
};

/**
 * Compare a set read from disk with the manifest it must match: the same paths (nothing missing, nothing
 * extra) and, path by path, the same sha256.
 */
function manifestMismatch(manifest: SkillFileManifestEntry[], expect: SkillFileManifestEntry[]): { error: string; path?: string } | undefined {
  const want = new Map(expect.map((entry) => [entry.path, entry.sha256]));
  const have = new Map(manifest.map((entry) => [entry.path, entry.sha256]));
  const extra = [...have.keys()].filter((path) => !want.has(path));
  const missing = [...want.keys()].filter((path) => !have.has(path));
  if (extra.length > 0 || missing.length > 0) {
    const first = extra[0] ?? missing[0]!;
    return {
      error: extra.length > 0 ? `the file ${quoteSkillFilePath(first)} is not in the skill's manifest (a file was added after it was checked)` : `the file ${quoteSkillFilePath(first)} in the skill's manifest is missing`,
      path: first,
    };
  }
  for (const [path, sha256] of have) {
    if (want.has(path) && want.get(path) !== sha256) return { error: `the file ${quoteSkillFilePath(path)} changed after it was checked (its sha256 is not the manifest's)`, path };
  }
  return undefined;
}

/**
 * Read a files tree from disk: `dir` is a skill's `files/` folder (missing means no files), or, with
 * `skipTopLevel`, a folder whose other top-level entries (SKILL.md, skill.json) are not files. Stops early
 * past the file, folder, depth and total-size limits. With `expect`, the set read must equal that manifest.
 * Ends in checkSkillFileSet.
 *
 * What holds below `dir`: `dir` itself is opened without following a link; every folder under it is held
 * open from before it is listed until every file is read, and must be the folder (device and inode) its
 * parent's listing showed; every entry is looked at without following it and must be a regular file or a
 * folder; every file is opened without following a link and must be the very file (device and inode) the
 * listing showed. On Linux entries are named through the open folder (/proc/self/fd). Elsewhere (macOS)
 * names go through paths, so every folder, and every folder above the files folder, must be one no other
 * user can change (judged on the open descriptor, and up to /). On every platform the walk finally checks
 * that each folder's path, the files folder's included, still leads to the folder it opened, and refuses
 * the whole set if one doesn't.
 */
export function readSkillFilesDir(
  dir: string,
  options: { expect?: SkillFileManifestEntry[]; skipTopLevel?: string[]; hooks?: SkillFilesReadHooks } = {},
): SkillFilesCheck {
  const refuse = (error: string, path?: string): SkillFilesFailure => ({ ok: false, code: "invalid_files", error, ...(path !== undefined ? { path } : {}) });
  const fdRoot = fdRelativeRoot();
  const opened: Array<{ fd: number; full: string; rel: string; dev: number; ino: number }> = [];
  const inside = (folder: { fd: number; full: string }, name: string) => (fdRoot ? `${fdRoot}/${folder.fd}/${name}` : join(folder.full, name));
  const openFolder = (path: string, full: string, rel: string, expect?: { dev: number; ino: number }): { fd: number; full: string; rel: string; dev: number; ino: number } | { error: string } | undefined => {
    let fd: number;
    try {
      fd = openSync(path, fsConstants.O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code === "ENOENT" && rel === "") return undefined;
      if (code === "ELOOP" || code === "EMLINK" || code === "ENOTDIR") {
        // Refused either way; the lstat only picks the words (macOS says ENOTDIR for a link with O_DIRECTORY).
        let link = code !== "ENOTDIR";
        try {
          link = link || lstatSync(path).isSymbolicLink();
        } catch {
          // Gone meanwhile: say it isn't a folder.
        }
        const what = link ? "is a link" : "is not a folder";
        return { error: rel === "" ? `the files folder ${what}` : `${quoteSkillFilePath(rel)} ${what}` };
      }
      return { error: `the folder ${quoteSkillFilePath(rel || ".")} can't be read (${code ?? "error"})` };
    }
    const stat = fstatSync(fd);
    const folder = { fd, full, rel, dev: stat.dev, ino: stat.ino };
    opened.push(folder);
    if (!stat.isDirectory()) return { error: rel === "" ? "the files folder is not a folder" : `${quoteSkillFilePath(rel)} is not a folder` };
    if (expect && (stat.dev !== expect.dev || stat.ino !== expect.ino)) return { error: `the folder ${quoteSkillFilePath(rel)} changed while it was read` };
    // Judged on the open descriptor, which no one can swap: without fd-relative names, only a folder no
    // other user can change is read.
    if (!fdRoot && writableByAnother(stat)) return { error: writableByAnotherProblem(rel === "" ? "the files folder" : `the folder ${quoteSkillFilePath(rel)}`) };
    return folder;
  };
  try {
    const walked: Array<{ path: string; full: string; at: string; dev: number; ino: number }> = [];
    if (!fdRoot) {
      const above = ancestorWritableByAnother(dir);
      if (above) return refuse(writableByAnotherProblem("a folder above the files folder"));
    }
    const root = openFolder(dir, dir, "");
    if (root && "error" in root) return refuse(root.error);
    if (root) {
      const skip = new Set(options.skipTopLevel ?? []);
      const stack: Array<{ folder: { fd: number; full: string; rel: string }; depth: number }> = [{ folder: root, depth: 0 }];
      // Folders are counted as they are found, before one is opened, so no more than the limit is ever held open.
      let dirs = 1;
      while (stack.length > 0) {
        const { folder, depth } = stack.pop()!;
        options.hooks?.afterOpenDir?.({ path: folder.rel, full: folder.full });
        let names: string[];
        try {
          names = readdirSync(fdRoot ? `${fdRoot}/${folder.fd}` : folder.full);
        } catch (error) {
          return refuse(`the folder ${quoteSkillFilePath(folder.rel || ".")} can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})`);
        }
        for (const name of names) {
          if (depth === 0 && skip.has(name)) continue;
          const rel = folder.rel ? `${folder.rel}/${name}` : name;
          const full = join(folder.full, name);
          const at = inside(folder, name);
          let stat: Stats;
          try {
            stat = lstatSync(at);
          } catch (error) {
            return refuse(`${quoteSkillFilePath(rel)} can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})`, rel);
          }
          const kind = entryKindProblem(stat);
          if (kind) return refuse(`${quoteSkillFilePath(rel)} ${kind}; a skill's files are regular files and folders only`, rel);
          if (stat.isDirectory()) {
            // A folder at depth maxDepth could only hold files deeper than the limit.
            if (depth + 1 >= SKILL_FILES_LIMITS.maxDepth) return refuse(`the path ${quoteSkillFilePath(`${rel}/...`)} is more than ${SKILL_FILES_LIMITS.maxDepth} levels deep`, rel);
            dirs += 1;
            if (dirs > SKILL_FILES_LIMITS.maxDirs) return refuse(`a skill's files are in at most ${SKILL_FILES_LIMITS.maxDirs} folders`);
            const child = openFolder(at, full, rel, { dev: stat.dev, ino: stat.ino });
            if (!child || "error" in child) return refuse(child ? child.error : `${quoteSkillFilePath(rel)} is missing`, rel);
            stack.push({ folder: child, depth: depth + 1 });
            continue;
          }
          walked.push({ path: rel, full, at, dev: stat.dev, ino: stat.ino });
          if (walked.length > SKILL_FILES_LIMITS.maxFiles) return refuse(`a skill has at most ${SKILL_FILES_LIMITS.maxFiles} files`);
        }
      }
    }
    options.hooks?.afterWalk?.(walked.map(({ path, full }) => ({ path, full })));
    const entries: SkillFileEntry[] = [];
    let total = 0;
    for (const file of walked) {
      const read = readRegularFileNoFollow(file.at, SKILL_FILES_LIMITS.maxFileBytes, quoteSkillFilePath(file.path), { dev: file.dev, ino: file.ino });
      if (!read.ok) return refuse(read.error, file.path);
      // The total is checked as the files are read, so no more than the limit (plus one file) is ever held.
      total += read.bytes.length;
      if (total > SKILL_FILES_LIMITS.maxTotalBytes) return refuse(`a skill's files hold at most ${SKILL_FILES_LIMITS.maxTotalBytes} bytes in all`);
      entries.push({ path: file.path, bytes: read.bytes });
    }
    options.hooks?.beforeFolderCheck?.();
    // Every folder's path, the files folder's included, must still lead to the folder that was opened and listed.
    for (const folder of opened) {
      let now: Stats;
      try {
        now = lstatSync(folder.full);
      } catch {
        return refuse(`the folder ${quoteSkillFilePath(folder.rel || ".")} changed while it was read`);
      }
      if (now.dev !== folder.dev || now.ino !== folder.ino) return refuse(`the folder ${quoteSkillFilePath(folder.rel || ".")} changed while it was read`);
    }
    const checked = checkSkillFileSet(entries);
    if (!checked.ok) return checked;
    if (options.expect) {
      const mismatch = manifestMismatch(checked.manifest, options.expect);
      if (mismatch) return refuse(mismatch.error, mismatch.path);
    }
    return checked;
  } finally {
    for (const folder of opened) closeSync(folder.fd);
  }
}

/**
 * The admin API's `files`: a list of `{ path, contentBase64, sha256? }`, nothing else. The base64 must be
 * canonical (decoding then encoding again gives the same text), and a given sha256 must match. Ends in
 * checkSkillFileSet.
 */
export function decodeSkillFilesUpload(value: unknown): SkillFilesCheck {
  const refuse = (error: string, path?: unknown): SkillFilesFailure => ({ ok: false, code: "invalid_files", error, ...(typeof path === "string" ? { path: path.slice(0, 100) } : {}) });
  if (!Array.isArray(value)) return refuse("files must be a list of { path, contentBase64, sha256? }");
  if (value.length > SKILL_FILES_LIMITS.maxFiles) return refuse(`a skill has at most ${SKILL_FILES_LIMITS.maxFiles} files (got ${value.length})`);
  const entries: SkillFileEntry[] = [];
  for (const item of value) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return refuse("each file must be an object { path, contentBase64, sha256? }");
    const record = item as Record<string, unknown>;
    const unknown = Object.keys(record).filter((key) => key !== "path" && key !== "contentBase64" && key !== "sha256");
    if (unknown.length > 0) return refuse(`a file has keys that aren't allowed: ${unknown.slice(0, 3).map((key) => quoteSkillFilePath(key)).join(", ")}`, record.path);
    const pathError = validateSkillFilePath(record.path);
    if (pathError) return refuse(pathError, record.path);
    const content = record.contentBase64;
    if (typeof content !== "string") return refuse(`the file ${quoteSkillFilePath(record.path)} has no contentBase64`, record.path);
    // Canonical means it round-trips: Node's decoder skips what isn't base64, so decode, encode again,
    // and compare. Anything else (missing padding, stray characters, unused bits set) is refused.
    const bytes = Buffer.from(content, "base64");
    if (bytes.toString("base64") !== content) return refuse(`the content of ${quoteSkillFilePath(record.path)} is not canonical base64`, record.path);
    if (record.sha256 !== undefined && (typeof record.sha256 !== "string" || record.sha256.toLowerCase() !== sha256Hex(bytes))) {
      return refuse(`the sha256 given for ${quoteSkillFilePath(record.path)} doesn't match its content`, record.path);
    }
    entries.push({ path: record.path as string, bytes });
  }
  return checkSkillFileSet(entries);
}

/**
 * Write checked entries under `root` (an empty folder the caller made): folders 0755, files 0644 with no
 * exec bit whatever the umask, each file created new and never through a link. Each path is checked again
 * with validateSkillFilePath (the same function, not a second rule), against a caller that skipped
 * checkSkillFileSet, and must resolve inside `root`. Shared by writeSkillFilesTree and the mirror.
 */
export function writeSkillFileEntriesInto(root: string, entries: SkillFileEntry[]): void {
  const base = resolve(root);
  for (const entry of entries) {
    const pathError = validateSkillFilePath(entry.path);
    if (pathError) throw new SkillFilesError(pathError, "invalid_files", typeof entry.path === "string" ? entry.path : undefined);
    const target = resolve(base, entry.path);
    if (!target.startsWith(`${base}${sep}`)) throw new SkillFilesError(`the path ${quoteSkillFilePath(entry.path)} escapes the skill's folder`, "invalid_files", entry.path);
    const parts = entry.path.split("/");
    let folder = base;
    for (const part of parts.slice(0, -1)) {
      folder = join(folder, part);
      if (!existsSync(folder)) {
        mkdirSync(folder);
        chmodSync(folder, 0o755);
      }
    }
    const fd = openSync(target, fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | O_NOFOLLOW, 0o644);
    try {
      let offset = 0;
      while (offset < entry.bytes.length) offset += writeSync(fd, entry.bytes, offset, entry.bytes.length - offset);
      fchmodSync(fd, 0o644);
    } finally {
      closeSync(fd);
    }
  }
}

/**
 * Replace `parentDir/files` with `entries`: written into a fresh `.files-*` folder first, then swapped in
 * (the old folder renamed aside, the new one renamed in, the old one removed; removing never follows a
 * link). No entries removes `files`.
 */
export function writeSkillFilesTree(parentDir: string, entries: SkillFileEntry[]): void {
  const target = join(parentDir, SKILL_FILES_DIRNAME);
  if (entries.length === 0) {
    rmSync(target, { recursive: true, force: true });
    return;
  }
  mkdirSync(parentDir, { recursive: true });
  const staging = mkdtempSync(join(parentDir, ".files-"));
  let old: string | undefined;
  try {
    chmodSync(staging, 0o755);
    writeSkillFileEntriesInto(staging, entries);
    if (pathExists(target)) {
      old = join(parentDir, `.files-old-${randomBytes(6).toString("hex")}`);
      renameSync(target, old);
    }
    renameSync(staging, target);
  } catch (error) {
    rmSync(staging, { recursive: true, force: true });
    if (old && !pathExists(target)) renameSync(old, target);
    throw error;
  }
  if (old) rmSync(old, { recursive: true, force: true });
}

/** Anything at `path`, a dangling link included. */
function pathExists(path: string): boolean {
  try {
    lstatSync(path);
    return true;
  } catch {
    return false;
  }
}

/**
 * Whether the installed skill `<skillsDir>/<id>` lists files in its skill.json: read raw, so a skill whose
 * manifest is broken (and so doesn't load) still counts. A write that would drop them is refused
 * (`skill_has_files`): an approved chat proposal, a pack, a default.
 */
export function installedSkillHasFiles(skillsDir: string, skillId: string): boolean {
  try {
    const parsed = JSON.parse(readFileSync(join(skillsDir, skillId, "skill.json"), "utf-8")) as { files?: unknown };
    return Array.isArray(parsed?.files) && parsed.files.length > 0;
  } catch {
    return false;
  }
}

/** One line for logs and the CLI: "3 files, 12034 bytes". */
export function describeSkillFiles(manifest: SkillFileManifestEntry[] | undefined): string {
  const list = manifest ?? [];
  const bytes = list.reduce((sum, entry) => sum + entry.size, 0);
  return `${list.length} file${list.length === 1 ? "" : "s"}, ${bytes} bytes`;
}

/** The fingerprint of what the sandbox would see for a skill: its SKILL.md and its manifest. */
export function skillFilesFingerprint(skillMarkdown: string, manifest: SkillFileManifestEntry[]): string {
  return createHash("sha256").update(skillMarkdown).update("\0").update(JSON.stringify(manifest)).digest("hex");
}



// ---------------------------------------------------------------- the sandbox's copy
/** The most bytes of SKILL.md the sandbox's copy takes (the CLI takes up to 200,000 characters of UTF-8). */
const SANDBOX_SKILL_MD_MAX_BYTES = 1024 * 1024;

/**
 * Write the sandbox's copy of one installed skill into `target` (an empty folder the caller made): its
 * files, read again from `<skillDir>/files` against `manifest` (readSkillFilesDir), and SKILL.md, read
 * through the same no-follow reader. Throws with the reason when anything doesn't match; the caller
 * withdraws the copy.
 */
export function copySkillForSandbox(skillDir: string, manifest: SkillFileManifestEntry[], target: string): void {
  const files = readSkillFilesDir(join(skillDir, SKILL_FILES_DIRNAME), { expect: manifest });
  if (!files.ok) throw new SkillFilesError(files.error, "invalid_files", files.path);
  const md = readRegularFileNoFollow(join(skillDir, "SKILL.md"), SANDBOX_SKILL_MD_MAX_BYTES, "SKILL.md");
  if (!md.ok) throw new SkillFilesError(md.error, "invalid_files");
  chmodSync(target, 0o755);
  writeSkillFileEntriesInto(target, files.entries);
  // SKILL.md is a reserved name for the files themselves, so it is written here, the same way.
  writeFileSync(join(target, "SKILL.md"), md.bytes, { mode: 0o644, flag: "wx" });
  chmodSync(join(target, "SKILL.md"), 0o644);
}

// ---------------------------------------------------------------- packs
/**
 * Skill files aren't supported in packs yet: a skill's files/ folder (in any case) and a `files` list in a
 * packed skill.json are refused, so "install refuses files that fail the rules" holds for packs too.
 */
export function packSkillFileProblem(archivePath: string, data: Buffer): string | undefined {
  if (/^skills\/[^/]+\/files(\/|$)/i.test(archivePath)) return `skill files aren't supported in packs yet: ${archivePath}`;
  if (/^skills\/[^/]+\/skill\.json$/i.test(archivePath)) {
    let packedSkill: unknown;
    try {
      packedSkill = JSON.parse(data.toString("utf-8"));
    } catch {
      packedSkill = undefined;
    }
    if (packedSkill && typeof packedSkill === "object" && "files" in packedSkill) return `skill files aren't supported in packs yet: ${archivePath} has a files list`;
  }
  return undefined;
}



// ---------------------------------------------------------------- the sandbox's mirror (the /skills mount source)
/*
 * The folder the sandbox mounts read-only at /skills. The gateway owns it (a volume in the Docker stack,
 * MINDSTONE_SKILL_FILES_DIR); nothing else writes it. It holds, for each published skill, `<id>/SKILL.md`
 * (a copy of the installed one) and the skill's files, so a `references/x.md` named in SKILL.md is at
 * /skills/<id>/references/x.md. Each skill is read again against its manifest before it is copied
 * (copySkillForSandbox); one that doesn't match is withdrawn and the reason logged, never left as a stale
 * copy. Anything else at the top (an old skill, a leftover staging folder, a link, a file) is removed;
 * removing never follows a link. Because it deletes what it doesn't recognise, it manages a folder only
 * when that is safe (checkSkillFilesMirrorRoot), checked on every pass.
 */
/** The marker file the gateway writes at the top of a mirror it manages. */
export const SKILL_FILES_MIRROR_MARKER = ".mindstone-skill-files";

export type SkillFilesMirrorRootCheck = { ok: true; root: string } | { ok: false; error: string };

/** Whether `inner` is `outer` or inside it (both real paths). */
function within(inner: string, outer: string): boolean {
  const rel = relative(outer, inner);
  return rel === "" || (!rel.startsWith("..") && !isAbsolute(rel));
}

/** The real path `path` has or would have: its nearest existing parent's real path, then the rest. */
function realOrResolvedFromParent(path: string): string {
  let existing = resolve(path);
  const rest: string[] = [];
  while (!existsSync(existing)) {
    const parent = resolve(existing, "..");
    if (parent === existing) break;
    rest.unshift(existing.slice(parent.length).replace(/^[/\\]+/, ""));
    existing = parent;
  }
  return join(realOrResolved(existing), ...rest);
}

/** The real path of `path` when it exists, else its resolved path. */
function realOrResolved(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}

/**
 * Whether the gateway may manage `dir` as the mirror. With `create`, a missing folder is made and an empty
 * one gets the marker (the gateway at start); without it nothing is written (doctor).
 */
export function checkSkillFilesMirrorRoot(dir: string | undefined, guard: { dataDir: string; skillsDir: string; create?: boolean }): SkillFilesMirrorRootCheck {
  if (!dir) return { ok: false, error: "MINDSTONE_SKILL_FILES_DIR is not set" };
  if (!isAbsolute(dir)) return { ok: false, error: "MINDSTONE_SKILL_FILES_DIR must be an absolute path" };
  const dataDir = realOrResolved(guard.dataDir);
  const skillsDir = realOrResolved(guard.skillsDir);
  const placement = (root: string): string | undefined => {
    for (const [label, protectedDir] of [["data directory", dataDir], ["skills directory", skillsDir]] as const) {
      if (within(root, protectedDir)) return `the skill-files folder is the ${label} or inside it`;
      if (within(protectedDir, root)) return `the skill-files folder holds the ${label}`;
    }
    return undefined;
  };
  // Where it would be, checked before anything is made: a missing folder is placed by its nearest
  // existing parent's real path.
  const before = placement(realOrResolvedFromParent(dir));
  if (before) return { ok: false, error: before };
  if (!existsSync(dir)) {
    if (!guard.create) return { ok: false, error: "the skill-files folder doesn't exist yet (the gateway makes it when it starts)" };
    mkdirSync(dir, { recursive: true });
  }
  let root: string;
  try {
    root = realpathSync(dir);
  } catch (error) {
    return { ok: false, error: `the skill-files folder can't be resolved (${(error as NodeJS.ErrnoException).code ?? "error"})` };
  }
  if (!lstatSync(root).isDirectory()) return { ok: false, error: "the skill-files folder is not a folder" };
  const after = placement(root);
  if (after) return { ok: false, error: after };
  const entries = readdirSync(root);
  if (entries.length === 0) {
    if (guard.create) writeFileSync(join(root, SKILL_FILES_MIRROR_MARKER), "This folder is the MindStone gateway's: it mirrors installed skills' files for the sandbox, and anything else in it is removed.\n", { mode: 0o644 });
    return { ok: true, root };
  }
  const marker = join(root, SKILL_FILES_MIRROR_MARKER);
  let markerStat;
  try {
    markerStat = lstatSync(marker);
  } catch {
    markerStat = undefined;
  }
  if (!markerStat?.isFile()) return { ok: false, error: `the skill-files folder isn't empty and has no ${SKILL_FILES_MIRROR_MARKER} marker, so the gateway won't manage it (it removes what it doesn't recognise)` };
  return { ok: true, root };
}

/** A real folder (never a link to one) at `path`. */
function isRealDir(path: string): boolean {
  try {
    return lstatSync(path).isDirectory();
  } catch {
    return false;
  }
}

export type SkillFilesMirrorResult = {
  /** The published skills, by id, with their fingerprints (skillFilesFingerprint). */
  published: Map<string, string>;
  /** Ids written this run. */
  written: string[];
  /** Top-level entries removed this run. */
  removed: string[];
  /** Skills withdrawn because their files didn't match their manifest, with the reason. */
  refused: Array<{ id: string; error: string }>;
};

/** One skill to publish: its installed folder, its manifest and its fingerprint (skillFilesFingerprint). */
export type SkillToPublish = { dir: string; manifest: SkillFileManifestEntry[]; fingerprint: string };

/** Copy one skill into the mirror: verified, staged beside, then swapped in. Throws with the reason on a mismatch. */
function publishOne(root: string, id: string, skill: SkillToPublish): void {
  const staging = mkdtempSync(join(root, `.staging-${id}-`));
  try {
    // Verified against the manifest, then written (copySkillForSandbox, above).
    copySkillForSandbox(skill.dir, skill.manifest, staging);
    const target = join(root, id);
    let old: string | undefined;
    if (existsSync(target) || isLink(target)) {
      old = join(root, `.old-${id}-${randomBytes(6).toString("hex")}`);
      renameSync(target, old);
    }
    renameSync(staging, target);
    if (old) rmSync(old, { recursive: true, force: true });
  } catch (error) {
    rmSync(staging, { recursive: true, force: true });
    throw error;
  }
}

function isLink(path: string): boolean {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

/**
 * One pass over the mirror. `published` is what the last pass published (id -> fingerprint); a skill whose
 * fingerprint and folder are unchanged is left alone, unless `full` (at gateway start), which reads and
 * copies every published skill again. Never throws for one skill: a skill that fails is withdrawn and
 * logged. Throws, deleting nothing, when the folder isn't safe to manage now (checkSkillFilesMirrorRoot,
 * checked on every pass: the skills directory comes from the config, which can change).
 */
export function syncSkillFilesMirror(input: {
  mirrorDir: string;
  skillsDir: string;
  dataDir: string;
  /** The skills to publish now (files-mirror.ts works it out from the skills directory). */
  wanted: Map<string, SkillToPublish>;
  published: Map<string, string>;
  full?: boolean;
  log?: (line: string) => void;
}): SkillFilesMirrorResult {
  const log = input.log ?? (() => undefined);
  const rootCheck = checkSkillFilesMirrorRoot(input.mirrorDir, { dataDir: input.dataDir, skillsDir: input.skillsDir });
  if (!rootCheck.ok) throw new Error(`the skill-files folder is not managed: ${rootCheck.error}`);
  const root = rootCheck.root;
  const wanted = input.wanted;
  const published = new Map<string, string>();
  const written: string[] = [];
  const removed: string[] = [];
  const refused: Array<{ id: string; error: string }> = [];
  // Removed first: anything at the top that isn't a real folder named by a skill to publish, the marker kept.
  for (const name of readdirSync(root)) {
    if (name === SKILL_FILES_MIRROR_MARKER) continue;
    if (wanted.has(name) && !validateSkillId(name) && isRealDir(join(root, name))) continue;
    rmSync(join(root, name), { recursive: true, force: true });
    removed.push(name);
  }
  for (const [id, skill] of wanted) {
    // The id names a folder at the top of the mirror: only a skill id, whatever the caller passed.
    const idError = validateSkillId(id);
    if (idError) {
      refused.push({ id, error: idError });
      log(`[mindstone] skill files: a skill is not published to the sandbox: ${idError}`);
      continue;
    }
    const unchanged = !input.full && input.published.get(id) === skill.fingerprint && isRealDir(join(root, id));
    if (unchanged) {
      published.set(id, skill.fingerprint);
      continue;
    }
    try {
      publishOne(root, id, skill);
      published.set(id, skill.fingerprint);
      written.push(id);
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      // Never a stale copy beside a new SKILL.md: the old one goes too.
      rmSync(join(root, id), { recursive: true, force: true });
      refused.push({ id, error: reason });
      log(`[mindstone] skill files: "${id}" is not published to the sandbox: ${reason}`);
    }
  }
  if (written.length || removed.length) log(`[mindstone] skill files: ${published.size} skill(s) published to the sandbox${written.length ? `; written: ${written.join(", ")}` : ""}${removed.length ? `; removed: ${removed.length}` : ""}`);
  return { published, written, removed, refused };
}

// ---------------------------------------------------------------- a skill's source folder (the CLI's --from-dir)
/**
 * A skill's source folder, as `mindstone skill build --from-dir` reads it (#403). Two layouts:
 *
 * - MindStone's: `SKILL.md`, an optional `skill.json` (label, description, goal, whenToUse, outputs,
 *   safetyNotes, version) and an optional `files/` folder. Nothing else at the top.
 * - Claude-style (no `files/` folder): `SKILL.md` with a YAML header (`name`, `description`), and
 *   everything else beside it (references/, scripts/, assets/, LICENSE.txt) is the skill's files, at the
 *   same paths. So `references/x.md` next to SKILL.md is `/skills/<id>/references/x.md` in the sandbox.
 *
 * Either way the files are read by readSkillFilesDir, the one guard (no links, no hidden names, the limits),
 * and SKILL.md and skill.json through the same no-follow reader. The folder itself may be a link (it is
 * resolved once); below it, what readSkillFilesDir says holds.
 */
export type SkillSourceMeta = {
  id?: string;
  label?: string;
  description?: string;
  goal?: string;
  whenToUse?: string[];
  outputs?: string[];
  safetyNotes?: string[];
  version?: string;
};

export type SkillSourceDir =
  | {
      ok: true;
      layout: "mindstone" | "claude";
      skillMarkdown: string;
      meta: SkillSourceMeta;
      files: SkillFileEntry[];
      manifest: SkillFileManifestEntry[];
      totalBytes: number;
    }
  | { ok: false; error: string; path?: string };

/** The most bytes of a source skill.json read. */
const SOURCE_SKILL_JSON_MAX_BYTES = 256 * 1024;

/** A YAML block or quoted scalar, read the simple way: enough for a Claude-style SKILL.md header. */
function unquote(value: string): string {
  const text = value.trim();
  // Quoted: up to its closing quote (anything after it, such as a comment, is not part of the value).
  const double = /^"((?:[^"\\]|\\.)*)"/.exec(text);
  if (double) {
    try {
      return JSON.parse(`"${double[1]}"`) as string;
    } catch {
      return double[1]!;
    }
  }
  const single = /^'((?:[^']|'')*)'/.exec(text);
  if (single) return single[1]!.replace(/''/g, "'");
  // A plain scalar: a trailing " # comment" is not part of it.
  return text.replace(/\s+#.*$/, "");
}

/**
 * The top-level scalar keys of a SKILL.md YAML header (`---` ... `---` at the very start): plain, quoted
 * or block (`|`, `>`) values. Nested maps and lists are skipped. No header is an empty record.
 */
export function parseSkillMarkdownFrontMatter(markdown: string): Record<string, string> {
  const lines = markdown.replace(/^﻿/, "").split(/\r?\n/);
  if (lines[0]?.trim() !== "---") return {};
  const end = lines.findIndex((line, index) => index > 0 && (line.trim() === "---" || line.trim() === "..."));
  if (end === -1) return {};
  const fields: Record<string, string> = {};
  for (let i = 1; i < end; i += 1) {
    const match = /^([A-Za-z0-9_-]+):(?:\s+(.*))?$/.exec(lines[i]!);
    if (!match) continue;
    const key = match[1]!;
    const raw = (match[2] ?? "").trim();
    const block = /^([|>])[-+]?\d*$/.exec(raw);
    if (block || raw === "") {
      const body: string[] = [];
      while (i + 1 < end && (/^\s+\S/.test(lines[i + 1]!) || lines[i + 1]!.trim() === "")) {
        i += 1;
        body.push(lines[i]!.trim());
      }
      // A key with no value and an indented map or list under it is not a scalar.
      if (!block && body.some((line) => /^-\s|^[A-Za-z0-9_-]+:/.test(line))) continue;
      fields[key] = block?.[1] === "|" ? body.join("\n").trim() : body.join(" ").replace(/\s+/g, " ").trim();
      continue;
    }
    fields[key] = unquote(raw);
  }
  return fields;
}

function stringField(record: Record<string, unknown>, key: string): string | undefined {
  const value = record[key];
  return typeof value === "string" && value.trim() ? value : undefined;
}

function stringListField(record: Record<string, unknown>, key: string): string[] | undefined {
  const value = record[key];
  return Array.isArray(value) ? value.filter((entry): entry is string => typeof entry === "string" && entry.trim().length > 0) : undefined;
}

/** The first `# Heading` of a markdown body (after any YAML header). */
function firstHeading(markdown: string): string | undefined {
  const match = /^#\s+(.+?)\s*#*\s*$/m.exec(markdown.replace(/^---\r?\n[\s\S]*?\r?\n(?:---|\.\.\.)\s*(?:\r?\n|$)/, ""));
  return match?.[1]?.trim() || undefined;
}

/**
 * The admin API's checks on a skill's text, for a skill read from a folder: the same parser the admin API
 * and chat proposals use (parseSkillProposal: one-line label and description, bounded lists, and no control,
 * hidden or direction characters in any field), with SKILL.md as the instructions up to this module's
 * SKILL.md limit. Names the first field that fails.
 */
export function skillSourceTextProblem(meta: SkillSourceMeta, skillMarkdown: string): string | undefined {
  if (meta.version !== undefined && !/^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$/.test(meta.version)) return "version isn't allowed: at most 64 characters of letters, digits and . + -";
  const fields = {
    id: meta.id ?? "",
    label: meta.label ?? "",
    description: meta.description ?? "",
    ...(meta.goal !== undefined ? { goal: meta.goal } : {}),
    ...(meta.whenToUse ? { whenToUse: meta.whenToUse } : {}),
    ...(meta.outputs ? { outputs: meta.outputs } : {}),
    ...(meta.safetyNotes ? { safetyNotes: meta.safetyNotes } : {}),
    instructions: skillMarkdown,
  };
  const limits = { instructionsMax: SKILL_FILES_LIMITS.maxSkillMarkdownChars };
  if (parseSkillProposal(fields, limits)) return undefined;
  // Which one: each field alone over harmless others.
  const harmless = { id: "x", label: "x", description: "x" };
  for (const [key, value] of Object.entries(fields)) {
    if (key === "id") continue;
    if (!parseSkillProposal({ ...harmless, [key]: value }, limits)) {
      const name = key === "instructions" ? "SKILL.md" : key;
      return `${name} isn't allowed: label and description are one line; label, description and goal at most 2000 characters; at most 12 items in a list; SKILL.md at most ${SKILL_FILES_LIMITS.maxSkillMarkdownChars} characters; no field may hold control, hidden or direction characters (soft hyphens, zero-width spaces, direction marks)`;
    }
  }
  return `the skill id ${JSON.stringify(String(meta.id ?? "").slice(0, 64))} isn't allowed: lowercase letters, digits and hyphens (give one with --id, skill.json's id or the SKILL.md header's name)`;
}

/** Read a skill's source folder (see the module comment). `hooks` is for the smoke only. */
export function readSkillSourceDir(folder: string, options: { overrides?: SkillSourceMeta; hooks?: SkillFilesReadHooks } = {}): SkillSourceDir {
  let root: string;
  try {
    root = realpathSync(folder);
    if (!lstatSync(root).isDirectory()) return { ok: false, error: `${folder} is not a folder` };
  } catch (error) {
    return { ok: false, error: `${folder} can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})` };
  }
  // Without fd-relative names (macOS), the source folder and every folder above it must be ones no other
  // user can change: SKILL.md and skill.json are read by path from it.
  if (!fdRelativeRoot()) {
    if (writableByAnother(lstatSync(root))) return { ok: false, error: writableByAnotherProblem("the skill folder") };
    if (ancestorWritableByAnother(root)) return { ok: false, error: writableByAnotherProblem("a folder above the skill folder") };
  }
  const top = readdirSync(root);
  if (!top.includes("SKILL.md")) return { ok: false, error: "the folder has no SKILL.md (named exactly that)" };
  const layout: "mindstone" | "claude" = top.includes(SKILL_FILES_DIRNAME) ? "mindstone" : "claude";
  if (layout === "mindstone") {
    const stray = top.filter((name) => name !== "SKILL.md" && name !== "skill.json" && name !== SKILL_FILES_DIRNAME);
    if (stray.length > 0) {
      return {
        ok: false,
        error: `${JSON.stringify(stray[0])} is beside SKILL.md, but this folder has a files/ folder: put ${JSON.stringify(stray[0])} under files/ (a folder without files/ is read as a Claude-style skill, everything beside SKILL.md being its files)`,
        path: stray[0],
      };
    }
  }

  const md = readRegularFileNoFollow(join(root, "SKILL.md"), SKILL_FILES_LIMITS.maxSkillMarkdownChars * 4, "SKILL.md");
  if (!md.ok) return { ok: false, error: md.error };
  let skillMarkdown: string;
  try {
    skillMarkdown = new TextDecoder("utf-8", { fatal: true }).decode(md.bytes);
  } catch {
    return { ok: false, error: "SKILL.md is not valid UTF-8" };
  }
  if (skillMarkdown.length > SKILL_FILES_LIMITS.maxSkillMarkdownChars) return { ok: false, error: `SKILL.md is longer than ${SKILL_FILES_LIMITS.maxSkillMarkdownChars} characters` };
  if (!skillMarkdown.trim()) return { ok: false, error: "SKILL.md is empty" };

  let record: Record<string, unknown> = {};
  let expect: SkillFileManifestEntry[] | undefined;
  if (top.includes("skill.json")) {
    const json = readRegularFileNoFollow(join(root, "skill.json"), SOURCE_SKILL_JSON_MAX_BYTES, "skill.json");
    if (!json.ok) return { ok: false, error: json.error };
    try {
      const parsed: unknown = JSON.parse(json.bytes.toString("utf-8"));
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { ok: false, error: "skill.json must be an object" };
      record = parsed as Record<string, unknown>;
    } catch {
      return { ok: false, error: "skill.json is not valid JSON" };
    }
    // A files list the author wrote must match the files exactly, or the build is refused.
    if (record.files !== undefined) {
      const listed = parseSkillFilesManifest(record.files);
      if (!listed.ok) return { ok: false, error: listed.error };
      expect = listed.manifest;
    }
  }

  const files = layout === "mindstone"
    ? readSkillFilesDir(join(root, SKILL_FILES_DIRNAME), { expect, hooks: options.hooks })
    : readSkillFilesDir(root, { expect, skipTopLevel: ["SKILL.md", "skill.json"], hooks: options.hooks });
  if (!files.ok) return { ok: false, error: files.error, ...(files.path !== undefined ? { path: files.path } : {}) };

  const header = parseSkillMarkdownFrontMatter(skillMarkdown);
  const description = stringField(record, "description") ?? header.description;
  const id = stringField(record, "id") ?? header.name;
  // The CLI's flags win over skill.json, which wins over the header.
  const given = options.overrides ?? {};
  const meta: SkillSourceMeta = {
    id: given.id ?? id,
    label: given.label ?? stringField(record, "label") ?? firstHeading(skillMarkdown) ?? id,
    description: given.description ?? (description ? description.replace(/\s+/g, " ").trim() : undefined),
    goal: given.goal ?? stringField(record, "goal"),
    whenToUse: given.whenToUse ?? stringListField(record, "whenToUse"),
    outputs: given.outputs ?? stringListField(record, "outputs"),
    safetyNotes: given.safetyNotes ?? stringListField(record, "safetyNotes"),
    version: given.version ?? stringField(record, "version") ?? header.version,
  };
  const textProblem = skillSourceTextProblem(meta, skillMarkdown);
  if (textProblem) return { ok: false, error: textProblem };
  return { ok: true, layout, skillMarkdown, meta, files: files.entries, manifest: files.manifest, totalBytes: files.totalBytes };
}
