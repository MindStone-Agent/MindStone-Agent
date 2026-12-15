/**
 * `skill_load` (#342 item 5): the agent loads an installed skill's full text when a request matches its
 * catalog line (prompt.ts, the catalog form). The gateway offers it on the turns that get the catalog
 * (gateway skill-tool.ts); the tool-use eval runs this same tool over its own skills.
 *
 * Enforced here, whatever the model sends:
 * - The id is checked with validateSkillId before anything is read, and must be one of the skills this turn
 *   may use (resolveTurnMindStoneSkills: installed, loading, in the turn's skill list, not disabled), read
 *   again at each call: a skill disabled, uninstalled or broken since the turn started is refused. Only an
 *   id found that way is joined into a path.
 * - What comes back is the skill exactly as the full prompt would carry it (renderMindStoneSkillForPrompt):
 *   an installed skill is admin-approved, so its text is instructions to follow, as it was in the prompt
 *   before. Its text can't close its wrapper, and is cut at SKILL_LOAD_MAX_CHARS.
 * - A refusal names the ids this turn can load.
 * - A skill with files (#403) says where they are: `files.root` (the sandbox's /skills) only when this turn
 *   can read the sandbox and `files.isPublished` says the mirror holds this very version (its SKILL.md and
 *   manifest, skillFilesFingerprint); otherwise that this turn has none. A withdrawn or stale copy is never
 *   pointed at.
 */
import type { MemoryToolDefinition, MemoryToolResult } from "../memory/search-tool.js";
import { builtinMindStoneSkills, loadMindStoneSkillArtifact, validateSkillId } from "./artifacts.js";
import { skillFilesFingerprint } from "./code.js";
import { AVAILABLE_SKILL_TURN_ON, SKILL_LOAD_MAX_CHARS, SKILL_LOAD_TOOL_NAME, renderMindStoneSkillForPrompt, resolveTurnMindStoneSkills } from "./prompt.js";

/** Where this turn may read skills' files (#403): the sandbox's root, and whether the mirror holds a version. */
export type SkillLoadFilesAccess = { root?: string; isPublished?: (id: string, fingerprint: string) => boolean };

export type SkillLoadOutcome =
  | { ok: true; id: string; text: string; chars: number; truncated: boolean }
  | { ok: false; reason: "invalid_id" | "not_loadable" | "disabled" | "off" | "outside_list" | "not_installed" | "load_failed"; text: string; loadable: string[] };

/** The id as it may be repeated back: one line, at most 64 characters. */
function echo(id: unknown): string {
  const text = typeof id === "string" ? id : JSON.stringify(id) ?? "";
  // eslint-disable-next-line no-control-regex
  return JSON.stringify(text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, " ").slice(0, 64));
}

