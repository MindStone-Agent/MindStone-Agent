import type { MindStoneConfig } from "../config/types.js";
import type { ChannelCapabilities, ChannelId } from "./types.js";

export type MindStoneChannelKind = "surface" | "gateway_api" | "external_channel" | "external_client";
export type MindStoneChannelImplementationStatus = "available" | "diagnostic" | "planned" | "not_validated" | "not_implemented";

export type MindStoneChannelCatalogEntry = {
  id: ChannelId;
  label: string;
  kind: MindStoneChannelKind;
  status: MindStoneChannelImplementationStatus;
  configured: boolean;
  enabled?: boolean;
  capabilities?: ChannelCapabilities;
  summary: string;
  setup: string;
  notes: string[];
};

export type MindStoneChannelCatalog = {
  configuredChannelKeys: string[];
  entries: MindStoneChannelCatalogEntry[];
};

function configuredChannels(config: MindStoneConfig | undefined): string[] {
  return Object.keys(config?.channels ?? {}).sort();
}

function channelConfigured(config: MindStoneConfig | undefined, id: string): boolean {
  return Object.prototype.hasOwnProperty.call(config?.channels ?? {}, id);
}

export function getMindStoneChannelCatalog(config?: MindStoneConfig): MindStoneChannelCatalog {
  const keys = configuredChannels(config);
  const gateway = config?.gateway;
  const chatCompletionsEnabled = gateway?.http?.chatCompletions?.enabled ?? true;
  const responsesEnabled = gateway?.http?.responses?.enabled ?? false;
  const entries: MindStoneChannelCatalogEntry[] = [
    {
      id: "pi-adapter",
      label: "Pi adapter",
      kind: "surface",
      status: "diagnostic",
      configured: true,
      enabled: true,
      capabilities: { chatTypes: ["direct"], nativeCommands: true },
      summary: "Pi extension control/setup/status surface when loaded by Pi; not a production channel listener.",
      setup: "Install/load the MindStone Pi adapter in the isolated Pi runtime.",
      notes: ["Provides commands/tools/hooks", "Does not own always-on channel loops"],
    },
    {
      id: "native-cli-tui",
      label: "Native CLI/TUI",
      kind: "surface",
      status: "available",
      configured: true,
      enabled: true,
      capabilities: { chatTypes: ["direct"], nativeCommands: true },
      summary: "Local terminal chat and styled TUI over the canonical MindStone session.",
      setup: "Use mindstone chat or mindstone tui.",
      notes: ["MVP interaction surface", "Not a network listener"],
    },
    {
      id: "gateway",
      label: "Gateway",
      kind: "surface",
      status: "available",
      configured: Boolean(gateway),
      enabled: true,
      capabilities: { chatTypes: ["direct", "thread"] },
      summary: "Always-on runtime owner for HTTP APIs, WebChat, and future channel listeners.",
      setup: "Configure gateway host/port/auth, then run mindstone gateway start or install the user service with mindstone gateway install.",
      notes: ["Long-running channel listeners belong here", "Status commands do not start or probe listeners"],
    },
    {
      id: "webchat",
      label: "WebChat",
      kind: "surface",
      status: "available",
      configured: true,
      enabled: true,
      capabilities: { chatTypes: ["direct"] },
      summary: "Gateway-hosted browser shell using MindStone chat/session APIs.",
      setup: "Start Gateway and open /webchat.",
      notes: ["Internal/session surface", "Setup polish and validation remain pending"],
    },
    {
      id: "openai-chat-completions",
      label: "OpenAI-compatible chat completions",
      kind: "gateway_api",
      status: "available",
      configured: true,
      enabled: chatCompletionsEnabled,
      capabilities: { chatTypes: ["direct"] },
      summary: "Gateway /v1/chat/completions compatibility surface.",
      setup: "Enable gateway.http.chatCompletions and use Gateway auth as configured.",
      notes: ["Can be used by compatible clients", "Not a deliverable outbound channel by itself"],
    },
    {
      id: "openresponses",
      label: "OpenResponses HTTP",
      kind: "gateway_api",
      status: "available",
      configured: true,
      enabled: responsesEnabled,
      capabilities: { chatTypes: ["direct"] },
      summary: "Gateway /v1/responses-compatible non-streaming compatibility surface.",
      setup: "Enable gateway.http.responses and use Gateway auth as configured.",
      notes: ["Non-streaming request/response path is smoke-validated", "Full OpenResponses parity and streaming remain pending"],
    },
    {
      id: "openwebui",
      label: "OpenWebUI",
      kind: "external_client",
      status: "not_validated",
      configured: false,
      enabled: false,
      capabilities: { chatTypes: ["direct"] },
      summary: "Expected to connect through the OpenAI-compatible Gateway surface.",
      setup: "Validate against Gateway /v1/chat/completions after API surface is intentionally configured.",
      notes: ["Not validated yet", "No listener owned by MindStone-Agent"],
    },
    {
      id: "telegram",
      label: "Telegram",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "telegram"),
      enabled: channelConfigured(config, "telegram"),
      capabilities: { chatTypes: ["direct", "group", "thread"], media: true, nativeCommands: true },
      summary: "Gateway-owned Telegram Bot API connector (long-polling) on the shared connector framework.",
      setup: "Configure channels.telegram with a token REF (tokenEnv/tokenFile) + allowedSenders; the Gateway starts the listener. Live validation steps in docs/operations/LIVE_UAT_RUNBOOK.md.",
      notes: ["Access fails closed (empty allowlist = nobody)", "Outbound rides the delivery queue (retry + dead-letter)", "Live-Telegram validation pending (smoke uses a local stub Bot API)"],
    },
    {
      id: "discord",
      label: "Discord",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "discord"),
      enabled: channelConfigured(config, "discord"),
      capabilities: { chatTypes: ["direct", "channel"], media: true, nativeCommands: false },
      summary: "Gateway-owned Discord connector (Gateway WebSocket, least-privilege intents) on the shared connector framework.",
      setup: "Configure channels.discord with a token REF (tokenEnv/tokenFile) + allowedGuilds + allowedSenders; the Gateway opens the Discord gateway connection. Live validation steps in docs/operations/LIVE_UAT_RUNBOOK.md.",
      notes: [
        "Access fails closed (empty allowlist = nobody; empty allowedGuilds = DMs only)",
        "Identify intents are least-privilege: GUILD_MESSAGES + DIRECT_MESSAGES + MESSAGE_CONTENT only",
        "Guild replies use message_reference; native thread-channels treated as regular channels (MVP boundary)",
        "Live-Discord validation pending (smoke uses a local stub REST + gateway WS)",
      ],
    },
    {
      id: "slack",
      label: "Slack",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "slack"),
      enabled: channelConfigured(config, "slack"),
      capabilities: { chatTypes: ["direct", "channel", "thread"], nativeCommands: false },
      summary: "Gateway-owned Slack connector via Socket Mode (outbound WebSocket, no public endpoint) on the shared connector framework.",
      setup: "Configure channels.slack with bot + app token REFS (tokenEnv/appTokenEnv) + allowedSenders; the Gateway opens the Socket Mode connection. Live validation steps in docs/operations/LIVE_UAT_RUNBOOK.md.",
      notes: [
        "Access fails closed (empty allowlist = nobody)",
        "DMs via message events; channels via app_mention ONLY (dedup by design — no broad workspace reads)",
        "Outbound rides the delivery queue; channel replies thread on the triggering message",
        "Live-Slack validation pending (smoke uses a local stub Web API + Socket Mode server)",
      ],
    },
    {
      id: "synapse",
      label: "Synapse",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "synapse"),
      enabled: channelConfigured(config, "synapse"),
      capabilities: { chatTypes: ["channel", "thread"], threads: true },
      summary: "Gateway-owned Synapse connector (REST polling with a durable per-channel cursor, mentions-only by default) on the shared connector framework.",
      setup: "Configure channels.synapse with baseUrl, tokenFile (mode 600), handle, channels + allowedSenders; the Gateway polls the listed channels. Live validation steps in docs/operations/LIVE_UAT_RUNBOOK.md.",
      notes: [
        "Token is read from tokenFile only; the connector refuses to start when that file is readable by group or others",
        "Access fails closed (empty allowedSenders = nobody); own posts are ignored",
        "Replies go to the same channel and thread (reply_to the triggering message) via the delivery queue",
        "Chain limit: at most chainLimitPerThread (default 1) autonomous replies per thread until an allowlisted human @-mentions the agent in that thread (with mentionsOnly off: until one posts there); a reply to a human is never limited",
        "Sender limit: at most chainLimitPerSender (default 3) autonomous replies to the same agent per channel until an allowlisted human @-mentions the agent in that channel (with mentionsOnly off: until one posts there); a reply to a human is never limited",
        "Live-Synapse validation pending (smoke uses a local stub Synapse server)",
      ],
    },
    {
      id: "email",
      label: "Email (Gmail)",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "email"),
      enabled: channelConfigured(config, "email"),
      capabilities: { chatTypes: ["direct", "thread"] },
      summary: "Gateway-owned Gmail connector: scoped mailbox poll in, APPROVAL-GATED replies out (drafts never auto-send), on the shared connector framework.",
      setup: "Configure channels.email with three REFS (tokenEnv=refresh token, clientIdEnv, clientSecretEnv) + allowedSenders/allowedSenderDomains + a scoped Gmail query. Decisions via mindstone approvals. Live validation steps in docs/operations/LIVE_UAT_RUNBOOK.md.",
      notes: [
        "Access fails closed (empty allowlists = nobody; domain trust via allowedSenderDomains)",
        "defaultSendPolicy=approval_required: replies become pending ProposedActions — approve to send, reject to archive (auditable)",
        "Outbound is REPLY-ONLY (recipient/threading reconstructed from the original message; no compose path)",
        "Memory proposals from email are approval-gated (never auto-written)",
        "Live-Gmail validation pending (smoke uses a local stub Gmail API + OAuth endpoint); M365/Graph is a documented second pass",
      ],
    },
    {
      id: "calendar",
      label: "Calendar (Google)",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "calendar"),
      enabled: channelConfigured(config, "calendar"),
      capabilities: { chatTypes: ["direct"] },
      summary: "Gateway-owned Google Calendar connector: agenda pull (mindstone calendar upcoming) + APPROVAL-GATED event mutations; not a chat listener.",
      setup: "Configure channels.calendar with three REFS (tokenEnv=refresh token, clientIdEnv, clientSecretEnv). Mutations are model-proposed and applied only via mindstone approvals. Live validation steps in docs/operations/LIVE_UAT_RUNBOOK.md.",
      notes: [
        "Pull + mutate interaction model (no inbound messages, no reply path — sendOutbound refuses plain replies)",
        "Event create/update is ALWAYS approval-gated (connector_mutation ProposedActions; auditable)",
        "Apply-time validation fails closed (create needs summary/start/end; update needs eventId)",
        "Live-Google-Calendar validation pending (smoke uses a local stub API + OAuth endpoint); M365/Todoist/GitHub-Issues/Notion are a documented plan in docs/operations/CALENDAR_CONNECTOR.md",
      ],
    },
    {
      id: "teams",
      label: "Microsoft Teams",
      kind: "external_channel",
      status: "available",
      configured: channelConfigured(config, "teams"),
      enabled: channelConfigured(config, "teams"),
      capabilities: { chatTypes: ["direct", "group", "channel"] },
      summary: "Gateway-owned Teams connector via the Activity protocol (Azure Bot Service POSTs activities to /api/messages) on the shared connector framework.",
      setup: "Set it up in the Console (Settings > Microsoft Teams), or configure channels.teams with the app id and tenant id (plain GUIDs, or refs appIdEnv/tenantIdEnv), the client secret as a ref (tokenEnv/tokenFile) + allowedSenders (Entra object ids); needs a single-tenant Entra app, an Azure Bot with the Teams channel, and a PUBLIC HTTPS endpoint proxied to the Gateway's /api/messages. See docs/operations/TEAMS_SETUP.md.",
      notes: [
        "First connector with a PUBLIC inbound HTTPS endpoint (no long-poll/socket mode exists for Teams)",
        "Every request needs a valid Bot Connector JWT (signature, issuer, audience = app id, expiry, serviceurl claim); refusals are counted as rejectedCount",
        "Tenant must equal the configured tenant; replies only go to allowlisted serviceUrls; access fails closed (empty allowedSenders = nobody)",
        "Reply-only via the delivery queue (no proactive first contact); raw Activity protocol, no Bot Framework/Agents SDK dependency",
        "Live-Teams validation pending (smoke uses a local stub Bot Connector + test JWKS)",
      ],
    },
    {
      id: "signal",
      label: "Signal",
      kind: "external_channel",
      status: "not_implemented",
      configured: channelConfigured(config, "signal"),
      enabled: false,
      capabilities: { chatTypes: ["direct", "group"], media: true },
      summary: "Planned Gateway-owned Signal channel plugin via signal-cli or local bridge.",
      setup: "Future setup must validate local dependency/bridge availability and account pairing state explicitly.",
      notes: ["Not implemented/validated in MindStone-Agent yet", "Dependency detection must be explicit"],
    },
  ];

  return { configuredChannelKeys: keys, entries };
}

