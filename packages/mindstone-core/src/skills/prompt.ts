import { estimatePromptTokens } from "../context/index.js";
import type { MindStoneConfig } from "../config/types.js";
import { builtinMindStoneSkills, discoverMindStoneSkills, loadMindStoneSkillArtifact, skillOutlineMarkdown, validateSkillId, type MindStoneSkillArtifact, type MindStoneSkillSummary } from "./artifacts.js";
import { readDisabledMindStoneSkills } from "./disabled.js";
import { PROPOSAL_SHAPES } from "../channels/proposal-repair.js";

/**
 * Installed skills in the owner's prompt (#104), in one of two forms:
 *
 * - "full": every field an admin reviews before installing (label,
 *   description, goal, when to use, outputs, safety notes and SKILL.md) is in
 *   the prompt. Skills past the budget are listed by name and description only.
 * - "catalog" (#342 item 5): one line per skill (id, label, description and
 *   its when-to-use lines, cleaned and capped), and the agent loads a skill's
 *   full text with the `skill_load` tool when a request matches it. The budget
 *   bounds the catalog: past it, a skill gets a short line (id, label and the
 *   start of its description) and can still be loaded.
 *
 * A turn gets the catalog only when it is also offered `skill_load` (the
 * gateway's pi-session turns, see skillsLoadOnDemand); every other surface
 * (core chat, the Pi adapter, a no-extensions install, `skills.loadOnDemand`
 * false) gets the full form, since it has no way to load a skill.
 */
export const SKILLS_PROMPT_BUDGET = 24_000;

/** The tool a catalog turn loads a skill's full text with (#342 item 5). */
export const SKILL_LOAD_TOOL_NAME = "skill_load";
/** The most of a skill's label one catalog line carries. */
export const SKILL_CATALOG_LABEL_MAX_CHARS = 80;
/** The most of a skill's description one catalog line carries. */
export const SKILL_CATALOG_DESCRIPTION_MAX_CHARS = 300;
/** At most this many when-to-use lines in a catalog line, each at most SKILL_CATALOG_WHEN_MAX_CHARS. */
export const SKILL_CATALOG_WHEN_MAX_LINES = 5;
export const SKILL_CATALOG_WHEN_MAX_CHARS = 160;
/** A skill past the catalog's budget: the start of its description, at most this long. */
export const SKILL_CATALOG_SHORT_MAX_CHARS = 120;
/** The most of a skill's text one skill_load call returns. */
export const SKILL_LOAD_MAX_CHARS = 40_000;

export type MindStoneSkillsPromptMode = "full" | "catalog";

export type MindStoneSkillsPromptResult = {
  promptText: string;
  tokens: number;
  installed: number;
  /** "full": skills' whole text is in the prompt; "catalog": one line each, loaded on demand with skill_load. */
  mode: MindStoneSkillsPromptMode;
  /**
   * Installed skills in the prompt within the budget. Full form: their whole text. Catalog form: their
   * catalog line (description and when-to-use lines); their text loads with skill_load.
   */
  inPrompt: string[];
  /** Characters of the budget those skills take. */
  used: number;
  /** The budget they were measured against. */
  budget: number;
  /**
   * Installed skills over the budget: only their id, label and description are in the prompt (the catalog
   * form cuts the description short). In the catalog form they can still be loaded with skill_load.
   */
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
  /** The "Available to turn on" block's skills, in its order (#462); absent when the block is off. */
  available?: { id: string; group: AvailableSkillGroup }[];
  /** Characters the block's skill lines take. */
  availableUsed?: number;
  /** Block skills past its budget (a short line each), and past its cap (ids only). */
  availableShort?: string[];
  availableIdsOnly?: string[];
  /** Block skills past even the ids: counted only. */
  availableOmitted?: number;
};

/** A skill's text can't close the wrapper it sits in. */
function contained(text: string): string {
  return text.replace(/<\/(skill|mindstone-skills|available-to-turn-on)\b/gi, "</ $1");
}

