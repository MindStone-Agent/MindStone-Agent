/**
 * Signed forwarded identity (#394, docs/gateway/SIGNED_IDENTITY.md): the settings both the gateway and the doctor read.
 * - `gateway.consoleIdentity.publicKeys`: the Console's Ed25519 public keys (one, or two while a key is rotated), set on
 *   the gateway host only. The gateway verifies; this module only reads the setting.
 * - Enforcement is on when a key is configured, or when Users' agents are on (`multiUser.enabled`): then identity a
 *   request forwards is accepted only with a valid signature, and with the flag on and no key, never.
 * - `namesUserConsoleSession`: whether a session key opens a User's Console conversation, as a disk that ignores letter
 *   case sees its file. Admin surfaces must not serve Users' chats; where enforcement is on, the gateway refuses such a
 *   key wherever a caller names one.
 */
import { createHash } from "node:crypto";
import type { MindStoneConfig } from "../config/types.js";

/** At most two keys: the current one, and the next one while it is rotated in. */
export const CONSOLE_IDENTITY_MAX_KEYS = 2;

/** The setting's entries as stored (strings or not), or an empty list when it is missing or not a list. */
export function consoleIdentityKeyEntries(config: MindStoneConfig | undefined): unknown[] {
  const keys = (config?.gateway as { consoleIdentity?: { publicKeys?: unknown } } | undefined)?.consoleIdentity?.publicKeys;
  return Array.isArray(keys) ? keys : [];
}

/**
 * Whether Users' agents are on. Read loosely here, as the setting is (`multiUser.enabled` true and nothing else), so the
 * identity check holds on every release that has the setting.
 */
function multiUserOn(config: MindStoneConfig | undefined): boolean {
  return (config as { multiUser?: { enabled?: unknown } } | undefined)?.multiUser?.enabled === true;
}

/**
 * Whether the host set `gateway.consoleIdentity` at all: any value other than an empty key list (`{ publicKeys: [] }`)
 * counts, a string, a misspelled field or a malformed list included, so a setting the gateway can't read as keys turns
 * enforcement on with no usable key (every identity-bearing request refused), never off.
 */
export function consoleIdentitySet(config: MindStoneConfig | undefined): boolean {
  const gateway = config?.gateway as Record<string, unknown> | undefined;
  // Present, even as null, is set: only a missing key, or an empty key list, leaves enforcement to the flag.
  if (!gateway || typeof gateway !== "object" || !Object.hasOwn(gateway, "consoleIdentity")) return false;
  const block: unknown = gateway.consoleIdentity;
  if (block === undefined) return false;
  if (block === null || typeof block !== "object" || Array.isArray(block)) return true;
  const fields = Object.keys(block);
  const keys = (block as { publicKeys?: unknown }).publicKeys;
  return !(fields.length === 1 && Array.isArray(keys) && keys.length === 0);
}

/** Whether the gateway enforces signed identity: the key setting is set (consoleIdentitySet), or Users' agents are on. */
export function consoleIdentityEnforced(config: MindStoneConfig | undefined): boolean {
  return consoleIdentitySet(config) || multiUserOn(config);
}

/**
 * How many configured keys can verify: the valid `ed25519:` entries of a list of at most two. A third key makes the
 * setting invalid and none verifies, as the gateway reads it.
 */
export function consoleIdentityUsableKeyCount(config: MindStoneConfig | undefined): number {
  const entries = consoleIdentityKeyEntries(config);
  if (entries.length > CONSOLE_IDENTITY_MAX_KEYS) return 0;
  return new Set(entries.filter((entry) => consoleIdentityRawKey(entry) !== undefined)).size;
}

/** Enforced with nothing to verify against: every identity-bearing request is refused. The doctor and start log say so. */
export function consoleIdentityLockedOut(config: MindStoneConfig | undefined): boolean {
  return consoleIdentityEnforced(config) && consoleIdentityUsableKeyCount(config) === 0;
}

const PUBLIC_KEY = /^ed25519:([A-Za-z0-9+/]{43}=)$/;

/** The raw 32 bytes of an `ed25519:<base64>` public key, or undefined when it isn't one. */
export function consoleIdentityRawKey(entry: unknown): Buffer | undefined {
  if (typeof entry !== "string") return undefined;
  const match = PUBLIC_KEY.exec(entry);
  if (!match) return undefined;
  const raw = Buffer.from(match[1]!, "base64");
  return raw.length === 32 && raw.toString("base64") === match[1] ? raw : undefined;
}

/** A key's id: the first 8 bytes of SHA-256 over its raw 32 bytes, as 16 lowercase hex characters. */
export function consoleIdentityKeyId(raw: Buffer): string {
  return createHash("sha256").update(raw).digest("hex").slice(0, 16);
}

