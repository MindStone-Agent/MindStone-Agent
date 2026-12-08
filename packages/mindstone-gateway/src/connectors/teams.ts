import { createHash, createPublicKey, randomUUID, verify as verifySignature } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  connectorCredentialRefFromChannelConfig,
  connectorDataDir,
  registerConnector,
  resolveConnectorCredential,
  type ConnectorContext,
  type ConnectorHttpRequest,
  type ConnectorHttpResponse,
  type ConnectorInboundHandle,
  type ConnectorInboundMessage,
  type ConnectorOutboundMessage,
  type ConnectorSetupAdapter,
  type MindStoneConfig,
  type MindStoneConnector,
} from "@mindstone-agent/core";

/**
 * Microsoft Teams connector (issue #32, design #20: docs/operations/TEAMS_CONNECTOR_DESIGN.md).
 *
 * Raw Activity protocol, no Bot Framework / Agents SDK dependency:
 *   - Inbound: the Azure Bot Service POSTs activities to `/api/messages` on the
 *     Gateway's HTTP server (a route this connector adds while it runs, outside
 *     the Gateway's own auth). Every request must carry a Bot Connector JWT:
 *     RS256, signed by a key from the Bot Framework OpenID metadata whose
 *     endorsements include the activity's channel, `iss` the Bot Framework
 *     issuer, `aud` our app id, inside its validity window, and a `serviceurl`
 *     claim equal to the activity's serviceUrl. Then the activity's tenant must
 *     equal the configured tenant and its serviceUrl must be on the
 *     allowlist. Anything else is refused (401/403) and counted
 *     (recordRejected). Senders are then checked by the framework's
 *     fail-closed allowlist on the AAD object id.
 *   - Outbound: a client-credentials token from Entra (scope
 *     https://api.botframework.com/.default, the tenant's token endpoint), then
 *     POST {serviceUrl}/v3/conversations/{id}/activities. Replies ride the
 *     delivery queue (retry + dead-letter); the serviceUrl comes from a
 *     conversation-reference cache on disk, so a queued reply still goes out
 *     after a restart. Reply-only: no proactive first contact.
 *
 * The app password is a ref, the framework-primary credential (tokenEnv/tokenFile);
 * the app id and tenant id are plain values (appId, tenantId: what the Console
 * saves, #405) or refs (appIdEnv/appIdFile, tenantIdEnv/tenantIdFile), one or
 * the other. Nothing here logs a token or a message body.
 */

export const TEAMS_MESSAGES_PATH = "/api/messages";
const BOT_FRAMEWORK_ISSUER = "https://api.botframework.com";
const BOT_FRAMEWORK_SCOPE = "https://api.botframework.com/.default";
const DEFAULT_OPENID_METADATA_URL = "https://login.botframework.com/v1/.well-known/openidconfiguration";
/** Teams' public-cloud Bot Connector service URLs (smba.trafficmanager.net/<region>/). */
const DEFAULT_ALLOWED_SERVICE_URLS = ["https://smba.trafficmanager.net/"];
const TEAMS_CHANNEL_ID = "msteams";
const CLOCK_SKEW_SECONDS = 300;
const MAX_BODY_BYTES = 256 * 1024;
const MAX_TOKEN_CHARS = 16 * 1024;
const JWKS_MAX_AGE_MS = 24 * 60 * 60 * 1000;
/** An unknown key id refetches the keys at most this often, so forged kids can't make us hammer the metadata host. */
const JWKS_UNKNOWN_KID_REFRESH_MS = 5 * 60 * 1000;
/** A stale key set is refetched at most this often while the metadata host fails. */
const JWKS_STALE_RETRY_MS = 60 * 1000;
const FETCH_TIMEOUT_MS = 30_000;
const TOKEN_REFRESH_MARGIN_MS = 5 * 60 * 1000;
const SEEN_ACTIVITY_LIMIT = 1000;
const CONVERSATION_CACHE_LIMIT = 2000;
const CONVERSATION_TOUCH_MS = 60 * 60 * 1000;
/** Object keys that would reach the prototype of the parsed cache object. */
const UNSAFE_KEYS = new Set(["__proto__", "constructor", "prototype"]);
const GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type TeamsActivity = {
  type?: string;
  id?: string;
  timestamp?: string;
  serviceUrl?: string;
  channelId?: string;
  from?: { id?: string; name?: string; aadObjectId?: string };
  recipient?: { id?: string; name?: string };
  conversation?: { id?: string; conversationType?: string; tenantId?: string; isGroup?: boolean };
  channelData?: { tenant?: { id?: string } };
  text?: string;
  entities?: Array<{ type?: string; text?: string; mentioned?: { id?: string; name?: string } }>;
};

// ---------------------------------------------------------------------------
// Activity -> inbound mapping (pure, exported for the smoke)
// ---------------------------------------------------------------------------

function chatTypeOf(conversationType: string | undefined): ConnectorInboundMessage["chatType"] {
  if (conversationType === "personal") return "direct";
  if (conversationType === "groupChat") return "group";
  if (conversationType === "channel") return "channel";
  return undefined; // unknown: the trigger gate then needs a mention
}

