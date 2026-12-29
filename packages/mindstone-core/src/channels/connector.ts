import type { MindStoneConfig } from "../config/types.js";
import type { MindStonePrompter } from "../wizard/prompter.js";
import type { TranscriptSource } from "../transcript/index.js";
import type { ChannelCapabilities, ChannelId, ChannelMeta } from "./types.js";

/**
 * Shared channel connector contract (issue #16). Every production connector
 * (Telegram, Slack, Discord, email, …) implements this shape; the loopback
 * reference connector is the first end-to-end implementation and the template.
 *
 * Framework guarantees the contract leans on:
 * - credentials are REFS (env var or isolated secret file), never raw values
 *   in config, and are masked in every status surface (credentials.ts);
 * - access control fails closed (access.ts);
 * - inbound/outbound normalize through canonical session keys and transcript
 *   source metadata (session.ts);
 * - outbound rides a persistent delivery queue with retry + dead-letter
 *   (queue.ts);
 * - listener failures are isolated into runtime status — they never crash the
 *   Gateway (runtime-status.ts + the Gateway connector runtime).
 */

/**
 * A file sent with an inbound message (#785: a Teams `file.download.info` attachment in a 1:1 chat). `downloadUrl` is
 * a credential (a pre-authorized address carries its grant in the URL): it is never written to a log, an audit line,
 * an error, the transcript or the message's `metadata`, and is read only by the connector's fetch.
 */
export type ConnectorInboundFile = {
  name: string;
  downloadUrl: string;
  /** The tenant a file token is asked for in; the conversation's when absent. */
  tenantId?: string;
  /** The file's extension, as the platform reports it (`txt`, `pdf`). */
  fileType?: string;
};

/**
 * An image pasted into an inbound message (#785: a Teams inline image, an `image/*` attachment on the Bot API).
 * `contentUrl` is read only by the connector's fetch, with the connector's own token, and only when it is under
 * `serviceUrl`, the inbound activity's (already checked against the connector's allowlist and its token's claim).
 * Neither is written to a log, an audit line, the transcript or the message's `metadata`.
 */
export type ConnectorInboundImage = {
  contentUrl: string;
  serviceUrl: string;
};

export type ConnectorInboundMessage = {
  /** Connector-native message id (for dedup/acks). */
  messageId?: string;
  text: string;
  /** Files sent with the message (#785). Never stored or logged; see ConnectorInboundFile. */
  files?: ConnectorInboundFile[];
  /** Images pasted into the message (#785). Never stored or logged; see ConnectorInboundImage. */
  images?: ConnectorInboundImage[];
  senderId?: string;
  senderLabel?: string;
  chatId?: string;
  chatType?: "direct" | "group" | "channel" | "thread";
  threadId?: string;
  /** Whether the agent was explicitly mentioned/addressed (connector-native semantics). */
  mentioned?: boolean;
  /**
   * False when the connector could not authenticate the sender (e.g. email
   * without an aligned DKIM/DMARC pass). An unverified sender is never treated
   * as the owner (#61). Absent means the platform itself vouches for senderId.
   */
  senderVerified?: boolean;
  timestamp?: string;
  metadata?: Record<string, unknown>;
  /**
   * Earlier messages the connector fetched around this one, for context only
   * (Synapse contextMessages). Quoted history, never the sender's own words:
   * the Gateway records it apart from the user turn and frames it in the
   * prompt (formatConnectorContextBlock).
   */
  context?: ConnectorInboundContext;
};

/**
 * One quoted earlier message. `senderId` is the sender as the connector
 * verified it (the same form as an inbound senderId). `fromSelf` marks the
 * agent's own posts, and `trustedSelf` the ones the connector knows a turn
 * WITH tools wrote (an owner or tool-sender turn): on a turn with tools only
 * trusted senders' messages are quoted (trustConnectorContextForToolTurn).
 * An own post is trusted only with trustedSelf, never by its sender id: a
 * plain turn can be asked to echo anything. A message without a senderId is
 * never trusted. `omitted` replaces the message with one fixed line saying
 * something was there.
 */
export type ConnectorContextMessage = {
  sender: string;
  timestamp?: string;
  text: string;
  senderId?: string;
  fromSelf?: boolean;
  trustedSelf?: boolean;
  omitted?: boolean;
  /** In a channel's history, the thread a reply belongs to (its id), so the agent can tell threads apart. */
  thread?: string;
};

export type ConnectorInboundContext = {
  /** Where the history comes from, e.g. "#general" or "#general (thread)". */
  label: string;
  /** "ok": fetched (possibly empty). "unavailable": the fetch failed. */
  status: "ok" | "unavailable";
  /** Oldest first. */
  messages: ConnectorContextMessage[];
  /** Per quoted message, in characters. */
  maxCharsPerMessage?: number;
  /** True when the history is incomplete: the connector paged back as far as it may without reaching the thread's start. */
  partial?: boolean;
};

