import { randomBytes } from "node:crypto";
import { closeSync, lstatSync, mkdirSync, openSync, readSync, readdirSync, realpathSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { KB_CHUNK_LIMITS } from "./chunks.js";

/**
 * Documents uploaded into a knowledge base (#279). An admin sends a file's
 * name and its text; it is stored in the KB's `sources/` under a name made
 * here, never one from the request, with the file's name kept as its title in
 * a small header block at the top of the stored file. Ingest reads that
 * header (see `uploadedDocumentHeader`), so recall cites the document by the
 * name the admin knows.
 *
 * The limits, and why:
 * - `maxDocumentBytes`: the text of one document, in UTF-8.
 * - `maxDocuments` and `maxTotalBytes`, per KB: `index.json` holds the text
 *   of every part of every document, and each turn that recalls reads it and
 *   matches every part against the question, so its size is a cost every
 *   chat pays. The embedding pass sends 8 entries a request (KB_EMBED_LIMITS),
 *   and the re-embed after a model switch takes a KB of at most 512 entries
 *   (KB_REEMBED_LIMITS).
 * - `maxPartChars` and `maxParts` (KB_CHUNK_LIMITS): an uploaded document is
 *   indexed as parts of at most `maxPartChars` characters, while the KB's
 *   index holds fewer than `maxParts` entries. One document of
 *   `maxTotalBytes` without headings makes fewer parts than that; a KB that
 *   still goes past it (many short sections under markdown headings, or
 *   host-placed files with many sections) is indexed up to the limit and the
 *   index says what was left out.
 * - `maxRequestBytes`: the JSON request that carries one document. JSON
 *   writes a line break, a quote or a backslash as two bytes, so a document
 *   at the limit can take twice its size.
 */
export const KB_DOCUMENT_LIMITS = {
  maxDocumentBytes: 5 * 1024 * 1024,
  maxDocuments: 200,
  maxTotalBytes: 5 * 1024 * 1024,
  maxRequestBytes: 12 * 1024 * 1024,
  maxTitleChars: 120,
  acceptedTypes: [".md", ".txt"],
  maxPartChars: KB_CHUNK_LIMITS.maxPartChars,
  maxParts: KB_CHUNK_LIMITS.maxParts,
} as const;

/** An uploaded document's id: `doc-`, the time in base 36 (so ids sort by time), and 12 random hex digits. */
export const KB_DOCUMENT_ID = /^doc-[0-9a-z]{9}-[0-9a-f]{12}$/;

const ACCEPTED_TYPES_TEXT = "Only .md and .txt files can be added.";

export class KbDocumentError extends Error {
  constructor(message: string, readonly code: string, readonly status: number) {
    super(message);
  }
}

export type KbDocument = {
  /** An uploaded document's generated name; for any other file, its path under `sources/`. */
  id: string;
  /** An uploaded document's original file name; for any other file, its path under `sources/`. */
  title: string;
  /** Bytes of the document's own text (the header of an uploaded one is not counted). */
  size: number;
  /** When it was uploaded; for any other file, when it was last changed. */
  addedAt: string;
  /** True for a document stored through the upload route: only those can be removed there. */
  uploaded: boolean;
};

/**
 * A file name as a document title: its last path segment, on one line, with
 * no control, format (zero-width, bidirectional) or private-use characters
 * and no unpaired surrogate, at most `maxTitleChars` long with its extension
 * kept. "invalid" when nothing usable is left, "unsupported" when the
 * extension is not an accepted one.
 */
export function documentTitleFromFileName(raw: unknown): { title: string; type: "md" | "txt" } | "invalid" | "unsupported" {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > 4096) return "invalid";
  const segment = raw.split(/[\\/]/).pop() ?? "";
  const cleaned = segment
    .normalize("NFC")
    .replace(/[\p{Cf}\p{Co}\p{Cn}]/gu, "")
    .replace(/[\p{Cc}\p{Cs}\p{Zl}\p{Zp}]/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
  const extension = /\.(md|txt)$/i.exec(cleaned);
  if (!extension) return cleaned ? "unsupported" : "invalid";
  const stem = cleaned.slice(0, -extension[0].length).trim();
  if (!stem || /^\.+$/.test(stem)) return "invalid";
  // Cut by code point, so a pair is never split.
  const kept = Array.from(stem).slice(0, KB_DOCUMENT_LIMITS.maxTitleChars - extension[0].length).join("").trim();
  if (!kept) return "invalid";
  return { title: `${kept}${extension[0]}`, type: extension[1]!.toLowerCase() as "md" | "txt" };
}

const HEADER = /^---\nmindstone-upload: 1\ntitle: ("(?:[^"\\\n]|\\.)*")\ntype: (md|txt)\nadded: (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z)\n---\n/;
/** Enough for the longest header: a title of 120 characters, each up to 4 bytes or an escape. */
const HEADER_READ_BYTES = 2048;

