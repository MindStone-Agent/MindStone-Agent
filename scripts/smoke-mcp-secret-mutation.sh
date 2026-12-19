#!/usr/bin/env bash
# Mutation check for an MCP server's saved secret (#643): each rule is turned off in a copy of the tree, the copy is
# built, and scripts/smoke-mcp-secret.sh must fail at the named check the mutant is listed with (its "FAIL [<tag>]"
# line, the first FAIL the smoke prints). A mutant that leaves the smoke green survives; one that fails it some other
# way (another check first, a crash: the smoke's "FAIL [no-answer]" or "FAIL [server-error]", or a setup fault) is not
# a kill; one that doesn't build or isn't in the build is broken. Any of the three fails this check. Rows tagged {crash}
# check this harness: one mutant makes the gateway die and one makes the save throw (the catch-all answers 500), and the
# smoke must report each as [no-answer] or [server-error], which is then not counted as a kill. The working tree is
# never changed: mutants are built in a temporary copy that links
# node_modules and vendor. Binds the smoke's ports (base+146..147), one mutant at a time. Takes a few minutes.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-mcp-secret-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== MCP server secret mutation check =="

if ! anchors_only; then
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
else
  mkdir -p "${WORK}/tree"
fi

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-mcp-secret.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  [[ "$(tail -1 "${WORK}/smoke.log")" == "PASS: MCP server secret (#643):"* ]]
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | tag of the check that must kill it
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
drop the carry-over: an omitted secret keeps nothing|packages/mindstone-gateway/src/index.ts|: body.secret === null ? undefined : existing?.secret;|: body.secret === null ? undefined : undefined;|[keep]
treat an omitted secret as removal: the entry built as before #643|packages/mindstone-gateway/src/index.ts|            ...(secret ? { secret } : {}),|            ...(typeof body.secret === "string" ? { secret: body.secret } : {}),|[keep]
treat null as keep|packages/mindstone-gateway/src/index.ts|typeof body.secret === "string" ? body.secret : body.secret === null ? undefined :|typeof body.secret === "string" ? body.secret : body.secret === null ? existing?.secret :|[remove]
null refused when the body is read|packages/mindstone-gateway/src/index.ts|if (body.secret !== undefined && body.secret !== null && (|if (body.secret !== undefined && (|[remove]
a secret that isn't a string accepted|packages/mindstone-gateway/src/index.ts|(typeof body.secret !== "string" {PIPE}{PIPE} !MCP_SECRET_NAME.test(body.secret))) throw new McpRegistryError("secret must be the name of a stored secret, or null|(typeof body.secret === "string" && !MCP_SECRET_NAME.test(body.secret))) throw new McpRegistryError("secret must be the name of a stored secret, or null|[refuse-type]
a saved token follows a new address|packages/mindstone-gateway/src/index.ts|          if (body.secret === undefined && existing?.secret && !sameAddress) {|          if (body.secret === undefined && existing?.secret && !sameAddress && sameAddress) {|[address]
a change to a server not audited|packages/mindstone-gateway/src/index.ts|          appendAdminAudit(paths.dataDir, { userId, action: existing ? "mcp_server_changed"|          (existing ? (..._: unknown[]) => undefined : appendAdminAudit)(paths.dataDir, { userId, action: existing ? "mcp_server_changed"|[audit]
the removed secret's name not audited|packages/mindstone-gateway/src/index.ts|...(existing?.secret && !entry.secret ? { secretRemoved: existing.secret } : {}), ||[audit]
null taken as left out in the address check|packages/mindstone-gateway/src/index.ts|          if (body.secret === undefined && existing?.secret && !sameAddress) {|          if (body.secret == undefined && existing?.secret && !sameAddress) {|[address-null]
a new address refused even with a name|packages/mindstone-gateway/src/index.ts|          if (body.secret === undefined && existing?.secret && !sameAddress) {|          if ((body.secret === undefined {PIPE}{PIPE} typeof body.secret === "string") && existing?.secret && !sameAddress) {|[address-name]
a new address refused when no secret is saved|packages/mindstone-gateway/src/index.ts|          if (body.secret === undefined && existing?.secret && !sameAddress) {|          if (body.secret === undefined && existing && !sameAddress) {|[address-none]
a kept secret not checked again|packages/mindstone-gateway/src/index.ts|          if (kept) {|          if (kept && kept.length < 0) {|[keep-check]
harness check: the gateway dies on the keep path|packages/mindstone-gateway/src/index.ts|: body.secret === null ? undefined : existing?.secret;|: body.secret === null ? undefined : existing?.secret ? process.exit(1) : undefined;|{crash}
harness check: the keep path throws (the catch-all answers 500)|packages/mindstone-gateway/src/index.ts|          if (kept) {|          if (kept) { if (kept.length > 0) throw new TypeError("mutant: the keep path throws");|{crash}
EOT

killed=0
crashes=0
survived=()
unnamed=()
broken=()
while IFS='|' read -r name file find replace tag; do
  [[ -n "${name}" ]] || continue
  if anchors_only; then
    # The suite's own rule (exactly once) on a scratch copy of the working tree's file.
    find="${find//\{PIPE\}/|}"; replace="${replace//\{PIPE\}/|}"
    anchors_edit "${file}" "${find//\\n/$'\n'}" "${replace//\\n/$'\n'}" once
    anchors_mutant "${name}"
    continue
  fi
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then broken+=("${name} (text not found once)"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
# Type annotations are gone from the built file; compare without them.
strip_types = lambda value: re.sub(r"\(\.\.\._: unknown\[\]\)", "(..._)", value)
text = norm(open(built).read())
if norm(strip_types(replace)) and norm(strip_types(replace)) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > (norm(replace).count(norm(find)) if replace else 0):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
    continue
  fi
  first_fail="$(grep -m1 -E '^FAIL' "${WORK}/smoke.log" || true)"
  if [[ "${tag}" == "{crash}" ]]; then
    # A check of this harness, not of the product: the gateway dies or throws, and the smoke must say so as
    # [no-answer] or [server-error], which is never a kill. Seen that way, the crash is caught; any other outcome
    # fails this check.
    if [[ "${first_fail}" == "FAIL [no-answer] "* || "${first_fail}" == "FAIL [server-error] "* ]]; then
      crashes=$((crashes + 1))
      echo "crash caught, not counted as a kill: ${name} by $(printf '%s' "${first_fail}" | cut -c1-160)"
    else
      unnamed+=("${name} (a crash, wanted FAIL [no-answer] or [server-error]; got: $(printf '%s' "${first_fail:-no FAIL line}" | cut -c1-120))")
      echo "CRASH NOT CAUGHT: ${name}"
    fi
  elif [[ "${first_fail}" == "FAIL [no-answer] "* || "${first_fail}" == "FAIL [server-error] "* || "${first_fail}" == "FAIL [setup] "* ]]; then
    # The gateway gave no answer or answered 5xx, or the smoke couldn't set up: a crash or an environment fault,
    # never a kill.
    unnamed+=("${name} (wanted ${tag}; ${first_fail:0:120})")
    echo "NOT KILLED BY ITS CHECK (crash or setup): ${name}"
  elif [[ "${first_fail}" == "FAIL ${tag} "* ]]; then
    killed=$((killed + 1))
    echo "killed: ${name} by $(printf '%s' "${first_fail}" | cut -c1-160)"
  else
    unnamed+=("${name} (wanted ${tag}; got: $(printf '%s' "${first_fail:-no FAIL line}" | cut -c1-120); last line: $(tail -1 "${WORK}/smoke.log" | cut -c1-120))")
    echo "NOT KILLED BY ITS CHECK: ${name}"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish mcp-secret "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#unnamed[@]} -gt 0 ]]; then printf 'NOT KILLED BY ITS CHECK: %s\n' "${unnamed[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#unnamed[@]} -gt 0 ]]; then
  echo "MCP server secret mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#unnamed[@]} not killed by their check, ${#broken[@]} broken."
  exit 1
fi
echo "MCP server secret mutation check passed: all ${killed} mutants killed, each by its named check; ${crashes} crash check(s) reported as a crash (no answer or a 5xx), not as a kill."
