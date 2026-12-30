#!/usr/bin/env bash
# Mutation check for the codes on the gateway's /admin/* and /user/* error answers (#845): one code taken away, or the
# mechanism broken, per route family, in a copy of the tree; the copy is built, and scripts/smoke-api-error-codes.sh
# must fail. A mutant that leaves the smoke green is reported and fails this check. Every mutant must build (one that
# doesn't compile is a failure of this check, never a kill). The working tree is never changed: mutants are built in a
# temporary copy that links node_modules and vendor. Binds the smoke's port (base+174), one mutant at a time.
#   MC1 to MC20: the mechanism (the gates, the write rule, refusalCode, sendJson's generic code, the path marking) and the
#                first families' own codes. MC21: the service token's refusal is marked on every path (EC14).
#   MC22 to MC37: one per route family with its own row (EC16 to EC31): mcp, agents, providers, auth, secrets,
#                knowledgebases, updates, connectors, skill-defaults, tools/shell, onboarding, restart, classification,
#                conversations, memory, users-agents. A code from a refuse() audit reason is taken away by an unlisted
#                reason (so the answer falls back to the generic code); a body's own code by another one.
#   MC38 to MC42: one per family whose row came first (EC5 /admin/user; EC7 /admin/files, approvals, skills, workflows).
#   The name of each mutant from MC21 on starts with the row that kills it.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-api-error-codes-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== API error codes mutation check =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-api-error-codes.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^API error codes smoke test passed$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
MC1 the service token's refusal has the wrong code|packages/mindstone-gateway/src/index.ts|code: decision.status === 401 ? "gateway_auth_required" : "gateway_auth_misconfigured" }|code: decision.status === 401 ? "gateway_auth_misconfigured" : "gateway_auth_misconfigured" }
MC2 the admin credential's refusal says the role|packages/mindstone-gateway/src/admin-api.ts|error: "the admin API needs the admin credential", code: "admin_credential_required" }|error: "the admin API needs the admin credential", code: "admin_role_required" }
MC3 the admin API off says nothing on /user|packages/mindstone-gateway/src/user-api.ts|deps.sendJson(res, gate.status, { ok: false, error: gate.error, code: gate.code });|deps.sendJson(res, gate.status, { ok: false, error: gate.error });
MC4 Users' agents off reads as a missing route|packages/mindstone-gateway/src/user-api.ts|return deps.sendJson(res, 404, USER_API_DISABLED);|return deps.sendJson(res, 404, NOT_FOUND);
MC5 an unknown admin route reads as a missing thing|packages/mindstone-gateway/src/index.ts|{ ok: false, error: "unknown admin endpoint", code: "endpoint_not_found" }|{ ok: false, error: "unknown admin endpoint" }
MC6 an admin write with no user has no code of its own|packages/mindstone-gateway/src/index.ts|{ ok: false, error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }|{ ok: false, error: ADMIN_WRITE_NEEDS_USER }
MC7 a body that isn't JSON has no code of its own|packages/mindstone-gateway/src/index.ts|: { ok: false, error: "invalid JSON body", code: "body_invalid_json" });|: { ok: false, error: "invalid JSON body" });
MC8 an admin write's audit reason isn't its code|packages/mindstone-gateway/src/api-error-codes.ts|  return isApiErrorCode(reason) ? reason : undefined;|  return isApiErrorCode(reason) ? undefined : undefined;
MC9 a config section that can't be changed has no code of its own|packages/mindstone-gateway/src/index.ts|`unknown or read-only config section: ${section}`, code: "config_section_not_found" }|`unknown or read-only config section: ${section}` }
MC10 a config file that doesn't load has no code of its own|packages/mindstone-gateway/src/index.ts|{ ok: false, error: CONFIG_UNREADABLE, code: "config_unreadable" }|{ ok: false, error: CONFIG_UNREADABLE }
MC11 a persona that isn't there has no code of its own|packages/mindstone-gateway/src/index.ts|`no persona named "${id}" that loads`, code: "persona_not_found" }|`no persona named "${id}" that loads` }
MC12 an Admin list not from the Console says forbidden|packages/mindstone-gateway/src/index.ts|      listRefused(403, "not_the_console");|      listRefused(403, "forbidden");
MC13 no link renamed (the shipped code changes)|packages/mindstone-gateway/src/user-api.ts|refuse(404, { error: TEAMS_NOT_LINKED_TEXT, code: "not_linked" })|refuse(404, { error: TEAMS_NOT_LINKED_TEXT, code: "link_not_found" })
MC14 a User agent's name refusal is generic|packages/mindstone-gateway/src/user-api.ts|    if (nameProblem) return refuse(422, { error: nameProblem, code: "name_invalid", field: "name" });|    if (nameProblem) return refuse(422, { error: nameProblem, code: "unprocessable", field: "name" });
MC15 an agent's data route refusal loses its reason's code|packages/mindstone-gateway/src/agent-data-routes.ts|  const code = refusalCode(body, audit.reason);\n  return { status, body:|  const code = refusalCode(body, undefined);\n  return { status, body:
MC16 a non-admin's usage with no user has no code of its own|packages/mindstone-gateway/src/index.ts|{ ok: false, error: "a non-admin's usage needs x-mindstone-user-id", code: "user_id_required" }|{ ok: false, error: "a non-admin's usage needs x-mindstone-user-id" }
MC17 an answer with no code of its own goes out with none|packages/mindstone-gateway/src/index.ts|status >= 400 && codedApiResponses.has(res) ? withApiErrorCode(status, body) : body|status >= 400 && codedApiResponses.has(res) ? body : body
MC18 the generic code replaces a route's own|packages/mindstone-gateway/src/api-error-codes.ts|  if (typeof own === "string") return body;|  if (typeof own === "symbol") return body;
MC19 every path gets a code, outside /admin and /user too|packages/mindstone-gateway/src/api-error-codes.ts|  return pathname === "/admin" {PIPE}{PIPE} pathname.startsWith("/admin/")|  return true {PIPE}{PIPE} pathname === "/admin" {PIPE}{PIPE} pathname.startsWith("/admin/")
MC20 /user paths aren't marked, so their answers keep no code|packages/mindstone-gateway/src/api-error-codes.ts| {PIPE}{PIPE} pathname === "/user" {PIPE}{PIPE} pathname.startsWith("/user/");| {PIPE}{PIPE} pathname === "/user";
MC21 EC14 the service token's refusal has a code outside /admin and /user too|packages/mindstone-gateway/src/index.ts|...(codedApiResponses.has(res) ? { code: decision.status === 401|...(true ? { code: decision.status === 401
MC22 EC16 /admin/mcp: the advanced refusal's reason isn't a code|packages/mindstone-gateway/src/index.ts|{ reason: "advanced", mcpServer: serverId }|{ reason: "advanced_x", mcpServer: serverId }
MC23 EC17 /admin/agents: a field the route doesn't take is a generic invalid|packages/mindstone-gateway/src/agents-write.ts|if (unknown) refuse(422, "field_invalid",|if (unknown) refuse(422, "invalid",
MC24 EC18 /admin/providers: an unknown enterprise kind's reason isn't a code|packages/mindstone-gateway/src/index.ts|{ reason: "unknown_kind", provider: kind }|{ reason: "unknown_kind_x", provider: kind }
MC25 EC19 /admin/auth: an unknown provider's reason isn't a code|packages/mindstone-gateway/src/index.ts|{ reason: "unknown_provider", provider: providerId }|{ reason: "unknown_provider_x", provider: providerId }
MC26 EC20 /admin/secrets: the delete's advanced reason isn't a code|packages/mindstone-gateway/src/index.ts|{ error: "deleting a secret needs the advanced-settings permission" }, { reason: "advanced", secret: name }|{ error: "deleting a secret needs the advanced-settings permission" }, { reason: "advanced_x", secret: name }
MC27 EC21 /admin/knowledgebases: text into the shared Documents has no code of its own|packages/mindstone-gateway/src/index.ts|, code: "unsupported_kind" }, { reason: "unsupported_kind",| }, { reason: "unsupported",
MC28 EC22 /admin/updates: no waiting request's reason isn't a code|packages/mindstone-gateway/src/index.ts|{ reason: "no_request", target: "update" }|{ reason: "no_request_x", target: "update" }
MC29 EC23 /admin/connectors: the Teams test's advanced refusal says forbidden|packages/mindstone-gateway/src/index.ts|code: "advanced" }, { reason: "advanced", target: "teams_test" }|code: "forbidden" }, { reason: "advanced", target: "teams_test" }
MC30 EC24 /admin/skill-defaults: a trim's refusal loses its code|packages/mindstone-gateway/src/index.ts|else refuse(checked.status, { error: checked.error, code: checked.code }, { reason: checked.code, target: "skill_defaults" });|else refuse(checked.status, { error: checked.error }, { reason: "x", target: "skill_defaults" });
MC31 EC25 /admin/tools/shell: the advanced refusal says forbidden|packages/mindstone-gateway/src/index.ts|"changing shell tools needs the advanced-settings permission", code: "advanced",|"changing shell tools needs the advanced-settings permission", code: "forbidden",
MC32 EC26 /admin/onboarding: the advanced reason isn't a code|packages/mindstone-gateway/src/index.ts|{ error: "finishing setup needs the advanced-settings permission" }, { reason: "advanced" }|{ error: "finishing setup needs the advanced-settings permission" }, { reason: "advanced_x" }
MC33 EC27 /admin/restart: no supervisor's reason isn't a code|packages/mindstone-gateway/src/index.ts|{ reason: "no_supervisor" }|{ reason: "no_supervisor_x" }
MC34 EC28 /admin/classification: the reset's advanced reason isn't a code|packages/mindstone-gateway/src/index.ts|{ reason: "advanced", action: "classification_session_reset"|{ reason: "advanced_x", action: "classification_session_reset"
MC35 EC29 /admin/conversations: a plan's two 400 codes swapped|packages/mindstone-gateway/src/index.ts|code: userId ? "conversation_invalid" : "user_id_required" }|code: userId ? "user_id_required" : "conversation_invalid" }
MC36 EC30 /admin/memory: the check's advanced reason isn't a code|packages/mindstone-gateway/src/index.ts|{ error: "checking an embedding provider needs the advanced-settings permission" }, { reason: "advanced" }|{ error: "checking an embedding provider needs the advanced-settings permission" }, { reason: "advanced_x" }
MC37 EC31 /admin/users-agents: a body refusal is a generic invalid|packages/mindstone-gateway/src/users-agents-api.ts|return refuse(change.status, change.code, change.text);|return refuse(change.status, "invalid", change.text);
MC38 EC5 /admin/user: USER.md's advanced reason isn't a code|packages/mindstone-gateway/src/index.ts|{ error: "changing USER.md needs the advanced-settings permission" }, { reason: "advanced", target: "user_md" }|{ error: "changing USER.md needs the advanced-settings permission" }, { reason: "advanced_x", target: "user_md" }
MC39 EC7 /admin/files: a file that isn't there has no code of its own|packages/mindstone-gateway/src/index.ts|error: "no such file, or it has expired", code: "file_not_found" }|error: "no such file, or it has expired" }
MC40 EC7 /admin/approvals: a proposed action that isn't there has another code|packages/mindstone-gateway/src/index.ts|matches id "${approvalMatch[1]}"`, code: "not_found" }|matches id "${approvalMatch[1]}"`, code: "approval_unavailable" }
MC41 EC7 /admin/skills: a draft that isn't there has no code of its own|packages/mindstone-gateway/src/index.ts|`no draft named "${id}"`, code: "draft_not_found" }|`no draft named "${id}"` }
MC42 EC7 /admin/workflows: a workflow that isn't there has no code of its own|packages/mindstone-gateway/src/index.ts|that loads`, code: "workflow_not_found" }|that loads` }
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
if norm(replace) and norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > (norm(replace).count(norm(find)) if norm(replace) else 0):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which rows failed, and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL EC[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish api-error-codes "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "API error codes mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "API error codes mutation check passed: all ${killed} mutants killed."
