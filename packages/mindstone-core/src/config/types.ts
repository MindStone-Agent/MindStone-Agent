import type { MindStoneUsageConfig } from "../usage/prices.js";
import type { MindStoneClassificationConfig } from "../classification/types.js";
import type { ContextManagementPolicy } from "../context/index.js";
import type { MemoryDocument, MemoryRecallConfig } from "../memory/index.js";
import type { MindStonePacksConfigSection } from "../packs/types.js";
import type { MindStoneSelectedProfile } from "../profile/index.js";

export type GatewayAuthConfig =
  | { mode: "none" }
  | { mode: "token"; tokenFile?: string; tokenEnv?: string }
  | { mode: "password"; passwordEnv?: string };

export type MindStoneAgentConfig = {
  id: string;
  identityPath?: string;
  userPath?: string;
  defaultModel?: string;
  /** Configured maximum context window for the agent's current/default model. */
  contextWindowTokens?: number;
  /** Selected onboarding profile that seeded this agent. */
  profileId?: string;
  /**
   * One line of display text (at most 160 characters) that a client can show
   * under the agent's name. Everyone who can see the agent in a client's menu
   * can read it, so nothing private belongs here. Other agents read it in the
   * delegate tool's list, and an agent made on the Agents page to form its
   * identity is given it in its first formation prompt (#674).
   * Checked by readAgentDescription.
   */
  description?: string;
  /**
   * The agent's own persona (#534): the id of a persona folder. It answers this agent's turns
   * unless the request names a persona or a workflow step routes to one, and it comes before
   * `personas.routes` and `personas.active`, which apply only to agents with no persona of their
   * own. Unset, null or "": none (spaces only is refused). A persona that doesn't load fails the turn
   * closed (no skills, no knowledge bases), as a route rule's does.
   */
  persona?: string | null;
  /** This agent's delegation switches (#534), on top of `routing.delegation`. */
  delegation?: MindStoneAgentDelegationConfig;
};

/**
 * Per-agent delegation switches (#534). `askable` and `mayAsk` only narrow what
 * `routing.delegation` allows. `askSelf` is the one setting that can offer something the
 * install-wide list doesn't: the agent itself, since a child is the same agent with its parent's
 * audience and gets nothing new.
 */
export type MindStoneAgentDelegationConfig = {
  /** Other agents may name this one in their `delegate` tool. On when true or unset; any other value hides it (fails closed). */
  askable?: boolean;
  /** The other agents this one may name: "all" (the default) or a list of agent ids. */
  mayAsk?: "all" | string[];
  /**
   * The agent may delegate to itself (a fresh context). Unset: only when `routing.delegation.agents`
   * names it, as before. True: offered without that listing, wherever delegation is on for the turn.
   * False: never.
   */
  askSelf?: boolean;
};

export type MindStoneFileMemoryConfig = {
  enabled?: boolean;
  memoryDir?: string;
  journalsDir?: string;
  logPath?: string;
  indexPath?: string;
  includeMemoryFiles?: boolean;
  includeJournals?: boolean;
  includeLog?: boolean;
};

export type MindStoneInvariantConfig = {
  /** Defaults to true. The tier is the agent's constitution; opting out is deliberate. */
  enabled?: boolean;
  /** Hard ceiling for the always-in-force block. Defaults to a share of the model window. */
  maxPromptTokens?: number;
};

