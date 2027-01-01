/**
 * Doctor's per-agent sandbox checks (#396; plan v1.2 2.12.3 as ruled in v2.2 2.22 point 1 and point 8):
 * - `sandbox.manager` (DR1): the manager asked with its token and an empty body. 400 means reachable with the token
 *   (the manager checks the token before it reads the body), 401 means the token is refused, no answer means unreachable.
 * - `sandbox.agents` (DR2): what the gateway's client last saw (`<runtime>/sandbox-manager-state.json`): an `ensure`
 *   refused with `engine_unsupported`, the gateway's count against `maxRunning`, a skipped `retain`, over 500 live ids.
 * - `sandbox.egress`: the egress proxy's allow file is version 2.
 * - `sandbox.project` (DR3): from the project agent's last `ensure`. Doctor never starts a sandbox, except with
 *   `mindstone doctor --sandbox-live`, which the Admin runs on purpose: then the project agent's sandbox is ensured (the
 *   manager's own 3-minute mark is its lease) and asked for its folder. Doctor's client only ensures: it never sends a
 *   retain, whose generation would be above the gateway's and make the gateway's retains stale.
 * - `gateway.inbound` (DR4): which addresses the gateway serves (R28).
 * The guard's own details (engine and API versions, limits, seccomp, AppArmor or SELinux, image, runtime) are S5's: the
 * installer records its engine verdict, which the core doctor shows as recorded at install (`sandbox.engine`).
 */

import { closeSync, constants, fstatSync, openSync, readFileSync, readSync } from "node:fs";
import { isIP } from "node:net";
import { join } from "node:path";
import { createStackFetch, sandboxProjectDoctorResult, systemSurroundings, type MindStoneConfig, type MindStoneDoctorCheck, type StackInterface, type StackSurroundings } from "@mindstone-agent/core";
import { inboundAddresses } from "./inbound-rule.js";
import { configuredAgentIds, projectSandboxId, sandboxAgentName, sandboxCeiling, sandboxLiveSet, sandboxManagerFromEnv } from "./sandbox-manager-client.js";
import type { SandboxEndpoint } from "./sandbox-tools.js";
import { networkInterfaces } from "node:os";

type State = {
  leased?: string[];
  lastEnsure?: Record<string, { at: string; outcome: string; started?: boolean; detail?: string }>;
  lastRetain?: { at: string; outcome: string; detail?: string };
  running?: string[];
  overLimit?: number;
};

const systemInterfaceList = (): StackInterface[] =>
  Object.entries(networkInterfaces()).flatMap(([name, entries]) => (entries ?? []).map((entry) => ({ address: entry.address, netmask: entry.netmask, family: entry.family, cidr: entry.cidr, name, internal: entry.internal })));

