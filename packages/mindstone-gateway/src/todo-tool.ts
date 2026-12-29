/**
 * The `todo` tool (#342 item 3): the agent's plan for the conversation, which it writes and keeps current,
 * placed in the conversation's next turns and shown in the Console beside the chat.
 *
 * Enforced here, in code, whatever the model is told:
 * - Offered on the pi-session route only, never with routing.pi.noExtensions, never on a scoped turn, never
 *   on a delegated child's turn (its level doesn't carry its parent's, and a child's plan has no one to show it to), and only to `tools.todo.audiences`
 *   (the owner by default). `tools.todo.enabled` false takes it away.
 * - Each call replaces the whole list (at most TODO_MAX_ITEMS items of TODO_ITEM_MAX_CHARS); text is one line,
 *   secrets redacted, and with data classification on, what the detectors find is masked. The same masking is
 *   applied again when the plan is read (into the prompt, or by the Console), so a plan written before a
 *   detector was added is masked too.
 * - At most TODO_MAX_CALLS_PER_TURN calls a turn.
 * - Each write is a snapshot naming the turn's user message, so an edit or a regenerate takes the plan back
 *   with it (core's revertTodoForRewind; the turn before it's recorded sees the plan without them).
 * - One transcript event per write (`todo_update`): the counts and the call id, no item text.
 */
import {
  TODO_ITEM_MAX_CHARS,
  TODO_MAX_CALLS_PER_TURN,
  TODO_MAX_ITEMS,
  TODO_STATUSES,
  TODO_TOOL_NAME,
  checkTodoItems,
  classificationPolicyFor,
  currentTodoItems,
  detectClassified,
  maskDetectorHits,
  peekTodoState,
  policyDetectorOptions,
  readTodoState,
  renderTodoPrompt,
  todoCounts,
  todoSettings,
  writeTodoItems,
  type MemoryToolDefinition,
  type MemoryToolResult,
  type MindStoneConfig,
  type MindStoneRuntimePaths,
  type TodoItem,
  type TranscriptEntry,
} from "@mindstone-agent/core";

export type TodoTurn = {
  config: MindStoneConfig | undefined;
  /** The routing mode the turn runs on. */
  mode: string;
  audience: string;
  scope?: Record<string, string>;
  delegateChild: boolean;
  sessionKey: string;
  agentId: string;
  runId: string;
  /** The transcript entry id of this turn's user message (the newest user entry), when it has one. */
  entryId?: string;
  source?: TranscriptEntry["source"];
};

export type TodoDeps = {
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown> }) => void;
  paths?: MindStoneRuntimePaths;
  now?: () => Date;
};

/** Whether this turn may have the todo tool (and so whether its plan is placed in the prompt). */
export function todoTurnAllowed(turn: Pick<TodoTurn, "config" | "mode" | "audience" | "scope" | "delegateChild">): boolean {
  const settings = todoSettings(turn.config);
  if (!settings.enabled) return false;
  if (turn.mode !== "pi-session") return false;
  if (turn.config?.routing?.pi?.noExtensions === true) return false;
  if (turn.scope !== undefined) return false;
  if (turn.delegateChild) return false;
  // A User agent's own owner (#391, design §5.3): on whenever the tool is, whatever tools.todo.audiences lists.
  if (turn.audience === "agent_owner") return true;
  return (settings.audiences as readonly string[]).includes(turn.audience);
}

/** The masking for plan text: what the policy's detectors find, when classification is on. */
export function todoMasker(config: MindStoneConfig | undefined): (text: string) => string {
  const loaded = classificationPolicyFor(config);
  if (!loaded.enabled) return (text) => text;
  const options = policyDetectorOptions(loaded.policy);
  return (text) => maskDetectorHits(text, detectClassified(text, options));
}

export function maskTodoItems(items: readonly TodoItem[], mask: (text: string) => string): TodoItem[] {
  return items.map((item) => ({ ...item, text: mask(item.text) }));
}

/** The plan for this turn's prompt, without the snapshots of messages a rewind in this turn takes back. Fails open. */
export function todoPromptFor(turn: Pick<TodoTurn, "config" | "mode" | "audience" | "scope" | "delegateChild" | "sessionKey">, takenBack: readonly string[], paths?: MindStoneRuntimePaths): { promptText: string } | undefined {
  if (!todoTurnAllowed(turn)) return undefined;
  try {
    const peeked = peekTodoState(turn.sessionKey, paths);
    if (!peeked.exists || peeked.corrupt) return undefined;
    const text = renderTodoPrompt(maskTodoItems(currentTodoItems(peeked.state, takenBack), todoMasker(turn.config)));
    return text ? { promptText: text } : undefined;
  } catch (error) {
    console.warn(`[mindstone] the plan was left out of this turn: ${error instanceof Error ? error.message : String(error)}`);
    return undefined;
  }
}