export type MindStoneMemoryConfig = {
  autoRecall?: boolean;
  /** Always-in-force rules, injected with no query and no relevance ranking. */
  invariants?: MindStoneInvariantConfig;
  /** The memory index, injected with no query so the agent can see what it knows. */
  index?: MindStoneInvariantConfig;
  vectorStore?: "lancedb" | "sqlite-vec" | "memory";
  /** Embedding provider spec, e.g. ollama:nomic-embed-text or openai:text-embedding-3-small. */
  embeddingProvider?: string;
  /**
   * Setup's memory step was skipped (no embedding provider yet): recall finds
   * memories by their words only. It counts only while no embedding provider
   * is configured, and saving one through the admin API removes it.
   */
  skipped?: boolean;
  recall?: MemoryRecallConfig;
  files?: MindStoneFileMemoryConfig;
  /**
   * Implicit learning (#317): the background decisions, learning from the owner's turns and the working
   * note's maintainer. Off unless `enabled` is true: it is opt-in and unmeasured until it passes the
   * labelled probe set (scripts/probe-sets/learning.json). Both also need `routing.backgroundDecisionModel`;
   * `learning.enabled` and `workingNote.enabled` false still turn them off. Turning it on needs the
   * advanced-settings permission.
   */
  implicitLearning?: {
    /** On only when true. */
    enabled?: boolean;
  };
  /**
   * The recall check (#317 PR C): before an owner's turn, the decision model (`routing.backgroundDecisionModel`)
   * is asked of each auto-recalled memory whether it is relevant to the owner's message, one request per memory,
   * and a certain no leaves it out of the prompt. Fails open (anything else keeps it) under a hard per-turn budget.
   * Off unless `enabled` is true: opt-in and unmeasured until it passes the labelled probe set
   * (scripts/probe-sets/recall-relevance.json). Turning it on needs the advanced-settings permission; off is free.
   * The agent's own memory search tool is never filtered.
   */
  recallCheck?: {
    /** On only when true. */
    enabled?: boolean;
    /**
     * How the question is put (each its own Definition): "useful" (the default, the safest measured) asks whether the
     * memory could help the reply at all, even indirectly; "direct" whether it is about what the message is about;
     * "two_question" asks both and drops only when both are a certain no. None has passed the probe set's zero-miss
     * line on tev1.
     */
    framing?: "direct" | "useful" | "two_question";
  };
  /**
   * Experiential weighting (#188, #199 part 1). The agent's `memory_feedback` tool and a `mindstone_memory_read`
   * counting as a use are on unless turned off (owner turns only). The automatic use check: after an owner's reply,
   * the decision model (`routing.backgroundDecisionModel`) is asked of each memory the turn showed the agent
   * (injected by auto-recall, shown by its memory search, or read) whether the reply used it and depended on it; a
   * certain yes to both, not an echo of the owner's own words, counts as a use (hits +1, last_applied now, capped).
   * While it runs, a read is judged by it instead of counting at once.
   */
  experientialWeighting?: {
    /**
     * The automatic use check. Absent or "default": on only when the decision model's digest (Ollama's /api/tags) is
     * one the labeled probe sets passed on (the shared table, decision/measured-digests.ts). True: on by hand (the
     * advanced-settings permission). False: off (free). Any other value is off, and doctor warns, as is a `memory` or
     * `memory.experientialWeighting` that isn't an object. Removing an explicit
     * false, or setting "default" over it, needs the permission.
     */
    enabled?: boolean | "default";
    /** A `mindstone_memory_read` counts as a use (hits +1, last_applied now) when the use check doesn't judge it: on unless false. */
    readCounts?: boolean;
    /** The agent's `memory_feedback` tool on the owner's own Console turns: on unless false. */
    agentFeedback?: boolean;
  };
  /**
   * Learning from conversations (#317 phase 2), with implicit learning on. After the owner's own unscoped pi-session turns,
   * `routing.backgroundDecisionModel` decides whether the turn holds a fact, preference, decision,
   * correction, lesson or open thread worth keeping; if so, the writer writes it as a memory file
   * under `<memoryDir>/learned/YYYY/MM/`, indexed at once, listed by GET /admin/memory/learned and
   * undone by POST /admin/memory/learned/<id>/undo. Nothing that changes behaviour (a rule, skill,
   * persona or workflow) is ever written this way.
   */
  learning?: {
    /**
     * Off when false. Absent means on, but nothing runs until `memory.implicitLearning.enabled` is true
     * and `routing.backgroundDecisionModel` is set; this switch turns it off without losing either.
     */
    enabled?: boolean;
  };
  /**
   * The working note (#317 phase 2, PR 2; #201): a short note per conversation of its live state
   * (standing rules, decisions, open tasks, facts), kept in the background by
   * `routing.backgroundDecisionModel` from the owner's own messages and placed in each of the owner's
   * pi-session turns for that conversation, after the stable prompt prefix and before recall. Stored
   * under `<dataDir>/working-notes/`, never indexed; read by GET /admin/memory/working-note.
   */
  workingNote?: {
    /**
     * Off when false (no note in the prompt, no background updates). Absent means on: a note is placed in the
     * prompt whenever one exists; its background maintainer runs only with implicit learning on and a decision
     * model set.
     */
    enabled?: boolean;
  };
  /**
   * The agent saves what it is told (#342 PR B): `memory_save` and `working_note_add` on the owner's own Console
   * turns. Off when false (neither tool is offered); absent means on. Memory files, the working note and recall
   * are untouched either way.
   */
  agentSaves?: {
    enabled?: boolean;
  };
  /** Transcript backfill into the memory index (#62). */
  transcripts?: {
    /**
     * Index turns that weren't the owner's (group/channel/thread messages,
     * missing chat type, unverified senders) and the replies to them. Default
     * false: they never reach the owner's recall.
     */
    includeNonOwner?: boolean;
  };
  /** Deterministic local memory docs for development/smoke tests before live vector providers are wired. */
  localDocuments?: MemoryDocument[];
};

