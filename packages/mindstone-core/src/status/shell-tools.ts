import type { MindStoneConfig } from "../config/index.js";
import { PI_ENABLEABLE_BUILTIN_TOOL_NAMES, enabledPiBuiltinTools } from "./pi-session-safety.js";

/**
 * Shell tools for the agent: the admin's one setting for Pi's built-in tools (read, bash, edit, write)
 * on turns the gateway runs. It is a view over two existing settings, written together so they never
 * disagree:
 * - "off": `sandbox.enabled` false and `routing.pi.gatewayBuiltinTools` [] (no built-ins on gateway turns).
 * - "sandbox": `sandbox.enabled` true and `gatewayBuiltinTools` removed, so the admin's turns run all four
 *   in the sandbox container (#218). Removed rather than listed: if the sandbox is later turned off some
 *   other way, an unset `gatewayBuiltinTools` means none, so nothing widens to the server.
 * - "server": `sandbox.enabled` false and `gatewayBuiltinTools` all four, run on the gateway, unsandboxed,
 *   as the gateway user (#49).
 * Any other combination (a partial list) reads as "custom" and is left alone until the admin picks a mode.
 * The terminal chat's own `routing.pi.builtinTools` is never touched.
 */
export type ShellToolsMode = "off" | "sandbox" | "server";

export type ShellToolsView = {
  mode: ShellToolsMode | "custom";
  /** The built-ins gateway turns get in this mode (in the sandbox, or on the server). */
  tools: string[];
  /** `routing.pi.builtinTools`: the terminal chat's built-ins (mindstone chat, the TUI). */
  terminalTools: string[];
  /**
   * The terminal setting has built-ins while the gateway setting was never written: usually a config from
   * before the two were split (#49), where `builtinTools` also covered the Console (it can also be a terminal-only
   * choice; the setting can't tell). Gateway turns get none; the doctor says how to turn them on. Nothing is
   * widened automatically.
   */
  carryOver: boolean;
};

export const SHELL_TOOLS_MODES: readonly ShellToolsMode[] = ["off", "sandbox", "server"];

export function isShellToolsMode(value: unknown): value is ShellToolsMode {
  return typeof value === "string" && (SHELL_TOOLS_MODES as readonly string[]).includes(value);
}

export function shellToolsView(config: MindStoneConfig | undefined): ShellToolsView {
  const configured: unknown = config?.routing?.pi?.gatewayBuiltinTools;
  const terminalTools = enabledPiBuiltinTools(config?.routing?.pi?.builtinTools);
  const sandboxOn = config?.sandbox?.enabled === true;
  const carryOver = !sandboxOn && configured === undefined && terminalTools.length > 0;
  if (sandboxOn) {
    const tools = configured === undefined ? [...PI_ENABLEABLE_BUILTIN_TOOL_NAMES] : enabledPiBuiltinTools(configured);
    const mode: ShellToolsView["mode"] = tools.length === 0 ? "off" : tools.length === PI_ENABLEABLE_BUILTIN_TOOL_NAMES.length ? "sandbox" : "custom";
    return { mode, tools, terminalTools, carryOver };
  }
  const tools = enabledPiBuiltinTools(configured);
  const all = PI_ENABLEABLE_BUILTIN_TOOL_NAMES.every((name) => tools.includes(name));
  const mode: ShellToolsView["mode"] = tools.length === 0 ? "off" : all ? "server" : "custom";
  return { mode, tools, terminalTools, carryOver };
}

/** The config with `mode` written into `sandbox.enabled` and `routing.pi.gatewayBuiltinTools`; nothing else changes. */
export function applyShellToolsMode(config: MindStoneConfig, mode: ShellToolsMode): MindStoneConfig {
  const sandbox = { ...(config.sandbox ?? {}), enabled: mode === "sandbox" };
  const routing = { ...(config.routing ?? {}) } as NonNullable<MindStoneConfig["routing"]>;
  const pi = { ...(routing.pi ?? {}) } as NonNullable<NonNullable<MindStoneConfig["routing"]>["pi"]>;
  if (mode === "sandbox") delete pi.gatewayBuiltinTools;
  else pi.gatewayBuiltinTools = mode === "server" ? [...PI_ENABLEABLE_BUILTIN_TOOL_NAMES] : [];
  routing.pi = pi;
  return { ...config, sandbox, routing };
}
