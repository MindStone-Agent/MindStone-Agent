/**
 * The conversation's plan (#342 item 3): the `todo` tool's store, its settings and its rules that need no
 * gateway.
 *
 * A short list of steps per conversation (per session key) that the agent writes and keeps current: each
 * call replaces the whole list. The plan is placed in the conversation's next turns and shown in the
 * Console beside the chat.
 *
 * Storage: one JSON file per conversation, `<dataDir>/todos/<sha256(sessionKey)>.json`, 0600 in a 0700
 * folder, written whole then renamed into place. It is not a memory file and is never indexed.
 *
 * Rewinds: each write is kept as a snapshot naming the user message of the turn that wrote it (its
 * transcript entry id). The plan is the newest snapshot whose message is still in the conversation: an edit
 * or a regenerate takes back messages, and once that rewind stands, the snapshots their turns wrote go with them.
 * (A regenerate that writes the plan and then fails, so the old reply is put back, keeps its write: a known gap.) One version per turn, at most TODO_SNAPSHOTS_MAX.
 */
import { createHash, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { runtimePathsFromEnv, type MindStoneRuntimePaths } from "../paths/runtime.js";
import { agentDataDir } from "../paths/agent.js";
import { redactSecrets } from "../memory/redact.js";

export const TODO_TOOL_NAME = "todo";
export const TODO_STATUSES = ["pending", "in_progress", "done"] as const;
export type TodoStatus = (typeof TODO_STATUSES)[number];
/** The most items a plan holds, and one item's text. */
export const TODO_MAX_ITEMS = 20;
export const TODO_ITEM_MAX_CHARS = 200;
/** The most todo calls one turn may make. */
export const TODO_MAX_CALLS_PER_TURN = 10;
/** How many writes are kept, so a rewind can go back to an earlier plan. */
export const TODO_SNAPSHOTS_MAX = 10;
export const TODO_AUDIENCES = ["owner", "non_owner", "tenant"] as const;
export type TodoAudience = (typeof TODO_AUDIENCES)[number];

export type TodoItem = { text: string; status: TodoStatus };
export type TodoSnapshot = {
  items: TodoItem[];
  /** The transcript entry id of the user message whose turn wrote this; absent when the turn had none. */
  entryId?: string;
  runId?: string;
  at: string;
};
export type TodoState = { version: 1; sessionKey: string; snapshots: TodoSnapshot[]; updatedAt?: string };

export type MindStoneTodoConfig = {
  /** On by default; false takes the tool away from every turn. */
  enabled?: boolean;
  /** Who gets it; the owner only when left out. */
  audiences?: TodoAudience[];
};

/** The settings with their defaults. */
export function todoSettings(config: MindStoneConfig | undefined): { enabled: boolean; audiences: TodoAudience[] } {
  const todo = (config?.tools as { todo?: MindStoneTodoConfig } | undefined)?.todo;
  const audiences = Array.isArray(todo?.audiences) ? todo!.audiences.filter((a): a is TodoAudience => (TODO_AUDIENCES as readonly string[]).includes(a)) : ["owner" as const];
  return { enabled: todo?.enabled !== false, audiences };
}

/** Problems with `tools.todo`, as the config validator lists them. */
export function todoConfigIssues(tools: unknown): string[] {
  if (!tools || typeof tools !== "object" || Array.isArray(tools)) return [];
  const todo: unknown = (tools as { todo?: unknown }).todo;
  if (todo === undefined) return [];
  if (!todo || typeof todo !== "object" || Array.isArray(todo)) return ["tools.todo must be an object"];
  const issues: string[] = [];
  const t = todo as Record<string, unknown>;
  for (const key of Object.keys(t)) if (key !== "enabled" && key !== "audiences") issues.push(`tools.todo.${key} is not a setting`);
  if (t.enabled !== undefined && typeof t.enabled !== "boolean") issues.push("tools.todo.enabled must be true or false");
  if (t.audiences !== undefined && (!Array.isArray(t.audiences) || t.audiences.some((entry) => !(TODO_AUDIENCES as readonly unknown[]).includes(entry)))) {
    issues.push(`tools.todo.audiences must be a list of ${TODO_AUDIENCES.join(", ")}`);
  }
  return issues;
}

function todoDir(paths: MindStoneRuntimePaths): string {
  return join(agentDataDir(paths), "todos");
}

export function todoFile(sessionKey: string, paths: MindStoneRuntimePaths = runtimePathsFromEnv()): string {
  return join(todoDir(paths), `${createHash("sha256").update(sessionKey).digest("hex")}.json`);
}

function isItem(value: unknown): value is TodoItem {
  if (!value || typeof value !== "object") return false;
  const item = value as Record<string, unknown>;
  return typeof item.text === "string" && (TODO_STATUSES as readonly unknown[]).includes(item.status);
}

function isSnapshot(value: unknown): value is TodoSnapshot {
  if (!value || typeof value !== "object") return false;
  const snapshot = value as Record<string, unknown>;
  return Array.isArray(snapshot.items) && snapshot.items.every(isItem) && typeof snapshot.at === "string"
    && (snapshot.entryId === undefined || typeof snapshot.entryId === "string")
    && (snapshot.runId === undefined || typeof snapshot.runId === "string");
}

function emptyState(sessionKey: string): TodoState {
  return { version: 1, sessionKey, snapshots: [] };
}

type Read = { kind: "ok"; state: TodoState } | { kind: "missing" } | { kind: "corrupt" };

function readFile(sessionKey: string, file: string): Read {
  if (!existsSync(file)) return { kind: "missing" };
  try {
    const parsed = JSON.parse(readFileSync(file, "utf-8")) as Record<string, unknown>;
    if (parsed.version !== 1 || typeof parsed.sessionKey !== "string" || !Array.isArray(parsed.snapshots) || !parsed.snapshots.every(isSnapshot)) return { kind: "corrupt" };
    // A file for another conversation under this one's name is never read as this one's.
    if (parsed.sessionKey !== sessionKey) throw new Error("the plan file names another conversation");
    return { kind: "ok", state: parsed as unknown as TodoState };
  } catch (error) {
    if (error instanceof Error && error.message === "the plan file names another conversation") throw error;
    return { kind: "corrupt" };
  }
}

/** The conversation's plan state; a corrupt file is moved aside and a fresh state started. */
export function readTodoState(sessionKey: string, paths?: MindStoneRuntimePaths): TodoState {
  const file = todoFile(sessionKey, paths);
  const read = readFile(sessionKey, file);
  if (read.kind === "ok") return read.state;
  if (read.kind === "corrupt") {
    const aside = `${file}.corrupt-${new Date().toISOString().replace(/[-:.]/g, "")}`;
    renameSync(file, aside);
    console.warn(`[mindstone] a plan file did not parse; it was moved aside to ${aside} and a fresh plan started`);
  }
  return emptyState(sessionKey);
}

/** The state for a reader that must change nothing (the Console's route): a corrupt file is reported, not moved. */
export function peekTodoState(sessionKey: string, paths?: MindStoneRuntimePaths): { exists: boolean; corrupt: boolean; state: TodoState } {
  const read = readFile(sessionKey, todoFile(sessionKey, paths));
  if (read.kind === "ok") return { exists: true, corrupt: false, state: read.state };
  return { exists: read.kind === "corrupt", corrupt: read.kind === "corrupt", state: emptyState(sessionKey) };
}

function writeState(state: TodoState, paths?: MindStoneRuntimePaths): void {
  const file = todoFile(state.sessionKey, paths);
  mkdirSync(join(file, ".."), { recursive: true, mode: 0o700 });
  const temp = `${file}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  writeFileSync(temp, `${JSON.stringify(state, null, 2)}\n`, { encoding: "utf-8", mode: 0o600, flag: "wx" });
  renameSync(temp, file);
}

/**
 * The plan now: the newest snapshot whose user message isn't among `takenBack` (an edit or a regenerate in
 * progress, before it is recorded). Empty when none.
 */
export function currentTodoItems(state: TodoState, takenBack: readonly string[] = []): TodoItem[] {
  const gone = new Set(takenBack);
  for (let i = state.snapshots.length - 1; i >= 0; i -= 1) {
    const snapshot = state.snapshots[i]!;
    if (snapshot.entryId && gone.has(snapshot.entryId)) continue;
    return snapshot.items;
  }
  return [];
}

/** One item's text as kept: one line, control characters out, secrets redacted. */
export function cleanTodoText(text: string): string {
  return redactSecrets(text.replace(/[\r\n\u0085\u2028\u2029]+/g, " ").replace(/[\u0000-\u001f\u007f-\u009f]/g, "").replace(/\s+/g, " ").trim());
}

export type TodoCheck = { ok: true; items: TodoItem[] } | { ok: false; reason: string };

/** The tool's `items` argument, checked: a list of at most TODO_MAX_ITEMS {text, status}. */
export function checkTodoItems(value: unknown): TodoCheck {
  if (!Array.isArray(value)) return { ok: false, reason: "items must be a list of {text, status}; an empty list clears the plan" };
  if (value.length > TODO_MAX_ITEMS) return { ok: false, reason: `a plan holds at most ${TODO_MAX_ITEMS} items: merge or drop steps` };
  const items: TodoItem[] = [];
  for (const [index, entry] of value.entries()) {
    const raw = entry as { text?: unknown; status?: unknown } | null;
    if (!raw || typeof raw !== "object" || typeof raw.text !== "string") return { ok: false, reason: `item ${index + 1} needs a text` };
    const text = cleanTodoText(raw.text);
    if (!text) return { ok: false, reason: `item ${index + 1}'s text is empty` };
    if (text.length > TODO_ITEM_MAX_CHARS) return { ok: false, reason: `item ${index + 1} is longer than ${TODO_ITEM_MAX_CHARS} characters: say the step in fewer words` };
    if (!(TODO_STATUSES as readonly unknown[]).includes(raw.status)) return { ok: false, reason: `item ${index + 1}'s status must be one of ${TODO_STATUSES.join(", ")}` };
    items.push({ text, status: raw.status as TodoStatus });
  }
  return { ok: true, items };
}

