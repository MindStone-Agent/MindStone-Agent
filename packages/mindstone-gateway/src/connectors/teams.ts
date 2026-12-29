import { constants as cryptoConstants, createHash, createPublicKey, randomUUID, sign as signData, verify as verifySignature } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  clientCertificateConfigured,
  connectorCredentialRefFromChannelConfig,
  connectorDataDir,
  loadClientCertificate,
  type ClientCertificate,
  registerConnector,
  resolveConnectorCredential,
  type ConnectorContext,
  type ConnectorHttpRequest,
  type ConnectorHttpResponse,
  type ConnectorCardAction,
  type ConnectorCardAnswer,
  type ConnectorInboundFile,
  type ConnectorInboundImage,
  type ConnectorInboundHandle,
  type ConnectorInboundMessage,
  type ConnectorOutboundMessage,
  type ConnectorSetupAdapter,
  type MindStoneConfig,
  type MindStoneConnector,
} from "@mindstone-agent/core";
import { ConnectorConfigError, ConnectorHttpError } from "./start-retry.js";
import { TEAMS_FILE_DOWNLOAD_INFO_CONTENT_TYPE, teamsFileTokenScopeOk, teamsInlineImageUrl } from "./teams-files.js";
import { noteTeamsCardActivity, TEAMS_CARD_VERB, teamsAnswerCardJson, teamsApprovalCardJson } from "./teams-cards.js";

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
 * The app's credential is one of two, never both: a client secret, a ref and the
 * framework-primary credential (tokenEnv/tokenFile); or (#480) a certificate, two
 * host-only files (certificateFile, certificateKeyFile), with which the token request
 * carries a PS256-signed client assertion instead of a secret. The app id and tenant
 * id are plain values (appId, tenantId: what the Console saves, #405) or refs
 * (appIdEnv/appIdFile, tenantIdEnv/tenantIdFile), one or the other. Nothing here
 * logs a token, a key, an assertion or a message body.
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
/** A typing indicator is worth a few seconds at most (#784): one that takes longer is dropped. */
const TYPING_TIMEOUT_MS = 5_000;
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
  attachments?: Array<{ contentType?: unknown; name?: unknown; content?: unknown; contentUrl?: unknown }>;
  /** An invoke's name (#786: `adaptiveCard/action`). */
  name?: string;
  /** An invoke's value, or an Action.Submit message's data (#786). */
  value?: unknown;
};

/** The content type of an Adaptive Card attachment and of an invoke's card answer (#786). */
const ADAPTIVE_CARD_CONTENT_TYPE = "application/vnd.microsoft.card.adaptive";
const CARD_ID = /^[0-9a-f]{32}$/;

/**
 * A press of an approval card's button (#786), or undefined for any other activity: an `adaptiveCard/action` invoke
 * whose action's verb is TEAMS_CARD_VERB (Action.Execute), or a message with no text whose `value` is the button's
 * data (Action.Submit, the fallback of older clients). The data must be exactly a card id (32 hex) and approve or
 * reject. Never our own activity.
 */
export function teamsCardActionOf(activity: TeamsActivity): ConnectorCardAction | undefined {
  const conversationId = activity.conversation?.id;
  if (typeof conversationId !== "string" || !conversationId) return undefined;
  const botId = activity.recipient?.id;
  if (botId && activity.from?.id === botId) return undefined;
  let data: unknown;
  let form: ConnectorCardAction["form"];
  if (activity.type === "invoke" && activity.name === "adaptiveCard/action") {
    const action = typeof activity.value === "object" && activity.value !== null ? (activity.value as { action?: { verb?: unknown; data?: unknown } }).action : undefined;
    if (!action || action.verb !== TEAMS_CARD_VERB) return undefined;
    data = action.data;
    form = "execute";
  } else if (activity.type === "message" && !(typeof activity.text === "string" && activity.text.trim()) && typeof activity.value === "object" && activity.value !== null) {
    data = activity.value;
    form = "submit";
  } else {
    return undefined;
  }
  const record = typeof data === "object" && data !== null ? (data as { c?: unknown; d?: unknown }) : {};
  if (typeof record.c !== "string" || !CARD_ID.test(record.c) || (record.d !== "approve" && record.d !== "reject")) return undefined;
  const aad = typeof activity.from?.aadObjectId === "string" && activity.from.aadObjectId.trim() ? activity.from.aadObjectId.trim().toLowerCase() : undefined;
  const tenantId = teamsActivityTenant(activity);
  return {
    cardId: record.c,
    choice: record.d,
    form,
    ...(aad ? { senderId: aad } : {}),
    ...(typeof activity.from?.name === "string" ? { senderLabel: activity.from.name } : {}),
    chatId: conversationId,
    chatType: chatTypeOf(activity.conversation?.conversationType),
    ...(typeof activity.id === "string" ? { messageId: activity.id } : {}),
    metadata: {
      ...(tenantId ? { teamsTenantId: tenantId } : {}),
      ...(activity.conversation?.conversationType ? { teamsConversationType: activity.conversation.conversationType } : {}),
    },
  };
}

/** The handler for card actions (#786), set by the host before inbound starts (answerCardAction). */
let cardActionHandler: ((ctx: ConnectorContext, action: ConnectorCardAction) => Promise<ConnectorCardAnswer>) | undefined;
/** What a card action gets while no host handler is set: nothing changes. */
const TEAMS_CARD_NO_HANDLER_TEXT = "I can't act on this card right now. Decide it on the Console's Approvals page.";
/** A button press Teams delivered again (the same activity): it was already received, and nothing changes. */
const TEAMS_CARD_REDELIVERED_TEXT = "This button press was already received.";

/**
 * An invoke's answer (Microsoft's `adaptiveCard/action` response): a card shown in place of the one that was pressed,
 * or, when the card should stay as it was (`keepCard`: the person can act and press again), a message beside it.
 */
function cardInvokeAnswer(answer: ConnectorCardAnswer): ConnectorHttpResponse {
  if (answer.keepCard) return { status: 200, body: { statusCode: 200, type: "application/vnd.microsoft.activity.message", value: answer.text } };
  return { status: 200, body: { statusCode: 200, type: ADAPTIVE_CARD_CONTENT_TYPE, value: teamsAnswerCardJson(answer) } };
}

/**
 * The images pasted into a message (#785, slice b), in any chat, as Microsoft's Teams SDK finds inline images
 * (files-accessor.ts inlineImageId at microsoft/teams.ts df4d0e0c): an `image/*` attachment whose contentUrl's path is
 * an inline image's on the Bot API. Teams can also send an image in the message itself, as a `data:` address
 * ("Send and receive inline images"): that one is taken too, and read as a Console turn's image part is, never fetched.
 * Any other attachment (a card's image, the text/html copy of the body) is skipped. Each carries the activity's
 * serviceUrl, which the fetch requires a hosted image's contentUrl to be under.
 */
/** An image sent in the message itself: a `data:` address (any form; turn-images.ts decides what is read). */
export const TEAMS_DATA_IMAGE = /^\s*data:/i;

export function teamsActivityImages(activity: TeamsActivity): ConnectorInboundImage[] {
  if (typeof activity.serviceUrl !== "string" || !activity.serviceUrl) return [];
  const images: ConnectorInboundImage[] = [];
  for (const attachment of Array.isArray(activity.attachments) ? activity.attachments : []) {
    if (typeof attachment?.contentType !== "string" || !/^image\//i.test(attachment.contentType)) continue;
    if (typeof attachment.contentUrl !== "string") continue;
    if (!teamsInlineImageUrl(attachment.contentUrl) && !TEAMS_DATA_IMAGE.test(attachment.contentUrl)) continue;
    images.push({ contentUrl: attachment.contentUrl, serviceUrl: activity.serviceUrl });
  }
  return images;
}

/**
 * The files of a personal (1:1) message (#785), as Microsoft's Teams SDK reads them (files-accessor.ts at
 * microsoft/teams.ts df4d0e0c): `file.download.info` attachments with a name and a `content.downloadUrl`, each field
 * narrowed to a string or dropped; anything else (the text/html copy of the message body, cards) is skipped. Group
 * chats and channels never carry one to a bot (Microsoft's "Send and receive files"), so none is read there.
 */
export function teamsActivityFiles(activity: TeamsActivity): ConnectorInboundFile[] {
  if (activity.conversation?.conversationType !== "personal") return [];
  const files: ConnectorInboundFile[] = [];
  for (const attachment of Array.isArray(activity.attachments) ? activity.attachments : []) {
    if (attachment?.contentType !== TEAMS_FILE_DOWNLOAD_INFO_CONTENT_TYPE) continue;
    const name = typeof attachment.name === "string" ? attachment.name : "";
    const content = typeof attachment.content === "object" && attachment.content !== null ? (attachment.content as Record<string, unknown>) : {};
    const downloadUrl = typeof content.downloadUrl === "string" ? content.downloadUrl : "";
    if (!name || !downloadUrl) continue;
    files.push({
      name,
      downloadUrl,
      ...(typeof content.tenantId === "string" && content.tenantId ? { tenantId: content.tenantId } : {}),
      ...(typeof content.fileType === "string" && content.fileType ? { fileType: content.fileType } : {}),
    });
  }
  return files;
}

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
  // A message may carry only files (#785, 1:1) or only images (#785, any chat): its text is then empty.
  const files = teamsActivityFiles(activity);
  const images = teamsActivityImages(activity);
  if (typeof activity.text !== "string" && files.length === 0 && images.length === 0) return undefined;

  let text = typeof activity.text === "string" ? activity.text : "";
  let mentioned = false;
  for (const entity of Array.isArray(activity.entities) ? activity.entities : []) {
    if (entity?.type !== "mention" || !botId || entity.mentioned?.id !== botId) continue;
    mentioned = true;
    if (typeof entity.text === "string" && entity.text) text = text.split(entity.text).join("");
  }
  text = text.replace(/&nbsp;/g, " ").trim();
  if (!text && files.length === 0 && images.length === 0) return undefined;

  // Object ids are GUIDs; lower-cased so they match an allowlist entry pasted in either case (setup lower-cases too).
  const aad = typeof activity.from?.aadObjectId === "string" && activity.from.aadObjectId.trim() ? activity.from.aadObjectId.trim().toLowerCase() : undefined;
  const tenantId = teamsActivityTenant(activity);
  return {
    messageId: typeof activity.id === "string" ? activity.id : undefined,
    text,
    ...(files.length > 0 ? { files } : {}),
    ...(images.length > 0 ? { images } : {}),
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

/**
 * A local stub may stand in for Microsoft (the token endpoint, the signing keys, a Bot Connector service URL) only
 * when the gateway host sets MINDSTONE_TEAMS_ALLOW_STUB=1 in the gateway's own environment: the smokes and the
 * Console's journey do. Never from the config file, the admin API or the Console.
 */
export const TEAMS_STUB_ENV = "MINDSTONE_TEAMS_ALLOW_STUB";
function stubAllowed(): boolean {
  return process.env[TEAMS_STUB_ENV] === "1";
}

/** https, or http to a loopback stub (with the stub flag only): config typos must not send secrets in cleartext. */
function isSecureOrLoopbackUrl(value: string): boolean {
  const url = parseHttpUrl(value);
  if (!url) return false;
  if (url.protocol === "https:" && !isLoopbackHost(url)) return true;
  return isLoopbackHost(url) && stubAllowed();
}

function isLoopbackHost(url: URL): boolean {
  return url.hostname === "127.0.0.1" || url.hostname === "localhost" || url.hostname === "[::1]";
}

/** Bot Framework OpenID metadata: Microsoft's host over https, or a loopback stub (with the stub flag only). */
function isAllowedOpenIdMetadataUrl(value: string): boolean {
  const url = parseHttpUrl(value);
  if (!url) return false;
  if (isLoopbackHost(url)) return stubAllowed();
  return url.protocol === "https:" && url.host === "login.botframework.com";
}

/**
 * The Microsoft Entra token host a tokenUrl may name: the commercial cloud's. The connector's scope, issuer and
 * signing-key host are the commercial cloud's too; GCC High and DoD are not supported yet (TEAMS_SETUP.md).
 */
export const ENTRA_TOKEN_HOSTS = ["login.microsoftonline.com"] as const;

/**
 * Why a tokenUrl can't be used, or undefined. The connector sends the client secret there, so it must be the
 * tenant's own Entra token endpoint, https://<Entra host>/<tenant>/oauth2/v2.0/token exactly (no port, query or
 * fragment), or a loopback stub with the stub flag. With no tenant given (a tenant ref the caller can't read),
 * any tenant GUID in the path is accepted.
 */
export function teamsTokenUrlProblem(value: unknown, tenantId?: string): string | undefined {
  const url = typeof value === "string" ? parseHttpUrl(value.trim()) : undefined;
  if (url && isLoopbackHost(url) && stubAllowed()) return undefined;
  const path = url?.pathname ?? "";
  const tenantPath = tenantId ? path === `/${tenantId.toLowerCase()}/oauth2/v2.0/token` : /^\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/oauth2\/v2\.0\/token$/.test(path);
  const ok = url !== undefined && url.protocol === "https:" && url.port === "" && !url.search && !url.hash && (ENTRA_TOKEN_HOSTS as readonly string[]).includes(url.hostname) && tenantPath;
  return ok ? undefined : "tokenUrl must be the tenant's Microsoft Entra token endpoint, https://login.microsoftonline.com/<tenant id>/oauth2/v2.0/token";
}

/** The host a section's token requests go to (for the audit): its tokenUrl's, or Entra's when none is set. */
export function teamsTokenHost(section: Record<string, unknown>): string {
  const raw = typeof section.tokenUrl === "string" && section.tokenUrl.trim() ? section.tokenUrl.trim() : undefined;
  if (!raw) return ENTRA_TOKEN_HOSTS[0];
  return parseHttpUrl(raw)?.host ?? "(not a URL)";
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
 * The Bot Connector hosts Microsoft documents for Teams' global service URLs in the clouds the connector
 * supports (public, GCC): "Send proactive messages" on Microsoft Learn. GCC High and DoD need other token,
 * scope, issuer and signing-key hosts as well, which the connector doesn't switch yet, so their hosts are not
 * listed. An allowedServiceUrls entry saved from the Console must be https on one of these, or a loopback stub
 * with the stub flag.
 */
export const TEAMS_SERVICE_URL_HOSTS = [
  "smba.trafficmanager.net",
  "smba.infra.gcc.teams.microsoft.com",
] as const;

const LOWER_GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** A problem with one field of a `channels.teams` section: its field, the message (field names only), and whether it is a warning only. */
export type TeamsConfigProblem = { field: string; error: string; warning?: true };

/** Sender lists the connector reads as Entra object ids (the framework's allowlists and #49's tool senders). */
const TEAMS_SENDER_LISTS = ["allowedSenders", "ownerSenders", "toolSenders", "pairedSenders"] as const;

function senderListProblem(key: string, value: unknown): TeamsConfigProblem | undefined {
  if (value === undefined) return undefined;
  if (!Array.isArray(value)) return { field: key, error: `channels.teams.${key} must be a list of Entra object IDs` };
  const bad = value.filter((entry) => typeof entry !== "string" || !LOWER_GUID.test(entry)).length;
  // The entries are never quoted back: one is a person's id, and a problem names the field only.
  return bad > 0 ? { field: key, error: `channels.teams.${key}: ${bad} ${bad === 1 ? "entry isn't" : "entries aren't"} an Entra object ID (a GUID in lower case; "*" is not allowed)` } : undefined;
}

/** Whether an allowedServiceUrls entry is one the Console may save: https on a documented Bot Connector host, or a loopback stub (stub flag only). */
export function isDocumentedTeamsServiceUrl(value: string): boolean {
  const url = parseHttpUrl(value);
  if (!url || url.search || url.hash) return false;
  if (isLoopbackHost(url)) return stubAllowed();
  return url.protocol === "https:" && url.port === "" && (TEAMS_SERVICE_URL_HOSTS as readonly string[]).includes(url.hostname);
}

/** Whether a `channels.teams` section is on as the connector reads it: present, and `enabled` not false (no key is on). */
export function teamsSectionOn(section: unknown): boolean {
  if (section === undefined || section === null || typeof section !== "object" || Array.isArray(section)) return false;
  const enabled = (section as { enabled?: unknown }).enabled;
  return enabled !== false;
}

/**
 * Problems with a `channels.teams` section as an admin write would store it (#405), checked the way the
 * connector reads it. Field names only, never a value. The connector checks the same things again when it
 * starts, except `stillWorkingAfterSeconds` (#784), which a bad value makes the default there, with a log line;
 * this lets the admin API refuse them when they are saved instead. Warnings (a service URL with a path) are
 * advice, never a refusal.
 */
export function teamsChannelConfigProblems(section: unknown): TeamsConfigProblem[] {
  if (section === undefined || section === null) return [];
  if (typeof section !== "object" || Array.isArray(section)) return [{ field: "", error: "channels.teams must be an object" }];
  const teams = section as Record<string, unknown>;
  const problems: TeamsConfigProblem[] = [];
  if (teams.enabled !== undefined && typeof teams.enabled !== "boolean") problems.push({ field: "enabled", error: "channels.teams.enabled must be true or false" });
  for (const [plain, env, file, label] of [["appId", "appIdEnv", "appIdFile", "app (client) ID"], ["tenantId", "tenantIdEnv", "tenantIdFile", "directory (tenant) ID"]] as const) {
    const value = teams[plain];
    if (value === undefined) {
      if (teams[env] === undefined && teams[file] === undefined) problems.push({ field: plain, error: `channels.teams.${plain} is missing: the ${label} is needed` });
      continue;
    }
    if (typeof value !== "string" || !GUID.test(value.trim())) problems.push({ field: plain, error: `channels.teams.${plain} must be the ${label}, a GUID` });
    if (teams[env] !== undefined || teams[file] !== undefined) problems.push({ field: plain, error: `channels.teams: set ${plain} or ${env}/${file}, not both` });
  }
  const hasSecret = teams.tokenEnv !== undefined || teams.tokenFile !== undefined;
  const hasCertificate = clientCertificateConfigured(teams);
  if (!hasSecret && !hasCertificate) problems.push({ field: "tokenFile", error: "channels.teams has no client secret: store it with POST /admin/secrets/teams-app.secret and refer to it as tokenFile (or set a certificate on the gateway host: certificateFile and certificateKeyFile)" });
  // #480: a secret or a certificate, never both (which one the connector used would be a guess), and never half a certificate.
  if (hasSecret && hasCertificate) problems.push({ field: "certificateFile", error: "channels.teams: set the client secret (tokenFile/tokenEnv) or the certificate (certificateFile and certificateKeyFile), not both" });
  if (hasCertificate) {
    for (const key of ["certificateFile", "certificateKeyFile"] as const) {
      const value = teams[key];
      if (typeof value !== "string" || !value.trim()) problems.push({ field: "certificateFile", error: `channels.teams.${key} is missing: a certificate needs both certificateFile (the certificate) and certificateKeyFile (its private key)` });
    }
  }
  for (const key of TEAMS_SENDER_LISTS) {
    const problem = senderListProblem(key, teams[key]);
    if (problem) problems.push(problem);
  }
  if (teams.allowedServiceUrls !== undefined) {
    const urls = teams.allowedServiceUrls;
    if (!Array.isArray(urls) || urls.length === 0) {
      problems.push({ field: "allowedServiceUrls", error: "channels.teams.allowedServiceUrls must be a non-empty list of URLs (remove it to use the default)" });
    } else if (urls.some((entry) => typeof entry !== "string" || !isDocumentedTeamsServiceUrl(entry))) {
      problems.push({ field: "allowedServiceUrls", error: `channels.teams.allowedServiceUrls: each entry must be https on a Teams Bot Connector host (${TEAMS_SERVICE_URL_HOSTS.join(", ")}) with no query` });
    } else if (urls.some((entry) => parseHttpUrl(entry as string)?.pathname !== "/")) {
      // Path-prefix matching: a listed path refuses replies from the other regions (/amer/, /emea/...).
      problems.push({ field: "allowedServiceUrls", error: "channels.teams.allowedServiceUrls: list each host's root (https://smba.trafficmanager.net/): an entry with a path refuses replies from Teams' other regions", warning: true });
    }
  }
  if (teams.tokenUrl !== undefined) {
    const tenant = typeof teams.tenantId === "string" && GUID.test(teams.tenantId.trim()) ? teams.tenantId.trim() : undefined;
    const problem = teamsTokenUrlProblem(teams.tokenUrl, tenant);
    if (problem) problems.push({ field: "tokenUrl", error: `channels.teams.${problem}` });
  }
  if (teams.stillWorkingAfterSeconds !== undefined && !stillWorkingSecondsOk(teams.stillWorkingAfterSeconds)) {
    problems.push({ field: "stillWorkingAfterSeconds", error: `channels.teams.stillWorkingAfterSeconds must be a whole number of seconds from ${TEAMS_STILL_WORKING_MIN_SECONDS} to ${TEAMS_STILL_WORKING_MAX_SECONDS} (remove it for the default, ${TEAMS_STILL_WORKING_DEFAULT_SECONDS})` });
  }
  if (teams.openIdMetadataUrl !== undefined && (typeof teams.openIdMetadataUrl !== "string" || !isAllowedOpenIdMetadataUrl(teams.openIdMetadataUrl.trim()))) {
    problems.push({ field: "openIdMetadataUrl", error: "channels.teams.openIdMetadataUrl may only be https://login.botframework.com/… (Microsoft's Bot Framework keys)" });
  }
  return problems;
}

/**
 * #784: when a Teams turn still running posts its one "still working" line, in seconds: the default, and the bounds
 * `channels.teams.stillWorkingAfterSeconds` may set (a whole number).
 */
export const TEAMS_STILL_WORKING_DEFAULT_SECONDS = 30;
export const TEAMS_STILL_WORKING_MIN_SECONDS = 10;
export const TEAMS_STILL_WORKING_MAX_SECONDS = 3600;
function stillWorkingSecondsOk(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= TEAMS_STILL_WORKING_MIN_SECONDS && value <= TEAMS_STILL_WORKING_MAX_SECONDS;
}
/** The "still working" threshold of a Teams section, in milliseconds: the configured one when valid, else the default. */
export function teamsStillWorkingAfterMs(section: unknown): number {
  const value = typeof section === "object" && section !== null ? (section as Record<string, unknown>).stillWorkingAfterSeconds : undefined;
  return (stillWorkingSecondsOk(value) ? value : TEAMS_STILL_WORKING_DEFAULT_SECONDS) * 1000;
}

/** The refusing problems of a section, as messages (warnings left out). */
export function teamsChannelConfigIssues(section: unknown): string[] {
  return teamsChannelConfigProblems(section).filter((problem) => !problem.warning).map((problem) => problem.error);
}

/**
 * Settings of `channels.teams` an admin write may not change (#415 review): which env var or file the client
 * secret and the ids are read from, and whose signing keys are trusted, are set on the gateway host. The one exception is
 * pointing tokenFile at the secret POST /admin/secrets/teams-app.secret stores. Removing one is allowed.
 */
// #480: the certificate and its private key are files on the gateway host, set there only.
export const TEAMS_HOST_ONLY_FIELDS = ["tokenEnv", "tokenFile", "openIdMetadataUrl", "appIdEnv", "appIdFile", "tenantIdEnv", "tenantIdFile", "certificateFile", "certificateKeyFile"] as const;

/** A problem's field and the settings that can supply it (an id or the secret can be set more than one way). */
export const TEAMS_FIELD_GROUPS: Readonly<Record<string, readonly string[]>> = {
  appId: ["appId", "appIdEnv", "appIdFile"],
  tenantId: ["tenantId", "tenantIdEnv", "tenantIdFile"],
  tokenFile: ["tokenFile", "tokenEnv", "certificateFile", "certificateKeyFile"],
  certificateFile: ["certificateFile", "certificateKeyFile", "tokenFile", "tokenEnv"],
  // tokenUrl names the tenant, so a tenant change can make a stored one wrong (#415 review, round 3).
  tokenUrl: ["tokenUrl", "tenantId", "tenantIdEnv", "tenantIdFile"],
};
export const TEAMS_STORED_SECRET_FILE = "secrets/teams-app.secret";

/** The host-only fields an admin write would set to something new: field names only. */
export function teamsHostOnlyChanges(before: unknown, after: unknown): string[] {
  const was = before && typeof before === "object" && !Array.isArray(before) ? (before as Record<string, unknown>) : {};
  const now = after && typeof after === "object" && !Array.isArray(after) ? (after as Record<string, unknown>) : {};
  return TEAMS_HOST_ONLY_FIELDS.filter((field) => {
    const value = now[field];
    if (value === undefined || value === null) return false;
    if (JSON.stringify(value) === JSON.stringify(was[field])) return false;
    return !(field === "tokenFile" && value === TEAMS_STORED_SECRET_FILE);
  });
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
  // A GUID's case carries nothing: compared in lower case, so an app id saved in upper case still matches.
  const appId = options.appId.toLowerCase();
  const audOk = typeof aud === "string" ? aud.toLowerCase() === appId : Array.isArray(aud) && aud.length > 0 && aud.every((value) => typeof value === "string" && value.toLowerCase() === appId);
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
    throw new ConnectorHttpError(response.status, `Teams ${label} request failed: HTTP ${response.status}${code}`);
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
    if (hasRef) throw new ConnectorConfigError(`Teams ${label}: set ${plainKey} or ${envKey}/${fileKey}, not both`);
    if (typeof plain !== "string" || !plain.trim()) throw new ConnectorConfigError(`Teams ${label} (${plainKey}) must be a non-empty string`);
    return plain.trim();
  }
  return resolveRef(ctx, envKey, fileKey, label);
}

function resolveRef(ctx: ConnectorContext, envKey: string, fileKey: string, label: string): string {
  const ref = connectorCredentialRefFromChannelConfig({ tokenEnv: ctx.channelConfig[envKey], tokenFile: ctx.channelConfig[fileKey] });
  const resolved = ref ? resolveConnectorCredential(ref, { connectorId: "teams", fileSetting: fileKey }) : undefined;
  if (!resolved?.present) throw new ConnectorConfigError(`Teams ${label} unresolved (${envKey}/${fileKey})${resolved && !resolved.present && resolved.error ? `: ${resolved.error}` : ""}`);
  return resolved.value;
}

/** The app's credential (#480): a client secret, or a certificate whose key signs a client assertion. */
type TeamsCredential = { kind: "secret"; secret: string } | { kind: "certificate"; certificate: ClientCertificate };

type TeamsSettings = {
  appId: string;
  credential: TeamsCredential;
  tenantId: string;
  tokenUrl: string;
  openIdMetadataUrl: string;
  allowedServiceUrls: string[];
};

/** Everything the connector needs, resolved and validated; throws (fail closed) on anything missing. */
function teamsSettings(ctx: ConnectorContext): TeamsSettings {
  const credential = teamsCredential(ctx);
  // Lower case, as Entra writes GUIDs: the token audience is compared with it.
  const appId = resolveIdentifier(ctx, "appId", "appIdEnv", "appIdFile", "app id").toLowerCase();
  // A GUID even from a ref, so an appIdFile or appIdEnv can't carry anything else out as client_id (#415 review).
  if (!GUID.test(appId)) throw new ConnectorConfigError("Teams app id must be the app (client) GUID");
  const tenantId = resolveIdentifier(ctx, "tenantId", "tenantIdEnv", "tenantIdFile", "tenant id").toLowerCase();
  // An empty or malformed tenant would allow nobody anyway; refuse to start instead.
  if (!GUID.test(tenantId)) throw new ConnectorConfigError("Teams tenant id must be the directory (tenant) GUID");
  let allowedServiceUrls = DEFAULT_ALLOWED_SERVICE_URLS;
  if (ctx.channelConfig.allowedServiceUrls !== undefined) {
    const raw = ctx.channelConfig.allowedServiceUrls;
    if (!Array.isArray(raw) || raw.length === 0) throw new ConnectorConfigError("Teams allowedServiceUrls must be a non-empty list of URLs");
    allowedServiceUrls = raw.map((entry) => {
      if (typeof entry !== "string" || !isSecureOrLoopbackUrl(entry.trim())) throw new ConnectorConfigError("Teams allowedServiceUrls holds an entry that is not an https URL (a loopback stub only with the stub flag)");
      return entry.trim();
    });
  }
  const tokenUrl = stringSetting(ctx, "tokenUrl") ?? `https://login.microsoftonline.com/${tenantId}/oauth2/v2.0/token`;
  const openIdMetadataUrl = stringSetting(ctx, "openIdMetadataUrl") ?? DEFAULT_OPENID_METADATA_URL;
  // The client secret (or the assertion, #480) goes to tokenUrl, so it must be the tenant's Entra token endpoint (#415 review).
  const tokenUrlProblem = teamsTokenUrlProblem(tokenUrl, tenantId);
  if (tokenUrlProblem) throw new ConnectorConfigError(`Teams ${tokenUrlProblem}`);
  // The metadata decides which keys are trusted, so the override is not a way to switch validation
  // off: it may point only at Microsoft's Bot Framework login host, or a loopback stub with the stub flag.
  if (!isAllowedOpenIdMetadataUrl(openIdMetadataUrl)) {
    throw new ConnectorConfigError("Teams openIdMetadataUrl may only be https://login.botframework.com/… (a loopback stub only with the stub flag)");
  }
  return { appId, credential, tenantId, tokenUrl, openIdMetadataUrl, allowedServiceUrls };
}

/**
 * The app's credential (#480): the client secret the framework resolved (tokenEnv/tokenFile), or the certificate the
 * host names (certificateFile, certificateKeyFile), never both. A certificate is loaded and checked here, each time
 * the settings are read (startup, each token request and reply, and Test), so a renewed certificate is used from the
 * next one; its key never leaves this
 * process except as a signature.
 */
function teamsCredential(ctx: ConnectorContext): TeamsCredential {
  const hasSecretRef = ctx.channelConfig.tokenEnv !== undefined || ctx.channelConfig.tokenFile !== undefined;
  if (clientCertificateConfigured(ctx.channelConfig)) {
    if (hasSecretRef) throw new ConnectorConfigError("Teams: set the client secret (tokenFile/tokenEnv) or the certificate (certificateFile and certificateKeyFile), not both");
    const loaded = loadClientCertificate(ctx.channelConfig, { connectorId: "teams" });
    if (!loaded.ok) throw new ConnectorConfigError(`Teams certificate: ${loaded.error}`);
    ctx.registerSecret?.(loaded.certificate.keyPem);
    return { kind: "certificate", certificate: loaded.certificate };
  }
  if (!ctx.credential) throw new ConnectorConfigError("Teams app password is not resolved (configure tokenEnv or tokenFile, or a certificate: certificateFile and certificateKeyFile)");
  return { kind: "secret", secret: ctx.credential };
}

/** How long a client assertion is good for: Microsoft asks for 5 to 10 minutes at most. */
export const TEAMS_ASSERTION_LIFETIME_SECONDS = 300;
export const CLIENT_ASSERTION_TYPE = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";

/**
 * A client assertion for the token request (#480): a JWT signed PS256 with the certificate's key, its `x5t#S256`
 * header the certificate's SHA-256 thumbprint, `aud` the token endpoint it is sent to, `iss` and `sub` the app id,
 * a fresh `jti`, valid from now for TEAMS_ASSERTION_LIFETIME_SECONDS ("certificate credentials" on Microsoft Learn).
 * PSS with a salt the length of the hash (32 bytes), as RFC 7518 §3.5 has it for PS256. `aud` is the token endpoint
 * as the URL parser writes it. Exported for the smoke.
 */
export function teamsClientAssertion(certificate: ClientCertificate, appId: string, tokenUrl: string, nowSeconds = Math.floor(Date.now() / 1000)): string {
  const encode = (value: unknown): string => Buffer.from(JSON.stringify(value)).toString("base64url");
  const header = encode({ alg: "PS256", typ: "JWT", "x5t#S256": certificate.thumbprintS256 });
  const payload = encode({ aud: new URL(tokenUrl).href, iss: appId, sub: appId, jti: randomUUID(), nbf: nowSeconds, iat: nowSeconds, exp: nowSeconds + TEAMS_ASSERTION_LIFETIME_SECONDS });
  const signature = signData("sha256", Buffer.from(`${header}.${payload}`), {
    key: certificate.privateKey,
    padding: cryptoConstants.RSA_PKCS1_PSS_PADDING,
    saltLength: cryptoConstants.RSA_PSS_SALTLEN_DIGEST,
  });
  return `${header}.${payload}.${signature.toString("base64url")}`;
}

const botTokens = new Map<string, { token: string; expiresAt: number }>();
/** One token request at a time per app: concurrent sends wait for it. */
const botTokenRequests = new Map<string, Promise<string>>();

function botTokenKey(settings: TeamsSettings): string {
  // The secret's hash (or the key's and the certificate's, #480) is in the key, so a rotated credential never reuses a
  // token fetched with the old one.
  const credential = settings.credential.kind === "secret"
    ? `secret:${createHash("sha256").update(settings.credential.secret).digest("hex")}`
    : `certificate:${settings.credential.certificate.keyFingerprint}:${settings.credential.certificate.thumbprintS256}`;
  return `${settings.tokenUrl}\n${settings.appId}\n${credential}`;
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

/**
 * The token request's credential fields: the client secret, or (#480) a fresh client assertion, never both. The
 * assertion's aud is `tokenUrl`, the endpoint the request is sent to (the bot's, or a file's tenant's, #837).
 */
function teamsCredentialForm(ctx: ConnectorContext, settings: TeamsSettings, tokenUrl = settings.tokenUrl): Record<string, string> {
  if (settings.credential.kind === "secret") return { client_secret: settings.credential.secret };
  const assertion = teamsClientAssertion(settings.credential.certificate, settings.appId, tokenUrl);
  ctx.registerSecret?.(assertion);
  return { client_assertion_type: CLIENT_ASSERTION_TYPE, client_assertion: assertion };
}

/** A token from Entra; kept in the shared cache under `key`, or not kept at all (the Test route's probe). */
async function requestBotToken(ctx: ConnectorContext, settings: TeamsSettings, key: string | undefined): Promise<string> {
  const payload = await fetchJson(
    settings.tokenUrl,
    {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "client_credentials",
        client_id: settings.appId,
        ...teamsCredentialForm(ctx, settings),
        scope: BOT_FRAMEWORK_SCOPE,
      }).toString(),
    },
    "token",
  );
  const token = typeof payload.access_token === "string" ? payload.access_token : undefined;
  const expiresIn = Number(payload.expires_in);
  if (!token) throw new Error("Teams token response had no access_token");
  ctx.registerSecret?.(token);
  if (key !== undefined) botTokens.set(key, { token, expiresAt: Date.now() + (Number.isFinite(expiresIn) && expiresIn > 0 ? expiresIn : 3600) * 1000 });
  return token;
}

// ---------------------------------------------------------------------------
// File tokens (#837)
// ---------------------------------------------------------------------------

/**
 * The token endpoint a file token for `tenantId` is asked at, or undefined: the configured tokenUrl for the bot's own
 * tenant; for another tenant, the same origin with that tenant's path, which must pass the tokenUrl rule for that
 * tenant (Microsoft's login host, or a loopback stub with the stub flag). A tenant that isn't a GUID gets none.
 * Exported for the smoke.
 */
export function teamsTenantTokenUrl(settings: { tokenUrl: string; tenantId: string }, tenantId: string): string | undefined {
  const tenant = typeof tenantId === "string" ? tenantId.trim().toLowerCase() : "";
  if (!GUID.test(tenant)) return undefined;
  if (tenant === settings.tenantId.toLowerCase()) return settings.tokenUrl;
  const other = `${new URL(settings.tokenUrl).origin}/${tenant}/oauth2/v2.0/token`;
  return teamsTokenUrlProblem(other, tenant) ? undefined : other;
}

const fileTokens = new Map<string, { token: string; expiresAt: number }>();
/** One file-token request at a time per scope, tenant and credential: concurrent downloads wait for it. */
const fileTokenRequests = new Map<string, Promise<string>>();

/**
 * An app-only token for downloading a file sent in a 1:1 chat (#837), or undefined. Only a certificate install asks:
 * Microsoft refuses file downloads with a token from a client secret from March 1, 2027, so a client-secret install
 * gets no token and never asks for one (a pre-authorized `tempauth` address is still read without one). `scope` must
 * be `<download host origin>/.default` and `tenantId` a GUID, the file's tenant (else the conversation's); the request
 * goes to that tenant's token endpoint with an assertion whose aud is that endpoint. Cached per endpoint, app,
 * credential and scope, until shortly before it expires; the token and each assertion are registered for redaction.
 */
async function teamsFileToken(ctx: ConnectorContext, scope: string, tenantId: string): Promise<string | undefined> {
  const settings = teamsSettings(ctx);
  if (settings.credential.kind !== "certificate") return undefined;
  if (!teamsFileTokenScopeOk(scope)) return undefined;
  const tokenUrl = teamsTenantTokenUrl(settings, tenantId);
  if (!tokenUrl) return undefined;
  const key = `${botTokenKey({ ...settings, tokenUrl })}\n${scope}`;
  const cached = fileTokens.get(key);
  if (cached && cached.expiresAt - TOKEN_REFRESH_MARGIN_MS > Date.now()) return cached.token;
  const inFlight = fileTokenRequests.get(key);
  if (inFlight) return inFlight;
  const request = requestFileToken(ctx, settings, tokenUrl, scope, key).finally(() => fileTokenRequests.delete(key));
  fileTokenRequests.set(key, request);
  return request;
}

async function requestFileToken(ctx: ConnectorContext, settings: TeamsSettings, tokenUrl: string, scope: string, key: string): Promise<string> {
  const payload = await fetchJson(
    tokenUrl,
    {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "client_credentials",
        client_id: settings.appId,
        ...teamsCredentialForm(ctx, settings, tokenUrl),
        scope,
      }).toString(),
    },
    "file token",
  );
  const token = typeof payload.access_token === "string" ? payload.access_token : undefined;
  const expiresIn = Number(payload.expires_in);
  if (!token) throw new Error("Teams file token response had no access_token");
  ctx.registerSecret?.(token);
  fileTokens.set(key, { token, expiresAt: Date.now() + (Number.isFinite(expiresIn) && expiresIn > 0 ? expiresIn : 3600) * 1000 });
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

/**
 * The conversation reference a reply or a typing indicator goes to: one this connector has heard from, in its tenant,
 * on an allowlisted serviceUrl. Anything else throws.
 */
function replyReference(chatId: string, settings: TeamsSettings): TeamsConversationReference {
  const conversations = readConversationCache().conversations;
  const reference = !UNSAFE_KEYS.has(chatId) && Object.hasOwn(conversations, chatId) ? conversations[chatId] : undefined;
  if (!reference) throw new Error("Teams has no conversation reference for this chat (replies need an inbound message first; proactive messages are not supported)");
  if (reference.tenantId !== settings.tenantId) throw new Error("Teams conversation reference belongs to another tenant");
  if (!isAllowedTeamsServiceUrl(reference.serviceUrl, settings.allowedServiceUrls)) throw new Error("Teams conversation reference serviceUrl is not allowlisted");
  return reference;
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
    if (!ctx.registerHttpRoute) throw new ConnectorConfigError("Teams needs the Gateway's HTTP server to receive activities; this host has none");
    // #784: a "still working" threshold the config check would refuse (a hand-edited config) runs as the default; say so.
    const stillWorking = (ctx.channelConfig as Record<string, unknown> | undefined)?.stillWorkingAfterSeconds;
    if (stillWorking !== undefined && !stillWorkingSecondsOk(stillWorking)) {
      process.stderr.write(`[mindstone-gateway] connector teams: channels.teams.stillWorkingAfterSeconds isn't a whole number of seconds from ${TEAMS_STILL_WORKING_MIN_SECONDS} to ${TEAMS_STILL_WORKING_MAX_SECONDS}, so the default (${TEAMS_STILL_WORKING_DEFAULT_SECONDS}) is used\n`);
    }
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

      // #786: a press of an approval card's button, verified above exactly as a message is. The host checks the rest
      // (the allowed senders, the card, its holder, the approval) and its answer goes back within this request for
      // Action.Execute; the Action.Submit fallback can't take a card back, so the host replies to it.
      const cardAction = teamsCardActionOf(activity);
      if (cardAction) {
        const cardSeenKey = typeof activity.id === "string" ? `${cardAction.chatId}\n${activity.id}` : undefined;
        if (cardSeenKey && seen.has(cardSeenKey)) return cardAction.form === "execute" ? cardInvokeAnswer({ outcome: "refused", text: TEAMS_CARD_REDELIVERED_TEXT }) : { status: 200 };
        rememberConversation(cardAction.chatId, {
          serviceUrl: activity.serviceUrl,
          tenantId: settings.tenantId,
          botId: typeof activity.recipient?.id === "string" ? activity.recipient.id : undefined,
          conversationType: activity.conversation?.conversationType,
        });
        if (cardSeenKey) {
          seen.add(cardSeenKey);
          if (seen.size > SEEN_ACTIVITY_LIMIT) seen.delete(seen.values().next().value as string);
        }
        const answer = cardActionHandler ? await cardActionHandler(ctx, cardAction).catch((): ConnectorCardAnswer => ({ outcome: "refused", text: TEAMS_CARD_NO_HANDLER_TEXT, keepCard: true })) : { outcome: "refused" as const, text: TEAMS_CARD_NO_HANDLER_TEXT, keepCard: true };
        return cardAction.form === "execute" ? cardInvokeAnswer(answer) : { status: 200 };
      }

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
    const reference = replyReference(message.chatId, settings);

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
    if (!response.ok) throw new ConnectorHttpError(response.status, `Teams send failed: HTTP ${response.status}`);
    // #786: an approval card goes as its own activity, right after the reply, so the outcome's edit replaces the card
    // and never the reply's text. Never while replies wait for approval (a policy changed after the card was made). A
    // card that can't be sent is logged and dropped: the reply has gone, and the approval stays on the Console's page.
    if (message.card && (ctx.channelConfig as Record<string, unknown> | undefined)?.sendPolicy !== "approval_required") {
      try {
        const cardResponse = await fetch(url, {
          method: "POST",
          redirect: "error",
          signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
          headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
          body: JSON.stringify({
            type: "message",
            conversation: { id: message.chatId },
            ...(reference.botId ? { from: { id: reference.botId } } : {}),
            ...(message.inReplyToMessageId ? { replyToId: message.inReplyToMessageId } : {}),
            attachments: [{ contentType: ADAPTIVE_CARD_CONTENT_TYPE, content: teamsApprovalCardJson(message.card) }],
          }),
        });
        let sentId: string | undefined;
        if (cardResponse.ok) {
          try {
            const answer = (await cardResponse.json()) as { id?: unknown };
            if (typeof answer?.id === "string" && answer.id) sentId = answer.id;
          } catch {
            // no id: the outcome can't be shown on the card, only in its answer
          }
        } else {
          await cardResponse.body?.cancel().catch(() => undefined);
          process.stderr.write(`[mindstone-gateway] connector teams: an approval card wasn't sent (HTTP ${cardResponse.status}); the approval stays on the Console's Approvals page\n`);
        }
        if (sentId) noteTeamsCardActivity(connectorDataDir("teams"), message.card.cardId, sentId);
      } catch (error) {
        process.stderr.write(`[mindstone-gateway] connector teams: an approval card wasn't sent or noted (${error instanceof Error ? error.name : "error"}); the approval stays on the Console's Approvals page\n`);
      }
    }
  },

  // #786: the host's handler for card actions.
  answerCardAction(handler): void {
    cardActionHandler = handler;
  },

  // #786: a card's outcome for everyone in its chat: the card's activity edited to the outcome's text. The same checks
  // as a reply; direct, never queued.
  async editCard(ctx, target, answer): Promise<void> {
    const settings = teamsSettings(ctx);
    const reference = replyReference(target.chatId, settings);
    const token = await botToken(ctx, settings);
    const url = `${reference.serviceUrl.replace(/\/+$/, "")}/v3/conversations/${encodeURIComponent(target.chatId)}/activities/${encodeURIComponent(target.activityId)}`;
    const response = await fetch(url, {
      method: "PUT",
      redirect: "error",
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      body: JSON.stringify({
        type: "message",
        id: target.activityId,
        conversation: { id: target.chatId },
        ...(reference.botId ? { from: { id: reference.botId } } : {}),
        attachments: [{ contentType: ADAPTIVE_CARD_CONTENT_TYPE, content: teamsAnswerCardJson(answer) }],
      }),
    });
    await response.body?.cancel().catch(() => undefined);
    if (response.status === 401 || response.status === 403) botTokens.delete(botTokenKey(settings));
    if (!response.ok) throw new ConnectorHttpError(response.status, `Teams card edit failed: HTTP ${response.status}`);
  },

  // #784: a typing indicator while a turn runs. The same checks as a reply; sent directly by the caller, never queued.
  async sendTyping(ctx, target): Promise<void> {
    const settings = teamsSettings(ctx);
    const reference = replyReference(target.chatId, settings);
    const token = await botToken(ctx, settings);
    const url = `${reference.serviceUrl.replace(/\/+$/, "")}/v3/conversations/${encodeURIComponent(target.chatId)}/activities`;
    const response = await fetch(url, {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(TYPING_TIMEOUT_MS),
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      body: JSON.stringify({ type: "typing", conversation: { id: target.chatId }, ...(reference.botId ? { from: { id: reference.botId } } : {}) }),
    });
    await response.body?.cancel().catch(() => undefined);
    if (response.status === 401 || response.status === 403) botTokens.delete(botTokenKey(settings));
    if (!response.ok) throw new ConnectorHttpError(response.status, `Teams typing failed: HTTP ${response.status}`);
  },

  // #785: inline images are read with the Bot Framework token, sent only to the activity's serviceUrl (teams-files.ts).
  async inboundImageToken(ctx): Promise<string> {
    return botToken(ctx, teamsSettings(ctx));
  },

  // #837: a file in a 1:1 chat is downloaded with a file token from the certificate, sent only to the file's own host
  // (teams-files.ts). A client-secret install has none.
  async inboundFileToken(ctx, scope, tenantId): Promise<string | undefined> {
    return teamsFileToken(ctx, scope, tenantId);
  },

  async probe(ctx) {
    try {
      const settings = teamsSettings(ctx);
      // Test asks Entra every time (#415 review): a cached token would pass a secret revoked since it was
      // fetched. The cached one is dropped, and the probe's own token is never kept for the connector.
      botTokens.delete(botTokenKey(settings));
      await requestBotToken(ctx, settings, undefined);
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
