#!/usr/bin/env bash
# Skills with files (#403, slice 1). No Docker: the sandbox's side (the read-only mount) is in
# scripts/smoke-sandbox.sh. Prints "PASS <check>" or "FAIL <check>" for every check and runs them all, so
# scripts/smoke-skill-files-mutation.sh can tell which check killed a mutant; exits 1 if any failed.
#   F1, F2, F3, F5 (scripts/smoke-skill-files-core.mjs): the CLI's --from-dir (MindStone and Claude-style
#     folders), install and uninstall; every refusal (links, hard links, FIFOs, path strings, reserved
#     names, clashes, limits, a draft changed after build, swaps during the read, the writer, a malformed
#     manifest, packs); the mirror the sandbox mounts (exactly the files, withdrawn when tampered,
#     disabled or uninstalled, foreign entries and links removed without following them, folders it
#     must not manage); skill_load's pointer, the cut line, and text-only skills unchanged; F6, every path
#     that reads, keeps or serves skill files calls packages/mindstone-core/src/skills/code.ts (the one module
#     that checks them) and no other code handles them itself.
#   F4 (here): the admin API on a running gateway (mock route) with MINDSTONE_SKILL_FILES_DIR set: a draft
#     with base64 files, install fills the mirror before the answer, the list and the manifest, carry
#     forward and files: [], the 12 MiB cap (413, declared and chunked), 256 KB without files, bad base64
#     and sha256, a tampered draft (422), disable and enable, uninstall, a chat proposal over a skill with
#     files (409 skill_has_files), and no host path anywhere.
# Binds gateway port base+100; serialize per smoke protocol. Synthetic strings only.
# SMOKE_SKIP_BUILD=1 skips the build (the mutation script builds each mutant itself).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-files-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 100))"
# Set to 1 just before the verdict: a run that stops anywhere else (a crash under set -e) exits non-zero,
# whatever the shell's EXIT trap would otherwise pass on (bash 3.2 can exit 0 there).
reached_end=0
cleanup() {
  local rc=$?
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  chmod -R u+rwx "${TEMP_RUNTIME}" >/dev/null 2>&1 || true
  rm -rf "${TEMP_RUNTIME}"
  [[ "${reached_end}" == 1 ]] || exit 1
  exit "${rc}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export FILES_TOKEN="skill-files-smoke-service-token"
export FILES_ADMIN_TOKEN="skill-files-smoke-admin-token"
cd "${PROJECT_ROOT}"
echo "== Skill files smoke test =="
if [[ -z "${SMOKE_SKIP_BUILD:-}" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
SKILLS="${DATA}/skills"
AUDIT="${DATA}/admin/audit.jsonl"
MIRROR="${TEMP_RUNTIME}/skill-files"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
# TMPDIR may end in "/", so a host path is matched by the runtime folder's name.
RUNTIME_BASE="$(basename "${TEMP_RUNTIME}")"
FAILED=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1${2:+: $2}"; FAILED=$((FAILED + 1)); }

# --- F1, F2, F3, F5: no gateway -----------------------------------------------------------------
if ! RUNTIME="${TEMP_RUNTIME}" SKILLS="${SKILLS}" PROJECT_ROOT="${PROJECT_ROOT}" node "${SCRIPT_DIR}/smoke-skill-files-core.mjs"; then
  FAILED=$((FAILED + 1))
fi
# The core checks used the runtime's skills directory: start the gateway with none installed.
rm -rf "${SKILLS}"

# --- F4: the admin API ----------------------------------------------------------------------------
# No default skill or built-in persona: this smoke installs its own.
node --input-type=module -e 'import fs from "node:fs"; import path from "node:path"; import { builtinMindStoneSkills, builtinPersonaIds, loadMindStoneConfig, personasDirFromConfig, resolveConfigPath, runtimePathsFromEnv, skillsDirFromConfig } from "./packages/mindstone-core/dist/index.js"; const p = runtimePathsFromEnv(); const c = loadMindStoneConfig(resolveConfigPath(process.env, p)).config; const s = skillsDirFromConfig(c, p); fs.mkdirSync(s, { recursive: true }); fs.writeFileSync(path.join(s, "defaults-seeded.json"), JSON.stringify({ seeded: builtinMindStoneSkills().map((x) => x.artifact.id) }) + "\n"); const d = personasDirFromConfig(c, p); fs.mkdirSync(d, { recursive: true }); fs.writeFileSync(path.join(d, "defaults-seeded.json"), JSON.stringify({ seeded: builtinPersonaIds() }) + "\n");'
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "FILES_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "FILES_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "files"}}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
MINDSTONE_SKILL_FILES_DIR="${MIRROR}" ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
if ! curl -sf "${BASE}/health" >/dev/null 2>&1; then
  fail "F4 the gateway starts" "$(tail -20 "${TEMP_RUNTIME}/gateway.log")"
  echo "Skill files smoke test failed: ${FAILED} check(s)."
  exit 1
fi
SERVICE=(-H "Authorization: Bearer ${FILES_TOKEN}")
ADMIN=("${SERVICE[@]}" -H "x-mindstone-admin-token: ${FILES_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
RESPONSES="${TEMP_RUNTIME}/responses.log"
: >"${RESPONSES}"
keep() { { cat "${BODY}"; echo; } >>"${RESPONSES}"; }
get() { local code; code="$(curl -s -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1")"; keep; echo "${code}"; }
post() { local code; code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1")"; keep; echo "${code}"; }
post_file() { local code; code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" --data-binary "@$2" "${BASE}$1")"; keep; echo "${code}"; }
del() { local code; code="$(curl -s -o "${BODY}" -w '%{http_code}' -X DELETE "${ADMIN[@]}" "${BASE}$1")"; keep; echo "${code}"; }
body_has() { grep -Eq "$1" "${BODY}"; }
json_field() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const v=process.argv[2].split(".").reduce((o,k)=>o?.[k], b); process.stdout.write(typeof v === "string" ? v : JSON.stringify(v ?? null))' "${BODY}" "$1"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
expect_code() { if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3" "expected $2, got $1: $(head -c 400 "${BODY}")"; fi; }
expect_code "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "F4 granting advanced settings"

DRAFT="{\"id\":\"api-skill\",\"label\":\"API skill\",\"description\":\"From the admin API\",\"instructions\":\"Read references/x.md.\",\"files\":[{\"path\":\"references/x.md\",\"contentBase64\":\"$(b64 'API-X-MARK')\"},{\"path\":\"scripts/run.py\",\"contentBase64\":\"$(b64 'print(3)')\",\"sha256\":\"$(printf 'print(3)' | shasum -a 256 | cut -d' ' -f1)\"}]}"
expect_code "$(post /admin/skills/drafts "${DRAFT}")" 200 "F4 a draft with base64 files is accepted"
code="$(get '/admin/skills/api-skill?source=draft')"
if [[ "${code}" == 200 && "$(json_field skill.files)" == "[{\"path\":\"references/x.md\",\"size\":10,\"sha256\":\"$(printf 'API-X-MARK' | shasum -a 256 | cut -d' ' -f1)\"},{\"path\":\"scripts/run.py\",\"size\":8,\"sha256\":\"$(printf 'print(3)' | shasum -a 256 | cut -d' ' -f1)\"}]" ]]; then pass "F4 GET ?source=draft shows the manifest"; else fail "F4 GET ?source=draft shows the manifest" "$(head -c 400 "${BODY}")"; fi
grep -q '"action":"skill_drafted","skill":"api-skill","origin":"custom","fileCount":2,"fileBytes":18' "${AUDIT}" && pass "F4 the draft's audit line counts the files" || fail "F4 the draft's audit line counts the files" "$(tail -1 "${AUDIT}")"
[[ ! -e "${MIRROR}/api-skill" ]] && pass "F4 a draft is not mirrored" || fail "F4 a draft is not mirrored"
expect_code "$(post /admin/skills/api-skill/install '{}')" 200 "F4 install with the permission"
[[ "$(json_field skill.files)" == "[{\"path\":\"references/x.md\",\"size\":10,\"sha256\":\"$(printf 'API-X-MARK' | shasum -a 256 | cut -d' ' -f1)\"},{\"path\":\"scripts/run.py\",\"size\":8,\"sha256\":\"$(printf 'print(3)' | shasum -a 256 | cut -d' ' -f1)\"}]" ]] && pass "F4 the install answer names the installed files and their sha256" || fail "F4 the install answer names the installed files and their sha256" "$(head -c 300 "${BODY}")"
if [[ "$(cat "${MIRROR}/api-skill/references/x.md" 2>/dev/null)" == "API-X-MARK" && -f "${MIRROR}/api-skill/SKILL.md" && -f "${MIRROR}/.mindstone-skill-files" ]]; then pass "F4 install fills the mirror before the answer"; else fail "F4 install fills the mirror before the answer" "$(ls -la "${MIRROR}" 2>&1 | head -5)"; fi
code="$(get /admin/skills)"
[[ "$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const s=b.skills.find(x=>x.id==="api-skill"&&x.source==="installed"); process.stdout.write(JSON.stringify([s?.fileCount,s?.fileBytes]))' "${BODY}")" == "[2,18]" ]] && pass "F4 the list shows fileCount and fileBytes" || fail "F4 the list shows fileCount and fileBytes" "$(head -c 400 "${BODY}")"

# Carry forward (the Console's Edit sends every field from scratch), and files: [].
expect_code "$(post /admin/skills/drafts '{"id":"api-skill","label":"API skill v2","description":"Edited","force":true}')" 200 "F4 a from-scratch re-draft is accepted"
[[ "$(json_field skill.files)" == *'"references/x.md"'* && "$(cat "${SKILLS}/drafts/api-skill/files/references/x.md" 2>/dev/null)" == "API-X-MARK" ]] && pass "F4 a re-draft without files carries them forward" || fail "F4 a re-draft without files carries them forward" "$(head -c 300 "${BODY}")"
expect_code "$(post /admin/skills/drafts '{"id":"api-skill","label":"API skill v3","description":"None","files":[],"force":true}')" 200 "F4 a re-draft with files: [] is accepted"
[[ "$(json_field skill.files)" == "null" && ! -e "${SKILLS}/drafts/api-skill/files" ]] && pass "F4 files: [] removes them" || fail "F4 files: [] removes them" "$(head -c 300 "${BODY}")"
# A draft changed on disk after it was built: install refuses it, and the installed skill is untouched.
post /admin/skills/drafts "$(sed 's/"id":"api-skill"/"force":true,"id":"api-skill"/' <<<"${DRAFT}")" >/dev/null
printf 'API-X-MARX' >"${SKILLS}/drafts/api-skill/files/references/x.md"
code="$(post /admin/skills/api-skill/install '{"force":true}')"
if [[ "${code}" == 422 ]] && body_has '"code": ?"invalid_files"' && [[ "$(cat "${SKILLS}/api-skill/files/references/x.md")" == "API-X-MARK" && "$(cat "${MIRROR}/api-skill/references/x.md")" == "API-X-MARK" ]]; then pass "F4 install of a tampered draft gets 422 invalid_files"; else fail "F4 install of a tampered draft gets 422 invalid_files" "${code} $(head -c 300 "${BODY}")"; fi

# The body caps: 12 MiB with files (413, declared and chunked); 256 KB without.
BIG="${TEMP_RUNTIME}/big.json"
node -e 'const n = 12 * 1024 * 1024 + 1; const head = "{\"id\":\"too-big\",\"label\":\"x\",\"description\":\"x\",\"files\":[{\"path\":\"a\",\"contentBase64\":\""; const tail = "\"}]}"; require("fs").writeFileSync(process.argv[1], head + "A".repeat(n - head.length - tail.length) + tail)' "${BIG}"
expect_code "$(post_file /admin/skills/drafts "${BIG}")" 413 "F4 12 MiB + 1 upload gets 413"
body_has '"code": ?"request_too_large"' && pass "F4 12 MiB + 1 upload names request_too_large" || fail "F4 12 MiB + 1 upload names request_too_large" "$(head -c 300 "${BODY}")"
code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -H 'Transfer-Encoding: chunked' --data-binary "@${BIG}" "${BASE}/admin/skills/drafts")"; keep
expect_code "${code}" 413 "F4 12 MiB + 1 upload gets 413 (chunked)"
[[ ! -e "${SKILLS}/drafts/too-big" ]] && pass "F4 a refused upload writes no draft" || fail "F4 a refused upload writes no draft"
MID="${TEMP_RUNTIME}/mid.json"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ id: "mid-skill", label: "x", description: "x", goal: "g".repeat(10), pad: "p".repeat(300 * 1024) }))' "${MID}"
code="$(post_file /admin/skills/drafts "${MID}")"
if [[ "${code}" == 400 ]] && body_has 'request body too large'; then pass "F4 a 300 KB body without files still gets 400"; else fail "F4 a 300 KB body without files still gets 400" "${code} $(head -c 200 "${BODY}")"; fi
code="$(post /admin/skills/drafts '{"id":"b64-skill","label":"x","description":"x","files":[{"path":"a.md","contentBase64":"eB=="}]}')"
if [[ "${code}" == 400 ]] && body_has '"code": ?"invalid_files"' && body_has '"path": ?"a.md"'; then pass "F4 non-canonical base64 refused"; else fail "F4 non-canonical base64 refused" "${code} $(head -c 200 "${BODY}")"; fi
code="$(post /admin/skills/drafts "{\"id\":\"sha-skill\",\"label\":\"x\",\"description\":\"x\",\"files\":[{\"path\":\"a.md\",\"contentBase64\":\"$(b64 x)\",\"sha256\":\"$(printf y | shasum -a 256 | cut -d' ' -f1)\"}]}")"
if [[ "${code}" == 400 ]] && body_has '"code": ?"invalid_files"'; then pass "F4 mismatched sha256 refused"; else fail "F4 mismatched sha256 refused" "${code} $(head -c 200 "${BODY}")"; fi
code="$(post /admin/skills/drafts "{\"id\":\"escape-skill\",\"label\":\"x\",\"description\":\"x\",\"files\":[{\"path\":\"../../escape/x\",\"contentBase64\":\"$(b64 x)\"}]}")"
if [[ "${code}" == 400 ]] && body_has '"code": ?"invalid_files"' && [[ ! -e "${SKILLS}/drafts/escape-skill" ]]; then pass "F4 an escaping path refused"; else fail "F4 an escaping path refused" "${code} $(head -c 200 "${BODY}")"; fi
# The admin API's instructions limit is unchanged by #403: 16,000 characters.
LONG="${TEMP_RUNTIME}/long.json"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ id: "long-skill", label: "Long", description: "Long", instructions: "i".repeat(16001) }))' "${LONG}"
expect_code "$(post_file /admin/skills/drafts "${LONG}")" 400 "F4 the admin API keeps 16,000 characters of instructions"

