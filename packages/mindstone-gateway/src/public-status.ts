/**
 * The body of GET /status: the system status without host paths.
 *
 * GET /status answers every holder of the service credential, an app making
 * scoped runs included. GET /admin/status and `mindstone status` on the host
 * keep the full status (`getMindStoneSystemStatus`), paths included.
 */
import { dirname, parse, resolve, sep } from "node:path";
import type { MindStoneSystemStatus } from "@mindstone-agent/core";

/** What a free-text error or warning becomes here: its text can quote a host path. */
export const STATUS_DETAIL_ON_HOST = "details are in mindstone status --json on the gateway host";

/** Keys that name a filesystem location: path, dir, file, and names ending in Path, Dir or File. */
const PATH_KEY = /^(?:path|dir|file)$|[a-z0-9](?:Path|Dir|File)$/;

/** Values that are URL routes, not host paths, whatever their key. */
const ROUTE_LOCATIONS = /^(?:webchat\.path|gateway\.routes\.[^.]+)$/;

function isAbsolutePathText(value: string): boolean {
  return value.startsWith("/") || /^[A-Za-z]:[\\/]/.test(value) || value.startsWith("\\\\");
}

/** The runtime's own directories and files, resolved; the filesystem root is never one. */
function runtimeRoots(status: MindStoneSystemStatus): string[] {
  const candidates = [...Object.values(status.paths), dirname(status.config.path)];
  const roots = candidates
    .filter((value): value is string => typeof value === "string" && isAbsolutePathText(value))
    .map((value) => resolve(value))
    .filter((value) => value !== parse(value).root);
  return [...new Set(roots)];
}

function isUnderRoot(value: string, roots: string[]): boolean {
  const resolved = resolve(value);
  return roots.some((root) => resolved === root || resolved.startsWith(root.endsWith(sep) ? root : `${root}${sep}`));
}

/**
 * A copy of `value` without host paths. A string is dropped (its key removed,
 * or the item taken out of its list) when it is an absolute path and either
 * its key names a location (PATH_KEY) or it is one of `roots` or below one.
 * URL routes (ROUTE_LOCATIONS) are kept.
 */
export function dropHostPaths(value: unknown, roots: string[], key = "", location = ""): unknown {
  if (typeof value === "string") {
    if (ROUTE_LOCATIONS.test(location) || !isAbsolutePathText(value)) return value;
    return PATH_KEY.test(key) || isUnderRoot(value, roots) ? undefined : value;
  }
  if (Array.isArray(value)) {
    return value.map((item) => dropHostPaths(item, roots, key, location)).filter((item) => item !== undefined);
  }
  if (value && typeof value === "object") {
    const kept: Record<string, unknown> = {};
    for (const [childKey, child] of Object.entries(value as Record<string, unknown>)) {
      const copy = dropHostPaths(child, roots, childKey, location ? `${location}.${childKey}` : childKey);
      if (copy !== undefined) kept[childKey] = copy;
    }
    return kept;
  }
  return value;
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
