#!/usr/bin/env bash
# Mutation check for the Agents page's read routes (#539, smoke-agents-read-api.sh): each rule is broken in a copy of
# the tree, the copy is built, and the smoke (run with AG1_CONTINUE=1, so every failing check is reported) must fail on
# the check named for that mutant. A failure only on some other check does not count as a kill, and neither does a
# smoke that stopped before its end (a crash is not a kill).
#   - Parse sweep first: every mutant (whatever the filter) is applied to its file in memory, its text to find must
#     occur exactly once, and the result must parse as TypeScript. One that doesn't fails this check before anything runs.
#   - Every mutant run must build, and the built file must hold the mutant (one that doesn't is a failure, never a kill).
#   - AG1_MUTANTS="<full name>;<full name>" runs only those (exact names); AG1_MUTANT_RANGE="<first>-<last>" runs those
#     by their place in the table (1-based). A filter that matches no mutant fails this check.
# The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor read-only;
# the build writes only packages/*/dist in the copy, and a check at the end fails if any file under the real
# node_modules or vendor changed during the run. Binds the smoke's port (base+136), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agents-read-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agents read API mutation check =="
MARKER="${WORK}/started"
: >"${MARKER}"

# name | the check that must fail (its id) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|")
# | replacement. A mutant with two edits in one file separates them with {AND} in both the find and the replacement.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
options offers an unconfigured provider's models|R2|packages/mindstone-gateway/src/agents-api.ts|      .filter((model) => model.allowed && configuredProviders.has(model.provider))|      .filter((model) => model.allowed)
options ignores the install's list of models|R2|packages/mindstone-gateway/src/agents-api.ts|      .filter((model) => model.allowed && configuredProviders.has(model.provider))|      .filter((model) => configuredProviders.has(model.provider))
the default for a new agent ignores routing.defaultModel|R2|packages/mindstone-gateway/src/agents-api.ts|installDefault && models.some((model) => model.id === installDefault) ? installDefault : models[0]?.id ?? null;|installDefault && models.some((model) => model.id === "\u0000") ? installDefault : models[0]?.id ?? null;
canCreate is true with no model to offer|R2|packages/mindstone-gateway/src/agents-api.ts|      canCreate: models.length > 0,|      canCreate: true,
pages rounded up|R1|packages/mindstone-core/src/config/model-pages.ts|  return Math.floor(tokens / TOKENS_PER_PAGE);|  return Math.ceil(tokens / TOKENS_PER_PAGE);
the hand-made agent's stand-in name is not flagged a placeholder|R1|packages/mindstone-gateway/src/agents-api.ts|`MindStone (${id})`, nameIsPlaceholder: true };|`MindStone (${id})`, nameIsPlaceholder: false };
an agent with no model of its own reads as having one|R1|packages/mindstone-gateway/src/agents-api.ts|? "own" : "install-default";|? "own" : "own";
the default agent's model is read through its alias|R3|packages/mindstone-gateway/src/agents-api.ts|  const resolved = resolveAgentModelId({ config, agentId: id });|  const resolved = String(agentSetting(config, id, "defaultModel") ?? "") {PIPE}{PIPE} resolveAgentModelId({ config, agentId: id });
the persona is read from the agent's own key only (alias not followed)|R3|packages/mindstone-gateway/src/agents-api.ts|    const personaId = agentPersonaId(config, id);|    const personaId = (config?.agents?.[id]?.persona ?? undefined) {PIPE}{PIPE} undefined;
the agent connectors answer as is removable|R3|packages/mindstone-gateway/src/agents-api.ts|        ? { ok: false, reason: "connectors" }|        ? { ok: true }
a pair reads the same both ways (no one-way)|R4|packages/mindstone-gateway/src/agents-api.ts|        const back = canAsk(other, id);|        const back = out;
the pairs are read with delegation's install-wide gate (all off when it is off)|R4|packages/mindstone-gateway/src/agents-api.ts|new Set(delegateAgentsForTurn(open, "owner", id, () => true))|new Set(delegateAgentsForTurn(config, "owner", id, () => true))
the switch ignores askable|R4|packages/mindstone-gateway/src/agents-api.ts|  const askableOff = !(own.askable === undefined {PIPE}{PIPE} own.askable === true);|  const askableOff = false;
a one-way pair names the other side's setting|R4|packages/mindstone-gateway/src/agents-api.ts|state: "one-way", ...(out ? blockedBy(config, other, id) : blockedBy(config, id, other)) };|state: "one-way", ...(out ? blockedBy(config, id, other) : blockedBy(config, other, id)) };
options says delegation is on when it is off install-wide|R4|packages/mindstone-gateway/src/agents-api.ts|  if (routing?.delegation?.enabled === false) return|  if (routing?.delegation?.enabled === false && Date.now() < 0) return
options answers every method (dispatched by path only)|R5|packages/mindstone-gateway/src/agents-api.ts|  if (route === ADMIN_AGENTS_OPTIONS_ROUTE && req.method === "GET") {|  if (route === ADMIN_AGENTS_OPTIONS_ROUTE) {
a new agent may be called options|R5|packages/mindstone-core/src/paths/agent.ts|    if (Object.keys(agents).some((key) => isReservedRouteId(key) && |    if (Object.keys(agents).some((key) => false &&
the default agent may be called options|R5|packages/mindstone-core/src/paths/agent.ts|  if (typeof defaultId === "string" && isReservedRouteId(defaultId) && |  if (typeof defaultId === "string" && false &&
the options reservation is compared in one case only|R5|packages/mindstone-core/src/paths/agent.ts|  return RESERVED_AGENT_ROUTE_IDS.includes(id.toLowerCase());|  return RESERVED_AGENT_ROUTE_IDS.includes(id);
an agent called options is shown addressable|R5|packages/mindstone-gateway/src/agents-api.ts|      addressable: ADDRESSABLE_ID.test(id) && !isReservedAgentId(id),|      addressable: ADDRESSABLE_ID.test(id),
the ua- ids in the config are listed|R6|packages/mindstone-gateway/src/agents-api.ts|!Array.isArray(entry) && !hasUserAgentIdPrefix(id);|!Array.isArray(entry);
the ua- filter is in lower case only|R6|packages/mindstone-gateway/src/agents-api.ts|!Array.isArray(entry) && !hasUserAgentIdPrefix(id);|!Array.isArray(entry) && !id.startsWith("ua-");
a path naming one agent (a ua- id included) answers with the list|R6|packages/mindstone-gateway/src/agents-api.ts|  if (route === ADMIN_AGENTS_ROUTE) {|  if (route === ADMIN_AGENTS_ROUTE {PIPE}{PIPE} (route.startsWith(`${ADMIN_AGENTS_ROUTE}/`) && route !== ADMIN_AGENTS_OPTIONS_ROUTE)) {
the agents routes run before the admin gate|R7|packages/mindstone-gateway/src/index.ts|  if (url.pathname === "/admin/agents" {PIPE}{PIPE} url.pathname.startsWith("/admin/agents/")) {\n    await handleAdminAgentsRequest(req, res, url, { config: gateConfig.config, configError: Boolean(gateConfig.error), configPath, paths }, adminAgentsDeps());\n    return;\n  }\n{AND}  const gate = decideAdminAccess({ config: gateConfig.config, configPath, headers: req.headers, userRole: forwardedUser(req).userRole });|{AND}  if (url.pathname === "/admin/agents" {PIPE}{PIPE} url.pathname.startsWith("/admin/agents/")) {\n    await handleAdminAgentsRequest(req, res, url, { config: gateConfig.config, configError: Boolean(gateConfig.error), configPath, paths }, adminAgentsDeps());\n    return;\n  }\n  const gate = decideAdminAccess({ config: gateConfig.config, configPath, headers: req.headers, userRole: forwardedUser(req).userRole });
an agent's etag covers the whole config|R8|packages/mindstone-gateway/src/agents-api.ts|stableJson(["agent", id, config?.agents?.[id] ?? null, shown])|stableJson(["agent", id, config ?? null, shown])
an agent's etag misses its name (a rename keeps it)|R8|packages/mindstone-gateway/src/agents-api.ts|      etag: agentEtag(config, id, { name, nameIsPlaceholder,|      etag: agentEtag(config, id, { nameIsPlaceholder,
an agent's etag covers the other agents' names|R8|packages/mindstone-gateway/src/agents-api.ts|pairs: pairView.map((pair) => [pair.id, pair.state]),|pairs: pairView,
a running agent reads as removable|R9|packages/mindstone-gateway/src/agents-api.ts|        : deps.running(id)|        : Date.now() < 0 && deps.running(id)
routing.nonOwnerAgents is ignored|R10|packages/mindstone-gateway/src/agents-api.ts|  if (allowed === undefined) return "everyone";|  if (Date.now() > 0) return "everyone";
default is not open to everyone always|R10|packages/mindstone-gateway/src/agents-api.ts|  if (id === "default") return "always";|  if (id === "\u0000") return "always";
a pending identity reads as formed|R11|packages/mindstone-gateway/src/agents-api.ts|  return !markdown.trim() {PIPE}{PIPE} isPendingMindStoneIdentity(markdown) ? "pending" : "formed";|  return "formed";
setup's pending title reads as a name|R11|packages/mindstone-gateway/src/agents-api.ts|  if (title && !isPlaceholderAgentName(markdown ?? "", title)) return|  if (title) return
an id the Console can't put in a path reads as addressable|R11|packages/mindstone-gateway/src/agents-api.ts|      addressable: ADDRESSABLE_ID.test(id) && !isReservedAgentId(id),|      addressable: !isReservedAgentId(id),
the list answers while the config doesn't load|R12|packages/mindstone-gateway/src/agents-api.ts|    if (req.method !== "GET") return methodNotAllowed(deps.write ? "GET or POST" : "GET");\n    if (context.configError) return configUnreadable();|    if (req.method !== "GET") return methodNotAllowed(deps.write ? "GET or POST" : "GET");
a model whose provider has no key reads as available|R13|packages/mindstone-gateway/src/agents-api.ts|    available: !piRoute {PIPE}{PIPE} Boolean(detail && configuredProviders.has(detail.provider)),|    available: !piRoute {PIPE}{PIPE} Boolean(detail),
a bare MindStone Agent title (no scaffold line) reads as a name|R11|packages/mindstone-core/src/config/agent-name.ts|export const SETUP_AGENT_TITLE = /^(?:default )?mindstone agent(?: identity pending)?$/i;|export const SETUP_AGENT_TITLE = /^(?:default )?mindstone agent identity pending$/i;
the default agent's stand-in is not flagged a placeholder|R11|packages/mindstone-gateway/src/agents-api.ts|`MindStone (${id})`, nameIsPlaceholder: true };|`MindStone (${id})`, nameIsPlaceholder: id !== "default" };
the installer's identity reads as a name (the old title rule restored)|R11|packages/mindstone-gateway/src/agents-api.ts|  if (title && !isPlaceholderAgentName(markdown ?? "", title)) return|  if (title && !/^mindstone agent(?: identity pending)?$/i.test(title)) return
the placeholder name rule ignores the scaffolds isPendingMindStoneIdentity knows|R11|packages/mindstone-core/src/identity/activation.ts|SETUP_TITLE.test(title)) {PIPE}{PIPE} (isPendingMindStoneIdentity(markdown) && !hasIdentityFormingMarker(markdown));|SETUP_TITLE.test(title));
the installer's marker line is not matched|R11|packages/mindstone-core/src/identity/activation.ts|/placeholder identity for a newly initialized MindStone-Agent runtime/i.test(markdown)|/placeholder identity for a newly initialised MindStone-Agent runtime/i.test(markdown)
the installer's title is not matched|R11|packages/mindstone-core/src/identity/activation.ts|/^#\s+Default MindStone Agent\s*$/m.test(markdown) &&|/^#\s+Defaults MindStone Agent\s*$/m.test(markdown) &&
hidden characters are kept in a name|R11|packages/mindstone-gateway/src/agents-api.ts|markdownTitle(markdown)?.replace(HIDDEN, "").trim()|markdownTitle(markdown)?.trim()
a name is not cut at 80 characters|R11|packages/mindstone-gateway/src/agents-api.ts|[...title].slice(0, NAME_MAX).join("")|title
an empty identity file reads as formed|R11|packages/mindstone-gateway/src/agents-api.ts|  return !markdown.trim() {PIPE}{PIPE} isPendingMindStoneIdentity(markdown) ? "pending" : "formed";|  return isPendingMindStoneIdentity(markdown) ? "pending" : "formed";
an identity path is built from an id that isn't one folder name|R11|packages/mindstone-core/src/identity/agent-file.ts|  } else if (params.fallback && isConfigId(params.agentId)) {|  } else if (params.fallback && params.agentId) {
the ua- filter matches ua- and UA- only (not a mixed case)|R6|packages/mindstone-gateway/src/agents-api.ts|!Array.isArray(entry) && !hasUserAgentIdPrefix(id);|!Array.isArray(entry) && !/^(ua{PIPE}UA)-/.test(id);
the default agent id options is refused in lower case only|R5|packages/mindstone-core/src/paths/agent.ts|isReservedRouteId(defaultId) && (checkAll {PIPE}{PIPE} defaultId !== hadDefault)|defaultId === "options" && (checkAll {PIPE}{PIPE} defaultId !== hadDefault)
an existing default agent id options blocks every save|R5|packages/mindstone-core/src/paths/agent.ts|isReservedRouteId(defaultId) && (checkAll {PIPE}{PIPE} defaultId !== hadDefault)|isReservedRouteId(defaultId) && (true)
an agent with no model at all reads as allowed under a list|R2|packages/mindstone-gateway/src/agents-api.ts|allowed: allowlist.kind !== "list", available|allowed: true, available
a delegation that isn't an object reads as on|R4|packages/mindstone-gateway/src/agents-api.ts|  if (own.malformed) return { state: "off"|  if (own.malformed && Date.now() < 0) return { state: "off"
options says nothing about routing.pi.noExtensions|R4|packages/mindstone-gateway/src/agents-api.ts|  if (routing?.pi?.noExtensions) return|  if (routing?.pi?.noExtensions && Date.now() < 0) return
zero tokens is zero pages|R14|packages/mindstone-core/src/config/model-pages.ts|tokens <= 0) return undefined;|tokens < 0) return undefined;
a size that isn't a positive number reads as 0 pages|R14|packages/mindstone-core/src/config/model-pages.ts|tokens <= 0) return undefined;|tokens <= 0) return 0;
EOT

# One helper for the table (scripts written to the work folder, never run from stdin):
#   parse <table> <out.jsonl>          the rows as JSON lines { index, name, expect, file, finds, replaces }
#   sweep <mutants.jsonl> <root>       every mutant applies exactly once and parses as TypeScript; names are unique
#   select <mutants.jsonl> <out>       the filter's mutants (AG1_MUTANTS, AG1_MUTANT_RANGE); none matched fails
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
    if (!/^R\d+$/.test(m.expect)) problems.push(`${m.name}: its check "${m.expect}" is not a check id`);
    if (m.finds.length !== m.replaces.length) { problems.push(`${m.name}: the find and replacement have different numbers of edits`); continue; }
    const result = applied(m, readFileSync(join(b, m.file), "utf8"));
    if (result.error) { problems.push(`${m.name}: ${result.error}`); continue; }
    const out = ts.transpileModule(result.text, { reportDiagnostics: true, fileName: m.file, compilerOptions: { module: ts.ModuleKind.NodeNext, target: ts.ScriptTarget.ES2022 } });
    const errors = (out.diagnostics ?? []).filter((d) => d.category === ts.DiagnosticCategory.Error);
    if (errors.length) problems.push(`${m.name}: does not parse: ${ts.flattenDiagnosticMessageText(errors[0].messageText, " ")}`);
  }
  if (problems.length) { console.error(problems.join("\n")); process.exit(1); }
  console.log(`parse sweep: all ${names.size} mutants apply once and parse`);
} else if (command === "select") {
  const all = rows(a);
  const names = process.env.AG1_MUTANTS ? process.env.AG1_MUTANTS.split(";").map((name) => name.trim()).filter(Boolean) : undefined;
  const range = process.env.AG1_MUTANT_RANGE ? /^(\d+)-(\d+)$/.exec(process.env.AG1_MUTANT_RANGE) : undefined;
  if (process.env.AG1_MUTANT_RANGE && !range) { console.error(`AG1_MUTANT_RANGE must be <first>-<last>: ${process.env.AG1_MUTANT_RANGE}`); process.exit(1); }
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
  const built = join(b, m.file).replace("/src/", "/dist/").replace(/\.ts$/, ".js");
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
bash -n "${PROJECT_ROOT}/scripts/smoke-agents-read-api.sh" || { echo "the smoke does not parse (bash -n)"; exit 1; }
# In anchors-only mode the loop below names each stale anchor by its mutant, so the sweep would only stop it early.
anchors_only || node "${WORK}/mutants.cjs" sweep "${WORK}/mutants.jsonl" "${PROJECT_ROOT}" || { echo "the parse sweep failed"; exit 1; }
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 AG1_CONTINUE=1 ./scripts/smoke-agents-read-api.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: the agents read API matches the config" "${WORK}/smoke.log"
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
    echo "SURVIVED: ${name} (failed on: $(grep -o '^FAIL R[0-9]*' "${WORK}/smoke.log" | sort -u | tr '\n' ' '))"
  fi
done <"${WORK}/selected.jsonl"
if anchors_only; then anchors_finish agents-read-api "exactly once"; fi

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