# Disable withdraws the files from the sandbox's copy; enable brings them back.
expect_code "$(post /admin/skills/api-skill/disable '{}')" 200 "F4 disable"
[[ ! -e "${MIRROR}/api-skill" ]] && pass "F4 disable withdraws the files from the mirror" || fail "F4 disable withdraws the files from the mirror"
expect_code "$(post /admin/skills/api-skill/enable '{}')" 200 "F4 enable"
[[ -f "${MIRROR}/api-skill/references/x.md" ]] && pass "F4 enable brings them back" || fail "F4 enable brings them back"

# A chat proposal over a skill with files: 409 skill_has_files, with or without force; nothing changes.
PROPOSAL_ID="$(PROJECT_ROOT="${PROJECT_ROOT}" node --input-type=module -e '
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const block = "```mindstone-skill-proposal\n" + JSON.stringify({ id: "api-skill", label: "Agent text", description: "Agent", instructions: "AGENT-TEXT" }) + "\n```";
const r = core.applyActionProposalDiscipline({ replyText: "Here.\n" + block, origin: "chat", allowSkill: true });
if (r.proposals.length !== 1) { console.error("control: no proposal: " + JSON.stringify(r)); process.exit(1); }
console.log(r.proposals[0].id);')" || PROPOSAL_ID=""
if [[ -z "${PROPOSAL_ID}" ]]; then
  fail "F4 proposal over a skill with files gets 409" "control: the proposal was not made"
