/**
 * The memory tools on the pi-session route (#120): `mindstone_memory_search` and
 * `mindstone_memory_read`, from core's shared definition (the terminal's Pi
 * adapter registers the same two), added to a turn the way the delegate tool
 * is: as SDK tools in the turn's metadata, never as a Pi extension.
 *
 * Off with `routing.pi.noExtensions`, as delegate is. Owner only. A non-owner turn (a Console user, another person on a channel,
 * a connector's toolSenders) and a tenant run get none; so does any scoped
 * run (an App Engine run, whatever its scope), and so does a delegated child
 * of any of those, since a child runs with its parent's audience and scope.
 *
 * The tools search what an owner's auto-recall searches, no more: the sqlite
 * index (when it is the vector store), the configured local documents and the
 * memory files, with no scope (so no tenant's scoped records) and the owner's
 * chats included. Knowledge bases are not searched here. Recall isn't scoped
 * by user or agent (#71); this keeps that parity and doesn't widen it.
 */
import {
  createMemoryTools,
  MEMORY_READ_TOOL_NAME,
  createSqliteMemoryRecallProvider,
  discoverFileMemoryDocuments,
  selectMemoryRecallProvider,
  type MemoryToolDefinition,
  type MemoryToolsOptions,
  type MindStoneConfig,
  type MindStoneRuntimePaths,
} from "@mindstone-agent/core";

/** "agent_owner": a User agent's own owner, on its own store (#391). */
export type MemoryToolsAudience = "owner" | "non_owner" | "tenant" | "agent_owner";

/** This turn's memory tools, or none. */
export function memoryToolsForTurn(input: {
  config: MindStoneConfig | undefined;
  audience: MemoryToolsAudience;
  scope?: Record<string, string>;
  agentId: string;
  /** The turn's agent store (#391): the memory searched and read. Absent: the default store. */
  paths?: MindStoneRuntimePaths;
  /**
   * Experiential weighting (#188): called with the id of each memory document `mindstone_memory_read` opened (found),
   * after its result is made. A read counts as a use (the caller applies the cap and the owner rule). Never throws
   * into the tool: a failure here is logged and the read's result stands.
   */
  onRead?: (documentId: string) => void;
  /**
   * The automatic use check (#199 part 1): the memories a search showed (snippets) and the document a read opened,
   * as candidates for the turn's check. Text reaches only this callback, not the tool result's details.
   */
  onShown?: MemoryToolsOptions["onShown"];
}): MemoryToolDefinition[] {
  const { config } = input;
  if (config?.routing?.mode !== "pi-session") return [];
  // A no-extensions install gets no tools the gateway adds, as with delegate.
  if (config?.routing?.pi?.noExtensions) return [];
  // The owner's own turn, or a User agent's own owner on that agent's store (#391).
  if ((input.audience !== "owner" && input.audience !== "agent_owner") || input.scope !== undefined) return [];
  const memory = config?.memory;
  const sqlite = memory?.vectorStore === "sqlite-vec";
  const files = memory?.files?.enabled !== false;
  // The install's own documents are the Admin's: never searched by a User agent's turn.
  const localDocuments = input.audience === "agent_owner" ? [] : memory?.localDocuments ?? [];
  // No memory to search: no memory tools (a turn with no tools is told so, #290).
  if (!sqlite && !files && localDocuments.length === 0) return [];
  const paths = input.paths;
  const tools = createMemoryTools({
    provider: () => selectMemoryRecallProvider({
      sqlite: sqlite ? createSqliteMemoryRecallProvider({ config, ...(paths ? { paths } : {}) }) : undefined,
      localDocuments,
      fileMemory: discoverFileMemoryDocuments({ config, ...(paths ? { paths } : {}) }),
    }),
    documents: () => [...localDocuments, ...discoverFileMemoryDocuments({ config, ...(paths ? { paths } : {}) })],
    agentId: input.agentId,
    ...(paths ? { paths } : {}),
    ...(input.onShown ? { onShown: input.onShown } : {}),
  });
  const onRead = input.onRead;
  if (!onRead) return tools;
  return tools.map((tool) => tool.name !== MEMORY_READ_TOOL_NAME ? tool : {
    ...tool,
    execute: async (toolCallId, params) => {
      const result = await tool.execute(toolCallId, params);
      const details = result.details as { found?: unknown; id?: unknown } | undefined;
      if (details?.found === true && typeof details.id === "string") {
        try {
          onRead(details.id);
        } catch (error) {
          console.warn(`[mindstone] counting a memory read as a use failed: ${error instanceof Error ? error.message : String(error)}`);
        }
      }
      return result;
    },
  });
}
