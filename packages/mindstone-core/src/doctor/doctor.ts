import { webSearchSecretName, webToolsSettings } from "../tools/web-config.js";
import { kbSearchSettings } from "../tools/kb-search-config.js";
import { todoSettings } from "../tools/todo.js";
import { execFileSync } from "node:child_process";
import { gatewayCredentialFiles, nonConformingSecretNames } from "../security/secret-names.js";
import { STORED_SECRET_OWNER_RULE, WEB_SEARCH_KEY_ADDRESS, caseVariantSecretNames, connectorSecretRefusal, describeSecretOwner, findCrossOwnerSecretCopies, readSecretRecords, shownInMessage, storedSecretAddressRefusal, readSecretOwnerRecords, secretOwnerFix, secretOwnerRecordsPath, storedSecretOwner, storedSecretUseRefusal, storedSecretValueIndex } from "../security/secret-owners.js";
import { readMcpRegistry } from "../mcp/registry.js";
import { resolveConnectorSecretPath } from "../channels/credentials.js";
import { teamsAdminListStatus } from "../channels/teams-admin-list.js";
import { configIdIssues } from "../security/config-ids.js";
import { readRemovedAgentsRecord, removedAgentsPath } from "../config/removed-agents.js";
import { consoleIdentityConfigIssues, consoleIdentityEnforced, consoleIdentityKeyEntries, consoleIdentityKeyId, consoleIdentityLockedOut, consoleIdentityMisnamedBlocks, consoleIdentityPrivateKeyPlaces, consoleIdentityRawKey, consoleIdentitySet, namesUserConsoleSession } from "../security/console-identity.js";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { clientCertificateConfigured, clientKeyOwnerProblem, loadClientCertificate } from "../channels/client-certificate.js";
import { join, resolve as resolvePath } from "node:path";
import { resolveContextManagementPolicy } from "../context/index.js";
import { loadConfiguredIdentities } from "../identity/index.js";
import { getCurrentHandoffStatus } from "../lifecycle/index.js";
import { displayEmbeddingUrl, hostSetOllamaEmbeddingAddress, openAiEmbeddingAddressElsewhere, OPENAI_BASE_URL_NOT_READ, discoverFileMemoryDocuments, getSqliteMemoryIndexStats, isAutoRecallEnabled, maintainSqliteMemoryIndex, memoryLearningSettings, decisionModelSettings, sqliteMemoryIndexCoverage, recallCheckSettings, recallCheckOn, recallCheckFraming, RECALL_CHECK_BUDGET_MS, experientialWeightingSettings, experientialWeightingOn, experientialStateProblem } from "../memory/index.js";
import { runtimePathsFromEnv } from "../paths/runtime.js";
import { USER_AGENT_ID_PREFIX, agentIdCaseTwins, multiUserEnabled, multiUserMigrationMarkerPath, readMultiUserMigrationMarker, readUserAgentIndex, reservedConfigAgentIdCount } from "../paths/agent.js";
import { unlistedUserAgentFolders } from "../paths/user-agent-index.js";
import { agentFolderIn } from "../paths/agent-folder.js";
import { resolveDefaultSessionKey } from "../routing/session.js";
import { SETUP_INCOMPLETE_FIX, isSetupIncomplete } from "../routing/setup-incomplete.js";
import { discoverMindStonePersonas, loadMindStonePersona, personaFolderCaseMismatch, personaFolderNameForMessage, personasDirFromConfig } from "../persona/index.js";
import { buildMindStoneSkillsPrompt, checkSkillFilesMirrorRoot, discoverMindStoneSkills, readDisabledMindStoneSkills, skillsDirFromConfig, skillsLoadOnDemand } from "../skills/index.js";
import { KB_REEMBED_LIMITS, USER_AGENT_KB_DOCTOR_LIMIT, discoverMindStoneKnowledgebases, knowledgebasesDirFromConfig, userAgentKnowledgebaseVectorCounts } from "../knowledgebase/index.js";
import { memoryEmbeddingSpec, resolveMemoryEmbeddingProviderConfig } from "../memory/embedding.js";
import { harnessVersion, verifyPack } from "../packs/lifecycle.js";
import { installedPackDir, listInstalledPackIds, listStaleStaging, packPathsFromConfig, readPackLock, readReceipt, readTrustStore } from "../packs/store.js";
import { satisfiesRange } from "../packs/semver.js";
import type { PackManifest } from "../packs/types.js";
import {
  connectorAccessPolicyFromChannelConfig,
  connectorOwnerChannels,
  connectorOwnerSenders,
  connectorToolChannels,
  connectorToolSenders,
  configuredConnectorIds,
  evaluateConnectorAccess,
  getConnectorVisibilityStatuses,
} from "../channels/index.js";
import { getIsolatedModelsStatus, providerKeyFix, providerKeyRule } from "../provider/local-models.js";
import { PROVIDER_KEY_SOURCES_ENV, findPinnedKeySourceRefusals, findRefusedKeySources, findStoredCredentialCopies, printableKeySourceText, providerKeySourcesAllowed } from "../provider/key-sources.js";
import { ANTHROPIC_SIGN_IN_AS_KEY_WARNING, ANTHROPIC_SIGN_IN_ENV_UNUSED_WARNING, ANTHROPIC_SIGN_IN_ENV_WARNING, ANTHROPIC_SIGN_IN_WARNING, anthropicSignInStored, anthropicSignInTokenInEnv, anthropicSignInTokenInEnvIsUsed, anthropicSignInTokenStoredAsKey, anthropicStoredKeyUnresolved, anthropicStoredKeyUnresolvedWarning } from "../provider/subscription-sign-in.js";
import { getMindStoneGatewayStatus } from "../status/gateway.js";
import { PI_ENABLEABLE_BUILTIN_TOOL_NAMES, enabledPiBuiltinTools, getPiSessionSafetyStatus } from "../status/pi-session-safety.js";
import { shellToolsView } from "../status/shell-tools.js";
import { getMindStoneWebChatStatus } from "../status/webchat.js";
import { CONFIG_NOT_AN_OBJECT, loadMindStoneConfig, resolveConfigPath } from "../config/load.js";
import { agentDescriptionProblem } from "../config/agent-description.js";
import { agentDelegationIssues } from "../config/agent-entry.js";
import type { MindStoneConfig } from "../config/types.js";
import { classificationDoctorChecks } from "../classification/doctor.js";
import { MCP_STACK_URLS_ENV, mcpStackUrlList, mcpStackUrlListRefusal } from "../mcp/address.js";
import { isAgentModelAlias, resolveAgentModelId } from "../chat/run.js";
import { modelAllowed, modelAllowlist } from "../config/model-allowlist.js";
import type { MindStoneDoctorCheck, MindStoneDoctorReport, MindStoneDoctorSeverity } from "./types.js";
import { agentFileProblems } from "../identity/agent-file.js";
import { ENV_LOCAL_MAX_BYTES, envLocalExportStatus } from "./env-local.js";

/** Line numbers as text: "3", "3 and 7", "3, 7 and 9". */
function lineList(lines: number[]): string {
  return lines.length < 2 ? lines.join("") : `${lines.slice(0, -1).join(", ")} and ${lines[lines.length - 1]}`;
}

/**
 * Connectors that deliver every turn as a channel or thread turn, never as
 * "direct" (Synapse maps its dm channels to channel turns too). Their owner
 * turns come only from channels.<id>.ownerChannels.
 */
const CHANNEL_ONLY_CONNECTORS = new Set(["synapse"]);

export type MindStoneDoctorProviderDiscovery = {
  providerCount?: number;
  modelCount?: number;
  error?: string;
};

export type MindStoneDoctorEmbeddingProbe = {
  providerId: string;
  model: string;
  baseUrl: string;
  dimensions?: number;
  error?: string;
};

export type MindStoneDoctorOptions = {
  env?: NodeJS.ProcessEnv;
  /** The owner lookup for the Teams certificate's key file and the data folder (#480); tests pass their own. */
  fileOwner?: (path: string) => { uid: number };
  /** Running in a Docker container; defaults to whether /.dockerenv exists (#242). */
  inContainer?: boolean;
  providerDiscovery?: MindStoneDoctorProviderDiscovery;
  embeddingProbe?: MindStoneDoctorEmbeddingProbe;
  /**
   * A live check of `routing.backgroundDecisionModel` (#317 phase 2), made by the caller: whether the
   * decision model is refused, whether it answers on /v1/systemone, and the writer. With no decision model
   * set, `suggestion` names a tev1 tag the Ollama provider lists.
   */
  learningProbe?: { ok: boolean; error?: string; latencyMs?: number; writer?: { ok: boolean; detail: string }; refused?: boolean; fix?: string; calibrated?: false; suggestion?: string; suggestionNeedsProvider?: boolean; notChecked?: boolean; fromGateway?: boolean };
  /** The file whose presence says this process runs in a container. Defaults to `/.dockerenv`; tests pass their own. */
  containerMarkerPath?: string;
  /**
   * Stack-address results the caller already has, by host (from `stackAddressDoctorResult`). The
   * gateway passes them so its doctor endpoint never waits on a child process; without them, the
   * doctor runs the check in one (the CLI, the TUI).
   */
  stackAddressResults?: Record<string, StackAddressDoctorResult>;
  /**
   * The web search provider, asked once by the caller (#342): whether it answered a sample search.
   * The gateway's doctor passes it; the CLI can't read the gateway's stored secrets, so it doesn't.
   */
  webSearchProbe?: { ok: boolean; error?: string; results?: number };
  /**
   * Whether a value is one of the gateway's own credentials (GHSA-95v5-rhf2-g45c). The gateway's doctor
   * passes it, so a provider value reading a variable that holds one is flagged too; the CLI can't
   * read the gateway's credentials, so it flags gateway credential variables by name only.
   */
  holdsGatewayCredential?: (value: string) => boolean;
  /** MCP servers whose stored token holds a gateway credential (the gateway's doctor checks them with its own guards). */
  mcpStoredSecretRefusals?: string[];
  /**
   * What the sandbox says about the project folder (#613), from `sandboxProjectDoctorResult`, asked by the caller
   * (the gateway's doctor and the CLI's). Without it, a project folder set in the environment is reported as not checked.
   */
  sandboxProjectResult?: SandboxProjectDoctorResult;
  /**
   * What the sandbox says about Godot (#656), from `sandboxGodotDoctorResult`, asked by the caller (the gateway's
   * doctor and the CLI's). Without it there is no sandbox.godot line.
   */
  sandboxGodotResult?: SandboxGodotDoctorResult;
};

/**
 * Whether the folder mounted in the sandbox isn't the one the installer approved (#613): RECORDED is
 * MINDSTONE_PROJECT_ID, "<engine class>:<device>:<inode>". Compared on a native Linux engine only, where a bind mount
 * shows the host's own numbers; a VM's file sharing shows its own.
 */
function projectMoved(recorded: string | undefined, result: { dev?: string; ino?: string }): boolean {
  const match = /^native-linux:([0-9]+):([0-9]+)$/.exec((recorded ?? "").trim());
  if (!match || result.dev === undefined || result.ino === undefined) return false;
  return match[1] !== result.dev || match[2] !== result.ino;
}

/**
 * A hook in the project folder's .git/hooks that runs files the agent can edit (#613): MANAGER names what runs them (a
 * hook manager, npm or make, or "hook"), HOOKS the names in .git/hooks, FILE what they run (the file listing the commands,
 * a file in the folder, or the hook itself). NOTICE says so in a sentence.
 */
export type SandboxHookManager = { manager: string; hooks: string[]; file: string; notice: string };

/**
 * The sandbox's answer about the project folder (#613): POST /v1/project on its exec server. Container paths only.
 * hookManagers: the hook managers in .git/hooks ([] for none), null when .git/hooks can't be read, absent from a sandbox
 * that doesn't report them.
 */
export type SandboxProjectDoctorResult =
  | { ok: true; project: string | null; mounted: boolean; gitReadOnly: boolean; uid?: number; gid?: number; problem?: string; dev?: string; ino?: string; hookManagers?: SandboxHookManager[] | null }
  | { ok: false; error: string };

/** The sandbox's hookManagers, as this doctor reads them: a list of well-formed entries, or null (also for any other). */
function readHookManagers(value: unknown): SandboxHookManager[] | null {
  if (!Array.isArray(value) || value.length > 32) return null;
  const read: SandboxHookManager[] = [];
  for (const entry of value) {
    const { manager, hooks, file, notice } = (entry ?? {}) as Record<string, unknown>;
    if (typeof manager !== "string" || typeof file !== "string" || typeof notice !== "string" || !Array.isArray(hooks) || !hooks.every((hook) => typeof hook === "string")) return null;
    read.push({ manager: manager.slice(0, 40), hooks: (hooks as string[]).slice(0, 32).map((hook) => hook.slice(0, 40)), file: file.slice(0, 300), notice: notice.slice(0, 600) });
  }
  return read;
}

/**
 * Asks the sandbox's exec server about the project folder (#613), without throwing, within timeoutMs. Undefined when
 * this install has no sandbox (MINDSTONE_SANDBOX_TOKEN_FILE isn't set: a native install). The sandbox is reached only
 * on the gateway's own network, as the sandbox tools reach it.
 */
export async function sandboxProjectDoctorResult(env: NodeJS.ProcessEnv = process.env, options: { fetchImpl?: typeof fetch; timeoutMs?: number } = {}): Promise<SandboxProjectDoctorResult | undefined> {
  const tokenFile = env.MINDSTONE_SANDBOX_TOKEN_FILE || "";
  if (!tokenFile) return undefined;
  let token: string;
  try {
    token = readFileSync(tokenFile, "utf8").trim();
  } catch (error) {
    return { ok: false, error: `the sandbox's token can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})` };
  }
  const base = (env.MINDSTONE_SANDBOX_URL || "http://sandbox:8080").replace(/\/$/, "");
  try {
    const { createStackFetch } = await import("../security/stack-address.js");
    const doFetch = options.fetchImpl ?? createStackFetch({ label: "sandbox", log: () => {} });
    const response = await doFetch(`${base}/v1/project`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: "{}",
      redirect: "error",
      signal: AbortSignal.timeout(options.timeoutMs ?? 3000),
    });
    if (response.status === 404) return { ok: false, error: "the sandbox's exec server is older than project folders (no /v1/project)" };
    if (!response.ok) return { ok: false, error: `the sandbox answered HTTP ${response.status}` };
    const body = (await response.json()) as Record<string, unknown>;
    if (body.project !== null && typeof body.project !== "string") return { ok: false, error: "the sandbox's answer isn't one this doctor reads" };
    return {
      ok: true,
      project: body.project as string | null,
      mounted: body.mounted === true,
      gitReadOnly: body.gitReadOnly === true,
      ...(typeof body.uid === "number" ? { uid: body.uid } : {}),
      ...(typeof body.gid === "number" ? { gid: body.gid } : {}),
      ...(typeof body.problem === "string" ? { problem: body.problem.slice(0, 300) } : {}),
      ...(typeof body.dev === "string" && /^[0-9]{1,24}$/.test(body.dev) ? { dev: body.dev } : {}),
      ...(typeof body.ino === "string" && /^[0-9]{1,24}$/.test(body.ino) ? { ino: body.ino } : {}),
      ...("hookManagers" in body ? { hookManagers: readHookManagers(body.hookManagers) } : {}),
    };
  } catch (error) {
    return { ok: false, error: `the sandbox can't be reached (${error instanceof Error ? error.message : String(error)})` };
  }
}

/**
 * The sandbox's answer about Godot (#656): the image's own `godot --version` run in it through its exec server.
 * version is the line that reads as a Godot version, or null when the image has no Godot (the command's sentinel, exit
 * 127). Anything else (a refusal such as ENOPROJECT, a sandbox that doesn't answer, a timeout, a broken link, another
 * exit) couldn't be checked, and says why: it isn't read as "no Godot".
 */
export type SandboxGodotDoctorResult = { ok: true; version: string | null } | { ok: false; error: string };

/**
 * The image's Godot: sandbox/install-godot.sh's link (LINK_PATH there), on the sandbox's read-only root. The doctor runs
 * it by this path, with no PATH lookup, so a `godot` the agent puts in its home folder or npm's bin isn't the one run or
 * reported (scripts/check-install-godot-parity.mjs holds the two paths equal).
 */
export const SANDBOX_GODOT_LINK = "/usr/local/bin/godot";
/** What the command prints, with exit 127, when the image has no Godot at that path (no link, not a broken one). */
export const SANDBOX_GODOT_NONE = "MINDSTONE_NO_GODOT";
/** The fixed command the doctor runs in the sandbox, from /tmp, and how long it may take there (seconds). */
export const SANDBOX_GODOT_COMMAND = `if [ -e ${SANDBOX_GODOT_LINK} ] || [ -L ${SANDBOX_GODOT_LINK} ]; then exec ${SANDBOX_GODOT_LINK} --version; fi; echo ${SANDBOX_GODOT_NONE}; exit 127`;
/** How the command is named in what the doctor says. */
export const SANDBOX_GODOT_LABEL = "godot --version";
export const SANDBOX_GODOT_COMMAND_SECONDS = 10;
/** How long the doctor waits for the sandbox's whole answer (milliseconds). */
export const SANDBOX_GODOT_TIMEOUT_MS = 15_000;
const GODOT_VERSION_LINE = /^[0-9]+\.[0-9]+(?:\.[0-9]+)?\.[A-Za-z0-9_.-]+$/;

