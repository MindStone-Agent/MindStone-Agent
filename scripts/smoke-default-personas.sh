#!/usr/bin/env bash
# Built-in personas, seeded once and inactive, with their built-in skills (persona/defaults.ts).
#   P1. seedDefaultMindStonePersonas, on the build's own assets: a fresh install gets every built-in persona (each
#       loads, with its PERSONA.md, metadata and skills list) and every built-in skill they list, remembered; a second
#       run adds nothing; a deleted persona stays deleted; a persona already there under a built-in's id is kept as
#       it is and its skills aren't installed; an id the config names is never filled in; a skill the caller says was
#       uninstalled before isn't installed (the persona still is), nor is a default skill seeded once and gone since
#       (qa removed by an admin), and a removed skill is left off the persona's list; an installed skill, or any folder
#       already in the skills folder under a listed id, is never replaced.
#   P2. On test assets: a persona listing a skill that isn't a built-in is skipped and not remembered; one whose skills
#       don't fit the prompt budget is skipped and not remembered (a later run with room adds it); an invalid one is
#       skipped; only the known files are copied.
#   P3. The assets: every built-in persona loads, lists at least one skill, and lists only built-in skills.
#   P4. A gateway on a fresh runtime adds the built-in personas inactive (persona discovery lists them, the config's
#       active persona stays unset), their skills are installed off by default (#462: only qa is on), logs and audits both
#       as the system's; restarted after a
#       persona was deleted, doesn't bring it back.
# Binds gateway port base+89.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-default-personas-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 89))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
cd "${PROJECT_ROOT}"
echo "== Built-in personas smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

node --input-type=module <<'JS' || fail "units"
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
const bad = [];
const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), "ms-default-personas-"));
const ids = core.builtinPersonaIds();
const builtinSkills = new Set(core.builtinMindStoneSkills().map((s) => s.artifact.id));

// P3. The assets.
if (!ids.includes("business-development") || !ids.includes("personal-assistant")) bad.push("P3 the built-in personas are missing: " + ids.join(", "));
for (const id of ids) {
  const loaded = core.loadMindStonePersona(core.builtinPersonasDir(), id);
  if (!loaded.ok) { bad.push(`P3 ${id} doesn't load: ${loaded.error}`); continue; }
  if (!loaded.persona.skills.length) bad.push(`P3 ${id} lists no skills`);
  for (const s of loaded.persona.skills) if (!builtinSkills.has(s)) bad.push(`P3 ${id} lists ${s}, not a built-in skill`);
  if (!loaded.persona.description) bad.push(`P3 ${id} has no description`);
}
const listed = new Set(ids.flatMap((id) => core.loadMindStonePersona(core.builtinPersonasDir(), id).persona?.skills ?? []));

