/**
 * A skill change made outside the admin API (the CLI's `mindstone skill install` and `uninstall`), written to the same
 * admin audit log the gateway keeps (`<dataDir>/admin/audit.jsonl`), in the same line format (#462). The gateway reads
 * it back: an uninstall here means a default built-in isn't installed again, and an install counts as "turned on
 * lately" for the Skills page's suggestion. Best effort: a log that can't be written never fails the command.
 */
import { appendFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";

export type SkillAuditEvent = { action: "skill_installed" | "skill_uninstalled"; skill: string; userId: string; via: "cli" } & Record<string, unknown>;

/** Appends one line; false when it couldn't be written. */
export function appendSkillAuditEvent(dataDir: string, event: SkillAuditEvent, now: Date = new Date()): boolean {
  try {
    mkdirSync(join(dataDir, "admin"), { recursive: true, mode: 0o700 });
    appendFileSync(join(dataDir, "admin", "audit.jsonl"), `${JSON.stringify({ at: now.toISOString(), ...event })}\n`, { mode: 0o600 });
    return true;
  } catch {
    return false;
  }
}
