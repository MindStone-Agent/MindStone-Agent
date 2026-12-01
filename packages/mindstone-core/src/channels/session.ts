import type { MindStoneConfig } from "../config/types.js";
import { resolveConfiguredSessionKey, resolveSessionKey } from "../routing/session.js";
import type { ConnectorInboundContext, ConnectorInboundMessage } from "./connector.js";

/** Lower-cased, trimmed chat type, or undefined when absent (#61). One normalizer for every check. */
export function normalizeConnectorChatType(chatType: unknown): string | undefined {
  const value = typeof chatType === "string" ? chatType.trim().toLowerCase() : "";
  return value || undefined;
}

/**
 * The owner's sender ids on one connector: `channels.<id>.ownerSenders`
 * (#61). Exact ids, compared trimmed and case-insensitively. "*" and domain
 * rules never make anyone the owner; an empty or missing list means nobody is.
 */
export function connectorOwnerSenders(config: MindStoneConfig | undefined, connectorId: string): string[] {
  const section = (config?.channels as Record<string, unknown> | undefined)?.[connectorId];
  const list = section && typeof section === "object" ? (section as Record<string, unknown>).ownerSenders : undefined;
  if (!Array.isArray(list)) return [];
  return list
    .filter((value): value is string => typeof value === "string")
    .map(ownerIdKey)
    .filter((value): value is string => value !== undefined && value !== "*");
}

/**
 * The comparison key for an owner id: trimmed, ASCII letters lower-cased.
 * Non-ASCII ids never match (#61): Unicode case folding maps lookalikes such
 * as U+212A KELVIN SIGN onto ASCII letters.
 */
function ownerIdKey(value: string): string | undefined {
  const trimmed = value.trim();
  if (!trimmed || /[^\x21-\x7e]/.test(trimmed)) return undefined;
  return trimmed.replace(/[A-Z]/g, (char) => char.toLowerCase());
}

/**
 * True only for a direct message from one of the owner's own sender ids, sent
 * by a sender the connector could vouch for (#61). Being allowed to talk to
 * the agent (allowedSenders, pairing, domains) is not being the owner. Group,
 * channel and thread turns, a missing or unrecognised chat type, an
 * unverified sender and any sender not in ownerSenders are not the owner.
 */
export function isOwnerDirectMessage(message: ConnectorInboundMessage, ownerSenders: readonly string[]): boolean {
  const sender = typeof message.senderId === "string" ? ownerIdKey(message.senderId) : undefined;
  return (
    normalizeConnectorChatType(message.chatType) === "direct" &&
    message.senderVerified !== false &&
    sender !== undefined &&
    ownerSenders.includes(sender)
  );
}

/** isOwnerDirectMessage with the connector's configured owner list. */
export function isConnectorOwnerMessage(params: {
  config: MindStoneConfig | undefined;
  connectorId: string;
  message: ConnectorInboundMessage;
}): boolean {
  return isOwnerDirectMessage(params.message, connectorOwnerSenders(params.config, params.connectorId));
}

/**
 * The comparison key for a channel name: trimmed, a leading "channel:" and
 * "#" dropped, ASCII letters lower-cased. Non-ASCII names never match, for the
 * same reason as owner ids: Unicode case folding maps lookalikes onto ASCII.
 * Connectors that name their channels (Synapse) normalize with this too, so a
 * configured name and an inbound chat id meet on the same key.
 */
export function connectorChannelKey(value: string): string | undefined {
  let trimmed = value.trim();
  if (/^channel:/i.test(trimmed)) trimmed = trimmed.slice("channel:".length).trim();
  if (trimmed.startsWith("#")) trimmed = trimmed.slice(1);
  if (!trimmed || /[^\x21-\x7e]/.test(trimmed)) return undefined;
  return trimmed.replace(/[A-Z]/g, (char) => char.toLowerCase());
}

/**
 * The channels where the owner's turns count as owner turns:
 * `channels.<id>.ownerChannels`. Empty or missing means none. "*" never
 * counts: every channel listed is one whose members all see owner context.
 */
export function connectorOwnerChannels(config: MindStoneConfig | undefined, connectorId: string): string[] {
  const section = (config?.channels as Record<string, unknown> | undefined)?.[connectorId];
  const list = section && typeof section === "object" ? (section as Record<string, unknown>).ownerChannels : undefined;
  if (!Array.isArray(list)) return [];
  const keys = list
    .filter((value): value is string => typeof value === "string")
    .map(connectorChannelKey)
    .filter((value): value is string => value !== undefined && value !== "*");
  return [...new Set(keys)];
}

/**
 * True only for a channel or thread turn in one of ownerChannels, from one of
 * the owner's own sender ids, by a sender the connector could vouch for. Any
 * other channel stays non-owner, even for an owner sender: it may have
 * members who must never see owner context.
 */