/** The tenant an activity names: channelData.tenant.id, else conversation.tenantId. Undefined when missing or when the two disagree. */
export function teamsActivityTenant(activity: TeamsActivity): string | undefined {
  const fromChannelData = typeof activity.channelData?.tenant?.id === "string" ? activity.channelData.tenant.id.trim().toLowerCase() : undefined;
  const fromConversation = typeof activity.conversation?.tenantId === "string" ? activity.conversation.tenantId.trim().toLowerCase() : undefined;
  if (fromChannelData && fromConversation && fromChannelData !== fromConversation) return undefined;
  return fromChannelData || fromConversation || undefined;
}

/**
 * A `message` activity as a ConnectorInboundMessage; undefined for every other
 * activity type, our own messages, and messages with no text. The sender id is
 * the AAD object id (stable); a sender without one is passed on with no
 * senderId, which the framework's access check refuses. Mentions of the bot
 * (`<at>Name</at>` with a matching mention entity) are stripped from the text.
 */
export function teamsActivityToInbound(activity: TeamsActivity): ConnectorInboundMessage | undefined {
  if (activity.type !== "message") return undefined;
  const conversationId = activity.conversation?.id;
  if (typeof conversationId !== "string" || !conversationId) return undefined;
  const botId = activity.recipient?.id;
  if (botId && activity.from?.id === botId) return undefined; // never react to ourselves
  if (typeof activity.text !== "string") return undefined;

  let text = activity.text;
  let mentioned = false;
  for (const entity of Array.isArray(activity.entities) ? activity.entities : []) {
    if (entity?.type !== "mention" || !botId || entity.mentioned?.id !== botId) continue;
    mentioned = true;
    if (typeof entity.text === "string" && entity.text) text = text.split(entity.text).join("");
  }
  text = text.replace(/&nbsp;/g, " ").trim();
  if (!text) return undefined;

  // Object ids are GUIDs; lower-cased so they match an allowlist entry pasted in either case (setup lower-cases too).
  const aad = typeof activity.from?.aadObjectId === "string" && activity.from.aadObjectId.trim() ? activity.from.aadObjectId.trim().toLowerCase() : undefined;
  const tenantId = teamsActivityTenant(activity);
  return {
    messageId: typeof activity.id === "string" ? activity.id : undefined,
    text,
    senderId: aad,
    senderLabel: typeof activity.from?.name === "string" ? activity.from.name : undefined,
    chatId: conversationId,
    chatType: chatTypeOf(activity.conversation?.conversationType),
    mentioned,
    timestamp: typeof activity.timestamp === "string" ? activity.timestamp : undefined,
    metadata: {
      ...(tenantId ? { teamsTenantId: tenantId } : {}),
      ...(activity.conversation?.conversationType ? { teamsConversationType: activity.conversation.conversationType } : {}),
    },
  };
}

// ---------------------------------------------------------------------------
// serviceUrl allowlist
// ---------------------------------------------------------------------------

/** https, or http to a loopback address only (local stubs): config typos must not send secrets in cleartext. */
function isSecureOrLoopbackUrl(value: string): boolean {
  const url = parseHttpUrl(value);
  if (!url) return false;
  if (url.protocol === "https:") return true;
  return isLoopbackHost(url);
}

function isLoopbackHost(url: URL): boolean {
  return url.hostname === "127.0.0.1" || url.hostname === "localhost" || url.hostname === "[::1]";
}

/** Bot Framework OpenID metadata: Microsoft's host over https, or a loopback stub. */
function isAllowedOpenIdMetadataUrl(value: string): boolean {
  const url = parseHttpUrl(value);
  if (!url) return false;
  if (isLoopbackHost(url)) return true;
  return url.protocol === "https:" && url.host === "login.botframework.com";
}

function parseHttpUrl(value: string): URL | undefined {
  try {
    const url = new URL(value);
    if (url.protocol !== "https:" && url.protocol !== "http:") return undefined;
    if (url.username || url.password) return undefined;
    return url;
  } catch {
    return undefined;
  }
}

/**
 * Whether a serviceUrl may receive our replies (and with them, our bot token):
 * same scheme, host and port as an allowlist entry, and a path under the
 * entry's path on a segment boundary. No query, fragment or credentials.
 */
export function isAllowedTeamsServiceUrl(serviceUrl: string, allowlist: readonly string[]): boolean {
  const candidate = parseHttpUrl(serviceUrl);
  if (!candidate || candidate.search || candidate.hash) return false;
  const candidatePath = candidate.pathname.endsWith("/") ? candidate.pathname : `${candidate.pathname}/`;
  return allowlist.some((entry) => {
    const allowed = parseHttpUrl(entry);
    if (!allowed) return false;
    const allowedPath = allowed.pathname.endsWith("/") ? allowed.pathname : `${allowed.pathname}/`;
    return allowed.protocol === candidate.protocol && allowed.host === candidate.host && candidatePath.startsWith(allowedPath);
  });
}

