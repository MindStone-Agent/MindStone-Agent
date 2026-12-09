import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomUUID } from "node:crypto";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { appendTranscriptEntry, type TranscriptEntry, type TranscriptSource } from "../transcript/index.js";
import type { ConnectorOutboundMessage } from "./connector.js";
import { withFileLock } from "./file-lock.js";
import {
  extraNetworkBlocksNote,
  extraPersonaBlocksNote,
  extraSkillBlocksNote,
  NETWORK_DROPPED_NOTE_START,
  NETWORK_REFUSED_NOTE_START,
  PERSONA_CAPPED_NOTE,
  PERSONA_DROPPED_NOTE_START,
  PERSONA_REFUSED_NOTE_START,
  SKILL_CLASH_EXTRA_NOTE,
  SKILL_CLASH_NOTE,
  SKILL_REFUSED_NOTE_START,
  stripGatewayNotes,
} from "./gateway-notes.js";
import { parsePersonaProposal, PERSONA_TEXT_INVISIBLE, STACKED_MARKS, type PersonaComponentCatalog, type PersonaProposalPayload } from "../persona/create.js";
import { validateWorkflowDefinition, WORKFLOW_ID, type WorkflowDefinitionInput } from "../workflow/validate.js";
import { builtinMindStoneSkills } from "../skills/artifacts.js";
import { egressCardSentence, egressProposalRefusal, normalEgressHost } from "../security/egress-allow.js";

/**
 * Durable proposed-action store (issue #21, designed to be absorbed by the
 * #24 Approval Center). Actions with consequences — sending an email, writing
 * a memory file — are PROPOSED here instead of executed; a human decision
 * (approve/reject) is required to act. Records are never deleted by
 * decisions: approved/rejected entries retain their full payload + decision
 * metadata, which together with the `approval_proposed`/`approval_decided`
 * transcript events is the audit trail the ticket requires.
 *
 * #21 ships two action kinds; #24 extends the taxonomy (tasks, calendar,
 * skills, personas, workflows, config) and adds a UI + defer on top of this
 * same store.
 */
export type ProposedActionKind =
  | "connector_send"
  | "memory_write"
  | "connector_mutation"
  | "persona_create"
  | "skill_install"
  | "workflow_create"
  | "persona_kb_create"
  | "sandbox_egress";

export type ProposedActionStatus = "pending" | "approved" | "rejected";

export type MemoryWritePayload = {
  /** Relative path inside the memory directory (sanitized on apply). */
  path: string;
  content: string;
};

/**
 * A proposed mutation against an external service (issue #22): create/update
 * a calendar event, task, etc. Mutations are ALWAYS approval-gated — there is
 * no auto path for connector_mutation at all. On approve the payload is
 * enqueued onto the target connector's delivery queue as a typed outbound
 * message; the connector's sendOutbound applies it (retry/dead-letter apply).
 */
export type ConnectorMutationPayload = {
  /** Target connector (e.g. "calendar"). */
  connectorId: string;
  operation: "create" | "update";
  /** Resource type in the target service's vocabulary (e.g. "event", "task"). */
  resource: string;
  /** Provider-shaped resource data (validated by the connector on apply). */
  data: Record<string, unknown>;
};

/**
 * A skill the agent proposes to install (#104). It is held in the proposal
 * only: nothing is written under the skills directory until the owner
 * approves it, so model output never creates files on its own.
 */
export type SkillInstallPayload = {
  id: string;
  label: string;
  description: string;
  goal?: string;
  whenToUse: string[];
  outputs: string[];
  safetyNotes: string[];
  /** The SKILL.md body; generated from the fields when the proposal has none. */
  instructions?: string;
};

/**
 * A persona's components as the agent proposes them (#125). Existing ones are
 * listed by id and checked when the persona is approved; new ones each become
 * their own approval card, linked to the persona's.
 */
export type PersonaProposalComponents = {
  skills: string[];
  workflows: string[];
  knowledgebases: string[];
};

/** A workflow the agent proposes with a persona (#125). It can't route to, or gate on, a persona. */
export type WorkflowCreatePayload = {
  id: string;
  personaId: string;
  definition: WorkflowDefinitionInput;
};

/** A private knowledge base the agent proposes for its persona (#125): markdown text sources only. */
export type PersonaKnowledgebasePayload = {
  personaId: string;
  id: string;
  name?: string;
  sources: Array<{ name: string; text: string }>;
};

/**
 * A domain the agent asks its sandbox to reach (#220): one exact name, never a wildcard or an
 * address. Approving it adds the name to `sandbox.egress.allow`, which the egress proxy reads.
 */
export type SandboxEgressPayload = {
  domain: string;
  /** Why the agent needs it, in a line, shown on the card. */
  reason: string;
};

/** A network proposal's reason, at most this long; and pending network proposals per agent at once (#220). */
export const SANDBOX_EGRESS_PROPOSAL_LIMITS = { reason: 300, pending: 5 } as const;

/**
 * How much one persona proposal may bring (#125). `listed` bounds the size of
 * the stored card, not what the persona may use: listing existing ids only
 * narrows it (listing none means all), so it matches the ids an owner turn is
 * shown (40, `personaProposalInstructions`) (#416). A longer list is refused,
 * never cut.
 */
export const PERSONA_COMPONENT_LIMITS = {
  listed: 40,
  newSkills: 3,
  newWorkflows: 3,
  newKnowledgebases: 2,
  sourcesPerKnowledgebase: 5,
  sourceText: 20_000,
} as const;

/** Pending component cards kept at once, per kind (#125). */
export const MAX_PENDING_COMPONENTS = 6;

/** Size limits for a proposed skill, so a reply can't park megabytes in the approvals store. */
export const SKILL_PROPOSAL_LIMITS = { text: 2_000, list: 12, instructions: 16_000 } as const;

export type ProposedAction = {
  id: string;
  kind: ProposedActionKind;
  /** Connector that produced the proposal (e.g. "email"). */
  connectorId: string;
  sessionKey?: string;
  agentId?: string;
  createdAt?: string;
  /** Human-readable one-liner for list surfaces. */
  summary: string;
  /** connector_send: the ConnectorOutboundMessage to enqueue on approval. */
  send?: ConnectorOutboundMessage;
  /** memory_write: the memory file proposal to apply on approval. */
  memory?: MemoryWritePayload;
  /** connector_mutation: the external-service mutation to apply on approval. */
  mutation?: ConnectorMutationPayload;
  /** persona_create: the persona the agent proposed for itself (#105). */
  persona?: PersonaProposalPayload;
  /** sandbox_egress: the domain the sandbox may reach once approved (#220). */
  egress?: SandboxEgressPayload;
  /** skill_install: the skill to draft and install on approval (#104). */
  skill?: SkillInstallPayload;
  /** persona_create: the existing components the persona lists (#125). */
  components?: PersonaProposalComponents;
  /** persona_create: ids the proposal listed that this install doesn't have, left out before it was recorded (#416). */
  componentsDropped?: PersonaComponentDropped[];
  /** workflow_create: the workflow to write on approval (#125). */
  workflow?: WorkflowCreatePayload;
  /** persona_kb_create: the private knowledge base to write and ingest on approval (#125). */
  knowledgebase?: PersonaKnowledgebasePayload;
  /**
   * A component card's persona card (#125): it can be approved only after
   * that one is, and is rejected with it.
   */
  parentApprovalId?: string;
  status: ProposedActionStatus;
  decidedAt?: string;
  decidedBy?: string;
  decisionNote?: string;
  /**
   * For an approved send or mutation: "queuing" from the decision until its
   * queue entry is written, then "queued". An approve interrupted in between
   * leaves "queuing", and only such an action can be queued by approving it
   * again (#77 review). Approvals from before this field existed have none
   * and are never re-queued.
   */
  queueState?: "queuing" | "queued";
  /** The process (pid on host) that set "queuing", so a repair never runs while that approve is still going (#77 round 3). */
  queuingBy?: { pid: number; host: string };
};

type ApprovalFile = {
  actions: ProposedAction[];
};

export type ApprovalStoreStatus = {
  pending: number;
  approved: number;
  rejected: number;
};

export function approvalsPath(paths?: MindStoneRuntimePaths): string {
  const resolved = paths ?? runtimePathsFromEnv();
  return join(resolved.dataDir, "approvals", "actions.json");
}

export class ApprovalStore {
  readonly #path: string;

  constructor(options: { paths?: MindStoneRuntimePaths; path?: string } = {}) {
    this.#path = options.path ?? approvalsPath(options.paths);
  }

  get path(): string {
    return this.#path;
  }

  #read(): ApprovalFile {
    if (!existsSync(this.#path)) return { actions: [] };
    try {
      const parsed = JSON.parse(readFileSync(this.#path, "utf-8"));
      if (parsed && typeof parsed === "object" && Array.isArray((parsed as ApprovalFile).actions)) return parsed as ApprovalFile;
    } catch {
      // fall through — a corrupt approvals file is replaced, not fatal
    }
    return { actions: [] };
  }

  #write(file: ApprovalFile): void {
    mkdirSync(dirname(this.#path), { recursive: true });
    const temp = `${this.#path}.tmp-${randomUUID().slice(0, 8)}`;
    writeFileSync(temp, `${JSON.stringify(file, null, 2)}\n`);
    renameSync(temp, this.#path);
  }

  /**
   * Read, change and write the approvals file under an exclusive lock file, so
   * a write from another process (the gateway proposes, the CLI and the
   * gateway decide) is never overwritten by a stale copy (#76). `change`
   * returns its result and whether the file is to be written.
   */
  #mutate<T>(change: (file: ApprovalFile) => { result: T; write: boolean }): T {
    return withFileLock(`${this.#path}.lock`, `approvals file ${this.#path}`, () => {
      const file = this.#read();
      const { result, write } = change(file);
      if (write) this.#write(file);
      return result;
    });
  }

  propose(action: Omit<ProposedAction, "id" | "status">): ProposedAction {
    return this.#mutate((file) => {
      const record: ProposedAction = { ...action, id: randomUUID(), status: "pending" };
      file.actions.push(record);
      return { result: record, write: true };
    });
  }

  list(): ProposedAction[] {
    return this.#read().actions;
  }

  pending(): ProposedAction[] {
    return this.#read().actions.filter((action) => action.status === "pending");
  }

  get(id: string): ProposedAction | undefined {
    // Full ids match exactly; short prefixes (>= 8 chars) match uniquely.
    const actions = this.#read().actions;
    const exact = actions.find((action) => action.id === id);
    if (exact) return exact;
    if (id.length < 8) return undefined;
    const matches = actions.filter((action) => action.id.startsWith(id));
    return matches.length === 1 ? matches[0] : undefined;
  }

  /**
   * Record a decision on a pending action. Decisions are immutable — deciding
   * a non-pending action throws rather than silently rewriting history.
   */
  decide(
    id: string,
    decision: {
      status: "approved" | "rejected";
      decidedBy?: string;
      note?: string;
      now?: string;
      queueState?: "queuing";
      queuingBy?: { pid: number; host: string };
    },
  ): ProposedAction {
    return this.#mutate((file) => {
    const target = file.actions.find((action) => action.id === id) ?? (id.length >= 8 ? singlePrefixMatch(file.actions, id) : undefined);
    if (!target) throw new Error(`no proposed action matches id "${id}"`);
    if (target.status !== "pending") throw new Error(`action ${target.id} is already ${target.status}; decisions are immutable`);
    target.status = decision.status;
    target.decidedAt = decision.now;
    target.decidedBy = decision.decidedBy;
    target.decisionNote = decision.note;
    if (decision.status === "approved" && decision.queueState) {
      target.queueState = decision.queueState;
      if (decision.queuingBy) target.queuingBy = decision.queuingBy;
    }
    return { result: target, write: true };
    });
  }

