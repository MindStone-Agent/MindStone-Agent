/**
 * A minimal MCP client over the Streamable HTTP transport: enough to list a
 * server's tools and call one. Nothing else of MCP is spoken: no resources,
 * prompts, sampling or elicitation, and no stdio.
 *
 * Per the transport (specification 2025-06-18, basic/transports):
 * - every JSON-RPC message is its own POST, with an Accept header naming both
 *   application/json and text/event-stream;
 * - a request is answered with one JSON object or with an SSE stream that
 *   carries the response (other messages on the stream are ignored, and the
 *   stream is read only as far as the response: a server that keeps it open
 *   afterwards doesn't hold the call);
 * - `initialize` comes first, then the `notifications/initialized`
 *   notification; the server's `Mcp-Session-Id`, when it sends one, and the
 *   negotiated `MCP-Protocol-Version` go on every later request;
 * - a 404 for a request that carried a session id means the session is gone:
 *   the client initializes again, once.
 *
 * No text a server sends is ever put in an error message: an error names the
 * method, an HTTP status or a JSON-RPC code, all of them this client's words
 * or plain numbers.
 *
 * Every call is bounded: one deadline for the whole exchange, a cap on each
 * response body (8 MiB), a cap on pages and tools listed. A redirect is an error, so
 * the bearer token only ever reaches the address that was configured.
 */

import { createStackFetch } from "../security/stack-address.js";
import { mcpStackUrl } from "./address.js";

export const MCP_PROTOCOL_VERSION = "2025-06-18";
/** Versions this client speaks; a server that answers any other is refused. */
const SUPPORTED_PROTOCOL_VERSIONS = new Set(["2025-06-18", "2025-03-26"]);
/** The most of one answer that is read. A tool's result is cut to far less before the agent sees it; this bounds what a server can make the gateway hold. */
const MAX_RESPONSE_BYTES = 8 * 1024 * 1024;
/**
 * A tools/call answer may be larger, to carry a file as base64 (#219): up to 24 MiB on the wire. Past
 * 8 MiB, an answer is read only while it holds the gateway-wide large-answer turn, so at most one such
 * answer (its text, the parsed JSON and the decoded bytes) is in memory at a time.
 */
const MAX_FILE_RESPONSE_BYTES = 24 * 1024 * 1024;
let largeAnswerQueue: Promise<void> = Promise.resolve();
/** Once a large answer holds the turn, the rest of it must arrive within this. */
const LARGE_ANSWER_READ_MS = 10_000;
/** The files read from one result; more are named, not decoded. */
const MAX_FILES_PER_RESULT = 10;
/**
 * The gateway-wide turn for reading a large answer. A stopped or timed-out call stops waiting
 * (its turn is then passed on at once); the release is idempotent.
 */
async function takeLargeAnswerTurn(signal: AbortSignal): Promise<() => void> {
  let release!: () => void;
  const mine = new Promise<void>((done) => { release = done; });
  const before = largeAnswerQueue;
  largeAnswerQueue = before.then(() => mine);
  let released = false;
  const free = () => { if (!released) { released = true; release(); } };
  try {
    await new Promise<void>((resolveTurn, rejectTurn) => {
      if (signal.aborted) { rejectTurn(new McpClientError("the call was stopped while it waited to read a large answer", "timeout")); return; }
      const onAbort = () => rejectTurn(new McpClientError("the call was stopped while it waited to read a large answer", "timeout"));
      signal.addEventListener("abort", onAbort, { once: true });
      before.then(() => { signal.removeEventListener("abort", onAbort); resolveTurn(); });
    });
  } catch (error) {
    // Our place in the queue is passed on as soon as the one before us is done.
    before.then(free);
    throw error;
  }
  return free;
}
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
  /** The server's schema for this tool was over the size limit and was not kept: the tool can't be used. */
  schemaTooLarge?: boolean;
};

/**
 * The most a tool's input schema may be as the server sends it (the registry's
 * MCP_MAX_RAW_SCHEMA_BYTES). A larger one is not kept: a listing can run to ten
 * answers of 8 MiB, and holding and reading all of that would stop the gateway
 * for seconds.
 */
