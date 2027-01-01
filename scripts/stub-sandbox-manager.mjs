// A stub of the sandbox manager (#396, S4; plan v1.2 5.1 stand-in 5) for the gateway's smokes. It is the real manager's
// own server (serveManager from sandbox/control/manager.mjs: one route, the token checked before the body is read,
// every body checked by the manager's exported checkRequest, which checks an ensure's spec with the guard's schema
// through contract.mjs validateGuardCall), with the guard and the engine replaced by this file:
//   - ensure starts a REAL exec server (sandbox/server.mjs, per-agent mode: SANDBOX_TOKEN_SHA256, MINDSTONE_SANDBOX_ID,
//     MINDSTONE_SANDBOX_EGRESS_CREDENTIAL, a clean environment) for the id on its own loopback port, or keeps the one
//     that runs when the token hash, the limits and the project flag are the same (R16), and answers as the manager
//     does: { ok, id, address: "sbx-<id>", started, egress: true };
//   - retain keeps the ids it names, stops the others' exec servers and answers { ok, removed, decided }; a generation
//     not above the last one applied answers 409 stale, as the manager does. The stale-generation rule is
//     manager.mjs's own (retain: `created.get(id)?.generation >= generation` keeps it): a sandbox whose CREATING ensure
//     carried a generation at or above the retain's is kept; an ensure that finds it running (started: false) leaves
//     the generation it was created with. The manager's 3-minute ensure mark (marks, MARK_MS), which also keeps a
//     sandbox just asked for, is not modelled: a row here sees the generation rule alone;
//   - stop and remove stop the id's exec server.
// Every request that reaches the route is recorded in order with its raw body (requests), every request the manager's
// checks let through with the body it came in (calls), and the manager's own log line for each (lines).
// Knobs: busy ({ running, cap }: ensure answers 409 all_busy with the manager's detail), unsupported (ensure answers
// 503 engine_unsupported), delayMs (every answer waits), decided (the next retain's answer reports them, once),
// address (an ensure answers this address instead of sbx-<id>).
// drop(id) stops an id's exec server as if it had never run (so the next ensure creates it, with its generation);
// setLastGeneration(n) makes n the last retain applied (so a retain not above it is answered 409 stale).
// urlFor(id, address) maps "sbx-<id>" to the id's exec server (the gateway's client takes it as its urlFor).
import { spawn } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";
import { closeSync, mkdirSync, openSync, readFileSync } from "node:fs";
import { createConnection } from "node:net";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { ManagerError, loadManagerConfig, serveManager } from "../sandbox/control/manager.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const digest = (value) => createHash("sha256").update(value).digest();

/** Whether something accepts connections on 127.0.0.1:port now. */
function listening(port) {
  return new Promise((resolve) => {
    const socket = createConnection({ host: "127.0.0.1", port });
    const done = (answer) => { socket.destroy(); resolve(answer); };
    socket.once("connect", () => done(true));
    socket.once("error", () => done(false));
    socket.setTimeout(1000, () => done(false));
  });
}

/**
 * Starts the stub. `port`: the manager's; `tokenFile`: the manager's token (the gateway's client reads the same file);
 * `execPorts`: the loopback ports exec servers may take; `managerEnv`: the manager's environment as the installer writes
 * it (ceilings, MINDSTONE_PROJECT_AGENT), read by the manager's own loadManagerConfig.
 */