// P1. A fresh install.
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  const r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true });
  if (r.installed.join() !== ids.join()) bad.push("P1 not every built-in persona was added: " + JSON.stringify(r));
  for (const s of listed) if (!fs.existsSync(path.join(S, s, "skill.json"))) bad.push("P1 a listed skill wasn't installed: " + s);
  const found = core.discoverMindStonePersonas(P);
  if (found.length !== ids.length || found.some((p) => p.error)) bad.push("P1 the added personas don't load: " + JSON.stringify(found));
  if (JSON.parse(fs.readFileSync(path.join(P, "defaults-seeded.json"), "utf8")).seeded.join() !== ids.join()) bad.push("P1 the seeded file doesn't list them");
  const again = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true });
  if (again.installed.length || again.skillsInstalled.length) bad.push("P1 a second run added something: " + JSON.stringify(again));
  fs.rmSync(path.join(P, "personal-assistant"), { recursive: true });
  core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true });
  if (fs.existsSync(path.join(P, "personal-assistant"))) bad.push("P1 a deleted persona came back");
}
// P1. A persona already there under a built-in's id (an admin's), in another case too.
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  fs.mkdirSync(path.join(P, "Personal-Assistant"), { recursive: true });
  fs.writeFileSync(path.join(P, "Personal-Assistant", "PERSONA.md"), "# Mine\n");
  let r = { installed: [], seeded: [] };
  try {
    r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true });
  } catch (error) {
    bad.push("P1 seeding beside an existing persona threw (it would stop every other persona being added): " + error.message);
  }
  if (fs.readFileSync(path.join(P, "Personal-Assistant", "PERSONA.md"), "utf8") !== "# Mine\n") bad.push("P1 an existing persona was overwritten");
  if (r.installed.includes("personal-assistant") || fs.existsSync(path.join(S, "email-triage"))) bad.push("P1 a persona already there still got the built-in, or its skills: " + JSON.stringify(r));
  if (!r.seeded.includes("personal-assistant")) bad.push("P1 a persona already there isn't counted as seeded");
}
// P1. An id the config names: never filled in.
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  const r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true, referencedPersonaIds: new Set(["business-development"]) });
  if (fs.existsSync(path.join(P, "business-development")) || r.installed.includes("business-development")) bad.push("P1 an id the config names was filled in (it would be active at once)");
  if (!r.installed.includes("personal-assistant")) bad.push("P1 the other persona wasn't added beside a referenced id");
}
// P1. A skill uninstalled before stays uninstalled; an installed one is never replaced.
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  const custom = { id: "meeting-notes", label: "My notes", description: "Mine.", whenToUse: ["mine"], outputs: ["mine"], safetyNotes: ["mine"], origin: "custom" };
  core.writeInstalledMindStoneSkill(S, custom, "# Mine\n");
  const r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true, uninstalledBefore: (id) => id === "email-triage" });
  if (fs.existsSync(path.join(S, "email-triage"))) bad.push("P1 a skill uninstalled before was installed again");
  if (!r.installed.includes("personal-assistant")) bad.push("P1 the persona wasn't added because one of its skills was uninstalled before");
  if (!fs.readFileSync(path.join(S, "meeting-notes", "SKILL.md"), "utf8").includes("# Mine")) bad.push("P1 an installed skill was replaced");
}
// P1. A default skill seeded once and gone since (qa, removed by an admin): not installed again for a persona.
{
  const A = tmp();
  fs.mkdirSync(path.join(A, "with-qa"), { recursive: true });
  fs.writeFileSync(path.join(A, "with-qa", "PERSONA.md"), "# Q\n");
  fs.writeFileSync(path.join(A, "with-qa", "skills.json"), '["qa", "deck-builder"]');
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  fs.mkdirSync(S, { recursive: true });
  fs.writeFileSync(path.join(S, "defaults-seeded.json"), JSON.stringify({ seeded: ["qa"] }));
  const r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true, builtinDir: A });
  if (fs.existsSync(path.join(S, "qa"))) bad.push("P1 a qa seeded once and removed since was installed again");
  if (!r.installed.includes("with-qa") || !fs.existsSync(path.join(S, "deck-builder", "skill.json"))) bad.push("P1 the persona or its other skill wasn't added: " + JSON.stringify(r));
}
// P1. A folder already in the skills folder under a listed id (no skill.json: an admin's own) is left as it is.
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  fs.mkdirSync(path.join(S, "meeting-notes"), { recursive: true });
  fs.writeFileSync(path.join(S, "meeting-notes", "SKILL.md"), "ADMIN OWN NOTES\n");
  core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true });
  if (fs.readFileSync(path.join(S, "meeting-notes", "SKILL.md"), "utf8") !== "ADMIN OWN NOTES\n") bad.push("P1 a skill folder without skill.json was written over");
}
// P1. A skill removed before is left off the added persona's list (an edit resending the list would be refused).
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true, uninstalledBefore: (id) => id === "qa" });
  const listed = core.loadMindStonePersona(P, "business-development");
  if (!listed.ok || listed.persona.skills.includes("qa") || !listed.persona.skills.includes("deck-builder")) bad.push("P1 a removed skill stayed on the persona's list: " + JSON.stringify(listed.ok ? listed.persona.skills : listed));
}
// P1. Every listed skill removed before: the persona keeps its list (an empty one would mean every skill).
{
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  const pa = core.loadMindStonePersona(core.builtinPersonasDir(), "personal-assistant").persona.skills;
  core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true, uninstalledBefore: (id) => pa.includes(id) });
  const got = core.loadMindStonePersona(P, "personal-assistant");
  if (!got.ok || got.persona.skills.length === 0) bad.push("P1 a persona whose every skill was removed got an empty list (every skill): " + JSON.stringify(got.ok ? got.persona.skills : got));
}
// P2. Test assets.
{
  const A = tmp();
  const write = (id, files) => { fs.mkdirSync(path.join(A, id), { recursive: true }); for (const [n, v] of Object.entries(files)) fs.writeFileSync(path.join(A, id, n), v); };
  write("ok-one", { "PERSONA.md": "# OK\n", "metadata.json": '{"name":"OK"}', "skills.json": '["deck-review"]', "notes.txt": "not copied" });
  write("not-builtin", { "PERSONA.md": "# X\n", "skills.json": '["my-own-skill"]' });
  write("broken", { "PERSONA.md": "# B\n", "skills.json": "{ nope" });
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  let r = { installed: [], skipped: [], seeded: [] };
  try {
    r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, loadOnDemand: true, builtinDir: A });
  } catch (error) {
    bad.push("P2 a persona listing a skill that isn't a built-in made seeding throw: " + error.message);
  }
  if (r.installed.join() !== "ok-one") bad.push("P2 the wrong personas were added: " + JSON.stringify(r));
  if (!r.skipped.some((s) => s.id === "not-builtin" && s.reason === "not_builtin_skill")) bad.push("P2 a persona with a non-built-in skill wasn't skipped");
  if (!r.skipped.some((s) => s.id === "broken" && s.reason === "invalid")) bad.push("P2 an invalid persona wasn't skipped");
  if (r.seeded.includes("not-builtin") || r.seeded.includes("broken")) bad.push("P2 a skipped persona was remembered");
  if (fs.existsSync(path.join(P, "ok-one", "notes.txt"))) bad.push("P2 a file outside the known ones was copied");
  if (!fs.existsSync(path.join(P, "ok-one", "metadata.json"))) bad.push("P2 metadata.json wasn't copied");
}
// P2. Over the budget: skipped and not remembered; added once there's room.
{
  const A = tmp();
  fs.mkdirSync(path.join(A, "big"), { recursive: true });
  fs.writeFileSync(path.join(A, "big", "PERSONA.md"), "# Big\n");
  fs.writeFileSync(path.join(A, "big", "skills.json"), '["qa"]');
  const t = tmp(); const P = path.join(t, "personas"), S = path.join(t, "skills");
  // Fill the full-form budget with an installed skill, so qa's full text doesn't fit.
  const filler = { id: "filler", label: "Filler", description: "Filler.", whenToUse: ["x"], outputs: ["x"], safetyNotes: ["x"], origin: "custom" };
  core.writeInstalledMindStoneSkill(S, filler, "x".repeat(20_000));
  const r = core.seedDefaultMindStonePersonas(P, { skillsDir: S, builtinDir: A });
  if (!r.skipped.some((s) => s.id === "big" && s.reason === "over_budget") || fs.existsSync(path.join(P, "big"))) bad.push("P2 a persona over the budget wasn't skipped: " + JSON.stringify(r));
  if (r.seeded.includes("big")) bad.push("P2 a persona over the budget was remembered");
  fs.rmSync(path.join(S, "filler"), { recursive: true });
  const later = core.seedDefaultMindStonePersonas(P, { skillsDir: S, builtinDir: A });
  if (!later.installed.includes("big") || !fs.existsSync(path.join(S, "qa", "skill.json"))) bad.push("P2 a later run with room didn't add it: " + JSON.stringify(later));
}
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# P4. A gateway on a fresh runtime.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
start() {
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"
}
stop() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""; }
PERSONAS_DIR="$(node --input-type=module -e 'import { loadMindStoneConfig, resolveConfigPath, runtimePathsFromEnv, personasDirFromConfig } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); console.log(personasDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p));')"
start
[[ -f "${PERSONAS_DIR}/business-development/PERSONA.md" && -f "${PERSONAS_DIR}/personal-assistant/PERSONA.md" ]] || fail "P4 a fresh gateway didn't add the built-in personas in ${PERSONAS_DIR}"
ADDED_LINE="$(grep "added the built-in persona(s), inactive: " "${TEMP_RUNTIME}/gateway.log" || true)"
for id in business-development personal-assistant; do [[ "${ADDED_LINE}" == *"${id}"* ]] || fail "P4 the persona ${id} wasn't logged: ${ADDED_LINE}"; done
AUDIT_FILE="$(find "${TEMP_RUNTIME}" -name audit.jsonl | head -1)"
grep -q '"userId":"system","action":"persona_created","persona":"personal-assistant","reason":"default_persona"' "${AUDIT_FILE}" || fail "P4 the persona wasn't audited as the system's"
# #462: the gateway installs every built-in skill before the personas, off by default, so a persona's skills arrive that way.
grep -q '"userId":"system","action":"skill_installed","skill":"email-triage","reason":"default_skill_off","offByDefault":true' "${AUDIT_FILE}" || fail "P4 a persona's skill wasn't audited as the system's, off by default"
node --input-type=module <<'JS' || fail "P4 what the gateway left"
import fs from "node:fs";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
const p = core.runtimePathsFromEnv();
const config = core.loadMindStoneConfig(core.resolveConfigPath(process.env, p)).config;
const personas = core.discoverMindStonePersonas(core.personasDirFromConfig(config, p));
const bad = [];
for (const id of ["business-development", "personal-assistant"]) if (!personas.some((x) => x.id === id && !x.error)) bad.push("P4 not listed: " + id);
if (config?.personas?.active) bad.push("P4 a persona became active: " + config.personas.active);
const skills = core.discoverMindStoneSkills(core.skillsDirFromConfig(config, p)).map((s) => s.id);
for (const id of ["market-research", "proposal-writer", "deck-review", "email-triage", "calendar-help", "meeting-notes", "deliverable-tracker", "qa"]) if (!skills.includes(id)) bad.push("P4 skill not installed: " + id);
// #462: adding a persona that stays inactive turns nothing on; only qa is on.
const on = core.resolveTurnMindStoneSkills(core.skillsDirFromConfig(config, p)).skills.map((s) => s.id);
if (JSON.stringify(on) !== JSON.stringify(["qa"])) bad.push("P4 the skills on with no persona active are not only qa: " + JSON.stringify(on));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
JS
stop
rm -rf "${PERSONAS_DIR}/business-development"
start
[[ ! -e "${PERSONAS_DIR}/business-development" ]] || fail "P4 a restart brought back a deleted persona"
stop
echo "PASS: the built-in personas are added once, inactive, with their built-in skills (deleting one sticks; nothing is overwritten; an id the config names is never filled in)"
