/**
 * Sandboxed shell (#218): Pi's own built-in tools (bash, read, write, edit) with their executors
 * pointed at the sandbox container's exec server (sandbox/server.mjs) instead of the gateway's disk.
 *
 * The tools are passed to Pi as SDK custom tools. Pi registers SDK tools after built-ins and after
 * every extension's tools, so a sandbox tool replaces the built-in of the same name and can't be
 * replaced by an extension. assertSandboxTools checks exactly that on each session, and a turn whose
 * session doesn't hold these very tool objects is refused: sandbox mode never falls back to running
 * on the gateway.
 */
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { posix } from "node:path";
import { createStackFetch } from "@mindstone-agent/core";

/** The Pi built-ins the sandbox can carry: the default active set. */
export const SANDBOX_TOOL_NAMES = ["read", "bash", "edit", "write"] as const;
export type SandboxToolName = (typeof SANDBOX_TOOL_NAMES)[number];

/** Where conversations' working folders live inside the sandbox. */
export const SANDBOX_WORKSPACE_ROOT = "/workspace";
/** The Admin-approved project folder (#613), when the install has one: every conversation works in it. */
export const SANDBOX_PROJECT_ROOT = "/workspace/project";
/** Where everything of ours goes when a project is mounted (#613): HOME, installs, output logs. Discarded on restart. */
export const SANDBOX_SCRATCH_ROOT = "/scratch";

/** Where one sandbox's exec server is, and the token it takes. */
export type SandboxEndpoint = { url: string; token: string };

export type PiSessionSandboxOptions = {
  /** The exec server's base URL, e.g. http://sandbox:8080 (from the environment, never the config). Unused with `endpoint`. */
  url: string;
  /** File holding the shared token, read on every turn (from the environment, never the config). Unused with `endpoint`. */
  tokenFile: string;
  /**
   * Per-agent mode (#396): the turn's own sandbox, asked for on the turn's first request (the sandbox
   * manager starts it then), in place of the fixed `url` and `tokenFile`. A chat that never uses a tool
   * starts nothing. A failure (every sandbox busy, say) fails that tool call, and the next one asks again.
   */
  endpoint?: () => Promise<SandboxEndpoint>;
  /** Per-agent mode: called once the turn has ended, whatever way it ended (the turn's lease is given back). */
  turnEnd?: () => void;
  /** The tools that run in the sandbox. Unknown names are dropped. */
  tools: string[];
  /** Default command timeout when the model gives none, in seconds. */
  commandTimeoutSeconds?: number;
  /**
   * Files out (#219): stores a sandbox file for the user and gives back the gateway's line about it.
   * With it, the turn also gets a share_file tool.
   */
  shareFile?: (file: { path: string; stream: AsyncIterable<Uint8Array> }) => Promise<{ line: string; expiresAt: string }>;
  /**
   * The egress proxy (#220), when the stack has one: the domains the sandbox may reach now
   * (`sandbox.egress.allow`). The tools are told so, and how to ask the owner for another.
   */
  egress?: { allow: string[]; /** False on a turn that can't propose (a scoped run): it isn't told how. */ canPropose?: boolean };
  /** Installed skills' files are mounted read-only at /skills (#403): the tools are told so. */
  skillFiles?: boolean;
  /**
   * The install has an Admin-approved project folder (#613), mounted at /workspace/project: every
   * conversation, and a delegated child, works in it, and `~` is /scratch. From the environment only
   * (MINDSTONE_PROJECT_DIR, which the installer writes), never the config.
   */
  project?: true;
};

/** The largest sandbox file share_file takes (#219). It streams to disk, never held whole. */
export const SANDBOX_SHARE_MAX_BYTES = 50 * 1024 * 1024;
/** share_file calls one turn may make (#219). */
export const SANDBOX_SHARE_MAX_PER_TURN = 5;