/** Text on one line: control characters, line and paragraph separators and runs of space become one space; cut to `max`. */
function oneLine(text: string, max: number): string {
  // eslint-disable-next-line no-control-regex
  const flat = text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029\s]+/g, " ").trim();
  return flat.length <= max ? flat : `${flat.slice(0, Math.max(0, max - 3)).trimEnd()}...`;
}

/**
 * The skills a turn may use (#342 item 5 shares it between the prompt and skill_load, so the two can never
 * disagree): installed skills that load and have a valid id, narrowed by `only` (the active persona's or a
 * workflow step's list), less the disabled ones. A disabled list that can't be trusted leaves every one out.
 * Never throws: an unreadable skills directory is no skills.
 *
 * Off by default (#462): a skill on the off-by-default list is on only for a turn whose `only` names it (a
 * persona or workflow step brings its skills on while it answers); a turn without a list leaves it out. An
 * admin's Disable wins over every list. What is left out, and why, is returned for the "Available to turn on"
 * block and skill_load's refusals: `offByDefault` (off on this turn), `outsideList` (on, but not in `only`)
 * and `allDisabled` (every disabled installed skill, listed or not).
 */
export function resolveTurnMindStoneSkills(skillsDir: string, only?: string[]): {
  skills: MindStoneSkillSummary[];
  only?: string[];
  missing?: string[];
  disabled: string[];
  disabledUnreadable: boolean;
  /** Installed skills off by default, and not brought on by this turn's list (#462). */
  offByDefault: string[];
  /** Installed skills that are on, but left out by this turn's list (#462). */
  outsideList: string[];
  /** Every installed skill an admin has disabled, whatever this turn's list says (#462). */
  allDisabled: string[];
  /** Every installed skill that loads, with a valid id, before any list or switch (#462). */
  installed: MindStoneSkillSummary[];
} {
  let everyInstalled: MindStoneSkillSummary[] = [];
  try {
    everyInstalled = discoverMindStoneSkills(skillsDir).filter((skill) => skill.source === "installed" && !skill.error && !validateSkillId(skill.id));
  } catch {
    everyInstalled = [];
  }
  const list = only ? [...new Set(only)] : undefined;
  const missing = list ? list.filter((id) => !everyInstalled.some((skill) => skill.id === id)) : undefined;
  const installed = list ? everyInstalled.filter((skill) => list.includes(skill.id)) : everyInstalled;
  // Disabled skills (#287) are out, whatever lists them. A list that can't be
  // trusted leaves every installed skill out until it is fixed.
  const disabledList = readDisabledMindStoneSkills(skillsDir);
  const isDisabled = (id: string) => !disabledList.ok || disabledList.ids.has(id);
  const isOffByDefault = (id: string) => disabledList.ok && disabledList.offByDefault.has(id);
  const disabled = installed.filter((skill) => isDisabled(skill.id)).map((skill) => skill.id);
  // Off by default and not named by this turn's list: out. Named by the list: on (installed is already narrowed).
  const offHere = (id: string) => !list && isOffByDefault(id);
  return {
    skills: installed.filter((skill) => !isDisabled(skill.id) && !offHere(skill.id)),
    ...(list ? { only: list } : {}),
    ...(missing?.length ? { missing } : {}),
    disabled,
    disabledUnreadable: !disabledList.ok,
    offByDefault: everyInstalled.filter((skill) => !isDisabled(skill.id) && isOffByDefault(skill.id) && !(list?.includes(skill.id) ?? false)).map((skill) => skill.id),
    outsideList: list ? everyInstalled.filter((skill) => !isDisabled(skill.id) && !isOffByDefault(skill.id) && !list.includes(skill.id)).map((skill) => skill.id) : [],
    allDisabled: everyInstalled.filter((skill) => isDisabled(skill.id)).map((skill) => skill.id),
    installed: everyInstalled,
  };
}

/** At most this many of a skill's file paths are named in its note (#403); past it, its top-level folders with counts. */
export const SKILL_FILES_NOTE_MAX_PATHS = 30;

/**
 * Where a skill's files are for this render (#403). `available` with a `root`: the sandbox has them at
 * `<root>/<id>/` now (the gateway's mirror published this very version). Otherwise the agent is told
 * they exist but this turn can't read them.
 */
export type SkillFilesRender = { root?: string; available: boolean };

