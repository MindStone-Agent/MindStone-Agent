/**
 * An agent's IDENTITY.md as the Agents page writes it (#534): the title writer a rename uses (shared with renaming from
 * chat, #543), and the file a new agent starts with.
 *
 * - Only a file inside `<config folder>/agents/` is ever written, found with every link followed (realpath), and never
 *   through a link: a host-set identity file elsewhere is the gateway host's to change. (Agent ids that differ only in
 *   letter case are refused before this: see core's agentIdCaseTwins.)
 * - Writes are atomic: the new text goes to a file beside it, which then replaces it.
 * - The title is the agent's name (the first `# ` line, as the identity loader reads it). A rename changes that line
 *   and nothing else; a pending file stays pending (the forming line is added when the title no longer says so).
 */
import { closeSync, existsSync, lstatSync, mkdirSync, openSync, readFileSync, realpathSync, renameSync, rmSync, writeSync } from "node:fs";
import { dirname, isAbsolute, join, relative, sep } from "node:path";
import { resolvePathRelativeToConfig } from "../config/load.js";
import { IDENTITY_FORMING_MARKER, isPendingMindStoneIdentity } from "./activation.js";

/** The longest starter identity the Agents page takes, in characters. */
export const AGENT_IDENTITY_TEXT_MAX_CHARS = 4000;

/** The agents folder beside the config file (`<config folder>/agents`), where page-made agents' files live. */
export function agentsFolder(configPath: string): string {
  return resolvePathRelativeToConfig("agents", configPath);
}

