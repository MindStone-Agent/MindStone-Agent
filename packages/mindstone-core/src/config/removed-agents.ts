/**
 * Removed agents (#674, #675): the record the Agents page writes when an Admin removes a configured agent, and the one
 * answer every turn entry point gives a turn that still names one.
 *
 * The record is `<dataDir>/admin/removed-agents.json`, a list of `{ id, name, removedAt, usersCouldAsk }`, written only
 * by the gateway (atomically, mode 0600). `usersCouldAsk` says whether Users (not Admins) could use the agent just
 * before it was removed; an entry written without it reads as false.
 */
import { readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { shownInMessage } from "../security/shown.js";
import { AGENT_NAME_MAX_CHARS } from "./agent-name.js";
import type { MindStoneConfig } from "./types.js";

/** The code of the refusal a turn naming a removed agent gets, on every entry point. */
export const AGENT_REMOVED_CODE = "agent_removed";

/** The largest record read (1 MiB): a larger one is read as one that can't be read. */
export const REMOVED_AGENTS_MAX_BYTES = 1024 * 1024;

export type RemovedAgentEntry = { id: string; name?: string; removedAt?: string; usersCouldAsk?: boolean };

/** What reading the record gave: its entries (none when there is no file), or why it couldn't be read. */
export type RemovedAgentsRecord = { ok: true; entries: RemovedAgentEntry[] } | { ok: false; error: string };

/** Where removed configured agents are recorded: `<dataDir>/admin/removed-agents.json`. */
export function removedAgentsPath(dataDir: string): string {
  return join(dataDir, "admin", "removed-agents.json");
}

/**
 * The record of removed agents. A missing file is a record with no entries. A file that can't be read, isn't JSON,
 * isn't a list, or is larger than 1 MiB is `ok: false`, with a reason that never quotes the file. Entries without a
 * string `id` are left out, and a `name` that isn't a string is dropped.
 */
export function readRemovedAgentsRecord(dataDir: string): RemovedAgentsRecord {
  let text: string;
  try {
    if (statSync(removedAgentsPath(dataDir)).size > REMOVED_AGENTS_MAX_BYTES) return { ok: false, error: "it is larger than 1 MiB" };
    text = readFileSync(removedAgentsPath(dataDir), "utf-8");
  } catch (error) {
    const code = (error as NodeJS.ErrnoException | undefined)?.code;
    if (code === "ENOENT") return { ok: true, entries: [] };
    return { ok: false, error: `it can't be read (${typeof code === "string" ? code : "unknown error"})` };
  }
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return { ok: false, error: "it isn't valid JSON" };
  }
  if (!Array.isArray(value)) return { ok: false, error: "it isn't a list" };
  const entries: RemovedAgentEntry[] = [];
  for (const item of value) {
    if (!item || typeof item !== "object" || Array.isArray(item)) continue;
    const entry = item as Record<string, unknown>;
    if (typeof entry.id !== "string") continue;
    entries.push({
      id: entry.id,
      ...(typeof entry.name === "string" ? { name: entry.name } : {}),
      ...(typeof entry.removedAt === "string" ? { removedAt: entry.removedAt } : {}),
      ...(typeof entry.usersCouldAsk === "boolean" ? { usersCouldAsk: entry.usersCouldAsk } : {}),
    });
  }
  return { ok: true, entries };
}

export type RemovedAgentLookup = { state: "none" } | { state: "removed"; entry: RemovedAgentEntry } | { state: "unreadable"; error: string };

/**
 * Whether the agent a turn names is a removed one. A configured agent is never removed, whatever the record says (an
 * id made again, or re-added by hand); nor is `default`, which can't be removed. The record is read for every named id
 * but `default`, a configured one too (#779), so a hidden id and an unknown one make the same reads; the id is matched
 * exactly as written (not folded).
 */
export function removedAgentNamed(config: MindStoneConfig | undefined, namedId: string | undefined, dataDir: string): RemovedAgentLookup {
  if (!namedId || namedId === "default") return { state: "none" };
  // Read for every named id, a configured one too (#779): a User's hidden id and an unknown one then make the same
  // reads before the one answer. A configured id still wins.
  const record = readRemovedAgentsRecord(dataDir);
  if (!record.ok) return { state: "unreadable", error: record.error };
  const entry = record.entries.find((candidate) => candidate.id === namedId);
  if (config?.agents && Object.prototype.hasOwnProperty.call(config.agents, namedId)) return { state: "none" };
  return entry ? { state: "removed", entry } : { state: "none" };
}

/** The removed agent's name as a message shows it (one line, at most 60 characters), or undefined when it has none. */
function shownName(entry: RemovedAgentEntry): string | undefined {
  const name = typeof entry.name === "string" ? entry.name.trim() : "";
  if (!name) return undefined;
  const shown = shownInMessage(name, AGENT_NAME_MAX_CHARS);
  return shown.trim() ? shown : undefined;
}

function shownId(entry: RemovedAgentEntry): string {
  return shownInMessage(entry.id, AGENT_NAME_MAX_CHARS);
}

/** The refusal for a turn that names a removed agent: its code and one text for every asker. */
export function removedAgentRefusal(entry: RemovedAgentEntry): { code: string; text: string } {
  const name = shownName(entry);
  return { code: AGENT_REMOVED_CODE, text: `${name ?? `The agent ${shownId(entry)}`} was removed. Start a new chat with another agent.` };
}

/** The delegate tool's answer when the agent it was asked to hand a task to was removed: its reader is the model. */
export function removedAgentDelegateText(entry: RemovedAgentEntry): string {
  const name = shownName(entry);
  return `No task was handed over: ${name ? `${name} (${shownId(entry)})` : `the agent ${shownId(entry)}`} was removed. Hand the task to another agent or do it yourself.`;
}

/**
 * Whether a turn of this audience may address this agent by name (#137). The owner may address any. A Console user
 * who is not an admin may address every agent until an admin sets `routing.nonOwnerAgents`; then only the agents it
 * lists, and the agent with the id `default`. A value that is not a list of names limits them to `default`.
 */
export function mayAddressAgent(config: MindStoneConfig | undefined, agentId: string, audience: string): boolean {
  if (audience === "owner" || agentId === "default") return true;
  const allowed: unknown = config?.routing?.nonOwnerAgents;
  if (allowed === undefined) return true;
  return Array.isArray(allowed) && allowed.every((id) => typeof id === "string") && allowed.includes(agentId);
}