export type ConnectorOutboundMessage = {
  text: string;
  chatId?: string;
  threadId?: string;
  /** Correlates a reply to the inbound message that caused it. */
  inReplyToMessageId?: string;
  metadata?: Record<string, unknown>;
  /**
   * #786: an approval card sent with the reply (Teams: an Adaptive Card). Only a connector with `answerCardAction`
   * gets one; any other sends the text alone.
   */
  card?: ConnectorOutboundCard;
};

/**
 * An approval card (#786): its id (a capability: the card's buttons carry it, and nothing else may), a title and the
 * facts shown. Never a secret, and nothing the Console's Approvals list doesn't show.
 */
export type ConnectorOutboundCard = {
  cardId: string;
  title: string;
  facts: Array<{ title: string; value: string }>;
};

/**
 * A press of a button on an approval card (#786), verified by the connector exactly as an inbound message is. `form`:
 * "execute" is answered within the request (a card back); "submit" (the fallback of older clients) can't be, and is
 * answered with a reply. `cardId` is a capability: never logged, audited, stored in a transcript or put in an error.
 */
export type ConnectorCardAction = {
  cardId: string;
  choice: "approve" | "reject";
  form: "execute" | "submit";
  senderId?: string;
  senderLabel?: string;
  chatId: string;
  chatType?: ConnectorInboundMessage["chatType"];
  messageId?: string;
  metadata?: Record<string, unknown>;
};

/** What a card action is answered with (#786): the outcome, as fixed text. */
export type ConnectorCardAnswer = {
  outcome: "approved" | "rejected" | "refused" | "expired" | "decided" | "pending";
  text: string;
  /**
   * The card stays as it was, buttons and all (Teams: the answer is a message, not a card in its place): for an answer
   * the person can act on and press again (a permission to turn on, a failure to retry, a decision still running).
   */
  keepCard?: boolean;
};

export type ConnectorContext = {
  config: MindStoneConfig | undefined;
  /** The connector's own section of config.channels[id] (never contains raw secrets). */
  channelConfig: Record<string, unknown>;
  /** Resolved credential value for this run, if the connector declares one. Never persisted. */
  credential?: string;
  /**
   * A connector that resolves a further secret for itself (an app-level
   * token, an OAuth client secret) tells the host, so the host keeps it out of
   * the error text it stores and logs for this connector (#95).
   */
  registerSecret?: (value: string) => void;
  /**
   * For a connector whose platform delivers inbound traffic as HTTPS POSTs
   * (Teams, #32): add one route to the Gateway's HTTP server. The route sits
   * OUTSIDE the Gateway's own auth (the connector authenticates every request
   * itself, e.g. by verifying a signed token) and exists only while the
   * connector runs: call it at the end of startInbound, once config is
   * validated, and call the returned function from handle.stop(). Throws when
   * the path is taken. Absent on hosts without an HTTP server.
   */
  registerHttpRoute?: (route: ConnectorHttpRoute) => () => void;
  /**
   * Count a request the connector refused before it became an inbound
   * message (a bad signature, wrong audience or tenant): shown as
   * rejectedCount (and the latest reason as lastRejectReason, never as
   * lastError) in the connector's runtime status, so a misconfiguration shows
   * up as a rising count instead of silence. `reason` is a short fixed label,
   * never request content.
   */
  recordRejected?: (reason: string) => void;
};

export type ConnectorHttpRequest = {
  method: string;
  /** Lower-cased header names, as Node gives them. */
  headers: Record<string, string | string[] | undefined>;
  body: Buffer;
};

export type ConnectorHttpResponse = {
  status: number;
  /** JSON body; omitted means an empty body. */
  body?: unknown;
};

export type ConnectorHttpRoute = {
  method: "POST";
  /** Exact path under /api/, e.g. "/api/messages" (the host refuses any other). */
  path: string;
  /** Larger bodies are refused with 413 before the handler runs. */
  maxBodyBytes: number;
  /**
   * Checked on the headers BEFORE the body is read: a response here refuses
   * the request without buffering its body (e.g. no bearer token).
   */
  precheck?(headers: ConnectorHttpRequest["headers"]): ConnectorHttpResponse | undefined;
  handle(request: ConnectorHttpRequest): Promise<ConnectorHttpResponse>;
};

export type ConnectorInboundHandle = {
  stop(): Promise<void> | void;
};

export type ConnectorSetupAdapter = {
  /** Interactive setup: collects token REFS, allowlists, and policy — never raw secrets into config. */
  configure(ctx: { config: MindStoneConfig; prompter: MindStonePrompter }): Promise<{ config: MindStoneConfig; accountId?: string }>;
  disable?(config: MindStoneConfig): MindStoneConfig;
};

