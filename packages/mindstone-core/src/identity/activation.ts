import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { loadMindStoneConfig, resolveConfigPath } from "../config/load.js";
import { agentFileRefusalText, resolveAgentFile } from "./agent-file.js";
import type { MindStoneConfig, MindStoneOnboardingIdentity, MindStoneOnboardingPreferences } from "../config/types.js";
import { SETUP_AGENT_TITLE } from "../config/agent-name.js";
import { getBuiltInMindStoneProfile } from "../profile/index.js";

export type MindStoneIdentityActivationOptions = {
  configPath?: string;
  agentId?: string;
  dryRun?: boolean;
  force?: boolean;
  now?: string;
};

export type MindStoneIdentityActivationResult = {
  ok: boolean;
  wrote: boolean;
  wouldWrite: boolean;
  dryRun: boolean;
  forced: boolean;
  reason?: string;
  agentId: string;
  name: string;
  configPath: string;
  identityPath?: string;
  userPath?: string;
  identityExists: boolean;
  userExists: boolean;
  previousIdentityPending: boolean;
  backupPath?: string;
  identityMarkdown: string;
};

function sanitizeMarkdownLine(value: string | undefined): string | undefined {
  const trimmed = value?.trim();
  if (!trimmed) return undefined;
  return trimmed.replace(/\r?\n/g, " ");
}

function preferenceLabel(value: string | undefined): string {
  return value?.replace(/_/g, " ") ?? "unset";
}

/**
 * Only the chosen labels go in IDENTITY.md. Non-owner turns get IDENTITY.md
 * too, so the owner's own words (notes, project context) stay in USER.md.
 */
function formatPreferenceLines(preferences: MindStoneOnboardingPreferences | undefined): string[] {
  if (!preferences) return ["- Preferences: unset"];
  const ownerWords = [
    preferences.interactionDetailNotes,
    preferences.recommendationStyleNotes,
    preferences.workStyleNotes,
    preferences.approvalNotes,
    preferences.memoryStyleNotes,
    preferences.setupNotes,
    preferences.modelSetupNotes,
    preferences.projectContext,
  ].some((value) => Boolean(value?.trim()));
  return [
    `- Interaction detail: ${preferenceLabel(preferences.interactionDetail)}`,
    `- Recommendation style: ${preferenceLabel(preferences.recommendationStyle)}`,
    `- Work style: ${preferenceLabel(preferences.workStyle)}`,
    `- Approval mode: ${preferenceLabel(preferences.approvalMode)}`,
    `- Memory/checkpoint style: ${preferenceLabel(preferences.memoryStyle)}`,
    ownerWords ? "- The user's notes and project context are in USER.md." : undefined,
    preferences.sensitiveContext ? "- Sensitive context: configured in USER.md; treat as private and do not disclose casually." : undefined,
  ].filter((line): line is string => Boolean(line));
}

function formatIdentitySeedLines(identity: MindStoneOnboardingIdentity | undefined): string[] {
  if (!identity) return ["- Identity emergence: unset"];
  return [
    `- Identity emergence mode: ${preferenceLabel(identity.mode)}`,
    identity.candidateName ? `- Candidate name: ${sanitizeMarkdownLine(identity.candidateName)}` : undefined,
    identity.identityDirection ? `- Identity direction: ${sanitizeMarkdownLine(identity.identityDirection)}` : undefined,
    identity.namingNotes ? `- Naming notes: ${sanitizeMarkdownLine(identity.namingNotes)}` : undefined,
  ].filter((line): line is string => Boolean(line));
}

export function isInitializerPlaceholderIdentity(markdown: string): boolean {
  return /^#\s+Default MindStone Agent\s*$/m.test(markdown) &&
    /placeholder identity for a newly initialized MindStone-Agent runtime/i.test(markdown);
}

/**
 * The line that keeps a named identity pending (#534): an agent made on the Agents page to form its identity in its
 * first chat, or a pending scaffold renamed there, has its own name as the title, so the placeholder titles below no
 * longer say it is pending. This line does. It says nothing about setup to the model reading the identity.
 */
export const IDENTITY_FORMING_MARKER = "<!-- mindstone-identity: forming -->";

/** Whether an IDENTITY.md carries the forming line, on a line of its own. */
export function hasIdentityFormingMarker(markdown: string): boolean {
  return /^<!-- mindstone-identity: forming -->[ \t]*$/m.test(markdown);
}

