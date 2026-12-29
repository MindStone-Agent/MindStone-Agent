import type { MindStoneConfig } from "./types.js";

/** The longest list and id `routing.availableModels` takes. */
export const MODEL_ALLOWLIST_MAX_ITEMS = 500;
export const MODEL_ALLOWLIST_MAX_ID_LENGTH = 200;

/**
 * One model id as `/admin/models` lists it and `resolveAgentModelId` returns it: `provider/model`, one line,
 * with no control or format characters (NUL, ESC, zero-width and bidi marks), which would make an id look
 * right in a client while matching nothing.
 */
const MODEL_ID = /^[^/\s\p{Cc}\p{Cf}]+\/[^\s\p{Cc}\p{Cf}]+$/u;

export type ModelAllowlist =
  | { kind: "unset" }
  | { kind: "list"; ids: ReadonlySet<string> }
  | { kind: "invalid"; problem: string };

/**
 * The install's list of models agents may use (`routing.availableModels`, #538). Unset means every model is
 * allowed. Ids are compared exactly as written, with no case or provider-alias folding, because every other
 * place that names a model (Pi's registry lookup, `resolveAgentModelId`, `/admin/models`) uses the same exact
 * `provider/model` string. A well-formed id that names no installed model is accepted, as `defaultModel` is: the
 * provider's key may be added after the list is saved.
 */
export function modelAllowlistProblem(value: unknown): string | undefined {
  if (!Array.isArray(value)) return "must be a list of model ids";
  if (value.length === 0) return "must not be empty; remove the setting to allow every model";
  if (value.length > MODEL_ALLOWLIST_MAX_ITEMS) return `must have at most ${MODEL_ALLOWLIST_MAX_ITEMS} model ids`;
  // findIndex, not find: a missing entry (undefined) must be reported, not mistaken for "no problem".
  const badIndex = value.findIndex((id) => typeof id !== "string" || id.length > MODEL_ALLOWLIST_MAX_ID_LENGTH || !MODEL_ID.test(id));
  if (badIndex !== -1) {
    const bad: unknown = value[badIndex];
    const shown = typeof bad === "string" ? JSON.stringify(bad.length > 60 ? `${bad.slice(0, 57)}...` : bad) : typeof bad;
    return `has an entry that is not a model id written as provider/model, on one line, at most ${MODEL_ALLOWLIST_MAX_ID_LENGTH} characters: ${shown}`;
  }
  return undefined;
}

export function modelAllowlist(config: Pick<MindStoneConfig, "routing"> | undefined): ModelAllowlist {
  const value: unknown = config?.routing?.availableModels;
  if (value === undefined) return { kind: "unset" };
  const problem = modelAllowlistProblem(value);
  return problem ? { kind: "invalid", problem } : { kind: "list", ids: new Set(value as string[]) };
}

/** Whether a model may be used under the list: always, when the list is unset or can't be read. */
export function modelAllowed(allowlist: ModelAllowlist, modelId: string): boolean {
  return allowlist.kind !== "list" || allowlist.ids.has(modelId);
}
