#!/usr/bin/env node
import { spawn, spawnSync } from "node:child_process";
import { appendFileSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir, hostname } from "node:os";
import { dirname, join, relative, resolve } from "node:path";
import { stdin as input, stdout as output } from "node:process";
import { makeTerminalPrompter } from "./terminal-prompter.js";
import { setupProviderAuth } from "./provider-auth.js";
import { createInterface } from "node:readline/promises";
import {
  readSandboxEgress,
  classificationPiResourceOverrides,
  classificationPolicyFor,
  ApprovalStore,
  approveProposedAction,
  approvalVisibleTo,
  checkApprovable,
  rejectProposedAction,
  ConnectorDeliveryQueue,
  connectorCredentialRefFromChannelConfig,
  resolveConnectorCredential,
  sanitizeMemoryProposalPath,
  backfillSqliteMemoryEmbeddings,
  backfillSqliteMemoryIndex,
  indexSqliteMemorySources,
  rebuildSqliteMemoryIndex,
  buildIntegrationBuilderBrief,
  formatConfigSummary,
  formatIntegrationBuilderSkillMarkdown,
  formatMindStoneChannelCatalog,
  formatMindStoneConfigHeader,
  getCurrentHandoffStatus,
  getMindStoneChannelCatalog,
  getMindStoneDoctorReport,
  sandboxProjectDoctorResult,
  getMindStoneSystemStatus,
  getSqliteMemoryIndexStats,
  maintainSqliteMemoryIndex,
  appendTranscriptEntry,
  buildMindStoneSkillDraft,
  composeMindStoneSkillDraft,
  describeSkillFiles,
  loadMindStoneSkillArtifact,
  readSkillSourceDir,
  skillDraftsDir,
  renderMindStoneSkillForPrompt,
  discoverMindStoneKnowledgebases,
  discoverMindStonePersonas,
  discoverMindStoneSkills,
  readDisabledMindStoneSkills,
  appendSkillAuditEvent,
  ingestMindStoneKnowledgebase,
  ingestApprovedPrivateKnowledgebase,
  installMindStoneSkill,
  knowledgebasesDirFromConfig,
  workflowIdsInUse,
  workflowsDirFromConfig,
  loadMindStoneConfig,
  loadMindStonePersona,
  loadMindStoneSkill,
  mindStoneKbStatus,
  personasDirFromConfig,
  referencedPersonaIds,
  renderPersonaMarkdown,
  resolveMindStonePersona,
  resolveSkillRefs,
  uninstallMindStoneSkill,
  searchMindStoneKnowledgebase,
  skillsDirFromConfig,
  writeMindStoneConfig,
  probeMemoryEmbeddingProvider,
  createMemoryEmbeddingProvider,
  memoryEmbeddingSpec,
  sqliteMemoryEmbeddingMix,
  resolveMemoryEmbeddingProviderConfig,
  KB_EMBED_LIMITS,
  resolveConfigPath,
  resetTeamsAdminList,
  resolveConfiguredSessionKey,
  resolveDefaultSessionKey,
  resolveMindStoneChatModel,
  runMindStoneChatTurn,
  TERMINAL_APPROVALS_NOTE,
  runMindStoneConfigWizard,
  applyUsersAgentsChange,
  planUsersAgentsChange,
  appendUsersAgentsAudit,
  usersAgentsState,
  USERS_AGENTS_CAP_LIMIT,
  USERS_AGENTS_TEXT,
  type UsersAgentsChange,
  runMindStoneOnboardingWizard,
  runtimePathsFromEnv,
  pathsForAgent,
  DEFAULT_AGENT_ID,
  synthesizeMindStoneIdentityActivation,
  type AgentRunner,
  type MindStoneConfig,
  type MindStoneWorkflowStep,
  type ProposedAction,
  loadMindStoneWorkflow,
  isRealWorkflowDir,
  type MindStoneRuntimePaths,
  isRealDirectory,
  isSafeComponentId,
  personaKnowledgebasesDir,
  privateKnowledgebaseLinkError,
  readablePersonaKnowledgebasesDir,
  type MindStoneDoctorReport,
  type MindStoneModelInfo,
  type MindStoneConfigWizardSection,
  type MindStoneProviderInfo,
  type MindStonePrompter,
  type IntegrationBuilderKind,
  type MindStoneSelectOption,
  ollamaDecisionSetupOptions,
  DECISION_PROBE_TIMEOUT_MS,
  ANTHROPIC_SIGN_IN_AS_KEY_WARNING,
  ANTHROPIC_SIGN_IN_WARNING,
  anthropicSignInStored,
  anthropicSignInTokenStoredAsKey,
  restoreIsolatedModelsFile,
  writeFileAtomicSync,
} from "@mindstone-agent/core";
import { MockMindStoneProvider, PiMindStoneProvider, PiSessionAgentRunner, PiSessionMindStoneProvider, SHUTDOWN_CAP_MS, agentSandboxDoctor, calendarProviderFromContext, createSandboxManagerClient, formatUpcomingEvents, probeLearningDecisionModel, sandboxManagerFromEnv } from "@mindstone-agent/gateway";
import { runTuiCommand } from "./tui.js";

type Command = "chat" | "tui" | "config" | "onboard" | "reset" | "auth" | "gateway" | "identity" | "persona" | "skill" | "kb" | "packs" | "channels" | "approvals" | "calendar" | "status" | "doctor" | "memory" | "help";

const gold = (text: string) => `\x1b[38;5;220m${text}\x1b[0m`;
const dim = (text: string) => `\x1b[2m${text}\x1b[0m`;
const bold = (text: string) => `\x1b[1m${text}\x1b[0m`;

function usage(): string {
  return [
    gold("🔶 MindStone-Agent"),
    "",
    "Usage:",
    "  mindstone chat         Start native terminal chat over the canonical MindStone session",
    "  mindstone chat --once \"message\"  Send one chat turn and print the assistant response",
    "  mindstone tui          Start styled MindStone-Agent TUI over the canonical MindStone session",
    "  mindstone config [--section NAME|--sections a,b] [--dry-run]",
    "                         Configure MindStone-Agent runtime settings or one section",
    "  mindstone config --section multiUser [--users-agents on|off] [--max-agents-per-user N] [--yes] [--json]",
    "                         Turn Users' agents on or off, and set how many agents each person may create",
    "  mindstone onboard      First-run onboarding with risk notice, config, and identity/user scaffold",
    "  mindstone reset        Reset the isolated local runtime after typed destructive confirmation",
    "  mindstone auth login openai-codex [--dry-run]",
    "                         Sign in with a ChatGPT Plus/Pro plan through MindStone's isolated auth flow",
    "  mindstone gateway [status|run|start|stop|restart|logs|install|uninstall]",
    "                         Manage the local MindStone Gateway process/service",
    "  mindstone identity activate [--agent ID] [--dry-run] [--force] [--yes] [--json]",
    "                         Synthesize first-activation identity from onboarding seed",
    "  mindstone skill list   Show built-in, installed, and draft skill surfaces",
    "  mindstone skill build [--from-builtin ID | --id ID --label TEXT --description TEXT] [--goal TEXT] [--force] [--json]",
    "                         Generate a skill DRAFT artifact (not usable until installed)",
    "  mindstone skill build --from-dir FOLDER [--id ID] [--label TEXT] [--description TEXT] [--force] [--json]",
    "                         Draft a skill from a folder: SKILL.md, optional skill.json, and its files (files/, or",
    "                         everything beside a Claude-style SKILL.md); review the files before install",
    "  mindstone skill files <id> [--draft] [--json]",
    "                         List a skill's files: path, size and sha256",
    "  mindstone skill install <id> [--force] [--json]",
    "                         Approve a draft skill: promote it to installed",
    "  mindstone skill uninstall <id> [--json]",
    "                         Remove an installed skill: its installed files are deleted; drafts and built-ins stay",
    "  mindstone skill status [--json]  Skill catalog state + active persona skill/KB reference checks",
    "  mindstone skill integration-builder [--name NAME] [--kind KIND] [--goal TEXT] [--json]",
    "                         Build an integration/channel/tool implementation brief",
    "  mindstone kb          Knowledgebases (list | ingest <id> | search <id> <query> | status [id])",
    "  mindstone persona     List/activate/deactivate persona overlays (list | status | activate <id> | deactivate)",
    "  mindstone packs       Signed pack lifecycle (list | inspect | install <path.mspack> | remove <id> | verify | status | build | keygen | trust-add) — local-first, no network",
    "  mindstone channels [--json]",
    "  mindstone channels teams-admins reset   (#786: let the Console's next Admin list in after its database was restored or replaced)",
    "                         Show channel/surface catalog without starting listeners",
    "  mindstone approvals   Proposed-action approvals (list [--all] | show <id> | approve <id> [--yes] | reject <id> [--note TEXT])",
    "  mindstone calendar upcoming [--days N] [--summarize] [--json]",
    "                         Pull the upcoming agenda from the configured calendar (read-only; --summarize routes it through the model)",
    "  mindstone status       Show isolated runtime/config status",
    "  mindstone doctor       Check runtime, config, identity, memory, routing, and provider discovery",
    "                         --sandbox-live: also start the project agent's sandbox and ask it for the project folder (per-agent sandboxes)",
    "  mindstone memory backfill [--embed] [--force] [--maintain] [--dedupe-text] [--json]  Index memory/transcripts and optionally maintain/embed chunks",
    "  mindstone memory maintain [--dry-run] [--dedupe-text] [--json]  Clean stale rows and compact SQLite memory DB",
    "  mindstone memory rebuild [--embed] [--json]  Rebuild the memory index from memory files and transcripts (kept vectors stay; --embed embeds the rest)",
    "  mindstone memory status [--json]    Show SQLite memory DB status",
    "  mindstone help         Show this help",
    "",
    "Environment:",
    "  MINDSTONE_AGENT_ROOT        Project/root directory",
    "  MINDSTONE_AGENT_CONFIG      Override config path",
    "  MINDSTONE_AGENT_DATA_DIR    Runtime data directory",
  ].join("\n");
}

function parseCommand(argv: string[]): Command {
  const raw = argv[2] ?? "help";
  if (raw === "--help" || raw === "-h") return "help";
  if (raw === "chat" || raw === "tui" || raw === "config" || raw === "onboard" || raw === "reset" || raw === "auth" || raw === "gateway" || raw === "identity" || raw === "persona" || raw === "skill" || raw === "kb" || raw === "packs" || raw === "channels" || raw === "approvals" || raw === "calendar" || raw === "status" || raw === "doctor" || raw === "memory" || raw === "help") return raw;
  throw new Error(`Unknown command: ${raw}\n\n${usage()}`);
}

async function discoverPiModels(): Promise<{ models: MindStoneModelInfo[]; providers: MindStoneProviderInfo[]; error?: string }> {
  try {
    const paths = runtimePathsFromEnv();
    const provider = new PiMindStoneProvider({ agentDir: paths.piAgentDir });
    const [models, providers] = await Promise.all([provider.listModels(), provider.listProviders()]);
    return { models, providers };
  } catch (error) {
    return { models: [], providers: [], error: error instanceof Error ? error.message : String(error) };
  }
}


function printJson(value: unknown): void {
  output.write(`${JSON.stringify(value, null, 2)}\n`);
}

function printMemoryStatus(options: { json?: boolean } = {}): void {
  const paths = pathsForAgent(DEFAULT_AGENT_ID);
  const stats = getSqliteMemoryIndexStats(paths);
  // For the configured embedding model: how many chunks it refused MEMORY_EMBED_SKIP_AFTER times, skipped
  // for now and found by their words (#170). Left out when no model is configured.
  const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
  const provider = loaded.error ? undefined : createMemoryEmbeddingProvider(loaded.config);
  let embeddingModel: { spec: string; skippedChunks: number } | undefined;
  if (provider && stats.present && !stats.error) {
    try {
      embeddingModel = { spec: memoryEmbeddingSpec(provider), skippedChunks: sqliteMemoryEmbeddingMix(memoryEmbeddingSpec(provider), paths).skipped };
    } catch {
      // A database busy past its timeout: the rest of the status still prints.
    }
  }
  if (options.json) {
    printJson(embeddingModel ? { ...stats, embeddingModel } : stats);
    return;
  }
  output.write(`${gold("🔶 MindStone memory status")}\n\n`);
  output.write(
    [
      `Database: ${stats.databasePath}`,
      `Present: ${stats.present}`,
      `Sources: ${stats.sources}`,
      `Chunks: ${stats.chunks}`,
      `Embedded chunks: ${stats.embeddedChunks}`,
      embeddingModel
        ? `Chunks ${embeddingModel.spec} refused 3 or more times, skipped (found by their words, tried again a day after): ${embeddingModel.skippedChunks}`
        : undefined,
      `Duplicate text chunks: ${stats.duplicateTextChunks}`,
      `Vector backend: ${stats.vectorBackend}`,
      `sqlite-vec available: ${stats.sqliteVec.available}`,
      stats.sqliteVec.version ? `sqlite-vec version: ${stats.sqliteVec.version}` : undefined,
      stats.sqliteVec.extensionPath ? `sqlite-vec extension: ${stats.sqliteVec.extensionPath}` : undefined,
      stats.sqliteVec.error ? `sqlite-vec note: ${stats.sqliteVec.error}` : undefined,
      stats.updatedAt ? `Updated: ${stats.updatedAt}` : undefined,
      stats.bloat ? `DB bytes: ${stats.bloat.databaseBytes}` : undefined,
      stats.bloat ? `WAL bytes: ${stats.bloat.walBytes}` : undefined,
      stats.bloat ? `Estimated free bytes: ${stats.bloat.estimatedFreeBytes}` : undefined,
      stats.error ? `Error: ${stats.error}` : undefined,
    ]
      .filter((line) => line !== undefined)
      .join("\n"),
  );
  output.write("\n");
}

function optionValue(argv: string[], name: string): string | undefined {
  const index = argv.indexOf(name);
  if (index < 0) return undefined;
  const value = argv[index + 1];
  return value && !value.startsWith("--") ? value : undefined;
}

function optionValues(argv: string[], name: string): string[] {
  const values: string[] = [];
  for (let index = 0; index < argv.length; index += 1) {
    if (argv[index] !== name) continue;
    const value = argv[index + 1];
    if (value && !value.startsWith("--")) values.push(value);
  }
  return values;
}

function hasOption(argv: string[], name: string): boolean {
  return argv.includes(name);
}

