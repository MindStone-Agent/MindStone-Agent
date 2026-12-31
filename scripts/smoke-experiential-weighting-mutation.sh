#!/usr/bin/env bash
# Mutation check for experiential weighting (#188, #199 part 1): each guard is turned off in a copy of the tree (in the
# packages, or in the scripts and docs the smoke reads), the copy is built, and scripts/smoke-experiential-weighting.sh
# must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's port (base+82), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-weighting-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Experiential weighting mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-experiential-weighting.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Experiential weighting smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of
# the same file, each found exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
OR instead of AND (one certain yes is a use)|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";|  if ((used.certain && used.value === true) {PIPE}{PIPE} (depended.certain && depended.value === true)) return "used";
uncertain answers counted|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";|  if (used.value === true && depended.value === true) return "used";
use cap removed (reads and the decision)|packages/mindstone-core/src/memory/experiential-weights.ts|  const cap = useCapKey(input.conversationKey, now);\n  if (entry.caps?.[cap]) return|  const cap = useCapKey(input.conversationKey, now);\n  if (false) return
use cap removed (memory_feedback)|packages/mindstone-core/src/memory/experiential-weights.ts|preventedCapKey(input.conversationKey, now);\n  if (entry.caps?.[cap]) return|preventedCapKey(input.conversationKey, now);\n  if (false) return
manual search reweighted|packages/mindstone-core/src/memory/search-tool.ts|import { logRecallUsage } from "./recall-usage.js";{AND}      timeZone,\n    },\n  });{AND}  const raw = await provider.search({|import { logRecallUsage } from "./recall-usage.js";\nimport { rankMemoryHitsWithScri as mutantRank } from "./scri-ranking.js";\nimport { overlayExperientialFields as mutantOverlay } from "./experiential-weights.js";\nconst mutantReweight = (h: MemoryHit[]) => mutantRank(mutantOverlay(h)).hits;{AND}      timeZone,\n    },\n  }));{AND}  const raw = mutantReweight(await provider.search({
owner rule removed (anyone may weight a chat-derived memory)|packages/mindstone-core/src/memory/experiential-weights.ts|  return callerKey !== undefined && memory.ownerKey !== undefined && memory.ownerKey === callerKey;|  return true;
memory_feedback offered on any owner turn (trusted-turn gate removed)|packages/mindstone-gateway/src/experiential-weighting.ts|  if (!agentSaveTurnTrusted(turn)) return [];|  void agentSaveTurnTrusted;
auto-recall ignores the live fields (overlay removed)|packages/mindstone-core/src/memory/recall.ts|input.weights === false ? thresholdHits : overlayExperientialFields(thresholdHits, input.paths ? { paths: input.paths } : {})|input.weights === false ? thresholdHits : thresholdHits
the body is rewritten with the front matter|packages/mindstone-core/src/memory/experiential-weights.ts|  return `${bom}${text.slice(0, openLen)}${joined}${rest}`;|  return `${bom}${text.slice(0, openLen)}${joined}${rest.replace(/\s+$/, "")}`;
recency ignores last_applied|packages/mindstone-core/src/memory/scri-ranking.ts|(lastApplied && lastApplied !== "null" ? lastApplied : undefined) ?? stringValue(hit.timestamp)|stringValue(hit.timestamp) ?? (lastApplied && lastApplied !== "null" ? lastApplied : undefined)
a memory read is not counted|packages/mindstone-gateway/src/memory-tools.ts|      if (details?.found === true && typeof details.id === "string") {|      if (details?.found === false && typeof details.id === "string") {
the learned listing shows every admin's memories|packages/mindstone-gateway/src/agent-data-routes.ts|      else if (viewerKey !== undefined && owner === viewerKey) ownerOf.set(id, "you");\n      else return false;|      else ownerOf.set(id, "you");
GET /admin/memory/weights without the owner rule|packages/mindstone-gateway/src/agent-data-routes.ts|  if (!memory {PIPE}{PIPE} !mayManage(store, memory, input.viewerKey)) {\n    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };|  if (!memory) {\n    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };
POST /admin/memory/settings without the owner rule|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!memory {PIPE}{PIPE} !mayManage(store, memory, input.viewerKey)) {\n      return refused(404|    if (!memory) {\n      return refused(404
memory_feedback refusal names another person's memory differently|packages/mindstone-gateway/src/experiential-weighting.ts|      if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, ownerKey)) return refuse("unknown_memory");|      if (!memory) return refuse("unknown_memory");\n      if (!mayWeighMemory(memory, ownerKey)) return refuse("bad_id");
the use check on is free (on from any state)|packages/mindstone-gateway/src/admin-api.ts|  return next === "off" {PIPE}{PIPE} (next === "on" && before === "on") {PIPE}{PIPE}|  return next === "off" {PIPE}{PIPE} next === "on" {PIPE}{PIPE}
removing an explicit false is free (the default from any state)|packages/mindstone-gateway/src/admin-api.ts|(next === "default" && before !== "off");|next === "default";
the found line dropped from the bar|scripts/probe-score.mjs|ok: share >= WEIGHTING_FOUND_MIN_SHARE,|ok: true,
the doc's bar sentence loses its found line|docs/refactor/MEMORY_STRATEGY.md|no errors (a run with an error is not a measurement); at least half the gold uses found.|no errors (a run with an error is not a measurement).
a calibration case without a why accepted|scripts/check-use-check-sets.mjs|    if (typeof c.why !== "string" {PIPE}{PIPE} c.why.trim().length < 8) bad.push(|    if (false) bad.push(
the sweep reads with the Definition's band, not the swept one|scripts/probe-decision.mjs|dependedBand: band, echoThreshold|dependedBand: live.bands.depended + 0 * band, echoThreshold
the depended band set below the rule's choice|packages/mindstone-core/src/memory/experiential-weighting.ts|      abstainBelow: 0.6,\n    },\n    {\n      id: "contradicted",|      abstainBelow: 0.55,\n    },\n    {\n      id: "contradicted",
echo check removed|packages/mindstone-core/src/memory/experiential-weighting.ts|  return weightingEcho(texts, threshold) ? "echo" : "used";|  return weightingEcho(texts, threshold) && false ? "echo" : "used";
echo ignores the owner's words (memory against reply only)|packages/mindstone-core/src/memory/experiential-weighting.ts|textHolds({ holder: texts.ownerMessage, text: texts.memoryText, within: texts.reply, threshold })|textHolds({ holder: texts.reply, text: texts.memoryText, within: texts.reply, threshold })
negations not always considered|packages/mindstone-core/src/memory/text-holds.ts|filter((token) => within.has(token) {PIPE}{PIPE} HOLD_NEGATIONS.has(token))|filter((token) => within.has(token) {PIPE}{PIPE} HOLD_NEGATIONS.has(token + "-"))
negative contractions not folded|packages/mindstone-core/src/memory/text-holds.ts|.replace(/n't\b/g, " not")|.replace(/n't\b/g, "n't")
echo threshold ignored (any shared word is an echo)|packages/mindstone-core/src/memory/text-holds.ts|  return { held: share >= input.threshold, share, considered: considered.size };|  return { held: share > 0, share, considered: considered.size };
the probe script reads without the echo check|scripts/probe-decision.mjs|readOutcome: readWeightingOutcome, textsOf });\n    for (const [group, t]|readOutcome: (run) => core.readWeightingAnswers(run), textsOf });\n    for (const [group, t]
the echo threshold moved off the rule's value|packages/mindstone-core/src/memory/experiential-weighting.ts|export const USE_CHECK_ECHO_THRESHOLD = 0.8;|export const USE_CHECK_ECHO_THRESHOLD = 0.7;
the table check ignores the Definition hash|packages/mindstone-core/src/decision/measured-digests.ts|    && entry.definition?.hash === live.hash\n|    && Boolean(entry.definition)\n
an entry for another feature matches|packages/mindstone-core/src/decision/measured-digests.ts|    && entry.feature === live.feature\n|    && Boolean(entry.feature)\n
a parameter left unchecked|packages/mindstone-core/src/decision/measured-digests.ts|Number.isFinite(a[key]) && a[key] === b[key]);|Number.isFinite(a[key]));
a digest matched by its tag name|packages/mindstone-core/src/decision/measured-digests.ts|  if (typeof digest !== "string" {PIPE}{PIPE} !DIGEST.test(digest)) return undefined;{AND}    && entry.digest === digest\n|  if (typeof digest !== "string") return undefined;\n  void DIGEST;{AND}    && (entry.digest === digest {PIPE}{PIPE} entry.tag === digest)\n
a non-boolean reads as default|packages/mindstone-core/src/memory/use-check-switch.ts|  if (enabled === undefined {PIPE}{PIPE} enabled === "default") return "default";\n  return enabled === true ? "on" : "off";|  return enabled === true ? "on" : enabled === false ? "off" : "default";
the string "default" reads as off|packages/mindstone-core/src/memory/use-check-switch.ts|  if (enabled === undefined {PIPE}{PIPE} enabled === "default") return "default";|  if (enabled === undefined) return "default";
an unlisted value or a malformed level already off becomes the default for free|packages/mindstone-gateway/src/admin-api.ts|    const before = experientialWeightingSwitch(previousConfig{AND}    const after = experientialWeightingSwitch(nextConfig|    const before0 = experientialWeightingSwitch(previousConfig{AND}    const before = before0 === "off" && valueAt(previousConfig, "memory.experientialWeighting.enabled") !== false ? "default" : before0;\n    const after = experientialWeightingSwitch(nextConfig
the config's check accepts an unlisted switch value|packages/mindstone-core/src/wizard/config.ts|  if (!useCheckSwitchListed(useCheckSwitch) && JSON.stringify|  if (false && JSON.stringify
doctor quiet about an unlisted switch value|packages/mindstone-core/src/doctor/doctor.ts|  if (weighting.unlistedSwitch !== undefined) {|  if (weighting.unlistedSwitch === "x-unset") {
a newer turn leaves the same conversation's waiting job queued|packages/mindstone-gateway/src/experiential-weighting.ts|      earlier.superseded = true;\n|      void earlier;\n
a superseded job keeps its queue place|packages/mindstone-gateway/src/experiential-weighting.ts|      this.#waiting -= 1; // the superseded job's place, given back now|      void 0; // the superseded job's place, kept
a level above the switch that isn't an object reads as the default|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (useCheckMalformedParent(config)) return "off";\n|  void useCheckMalformedParent;\n
memory itself left unchecked (only its experientialWeighting is)|packages/mindstone-core/src/memory/use-check-switch.ts|  if (!useCheckSectionListed(memory)) return { path: "memory", value: memory };\n|
the config's check accepts a level above the switch that isn't an object|packages/mindstone-core/src/wizard/config.ts|    issues.push(`${malformedParent.path} must be an object (or removed)`);|    void malformedParent.path;
the switch rule compares only the enabled key (a sibling write is free)|packages/mindstone-gateway/src/admin-api.ts|  if (path === "memory" {PIPE}{PIPE} path.startsWith("memory.")) {|  if (path === "memory.experientialWeighting.enabled") {
the switch before the write read from the enabled key alone|packages/mindstone-gateway/src/admin-api.ts|    const before = experientialWeightingSwitch(previousConfig|    const before = experientialWeightingSwitch(JSON.parse(JSON.stringify({ memory: { experientialWeighting: { enabled: valueAt(previousConfig, "memory.experientialWeighting.enabled") } } }))) {PIPE}{PIPE} experientialWeightingSwitch(previousConfig
the off direction needs the permission (toward off not free)|packages/mindstone-gateway/src/admin-api.ts|  return next === "off" {PIPE}{PIPE}|  return (next === "off" && before === "off") {PIPE}{PIPE}
a malformed value into off needs the permission (the level paths left to default deny)|packages/mindstone-gateway/src/admin-api.ts|  { pattern: "memory", value: judgedBySwitchState },\n  { pattern: "memory.experientialWeighting", value: judgedBySwitchState },\n|
the config PATCH walks before it validates (the order swapped)|packages/mindstone-gateway/src/index.ts|      try {\n        issues = validateMindStoneConfig(next, { before: current }); // an id already in the config never blocks an unrelated save|      const advancedFirst = changed.filter((path) => isAdvancedChange(path, next, current));\n      if (advancedFirst.length > 0 && !readAdminPermissions(paths.dataDir).advancedSettings) {\n        refuse(403, { error: "these settings need the advanced-settings permission", errors: advancedFirst.map((path) => ({ path, error: "needs the advanced-settings permission" })) }, { section, reason: "advanced", advanced: advancedFirst });\n        return;\n      }\n      try {\n        issues = validateMindStoneConfig(next, { before: current }); // an id already in the config never blocks an unrelated save
the config PATCH walks before it validates, with the level path refused as before the rulings commit|packages/mindstone-gateway/src/index.ts|      try {\n        issues = validateMindStoneConfig(next, { before: current }); // an id already in the config never blocks an unrelated save|      const advancedFirst = changed.filter((path) => path === "memory.experientialWeighting" {PIPE}{PIPE} isAdvancedChange(path, next, current));\n      if (advancedFirst.length > 0 && !readAdminPermissions(paths.dataDir).advancedSettings) {\n        refuse(403, { error: "these settings need the advanced-settings permission", errors: advancedFirst.map((path) => ({ path, error: "needs the advanced-settings permission" })) }, { section, reason: "advanced", advanced: advancedFirst });\n        return;\n      }\n      try {\n        issues = validateMindStoneConfig(next, { before: current }); // an id already in the config never blocks an unrelated save
the before and after comparison of the switch dropped|packages/mindstone-gateway/src/admin-api.ts|    if (after !== before && !switchStateChangeFree(after, before)) return true;|    void after; void before;
the cap no longer exempts a newer turn of a waiting conversation|packages/mindstone-gateway/src/experiential-weighting.ts|    if (this.#waiting >= WEIGHTING_QUEUE_MAX && !earlier) {|    if (this.#waiting >= WEIGHTING_QUEUE_MAX) {
the trial report joins against any turn's shown set|scripts/report-use-check-trial.mjs|  const shown = shownIn(run, line.memoryId, line.chunkId);|  const shown = [...runs.values()].some((r) => shownIn(r, line.memoryId, line.chunkId));
the trial report drops the memory_tool_found join (search and read hits)|scripts/report-use-check-trial.mjs|    if (meta.event === "memory_tool_found" && Array.isArray(meta.ids)) {|    if (meta.event === "memory_tool_found_dropped" && Array.isArray(meta.ids)) {
the trial report drops the skipped_queue count|scripts/report-use-check-trial.mjs|const queueDropped = outcomeCount("skipped_queue");|const queueDropped = 0;
the trial report cuts a chunk id at its first #|scripts/report-use-check-trial.mjs|const base = (id) => String(id).replace(/#\d+$/, "");|const base = (id) => String(id).split("#")[0];
timeouts not counted on the event|packages/mindstone-gateway/src/experiential-weighting.ts|          if ((error as { timedOut?: unknown } {PIPE} null)?.timedOut === true) timeouts += 1;|          void error;
the client's deadline error not marked as a timeout|packages/mindstone-core/src/decision/client.ts|    if (extra.timedOut) this.timedOut = true;|    void extra;
the README says no digest has passed the use check|README.md|has passed its labeled measurement: today tev1 (`7954dce22bc6`), not nimble.|has passed its labeled measurement: none has yet.
the trial report drops the shown-set join|scripts/report-use-check-trial.mjs|  const shown = shownIn(run, line.memoryId, line.chunkId);|  const shown = Boolean(line.memoryId);
the trial report counts a memory-read turn toward EW2|scripts/report-use-check-trial.mjs|  if (sameRunMessage(readLines, memoryId, j.runId) {PIPE}{PIPE} j.run.readIds.has(memoryId)) continue;|  void readLines;
the trial report joins only the window's hits for bar 1 (a hit after --to missed)|scripts/report-use-check-trial.mjs|const barOneHits = allWeights.filter(isUseHit);|const barOneHits = weights.filter(isUseHit);
the trial report drops the no_event count|scripts/report-use-check-trial.mjs|const noEvent = dueRuns.filter((run) => run.checks.length === 0);|const noEvent = [];
the packet keeps the hits and last_applied keys|scripts/use-check-label-packet.mjs|const REMOVED_KEYS = new Set(["hits", "last_applied"]);|const REMOVED_KEYS = new Set([]);
the packet keeps the use-check events|scripts/use-check-label-packet.mjs|const REMOVED_EVENTS = new Set(["memory_experiential_weighting", "agent_memory_feedback"]);|const REMOVED_EVENTS = new Set(["agent_memory_feedback"]);
the packet keeps the memory feedback events|scripts/use-check-label-packet.mjs|const REMOVED_EVENTS = new Set(["memory_experiential_weighting", "agent_memory_feedback"]);|const REMOVED_EVENTS = new Set(["memory_experiential_weighting"]);
the packet keeps a memory_feedback tool call in an entry's content|scripts/use-check-label-packet.mjs| && !isFeedbackCall(block)).map(|).map(
the packet keeps a memory_feedback tool-call entry|scripts/use-check-label-packet.mjs| && !isFeedbackCall(entry.metadata) && !isFeedbackCall(entry);|;
the packet writes an injected chunk whose hash doesn't match|scripts/use-check-label-packet.mjs|typeof expected === "string" && sha(got.text) === expected;\n      if (!verified) unlabelable.push(`recall|typeof expected === "string";\n      if (!verified) unlabelable.push(`recall
the packet writes into the data dir|scripts/use-check-label-packet.mjs|if (inside(outReal, dataReal) {PIPE}{PIPE} inside(dataReal, outReal)) fail(|if (false) fail(
the packet follows a symbolic link for its folder|scripts/use-check-label-packet.mjs|if (outKind === "link") fail(|if (outKind === "link-not") fail(
the packet writes into a folder that holds files|scripts/use-check-label-packet.mjs|if (outKind === "dir" && readdirSync(out).length > 0) fail(|if (outKind === "dir" && readdirSync(out).length < 0) fail(
the trial report's shown sample takes memories that aren't weightable|scripts/report-use-check-trial.mjs|  else if (!weightable.has(s.memoryId)) excluded.not_weightable += 1;|  else if (weightable.size < 0) excluded.not_weightable += 1;
the trial report's shown sample takes turns not due|scripts/report-use-check-trial.mjs|  if (!s.run.due) excluded.turn_not_due += 1;|  if (s.run.due === "never") excluded.turn_not_due += 1;
the gateway's close ends no live job|packages/mindstone-gateway/src/experiential-weighting.ts|    this.#closed = true;\n    for (const [key, turn] of this.#liveTurns) {|    return;\n    for (const [key, turn] of this.#liveTurns) {
a job closed during its digest read writes a second event|packages/mindstone-gateway/src/experiential-weighting.ts|    if (this.#terminalWritten.get(key) === true) return;\n|
the packet writes a document the turn didn't read|scripts/use-check-label-packet.mjs|    if (!run.reads.has(row.memoryId)) {|    if (false) {
the packet has no chunk text without a recall index|scripts/use-check-label-packet.mjs|  for (const doc of fileDocuments()) {|  for (const doc of []) {
the packet marks every row labelable|scripts/use-check-label-packet.mjs|    labelable: unlabelable.length === 0,|    labelable: true,
the trial report excuses no operator stop|scripts/report-use-check-trial.mjs|  if (notes.some((n) => n.at > reply && n.at <= start.at)) return "operator";|  if (false) return "operator";
the trial report excuses with an operator note after the next start|scripts/report-use-check-trial.mjs|n.at > reply && n.at <= start.at|n.at > reply
the trial report counts a NO-EVENT turn of unknown cause as excused|scripts/report-use-check-trial.mjs|const EXCUSED = new Set(["host_reboot", "operator"]);|const EXCUSED = new Set(["host_reboot", "operator", "unknown"]);
the trial report counts an unexplained NO-EVENT turn as excused|scripts/report-use-check-trial.mjs|const EXCUSED = new Set(["host_reboot", "operator"]);|const EXCUSED = new Set(["host_reboot", "operator", "unexplained"]);
the trial report reads a job in flight at an unclean end as no crash|scripts/report-use-check-trial.mjs|  if (start.inflightAtPriorEnd.length > 0) return "crash_use_check";|  if (false) return "crash_use_check";
the trial report reads a host reboot before a job in flight|scripts/report-use-check-trial.mjs|  if (start.inflightAtPriorEnd.length > 0) return "crash_use_check";\n  if (start.hostBootAt !== null && start.hostBootAt > reply) return "host_reboot";|  if (start.hostBootAt !== null && start.hostBootAt > reply) return "host_reboot";\n  if (start.inflightAtPriorEnd.length > 0) return "crash_use_check";
the trial report excuses no host reboot|scripts/report-use-check-trial.mjs|  if (start.hostBootAt !== null && start.hostBootAt > reply) return "host_reboot";|  if (false) return "host_reboot";
the trial report prints no STOP line for a crash in the use-check path|scripts/report-use-check-trial.mjs|if (turnsOf("crash_use_check") > 0) {|if (turnsOf("crash_use_check") < 0) {
the trial report reads only the run journal's last 20 records|scripts/report-use-check-trial.mjs|  for (const [i, rec] of jsonl(runsFile).entries()) {|  for (const [i, rec] of jsonl(runsFile).slice(-20).entries()) {
the trial report reads a run that closed cleanly as an unclean end|scripts/report-use-check-trial.mjs|  if (end.kind === "close") return { run, reply, cls: "unknown", cleanClose: end.at };|  if (end.kind === "close") return { run, reply, cls: causeOf(journal.find((r) => r.kind === "start" && r.at > reply) ?? { inflightAtPriorEnd: [], hostBootAt: null, at: 0 }, reply) };
the gateway accepts turns before its run journal's start record|packages/mindstone-gateway/src/index.ts|    recordRunStart(runtimePathsFromEnv().dataDir);\n  } catch (error) {{AND}  recordGatewayStart(runtimePathsFromEnv());|    void 0;\n  } catch (error) {{AND}  recordGatewayStart(runtimePathsFromEnv());\n  recordRunStart(runtimePathsFromEnv().dataDir);
the run journal's start record clears the markers before it reads them|packages/mindstone-gateway/src/run-journal.ts|  const inflightAtPriorEnd = leftoverMarkers(dataDir);|  rmSync(inflightMarkerDir(dataDir), { recursive: true, force: true });\n  const inflightAtPriorEnd = leftoverMarkers(dataDir);
the run journal's close record comes before the skipped_shutdown events|packages/mindstone-gateway/src/run-journal.ts|  queue.closeForShutdown();\n  await stopRest();|  writeClose(dataDir);\n  queue.closeForShutdown();\n  await stopRest();
the run journal is rewritten, not appended to|packages/mindstone-gateway/src/run-journal.ts|  const fd = openSync(path, "a", 0o600);|  const fd = openSync(path, "w", 0o600);
a use-check job writes no in-flight marker|packages/mindstone-gateway/src/experiential-weighting.ts|        this.#deps.inflight?.start(inflightKey(turn), (this.#deps.now?.() ?? new Date()).getTime());|        void inflightKey;
a terminal event leaves its job's in-flight marker|packages/mindstone-gateway/src/experiential-weighting.ts|      if (live) this.#deps.inflight?.end(inflightKey(turn));|      void live;
a job dropped with its store leaves its in-flight marker|packages/mindstone-gateway/src/experiential-weighting.ts|        this.#deps.inflight?.end(inflightKey(turn));\n        // A superseded|        void 0;\n        // A superseded
a turn queued after close waits behind the chain for its event|packages/mindstone-gateway/src/experiential-weighting.ts|    // running in the chain (its reads are dropped).\n    if (this.#closed) {\n      this.#record(turn, "skipped_shutdown", {});\n      return;\n    }\n|    // running in the chain (its reads are dropped).\n
the trial report counts a turn still queued as unexplained|scripts/report-use-check-trial.mjs|gatewayUp && reply > reportAt - PENDING_MS ? "pending" : "unexplained"|"unexplained"
the trial report counts a pending turn against bar 4|scripts/report-use-check-trial.mjs|const noEventRows = classified.filter((r) => r.cls !== "pending");|const noEventRows = classified;
the trial report exits 0 with due turns still pending|scripts/report-use-check-trial.mjs|failing > 0 ? 1 : pending.length > 0 ? 4 : barFourUnverified|failing > 0 ? 1 : barFourUnverified
the trial report allows four NO-EVENT turns an hour|scripts/report-use-check-trial.mjs|    if (inHour.length > 3) {|    if (inHour.length > 4) {
the trial report counts a shutdown as an error, not a skip|scripts/report-use-check-trial.mjs|const terminalOf = (meta) => meta.terminal ?? (|const terminalOf = (meta) => (meta.outcome === "skipped_shutdown" ? "error" : meta.terminal) ?? (
the trial report drops the doubled count|scripts/report-use-check-trial.mjs|const doubled = dueRuns.filter((run) => run.checks.length > 1);|const doubled = [];
the check writes no event on an unreadable or unmeasured digest|packages/mindstone-gateway/src/experiential-weighting.ts|            this.#record(turn, decision.why === "digest_unreadable" ? "skipped_digest_unreadable" : "skipped_digest_unmeasured", { model: live.decision.name, byDefault: true, ...readDigest });|            void readDigest;
the check writes no event when switched off by the job's start|packages/mindstone-gateway/src/experiential-weighting.ts|            this.#record(turn, "skipped_switched_off", { model: settings.decisionModel });|            void settings;
the check writes no event for a job that throws|packages/mindstone-gateway/src/experiential-weighting.ts|        if (this.#terminalWritten.get(terminalKey(turn)) !== true) this.#record(turn, "error", { model: settings.decisionModel, errorClass: errorClassOf(error) });|        void errorClassOf;
the check writes a refusal's event once per model, not per turn|packages/mindstone-gateway/src/experiential-weighting.ts|/** A due turn's key while its job is live. */{AND}      this.#record(turn, "refused", { model: target.name, ...modeDetail, errorClass: errorClassOf(refused) });|const refusalOnce = new Set();\n/** A due turn's key while its job is live. */{AND}      if (!refusalOnce.has(target.name)) { refusalOnce.add(target.name); this.#record(turn, "refused", { model: target.name, ...modeDetail, errorClass: errorClassOf(refused) }); }
a job that throws after its terminal event writes a second one|packages/mindstone-gateway/src/experiential-weighting.ts|    if (live) this.#terminalWritten.set(key, true);|    void key;
the reply carries no due mark|packages/mindstone-gateway/src/index.ts|        ...(useCheckDueTurn ? { useCheckDue: true } : {}),|        ...(useCheckDueTurn ? {} : {}),
the trial report exits 0 without a gateway log (bar 4 unverified)|scripts/report-use-check-trial.mjs|process.exitCode = failing > 0 ? 1 : pending.length > 0 ? 4 : barFourUnverified ? 3 : 0;|process.exitCode = failing > 0 ? 1 : pending.length > 0 ? 4 : 0;
the trial report skips a line that isn't JSON|scripts/report-use-check-trial.mjs|      fail(`unreadable: ${file} line ${index + 1} isn't JSON (a cut or broken line); nothing is reported`);|      void index;
the trial report runs on with an input not found|scripts/report-use-check-trial.mjs|if (missing.length) fail(|if (missing.length < 0) fail(
the trial report prints raw sample rows|scripts/report-use-check-trial.mjs|p(`sample-hit ${i + 1} ${json(h.value)}`);|p(`sample-hit ${i + 1} memory=${h.value.memoryId} turn=${h.value.turnId} run=${h.value.runId}`);
the trial report leaves characters past ASCII unescaped|scripts/report-use-check-trial.mjs|const json = (value) => JSON.stringify(value).replace(|const json = (value) => JSON.stringify(value) {PIPE}{PIPE} String(value).replace(
the trial report drops the check against the hit's own turn's event|scripts/report-use-check-trial.mjs|const notCounted = joined.filter((j) => j.shown && !j.counted);|const notCounted = [];
the trial report cuts a document id's #<digits> too|scripts/report-use-check-trial.mjs|  for (const id of run.chunkIds) if (base(id) === memoryId) return true;|  for (const id of [...run.chunkIds, ...run.docIds]) if (base(id) === memoryId) return true;
the trial report counts three gateway failure texts only|scripts/report-use-check-trial.mjs|{PIPE}recording what a memory (?:search{PIPE}read) found failed{PIPE}a memory read was not counted as a use/;|/;
the trial report counts the gateway log's timed lines whatever their time|scripts/report-use-check-trial.mjs|const inside = timed.filter((l) => inWindow(timeOf(l))).length;|const inside = timed.length;
the trial report's EW2 ignores a memory_feedback event alone|scripts/report-use-check-trial.mjs|{PIPE}{PIPE} j.run.feedbackIds.has(memoryId)) continue;|) continue;
the trial report sorts its samples by the host's locale|scripts/report-use-check-trial.mjs|const byKey = (key) => (x, y) => byText(key(x), key(y));|const byKey = (key) => (x, y) => key(x).localeCompare(key(y));
the trial report's two samples share one generator|scripts/report-use-check-trial.mjs|sample(pairs, generator(seed + 1))|sample(pairs, generator(seed))
the trial report drops the skipped_superseded count|scripts/report-use-check-trial.mjs|const replaced = outcomeCount("skipped_superseded");|const replaced = 0;
the trial report's window includes its end|scripts/report-use-check-trial.mjs|  return Number.isFinite(t) && t >= from && t < to;|  return Number.isFinite(t) && t >= from && t <= to;
an unmeasured digest matches the table (the digest match dropped; the real path)|packages/mindstone-core/src/decision/measured-digests.ts|    && entry.digest === digest\n|    && DIGEST.test(entry.digest)\n
the default ignores an explicit false|packages/mindstone-core/src/memory/use-check-switch.ts|  return enabled === true ? "on" : "off";|  return enabled === true ? "on" : enabled === false ? "default" : "off";
on by hand needs a measured digest (the "on" state)|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (!settings.byDefault) return { run: true, byDefault: false,|  if (!settings.byDefault && digest !== undefined && useCheckDigestPassed(digest, "recall", live, table)) return { run: true, byDefault: false,
an unmeasured digest runs by default when nothing is measured|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (useCheckMeasurements(table).length === 0) return { run: false, why: "no_measured_digest" };|  if (useCheckMeasurements(table).length === 0) return { run: true, byDefault: true, ...(digest ? { digest } : {}), search: true };
a default digest that can't be read runs|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (!digest) return { run: false, why: "digest_unreadable" };|  if (!digest) return { run: true, byDefault: true, search: false };
an unmeasured digest runs by default (the "default" state)|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (!useCheckDigestPassed(digest, "recall", live, table)) return { run: false, why: "digest_not_measured" };|  if (!useCheckDigestPassed(digest, "recall", live, table) && digest.length < 0) return { run: false, why: "digest_not_measured" };
search hits asked on a digest measured for recall only|packages/mindstone-core/src/memory/experiential-weighting.ts|search: Boolean(useCheckDigestPassed(digest, "search", live, table)) };|search: true };
the digest asked for with no measured digest at all|packages/mindstone-core/src/memory/experiential-weighting.ts|  return settings.on && (!settings.byDefault {PIPE}{PIPE} useCheckMeasurements(table).length > 0);|  return settings.on;
the digest read once per gateway start|packages/mindstone-gateway/src/experiential-weighting.ts|export const WEIGHTING_QUEUE_MAX = 16;{AND}            ? await readModelDigest(live.decision, this.#deps.fetchImpl ? { fetchImpl: this.#deps.fetchImpl } : {})\n|export const WEIGHTING_QUEUE_MAX = 16;\nlet readingOnce: ReturnType<typeof readModelDigest> {PIPE} undefined;{AND}            ? await (readingOnce ??= readModelDigest(live.decision, this.#deps.fetchImpl ? { fetchImpl: this.#deps.fetchImpl } : {}))\n
a default-on classification skip recorded before the digest is read|packages/mindstone-gateway/src/experiential-weighting.ts|    if (turn.classification?.skip && !settings.byDefault) {|    if (turn.classification?.skip) {
a read not counted when the check doesn't run|packages/mindstone-gateway/src/experiential-weighting.ts|          if (!decision.run) {\n            this.#countDeferredReads(turn, config);\n|          if (!decision.run) {\n
a default-on turn gets no classification|packages/mindstone-gateway/src/experiential-weighting.ts|  if (!input.classified {PIPE}{PIPE} !input.settings.on) return undefined;|  if (!input.classified {PIPE}{PIPE} !input.settings.on {PIPE}{PIPE} input.settings.byDefault) return undefined;
the check's classification not passed to its job (G20f)|packages/mindstone-gateway/src/index.ts|          ...(weighClassification ? { classification: weighClassification } : {}),|          ...(weighClassification ? {} : {}),
a read bypasses the check while it's on|packages/mindstone-gateway/src/index.ts|            useCheckDeferredReads.push(documentId);\n            return;\n|            useCheckDeferredReads.splice(0);\n
search hits counted without the check|packages/mindstone-gateway/src/index.ts|          for (const memory of found.memories) useCheckShown.push({ via: found.tool, memory });|          for (const memory of found.memories) { useCheckShown.push({ via: found.tool, memory }); if (found.tool === "search") countMemoryRead({ config: input.config, paths: agentPaths, sessionKey: input.sessionKey, callerKey: weightingCallerKeyOfTurn(input.metadata), documentId: memory.sourceId {PIPE}{PIPE} memory.id }); }
search candidates dropped|packages/mindstone-gateway/src/index.ts|          if (!useCheckMayJudge) return;\n          for (const memory of found.memories)|          if (!useCheckMayJudge {PIPE}{PIPE} found.tool === "search") return;\n          for (const memory of found.memories)
the use check takes a remote entry's digest|packages/mindstone-core/src/memory/experiential-weighting.ts|  const digest = reading?.ok && !reading.remote ? reading.digest : undefined;|  const digest = reading?.ok ? reading.digest : undefined;
the found event written only on a turn the use check could judge|packages/mindstone-gateway/src/index.ts|          appendTranscriptEntry({ sessionKey: input.sessionKey, agentId: input.agentId, role: "event", text: `The agent's memory ${found.tool} brought up|          if (useCheckMayJudge) appendTranscriptEntry({ sessionKey: input.sessionKey, agentId: input.agentId, role: "event", text: `The agent's memory ${found.tool} brought up
search candidates past the per-turn cap|packages/mindstone-gateway/src/experiential-weighting.ts|      if (ask.length >= WEIGHTING_MAX_MEMORIES) {|      if (ask.length >= WEIGHTING_MAX_MEMORIES && candidate.via !== "search") {
a memory both injected and searched asked twice|packages/mindstone-gateway/src/experiential-weighting.ts|    const memoryKey = hit.sourceId {PIPE}{PIPE} hit.id;|    const memoryKey = via === "search" ? `${hit.sourceId {PIPE}{PIPE} hit.id}#search` : hit.sourceId {PIPE}{PIPE} hit.id;
the search candidate sent with the full memory text|packages/mindstone-core/src/memory/search-tool.ts|text: memorySearchSnippet(hit.text), ...(hit.title|text: redactSecrets(hit.text), ...(hit.title
the header names npm run build again|scripts/probe-decision.mjs|//   npm run build:pi && npm run build:mindstone\n//   node scripts/probe-decision.mjs|//   npm run build\n//   node scripts/probe-decision.mjs
doctor silent on an unreadable digest|packages/mindstone-core/src/doctor/doctor.ts|    } else if (reading?.status.recall.state === "unreadable") {|    } else if (reading?.status.recall.state === "unreadable" && reading.status.search.state === "measured") {
the Console doctor doesn't read the digest|packages/mindstone-gateway/src/index.ts|      withTimeout(useCheckDoctorReading(gateConfig.config, paths), DOCTOR_PROBE_MS, undefined),|      Promise.resolve(void useCheckDoctorReading),
the read-use rule ignores readCounts false|packages/mindstone-gateway/src/experiential-weighting.ts|  return config?.memory?.experientialWeighting?.readCounts !== false;|  return true;
a non-owner transcript is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|source.kind !== "transcript" {PIPE}{PIPE} source.metadata.audience === "non_owner"|source.kind !== "transcript"
the memory index (MEMORY.md) is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|      if (realPath === indexReal) return undefined;\n|      void indexReal;\n
the when-to-use line is not in the prompt|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  memory_feedback:\n|  memory_feedback_off:\n
S1: the line ending decided from the whole file (a second block on a mixed file)|packages/mindstone-core/src/memory/experiential-weights.ts|  const opening = /^---({AND}  if (!opening) {|  const wholeEol = text.includes(String.fromCharCode(13, 10)) ? String.fromCharCode(13, 10) : String.fromCharCode(10);\n  const opening0 = /^---({AND}  const opening = text.startsWith("---" + wholeEol) ? ["---" + wholeEol, wholeEol] : null;\n  void opening0;\n  if (!opening) {
an unclosed front matter is prepended to|packages/mindstone-core/src/memory/experiential-weights.ts|  if (closeNl === -1) throw new ExperientialStoreError("the file opens a front matter it never closes; edit it by hand");|  if (closeNl === -1) return `${bom}---${eol}hits: 0${eol}---${eol}${eol}${text}`;
only four block forms refused|packages/mindstone-core/src/memory/experiential-weights.ts|const BLOCK_SCALAR = /^[{PIPE}>][-+0-9]*\s*(#.*)?$/;|const BLOCK_SCALAR = /^(\{PIPE}{PIPE}\{PIPE}-{PIPE}>{PIPE}>-)$/;
a delegated child counts in its own conversation|packages/mindstone-core/src/memory/experiential-weights.ts|  return at >= 0 ? sessionKey.slice(0, at) : sessionKey;|  return at >= 0 ? sessionKey : sessionKey;
memory_feedback takes its owner from the session key|packages/mindstone-gateway/src/experiential-weighting.ts|  weightingConversationKey,\n{AND}  const ownerKey = deps.callerKey;|  weightingConversationKey,\n  memoryOwnerKeyOfSession,\n{AND}  const ownerKey = memoryOwnerKeyOfSession(turn.sessionKey) ?? deps.callerKey;
a read takes its owner from the session key|packages/mindstone-gateway/src/experiential-weighting.ts|  weightingConversationKey,\n{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, input.callerKey)) return "not_weightable";|  weightingConversationKey,\n  memoryOwnerKeyOfSession,\n{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, memoryOwnerKeyOfSession(input.sessionKey) ?? input.callerKey)) return "not_weightable";
undo without the owner rule|packages/mindstone-gateway/src/agent-data-routes.ts|return owner === INSTALL_OWNER_KEY {PIPE}{PIPE} owner === undoViewer; } });|return owner !== undoViewer {PIPE}{PIPE} owner === undoViewer; } });
the install's learned memories hidden from the admins|packages/mindstone-gateway/src/agent-data-routes.ts|      if (owner === INSTALL_OWNER_KEY) ownerOf.set(id, "install");|      if (owner === "-") ownerOf.set(id, "install");
an install memory not manageable by every admin|packages/mindstone-core/src/memory/experiential-weights.ts|  if (memory.ownerKey === INSTALL_OWNER_KEY) return true;\n|  void INSTALL_OWNER_KEY;\n
a symlinked file is weighable (no lstat)|packages/mindstone-core/src/memory/experiential-weights.ts|      try { if (!lstatSync(path).isFile()) return undefined; } catch { return undefined; }|      void lstatSync;
a file in a symlinked folder outside the store is weighable (no real-path containment)|packages/mindstone-core/src/memory/experiential-weights.ts|      if (!realPath {PIPE}{PIPE} (!inside(realPath, memoryRoot) && !inside(realPath, journalRoot))) return undefined;|      if (!realPath) return undefined;\n      void inside; void memoryRoot; void journalRoot;
the writer writes through a link|packages/mindstone-core/src/memory/experiential-weights.ts|    if (linkStat.isSymbolicLink()) throw|    if (linkStat.isSymbolicLink() && false) throw
old cap keys never pruned|packages/mindstone-core/src/memory/experiential-weights.ts|  if (!entry.caps) return;\n  const oldest|  if (!entry.caps {PIPE}{PIPE} CAP_KEEP_DAYS > 0) return;\n  const oldest
empty sidecar entries never dropped|packages/mindstone-core/src/memory/experiential-weights.ts|    if (!entry.fields && !entry.caps && !entry.lastRecalled) delete state.memories[id];|    void id;
old last recalls never dropped|packages/mindstone-core/src/memory/experiential-weights.ts|    if (entry.lastRecalled && !(Date.parse|    if (LAST_RECALLED_KEEP_DAYS < 0 && entry.lastRecalled && !(Date.parse
memory_feedback offered with the agent's saves off|packages/mindstone-gateway/src/experiential-weighting.ts|  if (config?.memory?.agentSaves?.enabled === false) return [];\n|  void config?.memory?.agentSaves;\n
memory_feedback per-turn cap removed|packages/mindstone-gateway/src/experiential-weighting.ts|      if (calls > MEMORY_FEEDBACK_MAX_PER_TURN) return refuse("over_cap");|      if (calls > MEMORY_FEEDBACK_MAX_PER_TURN && false) return refuse("over_cap");
the weights views show the turn id|packages/mindstone-gateway/src/agent-data-routes.ts|function weightChangeView(entry: { ts: string; source: string; changes: Record<string, unknown>; reason?: string }): Record<string, unknown> {{AND}  return { at: entry.ts, source: entry.source, changes: entry.changes, ...(entry.reason|function weightChangeView(entry: { ts: string; source: string; changes: Record<string, unknown>; reason?: string; turnId?: string }): Record<string, unknown> {{AND}  return { at: entry.ts, source: entry.source, changes: entry.changes, turnId: entry.turnId, ...(entry.reason
doctor silent on an unreadable state|packages/mindstone-core/src/doctor/doctor.ts|  if (stateProblem) {|  if (stateProblem && false) {
the when-to-use line without "just mentioned"|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|, not when just mentioned||
Q: no trusted marker, so the user is taken from metadata.sessionKey|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}  return weightingCallerKey(isConsoleOwnerTurn(metadata) && user instanceof ConsoleOwnerUser ? user.userId : undefined);|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}  return isConsoleOwnerTurn(metadata) && user instanceof ConsoleOwnerUser ? weightingCallerKey(user.userId) : memoryOwnerKeyOfSession(typeof metadata?.sessionKey === "string" ? metadata.sessionKey : undefined) ?? INSTALL_OWNER_KEY;
L2: a read takes its owner from the turn's session key|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}callerKey: weightingCallerKeyOfTurn(input.metadata), documentId|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}callerKey: memoryOwnerKeyOfSession(input.sessionKey) ?? INSTALL_OWNER_KEY, documentId
L: a read is always the install owner's|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}callerKey: weightingCallerKeyOfTurn(input.metadata), documentId|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}callerKey: INSTALL_OWNER_KEY, documentId
I: the use check takes its owner from the session key|packages/mindstone-gateway/src/experiential-weighting.ts|  weightingConversationKey,\n{AND}    const ownerKey = turn.callerKey;|  weightingConversationKey,\n  memoryOwnerKeyOfSession,\n{AND}    const ownerKey = memoryOwnerKeyOfSession(turn.sessionKey) ?? turn.callerKey;
K: the use check is always the install owner's|packages/mindstone-gateway/src/index.ts|  memoryOwnerKeyOfSession,\n{AND}          callerKey: weightingCallerKeyOfTurn(input.metadata),\n          injected:|  memoryOwnerKeyOfSession,\n  INSTALL_OWNER_KEY,\n{AND}          callerKey: INSTALL_OWNER_KEY,\n          injected:
M: undo accepts any undone copy|packages/mindstone-core/src/memory/learning.ts|existsSync(undone) ? accepted(undone) : true;|existsSync(undone) ? true : true;
E: added front-matter lines get no CR|packages/mindstone-core/src/memory/experiential-weights.ts|, cr: eol === |, cr: false && eol === 
a hard-linked file is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|      try { if (lstatSync(path).nlink > 1) return undefined; } catch { return undefined; }|      void 0;
last recall recorded on the manual search|packages/mindstone-core/src/memory/search-tool.ts|import { logRecallUsage } from "./recall-usage.js";{AND}  logRecallUsage("manual",|import { logRecallUsage } from "./recall-usage.js";\nimport { recordLastRecalled as mutantRecord } from "./experiential-weights.js";{AND}  try { mutantRecord(matched.slice(0, shown).map((entry, i) => ({ memoryId: entry.hit.sourceId {PIPE}{PIPE} entry.hit.id, kind: entry.hit.kind, rank: i + 1, similarity: 0.5, score: 0.5 })), { callerKey: "" }); } catch { /* mutant */ }\n  logRecallUsage("manual",
the last recall shown past the owner rule (on the 404)|packages/mindstone-gateway/src/agent-data-routes.ts|    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found" } };|    return { status: 404, body: { ok: false, error: NO_WEIGHABLE_MEMORY, code: "memory_not_found", lastRecalled: readLastRecalled([id.replace(/#\d+$/, "")], { paths: store.paths }).get(id.replace(/#\d+$/, "")) } };
a last-recall write that throws into the turn|packages/mindstone-gateway/src/index.ts|  setImmediate(() => {\n    try {\n      recordLastRecalled(recalled, { callerKey: turn.callerKey, config: turn.config, paths: turn.paths });|  recordLastRecalled(recalled, { callerKey: turn.callerKey, config: turn.config, paths: turn.paths });\n  setImmediate(() => {\n    try {
53: an unreadable sidecar overwritten by the last-recall write|packages/mindstone-core/src/memory/experiential-weights.ts|  const state = readSidecar(paths, true);\n  for (const [memoryId, hit] of best) {|  const state = readSidecar(paths, false);\n  for (const [memoryId, hit] of best) {
M1: the last recall's similarity is the final score|packages/mindstone-gateway/src/index.ts|similarity: hit.metadata?.providerScore, score: hit.score }));|similarity: hit.score, score: hit.score }));
M2: the last recall's rank always 1|packages/mindstone-gateway/src/index.ts|rank: hit.metadata?.scriRank, similarity|rank: 1, similarity
M4: a memory recalled as two chunks recorded by its last chunk, not its best rank|packages/mindstone-core/src/memory/experiential-weights.ts|    if (before && before.rank <= hit.rank) continue;\n|    void before;\n
M5: the last recall's similarity and score swapped|packages/mindstone-gateway/src/index.ts|similarity: hit.metadata?.providerScore, score: hit.score }));|similarity: hit.score, score: hit.metadata?.providerScore }));
A-N1: the last recall recorded past the owner rule|packages/mindstone-core/src/memory/experiential-weights.ts|    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, options.callerKey) {PIPE}{PIPE} UNSAFE_IDS.has(memory.memoryId)) continue;|    if (!memory {PIPE}{PIPE} UNSAFE_IDS.has(memory.memoryId)) continue;
A-N3: a last recall read under Object's own names|packages/mindstone-core/src/memory/experiential-weights.ts|    if (typeof id !== "string" {PIPE}{PIPE} UNSAFE_IDS.has(id) {PIPE}{PIPE} !Object.hasOwn(state.memories, id)) continue;|    if (typeof id !== "string") continue;
A-N5: a last recall of the wrong types read as recorded|packages/mindstone-core/src/memory/experiential-weights.ts|    const last = validLastRecalled(state.memories[id]?.lastRecalled);|    const last = state.memories[id]?.lastRecalled;\n    void validLastRecalled;
OF1: the owner's helped writes no count|packages/mindstone-core/src/memory/experiential-weights.ts|{ hitsDelta: 1, lastApplied: now.toISOString() } : { preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason|{ hitsDelta: 0, lastApplied: now.toISOString() } : { preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason
OF2: the owner's prevented writes no count|packages/mindstone-core/src/memory/experiential-weights.ts|{ preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason|{ preventedDelta: 0, lastApplied: now.toISOString() };\n  const reason
OF3: the owner's prevented counted as a use|packages/mindstone-core/src/memory/experiential-weights.ts|{ preventedDelta: 1, lastApplied: now.toISOString() };\n  const reason|{ hitsDelta: 1, lastApplied: now.toISOString() };\n  const reason
OF4: the owner's mark logged as the agent's|packages/mindstone-core/src/memory/experiential-weights.ts|{ paths, state, source: "owner", now, reason,|{ paths, state, source: "agent", now, reason,
OF5: the owner's cap removed|packages/mindstone-core/src/memory/experiential-weights.ts|  if (entry.caps?.[ownerCap]) return|  if (false) return
OF6: the owner's helped shares the use cap|packages/mindstone-core/src/memory/experiential-weights.ts|  return `owner-helped{PIPE}${useCapKey(conversationKey, now)}`;|  return useCapKey(conversationKey, now);
OF7: the owner's reason dropped|packages/mindstone-core/src/memory/experiential-weights.ts|  const reason: OwnerFeedbackReason = input.outcome === "helped" ? "owner_helped" : "owner_prevented";|  const reason = undefined;
OF8: the owner rule removed from the mark and the list|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }|    void 0;{AND}    if (!memory) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }
OF10: the mark and the list take the admin view rule|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }|    if (!adminMayManageMemory(memory, input.callerKey)) continue;{AND}    if (!memory {PIPE}{PIPE} !adminMayManageMemory(memory, callerKey)) return refused(404, { error: NO_MARKABLE_MEMORY, code: "memory_not_found" }
OF12: a mark on a memory that didn't come up in the conversation|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!cameUp.some((item) => item.memoryId === memory.memoryId)) return refused(404|    if (false) return refused(404
OF13: memory_feedback writes the owner source|packages/mindstone-gateway/src/experiential-weighting.ts|  recordAgentFeedback,\n{AND}        result = recordAgentFeedback({ memory, outcome, conversationKey, ...(turnId ? { turnId } : {}),|  recordAgentFeedback,\n  recordOwnerFeedback,\n{AND}        result = recordOwnerFeedback({ memory, outcome, conversationKey,
OF14: the agent's feedback logged as the owner's|packages/mindstone-core/src/memory/experiential-weights.ts|{ paths, state, source: "agent", now,|{ paths, state, source: "owner", now,
OF15: an outcome taken in any case|packages/mindstone-gateway/src/agent-data-routes.ts|  const outcome = body.outcome;|  const outcome = typeof body.outcome === "string" ? body.outcome.toLowerCase() : body.outcome;
OF16: memory_tool_found in the recall index|packages/mindstone-core/src/memory/sqlite-memory.ts|  "memory_tool_found",\n|  "memory_tool_found_x",\n
OF17: a memory found by the agent's search listed as read|packages/mindstone-gateway/src/agent-data-routes.ts|note(id, metadata.tool === "search" ? "searched" : "read", at)|note(id, metadata.tool === "search" ? "read" : "read", at)
OF18: a listed memory said not markable|packages/mindstone-gateway/src/agent-data-routes.ts|    item.canMark = true;|    item.canMark = !seen.how.has("injected");
OF19: the person's route follows the agent's switch|packages/mindstone-gateway/src/agent-data-routes.ts|    const callerKey = markCallerKey(store, input.userId);\n    const classification|    if (loaded.config?.memory?.experientialWeighting?.agentFeedback === false) return refused(404, { error: NO_MARKABLE_MEMORY }, { reason: "off", target: "memory_feedback" });\n    const callerKey = markCallerKey(store, input.userId);\n    const classification
OF20: the search's finds not recorded|packages/mindstone-gateway/src/memory-tools.ts|    if (!onFound {PIPE}{PIPE} ids.length === 0) return;|    if (!onFound {PIPE}{PIPE} ids.length === 0 {PIPE}{PIPE} tool === "search") return;
OF21: another person's memory listed in a conversation's memories|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;|    void 0;
OF25: the install's chat-derived memory listed for an admin|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;|    if (memory.class === "chat" && memory.ownerKey !== input.callerKey && memory.ownerKey !== INSTALL_OWNER_KEY) continue;
OF26: an unmarkable memory listed with canMark false|packages/mindstone-gateway/src/agent-data-routes.ts|    if (!mayWeighMemory(memory, input.callerKey)) continue;{AND}    item.canMark = true;|    if (memory.class === "chat" && memory.ownerKey !== input.callerKey && memory.ownerKey !== INSTALL_OWNER_KEY) continue;{AND}    item.canMark = mayWeighMemory(memory, input.callerKey);
OF22: the owner's helped also takes the use cap|packages/mindstone-core/src/memory/experiential-weights.ts|  (entry.caps ??= {})[ownerCap] = true;|  (entry.caps ??= {})[ownerCap] = true;\n  if (input.outcome === "helped") (entry.caps ??= {})[useCapKey(input.conversationKey, now)] = true;
OF23: the owner's prevented also takes the agent's prevented cap|packages/mindstone-core/src/memory/experiential-weights.ts|  (entry.caps ??= {})[ownerCap] = true;|  (entry.caps ??= {})[ownerCap] = true;\n  if (input.outcome === "prevented") (entry.caps ??= {})[preventedCapKey(input.conversationKey, now)] = true;
OF24: a kb local document weighable|packages/mindstone-core/src/memory/experiential-weights.ts|    if (local.has(id) && local.get(id)!.kind !== "kb") return|    if (local.has(id)) return
EOT

killed=0
survived=()
broken=()
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  # Mutants in the scripts (the probe script, the bar, the sets' check, the trial report), the docs (the bar sentence)
  # and the README (what it says has passed) are put back too.
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
  rsync -a "${PROJECT_ROOT}/docs/" "${WORK}/tree/docs/"
  cp "${PROJECT_ROOT}/README.md" "${WORK}/tree/README.md"
}
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  restore
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  # The parse sweep: a script mutant must parse (a TypeScript one must build, below), so a kill is never a crash.
  if [[ "${file}" == *.mjs ]] && ! node --check "${WORK}/tree/${file}" 2>"${WORK}/check.log"; then broken+=("${name} (does not parse)"); cat "${WORK}/check.log"; continue; fi
  if [[ "${file}" == *.sh ]] && ! bash -n "${WORK}/tree/${file}" 2>"${WORK}/check.log"; then broken+=("${name} (does not parse)"); cat "${WORK}/check.log"; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
src = sys.argv[1]
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
# Type-only text (an annotation, an import tsc drops) can't be found in the build: only the last part is checked.
text = norm(open(built).read())
find, replace = unescape(sys.argv[2].split("{AND}")[-1]), unescape(sys.argv[3].split("{AND}")[-1])
strip_types = lambda value: re.sub(r"\(h: MemoryHit\[\]\)", "(h)", value)
if norm(strip_types(replace)) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(strip_types(replace)).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, gateway G*, the trial report R*), each with its letters (G20m, U7d, U7f-b), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [UGRP][0-9]+[a-z]?(-[a-z])?' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish experiential-weighting "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Experiential weighting mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Experiential weighting mutation check passed: all ${killed} mutants killed."
