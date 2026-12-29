/**
 * Tools and connectors that are off on this install (#462), for the owner's tools statement: what each does and
 * where an Admin turns it on, so the agent names the setting instead of only saying it can't. Read from the
 * config only; nothing here turns anything on. Only things an Admin can turn on are listed, and only the ones
 * that are off for the owner's turns.
 */
import { shellToolsView, webToolsSettings, type MindStoneConfig } from "@mindstone-agent/core";
import type { OffTool } from "./pi-tools-statement-extension.js";

const SETTINGS = "on the MindStone settings page of the MindStone Console";

function channelOn(config: MindStoneConfig | undefined, id: string): boolean {
  const channel = (config?.channels as Record<string, { enabled?: unknown } | undefined> | undefined)?.[id];
  return Boolean(channel && typeof channel === "object" && channel.enabled !== false);
}

/** What is off for the owner's gateway turns on this install, in the order the statement names them. */
export function offToolsForOwner(config: MindStoneConfig | undefined): OffTool[] {
  const off: OffTool[] = [];
  // routing.pi.noExtensions is the Admin's "no tools" switch: every tool is off on purpose, and the statement says so.
  if (config?.routing?.mode !== "pi-session" || config?.routing?.pi?.noExtensions === true) return off;
  if (shellToolsView(config).mode === "off") {
    off.push({ name: "Shell tools", what: "run commands and read, write and edit files", where: `turned on ${SETTINGS}, under Shell tools for the agent (it needs advanced settings)` });
  }
  const web = webToolsSettings(config);
  if (!web.enabled || !web.audiences.includes("owner")) {
    off.push({ name: "Web search and pages", what: "search the web and read web pages", where: `turned on ${SETTINGS}, under Web search and pages` });
  } else if (!web.search) {
    off.push({ name: "Web search", what: "search the web (reading a given page works now)", where: `a search provider is set ${SETTINGS}, under Web search and pages` });
  }
  if (!channelOn(config, "teams")) {
    off.push({ name: "Microsoft Teams", what: "talk to the agent from Teams", where: `set up ${SETTINGS}, under Microsoft Teams` });
  }
  if (!channelOn(config, "email")) {
    off.push({ name: "Email connector", what: "read incoming email and send replies once approved", where: "set up by an Admin on the gateway host (the email connector)" });
  }
  if (!channelOn(config, "calendar")) {
    off.push({ name: "Google Calendar connector", what: "create and change calendar events once approved", where: "set up by an Admin on the gateway host (the calendar connector)" });
  }
  return off;
}