async function runMemoryCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "status";
  const json = argv.includes("--json");
  if (subcommand === "status") {
    printMemoryStatus({ json });
    return;
  }
  if (subcommand === "backfill") {
    const paths = pathsForAgent(DEFAULT_AGENT_ID);
    const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
    if (loaded.error) throw new Error(`Config error: ${loaded.error}`);
    const embed = argv.includes("--embed");
    const force = argv.includes("--force");
    const maintain = argv.includes("--maintain") || argv.includes("--dedupe-text");
    const deduplicateText = argv.includes("--dedupe-text");
    const result = backfillSqliteMemoryIndex({ config: loaded.config, paths });
    let maintenanceResult: ReturnType<typeof maintainSqliteMemoryIndex> | undefined;
    let embeddingResult: Awaited<ReturnType<typeof backfillSqliteMemoryEmbeddings>> | undefined;
    const lines = [
      `Database: ${result.databasePath}`,
      `Sources indexed: ${result.sourcesIndexed}`,
      `Chunks indexed: ${result.chunksIndexed}`,
      `Chunk embeddings preserved: ${result.chunkEmbeddingsPreserved}`,
      `File documents: ${result.fileDocuments}`,
      `Transcript documents: ${result.transcriptDocuments}`,
      `Transcript sources pruned: ${result.transcriptSourcesPruned}`,
    ];
    if (maintain) {
      maintenanceResult = maintainSqliteMemoryIndex({ paths, deduplicateText });
      lines.push(
        `Maintenance stale sources removed: ${maintenanceResult.staleSourcesRemoved}`,
        `Maintenance duplicate text chunks removed: ${maintenanceResult.duplicateTextChunksRemoved}`,
        `Maintenance empty sources removed: ${maintenanceResult.emptySourcesRemoved}`,
        `Maintenance optimized: ${maintenanceResult.optimized}`,
        `Maintenance vacuumed: ${maintenanceResult.vacuumed}`,
      );
      if (maintenanceResult.error) lines.push(`Maintenance error: ${maintenanceResult.error}`);
    }
    if (embed) {
      embeddingResult = await backfillSqliteMemoryEmbeddings({ config: loaded.config, paths, force });
      lines.push(
        `Embedding provider: ${embeddingResult.providerId}:${embeddingResult.model}`,
        `Chunks considered for embedding: ${embeddingResult.chunksConsidered}`,
        `Chunks embedded: ${embeddingResult.chunksEmbedded}`,
        `Chunks the embedder refused: ${embeddingResult.chunksRejected}`,
        embeddingResult.dimensions ? `Embedding dimensions: ${embeddingResult.dimensions}` : "Embedding dimensions: n/a",
      );
    }
    if (json) {
      printJson({ backfill: result, maintenance: maintenanceResult, embedding: embeddingResult });
      if (maintenanceResult?.error) process.exitCode = 1;
      return;
    }
    output.write(`${gold("🔶 MindStone memory backfill")}\n\n`);
    output.write(lines.join("\n"));
    output.write("\n");
    if (maintenanceResult?.error) process.exitCode = 1;
    return;
  }
  if (subcommand === "rebuild") {
    // The index is rebuilt from the permanent record: memory files and transcripts (#317).
    const paths = pathsForAgent(DEFAULT_AGENT_ID);
    const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
    if (loaded.error) throw new Error(`Config error: ${loaded.error}`);
    const result = await rebuildSqliteMemoryIndex({ config: loaded.config, paths });
    const embeddingResult = argv.includes("--embed") ? await backfillSqliteMemoryEmbeddings({ config: loaded.config, paths }) : undefined;
    if (json) {
      printJson({ rebuild: result, embedding: embeddingResult });
      return;
    }
    const lines = [
      `Database: ${result.databasePath}`,
      `File documents: ${result.fileDocuments}`,
      `Transcript documents: ${result.transcriptDocuments}`,
      `Sources: ${result.sources}`,
      `Chunks: ${result.chunks}`,
      `Sources removed (no file or transcript produces them now): ${result.sourcesRemoved}`,
      `Vectors kept (same text): ${result.chunkEmbeddingsKept}`,
      embeddingResult
        ? `Chunks embedded: ${embeddingResult.chunksEmbedded} of ${embeddingResult.chunksConsidered} (${embeddingResult.providerId}:${embeddingResult.model}; refused: ${embeddingResult.chunksRejected})`
        : `Chunks without a vector: ${result.chunksWithoutEmbedding}${result.chunksWithoutEmbedding > 0 ? " (found by their words; the next turn's update or mindstone memory rebuild --embed embeds them)" : ""}`,
    ];
    output.write(`${gold("🔶 MindStone memory rebuild")}\n\n`);
    output.write(lines.join("\n"));
    output.write("\n");
    return;
  }
  if (subcommand === "maintain") {
    const paths = pathsForAgent(DEFAULT_AGENT_ID);
    const result = maintainSqliteMemoryIndex({
      paths,
      dryRun: argv.includes("--dry-run"),
      deduplicateText: argv.includes("--dedupe-text"),
      removeStaleSources: !argv.includes("--no-stale"),
      optimize: !argv.includes("--no-optimize"),
      vacuum: !argv.includes("--no-vacuum"),
    });
    if (json) {
      printJson(result);
      if (result.error) process.exitCode = 1;
      return;
    }
    const lines = [
      `Database: ${result.databasePath}`,
      `Present: ${result.present}`,
      `Dry run: ${result.dryRun}`,
      result.before ? `Sources before: ${result.before.sources}` : undefined,
      result.before ? `Chunks before: ${result.before.chunks}` : undefined,
      result.before ? `Embedded chunks before: ${result.before.embeddedChunks}` : undefined,
      result.before ? `Duplicate text chunks before: ${result.before.duplicateTextChunks}` : undefined,
      result.before?.bloat ? `DB bytes before: ${result.before.bloat.databaseBytes}` : undefined,
      result.before?.bloat ? `Estimated free bytes before: ${result.before.bloat.estimatedFreeBytes}` : undefined,
      `Stale sources found: ${result.staleSourcesFound}`,
      `Stale sources removed: ${result.staleSourcesRemoved}`,
      `Duplicate text chunks found: ${result.duplicateTextChunksFound}`,
      `Duplicate text chunks removed: ${result.duplicateTextChunksRemoved}`,
      `Empty sources found: ${result.emptySourcesFound}`,
      `Empty sources removed: ${result.emptySourcesRemoved}`,
      `Optimized: ${result.optimized}`,
      `Vacuumed: ${result.vacuumed}`,
      result.after ? `Sources after: ${result.after.sources}` : undefined,
      result.after ? `Chunks after: ${result.after.chunks}` : undefined,
      result.after ? `Embedded chunks after: ${result.after.embeddedChunks}` : undefined,
      result.after ? `Duplicate text chunks after: ${result.after.duplicateTextChunks}` : undefined,
      result.after?.bloat ? `DB bytes after: ${result.after.bloat.databaseBytes}` : undefined,
      result.after?.bloat ? `Estimated free bytes after: ${result.after.bloat.estimatedFreeBytes}` : undefined,
      result.error ? `Error: ${result.error}` : undefined,
    ].filter((line) => line !== undefined);
    output.write(`${gold("🔶 MindStone memory maintenance")}\n\n`);
    output.write(lines.join("\n"));
    output.write("\n");
    if (result.error) process.exitCode = 1;
    return;
  }
  throw new Error(`Unknown memory command: ${subcommand}\n\n${usage()}`);
}

function isChatRunnableRoutingMode(mode: string): mode is "mock" | "pi-session" | "pi" {
  return mode === "mock" || mode === "pi-session" || mode === "pi";
}

function chatRoutingRequiredMessage(mode = "placeholder"): string {
  if (mode === "placeholder") {
    return "MindStone chat is still in transcript-only setup mode. Run `mindstone onboard` for the full first-run setup (model, persona and identity), or finish setup in the web Console. To choose only an answer mode, start interactive `mindstone chat` from a TTY or run `mindstone config --section routing`.";
  }
  return `MindStone chat requires routing.mode to be mock, pi-session, or pi. Current mode is ${mode}.`;
}

async function ensureChatRoutingConfigured(argv: string[], loaded: ReturnType<typeof loadMindStoneConfig>): Promise<ReturnType<typeof loadMindStoneConfig>> {
  const config = loaded.config;
  if (!config) return loaded;
  const routingMode = config.routing?.mode ?? "placeholder";
  if (isChatRunnableRoutingMode(routingMode)) return loaded;
  if (routingMode !== "placeholder") return loaded;

  output.write([
    "MindStone chat needs an answer mode before it can start an interactive chat surface.",
    "Let's choose one now.",
    "",
  ].join("\n"));

  const prompter = makeTerminalPrompter();
  try {
    const discovery = await discoverPiModels();
    await runMindStoneConfigWizard(prompter, {
      configPath: optionValue(argv, "--config") ?? loaded.path,
      sections: ["routing"],
      showHeader: false,
      availableModels: discovery.models,
      availableProviders: discovery.providers,
      modelDiscoveryError: discovery.error,
      setupProviderAuth: (request) => setupProviderAuth(prompter, request),
    });
  } finally {
    prompter.close();
  }

  const nextLoaded = loadMindStoneConfig(loaded.path);
  if (nextLoaded.error) throw new Error(`Config error after chat setup: ${nextLoaded.error}`);
  return nextLoaded;
}

function resolveChatProvider(config: ReturnType<typeof loadMindStoneConfig>["config"]): MockMindStoneProvider | PiMindStoneProvider | PiSessionMindStoneProvider {
  const mode = config?.routing?.mode ?? "placeholder";
  const paths = pathsForAgent(DEFAULT_AGENT_ID);
  if (mode === "mock") return new MockMindStoneProvider(config?.routing?.mock);
  if (mode === "pi-session") {
    return new PiSessionMindStoneProvider({
      projectRoot: paths.root,
      agentDir: config?.routing?.pi?.agentDir ?? paths.piAgentDir,
      sessionDir: paths.piSessionDir,
      cwd: config?.workspace?.root,
      defaultModel: config?.routing?.defaultModel,
      contextManagement: config?.contextManagement,
      compaction: config?.routing?.pi?.compaction,
      resumeCap: config?.routing?.pi?.resumeCap,
      additionalExtensionPaths: config?.routing?.pi?.additionalExtensionPaths,
      additionalSkillPaths: config?.routing?.pi?.additionalSkillPaths,
      additionalPromptTemplatePaths: config?.routing?.pi?.additionalPromptTemplatePaths,
      additionalThemePaths: config?.routing?.pi?.additionalThemePaths,
      noExtensions: config?.routing?.pi?.noExtensions,
      noSkills: config?.routing?.pi?.noSkills,
      noPromptTemplates: config?.routing?.pi?.noPromptTemplates,
      noThemes: config?.routing?.pi?.noThemes,
      noContextFiles: config?.routing?.pi?.noContextFiles,
      // Data classification on (#324 PR 3): no discovered extensions or context files.
      ...classificationPiResourceOverrides(classificationPolicyFor(config)),
      builtinTools: config?.routing?.pi?.builtinTools,
      trustProjectResources: config?.routing?.pi?.trustProjectResources,
    });
  }
  if (mode === "pi") {
    return new PiMindStoneProvider({
      agentDir: config?.routing?.pi?.agentDir,
      defaultModel: config?.routing?.defaultModel,
    });
  }
  throw new Error(chatRoutingRequiredMessage(mode));
}

function resolveChatRunner(config: ReturnType<typeof loadMindStoneConfig>["config"], provider: MockMindStoneProvider | PiMindStoneProvider | PiSessionMindStoneProvider): AgentRunner | undefined {
  if (config?.routing?.mode !== "pi-session") return undefined;
  void provider;
  const paths = pathsForAgent(DEFAULT_AGENT_ID);
  return new PiSessionAgentRunner({
    projectRoot: paths.root,
    agentDir: config?.routing?.pi?.agentDir ?? paths.piAgentDir,
    sessionDir: paths.piSessionDir,
    cwd: config?.workspace?.root,
    defaultModel: config?.routing?.defaultModel,
    contextManagement: config?.contextManagement,
    compaction: config?.routing?.pi?.compaction,
    resumeCap: config?.routing?.pi?.resumeCap,
    additionalExtensionPaths: config?.routing?.pi?.additionalExtensionPaths,
    additionalSkillPaths: config?.routing?.pi?.additionalSkillPaths,
    additionalPromptTemplatePaths: config?.routing?.pi?.additionalPromptTemplatePaths,
    additionalThemePaths: config?.routing?.pi?.additionalThemePaths,
    noExtensions: config?.routing?.pi?.noExtensions,
    noSkills: config?.routing?.pi?.noSkills,
    noPromptTemplates: config?.routing?.pi?.noPromptTemplates,
    noThemes: config?.routing?.pi?.noThemes,
    noContextFiles: config?.routing?.pi?.noContextFiles,
    // Data classification on (#324 PR 3): no discovered extensions or context files.
    ...classificationPiResourceOverrides(classificationPolicyFor(config)),
    builtinTools: config?.routing?.pi?.builtinTools,
    trustProjectResources: config?.routing?.pi?.trustProjectResources,
  });
}

async function runOneChatTurn(params: {
  argv: string[];
  message: string;
  loaded: ReturnType<typeof loadMindStoneConfig>;
}): Promise<Awaited<ReturnType<typeof runMindStoneChatTurn>>> {
  const config = params.loaded.config;
  if (!config) throw new Error(`Config not found. Run mindstone onboard first. Expected: ${params.loaded.path}`);
  const mode = config.routing?.mode ?? "placeholder";
  if (!isChatRunnableRoutingMode(mode)) {
    throw new Error(chatRoutingRequiredMessage(mode));
  }
  const agentId = optionValue(params.argv, "--agent") ?? config.routing?.defaultAgentId ?? "default";
  const sessionKey = resolveConfiguredSessionKey(config, {
    agentId,
    substrate: "mindstone-cli",
    channel: "terminal",
    chatType: "direct",
    senderId: "local",
    explicitSessionKey: optionValue(params.argv, "--session"),
  });
  const metadata: Record<string, unknown> = {
    source: "mindstone-cli",
    method: "chat",
  };
  const modelOverride = optionValue(params.argv, "--model");
  if (modelOverride) metadata.model = modelOverride;
  const provider = resolveChatProvider(config);
  const runner = resolveChatRunner(config, provider);
  const model = resolveMindStoneChatModel({ config, agentId, routingMode: mode, metadata });
  return runMindStoneChatTurn({
    agentId,
    sessionKey,
    message: params.message,
    config,
    configPath: params.loaded.path,
    provider,
    model,
    runner,
    source: {
      substrate: "mindstone-cli",
      channel: "terminal",
      chatType: "direct",
      senderId: "local",
    },
    metadata,
    // The owner's terminal: a recorded proposal ends the reply with where to decide it (#298).
    approvalsNote: TERMINAL_APPROVALS_NOTE,
  });
}

const RESET_CONFIRMATION_PHRASE = "RESET MINDSTONE";

type PreservedRuntimeFile = {
  relativePath: string;
  body: Buffer;
};

function isPathInside(parent: string, child: string): boolean {
  const rel = relative(parent, child);
  return rel === "" || Boolean(rel) && !rel.startsWith("..") && !rel.startsWith("/");
}

function preserveRuntimeFiles(runtimeDir: string, relativePaths: string[]): PreservedRuntimeFile[] {
  const preserved: PreservedRuntimeFile[] = [];
  for (const relativePath of relativePaths) {
    const path = join(runtimeDir, relativePath);
    if (existsSync(path)) preserved.push({ relativePath, body: readFileSync(path) });
  }
  return preserved;
}

/**
 * Puts back the Pi files a reset kept, byte for byte. The runtime directory gets its usual mode, as init-runtime.sh
 * makes it. The Pi agent directory holds keys and sign-ins, so it is made at 0700 before any file goes back, whichever
 * files were kept. models.json goes back under its cross-process lock at 0600, as every models.json writer writes it
 * (#500). auth.json goes back at 0600, as Pi writes it, through a new file made at 0600 and renamed into place, so it
 * is never readable by others, even for a moment.
 */
function restoreRuntimeFiles(runtimeDir: string, files: PreservedRuntimeFile[]): void {
  if (files.length === 0) return;
  mkdirSync(runtimeDir, { recursive: true });
  for (const file of files) {
    const path = join(runtimeDir, file.relativePath);
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    if (file.relativePath === "pi-agent/models.json") {
      const restored = restoreIsolatedModelsFile(dirname(path), file.body);
      if (restored.error) throw new Error(`Could not put back ${path}: ${restored.error}`);
      continue;
    }
    writeFileAtomicSync(path, file.body, 0o600);
  }
}

