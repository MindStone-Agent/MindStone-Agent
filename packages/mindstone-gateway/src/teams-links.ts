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
 * in constant time; the code is never written in clear or logged. The caller accepts it only in a 1:1 chat, as the whole
 * message, and never passes it to a model; a live code anywhere else (inside other text, or in a group chat or channel)
 * is thrown away and the message isn't stored. That discard check has no rate limit: a hit burns the code instead of
 * linking, and at 80 bits guessing is worthless.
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
  /** The account's role, as of its last signed Console request about the link: an Admin's default Teams agent is the install's. */
  role: TeamsLinkRole;
  /**
   * The time, in seconds, of the request signature the role was last set from (#786). A request signed before it never
   * changes the role, so one signed before a demotion and delivered after it can't set the role back.
   */
  roleSignedAt?: number;
  /** The tenant the linking message came from. */
  tenantId: string;
  /** How it was linked: a one-time code (#491); "entra" is #393's follow-up. */
  source: "code" | "entra";
  linkedAt: string;
  /** The agent that answers this person in Teams: one of their own ua- agents, or undefined for the default. */
  agentId?: string;
  /** The last 1:1 Teams conversation id, for the owner's reset route. */
  lastConversationId?: string;
  /** The Teams display name that sent the code, so the account can see which Teams account it is linked to. */
  senderLabel?: string;
};

type CodeEntry = { userId: string; role: TeamsLinkRole; expiresAt: number; /** As on a link (#786). */ roleSignedAt?: number };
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

/** The named HTML entities a rich-text paste may carry between or around a code's groups. */
const ENTITIES: Readonly<Record<string, string>> = Object.freeze({ nbsp: " ", ndash: "-", mdash: "-", minus: "-", hyphen: "-", dash: "-", lt: "<", gt: ">", amp: "&", quot: '"', apos: "'" });

/**
 * A message as a person typed it: HTML tags (the literal markup of a rich-text paste in Teams) turned into spaces
 * first, so text that only becomes `<...>` later (an escaped `&lt;`, a full-width bracket) is never taken for a tag;
 * then HTML entities decoded, compatibility forms folded (NFKC, so full-width letters and most dash forms become
 * plain ones), and invisible format characters taken out. Every step is linear in the text's length: a tag is `<` and
 * then anything but `<` or `>` up to a `>`, so a long run of `<` can't make it backtrack.
 */
function plainTextOf(text: string): string {
  return text
    .replace(/<[^<>]*>/g, " ")
    .replace(/&#(\d{1,7});|&#x([0-9a-f]{1,6});|&([a-z]{2,8});/gi, (whole, decimal: string | undefined, hex: string | undefined, name: string | undefined) => {
      const point = decimal !== undefined ? Number(decimal) : hex !== undefined ? parseInt(hex, 16) : undefined;
      if (point !== undefined) return point <= 0x10ffff ? String.fromCodePoint(point) : whole;
      const key = (name ?? "").toLowerCase();
      return Object.hasOwn(ENTITIES, key) ? ENTITIES[key]! : whole;
    })
    .normalize("NFKC")
    .replace(/\p{Cf}/gu, "");
}

const GROUP = "([A-Za-z2-7]{4})";
/** A dash between groups: the hyphen or another dash form (hyphen to horizontal bar, the minus sign). */
const DASH = "[-\\u2010-\\u2015\\u2212]";
/** The confirm's form: the code as shown, four groups joined by dashes, alone in the message (case ignored). */
const CODE_ALONE = new RegExp(`^\\s*${GROUP}${DASH}${GROUP}${DASH}${GROUP}${DASH}${GROUP}\\s*$`);
/**
 * Anything that might be a code typed another way, for the discard check only: four runs of four letters or digits
 * with up to 12 other characters (spaces, punctuation, what a stripped tag leaves) or none between them. It is only
 * ever hashed and looked up, so a false match costs nothing. Every start at a word boundary is tried (the lookahead
 * overlaps), so a code after other four-letter words is still seen. The group and separator classes don't overlap,
 * so it can't backtrack.
 */
