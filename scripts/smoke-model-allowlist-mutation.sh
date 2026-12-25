#!/usr/bin/env bash
# Mutation check for the model allowlist (#538): each guard is turned off in a copy of the tree, the copy
# is built, and scripts/smoke-model-allowlist.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's port (base+130), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-allowlist-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Model allowlist mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-model-allowlist.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Model allowlist smoke test passed" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
/admin/models: allowed always true|packages/mindstone-gateway/src/index.ts|allowed: modelAllowed(allowlist, model.id) };|allowed: true };
/admin/models: allowed always false|packages/mindstone-gateway/src/index.ts|allowed: modelAllowed(allowlist, model.id) };|allowed: false };
an unset list reads as an empty list|packages/mindstone-core/src/config/model-allowlist.ts|  return allowlist.kind !== "list" {PIPE}{PIPE} allowlist.ids.has(modelId);|  return allowlist.kind === "list" && allowlist.ids.has(modelId);
an unreadable list is used as a list|packages/mindstone-core/src/config/model-allowlist.ts|  return problem ? { kind: "invalid", problem } : { kind: "list", ids: new Set(value as string[]) };|  return { kind: "list", ids: new Set(Array.isArray(value) ? value : []) };
ids compared without case|packages/mindstone-core/src/config/model-allowlist.ts|allowlist.ids.has(modelId);|[...allowlist.ids].some((id) => id.toLowerCase() === modelId.toLowerCase());
doctor never flags an agent outside the list|packages/mindstone-core/src/doctor/doctor.ts|...(outside.length > 0 ? [|...(outside.length < 0 ? [
doctor skips the install default an agent follows|packages/mindstone-core/src/doctor/doctor.ts|        const model = resolveAgentModelId({ config, agentId: id });\n        // An alias here|        const model = config?.agents?.[id]?.defaultModel ?? `mindstone/${id}`;\n        // An alias here
doctor skips the routing default agent|packages/mindstone-core/src/doctor/doctor.ts|[...new Set([defaultAgentId, ...Object.keys(config?.agents ?? {})])]|[...new Set([...(defaultAgentId ? [] : []), ...Object.keys(config?.agents ?? {})])]
doctor does not report an agent that names no model (Pi's own default)|packages/mindstone-core/src/doctor/doctor.ts|if (isAgentModelAlias(model, config)) unchecked.push(id);|if (isAgentModelAlias(model, config)) void id;
doctor passes although an agent names no model|packages/mindstone-core/src/doctor/doctor.ts|      } else if (notes.length > 0) {|      } else if (outside.length > 0) {
doctor reports an alias as a model outside the list|packages/mindstone-core/src/doctor/doctor.ts|if (isAgentModelAlias(model, config)) unchecked.push(id);|if (isAgentModelAlias(model, config) && false) unchecked.push(id);
doctor checks agents on every route (the mock route too)|packages/mindstone-core/src/doctor/doctor.ts|const modelRoute = routingMode === "pi" {PIPE}{PIPE} routingMode === "pi-session";|const modelRoute = true;
doctor checks only the pi-session route (the pi route is skipped)|packages/mindstone-core/src/doctor/doctor.ts|const modelRoute = routingMode === "pi" {PIPE}{PIPE} routingMode === "pi-session";|const modelRoute = routingMode === "pi-session";
doctor passes on a route it does not check|packages/mindstone-core/src/doctor/doctor.ts|      if (!modelRoute) {|      if (false) {
recovering from a stored object accepts any array (list content unchecked)|packages/mindstone-gateway/src/admin-api.ts|    return !(next === undefined {PIPE}{PIPE} modelAllowlist({ routing: { availableModels: next as string[] } }).kind === "list");|    return !(next === undefined {PIPE}{PIPE} Array.isArray(next));
doctor does not say a bare model id has no provider|packages/mindstone-core/src/doctor/doctor.ts|${model.includes("/") ? "" : ", no provider named"}|
doctor flag is info, not a warning|packages/mindstone-core/src/doctor/doctor.ts|check(checks, "warn", "routing.availableModels", "Some agents may use|check(checks, "info", "routing.availableModels", "Some agents may use
doctor says nothing is wrong with an unreadable list|packages/mindstone-core/src/doctor/doctor.ts|check(checks, "warn", "routing.availableModels", "routing.availableModels is ignored"|check(checks, "pass", "routing.availableModels", "routing.availableModels is ignored"
doctor mentions an unset list|packages/mindstone-core/src/doctor/doctor.ts|    if (allowlist.kind === "invalid") {|    if (allowlist.kind === "unset") {\n      check(checks, "info", "routing.availableModels", "Every model is allowed", "unset");\n    } else if (allowlist.kind === "invalid") {
turn-time block (shared with the doctor): an agent's own model outside the list falls back|packages/mindstone-core/src/chat/run.ts|  const agentModel = agent?.defaultModel && !isAgentModelAlias(agent.defaultModel, input.config) ? agent.defaultModel : undefined;|  const agentModel = agent?.defaultModel && !isAgentModelAlias(agent.defaultModel, input.config) && (input.config?.routing?.availableModels === undefined {PIPE}{PIPE} input.config.routing.availableModels.includes(agent.defaultModel)) ? agent.defaultModel : undefined;
turn-time block (gateway only): a turn on a model outside the list falls back to the install default|packages/mindstone-gateway/src/index.ts|    id: lockedModel ?? resolveAgentModelId({ config, agentId, requested }),|    id: lockedModel ?? (() => { const m = resolveAgentModelId({ config, agentId, requested }); const l = config?.routing?.availableModels; return l && !l.includes(m) && config?.routing?.defaultModel ? config.routing.defaultModel : m; })(),
permission pattern removed|packages/mindstone-gateway/src/admin-api.ts|  { pattern: "routing.availableModels", value: (value) =>|  { pattern: "routing.availableModelsRemoved", value: (value) =>
widening needs advanced (narrows)|packages/mindstone-gateway/src/admin-api.ts|{ pattern: "routing.availableModels", value: (value) => value === undefined {PIPE}{PIPE} modelAllowlist({ routing: { availableModels: value as string[] } }).kind === "list" },|{ pattern: "routing.availableModels", value: narrows(false) },
clearing the list needs advanced|packages/mindstone-gateway/src/admin-api.ts|(value) => value === undefined {PIPE}{PIPE} modelAllowlist({ routing|(value) => modelAllowlist({ routing
pattern widened to every routing key|packages/mindstone-gateway/src/admin-api.ts|{ pattern: "routing.availableModels", value:|{ pattern: "routing.*", value:
an invalid value is free in the permission check|packages/mindstone-gateway/src/admin-api.ts|.kind === "list" },|.kind !== "unset" },
recovering from a stored object needs advanced (rule removed)|packages/mindstone-gateway/src/admin-api.ts|if (path.startsWith("routing.availableModels.")) {|if (path.startsWith("routing.availableModelsRemoved.")) {
recovering from a stored object is free whatever it ends as|packages/mindstone-gateway/src/admin-api.ts|    return !(next === undefined {PIPE}{PIPE} modelAllowlist({ routing: { availableModels: next as string[] } }).kind === "list");|    return false;
recovering from a stored object only by clearing it|packages/mindstone-gateway/src/admin-api.ts|    return !(next === undefined {PIPE}{PIPE} modelAllowlist({ routing: { availableModels: next as string[] } }).kind === "list");|    return !(next === undefined);
validation does not refuse a bad list|packages/mindstone-core/src/wizard/config.ts|    if (problem && changed) issues.push(`routing.availableModels ${problem}`);|    void problem;
a stored invalid value blocks every save (before ignored)|packages/mindstone-core/src/wizard/config.ts|    if (problem && changed) issues.push(`routing.availableModels ${problem}`);|    if (problem && (changed {PIPE}{PIPE} true)) issues.push(`routing.availableModels ${problem}`);
an empty list accepted|packages/mindstone-core/src/config/model-allowlist.ts|  if (value.length === 0) return "must not be empty; remove the setting to allow every model";|  void 0;
no cap on the number of ids|packages/mindstone-core/src/config/model-allowlist.ts|value.length > MODEL_ALLOWLIST_MAX_ITEMS)|value.length < 0)
the id count cap is off by one (500 refused)|packages/mindstone-core/src/config/model-allowlist.ts|value.length > MODEL_ALLOWLIST_MAX_ITEMS)|value.length >= MODEL_ALLOWLIST_MAX_ITEMS)
no cap on an id's length|packages/mindstone-core/src/config/model-allowlist.ts|id.length > MODEL_ALLOWLIST_MAX_ID_LENGTH {PIPE}{PIPE} |false {PIPE}{PIPE} 
the id length cap is off by one (200 refused)|packages/mindstone-core/src/config/model-allowlist.ts|id.length > MODEL_ALLOWLIST_MAX_ID_LENGTH {PIPE}{PIPE} |id.length >= MODEL_ALLOWLIST_MAX_ID_LENGTH {PIPE}{PIPE} 
a nested list passes as a string id|packages/mindstone-core/src/config/model-allowlist.ts|typeof id !== "string" {PIPE}{PIPE} |false {PIPE}{PIPE} 
a missing entry passes (undefined skipped)|packages/mindstone-core/src/config/model-allowlist.ts|  const badIndex = value.findIndex((id) => typeof id !== "string" {PIPE}{PIPE} id.length > MODEL_ALLOWLIST_MAX_ID_LENGTH {PIPE}{PIPE} !MODEL_ID.test(id));|  const badIndex = value.findIndex((id) => id !== undefined && (typeof id !== "string" {PIPE}{PIPE} id.length > MODEL_ALLOWLIST_MAX_ID_LENGTH {PIPE}{PIPE} !MODEL_ID.test(id)));
an entry at position 0 is never reported|packages/mindstone-core/src/config/model-allowlist.ts|  if (badIndex !== -1) {|  if (badIndex > 0) {
the provider/model format not required|packages/mindstone-core/src/config/model-allowlist.ts|const MODEL_ID = /^[^/\s\p{Cc}\p{Cf}]+\/[^\s\p{Cc}\p{Cf}]+$/u;|const MODEL_ID = /^[\s\S]*$/;
the format is not anchored at the start|packages/mindstone-core/src/config/model-allowlist.ts|const MODEL_ID = /^[^/\s\p{Cc}\p{Cf}]+\/[^\s\p{Cc}\p{Cf}]+$/u;|const MODEL_ID = /[^/\s\p{Cc}\p{Cf}]+\/[^\s\p{Cc}\p{Cf}]+$/u;
spaces allowed in the model part|packages/mindstone-core/src/config/model-allowlist.ts|const MODEL_ID = /^[^/\s\p{Cc}\p{Cf}]+\/[^\s\p{Cc}\p{Cf}]+$/u;|const MODEL_ID = /^[^/\s\p{Cc}\p{Cf}]+\/[^\p{Cc}\p{Cf}]+$/u;
control and format characters allowed in an id|packages/mindstone-core/src/config/model-allowlist.ts|const MODEL_ID = /^[^/\s\p{Cc}\p{Cf}]+\/[^\s\p{Cc}\p{Cf}]+$/u;|const MODEL_ID = /^[^/\s]+\/\S+$/u;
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
    killed=$((killed + 1))
    # Which checks failed (A*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL A[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish model-allowlist "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Model allowlist mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Model allowlist mutation check passed: all ${killed} mutants killed."
