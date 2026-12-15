#!/usr/bin/env bash
# Check before claiming, and the qa skill by default (#342 item 4).
#   D1. seedDefaultMindStoneSkills: a fresh skills dir gets qa installed (the built-in's own SKILL.md) and remembered
#       (#462: every other built-in is seeded too, off by default; smoke-skill-availability.sh checks those);
#       a second run installs nothing; uninstalling qa then seeding again leaves it uninstalled; a custom skill already
#       installed as qa is never replaced (and counts as seeded); a disabled qa stays disabled; qa is skipped, and
#       not remembered, when it would push an installed skill out of the prompt budget; one the caller says was
#       uninstalled before is not installed and is remembered.
#   D2. The check-before-you-claim line ends the when-to-use section on a turn with a tool that does work or can
#       check it (bash, read, write, edit, delegate, share_file), and isn't there with none, or only memory, web or
#       save tools.
#   D3. A gateway: with a config that doesn't load, installs nothing; on a fresh runtime, installs qa (its SKILL.md
#       in the skills directory), logs it and audits it as the system's; restarted after qa was uninstalled, doesn't
#       bring it back; on a runtime whose audit log records qa uninstalled (an install from before the marker file),
#       doesn't install it.
# Binds gateway port base+88.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-default-skills-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 88))"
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
echo "== Default skills and check-before-claiming smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

