#!/usr/bin/env bash
# Skill uninstall smoke (#117): DELETE /admin/skills/<id> on a running gateway.
#   - an installed skill is in the owner's prompt (the prompt the mock provider
#     receives); after the uninstall it is not, and the list no longer shows it
#     as installed; a second uninstall is a 404
#   - a draft of the same id is left as it is, and installing it brings the
#     skill back into the prompt; a built-in likewise, from a new draft
#   - refused: ids that are not a skill id, a skill folder that is a link, a
#     caller without the admin credential or the admin role (each as install
#     refuses it); without the advanced-settings permission install is refused
#     and uninstall is not
#   - nothing but the one skill's folder changes; the audit names the skill
#     and no host path
#   - a persona that lists the uninstalled skill still answers
# Binds gateway port base+59; serialize per smoke protocol. Synthetic strings only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-uninstall-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 59))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  chmod -R u+rwx "${TEMP_RUNTIME}" >/dev/null 2>&1 || true
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export UNINSTALL_TOKEN="skill-uninstall-smoke-service-token"
export UNINSTALL_ADMIN_TOKEN="skill-uninstall-smoke-admin-token"
export CAPTURE="${TEMP_RUNTIME}/capture.jsonl" MINDSTONE_AGENT_MOCK_CAPTURE=1
cd "${PROJECT_ROOT}"
echo "== Skill uninstall smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
# This smoke installs and uninstalls the built-in qa itself: the gateway's default install of the built-ins (#342 item 4,
# #462) is marked done, so it starts with no installed skill.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinMindStoneSkills, loadMindStoneConfig, resolveConfigPath, runtimePathsFromEnv, skillsDirFromConfig } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = skillsDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinMindStoneSkills().map((x) => x.artifact.id) }) + "\n");'
# The built-in personas count as seeded too (persona/defaults.ts): seeding one installs its skills, which this smoke doesn't expect.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinPersonaIds, loadMindStoneConfig, personasDirFromConfig, resolveConfigPath, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const dir = personasDirFromConfig(loadMindStoneConfig(resolveConfigPath(process.env, p)).config, p); fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: builtinPersonaIds() }) + "\n");'
DATA="${TEMP_RUNTIME}/mindstone"
SKILLS="${DATA}/skills"
AUDIT="${DATA}/admin/audit.jsonl"
PERMS="${DATA}/admin/permissions.json"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
# TMPDIR may end in "/", so a host path is matched by the runtime folder's name.
RUNTIME_BASE="$(basename "${TEMP_RUNTIME}")"

python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UNINSTALL_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "UNINSTALL_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "uninstall", "captureFile": os.environ["CAPTURE"]}}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 30); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done