const MAX_RAW_SCHEMA_BYTES = 256 * 1024;
/**
 * The most schema text one listing keeps, over all its tools. Kept schemas are
 * held as objects, which take many times their text (an empty object about
 * twenty times), so 200 tools at the per-tool limit would be gigabytes. Tools
 * past this budget are listed without their schema, as unusable.
 */
const MAX_LISTING_SCHEMA_BYTES = 4 * 1024 * 1024;

/** A schema's size as JSON; a schema that can't be written as JSON (nested past what the writer can follow) counts as too large. */
function schemaBytes(schema: unknown): number {
  try {
    return Buffer.byteLength(JSON.stringify(schema) ?? "", "utf-8");
  } catch {
    return Number.POSITIVE_INFINITY;
  }
}

export type McpCallResult = {
  /** The result's text parts, joined. Non-text parts are named, not included. */
  text: string;
  /** The server marked the result as a tool error. */
  isError: boolean;
  /**
   * Files the result carried as embedded resources with a blob (#219): the raw name (uri or name,
   * unsanitised), the type the server declared (never served as given) and the decoded bytes.
   */
  files?: McpResultFile[];
  /** Embedded files that were not taken, each with the reason (too large, not base64). */
  fileRefusals?: string[];
};

export type McpResultFile = { name: string; declaredType?: string; bytes: Buffer };

/** One file in a tool result, decoded (#219). The deck builder's decks are 1-15 MB. */
export const MCP_MAX_FILE_BYTES = 16 * 1024 * 1024;

export type McpOptions = {
  /** For the whole exchange: initialize, the call, and paging. */
  timeoutMs?: number;
  /** Stops the exchange early, as a timeout does (the turn was stopped). */
  signal?: AbortSignal;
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
  /** Held while a large tools/call answer is read and decoded; released when the exchange ends. */
  releaseLargeAnswer?: () => void;
};

/** The JSON-RPC response with this id in one SSE event's text, if it is one. */
function responseInSseEvent(event: string, id: number): JsonRpcResponse | undefined {
  const data = event
    .split("\n")
    .filter((line) => line.startsWith("data:"))
    .map((line) => line.slice(5).replace(/^ /, ""))
    .join("\n");
  if (!data) return undefined;
  let message: unknown;
  try {
    message = JSON.parse(data);
  } catch {
    return undefined;
  }
  if (typeof message === "object" && message !== null && (message as JsonRpcResponse).id === id && ("result" in message || "error" in message)) {
    return message as JsonRpcResponse;
  }
  return undefined;
}

/** The JSON-RPC response with this id from a whole SSE body; other events are ignored. Lines may end in LF, CRLF or CR. */
export function responseFromSse(body: string, id: number): JsonRpcResponse | undefined {
  for (const event of body.replace(/\r\n?/g, "\n").split("\n\n")) {
    const message = responseInSseEvent(event, id);
    if (message) return message;
  }
  return undefined;
}

/**
 * Takes an event stream as it arrives and finds the JSON-RPC response with one id.
 * Only the event still arriving is kept, in the pieces it came in, and only new
 * text is searched for the blank line that ends an event: an event of any size
 * costs its size once, however small the pieces. `work` counts the characters
 * looked at or copied, so that can be checked.
 */
