/**
 * Installed skills' files for the sandbox (#403, slice 1), kept in step with the skills directory. The
 * gateway writes them into MINDSTONE_SKILL_FILES_DIR (in the Docker stack, the `skill-files` volume the
 * sandbox mounts read-only at /skills), in the shape of egress-allow-sync.ts: once at start (a full pass,
 * every published skill read and copied again), then every few seconds (cheap: only skills whose SKILL.md
 * or manifest changed, and anything that shouldn't be there), and at once after an admin installs,
 * uninstalls, enables or disables a skill (syncNow). A CLI change on the host arrives on the next tick.
 *
 * The folder comes from the environment only, never the config: the reconciler removes what it doesn't
 * recognise, so a config path could point it at any folder. Even so it manages the folder only when
 * core's checkSkillFilesMirrorRoot allows it (not the data or skills directory, empty or marked as the
 * gateway's); otherwise it logs why and publishes nothing, and doctor fails its skills.files check.
 */
import {
  checkSkillFilesMirrorRoot,
  reconcileSkillFilesMirror,
  skillsDirFromConfig,
  type MindStoneConfig,
} from "@mindstone-agent/core";

export type SkillFilesSync = {
  /** One pass now. Never throws. */
  syncNow(): void;
  /** Whether the mirror holds exactly this version of the skill (skillFilesFingerprint), so skill_load may point at it. */
  isPublished(id: string, fingerprint: string): boolean;
  /** Whether the folder is managed at all (false: refused, see the log). */
  readonly managed: boolean;
  stop(): void;
};

export function startSkillFilesSync(input: {
  dir: string;
  load: () => { config?: MindStoneConfig; error?: unknown };
  dataDir: string;
  intervalMs?: number;
  log?: (line: string) => void;
}): SkillFilesSync {
  const log = input.log ?? ((line: string) => console.info(line));
  const skillsDir = (): string | undefined => {
    const loaded = input.load();
    return loaded.error ? undefined : skillsDirFromConfig(loaded.config);
  };
  const first = skillsDir();
  const root = first ? checkSkillFilesMirrorRoot(input.dir, { dataDir: input.dataDir, skillsDir: first, create: true }) : { ok: false as const, error: "the config can't be read" };
  if (!root.ok) {
    log(`[mindstone] skill files: not publishing to the sandbox: ${root.error}`);
    return { syncNow: () => undefined, isPublished: () => false, managed: false, stop: () => undefined };
  }
  let published = new Map<string, string>();
  let full = true;
  let lastError = "";
  const syncNow = (): void => {
    const dir = skillsDir();
    // A config that can't be read leaves the mirror as it is.
    if (!dir) return;
    try {
      published = reconcileSkillFilesMirror({ mirrorDir: root.root, skillsDir: dir, dataDir: input.dataDir, published, full, log }).published;
      full = false;
      lastError = "";
    } catch (error) {
      // Nothing is published while it fails (skill_load points at nothing); said once, not every tick.
      published = new Map();
      const message = error instanceof Error ? error.message : String(error);
      if (message !== lastError) log(`[mindstone] skill files: the sandbox's copy could not be updated: ${message}`);
      lastError = message;
    }
  };
  syncNow();
  const timer = setInterval(syncNow, input.intervalMs ?? 3000);
  timer.unref();
  return {
    syncNow,
    isPublished: (id, fingerprint) => published.get(id) === fingerprint,
    managed: true,
    stop: () => clearInterval(timer),
  };
}