export async function startStubManager({ port, tokenFile, workDir, execPorts = [], managerEnv = {}, server = join(ROOT, "sandbox", "server.mjs") }) {
  mkdirSync(workDir, { recursive: true });
  const env = {
    MINDSTONE_MANAGER_PORT: String(port),
    MINDSTONE_MANAGER_HOST: "127.0.0.1",
    MINDSTONE_MANAGER_TOKEN_FILE: tokenFile,
    // Never used: the stub has no guard and writes no network map.
    MINDSTONE_GUARD_SOCKET: join(workDir, "no-guard.sock"),
    MINDSTONE_EGRESS_NETWORK_MAP: join(workDir, "no-map.json"),
    ...managerEnv,
  };
  const { config, problems } = loadManagerConfig(env);
  if (problems.length > 0) throw new Error(`stub manager: the manager's environment is incomplete: ${problems.join(", ")}`);

  const requests = []; // every request that reached the route: { n, authorized, raw, json }
  const calls = []; // every request the manager's checks let through: { n, action, id, body, raw, answer }
  const lines = []; // the manager's own log line per request, parsed
  const problemsSeen = []; // exec servers that wouldn't start, and why
  const knobs = { busy: null, unsupported: false, delayMs: 0, decided: [], address: null };
  let lastGeneration = -1;
  let current; // the raw body of the request whose "end" is being handled (act runs synchronously inside it)

  // One exec server per id: { id, port, child, key, generation, workspace, log, exited }.
  const boxes = new Map();
  let seq = 0;
  const queues = new Map();
  const inQueue = (id, task) => {
    const run = (queues.get(id) ?? Promise.resolve()).then(task);
    queues.set(id, run.then(() => undefined, () => undefined));
    return run;
  };

  async function stopBox(box) {
    if (!box || box.exited) return;
    box.child.kill("SIGTERM");
    const gone = await Promise.race([box.exit, sleep(5000).then(() => false)]);
    if (gone === false) { box.child.kill("SIGKILL"); await box.exit; }
  }

  async function startBox(id, spec, generation, reuse) {
    const used = new Set([...boxes.values()].filter((b) => !b.exited && b.id !== id).map((b) => b.port));
    const port = reuse?.port ?? execPorts.find((p) => !used.has(p));
    if (port === undefined) throw new Error(`stub manager: no exec server port left for ${id}`);
    // A server stopped just before may hold the port for a moment.
    for (let i = 0; i < 200 && (await listening(port)); i += 1) await sleep(50);
    if (await listening(port)) throw new Error(`stub manager: port ${port} is still in use`);
    const dir = join(workDir, "sbx", id);
    const workspace = join(dir, "workspace");
    mkdirSync(workspace, { recursive: true });
    seq += 1;
    const log = join(dir, `server-${seq}.log`);
    const out = openSync(log, "a");
    // A clean environment, as the guard's template gives the container: the token by its hash only (the token file
    // named here doesn't exist, so a server that read it would refuse every call).
    const child = spawn(process.execPath, [server], {
      env: {
        PATH: process.env.PATH ?? "/usr/local/bin:/usr/bin:/bin",
        SANDBOX_PORT: String(port),
        SANDBOX_TOKEN_FILE: join(dir, "no-such-token-file"),
        SANDBOX_TOKEN_SHA256: spec.tokenSha256,
        MINDSTONE_SANDBOX_ID: id,
        MINDSTONE_SANDBOX_EGRESS_CREDENTIAL: spec.egressCredential,
        SANDBOX_WORKSPACE: workspace,
      },
      stdio: ["ignore", out, out],
    });
    closeSync(out);
    const box = { id, port, child, key: "", generation, workspace, log, exited: false };
    box.exit = new Promise((resolve) => child.once("exit", () => { box.exited = true; resolve(true); }));
    const text = () => { try { return readFileSync(log, "utf8"); } catch { return ""; } };
    for (let i = 0; i < 600; i += 1) {
      if (box.exited) throw new Error(`stub manager: the exec server for ${id} exited before it answered: ${text().slice(-400)}`);
      try {
        const health = await fetch(`http://127.0.0.1:${port}/health`, { signal: AbortSignal.timeout(1000) });
        if (health.ok) {
          // Run on the host, the server must not stop the host's processes when a command ends (#848).
          if (!/^\[mindstone-sandbox\] reaping off: /m.test(text()) || /^\[mindstone-sandbox\] reaping on/m.test(text())) {
            await stopBox(box);
            throw new Error(`stub manager: the exec server for ${id} did not log "reaping off" before it answered: ${text().slice(-400)}`);
          }
          if (!text().includes(`per-agent mode: ${id}, the token checked by its hash`)) {
            await stopBox(box);
            throw new Error(`stub manager: the exec server for ${id} isn't in per-agent mode: ${text().slice(-400)}`);
          }
          return box;
        }
      } catch (error) {
        if (error instanceof Error && error.message.startsWith("stub manager:")) throw error;
      }
      await sleep(50);
    }
    await stopBox(box);
    throw new Error(`stub manager: the exec server for ${id} did not answer within 30 s: ${text().slice(-400)}`);
  }

  async function ensure(request) {
    if (knobs.busy) throw new ManagerError(409, "all_busy", `every sandbox on this install is busy (${knobs.busy.running} running, the most allowed is ${knobs.busy.cap})`);
    if (knobs.unsupported) throw new ManagerError(503, "engine_unsupported", "the guard doesn't serve (the engine can't enforce the limits)");
    const { id, spec, generation } = request;
    // R16: kept only with the same token hash, limits and project folder; anything else is made anew.
    const key = JSON.stringify([spec.tokenSha256, spec.limits, spec.project]);
    const box = boxes.get(id);
    if (box && !box.exited && box.key === key) return { id, started: false };
    if (box) await stopBox(box);
    let made;
    try {
      made = await startBox(id, spec, generation, box);
    } catch (error) {
      problemsSeen.push(String(error instanceof Error ? error.message : error));
      throw error;
    }
    made.key = key;
    boxes.set(id, made);
    return { id, started: true };
  }

  const manager = {
    async act(request) {
      const entry = { n: calls.length + 1, action: request.action, id: request.id ?? null, body: current?.json, raw: current?.raw, at: Date.now() };
      calls.push(entry);
      if (knobs.delayMs > 0) await sleep(knobs.delayMs);
      let answer;
      if (request.action === "retain") {
        if (request.generation <= lastGeneration) throw new ManagerError(409, "stale", `generation ${request.generation} isn't above the last applied, ${lastGeneration}`);
        lastGeneration = request.generation;
        const keep = new Set(request.ids);
        const removed = [];
        for (const box of [...boxes.values()]) {
          if (box.exited || keep.has(box.id) || box.generation >= request.generation) continue;
          await inQueue(box.id, () => stopBox(box));
          boxes.delete(box.id);
          removed.push(box.id);
        }
        answer = [200, { ok: true, removed: removed.sort(), decided: knobs.decided.splice(0) }];
      } else if (request.action === "ensure") {
        const result = await inQueue(request.id, () => ensure(request));
        answer = [200, { ok: true, id: result.id, address: knobs.address ?? `sbx-${result.id}`, started: result.started, egress: true }];
      } else {
        const box = boxes.get(request.id);
        const had = Boolean(box && !box.exited);
        if (box) { await inQueue(request.id, () => stopBox(box)); boxes.delete(request.id); }
        answer = [200, request.action === "stop" ? { ok: true, stopped: had } : { ok: true, removed: had }];
      }
      entry.answer = answer;
      return answer;
    },
  };

  const httpServer = await serveManager(manager, config, { log: (line) => { try { lines.push(JSON.parse(line)); } catch { lines.push({ raw: line }); } } });
  // The raw body of every request, as the manager's server reads it: the stub watches the request's own events, so
  // nothing about how the server reads it changes (a listener of ours would put the stream in flowing mode early).
  const managerToken = () => { try { return readFileSync(tokenFile, "utf8").trim(); } catch { return ""; } };
  httpServer.prependListener("request", (req) => {
    const chunks = [];
    const header = String(req.headers.authorization ?? "");
    const given = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
    const token = managerToken();
    const authorized = token.length >= 32 && timingSafeEqual(digest(given), digest(token));
    const emit = req.emit;
    req.emit = function (event, ...args) {
      if (event === "data") chunks.push(Buffer.from(args[0]));
      if (event === "end") {
        const raw = Buffer.concat(chunks).toString("utf8");
        let json;
        try { json = JSON.parse(raw); } catch { json = undefined; }
        requests.push({ n: requests.length + 1, authorized, raw, json });
        current = { raw, json };
        try { return emit.call(this, event, ...args); } finally { current = undefined; }
      }
      return emit.call(this, event, ...args);
    };
  });

  const live = (id) => { const box = boxes.get(id); return box && !box.exited ? box : undefined; };
  return {
    url: `http://127.0.0.1:${port}`,
    port,
    config,
    knobs,
    requests,
    calls,
    lines,
    problems: problemsSeen,
    /** The gateway client's urlFor: the manager answers sbx-<id>; here that is the id's exec server on loopback. */
    urlFor(id, address) {
      if (address !== `sbx-${id}`) throw new Error(`stub manager: the address ${address} isn't sbx-${id}`);
      const box = live(id);
      if (!box) throw new Error(`stub manager: no exec server runs for ${id}`);
      return `http://127.0.0.1:${box.port}`;
    },
    /** The exec server running for an id: { port, workspace, log, pid }, or undefined. */
    execFor(id) { const box = live(id); return box ? { port: box.port, workspace: box.workspace, log: box.log, pid: box.child.pid } : undefined; },
    /** The id whose exec server listens on a port, or undefined. */
    idForPort(p) { return [...boxes.values()].find((box) => !box.exited && box.port === p)?.id; },
    /** Where the container's /workspace is for an id (its exec server's SANDBOX_WORKSPACE). */
    workspaceFor(id) { return boxes.get(id)?.workspace ?? join(workDir, "sbx", id, "workspace"); },
    /** A second gateway client in the same process starts its generations again from its own clock: a fresh manager start for the stub. */
    resetGeneration() { lastGeneration = -1; },
    /** The last retain applied is n: a retain whose generation isn't above it is answered 409 stale. */
    setLastGeneration(n) { lastGeneration = n; },
    /** The id's exec server stopped and forgotten, in its queue: the next ensure creates it anew, with its generation. */
    async drop(id) {
      const box = boxes.get(id);
      if (!box) return;
      await inQueue(id, () => stopBox(box));
      boxes.delete(id);
    },
    resetKnobs() { knobs.busy = null; knobs.unsupported = false; knobs.delayMs = 0; knobs.decided.splice(0); knobs.address = null; },
    async close() {
      // Kept-alive connections would hold close() open: they go first.
      const closed = new Promise((resolve) => httpServer.close(() => resolve()));
      httpServer.closeAllConnections?.();
      await Promise.race([closed, sleep(5000)]);
      for (const box of [...boxes.values()]) await stopBox(box);
      boxes.clear();
    },
  };
}