export function isOwnerChannelMessage(
  message: ConnectorInboundMessage,
  ownerSenders: readonly string[],
  ownerChannels: readonly string[],
): boolean {
  const chatType = normalizeConnectorChatType(message.chatType);
  if (chatType !== "channel" && chatType !== "thread") return false;
  const sender = typeof message.senderId === "string" ? ownerIdKey(message.senderId) : undefined;
  const channel = typeof message.chatId === "string" ? connectorChannelKey(message.chatId) : undefined;
  return (
    message.senderVerified !== false &&
    sender !== undefined &&
    ownerSenders.includes(sender) &&
    channel !== undefined &&
    ownerChannels.includes(channel)
  );
}

/**
 * Whether a connector turn is the owner's, for audience and the transcript's
 * ownerTurn: the owner's direct message (#61), or the owner's turn in one of
 * the connector's ownerChannels. Session keys still collapse into the
 * canonical session on isConnectorOwnerMessage alone, so a channel owner turn
 * keeps a per-surface or per-thread session, marked "-owner" by
 * connectorSessionKey so non-owner turns in that thread never share it.
 */
export function isConnectorOwnerTurn(params: {
  config: MindStoneConfig | undefined;
  connectorId: string;
  message: ConnectorInboundMessage;
}): boolean {
  const ownerSenders = connectorOwnerSenders(params.config, params.connectorId);
  return (
    isOwnerDirectMessage(params.message, ownerSenders) ||
    isOwnerChannelMessage(params.message, ownerSenders, connectorOwnerChannels(params.config, params.connectorId))
  );
}

/**
 * The senders who keep the normal tool set on one connector:
 * `channels.<id>.toolSenders`. Same keys as ownerSenders (exact ids, ASCII
 * only, "*" never counts); empty or missing means nobody beyond the owner.
 */
export function connectorToolSenders(config: MindStoneConfig | undefined, connectorId: string): string[] {
  const section = (config?.channels as Record<string, unknown> | undefined)?.[connectorId];
  const list = section && typeof section === "object" ? (section as Record<string, unknown>).toolSenders : undefined;
  if (!Array.isArray(list)) return [];
  return list
    .filter((value): value is string => typeof value === "string")
    .map(ownerIdKey)
    .filter((value): value is string => value !== undefined && value !== "*");
}

/**
 * The channels where toolSenders keep their tools: `channels.<id>.toolChannels`,
 * normalized like ownerChannels ("*" never counts). Empty or missing means
 * every channel the connector serves (the behaviour before the setting).
 */
export function connectorToolChannels(config: MindStoneConfig | undefined, connectorId: string): string[] {
  const section = (config?.channels as Record<string, unknown> | undefined)?.[connectorId];
  const list = section && typeof section === "object" ? (section as Record<string, unknown>).toolChannels : undefined;
  if (!Array.isArray(list)) return [];
  const keys = list
    .filter((value): value is string => typeof value === "string")
    .map(connectorChannelKey)
    .filter((value): value is string => value !== undefined && value !== "*");
  return [...new Set(keys)];
}

/**
 * Whether a connector turn keeps the normal tool set (built-in tools and
 * skills) without being an owner turn: a verified sender in toolSenders, in a
 * channel listed in toolChannels (any chat the connector serves when that
 * list is empty). It never changes the audience: no USER.md, memory index,
 * owner recall or owner-only rules are injected. The tools themselves run as
 * the gateway user, so they can read anything that user can, USER.md, memory,
 * transcripts and tokens included: list only trusted people, and use
 * toolChannels to keep tools out of channels with outside members.
 */
export function isConnectorToolSender(params: {
  config: MindStoneConfig | undefined;
  connectorId: string;
  message: ConnectorInboundMessage;
}): boolean {
  const sender = typeof params.message.senderId === "string" ? ownerIdKey(params.message.senderId) : undefined;
  if (params.message.senderVerified === false || sender === undefined) return false;
  if (!connectorToolSenders(params.config, params.connectorId).includes(sender)) return false;
  const toolChannels = connectorToolChannels(params.config, params.connectorId);
  if (toolChannels.length === 0) return true;
  const channel = typeof params.message.chatId === "string" ? connectorChannelKey(params.message.chatId) : undefined;
  return channel !== undefined && toolChannels.includes(channel);
}

/** The fixed line that stands in for an earlier message a tool turn doesn't quote. */
export const CONNECTOR_CONTEXT_UNTRUSTED_LINE = "(message from a sender outside the trusted list omitted)";

/**
 * The earlier messages a turn WITH tools may see (an owner turn, or a tool
 * sender's): only messages from a sender in toolSenders, the agent's own
 * posts that a turn with tools wrote (trustedSelf; any other own post may be
 * an echo a plain turn was asked for, so it is omitted like an outsider's),
 * and the owner's posts when the turn is in one of ownerChannels.
 * Every other message is marked omitted, so the block says something was
 * there without quoting it: anyone in the channel can post, and a planted
 * instruction must not reach a turn whose tools can read the host. A message
 * whose sender the connector didn't identify (no senderId) is never trusted.
 * A turn without tools keeps the full history; it has nothing to misuse.
 */