function documentHeader(title: string, type: "md" | "txt", addedAt: string): string {
  // The title is one JSON string on one line: it can't end the block or start a heading.
  return `---\nmindstone-upload: 1\ntitle: ${JSON.stringify(title)}\ntype: ${type}\nadded: ${addedAt}\n---\n`;
}

/**
 * The header of an uploaded document, from the start of its stored text.
 * Only a file under a generated name carries one that counts: a file placed
 * on the host is cited by its path, whatever it starts with.
 */
export function uploadedDocumentHeader(fileName: string, start: string): { title: string; type: "md" | "txt"; addedAt: string; headerBytes: number; headerChars: number } | undefined {
  if (!fileName.endsWith(".md") || !KB_DOCUMENT_ID.test(fileName.slice(0, -3))) return undefined;
  const match = HEADER.exec(start);
  if (!match) return undefined;
  let title: unknown;
  try {
    title = JSON.parse(match[1]!);
  } catch {
    return undefined;
  }
  if (typeof title !== "string" || !title) return undefined;
  // Cleaned as an uploaded file's name is: a header written by hand can't put control or
  // bidirectional characters in the list or the prompt. One with no usable title is no header.
  const cleaned = documentTitleFromFileName(title);
  if (typeof cleaned === "string") return undefined;
  return { title: cleaned.title, type: match[2] as "md" | "txt", addedAt: match[3]!, headerBytes: Buffer.byteLength(match[0], "utf8"), headerChars: match[0].length };
}

function readStart(path: string): string {
  const fd = openSync(path, "r");
  try {
    const buffer = Buffer.alloc(HEADER_READ_BYTES);
    const read = readSync(fd, buffer, 0, HEADER_READ_BYTES, 0);
    return buffer.subarray(0, read).toString("utf8");
  } finally {
    closeSync(fd);
  }
}

/**
 * The KB's `sources/` folder when it is a real folder inside the KB (not a
 * link, and not resolving anywhere else); undefined when there is none yet.
 */
function checkedSourcesDir(kbDir: string, create: boolean): string | undefined {
  const sourcesDir = join(kbDir, "sources");
  const refused = () => new KbDocumentError("this knowledge base's sources folder is a link or not a folder; it must be a real folder inside the knowledge base", "invalid_knowledgebase", 422);
  let stats;
  try {
    stats = lstatSync(sourcesDir);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw refused();
    if (!create) return undefined;
    try {
      mkdirSync(sourcesDir);
    } catch {
      throw refused();
    }
    stats = lstatSync(sourcesDir);
  }
  if (stats.isSymbolicLink() || !stats.isDirectory()) throw refused();
  if (realpathSync(sourcesDir) !== join(realpathSync(kbDir), "sources")) throw refused();
  return sourcesDir;
}

const MAX_DEPTH = 16;

/**
 * Every markdown document under the KB's `sources/`: the uploaded ones, and
 * files put there another way (on the host, or as pasted text), marked
 * `uploaded: false`. Links are not followed and not listed. Newest first.
 */
export function listKbDocuments(kbDir: string): KbDocument[] {
  const sourcesDir = checkedSourcesDir(kbDir, false);
  if (!sourcesDir) return [];
  const documents: KbDocument[] = [];
  const walk = (dir: string, prefix: string, depth: number) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.name.startsWith(".")) continue;
      const path = join(dir, entry.name);
      const relativePath = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (entry.isDirectory()) {
        if (depth < MAX_DEPTH) walk(path, relativePath, depth + 1);
        continue;
      }
      if (!entry.isFile() || !entry.name.toLowerCase().endsWith(".md")) continue;
      let stats;
      try {
        stats = lstatSync(path);
        if (!stats.isFile()) continue;
        const header = prefix ? undefined : uploadedDocumentHeader(entry.name, readStart(path));
        documents.push(header
          ? { id: entry.name.slice(0, -3), title: header.title, size: Math.max(0, stats.size - header.headerBytes), addedAt: header.addedAt, uploaded: true }
          : { id: relativePath, title: relativePath, size: stats.size, addedAt: new Date(stats.mtimeMs).toISOString(), uploaded: false });
      } catch {
        // Gone or unreadable since it was listed: left out.
      }
    }
  };
  walk(sourcesDir, "", 0);
  return documents.sort((a, b) => b.addedAt.localeCompare(a.addedAt) || a.id.localeCompare(b.id));
}

function newDocumentId(now: number): string {
  return `doc-${now.toString(36).padStart(9, "0")}-${randomBytes(6).toString("hex")}`;
}

/**
 * Store one uploaded document in the KB at `kbDir`. The caller has checked
 * that the KB exists and who is asking. A byte order mark at the start of the
 * text is not stored. Refused, with a plain message: a name
 * that is not a `.md` or `.txt` file's, text that is empty, too large, holds a
 * NUL or is not well-formed Unicode, a KB that is full, a title already in
 * the KB, and a `sources/` that is not a real folder inside the KB.
 */