// ---------------------------------------------------------------------------
// Admin write check (#405): what the Console may save under channels.teams
// ---------------------------------------------------------------------------

/**
 * The Bot Connector hosts Microsoft documents for Teams' global service URLs, one per cloud
 * (public, GCC, GCC High, DoD): "Send proactive messages" on Microsoft Learn. An allowedServiceUrls
 * entry saved from the Console must be https on one of these, or a loopback stub.
 */
export const TEAMS_SERVICE_URL_HOSTS = [
  "smba.trafficmanager.net",
  "smba.infra.gcc.teams.microsoft.com",
  "smba.infra.gov.teams.microsoft.us",
  "smba.infra.dod.teams.microsoft.us",
] as const;

const LOWER_GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

function senderListIssues(key: string, value: unknown): string[] {
  if (value === undefined) return [];
  if (!Array.isArray(value)) return [`channels.teams.${key} must be a list of Entra object IDs`];
  const bad = value.filter((entry) => typeof entry !== "string" || !LOWER_GUID.test(entry)).length;
  // The entries are never quoted back: one is a person's id, and a problem names the field only.
  return bad > 0 ? [`channels.teams.${key}: ${bad} ${bad === 1 ? "entry isn't" : "entries aren't"} an Entra object ID (a GUID in lower case; "*" is not allowed)`] : [];
}

/** Whether an allowedServiceUrls entry is one the Console may save: https on a documented Bot Connector host, or a loopback stub. */
export function isDocumentedTeamsServiceUrl(value: string): boolean {
  const url = parseHttpUrl(value);
  if (!url || url.search || url.hash) return false;
  if (isLoopbackHost(url)) return true;
  return url.protocol === "https:" && url.port === "" && (TEAMS_SERVICE_URL_HOSTS as readonly string[]).includes(url.hostname);
}

/**
 * Problems with a `channels.teams` section as an admin write would store it (#405). Field names only,
 * never a value. The connector checks the same things again when it starts; this lets the admin API
 * refuse them when they are saved instead.
 */
export function teamsChannelConfigIssues(section: unknown): string[] {
  if (section === undefined || section === null) return [];
  if (typeof section !== "object" || Array.isArray(section)) return ["channels.teams must be an object"];
  const teams = section as Record<string, unknown>;
  const issues: string[] = [];
  if (teams.enabled !== undefined && typeof teams.enabled !== "boolean") issues.push("channels.teams.enabled must be true or false");
  for (const [plain, env, file, label] of [["appId", "appIdEnv", "appIdFile", "app (client) ID"], ["tenantId", "tenantIdEnv", "tenantIdFile", "directory (tenant) ID"]] as const) {
    const value = teams[plain];
    if (value === undefined) continue;
    if (typeof value !== "string" || !GUID.test(value.trim())) issues.push(`channels.teams.${plain} must be the ${label}, a GUID`);
    if (teams[env] !== undefined || teams[file] !== undefined) issues.push(`channels.teams: set ${plain} or ${env}/${file}, not both`);
  }
  issues.push(...senderListIssues("allowedSenders", teams.allowedSenders));
  issues.push(...senderListIssues("ownerSenders", teams.ownerSenders));
  if (teams.allowedServiceUrls !== undefined) {
    const urls = teams.allowedServiceUrls;
    if (!Array.isArray(urls) || urls.length === 0) {
      issues.push("channels.teams.allowedServiceUrls must be a non-empty list of URLs (remove it to use the default)");
    } else if (urls.some((entry) => typeof entry !== "string" || !isDocumentedTeamsServiceUrl(entry))) {
      issues.push(`channels.teams.allowedServiceUrls: each entry must be https on a Teams Bot Connector host (${TEAMS_SERVICE_URL_HOSTS.join(", ")}) with no query, or a loopback address for a local stub`);
    }
  }
  return issues;
}

// ---------------------------------------------------------------------------
// Bot Connector JWT verification
// ---------------------------------------------------------------------------

export type TeamsJwk = { kty?: string; kid?: string; n?: string; e?: string; endorsements?: unknown };

/** `status` is the HTTP answer Microsoft prescribes when it isn't 401 (an unendorsed key is 403). */
export type BotFrameworkJwtResult = { ok: true; claims: Record<string, unknown> } | { ok: false; reason: string; status?: 403 };

const BASE64URL = /^[A-Za-z0-9_-]+$/;

