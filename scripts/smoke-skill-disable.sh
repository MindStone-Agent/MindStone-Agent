#!/usr/bin/env bash
# Skill disable / enable smoke (#287): POST /admin/skills/<id>/disable and
# /enable on a running gateway.
#   - a disabled skill stays installed and listed (disabled: true, inPrompt
#     false) but is out of every path to the agent: the owner's prompt (the
#     prompt the mock provider receives), the same conversation's next turn, a
#     persona's skill list, a workflow step's skill list, the persona catalog
#     the agent proposes from, and the Pi adapter's prompt section; the agent
#     is told it is disabled, by id only; enabled again, it is back everywhere
#   - a persona or workflow that lists a disabled skill says so: the turn's
#     record names it with a note, GET /admin/personas/<id> and
#     GET /admin/workflows/<id> carry disabledSkills, `mindstone skill status`
#     says disabled, and an agent's persona proposal naming it is refused in
#     those words
#   - permissions: disabling needs no advanced-settings permission, enabling
#     does (403); both need the admin credential and role, as install does;
#     both are audited
#   - 404 for a skill that isn't installed (never installed, only a draft, a
#     built-in that isn't installed, "drafts", not a skill id)
#   - uninstalling a disabled skill takes it off the list, so installing it
#     again starts enabled; replacing a disabled skill with a new version keeps
#     it disabled
#   - a list of disabled skills that can't be read (bad JSON, a link) fails
#     closed: no installed skill is loaded, every one is listed as disabled,
#     and disable/enable refuse to rewrite it (409)
#   - disable/enable change nothing but the list
# Binds gateway port base+69; serialize per smoke protocol. Synthetic strings only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-disable-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 69))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export DISABLE_TOKEN="skill-disable-smoke-service-token"
export DISABLE_ADMIN_TOKEN="skill-disable-smoke-admin-token"
export CAPTURE="${TEMP_RUNTIME}/capture.jsonl" MINDSTONE_AGENT_MOCK_CAPTURE=1
cd "${PROJECT_ROOT}"
echo "== Skill disable smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
# This smoke installs and uninstalls the built-in qa itself: the gateway's default install of the built-ins (#342 item 4,
# #462) is marked done, so it starts with no installed skill.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinMindStoneSkills, loadMindStoneConfig, resolveConfigPath, runtimePathsFromEnv, skillsDirFromConfig } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = skillsDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinMindStoneSkills().map((x) => x.artifact.id) }) + "\n");'
# The built-in personas count as seeded too (persona/defaults.ts): seeding one installs its skills, which this smoke doesn't expect.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinPersonaIds, loadMindStoneConfig, personasDirFromConfig, resolveConfigPath, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = personasDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinPersonaIds() }) + "\n");'
DATA="${TEMP_RUNTIME}/mindstone"
SKILLS="${DATA}/skills"
LIST="${SKILLS}/disabled.json"
AUDIT="${DATA}/admin/audit.jsonl"
PERMS="${DATA}/admin/permissions.json"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
RUNTIME_BASE="$(basename "${TEMP_RUNTIME}")"

set_config() { # set_config <persona-or-empty> [workflow-or-empty]
  PERSONA="${1:-}" WORKFLOW="${2:-}" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "DISABLE_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "DISABLE_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "disable", "captureFile": os.environ["CAPTURE"]}}
c["personas"] = {"active": os.environ["PERSONA"]} if os.environ["PERSONA"] else {}
c["workflows"] = {"active": os.environ["WORKFLOW"]} if os.environ["WORKFLOW"] else {}
# The ids-only disabled line (#287) is what turns get with the "Available to turn on" block off (#462); the block,
# which gives a disabled skill its line instead, is checked by smoke-skill-availability.sh.
c["skills"] = {**c.get("skills", {}), "listAvailable": False}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}
set_config

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 30); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done

