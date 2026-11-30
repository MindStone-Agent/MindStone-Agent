import type { MindStoneConfig } from "../config/types.js";
import { resolveConfiguredSessionKey, resolveSessionKey } from "../routing/session.js";
import type { ConnectorInboundMessage } from "./connector.js";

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
 * the connector's ownerChannels. Audience only: session keys still collapse
 * on isConnectorOwnerMessage alone, so a channel owner turn keeps its own
 * per-surface or per-thread session.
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
 * Whether a connector turn keeps the normal tool set (built-in tools and
 * skills) without being an owner turn: a verified sender in toolSenders, in
 * any chat the connector serves. It never changes the audience: the turn
 * still gets no USER.md, memory index, owner recall or owner-only rules.
 */
export function isConnectorToolSender(params: {
  config: MindStoneConfig | undefined;
  connectorId: string;
  message: ConnectorInboundMessage;
}): boolean {
  const sender = typeof params.message.senderId === "string" ? ownerIdKey(params.message.senderId) : undefined;
  return (
    params.message.senderVerified !== false &&
    sender !== undefined &&
    connectorToolSenders(params.config, params.connectorId).includes(sender)
  );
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
 * (isConnectorOwnerTurn) is not a DM, so it keeps its per-surface key too.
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
  return resolveSessionKey({
    ...input,
    channel: `${params.connectorId}:${input.channel}`,
    chatType: chatType === "direct" ? "nonowner-direct" : input.chatType,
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
