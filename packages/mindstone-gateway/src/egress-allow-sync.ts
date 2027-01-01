/**
 * The sandbox's egress allow-list (#220), kept in step with the config. The gateway writes
 * `{ "allow": [...] }` to MINDSTONE_EGRESS_ALLOW_FILE (a volume the egress proxy mounts read-only)
 * when it starts and whenever `sandbox.egress.allow` changes, however it changed (the admin API, an
 * approved proposal, a hand edit): it reads the config every few seconds and writes only when the
 * file on disk differs from the list. The file is read each time, not remembered, so a file changed
 * or removed by anything else is put back on the next tick. The write is atomic (a temporary file renamed over the old one), so the proxy
 * never reads half a list. A config that can't be read leaves the last list in place.
 *
 * Per-agent mode (#396, plan v1.2 2.7.2): with `perAgent`, the file is version 2, one entry per sandbox the gateway
 * knows, each with the hash of its egress credential and its effective list (core's `effectiveSandboxEgress`):
 * `{ "version": 2, "sandboxes": { "<sandbox id>": { "credentialSha256": "<hex>", "allow": [...] } } }`. The proxy
 * picks an entry by the network a connection arrives on and checks the credential against it; it never answers from
 * another entry. Shared mode keeps writing `{ "allow": [...] }`.
 */

import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomBytes } from "node:crypto";
import { sandboxEgressAllowList, type MindStoneConfig } from "@mindstone-agent/core";

export type EgressAllowSync = { syncNow(): { written: boolean; allow: string[] }; stop(): void };

/** One sandbox's entry in the version 2 file. */
export type SandboxEgressEntry = { id: string; credentialSha256: string; allow: string[] };

const SANDBOX_ID = /^(ua-[a-z0-9]{1,37}|ca-[0-9a-f]{20})$/;
const SHA256_HEX = /^[0-9a-f]{64}$/;

export function egressAllowFileBody(allow: string[]): string {
  return JSON.stringify({ allow }) + "\n";
}

/** The version 2 file: each sandbox's credential hash and list, by id, in id order. An entry of another form is left out. */
export function egressAllowFileBodyV2(entries: SandboxEgressEntry[]): string {
  const sandboxes: Record<string, { credentialSha256: string; allow: string[] }> = {};
  for (const entry of [...entries].sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))) {
    if (!SANDBOX_ID.test(entry.id) || !SHA256_HEX.test(entry.credentialSha256)) continue;
    sandboxes[entry.id] = { credentialSha256: entry.credentialSha256, allow: [...entry.allow] };
  }
  return JSON.stringify({ version: 2, sandboxes }) + "\n";
}

export function startEgressAllowSync(input: {
  file: string;
  load: () => { config?: MindStoneConfig; error?: unknown };
  intervalMs?: number;
  log?: (line: string) => void;
  /** Per-agent mode: every sandbox the gateway knows, with its credential hash and effective list (S4 supplies it). */
  perAgent?: (config: MindStoneConfig | undefined) => SandboxEgressEntry[];
}): EgressAllowSync {
  const log = input.log ?? ((line: string) => console.info(line));
  const onDisk = (): string | undefined => {
    try { return readFileSync(input.file, "utf8"); } catch { return undefined; }
  };
  let lastDropped = "";

  const syncNow = (): { written: boolean; allow: string[] } => {
    const loaded = input.load();
    if (loaded.error) return { written: false, allow: [] };
    const { allow, dropped } = sandboxEgressAllowList(loaded.config);
    const droppedKey = dropped.join("\n");
    if (dropped.length > 0 && droppedKey !== lastDropped) log(`[mindstone] sandbox.egress.allow: ${dropped.length} entr${dropped.length === 1 ? "y is" : "ies are"} not a domain name and left out`);
    lastDropped = droppedKey;
    const body = input.perAgent ? egressAllowFileBodyV2(input.perAgent(loaded.config)) : egressAllowFileBody(allow);
    if (body === onDisk()) return { written: false, allow };
    mkdirSync(dirname(input.file), { recursive: true });
    const temporary = join(dirname(input.file), `.allow.${randomBytes(4).toString("hex")}.tmp`);
    writeFileSync(temporary, body, { mode: 0o644 });
    renameSync(temporary, input.file);
    if (input.perAgent) log("[mindstone] sandbox egress lists written (per-agent mode, version 2)");
    else log(`[mindstone] sandbox egress allow-list: ${allow.length} entr${allow.length === 1 ? "y" : "ies"}`);
    return { written: true, allow };
  };

  try { syncNow(); } catch (error) { log(`[mindstone] the sandbox egress allow-list could not be written: ${error instanceof Error ? error.message : String(error)}`); }
  const timer = setInterval(() => {
    try { syncNow(); } catch (error) { log(`[mindstone] the sandbox egress allow-list could not be written: ${error instanceof Error ? error.message : String(error)}`); }
  }, input.intervalMs ?? 3000);
  timer.unref();
  return { syncNow, stop: () => clearInterval(timer) };
}