type BashOperations = {
  exec: (command: string, cwd: string, options: { onData: (data: Buffer) => void; signal?: AbortSignal; timeout?: number; env?: unknown }) => Promise<{ exitCode: number | null }>;
};
type ReadOperations = { readFile: (path: string) => Promise<Buffer>; access: (path: string) => Promise<void>; detectImageMimeType?: (path: string) => Promise<string | null | undefined> };
type WriteOperations = { writeFile: (path: string, content: string) => Promise<void>; mkdir: (dir: string) => Promise<void> };
type EditOperations = { readFile: (path: string) => Promise<Buffer>; writeFile: (path: string, content: string) => Promise<void>; access: (path: string) => Promise<void> };

/** Pi's tool-definition factories (vendor/pi coding-agent core/tools). */
export type PiToolFactories = {
  createBashToolDefinition: (cwd: string, options?: { operations?: BashOperations; exposeSessionEnvironment?: boolean }) => PiToolDefinition;
  createReadToolDefinition: (cwd: string, options?: { operations?: ReadOperations }) => PiToolDefinition;
  createWriteToolDefinition: (cwd: string, options?: { operations?: WriteOperations }) => PiToolDefinition;
  createEditToolDefinition: (cwd: string, options?: { operations?: EditOperations }) => PiToolDefinition;
};
export type PiToolDefinition = { name: string; description?: string; promptGuidelines?: string[]; [key: string]: unknown };

export function sandboxToolNames(tools: unknown): SandboxToolName[] {
  if (!Array.isArray(tools)) return [];
  return SANDBOX_TOOL_NAMES.filter((name) => tools.includes(name));
}

/**
 * The conversation's working folder in the sandbox: a readable slug of the session key and a hash,
 * so two keys never share a folder and no key can climb out of the workspace.
 */
export function sandboxWorkdirForSession(sessionKey: string): string {
  const slug = sessionKey.replace(/[^A-Za-z0-9._-]+/g, "_").replace(/\.{2,}/g, "_").replace(/^[._-]+/, "").slice(0, 48) || "session";
  const hash = createHash("sha256").update(sessionKey).digest("hex").slice(0, 12);
  return posix.join(SANDBOX_WORKSPACE_ROOT, `${slug}-${hash}`);
}

/** The token, read now. A missing, unreadable or short token refuses the turn. */
export function readSandboxToken(tokenFile: string): string {
  let token: string;
  try {
    token = readFileSync(tokenFile, "utf8").trim();
  } catch (error) {
    throw new Error(`sandbox: the token file ${tokenFile} can't be read (${(error as NodeJS.ErrnoException).code ?? "error"}); sandbox tools are not available and nothing runs on the gateway instead`);
  }
  if (token.length < 32) throw new Error(`sandbox: the token in ${tokenFile} is too short; sandbox tools are not available`);
  return token;
}

function sandboxBaseUrl(url: string): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error(`sandbox: sandbox.url is not a URL: ${url}`);
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") throw new Error("sandbox: sandbox.url must be http or https");
  return parsed.toString().replace(/\/$/, "");
}

class SandboxHttpError extends Error {}

/** A file operation that gets no answer in this time fails (a frozen sandbox can't hold a turn). */
const FILE_OP_TIMEOUT_MS = 60_000;
/** The exec server sends a heartbeat every 15 s; this long with nothing means it stopped. */
const EXEC_SILENCE_MS = 60_000;
/** A command's output the gateway accepts: the sandbox sends at most about 41 KB. */
const MAX_EXEC_OUTPUT_BYTES = 256 * 1024;
/** One NDJSON line without a newline. */
const MAX_EXEC_LINE_BYTES = 512 * 1024;
/** A file read (the sandbox's own cap is 32 MB). */
const MAX_READ_BYTES = 32 * 1024 * 1024;

