/**
 * Admin-requested updates (#322 part C), the gateway's half.
 *
 * The gateway never updates anything itself. An admin's "Update" writes a small
 * request into the gateway's own data folder (`<dataDir>/admin/update-request.json`);
 * the host updater (deploy/updater/mindstone-updater.sh, installed with
 * `install-stack.sh --with-updater`) reads it with the host's docker, checks it,
 * installs the release by commit, health-checks and rolls back. The updater's
 * status is a host folder mounted read-only into the gateway
 * (MINDSTONE_UPDATE_STATUS_DIR), so the gateway can show it but never write it.
 */
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomBytes } from "node:crypto";
import { parseVersion } from "./update-check.js";

/** An updater that checked in more recently than this is installed and running. */
export const UPDATER_FRESH_MS = 10 * 60 * 1000;
/** States in which a new request is refused: one update at a time. */
const BUSY_STATES = new Set(["running", "rolling_back"]);
const STATE_NAMES = new Set(["running", "succeeded", "failed", "rolled_back", "rollback_failed", "rejected", "refused", "rolling_back"]);

export type UpdaterView = {
  /** An updater has checked in within UPDATER_FRESH_MS. */
  installed: boolean;
  lastSeen: string | null;
  /** The updater's last run, as it wrote it (fields it doesn't write are left out). */
  status: Record<string, unknown> | null;
  /** A request is waiting for the updater to pick it up. */
  pending: { version: string; requestedBy: string; at: string } | null;
  /**
   * What the installer left the host updater as (#453, MINDSTONE_UPDATER from the stack's .env): on, off (the
   * Admin chose --without-updater), or unavailable (the machine can't run it), so the Updates card can tell
   * them from "on but not checking in". Null on a stack the installer didn't make.
   */
  mode: "on" | "off" | "unavailable" | null;
  /** Present, and false, only when the updater's heartbeat says this Linux user doesn't linger (#453). */
  linger?: false;
};

export function updateRequestPath(dataDir: string): string {
  return join(dataDir, "admin", "update-request.json");
}

function statusDir(): string | null {
  const dir = process.env.MINDSTONE_UPDATE_STATUS_DIR;
  return dir && dir.trim() ? dir : null;
}

function readJsonFile(file: string, limit = 64 * 1024): unknown {
  try {
    const text = readFileSync(file, "utf8");
    if (text.length > limit) return null;
    return JSON.parse(text);
  } catch {
    return null;
  }
}

/** Only short, known fields of the updater's status are passed on, as text. */
function cleanStatus(raw: unknown): Record<string, unknown> | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const source = raw as Record<string, unknown>;
  const text = (value: unknown, max = 300) => (typeof value === "string" ? value.slice(0, max) : undefined);
  const state = text(source.state, 40);
  if (!state || !STATE_NAMES.has(state)) return null;
  const out: Record<string, unknown> = { state };
  for (const key of ["version", "fromVersion", "requestedBy", "startedAt", "finishedAt", "backup", "log", "error", "fromRef", "toRef", "fromConsoleRef", "toConsoleRef"]) {
    const value = text(source[key]);
    if (value !== undefined) out[key] = value;
  }
  return out;
}

export function readUpdaterView(dataDir: string, now: () => number = Date.now): UpdaterView {
  const dir = statusDir();
  const pendingRaw = readJsonFile(updateRequestPath(dataDir)) as { version?: unknown; requestedBy?: unknown; at?: unknown } | null;
  const pending = pendingRaw && typeof pendingRaw.version === "string" && typeof pendingRaw.requestedBy === "string" && typeof pendingRaw.at === "string"
    ? { version: pendingRaw.version, requestedBy: pendingRaw.requestedBy, at: pendingRaw.at }
    : null;
  const modeValue = process.env.MINDSTONE_UPDATER?.trim();
  const mode = modeValue === "on" || modeValue === "off" || modeValue === "unavailable" ? modeValue : null;
  if (!dir) return { installed: false, lastSeen: null, status: null, pending, mode };
  const heartbeat = readJsonFile(join(dir, "updater.json")) as { lastSeen?: unknown; linger?: unknown } | null;
  const lastSeen = typeof heartbeat?.lastSeen === "string" ? heartbeat.lastSeen.slice(0, 40) : null;
  const seenAt = lastSeen ? Date.parse(lastSeen) : NaN;
  // An updater turned off or unavailable isn't one, whatever its last heartbeat (#453): a heartbeat written
  // before --without-updater stays fresh for a few minutes, and a request then would wait for nothing.
  const installed = mode !== "off" && mode !== "unavailable" && Number.isFinite(seenAt) && now() - seenAt < UPDATER_FRESH_MS && seenAt <= now() + 60_000;
  return {
    installed,
    lastSeen,
    status: cleanStatus(readJsonFile(join(dir, "status.json"))),
    pending,
    mode,
    // Only an explicit false: a macOS heartbeat has no such field, and its absence never means "doesn't linger".
    ...(heartbeat?.linger === false ? { linger: false as const } : {}),
  };
}

