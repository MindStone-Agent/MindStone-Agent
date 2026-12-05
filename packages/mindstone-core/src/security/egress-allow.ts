/**
 * The sandbox's egress allow-list (#220), as the gateway hands it to the egress proxy. The proxy is
 * the authority: it checks every entry again and refuses what it can't use, so an entry this module
 * keeps and the proxy drops is refused, never let through. These rules match the proxy's
 * (sandbox/egress/proxy.mjs `normalHost`, `parseAllowList`); scripts/smoke-egress-proxy.sh checks
 * that both decide the same on a shared set of entries, when the core build is present.
 */

import { chmodSync, readFileSync, realpathSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { domainToUnicode } from "node:url";
import type { MindStoneConfig } from "../config/types.js";

/** A host name as the proxy compares it, or undefined when it isn't a DNS name of two labels or more. */
export function normalEgressHost(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  let host = raw.trim().toLowerCase();
  if (host.endsWith(".")) host = host.slice(0, -1);
  if (host.length === 0 || host.length > 253) return undefined;
  if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(host) || host.includes(":") || host.startsWith("[")) return undefined;
  const labels = host.split(".");
  if (labels.length < 2) return undefined;
  for (const label of labels) {
    if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) return undefined;
  }
  if (/^\d+$/.test(labels[labels.length - 1]!)) return undefined;
  return host;
}

/**
 * Names an agent can never propose for the sandbox (#220), even though they are DNS names: they
 * name this machine or a local or internal network, never the public internet. The proxy refuses
 * them anyway when they resolve to a private address; a proposal doesn't get as far as a card.
 */
// The same list as the egress proxy's (sandbox/egress/proxy.mjs LOCAL_SUFFIXES); the smoke checks they agree.
export const LOCAL_SUFFIXES = ["localhost", "local", "internal", "home.arpa", "lan", "intranet", "corp", "localdomain", "test", "invalid", "example", "onion", "home", "arpa", "svc", "private"];

/** Why an agent may not propose this normalised name, or undefined when it may. */
export function egressProposalRefusal(host: string): string | undefined {
  if (LOCAL_SUFFIXES.some((suffix) => host === suffix || host.endsWith(`.${suffix}`))) return `${host} names a local or internal network, which the sandbox is never allowed to reach`;
  return undefined;
}

/**
 * The one sentence an approval card says (#220): what approving does, with the name in ASCII
 * (punycode) first, and its Unicode form beside it only when that differs, so a lookalike can't
 * pass as the name it imitates. An approved name is matched exactly: its subdomains aren't included.
 */
export function egressCardSentence(host: string): string {
  let unicode = host;
  try { unicode = domainToUnicode(host) || host; } catch { unicode = host; }
  const shown = unicode !== host ? `${host} (shown in Unicode as ${JSON.stringify(unicode)})` : host;
  const scripts = mixedScripts(unicode);
  const warning = scripts ? ` Careful: one part of this name mixes ${scripts.join(" and ")} letters; check it isn't imitating another name.` : "";
  return `Lets the sandbox connect to ${shown} over HTTP and HTTPS: only this exact host, not its subdomains, in every owner conversation, until it is removed from sandbox.egress.allow in the config.${warning}`;
}

/** The writing systems a lookalike mixes (#308 review), checked per label: Latin with Cyrillic or Greek, say. */
const CARD_SCRIPTS: Array<[string, RegExp]> = [
  ["Latin", /\p{Script=Latin}/u], ["Cyrillic", /\p{Script=Cyrillic}/u], ["Greek", /\p{Script=Greek}/u],
  ["Armenian", /\p{Script=Armenian}/u], ["Hebrew", /\p{Script=Hebrew}/u], ["Arabic", /\p{Script=Arabic}/u],
  ["Cherokee", /\p{Script=Cherokee}/u], ["Georgian", /\p{Script=Georgian}/u], ["Han", /\p{Script=Han}/u],
  ["Hiragana", /\p{Script=Hiragana}/u], ["Katakana", /\p{Script=Katakana}/u], ["Hangul", /\p{Script=Hangul}/u],
  ["Thai", /\p{Script=Thai}/u], ["Devanagari", /\p{Script=Devanagari}/u], ["Bengali", /\p{Script=Bengali}/u],
  ["Tamil", /\p{Script=Tamil}/u], ["Telugu", /\p{Script=Telugu}/u], ["Kannada", /\p{Script=Kannada}/u],
  ["Malayalam", /\p{Script=Malayalam}/u], ["Gujarati", /\p{Script=Gujarati}/u], ["Gurmukhi", /\p{Script=Gurmukhi}/u],
  ["Sinhala", /\p{Script=Sinhala}/u], ["Khmer", /\p{Script=Khmer}/u], ["Lao", /\p{Script=Lao}/u],
  ["Myanmar", /\p{Script=Myanmar}/u], ["Tibetan", /\p{Script=Tibetan}/u], ["Mongolian", /\p{Script=Mongolian}/u],
  ["Ethiopic", /\p{Script=Ethiopic}/u], ["Tifinagh", /\p{Script=Tifinagh}/u], ["Coptic", /\p{Script=Coptic}/u],
  ["Syriac", /\p{Script=Syriac}/u], ["Thaana", /\p{Script=Thaana}/u], ["Lisu", /\p{Script=Lisu}/u],
  ["Canadian Aboriginal", /\p{Script=Canadian_Aboriginal}/u], ["Vai", /\p{Script=Vai}/u], ["Bopomofo", /\p{Script=Bopomofo}/u],
];

