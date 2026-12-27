#!/usr/bin/env bash
# Mutation check for removed agents (#675, smoke-agent-removed.sh): each rule is broken in a copy of the tree, the copy
# is built, and the smoke (run with AG5_CONTINUE=1, so every failing check is reported) must fail on the check named
# for that mutant. A failure only on some other check does not count as a kill, and neither does a smoke that stopped
# before its end (a crash is not a kill).
#   - Parse sweep first: every mutant (whatever the filter) is applied to its file in memory, its text to find must
#     occur exactly once, and the result must parse as TypeScript (a mutant of a document, such as the API reference,
#     is only applied). One that doesn't fails this check before anything runs.
#   - Every mutant run must build, and the built file must hold the mutant (one that doesn't is a failure, never a kill).
#   - AG5_MUTANTS="<full name>;<full name>" runs only those (exact names); AG5_MUTANT_RANGE="<first>-<last>" runs those
#     by their place in the table (1-based). A filter that matches no mutant fails this check.
# The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor read-only;
# the build writes only packages/*/dist in the copy, and a check at the end fails if any file under the real
# node_modules or vendor changed during the run. Binds the smoke's ports (base+160 and base+161, with
# MINDSTONE_SMOKE_PORT_BASE, and inside MINDSTONE_SMOKE_PORT_LO to MINDSTONE_SMOKE_PORT_HI when set), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-removed-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Removed agents mutation check =="
MARKER="${WORK}/started"
: >"${MARKER}"

