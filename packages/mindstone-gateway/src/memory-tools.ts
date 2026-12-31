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
  MEMORY_SEARCH_TOOL_NAME,
  createSqliteMemoryRecallProvider,
  discoverFileMemoryDocuments,
  selectMemoryRecallProvider,
  type MemoryToolDefinition,
  type MindStoneConfig,
  type ShownMemory,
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
   * What each memory tool brought up, one callback for both of its readers: called with the memory ids each
   * `mindstone_memory_search` showed (its chunk ids) and the id of the document each `mindstone_memory_read` opened,
   * after the result is made. The person's own marks (#188) record the ids in the conversation; the automatic use check
   * (#199 part 1) takes `memories`, the same memories as shown (a search's snippets, a read's document), as candidates.
   * Their text reaches only this callback, not the tool result's details. A failure here is logged; the tool's result
   * stands.
   */
  onFound?: (found: { tool: "search" | "read"; ids: string[]; memories: ShownMemory[] }) => void;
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
  const onRead = input.onRead;
  const onFound = input.onFound;
  // The memories a tool showed, as core reports them during the call (with their text), by tool and id (a search's
  // chunk id, a read's document id), taken when the call's ids are reported below.
  const shownById = new Map<string, ShownMemory>();
  const shownKey = (tool: "search" | "read", id: string) => `${tool}\u0000${id}`;
  const tools = createMemoryTools({
    provider: () => selectMemoryRecallProvider({
      sqlite: sqlite ? createSqliteMemoryRecallProvider({ config, ...(paths ? { paths } : {}) }) : undefined,
      localDocuments,
      fileMemory: discoverFileMemoryDocuments({ config, ...(paths ? { paths } : {}) }),
    }),
    documents: () => [...localDocuments, ...discoverFileMemoryDocuments({ config, ...(paths ? { paths } : {}) })],
    agentId: input.agentId,
    ...(paths ? { paths } : {}),
    ...(onFound
      ? { onShown: ({ tool, memories }: { tool: "search" | "read"; memories: ShownMemory[] }) => { for (const memory of memories) shownById.set(shownKey(tool, tool === "search" ? memory.chunkId : memory.id), memory); } }
      : {}),
  });
  if (!onRead && !onFound) return tools;
  const found = (tool: "search" | "read", ids: string[]) => {
    if (!onFound || ids.length === 0) return;
    const memories: ShownMemory[] = [];
    for (const id of ids) {
      const memory = shownById.get(shownKey(tool, id));
      if (memory) memories.push(memory);
      shownById.delete(shownKey(tool, id));
    }
    try {
      onFound({ tool, ids, memories });
    } catch (error) {
      console.warn(`[mindstone] recording what a memory ${tool} found failed: ${error instanceof Error ? error.message : String(error)}`);
    }
  };
  return tools.map((tool) => tool.name !== MEMORY_READ_TOOL_NAME && tool.name !== MEMORY_SEARCH_TOOL_NAME ? tool : {
    ...tool,
    execute: async (toolCallId, params) => {
      const result = await tool.execute(toolCallId, params);
      if (tool.name === MEMORY_SEARCH_TOOL_NAME) {
        const shown = (result.details as { hitIds?: unknown } | undefined)?.hitIds;
        found("search", Array.isArray(shown) ? shown.filter((id): id is string => typeof id === "string" && id.length > 0 && id.length <= 1024) : []);
        return result;
      }
      const details = result.details as { found?: unknown; id?: unknown } | undefined;
      if (details?.found === true && typeof details.id === "string") {
        if (onRead) {
          try {
            onRead(details.id);
          } catch (error) {
            console.warn(`[mindstone] counting a memory read as a use failed: ${error instanceof Error ? error.message : String(error)}`);
          }
        }
        found("read", [details.id]);
      }
      return result;
    },
  });
}