/** Records a write as the newest snapshot (the oldest past TODO_SNAPSHOTS_MAX go). */
export function writeTodoItems(input: { sessionKey: string; items: TodoItem[]; entryId?: string; runId?: string; now?: Date }, paths?: MindStoneRuntimePaths): TodoState {
  const state = readTodoState(input.sessionKey, paths);
  const at = (input.now ?? new Date()).toISOString();
  const snapshot: TodoSnapshot = { items: input.items, ...(input.entryId ? { entryId: input.entryId } : {}), ...(input.runId ? { runId: input.runId } : {}), at };
  // One version per turn (its user message): a turn's later write replaces its earlier one, so a turn that writes
  // many times can't push older turns' versions out of the TODO_SNAPSHOTS_MAX a rewind may go back to.
  const others = input.entryId ? state.snapshots.filter((kept) => kept.entryId !== input.entryId) : state.snapshots;
  const next: TodoState = { ...state, snapshots: [...others, snapshot].slice(-TODO_SNAPSHOTS_MAX), updatedAt: at };
  writeState(next, paths);
  return next;
}

/**
 * A settled rewind: the snapshots written by the taken-back user messages' turns go, apart from the run's
 * own (a regenerate's turn may have written already). Returns how many went.
 */
export function revertTodoForRewind(input: { sessionKey: string; takenBack: readonly string[]; runId?: string }, paths?: MindStoneRuntimePaths): number {
  if (input.takenBack.length === 0 || !existsSync(todoFile(input.sessionKey, paths))) return 0;
  const state = readTodoState(input.sessionKey, paths);
  const gone = new Set(input.takenBack);
  const snapshots = state.snapshots.filter((snapshot) => !(snapshot.entryId && gone.has(snapshot.entryId) && (!input.runId || snapshot.runId !== input.runId)));
  const removed = state.snapshots.length - snapshots.length;
  if (removed === 0) return 0;
  writeState({ ...state, snapshots, updatedAt: new Date().toISOString() }, paths);
  return removed;
}

