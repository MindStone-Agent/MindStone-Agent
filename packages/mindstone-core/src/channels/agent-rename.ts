import { readFileSync } from "node:fs";
import { agentNameProblem } from "../config/agent-name.js";
import type { MindStoneConfig } from "../config/types.js";
import { isPlaceholderAgentName } from "../identity/activation.js";
import { resolveAgentFile } from "../identity/agent-file.js";
import { hasUserAgentIdPrefix, isReservedAgentId } from "../paths/agent.js";

/**
 * The agent's own name change, proposed from chat (#543): a `mindstone-name-proposal` block holding only `{"name": ...}`.
 * The target is never in the block: it is the agent whose conversation this is, set by the runtime. Approving it on the
 * Approvals page changes the agent's IDENTITY.md title through the Agents page's rename (one rule set for both), and
 * nothing else.
 */
export type AgentRenamePayload = {
  /** The agent renamed: the turn's agent, as the Agents page lists it (`default`'s alias resolved, see renameTargetOf). */
  agentId: string;
  /** The agent's name when it was proposed, as the Agents page shows it (the stand-in when it has none of its own). */
  from: string;
  fromIsPlaceholder: boolean;
  /** The new name, trimmed. */
  to: string;
};

/** Pending name changes kept at once, per agent: the instruction is on every owner turn, so an agent can't flood Approvals. */
export const MAX_PENDING_RENAMES = 1;

/** The one field a name proposal block may have. */
export const AGENT_RENAME_PROPOSAL_FIELDS: readonly string[] = ["name"];

/**
 * The standing instruction for the owner's turns (#543, #185): a name the user gives is proposed as a name change,
 * never carried by a persona. Nothing is written until an admin approves it.
 */
export const AGENT_RENAME_PROPOSAL_INSTRUCTIONS = [
  "# Proposing a name change",
  "When the user gives you a name, or asks you to change yours, propose it as a name change. Never propose a persona just to carry a name. Nothing changes until the owner approves it in the MindStone Console; approving it changes only the name you go by (on your replies, the header and the conversation list), not anything else you have written about yourself.",
  "Propose it by ending your reply with exactly one fenced code block, not inside any other block. Put it after your text, starting on a line of its own. Its first line is exactly ```mindstone-name-proposal (no space or line break between the backticks and the name, and nothing after the name), then one line of JSON holding only `name`, then a line of three backticks to close it. The JSON looks like this:",
  '{"name":"Wren"}',
  "The name is 1 to 60 characters of plain text on one line. The block is removed from what the user sees, so say in a sentence which name you proposed. Don't say yourself that it is up for approval or where to approve it: where the owner reads your reply, that is added for them. Keep using your current name until the owner has approved the new one.",
].join("\n");

/** A name block's field, or why it was refused. `onPurpose`: a field it may not have (never repaired). */
export function parseAgentRenameProposal(parsed: unknown): { name: string } | { error: string; onPurpose: boolean } {
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { error: 'it must be a JSON object with one field, "name"', onPurpose: false };
  // Any other field (an agent id, a path) is refused, not ignored: the block names only the new name, and always this agent.
  const extra = Object.keys(parsed as Record<string, unknown>).filter((key) => !AGENT_RENAME_PROPOSAL_FIELDS.includes(key));
  if (extra.length) return { error: "it has a field other than name (a name change names only the new name, and is always for this agent)", onPurpose: true };
  const value = (parsed as Record<string, unknown>).name;
  const problem = agentNameProblem(value);
  if (problem) return { error: plainReason(problem), onPurpose: false };
  return { name: (value as string).trim() };
}

/** A rule's sentence as the middle of a runtime note: lower-case start, no closing period. */
function plainReason(sentence: string): string {
  const trimmed = sentence.trim().replace(/\.$/, "");
  return trimmed ? `${trimmed[0]!.toLowerCase()}${trimmed.slice(1)}` : trimmed;
}