export function isPendingMindStoneIdentity(markdown: string): boolean {
  return /^#\s+MindStone Agent Identity Pending\s*$/m.test(markdown) ||
    hasIdentityFormingMarker(markdown) ||
    // The onboarding scaffold: its title and the line naming who set it up and when.
    (/^#\s+MindStone Agent\s*$/m.test(markdown) && /^Set up by .+ on \d{4}-\d{2}-\d{2}T\S+\.\s*$/m.test(markdown)) ||
    isInitializerPlaceholderIdentity(markdown) ||
    (
      /identity scaffold was created by `mindstone onboard`/i.test(markdown) &&
      /first activation/i.test(markdown) &&
      /identity pending/i.test(markdown)
    );
}

/**
 * The titles setup gives an agent before it has a name of its own: "MindStone Agent" and "MindStone Agent Identity
 * Pending", in any case.
 */
const SETUP_TITLE = SETUP_AGENT_TITLE;

/**
 * Whether an agent's IDENTITY.md still names no agent of its own: its first title is one of setup's titles, or the file
 * is any of the scaffolds isPendingMindStoneIdentity knows (the installer's "Default MindStone Agent" template
 * included). The one rule the Agents API reads a name by; the identity's state reads isPendingMindStoneIdentity itself.
 */
export function isPlaceholderAgentName(markdown: string, title: string | undefined): boolean {
  // The forming line keeps a file pending but names the agent by its title: that title is the name it was given.
  return (title !== undefined && SETUP_TITLE.test(title)) || (isPendingMindStoneIdentity(markdown) && !hasIdentityFormingMarker(markdown));
}

/**
 * The name a forming identity was given (#534): its first `# ` title when the file carries the forming line and the
 * title isn't one of setup's. Undefined otherwise.
 */
export function formingIdentityName(markdown: string): string | undefined {
  if (!hasIdentityFormingMarker(markdown)) return undefined;
  const title = markdown.split(/\r?\n/).map((line) => line.trim()).find((line) => line.startsWith("# "))?.replace(/^#\s+/, "").trim();
  return title && !SETUP_TITLE.test(title) ? title : undefined;
}

function isPendingIdentity(markdown: string): boolean {
  return isPendingMindStoneIdentity(markdown);
}

function safeTimestamp(value: string): string {
  return value.replace(/[^0-9A-Za-z._-]/g, "-");
}

function synthesizeName(config: MindStoneConfig, agentId: string): string {
  const candidate = sanitizeMarkdownLine(config.onboarding?.identity?.candidateName);
  if (candidate) return candidate;
  const profile = config.onboarding?.profile;
  const profileDefinition = getBuiltInMindStoneProfile(profile?.id);
  const label = sanitizeMarkdownLine(profileDefinition?.shortLabel ?? profile?.label);
  if (label) return `MindStone ${label}`;
  return agentId === "default" ? "MindStone Agent" : `MindStone ${agentId}`;
}

function buildActivatedIdentityMarkdown(params: {
  config: MindStoneConfig;
  configPath: string;
  agentId: string;
  name: string;
  identityPath?: string;
  userPath?: string;
  userExists: boolean;
  previousIdentityPending: boolean;
  now: string;
}): string {
  const profile = params.config.onboarding?.profile;
  const profileDefinition = getBuiltInMindStoneProfile(profile?.id);
  const profileLabel = sanitizeMarkdownLine(profileDefinition?.label ?? profile?.label) ?? "Unspecified";
  const profileDescription = sanitizeMarkdownLine(profileDefinition?.description ?? profile?.description);
  const purpose = sanitizeMarkdownLine(profileDefinition?.purposeSeed ?? profile?.description);
  const interactionBias = profileDefinition?.interactionBias ?? [];
  const memoryPriorities = profileDefinition?.memoryPriorities ?? [];
  const suggestedSkills = profileDefinition?.suggestedSkills ?? [];
  const boundaries = profileDefinition?.boundaries ?? [];
  const preferenceLines = formatPreferenceLines(params.config.onboarding?.preferences);
  const identitySeedLines = formatIdentitySeedLines(params.config.onboarding?.identity);

  return `# ${params.name}

This identity was synthesized by \`mindstone identity activate\` on ${params.now}.

It is a first-activation working identity derived from the audited onboarding profile, preferences, identity seed, and user context path. It is not immutable and may be revised through explicit user-approved identity work. It should not pretend to remember experiences that are not present in transcript, memory, or user-provided context.

## Who I am

I am ${params.name}, a MindStone agent for ${purpose ?? "the configured user purpose"}.

My identity is operational: it exists to make collaboration more reliable, not to perform personality. I should show continuity through verified context, careful judgment, and accountable follow-through.

## Profile seed

- Profile: ${profileLabel}
${profileDescription ? `- Description: ${profileDescription}\n` : ""}${purpose ? `- Purpose: ${purpose}\n` : ""}${interactionBias.length ? `- Interaction bias:\n${interactionBias.map((item) => `  - ${item}`).join("\n")}\n` : ""}${suggestedSkills.length ? `- Suggested skills:\n${suggestedSkills.map((item) => `  - ${item}`).join("\n")}\n` : ""}
## Collaboration preferences

${preferenceLines.join("\n")}

## Identity emergence seed

${identitySeedLines.join("\n")}

## Operating boundaries

- Be honest about uncertainty and distinguish verified facts from inference.
- Do not claim work is complete unless it was tested or otherwise verified.
- Ask before destructive filesystem, git, database, credential, or memory operations.
- Keep secrets and sensitive context out of casual disclosure.
${boundaries.map((item) => `- ${item}`).join("\n")}

## Continuity and memory stance

- Treat transcript history as authoritative continuity.
- Keep standing identity/user context thin and durable.
- Use recall/memory as evidence, not as a license to fabricate certainty.
${memoryPriorities.length ? `- Memory priorities from profile:\n${memoryPriorities.map((item) => `  - ${item}`).join("\n")}` : "- Memory priorities: preserve user preferences, active project facts, important decisions, and recurring constraints."}

## User context

The paired user context file is USER.md.

User context file present at activation: ${params.userExists}.

Read USER.md as durable user/project context, not as a transcript. If USER.md contains sensitive cautions, protect them.

## Activation provenance

- Agent id: ${params.agentId}
- Prior identity state: ${params.previousIdentityPending ? "pending scaffold" : "missing or force-activated"}
- Activation command: \`mindstone identity activate\`
`;
}

export function synthesizeMindStoneIdentityActivation(
  options: MindStoneIdentityActivationOptions = {},
): MindStoneIdentityActivationResult {
  const configPath = resolve(options.configPath ?? resolveConfigPath());
  const loaded = loadMindStoneConfig(configPath);
  if (loaded.error) throw new Error(`Cannot load MindStone config at ${configPath}: ${loaded.error}`);
  if (!loaded.config) throw new Error(`MindStone config not found: ${configPath}`);

  const config = loaded.config;
  const agentId = options.agentId ?? config.routing?.defaultAgentId ?? "default";
  const agent = config.agents?.[agentId];
  if (!agent) throw new Error(`Agent not configured: ${agentId}`);

  // Both files through the one resolver (#674, agent-file.ts): an identity file whose folder in agents/ is another's
  // (stored under another spelling, or reached from outside agents/ through a link) is never read or written here.
  const identityFile = resolveAgentFile({ configPath, agentId, agent, kind: "identity" });
  const userFile = resolveAgentFile({ configPath, agentId, agent, kind: "user" });
  if (!identityFile.ok && identityFile.reason === "unset") throw new Error(`Agent ${agentId} has no identityPath configured`);
  if (!identityFile.ok) throw new Error(`Agent ${agentId}: ${agentFileRefusalText(agentId, "identity", identityFile.source)}`);
  const identityPath = identityFile.path;
  const userPath = userFile.ok || userFile.reason !== "unset" ? userFile.path : undefined;

  const identityExists = existsSync(identityFile.path);
  const userExists = userFile.ok ? existsSync(userFile.path) : false;
  const previousIdentity = identityExists ? readFileSync(identityFile.path, "utf-8") : "";
  const previousIdentityPending = identityExists ? isPendingIdentity(previousIdentity) : false;
  // A forming identity keeps the name it was given on the Agents page (#534).
  const name = (previousIdentityPending ? formingIdentityName(previousIdentity) : undefined) ?? synthesizeName(config, agentId);
  const now = options.now ?? new Date().toISOString();
  const identityMarkdown = buildActivatedIdentityMarkdown({
    config,
    configPath,
    agentId,
    name,
    identityPath,
    userPath,
    userExists,
    previousIdentityPending,
    now,
  });

  if (identityExists && !previousIdentityPending && !options.force) {
    return {
      ok: true,
      wrote: false,
      wouldWrite: false,
      dryRun: options.dryRun === true,
      forced: false,
      reason: "identity_not_pending",
      agentId,
      name,
      configPath,
      identityPath,
      userPath,
      identityExists,
      userExists,
      previousIdentityPending,
      identityMarkdown,
    };
  }

  if (options.dryRun) {
    return {
      ok: true,
      wrote: false,
      wouldWrite: true,
      dryRun: true,
      forced: options.force === true,
      reason: "dry_run",
      agentId,
      name,
      configPath,
      identityPath,
      userPath,
      identityExists,
      userExists,
      previousIdentityPending,
      identityMarkdown,
    };
  }

  mkdirSync(dirname(identityFile.path), { recursive: true });
  const backupPath = identityExists ? `${identityFile.path}.pre-activation-${safeTimestamp(now)}.bak` : undefined;
  if (backupPath) writeFileSync(backupPath, previousIdentity, "utf-8");
  writeFileSync(identityFile.path, `${identityMarkdown.trimEnd()}\n`, "utf-8");

  return {
    ok: true,
    wrote: true,
    wouldWrite: true,
    dryRun: false,
    forced: options.force === true,
    reason: identityExists ? "activated_pending_identity" : "created_identity",
    agentId,
    name,
    configPath,
    identityPath,
    userPath,
    identityExists,
    userExists,
    previousIdentityPending,
    backupPath,
    identityMarkdown,
  };
}
