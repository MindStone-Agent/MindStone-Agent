/**
 * Files sent to the bot in a Teams 1:1 chat (#785): fetched, read as text, and put in front of the message the way the
 * Console puts a chat attachment's text (packages/api/src/files/context.ts and prependContextText in the Console).
 *
 * Mirrors the rules of Microsoft's Teams SDK for TypeScript (microsoft/teams.ts at df4d0e0c, 2026-12-22:
 * packages/api/src/models/file/file-download-info.ts, packages/apps/src/files/files-accessor.ts, download.ts,
 * download-url-expiry.ts), in our own raw-protocol code (no SDK, docs/operations/TEAMS_CONNECTOR_DESIGN.md):
 * - the attachment is `application/vnd.microsoft.teams.file.download.info` with a `name` and `content.downloadUrl`;
 * - without a file token only a pre-authorized address (a `tempauth` query parameter) is fetched; any other fails
 *   without a request, because SharePoint would refuse it;
 * - a token is asked for `<downloadUrl origin>/.default`, in the file's tenant, else the conversation's;
 * - redirects are followed (storage answers with a 302 to the host holding the bytes), https only, and a token is
 *   never sent to a host other than the downloadUrl's.
 * And ours, on top: the downloadUrl must be on a SharePoint host; every hop's host goes through the gateway's
 * public-address check (core knowledgebase/sources.ts), connecting to the checked address; at most 5 redirects;
 * 1 MiB; text types only; strict UTF-8. The downloadUrl, and any redirect's address, is a credential: nothing here
 * puts one in an error, a log line or a returned value.
 */
import { checkedAddresses, publicHostRefused, readCappedBody, requestPinned, UrlBodyTooLarge, UrlHostRefused, type ConnectorInboundFile } from "@mindstone-agent/core";

export const TEAMS_FILE_DOWNLOAD_INFO_CONTENT_TYPE = "application/vnd.microsoft.teams.file.download.info";
/** The largest file read, in bytes. */
export const TEAMS_FILE_MAX_BYTES = 1024 * 1024;
/** The most files read from one message; a message with more is refused. */
export const TEAMS_FILE_MAX_COUNT = 5;
/** Redirects followed for one download; one more is refused. */
export const TEAMS_FILE_MAX_REDIRECTS = 5;
const TEAMS_FILE_TIMEOUT_MS = 20_000;
/** A file token that takes longer is no token: a pre-authorized address is still fetched. */
const TEAMS_FILE_TOKEN_TIMEOUT_MS = 5_000;
/** The query parameter of a pre-authorized download address (the SDK's PRE_AUTHORIZED_PARAM). */
const PRE_AUTHORIZED_PARAM = "tempauth";
/**
 * The file types read, by extension, and the response types each may come with. A response type outside these
 * refuses the file; `application/octet-stream` (storage's usual answer) and no type are accepted, the extension
 * deciding.
 */
export const TEAMS_FILE_TYPES: Readonly<Record<string, readonly string[]>> = Object.freeze({
  txt: ["text/plain"],
  md: ["text/markdown", "text/x-markdown", "text/plain"],
  csv: ["text/csv", "text/plain"],
  json: ["application/json", "text/plain"],
});
const NEUTRAL_RESPONSE_TYPES = new Set(["", "application/octet-stream", "binary/octet-stream"]);

/** Supplies an app-only file token: `scope` is `<origin>/.default`. Undefined: no token (#480 plugs in here). */
export type TeamsFileTokenProvider = (scope: string, tenantId: string) => Promise<string | undefined>;

export type TeamsFileRead =
  | { ok: true; name: string; text: string }
  | { ok: false; reason: "unsupported" | "unavailable"; name: string; why: string };

const SHAREPOINT_SUFFIX = ".sharepoint.com";

/**
 * Local stubs may stand in for SharePoint only when the gateway's own environment sets MINDSTONE_TEAMS_ALLOW_STUB=1
 * and names each stub's exact origin in MINDSTONE_TEAMS_STUB_FILES_ORIGIN (comma-separated), as the smoke does. Never
 * on a real install.
 */
function stubFilesOrigins(): ReadonlySet<string> {
  if (process.env.MINDSTONE_TEAMS_ALLOW_STUB !== "1") return new Set();
  const origins = new Set<string>();
  for (const entry of (process.env.MINDSTONE_TEAMS_STUB_FILES_ORIGIN ?? "").split(",")) {
    try {
      if (entry.trim()) origins.add(new URL(entry.trim()).origin);
    } catch {
      // not an origin: ignored
    }
  }
  return origins;
}

