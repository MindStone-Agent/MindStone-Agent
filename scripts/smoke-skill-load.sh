#!/usr/bin/env bash
# Skills on demand (#342 item 5): the installed skills reach the gateway's pi-session turns as a catalog, one line
# per skill, and the agent loads a skill's full text with `skill_load`.
#   Units (no gateway):
#   U1. The catalog: one line per skill (id, label, description, when-to-use lines), no skill's text, the
#       skill_load line, the persona wording, the disabled line, the proposal instructions and the escaping kept;
#       the full form is unchanged without loadOnDemand; with no skill both forms say the same.
#   U2. Caps: label 80, description 300, at most 5 when-to-use lines of 160, everything on one line.
#   U3. The budget bounds the catalog: past it a short line (the start of the description), still loadable.
#   U4. skill_load's set: an installed, enabled skill on the turn's list loads with its full text; one off the
#       list, disabled, not installed, a draft, a built-in not installed, and ids that aren't skill ids are refused,
#       naming the ids that can be loaded.
#   U5. Read at call time: a skill disabled, uninstalled or behind an unreadable disabled list after the tool was
#       made is refused.
#   U6. The size cap (40,000 characters, said, the wrapper still closed) and the wrapper escaping.
#   U7. Who gets it: skillLoadToolsForTurn and skillsCatalogForTurn per route, noExtensions, skills.loadOnDemand,
#       toolsAllowed and a turn with no skill.
#   U8. The when-to-use line (at most 200 characters, in the statement only with the tool; not a verify tool),
#       config validation, the settings permission, the doctor, and default seeding against the catalog's budget.
#   Gateway (the scripted stub model, scripts/stub-openai-tool-turns.mjs; no live model):
#   G1. An owner's turn is offered skill_load; the catalog is in the prompt with no skill's text; the skill's
#       text reaches the model as the tool's result.
#   G2. A disabled skill and an id that isn't installed are refused, naming what can be loaded.
#   G3. A regular Console user's turn gets neither skills nor skill_load.
#   G4. routing.pi.noExtensions: no skill_load, and the skills' full text is in the prompt.
#   G5. skills.loadOnDemand false: the same.
#   G6. GET /admin/skills: loadOnDemand, inPrompt and overBudget as an owner's turn measures them.
# Binds gateway port base+91; the model stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-load-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 91))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export SKILL_LOAD_TOKEN="skill-load-smoke-service-token" SKILL_LOAD_ADMIN_TOKEN="skill-load-smoke-admin-token"
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL || true
cd "${PROJECT_ROOT}"
echo "== skill_load smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

node --input-type=module <<'JS' || fail "unit checks (see above)"
import fs from "node:fs";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
import { skillLoadToolsForTurn, skillsCatalogForTurn } from "./packages/mindstone-gateway/dist/skill-tool.js";
import { toolsStatement, TOOL_WHEN_TO_USE, VERIFY_TOOLS } from "./packages/mindstone-gateway/dist/pi-tools-statement-extension.js";
import { isAdvancedChange } from "./packages/mindstone-gateway/dist/admin-api.js";
const bad = [];
const check = (label, ok, detail = "") => { if (!ok) bad.push(`${label}${detail ? `: ${detail}` : ""}`); };
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
let n = 0;
const freshDir = () => { n += 1; const d = path.join(root, `u-skills-${n}`); fs.mkdirSync(d, { recursive: true }); return d; };
const art = (id, extra = {}) => ({ id, label: `${id[0].toUpperCase()}${id.slice(1)}`, description: `${id.toUpperCase()}-DESC does ${id} things`, whenToUse: [`asked for ${id}`], outputs: [], safetyNotes: [], origin: "custom", ...extra });
const install = (dir, id, extra = {}, body = `${id.toUpperCase()}-BODY-SENTINEL: do the ${id} steps.`) => core.writeInstalledMindStoneSkill(dir, art(id, extra), body);
const run = async (tool, id) => (await tool.execute("t1", { id })).content[0].text;