else
  code="$(post "/admin/approvals/${PROPOSAL_ID}/approve" '{"force":true}')"
  if [[ "${code}" == 409 ]] && body_has '"code": ?"skill_has_files"' && ! grep -q AGENT-TEXT "${SKILLS}/api-skill/SKILL.md" && [[ -f "${SKILLS}/api-skill/files/references/x.md" ]]; then pass "F4 proposal over a skill with files gets 409"; else fail "F4 proposal over a skill with files gets 409" "${code} $(head -c 300 "${BODY}")"; fi
  get "/admin/approvals/${PROPOSAL_ID}" >/dev/null
  [[ "$(json_field action.status)" == "pending" ]] && pass "F4 the refused proposal stays pending" || fail "F4 the refused proposal stays pending" "$(head -c 200 "${BODY}")"
fi

# A malformed manifest: listed with its error, and never mirrored.
mkdir -p "${SKILLS}/broken-files/files"
printf '{"id":"broken-files","label":"b","description":"b","files":[{"path":"../x","size":1,"sha256":"%s"}]}\n' "$(printf x | shasum -a 256 | cut -d' ' -f1)" >"${SKILLS}/broken-files/skill.json"
printf '# b\n' >"${SKILLS}/broken-files/SKILL.md"; printf 'x' >"${SKILLS}/broken-files/files/x"
post /admin/skills/api-skill/disable '{}' >/dev/null; post /admin/skills/api-skill/enable '{}' >/dev/null
code="$(get /admin/skills)"
[[ "$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const s=b.skills.find(x=>x.id==="broken-files"); process.stdout.write(s && s.error ? "error" : "none")' "${BODY}")" == "error" && ! -e "${MIRROR}/broken-files" ]] && pass "F4 a malformed manifest is listed with an error and not mirrored" || fail "F4 a malformed manifest is listed with an error and not mirrored" "$(head -c 300 "${BODY}")"
rm -rf "${SKILLS}/broken-files"

