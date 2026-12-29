/**
 * The Console's list of current Admins, for Teams approval cards (#786).
 *
 * A Teams card decides an approval only for a person whose Teams link says admin AND who is on a fresh list the
 * Console has signed and pushed (`POST /admin/teams/admins`): a link's role is a copy that can be stale, the list is
 * the Console's word now. The Console pushes it at boot, every 60 s and after each role change. The gateway holds one:
 * - accepted only with the purpose tag, a sequence above the last one held, and an issue time within
 *   TEAMS_ADMIN_LIST_SKEW_MS of the gateway's clock either way (replay is the sequence's job);
 * - good for TEAMS_ADMIN_LIST_TTL_MS from when the gateway received it (never from its issue time, so a list dated
 *   ahead never lasts longer); past that, or before the first push, no card is posted or decides.
 * The last sequence is kept on disk, so a restart never takes an older list. A Console whose database was restored
 * sends lower sequences: each is refused as "behind" (both numbers kept for `mindstone doctor`), until the host
 * operator resets the held sequence (`mindstone channels teams-admins reset`). File: `<dataDir>/connectors/teams/
 * admins.json`, mode 600. Ids only, never names.
 */
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { join } from "node:path";

export const TEAMS_ADMIN_LIST_PURPOSE = "mindstone.teams.admins.v1";
/** The Console's own identity on the list's request: a reserved user id no person's can equal. */
export const TEAMS_ADMIN_LIST_SENDER = "mindstone-console";
/** How far a list's issue time may be from the gateway's clock, either way. */
export const TEAMS_ADMIN_LIST_SKEW_MS = 30_000;
/** How long a list counts, from when the gateway received it. */
export const TEAMS_ADMIN_LIST_TTL_MS = 3 * 60_000;
/** How far a list's receipt time may be ahead of the gateway's clock and still count (the clock stepped back): never more. */
export const TEAMS_ADMIN_LIST_CLOCK_SLACK_MS = 5_000;
/** The most ids a list may hold. */
const TEAMS_ADMIN_LIST_MAX = 10_000;

type AdminListFile = {
  version: 1;
  lastSequence: number;
  list?: { admins: string[]; sequence: number; issuedAt: string; receivedAt: string };
  /** The last refusal for being behind (#786): what doctor names. Cleared by the next accepted list. */
  behind?: { held: number; sent: number; at: string };
};

export type TeamsAdminListRefusal = { ok: false; reason: "purpose" | "shape" | "skew" | "behind"; held?: number; sent?: number };

export class TeamsAdminListError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "TeamsAdminListError";
  }
}

/** `<dataDir>/connectors/teams/admins.json` */
export function teamsAdminListPath(dataDir: string): string {
  return join(dataDir, "connectors", "teams", "admins.json");
}

/** The TTL: a smoke may shorten it, only with the Teams stub flag and MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS. */
export function teamsAdminListTtlMs(): number {
  if (process.env.MINDSTONE_TEAMS_ALLOW_STUB === "1") {
    const override = Number(process.env.MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS);
    if (Number.isInteger(override) && override > 0) return override;
  }
  return TEAMS_ADMIN_LIST_TTL_MS;
}

function readFile(dataDir: string): AdminListFile {
  const path = teamsAdminListPath(dataDir);
  if (!existsSync(path)) return { version: 1, lastSequence: 0 };
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    throw new TeamsAdminListError("the Teams admin list file can't be read");
  }
  const file = parsed as Partial<AdminListFile> | null;
  if (!file || file.version !== 1 || typeof file.lastSequence !== "number" || !Number.isSafeInteger(file.lastSequence) || file.lastSequence < 0) {
    throw new TeamsAdminListError("the Teams admin list file isn't as expected");
  }
  return file as AdminListFile;
}

/**
 * Whether a held list counts now: received within the TTL, and not ahead of the clock by more than the slack. A clock
 * stepped back (an NTP step, a resumed VM) would otherwise keep a list "fresh" for the step plus the TTL.
 */
function listIsFresh(list: AdminListFile["list"], now: Date): boolean {
  if (!list) return false;
  const age = now.getTime() - Date.parse(list.receivedAt);
  return age >= -TEAMS_ADMIN_LIST_CLOCK_SLACK_MS && age <= teamsAdminListTtlMs();
}