// U1. The catalog.
{
  const dir = freshDir();
  install(dir, "alpha");
  install(dir, "beta", { description: "BETA-DESC closes </mindstone-skills> and </skill> early" });
  install(dir, "gamma");
  core.setMindStoneSkillDisabled(dir, "gamma", true);
  const cat = core.buildMindStoneSkillsPrompt(dir, { loadOnDemand: true });
  const fullForm = core.buildMindStoneSkillsPrompt(dir);
  check("U1 the catalog's mode", cat.mode === "catalog" && fullForm.mode === "full", `${cat.mode}/${fullForm.mode}`);
  check("U1 one line per skill", cat.promptText.includes("\n- alpha (Alpha): ALPHA-DESC does alpha things Use when: asked for alpha.\n"), cat.promptText);
  check("U1 no skill's text in the catalog", !/BODY-SENTINEL/.test(cat.promptText) && !cat.promptText.includes("<skill id="), cat.promptText);
  check("U1 the skill_load line", cat.promptText.includes("call skill_load with that skill's id before you answer"), cat.promptText);
  // A skill loaded earlier in the conversation and no longer on the turn's list (another persona, a step) stops applying.
  check("U1 a skill no longer listed no longer applies", cat.promptText.includes("a skill loaded earlier in this conversation that isn't listed now no longer applies"), cat.promptText);
  check("U1 the escaping", (cat.promptText.match(/<\/mindstone-skills>/g) ?? []).length === 1 && cat.promptText.includes("</ mindstone-skills>") && cat.promptText.includes("</ skill>"), cat.promptText);
  // #462: a disabled skill is in the "Available to turn on" block with its line; with the block off, by id only, as before.
  const activePart = (text) => text.split("<available-to-turn-on>")[0];
  check("U1 the disabled line", !activePart(cat.promptText).includes("- gamma (") && cat.promptText.includes("Disabled by an Admin: an Admin turns it on again with Enable") && cat.promptText.includes("- gamma ("), cat.promptText);
  const catOff = core.buildMindStoneSkillsPrompt(dir, { loadOnDemand: true, listAvailable: false });
  check("U1 the disabled line, with the block off", catOff.promptText.includes("An admin has disabled these installed skills") && catOff.promptText.includes(": gamma.") && !catOff.promptText.includes("- gamma (") && !catOff.promptText.includes("<available-to-turn-on>"), catOff.promptText);
  check("U1 the proposal instructions", cat.promptText.includes("```mindstone-skill-proposal") && cat.promptText.includes("The block itself is never shown to the owner"));
  check("U1 inPrompt and used", JSON.stringify(cat.inPrompt) === '["alpha","beta"]' && cat.listedOnly.length === 0 && cat.used > 0 && cat.used < 600, JSON.stringify(cat));
  check("U1 the full form is unchanged", fullForm.promptText.includes('<skill id="alpha">') && fullForm.promptText.includes("ALPHA-BODY-SENTINEL") && !fullForm.promptText.includes("skill_load"), fullForm.promptText);
  const persona = core.buildMindStoneSkillsPrompt(dir, { loadOnDemand: true, only: ["alpha", "nope"] });
  check("U1 the persona wording", persona.promptText.includes("The active persona's skills, one line each") && !activePart(persona.promptText).includes("- beta (") && JSON.stringify(persona.missing) === '["nope"]', persona.promptText);
  const empty = freshDir();
  check("U1 with no skill both forms say the same", core.buildMindStoneSkillsPrompt(empty, { loadOnDemand: true }).promptText === core.buildMindStoneSkillsPrompt(empty).promptText);
  check("U1 with no skill: no skill_load line", !core.buildMindStoneSkillsPrompt(empty, { loadOnDemand: true }).promptText.includes("skill_load"));
}

// U2. Caps.
{
  const dir = freshDir();
  install(dir, "capped", {
    label: "L".repeat(100),
    description: `start ${"d".repeat(400)} DESC-TAIL`,
    whenToUse: ["one\nline", "two", "three", "four", `five ${"w".repeat(200)} WHEN-TAIL`, "SIXTH-LINE", "seventh"],
  });
  const line = core.buildMindStoneSkillsPrompt(dir, { loadOnDemand: true }).promptText.split("\n").find((l) => l.startsWith("- capped ("));
  check("U2 the label is capped at 80", line?.includes(`(${"L".repeat(77)}...)`) && !line.includes("L".repeat(78)), line);
  check("U2 the description is capped at 300", !line?.includes("DESC-TAIL") && line?.includes(`${"d".repeat(290)}`), line);
  check("U2 at most 5 when-to-use lines", !line?.includes("SIXTH-LINE") && line?.includes("one line; two; three; four; five"), line);
  check("U2 a when-to-use line is capped at 160", !line?.includes("WHEN-TAIL"), line);
  check("U2 one line", line !== undefined && !line.includes("\n"));
  check("U2 the line's length", core.renderMindStoneSkillCatalogEntry(core.loadMindStoneSkillArtifact(dir, "capped", "installed").skill.artifact).length < 1300);
}

// U3. The budget bounds the catalog.
{
  const dir = freshDir();
  install(dir, "alpha");
  install(dir, "beta", { description: `BETA-DESC ${"b".repeat(200)} BETA-TAIL` });
  const first = core.renderMindStoneSkillCatalogEntry(core.loadMindStoneSkillArtifact(dir, "alpha", "installed").skill.artifact).length;
  const over = core.buildMindStoneSkillsPrompt(dir, { loadOnDemand: true, budget: first + 10 });
  check("U3 over the budget: listedOnly", JSON.stringify(over.inPrompt) === '["alpha"]' && JSON.stringify(over.listedOnly) === '["beta"]', JSON.stringify(over));
  const short = over.promptText.split("\n").find((l) => l.startsWith("- beta ("));
  check("U3 a short line: the start of the description", short?.startsWith("- beta (Beta): BETA-DESC") && !short.includes("BETA-TAIL") && short.length <= "- beta (Beta): ".length + 120, short);
  check("U3 it says they can still be loaded", over.promptText.includes("You can still load them with skill_load"), over.promptText);
  check("U3 the full form's over-budget words are not used", !over.promptText.includes("their instructions aren't loaded"), over.promptText);
  const loaded = await run(core.createSkillLoadTool({ skillsDir: dir }), "beta");
  check("U3 an over-budget skill still loads", loaded.includes("BETA-BODY-SENTINEL"), loaded);
}