async function runResetCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3];
  if (subcommand === "help" || subcommand === "--help" || subcommand === "-h") {
    output.write(
      [
        gold("🔶 MindStone reset"),
        "",
        "Usage:",
        "  mindstone reset [--dry-run] [--keep-pi-auth] [--confirm \"RESET MINDSTONE\"]",
        "",
        "Deletes the isolated local runtime directory for this MindStone-Agent root.",
        "By default this removes config, identity, user context, transcripts, memory index, Pi auth/models, and session state under .runtime.",
        "",
        "Safety:",
        `  Interactive reset requires typing exactly: ${RESET_CONFIRMATION_PHRASE}`,
        "  Runtime dir must be inside the configured project root unless --allow-outside-root is passed.",
      ].join("\n"),
    );
    output.write("\n");
    return;
  }

  const paths = pathsForAgent(DEFAULT_AGENT_ID);
  const root = resolve(paths.root);
  const runtimeDir = resolve(paths.runtimeDir);
  const dryRun = hasOption(argv, "--dry-run");
  const keepPiAuth = hasOption(argv, "--keep-pi-auth");
  const allowOutsideRoot = hasOption(argv, "--allow-outside-root");
  const confirmation = optionValue(argv, "--confirm");

  if (runtimeDir === root) throw new Error(`Refusing to reset because runtime dir equals root: ${runtimeDir}`);
  if (runtimeDir === "/") throw new Error("Refusing to reset filesystem root");
  if (!allowOutsideRoot && !isPathInside(root, runtimeDir)) {
    throw new Error(`Refusing to reset runtime outside project root: ${runtimeDir}\nRoot: ${root}\nPass --allow-outside-root only if you are certain.`);
  }

  const targets = [
    `root: ${root}`,
    `runtime dir: ${runtimeDir}`,
    `data dir: ${resolve(paths.dataDir)}`,
    `pi agent dir: ${resolve(paths.piAgentDir)}`,
    `pi session dir: ${resolve(paths.piSessionDir)}`,
  ];

  output.write(`${gold("🔶 MindStone runtime reset")}\n`);
  output.write(`${targets.join("\n")}\n`);
  output.write(`keep isolated Pi auth/models: ${keepPiAuth ? "yes" : "no"}\n`);

  if (!existsSync(runtimeDir)) {
    output.write("Runtime directory does not exist; nothing to reset.\n");
    return;
  }

  if (dryRun) {
    output.write("Dry run only. No files were deleted.\n");
    return;
  }

  if (confirmation !== RESET_CONFIRMATION_PHRASE) {
    if (!input.isTTY || !output.isTTY) {
      throw new Error(`Refusing non-interactive reset without --confirm "${RESET_CONFIRMATION_PHRASE}"`);
    }
    const rl = createInterface({ input, output });
    try {
      const typed = (await rl.question(`Type ${RESET_CONFIRMATION_PHRASE} to delete the runtime directory: `)).trim();
      if (typed !== RESET_CONFIRMATION_PHRASE) {
        output.write("Reset cancelled. Confirmation phrase did not match.\n");
        return;
      }
    } finally {
      rl.close();
    }
  }

  const preserved = keepPiAuth
    ? preserveRuntimeFiles(runtimeDir, ["pi-agent/auth.json", "pi-agent/models.json"])
    : [];
  rmSync(runtimeDir, { recursive: true, force: true });
  if (preserved.length) restoreRuntimeFiles(runtimeDir, preserved);

  output.write("MindStone runtime reset complete.\n");
  if (preserved.length) output.write(`Restored ${preserved.length} isolated Pi auth/model file(s).\n`);
  output.write("Next: mindstone onboard\n");
}

async function runChatCommand(argv: string[]): Promise<void> {
  const paths = pathsForAgent(DEFAULT_AGENT_ID);
  let loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
  if (loaded.error) throw new Error(`Config error: ${loaded.error}`);
  const once = optionValue(argv, "--once") ?? optionValue(argv, "--message");
  const json = hasOption(argv, "--json");

  if (once !== undefined) {
    const result = await runOneChatTurn({ argv, message: once, loaded });
    output.write(json ? `${JSON.stringify(result, null, 2)}\n` : `${result.assistantEntry.text ?? ""}\n`);
    return;
  }

  if (!input.isTTY || !output.isTTY) {
    throw new Error("Interactive chat requires a TTY. Use `mindstone chat --once \"message\"` for non-interactive use.");
  }

  loaded = await ensureChatRoutingConfigured(argv, loaded);
  const config = loaded.config;
  if (!config) throw new Error(`Config not found. Run mindstone onboard first. Expected: ${loaded.path}`);
  const routingMode = config.routing?.mode ?? "placeholder";
  if (!isChatRunnableRoutingMode(routingMode)) {
    throw new Error("MindStone chat is still in transcript-only setup mode. Choose a real model or mock model before opening interactive chat.");
  }

  output.write(`${gold("🔶 MindStone chat")} ${dim("(/exit to quit)")}\n`);
  const agentId = optionValue(argv, "--agent") ?? config.routing?.defaultAgentId ?? "default";
  const sessionKey = config
    ? resolveConfiguredSessionKey(config, {
        agentId,
        substrate: "mindstone-cli",
        channel: "terminal",
        chatType: "direct",
        senderId: "local",
        explicitSessionKey: optionValue(argv, "--session"),
      })
    : "agent:default:main";
  output.write(`${dim(`session: ${sessionKey}`)}\n\n`);

  const rl = createInterface({ input, output, prompt: `${gold("you")}> ` });
  try {
    rl.prompt();
    for await (const line of rl) {
      const message = line.trim();
      if (!message) {
        rl.prompt();
        continue;
      }
      if (message === "/exit" || message === "/quit") break;
      try {
        const result = await runOneChatTurn({ argv, message, loaded });
        output.write(`${gold("mindstone")}> ${result.assistantEntry.text ?? ""}\n`);
      } catch (error) {
        output.write(`${bold("error")}> ${error instanceof Error ? error.message : String(error)}\n`);
      }
      rl.prompt();
    }
  } finally {
    rl.close();
  }
}

function printChannels(json = false): void {
  const paths = runtimePathsFromEnv();
  const configPath = resolveConfigPath(process.env, paths);
  const loaded = loadMindStoneConfig(configPath);
  if (loaded.error) throw new Error(`Config error: ${loaded.error}`);
  const catalog = getMindStoneChannelCatalog(loaded.config);
  if (json) {
    output.write(`${JSON.stringify({ configPath, ...catalog }, null, 2)}\n`);
    return;
  }
  output.write(`${gold("🔶 MindStone channels")}\n\n`);
  output.write(`Config: ${configPath}\n`);
  output.write(formatMindStoneChannelCatalog(loaded.config));
  output.write("\n");
}

/**
 * What follows a connector's state in `mindstone status`: a retrying connector
 * (#486) says which attempt it is on and when it tries again, so a waiting
 * connector doesn't read like a broken one.
 */
function connectorStatusNote(runtime: { state: string; lastError?: string; retryAttempt?: number; nextRetryAt?: string }): string {
  if (runtime.state === "retrying") {
    const when = runtime.nextRetryAt ? `, next retry at ${runtime.nextRetryAt}` : "";
    return ` (attempt ${runtime.retryAttempt ?? "?"}${when}${runtime.lastError ? `: ${runtime.lastError}` : ""})`;
  }
  return runtime.lastError ? ` (${runtime.lastError})` : "";
}

function printStatus(json = false): void {
  const paths = pathsForAgent(DEFAULT_AGENT_ID);
  const configPath = resolveConfigPath();
  const loaded = loadMindStoneConfig(configPath);
  const handoff = getCurrentHandoffStatus(paths);
  const status = getMindStoneSystemStatus();
  if (json) {
    output.write(`${JSON.stringify(status, null, 2)}\n`);
    return;
  }
  output.write(`${gold("🔶 MindStone-Agent status")}\n\n`);
  output.write(
    [
      `Root: ${paths.root}`,
      `Runtime dir: ${paths.runtimeDir}`,
      `Pi agent dir: ${paths.piAgentDir}`,
      `Pi session dir: ${paths.piSessionDir}`,
      `Data dir: ${paths.dataDir}`,
      `Config: ${configPath}`,
      `Config exists: ${loaded.exists}`,
      loaded.error ? `Config error: ${loaded.error}` : undefined,
      `Current handoff: ${handoff.exists ? `${handoff.path} (${handoff.bytes} bytes)` : `none (${handoff.path})`}`,
      `Gateway: ${status.gateway.baseUrl}`,
      `Gateway auth mode: ${status.gateway.auth.mode}`,
      `Gateway auth source: ${status.gateway.auth.source}`,
      `Gateway models API enabled: ${status.gateway.http.modelsEnabled}`,
      `Gateway chat completions enabled: ${status.gateway.http.chatCompletionsEnabled}`,
      `Gateway responses enabled: ${status.gateway.http.responsesEnabled}`,
      `WebChat: ${status.webchat.url}`,
      `WebChat default session: ${status.webchat.defaultSessionKey}`,
      `WebChat source: ${status.webchat.source.substrate}/${status.webchat.source.channel}/${status.webchat.source.chatType}`,
      `WebChat API auth applies: ${status.webchat.apiAuthApplies}`,
      `Memory SQLite present: ${status.memory.sqlite.present}`,
      `Memory SQLite chunks: ${status.memory.sqlite.chunks} (${status.memory.sqlite.embeddedChunks} embedded)`,
      `Memory SQLite duplicate text chunks: ${status.memory.sqlite.duplicateTextChunks}`,
      `Memory SQLite backend: ${status.memory.sqlite.vectorBackend}`,
      status.memory.sqlite.bloat ? `Memory SQLite free bytes: ${status.memory.sqlite.bloat.estimatedFreeBytes}` : undefined,
      `Pi-session safety active: ${status.piSessionSafety.active}`,
      `Pi-session resume cap: ${status.piSessionSafety.resumeCap.enabled} (${status.piSessionSafety.resumeCap.maxEntries} entries, dropErrorTurns=${status.piSessionSafety.resumeCap.dropErrorTurns})`,
      `Pi-session compaction floor: ${status.piSessionSafety.compaction.reserveTokensFloor}`,
      `Pi-session safeguard fallback: ${status.piSessionSafety.compaction.safeguardFallback}`,
      `Personas: ${status.personas.count} discovered${status.personas.brokenCount ? ` (${status.personas.brokenCount} broken)` : ""} at ${status.personas.dir}`,
      `Persona active: ${status.personas.resolvedForDefaultSession ? `${status.personas.resolvedForDefaultSession.personaId} (${status.personas.resolvedForDefaultSession.reason})` : "none"}${status.personas.routeRules ? ` · ${status.personas.routeRules} route rule(s)` : ""}`,
      `Skills: ${status.skills.builtinCount} builtin · ${status.skills.installedCount} installed · ${status.skills.draftCount} draft${status.skills.brokenCount ? ` · ${status.skills.brokenCount} broken` : ""}`,
      `Knowledgebases: ${status.knowledgebases.count} (${status.knowledgebases.indexedCount} indexed, ${status.knowledgebases.entryCount} entries)${status.knowledgebases.brokenCount ? ` · ${status.knowledgebases.brokenCount} broken` : ""}`,
      ...(status.connectors.length
        ? status.connectors.map(
            (connector) =>
              `Connector ${connector.connectorId}: ${connector.runtime.state}${connectorStatusNote(connector.runtime)} · credential ${connector.credential.configured ? (connector.credential.present ? `present via ${connector.credential.source}` : `MISSING (${connector.credential.error})`) : "none"} · queue ${connector.queue.error ? `UNREADABLE (${connector.queue.error})` : `p${connector.queue.pending}/d${connector.queue.delivered}/x${connector.queue.dead}`}`,
          )
        : ["Connectors: none configured"]),
      loaded.config ? "" : undefined,
      loaded.config ? formatConfigSummary(loaded.config) : undefined,
    ]
      .filter((line) => line !== undefined)
      .join("\n"),
  );
  output.write("\n");
}

type GatewayManagedState = {
  pid?: number;
  running: boolean;
  dir: string;
  pidPath: string;
  logPath: string;
  scriptPath: string;
};

function gatewayStatePaths(): { dir: string; pidPath: string; logPath: string; scriptPath: string } {
  const paths = runtimePathsFromEnv();
  const dir = join(paths.dataDir, "gateway");
  return {
    dir,
    pidPath: join(dir, "gateway.pid"),
    logPath: join(dir, "gateway.log"),
    scriptPath: join(paths.root, "packages/mindstone-gateway/dist/main.js"),
  };
}

function readGatewayPid(pidPath: string): number | undefined {
  if (!existsSync(pidPath)) return undefined;
  const raw = readFileSync(pidPath, "utf-8").trim();
  const pid = Number.parseInt(raw, 10);
  return Number.isFinite(pid) && pid > 0 ? pid : undefined;
}

function isProcessRunning(pid: number | undefined): boolean {
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    return code === "EPERM";
  }
}

function getManagedGatewayState(): GatewayManagedState {
  const state = gatewayStatePaths();
  const pid = readGatewayPid(state.pidPath);
  const running = isProcessRunning(pid);
  if (pid && !running) {
    try { unlinkSync(state.pidPath); } catch { /* ignore stale cleanup */ }
  }
  return { ...state, pid: running ? pid : undefined, running };
}

async function waitForGatewayHealth(baseUrl: string, timeoutMs = 5000): Promise<{ ok: boolean; detail: string }> {
  const deadline = Date.now() + timeoutMs;
  let last: { ok: boolean; detail: string } = { ok: false, detail: "not checked" };
  while (Date.now() < deadline) {
    last = await probeGatewayHealth(baseUrl);
    if (last.ok) return last;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  return last;
}

async function probeGatewayHealth(baseUrl: string): Promise<{ ok: boolean; detail: string }> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 1500);
  try {
    const response = await fetch(`${baseUrl}/health`, { signal: controller.signal });
    if (!response.ok) return { ok: false, detail: `HTTP ${response.status}` };
    const body = await response.json() as { ok?: boolean; service?: string };
    return { ok: body.ok === true, detail: body.service ? `${body.service} ok=${body.ok === true}` : `ok=${body.ok === true}` };
  } catch (error) {
    return { ok: false, detail: error instanceof Error ? error.message : String(error) };
  } finally {
    clearTimeout(timer);
  }
}