  /** Record that this approval's queue entry is written. Only this exact decision is marked. */
  markQueued(id: string, decidedAt: string | undefined): boolean {
    return this.#mutate((file) => {
      const target = file.actions.find((action) => action.id === id);
      if (!target || target.status !== "approved" || target.decidedAt !== decidedAt) return { result: false, write: false };
      target.queueState = "queued";
      delete target.queuingBy;
      return { result: true, write: true };
    });
  }

  /**
   * Put an approval back to pending when the step after it failed (the
   * delivery queue was locked), so the owner can approve it again (#63).
   * Only this exact decision is undone: a later one is left alone.
   */
  undoApproval(id: string, decidedAt: string | undefined): boolean {
    return this.#mutate((file) => {
    const target = file.actions.find((action) => action.id === id);
    if (!target || target.status !== "approved" || target.decidedAt !== decidedAt) return { result: false, write: false };
    target.status = "pending";
    delete target.decidedAt;
    delete target.decidedBy;
    delete target.decisionNote;
    delete target.queueState;
    delete target.queuingBy;
    return { result: true, write: true };
    });
  }

  status(): ApprovalStoreStatus {
    const actions = this.#read().actions;
    return {
      pending: actions.filter((action) => action.status === "pending").length,
      approved: actions.filter((action) => action.status === "approved").length,
      rejected: actions.filter((action) => action.status === "rejected").length,
    };
  }
}

function singlePrefixMatch(actions: ProposedAction[], prefix: string): ProposedAction | undefined {
  const matches = actions.filter((action) => action.id.startsWith(prefix));
  return matches.length === 1 ? matches[0] : undefined;
}

// ---------------------------------------------------------------------------
// Send-policy resolution (issue #21): connectors whose outbound has real-world
// consequences declare approval_required as their default; config may override
// per channel, but the override is an explicit policy act surfaced by doctor.
// ---------------------------------------------------------------------------

export type ConnectorSendPolicy = "auto" | "approval_required";

export function resolveConnectorSendPolicy(params: {
  /** The connector's declared default (undefined = auto, the chat-connector norm). */
  connectorDefault?: ConnectorSendPolicy;
  channelConfig: Record<string, unknown> | undefined;
}): ConnectorSendPolicy {
  const configured = params.channelConfig?.sendPolicy;
  if (configured === "auto" || configured === "approval_required") return configured;
  return params.connectorDefault ?? "auto";
}

// ---------------------------------------------------------------------------
// Action-proposal block extraction (issues #21/#22): a model reply may carry
// fenced blocks proposing consequential actions — a durable memory write
// (mindstone-memory-proposal) or an external-service mutation such as a
// calendar event (mindstone-calendar-proposal). Blocks are extracted (and
// stripped from the visible reply) into pending ProposedActions — model
// output derives from untrusted input (email bodies, chat), which is exactly
// why every proposal terminates in the human approval gate and is never
// applied directly.
// ---------------------------------------------------------------------------

const SKILL_PROPOSAL_ID = /^[a-z0-9][a-z0-9-]{0,63}$/;

function boundedText(value: unknown, max: number): string | undefined {
  return typeof value === "string" && value.trim() && value.length <= max ? value.trim() : undefined;
}

function boundedList(value: unknown): string[] | undefined {
  if (value === undefined) return [];
  if (!Array.isArray(value) || value.length > SKILL_PROPOSAL_LIMITS.list) return undefined;
  const items = value.map((item) => boundedText(item, SKILL_PROPOSAL_LIMITS.text));
  return items.every((item): item is string => item !== undefined) ? items : undefined;
}

/**
 * Characters no proposal text needs and a terminal or reader could be fooled
 * by: C0 controls but line breaks and tabs, DEL and C1 (escape sequences),
 * bidi embeddings, overrides and isolates, line and paragraph separators,
 * and tag characters (#125 review).
 */
export const PROPOSAL_UNSAFE_TEXT = /[\u0000-\u0008\u000b-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069\u2028\u2029\u{E0000}-\u{E007F}]/u;
/** A name (a memory path, a mutation resource) is one line too: a line break would draw a line of its own (#125 review). */
// The characters that act on a terminal or reorder or hide text. Zero-width
// joiners (U+200C, U+200D) and the Mongolian vowel separator stay allowed:
// Persian, Indic, Mongolian and emoji spell with them. Other invisible
// characters (variation selectors, fillers) are allowed too and shown as
// \u{..} by the CLI; a lookalike of an existing name is a new file, never a
// replacement.
const PROPOSAL_UNSAFE_NAME = /[\u0000-\u001f\u007f-\u009f\u00ad\u061c\u200b\u200e\u200f\u202a-\u202e\u2060-\u2069\u2028\u2029\u2800\ufeff\u{E0000}-\u{E007F}]/u;

/** Text for a summary line, with anything unsafe shown as \u{..}: summaries reach logs and the TUI as they are. */
export function summaryText(text: string): string {
  return text.replace(new RegExp(PROPOSAL_UNSAFE_NAME.source, "gu"), (char) => `\\u{${char.codePointAt(0)!.toString(16)}}`);
}

/**
 * What a proposed skill's fields refuse (#146 review): the component
 * proposals' set (any control, format, private-use or unassigned character
 * but line breaks and tabs, every default-ignorable, the separators, the
 * braille blank and the Hangul fillers), less the four characters real
 * writing needs, which component ids never do: the zero-width non-joiner and
 * joiner (Persian, Indic, emoji sequences), variation selectors (emoji
 * presentation) and the Mongolian vowel separator.
 */
const SKILL_PROPOSAL_UNSAFE = /(?![\u200c\u200d\u180e\ufe00-\ufe0f\u{E0100}-\u{E01EF}])(?:[^\P{C}\n\t]|\p{Default_Ignorable_Code_Point}|[\u2028\u2029\u2800\u3164\uFFA0\u115F\u1160])/u;
/**
 * Those four, only where real writing puts them (#146 delta review), since
 * each draws nothing and could carry hidden text:
 * - FE0E/FE0F right after an emoji; after a digit, # or *, only FE0F as the
 *   start of a keycap;
 * - FE00 after Han, Myanmar or a non-ASCII math symbol; FE01-FE0D and the
 *   ideographic selectors not at all;
 * - U+180E between two Mongolian characters (letters or their marks);
 * - a joiner only between two non-ASCII characters, never two in a row.
 * Eight or more combining marks in a row, counted through joiners and U+180E,
 * is refused too (Myanmar and Tibetan stack up to five or six). What stays
 * possible is a joiner (or FE00, FE0E/FE0F, U+180E where allowed) standing or
 * not between non-ASCII characters: up to about 3 bits a character, never
 * next to ASCII, and the CLI shows each as \u{..}.
 */
const SKILL_PROPOSAL_HIDDEN = new RegExp([
  String.raw`(?<!\p{Emoji})[\uFE0E\uFE0F]`,
  String.raw`(?<=[0-9#*])\uFE0E`,
  String.raw`(?<=[0-9#*])\uFE0F(?!\u20E3)`,
  String.raw`[\uFE01-\uFE0D\u{E0100}-\u{E01EF}]`,
  String.raw`(?<!\p{Script=Han}|\p{Script=Myanmar}|(?![\x00-\x7F])\p{Sm})\uFE00`,
  String.raw`(?<![\u1820-\u1878\u1880-\u18AA])\u180E|\u180E(?![\u1820-\u1878\u1880-\u18AA])`,
  String.raw`(?<![^\x00-\x7F])[\u200C\u200D]`,
  String.raw`[\u200C\u200D](?![^\x00-\x7F])`,
  String.raw`[\u200C\u200D]{2,}`,
  String.raw`(?:\p{M}[\u200C\u200D\u180E]?){8,}`,
].join("|"), "u");

function hasUnsafeText(value: unknown): boolean {
  if (typeof value === "string") {
    const text = value.replace(/\r\n/g, "\n");
    return PROPOSAL_UNSAFE_TEXT.test(text) || SKILL_PROPOSAL_UNSAFE.test(text) || SKILL_PROPOSAL_HIDDEN.test(text);
  }
  if (Array.isArray(value)) return value.some(hasUnsafeText);
  return false;
}

/** A proposed skill (#104), or undefined when any field is missing, malformed or too large. */
export function parseSkillProposal(parsed: unknown): SkillInstallPayload | undefined {
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return undefined;
  const record = parsed as Record<string, unknown>;
  // Nothing that acts on a terminal, reorders or hides text in any field
  // (SKILL_PROPOSAL_UNSAFE): the text is printed in `skill list`, the TUI and
  // logs long after it is approved. Zero-width joiners and variation
  // selectors stay: real writing needs them (#125, #146 review).
  const fields = ["id", "label", "description", "goal", "whenToUse", "outputs", "safetyNotes", "instructions"].map((key) => record[key]);
  if (fields.some((field) => hasUnsafeText(field))) return undefined;
  const id = typeof record.id === "string" && SKILL_PROPOSAL_ID.test(record.id) && record.id !== "drafts" ? record.id : undefined;
  // One line: the label goes into the card's summary, which list views print
  // as it is, so a line break could draw rows of its own (#125 review).
  const label = typeof record.label === "string" && /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(record.label) ? undefined : boundedText(record.label, SKILL_PROPOSAL_LIMITS.text);
  // One line, like the label: `skill list` prints it as a row (#125 review).
  const description = typeof record.description === "string" && /[\n\t]/.test(record.description.trim()) ? undefined : boundedText(record.description, SKILL_PROPOSAL_LIMITS.text);
  const goal = record.goal === undefined ? undefined : boundedText(record.goal, SKILL_PROPOSAL_LIMITS.text);
  const whenToUse = boundedList(record.whenToUse);
  const outputs = boundedList(record.outputs);
  const safetyNotes = boundedList(record.safetyNotes);
  const instructions = record.instructions === undefined ? undefined : boundedText(record.instructions, SKILL_PROPOSAL_LIMITS.instructions);
  if (!id || !label || !description || !whenToUse || !outputs || !safetyNotes) return undefined;
  if (record.goal !== undefined && goal === undefined) return undefined;
  if (record.instructions !== undefined && instructions === undefined) return undefined;
  return { id, label, description, goal, whenToUse, outputs, safetyNotes, instructions };
}

const COMPONENT_ID = /^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$/;
const PRIVATE_KB_PROPOSAL_ID = /^[a-z0-9][a-z0-9-]{0,39}$/;

export type ParsedPersonaComponents = {
  listed: PersonaProposalComponents;
  skills: SkillInstallPayload[];
  workflows: Array<{ id: string; definition: WorkflowDefinitionInput }>;
  knowledgebases: Array<{ id: string; name?: string; sources: Array<{ name: string; text: string }> }>;
};

/**
 * Every string in a proposed component, keys included, CRLF read as LF: the
 * same refusals as a persona's own fields (#105), invisible characters and
 * stacked combining marks (#125 review).
 */
function hasInvisibleText(value: unknown): boolean {
  if (typeof value === "string") {
    const text = value.replace(/\r\n/g, "\n");
    return PERSONA_TEXT_INVISIBLE.test(text) || STACKED_MARKS.test(text);
  }
  if (Array.isArray(value)) return value.some(hasInvisibleText);
  if (value && typeof value === "object") {
    return Object.entries(value as Record<string, unknown>).some(([key, item]) => hasInvisibleText(key) || hasInvisibleText(item));
  }
  return false;
}

/**
 * A persona proposal's `components` (#125), or why they don't hold up; then
 * the whole proposal is dropped, so no persona arrives half-built, and the
 * reply says why. The reasons are fixed text: nothing from the proposal is
 * echoed.
 * - `skills`, `workflows`, `knowledgebases`: existing ids, checked on approval.
 * - `new.skills`: skill proposals, with exactly the fields and limits of a
 *   `mindstone-skill-proposal`; not a built-in skill's id.
 * - `new.workflows`: `{ id, name?, description?, steps }`, checked strictly;
 *   a step can't name a persona (`personaId`, `personaLoadable`).
 * - `new.privateKnowledgebases`: `{ id, name?, sources: [{ text }] }`.
 * - No id both listed and new, and no invisible characters in any text.
 */