/** Characters that would make a name look different from what it is (the Agents page and the names route strip the same). */
const HIDDEN = /[\u0000-\u001F\u007F-\u009F\u200B-\u200F\u202A-\u202E\u2060-\u2069\uFEFF]/g;
const NAME_MAX = 80;

function markdownTitle(markdown: string): string | undefined {
  const title = markdown.split(/\r?\n/).map((line) => line.trim()).find((line) => line.startsWith("# "));
  return title?.replace(/^#\s+/, "").trim() || undefined;
}

/**
 * A configured agent's name as the Agents page shows it (#534): its IDENTITY.md title, read only through its own
 * `identityPath` (the one resolver), without hidden characters and at most 80 characters. With no such file, no title,
 * or a placeholder (setup's titles, or a scaffold), the agent has no name of its own yet (`nameIsPlaceholder`), and its
 * name is the Console's stand-in: "MindStone", or "MindStone (<id>)". The same rule as the gateway's Agents page view
 * (agents-api.ts nameOf, which the gateway's turns and the approve read); a turn outside the gateway (the CLI chat)
 * reads it here, and scripts/smoke-agent-rename.sh compares the two. A card whose `from` no longer matches is refused at
 * approve (`name_changed`), never applied.
 */
export function agentNameAsShown(config: MindStoneConfig | undefined, configPath: string, id: string): { name: string; nameIsPlaceholder: boolean } {
  const file = resolveAgentFile({ configPath, agentId: id, agent: config?.agents?.[id], kind: "identity" });
  let markdown: string | undefined;
  if (file.ok) {
    try {
      markdown = readFileSync(file.path, "utf-8");
    } catch {
      markdown = undefined;
    }
  }
  const title = markdown === undefined ? undefined : markdownTitle(markdown)?.replace(HIDDEN, "").trim();
  if (title && !isPlaceholderAgentName(markdown ?? "", title)) return { name: [...title].slice(0, NAME_MAX).join(""), nameIsPlaceholder: false };
  return { name: id === "default" ? "MindStone" : `MindStone (${id})`, nameIsPlaceholder: true };
}

/** Whether `id` is an agent the Agents page lists: an object entry under `agents`, not a User agent's id or a route word. */
function listedConfiguredAgent(config: MindStoneConfig | undefined, id: string): boolean {
  const agents = config?.agents;
  if (!agents || typeof agents !== "object" || Array.isArray(agents) || !Object.prototype.hasOwnProperty.call(agents, id)) return false;
  const entry: unknown = agents[id];
  return Boolean(entry) && typeof entry === "object" && !Array.isArray(entry) && !hasUserAgentIdPrefix(id) && !isReservedAgentId(id);
}

/**
 * Which agent a turn's name change renames: the turn's own agent when the Agents page lists it; else, for a turn on
 * `default` where only routing.defaultAgentId's agent is configured, that agent (the same agent under its alias).
 * Undefined when neither is listed: such a turn can't propose one.
 */
export function renameTargetOf(config: MindStoneConfig | undefined, turnAgentId: string | undefined): string | undefined {
  const id = turnAgentId ?? "default";
  if (listedConfiguredAgent(config, id)) return id;
  const alias = config?.routing?.defaultAgentId;
  if (id === "default" && typeof alias === "string" && alias !== "default" && listedConfiguredAgent(config, alias)) return alias;
  return undefined;
}

/** The agent a turn's name change is for, with its name now, or undefined when it can't propose one. */
export function agentRenameTarget(config: MindStoneConfig | undefined, configPath: string | undefined, turnAgentId: string | undefined): { agentId: string; name: string; isPlaceholder: boolean } | undefined {
  if (!configPath) return undefined;
  const agentId = renameTargetOf(config, turnAgentId);
  if (!agentId) return undefined;
  const shown = agentNameAsShown(config, configPath, agentId);
  return { agentId, name: shown.name, isPlaceholder: shown.nameIsPlaceholder };
}
