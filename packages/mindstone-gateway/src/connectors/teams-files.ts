/**
 * Files sent to the bot in a Teams 1:1 chat (#785): fetched, read as text, and put in front of the message the way the
 * Console puts a chat attachment's text (packages/api/src/files/context.ts and prependContextText in the Console).
 * Images pasted into a message in any chat (#785, slice b): fetched from the Bot API with the Bot Framework token and
 * passed to the turn as a Console turn's images are (turn-images.ts). Both go through one download path,
 * checkedDownload, below.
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
import { checkedAddresses, publicHostRefused, readCappedBody, requestPinned, UrlBodyTooLarge, UrlHostRefused, type ConnectorInboundFile, type ConnectorInboundImage } from "@mindstone-agent/core";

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

/**
 * Supplies an app-only file token: `scope` is `<origin>/.default`. Undefined: no token (#837: the Teams connector's
 * file token from its certificate; a client-secret install gives none).
 */
export type TeamsFileTokenProvider = (scope: string, tenantId: string) => Promise<string | undefined>;

export type TeamsFileRead =
  // `note` (#837): the file was read, but without a file token (why there was none, or that the host refused it), for
  // the gateway's log line. Never an address or a secret.
  | { ok: true; name: string; text: string; note?: string }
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

/**
 * Whether `scope` is one a file token may be asked for (#837): exactly `<origin>/.default`, the origin one whose
 * address `teamsDownloadUrlProblem` takes (an https SharePoint host, or a named stub origin with the stub flag), as
 * fetchTeamsAttachment asks for it. Anything else gets no token request.
 */
export function teamsFileTokenScopeOk(scope: string): boolean {
  const suffix = "/.default";
  if (typeof scope !== "string" || !scope.endsWith(suffix)) return false;
  const origin = scope.slice(0, -suffix.length);
  let url: URL;
  try {
    url = new URL(origin);
  } catch {
    return false;
  }
  return url.origin === origin && teamsDownloadUrlProblem(`${origin}/`) === undefined;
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

  let bearer: string | undefined;
  // Why a file token wasn't had (#837), for the log line: the request's fixed wording (an HTTP status and an OAuth error
  // code, never an address or a secret), or a plain kind.
  let tokenProblem: string | undefined;
  if (options.token) {
    const tenantId = file.tenantId || options.conversationTenantId;
    if (tenantId) {
      try {
        // The token has its own time limit; one that fails or is late is no token.
        bearer = await untilAborted(options.token(`${start.origin}/.default`, tenantId), AbortSignal.timeout(options.tokenTimeoutMs ?? TEAMS_FILE_TOKEN_TIMEOUT_MS));
      } catch (error) {
        bearer = undefined;
        const message = error instanceof Error ? error.message : "";
        tokenProblem = /^Teams file token request failed: HTTP \d{3}( \([a-z_]{1,64}\))?$/.test(message)
          ? message
          : error instanceof Error && error.name === "TimeoutError" ? "the file token took too long" : "the file token request failed";
      }
    }
  }
  // Only a pre-authorized address works without a token: SharePoint would refuse any other, so it isn't sent.
  if (!bearer && !preAuthorized(start)) return unavailable(tokenProblem ? `no file token (${tokenProblem}), and its address isn't pre-authorized` : "no file token, and its address isn't pre-authorized");

  const download = {
    maxBytes: TEAMS_FILE_MAX_BYTES,
    timeoutMs: options.timeoutMs ?? TEAMS_FILE_TIMEOUT_MS,
    acceptsType: (responseType: string) => NEUTRAL_RESPONSE_TYPES.has(responseType) || responseTypes.includes(responseType),
    typeProblem: "a response type that doesn't match its extension",
  };
  let read = await checkedDownload(start, { ...(bearer ? { bearer } : {}), ...download });
  // A pre-authorized address is read without a token until March 1, 2027: when the start host itself (the only one the
  // token goes to) refuses it with 401 or 403, it is fetched once more without the token, as before #837.
  let refused = false;
  if (!read.ok && bearer && preAuthorized(start) && read.startHostRefused) {
    refused = true;
    read = await checkedDownload(start, download);
  }
  // What happened to the token, for the log line whichever way the file goes.
  const tokenNote = tokenProblem ? `no file token (${tokenProblem})` : refused ? "the file token was refused" : undefined;
  if (!read.ok) return { ok: false, reason: read.reason, name, why: tokenNote ? `${read.why}; ${tokenNote}` : read.why };
  const body = read.body;
  if (body.includes(0)) return unsupported("not text");
  let text: string;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(body);
  } catch {
    return unsupported("not UTF-8 text");
  }
  return { ok: true, name, text, ...(tokenNote ? { note: tokenNote } : {}) };
}