/** The exec server's operations for Pi's tools. Errors throw; there is no local fallback. */
export function createSandboxOperations(input: ({ url: string; token: string } | { endpoint: () => Promise<SandboxEndpoint> }) & { commandTimeoutSeconds?: number; fetchImpl?: typeof fetch }): {
  bash: BashOperations;
  read: ReadOperations;
  write: WriteOperations;
  edit: EditOperations;
  /** A file's bytes as they arrive (share_file), not held whole. */
  openRead: (path: string, signal?: AbortSignal) => Promise<AsyncIterable<Uint8Array>>;
} {
  // The sandbox is reached only on a network the gateway is attached to, at the address that check
  // resolved (core security/stack-address.ts).
  const doFetch = input.fetchImpl ?? createStackFetch({ label: "sandbox" });
  const fixed = "endpoint" in input ? undefined : { base: sandboxBaseUrl(input.url), headers: { authorization: `Bearer ${input.token}`, "content-type": "application/json" } };
  // Per-agent mode: the endpoint is asked for once, on the first request; a failure isn't kept.
  let resolved: Promise<{ base: string; headers: Record<string, string> }> | undefined;
  const target = (): Promise<{ base: string; headers: Record<string, string> }> => {
    if (fixed) return Promise.resolve(fixed);
    if (!resolved) {
      const endpoint = (input as { endpoint: () => Promise<SandboxEndpoint> }).endpoint;
      resolved = endpoint().then((found) => ({ base: sandboxBaseUrl(found.url), headers: { authorization: `Bearer ${found.token}`, "content-type": "application/json" } }));
      resolved.catch(() => { resolved = undefined; });
    }
    return resolved;
  };
  const post = async (path: string, body: unknown, signal?: AbortSignal): Promise<Response> => {
    const { base, headers } = await target();
    let response: Response;
    // File operations get a deadline of their own; exec is watched for silence instead.
    const deadline = path === "/v1/exec" ? signal : AbortSignal.any([AbortSignal.timeout(FILE_OP_TIMEOUT_MS), ...(signal ? [signal] : [])]);
    try {
      response = await doFetch(`${base}${path}`, { method: "POST", headers, body: JSON.stringify(body), signal: deadline, redirect: "error" });
    } catch (error) {
      if (signal?.aborted) throw new Error("aborted");
      throw new SandboxHttpError(`sandbox: the sandbox can't be reached (${error instanceof Error ? error.message : String(error)})`);
    }
    return response;
  };
  const failure = async (response: Response, what: string): Promise<never> => {
    let message = `HTTP ${response.status}`;
    try {
      const parsed = (await response.json()) as { error?: unknown };
      if (typeof parsed.error === "string") message = parsed.error.slice(0, 500);
    } catch { /* no body */ }
    const error = new Error(`${what}: ${message}`) as NodeJS.ErrnoException;
    if (response.status === 404) error.code = "ENOENT";
    throw error;
  };
  const read = async (path: string): Promise<Buffer> => {
    const response = await post("/v1/read", { path });
    if (!response.ok) return failure(response, `can't read ${path}`);
    if (Number(response.headers.get("content-length") ?? 0) > MAX_READ_BYTES) throw new Error(`can't read ${path}: larger than ${MAX_READ_BYTES} bytes`);
    const chunks: Buffer[] = [];
    let size = 0;
    for await (const part of response.body as unknown as AsyncIterable<Uint8Array>) {
      size += part.length;
      if (size > MAX_READ_BYTES) throw new Error(`can't read ${path}: larger than ${MAX_READ_BYTES} bytes`);
      chunks.push(Buffer.from(part));
    }
    return Buffer.concat(chunks);
  };
  const accessFor = (write: boolean) => async (path: string): Promise<void> => {
    const response = await post("/v1/access", { path, write });
    if (!response.ok) return failure(response, `can't access ${path}`);
  };
  const writeFile = async (path: string, content: string): Promise<void> => {
    const response = await post("/v1/write", { path, content });
    if (!response.ok) return failure(response, `can't write ${path}`);
  };
  const mkdir = async (path: string): Promise<void> => {
    const response = await post("/v1/mkdir", { path });
    if (!response.ok) return failure(response, `can't create ${path}`);
  };
  const bash: BashOperations = {
    // The gateway's environment (options.env) is never sent: commands get the sandbox's own clean one.
    exec: async (command, cwd, { onData, signal, timeout }) => {
      if (signal?.aborted) throw new Error("aborted");
      const timeoutSeconds = timeout ?? input.commandTimeoutSeconds;
      // Silence watchdog: the sandbox sends a heartbeat every 15 s, so a minute of nothing means
      // it stopped (frozen or gone); the request is dropped, which kills the command if it can.
      const silence = new AbortController();
      let silent: ReturnType<typeof setTimeout> | undefined;
      const quiet = () => { if (silent) clearTimeout(silent); silent = setTimeout(() => silence.abort(), EXEC_SILENCE_MS); };
      quiet();
      const execSignal = AbortSignal.any([silence.signal, ...(signal ? [signal] : [])]);
      let response: Response;
      try {
        response = await post("/v1/exec", { command, cwd, timeoutSeconds }, execSignal);
      } catch (error) {
        clearTimeout(silent);
        if (silence.signal.aborted && !signal?.aborted) throw new SandboxHttpError("sandbox: the sandbox stopped responding");
        throw error;
      }
      if (!response.ok || !response.body) { clearTimeout(silent); return failure(response, "sandbox: the command was not run"); }
      let buffer = "";
      let received = 0;
      let result: { exit?: number; timeout?: number; error?: string } | undefined;
      const decoder = new TextDecoder();
      try {
        for await (const part of response.body as unknown as AsyncIterable<Uint8Array>) {
          quiet();
          received += part.length;
          if (received > MAX_EXEC_OUTPUT_BYTES * 2) throw new SandboxHttpError("sandbox: the sandbox sent more output than it may");
          buffer += decoder.decode(part, { stream: true });
          if (buffer.length > MAX_EXEC_LINE_BYTES) throw new SandboxHttpError("sandbox: the sandbox sent a malformed answer");
          let at: number;
          while ((at = buffer.indexOf("\n")) >= 0) {
            const line = buffer.slice(0, at);
            buffer = buffer.slice(at + 1);
            if (!line) continue;
            const message = JSON.parse(line) as { o?: string; k?: number; exit?: number; timeout?: number; error?: string };
            if (typeof message.o === "string") onData(Buffer.from(message.o, "base64"));
            else if (message.k !== undefined) continue; // a heartbeat while the command is quiet
            else result = message;
          }
        }
      } catch (error) {
        if (signal?.aborted) throw new Error("aborted");
        if (error instanceof SandboxHttpError) throw error;
        if (silence.signal.aborted) throw new SandboxHttpError("sandbox: the sandbox stopped responding during the command");
        throw new SandboxHttpError(`sandbox: the connection to the sandbox broke during the command (${error instanceof Error ? error.message : String(error)})`);
      } finally {
        clearTimeout(silent);
      }
      if (signal?.aborted) throw new Error("aborted");
      if (!result) throw new SandboxHttpError("sandbox: the command ended without an exit status");
      if (result.error) throw new Error(`sandbox: ${result.error}`);
      if (result.timeout !== undefined) throw new Error(`timeout:${result.timeout}`);
      return { exitCode: typeof result.exit === "number" ? result.exit : 1 };
    },
  };
  const openRead = async (path: string, signal?: AbortSignal): Promise<AsyncIterable<Uint8Array>> => {
    const response = await post("/v1/read", { path }, signal);
    if (!response.ok || !response.body) return failure(response, `can't read ${path}`);
    return response.body as unknown as AsyncIterable<Uint8Array>;
  };
  return {
    openRead,
    bash,
    read: {
      readFile: read,
      access: accessFor(false),
      detectImageMimeType: async (path: string) => {
        const response = await post("/v1/mime", { path });
        if (!response.ok) return null;
        const parsed = (await response.json().catch(() => ({}))) as { mime?: unknown };
        return typeof parsed.mime === "string" && /^image\/(png|jpeg|gif|webp)$/.test(parsed.mime) ? parsed.mime : null;
      },
    },
    write: { writeFile, mkdir },
    edit: { readFile: read, writeFile, access: accessFor(true) },
  };
}

