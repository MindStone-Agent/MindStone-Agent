import {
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