export function checkPersonaComponentsProposal(value: unknown): { ok: true; components: ParsedPersonaComponents } | { ok: false; error: string } {
  const empty: ParsedPersonaComponents = { listed: { skills: [], workflows: [], knowledgebases: [] }, skills: [], workflows: [], knowledgebases: [] };
  const fail = (error: string) => ({ ok: false as const, error });
  if (value === undefined) return { ok: true, components: empty };
  if (!value || typeof value !== "object" || Array.isArray(value)) return fail("its components aren't an object");
  const record = value as Record<string, unknown>;
  if (Object.keys(record).some((key) => !["skills", "workflows", "knowledgebases", "new"].includes(key))) {
    return fail("its components have a key other than skills, workflows, knowledgebases and new");
  }
  const ids = (list: unknown): string[] | undefined => {
    if (list === undefined) return [];
    if (!Array.isArray(list) || list.length > PERSONA_COMPONENT_LIMITS.listed) return undefined;
    if (list.some((id) => typeof id !== "string" || !COMPONENT_ID.test(id))) return undefined;
    return [...new Set(list as string[])];
  };
  const skills = ids(record.skills);
  const workflows = ids(record.workflows);
  const knowledgebases = ids(record.knowledgebases);
  if (!skills || !workflows || !knowledgebases) {
    return fail(`a list of existing skills, workflows or knowledge bases isn't a list of up to ${PERSONA_COMPONENT_LIMITS.listed} ids`);
  }
  const parsed: ParsedPersonaComponents = { ...empty, listed: { skills, workflows, knowledgebases } };
  if (record.new === undefined) return { ok: true, components: parsed };
  if (!record.new || typeof record.new !== "object" || Array.isArray(record.new)) return fail("its new components aren't an object");
  const next = record.new as Record<string, unknown>;
  if (Object.keys(next).some((key) => !["skills", "workflows", "privateKnowledgebases"].includes(key))) {
    return fail("its new components have a key other than skills, workflows and privateKnowledgebases");
  }
  if (hasInvisibleText(next)) return fail("a new component has characters that can't be seen on the approval card");
  const list = (entry: unknown, max: number): unknown[] | undefined =>
    entry === undefined ? [] : Array.isArray(entry) && entry.length <= max ? entry : undefined;
  const newSkills = list(next.skills, PERSONA_COMPONENT_LIMITS.newSkills);
  const newWorkflows = list(next.workflows, PERSONA_COMPONENT_LIMITS.newWorkflows);
  const newKbs = list(next.privateKnowledgebases, PERSONA_COMPONENT_LIMITS.newKnowledgebases);
  if (!newSkills || !newWorkflows || !newKbs) {
    return fail(`it brings more than ${PERSONA_COMPONENT_LIMITS.newSkills} new skills, ${PERSONA_COMPONENT_LIMITS.newWorkflows} new workflows or ${PERSONA_COMPONENT_LIMITS.newKnowledgebases} private knowledge bases`);
  }
  const builtins = new Set(builtinMindStoneSkills().map((skill) => skill.artifact.id));
  for (const raw of newSkills) {
    const skill = parseSkillProposal(raw);
    if (!skill) return fail("a new skill isn't a valid skill proposal");
    if (parsed.skills.some((other) => other.id === skill.id)) return fail("two new skills have the same id");
    if (builtins.has(skill.id)) return fail("a new skill has the id of a built-in skill");
    parsed.skills.push(skill);
  }
  for (const raw of newWorkflows) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) return fail("a new workflow isn't an object");
    const { id, ...definition } = raw as Record<string, unknown>;
    if (typeof id !== "string" || !WORKFLOW_ID.test(id)) return fail("a new workflow's id isn't lowercase letters, digits and hyphens");
    if (parsed.workflows.some((other) => other.id === id)) return fail("two new workflows have the same id");
    // No step of an agent-proposed workflow may name a persona: such a
    // workflow could make one answer turns on the owner's behalf (#125).
    // The checker is told no persona exists, so a step that names one fails.
    const checked = validateWorkflowDefinition(definition, { personaExists: () => false });
    if (!checked.ok) return fail("a new workflow isn't valid (its steps route or gate, and none can name a persona)");
    parsed.workflows.push({ id, definition: checked.workflow });
  }
  for (const raw of newKbs) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) return fail("a new private knowledge base isn't an object");
    const kb = raw as Record<string, unknown>;
    if (Object.keys(kb).some((key) => !["id", "name", "sources"].includes(key))) return fail("a new private knowledge base has a key other than id, name and sources");
    if (typeof kb.id !== "string" || !PRIVATE_KB_PROPOSAL_ID.test(kb.id)) return fail("a new private knowledge base's id isn't lowercase letters, digits and hyphens");
    if (parsed.knowledgebases.some((other) => other.id === kb.id)) return fail("two new private knowledge bases have the same id");
    const name = kb.name === undefined ? undefined : boundedText(kb.name, 80);
    // The same rule as a KB created on the admin API, so the card can be approved.
    if (kb.name !== undefined && (!name || /[\u0000-\u001f\u007f]/.test(name))) return fail("a new private knowledge base's name isn't one line of up to 80 characters");
    if (!Array.isArray(kb.sources) || kb.sources.length === 0 || kb.sources.length > PERSONA_COMPONENT_LIMITS.sourcesPerKnowledgebase) {
      return fail(`a new private knowledge base doesn't have 1 to ${PERSONA_COMPONENT_LIMITS.sourcesPerKnowledgebase} sources`);
    }
    const sources: Array<{ name: string; text: string }> = [];
    for (const [index, source] of kb.sources.entries()) {
      if (!source || typeof source !== "object" || Array.isArray(source) || Object.keys(source as Record<string, unknown>).some((key) => key !== "text")) {
        return fail("a knowledge base source isn't an object with only `text`");
      }
      const text = (source as Record<string, unknown>).text;
      if (typeof text !== "string" || !text.trim() || text.length > PERSONA_COMPONENT_LIMITS.sourceText) {
        return fail(`a knowledge base source's text is empty or longer than ${PERSONA_COMPONENT_LIMITS.sourceText} characters`);
      }
      sources.push({ name: `source-${index + 1}`, text: text.replace(/\r\n/g, "\n") });
    }
    parsed.knowledgebases.push({ id: kb.id, ...(name ? { name } : {}), sources });
  }
  // Listed and new at once: the persona can't be approved (the listed one
  // doesn't exist yet) and the new card waits for the persona (#125 review).
  const clash = (listed: string[], added: Array<{ id: string }>) => added.some((item) => listed.some((id) => id.toLowerCase() === item.id.toLowerCase()));
  if (clash(parsed.listed.skills, parsed.skills) || clash(parsed.listed.workflows, parsed.workflows)) {
    return fail("a skill or workflow is both listed as existing and brought as new; list only existing ones");
  }
  return { ok: true, components: parsed };
}

/**
 * The first id a persona proposal names that this install doesn't have (#160),
 * as the reply's reason: an existing skill, workflow or shared knowledge base
 * it lists, or a skill or knowledge base a new workflow's step names that is
 * neither installed nor brought by the persona. Ids are checked against
 * COMPONENT_ID when parsed, so quoting one is safe.
 */
export function unknownPersonaComponent(components: ParsedPersonaComponents, catalog: PersonaComponentCatalog): string | undefined {
  const skills = new Set([...catalog.skills, ...components.skills.map((skill) => skill.id)]);
  const knowledgebases = new Set([...catalog.knowledgebases, ...components.knowledgebases.map((kb) => kb.id)]);
  const workflows = new Set(catalog.workflows);
  const disabled = (id: string) => catalog.disabledSkills?.includes(id) ?? false;
  const skill = components.listed.skills.find((id) => !catalog.skills.includes(id));
  if (skill) return disabled(skill) ? `it lists a skill "${skill}" that an admin has disabled` : `it lists a skill "${skill}" that isn't installed`;
  const workflow = components.listed.workflows.find((id) => !workflows.has(id));
  if (workflow) return `it lists a workflow "${workflow}" that doesn't exist`;
  const kb = components.listed.knowledgebases.find((id) => !catalog.knowledgebases.includes(id));
  if (kb) return `it lists a shared knowledge base "${kb}" that doesn't exist`;
  for (const { id, definition } of components.workflows) {
    for (const step of (definition as { steps?: Array<{ skills?: string[]; knowledgebases?: string[] }> }).steps ?? []) {
      const stepSkill = step.skills?.find((ref) => !skills.has(ref));
      if (stepSkill) return disabled(stepSkill) ? `its new workflow "${id}" names a skill "${stepSkill}" that an admin has disabled` : `its new workflow "${id}" names a skill "${stepSkill}" that isn't installed or brought by the persona`;
      const stepKb = step.knowledgebases?.find((ref) => !knowledgebases.has(ref));
      if (stepKb) return `its new workflow "${id}" names a knowledge base "${stepKb}" that isn't shared here or brought by the persona`;
    }
  }
  return undefined;
}

/**
 * What happened to the persona proposal in the agent's last reply (#416), for
 * its next owner turn, as a line for its instructions: refused (with the
 * runtime's reasons, and to fix them and propose again), or recorded with ids
 * left out (and not to propose it again for that). The note at the end of
 * that reply was the owner's and is kept out of what the model reads (#307),
 * so without this the agent can't learn why. The reasons are the runtime's own
 * wording, from its `persona_proposal_dropped` / `persona_proposal_narrowed`
 * events: fixed text and ids that passed COMPONENT_ID, nothing the model wrote.
 */
export function lastPersonaProposalFeedback(entries: readonly TranscriptEntry[]): string | undefined {
  let index = entries.length - 1;
  while (index >= 0 && entries[index]!.role !== "assistant") index -= 1;
  if (index < 0) return undefined;
  const refused: string[] = [];
  const recorded: string[] = [];
  for (let at = index - 1; at >= 0 && entries[at]!.role !== "user" && entries[at]!.role !== "assistant"; at -= 1) {
    const entry = entries[at]!;
    if (entry.role !== "event" || !entry.text) continue;
    const event = entry.metadata?.event;
    const reason = entry.metadata?.reason;
    if (event === "persona_proposal_dropped" && (reason === "invalid_proposal" || reason === "too_many_pending")) refused.unshift(entry.text);
    else if (event === "persona_proposal_narrowed" || (event === "persona_proposal_dropped" && reason === "extra_persona_blocks")) recorded.unshift(entry.text);
  }
  if (refused.length) return `The persona proposal in your last reply wasn't saved. The runtime recorded: ${refused.join("; ")}. If the owner still wants a persona, fix that and propose it again.`;
  if (recorded.length) return `The persona proposal in your last reply is waiting for the owner's approval. The runtime recorded: ${recorded.join("; ")}. Don't propose it again for that unless the owner asks for changes.`;
  return undefined;
}

/** An existing id a persona proposal listed that was left out of it (#416), and why. */
export type PersonaComponentDropped = {
  kind: "skill" | "workflow" | "knowledgebase";
  id: string;
  reason: "not_installed" | "disabled" | "not_found";
};

/**
 * A persona proposal's listed components narrowed to what this install has
 * (#416). An existing skill, workflow or shared knowledge base it lists that
 * isn't here is left out, and said: the proposal is otherwise sound, and
 * leaving an id out only takes something away from the persona. It never
 * widens: a list the proposal gave that would end up empty is refused,
 * because an empty list means every skill or knowledge base. Nothing is
 * added. A new workflow whose step names an id that isn't here is still
 * refused (`unknownPersonaComponent`): dropping a step's reference would
 * change the workflow the owner reviews.
 */
export function narrowPersonaComponents(
  components: ParsedPersonaComponents,
  catalog: PersonaComponentCatalog,
): { ok: true; components: ParsedPersonaComponents; dropped: PersonaComponentDropped[] } | { ok: false; error: string } {
  const dropped: PersonaComponentDropped[] = [];
  const keep = (kind: PersonaComponentDropped["kind"], ids: string[], have: readonly string[]) =>
    ids.filter((id) => {
      if (have.includes(id)) return true;
      const reason = kind === "skill" ? (catalog.disabledSkills?.includes(id) ? "disabled" : "not_installed") : "not_found";
      dropped.push({ kind, id, reason });
      return false;
    });
  const listed = components.listed;
  const skills = keep("skill", listed.skills, catalog.skills);
  const workflows = keep("workflow", listed.workflows, catalog.workflows);
  const knowledgebases = keep("knowledgebase", listed.knowledgebases, catalog.knowledgebases);
  if (listed.skills.length && !skills.length) return { ok: false, error: `none of the skills it lists is installed here (${listed.skills.join(", ")}), and an empty list would mean every skill; list the installed skills this persona needs` };
  if (listed.knowledgebases.length && !knowledgebases.length) return { ok: false, error: `none of the shared knowledge bases it lists exists here (${listed.knowledgebases.join(", ")}), and an empty list would mean every one; list the shared knowledge bases this persona needs` };
  const narrowed: ParsedPersonaComponents = { ...components, listed: { skills, workflows, knowledgebases } };
  // What's left is checked as before: a new workflow's steps.
  const unknown = unknownPersonaComponent(narrowed, catalog);
  if (unknown) return { ok: false, error: unknown };
  return { ok: true, components: narrowed, dropped };
}