export type MindStoneSessionConfig = {
  /** single routes all surfaces into one continuity session by default; per_surface keeps channel-derived keys. */
  mode?: "single" | "per_surface";
  /** Default session key used when mode is single, or as fallback when no surface key can be derived. */
  defaultSessionKey?: string;
};

export type MindStoneRoutingMode = "placeholder" | "mock" | "pi" | "pi-session";

export type MindStonePiCompactionConfig = {
  /**
   * false disables Pi's threshold compaction (a summary as the conversation nears the limit); in
   * contextManagement sliding_window mode it is off whatever this says, and the window decides (#509). Long
   * conversations then rely on the sliding window and one overflow retry: a request the provider refuses as
   * too long is summarized and retried once, when Pi recognizes the provider's error; a request still too long
   * after that retry is not recovered (#522). In auto_compact mode (no sliding window) every long conversation relies on that
   * retry. Needs MindStone's extensions (not with routing.pi.noExtensions). The doctor warns while it is set.
   * true turns Pi's compaction back on if Pi's own settings file turned it off.
   */
  enabled?: boolean;
  /** Pi native compaction reserve tokens. Raised to reserveTokensFloor when lower. */
  reserveTokens?: number;
  /** Pi native recent-context preservation target. */
  keepRecentTokens?: number;
  /** Minimum reserve tokens to enforce for Pi native compaction. Defaults to 20000. */
  reserveTokensFloor?: number;
  /** Install a fallback-only compaction safeguard hook for no-model/no-api-key compaction paths. Defaults to false. */
  safeguardFallback?: boolean;
};

export type MindStonePiResumeCapConfig = {
  /** Cap Pi SessionManager's in-memory branch after open. Defaults to true for pi-session routes. */
  enabled?: boolean;
  /** Max message-emitting entries to keep in Pi's in-memory branch. Defaults to 800. */
  maxEntries?: number;
  /** Drop assistant turns with stopReason === "error" from the in-memory branch. Defaults to true. */
  dropErrorTurns?: boolean;
};

