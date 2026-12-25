import { createHash, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Teams senders linked to Console accounts (#491), so a person's 1:1 Teams chat reaches their own agents.
 *
 * **How a link is made.** The signed-in User asks the Console for a one-time code, and sends it to the bot in a 1:1
 * Teams chat. A verified Teams sender (the connector's Bot Framework, tenant and allowlist checks, as for any message)
 * who sends a live code is linked to the account the code was issued to. That proves both sides: the Console account
 * and the Teams identity. An Admin never types an object id (a typo would send someone's messages to another's agent).
 *
 * **The code's rules.** 80 random bits (16 base32 characters, shown in four groups); single use; bound to the account
 * that asked for it; 10 minutes; at most TEAMS_LINK_CODE_ISSUES_PER_WINDOW issued per account and
 * TEAMS_LINK_CONFIRM_ATTEMPTS_PER_WINDOW tried per sender in TEAMS_LINK_WINDOW_MS. Only its SHA-256 is stored, compared
 * in constant time; the code is never written in clear or logged. The caller accepts it only in a 1:1 chat and never
 * passes it to a model.
 *
 * **Sources.** `resolveTeamsLink` reads the links made with a code. When Entra sign-in for the Console lands (#393), a
 * second source (an account signed in through Entra, matched by tenant and object id) plugs in beside it and returns
 * the same shape; the code stays for local accounts and as the fallback.
 *
 * The file is `<dataDir>/connectors/teams/links.json`, mode 600, written atomically. Every function here is synchronous,
 * so a read, change and write can't interleave with another in this process.
 */

export const TEAMS_LINK_CODE_TTL_MS = 10 * 60 * 1000;
export const TEAMS_LINK_WINDOW_MS = 10 * 60 * 1000;
export const TEAMS_LINK_CODE_ISSUES_PER_WINDOW = 5;
export const TEAMS_LINK_CONFIRM_ATTEMPTS_PER_WINDOW = 5;
const CODE_CHARS = 16;
const ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"; // RFC 4648 base32: 5 bits a character, 80 bits in all

export type TeamsLinkRole = "user" | "admin";

export type TeamsLink = {
  /** The Console account (LibreChat user id) the sender is linked to. */
  userId: string;
  /** The account's role when it linked: an Admin's default Teams agent is the install's. */
  role: TeamsLinkRole;
  /** The tenant the linking message came from. */
  tenantId: string;
  /** How it was linked: a one-time code (#491); "entra" is #393's follow-up. */
  source: "code" | "entra";
  linkedAt: string;
  /** The agent that answers this person in Teams: one of their own ua- agents, or undefined for the default. */
  agentId?: string;
  /** The last 1:1 Teams conversation id, for the owner's reset route. */
  lastConversationId?: string;
};

type CodeEntry = { userId: string; role: TeamsLinkRole; expiresAt: number };
type LinksFile = { version: 1; links: Record<string, TeamsLink>; codes: Record<string, CodeEntry> };

export class TeamsLinksError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "TeamsLinksError";
  }
}

export function teamsLinksPath(dataDir: string): string {
  return join(dataDir, "connectors", "teams", "links.json");
}

const UNSAFE_KEYS = new Set(["__proto__", "constructor", "prototype"]);

function readLinksFile(dataDir: string): LinksFile {
  const path = teamsLinksPath(dataDir);
  if (!existsSync(path)) return { version: 1, links: {}, codes: {} };
  // A file that exists but can't be read is never read as empty: that would drop every link without saying so.
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    throw new TeamsLinksError("the Teams links file can't be read");
  }
  const file = parsed as Partial<LinksFile> | null;
  if (!file || file.version !== 1 || typeof file.links !== "object" || file.links === null || typeof file.codes !== "object" || file.codes === null) {
    throw new TeamsLinksError("the Teams links file isn't as expected");
  }
  return { version: 1, links: { ...file.links }, codes: { ...file.codes } };
}

function writeLinksFile(dataDir: string, file: LinksFile): void {
  const path = teamsLinksPath(dataDir);
  mkdirSync(join(dataDir, "connectors", "teams"), { recursive: true });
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

function hashCode(canonical: string): string {
  return createHash("sha256").update(`mindstone-teams-link:${canonical}`).digest("hex");
}

/** The code as shown: four groups of four. */
function showCode(canonical: string): string {
  return canonical.match(/.{4}/g)!.join("-");
}

/**
 * The canonical code in a message, or undefined: 16 base32 characters, case and the group dashes or spaces ignored,
 * optionally after the word "link". Nothing else may be in the message, so ordinary text is never taken for a code.
 */
export function teamsLinkCodeIn(text: string): string | undefined {
  const match = /^\s*(?:link\s+)?([A-Za-z2-7]{4})[\s-]?([A-Za-z2-7]{4})[\s-]?([A-Za-z2-7]{4})[\s-]?([A-Za-z2-7]{4})\s*$/i.exec(text);
  return match ? `${match[1]}${match[2]}${match[3]}${match[4]}`.toUpperCase() : undefined;
}

/** A sliding-window limiter in memory: at most `max` events per key in `windowMs`. */
class WindowLimiter {
  #events = new Map<string, number[]>();
  constructor(private readonly max: number, private readonly windowMs: number) {}
  /** Counts the event and says whether it was within the limit. */
  hit(key: string, now: number): boolean {
    const kept = (this.#events.get(key) ?? []).filter((at) => now - at < this.windowMs);
    if (kept.length >= this.max) {
      this.#events.set(key, kept);
      return false;
    }
    kept.push(now);
    this.#events.set(key, kept);
    if (this.#events.size > 10_000) this.#events.delete(this.#events.keys().next().value as string);
    return true;
  }
  /** For tests. */
  clear(): void {
    this.#events.clear();
  }
}

const issueLimiter = new WindowLimiter(TEAMS_LINK_CODE_ISSUES_PER_WINDOW, TEAMS_LINK_WINDOW_MS);
const confirmLimiter = new WindowLimiter(TEAMS_LINK_CONFIRM_ATTEMPTS_PER_WINDOW, TEAMS_LINK_WINDOW_MS);

/** For the smoke: forget the rate limits. */
export function resetTeamsLinkLimits(): void {
  issueLimiter.clear();
  confirmLimiter.clear();
}

export type IssuedTeamsLinkCode = { ok: true; code: string; expiresAt: string } | { ok: false; reason: "rate_limited" };

/**
 * A new code for this account, replacing any it had (one live code per account). The code is returned once, to the
 * caller that will show it to the signed-in User; only its hash is kept.
 */
export function issueTeamsLinkCode(dataDir: string, account: { userId: string; role: TeamsLinkRole }, now = Date.now()): IssuedTeamsLinkCode {
  if (!issueLimiter.hit(account.userId, now)) return { ok: false, reason: "rate_limited" };
  const bytes = randomBytes(CODE_CHARS);
  let canonical = "";
  for (let i = 0; i < CODE_CHARS; i++) canonical += ALPHABET[bytes[i]! & 31]; // 256 is a multiple of 32: no bias
  const file = readLinksFile(dataDir);
  for (const [hash, entry] of Object.entries(file.codes)) {
    if (entry.userId === account.userId || entry.expiresAt <= now) delete file.codes[hash];
  }
  const expiresAt = now + TEAMS_LINK_CODE_TTL_MS;
  file.codes[hashCode(canonical)] = { userId: account.userId, role: account.role, expiresAt };
  writeLinksFile(dataDir, file);
  return { ok: true, code: showCode(canonical), expiresAt: new Date(expiresAt).toISOString() };
}

export type TeamsLinkConfirmation =
  | { ok: true; userId: string; role: TeamsLinkRole; relinked: boolean }
  | { ok: false; reason: "invalid" | "expired" | "rate_limited" };

/**
 * A code a verified Teams sender sent in a 1:1 chat. A live code links that sender to the account it was issued to,
 * and is used up; the account's earlier Teams link, if it had one with another sender, is replaced (one link per
 * account). The caller has already checked the chat is 1:1 and the sender passed the connector's checks.
 */
export function confirmTeamsLinkCode(
  dataDir: string,
  input: { canonicalCode: string; senderAadObjectId: string; tenantId: string },
  now = Date.now(),
): TeamsLinkConfirmation {
  const sender = input.senderAadObjectId.trim().toLowerCase();
  if (!sender || UNSAFE_KEYS.has(sender)) return { ok: false, reason: "invalid" };
  if (!confirmLimiter.hit(sender, now)) return { ok: false, reason: "rate_limited" };
  const file = readLinksFile(dataDir);
  const wanted = Buffer.from(hashCode(input.canonicalCode), "hex");
  let found: [string, CodeEntry] | undefined;
  // Every stored hash is compared, in constant time, so the time taken says nothing about which one matched.
  for (const [hash, entry] of Object.entries(file.codes)) {
    const stored = Buffer.from(hash, "hex");
    if (stored.length === wanted.length && timingSafeEqual(stored, wanted)) found = [hash, entry];
  }
  if (!found) return { ok: false, reason: "invalid" };
  const [hash, entry] = found;
  delete file.codes[hash];
  if (entry.expiresAt <= now) {
    writeLinksFile(dataDir, file);
    return { ok: false, reason: "expired" };
  }
  let relinked = false;
  for (const [aad, link] of Object.entries(file.links)) {
    if (link.userId === entry.userId && aad !== sender) {
      delete file.links[aad];
      relinked = true;
    }
  }
  const previous = file.links[sender];
  file.links[sender] = {
    userId: entry.userId,
    role: entry.role,
    tenantId: input.tenantId,
    source: "code",
    linkedAt: new Date(now).toISOString(),
    // The same person relinking the same Teams identity keeps their agent choice.
    ...(previous?.userId === entry.userId && previous.agentId ? { agentId: previous.agentId } : {}),
  };
  writeLinksFile(dataDir, file);
  return { ok: true, userId: entry.userId, role: entry.role, relinked: relinked || (previous !== undefined && previous.userId !== entry.userId) };
}

/**
 * Throw away a live code that was posted where others can read it (a group chat or a channel): it can't be used
 * after that, and the User gets a new one. True when a code matched. Every hash is compared in constant time.
 */
export function discardTeamsLinkCode(dataDir: string, canonicalCode: string): boolean {
  const file = readLinksFile(dataDir);
  const wanted = Buffer.from(hashCode(canonicalCode), "hex");
  let found: string | undefined;
  for (const hash of Object.keys(file.codes)) {
    const stored = Buffer.from(hash, "hex");
    if (stored.length === wanted.length && timingSafeEqual(stored, wanted)) found = hash;
  }
  if (!found) return false;
  delete file.codes[found];
  writeLinksFile(dataDir, file);
  return true;
}

/**
 * The agent an account's Teams 1:1 chat goes to when no choice was made: a User's first agent (the oldest they own);
 * for an Admin, none (the connector's agent, as before linking).
 */
export function teamsDefaultAgentId(role: TeamsLinkRole, owned: ReadonlyArray<{ id: string; createdAt: string }>): string | undefined {
  if (role === "admin") return undefined;
  return [...owned].sort((a, b) => a.createdAt.localeCompare(b.createdAt))[0]?.id;
}

/** A Teams 1:1 chat's part of a User agent session key: never the same as a Console conversation's. */
export function teamsConversationPart(chatId: string | undefined): string {
  return `teams:${chatId ?? "none"}`;
}

/** The link for a Teams sender, from every source (#393 adds Entra sign-in as the second), or undefined. */
export function resolveTeamsLink(dataDir: string, senderAadObjectId: string): TeamsLink | undefined {
  const sender = senderAadObjectId.trim().toLowerCase();
  if (!sender || UNSAFE_KEYS.has(sender)) return undefined;
  const file = readLinksFile(dataDir);
  return Object.hasOwn(file.links, sender) ? file.links[sender] : undefined;
}

/** The link an account has, with its Teams sender id, or undefined. */
export function teamsLinkOfUser(dataDir: string, userId: string): (TeamsLink & { senderAadObjectId: string }) | undefined {
  const file = readLinksFile(dataDir);
  for (const [aad, link] of Object.entries(file.links)) if (link.userId === userId) return { ...link, senderAadObjectId: aad };
  return undefined;
}

/** Choose the agent that answers this account in Teams (undefined: the default). False when the account has no link. */
export function setTeamsLinkAgent(dataDir: string, userId: string, agentId: string | undefined): boolean {
  const file = readLinksFile(dataDir);
  let changed = false;
  for (const link of Object.values(file.links)) {
    if (link.userId !== userId) continue;
    if (agentId === undefined) delete link.agentId;
    else link.agentId = agentId;
    changed = true;
  }
  if (changed) writeLinksFile(dataDir, file);
  return changed;
}

/** Remember the last 1:1 conversation a linked sender used (for the owner's reset route). */
export function noteTeamsLinkConversation(dataDir: string, senderAadObjectId: string, conversationId: string): void {
  const sender = senderAadObjectId.trim().toLowerCase();
  const file = readLinksFile(dataDir);
  const link = Object.hasOwn(file.links, sender) ? file.links[sender] : undefined;
  if (!link || link.lastConversationId === conversationId) return;
  link.lastConversationId = conversationId;
  writeLinksFile(dataDir, file);
}

/**
 * Remove an account's link and its unused codes: the User unlinking, the Admin revoking, or the Console when the
 * account is disabled or deleted. The next message from that sender is answered as an unlinked sender's. True when
 * there was a link or a code to remove.
 */
export function removeTeamsLinksOfUser(dataDir: string, userId: string): boolean {
  const file = readLinksFile(dataDir);
  let removed = false;
  for (const [aad, link] of Object.entries(file.links)) {
    if (link.userId === userId) {
      delete file.links[aad];
      removed = true;
    }
  }
  for (const [hash, entry] of Object.entries(file.codes)) {
    if (entry.userId === userId) {
      delete file.codes[hash];
      removed = true;
    }
  }
  if (removed) writeLinksFile(dataDir, file);
  return removed;
}

/** Every link, for the Admin's list: who, how and when, and which agent; never a message, never a code. */
export function listTeamsLinks(dataDir: string): Array<{ userId: string; role: TeamsLinkRole; source: "code" | "entra"; linkedAt: string; agentId?: string; senderAadObjectId: string }> {
  const file = readLinksFile(dataDir);
  return Object.entries(file.links)
    .map(([aad, link]) => ({ userId: link.userId, role: link.role, source: link.source, linkedAt: link.linkedAt, ...(link.agentId ? { agentId: link.agentId } : {}), senderAadObjectId: aad }))
    .sort((a, b) => (a.linkedAt < b.linkedAt ? -1 : 1));
}