/** The dropped ids in words, for the reply and the card (#416). Ids passed COMPONENT_ID, so quoting them is safe. */
export function describeDroppedComponents(dropped: readonly PersonaComponentDropped[]): string {
  const groups: Array<[string, PersonaComponentDropped[]]> = [
    ["skills that aren't installed", dropped.filter((item) => item.kind === "skill" && item.reason === "not_installed")],
    ["skills an admin has disabled", dropped.filter((item) => item.reason === "disabled")],
    ["workflows that don't exist", dropped.filter((item) => item.kind === "workflow")],
    ["shared knowledge bases that don't exist", dropped.filter((item) => item.kind === "knowledgebase")],
  ];
  return groups.filter(([, items]) => items.length).map(([label, items]) => `${label}: ${items.map((item) => item.id).join(", ")}`).join("; ");
}

/** `checkPersonaComponentsProposal` without the reason. */
export function parsePersonaComponents(value: unknown): ParsedPersonaComponents | undefined {
  const checked = checkPersonaComponentsProposal(value);
  return checked.ok ? checked.components : undefined;
}

/** Pending persona proposals kept at once (#105 review). */
export const MAX_PENDING_PERSONAS = 3;

/** The fields a persona proposal block may have (#416). */
const PERSONA_PROPOSAL_FIELDS: readonly string[] = ["id", "name", "description", "voice", "workingStyle", "boundaries", "components"];

/** The proposal kinds, in one place: every fence pattern below is built from it. */
const PROPOSAL_KINDS = "memory|calendar|persona|skill|network";
// Any case, and after a language word ("json mindstone-persona-proposal"): a block a model labels
// that way is still a proposal, and is never shown (#416 review).
const PROPOSAL_INFO = new RegExp(`^(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(${PROPOSAL_KINDS})-proposal$`, "i");
// Not after another backtick or tilde: a ```` fence is not text followed by a ``` one (#416 review).
const PROPOSAL_INLINE_OPENER = new RegExp(`^(.*?\\S)[ \\t]*(?<![\`~])(\`\`\`(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(?:${PROPOSAL_KINDS})-proposal[ \\t]*\\r?)$`, "i");
/**
 * A proposal fence with its JSON on the same line (#416): `text ```mindstone-persona-proposal {...}`,
 * with or without text before it, ``` or ~~~ of any length. Only a `{` after the name counts, so
 * prose that names the fence in passing stays text. `[^\n]`, not `.`: a CR at the end of the line,
 * or a U+2028 in the JSON (valid in a JSON string), must not hide the block.
 */
const PROPOSAL_OPENER_WITH_BODY = new RegExp(`^([^\\n]*?)[ \\t]*(?<![\`~])((?:\`{3,}|~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(?:${PROPOSAL_KINDS})-proposal)[ \\t]*(\\{[^\\n]*)$`, "i");
const PROPOSAL_INDENTED_OPENER = new RegExp(`^[ \\t\\uFEFF]+(?=(?:\`{3,}|~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(?:${PROPOSAL_KINDS})-proposal[ \\t]*(?:\\{|\\r?$))`, "i");
const PROPOSAL_TRAILING_OPENER = new RegExp(`[ \\t]*(?:\`{3,}|~{3,})(?:[A-Za-z0-9_+-]+[ \\t]+)?mindstone-(?:${PROPOSAL_KINDS})-proposal[ \\t]*$`, "i");

/** Where the JSON object that `text` starts with ends (just past its `}`), or -1 when it doesn't end in `text`. */
function jsonObjectEnd(text: string): number {
  let depth = 0;
  let inString = false;
  for (let at = 0; at < text.length; at += 1) {
    const char = text[at]!;
    if (inString) {
      if (char === "\\") at += 1;
      else if (char === '"') inString = false;
    } else if (char === '"') inString = true;
    else if (char === "{") depth += 1;
    else if (char === "}") {
      depth -= 1;
      if (depth === 0) return at + 1;
    }
  }
  return -1;
}

/** A byte-order mark or up to 3 spaces before a proposal fence at a line start, read without them (#416 review); "" otherwise. */
function readProposalIndent(line: string, listContent = -1): string {
  const indent = PROPOSAL_INDENTED_OPENER.exec(line)?.[0] ?? "";
  if (!indentIsCode(indent)) return indent;
  // Under a list item, at its content column (up to 3 more): a fenced block in the item, as Markdown
  // renders it, so a real one (#416 PM ruling). Otherwise indented as code: an example, left as text
  // and never proposed (#416 review).
  const width = indentWidth(indent);
  return listContent >= 0 && width >= listContent && width < listContent + 4 ? indent : "";
}

/** An indent that makes the line code in Markdown: a tab, or four spaces (byte-order marks aside). */
function indentIsCode(indent: string): boolean {
  return /\t| {4}/.test(indent.replace(/\uFEFF/g, ""));
}

/** Only ">" (and spaces) before an opener: it is in a blockquote (#416 review). */
const BLOCKQUOTE_ONLY = /^[ \t]*>[ \t>]*$/;

/** Any openers at the end of `text` taken off: they and the one after them are one block (#416 review). */
function stripTrailingOpeners(text: string): string {
  let out = text;
  while (PROPOSAL_TRAILING_OPENER.test(out)) out = out.replace(PROPOSAL_TRAILING_OPENER, "");
  return out;
}

/** A persona fence's same-line JSON that parses and holds parsePersonaProposal's required fields (#416 PM ruling). */
function isCompletePersonaProposal(opener: string, json: string): boolean {
  if (!/mindstone-persona-proposal/i.test(opener)) return false;
  try {
    return parsePersonaProposal(JSON.parse(json)) !== undefined;
  } catch {
    return false;
  }
}