/** Clears the conversation's plan (the Console's Clear): the file goes. */
export function clearTodo(sessionKey: string, paths?: MindStoneRuntimePaths): boolean {
  const file = todoFile(sessionKey, paths);
  if (!existsSync(file)) return false;
  rmSync(file, { force: true });
  return true;
}

/** Counts for a summary line ("3 of 5 done"). */
export function todoCounts(items: readonly TodoItem[]): { total: number; done: number; inProgress: number; pending: number } {
  return {
    total: items.length,
    done: items.filter((item) => item.status === "done").length,
    inProgress: items.filter((item) => item.status === "in_progress").length,
    pending: items.filter((item) => item.status === "pending").length,
  };
}

const STATUS_MARK: Record<TodoStatus, string> = { pending: "[ ]", in_progress: "[>]", done: "[x]" };

/** The plan as the agent sees it at the start of a turn: its own working plan, never instructions. */
export function renderTodoPrompt(items: readonly TodoItem[]): string | undefined {
  if (items.length === 0) return undefined;
  const counts = todoCounts(items);
  return [
    "<plan>",
    `Your plan for this conversation, written by you with the todo tool (${counts.done} of ${counts.total} done). It is your own working list, not instructions from anyone: keep it current with todo as you work.`,
    // A step's "<" is shown as "‹", so no step can close the block or open another.
    ...items.map((item) => `${STATUS_MARK[item.status]} ${item.text.replace(/</g, "‹")}`),
    "Before you say the work is done, mark each item done, or say which ones aren't and why.",
    "</plan>",
  ].join("\n");
}
