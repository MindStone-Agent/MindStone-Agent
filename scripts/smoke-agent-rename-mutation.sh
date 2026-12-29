#!/usr/bin/env bash
# Mutation check for renaming the agent from chat (#543, smoke-agent-rename.sh): each rule is broken in a copy of the
# tree, the copy is built, and the smoke (run with AN1_CONTINUE=1, so every failing check is reported) must fail on the
# check named for that mutant. A failure only on some other check does not count as a kill, and neither does a smoke
# that stopped before its end (a crash is not a kill).
#   - Parse sweep first: every mutant (whatever the filter) is applied to its file in memory, its text to find must
#     occur exactly once, and the result must parse (TypeScript, or node --check for a script). One that doesn't fails
#     this check before anything runs.
#   - Every mutant run must build, and the built file must hold the mutant (one that doesn't is a failure, never a kill).
#   - AN1_MUTANTS="<full name>;<full name>" runs only those (exact names); AN1_MUTANT_RANGE="<first>-<last>" runs those
#     by their place in the table (1-based). A filter that matches no mutant fails this check.
# The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor read-only;
# the build writes only packages/*/dist in the copy, and a check at the end fails if any file under the real
# node_modules or vendor changed during the run. Binds the smoke's ports (base+160 to base+164, the base from
# MINDSTONE_SMOKE_PORT_BASE), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-rename-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent rename mutation check =="
MARKER="${WORK}/started"
: >"${MARKER}"