const SANDBOX_NOTE = "Runs in this conversation's sandbox: an isolated container with no network access, separate from the MindStone gateway. Files persist there between turns of this conversation.";

/** Domains named in the network note at most (#220); a longer list is counted, not listed. */
const EGRESS_NOTE_DOMAINS = 20;

/**
 * What the tools are told with a project (#613): the folder is the developer's, shared, its .git read-only,
 * and everything else discarded on a restart. Replaces the per-conversation sentences; the network and
 * skills' sentences stay.
 */
function projectNote(note: string, roots: { project: string; scratch: string }): string {
  return note
    .replace("Runs in this conversation's sandbox:", "Runs in the sandbox:")
    .replace(
      "Files persist there between turns of this conversation.",
      `The working folder ${roots.project} is the developer's project folder on their own machine, shared by every conversation: what you write there is theirs and stays. Its .git is read-only, so leave your changes uncommitted for the developer to review and commit. Anything outside it (${roots.scratch}, which is also the home folder, and /tmp) is discarded when the sandbox restarts.`,
    );
}

/** What the sandbox's tools are told about installed skills' files (#403). */
const SKILL_FILES_NOTE = "Installed skills' files are under /skills, read-only.";

/** What the sandbox's tools are told about its network (#220), and about skills' files (#403). */
function sandboxNote(egress: PiSessionSandboxOptions["egress"], skillFiles?: boolean): string {
  const base = baseSandboxNote(egress);
  return skillFiles ? `${base} ${SKILL_FILES_NOTE}` : base;
}