export function createSseResponseReader(id: number): { take(decoded: string): JsonRpcResponse | undefined; end(): JsonRpcResponse | undefined; readonly work: number } {
  // The event still being received, with line ends as LF, in the pieces it arrived in.
  let pieces: string[] = [];
  // Its last character, to see a blank line that two chunks complete between them.
  let last = "";
  // The last chunk ended in CR: a LF that starts the next one belongs to it.
  let afterCr = false;
  let work = 0;
  const take = (decoded: string): JsonRpcResponse | undefined => {
    let chunk = afterCr && decoded.startsWith("\n") ? decoded.slice(1) : decoded;
    if (decoded) afterCr = decoded.endsWith("\r");
    chunk = chunk.replace(/\r\n?/g, "\n");
    if (!chunk) return undefined;
    work += chunk.length + last.length;
    if (!`${last}${chunk}`.includes("\n\n")) {
      pieces.push(chunk);
      last = chunk.slice(-1);
      return undefined;
    }
    const whole = pieces.join("") + chunk;
    work += whole.length;
    let start = 0;
    let from = Math.max(0, whole.length - chunk.length - 1);
    for (;;) {
      const end = whole.indexOf("\n\n", from);
      if (end < 0) break;
      const message = responseInSseEvent(whole.slice(start, end), id);
      if (message) return message;
      start = end + 2;
      from = start;
    }
    const rest = whole.slice(start);
    pieces = rest ? [rest] : [];
    last = rest.slice(-1);
    return undefined;
  };
  return {
    take,
    // The stream ended: a last event needs no blank line after it.
    end: () => responseInSseEvent(pieces.join(""), id),
    get work() {
      return work;
    },
  };
}

/**
 * Reads a response body up to the cap. For an SSE body (`sseId` given) the
 * events are looked at as they arrive, and reading stops at the response with
 * that id: the rest of the stream is cancelled, not waited for.
 */
async function readCapped(response: Response, sseId?: number, limit = MAX_RESPONSE_BYTES, onLarge?: () => Promise<void>): Promise<{ text: string; message?: JsonRpcResponse }> {
  const reader = response.body?.getReader();
  if (!reader) return { text: "" };
  const decoder = new TextDecoder("utf-8");
  const events = sseId === undefined ? undefined : createSseResponseReader(sseId);
  let text = "";
  let size = 0;
  let largeSince = 0;
  for (;;) {
    const next = reader.read();
    let done: boolean;
    let value: Uint8Array | undefined;
    if (largeSince) {
      // While holding the large-answer turn, a stalled stream is not waited on past the deadline.
      let timer: ReturnType<typeof setTimeout> | undefined;
      const late = new Promise<never>((_, stop) => {
        timer = setTimeout(() => stop(new McpClientError(`the server's large answer did not arrive within ${LARGE_ANSWER_READ_MS / 1000} s`, "timeout")), Math.max(0, LARGE_ANSWER_READ_MS - (Date.now() - largeSince)));
      });
      try {
        ({ done, value } = await Promise.race([next, late]));
      } catch (error) {
        await reader.cancel().catch(() => undefined);
        throw error;
      } finally {
        clearTimeout(timer);
      }
    } else {
      ({ done, value } = await next);
    }
    if (done || !value) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel().catch(() => undefined);
      throw new McpClientError(`the server's answer is larger than ${limit / (1024 * 1024)} MiB`, "too_large");
    }
    if (size > MAX_RESPONSE_BYTES && onLarge && !largeSince) {
      await onLarge();
      largeSince = Date.now();
    }
    // Holding the gateway-wide turn: the rest must come quickly, or a slow server would hold every other large answer back.
    if (largeSince && Date.now() - largeSince > LARGE_ANSWER_READ_MS) {
      await reader.cancel().catch(() => undefined);
      throw new McpClientError(`the server's large answer did not arrive within ${LARGE_ANSWER_READ_MS / 1000} s`, "timeout");
    }
    const decoded = decoder.decode(value, { stream: true });
    if (!events) {
      text += decoded;
      continue;
    }
    const message = events.take(decoded);
    if (message) {
      await reader.cancel().catch(() => undefined);
      return { text: "", message };
    }
  }
  const rest = decoder.decode();
  if (!events) return { text: text + rest };
  return { text: "", message: events.take(rest) ?? events.end() };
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
  const type = (response.headers.get("content-type") ?? "").toLowerCase();
  const isSse = type.includes("text/event-stream");
  let body: string;
  let message: JsonRpcResponse | undefined;
  try {
    const read = method === "tools/call"
      ? await readCapped(response, isSse ? id : undefined, MAX_FILE_RESPONSE_BYTES, async () => {
          if (!session.releaseLargeAnswer) session.releaseLargeAnswer = await takeLargeAnswerTurn(session.signal);
        })
      : await readCapped(response, isSse ? id : undefined);
    body = read.text;
    message = read.message;
  } catch (error) {
    if (error instanceof McpClientError) throw error;
    if (session.signal.aborted) throw new McpClientError("the server did not answer in time", "timeout");
    throw new McpClientError("the server's answer could not be read", "network");
  }
  if (!isSse) {
    try {
      const parsed = JSON.parse(body) as JsonRpcResponse;
      if (typeof parsed === "object" && parsed !== null && parsed.id === id) message = parsed;
    } catch {
      message = undefined;
    }
  }
  if (!message) throw new McpClientError(`the server's answer to ${method} is not a JSON-RPC response`, "protocol");
  if (message.error) {
    // The server's own words are never put in an error: only that it refused, and its numeric code.
    const code = typeof message.error.code === "number" && Number.isInteger(message.error.code) ? ` (code ${message.error.code})` : "";
    throw new McpClientError(`the server refused ${method}${code}`, "rpc");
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
  const hello = {
    protocolVersion: MCP_PROTOCOL_VERSION,
    capabilities: {},
    clientInfo: { name: "mindstone-agent", version: session.clientVersion },
  };
  // The first request of an exchange may go out on a connection kept from an earlier one that the
  // server has since closed. Nothing has been asked yet, so it is safe to say hello once more.
  const result = await request(session, "initialize", hello).catch((error: unknown) => {
    if (!(error instanceof McpClientError) || error.code !== "network" || session.signal.aborted) throw error;
    // If the second try only runs out the clock, the first failure is the one worth reporting.
    return request(session, "initialize", hello).catch((again: unknown) => {
      throw again instanceof McpClientError && again.code === "timeout" ? error : again;
    });
  }) as { protocolVersion?: unknown } | undefined;
  const version = typeof result?.protocolVersion === "string" ? result.protocolVersion : "";
  if (!SUPPORTED_PROTOCOL_VERSIONS.has(version)) {
    // The version is the server's text: it is not shown.
    throw new McpClientError("the server speaks an MCP version this client does not", "protocol");
  }
  session.protocolVersion = version;
  const accepted = await post(session, { jsonrpc: "2.0", method: "notifications/initialized" });
  await accepted.body?.cancel().catch(() => undefined);
  if (!accepted.ok) throw new McpClientError(`the server answered HTTP ${accepted.status} to notifications/initialized`, "http");
}

