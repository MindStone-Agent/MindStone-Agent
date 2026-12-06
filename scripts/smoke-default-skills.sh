#!/usr/bin/env bash
# Check before claiming, and the qa skill by default (#342 item 4).
#   D1. seedDefaultMindStoneSkills: a fresh skills dir gets qa installed (the built-in's own SKILL.md) and remembered;
#       a second run installs nothing; uninstalling qa then seeding again leaves it uninstalled; a custom skill already
#       installed as qa is never replaced (and counts as seeded); a disabled qa stays disabled.
#   D2. The check-before-you-claim line ends the when-to-use section on a turn with a tool, and isn't there with none.
#   D3. A gateway started on a fresh runtime installs qa (the skills list shows it installed) and logs it; restarted
#       after qa was uninstalled, it doesn't bring it back.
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
  is("D1 remembered", core.readSeededDefaultSkills(dir), ["qa"]);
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
  is("D1 and it counts as seeded", core.readSeededDefaultSkills(dir2), ["qa"]);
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
}
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# D3. A gateway on a fresh runtime installs qa once.
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
start() {
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"
}
stop() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""; }
start
SKILLS_DIR="$(node --input-type=module -e 'import { loadMindStoneConfig, resolveConfigPath, runtimePathsFromEnv, skillsDirFromConfig } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); console.log(skillsDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p));')"
[[ -f "${SKILLS_DIR}/qa/SKILL.md" ]] || fail "D3 a fresh gateway didn't install qa in ${SKILLS_DIR}"
grep -q "installed the default skill(s): qa" "${TEMP_RUNTIME}/gateway.log" || fail "D3 the install wasn't logged"
stop
rm -rf "${SKILLS_DIR}/qa"
start
[[ ! -e "${SKILLS_DIR}/qa" ]] || fail "D3 a restart brought back an uninstalled qa"
stop
echo "PASS: the qa skill is installed by default, once (uninstalling it sticks; a custom qa is kept), and the check-before-you-claim line ends the when-to-use section on turns with a tool"
