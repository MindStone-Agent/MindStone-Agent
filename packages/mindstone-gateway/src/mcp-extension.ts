/**
 * The agent's MCP tools: the tools an admin has allowed, on the servers an
 * admin has added (core mcp/registry.ts), registered into an owner turn's Pi
 * session. A turn that isn't the owner's never gets this extension.
 *
 * What the model reads for each tool is the description and schema pinned
 * when the admin allowed it. A call goes to the address the admin gave, checked
 * again at call time, with the stored secret as a bearer token; it is bounded
 * in time, in number per session and in the size of what comes back, and what
 * comes back is framed as outside content.
 */
import {
  MCP_CALL_TIMEOUT_MS,
  MCP_MAX_CALLS_PER_SESSION,
  McpClientError,
  frameMcpResult,
  mcpArgumentsRefusal,
  mcpCallTool,
  mcpPinnedToolIsIntact,
  parseMcpServerUrl,
  readMcpRegistry,
  type McpPinnedTool,
  type McpResultFile,
  type McpServerEntry,
  type MindStoneRuntimePaths,
} from "@mindstone-agent/core";

type PiToolResult = { content: Array<{ type: "text"; text: string }>; details?: Record<string, unknown> };

type PiToolDefinition = {
  name: string;
  label: string;
  description: string;
  parameters: unknown;
  /** Called with a call's arguments before the runtime checks them against `parameters`; a throw ends the call as an error. */
  prepareArguments?(args: unknown): unknown;
  execute(toolCallId: string, params: Record<string, unknown>, signal?: AbortSignal): Promise<PiToolResult>;
};

/** The part of Pi's extension API this needs. */
type McpExtensionApi = { registerTool?(tool: PiToolDefinition): void };

export type McpExtensionOptions = {
  paths: Pick<MindStoneRuntimePaths, "dataDir">;
  /** MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1 on the gateway host: private-network servers are allowed. */
  allowPrivateHosts: boolean;
  /**
   * A stored secret's value, read when a call is made, with the gateway's own
   * guards (a regular file, never a gateway credential or a connector's
   * token, and owned by this server: the stored secret ownership rule). Undefined
   * when it is missing or refused.
   */
  readSecret(name: string, serverId: string, url: string): string | undefined;
  /** Recorded for each call: the server, the tool and how it ended. Never arguments or results. */
  onCall?(event: { server: string; tool: string; outcome: "ok" | "tool_error" | "refused" | "failed"; reason?: string; ms: number }): void;
  callTool?: typeof mcpCallTool;
  /**
   * Files out (#219): stores a file an allowed tool returned and gives back the line the model reads
   * ("stored <name>, <size>: <link>"), written by the gateway. Without it, files are not kept.
   */
  storeFile?(file: McpResultFile, from: { server: string; tool: string }): { ok: true; line: string } | { ok: false; reason: string };
};

/** At most this many files are stored from one turn's MCP calls (#219). */
export const MCP_MAX_FILES_PER_SESSION = 3;

function text(value: string, details?: Record<string, unknown>): PiToolResult {
  return { content: [{ type: "text", text: value }], ...(details ? { details } : {}) };
}

/**
 * The tools to register, read from the registry now. An unreadable registry
 * gives none. A tool whose name or pinned text doesn't match its own hash (a
 * list edited by hand) is left out.
 */
export function mcpToolsToRegister(paths: Pick<MindStoneRuntimePaths, "dataDir">): Array<{ server: McpServerEntry; tool: McpPinnedTool }> {
  let servers: McpServerEntry[];
  try {
    servers = readMcpRegistry(paths).servers;
  } catch {
    return [];
  }
  const seen = new Set<string>();
  const out: Array<{ server: McpServerEntry; tool: McpPinnedTool }> = [];
  for (const server of servers) {
    for (const tool of server.tools) {
      // The registry refuses a second tool with the same agent name; a hand-edited file doesn't get to add one.
      if (seen.has(tool.agentName) || !mcpPinnedToolIsIntact(server.id, tool)) continue;
      seen.add(tool.agentName);
      out.push({ server, tool });
    }
  }
  return out;
}