function decodeJsonSegment(segment: string): Record<string, unknown> | undefined {
  try {
    const parsed = JSON.parse(Buffer.from(segment, "base64url").toString("utf-8"));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}

/**
 * Verify a Bot Connector bearer token. `reason` on failure is a fixed label
 * (safe to count and store), never token or request content.
 */
export async function verifyBotFrameworkJwt(
  token: string,
  options: {
    appId: string;
    channelId: string;
    serviceUrl: string;
    getKey: (kid: string) => Promise<TeamsJwk | undefined>;
    nowSeconds?: number;
  },
): Promise<BotFrameworkJwtResult> {
  if (!token || token.length > MAX_TOKEN_CHARS) return { ok: false, reason: "token missing or too long" };
  const parts = token.split(".");
  if (parts.length !== 3 || !parts.every((part) => BASE64URL.test(part))) return { ok: false, reason: "token malformed" };
  const [headerPart, payloadPart, signaturePart] = parts as [string, string, string];
  const header = decodeJsonSegment(headerPart);
  const claims = decodeJsonSegment(payloadPart);
  if (!header || !claims) return { ok: false, reason: "token malformed" };
  if (header.alg !== "RS256") return { ok: false, reason: "token algorithm not RS256" };
  if (typeof header.kid !== "string" || !header.kid) return { ok: false, reason: "token has no key id" };

  const jwk = await options.getKey(header.kid);
  if (!jwk || jwk.kty !== "RSA" || typeof jwk.n !== "string" || typeof jwk.e !== "string") return { ok: false, reason: "token signing key unknown" };
  // Bot Framework keys name the channels they may sign for; Microsoft prescribes 403 when the endorsement is missing.
  if (!Array.isArray(jwk.endorsements) || !jwk.endorsements.includes(options.channelId)) return { ok: false, reason: "signing key not endorsed for this channel", status: 403 };

  let valid = false;
  try {
    const key = createPublicKey({ key: { kty: "RSA", n: jwk.n, e: jwk.e }, format: "jwk" });
    valid = verifySignature("RSA-SHA256", Buffer.from(`${headerPart}.${payloadPart}`), key, Buffer.from(signaturePart, "base64url"));
  } catch {
    valid = false;
  }
  if (!valid) return { ok: false, reason: "token signature invalid" };

  if (claims.iss !== BOT_FRAMEWORK_ISSUER) return { ok: false, reason: "token issuer not Bot Framework" };
  const aud = claims.aud;
  const audOk = typeof aud === "string" ? aud === options.appId : Array.isArray(aud) && aud.length > 0 && aud.every((value) => value === options.appId);
  if (!audOk) return { ok: false, reason: "token audience is not this bot" };
  const now = options.nowSeconds ?? Math.floor(Date.now() / 1000);
  if (typeof claims.exp !== "number" || !Number.isFinite(claims.exp)) return { ok: false, reason: "token has no expiry" };
  if (now > claims.exp + CLOCK_SKEW_SECONDS) return { ok: false, reason: "token expired" };
  if (claims.nbf !== undefined && (typeof claims.nbf !== "number" || now + CLOCK_SKEW_SECONDS < claims.nbf)) return { ok: false, reason: "token not yet valid" };
  // The token is bound to the serviceUrl it was issued for: a replayed token can't point our replies elsewhere.
  // The Bot Connector names the claim `serviceurl` (the Bot Framework SDKs' ServiceUrlClaim); a
  // camel-case `serviceUrl` is read too, and when both are present they must agree.
  const claimed = [claims.serviceurl, claims.serviceUrl].filter((value) => value !== undefined);
  if (claimed.length === 0 || !claimed.every((value) => value === options.serviceUrl)) return { ok: false, reason: "token serviceUrl does not match the activity" };
  return { ok: true, claims };
}

/** The Bot Framework signing keys from the OpenID metadata, cached; refetched daily and (rate-limited) on an unknown key id. Exported for the smoke. */
export class BotFrameworkKeys {
  #keys = new Map<string, TeamsJwk>();
  #fetchedAt = 0;
  #lastAttempt = 0;
  #inFlight: Promise<void> | undefined;

  constructor(private readonly metadataUrl: string) {}

  async refresh(): Promise<void> {
    if (this.#inFlight) return this.#inFlight;
    this.#inFlight = (async () => {
      this.#lastAttempt = Date.now();
      const metadataUrl = new URL(this.metadataUrl);
      const metadata = await fetchJson(this.metadataUrl, { method: "GET" }, "OpenID metadata");
      const jwksUri = typeof metadata.jwks_uri === "string" ? parseHttpUrl(metadata.jwks_uri) : undefined;
      // The keys must come from the metadata host itself.
      if (!jwksUri || jwksUri.origin !== metadataUrl.origin) throw new Error("Teams OpenID metadata has no usable jwks_uri (must be on the metadata host)");
      const jwks = await fetchJson(jwksUri.toString(), { method: "GET" }, "signing keys");
      const keys = new Map<string, TeamsJwk>();
      for (const key of Array.isArray(jwks.keys) ? (jwks.keys as TeamsJwk[]) : []) {
        if (key && typeof key.kid === "string" && key.kty === "RSA") keys.set(key.kid, key);
      }
      if (keys.size === 0) throw new Error("Teams signing keys: none usable");
      this.#keys = keys;
      this.#fetchedAt = Date.now();
    })().finally(() => {
      this.#inFlight = undefined;
    });
    return this.#inFlight;
  }

  async get(kid: string): Promise<TeamsJwk | undefined> {
    const sinceAttempt = Date.now() - this.#lastAttempt;
    // Both refetches are rate-limited, so a failing metadata host isn't hit on every request.
    const stale = Date.now() - this.#fetchedAt > JWKS_MAX_AGE_MS && sinceAttempt > JWKS_STALE_RETRY_MS;
    const unknown = !this.#keys.has(kid) && sinceAttempt > JWKS_UNKNOWN_KID_REFRESH_MS;
    if (stale || unknown) {
      try {
        await this.refresh();
      } catch {
        // Keep the keys we have; an unknown kid then fails closed.
      }
    }
    if (Date.now() - this.#fetchedAt > 2 * JWKS_MAX_AGE_MS) return undefined; // keys too old to trust
    return this.#keys.get(kid);
  }
}

// ---------------------------------------------------------------------------
// Config, credentials, outbound token
// ---------------------------------------------------------------------------

async function fetchJson(url: string, init: RequestInit, label: string): Promise<Record<string, unknown>> {
  const response = await fetch(url, { ...init, redirect: "error", signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
  const payload = (await response.json().catch(() => undefined)) as Record<string, unknown> | undefined;
  if (!response.ok || !payload || typeof payload !== "object") {
    // Only a short OAuth error code, never a body.
    const code = typeof payload?.error === "string" && /^[a-z_]{1,64}$/.test(payload.error) ? ` (${payload.error})` : "";
    throw new Error(`Teams ${label} request failed: HTTP ${response.status}${code}`);
  }
  return payload;
}

function stringSetting(ctx: ConnectorContext, key: string): string | undefined {
  const value = ctx.channelConfig[key];
  return typeof value === "string" && value.trim() ? value.trim() : undefined;
}

/**
 * The app id or tenant id: the plain value (`appId`, `tenantId`: identifiers, not secrets, which the
 * Console saves, #405), or a ref (`…Env`/`…File`). Both at once is refused: which one wins would be a guess.
 */
function resolveIdentifier(ctx: ConnectorContext, plainKey: string, envKey: string, fileKey: string, label: string): string {
  const plain = ctx.channelConfig[plainKey];
  const hasRef = ctx.channelConfig[envKey] !== undefined || ctx.channelConfig[fileKey] !== undefined;
  if (plain !== undefined) {
    if (hasRef) throw new Error(`Teams ${label}: set ${plainKey} or ${envKey}/${fileKey}, not both`);
    if (typeof plain !== "string" || !plain.trim()) throw new Error(`Teams ${label} (${plainKey}) must be a non-empty string`);
    return plain.trim();
  }
  return resolveRef(ctx, envKey, fileKey, label);
}

function resolveRef(ctx: ConnectorContext, envKey: string, fileKey: string, label: string): string {
  const ref = connectorCredentialRefFromChannelConfig({ tokenEnv: ctx.channelConfig[envKey], tokenFile: ctx.channelConfig[fileKey] });
  const resolved = ref ? resolveConnectorCredential(ref) : undefined;
  if (!resolved?.present) throw new Error(`Teams ${label} unresolved (${envKey}/${fileKey})${resolved && !resolved.present && resolved.error ? `: ${resolved.error}` : ""}`);
  return resolved.value;
}

type TeamsSettings = {
  appId: string;
  appPassword: string;
  tenantId: string;
  tokenUrl: string;
  openIdMetadataUrl: string;
  allowedServiceUrls: string[];
};

/** Everything the connector needs, resolved and validated; throws (fail closed) on anything missing. */
function teamsSettings(ctx: ConnectorContext): TeamsSettings {
  if (!ctx.credential) throw new Error("Teams app password is not resolved (configure tokenEnv or tokenFile)");
  const appId = resolveIdentifier(ctx, "appId", "appIdEnv", "appIdFile", "app id");
  const tenantId = resolveIdentifier(ctx, "tenantId", "tenantIdEnv", "tenantIdFile", "tenant id").toLowerCase();
  // An empty or malformed tenant would allow nobody anyway; refuse to start instead.
  if (!GUID.test(tenantId)) throw new Error("Teams tenant id must be the directory (tenant) GUID");
  let allowedServiceUrls = DEFAULT_ALLOWED_SERVICE_URLS;
  if (ctx.channelConfig.allowedServiceUrls !== undefined) {
    const raw = ctx.channelConfig.allowedServiceUrls;
    if (!Array.isArray(raw) || raw.length === 0) throw new Error("Teams allowedServiceUrls must be a non-empty list of URLs");
    allowedServiceUrls = raw.map((entry) => {
      if (typeof entry !== "string" || !isSecureOrLoopbackUrl(entry.trim())) throw new Error("Teams allowedServiceUrls holds an entry that is not an https URL (http only to loopback)");
      return entry.trim();
    });
  }
  const tokenUrl = stringSetting(ctx, "tokenUrl") ?? `https://login.microsoftonline.com/${tenantId}/oauth2/v2.0/token`;
  const openIdMetadataUrl = stringSetting(ctx, "openIdMetadataUrl") ?? DEFAULT_OPENID_METADATA_URL;
  if (!isSecureOrLoopbackUrl(tokenUrl)) throw new Error("Teams tokenUrl must be https (http only to loopback)");
  // The metadata decides which keys are trusted, so the override is not a way to switch validation
  // off: it may point only at Microsoft's Bot Framework login host or at a loopback stub.
  if (!isAllowedOpenIdMetadataUrl(openIdMetadataUrl)) {
    throw new Error("Teams openIdMetadataUrl may only be https://login.botframework.com/… or a loopback address (a local stub)");
  }
  return { appId, appPassword: ctx.credential, tenantId, tokenUrl, openIdMetadataUrl, allowedServiceUrls };
}

const botTokens = new Map<string, { token: string; expiresAt: number }>();
/** One token request at a time per app: concurrent sends wait for it. */
const botTokenRequests = new Map<string, Promise<string>>();

function botTokenKey(settings: TeamsSettings): string {
  // The secret's hash is in the key, so a rotated secret never reuses a token fetched with the old one.
  return `${settings.tokenUrl}\n${settings.appId}\n${createHash("sha256").update(settings.appPassword).digest("hex")}`;
}

/** A Bot Connector access token (client credentials), cached until shortly before it expires. */
async function botToken(ctx: ConnectorContext, settings: TeamsSettings): Promise<string> {
  const key = botTokenKey(settings);
  const cached = botTokens.get(key);
  if (cached && cached.expiresAt - TOKEN_REFRESH_MARGIN_MS > Date.now()) return cached.token;
  const inFlight = botTokenRequests.get(key);
  if (inFlight) return inFlight;
  const request = requestBotToken(ctx, settings, key).finally(() => botTokenRequests.delete(key));
  botTokenRequests.set(key, request);
  return request;
}

async function requestBotToken(ctx: ConnectorContext, settings: TeamsSettings, key: string): Promise<string> {
  const payload = await fetchJson(
    settings.tokenUrl,
    {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "client_credentials",
        client_id: settings.appId,
        client_secret: settings.appPassword,
        scope: BOT_FRAMEWORK_SCOPE,
      }).toString(),
    },
    "token",
  );
  const token = typeof payload.access_token === "string" ? payload.access_token : undefined;
  const expiresIn = Number(payload.expires_in);
  if (!token) throw new Error("Teams token response had no access_token");
  ctx.registerSecret?.(token);
  botTokens.set(key, { token, expiresAt: Date.now() + (Number.isFinite(expiresIn) && expiresIn > 0 ? expiresIn : 3600) * 1000 });
  return token;
}

// ---------------------------------------------------------------------------
// Conversation-reference cache
// ---------------------------------------------------------------------------

export type TeamsConversationReference = {
  serviceUrl: string;
  tenantId: string;
  botId?: string;
  conversationType?: string;
  updatedAt: string;
};

type ConversationCacheFile = { conversations: Record<string, TeamsConversationReference> };

function conversationCachePath(): string {
  return join(connectorDataDir("teams"), "conversations.json");
}

/** The cache file; throws when it exists but can't be read (never read as empty). */
function readConversationCache(): ConversationCacheFile {
  const path = conversationCachePath();
  if (!existsSync(path)) return { conversations: {} };
  const parsed = JSON.parse(readFileSync(path, "utf-8")) as ConversationCacheFile;
  if (!parsed || typeof parsed !== "object" || !parsed.conversations || typeof parsed.conversations !== "object") {
    throw new Error("Teams conversation cache is malformed");
  }
  return parsed;
}

function writeConversationCache(file: ConversationCacheFile): void {
  const path = conversationCachePath();
  mkdirSync(connectorDataDir("teams"), { recursive: true });
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  try {
    writeFileSync(temp, `${JSON.stringify(file, null, 2)}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, path);
  } catch (error) {
    try {
      unlinkSync(temp);
    } catch {
      // never written
    }
    throw error;
  }
}

/** Remember where a conversation's replies go. Only called for verified, tenant-checked, allowlisted activities. */
function rememberConversation(conversationId: string, reference: Omit<TeamsConversationReference, "updatedAt">): void {
  if (UNSAFE_KEYS.has(conversationId)) return;
  let file: ConversationCacheFile;
  try {
    file = readConversationCache();
  } catch {
    // A corrupt cache is moved aside, never silently overwritten.
    const path = conversationCachePath();
    try {
      renameSync(path, `${path}.corrupt-${Date.now()}`);
    } catch {
      // gone meanwhile
    }
    file = { conversations: {} };
  }
  const previous = Object.hasOwn(file.conversations, conversationId) ? file.conversations[conversationId] : undefined;
  if (
    previous &&
    previous.serviceUrl === reference.serviceUrl &&
    previous.tenantId === reference.tenantId &&
    previous.botId === reference.botId &&
    previous.conversationType === reference.conversationType &&
    // Refreshed hourly while in use, so eviction drops the least recently used, not the oldest.
    Date.now() - Date.parse(previous.updatedAt) < CONVERSATION_TOUCH_MS
  ) {
    return;
  }
  file.conversations[conversationId] = { ...reference, updatedAt: new Date().toISOString() };
  const ids = Object.keys(file.conversations);
  if (ids.length > CONVERSATION_CACHE_LIMIT) {
    ids
      .sort((a, b) => (file.conversations[a]!.updatedAt < file.conversations[b]!.updatedAt ? -1 : 1))
      .slice(0, ids.length - CONVERSATION_CACHE_LIMIT)
      .forEach((id) => delete file.conversations[id]);
  }
  writeConversationCache(file);
}

// ---------------------------------------------------------------------------
// Setup wizard
// ---------------------------------------------------------------------------

const TEAMS_SETUP: ConnectorSetupAdapter = {
  async configure({ config, prompter }) {
    const appIdEnv = await prompter.text({ message: "Environment variable holding the bot's Microsoft App (client) id", placeholder: "MINDSTONE_TEAMS_APP_ID" });
    const passwordEnv = await prompter.text({
      message: "Environment variable holding the bot's client secret (the secret itself never enters config)",
      placeholder: "MINDSTONE_TEAMS_APP_PASSWORD",
    });
    const tenantEnv = await prompter.text({ message: "Environment variable holding your directory (tenant) id (single-tenant bot)", placeholder: "MINDSTONE_TEAMS_TENANT_ID" });
    const allow = await prompter.text({
      message: "Allowed senders: Entra object ids, comma-separated (empty = nobody, access fails closed)",
      placeholder: "00000000-0000-0000-0000-000000000000",
    });
    const allowedSenders = String(allow ?? "")
      .split(",")
      .map((entry) => entry.trim().toLowerCase())
      .filter(Boolean);
    const channels = { ...(config.channels ?? {}) } as Record<string, unknown>;
    channels.teams = {
      enabled: true,
      appIdEnv: String(appIdEnv).trim(),
      tokenEnv: String(passwordEnv).trim(),
      tenantIdEnv: String(tenantEnv).trim(),
      allowedSenders,
    };
    await prompter.note(
      [
        "Nothing is created in Azure by this setup. You still need:",
        "1. A single-tenant Entra app registration (the ids and secret above).",
        "2. An Azure Bot resource on that app, with the Microsoft Teams channel enabled.",
        `3. Its messaging endpoint set to https://<your public host>${TEAMS_MESSAGES_PATH}, reverse-proxied to the Gateway.`,
        "4. A Teams app package for the bot uploaded to your tenant.",
        "See docs/operations/TEAMS_SETUP.md (or set it up in the Console: Settings > Microsoft Teams).",
      ].join("\n"),
      "Microsoft Teams",
    );
    return { config: { ...config, channels } as MindStoneConfig };
  },
  disable(config) {
    const channels = { ...(config.channels ?? {}) } as Record<string, unknown>;
    const section = channels.teams;
    channels.teams = { ...(typeof section === "object" && section !== null ? section : {}), enabled: false };
    return { ...config, channels } as MindStoneConfig;
  },
};