/** The states a run ends in: an update request's outcome. */
const FINISHED_STATES = new Set(["succeeded", "rolled_back", "rollback_failed", "failed", "refused", "rejected"]);

/**
 * The audit of an update's outcome (#453): `update_finished`, once per run, when the gateway first sees the
 * updater's finished status. The run is keyed by its version and finish time, kept in
 * `<dataDir>/admin/update-finished.key`, so reading the status again never audits it twice. The fields are
 * the updater's own, already cut short by cleanStatus. Returns whether it audited.
 */
export function auditFinishedUpdate(
  dataDir: string,
  status: Record<string, unknown> | null,
  audit: (entry: { requestedBy?: string; version?: string; fromVersion?: string; outcome: string; backup?: string; error?: string }) => void,
): boolean {
  const state = typeof status?.state === "string" ? status.state : undefined;
  if (!status || !state || !FINISHED_STATES.has(state) || typeof status.finishedAt !== "string") return false;
  const key = `${String(status.version ?? "")}|${status.finishedAt}`;
  const file = join(dataDir, "admin", "update-finished.key");
  try {
    if (readFileSync(file, "utf8").trim() === key) return false;
  } catch {
    // No run audited yet.
  }
  const text = (value: unknown) => (typeof value === "string" ? value : undefined);
  audit({
    requestedBy: text(status.requestedBy),
    version: text(status.version),
    fromVersion: text(status.fromVersion),
    outcome: state,
    backup: text(status.backup),
    error: text(status.error),
  });
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const temporary = `${file}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temporary, `${key}\n`, { mode: 0o600 });
  renameSync(temporary, file);
  return true;
}

export type ApplyDecision = { ok: true } | { ok: false; status: number; error: string; reason: string };

/** Whether an admin's update request for `version` can be recorded now. */
export function decideApply(input: {
  version: unknown;
  latestVersion: string | null;
  updateAvailable: boolean;
  advancedSettings: boolean;
  updater: UpdaterView;
}): ApplyDecision {
  if (typeof input.version !== "string" || !parseVersion(input.version) || input.version.startsWith("v") || input.version.length > 40) {
    return { ok: false, status: 400, error: "version must be a release version such as 0.3.0-beta", reason: "bad_version" };
  }
  if (!input.advancedSettings) {
    return { ok: false, status: 403, error: "updating the server needs the advanced-settings permission", reason: "advanced" };
  }
  if (!input.updater.installed) {
    return { ok: false, status: 409, error: "no host updater is running for this install; run install-stack.sh --with-updater on the host, or update with install-stack.sh", reason: "no_updater" };
  }
  if (!input.updateAvailable || input.latestVersion !== input.version) {
    return { ok: false, status: 409, error: "that version is not the newer release the last check found; check for updates first", reason: "not_latest" };
  }
  if (input.updater.pending) {
    return { ok: false, status: 409, error: "an update is already waiting for the updater", reason: "pending" };
  }
  const state = input.updater.status?.state;
  if (typeof state === "string" && BUSY_STATES.has(state)) {
    return { ok: false, status: 409, error: "an update is already under way", reason: "busy" };
  }
  return { ok: true };
}

/** Records the request (exactly version, requestedBy, at), atomically, mode 600. */
export function writeUpdateRequest(dataDir: string, request: { version: string; requestedBy: string; at: string }): void {
  const file = updateRequestPath(dataDir);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  const body = { version: request.version, requestedBy: request.requestedBy.slice(0, 100), at: request.at };
  const temporary = `${file}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temporary, `${JSON.stringify(body)}\n`, { mode: 0o600 });
  renameSync(temporary, file);
}

/** Withdraws a request the updater hasn't picked up yet. */
export function cancelUpdateRequest(dataDir: string): boolean {
  const file = updateRequestPath(dataDir);
  if (!existsSync(file)) return false;
  rmSync(file, { force: true });
  return true;
}