/** The note at the top of a skill with files: where they are (or that this turn has none), and what is there. */
function skillFilesNote(artifact: MindStoneSkillArtifact, files: SkillFilesRender | undefined): string | undefined {
  const manifest = artifact.files ?? [];
  if (manifest.length === 0) return undefined;
  const count = `${manifest.length} file${manifest.length === 1 ? "" : "s"}`;
  if (!files?.available || !files.root) {
    return `[This skill has ${count}, which only the sandbox has; this turn has none, so don't try to read them.]`;
  }
  const dir = `${files.root}/${artifact.id}/`;
  const top = new Map<string, number>();
  for (const entry of manifest) {
    const slash = entry.path.indexOf("/");
    const key = slash === -1 ? entry.path : `${entry.path.slice(0, slash)}/`;
    top.set(key, (top.get(key) ?? 0) + 1);
  }
  const folders = [...top.keys()].filter((key) => key.endsWith("/"));
  const listing = manifest.length <= SKILL_FILES_NOTE_MAX_PATHS
    ? `Files: ${manifest.map((entry) => entry.path).join(", ")}.`
    : `Top level: ${[...top.entries()].map(([key, n]) => (key.endsWith("/") ? `${key} (${n} files)` : key)).join(", ")}.`;
  return [
    `[This skill's files are in the sandbox, read-only, at ${dir}: SKILL.md and ${count}${folders.length ? ` (folders: ${folders.join(", ")})` : ""}.`,
    `Paths in its instructions are relative to ${dir}. Read them with read or bash; run scripts with their interpreter (python3 ${dir}scripts/x.py, bash ..., node ...), since they have no exec bit; write output in your working folder, never under ${files.root}.`,
    `${listing}]`,
  ].join(" ");
}

/**
 * One installed skill as the agent reads it: every reviewed field, then
 * SKILL.md. A SKILL.md that is only the outline generated from those fields
 * is shown once, not twice. `maxChars` cuts the text inside the wrapper (the
 * wrapper itself always closes), with a line that says so.
 *
 * A skill with files (#403) gets a note at the very top, before the fields,
 * so a cut can never remove it: where its files are in the sandbox, or that
 * this turn has none. When its files are available and its text is cut, the
 * cut line names the line of SKILL.md to read on from in the sandbox. A
 * text-only skill renders exactly as before.
 */
export function renderMindStoneSkillForPrompt(artifact: MindStoneSkillArtifact, skillMarkdown: string, options: { maxChars?: number; files?: SkillFilesRender } = {}): string {
  const list = (title: string, items?: string[]) => (items && items.length ? [`${title}:`, ...items.map((item) => `- ${item}`)] : []);
  const body = skillMarkdown.trim();
  const note = skillFilesNote(artifact, options.files);
  const head = body === skillOutlineMarkdown(artifact).trim()
    ? []
    : [
        `Label: ${artifact.label}`,
        `Description: ${artifact.description}`,
        ...(artifact.goal ? [`Goal: ${artifact.goal}`] : []),
        ...list("When to use", artifact.whenToUse),
        ...list("Outputs", artifact.outputs),
        ...list("Safety notes", artifact.safetyNotes),
        "Instructions (SKILL.md):",
      ];
  const fields = [...(note ? [note] : []), ...head, body];
  let text = fields.join("\n");
  if (options.maxChars !== undefined && text.length > options.maxChars) {
    const kept = text.slice(0, options.maxChars);
    const filesRoot = note && options.files?.available && options.files.root ? `${options.files.root}/${artifact.id}/SKILL.md` : undefined;
    if (filesRoot) {
      // The line of SKILL.md (as it is on disk, leading blank lines included) the cut fell in: read on from there.
      const bodyStart = text.length - body.length;
      const leading = skillMarkdown.slice(0, skillMarkdown.length - skillMarkdown.trimStart().length).split("\n").length - 1;
      const line = kept.length <= bodyStart ? 1 : leading + kept.slice(bodyStart).split("\n").length;
      text = `${kept}\n[cut at line ${line} of SKILL.md: read ${filesRoot} from line ${line} (read's offset) for the rest]`;
    } else {
      text = `${kept}\n[The rest of this skill's text is cut: it is longer than ${options.maxChars} characters.]`;
    }
  }
  return [`<skill id="${artifact.id}">`, contained(text), "</skill>"].join("\n");
}