function gatewayLaunchdPlist(params: { label: string; cliPath: string; root: string; runtimeDir: string; logPath: string }): string {
  const escape = (value: string) => value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/\"/g, "&quot;")
    .replace(/'/g, "&apos;");
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${escape(params.label)}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${escape(process.execPath)}</string>
    <string>${escape(params.cliPath)}</string>
    <string>gateway</string>
    <string>run</string>
  </array>
  <key>WorkingDirectory</key><string>${escape(params.root)}</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>${escape(params.logPath)}</string>
  <key>StandardErrorPath</key><string>${escape(params.logPath)}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>MINDSTONE_AGENT_ROOT</key><string>${escape(params.root)}</string>
    <key>MINDSTONE_AGENT_RUNTIME_DIR</key><string>${escape(params.runtimeDir)}</string>
    <key>MINDSTONE_AGENT_SUPERVISOR</key><string>launchd</string>
    <key>PI_SKIP_VERSION_CHECK</key><string>1</string>
    <key>PI_OFFLINE</key><string>1</string>
  </dict>
</dict>
</plist>
`;
}

function gatewayLaunchdPaths(): { label: string; plistPath: string } {
  return {
    label: "com.mindstone-agent.gateway",
    plistPath: join(homedir(), "Library", "LaunchAgents", "com.mindstone-agent.gateway.plist"),
  };
}

function runLaunchctl(args: string[], allowFailure = false): void {
  const result = spawnSync("launchctl", args, { stdio: allowFailure ? "ignore" : "inherit" });
  if (!allowFailure && result.status !== 0) throw new Error(`launchctl ${args.join(" ")} failed with status ${result.status}`);
}

function startManagedGateway(): GatewayManagedState {
  const state = getManagedGatewayState();
  if (state.running) return state;
  if (!existsSync(state.scriptPath)) {
    throw new Error(`Gateway is not built yet. Run: npm run build:mindstone\nMissing: ${state.scriptPath}`);
  }
  mkdirSync(state.dir, { recursive: true, mode: 0o700 });
  const logFd = openSync(state.logPath, "a", 0o600);
  try {
    const child = spawn(process.execPath, [state.scriptPath], {
      cwd: runtimePathsFromEnv().root,
      detached: true,
      // Declares who restarts it, so POST /admin/restart can (#90).
      env: { ...process.env, MINDSTONE_AGENT_SUPERVISOR: "managed" },
      stdio: ["ignore", logFd, logFd],
    });
    child.unref();
    writeFileSync(state.pidPath, `${child.pid}\n`, { encoding: "utf-8", mode: 0o600 });
    return { ...state, pid: child.pid, running: true };
  } finally {
    closeSync(logFd);
  }
}

/** How long `gateway stop` / `restart` waits before SIGKILL: the gateway's shutdown cap plus a second. */
export const GATEWAY_STOP_WAIT_MS = SHUTDOWN_CAP_MS + 1_000;

async function stopManagedGateway(options: { force?: boolean } = {}): Promise<GatewayManagedState> {
  const state = getManagedGatewayState();
  if (!state.pid || !state.running) return state;
  process.kill(state.pid, options.force ? "SIGKILL" : "SIGTERM");
  // The gateway's own shutdown cap plus a second: an orderly stop (connectors
  // posting their no-answer replies, in-flight work finishing) is never cut
  // short by this SIGKILL.
  const deadline = Date.now() + GATEWAY_STOP_WAIT_MS;
  while (Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 100));
    if (!isProcessRunning(state.pid)) break;
  }
  if (isProcessRunning(state.pid)) process.kill(state.pid, "SIGKILL");
  try { unlinkSync(state.pidPath); } catch { /* ignore */ }
  return getManagedGatewayState();
}

async function runGatewayCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "status";
  const json = hasOption(argv, "--json");
  const dryRun = hasOption(argv, "--dry-run");
  const paths = runtimePathsFromEnv();
  const configured = getMindStoneSystemStatus().gateway;
  const managed = getManagedGatewayState();

  if (subcommand === "help" || subcommand === "--help" || subcommand === "-h") {
    output.write([
      gold("🔶 MindStone gateway"),
      "",
      "Usage:",
      "  mindstone gateway status [--json]",
      "  mindstone gateway run",
      "  mindstone gateway start",
      "  mindstone gateway stop [--force]",
      "  mindstone gateway restart",
      "  mindstone gateway logs [--lines N]",
      "  mindstone gateway install [--dry-run]",
      "  mindstone gateway uninstall [--dry-run]",
      "",
      "Notes:",
      "  start/stop/restart manage a local background Gateway process using isolated runtime state.",
      "  install/uninstall manage a user launchd service on macOS.",
    ].join("\n"));
    output.write("\n");
    return;
  }

  if (subcommand === "status") {
    const live = await probeGatewayHealth(configured.baseUrl);
    // The last restart asked for from the Console (#90), as its helper recorded it.
    let lastRestart: { state?: string; at?: string; error?: string } | undefined;
    try {
      lastRestart = JSON.parse(readFileSync(join(managed.dir, "restart.json"), "utf-8")) as typeof lastRestart;
    } catch {
      lastRestart = undefined;
    }
    const payload = { configured, managed, live, ...(lastRestart ? { lastRestart } : {}) };
    if (json) {
      printJson(payload);
      return;
    }
    output.write(`${gold("🔶 MindStone Gateway status")}\n\n`);
    output.write([
      `Endpoint: ${configured.baseUrl}`,
      `Auth: ${configured.auth.mode} (${configured.auth.source})`,
      `Models API: ${configured.http.modelsEnabled}`,
      `Chat completions: ${configured.http.chatCompletionsEnabled}`,
      `Responses: ${configured.http.responsesEnabled}`,
      `Managed PID: ${managed.pid ?? "none"}`,
      `Managed running: ${managed.running}`,
      `PID file: ${managed.pidPath}`,
      `Log file: ${managed.logPath}`,
      `Live health: ${live.ok} (${live.detail})`,
      ...(lastRestart ? [`Last restart from the Console: ${lastRestart.state ?? "?"} at ${lastRestart.at ?? "?"}${lastRestart.error ? ` (${lastRestart.error})` : ""}`] : []),
    ].join("\n"));
    output.write("\n");
    return;
  }

  if (subcommand === "run") {
    if (!existsSync(managed.scriptPath)) throw new Error(`Gateway is not built yet. Run: npm run build:mindstone\nMissing: ${managed.scriptPath}`);
    const { startGateway, exitGatewayOnSignals } = await import("@mindstone-agent/gateway");
    const gateway = await startGateway();
    output.write(`MindStone-Agent Gateway listening at ${gateway.url}\n`);
    // The same capped shutdown as main.ts, so a Console restart exits 75 here too (#94 review).
    exitGatewayOnSignals(gateway);
    await new Promise(() => undefined);
    return;
  }

  if (subcommand === "start") {
    const next = startManagedGateway();
    const live = await waitForGatewayHealth(configured.baseUrl);
    output.write(`${gold(next.running ? "Gateway started" : "Gateway start requested")}\nPID: ${next.pid}\nLog: ${next.logPath}\nEndpoint: ${configured.baseUrl}\nLive health: ${live.ok} (${live.detail})\n`);
    return;
  }

  if (subcommand === "stop") {
    const before = getManagedGatewayState();
    await stopManagedGateway({ force: hasOption(argv, "--force") });
    output.write(before.running ? `${gold("Gateway stopped")}\nPID: ${before.pid}\n` : "Gateway is not running.\n");
    return;
  }

  if (subcommand === "restart") {
    await stopManagedGateway({ force: hasOption(argv, "--force") });
    const next = startManagedGateway();
    const live = await waitForGatewayHealth(configured.baseUrl);
    output.write(`${gold("Gateway restarted")}\nPID: ${next.pid}\nLog: ${next.logPath}\nEndpoint: ${configured.baseUrl}\nLive health: ${live.ok} (${live.detail})\n`);
    return;
  }

  if (subcommand === "logs") {
    const lines = Number.parseInt(optionValue(argv, "--lines") ?? "80", 10);
    if (!existsSync(managed.logPath)) {
      output.write(`No Gateway log file yet: ${managed.logPath}\n`);
      return;
    }
    const text = readFileSync(managed.logPath, "utf-8");
    output.write(text.split(/\r?\n/).slice(-Math.max(1, lines)).join("\n"));
    output.write("\n");
    return;
  }

  if (subcommand === "install") {
    const launchd = gatewayLaunchdPaths();
    const cliPath = join(paths.root, "packages/mindstone-cli/bin/mindstone.js");
    const plist = gatewayLaunchdPlist({ label: launchd.label, cliPath, root: paths.root, runtimeDir: paths.runtimeDir, logPath: managed.logPath });
    if (process.platform !== "darwin") throw new Error("Gateway service install currently supports macOS launchd only. Use `mindstone gateway start` for managed background mode.");
    if (dryRun) {
      output.write(`${gold("Gateway launchd install dry run")}\nPlist: ${launchd.plistPath}\nLabel: ${launchd.label}\n`);
      return;
    }
    mkdirSync(dirname(launchd.plistPath), { recursive: true, mode: 0o700 });
    mkdirSync(managed.dir, { recursive: true, mode: 0o700 });
    writeFileSync(launchd.plistPath, plist, { encoding: "utf-8", mode: 0o600 });
    const uid = process.getuid?.();
    if (uid === undefined) throw new Error("Cannot install launchd service: process uid unavailable.");
    runLaunchctl(["bootout", `gui/${uid}`, launchd.plistPath], true);
    runLaunchctl(["bootstrap", `gui/${uid}`, launchd.plistPath]);
    runLaunchctl(["enable", `gui/${uid}/${launchd.label}`], true);
    runLaunchctl(["kickstart", "-k", `gui/${uid}/${launchd.label}`], true);
    output.write(`${gold("Gateway service installed")}\nLabel: ${launchd.label}\nPlist: ${launchd.plistPath}\nLog: ${managed.logPath}\n`);
    return;
  }

  if (subcommand === "uninstall") {
    const launchd = gatewayLaunchdPaths();
    if (process.platform !== "darwin") throw new Error("Gateway service uninstall currently supports macOS launchd only.");
    if (dryRun) {
      output.write(`${gold("Gateway launchd uninstall dry run")}\nPlist: ${launchd.plistPath}\nLabel: ${launchd.label}\n`);
      return;
    }
    const uid = process.getuid?.();
    if (uid === undefined) throw new Error("Cannot uninstall launchd service: process uid unavailable.");
    runLaunchctl(["bootout", `gui/${uid}`, launchd.plistPath], true);
    if (existsSync(launchd.plistPath)) unlinkSync(launchd.plistPath);
    output.write(`${gold("Gateway service uninstalled")}\nLabel: ${launchd.label}\nPlist: ${launchd.plistPath}\n`);
    return;
  }

  throw new Error(`Unknown gateway command: ${subcommand}`);
}

function severityIcon(severity: MindStoneDoctorReport["checks"][number]["severity"]): string {
  if (severity === "pass") return "✓";
  if (severity === "warn") return "!";
  if (severity === "fail") return "✗";
  return "i";
}

function printDoctor(report: MindStoneDoctorReport): void {
  output.write(`${gold("🔶 MindStone-Agent doctor")}\n\n`);
  for (const check of report.checks) {
    const icon = severityIcon(check.severity);
    const title = check.severity === "fail" ? bold(check.title) : check.title;
    output.write(`${icon} [${check.severity}] ${check.id}: ${title}`);
    if (check.detail) output.write(`\n    ${dim(check.detail)}`);
    output.write("\n");
  }
  output.write("\n");
  output.write(
    [
      `Summary: ${report.summary.pass} pass, ${report.summary.warn} warn, ${report.summary.fail} fail, ${report.summary.info} info`,
      `Result: ${report.ok ? "ok" : "failed"}`,
    ].join("\n"),
  );
  output.write("\n");
}

function parseIntegrationBuilderKind(value: string | undefined): IntegrationBuilderKind | undefined {
  if (!value) return undefined;
  if (value === "api" || value === "webhook" || value === "channel" || value === "tool" || value === "automation" || value === "unknown") return value;
  throw new Error(`Invalid integration kind: ${value}`);
}

async function runSkillCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "list";
  const json = hasOption(argv, "--json");
  const skillPaths = runtimePathsFromEnv();
  const loadedSkillConfig = loadMindStoneConfig(resolveConfigPath(process.env, skillPaths));
  if (loadedSkillConfig.error) throw new Error(`Config error: ${loadedSkillConfig.error}`);
  const skillConfig = loadedSkillConfig.config ?? {};
  const skillsDir = skillsDirFromConfig(skillConfig, skillPaths);

  if (subcommand === "list") {
    // Disabled installed skills (#287) are marked; a list that can't be read counts all of them.
    const disabledList = readDisabledMindStoneSkills(skillsDir);
    const isDisabled = (id: string) => !disabledList.ok || disabledList.ids.has(id);
    // Off by default (#462): installed, on only with a persona or workflow step that lists it, or once enabled.
    const isOffByDefault = (id: string) => disabledList.ok && disabledList.offByDefault.has(id) && !disabledList.ids.has(id);
    const skills = discoverMindStoneSkills(skillsDir).map((skill) =>
      skill.source === "installed" && isDisabled(skill.id) ? { ...skill, disabled: true } : skill.source === "installed" && isOffByDefault(skill.id) ? { ...skill, offByDefault: true } : skill,
    );
    if (json) {
      output.write(`${JSON.stringify({ skillsDir, skills }, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶 MindStone skills")} ${dim(`(${skillsDir})`)}\n\n`);
    for (const skill of skills) {
      const marker =
        skill.source === "draft" ? gold(" ○ draft: install to approve") : skill.source === "builtin" ? dim(" · builtin") : "disabled" in skill ? dim(" ● installed, disabled (not loaded)") : "offByDefault" in skill ? dim(" ● installed, off by default (on with a persona that lists it, or once enabled)") : gold(" ● installed");
      const detail = skill.error ? `broken: ${skill.error}` : skill.description ?? "";
      // Installed skills can predate the proposal checks: what they carry is shown, never acted on (#146 review).
      output.write(`${bold(printable(skill.id))}${skill.version ? ` v${printable(skill.version)}` : ""}${marker}\n`);
      output.write(`${dim(`  ${printable(detail)}`)}\n\n`);
    }
    return;
  }

  if (subcommand === "build") {
    // A skill with files (#403): read from a folder, through the one guard (core skills/code.ts).
    const fromDir = optionValue(argv, "--from-dir");
    if (fromDir === undefined && hasOption(argv, "--from-dir")) throw new Error("Usage: mindstone skill build --from-dir <folder> [--id ID] [--label TEXT] [--description TEXT] [--force]");
    if (fromDir !== undefined && (optionValue(argv, "--from-builtin") !== undefined || optionValue(argv, "--skill-md") !== undefined)) {
      throw new Error("--from-dir takes SKILL.md and the files from the folder: don't combine it with --from-builtin or --skill-md");
    }
    // The flags are applied inside readSkillSourceDir, so the admin API's text checks (in code.ts) see the final values.
    const flags = {
      id: optionValue(argv, "--id"),
      label: optionValue(argv, "--label"),
      description: optionValue(argv, "--description"),
      goal: optionValue(argv, "--goal"),
      whenToUse: optionValues(argv, "--when").length ? optionValues(argv, "--when") : undefined,
      outputs: optionValues(argv, "--output").length ? optionValues(argv, "--output") : undefined,
      safetyNotes: optionValues(argv, "--safety").length ? optionValues(argv, "--safety") : undefined,
    };
    const overrides = Object.fromEntries(Object.entries(flags).filter(([, value]) => value !== undefined));
    const source = fromDir !== undefined ? readSkillSourceDir(fromDir, { overrides }) : undefined;
    if (source && !source.ok) throw new Error(`the skill folder was refused: ${source.error}`);
    const meta = source?.ok ? source.meta : flags;
    const result = buildMindStoneSkillDraft({
      skillsDir,
      fromBuiltin: optionValue(argv, "--from-builtin"),
      id: meta.id,
      label: meta.label,
      description: meta.description,
      goal: meta.goal,
      whenToUse: meta.whenToUse ?? [],
      outputs: meta.outputs ?? [],
      safetyNotes: meta.safetyNotes ?? [],
      skillMarkdown: source?.ok ? source.skillMarkdown : optionValue(argv, "--skill-md"),
      ...(source?.ok ? { files: source.files, version: source.meta.version } : {}),
      force: hasOption(argv, "--force"),
      now: new Date().toISOString(),
    });
    if (!result.ok) throw new Error(result.error);
    if (json) {
      output.write(`${JSON.stringify(result, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} Drafted skill ${bold(result.skillId)} at ${result.dir}\n`);
    if (result.artifact.files?.length) {
      output.write(`${dim(`  ${describeSkillFiles(result.artifact.files)}: review them at ${result.dir}/files before install (mindstone skill files ${result.skillId} --draft lists them)`)}\n`);
    }
    output.write(`${dim(`  Draft is NOT active. Approve it with: mindstone skill install ${result.skillId}`)}\n`);
    return;
  }

  if (subcommand === "files") {
    const skillId = argv[4];
    if (!skillId || skillId.startsWith("--")) throw new Error("Usage: mindstone skill files <skill-id> [--draft] [--json]");
    const draft = hasOption(argv, "--draft");
    const loaded = draft ? loadMindStoneSkillArtifact(skillDraftsDir(skillsDir), skillId, "draft") : loadMindStoneSkillArtifact(skillsDir, skillId, "installed");
    if (!loaded.ok) throw new Error(loaded.error);
    const files = loaded.skill.artifact.files ?? [];
    if (json) {
      output.write(`${JSON.stringify({ id: skillId, source: loaded.skill.source, dir: loaded.skill.dir, files }, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} ${bold(printable(skillId))} (${loaded.skill.source}): ${describeSkillFiles(files)}${files.length ? ` in ${loaded.skill.dir}/files` : ""}\n`);
    for (const entry of files) output.write(`  ${entry.sha256}  ${String(entry.size).padStart(8)}  ${entry.path}\n`);
    return;
  }

  if (subcommand === "install") {
    const skillId = argv[4];
    if (!skillId || skillId.startsWith("--")) throw new Error("Usage: mindstone skill install <skill-id> [--force]");
    const result = installMindStoneSkill(skillsDir, skillId, { force: hasOption(argv, "--force") });
    if (!result.ok) throw new Error(result.error);
    // In the admin audit log, as the admin API records it (#462): the Skills page reads installs and uninstalls there.
    if (!appendSkillAuditEvent(skillPaths.dataDir, { userId: "cli", via: "cli", action: "skill_installed", skill: result.skillId, ...(result.fileCount ? { fileCount: result.fileCount, fileBytes: result.fileBytes } : {}) })) {
      process.stderr.write("mindstone: the install wasn't written to the admin audit log\n");
    }
    if (json) {
      output.write(`${JSON.stringify(result, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} Installed skill ${bold(result.skillId)} at ${result.dir}${result.fileCount ? ` (${result.fileCount} file${result.fileCount === 1 ? "" : "s"}, ${result.fileBytes} bytes)` : ""}\n`);
    // What was installed, file by file (#403): path, size and sha256.
    for (const entry of result.files) output.write(`  ${entry.sha256}  ${String(entry.size).padStart(8)}  ${entry.path}\n`);
    return;
  }

  if (subcommand === "uninstall") {
    const skillId = argv[4];
    if (!skillId || skillId.startsWith("--")) throw new Error("Usage: mindstone skill uninstall <skill-id>");
    const result = uninstallMindStoneSkill(skillsDir, skillId);
    if (!result.ok) throw new Error(result.error);
    // In the admin audit log (#462): an uninstalled default built-in is then never installed again at a gateway start.
    if (!appendSkillAuditEvent(skillPaths.dataDir, { userId: "cli", via: "cli", action: "skill_uninstalled", skill: result.skillId })) {
      process.stderr.write("mindstone: the uninstall wasn't written to the admin audit log\n");
    }
    if (json) {
      output.write(`${JSON.stringify(result, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} Uninstalled skill ${bold(result.skillId)}. The agent no longer reads it from its next turn.\n`);
    return;
  }

  if (subcommand === "status") {
    const skills = discoverMindStoneSkills(skillsDir);
    const broken = skills.filter((skill) => skill.error);
    const counts = {
      builtin: skills.filter((skill) => skill.source === "builtin" && !skill.error).length,
      installed: skills.filter((skill) => skill.source === "installed" && !skill.error).length,
      draft: skills.filter((skill) => skill.source === "draft" && !skill.error).length,
    };
    const sessionKey = resolveConfiguredSessionKey(skillConfig, { agentId: skillConfig.routing?.defaultAgentId ?? "default" });
    const personaResolution = resolveMindStonePersona({ config: skillConfig, agentId: skillConfig.routing?.defaultAgentId ?? "default", sessionKey });
    let personaRefs: { personaId: string; skills: Array<{ id: string; status: string }>; knowledgebases: Array<{ id: string; status: string }> } | undefined;
    if (personaResolution) {
      const persona = loadMindStonePersona(personasDirFromConfig(skillConfig, skillPaths), personaResolution.personaId);
      if (persona.ok) {
        const kbIds = new Set(
          discoverMindStoneKnowledgebases(knowledgebasesDirFromConfig(skillConfig, skillPaths))
            .filter((kb) => !kb.error)
            .map((kb) => kb.id),
        );
        personaRefs = {
          personaId: personaResolution.personaId,
          skills: resolveSkillRefs(persona.persona.skills, skillsDir),
          knowledgebases: persona.persona.knowledgebases.map((id) => ({ id, status: kbIds.has(id) ? "present" : "missing" })),
        };
      }
    }
    if (json) {
      output.write(`${JSON.stringify({ skillsDir, counts, broken, personaRefs }, null, 2)}\n`);
      return;
    }
    output.write(
      [
        `${gold("🔶")} Skill status`,
        `  skills dir: ${skillsDir}`,
        `  builtin: ${counts.builtin} · installed: ${counts.installed} · drafts (pending approval): ${counts.draft}`,
        ...(broken.length ? [`  ${bold("broken:")} ${broken.map((skill) => `${skill.id} (${skill.error})`).join(", ")}`] : []),
        ...(personaRefs
          ? [
              `  active persona ${personaRefs.personaId} refs:`,
              ...personaRefs.skills.map((ref) => `    skill ${ref.id}: ${ref.status}`),
              ...personaRefs.knowledgebases.map((ref) => `    kb ${ref.id}: ${ref.status}`),
            ]
          : []),
      ].join("\n"),
    );
    output.write("\n");
    return;
  }

  if (subcommand === "load") {
    const skillId = argv[4];
    if (!skillId || skillId.startsWith("--")) throw new Error("Usage: mindstone skill load <skill-id>");
    const result = loadMindStoneSkill(skillsDir, skillId);
    if (!result.ok) throw new Error(result.error);
    if (json) {
      output.write(`${JSON.stringify({ artifact: result.skill.artifact, source: result.skill.source, dir: result.skill.dir }, null, 2)}\n`);
      return;
    }
    output.write(result.skill.skillMarkdown ?? "");
    output.write("\n");
    return;
  }

  if (subcommand !== "integration-builder") throw new Error(`Unknown skill subcommand: ${subcommand} (expected list | build | files <id> | install <id> | uninstall <id> | status | load <id> | integration-builder)`);

  if (hasOption(argv, "--emit-skill-md")) {
    output.write(formatIntegrationBuilderSkillMarkdown());
    output.write("\n");
    return;
  }

  const brief = buildIntegrationBuilderBrief({
    name: optionValue(argv, "--name"),
    kind: parseIntegrationBuilderKind(optionValue(argv, "--kind")),
    goal: optionValue(argv, "--goal"),
    auth: optionValue(argv, "--auth"),
    surface: optionValue(argv, "--surface"),
    constraints: optionValues(argv, "--constraint"),
  });
  if (json) {
    output.write(`${JSON.stringify(brief, null, 2)}\n`);
    return;
  }
  output.write(brief.markdown);
}

/**
 * `--persona <id>` points a kb command at that persona's private knowledge
 * bases (#125). The id must be one folder name, and the persona must exist.
 * The flag and its value are taken out of argv, so the positional arguments
 * stay where each subcommand reads them.
 */
function personaKbDir(argv: string[], config: MindStoneConfig, paths: MindStoneRuntimePaths): { argv: string[]; kbDir?: string; personaId?: string } {
  const at = argv.indexOf("--persona");
  if (at === -1) return { argv };
  const personaId = argv[at + 1];
  if (!isSafeComponentId(personaId)) throw new Error("Usage: --persona <persona-id> (letters, digits, '.', '_' and '-')");
  const personasDir = personasDirFromConfig(config, paths);
  const persona = loadMindStonePersona(personasDir, personaId);
  if (!persona.ok) throw new Error(`Persona "${personaId}" not found: ${persona.error}`);
  if (!isRealDirectory(persona.persona.dir)) {
    throw new Error(`Persona "${personaId}" is a link to another folder; a link there is not used for its knowledge bases`);
  }
  const kbDir = readablePersonaKnowledgebasesDir(persona.persona.dir);
  if (!kbDir) {
    throw new Error(`Persona "${personaId}" has no knowledge bases folder at ${personaKnowledgebasesDir(persona.persona.dir)} (a link there is not used)`);
  }
  const rest = [...argv.slice(0, at), ...argv.slice(at + 2)];
  return { argv: rest, kbDir, personaId };
}

/** A KB's vectors in one line (#125 §5): used for recall by meaning, or why not. */
function kbVectorsLine(vectors: {
  state: string;
  reason?: string;
  provider?: string;
  model?: string;
  dimension?: number;
  count?: number;
  reembed?: { failures: number; nextAttemptAt?: string; gaveUp?: true; reason?: string };
}): string {
  const made = vectors.provider ? ` (${vectors.provider}:${vectors.model}, ${vectors.dimension} dimensions${vectors.count !== undefined ? `, ${vectors.count} entries` : ""})` : "";
  if (vectors.state === "ready") return `vectors: ready${made}; recall ranks this KB by meaning`;
  // A KB the gateway is still trying to embed again says when, and why the last try failed (#158 review).
  const retry = vectors.reembed && !vectors.reembed.gaveUp && vectors.reembed.nextAttemptAt
    ? `; the gateway tries again after ${vectors.reembed.nextAttemptAt} (${vectors.reembed.failures} counted failure(s)${vectors.reembed.reason ? `; last: ${vectors.reembed.reason}` : ""})`
    : "";
  return `vectors: ${vectors.state}${made}: ${vectors.reason ?? "unknown"}${retry}; recall uses word match`;
}

async function runKbCommand(rawArgv: string[]): Promise<void> {
  const paths = runtimePathsFromEnv();
  const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
  if (loaded.error) throw new Error(`Config error: ${loaded.error}`);
  const config = loaded.config ?? {};
  const scoped = personaKbDir(rawArgv, config, paths);
  const argv = scoped.argv;
  const sub = argv[3] && !argv[3].startsWith("--") ? argv[3] : "list";
  const json = hasOption(argv, "--json");
  const kbDir = scoped.kbDir ?? knowledgebasesDirFromConfig(config, paths);
  // A private KB id is one folder name under the persona's folder.
  const kbArg = argv[4];
  if (scoped.personaId && kbArg && !kbArg.startsWith("--")) {
    if (!isSafeComponentId(kbArg)) throw new Error(`Not a knowledge base id: ${kbArg}`);
    const linkError = privateKnowledgebaseLinkError(kbDir, kbArg);
    if (linkError) throw new Error(linkError);
  }

  if (sub === "list") {
    const kbs = discoverMindStoneKnowledgebases(kbDir);
    if (json) {
      output.write(`${JSON.stringify({ knowledgebasesDir: kbDir, knowledgebases: kbs }, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶 MindStone knowledgebases")} ${dim(`(${kbDir})`)}\n\n`);
    if (kbs.length === 0) {
      output.write(`${dim("  (none — create knowledgebases/<id>/kb.json + sources/*.md under the knowledgebases dir)")}\n`);
      return;
    }
    for (const kb of kbs) {
      const detail = kb.error
        ? `broken: ${kb.error}`
        : `${kb.description ?? ""} · sources=${kb.sourceCount} entries=${kb.entryCount} ${kb.indexed ? "indexed" : "NOT indexed (run: mindstone kb ingest)"}`;
      output.write(`${bold(kb.id)}${kb.version ? ` v${kb.version}` : ""}\n${dim(`  ${detail.trim()}`)}\n\n`);
    }
    return;
  }

  if (sub === "ingest") {
    const kbId = argv[4];
    if (!kbId || kbId.startsWith("--")) throw new Error("Usage: mindstone kb ingest <kb-id> [--embed-timeout <seconds>]");
    // --embed-timeout <seconds> or --embed-timeout=<seconds>: a whole number, 1 to 86400.
    const isEmbedTimeout = (arg: string) => arg === "--embed-timeout" || arg.startsWith("--embed-timeout=");
    if (argv.filter(isEmbedTimeout).length > 1) throw new Error("--embed-timeout takes a whole number of seconds, 1 to 86400, given once");
    const embedTimeoutAt = argv.findIndex(isEmbedTimeout);
    const embedTimeoutRaw = embedTimeoutAt < 0 ? undefined
      : argv[embedTimeoutAt].includes("=") ? argv[embedTimeoutAt].slice("--embed-timeout=".length) : (argv[embedTimeoutAt + 1] ?? "");
    const embedTimeoutSeconds = embedTimeoutRaw === undefined ? undefined : Number(embedTimeoutRaw);
    if (embedTimeoutRaw !== undefined && !(/^\d+$/.test(embedTimeoutRaw) && embedTimeoutSeconds! >= 1 && embedTimeoutSeconds! <= 86_400)) {
      throw new Error("--embed-timeout takes a whole number of seconds, 1 to 86400");
    }
    // A persona's private KB: its URLs came through the admin API, so they get
    // the gateway's host checks and limits (#142 review).
    const result = await ingestMindStoneKnowledgebase(kbDir, kbId, {
      now: new Date().toISOString(),
      noLinks: Boolean(scoped.personaId),
      ...(scoped.personaId ? { privateKbUrls: {} } : {}),
      // Each entry embedded with the install's embedder (#125 §5), a request at a time given longer than a query's.
      embedder: createMemoryEmbeddingProvider(config, process.env, { timeoutMs: KB_EMBED_LIMITS.requestTimeoutMs }),
      ...(embedTimeoutSeconds ? { embedTimeoutMs: embedTimeoutSeconds * 1000 } : {}),
    });
    if (!result.ok) throw new Error(result.error);
    if (json) {
      output.write(`${JSON.stringify(result, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} Ingested ${bold(kbId)}: ${result.entryCount} entries from ${result.sourceCount} source(s) → ${result.indexPath}\n`);
    output.write(`${dim(`  ${kbVectorsLine(result.vectors)}`)}\n`);
    return;
  }

  if (sub === "search") {
    const kbId = argv[4];
    const query = argv[5];
    if (!kbId || kbId.startsWith("--") || !query || query.startsWith("--")) throw new Error('Usage: mindstone kb search <kb-id> "<query>" [--limit N]');
    const limitRaw = optionValue(argv, "--limit");
    const result = searchMindStoneKnowledgebase(kbDir, kbId, query, { limit: limitRaw ? Number(limitRaw) : undefined });
    if (!result.ok) throw new Error(result.error);
    if (json) {
      output.write(`${JSON.stringify(result, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} KB ${bold(kbId)} search: "${query}" — ${result.hits.length} hit(s)\n\n`);
    for (const [index, hit] of result.hits.entries()) {
      output.write(`${index + 1}. ${bold(hit.entry.citation)} ${dim(`(score ${hit.score.toFixed(2)})`)}\n`);
      output.write(`${dim(`   ${hit.entry.summary}`)}\n\n`);
    }
    return;
  }

  if (sub === "status") {
    const kbId = argv[4] && !argv[4].startsWith("--") ? argv[4] : undefined;
    if (kbId) {
      // Only which embedder: its address and key stay out of the status.
      const resolved = resolveMemoryEmbeddingProviderConfig(config);
      const embedder = resolved ? { id: resolved.id, model: resolved.model } : undefined;
      const status = mindStoneKbStatus(kbDir, kbId, { embedder, noLinks: Boolean(scoped.personaId) });
      if ("error" in status) throw new Error(status.error);
      if (json) {
        output.write(`${JSON.stringify(status, null, 2)}\n`);
        return;
      }
      output.write(
        [
          `${gold("🔶")} KB status: ${bold(kbId)}`,
          `  dir: ${status.dir}`,
          `  indexed: ${status.indexed}${status.ingestedAt ? ` (ingested ${status.ingestedAt})` : ""}`,
          `  entries: ${status.entryCount} · sources: ${status.sourceCount} · needing attention: ${status.staleCount}`,
          `  ${kbVectorsLine(status.vectors)}`,
          ...status.sources.map((source) => `    ${source.sourcePath}: ${source.state} (${source.entryCount} entries)`),
        ].join("\n"),
      );
      output.write("\n");
      return;
    }
    const kbs = discoverMindStoneKnowledgebases(kbDir);
    if (json) {
      output.write(`${JSON.stringify({ knowledgebasesDir: kbDir, knowledgebases: kbs }, null, 2)}\n`);
      return;
    }
    output.write(`${gold("🔶")} Knowledgebase status (${kbs.length} at ${kbDir})\n`);
    for (const kb of kbs) {
      output.write(`  ${bold(kb.id)}: ${kb.error ? `broken — ${kb.error}` : `${kb.indexed ? "indexed" : "not indexed"} · sources=${kb.sourceCount} entries=${kb.entryCount}`}\n`);
    }
    return;
  }

  throw new Error(`Unknown kb subcommand: ${sub} (expected list | ingest <id> | search <id> <query> | status [id])`);
}

const CONFIG_SECTION_VALUES: MindStoneConfigWizardSection[] = ["all", "workspace", "gateway", "routing", "context", "memory", "identity", "channels", "multiUser"];

function parseConfigWizardSection(value: string): MindStoneConfigWizardSection {
  if ((CONFIG_SECTION_VALUES as string[]).includes(value)) return value as MindStoneConfigWizardSection;
  throw new Error(`Invalid config section: ${value}. Expected one of: ${CONFIG_SECTION_VALUES.join(", ")}`);
}

function parseConfigWizardSections(argv: string[]): MindStoneConfigWizardSection[] | undefined {
  const sections = [
    ...optionValues(argv, "--section"),
    ...optionValues(argv, "-s"),
    ...optionValues(argv, "--sections").flatMap((value) => value.split(",")),
  ]
    .map((value) => value.trim())
    .filter(Boolean)
    .map(parseConfigWizardSection);
  return sections.length ? sections : undefined;
}

/**
 * `mindstone config --section multiUser` (#555): Users' agents on or off, and the cap, through core's
 * applyUsersAgentsChange (the same checks, migration and audit as the Console's switch, with source "cli"). With
 * --users-agents or --max-agents-per-user it runs without prompts and needs --yes; with neither it asks. --dry-run
 * plans only: it says what would change, or why it is refused, and writes nothing (no migration either). The CLI can't
 * see the Console's private key: turning on needs a usable Console key configured on the gateway, and nothing here (nor
 * the doctor) can show that it is the Console's. That is proven only when a request the Console signs verifies.
 * Turning off and the cap need no key, so an install whose Console can't sign can always be turned off here.
 */
async function runUsersAgentsConfig(argv: string[]): Promise<void> {
  const json = hasOption(argv, "--json");
  const sections = parseConfigWizardSections(argv) ?? [];
  const print = (lines: string[]) => { for (const line of lines) console.log(line); };
  const fail = (code: string, text: string): void => {
    if (json) console.log(JSON.stringify({ ok: false, code, error: text }));
    else console.error(text);
    process.exitCode = 1;
  };
  if (sections.some((section) => section !== "multiUser")) return fail("invalid_section", "multiUser is set on its own: run mindstone config --section multiUser with no other section.");
  const paths = runtimePathsFromEnv();
  const configPath = resolve(optionValue(argv, "--config") ?? resolveConfigPath(process.env, paths));
  const loaded = loadMindStoneConfig(configPath);
  if (loaded.error) return fail("config_unreadable", `Cannot load MindStone config at ${configPath}: ${loaded.error}`);
  // Never a new config file: a missing path (a typo in --config or MINDSTONE_AGENT_CONFIG) is refused.
  if (!loaded.exists) return fail("config_missing", `There is no MindStone config at ${configPath}. Nothing was written. Check the path, or run mindstone onboard first.`);
  const current = usersAgentsState(loaded.config);
  const dryRun = hasOption(argv, "--dry-run");
  const switchFlag = optionValue(argv, "--users-agents");
  const capFlag = optionValue(argv, "--max-agents-per-user");
  const change: UsersAgentsChange = {};
  if (switchFlag !== undefined || capFlag !== undefined) {
    if (switchFlag !== undefined) {
      if (switchFlag !== "on" && switchFlag !== "off") return fail("invalid_body", "--users-agents takes on or off.");
      change.enabled = switchFlag === "on";
    }
    // The number as typed: the config validator decides (a whole number from 1 to 1000), so "2.5" and "x" are refused.
    if (capFlag !== undefined) change.maxAgentsPerUser = /^-?\d+(\.\d+)?$/.test(capFlag.trim()) ? Number(capFlag.trim()) : capFlag;
    if (!hasOption(argv, "--yes") && !dryRun) {
      if (!json) print([...(change.enabled === true ? USERS_AGENTS_TEXT.turnOn : change.enabled === false ? USERS_AGENTS_TEXT.turnOff : [])]);
      return fail("confirm_needed", "Nothing was changed: add --yes to apply.");
    }
  } else {
    const prompter = makeTerminalPrompter();
    try {
      await prompter.note(`Users' agents are ${current.enabled ? "on" : "off"}; each person may create up to ${current.maxAgentsPerUser} agents.`, "Users' agents");
      const choice = await prompter.select({ message: "Users' agents", options: [{ value: "on", label: "On" }, { value: "off", label: "Off" }], initialValue: current.enabled ? "on" : "off" });
      const cap = await prompter.text({ message: `Agents each person may create (1 to ${USERS_AGENTS_CAP_LIMIT})`, initialValue: String(current.maxAgentsPerUser) });
      change.enabled = choice === "on";
      if (cap.trim() !== String(current.maxAgentsPerUser)) change.maxAgentsPerUser = /^-?\d+(\.\d+)?$/.test(cap.trim()) ? Number(cap.trim()) : cap;
      if (change.enabled !== current.enabled) await prompter.note((change.enabled ? USERS_AGENTS_TEXT.turnOn : USERS_AGENTS_TEXT.turnOff).join("\n"), "What changes");
      if (!(await prompter.confirm({ message: "Apply this?", initialValue: true }))) {
        await prompter.outro?.("Nothing was changed.");
        return;
      }
    } finally {
      prompter.close();
    }
  }
  if (dryRun) {
    // Plans only: nothing is written and no migration runs.
    const plan = planUsersAgentsChange(loaded.config, change, { source: "cli", env: process.env }, paths.dataDir);
    if (!plan.ok) return fail(plan.code, plan.text);
    if (json) {
      console.log(JSON.stringify({ ok: true, dryRun: true, ...plan.after, actions: plan.actions, migrate: plan.migrate, overCapOwners: plan.overCapOwners }));
      return;
    }
    print([
      ...(plan.actions.includes("turned_on") ? USERS_AGENTS_TEXT.turnOn : plan.actions.includes("turned_off") ? USERS_AGENTS_TEXT.turnOff : []),
      `Dry run: Users' agents would be ${plan.after.enabled ? "on" : "off"}, with up to ${plan.after.maxAgentsPerUser} agents each. Nothing was written.`,
    ]);
    return;
  }
  const result = await applyUsersAgentsChange({
    configPath,
    dataDir: paths.dataDir,
    change,
    facts: { source: "cli", env: process.env },
    userId: null,
    audit: (event) => { appendUsersAgentsAudit(paths.dataDir, event); },
  });
  if (!result.ok) return fail(result.code, result.text);
  const restart = "Restart the gateway to finish: mindstone gateway restart (native install), or docker compose restart gateway (Docker stack).";
  if (json) {
    console.log(JSON.stringify({ ok: true, ...result.after, actions: result.actions, migration: result.migration, restartRequired: result.restartRequired, overCapOwners: result.overCapOwners }));
    return;
  }
  print([
    `Users' agents are ${result.after.enabled ? "on" : "off"}; each person may create up to ${result.after.maxAgentsPerUser} agents.`,
    ...(result.overCapOwners > 0 ? [`${result.overCapOwners} people have more agents than the new limit. They keep them all and can't create more until they have fewer.`] : []),
    ...(result.actions.includes("turned_on") ? ["A Console key is configured on the gateway. Whether it is your Console's key shows only when a request the Console signs verifies (switching from the Console does that); mindstone doctor shows only that a key is configured."] : []),
    ...(result.restartRequired ? [restart] : []),
  ]);
}

async function runIdentityCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "help";
  if (subcommand === "help" || subcommand === "--help" || subcommand === "-h") {
    output.write(
      [
        gold("🔶 MindStone identity"),
        "",
        "Usage:",
        "  mindstone identity activate [--agent ID] [--dry-run] [--force] [--yes] [--json]",
        "",
        "Notes:",
        "  activate synthesizes a first-activation identity from onboarding seeds.",
        "  It refuses to overwrite a non-pending identity unless --force is used.",
        "  Existing pending identity files are backed up before replacement.",
      ].join("\n"),
    );
    output.write("\n");
    return;
  }
  if (subcommand !== "activate") throw new Error(`Unknown identity subcommand: ${subcommand}`);

  const json = hasOption(argv, "--json");
  const dryRun = hasOption(argv, "--dry-run");
  const force = hasOption(argv, "--force");
  const yes = hasOption(argv, "--yes") || hasOption(argv, "-y");
  const agentId = optionValue(argv, "--agent");
  const configPath = optionValue(argv, "--config") ?? resolveConfigPath();

  const preview = synthesizeMindStoneIdentityActivation({ configPath, agentId, dryRun: true, force });
  if (dryRun || !preview.wouldWrite) {
    if (json) {
      output.write(`${JSON.stringify(preview, null, 2)}\n`);
    } else if (!preview.wouldWrite) {
      output.write(`${gold("Identity activation skipped")}\n`);
      output.write(`Reason: ${preview.reason ?? "unchanged"}\n`);
      output.write(`Identity: ${preview.identityPath ?? "unset"}\n`);
    } else {
      output.write(`${gold("Identity activation dry run")}\n`);
      output.write(`Agent: ${preview.agentId}\n`);
      output.write(`Name: ${preview.name}\n`);
      output.write(`Identity: ${preview.identityPath ?? "unset"}\n`);
      output.write(`User: ${preview.userPath ?? "unset"}\n`);
      output.write(`Would replace pending identity: ${preview.previousIdentityPending}\n`);
    }
    return;
  }

  if (!yes) {
    if (!input.isTTY || !output.isTTY) {
      throw new Error("Refusing non-interactive identity activation without --yes");
    }
    const prompter = makeTerminalPrompter();
    try {
      await prompter.note(
        [
          `Agent: ${preview.agentId}`,
          `Synthesized name: ${preview.name}`,
          `Identity path: ${preview.identityPath ?? "unset"}`,
          `User path: ${preview.userPath ?? "unset"}`,
          `Previous identity pending: ${preview.previousIdentityPending}`,
          "A backup will be written before replacing an existing pending identity.",
        ].join("\n"),
        "First-activation identity synthesis",
      );
      const accepted = await prompter.confirm({ message: "Activate this identity now?", initialValue: false });
      if (!accepted) {
        output.write("Identity activation cancelled.\n");
        return;
      }
    } finally {
      prompter.close();
    }
  }

  const result = synthesizeMindStoneIdentityActivation({ configPath, agentId, force });
  if (json) {
    output.write(`${JSON.stringify(result, null, 2)}\n`);
    return;
  }
  output.write(`${gold("Identity activated")}\n`);
  output.write(`Agent: ${result.agentId}\n`);
  output.write(`Name: ${result.name}\n`);
  output.write(`Identity: ${result.identityPath ?? "unset"}\n`);
  if (result.backupPath) output.write(`Backup: ${result.backupPath}\n`);
}

async function runAuthCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "help";
  if (subcommand === "help" || subcommand === "--help" || subcommand === "-h") {
    output.write(
      [
        gold("🔶 MindStone auth"),
        "",
        "Usage:",
        "  mindstone auth login openai-codex [--dry-run]",
        "",
        "Example:",
        "  mindstone auth login openai-codex",
        "",
        "Notes:",
        "  Only ChatGPT Plus/Pro sign-in (openai-codex) is offered. For other providers, use an API key.",
        "  Credentials are stored in MindStone-Agent's isolated .runtime/pi-agent/auth.json.",
        "  Global Pi auth is not used.",
      ].join("\n"),
    );
    output.write("\n");
    return;
  }
  if (subcommand !== "login") throw new Error(`Unknown auth subcommand: ${subcommand}`);

  const providerId = argv[4];
  if (!providerId || providerId.startsWith("--")) {
    throw new Error("Provider is required. Example: mindstone auth login openai-codex");
  }

  const prompter = makeTerminalPrompter();
  try {
    const message = await setupProviderAuth(
      prompter,
      { providerId, mode: "login" },
      { dryRun: hasOption(argv, "--dry-run") },
    );
    if (message) await prompter.note(message, hasOption(argv, "--dry-run") ? "Provider auth dry run" : "Provider auth connected");
  } finally {
    prompter.close();
  }
}


type PersonaCommandJson = Record<string, unknown>;

async function runPersonaCommand(argv: string[]): Promise<void> {
  const sub = argv[3] && !argv[3].startsWith("--") ? argv[3] : "list";
  const json = hasOption(argv, "--json");
  const paths = runtimePathsFromEnv();
  const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
  if (loaded.error) throw new Error(`Config error: ${loaded.error}`);
  const config = loaded.config ?? {};
  const personasDir = personasDirFromConfig(config, paths);
  const emit = (payload: PersonaCommandJson, lines: string[]): void => {
    if (json) {
      output.write(`${JSON.stringify(payload, null, 2)}\n`);
      return;
    }
    output.write(`${lines.join("\n")}\n`);
  };

  if (sub === "list") {
    const personas = discoverMindStonePersonas(personasDir);
    emit(
      { personasDir, active: config.personas?.active, personas },
      [
        `${gold("🔶")} MindStone personas (${personasDir})`,
        ...(personas.length === 0 ? [dim("  (none — create personas/<id>/PERSONA.md under the personas dir)")] : []),
        ...personas.map((persona) => {
          const marker = config.personas?.active === persona.id ? gold(" ● active") : "";
          const detail = persona.error
            ? `broken: ${persona.error}`
            : `${persona.description ?? ""}${persona.hasSafety ? " · safety.md" : ""} · skills=${persona.skillCount} workflows=${persona.workflowCount} kbs=${persona.knowledgebaseCount}`;
          return `  ${bold(persona.id)}${persona.version ? ` v${persona.version}` : ""}${marker}\n    ${dim(detail.trim())}`;
        }),
      ],
    );
    return;
  }

  if (sub === "status") {
    const sessionKey = resolveConfiguredSessionKey(config, { agentId: config.routing?.defaultAgentId ?? "default" });
    const resolution = resolveMindStonePersona({ config, agentId: config.routing?.defaultAgentId ?? "default", sessionKey });
    const active = resolution ? loadMindStonePersona(personasDir, resolution.personaId) : undefined;
    emit(
      {
        personasDir,
        configuredActive: config.personas?.active,
        routeRules: config.personas?.routes?.length ?? 0,
        resolved: resolution,
        loaded: active?.ok ? { id: active.persona.id, name: active.persona.name, version: active.persona.version } : undefined,
        loadError: active && !active.ok ? active.error : undefined,
      },
      [
        `${gold("🔶")} Persona status`,
        `  personas dir: ${personasDir}`,
        `  configured active: ${config.personas?.active ?? "none"}`,
        `  route rules: ${config.personas?.routes?.length ?? 0}`,
        `  resolved for ${sessionKey}: ${resolution ? `${resolution.personaId} (${resolution.reason})` : "none"}`,
        ...(active && !active.ok ? [`  ${bold("load error:")} ${active.error}`] : []),
      ],
    );
    return;
  }

  if (sub === "activate") {
    const personaId = argv[4];
    if (!personaId || personaId.startsWith("--")) throw new Error("Usage: mindstone persona activate <persona-id>");
    const loadResult = loadMindStonePersona(personasDir, personaId);
    if (!loadResult.ok) throw new Error(`Cannot activate ${personaId}: ${loadResult.error}`);
    const nextConfig = { ...config, personas: { ...config.personas, active: personaId } };
    writeMindStoneConfig(loaded.path, nextConfig);
    const sessionKey = resolveConfiguredSessionKey(nextConfig, { agentId: nextConfig.routing?.defaultAgentId ?? "default" });
    const entry = appendTranscriptEntry({
      sessionKey,
      agentId: nextConfig.routing?.defaultAgentId ?? "default",
      role: "event",
      text: `Persona activated: ${loadResult.persona.name} (${personaId}).`,
      source: { substrate: "mindstone-cli", channel: "terminal", chatType: "internal" },
      metadata: { event: "persona_activated", personaId, personaName: loadResult.persona.name, personaVersion: loadResult.persona.version },
    });
    emit(
      { activated: personaId, configPath: loaded.path, transcriptEntryId: entry.id, sessionKey },
      [`${gold("🔶")} Activated persona ${bold(personaId)} (${loadResult.persona.name}) — event recorded on ${sessionKey}`],
    );
    return;
  }

  if (sub === "deactivate") {
    const previous = config.personas?.active;
    if (!previous) {
      emit({ deactivated: false, reason: "no active persona" }, [`${gold("🔶")} No persona is active.`]);
      return;
    }
    const nextConfig = { ...config, personas: { ...config.personas, active: undefined } };
    writeMindStoneConfig(loaded.path, nextConfig);
    const sessionKey = resolveConfiguredSessionKey(nextConfig, { agentId: nextConfig.routing?.defaultAgentId ?? "default" });
    const entry = appendTranscriptEntry({
      sessionKey,
      agentId: nextConfig.routing?.defaultAgentId ?? "default",
      role: "event",
      text: `Persona deactivated: ${previous}.`,
      source: { substrate: "mindstone-cli", channel: "terminal", chatType: "internal" },
      metadata: { event: "persona_deactivated", personaId: previous },
    });
    emit(
      { deactivated: previous, configPath: loaded.path, transcriptEntryId: entry.id, sessionKey },
      [`${gold("🔶")} Deactivated persona ${bold(previous)} — event recorded on ${sessionKey}`],
    );
    return;
  }

  throw new Error(`Unknown persona subcommand: ${sub} (expected list | status | activate <id> | deactivate)`);
}

// ---------------------------------------------------------------------------
// Approvals (issue #21): the human decision surface over the durable
// ProposedAction store. Approving a connector_send enqueues the draft onto the
// connector's delivery queue (a running Gateway drains it within seconds; a
// stopped one on next start). Approving a memory_write applies the proposed
// file into the memory directory. Every decision appends an audit transcript
// event. #24 grows a UI + wider action taxonomy on this same surface.
// ---------------------------------------------------------------------------

function appendApprovalAuditEvent(action: { id: string; kind: string; connectorId: string; sessionKey?: string; agentId?: string; egress?: { domain: string } }, decision: string, detail: string): void {
  const fallbackSessionKey = () => resolveDefaultSessionKey(loadMindStoneConfig(resolveConfigPath()).config, action.agentId ?? "default");
  appendTranscriptEntry({
    sessionKey: action.sessionKey ?? fallbackSessionKey(),
    agentId: action.agentId ?? "default",
    role: "event",
    text: `approval ${decision}: ${action.kind} ${action.id} — ${detail} (by ${process.env.USER ?? "cli"} on the gateway host)`,
    metadata: { event: "approval_decided", approvalId: action.id, kind: action.kind, decision, connector: action.connectorId, decidedBy: process.env.USER ?? "cli", ...(action.egress ? { domain: action.egress.domain } : {}) },
  });
}

/**
 * Proposal text as the terminal will show it (#125 review): anything that
 * isn't visible (control characters, escape sequences, bidi controls,
 * zero-width and tag characters, line and paragraph separators) is shown as
 * \u{..}, so what the owner reads is all there is. `printable` is one line
 * (line breaks and tabs shown too); `printableText` keeps them.
 */
const NOT_VISIBLE_TEXT = /[^\P{C}\n\t]|\p{Default_Ignorable_Code_Point}|[\u2028\u2029\u2800\u3164\uffa0\u115f\u1160]/gu;
const NOT_VISIBLE_LINE = /\p{C}|\p{Default_Ignorable_Code_Point}|[\u2028\u2029\u2800\u3164\uffa0\u115f\u1160]/gu;
const showCodePoint = (char: string) => `\\u{${char.codePointAt(0)!.toString(16)}}`;
function printable(text: string): string {
  return text.replace(NOT_VISIBLE_LINE, showCodePoint);
}
function printableText(text: string): string {
  return text.replace(NOT_VISIBLE_TEXT, showCodePoint);
}

/** One workflow step in a line, for the approval review (#125): what it routes to or checks. */
function describeWorkflowStep(step: MindStoneWorkflowStep): string {
  if (step.kind === "gate") return `${step.id}: gate ${JSON.stringify(step.gate ?? {})}${step.onFail ? `, on fail ${step.onFail}` : ""}`;
  const parts = [
    step.when ? `when ${JSON.stringify(step.when)}` : "always",
    step.personaId ? `answers as persona ${step.personaId}` : undefined,
    step.skills?.length ? `skills ${step.skills.join(", ")}` : undefined,
    step.knowledgebases?.length ? `knowledge bases ${step.knowledgebases.join(", ")}` : undefined,
  ].filter(Boolean);
  return `${step.id}: route ${parts.join(", ")}`;
}

/**
 * Everything a persona card and its component cards hold (#125), for
 * `approvals show` and the approve prompt: the owner reads what the agent
 * will act on before approving it, as with a skill (#104) or persona (#105).
 */
function personaComponentReview(action: ProposedAction, store: ApprovalStore, workflowsDir: string): string {
  const lines: string[] = [];
  if (action.parentApprovalId) {
    const parent = store.get(action.parentApprovalId);
    lines.push(`Part of persona ${parent?.persona?.id ?? "(missing)"} (approval ${action.parentApprovalId.slice(0, 8)}, ${parent?.status ?? "missing"}): it can be approved only after the persona, and rejecting the persona rejects it.`);
    if (action.kind === "skill_install") {
      lines.push("Approving installs it like any skill: it is also in the prompt with no persona active, and for every persona that lists no skills.");
    }
  }
  if (action.kind === "persona_create" && action.persona) {
    const listed = action.components ?? { skills: [], workflows: [], knowledgebases: [] };
    lines.push(`Skills: ${listed.skills.length ? `only ${listed.skills.join(", ")}` : "every installed skill (it lists none)"}`);
    lines.push(`Shared knowledge bases: ${listed.knowledgebases.length ? `only ${listed.knowledgebases.join(", ")}` : "every one (it lists none)"}`);
    lines.push(`Workflows: ${listed.workflows.length ? "" : "none"}`);
    for (const id of listed.workflows) {
      // As the approval finds it: that exact folder name only (#125 review).
      const loaded = isRealWorkflowDir(workflowsDir, id) ? loadMindStoneWorkflow(workflowsDir, id) : { ok: false as const };
      lines.push(loaded.ok
        ? `  ${id}:\n${loaded.workflow.steps.map((step) => `    ${describeWorkflowStep(step)}`).join("\n")}`
        : `  ${id}: not found, so approving the persona is refused`);
    }
    const children = store.list().filter((entry) => entry.parentApprovalId === action.id);
    lines.push(children.length ? "New components, each on its own card, approved after this one:" : "New components: none");
    for (const child of children) lines.push(`  ${child.id.slice(0, 8)} [${child.status}] ${printable(child.summary)}`);
  }
  if (action.kind === "workflow_create" && action.workflow) {
    lines.push(`Workflow ${action.workflow.id}, added last to persona ${action.workflow.personaId}'s workflows. A persona's workflows run only on turns where nothing else names a workflow (no workflows.active, no matching route rule, no App Engine run naming one); then they are tried in order, and the first that decides, or a gate that stops, ends it, so this one runs only if the earlier ones don't.`);
    lines.push(`--- workflow.json ---\n${JSON.stringify(action.workflow.definition, null, 2)}\n--- end workflow.json ---`);
  }
  if (action.kind === "persona_kb_create" && action.knowledgebase) {
    const kb = action.knowledgebase;
    lines.push(`Private knowledge base ${kb.id}${kb.name ? ` (${kb.name})` : ""} for persona ${kb.personaId}: recalled while that persona answers you, and in App Engine runs under it.`);
    // Every line of a source is marked, so a line in it can't pass for the end of it.
    for (const source of kb.sources) {
      lines.push(`--- ${source.name}.md (each line marked "| ") ---\n${source.text.split("\n").map((line) => `| ${printable(line)}`).join("\n")}\n--- end ${source.name}.md ---`);
    }
  }
  return lines.join("\n");
}

async function runApprovalsCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "list";
  const store = new ApprovalStore();

  if (subcommand === "help" || subcommand === "--help" || subcommand === "-h") {
    output.write(
      [
        gold("🔶 MindStone approvals"),
        "",
        "Usage:",
        "  mindstone approvals list [--all] [--json]   Pending proposed actions (--all includes decided)",
        "  mindstone approvals show <id>               Full record incl. the draft text",
        "  mindstone approvals approve <id> [--yes]    Approve: connector_send enqueues for delivery; memory_write applies the file",
        "                                              persona_create saves a persona; workflow_create and persona_kb_create",
        "                                              write its new components, after the persona is approved",
        "  mindstone approvals reject <id> [--note TEXT]",
        "",
        "Notes:",
        "  Nothing sends without an explicit approve. Decisions are immutable and",
        "  auditable (durable record + approval_decided transcript event).",
      ].join("\n"),
    );
    output.write("\n");
    return;
  }

  if (subcommand === "list") {
    const all = hasOption(argv, "--all");
    // A User agent's proposal is its owner's (#391): not listed or shown here, as on the admin API.
    const actions = (all ? store.list() : store.pending()).filter((entry) => approvalVisibleTo(entry, undefined));
    if (hasOption(argv, "--json")) {
      output.write(`${JSON.stringify(actions, null, 2)}\n`);
      return;
    }
    if (!actions.length) {
      output.write(`${gold("No " + (all ? "" : "pending ") + "proposed actions.")}\n`);
      return;
    }
    for (const action of actions) {
      output.write(`${gold(action.id.slice(0, 8))} [${action.status}] ${action.kind} via ${action.connectorId} — ${printable(action.summary)}\n`);
    }
    return;
  }

  const id = argv[4];
  if (!id || id.startsWith("--")) throw new Error(`approvals ${subcommand} requires an action id (see: mindstone approvals list)`);
  const action = store.get(id, (entry) => approvalVisibleTo(entry, undefined));
  if (!action) throw new Error(`no proposed action matches id "${id}"`);

  if (subcommand === "show") {
    output.write(`${gold(action.id)}\n`);
    output.write(`Status: ${action.status}\n`);
    output.write(`Kind: ${action.kind}\n`);
    output.write(`Connector: ${action.connectorId}\n`);
    output.write(`Created: ${action.createdAt ?? "unknown"}\n`);
    output.write(`Summary: ${printable(action.summary)}\n`);
    if (action.send) {
      output.write(`Reply to: message ${action.send.inReplyToMessageId ?? "?"} in chat ${action.send.chatId ?? "?"}\n`);
      output.write(`--- draft ---\n${printableText(action.send.text)}\n--- end draft ---\n`);
    }
    if (action.memory) {
      output.write(`Memory path: ${printable(action.memory.path)}\n`);
      output.write(`--- content ---\n${printableText(action.memory.content)}\n--- end content ---\n`);
    }
    if (action.skill) {
      // Exactly what the agent reads once it is installed (#104).
      const composed = composeMindStoneSkillDraft({ ...action.skill, skillMarkdown: action.skill.instructions });
      output.write(`Skill: ${action.skill.id} (${printable(action.skill.label)})\n`);
      output.write(
        composed.ok
          ? `--- what the agent reads ---\n${printableText(renderMindStoneSkillForPrompt(composed.artifact, composed.skillMarkdown))}\n--- end ---\n`
          : `This proposal is not a valid skill: ${composed.error}\n`,
      );
    }
    if (action.egress) {
      output.write(`Network: let the sandbox reach ${printable(action.egress.domain)} over HTTP and HTTPS\nReason: ${printable(action.egress.reason)}\n`);
    }
    if (action.mutation) {
      output.write(`Mutation: ${action.mutation.operation} ${printable(action.mutation.resource)} via ${printable(action.mutation.connectorId)}\n`);
      output.write(`--- data ---\n${printableText(JSON.stringify(action.mutation.data, null, 2))}\n--- end data ---\n`);
    }
    if (action.persona) {
      // Everything the persona holds, as it would be written (#105).
      output.write(`Persona: ${action.persona.name} (${action.persona.id}); approving saves it (switching to it is separate)\n`);
      output.write(`--- PERSONA.md ---\n${printableText(renderPersonaMarkdown(action.persona))}--- end PERSONA.md ---\n`);
    }
    const componentReview = personaComponentReview(action, store, workflowsDirFromConfig(loadMindStoneConfig(resolveConfigPath()).config));
    if (componentReview) output.write(`${printableText(componentReview)}\n`);
    if (action.status !== "pending") {
      output.write(`Decided: ${action.decidedAt ?? "?"} by ${action.decidedBy ?? "?"}${action.decisionNote ? ` — ${action.decisionNote}` : ""}\n`);
    }
    return;
  }

  if (subcommand === "approve") {
    // The guards live in core, shared with the admin API (#84).
    const check = checkApprovable(store, action.id);
    const { repair } = check;
    // A name change (#543) is approved only on the Approvals page, under the gateway's lock: the approve below refuses it
    // (no_rename_writer), so it isn't asked about first.
    if (!hasOption(argv, "--yes") && action.kind !== "agent_rename") {
      if (!input.isTTY || !output.isTTY) throw new Error("Refusing non-interactive approve without --yes");
      const prompter = makeTerminalPrompter();
      try {
        const preview = action.send?.text ?? action.memory?.content ?? (action.egress ? `let the sandbox reach ${action.egress.domain}: ${action.egress.reason}` : undefined) ?? (action.mutation ? JSON.stringify(action.mutation, null, 2) : "") ?? "";
        // A persona's components and a component card are shown in full too (#125).
        const componentReview = personaComponentReview(action, store, workflowsDirFromConfig(loadMindStoneConfig(resolveConfigPath()).config));
        const personaPreview = action.persona ? `${renderPersonaMarkdown(action.persona)}\n${componentReview}\nApproving saves it; switching to it is separate.` : "";
        // A skill is shown exactly as the agent will read it (#104).
        const composedSkill = action.skill ? composeMindStoneSkillDraft({ ...action.skill, skillMarkdown: action.skill.instructions }) : undefined;
        const skillPreview = composedSkill?.ok
          ? `${printableText(renderMindStoneSkillForPrompt(composedSkill.artifact, composedSkill.skillMarkdown))}\nApproving installs it: the agent reads it on your turns from the next message.`
          : "";
        const shown = action.persona
          ? personaPreview
          : action.kind === "skill_install"
            ? [skillPreview, componentReview].filter(Boolean).join("\n\n")
            : componentReview || preview;
        // Everything in the prompt is shown as it is: the owner consents to what they see.
        await prompter.note(printableText(`${printable(action.summary)}\n\n${shown}`), repair ? `Queue ${action.kind}? It was approved, but the approve stopped before it was queued.` : `Approve ${action.kind}?`);
        const accepted = await prompter.confirm({ message: repair ? "Queue it now?" : "Approve this action now?", initialValue: false });
        if (!accepted) {
          output.write(repair ? "Cancelled — nothing queued.\n" : "Approval cancelled — the action stays pending.\n");
          return;
        }
      } finally {
        prompter.close();
      }
    }
    const cliConfigPath = resolveConfigPath();
    const cliConfig = loadMindStoneConfig(cliConfigPath).config;
    const result = approveProposedAction(store, check, {
      decidedBy: process.env.USER ?? "cli",
      memoryDir: pathsForAgent(DEFAULT_AGENT_ID).memoryDir,
      skillsDir: skillsDirFromConfig(cliConfig, runtimePathsFromEnv()),
      force: hasOption(argv, "--force"),
      onDecision: appendApprovalAuditEvent,
      personasDir: personasDirFromConfig(cliConfig),
      referencedPersonaIds: referencedPersonaIds(cliConfig),
      workflowsDir: workflowsDirFromConfig(cliConfig),
      knowledgebasesDir: knowledgebasesDirFromConfig(cliConfig),
      referencedWorkflowIds: workflowIdsInUse(cliConfig),
      configPath: cliConfigPath,
    });
    if (result.outcome === "requeued") {
      output.write(`${gold("Queued")} — ${action.id} was approved earlier but never queued; it is queued now.\n`);
    } else if (result.outcome === "already_queued") {
      output.write(`${gold("Already queued")} — ${action.id} was queued by the earlier approve; nothing was added.\n`);
    } else if (result.kind === "connector_send") {
      output.write(`${gold("Approved")} — draft enqueued for delivery via ${result.connectorId}.\n`);
      output.write("A running Gateway delivers it within seconds; a stopped one on next start.\n");
    } else if (result.kind === "connector_mutation") {
      output.write(`${gold("Approved")} — ${action.mutation?.operation} ${action.mutation?.resource} enqueued for apply via ${result.connectorId}.\n`);
      output.write("A running Gateway applies it within seconds; a stopped one on next start.\n");
    } else if (result.kind === "persona_create") {
      output.write(`${gold("Approved")} — persona ${result.personaId} saved. It isn't active until you switch to it: mindstone persona activate ${result.personaId}\n`);
    } else if (result.kind === "skill_install") {
      output.write(`${gold("Approved")} — skill installed: ${result.skillId}. The agent sees it from its next turn.\n`);
      if (result.persona) output.write(`${result.persona.listed ? "" : "Warning: "}For persona ${result.persona.id}: ${result.persona.note}.\n`);
    } else if (result.kind === "workflow_create") {
      output.write(`${gold("Approved")} — workflow ${result.workflowId} written for persona ${result.personaId}.\n`);
      output.write(`${result.listed ? "" : "Warning: "}${result.note[0]!.toUpperCase()}${result.note.slice(1)}.\n`);
    } else if (result.kind === "persona_kb_create") {
      // The approval has happened by now: an ingest that throws is reported like one that fails.
      // Its text sources only: one with a URL source by now is left for `kb ingest --persona` (#125 review).
      const ingested = await ingestApprovedPrivateKnowledgebase(result.kbRoot, result.kbId, {
        now: new Date().toISOString(),
        embedder: createMemoryEmbeddingProvider(cliConfig, process.env, { timeoutMs: KB_EMBED_LIMITS.requestTimeoutMs }),
      })
        .catch((error: unknown) => ({ ok: false as const, error: error instanceof Error ? error.message : String(error) }));
      output.write(ingested.ok
        ? `${gold("Approved")} — private knowledge base ${result.kbId} written and ingested for persona ${result.personaId} (${ingested.entryCount} entries; ${kbVectorsLine(ingested.vectors)}).\n`
        : `${gold("Approved")} — private knowledge base ${result.kbId} written for persona ${result.personaId}, but the ingest failed: ${ingested.error}. Run: mindstone kb ingest --persona ${result.personaId} ${result.kbId}\n`);
      if (result.note) output.write(`Warning: ${result.note}.\n`);
    } else if (result.kind === "agent_rename") {
      // Not reached from here (the CLI passes no rename writer); said in full should that change.
      output.write(`${gold("Approved")}: agent ${result.agentId} is now named ${printable(result.name)}.\n`);
    } else if (result.kind === "sandbox_egress") {
      output.write(result.added
        ? `${gold("Approved")} — the sandbox may now reach ${result.domain} (added to sandbox.egress.allow). A running Gateway with the egress proxy (the Docker stack) hands it on within seconds.\n`
        : `${gold("Approved")} — the sandbox could already reach ${result.domain}; nothing was added.\n`);
    } else {
      output.write(`${gold("Approved")} — memory file written: ${result.memoryFile}\n`);
      // Searchable by its words now (#317); a running gateway embeds it with its next update.
      if (cliConfig?.memory?.vectorStore === "sqlite-vec") {
        try {
          indexSqliteMemorySources({ config: cliConfig, paths: pathsForAgent(DEFAULT_AGENT_ID) });
        } catch (error) {
          output.write(`It is indexed with the next turn (indexing it now failed: ${error instanceof Error ? error.message : String(error)}).\n`);
        }
      }
    }
    return;
  }

  if (subcommand === "reject") {
    const note = optionValue(argv, "--note");
    rejectProposedAction(store, action.id, { decidedBy: process.env.USER ?? "cli", note, onDecision: appendApprovalAuditEvent });
    output.write(`${gold("Rejected")} — ${action.kind} ${action.id.slice(0, 8)} archived with its payload (nothing sent/written).\n`);
    return;
  }

  throw new Error(`Unknown approvals subcommand: ${subcommand} (expected list | show <id> | approve <id> | reject <id>)`);
}

// ---------------------------------------------------------------------------
// Calendar (issue #22): the read-only pull surface over the calendar
// connector. Mutations do NOT happen here — the model proposes them via
// fenced blocks and they land in `mindstone approvals` (always gated).
// ---------------------------------------------------------------------------

async function runCalendarCommand(argv: string[]): Promise<void> {
  const subcommand = argv[3] ?? "upcoming";
  if (subcommand === "help" || subcommand === "--help" || subcommand === "-h") {
    output.write(
      [
        gold("🔶 MindStone calendar"),
        "",
        "Usage:",
        "  mindstone calendar upcoming [--days N] [--summarize] [--json]",
        "",
        "Notes:",
        "  Read-only agenda pull from channels.calendar (Google Calendar MVP).",
        "  Event create/update is model-proposed and ALWAYS approval-gated —",
        "  see mindstone approvals. --summarize routes the agenda through the",
        "  configured model for a commitments summary.",
      ].join("\n"),
    );
    output.write("\n");
    return;
  }
  if (subcommand !== "upcoming") throw new Error(`Unknown calendar subcommand: ${subcommand} (expected upcoming)`);

  const loaded = loadMindStoneConfig(resolveConfigPath());
  const channelConfig = ((loaded.config?.channels ?? {}) as Record<string, Record<string, unknown>>).calendar;
  if (!channelConfig || channelConfig.enabled === false) {
    throw new Error("channels.calendar is not configured/enabled. Configure it (three REFS: tokenEnv/clientIdEnv/clientSecretEnv) first.");
  }
  const ref = connectorCredentialRefFromChannelConfig(channelConfig);
  const resolved = ref ? resolveConnectorCredential(ref, { connectorId: "calendar" }) : undefined;
  if (!resolved?.present) {
    throw new Error(`calendar refresh token unresolved: ${resolved && !resolved.present ? resolved.error : "no tokenEnv/tokenFile ref configured"}`);
  }
  const provider = calendarProviderFromContext({ config: loaded.config, channelConfig, credential: resolved.value });

  const daysRaw = optionValue(argv, "--days");
  const days = daysRaw ? Math.max(1, Number(daysRaw) || 0) : 7;
  const events = await provider.upcoming({ days });
  if (hasOption(argv, "--json")) {
    output.write(`${JSON.stringify(events, null, 2)}\n`);
    return;
  }
  const agenda = formatUpcomingEvents(events, { days });
  output.write(`${agenda}\n`);

  if (hasOption(argv, "--summarize")) {
    const result = await runOneChatTurn({
      argv,
      loaded,
      message: `Summarize my upcoming commitments from this agenda — surface conflicts, prep needed, and follow-ups:\n\n${agenda}`,
    });
    if (!result.ok) throw new Error("summarize turn failed");
    output.write(`\n${gold("Summary")}\n${result.assistantEntry.text}\n`);
  }
}

/**
 * A Claude subscription sign-in stored before #497 keeps working until it is
 * replaced; the CLI says so on start (stderr, so `chat --once` output is unchanged).
 */
function warnStoredAnthropicSignIn(): void {
  const paths = runtimePathsFromEnv();
  const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
  const agentDir = resolve(paths.root, loaded.config?.routing?.pi?.agentDir ?? paths.piAgentDir);
  if (anthropicSignInStored(agentDir)) process.stderr.write(`WARNING: ${ANTHROPIC_SIGN_IN_WARNING}\n`);
  if (anthropicSignInTokenStoredAsKey(agentDir)) process.stderr.write(`WARNING: ${ANTHROPIC_SIGN_IN_AS_KEY_WARNING}\n`);
}

async function main(): Promise<void> {
  const command = parseCommand(process.argv);
  if (command === "help") {
    output.write(`${usage()}\n`);
    return;
  }
  if (command === "status") {
    printStatus(hasOption(process.argv, "--json"));
    return;
  }
  if (command === "channels") {
    // #786: the host operator's reset of the held Admin list sequence (a Console restored from a backup, or a new
    // Console against this gateway, sends lower sequences and every list is refused as behind). Audited.
    if (process.argv[3] === "teams-admins") {
      if (process.argv[4] !== "reset" || process.argv.length > 5) {
        console.error("Usage: mindstone channels teams-admins reset");
        process.exitCode = 2;
        return;
      }
      const paths = runtimePathsFromEnv();
      const { previousSequence } = resetTeamsAdminList(paths.dataDir);
      mkdirSync(join(paths.dataDir, "admin"), { recursive: true });
      appendFileSync(join(paths.dataDir, "admin", "audit.jsonl"), `${JSON.stringify({ at: new Date().toISOString(), userId: process.env.USER ?? "cli", via: "cli", action: "teams_admin_list_reset", previousSequence })}\n`, { mode: 0o600 });
      console.log(`Teams admin list reset (it held sequence ${previousSequence}). The Console's next list is taken; Teams approval cards stay paused until it arrives.`);
      return;
    }
    printChannels(hasOption(process.argv, "--json"));
    return;
  }
  if (command === "approvals") {
    await runApprovalsCommand(process.argv);
    return;
  }
  if (command === "calendar") {
    await runCalendarCommand(process.argv);
    return;
  }
  if (command === "memory") {
    await runMemoryCommand(process.argv);
    return;
  }
  if (command === "reset") {
    await runResetCommand(process.argv);
    return;
  }
  if (command === "identity") {
    await runIdentityCommand(process.argv);
    return;
  }
  if (command === "persona") {
    await runPersonaCommand(process.argv);
    return;
  }
  if (command === "skill") {
    await runSkillCommand(process.argv);
    return;
  }
  if (command === "kb") {
    await runKbCommand(process.argv);
    return;
  }
  if (command === "packs") {
    const { runPacksCommand } = await import("./packs-command.js");
    await runPacksCommand(process.argv);
    return;
  }
  if (command === "auth") {
    await runAuthCommand(process.argv);
    return;
  }
  if (command === "gateway") {
    await runGatewayCommand(process.argv);
    return;
  }
  if (command === "chat" || command === "tui") warnStoredAnthropicSignIn();
  if (command === "chat") {
    await runChatCommand(process.argv);
    return;
  }
  if (command === "tui") {
    await runTuiCommand(process.argv);
    if (!process.argv.some((arg) => arg.startsWith("--smoke"))) {
      process.exit(0);
    }
    return;
  }
  if (command === "doctor") {
    const discovery = await discoverPiModels();
    const paths = runtimePathsFromEnv();
    const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
    const embeddingProbe = loaded.config?.memory?.embeddingProvider
      ? await probeMemoryEmbeddingProvider(loaded.config)
      : undefined;
    // The background decision model (#317 phase 2): the decision probe, with its full 120 s (a cold load is slow).
    const learningProbe = await probeLearningDecisionModel(loaded.config, { agentDir: loaded.config?.routing?.pi?.agentDir ?? paths.piAgentDir, timeoutMs: DECISION_PROBE_TIMEOUT_MS });
    // Per-agent sandboxes (#396, v2.2 2.22): what the gateway's client last saw, never starting a sandbox, except with
    // --sandbox-live, which the Admin runs on purpose: the project agent's sandbox is ensured (never a retain) and asked.
    const manager = sandboxManagerFromEnv(process.env);
    const liveClient = hasOption(process.argv, "--sandbox-live") && "url" in manager
      ? createSandboxManagerClient({
          manager,
          runtimeDir: paths.runtimeDir,
          loadConfig: () => loaded,
          egressLists: { read: () => readSandboxEgress(paths.dataDir), write: () => { throw new Error("doctor never writes the egress lists"); }, lock: (fn) => fn() },
          // The state file is the gateway's view; doctor's live check only ensures and asks for the folder (no egress).
          writeState: false,
          // Never newer than the gateway's retains, so a sandbox started here is removed by them when it isn't kept.
          initialGeneration: 0,
        })
      : undefined;
    if (hasOption(process.argv, "--sandbox-live") && !liveClient) {
      console.log(process.env.MINDSTONE_SANDBOX_MANAGER_URL?.trim()
        ? "--sandbox-live: the sandbox manager's token can't be used, so the project agent's sandbox wasn't asked (see sandbox.manager below)."
        : "--sandbox-live: per-agent sandboxes aren't installed here, so there is no project agent's sandbox to ask.");
    }
    const agentSandbox = await agentSandboxDoctor({ runtimeDir: paths.runtimeDir, config: loaded.config, ...(liveClient ? { live: { ensure: (id: string) => liveClient.ensure(id) } } : {}) });
    // The project folder (#613): asked of the shared sandbox on a stack (in the gateway's container); nothing otherwise.
    const sandboxProjectResult = agentSandbox.installed ? undefined : await sandboxProjectDoctorResult(process.env);
    const report = getMindStoneDoctorReport({
      ...(sandboxProjectResult ? { sandboxProjectResult } : {}),
      agentSandbox,
      providerDiscovery: {
        providerCount: discovery.providers.length,
        modelCount: discovery.models.length,
        error: discovery.error,
      },
      embeddingProbe,
      learningProbe,
    });
    printDoctor(report);
    if (!report.ok) process.exitCode = 1;
    return;
  }

  // Users' agents (#555): their own section, before the wizard, with no model discovery.
  if (command === "config" && parseConfigWizardSections(process.argv)?.includes("multiUser")) {
    await runUsersAgentsConfig(process.argv);
    return;
  }

  const prompter = makeTerminalPrompter();
  try {
    const discovery = await discoverPiModels();
    if (command === "onboard") {
      await runMindStoneOnboardingWizard(prompter, {
        ...(await ollamaDecisionSetupOptions()),
        showHeader: false,
        availableModels: discovery.models,
        availableProviders: discovery.providers,
        modelDiscoveryError: discovery.error,
        setupProviderAuth: (request) => setupProviderAuth(prompter, request),
      });
    } else {
      await runMindStoneConfigWizard(prompter, {
        ...(await ollamaDecisionSetupOptions()),
        configPath: optionValue(process.argv, "--config"),
        sections: parseConfigWizardSections(process.argv),
        dryRun: hasOption(process.argv, "--dry-run"),
        showHeader: false,
        availableModels: discovery.models,
        availableProviders: discovery.providers,
        modelDiscoveryError: discovery.error,
        setupProviderAuth: (request) => setupProviderAuth(prompter, request, { dryRun: hasOption(process.argv, "--dry-run") }),
      });
    }
  } finally {
    prompter.close();
  }
}

// Piped consumers (grep -q, head) may close stdout early — exit quietly on
// EPIPE instead of stack-tracing (surfaced by the #21 smoke's grep -q).
output.on("error", (error: NodeJS.ErrnoException) => {
  if (error.code === "EPIPE") process.exit(0);
  throw error;
});

main().catch((error) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
});