/**
 * The scripts mixed in a label of a Unicode name (the first label found whose letters come from more
 * than one script), else undefined. Letters every script shares (Unicode's Common script, such as
 * the katakana long-vowel mark ー or the ʻokina ʻ) don't count. (Inherited characters are combining
 * marks, never letters, so the letter test already leaves them out.) A script not in the
 * table is told apart only by its 256-code-point block: an approximation, so two unlisted scripts in
 * one block don't count as a mix, and one unlisted script spread over two blocks does.
 */
export function mixedScripts(unicodeName: string): string[] | undefined {
  for (const label of unicodeName.split(".")) {
    const found = new Set<string>();
    for (const char of label) {
      if (!/\p{L}/u.test(char) || /\p{Script=Common}/u.test(char)) continue;
      const script = CARD_SCRIPTS.find(([, pattern]) => pattern.test(char))?.[0] ?? `an unlisted script (U+${(char.codePointAt(0)! >> 8).toString(16).toUpperCase().padStart(2, "0")}xx)`;
      found.add(script);
    }
    // Japanese mixes Han and kana by design; that alone isn't a lookalike.
    const japanese = [...found].every((script) => script === "Han" || script === "Hiragana" || script === "Katakana");
    if (found.size > 1 && !japanese) return [...found];
  }
  return undefined;
}

/** One allow-list entry, normalised (`example.com` or `*.example.com`), or undefined when the proxy would drop it. */
export function normalEgressEntry(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  const wildcard = trimmed.startsWith("*.");
  const host = normalEgressHost(wildcard ? trimmed.slice(2) : trimmed);
  return host ? (wildcard ? `*.${host}` : host) : undefined;
}

/** The entries of `sandbox.egress.allow`, normalised and without repeats, and what was dropped. */
export function sandboxEgressAllowList(config: MindStoneConfig | undefined): { allow: string[]; dropped: string[] } {
  const raw: unknown = config?.sandbox?.egress?.allow;
  const allow: string[] = [];
  const dropped: string[] = [];
  for (const entry of Array.isArray(raw) ? raw : []) {
    const normal = normalEgressEntry(entry);
    if (normal === undefined) dropped.push(String(entry).slice(0, 300));
    else if (!allow.includes(normal)) allow.push(normal);
  }
  return { allow, dropped };
}

/**
 * Change one domain in `sandbox.egress.allow` in the config file (#220): add it (an approved network
 * proposal) or take it out again (undoing that add when the approval can't be recorded). Only that
 * array changes; the rest of the file is written back as it was read. The write goes through a
 * symlinked config to its target, keeps the file's mode, and is atomic (a temporary file renamed
 * over it), so the gateway's allow-list sync never reads half a file. A config that can't be read,
 * or whose `sandbox`, `sandbox.egress` or `sandbox.egress.allow` is the wrong type, is refused with
 * nothing written. The caller holds whatever lock its other config writes hold.
 */
export function changeSandboxEgressDomain(configPath: string, domain: string, change: "add" | "remove"): { changed: boolean } {
  const host = normalEgressHost(domain);
  if (!host || host !== domain) throw new Error(`${JSON.stringify(domain.slice(0, 300))} is not a normalised domain name`);
  let target = configPath;
  try { target = realpathSync(configPath); } catch { /* not there yet: refused below */ }
  let config: Record<string, unknown>;
  try {
    const parsed: unknown = JSON.parse(readFileSync(target, "utf8"));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("not an object");
    config = parsed as Record<string, unknown>;
  } catch (error) {
    throw new Error(`the config can't be read (${error instanceof Error ? error.message : String(error)}), so nothing was changed`);
  }
  const isObject = (value: unknown): value is Record<string, unknown> => Boolean(value) && typeof value === "object" && !Array.isArray(value);
  if (config.sandbox !== undefined && !isObject(config.sandbox)) throw new Error("the config's sandbox setting isn't an object, so nothing was changed");
  const sandbox = (config.sandbox ?? {}) as Record<string, unknown>;
  if (sandbox.egress !== undefined && !isObject(sandbox.egress)) throw new Error("the config's sandbox.egress setting isn't an object, so nothing was changed");
  const egress = (sandbox.egress ?? {}) as Record<string, unknown>;
  if (egress.allow !== undefined && !Array.isArray(egress.allow)) throw new Error("the config's sandbox.egress.allow isn't a list, so nothing was changed");
  const allow = [...((egress.allow as unknown[] | undefined) ?? [])];
  const present = allow.some((entry) => normalEgressEntry(entry) === host);
  let next: unknown[];
  if (change === "add") {
    if (present) return { changed: false };
    next = [...allow, host];
  } else {
    if (!present) return { changed: false };
    next = allow.filter((entry) => normalEgressEntry(entry) !== host);
  }
  const updated = { ...config, sandbox: { ...sandbox, egress: { ...egress, allow: next } } };
  let mode = 0o600;
  try { mode = statSync(target).mode & 0o777; } catch { /* keep 0600 */ }
  const temporary = `${target}.tmp-${randomBytes(4).toString("hex")}`;
  try {
    writeFileSync(temporary, `${JSON.stringify(updated, null, 2)}\n`, { mode });
    chmodSync(temporary, mode);
    renameSync(temporary, target);
  } catch (error) {
    try { unlinkSync(temporary); } catch { /* never written */ }
    throw error;
  }
  return { changed: true };
}
