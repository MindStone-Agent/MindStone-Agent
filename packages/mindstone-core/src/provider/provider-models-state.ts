import { existsSync, lstatSync, mkdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { writeFileAtomicSync } from "../config/write.js";
import { MODEL_ID_PATTERN } from "./local-models.js";

/**
 * The gateway's record of each probed provider's model list (#500 plan 3.3):
 * when it was last read, what a read added and for which install, ids the
 * provider stopped listing, who added a model by id and when, ids Pi took over,
 * and the last update's result. It lives at `<dataDir>/gateway/provider-models.json`,
 * next to starts.json, at 0600.
 *
 * models.json stays the source of truth for which models exist. This file holds no
 * keys, addresses or replies: only the fields below are read or written, each
 * checked, and anything else in the file is dropped. A file that doesn't parse is
 * read as empty, named in `error` (the doctor reports it), and replaced by the next
 * write. `running` is never stored: an update pass in progress is held in the
 * gateway's memory, and only a finished pass (`done`) is written.
 *
 * Writes go inside the models.json lock (withModelsFileLock), after models.json,
 * so the two are never written by two processes at once. writeProviderModelsState
 * doesn't take the lock itself, because its callers already hold it for their
 * models.json write and the lock can't be taken twice.
 */

export const PROVIDER_MODELS_STATE_VERSION = 1;

export type ProviderModelsTrigger = "button" | "start" | "update";

export type ProviderListState = {
  lastAttemptAt?: string;
  lastReadAt?: string;
  /** Fixed words only, never a provider's reply. */
  lastError: string | null;
  lastAdded: string[];
  lastAddedAt?: string;
  /** The install run id the last additions belong to. */
  lastAddedFor?: string;
  lastTrigger?: ProviderModelsTrigger;
  notListed: string[];
};

export type AddedModelRecord = { id: string; addedAt?: string; addedBy?: string };
export type TakenOverRecord = { providerId: string; id: string; at: string };
export type OverrideRecord = { providerId: string; id: string };

export type ModelRefreshRecord = {
  /** The install run id the pass ran for. */
  install: string;
  state: "done";
  at?: string;
  added: Array<{ providerId: string; ids: string[] }>;
  failed: Array<{ providerId: string; error: string }>;
};

export type ProviderModelsState = {
  version: typeof PROVIDER_MODELS_STATE_VERSION;
  install?: { version: string; run?: string };
  providers: Record<string, ProviderListState>;
  added: Record<string, AddedModelRecord[]>;
  takenOver: TakenOverRecord[];
  overrides: OverrideRecord[];
  modelRefresh?: ModelRefreshRecord;
};

export type ProviderModelsStateRead = {
  path: string;
  exists: boolean;
  state: ProviderModelsState;
  /** Set when the file exists but doesn't parse or isn't this version's shape. */
  error?: string;
};

/** The words for a state file that doesn't parse. */
export const PROVIDER_MODELS_STATE_UNREADABLE = "the provider model list state file doesn't parse";

const PROVIDER_ID = /^[a-z0-9][a-z0-9-]{0,59}$/;
const TRIGGERS: readonly ProviderModelsTrigger[] = ["button", "start", "update"];
const SHORT_TEXT_MAX = 200;
const LIST_MAX = 1_000;

export function providerModelsStatePath(dataDir: string): string {
  return join(dataDir, "gateway", "provider-models.json");
}

/**
 * An empty state. `providers` and `added` are keyed by provider id and have no prototype, so an id such as
 * "constructor" finds nothing unless it was stored.
 */
export function emptyProviderModelsState(): ProviderModelsState {
  return {
    version: PROVIDER_MODELS_STATE_VERSION,
    providers: Object.create(null) as Record<string, ProviderListState>,
    added: Object.create(null) as Record<string, AddedModelRecord[]>,
    takenOver: [],
    overrides: [],
  };
}

/** The words for a state file that is a link: it is neither read through nor written over. */
export const PROVIDER_MODELS_STATE_LINK = "the provider model list state file is a link";

// Whether the state file is a link (a dangling one included); false for a file or no file.
function stateFileIsLink(path: string): boolean {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function shortText(value: unknown): string | undefined {
  return typeof value === "string" && value.length > 0 && value.length <= SHORT_TEXT_MAX && !/[\u0000-\u001f\u007f]/.test(value) ? value : undefined;
}

function timestamp(value: unknown): string | undefined {
  const text = shortText(value);
  return text !== undefined && /^\d{4}-\d{2}-\d{2}T/.test(text) && Number.isFinite(Date.parse(text)) ? text : undefined;
}

function modelId(value: unknown): string | undefined {
  return typeof value === "string" && MODEL_ID_PATTERN.test(value) ? value : undefined;
}

function providerId(value: unknown): string | undefined {
  return typeof value === "string" && PROVIDER_ID.test(value) ? value : undefined;
}

function modelIds(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  const ids: string[] = [];
  for (const entry of value.slice(0, LIST_MAX)) {
    const id = modelId(entry);
    if (id !== undefined && !ids.includes(id)) ids.push(id);
  }
  return ids;
}

function withOptional<T extends object, K extends string, V>(target: T, key: K, value: V | undefined): T & Partial<Record<K, V>> {
  if (value !== undefined) (target as Record<string, unknown>)[key] = value;
  return target as T & Partial<Record<K, V>>;
}

function providerListState(value: unknown): ProviderListState | undefined {
  if (!isRecord(value)) return undefined;
  const lastError = value.lastError === null || value.lastError === undefined ? null : shortText(value.lastError) ?? null;
  const state: ProviderListState = { lastError, lastAdded: modelIds(value.lastAdded), notListed: modelIds(value.notListed) };
  withOptional(state, "lastAttemptAt", timestamp(value.lastAttemptAt));
  withOptional(state, "lastReadAt", timestamp(value.lastReadAt));
  withOptional(state, "lastAddedAt", timestamp(value.lastAddedAt));
  withOptional(state, "lastAddedFor", shortText(value.lastAddedFor));
  withOptional(state, "lastTrigger", TRIGGERS.find((trigger) => trigger === value.lastTrigger));
  return state;
}

function addedRecords(value: unknown): AddedModelRecord[] {
  if (!Array.isArray(value)) return [];
  const records: AddedModelRecord[] = [];
  for (const entry of value.slice(0, LIST_MAX)) {
    if (!isRecord(entry)) continue;
    const id = modelId(entry.id);
    if (id === undefined || records.some((record) => record.id === id)) continue;
    const record: AddedModelRecord = { id };
    withOptional(record, "addedAt", timestamp(entry.addedAt));
    withOptional(record, "addedBy", shortText(entry.addedBy));
    records.push(record);
  }
  return records;
}

function modelRefresh(value: unknown): ModelRefreshRecord | undefined {
  // Only a finished pass is stored; `running` lives in the gateway's memory.
  if (!isRecord(value) || value.state !== "done") return undefined;
  const install = shortText(value.install);
  if (install === undefined) return undefined;
  const added: ModelRefreshRecord["added"] = [];
  for (const entry of Array.isArray(value.added) ? value.added.slice(0, LIST_MAX) : []) {
    const id = isRecord(entry) ? providerId(entry.providerId) : undefined;
    if (id !== undefined && isRecord(entry)) added.push({ providerId: id, ids: modelIds(entry.ids) });
  }
  const failed: ModelRefreshRecord["failed"] = [];
  for (const entry of Array.isArray(value.failed) ? value.failed.slice(0, LIST_MAX) : []) {
    const id = isRecord(entry) ? providerId(entry.providerId) : undefined;
    const error = isRecord(entry) ? shortText(entry.error) : undefined;
    if (id !== undefined && error !== undefined) failed.push({ providerId: id, error });
  }
  const record: ModelRefreshRecord = { install, state: "done", added, failed };
  return withOptional(record, "at", timestamp(value.at));
}

/**
 * The state as this version stores it: every field checked, anything else dropped.
 * Used on read and again before every write, so nothing but these fields is ever
 * written, whatever a caller passes.
 */
export function normalizeProviderModelsState(value: unknown): ProviderModelsState {
  const state = emptyProviderModelsState();
  if (!isRecord(value)) return state;
  if (isRecord(value.install)) {
    const version = shortText(value.install.version);
    if (version !== undefined) {
      state.install = { version };
      withOptional(state.install, "run", shortText(value.install.run));
    }
  }
  if (isRecord(value.providers)) {
    for (const [key, entry] of Object.entries(value.providers)) {
      const id = providerId(key);
      const listState = providerListState(entry);
      if (id !== undefined && listState) state.providers[id] = listState;
    }
  }
  if (isRecord(value.added)) {
    for (const [key, entry] of Object.entries(value.added)) {
      const id = providerId(key);
      const records = addedRecords(entry);
      if (id !== undefined && records.length > 0) state.added[id] = records;
    }
  }
  for (const entry of Array.isArray(value.takenOver) ? value.takenOver.slice(0, LIST_MAX) : []) {
    if (!isRecord(entry)) continue;
    const provider = providerId(entry.providerId);
    const id = modelId(entry.id);
    const at = timestamp(entry.at);
    if (provider !== undefined && id !== undefined && at !== undefined) state.takenOver.push({ providerId: provider, id, at });
  }
  for (const entry of Array.isArray(value.overrides) ? value.overrides.slice(0, LIST_MAX) : []) {
    if (!isRecord(entry)) continue;
    const provider = providerId(entry.providerId);
    const id = modelId(entry.id);
    if (provider !== undefined && id !== undefined) state.overrides.push({ providerId: provider, id });
  }
  withOptional(state, "modelRefresh", modelRefresh(value.modelRefresh));
  return state;
}

/**
 * Reads the state file. A missing file is an empty state; one that doesn't parse, or a link (never read through), is
 * an empty state with `error`.
 */
export function readProviderModelsState(dataDir: string): ProviderModelsStateRead {
  const path = providerModelsStatePath(dataDir);
  if (stateFileIsLink(path)) return { path, exists: true, state: emptyProviderModelsState(), error: PROVIDER_MODELS_STATE_LINK };
  if (!existsSync(path)) return { path, exists: false, state: emptyProviderModelsState() };
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf-8"));
  } catch {
    return { path, exists: true, state: emptyProviderModelsState(), error: PROVIDER_MODELS_STATE_UNREADABLE };
  }
  if (!isRecord(parsed) || parsed.version !== PROVIDER_MODELS_STATE_VERSION) {
    return { path, exists: true, state: emptyProviderModelsState(), error: PROVIDER_MODELS_STATE_UNREADABLE };
  }
  return { path, exists: true, state: normalizeProviderModelsState(parsed) };
}

/**
 * Writes the state file whole: checked as on read (normalizeProviderModelsState),
 * to a new 0600 file renamed over the old one, in a folder created at 0700 if
 * missing. Call it inside withModelsFileLock, after any models.json write. A state file that is a link is refused
 * (`error`, nothing written): the rename would replace the link unasked, as with models.json.
 */
export function writeProviderModelsState(dataDir: string, state: ProviderModelsState): { path: string; state: ProviderModelsState; error?: string } {
  const path = providerModelsStatePath(dataDir);
  if (stateFileIsLink(path)) return { path, state: normalizeProviderModelsState(state), error: PROVIDER_MODELS_STATE_LINK };
  const stored = normalizeProviderModelsState(state);
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  writeFileAtomicSync(path, `${JSON.stringify(stored, null, 2)}\n`, 0o600);
  return { path, state: stored };
}