function baseSandboxNote(egress: PiSessionSandboxOptions["egress"]): string {
  if (!egress) return SANDBOX_NOTE;
  const allow = egress.allow;
  const listed = allow.length === 0
    ? "none yet"
    : allow.length <= EGRESS_NOTE_DOMAINS ? allow.join(", ") : `${allow.slice(0, EGRESS_NOTE_DOMAINS).join(", ")} and ${allow.length - EGRESS_NOTE_DOMAINS} more`;
  return `Runs in this conversation's sandbox: an isolated container, separate from the MindStone gateway. Files persist there between turns of this conversation. Its only network access is HTTP and HTTPS, through a proxy, to the domains the owner has approved (now: ${listed}); anything else is refused with a message naming the domain. With a package index approved, \`pip install\` and \`npm install\` (also \`-g\`) work, and what they install runs by name.`;
}

/** How the bash tool asks the owner for a domain (#220): a proposal block at the end of the reply. */
const EGRESS_PROPOSAL_NOTE = 'If a task needs a domain the sandbox can\'t reach (a package index, a download), ask the owner for it: tell them in a sentence which domain and why, then end your reply with one fenced block, with the closing ``` on its own line: ```mindstone-network-proposal\n{"domain":"pypi.org","reason":"install the packages for the report"}\n``` One exact domain per reply (a name, not an address or a wildcard). The block is taken out of your reply and waits for the owner\'s approval on the Approvals page; nothing changes until they approve it. Ask only for a domain the task needs.';