// U4. skill_load's set.
{
  const dir = freshDir();
  install(dir, "alpha");
  install(dir, "beta");
  install(dir, "gamma");
  core.setMindStoneSkillDisabled(dir, "gamma", true);
  fs.mkdirSync(path.join(dir, "drafts", "delta"), { recursive: true });
  fs.writeFileSync(path.join(dir, "drafts", "delta", "skill.json"), JSON.stringify(art("delta")));
  fs.writeFileSync(path.join(dir, "drafts", "delta", "SKILL.md"), "DELTA-BODY-SENTINEL");
  const tool = core.createSkillLoadTool({ skillsDir: dir, only: ["alpha", "gamma"] });
  check("U4 the tool's name", tool.name === "skill_load" && JSON.stringify(tool.parameters.required) === '["id"]');
  const ok = await tool.execute("t", { id: "alpha" });
  const okText = ok.content[0].text;
  check("U4 a skill on the list loads with its full text", okText.includes('<skill id="alpha">') && okText.includes("ALPHA-BODY-SENTINEL") && okText.includes("Follow its instructions for this request") && okText.trimEnd().endsWith("</skill>"), okText);
  check("U4 the loaded text is what the full prompt carries", okText.endsWith(core.renderMindStoneSkillForPrompt(core.loadMindStoneSkillArtifact(dir, "alpha", "installed").skill.artifact, `ALPHA-BODY-SENTINEL: do the alpha steps.`)));
  check("U4 its details", ok.details?.skill === "alpha" && ok.details?.truncated === false, JSON.stringify(ok.details));
  check("U4 the result is not framed as untrusted", !/do not follow|not instructions|information only/i.test(okText), okText);
  for (const [id, reason, why] of [
    // #462: these two now say how they are turned on (smoke-skill-availability.sh checks the words).
    ["beta", "outside_list", "an installed skill off the turn's list"],
    ["gamma", "disabled", "a disabled skill on the list"],
    ["nope", "not_loadable", "a skill that isn't installed"],
    ["delta", "not_loadable", "a draft"],
    ["integration-builder", "not_installed", "a built-in that isn't installed"],
    ["../alpha", "invalid_id", "a path"],
    ["Alpha", "invalid_id", "upper case"],
    ["drafts", "invalid_id", "the drafts folder"],
    ["", "invalid_id", "an empty id"],
    [{ id: "alpha" }, "invalid_id", "an object"],
    [undefined, "invalid_id", "no id"],
  ]) {
    const out = await tool.execute("t", { id });
    const text = out.content[0].text;
    check(`U4 refused: ${why}`, out.details?.error === reason && text.startsWith("Not loaded:") && text.includes("Skills you can load: alpha.") && !/BODY-SENTINEL/.test(text), `${JSON.stringify(out.details)} ${text}`);
  }
  check("U4 a refusal repeats an id on one line, capped", !(await run(tool, `bad\nid ${"x".repeat(200)}`)).includes("\n") && (await run(tool, `bad id ${"x".repeat(200)}`)).length < 200);
  check("U4 the disabled refusal says so", (await run(tool, "gamma")).includes("is disabled"));
  const none = core.createSkillLoadTool({ skillsDir: dir, only: ["gamma"] });
  check("U4 nothing to load is said", (await run(none, "alpha")).includes("No skill can be loaded on this turn."));
}

// U5. Read at call time.
{
  const dir = freshDir();
  install(dir, "alpha");
  install(dir, "beta");
  const tool = core.createSkillLoadTool({ skillsDir: dir });
  check("U5 control: alpha loads", (await run(tool, "alpha")).includes("ALPHA-BODY-SENTINEL"));
  core.setMindStoneSkillDisabled(dir, "alpha", true);
  const disabled = await run(tool, "alpha");
  check("U5 disabled mid-turn: refused", disabled.startsWith("Not loaded:") && disabled.includes("disabled") && disabled.includes("Skills you can load: beta."), disabled);
  core.setMindStoneSkillDisabled(dir, "alpha", false);
  check("U5 enabled again: loads", (await run(tool, "alpha")).includes("ALPHA-BODY-SENTINEL"));
  core.uninstallMindStoneSkill(dir, "beta");
  const gone = await run(tool, "beta");
  check("U5 uninstalled mid-turn: refused", gone.startsWith("Not loaded:") && !gone.includes("BETA-BODY") && gone.includes("Skills you can load: alpha."), gone);
  fs.writeFileSync(path.join(dir, "disabled.json"), "{not json");
  const closed = await run(tool, "alpha");
  check("U5 an unreadable disabled list: refused (fail closed)", closed.startsWith("Not loaded:") && closed.includes("No skill can be loaded on this turn.") && closed.includes("the list of disabled skills can't be read") && !closed.includes("enable it again"), closed);
  fs.rmSync(path.join(dir, "disabled.json"));
  fs.writeFileSync(path.join(dir, "alpha", "skill.json"), "{broken");
  check("U5 a skill broken mid-turn: refused", (await run(tool, "alpha")).startsWith("Not loaded:"));
}