export type MindStoneRoutingConfig = {
  /** placeholder keeps send/completions transcript-aware without calling a model. */
  mode?: MindStoneRoutingMode;
  defaultAgentId?: string;
  defaultModel?: string;
  /**
   * A model that reads images, named as provider/model (#228). When the model answering a turn
   * can't see images, each image in the turn's newest message is described by this model, and the
   * description is what the answering model is told. Unset: the answering model is told the image
   * can't be seen, and where to set this. A model that reads images itself never uses it.
   */
  visionModel?: string;
  /**
   * The "Background decision model" (#317 phase 2), named as provider/model: after each of the
   * owner's own unscoped pi-session turns it decides, in structured output only (a JSON object,
   * never prose), whether the turn holds something to remember. Unset: no decision runs, so
   * learning is off whatever `memory.learning.enabled` says. A small local model is the intended
   * choice: most turns cost one short structured call. When its digest is a measured one, the
   * automatic use check (#199 part 1, memory.experientialWeighting) runs on it by default.
   */
  backgroundDecisionModel?: string;
  /**
   * The "Background writer" (#317 phase 2), named as provider/model: writes a learned memory's text
   * when the decision model keeps something. Unset: the model that answered the turn writes it.
   */
  backgroundWriterModel?: string;
  /**
   * The agents a regular (non-admin) Console user may address by name
   * (`mindstone/<agentId>`). Unset: every configured agent. A list: those
   * agents, and always the agent with the id `default`; a request for any
   * other agent is refused (#779). A value that is not a list of
   * names limits them to `default`. The owner is not limited, and neither is
   * an App Engine run, whose agent is the one in its URL (#137).
   */
  nonOwnerAgents?: string[];
  /**
   * The models agents may use (#538), each written as provider/model. Unset: every model. The Console marks
   * the rest "not allowed" in `/admin/models`, and `mindstone doctor` flags an agent on a model outside the
   * list; that agent keeps working. Checked by modelAllowlist.
   */
  availableModels?: string[];
  /**
   * Delegation (#177): on the `pi-session` route, a `delegate` tool lets the agent hand a task to
   * another configured agent (or to itself, with a fresh context). The child runs one turn of that
   * agent on that agent's model. Its persona is that agent's own (`agents.<id>.persona`), with that
   * persona's skills; an agent with no persona of its own answers with the asking turn's persona.
   * Either way its skills, knowledge bases, tools, memory and audience are never more than the
   * asking turn had. Its reply comes back to the asking agent as outside content. A child can't
   * delegate. Off with `routing.pi.noExtensions`. Per-agent switches: `agents.<id>.delegation`.
   */
  delegation?: {
    /** Off when false. On by default for the owner's turns. */
    enabled?: boolean;
    /** The agents the owner can name. Unset: every configured agent. For a non-owner turn, the agents besides its own it can name. */
    agents?: string[];
    /**
     * Non-owner and tenant turns may delegate too. Off unless true. Such a turn can name the agent it
     * runs as and the agents in `agents`, only those it may address (routing.nonOwnerAgents).
     */
    nonOwner?: boolean;
    /** Children running at once for one turn. Defaults to 4. */
    maxConcurrent?: number;
    /** Children one turn may start. Defaults to 8. */
    maxPerTurn?: number;
    /** Children running at once across the whole gateway, whatever turn asked. Defaults to 8. */
    maxConcurrentTotal?: number;
    /** How long one child may take, in seconds. Defaults to 300. */
    timeoutSeconds?: number;
  };
  mock?: {
    responsePrefix?: string;
    /**
     * Smoke tests only: append every request the mock provider receives to this
     * file as one JSON line, so a test can assert what reached the model.
     */
    captureFile?: string;
    /** Smoke tests only: fail the turn when the last user message contains this text. */
    failWhenTextIncludes?: string;
    /** Smoke tests only: reply with whitespace-only text when the last user message contains this text. */
    emptyWhenTextIncludes?: string;
  };
  pi?: {
    /** Isolated Pi agent/config directory. Defaults to PI_CODING_AGENT_DIR. */
    agentDir?: string;
    /** Additional Pi extension module paths passed to DefaultResourceLoader. */
    additionalExtensionPaths?: string[];
    /** Additional Pi skill paths passed to DefaultResourceLoader. */
    additionalSkillPaths?: string[];
    /** Additional Pi prompt-template paths passed to DefaultResourceLoader. */
    additionalPromptTemplatePaths?: string[];
    /** Additional Pi theme paths passed to DefaultResourceLoader. */
    additionalThemePaths?: string[];
    /** Session-local Pi native compaction overrides for the isolated route. */
    compaction?: MindStonePiCompactionConfig;
    /** In-memory Pi SessionManager resume cap for long-running isolated sessions. */
    resumeCap?: MindStonePiResumeCapConfig;
    /** Disable Pi extension loading for this route. */
    noExtensions?: boolean;
    /** Disable Pi skill loading for this route. */
    noSkills?: boolean;
    /** Disable Pi prompt-template loading for this route. */
    noPromptTemplates?: boolean;
    /** Disable Pi theme loading for this route. */
    noThemes?: boolean;
    /** Disable Pi context-file loading for this route. */
    noContextFiles?: boolean;
    /**
     * Pi built-in tools for the local terminal only: `mindstone chat` and the TUI, run by the owner
     * on this machine. Any of read, bash, edit, write (Pi's default set). Defaults to none.
     * grep, find and ls stay off: Pi does not activate them by default, and they are always excluded here.
     * Built-in tools run unsandboxed as the local user and do not pass through MindStone
     * approvals, so each one is an explicit opt-in. MindStone's own extension tools are unaffected.
     * This setting never reaches a turn the gateway runs (HTTP, WebSocket, the Console, channels):
     * that is `gatewayBuiltinTools` (#49).
     * Unknown names and non-array values enable nothing.
     */
    builtinTools?: string[];
    /**
     * Pi built-in tools for turns the gateway runs: its HTTP and WebSocket surfaces (the Console,
     * WebChat, the OpenAI-compatible API) and every channel, for the owner's turns and for senders
     * listed in a channel's toolSenders. Same names as `builtinTools`. Defaults to none (#49).
     * A gateway turn can carry text from outside (a channel message, a web page, a document), so a
     * prompt-injected message can use whatever is enabled here. Enabling write or edit is effectively
     * enabling code execution as the gateway user: the model can rewrite this config (re-enabling
     * bash on the next turn) or drop a Pi extension into the agent dir that loads on the next turn.
     * Changing it from the Console needs the advanced-settings permission.
     */
    gatewayBuiltinTools?: string[];
    /**
     * Terminal chat only (`mindstone chat`, the TUI): load Pi resources from the workspace's own `.pi`
     * folder (project settings and packages, extensions, skills, prompts, themes, SYSTEM.md,
     * APPEND_SYSTEM.md) and ancestor `.agents/skills`. Defaults to false (#49). A turn the gateway runs
     * never loads them, whatever this says. Not covered by this switch: context files (AGENTS.md,
     * CLAUDE.md in the working directory and its parents), which `noContextFiles` controls; MindStone's
     * isolated agent dir (inside the working directory when workspace.root is unset); and the
     * configured additional*Paths.
     */
    trustProjectResources?: boolean;
  };
};