export function formatMindStoneChannelCatalog(config?: MindStoneConfig): string {
  const catalog = getMindStoneChannelCatalog(config);
  const lines = [
    "MindStone channel/surface catalog",
    `Configured channel keys: ${catalog.configuredChannelKeys.length ? catalog.configuredChannelKeys.join(", ") : "none"}`,
    "",
    "Built-in/local surfaces:",
    ...catalog.entries
      .filter((entry) => entry.kind === "surface" || entry.kind === "gateway_api")
      .map((entry) => `- ${entry.label}: ${entry.status}; configured=${entry.configured}; enabled=${entry.enabled ?? "n/a"}; ${entry.summary}`),
    "",
    "External channel plugins / clients:",
    ...catalog.entries
      .filter((entry) => entry.kind === "external_channel" || entry.kind === "external_client")
      .map((entry) => {
        const status = entry.status === "not_implemented" ? "not implemented/validated yet" : entry.status;
        return `- ${entry.label}: ${status}; configured=${entry.configured}; ${entry.summary}`;
      }),
    "",
    "Setup notes:",
    ...catalog.entries.map((entry) => `- ${entry.label}: ${entry.setup}`),
    "",
    "This catalog is diagnostic only. It does not start listeners, probe networks, mutate config, or expose secrets.",
  ];
  return lines.join("\n");
}