// ---------------------------------------------------------------------------
// Connector
// ---------------------------------------------------------------------------

function headerValue(headers: ConnectorHttpRequest["headers"], name: string): string | undefined {
  const value = headers[name];
  return Array.isArray(value) ? undefined : value; // a repeated header is refused, not guessed at
}

export const TEAMS_CONNECTOR: MindStoneConnector = {
  id: "teams",
  meta: {
    id: "teams",
    label: "Microsoft Teams",
    blurb: "Gateway-owned Teams connector via the Activity protocol (Azure Bot Service POSTs to /api/messages; needs a public HTTPS endpoint).",
    docsPath: "docs/operations/TEAMS_CONNECTOR_DESIGN.md",
  },
  capabilities: { chatTypes: ["direct", "group", "channel"], media: false, nativeCommands: false },
  setup: TEAMS_SETUP,

  async startInbound(ctx, onMessage): Promise<ConnectorInboundHandle> {
    const settings = teamsSettings(ctx);
    if (!ctx.registerHttpRoute) throw new Error("Teams needs the Gateway's HTTP server to receive activities; this host has none");
    // Validate everything up front: bad metadata or credentials fail VISIBLY at startup.
    const keys = new BotFrameworkKeys(settings.openIdMetadataUrl);
    await keys.refresh();
    botTokens.delete(botTokenKey(settings));
    await botToken(ctx, settings);

    let stopped = false;
    const seen = new Set<string>();
    const refuse = (status: number, reason: string): ConnectorHttpResponse => {
      ctx.recordRejected?.(reason);
      return { status, body: { error: status === 401 ? "unauthorized" : status === 400 ? "bad request" : "forbidden" } };
    };

    const handle = async (request: ConnectorHttpRequest): Promise<ConnectorHttpResponse> => {
      if (stopped) return { status: 503, body: { error: "not running" } };
      const authorization = headerValue(request.headers, "authorization");
      const match = authorization ? /^Bearer ([^\s]+)$/.exec(authorization) : null;
      if (!match) return refuse(401, "missing bearer token");

      let activity: TeamsActivity;
      try {
        const parsed = JSON.parse(request.body.toString("utf-8")) as unknown;
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("not an object");
        activity = parsed as TeamsActivity;
      } catch {
        return refuse(400, "body is not an activity");
      }
      if (typeof activity.serviceUrl !== "string" || typeof activity.channelId !== "string") return refuse(400, "activity has no serviceUrl or channelId");

      const verified = await verifyBotFrameworkJwt(match[1]!, {
        appId: settings.appId,
        channelId: activity.channelId,
        serviceUrl: activity.serviceUrl,
        getKey: (kid) => keys.get(kid),
      });
      if (stopped) return { status: 503, body: { error: "not running" } };
      if (!verified.ok) return refuse(verified.status ?? 401, verified.reason);

      if (activity.channelId !== TEAMS_CHANNEL_ID) return refuse(403, "activity channel is not msteams");
      if (teamsActivityTenant(activity) !== settings.tenantId) return refuse(403, "activity tenant is not the configured tenant");
      if (!isAllowedTeamsServiceUrl(activity.serviceUrl, settings.allowedServiceUrls)) return refuse(403, "activity serviceUrl is not allowlisted");

      const inbound = teamsActivityToInbound(activity);
      const conversationId = activity.conversation?.id;
      if (!inbound || typeof conversationId !== "string") return { status: 200 };
      // A redelivered activity (the Bot Service retries on slow responses) is acknowledged, not answered twice.
      const seenKey = typeof activity.id === "string" ? `${conversationId}\n${activity.id}` : undefined;
      if (seenKey && seen.has(seenKey)) return { status: 200 };
      rememberConversation(conversationId, {
        serviceUrl: activity.serviceUrl,
        tenantId: settings.tenantId,
        botId: typeof activity.recipient?.id === "string" ? activity.recipient.id : undefined,
        conversationType: activity.conversation?.conversationType,
      });
      if (seenKey) {
        seen.add(seenKey);
        if (seen.size > SEEN_ACTIVITY_LIMIT) seen.delete(seen.values().next().value as string);
      }
      // Answer the Bot Service now; the turn runs behind it and replies through the queue.
      void onMessage(inbound).catch(() => undefined);
      return { status: 200 };
    };

    const precheck = (headers: ConnectorHttpRequest["headers"]): ConnectorHttpResponse | undefined => {
      if (stopped) return { status: 503, body: { error: "not running" } };
      const authorization = headerValue(headers, "authorization");
      // No bearer token: refused before the body is read.
      return authorization && /^Bearer [^\s]+$/.test(authorization) ? undefined : refuse(401, "missing bearer token");
    };
    const unregister = ctx.registerHttpRoute({ method: "POST", path: TEAMS_MESSAGES_PATH, maxBodyBytes: MAX_BODY_BYTES, precheck, handle });
    return {
      stop: () => {
        stopped = true;
        unregister();
      },
    };
  },

  async sendOutbound(ctx, message: ConnectorOutboundMessage): Promise<void> {
    const settings = teamsSettings(ctx);
    if (!message.chatId) throw new Error("Teams outbound requires chatId (conversation id)");
    const conversations = readConversationCache().conversations;
    const reference = !UNSAFE_KEYS.has(message.chatId) && Object.hasOwn(conversations, message.chatId) ? conversations[message.chatId] : undefined;
    if (!reference) throw new Error("Teams has no conversation reference for this chat (replies need an inbound message first; proactive messages are not supported)");
    if (reference.tenantId !== settings.tenantId) throw new Error("Teams conversation reference belongs to another tenant");
    if (!isAllowedTeamsServiceUrl(reference.serviceUrl, settings.allowedServiceUrls)) throw new Error("Teams conversation reference serviceUrl is not allowlisted");

    const token = await botToken(ctx, settings);
    const url = `${reference.serviceUrl.replace(/\/+$/, "")}/v3/conversations/${encodeURIComponent(message.chatId)}/activities`;
    const response = await fetch(url, {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      body: JSON.stringify({
        type: "message",
        text: message.text,
        textFormat: "markdown",
        conversation: { id: message.chatId },
        ...(reference.botId ? { from: { id: reference.botId } } : {}),
        ...(message.inReplyToMessageId ? { replyToId: message.inReplyToMessageId } : {}),
      }),
    });
    await response.body?.cancel().catch(() => undefined);
    if (response.status === 401 || response.status === 403) botTokens.delete(botTokenKey(settings));
    if (!response.ok) throw new Error(`Teams send failed: HTTP ${response.status}`);
  },

  async probe(ctx) {
    try {
      const settings = teamsSettings(ctx);
      await botToken(ctx, settings);
      return {
        ok: true,
        detail: `bot token acquired; the public messaging endpoint is not probed from inside: POST https://<your public host>${TEAMS_MESSAGES_PATH} should answer 401 without a token`,
      };
    } catch (error) {
      return { ok: false, detail: error instanceof Error ? error.message : String(error) };
    }
  },
};

registerConnector(TEAMS_CONNECTOR);
