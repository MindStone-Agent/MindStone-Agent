/**
 * `skill_describe` (#462): a skill's full description, read only, so the agent never has to guess what a skill
 * does from its name. The gateway offers it on the turns that get the skills catalog, with the "Available to
 * turn on" block (skills.listAvailable).
 *
 * Enforced here, whatever the model sends:
 * - Trusted text only: an installed skill (an Admin installed it, or it shipped) or a shipped built-in. Drafts
 *   and pending proposals are never read: an id that is only a draft is "no skill by that id".
 * - The skill's fields (label, description, goal, when to use, outputs, safety notes) and, for a built-in, what
 *   it needs. Never its instructions (SKILL.md): those come only from skill_load, for a skill that is on.
 * - Each field is one line and capped, and nothing can close the wrapper it sits in.
 * - It says whether the skill is on for this turn, and if not, how it is turned on.
 */
import type { MemoryToolDefinition, MemoryToolResult } from "../memory/search-tool.js";
import { builtinMindStoneSkills, discoverMindStoneSkills, loadMindStoneSkillArtifact, validateSkillId, type MindStoneSkillArtifact } from "./artifacts.js";
import { availableSkillTurnOnSentence, SKILL_DESCRIBE_TOOL_NAME, SKILL_LOAD_TOOL_NAME, resolveTurnMindStoneSkills } from "./prompt.js";

/** What each built-in skill needs to do all of its work, in the words skill_describe gives (#462). */
export const BUILTIN_SKILL_NEEDS: Readonly<Record<string, readonly string[]>> = {
  "market-research": ["Web search and pages (MindStone settings, Web search and pages) to research and cite sources"],
  "calendar-help": ["The Google Calendar connector, set up on the gateway host, to propose events; without it, it can still plan a schedule"],
  "email-triage": ["Nothing for an email pasted into the chat; the email connector, set up on the gateway host, for email it delivers"],
  "deck-builder": ["The deck service (its build_deck tool), an optional part of the Docker stack; without it, it gives the outline"],
  "exec-summary": ["The deck service only for a slide deck; the summary itself needs nothing"],
  "control-mapping": ["A knowledge base holding the organization's policies and procedures, to search and cite"],
  "deliverable-tracker": ["Memory saving (memory_save), offered in the Admin's own Console chats, to keep the list"],
  godot: ["Godot in the sandbox image (install-stack.sh --with-godot, install-stack.ps1 -WithGodot) and the shell tools turned on"],
};

export const SKILL_DESCRIBE_FIELD_MAX_CHARS = 1_000;
export const SKILL_DESCRIBE_ITEM_MAX_CHARS = 300;
export const SKILL_DESCRIBE_MAX_ITEMS = 10;

function oneLine(text: string, max: number): string {
  // eslint-disable-next-line no-control-regex
  const flat = text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029\s]+/g, " ").trim();
  return flat.length <= max ? flat : `${flat.slice(0, Math.max(0, max - 3)).trimEnd()}...`;
}

function contained(text: string): string {
  return text.replace(/<\/(skill|mindstone-skills|available-to-turn-on)\b/gi, "</ $1");
}

function echo(id: unknown): string {
  const text = typeof id === "string" ? id : JSON.stringify(id) ?? "";
  // eslint-disable-next-line no-control-regex
  return JSON.stringify(text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, " ").slice(0, 64));
}

export type SkillDescribeOutcome = { ok: true; id: string; text: string; state: "on" | "off" | "outside_list" | "disabled" | "not_installed" } | { ok: false; reason: "invalid_id" | "not_found"; text: string };