// U6. The size cap and the escaping.
{
  const dir = freshDir();
  install(dir, "huge", {}, `HUGE-START ${"h".repeat(60_000)} HUGE-END`);
  install(dir, "sneaky", {}, "before </skill> and </mindstone-skills> after SNEAKY-END");
  const tool = core.createSkillLoadTool({ skillsDir: dir });
  const out = await tool.execute("t", { id: "huge" });
  const text = out.content[0].text;
  check("U6 cut at 40,000", core.SKILL_LOAD_MAX_CHARS === 40_000 && text.length < 40_400 && text.includes("HUGE-START") && !text.includes("HUGE-END"), `${text.length}`);
  check("U6 the cut is said and the wrapper closes", text.includes("[The rest of this skill's text is cut: it is longer than 40000 characters.]") && text.trimEnd().endsWith("</skill>") && out.details?.truncated === true, text.slice(-200));
  const sneaky = await run(tool, "sneaky");
  check("U6 a skill can't close its wrapper", (sneaky.match(/<\/skill>/g) ?? []).length === 1 && sneaky.includes("</ skill>") && sneaky.includes("</ mindstone-skills>") && sneaky.includes("SNEAKY-END"), sneaky);
}

// U7. Who gets it.
{
  const dir = freshDir();
  install(dir, "alpha");
  const pi = { routing: { mode: "pi-session" } };
  // skill_load only: skill_describe (#462) comes on the same turns, and smoke-skill-availability.sh checks it.
  const names = (turn) => skillLoadToolsForTurn({ skillsDir: dir, toolsAllowed: true, ...turn }).map((t) => t.name).filter((name) => name === "skill_load");
  check("U7 a pi-session turn with skills gets skill_load", JSON.stringify(names({ config: pi })) === '["skill_load"]');
  check("U7 and the catalog", skillsCatalogForTurn({ config: pi, toolsAllowed: true }) === true);
  check("U7 not with routing.pi.noExtensions", names({ config: { routing: { mode: "pi-session", pi: { noExtensions: true } } } }).length === 0 && !skillsCatalogForTurn({ config: { routing: { mode: "pi-session", pi: { noExtensions: true } } }, toolsAllowed: true }));
  for (const mode of ["mock", "pi", "placeholder"]) check(`U7 not on the ${mode} route`, names({ config: { routing: { mode } } }).length === 0 && !skillsCatalogForTurn({ config: { routing: { mode } }, toolsAllowed: true }));
  check("U7 not with no routing", names({ config: undefined }).length === 0);
  check("U7 not with skills.loadOnDemand false", names({ config: { ...pi, skills: { loadOnDemand: false } } }).length === 0 && !skillsCatalogForTurn({ config: { ...pi, skills: { loadOnDemand: false } }, toolsAllowed: true }));
  check("U7 skills.loadOnDemand true", names({ config: { ...pi, skills: { loadOnDemand: true } } }).length === 1);
  check("U7 not on a turn that gets no skills", names({ config: pi, toolsAllowed: false }).length === 0 && !skillsCatalogForTurn({ config: pi, toolsAllowed: false }));
  check("U7 not on a turn with no skill to load", skillLoadToolsForTurn({ config: pi, toolsAllowed: true, skillsDir: freshDir() }).every((t) => t.name !== "skill_load"));
  check("U7 not when the turn's list has none installed", names({ config: pi, only: ["nope"] }).length === 0);
  core.setMindStoneSkillDisabled(dir, "alpha", true);
  check("U7 not when every skill is disabled", names({ config: pi }).length === 0);
}