# name | the check that must fail (its id) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|")
# | replacement. A mutant with two edits in one file separates them with {AND} in both the find and the replacement.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the Console's chat runs a removed agent as default|T1|packages/mindstone-gateway/src/index.ts|removedEntry && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk === true)) removed =|removedEntry && Date.now() < 0 && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk === true)) removed =
the check reads the resolved id, not the one named|T1|packages/mindstone-gateway/src/index.ts|    const removedEntry = removedAgentFor(config, namedAgentId);|    const removedEntry = removedAgentFor(config, agentId);
a streamed request gets the notice as JSON|T1|packages/mindstone-gateway/src/index.ts|        if (input.stream === true) {\n          sendOpenAiStream(res, { id: noticeId|        if (input.stream === true && Date.now() < 0) {\n          sendOpenAiStream(res, { id: noticeId
the chat completions route runs a removed agent|T1|packages/mindstone-gateway/src/index.ts|    if (caller.removed) {\n      logAgentRemoved("openai-chat-completions"|    if (caller.removed && Date.now() < 0) {\n      logAgentRemoved("openai-chat-completions"
a direct caller gets the reply form|T1c|packages/mindstone-gateway/src/index.ts|      if (roleHeaderSentOf(req)) {\n        const noticeId|      if (roleHeaderSentOf(req) {PIPE}{PIPE} Date.now() > 0) {\n        const noticeId
the refusal has no code|T1c|packages/mindstone-core/src/config/removed-agents.ts|  return { code: AGENT_REMOVED_CODE, text:|  return { code: "", text:
a User is never told an agent was removed|T1b|packages/mindstone-gateway/src/index.ts|removedEntry && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk === true)) removed =|removedEntry && (audience === "owner")) removed =
the removal records who could ask after the lists are cleared|T1b|packages/mindstone-gateway/src/agents-write.ts|  const usersCouldAsk = mayAddressAgent(current, id, "non_owner");\n  removeAgentEverywhere(next, id);|  removeAgentEverywhere(next, id);\n  const usersCouldAsk = mayAddressAgent(next, id, "non_owner");
a removed Admins-only agent's name reaches a User|T1f|packages/mindstone-gateway/src/index.ts|removedEntry && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk === true)) removed =|removedEntry && (audience === "owner" {PIPE}{PIPE} true)) removed =
an entry recorded before usersCouldAsk reaches a User|T1f|packages/mindstone-gateway/src/index.ts|removedEntry && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk === true)) removed =|removedEntry && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk !== false)) removed =
the owner is told only about an agent Users could use|T1g|packages/mindstone-gateway/src/index.ts|removedEntry && (audience === "owner" {PIPE}{PIPE} removedEntry.usersCouldAsk === true)) removed =|removedEntry && (removedEntry.usersCouldAsk === true)) removed =
the removed check runs before the request's identity checks|T1e|packages/mindstone-gateway/src/index.ts|  if (audience !== "owner" && !forwarded.userId) return { error: "a Console user's turn needs x-mindstone-user-id" };\n{AND}  const caller = turnCallerOf(forwarded, roleHeaderSent);|{AND}  if (audience !== "owner" && !forwarded.userId && !removed) return { error: "a Console user's turn needs x-mindstone-user-id" };\n  const caller = turnCallerOf(forwarded, roleHeaderSent);
the Responses route runs a removed agent|T2|packages/mindstone-gateway/src/index.ts|    if (caller.removed) {\n      logAgentRemoved("openai-responses"|    if (caller.removed && Date.now() < 0) {\n      logAgentRemoved("openai-responses"
/chat/send runs a removed agent|T3|packages/mindstone-gateway/src/index.ts|    if (restRemoved) {|    if (restRemoved && Date.now() < 0) {
a refused /chat/send still stores the message|T3|packages/mindstone-gateway/src/index.ts|    if (restRemoved) {\n      logAgentRemoved("gateway-rest", agentId);|    if (restRemoved) {\n      appendTranscriptEntry({ sessionKey, agentId, role: "user", text, source }, { paths: store.paths });\n      logAgentRemoved("gateway-rest", agentId);
RPC chat.send runs a removed agent|T4|packages/mindstone-gateway/src/index.ts|    if (rpcRemoved) {|    if (rpcRemoved && Date.now() < 0) {
an App Engine run of a removed agent runs|T5|packages/mindstone-gateway/src/index.ts|    if (appRemoved) {|    if (appRemoved && Date.now() < 0) {
a connector answers as a removed agent|T6|packages/mindstone-gateway/src/index.ts|  if (connectorRemoved) {|  if (connectorRemoved && Date.now() < 0) {
a connector stores the message before refusing|T6|packages/mindstone-gateway/src/index.ts|    if (!trigger.respond) return;\n    // Nothing is stored for a refused turn|    appendTranscriptEntry({ sessionKey: connectorSessionKey({ config: ctx.config, connectorId, agentId, message }), agentId, role: "user", text: message.text, source: connectorTranscriptSource({ connectorId, message }) }, { paths: store.paths });\n    if (!trigger.respond) return;\n    // Nothing is stored for a refused turn
an untriggered connector message gets the notice|T6|packages/mindstone-gateway/src/index.ts|    if (!trigger.respond) return;\n    // Nothing is stored for a refused turn|    // Nothing is stored for a refused turn
the connector's status doesn't name the removal|T6|packages/mindstone-gateway/src/index.ts|was removed (${shownInMessage(agentId, 64)}); make another agent the default|can't answer; make another agent the default
a delegated child runs as a removed agent|T7|packages/mindstone-gateway/src/index.ts|  if (childRemoved) {|  if (childRemoved && Date.now() < 0) {
the child's check reads the asking turn's config|T7|packages/mindstone-gateway/src/index.ts|removedAgentFor(currentConfig.error ? parent.config : currentConfig.config, input.agentId)|removedAgentFor(currentConfig.error ? parent.config : parent.config, input.agentId)
the delegate tool answers a removed agent as a failed child|T7|packages/mindstone-gateway/src/delegate.ts|        if (!outcome.ok && outcome.code === "agent_removed") return result(outcome.reason,|        if (!outcome.ok && outcome.code === "agent_removed" && Date.now() < 0) return result(outcome.reason,
an id never removed is refused|T8a|packages/mindstone-core/src/config/removed-agents.ts|  const entry = record.entries.find((candidate) => candidate.id === namedId);|  const entry = record.entries.find((candidate) => candidate.id === namedId) ?? { id: namedId };
a missing record is read as one that can't be read|T8a|packages/mindstone-core/src/config/removed-agents.ts|    if (code === "ENOENT") return { ok: true, entries: [] };|    if (code === "ENOENT") return { ok: false, error: "it is missing" };
a re-added agent stays refused|T8b|packages/mindstone-core/src/config/removed-agents.ts|  if (config?.agents && Object.prototype.hasOwnProperty.call(config.agents, namedId)) return { state: "none" };|  if (Date.now() < 0) return { state: "none" };
ids are matched in one case|T8d|packages/mindstone-core/src/config/removed-agents.ts|  const entry = record.entries.find((candidate) => candidate.id === namedId);|  const entry = record.entries.find((candidate) => candidate.id.toLowerCase() === namedId.toLowerCase());
a title request is refused after an agent called title is removed|T8e|packages/mindstone-gateway/src/index.ts|  if (!isTitleRequest(config, input.model) && !isSummaryRequest(config, input.model)) {\n    const namedAgentId|  if (input.model !== null) {\n    const namedAgentId
an unreadable record ends the turn|T9|packages/mindstone-gateway/src/index.ts|  if (found.state === "unreadable") {|  if (found.state === "unreadable" && Date.now() > 0) throw new Error("the record can't be read");\n  if (found.state === "unreadable") {
an unreadable record is not logged|T9|packages/mindstone-gateway/src/index.ts|      console.warn(`[mindstone] the record of removed agents|      if (Date.now() < 0) console.warn(`[mindstone] the record of removed agents
an unreadable record is logged on every turn|T9|packages/mindstone-gateway/src/index.ts|    if (!removedRecordWarned.has(found.error)) {|    if (!removedRecordWarned.has(found.error) {PIPE}{PIPE} Date.now() > 0) {
the doctor doesn't name an unreadable record|T9|packages/mindstone-core/src/doctor/doctor.ts|    if (!removedRecord.ok) check(|    if (!removedRecord.ok && Date.now() < 0) check(
the code is left out of the reference|T10|docs/gateway/API_REFERENCE.md|The code is `agent_removed` on every surface.|The code is `agent_remove` on every surface.
a refusal is not logged|T11|packages/mindstone-gateway/src/index.ts|  console.warn(`[mindstone] agent_removed: a |  if (Date.now() < 0) console.warn(`[mindstone] agent_removed: a 
removed-agent refusal omits the agent's name|T12|packages/mindstone-core/src/config/removed-agents.ts|  const name = shownName(entry);\n  return { code: AGENT_REMOVED_CODE|  const name = shownName({ id: entry.id });\n  return { code: AGENT_REMOVED_CODE
a removed agent's name is echoed unbounded|T12b|packages/mindstone-core/src/config/removed-agents.ts|  const shown = shownInMessage(name, AGENT_NAME_MAX_CHARS);|  const shown = name;
an entry with no name gives no refusal|T12c|packages/mindstone-core/src/config/removed-agents.ts|  return entry ? { state: "removed", entry } : { state: "none" };|  return entry && entry.name ? { state: "removed", entry } : { state: "none" };
the removed-agent refusal goes through the approval hold|T6|packages/mindstone-gateway/src/index.ts|    if (heldForApproval) return;|    void heldForApproval;
the held refusal is logged without the hold|T6|packages/mindstone-gateway/src/index.ts|heldForApproval ? "reply not sent: approval_required" : undefined);|undefined);
the connector's notice is marked a tool turn's post|T6|packages/mindstone-gateway/src/index.ts|      ownerTurn: false,\n      toolsAllowed: false,\n      replyText: removedAgentRefusal|      ownerTurn: isConnectorOwnerTurn({ config: ctx.config, connectorId, message }),\n      toolsAllowed: isConnectorToolSender({ config: ctx.config, connectorId, message }),\n      replyText: removedAgentRefusal
a refused delegate call still writes the child's task|T7|packages/mindstone-gateway/src/index.ts|  if (childRemoved) {\n    logAgentRemoved("delegate", input.agentId);|  if (childRemoved) {\n    appendTranscriptEntry({ sessionKey: delegateChildSessionKey(parent.sessionKey, input.agentId), agentId: input.agentId, role: "user", text: input.task }, { paths: parent.paths });\n    logAgentRemoved("delegate", input.agentId);
metadata.agentId is not read as the named agent|T1d|packages/mindstone-gateway/src/index.ts|typeof metadata.agentId === "string" && metadata.agentId ? metadata.agentId : /^mindstone\/|/^mindstone\/
an oversized record is read|T9|packages/mindstone-core/src/config/removed-agents.ts|.size > REMOVED_AGENTS_MAX_BYTES)|.size > REMOVED_AGENTS_MAX_BYTES * 64)
MU1 a User's id outside their list is answered by the default agent again (#779)|T8a|packages/mindstone-gateway/src/index.ts|  if (audience !== "owner" && !removed && userNamesUnlistedId(|  if (false && audience !== "owner" && !removed && userNamesUnlistedId(
EOT

# One helper for the table (scripts written to the work folder, never run from stdin):
#   parse <table> <out.jsonl>          the rows as JSON lines { index, name, expect, file, finds, replaces }
#   sweep <mutants.jsonl> <root>       every mutant applies exactly once and parses as TypeScript; names are unique
#   select <mutants.jsonl> <out>       the filter's mutants (AG5_MUTANTS, AG5_MUTANT_RANGE); none matched fails
#   apply <row> <root>                 the mutant written into <root>'s copy of its file
#   inbuild <row> <root>               the built file holds the mutant
printf '%s' "${MUTANTS}" >"${WORK}/mutants.txt"
cat >"${WORK}/mutants.cjs" <<'JS'
const { readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const [command, a, b] = process.argv.slice(2);
const unescape = (text) => text.replace(/\\n/g, "\n").replace(/\{PIPE\}/g, "|");
const occurrences = (text, part) => (part ? text.split(part).length - 1 : 0);
const rows = (file) => readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const applied = (m, text) => {
  for (let k = 0; k < m.finds.length; k += 1) {
    if (occurrences(text, m.finds[k]) !== 1) return { error: `edit ${k + 1} occurs ${occurrences(text, m.finds[k])} times in ${m.file}` };
    text = text.replace(m.finds[k], () => m.replaces[k]);
  }
  return { text };
};
if (command === "parse") {
  const lines = readFileSync(a, "utf8").split("\n").filter((line) => line.trim());
  const out = lines.map((line, i) => {
    const fields = line.split("|");
    if (fields.length !== 5) { console.error(`mutant row ${i + 1} has ${fields.length} fields, not 5: ${line.slice(0, 80)}`); process.exit(1); }
    const [name, expect, file, find, replace] = fields;
    return JSON.stringify({ index: i + 1, name, expect, file, finds: find.split("{AND}").map(unescape), replaces: replace.split("{AND}").map(unescape) });
  });
  if (out.length === 0) { console.error("no mutants in the table"); process.exit(1); }
  writeFileSync(b, out.join("\n") + "\n");
} else if (command === "sweep") {
  const ts = require(join(b, "node_modules", "typescript"));
  const problems = [];
  const names = new Set();
  for (const m of rows(a)) {
    if (names.has(m.name)) problems.push(`two mutants are named "${m.name}"`);
    names.add(m.name);
    if (!/^T\d+[a-g]?$/.test(m.expect)) problems.push(`${m.name}: its check "${m.expect}" is not a check id`);
    if (m.finds.length !== m.replaces.length) { problems.push(`${m.name}: the find and replacement have different numbers of edits`); continue; }
    const result = applied(m, readFileSync(join(b, m.file), "utf8"));
    if (result.error) { problems.push(`${m.name}: ${result.error}`); continue; }
    if (/\.(mjs|cjs|js)$/.test(m.file)) {
      // A script mutant: node's own parser on the mutated copy.
      const scratch = join(process.env.MUTANT_PARSE_DIR, `parse-${m.index}${m.file.slice(m.file.lastIndexOf("."))}`);
      writeFileSync(scratch, result.text);
      const checked = require("node:child_process").spawnSync(process.execPath, ["--check", scratch], { encoding: "utf8" });
      if (checked.status !== 0) problems.push(`${m.name}: does not parse (node --check): ${(checked.stderr || "").split("\n").find(Boolean) ?? ""}`);
      continue;
    }
    if (!m.file.endsWith(".ts")) continue;
    const out = ts.transpileModule(result.text, { reportDiagnostics: true, fileName: m.file, compilerOptions: { module: ts.ModuleKind.NodeNext, target: ts.ScriptTarget.ES2022 } });
    const errors = (out.diagnostics ?? []).filter((d) => d.category === ts.DiagnosticCategory.Error);
    if (errors.length) problems.push(`${m.name}: does not parse: ${ts.flattenDiagnosticMessageText(errors[0].messageText, " ")}`);
  }
  if (problems.length) { console.error(problems.join("\n")); process.exit(1); }
  console.log(`parse sweep: all ${names.size} mutants apply once and parse`);
} else if (command === "select") {
  const all = rows(a);
  const names = process.env.AG5_MUTANTS ? process.env.AG5_MUTANTS.split(";").map((name) => name.trim()).filter(Boolean) : undefined;
  const range = process.env.AG5_MUTANT_RANGE ? /^(\d+)-(\d+)$/.exec(process.env.AG5_MUTANT_RANGE) : undefined;
  if (process.env.AG5_MUTANT_RANGE && !range) { console.error(`AG5_MUTANT_RANGE must be <first>-<last>: ${process.env.AG5_MUTANT_RANGE}`); process.exit(1); }
  const unknown = (names ?? []).filter((name) => !all.some((m) => m.name === name));
  if (unknown.length) { console.error(`no mutant is named: ${unknown.join("; ")}`); process.exit(1); }
  const selected = all.filter((m) => (!names || names.includes(m.name)) && (!range || (m.index >= Number(range[1]) && m.index <= Number(range[2]))));
  if (selected.length === 0) { console.error("the filter matches no mutant"); process.exit(1); }
  writeFileSync(b, selected.map((m) => JSON.stringify(m)).join("\n") + "\n");
  console.log(`running ${selected.length} of ${all.length} mutants`);
} else if (command === "apply") {
  const m = JSON.parse(a);
  const path = join(b, m.file);
  const result = applied(m, readFileSync(path, "utf8"));
  if (result.error) { console.error(result.error); process.exit(1); }
  writeFileSync(path, result.text);
} else if (command === "inbuild") {
  const m = JSON.parse(a);
  // A TypeScript file is checked in its build; any other file (a document) is used as it is.
  const built = m.file.endsWith(".ts") ? join(b, m.file).replace("/src/", "/dist/").replace(/\.ts$/, ".js") : join(b, m.file);
  const norm = (value) => value.replace(/\s+/g, " ").trim();
  const text = norm(readFileSync(built, "utf8"));
  const replaces = m.replaces.map(norm);
  // Each replacement is in the build, and no original it took out is left more often than the replacements put it back.
  const missing = replaces.filter((replace) => replace && !text.includes(replace));
  const left = m.finds.map(norm).filter((find) => occurrences(text, find) > replaces.reduce((sum, replace) => sum + occurrences(replace, find), 0));
  if (missing.length || left.length) { console.error(`missing: ${missing.join(" / ").slice(0, 200)}; left: ${left.join(" / ").slice(0, 200)}`); process.exit(1); }
} else {
  console.error(`unknown command: ${command}`);
  process.exit(1);
}
JS
node "${WORK}/mutants.cjs" parse "${WORK}/mutants.txt" "${WORK}/mutants.jsonl"

# The parse sweep: every mutant's edits apply exactly once and the result parses as TypeScript. And the smoke parses.
bash -n "${PROJECT_ROOT}/scripts/smoke-agent-removed.sh" || { echo "the smoke does not parse (bash -n)"; exit 1; }
# In anchors-only mode the loop below names each stale anchor by its mutant, so the sweep would only stop it early.
mkdir -p "${WORK}/parse"
anchors_only || MUTANT_PARSE_DIR="${WORK}/parse" node "${WORK}/mutants.cjs" sweep "${WORK}/mutants.jsonl" "${PROJECT_ROOT}" || { echo "the parse sweep failed"; exit 1; }
# Which mutants run: all, or the filter's. A filter that matches nothing fails.
node "${WORK}/mutants.cjs" select "${WORK}/mutants.jsonl" "${WORK}/selected.jsonl" || exit 1

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
# The workspace packages resolve to the copy's own packages (its build output), never the real tree's.
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 AG5_CONTINUE=1 ./scripts/smoke-agent-removed.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: the removed-agents smoke" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

killed=0
total=0
survived=()
broken=()
while IFS= read -r row; do
  [[ -n "${row}" ]] || continue
  name="$(node -e 'console.log(JSON.parse(process.argv[1]).name)' "${row}")"
  expect="$(node -e 'console.log(JSON.parse(process.argv[1]).expect)' "${row}")"
  total=$((total + 1))
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/docs/" "${WORK}/tree/docs/"
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
  if ! node "${WORK}/mutants.cjs" apply "${row}" "${WORK}/tree"; then
    anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); echo "BROKEN: ${name} (text not found once)"; continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); echo "BROKEN: ${name} (does not build)"; tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: each replacement is in the built file, and each original that it removed is not.
  if ! node "${WORK}/mutants.cjs" inbuild "${row}" "${WORK}/tree"; then
    broken+=("${name} (not in the build)"); echo "BROKEN: ${name} (not in the build)"; continue
  fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif ! grep -q "^Failed checks:" "${WORK}/smoke.log"; then
    survived+=("${name} (the smoke stopped before its end: a crash is not a kill)")
    echo "SURVIVED: ${name} (crashed)"; tail -5 "${WORK}/smoke.log"
  elif grep -q "^FAIL ${expect}: " "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}] ($(grep -m1 "^FAIL ${expect}: " "${WORK}/smoke.log" | cut -c1-140))"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "SURVIVED: ${name} (failed on: $(grep -oE '^FAIL T[0-9]+[a-g]?' "${WORK}/smoke.log" | sort -u | tr '\n' ' '))"
  fi
done <"${WORK}/selected.jsonl"
if anchors_only; then anchors_finish agent-removed "exactly once"; fi

# Nothing under the real node_modules or vendor may change: the copy only links them.
changed="$(find "${PROJECT_ROOT}/node_modules" "${PROJECT_ROOT}/vendor" -newer "${MARKER}" -type f 2>/dev/null | head -5)"
if [[ -n "${changed}" ]]; then echo "a file under the real node_modules or vendor changed during the run:"; echo "${changed}"; exit 1; fi

echo "killed ${killed} of ${total}"
if [[ ${total} -eq 0 ]]; then echo "no mutants ran"; exit 1; fi
if [[ -n "${survived[*]+x}" || -n "${broken[*]+x}" ]]; then
  for item in ${survived[@]+"${survived[@]}"}; do echo "survived: ${item}" >&2; done
  for item in ${broken[@]+"${broken[@]}"}; do echo "broken: ${item}" >&2; done
  exit 1
fi
echo "PASS: every mutant parses, builds and is killed by the check named for it (${killed}/${total})"
