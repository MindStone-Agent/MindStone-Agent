#!/usr/bin/env bash
# Mutation check for the agent paths (#391): each rule is turned off or moved in a copy of the tree, the copy is built,
# and scripts/smoke-agent-paths.sh must fail. A mutant that leaves the smoke green is reported and fails this check.
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port
# (base+100), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agent-paths-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Agent paths mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-agent-paths.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Agent paths smoke test passed.$" "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
P1 the default store moved under agents/|packages/mindstone-core/src/paths/agent.ts|agentRoot: base.dataDir, install: base|agentRoot: join(base.dataDir, "agents", "ua-default"), install: base
P1 one helper path moved (working notes)|packages/mindstone-core/src/memory/working-note.ts|  return join(agentDataDir(paths), "working-notes");|  return join(agentDataDir(paths), "working-note");
P1 the classification sidecar moved|packages/mindstone-core/src/classification/sidecar.ts|"classification");|"classifications");
P1 the agent-saves ledger moved|packages/mindstone-core/src/memory/agent-saves.ts|  return join(agentDataDir(paths), "agent-saves", |  return join(agentDataDir(paths), "agent-save", 
P1 the memory.files overrides dropped for the default store too|packages/mindstone-core/src/memory/file-memory.ts|  const overrides = isUserAgentStore(paths) ? {} : filesConfig;|  const overrides = (process.env.NEVER_MUT === "1" ? filesConfig : {});
P1 the default store's Pi sessions moved|packages/mindstone-gateway/src/index.ts|turn?.paths ?? defaultAgentPaths(runtimePathsFromEnv());|turn?.paths ?? defaultAgentPaths({ ...runtimePathsFromEnv(), piSessionDir: "/tmp/elsewhere" });
P2 the id pattern check dropped|packages/mindstone-core/src/paths/agent.ts|  if (!USER_AGENT_ID.test(id)) return { ok: false, error: new AgentPathsError("invalid_agent_id", id) };|  if (false) return { ok: false, error: new AgentPathsError("invalid_agent_id", id) };
P2 the multiUser check dropped|packages/mindstone-core/src/paths/agent.ts|  if (!on) return { ok: false, error: new AgentPathsError("multi_user_off", id) };|  if (false) return { ok: false, error: new AgentPathsError("multi_user_off", id) };
P2 the agent index check dropped|packages/mindstone-core/src/paths/agent.ts|  if (!readUserAgentIndex(base.dataDir).agents.some((agent) => agent.id === id)) return|  if (false) return
P2 the memory.files override applied to a User agent|packages/mindstone-core/src/memory/file-memory.ts|isUserAgentStore(paths) ? undefined : filesConfig.memoryDir|filesConfig.memoryDir
P2 a ua- config key runs with multiUser on|packages/mindstone-core/src/paths/agent.ts|  if (!on && isConfiguredAgentId(options.config, id))|  if (isConfiguredAgentId(options.config, id))
P2 index entries not checked (a bad id listed)|packages/mindstone-core/src/paths/agent.ts|    if (typeof entry.id !== "string" {PIPE}{PIPE} !USER_AGENT_ID.test(entry.id)) return problems.push|    if (typeof entry.id !== "string") return problems.push
P3 the marker version not checked|packages/mindstone-core/src/paths/agent.ts|  if (marker.version !== MULTI_USER_MIGRATION_VERSION) return { state: "bad"|  if (false) return { state: "bad"
P3 a fresh install warns (P5)|packages/mindstone-core/src/doctor/doctor.ts|    else if (!on) check(checks, "pass", "multiUser.migration"|    else if (!on) check(checks, "warn", "multiUser.migration"
P3 on with no marker passes|packages/mindstone-core/src/doctor/doctor.ts|    else if (marker.state === "absent") check(checks, "warn", "multiUser.migration"|    else if (marker.state === "absent") check(checks, "pass", "multiUser.migration"
F3 the reserved prefix rule dropped|packages/mindstone-core/src/wizard/config.ts|  issues.push(...configReservedAgentIdIssues(config, options.before));|  void configReservedAgentIdIssues;
F3 an existing ua- key blocks every save|packages/mindstone-core/src/paths/agent.ts|key.startsWith(USER_AGENT_ID_PREFIX) && (checkAll {PIPE}{PIPE} !Object.hasOwn(hadKeys, key))|key.startsWith(USER_AGENT_ID_PREFIX)
F3 the doctor quiet about an existing ua- key|packages/mindstone-core/src/doctor/doctor.ts|    if (reserved > 0 && !on) check(|    if (reserved > 99 && !on) check(
P4 one queue for every store|packages/mindstone-core/src/paths/agent.ts|  return agent.store === "user" ? agent.agentId : DEFAULT_AGENT_ID;|  return DEFAULT_AGENT_ID;
P6 the blanket refusal of User agents dropped (MSA-2 replaces it with the owner check)|packages/mindstone-gateway/src/index.ts|  if (resolved.paths.store === "user") return { ok: false, error: new AgentPathsError("not_allowed", agentId) };|  void 0;
P6 a refusal thrown instead of returned|packages/mindstone-gateway/src/index.ts|  if (!resolved.ok) return resolved;\n  if (resolved.paths.store|  if (!resolved.ok) throw resolved.error;\n  if (resolved.paths.store
P6 the REST entry point stores before refusing|packages/mindstone-gateway/src/index.ts|    if (agentUnavailable(agentId, loadedConfig.config)) {\n      sendJson(res, 404, AGENT_UNAVAILABLE_BODY);|    if (false) {\n      sendJson(res, 404, AGENT_UNAVAILABLE_BODY);
P6 the refusal body says why|packages/mindstone-gateway/src/index.ts|      sendJson(res, 404, AGENT_UNAVAILABLE_BODY);\n      return;\n    }\n    const restLabel|      sendJson(res, 404, { ...AGENT_UNAVAILABLE_BODY, detail: JSON.stringify(turnAgentStore(agentId, loadedConfig.config)).length });\n      return;\n    }\n    const restLabel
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
  then broken+=("${name} (text not found once)"); continue; fi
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
    # Which checks failed (units U*, gateway G*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [UG][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Agent paths mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Agent paths mutation check passed: all ${killed} mutants killed."