# Uninstall removes the folder and the sandbox's copy.
expect_code "$(del /admin/skills/api-skill)" 200 "F4 DELETE"
[[ ! -e "${SKILLS}/api-skill" && ! -e "${MIRROR}/api-skill" ]] && pass "F4 DELETE removes the skill and its mirror" || fail "F4 DELETE removes the skill and its mirror" "$(ls "${MIRROR}" 2>&1)"

# No answer, audit line or log names the runtime folder.
if grep -q -- "${RUNTIME_BASE}" "${RESPONSES}" "${AUDIT}"; then fail "F4 no host path in answers or the audit" "$(grep -h -- "${RUNTIME_BASE}" "${RESPONSES}" "${AUDIT}" | head -2 | cut -c1-300)"; else pass "F4 no host path in answers or the audit"; fi

kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""
# A mirror folder the gateway must not manage: it says so and deletes nothing.
mkdir -p "${TEMP_RUNTIME}/not-mine"; printf 'KEEP' >"${TEMP_RUNTIME}/not-mine/keep.txt"
MINDSTONE_SKILL_FILES_DIR="${TEMP_RUNTIME}/not-mine" ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway2.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
if grep -q "skill files: not publishing to the sandbox: the skill-files folder isn't empty and has no .mindstone-skill-files marker" "${TEMP_RUNTIME}/gateway2.log" && [[ "$(ls "${TEMP_RUNTIME}/not-mine")" == "keep.txt" ]]; then pass "F4 the gateway refuses an unmarked folder and deletes nothing"; else fail "F4 the gateway refuses an unmarked folder and deletes nothing" "$(grep -i 'skill files' "${TEMP_RUNTIME}/gateway2.log" | head -3)"; fi

