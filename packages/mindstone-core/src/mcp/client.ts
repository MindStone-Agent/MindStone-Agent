/**
 * A minimal MCP client over the Streamable HTTP transport: enough to list a
 * server's tools and call one. Nothing else of MCP is spoken: no resources,
 * prompts, sampling or elicitation, and no stdio.
 *
 * Per the transport (specification 2025-06-18, basic/transports):
 * - every JSON-RPC message is its own POST, with an Accept header naming both
 *   application/json and text/event-stream;
 * - a request is answered with one JSON object or with an SSE stream that
 *   carries the response (other messages on the stream are ignored);
 * - `initialize` comes first, then the `notifications/initialized`
 *   notification; the server's `Mcp-Session-Id`, when it sends one, and the
 *   negotiated `MCP-Protocol-Version` go on every later request;
 * - a 404 for a request that carried a session id means the session is gone:
 *   the client initializes again, once.
 *
 * Every call is bounded: one deadline for the whole exchange, a cap on each
 * response body, a cap on pages and tools listed. A redirect is an error, so
 * the bearer token only ever reaches the address that was configured.
 */

export const MCP_PROTOCOL_VERSION = "2025-06-18";
/** Versions this client speaks; a server that answers any other is refused. */
const SUPPORTED_PROTOCOL_VERSIONS = new Set(["2025-06-18", "2025-03-26"]);
const MAX_RESPONSE_BYTES = 1024 * 1024;
const MAX_LIST_PAGES = 10;
const MAX_TOOLS = 200;

export type McpTarget = {
  /** The server's MCP endpoint. */
  url: string;
  /** Sent as `Authorization: Bearer <token>`. */
  bearer?: string;
};

export type McpTool = {
  name: string;
  description?: string;
  inputSchema: unknown;
};

export type McpCallResult = {
  /** The result's text parts, joined. Non-text parts are named, not included. */
  text: string;
  /** The server marked the result as a tool error. */
  isError: boolean;
};

export type McpOptions = {
  /** For the whole exchange: initialize, the call, and paging. */
  timeoutMs?: number;
  fetchImpl?: typeof fetch;
  clientVersion?: string;
};

export type McpErrorCode = "timeout" | "http" | "protocol" | "too_large" | "rpc" | "network";

export class McpClientError extends Error {
  readonly code: McpErrorCode;
  constructor(message: string, code: McpErrorCode) {
    super(message);
    this.name = "McpClientError";
    this.code = code;
  }
}

type JsonRpcResponse = { jsonrpc?: unknown; id?: unknown; result?: unknown; error?: { code?: unknown; message?: unknown } };

type Session = {
  target: McpTarget;
  fetchImpl: typeof fetch;
  signal: AbortSignal;
  clientVersion: string;
  sessionId?: string;
  protocolVersion?: string;
  nextId: number;
};

async function readCapped(response: Response): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > MAX_RESPONSE_BYTES) {
      await reader.cancel().catch(() => undefined);
      throw new McpClientError("the server's answer is larger than 1 MiB", "too_large");
    }
    chunks.push(value);
  }
  return Buffer.concat(chunks).toString("utf-8");
}

/** The JSON-RPC response with this id from an SSE body; other events are ignored. */
export function responseFromSse(body: string, id: number): JsonRpcResponse | undefined {
  for (const event of body.split(/\r?\n\r?\n/)) {
    const data = event
      .split(/\r?\n/)
      .filter((line) => line.startsWith("data:"))
      .map((line) => line.slice(5).replace(/^ /, ""))
      .join("\n");
    if (!data) continue;
    let message: unknown;
    try {
      message = JSON.parse(data);
    } catch {
      continue;
    }
    if (typeof message === "object" && message !== null && (message as JsonRpcResponse).id === id && ("result" in message || "error" in message)) {
      return message as JsonRpcResponse;
    }
  }
  return undefined;
}

function headersFor(session: Session): Record<string, string> {
  return {
    "content-type": "application/json",
    accept: "application/json, text/event-stream",
    ...(session.target.bearer ? { authorization: `Bearer ${session.target.bearer}` } : {}),
    ...(session.sessionId ? { "mcp-session-id": session.sessionId } : {}),
    ...(session.protocolVersion ? { "mcp-protocol-version": session.protocolVersion } : {}),
  };
}

async function post(session: Session, message: Record<string, unknown>): Promise<Response> {
  try {
    return await session.fetchImpl(session.target.url, {
      method: "POST",
      headers: headersFor(session),
      body: JSON.stringify(message),
      redirect: "error",
      signal: session.signal,
    });
  } catch (error) {
    if (session.signal.aborted) throw new McpClientError("the server did not answer in time", "timeout");
    // A fetch failure's message can name the address; the address is the admin's own, a key never is in it.
    throw new McpClientError(`could not reach the server (${error instanceof Error ? error.name : "error"})`, "network");
  }
}

class SessionGone extends Error {}

