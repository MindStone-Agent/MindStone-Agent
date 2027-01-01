// MindStone sandbox exec server (#218). Runs inside the sandbox container, which is the isolation
// boundary: no secrets, no network but the gateway's, a read-only root, non-root, no capabilities.
// The gateway's Pi tools (bash, read, write, edit) call it instead of touching the gateway's own disk.
//
// Every request but GET /health needs `Authorization: Bearer <token>`, the token read from
// SANDBOX_TOKEN_FILE on each request. The token keeps other containers out; it is not the boundary.
//
//   POST /v1/exec   {command, cwd, timeoutSeconds?}  -> application/x-ndjson: {"o": base64}... then {"exit": n} | {"timeout": s} | {"error": msg}
//   POST /v1/read   {path}                           -> the file's bytes, or 404/400 {error}
//   POST /v1/access {path, write?}                   -> 204, or 404/403 {error}
//   POST /v1/write  {path, content}                  -> 204 (parent folders created)
//   POST /v1/mkdir  {path}                           -> 204
//   POST /v1/project {}                              -> {project, mounted, gitReadOnly, uid, gid, problem?, hookManagers?}
//
// A client that goes away (the turn was stopped) kills the command's whole process group.
//
// Project mode (#613): with SANDBOX_PROJECT_DIR set (deploy/docker/compose.project.yml sets it), the
// Admin-approved folder is mounted there read-write, its .git read-only over it, and /scratch is a tmpfs
// for everything of ours (HOME, installs, output logs), so nothing of ours lands in the developer's repo.
// A write, a mkdir, an access check for writing and a command's working folder are confined: the path's
// realpath (of its deepest existing part) must be in the project, /scratch or /tmp, and not inside a .git
// (any spelling, at any depth in the project). Refused with 403 and code EOUTSIDE. If the project or its
// read-only .git isn't mounted as expected, those calls answer 503 with code ENOPROJECT; so do they while the
// repository has a submodule, another git repository inside it, or a git setting that runs or reads something in the
// folder, and commands already running are stopped when one of those appears. Without a project,
// /workspace/project is reserved: those calls answer ENOPROJECT for it, so a gateway that expects a project
// the sandbox doesn't have fails closed. Reads are not confined. The boundary for commands is the mount
// layout (read-only root, the project the only host-visible writable path, .git read-only); this check makes
// the file tools refuse clearly. A command can race a tool call, but gains nothing bash couldn't already do.
//
// Per-agent mode (#396): SANDBOX_TOKEN_SHA256 set, as the engine guard sets it for one agent's own sandbox. The token is
// checked by its hash and the token file is never read; commands reach the egress proxy as this sandbox
// (MINDSTONE_SANDBOX_ID) with its credential, and NO_PROXY no longer names the gateway; each command's shell raises its
// own OOM score to 1000 before it runs the command, so the kernel kills the command, not the server. With a project
// folder, SANDBOX_PROJECT_EXPECT is the folder's identity as the host approved it (<engine class>:<device>:<inode>): on
// a native Linux engine every request but GET /health and /v1/project is refused ENOPROJECT while the mounted folder's
// device and inode differ (reads too, whatever path they name). On a VM-backed engine the numbers differ by design, and
// the host's own check (#618) is the one that runs.
import { spawn } from "node:child_process";
import { sealedGit } from "./git-sealed.mjs";
import { createHash, timingSafeEqual } from "node:crypto";
import { constants, createWriteStream, existsSync, readFileSync } from "node:fs";
import { access, lstat, mkdir, open, readdir, readFile, readlink, realpath, stat, unlink, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { StringDecoder } from "node:string_decoder";
import { constants as osConstants } from "node:os";
import { basename, dirname, isAbsolute, join, normalize, posix } from "node:path";
import { parseStat, reapingMode, reapLeftovers } from "./reap.mjs";

const PORT = Number(process.env.SANDBOX_PORT ?? 8080);
const TOKEN_FILE = process.env.SANDBOX_TOKEN_FILE ?? "/run/mindstone-sandbox/token";
// Per-agent mode (#396): only the engine guard's template sets these; a command can't change the server's environment.
const TOKEN_SHA256 = process.env.SANDBOX_TOKEN_SHA256 ?? "";
const PER_AGENT = TOKEN_SHA256 !== "";
const SANDBOX_ID = process.env.MINDSTONE_SANDBOX_ID ?? "";
const EGRESS_CREDENTIAL = process.env.MINDSTONE_SANDBOX_EGRESS_CREDENTIAL ?? "";
const PROJECT_EXPECT = process.env.SANDBOX_PROJECT_EXPECT ?? "";
const WORKSPACE = process.env.SANDBOX_WORKSPACE ?? "/workspace";
// Project mode (#613). Only compose and the image set the server's environment; a command can't change it.
// The defaults are the container's paths; a test runs the server against folders of its own.
const PROJECT_DIR = process.env.SANDBOX_PROJECT_DIR ? normalize(process.env.SANDBOX_PROJECT_DIR) : "";
const SCRATCH_DIR = normalize(process.env.SANDBOX_SCRATCH_DIR || "/scratch");
const TMP_DIR = normalize(process.env.SANDBOX_TMP_DIR || "/tmp");
const MOUNTINFO = process.env.SANDBOX_MOUNTINFO || "/proc/self/mountinfo";
// Where a project would be when there is none: reserved, so a gateway that expects one fails closed.
const RESERVED_PROJECT = join(WORKSPACE, "project");
// Everything of ours that a command or the server writes: /scratch in project mode, /workspace otherwise.
const HOME_DIR = PROJECT_DIR ? SCRATCH_DIR : WORKSPACE;
const DEFAULT_TIMEOUT_S = Number(process.env.SANDBOX_DEFAULT_TIMEOUT_SECONDS ?? 300);
const MAX_TIMEOUT_S = Number(process.env.SANDBOX_MAX_TIMEOUT_SECONDS ?? 1800);
const MAX_BODY_BYTES = 32 * 1024 * 1024;
const MAX_READ_BYTES = 50 * 1024 * 1024;
// What one command sends back: Pi's bash tool keeps at most 50 KB / 2000 lines in memory and writes
// anything more to a temp file on the gateway's disk. The sandbox keeps under both, so nothing it
// produces lands on the gateway: the head streams live, the tail comes at the end, and the full
// output is written to a log file in the workspace, named in the note between them.
const HEAD_BYTES = 20 * 1024;
const HEAD_LINES = 800;
const TAIL_BYTES = 20 * 1024;
const TAIL_LINES = 800;
const HEARTBEAT_MS = 15_000;
const KEEP_OUTPUT_LOGS = 50;
const EXIT_GRACE_MS = 200;
// A clean environment: nothing from the server's own (the token file path, the port) reaches a command.
// With the egress proxy (#220, MINDSTONE_SANDBOX_EGRESS_PROXY from the stack), commands are told to use
// it: curl, git, pip and npm read these. It is the only way out (the sandbox's network is internal),
// and it lets through only the names on sandbox.egress.allow.
const EGRESS_PROXY = /^http:\/\/[a-z0-9.-]+:\d{1,5}$/.test(process.env.MINDSTONE_SANDBOX_EGRESS_PROXY ?? "") ? process.env.MINDSTONE_SANDBOX_EGRESS_PROXY : undefined;
// Per-agent mode: the proxy is told which sandbox is asking, and checks the credential against the network the
// connection arrives on (#396, S3). Nothing in a sandbox needs the gateway, whose port is closed to sandboxes.
const PROXY_URL = EGRESS_PROXY && PER_AGENT ? EGRESS_PROXY.replace("http://", `http://${SANDBOX_ID}:${EGRESS_CREDENTIAL}@`) : EGRESS_PROXY;
const NO_PROXY = PER_AGENT ? "localhost,127.0.0.1" : "gateway,localhost,127.0.0.1";
// Installs (#309) go under the workspace: pip's user site (~/.local; pip falls back to it, as the
// system site is read-only, and Debian's "externally managed" refusal is lifted for that reason) and
// npm's global prefix. Their bin folders come first on PATH so an installed program runs by name.
// In project mode they go under /scratch instead, never into the developer's repo (#613), and git takes no
// optional locks, so `git status` works against the read-only .git.
const COMMAND_ENV = {
  PATH: `${HOME_DIR}/.local/bin:${HOME_DIR}/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`,
  HOME: HOME_DIR,
  PIP_BREAK_SYSTEM_PACKAGES: "1",
  NPM_CONFIG_PREFIX: `${HOME_DIR}/.npm-global`,
  LANG: "C.UTF-8",
  TERM: "dumb",
  TMPDIR: PROJECT_DIR ? TMP_DIR : "/tmp",
  ...(PROJECT_DIR ? { GIT_OPTIONAL_LOCKS: "0" } : {}),
  ...(PROXY_URL ? {
    HTTP_PROXY: PROXY_URL, HTTPS_PROXY: PROXY_URL, http_proxy: PROXY_URL, https_proxy: PROXY_URL,
    NO_PROXY, no_proxy: NO_PROXY,
  } : {}),
};

const sha = (value) => createHash("sha256").update(value).digest();

async function authorized(req) {
  // Per-agent mode: the token's hash, from the server's environment. The shared token file is never read.
  if (PER_AGENT) {
    const header = String(req.headers.authorization ?? "");
    const given = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
    if (given.length < 32) return false;
    return timingSafeEqual(sha(given), Buffer.from(TOKEN_SHA256, "hex"));
  }
  let token;
  try {
    token = (await readFile(TOKEN_FILE, "utf8")).trim();
  } catch {
    return false;
  }
  if (token.length < 32) return false;
  const header = String(req.headers.authorization ?? "");
  const given = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
  return timingSafeEqual(sha(given), sha(token));
}

function json(res, status, body) {
  if (res.headersSent) return;
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
}

function readBody(req) {
  return new Promise((resolveBody, rejectBody) => {
    const chunks = [];
    let size = 0;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        rejectBody(Object.assign(new Error("request too large"), { status: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      try {
        resolveBody(JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"));
      } catch {
        rejectBody(Object.assign(new Error("body is not JSON"), { status: 400 }));
      }
    });
    req.on("error", rejectBody);
  });
}

function absolutePath(value, label = "path") {
  if (typeof value !== "string" || value.length === 0 || value.length > 4096 || value.includes("\0")) {
    throw Object.assign(new Error(`${label} must be a non-empty string`), { status: 400 });
  }
  if (!isAbsolute(value)) throw Object.assign(new Error(`${label} must be absolute`), { status: 400 });
  return normalize(value);
}

function fsError(error) {
  const code = error?.code;
  const status = code === "ENOENT" || code === "ENOTDIR" ? 404 : code === "EACCES" || code === "EPERM" || code === "EROFS" ? 403 : code === "EISDIR" ? 400 : 500;
  return { status, message: `${code ?? "error"}: ${error?.message ?? String(error)}` };
}

// ---------------------------------------------------------------------------------------------------------
// Project mode (#613): the mount check and the confinement.

const refusal = (status, code, error) => Object.assign(new Error(error), { status, code });

// Code points HFS+ ignores in a name, which git also strips before its own .git check (core.protectHFS).
const IGNORABLE = /[\u200c-\u200f\u202a-\u202e\u206a-\u206f\ufeff]/g;
/**
 * Whether a path segment names .git on any host the folder may live on: compared case-insensitively
 * (APFS and NTFS default), with HFS+'s ignorable code points removed, compatibility forms folded (NFKC),
 * NTFS's trailing dots and spaces and an alternate stream (":...") dropped, and NTFS's short name (GIT~1).
 */
function isDotGitName(segment) {
  let name = String(segment).replace(IGNORABLE, "").normalize("NFKC");
  const colon = name.indexOf(":");
  if (colon >= 0) name = name.slice(0, colon);
  name = name.replace(/[. ]+$/, "").toUpperCase().toLowerCase();
  return name === ".git" || /^git~[0-9]+$/.test(name);
}

/** The eight ASCII spellings of .git: on a case-insensitive folder, each reaches the same directory. */
const GIT_SPELLINGS = [".git", ".giT", ".gIt", ".gIT", ".Git", ".GiT", ".GIt", ".GIT"];

const unescapeMount = (value) => value.replace(/\\([0-7]{3})/g, (_, octal) => String.fromCharCode(parseInt(octal, 8)));

/** Mount points and their per-mount options, the topmost mount at each point winning. */
async function readMounts() {
  const text = await readFile(MOUNTINFO, "utf8");
  const mounts = new Map();
  for (const line of text.split("\n")) {
    const fields = line.split(" ");
    if (fields.length < 6) continue;
    mounts.set(unescapeMount(fields[4]), fields[5].split(","));
  }
  return mounts;
}

/**
 * The project's state, read on every call that writes: whether the folder is mounted, whether its .git is
 * a read-only mount (found at any spelling that is the same directory, on a case-insensitive folder), and whether every
 * spelling of .git that reaches the same directory is unwritable (a case-insensitive folder). `roots` are the realpaths
 * writes may land under.
 */
async function projectState() {
  if (!PROJECT_DIR) return { project: null, mounted: false, gitReadOnly: false, problem: undefined, roots: [] };
  const state = { project: PROJECT_DIR, mounted: false, gitReadOnly: false, problem: undefined, roots: [] };
  let mounts;
  try {
    mounts = await readMounts();
  } catch (error) {
    state.problem = `the mount table can't be read (${error?.code ?? "error"})`;
    return state;
  }
  state.mounted = mounts.has(PROJECT_DIR);
  const gitPath = join(PROJECT_DIR, ".git");
  // The mount table's entries at any spelling of .git. On a case-insensitive folder the read-only binds of every spelling
  // sit on one mount point, which the mount table names by whichever spelling was looked up last (.GIT after `ls .GIT`).
  // Each entry, at any spelling, must be read-only.
  const gitMounts = GIT_SPELLINGS.map((spelling) => join(PROJECT_DIR, spelling)).filter((path) => mounts.has(path));
  const writableMount = gitMounts.find((path) => !mounts.get(path).includes("ro"));
  state.gitReadOnly = gitMounts.length > 0 && !writableMount;
  if (!state.mounted) { state.problem = `${PROJECT_DIR} is not a mount point`; return state; }
  if (writableMount) { state.problem = `${writableMount} is mounted read-write`; return state; }
  if (gitMounts.length === 0) { state.problem = `${gitPath} is not mounted on its own`; return state; }
  let gitInfo;
  try {
    gitInfo = await stat(gitPath);
  } catch (error) {
    state.problem = `${gitPath} can't be read (${error?.code ?? "error"})`;
    return state;
  }
  if (!gitInfo.isDirectory()) { state.problem = `${gitPath} is not a folder`; return state; }
  // An entry is .git's mount when it is at .git, or at another spelling that is the same folder as .git (same device and
  // inode), as every spelling is on a case-insensitive folder. On a case-sensitive folder another spelling is another name.
  // A case-insensitive folder lists .git under one name only, so a spelling the folder's listing names as an entry of its
  // own (a link or a mount point on a case-sensitive folder, even one that leads to .git) isn't taken as .git's mount.
  let gitMounted = false;
  let listed;
  for (const mountPath of gitMounts) {
    if (mountPath === gitPath) {
      gitMounted = true;
      break;
    }
    if (listed === undefined) {
      try {
        listed = new Set(await readdir(PROJECT_DIR));
      } catch (error) {
        state.gitReadOnly = false;
        state.problem = `${PROJECT_DIR} can't be listed (${error?.code ?? "error"})`;
        return state;
      }
    }
    if (listed.has(basename(mountPath))) continue;
    let seen;
    try {
      seen = await stat(mountPath);
    } catch (error) {
      // A spelling that isn't there names nothing; anything else (no permission, a loop) fails closed.
      if (error?.code !== "ENOENT" && error?.code !== "ENOTDIR") {
        state.gitReadOnly = false;
        state.problem = `${mountPath} can't be checked (${error?.code ?? "error"})`;
        return state;
      }
      continue;
    }
    if (seen.dev === gitInfo.dev && seen.ino === gitInfo.ino) {
      gitMounted = true;
      break;
    }
  }
  if (!gitMounted) { state.gitReadOnly = false; state.problem = `${gitPath} is not mounted on its own`; return state; }
  for (const spelling of GIT_SPELLINGS) {
    const path = join(PROJECT_DIR, spelling);
    let info;
    try {
      info = await stat(path);
    } catch (error) {
      // Only a name that isn't there is skipped; anything else (no permission, a loop, an I/O error) fails closed.
      if (error?.code === "ENOENT" || error?.code === "ENOTDIR") continue;
      state.problem = `${path} can't be checked (${error?.code ?? "error"})`;
      return state;
    }
    // Another folder of that name (a case-sensitive folder) isn't .git; the same folder must be unwritable.
    if (info.dev !== gitInfo.dev || info.ino !== gitInfo.ino) continue;
    try {
      await access(path, constants.W_OK);
    } catch {
      continue;
    }
    state.gitReadOnly = false;
    state.problem = `${path} reaches .git and can be written (a case-insensitive folder without its read-only binds)`;
    return state;
  }
  const repository = await repositoryProblem();
  if (repository) {
    state.problem = repository;
    return state;
  }
  try {
    state.roots = [await realpath(PROJECT_DIR), await realpath(SCRATCH_DIR), await realpath(TMP_DIR)];
  } catch (error) {
    state.problem = `a writable folder can't be resolved (${error?.code ?? "error"})`;
  }
  return state;
}

const SUBMODULE_SECTION = /^[ \t]*\[submodule/im;

/** The contents of FILE, or undefined when it isn't there. */
async function readIfThere(file) {
  try {
    return await readFile(file, "latin1");
  } catch (error) {
    if (error?.code === "ENOENT" || error?.code === "ENOTDIR") return undefined;
    throw error;
  }
}

/**
 * Runs git read-only against the project's own .git (named explicitly, so no other repository is found), sealed
 * (git-sealed.mjs: no hooks, fsmonitor, credential helper, SSH command, template or user and system config): {ok, out}
 * or {ok: false, why}. A failure is never taken for "nothing there".
 */
function gitRead(args) {
  return sealedGit(["--git-dir", join(PROJECT_DIR, ".git"), ...args], {
    cwd: PROJECT_DIR,
    env: { PATH: process.env.PATH || "/usr/local/bin:/usr/bin:/bin", HOME: SCRATCH_DIR, GIT_OPTIONAL_LOCKS: "0", LANG: "C" },
  });
}

/** Whether the index holds a submodule (a gitlink, mode 160000), as git itself reads it (any version, split or not). */
async function indexHasGitlink() {
  const answer = await gitRead(["ls-files", "--stage", "-z"]);
  if (!answer.ok) throw new Error(`git can't read the index: ${answer.why}`);
  return answer.out.toString("latin1").split("\0").some((entry) => entry.startsWith("160000 "));
}

/**
 * Why the project counts as having a submodule, or undefined (#613): a .gitmodules with an entry, a [submodule] section
 * in .git/config, a .git/modules folder, or a submodule in the index. Read again before every write and command.
 */
async function submoduleMarker() {
  const gitmodules = await readIfThere(join(PROJECT_DIR, ".gitmodules"));
  if (gitmodules !== undefined && SUBMODULE_SECTION.test(gitmodules)) return ".gitmodules";
  const config = await readIfThere(join(PROJECT_DIR, ".git", "config"));
  if (config !== undefined && SUBMODULE_SECTION.test(config)) return "a [submodule] section in .git/config";
  try {
    await lstat(join(PROJECT_DIR, ".git", "modules"));
    return ".git/modules";
  } catch (error) {
    if (error?.code !== "ENOENT" && error?.code !== "ENOTDIR") throw error;
  }
  if (await indexHasGitlink()) return "a submodule in the index";
  return undefined;
}

// The names that make a folder one git would use as a repository of its own: HEAD together with refs, objects or
// commondir. They are compared folded (NFKC, then lower case), which folds a superset of what APFS and NTFS fold: case,
// and on APFS U+017F (long s) to s and U+212A (Kelvin) to k, so objectſ is objects. Git's own test is narrower; this
// one fails closed.
const REPOSITORY_HEAD = "head";
const REPOSITORY_PARTS = new Set(["refs", "objects", "commondir"]);

/**
 * The first other git repository below the project (#613), as {path, bare}, or undefined: a .git other than the
 * project's own (a folder, a file or a link of that name, in any spelling isDotGitName accepts; path is the .git), or a
 * folder git would use as a repository without one (bare; path is the folder), at any depth, relative to the project.
 * Links aren't followed. A folder that can't be read fails closed (thrown).
 */
async function nestedRepository() {
  let level = [PROJECT_DIR];
  while (level.length > 0) {
    const next = [];
    for (let i = 0; i < level.length; i += 32) {
      const lists = await Promise.all(level.slice(i, i + 32).map(async (dir) => {
        try {
          return [dir, await readdir(dir, { withFileTypes: true })];
        } catch (error) {
          // Gone between its parent's listing and its own: nothing there now.
          if (dir !== PROJECT_DIR && (error?.code === "ENOENT" || error?.code === "ENOTDIR")) return [dir, []];
          throw new Error(`${dir} can't be read (${error?.code ?? "error"})`);
        }
      }));
      for (const [dir, entries] of lists) {
        let head = false;
        let parts = false;
        for (const entry of entries) {
          if (dir === PROJECT_DIR && entry.name === ".git") continue;
          const path = join(dir, entry.name);
          if (isDotGitName(entry.name)) return { path: path.slice(PROJECT_DIR.length + 1), bare: false };
          const folded = entry.name.normalize("NFKC").toLowerCase();
          if (folded === REPOSITORY_HEAD) head = true;
          else if (REPOSITORY_PARTS.has(folded)) parts = true;
          if (entry.isDirectory()) next.push(path);
        }
        if (head && parts && dir !== PROJECT_DIR) return { path: dir.slice(PROJECT_DIR.length + 1), bare: true };
      }
    }
    level = next;
  }
  return undefined;
}

// Settings whose value is a command git runs (#613), hooks set in configuration (hook.<name>.command) among them.
// core.fsmonitor is one unless it is a boolean; an alias is one when it starts with "!" (and is then refused whatever it
// says). Matched on the key as git lists it (section and name in
// lower case).
const COMMAND_KEY = /^(core\.(fsmonitor|sshcommand|gitproxy|askpass|editor|pager|alternaterefscommand)|sequence\.editor|diff\.external|gpg\.program|credential\.helper|uploadpack\.packobjectshook|diff\..+\.(command|textconv)|merge\..+\.driver|filter\..+\.(clean|smudge|process)|gpg\..+\.program|credential\..+\.helper|(diff|merge)tool\..+\.(cmd|path)|pager\..+|remote\..+\.(uploadpack|receivepack)|hook\..+\.command|gpg\.ssh\.defaultkeycommand|interactive\.difffilter|trailer\..+\.(cmd|command)|alias\..+)$/;
const GIT_BOOLEAN = /^(true|false|yes|no|on|off|1|0)$/i;
// The project's path on the host (compose.project.yml sets it): a setting may name a file in the folder by that path.
const PROJECT_HOST_DIR = process.env.SANDBOX_PROJECT_HOST_DIR ? normalize(process.env.SANDBOX_PROJECT_HOST_DIR).replace(/\/+$/, "") : "";

/** A host path under the host's name for the project (compared without case), as the same path in the mount. */
function inMount(path) {
  if (!PROJECT_HOST_DIR) return path;
  const lower = path.toLowerCase();
  const host = PROJECT_HOST_DIR.toLowerCase();
  if (lower === host || lower.startsWith(`${host}/`)) return `${PROJECT_DIR}${path.slice(PROJECT_HOST_DIR.length)}`;
  return path;
}

/**
 * The readings of a host path the walk follows, the stricter verdict winning: as written (mapped when it starts with
 * the host's name for the project; the walk follows links before it folds ".."), and, when that differs, once "//",
 * "/./" and "x/.." are folded (the text compare in inMount would miss them otherwise). A path leads in when any
 * reading does.
 */
function mountReadings(path) {
  const raw = inMount(path);
  const folded = posix.normalize(path);
  const mapped = inMount(folded);
  return mapped !== folded && mapped !== raw ? [raw, mapped] : [raw];
}

const statOrNone = (path) => stat(path).catch(() => undefined);
const sameFile = (a, b) => a !== undefined && b !== undefined && a.dev === b.dev && a.ino === b.ino;

/**
 * The one rule (#613), as the installer's in_folder applies it: PATH is followed a part at a time as the kernel follows
 * it, every link followed, the last part's included, and a part that doesn't exist yet kept as written (the agent could
 * make it). It leads into the project when, at any step, a part's folder is the project by identity (so case and the
 * forms the disk folds count) and the part isn't the project's own .git. Returns the rest of the path from the project
 * (a non-empty string), or false. 40 links (a loop) count as in. A link's absolute target under the host's name for the
 * project is read in the mount. Outside the mount the files are the container's, not the host's: what the server can't
 * see there, the installer checked at approval.
 */
async function leadsIntoProject(path, links = { hops: 0 }) {
  const project = await statOrNone(PROJECT_DIR);
  if (!project) return false;
  const git = await statOrNone(join(PROJECT_DIR, ".git"));
  let out = "";
  let rest = path.split("/");
  while (rest.length > 0) {
    const part = rest.shift();
    if (part === "" || part === ".") continue;
    if (part === "..") {
      out = out.slice(0, out.lastIndexOf("/"));
      continue;
    }
    const at = `${out}/${part}`;
    if (part !== ".git" && sameFile(await statOrNone(out || "/"), project) && !sameFile(await statOrNone(at), git)) return [part, ...rest].join("/");
    const info = await lstat(at).catch(() => undefined);
    if (info?.isSymbolicLink()) {
      // 40 links in all, across every reading (a loop counts as in).
      if (++links.hops > 40) return at;
      const target = await readlink(at).catch(() => undefined);
      if (target === undefined) return false;
      if (target.startsWith("/")) {
        // An absolute target under the host's name for the project is read in the mount, each reading (mountReadings).
        for (const reading of mountReadings(target)) {
          const hit = await leadsIntoProject([reading, ...rest].join("/"), links);
          if (hit) return hit;
        }
        return false;
      }
      rest = [...target.split("/"), ...rest];
    } else {
      out = at;
    }
  }
  return false;
}

/**
 * Whether PATH, as git reads it (a relative path from BASE), leads into the project (leadsIntoProject): the rest of the
 * path from the project, or false. A path under the host's name for the project is read in the mount. "~/..." is read
 * as the project when a tail of the project's host path starts it (the home is some folder above the project's: the
 * installer refuses a project that is or holds a home), since the host's home isn't visible here.
 */
async function pointsIntoProject(path, base) {
  if (path === "~" || path.startsWith("~/")) {
    if (!PROJECT_HOST_DIR) return false;
    // "." and ".." folded as the kernel reads them; a ".." above the home can't be placed (the home isn't visible
    // here), so it counts as in.
    const rest = posix.normalize(path.slice(2) || ".").split("/").filter((part) => part && part !== ".");
    if (rest[0] === "..") return path;
    const host = PROJECT_HOST_DIR.split("/").filter(Boolean);
    for (let k = 1; k <= host.length && k <= rest.length; k++) {
      const tail = host.slice(host.length - k);
      if (!tail.every((part, i) => part.toLowerCase() === rest[i].toLowerCase())) continue;
      const hit = await leadsIntoProject([PROJECT_DIR, ...rest.slice(k)].join("/"));
      if (hit) return hit;
    }
    return false;
  }
  const links = { hops: 0 };
  for (const reading of mountReadings(isAbsolute(path) ? path : `${base}/${path}`)) {
    const hit = await leadsIntoProject(reading, links);
    if (hit) return hit;
  }
  return false;
}

/**
 * The words of a simple command as the shell splits it: a quoted run is part of its word ('/Applications/Sublime
 * Text.app/x' is one word; p"".sh is p.sh), the quotes taken out, an unclosed quote running to the end; a leading "!"
 * dropped from each.
 */
function commandWords(value) {
  const words = [];
  let word = "";
  let have = false;
  let quote = "";
  for (const c of String(value)) {
    if (quote) {
      if (c === quote) quote = "";
      else word += c;
    } else if (c === "'" || c === '"') {
      quote = c;
      have = true;
    } else if (/\s/.test(c)) {
      if (have) words.push(word);
      word = "";
      have = false;
    } else {
      word += c;
      have = true;
    }
  }
  if (have) words.push(word);
  return words.map((w) => w.replace(/^!/, "")).filter(Boolean);
}
/**
 * Whether WORD is read as a path: it starts with /, ~, ./ or ../; its first part names something at the project's top;
 * or it holds a / with no = before it (a relative path whose folder isn't made yet, which the agent could make). Not
 * one: an option such as ControlPath=~/.ssh/cm (its value is read on its own).
 */
async function pathWord(word) {
  if (/^(\/|~|\.\/|\.\.\/)/.test(word)) return true;
  const first = word.split("/")[0];
  if (await lstat(join(PROJECT_DIR, first)).then(() => true, () => false)) return true;
  return word.includes("/") && !first.includes("=");
}
// Shell syntax that makes a command more than one simple command with plain words, so its words can't be checked:
// operators and redirections, a subshell or substitution, an escape, a newline, a glob, a brace (outside a parameter),
// a leading NAME=value, a $'...' or $"..." quote, or a word the shell would build by expansion: one that holds a $
// without being a single parameter ($NAME, ${NAME}, or a special one such as $@ or ${1}), such as sh${IFS}p.sh.
// Parameters such as "$LOCAL" and $@ (git's own arguments, as in AWS CodeCommit's credential helper) and git's %f
// placeholders are plain words. The same patterns name a parameter for the syntax rule (a brace or * of one is not
// syntax) and the word rule.
const SHELL_SYNTAX = /[;&|<>()`\\\n\r*?[\]{}]/;
const PARAM_BRACED = /\$\{[A-Za-z_][A-Za-z0-9_]*\}/;
const PARAM_SPECIAL = /\$[@*#?0-9]|\$\{[@*#?0-9]\}/;
const PLAIN_PARAM = new RegExp(`^(?:${PARAM_BRACED.source}|\\$[A-Za-z_][A-Za-z0-9_]*|\\$[@*#?0-9]|\\$\\{[@*#?0-9]\\})$`);
const shellSyntax = (value) =>
  SHELL_SYNTAX.test(String(value).replace(new RegExp(PARAM_BRACED.source, "g"), "").replace(new RegExp(PARAM_SPECIAL.source, "g"), "")) ||
  /^\s*!?\s*[A-Za-z_][A-Za-z0-9_]*=/.test(value) ||
  /\$['"]/.test(value) ||
  commandWords(value).some((word) => word.includes("$") && !PLAIN_PARAM.test(word));

/**
 * Why the repository's own git configuration (.git/config, .git/config.worktree when extensions.worktreeConfig is on,
 * and what they include) makes git run, or read configuration from, something in the folder the agent can write (#613),
 * as {why, fix}, or undefined: core.hooksPath in the folder; an include or includeIf path into it (or a file it reads
 * from there); an alias that starts with "!"; a command with shell syntax beyond one simple command; a command that
 * names a file there. Read through git with the system's and the user's configuration off (the sandbox's own aren't
 * the host's), so git adds the worktree's file exactly when it would read it. Every setting read here has the local or
 * worktree scope: configuration the agent could write, so all of it is read strictly, as the installer reads those
 * scopes (the installer also reads the system's and the developer's, for what git runs on its own).
 */
async function configProblem() {
  // The repository's own files, whether or not they are there now (a link whose target isn't made yet), followed as paths.
  for (const [scope, name] of [["local", "config"], ["worktree", "config.worktree"]]) {
    const hit = await pointsIntoProject(`.git/${name}`, PROJECT_DIR);
    if (hit) return { why: `git reads its ${scope} configuration from a file in the folder (.git/${name}, which leads to ${hit} in the folder)`, fix: "move that file out of the folder" };
  }
  const answer = await gitRead(["config", "--includes", "--list", "--show-scope", "--show-origin", "-z"]);
  if (!answer.ok) return { why: `its git configuration can't be read (${answer.why})`, fix: "fix the configuration so git can read it" };
  const fields = answer.out.toString("utf8").split("\0");
  for (let i = 0; i + 2 < fields.length; i += 3) {
    const scope = fields[i];
    const origin = fields[i + 1];
    // Only files: the settings gitRead itself passes with -c come from the command line.
    if (!origin.startsWith("file:")) continue;
    const newline = fields[i + 2].indexOf("\n");
    const key = newline < 0 ? fields[i + 2] : fields[i + 2].slice(0, newline);
    const value = newline < 0 ? "" : fields[i + 2].slice(newline + 1);
    const file = origin.slice(5);
    const fromFile = normalize(isAbsolute(file) ? file : join(PROJECT_DIR, file));
    const shownFile = inside(fromFile, PROJECT_DIR) ? fromFile.slice(PROJECT_DIR.length + 1) : fromFile;
    const shown = `${key} = ${value}, ${scope} configuration, set in ${shownFile}`;
    const pointOut = `point ${key} outside the folder, or remove it from ${shownFile}`;
    const fileHit = await pointsIntoProject(isAbsolute(file) ? file : `${PROJECT_DIR}/${file}`, PROJECT_DIR);
    if (fileHit) return { why: `git reads its ${scope} configuration from a file in the folder (${fileHit === shownFile ? shownFile : `${shownFile}, which leads to ${fileHit} in the folder`})`, fix: "move that file out of the folder" };
    if (key === "core.hookspath") {
      // A hooks folder is in the project when a hook in it would be.
      if (value && (await pointsIntoProject(`${value.replace(/\/+$/, "")}/pre-commit`, PROJECT_DIR))) return { why: `git runs its hooks from the folder (${shown})`, fix: pointOut };
    } else if (key === "include.path" || /^includeif\..+\.path$/.test(key)) {
      if (value && (await pointsIntoProject(value, dirname(isAbsolute(file) ? file : `${PROJECT_DIR}/${file}`)))) return { why: `git reads configuration from the folder (${shown})`, fix: pointOut };
    } else if (COMMAND_KEY.test(key)) {
      if (key === "core.fsmonitor" && GIT_BOOLEAN.test(value.trim())) continue;
      // An alias without "!" runs git itself; one with "!" is a shell command git runs at the top of the folder. Only a
      // "!" that is the value's first character counts, as git reads it (" !x" runs git with the command "!x").
      if (key.startsWith("alias.")) {
        if (!value.startsWith("!")) continue;
        return { why: `git runs an alias through the shell at the top of the folder (${shown})`, fix: `move ${key} to your own configuration (git config --global), or remove it from ${shownFile}` };
      }
      if (shellSyntax(value)) return { why: `git runs a command through the shell whose parts can't be checked (${shown})`, fix: `write ${key} without that shell syntax, or remove it from ${shownFile}` };
      // A word that is a path (pathWord), or the value of a word NAME=value that is one, taken at the top of the folder,
      // where git runs these commands. The program (the first word without a /) is found on the host's PATH, which
      // isn't visible here: the installer checks it at approval.
      const words = commandWords(value);
      for (let w = 0; w < words.length; w++) {
        const word = words[w];
        if (w === 0 && !word.includes("/") && !word.startsWith("~")) continue;
        const candidates = word.includes("=") ? [word, word.slice(word.indexOf("=") + 1)] : [word];
        for (const candidate of candidates) {
          if ((await pathWord(candidate)) && (await pointsIntoProject(candidate, PROJECT_DIR))) return { why: `git runs a command from the folder (${shown})`, fix: pointOut };
        }
      }
    }
  }
  return undefined;
}

/**
 * A hook git runs from the folder (#613), as the one rule finds it: .git/hooks, or a hook in it, that leads into the
 * project (a link to a place there), named; or undefined. The server reads .git/hooks: a core.hooksPath on the host
 * isn't visible here (the installer reads the hooks folder git uses there at approval).
 */
async function hookLinkProblem() {
  for (const name of ["", ...GIT_HOOKS]) {
    const path = name ? `.git/hooks/${name}` : ".git/hooks";
    const hit = await pointsIntoProject(path, PROJECT_DIR);
    if (hit) return `git runs its hooks from the folder (${path} leads to ${hit} in the folder)`;
  }
  return undefined;
}

/**
 * Why the repository can't be worked in (#613), or undefined: a submodule, a git configuration that runs or reads
 * something in the folder, or another git repository inside it. Each lets the agent put code in the folder that git run
 * on the host would run. Checked before every write and command, and while commands run; any failure to check refuses.
 */
async function repositoryProblem() {
  let submodule;
  try {
    submodule = await submoduleMarker();
  } catch (error) {
    submodule = `it can't be checked for submodules: ${error?.code ?? error?.message ?? "error"}`;
  }
  if (submodule) {
    return `the project has a submodule (${submodule}), which a project folder doesn't support yet: the agent could change what a submodule points to, and git run on the host would then run its code`;
  }
  let config;
  try {
    config = await configProblem();
  } catch (error) {
    config = { why: `its git configuration can't be checked (${error?.code ?? error?.message ?? "error"})`, fix: "fix the configuration so git can read it" };
  }
  if (config) {
    return `${config.why}, which a project folder doesn't support: the agent could put code there that git run on the host would run; ${config.fix}`;
  }
  let hookLink;
  try {
    hookLink = await hookLinkProblem();
  } catch (error) {
    hookLink = `its hooks can't be checked (${error?.code ?? error?.message ?? "error"})`;
  }
  if (hookLink) {
    return `${hookLink}, which a project folder doesn't support: the agent could put code there that git run on the host would run; replace the link with a copy of what it points to, or remove it`;
  }
  let nested;
  try {
    nested = await nestedRepository();
  } catch (error) {
    return `the project can't be checked for other git repositories inside it (${error?.message ?? "error"})`;
  }
  if (nested?.bare) {
    return `the project holds another git repository (${nested.path}, a folder git would use as one: it holds HEAD with refs, objects or commondir), which a project folder doesn't support yet: git run on the host in that folder could run code the agent put in it; remove that folder, or move it out of the project`;
  }
  if (nested) {
    return `the project holds another git repository (${nested.path}), which a project folder doesn't support yet: git run on the host in the folder could run code the agent put in it; remove that .git, or move that repository out of the folder`;
  }
  return undefined;
}

// Hooks (#613). A hook that is itself in the folder (.git/hooks, or a hook in it, leading there) is refused
// (hookLinkProblem). Any other hook that runs files the agent can edit is named, never refused, so the developer reads the
// agent's changes before running that git command. Hook managers run the commands listed in a file in the folder
// (pre-commit's .pre-commit-config.yaml, lefthook.yml, husky's, lint-staged's, npm's pre-commit package and yorkie from
// package.json, CaptainHook's captainhook.json, hk's hk.pkl); other hooks are named by what they run (hookRuns). The
// installer warns with the same notices; it reads the hooks folder git uses on the host (core.hooksPath), this reads
// .git/hooks.
// Git's hook names (githooks(5)): an executable file of one of these names in .git/hooks runs; *.sample files don't.
const GIT_HOOKS = new Set(["applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit", "prepare-commit-msg", "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge", "pre-push", "pre-receive", "update", "proc-receive", "post-receive", "post-update", "reference-transaction", "push-to-checkout", "pre-auto-gc", "post-rewrite", "sendemail-validate", "fsmonitor-watchman", "p4-changelist", "p4-prepare-changelist", "p4-post-changelist", "p4-pre-submit", "post-index-change"]);
// The git command each hook runs on, in the order a notice names them; any other hook is "other git commands".
const HOOK_COMMANDS = [["git commit", ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit"]], ["git push", ["pre-push"]], ["git checkout", ["post-checkout"]], ["git merge", ["pre-merge-commit", "post-merge"]], ["git rebase", ["pre-rebase", "post-rewrite"]]];
// What names each kind in a notice, in notice order (its number is its place here): the managers, the programs that
// run what package.json or a Makefile lists, a file in the folder a hook runs (13), a hook named itself (14).
const HOOK_KINDS = ["pre-commit", "lefthook", "husky", "lint-staged", "pre-commit (npm)", "yorkie", "CaptainHook", "hk", "npm", "yarn", "pnpm", "bun", "make", "hook", "hook"];
const LEFTHOOK_FILES = ["lefthook.yml", ".lefthook.yml", "lefthook.yaml", ".lefthook.yaml", "lefthook.toml", ".lefthook.toml", "lefthook.json", ".lefthook.json"];
const HUSKY_FILES = [".huskyrc", ".huskyrc.json", ".huskyrc.yaml", ".huskyrc.yml", ".huskyrc.js", ".huskyrc.cjs", "husky.config.js", "husky.config.cjs"];
const LINT_STAGED_FILES = [".lintstagedrc", ".lintstagedrc.json", ".lintstagedrc.yaml", ".lintstagedrc.yml", ".lintstagedrc.mjs", ".lintstagedrc.cjs", ".lintstagedrc.js", "lint-staged.config.js", "lint-staged.config.mjs", "lint-staged.config.cjs"];
const MAKE_FILES = ["GNUmakefile", "Makefile", "makefile"];
const HOOK_READ_BYTES = 65536;

/** The first of NAMES at the project's top (anything of that name), or undefined. */
async function firstPresent(names) {
  for (const name of names) {
    try {
      await lstat(join(PROJECT_DIR, name));
      return name;
    } catch { /* not there */ }
  }
  return undefined;
}

/** "a", "a and b", "a, b and c". */
const listed = (items) => (items.length < 2 ? items.join("") : `${items.slice(0, -1).join(", ")} and ${items[items.length - 1]}`);

/** The first --NAME=value in a hook's text (up to a space, quote or parenthesis), or undefined. */
const optionValue = (content, name) => content.split("\n").map((line) => line.match(new RegExp(`--${name}=([^ \\t\\r\\f\\v"')]+)`))).find(Boolean)?.[1];

/** The manager a hook's TEXT names, by number (HOOK_KINDS), with the file and section it reads, each one it matches. */
async function hookManagersOf(content, name) {
  const found = [];
  if (content.includes("pre-commit.com") || content.includes("hook-impl")) found.push([0, optionValue(content, "config") ?? ".pre-commit-config.yaml", ""]);
  if (content.includes("lefthook")) found.push([1, (await firstPresent(LEFTHOOK_FILES)) ?? LEFTHOOK_FILES[0], ""]);
  if (content.includes("husky")) {
    const file = content.includes(".husky/") ? `.husky/${name}` : await firstPresent(HUSKY_FILES);
    found.push(file ? [2, file, ""] : [2, "package.json", "husky"]);
  }
  if (content.includes("lint-staged")) {
    const file = await firstPresent(LINT_STAGED_FILES);
    found.push(file ? [3, file, ""] : [3, "package.json", "lint-staged"]);
  }
  if (content.includes("require.resolve('pre-commit')") || content.includes("node_modules/pre-commit/")) found.push([4, "package.json", "pre-commit"]);
  if (content.includes("yorkie")) found.push([5, "package.json", "gitHooks"]);
  if (content.includes("captainhook")) found.push([6, optionValue(content, "configuration") ?? "captainhook.json", ""]);
  if (content.includes("hk run")) found.push([7, "hk.pkl", ""]);
  return found;
}

/**
 * What a hook no manager matched runs that the agent can edit, from its TEXT (comment lines left out), in order, once
 * each, as the installer's hook_runs reads it: a word naming something at the project's top (a word holding a / or
 * starting ./; a leading /. part, as in "$(dirname "$0")/../../scripts/x", and leading ./ and ../ parts dropped; a word
 * starting with any other / is a path outside), and npm, yarn, pnpm, bun or make. "lfs" alone when every line is
 * git-lfs's own. Words split at spaces, tabs, quotes, ( ) ; & | < > = and `.
 */
async function hookRuns(content) {
  const body = content.split("\n").filter((line) => !/^\s*#/.test(line));
  const lfs = /^\s*(command -v git-lfs |git lfs )/;
  if (body.some((line) => lfs.test(line)) && body.every((line) => /^\s*$/.test(line) || lfs.test(line))) return ["lfs"];
  const git = await statOrNone(join(PROJECT_DIR, ".git"));
  const runs = [];
  for (let word of body.join("\n").split(/[ \t"'();&|<>=`\n]/)) {
    if (["npm", "yarn", "pnpm", "bun", "make"].includes(word)) {
      if (!runs.includes(word)) runs.push(word);
      continue;
    }
    if (!word.includes("/")) continue;
    if (word.startsWith("/")) {
      if (!word.startsWith("/.")) continue;
      word = word.slice(1);
    }
    while (word.startsWith("./") || word.startsWith("../")) word = word.slice(word.indexOf("/") + 1);
    const first = word.split("/")[0];
    if (!first || first === "." || first === "..") continue;
    if (!(await lstat(join(PROJECT_DIR, first)).then(() => true, () => false))) continue;
    if (sameFile(await statOrNone(join(PROJECT_DIR, first)), git)) continue;
    if (!runs.includes(`path\t${word}`)) runs.push(`path\t${word}`);
  }
  return runs;
}

/**
 * The hooks in the project's .git/hooks that run files the agent can edit (#613), as [{manager, hooks, file, notice}],
 * [] for none, or null when .git/hooks or a hook in it can't be read. Each hook is read (its first 64 KiB), never run.
 */
async function hookManagers() {
  const hooksDir = join(PROJECT_DIR, ".git", "hooks");
  let names;
  try {
    names = (await readdir(hooksDir)).filter((name) => GIT_HOOKS.has(name));
  } catch (error) {
    return error?.code === "ENOENT" ? [] : null;
  }
  const groups = new Map();
  const add = (kind, file, section, name) => {
    const key = `${String(kind).padStart(2, "0")}\t${file}\t${section}`;
    if (!groups.has(key)) groups.set(key, { kind, file, section, hooks: [] });
    groups.get(key).hooks.push(name);
  };
  for (const name of names.sort()) {
    const path = join(hooksDir, name);
    let content;
    try {
      if (!(await stat(path)).isFile()) continue;
      try {
        await access(path, constants.X_OK);
      } catch {
        continue;
      }
      const handle = await open(path, "r");
      try {
        const { buffer, bytesRead } = await handle.read(Buffer.alloc(HOOK_READ_BYTES), 0, HOOK_READ_BYTES, 0);
        content = buffer.subarray(0, bytesRead).toString("latin1").replace(/\0/g, "");
      } finally {
        await handle.close();
      }
    } catch (error) {
      if (error?.code === "ENOENT") continue;
      return null;
    }
    const managers = await hookManagersOf(content, name);
    for (const [kind, file, section] of managers) add(kind, file, section, name);
    if (managers.length > 0) continue;
    // No manager: what the hook runs, by its words; a hook whose words name nothing is named itself.
    const runs = await hookRuns(content);
    if (runs[0] === "lfs") continue;
    for (const run of runs) {
      if (run.startsWith("path\t")) add(13, run.slice(5), "", name);
      else if (run === "make") add(12, (await firstPresent(MAKE_FILES)) ?? "Makefile", "", name);
      else add(8 + ["npm", "yarn", "pnpm", "bun"].indexOf(run), "package.json", "scripts", name);
    }
    if (runs.length === 0) add(14, `.git/hooks/${name}`, "", name);
  }
  return [...groups.keys()].sort().map((key) => {
    const { kind, file, section, hooks } = groups.get(key);
    const commands = HOOK_COMMANDS.filter(([, of]) => hooks.some((hook) => of.includes(hook))).map(([command]) => command);
    if (hooks.some((hook) => !HOOK_COMMANDS.some(([, of]) => of.includes(hook)))) commands.push("other git commands");
    const where = section ? `${file} (its "${section}" section)` : file;
    const lead = `${listed(commands)} in this folder ${commands.length === 1 ? "runs" : "run"}`;
    const from = `.git/hooks: ${hooks.join(", ")}`;
    const manager = HOOK_KINDS[kind];
    let notice;
    if (kind === 13) notice = `${lead} ${file}, which the agent can edit (from ${from})`;
    else if (kind === 14) notice = `${lead} ${file}, which can run files the agent can edit (from ${from})`;
    else notice = `${lead} the commands listed in ${where}, which the agent can edit (${manager}, from ${from})`;
    return { manager, hooks, file, notice };
  });
}

/** Where a write to PATH lands: the realpath of its deepest existing part, with the missing rest appended. */
async function resolveForWrite(path) {
  const tail = [];
  let existing = path;
  for (;;) {
    try {
      await lstat(existing);
      break;
    } catch (error) {
      if ((error?.code !== "ENOENT" && error?.code !== "ENOTDIR") || existing === "/") throw error;
      tail.unshift(basename(existing));
      existing = dirname(existing);
    }
  }
  let real;
  try {
    real = await realpath(existing);
  } catch (error) {
    // A dangling or looping link, or a part that can't be followed: never a place to write.
    throw refusal(403, "EOUTSIDE", `sandbox confinement: ${path} can't be resolved (${error?.code ?? "error"}: a dangling or looping link?)`);
  }
  return tail.length ? join(real, ...tail) : real;
}

const inside = (path, root) => path === root || path.startsWith(`${root}/`);

// Per-agent mode, with a project folder on a native Linux engine: "" while the mounted folder is the one the host
// approved (same device and inode, read through any link), else why not. On a VM-backed engine (vm:) the numbers
// differ by design: the host's check is the one that runs.
async function identityProblem() {
  if (!PER_AGENT || !PROJECT_DIR) return "";
  const [engine, device, inode] = PROJECT_EXPECT.split(":");
  if (engine !== "native-linux") return "";
  let info;
  try {
    info = await stat(PROJECT_DIR, { bigint: true });
  } catch (error) {
    return `${PROJECT_DIR} can't be read (${error?.code ?? "error"})`;
  }
  if (String(info.dev) === device && String(info.ino) === inode) return "";
  return `${PROJECT_DIR} is device ${info.dev}, inode ${info.ino}; the host approved device ${device}, inode ${inode}`;
}

// Per-agent mode: each command's shell, before the command. A failed write (no /proc) leaves the score as it was and
// prints nothing. SHLVL is put back, so the command's shell sees the same level as in shared mode.
const OOM_FIRST = '{ echo 1000 >/proc/self/oom_score_adj; } 2>/dev/null; export SHLVL=0; exec /bin/bash -c "$1"';

/**
 * The confinement (#613), for a write, a mkdir, an access check for writing, and a command's working folder.
 * PATH is what absolutePath() returned, the same string the operation then uses. Throws a refusal.
 */
async function confineWrite(path) {
  if (!PROJECT_DIR) {
    if (inside(path, RESERVED_PROJECT)) throw refusal(503, "ENOPROJECT", "sandbox: no project folder is mounted in the sandbox");
    return;
  }
  const state = await projectState();
  if (state.problem) throw refusal(503, "ENOPROJECT", `sandbox: the project folder isn't mounted as expected (${state.problem})`);
  const resolved = await resolveForWrite(path);
  const [project] = state.roots;
  if (!state.roots.some((root) => inside(resolved, root))) {
    throw refusal(403, "EOUTSIDE", `sandbox confinement: ${path} resolves to ${resolved}, outside ${PROJECT_DIR}, ${SCRATCH_DIR} and ${TMP_DIR}`);
  }
  if (inside(resolved, project) && resolved.slice(project.length).split("/").some(isDotGitName)) {
    throw refusal(403, "EOUTSIDE", `sandbox confinement: ${path} is inside .git, which the agent can't write`);
  }
}

/** A refusal from confineWrite as its JSON answer; anything else is thrown on. */
function refused(res, error) {
  if (error?.code === "EOUTSIDE" || error?.code === "ENOPROJECT") {
    json(res, error.status, { error: error.message, code: error.code });
    return true;
  }
  return false;
}

/** Counts bytes and lines; keeps a head (streamed) and a rolling tail. */
class Capped {
  constructor(send) {
    this.send = send;
    this.headBytes = 0;
    this.headLines = 0;
    this.headDone = false;
    this.tail = [];
    this.tailBytes = 0;
    this.total = 0;
  }
  push(chunk) {
    this.total += chunk.length;
    if (!this.headDone) {
      const room = HEAD_BYTES - this.headBytes;
      let take = chunk.subarray(0, Math.max(0, room));
      const lines = take.toString("utf8").split("\n").length - 1;
      if (this.headLines + lines > HEAD_LINES) {
        let need = HEAD_LINES - this.headLines;
        let at = 0;
        while (need > 0 && at < take.length) {
          const next = take.indexOf(10, at);
          if (next < 0) break;
          at = next + 1;
          need -= 1;
        }
        take = take.subarray(0, at);
      }
      if (take.length > 0) this.send(take);
      this.headBytes += take.length;
      this.headLines += take.toString("utf8").split("\n").length - 1;
      if (take.length === chunk.length) return;
      this.headDone = true;
      chunk = chunk.subarray(take.length);
    }
    this.tail.push(chunk);
    this.tailBytes += chunk.length;
    while (this.tailBytes - this.tail[0].length >= TAIL_BYTES) this.tailBytes -= this.tail.shift().length;
  }
  finish(logPath) {
    if (!this.headDone) return;
    let tail = Buffer.concat(this.tail);
    if (tail.length > TAIL_BYTES) tail = tail.subarray(tail.length - TAIL_BYTES);
    const lines = tail.toString("utf8").split("\n");
    let text = lines.slice(-TAIL_LINES).join("\n");
    const omitted = this.total - this.headBytes - Buffer.byteLength(text);
    // Past the head's line limit with nothing dropped, the rest simply follows.
    if (omitted > 0) this.send(Buffer.from(`\n[sandbox: ${omitted} bytes of output omitted here; the full output is in ${logPath}]\n`));
    this.send(Buffer.from(text));
  }
}

/** An image type from a file's first bytes, or null. */
function imageMimeType(b) {
  if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47) return "image/png";
  if (b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return "image/jpeg";
  if (b.subarray(0, 6).toString("latin1") === "GIF87a" || b.subarray(0, 6).toString("latin1") === "GIF89a") return "image/gif";
  if (b.subarray(0, 4).toString("latin1") === "RIFF" && b.subarray(8, 12).toString("latin1") === "WEBP") return "image/webp";
  return null;
}

const running = new Set();

// While commands run in project mode, the project is checked again every WATCH_MS (#613): when it turns unusable (a
// submodule, another repository, a git setting that points into it, a mount gone wrong), every running command is
// stopped, rather than left to run up to its timeout. SANDBOX_WATCH_MS is set only by a test.
const WATCH_MS = Math.max(100, Number(process.env.SANDBOX_WATCH_MS ?? 2000) || 2000);
let watchTimer;
let watchBusy = false;
function watchRunning() {
  if (!PROJECT_DIR || watchTimer) return;
  watchTimer = setInterval(() => {
    if (running.size === 0) {
      clearInterval(watchTimer);
      watchTimer = undefined;
      return;
    }
    if (watchBusy) return;
    watchBusy = true;
    projectState()
      .then((state) => state.problem, (error) => `it can't be checked (${error?.message ?? "error"})`)
      .then((problem) => {
        if (problem) for (const child of running) child.stopFor?.(problem);
      })
      .finally(() => { watchBusy = false; });
  }, WATCH_MS);
  watchTimer.unref?.();
}

/** Every process in /proc, parsed (sandbox/reap.mjs). A process that is gone by the time it is read is left out. */
async function readProc() {
  let names;
  try { names = await readdir(PROC_ROOT); } catch { return null; }
  const entries = [];
  for (const name of names) {
    if (!/^\d+$/.test(name)) continue;
    let text;
    try { text = await readFile(`${PROC_ROOT}/${name}/stat`, "utf8"); } catch { continue; }
    const entry = parseStat(text);
    if (entry) entries.push(entry);
  }
  return entries;
}

// A test-only /proc root (#848): scripts/smoke-sandbox-reaper.sh points the server at a folder of made-up /proc
// entries to check the reaper's decision and selection with the real server on any host. It is honored only with
// MINDSTONE_SANDBOX_FAKE_PROC_TEST=1 as well; the root alone stops the server before it listens. Under it the reaper
// logs the pids it would stop and signals nothing, since a made-up table's pids can belong to real processes.
const FAKE_PROC_ROOT = (() => {
  const root = process.env.SANDBOX_PROC_ROOT;
  if (root === undefined || root === "") return undefined;
  if (process.env.MINDSTONE_SANDBOX_FAKE_PROC_TEST !== "1") {
    console.error("[mindstone-sandbox] SANDBOX_PROC_ROOT is test-only: it needs MINDSTONE_SANDBOX_FAKE_PROC_TEST=1; not starting");
    process.exit(1);
  }
  return root;
})();
const PROC_ROOT = FAKE_PROC_ROOT ?? "/proc";
if (FAKE_PROC_ROOT !== undefined) {
  console.log(`[mindstone-sandbox] test: the /proc root is ${FAKE_PROC_ROOT}; the reaper logs what it would stop and signals nothing`);
}

// The server's own /proc entry, read once: its start (clock ticks since boot, field 22) is the reaper's bound, and its
// process group is where its helpers run (sandbox/reap.mjs, rules 3 and 4). With PID 1's name, it also decides once
// whether the reaper acts at all (rule 0: only inside its own container), and that is logged once, with what was read.
const SELF = (() => {
  try { return parseStat(readFileSync(`${PROC_ROOT}/self/stat`, "utf8")) ?? undefined; } catch { return undefined; }
})();
const INIT_COMM = (() => {
  try { return readFileSync(`${PROC_ROOT}/1/comm`, "utf8"); } catch { return undefined; }
})();
const REAPING = reapingMode({ hasProc: existsSync(PROC_ROOT), self: SELF, initComm: INIT_COMM });
console.log(`[mindstone-sandbox] ${REAPING.on ? `reaping on (${REAPING.reason})` : `reaping off: ${REAPING.reason}`}`);
const SERVER_START = SELF?.start;
// The reaper's passes (sandbox/reap.mjs): it selects, kills and looks again, every 20 ms, until a pass selects nothing,
// at most 5 times. A tree is selected whole in one pass, so another pass is needed only for a process forked between a
// look and the kill. Five covers a burst of those while a process that keeps forking can't hold the reaper; what is
// left is logged, and each later command's reap tries again, since it started after the server.
const REAP_POLL_MS = 20;
const REAP_PASSES = 5;

/**
 * Kills what commands left behind (#659), when a command ends: every process except PID 1, the members of running
 * commands' sessions and of the server's own group, and processes whose ancestry (below PID 1, up to the server)
 * reaches one that started before the server or one whose parent is 0 (selectStrays and reapLeftovers in
 * sandbox/reap.mjs). So a `docker exec` process and the health check stay, with everything they start, and so does
 * anything older than the server. A process an admin's shell left running after the shell exited is stopped. A process
 * the server can't signal (run as root) that isn't kept is logged and stays. It does nothing unless the start-up
 * decision (rule 0, REAPING) found the server inside its own container: not on a host (PID 1 is systemd or launchd),
 * not under an init other than docker-init or tini, not without /proc (macOS), and not when its own entry can't be
 * read. Nothing waits for it: the command's response is sent while it runs.
 */
async function reapStrays() {
  if (!REAPING.on) return;
  if (!Number.isFinite(SERVER_START)) return;
  const io = {
    read: readProc,
    kill: FAKE_PROC_ROOT === undefined
      ? (pid) => { try { process.kill(pid, "SIGKILL"); } catch { /* gone, or not ours */ } }
      : (pid) => console.log(`[mindstone-sandbox] test: would stop pid ${pid}`),
    pause: () => new Promise((resolve) => setTimeout(resolve, REAP_POLL_MS)),
    log: (text) => console.log(`[mindstone-sandbox] ${text}`),
  };
  await reapLeftovers(io, {
    serverStart: SERVER_START,
    // From /proc/self/stat, as the decision is: the pid in the namespace /proc shows (equal to process.pid when on).
    serverPid: SELF?.pid,
    serverGroup: SELF?.pgrp,
    // A command's shell leads its own session (spawned detached), so its pid is the session id.
    runningSessions: () => new Set([...running].map((child) => child.pid).filter(Boolean)),
    passes: REAP_PASSES,
  });
}

/** Keeps the newest output logs. */
async function pruneOutputLogs(dir) {
  try {
    const names = (await readdir(dir)).filter((name) => name.endsWith(".log")).sort();
    for (const name of names.slice(0, Math.max(0, names.length - KEEP_OUTPUT_LOGS))) await unlink(join(dir, name)).catch(() => undefined);
  } catch { /* no logs yet */ }
}

async function exec(req, res, body) {
  if (typeof body.command !== "string" || body.command.length === 0) return json(res, 400, { error: "command must be a non-empty string" });
  if (body.command.length > 1024 * 1024) return json(res, 400, { error: "command is too long" });
  const cwd = absolutePath(body.cwd, "cwd");
  let timeoutS = body.timeoutSeconds === undefined || body.timeoutSeconds === null ? DEFAULT_TIMEOUT_S : Number(body.timeoutSeconds);
  if (!Number.isFinite(timeoutS) || timeoutS <= 0) return json(res, 400, { error: "timeoutSeconds must be a positive number" });
  timeoutS = Math.min(timeoutS, MAX_TIMEOUT_S);
  try {
    await confineWrite(cwd);
  } catch (error) {
    if (refused(res, error)) return;
    throw error;
  }
  // The conversation's own folder is made on first use (no project); anything else must already exist.
  if (!PROJECT_DIR && (cwd === WORKSPACE || cwd.startsWith(`${WORKSPACE}/`))) await mkdir(cwd, { recursive: true });
  try {
    if (!(await stat(cwd)).isDirectory()) return json(res, 400, { error: `Working directory is not a directory: ${cwd}` });
  } catch {
    return json(res, 400, { error: `Working directory does not exist: ${cwd}` });
  }

  res.writeHead(200, { "content-type": "application/x-ndjson", "cache-control": "no-store" });
  // Headers now, and a heartbeat while the command is quiet: the gateway's fetch gives up on a
  // response that sends nothing for 300 seconds (undici's headers and body timeouts).
  res.flushHeaders();
  const line = (value) => { if (!res.destroyed && !res.writableEnded) res.write(`${JSON.stringify(value)}\n`); };
  const heartbeat = setInterval(() => line({ k: 1 }), HEARTBEAT_MS);
  const logDir = join(HOME_DIR, ".mindstone", "output");
  await mkdir(logDir, { recursive: true }).catch(() => undefined);
  const logPath = join(logDir, `${Date.now()}-${process.hrtime.bigint().toString(36)}.log`);
  const capped = new Capped((data) => line({ o: data.toString("base64") }));
  // What is sent is valid UTF-8, capped on those bytes: Pi decides whether to spill output to a
  // temp file on the gateway by its decoded size, and an invalid byte decodes to three.
  const decoder = new StringDecoder("utf8");
  // The whole output, raw, for the log: held until the head is full, then written from the start.
  let log;
  const pending = [];
  const onData = (raw) => {
    const text = decoder.write(raw);
    if (text) capped.push(Buffer.from(text, "utf8"));
    const chunk = raw;
    if (!log && capped.headDone) {
      log = createWriteStream(logPath, { mode: 0o600 });
      log.on("error", () => undefined);
      for (const held of pending.splice(0)) log.write(held);
    }
    if (log) log.write(chunk);
    else pending.push(chunk);
  };

  let child;
  try {
    // Per-agent mode: the shell raises its own OOM score (no privilege needed to raise it), then becomes the command's
    // shell, so the command and everything it starts are what the kernel kills first, not the server.
    const argv = PER_AGENT ? ["-c", OOM_FIRST, "bash", body.command] : ["-c", body.command];
    child = spawn("/bin/bash", argv, { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });
  } catch (error) {
    clearInterval(heartbeat);
    line({ error: `could not start the command: ${error.message}` });
    return res.end();
  }
  running.add(child);
  let timedOut = false;
  let stoppedFor = "";
  let killed = false;
  let done = false;
  const killGroup = (signal) => { if (child.pid) { try { process.kill(-child.pid, signal); } catch { /* already gone */ } } };
  const stop = () => {
    if (killed) return;
    killed = true;
    killGroup("SIGTERM");
    setTimeout(() => killGroup("SIGKILL"), 2000).unref();
  };
  child.stopFor = (problem) => { if (!stoppedFor) stoppedFor = problem; stop(); };
  watchRunning();
  const timer = setTimeout(() => { timedOut = true; stop(); }, timeoutS * 1000);
  // The gateway closed the request: the turn was stopped or the tool was aborted.
  res.on("close", () => { if (!res.writableFinished) stop(); });
  child.stdout.on("data", onData);
  child.stderr.on("data", onData);
  // Ends the call once, whichever comes first: the streams closing, the shell exiting with a
  // background job still holding them (after a short grace, as Pi's own bash waits), or a failed start.
  const finish = (result) => {
    if (done) return;
    done = true;
    clearTimeout(timer);
    clearInterval(heartbeat);
    running.delete(child);
    // Background jobs end with the command: its whole process group is killed.
    killGroup("SIGKILL");
    child.stdout.destroy();
    child.stderr.destroy();
    const rest = decoder.end();
    if (rest) capped.push(Buffer.from(rest, "utf8"));
    if (log) { capped.finish(logPath); log.end(); }
    reapStrays().catch(() => undefined);
    void pruneOutputLogs(logDir);
    line(result);
    res.end();
  };
  const exitResult = (code, signal) => {
    if (stoppedFor) return { error: `the command was stopped: the project folder isn't usable as it is (${stoppedFor})` };
    return timedOut ? { timeout: timeoutS } : { exit: code ?? (signal ? 128 + (osConstants.signals?.[signal] ?? 0) : 1) };
  };
  child.on("error", (error) => finish({ error: `could not start the command: ${error.message}` }));
  child.on("exit", (code, signal) => { setTimeout(() => finish(exitResult(code, signal)), EXIT_GRACE_MS).unref(); });
  child.on("close", (code, signal) => finish(exitResult(code, signal)));
}

async function handle(req, res) {
  const url = new URL(req.url ?? "/", "http://sandbox");
  if (req.method === "GET" && url.pathname === "/health") return json(res, 200, { ok: true });
  if (!(await authorized(req))) return json(res, 401, { error: "unauthorized" });
  // Per-agent mode: the folder's identity, before any request but /v1/project is routed (which reports the problem).
  if (url.pathname !== "/v1/project") {
    const changed = await identityProblem();
    if (changed) { req.resume(); return json(res, 503, { error: `sandbox: the project folder changed since it was approved (${changed})`, code: "ENOPROJECT" }); }
  }
  if (req.method !== "POST") return json(res, 405, { error: "method not allowed" });
  const body = await readBody(req);
  switch (url.pathname) {
    case "/v1/exec":
      return exec(req, res, body);
    case "/v1/read": {
      const path = absolutePath(body.path);
      try {
        const info = await stat(path);
        if (info.isDirectory()) return json(res, 400, { error: `EISDIR: ${path} is a directory` });
        if (info.size > MAX_READ_BYTES) return json(res, 413, { error: `${path} is larger than ${MAX_READ_BYTES} bytes` });
        const data = await readFile(path);
        res.writeHead(200, { "content-type": "application/octet-stream" });
        return res.end(data);
      } catch (error) {
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/mime": {
      // Pi's read tool shows an image as an image when this names its type (png, jpeg, gif, webp).
      const path = absolutePath(body.path);
      try {
        const handle = await open(path, "r");
        const head = Buffer.alloc(16);
        try { await handle.read(head, 0, 16, 0); } finally { await handle.close(); }
        return json(res, 200, { mime: imageMimeType(head) });
      } catch (error) {
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/access": {
      const path = absolutePath(body.path);
      try {
        if (body.write) await confineWrite(path);
        await access(path, body.write ? constants.R_OK | constants.W_OK : constants.R_OK);
        res.writeHead(204);
        return res.end();
      } catch (error) {
        if (refused(res, error)) return;
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/write": {
      const path = absolutePath(body.path);
      if (typeof body.content !== "string") return json(res, 400, { error: "content must be a string" });
      try {
        await confineWrite(path);
        await mkdir(dirname(path), { recursive: true });
        await writeFile(path, body.content, "utf8");
        res.writeHead(204);
        return res.end();
      } catch (error) {
        if (refused(res, error)) return;
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/mkdir": {
      const path = absolutePath(body.path);
      try {
        await confineWrite(path);
        await mkdir(path, { recursive: true });
        res.writeHead(204);
        return res.end();
      } catch (error) {
        if (refused(res, error)) return;
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/project": {
      // What doctor reads (#613): container paths only, never the host's, and the folder's device and inode, which
      // doctor compares with the ones the installer recorded.
      const { roots: _roots, ...state } = await projectState();
      const changed = await identityProblem();
      if (changed && !state.problem) state.problem = `the project folder changed since it was approved (${changed})`;
      let identity = {};
      if (PROJECT_DIR) {
        try {
          const info = await stat(PROJECT_DIR, { bigint: true });
          identity = { dev: String(info.dev), ino: String(info.ino) };
        } catch { /* not there: mounted is false, and the problem says why */ }
      }
      // Hook managers in .git/hooks (#613): named, never refused.
      const hooks = PROJECT_DIR && state.mounted ? { hookManagers: await hookManagers().catch(() => null) } : {};
      return json(res, 200, { ...state, ...identity, ...hooks, uid: process.getuid?.(), gid: process.getgid?.() });
    }
    default:
      return json(res, 404, { error: "not found" });
  }
}

// Never as root (#613): the sandbox runs as the project folder's owner, and a uid or gid of 0 (a hand-edited
// .env, an override) would make the agent's files root's on the host.
if (typeof process.getuid === "function" && (process.getuid() === 0 || process.getgid() === 0 || process.getgroups().includes(0))) {
  console.error("[mindstone-sandbox] refusing to start as uid or gid 0 (root): set MINDSTONE_SANDBOX_UID and MINDSTONE_SANDBOX_GID in .env to the project folder's owner, or re-run the installer");
  process.exit(1);
}
if (process.env.SANDBOX_PROJECT_DIR !== undefined && process.env.SANDBOX_PROJECT_DIR !== "" && !isAbsolute(process.env.SANDBOX_PROJECT_DIR)) {
  console.error("[mindstone-sandbox] refusing to start: SANDBOX_PROJECT_DIR must be an absolute path");
  process.exit(1);
}
if (PER_AGENT) {
  const problems = [];
  if (!/^[0-9a-f]{64}$/.test(TOKEN_SHA256)) problems.push("SANDBOX_TOKEN_SHA256 isn't 64 lower-case hex");
  if (!/^(ua-[a-z0-9]{1,37}|ca-[0-9a-f]{20})$/.test(SANDBOX_ID)) problems.push("MINDSTONE_SANDBOX_ID isn't a sandbox id");
  if (!/^[A-Za-z0-9_-]{43}$/.test(EGRESS_CREDENTIAL)) problems.push("MINDSTONE_SANDBOX_EGRESS_CREDENTIAL isn't 43 base64url characters");
  if (PROJECT_DIR && !/^(native-linux|vm):[0-9]{1,20}:[0-9]{1,20}$/.test(PROJECT_EXPECT)) problems.push("SANDBOX_PROJECT_EXPECT isn't <native-linux|vm>:<device>:<inode>");
  if (problems.length > 0) {
    console.error(`[mindstone-sandbox] refusing to start in per-agent mode: ${problems.join("; ")}`);
    process.exit(1);
  }
  console.log(`[mindstone-sandbox] per-agent mode: ${SANDBOX_ID}, the token checked by its hash`);
}
if (PROJECT_DIR) {
  projectState().then((state) => {
    if (state.problem) console.error(`[mindstone-sandbox] project folder ${PROJECT_DIR}: ${state.problem}; writes and commands are refused until it is mounted as the installer's files mount it`);
    else console.log(`[mindstone-sandbox] project folder ${PROJECT_DIR} (read-write, .git read-only); scratch ${SCRATCH_DIR}`);
  }, () => undefined);
}

const server = createServer((req, res) => {
  handle(req, res).catch((error) => json(res, error?.status ?? 500, { error: error?.message ?? String(error) }));
});
server.requestTimeout = 0;
server.listen(PORT, "0.0.0.0", () => console.log(`[mindstone-sandbox] listening on ${PORT}`));
const shutdown = () => {
  for (const child of running) { try { process.kill(-child.pid, "SIGKILL"); } catch { /* gone */ } }
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 3000).unref();
};
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
