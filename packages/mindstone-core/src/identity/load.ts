import { closeSync, constants, existsSync, fstatSync, openSync, readFileSync, readSync } from "node:fs";
import { join } from "node:path";
import type { MindStoneAgentConfig, LoadedMindStoneConfig } from "../config/index.js";
import type { MindStoneIdentity } from "./types.js";
import { agentFileRefusalText, resolveAgentFile } from "./agent-file.js";

export type LoadedMindStoneIdentity = {
  agentId: string;
  identityPath?: string;
  userPath?: string;
  identityExists: boolean;
  userExists: boolean;
  identity?: MindStoneIdentity;
  error?: string;
};

function extractMarkdownTitle(markdown: string): string | undefined {
  const title = markdown
    .split(/\r?\n/)
    .map((line) => line.trim())
    .find((line) => line.startsWith("# "));
  return title?.replace(/^#\s+/, "").trim() || undefined;
}

export function loadMindStoneIdentity(
  agentId: string,
  agentConfig: MindStoneAgentConfig,
  configPath: string,
): LoadedMindStoneIdentity {
  // Both files through the one resolver (#674, agent-file.ts): a file whose folder in agents/ is another's (stored
  // under another spelling, or reached from outside agents/ through a link) is neither read nor counted as there.
  const identityFile = resolveAgentFile({ configPath, agentId, agent: agentConfig, kind: "identity" });
  const userFile = resolveAgentFile({ configPath, agentId, agent: agentConfig, kind: "user" });
  const identityPath = identityFile.ok || identityFile.reason !== "unset" ? identityFile.path : undefined;
  const userPath = userFile.ok || userFile.reason !== "unset" ? userFile.path : undefined;
  const refusals = [
    !identityFile.ok && identityFile.reason !== "unset" ? agentFileRefusalText(agentId, "identity", identityFile.source) : undefined,
    !userFile.ok && userFile.reason !== "unset" ? agentFileRefusalText(agentId, "user", userFile.source) : undefined,
  ].filter((text): text is string => Boolean(text));
  const refused = refusals.length ? { error: refusals.join("; ") } : {};
  const identityExists = identityFile.ok ? existsSync(identityFile.path) : false;
  const userExists = userFile.ok ? existsSync(userFile.path) : false;

  if (!identityFile.ok || !identityExists) {
    return { agentId, identityPath, userPath, identityExists, userExists, ...refused };
  }

  try {
    const identityMarkdown = readFileSync(identityFile.path, "utf-8");
    const userMarkdown = userFile.ok && userExists ? readFileSync(userFile.path, "utf-8") : undefined;
    return {
      agentId,
      identityPath,
      userPath,
      identityExists,
      userExists,
      ...refused,
      identity: {
        agentId,
        name: extractMarkdownTitle(identityMarkdown) ?? agentConfig.id,
        identityMarkdown,
        userMarkdown,
      },
    };
  } catch (error) {
    return {
      agentId,
      identityPath,
      userPath,
      identityExists,
      userExists,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

export function loadConfiguredIdentities(loadedConfig: LoadedMindStoneConfig): LoadedMindStoneIdentity[] {
  const agents = loadedConfig.config?.agents ?? {};
  return Object.entries(agents).map(([agentId, agentConfig]) =>
    loadMindStoneIdentity(agentId, agentConfig, loadedConfig.path),
  );
}

/** The most of a User agent's IDENTITY.md or USER.md read into a turn. */
export const USER_AGENT_IDENTITY_MAX_BYTES = 64 * 1024;

/**
 * A file in a User agent's folder, read without following a link (#391): a link, a folder, anything but a regular
 * file, or a file that can't be opened is undefined. At most USER_AGENT_IDENTITY_MAX_BYTES are read.
 */
export function readUserAgentFileNoFollow(path: string): string | undefined {
  let fd: number | undefined;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    if (!stat.isFile()) return undefined;
    const buffer = Buffer.alloc(Math.min(stat.size, USER_AGENT_IDENTITY_MAX_BYTES));
    let read = 0;
    while (read < buffer.length) {
      const got = readSync(fd, buffer, read, buffer.length - read, read);
      if (got <= 0) break;
      read += got;
    }
    return buffer.subarray(0, read).toString("utf-8");
  } catch {
    return undefined;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

/**
 * A User agent's identity (#391, design §4.1 rows 13-14): `IDENTITY.md` and `USER.md` in its own folder
 * (`<dataDir>/agents/<id>/`), each read without following a link. The name is IDENTITY.md's first `# ` title, else
 * `fallbackName` (the agent record's name). No identity file: undefined.
 */
export function loadUserAgentIdentity(agentId: string, agentRoot: string, fallbackName: string): LoadedMindStoneIdentity {
  const identityPath = join(agentRoot, "IDENTITY.md");
  const userPath = join(agentRoot, "USER.md");
  const identityMarkdown = readUserAgentFileNoFollow(identityPath);
  const userMarkdown = readUserAgentFileNoFollow(userPath);
  const base = { agentId, identityPath, userPath, identityExists: identityMarkdown !== undefined, userExists: userMarkdown !== undefined };
  if (identityMarkdown === undefined) return base;
  return {
    ...base,
    identity: {
      agentId,
      name: extractMarkdownTitle(identityMarkdown) ?? fallbackName,
      identityMarkdown,
      userMarkdown: userMarkdown?.trim() ? userMarkdown : undefined,
    },
  };
}
