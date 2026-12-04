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
import { lstatSync, readFileSync } from "node:fs";
import { resolve as resolvePath } from "node:path";

import {
  MCP_CALL_TIMEOUT_MS,
  MCP_MAX_CALLS_PER_SESSION,
  McpClientError,
  frameMcpResult,
  mcpCallTool,
  parseEnterpriseUrl,
  readMcpRegistry,
  type McpPinnedTool,
  type McpServerEntry,
  type MindStoneRuntimePaths,
} from "@mindstone-agent/core";

type PiToolResult = { content: Array<{ type: "text"; text: string }>; details?: Record<string, unknown> };

type PiToolDefinition = {
  name: string;
  label: string;
  description: string;
  parameters: unknown;
  execute(toolCallId: string, params: Record<string, unknown>, signal?: AbortSignal): Promise<PiToolResult>;
};

/** The part of Pi's extension API this needs. */
type McpExtensionApi = { registerTool?(tool: PiToolDefinition): void };

export type McpExtensionOptions = {
  paths: Pick<MindStoneRuntimePaths, "dataDir">;
  /** MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1 on the gateway host: private-network servers are allowed. */
  allowPrivateHosts: boolean;
  /** Recorded for each call: the server, the tool and how it ended. Never arguments or results. */
  onCall?(event: { server: string; tool: string; outcome: "ok" | "tool_error" | "refused" | "failed"; reason?: string; ms: number }): void;
  callTool?: typeof mcpCallTool;
};

function text(value: string, details?: Record<string, unknown>): PiToolResult {
  return { content: [{ type: "text", text: value }], ...(details ? { details } : {}) };
}

/** A stored secret's value: a regular file under <dataDir>/secrets, never a link. */
function storedSecret(paths: Pick<MindStoneRuntimePaths, "dataDir">, name: string): string | undefined {
  const dir = resolvePath(`${paths.dataDir}/secrets`);
  const path = resolvePath(dir, name);
  if (!path.startsWith(`${dir}/`)) return undefined;
  try {
    if (!lstatSync(path).isFile()) return undefined;
    return readFileSync(path, "utf-8").trim() || undefined;
  } catch {
    return undefined;
  }
}

/** The tools to register, read from the registry now. An unreadable registry gives none. */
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
      if (seen.has(tool.agentName)) continue;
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
    for (const { server, tool } of mcpToolsToRegister(options.paths)) {
      api.registerTool({
        name: tool.agentName,
        label: `${server.id}: ${tool.name}`,
        description: `A tool of the MCP server "${server.id}", an outside system. ${tool.description}`.trim(),
        parameters: tool.inputSchema,
        execute: async (_toolCallId, params, signal) => {
          const started = Date.now();
          const done = (outcome: "ok" | "tool_error" | "refused" | "failed", reason?: string) => {
            options.onCall?.({ server: server.id, tool: tool.name, outcome, ...(reason ? { reason } : {}), ms: Date.now() - started });
          };
          calls += 1;
          if (calls > MCP_MAX_CALLS_PER_SESSION) {
            done("refused", "call_cap");
            return text(`Not called: this conversation turn has already made ${MCP_MAX_CALLS_PER_SESSION} MCP tool calls, the most allowed.`, { error: "call_cap" });
          }
          // The address was checked when the admin added it; it is checked again here, so a
          // hand-edited list or a changed host policy can't send a call somewhere else.
          const url = parseEnterpriseUrl(server.url, "url", { allowPrivateHosts: options.allowPrivateHosts });
          if ("error" in url) {
            done("refused", "address");
            return text(`Not called: the address of the MCP server "${server.id}" isn't allowed (${url.error}).`, { error: "address" });
          }
          let bearer: string | undefined;
          if (server.secret) {
            bearer = storedSecret(options.paths, server.secret);
            if (!bearer) {
              done("refused", "no_secret");
              return text(`Not called: the stored secret for the MCP server "${server.id}" is missing.`, { error: "no_secret" });
            }
          }
          if (signal?.aborted) {
            done("refused", "aborted");
            return text("Not called: the turn was stopped.", { error: "aborted" });
          }
          try {
            const result = await callTool({ url: url.toString(), ...(bearer ? { bearer } : {}) }, tool.name, params ?? {}, { timeoutMs: MCP_CALL_TIMEOUT_MS });
            done(result.isError ? "tool_error" : "ok");
            return text(frameMcpResult(server.id, tool.name, result.text, result.isError), { server: server.id, tool: tool.name, isError: result.isError });
          } catch (error) {
            const reason = error instanceof McpClientError ? error.code : "error";
            done("failed", reason);
            // The client's own words name the method and the HTTP status, never the token. A
            // refusal's text is the server's, so it is not passed on.
            const why = error instanceof McpClientError && error.code !== "rpc" ? error.message : error instanceof McpClientError ? "the server refused the call" : "the call failed";
            return text(`The MCP server "${server.id}" did not answer ${tool.name}: ${why}.`, { error: reason });
          }
        },
      });
    }
  };
}