/** One skill_load call: the skill's full text, or a refusal that names what can be loaded. Never throws. */
export function loadMindStoneSkillForTurn(skillsDir: string, id: unknown, options: { only?: string[]; maxChars?: number; files?: SkillLoadFilesAccess } = {}): SkillLoadOutcome {
  const turn = resolveTurnMindStoneSkills(skillsDir, options.only);
  const loadable = turn.skills.map((skill) => skill.id);
  const canLoad = loadable.length ? ` Skills you can load: ${loadable.join(", ")}.` : " No skill can be loaded on this turn.";
  const wanted = typeof id === "string" ? id.trim() : "";
  if (!wanted || validateSkillId(wanted)) {
    return { ok: false, reason: "invalid_id", loadable, text: `Not loaded: ${echo(id)} is not a skill id (lowercase letters, digits and hyphens).${canLoad}` };
  }
  if (!loadable.includes(wanted)) {
    // An unreadable disabled list counts every skill as disabled (fail closed): say that, not "enable it".
    if (turn.disabledUnreadable && turn.disabled.includes(wanted)) {
      return { ok: false, reason: "disabled", loadable, text: `Not loaded: the list of disabled skills can't be read, so no skill can be loaded until an admin fixes it.${canLoad}` };
    }
    if (turn.disabled.includes(wanted) || turn.allDisabled.includes(wanted)) {
      return { ok: false, reason: "disabled", loadable, text: `Not loaded: the skill "${wanted}" is disabled, so you must not act on it; an admin can enable it again on the Skills page.${canLoad}` };
    }
    // Here, but not on for this turn (#462): say how it is turned on, so the agent can tell the person.
    const tell = " Don't follow it or say you used it: tell the person what it does and how it is turned on, and offer to go ahead once it is on.";
    if (turn.offByDefault.includes(wanted)) {
      return { ok: false, reason: "off", loadable, text: `Not loaded: the skill "${wanted}" is off here: ${AVAILABLE_SKILL_TURN_ON.off}.${tell}${canLoad}` };
    }
    if (turn.outsideList.includes(wanted)) {
      return { ok: false, reason: "outside_list", loadable, text: `Not loaded: the skill "${wanted}" is on here, but not in the skill list of the persona or workflow step answering this turn: ${AVAILABLE_SKILL_TURN_ON.outside_list}.${tell}${canLoad}` };
    }
    if (!turn.installed.some((skill) => skill.id === wanted) && builtinMindStoneSkills().some((skill) => skill.artifact.id === wanted)) {
      return { ok: false, reason: "not_installed", loadable, text: `Not loaded: the skill "${wanted}" is built in, but not installed here: ${AVAILABLE_SKILL_TURN_ON.not_installed}.${tell}${canLoad}` };
    }
    return { ok: false, reason: "not_loadable", loadable, text: `Not loaded: "${wanted}" is not a skill you can load on this turn.${canLoad}` };
  }
  const loaded = loadMindStoneSkillArtifact(skillsDir, wanted, "installed");
  if (!loaded.ok) return { ok: false, reason: "load_failed", loadable, text: `Not loaded: the skill "${wanted}" could not be read.${canLoad}` };
  const maxChars = options.maxChars ?? SKILL_LOAD_MAX_CHARS;
  const skillMarkdown = loaded.skill.skillMarkdown ?? "";
  const manifest = loaded.skill.artifact.files ?? [];
  const root = options.files?.root;
  const files = manifest.length > 0
    ? { root, available: Boolean(root && options.files?.isPublished?.(wanted, skillFilesFingerprint(skillMarkdown, manifest))) }
    : undefined;
  const whole = renderMindStoneSkillForPrompt(loaded.skill.artifact, skillMarkdown, { files });
  const rendered = renderMindStoneSkillForPrompt(loaded.skill.artifact, skillMarkdown, { maxChars, files });
  const truncated = rendered !== whole;
  return {
    ok: true,
    id: wanted,
    chars: rendered.length,
    truncated,
    text: `The skill "${wanted}", loaded. Follow its instructions for this request.\n${rendered}`,
  };
}

const SKILL_LOAD_PARAMETERS = {
  type: "object",
  properties: {
    id: { type: "string", description: "The skill's id, exactly as the skills list in your prompt gives it." },
  },
  required: ["id"],
} as const;

/** The skill_load tool over a skills directory, for a turn narrowed by `only` (the persona's or step's list). */
export function createSkillLoadTool(options: {
  skillsDir: string;
  only?: string[];
  maxChars?: number;
  files?: SkillLoadFilesAccess;
  /** Called with the id of each skill loaded (#462: the gateway records it, for "not used in the last 30 days"). Never fails the call. */
  onLoaded?: (id: string) => void;
}): MemoryToolDefinition {
  return {
    name: SKILL_LOAD_TOOL_NAME,
    label: "Load skill",
    description: "Load an installed skill's full instructions by its id, from the skills list in your prompt. Call it before following a skill whose description matches the request, then follow what it returns.",
    parameters: SKILL_LOAD_PARAMETERS,
    async execute(_toolCallId, params): Promise<MemoryToolResult> {
      const outcome = loadMindStoneSkillForTurn(options.skillsDir, (params as { id?: unknown } | undefined)?.id, { only: options.only, maxChars: options.maxChars, files: options.files });
      if (outcome.ok && options.onLoaded) {
        try {
          options.onLoaded(outcome.id);
        } catch {
          // Recording never fails the call.
        }
      }
      return {
        content: [{ type: "text", text: outcome.text }],
        details: outcome.ok ? { skill: outcome.id, chars: outcome.chars, truncated: outcome.truncated } : { error: outcome.reason },
      };
    },
  };
}