/**
 * One skill's catalog line (#342 item 5): id, label, description and its when-to-use lines, each on one line
 * and capped, so a catalog line can never carry a skill's instructions or break the block it sits in.
 */
export function renderMindStoneSkillCatalogEntry(artifact: MindStoneSkillArtifact): string {
  const when = (artifact.whenToUse ?? [])
    .slice(0, SKILL_CATALOG_WHEN_MAX_LINES)
    .map((line) => oneLine(line, SKILL_CATALOG_WHEN_MAX_CHARS).replace(/[\s.;]+$/, ""))
    .filter(Boolean);
  const description = oneLine(artifact.description, SKILL_CATALOG_DESCRIPTION_MAX_CHARS);
  return contained(`- ${artifact.id} (${oneLine(artifact.label, SKILL_CATALOG_LABEL_MAX_CHARS)}): ${description}${when.length ? ` Use when: ${when.join("; ")}.` : ""}`);
}

/** A skill past the catalog's budget: id, label and the start of its description. */
function renderMindStoneSkillCatalogShortEntry(artifact: MindStoneSkillArtifact): string {
  return contained(`- ${artifact.id} (${oneLine(artifact.label, SKILL_CATALOG_LABEL_MAX_CHARS)}): ${oneLine(artifact.description, SKILL_CATALOG_SHORT_MAX_CHARS)}`);
}

/**
 * Whether this install's gateway turns load skills on demand (#342 item 5): `skills.loadOnDemand` (on unless
 * set false), on the pi-session route (the only one that runs the gateway's tools), without
 * `routing.pi.noExtensions` (which takes away every tool the gateway adds). A turn that gets skills at all
 * (the owner's, a connector's toolSenders') then gets the catalog and `skill_load`; otherwise the full form.
 */
export function skillsLoadOnDemand(config: MindStoneConfig | undefined): boolean {
  if (config?.skills?.loadOnDemand === false) return false;
  if (config?.routing?.mode !== "pi-session") return false;
  if (config?.routing?.pi?.noExtensions === true) return false;
  return true;
}

/** Problems with the `skills` section, as the config validator lists them. */
export function skillsConfigIssues(skills: unknown): string[] {
  if (skills === undefined) return [];
  if (!skills || typeof skills !== "object" || Array.isArray(skills)) return ["skills must be an object"];
  const issues: string[] = [];
  for (const key of ["loadOnDemand", "listAvailable"] as const) {
    const value = (skills as Record<string, unknown>)[key];
    if (value !== undefined && typeof value !== "boolean") issues.push(`skills.${key} must be true or false`);
  }
  return issues;
}

/**
 * Whether turns get the "Available to turn on" block and skill_describe (#462): `skills.listAvailable`, on
 * unless set false. Off, the agent knows only the skills that are on for the turn, as before #462.
 */
export function skillsListAvailable(config: MindStoneConfig | undefined): boolean {
  return config?.skills?.listAvailable !== false;
}

/** The skill_describe tool (#462): an available skill's full description, never its instructions. */
export const SKILL_DESCRIBE_TOOL_NAME = "skill_describe";
/** Characters of full catalog lines the "Available to turn on" block may hold (#462); past it, short lines. */
export const AVAILABLE_SKILLS_BUDGET = 8_000;
/** The most the whole block may take, its instructions and every line included: a hard cap. */
export const AVAILABLE_SKILLS_MAX_CHARS = 12_000;
/** At most this many persona or workflow names after "comes on with", each at most 80 characters. */
export const AVAILABLE_COMES_WITH_MAX = 3;

/** Why a skill is in the "Available to turn on" block, in the block's order (the last group loses full lines first). */
export type AvailableSkillGroup = "off" | "outside_list" | "disabled" | "not_installed";
export const AVAILABLE_SKILL_GROUPS: readonly AvailableSkillGroup[] = ["off", "outside_list", "disabled", "not_installed"];

