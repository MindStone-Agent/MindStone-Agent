#!/usr/bin/env bash
# Mutation check for the re-embed of User agents' own Documents knowledge bases (#767): each guarantee
# scripts/smoke-user-agent-kb-reembed.sh checks is broken in a copy of the tree, the copy is built, and the smoke must fail
# on the check named for that mutant (its first FAIL line must contain the mutant's expected text). A mutant that leaves
# the smoke green, or that fails some other check first, fails this check. Every mutant must build, and every file it
# changes must pass node --check once built: a mutant that doesn't compile or parse is a failure of this check, never a
# kill. The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor.
# Binds the smoke's ports (base+163 and base+164), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb-reembed-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== User agent knowledge base re-embed mutation check =="

anchors_only || bash -n scripts/smoke-user-agent-kb-reembed.sh || { echo "the smoke itself does not parse (bash -n)"; exit 1; }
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-user-agent-kb-reembed.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^User agent knowledge base re-embed smoke test passed.$" "${WORK}/smoke.log"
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
# Mutants by guarantee: V1 to V3 and A3 the re-embed's reach (every User store, whatever the install's Auto Recall,
# from a User agent's own chat its own store's job only); V4 to V7 and V14 a store bound to its own folder, links, the
# containment check and the in-flight key; V8 and V9 the Admin's retry; V10 and V11 the doctor; V12, V13 and A5 the
# entries a User turn may read (#530's rule); V15 to V17 removal, the switch, a store that can't be read; V18 a store job
# that found its store not listed leaves no pause; A7 no agent id where the Admin reads; V19, V20 and V25 a store that
# can't be read (the log line, the doctor, its sources folder); V21 the install's pause and its Auto Recall; V22 the
# agent's own folder; V23 and V24 no agent id on a failure's log and audit lines; V26 and V27 one job per scope (another
# scope's job queued or running doesn't stop one being queued); V28 to V30 and V33 the cap on jobs at once, the queue
# behind it, one job per scope at a time; V31 and V34 a queued job's checks when it starts (the config, its store's
# listing); V32 a job that fails frees its slot; V35 to V38 a running job's check before each batch (the embedder's whole
# destination, Users' agents and its store's listing, the check itself, no pause after a stop); V39 the install's job's
# check before each batch (its Auto Recall and knowledge base recall).
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
V1 a re-embed covers every User agent's own Documents (no User store skipped)|packages/mindstone-gateway/src/index.ts|    for (const target of stores) {|    for (const target of stores.slice(0, 0)) {|FAIL U2: User two's agent's Documents was not embedded again after its own chat
V2 User stores are embedded again whatever the install's Auto Recall says|packages/mindstone-gateway/src/index.ts|    if (config?.knowledgebases?.recall?.enabled === false) return;|    if (config?.knowledgebases?.recall?.enabled === false {PIPE}{PIPE} !isAutoRecallEnabled(config)) return;|FAIL U5: Beacon's Documents (Ranked Recall off) was not embedded again by owners' chats with the install's Auto Recall off
V3 a User agent's own chat starts a re-embed of its store|packages/mindstone-gateway/src/index.ts|    else if (input.audience === "agent_owner" && isUserAgentStore(agentPaths)) queueKnowledgebaseReembed(input.config, agentPaths);\n||FAIL U2: User two's agent's Documents was not embedded again after its own chat
V4 a User store's vectors are written into its own store only|packages/mindstone-core/src/knowledgebase/load.ts|          kbDir: loaded.kb.dir,\n          kbId: summary.id,\n          entries,|          kbDir: store ? join(store.dir, "..", "..", "ua-a1", "knowledgebases", summary.id) : loaded.kb.dir,\n          kbId: summary.id,\n          entries,|FAIL U2: a User agent's own chat changed another store's knowledge base files: ua-a1
V5 a User agent's target is read only in its own folder|packages/mindstone-core/src/knowledgebase/load.ts|(!madeByUserAgentKnowledgebaseTargets(store) {PIPE}{PIPE} store.dir !== dir)|!madeByUserAgentKnowledgebaseTargets(store)|FAIL U8: the re-embed took another store's folder with a User agent's target
V5b only a target userAgentKnowledgebaseTargets made is read|packages/mindstone-core/src/knowledgebase/load.ts|(!madeByUserAgentKnowledgebaseTargets(store) {PIPE}{PIPE} store.dir !== dir)|store.dir !== dir|FAIL U8: the re-embed took a User agent's target it didn't make
V6 a link in a User agent's knowledge base is never followed|packages/mindstone-core/src/knowledgebase/load.ts|    const noLinks = store ? store.noLinks : personaId !== undefined;|    const noLinks = store ? false : personaId !== undefined;|FAIL U5: Cinder's knowledge base, with a link in it, was embedded again
V7 a User store's folder is checked to be inside its agent's folder before it is read|packages/mindstone-core/src/knowledgebase/load.ts|    if (store && !userAgentStoreHolds(store)) continue;\n{ALSO}      if (store && !userAgentStoreHolds(store, summary.id)) continue;\n|{ALSO}|FAIL U8: the re-embed followed a link swapped in for a User agent's knowledge bases folder
V8 the Admin's retry covers User agents' knowledge bases|packages/mindstone-gateway/src/index.ts|    for (const target of userAgentKnowledgebaseTargets(gateConfig.config, { paths }).targets) {|    for (const target of userAgentKnowledgebaseTargets(gateConfig.config, { paths }).targets.slice(0, 0)) {|FAIL U9: the Admin's retry reset no User agent's knowledge base
V9 the Admin's retry clears each store's own state|packages/mindstone-gateway/src/index.ts|      const outcome = resetUserAgentKnowledgebaseReembed(target);|      const outcome = resetUserAgentKnowledgebaseReembed(userAgentKnowledgebaseTargets(gateConfig.config, { paths }).targets[0] ?? target);|FAIL U9: the Admin's retry left the given-up state of Beacon's knowledge base
V10 the doctor counts User stores waiting to be embedded again|packages/mindstone-core/src/knowledgebase/load.ts|  return reembedState(loaded.kb.dir, spec, store.noLinks)?.gaveUp ? "gaveUp" : "waiting";|  return reembedState(loaded.kb.dir, spec, store.noLinks)?.gaveUp ? "gaveUp" : "current";|FAIL U1: the doctor does not count the five User stores waiting
V11 the doctor names no User agent|packages/mindstone-core/src/doctor/doctor.ts|        `User agents' Documents knowledge bases: ${counts.listed} agent(s) listed; {ALSO}import { KB_REEMBED_LIMITS, USER_AGENT_KB_DOCTOR_LIMIT, discoverMindStoneKnowledgebases, knowledgebasesDirFromConfig, userAgentKnowledgebaseVectorCounts } from|        `User agents' Documents knowledge bases (${userAgentKnowledgebaseTargets(config, { paths }).targets.map((target) => target.storeKey).join(", ")}): ${counts.listed} agent(s) listed; {ALSO}import { KB_REEMBED_LIMITS, USER_AGENT_KB_DOCTOR_LIMIT, discoverMindStoneKnowledgebases, knowledgebasesDirFromConfig, userAgentKnowledgebaseTargets, userAgentKnowledgebaseVectorCounts } from|FAIL U1: the doctor's answer names a User agent's id
V12 only the entries a User turn may read are embedded|packages/mindstone-core/src/knowledgebase/load.ts|      const entries = store ? turnReadableEntries(loaded.kb, read.index.entries, { ownFilesOnly: store.ownFilesOnly }) : read.index.entries;|      const entries = read.index.entries;|FAIL U6: the re-embed sent a folder source's text
V13 a source file that is a link is never embedded for a User agent|packages/mindstone-core/src/knowledgebase/load.ts|    if (options.ownFilesOnly && (externalSourceEntry(entry) {PIPE}{PIPE} !ownSourceFile(kb.sourcesDir, entry, own))) return false;|    if (options.ownFilesOnly && externalSourceEntry(entry)) return false;|FAIL U6: the re-embed sent a source file's that is a link
V14 a User store's re-embed holds its own in-flight key, never the install's|packages/mindstone-gateway/src/index.ts|    claim: ({ kbId }) => (PRIVATE_KB_INGESTS.has(userAgentKbJobKey(target.storeKey, kbId)) ? undefined : () => undefined),|    claim: ({ kbId }) => (PRIVATE_KB_INGESTS.has(sharedKbKey(kbId)) ? undefined : () => undefined),|FAIL U3: a User store's re-embed was held back while the install's Documents was being indexed
V15 a removal marked mid-run stops the run (its removal check, and the listing check, which no longer lists it)|packages/mindstone-gateway/src/index.ts|      if (!storeLive(target.paths)) throw new KbReembedStoreGone();\n{ALSO}\n        {PIPE}{PIPE} (job.agentId !== undefined && !userAgentKnowledgebaseTargets(current, { paths, agentId: job.agentId }).targets.some((listed) => listed.storeKey === job.agentId))|{ALSO}|FAIL U4: the re-embed went on writing into a removed agent's store
V16 with Users' agents off no User store is embedded again|packages/mindstone-core/src/knowledgebase/turn.ts|  if (!multiUserEnabled(config)) return { targets: [], listed: 0, refused: 0 };\n{ALSO}    const resolved = tryPathsForAgent(agent.id, { config, paths: install });|{ALSO}    const resolved = tryPathsForAgent(agent.id, { config: { ...config, multiUser: { ...config?.multiUser, enabled: true } }, paths: install });|FAIL U10: with Users' agents off an owner's chat changed User stores
V17 a User store that can't be read is caught in its own job and counted, so its error (which names its path) is never logged|packages/mindstone-gateway/src/index.ts|      try {\n        store = await reembedUserAgentStore(target, embedder, now, jobChecks);\n      } catch {\n        unreadable += 1;\n        continue;\n      }|      store = await reembedUserAgentStore(target, embedder, now, jobChecks);|FAIL U14: a gateway log or audit line names a User agent's id or a path
V18 a store job that found its store not listed sets no pause: Users' agents turned on again, the next owner's chat embeds the store again|packages/mindstone-gateway/src/index.ts| && (job.agentId === undefined {PIPE}{PIPE} stores.length > 0)) {|) {|FAIL P3: Users' agents turned on again, the first owner's chat waited out a pause instead of embedding these stores again
A3 a User agent's own chat starts its own store's job only, never another store's|packages/mindstone-gateway/src/index.ts|        scheduleKbReembed({ scope: userAgentKbReembedScope(ownStore.agentId), agentId: ownStore.agentId });|        for (const target of userAgentKnowledgebaseTargets(config, { paths: runtimePathsFromEnv() }).targets) scheduleKbReembed({ scope: userAgentKbReembedScope(target.storeKey), agentId: target.storeKey });|FAIL U2: a User agent's own chat changed another store's knowledge base files
A5 the re-embed applies a User turn's own-files rule, not only the removed-document rule|packages/mindstone-core/src/knowledgebase/load.ts|      const entries = store ? turnReadableEntries(loaded.kb, read.index.entries, { ownFilesOnly: store.ownFilesOnly }) : read.index.entries;|      const entries = store ? turnReadableEntries(loaded.kb, read.index.entries, { ownFilesOnly: false }) : read.index.entries;|FAIL U6: the re-embed sent a folder source's text
A7 the gateway log names no User agent for its knowledge base|packages/mindstone-gateway/src/index.ts|      if (done.vectors.state === "ready") console.info(`[mindstone] a User agent's Documents knowledge base embedded again for ${spec}`);|      if (done.vectors.state === "ready") console.info(`[mindstone] a User agent's Documents knowledge base embedded again for ${spec} (${done.storeKey})`);|FAIL U14: a gateway log or audit line names a User agent's id or a path
V19 a store that can't be read is logged as a count, never its path|packages/mindstone-gateway/src/index.ts|      } catch {\n        unreadable += 1;|      } catch (error) {\n        console.warn(`[mindstone] a User agent's Documents knowledge base couldn't be read: ${error instanceof Error ? error.message : String(error)}`);\n        unreadable += 1;|FAIL U14: a gateway log or audit line names a User agent's id or a path
V20 the doctor counts a KB folder it can't list as one that can't be read|packages/mindstone-core/src/knowledgebase/load.ts|    lstatSync(join(store.dir, kbId));\n  } catch (error) {\n    if ((error as NodeJS.ErrnoException).code !== "ENOENT") return "unreadable";\n|    lstatSync(join(store.dir, kbId));\n  } catch (error) {\n    void error;\n|FAIL U14: the doctor does not count Beacon's store
V21 turning the install's Auto Recall on ends the install's pause|packages/mindstone-gateway/src/index.ts|JSON.stringify([isAutoRecallEnabled(config)])|JSON.stringify([])|FAIL U7: the install's garage KB was not embedded again after an owner's chat
V22 a User agent's own folder is still its own, not a link, when its store is read|packages/mindstone-core/src/knowledgebase/load.ts|    if (root !== join(realpathSync.native(join(store.paths.dataDir, "agents")), store.storeKey)) return false;\n||FAIL U15: a link swapped in for a User agent's folder after the stores were listed let its re-embed or reset change another store's files
V23 a User store's failure log line names no agent|packages/mindstone-gateway/src/index.ts|(word match meanwhile; retried later): ${done.vectors.reason}`);\n    } else if (done) {|(word match meanwhile; retried later): ${done.vectors.reason} (${done.storeKey})`);\n    } else if (done) {|FAIL U11: a User agent's id where the Admin reads it: a gateway log line
V24 a User store's failure audit entry names no agent|packages/mindstone-gateway/src/index.ts|        scope: "user_agent",\n        knowledgebase: done.kbId,|        scope: "user_agent",\n        ...(done.vectors.state === "missing" ? { agent: done.storeKey } : {}),\n        knowledgebase: done.kbId,|FAIL U11: a User agent's id where the Admin reads it: an audit line
V25 the doctor counts a store whose sources folder it can't list as one that can't be read|packages/mindstone-core/src/knowledgebase/load.ts|  try {\n    readdirSync(join(loaded.kb.dir, "sources"));\n  } catch (error) {\n    if ((error as NodeJS.ErrnoException).code !== "ENOENT") return "unreadable";\n  }\n||FAIL U22: the doctor does not count a store whose sources folder can't be listed as one that can't be read
V26 one job per scope: a job running in one scope never stops another scope's job being queued (no running flag shared across scopes)|packages/mindstone-gateway/src/index.ts|  if (kbReembedScheduled.has(job.scope)) return;|  if (kbReembedJobsRunning > 0 {PIPE}{PIPE} kbReembedScheduled.has(job.scope)) return;|FAIL U19: an owner's chat that ended while a User agent's own job ran did not embed the install's knowledge bases again
V27 an owner's chat starts every listed User store's job, whatever other store's job is queued or running|packages/mindstone-gateway/src/index.ts|        for (const target of userAgentKnowledgebaseTargets(config, { paths: runtimePathsFromEnv() }).targets) {|        for (const target of [...kbReembedScheduled].some((scope) => scope !== KB_REEMBED_INSTALL_SCOPE) ? [] : userAgentKnowledgebaseTargets(config, { paths: runtimePathsFromEnv() }).targets) {|FAIL U20: an owner's chat that ended while a User agent's own job ran did not embed the other User stores again
V28 at most KB_REEMBED_MAX_JOBS jobs run at once|packages/mindstone-gateway/src/index.ts|  while (kbReembedJobsRunning < KB_REEMBED_MAX_JOBS) {|  for (;;) {|FAIL U17: more than two re-embed jobs were in flight at once
V29 a queued job starts when a slot frees, never dropped|packages/mindstone-gateway/src/index.ts|        kbReembedScheduled.delete(job.scope);\n        pumpKbReembedJobs();|        kbReembedScheduled.delete(job.scope);|FAIL U16: a queued job never ran
V30 a scope whose job is queued or running is not queued again|packages/mindstone-gateway/src/index.ts|  if (kbReembedScheduled.has(job.scope)) return;\n  kbReembedScheduled.add(job.scope);|  kbReembedScheduled.add(job.scope);|FAIL U18: a second owner's chat queued a second job for a scope already queued or running
V31 a queued job reads the config as it is when the job starts, not as it was when the job was queued (and its check before each batch, which would stop it)|packages/mindstone-gateway/src/index.ts|  kbReembedScheduled.add(job.scope);\n  kbReembedQueue.push(job);{ALSO}    const config = loadGatewayConfig().config;\n{ALSO}        JSON.stringify(resolveMemoryEmbeddingProviderConfig(current) ?? null) !== embedderAtStart\n        {PIPE}{PIPE} (job.agentId|  kbReembedScheduled.add(job.scope);\n  kbReembedQueue.push(Object.assign(job, { queuedConfig: loadGatewayConfig().config }));{ALSO}    const config = Reflect.get(job, "queuedConfig");\n{ALSO}        embedderAtStart === ""\n        {PIPE}{PIPE} (job.agentId|FAIL P1: a job queued before the embedder changed and started after it sent its store's text with the old model
V32 a job that fails frees its slot and its scope|packages/mindstone-gateway/src/index.ts|    runKbReembedJob(job)\n      .catch((error: unknown) => {\n        console.warn(`[mindstone] knowledge base re-embed failed: ${error instanceof Error ? error.message : String(error)}`);\n      })\n      .finally(() => {{ALSO}        pumpKbReembedJobs();\n      });\n  }\n}|    runKbReembedJob(job)\n      .then(() => {{ALSO}        pumpKbReembedJobs();\n      })\n      .catch((error) => {\n        console.warn(`[mindstone] knowledge base re-embed failed: ${error instanceof Error ? error.message : String(error)}`);\n      });\n  }\n}|FAIL U23: after two jobs failed, an owner's chat did not embed other stores again
V33 a scope whose job is queued, not yet running, is not queued again|packages/mindstone-gateway/src/index.ts|  if (kbReembedScheduled.has(job.scope)) return;\n  kbReembedScheduled.add(job.scope);|  if (kbReembedScheduled.has(job.scope) && !kbReembedQueue.some((queued) => queued.scope === job.scope)) return;\n  kbReembedScheduled.add(job.scope);|FAIL U18: a second owner's chat queued a second job for a scope already queued or running
V34 a store job lists its store when it starts, not when it was queued (and its check before each batch, which would stop it)|packages/mindstone-gateway/src/index.ts|          scheduleKbReembed({ scope: userAgentKbReembedScope(target.storeKey), agentId: target.storeKey });{ALSO}    const stores = job.agentId === undefined ? [] : userAgentKnowledgebaseTargets(config, { paths, agentId: job.agentId }).targets;{ALSO}\n        {PIPE}{PIPE} (job.agentId !== undefined && !userAgentKnowledgebaseTargets(current, { paths, agentId: job.agentId }).targets.some((listed) => listed.storeKey === job.agentId))|          scheduleKbReembed(Object.assign({ scope: userAgentKbReembedScope(target.storeKey), agentId: target.storeKey }, { queuedTarget: target }));{ALSO}    const queuedTarget = Reflect.get(job, "queuedTarget");\n    const stores = job.agentId === undefined ? [] : queuedTarget ? [queuedTarget] : userAgentKnowledgebaseTargets(config, { paths, agentId: job.agentId }).targets;{ALSO}|FAIL P2: with Users' agents turned off while their jobs were queued, a queued job sent a store's text to the embedder
V35 a running job stops when the embedder's destination changes, not only its model|packages/mindstone-gateway/src/index.ts|        JSON.stringify(resolveMemoryEmbeddingProviderConfig(current) ?? null) !== embedderAtStart\n        {PIPE}{PIPE} (job.agentId|        resolveMemoryEmbeddingProviderConfig(current)?.model !== embedder.model\n        {PIPE}{PIPE} (job.agentId|FAIL J2: with the endpoint's address moved, a job went on sending after its first batch
V36 a running store job stops when Users' agents are turned off or its store is no longer listed|packages/mindstone-gateway/src/index.ts|\n        {PIPE}{PIPE} (job.agentId !== undefined && !userAgentKnowledgebaseTargets(current, { paths, agentId: job.agentId }).targets.some((listed) => listed.storeKey === job.agentId))||FAIL J3: with Users' agents turned off, a job went on sending after its first batch
V37 a running job checks before each batch|packages/mindstone-gateway/src/index.ts|          check();\n{ALSO}      job.check();\n|{ALSO}|FAIL J1: with the embedder changed, a job went on sending after its first batch
V38 a stopped job sets no pause: its next chat embeds the store|packages/mindstone-gateway/src/index.ts|    if (stopped) return;\n||FAIL J2: the next chat after a stopped job (the address moved) did not embed Flint again
V39 a running install job stops when its Auto Recall or knowledge base recall is turned off|packages/mindstone-gateway/src/index.ts|\n        {PIPE}{PIPE} (job.agentId === undefined && (!isAutoRecallEnabled(current) {PIPE}{PIPE} current?.knowledgebases?.recall?.enabled === false))||FAIL J5: with the install's Auto Recall turned off, the install's job went on sending after its first batch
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
if anchors_only; then anchors_finish user-agent-kb-reembed "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
remove_new_files
# A run of no mutants proves nothing: an empty list, or a filter that matches none, is a failure.
if [[ "${ran}" -eq 0 ]]; then echo "no mutants ran (check MUTANT_FILTER)"; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#wrong[@]} -gt 0 ]]; then printf 'WRONG CHECK: %s\n' "${wrong[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${#wrong[@]} -gt 0 ]]; then
  echo "User agent knowledge base re-embed mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken, ${#wrong[@]} killed by another check."
  exit 1
fi
echo "User agent knowledge base re-embed mutation check passed: all ${killed} mutants killed."
