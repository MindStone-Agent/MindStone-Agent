#!/usr/bin/env bash
# Mutation check for the codes on the gateway's /admin/* and /user/* error answers (#845): one code taken away, or the
# mechanism broken, per route family, in a copy of the tree; the copy is built, and scripts/smoke-api-error-codes.sh
# must fail. A mutant that leaves the smoke green is reported and fails this check. Every mutant must build (one that
# doesn't compile is a failure of this check, never a kill). The working tree is never changed: mutants are built in a
# temporary copy that links node_modules and vendor. Binds the smoke's port (base+174), one mutant at a time.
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
MC1 the service token's refusal has the wrong code|packages/mindstone-gateway/src/index.ts|code: decision.status === 401 ? "gateway_auth_required" : "gateway_auth_misconfigured" },|code: decision.status === 401 ? "gateway_auth_misconfigured" : "gateway_auth_misconfigured" },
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
MC18 the generic code replaces a route's own|packages/mindstone-gateway/src/api-error-codes.ts|  if (typeof (body as { code?: unknown }).code === "string") return body;\n|
MC19 every path gets a code, outside /admin and /user too|packages/mindstone-gateway/src/api-error-codes.ts|  return pathname === "/admin" {PIPE}{PIPE} pathname.startsWith("/admin/")|  return true {PIPE}{PIPE} pathname === "/admin" {PIPE}{PIPE} pathname.startsWith("/admin/")
MC20 /user paths aren't marked, so their answers keep no code|packages/mindstone-gateway/src/api-error-codes.ts| {PIPE}{PIPE} pathname === "/user" {PIPE}{PIPE} pathname.startsWith("/user/");| {PIPE}{PIPE} pathname === "/user";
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