export type AvailableMindStoneSkill = { id: string; group: AvailableSkillGroup; artifact: MindStoneSkillArtifact };

/** How each group reads in the block (#462). */
export const AVAILABLE_SKILL_GROUP_TITLE: Readonly<Record<AvailableSkillGroup, string>> = {
  off: "Off here",
  outside_list: "On here, but not in the skill list of the persona or workflow step answering this turn",
  disabled: "Disabled by an Admin",
  not_installed: "Built in, but not installed here",
};

/** How an Admin turns on a skill of each group (#462): the words the block, skill_load's refusal and skill_describe use. */
export const AVAILABLE_SKILL_TURN_ON: Readonly<Record<AvailableSkillGroup, string>> = {
  off: "an Admin turns it on with the Turn on button on the Skills page of the MindStone Console (it needs advanced settings), or it comes on while a persona or workflow that lists it is answering",
  outside_list: "an Admin adds it to that persona's skills on the Personas page of the MindStone Console, or makes another persona active",
  disabled: "an Admin turns it on again with Enable on the Skills page of the MindStone Console (it needs advanced settings)",
  not_installed: "an Admin installs it on the Skills page of the MindStone Console: under Built-in skills, Build a skill from this, then Install (it needs advanced settings)",
};

/** The block's last line past the room for lines (#462): how many more skills there are, after the ids it names or alone. */
export function availableMoreSentence(n: number, afterIds: boolean): string {
  return `${afterIds ? ", and" : "Also here:"} ${n} more skill${n === 1 ? "" : "s"}; an Admin can see them all on the Skills page of the MindStone Console.`;
}

/** One sentence: the group, then how it is turned on. */
export function availableSkillTurnOnSentence(group: AvailableSkillGroup): string {
  return `${AVAILABLE_SKILL_GROUP_TITLE[group]}: ${AVAILABLE_SKILL_TURN_ON[group]}.`;
}

/**
 * The skills a turn could have but doesn't (#462), from trusted text only: installed skills (an Admin
 * installed each, or it shipped) and the shipped built-ins. Drafts and pending proposals are never read.
 * Each skill appears once: installed copies win over the built-in of the same id, and a folder that is
 * there but doesn't load hides the built-in too. Empty for a turn whose list is empty (a User agent's).
 */
export function availableMindStoneSkills(skillsDir: string, turn: ReturnType<typeof resolveTurnMindStoneSkills>): AvailableMindStoneSkill[] {
  if (turn.only && turn.only.length === 0) return [];
  const out: AvailableMindStoneSkill[] = [];
  const add = (id: string, group: AvailableSkillGroup) => {
    const loaded = loadMindStoneSkillArtifact(skillsDir, id, "installed");
    if (loaded.ok) out.push({ id, group, artifact: loaded.skill.artifact });
  };
  for (const id of [...turn.offByDefault].sort()) add(id, "off");
  for (const id of [...turn.outsideList].sort()) add(id, "outside_list");
  // An unreadable list counts every installed skill as disabled (fail closed): none is offered as one to turn on.
  if (!turn.disabledUnreadable) for (const id of [...turn.allDisabled].sort()) add(id, "disabled");
  let present = new Set<string>();
  try {
    // Any entry under the id (a broken skill included): that id is not a built-in waiting to be installed.
    present = new Set(discoverMindStoneSkills(skillsDir).filter((skill) => skill.source === "installed").map((skill) => skill.id));
  } catch {
    present = new Set(turn.installed.map((skill) => skill.id));
  }
  for (const builtin of builtinMindStoneSkills().sort((a, b) => a.artifact.id.localeCompare(b.artifact.id))) {
    if (!present.has(builtin.artifact.id)) out.push({ id: builtin.artifact.id, group: "not_installed", artifact: builtin.artifact });
  }
  return out;
}

export type AvailableSkillsBlock = {
  text: string;
  available: { id: string; group: AvailableSkillGroup }[];
  /** Characters the skills' lines take in all. */
  used: number;
  /** Skills past AVAILABLE_SKILLS_BUDGET: a short line each. */
  short: string[];
  /** Skills past the room for lines: named by id only. */
  idsOnly: string[];
  /** Skills past even that: counted only ("and N more"). */
  omitted: number;
};