export function storeKbDocument(kbDir: string, input: { title: unknown; content: unknown }, now: Date = new Date()): KbDocument {
  const named = documentTitleFromFileName(input.title);
  if (named === "invalid") throw new KbDocumentError(`title must be the file's name, ending in .md or .txt. ${ACCEPTED_TYPES_TEXT}`, "invalid_document", 400);
  if (named === "unsupported") throw new KbDocumentError(`${ACCEPTED_TYPES_TEXT} Other file types, PDF and Word among them, are not supported yet.`, "unsupported_type", 415);
  const { title, type } = named;
  if (typeof input.content !== "string") throw new KbDocumentError("content must be the file's text", "invalid_document", 400);
  // A byte order mark at the start is not part of the text: left out before the size is counted.
  const content = input.content.charCodeAt(0) === 0xfeff ? input.content.slice(1) : input.content;
  if (content.includes("\u0000") || /\p{Cs}/u.test(content)) {
    throw new KbDocumentError("This file is not plain text (it holds a NUL byte or text that is not valid Unicode), so it was not added.", "not_text", 400);
  }
  const bytes = Buffer.byteLength(content, "utf8");
  if (bytes > KB_DOCUMENT_LIMITS.maxDocumentBytes) {
    throw new KbDocumentError(`This file is larger than ${megabytes(KB_DOCUMENT_LIMITS.maxDocumentBytes)} MB, the most one document can hold.`, "too_large", 413);
  }
  if (!content.trim()) throw new KbDocumentError("This file is empty, so it was not added.", "empty_document", 400);
  const sourcesDir = checkedSourcesDir(kbDir, true)!;
  const current = listKbDocuments(kbDir);
  if (current.length >= KB_DOCUMENT_LIMITS.maxDocuments) {
    throw new KbDocumentError(`This knowledge base already holds ${KB_DOCUMENT_LIMITS.maxDocuments} documents, the most it can. Remove one first.`, "too_many_documents", 409);
  }
  if (current.reduce((sum, document) => sum + document.size, 0) + bytes > KB_DOCUMENT_LIMITS.maxTotalBytes) {
    throw new KbDocumentError(`This knowledge base can hold ${megabytes(KB_DOCUMENT_LIMITS.maxTotalBytes)} MB of documents in all, and this file would take it past that. Remove a document first.`, "knowledgebase_full", 409);
  }
  const folded = title.toLowerCase();
  if (current.some((document) => document.title.toLowerCase() === folded)) {
    throw new KbDocumentError(`A document named "${title}" is already in this knowledge base. Remove it first to replace it.`, "document_exists", 409);
  }
  const addedAt = now.toISOString();
  const text = `${documentHeader(title, type, addedAt)}${content}`;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    const id = newDocumentId(now.getTime());
    try {
      // Exclusive: a name that exists, a link included, is never written through.
      writeFileSync(join(sourcesDir, `${id}.md`), text, { flag: "wx" });
      return { id, title, size: bytes, addedAt, uploaded: true };
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw new KbDocumentError("the document could not be stored (is the knowledge base's folder read-only?)", "store_failed", 409);
    }
  }
  throw new KbDocumentError("the document could not be stored; try again", "store_failed", 409);
}

/**
 * Remove a document the upload route stored, by its id. Anything else under
 * `sources/` is refused: it was put there another way and is not this
 * route's to delete. The id is matched against the listing, never used as a path.
 */
export function removeKbDocument(kbDir: string, id: string): KbDocument {
  const notFound = () => new KbDocumentError("no document with that id in this knowledge base", "not_found", 404);
  const notUploaded = () => new KbDocumentError("This document was not added by upload (it was placed on the host, or added as text), so it can't be removed here.", "not_uploaded", 409);
  const documents = listKbDocuments(kbDir);
  const listed = documents.find((document) => document.id === id) ?? documents.find((document) => !document.uploaded && document.id === `${id}.md`);
  if (!listed) throw notFound();
  if (!listed.uploaded || !KB_DOCUMENT_ID.test(listed.id)) throw notUploaded();
  // The name comes from the listing's own entry and the id pattern: a plain file directly under sources/.
  const path = join(kbDir, "sources", `${listed.id}.md`);
  try {
    if (!lstatSync(path).isFile()) throw notFound();
    unlinkSync(path);
  } catch (error) {
    if (error instanceof KbDocumentError) throw error;
    if ((error as NodeJS.ErrnoException).code === "ENOENT") throw notFound();
    throw new KbDocumentError("the document could not be removed (is the knowledge base's folder read-only?)", "remove_failed", 409);
  }
  return listed;
}

function megabytes(bytes: number): number {
  return Math.round(bytes / 1024 / 1024);
}
