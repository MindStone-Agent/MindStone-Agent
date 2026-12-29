import { existsSync } from "node:fs";
import { resolve } from "node:path";
import type { MindStoneConfig } from "../config/index.js";

/** The Pi built-ins a routing setting can enable: Pi's default active set (vendor/pi coding-agent sdk.ts defaultActiveToolNames). */
export const PI_ENABLEABLE_BUILTIN_TOOL_NAMES = ["read", "bash", "edit", "write"] as const;

/**
 * The built-ins a routing setting actually enables: known, enableable names only. Anything else
 * (a non-array, a typo, a near-miss) enables nothing. The gateway's session executor, status and
 * doctor all read the setting through this one function.
 */
export function enabledPiBuiltinTools(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return value.filter((name): name is string => (PI_ENABLEABLE_BUILTIN_TOOL_NAMES as readonly string[]).includes(name as string));
}

export type PiSessionSafetyStatus = {
  routingMode: string;
  active: boolean;
  isolatedAgentDir?: string;
  isolatedSessionDir?: string;
  /**
   * The agent dir is $HOME/.pi/agent, the one a plain Pi install shares. False when that dir is the
   * container's own (globalDirIsContainersOwn): every reader (the doctor, status, the Console's System
   * Status page) treats this as "not isolated".
   */
  usesGlobalPiAgentDir: boolean;
  /**
   * The agent dir is $HOME/.pi/agent, but inside a container (/.dockerenv) and exactly the dir the
   * image or compose file configured (PI_CODING_AGENT_DIR): in the Docker stack that is the stack's
   * own named volume, which no other Pi install shares (#242). Not a fail.
   */
  globalDirIsContainersOwn: boolean;
  resumeCap: {
    enabled: boolean;
    maxEntries: number;
    dropErrorTurns: boolean;
  };
  compaction: {
    reserveTokensFloor: number;
    safeguardFallback: boolean;
    /** routing.pi.compaction.enabled is false and MindStone's extensions load: Pi's threshold compaction is off (#507). */
    thresholdCompactionOff: boolean;
    /** routing.pi.compaction.enabled is false with routing.pi.noExtensions: no effect, threshold compaction stays on. */
    thresholdCompactionIgnored: boolean;
    /** The route's context mode: sliding_window or auto_compact (#507: the doctor's warning names what is left). */
    contextMode: string;
  };
  /**
   * Pi built-in tools enabled per surface (#49): `local` is routing.pi.builtinTools (the terminal
   * chat and TUI), `gateway` is routing.pi.gatewayBuiltinTools (every turn the gateway runs).
   */
  builtinTools: { local: string[]; gateway: string[] };
  /** routing.pi.trustProjectResources: Pi resources load from the workspace's own .pi folder. */
  projectResourcesTrusted: boolean;
};

const DEFAULT_PI_SESSION_RESUME_CAP_MAX_ENTRIES = 800;
const DEFAULT_PI_COMPACTION_RESERVE_TOKENS_FLOOR = 20_000;

function nonNegativeInt(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? Math.floor(value) : undefined;
}

export function getPiSessionSafetyStatus(input: {
  config?: MindStoneConfig;
  piAgentDir: string;
  piSessionDir: string;
  homeDir?: string;
  /** PI_CODING_AGENT_DIR as the process sees it; defaults to process.env. */
  configuredAgentDir?: string;
  /** Running in a Docker container; defaults to whether /.dockerenv exists. */
  inContainer?: boolean;
}): PiSessionSafetyStatus {
  const routingMode = input.config?.routing?.mode ?? "placeholder";
  const configuredResumeCap = input.config?.routing?.pi?.resumeCap;
  const configuredCompaction = input.config?.routing?.pi?.compaction;
  const homeDir = input.homeDir ?? process.env.HOME;
  const globalPiAgentDir = homeDir ? `${homeDir.replace(/\/$/, "")}/.pi/agent` : undefined;
  const isolatedAgentDir = input.config?.routing?.pi?.agentDir ?? input.piAgentDir;
  // Compared as resolved paths, so a trailing slash or a "." doesn't hide the global dir.
  const isGlobalPath = Boolean(globalPiAgentDir && isolatedAgentDir && resolve(isolatedAgentDir) === resolve(globalPiAgentDir));
  const configuredAgentDir = "configuredAgentDir" in input ? input.configuredAgentDir : process.env.PI_CODING_AGENT_DIR;
  const inContainer = input.inContainer ?? existsSync("/.dockerenv");
  const globalDirIsContainersOwn = isGlobalPath && inContainer && Boolean(configuredAgentDir) && resolve(isolatedAgentDir) === resolve(configuredAgentDir!);
  return {
    routingMode,
    active: routingMode === "pi-session",
    isolatedAgentDir,
    isolatedSessionDir: input.piSessionDir,
    usesGlobalPiAgentDir: isGlobalPath && !globalDirIsContainersOwn,
    globalDirIsContainersOwn,
    resumeCap: {
      enabled: configuredResumeCap?.enabled !== false,
      maxEntries: nonNegativeInt(configuredResumeCap?.maxEntries) ?? DEFAULT_PI_SESSION_RESUME_CAP_MAX_ENTRIES,
      dropErrorTurns: configuredResumeCap?.dropErrorTurns !== false,
    },
    compaction: {
      reserveTokensFloor: nonNegativeInt(configuredCompaction?.reserveTokensFloor) ?? DEFAULT_PI_COMPACTION_RESERVE_TOKENS_FLOOR,
      safeguardFallback: configuredCompaction?.safeguardFallback === true,
      thresholdCompactionOff: configuredCompaction?.enabled === false && input.config?.routing?.pi?.noExtensions !== true,
      thresholdCompactionIgnored: configuredCompaction?.enabled === false && input.config?.routing?.pi?.noExtensions === true,
      contextMode: input.config?.contextManagement?.mode === "auto_compact" ? "auto_compact" : "sliding_window",
    },
    builtinTools: {
      local: enabledPiBuiltinTools(input.config?.routing?.pi?.builtinTools),
      gateway: enabledPiBuiltinTools(input.config?.routing?.pi?.gatewayBuiltinTools),
    },
    projectResourcesTrusted: input.config?.routing?.pi?.trustProjectResources === true,
  };
}
