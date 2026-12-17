#!/usr/bin/env bash
# Mutation check for an agent's own persona and delegation switches (#534, smoke-agent-persona-delegation.sh):
# each rule is broken in a copy of the tree, the copy is built, and the smoke (run with AG3_CONTINUE=1, so every
# failing check is reported) must fail on the check named for that mutant; a failure only on some other check
# does not count as a kill. Every mutant must build (one that doesn't is a failure of this check, never a kill).
# The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor
# read-only; nothing is installed or generated there, the build writes only packages/*/dist in the copy, and a
# check at the end fails if any file under the real node_modules or vendor changed during the run.
# Binds the smoke's port (base+127), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-persona-delegation-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent persona and delegation mutation check =="
MARKER="${WORK}/started"
: >"${MARKER}"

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 AG3_CONTINUE=1 ./scripts/smoke-agent-persona-delegation.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: each agent answers with its own persona" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (its id) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|")
# | replacement. A mutant with two edits in one file separates them with {AND} in both the find and the replacement.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the agent's persona is ignored|P1|packages/mindstone-core/src/persona/load.ts|  if (agentPersona) return { personaId: agentPersona, reason: `agent:${params.agentId}` };|  if (agentPersona && params.agentId === "\u0000") return { personaId: agentPersona, reason: `agent:${params.agentId}` };
the gateway doesn't pass the agent to persona resolution|P1|packages/mindstone-gateway/src/index.ts|          agentId: input.agentId,\n          sessionKey: input.sessionKey,\n          sourceChannel: source?.channel,|          agentId: undefined,\n          sessionKey: input.sessionKey,\n          sourceChannel: source?.channel,
the in-process chat path ignores the agent's persona|P2|packages/mindstone-core/src/chat/run.ts|        agentId: input.agentId,\n        sessionKey: input.sessionKey,\n        sourceChannel: input.source?.channel,|        agentId: undefined,\n        sessionKey: input.sessionKey,\n        sourceChannel: input.source?.channel,
the agent's persona beats the request's|PR1|packages/mindstone-gateway/src/index.ts|    const personaResult: ReturnType<typeof resolveRoutePersonaContext> = capabilities ? {} : input.route?.personaId\n|    const personaResult: ReturnType<typeof resolveRoutePersonaContext> = capabilities ? {} : input.route?.personaId && !agentPersonaId(input.config, input.agentId)\n
the agent's persona beats a workflow step|PR2|packages/mindstone-gateway/src/index.ts|      : workflowOutcome?.decision?.personaId\n      ? loadRoutePersonaContextById({\n          config: input.config,\n          personaId: workflowOutcome.decision.personaId,|      : workflowOutcome?.decision?.personaId && !agentPersonaId(input.config, input.agentId)\n      ? loadRoutePersonaContextById({\n          config: input.config,\n          personaId: workflowOutcome.decision.personaId,
the agent's persona comes after the route rules|PR3|packages/mindstone-core/src/persona/load.ts|  if (agentPersona) return { personaId: agentPersona, reason: `agent:${params.agentId}` };{AND}  if (personas.active?.trim()) {|{AND}  if (agentPersona) return { personaId: agentPersona, reason: `agent:${params.agentId}` };\n  if (personas.active?.trim()) {
route rules are skipped for every agent|PR4|packages/mindstone-core/src/persona/load.ts|  for (const rule of personas.routes ?? []) {|  for (const rule of (params.agentId ? [] : personas.routes) ?? []) {
personas.active comes before the route rules|PR5|packages/mindstone-core/src/persona/load.ts|  for (const rule of personas.routes ?? []) {|  if (personas.active?.trim()) return { personaId: personas.active, reason: "config.active" };\n  for (const rule of personas.routes ?? []) {
the agent's persona comes after personas.active|PR6|packages/mindstone-core/src/persona/load.ts|  if (agentPersona) return { personaId: agentPersona, reason: `agent:${params.agentId}` };{AND}    return { personaId: personas.active, reason: "config.active" };\n  }\n  return undefined;|{AND}    return { personaId: personas.active, reason: "config.active" };\n  }\n  if (agentPersona) return { personaId: agentPersona, reason: `agent:${params.agentId}` };\n  return undefined;
a broken agent persona falls back to the rules|PR7|packages/mindstone-core/src/persona/load.ts|  if (agentPersona) return|  if (agentPersona && existsSync(join(personasDirFromConfig(params.config), agentPersona, "PERSONA.md"))) return
the alias is read only from routing.defaultAgentId to default|PR9|packages/mindstone-core/src/config/agent-entry.ts|    : agentId === configuredDefault ? "default"|    : agentId === configuredDefault ? undefined
the default agent's alias is not read|PR8|packages/mindstone-core/src/config/agent-entry.ts|  return [...entry(agentId), ...(alias ? entry(alias) : [])];|  return [...entry(agentId), ...(alias && alias === "\u0000" ? entry(alias) : [])];
the workflow candidates ignore the agent's persona|W1|packages/mindstone-core/src/workflow/load.ts|        agentId: params.turn.agentId,\n|        agentId: undefined,\n
askable is ignored|D1|packages/mindstone-gateway/src/delegate.ts|  const perAgent = (id: string): boolean => askable(id) && (!mayAsk {PIPE}{PIPE} mayAsk.has(id));|  const perAgent = (id: string): boolean => (askable(id) {PIPE}{PIPE} true) && (!mayAsk {PIPE}{PIPE} mayAsk.has(id));
mayAsk is ignored|D2|packages/mindstone-gateway/src/delegate.ts|  const perAgent = (id: string): boolean => askable(id) && (!mayAsk {PIPE}{PIPE} mayAsk.has(id));|  const perAgent = (id: string): boolean => askable(id) && (!mayAsk {PIPE}{PIPE} mayAsk.has(id) {PIPE}{PIPE} true);
mayAsk widens routing.delegation.agents|D3|packages/mindstone-gateway/src/delegate.ts|(!listed {PIPE}{PIPE} listed.has(id)) && perAgent(id));|(!listed {PIPE}{PIPE} listed.has(id) {PIPE}{PIPE} mayAsk?.has(id) === true) && perAgent(id));
the switches apply to owner turns only|D4|packages/mindstone-gateway/src/delegate.ts|(audience === "tenant" {PIPE}{PIPE} mayAddress(config, id, audience)) && perAgent(id));|(audience === "tenant" {PIPE}{PIPE} mayAddress(config, id, audience)));
a malformed mayAsk fails open|D5|packages/mindstone-gateway/src/delegate.ts|    : new Set();\n  // The other agent|    : undefined;\n  // The other agent
askSelf true is ignored|S1|packages/mindstone-gateway/src/delegate.ts|    : own.askSelf === true ? (malformedList ? listedSelf : true)|    : own.askSelf === true ? (malformedList ? listedSelf : listedSelf)
askSelf false is ignored|S2|packages/mindstone-gateway/src/delegate.ts|    : own.askSelf === false ? false|    : own.askSelf === false ? listedSelf
an unset askSelf offers self|S3|packages/mindstone-gateway/src/delegate.ts|    : listedSelf;\n  const self|    : true;\n  const self
askable false also hides the agent from itself|S4|packages/mindstone-gateway/src/delegate.ts|  const self = selfAllowed && /|  const self = selfAllowed && agentDelegation(config, turnAgentId).askable !== false && /
askSelf passes the non-owner gate|S5|packages/mindstone-gateway/src/delegate.ts|  if (audience !== "owner" && delegation?.nonOwner !== true) return [];|  if (audience !== "owner" && delegation?.nonOwner !== true && agentDelegation(config, turnAgentId).askSelf !== true) return [];
the child answers with its parent's persona|C1|packages/mindstone-gateway/src/index.ts|  const childPersonaId = agentPersonaId(parent.config, input.agentId);|  const childPersonaId = (agentPersonaId(parent.config, input.agentId) && undefined) as string {PIPE} undefined;
the child's persona isn't recorded as its agent's|C1|packages/mindstone-gateway/src/index.ts|personaReason: `agent:${input.agentId}`, ||
the child's own persona gets its parent's components exactly|C2|packages/mindstone-gateway/src/index.ts|personaReason: `agent:${input.agentId}`, componentCap: parent.components }|personaReason: `agent:${input.agentId}`, componentBounds: parent.components }
the child's skills are not capped|C3|packages/mindstone-core/src/persona/components.ts|  const skills = capList(own.skills, parent.skills);|  const skills = own.skills;
the child's knowledge bases are not capped|C4|packages/mindstone-core/src/persona/components.ts|  const globalKnowledgebases = capList(own.globalKnowledgebases, parent.globalKnowledgebases);|  const globalKnowledgebases = own.globalKnowledgebases;
the child gets its persona's private knowledge bases|C5|packages/mindstone-core/src/persona/components.ts|    ? own.privateKnowledgebases\n    : undefined;|    ? own.privateKnowledgebases\n    : own.privateKnowledgebases;
the child runs as the owner|C6|packages/mindstone-gateway/src/index.ts|      audience: parent.audience,\n      toolsAllowed: parent.toolsAllowed,|      audience: "owner",\n      toolsAllowed: parent.toolsAllowed,
an agent with no persona no longer inherits its parent's|C7|packages/mindstone-gateway/src/index.ts|        : { ...(parent.components.personaId ? { route: { personaId: parent.components.personaId } } : {}), componentBounds: parent.components }),|        : {}),
the parent's workflow-step KB list is not carried to the child|C9|packages/mindstone-core/src/persona/components.ts|    ...(parent.stepKnowledgebases ? { stepKnowledgebases: [...parent.stepKnowledgebases] } : {}),\n|
the child gets its persona's private KBs whenever the parent had any persona's|C10|packages/mindstone-core/src/persona/components.ts|    && parent.privateKnowledgebases?.personaId === own.privateKnowledgebases.personaId\n    && parent.privateKnowledgebases.dir === own.privateKnowledgebases.dir|    && Boolean(parent.privateKnowledgebases)
a child persona with no list of its own is not capped|C11|packages/mindstone-core/src/persona/components.ts|  if (!own) return [...cap];|  if (!own) return own;
an empty parent list caps nothing|C8|packages/mindstone-core/src/persona/components.ts|  if (!cap) return own;|  if (!cap {PIPE}{PIPE} cap.length === 0) return own;
a persona of spaces only is accepted|V1|packages/mindstone-core/src/security/config-ids.ts|        if (checkAll {PIPE}{PIPE} value !== previous) issues.push(`agents.${key}.persona is only spaces|        if ((checkAll {PIPE}{PIPE} value !== previous) && key === "\u0000") issues.push(`agents.${key}.persona is only spaces
the case check never finds a differently cased folder|V5|packages/mindstone-core/src/persona/load.ts|  if (names.includes(personaId)) return undefined;|  if (names.length >= 0) return undefined;
the admin API accepts a letter-case variant of a persona id|V5|packages/mindstone-gateway/src/index.ts|          if (onDisk) return|          if (onDisk && onDisk === "\u0000") return
an agent's persona id is not checked|V1|packages/mindstone-core/src/security/config-ids.ts|      one(`agents.${key}.persona`|      if (key === "\u0000") one(`agents.${key}.persona`
mayAsk may name an agent that isn't configured|V2|packages/mindstone-core/src/config/agent-entry.ts|      } else if (mayAsk.some((entry) => !agentIds.has(entry))) {|      } else if (mayAsk.some((entry) => !agentIds.has(entry)) && mayAsk.length > 999) {
a switch of the wrong type is accepted|V3|packages/mindstone-core/src/config/agent-entry.ts|      if (value[field] !== undefined && typeof value[field] !== "boolean" && changed(field))|      if (value[field] !== undefined && typeof value[field] !== "boolean" && changed(field) && String(field) === "\u0000")
the admin API accepts a persona that doesn't load|V4|packages/mindstone-gateway/src/index.ts|        if (personaErrors.length > 0) {|        if (personaErrors.length > 999) {
an agent's persona needs advanced settings|A1|packages/mindstone-gateway/src/admin-api.ts|  { pattern: "agents.*.persona", value: isPersonaIdOrNone },|  { pattern: "agents.*.persona", value: (next, previous) => isPersonaIdOrNone(next, previous) && next === "\u0000" },
askSelf needs advanced settings|A2|packages/mindstone-gateway/src/admin-api.ts|  { pattern: "agents.*.delegation.askSelf", value: isBool },|  { pattern: "agents.*.delegation.askSelf", value: (next) => next === "\u0000" },
every agents key becomes free|A3|packages/mindstone-gateway/src/admin-api.ts|  { pattern: "agents.*.delegation", value: isEmptyBlock },|  { pattern: "agents.*.delegation", value: isEmptyBlock },\n  { pattern: "agents.*.*", value: () => true },\n  { pattern: "agents.*.*.*", value: () => true },
the doctor says nothing about a broken agent persona|R1|packages/mindstone-core/src/doctor/doctor.ts|      if (bad.length) {\n        check(checks, "warn", "agents.persona"|      if (bad.length && bad.length > 999) {\n        check(checks, "warn", "agents.persona"
an id an agent's persona names is not in use for the #105 guard|G1|packages/mindstone-core/src/workflow/load.ts|    if (agent && typeof agent === "object" && !Array.isArray(agent)) add((agent as { persona?: unknown }).persona);|    if (agent && typeof agent === "object" && !Array.isArray(agent) && Object.keys(agent).length < 0) add((agent as { persona?: unknown }).persona);
the doctor doesn't report a letter-case variant|R1|packages/mindstone-core/src/doctor/doctor.ts|        const onDisk = personaFolderCaseMismatch(personasDir, value);|        const onDisk = value === "\u0000" ? personaFolderCaseMismatch(personasDir, value) : undefined;
the doctor doesn't report a persona of spaces only|R1|packages/mindstone-core/src/doctor/doctor.ts|        if (!value.trim()) return [`agents.${id}.persona is only spaces (use null or "" for no persona)`];|        if (!value.trim()) return [];
the case check folds only ASCII letter case|V5|packages/mindstone-core/src/persona/load.ts|  const key = (name: string): string => name.normalize("NFKC").toLowerCase();|  const key = (name: string): string => name.toLowerCase();
the doctor says nothing about invalid switches|R2|packages/mindstone-core/src/doctor/doctor.ts|      if (issues.length) {\n        check(checks, "warn", "agents.delegation"|      if (issues.length && issues.length > 999) {\n        check(checks, "warn", "agents.delegation"
EOT

killed=0
total=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  # AG3_MUTANTS=<text>: only the mutants whose name contains it (a quick re-run of one or two).
  if ! anchors_only && [[ -n "${AG3_MUTANTS:-}" && "${name}" != *"${AG3_MUTANTS}"* ]]; then continue; fi
  # On a file system that tells letter case apart (probed, not guessed from the OS), a case variant never
  # loads, so the PATCH refuses it as "no persona" anyway and this mutant can't be killed there.
  if ! anchors_only && [[ "${name}" == "the admin API accepts a letter-case variant of a persona id" ]] && ! { : >"${WORK}/case-probe" && [[ -e "${WORK}/CASE-PROBE" ]]; }; then
    echo "skipped: ${name} (this file system tells letter case apart, so a case variant never loads and the PATCH refuses it anyway)"
    continue
  fi
  total=$((total + 1))
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path = sys.argv[1]
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
finds = [unescape(part) for part in sys.argv[2].split("{AND}")]
replaces = [unescape(part) for part in sys.argv[3].split("{AND}")]
if len(finds) != len(replaces):
    sys.exit("the find and replacement have different numbers of edits")
text = open(path).read()
for find, replace in zip(finds, replaces):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}: {find[:80]!r}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); echo "BROKEN: ${name} (text not found once)"; continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); echo "BROKEN: ${name} (does not build)"; tail -5 "${WORK}/build.log"; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -q "^FAIL ${expect}: " "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}]"
  elif grep -q "^FAIL setup" "${WORK}/smoke.log" || ! grep -q "^passed: " "${WORK}/smoke.log"; then
    survived+=("${name} (the smoke crashed before its checks: a crash is not a kill)")
    echo "SURVIVED: ${name} (crashed)"; tail -5 "${WORK}/smoke.log"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "SURVIVED: ${name} (failed on: $(grep -o '^FAIL [A-Z0-9]*' "${WORK}/smoke.log" | sort -u | tr '\n' ' '))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish agent-persona-delegation "exactly once"; fi

# Nothing under the real node_modules or vendor may change: the copy only links them.
changed="$(find "${PROJECT_ROOT}/node_modules" "${PROJECT_ROOT}/vendor" -newer "${MARKER}" -type f 2>/dev/null | head -5)"
if [[ -n "${changed}" ]]; then echo "a file under the real node_modules or vendor changed during the run:"; echo "${changed}"; exit 1; fi

echo "killed ${killed} of ${total}"
if [[ -n "${survived[*]+x}" || -n "${broken[*]+x}" ]]; then
  for item in ${survived[@]+"${survived[@]}"}; do echo "survived: ${item}" >&2; done
  for item in ${broken[@]+"${broken[@]}"}; do echo "broken: ${item}" >&2; done
  exit 1
fi
if [[ ${total} -eq 0 ]]; then echo "no mutants ran"; exit 1; fi
echo "PASS: every mutant builds and is killed by the check named for it (${killed}/${total})"
