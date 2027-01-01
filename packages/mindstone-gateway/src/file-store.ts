/**
 * Files out (#219): the gateway's store for files the agent hands the user, a sandbox file
 * (share_file) or an allowed MCP tool's embedded resource (the deck builder). Write access is internal
 * to the gateway only: there is no upload route. The download is the admin API's GET /admin/files/<id>,
 * which the Console serves to signed-in admins as /api/mindstone/files/<id>/<name>.
 *
 * Layout: <dataDir>/files/<id>/blob and <dataDir>/files/<id>/meta.json. Ids are 128 random bits as hex.
 * A file lives files.ttlHours (default 24); expiry is checked on every read and pruned on every write.
 * Names and types come from outside (a server, a command): only a sanitised name is kept, and the type
 * served comes from an allow-list by extension, never from what the source declared.
 */
import { createHash, randomBytes } from "node:crypto";
import { createWriteStream, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Readable } from "node:stream";

export const FILE_ID = /^[0-9a-f]{32}$/;
export const DEFAULT_FILE_TTL_HOURS = 24;
/** All stored files together; the oldest go first past this. */
export const MAX_STORE_BYTES = 2 * 1024 * 1024 * 1024;
const MAX_NAME_CHARS = 120;

/**
 * The types served, by extension. Anything else is served as application/octet-stream, under a .bin name.
 * Every download is an attachment with nosniff and a sandbox CSP (GET /admin/files/<id>), so a text type
 * here (csv, txt, md, json, html) is saved, never rendered or run in the browser. html (#902) is a page the
 * agent built in the sandbox, for the user to open from their own disk: only a sandbox file keeps a .html name
 * (sanitizeFileName's allowHtml); an outside server's html gets .bin like any other type off the list. The Console
 * serves it as octet-stream on top of that.
 */
export const SERVED_TYPES: Record<string, string> = {
  pptx: "application/vnd.openxmlformats-officedocument.presentationml.presentation",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  pdf: "application/pdf",
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  csv: "text/csv",
  txt: "text/plain",
  md: "text/markdown",
  // A tool's generated data, such as a scenario file (#426).
  json: "application/json",
  zip: "application/zip",
  // A page the agent built (#902): a download like the rest, never shown in the Console.
  html: "text/html",
};

export type StoredFileSource =
  | { kind: "sandbox"; path: string }
  | { kind: "mcp"; server: string; tool: string; declaredType?: string };

export type StoredFileMeta = {
  id: string;
  name: string;
  type: string;
  size: number;
  sha256: string;
  createdAt: string;
  expiresAt: string;
  source: StoredFileSource;
  /** Whose turn made it: the session key (a Console session key names the signed-in user) and the audience. */
  sessionKey?: string;
  audience?: string;
};

/**
 * A name from outside, made safe to keep and to put in a header: the last path segment only, no
 * separators, control or format characters, at most 120 characters, and an extension from the
 * allow-list (anything else becomes .bin). html is kept only with allowHtml (a page the agent built in the sandbox,
 * #902): from anywhere else, such as an MCP server's embedded resource, it becomes .bin.
 */