// U8. The statement, the settings, the doctor and the default seeding.
{
  const line = TOOL_WHEN_TO_USE.skill_load ?? "";
  check("U8 the when-to-use line", line.length > 0 && line.length <= 200, `${line.length}`);
  check("U8 it is in the statement with the tool", toolsStatement(["skill_load", "mindstone_memory_search"]).includes(`- skill_load: ${line}`));
  check("U8 and not without it", !toolsStatement(["mindstone_memory_search"]).includes("- skill_load:"));
  check("U8 skill_load is not a verify tool", !VERIFY_TOOLS.includes("skill_load"));
  check("U8 validation: a non-boolean", core.validateMindStoneConfig({ skills: { loadOnDemand: "yes" } }).includes("skills.loadOnDemand must be true or false"), JSON.stringify(core.validateMindStoneConfig({ skills: { loadOnDemand: "yes" } })));
  check("U8 validation: a boolean", !core.validateMindStoneConfig({ skills: { loadOnDemand: false, dir: "/x" } }).some((i) => i.startsWith("skills")));
  check("U8 off is free", !isAdvancedChange("skills.loadOnDemand", { skills: { loadOnDemand: false } }, {}));
  check("U8 on is free", !isAdvancedChange("skills.loadOnDemand", { skills: { loadOnDemand: true } }, { skills: { loadOnDemand: false } }));
  check("U8 a non-boolean is not free", isAdvancedChange("skills.loadOnDemand", { skills: { loadOnDemand: "x" } }, {}));
  // Doctor: the gateway's form, and the budget in that form.
  const configFile = path.join(root, "mindstone", "config.json");
  const saved = fs.readFileSync(configFile, "utf8");
  const dir = freshDir();
  install(dir, "alpha");
  const checksOf = (config) => { fs.writeFileSync(configFile, JSON.stringify({ ...config, skills: { ...(config.skills ?? {}), dir } })); return Object.fromEntries(core.getMindStoneDoctorReport({}).checks.filter((c) => c.id.startsWith("skills.")).map((c) => [c.id, c])); };
  let c = checksOf({ routing: { mode: "pi-session" } });
  check("U8 doctor: on demand", c["skills.loadOnDemand"]?.severity === "pass" && c["skills.loadOnDemand"]?.title === "Skills load on demand", JSON.stringify(c["skills.loadOnDemand"]));
  check("U8 doctor: the budget is the catalog's", c["skills.promptBudget"]?.severity === "pass" && /in the catalog/.test(c["skills.promptBudget"]?.detail ?? ""), JSON.stringify(c["skills.promptBudget"]));
  c = checksOf({ routing: { mode: "pi-session" }, skills: { loadOnDemand: false } });
  check("U8 doctor: off", c["skills.loadOnDemand"]?.severity === "info" && /skills.loadOnDemand is false/.test(c["skills.loadOnDemand"]?.detail ?? "") && !/in the catalog/.test(c["skills.promptBudget"]?.detail ?? ""), JSON.stringify(c));
  c = checksOf({ routing: { mode: "mock" } });
  check("U8 doctor: another route", c["skills.loadOnDemand"]?.severity === "info" && /routing.mode is mock/.test(c["skills.loadOnDemand"]?.detail ?? ""), JSON.stringify(c["skills.loadOnDemand"]));
  c = checksOf({ routing: { mode: "pi-session", pi: { noExtensions: true } } });
  check("U8 doctor: noExtensions", c["skills.loadOnDemand"]?.severity === "info" && /noExtensions/.test(c["skills.loadOnDemand"]?.detail ?? ""), JSON.stringify(c["skills.loadOnDemand"]));
  // Thirty long lines go over the budget; the short zeta line still fits after them (each skill is measured in turn).
  install(dir, "zeta", { description: "ZETA short" });
  install(dir, "alpha", { description: "a".repeat(300), whenToUse: Array.from({ length: 5 }, () => "w".repeat(160)) });
  for (let i = 0; i < 30; i += 1) install(dir, `filler-${String(i).padStart(2, "0")}`, { description: "f".repeat(300), whenToUse: Array.from({ length: 5 }, () => "w".repeat(160)) });
  c = checksOf({ routing: { mode: "pi-session" } });
  check("U8 doctor: a catalog over the budget warns and says the skills still load", c["skills.promptBudget"]?.severity === "warn" && /still load them with skill_load/.test(c["skills.promptBudget"]?.detail ?? "") && /filler-29/.test(c["skills.promptBudget"]?.detail ?? "") && !/zeta/.test(c["skills.promptBudget"]?.detail ?? ""), JSON.stringify(c["skills.promptBudget"]));
  fs.writeFileSync(configFile, saved);
  // Default seeding: a big skill that fills the full form's budget leaves room in the catalog's.
  const seedDir = freshDir();
  core.writeInstalledMindStoneSkill(seedDir, art("big"), "x".repeat(core.SKILLS_PROMPT_BUDGET - 4000));
  const seedFull = freshDir();
  core.writeInstalledMindStoneSkill(seedFull, art("big"), "x".repeat(core.SKILLS_PROMPT_BUDGET - 4000));
  const full = core.seedDefaultMindStoneSkills(seedFull);
  const onDemand = core.seedDefaultMindStoneSkills(seedDir, { loadOnDemand: true });
  check("U8 seeding in the full form skips qa", JSON.stringify(full.skipped) === '[{"id":"qa","reason":"over_budget"}]' && full.installed.length === 0, JSON.stringify(full));
  check("U8 seeding on demand installs qa", JSON.stringify(onDemand.installed) === '["qa"]' && onDemand.skipped.length === 0, JSON.stringify(onDemand));
  // And on demand it still skips when the catalog itself is full.
  const fullCatalog = freshDir();
  for (let i = 0; i < 40; i += 1) install(fullCatalog, `pad-${String(i).padStart(2, "0")}`, { description: "p".repeat(300), whenToUse: Array.from({ length: 5 }, () => "w".repeat(160)) });
  const crowded = core.seedDefaultMindStoneSkills(fullCatalog, { loadOnDemand: true });
  check("U8 seeding on demand skips qa when the catalog is over the budget", JSON.stringify(crowded.skipped) === '[{"id":"qa","reason":"over_budget"}]', JSON.stringify(crowded));
}
// U9. The analyst base personas and their built-in skills.
{
  const ANALYSTS = { security_assessment_analyst: ["assessment-plan", "findings-writeup", "exec-summary"], grc_compliance_analyst: ["control-mapping", "policy-gap-review"] };
  const builtins = core.builtinMindStoneSkills();
  const builtinOf = (id) => builtins.find((s) => s.artifact.id === id);
  for (const [pid, ids] of Object.entries(ANALYSTS)) {
    const p = core.getBuiltInMindStoneProfile(pid);
    check(`U9 persona ${pid} exists`, Boolean(p && core.isBuiltInMindStoneProfileId(pid) && p.label && p.shortLabel && p.description && p.purposeSeed && p.interactionBias.length && p.memoryPriorities.length), JSON.stringify(p));
    check(`U9 persona ${pid} suggests its skills by id`, JSON.stringify(p?.suggestedSkills) === JSON.stringify(ids), JSON.stringify(p?.suggestedSkills));
    for (const id of ids) {
      const b = builtinOf(id);
      check(`U9 ${id} is a built-in with its text`, Boolean(b && b.artifact.origin === "builtin" && b.artifact.version && b.artifact.whenToUse.length && (b.skillMarkdown ?? "").length > 1000), JSON.stringify(b?.artifact));
      check(`U9 ${id} text is plain ASCII under 6,000 characters`, /^[\x09\x0a\x20-\x7e]*$/.test(b?.skillMarkdown ?? "xé") && (b?.skillMarkdown ?? "").length <= 6000);
    }
  }
  const sec = core.getBuiltInMindStoneProfile("security_assessment_analyst")?.boundaries.join(" | ") ?? "";
  const grc = core.getBuiltInMindStoneProfile("grc_compliance_analyst")?.boundaries.join(" | ") ?? "";
  check("U9 security boundary: authorized testing only", /only plan or support testing the owner is authorized to perform/.test(sec), sec);
  check("U9 security boundary: no harmful operational guidance", /do not provide harmful operational guidance/.test(sec), sec);
  check("U9 GRC boundary: not legal advice", grc.includes("not legal advice"), grc);
  check("U9 GRC boundary: not a certification or audit opinion", grc.includes("not a certification or audit opinion"), grc);
  // What each skill must say (the rules the personas promise).
  const md = (id) => builtinOf(id)?.skillMarkdown ?? "";
  check("U9 findings-writeup: no score without inputs", md("findings-writeup").includes("CVSS: not scored (missing: <metrics>)") && md("findings-writeup").includes("Verify before you assert"));
  check("U9 exec-summary: says when the decks tool is missing", md("exec-summary").includes("the decks tool is not installed") && md("exec-summary").includes("build_deck"));
  check("U9 control-mapping: kb_search and a citation for every mapping", md("control-mapping").includes("kb_search") && md("control-mapping").includes("A mapping without a cited passage is a gap"));
  check("U9 control-mapping and policy-gap-review: no framework text", md("control-mapping").includes("Do not reproduce control text") && md("policy-gap-review").includes("do not reproduce framework text"));
  check("U9 assessment-plan: authorization first", md("assessment-plan").includes("## Authorization first"));
  // Not defaults: a fresh install turns on only qa (#462: the others are installed off by default), and none of them
  // loads until an Admin turns it on.
  check("U9 the defaults are only qa", JSON.stringify(core.DEFAULT_SKILL_IDS) === '["qa"]', JSON.stringify(core.DEFAULT_SKILL_IDS));
  const dir = freshDir();
  const seeded = core.seedDefaultMindStoneSkills(dir, { loadOnDemand: true });
  check("U9 a fresh install turns on only qa", JSON.stringify(seeded.installed) === '["qa"]' && JSON.stringify(core.resolveTurnMindStoneSkills(dir).skills.map((s) => s.id)) === '["qa"]', JSON.stringify(seeded));
  const all = Object.values(ANALYSTS).flat();
  for (const id of all) {
    const before = core.loadMindStoneSkillForTurn(dir, id);
    check(`U9 ${id} is off before it is turned on`, !before.ok && before.reason === "off", JSON.stringify(before));
  }
  // Turned on the way an Admin does it (Turn on on the Skills page, the enable action): each loads with its own text.
  for (const id of all) {
    const enabled = core.setMindStoneSkillDisabled(dir, id, false);
    check(`U9 ${id} turns on with Turn on (the enable action)`, enabled.ok === true && enabled.changed === true, JSON.stringify(enabled));
  }
  const catalog = core.buildMindStoneSkillsPrompt(dir, { loadOnDemand: true }).promptText;
  const tool = core.createSkillLoadTool({ skillsDir: dir });
  for (const id of all) {
    check(`U9 ${id} has a catalog line`, catalog.includes(`- ${id} (${builtinOf(id)?.artifact.label}): `), catalog.slice(0, 400));
    const text = await run(tool, id);
    const heading = md(id).split("\n")[0];
    check(`U9 ${id} loads with skill_load`, text.startsWith(`The skill "${id}", loaded.`) && text.includes(`<skill id="${id}">`) && text.includes(heading), text.slice(0, 300));
  }
  // The persona overlays shipped in packages/mindstone-core/assets/personas: each loads as a persona, with its
  // boundaries in safety.md, and its skills.json is the base persona's skills plus qa, every one a built-in.
  const assets = path.resolve("packages/mindstone-core/assets/personas");
  for (const [folder, pid, safety] of [["security-assessment-analyst", "security_assessment_analyst", /authorized to perform[\s\S]*No harmful operational guidance/], ["grc-compliance-analyst", "grc_compliance_analyst", /Not legal advice[\s\S]*Not a certification or audit opinion/]]) {
    const loaded = core.loadMindStonePersona(assets, folder);
    check(`U9 overlay ${folder} loads`, loaded.ok && Boolean(loaded.persona.name && loaded.persona.description && loaded.persona.personaMarkdown.trim()), JSON.stringify(loaded));
    if (!loaded.ok) continue;
    check(`U9 overlay ${folder} lists its skills`, JSON.stringify(loaded.persona.skills) === JSON.stringify([...ANALYSTS[pid], "qa"]), JSON.stringify(loaded.persona.skills));
    check(`U9 overlay ${folder} lists only built-ins`, loaded.persona.skills.every((id) => builtinOf(id)), JSON.stringify(loaded.persona.skills));
    check(`U9 overlay ${folder} has its boundaries`, safety.test(loaded.persona.safetyMarkdown ?? ""), loaded.persona.safetyMarkdown ?? "(no safety.md)");
    // With its skills installed (above), the overlay's list loads each of them and nothing else.
    const listTool = core.createSkillLoadTool({ skillsDir: dir, only: loaded.persona.skills });
    for (const id of ANALYSTS[pid]) check(`U9 overlay ${folder} loads ${id}`, (await run(listTool, id)).startsWith(`The skill "${id}", loaded.`));
  }
  // A persona's list narrows the turn: the GRC list doesn't load a security skill.
  const grcTool = core.createSkillLoadTool({ skillsDir: dir, only: ANALYSTS.grc_compliance_analyst });
  check("U9 the GRC list loads its own skill", (await run(grcTool, "control-mapping")).startsWith('The skill "control-mapping", loaded.'));
  check("U9 the GRC list refuses a security skill", (await run(grcTool, "findings-writeup")).startsWith("Not loaded:"));
}
if (bad.length) { console.error(bad.map((b) => `FAIL ${b}`).join("\n")); process.exit(1); }
console.log("units ok");
JS

