/**
 * Data classification (#324, docs/operations/DATA_CLASSIFICATION_DESIGN.md). PR 1 holds the
 * policy core only: config, level ordering, the clearance matcher, decide(), tickets and the
 * detectors. Nothing calls them yet, and `classification.enabled` is false by default.
 */

/** One level. The order of `levels` is the ordering, lowest first (§1.1). */
export type ClassificationLevelConfig = {
  /** Stable id, referenced by labels and rules: lower-case letters, digits, "_" and "-". */
  id: string;
  /** Display text; renaming a level changes this only. */
  name: string;
};

/** A clearance rule (§4.1): the highest level a model or embedder matching `match` may see. */
export type ClassificationClearanceRule = {
  /**
   * A `provider/model` id as the registry names it, or `embedding:<memoryEmbeddingSpec>` for an
   * embedder. `*` matches any run of characters (including none); nothing else is special. A
   * pattern of `*` alone is the catch-all.
   */
  match: string;
  level: string;
};

export type ClassificationUnclearedOutcome = "route" | "redact" | "refuse" | "approval";

/** What happens at a level when the chosen destination isn't cleared for it (§4.2). */
export type ClassificationOutcomeConfig = {
  uncleared: ClassificationUnclearedOutcome;
  /** For `route`: the models to try, in order. The first one cleared for the level is chosen. */
  routeTo?: string | string[];
  /** When `route` finds no cleared target, or `approval` can't apply. Defaults to `refuse`. */
  else?: "refuse" | "approval";
  /** `pi` route only (PR 2): older history above clearance is replaced by placeholders. */
  history?: "redact";
};

export type ClassificationZoneKind =
  | "agent_files"
  | "memory"
  | "kb"
  | "kb_source"
  | "connector"
  | "mcp_server"
  | "sandbox_path";

/** A data zone (§5.1). Enforced from PR 6; PR 1 validates the config only. */
export type ClassificationZoneConfig = {
  id: string;
  kind: ClassificationZoneKind;
  /** What the zone names: a KB id, a connector id, an MCP server id, a sandbox path glob. */
  target?: string;
  /** The floor for what is read from the zone. */
  level: string;
  /** Connectors and MCP servers: the ceiling for what may be sent to the zone. */
  maxLevel?: string;
};

export const CLASSIFICATION_DETECTOR_CATEGORIES = ["credential", "payment_card", "us_ssn", "iban"] as const;
export type ClassificationDetectorCategory = (typeof CLASSIFICATION_DETECTOR_CATEGORIES)[number];

export type ClassificationDetectorConfig = {
  /** On unless false. */
  enabled?: boolean;
  /** The level a hit raises content to (§2.5 table). */
  level?: string;
  /** In tool results and command output: mask the span (default) or raise the turn. */
  toolOutput?: "mask" | "raise";
};

/** The `classification` config block (§1.1). Every field is optional; the defaults are fail-open (D5). */
export type MindStoneClassificationConfig = {
  /** Off unless true. Off, no code path changes behaviour. */
  enabled?: boolean;
  /** 2 to 8 levels, lowest first. Defaults to public, internal, confidential, restricted. */
  levels?: ClassificationLevelConfig[];
  /** The level of content no source labels (§2.6). Defaults to the lowest level (fail-open, D5). */
  defaultLevel?: string;
  /** `/chat/inject` entries (§2.3). Defaults to `defaultLevel`. */
  injectLevel?: string;
  /** Writers outside the gateway: the Pi adapter, CLI chat (§2.3). Defaults to `defaultLevel`. */
  hostLevel?: string;
  /** Content stored before classification was turned on (§7). Defaults to `defaultLevel`. */
  legacyLevel?: string;
  models?: { clearance?: ClassificationClearanceRule[] };
  /** Per level id. */
  outcomes?: Record<string, ClassificationOutcomeConfig>;
  zones?: ClassificationZoneConfig[];
  detectors?: Partial<Record<ClassificationDetectorCategory, ClassificationDetectorConfig>>;
  /** Memory carry-through (§2.3, PR 5). `maxLevel` defaults to `confidential`. */
  memory?: { maxLevel?: string };
  /** Leak-monitoring events (§6, PR 8). */
  events?: { excerpts?: boolean; excerptMaxLevel?: string; retentionDays?: number };
  /** The decision model (§2.2, PR 9). */
  decisionModel?: string;
};

export type ClassificationLabelSource = "zone" | "user" | "decision" | "detector" | "inherited" | "purview" | "default";

/** One shape everywhere (§1.2). Only the gateway writes labels. */
export type ClassificationLabel = {
  level: string;
  by: ClassificationLabelSource;
  zone?: string;
  /** Detector categories and decision reason codes, never text. */
  reasons?: string[];
  decision?: { model: string; confidence: number; schema: number };
  confirmedBy?: string;
};

export type ClassificationFlow = "model_call" | "embed" | "read" | "tool_egress" | "memory_write";
export type ClassificationDestinationKind = "model" | "embedder" | "tool" | "connector" | "zone" | "memory";
export type ClassificationDestination = { kind: ClassificationDestinationKind; id: string };
/** "agent_owner": a User agent's own owner (#391); recorded as such, decided as any other turn. */
export type ClassificationAudience = "owner" | "non_owner" | "tenant" | "agent_owner";

export type PolicyRequest = {
  flow: ClassificationFlow;
  destination: ClassificationDestination;
  /** The max level of what would cross. An id the policy doesn't know counts as the top level. */
  level: string;
  /** For the reasons and the event. */
  labels: ClassificationLabel[];
  actor: { audience: ClassificationAudience; userId?: string; agentId: string; sessionKey: string; delegateChild: boolean };
  /** #323's purpose names: chat_reply, tool_round, title, summary, compaction, … */
  purpose: string;
};

/** An index into `PolicyRequest.labels`: a label the `redact` outcome leaves out. */
export type ClassificationLabelRef = { label: number; level: string };

/** A gateway-written line for the user (§4.3). Names levels, reasons and destinations; never content. */
export type ClassificationNotice = {
  code: "routed" | "redacted" | "refused" | "approval_required";
  level: string;
  levelName: string;
  reasons: string[];
  destination: ClassificationDestination;
  /** When routed: the destination the turn moved to. */
  routedTo?: string;
  text: string;
};

/** What an approval card would carry (§4.4): never the content. */
export type ClassificationExceptionProposal = {
  level: string;
  reasons: string[];
  destination: ClassificationDestination;
  userId?: string;
  agentId: string;
  sessionKey: string;
};

declare const policyTicketBrand: unique symbol;

/**
 * Proof that decide() allowed sending content up to `level` to `destination`. The brand can't be
 * written without a cast, and a cast doesn't help at runtime: only tickets decide() minted pass
 * `verifyPolicyTicket` (a module-private WeakSet, §3.1).
 */
export type PolicyTicket = {
  readonly [policyTicketBrand]: true;
  readonly destination: Readonly<ClassificationDestination>;
  readonly level: string;
  readonly flow: ClassificationFlow;
};

export type PolicyDecision =
  | { outcome: "allow"; ticket: PolicyTicket }
  | { outcome: "route"; to: string; ticket: PolicyTicket; notice: ClassificationNotice }
  | { outcome: "redact"; drop: ClassificationLabelRef[]; ticket: PolicyTicket; notice: ClassificationNotice }
  | { outcome: "refuse"; notice: ClassificationNotice }
  | { outcome: "approval"; proposal: ClassificationExceptionProposal; notice: ClassificationNotice };
