#!/usr/bin/env node
// The stack installer's Users' agents step (#555): install-stack.sh --users-agents on|off and install-stack.ps1
// -UsersAgents On|Off run this in the MindStone-Agent image they just built, against the install's gateway volume,
// before the stack starts. It sets Users' agents for a fresh install only, through core's applyUsersAgentsChange with
// source "installer": the same checks, migration and audit as the Console's switch and `mindstone config`.
//
//   node scripts/stack-users-agents.mjs check on|off   with the image's node only (no entrypoint): writes nothing.
//     On a fresh volume: planned by core's planUsersAgentsChange on the config the entrypoint writes for a new volume,
//     with the Console's key as the installer gives it (MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS). No usable key to turn
//     on: core's sentence. When the plan passes, it first prints what the plan does, by its actions, as
//     `mindstone config` does: turned_on is core's USERS_AGENTS_TEXT.turnOnBeforeFirstStart (nothing runs yet, so
//     nothing restarts), turned_off is turnOff, and no action (off, the default on a new volume) prints nothing. One
//     "USERS_AGENTS_SAYS <sentence>" line each, for the installer to show before it applies; a refusal prints none.
//     On a volume that already holds a gateway config (an install that has started before, switched in the Console
//     or with `mindstone config`): core plans the change on that config, and only a plan that passes with no action
//     (a rerun with the value it already has) goes ahead, answered with "unchanged":true and nothing to say. A real
//     change, a refusal, or a config that can't be read as JSON is refused with the existing-install sentence.
//   node scripts/stack-users-agents.mjs apply on|off   through the entrypoint (which writes config.json and the
//     Console's key first): core's applyUsersAgentsChange, its audit lines in the gateway's admin audit log.
//   node scripts/stack-users-agents.mjs text existing  the existing-install sentence (the installers print it too).
//
// The last line printed is the answer: "USERS_AGENTS_OK <json>" (exit 0), or "USERS_AGENTS_REFUSED <code> <sentence>"
// (exit 1). A usage error exits 2. Reads the built core (npm run build:mindstone first).
import { lstatSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

/** The sentence for an install whose gateway volume already holds a config (#555 Q9). */
const EXISTING_INSTALL_TEXT =
  "This install's gateway already has a config, so the installer doesn't change Users' agents here. Turn them on or off in the Console (Settings, Users' agents), or on the gateway host with mindstone config --section multiUser (on the Docker stack: docker compose exec gateway ./scripts/mindstone config --section multiUser). Nothing was changed.";

const answer = (line, code) => {
  console.log(line);
  process.exitCode = code;
};
const refuse = (code, text) => answer(`USERS_AGENTS_REFUSED ${code} ${text}`, 1);

const [mode, value] = process.argv.slice(2);
if (mode === "text" && value === "existing") {
  console.log(EXISTING_INSTALL_TEXT);
} else if ((mode !== "check" && mode !== "apply") || (value !== "on" && value !== "off")) {
  console.error("Usage: node scripts/stack-users-agents.mjs check|apply on|off");
  process.exitCode = 2;
} else {
  const core = await import(pathToFileURL(join(ROOT, "packages/mindstone-core/dist/index.js")).href);
  const paths = core.runtimePathsFromEnv(process.env);
  // As the entrypoint names it: an empty MINDSTONE_AGENT_CONFIG is no setting.
  const configPath = resolve(process.env.MINDSTONE_AGENT_CONFIG || join(paths.dataDir, "config.json"));
  const change = { enabled: value === "on" };
  const facts = { source: "installer", env: process.env };
  if (mode === "check") {
    // A config already there (a link included, even one that dangles, as init-runtime counts it), or one whose
    // presence can't be read, is an install the installer doesn't switch: only a rerun that changes nothing goes ahead.
    let present = true;
    try {
      lstatSync(configPath);
    } catch (error) {
      present = !(error && error.code === "ENOENT");
    }
    if (present) {
      // An install that has started before (#555): a rerun of the same command is fine when it changes nothing. Core
      // plans the change on the config as it is (read as the switch reads it); a plan that passes with no action is
      // answered as unchanged, with nothing to say, and the installer applies nothing. Anything else is refused.
      const loaded = core.loadMindStoneConfig(configPath);
      const current = loaded.exists && !loaded.error ? core.planUsersAgentsChange(loaded.config, change, facts, paths.dataDir) : undefined;
      if (current && current.ok && current.actions.length === 0) {
        answer(`USERS_AGENTS_OK ${JSON.stringify({ mode, enabled: current.after.enabled, actions: [], unchanged: true })}`, 0);
      } else {
        refuse("existing_install", EXISTING_INSTALL_TEXT);
      }
    } else {
      // The config the entrypoint writes on a new volume, as far as the plan reads it: the Console's key as the
      // installer passes it, the one it has just set up and writes to gateway.env after this step (set: those keys;
      // empty or absent: none).
      const keys = process.env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS;
      const entries = keys ? keys.split(",").map((entry) => entry.trim()) : [];
      const config = entries.length > 0 ? { gateway: { consoleIdentity: { publicKeys: entries } } } : {};
      const plan = core.planUsersAgentsChange(config, change, facts, paths.dataDir);
      if (!plan.ok) {
        refuse(plan.code, plan.text);
      } else {
        // What the plan does, in core's own sentences (#555), for the installer to show before it applies: only when
        // the plan passed, so a refusal says nothing of a change that won't happen, and by the plan's actions, as
        // `mindstone config` says them, so a change that does nothing says nothing. Before the first start nothing
        // runs, so turning on says turnOn without its restart sentence.
        const says = plan.actions.includes("turned_on") ? core.USERS_AGENTS_TEXT.turnOnBeforeFirstStart : plan.actions.includes("turned_off") ? core.USERS_AGENTS_TEXT.turnOff : [];
        for (const line of says) console.log(`USERS_AGENTS_SAYS ${line}`);
        answer(`USERS_AGENTS_OK ${JSON.stringify({ mode, enabled: plan.after.enabled, actions: plan.actions, migrate: plan.migrate })}`, 0);
      }
    }
  } else {
    const result = await core.applyUsersAgentsChange({
      configPath,
      dataDir: paths.dataDir,
      change,
      facts,
      userId: null,
      audit: (event) => {
        core.appendUsersAgentsAudit(paths.dataDir, event);
      },
    });
    if (!result.ok) refuse(result.code, result.text);
    else answer(`USERS_AGENTS_OK ${JSON.stringify({ mode, enabled: result.after.enabled, actions: result.actions, migration: result.migration })}`, 0);
  }
}
