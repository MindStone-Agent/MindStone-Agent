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
import { constants, createWriteStream } from "node:fs";
import { access, mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { constants as osConstants } from "node:os";
import { dirname, isAbsolute, join, normalize } from "node:path";

const PORT = Number(process.env.SANDBOX_PORT ?? 8080);
const TOKEN_FILE = process.env.SANDBOX_TOKEN_FILE ?? "/run/mindstone-sandbox/token";
const WORKSPACE = process.env.SANDBOX_WORKSPACE ?? "/workspace";
const DEFAULT_TIMEOUT_S = Number(process.env.SANDBOX_DEFAULT_TIMEOUT_SECONDS ?? 300);
const MAX_TIMEOUT_S = Number(process.env.SANDBOX_MAX_TIMEOUT_SECONDS ?? 1800);
const MAX_BODY_BYTES = 32 * 1024 * 1024;
const MAX_READ_BYTES = 32 * 1024 * 1024;
// What one command sends back: Pi's bash tool keeps at most 50 KB / 2000 lines in memory and writes
// anything more to a temp file on the gateway's disk. The sandbox keeps under both, so nothing it
// produces lands on the gateway: the head streams live, the tail comes at the end, and the full
// output is written to a log file in the workspace, named in the note between them.
const HEAD_BYTES = 20 * 1024;
const HEAD_LINES = 800;
const TAIL_BYTES = 20 * 1024;
const TAIL_LINES = 800;
// A clean environment: nothing from the server's own (the token file path, the port) reaches a command.
const COMMAND_ENV = {
  PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
  HOME: WORKSPACE,
  LANG: "C.UTF-8",
  TERM: "dumb",
  TMPDIR: "/tmp",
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
    this.send(Buffer.from(`\n[sandbox: ${omitted} bytes of output omitted here; the full output is in ${logPath}]\n`));
    this.send(Buffer.from(text));
  }
}

const running = new Set();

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
  const line = (value) => { if (!res.destroyed) res.write(`${JSON.stringify(value)}\n`); };
  const logDir = join(WORKSPACE, ".mindstone", "output");
  await mkdir(logDir, { recursive: true }).catch(() => undefined);
  const logPath = join(logDir, `${Date.now()}-${process.hrtime.bigint().toString(36)}.log`);
  let log;
  const capped = new Capped((data) => line({ o: data.toString("base64") }));

  const child = spawn("/bin/bash", ["-c", body.command], { cwd, env: COMMAND_ENV, detached: true, stdio: ["ignore", "pipe", "pipe"] });
  running.add(child);
  let timedOut = false;
  let killed = false;
  const killGroup = (signal) => { try { process.kill(-child.pid, signal); } catch { /* already gone */ } };
  const stop = () => {
    if (killed) return;
    killed = true;
    killGroup("SIGTERM");
    setTimeout(() => killGroup("SIGKILL"), 2000).unref();
  };
  const timer = setTimeout(() => { timedOut = true; stop(); }, timeoutS * 1000);
  // The gateway closed the request: the turn was stopped or the tool was aborted.
  res.on("close", () => { if (!res.writableFinished) stop(); });
  const onData = (chunk) => {
    if (capped.headDone || capped.total + chunk.length > HEAD_BYTES) {
      if (!log) { log = createWriteStream(logPath, { mode: 0o600 }); log.on("error", () => undefined); }
    }
    capped.push(chunk);
  };
  // Everything goes to the log once it is open, from the start, so the file is the whole output.
  const all = [];
  let allBytes = 0;
  const record = (chunk) => {
    if (log) {
      if (all.length) { for (const c of all.splice(0)) log.write(c); allBytes = 0; }
      log.write(chunk);
    } else if (allBytes < HEAD_BYTES * 2) {
      all.push(chunk);
      allBytes += chunk.length;
    }
  };
  child.stdout.on("data", (chunk) => { onData(chunk); record(chunk); });
  child.stderr.on("data", (chunk) => { onData(chunk); record(chunk); });
  child.on("error", (error) => {
    clearTimeout(timer);
    running.delete(child);
    line({ error: `could not start the command: ${error.message}` });
    res.end();
  });
  child.on("close", (code, signal) => {
    clearTimeout(timer);
    running.delete(child);
    // Descendants that outlive the shell (a background job) die with the command.
    killGroup("SIGKILL");
    if (log) { capped.finish(logPath); log.end(); }
    if (timedOut) line({ timeout: timeoutS });
    else line({ exit: code ?? (signal ? 128 + (osConstants.signals?.[signal] ?? 0) : 1) });
    res.end();
  });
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