fail() { echo "$*" >&2; exit 1; }
SERVICE=(-H "Authorization: Bearer ${DISABLE_TOKEN}")
ADMIN=("${SERVICE[@]}" -H "x-mindstone-admin-token: ${DISABLE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
get() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
post() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
# The new routes take no body, as uninstall doesn't.
toggle() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" "${BASE}/admin/skills/$1/$2"; }
del() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' -X DELETE "${ADMIN[@]}" "${BASE}$1"; }
expect() { local got="$1" want="$2" label="$3"; [[ "${got}" == "${want}" ]] || fail "${label}: expected ${want}, got ${got}: $(cat "${BODY}")"; }
body_is() { [[ "$(node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))))' "${BODY}")" == "$1" ]] || fail "$2: expected the body $1, got $(cat "${BODY}")"; }
body_code() { grep -Eq "\"code\": ?\"$1\"" "${BODY}" || fail "$2: expected the code $1, got $(cat "${BODY}")"; }
body_js() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (!('"$1"')) { console.error(process.argv[2] + ": " + JSON.stringify(b)); process.exit(1); }' "${BODY}" "$2"; }
no_host_path() { if grep -q -- "${RUNTIME_BASE}" "$1"; then fail "$2 showed a host path: $(grep -- "${RUNTIME_BASE}" "$1" | head -3)"; fi; }
grant() { expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "granting advanced settings"; }
audited() { grep -q "$1" "${AUDIT}" || fail "$2: not audited: $(tail -3 "${AUDIT}")"; }
list_is() { # list_is <json array> <label>: the ids disabled.json holds
  [[ "$(node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).disabled))' "${LIST}")" == "$1" ]] || fail "$2: disabled.json should hold $1: $(cat "${LIST}")"
}
turn=0
chat() { # chat <label>: one owner turn; its prompt lands in <label>.prompt, its record in <label>.entry
  turn=$((turn + 1))
  : > "${CAPTURE}"
  local conv="${CONV:-disable-${turn}}" code
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H 'content-type: application/json' \
    -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H "x-mindstone-conversation-id: ${conv}" \
    -d '{"model":"mindstone/default","messages":[{"role":"user","content":"What can you do for me today?"}]}' "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || fail "the owner turn for $1 failed (${code}): $(cat "${BODY}")"
  node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean); if (!l.length) { console.error("the mock provider captured no prompt"); process.exit(1); } process.stdout.write(JSON.parse(l.pop()).messages.map((m)=>m.text??"").join("\n"))' "${CAPTURE}" > "${TEMP_RUNTIME}/$1.prompt"
  # The turn's assistant record, from the transcripts (its session key ends with :<conversation>).
  CONV="${conv}" DIR="${DATA}/transcripts" node -e '
const fs = require("fs"), path = require("path");
let last = {};
for (const f of fs.readdirSync(process.env.DIR)) {
  if (!f.endsWith(".jsonl")) continue;
  for (const line of fs.readFileSync(path.join(process.env.DIR, f), "utf8").split("\n")) {
    if (!line.trim()) continue;
    const e = JSON.parse(line);
    if (e.role === "assistant" && typeof e.sessionKey === "string" && e.sessionKey.endsWith(":" + process.env.CONV)) last = e.metadata ?? {};
  }
}
process.stdout.write(JSON.stringify(last));' > "${TEMP_RUNTIME}/$1.entry"
}
in_prompt() { # in_prompt <label> <present|absent> <text>...
  local label="$1" mode="$2"; shift 2
  for text in "$@"; do
    if grep -qF -- "${text}" "${TEMP_RUNTIME}/${label}.prompt"; then
      [[ "${mode}" == present ]] || fail "${label}: '${text}' is in the prompt and should not be"
    else
      [[ "${mode}" == absent ]] || fail "${label}: '${text}' is missing from the prompt"
    fi
  done
}
entry_js() { node -e 'const a=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (!('"$2"')) { console.error(process.argv[2] + ": " + JSON.stringify(a.personaComponents ?? a)); process.exit(1); }' "${TEMP_RUNTIME}/$1.entry" "$3"; }
# skill_row <id> <js over s>: the installed row of GET /admin/skills.
skill_row() {
  expect "$(get /admin/skills)" 200 "listing skills"
  node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const s=b.skills.find((k)=>k.id===process.argv[2]&&k.source==="installed"); if (!s || !('"$2"')) { console.error(process.argv[3] + ": " + JSON.stringify(b)); process.exit(1); }' "${BODY}" "$1" "$3"
}
snapshot() { # everything under skills, personas, workflows and config.json but disabled.json
  DATA="${DATA}" node -e '
const fs = require("fs"), path = require("path"), crypto = require("crypto");
const out = [];
const walk = (p) => {
  if (p === path.join(process.env.DATA, "skills", "disabled.json")) return;
  const st = fs.lstatSync(p);
  const rel = path.relative(process.env.DATA, p);
  if (st.isSymbolicLink()) out.push(`link ${rel} -> ${fs.readlinkSync(p)}`);
  else if (st.isDirectory()) { out.push(`dir ${rel}`); for (const name of fs.readdirSync(p).sort()) walk(path.join(p, name)); }
  else out.push(`file ${rel} ${crypto.createHash("sha256").update(fs.readFileSync(p)).digest("hex")}`);
};
for (const top of ["skills", "personas", "workflows", "config.json"]) if (fs.existsSync(path.join(process.env.DATA, top))) walk(path.join(process.env.DATA, top));
process.stdout.write(crypto.createHash("sha256").update(out.join("\n")).digest("hex") + " " + out.length);'
}
DISABLED_LINE="An admin has disabled these installed skills"
PERSONA_DISABLED_LINE="This turn's skill list names these skills, but an admin has disabled them"