/** A line that opens a proposal fence at its start, on its own or with its JSON after it. */
function isProposalOpenerLine(line: string): boolean {
  const open = /^ {0,3}(`{3,}|~{3,})(.*?)\r?$/.exec(line);
  if (open && PROPOSAL_INFO.test(open[2]!.trim())) return true;
  const withBody = PROPOSAL_OPENER_WITH_BODY.exec(line);
  return Boolean(withBody && !withBody[1]!.trim());
}

/** A line that opens an ordinary fence nested in one of `marker`'s (a ```lang line), for the nesting count (#416 review). */
function opensNestedFence(line: string, marker: string): boolean {
  const open = /^ {0,3}(`{3,}|~{3,})(.*?)\r?$/.exec(line);
  if (!open || open[1]![0] !== marker[0] || open[1]!.length < marker.length) return false;
  const info = open[2]!.trim();
  return info.length > 0 && !(marker[0] === "`" && info.includes("`"));
}

/** Columns of leading whitespace (tabs to the next multiple of 4, byte-order marks ignored). */
function indentWidth(text: string): number {
  let width = 0;
  for (const char of text) {
    if (char === "\t") width += 4 - (width % 4);
    else if (char === " ") width += 1;
    else if (char !== "\uFEFF") break;
  }
  return width;
}

/** A list item's marker and spacing: the column its content starts at is where an indented fence belongs to it. */
const LIST_ITEM = /^[ \t]*(?:\d{1,9}[.)]|[-*+])[ \t]+(?=\S)/;

/**
 * The list a line leaves the reply in (#416 review), as the content column of the open list item, or -1:
 * a list item opens one; a line indented less than its content ends it; blank lines don't change it.
 */
function nextListContent(line: string, listContent: number): number {
  if (!line.trim()) return listContent;
  const item = LIST_ITEM.exec(line);
  if (item) return indentWidth(item[0].replace(/(?:\d{1,9}[.)]|[-*+])/, (m) => " ".repeat(m.length)));
  return indentWidth(line) < listContent ? -1 : listContent;
}

/**
 * A proposal block whose JSON object ends before text that isn't blank, where a later code block's
 * fence closed it (#416 review): the body up to the JSON's end, and the lines after it. Undefined when
 * the body doesn't start with an object that ends, or no code block opens after it.
 */
function splitAtJsonEnd(bodyLines: string[], needFenceAfter: boolean): { body: string[]; after: string[] } | undefined {
  const joined = bodyLines.join("\n");
  const start = joined.search(/\S/);
  const end = start >= 0 && joined[start] === "{" ? jsonObjectEnd(joined.slice(start)) : -1;
  if (end <= 0) return undefined;
  const after = joined.slice(start + end).replace(/^[ \t]*(?:(?:`{3,}|~{3,})[ \t]*)*\r?/, "").split("\n");
  if (!after[0]!.trim()) after.shift();
  if (!after.some((line) => line.trim())) return undefined;
  if (needFenceAfter && !after.some((line) => /^ {0,3}(?:`{3,}|~{3,})/.test(line))) return undefined;
  return { body: joined.slice(0, start + end).split("\n"), after };
}

/**
 * A line split where a proposal fence opens on it: the text before (if any), the opener, then, for
 * JSON on the same line (#416), the JSON, and a closing line when a fence follows it on the line.
 * JSON that doesn't end on the line runs on as before. With text after the JSON, the line is a
 * sentence that mentions the fence: undefined, and it stays text.
 */
function splitOpenerLine(line: string): string[] | undefined {
  const inline = PROPOSAL_INLINE_OPENER.exec(line);
  // In a blockquote (only ">" before it): quoted, so the whole thing stays text (#416 review).
  if (inline) return BLOCKQUOTE_ONLY.test(inline[1]!) ? undefined : [stripTrailingOpeners(inline[1]!), inline[2]!];
  const withBody = PROPOSAL_OPENER_WITH_BODY.exec(line);
  if (!withBody) return undefined;
  const lead = line.slice(0, line.indexOf(withBody[2]!));
  // Indented as code (a tab, or four spaces) with nothing else before it: an example, left as text.
  if (!lead.trim() && indentIsCode(lead)) return undefined;
  if (BLOCKQUOTE_ONLY.test(lead)) return undefined;
  // Openers in a row ("```mindstone-persona-proposal ```mindstone-persona-proposal {"): one block.
  const before = stripTrailingOpeners(withBody[1]!).replace(/[ \t]+$/, "");
  const opener = withBody[2]!;
  const rest = withBody[3]!;
  const marker = /^(`+|~+)/.exec(opener)![1]!;
  const end = jsonObjectEnd(rest);
  if (end < 0) return [...(before ? [before] : []), opener, rest];
  let after = rest.slice(end);
  // Fence runs right after the JSON close the block and are dropped, unless one opens another
  // proposal: on the opener's line they are inline text, so none may become a fence of its own that
  // would turn the rest of the reply into code (#416 review).
  const fenceRun = /^[ \t]*(`{3,}|~{3,})(?![ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-)/i;
  let closed = false;
  for (let run = fenceRun.exec(after); run; run = fenceRun.exec(after)) {
    after = after.slice(run[0].length);
    closed = true;
  }
  after = after.replace(/^[ \t\r]+/, "");
  // Words after the JSON on the same line: decided by what the JSON is, not where it sits (#416 PM
  // ruling). A complete persona proposal (it parses, and parsePersonaProposal's required fields hold)
  // is a block, and the words after it stay text: at worst an admin declines a card. Anything else
  // (an illustrative `{"id":"x"}`, partial or prose JSON, another kind) is a sentence that mentions
  // the fence: the line stays text, with no note.
  if (after) {
    if (!isCompletePersonaProposal(opener, rest.slice(0, end))) return undefined;
    return [...(before ? [before] : []), opener, rest.slice(0, end), marker, after];
  }
  // A fence right after the JSON closes the block; with none, the block is closed by a fence on a later
  // line, or ends where its JSON ends, as any proposal block does.
  return [...(before ? [before] : []), opener, rest.slice(0, end), ...(closed ? [marker] : [])];
}

/**
 * The reply split into its text and its proposal blocks. A block counts only
 * at the top level, outside any other fenced block (``` or ~~~): one shown
 * inside another fence (an example, or instructions echoed back) is left in
 * the text and never proposed (#105 review). As before, a proposal fence may
 * open at the end of a line of text and close at the end of its last line.
 * Its JSON may start on the opener's own line (#416). A proposal fence that
 * never closes runs to the end of the reply (#416): it is still a block, so
 * it is never shown, and its body is read like any other (a cut-off body
 * isn't valid JSON, and is refused).
 */
function splitProposalBlocks(replyText: string, listIn = -1): { text: string; blocks: Array<{ kind: string; body: string; unterminated?: boolean }>; listOut: number } {
  const lines = replyText.split("\n");
  const kept: string[] = [];
  const blocks: Array<{ kind: string; body: string; unterminated?: boolean }> = [];
  // The open list item's content column (#416 PM ruling), or -1: a fence indented under it is the item's.
  let listContent = listIn;
  let i = 0;
  while (i < lines.length) {
    const line = lines[i]!;
    // A proposal fence after a byte-order mark, or indented under a list item, is read without the
    // indent; the line itself keeps it, so a walk over these lines again reads it the same way.
    const indent = readProposalIndent(line, listContent);
    const read = indent ? line.slice(indent.length) : line;
    // A proposal fence opened after some text, or with its JSON after it on the same line: the
    // text stays, the fence starts its own line, and the JSON starts the next.
    const parts = splitOpenerLine(read);
    if (parts && parts.length > 1) {
      if (indent) parts[0] = `${indent}${parts[0]}`;
      lines.splice(i, 1, ...parts);
      continue;
    }
    const open = /^ {0,3}(`{3,}|~{3,})(.*?)\r?$/.exec(read);
    if (!open || (open[1]![0] === "`" && open[2]!.includes("`"))) {
      kept.push(line);
      listContent = nextListContent(line, listContent);
      i += 1;
      continue;
    }
    const marker = open[1]!;
    // A bare ``` fence whose first line is the kind counts too: a model may
    // break the line between the backticks and the name (#105 journey).
    const kindOnNextLine = !open[2]!.trim() && marker === "```" && i + 1 < lines.length
      ? PROPOSAL_INFO.exec(lines[i + 1]!.trim())?.[1]?.toLowerCase()
      : undefined;
    const kind = PROPOSAL_INFO.exec(open[2]!.trim())?.[1]?.toLowerCase() ?? kindOnNextLine;
    const bodyStart = kindOnNextLine && !PROPOSAL_INFO.test(open[2]!.trim()) ? i + 2 : i + 1;
    // An opener whose next line opens a proposal fence again (a doubled opener across lines): the
    // first one is dropped and the second read (#416 review).
    if (kind && bodyStart < lines.length && isProposalOpenerLine(lines[bodyStart]!)) {
      i = bodyStart;
      continue;
    }
    if (!kind) listContent = nextListContent(line, listContent);
    // A proposal block's closing fence may be indented like its opener, when its opener was (#416 review).
    const close = new RegExp(`^${kind && indent ? "[ \\t\\uFEFF]*" : " {0,3}"}\\${marker[0]}{${marker.length},}[ \\t\\r]*$`);
    // A proposal may also close at the end of its JSON's last line ("}```").
    const closesInline = (text: string) => kind !== undefined && marker === "```" && /\}[ \t]*```[ \t]*\r?$/.test(text);
    let j = bodyStart;
    // In an ordinary fence, a ```lang line opens a nested level and a bare fence closes one (#416
    // review): an example quoted in a ```markdown block keeps its own closing fence, and the outer one
    // still closes the outer block.
    let depth = 0;
    for (; j < lines.length; j += 1) {
      if (closesInline(lines[j]!)) break;
      if (close.test(lines[j]!)) {
        if (kind || depth === 0) break;
        depth -= 1;
      } else if (!kind && opensNestedFence(lines[j]!, marker)) depth += 1;
    }
    if (kind) {
      // Its JSON object ends before more text (#416 review): never closed, or closed by the fence of a
      // code block that opens after it. The block ends where the JSON ends, a closing line is put in
      // there, and the walk reads the lines again. (The stream holds an open block until it closes or
      // the reply ends, so what it shows is still the stored reply's start.)
      const unclosed = j >= lines.length;
      const split = unclosed || close.test(lines[j]!) ? splitAtJsonEnd(lines.slice(bodyStart, unclosed ? lines.length : j), !unclosed) : undefined;
      if (split) {
        lines.splice(bodyStart, (unclosed ? lines.length : j) - bodyStart, ...split.body, marker, ...split.after);
        continue;
      }
    }
    if (kind && j < lines.length) {
      const last = close.test(lines[j]!) ? [] : [lines[j]!.replace(/[ \t]*```[ \t]*\r?$/, "")];
      blocks.push({ kind, body: [...lines.slice(bodyStart, j), ...last].join("\n") });
      // An empty line where the block was, as before, so the text around it stays apart.
      kept.push("");
    } else if (kind) {
      // Never closed (#416): the block is the rest of the reply, and none of it is shown.
      blocks.push({ kind, body: lines.slice(bodyStart).join("\n"), unterminated: true });
      kept.push("");
    } else {
      kept.push(...lines.slice(i, Math.min(j, lines.length - 1) + 1));
    }
    i = j + 1;
  }
  return { text: kept.join("\n"), blocks, listOut: listContent };
}

/** Blank lines at the start of a part: the only leading whitespace a part loses (#416 review). */
const LEADING_BLANK_LINES = /^(?:[ \t]*\r?\n)+/;

/**
 * One assistant message's text as a part of the reply (#416 review): blank lines at its start,
 * whitespace at its end, and a first-line indent too short to mean anything go. A code indent (a tab,
 * or four columns) stays, because it is part of what the text is. Empty when the text is only whitespace.
 * `ReplyStreamFilter` trims each part the same way, so the reply shown and the reply stored agree.
 */
export function assistantPartText(text: string): string {
  return text.trim() ? partStart(text).replace(/\s+$/, "") : "";
}

/**
 * A part's start (#416 review): blank lines go, and the first line's indent goes unless it makes the
 * line code (a tab, or four columns): one to three spaces mean nothing in Markdown and were never
 * shown, while a code indent is part of what the text is.
 */
function partStart(text: string): string {
  const rest = text.replace(LEADING_BLANK_LINES, "");
  const indent = /^[ \t\uFEFF]*/.exec(rest)![0];
  return indentWidth(indent) >= 4 ? rest : rest.slice(indent.length);
}

/**
 * What may be shown of the line the model is still writing (#209, #416): a line that may yet open a
 * fence is held whole (indented, or after a byte-order mark, too); a proposal fence opened on it with
 * its JSON after it holds the line from the fence on; otherwise a tail that may yet open a proposal
 * fence is held.
 */
function shownOfPartialLine(partial: string): string {
  if (/^[ \t\uFEFF]*(?:[`~]|$)/.test(partial)) return "";
  const withBody = PROPOSAL_OPENER_WITH_BODY.exec(partial);
  // As splitOpenerLine: an opener just before this one is part of it ("x ```mindstone-... ```mindstone-... {").
  if (withBody) return stripTrailingOpeners(withBody[1]!).replace(/[ \t]+$/, "");
  // Openers before the one being written may be part of it (a doubled opener): held with it.
  return stripTrailingOpeners(partial.replace(/[ \t]*(?:`+|~+)(?:[A-Za-z0-9_+-]{1,40}[ \t]+)?[A-Za-z-]{0,40}[ \t\r]*$/, ""));
}

/**
 * A reply as it can be shown while the model is still writing it (#209).
 *
 * What is shown has to be the start of what will be stored, and what is stored
 * is the reply with its proposal blocks taken out (`splitProposalBlocks`) and
 * trimmed. So text is let through as it arrives, except what could still turn
 * out to be part of a proposal block:
 * - a line that may be opening a fence is held until the line is complete;
 * - a proposal block is held until it closes, and then leaves an empty line;
 * - an ordinary fenced block (code) is let through as it is written;
 * - whitespace at the end is held until text follows it.
 *
 * A reply written in several parts (text, a tool call, more text) is the
 * parts, each trimmed, with an empty line between: `segmentBreak()`. A part
 * whose model call broke off stays in the reply. When the call is retried and
 * the retry starts with the same text, that start is not written twice: the
 * retry carries on from where the broken-off part stopped. A retry that says
 * something else is a part of its own after it.
 *
 * `raw` is the reply so far before proposal blocks are taken out. Feeding the
 * finished messages of a turn through a filter, one `push` and one
 * `segmentBreak` each, gives the same reply the live text gave: that is how
 * the stored reply is made to be what was shown.
 */
export class ReplyStreamFilter {
  /** The reply so far, before proposal blocks are taken out. */
  #raw = "";
  /** How much of #raw is settled: whole lines, outside any fence. */
  #settledChars = 0;
  /** The settled part with its proposal blocks taken out; ends in a line break when non-empty. */
  #settledText = "";
  /** The list the settled text leaves the reply in (`splitProposalBlocks`' listOut), for the next lines. */
  #listContent = -1;
  /** What goes between the text so far and the next text. */
  #join = "";
  /** The current part has text: whitespace before a part's first text is dropped. */
  #partHasText = false;
  /** Where the current part starts in #raw. */
  #partStart = 0;
  /** How much of #raw belongs to parts whose model call ended normally. */
  #finishedChars = 0;
  /** A failed part's text that its retry is expected to write again. */
  #repeat = "";
  /** How much of the retry has matched #repeat so far (and so was not added again). */
  #repeated = "";
  /** Whitespace a retry ended a piece on while it was still matching #repeat. */
  #heldSpace = "";
  #shown = "";
  /** Set by `finish` when what was shown is not the start of the stored reply. */
  diverged = false;

  /** More of the model's text. Returns what can be shown now (possibly nothing). */
  push(delta: string): string {
    let text = delta;
    if (!this.#partHasText) {
      if (this.#repeat) {
        // A retry of a part that broke off. What it repeats is already there, so it is compared
        // with that text piece by piece and nothing is added while it matches. Whitespace at the
        // end of a piece is held until more text shows whether it belongs: text that ends there is
        // trimmed, as a finished message's text is.
        let incoming = `${this.#heldSpace}${text}`;
        this.#heldSpace = "";
        if (!incoming.trim()) {
          this.#heldSpace = incoming;
          return "";
        }
        // A part's start trimmed as assistantPartText trims it: a code indent is kept (#416 review).
        if (!this.#repeated) incoming = partStart(incoming);
        const body = incoming.replace(/\s+$/, "");
        const expected = this.#repeat.slice(this.#repeated.length);
        if (expected.startsWith(body)) {
          this.#repeated += body;
          this.#heldSpace = incoming.slice(body.length);
          return "";
        }
        if (body.startsWith(expected)) {
          // Past the repeated start: the rest carries on from where the broken-off part stopped.
          const rest = incoming.slice(expected.length);
          this.#repeat = "";
          this.#repeated = "";
          this.#join = "";
          this.#partHasText = true;
          this.#raw += rest;
          return this.#show(this.#candidate());
        }
        // The retry says something else: it is a part of its own, whole.
        text = `${this.#repeated}${incoming}`;
        this.#repeat = "";
        this.#repeated = "";
      } else {
        // A part's start trimmed as assistantPartText trims it: blank lines go, a code indent before its
        // first text stays, so an indented example there stays code, as in the stored reply (#416 review).
        // Whitespace with no text yet is held until text decides it.
        const incoming = `${this.#heldSpace}${text}`;
        this.#heldSpace = "";
        if (!incoming.trim()) {
          this.#heldSpace = incoming;
          return "";
        }
        text = partStart(incoming);
      }
      this.#partHasText = true;
      // A break is only written once text follows it.
      if (this.#raw) this.#raw += this.#join;
      this.#join = "";
      this.#partStart = this.#raw.length;
    }
    this.#raw += text;
    return this.#show(this.#candidate());
  }

  /**
   * The model's message ended (a tool call, or the next message, follows).
   * `failed`: the model call broke off; if it is retried, the retry starts
   * the same part again.
   */
  segmentBreak(options: { failed?: boolean } = {}): void {
    // Whitespace a retry ended on is not text.
    this.#heldSpace = "";
    // A message with no text changes nothing: what a broken-off part is waiting to have repeated stays.
    if (!this.#partHasText && !this.#repeated) return;
    // A retry that finished having written only part of the broken-off text is a part of its own.
    // One that wrote exactly that text again adds nothing: the text is already there, once.
    if (this.#repeated && !options.failed && this.#repeated !== this.#repeat) {
      this.#raw += `${this.#join}${this.#repeated}`;
      this.#partHasText = true;
      this.#partStart = this.#raw.length - this.#repeated.length;
    }
    this.#raw = this.#raw.replace(/\s+$/, "");
    if (!options.failed) this.#finishedChars = this.#raw.length;
    if (this.#settledChars > this.#raw.length) this.#resettle();
    // A retry that broke off while still repeating added nothing new, and leaves the same text to be
    // repeated by the next one.
    this.#repeated = "";
    this.#repeat = options.failed ? (this.#partHasText ? this.#raw.slice(this.#partStart) : this.#repeat) : "";
    this.#partHasText = false;
    this.#join = "\n\n";
  }

  /**
   * The reply as it is stored. Returns what is left to show. If what was
   * shown is not the start of it, nothing more is shown and `diverged` is set.
   */
  finish(finalText: string): string {
    // Trimmed as the shown text is (assistantPartText): a leading code indent stays (#416 review).
    const final = partStart(finalText);
    if (!final.startsWith(this.#shown)) {
      this.diverged = true;
      // What was shown isn't the start of the stored reply. The filter's own text is still shown to its end,
      // so a reply is never left cut off.
      return this.#show(assistantPartText(stripGatewayNotes(assistantPartText(splitProposalBlocks(this.#raw).text))));
    }
    const rest = final.slice(this.#shown.length);
    this.#shown = final;
    return rest;
  }

  /** Everything shown so far. */
  get shown(): string {
    return this.#shown;
  }

  /**
   * What has been shown past the parts whose model call ended normally: the
   * shown text of a call that is still writing, or that broke off or was
   * stopped. Empty when nothing of such a call was shown, and when what was
   * shown is not the start of the reply. Text of a finished part that was
   * held back at its end and shown later belongs to that part, and is not in
   * this.
   */
  get shownOfUnfinishedCalls(): string {
    // The runtime's notes are never shown (#307), so they are not in this either.
    const finished = assistantPartText(stripGatewayNotes(assistantPartText(splitProposalBlocks(this.#raw.slice(0, this.#finishedChars)).text)));
    if (!this.#shown.startsWith(finished)) return "";
    return this.#shown.slice(finished.length).trim();
  }

  /** The reply so far, before proposal blocks are taken out: parts trimmed, an empty line between. */
  get raw(): string {
    return this.#raw.replace(/\s+$/, "");
  }

  #show(candidate: string): string {
    // Never take back what was shown: a candidate that isn't a continuation shows nothing new.
    if (candidate.length <= this.#shown.length || !candidate.startsWith(this.#shown)) return "";
    const more = candidate.slice(this.#shown.length);
    this.#shown = candidate;
    return more;
  }

  #resettle(): void {
    this.#settledChars = 0;
    this.#settledText = "";
    this.#listContent = -1;
  }

  /** What may be shown of the reply so far: no leading or trailing whitespace. */
  #candidate(): string {
    // Read as if the reply ended here: whitespace at the end is never shown, and is trimmed away if the
    // part does end here, which can change what the last line is (a fence opener followed only by
    // spaces is one, once they are gone).
    const lines = this.#raw.replace(/\s+$/, "").slice(this.#settledChars).split("\n");
    // The last element is the line still being written.
    const complete = lines.length - 1;
    // The complete lines, read the way splitProposalBlocks reads them: a proposal fence opened after
    // text on a line becomes two lines when the walk reaches it. `source` says which line each came from.
    const work = lines.slice(0, complete);
    const source = work.map((_, index) => index);
    let i = 0;
    // The walk stopped at a fence that isn't closed yet; `plain`: an ordinary one.
    let open = false;
    let plain = false;
    // The list the walk is in, as splitProposalBlocks tracks it, from where the settled text left it.
    let listContent = this.#listContent;
    // A doubled opener's dropped first line, and the opener read instead: nothing is settled between them.
    let droppedFrom = -1;
    let droppedTo = -1;
    while (i < work.length) {
      const line = work[i]!;
      // As splitProposalBlocks: an indented opener is read without its indent, and the line keeps it.
      const indent = readProposalIndent(line, listContent);
      const read = indent ? line.slice(indent.length) : line;
      const parts = splitOpenerLine(read);
      if (parts && parts.length > 1) {
        if (indent) parts[0] = `${indent}${parts[0]}`;
        work.splice(i, 1, ...parts);
        source.splice(i, 1, ...parts.map(() => source[i]!));
        continue;
      }
      const opener = /^ {0,3}(`{3,}|~{3,})(.*?)\r?$/.exec(read);
      if (!opener || (opener[1]![0] === "`" && opener[2]!.includes("`"))) {
        listContent = nextListContent(line, listContent);
        i += 1;
        continue;
      }
      const marker = opener[1]!;
      const bare = !opener[2]!.trim() && marker === "```";
      // A bare fence may name its kind on the next line, which isn't complete yet.
      if (bare && i + 1 >= work.length) {
        open = true;
        break;
      }
      const kindOnNextLine = bare ? PROPOSAL_INFO.exec(work[i + 1]!.trim())?.[1]?.toLowerCase() : undefined;
      const kind = PROPOSAL_INFO.exec(opener[2]!.trim())?.[1]?.toLowerCase() ?? kindOnNextLine;
      const bodyStart = kindOnNextLine && !PROPOSAL_INFO.test(opener[2]!.trim()) ? i + 2 : i + 1;
      // As splitProposalBlocks: a doubled opener across lines drops the first.
      if (kind && bodyStart < work.length && isProposalOpenerLine(work[bodyStart]!)) {
        droppedFrom = droppedTo === i ? droppedFrom : i;
        droppedTo = bodyStart;
        i = bodyStart;
        continue;
      }
      if (!kind) listContent = nextListContent(line, listContent);
      const close = new RegExp(`^${kind && indent ? "[ \\t\\uFEFF]*" : " {0,3}"}\\${marker[0]}{${marker.length},}[ \\t\\r]*$`);
      const closesInline = (text: string) => kind !== undefined && marker === "```" && /\}[ \t]*```[ \t]*\r?$/.test(text);
      // As splitProposalBlocks: nested ```lang levels in an ordinary fence.
      let j = bodyStart;
      let depth = 0;
      for (; j < work.length; j += 1) {
        if (closesInline(work[j]!)) break;
        if (close.test(work[j]!)) {
          if (kind || depth === 0) break;
          depth -= 1;
        } else if (!kind && opensNestedFence(work[j]!, marker)) depth += 1;
      }
      // As splitProposalBlocks: closed by a later code block's fence, with its JSON ending before more
      // text, the block ends where the JSON ends. (An unclosed one is held: only the reply's end decides.)
      if (kind && j < work.length && close.test(work[j]!)) {
        const split = splitAtJsonEnd(work.slice(bodyStart, j), true);
        if (split) {
          const sources = source.slice(bodyStart, j);
          const k = split.body.length;
          const afterSources = split.after.length === sources.length - k + 1 ? [sources[k - 1]!, ...sources.slice(k)] : sources.slice(k);
          work.splice(bodyStart, j - bodyStart, ...split.body, marker, ...split.after);
          source.splice(bodyStart, j - bodyStart, ...sources.slice(0, k), sources[k - 1]!, ...afterSources);
          continue;
        }
      }
      if (j < work.length) {
        i = j + 1;
        continue;
      }
      // Not closed yet. An ordinary fence is text whether or not it closes, so it is let through as written.
      open = true;
      plain = !kind;
      break;
    }
    // Only whole lines of the reply are settled: text split off the front of the line the walk stopped in stays unsettled.
    let settleTo = open && i === droppedTo ? droppedFrom : i;
    while (settleTo > 0 && settleTo < work.length && source[settleTo] === source[settleTo - 1]) settleTo -= 1;
    if (settleTo > 0) {
      const sourceLines = settleTo < work.length ? source[settleTo]! : complete;
      // The walk's lines, which hold its decisions (a block split where its JSON ends depends on lines
      // after it), with every indent as written, so splitProposalBlocks reads them the same way.
      const settled = splitProposalBlocks(work.slice(0, settleTo).join("\n"), this.#listContent);
      this.#settledText += `${settled.text}\n`;
      this.#listContent = settled.listOut;
      this.#settledChars += lines.slice(0, sourceLines).join("\n").length + 1;
    }
    let tail: string;
    if (open) {
      // Text before the unclosed fence on its own line; then, for an ordinary fence, everything in it so far.
      const before = work.slice(settleTo, i);
      // In an ordinary fence, the line being written is code: shown as written.
      const partialLine = lines[complete]!;
      // The lines before it can be the parts of one source line with a whole proposal block in them
      // (#416 review): they are read as splitProposalBlocks reads them, so the block is never shown.
      const beforeText = before.length ? [splitProposalBlocks(before.join("\n"), this.#listContent).text] : [];
      tail = (plain ? [...beforeText, ...work.slice(i), ...(partialLine ? [partialLine] : [])] : beforeText).join("\n");
    } else {
      tail = shownOfPartialLine(lines[complete]!);
    }
    // A note the runtime adds is never shown as the model writes it: the stored reply has the
    // runtime's own notes only (#307). A last paragraph that may still become one is held until
    // a blank line or the end of the reply decides it.
    // Trimmed as the stored reply is (assistantPartText): blank lines at the start and whitespace at the
    // end go, and a first line's indent stays, so what is shown is the stored reply's start (#416 review).
    return assistantPartText(stripGatewayNotes(assistantPartText(`${this.#settledText}${tail}`), { holdOpenTail: !/\n[ \t\r]*\n\s*$/.test(this.#raw) }));
  }
}

export type ExtractedActionProposals = {
  /** Reply text with every proposal block stripped. */
  text: string;
  memory?: MemoryWritePayload;
  mutations: ConnectorMutationPayload[];
  /** The first well-formed persona proposal (#105). */
  persona?: PersonaProposalPayload;
  /** Its components (#125); a proposal whose components don't hold up is dropped whole. */
  personaComponents?: ParsedPersonaComponents;
  /** Skill blocks dropped although another was used, or why the only one was (#125 review). */
  skillBlocksDropped?: number;
  skillProposalError?: string;
  /** Persona blocks dropped although another was used: only one per reply is (#125 review). */
  personaBlocksDropped?: number;
  /** Why a persona proposal was dropped (#125 review), so the reply can say so. */
  personaProposalError?: string;
  /** At most one proposed skill per reply (#104). */
  skill?: SkillInstallPayload;
  /** At most one proposed network domain per reply (#220). */
  egress?: SandboxEgressPayload;
  egressBlocksDropped?: number;
  egressProposalError?: string;
};

/**
 * A network proposal's fields (#220), or why they don't hold up. The domain is normalised the way
 * the egress proxy compares names: an address, a single name or a wildcard is never proposed.
 */
function parseEgressProposal(parsed: unknown): SandboxEgressPayload | string {
  const record = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : {};
  const raw = typeof record.domain === "string" ? record.domain : "";
  if (raw.trim().startsWith("*")) return "only an exact domain name can be proposed, not a wildcard";
  const domain = normalEgressHost(raw);
  if (!domain) return "its domain isn't a domain name (an address, a single name or a name with other characters can't be proposed)";
  const local = egressProposalRefusal(domain);
  if (local) return local;
  const reason = typeof record.reason === "string" ? record.reason.trim() : "";
  if (!reason || reason.length > SANDBOX_EGRESS_PROPOSAL_LIMITS.reason || /[\r\n]/.test(reason) || PROPOSAL_UNSAFE_NAME.test(reason) || hasUnsafeText(reason)) {
    return `its reason must be one line of at most ${SANDBOX_EGRESS_PROPOSAL_LIMITS.reason} characters, with no hidden or direction characters`;
  }
  return { domain, reason };
}

export function extractActionProposals(
  replyText: string,
  options: {
    /**
     * The reply is every part a streamed turn wrote (#209): a model call that
     * broke off after writing a block leaves the block in the reply, and its
     * retry writes it again. The same block twice, word for word, is then one
     * proposal. Any other reply is read as before: each block counts.
     */
    repeatedBlocksOnce?: boolean;
  } = {},
): ExtractedActionProposals {
  const mutations: ConnectorMutationPayload[] = [];
  let memory: MemoryWritePayload | undefined;
  let persona: PersonaProposalPayload | undefined;
  let personaComponents: ParsedPersonaComponents | undefined;
  let personaProposalError: string | undefined;
  let personaBlocks = 0;
  let skillBlocks = 0;
  let skillProposalError: string | undefined;
  let skill: SkillInstallPayload | undefined;
  let egressBlocks = 0;
  let egress: SandboxEgressPayload | undefined;
  let egressProposalError: string | undefined;
  const split = splitProposalBlocks(replyText);
  const seenBlocks = options.repeatedBlocksOnce ? new Set<string>() : undefined;
  for (const { kind: fenceKind, body, unterminated } of split.blocks) {
    // An empty block is noise, not a proposal: dropped without a word, as before.
    if (!body.trim()) continue;
    const blockKey = `${fenceKind}\n${body.trim()}`;
    if (seenBlocks?.has(blockKey)) continue;
    seenBlocks?.add(blockKey);
    // Counted once each, whatever happens while reading it (#125 review).
    if (fenceKind === "persona") personaBlocks += 1;
    if (fenceKind === "skill") skillBlocks += 1;
    if (fenceKind === "network") egressBlocks += 1;
    try {
      const parsed = JSON.parse(body);
      if (fenceKind === "memory") {
        const path = typeof parsed?.path === "string" ? parsed.path.trim() : "";
        const content = typeof parsed?.content === "string" ? parsed.content : "";
        // A path is a file name: no control, bidi or tag characters, which
        // would reach terminals and file names as they are (#125 review).
        if (path && content && !memory && !PROPOSAL_UNSAFE_NAME.test(path)) memory = { path, content };
      } else if (fenceKind === "persona") {
        if (!persona) {
          // A field the persona doesn't have (tools, permissions...) is refused, not ignored (#416): the
          // agent then learns it can't grant itself anything that way, and nothing it asked for is
          // quietly half-applied.
          const extra = parsed && typeof parsed === "object" && !Array.isArray(parsed)
            ? Object.keys(parsed as Record<string, unknown>).some((key) => !PERSONA_PROPOSAL_FIELDS.includes(key))
            : false;
          const base = extra ? undefined : parsePersonaProposal(parsed);
          const components = base ? checkPersonaComponentsProposal((parsed as Record<string, unknown>).components) : undefined;
          if (base && components?.ok) {
            persona = base;
            personaComponents = components.components;
          } else if (components && !components.ok) {
            personaProposalError ??= components.error;
          } else if (extra) {
            personaProposalError ??= `it has a field other than ${PERSONA_PROPOSAL_FIELDS.join(", ")}`;
          } else {
            personaProposalError ??= "its id, name, voice, working style or boundaries don't hold up (see their limits)";
          }
        }
      } else if (fenceKind === "network") {
        if (!egress) {
          const read = parseEgressProposal(parsed);
          if (typeof read === "string") egressProposalError ??= read;
          else egress = read;
        }
      } else if (fenceKind === "skill") {
        if (!skill) {
          skill = parseSkillProposal(parsed);
          if (!skill) skillProposalError ??= "its fields don't hold up (an id, a one-line label and a one-line description are needed, within their limits, with no hidden or direction characters)";
        }
      } else {
        const operation = parsed?.operation === "update" ? "update" : parsed?.operation === "create" ? "create" : undefined;
        const resource = typeof parsed?.resource === "string" && parsed.resource.trim() ? parsed.resource.trim() : "event";
        const data = parsed?.data && typeof parsed.data === "object" && !Array.isArray(parsed.data) ? (parsed.data as Record<string, unknown>) : undefined;
        // A resource that isn't a plain name drops the proposal: the card
        // never shows a different resource than the agent proposed (#125 review).
        if (operation && data && !PROPOSAL_UNSAFE_NAME.test(resource)) {
          mutations.push({ connectorId: "calendar", operation, resource, data });
        }
      }
    } catch {
      // malformed proposal blocks are dropped from the reply, never applied;
      // a persona's is said in the reply (#125 review)
      if (fenceKind === "persona" && !persona) personaProposalError ??= unterminated ? "its block never closes, and what follows the fence isn't valid JSON" : "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "skill" && !skill) skillProposalError ??= "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "network" && !egress) egressProposalError ??= "its block isn't valid JSON, or couldn't be read";
    }
  }
  return {
    // Trimmed as a part is (assistantPartText): a leading indent stays, so an example there stays code (#416 review).
    text: assistantPartText(split.text),
    memory,
    mutations,
    persona,
    personaComponents,
    ...(persona ? { personaBlocksDropped: personaBlocks - 1 } : { personaProposalError }),
    skill,
    ...(skill ? { skillBlocksDropped: skillBlocks - 1 } : skillBlocks ? { skillProposalError } : {}),
    egress,
    ...(egress ? { egressBlocksDropped: egressBlocks - 1 } : egressBlocks ? { egressProposalError } : {}),
  };
}

/** The reply, then any notes about dropped proposals, apart from it by a blank line. */
function withNotes(text: string, notes: string): string {
  return notes ? (text ? `${text}\n\n${notes}` : notes) : text;
}

/** Back-compat single-memory-proposal shape (issue #21 callers/tests). */
export function extractMemoryProposal(replyText: string): { text: string; proposal?: MemoryWritePayload } {
  const extracted = extractActionProposals(replyText);
  return { text: extracted.text, proposal: extracted.memory };
}

/**
 * Strip proposal blocks from a string WITHOUT proposing; no-op (identity)
 * when none present. The same blocks the text path finds (#105 review), so
 * structured content and text never disagree.
 */
export function stripProposalFences(text: string): string {
  const split = splitProposalBlocks(text);
  return split.blocks.length === 0 ? text : assistantPartText(split.text);
}

/**
 * Deep strip-only pass over an arbitrary content value (Slate's #22 QA
 * finding): providers may return structured/opaque `content` alongside
 * `text`, and transcript/context/auto-compact/webchat paths can read it — so
 * a fence stripped from `text` must not survive in `content`. Walks plain
 * JSON-ish data (strings, arrays, objects) and strips fences from every
 * string; never proposes (proposing is text-path-only, keeping it
 * single-source).
 */
export function stripActionProposalsDeep(value: unknown): unknown {
  if (typeof value === "string") return stripProposalFences(value);
  if (Array.isArray(value)) return value.map((entry) => stripActionProposalsDeep(entry));
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value as Record<string, unknown>).map(([key, entry]) => [key, stripActionProposalsDeep(entry)]));
  }
  return value;
}

/**
 * The single shared proposal-discipline step (issues #21/#22), called by BOTH
 * assistant-reply finalization sites (core chat turn AND the Gateway's
 * configured-route path): extract proposal blocks from the reply, persist
 * them as pending ProposedActions, append approval_proposed audit events, and
 * return the stripped reply text. Nothing consequential executes here — apply
 * happens only via an explicit approve.
 */
export function applyActionProposalDiscipline(params: {
  replyText: string;
  /** Provider `content` payload persisted alongside text — deep-stripped of fences (never proposed from). */
  content?: unknown;
  sessionKey?: string;
  agentId?: string;
  /** Where the reply came from (e.g. "chat", "gateway", "connector:email"). */
  origin: string;
  source?: TranscriptSource;
  runId?: string;
  store?: ApprovalStore;
  /**
   * Whether this turn may propose a persona (#105): the owner's turns only.
   * Otherwise a persona block is stripped and dropped.
   */
  allowPersona?: boolean;
  /**
   * Skill proposals are the owner's (#104): an installed skill joins the
   * owner's prompt, so a reply to anyone else never proposes one. The block is
   * still stripped from the reply.
   */
  allowSkill?: boolean;
  /**
   * Network proposals (#220) are the owner's, on a turn whose tools run in the sandbox: approving
   * one lets the sandbox reach a domain. Any other reply never proposes one; the block is still
   * stripped from it.
   */
  allowNetwork?: boolean;
  /** The domains the sandbox may already reach (`sandbox.egress.allow`), so one already there isn't proposed again. */
  egressAllowed?: () => readonly string[];
  /**
   * What this install has (#160): a persona proposal that names anything else
   * is dropped in the turn, and the reply says which id, so the agent can
   * propose again rather than leave a card that can only be rejected.
   */
  componentCatalog?: () => PersonaComponentCatalog | undefined;
  /** The reply is every part a streamed turn wrote: see `extractActionProposals`. */
  repeatedBlocksOnce?: boolean;
  /**
   * A line the reply ends with when this turn put something up for approval:
   * where to decide it. Said by the caller's surface, not left to the model,
   * so it is there whatever the model wrote, and only when a proposal was
   * recorded. A surface that can't open the link says it without one
   * (`TERMINAL_APPROVALS_NOTE`, `CONNECTOR_APPROVALS_NOTE`). Off the Console,
   * only on the owner's turns: the caller leaves it out for anyone else.
   */
  approvalsNote?: string;
  /**
   * One line per persona proposal refused, or recorded with ids left out (#416): the reason code,
   * the persona's id when it parsed, and the runtime's reason. Nothing else from the proposal. The
   * gateway writes it to its log, so a refusal is never silent there.
   */
  logProposal?: (line: string) => void;
}): { text: string; content: unknown; events: TranscriptEntry[]; proposals: ProposedAction[] } {
  const proposed = extractActionProposals(params.replyText, { repeatedBlocksOnce: params.repeatedBlocksOnce === true });
  // The notes below are the runtime's, said from this turn's state. A copy the model wrote itself
  // (read from an earlier reply that ended with one) is taken out first, so the reply never says a
  // proposal is waiting, or wasn't saved, when this turn didn't do that (#307).
  const extracted = { ...proposed, text: assistantPartText(stripGatewayNotes(proposed.text)) };
  // Sanitize content always: proposals may exist in content even when text
  // is already clean (diverging shapes), and a ~~~ or bare-fence block has
  // no "```mindstone-" to probe for (#105 review).
  const content = params.content !== undefined ? stripActionProposalsDeep(params.content) : params.content;
  // At most a few persona proposals wait at once: the instruction is on every
  // owner turn, so an agent that keeps proposing can't flood Approvals.
  const store = params.store ?? new ApprovalStore();
  const pending = store.pending();
  const mine = (action: ProposedAction) => (action.agentId ?? "default") === (params.agentId ?? "default");
  // A component card counts only while its persona card is still live: one
  // left under a rejected persona can't be approved and is rejected when
  // tried, so it doesn't hold a place (#125 review).
  const liveComponent = (action: ProposedAction) => {
    if (!action.parentApprovalId) return false;
    const parent = store.get(action.parentApprovalId);
    return parent !== undefined && parent.status !== "rejected";
  };
  const pendingPersonas = pending.filter((action) => action.kind === "persona_create" && mine(action)).length;
  // Only component cards count toward the component caps: a plain skill
  // proposal (#104) never does (#125 review).
  const pendingComponents = (kind: ProposedActionKind) => pending.filter((action) => action.kind === kind && mine(action) && liveComponent(action)).length;
  const parsedComponents = extracted.personaComponents;
  const overCap = (count: number, kind: ProposedActionKind) => count > 0 && count + pendingComponents(kind) > MAX_PENDING_COMPONENTS;
  // A persona proposal and each of its new components wait on their own
  // cards; if any kind it brings is at its cap, the whole proposal is dropped (#125).
  const capped = Boolean(params.allowPersona && extracted.persona) && (
    pendingPersonas >= MAX_PENDING_PERSONAS
    || overCap(parsedComponents?.skills.length ?? 0, "skill_install")
    || overCap(parsedComponents?.workflows.length ?? 0, "workflow_create")
    || overCap(parsedComponents?.knowledgebases.length ?? 0, "persona_kb_create")
  );
  const catalog = params.allowPersona && !capped && extracted.persona && parsedComponents ? params.componentCatalog?.() : undefined;
  // Listed ids this install doesn't have are left out and said (#416); only what narrows is lenient.
  const narrowed = catalog && parsedComponents ? narrowPersonaComponents(parsedComponents, catalog) : undefined;
  const unknownComponent = narrowed && !narrowed.ok ? narrowed.error : undefined;
  const components = narrowed?.ok ? narrowed.components : parsedComponents;
  const droppedComponents = narrowed?.ok ? narrowed.dropped : [];
  const persona = params.allowPersona && !capped && !unknownComponent ? extracted.persona : undefined;
  // A separate skill proposal with the id of a skill the persona brings is
  // dropped: approving one would replace what was reviewed on the other (#125 review).
  const skillClash = Boolean(persona && extracted.skill && components?.skills.some((item) => item.id === extracted.skill!.id));
  const skill = params.allowSkill && !skillClash ? extracted.skill : undefined;
  // A network proposal (#220): dropped, and said, when the domain is already allowed, is already
  // waiting, or too many are waiting. An allow-list entry is matched as the proxy matches it.
  const egressWanted = params.allowNetwork ? extracted.egress : undefined;
  const egressAllowedNow = (domain: string) => (params.egressAllowed?.() ?? []).some((entry) => entry === domain || (entry.startsWith("*.") && domain.endsWith(entry.slice(1))));
  const pendingEgress = pending.filter((action) => action.kind === "sandbox_egress" && mine(action));
  const egressDrop = !egressWanted
    ? undefined
    : egressAllowedNow(egressWanted.domain)
      ? `the sandbox can already reach ${egressWanted.domain}`
      : pendingEgress.some((action) => action.egress?.domain === egressWanted.domain)
        ? `${egressWanted.domain} is already waiting for the owner's approval`
        : pendingEgress.length >= SANDBOX_EGRESS_PROPOSAL_LIMITS.pending
          ? "too many network proposals are already waiting on the Approvals page; approve or reject those first"
          : undefined;
  const egress = egressWanted && !egressDrop ? egressWanted : undefined;
  // A dropped proposal is said, not swallowed: the owner reads why in the reply.
  const refused = params.allowPersona
    ? extracted.personaProposalError ?? (unknownComponent ? (/; list the /.test(unknownComponent) ? unknownComponent : `${unknownComponent}; list only the ids your instructions give for this install, or leave the list out`) : undefined)
    : undefined;
  const droppedText = persona && droppedComponents.length ? describeDroppedComponents(droppedComponents) : "";
  const extraBlocks = persona ? extracted.personaBlocksDropped ?? 0 : 0;
  const cappedNote = [
    capped
      ? PERSONA_CAPPED_NOTE
      : refused
        ? `${PERSONA_REFUSED_NOTE_START}${refused}.)`
        : "",
    droppedText ? `${PERSONA_DROPPED_NOTE_START}${droppedText}.)` : "",
    extraBlocks > 0 ? extraPersonaBlocksNote(extraBlocks) : "",
    skillClash && params.allowSkill ? ((extracted.skillBlocksDropped ?? 0) > 0 ? SKILL_CLASH_EXTRA_NOTE : SKILL_CLASH_NOTE) : "",
    params.allowSkill && extracted.skillProposalError ? `${SKILL_REFUSED_NOTE_START}${extracted.skillProposalError}.)` : "",
    params.allowSkill && !skillClash && (extracted.skillBlocksDropped ?? 0) > 0 ? extraSkillBlocksNote(extracted.skillBlocksDropped!) : "",
    egressDrop ? `${NETWORK_DROPPED_NOTE_START}${egressDrop}.)` : "",
    params.allowNetwork && extracted.egressProposalError ? `${NETWORK_REFUSED_NOTE_START}${extracted.egressProposalError}.)` : "",
    params.allowNetwork && (extracted.egressBlocksDropped ?? 0) > 0 ? extraNetworkBlocksNote(extracted.egressBlocksDropped!) : "",
  ].filter(Boolean).join("\n\n");
  // Every drop is in the transcript too, not only in the reply (#125 review).
  const drops: Array<{ reason: string; text: string }> = [
    ...(capped ? [{ reason: "too_many_pending", text: "persona proposal dropped: too many proposals already pending" }] : []),
    ...(!capped && refused ? [{ reason: "invalid_proposal", text: `persona proposal dropped: ${refused}` }] : []),
    ...(droppedText ? [{ reason: "components_dropped", text: `persona proposal recorded without: ${droppedText}` }] : []),
    ...(extraBlocks > 0 ? [{ reason: "extra_persona_blocks", text: `${extraBlocks} other persona block(s) dropped: one per reply` }] : []),
    ...(skillClash && params.allowSkill ? [{ reason: "skill_id_clash", text: "skill proposal dropped: the persona brings a skill with the same id" }] : []),
    ...(params.allowSkill && extracted.skillProposalError ? [{ reason: "invalid_skill_proposal", text: `skill proposal dropped: ${extracted.skillProposalError}` }] : []),
    ...(params.allowSkill && (extracted.skillBlocksDropped ?? 0) > 0 ? [{ reason: "extra_skill_blocks", text: `${extracted.skillBlocksDropped} other skill block(s) dropped: one per reply` }] : []),
    ...(egressDrop ? [{ reason: "network_not_needed_or_capped", text: `network proposal dropped: ${egressDrop}` }] : []),
    ...(params.allowNetwork && extracted.egressProposalError ? [{ reason: "invalid_network_proposal", text: `network proposal dropped: ${extracted.egressProposalError}` }] : []),
    ...(params.allowNetwork && (extracted.egressBlocksDropped ?? 0) > 0 ? [{ reason: "extra_network_blocks", text: `${extracted.egressBlocksDropped} other network block(s) dropped: one per reply` }] : []),
  ];
  for (const drop of drops) {
    if (/network|skill/.test(drop.reason)) continue;
    // The reason code, the persona's id and where it came from: the reason itself is in the transcript.
    const id = extracted.persona?.id;
    const what = drop.reason === "components_dropped" ? "recorded with listed ids left out" : drop.reason === "extra_persona_blocks" ? "other blocks dropped" : "refused";
    params.logProposal?.(`[mindstone] persona proposal ${what} (${drop.reason}${id ? `, persona ${id}` : ""}, ${params.origin})`);
  }
  const cappedEvents = params.sessionKey
    ? drops.map((drop) => appendTranscriptEntry({
        sessionKey: params.sessionKey!,
        agentId: params.agentId ?? "default",
        role: "event",
        text: drop.text,
        source: params.source,
        runId: params.runId,
        metadata: { event: drop.reason === "components_dropped" ? "persona_proposal_narrowed" : /network/.test(drop.reason) ? "network_proposal_dropped" : /skill/.test(drop.reason) ? "skill_proposal_dropped" : "persona_proposal_dropped", reason: drop.reason, origin: params.origin },
      }))
    : [];
  if (!extracted.memory && !extracted.mutations.length && !persona && !skill && !egress) {
    return { text: withNotes(extracted.text, cappedNote), content, events: cappedEvents, proposals: [] };
  }
  const approvals = store;
  const personaCard = persona
    ? approvals.propose({
        kind: "persona_create" as const,
        connectorId: params.origin,
        sessionKey: params.sessionKey,
        agentId: params.agentId,
        createdAt: new Date().toISOString(),
        summary: `persona proposal from ${params.origin}: ${persona.name} (${persona.id})${droppedText ? `; dropped: ${droppedText}` : ""}`,
        persona,
        ...(components ? { components: components.listed } : {}),
        ...(droppedComponents.length ? { componentsDropped: droppedComponents } : {}),
      })
    : undefined;
  // Each new component on its own card, linked to the persona's (#125).
  const componentCards: ProposedAction[] = personaCard && persona && components
    ? [
        ...components.skills.map((component) => approvals.propose({
          kind: "skill_install" as const,
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          summary: `install skill ${component.id} for persona ${persona.id}: ${component.label}`,
          skill: component,
          parentApprovalId: personaCard.id,
        })),
        ...components.workflows.map((component) => approvals.propose({
          kind: "workflow_create" as const,
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          summary: `workflow ${component.id} for persona ${persona.id} (${component.definition.steps.length} step(s))`,
          workflow: { id: component.id, personaId: persona.id, definition: component.definition },
          parentApprovalId: personaCard.id,
        })),
        ...components.knowledgebases.map((component) => approvals.propose({
          kind: "persona_kb_create" as const,
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          summary: `private knowledge base ${component.id} for persona ${persona.id} (${component.sources.length} source(s))`,
          knowledgebase: { personaId: persona.id, ...component },
          parentApprovalId: personaCard.id,
        })),
      ]
    : [];
  const proposals: ProposedAction[] = [
    ...(extracted.memory
      ? [approvals.propose({
          kind: "memory_write" as const,
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          summary: `memory write proposal from ${params.origin}: ${extracted.memory.path}`,
          memory: extracted.memory,
        })]
      : []),
    ...(personaCard ? [personaCard, ...componentCards] : []),
    ...(skill
      ? [approvals.propose({
          kind: "skill_install" as const,
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          summary: `install skill ${skill.id}: ${skill.label}`,
          skill,
        })]
      : []),
    ...(egress
      ? [approvals.propose({
          kind: "sandbox_egress" as const,
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          // The reason is the model's text: it is on the card's detail, labelled as the agent's, and
          // never in the summary, which the list, the audit and the transcript events carry.
          summary: egressCardSentence(egress.domain),
          egress,
        })]
      : []),
    ...extracted.mutations.map((mutation) =>
      approvals.propose({
        kind: "connector_mutation" as const,
        connectorId: mutation.connectorId,
        sessionKey: params.sessionKey,
        agentId: params.agentId,
        createdAt: new Date().toISOString(),
        summary: `${mutation.operation} ${mutation.resource} via ${mutation.connectorId}: ${summaryText(JSON.stringify(mutation.data).slice(0, 80))}`,
        mutation,
      }),
    ),
  ];
  const events = params.sessionKey
    ? proposals.map((proposal) =>
        appendTranscriptEntry({
          sessionKey: params.sessionKey!,
          agentId: params.agentId ?? "default",
          role: "event",
          text: `approval proposed: ${proposal.kind} ${proposal.id} (${proposal.summary})`,
          source: params.source,
          runId: params.runId,
          metadata: { event: "approval_proposed", approvalId: proposal.id, kind: proposal.kind, origin: params.origin, ...(proposal.egress ? { domain: proposal.egress.domain } : {}) },
        }),
      )
    : [];
  const said = withNotes(extracted.text, cappedNote);
  return { text: proposals.length > 0 && params.approvalsNote ? withNotes(said, params.approvalsNote) : said, content, events: [...cappedEvents, ...events], proposals };
}

/**
 * Sanitize a memory-proposal path on APPLY (not on propose — the record keeps
 * what the model asked for, the apply step constrains it): relative, no
 * traversal, markdown extension enforced.
 */
export function sanitizeMemoryProposalPath(path: string): string | undefined {
  const cleaned = path.replace(/\\/g, "/").replace(/^\/+/, "").trim();
  // Also checked here, at approve time, for a card proposed before names were checked (#125 review).
  if (!cleaned || cleaned.includes("..") || PROPOSAL_UNSAFE_NAME.test(cleaned)) return undefined;
  const withExt = cleaned.endsWith(".md") ? cleaned : `${cleaned}.md`;
  return withExt;
}
