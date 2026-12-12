import type { MindStoneConfig } from "../config/types.js";

/**
 * The routing modes that have a provider behind them. This is read off the gateway's `resolveProvider`,
 * which builds a provider for exactly these three modes (mock, pi-session, pi) and returns none for anything
 * else: no mode, "placeholder", or a value no mode uses. Those reach the gateway's placeholder path.
 */
export const CONFIGURED_ROUTING_MODES: readonly string[] = ["mock", "pi", "pi-session"];

/**
 * An install that has no model or routing set up (#561): its routing mode is not one with a provider, so
 * every chat reaches the placeholder path. A configured install (mock, pi, pi-session) never matches. A chat
 * on it can't be answered until setup is finished, and the answer must never read as a model provider failure.
 */
export function isSetupIncomplete(config: MindStoneConfig | undefined): boolean {
  const mode: string = config?.routing?.mode ?? "placeholder";
  return !CONFIGURED_ROUTING_MODES.includes(mode);
}

/** The HTTP status, error code and type a caller that is not the Console's chat gets while setup is unfinished. */
export const SETUP_INCOMPLETE_STATUS = 503;
export const SETUP_INCOMPLETE_CODE = "setup_incomplete";

/** What a regular User (who can't run setup) is told: exactly this, and never where setup is. */
export const SETUP_INCOMPLETE_USER_TEXT = "MindStone isn't set up yet. Ask your Admin to finish setup.";

/** Where an Admin finishes setup: the Console's settings page holds the Set up MindStone entry the banner opens; `mindstone onboard` is the CLI's. */
export const SETUP_INCOMPLETE_FIX = "Open MindStone settings in the Console and choose Set up MindStone to finish, or run mindstone onboard on the gateway host.";

/** What an Admin (or the owner's own client) is told. */
export const SETUP_INCOMPLETE_ADMIN_TEXT = `MindStone isn't set up yet. ${SETUP_INCOMPLETE_FIX}`;

/** The one line for a turn, by whether the asker can run setup. The same text on every surface. */
export function setupIncompleteText(audience: "owner" | "non_owner" | string): string {
  return audience === "owner" ? SETUP_INCOMPLETE_ADMIN_TEXT : SETUP_INCOMPLETE_USER_TEXT;
}
