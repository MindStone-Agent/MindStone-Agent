import type { MindStoneConfig } from "../config/types.js";

/**
 * An install that has no model or routing set up (#561): `routing.mode` is unset or "placeholder".
 * It is the one condition under which the gateway has no provider to ask (the placeholder route),
 * so a configured install (mock, pi, pi-session) never matches. A chat on it can't be answered
 * until setup is finished, and the answer must never read as a model provider failure.
 */
export function isSetupIncomplete(config: MindStoneConfig | undefined): boolean {
  const mode = config?.routing?.mode ?? "placeholder";
  return mode === "placeholder";
}

/** The HTTP status, error code and type a caller that is not the Console's chat gets while setup is unfinished. */
export const SETUP_INCOMPLETE_STATUS = 503;
export const SETUP_INCOMPLETE_CODE = "setup_incomplete";

/** What a regular User (who can't run setup) is told: exactly this, and never where setup is. */
export const SETUP_INCOMPLETE_USER_TEXT = "MindStone isn't set up yet. Ask your Admin to finish setup.";

/** Where an Admin finishes setup: the Console's settings page holds the Set up MindStone entry the banner opens. */
export const SETUP_INCOMPLETE_FIX = "Open MindStone settings in the Console and choose Set up MindStone to finish.";

/** What an Admin (or the owner's own client) is told. */
export const SETUP_INCOMPLETE_ADMIN_TEXT = `MindStone isn't set up yet. ${SETUP_INCOMPLETE_FIX}`;

/** The one line for a turn, by whether the asker can run setup. The same text on every surface. */
export function setupIncompleteText(audience: "owner" | "non_owner" | string): string {
  return audience === "owner" ? SETUP_INCOMPLETE_ADMIN_TEXT : SETUP_INCOMPLETE_USER_TEXT;
}