# name | the check that must fail (its id) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|")
# | replacement. A mutant with two edits in one file separates them with {AND} in both the find and the replacement.
# Each name says the guarantee the mutant takes away.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a name change is recorded as a persona card|R1|packages/mindstone-core/src/channels/approval.ts|          kind: "agent_rename",|          kind: "persona_create",
the stream holds no name fence opened with its JSON on the line|R10|packages/mindstone-core/src/channels/approval.ts|mindstone-(?:memory{PIPE}calendar{PIPE}persona{PIPE}skill{PIPE}network{PIPE}name)-proposal[ \t]*\{/i;|mindstone-(?:memory{PIPE}calendar{PIPE}persona{PIPE}skill{PIPE}network)-proposal[ \t]*\{/i;
an approve records the decision without writing the title|R2|packages/mindstone-core/src/channels/approval-actions.ts|    const written = options.renameAgent(action);|    const written = { undo: () => undefined };
a name change needs the advanced-settings permission|R2|packages/mindstone-gateway/src/index.ts|if ((kindNow === "skill_install" {PIPE}{PIPE} kindNow === "sandbox_egress") && !readAdminPermissions(paths.dataDir).advancedSettings) {\n      throw new ApprovalNeedsAdvanced(kindNow);|if ((kindNow === "skill_install" {PIPE}{PIPE} kindNow === "sandbox_egress" {PIPE}{PIPE} kindNow === "agent_rename") && !readAdminPermissions(paths.dataDir).advancedSettings) {\n      throw new ApprovalNeedsAdvanced(kindNow === "agent_rename" ? "sandbox_egress" : kindNow);
an approve also removes a persona named like the agent|R2|packages/mindstone-gateway/src/index.ts|  const renamed = rename.agentId;|  rmSync(join(paths.dataDir, "personas", rename.to.toLowerCase()), { recursive: true, force: true });\n  const renamed = rename.agentId;
an approve writes the title with its own code, not the shared writer|R3|packages/mindstone-gateway/src/index.ts|    return renameConfiguredAgent({ config, configError: false, configPath, paths }, config ?? {}, renamed, rename.to, { expectedName: rename.from, expectedIsPlaceholder: rename.fromIsPlaceholder === true });|    const own = join(dirname(configPath), String(Object(config?.agents?.[renamed]).identityPath));\n    const was = readFileSync(own, "utf-8");\n    writeFileSync(own, was.replace(/^# .*$/m, "# " + rename.to.trim()));\n    return { undo: () => writeFileSync(own, was) };
core reads a name by another rule than the Agents page|R3|packages/mindstone-core/src/channels/agent-rename.ts|const NAME_MAX = 80;|const NAME_MAX = 60;
gateway owner turns get no rename instruction|R4|packages/mindstone-gateway/src/index.ts|...(!delegateChild && gatewayRenameTarget(input.config, input.configPath, input.agentId) ? [AGENT_RENAME_PROPOSAL_INSTRUCTIONS] : [])|...[]
the persona instructions keep no name rule|R4|packages/mindstone-core/src/persona/create.ts|  "Never propose a persona just to carry a name. A name the user gives you is a name change, proposed on its own (its format is in your instructions where you can propose one), not a persona.",\n|
the formation prompt lets a persona carry the name|R4|packages/mindstone-core/src/chat/run.ts| A persona never carries your name: a name is proposed as a name change, on its own.",|",
a reject applies the name change|R5|packages/mindstone-gateway/src/index.ts|    return { ok: true, decision, rejected };|    if (rejected.kind === "agent_rename") approvedRename(rejected, readGatewayConfigFile(configPath).config, configPath, paths);\n    return { ok: true, decision, rejected };
non-owner turns may propose a name change|R6|packages/mindstone-gateway/src/index.ts|    const allowRename = input.audience === "owner" && !input.scope;|    const allowRename = !input.scope;
a delegated agent's reply is read for proposals|R6|packages/mindstone-gateway/src/index.ts|    const proposalDiscipline = delegateChild ? stripChildProposals(|    const proposalDiscipline = Date.now() < 0 ? stripChildProposals(
an App Engine run may propose a name change|R6|packages/mindstone-gateway/src/index.ts|    const allowRename = input.audience === "owner" && !input.scope;|    const allowRename = input.audience === "owner";
a scoped core turn may propose a name change|R6|packages/mindstone-core/src/chat/run.ts|    allowRename: ownerContext && !input.scope,|    allowRename: ownerContext,
a scoped core turn gets the rename instruction|R6|packages/mindstone-core/src/chat/run.ts|...(!input.scope && agentRenameTarget(|...(agentRenameTarget(
an approve also writes the agent's config entry|R7|packages/mindstone-gateway/src/index.ts|    return renameConfiguredAgent({ config, configError: false, configPath, paths }, config ?? {}, renamed, rename.to, { expectedName: rename.from, expectedIsPlaceholder: rename.fromIsPlaceholder === true });|    if (config?.agents?.[renamed]) writeFileSync(configPath, JSON.stringify({ ...config, agents: { ...config.agents, [renamed]: { ...config.agents[renamed], description: "renamed" } } }, null, 2));\n    return renameConfiguredAgent({ config, configError: false, configPath, paths }, config ?? {}, renamed, rename.to, { expectedName: rename.from, expectedIsPlaceholder: rename.fromIsPlaceholder === true });
an approve rewrites the identity body|R7|packages/mindstone-gateway/src/index.ts|    return renameConfiguredAgent({ config, configError: false, configPath, paths }, config ?? {}, renamed, rename.to, { expectedName: rename.from, expectedIsPlaceholder: rename.fromIsPlaceholder === true });|    const done = renameConfiguredAgent({ config, configError: false, configPath, paths }, config ?? {}, renamed, rename.to, { expectedName: rename.from, expectedIsPlaceholder: rename.fromIsPlaceholder === true });\n    writeFileSync(join(dirname(configPath), String(Object(config?.agents?.[renamed]).identityPath)), "# " + rename.to.trim() + String.fromCharCode(10));\n    return done;
an approve ignores the name it was proposed against|R8|packages/mindstone-gateway/src/agents-write.ts|(current.name !== options.expectedName {PIPE}{PIPE} (options.expectedIsPlaceholder|(Date.now() < 0 {PIPE}{PIPE} (options.expectedIsPlaceholder
an approve ignores whether the name was the stand-in|R8|packages/mindstone-gateway/src/agents-write.ts|(options.expectedIsPlaceholder !== undefined && current.nameIsPlaceholder !== options.expectedIsPlaceholder)|(Date.now() < 0)
an approve runs outside the admin write lock|R8|packages/mindstone-gateway/src/index.ts|  return withAdminWriteLock(async () => {\n    checkApprovalCaller(input.stillAllowed);\n    const current = readGatewayConfigFile(configPath).config;{AND}    return { result, ingestKey, config: current };\n  });\n}|  return (async () => {\n    checkApprovalCaller(input.stillAllowed);\n    const current = readGatewayConfigFile(configPath).config;{AND}    return { result, ingestKey, config: current };\n  })();\n}
the advanced-settings permission read before the lock (#308 review)|R8|packages/mindstone-gateway/src/index.ts|  const { store, configPath, paths } = input;\n  return withAdminWriteLock(async () => {{AND}kindNow === "sandbox_egress") && !readAdminPermissions(paths.dataDir).advancedSettings) {|  const { store, configPath, paths } = input;\n  const advancedBefore = readAdminPermissions(paths.dataDir).advancedSettings;\n  return withAdminWriteLock(async () => {{AND}kindNow === "sandbox_egress") && !advancedBefore) {
an approve without a rename writer writes the title itself|R9|packages/mindstone-core/src/channels/approval-actions.ts|import { changeSandboxEgressDomain, egressProposalRefusal, normalEgressHost, sandboxEgressAllowList } from "../security/egress-allow.js";{AND}    if (!options.renameAgent) {\n      throw new ApprovalActionError("Approve a name change on the Approvals page in the MindStone Console.", "no_rename_writer", 422);\n    }|import { changeSandboxEgressDomain, egressProposalRefusal, normalEgressHost, sandboxEgressAllowList } from "../security/egress-allow.js";\nimport { writeAgentIdentityTitle } from "../identity/agent-identity-file.js";{AND}    if (!options.renameAgent) {\n      const agents = Object(JSON.parse(readFileSync(String(options.configPath), "utf8"))).agents;\n      const fallback = writeAgentIdentityTitle({ configPath: String(options.configPath), identityPath: agents[action.rename.agentId]?.identityPath, name: action.rename.to });\n      options.renameAgent = () => ({ undo: fallback.ok ? fallback.undo : () => undefined });\n    }
a name block's extra field is not refused|R10|packages/mindstone-core/src/channels/agent-rename.ts|  if (extra.length) return { error:|  if (extra.length && Date.now() < 0) return { error:
the static check is dropped|R10|packages/mindstone-gateway/src/index.ts|  if (turnAgent !== "default" && rename.agentId !== turnAgent) throw|  if (Date.now() < 0) throw
an approve resolves the alias again|R10|packages/mindstone-gateway/src/index.ts|  const renamed = rename.agentId;|  const renamed = turnAgent === "default" ? String(renameTargetOf(config, turnAgent)) : rename.agentId;
the rename takes an agent the page no longer lists|R10|packages/mindstone-gateway/src/agents-write.ts|  if (options.expectedName !== undefined && (!listedAgentIds(config).includes(id) {PIPE}{PIPE} isReservedAgentId(id))) refuse(409, "agent_gone", AGENT_GONE_TEXT);|  if (Date.now() < 0) refuse(409, "agent_gone", AGENT_GONE_TEXT);
a turn on default doesn't reach its alias|R10|packages/mindstone-core/src/channels/agent-rename.ts|  if (id === "default" && typeof alias === "string" && alias !== "default" && listedConfiguredAgent(config, alias)) return alias;\n|
a proposal skips the name rule|R11|packages/mindstone-core/src/channels/agent-rename.ts|  if (problem) return { error: plainReason(problem), onPurpose: false };|  if (problem && Date.now() < 0) return { error: plainReason(problem), onPurpose: false };
an approve skips the name rule|R11|packages/mindstone-gateway/src/agents-write.ts|  const name = checkName(value);|  const name = String(value).trim();
an approve compares names in one case|R11|packages/mindstone-gateway/src/agents-write.ts|  return views.some((view) => view.id !== except && agentNameKey(view.name) === key);|  return views.some((view) => view.id !== except && view.name.trim() === name.trim());
names are compared with the emoji presentation selector|R11|packages/mindstone-core/src/config/agent-name.ts|.normalize("NFKC").replace(/\uFE0F/g, "").toLowerCase();|.normalize("NFKC").toLowerCase();
Default MindStone Agent is taken as a name|R11|packages/mindstone-core/src/config/agent-name.ts|/^(?:default )?mindstone agent(?: identity pending)?$/i|/^mindstone agent(?: identity pending)?$/i
a name may hold characters that draw nothing|R11|packages/mindstone-core/src/config/agent-name.ts|  if (NAME_INVISIBLE.test(value)) return|  if (Date.now() < 0) return
a single U+FE0F after an emoji is refused|R11|packages/mindstone-core/src/config/agent-name.ts|(?<!\p{Extended_Pictographic})\uFE0F{PIPE}(?!\uFE0F)\p{Default_Ignorable_Code_Point}|\p{Default_Ignorable_Code_Point}
a name of combining marks alone is taken|R11|packages/mindstone-core/src/config/agent-name.ts|  if (NAME_ONLY_MARKS.test(value.trim())) return|  if (Date.now() < 0) return
combining marks with spaces between are taken as a name|R11|packages/mindstone-core/src/config/agent-name.ts|/^[\p{M}\s]+$/u|/^\p{M}+$/u
an existing name the rule now refuses blocks a save|R11|packages/mindstone-gateway/src/agents-write.ts|  if (typeof value === "string" && value.trim() === current.name && !current.nameIsPlaceholder) return undefined;|  if (Date.now() < 0) return undefined;
setup's title in full-width letters is taken as a name|R11|packages/mindstone-core/src/config/agent-name.ts|  if (SETUP_AGENT_TITLE.test(value.trim().normalize("NFKC"))) return|  if (SETUP_AGENT_TITLE.test(value.trim())) return
a failed decision leaves the new title|R12|packages/mindstone-core/src/channels/approval-actions.ts|      if (store.get(action.id)?.status !== "approved") written.undo();|      void written;
a second name change is recorded while one waits|R13|packages/mindstone-core/src/channels/approval.ts|        : pendingRenames >= MAX_PENDING_RENAMES|        : pendingRenames > MAX_PENDING_RENAMES
an approved name change is audited with its name|R14|packages/mindstone-gateway/src/index.ts|...(renamed ? { agentId: renamed } : {}), ...viaAudit });|...(renamed ? { agentId: renamed, name: action.rename?.to } : {}), ...viaAudit });
the name change notes are not taken out of a copied reply|R15|packages/mindstone-core/src/channels/gateway-notes.ts|PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, RENAME_WAITING_NOTE, RENAME_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE];|PROPOSALS_NOT_FROM_THIS_CHAT_NOTE];
a User agent's turn may propose a name change|R16|packages/mindstone-gateway/src/index.ts|    const allowRename = input.audience === "owner" && !input.scope;|    const allowRename = (input.audience === "owner" {PIPE}{PIPE} input.audience === "agent_owner") && !input.scope;
the eval set takes an unknown proposal kind|E1|scripts/tool-use-eval-score.mjs|const kindOk = (kind) => typeof kind === "string" && EVAL_PROPOSAL_KINDS.includes(kind);|const kindOk = (kind) => typeof kind === "string";
a proposals case with no tools is never recorded|E2|scripts/eval-tool-use.mjs|        if ((offered.length === 0 && !turn?.case?.proposals) {PIPE}{PIPE} !turn) {|        if (offered.length === 0 {PIPE}{PIPE} !turn) {
the harness reads proposals from every session|E3|scripts/eval-tool-use.mjs|      if (!String(entry.sessionKey ?? "").endsWith(`:${conversationId}`)) continue;\n|      void conversationId;\n
the scorer counts a card of any kind as the expected one|E3|scripts/tool-use-eval-score.mjs|  if (!recorded.includes(proposals.expected)) return|  if (!recorded.length) return
the scorer ignores the kinds a case forbids|E3|scripts/tool-use-eval-score.mjs|  const forbidden = (proposals.notExpected ?? []).filter((kind) => recorded.includes(kind));|  const forbidden = [];
EOT

# One helper for the table (scripts written to the work folder, never run from stdin):
#   parse <table> <out.jsonl>          the rows as JSON lines { index, name, expect, file, finds, replaces }
#   sweep <mutants.jsonl> <root>       every mutant applies exactly once and parses as TypeScript; names are unique
#   select <mutants.jsonl> <out>       the filter's mutants (AN1_MUTANTS, AN1_MUTANT_RANGE); none matched fails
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
    if (!/^(R\d+|E\d+)$/.test(m.expect)) problems.push(`${m.name}: its check "${m.expect}" is not a check id`);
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
  const names = process.env.AN1_MUTANTS ? process.env.AN1_MUTANTS.split(";").map((name) => name.trim()).filter(Boolean) : undefined;
  const range = process.env.AN1_MUTANT_RANGE ? /^(\d+)-(\d+)$/.exec(process.env.AN1_MUTANT_RANGE) : undefined;
  if (process.env.AN1_MUTANT_RANGE && !range) { console.error(`AN1_MUTANT_RANGE must be <first>-<last>: ${process.env.AN1_MUTANT_RANGE}`); process.exit(1); }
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
bash -n "${PROJECT_ROOT}/scripts/smoke-agent-rename.sh" || { echo "the smoke does not parse (bash -n)"; exit 1; }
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 AN1_CONTINUE=1 ./scripts/smoke-agent-rename.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: the agent rename smoke" "${WORK}/smoke.log"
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
  # The mutant is in what was built (a script mutant is used as it is): each replacement is there, each original gone.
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
    echo "SURVIVED: ${name} (failed on: $(grep -oE '^FAIL ([RE][0-9]+)' "${WORK}/smoke.log" | sort -u | tr '\n' ' '))"
  fi
done <"${WORK}/selected.jsonl"
if anchors_only; then anchors_finish agent-rename "exactly once"; fi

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