/**
 * Sandboxed shell (#218): when enabled, the owner's gateway turns run Pi's built-in tools (the names
 * in routing.pi.gatewayBuiltinTools, or all four when that is unset) in the sandbox container, never
 * on the gateway. Other gateway turns get no built-in tools while it is on. The terminal chat is not
 * affected. Changing any of it from the Console needs the advanced-settings permission. Where the
 * sandbox is and its token come from the gateway's environment (MINDSTONE_SANDBOX_URL,
 * MINDSTONE_SANDBOX_TOKEN_FILE; the Docker stack sets both), never from this config.
 */
export type MindStoneSandboxConfig = {
  /** Off unless true. */
  enabled?: boolean;
  /** A command's timeout when the model gives none, in seconds. Defaults to 300 (the sandbox caps it at 1800). */
  commandTimeoutSeconds?: number;
  /**
   * The sandbox's way out (#220): the egress proxy lets HTTPS (port 443) and plain HTTP (port 80)
   * through to these names only. `example.com` is that name; `*.example.com` any name under it (not
   * the name itself). Addresses, `localhost` and single names are never allowed, and nor is any name
   * that resolves to a private or reserved address. Empty or unset: nothing gets out. Additions
   * normally come through approvals (an approved `sandbox_egress` proposal).
   */
  egress?: { allow?: string[] };
};

