import {
  buildTurnLedger,
  detectClassified,
  labelEntry,
  lookupContentLevel,
  maskDetectorHits,
  policyDetectorOptions,
  preflightTurn,
  readConversationSidecar,
  readTranscriptEntries,
  sidecarLevel,
  type ClassificationCallScope,
  type ClassificationLabel,
  type LoadedClassificationPolicy,
  type PreflightOutcome,
  estimatePromptTokens,
  maxLevel,
  readSidecarByConversation,
  rotateConnectorSession,
  runtimePathsFromEnv,
  type ClassificationPolicy,
  type MindStoneConfig,
  type TranscriptEntry,
} from "@mindstone-agent/core";
import { PiMindStoneProvider } from "./pi-provider.js";
import { conversationTextHash } from "./console-conversation-path.js";

/**
 * The gateway's side of data classification PR 2 (#324, DATA_CLASSIFICATION_DESIGN.md §3.2, §3.3):
 * what the route needs beyond core's ledger and preflight. Nothing here runs with classification off.
 */

/**
 * Request metadata without a client-sent `classification` key (§1.2): the label lives in the
 * entry's own `classification` field, which only the gateway writes, and no reader takes it from
 * metadata. Dropped only while classification is on, so nothing changes while it is off.
 */
export function withoutClientClassification<T extends Record<string, unknown> | undefined>(metadata: T, classificationOn: boolean): T {
  if (!classificationOn || !metadata || !Object.hasOwn(metadata, "classification")) return metadata;
  const { classification: _dropped, ...rest } = metadata;
  return rest as T;
}

/**
 * A user's level pick (§2.2 step 5): a level id the policy knows, taken as a floor, never as the
 * label. `undefined` when none was sent; `false` when the value isn't a level (the caller refuses the
 * request).
 */
export function pickedLevel(policy: ClassificationPolicy, value: unknown): string | undefined | false {
  if (value === undefined || value === null) return undefined;
  return typeof value === "string" && policy.order.rank.has(value) ? value : false;
}

/** A rewind request's hash lists when it has them (pi-session-executor validates the rest). */
export function rewindHashes(request: unknown): { takenBack: string[]; kept: string[] } | undefined {
  if (typeof request !== "object" || request === null) return undefined;
  const { userHashes, keptUserHashes } = request as { userHashes?: unknown; keptUserHashes?: unknown };
  const hashes = (list: unknown): list is string[] => Array.isArray(list) && list.every((item) => typeof item === "string" && /^[0-9a-f]{64}$/.test(item));
  if (!hashes(userHashes) || !hashes(keptUserHashes) || userHashes.length === 0) return undefined;
  return { takenBack: [...userHashes], kept: [...keptUserHashes] };
}

/**
 * Whether a route target can take this turn (§3.2: `routeTo` is an ordered list, and the first model
 * that fits is chosen). On the Pi routes the target must be in Pi's registry: Pi answers an id it
 * doesn't know on its default model, which is usually the one the turn was routed away from, so an
 * unknown or unlisted target (or a registry that can't be read) never fits. Its window is the
 * registry's; a model the registry doesn't size fits. The conversation's size is every stored entry's
 * text plus the reserved tokens: more than a window holds after pruning, so it errs toward skipping a
 * small model. The mock provider answers any id, so there every target fits.
 */
export async function routeTargetFits(input: {
  config: MindStoneConfig | undefined;
  model: string;
  entries: readonly TranscriptEntry[];
  reservedTokens: number;
}): Promise<boolean> {
  const mode = input.config?.routing?.mode;
  if (mode !== "pi" && mode !== "pi-session") return true;
  let listed: { contextWindowTokens?: number } | undefined;
  try {
    const models = await new PiMindStoneProvider({ agentDir: input.config?.routing?.pi?.agentDir ?? runtimePathsFromEnv().piAgentDir }).listModels();
    listed = models.find((model) => model.id === input.model);
  } catch {
    return false;
  }
  if (!listed) return false;
  const window = listed.contextWindowTokens;
  if (!window || !Number.isFinite(window) || window <= 0) return true;
  const tokens = input.entries.reduce((sum, entry) => sum + estimatePromptTokens(entry.text ?? ""), 0) + Math.max(0, input.reservedTokens);
  return tokens <= window;
}

/** What a reset did, for the response and the audit line: ids and levels only. */
export type ClassificationSessionReset =
  | { ok: true; conversation: string; generation: number; previousLevel: string }
  | { ok: false; status: 404 | 409; code: "not_found" | "not_a_connector_session"; error: string };