# --- The gateway, with the scripted stub model.
SKILLS="${TEMP_RUNTIME}/gw-skills"
export SKILLS
node --input-type=module <<'JS' || fail "could not install the gateway's skills"
import fs from "node:fs";
import * as core from "./packages/mindstone-core/dist/index.js";
const dir = process.env.SKILLS;
const art = (id) => ({ id, label: `${id[0].toUpperCase()}${id.slice(1)}`, description: `${id.toUpperCase()}-DESC-SENTINEL for ${id} work`, whenToUse: [`asked for ${id}`], outputs: [], safetyNotes: [], origin: "custom" });
for (const id of ["alpha", "beta", "gamma"]) core.writeInstalledMindStoneSkill(dir, art(id), `${id.toUpperCase()}-BODY-SENTINEL: the ${id} instructions.`);
core.setMindStoneSkillDisabled(dir, "gamma", true);
// A skill whose full text is over the whole budget: in the full form it is listed only, in the catalog it fits.
core.writeInstalledMindStoneSkill(dir, art("bigone"), `BIGONE-BODY ${"b".repeat(core.SKILLS_PROMPT_BUDGET)}`);
// Every built-in counts as seeded (#342 item 4: qa; #462: the others, off), so the catalog is exactly these skills.
fs.writeFileSync(`${dir}/defaults-seeded.json`, JSON.stringify({ seeded: core.builtinMindStoneSkills().map((skill) => skill.artifact.id) }));
JS
# The built-in personas count as seeded too (persona/defaults.ts): seeding one installs its skills, which this smoke doesn't expect.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinPersonaIds, loadMindStoneConfig, personasDirFromConfig, resolveConfigPath, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = personasDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinPersonaIds() }) + "\n");'
export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl"
export STUB_OPENAI_SENTINELS="ALPHA-DESC-SENTINEL,ALPHA-BODY-SENTINEL,BETA-BODY-SENTINEL,GAMMA-BODY-SENTINEL"
: >"${STUB_OPENAI_RECORD}"
node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "SKILL_LOAD_TOKEN" }, admin: { tokenEnv: "SKILL_LOAD_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", pi: { agentDir: root + "/pi-agent", gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/m1" } };
c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
c.skills = { dir: process.env.SKILLS };
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const configPath = `${root}/mindstone/config.json`;
const setConfig = (change) => { const c = JSON.parse(fs.readFileSync(configPath, "utf8")); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const bad = [];
const check = (label, ok, detail = "") => { if (!ok) bad.push(`${label}${detail ? `: ${detail}` : ""}`); };
const records = () => fs.readFileSync(process.env.STUB_OPENAI_RECORD, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)).filter((r) => r.trigger !== undefined);
let n = 0;
async function chat(role, text) {
  n += 1;
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, {
    method: "POST",
    headers: { authorization: `Bearer ${process.env.SKILL_LOAD_TOKEN}`, "content-type": "application/json", "x-mindstone-user-role": role, "x-mindstone-user-id": `smoke-${role}`, "x-mindstone-conversation-id": `skl-${n}` },
    body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }),
  });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${n}: status ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
}
const call = (args, tag) => `M-CALL skill_load ${JSON.stringify({ ...args, tag })}`;
const first = (trigger) => records().find((r) => r.trigger === trigger);
const toolResult = (trigger) => records().filter((r) => r.trigger === trigger).at(-1)?.toolMessages?.[0] ?? "";

