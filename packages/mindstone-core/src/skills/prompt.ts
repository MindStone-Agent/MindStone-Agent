import { estimatePromptTokens } from "../context/index.js";
import { discoverMindStoneSkills, loadMindStoneSkillArtifact, skillOutlineMarkdown, type MindStoneSkillArtifact } from "./artifacts.js";
import { readDisabledMindStoneSkills } from "./disabled.js";

/**
 * Installed skills in the owner's prompt (#104). Every field an admin reviews
 * before installing (label, description, goal, when to use, outputs, safety
 * notes and SKILL.md) is what the agent reads. Skills past the budget are
 * listed by name only, and the Skills page says which.
 */
export const SKILLS_PROMPT_BUDGET = 24_000;

export type MindStoneSkillsPromptResult = {
  promptText: string;
  tokens: number;
  installed: number;
  /** Installed skills whose full text is in the prompt. */
  inPrompt: string[];
  /** Characters of the budget those skills take. */
  used: number;
  /** The budget they were measured against. */
  budget: number;
  /** Installed skills over the budget: only their id, label and description are in the prompt. */
  listedOnly: string[];
  /** The active persona's skill list, when it has one (#125): only these are in the prompt. */
  only?: string[];
  /** Listed skills that aren't installed: skipped, and recorded here. */
  missing?: string[];
  /**
   * Installed skills an admin has disabled (#287), left out of this prompt:
   * with `only`, the listed ones; otherwise every disabled installed skill.
   * The prompt names them by id only, so the agent can say so if asked.
   */
  disabled?: string[];
  /** The list of disabled skills couldn't be trusted, so every installed skill was left out (fail closed). */
  disabledUnreadable?: boolean;
};

/** A skill's text can't close the wrapper it sits in. */
function contained(text: string): string {
  return text.replace(/<\/(skill|mindstone-skills)\b/gi, "</ $1");
}

/**
 * One installed skill as the agent reads it: every reviewed field, then
 * SKILL.md. A SKILL.md that is only the outline generated from those fields
 * is shown once, not twice.
 */
export function renderMindStoneSkillForPrompt(artifact: MindStoneSkillArtifact, skillMarkdown: string): string {
  const list = (title: string, items?: string[]) => (items && items.length ? [`${title}:`, ...items.map((item) => `- ${item}`)] : []);
  const body = skillMarkdown.trim();
  const fields = body === skillOutlineMarkdown(artifact).trim()
    ? [body]
    : [
        `Label: ${artifact.label}`,
        `Description: ${artifact.description}`,
        ...(artifact.goal ? [`Goal: ${artifact.goal}`] : []),
        ...list("When to use", artifact.whenToUse),
        ...list("Outputs", artifact.outputs),
        ...list("Safety notes", artifact.safetyNotes),
        "Instructions (SKILL.md):",
        body,
      ];
  return [`<skill id="${artifact.id}">`, contained(fields.join("\n")), "</skill>"].join("\n");
}

/**
 * `only` is the active persona's skill list (#125): just those installed
 * skills go in, and a listed skill that isn't installed is skipped and named
 * in `missing`. Absent `only` means every installed skill, as before.
 */
