/**
 * The body of GET /status: the system status without host paths.
 *
 * GET /status answers every holder of the service credential, an app making
 * scoped runs included. GET /admin/status and `mindstone status` on the host
 * keep the full status (`getMindStoneSystemStatus`), paths included.
 */
import { realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, parse, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import type { MindStoneSystemStatus } from "@mindstone-agent/core";

/** What a free-text error or warning becomes here: its text can quote a host path. */
export const STATUS_DETAIL_ON_HOST = "details are in mindstone status --json on the gateway host";

/**
 * Keys that name a filesystem location, in any letter case: path, dir, file,
 * root, cwd, home, folder and directory (paths, dirs and files too), and names
 * ending in Path, Dir, File, Root, Folder or Directory (or Paths, Dirs, Files).
 */
const PATH_KEY = /^(?:paths?|dirs?|files?|root|cwd|home|folder|directory)$|[a-z0-9](?:Paths?|Dirs?|Files?|Root|Folder|Directory)$/i;

/** Values that are URL routes, not host paths, whatever their key. */
const ROUTE_LOCATIONS = /^(?:webchat\.path|gateway\.routes\.[^.]+)$/;

/** How deep dropHostPaths goes. A status is a few levels deep; anything nested deeper is dropped. */
export const STATUS_WALK_MAX_DEPTH = 64;

/** An absolute path: `/…`, a drive letter, `\\…`, a `file:` URL, or `~` and what is below it. */
function isAbsolutePathText(value: string): boolean {
  return value.startsWith("/") || /^[A-Za-z]:[\\/]/.test(value) || value.startsWith("\\\\")
    || /^file:/i.test(value) || value === "~" || value.startsWith("~/") || value.startsWith("~\\");
}

/** The filesystem path an absolute path text names: a `file:` URL's path, `~` as the home directory. */
function asFilesystemPath(value: string): string {
  if (/^file:/i.test(value)) {
    try {
      return fileURLToPath(value);
    } catch {
      // Not a URL Node can read as a local file: compare what follows the scheme and its slashes.
      return value.replace(/^file:\/*/i, "/");
    }
  }
  if (value === "~" || value.startsWith("~/") || value.startsWith("~\\")) return join(homedir(), value.slice(1));
  return value;
}

/**
 * The runtime's own directories and files, resolved, each also in its real
 * form (symlinks followed) when it exists; the filesystem root is never one.
 */
function runtimeRoots(status: MindStoneSystemStatus): string[] {
  const candidates = [...Object.values(status.paths), dirname(status.config.path)];
  const resolved = candidates
    .filter((value): value is string => typeof value === "string" && isAbsolutePathText(value))
    .map((value) => resolve(asFilesystemPath(value)));
  const real = resolved.flatMap((value) => {
    try {
      return [realpathSync(value)];
    } catch {
      // A root that does not exist (or can't be read) has no real form.
      return [];
    }
  });
  return [...new Set([...resolved, ...real])].filter((value) => value !== parse(value).root);
}

function isUnderRoot(value: string, roots: string[]): boolean {
  const resolved = resolve(asFilesystemPath(value));
  return roots.some((root) => resolved === root || resolved.startsWith(root.endsWith(sep) ? root : `${root}${sep}`));
}

/**
 * A copy of `value` without host paths. A string is dropped (its key removed,
 * or the item taken out of its list) when it is an absolute path and either
 * its key names a location (PATH_KEY) or it is one of `roots` or below one.
 * URL routes (ROUTE_LOCATIONS) are kept. A value nested deeper than
 * STATUS_WALK_MAX_DEPTH is dropped, and so is an object or list found inside
 * itself, so no input makes this run without end. Every own key is copied as
 * an ordinary one, `__proto__` included.
 */
export function dropHostPaths(value: unknown, roots: string[], key = "", location = ""): unknown {
  return walkStatusValue(value, roots, key, location, 0, new Set());
}

function walkStatusValue(value: unknown, roots: string[], key: string, location: string, depth: number, ancestors: Set<object>): unknown {
  if (typeof value === "string") {
    if (ROUTE_LOCATIONS.test(location) || !isAbsolutePathText(value)) return value;
    return PATH_KEY.test(key) || isUnderRoot(value, roots) ? undefined : value;
  }
  if (!value || typeof value !== "object") return value;
  if (depth >= STATUS_WALK_MAX_DEPTH || ancestors.has(value)) return undefined;
  ancestors.add(value);
  try {
    if (Array.isArray(value)) {
      return value.map((item) => walkStatusValue(item, roots, key, location, depth + 1, ancestors)).filter((item) => item !== undefined);
    }
    const kept: Record<string, unknown> = {};
    for (const [childKey, child] of Object.entries(value as Record<string, unknown>)) {
      const copy = walkStatusValue(child, roots, childKey, location ? `${location}.${childKey}` : childKey, depth + 1, ancestors);
      // Defined, never assigned: assigning to "__proto__" would set the copy's prototype.
      if (copy !== undefined) Object.defineProperty(kept, childKey, { value: copy, enumerable: true, writable: true, configurable: true });
    }
    return kept;
  } finally {
    ancestors.delete(value);
  }
}

const detail = (text: string | undefined): { error?: string } => (text ? { error: STATUS_DETAIL_ON_HOST } : {});

/**
 * The system status for GET /status. The blocks that hold host paths are
 * written field by field, without them: no `paths`, no config path, no
 * identity or user file path, no transcript, persona, skill or knowledgebase
 * directory, no handoff or database path, no Pi directories. An agent's
 * `description` is left out too (GET /admin/status carries it). A free-text
 * error or warning is replaced by one fixed sentence. The blocks made of
 * settings only (gateway, webchat, contextManagement, routing) are copied
 * whole. `dropHostPaths` then goes over the result, so a path field added to
 * the status later is not published by default.
 */
export function publicSystemStatus(status: MindStoneSystemStatus): Record<string, unknown> {
  const sqlite = status.memory.sqlite;
  const pi = status.piSessionSafety;
  const copy = {
    ok: status.ok,
    config: {
      exists: status.config.exists,
      agentCount: status.config.agentCount,
      ...detail(status.config.error),
    },
    // The name is what a signed-in user already sees in the client's model menu.
    agents: status.agents.map((agent) => ({
      agentId: agent.agentId,
      configuredId: agent.configuredId,
      identityExists: agent.identityExists,
      userExists: agent.userExists,
      name: agent.name,
      ...detail(agent.error),
    })),
    transcripts: {
      sessionCount: status.transcripts.sessionCount,
      entryCount: status.transcripts.entryCount,
    },
    handoff: {
      exists: status.handoff.exists,
      bytes: status.handoff.bytes,
      updatedAt: status.handoff.updatedAt,
      sha256: status.handoff.sha256,
      tokenEstimate: status.handoff.tokenEstimate,
    },
    gateway: status.gateway,
    webchat: status.webchat,
    memory: {
      sqlite: {
        present: sqlite.present,
        sources: sqlite.sources,
        chunks: sqlite.chunks,
        embeddedChunks: sqlite.embeddedChunks,
        duplicateTextChunks: sqlite.duplicateTextChunks,
        vectorBackend: sqlite.vectorBackend,
        sqliteVec: {
          available: sqlite.sqliteVec.available,
          version: sqlite.sqliteVec.version,
          ...detail(sqlite.sqliteVec.error),
        },
        updatedAt: sqlite.updatedAt,
        bloat: sqlite.bloat,
        ...detail(sqlite.error),
      },
    },
    contextManagement: status.contextManagement,
    routing: status.routing,
    piSessionSafety: {
      routingMode: pi.routingMode,
      active: pi.active,
      usesGlobalPiAgentDir: pi.usesGlobalPiAgentDir,
      globalDirIsContainersOwn: pi.globalDirIsContainersOwn,
      resumeCap: pi.resumeCap,
      compaction: pi.compaction,
      builtinTools: pi.builtinTools,
      projectResourcesTrusted: pi.projectResourcesTrusted,
    },
    personas: {
      count: status.personas.count,
      brokenCount: status.personas.brokenCount,
      configuredActive: status.personas.configuredActive,
      routeRules: status.personas.routeRules,
      resolvedForDefaultSession: status.personas.resolvedForDefaultSession,
    },
    skills: {
      builtinCount: status.skills.builtinCount,
      installedCount: status.skills.installedCount,
      draftCount: status.skills.draftCount,
      brokenCount: status.skills.brokenCount,
    },
    knowledgebases: {
      count: status.knowledgebases.count,
      indexedCount: status.knowledgebases.indexedCount,
      brokenCount: status.knowledgebases.brokenCount,
      entryCount: status.knowledgebases.entryCount,
    },
    connectors: status.connectors.map((connector) => ({
      connectorId: connector.connectorId,
      configured: connector.configured,
      enabled: connector.enabled,
      credential: {
        configured: connector.credential.configured,
        present: connector.credential.present,
        source: connector.credential.source,
        ...detail(connector.credential.error),
        ...(connector.credential.warning ? { warning: STATUS_DETAIL_ON_HOST } : {}),
      },
      ...(connector.sendPolicy
        ? {
            sendPolicy: {
              effective: connector.sendPolicy.effective,
              overridden: connector.sendPolicy.overridden,
              ...(connector.sendPolicy.warning ? { warning: STATUS_DETAIL_ON_HOST } : {}),
            },
          }
        : {}),
      runtime: {
        connectorId: connector.runtime.connectorId,
        state: connector.runtime.state,
        startedAt: connector.runtime.startedAt,
        stoppedAt: connector.runtime.stoppedAt,
        inboundCount: connector.runtime.inboundCount,
        deniedCount: connector.runtime.deniedCount,
        updatedAt: connector.runtime.updatedAt,
        ...(connector.runtime.lastError ? { lastError: STATUS_DETAIL_ON_HOST } : {}),
      },
      queue: {
        connectorId: connector.queue.connectorId,
        pending: connector.queue.pending,
        delivered: connector.queue.delivered,
        dead: connector.queue.dead,
        ...detail(connector.queue.error),
      },
    })),
  };
  return dropHostPaths(copy, runtimeRoots(status)) as Record<string, unknown>;
}