# --- 0. Set up: three installed skills, a draft that was never installed.
grant
for id in alpha beta gamma; do
  # The body is built first: bash 3.2 mangles escaped quotes inside "$( )".
  draft="$(ID="${id}" node -e 'const id=process.env.ID; process.stdout.write(JSON.stringify({ id, label: "Skill " + id, description: "The " + id + " skill", instructions: "# " + id + "\n" + id.toUpperCase() + "-SENTINEL-287" }))')"
  expect "$(post /admin/skills/drafts "${draft}")" 200 "drafting ${id}"
  expect "$(post "/admin/skills/${id}/install" '{}')" 200 "installing ${id}"
done
expect "$(post /admin/skills/drafts '{"id":"draft-only","label":"Draft only","description":"Never installed","instructions":"DRAFT-ONLY-SENTINEL-287"}')" 200 "drafting draft-only"
[[ ! -e "${LIST}" ]] || fail "control: nothing is disabled yet, so there should be no list"
chat control
in_prompt control present '<skill id="alpha">' "ALPHA-SENTINEL-287" "BETA-SENTINEL-287" "GAMMA-SENTINEL-287"
in_prompt control absent "${DISABLED_LINE}"
skill_row alpha 's.inPrompt === true && s.disabled === undefined' "control: alpha should be in the prompt and not disabled"
echo "set up ok"

# --- 1. Refused callers: the answers install gives them, and nothing changes.
ALL="$(snapshot)"
for action in disable enable; do
  path="/admin/skills/alpha/${action}"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' "${BASE}${path}")"
  expect "${code}" 401 "${action} with no credential at all"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' "${BASE}${path}")"
  expect "${code}" 401 "${action} without the admin credential"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H "x-mindstone-admin-token: ${DISABLE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user' "${BASE}${path}")"
  expect "${code}" 403 "${action} as a regular user"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H "x-mindstone-admin-token: ${DISABLE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' "${BASE}${path}")"
  expect "${code}" 400 "${action} without a user id"
done
[[ ! -e "${LIST}" ]] || fail "a refused caller wrote the list"
[[ "$(snapshot)" == "${ALL}" ]] || fail "a refused caller changed something"
echo "refused callers ok"

