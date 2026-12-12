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
 * The repair ANSWER is untrusted too (#448 review). The fields the owner approves are bound in code: an answer
 * block holding a fence line or a proposal fence name is refused; the rebuilt reply must have exactly the blocks
 * the reply had, of the same kinds, in the same order, around the same text; a network domain, a calendar
 * operation and resource, and a memory path stay as the block wrote them (`decisiveFieldRefusal`); and a persona
 * repair keeps its id, name and boundaries and may only take ids away from its lists (`personaRepairRefusal`).
 * Text fields (a description, a voice, a memory's content, a missing reason) may be written or rewritten to fit
 * the shape, and so may a bound field the block left out: the owner reads them on the card. A bound field written
 * any way but plainly (approval.ts proposalFieldAsWritten) keeps the block from being sent. A block refused on purpose (approval.ts `refusedBlocks`: a persona
 * field it doesn't have, a network address or wildcard, another calendar operation, a name with hidden
 * characters, whether its JSON parses or not) is never sent, nor a persona whose listed ids aren't on this
 * install, nor one whose lists can't be read where the shape puts them: nothing safe can be done there but say so.
 *
 * This module is the pure part: which blocks can be repaired, what the call says, how its answer is read, and how
 * the reply is rebuilt with the repaired blocks. The gateway makes the call (`proposal_repair` usage, the turn's
 * abort signal, PROPOSAL_REPAIR_TIMEOUT_MS) and decides when a repair may run at all.
 */
import {
  extractActionProposals,
  PERSONA_COMPONENT_LIMITS,
  PROPOSAL_DECISIVE_FIELDS,
  proposalFieldAsWritten,
  SKILL_PROPOSAL_LIMITS,
  type ProposedAction,
  type RepairableProposalKind,
} from "./approval.js";
import { ANY_PROPOSAL_NAME, splitProposalBlocks } from "./proposal-blocks.js";
import { normalEgressHost } from "../security/egress-allow.js";
import { PERSONA_PROPOSAL_TEXT_LIMITS, type PersonaComponentCatalog } from "../persona/create.js";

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
    shape: `One JSON object: "id" (lowercase letters, digits and hyphens, up to 64 characters), "label" (one line), "description" (one line), "goal" (optional text), "whenToUse", "outputs" and "safetyNotes" (each a JSON array of up to ${SKILL_PROPOSAL_LIMITS.list} short strings, or [] when there is nothing), and "instructions" (optional markdown, up to ${SKILL_PROPOSAL_LIMITS.instructions.toLocaleString("en-US")} characters). Other fields are ignored.`,
    example: '{"id":"weekly-summary","label":"Weekly summary","description":"Summarizes the week\'s notes.","goal":"A short weekly recap.","whenToUse":["The owner asks for a weekly summary."],"outputs":["A bulleted summary."],"safetyNotes":[],"instructions":"List the week\'s main points in five bullets."}',
  },
  persona: {
    shape: `One JSON object: "id" (lowercase letters, digits and hyphens), "name", and "voice" or "workingStyle" (text); optional "description" (one line) and "boundaries" (a JSON array of up to ${PERSONA_PROPOSAL_TEXT_LIMITS.boundaries} one-line strings); optional "components", an object with "skills", "workflows" and "knowledgebases" (each a JSON array of up to ${PERSONA_COMPONENT_LIMITS.listed} ids, as plain strings) and "new", inside "components" (an object with "skills" (up to ${PERSONA_COMPONENT_LIMITS.newSkills} skill objects), "workflows" (up to ${PERSONA_COMPONENT_LIMITS.newWorkflows}) and "privateKnowledgebases" (up to ${PERSONA_COMPONENT_LIMITS.newKnowledgebases})). No other fields.`,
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

/**
 * Whether a turn's reply may be repaired at all (#448): an owner's turn, not a delegated child's, where the model
 * is a Pi provider (the `pi` or `pi-session` routing mode), not stopped, and not cut at the length limit (its
 * block may simply be unfinished). Pure, so each condition is checked on its own (smoke:proposal-repair). A turn
 * reaches this step stopped in the `pi` routing mode when a streamed turn's client leaves (the route returns what
 * the model wrote; smoke:proposal-repair stops one), and, by reading the code (not run), in `pi-session` when a
 * stop lands during an automatic compaction after the route (the compaction's cancel isn't an AbortError, so the
 * route goes on).
 */
export function proposalRepairMayRun(turn: { delegateChild: boolean; audience: string; routingMode: string; stopped: boolean; stopReason?: string }): boolean {
  return !turn.delegateChild
    && turn.audience === "owner"
    && (turn.routingMode === "pi" || turn.routingMode === "pi-session")
    && !turn.stopped
    && turn.stopReason !== "length";
}

/** What a turn may propose (as applyActionProposalDiscipline is told), for choosing the blocks worth repairing. */
export type ProposalRepairScope = {
  allowPersona?: boolean;
  allowSkill?: boolean;
  allowNetwork?: boolean;
  repeatedBlocksOnce?: boolean;
  componentCatalog?: () => PersonaComponentCatalog | undefined;
};

/**
 * The blocks in a reply refused for how they were written, one per kind, that this turn may propose: an
 * unreadable block, or one whose fields don't hold up. Not a block refused on purpose (not `repairable`), not a
 * persona whose listed ids aren't on this install (the only fixes add ids or drop the list, which widens it:
 * #416), not a persona with unreadable JSON that names components or boundaries (a repair of it couldn't be
 * checked against what it listed), not a block dropped for another reason (too many waiting, already allowed, a
 * second block of a kind, a skill the persona also brings), and not a block over PROPOSAL_REPAIR_MAX_BLOCK_CHARS.
 * A reply read fail safe has no blocks to repair.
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
  for (const { kind, index, body, repairable } of extracted.refusedBlocks ?? []) {
    const error = errorOf[kind];
    if (!error || !repairable || !allowed(kind)) continue;
    if (kind === "persona" && !personaRepairable(body)) continue;
    candidates.push({ kind, index, body, error });
  }
  return candidates.filter((candidate) => candidate.body.length <= PROPOSAL_REPAIR_MAX_BLOCK_CHARS);
}

const readable = (body: string): boolean => {
  try { JSON.parse(body); return true; } catch { return false; }
};
/** The keys `components` may have (approval.ts checkPersonaComponentsProposal). */
const COMPONENT_KEYS = ["skills", "workflows", "knowledgebases", "new"];
/**
 * Whether a refused persona may be sent for repair at all (#448 review): only when what it lists can be read where
 * the shape puts it, so the repair can be held to taking away. Not when its JSON can't be read and it names a
 * list, a boundary or a field it doesn't have (or holds a `\u` escape, which could hide one), and not when its
 * `components` isn't an object or uses a key the shape doesn't have (a list under `knowledge_bases` would
 * otherwise look like no list, and dropping it would give every knowledge base).
 */
function personaRepairable(body: string): boolean {
  // The id and name are kept by the repair, so each must be readable as written (#536 review: an unquoted `name`
  // read as missing let the repair choose one).
  if (["id", "name"].some((field) => proposalFieldAsWritten(body, field).state === "ambiguous")) return false;
  if (!readable(body)) return !/components|boundaries|"new"|skills|workflows|knowledge|tools|permissions|\\u/i.test(body);
  const components = objectOf(JSON.parse(body))?.components;
  if (components === undefined) return true;
  const record = objectOf(components);
  return Boolean(record) && Object.keys(record!).every((key) => COMPONENT_KEYS.includes(key));
}
const objectOf = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
/** JSON with every object's keys in order, so two objects that hold the same are the same text. */
const canonical = (value: unknown): string =>
  JSON.stringify(value, (_key, inner: unknown) => {
    const record = objectOf(inner);
    return record ? Object.fromEntries(Object.keys(record).sort().map((key) => [key, record[key]])) : inner;
  });
const PERSONA_LISTS = ["skills", "workflows", "knowledgebases"] as const;
/** Each list under `new`, and the list an entry written as an object there might have been meant for it. */
const PERSONA_NEW_LISTS = [["skills", "skills"], ["workflows", "workflows"], ["privateKnowledgebases", "knowledgebases"]] as const;
/** A list the block gave: anything but left out or empty (an empty list means every one, like no list). */
const listGiven = (list: unknown): boolean => list !== undefined && !(Array.isArray(list) && list.length === 0);
/** The ids a list as written names: its strings, and the `id` of an entry written as an object (J8's slip). */
function idsWritten(list: unknown): Set<string> {
  const entries = Array.isArray(list) ? list : [list];
  const ids = entries.map((entry) => (typeof entry === "string" ? entry : objectOf(entry)?.id)).filter((id): id is string => typeof id === "string");
  return new Set(ids.map((id) => id.trim()).filter(Boolean));
}

/**
 * Why a persona repair can't stand, or undefined when it may (#448 review; #416: "never widens, nothing is
 * added"). A repair may only take away, and only from lists:
 * - every list the block gave under `components` is still there, with at least one id (no list, or an empty one,
 *   means every skill, workflow or knowledge base), and a list the block didn't give isn't added;
 * - every id in a list is one the block named in that list (as a string, or as the id of an entry written as an
 *   object);
 * - every new component under `components.new` is one the block brought, word for word (under `new`, or as an
 *   object in the matching list);
 * - every boundary the block gave stays.
 * - the persona's id and name stay as the block wrote them, and no boundary is added.
 * When the block's JSON couldn't be read, the repair lists no components and no boundaries (such a block is a
 * candidate only when it names none), and its id and name are read from the raw text. A block whose `components`
 * isn't an object, or uses a key the shape doesn't have, is refused here too (it is never sent). A repair that
 * can't be read is left to the discipline, which refuses it.
 */
export function personaRepairRefusal(originalBody: string, repairedBody: string): string | undefined {
  let repaired: Record<string, unknown> | undefined;
  try { repaired = objectOf(JSON.parse(repairedBody)); } catch { return undefined; }
  if (!repaired) return undefined;
  let original: Record<string, unknown> | undefined;
  try { original = objectOf(JSON.parse(originalBody)); } catch { original = undefined; }
  for (const field of ["id", "name"]) {
    const given = proposalFieldAsWritten(originalBody, field);
    if (given.state === "ambiguous") return `the block's ${field} can't be read, so it can't be kept`;
    if (given.state === "found" && repaired[field] !== given.value) return `it changes the persona's ${field}`;
  }
  if (!original) {
    if (repaired.components !== undefined) return "it lists components the block didn't";
    return repaired.boundaries === undefined ? undefined : "it adds boundaries the block didn't have";
  }
  const before = objectOf(original.components);
  if (original.components !== undefined && !before) return "the block's components aren't an object, so what it listed can't be kept";
  if (before && Object.keys(before).some((key) => !COMPONENT_KEYS.includes(key))) return "the block lists components under a key the shape doesn't have";
  const after = objectOf(repaired.components);
  if (repaired.components !== undefined && !after) return undefined;
  for (const list of PERSONA_LISTS) {
    const given = before?.[list];
    const kept = after?.[list];
    if (!listGiven(given)) {
      if (listGiven(kept)) return `it adds a ${list} list the block didn't have`;
      continue;
    }
    if (!Array.isArray(kept) || kept.length === 0) return `it drops or empties the block's ${list} list (no list means every one)`;
    const named = idsWritten(given);
    if (kept.some((id) => typeof id === "string" && !named.has(id))) return `it adds an id to the ${list} list that the block didn't name`;
  }
  const keptNew = objectOf(after?.new);
  const givenNew = objectOf(before?.new);
  for (const [newList, list] of PERSONA_NEW_LISTS) {
    const items = keptNew?.[newList];
    if (!Array.isArray(items)) continue;
    const brought = new Set([
      ...(Array.isArray(givenNew?.[newList]) ? (givenNew[newList] as unknown[]) : []),
      ...(Array.isArray(before?.[list]) ? (before[list] as unknown[]).filter((entry) => objectOf(entry)) : []),
    ].map(canonical));
    if (items.some((item) => !brought.has(canonical(item)))) return `it brings a new ${list === "knowledgebases" ? "knowledge base" : list.slice(0, -1)} the block didn't`;
  }
  const boundaries = Array.isArray(original.boundaries) ? original.boundaries : [original.boundaries];
  const keptBoundaries = new Set((Array.isArray(repaired.boundaries) ? repaired.boundaries : []).filter((item): item is string => typeof item === "string").map((item) => item.trim()));
  if (boundaries.some((item) => typeof item === "string" && item.trim() && !keptBoundaries.has(item.trim()))) return "it drops one of the block's boundaries";
  const givenBoundaries = new Set(boundaries.filter((item): item is string => typeof item === "string").map((item) => item.trim()));
  if ([...keptBoundaries].some((item) => !givenBoundaries.has(item))) return "it adds a boundary the block didn't have";
  return undefined;
}

/**
 * Why a repair changes a field the owner approves, or undefined (#448 review): a network domain, a calendar
 * operation and resource, a memory path (approval.ts PROPOSAL_DECISIVE_FIELDS) stay as the block wrote them,
 * read from its raw text when its JSON can't be parsed. A field the block left out may be filled (a network
 * block without a domain is never sent). A repair that can't be read is left to the discipline.
 */
export function decisiveFieldRefusal(kind: RepairableProposalKind, originalBody: string, repairedBody: string): string | undefined {
  let repaired: Record<string, unknown> | undefined;
  try { repaired = objectOf(JSON.parse(repairedBody)); } catch { return undefined; }
  if (!repaired) return undefined;
  for (const { field } of PROPOSAL_DECISIVE_FIELDS[kind] ?? []) {
    const given = proposalFieldAsWritten(originalBody, field);
    if (given.state === "absent") continue;
    if (given.state === "ambiguous") return `the block's ${field} can't be read, so it can't be kept`;
    const value = repaired[field];
    const same = typeof value === "string" && (kind === "network" ? normalEgressHost(value) === normalEgressHost(given.value) : value.trim() === given.value.trim());
    if (!same) return `it changes the block's ${field}`;
  }
  return undefined;
}

const REPAIR_SYSTEM = [
  "You correct proposal blocks that a program refused. For each block below you get its kind, why it was refused, the shape it must have, and the block as it was written.",
  "Reply with only the corrected blocks, nothing else: for each one, a line that is exactly ```mindstone-<kind>-proposal, then the corrected JSON on one line, then a line of three backticks.",
  "Keep everything the block meant that the shape allows: fix only what the error names. Don't add fields the shape doesn't list.",
  "In a persona, never add an id, a list, a new component or a boundary the block didn't have, and never drop a list or a boundary: you may only remove ids from a list that is too long, or write an id given as an object as its plain id string.",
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

/** A line that opens or closes a fence, at any indent: a repaired body never holds one. */
const FENCE_LINE = /^[ \t]*(?:`{3,}|~{3,})/m;

/** What a repair answer gave: each candidate kind's repaired body, and the kinds whose answer block was refused, and why. */
export type ProposalRepairRead = { repaired: Map<RepairableProposalKind, string>; refused: Array<{ kind: RepairableProposalKind; reason: string }> };

/**
 * The repair answer's first block of each candidate kind. Any other kind, and any text, is ignored. A body that
 * holds a fence line or a proposal fence name is refused (#448 review: a nested or longer fence in the answer put
 * blocks of another kind into the rebuilt reply), and so is a persona repair that would add or widen anything
 * (`personaRepairRefusal`).
 */
export function readProposalRepair(answer: string, candidates: readonly ProposalRepairCandidate[]): ProposalRepairRead {
  const byKind = new Map(candidates.map((candidate) => [candidate.kind, candidate] as const));
  const read: ProposalRepairRead = { repaired: new Map(), refused: [] };
  const seen = new Set<RepairableProposalKind>();
  for (const block of splitProposalBlocks(answer).blocks) {
    const kind = block.kind as RepairableProposalKind;
    const candidate = byKind.get(kind);
    const body = block.body.trim();
    if (!candidate || seen.has(kind) || !body) continue;
    seen.add(kind);
    const reason = FENCE_LINE.test(body)
      ? "its block holds a fence line"
      : ANY_PROPOSAL_NAME.test(body)
        ? "its block names a proposal fence"
        : kind === "persona"
          ? personaRepairRefusal(candidate.body, body)
          : decisiveFieldRefusal(kind, candidate.body, body);
    if (reason) read.refused.push({ kind, reason });
    else read.repaired.set(kind, body);
  }
  return read;
}

/**
 * The reply with each repaired block in place of the block it corrects: the reply's text with its blocks cut out
 * (as the stored reply reads it), then every block again as a plain fence, a repaired kind's refused block (and
 * any word-for-word copy of it, from a retried model call) carrying the repaired JSON. Read again, it must have
 * exactly the reply's blocks, of the same kinds, in the same order, each repaired one holding the repaired JSON
 * and every other its own, and the same text: otherwise `refusal`. Undefined when nothing is replaced, or the
 * reply can't be rebuilt that way (read fail safe, or cut at the block limit). Either way the original reply stands.
 */
export function replyWithRepairedBlocks(
  replyText: string,
  candidates: readonly ProposalRepairCandidate[],
  repaired: ReadonlyMap<RepairableProposalKind, string>,
): { reply: string } | { refusal: string } | undefined {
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
  const bodies = split.blocks.map((block, index) => (replace.get(index) ?? block.body).trim());
  const fences = split.blocks.map((block, index) => `\`\`\`mindstone-${block.kind}-proposal\n${bodies[index]}\n\`\`\``);
  const reply = [split.text.trimEnd(), ...fences].filter(Boolean).join("\n\n");
  const again = splitProposalBlocks(reply);
  const same = !again.unread && !again.cut
    && again.blocks.length === split.blocks.length
    && again.blocks.every((block, index) => block.kind === split.blocks[index]!.kind && block.body.trim() === bodies[index])
    // The text around the blocks, byte for byte (the rebuild ends it where its blocks start, so only its end's
    // whitespace may differ). A second line: no known input reaches it past the fence-line refusal, the block
    // count and the body comparison (a 30k fuzz in review), so no check can show it deciding.
    && again.text.trimEnd() === split.text.trimEnd();
  return same ? { reply } : { refusal: "the rebuilt reply doesn't have exactly the reply's blocks and text" };
}

/** The proposal kind a recorded action is the card for, if a repair could have made it (a persona's own new skills aren't). */
function repairableKindOf(action: ProposedAction): RepairableProposalKind | undefined {
  switch (action.kind) {
    case "persona_create": return "persona";
    case "skill_install": return action.parentApprovalId ? undefined : "skill";
    case "memory_write": return "memory";
    case "connector_mutation": return "calendar";
    case "sandbox_egress": return "network";
    default: return undefined;
  }
}

/**
 * The repaired kinds that made no new record (#448 review: `repaired` only when a card was actually made): a kind
 * counts when the discipline recorded more of it than the original reply held valid blocks of (a reply can hold
 * a valid calendar block beside a refused one).
 */
export function proposalRepairUnrecorded(kinds: readonly RepairableProposalKind[], originalReply: string, recorded: readonly ProposedAction[], repeatedBlocksOnce = false): RepairableProposalKind[] {
  const before = extractActionProposals(originalReply, { repeatedBlocksOnce });
  const valid: Record<RepairableProposalKind, number> = {
    persona: before.persona ? 1 : 0,
    skill: before.skill ? 1 : 0,
    memory: before.memory ? 1 : 0,
    calendar: before.mutations.length,
    network: before.egress ? 1 : 0,
  };
  const made = new Map<RepairableProposalKind, number>();
  for (const action of recorded) {
    const kind = repairableKindOf(action);
    if (kind) made.set(kind, (made.get(kind) ?? 0) + 1);
  }
  return kinds.filter((kind) => (made.get(kind) ?? 0) <= valid[kind]);
}