async function request(session: Session, method: string, params: Record<string, unknown> | undefined): Promise<unknown> {
  const id = session.nextId++;
  const response = await post(session, { jsonrpc: "2.0", id, method, ...(params ? { params } : {}) });
  if (response.status === 404 && session.sessionId) {
    await response.body?.cancel().catch(() => undefined);
    throw new SessionGone();
  }
  if (!response.ok) {
    await response.body?.cancel().catch(() => undefined);
    throw new McpClientError(`the server answered HTTP ${response.status} to ${method}`, "http");
  }
  let body: string;
  try {
    body = await readCapped(response);
  } catch (error) {
    if (error instanceof McpClientError) throw error;
    if (session.signal.aborted) throw new McpClientError("the server did not answer in time", "timeout");
    throw new McpClientError("the server's answer could not be read", "network");
  }
  const type = (response.headers.get("content-type") ?? "").toLowerCase();
  let message: JsonRpcResponse | undefined;
  if (type.includes("text/event-stream")) {
    message = responseFromSse(body, id);
  } else {
    try {
      const parsed = JSON.parse(body) as JsonRpcResponse;
      if (typeof parsed === "object" && parsed !== null && parsed.id === id) message = parsed;
    } catch {
      message = undefined;
    }
  }
  if (!message) throw new McpClientError(`the server's answer to ${method} is not a JSON-RPC response`, "protocol");
  if (message.error) {
    const text = typeof message.error.message === "string" ? message.error.message.slice(0, 300) : "no message";
    throw new McpClientError(`the server refused ${method}: ${text}`, "rpc");
  }
  if (method === "initialize") {
    const sessionId = response.headers.get("mcp-session-id");
    // Visible ASCII only, as the transport requires; anything else is not echoed.
    if (sessionId && /^[\x21-\x7e]{1,512}$/.test(sessionId)) session.sessionId = sessionId;
  }
  return message.result;
}

async function initialize(session: Session): Promise<void> {
  session.sessionId = undefined;
  session.protocolVersion = undefined;
  const result = await request(session, "initialize", {
    protocolVersion: MCP_PROTOCOL_VERSION,
    capabilities: {},
    clientInfo: { name: "mindstone-agent", version: session.clientVersion },
  }) as { protocolVersion?: unknown } | undefined;
  const version = typeof result?.protocolVersion === "string" ? result.protocolVersion : "";
  if (!SUPPORTED_PROTOCOL_VERSIONS.has(version)) {
    throw new McpClientError(`the server speaks MCP ${version || "(no version)"}, which this client does not`, "protocol");
  }
  session.protocolVersion = version;
  const accepted = await post(session, { jsonrpc: "2.0", method: "notifications/initialized" });
  await accepted.body?.cancel().catch(() => undefined);
  if (!accepted.ok) throw new McpClientError(`the server answered HTTP ${accepted.status} to notifications/initialized`, "http");
}

/** Ends the session, best effort: a server may not allow it, and nothing depends on it. */
async function close(session: Session): Promise<void> {
  if (!session.sessionId) return;
  try {
    const response = await session.fetchImpl(session.target.url, { method: "DELETE", headers: headersFor(session), redirect: "error", signal: AbortSignal.timeout(2_000) });
    await response.body?.cancel().catch(() => undefined);
  } catch {
    // Nothing to do.
  }
}

async function withSession<T>(target: McpTarget, options: McpOptions, run: (call: (method: string, params?: Record<string, unknown>) => Promise<unknown>) => Promise<T>): Promise<T> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? 30_000);
  const session: Session = {
    target,
    fetchImpl: options.fetchImpl ?? fetch,
    signal: controller.signal,
    clientVersion: options.clientVersion ?? "0",
    nextId: 1,
  };
  try {
    await initialize(session);
    let reinitialized = false;
    const call = async (method: string, params?: Record<string, unknown>): Promise<unknown> => {
      try {
        return await request(session, method, params);
      } catch (error) {
        if (!(error instanceof SessionGone) || reinitialized) {
          if (error instanceof SessionGone) throw new McpClientError("the server dropped the session twice", "protocol");
          throw error;
        }
        reinitialized = true;
        await initialize(session);
        return await request(session, method, params);
      }
    };
    return await run(call);
  } catch (error) {
    if (error instanceof SessionGone) throw new McpClientError("the server dropped the session", "protocol");
    throw error;
  } finally {
    clearTimeout(timer);
    await close(session);
  }
}

/** The server's tools: every page, up to 10 pages and 200 tools. */
export async function mcpListTools(target: McpTarget, options: McpOptions = {}): Promise<McpTool[]> {
  return withSession(target, options, async (call) => {
    const tools: McpTool[] = [];
    let cursor: string | undefined;
    for (let page = 0; page < MAX_LIST_PAGES; page += 1) {
      const result = await call("tools/list", cursor ? { cursor } : undefined) as { tools?: unknown; nextCursor?: unknown } | undefined;
      for (const entry of Array.isArray(result?.tools) ? result.tools : []) {
        const record = typeof entry === "object" && entry !== null ? entry as Record<string, unknown> : {};
        if (typeof record.name !== "string" || !record.name) continue;
        tools.push({
          name: record.name,
          ...(typeof record.description === "string" ? { description: record.description } : {}),
          inputSchema: typeof record.inputSchema === "object" && record.inputSchema !== null ? record.inputSchema : { type: "object" },
        });
        if (tools.length >= MAX_TOOLS) return tools;
      }
      cursor = typeof result?.nextCursor === "string" && result.nextCursor ? result.nextCursor : undefined;
      if (!cursor) break;
    }
    return tools;
  });
}

/** One tool call. Text parts are joined; other parts are named by type. */
export async function mcpCallTool(target: McpTarget, name: string, args: Record<string, unknown>, options: McpOptions = {}): Promise<McpCallResult> {
  return withSession(target, options, async (call) => {
    const result = await call("tools/call", { name, arguments: args }) as { content?: unknown; isError?: unknown; structuredContent?: unknown } | undefined;
    const parts: string[] = [];
    for (const item of Array.isArray(result?.content) ? result.content : []) {
      const record = typeof item === "object" && item !== null ? item as Record<string, unknown> : {};
      if (record.type === "text" && typeof record.text === "string") parts.push(record.text);
      else if (typeof record.type === "string") parts.push(`[${record.type.slice(0, 40)} content not shown]`);
    }
    if (parts.length === 0 && result?.structuredContent !== undefined) parts.push(JSON.stringify(result.structuredContent));
    return { text: parts.join("\n"), isError: result?.isError === true };
  });
}