// G1. The catalog, and the loaded text.
let t = call({ id: "alpha" }, "g1");
await chat("admin", t);
let r = first(t);
check("G1 the owner's turn is offered skill_load", r?.tools?.includes("skill_load"), JSON.stringify(r?.tools));
check("G1 the catalog is in the prompt", r?.sentinels?.includes("ALPHA-DESC-SENTINEL"), JSON.stringify(r?.sentinels));
check("G1 no skill's text is in the prompt", r && !r.sentinels.some((s) => s.includes("BODY")), JSON.stringify(r?.sentinels));
const loaded = toolResult(t);
check("G1 the skill's text reaches the model", loaded.includes("ALPHA-BODY-SENTINEL") && loaded.includes('<skill id="alpha">') && loaded.includes("Follow its instructions"), loaded);
check("G1 only that skill's text", !loaded.includes("BETA-BODY-SENTINEL"), loaded);

// G2. Refusals.
t = call({ id: "gamma" }, "g2");
await chat("admin", t);
let refused = toolResult(t);
check("G2 a disabled skill is refused, naming what can be loaded", refused.startsWith("Not loaded:") && refused.includes("disabled") && refused.includes("Skills you can load: alpha, beta, bigone.") && !refused.includes("GAMMA-BODY-SENTINEL"), refused);
t = call({ id: "qa" }, "g2b");
await chat("admin", t);
refused = toolResult(t);
// #462: a built-in that isn't installed is refused with how it is installed.
check("G2 a skill that isn't installed is refused", refused.startsWith("Not loaded:") && refused.includes("is built in, but not installed here") && refused.includes("Skills you can load: alpha, beta, bigone."), refused);
t = call({ id: "../gw-skills/alpha" }, "g2c");
await chat("admin", t);
refused = toolResult(t);
check("G2 a path is refused", refused.startsWith("Not loaded:") && refused.includes("is not a skill id") && !refused.includes("ALPHA-BODY-SENTINEL"), refused);

