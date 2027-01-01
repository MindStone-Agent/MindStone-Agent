/**
 * The gateway's per-agent sandbox client (#396, S4; plan v1.2 2.9.4, 2.10, 2.11.3, with v2.2 2.21 and 2.22).
 *
 * - Per-agent mode is installed when the gateway has the sandbox manager's address and a readable token
 *   file in its environment (`MINDSTONE_SANDBOX_MANAGER_URL`, `MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE`),
 *   never from the config. The installer writes both (S5).
 * - Each configured agent has its own sandbox, id `ca-` plus 20 hex characters of SHA-256 of
 *   "mindstone-configured-agent\0" + the agent's id (the test vector is sandbox/control/ca-test-vector.json).
 * - Each sandbox id has a token (`<runtime>/sandbox-tokens/<id>`) and an egress credential
 *   (`<runtime>/sandbox-credentials/<id>`): 32 random bytes each, as base64url, independent of each other,
 *   0600 in folders of 0700, written atomically, never logged. The manager gets only the token's SHA-256;
 *   the credential goes into the sandbox's environment, and its SHA-256 into the egress proxy's file.
 * - A turn leases its sandbox from its first tool call (just before the `ensure`) until the turn ends. `retain` tells the manager which sandboxes to keep and which are
 *   leased, with the idle times, at start, every 2 minutes, when a turn ends and after a config write that
 *   removes an agent. Each `retain` carries the next generation; an `ensure` carries the current one.
 * - The sweep deletes the files and egress entries of configured agents gone from the config, and only those.
 *   A config or lists file that can't be read means no `retain` and no sweep.
 * - What the gateway knows (the last `ensure` per id, the last `retain`) is written to
 *   `<runtime>/sandbox-manager-state.json`, so both doctors read it without asking the manager.
 */

import { createHash, randomBytes } from "node:crypto";
import { chmodSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createStackFetch, effectiveSandboxEgress, type MindStoneConfig, type SandboxEgressLists } from "@mindstone-agent/core";
import type { SandboxEgressEntry } from "./egress-allow-sync.js";
import type { SandboxEndpoint } from "./sandbox-tools.js";

export const SANDBOX_ID_CA = /^ca-[0-9a-f]{20}$/;
const SECRET = /^[A-Za-z0-9_-]{43}$/;
export const RETAIN_EVERY_MS = 2 * 60_000;
/** The manager's guard call has 120 s; the ensure has a little more. */
export const ENSURE_DEADLINE_MS = 130_000;
/** A retain may run while a config write holds the admin write lock, so it gets less. */
export const RETAIN_DEADLINE_MS = 60_000;
export const RETAIN_IDS_MAX = 500;
export const IDLE_MAX_MINUTES = 10080;
export const DEFAULT_MAX_RUNNING = 8;
export const DEFAULT_IDLE_MINUTES = 0;
export const DEFAULT_USER_IDLE_MINUTES = 30;
/** A configured agent's sandbox keeps today's command timeouts: the guard derives its default (300) from this maximum. */
export const CONFIGURED_COMMAND_TIMEOUT_SECONDS = 1800;
export const NOT_INSTALLED = "per-agent mode not installed";

/** A configured agent's sandbox id (the guard and the manager derive it the same way). */
export function configuredAgentSandboxId(agentId: string): string {
  return `ca-${createHash("sha256").update(`mindstone-configured-agent\0${agentId}`).digest("hex").slice(0, 20)}`;
}

const sha256 = (value: string): string => createHash("sha256").update(value).digest("hex");

/** The manager's address and token file, when per-agent mode is installed; otherwise why not. */
export function sandboxManagerFromEnv(env: NodeJS.ProcessEnv = process.env): { url: string; tokenFile: string } | { reason: string } {
  const url = env.MINDSTONE_SANDBOX_MANAGER_URL?.trim() ?? "";
  const tokenFile = env.MINDSTONE_SANDBOX_MANAGER_TOKEN_FILE?.trim() ?? "";
  if (!url || !tokenFile) return { reason: NOT_INSTALLED };
  try {
    if (readFileSync(tokenFile, "utf8").trim().length < 32) return { reason: `${NOT_INSTALLED} (the sandbox manager's token file is too short)` };
  } catch {
    return { reason: `${NOT_INSTALLED} (the sandbox manager's token file can't be read)` };
  }
  return { url, tokenFile };
}