/** Pi's tools for one turn, running in the sandbox, in the conversation's working folder. */
export function createSandboxToolDefinitions(input: {
  factories: PiToolFactories;
  sandbox: PiSessionSandboxOptions;
  sessionKey: string;
  fetchImpl?: typeof fetch;
  /** Tests only: the project and scratch folders as the exec server under test has them. */
  roots?: { project: string; scratch: string };
}): PiToolDefinition[] {
  const names = sandboxToolNames(input.sandbox.tools);
  if (names.length === 0) return [];
  const endpoint = input.sandbox.endpoint;
  const operations = endpoint
    ? createSandboxOperations({ endpoint, commandTimeoutSeconds: input.sandbox.commandTimeoutSeconds, fetchImpl: input.fetchImpl })
    : createSandboxOperations({ url: input.sandbox.url, token: readSandboxToken(input.sandbox.tokenFile), commandTimeoutSeconds: input.sandbox.commandTimeoutSeconds, fetchImpl: input.fetchImpl });
  // With a project (#613) every conversation works in the one folder; otherwise each has its own.
  const roots = input.roots ?? { project: SANDBOX_PROJECT_ROOT, scratch: SANDBOX_SCRATCH_ROOT };
  const cwd = input.sandbox.project ? roots.project : sandboxWorkdirForSession(input.sessionKey);
  const home = input.sandbox.project ? roots.scratch : SANDBOX_WORKSPACE_ROOT;
  const note = sandboxNote(input.sandbox.egress, input.sandbox.skillFiles);
  const toolNote = input.sandbox.project ? projectNote(note, roots) : note;
  const make: Record<SandboxToolName, () => PiToolDefinition> = {
    // No PI_* session variables either: they describe the gateway's session.
    bash: () => input.factories.createBashToolDefinition(cwd, { operations: operations.bash, exposeSessionEnvironment: false }),
    read: () => input.factories.createReadToolDefinition(cwd, { operations: operations.read }),
    write: () => input.factories.createWriteToolDefinition(cwd, { operations: operations.write }),
    edit: () => input.factories.createEditToolDefinition(cwd, { operations: operations.edit }),
  };
  const definitions: PiToolDefinition[] = names.map((name) => {
    const definition = make[name]();
    if (definition.name !== name) throw new Error(`sandbox: Pi's ${name} tool factory made a tool named ${definition.name}`);
    const execute = definition.execute as ((...args: unknown[]) => unknown) | undefined;
    if (typeof execute !== "function") throw new Error(`sandbox: Pi's ${name} tool has no execute`);
    return {
      ...definition,
      description: `${definition.description ?? ""} ${toolNote} Working folder: ${cwd}.${name === "bash" && input.sandbox.egress && input.sandbox.egress.canPropose !== false ? ` ${EGRESS_PROPOSAL_NOTE}` : ""}`.trim(),
      // Pi's tools resolve paths and run commands in `ctx.cwd || cwd`, and ctx.cwd is the gateway's
      // working directory. The sandbox's tools see the conversation's sandbox folder instead.
      execute: (toolCallId: unknown, params: unknown, signal: unknown, onUpdate: unknown, ctx: unknown) =>
        execute.call(definition, toolCallId, withSandboxHome(params, home), signal, onUpdate, withSandboxCwd(ctx, cwd)),
    };
  });
  const shareFile = input.sandbox.shareFile;
  if (shareFile) definitions.push(createShareFileTool({ cwd, home, openRead: operations.openRead, shareFile }));
  return definitions;
}

/**
 * share_file (#219): hands the user a file from the sandbox. The gateway stores it and writes the line
 * the model gets, with the download link, which the model puts in its reply as given.
 */
function createShareFileTool(input: {
  cwd: string;
  /** What `~` means: /workspace, or /scratch with a project (#613). */
  home: string;
  openRead: (path: string, signal?: AbortSignal) => Promise<AsyncIterable<Uint8Array>>;
  shareFile: NonNullable<PiSessionSandboxOptions["shareFile"]>;
}): PiToolDefinition {
  let shared = 0;
  return {
    name: "share_file",
    label: "share_file",
    description: `Gives the user a file from this conversation's sandbox (a report, a deck, a zip, at most ${SANDBOX_SHARE_MAX_BYTES / (1024 * 1024)} MB). The file is copied out and you get a Markdown download link: put that Markdown link in your reply exactly as given, not inside code or backticks. The user downloads it from the MindStone Console; the link expires. Relative paths are in the working folder ${input.cwd}.`,
    parameters: {
      type: "object",
      properties: { path: { type: "string", description: "The file's path in the sandbox, relative to the working folder or absolute." } },
      required: ["path"],
      additionalProperties: false,
    },
    execute: async (_toolCallId: unknown, params: unknown, signal?: AbortSignal) => {
      const raw = typeof (params as { path?: unknown } | undefined)?.path === "string" ? (params as { path: string }).path : "";
      if (!raw.trim()) throw new Error("share_file needs the file's path");
      if (shared >= SANDBOX_SHARE_MAX_PER_TURN) throw new Error(`this turn has already shared ${SANDBOX_SHARE_MAX_PER_TURN} files, the most allowed`);
      shared += 1;
      const named = raw === "~" || raw.startsWith("~/") ? input.home + raw.slice(1) : raw;
      const path = posix.resolve(input.cwd, named);
      const stream = await input.openRead(path, signal);
      const stored = await input.shareFile({ path, stream });
      return { content: [{ type: "text", text: stored.line }], details: { expiresAt: stored.expiresAt } };
    },
  };
}