export function sanitizeFileName(raw: unknown, options: { allowHtml?: boolean } = {}): string {
  let name = typeof raw === "string" ? raw : "";
  // file:///a/b/c.pptx or a/b\\c.pptx: the last segment.
  try {
    if (/^[a-z][a-z0-9+.-]*:/i.test(name)) name = decodeURIComponent(new URL(name).pathname);
  } catch {
    // not a URL: used as it is
  }
  name = name.split(/[\\/]/).pop() ?? "";
  // A lone surrogate (half of a character) can't be percent-encoded: dropped, as are control,
  // format and separator characters.
  name = name.replace(/[\p{Cs}]/gu, "").normalize("NFC").replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, "").replace(/["<>|:*?]/g, "_").trim();
  name = name.replace(/^\.+/, "");
  const dot = name.lastIndexOf(".");
  let stem = dot > 0 ? name.slice(0, dot) : name;
  let ext = dot > 0 ? name.slice(dot + 1).toLowerCase() : "";
  if (!Object.hasOwn(SERVED_TYPES, ext) || (ext === "html" && options.allowHtml !== true)) {
    if (ext) stem = `${stem}.${ext}`;
    ext = "bin";
  }
  stem = stem.replace(/\.+$/, "").trim() || "file";
  const room = MAX_NAME_CHARS - ext.length - 1;
  // Cut on whole characters, never inside one.
  const chars = Array.from(stem);
  if (chars.length > room) stem = chars.slice(0, room).join("");
  return `${stem}.${ext}`;
}

/** The type served for a stored name: the allow-list's, or application/octet-stream. */
export function servedType(name: string): string {
  const ext = name.slice(name.lastIndexOf(".") + 1).toLowerCase();
  return Object.hasOwn(SERVED_TYPES, ext) ? SERVED_TYPES[ext]! : "application/octet-stream";
}

/** The link the gateway puts in the reply: the Console's download path, built from the id. */
export function fileLink(meta: Pick<StoredFileMeta, "id" | "name">): string {
  // ( ) ' * ! encoded too: a ")" in the name would end a Markdown link early.
  const name = encodeURIComponent(meta.name).replace(/['()*!]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
  return `/api/mindstone/files/${meta.id}/${name}`;
}

/**
 * The link as Markdown, ready to copy into a reply (#219 UAT: a bare path ends up in inline code,
 * which isn't clickable). The name is the link text, with Markdown's own characters escaped.
 */
export function fileMarkdownLink(meta: Pick<StoredFileMeta, "id" | "name">): string {
  // Only what can end the link text or style it; a name never holds a newline or separator.
  const text = meta.name.replace(/[\\`*_[\]<>]/g, (c) => `\\${c}`);
  return `[${text}](${fileLink(meta)})`;
}

/** A Content-Disposition header for a download: attachment, with an ASCII fallback and the UTF-8 name. */
export function contentDisposition(name: string): string {
  const ascii = name.replace(/[^\x20-\x7e]/g, "_").replace(/["\\]/g, "_");
  // RFC 5987: encodeURIComponent leaves ' ( ) * ! as they are, which attr-char doesn't allow.
  const encoded = encodeURIComponent(name).replace(/['()*!]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
  return `attachment; filename="${ascii}"; filename*=UTF-8''${encoded}`;
}

export function formatSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function filesDir(dataDir: string): string {
  return join(dataDir, "files");
}

function ttlMs(ttlHours: unknown): number {
  const hours = typeof ttlHours === "number" && Number.isFinite(ttlHours) && ttlHours > 0 ? Math.min(ttlHours, 24 * 30) : DEFAULT_FILE_TTL_HOURS;
  return hours * 3600 * 1000;
}

function readMeta(dir: string): StoredFileMeta | undefined {
  try {
    const meta = JSON.parse(readFileSync(join(dir, "meta.json"), "utf8")) as StoredFileMeta;
    return FILE_ID.test(meta.id) ? meta : undefined;
  } catch {
    return undefined;
  }
}

/** Removes expired files, half-written ones, and the oldest past the store's total cap. */
export function pruneFileStore(dataDir: string, now = Date.now()): void {
  const root = filesDir(dataDir);
  if (!existsSync(root)) return;
  const kept: Array<{ dir: string; size: number; created: number }> = [];
  for (const entry of readdirSync(root)) {
    const dir = join(root, entry);
    const meta = FILE_ID.test(entry) ? readMeta(dir) : undefined;
    if (!meta || Date.parse(meta.expiresAt) <= now || !existsSync(join(dir, "blob"))) {
      // A folder older than a minute with no meta is a write that didn't finish.
      if (!meta) {
        try { if (now - statSync(dir).mtimeMs < 60_000) continue; } catch { continue; }
      }
      rmSync(dir, { recursive: true, force: true });
      continue;
    }
    kept.push({ dir, size: meta.size, created: Date.parse(meta.createdAt) });
  }
  let total = kept.reduce((sum, file) => sum + file.size, 0);
  for (const file of kept.sort((a, b) => a.created - b.created)) {
    if (total <= MAX_STORE_BYTES) break;
    rmSync(file.dir, { recursive: true, force: true });
    total -= file.size;
  }
}

type StoreInput = {
  dataDir: string;
  name: unknown;
  source: StoredFileSource;
  sessionKey?: string;
  audience?: string;
  ttlHours?: unknown;
  maxBytes: number;
};

function newEntry(input: StoreInput): { id: string; dir: string; name: string } {
  pruneFileStore(input.dataDir);
  const root = filesDir(input.dataDir);
  mkdirSync(root, { recursive: true, mode: 0o700 });
  const id = randomBytes(16).toString("hex");
  const dir = join(root, id);
  mkdirSync(dir, { mode: 0o700 });
  // A .html name only for a file the agent made in the sandbox (#902), never for an outside server's.
  return { id, dir, name: sanitizeFileName(input.name, { allowHtml: input.source.kind === "sandbox" }) };
}

function finish(input: StoreInput, entry: { id: string; dir: string; name: string }, size: number, sha256: string): StoredFileMeta {
  const now = Date.now();
  const meta: StoredFileMeta = {
    id: entry.id,
    name: entry.name,
    type: servedType(entry.name),
    size,
    sha256,
    createdAt: new Date(now).toISOString(),
    expiresAt: new Date(now + ttlMs(input.ttlHours)).toISOString(),
    source: input.source,
    ...(input.sessionKey ? { sessionKey: input.sessionKey } : {}),
    ...(input.audience ? { audience: input.audience } : {}),
  };
  // meta.json last, by rename: a file is readable only once it is whole.
  writeFileSync(join(entry.dir, "meta.json.tmp"), `${JSON.stringify(meta, null, 2)}\n`, { mode: 0o600 });
  renameSync(join(entry.dir, "meta.json.tmp"), join(entry.dir, "meta.json"));
  return meta;
}

/** Stores bytes already in memory (an MCP blob, at most a few MB). */
export function storeFileBytes(input: StoreInput & { bytes: Buffer }): StoredFileMeta {
  if (input.bytes.length > input.maxBytes) throw new Error(`the file is larger than ${formatSize(input.maxBytes)}`);
  const entry = newEntry(input);
  try {
    writeFileSync(join(entry.dir, "blob"), input.bytes, { mode: 0o600 });
    return finish(input, entry, input.bytes.length, createHash("sha256").update(input.bytes).digest("hex"));
  } catch (error) {
    rmSync(entry.dir, { recursive: true, force: true });
    throw error;
  }
}

/** Waits for a backed-up stream to drain or close, removing both listeners either way. */
function drainOrClose(out: NodeJS.WritableStream): Promise<void> {
  return new Promise<void>((done) => {
    const finish = () => { out.removeListener("drain", finish); out.removeListener("close", finish); done(); };
    out.once("drain", finish);
    out.once("close", finish);
  });
}

/** Stores a stream (a sandbox file) to disk as it arrives, refusing it past maxBytes. */
export async function storeFileStream(input: StoreInput & { stream: Readable | AsyncIterable<Uint8Array> }): Promise<StoredFileMeta> {
  const entry = newEntry(input);
  const hash = createHash("sha256");
  let size = 0;
  try {
    const out = createWriteStream(join(entry.dir, "blob"), { mode: 0o600 });
    let streamError: Error | undefined;
    out.on("error", (error) => { streamError = error; });
    const closed = new Promise<void>((resolveClose) => out.on("close", () => resolveClose()));
    try {
      for await (const part of input.stream as AsyncIterable<Uint8Array>) {
        size += part.length;
        if (size > input.maxBytes) throw new Error(`the file is larger than ${formatSize(input.maxBytes)}`);
        if (streamError) throw streamError;
        hash.update(part);
        if (!out.write(part)) await drainOrClose(out);
      }
      out.end();
      await closed;
      if (streamError) throw streamError;
    } catch (error) {
      // Closed before the folder goes, so nothing writes into a removed folder afterwards.
      out.destroy();
      await closed;
      throw error;
    }
    return finish(input, entry, size, hash.digest("hex"));
  } catch (error) {
    rmSync(entry.dir, { recursive: true, force: true });
    throw error;
  }
}

/** A stored file that hasn't expired: its meta and blob path. An expired one is removed. */
export function readStoredFile(dataDir: string, id: string, now = Date.now()): { meta: StoredFileMeta; path: string } | undefined {
  if (!FILE_ID.test(id)) return undefined;
  const dir = join(filesDir(dataDir), id);
  const meta = readMeta(dir);
  const path = join(dir, "blob");
  if (!meta || meta.id !== id || !existsSync(path)) return undefined;
  if (Date.parse(meta.expiresAt) <= now) {
    rmSync(dir, { recursive: true, force: true });
    return undefined;
  }
  return { meta, path };
}

/** Removes one stored file (a store whose follow-up failed, so nothing half-reported stays). */
export function removeStoredFile(dataDir: string, id: string): void {
  if (FILE_ID.test(id)) rmSync(join(filesDir(dataDir), id), { recursive: true, force: true });
}
