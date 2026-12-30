#!/usr/bin/env bash
# Mutation check for smoke:shell-tools' write rule (#588): each mutant turns off one guard in a copy of the tree, the copy
# is built, and scripts/smoke-shell-tools.sh must fail on the mutant's named assertion ([N1] to [N7]). A mutant that the
# smoke passes, or that it fails on another assertion, fails this check. Every mutant must build and be in the built
# file (a mutant that doesn't compile is a failure of this check, not a kill), and the run must try every mutant
# listed (a run with none, or fewer than listed, fails). The working tree is left unchanged: mutants are built in a
# temporary copy that links node_modules and vendor. Binds the smoke's port (base+61), one mutant at a time.
# With MUTATION_ANCHORS_ONLY=1 it builds nothing and runs no smoke: it only checks each mutant's text is found exactly
# once (scripts/lib/mutation-anchors.sh, run by npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-shell-tools-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Shell tools mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-shell-tools.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^== Shell tools smoke test passed ==$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | assertion that must fail | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
S1 the shell route's user-id check removed|N1|packages/mindstone-gateway/src/index.ts|  if (!where.userId) {\n    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });|  if (false) {\n    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });
S2 the refusal not audited|N2|packages/mindstone-gateway/src/index.ts|    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });|    sendJson(res, 400, { ok: false, error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" });
S3 the refusal's body differs from the write rule's|N3|packages/mindstone-gateway/src/index.ts|    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });|    refuse(400, { error: "changing shell tools needs x-mindstone-user-id", code: "user_id_required" }, { reason: "no_user" });
S4 the change's audit entry drops the user|N4|packages/mindstone-gateway/src/index.ts|appendAdminAudit(where.dataDir, { userId, action: "shell_tools_changed"|appendAdminAudit(where.dataDir, { userId: null, action: "shell_tools_changed"
R1 the shell route's user-id check moved after the body read|N6|packages/mindstone-gateway/src/index.ts|  if (!where.userId) {\n    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });\n    return;\n  }\n  const userId = where.userId;\n  const body = await readAdminBody(req, res);\n  if (!body) return;|  const body = await readAdminBody(req, res);\n  if (!body) return;\n  if (!where.userId) {\n    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });\n    return;\n  }\n  const userId = where.userId;
R2 the shell route's user-id check moved after the advanced-settings check|N7|packages/mindstone-gateway/src/index.ts|  if (!where.userId) {\n    refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });\n    return;\n  }\n  const userId = where.userId;\n  const body = await readAdminBody(req, res);\n  if (!body) return;\n  const keys = Object.keys(body);\n  if (keys.length !== 1 {PIPE}{PIPE} keys[0] !== "mode" {PIPE}{PIPE} !isShellToolsMode(body.mode)) {\n    refuse(400, { error: 'the body must be exactly { mode: "off" {PIPE} "sandbox" {PIPE} "server" }' }, { reason: "invalid" });\n    return;\n  }\n  const mode = body.mode;\n  await withAdminWriteLock(() => {\n    if (!readAdminPermissions(where.dataDir).advancedSettings) {\n      refuse(403, { error: "changing shell tools needs the advanced-settings permission", code: "advanced", errors: [{ path: "tools.shell", error: "needs the advanced-settings permission" }] }, { reason: "advanced", mode });\n      return;\n    }|  const userId = where.userId ?? "";\n  const body = await readAdminBody(req, res);\n  if (!body) return;\n  const keys = Object.keys(body);\n  if (keys.length !== 1 {PIPE}{PIPE} keys[0] !== "mode" {PIPE}{PIPE} !isShellToolsMode(body.mode)) {\n    refuse(400, { error: 'the body must be exactly { mode: "off" {PIPE} "sandbox" {PIPE} "server" }' }, { reason: "invalid" });\n    return;\n  }\n  const mode = body.mode;\n  await withAdminWriteLock(() => {\n    if (!readAdminPermissions(where.dataDir).advancedSettings) {\n      refuse(403, { error: "changing shell tools needs the advanced-settings permission", code: "advanced", errors: [{ path: "tools.shell", error: "needs the advanced-settings permission" }] }, { reason: "advanced", mode });\n      return;\n    }\n    if (!where.userId) {\n      refuse(400, { error: ADMIN_WRITE_NEEDS_USER, code: "user_id_required" }, { reason: "no_user" });\n      return;\n    }
R12 the shared refusal text changed|N3|packages/mindstone-gateway/src/index.ts|const ADMIN_WRITE_NEEDS_USER = "admin writes need x-mindstone-user-id";|const ADMIN_WRITE_NEEDS_USER = "admin writes need a user id";
EOT

listed=0
killed=0
survived=()
wrong=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  listed=$((listed + 1))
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
if norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(replace).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    first="$(grep -m1 -E '^FAIL' "${WORK}/smoke.log" || true)"
    if [[ "${first}" == *"[${expect}]"* ]]; then
      killed=$((killed + 1))
      echo "killed: ${name} by [${expect}] ($(printf '%s' "${first}" | cut -c1-140))"
    else
      wrong+=("${name} (expected [${expect}], first failure: ${first:-none; the smoke stopped early})")
      echo "WRONG KILL: ${name}: expected [${expect}], got: ${first:-none}"
    fi
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
if anchors_only; then anchors_finish shell-tools "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'NOT KILLED BY NAME: %s\n' "${wrong[@]}"; fi
if [[ ${listed} -eq 0 || ${killed} -ne ${listed} || ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "Shell tools mutation check failed: ${listed} listed, ${killed} killed, ${#survived[@]} survived, ${#wrong[@]} not killed by name, ${#broken[@]} broken."
  exit 1
fi
echo "Shell tools mutation check passed: all ${killed} of ${listed} mutants killed by name."