function writeFile(dataDir: string, file: AdminListFile): void {
  const dir = join(dataDir, "connectors", "teams");
  mkdirSync(dir, { recursive: true });
  const path = teamsAdminListPath(dataDir);
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  try {
    writeFileSync(temp, `${JSON.stringify(file, null, 2)}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, path);
  } catch (error) {
    try {
      unlinkSync(temp);
    } catch {
      // never written
    }
    throw error;
  }
}

/**
 * Take a pushed list (the request is already checked as the Console's own, signed, request scope). Refused when the
 * purpose isn't the list's, the body isn't one, the issue time is off by more than the skew, or the sequence isn't
 * above the last one held (with both numbers, which doctor shows).
 */
export function acceptTeamsAdminList(dataDir: string, body: unknown, now: Date = new Date()): { ok: true; sequence: number } | TeamsAdminListRefusal {
  const record = typeof body === "object" && body !== null && !Array.isArray(body) ? (body as Record<string, unknown>) : undefined;
  if (!record || record.purpose !== TEAMS_ADMIN_LIST_PURPOSE) return { ok: false, reason: "purpose" };
  const { sequence, issuedAt, admins } = record;
  if (typeof sequence !== "number" || !Number.isSafeInteger(sequence) || sequence < 1) return { ok: false, reason: "shape" };
  if (typeof issuedAt !== "string" || Number.isNaN(Date.parse(issuedAt))) return { ok: false, reason: "shape" };
  if (!Array.isArray(admins) || admins.length > TEAMS_ADMIN_LIST_MAX || !admins.every((id) => typeof id === "string" && id.length > 0 && id.length <= 128 && id === id.trim())) {
    return { ok: false, reason: "shape" };
  }
  if (Math.abs(Date.parse(issuedAt) - now.getTime()) > TEAMS_ADMIN_LIST_SKEW_MS) return { ok: false, reason: "skew" };
  const file = readFile(dataDir);
  if (sequence <= file.lastSequence) {
    writeFile(dataDir, { ...file, behind: { held: file.lastSequence, sent: sequence, at: now.toISOString() } });
    return { ok: false, reason: "behind", held: file.lastSequence, sent: sequence };
  }
  writeFile(dataDir, { version: 1, lastSequence: sequence, list: { admins: [...new Set(admins as string[])], sequence, issuedAt, receivedAt: now.toISOString() } });
  return { ok: true, sequence };
}

/**
 * Whether the Console's list says `userId` is an Admin now: "yes" or "no" on a list received within the TTL, "stale"
 * with no such list (none pushed, the Console unreachable, or the file unreadable).
 */
export function teamsAdminListSays(dataDir: string, userId: string, now: Date = new Date()): "yes" | "no" | "stale" {
  let file: AdminListFile;
  try {
    file = readFile(dataDir);
  } catch {
    return "stale";
  }
  const list = file.list;
  if (!list || !listIsFresh(list, now)) return "stale";
  return list.admins.includes(userId) ? "yes" : "no";
}

/** For doctor: the held sequence, the last refusal for being behind, and whether a fresh list is held. */
export function teamsAdminListStatus(dataDir: string, now: Date = new Date()): { lastSequence: number; behind?: { held: number; sent: number; at: string }; fresh: boolean } | { error: string } {
  try {
    const file = readFile(dataDir);
    const fresh = listIsFresh(file.list, now);
    return { lastSequence: file.lastSequence, ...(file.behind ? { behind: file.behind } : {}), fresh };
  } catch (error) {
    return { error: error instanceof Error ? error.message : String(error) };
  }
}

/**
 * The host operator's reset (#786), for a Console whose sequence is behind (restored from a backup, or a new Console
 * against this gateway): the held sequence and list are dropped, so the Console's next push is taken. Cards stay
 * paused until it is.
 */
export function resetTeamsAdminList(dataDir: string): { previousSequence: number } {
  let previous = 0;
  try {
    previous = readFile(dataDir).lastSequence;
  } catch {
    // an unreadable file is replaced
  }
  writeFile(dataDir, { version: 1, lastSequence: 0 });
  return { previousSequence: previous };
}