export function trustConnectorContextForToolTurn(params: {
  config: MindStoneConfig | undefined;
  connectorId: string;
  message: ConnectorInboundMessage;
  context: ConnectorInboundContext;
}): ConnectorInboundContext {
  const trusted = new Set(connectorToolSenders(params.config, params.connectorId));
  const channel = typeof params.message.chatId === "string" ? connectorChannelKey(params.message.chatId) : undefined;
  if (channel !== undefined && connectorOwnerChannels(params.config, params.connectorId).includes(channel)) {
    for (const owner of connectorOwnerSenders(params.config, params.connectorId)) trusted.add(owner);
  }
  return {
    ...params.context,
    messages: params.context.messages.map((entry) => {
      if (entry.fromSelf === true) return entry.trustedSelf === true ? entry : { sender: "", text: "", omitted: true };
      const id = typeof entry.senderId === "string" ? ownerIdKey(entry.senderId) : undefined;
      if (id !== undefined && trusted.has(id)) return entry;
      return { sender: "", text: "", omitted: true };
    }),
  };
}

/**
 * Thread/session mapping (issue #16): connector-native identity feeds the
 * standard session-key discipline — session.mode "single" collapses to the
 * canonical continuity session; "per_surface" keys by connector/chatType and
 * prefers threadId over senderId, so threads keep their own lineage.
 *
 * Only the owner's direct messages may collapse into the canonical session
 * (#61). Every other turn gets its own per-surface key in either mode, keyed
 * by connector as well as chat so two connectors can't share one, and never
 * reads the owner's DM history. An owner turn in an ownerChannels channel
 * (isConnectorOwnerTurn) is not a DM, so it keeps a per-surface key too, one
 * marked "-owner" so it never shares a session with non-owner turns there.
 */
export function connectorSessionKey(params: {
  config: MindStoneConfig | undefined;
  connectorId: string;
  agentId?: string;
  message: ConnectorInboundMessage;
}): string {
  const agentId = params.agentId ?? params.config?.routing?.defaultAgentId ?? "default";
  const chatType = normalizeConnectorChatType(params.message.chatType);
  const input = {
    agentId,
    substrate: `connector:${params.connectorId}`,
    channel: params.message.chatId ?? params.connectorId,
    chatType: chatType ?? "unknown",
    senderId: params.message.senderId,
    threadId: params.message.threadId,
  };
  if (isConnectorOwnerMessage(params)) return resolveConfiguredSessionKey(params.config, input);
  // A turn's tool results (file reads, memory reads) are saved in its Pi
  // session, and the next turn in that session resumes them. So an owner
  // turn in an ownerChannels channel ("<chatType>-owner") and a tool sender's
  // turn ("<chatType>-tools") each keep a session of their own, apart from
  // the plain turns in the same thread or channel; a plain turn never resumes
  // what a tool turn read. An owner channel turn is still never the owner's
  // DM (canonical) session.
  const lane = chatType === "direct"
    ? undefined
    : isConnectorOwnerTurn(params)
      ? "owner"
      : isConnectorToolSender(params)
        ? "tools"
        : undefined;
  return resolveSessionKey({
    ...input,
    channel: `${params.connectorId}:${input.channel}`,
    chatType: chatType === "direct" ? "nonowner-direct" : lane ? `${input.chatType}-${lane}` : input.chatType,
  });
}

/**
 * Mention/trigger behavior (issue #16): DMs always reply; group/channel/thread
 * traffic replies only when mentioned or when the message carries the
 * configured trigger prefix — unless the policy explicitly opts into replying
 * to everything (respondWithoutMention).
 */
export type ConnectorTriggerPolicy = {
  /** Reply to group/channel messages even without a mention/prefix. Default false. */
  respondWithoutMention?: boolean;
  /** Message prefix that always triggers a reply, e.g. "!ms". */
  triggerPrefix?: string;
};

export function connectorTriggerPolicyFromChannelConfig(channelConfig: Record<string, unknown> | undefined): ConnectorTriggerPolicy {
  const record = (channelConfig ?? {}) as Record<string, unknown>;
  return {
    respondWithoutMention: record.respondWithoutMention === true,
    triggerPrefix: typeof record.triggerPrefix === "string" && record.triggerPrefix.trim() ? record.triggerPrefix.trim() : undefined,
  };
}

export type ConnectorTriggerDecision = {
  respond: boolean;
  reason: string;
  /** Message text with a matched trigger prefix stripped. */
  text: string;
};

export function shouldTriggerConnectorReply(policy: ConnectorTriggerPolicy, message: ConnectorInboundMessage): ConnectorTriggerDecision {
  const text = message.text ?? "";
  // A missing chat type is unknown, not direct: it needs a mention too (#61).
  const chatType = normalizeConnectorChatType(message.chatType) ?? "unknown";
  if (policy.triggerPrefix && text.trimStart().startsWith(policy.triggerPrefix)) {
    return { respond: true, reason: `trigger prefix ${policy.triggerPrefix}`, text: text.trimStart().slice(policy.triggerPrefix.length).trimStart() };
  }
  if (chatType === "direct") {
    return { respond: true, reason: "direct message", text };
  }
  if (message.mentioned) {
    return { respond: true, reason: "mentioned", text };
  }
  if (policy.respondWithoutMention) {
    return { respond: true, reason: "respondWithoutMention enabled", text };
  }
  return { respond: false, reason: `${chatType} message without mention or trigger prefix`, text };
}