/**
 * Why a downloadUrl isn't one this reads, or undefined: https on a SharePoint host, judged on the parsed hostname
 * (exact `.sharepoint.com` suffix, letters, digits, dots and dashes only, no punycode label), with no port and no
 * user name or password.
 */
export function teamsDownloadUrlProblem(downloadUrl: string): string | undefined {
  let url: URL;
  try {
    url = new URL(downloadUrl);
  } catch {
    return "not an address";
  }
  if (stubFilesOrigins().has(url.origin)) return undefined;
  if (url.protocol !== "https:") return "not https";
  if (url.username || url.password) return "has a user name or password";
  if (url.port) return "names a port";
  const host = url.hostname.toLowerCase();
  if (!/^[a-z0-9.-]+$/.test(host)) return "not a SharePoint host";
  if (host.split(".").some((label) => label.startsWith("xn--"))) return "not a SharePoint host";
  if (!host.endsWith(SHAREPOINT_SUFFIX) || host.length === SHAREPOINT_SUFFIX.length) return "not a SharePoint host";
  return undefined;
}

/** Whether the address is pre-authorized: its query has a `tempauth` parameter (any case). */
function preAuthorized(url: URL): boolean {
  return [...url.searchParams.keys()].some((key) => key.toLowerCase() === PRE_AUTHORIZED_PARAM);
}

/** The extension the file is read by: the platform's `fileType`, else the name's. */
function extensionOf(file: ConnectorInboundFile): string {
  const reported = file.fileType?.trim().toLowerCase().replace(/^\./, "");
  if (reported) return reported;
  const dot = file.name.lastIndexOf(".");
  return dot >= 0 ? file.name.slice(dot + 1).trim().toLowerCase() : "";
}

/** Settles as `promise` does, or rejects when `signal` aborts first. */
function untilAborted<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(signal.reason);
    // Watched first, so a promise that rejects after the abort is never an unhandled rejection.
    promise.then(
      (value) => {
        signal.removeEventListener("abort", onAbort);
        resolve(value);
      },
      (error) => {
        signal.removeEventListener("abort", onAbort);
        reject(error);
      },
    );
    if (signal.aborted) return onAbort();
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

/**
 * Fetches one file and reads it as text. A failure says only what kind it was (`why`), never an address.
 * `options.token`, when given, is asked for a token; a downloadUrl with no `tempauth` is fetched only with one.
 */