/**
 * The "Available to turn on" block (#462). Each skill's catalog line (the same one-line, capped rendering as the
 * active catalog), grouped by how it is turned on. Full lines until AVAILABLE_SKILLS_BUDGET, then short lines (id,
 * label, the start of the description), then ids only, then a count ("and N more"). The whole block, its instructions
 * included, never passes AVAILABLE_SKILLS_MAX_CHARS. Groups come in AVAILABLE_SKILL_GROUPS order, so built-ins that
 * aren't installed lose their full lines first.
 */
export function renderAvailableSkillsBlock(
  available: AvailableMindStoneSkill[],
  options: { describeTool?: boolean; comesWith?: Readonly<Record<string, readonly string[]>>; budget?: number; maxChars?: number } = {},
): AvailableSkillsBlock {
  const budget = options.budget ?? AVAILABLE_SKILLS_BUDGET;
  const maxChars = options.maxChars ?? AVAILABLE_SKILLS_MAX_CHARS;
  const open = "<available-to-turn-on>";
  const close = "</available-to-turn-on>";
  if (available.length === 0) {
    const text = [
      open,
      "Every skill here is on for this turn.",
      "When a request needs a specific skill that isn't in your skills list, say there is no skill for it here, and that an Admin can make one with the Skill Builder on the Skills page of the MindStone Console.",
      close,
    ].join("\n");
    return { text, available: [], used: 0, short: [], idsOnly: [], omitted: 0 };
  }
  const intro = [
    "Skills that are here but not on for this turn, one line each in the same form as your skills list. You can't load them and their instructions are not in this prompt.",
    [
      "When a request needs one of these skills: name it (its name and id), say in one sentence what it would do, and say how it is turned on (the line above its group); if the person asking can't do that, an Admin does it. Then offer to go ahead once it is on.",
      "Don't follow such a skill, and never say you used it or did the task with it.",
      options.describeTool ? `Call ${SKILL_DESCRIBE_TOOL_NAME} with its id for its full description when you need more than its line.` : "",
      "Name only skills listed in this prompt; never make one up.",
      "When a request needs a specific skill that nothing in this prompt covers, say there is no skill for it here, and that an Admin can make one with the Skill Builder on the Skills page of the MindStone Console.",
      "Answer every other request as usual: bring these up only when a request needs one.",
    ].filter(Boolean).join(" "),
  ];
  const shortNotice = "Some lines above are cut short to fit: their skills still exist as listed.";
  // Room for the skills' lines: the cap, less everything else the block may hold (every group's heading, the notice,
  // the tags, and a newline between each), so the whole block never passes the cap.
  // The count line too, at its longest (count only, every skill counted), from the same words the tail uses.
  const fixed = [open, ...intro, ...AVAILABLE_SKILL_GROUPS.map(availableSkillTurnOnSentence), shortNotice, close, availableMoreSentence(available.length, false)].reduce((sum, part) => sum + part.length + 1, 0);
  const room = Math.max(0, maxChars - fixed);
  const suffix = (id: string) => {
    const names = (options.comesWith?.[id] ?? []).map((name) => oneLine(name, SKILL_CATALOG_LABEL_MAX_CHARS)).filter(Boolean).slice(0, AVAILABLE_COMES_WITH_MAX);
    return names.length ? contained(` [comes on with: ${names.join(", ")}]`) : "";
  };
  const lines = new Map<AvailableSkillGroup, string[]>();
  const short: string[] = [];
  const pastLines: string[] = [];
  let used = 0;
  let fullUsed = 0;
  for (const skill of available) {
    const full = `${renderMindStoneSkillCatalogEntry(skill.artifact)}${skill.group === "off" ? suffix(skill.id) : ""}`;
    let line: string | undefined;
    if (fullUsed + full.length <= budget && used + full.length + 1 <= room) {
      line = full;
      fullUsed += full.length;
    } else {
      const brief = `${renderMindStoneSkillCatalogShortEntry(skill.artifact)}${skill.group === "off" ? suffix(skill.id) : ""}`;
      if (used + brief.length + 1 <= room) {
        line = brief;
        short.push(skill.id);
      }
    }
    if (line === undefined) {
      pastLines.push(skill.id);
      continue;
    }
    used += line.length + 1;
    lines.set(skill.group, [...(lines.get(skill.group) ?? []), line]);
  }
  // Past the room for lines: ids, as many as fit, then a count. Ids are lowercase letters, digits and hyphens.
  const idsOnly: string[] = [];
  let tail: string | undefined;
  if (pastLines.length) {
    const head = "Also here, past the space for their lines (ids only): ";
    const more = (n: number) => availableMoreSentence(n, idsOnly.length > 0);
    const reserve = more(pastLines.length).length + 8;
    let length = head.length;
    for (const id of pastLines) {
      const next = length + (idsOnly.length ? 2 : 0) + id.length;
      if (used + next + reserve + 1 > room) break;
      idsOnly.push(id);
      length = next;
    }
    const omitted = pastLines.length - idsOnly.length;
    tail = idsOnly.length
      ? `${head}${idsOnly.join(", ")}${omitted ? more(omitted) : "."}`
      : more(omitted);
  }
  const text: string[] = [open, ...intro];
  for (const group of AVAILABLE_SKILL_GROUPS) {
    const groupLines = lines.get(group);
    if (!groupLines?.length) continue;
    text.push(availableSkillTurnOnSentence(group), ...groupLines);
  }
  if (short.length) text.push(shortNotice);
  if (tail) text.push(tail);
  text.push(close);
  return { text: text.join("\n"), available: available.map(({ id, group }) => ({ id, group })), used, short, idsOnly, omitted: pastLines.length - idsOnly.length };
}

