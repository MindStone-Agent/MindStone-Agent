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
//
// A client that goes away (the turn was stopped) kills the command's whole process group.
import { spawn } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";
import { constants, createWriteStream, existsSync, readFileSync } from "node:fs";
import { access, mkdir, open, readdir, readFile, stat, unlink, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { StringDecoder } from "node:string_decoder";
import { constants as osConstants } from "node:os";
import { dirname, isAbsolute, join, normalize } from "node:path";
import { parseStat, reapingMode, reapLeftovers } from "./reap.mjs";

const PORT = Number(process.env.SANDBOX_PORT ?? 8080);
const TOKEN_FILE = process.env.SANDBOX_TOKEN_FILE ?? "/run/mindstone-sandbox/token";
const WORKSPACE = process.env.SANDBOX_WORKSPACE ?? "/workspace";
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
// Installs (#309) go under the workspace: pip's user site (~/.local; pip falls back to it, as the
// system site is read-only, and Debian's "externally managed" refusal is lifted for that reason) and
// npm's global prefix. Their bin folders come first on PATH so an installed program runs by name.
const COMMAND_ENV = {
  PATH: `${WORKSPACE}/.local/bin:${WORKSPACE}/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`,
  HOME: WORKSPACE,
  PIP_BREAK_SYSTEM_PACKAGES: "1",
  NPM_CONFIG_PREFIX: `${WORKSPACE}/.npm-global`,
  LANG: "C.UTF-8",
  TERM: "dumb",
  TMPDIR: "/tmp",
  ...(EGRESS_PROXY ? {
    HTTP_PROXY: EGRESS_PROXY, HTTPS_PROXY: EGRESS_PROXY, http_proxy: EGRESS_PROXY, https_proxy: EGRESS_PROXY,
    NO_PROXY: "gateway,localhost,127.0.0.1", no_proxy: "gateway,localhost,127.0.0.1",
  } : {}),
};

const sha = (value) => createHash("sha256").update(value).digest();

async function authorized(req) {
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
// entries to check the reaper's decision and selection with the real server on any host. It is honoured only with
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
  // The conversation's own folder is made on first use; anything else must already exist.
  if (cwd === WORKSPACE || cwd.startsWith(`${WORKSPACE}/`)) await mkdir(cwd, { recursive: true });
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
  const logDir = join(WORKSPACE, ".mindstone", "output");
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
    child = spawn("/bin/bash", ["-c", body.command], { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });
  } catch (error) {
    clearInterval(heartbeat);
    line({ error: `could not start the command: ${error.message}` });
    return res.end();
  }
  running.add(child);
  let timedOut = false;
  let killed = false;
  let done = false;
  const killGroup = (signal) => { if (child.pid) { try { process.kill(-child.pid, signal); } catch { /* already gone */ } } };
  const stop = () => {
    if (killed) return;
    killed = true;
    killGroup("SIGTERM");
    setTimeout(() => killGroup("SIGKILL"), 2000).unref();
  };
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
  const exitResult = (code, signal) => (timedOut ? { timeout: timeoutS } : { exit: code ?? (signal ? 128 + (osConstants.signals?.[signal] ?? 0) : 1) });
  child.on("error", (error) => finish({ error: `could not start the command: ${error.message}` }));
  child.on("exit", (code, signal) => { setTimeout(() => finish(exitResult(code, signal)), EXIT_GRACE_MS).unref(); });
  child.on("close", (code, signal) => finish(exitResult(code, signal)));
}

async function handle(req, res) {
  const url = new URL(req.url ?? "/", "http://sandbox");
  if (req.method === "GET" && url.pathname === "/health") return json(res, 200, { ok: true });
  if (!(await authorized(req))) return json(res, 401, { error: "unauthorized" });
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
        await access(path, body.write ? constants.R_OK | constants.W_OK : constants.R_OK);
        res.writeHead(204);
        return res.end();
      } catch (error) {
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/write": {
      const path = absolutePath(body.path);
      if (typeof body.content !== "string") return json(res, 400, { error: "content must be a string" });
      try {
        await mkdir(dirname(path), { recursive: true });
        await writeFile(path, body.content, "utf8");
        res.writeHead(204);
        return res.end();
      } catch (error) {
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    case "/v1/mkdir": {
      const path = absolutePath(body.path);
      try {
        await mkdir(path, { recursive: true });
        res.writeHead(204);
        return res.end();
      } catch (error) {
        const { status, message } = fsError(error);
        return json(res, status, { error: message });
      }
    }
    default:
      return json(res, 404, { error: "not found" });
  }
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
