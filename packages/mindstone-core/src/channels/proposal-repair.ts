/**
 * Same-turn repair of an invalid proposal block (#448). When a reply's proposal block is refused for what it
 * holds (its JSON can't be read, or a field doesn't hold up), the gateway asks the model once, in an isolated
 * brief call, to correct that block, before the turn's reply is stored. The repaired block then goes through
 * `applyActionProposalDiscipline` like any block, so nothing new is trusted: a valid repair gives the usual card,
 * an invalid one today's note.
 *
 * The repair call carries ONLY the raw block, the exact validation error, the field's expected shape, and for a
 * persona the install's id catalog. No conversation history, no tool results, no secrets, nothing else from the
 * turn. It is never streamed and never written to the agent's session.
 *
 * This module is the pure part: which blocks can be repaired, what the call says, how its answer is read, and how
 * the reply is rebuilt with the repaired blocks. The gateway makes the call (`proposal_repair` usage, the turn's
 * abort signal, PROPOSAL_REPAIR_TIMEOUT_MS) and decides when a repair may run at all.
 */
import {
  extractActionProposals,
  narrowPersonaComponents,
  PERSONA_COMPONENT_LIMITS,
  SKILL_PROPOSAL_LIMITS,
  type RepairableProposalKind,
} from "./approval.js";
import { splitProposalBlocks } from "./proposal-blocks.js";
import type { PersonaComponentCatalog } from "../persona/create.js";

/** How long the person waits for a repair at the end of the turn, at most (#448 ruling): then today's note. */
export const PROPOSAL_REPAIR_TIMEOUT_MS = 30_000;
/** The most a repair call may write (a persona with its components is the largest block). */
export const PROPOSAL_REPAIR_MAX_TOKENS = 6_000;
/**
 * A refused block longer than this isn't sent for repair: the call stays small and quick, and a block that large
 * (a persona bringing long knowledge-base sources) is the owner's to resend.
 */
export const PROPOSAL_REPAIR_MAX_BLOCK_CHARS = 24_000;

/** A block that can be sent for repair: its kind, where it is in the reply's blocks, its raw body, and why it was refused. */
export type ProposalRepairCandidate = { kind: RepairableProposalKind; index: number; body: string; error: string };

/**
 * Each kind's exact shape, with one valid example: told to the model in the repair call, and in its instructions
 * ("better first attempts"). The limits are the code's own.
 */
export const PROPOSAL_SHAPES: Record<RepairableProposalKind, { shape: string; example: string }> = {
  skill: {
    shape: `One JSON object: "id" (lowercase letters, digits and hyphens, up to 64 characters), "label" (one line), "description" (one line), "goal" (optional text), "whenToUse", "outputs" and "safetyNotes" (each a JSON array of up to ${SKILL_PROPOSAL_LIMITS.list} short strings, or [] when there is nothing), and "instructions" (optional markdown, up to ${SKILL_PROPOSAL_LIMITS.instructions.toLocaleString("en-US")} characters). No other fields.`,
    example: '{"id":"weekly-summary","label":"Weekly summary","description":"Summarizes the week\'s notes.","goal":"A short weekly recap.","whenToUse":["The owner asks for a weekly summary."],"outputs":["A bulleted summary."],"safetyNotes":[],"instructions":"List the week\'s main points in five bullets."}',
  },
  persona: {
    shape: `One JSON object: "id" (lowercase letters, digits and hyphens), "name", and "voice" or "workingStyle" (text); optional "description" (one line) and "boundaries" (a JSON array of up to 12 one-line strings); optional "components": {"skills", "workflows", "knowledgebases"} (each a JSON array of up to ${PERSONA_COMPONENT_LIMITS.listed} ids that exist on this install, or left out: no list means every skill or knowledge base), and "new": {"skills" (up to ${PERSONA_COMPONENT_LIMITS.newSkills} skill objects), "workflows" (up to ${PERSONA_COMPONENT_LIMITS.newWorkflows}), "privateKnowledgebases" (up to ${PERSONA_COMPONENT_LIMITS.newKnowledgebases})}. No other fields.`,
    example: '{"id":"wren","name":"Wren","description":"A plain-spoken assistant.","voice":"Short, plain sentences.","workingStyle":"Asks before acting.","boundaries":["Never sends email without asking."],"components":{"skills":["qa"]}}',
  },
  memory: {
    shape: 'One JSON object: "path" (a short file name, ending .md, with no folders or special characters) and "content" (the markdown to keep). No other fields.',
    example: '{"path":"coffee.md","content":"The owner takes coffee black."}',
  },
  calendar: {
    shape: 'One JSON object: "operation" ("create" or "update"), "resource" ("event"), and "data" (an object: for create, "summary", "start" and "end" with "dateTime"; for update, "eventId" and the fields to change).',
    example: '{"operation":"create","resource":"event","data":{"summary":"Team sync","start":{"dateTime":"2026-01-15T14:00:00-06:00"},"end":{"dateTime":"2026-01-15T14:30:00-06:00"}}}',
  },
  network: {
    shape: 'One JSON object: "domain" (one exact domain name, not an address or a wildcard) and "reason" (one line).',
    example: '{"domain":"pypi.org","reason":"install the packages for the report"}',
  },
};

/** What a turn may propose (as applyActionProposalDiscipline is told), for choosing the blocks worth repairing. */
export type ProposalRepairScope = {
  allowPersona?: boolean;
  allowSkill?: boolean;
  allowNetwork?: boolean;
  repeatedBlocksOnce?: boolean;
  componentCatalog?: () => PersonaComponentCatalog | undefined;
};