/**
 * `only` is the active persona's skill list (#125): just those installed
 * skills go in, and a listed skill that isn't installed is skipped and named
 * in `missing`. Absent `only` means every installed skill, as before.
 * `loadOnDemand` gives the catalog form (#342 item 5); pass it only for a turn
 * that is also offered skill_load.
 */
export function buildMindStoneSkillsPrompt(
  skillsDir: string,
  /** `lastProposalFeedback`: what happened to the skill proposal in the agent's last reply (#448), said after the instructions. */
  options: {
    budget?: number;
    only?: string[];
    loadOnDemand?: boolean;
    lastProposalFeedback?: string;
    /** The "Available to turn on" block (#462): on unless false (skillsListAvailable). */
    listAvailable?: boolean;
    /** This turn is offered skill_describe (#462): the block says to call it. */
    describeTool?: boolean;
    /** For each off-by-default skill, the personas and workflows whose lists bring it on (#462). */
    comesWith?: Readonly<Record<string, readonly string[]>>;
  } = {},
): MindStoneSkillsPromptResult {
  const budget = options.budget ?? SKILLS_PROMPT_BUDGET;
  const mode: MindStoneSkillsPromptMode = options.loadOnDemand === true ? "catalog" : "full";
  // Nothing here may fail an owner's turn: an unreadable skills directory
  // means no skills this turn, and a skill that doesn't load is left out.
  const turn = resolveTurnMindStoneSkills(skillsDir, options.only);
  const only = turn.only;
  const disabled = turn.disabled;
  const full: string[] = [];
  const listed: string[] = [];
  const inPrompt: string[] = [];
  const listedOnly: string[] = [];
  let used = 0;
  for (const summary of turn.skills) {
    const loaded = loadMindStoneSkillArtifact(skillsDir, summary.id, "installed");
    if (!loaded.ok) continue;
    const block = mode === "catalog"
      ? renderMindStoneSkillCatalogEntry(loaded.skill.artifact)
      : renderMindStoneSkillForPrompt(loaded.skill.artifact, loaded.skill.skillMarkdown ?? "");
    if (used + block.length <= budget) {
      full.push(block);
      inPrompt.push(summary.id);
      used += block.length;
    } else {
      listed.push(mode === "catalog" ? renderMindStoneSkillCatalogShortEntry(loaded.skill.artifact) : contained(`- ${summary.id}: ${summary.label}. ${summary.description ?? ""}`.trim()));
      listedOnly.push(summary.id);
    }
  }
  const lines = ["<mindstone-skills>"];
  if (full.length || listed.length) {
    if (mode === "catalog") {
      lines.push(
        only ? "The active persona's skills, one line each: its id, its name in brackets, what it is for and when to use it." : "Installed skills, one line each: its id, its name in brackets, what it is for and when to use it.",
        `A skill's instructions are not in this prompt. When the owner's request matches a skill's description, call ${SKILL_LOAD_TOOL_NAME} with that skill's id before you answer, then follow the instructions it returns. Don't load a skill the request only mentions in passing, and don't load one for small talk. Only the skills listed here apply on this turn: a skill loaded earlier in this conversation that isn't listed now no longer applies, so don't follow it.`,
        ...full,
      );
      if (listed.length) {
        lines.push(`These skills are past the prompt budget, so only the start of their description is shown. You can still load them with ${SKILL_LOAD_TOOL_NAME}.`, ...listed);
      }
    } else {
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
    }
  } else if (disabled.length) {
    // `only` can come from the persona or from a workflow step that narrowed it: the words fit both.
    lines.push(only ? "Every skill on this turn's skill list is disabled." : "Every installed skill is disabled.");
  } else {
    lines.push(only ? "The active persona has no installed skills." : turn.installed.length ? "No skill is on for this turn." : "No skills are installed yet.");
  }
  // Every skill the turn could have but doesn't (#462), with what it does and how it is turned on. Disabled
  // skills are in it too, with their lines; without the block (or with a disabled list that can't be read),
  // they are named by id only, as before.
  const listAvailable = options.listAvailable !== false;
  const availableBlock = listAvailable ? renderAvailableSkillsBlock(availableMindStoneSkills(skillsDir, turn), { describeTool: options.describeTool === true, comesWith: options.comesWith }) : undefined;
  if (availableBlock && !(turn.only && turn.only.length === 0)) lines.push(availableBlock.text);
  if (disabled.length && (!availableBlock || turn.disabledUnreadable)) {
    // Ids only: they are lowercase letters, digits and hyphens, never a skill's text.
    lines.push(
      `${only ? "This turn's skill list names these skills, but an admin has disabled them" : "An admin has disabled these installed skills"}, so their instructions aren't loaded and you must not act on them: ${disabled.join(", ")}. If the owner asks for one, say that the skill is disabled and that an admin can enable it again on the Skills page.`,
    );
  }
  lines.push(
    "When the owner asks you to create a skill, draft it and propose it for install by ending your reply with one fenced block, with the closing ``` on its own line, like this one:",
    "```mindstone-skill-proposal",
    PROPOSAL_SHAPES.skill.example,
    "```",
    // Each field's exact shape, lists included (#448: a well-formed block with a wrong field is refused).
    `The JSON is ${PROPOSAL_SHAPES.skill.shape.replace(/^One JSON object: /, "one object: ")}`,
    "Before the block, tell the owner in a sentence or two what the skill does. Don't say yourself that it is waiting for approval or where to approve it: where the owner reads your reply, that is added for them.",
    "The block itself is never shown to the owner: it is taken out of your reply and becomes the proposal. So don't mention the block, don't say it is below, and don't say you can't tell whether it arrived.",
    "Only propose a skill when the owner asks for one. It is held for the owner's approval and does nothing until then.",
    ...(options.lastProposalFeedback?.trim() ? [options.lastProposalFeedback.trim()] : []),
    "</mindstone-skills>",
  );
  const promptText = lines.join("\n");
  return {
    promptText,
    tokens: estimatePromptTokens(promptText),
    installed: turn.skills.length,
    mode,
    inPrompt,
    used,
    budget,
    listedOnly,
    ...(only ? { only } : {}),
    ...(turn.missing ? { missing: turn.missing } : {}),
    ...(disabled.length ? { disabled } : {}),
    ...(turn.disabledUnreadable ? { disabledUnreadable: true } : {}),
    ...(availableBlock ? { available: availableBlock.available, availableUsed: availableBlock.used, availableShort: availableBlock.short, availableIdsOnly: availableBlock.idsOnly, availableOmitted: availableBlock.omitted } : {}),
  };
}