# --- 2. 404: only an installed skill can be disabled or enabled.
for action in disable enable; do
  for id in never-installed draft-only qa integration-builder drafts; do
    expect "$(toggle "${id}" "${action}")" 404 "${action} ${id}, not installed"
    body_code not_found "${action} ${id}, not installed"
    no_host_path "${BODY}" "${action} ${id}"
  done
  for bad in "Alpha" "alpha%2f" ".." "alpha/x" "-alpha" ""; do
    expect "$(toggle "${bad}" "${action}")" 404 "${action} '${bad}', not a skill id"
  done
done
audited '"action":"refused","status":404,"reason":"not_found","skill":"draft-only"' "the 404 for a draft"
[[ ! -e "${LIST}" ]] || fail "a 404 wrote the list"
[[ -f "${SKILLS}/drafts/draft-only/SKILL.md" ]] || fail "a 404 touched the draft"
echo "not installed ok"

# --- 3. Disable, without the advanced-settings permission: allowed. Enable without it: 403.
printf '{"advancedSettings":false}\n' > "${PERMS}"
ALL="$(snapshot)"
CONV=same-conversation chat same-before
in_prompt same-before present "ALPHA-SENTINEL-287"
expect "$(toggle alpha disable)" 200 "disabling alpha without the advanced permission"
body_is '{"ok":true,"id":"alpha","disabled":true}' "disabling alpha"
list_is '["alpha"]' "after disabling alpha"
[[ "$(snapshot)" == "${ALL}" ]] || fail "disabling changed something other than the list"
[[ -f "${SKILLS}/alpha/SKILL.md" ]] || fail "disabling removed the skill's files"
audited '"userId":"smoke-admin","action":"skill_disabled","skill":"alpha"}' "disabling alpha"
expect "$(toggle alpha enable)" 403 "enabling without the advanced permission"
body_code advanced "enabling without the advanced permission"
audited '"action":"refused","status":403,"reason":"advanced","skill":"alpha"' "the refused enable"
list_is '["alpha"]' "after the refused enable"
echo "permissions ok"

