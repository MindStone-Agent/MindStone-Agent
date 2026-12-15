/**
 * Which installed skills the sandbox's /skills mount gets (#403, slice 1): installed skills that load, have
 * a valid id, list files, and are not disabled (the same list a turn uses, resolveTurnMindStoneSkills: an
 * unreadable disabled list publishes none), off-by-default ones included (#462: a persona can bring one on). Everything about the files themselves, and the folder they
 * are copied into, is in code.ts (syncSkillFilesMirror): this file only says which skills.
 * Lives in core so the smokes can drive it without a gateway.
 */
import { loadMindStoneSkillArtifact } from "./artifacts.js";
import { skillFilesFingerprint, syncSkillFilesMirror, type SkillFilesMirrorResult, type SkillToPublish } from "./code.js";
import { resolveTurnMindStoneSkills } from "./prompt.js";

function skillsToPublish(skillsDir: string): Map<string, SkillToPublish> {
  const out = new Map<string, SkillToPublish>();
  // The same list a turn uses: installed, loading, a valid id, not disabled; an unreadable disabled list is none.
  const active = resolveTurnMindStoneSkills(skillsDir);
  // Off by default (#462) is not off for a turn whose persona or workflow step lists the skill: its files are there too.
  // So the sandbox has an off skill's files while skill_load refuses it. No built-in ships files today and only
  // built-ins are off by default; a built-in that ships files needs a per-turn decision here first.
  for (const id of [...active.skills.map((summary) => summary.id), ...active.offByDefault]) {
    const summary = { id };
    const loaded = loadMindStoneSkillArtifact(skillsDir, summary.id, "installed");
    if (!loaded.ok || !loaded.skill.dir) continue;
    const manifest = loaded.skill.artifact.files ?? [];
    if (manifest.length === 0) continue;
    const skillMarkdown = loaded.skill.skillMarkdown ?? "";
    out.set(summary.id, { dir: loaded.skill.dir, manifest, fingerprint: skillFilesFingerprint(skillMarkdown, manifest) });
  }
  return out;
}

/**
 * One pass over the mirror for the skills directory's installed skills (syncSkillFilesMirror in code.ts
 * does the work). `published` is what the last pass published (id -> fingerprint); `full` (at gateway
 * start) reads and copies every published skill again. Throws, deleting nothing, when the folder isn't
 * safe to manage now.
 */
export function reconcileSkillFilesMirror(input: {
  mirrorDir: string;
  skillsDir: string;
  dataDir: string;
  published: Map<string, string>;
  full?: boolean;
  log?: (line: string) => void;
}): SkillFilesMirrorResult {
  return syncSkillFilesMirror({ ...input, wanted: skillsToPublish(input.skillsDir) });
}
