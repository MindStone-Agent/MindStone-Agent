/**
 * The switch for Users' agents (#555): `GET /admin/users-agents` and `PUT /admin/users-agents`, the only admin route
 * that writes `multiUser` (PATCH /admin/config/<section> refuses it, and the raw editor goes through that route).
 *
 * - The admin gate runs first (the admin credential and the recorded role `admin`, #394).
 * - PUT needs the advanced-settings permission, and this very request signed by the Console with a key the gateway
 *   has (core planUsersAgentsChange): that signature is the proof the two keys match.
 * - The change itself is core's applyUsersAgentsChange: the key check, the doctor's would-fail checks, the migration
 *   and only then the flag, under the admin write lock.
 * - Turning on or off answers `restartRequired: true` with this process's `bootId`, so the Console can tell the
 *   restarted gateway from this one.
 */
import type { IncomingMessage, ServerResponse } from "node:http";
import {
  applyUsersAgentsChange,
  configuredConsoleKeyIds,
  overCapOwnerCount,
  readMultiUserMigrationMarker,
  usersAgentsChangeOf,
  usersAgentsState,
  USERS_AGENTS_CAP_LIMIT,
  type MindStoneConfig,
  type UsersAgentsAuditEvent,
} from "@mindstone-agent/core";

export type UsersAgentsRouteDeps = {
  sendJson: (res: ServerResponse, status: number, body: unknown) => void;
  readBody: (req: IncomingMessage, res: ServerResponse) => Promise<Record<string, unknown> | undefined>;
  readConfig: (configPath: string) => { config?: MindStoneConfig; error?: string };
  configEtagOf: (configPath: string) => string;
  ifMatchSatisfied: (header: string, etag: string) => boolean;
  advancedSettings: () => boolean;
  audit: (event: UsersAgentsAuditEvent) => void;
  /** The gateway's admin write lock (withAdminWriteLock). */
  adminLock: <T>(work: () => T | Promise<T>) => Promise<T>;
  /** This process's boot id (made once at start). */
  bootId: string;
  /** The key id this request's `request`-scope signature verified with, or undefined. */
  verifiedKid: (req: IncomingMessage) => string | undefined;
};

export async function handleUsersAgentsRequest(
  req: IncomingMessage,
  res: ServerResponse,
  where: { configPath: string; dataDir: string; userId: string | undefined },
  deps: UsersAgentsRouteDeps,
): Promise<void> {
  const unreadable = () => deps.sendJson(res, 503, { ok: false, error: "the config can't be read; fix it on the gateway host", code: "config_unreadable" });
  if (req.method === "GET") {
    const loaded = deps.readConfig(where.configPath);
    if (loaded.error) return unreadable();
    const marker = readMultiUserMigrationMarker(where.dataDir);
    const state = usersAgentsState(loaded.config);
    deps.sendJson(res, 200, {
      ok: true,
      ...state,
      // Owners over the cap, a count with no ids or names; null while Users' agents are off (the count isn't taken).
      overCapOwners: state.enabled ? overCapOwnerCount(where.dataDir, state.maxAgentsPerUser) : null,
      maxAgentsPerUserLimit: USERS_AGENTS_CAP_LIMIT,
      consoleKeyIds: configuredConsoleKeyIds(loaded.config),
      migration: marker.state === "ok" ? { state: "ok", version: marker.marker.version, steps: Object.keys(marker.marker.steps) } : { state: marker.state },
      bootId: deps.bootId,
      etag: deps.configEtagOf(where.configPath),
    });
    return;
  }
  if (req.method !== "PUT") {
    deps.sendJson(res, 405, { ok: false, error: "Users' agents are read with GET and switched with PUT" });
    return;
  }
  const userId = where.userId ?? null;
  const refuse = (status: number, code: string, error: string) => {
    deps.audit({ userId, action: "refused", status, target: "users_agents", reason: code, source: "console" });
    deps.sendJson(res, status, { ok: false, code, error });
  };
  const body = await deps.readBody(req, res);
  if (!body) return;
  const change = usersAgentsChangeOf(body);
  if ("ok" in change && change.ok === false) return refuse(change.status, change.code, change.text);
  const ifMatch = typeof req.headers["if-match"] === "string" ? req.headers["if-match"].trim() : undefined;
  await deps.adminLock(async () => {
    if (!deps.advancedSettings()) return refuse(403, "advanced", "switching Users' agents needs the advanced-settings permission");
    if (deps.readConfig(where.configPath).error) return unreadable();
    if (ifMatch && !deps.ifMatchSatisfied(ifMatch, deps.configEtagOf(where.configPath))) return refuse(412, "etag", "the config changed since you read it; reload and try again");
    const result = await applyUsersAgentsChange({
      configPath: where.configPath,
      dataDir: where.dataDir,
      change: change as Exclude<typeof change, { ok: false }>,
      facts: { source: "console", verifiedConsoleKeyId: deps.verifiedKid(req), env: process.env },
      userId,
      audit: deps.audit,
    });
    if (!result.ok) {
      deps.sendJson(res, result.status, { ok: false, code: result.code, error: result.text });
      return;
    }
    deps.sendJson(res, 200, {
      ok: true,
      ...result.after,
      actions: result.actions,
      restartRequired: result.restartRequired,
      bootId: deps.bootId,
      migration: result.migration,
      overCapOwners: result.overCapOwners,
      etag: deps.configEtagOf(where.configPath),
    });
  });
}
