/**
 * The switch for Users' agents (#555): the one place that decides and applies every change to `multiUser.enabled`
 * and `multiUser.maxAgentsPerUser`. The gateway's PUT /admin/users-agents and `mindstone config --section multiUser`
 * both call applyUsersAgentsChange; nothing else writes the key (PATCH /admin/config/<section> refuses it).
 *
 * Turning on: the Console's key is checked first (a usable key on the gateway, and, from the Console, this very
 * request verified with one of them), then the checks the doctor would fail with the flag on, then the migration
 * (its marker written whole), and only then the flag. A request that arrives in between sees the flag still off.
 * Turning off writes the flag off and nothing else: every User agent's folder, the index and its approvals stay on
 * disk, unread. A lowered cap removes nothing: an owner over it keeps every agent and can't create more.
 */
import { existsSync, mkdirSync, appendFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { loadMindStoneConfig } from "../config/load.js";
import { withFileLock } from "../config/file-lock.js";
import { writeFileAtomicSync } from "../config/write.js";
import { validateMindStoneConfig, writeMindStoneConfig } from "../wizard/config.js";
import {
  MULTI_USER_MIGRATION_VERSION,
  multiUserEnabled,
  multiUserMigrationMarkerPath,
  readMultiUserMigrationMarker,
  readUserAgentIndex,
  reservedConfigAgentIdCount,
} from "../paths/agent.js";
import { DEFAULT_MAX_AGENTS_PER_USER, MAX_AGENTS_PER_USER_LIMIT, maxAgentsPerUser } from "../paths/user-agent-index.js";
import { consoleIdentityKeyEntries, consoleIdentityKeyId, consoleIdentityRawKey, consoleIdentityUsableKeyCount } from "../security/console-identity.js";

/** Who asks for the change: the Console (through the gateway's route), `mindstone config`, or the stack installer. */
export type UsersAgentsSource = "console" | "cli" | "installer";

/** What to change: either or both. The cap is checked by the config validator (a whole number from 1 to 1000). */
export type UsersAgentsChange = { enabled?: boolean; maxAgentsPerUser?: unknown };

/**
 * What the caller can vouch for. From the Console, `verifiedConsoleKeyId` is the key id this request's signature
 * verified with (undefined when it didn't verify): the Console just signed it and the gateway checked it, which is the
 * proof that the Console's private key and the gateway's public key match. The CLI and the installer can't see the
 * Console's private key, so they check only that the gateway has a usable key configured; neither they nor the doctor
 * can show that it is the Console's (only a request the Console signs can).
 */
export type UsersAgentsFacts = { source: UsersAgentsSource; verifiedConsoleKeyId?: string; env?: NodeJS.ProcessEnv };

export type UsersAgentsRefusalCode =
  | "invalid_body"
  | "config_unreadable"
  | "config_missing"
  | "console_key_missing"
  | "console_not_signing"
  | "reserved_ids"
  | "marker_bad"
  | "test_pause_set"
  | "cap_invalid"
  | "invalid_config";

export type UsersAgentsRefusal = { ok: false; status: number; code: UsersAgentsRefusalCode; text: string };

export type UsersAgentsState = { enabled: boolean; maxAgentsPerUser: number };

export type UsersAgentsPlan = {
  ok: true;
  next: MindStoneConfig;
  before: UsersAgentsState;
  after: UsersAgentsState;
  /** In the order they are audited. */
  actions: Array<"turned_on" | "turned_off" | "cap_changed">;
  /** The migration runs whenever the result is on (each step once, by its marker). */
  migrate: boolean;
  /** The key id the Console's request verified with, when it came from the Console. */
  kid: string | null;
  /** How many owners have more agents than the new cap (a count, never names); only read when the result is on. */
  overCapOwners: number;
};

export type UsersAgentsAuditEvent = Record<string, unknown> & { action: string };

/** The plain sentences (#555 plan 2.6). */
export const USERS_AGENTS_TEXT = {
  keyMissing: "Users' agents need the Console's signing key, and this gateway has none. On the Docker stack, run the installer again with a Console release that signs; it sets up the key. On a native install, follow step B5.7 in the README. Nothing was changed.",
  notSigning: "This Console's signing key doesn't match the gateway's. Run the installer again (Docker stack), or check step B5.7 (native). Nothing was changed.",
  reservedIds: "Some agent ids in the config start with \"ua-\", which is kept for Users' agents. Rename them on the gateway host first. Nothing was changed.",
  markerBad: "The multi-user migration marker can't be read. Fix or remove it on the gateway host first (mindstone doctor names it). Nothing was changed.",
  testPause: "A test setting (MINDSTONE_TEST_TURN_PAUSE_FILE) is set in the gateway's environment. Unset it on the gateway host first. Nothing was changed.",
  turnOn: [
    "Every request the Console sends for a person must carry the Console's signature, and the Console's signing key is required.",
    "Each person can create their own agents, up to the limit. Each agent has its own memory, Documents and conversations, and Admins can't read them.",
    "Nothing is moved or deleted. You can turn this off again.",
    "The gateway restarts once. A chat that is running at that moment stops and needs sending again.",
  ],
  /**
   * Turning on before the stack first starts (the stack installer's --users-agents on, #555): turnOn's sentences
   * without the restart, since nothing runs yet. The same words as turnOn's first three.
   */
  turnOnBeforeFirstStart: [
    "Every request the Console sends for a person must carry the Console's signature, and the Console's signing key is required.",
    "Each person can create their own agents, up to the limit. Each agent has its own memory, Documents and conversations, and Admins can't read them.",
    "Nothing is moved or deleted. You can turn this off again.",
  ],
  turnOff: [
    "People's own agents stop answering. A conversation with one says that Users' agents are off on this install.",
    "Their agents, memory, Documents, conversations and approvals stay on this server, unchanged, and nobody reads them. They come back when you turn this on again.",
    "People keep chatting with the install's agent as they did before Users' agents were on.",
    "Signed identity stays on wherever a Console key is set. The gateway restarts once.",
  ],
} as const;

/** The answer to a turn that names a User agent while Users' agents are off (#555): never the default agent. */
export const USERS_AGENTS_OFF_CODE = "multi_user_off";
export const USERS_AGENTS_OFF_TEXT = "Users' agents are off on this install.";

/** The record-only migration steps this build runs (design section 13.1 and 13.5); later steps add their own names. */
export const USERS_AGENTS_MIGRATION_STEPS = ["defaultStore", "approvalsOwner"] as const;

/**
 * Tests only: with MINDSTONE_TEST_USERS_AGENTS_PAUSE_FILE set, the migration waits while that file exists (at most
 * 20 seconds), after writing `<file>.reached`, so a smoke can send requests while a turn-on is mid-migration. The
 * doctor fails while the variable is set.
 */
export const TEST_USERS_AGENTS_PAUSE_ENV = "MINDSTONE_TEST_USERS_AGENTS_PAUSE_FILE";

// The cap's handover (#395, design 5.1): once admin/user-policy.json is written, multiUser.maxAgentsPerUser only seeds
// its users.agents.max and admins.agents.max and is then ignored. #395 takes the cap over: this function then hands a
// cap change to the policy (or refuses it, naming the policy page), and the doctor says the config key is ignored.
const CAP_RULE = `multiUser.maxAgentsPerUser must be a whole number from 1 to ${MAX_AGENTS_PER_USER_LIMIT}`;

function refusal(status: number, code: UsersAgentsRefusalCode, text: string): UsersAgentsRefusal {
  return { ok: false, status, code, text };
}

/** The switch's state as the gateway reads it. */
export function usersAgentsState(config: MindStoneConfig | undefined): UsersAgentsState {
  return { enabled: multiUserEnabled(config), maxAgentsPerUser: maxAgentsPerUser(config) };
}

/**
 * How many owners have more agents than `cap` (a count, never names; an owner at the cap is not over, and an owner counts
 * once however many agents they have). The change's answer (PUT) and the settings read (GET) both use this one rule.
 */
export function overCapOwnerCount(dataDir: string, cap: number): number {
  const counts = new Map<string, number>();
  for (const agent of readUserAgentIndex(dataDir).agents) counts.set(agent.ownerKey, (counts.get(agent.ownerKey) ?? 0) + 1);
  return [...counts.values()].filter((count) => count > cap).length;
}

/** The ids of the Console keys the gateway verifies with (the short hex the doctor prints). */
export function configuredConsoleKeyIds(config: MindStoneConfig | undefined): string[] {
  return [...new Set(consoleIdentityKeyEntries(config).map(consoleIdentityRawKey).filter((raw): raw is Buffer => raw !== undefined).map(consoleIdentityKeyId))];
}

/** A body is exactly `{ enabled?, maxAgentsPerUser? }`, with at least one; `enabled` true or false. */
export function usersAgentsChangeOf(body: unknown): UsersAgentsChange | UsersAgentsRefusal {
  const bad = refusal(400, "invalid_body", "the body must be { enabled?: true or false, maxAgentsPerUser?: a whole number from 1 to 1000 }, with at least one");
  if (!body || typeof body !== "object" || Array.isArray(body)) return bad;
  const keys = Object.keys(body);
  if (keys.length === 0 || keys.some((key) => key !== "enabled" && key !== "maxAgentsPerUser")) return bad;
  const value = body as { enabled?: unknown; maxAgentsPerUser?: unknown };
  if (Object.hasOwn(value, "enabled") && typeof value.enabled !== "boolean") return bad;
  return { ...(Object.hasOwn(value, "enabled") ? { enabled: value.enabled as boolean } : {}), ...(Object.hasOwn(value, "maxAgentsPerUser") ? { maxAgentsPerUser: value.maxAgentsPerUser } : {}) };
}

/**
 * Pure: what a change would do to this config, or why it is refused (with nothing changed). `dataDir` is read for the
 * migration marker and, with the result on, the agent index (a count of owners over the cap).
 */
export function planUsersAgentsChange(config: MindStoneConfig | undefined, change: UsersAgentsChange, facts: UsersAgentsFacts, dataDir: string): UsersAgentsPlan | UsersAgentsRefusal {
  const current = (config ?? {}) as MindStoneConfig;
  const before = usersAgentsState(current);
  // The Console's key, first. From the Console every change needs this very request verified with a configured key
  // (a signed Admin); the CLI and the installer need a usable key on the gateway to turn it on.
  const usable = consoleIdentityUsableKeyCount(current);
  const consoleKey = facts.source === "console" || change.enabled === true;
  if (consoleKey && usable < 1) return refusal(409, "console_key_missing", USERS_AGENTS_TEXT.keyMissing);
  let kid: string | null = null;
  if (facts.source === "console") {
    const verified = facts.verifiedConsoleKeyId;
    if (!verified || !configuredConsoleKeyIds(current).includes(verified)) return refusal(409, "console_not_signing", USERS_AGENTS_TEXT.notSigning);
    kid = verified;
  }
  // The checks the doctor would fail with the flag on (#555 Q14): refused, so turning on never lands on a known fail.
  if (change.enabled === true) {
    if (reservedConfigAgentIdCount(current) > 0) return refusal(409, "reserved_ids", USERS_AGENTS_TEXT.reservedIds);
    if (readMultiUserMigrationMarker(dataDir).state === "bad") return refusal(409, "marker_bad", USERS_AGENTS_TEXT.markerBad);
    if ((facts.env ?? process.env).MINDSTONE_TEST_TURN_PAUSE_FILE) return refusal(409, "test_pause_set", USERS_AGENTS_TEXT.testPause);
  }
  const stored = current.multiUser && typeof current.multiUser === "object" && !Array.isArray(current.multiUser) ? current.multiUser : {};
  const multiUser: Record<string, unknown> = { ...stored };
  if (change.enabled !== undefined) multiUser.enabled = change.enabled;
  if (Object.hasOwn(change, "maxAgentsPerUser")) multiUser.maxAgentsPerUser = change.maxAgentsPerUser;
  const next = { ...current, multiUser } as MindStoneConfig;
  let issues: string[];
  try {
    issues = validateMindStoneConfig(next, { before: current });
  } catch {
    issues = ["the new config has a value of the wrong type"];
  }
  if (issues.some((issue) => issue === CAP_RULE)) return refusal(422, "cap_invalid", CAP_RULE);
  if (issues.length > 0) return refusal(422, "invalid_config", `the change doesn't validate: ${issues.join("; ")}`);
  const after = usersAgentsState(next);
  const actions: UsersAgentsPlan["actions"] = [];
  if (!before.enabled && after.enabled) actions.push("turned_on");
  if (before.enabled && !after.enabled) actions.push("turned_off");
  if (Object.hasOwn(change, "maxAgentsPerUser") && before.maxAgentsPerUser !== after.maxAgentsPerUser) actions.push("cap_changed");
  const overCapOwners = after.enabled ? overCapOwnerCount(dataDir, after.maxAgentsPerUser) : 0;
  return { ok: true, next, before, after, actions, migrate: after.enabled, kid, overCapOwners };
}

async function testUsersAgentsPause(env: NodeJS.ProcessEnv): Promise<void> {
  const file = env[TEST_USERS_AGENTS_PAUSE_ENV];
  if (!file || !existsSync(file)) return;
  writeFileSync(`${file}.reached`, "");
  const until = Date.now() + 20_000;
  while (existsSync(file) && Date.now() < until) await new Promise<void>((resolve) => setTimeout(resolve, 50));
}

/**
 * The migration (design section 13), version 1: the steps this build knows, each run once by the marker. Both are
 * record-only: the default Admin agent's store is today's paths (13.1, no files move), and approvals already belong to
 * their owner by the read rule (13.5). The marker is written whole (a temporary file, renamed), mode 0600.
 */
export async function runUsersAgentsMigration(dataDir: string, env: NodeJS.ProcessEnv = process.env): Promise<{ version: number; steps: string[] }> {
  await testUsersAgentsPause(env);
  const read = readMultiUserMigrationMarker(dataDir);
  if (read.state === "bad") throw new Error(`the multi-user migration marker can't be read: ${read.reason}`);
  const steps: Record<string, string> = read.state === "ok" ? { ...read.marker.steps } : {};
  const now = new Date().toISOString();
  let ran = false;
  for (const step of USERS_AGENTS_MIGRATION_STEPS) {
    if (Object.hasOwn(steps, step)) continue;
    steps[step] = now;
    ran = true;
  }
  if (ran || read.state === "absent") {
    const path = multiUserMigrationMarkerPath(dataDir);
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    writeFileAtomicSync(path, `${JSON.stringify({ version: MULTI_USER_MIGRATION_VERSION, steps }, null, 2)}\n`, 0o600);
  }
  return { version: MULTI_USER_MIGRATION_VERSION, steps: Object.keys(steps) };
}

/** An admin audit line written outside the gateway (the CLI, the installer), in the gateway's line format. */
export function appendUsersAgentsAudit(dataDir: string, event: UsersAgentsAuditEvent, now: Date = new Date()): boolean {
  try {
    mkdirSync(join(dataDir, "admin"), { recursive: true, mode: 0o700 });
    appendFileSync(join(dataDir, "admin", "audit.jsonl"), `${JSON.stringify({ at: now.toISOString(), ...event })}\n`, { mode: 0o600 });
    return true;
  } catch {
    return false;
  }
}

export type UsersAgentsResult =
  | UsersAgentsRefusal
  | { ok: true; before: UsersAgentsState; after: UsersAgentsState; actions: UsersAgentsPlan["actions"]; migration: { version: number; steps: string[] } | null; restartRequired: boolean; overCapOwners: number };

/**
 * Plans and applies a change. Under the switch's file lock (`<config>.users-agents.lock`, so a CLI run and a gateway
 * write never interleave on this key): the plan, then (when the result is on) the migration, then the plan again on
 * the config as it is now, and the write. The flag is written only after the migration has finished. Every action,
 * and every refusal, is audited through `audit` (ids and counts only; `userId` is the caller's).
 */
export async function applyUsersAgentsChange(input: {
  configPath: string;
  dataDir: string;
  change: UsersAgentsChange;
  facts: UsersAgentsFacts;
  userId: string | null;
  audit: (event: UsersAgentsAuditEvent) => void;
}): Promise<UsersAgentsResult> {
  const { configPath, dataDir, change, facts } = input;
  const lockPath = `${configPath}.users-agents.lock`;
  const source = facts.source;
  const refused = (result: UsersAgentsRefusal): UsersAgentsRefusal => {
    input.audit({ userId: input.userId, action: "refused", status: result.status, target: "users_agents", reason: result.code, source });
    return result;
  };
  const planNow = (): UsersAgentsPlan | UsersAgentsRefusal => {
    const loaded = loadMindStoneConfig(configPath);
    if (loaded.error) return refusal(503, "config_unreadable", "the config can't be read; fix it on the gateway host");
    // Never a new config file: a path with no config is refused, so nothing is written there.
    if (!loaded.exists) return refusal(404, "config_missing", "there is no config file at that path; nothing was written");
    return planUsersAgentsChange(loaded.config, change, facts, dataDir);
  };
  const first = withFileLock(lockPath, "the Users' agents setting", planNow);
  if (!first.ok) return refused(first);
  let migration: { version: number; steps: string[] } | null = null;
  if (first.migrate) migration = await runUsersAgentsMigration(dataDir, facts.env ?? process.env);
  const plan = withFileLock(lockPath, "the Users' agents setting", () => {
    const again = planNow();
    if (!again.ok) return again;
    if (again.migrate && !migration) return refusal(409, "marker_bad", USERS_AGENTS_TEXT.markerBad);
    writeMindStoneConfig(configPath, again.next);
    return again;
  });
  if (!plan.ok) return refused(plan);
  for (const action of plan.actions) {
    if (action === "turned_on") input.audit({ userId: input.userId, action: "users_agents_turned_on", kid: plan.kid, cap: plan.after.maxAgentsPerUser, migration, source });
    if (action === "turned_off") input.audit({ userId: input.userId, action: "users_agents_turned_off", source });
    if (action === "cap_changed") input.audit({ userId: input.userId, action: "users_agents_cap_changed", from: plan.before.maxAgentsPerUser, to: plan.after.maxAgentsPerUser, overCapOwners: plan.overCapOwners, source });
  }
  return {
    ok: true,
    before: plan.before,
    after: plan.after,
    actions: plan.actions,
    migration,
    restartRequired: plan.actions.includes("turned_on") || plan.actions.includes("turned_off"),
    overCapOwners: plan.overCapOwners,
  };
}

export { DEFAULT_MAX_AGENTS_PER_USER as USERS_AGENTS_DEFAULT_CAP, MAX_AGENTS_PER_USER_LIMIT as USERS_AGENTS_CAP_LIMIT };