// startHostRefused (#837): the start address's own host answered 401 or 403, the one answer a token can cause.
type CheckedDownload = { ok: true; body: Buffer } | { ok: false; reason: "unsupported" | "unavailable"; why: string; startHostRefused?: boolean };

/**
 * One download and its redirects, the one fetch path for a Teams file or image (#785): every hop https (a named stub
 * origin aside), with no user name or password, its host through core's public-address check and connected to the
 * checked address; at most TEAMS_FILE_MAX_REDIRECTS redirects; `bearer` sent only to `start`'s own host, never across a
 * redirect to another; the body capped at `maxBytes`; a response type `acceptsType` refuses is `typeProblem`. The time
 * limit covers the download and its redirects. A failure says what kind it was, never an address.
 */
async function checkedDownload(
  start: URL,
  options: { bearer?: string; maxBytes: number; timeoutMs: number; acceptsType: (responseType: string) => boolean; typeProblem: string },
): Promise<CheckedDownload> {
  const unsupported = (why: string): CheckedDownload => ({ ok: false, reason: "unsupported", why });
  const unavailable = (why: string): CheckedDownload => ({ ok: false, reason: "unavailable", why });
  const stubOrigins = stubFilesOrigins();
  const bearer = options.bearer;
  const signal = AbortSignal.timeout(options.timeoutMs);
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
    // The token goes only to the start address's own host, never across a redirect to another.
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
      const why = `the download answered HTTP ${status}`;
      return url.host === start.host && (status === 401 || status === 403) ? { ok: false, reason: "unavailable", why, startHostRefused: true } : unavailable(why);
    }
    const length = Number(response.headers["content-length"]);
    if (Number.isFinite(length) && length > options.maxBytes) {
      response.destroy();
      return unsupported("larger than the limit");
    }
    const responseType = String(response.headers["content-type"] ?? "").split(";")[0]!.trim().toLowerCase();
    if (!options.acceptsType(responseType)) {
      response.destroy();
      return unsupported(options.typeProblem);
    }
    let body: Buffer;
    try {
      body = await readCappedBody(response, options.maxBytes);
    } catch (error) {
      if (error instanceof UrlBodyTooLarge) return unsupported("larger than the limit");
      return unavailable(signal.aborted ? "the download timed out" : "the download failed");
    }
    return { ok: true, body };
  }
}

// ---------------------------------------------------------------------------
// Images (#785, slice b)
// ---------------------------------------------------------------------------

/** The largest image read, in bytes: 4 images in base64 stay under the chat request cap (32 MiB). */
export const TEAMS_IMAGE_MAX_BYTES = 5 * 1024 * 1024;

/**
 * The path of an inline image on the Bot API: it ends in `/v3/attachments/<id>/views/original`, the id letters, digits,
 * `_`, `.` and `-` (inline-image.ts INLINE_IMAGE_PATH, microsoft/teams.ts df4d0e0c). The same text in a query or a
 * fragment doesn't count: only the parsed path is matched.
 */
const INLINE_IMAGE_PATH = /\/v3\/attachments\/([\w.-]+)\/views\/original$/i;

/** Whether `contentUrl` is an inline image's location (the SDK's inlineImageId): judged on its parsed path. */
export function teamsInlineImageUrl(contentUrl: string): boolean {
  try {
    return INLINE_IMAGE_PATH.test(new URL(contentUrl).pathname);
  } catch {
    return false;
  }
}

