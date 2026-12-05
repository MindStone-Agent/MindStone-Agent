/**
 * The sandbox's egress allow-list (#220), kept in step with the config. The gateway writes
 * `{ "allow": [...] }` to MINDSTONE_EGRESS_ALLOW_FILE (a volume the egress proxy mounts read-only)
 * when it starts and whenever `sandbox.egress.allow` changes, however it changed (the admin API, an
 * approved proposal, a hand edit): it reads the config every few seconds and writes only when the
 * file on disk differs from the list. The file is read each time, not remembered, so a file changed
 * or removed by anything else is put back on the next tick. The write is atomic (a temporary file renamed over the old one), so the proxy
 * never reads half a list. A config that can't be read leaves the last list in place.
 */

import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomBytes } from "node:crypto";
import { sandboxEgressAllowList, type MindStoneConfig } from "@mindstone-agent/core";

export type EgressAllowSync = { syncNow(): { written: boolean; allow: string[] }; stop(): void };

export function egressAllowFileBody(allow: string[]): string {
  return JSON.stringify({ allow }) + "\n";
}

export function startEgressAllowSync(input: {
  file: string;
  load: () => { config?: MindStoneConfig; error?: unknown };
  intervalMs?: number;
  log?: (line: string) => void;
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
    const body = egressAllowFileBody(allow);
    if (body === onDisk()) return { written: false, allow };
    mkdirSync(dirname(input.file), { recursive: true });
    const temporary = join(dirname(input.file), `.allow.${randomBytes(4).toString("hex")}.tmp`);
    writeFileSync(temporary, body, { mode: 0o644 });
    renameSync(temporary, input.file);
    log(`[mindstone] sandbox egress allow-list: ${allow.length} entr${allow.length === 1 ? "y" : "ies"}`);
    return { written: true, allow };
  };

  try { syncNow(); } catch (error) { log(`[mindstone] the sandbox egress allow-list could not be written: ${error instanceof Error ? error.message : String(error)}`); }
  const timer = setInterval(() => {
    try { syncNow(); } catch (error) { log(`[mindstone] the sandbox egress allow-list could not be written: ${error instanceof Error ? error.message : String(error)}`); }
  }, input.intervalMs ?? 3000);
  timer.unref();
  return { syncNow, stop: () => clearInterval(timer) };
}