/** A setting name that could be a misspelled key setting: it starts with "console" or contains "identity", any case. */
const LOOKS_LIKE_KEY_SETTING = (key: string): boolean => /^console/i.test(key) || /identity/i.test(key);

/**
 * Names that look like the key setting but aren't it, which the gateway doesn't read: a key under `gateway` (other
 * than `consoleIdentity`) or at the top level whose name starts with "console" or contains "identity", any case. For a
 * doctor warning.
 */
export function consoleIdentityMisnamedBlocks(config: MindStoneConfig | undefined): string[] {
  const names: string[] = [];
  const gateway = config?.gateway as Record<string, unknown> | undefined;
  if (gateway && typeof gateway === "object") {
    for (const key of Object.keys(gateway)) if (key !== "consoleIdentity" && LOOKS_LIKE_KEY_SETTING(key)) names.push(`gateway.${key}`);
  }
  if (config && typeof config === "object") {
    for (const key of Object.keys(config)) if (LOOKS_LIKE_KEY_SETTING(key)) names.push(key);
  }
  return names;
}

/**
 * Where a private key in the Console's format (`ed25519-priv:`, any case) sits anywhere in `gateway.consoleIdentity`:
 * a value, a list item, or a key name. Places only, never the value (a key name carrying it is reported as one).
 */
export function consoleIdentityPrivateKeyPlaces(config: MindStoneConfig | undefined): string[] {
  const places: string[] = [];
  const scan = (value: unknown, path: string): void => {
    if (typeof value === "string") {
      if (/ed25519-priv:/i.test(value)) places.push(path);
      return;
    }
    if (Array.isArray(value)) {
      value.forEach((item, index) => scan(item, `${path}[${index}]`));
      return;
    }
    if (value && typeof value === "object") {
      for (const [key, item] of Object.entries(value)) {
        if (/ed25519-priv:/i.test(key)) {
          places.push(`${path} (a key name)`);
          continue;
        }
        scan(item, `${path}.${key}`);
      }
    }
  };
  scan((config?.gateway as Record<string, unknown> | undefined)?.consoleIdentity, "gateway.consoleIdentity");
  return places;
}

/** Problems with `gateway.consoleIdentity`, for a config write; a setting the write doesn't change is not checked. */
export function consoleIdentityConfigIssues(config: MindStoneConfig | undefined, before?: unknown): string[] {
  const block = (config?.gateway as { consoleIdentity?: unknown } | undefined)?.consoleIdentity;
  const beforeBlock = ((before as MindStoneConfig | undefined)?.gateway as { consoleIdentity?: unknown } | undefined)?.consoleIdentity;
  if (block === undefined || JSON.stringify(block) === JSON.stringify(beforeBlock)) return [];
  if (!block || typeof block !== "object" || Array.isArray(block)) return ["gateway.consoleIdentity must be an object ({ publicKeys: [...] })"];
  const keys = (block as { publicKeys?: unknown }).publicKeys;
  if (!Array.isArray(keys)) return ["gateway.consoleIdentity.publicKeys must be a list of ed25519:<base64> public keys"];
  const issues: string[] = [];
  if (keys.length > CONSOLE_IDENTITY_MAX_KEYS) issues.push(`gateway.consoleIdentity.publicKeys holds at most ${CONSOLE_IDENTITY_MAX_KEYS} keys`);
  keys.forEach((entry, index) => {
    if (!consoleIdentityRawKey(entry)) issues.push(`gateway.consoleIdentity.publicKeys[${index}] is not an ed25519:<base64 of 32 bytes> public key`);
  });
  return issues;
}

/**
 * The first 45 characters of the base64url name of every key that begins `agent:console:console:non-owner%3A` (34
 * bytes): those characters are fixed by the 34 bytes, and the 46th already depends on what follows.
 */
const USER_CONSOLE_FILE_PREFIX = Buffer.from("agent:console:console:non-owner%3A", "utf8").toString("base64url").slice(0, 45).toLowerCase();

/**
 * Whether a session key opens a User's Console conversation. Transcripts and Pi sessions are stored as
 * `<base64url(key)>.jsonl`, and a disk that ignores letter case opens the same file for a name in any case, so the check
 * is on that name with case ignored, not on the key's text. A key with a `%` sequence that doesn't decode is refused too.
 */
export function namesUserConsoleSession(sessionKey: unknown): boolean {
  if (typeof sessionKey !== "string" || sessionKey.length === 0) return false;
  try {
    decodeURIComponent(sessionKey);
  } catch {
    return true;
  }
  return Buffer.from(sessionKey, "utf8").toString("base64url").toLowerCase().startsWith(USER_CONSOLE_FILE_PREFIX);
}
