/**
 * The per-agent and per-owner egress lists of the sandbox per agent (#396; design 8.4; plan v1.2 2.7.1). They live in
 * `<dataDir>/admin/sandbox-egress.json`, beside the Admin's policy and outside `config.json`, so no config patch
 * reaches them:
 *
 *   { "version": 1, "agents": { "<sandbox id>": ["pypi.org"] }, "owners": { "<userKey>": ["registry.npmjs.org"] } }
 *
 * - Entries are keyed by sandbox id (`ua-...` or `ca-...`), the ids the gateway's sweep works on.
 * - The file is read without following a link: a link or anything but a regular file is refused, never read. A file
 *   that isn't JSON, or in a version this build doesn't read, is refused, never replaced by a write.
 * - It is written whole, to a temporary file renamed over it, mode 0600. The writers (the approve route, the Admin's
 *   list routes, removal) hold the admin write lock; this module doesn't take it.
 * - Every entry is normalized as the install list's are (`normalEgressEntry`), and one that isn't a domain name, or a
 *   key that isn't a sandbox id or a user key, is dropped.
 *
 * Effective lists (what the egress proxy gets for one sandbox):
 * - a configured agent (`ca-`): the install list (`sandbox.egress.allow`) plus its own list;
 * - a User agent (`ua-`): its owner's list plus its own list, and never the install list (PQ20). The install list was
 *   built while only the Admin's turns had a sandbox, so it doesn't reach Users' agents.
 */

import { closeSync, constants, fstatSync, lstatSync, openSync, readSync } from "node:fs";
import { join } from "node:path";
import { writeFileAtomicSync } from "../config/write.js";
import type { MindStoneConfig } from "../config/types.js";
import { normalEgressEntry, sandboxEgressAllowList } from "./egress-allow.js";

export const SANDBOX_EGRESS_FILE = "sandbox-egress.json";
const MAX_BYTES = 1024 * 1024;
const SANDBOX_ID = /^(ua-[a-z0-9]{1,37}|ca-[0-9a-f]{20})$/;
// A user key as the stores write it: any text up to 200 characters without control characters.
const USER_KEY = /^[^\u0000-\u001f\u007f]{1,200}$/;

export type SandboxEgressLists = { version: 1; agents: Record<string, string[]>; owners: Record<string, string[]> };

/** Why the file was refused. The message names no path. */
export class SandboxEgressStoreError extends Error {
  readonly code: "unsafe" | "unreadable" | "too_large";
  constructor(code: "unsafe" | "unreadable" | "too_large") {
    super(code === "unsafe" ? "the sandbox egress lists file is a link or not a regular file" : code === "too_large" ? "the sandbox egress lists would be larger than the file may be" : "the sandbox egress lists file can't be read as version 1");
    this.code = code;
  }
}

export function sandboxEgressPath(dataDir: string): string {
  return join(dataDir, "admin", SANDBOX_EGRESS_FILE);
}

const emptyLists = (): SandboxEgressLists => ({ version: 1, agents: {}, owners: {} });

/** A list of entries, normalized and without repeats; anything that isn't a domain name is dropped. */
function normalList(raw: unknown): string[] {
  const out: string[] = [];
  for (const entry of Array.isArray(raw) ? raw : []) {
    const normal = normalEgressEntry(entry);
    if (normal !== undefined && !out.includes(normal)) out.push(normal);
  }
  return out;
}

function normalMap(raw: unknown, key: RegExp): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return out;
  for (const [name, entries] of Object.entries(raw as Record<string, unknown>)) {
    if (!key.test(name) || name === "__proto__") continue;
    const list = normalList(entries);
    if (list.length > 0) out[name] = list;
  }
  return out;
}

/** The lists, normalized: keys that aren't ids, and entries that aren't domain names, are left out. */
export function normalSandboxEgress(raw: unknown): SandboxEgressLists {
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return emptyLists();
  const value = raw as Record<string, unknown>;
  return { version: 1, agents: normalMap(value.agents, SANDBOX_ID), owners: normalMap(value.owners, USER_KEY) };
}

/** The file, or empty lists when there is none. A link, a non-file, non-JSON or another version is refused. */
export function readSandboxEgress(dataDir: string): SandboxEgressLists {
  const path = sandboxEgressPath(dataDir);
  let info;
  try {
    info = lstatSync(path);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return emptyLists();
    throw new SandboxEgressStoreError("unreadable");
  }
  if (!info.isFile()) throw new SandboxEgressStoreError("unsafe");
  let fd: number;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch (error) {
    // A link put in its place after the lstat is ELOOP; anything else (no permission, no descriptor) is a read failure.
    throw new SandboxEgressStoreError((error as NodeJS.ErrnoException).code === "ELOOP" ? "unsafe" : "unreadable");
  }
  let text: string;
  try {
    if (!fstatSync(fd).isFile()) throw new SandboxEgressStoreError("unsafe");
    const chunks: Buffer[] = [];
    let total = 0;
    for (;;) {
      const chunk = Buffer.alloc(64 * 1024);
      const read = readSync(fd, chunk, 0, chunk.length, null);
      if (read === 0) break;
      total += read;
      if (total > MAX_BYTES) throw new SandboxEgressStoreError("unreadable");
      chunks.push(chunk.subarray(0, read));
    }
    text = Buffer.concat(chunks).toString("utf8");
  } finally {
    closeSync(fd);
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new SandboxEgressStoreError("unreadable");
  }
  if (typeof parsed !== "object" || parsed === null || (parsed as { version?: unknown }).version !== 1) throw new SandboxEgressStoreError("unreadable");
  return normalSandboxEgress(parsed);
}

/**
 * Writes the lists whole (normalized), mode 0600. The caller holds the admin write lock. A file already there that this
 * build can't read (a link, not a regular file, not JSON, another version) is refused, never replaced.
 */
export function writeSandboxEgress(dataDir: string, lists: SandboxEgressLists): SandboxEgressLists {
  readSandboxEgress(dataDir);
  const normal = normalSandboxEgress(lists);
  const text = `${JSON.stringify(normal, null, 2)}\n`;
  // Never larger than the reader takes, or every later read and write would be refused.
  if (Buffer.byteLength(text) > MAX_BYTES) throw new SandboxEgressStoreError("too_large");
  writeFileAtomicSync(sandboxEgressPath(dataDir), text, 0o600);
  return normal;
}

/**
 * One sandbox's effective list: a configured agent's is the install list plus its own; a User agent's is its owner's
 * plus its own, never the install list. An id that isn't a sandbox id gets nothing.
 */
export function effectiveSandboxEgress(input: { config: MindStoneConfig | undefined; lists: SandboxEgressLists; sandboxId: string; ownerKey?: string }): string[] {
  const { config, lists, sandboxId, ownerKey } = input;
  if (!SANDBOX_ID.test(sandboxId)) return [];
  const own = Object.hasOwn(lists.agents, sandboxId) ? lists.agents[sandboxId] ?? [] : [];
  const base = sandboxId.startsWith("ca-")
    ? sandboxEgressAllowList(config).allow
    : ownerKey !== undefined && Object.hasOwn(lists.owners, ownerKey) ? lists.owners[ownerKey] ?? [] : [];
  const out: string[] = [];
  for (const entry of [...base, ...own]) if (!out.includes(entry)) out.push(entry);
  return out;
}