/**
 * Asks the sandbox which Godot it has (#656), without throwing, within timeoutMs (the command itself within
 * commandSeconds). Undefined when this install has no sandbox (MINDSTONE_SANDBOX_TOKEN_FILE isn't set: a native
 * install). The sandbox is reached only on the gateway's own network, as the sandbox tools reach it.
 */
export async function sandboxGodotDoctorResult(
  env: NodeJS.ProcessEnv = process.env,
  options: { fetchImpl?: typeof fetch; timeoutMs?: number; commandSeconds?: number } = {},
): Promise<SandboxGodotDoctorResult | undefined> {
  const tokenFile = env.MINDSTONE_SANDBOX_TOKEN_FILE || "";
  if (!tokenFile) return undefined;
  let token: string;
  try {
    token = readFileSync(tokenFile, "utf8").trim();
  } catch (error) {
    return { ok: false, error: `the sandbox's token can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})` };
  }
  const base = (env.MINDSTONE_SANDBOX_URL || "http://sandbox:8080").replace(/\/$/, "");
  const timeoutMs = options.timeoutMs ?? SANDBOX_GODOT_TIMEOUT_MS;
  try {
    const { createStackFetch } = await import("../security/stack-address.js");
    const doFetch = options.fetchImpl ?? createStackFetch({ label: "sandbox", log: () => {} });
    const response = await doFetch(`${base}/v1/exec`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify({ command: SANDBOX_GODOT_COMMAND, cwd: "/tmp", timeoutSeconds: options.commandSeconds ?? SANDBOX_GODOT_COMMAND_SECONDS }),
      redirect: "error",
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (!response.ok) {
      let code = "";
      try {
        const body = (await response.json()) as Record<string, unknown>;
        if (typeof body.code === "string" && /^[A-Z_]{1,40}$/.test(body.code)) code = `, ${body.code}`;
      } catch {
        // No JSON body: the status says enough.
      }
      return { ok: false, error: `the sandbox refused ${SANDBOX_GODOT_LABEL} (HTTP ${response.status}${code})` };
    }
    let output = "";
    let exit: number | undefined;
    let timedOut: number | undefined;
    let failure: string | undefined;
    for (const line of (await response.text()).split("\n")) {
      if (!line.trim()) continue;
      let message: Record<string, unknown>;
      try {
        message = JSON.parse(line) as Record<string, unknown>;
      } catch {
        return { ok: false, error: "the sandbox's answer isn't one this doctor reads" };
      }
      if (typeof message.o === "string") output += Buffer.from(message.o, "base64").toString("utf8");
      else if (typeof message.exit === "number") exit = message.exit;
      else if (message.timeout !== undefined) timedOut = Number(message.timeout);
      else if (typeof message.error === "string") failure = message.error.slice(0, 200);
    }
    if (timedOut !== undefined) return { ok: false, error: `${SANDBOX_GODOT_LABEL} didn't finish within ${timedOut} s in the sandbox` };
    if (failure !== undefined) return { ok: false, error: `the sandbox couldn't run ${SANDBOX_GODOT_LABEL} (${failure})` };
    // None is only the command's own sentinel with exit 127: a broken link (exit 127, "No such file or directory") or
    // any other text with exit 127 couldn't be checked.
    if (exit === 127 && output.trim() === SANDBOX_GODOT_NONE) return { ok: true, version: null };
    if (exit === 0) {
      const version = output.split(/\r?\n/).map((line) => line.trim()).find((line) => line.length <= 80 && GODOT_VERSION_LINE.test(line));
      if (version) return { ok: true, version };
      return { ok: false, error: `${SANDBOX_GODOT_LABEL} printed no version this doctor reads` };
    }
    return { ok: false, error: exit === undefined ? `the sandbox's answer ended before ${SANDBOX_GODOT_LABEL} did` : `${SANDBOX_GODOT_LABEL} exited ${exit} in the sandbox` };
  } catch (error) {
    const name = error instanceof Error ? error.name : "";
    if (name === "TimeoutError" || name === "AbortError") return { ok: false, error: `the sandbox didn't answer within ${timeoutMs / 1000} s` };
    return { ok: false, error: `the sandbox can't be reached (${error instanceof Error ? error.message : String(error)})` };
  }
}

export type StackAddressDoctorResult = { ok: boolean; address?: string; message?: string; off?: boolean };

/** The stack-address check's outcome for the doctor, without throwing. For callers that can wait. */
export async function stackAddressDoctorResult(host: string, label: string, timeoutMs = 3000): Promise<StackAddressDoctorResult> {
  const { checkStackAddress } = await import("../security/stack-address.js");
  const timeout = new Promise<StackAddressDoctorResult>((resolve) => setTimeout(() => resolve({ ok: false, message: `the ${label} address didn't resolve within ${timeoutMs / 1000} s` }), timeoutMs).unref());
  const check = checkStackAddress(host, { label, log: () => {} }).then(
    (result): StackAddressDoctorResult => ({ ok: true, address: result.address }),
    (error): StackAddressDoctorResult => ({ ok: false, message: String((error as Error)?.message), off: (error as { code?: string })?.code === "stack_address" && /off the stack network/.test(String((error as Error)?.message)) }),
  );
  return Promise.race([check, timeout]);
}

/** The hosts of the stack addresses the doctor checks with this config and environment. */
export function stackAddressDoctorHosts(options: MindStoneDoctorOptions = {}): Array<{ host: string; label: string }> {
  const env = options.env ?? process.env;
  const out: Array<{ host: string; label: string }> = [];
  const add = (url: string | undefined, label: string) => {
    if (!url) return;
    try {
      const parsed = new URL(url);
      if (parsed.protocol === "http:") out.push({ host: parsed.hostname, label });
    } catch {
      // The doctor reports a bad URL itself.
    }
  };
  add(env.MINDSTONE_SANDBOX_URL || "http://sandbox:8080", "sandbox");
  add(env.MINDSTONE_DECKS_MCP_URL, "deck service");
  for (const host of stackMcpHosts(env)) add(`http://${host}/`, `stack MCP service ${host}`);
  return out;
}

/** The hosts of the usable MINDSTONE_STACK_MCP_URLS entries, each once, in list order. */
function stackMcpHosts(env: NodeJS.ProcessEnv): string[] {
  return [...new Set(mcpStackUrlList(env).addresses.map((entry) => entry.url.hostname))];
}

/** What the doctor shows of a bad list entry: nothing of its text, not even its length. */
const STACK_ENTRY_NOT_SHOWN = "nothing from the list is printed: its commas can cut a credential into pieces, and any of them may be part of a secret";

/**
 * The stack-address check (security/stack-address.ts) for a stack service's address, run now. The
 * doctor is synchronous and a name lookup isn't, so it runs in a short child process; the host and
 * label reach it as environment values, never as code.
 */
function stackAddressCheck(
  checks: MindStoneDoctorCheck[],
  id: string,
  label: string,
  url: string,
  known?: Record<string, StackAddressDoctorResult>,
): void {
  const title = label.charAt(0).toUpperCase() + label.slice(1);
  let host: string;
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== "http:") throw new Error("not http");
    host = parsed.hostname;
  } catch {
    check(checks, "fail", id, `${title} address is not a plain http URL: refusing`, url);
    return;
  }
  const moduleUrl = new URL("../security/stack-address.js", import.meta.url);
  let result: StackAddressDoctorResult | undefined = known?.[host];
  if (!result && !existsSync(moduleUrl)) {
    // Run from the TypeScript source (no built module beside this one): nothing to run the check with.
    check(checks, "info", id, `${title} address not checked (the doctor is running from source)`, url);
    return;
  }
  const module = moduleUrl.href;
  const script = `import { checkStackAddress } from ${JSON.stringify(module)};
try { const r = await checkStackAddress(process.env.STACK_HOST, { label: process.env.STACK_LABEL, log: () => {} }); console.log(JSON.stringify({ ok: true, address: r.address })); }
catch (e) { console.log(JSON.stringify({ ok: false, message: String(e && e.message), off: e && e.code === "stack_address" && /off the stack network/.test(String(e.message)) })); }`;
  if (!result) try {
    const output = execFileSync(process.execPath, ["--input-type=module", "-e", script], {
      env: { PATH: process.env.PATH ?? "", STACK_HOST: host, STACK_LABEL: label },
      timeout: 4000,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
    result = JSON.parse(output.trim().split("\n").pop() ?? "");
  } catch {
    result = undefined;
  }
  if (!result) check(checks, "warn", id, `${title} address could not be checked`, url);
  else if (result.ok) check(checks, "pass", id, `${title} address is on the gateway's own network`, `${host} -> ${result.address}`);
  else if (result.off) check(checks, "fail", id, `${title} address resolves off the stack network: refusing`, `${host}: calls to it are refused`);
  else check(checks, "warn", id, `${title} address doesn't resolve now`, result.message ?? host);
}

function check(
  checks: MindStoneDoctorCheck[],
  severity: MindStoneDoctorSeverity,
  id: string,
  title: string,
  detail?: string,
): void {
  checks.push({ id, severity, title, detail });
}

function configuredAgentId(config: MindStoneConfig | undefined): string {
  return config?.routing?.defaultAgentId?.trim() || "default";
}

function summarize(checks: MindStoneDoctorCheck[]): MindStoneDoctorReport["summary"] {
  return {
    pass: checks.filter((entry) => entry.severity === "pass").length,
    warn: checks.filter((entry) => entry.severity === "warn").length,
    fail: checks.filter((entry) => entry.severity === "fail").length,
    info: checks.filter((entry) => entry.severity === "info").length,
  };
}

function formatBytes(bytes: number): string {
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MiB`;
  if (bytes >= 1024) return `${(bytes / 1024).toFixed(1)} KiB`;
  return `${bytes} B`;
}

export function getMindStoneDoctorReport(options: MindStoneDoctorOptions = {}): MindStoneDoctorReport {
  const env = options.env ?? process.env;
  const paths = runtimePathsFromEnv(env);
  const configPath = resolveConfigPath(env, paths);
  const loadedConfig = loadMindStoneConfig(configPath);
  const checks: MindStoneDoctorCheck[] = [];

  check(checks, existsSync(paths.runtimeDir) ? "pass" : "fail", "runtime.dir", "Runtime directory exists", paths.runtimeDir);
  // env.local as the two loaders read it (#641): the launchd service and the bare `mindstone` command load every
  // assignment; scripts/env.sh exports only `export` lines and names already exported. LINE NUMBERS ONLY: nothing
  // read from the file (no name, no value) is ever put in a check. The path and error codes are ours. No env.local:
  // no line.
  {
    const envLocal = envLocalExportStatus(paths.runtimeDir);
    if (envLocal.state === "read") {
      const unexported = envLocal.unexportedLines;
      if (unexported.length > 0) {
        check(
          checks,
          "warn",
          "runtime.envLocal",
          unexported.length === 1
            ? `env.local line ${unexported[0]} looks like an assignment without export; add export at the start of that line`
            : `lines ${lineList(unexported)} of env.local look like assignments without export; add export at the start of each`,
          `${envLocal.path}: through scripts/env.sh (npm run mindstone, start-gateway.sh, the Docker entrypoint) a gateway gets such a variable only if its name is already exported, and never a hosted provider key unless MSA_ALLOW_HOST_PROVIDER_ENV=1 (docs/operations/ISOLATION.md)`,
        );
      } else if (envLocal.uncheckedFrom === undefined && envLocal.unclosedQuoteLine === undefined) {
        check(checks, "pass", "runtime.envLocal", `Every assignment in env.local starts with "export"`, envLocal.path);
      }
      if (envLocal.uncheckedFrom !== undefined) {
        check(
          checks,
          "warn",
          "runtime.envLocal.unchecked",
          envLocal.uncheckedReason === "declare"
            ? `env.local line ${envLocal.uncheckedFrom} uses declare, typeset or local, which the launchd service and the bare mindstone command skip; write it as export NAME=value. Lines before it may also need export, and lines after it are not checked.`
            : `env.local line ${envLocal.uncheckedFrom} onward not checked: the doctor doesn't read the shell syntax there. Lines before it may also need export; check every assignment in the file by hand.`,
          envLocal.path,
        );
      }
      if (envLocal.unclosedQuoteLine !== undefined) {
        check(
          checks,
          "warn",
          "runtime.envLocal.unclosed",
          `env.local line ${envLocal.unclosedQuoteLine} opens a quote that is never closed; bash stops there, so every scripts/env.sh start fails`,
          `Fix: close the quote in ${envLocal.path}`,
        );
      }
      const multiline = envLocal.multilineLines;
      if (multiline.length > 0) {
        check(
          checks,
          "warn",
          "runtime.envLocal.multiline",
          multiline.length === 1
            ? `env.local line ${multiline[0]} starts a value that spans lines; the launchd service and the bare mindstone command read only its first line`
            : `lines ${lineList(multiline)} of env.local start values that span lines; the launchd service and the bare mindstone command read only their first line`,
          `Fix: put each value on one line in ${envLocal.path}`,
        );
      }
      if (envLocal.crLines > 0) {
        check(
          checks,
          "warn",
          "runtime.envLocal.crlf",
          envLocal.crLines === 1
            ? "1 line of env.local ends in a carriage return (Windows line endings); under scripts/env.sh a value at the end of that line ends in a CR"
            : `${envLocal.crLines} lines of env.local end in a carriage return (Windows line endings); under scripts/env.sh a value at the end of such a line ends in a CR`,
          `Fix: save it with Unix (LF) line endings: ${envLocal.path}`,
        );
      }
      const spaces = envLocal.badSpaceLines;
      if (spaces.length > 0) {
        check(
          checks,
          "warn",
          "runtime.envLocal.spaces",
          `${spaces.length === 1 ? `env.local line ${spaces[0]} has` : `lines ${lineList(spaces)} of env.local have`} a character bash doesn't treat as a space; every scripts/env.sh start fails`,
          `Fix: replace it with a plain space or remove it (a byte order mark, a no-break space, a form feed, a carriage return) in ${envLocal.path}`,
        );
      }
    } else if (envLocal.state === "unreadable") {
      check(checks, "warn", "runtime.envLocal", "env.local can't be read as a file", `${envLocal.path}: ${envLocal.code}. Fix: make it a regular file the gateway's user can read, or remove it`);
    } else if (envLocal.state === "tooLarge") {
      check(checks, "warn", "runtime.envLocal", `env.local is over ${ENV_LOCAL_MAX_BYTES / 1024 / 1024} MiB, so the doctor doesn't read it`, `${envLocal.path}: ${envLocal.bytes} bytes`);
    }
  }
  check(checks, existsSync(paths.piAgentDir) ? "pass" : "fail", "pi.agentDir", "Isolated Pi agent directory exists", paths.piAgentDir);
  check(checks, existsSync(paths.piSessionDir) ? "pass" : "fail", "pi.sessionDir", "Isolated Pi session directory exists", paths.piSessionDir);
  check(checks, existsSync(paths.dataDir) ? "pass" : "fail", "mindstone.dataDir", "MindStone data directory exists", paths.dataDir);
  // Secrets stored before the name allow-list (#467): they still work for reads; a new write needs an allowed name.
  // Names only, never contents. The gateway's own credential files (gateway.auth, gateway.admin) aren't listed: the
  // secrets route never writes them under any name.
  {
    const odd = nonConformingSecretNames(`${paths.dataDir}/secrets`, gatewayCredentialFiles(loadedConfig.config, configPath));
    if (odd.length > 0) check(checks, "warn", "secrets.names", `${odd.length} stored secret name(s) the secrets route no longer writes: they still work, but a replacement needs a name ending in .secret`, odd.join(", "));
  }
  check(checks, existsSync(paths.transcriptDir) ? "pass" : "fail", "transcripts.dir", "Transcript directory exists", paths.transcriptDir);
  check(checks, existsSync(paths.vectorDir) ? "pass" : "warn", "vectors.dir", "Vector directory exists", paths.vectorDir);

  if (!loadedConfig.exists) {
    check(checks, "fail", "config.exists", "Config file exists", configPath);
    const summary = summarize(checks);
    return { ok: summary.fail === 0, checks, summary };
  }

  check(checks, "pass", "config.exists", "Config file exists", loadedConfig.path);
  if (loadedConfig.error) {
    check(checks, "fail", "config.parse", loadedConfig.error === CONFIG_NOT_AN_OBJECT ? "Config is a JSON object" : "Config parses as JSON", loadedConfig.error);
    const summary = summarize(checks);
    return { ok: summary.fail === 0, checks, summary };
  }
  check(checks, "pass", "config.parse", "Config parses as JSON");

  const config = loadedConfig.config;
  // Ids the code turns into folder names (GHSA-95v5-rhf2-g45c): the settings named, never their values.
  {
    const idIssues = configIdIssues(config);
    check(checks, idIssues.length ? "fail" : "pass", "config.ids", idIssues.length ? "An id setting isn't one folder name; fix it in the config file on the gateway host" : "Agent, persona and workflow ids are folder names", idIssues.length ? idIssues.join("; ") : undefined);
  }
  // Signed forwarded identity (#394): enforced with no usable Console key refuses every request that names a user.
  // On a stack, the installer writes MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS to gateway.env, empty when the Console it
  // built doesn't sign (an older Console): then the fix is to update the Console.
  const stackConsoleOlder = env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS === "";
  if (consoleIdentityLockedOut(config)) {
    check(checks, "fail", "identity.consoleKey", consoleIdentitySet(config)
      ? "gateway.consoleIdentity is set but holds no usable ed25519 public key (publicKeys: one or two ed25519:<base64> strings), so every Console request that names a user is refused. Fix it on the gateway host"
      : stackConsoleOlder
        ? "Users' agents are on (multiUser.enabled), but the Console in this stack is older than signed identity, so no Console key is configured and every Console request that names a user is refused. Update the Console (run the installer with a Console release that signs), or turn multiUser.enabled off"
        : "Users' agents are on (multiUser.enabled), but no Console public key is configured (gateway.consoleIdentity.publicKeys), so every Console request that names a user is refused. Update the Console to a release that signs and configure its key on the gateway host, or turn multiUser.enabled off");
  } else if (consoleIdentityEnforced(config)) {
    const keyIds = [...new Set(consoleIdentityKeyEntries(config).map(consoleIdentityRawKey).filter((raw): raw is Buffer => raw !== undefined).map(consoleIdentityKeyId))];
    check(checks, "pass", "identity.consoleKey", `Signed identity is enforced with ${keyIds.length} Console key${keyIds.length === 1 ? "" : "s"}`, `key id${keyIds.length === 1 ? "" : "s"}: ${keyIds.join(", ")}`);
  } else {
    // No warning (no key and Users' agents off): forwarded identity is trusted as before signed identity.
    check(checks, "pass", "identity.consoleKey", stackConsoleOlder
      ? "Signed identity isn't enforced: the Console in this stack is older than signed identity. Update the Console (run the installer with a Console release that signs) and the installer sets up its key"
      : "Signed identity isn't enforced: no Console key is configured and Users' agents are off, so the identity the Console forwards is trusted as before");
  }
  // Every stored key entry must be a public key; never the Console's private key (#394). Named by place, never value.
  {
    const entryIssues = consoleIdentitySet(config) ? consoleIdentityConfigIssues(config) : [];
    if (entryIssues.length) check(checks, "fail", "identity.consoleKey.entries", "gateway.consoleIdentity holds something that isn't an ed25519 public key (never put the Console's private key here). Fix it on the gateway host", entryIssues.join("; "));
    const privatePlaces = consoleIdentityPrivateKeyPlaces(config);
    if (privatePlaces.length) check(checks, "fail", "identity.consoleKey.private", "A private key is stored under gateway.consoleIdentity; the gateway never needs one. Remove it on the gateway host", privatePlaces.join("; "));
    const misnamed = consoleIdentityMisnamedBlocks(config);
    if (misnamed.length) check(checks, "warn", "identity.consoleKey.name", "A setting named like the Console's key isn't read: only gateway.consoleIdentity is", misnamed.join(", "));
  }
  // Admin surfaces must not serve Users' chats (#394): a stored default session that names one is ignored where
  // signed identity is enforced, and said here.
  {
    const storedDefault: unknown = config?.session?.defaultSessionKey;
    if (consoleIdentityEnforced(config) && namesUserConsoleSession(typeof storedDefault === "string" ? storedDefault.trim() : storedDefault)) {
      check(checks, "fail", "session.defaultSessionKey", "session.defaultSessionKey names a User's Console conversation, so it is ignored and turns without a session use the agent's main session. Set it to the agent's main session on the gateway host");
    }
  }
  // Users' agents (#391): the prefix kept for their ids, the agent index and the migration marker.
  {
    // The record of removed agents (#675): one that can't be read means removed agents answer as unknown ones. The
    // path only, never what the file holds.
    const removedRecord = readRemovedAgentsRecord(paths.dataDir);
    if (!removedRecord.ok) check(checks, "warn", "agents.removedRecord", "The record of removed agents can't be read, so a chat that still names a removed agent is answered as for an unknown agent. Fix: remove the file or restore it from a backup", removedAgentsPath(paths.dataDir));
    // Agent ids that differ only in letter case (#674): on a disk that ignores case they share one folder.
    const twins = agentIdCaseTwins(config);
    if (twins.length > 0) check(checks, "warn", "config.agentIds.caseTwins", `Agent ids that differ only in letter case share one folder on a disk that ignores case: ${twins.map(([a, b]) => `"${a}" and "${b}"`).join("; ")}. The Agents page won't rename or remove either; rename one on the gateway host`);
    const reserved = reservedConfigAgentIdCount(config);
    const on = multiUserEnabled(config);
    if (reserved > 0 && !on) check(checks, "warn", "config.agentIds.reserved", `${reserved} agent id(s) in the config (keys of agents, or routing.defaultAgentId) start with "${USER_AGENT_ID_PREFIX}" in some case, which is kept for Users' agents: they still work as configured agents, but rename them on the gateway host before turning multiUser on`);
    if (reserved > 0 && on) check(checks, "fail", "config.agentIds.reserved", `${reserved} agent id(s) in the config (keys of agents, or routing.defaultAgentId) start with "${USER_AGENT_ID_PREFIX}" in some case: with multiUser on none of them runs (the prefix, in any case, means a User's agent), and on a case-insensitive disk each one's folder is a User agent's; rename them on the gateway host`);
    // Off, the agent index isn't opened at all (as at run time).
    const index = on ? readUserAgentIndex(paths.dataDir) : undefined;
    if (!index) {
      check(checks, "pass", "multiUser.agents", "Users' agents are off (multiUser.enabled); the agent index isn't read");
    } else if (!index.exists) {
      check(checks, "pass", "multiUser.agents", "Users' agents are on; no User agent is listed yet");
    } else {
      check(
        checks,
        index.problems.length ? "warn" : "pass",
        "multiUser.agents",
        index.problems.length ? `The agent index has ${index.problems.length} problem(s); the entries named aren't used` : `Users' agents are on; ${index.agents.length} User agent(s) listed`,
        index.problems.length ? index.problems.map((problem) => `${problem.place}: ${problem.reason}`).join("; ") : undefined,
      );
    }
    // A User agent's folder that the index doesn't list (#391): left by a removal that couldn't finish, or by a turn that
    // resolved its store just before its agent was removed. Its data stays on disk until the Admin removes it.
    if (index) {
      const unlisted = unlistedUserAgentFolders(paths.dataDir, new Set(index.agents.map((agent) => agent.id)));
      if (unlisted.length) check(checks, "warn", "multiUser.unlistedFolders", `${unlisted.length} folder(s) under the agents folder have a User agent's id but no agent in the index (left by a removal); remove them on the gateway host once nothing needs them`, unlisted.join(", "));
      // A User agent (listed, or one whose removal hasn't finished) whose name the agents folder holds only in another
      // case or spelling (agentFolder's "case_twin"): its store is refused and its removal can't finish until that
      // entry is moved, and nothing else says so.
      const agentsDir = join(paths.dataDir, "agents");
      let names: string[] | undefined;
      try { names = readdirSync(agentsDir); } catch { names = undefined; }
      const twins = names === undefined ? [] : [...new Set([...index.agents.map((agent) => agent.id), ...index.removing.map((entry) => entry.id)])].filter((id) => { const f = agentFolderIn(agentsDir, names!, id); return !f.ok && f.reason === "case_twin"; }).sort();
      if (twins.length) check(checks, "warn", "multiUser.caseTwins", `${twins.length} User agent(s) have an entry of the same name in another case or spelling in the agents folder, so they can't be used or removed; move that entry on the gateway host`, twins.join(", "));
    }
    // A smoke test's pause for User agent turns (gateway store-work.ts) must never be set on a real install.
    if (env.MINDSTONE_TEST_TURN_PAUSE_FILE) check(checks, "fail", "multiUser.testTurnPause", "MINDSTONE_TEST_TURN_PAUSE_FILE is set in the environment this doctor runs in: a test setting that pauses Users' agents' turns; unset it on the gateway host (the gateway says so in its log at start when it is set in its own environment)");
    // The switch smoke's pause inside a turn-on's migration (#555, core multi-user/switch.ts): never on a real install.
    if (env.MINDSTONE_TEST_USERS_AGENTS_PAUSE_FILE) check(checks, "fail", "multiUser.testSwitchPause", "MINDSTONE_TEST_USERS_AGENTS_PAUSE_FILE is set in the environment this doctor runs in: a test setting that pauses turning Users' agents on; unset it on the gateway host");
    // Who a request is for (#394): with Users' agents on, signed identity is enforced, and the user a request names is
    // the one the Console signed. That holds only with a usable Console public key; without one it can't be verified.
    if (on) {
      if (consoleIdentityEnforced(config) && !consoleIdentityLockedOut(config)) {
        check(checks, "pass", "multiUser.identity", "Users' agents are on, and the user a request names is verified: a Console request that names a user needs a valid signature");
      } else {
        check(checks, "fail", "multiUser.identity", "Users' agents are on, but the user a request names can't be verified: there is no usable Console public key (gateway.consoleIdentity.publicKeys). Update the Console to a release that signs and configure its key on the gateway host (the stack installer does both), or turn multiUser.enabled off");
      }
    }
    const marker = readMultiUserMigrationMarker(paths.dataDir);
    if (marker.state === "bad") check(checks, "fail", "multiUser.migration", "The multi-user migration marker can't be read", `${multiUserMigrationMarkerPath(paths.dataDir)}: ${marker.reason}`);
    else if (!on) check(checks, "pass", "multiUser.migration", "Users' agents are off; no migration is needed");
    else if (marker.state === "absent") check(checks, "warn", "multiUser.migration", "Users' agents are on, but the multi-user migration hasn't run on this install", multiUserMigrationMarkerPath(paths.dataDir));
    else check(checks, "pass", "multiUser.migration", `The multi-user migration marker is version ${marker.marker.version}`, Object.keys(marker.marker.steps).join(", ") || undefined);
  }
  // User agents' own Documents knowledge bases after an embedder change (#767): counts only, never an agent's id or
  // name (the Admin sees counts of Users' agents, never whose). The same list and reads as the gateway's re-embed.
  {
    const embedderConfig = resolveMemoryEmbeddingProviderConfig(config, env);
    if (!multiUserEnabled(config)) {
      check(checks, "pass", "knowledgebases.userAgents.vectors", "Users' agents are off; their Documents knowledge bases aren't checked");
    } else if (config?.knowledgebases?.recall?.enabled === false) {
      check(checks, "pass", "knowledgebases.userAgents.vectors", "Knowledge base recall is off (knowledgebases.recall.enabled); User agents' Documents knowledge bases aren't embedded again");
    } else if (!embedderConfig) {
      check(checks, "pass", "knowledgebases.userAgents.vectors", "No embedding model is configured; User agents' Documents knowledge bases use word match, so nothing needs embedding again");
    } else {
      const counts = userAgentKnowledgebaseVectorCounts(config, embedderConfig, { paths });
      const behind = counts.waiting + counts.gaveUp + counts.tooLarge + counts.unreadable;
      check(
        checks,
        behind > 0 ? "warn" : "pass",
        "knowledgebases.userAgents.vectors",
        `User agents' Documents knowledge bases: ${counts.listed} agent(s) listed; ${counts.current} current for ${memoryEmbeddingSpec(embedderConfig)}; ${counts.waiting} waiting to be embedded again; ${counts.gaveUp} given up after ${KB_REEMBED_LIMITS.maxFailures} failures; ${counts.tooLarge} too large to embed again (over ${KB_REEMBED_LIMITS.maxEntries} entries); ${counts.unreadable} can't be read; ${counts.noDocuments} with no Documents yet; ${counts.notEmbedded} not embedded for their current index${counts.notChecked > 0 ? `; ${counts.notChecked} more not checked (at most ${USER_AGENT_KB_DOCTOR_LIMIT} a run)` : ""}`,
        behind > 0
          ? "The gateway embeds a waiting one again after its agent's next chat, or the Admin's next chat. One given up is tried again after the Admin's retry for User agents' knowledge bases (POST /admin/user-agents/knowledgebases/reembed); one too large, or not embedded for its index, after its documents are indexed again; one that can't be read keeps word match until its files are fixed on the gateway host"
          : undefined,
      );
    }
  }
  const agentId = configuredAgentId(config);
  const agentConfig = config?.agents?.[agentId];
  if (!agentConfig) {
    check(checks, "fail", "agent.default", "Default agent is configured", `Missing agents.${agentId}`);
  } else {
    check(checks, "pass", "agent.default", "Default agent is configured", agentId);
  }

  for (const identity of loadConfiguredIdentities(loadedConfig)) {
    check(
      checks,
      identity.identityExists ? "pass" : "warn",
      `agent.${identity.agentId}.identity`,
      `Identity file exists for ${identity.agentId}`,
      identity.identityPath,
    );
    check(
      checks,
      identity.userExists ? "pass" : "warn",
      `agent.${identity.agentId}.user`,
      `User context file exists for ${identity.agentId}`,
      identity.userPath,
    );
    if (identity.error) {
      check(checks, "warn", `agent.${identity.agentId}.load`, `Identity loads for ${identity.agentId}`, identity.error);
    }
  }
  // Each agent's configured files as the one resolver judges them (#674, agentFileProblems): one refused (a folder in
  // agents/ spelled another way) is not used; one outside the agent's folder still loads, but no new agent gets it.
  {
    const byAgent = new Map<string, string[]>();
    for (const problem of agentFileProblems(config, loadedConfig.path)) byAgent.set(problem.agentId, [...(byAgent.get(problem.agentId) ?? []), problem.text]);
    for (const [agentId, texts] of byAgent) check(checks, "warn", `agent.${agentId}.files`, `Identity and user file paths for ${agentId}`, texts.join("; "));
  }

  const sessionMode = config?.session?.mode ?? "single";
  const defaultSessionKey = resolveDefaultSessionKey(config);
  if (sessionMode !== "single" && sessionMode !== "per_surface") {
    check(checks, "fail", "session.mode", "Session mode is valid", String(sessionMode));
  } else {
    check(checks, "pass", "session.mode", "Session mode is valid", sessionMode);
  }
  check(
    checks,
    defaultSessionKey ? "pass" : "fail",
    "session.defaultKey",
    "Default session key is configured",
    defaultSessionKey,
  );
  if (sessionMode === "single" && !defaultSessionKey.startsWith("agent:")) {
    check(checks, "warn", "session.sharedDefault", "Single-session default is not canonical MindStone shape", defaultSessionKey);
  }

  const gateway = getMindStoneGatewayStatus(config);
  check(checks, "pass", "gateway.endpoint", "Gateway endpoint is configured", gateway.baseUrl);
  check(
    checks,
    "pass",
    "gateway.auth",
    "Gateway auth configuration is summarized without secrets",
    `${gateway.auth.mode}; ${gateway.auth.source}`,
  );
  check(
    checks,
    gateway.http.chatCompletionsEnabled || gateway.http.responsesEnabled ? "pass" : "warn",
    "gateway.http",
    "At least one compatible Gateway HTTP API is enabled",
    `models=${gateway.http.modelsEnabled}, chatCompletions=${gateway.http.chatCompletionsEnabled}, responses=${gateway.http.responsesEnabled}`,
  );

  const webchat = getMindStoneWebChatStatus(config);
  check(checks, "pass", "webchat.shell", "Built-in WebChat shell is available", webchat.url);
  check(
    checks,
    webchat.defaultSessionKey === defaultSessionKey ? "pass" : "warn",
    "webchat.session",
    "WebChat blank session uses configured default session key",
    webchat.defaultSessionKey,
  );
  check(
    checks,
    "info",
    "webchat.auth",
    "WebChat API calls use configured Gateway auth",
    `Static shell: ${webchat.path}; chat/status APIs remain protected when auth is enabled`,
  );

  const context = resolveContextManagementPolicy(config?.contextManagement);
  check(checks, "pass", "context.mode", "Context-management mode resolves", context.mode);
  if (context.mode === "sliding_window" && context.floorPercent >= context.ceilingPercent) {
    check(checks, "fail", "context.window", "Sliding-window floor is below ceiling", `${context.floorPercent} >= ${context.ceilingPercent}`);
  } else {
    check(checks, "pass", "context.window", "Context policy numbers are sane");
  }

  const memory = config?.memory;
  check(checks, memory?.vectorStore ? "pass" : "warn", "memory.vectorStore", "Memory vector store is configured", memory?.vectorStore ?? "unset");
  const sqliteMemoryStats = getSqliteMemoryIndexStats(paths);
  if (memory?.vectorStore === "sqlite-vec") {
    check(
      checks,
      sqliteMemoryStats.present ? "pass" : "warn",
      "memory.sqlite",
      "SQLite memory index exists",
      sqliteMemoryStats.databasePath,
    );
    if (sqliteMemoryStats.error) {
      check(checks, "warn", "memory.sqlite.stats", "SQLite memory index can be inspected", sqliteMemoryStats.error);
    } else if (sqliteMemoryStats.present) {
      check(
        checks,
        sqliteMemoryStats.chunks > 0 ? "pass" : "warn",
        "memory.sqlite.chunks",
        "SQLite memory index has chunks",
        `${sqliteMemoryStats.sources} sources, ${sqliteMemoryStats.chunks} chunks, ${sqliteMemoryStats.embeddedChunks} embedded`,
      );
      // Every memory file and transcript indexed (#317): counts per kind, never a path or a name.
      const coverage = sqliteMemoryIndexCoverage({ config, paths });
      if (coverage.error) {
        // Generic: the error can name a private file or folder (#317 review), and this check reports counts only.
        check(checks, "warn", "memory.sqlite.coverage", "Every memory file and transcript is indexed", "could not be checked: the memory index or the memory files and transcripts could not be read");
      } else {
        const gaps = coverage.memoryFiles.notIndexed + coverage.memoryFiles.changed + coverage.transcripts.notIndexed + coverage.transcripts.changed + coverage.searchIndex.missing + coverage.searchIndex.orphaned;
        check(
          checks,
          gaps > 0 ? "warn" : "pass",
          "memory.sqlite.coverage",
          "Every memory file and transcript is indexed",
          [
            `memory files: ${coverage.memoryFiles.notIndexed} not indexed, ${coverage.memoryFiles.changed} changed since indexed (of ${coverage.memoryFiles.total})`,
            `transcript entries: ${coverage.transcripts.notIndexed} not indexed, ${coverage.transcripts.changed} changed since indexed (of ${coverage.transcripts.total})`,
            `search index: ${coverage.searchIndex.missing} chunks missing, ${coverage.searchIndex.orphaned} left over (of ${coverage.searchIndex.chunks})`,
            ...(gaps > 0 ? ["run mindstone memory rebuild (or the next turn indexes changed memory files)"] : []),
          ].join("; "),
        );
      }
      const maintenance = maintainSqliteMemoryIndex({
        paths,
        dryRun: true,
        deduplicateText: false,
        optimize: false,
        vacuum: false,
      });
      if (maintenance.error) {
        check(checks, "warn", "memory.sqlite.maintenance", "SQLite memory maintenance dry-run works", maintenance.error);
      } else {
        const maintenanceCandidates = maintenance.staleSourcesFound + maintenance.emptySourcesFound;
        check(
          checks,
          maintenanceCandidates > 0 ? "warn" : "pass",
          "memory.sqlite.maintenance",
          "SQLite memory index has no stale/empty maintenance candidates",
          maintenanceCandidates > 0
            ? `${maintenance.staleSourcesFound} stale sources, ${maintenance.emptySourcesFound} empty sources; run mindstone memory maintain`
            : "no stale or empty sources found",
        );
      }
      check(
        checks,
        sqliteMemoryStats.duplicateTextChunks > 0 ? "info" : "pass",
        "memory.sqlite.duplicates",
        "SQLite memory exact duplicate chunk candidates",
        sqliteMemoryStats.duplicateTextChunks > 0
          ? `${sqliteMemoryStats.duplicateTextChunks} exact duplicate chunks; run mindstone memory maintain --dedupe-text if unwanted`
          : "no exact duplicate text chunks found",
      );
      if (sqliteMemoryStats.bloat) {
        const freeBytes = sqliteMemoryStats.bloat.estimatedFreeBytes;
        const freeRatio = sqliteMemoryStats.bloat.databaseBytes > 0 ? freeBytes / sqliteMemoryStats.bloat.databaseBytes : 0;
        const bloatElevated = freeBytes >= 1024 * 1024 && freeRatio >= 0.15;
        const walElevated = sqliteMemoryStats.bloat.walBytes >= 16 * 1024 * 1024;
        check(
          checks,
          bloatElevated || walElevated ? "warn" : "pass",
          "memory.sqlite.bloat",
          "SQLite memory index bloat is within maintenance bounds",
          `db=${formatBytes(sqliteMemoryStats.bloat.databaseBytes)}, wal=${formatBytes(sqliteMemoryStats.bloat.walBytes)}, estimatedFree=${formatBytes(freeBytes)}`,
        );
      }
      if (sqliteMemoryStats.sqliteVec.available) {
        check(
          checks,
          "pass",
          "memory.sqliteVec",
          "sqlite-vec native extension is available",
          sqliteMemoryStats.sqliteVec.version ?? "available",
        );
      } else {
        check(
          checks,
          "info",
          "memory.sqliteVec",
          "sqlite-vec native extension is unavailable; using fallback recall backend",
          `${sqliteMemoryStats.vectorBackend}${sqliteMemoryStats.sqliteVec.error ? `: ${sqliteMemoryStats.sqliteVec.error}` : ""}`,
        );
      }
    }
  } else if (sqliteMemoryStats.present) {
    check(
      checks,
      "info",
      "memory.sqlite",
      "SQLite memory index exists but is not the configured vector store",
      `${sqliteMemoryStats.databasePath} (${sqliteMemoryStats.chunks} chunks)`,
    );
  }
  check(checks, existsSync(paths.logPath) ? "pass" : "warn", "memory.log", "LOG.md exists", paths.logPath);
  const handoff = getCurrentHandoffStatus(paths);
  check(
    checks,
    handoff.exists ? "pass" : "info",
    "handoff.current",
    "Current handoff file status for ephemeral replay",
    handoff.exists ? `${handoff.path} (${handoff.bytes} bytes, ${handoff.tokenEstimate ?? 0} est. tokens)` : handoff.path,
  );
  check(checks, existsSync(paths.memoryIndexPath) ? "pass" : "warn", "memory.index", "Structured memory index exists", paths.memoryIndexPath);
  check(checks, existsSync(paths.journalDir) ? "pass" : "warn", "memory.journals", "Journal directory exists", paths.journalDir);
  const fileMemoryDocs = discoverFileMemoryDocuments({ config, paths });
  check(checks, fileMemoryDocs.length > 0 ? "pass" : "warn", "memory.files", "File-backed memory documents are discoverable", `${fileMemoryDocs.length} documents`);
  const deterministicMemorySources = (memory?.localDocuments?.length ?? 0) + fileMemoryDocs.length;
  // The todo tool (#342 item 3).
  {
    const todo = todoSettings(config);
    if (!todo.enabled) check(checks, "info", "tools.todo", "The plan tool is off", "tools.todo.enabled is false: no turn gets todo, and no plan is shown or placed in a prompt");
    else check(checks, "pass", "tools.todo", `The plan tool is on for ${todo.audiences.join(", ")} turns`, "todo keeps each conversation's plan; the Console shows it beside the chat");
  }
  // The web tools (#342 item 2).
  {
    const web = webToolsSettings(config);
    if (!web.enabled) {
      check(checks, "info", "tools.web", "Web tools are off", "tools.web.enabled is false: no turn gets web_search or web_fetch");
    } else {
      const reach = web.fetchAllow ? `${web.fetchAllow.length} listed site${web.fetchAllow.length === 1 ? "" : "s"} (tools.web.fetchAllow)` : "any public site";
      const search = web.search ? `web_search through ${web.search.provider}` : "no search provider, so web_fetch only";
      check(checks, "pass", "tools.web", `Web tools are on for ${web.audiences.join(", ")} turns`, `web_fetch reaches ${reach}; ${search}`);
      if (web.search) {
        if (options.webSearchProbe?.error) check(checks, "warn", "tools.web.search.live", "The web search provider answers", `${web.search.provider}: ${options.webSearchProbe.error}`);
        else if (options.webSearchProbe?.ok) check(checks, "pass", "tools.web.search.live", "The web search provider answers", `${web.search.provider} answered a sample search (${options.webSearchProbe.results ?? 0} results)`);
        else check(checks, "info", "tools.web.search.live", "The web search provider wasn't asked here", "The Console's doctor (GET /admin/doctor) asks it, with the stored key");
      }
    }
  }
  // kb_search (#342 item 7): the knowledge bases a turn's recall would use, searched on purpose.
  if (!kbSearchSettings(config).enabled) {
    check(checks, "info", "tools.kbSearch", "kb_search is off", "tools.kbSearch.enabled is false: no turn gets kb_search");
  } else if (config?.knowledgebases?.recall?.enabled === false) {
    check(checks, "info", "tools.kbSearch", "kb_search has nothing to search", "knowledgebases.recall.enabled is false, and kb_search searches only the knowledge bases recall would use");
  } else {
    check(checks, "pass", "tools.kbSearch", "kb_search is on", "Offered on pi-session owner and tenant turns that have an indexed knowledge base to search (not with routing.pi.noExtensions)");
  }
  if (isAutoRecallEnabled(config) && !memory?.embeddingProvider && deterministicMemorySources === 0) {
    check(checks, "warn", "memory.embedding", "Auto-recall has an embedding provider", "memory.autoRecall is on (the default) but memory.embeddingProvider is unset");
  } else if (memory?.embeddingProvider) {
    check(checks, "pass", "memory.embedding", "Embedding provider is configured", memory.embeddingProvider);
    if (options.embeddingProbe?.error) {
      check(checks, "warn", "memory.embedding.live", "Embedding provider responds to sample request", options.embeddingProbe.error);
    } else if (options.embeddingProbe) {
      check(
        checks,
        options.embeddingProbe.dimensions ? "pass" : "warn",
        "memory.embedding.live",
        "Embedding provider responds to sample request",
        // The address as the memory Test shows it (#471): scheme, host and port, a masked path, nothing else.
        `${options.embeddingProbe.providerId}:${options.embeddingProbe.model} ${options.embeddingProbe.dimensions ?? 0} dimensions @ ${displayEmbeddingUrl(options.embeddingProbe.baseUrl)}`,
      );
    }
  } else if (isAutoRecallEnabled(config) && deterministicMemorySources > 0) {
    check(checks, "pass", "memory.embedding", "Auto-recall has deterministic file/local memory sources", `${deterministicMemorySources} documents`);
  } else {
    check(checks, "info", "memory.embedding", "Embedding provider is unset", "fine until autoRecall is enabled");
  }
  // Memory's ollama: embedder reads its key only from EMBEDDER_API_KEY; OLLAMA_API_KEY is Ollama Cloud's.
  {
    const address = hostSetOllamaEmbeddingAddress(config, env);
    if (address && env.OLLAMA_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {
      check(checks, "warn", "memory.embedding.ollamaApiKey", "Memory's Ollama embedder doesn't use OLLAMA_API_KEY",
        `OLLAMA_API_KEY is set, and memory embeds with Ollama at ${displayEmbeddingUrl(address)}, an address set on the gateway's host. Memory's embedder reads its key only from EMBEDDER_API_KEY: set that if this Ollama needs a key. OLLAMA_API_KEY is one of Ollama Cloud's key variables; for Ollama Cloud, MINDSTONE_OLLAMA_CLOUD_API_KEY is the one to use.`);
    }
  }
  // Memory's openai: embedder reads OPENAI_API_KEY only for OpenAI's own address, and its address only from
  // EMBEDDER_BASE_URL. Names variables only; an address is shown masked.
  {
    const openai = openAiEmbeddingAddressElsewhere(config, env);
    if (openai?.refused) {
      check(checks, "warn", "memory.embedding.openaiApiKey", "Memory's OpenAI embedder doesn't read OPENAI_BASE_URL", OPENAI_BASE_URL_NOT_READ);
    } else if (openai && env.OPENAI_API_KEY?.trim() && !env.EMBEDDER_API_KEY?.trim()) {
      check(checks, "warn", "memory.embedding.openaiApiKey", "Memory's OpenAI embedder doesn't send OPENAI_API_KEY to this address",
        `memory's OpenAI embedder embeds at ${displayEmbeddingUrl(openai.baseUrl)} and OPENAI_API_KEY is set. At an address other than OpenAI's own, the embedder reads its key only from EMBEDDER_API_KEY, which has no value: set EMBEDDER_API_KEY if this endpoint needs a key. OPENAI_API_KEY is sent only to OpenAI's own address.`);
    }
  }

  // Learning from conversations and the working note (#317 phase 2): on or off, the decision model, whether it
  // is refused or answers on /v1/systemone, and its calibration state ("not calibrated" until one exists).
  const learning = memoryLearningSettings(config, paths);
  const probe = options.learningProbe;
  const calibration = `not calibrated`;
  if (learning.refused) {
    check(checks, "warn", "memory.learning", "Learning from conversations and the working note's background updates are off: the decision model is refused", `decision model ${learning.decisionModel} (${calibration}): ${learning.refused.reason}. Fix: ${learning.refused.fix}`);
  } else if (!learning.on) {
    // Implicit learning off (the default): both the opt-in and a decision model are needed to turn learning on.
    const needs = learning.implicitOff
      ? `; learning needs both memory.implicitLearning.enabled true (the advanced-settings permission in the admin API) and a decision model (routing.backgroundDecisionModel)`
      : "";
    const suggestion = probe?.suggestion
      ? `; ${probe.suggestion} (a decision model, ${calibration}) is on your Ollama: set routing.backgroundDecisionModel to ${probe.suggestion}${learning.implicitOff ? " and memory.implicitLearning.enabled to true" : ""} to turn learning on${probe.suggestionNeedsProvider ? " (set up the Ollama provider first)" : ""}`
      : "";
    // A configured decision model that would be refused is still shown, as information, with implicit learning off.
    const configured = learning.implicitOff && learning.decisionModel ? decisionModelSettings(config, paths) : undefined;
    const wouldRefuse = configured?.refused ? `; the configured decision model ${learning.decisionModel} would be refused: ${configured.refused.reason}. Fix: ${configured.refused.fix}` : "";
    check(checks, "info", "memory.learning", "Learning from conversations is off", `${learning.reason ?? "off"}${needs}${wouldRefuse}${suggestion}`);
  } else {
    // The writer as the caller found it in Pi's registry (the probe), else as configured.
    const writer = probe?.writer?.detail ?? (learning.writerModel ? `writer ${learning.writerModel}` : "writer: the model each turn runs on");
    const writerBroken = probe?.writer?.ok === false;
    const where = (config?.routing?.mode ?? "placeholder") === "pi-session" ? "" : "; it runs on pi-session turns only, and routing.mode is not pi-session";
    if (!probe) {
      check(checks, where || writerBroken ? "warn" : "info", "memory.learning", "Learning from conversations is on", `decision model ${learning.decisionModel} (not checked), ${calibration}, ${writer}${where}`);
    } else if (probe.notChecked) {
      check(checks, "info", "memory.learning", "Learning from conversations is on", `decision model ${learning.decisionModel} not checked yet: its probe takes longer than this check can wait (it may be loading; the probe allows 120 s, and mindstone doctor waits for it), ${calibration}, ${writer}${where}`);
    } else if (probe.ok && probe.fromGateway) {
      check(checks, where || writerBroken ? "warn" : "pass", "memory.learning", "Learning from conversations is on", `decision model ${learning.decisionModel} passed the gateway's probe (not probed again here), ${calibration}, ${writer}${where}`);
    } else if (probe.ok) {
      check(checks, where || writerBroken ? "warn" : "pass", "memory.learning", "Learning from conversations is on", `decision model ${learning.decisionModel} answers on /v1/systemone${probe.latencyMs !== undefined ? ` (${probe.latencyMs} ms)` : ""}, ${calibration}, ${writer}${where}`);
    } else if (probe.refused) {
      check(checks, "warn", "memory.learning", "Learning from conversations and the working note's background updates are off: the decision model is refused", `decision model ${learning.decisionModel} is refused (${calibration}): ${probe.error ?? "not a decision model"}. Learning and the working note's background updates stay off until it is fixed (an existing note is still placed in the prompt). Fix: ${probe.fix ?? "set routing.backgroundDecisionModel to a decision model on a local Ollama provider, or clear it"}; ${writer}`);
    } else {
      check(checks, "warn", "memory.learning", "Learning from conversations is on", `decision model ${learning.decisionModel} is not reachable: ${probe.error ?? "no answer"}${probe.fix ? ` (${probe.fix})` : ""}; turns are not learned from until it answers, ${calibration}, ${writer}${where}`);
    }
  }

  // The recall check (#317 PR C): off and why, refused (the fix), or on with its decision model, budget and calibration.
  const recallCheck = recallCheckSettings(config, paths);
  if (recallCheck.refused) {
    check(checks, "warn", "memory.recallCheck", "The recall check is off: the decision model is refused", `decision model ${recallCheck.decisionModel} (${calibration}): ${recallCheck.refused.reason}. Recall is unfiltered until it is fixed. Fix: ${recallCheck.refused.fix}`);
  } else if (!recallCheck.on) {
    const needs = recallCheckOn(config) ? "" : "; it needs memory.recallCheck.enabled true (the advanced-settings permission in the admin API) and a decision model (routing.backgroundDecisionModel); no decision model has passed its probe set (scripts/probe-sets/recall-relevance.json) yet: nimble with the useful framing came closest, so use nimble if you turn it on";
    check(checks, "info", "memory.recallCheck", "The recall check is off", `${recallCheck.reason ?? "off"}${needs}`);
  } else {
    const autoRecall = isAutoRecallEnabled(config) ? "" : "; memory.autoRecall is off, so there is nothing to check";
    const refusedByProbe = probe?.refused ? `; the decision model is refused (${probe.error ?? "not a decision model"}), so recall is unfiltered until it is fixed` : "";
    // Measured (2c52655): tev1 can't filter both safely and usefully; nimble with the useful framing came closest.
    const tev1 = /tev1/i.test(recallCheck.decisionModel ?? "") ? "; measured on its probe set, tev1 can't filter both safely and usefully: nimble with the useful framing came closest" : "";
    check(checks, autoRecall || refusedByProbe ? "warn" : "pass", "memory.recallCheck", "The recall check is on", `decision model ${recallCheck.decisionModel}, framing ${recallCheckFraming(config)}, ${calibration}; each auto-recalled memory is asked on its own, a certain no is left out, anything else is kept, within ${RECALL_CHECK_BUDGET_MS} ms a turn${autoRecall}${refusedByProbe}${tev1}`);
  }

  // Experiential weighting (#188, #199 part 1): what writes the fields SCRI ranking reads, and whether the opt-in use check runs.
  const weighting = experientialWeightingSettings(config, paths);
  const writers = [
    config?.memory?.experientialWeighting?.readCounts !== false ? "a mindstone_memory_read counts as a use" : undefined,
    config?.memory?.experientialWeighting?.agentFeedback !== false ? "the agent's memory_feedback tool is offered on the owner's own Console turns" : undefined,
  ].filter(Boolean).join("; ");
  const writersText = writers ? `${writers}; at most one use per memory per conversation per day` : "the memory-read count and the agent's memory_feedback tool are both turned off";
  // The weights sidecar can't be read: every weight write is refused (paused) until it is fixed or moved aside.
  const stateProblem = experientialStateProblem(paths);
  if (stateProblem) {
    check(checks, "warn", "memory.experientialWeighting.state", "Experiential weighting is paused: its state file can't be read", `${stateProblem}. No memory read, memory_feedback call or use check changes a weight until <dataDir>/memory-weights/state.json is fixed or moved aside (moving it aside loses the transcript chunks' and local documents' counts and the day's caps).`);
  }
  // Measured on scripts/probe-sets/experiential-weighting.json: tev1 0 false uses; nimble 2 false uses (fails the bar).
  const nimbleNote = /nimble/i.test(weighting.decisionModel ?? "") ? "; nimble over-counted on the probe set (2 false uses) and is not recommended for the use check: use tev1" : "";
  if (weighting.refused) {
    check(checks, "warn", "memory.experientialWeighting", "Experiential weighting: the automatic use check is off, the decision model is refused", `${writersText}. Decision model ${weighting.decisionModel} (${calibration}): ${weighting.refused.reason}. Fix: ${weighting.refused.fix}`);
  } else if (!weighting.on) {
    check(checks, "info", "memory.experientialWeighting", "Experiential weighting: the automatic use check is off", `${writersText}. ${weighting.reason ?? "off"}${experientialWeightingOn(config) ? "" : "; it needs memory.experientialWeighting.enabled true (the advanced-settings permission) and a decision model; tev1 is the recommended one (0 false uses on scripts/probe-sets/experiential-weighting.json, with 3 of 13 uses found); nimble over-counted (2 false uses) and is not recommended"}`);
  } else {
    const refusedByProbe = probe?.refused ? `; the decision model is refused (${probe.error ?? "not a decision model"}), so nothing is counted by it until it is fixed` : "";
    check(checks, refusedByProbe || nimbleNote ? "warn" : "pass", "memory.experientialWeighting", "Experiential weighting: the automatic use check is on", `${writersText}. Decision model ${weighting.decisionModel}, ${calibration}; after an owner's reply each injected memory is asked whether the reply used it and depended on it, and only a certain yes to both counts as a use${refusedByProbe}${nimbleNote}`);
  }

  const routingMode = config?.routing?.mode ?? "placeholder";
  if (!(["placeholder", "mock", "pi", "pi-session"] as string[]).includes(routingMode)) {
    check(checks, "fail", "routing.mode", "Routing mode is valid", `${routingMode} is not a routing mode, so no model answers chats and every chat is told setup isn't finished. Fix: ${SETUP_INCOMPLETE_FIX}`);
  } else if (isSetupIncomplete(config)) {
    // No model or routing set up (#561): every chat is answered that setup isn't finished, so this is a failure.
    check(checks, "fail", "routing.mode", "No model configured", `routing.mode is ${routingMode}, so no model answers chats and every chat is told setup isn't finished. Fix: ${SETUP_INCOMPLETE_FIX}`);
  } else {
    check(checks, "pass", "routing.mode", "Routing mode is configured", routingMode);
  }
  if ((routingMode === "pi" || routingMode === "pi-session") && !config?.routing?.defaultModel) {
    check(checks, "warn", "routing.model", "Pi routing default model is configured", "routing.defaultModel is unset");
  } else if (config?.routing?.defaultModel) {
    check(checks, "pass", "routing.model", "Default model is configured", config.routing.defaultModel);
  }
  // Which agents a regular Console user may address by name (#137).
  const nonOwnerAgents: unknown = config?.routing?.nonOwnerAgents;
  if (nonOwnerAgents === undefined) {
    check(checks, "info", "routing.nonOwnerAgents", "Regular users can address every agent", "narrow this with routing.nonOwnerAgents, a list of agent ids; the agent with the id \"default\" is always allowed");
  } else if (!Array.isArray(nonOwnerAgents) || nonOwnerAgents.some((id) => typeof id !== "string")) {
    check(checks, "fail", "routing.nonOwnerAgents", "routing.nonOwnerAgents is not a list of agent ids", "so regular users are limited to the agent with the id \"default\"");
  } else {
    const unknown = nonOwnerAgents.filter((id) => !Object.prototype.hasOwnProperty.call(config?.agents ?? {}, id));
    const named = [...new Set(["default", ...nonOwnerAgents.filter((id) => !unknown.includes(id))])].join(", ");
    check(checks, unknown.length > 0 ? "warn" : "pass", "routing.nonOwnerAgents", "Regular users can address only the agents an admin listed", unknown.length > 0 ? `${named}; not configured as agents: ${unknown.join(", ")}` : named);
    // The Agents page writes this list the first time an agent is made "Admins only" (#534), so an agent added by hand
    // after that is hidden from regular users until it is listed: name each one, so the Admin can tell.
    const adminsOnly = Object.keys(config?.agents ?? {}).filter((id) => id !== "default" && !nonOwnerAgents.includes(id));
    if (adminsOnly.length > 0) {
      check(checks, "info", "routing.nonOwnerAgents.adminsOnly", "Agents only admins can address", `${adminsOnly.join(", ")}; add an id to routing.nonOwnerAgents (Everyone on the Agents page) to open it to regular users`);
    }
  }

  // The models agents may use (#538). Nothing is enforced at turn time: an agent on a model outside the list
  // keeps working. No line at all while the list is unset, so an install without one reads as before.
  {
    const allowlist = modelAllowlist(config);
    if (allowlist.kind === "invalid") {
      check(checks, "warn", "routing.availableModels", "routing.availableModels is ignored", `${allowlist.problem}; until it is fixed every model counts as allowed`);
    } else if (allowlist.kind === "list") {
      const defaultAgentId = config?.routing?.defaultAgentId ?? "default";
      const outside: string[] = [];
      const unchecked: string[] = [];
      // Only the Pi routes run the models the list names (the mock and placeholder routes have their own).
      const modelRoute = routingMode === "pi" || routingMode === "pi-session";
      for (const id of modelRoute ? [...new Set([defaultAgentId, ...Object.keys(config?.agents ?? {})])] : []) {
        const model = resolveAgentModelId({ config, agentId: id });
        // An alias here means neither the agent nor the install names a model, so the turn runs on Pi's own
        // default (its settings, or the first available model), which this check can't see.
        if (isAgentModelAlias(model, config)) unchecked.push(id);
        else if (!modelAllowed(allowlist, model)) outside.push(`${id} (${model}${model.includes("/") ? "" : ", no provider named"})`);
      }
      const notes = [
        ...(outside.length > 0 ? [`${outside.join(", ")}. They keep working; choose a model from the list for each, or add the model to the list`] : []),
        ...(unchecked.length > 0 ? [`no model is set for ${unchecked.map((id) => `agent ${id}`).join(", ")} (no defaultModel of its own, and routing.defaultModel is unset or an agent alias), so ${unchecked.length === 1 ? "it runs" : "they run"} on Pi's own default model, which the list can't check; set routing.defaultModel to a model in the list, or give ${unchecked.length === 1 ? "the agent" : "each agent"} its own`] : []),
      ];
      if (!modelRoute) {
        check(checks, "info", "routing.availableModels", "Agents' models aren't checked on this route", `routing.mode is ${routingMode}; the list is checked on the pi and pi-session routes`);
      } else if (notes.length > 0) {
        check(checks, "warn", "routing.availableModels", "Some agents may use a model outside routing.availableModels", notes.join(". "));
      } else {
        check(checks, "pass", "routing.availableModels", "Every agent uses a model in routing.availableModels", `${allowlist.ids.size} model${allowlist.ids.size === 1 ? "" : "s"} allowed`);
      }
    }
  }

  const piSessionSafety = getPiSessionSafetyStatus({
    config,
    piAgentDir: paths.piAgentDir,
    piSessionDir: paths.piSessionDir,
    homeDir: env.HOME,
    configuredAgentDir: env.PI_CODING_AGENT_DIR,
    inContainer: options.inContainer ?? existsSync(options.containerMarkerPath ?? "/.dockerenv"),
  });
  // The project folder (#613), on a stack (the sandbox's token file is set): what the installer set
  // (MINDSTONE_PROJECT_DIR) against what the sandbox has mounted.
  if (env.MINDSTONE_SANDBOX_TOKEN_FILE) {
    const projectDir = (env.MINDSTONE_PROJECT_DIR || "").trim();
    const result = options.sandboxProjectResult;
    const manualStart = "Re-run the installer (install-stack.sh, which keeps the folder), or start the stack in its install folder with docker compose -f compose.yml [-f compose.override.yml] -f compose.project.yml [-f compose.project-caseless.yml] up -d (the files that are there, in that order)";
    if (projectDir) {
      if (!result) {
        check(checks, "warn", "sandbox.project", `A project folder is set (${projectDir}), but the sandbox wasn't asked whether it is mounted`, "this doctor run didn't ask the sandbox");
      } else if (!result.ok) {
        check(checks, "warn", "sandbox.project", `A project folder is set (${projectDir}), but whether the sandbox has it mounted can't be checked`, result.error);
      } else if (result.project === null) {
        check(checks, "fail", "sandbox.project", `A project folder is set (${projectDir}) but the sandbox doesn't have it mounted: the stack was started without the installer's files, and the agent's writes there are refused`, manualStart);
      } else if (result.problem || !result.mounted || !result.gitReadOnly) {
        check(checks, "fail", "sandbox.project", `The project folder (${projectDir}) isn't mounted as the installer mounts it: the agent's writes and commands are refused`, result.problem ?? (!result.mounted ? "not mounted" : ".git is writable"));
      } else if (projectMoved(env.MINDSTONE_PROJECT_ID, result)) {
        check(checks, "fail", "sandbox.project", `The project folder changed since it was approved: the folder mounted at ${result.project} isn't the one the installer checked (${projectDir})`, "Docker finds the folder again by its path at every start. Re-run the installer (install-stack.sh), which checks the folder at that path again, or remove the approval with --no-project");
      } else {
        const ids = result.uid !== undefined && result.gid !== undefined ? `${result.uid}:${result.gid}` : "its owner's ids";
        check(checks, "pass", "sandbox.project", `Project folder ${projectDir} is mounted read-write at ${result.project}; .git is read-only; the sandbox runs as ${ids}`, result.project);
        if (config?.sandbox?.enabled !== true) check(checks, "warn", "sandbox.project.tools", "A project folder is mounted, but shell tools don't run in the sandbox (sandbox.enabled is off): the agent can't use it", "An Admin turns on shell tools in the sandbox in the Console (MindStone settings)");
      }
    } else if (result?.ok && result.project !== null) {
      check(checks, "warn", "sandbox.project", "The sandbox has a project folder mounted that the gateway doesn't know about (MINDSTONE_PROJECT_DIR isn't in its environment)", `${result.project}: start the stack with the installer's files and .env (re-run install-stack.sh)`);
    } else {
      check(checks, "info", "sandbox.project", "No project folder (install-stack.sh --project <path> sets one)", "the sandbox's working folders are in memory, per conversation");
    }
    // Hooks in the folder's .git/hooks that run files the agent can edit (hook managers among them): named, never refused.
    if (projectDir && result?.ok && result.project !== null) {
      if (result.hookManagers === null) {
        check(checks, "warn", "sandbox.project.hooks", "Whether a git hook in the project folder's .git/hooks runs commands from files the agent can edit can't be checked", "the sandbox can't read .git/hooks; read the agent's changes before you commit there");
      }
      for (const [i, hooks] of (result.hookManagers ?? []).entries()) {
        check(checks, "warn", i === 0 ? "sandbox.project.hooks" : `sandbox.project.hooks (${i + 1})`, `${hooks.notice.charAt(0).toUpperCase()}${hooks.notice.slice(1)}`, "Read the agent's changes there before you run that git command");
      }
    }
    // Godot in the sandbox image (#656), as the sandbox answers godot --version: its version, none, or couldn't be
    // checked (with the reason). A sandbox that couldn't be asked isn't reported as having no Godot.
    const godot = options.sandboxGodotResult;
    if (godot?.ok && godot.version !== null) {
      check(checks, "info", "sandbox.godot", `Godot in the sandbox: ${godot.version}`, "install-stack.sh --without-godot (install-stack.ps1 -WithoutGodot) builds the sandbox image without it");
    } else if (godot?.ok) {
      check(checks, "info", "sandbox.godot", "No Godot in the sandbox image (install-stack.sh --with-godot adds it)", "install-stack.ps1 -WithGodot on Windows; the godot skill needs it");
    } else if (godot) {
      check(checks, "warn", "sandbox.godot", `Whether the sandbox has Godot couldn't be checked (${godot.error})`, "Run the doctor again once the sandbox answers");
    }
  }
  if (routingMode === "pi-session") {
    // $HOME/.pi/agent is where a Pi install of the person's own keeps its keys and sessions, so the
    // route must not use it. In the container image it is the stack's own directory (the image sets
    // PI_CODING_AGENT_DIR to it and nothing else lives there), so there the check passes, and says why
    // (#242). Status decides it (globalDirIsContainersOwn), so the Console's System Status page agrees.
    check(
      checks,
      piSessionSafety.usesGlobalPiAgentDir ? "fail" : "pass",
      "piSession.isolation",
      "Pi-session route does not use global Pi agent dir",
      piSessionSafety.globalDirIsContainersOwn
        ? `${piSessionSafety.isolatedAgentDir} (in a container: this is the image's own agent directory, set by PI_CODING_AGENT_DIR, not a Pi install shared with a host)`
        : piSessionSafety.isolatedAgentDir,
    );
    check(
      checks,
      piSessionSafety.resumeCap.enabled ? "pass" : "warn",
      "piSession.resumeCap",
      "Pi-session resume cap is enabled",
      `${piSessionSafety.resumeCap.maxEntries} entries; dropErrorTurns=${piSessionSafety.resumeCap.dropErrorTurns}`,
    );
    check(
      checks,
      piSessionSafety.compaction.reserveTokensFloor >= 20000 ? "pass" : "warn",
      "piSession.compactionFloor",
      "Pi-session compaction reserve floor is at least 20k tokens",
      String(piSessionSafety.compaction.reserveTokensFloor),
    );
    // routing.pi.compaction.enabled: false (#507): no summary as a conversation nears the limit. What is left is the
    // sliding window and one overflow retry; in auto_compact mode, the retry alone.
    check(
      checks,
      piSessionSafety.compaction.thresholdCompactionOff ? "warn" : "pass",
      "piSession.thresholdCompaction",
      "Pi-session threshold compaction is on",
      piSessionSafety.compaction.thresholdCompactionOff
        ? piSessionSafety.compaction.contextMode === "auto_compact"
          ? "off (routing.pi.compaction.enabled: false) with no sliding window (auto_compact): every long conversation reaches the model's limit and relies on one overflow retry; a request still too long after it is not recovered (#522)"
          : "off (routing.pi.compaction.enabled: false): long conversations rely on the sliding window and one overflow retry"
        : "on",
    );
    if (piSessionSafety.compaction.thresholdCompactionIgnored) {
      check(
        checks,
        "info",
        "piSession.thresholdCompactionIgnored",
        "routing.pi.compaction.enabled: false has no effect with routing.pi.noExtensions",
        "threshold compaction stays on: the extension that turns it off doesn't load without MindStone's extensions",
      );
    }
    check(
      checks,
      piSessionSafety.compaction.safeguardFallback ? "pass" : "info",
      "piSession.safeguardFallback",
      "Optional fallback-only compaction safeguard is configured",
      String(piSessionSafety.compaction.safeguardFallback),
    );
    // Pi built-in tools per surface (#49). Gateway turns can carry outside text (a channel message,
    // a fetched page), and the built-ins run unsandboxed as the gateway user.
    const gatewayTools = piSessionSafety.builtinTools.gateway;
    const localTools = piSessionSafety.builtinTools.local;
    const externalChannels = configuredConnectorIds(config).filter((id) => id !== "loopback");
    // Sandbox mode (#218): the owner's built-ins run in the sandbox container; other turns get none.
    const sandboxOn = config?.sandbox?.enabled === true;
    if (sandboxOn) {
      const configured = config?.routing?.pi?.gatewayBuiltinTools;
      const sandboxTools = configured === undefined ? [...PI_ENABLEABLE_BUILTIN_TOOL_NAMES] : enabledPiBuiltinTools(configured);
      const url = env.MINDSTONE_SANDBOX_URL || "http://sandbox:8080";
      const tokenFile = env.MINDSTONE_SANDBOX_TOKEN_FILE || "";
      let tokenProblem: string | undefined;
      if (!tokenFile) tokenProblem = "no token file: MINDSTONE_SANDBOX_TOKEN_FILE is not set in the gateway's environment (the Docker stack sets it)";
      else {
        try {
          if (readFileSync(tokenFile, "utf8").trim().length < 32) tokenProblem = `the token in ${tokenFile} is too short`;
        } catch (error) {
          tokenProblem = `${tokenFile} can't be read (${(error as NodeJS.ErrnoException).code ?? "error"})`;
        }
      }
      check(
        checks,
        tokenProblem ? "fail" : "pass",
        "sandbox.token",
        tokenProblem ? "Sandbox is on but its token can't be used: sandbox turns are refused" : "Sandbox token is readable",
        tokenProblem ?? tokenFile,
      );
      stackAddressCheck(checks, "sandbox.address", "sandbox", url, options.stackAddressResults);
      check(
        checks,
        "info",
        "sandbox.tools",
        "Sandbox is on: the owner's gateway turns run these built-ins in the sandbox, other gateway turns get none",
        `${sandboxTools.join(", ") || "none"} at ${url}`,
      );
    }
    // The deck service (deploy/docker/compose.decks.yml) sets its address on the gateway.
    if (env.MINDSTONE_DECKS_MCP_URL) stackAddressCheck(checks, "decks.address", "deck service", env.MINDSTONE_DECKS_MCP_URL, options.stackAddressResults);
    // Add-ons a compose override lists (MINDSTONE_STACK_MCP_URLS, #404): each entry is named, its host gets the same
    // check as the deck service's. One bad entry refuses the whole list (a fail), with each bad entry's place and
    // reason, nothing of its text.
    {
      const list = mcpStackUrlList(env);
      const refusal = mcpStackUrlListRefusal(env);
      if (refusal) check(checks, "fail", "stackMcp.list", refusal, STACK_ENTRY_NOT_SHOWN);
      if (list.addresses.length > 0) {
        check(checks, "info", "stackMcp.entries", `Stack MCP add-on addresses accepted from ${MCP_STACK_URLS_ENV}: ${list.addresses.length}`, list.addresses.map((entry) => entry.url.href).join(", "));
      }
      for (const host of stackMcpHosts(env)) {
        stackAddressCheck(checks, `stackMcp.address.${host}`, `stack MCP service ${host}`, `http://${host}/`, options.stackAddressResults);
      }
      for (const problem of list.problems) {
        check(checks, "warn", `stackMcp.entry.${problem.index}`, `${MCP_STACK_URLS_ENV} entry ${problem.index}: ${problem.reason}`, STACK_ENTRY_NOT_SHOWN);
      }
    }
    if (sandboxOn) {
      check(checks, "pass", "piSession.gatewayBuiltinTools", "Gateway built-ins run in the sandbox only", "sandbox.enabled is true");
    } else if (gatewayTools.length === 0) {
      check(checks, "pass", "piSession.gatewayBuiltinTools", "Gateway turns have no Pi built-in tools", "routing.pi.gatewayBuiltinTools is empty");
    } else if (externalChannels.length > 0) {
      check(
        checks,
        "warn",
        "piSession.gatewayBuiltinTools",
        "Pi built-in tools are on for gateway turns while a channel is on",
        `${gatewayTools.join(", ")} with ${externalChannels.join(", ")}: a channel message can use them, and they run unsandboxed as the gateway user`,
      );
    } else {
      check(
        checks,
        "info",
        "piSession.gatewayBuiltinTools",
        "Pi built-in tools are on for gateway turns",
        `${gatewayTools.join(", ")}: they run unsandboxed as the gateway user`,
      );
    }
    if (localTools.length > 0 && gatewayTools.length === 0 && !sandboxOn) {
      // Before #49 this one setting also gave built-ins to the Console and to channels' toolSenders. A config
      // from before the split never wrote gatewayBuiltinTools (carryOver): after the update the Console and
      // the channels have no shell tools, so it's a warning with the fix. Nothing is widened automatically.
      // gatewayBuiltinTools set to [] is the admin's own choice: information only.
      const carryOver = shellToolsView(config).carryOver;
      const withToolSenders = externalChannels.filter((id) => connectorToolSenders(config, id).length > 0);
      const restore = `To turn them back on, an admin picks Shell tools in the Console's MindStone settings ("In the sandbox" on the Docker stack, or "On the server", unsandboxed), or sets routing.pi.gatewayBuiltinTools to ${JSON.stringify(localTools)} (unsandboxed, as the gateway user). To keep them off, set routing.pi.gatewayBuiltinTools to [].`;
      check(
        checks,
        carryOver ? "warn" : "info",
        "piSession.localBuiltinTools",
        carryOver
          ? withToolSenders.length > 0
            ? `Shell tools are off in the Console and for toolSenders on ${withToolSenders.join(", ")}: routing.pi.builtinTools covers the terminal chat only`
            : "Shell tools are off in the Console: routing.pi.builtinTools covers the terminal chat only"
          : "routing.pi.builtinTools applies to the terminal chat only",
        carryOver
          ? `${localTools.join(", ")} for mindstone chat and the TUI; routing.pi.gatewayBuiltinTools isn't set, so the Console and channels get no shell tools. ${restore}`
          : `${localTools.join(", ")} for mindstone chat and the TUI; routing.pi.gatewayBuiltinTools enables none, so the Console and channels get none.`,
      );
    }
    // Project resources: the terminal's opt-in only; gateway turns never load them (#49).
    const workspaceRoot = config?.workspace?.root ?? paths.root;
    const workspacePi = join(workspaceRoot, ".pi");
    if (piSessionSafety.projectResourcesTrusted) {
      check(
        checks,
        "info",
        "piSession.projectResources",
        "Pi resources in the workspace's .pi folder load for the terminal chat",
        `routing.pi.trustProjectResources is true: a file written into ${workspacePi} changes what the terminal chat loads on its next turn; gateway turns never load them`,
      );
    } else if (existsSync(workspacePi)) {
      check(
        checks,
        "info",
        "piSession.projectResources",
        "The workspace's .pi folder is not loaded",
        `${workspacePi} exists; its Pi settings, extensions, skills and prompts are ignored unless routing.pi.trustProjectResources is true (terminal chat only)`,
      );
    } else {
      check(checks, "pass", "piSession.projectResources", "Pi resources in the workspace's .pi folder are not loaded");
    }
  } else {
    check(checks, "info", "piSession.safety", "Pi-session safety checks are inactive", `routing.mode=${routingMode}`);
  }

  const providerDiscovery = options.providerDiscovery;
  if (providerDiscovery?.error) {
    check(checks, "warn", "provider.discovery", "Provider/model discovery works", providerDiscovery.error);
  } else if (providerDiscovery) {
    check(
      checks,
      (providerDiscovery.providerCount ?? 0) > 0 || (providerDiscovery.modelCount ?? 0) > 0 ? "pass" : "warn",
      "provider.discovery",
      "Provider/model discovery works",
      `${providerDiscovery.providerCount ?? 0} providers, ${providerDiscovery.modelCount ?? 0} models`,
    );
  } else {
    check(checks, "info", "provider.discovery", "Provider/model discovery not run");
  }

  const isolatedModels = getIsolatedModelsStatus(paths.piAgentDir);
  if (isolatedModels.error) {
    check(checks, "warn", "provider.customModels", "Isolated models.json parses", isolatedModels.error);
  } else if (isolatedModels.providers.length > 0) {
    for (const provider of isolatedModels.providers) {
      check(
        checks,
        "pass",
        `provider.custom.${provider.providerId}`,
        `Custom provider ${provider.name ?? provider.providerId} is registered in isolated models.json`,
        `${provider.baseUrl ?? "no baseUrl"} · ${provider.modelCount} models · auth: ${provider.auth}`,
      );
    }
  } else {
    check(
      checks,
      "info",
      "provider.customModels",
      "No custom local/cloud providers in isolated models.json",
      "use onboarding or `mindstone config --section routing` to register Ollama/LM Studio/Ollama Cloud",
    );
  }

  // A Claude subscription sign-in stored before #497: it keeps working until replaced, but is no longer offered.
  {
    const configuredDir = typeof config?.routing?.pi?.agentDir === "string" && config.routing.pi.agentDir.trim() ? resolvePath(paths.root, config.routing.pi.agentDir) : undefined;
    const signInDir = configuredDir ?? paths.piAgentDir;
    if (anthropicSignInStored(signInDir)) {
      check(checks, "warn", "provider.anthropicSignIn", "Claude subscription sign-in is no longer offered", ANTHROPIC_SIGN_IN_WARNING);
    }
    if (anthropicSignInTokenStoredAsKey(signInDir, env)) {
      check(checks, "warn", "provider.anthropicSignInAsKey", "An Anthropic sign-in token is stored as an API key", ANTHROPIC_SIGN_IN_AS_KEY_WARNING);
    }
    // A stored Anthropic API key that resolves to nothing here: Pi then reads the environment instead (variable names only).
    const unresolvedKey = anthropicStoredKeyUnresolved(signInDir, env);
    if (unresolvedKey) {
      check(checks, "warn", "provider.anthropicKeyUnresolved", "The stored Anthropic API key resolves to nothing", anthropicStoredKeyUnresolvedWarning(unresolvedKey.unsetNames));
    }
    // ANTHROPIC_OAUTH_TOKEN, which Pi also reads: whether it is set, never its value.
    if (anthropicSignInTokenInEnv(env)) {
      check(checks, "warn", "provider.anthropicSignInEnv", "A Claude subscription sign-in token is set in the environment", anthropicSignInTokenInEnvIsUsed(signInDir, env) ? ANTHROPIC_SIGN_IN_ENV_WARNING : ANTHROPIC_SIGN_IN_ENV_UNUSED_WARNING);
    }
  }

  // Provider key sources (GHSA-95v5-rhf2-g45c): the gateway's Pi agent directory, and the isolated one when routing.pi.agentDir names another.
  // A relative routing.pi.agentDir is the gateway's: it runs from the project root.
  const keySourceDirs = [paths.piAgentDir, ...(typeof config?.routing?.pi?.agentDir === "string" && config.routing.pi.agentDir.trim() ? [resolvePath(paths.root, config.routing.pi.agentDir)] : [])];
  const refusedKeySources = findRefusedKeySources(keySourceDirs, config, { env, ...(options.holdsGatewayCredential ? { holdsGatewayCredential: options.holdsGatewayCredential } : {}) });
  const pinnedKeySources = findPinnedKeySourceRefusals(keySourceDirs);
  if (providerKeySourcesAllowed()) {
    check(
      checks,
      "warn",
      "provider.keySources",
      `Provider key sources the gateway would otherwise refuse are allowed (${PROVIDER_KEY_SOURCES_ENV}=1)`,
      `set on the gateway host; they are not refused${refusedKeySources.length ? ` (${refusedKeySources.length} in use)` : ""}`,
    );
  } else if (refusedKeySources.length === 0 && pinnedKeySources.length === 0) {
    check(checks, "pass", "provider.keySources", "No provider key or header value is refused as a key source");
  } else {
    const usedIds = new Set<string>();
    for (const source of refusedKeySources) {
      // One id per line, never repeated: a provider refused in several fields or folders gets " (2)", " (3)", ...,
      // skipping any id already given (a provider whose own id ends that way).
      const shownId = printableKeySourceText(source.providerId);
      let id = `provider.keySource.${shownId}`;
      for (let count = 2; usedIds.has(id); count += 1) id = `provider.keySource.${shownId} (${count})`;
      usedIds.add(id);
      const why = "isn't allowed as a key source";
      check(
        checks,
        "fail",
        id,
        `Provider ${printableKeySourceText(source.providerId)}: its ${printableKeySourceText(source.field)} ${why}; refused`,
        `${source.file} in ${printableKeySourceText(source.dir)}; the gateway doesn't use the provider until that value is changed on the gateway host, or the host operator sets ${PROVIDER_KEY_SOURCES_ENV}=1`,
      );
    }
  }

  // A pinned provider's (a local provider's, Ollama Cloud's) key or header value from anywhere but a stored key or its own variable: not used, with or without the flag.
  {
    const usedIds = new Set<string>();
    for (const source of pinnedKeySources) {
      const shownId = printableKeySourceText(source.providerId);
      let id = `provider.pinnedKeySource.${shownId}`;
      for (let count = 2; usedIds.has(id); count += 1) id = `provider.pinnedKeySource.${shownId} (${count})`;
      usedIds.add(id);
      const from = source.source.kind === "bang" ? "runs a command" : `reads ${printableKeySourceText(source.source.name)}`;
      check(
        checks,
        "fail",
        id,
        `Provider ${shownId}: its ${printableKeySourceText(source.field)} ${from}; not used`,
        `${source.file} in ${printableKeySourceText(source.dir)}; ${providerKeyRule(source.providerId)}. Fix: ${providerKeyFix(source.providerId)}`,
      );
    }
  }

  // Stored literal keys holding the gateway's own credential: saved before such values were refused, and still sent.
  if (options.holdsGatewayCredential) {
    const usedIds = new Set<string>();
    for (const copy of findStoredCredentialCopies(keySourceDirs, options.holdsGatewayCredential)) {
      const shownId = printableKeySourceText(copy.providerId);
      let id = `provider.storedKey.${shownId}`;
      for (let count = 2; usedIds.has(id); count += 1) id = `provider.storedKey.${shownId} (${count})`;
      usedIds.add(id);
      check(
        checks,
        "warn",
        id,
        `Provider ${shownId}: its ${printableKeySourceText(copy.field)} holds the gateway's own credential`,
        `${copy.file} in ${printableKeySourceText(copy.dir)}; it was stored before such values were refused and is still sent: store a different key on the gateway host`,
      );
    }
  }
  // The stored secret ownership rule: a provider value that is a copy of a stored secret the provider doesn't own
  // (named, never the value), an MCP server or the web search tool naming another owner's secret, and anything that
  // couldn't be checked, said so: an unreadable store or file is never reported as clean.
  {
    const skip = gatewayCredentialFiles(config, configPath);
    const found = findCrossOwnerSecretCopies(keySourceDirs, paths.dataDir, { skip });
    const records = readSecretOwnerRecords(paths.dataDir);
    const couldNot = [
      ...found.readProblems,
      ...(found.unchecked.length ? [`${found.unchecked.length} provider value${found.unchecked.length === 1 ? "" : "s"} not checked and not used (${[...new Set(found.unchecked.map((entry) => entry.error))].join("; ")})`] : []),
      ...found.unreadableFiles.map((file) => `${file} can't be read`),
      ...(records.error ? [`${records.error} (${secretOwnerRecordsPath(paths.dataDir)}), so every request carrying a stored value is refused until they can`] : []),
    ];
    // Each stored secret that can't be read, by name with its owner: only the settings that use it are held back.
    {
      const index = storedSecretValueIndex(paths.dataDir, skip);
      const owners = records.error ? undefined : records.records;
      for (const name of index.unreadable) {
        const owner = owners ? storedSecretOwner(paths.dataDir, name, owners) : undefined;
        check(
          checks,
          "fail",
          `secrets.unreadable.${printableKeySourceText(name)}`,
          `The stored secret ${shownInMessage(name, 64)} can't be read; ${owner ? `${describeSecretOwner(owner)}'s settings that use it aren't used` : "nothing that uses it is used"}`,
          `${join(paths.dataDir, "secrets", name)}; its owner's settings are held back as a whole, since the gateway can't tell which of the owner's values is this secret's, and a copy of it in another owner's settings isn't recognized until it can be read; a value of it read before stays matched by the outbound guard until the gateway restarts. Fix: make the file readable by the gateway (or remove it), then run the doctor again`,
        );
      }
      if (index.folderUnreadable) {
        check(
          checks,
          "fail",
          "secrets.folder",
          `The stored secrets folder ${join(paths.dataDir, "secrets")} can't be listed`,
          "only the stored values read before are matched by the outbound guard, until the gateway restarts; settings that read a stored secret from it fail to read it. Fix: make the folder readable by the gateway, then run the doctor again",
        );
      }
    }
    const usedIds = new Set<string>();
    const lineId = (base: string) => {
      let id = base;
      for (let count = 2; usedIds.has(id); count += 1) id = `${base} (${count})`;
      usedIds.add(id);
      return id;
    };
    for (const entry of found.entries) {
      const shownId = printableKeySourceText(entry.providerId);
      const user = { kind: "provider" as const, id: entry.providerId };
      const whose = entry.copy.owner ? `belongs to ${describeSecretOwner(entry.copy.owner)}` : "has no owner";
      const mismatch = entry.copy.addressMismatch;
      check(
        checks,
        "fail",
        lineId(`provider.secretOwner.${shownId}`),
        mismatch
          ? `Provider ${shownId}: its ${printableKeySourceText(entry.field)} holds the stored secret ${shownInMessage(entry.copy.name, 64)}, which ${mismatch.boundTo ? `was entered for ${shownInMessage(mismatch.boundTo)}` : "isn't bound to an address yet"}; not sent to ${shownInMessage(mismatch.sentTo)}`
          : `Provider ${shownId}: its ${printableKeySourceText(entry.field)} holds a copy of the stored secret ${shownInMessage(entry.copy.name, 64)}, which ${whose}; not used`,
        `${entry.file} in ${printableKeySourceText(entry.dir)}; ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`,
      );
    }
    let mcpServers: Array<{ id: string; url: string; secret?: string }> = [];
    try {
      mcpServers = readMcpRegistry(paths).servers;
    } catch {
      couldNot.push("the MCP server list can't be read");
    }
    for (const server of mcpServers) {
      if (typeof server.secret !== "string" || !server.secret) continue;
      const user = { kind: "mcp" as const, id: server.id };
      const refusal = storedSecretUseRefusal(paths.dataDir, server.secret, user) ?? storedSecretAddressRefusal(paths.dataDir, server.secret, user, server.url, { requireBound: true });
      if (refusal) check(checks, "fail", lineId(`mcp.secretOwner.${printableKeySourceText(server.id)}`), `MCP server ${shownInMessage(server.id, 64)}: its token, the stored secret ${shownInMessage(server.secret, 64)}, isn't sent`, printableKeySourceText(refusal));
    }
    const webSecret = webSearchSecretName((config?.tools as { web?: { search?: { tokenFile?: string } } } | undefined)?.web?.search?.tokenFile);
    if (webSecret) {
      const refusal = storedSecretUseRefusal(paths.dataDir, webSecret, { kind: "web-search" }) ?? storedSecretAddressRefusal(paths.dataDir, webSecret, { kind: "web-search" }, WEB_SEARCH_KEY_ADDRESS, { requireBound: true });
      if (refusal) check(checks, "fail", lineId("tools.webSearch.secretOwner"), `The web search key, the stored secret ${shownInMessage(webSecret, 64)}, isn't sent`, printableKeySourceText(refusal));
    }
    // Each connector's credential files: a stored secret is read only by the connector that owns it, and Synapse's
    // (the one connector address not pinned) only at the address it was entered for.
    for (const [connectorId, section] of Object.entries((config?.channels ?? {}) as Record<string, unknown>)) {
      if (!section || typeof section !== "object" || Array.isArray(section)) continue;
      const settings = section as Record<string, unknown>;
      const baseUrl = connectorId === "synapse" && typeof settings.baseUrl === "string" && settings.baseUrl.trim() ? settings.baseUrl.trim() : undefined;
      for (const [setting, value] of Object.entries(settings)) {
        if (!/File$/.test(setting) || typeof value !== "string" || !value.trim()) continue;
        const refusal = connectorSecretRefusal(paths.dataDir, connectorId, setting, resolveConnectorSecretPath(value, paths), baseUrl ? { address: baseUrl } : {});
        if (refusal) check(checks, "fail", lineId(`connector.secretOwner.${printableKeySourceText(connectorId)}.${printableKeySourceText(setting)}`), `Connector ${shownInMessage(connectorId, 64)}: its ${shownInMessage(setting, 64)} isn't read`, printableKeySourceText(refusal));
      }
    }
    // #786: Teams approval cards need the Console's fresh signed Admin list. A list refused for being behind (a Console
    // restored from a backup, or a new Console against this gateway) is never taken again until the host resets it.
    const teamsSection = (config?.channels as Record<string, unknown> | undefined)?.teams as Record<string, unknown> | undefined;
    if (teamsSection?.enabled === true && (config as { multiUser?: { enabled?: unknown } } | undefined)?.multiUser?.enabled === true) {
      const adminList = teamsAdminListStatus(paths.dataDir);
      if ("error" in adminList) {
        check(checks, "warn", "connector.teams.adminList", "Teams admin list can't be read", `${adminList.error}: Teams approval cards are paused until the Console's next list is taken.`);
      } else if (adminList.behind && !adminList.fresh) {
        check(checks, "fail", "connector.teams.adminList", "Teams admin list refused: the Console's sequence is behind the gateway's", `The gateway holds sequence ${adminList.behind.held}; the Console sent ${adminList.behind.sent} (at ${adminList.behind.at}). If the Console's database was restored or replaced, run \`mindstone channels teams-admins reset\` on this host. Teams approval cards are paused until then.`);
      } else if (!adminList.fresh) {
        check(checks, "warn", "connector.teams.adminList", "No fresh Admin list from the Console", "Teams approval cards are paused until the Console sends its list (every 60 seconds while it is running and reaches this gateway).");
      }
    }
    // Secrets the upgrade step gave to the connector whose settings named them, when they had no owner: named, so each can be checked.
    for (const [name, record] of readSecretRecords(paths.dataDir).records) {
      if (!record.adopted || record.owner?.kind !== "connector") continue;
      check(checks, "warn", `secrets.adoptedAtUpgrade.${shownInMessage(name, 64)}`, `The stored secret ${shownInMessage(name, 64)}, which had no owner, was given to connector ${shownInMessage(record.owner.id, 64)} when the stored secret ownership rule arrived, because its settings named it`, "only that connector reads it; if it isn't that connector's token, store the right one in the connector's own setting");
    }
    // Secrets the upgrade step bound to the address they were sent to when the rule arrived: named, so each can be checked.
    for (const [name, record] of readSecretRecords(paths.dataDir).records) {
      if (record.boundBy !== "upgrade" || !record.address) continue;
      check(checks, "warn", `secrets.boundAtUpgrade.${shownInMessage(name, 64)}`, `The stored secret ${shownInMessage(name, 64)} was bound to ${shownInMessage(record.address)} when the stored secret ownership rule arrived`, "it is sent only there; if that isn't the address it was entered for, enter the key again in its owner's own setting");
    }
    for (const variant of caseVariantSecretNames(paths.dataDir)) {
      check(checks, "warn", lineId(`secrets.caseVariant.${printableKeySourceText(variant.name)}`), `The stored secret ${printableKeySourceText(variant.name)} differs from ${printableKeySourceText(variant.like)} (${describeSecretOwner(variant.owner)}'s name) only in case or in letters this filesystem folds; it isn't used`, "stored secret names are matched exactly, byte for byte, and a secret isn't stored or removed under a name this filesystem folds onto another. Fix: remove it, or enter the key again in its owner's own setting");
    }
    if (couldNot.length) {
      check(checks, "fail", "secrets.ownership", "The stored secret ownership rule couldn't be checked; nothing here is known to be clean", `${couldNot.map((item) => printableKeySourceText(item)).join("; ")}. Fix: make them readable by the gateway (or remove what can't be read), then run the doctor again`);
    } else if (usedIds.size === 0) {
      check(checks, "pass", "secrets.ownership", "Every stored secret in use is used by its owner");
    }
  }

  for (const serverId of options.mcpStoredSecretRefusals ?? []) {
    check(
      checks,
      "warn",
      `mcp.storedSecret.${printableKeySourceText(serverId)}`,
      `MCP server ${printableKeySourceText(serverId)}: its stored token holds the gateway's own credential`,
      "it was saved before such values were refused, and is refused each time it is used: store a different token",
    );
  }

  const personasDir = personasDirFromConfig(config, paths);
  const personas = discoverMindStonePersonas(personasDir);
  const brokenPersonas = personas.filter((persona) => persona.error);
  if (personas.length === 0) {
    check(checks, "info", "personas.catalog", "No persona overlays present", personasDir);
  } else {
    check(
      checks,
      brokenPersonas.length > 0 ? "warn" : "pass",
      "personas.catalog",
      "Persona overlays load",
      brokenPersonas.length > 0
        ? `${personas.length} personas, ${brokenPersonas.length} broken: ${brokenPersonas.map((persona) => persona.id).join(", ")}`
        : `${personas.length} personas at ${personasDir}`,
    );
  }
  const activePersonaId = config?.personas?.active;
  if (activePersonaId) {
    const activePersona = loadMindStonePersona(personasDir, activePersonaId);
    check(
      checks,
      activePersona.ok ? "pass" : "warn",
      "personas.active",
      "Configured active persona loads",
      activePersona.ok ? `${activePersonaId} (${activePersona.persona.name})` : activePersona.error,
    );
  } else if ((config?.personas?.routes?.length ?? 0) > 0) {
    check(checks, "pass", "personas.active", "Persona activation is route-driven", `${config?.personas?.routes?.length} rule(s)`);
  }

  const skillsDir = skillsDirFromConfig(config, paths);
  const skills = discoverMindStoneSkills(skillsDir);
  const brokenSkills = skills.filter((skill) => skill.error);
  const draftSkills = skills.filter((skill) => skill.source === "draft" && !skill.error);
  check(
    checks,
    brokenSkills.length > 0 ? "warn" : "pass",
    "skills.catalog",
    "Skill surfaces load",
    brokenSkills.length > 0
      ? `${skills.length} skills, ${brokenSkills.length} broken: ${brokenSkills.map((skill) => skill.id).join(", ")}`
      : `${skills.length} skills at ${skillsDir}${draftSkills.length ? ` (${draftSkills.length} draft(s) pending install)` : ""}`,
  );
  // Disabled skills (#287): a list that can't be read keeps every installed skill out of the prompt.
  const disabledSkills = readDisabledMindStoneSkills(skillsDir);
  if (!disabledSkills.ok) {
    check(checks, "warn", "skills.disabled", "The list of disabled skills can be read", `${disabledSkills.error}; until it is fixed or removed, no installed skill is loaded`);
  } else if (disabledSkills.ids.size > 0) {
    check(checks, "pass", "skills.disabled", "Disabled skills", `out of the prompt until an admin enables them: ${[...disabledSkills.ids].sort().join(", ")}`);
  }
  // Off by default (#462): installed, on only with a persona or workflow step that lists them, or once enabled.
  if (disabledSkills.ok && disabledSkills.offByDefault.size > 0) {
    check(checks, "info", "skills.offByDefault", "Skills off by default", `${disabledSkills.offByDefault.size} installed skill(s) are off until an Admin enables them, or while a persona or workflow step that lists them answers: ${[...disabledSkills.offByDefault].sort().join(", ")}`);
  }
  // Installed skills share one prompt budget; one that doesn't fit is in the prompt by name only,
  // which looks like a skill that doesn't work. Say which.
  // Measured as the gateway's owner turn measures it: an active persona with its own skill list loads only
  // those, and with skills on demand (#342 item 5) the budget bounds the catalog, not the skills' full text.
  const budgetPersona = config?.personas?.active ? loadMindStonePersona(personasDirFromConfig(config, paths), config.personas.active) : undefined;
  const personaSkills = budgetPersona?.ok && budgetPersona.persona.skills.length ? budgetPersona.persona.skills : undefined;
  const onDemand = skillsLoadOnDemand(config);
  const skillsPrompt = buildMindStoneSkillsPrompt(skillsDir, { only: personaSkills, loadOnDemand: onDemand });
  if (skillsPrompt.installed > 0) {
    const scope = personaSkills ? " (measured for the active persona's skill list)" : "";
    check(
      checks,
      skillsPrompt.listedOnly.length > 0 ? "warn" : "pass",
      "skills.promptBudget",
      "Installed skills fit the prompt budget",
      skillsPrompt.listedOnly.length > 0
        ? onDemand
          ? `the skills catalog is over the budget of ${skillsPrompt.budget} characters, so the agent sees only the start of the description of: ${skillsPrompt.listedOnly.join(", ")} (it can still load them with skill_load). Skills are listed in order of id; remove a skill, shorten a description or when-to-use line, or give the persona a skill list to make room${scope}`
          : `over the budget of ${skillsPrompt.budget} characters, so the agent sees only the name and description of: ${skillsPrompt.listedOnly.join(", ")}. Skills load in order of id; remove or shorten one to make room${scope}`
        : onDemand
          ? `${skillsPrompt.inPrompt.length} skill(s) in the catalog, ${skillsPrompt.used} of ${skillsPrompt.budget} characters; their instructions load on demand with skill_load${personaSkills ? " (the active persona's skill list)" : ""}`
          : personaSkills
            ? `${skillsPrompt.inPrompt.length} skill(s) in the prompt, ${skillsPrompt.used} of ${skillsPrompt.budget} characters (the active persona's skill list)`
            : `${skillsPrompt.inPrompt.length} installed skill(s), ${skillsPrompt.used} of ${skillsPrompt.budget} characters (a persona with its own skill list loads only those)`,
    );
    // How skills reach the prompt (#342 item 5): on demand, or in full and why.
    check(
      checks,
      onDemand ? "pass" : "info",
      "skills.loadOnDemand",
      onDemand ? "Skills load on demand" : "Skills are in the prompt in full",
      onDemand
        ? "gateway turns get a one-line catalog of skills and load a skill's instructions with skill_load"
        : config?.skills?.loadOnDemand === false
          ? "skills.loadOnDemand is false: every skill's full text is in the prompt, within the budget"
          : config?.routing?.mode !== "pi-session"
            ? `routing.mode is ${config?.routing?.mode ?? "placeholder"}, which runs no gateway tools: every skill's full text is in the prompt, within the budget`
            : "routing.pi.noExtensions is set, which takes away skill_load: every skill's full text is in the prompt, within the budget",
    );
  }

  // Skills with files (#403): their files reach the agent only through the sandbox's read-only /skills mount,
  // which the gateway fills from MINDSTONE_SKILL_FILES_DIR. Said when an installed skill has files and they
  // can't reach it, and a folder the gateway would refuse to manage fails.
  const skillsWithFiles = skills.filter((skill) => skill.source === "installed" && !skill.error && (skill.fileCount ?? 0) > 0);
  if (skillsWithFiles.length > 0) {
    const ids = skillsWithFiles.map((skill) => skill.id).join(", ");
    const mirror = env.MINDSTONE_SKILL_FILES_DIR;
    if (!mirror) {
      check(checks, "warn", "skills.files", "Skills' files reach the sandbox", `installed skills with files (${ids}), but this gateway has no skill-files folder (MINDSTONE_SKILL_FILES_DIR, set by the Docker stack): the agent can't read their files, and is told so`);
    } else if (config?.sandbox?.enabled !== true) {
      check(checks, "warn", "skills.files", "Skills' files reach the sandbox", `installed skills with files (${ids}), but sandbox.enabled is not true: only the sandbox mounts their files, so the agent can't read them`);
    } else {
      const root = checkSkillFilesMirrorRoot(mirror, { dataDir: paths.dataDir, skillsDir });
      check(
        checks,
        root.ok ? "pass" : "fail",
        "skills.files",
        "Skills' files reach the sandbox",
        root.ok ? `${skillsWithFiles.length} installed skill(s) with files, published read-only at /skills in the sandbox: ${ids}` : `${root.error}; the gateway won't publish skills' files until it is fixed`,
      );
    }
  }

  // Pack checks (design §9). Never contacts a registry — receipt/lock/trust state only.
  try {
    const packPaths = packPathsFromConfig(config, paths);
    const installedPacks = listInstalledPackIds(packPaths);
    const staleStaging = listStaleStaging(packPaths);
    readPackLock(packPaths); // throws on corrupt lock — caught below as packs.catalog fail
    if (installedPacks.length === 0) {
      check(
        checks,
        staleStaging.length > 0 ? "warn" : "info",
        "packs.catalog",
        "No packs installed",
        staleStaging.length > 0 ? `${staleStaging.length} stale staging dir(s) pending cleanup` : packPaths.packsDir,
      );
    } else {
      check(
        checks,
        staleStaging.length > 0 ? "warn" : "pass",
        "packs.catalog",
        "Pack receipts load",
        `${installedPacks.length} pack(s)${staleStaging.length ? `, ${staleStaging.length} stale staging dir(s)` : ""}`,
      );
      let userModified = 0;
      let drift = 0;
      let conflicts = 0;
      let unsigned = 0;
      let revokedOverrides = 0;
      const incompatible: string[] = [];
      for (const packId of installedPacks) {
        const report = verifyPack(packId, { config, paths });
        if (!("errors" in report)) {
          userModified += report.files.filter((file) => file.status === "user-modified").length;
          drift += report.files.filter((file) => file.status === "drift").length + (report.payloadIntact ? 0 : 1);
          conflicts += report.files.filter((file) => file.status === "conflict-pending").length;
        }
        const receipt = readReceipt(packPaths, packId);
        if (receipt && !receipt.trusted) unsigned += 1;
        if (receipt?.revokedOverride) revokedOverrides += 1;
        try {
          const manifest = JSON.parse(readFileSync(join(installedPackDir(packPaths, packId), "pack.json"), "utf-8")) as PackManifest;
          if (manifest.engines?.mindstone && !satisfiesRange(harnessVersion(), manifest.engines.mindstone)) incompatible.push(packId);
        } catch {
          drift += 1;
        }
      }
      check(
        checks,
        drift > 0 ? "fail" : userModified > 0 ? "warn" : conflicts > 0 ? "info" : "pass",
        "packs.integrity",
        "Installed pack files match receipts",
        drift > 0
          ? `${drift} file(s)/payload(s) with UNEXPLAINED drift — run: mindstone packs verify`
          : `${userModified} user-modified file(s), ${conflicts} pending .pack-new conflict(s)`,
      );
      const trust = readTrustStore(packPaths);
      const expiredKeys = trust.publishers.filter((key) => key.expiresAt && Date.parse(key.expiresAt) <= Date.now());
      check(
        checks,
        revokedOverrides > 0 ? "fail" : unsigned > 0 || expiredKeys.length > 0 ? "warn" : "pass",
        "packs.trust",
        "Pack trust posture",
        revokedOverrides > 0
          ? `${revokedOverrides} REVOKED pack(s) installed via override`
          : `${unsigned} unsigned install(s), ${expiredKeys.length} expired trust key(s)`,
      );
      check(
        checks,
        incompatible.length > 0 ? "warn" : "pass",
        "packs.compat",
        "Installed packs match harness version",
        incompatible.length > 0 ? `engines unsatisfied after upgrade: ${incompatible.join(", ")}` : `harness ${harnessVersion()}`,
      );
    }
  } catch (error) {
    check(checks, "fail", "packs.catalog", "Pack state unreadable", error instanceof Error ? error.message : String(error));
  }

  // Synapse access fails closed: with no allowed or paired senders it polls
  // and answers nobody, which looks like a working connector that ignores mentions.
  if (configuredConnectorIds(config).includes("synapse")) {
    const synapseSection = (config?.channels as Record<string, unknown> | undefined)?.synapse as Record<string, unknown> | undefined;
    const synapseAccess = connectorAccessPolicyFromChannelConfig(synapseSection);
    if (!synapseAccess.allowedSenders?.length && !synapseAccess.pairedSenders?.length) {
      check(
        checks,
        "warn",
        "connectors.synapse.access",
        "Synapse allowedSenders is empty: no mentions will be answered",
        'set channels.synapse.allowedSenders to the sender handles (lower case), or ["*"] for everyone in the channels',
      );
    }
  }

  const connectorStatuses = getConnectorVisibilityStatuses(config, { paths });
  if (connectorStatuses.length === 0) {
    check(checks, "info", "connectors.catalog", "No channel connectors configured", "configure config.channels.<id> to enable one");
  } else {
    const troubled = connectorStatuses.filter(
      (status) => status.runtime.state === "error" || (status.credential.configured && !status.credential.present),
    );
    // A connector waiting to start again (#486) is not a failure: its start
    // failed transiently and is being retried.
    const retrying = connectorStatuses.filter((status) => status.runtime.state === "retrying");
    const deadLetters = connectorStatuses.filter((status) => status.queue.dead > 0);
    check(
      checks,
      troubled.length > 0 || retrying.length > 0 || deadLetters.length > 0 ? "warn" : "pass",
      "connectors.catalog",
      "Channel connectors healthy",
      [
        `${connectorStatuses.length} configured`,
        ...(retrying.length
          ? [
              `retrying (not a failure): ${retrying
                .map(
                  (status) =>
                    `${status.connectorId} (attempt ${status.runtime.retryAttempt ?? "?"}, next retry at ${status.runtime.nextRetryAt ?? "unknown"}${status.runtime.lastError ? `: ${status.runtime.lastError}` : ""})`,
                )
                .join("; ")}`,
            ]
          : []),
        ...(troubled.length
          ? [
              `troubled: ${troubled
                .map((status) => `${status.connectorId} (${status.runtime.state === "error" ? status.runtime.lastError : status.credential.error})`)
                .join("; ")}`,
            ]
          : []),
        ...(deadLetters.length ? [`dead-letters: ${deadLetters.map((status) => `${status.connectorId}=${status.queue.dead}`).join(", ")}`] : []),
      ].join(" · "),
    );
  }

  // #480: a Teams certificate (the credential Microsoft recommends for production). Its key file follows the secret
  // file's rules: the stored-secret ownership rule, and no group or world access. The doctor also checks the key is
  // the gateway's user's, the certificate and key match, and the certificate's dates. Never the key itself.
  const teamsSection = (config?.channels as Record<string, unknown> | undefined)?.teams;
  if (teamsSection && typeof teamsSection === "object" && !Array.isArray(teamsSection) && clientCertificateConfigured(teamsSection as Record<string, unknown>)) {
    const section = teamsSection as Record<string, unknown>;
    const loaded = loadClientCertificate(section, { connectorId: "teams", env, paths });
    if (section.tokenEnv !== undefined || section.tokenFile !== undefined) {
      // The connector and Test refuse a secret beside a certificate, so the doctor does too, whatever the files hold.
      check(checks, "fail", "connector.teams.certificate", "Teams certificate can't be used: Teams won't start or pass its Test", "channels.teams names a client secret (tokenFile/tokenEnv) and a certificate, not both: remove tokenFile and tokenEnv from the section on the gateway host (TEAMS_SETUP.md, step 10, Route 3)");
    } else if (!loaded.ok) {
      check(checks, "fail", "connector.teams.certificate", "Teams certificate can't be used: Teams won't start or pass its Test", loaded.error);
    } else {
      const { certificate } = loaded;
      const problems = [...loaded.warnings];
      const ownerProblem = clientKeyOwnerProblem(certificate.keyPath, paths.dataDir, options.fileOwner);
      if (ownerProblem) problems.push(ownerProblem);
      check(
        checks,
        problems.length > 0 ? "warn" : "pass",
        "connector.teams.certificate",
        problems.length > 0 ? "Teams certificate works, with a warning" : "Teams certificate is ready",
        [
          ...problems,
          `RSA ${certificate.keyBits} bits, valid until ${certificate.notAfter.toISOString()}, SHA-256 thumbprint (x5t#S256) ${certificate.thumbprintS256}`,
        ].join(" · "),
      );
    }
  }

  // #61: without ownerSenders nobody on that connector is the owner, so the
  // owner's DMs there get no USER.md, memory index or recall. Calendar has no
  // inbound messages. Synapse delivers every turn as a channel or thread turn,
  // its dm channels included, so the owner is the owner there only in
  // ownerChannels: it is asked for ownerSenders only once ownerChannels is set.
  const connectorIds = connectorStatuses.map((status) => status.connectorId);
  const ownerless = connectorIds.filter((connectorId) =>
    connectorId !== "calendar" &&
    (!CHANNEL_ONLY_CONNECTORS.has(connectorId) || connectorOwnerChannels(config, connectorId).length > 0) &&
    connectorOwnerSenders(config, connectorId).length === 0);
  if (ownerless.length > 0) {
    check(
      checks,
      "warn",
      "connectors.owner",
      "Connectors with no ownerSenders treat every message as a non-owner's",
      `${ownerless.join(", ")}: set channels.<id>.ownerSenders to your own sender id(s) so your DMs get your profile and memory`,
    );
  }
  // A channel-only connector with ownerSenders but no ownerChannels has no
  // owner turns at all: the ownerSenders setting does nothing.
  const noOwnerChannels = connectorIds.filter((connectorId) =>
    CHANNEL_ONLY_CONNECTORS.has(connectorId) &&
    connectorOwnerSenders(config, connectorId).length > 0 &&
    connectorOwnerChannels(config, connectorId).length === 0);
  if (noOwnerChannels.length > 0) {
    check(
      checks,
      "warn",
      "connectors.owner_channels",
      "Connectors with ownerSenders but no ownerChannels have no owner turns",
      `${noOwnerChannels.join(", ")}: every turn arrives in a channel or thread, so nobody is the owner until channels.<id>.ownerChannels lists the private channels whose members are all trusted`,
    );
  }
  // Where owner context is visible: every member of an owner channel sees the replies.
  const ownerChannelNotes = connectorIds
    .filter((connectorId) => connectorOwnerSenders(config, connectorId).length > 0)
    .map((connectorId) => ({ connectorId, channels: connectorOwnerChannels(config, connectorId) }))
    .filter((entry) => entry.channels.length > 0);
  if (ownerChannelNotes.length > 0) {
    check(
      checks,
      "info",
      "connectors.owner_channels_visibility",
      "Owner turns in owner channels can show owner context to every member",
      `${ownerChannelNotes.map((entry) => `${entry.connectorId}: ${entry.channels.map((channel) => `#${channel}`).join(", ")}`).join("; ")}: replies to the owner there can draw on USER.md and memory, and run with the owner's tools; list only private channels whose members are all trusted`,
    );
  }
  // toolSenders keep the built-in tools and skills on their (non-owner)
  // turns, in toolChannels when that is set. The tools run unsandboxed as the
  // gateway user. An entry the connector's access rules turn away never gets
  // a turn, so it does nothing.
  const toolSenderEntries = connectorIds
    .map((connectorId) => ({ connectorId, senders: connectorToolSenders(config, connectorId), channels: connectorToolChannels(config, connectorId) }))
    .filter((entry) => entry.senders.length > 0);
  if (toolSenderEntries.length > 0) {
    check(
      checks,
      "info",
      "connectors.tool_senders",
      "Connectors with toolSenders give those senders the agent's tools",
      `${toolSenderEntries
        .map((entry) => `${entry.connectorId}: ${entry.senders.join(", ")} (tools in ${entry.channels.length ? entry.channels.map((channel) => `#${channel}`).join(", ") : "every channel; set toolChannels to limit them"})`)
        .join("; ")}: USER.md and memory are not put in their prompts, but their tools run unsandboxed as the gateway user and can read anything it can, USER.md, memory, transcripts and tokens included; list only trusted people, and use toolChannels to keep tools out of channels with outside members`,
    );
    const unreachable = toolSenderEntries.flatMap((entry) => {
      const section = (config?.channels as Record<string, unknown> | undefined)?.[entry.connectorId];
      const policy = { ...connectorAccessPolicyFromChannelConfig(section && typeof section === "object" ? (section as Record<string, unknown>) : undefined), allowedChats: undefined };
      return entry.senders
        .filter((sender) => !evaluateConnectorAccess(policy, { text: "", senderId: sender }).allowed)
        .map((sender) => `${entry.connectorId}: ${sender}`);
    });
    if (unreachable.length > 0) {
      check(
        checks,
        "warn",
        "connectors.tool_senders_unreachable",
        "toolSenders entries that allowedSenders doesn't let in have no effect",
        `${unreachable.join("; ")}: add them to channels.<id>.allowedSenders, or remove them from toolSenders`,
      );
    }
  }

  const knowledgebasesDir = knowledgebasesDirFromConfig(config, paths);
  const knowledgebases = discoverMindStoneKnowledgebases(knowledgebasesDir);
  const brokenKbs = knowledgebases.filter((kb) => kb.error);
  const unindexedKbs = knowledgebases.filter((kb) => !kb.error && !kb.indexed);
  if (knowledgebases.length === 0) {
    check(checks, "info", "knowledgebases.catalog", "No knowledgebases present", knowledgebasesDir);
  } else {
    check(
      checks,
      brokenKbs.length > 0 || unindexedKbs.length > 0 ? "warn" : "pass",
      "knowledgebases.catalog",
      "Knowledgebases load and are indexed",
      [
        `${knowledgebases.length} KB(s) at ${knowledgebasesDir}`,
        ...(brokenKbs.length ? [`broken: ${brokenKbs.map((kb) => kb.id).join(", ")}`] : []),
        ...(unindexedKbs.length ? [`not indexed (run mindstone kb ingest): ${unindexedKbs.map((kb) => kb.id).join(", ")}`] : []),
      ].join(" · "),
    );
  }

  // Agent descriptions (#452): the admin API refuses one that breaks the rule, but config.json can be edited by
  // hand. A text one then shows in the Console as an error its Admin didn't make, and none of them reaches system
  // status. Only when one is set.
  {
    const described = Object.entries(config?.agents ?? {}).filter(([, agent]) =>
      Boolean(agent) && typeof agent === "object" && Object.hasOwn(agent, "description") && (agent as { description?: unknown }).description !== null);
    const bad = described.flatMap(([id, agent]) => {
      const problem = agentDescriptionProblem((agent as { description?: unknown }).description);
      return problem ? [`agents.${id}.description ${problem}`] : [];
    });
    if (bad.length) {
      check(checks, "warn", "agents.description", "Agent descriptions follow the Console's rule", `${bad.join(" · ")}. Edit it in config.json, or in MindStone settings > Agent descriptions when the agent is listed there`);
    } else if (described.length) {
      check(checks, "pass", "agents.description", "Agent descriptions follow the Console's rule", `${described.length} set`);
    }
  }

  // Each agent's own persona (#534): it answers the agent's turns, and one that doesn't load fails them
  // closed (no skills, no knowledge bases). Only when an agent sets one.
  {
    const withPersona = Object.entries(config?.agents ?? {}).filter(([, agent]) =>
      Boolean(agent) && typeof agent === "object" && Object.hasOwn(agent, "persona") && (agent as { persona?: unknown }).persona !== null && (agent as { persona?: unknown }).persona !== undefined && (agent as { persona?: unknown }).persona !== "");
    if (withPersona.length) {
      const personasDir = personasDirFromConfig(config, paths);
      const bad = withPersona.flatMap(([id, agent]) => {
        const value = (agent as { persona?: unknown }).persona;
        if (typeof value !== "string") return [`agents.${id}.persona is not a persona id`];
        if (!value.trim()) return [`agents.${id}.persona is only spaces (use null or "" for no persona)`];
        const loaded = loadMindStonePersona(personasDir, value);
        if (!loaded.ok) return [`agents.${id}.persona ${JSON.stringify(value.slice(0, 64))} doesn't load: ${loaded.error}`];
        const onDisk = personaFolderCaseMismatch(personasDir, value);
        return onDisk ? [`agents.${id}.persona ${JSON.stringify(value.slice(0, 64))} differs in letter case from its folder ${personaFolderNameForMessage(onDisk)}`] : [];
      });
      if (bad.length) {
        check(checks, "warn", "agents.persona", "Agents' own personas load", `${bad.join(" · ")}. An agent whose persona doesn't load answers with no skills and no knowledge bases until it is fixed: change or clear agents.<id>.persona. A persona can't be created under an id the config already uses; if you add that folder by hand, the agent answers with it at once`);
      } else {
        check(checks, "pass", "agents.persona", "Agents' own personas load", withPersona.map(([id, agent]) => `${id}: ${String((agent as { persona?: unknown }).persona)}`).join(", "));
      }
    }
  }

  // Each agent's delegation switches (#534): the same rules the admin API checks, on the file as it is.
  {
    const withDelegation = Object.entries(config?.agents ?? {}).filter(([, agent]) =>
      Boolean(agent) && typeof agent === "object" && Object.hasOwn(agent, "delegation") && (agent as { delegation?: unknown }).delegation !== null && (agent as { delegation?: unknown }).delegation !== undefined);
    if (withDelegation.length) {
      const issues = agentDelegationIssues(config);
      if (issues.length) {
        check(checks, "warn", "agents.delegation", "Agents' delegation switches are valid", `${issues.join(" · ")}. A switch that isn't valid narrows delegation (the agent may be hidden or ask no one); fix it in config.json`);
      } else {
        check(checks, "pass", "agents.delegation", "Agents' delegation switches are valid", `${withDelegation.length} set`);
      }
    }
  }

  // Data classification (#324): no checks at all unless the block is in the config.
  if (config?.classification !== undefined && config?.classification !== null) {
    const agentModels: Record<string, string> = {};
    for (const id of Object.keys(config.agents ?? {})) agentModels[id] = resolveAgentModelId({ config, agentId: id });
    checks.push(...classificationDoctorChecks({ raw: config.classification, agentModels }));
  }

  check(
    checks,
    "info",
    "gateway.status",
    "Gateway live status check not run",
    `Configured endpoint: ${gateway.baseUrl}`,
  );

  const summary = summarize(checks);
  return { ok: summary.fail === 0, checks, summary };
}