/** The extension for an owner turn's Pi session. */
export function mcpExtensionFactory(options: McpExtensionOptions): (api: McpExtensionApi) => void {
  return (api) => {
    if (typeof api.registerTool !== "function") return;
    const callTool = options.callTool ?? mcpCallTool;
    let calls = 0;
    // Every file this turn tries to store counts, kept or not, so a file that fails can't buy another try.
    let fileAttempts = 0;
    /** The gateway's own lines for the files a result carried: stored, or why not. */
    const fileLines = (result: { files?: McpResultFile[]; fileRefusals?: string[] }, from: { server: string; tool: string }): string[] => {
      const lines: string[] = [];
      let overCap = 0;
      for (const file of result.files ?? []) {
        if (!options.storeFile) { lines.push("[a file was returned; files aren't kept here]"); break; }
        if (fileAttempts >= MCP_MAX_FILES_PER_SESSION) { overCap += 1; continue; }
        fileAttempts += 1;
        const stored = options.storeFile(file, from);
        lines.push(stored.ok ? stored.line : `[a file was returned and not kept: ${stored.reason}]`);
      }
      if (overCap) lines.push(`[${overCap} more file${overCap === 1 ? " was" : "s were"} returned and not kept: this turn has already handled ${MCP_MAX_FILES_PER_SESSION} files, the most allowed]`);
      for (const reason of (result.fileRefusals ?? []).slice(0, 5)) lines.push(`[a file was returned and not kept: ${reason}]`);
      return lines;
    };
    for (const { server, tool } of mcpToolsToRegister(options.paths)) {
      api.registerTool({
        name: tool.agentName,
        label: `${server.id}: ${tool.name}`,
        description: `A tool of the MCP server "${server.id}", an outside system. ${tool.description}`.trim(),
        parameters: tool.inputSchema,
        // The runtime checks the arguments against the schema inside the gateway, at a cost of the
        // schema's size times the values in the arguments. This runs first and bounds the second.
        prepareArguments: (args) => {
          const why = mcpArgumentsRefusal(args);
          if (!why) return args;
          options.onCall?.({ server: server.id, tool: tool.name, outcome: "refused", reason: "arguments", ms: 0 });
          throw new Error(`Not called: ${why}.`);
        },
        execute: async (_toolCallId, params, signal) => {
          const started = Date.now();
          const done = (outcome: "ok" | "tool_error" | "refused" | "failed", reason?: string) => {
            options.onCall?.({ server: server.id, tool: tool.name, outcome, ...(reason ? { reason } : {}), ms: Date.now() - started });
          };
          calls += 1;
          if (calls > MCP_MAX_CALLS_PER_SESSION) {
            done("refused", "call_cap");
            return text(`Not called: this turn has already made ${MCP_MAX_CALLS_PER_SESSION} MCP tool calls, the most allowed.`, { error: "call_cap" });
          }
          // The address was checked when the admin added it; it is checked again here, so a
          // hand-edited list or a changed host policy can't send a call somewhere else.
          const url = parseMcpServerUrl(server.url, "url", { allowPrivateHosts: options.allowPrivateHosts });
          if ("error" in url) {
            done("refused", "address");
            return text(`Not called: the address of the MCP server "${server.id}" isn't allowed (${url.error}).`, { error: "address" });
          }
          let bearer: string | undefined;
          if (server.secret) {
            // Sent only to the address the token was entered for (the stored secret ownership rule).
            bearer = options.readSecret(server.secret, server.id, url.toString());
            if (!bearer) {
              done("refused", "no_secret");
              return text(`Not called: the stored secret for the MCP server "${server.id}" is missing or can't be used.`, { error: "no_secret" });
            }
          }
          if (signal?.aborted) {
            done("refused", "aborted");
            return text("Not called: the turn was stopped.", { error: "aborted" });
          }
          try {
            const result = await callTool({ url: url.toString(), ...(bearer ? { bearer } : {}) }, tool.name, params ?? {}, { timeoutMs: MCP_CALL_TIMEOUT_MS, ...(signal ? { signal } : {}) });
            done(result.isError ? "tool_error" : "ok");
            // A file in the result is stored by the gateway; the model reads the gateway's line about it,
            // never the bytes (#219). A tool error keeps nothing.
            const lines = result.isError ? [] : fileLines(result, { server: server.id, tool: tool.name });
            const framed = frameMcpResult(server.id, tool.name, result.text, result.isError);
            // The gateway's lines go before the frame, outside it: the server's text can't push them out
            // of view (the frame is cut to a size), and a look-alike line inside the frame is the server's.
            const head = lines.length ? `MindStone kept these files from the result (written by MindStone, not by the server). Give the user each file's Markdown link exactly as written below, not inside code or backticks:\n${lines.join("\n")}\n\n` : "";
            return text(head + framed, { server: server.id, tool: tool.name, isError: result.isError, ...(lines.length ? { files: lines.length } : {}) });
          } catch (error) {
            if (signal?.aborted) {
              done("failed", "aborted");
              return text("The call was stopped with the turn.", { error: "aborted" });
            }
            const reason = error instanceof McpClientError ? error.code : "error";
            done("failed", reason);
            // The client's own words name the method, an HTTP status or a JSON-RPC code: never the
            // token, and never text the server sent.
            const why = error instanceof McpClientError ? error.message : "the call failed";
            return text(`The MCP server "${server.id}" did not answer ${tool.name}: ${why}.`, { error: reason });
          }
        },
      });
    }
  };
}