export type MindStoneRunnerStreamConfig = {
  /** Persist selected AgentRunner.stream(...) events as transcript event entries. Defaults to false. */
  persistTranscriptEvents?: boolean;
  /** Stream event types to persist. Defaults to substrate_event only. */
  eventTypes?: string[];
  /** Maximum stream events to persist per turn. Defaults to 50. */
  maxEvents?: number;
};

export type MindStoneObservabilityConfig = {
  runnerStream?: MindStoneRunnerStreamConfig;
};

export type MindStoneInteractionDetail = "concise" | "balanced" | "detailed";
export type MindStoneRecommendationStyle = "direct" | "options_tradeoffs" | "ask_first";
export type MindStoneWorkStyle = "act_directly" | "plan_first" | "ask_first";
export type MindStoneApprovalMode = "standard" | "strict" | "custom";
export type MindStoneMemoryStyle = "propose_checkpoint_memories" | "minimal" | "ask_each_time";
export type MindStoneIdentityEmergenceMode = "defer" | "seed" | "custom";

export type MindStoneOnboardingIdentity = {
  mode?: MindStoneIdentityEmergenceMode;
  candidateName?: string;
  identityDirection?: string;
  namingNotes?: string;
  selectedAt?: string;
};

export type MindStoneOnboardingPreferences = {
  interactionDetail?: MindStoneInteractionDetail;
  recommendationStyle?: MindStoneRecommendationStyle;
  workStyle?: MindStoneWorkStyle;
  approvalMode?: MindStoneApprovalMode;
  approvalNotes?: string;
  interactionDetailNotes?: string;
  recommendationStyleNotes?: string;
  workStyleNotes?: string;
  memoryStyle?: MindStoneMemoryStyle;
  memoryStyleNotes?: string;
  setupNotes?: string;
  modelSetupNotes?: string;
  projectContext?: string;
  sensitiveContext?: string;
  selectedAt?: string;
};

export type MindStoneOnboardingConfig = {
  profile?: MindStoneSelectedProfile;
  preferences?: MindStoneOnboardingPreferences;
  identity?: MindStoneOnboardingIdentity;
};

export type MindStonePersonaRouteRuleConfig = {
  personaId: string;
  sessionKeyPrefix?: string;
  sourceChannel?: string;
  sourceSubstrate?: string;
};

export type MindStonePersonasConfigSection = {
  /** Statically activated persona id (route rules and an agent's own persona take precedence). */
  active?: string;
  /** Override the personas directory (defaults to <dataDir>/personas). */
  dir?: string;
  /** First matching rule wins; falls back to `active`. Not for an agent with its own persona (`agents.<id>.persona`). */
  routes?: MindStonePersonaRouteRuleConfig[];
};

export type MindStoneWorkflowRouteRuleConfig = {
  workflowId: string;
  sessionKeyPrefix?: string;
  sourceChannel?: string;
  sourceSubstrate?: string;
  messagePrefix?: string;
};

export type MindStoneWorkflowsConfigSection = {
  /** Statically selected workflow id (route rules take precedence). */
  active?: string;
  /** Override the workflows directory (defaults to <dataDir>/workflows). */
  dir?: string;
  /** First matching rule wins; falls back to `active`. */
  routes?: MindStoneWorkflowRouteRuleConfig[];
};

export type MindStoneSkillsConfigSection = {
  /** Override the skills directory (defaults to <dataDir>/skills; drafts live under <dir>/drafts). */
  dir?: string;
  /**
   * Skills load on demand (#342 item 5): the gateway's pi-session turns get a catalog of skills (one line each)
   * and the `skill_load` tool instead of every skill's full text. On unless set false; false puts every
   * skill's full text in the prompt, as before. No effect without pi-session or with routing.pi.noExtensions.
   */
  loadOnDemand?: boolean;
  /**
   * The "Available to turn on" block and the skill_describe tool (#462): turns that get skills also learn
   * what each skill that isn't on for the turn does, and how an Admin turns it on. On unless set false;
   * false leaves both out, so the agent knows only the skills that are on.
   */
  listAvailable?: boolean;
};

