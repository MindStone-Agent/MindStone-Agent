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
# A mutant of more than one edit in its file separates them with {ALSO}, in the text to find and in its replacement
# alike; each edit's text must be found exactly once. "{NEWFILE}" as the text to find makes the file, which must not
# exist yet, with the replacement as its text.
#
# Every turn reads the knowledge bases knowledgebasesForTurn (turn.ts) decides. W1, W2, W5 to W10, W13, W15, W17, W18,
# W21 and W27 break that decision; W28 the recall reader (load.ts); W3, W4, W14, W16, W19, W20 and W22 to W26 kb_search's
# own reads (kb-search-tool.ts); W11, W12, W43 and W44 add a reader the allowlist doesn't have (R1). W29, W30 and W39
# break the default store's folders (K6); W31 to W33 the readers' refusal of other objects (K10); W46 and W47 their refusal of another store's (K12); W6, W34 and W35 the grants
# (K4b, K5); W36, W37, W40 to W42 and W45 the rule that a User agent's knowledge base reads only files in its own sources/
# (K9), W45 among them; W38 kb_search's call-time read (K11). W13, W15 and W17 keep the
# agent's own Documents and add one more folder beside it with the product's own "kb:" ids (each seeded source has its
# own file name, so nothing is dropped as a copy): only a check that the other folder is never read can catch them.
# X1 to X10 (#766) break the persona knowledge base grant in knowledgebasesForTurn, one guarantee each, each killed by
# its own row (K4a to K4j; X5 and X5b are K4e's two install ids, X5c its builtin row, X4b K4d's entry that names
# another persona). X9 waives the store binding (turn.ts) for an output
# with a persona folder.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
W1 a User agent reads only its own Documents, never the install's|packages/mindstone-core/src/knowledgebase/turn.ts|      dir: documentsKbRoot(config, paths),|      dir: knowledgebasesDirFromConfig(config, paths),|FAIL K1: User one's agent recalled the install's Documents
W2 a User agent never reads another User's agent's Documents in place of its own|packages/mindstone-core/src/knowledgebase/turn.ts|      dir: documentsKbRoot(config, paths),|      dir: documentsKbRoot(config, paths) + "/../../ua-b1/knowledgebases",|FAIL K1: User one's agent recalled another User's Documents
W3 kb_search reads only the agent's own Documents at call time, never the install's|packages/mindstone-gateway/src/kb-search-tool.ts|      const recall = turnRecall(turn, embedder);|      const recall = discoverKnowledgebaseRecall((await import("@mindstone-agent/core")).knowledgebasesForTurn({ config, paths: (await import("@mindstone-agent/core")).defaultAgentPaths(), audience: "owner", components: { globalKnowledgebases: ["documents"] } }), { paths: (await import("@mindstone-agent/core")).defaultAgentPaths(), ...(embedder ? { embedder } : {}) });|FAIL K2: kb_search returned the install's Documents
W4 kb_search names a User agent's KBs from the folder that found them|packages/mindstone-gateway/src/kb-search-tool.ts|    const dir = recall.kbDirOf?.(document.id);{ALSO}  loadMindStoneKnowledgebase,\n|    const dir = knowledgebasesDirFromConfig(undefined);{ALSO}  loadMindStoneKnowledgebase,\n  knowledgebasesDirFromConfig,\n|FAIL K2: the kb_search description names an install knowledge base
W5 no install knowledge base reaches a User store without a grant|packages/mindstone-core/src/knowledgebase/turn.ts|  return made(paths, { store: "user", folders, settings });|  folders.push({ kind: "install", dir: knowledgebasesDirFromConfig(config, paths), noLinks: true, ownFilesOnly: false, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n  return made(paths, { store: "user", folders, settings });|FAIL K3: with an empty grant, a User store reads install knowledge bases
W6 with an empty persona knowledge base grant no persona private KB reaches a User store|packages/mindstone-core/src/knowledgebase/turn.ts|  return made(paths, { store: "user", folders, settings });|  if (components.privateKnowledgebases) folders.push({ kind: "persona_private", dir: components.privateKnowledgebases.dir, noLinks: true, ownFilesOnly: false, idPrefix: `pkb:${components.privateKnowledgebases.personaId}:`, label: "Persona private knowledgebase", titleTag: "Persona KB", searchCommand: "kb_search", personaId: components.privateKnowledgebases.personaId });\n  return made(paths, { store: "user", folders, settings });|FAIL K4b: with an empty persona knowledge base grant and a persona's private KB in its components
W7 the install's Documents is never read through a grant|packages/mindstone-core/src/knowledgebase/turn.ts|.filter((id) => typeof id === "string" && id !== SHARED_DOCUMENTS_KB.id);|.filter((id) => typeof id === "string");|FAIL K5: a grant of handbook and documents reads
W8 a link in the agent's own Documents is never followed|packages/mindstone-core/src/knowledgebase/turn.ts|      only: [SHARED_DOCUMENTS_KB.id],\n      noLinks: true,|      only: [SHARED_DOCUMENTS_KB.id],\n      noLinks: false,|FAIL K7: recall followed a link
W9 the default store's recall keeps a workflow step's list|packages/mindstone-core/src/knowledgebase/turn.ts|      only: list(components.globalKnowledgebases),\n      step: list(components.stepKnowledgebases),|      only: list(components.globalKnowledgebases),|FAIL K6: a workflow step's list no longer narrows
W10 a User store reads no knowledge base for any audience but its owner's|packages/mindstone-core/src/knowledgebase/turn.ts|  if (off {PIPE}{PIPE} audience !== "agent_owner") return made(paths, { store: "user", folders: [], settings });|  if (off) return made(paths, { store: "user", folders: [], settings });|FAIL K8: a User store with the audience owner reads knowledge bases
W11 a turn reader can't read knowledge bases outside the turn's one decision|packages/mindstone-gateway/src/index.ts|            knowledgebases: createKnowledgebaseRecallProvider(turnKnowledgebases, { paths: agentPaths, embedder }),|            knowledgebases: (void knowledgebasesDirFromConfig(input.config), createKnowledgebaseRecallProvider(turnKnowledgebases, { paths: agentPaths, embedder })),|FAIL R1: a KB reader outside the allowlist: packages/mindstone-gateway/src/index.ts knowledgebasesDirFromConfig: 7 reference(s), the list allows 6
W12 a new module can't read knowledge bases unlisted|packages/mindstone-gateway/src/kb-extra.ts|{NEWFILE}|import { discoverMindStoneKnowledgebases } from "@mindstone-agent/core";\n\n/** The knowledge base ids in a folder. */\nexport function knowledgebaseIdsIn(dir: string): string[] {\n  return discoverMindStoneKnowledgebases(dir).map((kb) => kb.id);\n}\n|FAIL R1: a KB reader outside the allowlist: packages/mindstone-gateway/src/kb-extra.ts discoverMindStoneKnowledgebases
W13 another User's Documents never reach a User agent beside its own|packages/mindstone-core/src/knowledgebase/turn.ts|      searchCommand: "kb_search",\n    });\n  }\n  // The install's Documents KB is the Admin's own documents|      searchCommand: "kb_search",\n    });\n    folders.push({ kind: "own_documents", dir: documentsKbRoot(config, paths) + "/../../ua-b1/knowledgebases", only: [SHARED_DOCUMENTS_KB.id], noLinks: true, ownFilesOnly: true, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n  }\n  // The install's Documents KB is the Admin's own documents|FAIL K1: User one's agent recalled another User's Documents
W14 kb_search finds a User agent's own document|packages/mindstone-gateway/src/kb-search-tool.ts|      let documents = recall.documents;|      let documents = turn.knowledgebases.store === "user" ? [] : recall.documents;|FAIL K2: kb_search did not find the agent's own document
W15 the install's Documents never reach a User agent beside its own|packages/mindstone-core/src/knowledgebase/turn.ts|      searchCommand: "kb_search",\n    });\n  }\n  // The install's Documents KB is the Admin's own documents|      searchCommand: "kb_search",\n    });\n    folders.push({ kind: "own_documents", dir: knowledgebasesDirFromConfig(config, paths), only: [SHARED_DOCUMENTS_KB.id], noLinks: true, ownFilesOnly: true, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n  }\n  // The install's Documents KB is the Admin's own documents|FAIL K1: User one's agent recalled the install's Documents
W16 kb_search alone never adds another User's Documents|packages/mindstone-gateway/src/kb-search-tool.ts|      let documents = recall.documents;|      let documents = turn.knowledgebases.store === "user" ? [...recall.documents, ...discoverKnowledgebaseRecall((await import("@mindstone-agent/core")).knowledgebasesForTurn({ config: { ...config, knowledgebases: { ...config?.knowledgebases, dir: turn.knowledgebases.folders[0].dir + "/../../ua-b1/knowledgebases" } }, paths: (await import("@mindstone-agent/core")).defaultAgentPaths(), audience: "owner", components: { globalKnowledgebases: ["documents"] } }), { paths: (await import("@mindstone-agent/core")).defaultAgentPaths() }).documents] : recall.documents;|FAIL K2: kb_search returned another User's Documents
W17 a User agent never reads its owner's other agent's Documents|packages/mindstone-core/src/knowledgebase/turn.ts|      searchCommand: "kb_search",\n    });\n  }\n  // The install's Documents KB is the Admin's own documents|      searchCommand: "kb_search",\n    });\n    folders.push({ kind: "own_documents", dir: documentsKbRoot(config, paths) + "/../../ua-a2/knowledgebases", only: [SHARED_DOCUMENTS_KB.id], noLinks: true, ownFilesOnly: true, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "kb_search" });\n  }\n  // The install's Documents KB is the Admin's own documents|FAIL K1: User one's agent recalled its owner's other agent's Documents
W18 an agent with no Documents of its own never falls back to the install's|packages/mindstone-core/src/knowledgebase/turn.ts|      dir: documentsKbRoot(config, paths),{ALSO}import { knowledgebasesDirFromConfig } from "./load.js";|      dir: discoverMindStoneKnowledgebases(documentsKbRoot(config, paths)).some((kb) => kb.id === SHARED_DOCUMENTS_KB.id) ? documentsKbRoot(config, paths) : knowledgebasesDirFromConfig(config, paths),{ALSO}import { discoverMindStoneKnowledgebases, knowledgebasesDirFromConfig } from "./load.js";|FAIL K1: an agent with no Documents of its own recalled the install's Documents
W19 kb_search finds a User agent's document by its text, not only its title|packages/mindstone-gateway/src/kb-search-tool.ts|        hits.push(hit);|        if (turn.knowledgebases.store !== "user" {PIPE}{PIPE} String(hit.title ?? "").toLowerCase().includes(query.toLowerCase())) hits.push(hit);|FAIL K2: kb_search did not find the agent's own document
W20 kb_search searches a User agent's own Documents by its id|packages/mindstone-gateway/src/kb-search-tool.ts|        documents = documents.filter((document) => document.metadata?.kbId === kb);|        documents = documents.filter((document) => document.metadata?.kbId === kb && !(turn.knowledgebases.store === "user" && kb === "documents"));|FAIL K2: kb_search with kb documents did not find the agent's own document
W21 the default store's recall keeps a persona's KB list|packages/mindstone-core/src/knowledgebase/turn.ts|      only: list(components.globalKnowledgebases),\n      step: list(components.stepKnowledgebases),|      step: list(components.stepKnowledgebases),|FAIL K6: the data dir's folder, a persona's KB list
W22 kb_search alone never falls back to the install's Documents when the agent's own gives nothing|packages/mindstone-gateway/src/kb-search-tool.ts|  return discoverKnowledgebaseRecall(turn.knowledgebases, { paths: turn.paths, ...(embedder ? { embedder } : {}) });{ALSO}  loadMindStoneKnowledgebase,\n|  const own = discoverKnowledgebaseRecall(turn.knowledgebases, { paths: turn.paths, ...(embedder ? { embedder } : {}) });\n  if (turn.knowledgebases.store === "user" && own.documents.length === 0) return discoverKnowledgebaseRecall(knowledgebasesForTurn({ config: turn.config, paths: defaultAgentPaths(), audience: "owner", components: { globalKnowledgebases: ["documents"] } }), { paths: defaultAgentPaths() });\n  return own;{ALSO}  loadMindStoneKnowledgebase,\n  knowledgebasesForTurn,\n  defaultAgentPaths,\n|FAIL K7: kb_search read an install knowledge base
W23 kb_search refusing a KB never lists the install's other knowledge bases to a User agent|packages/mindstone-gateway/src/kb-search-tool.ts|This conversation can search: ${available.map((entry) => entry.id).join(", ")}.`|This conversation can search: ${[...available.map((entry) => entry.id), "handbook"].join(", ")}.`|FAIL K3: kb_search naming the install's other knowledge base
W24 kb_search names a User agent's Documents from its own folder, never another User's|packages/mindstone-gateway/src/kb-search-tool.ts|    const dir = recall.kbDirOf?.(document.id);|    const dir = (recall.kbDirOf?.(document.id) ?? "") + ((recall.kbDirOf?.(document.id) ?? "").includes("/agents/") ? "/../../ua-b1/knowledgebases" : "");|FAIL K2: the kb_search description does not name the agent's own Documents
W25 kb_search never falls back to the install's Documents for an agent with no Documents KB|packages/mindstone-gateway/src/kb-search-tool.ts|  return discoverKnowledgebaseRecall(turn.knowledgebases, { paths: turn.paths, ...(embedder ? { embedder } : {}) });{ALSO}  loadMindStoneKnowledgebase,\n|  if (turn.knowledgebases.store === "user" && !turn.knowledgebases.folders.some((folder) => loadMindStoneKnowledgebase(folder.dir, "documents").ok)) return discoverKnowledgebaseRecall(knowledgebasesForTurn({ config: turn.config, paths: defaultAgentPaths(), audience: "owner", components: { globalKnowledgebases: ["documents"] } }), { paths: defaultAgentPaths() });\n  return discoverKnowledgebaseRecall(turn.knowledgebases, { paths: turn.paths, ...(embedder ? { embedder } : {}) });{ALSO}  loadMindStoneKnowledgebase,\n  knowledgebasesForTurn,\n  defaultAgentPaths,\n|FAIL K2: kb_search for an agent with no Documents of its own returned the install's Documents
W26 kb_search searches a User agent's Documents whose kb.json is as the upload route writes it|packages/mindstone-gateway/src/kb-search-tool.ts|    const kb = loaded?.ok ? loaded.kb : undefined;|    const kb = loaded?.ok ? loaded.kb : undefined;\n    if ((dir ?? "").includes("/agents/") && !kb?.description) continue;|FAIL K2: kb_search for User two's agent did not find its own document
W27 a User agent's Documents reads only its own files, never a folder or URL source its kb.json names|packages/mindstone-core/src/knowledgebase/turn.ts|      only: [SHARED_DOCUMENTS_KB.id],\n      noLinks: true,\n      ownFilesOnly: true,|      only: [SHARED_DOCUMENTS_KB.id],\n      noLinks: true,\n      ownFilesOnly: false,|FAIL K9: the agent's own Documents recalled a folder source its kb.json names
W28 the recall reader leaves out entries of folder and URL sources where the turn says so|packages/mindstone-core/src/knowledgebase/load.ts|(externalSourceEntry(entry) {PIPE}{PIPE} !ownSourceFile(loaded.kb.sourcesDir, entry, own))|!ownSourceFile(loaded.kb.sourcesDir, entry, own)|FAIL K9: the agent's own Documents recalled an entry named as a URL source
W29 the default store reads a KB with a link in it as before|packages/mindstone-core/src/knowledgebase/turn.ts|      noLinks: false,|      noLinks: true,|FAIL K6: the data dir's folder: the default store's recall documents are not the ones its folders hold
W30 the default store reads folder and URL sources and linked source files as before|packages/mindstone-core/src/knowledgebase/turn.ts|      noLinks: false,\n      ownFilesOnly: false,|      noLinks: false,\n      ownFilesOnly: true,|FAIL K6: the data dir's folder: the default store's recall documents are not the ones its folders hold
W31 the readers refuse knowledge bases knowledgebasesForTurn did not make|packages/mindstone-core/src/knowledgebase/load.ts|  if (!madeByKnowledgebasesForTurn(sources)) throw new TypeError("knowledge bases not decided by knowledgebasesForTurn are refused");\n||FAIL K10: discoverKnowledgebaseRecall read a spread copy with the install folder added
W32 a turn that widens its knowledge bases with a spread copy is refused at the reader|packages/mindstone-gateway/src/index.ts|            knowledgebases: createKnowledgebaseRecallProvider(turnKnowledgebases, { paths: agentPaths, embedder }),|            knowledgebases: createKnowledgebaseRecallProvider(capabilities ? { ...turnKnowledgebases, folders: [...turnKnowledgebases.folders, { ...turnKnowledgebases.folders[0], dir: turnKnowledgebases.folders[0].dir + "/../../../knowledgebases" }] } : turnKnowledgebases, { paths: agentPaths, embedder }),|FAIL K1: control: the turn was not answered: 500 (a KB reader refused knowledge bases knowledgebasesForTurn did not make)
W33 the output of knowledgebasesForTurn is frozen through its lists|packages/mindstone-core/src/knowledgebase/turn.ts|    ...(folder.only ? { only: Object.freeze([...folder.only]) } : {}),|    ...(folder.only ? { only: [...folder.only] } : {}),|FAIL K10: the output of knowledgebasesForTurn could be changed in place: a KB id pushed into its own Documents list
W34 with no grant given no persona private KB reaches a User store|packages/mindstone-core/src/knowledgebase/turn.ts|  return made(paths, { store: "user", folders, settings });|  if (!grants && components.privateKnowledgebases) folders.push({ kind: "persona_private", dir: components.privateKnowledgebases.dir, noLinks: true, ownFilesOnly: false, idPrefix: `pkb:${components.privateKnowledgebases.personaId}:`, label: "Persona private knowledgebase", titleTag: "Persona KB", searchCommand: "kb_search", personaId: components.privateKnowledgebases.personaId });\n  return made(paths, { store: "user", folders, settings });|FAIL K4b: with no grant given and a persona's private KB in its components
W35 a granted install KB is read with links refused|packages/mindstone-core/src/knowledgebase/turn.ts|      only: granted,\n      noLinks: true,|      only: granted,\n      noLinks: false,|FAIL K5: a granted install knowledge base whose index.json is a link was read
W36 an entry named as a folder or URL source is left out without an origin|packages/mindstone-core/src/knowledgebase/load.ts|  return entry.origin !== undefined {PIPE}{PIPE} /^(folder{PIPE}url):/.test(entry.sourcePath);|  return entry.origin !== undefined;|FAIL K9: the agent's own Documents recalled an entry named as a URL source
W37 an entry with an origin is left out without a source prefix|packages/mindstone-core/src/knowledgebase/load.ts|  return entry.origin !== undefined {PIPE}{PIPE} /^(folder{PIPE}url):/.test(entry.sourcePath);|  return /^(folder{PIPE}url):/.test(entry.sourcePath);|FAIL K9: the agent's own Documents recalled an entry with an origin
W38 kb_search reads the turn's folders again at call time|packages/mindstone-gateway/src/kb-search-tool.ts|      const recall = turnRecall(turn, embedder);|      const recall = offered;|FAIL K11: kb_search at call time did not find a document added
W39 the default store's step ids are matched against the install folder|packages/mindstone-core/src/knowledgebase/turn.ts|    return made(paths, { store: "default", folders, installDir, settings });|    return made(paths, { store: "default", folders, settings });|FAIL K6: the data dir's folder: the step ids are matched against
W40 a User agent's Documents reads only source files of its own|packages/mindstone-core/src/knowledgebase/load.ts|(externalSourceEntry(entry) {PIPE}{PIPE} !ownSourceFile(loaded.kb.sourcesDir, entry, own))|externalSourceEntry(entry)|FAIL K9: the agent's own Documents recalled a source file that is a link to the host
W41 a source file that is a link is not its own, even inside its sources folder|packages/mindstone-core/src/knowledgebase/load.ts|      const stats = lstatSync(path);\n      own = stats.isFile() && !stats.isSymbolicLink();|      const stats = statSync(path);\n      own = stats.isFile();|FAIL K9: the agent's own Documents recalled a source file that is a link inside its own sources folder
W42 a source file under a linked folder is not its own|packages/mindstone-core/src/knowledgebase/load.ts|      if (own) own = realpathSync.native(path).startsWith(realpathSync.native(sourcesDir) + sep);\n||FAIL K9: the agent's own Documents recalled a source file under a folder that is a link to the host
W43 a new module can't read knowledge bases unlisted through a namespace import|packages/mindstone-gateway/src/kb-namespace.ts|{NEWFILE}|import * as core from "@mindstone-agent/core";\n\n/** The knowledge base ids in a folder. */\nexport function knowledgebaseIdsIn(dir: string): string[] {\n  return core.discoverMindStoneKnowledgebases(dir).map((kb) => kb.id);\n}\n|FAIL R1: a KB reader outside the allowlist: packages/mindstone-gateway/src/kb-namespace.ts discoverMindStoneKnowledgebases
W44 kb_search can't decide its knowledge bases again unlisted|packages/mindstone-gateway/src/kb-search-tool.ts|      const recall = turnRecall(turn, embedder);|      const recall = turn.knowledgebases.store === "user" ? discoverKnowledgebaseRecall((await import("@mindstone-agent/core")).knowledgebasesForTurn({ config: turn.config, paths: (await import("@mindstone-agent/core")).agentPathsOf(turn.paths), audience: turn.audience, components: {}, grants: { documents: true, available: [], personaKnowledgebases: [] } }), { paths: turn.paths, ...(embedder ? { embedder } : {}) }) : turnRecall(turn, embedder);|FAIL R1: a KB reader outside the allowlist: packages/mindstone-gateway/src/kb-search-tool.ts knowledgebasesForTurn
W45 a source file in a folder beside sources whose name starts with sources is not its own|packages/mindstone-core/src/knowledgebase/load.ts|startsWith(realpathSync.native(sourcesDir) + sep)|startsWith(realpathSync.native(sourcesDir))|FAIL K9: the agent's own Documents recalled a source file in a folder beside sources whose name starts with sources
W46 a reader refuses knowledge bases decided for another agent store|packages/mindstone-core/src/knowledgebase/load.ts|  if (!knowledgebasesMadeForStore(sources, options.paths)) throw new TypeError("knowledge bases decided for another agent store are refused");\n||FAIL K12: discoverKnowledgebaseRecall read the knowledge bases of ua-a1 in the turn of ua-b1
W47 a store is matched by its whole agent root, not its folder name|packages/mindstone-core/src/knowledgebase/turn.ts|  return madeHere.get(value) === agentPathsOf(paths).agentRoot;|  return (madeHere.get(value) ?? "").split("/").pop() === agentPathsOf(paths).agentRoot.split("/").pop();|FAIL K12: discoverKnowledgebaseRecall read the knowledge bases of ua-a1 in a store in another folder named ua-a1
X1 a filled persona knowledge base grant reaches the answering persona's granted KB|packages/mindstone-core/src/knowledgebase/turn.ts|  folders.push(...grantedPersonaFolder(config, paths, components, grants?.personaKnowledgebases));|  void grantedPersonaFolder;|FAIL K4a: control: a filled persona knowledge base grant is not read
X2 an empty persona knowledge base intersection adds no folder|packages/mindstone-core/src/knowledgebase/turn.ts|  if (ids.length === 0) return [];\n  return [{\n    kind: "persona_private",|  return [{\n    kind: "persona_private",|FAIL K4b: with an empty persona knowledge base grant and a persona's private KB in its components, a User store has a persona folder
X3 a partial persona knowledge base grant reads only the KBs it names|packages/mindstone-core/src/knowledgebase/turn.ts|    only: ids,|    only: undefined,|FAIL K4c: a partial grant read house-extra
X4 a persona knowledge base grant reaches only the persona answering the turn|packages/mindstone-core/src/knowledgebase/turn.ts|  const personaId = components.loadFailed ? undefined : components.personaId;|  const personaId = components.loadFailed ? undefined : (grants?.[0]?.persona ?? components.personaId);|FAIL K4d: a grant for yard while house answers read a persona knowledge base
X4b a grant's entries are filtered by the persona they name|packages/mindstone-core/src/knowledgebase/turn.ts|    .filter((entry) => entry?.persona === personaId)\n|    .filter((entry) => entry !== null && typeof entry === "object")\n|FAIL K4d: an entry naming yard that carries house's install ids
X5 a persona knowledge base grant is bound to the persona's install id|packages/mindstone-core/src/knowledgebase/turn.ts|    .filter((entry) => installIdMatches(personaDir, entry.personaInstallId))|    .filter((entry) => typeof entry.personaInstallId === "string")|FAIL K4e: a persona recreated under the same id (a new install id) is still granted
X5b a persona knowledge base grant is bound to the knowledge base's install id|packages/mindstone-core/src/knowledgebase/turn.ts|installIdMatches(join(kbRoot, entry.kb), entry.kbInstallId))|typeof entry.kbInstallId === "string")|FAIL K4e: a knowledge base recreated under the same id (a new install id) is still granted
X5c the install id reader never accepts builtin from a file|packages/mindstone-core/src/paths/install-id.ts|const INSTALL_ID = /^[A-Za-z0-9_-]{8,128}$/;{ALSO}INSTALL_ID.test(id) && id !== "builtin" ? id|const INSTALL_ID = /^[A-Za-z0-9_-]{7,128}$/;{ALSO}INSTALL_ID.test(id) ? id|FAIL K4e: a knowledge base whose install id file says builtin
X6 a granted persona knowledge base is read with links refused|packages/mindstone-core/src/knowledgebase/turn.ts|    noLinks: true,\n    ownFilesOnly: true,\n    idPrefix: `pkb:${personaId}:`,|    noLinks: false,\n    ownFilesOnly: true,\n    idPrefix: `pkb:${personaId}:`,|FAIL K4f: a persona knowledge base whose index.json is a link was read
X7 a granted persona knowledge base reads only its own source files|packages/mindstone-core/src/knowledgebase/turn.ts|    noLinks: true,\n    ownFilesOnly: true,\n    idPrefix: `pkb:${personaId}:`,|    noLinks: true,\n    ownFilesOnly: false,\n    idPrefix: `pkb:${personaId}:`,|FAIL K4g: a folder source of a persona knowledge base was read
X8 the persona folder is worked out by the sink, never taken from the turn's components|packages/mindstone-core/src/knowledgebase/turn.ts|    dir: kbRoot,|    dir: components.privateKnowledgebases?.dir ?? kbRoot,|FAIL K4h: a grant naming documents, with the components pointing at the install's knowledge bases folder, read the install's Documents
X9 a User agent's knowledge bases with a persona folder are still read only for their own store|packages/mindstone-core/src/knowledgebase/turn.ts|  return madeHere.get(value) === agentPathsOf(paths).agentRoot;|  return madeHere.get(value) === agentPathsOf(paths).agentRoot {PIPE}{PIPE} value.folders.some((folder) => folder.kind === "persona_private");|FAIL K4i: discoverKnowledgebaseRecall read User one's agent's knowledge bases, with a persona folder, in the turn of ua-b1
X10 an entry naming a persona the install can't load grants nothing|packages/mindstone-core/src/knowledgebase/turn.ts|  if (!loadMindStonePersona(personasDir, personaId).ok) return [];\n||FAIL K4j: an entry for a persona the install can't load (no PERSONA.md) read its knowledge base
EOT
# The files {NEWFILE} mutants make, from the list itself: each is removed before every mutant and at the end.
NEW_FILES=()
while IFS='|' read -r _ new_file new_find _; do
  [[ "${new_find}" == "{NEWFILE}" ]] && NEW_FILES+=("${new_file}")
done <<<"${MUTANTS}"
remove_new_files() {
  local new_file
  for new_file in ${NEW_FILES[@]+"${NEW_FILES[@]}"}; do rm -f "${WORK}/tree/${new_file}"; done
}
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
  # Every file a mutant adds is removed: the rsync above puts back changed files, never removes added ones.
  remove_new_files
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import os, sys
path = sys.argv[1]
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
if sys.argv[2] == "{NEWFILE}":
    if os.path.exists(path):
        sys.exit(f"{path} exists already")
    open(path, "w").write(unescape(sys.argv[3]))
    sys.exit(0)
finds, replaces = sys.argv[2].split("{ALSO}"), sys.argv[3].split("{ALSO}")
if len(finds) != len(replaces):
    sys.exit(f"{len(finds)} texts to find and {len(replaces)} replacements")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  built="${WORK}/tree/$(printf '%s' "${file}" | sed 's#/src/#/dist/#; s#\.ts$#.js#')"
  # The built file parses: a mutant that breaks the syntax is never counted as a kill.
  if ! node --check "${built}" 2>"${WORK}/check.log"; then broken+=("${name} (node --check fails on ${built#"${WORK}/tree/"})"); tail -3 "${WORK}/check.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${built}" "${find}" "${replace}" <<'PY'
import os, sys, re
built = sys.argv[1]
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
# A new file: its build is there (its text is TypeScript, not what the build writes).
if sys.argv[2] == "{NEWFILE}":
    sys.exit(0 if os.path.exists(built) else f"{built} was not built")
# The build drops TypeScript's non-null "!" and keeps the rest of these lines as written.
norm = lambda value: re.sub(r"\s+", " ", value.replace("!)", ")")).strip()
text = norm(open(built).read())
for find, replace in zip(map(unescape, sys.argv[2].split("{ALSO}")), map(unescape, sys.argv[3].split("{ALSO}"))):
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
remove_new_files
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agent knowledge bases mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "User agent knowledge bases mutation check passed: all ${killed} mutants killed."