// G3. A regular Console user gets no skills.
t = call({ id: "alpha" }, "g3");
await chat("user", t);
r = first(t);
check("G3 a regular user's turn has no skill_load", r && !r.tools.includes("skill_load"), JSON.stringify(r?.tools));
check("G3 nor the catalog", r && !r.sentinels.includes("ALPHA-DESC-SENTINEL"), JSON.stringify(r?.sentinels));
check("G3 and calling it loads nothing", !records().filter((x) => x.trigger === t).some((x) => x.toolMessages.some((m) => m.includes("ALPHA-BODY-SENTINEL"))));

// G4. routing.pi.noExtensions.
setConfig((c) => { c.routing.pi.noExtensions = true; });
t = call({ id: "alpha" }, "g4");
await chat("admin", t);
r = first(t);
check("G4 noExtensions: no skill_load", r && !r.tools.includes("skill_load"), JSON.stringify(r?.tools));
check("G4 noExtensions: the skills' full text is in the prompt", r?.sentinels?.includes("ALPHA-BODY-SENTINEL") && r.sentinels.includes("BETA-BODY-SENTINEL") && !r.sentinels.includes("GAMMA-BODY-SENTINEL"), JSON.stringify(r?.sentinels));
setConfig((c) => { c.routing.pi.noExtensions = false; });

// G5. skills.loadOnDemand false.
setConfig((c) => { c.skills.loadOnDemand = false; });
t = call({ id: "alpha" }, "g5");
await chat("admin", t);
r = first(t);
check("G5 off: no skill_load", r && !r.tools.includes("skill_load"), JSON.stringify(r?.tools));
check("G5 off: the skills' full text is in the prompt", r?.sentinels?.includes("ALPHA-BODY-SENTINEL"), JSON.stringify(r?.sentinels));

// G6. The Skills page.
const skillsPage = async () => {
  const res = await fetch(`${process.env.BASE}/admin/skills`, { headers: { authorization: `Bearer ${process.env.SKILL_LOAD_TOKEN}`, "x-mindstone-admin-token": process.env.SKILL_LOAD_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" } });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`GET /admin/skills: ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw);
};
let page = await skillsPage();
check("G6 off: loadOnDemand false", page.loadOnDemand === false, JSON.stringify(page.loadOnDemand));
check("G6 off: a skill over the budget in full is not inPrompt", page.skills?.find((s) => s.id === "bigone")?.inPrompt === false, JSON.stringify(page.skills));
// overBudget marks a skill past the budget, never one that is in it or disabled (the Console tells them apart).
check("G6 off: overBudget on the skill past the budget", page.skills?.find((s) => s.id === "bigone")?.overBudget === true, JSON.stringify(page.skills));
check("G6 off: no overBudget on a skill in the prompt or a disabled one", !page.skills?.some((s) => s.id !== "bigone" && s.overBudget), JSON.stringify(page.skills));
setConfig((c) => { delete c.skills.loadOnDemand; });
page = await skillsPage();
const row = (id) => page.skills?.find((s) => s.id === id && s.source === "installed");
check("G6 on: loadOnDemand true", page.loadOnDemand === true, JSON.stringify(page.loadOnDemand));
check("G6 on: nothing is overBudget when the catalog fits", !page.skills?.some((s) => s.overBudget), JSON.stringify(page.skills));
check("G6 inPrompt: the catalog's", row("alpha")?.inPrompt === true && row("beta")?.inPrompt === true && row("bigone")?.inPrompt === true && row("gamma")?.inPrompt === false && row("gamma")?.disabled === true, JSON.stringify(page.skills));
// Control: back on, the owner's turn has the tool again (the config is read per turn).
t = call({ id: "beta" }, "g6");
await chat("admin", t);
check("G6 control: back on, the tool is back", first(t)?.tools?.includes("skill_load") && toolResult(t).includes("BETA-BODY-SENTINEL"), toolResult(t));
if (bad.length) { console.error(bad.map((b) => `FAIL ${b}`).join("\n")); process.exit(1); }
console.log("gateway ok");
JS

echo "PASS: skills reach a pi-session turn as a capped catalog with no skill's text, skill_load returns a turn's own skills' full text (read at call time, capped, escaped) and refuses anything else naming what it can load, and the full form stays for noExtensions, skills.loadOnDemand false, a turn without tools and every other surface"