const LOOSE_GROUP = "([A-Za-z0-9]{4})";
const SEP = "[^A-Za-z0-9]{0,12}";
const CODE_LOOSE = new RegExp(`(?<![A-Za-z0-9])(?=${LOOSE_GROUP}${SEP}${LOOSE_GROUP}${SEP}${LOOSE_GROUP}${SEP}${LOOSE_GROUP}(?![A-Za-z0-9]))`, "g");

/**
 * A loosely typed candidate as the code it might be: digits a person types for the letters the code uses. 0 is read
 * as O and 8 as B; every 1 is read as I, or every 1 as L (not a mix: that would be 2^k candidates).
 */
function candidatesOf(loose: string): string[] {
  const folded = loose.toUpperCase().replace(/0/g, "O").replace(/8/g, "B");
  // A code has no 0, 1, 8 or 9: anything holding a digit other than 1 to 7 can't be one.
  if (/[^A-Z1-7]/.test(folded)) return [];
  return folded.includes("1") ? [folded.replace(/1/g, "I"), folded.replace(/1/g, "L")] : [folded];
}

/**
 * The canonical code when a message is a code and nothing else, or undefined. Only the shown form counts (four
 * groups joined by dashes): ordinary words, even four words of four letters, are never taken for a code.
 */
export function teamsLinkCodeIn(text: string): string | undefined {
  const match = CODE_ALONE.exec(plainTextOf(text));
  return match ? `${match[1]}${match[2]}${match[3]}${match[4]}`.toUpperCase() : undefined;
}

/**
 * The `/agent` command in a message (#772): undefined when the message isn't one; `{}` to list; `{ name }` to switch.
 * The whole message must be the command, so ordinary text that mentions /agent is ordinary text.
 */
export function teamsAgentCommandIn(text: string): { name?: string } | undefined {
  // Read as the person typed it, like a link code: a rich-text message's tags and entities don't hide the command.
  // Line breaks and the ends of block tags are line breaks first, so several paragraphs are several lines, as typed.
  const plain = plainTextOf(text.replace(/<br\s*\/?>|<\/(?:p|div|li|pre|blockquote|h[1-6])\s*>/gi, "\n"));
  // No pattern over the name: a lazy name between two runs of spaces backtracks, cubic in the message's length.
  // A name of only spaces (or a space and an invisible character, taken out above) is no name: the list. A name over
  // more than one line is ordinary text, as several paragraphs are.
  const whole = plain.trim();
  if (!/^\/agent(?:\s|$)/i.test(whole)) return undefined;
  const name = whole.slice("/agent".length).trim();
  if (name.includes("\n")) return undefined;
  return name ? { name } : {};
}

/**
 * Every piece of a message that might be a code, however it was typed, canonical, for the discard check. Both the
 * text as it came and its plain form are scanned: stripping a tag must never hide a code (`<CODE>`, or a stray `<`).
 */