export type MindStoneConnector = {
  id: ChannelId;
  meta: ChannelMeta;
  capabilities: ChannelCapabilities;
  /**
   * Send-policy default (issue #21). Connectors whose outbound has real-world
   * consequences (email) declare "approval_required": routed replies become
   * durable ProposedActions needing an explicit human decision instead of
   * enqueueing directly. Absent = "auto" (the chat-connector norm). Config may
   * override per channel via channels.<id>.sendPolicy — an explicit policy act
   * that status/doctor surfaces loudly.
   */
  defaultSendPolicy?: "auto" | "approval_required";
  /**
   * Answer every triggered message, even when the turn ends with no final
   * text (empty, or a failed run): the Gateway then posts one fixed reply,
   * CONNECTOR_NO_ANSWER_REPLY, never intermediate text or the error. For
   * chats where a silent mention looks like a dropped message (Synapse).
   * A reply that was only a proposal block stays silent, as before.
   */
  answerEveryTrigger?: boolean;
  /**
   * With answerEveryTrigger: how long the Gateway waits for a triggered turn
   * before it aborts the run and posts the no-answer reply (Synapse: its
   * turnTimeoutMs). Undefined means no deadline.
   */
  answerDeadlineMs?(channelConfig: Record<string, unknown>): number | undefined;
  /** Setup wizard adapter. */
  setup?: ConnectorSetupAdapter;
  /**
   * Start the inbound listener. MUST resolve/reject promptly; long-running
   * work happens behind the handle. Errors reject — the Gateway runtime
   * isolates them into runtime status instead of crashing.
   */
  startInbound(ctx: ConnectorContext, onMessage: (message: ConnectorInboundMessage) => Promise<void>): Promise<ConnectorInboundHandle>;
  /** Deliver one outbound message (called by the delivery queue worker; throw to retry). */
  sendOutbound(ctx: ConnectorContext, message: ConnectorOutboundMessage): Promise<void>;
  /**
   * Optional (#784): a typing indicator in a chat the connector has heard from. Sent directly, never through the
   * delivery queue and never retried: a late retry would show typing after the reply.
   */
  sendTyping?(ctx: ConnectorContext, target: { chatId: string }): Promise<void>;
  /**
   * Optional (#786): a connector that posts approval cards gives the host its card actions here, once, before inbound
   * starts. The connector verifies each as a message and answers with what the handler returns.
   */
  answerCardAction?(handler: (ctx: ConnectorContext, action: ConnectorCardAction) => Promise<ConnectorCardAnswer>): void;
  /** Optional (#786): show a card's outcome to everyone in its chat (Teams: edit the card's activity). Direct, never queued. */
  editCard?(ctx: ConnectorContext, target: { chatId: string; activityId: string }, answer: ConnectorCardAnswer): Promise<void>;
  /**
   * Optional (#785): the token an inbound image is read with (Teams: the Bot Framework token). The caller sends it only
   * to an image's contentUrl under its activity's serviceUrl, and never across a redirect to another host.
   */
  inboundImageToken?(ctx: ConnectorContext): Promise<string>;
  /**
   * Optional (#837): the token an inbound file is downloaded with (Teams: an app-only token from the app's certificate
   * for `scope`, `https://<download host>/.default`, in `tenantId`), or undefined when the connector has none to give
   * (Teams: a client-secret install, which never asks). The caller sends it only to the file's downloadUrl host, and
   * never across a redirect to another host.
   */
  inboundFileToken?(ctx: ConnectorContext, scope: string, tenantId: string): Promise<string | undefined>;
  /** Optional connector-specific health probe for doctor/status. */
  probe?(ctx: ConnectorContext): Promise<{ ok: boolean; detail?: string }>;
};

/** The one fixed reply for a triggered turn that ended without an answer (answerEveryTrigger). */
export const CONNECTOR_NO_ANSWER_REPLY = "I couldn't produce a reply to this. The turn ended without an answer.";

/**
 * Canonical transcript source metadata for connector traffic. Thread identity
 * is not a TranscriptSource field — it lives in the session key
 * (connectorSessionKey) and per-entry metadata.
 */
export function connectorTranscriptSource(params: {
  connectorId: ChannelId;
  message: ConnectorInboundMessage;
  accountId?: string;
}): TranscriptSource {
  return {
    substrate: `connector:${params.connectorId}`,
    channel: params.message.chatId ?? params.connectorId,
    // No default: a missing chat type is unknown, not direct (#61).
    chatType: params.message.chatType,
    senderId: params.message.senderId,
    senderName: params.message.senderLabel,
    ...(params.accountId ? { accountId: params.accountId } : {}),
  };
}

// ---------------------------------------------------------------------------
// Registry — connectors register once; the Gateway runtime and catalog read it.
// ---------------------------------------------------------------------------

const REGISTRY = new Map<ChannelId, MindStoneConnector>();

export function registerConnector(connector: MindStoneConnector): void {
  REGISTRY.set(connector.id, connector);
}

export function getConnector(id: ChannelId): MindStoneConnector | undefined {
  return REGISTRY.get(id);
}

export function listConnectors(): MindStoneConnector[] {
  return [...REGISTRY.values()].sort((a, b) => a.id.localeCompare(b.id));
}

/** Connector ids that are configured (config.channels[id] present and not disabled). */
export function configuredConnectorIds(config: MindStoneConfig | undefined): ChannelId[] {
  const channels = (config?.channels ?? {}) as Record<string, unknown>;
  return Object.keys(channels)
    .filter((id) => {
      const section = channels[id];
      if (!section || typeof section !== "object") return false;
      return (section as Record<string, unknown>).enabled !== false;
    })
    .sort();
}