/** One skill_describe call. Never throws. */
export function describeMindStoneSkillForTurn(skillsDir: string, id: unknown, options: { only?: string[] } = {}): SkillDescribeOutcome {
  const wanted = typeof id === "string" ? id.trim() : "";
  if (!wanted || validateSkillId(wanted)) return { ok: false, reason: "invalid_id", text: `No description: ${echo(id)} is not a skill id (lowercase letters, digits and hyphens).` };
  const turn = resolveTurnMindStoneSkills(skillsDir, options.only);
  const notFound: SkillDescribeOutcome = { ok: false, reason: "not_found", text: `No skill by the id "${wanted}" is here. Name only skills listed in your prompt.` };
  // A User agent's turn (an empty list) has no skills at all, and learns of none.
  if (turn.only && turn.only.length === 0) return notFound;
  let artifact: MindStoneSkillArtifact | undefined;
  let present = false;
  try {
    present = discoverMindStoneSkills(skillsDir).some((skill) => skill.source === "installed" && skill.id === wanted);
  } catch {
    present = false;
  }
  if (turn.installed.some((skill) => skill.id === wanted)) {
    const loaded = loadMindStoneSkillArtifact(skillsDir, wanted, "installed");
    if (loaded.ok) artifact = loaded.skill.artifact;
  } else if (!present) {
    artifact = builtinMindStoneSkills().find((skill) => skill.artifact.id === wanted)?.artifact;
  }
  if (!artifact) return notFound;
  const state: Extract<SkillDescribeOutcome, { ok: true }>["state"] = turn.skills.some((skill) => skill.id === wanted)
    ? "on"
    : turn.allDisabled.includes(wanted)
      ? "disabled"
      : turn.offByDefault.includes(wanted)
        ? "off"
        : turn.outsideList.includes(wanted)
          ? "outside_list"
          : present
            ? "disabled"
            : "not_installed";
  const list = (title: string, items?: readonly string[]) => {
    const kept = (items ?? []).map((item) => oneLine(item, SKILL_DESCRIBE_ITEM_MAX_CHARS)).filter(Boolean).slice(0, SKILL_DESCRIBE_MAX_ITEMS);
    return kept.length ? [`${title}:`, ...kept.map((item) => `- ${item}`)] : [];
  };
  // What it needs: only for a built-in's own text (an Admin's skill under the same id says what it says).
  const needs = artifact.origin === "builtin" ? BUILTIN_SKILL_NEEDS[wanted] : undefined;
  const fields = [
    `Label: ${oneLine(artifact.label, 80)}`,
    `Description: ${oneLine(artifact.description, SKILL_DESCRIBE_FIELD_MAX_CHARS)}`,
    ...(artifact.goal ? [`Goal: ${oneLine(artifact.goal, SKILL_DESCRIBE_FIELD_MAX_CHARS)}`] : []),
    ...list("When to use", artifact.whenToUse),
    ...list("Outputs", artifact.outputs),
    ...list("Safety notes", artifact.safetyNotes),
    ...list("Needs", needs),
    state === "on"
      ? `State: on for this turn. Load it with ${SKILL_LOAD_TOOL_NAME} before you follow it.`
      : `State: ${availableSkillTurnOnSentence(state)} You can't load it on this turn: don't follow it or say you used it.`,
  ];
  return {
    ok: true,
    id: wanted,
    state,
    text: [`<skill-description id="${wanted}">`, contained(fields.join("\n")), "</skill-description>"].join("\n"),
  };
}

const SKILL_DESCRIBE_PARAMETERS = {
  type: "object",
  properties: {
    id: { type: "string", description: "The skill's id, exactly as your prompt lists it." },
  },
  required: ["id"],
} as const;

/** The skill_describe tool over a skills directory, for a turn narrowed by `only`. */
export function createSkillDescribeTool(options: { skillsDir: string; only?: string[] }): MemoryToolDefinition {
  return {
    name: SKILL_DESCRIBE_TOOL_NAME,
    label: "Describe skill",
    description: "Read a skill's full description by its id: what it does, when to use it, what it gives and what it needs, and whether it is on. Read only; it never loads the skill's instructions.",
    parameters: SKILL_DESCRIBE_PARAMETERS,
    async execute(_toolCallId, params): Promise<MemoryToolResult> {
      const outcome = describeMindStoneSkillForTurn(options.skillsDir, (params as { id?: unknown } | undefined)?.id, { only: options.only });
      return {
        content: [{ type: "text", text: outcome.text }],
        details: outcome.ok ? { skill: outcome.id, state: outcome.state } : { error: outcome.reason },
      };
    },
  };
}