export type MindStoneKnowledgebasesConfigSection = {
  /** Override the knowledgebases directory (defaults to <dataDir>/knowledgebases). */
  dir?: string;
  recall?: {
    /** Include KB source summaries/pointers as Auto Recall documents. Defaults to true when KBs are indexed. */
    enabled?: boolean;
    /** Slots a turn keeps for KB sources ranked by meaning (#125 §5). 0 to 20; default 3; 0 turns meaning off. */
    maxResults?: number;
    /** Least cosine similarity, query to KB entry, for its source to be recalled by meaning. Default 0.5. */
    minSimilarity?: number;
  };
};

export type MindStoneConfig = {
  workspace?: { root?: string };
  sandbox?: MindStoneSandboxConfig;
  /** Files the agent hands the user (#219). */
  files?: {
    /** How long a stored file can be downloaded, in hours. Defaults to 24 (at most 720). */
    ttlHours?: number;
  };
  onboarding?: MindStoneOnboardingConfig;
  personas?: MindStonePersonasConfigSection;
  workflows?: MindStoneWorkflowsConfigSection;
  skills?: MindStoneSkillsConfigSection;
  knowledgebases?: MindStoneKnowledgebasesConfigSection;
  packs?: MindStonePacksConfigSection;
  gateway?: {
    host?: string;
    port?: number;
    auth?: GatewayAuthConfig;
    /**
     * Signed forwarded identity (#394, docs/gateway/SIGNED_IDENTITY.md): the Console's Ed25519 public keys,
     * `ed25519:<base64>`, one or two (two while a key is rotated). Set on the gateway host only. With a key here, or with
     * `multiUser.enabled` on, identity a request forwards is accepted only with a valid signature.
     */
    consoleIdentity?: { publicKeys?: string[] };
    http?: {
      chatCompletions?: { enabled?: boolean };
      responses?: { enabled?: boolean };
    };
  };
  agents?: Record<string, MindStoneAgentConfig>;
  channels?: Record<string, unknown>;
  session?: MindStoneSessionConfig;
  memory?: MindStoneMemoryConfig;
  contextManagement?: ContextManagementPolicy;
  routing?: MindStoneRoutingConfig;
  observability?: MindStoneObservabilityConfig;
  /** The usage ledger's price table and retention (#323). */
  usage?: MindStoneUsageConfig;
  /** The gateway's built-in tools' settings (#342): `web` is web_search and web_fetch; `todo` the plan tool; `kbSearch` is kb_search. */
  tools?: { web?: import("../tools/web-config.js").MindStoneWebToolsConfig; todo?: import("../tools/todo.js").MindStoneTodoConfig; kbSearch?: import("../tools/kb-search-config.js").MindStoneKbSearchToolConfig };
  /** Release checks (#322). */
  updates?: {
    /** Ask GitHub's releases API for a newer release. Default true; false makes no request at all (an install that shouldn't check on its own). */
    check?: boolean;
    /** Hours between checks. Default 24, from 1 to 168. */
    intervalHours?: number;
    /** The repository whose releases are checked, owner/name. Default MindStone-Agent/MindStone-Agent. */
    repo?: string;
  };
  /**
   * Data classification (#324, docs/operations/DATA_CLASSIFICATION_DESIGN.md). Off unless
   * `enabled` is true, and off changes nothing. Checked by resolveClassificationPolicy and reported
   * by `mindstone doctor`; not yet enforced anywhere (PR 1 is the policy core only).
   */
  classification?: MindStoneClassificationConfig;
  /**
   * Users' own agents (#391, docs/operations/MULTI_USER_AGENTS_DESIGN.md). Off unless `enabled` is true. Switched only
   * through core's applyUsersAgentsChange (#555: PUT /admin/users-agents and `mindstone config --section multiUser`),
   * never by a generic config write (not an editable section, and host-only inside any other). Off, nothing reads `<dataDir>/agents/index.json` and every agent's
   * data is where it is today. `maxAgentsPerUser` (default 5) is the most agents each owner may create through
   * /user/agents, Admins included; it moves to the User policy with #395.
   */
  multiUser?: { enabled?: boolean; maxAgentsPerUser?: number };
};