/** Sizes as the guard and the manager read them (`2g`, `512m`). */
export function sizeMb(value: string | undefined, fallback: string): number {
  const m = /^\s*([0-9]+)\s*([kmg]?)b?\s*$/i.exec(value ?? fallback);
  if (!m) return Number.NaN;
  const n = Number(m[1]);
  const unit = (m[2] ?? "").toLowerCase();
  if (unit === "g") return n * 1024;
  if (unit === "m") return n;
  if (unit === "k") return Math.floor(n / 1024);
  return Math.floor(n / 1048576);
}

export type SandboxLimits = { memoryMb: number; cpus: number; pids: number; workspaceMb: number; commandTimeoutSeconds: number };

/** A configured agent's limits: the host's `.env` values (v1.2 2.6), 64 MB of workspace for the project agent. */
export function configuredAgentLimits(env: NodeJS.ProcessEnv, project: boolean): SandboxLimits {
  return {
    memoryMb: sizeMb(env.MINDSTONE_SANDBOX_MEMORY, "2g"),
    cpus: Math.floor(Number(env.MINDSTONE_SANDBOX_CPUS ?? "2")),
    pids: Number(env.MINDSTONE_SANDBOX_PIDS ?? "512"),
    workspaceMb: project ? 64 : sizeMb(env.MINDSTONE_SANDBOX_WORKSPACE_SIZE, "1g"),
    commandTimeoutSeconds: CONFIGURED_COMMAND_TIMEOUT_SECONDS,
  };
}

const wholeIn = (value: unknown, min: number, max: number): value is number => Number.isSafeInteger(value) && (value as number) >= min && (value as number) <= max;

/**
 * The configured agent a turn's sandbox is for: `default` and `routing.defaultAgentId` name the same agent (a Console
 * turn runs as `default`, a connector turn as routing.defaultAgentId; core config/agent-entry.ts), so both get one sandbox.
 */
export function sandboxAgentName(config: MindStoneConfig | undefined, agentId: string): string {
  const alias = config?.routing?.defaultAgentId;
  return typeof alias === "string" && alias !== "" && agentId === alias ? "default" : agentId;
}

/** The configured agents' ids: `default` and every key of `agents` (the default agent's alias counted as `default`). */
export function configuredAgentIds(config: MindStoneConfig): string[] {
  return [...new Set(["default", ...Object.keys(config.agents ?? {})].map((id) => sandboxAgentName(config, id)))];
}

/** The host's ceiling (`MINDSTONE_SANDBOX_MAX_RUNNING`); a value that isn't a whole number of 1 or more reads as 16. */
export function sandboxCeiling(env: NodeJS.ProcessEnv): number {
  const raw = Number(env.MINDSTONE_SANDBOX_MAX_RUNNING ?? "16");
  return Number.isSafeInteger(raw) && raw >= 1 ? raw : 16;
}

/** The project agent's sandbox id (v1.2 2.4.5, R29): named in the environment, with a project folder; none otherwise. */
export function projectSandboxId(env: NodeJS.ProcessEnv, config: MindStoneConfig | undefined): string | undefined {
  const name = (env.MINDSTONE_PROJECT_AGENT ?? "").trim();
  // A name that is now the default agent's alias (plan v2.2 2.24 A1): the guard and the manager approved the raw name, and
  // the gateway names the alias's sandbox "default", so no sandbox it asks for could have the folder. None is asked for
  // with the project (fail closed: the folder is mounted nowhere), and doctor's DR3 says to re-run the installer with
  // --project-agent default, which writes the name the gateway uses.
  if (name && sandboxAgentName(config, name) !== name) return undefined;
  return name && (env.MINDSTONE_PROJECT_DIR ?? "").trim() ? configuredAgentSandboxId(sandboxAgentName(config, name)) : undefined;
}