node --input-type=module <<'JS' || fail "units"
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
import { toolsStatement, VERIFY_LINE } from "./packages/mindstone-gateway/dist/pi-tools-statement-extension.js";
const bad = [];
const is = (label, got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) bad.push(`${label}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`); };
// D1.
{
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ms-seed-"));
  is("D1 a fresh dir gets qa", core.seedDefaultMindStoneSkills(dir).installed, ["qa"]);
  const builtin = core.builtinMindStoneSkills().find((s) => s.artifact.id === "qa");
  const md = fs.readFileSync(path.join(dir, "qa", "SKILL.md"), "utf8");
  if (md !== (builtin.skillMarkdown ?? "")) bad.push("D1 the installed qa isn't the built-in's SKILL.md");
  is("D1 remembered, with every built-in (#462: the others off)", core.readSeededDefaultSkills(dir), core.builtinMindStoneSkills().map((s) => s.artifact.id).sort());
  is("D1 a second run installs nothing", core.seedDefaultMindStoneSkills(dir).installed, []);
  const un = core.uninstallMindStoneSkill(dir, "qa");
  if (!un.ok) bad.push("D1 control: uninstall failed: " + JSON.stringify(un));
  is("D1 uninstalled stays uninstalled", core.seedDefaultMindStoneSkills(dir).installed, []);
  is("D1 and its folder stays gone", fs.existsSync(path.join(dir, "qa")), false);
  // A custom qa already installed is never replaced.
  const dir2 = fs.mkdtempSync(path.join(os.tmpdir(), "ms-seed-"));
  core.writeInstalledMindStoneSkill(dir2, { ...builtin.artifact, label: "My own QA", origin: "custom" }, "CUSTOM QA BODY");
  is("D1 a custom qa isn't replaced", core.seedDefaultMindStoneSkills(dir2).installed, []);
  is("D1 its body is kept", fs.readFileSync(path.join(dir2, "qa", "SKILL.md"), "utf8").trim(), "CUSTOM QA BODY");
  is("D1 and it counts as seeded", core.readSeededDefaultSkills(dir2).includes("qa"), true);
  // Over the budget: an installed skill that qa would push out keeps its place, and qa waits for a later start.
  const dir3 = fs.mkdtempSync(path.join(os.tmpdir(), "ms-seed-"));
  core.writeInstalledMindStoneSkill(dir3, { ...builtin.artifact, id: "big", label: "Big", origin: "custom" }, "x".repeat(core.SKILLS_PROMPT_BUDGET - 4000));
  const before3 = core.buildMindStoneSkillsPrompt(dir3);
  is("D1 control: the big skill fits alone", before3.inPrompt, ["big"]);
  const over = core.seedDefaultMindStoneSkills(dir3);
  is("D1 over the budget, qa isn't installed", over.installed, []);
  is("D1 and says why", over.skipped, [{ id: "qa", reason: "over_budget" }]);
  is("D1 and isn't remembered", core.readSeededDefaultSkills(dir3).includes("qa"), false);
  is("D1 the big skill stays in the prompt", core.buildMindStoneSkillsPrompt(dir3).inPrompt, ["big"]);
  // Room made: the next start installs it.
  core.uninstallMindStoneSkill(dir3, "big");
  is("D1 with room, a later start installs qa", core.seedDefaultMindStoneSkills(dir3).installed, ["qa"]);
  // Uninstalled before the marker file existed: not installed, and remembered.
  const dir4 = fs.mkdtempSync(path.join(os.tmpdir(), "ms-seed-"));
  const asked = [];
  is("D1 uninstalled before isn't installed", core.seedDefaultMindStoneSkills(dir4, { uninstalledBefore: (id) => (asked.push(id), id === "qa") }).installed, []);
  is("D1 the caller was asked about qa", asked.includes("qa"), true);
  is("D1 and it's remembered", core.readSeededDefaultSkills(dir4).includes("qa"), true);
  is("D1 and its folder isn't there", fs.existsSync(path.join(dir4, "qa")), false);
}
// D2.
{
  const withTools = toolsStatement(["read", "mindstone_memory_search"]);
  const lines = withTools.split("\n");
  const at = lines.indexOf(VERIFY_LINE);
  if (at < 0) bad.push("D2 the check line is missing: " + withTools);
  else if (!/^- (read|mindstone_memory_search):/.test(lines[at - 1] ?? "")) bad.push("D2 the check line doesn't follow the tools' lines");
  if (VERIFY_LINE.length > 400) bad.push("D2 the check line is over 400 characters");
  if (toolsStatement([]).includes("check before you claim")) bad.push("D2 the check line is on a turn with no tools");
  for (const only of [["mindstone_memory_search", "mindstone_memory_read"], ["web_search", "web_fetch"], ["memory_save", "working_note_add"]]) {
    if (toolsStatement(only).includes("check before you claim")) bad.push("D2 the check line is on a turn with only " + only.join(", "));
  }
  for (const one of ["bash", "read", "write", "edit", "delegate", "share_file"]) {
    if (!toolsStatement([one]).split("\n").includes(VERIFY_LINE)) bad.push("D2 the check line is missing with " + one);
  }
}
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# D3. A gateway on a fresh runtime installs qa once.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
CONFIG_FILE="$(node --input-type=module -e 'import { resolveConfigPath, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js"; console.log(resolveConfigPath(process.env, runtimePathsFromEnv()));')"
[[ -f "${CONFIG_FILE}" ]] || fail "D3 control: no config at ${CONFIG_FILE}"
cp "${CONFIG_FILE}" "${TEMP_RUNTIME}/config.good"
start() {
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"
}
stop() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""; }
SKILLS_DIR="$(node --input-type=module -e 'import { loadMindStoneConfig, resolveConfigPath, runtimePathsFromEnv, skillsDirFromConfig } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); console.log(skillsDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p));')"
# A config that doesn't load: nothing is seeded, and it says so.
printf '{ not json' >"${CONFIG_FILE}"
start
grep -q "the default skills were not checked: the config file doesn't load" "${TEMP_RUNTIME}/gateway.log" || fail "D3 a broken config wasn't logged"
[[ ! -e "${SKILLS_DIR}/qa" && ! -e "${SKILLS_DIR}/defaults-seeded.json" ]] || fail "D3 a broken config still seeded"
stop
cp "${TEMP_RUNTIME}/config.good" "${CONFIG_FILE}"
start
[[ -f "${SKILLS_DIR}/qa/SKILL.md" ]] || fail "D3 a fresh gateway didn't install qa in ${SKILLS_DIR}"
grep -q "installed the default skill(s): qa" "${TEMP_RUNTIME}/gateway.log" || fail "D3 the install wasn't logged"
grep -q '"userId":"system","action":"skill_installed","skill":"qa","reason":"default_skill"' "${TEMP_RUNTIME}/data/admin/audit.jsonl" 2>/dev/null \
  || grep -rq '"userId":"system","action":"skill_installed","skill":"qa"' "${TEMP_RUNTIME}" --include=audit.jsonl || fail "D3 the install wasn't audited as the system's"
stop
rm -rf "${SKILLS_DIR}/qa"
start
[[ ! -e "${SKILLS_DIR}/qa" ]] || fail "D3 a restart brought back an uninstalled qa"
stop
# An install from before the marker file: the audit log records qa uninstalled, so it isn't installed.
rm -f "${SKILLS_DIR}/defaults-seeded.json"
AUDIT_FILE="$(find "${TEMP_RUNTIME}" -name audit.jsonl | head -1)"
[[ -n "${AUDIT_FILE}" ]] || fail "D3 control: no audit log"
printf '{"at":"2026-01-01T00:00:00.000Z","userId":"admin","action":"skill_uninstalled","skill":"qa"}\n' >>"${AUDIT_FILE}"
start
[[ ! -e "${SKILLS_DIR}/qa" ]] || fail "D3 qa came back though the audit log records it uninstalled"
grep -q '"qa"' "${SKILLS_DIR}/defaults-seeded.json" || fail "D3 the uninstalled qa wasn't remembered"
stop
echo "PASS: the qa skill is installed by default, once (uninstalling it sticks; a custom qa is kept), and the check-before-you-claim line ends the when-to-use section on turns with a tool"