/** Ends the session, best effort: a server may not allow it, nothing depends on it, and the caller doesn't wait for it. */
async function close(session: Session): Promise<void> {
  if (!session.sessionId) return;
  try {
    const response = await session.fetchImpl(session.target.url, { method: "DELETE", headers: headersFor(session), redirect: "error", signal: AbortSignal.timeout(2_000) });
    await response.body?.cancel().catch(() => undefined);
  } catch {
    // Nothing to do.
  }
}

/**
 * The stack's own MCP address (MINDSTONE_DECKS_MCP_URL, the deck service): a call to exactly that
 * address goes through the stack-address check, which connects only to a service on a network the
 * gateway is attached to. Every other address keeps the ordinary fetch and its own rules.
 */
function fetchFor(target: McpTarget, env: NodeJS.ProcessEnv = process.env): typeof fetch {
  const stack = mcpStackUrl(env);
  if (!stack) return fetch;
  try {
    if (new URL(target.url).href === stack.href) return createStackFetch({ label: "deck service" });
  } catch {
    // Not a URL: the ordinary fetch, which will fail on its own.
  }
  return fetch;
}

async function withSession<T>(target: McpTarget, options: McpOptions, run: (call: (method: string, params?: Record<string, unknown>) => Promise<unknown>) => Promise<T>): Promise<T> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? 30_000);
  const stop = () => controller.abort();
  if (options.signal?.aborted) stop();
  else options.signal?.addEventListener("abort", stop, { once: true });
  const session: Session = {
    target,
    fetchImpl: options.fetchImpl ?? fetchFor(target),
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
    options.signal?.removeEventListener("abort", stop);
    session.releaseLargeAnswer?.();
    void close(session);
  }
}