const STATUS_WORD: Record<TodoItem["status"], string> = { pending: "to do", in_progress: "in progress", done: "done" };

function result(text: string, details: Record<string, unknown>): MemoryToolResult {
  return { content: [{ type: "text", text }], details };
}

const TODO_PARAMETERS = {
  type: "object",
  properties: {
    items: {
      type: "array",
      description: `The whole plan, in order (at most ${TODO_MAX_ITEMS} steps). Each call replaces the plan; an empty list clears it.`,
      items: {
        type: "object",
        properties: {
          text: { type: "string", description: `One step, in a few words (at most ${TODO_ITEM_MAX_CHARS} characters).` },
          // No enum: the status is checked in code, so a wrong one gets a clear answer.
          status: { type: "string", description: `One of ${TODO_STATUSES.join(", ")}. Keep one step in_progress while you work on it.` },
        },
        required: ["text", "status"],
      },
    },
  },
  required: ["items"],
} as const;

/** The todo tool for this turn, or none. */
export function todoToolsForTurn(turn: TodoTurn, deps: TodoDeps): MemoryToolDefinition[] {
  if (!todoTurnAllowed(turn)) return [];
  const mask = todoMasker(turn.config);
  let calls = 0;
  return [{
    name: TODO_TOOL_NAME,
    label: "Plan",
    description: "Call this first, before searching or answering, when the request asks for three or more things you will produce or do yourself: write the whole plan (each step pending, in_progress or done), then work through it and call todo again to mark each step done. Each call replaces the plan; the user sees it beside the chat. Not for one-step requests or the user's own plans or chores.",
    parameters: TODO_PARAMETERS,
    async execute(toolCallId, params) {
      calls += 1;
      if (calls > TODO_MAX_CALLS_PER_TURN) return result(`Not saved: this turn already made ${TODO_MAX_CALLS_PER_TURN} todo calls, the most one turn may make.`, { error: "over_cap" });
      const checked = checkTodoItems((params as { items?: unknown } | undefined)?.items);
      if (!checked.ok) return result(`Not saved: ${checked.reason}.`, { error: "invalid" });
      const items = maskTodoItems(checked.items, mask);
      try {
        writeTodoItems({ sessionKey: turn.sessionKey, items, ...(turn.entryId ? { entryId: turn.entryId } : {}), runId: turn.runId, ...(deps.now ? { now: deps.now() } : {}) }, deps.paths);
      } catch (error) {
        console.warn(`[mindstone] the plan was not saved: ${error instanceof Error ? error.message : String(error)}`);
        return result("Not saved: the plan could not be written (an error on the gateway).", { error: "write_failed" });
      }
      const counts = todoCounts(items);
      deps.appendEvent({
        sessionKey: turn.sessionKey,
        agentId: turn.agentId,
        runId: turn.runId,
        ...(turn.source ? { source: turn.source } : {}),
        text: `Plan: ${counts.done} of ${counts.total} done.`,
        metadata: { event: "todo_update", toolCallId, ...counts },
      });
      if (items.length === 0) return result("Plan cleared.", { ...counts });
      return result([`Plan saved (${counts.done} of ${counts.total} done):`, ...items.map((item, index) => `${index + 1}. ${item.text} (${STATUS_WORD[item.status]})`)].join("\n"), { ...counts });
    },
  }];
}

/** The plan as the Console shows it: masked, with counts. */
export function todoForConsole(config: MindStoneConfig | undefined, sessionKey: string, paths?: MindStoneRuntimePaths): { exists: boolean; corrupt: boolean; items: TodoItem[]; counts: ReturnType<typeof todoCounts>; updatedAt?: string } {
  const peeked = peekTodoState(sessionKey, paths);
  const items = peeked.exists && !peeked.corrupt ? maskTodoItems(currentTodoItems(peeked.state), todoMasker(config)) : [];
  return { exists: peeked.exists, corrupt: peeked.corrupt, items, counts: todoCounts(items), ...(peeked.state.updatedAt ? { updatedAt: peeked.state.updatedAt } : {}) };
}

export { readTodoState };