/**
 * What a `retain` and the sweep work from, read from the config (v2.2 2.22 point 7):
 * - `keep`: every configured agent's sandbox id, whatever the shell tools setting (the sweep's set);
 * - `retain`: the same while shell tools are In the sandbox, otherwise none (the manager then removes every sandbox);
 * - `idle`: the two idle times, `maxRunning`: the setting, at most the host's ceiling.
 */
export type SandboxLiveSet = { keep: string[]; sandboxes: string[]; retain: string[]; idle: { configured: number; users: number }; maxRunning: number };

export function sandboxLiveSet(config: MindStoneConfig, ceilingIn: number): SandboxLiveSet {
  const ceiling = Number.isSafeInteger(ceilingIn) && ceilingIn >= 1 ? ceilingIn : 16;
  // The configured agents' sandboxes (the default agent's alias counted as `default`).
  const sandboxes = configuredAgentIds(config).map(configuredAgentSandboxId).sort();
  // What the sweep keeps: those, and each `agents` key's own id too. An agent that became the default agent's alias is
  // still in the config, so its token, credential and egress approvals stay (unused) until the alias changes back
  // (plan v2.2 2.22 point 7(ii), as ruled); its sandbox goes, since no retain lists it.
  const keep = [...new Set([...sandboxes, ...Object.keys(config.agents ?? {}).map(configuredAgentSandboxId)])].sort();
  const sandbox = config.sandbox ?? {};
  const configured = wholeIn(sandbox.idleMinutes, 0, IDLE_MAX_MINUTES) ? sandbox.idleMinutes : DEFAULT_IDLE_MINUTES;
  const users = wholeIn(sandbox.userIdleMinutes, 0, IDLE_MAX_MINUTES) ? sandbox.userIdleMinutes : DEFAULT_USER_IDLE_MINUTES;
  const wanted = wholeIn(sandbox.maxRunning, 1, Number.MAX_SAFE_INTEGER) ? sandbox.maxRunning : DEFAULT_MAX_RUNNING;
  return { keep, sandboxes, retain: sandbox.enabled === true ? sandboxes : [], idle: { configured, users }, maxRunning: Math.max(1, Math.min(wanted, ceiling)) };
}

type Audit = (event: { action: "sandbox_started" | "sandbox_refused" | "sandbox_removed"; id: string; code?: string; reason?: string }) => void;

export type SandboxManagerClient = ReturnType<typeof createSandboxManagerClient>;