function isLink(path: string): boolean {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

function within(root: string, path: string): boolean {
  const rel = relative(root, path);
  return rel !== "" && !rel.startsWith(`..${sep}`) && rel !== ".." && !isAbsolute(rel);
}

/** Why a path can't be written by the Agents page: outside the agents folder (or through a link), or its folder missing. */
export type AgentFolderProblem = "outside_agents_folder" | "folder_missing";

/**
 * Whether a file may be written by the Agents page: it resolves inside the agents folder once every link on the way is
 * followed, and the file itself is not a link (one to nothing included). Undefined when it may; otherwise why not: a
 * folder that doesn't exist (one inside the agents folder by name) is told apart from one that leads elsewhere.
 */
export function agentFolderProblem(configPath: string, path: string): AgentFolderProblem | undefined {
  const root = agentsFolder(configPath);
  let realRoot: string;
  let parent: string;
  try {
    realRoot = realpathSync(root);
  } catch {
    return within(root, dirname(path)) || dirname(path) === root ? "folder_missing" : "outside_agents_folder";
  }
  try {
    parent = realpathSync(dirname(path));
  } catch {
    return within(root, join(dirname(path), "x")) ? "folder_missing" : "outside_agents_folder";
  }
  if (isLink(path)) return "outside_agents_folder";
  return within(realRoot, join(parent, "x")) ? undefined : "outside_agents_folder";
}

/** Whether a file may be written by the Agents page (agentFolderProblem finds nothing wrong). */
export function insideAgentsFolder(configPath: string, path: string): boolean {
  return agentFolderProblem(configPath, path) === undefined;
}

/** Write a file atomically: a new file beside it (never through a link), then a rename over it. */
function writeAtomic(path: string, text: string): void {
  const temp = join(dirname(path), `.${Date.now().toString(36)}-${process.pid}.identity.tmp`);
  const fd = openSync(temp, "wx", 0o644);
  try {
    writeSync(fd, text);
  } finally {
    closeSync(fd);
  }
  try {
    renameSync(temp, path);
  } catch (error) {
    rmSync(temp, { force: true });
    throw error;
  }
}

/** Text from a person, shown as text: a heading, setext underline or HTML comment in it can't pose as part of the file. */
function asData(text: string): string {
  return text
    .replace(/\r\n?/g, "\n")
    .replace(/^(\s*)#/gm, "$1\\#")
    .replace(/^(\s*)(=+|-+)(\s*)$/gm, "$1\\$2$3")
    .replace(/<!--/g, "<\\!--");
}

/** Why a rename can't write the agent's identity file. */
export type IdentityTitleProblem = "no_identity_file" | AgentFolderProblem;

export type IdentityTitleResult =
  | { ok: true; changed: boolean; undo: () => void }
  | { ok: false; reason: IdentityTitleProblem };

/** What is wrong with a starter identity's text, or undefined: control and format characters, except line breaks and tabs. */
export function agentIdentityTextProblem(text: string): string | undefined {
  if ([...text].length > AGENT_IDENTITY_TEXT_MAX_CHARS) return `is longer than ${AGENT_IDENTITY_TEXT_MAX_CHARS.toLocaleString("en-US")} characters`;
  if (/[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/u.test(text.replace(/[\n\t]/g, ""))) return "has a control or invisible character (only line breaks and tabs are kept)";
  return undefined;
}

/**
 * Where a rename would write, or why it can't: the agent's `identityPath` must be set (the name is read only through
 * it) and name a file inside the agents folder exactly as the disk has it (agentFolderProblem).
 */
export function agentIdentityTitlePath(configPath: string, identityPath: unknown): { ok: true; path: string } | { ok: false; reason: IdentityTitleProblem } {
  if (typeof identityPath !== "string" || !identityPath.trim()) return { ok: false, reason: "no_identity_file" };
  const path = resolvePathRelativeToConfig(identityPath, configPath);
  const problem = agentFolderProblem(configPath, path);
  return problem ? { ok: false, reason: problem } : { ok: true, path };
}

/** The text with its first `# ` title set to `# <name>` (one added at the top when it has none), nothing else changed. */
export function withIdentityTitle(markdown: string, name: string): string {
  const title = `# ${name.trim()}`;
  const lines = markdown.split("\n");
  const at = lines.findIndex((line) => line.trim().startsWith("# "));
  if (at === -1) return markdown.length ? `${title}\n\n${markdown}` : `${title}\n`;
  const ending = lines[at]!.endsWith("\r") ? "\r" : "";
  lines[at] = `${title}${ending}`;
  return lines.join("\n");
}

/**
 * Rename an agent (#534, #185): its IDENTITY.md title becomes `name`, and nothing else in the file changes. A file that
 * was pending (setup's scaffold, the installer's placeholder, or a forming file) gets the forming line under its title
 * when the new title would otherwise end that, so formation still runs on its first chat. A missing file is created
 * holding only the title.
 */
export function writeAgentIdentityTitle(params: { configPath: string; identityPath: unknown; name: string }): IdentityTitleResult {
  const where = agentIdentityTitlePath(params.configPath, params.identityPath);
  if (!where.ok) return where;
  const existed = existsSync(where.path);
  const before = existed ? readFileSync(where.path, "utf-8") : "";
  // Puts the file back as it was, for a rename whose config save then fails.
  const undo = () => {
    if (existed) writeAtomic(where.path, before);
    else rmSync(where.path, { force: true });
  };
  let after = withIdentityTitle(before, params.name);
  if (before.trim() && isPendingMindStoneIdentity(before) && !isPendingMindStoneIdentity(after)) {
    // The forming line goes right under the title, so the rest of the file is unchanged.
    after = after.replace(/^(# [^\n]*\n?)/m, (title) => `${title.endsWith("\n") ? title : `${title}\n`}${IDENTITY_FORMING_MARKER}\n`);
  }
  if (after === before) return { ok: true, changed: false, undo: () => undefined };
  writeAtomic(where.path, after);
  return { ok: true, changed: true, undo };
}

/**
 * A new agent's IDENTITY.md (#534), at `agents/<id>/IDENTITY.md`, titled with its name in both modes:
 * - `starter`: the Admin's short identity under the title, written as data;
 * - `formation`: the forming line and the agent's name and purpose, so its first chat forms the rest.
 * The folder is made here and must not hold a file already; it must resolve inside the agents folder.
 * Returns the folder made, so a failed save can take it away again.
 */
export function writeAgentIdentityScaffold(params: {
  configPath: string;
  agentId: string;
  name: string;
  purpose: string;
  identity: { mode: "starter"; text: string } | { mode: "formation" };
}): { folder: string; path: string } {
  const root = agentsFolder(params.configPath);
  mkdirSync(root, { recursive: true });
  const folder = join(root, params.agentId);
  mkdirSync(folder);
  const path = join(folder, "IDENTITY.md");
  if (!insideAgentsFolder(params.configPath, path)) {
    rmSync(folder, { recursive: true, force: true });
    throw new Error("the new agent's folder is not inside the agents folder");
  }
  const name = params.name.trim();
  const purpose = params.purpose.trim();
  const body = params.identity.mode === "starter"
    ? asData(params.identity.text).trim()
    : [IDENTITY_FORMING_MARKER, "", `You are ${name}.${purpose ? ` ${asData(purpose)}` : ""}`].join("\n");
  const text = body ? `# ${name}\n\n${body}\n` : `# ${name}\n`;
  const fd = openSync(path, "wx", 0o644);
  try {
    writeSync(fd, text);
  } finally {
    closeSync(fd);
  }
  return { folder, path };
}
