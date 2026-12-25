#!/usr/bin/env bash
# Mutation check for a User agent's knowledge bases at turn time (#530): each guarantee scripts/smoke-user-agent-kb.sh
# checks is broken in a copy of the tree, the copy is built, and the smoke must fail on the check named for that mutant
# (its first FAIL line must contain the mutant's expected text). A mutant that leaves the smoke green, or that fails some
# other check first, fails this check. Every mutant must build, and every file it changes must pass node --check once
# built: a mutant that doesn't compile or parse is a failure of this check, never a kill. The working tree is never
# changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's port (base+135),
# one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== User agent knowledge bases mutation check =="

anchors_only || bash -n scripts/smoke-user-agent-kb.sh || { echo "the smoke itself does not parse (bash -n)"; exit 1; }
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-user-agent-kb.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^User agent knowledge bases smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name (the guarantee it breaks) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement |
# the FAIL text that must kill it (the smoke's first failure must contain it: a failure of some other check is not a kill)
#
# W1, W2, W8, W17 and W18 break the recall branch for a User agent's store (load.ts); W3, W4, W14, W16, W19, W20 and
# W22 to W26 kb_search's own reads (kb-search-tool.ts); W9 and W21 the default store's branch. W13, W15 and W17 keep the agent's own
# Documents and add one more folder beside it with the product's own "kb:" ids (each seeded source has its own file
# name, so nothing is dropped as a copy): only a check that the other folder is never read can catch them.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
W1 a User agent reads only its own Documents, never the install's|packages/mindstone-core/src/knowledgebase/load.ts|    knowledgebaseRecallDocuments(recall, loaders, userAgentKnowledgebasesDir(options.paths!), {|    knowledgebaseRecallDocuments(recall, loaders, knowledgebasesDirFromConfig(options.config), {|FAIL K1: User one's agent recalled the install's Documents
W2 a User agent never reads another User's agent's Documents in place of its own|packages/mindstone-core/src/knowledgebase/load.ts|  return join(agentDataDir(paths), "knowledgebases");|  return join(agentDataDir(paths), "..", "ua-b1", "knowledgebases");|FAIL K1: User one's agent recalled another User's Documents
W3 kb_search reads only the agent's own Documents, never the install's|packages/mindstone-gateway/src/kb-search-tool.ts|    ...(isUserAgentStore(turn.paths) ? { paths: turn.paths } : {}),\n    only: turn.components.globalKnowledgebases,|    only: isUserAgentStore(turn.paths) ? ["documents"] : turn.components.globalKnowledgebases,|FAIL K2: kb_search returned the install's Documents
W4 kb_search names a User agent's KBs from its own folder|packages/mindstone-gateway/src/kb-search-tool.ts|isUserAgentStore(turn.paths) ? userAgentKnowledgebasesDir(turn.paths!) : knowledgebasesDirFromConfig(turn.config)|knowledgebasesDirFromConfig(turn.config)|FAIL K2: the kb_search description names an install knowledge base
W8 a link in the agent's own Documents is never followed|packages/mindstone-core/src/knowledgebase/load.ts|      only: [USER_AGENT_DOCUMENTS_KB_ID],\n      embedder: options.embedder,\n      noLinks: true,|      only: [USER_AGENT_DOCUMENTS_KB_ID],\n      embedder: options.embedder,\n      noLinks: false,|FAIL K7: recall followed a link
W9 the default store's recall keeps a workflow step's list|packages/mindstone-core/src/knowledgebase/load.ts|    only: options.only,\n    step: options.step,|    only: options.only,|FAIL K6: a workflow step's list no longer narrows
W13 another User's Documents never reach a User agent beside its own|packages/mindstone-core/src/knowledgebase/load.ts|      searchCommand: "kb_search",\n    });\n    return recall;|      searchCommand: "kb_search",\n    });\n    knowledgebaseRecallDocuments(recall, loaders, join(agentDataDir(options.paths!), "..", "ua-b1", "knowledgebases"), { only: [USER_AGENT_DOCUMENTS_KB_ID], embedder: options.embedder, noLinks: true, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n    return recall;|FAIL K1: User one's agent recalled another User's Documents
W14 kb_search finds a User agent's own document|packages/mindstone-gateway/src/kb-search-tool.ts|      let documents = recall.documents;|      let documents = isUserAgentStore(turn.paths) ? [] : recall.documents;|FAIL K2: kb_search did not find the agent's own document
W15 the install's Documents never reach a User agent beside its own|packages/mindstone-core/src/knowledgebase/load.ts|      searchCommand: "kb_search",\n    });\n    return recall;|      searchCommand: "kb_search",\n    });\n    knowledgebaseRecallDocuments(recall, loaders, knowledgebasesDirFromConfig(options.config), { only: [USER_AGENT_DOCUMENTS_KB_ID], embedder: options.embedder, noLinks: true, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n    return recall;|FAIL K1: User one's agent recalled the install's Documents
W16 kb_search alone never adds another User's Documents|packages/mindstone-gateway/src/kb-search-tool.ts|      let documents = recall.documents;|      let documents = isUserAgentStore(turn.paths) ? [...recall.documents, ...discoverKnowledgebaseRecall({ config: { ...turn.config, knowledgebases: { ...turn.config?.knowledgebases, dir: userAgentKnowledgebasesDir(turn.paths!) + "/../../ua-b1/knowledgebases" } }, only: ["documents"] }).documents] : recall.documents;|FAIL K2: kb_search returned another User's Documents
W17 a User agent never reads its owner's other agent's Documents|packages/mindstone-core/src/knowledgebase/load.ts|      searchCommand: "kb_search",\n    });\n    return recall;|      searchCommand: "kb_search",\n    });\n    knowledgebaseRecallDocuments(recall, loaders, join(agentDataDir(options.paths!), "..", "ua-a2", "knowledgebases"), { only: [USER_AGENT_DOCUMENTS_KB_ID], embedder: options.embedder, noLinks: true, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n    return recall;|FAIL K1: User one's agent recalled its owner's other agent's Documents
W18 an agent with no Documents of its own never falls back to the install's|packages/mindstone-core/src/knowledgebase/load.ts|    knowledgebaseRecallDocuments(recall, loaders, userAgentKnowledgebasesDir(options.paths!), {|    knowledgebaseRecallDocuments(recall, loaders, existsSync(join(userAgentKnowledgebasesDir(options.paths!), USER_AGENT_DOCUMENTS_KB_ID)) ? userAgentKnowledgebasesDir(options.paths!) : knowledgebasesDirFromConfig(options.config), {|FAIL K1: an agent with no Documents of its own recalled the install's Documents
W19 kb_search finds a User agent's document by its text, not only its title|packages/mindstone-gateway/src/kb-search-tool.ts|        hits.push(hit);|        if (!isUserAgentStore(turn.paths) {PIPE}{PIPE} String(hit.title ?? "").toLowerCase().includes(query.toLowerCase())) hits.push(hit);|FAIL K2: kb_search did not find the agent's own document
W20 kb_search searches a User agent's own Documents by its id|packages/mindstone-gateway/src/kb-search-tool.ts|        documents = documents.filter((document) => document.metadata?.kbId === kb);|        documents = documents.filter((document) => document.metadata?.kbId === kb && !(isUserAgentStore(turn.paths) && kb === "documents"));|FAIL K2: kb_search with kb documents did not find the agent's own document
W21 the default store's recall keeps a persona's KB list|packages/mindstone-core/src/knowledgebase/load.ts|    only: options.only,\n    step: options.step,|    step: options.step,|FAIL K6: the data dir's folder, a persona's KB list
W22 kb_search alone never falls back to the install's Documents when the agent's own gives nothing|packages/mindstone-gateway/src/kb-search-tool.ts|  return discoverKnowledgebaseRecall({\n    config: turn.config,|  const own = discoverKnowledgebaseRecall({ config: turn.config, ...(isUserAgentStore(turn.paths) ? { paths: turn.paths } : {}) });\n  if (isUserAgentStore(turn.paths) && own.documents.length === 0) return discoverKnowledgebaseRecall({ config: turn.config, only: ["documents"] });\n  return discoverKnowledgebaseRecall({\n    config: turn.config,|FAIL K7: kb_search read an install knowledge base
W23 kb_search refusing a KB never lists the install's other knowledge bases to a User agent|packages/mindstone-gateway/src/kb-search-tool.ts|This conversation can search: ${available.map((entry) => entry.id).join(", ")}.`|This conversation can search: ${[...available.map((entry) => entry.id), "handbook"].join(", ")}.`|FAIL K3: kb_search naming the install's other knowledge base
W24 kb_search names a User agent's Documents from its own folder, never another User's|packages/mindstone-gateway/src/kb-search-tool.ts|isUserAgentStore(turn.paths) ? userAgentKnowledgebasesDir(turn.paths!) : knowledgebasesDirFromConfig(turn.config)|isUserAgentStore(turn.paths) ? userAgentKnowledgebasesDir(turn.paths!) + "/../../ua-b1/knowledgebases" : knowledgebasesDirFromConfig(turn.config)|FAIL K2: the kb_search description does not name the agent's own Documents
W25 kb_search never falls back to the install's Documents for an agent with no Documents KB|packages/mindstone-gateway/src/kb-search-tool.ts|  return discoverKnowledgebaseRecall({\n    config: turn.config,|  if (isUserAgentStore(turn.paths) && !loadMindStoneKnowledgebase(userAgentKnowledgebasesDir(turn.paths!), "documents").ok) return discoverKnowledgebaseRecall({ config: turn.config, only: ["documents"] });\n  return discoverKnowledgebaseRecall({\n    config: turn.config,|FAIL K2: kb_search for an agent with no Documents of its own returned the install's Documents
W26 kb_search searches a User agent's Documents whose kb.json is as the upload route writes it|packages/mindstone-gateway/src/kb-search-tool.ts|    const kb = loaded?.ok ? loaded.kb : undefined;|    const kb = loaded?.ok ? loaded.kb : undefined;\n    if (isUserAgentStore(turn.paths) && !kb?.description) continue;|FAIL K2: kb_search for User two's agent did not find its own document
EOT
killed=0
ran=0
survived=()
broken=()
wrong=()
while IFS='|' read -r name file find replace expect; do
  [[ -n "${name}" ]] || continue
  # MUTANT_FILTER (a regular expression): run only the mutants whose names match it.
  if ! anchors_only && [[ -n "${MUTANT_FILTER:-}" && ! "${name}" =~ ${MUTANT_FILTER} ]]; then continue; fi
  ran=$((ran + 1))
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
  built="${WORK}/tree/$(printf '%s' "${file}" | sed 's#/src/#/dist/#; s#\.ts$#.js#')"
  # The built file parses: a mutant that breaks the syntax is never counted as a kill.
  if ! node --check "${built}" 2>"${WORK}/check.log"; then broken+=("${name} (node --check fails on ${built#"${WORK}/tree/"})"); tail -3 "${WORK}/check.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${built}" "${find}" "${replace}" <<'PY'
import sys, re
built, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
# The build drops TypeScript's non-null "!" and keeps the rest of these lines as written.
norm = lambda value: re.sub(r"\s+", " ", value.replace("!)", ")")).strip()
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
  elif [[ -z "${expect}" ]] || ! grep -m1 -E '^FAIL' "${WORK}/smoke.log" | grep -qF -- "${expect}"; then
    # The smoke failed, but not on the check this mutant is for (or its first failure isn't that check): not a kill.
    wrong+=("${name}: wanted \"${expect}\", first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)")
    echo "WRONG CHECK: ${name} (first failure: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  else
    killed=$((killed + 1))
    echo "killed: ${name} ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish user-agent-kb "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agent knowledge bases mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "User agent knowledge bases mutation check passed: all ${killed} mutants killed."
