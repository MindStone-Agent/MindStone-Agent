#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
CONFIG="$TMP_DIR/config.json"

cd "$ROOT"
MINDSTONE_AGENT_ROOT="$ROOT" MINDSTONE_AGENT_CONFIG="$CONFIG" npx tsx <<'TS'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { runMindStoneOnboardingWizard, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";

const configPath = process.env.MINDSTONE_AGENT_CONFIG!;
const identityPath = resolve(dirname(configPath), "agents/default/IDENTITY.md");
const userPath = resolve(dirname(configPath), "agents/default/USER.md");
mkdirSync(dirname(identityPath), { recursive: true });
writeFileSync(identityPath, "# Default MindStone Agent\n\nThis is a placeholder identity for a newly initialized MindStone-Agent runtime.\nReplace it during onboarding with the agent's real identity.\n");
writeFileSync(userPath, "# User Context\n\nThis is placeholder user context for a newly initialized MindStone-Agent runtime.\nReplace it during onboarding with approved user/project context.\n");
const texts = [
  "MindStone-Agent rebuild on isolated Pi with Gateway, onboarding, memory, and channel work.",
  "help build and operate MindStone-Agent",
  "Clint prefers truthful, verified work and no destructive changes without approval.",
];
const selects = [
  "integration_builder",
  "balanced",
  "direct",
  "act_directly",
  "standard",
  "propose_checkpoint_memories",
  "none",
  "defer",
  "quickstart",
  "skip",
];
const confirms = [true, true, true];

const prompter: MindStonePrompter = {
  intro: async () => undefined,
  outro: async () => undefined,
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};

const result = await runMindStoneOnboardingWizard(prompter, { configPath, showHeader: false });
if (!result.wrote) throw new Error("Onboarding did not write config");
if (!result.identityCreated) throw new Error("Onboarding did not create identity file");
if (!result.userCreated) throw new Error("Onboarding did not create user file");
if (!result.identityActivated) throw new Error("Onboarding did not activate the first working identity");
if (texts.length || selects.length || confirms.length) throw new Error("Smoke prompt queues were not fully consumed");

const config = JSON.parse(readFileSync(result.path, "utf-8")) as any;
if (config.routing?.mode !== "placeholder") throw new Error("QuickStart placeholder routing mode was not written");
if (config.gateway?.auth?.mode !== "none") throw new Error("QuickStart gateway auth mode was not written");
if (config.contextManagement?.mode !== "sliding_window") throw new Error("Context mode was not written");
if (config.memory?.autoRecall !== true) throw new Error("QuickStart memory autoRecall should default to on (#106)");
if (config.session?.mode !== "single" || config.session?.defaultSessionKey !== "agent:default:main") throw new Error("QuickStart session policy was not written");
if (config.onboarding?.profile?.id !== "integration_builder") throw new Error("Selected onboarding profile was not written");
if (config.onboarding?.preferences?.interactionDetail !== "balanced") throw new Error("Interaction preference was not written");
if (config.onboarding?.preferences?.recommendationStyle !== "direct") throw new Error("Recommendation preference was not written");
if (config.onboarding?.preferences?.projectContext !== "MindStone-Agent rebuild on isolated Pi with Gateway, onboarding, memory, and channel work.") throw new Error("Project context preference was not written");
if (config.onboarding?.identity?.mode !== "defer") throw new Error("Identity emergence mode was not written");
if (config.agents?.default?.profileId !== "integration_builder") throw new Error("Agent profileId was not written");

if (!existsSync(identityPath)) throw new Error("Identity file does not exist");
if (!existsSync(userPath)) throw new Error("User file does not exist");
const identity = readFileSync(identityPath, "utf-8");
const user = readFileSync(userPath, "utf-8");
if (!identity.includes("This identity was synthesized by `mindstone identity activate`")) throw new Error("Activated identity content missing");
if (!identity.includes("# MindStone Integration Builder")) throw new Error("Activated identity name missing");
if (!identity.includes("Profile: Integration Builder")) throw new Error("Identity profile seed missing");
if (!identity.includes("Interaction detail: balanced")) throw new Error("Identity preference seed missing");
if (!identity.includes("Identity emergence mode: defer")) throw new Error("Identity emergence seed missing");
// Non-owner turns get IDENTITY.md, so the owner's words and host paths stay in USER.md and the config.
for (const ownerWords of ["MindStone-Agent rebuild", "help build and operate", "Clint prefers truthful"]) {
  if (identity.includes(ownerWords)) throw new Error(`Activated identity carries the owner's words: ${ownerWords}`);
}
if (identity.includes(dirname(configPath))) throw new Error("Activated identity carries a host path");
if (!user.includes("Base profile: Integration Builder")) throw new Error("User profile seed missing");
if (!user.includes("Project/domain context: MindStone-Agent rebuild")) throw new Error("User project context missing");
if (!user.includes("Clint prefers truthful")) throw new Error("User scaffold content missing");
if (!existsSync(`${identityPath}.pre-onboarding-placeholder.bak`)) throw new Error("Identity placeholder backup missing");
if (!existsSync(`${userPath}.pre-onboarding-placeholder.bak`)) throw new Error("User placeholder backup missing");

TS

# Manual setup on an install the setup wizard made with an agent id that isn't one folder name, in both places it writes
# it (the default agent and the agent's key, with its own files): an id already in the config isn't counted against
# setup, so the profile, preferences and identity are applied. Prompts answer with each one's default, except: the
# risk notice and every write are accepted, Manual is chosen, and no model source or embedding provider is set (so
# nothing is asked of a model server).
MANUAL_DIR="$TMP_DIR/manual"
mkdir -p "$MANUAL_DIR"
MINDSTONE_AGENT_ROOT="$ROOT" MINDSTONE_AGENT_CONFIG="$MANUAL_DIR/config.json" npx tsx <<'TS'
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { runMindStoneOnboardingWizard, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";

const configPath = process.env.MINDSTONE_AGENT_CONFIG!;
const folder = resolve(dirname(configPath), "agents/team/a");
mkdirSync(folder, { recursive: true });
writeFileSync(resolve(folder, "IDENTITY.md"), "# Default MindStone Agent\n\nThis is a placeholder identity for a newly initialized MindStone-Agent runtime.\nReplace it during onboarding with the agent's real identity.\n");
writeFileSync(resolve(folder, "USER.md"), "# User Context\n\nThis is placeholder user context for a newly initialized MindStone-Agent runtime.\nReplace it during onboarding with approved user/project context.\n");
writeFileSync(configPath, `${JSON.stringify({
  workspace: { root: "." },
  gateway: { host: "127.0.0.1", port: 18789, auth: { mode: "none" } },
  routing: { mode: "placeholder", defaultAgentId: "team/a" },
  agents: { "team/a": { id: "team/a", identityPath: "agents/team/a/IDENTITY.md", userPath: "agents/team/a/USER.md" } },
}, null, 2)}\n`);
const choices: Record<string, string> = { "Setup depth": "manual", "Set up a model source now?": "skip", "Embedding provider": "unset" };
const prompter: MindStonePrompter = {
  intro: async () => undefined,
  outro: async () => undefined,
  note: async () => undefined,
  confirm: async () => true,
  select: async <T extends string>({ message, options, initialValue }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const wanted = Object.hasOwn(choices, message) ? choices[message] : (initialValue ?? options[0]!.value);
    const found = options.find((option) => option.value === wanted);
    if (!found) throw new Error(`Selection not available for "${message}": ${wanted}`);
    return found.value;
  },
  text: async ({ initialValue }: { message: string; initialValue?: string }) => initialValue ?? "",
};
const result = await runMindStoneOnboardingWizard(prompter, { configPath, showHeader: false });
if (!result.wrote) throw new Error("Manual onboarding with an agent id already in the config did not write the config");
const config = JSON.parse(readFileSync(configPath, "utf-8")) as any;
if (!config.onboarding?.profile?.id) throw new Error("Manual onboarding with an agent id already in the config did not apply the profile");
if (!config.onboarding?.identity?.mode) throw new Error("Manual onboarding with an agent id already in the config did not apply the identity choice");
if (config.routing?.defaultAgentId !== "team/a" || !config.agents?.["team/a"]) throw new Error("Manual onboarding changed the agent id it was given");
console.log("manual onboard with an agent id already in the config: ok");
TS
echo "onboard smoke passed: $CONFIG"
