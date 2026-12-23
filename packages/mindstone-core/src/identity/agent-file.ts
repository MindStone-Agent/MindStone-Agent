/**
 * A configured agent's identity and user files (#674): where `agents.<id>.identityPath` and `agents.<id>.userPath`
 * lead, decided in one place. Every reader and writer of those files goes through resolveAgentFile: the identity
 * loader, activation, identity formation, the Agents page's view, rename and removal, setup, `mindstone config`, the
 * admin USER.md route and the doctor. `npm run check:agent-file-paths` fails when another source file resolves either
 * setting itself.
 *
 * - The path: the configured value, relative to the config's folder (an absolute value as it is). With `fallback`, an
 *   agent that sets none has the default `agents/<id>/IDENTITY.md` or `agents/<id>/USER.md`, only when its id is one
 *   folder name (isConfigId).
 * - The spelling (agentPathSpelling): a path inside `agents/` by name has every folder below `agents/` found by its
 *   exact name on disk, each in the one above it (agentFolder, agent-folder.ts). A path that reaches the agents folder
 *   another way (another letter case, a link, `agents/../AGENTS/`) must name every folder from `agents` down as the
 *   disk stores it. Otherwise the file is another folder's, perhaps another agent's: it is refused (`case_twin`, or
 *   `unreadable` when a folder can't be listed), and the caller neither reads nor writes it.
 * - Outside the agent's folder (`outside`): a configured value that is absolute or has a `..` in it. Such a path still
 *   loads (the host set it); the doctor warns, and the Agents page never gives a new agent one.
 *
 * A refusal never fails a config load: the agent runs without that file, and the doctor names it.
 */
import { realpathSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { resolvePathRelativeToConfig } from "../config/load.js";
import { agentFolder } from "../paths/agent-folder.js";
import { isConfigId } from "../security/config-ids.js";

/** Which of an agent's two files. */
export type AgentFileKind = "identity" | "user";

const SETTING = { identity: "identityPath", user: "userPath" } as const;
const DEFAULT_FILE = { identity: "IDENTITY.md", user: "USER.md" } as const;

/**
 * Why a file's path is refused: a folder stored under another spelling, or the agents folder reached from outside it (a
 * link or another name), or a folder that can't be listed. A link inside `agents/` named exactly is followed.
 */
export type AgentFileRefusal = "case_twin" | "unreadable";

export type AgentFile =
  | { ok: true; path: string; source: "configured" | "default"; outside: boolean }
  | { ok: false; reason: "unset" }
  /** `path` is where the setting leads, for comparisons and display only: it is never opened. */
  | { ok: false; reason: AgentFileRefusal; path: string; source: "configured" | "default"; outside: boolean };

/** The config setting that names an agent's file of this kind, for messages. */
export function agentFileSetting(kind: AgentFileKind): "identityPath" | "userPath" {
  return SETTING[kind];
}

/** The configured value, when it is non-empty text. */
function configuredValue(agent: unknown, kind: AgentFileKind): string | undefined {
  if (!agent || typeof agent !== "object" || Array.isArray(agent)) return undefined;
  const value = (agent as Record<string, unknown>)[SETTING[kind]];
  return typeof value === "string" && value ? value : undefined;
}

/** Whether a configured value leads outside the agent's folder: an absolute path, or one with a `..` in it. */
export function isOutsideAgentFolderValue(value: string): boolean {
  return isAbsolute(value) || value.split(/[\\/]+/).includes("..");
}

function inside(root: string, path: string): string | undefined {
  const rel = relative(root, path);
  return rel && rel !== ".." && !rel.startsWith(`..${sep}`) && !isAbsolute(rel) ? rel : undefined;
}

/**
 * Whether a path names its folders as the disk stores them, as far as they are in the agents folder (`agentsDir`):
 * undefined when it does (or never reaches the agents folder), otherwise why not.
 * - Inside `agentsDir` by name: each folder below it is looked up by its exact name in the one above (agentFolder).
 *   A folder not there yet ends the walk: nothing below it exists to be another's.
 * - Otherwise, when its deepest folder that exists is in the agents folder once links are followed: the folders from
 *   the agents folder down must be named as stored (each found by its exact name, as above), the path must name them
 *   so, and the agents folder itself `agents`. Another letter case, a link, or a climb back into it is refused.
 *   Which folder of the real path is the agents folder is decided by the disk's own identity of each (folderIdentity),
 *   never by spelling: Linux's realpath(3) keeps the case a name is given in, even in a casefold folder, so a real
 *   path there can spell the agents folder, or a folder below it, in another case.
 */
export function agentPathSpelling(agentsDir: string, path: string): AgentFileRefusal | undefined {
  const root = resolve(agentsDir);
  const target = resolve(path);
  const rel = inside(root, target);
  if (rel !== undefined) {
    let folder = root;
    for (const name of rel.split(sep).slice(0, -1)) {
      const found = agentFolder(folder, name);
      if (!found.ok) return found.reason === "missing" ? undefined : found.reason;
      folder = found.path;
    }
    return undefined;
  }
  const rootIdentity = folderIdentity(root);
  if (rootIdentity === undefined) return undefined;
  for (let folder = dirname(target); ; folder = dirname(folder)) {
    let real: string | undefined;
    try {
      real = realpathSync.native(folder);
    } catch {
      real = undefined;
    }
    if (real !== undefined) {
      // How many folders below the agents folder the real path is, found by identity; none: it isn't in it.
      let depth = 0;
      for (let at = real; folderIdentity(at) !== rootIdentity; at = dirname(at), depth += 1) {
        if (dirname(at) === at) return undefined;
      }
      const below = depth === 0 ? [] : real.split(sep).slice(-depth);
      let parent = root;
      for (const name of below) {
        const found = agentFolder(parent, name);
        if (!found.ok) return found.reason === "unreadable" ? "unreadable" : "case_twin";
        parent = found.path;
      }
      const named = folder.split(sep);
      const tail = named.slice(named.length - below.length);
      return below.every((name, at) => name === tail[at]) && named[named.length - below.length - 1] === basename(root) ? undefined : "case_twin";
    }
    if (dirname(folder) === folder) return undefined;
  }
}

/**
 * A folder's identity on its disk (device and inode, links followed), however its path is spelled; undefined when it
 * can't be read.
 */
function folderIdentity(path: string): string | undefined {
  try {
    const stat = statSync(path, { bigint: true });
    return `${stat.dev}:${stat.ino}`;
  } catch {
    return undefined;
  }
}

/**
 * Where an agent's file of this kind is, or why it can't be used (the rules at the top of this file). `agent` is the
 * agent's config entry; `agentId` is needed only with `fallback`.
 */
export function resolveAgentFile(params: { configPath: string; agentId?: string; agent: unknown; kind: AgentFileKind; fallback?: boolean }): AgentFile {
  const agentsDir = resolvePathRelativeToConfig("agents", params.configPath);
  const value = configuredValue(params.agent, params.kind);
  let path: string;
  let source: "configured" | "default";
  if (value !== undefined) {
    path = resolvePathRelativeToConfig(value, params.configPath);
    source = "configured";
  } else if (params.fallback && isConfigId(params.agentId)) {
    path = join(agentsDir, params.agentId, DEFAULT_FILE[params.kind]);
    source = "default";
  } else {
    return { ok: false, reason: "unset" };
  }
  const outside = value !== undefined && isOutsideAgentFolderValue(value);
  const refused = agentPathSpelling(agentsDir, path);
  return refused ? { ok: false, reason: refused, path, source, outside } : { ok: true, path, source, outside };
}

/** The sentence for a refused file, naming the setting (or the default file) and the agent. */
export function agentFileRefusalText(agentId: string, kind: AgentFileKind, source: "configured" | "default"): string {
  const what = source === "configured" ? `agents.${agentId.slice(0, 64)}.${SETTING[kind]}` : `agents/${agentId.slice(0, 64)}/${DEFAULT_FILE[kind]}`;
  return `${what} names a folder in agents/ that is stored under another spelling (another letter case or form), reaches agents/ from outside it (through a link or another name), or can't be read, so the file isn't used; use the folder's own name`;
}

/** Each configured file of each agent that the doctor names: one refused, or one outside the agent's folder. */
export function agentFileProblems(config: unknown, configPath: string): { agentId: string; setting: "identityPath" | "userPath"; problem: "refused" | "outside"; text: string }[] {
  const agents = (config as { agents?: unknown } | undefined)?.agents;
  if (!agents || typeof agents !== "object" || Array.isArray(agents)) return [];
  const problems: { agentId: string; setting: "identityPath" | "userPath"; problem: "refused" | "outside"; text: string }[] = [];
  for (const [agentId, agent] of Object.entries(agents as Record<string, unknown>)) {
    for (const kind of ["identity", "user"] as const) {
      const file = resolveAgentFile({ configPath, agentId, agent, kind });
      if (!file.ok && file.reason === "unset") continue;
      if (!file.ok) problems.push({ agentId, setting: SETTING[kind], problem: "refused", text: agentFileRefusalText(agentId, kind, "configured") });
      if (file.outside) {
        problems.push({ agentId, setting: SETTING[kind], problem: "outside", text: `agents.${agentId.slice(0, 64)}.${SETTING[kind]} is outside the agent's folder (an absolute path or one with ..). It still loads; the Agents page doesn't give a new agent such a path` });
      }
    }
  }
  return problems;
}

/**
 * An `identityPath` or `userPath` a write sets that resolveAgentFile refuses (a folder in `agents/` stored under another
 * spelling, reached from outside `agents/` through a link, or one that can't be listed): that path would open another
 * folder's files. Only a value the write sets or changes counts.
 */
export function configAgentFolderSpellingIssues(config: unknown, before: unknown, configPath: string): string[] {
  const agents = (config as { agents?: unknown } | undefined)?.agents;
  if (!agents || typeof agents !== "object" || Array.isArray(agents)) return [];
  const had = (before as { agents?: Record<string, unknown> } | undefined)?.agents ?? {};
  const issues: string[] = [];
  for (const [agentId, agent] of Object.entries(agents as Record<string, unknown>)) {
    if (!agent || typeof agent !== "object" || Array.isArray(agent)) continue;
    for (const kind of ["identity", "user"] as const) {
      const file = resolveAgentFile({ configPath, agentId, agent, kind });
      if (file.ok || file.reason === "unset") continue;
      const was = resolveAgentFile({ configPath, agentId, agent: had[agentId], kind });
      if (!was.ok && was.reason !== "unset" && was.path === file.path) continue;
      issues.push(agentFileRefusalText(agentId, kind, "configured"));
    }
  }
  return issues;
}
