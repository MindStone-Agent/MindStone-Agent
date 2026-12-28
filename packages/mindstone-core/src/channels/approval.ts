import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomUUID } from "node:crypto";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { appendTranscriptEntry, type TranscriptEntry, type TranscriptSource } from "../transcript/index.js";
import { ANY_PROPOSAL_NAME, lastLineBreak, PROPOSAL_KIND_NAMES, readableEnd, type Settle, splitProposalBlocks, STREAM_SETTLE_TRY_LIMIT, STREAM_UNSETTLED_LIMIT, stripTrailingOpeners, trimEndOf } from "./proposal-blocks.js";

/** The stream's limits (#416 review), for the gateway's docs and the smokes. */
export { CLASSIFY_LIMIT, RESHAPE_LIMIT, RESHAPE_LIMIT_NOTE, splitProposalBlocks, STREAM_UNSETTLED_LIMIT, UNREAD_PROPOSAL_NOTE } from "./proposal-blocks.js";
import type { ConnectorOutboundMessage } from "./connector.js";
import { withFileLock } from "./file-lock.js";
import {
  extraNetworkBlocksNote,
  extraPersonaBlocksNote,
  extraRenameBlocksNote,
  extraSkillBlocksNote,
  NETWORK_DROPPED_NOTE_START,
  NETWORK_REFUSED_NOTE_START,
  PERSONA_CAPPED_NOTE,
  PERSONA_DROPPED_NOTE_START,
  PERSONA_REFUSED_NOTE_START,
  PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE,
  PROPOSALS_NOT_FROM_THIS_CHAT_NOTE,
  RENAME_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE,
  RENAME_REFUSED_NOTE_START,
  RENAME_WAITING_NOTE,
  SKILL_CLASH_EXTRA_NOTE,
  SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE,
  SKILL_CLASH_NOTE,
  SKILL_REFUSED_NOTE_START,
  stripGatewayNotes,
} from "./gateway-notes.js";
import { parsePersonaProposal, PERSONA_TEXT_INVISIBLE, STACKED_MARKS, type PersonaComponentCatalog, type PersonaProposalPayload } from "../persona/create.js";
import { validateWorkflowDefinition, WORKFLOW_ID, type WorkflowDefinitionInput } from "../workflow/validate.js";
import { builtinMindStoneSkills } from "../skills/artifacts.js";
import { egressCardSentence, egressProposalRefusal, normalEgressHost } from "../security/egress-allow.js";
import { MAX_PENDING_RENAMES, parseAgentRenameProposal, type AgentRenamePayload } from "./agent-rename.js";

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
  | "sandbox_egress"
  | "agent_rename";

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
  /**
   * A User agent's proposal (#391, design §4.1 row 19): its owner's key. Only that owner may see or decide it; an Admin
   * route, the CLI and anyone else get "no proposed action matches". Absent: the install's (the Admin's) proposal.
   */
  ownerKey?: string;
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
  /** agent_rename: the agent's own name change, proposed from its owner's chat (#543). */
  rename?: AgentRenamePayload;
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
  /**
   * Where the decision was made, when not the Console or the CLI (#786): "teams" for a Teams approval card. decidedBy
   * is the person either way (`console:<userId>`).
   */
  decidedVia?: "teams";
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
      // Every record has the time it was proposed (the gateway reads which ones a turn recorded).
      const record: ProposedAction = { ...action, createdAt: action.createdAt ?? new Date().toISOString(), id: randomUUID(), status: "pending" };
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

  get(id: string, visible?: (action: ProposedAction) => boolean): ProposedAction | undefined {
    // Full ids match exactly; short prefixes (>= 8 chars) match uniquely. With `visible` (#391), only the actions the
    // caller may see are matched, so a hidden one never makes a prefix ambiguous or answers for an id.
    const actions = visible ? this.#read().actions.filter(visible) : this.#read().actions;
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
      decidedVia?: "teams";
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
    if (decision.decidedVia) target.decidedVia = decision.decidedVia;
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
    delete target.decidedVia;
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
/** `instructionsMax`: a skill read from a folder by the CLI (#403, skills/code.ts) takes a longer SKILL.md; everything else keeps 16,000. */
export function parseSkillProposal(parsed: unknown, options: { instructionsMax?: number } = {}): SkillInstallPayload | undefined {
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
  const instructions = record.instructions === undefined ? undefined : boundedText(record.instructions, options.instructionsMax ?? SKILL_PROPOSAL_LIMITS.instructions);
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

/**
 * What happened to the skill proposal in the agent's last reply (#448), for its next owner turn, as a line for its
 * skill instructions: refused, with the runtime's reason, and to fix it and propose again. As for a persona
 * (`lastPersonaProposalFeedback`), the note at the end of that reply was the owner's and the model never reads it,
 * so without this the agent can't learn why its skill wasn't saved. The reason is the runtime's own wording, from
 * its `skill_proposal_dropped` event (reason `invalid_skill_proposal`): fixed text, nothing the model wrote.
 */
export function lastSkillProposalFeedback(entries: readonly TranscriptEntry[]): string | undefined {
  let index = entries.length - 1;
  while (index >= 0 && entries[index]!.role !== "assistant") index -= 1;
  if (index < 0) return undefined;
  const refused: string[] = [];
  for (let at = index - 1; at >= 0 && entries[at]!.role !== "user" && entries[at]!.role !== "assistant"; at -= 1) {
    const entry = entries[at]!;
    if (entry.role !== "event" || !entry.text) continue;
    if (entry.metadata?.event === "skill_proposal_dropped" && entry.metadata?.reason === "invalid_skill_proposal") refused.unshift(entry.text);
  }
  if (!refused.length) return undefined;
  return `The skill proposal in your last reply wasn't saved. The runtime recorded: ${refused.join("; ")}. If the owner still wants that skill, fix it and propose it again.`;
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

/**
 * A proposal fence opened on a line, with its JSON after it: the stream holds the line from it on (from the
 * spaces before it). It starts only where a run of spaces starts and reads a fence run only from its start
 * (the lookbehinds), so it is linear on long runs of either (#416 review; `smoke:persona-proposal-perf` times every pattern here).
 */
const PARTIAL_OPENER_WITH_BODY = /(?<![ \t])[ \t]*(?<![`~])(?:`{3,}|~{3,})[ \t]*(?:[A-Za-z0-9_+-]+[ \t]+)?mindstone-(?:memory|calendar|persona|skill|network|name)-proposal[ \t]*\{/i;
/**
 * Whether what follows the last fence run of a partial line may still become a proposal name: spaces, then
 * at most a language word and the start of a name. Split into words, not one pattern: the pattern it
 * replaces was quadratic on long runs of spaces (#416 review).
 */
function mayStillNameProposal(tail: string): boolean {
  const words = trimEndOf(tail, " \t\r").split(/[ \t]+/).filter(Boolean);
  if (words.length === 0) return true;
  if (words.length > 2 || !/^[A-Za-z0-9_+-]{1,40}$/.test(words[0]!)) return false;
  return words.length === 1 || /^[A-Za-z-]{1,40}$/.test(words[1]!);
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
  return text.trim() ? partStart(text).trimEnd() : "";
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
 * The longest line still being written that the stream shows as it arrives (PM ruling, round 8). A longer one
 * is held until its line break, then read with the complete lines, so a push never works on more of an open
 * line than this. Chosen from measurement: the longest single line in the replies we have is 1,440 characters
 * (the ticket's reply: a whole persona proposal on one line), and the eval sets' longest is 1,416; 8,000 is
 * over five times that.
 */
export const OPEN_LINE_LIMIT = 8_000;

/**
 * What may be shown of the line the model is still writing (#209, #416): a line that may yet open a
 * fence is held whole (indented, or after a byte-order mark, too); a proposal fence opened on it with
 * its JSON after it holds the line from the fence on; otherwise a tail that may yet open a proposal
 * fence is held.
 */
function shownOfPartialLine(partial: string): string {
  if (/^[ \t\uFEFF]*(?:[`~]|$)/.test(partial)) return "";
  // A bare list marker (digits too: they may be one), or one followed by a fence character: a block may follow, and a block that is the item's
  // whole text takes the marker with it (#416 review P15), so the line waits until it has other text.
  if (/^[ \t\uFEFF]*(?:[-*+]|\d{1,9}[.)]?)(?:[ \t]+(?:[`~]|$)|$)/.test(partial)) return "";
  // No backtick or tilde: nothing in it can open a fence (and the patterns below are slow on long runs of spaces).
  if (!/[`~]/.test(partial)) return partial;
  const withBody = PARTIAL_OPENER_WITH_BODY.exec(partial);
  // An opener just before this one is part of it ("x ```mindstone-... ```mindstone-... {").
  if (withBody) return trimEndOf(stripTrailingOpeners(partial.slice(0, withBody.index)), " \t");
  // Openers before the one being written may be part of it (a doubled opener): held with it.
  return stripTrailingOpeners(withoutPartialOpener(partial));
}

/**
 * The partial line without a fence it may still be opening at its end: its last run of backticks or
 * tildes, the spaces before it, and what may follow it on the way to a proposal name. Found from the
 * last run, in linear time (the one pattern it replaces was quadratic on long runs, #416 review).
 */
function withoutPartialOpener(partial: string): string {
  const last = Math.max(partial.lastIndexOf("`"), partial.lastIndexOf("~"));
  if (last < 0 || !mayStillNameProposal(partial.slice(last + 1))) return partial;
  let start = last;
  while (start > 0 && partial[start - 1] === partial[last]) start -= 1;
  return trimEndOf(partial.slice(0, start), " \t");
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
/** Unsettled characters a stream may gain, with nothing in them that could change its last read, before it reads them again. */
const REREAD_AFTER = 256;

/**
 * A fence-only line (up to three spaces, then three or more backticks or tildes, then spaces): the only line
 * that can close a proposal fence held open at the top level (round 9). Linear: each try starts at a line's start.
 */
const HELD_FENCE_CLOSER = /(?:^|[\r\n])[ \t]{0,3}(?:`{3,}|~{3,})[ \t]*(?=[\r\n]|$)/;

export class ReplyStreamFilter {
  /** The reply so far, before proposal blocks are taken out. */
  #raw = "";
  /** The complete lines last read, and what `splitProposalBlocks` made of them (stream mode). */
  #readLines = "";
  #readResult: { text: string; held?: boolean; openOrdinaryFence?: boolean; endsWithCut?: boolean } = { text: "" };
  /**
   * The complete lines up to here are settled (#416 review): read once, frozen as `#frozenText`, and only
   * the lines after are read again as more arrive. `#reshapes` counts the frozen text's regions toward
   * RESHAPE_LIMIT.
   */
  #frozenEnd = 0;
  /** The frozen lines' last characters, to check the complete lines still start with them. */
  #frozenTail = "";
  #frozenText = "";
  #reshapes = 0;
  /** The reply passed a stream limit: nothing more is shown until it ends, and then the stored reply is. */
  #capped = false;
  /** With no fence name in the unsettled lines, the length they reach before they are read to settle again. */
  #nextFreezeTry = 0;
  /** `readableEnd` of the complete lines when they were `#readableOf` long. */
  #readable: number | undefined;
  #readableOf = 0;
  /** The last full read of unsettled lines that didn't settle: its frozen end, how long those lines were, and its result. */
  #lastRead: { frozenEnd: number; length: number; result: { text: string; held?: boolean; openOrdinaryFence?: boolean; endsWithCut?: boolean } } | undefined;
  /**
   * The last read held on a proposal fence open to the end at the top level (#416 review S2-1): only a line with
   * a fence character can close it, so the read stands while the lines since have none.
   */
  #lastHeld: { frozenEnd: number; length: number; result: { text: string; held?: boolean; openOrdinaryFence?: boolean; endsWithCut?: boolean } } | undefined;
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
        const body = incoming.trimEnd();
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
    this.#raw = this.#raw.trimEnd();
    // The trim may have rewritten the open line's end: it is looked at again from its start.
    this.#resetOpenLine();
    if (!options.failed) this.#finishedChars = this.#raw.length;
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
    return assistantPartText(this.#shown.slice(finished.length));
  }

  /** The reply so far, before proposal blocks are taken out: parts trimmed, an empty line between. */
  get raw(): string {
    return this.#raw.trimEnd();
  }

  #show(candidate: string): string {
    // Never take back what was shown: a candidate that isn't a continuation shows nothing new.
    if (candidate.length <= this.#shown.length || !candidate.startsWith(this.#shown)) return "";
    const more = candidate.slice(this.#shown.length);
    this.#shown = candidate;
    return more;
  }

  /**
   * What may be shown of the reply so far (#416 review): the complete lines read the way the stored reply
   * is read (`splitProposalBlocks`, in stream mode, so a block later lines could still change is held),
   * then the line still being written: held when it may open a proposal fence, shown as written inside an
   * ordinary fence. Trimmed as the stored reply is (assistantPartText), so what is shown is its start.
   */
  #candidate(): string {
    const raw = this.#raw.trimEnd();
    // A line break as CommonMark reads one (a lone carriage return counts), as the classifier does. The
    // complete lines end before the whole break (a CRLF's CR too), and the break is put back as written.
    const lastBreak = lastLineBreak(raw);
    const crlf = lastBreak > 0 && raw[lastBreak] === "\n" && raw[lastBreak - 1] === "\r";
    const completeEnd = lastBreak < 0 ? 0 : crlf ? lastBreak - 1 : lastBreak;
    const complete = raw.slice(0, completeEnd);
    const separator = lastBreak < 0 ? "" : raw.slice(completeEnd, lastBreak + 1);
    const partial = raw.slice(lastBreak + 1);
    if (complete !== this.#readLines) {
      this.#readLines = complete;
      this.#readResult = this.#read(complete);
    }
    const read = this.#readResult;
    // A line still being written past OPEN_LINE_LIMIT is held whole until it ends (PM ruling, round 8): what
    // a push does with it stays bounded, however long one line grows. The complete line is read as usual.
    const partialShown = read.held || partial.length > OPEN_LINE_LIMIT ? "" : read.openOrdinaryFence ? partial : shownOfPartialLine(partial);
    // After a block cut with its lines (at the end of the complete lines), the line break after it goes with it.
    // The line right after a block cut at the end of the complete lines waits until it is complete: it decides
    // the break the cut leaves (listGoesOn, #416 review S2-2).
    const text = lastBreak >= 0 ? (read.held ? read.text : read.endsWithCut ? read.text : `${read.text}${separator}${partialShown}`) : partialShown;
    // A note the runtime adds is never shown as the model writes it: the stored reply has the
    // runtime's own notes only (#307). A last paragraph that may still become one is held until
    // a blank line or the end of the reply decides it.
    return assistantPartText(stripGatewayNotes(assistantPartText(text), { holdOpenTail: !/\n[ \t\r]*\n/.test(this.#raw.slice(this.#raw.trimEnd().length)) }));
  }

  /**
   * The complete lines read: the frozen text, then the lines after it, read in stream mode only when
   * they hold a proposal fence name (else they show as written). Where a read settles, the frozen text
   * moves up to there. Past STREAM_UNSETTLED_LIMIT of unsettled text with a fence name, READ_RESHAPES
   * with no settled line, RESHAPE_LIMIT, or `readableEnd`, the stream holds: what was shown stays, and
   * the rest shows when the reply ends (`finish`), as stored.
   */
  #read(complete: string): { text: string; held?: boolean; openOrdinaryFence?: boolean; endsWithCut?: boolean } {
    // The complete lines only grow (#raw is only added to, and its trimmed form keeps its start). Should
    // they ever not start with the frozen lines, they are read again from the start.
    if (complete.length < this.#frozenEnd || !complete.startsWith(this.#frozenTail, this.#frozenEnd - this.#frozenTail.length)) {
      this.#frozenEnd = 0;
      this.#frozenTail = "";
      this.#frozenText = "";
      this.#reshapes = 0;
      this.#capped = false;
      this.#nextFreezeTry = 0;
      this.#readable = undefined;
      this.#readableOf = 0;
      this.#lastRead = undefined;
      this.#lastHeld = undefined;
    }
    if (this.#capped) return { text: this.#frozenText, held: true };
    // Proposals are read only up to `readableEnd` (as in the stored reply); a fence name after it, and the
    // stored reply is read fail safe from where this stream stops.
    // The readable end only moves with the text until a limit fixes it; earlier lines aren't scanned again.
    if (this.#readable === undefined || this.#readable >= this.#readableOf) {
      this.#readable = readableEnd(complete, this.#readableOf);
      this.#readableOf = complete.length;
    }
    const end = Math.max(Math.min(this.#readable, complete.length), this.#frozenEnd);
    const tail = complete.slice(end);
    if (ANY_PROPOSAL_NAME.test(tail)) return this.#hold();
    for (let pass = 0; pass < 3; pass += 1) {
      const rest = complete.slice(this.#frozenEnd, end);
      if (!ANY_PROPOSAL_NAME.test(rest)) {
        // No fence name: nothing to take out, and nothing parsed (#416 review). A last line that is only a
        // fence waits for the next line (it may open a block whose kind is on that line, D3). Now and then
        // the lines are read anyway so the stream can settle before a name arrives, on a geometric schedule
        // (the parsing over a stretch stays under twice its length), up to STREAM_SETTLE_TRY_LIMIT (the most
        // a push parses): a long code block or quote no longer stops the stream settling after it.
        const last = lineStartOf(rest, rest.length);
        if (rest.length >= this.#nextFreezeTry && rest.length <= STREAM_SETTLE_TRY_LIMIT + 1_000 && rest.trim()) {
          // Geometric, its last try at STREAM_SETTLE_TRY_LIMIT (or the line that passes it, up to 1,000
          // characters more), then none (#416 review: doubling from about 8,400 skipped past the limit, so the
          // last try came at 8,400, not 12,000).
          this.#nextFreezeTry = rest.length >= STREAM_SETTLE_TRY_LIMIT ? Infinity : Math.min(Math.max(rest.length + 1_000, rest.length * 2), STREAM_SETTLE_TRY_LIMIT);
          const read = splitProposalBlocks(rest, { stream: true, reshapesBefore: this.#reshapes });
          if (read.settle) this.#freeze(read.settle, complete);
        }
        const shown = `${this.#frozenText}${complete.slice(this.#frozenEnd, end)}`;
        if (end === complete.length && /^[ \t]*(?:`{3,}|~{3,})[ \t]*$/.test(rest.slice(last))) return { text: shown.slice(0, shown.length - (rest.length - last)), held: true };
        return { text: `${shown}${tail}` };
      }
      // A fence name in more unsettled text than a read may parse: held until the reply ends, after one last
      // try to settle within STREAM_SETTLE_TRY_LIMIT (#416 review S2-5: a long code block that ended after the
      // last scheduled try, then a block, held everything after it).
      if (rest.length > STREAM_UNSETTLED_LIMIT) {
        if (rest.length <= STREAM_SETTLE_TRY_LIMIT + 1_000) {
          const read = splitProposalBlocks(rest, { stream: true, reshapesBefore: this.#reshapes });
          if (read.settle) {
            this.#freeze(read.settle, complete);
            continue;
          }
        }
        return this.#hold();
      }
      // The last read decided everything in its lines, and the lines since can't change it: no fence
      // character (no code block opens or closes), brace or fence name in them, no line at the margin
      // (where a line could settle) and no setext underline. Its text stands with those lines after it,
      // without a parse, until the unsettled lines grow by REREAD_AFTER (#416: blocks over a long sub-list
      // were parsed again on every line). A full read then checks it; the fuzz compares stream and stored.
      const last = this.#lastRead;
      if (last && end === complete.length && last.frozenEnd === this.#frozenEnd && rest.length >= last.length && rest.length - last.length < REREAD_AFTER) {
        const added = rest.slice(last.length);
        if (!/[`~{]|(?:^|[\r\n])(?:[^ \t\r\n]|[ \t]*(?:=+|-+)[ \t]*(?:[\r\n]|$))/.test(added) && !ANY_PROPOSAL_NAME.test(added)) {
          return { ...last.result, text: `${last.result.text}${added}` };
        }
      }
      // A read held on a proposal fence open to the end at the top level stands while the lines since bring no
      // fence-only line (the only line that can close it; while it is open the read holds there whatever the
      // lines inside it say) and no fence name (#416 review: short lines inside an open block parsed the whole
      // stretch again on every line, 133 to 459 times the reply's length; round 9: a backtick on each line did
      // too). `added` is whole lines: the reply's complete lines since the held read, each from its line break.
      const held = this.#lastHeld;
      if (held && end === complete.length && held.frozenEnd === this.#frozenEnd && rest.length >= held.length) {
        const added = rest.slice(held.length);
        if (!HELD_FENCE_CLOSER.test(added) && !ANY_PROPOSAL_NAME.test(added)) return held.result;
      }
      this.#lastHeld = undefined;
      this.#lastRead = undefined;
      const read = splitProposalBlocks(rest, { stream: true, reshapesBefore: this.#reshapes });
      const text = `${this.#frozenText}${read.text}`;
      if (read.capped === "reshape") return this.#hold(text);
      if (read.settle) this.#freeze(read.settle, complete);
      if (read.capped === "read") {
        // Over this read's re-parses: read again from where it settled, or hold until the reply ends.
        if (read.settle) continue;
        return this.#hold(text);
      }
      const after = read.held || end === complete.length ? "" : read.endsWithCut ? tail.replace(/^(?:\r\n|\r|\n)/, "") : tail;
      const result = { text: `${text}${after}`, ...(read.held ? { held: true } : {}), ...(read.openOrdinaryFence ? { openOrdinaryFence: true } : {}), ...(read.endsWithCut && end === complete.length ? { endsWithCut: true } : {}) };
      // A held block or a cut at the end waits on the next line, so only a read with neither is reused.
      if (!read.settle && !read.held && !result.endsWithCut && end === complete.length) this.#lastRead = { frozenEnd: this.#frozenEnd, length: rest.length, result };
      if (!read.settle && read.held && read.heldOpenFence && !read.capped && end === complete.length) this.#lastHeld = { frozenEnd: this.#frozenEnd, length: rest.length, result };
      return result;
    }
    return this.#hold();
  }

  /** Nothing more is shown until the reply ends (`finish` shows the stored reply). */
  #hold(text?: string): { text: string; held: boolean } {
    this.#capped = true;
    return { text: text ?? this.#frozenText, held: true };
  }

  #freeze(settle: Settle, complete: string): void {
    this.#frozenText += settle.text;
    this.#frozenEnd += settle.at;
    this.#frozenTail = complete.slice(Math.max(0, this.#frozenEnd - 256), this.#frozenEnd);
    this.#reshapes = settle.reshapes;
    this.#nextFreezeTry = 0;
  }

  /**
   * The stream is holding back text the model has written (a block not yet decided, or a limit reached):
   * the gateway tells the client after a second (#416 PM ruling), so a hold doesn't look like a stall.
   */
  get holding(): boolean {
    return this.#capped || this.#readResult.held === true;
  }

  /**
   * The reply has proposal text: read as if it ended here (as the stored reply is read), a proposal block is
   * cut out of it, or a fence name in it is read fail safe; a fence name still being written is read as the
   * block it would open. A proposal block is never shown, so a reply stopped there says so
   * (`STOPPED_PROPOSAL_NOTE`): nothing in a stopped reply is put up for approval. A fence name in an example (a
   * quote or a code block, shown or still being written, or inline code in single backticks) is no block and
   * counts for nothing; a triple-backtick span still being written can't be told from a block until it closes.
   * Parses the reply: for a stop, a failure, or a hold's one status, not every push.
   */
  get heldProposalText(): boolean {
    const raw = this.#raw.trimEnd();
    // A fence opener still being written ("```mindstone-ski"), held back: read as the proposal it would open, so
    // the hold's status and a stop's note follow the same rule as a complete opener (an example stays one).
    const opener = this.#unshownOpenerPrefix();
    const read = (text: string) => {
      if (!ANY_PROPOSAL_NAME.test(text)) return false;
      const result = splitProposalBlocks(text);
      return result.spans.length > 0 || result.unread === true;
    };
    return read(raw) || (opener !== undefined && read(`${raw.slice(0, raw.length - opener.length)}${completeProposalName(opener)}`));
  }

  /** The open line ends in a fence and the start of a proposal fence name, not shown: that name start. */
  #unshownOpenerPrefix(): string | undefined {
    this.#trackOpenLine();
    // Only the line's end can hold an opener being written: the last OPENER_TAIL_WINDOW characters are scanned.
    const tail = this.#raw.slice(Math.max(this.#openLineStart, this.#raw.length - OPENER_TAIL_WINDOW)).trimEnd();
    const prefix = partialOpenerTail(tail);
    if (!prefix || completeProposalName(prefix) === undefined) return undefined;
    return this.#openLineShown() ? undefined : prefix;
  }

  /** Where the line still being written starts in #raw, how much of #raw was looked at, and a fence name seen in that line. */
  #openLineStart = 0;
  #openLineScanned = 0;
  #openLineHasName = false;

  /**
   * Keeps the open line's start, and whether a fence name is in it, as #raw grows: only the text added since the
   * last look is scanned (#416's bounded push), with an overlap so a name split across pushes is found. A trim at a
   * segment break shrinks #raw: the open line is then looked at once again from its start.
   */
  #trackOpenLine(): void {
    const raw = this.#raw;
    if (raw.length < this.#openLineScanned) this.#resetOpenLine();
    const from = this.#openLineScanned;
    // A line break as lineStartOf reads one: a line feed, or a carriage return not followed by a line feed (one
    // that ended the last look may be followed by one now, so the scan starts a character back).
    for (let index = raw.length - 1; index >= Math.max(0, from - 1); index -= 1) {
      const char = raw[index];
      if (char === "\n" || (char === "\r" && raw[index + 1] !== "\n")) {
        if (index + 1 !== this.#openLineStart) {
          this.#openLineStart = index + 1;
          this.#openLineHasName = false;
        }
        break;
      }
    }
    if (!this.#openLineHasName) {
      const windowStart = Math.max(this.#openLineStart, from - PROPOSAL_NAME_OVERLAP);
      this.#openLineHasName = ANY_PROPOSAL_NAME.test(raw.slice(windowStart));
    }
    this.#openLineScanned = raw.length;
  }

  /** Looks at the open line again from its start (after #raw was trimmed). */
  #resetOpenLine(): void {
    this.#openLineStart = lineStartOf(this.#raw, this.#raw.length);
    this.#openLineScanned = this.#openLineStart;
    this.#openLineHasName = false;
  }

  /**
   * The open line is shown in full (trimmed, as the shown text is). A line past OPEN_LINE_LIMIT is held whole until
   * it ends, so it isn't; a shorter one is compared, at most OPEN_LINE_LIMIT characters.
   */
  #openLineShown(): boolean {
    const length = this.#raw.length - this.#openLineStart;
    if (length > OPEN_LINE_LIMIT) return false;
    return this.#shown.endsWith(this.#raw.slice(this.#openLineStart).trimEnd());
  }

  /**
   * The line still being written has a proposal fence name in it, or a fence and the start of one, that isn't
   * shown: a block written on its text's line, held back as that line grows. Not a hold of the read
   * (`holding`), but the reply is withholding text all the same; cheap enough for every push (the open line
   * only, scanned linearly).
   */
  get holdingProposalLine(): boolean {
    this.#trackOpenLine();
    if (this.#raw.length === this.#openLineStart) return false;
    // Trimmed as the shown text is (assistantPartText): a shown line that ends in a space is shown, not held.
    return this.#openLineHasName ? !this.#openLineShown() : this.#unshownOpenerPrefix() !== undefined;
  }
}

/**
 * The name at the end of `line` when it follows a fence (``` or ~~~, three or more), with an optional language
 * word between: "```mindstone-ski", "``` mindstone-sk", "```json mindstone-". A scan back from the end, linear in
 * the line (it runs on every push; a pattern here backtracked on a long run of backticks).
 */
function partialOpenerTail(line: string): string | undefined {
  const isNameChar = (c: string) => (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c === "-";
  const isWordChar = (c: string) => isNameChar(c) || (c >= "0" && c <= "9") || c === "_" || c === "+";
  const isSpace = (c: string) => c === " " || c === "\t";
  const fenceEndsAt = (at: number) => {
    const c = line[at - 1];
    if (c !== "`" && c !== "~") return false;
    let run = 0;
    while (at - 1 - run >= 0 && line[at - 1 - run] === c) run += 1;
    return run >= 3;
  };
  let nameStart = line.length;
  while (nameStart > 0 && isNameChar(line[nameStart - 1]!)) nameStart -= 1;
  const name = line.slice(nameStart);
  if (name[0] !== "m" && name[0] !== "M") return undefined;
  let beforeName = nameStart;
  while (beforeName > 0 && isSpace(line[beforeName - 1]!)) beforeName -= 1;
  if (fenceEndsAt(beforeName)) return name;
  if (beforeName === nameStart) return undefined;
  let wordStart = beforeName;
  while (wordStart > 0 && isWordChar(line[wordStart - 1]!)) wordStart -= 1;
  if (wordStart === beforeName) return undefined;
  let beforeWord = wordStart;
  while (beforeWord > 0 && isSpace(line[beforeWord - 1]!)) beforeWord -= 1;
  return fenceEndsAt(beforeWord) ? name : undefined;
}
const PROPOSAL_NAMES = PROPOSAL_KIND_NAMES.map((kind) => `mindstone-${kind}-proposal`);

/**
 * The first proposal fence name that `prefix` starts (any case), or undefined when it starts none. The prefix must
 * be at least MIN_OPENER_PREFIX characters ("mind"): a shorter one ("m", "mi") also starts a common fence language
 * (markdown, mermaid, matlab, mips...), and counts for nothing.
 */
function completeProposalName(prefix: string): string | undefined {
  if (prefix.length < MIN_OPENER_PREFIX) return undefined;
  const lower = prefix.toLowerCase();
  return PROPOSAL_NAMES.find((name) => name.startsWith(lower) && name !== lower);
}
const MIN_OPENER_PREFIX = 4;
/** How much of the open line's end an opener being written can span (a fence, a language word, a name start). */
const OPENER_TAIL_WINDOW = 200;
/** Longer than any proposal fence name, so one split across two pushes is found in the overlap. */
const PROPOSAL_NAME_OVERLAP = 40;

/** Where the line holding `at` starts (a line feed, or a carriage return on its own, ends a line). */
function lineStartOf(text: string, at: number): number {
  for (let index = Math.min(at, text.length) - 1; index >= 0; index -= 1) {
    const char = text[index];
    if (char === "\n" || (char === "\r" && text[index + 1] !== "\n")) return index + 1;
  }
  return 0;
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
  /**
   * The first well-formed name change (#543): only `name`. Never repaired (the name is what the owner approves), so a
   * refused one is never in `refusedBlocks`.
   */
  rename?: { name: string };
  renameBlocksDropped?: number;
  renameProposalError?: string;
  /** A memory block that couldn't be read (no reply note: memory refusals stay silent there, as before; #448 repairs them). */
  memoryProposalError?: string;
  /** A calendar block that couldn't be read (no reply note, as before; #448 repairs it). */
  calendarProposalError?: string;
  /**
   * The first refused block of each kind that has an error above (#448): its index in `splitProposalBlocks`'s
   * blocks, its body, and whether a same-turn repair may correct it. A block refused on purpose (a persona field
   * it doesn't have, a network address or wildcard, a calendar operation other than create or update, a name
   * with characters the card can't show as written) is not repairable: a repair could only change what the
   * agent meant, not how it wrote it.
   */
  refusedBlocks?: RefusedProposalBlock[];
};

/** A refused block, as `refusedBlocks` reports it (#448). */
export type RefusedProposalBlock = { kind: RepairableProposalKind; index: number; body: string; repairable: boolean };

/** The proposal kinds a same-turn repair can correct (#448): every kind applyActionProposalDiscipline records. */
export type RepairableProposalKind = "persona" | "skill" | "network" | "memory" | "calendar";

/** A key as a person reads it (#536 review): NFKC, trimmed, case-folded. */
const foldedKey = (key: string): string => key.normalize("NFKC").trim().toLowerCase();

/**
 * A field the owner approves, as a block wrote it (#448 review), so a block whose JSON can't be parsed is bound as
 * one that can. Structural, not a list of spellings (#536 review):
 * - JSON that parses: the one top-level key that folds (NFKC, trimmed, case-folded) to the field's name. Any such
 *   key that isn't exactly the name (`"Operation"`, `"operation "`), or more than one, is `ambiguous`.
 * - JSON that doesn't: the field's name as a bare word, in any case, must occur exactly once in the whole block,
 *   and that one occurrence must be the double-quoted key `"name":` with a plain string after it. Any other count
 *   or form (unquoted, single-quoted, inside a string or a comment, twice) is `ambiguous`, and so is a block with
 *   a `\u` escape (a name written that way can't be seen). No occurrence at all is `absent`.
 * An `ambiguous` field is never repaired: the block keeps today's note.
 */
export function proposalFieldAsWritten(body: string, field: string): { state: "absent" } | { state: "ambiguous" } | { state: "found"; value: string } {
  let parsed: unknown;
  let readable = true;
  try { parsed = JSON.parse(body); } catch { readable = false; }
  if (readable) {
    const record = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : {};
    const keys = Object.keys(record).filter((key) => foldedKey(key) === field.toLowerCase());
    if (keys.length === 0) return { state: "absent" };
    const value = record[field];
    // One key, and exactly the name: a folded twin (`"operation "`) leaves record[field] unset, so it is ambiguous.
    return keys.length === 1 && typeof value === "string" ? { state: "found", value } : { state: "ambiguous" };
  }
  if (body.includes("\\u")) return { state: "ambiguous" };
  const words = [...body.normalize("NFKC").matchAll(new RegExp(`\\b${field}\\b`, "gi"))];
  if (words.length === 0) return { state: "absent" };
  if (words.length !== 1 || body.normalize("NFKC") !== body) return { state: "ambiguous" };
  const at = words[0]!.index!;
  const match = new RegExp(`^"${field}"\\s*:\\s*("(?:[^"\\\\\r\n]|\\\\.)*")`).exec(body.slice(at - 1));
  if (at === 0 || !match) return { state: "ambiguous" };
  try {
    const value: unknown = JSON.parse(match[1]!);
    return typeof value === "string" ? { state: "found", value } : { state: "ambiguous" };
  } catch {
    return { state: "ambiguous" };
  }
}

/**
 * The fields of a kind the owner approves (#448 review): a repair must leave each as the block wrote it, and a block
 * whose field is refused on purpose isn't sent. `required`: a block without it isn't sent either.
 */
export const PROPOSAL_DECISIVE_FIELDS: Partial<Record<RepairableProposalKind, ReadonlyArray<{ field: string; required?: boolean; refused: (value: string) => boolean }>>> = {
  network: [{ field: "domain", required: true, refused: (value) => value.trim().startsWith("*") || !normalEgressHost(value) || Boolean(egressProposalRefusal(normalEgressHost(value)!)) }],
  calendar: [
    { field: "operation", refused: (value) => value !== "create" && value !== "update" },
    { field: "resource", refused: (value) => PROPOSAL_UNSAFE_NAME.test(value.trim()) },
  ],
  memory: [{ field: "path", refused: (value) => PROPOSAL_UNSAFE_NAME.test(value.trim()) }],
};

/**
 * Whether a refused block's owner-approved fields allow a repair (#448 review), read from its raw text whether its
 * JSON parses or not: each written once as a plain string, and none refused on purpose (a wildcard, an address or
 * a refused name, another calendar operation, a name with hidden characters).
 */
export function decisiveFieldsRepairable(kind: RepairableProposalKind, body: string): boolean {
  return (PROPOSAL_DECISIVE_FIELDS[kind] ?? []).every(({ field, required, refused }) => {
    const read = proposalFieldAsWritten(body, field);
    return read.state === "found" ? !refused(read.value) : read.state === "absent" && !required;
  });
}

/**
 * A network proposal's fields (#220), or why they don't hold up. The domain is normalised the way
 * the egress proxy compares names: an address, a single name or a wildcard is never proposed.
 */
function parseEgressProposal(parsed: unknown): SandboxEgressPayload | { error: string } {
  const record = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : {};
  const raw = typeof record.domain === "string" ? record.domain : "";
  // The domain is what the owner approves: a wildcard, an address, a missing or a refused name is never repaired
  // into some other name (#448: PROPOSAL_DECISIVE_FIELDS decides which refusals may be).
  if (raw.trim().startsWith("*")) return { error: "only an exact domain name can be proposed, not a wildcard" };
  const domain = normalEgressHost(raw);
  if (!domain) return { error: "its domain isn't a domain name (an address, a single name or a name with other characters can't be proposed)" };
  const local = egressProposalRefusal(domain);
  if (local) return { error: local };
  const reason = typeof record.reason === "string" ? record.reason.trim() : "";
  if (!reason || reason.length > SANDBOX_EGRESS_PROPOSAL_LIMITS.reason || /[\r\n]/.test(reason) || PROPOSAL_UNSAFE_NAME.test(reason) || hasUnsafeText(reason)) {
    return { error: `its reason must be one line of at most ${SANDBOX_EGRESS_PROPOSAL_LIMITS.reason} characters, with no hidden or direction characters` };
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
  let renameBlocks = 0;
  let rename: { name: string } | undefined;
  let renameProposalError: string | undefined;
  let memoryBlocks = 0;
  let memoryProposalError: string | undefined;
  let calendarProposalError: string | undefined;
  // The first block of each kind that was refused (#448): the one a same-turn repair replaces, if it may.
  const firstRefused = new Map<RepairableProposalKind, { index: number; body: string; repairable: boolean }>();
  const refuse = (kind: RepairableProposalKind, index: number, body: string, repairable = true) => {
    if (!firstRefused.has(kind)) firstRefused.set(kind, { index, body, repairable });
  };
  const split = splitProposalBlocks(replyText);
  const seenBlocks = options.repeatedBlocksOnce ? new Set<string>() : undefined;
  for (const [blockIndex, { kind: fenceKind, body, unterminated }] of split.blocks.entries()) {
    // An empty block is noise, not a proposal: dropped without a word, as before.
    if (!body.trim()) continue;
    const blockKey = `${fenceKind}\n${body.trim()}`;
    if (seenBlocks?.has(blockKey)) continue;
    seenBlocks?.add(blockKey);
    // Counted once each, whatever happens while reading it (#125 review).
    if (fenceKind === "persona") personaBlocks += 1;
    if (fenceKind === "skill") skillBlocks += 1;
    if (fenceKind === "network") egressBlocks += 1;
    if (fenceKind === "name") renameBlocks += 1;
    if (fenceKind === "memory") memoryBlocks += 1;
    try {
      const parsed = JSON.parse(body);
      if (fenceKind === "memory") {
        const path = typeof parsed?.path === "string" ? parsed.path.trim() : "";
        const content = typeof parsed?.content === "string" ? parsed.content : "";
        // A path is a file name: no control, bidi or tag characters, which
        // would reach terminals and file names as they are (#125 review).
        if (!memory) {
          if (path && content && !PROPOSAL_UNSAFE_NAME.test(path)) memory = { path, content };
          else {
            memoryProposalError ??= path && content
              ? "its path has characters a file name can't have"
              : 'it needs a "path" (a short file name) and a "content" (the markdown to keep), both strings';
            // A path with hidden characters is refused on purpose: a repair would choose some other name.
            refuse("memory", blockIndex, body, decisiveFieldsRepairable("memory", body));
          }
        }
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
          // A field it doesn't have is refused on purpose (above): never repaired by dropping it.
          if (!persona) refuse("persona", blockIndex, body, !extra);
        }
      } else if (fenceKind === "network") {
        if (!egress) {
          const read = parseEgressProposal(parsed);
          if ("error" in read) {
            egressProposalError ??= read.error;
            // A wildcard, an address, a refused or missing name is refused on purpose: only a reason may be repaired.
            refuse("network", blockIndex, body, decisiveFieldsRepairable("network", body));
          } else egress = read;
        }
      } else if (fenceKind === "name") {
        // A name change (#543): only `name`. Any other field (an agent id, a path) is refused on purpose, and no name
        // block is ever repaired: the name is the thing approved.
        if (!rename) {
          const read = parseAgentRenameProposal(parsed);
          if ("error" in read) renameProposalError ??= read.error;
          else rename = read;
        }
      } else if (fenceKind === "skill") {
        if (!skill) {
          skill = parseSkillProposal(parsed);
          if (!skill) {
            skillProposalError ??= "its fields don't hold up (an id, a one-line label and a one-line description are needed, within their limits, with no hidden or direction characters)";
            refuse("skill", blockIndex, body);
          }
        }
      } else {
        const operation = parsed?.operation === "update" ? "update" : parsed?.operation === "create" ? "create" : undefined;
        const resource = typeof parsed?.resource === "string" && parsed.resource.trim() ? parsed.resource.trim() : "event";
        const data = parsed?.data && typeof parsed.data === "object" && !Array.isArray(parsed.data) ? (parsed.data as Record<string, unknown>) : undefined;
        // A resource that isn't a plain name drops the proposal: the card
        // never shows a different resource than the agent proposed (#125 review).
        if (operation && data && !PROPOSAL_UNSAFE_NAME.test(resource)) {
          mutations.push({ connectorId: "calendar", operation, resource, data });
        } else {
          calendarProposalError ??= operation && data
            ? "its resource isn't a plain name"
            : 'it needs "operation" ("create" or "update") and "data" (an object with the event\'s fields)';
          // Refused on purpose, never repaired: another operation (a delete is never turned into an update) or a
          // resource name with characters the card can't show as written.
          refuse("calendar", blockIndex, body, decisiveFieldsRepairable("calendar", body));
        }
      }
    } catch {
      // malformed proposal blocks are dropped from the reply, never applied;
      // a persona's is said in the reply (#125 review)
      if (fenceKind === "persona" && !persona) personaProposalError ??= unterminated ? "its block never closes, and what follows the fence isn't valid JSON" : "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "skill" && !skill) skillProposalError ??= "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "network" && !egress) egressProposalError ??= "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "name" && !rename) renameProposalError ??= "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "memory" && !memory) memoryProposalError ??= "its block isn't valid JSON, or couldn't be read";
      if (fenceKind === "calendar") calendarProposalError ??= "its block isn't valid JSON, or couldn't be read";
      const kind = fenceKind as RepairableProposalKind;
      if ((kind === "persona" && !persona) || (kind === "skill" && !skill) || (kind === "network" && !egress) || (kind === "memory" && !memory) || kind === "calendar") {
        // JSON that can't be read is bound like JSON that can (#448 review): its owner-approved fields, read from
        // the raw text, decide whether it may be repaired.
        refuse(kind, blockIndex, body, decisiveFieldsRepairable(kind, body));
      }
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
    rename,
    ...(rename ? { renameBlocksDropped: renameBlocks - 1 } : renameBlocks ? { renameProposalError } : {}),
    ...(!memory && memoryBlocks && memoryProposalError ? { memoryProposalError } : {}),
    ...(calendarProposalError ? { calendarProposalError } : {}),
    ...refusedBlocksOf(firstRefused, { persona: !persona && personaProposalError, skill: !skill && skillBlocks && skillProposalError, network: !egress && egressBlocks && egressProposalError, memory: !memory && memoryBlocks && memoryProposalError, calendar: calendarProposalError }),
  };
}

/** The first refused block of each kind whose error is reported (#448). */
function refusedBlocksOf(
  first: Map<RepairableProposalKind, { index: number; body: string; repairable: boolean }>,
  reported: Record<RepairableProposalKind, unknown>,
): { refusedBlocks?: RefusedProposalBlock[] } {
  const blocks = [...first.entries()].filter(([kind]) => Boolean(reported[kind])).map(([kind, block]) => ({ kind, ...block }));
  return blocks.length ? { refusedBlocks: blocks } : {};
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
  /**
   * The turn's agent store (#391): the proposals' transcript events (approval proposed, a dropped or narrowed persona)
   * go to its transcript. Absent: the default store. The approvals themselves are the install's (approvals/actions.json).
   */
  paths?: MindStoneRuntimePaths;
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
   * A User agent's own turn (#391): every proposal it records carries its owner's key (ProposedAction.ownerKey), so
   * only that owner sees or decides it.
   */
  ownerKey?: string;
  /**
   * Whether this turn may propose a connector mutation (a calendar change): false for a User agent's turn (#391), whose
   * owner can't act through the install's connectors. The block is still stripped from the reply. Absent: allowed.
   */
  allowConnectorMutations?: boolean;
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
   * Whether this turn may propose a name change for its own agent (#543): the owner's chat turns only, never a User
   * agent's (its owner has no route to decide it yet), an App Engine run or a delegated agent. Otherwise a name block is
   * stripped and dropped, and the reply says so.
   */
  allowRename?: boolean;
  /**
   * The agent a name change is for and its name now, by the Agents page's rule (the stand-in counted), or undefined when
   * this turn's agent isn't one the Agents page can rename. Read only when the reply has a name block.
   */
  currentName?: () => { agentId: string; name: string; isPlaceholder: boolean } | undefined;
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
  // A name change (#543): dropped, and said, when this agent can't be renamed here, the name is already its own, or one
  // for this agent is already waiting. Nothing is decided from model output: a newer name never replaces a waiting one.
  const renameWanted = params.allowRename ? extracted.rename : undefined;
  const renameTarget = renameWanted ? params.currentName?.() : undefined;
  const pendingRenames = renameTarget ? pending.filter((action) => action.kind === "agent_rename" && action.rename?.agentId === renameTarget.agentId).length : 0;
  const renameDrop: { reason: string; text: string } | undefined = !renameWanted
    ? undefined
    : !renameTarget
      ? { reason: "rename_not_here", text: "this agent's name can't be changed from chat; an Admin renames it on the Agents page" }
      : !renameTarget.isPlaceholder && renameTarget.name === renameWanted.name
        ? { reason: "rename_not_needed", text: "that is already this agent's name" }
        : pendingRenames >= MAX_PENDING_RENAMES
          ? { reason: "rename_waiting", text: "a name change for this agent is already waiting" }
          : undefined;
  const rename = renameWanted && renameTarget && !renameDrop ? { target: renameTarget, to: renameWanted.name } : undefined;
  const renameRefusedHere = !params.allowRename && Boolean(extracted.rename || extracted.renameProposalError);
  const renameInvalid = params.allowRename ? extracted.renameProposalError : undefined;
  const extraRenameBlocks = params.allowRename && extracted.rename ? extracted.renameBlocksDropped ?? 0 : 0;
  // A dropped proposal is said, not swallowed: the owner reads why in the reply.
  const refused = params.allowPersona
    ? extracted.personaProposalError ?? (unknownComponent ? (/; list the /.test(unknownComponent) ? unknownComponent : `${unknownComponent}; list only the ids your instructions give for this install, or leave the list out`) : undefined)
    : undefined;
  const droppedText = persona && droppedComponents.length ? describeDroppedComponents(droppedComponents) : "";
  const extraBlocks = persona ? extracted.personaBlocksDropped ?? 0 : 0;
  // A skill or persona block on a chat that can't propose that kind (a non-owner's turn: neither; an owner's App
  // Engine run: no persona) is taken out and nothing is recorded for it, as before; the reply now says so, per
  // kind refused, rather than dropping it unsaid.
  const skillRefusedHere = !params.allowSkill && Boolean(extracted.skill || extracted.skillProposalError);
  const personaRefusedHere = !params.allowPersona && Boolean(extracted.persona || extracted.personaProposalError);
  const notFromThisChat = skillRefusedHere && personaRefusedHere
    ? PROPOSALS_NOT_FROM_THIS_CHAT_NOTE
    : skillRefusedHere
      ? SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE
      : personaRefusedHere
        ? PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE
        : "";
  const cappedNote = [
    notFromThisChat,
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
    renameRefusedHere ? RENAME_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE : "",
    renameInvalid ? `${RENAME_REFUSED_NOTE_START}${renameInvalid}.)` : "",
    renameDrop ? (renameDrop.reason === "rename_waiting" ? RENAME_WAITING_NOTE : `${RENAME_REFUSED_NOTE_START}${renameDrop.text}.)`) : "",
    extraRenameBlocks > 0 ? extraRenameBlocksNote(extraRenameBlocks) : "",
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
    ...(renameRefusedHere ? [{ reason: "rename_not_from_this_chat", text: "name change proposal dropped: name changes can't be proposed from this chat" }] : []),
    ...(renameInvalid ? [{ reason: "invalid_rename_proposal", text: `name change proposal dropped: ${renameInvalid}` }] : []),
    ...(renameDrop ? [{ reason: renameDrop.reason, text: `name change proposal dropped: ${renameDrop.text}` }] : []),
    ...(extraRenameBlocks > 0 ? [{ reason: "extra_rename_blocks", text: `${extraRenameBlocks} other name block(s) dropped: one per reply` }] : []),
  ];
  for (const drop of drops) {
    if (/network|skill/.test(drop.reason)) continue;
    // A name change's reason code and where it came from: never the name (#543).
    if (/rename/.test(drop.reason)) {
      params.logProposal?.(`[mindstone] name change proposal ${drop.reason === "extra_rename_blocks" ? "other blocks dropped" : "refused"} (${drop.reason}, ${params.origin})`);
      continue;
    }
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
        metadata: { event: drop.reason === "components_dropped" ? "persona_proposal_narrowed" : /network/.test(drop.reason) ? "network_proposal_dropped" : /skill/.test(drop.reason) ? "skill_proposal_dropped" : /rename/.test(drop.reason) ? "rename_proposal_dropped" : "persona_proposal_dropped", reason: drop.reason, origin: params.origin },
      }, params.paths ? { paths: params.paths } : {}))
    : [];
  const mutations = params.allowConnectorMutations === false ? [] : extracted.mutations;
  if (!extracted.memory && !mutations.length && !persona && !skill && !egress && !rename) {
    return { text: withNotes(extracted.text, cappedNote), content, events: cappedEvents, proposals: [] };
  }
  const approvals = {
    propose: (action: Omit<ProposedAction, "id" | "status">) => store.propose(params.ownerKey ? { ...action, ownerKey: params.ownerKey } : action),
  };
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
    ...(rename
      ? [approvals.propose({
          kind: "agent_rename",
          connectorId: params.origin,
          sessionKey: params.sessionKey,
          agentId: params.agentId,
          createdAt: new Date().toISOString(),
          // Both names through summaryText: a summary reaches logs and the TUI as it is.
          summary: `name change proposal from ${params.origin}: ${summaryText(rename.target.name)} to ${summaryText(rename.to)}`,
          rename: { agentId: rename.target.agentId, from: rename.target.name, fromIsPlaceholder: rename.target.isPlaceholder, to: rename.to },
        })]
      : []),
    ...mutations.map((mutation) =>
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
        }, params.paths ? { paths: params.paths } : {}),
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