export function createSandboxManagerClient(input: {
  manager: { url: string; tokenFile: string };
  runtimeDir: string;
  /** The config as it stands now; an error means it can't be read (no retain, no sweep). */
  loadConfig: () => { config?: MindStoneConfig; error?: unknown };
  /** The per-agent and per-owner egress lists (`<dataDir>/admin/sandbox-egress.json`), read and written under the admin lock. */
  egressLists: { read: () => SandboxEgressLists; write: (lists: SandboxEgressLists) => void; lock: <T>(fn: () => Promise<T>) => Promise<T> };
  env?: NodeJS.ProcessEnv;
  fetchImpl?: typeof fetch;
  /** Where an answered sandbox is reached (the manager answers `sbx-<id>`; the exec server listens on 8080). */
  urlFor?: (id: string, address: string) => string;
  /** The egress proxy's file, written before a new credential's first command. */
  syncEgress?: () => void;
  /**
   * False for doctor's own client (`mindstone doctor --sandbox-live`): it only ensures, and never writes the state file,
   * which is the gateway's view.
   */
  writeState?: boolean;
  /**
   * The generation counter's start. Doctor's client passes 0, so a sandbox it starts is never newer than the gateway's
   * retains, which remove it when it isn't theirs to keep. The gateway's own client starts from the clock.
   */
  initialGeneration?: number;
  /** How often the sweep and a retain run (default 2 minutes; the smoke shortens it). */
  retainEveryMs?: number;
  audit?: Audit;
  log?: (line: string) => void;
  now?: () => number;
}) {
  const env = input.env ?? process.env;
  const log = input.log ?? ((line: string) => console.info(line));
  const now = input.now ?? (() => Date.now());
  const doFetch = input.fetchImpl ?? createStackFetch({ label: "sandbox-manager" });
  const urlFor = input.urlFor ?? ((_id: string, address: string) => `http://${address}:8080`);
  // An audit entry that can't be written (a full or read-only data volume) is logged, never thrown into a turn or a retain.
  const audit: Audit = (event) => {
    try { (input.audit ?? (() => {}))(event); } catch (error) { log(`[mindstone] a sandbox audit entry wasn't written (${(error as NodeJS.ErrnoException).code ?? "error"})`); }
  };
  const ceiling = sandboxCeiling(env);
  const tokensDir = join(input.runtimeDir, "sandbox-tokens");
  const credentialsDir = join(input.runtimeDir, "sandbox-credentials");
  const stateFile = join(input.runtimeDir, "sandbox-manager-state.json");

  // The generation counter (2.3.1): started from the clock in microseconds, so it keeps rising across restarts.
  let generation = input.initialGeneration ?? Math.floor(now() * 1000);
  const leases = new Map<string, number>();
  // The gateway's view of what runs: ids it ensured, less those a retain's answer reported removed.
  const running = new Set<string>();
  const state: {
    lastEnsure: Record<string, { at: string; outcome: string; started?: boolean; detail?: string }>;
    lastRetain?: { at: string; generation?: number; outcome: string; removed?: string[]; decided?: { id: string; reason: string }[]; detail?: string };
    leased: string[];
    running: string[];
    overLimit?: number;
  } = { lastEnsure: {}, leased: [], running: [] };

  const atomicWrite = (dir: string, file: string, body: string): void => {
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    chmodSync(dir, 0o700);
    const temporary = join(dir, `.${randomBytes(6).toString("hex")}.tmp`);
    try {
      writeFileSync(temporary, body, { mode: 0o600 });
      renameSync(temporary, join(dir, file));
    } catch (error) {
      rmSync(temporary, { force: true });
      throw error;
    }
  };
  const writeState = (): void => {
    if (input.writeState === false) return;
    state.leased = [...leases].filter(([, n]) => n > 0).map(([id]) => id).sort();
    state.running = [...running].sort();
    // Into the runtime folder as it is: its mode is the install's, never changed here.
    const temporary = join(input.runtimeDir, `.sandbox-manager-state.${randomBytes(6).toString("hex")}.tmp`);
    try {
      writeFileSync(temporary, `${JSON.stringify({ updatedAt: new Date(now()).toISOString(), ...state })}\n`, { mode: 0o600 });
      renameSync(temporary, stateFile);
    } catch (error) {
      rmSync(temporary, { force: true });
      log(`[mindstone] the sandbox state file can't be written (${(error as NodeJS.ErrnoException).code ?? "error"})`);
    }
  };

  const readSecret = (dir: string, id: string): string | undefined => {
    try {
      const value = readFileSync(join(dir, id), "utf8").trim();
      return SECRET.test(value) ? value : undefined;
    } catch { return undefined; }
  };
  /** The id's token and credential; both made anew (and the sandbox with them) when either is missing. */
  const secretsFor = (id: string): { token: string; credential: string; made: boolean } => {
    const token = readSecret(tokensDir, id);
    const credential = readSecret(credentialsDir, id);
    if (token && credential) return { token, credential, made: false };
    const fresh = { token: randomBytes(32).toString("base64url"), credential: randomBytes(32).toString("base64url") };
    atomicWrite(tokensDir, id, `${fresh.token}\n`);
    atomicWrite(credentialsDir, id, `${fresh.credential}\n`);
    return { ...fresh, made: true };
  };
  const dropSecrets = (id: string): void => {
    rmSync(join(tokensDir, id), { force: true });
    rmSync(join(credentialsDir, id), { force: true });
  };

  const managerToken = (): string => readFileSync(input.manager.tokenFile, "utf8").trim();
  async function call(body: Record<string, unknown>, deadlineMs: number): Promise<{ status: number; json: Record<string, unknown> }> {
    const response = await doFetch(`${input.manager.url.replace(/\/$/, "")}/v1/sandbox`, {
      method: "POST",
      headers: { authorization: `Bearer ${managerToken()}`, "content-type": "application/json" },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(deadlineMs),
      redirect: "error",
    });
    let json: Record<string, unknown> = {};
    try { json = (await response.json()) as Record<string, unknown>; } catch { /* no body */ }
    return { status: response.status, json };
  }

  /** The id's sandbox, started by the manager if it isn't running; a refusal throws the sentence the tool call fails with. */
  /** `project` comes from the turn's own options when the caller has them, so one config read decides both. */
  async function ensure(id: string, projectIn?: boolean): Promise<SandboxEndpoint> {
    const loaded = input.loadConfig();
    const project = projectIn ?? id === projectSandboxId(env, loaded.config);
    const maxRunning = loaded.config ? sandboxLiveSet(loaded.config, ceiling).maxRunning : Math.min(DEFAULT_MAX_RUNNING, ceiling);
    const secrets = secretsFor(id);
    // A new credential reaches the egress proxy's file before the sandbox's first command.
    if (secrets.made) {
      try { input.syncEgress?.(); } catch (error) { log(`[mindstone] the egress lists couldn't be written for ${id}'s new credential (${error instanceof Error ? error.message.slice(0, 200) : "error"})`); }
    }
    const record = (outcome: string, extra: { started?: boolean; detail?: string } = {}): void => {
      state.lastEnsure[id] = { at: new Date(now()).toISOString(), outcome, ...extra };
      writeState();
    };
    let answer: { status: number; json: Record<string, unknown> };
    try {
      answer = await call({
        action: "ensure", id, limits: configuredAgentLimits(env, project), tokenSha256: sha256(secrets.token),
        egressCredential: secrets.credential, project, maxRunning, generation,
      }, ENSURE_DEADLINE_MS);
    } catch (error) {
      record("unreachable", { detail: error instanceof Error ? error.message.slice(0, 200) : "error" });
      audit({ action: "sandbox_refused", id, code: "unreachable" });
      throw new Error("The agent's sandbox can't be reached right now (the sandbox manager didn't answer). Try again in a moment.");
    }
    const address = answer.json.address;
    if (answer.status === 200 && answer.json.ok === true && address === `sbx-${id}`) {
      running.add(id);
      record("ok", { started: answer.json.started === true });
      if (answer.json.started === true) audit({ action: "sandbox_started", id });
      if (answer.json.egress === false) log(`[mindstone] sandbox ${id}: egress isn't mapped (${String(answer.json.egressReason ?? "no reason given").slice(0, 200)})`);
      return { url: urlFor(id, address), token: secrets.token };
    }
    const code = typeof answer.json.error === "string" ? answer.json.error : `http_${answer.status}`;
    const detail = typeof answer.json.detail === "string" ? answer.json.detail : "";
    record(code, { detail: detail.slice(0, 200) });
    audit({ action: "sandbox_refused", id, code });
    if (code === "all_busy") {
      const running = /(\d+) running/.exec(detail)?.[1];
      throw new Error(`Every sandbox on this install is busy${running ? ` (${running} running, the most allowed)` : ""}. Try again in a moment.`);
    }
    throw new Error(`The agent's sandbox can't be started (${code}${detail ? `: ${detail.slice(0, 200)}` : ""}).`);
  }

  /** The turn's lease on its sandbox: taken before the first ensure, given back when the turn ends (then a retain). */
  function lease(id: string): () => void {
    leases.set(id, (leases.get(id) ?? 0) + 1);
    writeState();
    let released = false;
    return () => {
      if (released) return;
      released = true;
      const left = (leases.get(id) ?? 1) - 1;
      if (left > 0) leases.set(id, left); else leases.delete(id);
      writeState();
      void retain("turn_end");
    };
  }

  let retaining: Promise<void> | undefined;
  let again = false;
  /**
   * One retain at a time; one asked for while another runs goes after it, also when it is asked for after the last run
   * and before the promise settles. A retain never rejects: a failure is logged, and the next trigger tries again.
   */
  function retain(why: string): Promise<void> {
    if (retaining) { again = true; return retaining; }
    const run = async (): Promise<void> => {
      do {
        again = false;
        try { await retainOnce(why); } catch (error) { log(`[mindstone] sandbox retain (${why}) failed: ${error instanceof Error ? error.message.slice(0, 200) : "error"}`); }
      } while (again);
    };
    // Settles either way, so a retain that failed in a way the loop didn't catch never blocks the next one.
    const settle = (): Promise<void> | undefined => {
      retaining = undefined;
      return again ? retain(why) : undefined;
    };
    retaining = run().then(settle, () => settle());
    return retaining;
  }

  async function retainOnce(why: string): Promise<void> {
    const at = new Date(now()).toISOString();
    const loaded = input.loadConfig();
    if (loaded.error || !loaded.config) {
      // Never a retain from a failed read: an empty set would remove every sandbox.
      state.lastRetain = { at, outcome: "skipped", detail: "the config can't be read" };
      writeState();
      log("[mindstone] sandbox retain skipped: the config can't be read");
      return;
    }
    const live = sandboxLiveSet(loaded.config, ceiling);
    if (live.retain.length > RETAIN_IDS_MAX) {
      state.overLimit = live.retain.length;
      state.lastRetain = { at, outcome: "skipped", detail: `${live.retain.length} sandboxes, more than ${RETAIN_IDS_MAX}` };
      writeState();
      log(`[mindstone] sandbox retain skipped: ${live.retain.length} live sandboxes, more than ${RETAIN_IDS_MAX}`);
      return;
    }
    delete state.overLimit;
    const ids = new Set(live.retain);
    const leased = [...leases].filter(([id, n]) => n > 0 && ids.has(id)).map(([id]) => id).sort();
    generation += 1;
    let answer: { status: number; json: Record<string, unknown> };
    try {
      answer = await call({ action: "retain", generation, ids: live.retain, leased, idle: live.idle }, RETAIN_DEADLINE_MS);
    } catch (error) {
      state.lastRetain = { at, generation, outcome: "unreachable", detail: error instanceof Error ? error.message.slice(0, 200) : "error" };
      writeState();
      log(`[mindstone] sandbox retain (${why}) failed: the sandbox manager didn't answer`);
      return;
    }
    if (answer.status !== 200 || answer.json.ok !== true) {
      const code = typeof answer.json.error === "string" ? answer.json.error : `http_${answer.status}`;
      state.lastRetain = { at, generation, outcome: code };
      writeState();
      log(`[mindstone] sandbox retain (${why}) refused: ${code}`);
      return;
    }
    const removedRaw: unknown = answer.json.removed;
    const decidedRaw: unknown = answer.json.decided;
    const removed = Array.isArray(removedRaw) ? removedRaw.filter((id): id is string => typeof id === "string") : [];
    const decided = (Array.isArray(decidedRaw) ? decidedRaw : []).flatMap((d: unknown) => {
      const entry = d as { id?: unknown; reason?: unknown } | null;
      return entry && typeof entry.id === "string" && typeof entry.reason === "string" ? [{ id: entry.id, reason: entry.reason }] : [];
    });
    for (const id of removed) { running.delete(id); audit({ action: "sandbox_removed", id, reason: "retain" }); }
    for (const entry of decided) { running.delete(entry.id); audit({ action: "sandbox_removed", id: entry.id, reason: entry.reason }); }
    state.lastRetain = { at, generation, outcome: "ok", removed, decided };
    writeState();
  }

  /**
   * The gateway's sweep (2.11.3, v2.2 2.22 point 7): a configured agent gone from the config loses its token,
   * credential and egress entries. Nothing else is touched: not a `ua-` entry, and nothing because shell tools
   * are Off. A config or lists file that can't be read means no sweep.
   */
  async function sweep(options: { locked?: boolean } = {}): Promise<string[]> {
    const listed = (dir: string): string[] => { try { return readdirSync(dir).filter((name) => SANDBOX_ID_CA.test(name)); } catch { return []; } };
    // A caller inside the admin write lock (a config write) says so: the lock isn't taken twice.
    const underLock = <T>(fn: () => Promise<T>): Promise<T> => (options.locked ? fn() : input.egressLists.lock(fn));
    return underLock(async () => {
      // The config is read under the lock: a write queued ahead of this sweep may add an agent.
      const loaded = input.loadConfig();
      if (loaded.error || !loaded.config) { log("[mindstone] sandbox sweep skipped: the config can't be read"); return []; }
      const keep = new Set(sandboxLiveSet(loaded.config, ceiling).keep);
      let lists: SandboxEgressLists;
      try { lists = input.egressLists.read(); } catch { log("[mindstone] sandbox sweep skipped: the sandbox egress lists can't be read"); return []; }
      const gone = new Set([...listed(tokensDir), ...listed(credentialsDir), ...Object.keys(lists.agents).filter((id) => SANDBOX_ID_CA.test(id))].filter((id) => !keep.has(id)));
      if (gone.size === 0) return [];
      const agents = Object.fromEntries(Object.entries(lists.agents).filter(([id]) => !gone.has(id)));
      let failure: unknown;
      try {
        if (Object.keys(agents).length !== Object.keys(lists.agents).length) input.egressLists.write({ ...lists, agents });
        for (const id of gone) {
          try { dropSecrets(id); } catch (error) { failure ??= error; }
        }
      } finally {
        // The egress proxy's file follows whatever was removed, even when a step failed.
        try { input.syncEgress?.(); } catch (error) { failure ??= error; }
      }
      if (failure) throw failure;
      return [...gone].sort();
    });
  }

  /** After a config write that removes an agent (CL5, CL6): the sweep, then a retain, before the write answers. */
  async function afterConfigWrite(options: { locked?: boolean } = {}): Promise<void> {
    // The retain runs even when the sweep fails, so the removed agent's sandbox goes now; the sweep's failure is then
    // reported to the caller, which logs it (the next periodic sweep tries again).
    let sweepFailure: unknown;
    try { await sweep(options); } catch (error) { sweepFailure = error; }
    await retain("config_write");
    if (sweepFailure) throw sweepFailure;
  }

  /** The egress proxy's version 2 entries: every configured agent's sandbox that has a credential, with its effective list. */
  function perAgent(config: MindStoneConfig | undefined): SandboxEgressEntry[] {
    if (!config) return [];
    const lists = input.egressLists.read();
    return sandboxLiveSet(config, ceiling).sandboxes.flatMap((id) => {
      const credential = readSecret(credentialsDir, id);
      return credential ? [{ id, credentialSha256: sha256(credential), allow: effectiveSandboxEgress({ config, lists, sandboxId: id }) }] : [];
    });
  }

  /** The sweep, then a retain: at start and every 2 minutes, so a hand edit of the config is caught too (2.11.1). */
  const sweepThenRetain = (why: string): void => {
    void sweep().catch((error) => { log(`[mindstone] sandbox sweep failed: ${error instanceof Error ? error.message.slice(0, 200) : "error"}`); return []; }).then(() => retain(why));
  };
  let timer: NodeJS.Timeout | undefined;
  function start(): void {
    sweepThenRetain("start");
    timer = setInterval(() => { sweepThenRetain("periodic"); }, input.retainEveryMs ?? RETAIN_EVERY_MS);
    timer.unref();
  }
  function stop(): void { if (timer) clearInterval(timer); }

  /** What `GET /admin/tools/shell` shows (v1.2 2.12.3): the gateway's view of what runs, against the setting. */
  function view(config: MindStoneConfig | undefined): { installed: true; running: number; maxRunning: number } {
    return { installed: true, running: running.size, maxRunning: config ? sandboxLiveSet(config, ceiling).maxRunning : Math.min(DEFAULT_MAX_RUNNING, ceiling) };
  }

  return { ensure, lease, retain, sweep, afterConfigWrite, perAgent, start, stop, view, projectIdFor: (config: MindStoneConfig | undefined) => projectSandboxId(env, config), stateFile, currentGeneration: () => generation };
}