/**
 * Resets a connector conversation's level (§3.3): the conversation moves to a fresh session, so the
 * old history is never sent again. The old content is not relabelled, and its sidecar stays as the
 * record. Only a connector conversation can be reset: anywhere else the user starts a new
 * conversation, and resetting would send the old history at a lower level.
 */
export function resetClassificationSession(policy: ClassificationPolicy, conversation: string): ClassificationSessionReset {
  const sidecar = readSidecarByConversation(conversation);
  if (!sidecar) return { ok: false, status: 404, code: "not_found", error: "no conversation with that id holds a classification level" };
  if (!sidecar.surface?.startsWith("connector:") || !sidecar.rotationBase) {
    return { ok: false, status: 409, code: "not_a_connector_session", error: "only a connector conversation's level can be reset; elsewhere, start a new conversation" };
  }
  const rotated = rotateConnectorSession(sidecar.rotationBase);
  const previousLevel = maxLevel(policy.order, sidecar.raises.map((raise) => raise.level), policy.defaultLevel);
  return { ok: true, conversation, generation: rotated.generation, previousLevel };
}

/**
 * A conversation title or summary (#324 PR 3, §3.4 M6, M7): answered before any turn or ledger exists,
 * from messages the client supplies. Its level is the highest of: the conversation's stored level
 * (sidecar) and its transcript labels, when the request names a conversation; the level any supplied
 * message was stored at (the per-user content index, so a fresh session key for an old conversation
 * doesn't lower it); the detectors over the text; and with no conversation named, the top level.
 * Undefined with classification off.
 */
export async function classifyBrief(input: {
  loaded: LoadedClassificationPolicy;
  config: MindStoneConfig | undefined;
  sessionKey: string;
  conversationNamed: boolean;
  userKey: string;
  sourceText: string;
  messageTexts: readonly string[];
  model: string;
  purpose: "title" | "summary";
  audience: "owner" | "non_owner" | "tenant" | "agent_owner";
}): Promise<{ outcome: PreflightOutcome; scope: ClassificationCallScope } | undefined> {
  const { loaded } = input;
  if (!loaded.enabled) return undefined;
  const policy = loaded.policy;
  const labels: ClassificationLabel[] = [];
  const detected = labelEntry(policy, { text: input.sourceText });
  if (detected) labels.push(detected);
  if (input.conversationNamed && !loaded.invalid) {
    const stored = sidecarLevel(policy, readConversationSidecar(input.sessionKey));
    if (stored) labels.push({ level: stored.level, by: "inherited", ...(stored.reasons.length ? { reasons: stored.reasons } : {}) });
    labels.push(...buildTurnLedger({ policy, history: "transcript", entries: readTranscriptEntries(input.sessionKey) }).labels);
  } else {
    labels.push({ level: policy.order.top, by: "default" });
  }
  const indexed = lookupContentLevel(policy, input.userKey, input.messageTexts.filter((text) => text.trim()).map((text) => conversationTextHash(text)));
  if (indexed) labels.push({ level: indexed, by: "inherited" });
  const level = maxLevel(policy.order, labels.map((label) => label.level), policy.defaultLevel);
  const reasons = [...new Set(labels.flatMap((label) => label.reasons ?? []))];
  const outcome = await preflightTurn({
    loaded,
    ledger: { level, labels, reasons, added: { level, reasons } },
    model: input.model,
    actor: { audience: input.audience, agentId: "default", sessionKey: input.sessionKey, delegateChild: false },
    purpose: input.purpose,
    fits: (candidate) => routeTargetFits({ config: input.config, model: candidate, entries: [], reservedTokens: 0 }),
  });
  return {
    outcome,
    scope: { loaded, ...(outcome.outcome !== "refuse" ? { ticket: outcome.ticket } : {}), level: () => level, reasons, purpose: input.purpose, sessionKey: input.sessionKey },
  };
}

/** A title written without a model (§3.4 M6): the first words of the text, every detector span masked. */
export function titleWithoutModel(policy: ClassificationPolicy, source: string): string {
  const firstLine = source.split(/\n/).map((line) => line.trim()).find((line) => line.length > 0) ?? "";
  const masked = maskDetectorHits(firstLine, detectClassified(firstLine, policyDetectorOptions(policy)));
  const words = masked.replace(/^(user|assistant|system):\s*/i, "").split(/\s+/).filter(Boolean).slice(0, 6).join(" ");
  return words.length > 60 ? `${words.slice(0, 59)}…` : words || "Conversation";
}