fail() { echo "$*" >&2; exit 1; }
SERVICE=(-H "Authorization: Bearer ${UNINSTALL_TOKEN}")
ADMIN=("${SERVICE[@]}" -H "x-mindstone-admin-token: ${UNINSTALL_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
# --path-as-is: the path reaches the gateway as written, dots included.
get() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
post() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
patch() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
del() { curl -s --path-as-is -o "${BODY}" -w '%{http_code}' -X DELETE "${ADMIN[@]}" "${BASE}$1"; }
expect() { local got="$1" want="$2" label="$3"; [[ "${got}" == "${want}" ]] || fail "${label}: expected ${want}, got ${got}: $(cat "${BODY}")"; }
# The whole body, compared as compact JSON: no field more, none less.
body_is() { [[ "$(node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))))' "${BODY}")" == "$1" ]] || fail "$2: expected the body $1, got $(cat "${BODY}")"; }
body_code() { grep -Eq "\"code\": ?\"$1\"" "${BODY}" || fail "$2: expected the code $1, got $(cat "${BODY}")"; }
no_host_path() { if grep -q -- "${RUNTIME_BASE}" "$1"; then fail "$2 showed a host path: $(grep -- "${RUNTIME_BASE}" "$1" | head -3)"; fi; }
grant() { expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "granting advanced settings"; }
# One owner turn; the prompt the mock provider received lands in ${TEMP_RUNTIME}/<label>.prompt
turn=0
chat() {
  turn=$((turn + 1))
  : > "${CAPTURE}"
  local code
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${SERVICE[@]}" -H 'content-type: application/json' \
    -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H "x-mindstone-conversation-id: ${CONV:-uninstall-${turn}}" \
    -d '{"model":"mindstone/default","messages":[{"role":"user","content":"What can you do for me today?"}]}' "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || fail "the owner turn for $1 failed (${code}): $(cat "${BODY}")"
  node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean); if (!l.length) { console.error("the mock provider captured no prompt"); process.exit(1); } process.stdout.write(JSON.parse(l.pop()).messages.map((m)=>m.text??"").join("\n"))' "${CAPTURE}" > "${TEMP_RUNTIME}/$1.prompt"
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
# listed <id> <source>: 0 if GET /admin/skills lists that id with that source.
listed() {
  expect "$(get /admin/skills)" 200 "listing skills"
  node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(b.skills.some((s)=>s.id===process.argv[2]&&s.source===process.argv[3])?0:1)' "${BODY}" "$1" "$2"
}
# Every entry of the data dir's skills, personas and config, with its type,
# link target and content hash, except the folders named: what an uninstall of
# those skills may not change.
snapshot() {
  DATA="${DATA}" node -e '
const fs = require("fs"), path = require("path"), crypto = require("crypto");
const skip = new Set(process.argv.slice(1).map((id) => path.join(process.env.DATA, "skills", id)));
const out = [];
const walk = (p) => {
  if (skip.has(p)) return;
  const st = fs.lstatSync(p);
  const rel = path.relative(process.env.DATA, p);
  if (st.isSymbolicLink()) out.push(`link ${rel} -> ${fs.readlinkSync(p)}`);
  else if (st.isDirectory()) { out.push(`dir ${rel}`); for (const name of fs.readdirSync(p).sort()) walk(path.join(p, name)); }
  else out.push(`file ${rel} ${crypto.createHash("sha256").update(fs.readFileSync(p)).digest("hex")}`);
};
for (const top of ["skills", "personas", "config.json"]) if (fs.existsSync(path.join(process.env.DATA, top))) walk(path.join(process.env.DATA, top));
process.stdout.write(crypto.createHash("sha256").update(out.join("\n")).digest("hex") + " " + out.length);' "$@"
}
unchanged() { # unchanged <label> <snapshot before> <skill folder left out>...
  local label="$1" before="$2"; shift 2
  local after; after="$(snapshot "$@")"
  [[ "${after}" == "${before}" ]] || fail "${label}: something outside the skill's folder changed (${before} -> ${after})"
}

# --- 0. Set up: two custom skills and the built-in QA skill installed, a
#        draft that was never installed, and a newer draft of an installed id.
grant
expect "$(post /admin/skills/drafts '{"id":"weekly-report","label":"Weekly report","description":"Summarize the week","instructions":"# Weekly report\nUNINSTALL-SENTINEL-117"}')" 200 "drafting weekly-report"
expect "$(post /admin/skills/weekly-report/install '{}')" 200 "installing weekly-report"
expect "$(post /admin/skills/drafts '{"id":"keep-me","label":"Keep me","description":"Stays installed","instructions":"# Keep me\nKEEP-SENTINEL-117"}')" 200 "drafting keep-me"
expect "$(post /admin/skills/keep-me/install '{}')" 200 "installing keep-me"
expect "$(post /admin/skills/drafts '{"fromBuiltin":"qa"}')" 200 "drafting the built-in qa"
expect "$(post /admin/skills/qa/install '{}')" 200 "installing qa"
expect "$(post /admin/skills/drafts '{"id":"draft-only","label":"Draft only","description":"Never installed","instructions":"DRAFT-ONLY-SENTINEL-117"}')" 200 "drafting draft-only"
expect "$(post /admin/skills/drafts '{"id":"weekly-report","label":"Weekly report v2","description":"Summarize the week","instructions":"# Weekly report v2\nSECOND-DRAFT-SENTINEL-117","force":true}')" 200 "a newer draft of the installed weekly-report"
QA_LINE="Independence is the active ingredient"

# Positive control: all three installed skills are in the prompt the provider receives.
chat installed
in_prompt installed present '<skill id="weekly-report">' "UNINSTALL-SENTINEL-117" "KEEP-SENTINEL-117" "${QA_LINE}"
in_prompt installed absent "SECOND-DRAFT-SENTINEL-117" "DRAFT-ONLY-SENTINEL-117"
listed weekly-report installed || fail "control: weekly-report should be listed as installed: $(cat "${BODY}")"
echo "set up ok"

# --- 1. Refused callers: the same answers install gives them, and nothing removed.
ALL="$(snapshot)"
for route in "DELETE /admin/skills/weekly-report" "POST /admin/skills/weekly-report/install"; do
  method="${route%% *}"; path="${route#* }"
  data=(); [[ "${method}" == POST ]] && data=(-d '{"force":true}')
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X "${method}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json' ${data[@]+"${data[@]}"} "${BASE}${path}")"
  expect "${code}" 401 "${route} with no credential at all"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X "${method}" "${SERVICE[@]}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json' ${data[@]+"${data[@]}"} "${BASE}${path}")"
  expect "${code}" 401 "${route} without the admin credential"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X "${method}" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${UNINSTALL_ADMIN_TOKEN}" -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user' -H 'content-type: application/json' ${data[@]+"${data[@]}"} "${BASE}${path}")"
  expect "${code}" 403 "${route} as a regular user"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X "${method}" "${SERVICE[@]}" -H "x-mindstone-admin-token: ${UNINSTALL_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'content-type: application/json' ${data[@]+"${data[@]}"} "${BASE}${path}")"
  expect "${code}" 400 "${route} without a user id"
done
# Without the advanced-settings permission: installing is refused, uninstalling is not
# (it only takes a skill out of the prompt). A folder made for this case is uninstalled;
# the skills the later cases use are left as they are.
printf '{"advancedSettings":false}\n' > "${PERMS}"
expect "$(post /admin/skills/weekly-report/install '{"force":true}')" 403 "installing without the advanced permission"
mkdir -p "${SKILLS}/free-to-remove"
printf 'x\n' > "${SKILLS}/free-to-remove/SKILL.md"
expect "$(del /admin/skills/free-to-remove)" 200 "uninstalling without the advanced permission"
body_is '{"ok":true,"id":"free-to-remove"}' "uninstalling without the advanced permission"
[[ ! -e "${SKILLS}/free-to-remove" ]] || fail "the skill uninstalled without the permission is still there"
grep -q '"userId":"smoke-admin","action":"skill_uninstalled","skill":"free-to-remove"' "${AUDIT}" || fail "the uninstall without the permission was not audited"
expect "$(post /admin/skills/weekly-report/install '{"force":true}')" 403 "installing is still refused after an uninstall without the permission"
unchanged "refused callers" "${ALL}"
grant
echo "refused callers ok"

# --- 2. Refused ids: none is a skill id, and none removes anything.
ALL="$(snapshot)"
mkdir -p "${SKILLS}/Mixed-Case" && printf 'MIXED-CASE-KEEP\n' > "${SKILLS}/Mixed-Case/SKILL.md"
ALL_WITH_MIXED="$(snapshot)"
for bad in ".." "%2e%2e" "%2E%2E" "..%2fskills%2fweekly-report" "Weekly-Report" "WEEKLY-REPORT" "weekly-report/" "weekly-report/x" "weekly-report%2f" "drafts" "drafts/" "." "-weekly-report" "weekly_report" "weekly-report%00" "weekly%20report" ""; do
  expect "$(del "/admin/skills/${bad}")" 404 "DELETE /admin/skills/${bad}"
  no_host_path "${BODY}" "DELETE /admin/skills/${bad}"
done
# On a file system that ignores case, the folder Mixed-Case is not the skill mixed-case.
expect "$(del /admin/skills/mixed-case)" 404 "uninstalling a folder under another spelling"
body_code not_found "uninstalling a folder under another spelling"
unchanged "refused ids" "${ALL_WITH_MIXED}"
[[ -f "${SKILLS}/drafts/draft-only/SKILL.md" && -f "${SKILLS}/drafts/weekly-report/SKILL.md" && -f "${SKILLS}/weekly-report/SKILL.md" ]] || fail "a refused id removed something"
rm -rf "${SKILLS}/Mixed-Case"
unchanged "after removing the mixed-case folder" "${ALL}"
echo "refused ids ok"

# --- 3. A skill folder that is a link: refused, and neither the link nor what it points at is removed.
OUTSIDE="${TEMP_RUNTIME}/outside-skill"
mkdir -p "${OUTSIDE}"
printf '{"id":"linked-out","label":"Linked out","description":"Lives outside the skills directory"}\n' > "${OUTSIDE}/skill.json"
printf '# Linked out\nOUTSIDE-SENTINEL-117\n' > "${OUTSIDE}/SKILL.md"
ln -s "${OUTSIDE}" "${SKILLS}/linked-out"
ln -s "${SKILLS}/keep-me" "${SKILLS}/linked-in"
ln -s "drafts" "${SKILLS}/linked-drafts"
OUTSIDE_SUM="$(cat "${OUTSIDE}/skill.json" "${OUTSIDE}/SKILL.md" | shasum -a 256)"
LINKED="$(snapshot)"
for link in linked-out linked-in linked-drafts; do
  expect "$(del "/admin/skills/${link}")" 409 "uninstalling ${link}, a link"
  body_code unsafe_path "uninstalling ${link}, a link"
  no_host_path "${BODY}" "uninstalling ${link}, a link"
  [[ -L "${SKILLS}/${link}" ]] || fail "the refused uninstall removed the link ${link}"
done
[[ "$(cat "${OUTSIDE}/skill.json" "${OUTSIDE}/SKILL.md" | shasum -a 256)" == "${OUTSIDE_SUM}" ]] || fail "the refused uninstall changed the folder outside the skills directory"
unchanged "linked skill folders" "${LINKED}"
grep -q '"userId":"smoke-admin","action":"refused","status":409,"reason":"unsafe_path","skill":"linked-out"' "${AUDIT}" || fail "the link refusal was not audited"
rm "${SKILLS}/linked-out" "${SKILLS}/linked-in" "${SKILLS}/linked-drafts"
# A link inside a skill's folder is removed as a link: what it points at stays.
mkdir -p "${SKILLS}/has-links" "${TEMP_RUNTIME}/outside-kept/sub"
printf 'KEPT\n' > "${TEMP_RUNTIME}/outside-kept/file"; printf 'KEPT\n' > "${TEMP_RUNTIME}/outside-kept/sub/file"
ln -s "${TEMP_RUNTIME}/outside-kept" "${SKILLS}/has-links/dir-link"
ln -s "${TEMP_RUNTIME}/outside-kept/file" "${SKILLS}/has-links/file-link"
ln -s "${SKILLS}/keep-me" "${SKILLS}/has-links/skill-link"
ln -s ../drafts "${SKILLS}/has-links/drafts-link"
INNER="$(snapshot has-links)"
expect "$(del /admin/skills/has-links)" 200 "uninstalling a skill whose folder holds links"
[[ ! -e "${SKILLS}/has-links" && "$(cat "${TEMP_RUNTIME}/outside-kept/file" "${TEMP_RUNTIME}/outside-kept/sub/file")" == $'KEPT\nKEPT' ]] || fail "the uninstall followed a link inside the skill's folder"
unchanged "links inside the skill's folder" "${INNER}" has-links
echo "linked folders ok"

# --- 4. Uninstall: gone from the folder, the list and the prompt; nothing else changes.
CONV=same-conversation chat same-before
in_prompt same-before present "UNINSTALL-SENTINEL-117"
OTHERS="$(snapshot weekly-report)"
expect "$(del /admin/skills/weekly-report)" 200 "uninstalling weekly-report"
body_is '{"ok":true,"id":"weekly-report"}' "uninstalling weekly-report"
[[ ! -e "${SKILLS}/weekly-report" ]] || fail "the uninstalled skill's folder is still there"
unchanged "the uninstall" "${OTHERS}" weekly-report
grep -q '"userId":"smoke-admin","action":"skill_uninstalled","skill":"weekly-report"' "${AUDIT}" || fail "the uninstall was not audited: $(tail -3 "${AUDIT}")"
[[ "$(grep -c '"action":"skill_uninstalled","skill":"weekly-report"' "${AUDIT}")" == 1 ]] || fail "exactly one uninstall of weekly-report should be audited so far"
no_host_path "${AUDIT}" "the admin audit"
if listed weekly-report installed; then fail "the uninstalled skill is still listed as installed: $(cat "${BODY}")"; fi
listed weekly-report draft || fail "the draft of the same id should still be listed: $(cat "${BODY}")"
listed keep-me installed || fail "the other skill should still be listed as installed: $(cat "${BODY}")"
expect "$(get '/admin/skills/weekly-report?source=installed')" 404 "reading the uninstalled skill as installed"
grep -q 'SECOND-DRAFT-SENTINEL-117' "${SKILLS}/drafts/weekly-report/SKILL.md" || fail "the draft of the same id was changed"
chat uninstalled
# The next turn of a conversation that had the skill: gone there too.
CONV=same-conversation chat same-after
in_prompt same-after absent '<skill id="weekly-report">' "UNINSTALL-SENTINEL-117"
in_prompt same-after present "KEEP-SENTINEL-117"
in_prompt uninstalled absent '<skill id="weekly-report">' "UNINSTALL-SENTINEL-117" "SECOND-DRAFT-SENTINEL-117"
in_prompt uninstalled present "KEEP-SENTINEL-117" "${QA_LINE}"
# Again: a clear 404, audited as a refusal, and still nothing else changed.
expect "$(del /admin/skills/weekly-report)" 404 "uninstalling weekly-report twice"
body_is '{"ok":false,"error":"no installed skill named \"weekly-report\"","code":"not_found"}' "uninstalling weekly-report twice"
grep -q '"userId":"smoke-admin","action":"refused","status":404,"reason":"not_found","skill":"weekly-report"' "${AUDIT}" || fail "the second uninstall was not audited as refused"
expect "$(del /admin/skills/never-installed)" 404 "uninstalling a skill that was never installed"
expect "$(del /admin/skills/draft-only)" 404 "uninstalling a skill that is only a draft"
[[ -f "${SKILLS}/drafts/draft-only/SKILL.md" ]] || fail "uninstalling a draft's id removed the draft"
unchanged "the refused uninstalls" "${OTHERS}" weekly-report
echo "uninstall ok"

# --- 5. Install again, from the draft that was left: back in the list and the prompt.
expect "$(post /admin/skills/weekly-report/install '{}')" 200 "installing weekly-report again"
listed weekly-report installed || fail "the reinstalled skill should be listed as installed: $(cat "${BODY}")"
chat reinstalled
in_prompt reinstalled present '<skill id="weekly-report">' "SECOND-DRAFT-SENTINEL-117" "KEEP-SENTINEL-117"
in_prompt reinstalled absent "UNINSTALL-SENTINEL-117"
echo "reinstall ok"

# --- 6. A built-in: uninstalled, it is still listed as a built-in, and a new draft from it installs again.
OTHERS="$(snapshot qa)"
expect "$(del /admin/skills/qa)" 200 "uninstalling the installed qa"
body_is '{"ok":true,"id":"qa"}' "uninstalling the installed qa"
unchanged "the built-in's uninstall" "${OTHERS}" qa
if listed qa installed; then fail "qa is still listed as installed: $(cat "${BODY}")"; fi
listed qa builtin || fail "qa should still be listed as a built-in: $(cat "${BODY}")"
chat builtin-uninstalled
in_prompt builtin-uninstalled absent "${QA_LINE}" '<skill id="qa">'
in_prompt builtin-uninstalled present "SECOND-DRAFT-SENTINEL-117" "KEEP-SENTINEL-117"
expect "$(del /admin/skills/qa)" 404 "uninstalling qa twice"
expect "$(post /admin/skills/drafts '{"fromBuiltin":"qa"}')" 200 "drafting qa from the built-in again"
expect "$(post /admin/skills/qa/install '{}')" 200 "installing qa again"
chat builtin-reinstalled
in_prompt builtin-reinstalled present "${QA_LINE}" '<skill id="qa">'
echo "built-in ok"

# --- 7. A skill installed by approving a chat proposal uninstalls like any other.
PROPOSAL_ID="$(PROJECT_ROOT="${PROJECT_ROOT}" node --input-type=module -e '
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const block = "```mindstone-skill-proposal\n" + JSON.stringify({ id: "chat-skill", label: "Chat skill", description: "From chat", instructions: "CHAT-SENTINEL-117" }) + "\n```";
const r = core.applyActionProposalDiscipline({ replyText: "Here.\n" + block, origin: "chat", allowSkill: true });
if (r.proposals.length !== 1) { console.error("no proposal recorded: " + JSON.stringify(r)); process.exit(1); }
console.log(r.proposals[0].id);')"
expect "$(post "/admin/approvals/${PROPOSAL_ID}/approve" '{}')" 200 "approving a proposed skill"
chat proposed
in_prompt proposed present "CHAT-SENTINEL-117"
expect "$(del /admin/skills/chat-skill)" 200 "uninstalling a skill that came from a proposal"
chat proposed-uninstalled
in_prompt proposed-uninstalled absent "CHAT-SENTINEL-117"
echo "proposed skill ok"

# --- 8. A folder the list shows as installed but broken can be removed too.
mkdir -p "${SKILLS}/broken-skill" && printf '{ not json' > "${SKILLS}/broken-skill/skill.json"
listed broken-skill installed || fail "control: the broken folder should be listed as installed"
expect "$(del /admin/skills/broken-skill)" 200 "uninstalling a broken skill"
[[ ! -e "${SKILLS}/broken-skill" ]] || fail "the broken skill's folder is still there"

# --- 9. Files that can't be removed: a 500 that names no host path, in the answer or the audit.
mkdir -p "${SKILLS}/stuck-skill/inner" && printf 'x\n' > "${SKILLS}/stuck-skill/inner/file"
chmod 555 "${SKILLS}/stuck-skill/inner"
expect "$(del /admin/skills/stuck-skill)" 500 "uninstalling a skill whose files can't be removed"
body_is '{"ok":false,"error":"some files of skill \"stuck-skill\" could not be removed, and it may no longer load; check the skills directory on the gateway host","code":"uninstall_failed"}' "uninstalling a skill whose files can't be removed"
grep -q '"userId":"smoke-admin","action":"refused","status":500,"reason":"uninstall_failed","skill":"stuck-skill"' "${AUDIT}" || fail "the failed uninstall was not audited: $(tail -2 "${AUDIT}")"
no_host_path "${AUDIT}" "the admin audit after a failed uninstall"
chmod 755 "${SKILLS}/stuck-skill/inner"
expect "$(del /admin/skills/stuck-skill)" 200 "uninstalling it once its files can be removed"
echo "broken and stuck ok"

# --- 10. A persona that lists the uninstalled skill: the turn still answers,
#         with the persona's other skill; the list still loads; saving the
#         persona's list again names the missing skill.
expect "$(post /admin/personas '{"id":"reporter","name":"Reporter","personaMarkdown":"# Reporter\n\nREPORTER-PERSONA-117","skills":["weekly-report","keep-me"]}')" 201 "creating a persona that lists both skills"
expect "$(patch /admin/config/personas '{"active":"reporter"}')" 200 "making the persona active"
chat persona-before
in_prompt persona-before present "REPORTER-PERSONA-117" "SECOND-DRAFT-SENTINEL-117" "KEEP-SENTINEL-117"
in_prompt persona-before absent "${QA_LINE}"
PERSONA_FILES="$(find "${DATA}/personas/reporter" -type f | sort | xargs shasum -a 256 | shasum -a 256)"
expect "$(del /admin/skills/weekly-report)" 200 "uninstalling a skill the active persona lists"
[[ "$(find "${DATA}/personas/reporter" -type f | sort | xargs shasum -a 256 | shasum -a 256)" == "${PERSONA_FILES}" ]] || fail "the uninstall changed the persona's files"
chat persona-after
in_prompt persona-after present "REPORTER-PERSONA-117" "KEEP-SENTINEL-117"
in_prompt persona-after absent "SECOND-DRAFT-SENTINEL-117" '<skill id="weekly-report">' "${QA_LINE}"
expect "$(get /admin/skills)" 200 "listing skills while the persona lists a missing one"
expect "$(get /admin/personas/reporter)" 200 "reading the persona that lists a missing skill"
grep -q '"weekly-report"' "${BODY}" || fail "the persona should still list the uninstalled skill: $(cat "${BODY}")"
STATUS_JSON="$(./scripts/mindstone skill status --json)"
STATUS_JSON="${STATUS_JSON}" node -e 'const s=JSON.parse(process.env.STATUS_JSON); const r=Object.fromEntries((s.personaRefs?.skills ?? []).map((x)=>[x.id,x.status])); if (r["weekly-report"] !== "missing" || r["keep-me"] !== "installed") { console.error("skill status should say the listed skill is missing: " + JSON.stringify(s.personaRefs)); process.exit(1); }'
expect "$(patch /admin/personas/reporter '{"skills":["weekly-report","keep-me"]}')" 422 "saving a persona list that names the uninstalled skill"
body_code unknown_component "saving a persona list that names the uninstalled skill"
grep -q 'no installed skill named \\"weekly-report\\"' "${BODY}" || fail "the refusal should name the missing skill: $(cat "${BODY}")"
# The uninstall also removes the last skill a persona lists: the turn still answers.
expect "$(del /admin/skills/keep-me)" 200 "uninstalling the persona's last installed skill"
chat persona-none
in_prompt persona-none present "REPORTER-PERSONA-117" "The active persona has no installed skills."
in_prompt persona-none absent "KEEP-SENTINEL-117"
no_host_path "${AUDIT}" "the admin audit at the end"
echo "persona ok"

echo "PASS: skill uninstall removes one installed skill from the folder, the list and the owner's prompt, and nothing else"