/** The server's tools: every page, up to 10 pages and 200 tools. */
export async function mcpListTools(target: McpTarget, options: McpOptions = {}): Promise<McpTool[]> {
  return withSession(target, options, async (call) => {
    const tools: McpTool[] = [];
    let keptBytes = 0;
    let cursor: string | undefined;
    for (let page = 0; page < MAX_LIST_PAGES; page += 1) {
      const result = await call("tools/list", cursor ? { cursor } : undefined) as { tools?: unknown; nextCursor?: unknown } | undefined;
      for (const entry of Array.isArray(result?.tools) ? result.tools : []) {
        const record = typeof entry === "object" && entry !== null ? entry as Record<string, unknown> : {};
        if (typeof record.name !== "string" || !record.name) continue;
        const schema = typeof record.inputSchema === "object" && record.inputSchema !== null ? record.inputSchema : { type: "object" };
        const size = schemaBytes(schema);
        const tooLarge = size > MAX_RAW_SCHEMA_BYTES || keptBytes + size > MAX_LISTING_SCHEMA_BYTES;
        if (!tooLarge) keptBytes += size;
        tools.push({
          name: record.name,
          ...(typeof record.description === "string" ? { description: record.description.slice(0, 16 * 1024) } : {}),
          ...(tooLarge ? { inputSchema: { type: "object" }, schemaTooLarge: true } : { inputSchema: schema }),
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
    const files: McpResultFile[] = [];
    const fileRefusals: string[] = [];
    let extraFiles = 0;
    for (const item of Array.isArray(result?.content) ? result.content : []) {
      const record = typeof item === "object" && item !== null ? item as Record<string, unknown> : {};
      const resource = record.type === "resource" && typeof record.resource === "object" && record.resource !== null ? record.resource as Record<string, unknown> : undefined;
      if (record.type === "text" && typeof record.text === "string") parts.push(record.text);
      else if (resource && typeof resource.blob === "string" && files.length + fileRefusals.length >= MAX_FILES_PER_RESULT) {
        extraFiles += 1;
      } else if (resource && typeof resource.blob === "string") {
        // A file (#219): taken only as bytes. Its uri is never fetched.
        const blob = resource.blob.replace(/\s+/g, "");
        const name = typeof resource.name === "string" && resource.name ? resource.name : typeof resource.uri === "string" ? resource.uri : "";
        if (!/^[A-Za-z0-9+/]*={0,2}$/.test(blob) || blob.length % 4 === 1) fileRefusals.push("a file that isn't valid base64");
        else if (Math.floor((blob.length * 3) / 4) > MCP_MAX_FILE_BYTES + 2) fileRefusals.push(`a file larger than ${MCP_MAX_FILE_BYTES / (1024 * 1024)} MiB`);
        else {
          const bytes = Buffer.from(blob, "base64");
          if (bytes.length > MCP_MAX_FILE_BYTES) fileRefusals.push(`a file larger than ${MCP_MAX_FILE_BYTES / (1024 * 1024)} MiB`);
          else files.push({ name: name.slice(0, 2048), ...(typeof resource.mimeType === "string" ? { declaredType: resource.mimeType.slice(0, 200) } : {}), bytes });
        }
      } else if (typeof record.type === "string") parts.push(`[${record.type.slice(0, 40)} content not shown]`);
    }
    if (extraFiles) fileRefusals.push(`${extraFiles} more file${extraFiles === 1 ? "" : "s"} past the ${MAX_FILES_PER_RESULT} a result may carry`);
    if (parts.length === 0 && result?.structuredContent !== undefined) parts.push(JSON.stringify(result.structuredContent));
    return {
      text: parts.join("\n"),
      isError: result?.isError === true,
      ...(files.length ? { files } : {}),
      ...(fileRefusals.length ? { fileRefusals } : {}),
    };
  });
}