/**
 * The blocks in a reply refused for what they hold, one per kind, that this turn may propose: an unreadable or
 * invalid block, or a persona whose listed ids don't hold up on this install. Not a block dropped for another
 * reason (too many waiting, already allowed, a second block of a kind, a skill the persona also brings), and
 * not a block over PROPOSAL_REPAIR_MAX_BLOCK_CHARS. A reply read fail safe has no blocks to repair.
 */
export function proposalRepairCandidates(replyText: string, scope: ProposalRepairScope): ProposalRepairCandidate[] {
  const extracted = extractActionProposals(replyText, { repeatedBlocksOnce: scope.repeatedBlocksOnce === true });
  const allowed = (kind: RepairableProposalKind) =>
    kind === "persona" ? scope.allowPersona === true : kind === "skill" ? scope.allowSkill === true : kind === "network" ? scope.allowNetwork === true : true;
  const errorOf: Record<RepairableProposalKind, string | undefined> = {
    persona: extracted.personaProposalError,
    skill: extracted.skillProposalError,
    network: extracted.egressProposalError,
    memory: extracted.memoryProposalError,
    calendar: extracted.calendarProposalError,
  };
  const candidates: ProposalRepairCandidate[] = [];
  for (const block of extracted.refusedBlocks ?? []) {
    const error = errorOf[block.kind];
    if (error && allowed(block.kind)) candidates.push({ ...block, error });
  }
  // A persona that parsed but lists ids this install doesn't have, so that a list would end up empty.
  if (scope.allowPersona && extracted.persona && extracted.personaComponents && extracted.personaBlock) {
    const catalog = scope.componentCatalog?.();
    const narrowed = catalog ? narrowPersonaComponents(extracted.personaComponents, catalog) : undefined;
    if (narrowed && !narrowed.ok) candidates.push({ kind: "persona", ...extracted.personaBlock, error: narrowed.error });
  }
  return candidates.filter((candidate) => candidate.body.length <= PROPOSAL_REPAIR_MAX_BLOCK_CHARS);
}

const REPAIR_SYSTEM = [
  "You correct proposal blocks that a program refused. For each block below you get its kind, why it was refused, the shape it must have, and the block as it was written.",
  "Reply with only the corrected blocks, nothing else: for each one, a line that is exactly ```mindstone-<kind>-proposal, then the corrected JSON on one line, then a line of three backticks.",
  "Keep everything the block meant that the shape allows: fix only what the error names. Don't add fields the shape doesn't list. Use only ids the block's notes say exist.",
].join("\n");

/** The repair call's text: only the refused blocks, their errors and shapes, and a persona's id catalog. */
export function proposalRepairRequest(candidates: readonly ProposalRepairCandidate[], catalog?: PersonaComponentCatalog): { system: string; user: string } {
  const parts = candidates.map((candidate) => {
    const shape = PROPOSAL_SHAPES[candidate.kind];
    const ids = candidate.kind === "persona" && catalog
      ? `\nIds that exist on this install: installed skills: ${catalog.skills.join(", ") || "none"}; workflows: ${catalog.workflows.join(", ") || "none"}; shared knowledge bases: ${catalog.knowledgebases.join(", ") || "none"}.`
      : "";
    return [
      `Kind: ${candidate.kind}`,
      `Refused because: ${candidate.error}.`,
      `Shape: ${shape.shape}`,
      `A valid example: ${shape.example}${ids}`,
      "The block as written:",
      "<<<",
      candidate.body,
      ">>>",
    ].join("\n");
  });
  return { system: REPAIR_SYSTEM, user: parts.join("\n\n") };
}

/** The repair answer's first block of each candidate kind (any other kind, or text, is ignored). */
export function readProposalRepair(answer: string, candidates: readonly ProposalRepairCandidate[]): Map<RepairableProposalKind, string> {
  const wanted = new Set(candidates.map((candidate) => candidate.kind));
  const repaired = new Map<RepairableProposalKind, string>();
  for (const block of splitProposalBlocks(answer).blocks) {
    const kind = block.kind as RepairableProposalKind;
    if (wanted.has(kind) && !repaired.has(kind) && block.body.trim()) repaired.set(kind, block.body.trim());
  }
  return repaired;
}

/**
 * The reply with each repaired block in place of the block it corrects: the reply's text with its blocks cut out
 * (as the stored reply reads it), then every block again as a plain fence, a repaired kind's refused block (and
 * any word-for-word copy of it, from a retried model call) carrying the repaired JSON. Undefined when the reply
 * can't be rebuilt that way (read fail safe, or cut at the block limit): the original reply then stands.
 */
export function replyWithRepairedBlocks(
  replyText: string,
  candidates: readonly ProposalRepairCandidate[],
  repaired: ReadonlyMap<RepairableProposalKind, string>,
): string | undefined {
  const split = splitProposalBlocks(replyText);
  if (split.unread || split.cut) return undefined;
  const replace = new Map<number, string>();
  for (const candidate of candidates) {
    const body = repaired.get(candidate.kind);
    if (body === undefined) continue;
    split.blocks.forEach((block, index) => {
      if (index === candidate.index || (block.kind === candidate.kind && block.body.trim() === candidate.body.trim())) replace.set(index, body);
    });
  }
  if (replace.size === 0) return undefined;
  const fences = split.blocks.map((block, index) => `\`\`\`mindstone-${block.kind}-proposal\n${(replace.get(index) ?? block.body).trim()}\n\`\`\``);
  return [split.text.trimEnd(), ...fences].filter(Boolean).join("\n\n");
}