export async function fetchTeamsAttachment(
  file: ConnectorInboundFile,
  options: { token?: TeamsFileTokenProvider; conversationTenantId?: string; timeoutMs?: number; tokenTimeoutMs?: number } = {},
): Promise<TeamsFileRead> {
  const name = file.name;
  const unsupported = (why: string): TeamsFileRead => ({ ok: false, reason: "unsupported", name, why });
  const unavailable = (why: string): TeamsFileRead => ({ ok: false, reason: "unavailable", name, why });
  const extension = extensionOf(file);
  const responseTypes = Object.hasOwn(TEAMS_FILE_TYPES, extension) ? TEAMS_FILE_TYPES[extension]! : undefined;
  if (!responseTypes) return unsupported("a type that isn't read");
  const problem = teamsDownloadUrlProblem(file.downloadUrl);
  if (problem) return unavailable(`its address is ${problem}`);
  const start = new URL(file.downloadUrl);
  const stubOrigins = stubFilesOrigins();

  let bearer: string | undefined;
  if (options.token) {
    const tenantId = file.tenantId || options.conversationTenantId;
    if (tenantId) {
      try {
        // The token has its own time limit; one that fails or is late is no token.
        bearer = await untilAborted(options.token(`${start.origin}/.default`, tenantId), AbortSignal.timeout(options.tokenTimeoutMs ?? TEAMS_FILE_TOKEN_TIMEOUT_MS));
      } catch {
        bearer = undefined;
      }
    }
  }
  // Only a pre-authorized address works without a token: SharePoint would refuse any other, so it isn't sent.
  if (!bearer && !preAuthorized(start)) return unavailable("no file token, and its address isn't pre-authorized");

  // The download's time limit, with its redirects, starts after the token.
  const signal = AbortSignal.timeout(options.timeoutMs ?? TEAMS_FILE_TIMEOUT_MS);
  let url = start;
  for (let hop = 0; ; hop += 1) {
    const stubHop = stubOrigins.has(url.origin);
    if (!stubHop && url.protocol !== "https:") return unavailable("a redirect that isn't https");
    if (url.username || url.password) return unavailable("a redirect with a user name or password");
    let pinned: Array<{ address: string; family: number }>;
    try {
      pinned = stubHop ? [{ address: "127.0.0.1", family: 4 }] : await checkedAddresses(url.hostname, publicHostRefused, signal);
    } catch (error) {
      if (error instanceof UrlHostRefused) return unavailable(hop ? "a redirect to this machine or a private or metadata address" : "an address on this machine or a private network");
      return unavailable(signal.aborted ? "the download timed out" : hop ? "a redirect to a host that couldn't be resolved or is private" : "a host that couldn't be resolved");
    }
    // The token goes only to the downloadUrl's own host, never across a redirect to another.
    const headers: Record<string, string> = { Accept: "*/*", "Accept-Encoding": "gzip, br" };
    if (bearer && url.host === start.host) headers.Authorization = `Bearer ${bearer}`;
    let response: Awaited<ReturnType<typeof requestPinned>>;
    try {
      response = await requestPinned(url, pinned, signal, headers);
    } catch {
      return unavailable(signal.aborted ? "the download timed out" : "the download failed");
    }
    const status = response.statusCode ?? 0;
    if ([301, 302, 303, 307, 308].includes(status)) {
      const location = response.headers.location;
      response.destroy();
      if (!location) return unavailable("a redirect with no address");
      if (hop >= TEAMS_FILE_MAX_REDIRECTS) return unavailable("too many redirects");
      try {
        url = new URL(location, url);
      } catch {
        return unavailable("a redirect to an address that can't be read");
      }
      continue;
    }
    if (status < 200 || status >= 300) {
      response.destroy();
      return unavailable(`the download answered HTTP ${status}`);
    }
    const length = Number(response.headers["content-length"]);
    if (Number.isFinite(length) && length > TEAMS_FILE_MAX_BYTES) {
      response.destroy();
      return unsupported("larger than the limit");
    }
    const responseType = String(response.headers["content-type"] ?? "").split(";")[0]!.trim().toLowerCase();
    if (!NEUTRAL_RESPONSE_TYPES.has(responseType) && !responseTypes.includes(responseType)) {
      response.destroy();
      return unsupported("a response type that doesn't match its extension");
    }
    let body: Buffer;
    try {
      body = await readCappedBody(response, TEAMS_FILE_MAX_BYTES);
    } catch (error) {
      if (error instanceof UrlBodyTooLarge) return unsupported("larger than the limit");
      return unavailable(signal.aborted ? "the download timed out" : "the download failed");
    }
    if (body.includes(0)) return unsupported("not text");
    let text: string;
    try {
      text = new TextDecoder("utf-8", { fatal: true }).decode(body);
    } catch {
      return unsupported("not UTF-8 text");
    }
    return { ok: true, name, text };
  }
}

/**
 * The block put in front of the message, byte for byte as the Console builds it for a chat attachment read as text
 * (packages/api/src/files/context.ts, extractFileContext): the files in order, each with its name and its text.
 * A file with no text is left out, as the Console leaves it out; no file with text gives no block.
 * The Console also cuts a file's text to a token limit; files here are refused past TEAMS_FILE_MAX_BYTES instead.
 */
export function teamsAttachedDocumentsBlock(files: ReadonlyArray<{ name: string; text: string }>): string | undefined {
  let resultText = "";
  for (const file of files) {
    if (!file.text) continue;
    resultText += `${!resultText ? "Attached document(s):\n```md" : "\n\n---\n\n"}# "${file.name}"\n${file.text}\n`;
  }
  if (!resultText) return undefined;
  resultText += "\n```";
  return resultText;
}

/**
 * A file's name as a refusal quotes it: one line of at most 100 characters, with Teams markdown and HTML neutralized
 * (brackets, parentheses, emphasis, code, angle brackets, headings and table bars removed; a leading list marker
 * removed) and a URL broken so it can't render as a link.
 */
export function teamsQuotedFileName(name: string): string {
  let cleaned = name
    .normalize("NFKC")
    .replace(/[\u0000-\u001F\u007F-\u009F\u2028\u2029]+/g, " ")
    .replace(/\p{Cf}/gu, "")
    .replace(/[[\]()*_`<>#|\\~"]/g, "")
    .replace(/\s+/g, " ")
    .trim()
    .replace(/^(?:-+|\d+\.)\s*/, "");
  // A scheme's "://" and a "www." would let Teams render a link: both are broken.
  cleaned = cleaned.replace(/:\/\//g, "\uFF1A//").replace(/www\./gi, (match) => `${match.slice(0, 3)}\u2024`);
  const characters = [...cleaned];
  if (characters.length > 100) cleaned = `${characters.slice(0, 99).join("")}\u2026`;
  return cleaned || "a file";
}