# --- 4. Disabled: listed, marked, and out of the prompt (also the same conversation's next turn).
skill_row alpha 's.disabled === true && s.inPrompt === false' "alpha should be listed as installed, disabled and not in the prompt"
skill_row beta 's.disabled === undefined && s.inPrompt === true' "beta should be untouched"
expect "$(get '/admin/skills/alpha?source=installed')" 200 "reading the disabled alpha"
body_js 'b.skill.disabled === true && b.skill.skillMarkdown.includes("ALPHA-SENTINEL-287")' "the disabled skill reads with disabled: true and its content"
CONV=same-conversation chat same-after
in_prompt same-after absent '<skill id="alpha">' "ALPHA-SENTINEL-287"
in_prompt same-after present "BETA-SENTINEL-287" "GAMMA-SENTINEL-287" "${DISABLED_LINE}"
grep -F "${DISABLED_LINE}" "${TEMP_RUNTIME}/same-after.prompt" | grep -q 'must not act on them: alpha\.' || fail "the prompt should name alpha, by id, as disabled: $(grep -F "${DISABLED_LINE}" "${TEMP_RUNTIME}/same-after.prompt")"
# Disabling twice is not an error, and is audited as unchanged.
expect "$(toggle alpha disable)" 200 "disabling alpha twice"
audited '"action":"skill_disabled","skill":"alpha","unchanged":true' "the second disable"
list_is '["alpha"]' "after disabling twice"
# The persona catalog the agent proposes from leaves it out.
grep -F "On this install, the existing ids are: installed skills:" "${TEMP_RUNTIME}/same-after.prompt" > "${TEMP_RUNTIME}/catalog.line" || fail "the persona catalog is missing from the prompt"
grep -q "installed skills: beta, gamma;" "${TEMP_RUNTIME}/catalog.line" || fail "the catalog should offer beta and gamma, not alpha: $(cat "${TEMP_RUNTIME}/catalog.line")"
# The Pi adapter's prompt section (the pi-session runner) leaves it out too.
MINDSTONE_AGENT_DATA_DIR="${DATA}" PROJECT_ROOT="${PROJECT_ROOT}" node --input-type=module -e '
const adapter = await import(process.env.PROJECT_ROOT + "/packages/mindstone-pi-adapter/dist/index.js");
const { text } = adapter.buildPiAdapterSkillsContext();
if (text.includes("ALPHA-SENTINEL-287") || text.includes("<skill id=\"alpha\">")) { console.error("the Pi adapter still loads the disabled skill"); process.exit(1); }
if (!text.includes("BETA-SENTINEL-287") || !text.includes("must not act on them: alpha.")) { console.error("the Pi adapter section is wrong: " + text.slice(0, 400)); process.exit(1); }'
# An agent's persona proposal that lists it is refused, in those words.
DATA="${DATA}" PROJECT_ROOT="${PROJECT_ROOT}" node --input-type=module -e '
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const catalog = core.personaComponentCatalog({ skillsDir: process.env.DATA + "/skills", workflowsDir: process.env.DATA + "/workflows", knowledgebasesDir: process.env.DATA + "/knowledgebases" });
if (catalog.skills.includes("alpha") || JSON.stringify(catalog.disabledSkills) !== JSON.stringify(["alpha"])) { console.error("catalog: " + JSON.stringify(catalog)); process.exit(1); }
const components = { listed: { skills: ["alpha"], workflows: [], knowledgebases: [] }, skills: [], workflows: [], knowledgebases: [] };
const reason = core.unknownPersonaComponent(components, catalog);
if (reason !== "it lists a skill \"alpha\" that an admin has disabled") { console.error("proposal refusal: " + reason); process.exit(1); }
const step = { listed: { skills: [], workflows: [], knowledgebases: [] }, skills: [], knowledgebases: [], workflows: [{ id: "wf-new", definition: { steps: [{ id: "s", kind: "route", skills: ["alpha"] }] } }] };
const stepReason = core.unknownPersonaComponent(step, catalog);
if (stepReason !== "its new workflow \"wf-new\" names a skill \"alpha\" that an admin has disabled") { console.error("workflow step refusal: " + stepReason); process.exit(1); }'
echo "disabled out of the prompt ok"

# --- 5. A persona that lists the disabled skill says so, and still answers with its other skill.
grant
expect "$(post /admin/personas '{"id":"reporter","name":"Reporter","personaMarkdown":"# Reporter\n\nREPORTER-PERSONA-287","skills":["alpha","beta"]}')" 201 "creating a persona that lists the disabled skill"
set_config reporter
chat persona
in_prompt persona present "REPORTER-PERSONA-287" "BETA-SENTINEL-287" "${PERSONA_DISABLED_LINE}"
in_prompt persona absent "ALPHA-SENTINEL-287" '<skill id="alpha">' "GAMMA-SENTINEL-287"
entry_js persona 'JSON.stringify(a.personaComponents?.skillsDisabled) === JSON.stringify(["alpha"]) && /skill alpha is disabled/.test(a.personaComponents.skillsDisabledNote) && JSON.stringify(a.personaComponents.skillsInPrompt) === JSON.stringify(["beta"])' "persona: the turn record should name alpha as disabled"
expect "$(get /admin/personas/reporter)" 200 "reading the persona"
body_js 'JSON.stringify(b.persona.skills) === JSON.stringify(["alpha","beta"]) && JSON.stringify(b.persona.disabledSkills) === JSON.stringify(["alpha"])' "the persona keeps alpha in its list and names it as disabled"
STATUS_JSON="$(./scripts/mindstone skill status --json)"
STATUS_JSON="${STATUS_JSON}" node -e 'const s=JSON.parse(process.env.STATUS_JSON); const r=Object.fromEntries((s.personaRefs?.skills ?? []).map((x)=>[x.id,x.status])); if (r.alpha !== "disabled" || r.beta !== "installed") { console.error("skill status should say alpha is disabled: " + JSON.stringify(s.personaRefs)); process.exit(1); }'
LIST_JSON="$(./scripts/mindstone skill list --json)"
LIST_JSON="${LIST_JSON}" node -e 'const s=JSON.parse(process.env.LIST_JSON).skills; const a=s.find((k)=>k.id==="alpha"&&k.source==="installed"); const b=s.find((k)=>k.id==="beta"&&k.source==="installed"); if (a?.disabled !== true || b?.disabled !== undefined) { console.error("skill list should mark alpha disabled: " + JSON.stringify(s)); process.exit(1); }'
# Saving the persona with the disabled skill in its list is allowed: it is installed.
expect "$(curl -s -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d '{"skills":["alpha","beta"]}' "${BASE}/admin/personas/reporter")" 200 "saving a persona list that names a disabled skill"
echo "persona ok"