/**
 * Whether `url` is under `serviceUrl` (the SDK's isUnderServiceUrl, download.ts): both parsed, the same origin, https
 * (a named stub origin aside), and a path starting with the service URL's path plus `/`, compared case-sensitively
 * with only percent escapes' hex digits normalized. Parsing first resolves dot segments, so they can't climb out.
 */
export function teamsUnderServiceUrl(url: string, serviceUrl: string | undefined): boolean {
  if (!serviceUrl) return false;
  let target: URL;
  let base: URL;
  try {
    target = new URL(url);
    base = new URL(serviceUrl);
  } catch {
    return false;
  }
  if ((base.protocol !== "https:" && !stubFilesOrigins().has(base.origin)) || target.origin !== base.origin) return false;
  // An origin leaves out a user name and password, so they are refused here, before a token is asked for.
  if (target.username || target.password) return false;
  const normalizeEscapes = (path: string) => path.replace(/%[0-9a-f]{2}/gi, (escape) => escape.toUpperCase());
  const basePath = `${base.pathname.replace(/\/+$/, "")}/`;
  return normalizeEscapes(target.pathname).startsWith(normalizeEscapes(basePath));
}

/** The format of image bytes, from their leading magic bytes (inline-image.ts sniffImageFormat): the stronger signal. */
export function teamsImageMimeType(bytes: Uint8Array): string | undefined {
  const startsWith = (signature: number[], offset = 0) => bytes.length >= offset + signature.length && signature.every((b, i) => bytes[offset + i] === b);
  if (startsWith([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return "image/png";
  if (startsWith([0xff, 0xd8, 0xff])) return "image/jpeg";
  if (startsWith([0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) || startsWith([0x47, 0x49, 0x46, 0x38, 0x39, 0x61])) return "image/gif";
  if (startsWith([0x52, 0x49, 0x46, 0x46]) && startsWith([0x57, 0x45, 0x42, 0x50], 8)) return "image/webp";
  return undefined;
}

export type TeamsImageRead =
  | { ok: true; mimeType: string; data: string }
  | { ok: false; reason: "unsupported" | "unavailable"; why: string };

/**
 * Fetches one inline image from the Bot API with the Bot Framework token (download.ts openInlineImageStream): its
 * contentUrl must be under the activity's serviceUrl, checked before the token is asked for, and the token goes only to
 * that host. The format comes from the bytes. `data` is base64, as the turn's image path takes it.
 */
export async function fetchTeamsImage(
  image: ConnectorInboundImage,
  options: { token: () => Promise<string>; timeoutMs?: number; tokenTimeoutMs?: number },
): Promise<TeamsImageRead> {
  const unavailable = (why: string): TeamsImageRead => ({ ok: false, reason: "unavailable", why });
  if (!teamsUnderServiceUrl(image.contentUrl, image.serviceUrl)) return unavailable("its address isn't under the activity's service URL");
  const start = new URL(image.contentUrl);
  let bearer: string;
  try {
    bearer = await untilAborted(options.token(), AbortSignal.timeout(options.tokenTimeoutMs ?? TEAMS_FILE_TOKEN_TIMEOUT_MS));
  } catch {
    return unavailable("no Bot Framework token");
  }
  if (!bearer) return unavailable("no Bot Framework token");
  const read = await checkedDownload(start, {
    bearer,
    maxBytes: TEAMS_IMAGE_MAX_BYTES,
    timeoutMs: options.timeoutMs ?? TEAMS_FILE_TIMEOUT_MS,
    // The bytes decide the format; the response's own type is only a hint.
    acceptsType: () => true,
    typeProblem: "a response type that isn't read",
  });
  if (!read.ok) return read;
  const mimeType = teamsImageMimeType(read.body);
  if (!mimeType) return { ok: false, reason: "unsupported", why: "not a PNG, JPEG, GIF or WebP image" };
  return { ok: true, mimeType, data: read.body.toString("base64") };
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