# Which turns are told where skills' files are, and what the sandbox's tools say (gateway code, no gateway run).
node --input-type=module - <<'NODE' || FAILED=$((FAILED + 1))
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { createSandboxToolDefinitions, gatewaySandboxOptions, skillFilesAccessForTurn } from "./packages/mindstone-gateway/dist/index.js";
let failed = 0;
const check = (name, ok, detail = "") => { console.log(`${ok ? "PASS" : "FAIL"} ${name}${ok || !detail ? "" : `: ${detail}`}`); if (!ok) failed += 1; };
const env = { MINDSTONE_SKILL_FILES_DIR: "/home/node/.mindstone-skill-files" };
const on = { sandbox: { enabled: true } };
const owner = skillFilesAccessForTurn(on, "owner", env);
check("F4 an owner's sandbox turn is pointed at /skills", owner.root === "/skills" && typeof owner.isPublished === "function");
check("F4 with no running mirror nothing is published", owner.isPublished?.("x", "0".repeat(64)) === false);
check("F4 other turns are not pointed at /skills", !skillFilesAccessForTurn(on, "non_owner", env).root && !skillFilesAccessForTurn(on, "tenant", env).root);
check("F4 without the sandbox no turn is pointed at /skills", !skillFilesAccessForTurn({ sandbox: { enabled: false } }, "owner", env).root && !skillFilesAccessForTurn({ sandbox: { enabled: "true" } }, "owner", env).root);
check("F4 without MINDSTONE_SKILL_FILES_DIR no turn is pointed at /skills", !skillFilesAccessForTurn(on, "owner", {}).root);
check("F4 a turn with neither read nor bash is not pointed at /skills", !skillFilesAccessForTurn({ ...on, routing: { pi: { gatewayBuiltinTools: ["write", "edit"] } } }, "owner", env).root && skillFilesAccessForTurn({ ...on, routing: { pi: { gatewayBuiltinTools: ["bash"] } } }, "owner", env).root === "/skills");
check("F4 the sandbox options say when skills' files are mounted", gatewaySandboxOptions(on, env).skillFiles === true && gatewaySandboxOptions(on, {}).skillFiles === undefined);
const dir = mkdtempSync(join(tmpdir(), "skill-files-note-"));
process.on("exit", () => rmSync(dir, { recursive: true, force: true }));
writeFileSync(join(dir, "token"), "t".repeat(40));
const factories = { createBashToolDefinition: () => ({ name: "bash", description: "Bash.", execute() {} }), createReadToolDefinition: () => ({ name: "read", description: "Read.", execute() {} }), createWriteToolDefinition: () => ({ name: "write", execute() {} }), createEditToolDefinition: () => ({ name: "edit", execute() {} }) };
const defs = (skillFiles) => createSandboxToolDefinitions({ factories, sandbox: { url: "http://sandbox.test:8080", tokenFile: join(dir, "token"), tools: ["read", "bash"], ...(skillFiles ? { skillFiles } : {}) }, sessionKey: "k" });
const note = "Installed skills' files are under /skills, read-only";
check("F4 the sandbox tools say where skills' files are", defs(true).every((d) => d.description.includes(note)) && defs(false).every((d) => !d.description.includes(note)));
process.exit(failed ? 1 : 0);
NODE

# Reached only when every section ran (the mutation script counts a kill only from a run that got here).
echo "Skill files smoke: every section ran."
reached_end=1
if [[ "${FAILED}" -gt 0 ]]; then
  echo "Skill files smoke test failed: ${FAILED} check(s) (core failures are counted once)."
  exit 1
fi
echo "Skill files smoke test passed."