# --- 6. A workflow step that lists the disabled skill narrows to the others, and says so.
mkdir -p "${DATA}/workflows/wf-narrow"
printf '%s\n' '{"name":"wf-narrow","steps":[{"id":"narrow","kind":"route","skills":["alpha","beta"]}]}' > "${DATA}/workflows/wf-narrow/workflow.json"
expect "$(curl -s -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d '{"skills":["alpha","beta","gamma"]}' "${BASE}/admin/personas/reporter")" 200 "giving the persona all three skills"
set_config reporter wf-narrow
chat workflow
in_prompt workflow present "BETA-SENTINEL-287" "${PERSONA_DISABLED_LINE}"
in_prompt workflow absent "ALPHA-SENTINEL-287" "GAMMA-SENTINEL-287"
entry_js workflow 'JSON.stringify(a.personaComponents?.skills) === JSON.stringify(["alpha","beta"]) && JSON.stringify(a.personaComponents.skillsDisabled) === JSON.stringify(["alpha"])' "workflow: the step's disabled skill should be named"
expect "$(get /admin/workflows/wf-narrow)" 200 "reading the workflow"
body_js 'JSON.stringify(b.disabledSkills) === JSON.stringify(["alpha"])' "the workflow names its disabled step skill"
set_config
echo "workflow ok"

# --- 7. Enable (with the permission): back in the list and the prompt.
grant
expect "$(toggle alpha enable)" 200 "enabling alpha"
body_is '{"ok":true,"id":"alpha","disabled":false}' "enabling alpha"
list_is '[]' "after enabling alpha"
audited '"userId":"smoke-admin","action":"skill_enabled","skill":"alpha"}' "enabling alpha"
skill_row alpha 's.disabled === undefined && s.inPrompt === true' "alpha should be back in the prompt"
chat enabled
in_prompt enabled present '<skill id="alpha">' "ALPHA-SENTINEL-287" "BETA-SENTINEL-287"
in_prompt enabled absent "${DISABLED_LINE}"
expect "$(toggle alpha enable)" 200 "enabling alpha twice"
audited '"action":"skill_enabled","skill":"alpha","unchanged":true' "the second enable"
echo "enable ok"