export function buildMindStoneSkillsPrompt(skillsDir: string, options: { budget?: number; only?: string[] } = {}): MindStoneSkillsPromptResult {
  const budget = options.budget ?? SKILLS_PROMPT_BUDGET;
  // Nothing here may fail an owner's turn: an unreadable skills directory
  // means no skills this turn, and a skill that doesn't load is left out.
  let installed: ReturnType<typeof discoverMindStoneSkills> = [];
  try {
    installed = discoverMindStoneSkills(skillsDir).filter((skill) => skill.source === "installed" && !skill.error);
  } catch {
    installed = [];
  }
  const only = options.only ? [...new Set(options.only)] : undefined;
  const missing = only ? only.filter((id) => !installed.some((skill) => skill.id === id)) : undefined;
  if (only) installed = installed.filter((skill) => only.includes(skill.id));
  // Disabled skills (#287) are out, whatever lists them. A list that can't be
  // trusted leaves every installed skill out until it is fixed.
  const disabledList = readDisabledMindStoneSkills(skillsDir);
  const isDisabled = (id: string) => !disabledList.ok || disabledList.ids.has(id);
  const disabled = installed.filter((skill) => isDisabled(skill.id)).map((skill) => skill.id);
  installed = installed.filter((skill) => !isDisabled(skill.id));
  const full: string[] = [];
  const listed: string[] = [];
  const inPrompt: string[] = [];
  const listedOnly: string[] = [];
  let used = 0;
  for (const summary of installed) {
    const loaded = loadMindStoneSkillArtifact(skillsDir, summary.id, "installed");
    if (!loaded.ok) continue;
    const block = renderMindStoneSkillForPrompt(loaded.skill.artifact, loaded.skill.skillMarkdown ?? "");
    if (used + block.length <= budget) {
      full.push(block);
      inPrompt.push(summary.id);
      used += block.length;
    } else {
      listed.push(contained(`- ${summary.id}: ${summary.label}. ${summary.description ?? ""}`.trim()));
      listedOnly.push(summary.id);
    }
  }
  const lines = ["<mindstone-skills>"];
  if (full.length || listed.length) {
    lines.push(
      only
        ? "The active persona's skills. Follow a skill's instructions when the owner's request matches it."
        : "Installed skills. Follow a skill's instructions when the owner's request matches it.",
      ...full,
    );
    if (listed.length) {
      lines.push(
        "These installed skills are over the prompt budget, so their instructions aren't loaded. If the owner asks for one, say so: an admin can remove other skills to make room.",
        ...listed,
      );
    }
  } else if (disabled.length) {
    // `only` can come from the persona or from a workflow step that narrowed it: the words fit both.
    lines.push(only ? "Every skill on this turn's skill list is disabled." : "Every installed skill is disabled.");
  } else {
    lines.push(only ? "The active persona has no installed skills." : "No skills are installed yet.");
  }
  if (disabled.length) {
    // Ids only: they are lowercase letters, digits and hyphens, never a skill's text.
    lines.push(
      `${only ? "This turn's skill list names these skills, but an admin has disabled them" : "An admin has disabled these installed skills"}, so their instructions aren't loaded and you must not act on them: ${disabled.join(", ")}. If the owner asks for one, say that the skill is disabled and that an admin can enable it again on the Skills page.`,
    );
  }
  lines.push(
    "When the owner asks you to create a skill, draft it and propose it for install by ending your reply with one fenced block, with the closing ``` on its own line:",
    "```mindstone-skill-proposal",
    '{"id":"lowercase-with-hyphens","label":"Short name","description":"What it does","goal":"What it is for","whenToUse":["..."],"outputs":["..."],"safetyNotes":["..."],"instructions":"The skill\'s instructions, in markdown"}',
    "```",
    "Before the block, tell the owner in a sentence or two what the skill does. Don't say yourself that it is waiting for approval or where to approve it: where the owner reads your reply, that is added for them.",
    "The block itself is never shown to the owner: it is taken out of your reply and becomes the proposal. So don't mention the block, don't say it is below, and don't say you can't tell whether it arrived.",
    "Only propose a skill when the owner asks for one. It is held for the owner's approval and does nothing until then.",
    "</mindstone-skills>",
  );
  const promptText = lines.join("\n");
  return {
    promptText,
    tokens: estimatePromptTokens(promptText),
    installed: installed.length,
    inPrompt,
    used,
    budget,
    listedOnly,
    ...(only ? { only } : {}),
    ...(missing?.length ? { missing } : {}),
    ...(disabled.length ? { disabled } : {}),
    ...(disabledList.ok ? {} : { disabledUnreadable: true }),
  };
}