export function teamsLinkCodesWithin(text: string): string[] {
  const found = new Set<string>();
  for (const form of [text, plainTextOf(text)]) {
    for (const match of form.matchAll(CODE_LOOSE)) for (const candidate of candidatesOf(`${match[1]}${match[2]}${match[3]}${match[4]}`)) found.add(candidate);
  }
  return [...found];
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
export function issueTeamsLinkCode(dataDir: string, account: { userId: string; role: TeamsLinkRole; signedAt?: number }, now = Date.now()): IssuedTeamsLinkCode {
  // #786: the code takes the newest signed role of the account, never an older request's.
  const newest = account.signedAt !== undefined ? noteTeamsRoleSignature(account.userId, account.role, account.signedAt) : undefined;
  const role = newest?.role ?? account.role;
  const signedAt = newest?.signedAt;
  if (!issueLimiter.hit(account.userId, now)) return { ok: false, reason: "rate_limited" };
  const bytes = randomBytes(CODE_CHARS);
  let canonical = "";
  for (let i = 0; i < CODE_CHARS; i++) canonical += ALPHABET[bytes[i]! & 31]; // 256 is a multiple of 32: no bias
  const file = readLinksFile(dataDir);
  for (const [hash, entry] of Object.entries(file.codes)) {
    if (entry.userId === account.userId || entry.expiresAt <= now) delete file.codes[hash];
  }
  const expiresAt = now + TEAMS_LINK_CODE_TTL_MS;
  file.codes[hashCode(canonical)] = { userId: account.userId, role, expiresAt, ...(signedAt !== undefined ? { roleSignedAt: signedAt } : {}) };
  writeLinksFile(dataDir, file);
  return { ok: true, code: showCode(canonical), expiresAt: new Date(expiresAt).toISOString() };
}

export type TeamsLinkConfirmation =
  | { ok: true; userId: string; role: TeamsLinkRole; relinked: boolean; replacedSenders: string[] }
  | { ok: false; reason: "invalid" | "expired" | "rate_limited" };

/**
 * A code a verified Teams sender sent in a 1:1 chat. A live code links that sender to the account it was issued to,
 * and is used up; the account's earlier Teams link, if it had one with another sender, is replaced (one link per
 * account). The caller has already checked the chat is 1:1 and the sender passed the connector's checks.
 */
export function confirmTeamsLinkCode(
  dataDir: string,
  input: { canonicalCode: string; senderAadObjectId: string; tenantId: string; senderLabel?: string },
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
  const replacedSenders: string[] = [];
  for (const [aad, link] of Object.entries(file.links)) {
    if (link.userId === entry.userId && aad !== sender) {
      delete file.links[aad];
      replacedSenders.push(aad);
    }
  }
  const label = labelOf(input.senderLabel);
  const previous = file.links[sender];
  // #786: a role signed after the code was issued wins over the code's own, and so does one from the same second: issuing
  // noted the code's own signature, so a note from that second is that one or a later arrival (the refresh's tie rule).
  const newest = newestRoleSignature.get(entry.userId);
  const later = newest && (entry.roleSignedAt === undefined || newest.signedAt >= entry.roleSignedAt) ? newest : undefined;
  const role = later?.role ?? entry.role;
  const roleSignedAt = later?.signedAt ?? entry.roleSignedAt;
  file.links[sender] = {
    userId: entry.userId,
    role,
    ...(roleSignedAt !== undefined ? { roleSignedAt } : {}),
    tenantId: input.tenantId,
    source: "code",
    linkedAt: new Date(now).toISOString(),
    // The same person relinking the same Teams identity keeps their agent choice.
    ...(previous?.userId === entry.userId && previous.agentId ? { agentId: previous.agentId } : {}),
    ...(label ? { senderLabel: label } : {}),
  };
  writeLinksFile(dataDir, file);
  return { ok: true, userId: entry.userId, role, relinked: replacedSenders.length > 0 || (previous !== undefined && previous.userId !== entry.userId), replacedSenders };
}

/** A Teams display name as kept: one line, no control or format characters, at most 100 characters. */
function labelOf(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const label = value.replace(/[\p{Cc}\p{Cf}]/gu, " ").replace(/\s+/g, " ").trim().slice(0, 100);
  return label || undefined;
}

/**
 * #786: the newest request signature seen for each account in this process, and the role it said. A request signed
 * before it never sets a role, whether or not the role it carries differs from the one stored, and whether or not the
 * account has a link or a code yet (so a late link-code request can't make an Admin's code after a demotion). Kept in
 * memory only: the gateway refuses every signature from before its own start (identity-signature.ts, the restart
 * rule), so an older one can't arrive after a restart. Survives a link's removal. Entries older than the widest
 * request-signature window are dropped when the map is full.
 */
const newestRoleSignature = new Map<string, { signedAt: number; role: TeamsLinkRole }>();
const NEWEST_ROLE_SIGNATURE_MAX = 50_000;
/** Seconds after which no request signature can still be accepted (its 30 s window, with room). */
const NEWEST_ROLE_SIGNATURE_KEEP_SECONDS = 120;

/**
 * Notes a request-scope signature's role for an account and answers the newest one known: this one, or a later one
 * already seen. A signature from the same second as the newest replaces it.
 */
export function noteTeamsRoleSignature(userId: string, role: TeamsLinkRole, signedAt: number): { signedAt: number; role: TeamsLinkRole } {
  const newest = newestRoleSignature.get(userId);
  if (newest && newest.signedAt > signedAt) return newest;
  if (!newest && newestRoleSignature.size >= NEWEST_ROLE_SIGNATURE_MAX) {
    for (const [id, entry] of newestRoleSignature) if (entry.signedAt < signedAt - NEWEST_ROLE_SIGNATURE_KEEP_SECONDS) newestRoleSignature.delete(id);
  }
  const noted = { signedAt, role };
  newestRoleSignature.set(userId, noted);
  return noted;
}

/** For tests in-process: forget the newest signatures. */
export function resetTeamsRoleSignatures(): void {
  newestRoleSignature.clear();
}

/**
 * Keep the account's role current (its signed Console requests say what it is now), on its links and on its live link
 * codes, so a code issued while the account was an Admin can't make an Admin's link after a demotion (#786).
 * `signedAt` is the request signature's time in seconds. The role set is the newest signed one for the account
 * (noteTeamsRoleSignature): a request signed before another already seen never changes the role, even when it is the
 * first to differ from the stored one, so a request signed before a change and delivered after it never undoes the
 * change. Signatures are in whole seconds, so one from the same second still applies (a promotion right after a
 * demotion isn't lost); the Console's Admin list covers that second. A stored role from a later signature (from before
 * a restart) is kept too. Without `signedAt` (an unsigned request, only when the Console's identity isn't enforced,
 * which no route that calls this answers) the role is set as sent and the stored signature time is kept.
 */
export function refreshTeamsLinkRole(dataDir: string, userId: string, role: TeamsLinkRole, signedAt?: number): void {
  const newest = signedAt !== undefined ? noteTeamsRoleSignature(userId, role, signedAt) : { role, signedAt: undefined };
  const file = readLinksFile(dataDir);
  let changed = false;
  const refresh = (entry: { role: TeamsLinkRole; roleSignedAt?: number }) => {
    if (entry.role === newest.role) return;
    if (newest.signedAt !== undefined && entry.roleSignedAt !== undefined && entry.roleSignedAt > newest.signedAt) return;
    entry.role = newest.role;
    if (newest.signedAt !== undefined) entry.roleSignedAt = newest.signedAt;
    changed = true;
  };
  for (const link of Object.values(file.links)) if (link.userId === userId) refresh(link);
  for (const code of Object.values(file.codes)) if (code.userId === userId) refresh(code);
  if (changed) writeLinksFile(dataDir, file);
}

/**
 * Throw away every live code among these, posted where others can read it (a group chat or a channel) or inside other
 * text: it can't be used after that, and the User gets a new one. Returns how many matched. The file is read once.
 */
export function discardTeamsLinkCodes(dataDir: string, canonicalCodes: readonly string[]): number {
  if (canonicalCodes.length === 0) return 0;
  const file = readLinksFile(dataDir);
  let discarded = 0;
  // A lookup by hash, not a constant-time compare: a hit is said in the reply anyway, and it only ever burns the code.
  for (const candidate of canonicalCodes) {
    const hash = hashCode(candidate);
    if (Object.hasOwn(file.codes, hash)) {
      delete file.codes[hash];
      discarded += 1;
    }
  }
  if (discarded > 0) writeLinksFile(dataDir, file);
  return discarded;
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
export function listTeamsLinks(dataDir: string): Array<{ userId: string; role: TeamsLinkRole; source: "code" | "entra"; linkedAt: string; agentId?: string; senderAadObjectId: string; senderLabel?: string }> {
  const file = readLinksFile(dataDir);
  return Object.entries(file.links)
    .map(([aad, link]) => ({ userId: link.userId, role: link.role, source: link.source, linkedAt: link.linkedAt, ...(link.agentId ? { agentId: link.agentId } : {}), senderAadObjectId: aad, ...(link.senderLabel ? { senderLabel: link.senderLabel } : {}) }))
    .sort((a, b) => (a.linkedAt < b.linkedAt ? -1 : 1));
}