# --- 8. Uninstalling a disabled skill takes it off the list; installed again, it starts enabled.
expect "$(toggle gamma disable)" 200 "disabling gamma"
list_is '["gamma"]' "after disabling gamma"
expect "$(del /admin/skills/gamma)" 200 "uninstalling the disabled gamma"
list_is '[]' "after uninstalling gamma"
expect "$(post /admin/skills/drafts '{"id":"gamma","label":"Skill gamma","description":"The gamma skill","instructions":"# gamma\nGAMMA-TWO-SENTINEL-287"}')" 200 "drafting gamma again"
expect "$(post /admin/skills/gamma/install '{}')" 200 "installing gamma again"
chat reinstalled
in_prompt reinstalled present "GAMMA-TWO-SENTINEL-287"
# An entry left by a skill removed by hand doesn't disable a fresh install of that id.
expect "$(toggle gamma disable)" 200 "disabling gamma again"
rm -rf "${SKILLS}/gamma"
list_is '["gamma"]' "after removing gamma by hand"
expect "$(post /admin/skills/drafts '{"id":"gamma","label":"Skill gamma","description":"The gamma skill","instructions":"# gamma\nGAMMA-THREE-SENTINEL-287"}')" 200 "drafting gamma a third time"
expect "$(post /admin/skills/gamma/install '{}')" 200 "installing gamma a third time"
list_is '[]' "a fresh install forgets the old entry"
chat fresh
in_prompt fresh present "GAMMA-THREE-SENTINEL-287"
# Replacing a disabled skill with a new version keeps it disabled.
expect "$(toggle beta disable)" 200 "disabling beta"
expect "$(post /admin/skills/drafts '{"id":"beta","label":"Skill beta v2","description":"The beta skill","instructions":"# beta\nBETA-TWO-SENTINEL-287","force":true}')" 200 "drafting a new beta over the installed one"
expect "$(post /admin/skills/beta/install '{"force":true}')" 200 "replacing the disabled beta"
list_is '["beta"]' "a replaced disabled skill stays disabled"
skill_row beta 's.disabled === true && s.inPrompt === false' "the replaced beta should still be disabled"
chat replaced
in_prompt replaced absent "BETA-SENTINEL-287" "BETA-TWO-SENTINEL-287"
expect "$(toggle beta enable)" 200 "enabling the new beta"
chat replaced-enabled
in_prompt replaced-enabled present "BETA-TWO-SENTINEL-287"
echo "uninstall and replace ok"

# --- 9. A list that can't be read fails closed, and isn't rewritten.
printf '{ not json' > "${LIST}"
chat unreadable
in_prompt unreadable absent "ALPHA-SENTINEL-287" "BETA-TWO-SENTINEL-287" "GAMMA-THREE-SENTINEL-287"
in_prompt unreadable present "Every installed skill is disabled."
expect "$(get /admin/skills)" 200 "listing skills with a broken list"
body_js 'b.skills.filter((s)=>s.source==="installed").every((s)=>s.disabled===true && s.inPrompt===false) && typeof b.disabledListError === "string"' "every installed skill should be listed as disabled"
no_host_path "${BODY}" "the list with a broken disabled.json"
for action in disable enable; do
  expect "$(toggle alpha "${action}")" 409 "${action} with a broken list"
  body_code list_unreadable "${action} with a broken list"
  no_host_path "${BODY}" "${action} with a broken list"
done
[[ "$(cat "${LIST}")" == "{ not json" ]] || fail "a refused toggle rewrote the broken list"
# A link in its place fails closed the same way, whatever it points at.
rm "${LIST}"
printf '{"disabled":[]}\n' > "${TEMP_RUNTIME}/elsewhere.json"
ln -s "${TEMP_RUNTIME}/elsewhere.json" "${LIST}"
chat linked
in_prompt linked absent "ALPHA-SENTINEL-287" "BETA-TWO-SENTINEL-287"
expect "$(toggle alpha disable)" 409 "disabling with a linked list"
[[ -L "${LIST}" && "$(cat "${TEMP_RUNTIME}/elsewhere.json")" == '{"disabled":[]}' ]] || fail "a refused toggle followed or replaced the link"
rm "${LIST}"
chat fixed
in_prompt fixed present "ALPHA-SENTINEL-287" "BETA-TWO-SENTINEL-287" "GAMMA-THREE-SENTINEL-287"
no_host_path "${AUDIT}" "the admin audit"
echo "broken list ok"