/**
 * `~` in a file tool's path means the sandbox's home (as for bash: /workspace, or /scratch with a project,
 * #613), not the gateway's: Pi expands it with the gateway's own home directory.
 */
function withSandboxHome(params: unknown, home: string): unknown {
  if (!params || typeof params !== "object") return params;
  const path = (params as { path?: unknown }).path;
  if (typeof path !== "string" || !(path === "~" || path.startsWith("~/"))) return params;
  return { ...(params as object), path: home + path.slice(1) };
}

/** The tool context with cwd replaced, everything else read from the original (getters, private fields). */
function withSandboxCwd(ctx: unknown, cwd: string): unknown {
  if (!ctx || typeof ctx !== "object") return { cwd };
  return new Proxy(ctx as object, {
    get: (target, property) => {
      if (property === "cwd") return cwd;
      const value = Reflect.get(target, property, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
    has: (target, property) => property === "cwd" || Reflect.has(target, property),
  });
}

type ToolInfo = { name: string; sourceInfo?: { source?: string; path?: string } };

/**
 * Fail closed in sandbox mode: every Pi built-in name the session offers must be one of the sandbox
 * tools, registered as an SDK tool, and be exactly the definition object created for this turn. A
 * built-in the gateway would run itself, a same-named tool from an extension, or a Pi change that
 * stopped letting SDK tools replace built-ins all refuse the turn.
 */
export function assertSandboxTools(
  session: { getAllTools?(): ToolInfo[]; getToolDefinition?(name: string): unknown },
  definitions: readonly PiToolDefinition[],
  builtinNames: readonly string[],
): void {
  if (typeof session.getAllTools !== "function" || typeof session.getToolDefinition !== "function") {
    throw new Error("sandbox: the Pi session can't be checked (no getAllTools/getToolDefinition); refusing to run with sandbox tools");
  }
  const expected = new Map(definitions.map((definition) => [definition.name, definition]));
  const problems: string[] = [];
  const offered = session.getAllTools();
  for (const tool of offered) {
    const looksBuiltin = builtinNames.includes(tool.name) || tool.sourceInfo?.source === "builtin" || tool.sourceInfo?.path?.startsWith("<builtin:");
    if (!looksBuiltin) continue;
    const mine = expected.get(tool.name);
    if (!mine) {
      problems.push(`${tool.name} is offered but is not a sandbox tool`);
      continue;
    }
    if (tool.sourceInfo?.source !== "sdk" || tool.sourceInfo?.path !== `<sdk:${tool.name}>`) problems.push(`${tool.name} comes from ${tool.sourceInfo?.source ?? "?"} ${tool.sourceInfo?.path ?? ""}, not the sandbox`);
    if (session.getToolDefinition(tool.name) !== mine) problems.push(`${tool.name} is not the sandbox's tool`);
  }
  for (const name of expected.keys()) {
    if (!offered.some((tool) => tool.name === name)) problems.push(`the sandbox tool ${name} is missing`);
  }
  if (problems.length > 0) throw new Error(`sandbox: refusing the turn: ${problems.join("; ")}`);
}