export async function agentSandboxDoctor(input: {
  env?: NodeJS.ProcessEnv;
  runtimeDir: string;
  config: MindStoneConfig | undefined;
  fetchImpl?: typeof fetch;
  /** `mindstone doctor --sandbox-live`: the one case doctor may start the project agent's sandbox. */
  live?: { ensure: (id: string) => Promise<SandboxEndpoint> };
  interfaces?: () => StackInterface[];
  surroundings?: () => StackSurroundings;
}): Promise<{ installed: false; reason: string } | { installed: true; checks: MindStoneDoctorCheck[] }> {
  const env = input.env ?? process.env;
  const manager = sandboxManagerFromEnv(env);
  const checks: MindStoneDoctorCheck[] = [];
  const add = (severity: MindStoneDoctorCheck["severity"], id: string, title: string, detail?: string) => checks.push({ id, severity, title, ...(detail ? { detail } : {}) });
  const inbound = (): void => {
    const served = [...inboundAddresses((input.interfaces ?? systemInterfaceList)(), (input.surroundings ?? (() => systemSurroundings()))())];
    if (served.length === 0) add("fail", "gateway.inbound", "No interface carries a default route: the gateway serves loopback only, so the Console can't reach it", "per-agent sandbox mode closes every other address (R28)");
    else add("pass", "gateway.inbound", `The gateway serves loopback and ${served.join(", ")} only (per-agent sandbox mode)`);
  };
  if ("reason" in manager) {
    // The manager's address is set but its token can't be used: per-agent mode is installed and broken, not absent.
    if (env.MINDSTONE_SANDBOX_MANAGER_URL?.trim()) {
      add("fail", "sandbox.manager", "Per-agent sandboxes are installed, but the sandbox manager's token can't be used: no agent's sandbox can start", manager.reason);
      inbound();
      return { installed: true, checks };
    }
    return { installed: false, reason: manager.reason };
  }

  // DR1: reachable with its token.
  const doFetch = input.fetchImpl ?? createStackFetch({ label: "sandbox-manager", log: () => {} });
  try {
    const response = await doFetch(`${manager.url.replace(/\/$/, "")}/v1/sandbox`, {
      method: "POST",
      headers: { authorization: `Bearer ${readFileSync(manager.tokenFile, "utf8").trim()}`, "content-type": "application/json" },
      body: "",
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });
    if (response.status === 400) add("pass", "sandbox.manager", "The sandbox manager answers with its token", manager.url);
    else if (response.status === 401) add("fail", "sandbox.manager", "The sandbox manager refuses the gateway's token: no agent's sandbox can start", `${manager.url} answered 401; the token file is ${manager.tokenFile}`);
    else add("warn", "sandbox.manager", "The sandbox manager answered something unexpected", `${manager.url} answered HTTP ${response.status}`);
  } catch (error) {
    add("fail", "sandbox.manager", "The sandbox manager can't be reached: no agent's sandbox can start", `${manager.url}: ${error instanceof Error ? error.message.slice(0, 200) : "no answer"}`);
  }

  // DR2 and the count: what the gateway's client last saw.
  let state: State = {};
  try { state = JSON.parse(readFileSync(join(input.runtimeDir, "sandbox-manager-state.json"), "utf8")) as State; } catch { /* nothing yet */ }
  const unsupported = Object.entries(state.lastEnsure ?? {}).find(([, entry]) => entry.outcome === "engine_unsupported");
  const maxRunning = input.config ? sandboxLiveSet(input.config, sandboxCeiling(env)).maxRunning : undefined;
  if (unsupported) add("fail", "sandbox.agents", "The engine guard says this engine can't run agents' sandboxes", `${unsupported[0]} at ${unsupported[1].at}: ${unsupported[1].detail ?? "engine_unsupported"}`);
  else if (state.overLimit) add("warn", "sandbox.agents", `${state.overLimit} agents' sandboxes, more than 500: the gateway sends no retain, so none is removed for idleness or because its agent is gone`, "remove agents to bring the count to 500 or fewer");
  else if (state.lastRetain?.outcome === "skipped") add("warn", "sandbox.agents", "The gateway's last retain was skipped", `${state.lastRetain.at}: ${state.lastRetain.detail ?? ""}`);
  else add("info", "sandbox.agents", `Per-agent sandboxes: ${(state.running ?? []).length} running of at most ${maxRunning ?? "?"} (as the gateway last saw)`, `leased: ${(state.leased ?? []).join(", ") || "none"}; ${state.lastRetain ? `last retain ${state.lastRetain.outcome} at ${state.lastRetain.at}` : "no retain yet"}`);

  // The egress proxy's file, version 2 in per-agent mode.
  const allowFile = env.MINDSTONE_EGRESS_ALLOW_FILE;
  if (allowFile) {
    let version: unknown;
    try { version = (JSON.parse(readFileSync(allowFile, "utf8")) as { version?: unknown }).version; } catch { version = undefined; }
    if (version === 2) add("pass", "sandbox.egress", "The egress proxy's lists are per agent (version 2)", allowFile);
    else add("fail", "sandbox.egress", "The egress proxy's file isn't per agent (version 2): agents' sandboxes get no egress", `${allowFile}: ${version === undefined ? "missing or not JSON" : `version ${String(version)}`}`);
  }
  // The manager's network map (S5a mounts it here read-only): which sandbox each of egress's addresses belongs to.
  // The manager writes this file, and doctor runs in the gateway's process: it is read without following a link, without
  // blocking (a FIFO), only as a regular file of at most 1 MiB. Counted by the proxy's own rule (an IPv4 address to a
  // sandbox id), so doctor never reports networks the proxy wouldn't honor.
  const mapFile = env.MINDSTONE_EGRESS_NETWORK_MAP;
  if (mapFile) {
    let entries: number | undefined;
    let fd: number | undefined;
    try {
      fd = openSync(mapFile, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      const info = fstatSync(fd);
      if (!info.isFile() || info.size > 1_048_576) throw new Error("not a small regular file");
      const bytes = Buffer.alloc(info.size);
      if (readSync(fd, bytes, 0, info.size, 0) !== info.size) throw new Error("short read");
      const parsed = JSON.parse(bytes.toString("utf8")) as unknown;
      entries = parsed && typeof parsed === "object" && !Array.isArray(parsed)
        ? Object.entries(parsed as Record<string, unknown>).filter(([address, id]) => isIP(address) === 4 && typeof id === "string" && /^(ua-[a-z0-9]{1,37}|ca-[0-9a-f]{20})$/.test(id)).length
        : undefined;
    } catch { entries = undefined; } finally { if (fd !== undefined) closeSync(fd); }
    if (entries === undefined) add("fail", "sandbox.egress", "The sandbox manager's network map is missing or unreadable: the egress proxy refuses every sandbox", `${mapFile}: the manager writes it when it starts`);
    else add("pass", "sandbox.egress", `The sandbox manager's network map is present (${entries} sandbox network${entries === 1 ? "" : "s"})`, mapFile);
  }

  // DR3: the project agent, from its last ensure; live only on purpose.
  const projectDir = (env.MINDSTONE_PROJECT_DIR || "").trim();
  const projectAgent = (env.MINDSTONE_PROJECT_AGENT || "").trim();
  if (projectDir && !projectAgent) add("warn", "sandbox.project", `A project folder is set (${projectDir}) but no agent is named for it: no agent works in it`, "the installer sets MINDSTONE_PROJECT_AGENT with the folder");
  // 2.24 A1: the guard and the manager approved the name as the installer wrote it, and the gateway names the default
  // agent's alias "default", so no sandbox it asks for can have the folder; it asks for none (projectSandboxId).
  else if (projectDir && projectAgent && input.config && sandboxAgentName(input.config, projectAgent) !== projectAgent) add("warn", "sandbox.project", "The project agent is now the default agent's alias: re-run the installer with --project-agent default", `MINDSTONE_PROJECT_AGENT is ${projectAgent}, which routing.defaultAgentId names now; until the installer runs again, no agent works in the project folder (${projectDir})`);
  else if (projectAgent && input.config && !configuredAgentIds(input.config).includes(sandboxAgentName(input.config, projectAgent))) add("warn", "sandbox.project", `MINDSTONE_PROJECT_AGENT names ${projectAgent}, which isn't a configured agent: no agent works in the project folder`, projectDir || undefined);
  else if (projectDir && projectAgent) {
    const id = projectSandboxId(env, input.config) as string;
    if (input.live && input.config?.sandbox?.enabled !== true) {
      add("info", "sandbox.project", `Shell tools aren't In the sandbox, so ${projectAgent}'s sandbox wasn't started to ask it`, "--sandbox-live asks only while shell tools are In the sandbox");
    } else if (input.live) {
      try {
        const endpoint = await input.live.ensure(id);
        const result = await sandboxProjectDoctorResult({ MINDSTONE_SANDBOX_TOKEN_FILE: join(input.runtimeDir, "sandbox-tokens", id), MINDSTONE_SANDBOX_URL: endpoint.url }, { fetchImpl: input.fetchImpl });
        const mounted = result?.ok === true && result.project !== null && result.mounted && result.gitReadOnly && !result.problem;
        add(mounted ? "pass" : "fail", "sandbox.project", mounted ? `${projectAgent}'s sandbox has the project folder mounted (asked live)` : `${projectAgent}'s sandbox doesn't have the project folder as the installer mounts it (asked live)`, result?.ok === false ? result.error : projectDir);
      } catch (error) {
        add("fail", "sandbox.project", `${projectAgent}'s sandbox couldn't be asked (live)`, error instanceof Error ? error.message.slice(0, 200) : "error");
      }
    } else {
      const last = state.lastEnsure?.[id];
      if (!last) add("info", "sandbox.project", `${projectAgent} works in the project folder; its sandbox hasn't started yet`, "mindstone doctor --sandbox-live asks it (and starts it)");
      else if (last.outcome === "ok") add("info", "sandbox.project", `${projectAgent}'s sandbox last started fine, at ${last.at}`, "mindstone doctor --sandbox-live asks it for the folder (and starts it)");
      else add("warn", "sandbox.project", `${projectAgent}'s sandbox last failed to start (${last.outcome})`, last.detail);
    }
  }

  // DR4: R28.
  inbound();
  return { installed: true, checks };
}