# --- 10. An edit (a from-scratch draft over the same id) keeps the skill's lineage:
#         its origin and createdAt, and over an installed skill the next patch version.
expect "$(post /admin/skills/drafts '{"fromBuiltin":"qa"}')" 200 "drafting the built-in qa"
expect "$(post /admin/skills/qa/install '{}')" 200 "installing qa"
expect "$(get '/admin/skills/qa?source=installed')" 200 "reading the installed qa"
cp "${BODY}" "${TEMP_RUNTIME}/qa-installed.json"
expect "$(post /admin/skills/drafts '{"id":"qa","label":"QA edited","description":"Edited from the Console","instructions":"# QA\nEDITED-QA-287","force":true}')" 200 "editing qa as a draft"
expect "$(get '/admin/skills/qa?source=draft')" 200 "reading the edited draft"
cp "${BODY}" "${TEMP_RUNTIME}/qa-draft.json"
node -e '
const fs = require("fs");
const inst = JSON.parse(fs.readFileSync(process.argv[1], "utf8")).skill, draft = JSON.parse(fs.readFileSync(process.argv[2], "utf8")).skill;
const [a, b, c] = inst.version.split(/[.+-]/).map(Number);
const want = `${a}.${b}.${c + 1}`;
if (draft.origin !== "builtin:qa" || inst.origin !== "builtin:qa" || draft.version !== want || draft.createdAt !== inst.createdAt || draft.label !== "QA edited") {
  console.error("the edit should keep origin and createdAt and take the next patch version " + want + ": installed " + JSON.stringify({ v: inst.version, o: inst.origin, c: inst.createdAt }) + ", draft " + JSON.stringify({ v: draft.version, o: draft.origin, c: draft.createdAt, l: draft.label }));
  process.exit(1);
}' "${TEMP_RUNTIME}/qa-installed.json" "${TEMP_RUNTIME}/qa-draft.json"
# Saving that draft again doesn't bump it twice: the version still comes from the installed skill.
expect "$(post /admin/skills/drafts '{"id":"qa","label":"QA edited twice","description":"Edited again","force":true}')" 200 "editing the qa draft again"
expect "$(get '/admin/skills/qa?source=draft')" 200 "reading the twice-edited draft"
DRAFT_V="$(node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).skill.version)' "${TEMP_RUNTIME}/qa-draft.json")"
body_js "b.skill.version === \"${DRAFT_V}\" && b.skill.origin === \"builtin:qa\" && b.skill.label === \"QA edited twice\"" "a draft edited again keeps its version and origin"
# A draft with no installed skill keeps the draft's own version and origin when edited.
expect "$(post /admin/skills/drafts '{"fromBuiltin":"integration-builder","id":"ib-copy"}')" 200 "drafting a copy of the integration builder"
expect "$(get '/admin/skills/ib-copy?source=draft')" 200 "reading the copy"
IB_V="$(node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).skill.version)' "${BODY}")"
[[ "${IB_V}" != "0.1.0" ]] || fail "control: the built-in copy should not start at 0.1.0"
expect "$(post /admin/skills/drafts '{"id":"ib-copy","label":"IB copy","description":"Edited copy","force":true}')" 200 "editing the draft-only copy"
expect "$(get '/admin/skills/ib-copy?source=draft')" 200 "reading the edited copy"
body_js "b.skill.version === \"${IB_V}\" && b.skill.origin === \"builtin:integration-builder\" && b.skill.label === \"IB copy\"" "an edited draft with no installed skill keeps its version and origin"
# A new id from scratch is a new skill.
expect "$(post /admin/skills/drafts '{"id":"brand-new","label":"Brand new","description":"New"}')" 200 "drafting a new id"
expect "$(get '/admin/skills/brand-new?source=draft')" 200 "reading the new draft"
body_js 'b.skill.version === "0.1.0" && b.skill.origin === "custom"' "a new id starts at 0.1.0, custom"
echo "edit lineage ok"

echo "PASS: a disabled skill stays installed, is out of every path to the agent and says so, and comes back only through an enable with advanced settings"
