#!/usr/bin/env bash
# Mutation check for the Agents page's write routes (#674, smoke-agents-write-api.sh): each rule is broken in a copy of
# the tree, the copy is built, and the smoke (run with AG2_CONTINUE=1, so every failing check is reported) must fail on
# the check named for that mutant. A failure only on some other check does not count as a kill, and neither does a
# smoke that stopped before its end (a crash is not a kill).
#   - Parse sweep first: every mutant (whatever the filter) is applied to its file in memory, its text to find must
#     occur exactly once, and the result must parse as TypeScript (a mutant of a document, such as the API reference,
#     is only applied). One that doesn't fails this check before anything runs.
#   - Every mutant run must build, and the built file must hold the mutant (one that doesn't is a failure, never a kill).
#   - AG2_MUTANTS="<full name>;<full name>" runs only those (exact names); AG2_MUTANT_RANGE="<first>-<last>" runs those
#     by their place in the table (1-based). A filter that matches no mutant fails this check.
# The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor read-only;
# the build writes only packages/*/dist in the copy, and a check at the end fails if any file under the real
# node_modules or vendor changed during the run. Binds the smoke's ports (base+137 to base+145), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agents-write-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agents write API mutation check =="
MARKER="${WORK}/started"
: >"${MARKER}"

# The W18 and W19 mutants: "an unreadable agents folder doesn't refuse a create" leaves the loop's bound in place (the
# create is then refused by the bound, with the wrong sentence); "the agent-<n> ids have no bound" leaves the up-front
# refusal in place and is reached through W19's 1,000 taken folders; "a create in an unreadable agents folder can run
# without end" drops both, so the create never answers: the smoke's 10 s client timeout reads that as FAIL W18, and
# the smoke kills that gateway by its PID and waits for its port to free before it starts another.
# name | the check that must fail (its id) | file | text to find (exactly once; \n is a line break; {PIPE} is a "|")
# | replacement. A mutant with two edits in one file separates them with {AND} in both the find and the replacement.
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
create writes no defaultModel|W1|packages/mindstone-gateway/src/agents-write.ts|      defaultModel: model,\n      ...(purpose ? { description: purpose } : {}),|      ...(purpose ? { description: purpose } : {}),
identityPath sent through isAdvancedChange|W1|packages/mindstone-gateway/src/agents-write.ts|path === `agents.${id}.identityPath` {PIPE}{PIPE} path === `agents.${id}.userPath`|path === "none" {PIPE}{PIPE} path === `agents.${id}.userPath`
a new agent gets no USER.md path|W1|packages/mindstone-gateway/src/agents-write.ts|      ...(userPath ? { userPath } : {}),\n|
a starter identity is written raw|W1|packages/mindstone-core/src/identity/agent-identity-file.ts|      ? asData(agentIdentityText(params.identity.text)).trim()|      ? agentIdentityText(params.identity.text).trim()
a change writes the whole entry from the body|W1b|packages/mindstone-gateway/src/agents-write.ts|    const was = entry.description;|    for (const key of Object.keys(entry)) if (key !== "id" && key !== "identityPath") delete entry[key];\n    const was = entry.description;
the name length is unchecked|W2|packages/mindstone-core/src/config/agent-name.ts|  if (length > AGENT_NAME_MAX_CHARS) return|  if (length > AGENT_NAME_MAX_CHARS * 10) return
names are compared case-sensitively|W2|packages/mindstone-core/src/config/agent-name.ts|  return name.trim().normalize("NFKC").replace(/\uFE0F/g, "").toLowerCase();|  return name.trim().normalize("NFKC").replace(/\uFE0F/g, "");
a ua- id is made from a name|W3|packages/mindstone-gateway/src/agents-write.ts|    if (hasUserAgentIdPrefix(slug)) refuse(|    if (hasUserAgentIdPrefix(slug) && Date.now() < 0) refuse(
a folder in agents/ doesn't take an id|W3|packages/mindstone-gateway/src/agents-write.ts|return found.ok {PIPE}{PIPE} found.reason !== "missing"; })() };|return Boolean(found) && Date.now() < 0; })() };
ids are compared in one case|W3|packages/mindstone-gateway/src/agents-write.ts|  const taken = new Set(Object.keys(config.agents ?? {}).map((id) => id.toLowerCase()));|  const taken = new Set(Object.keys(config.agents ?? {}).map((id) => id));
new is not a reserved id|W3|packages/mindstone-core/src/paths/agent.ts|["options", "new"]|["options"]
the purpose is unchecked on a change|W4|packages/mindstone-gateway/src/agents-write.ts|    const purpose = checkPurpose(body.purpose);|    const purpose = String(body.purpose);
the persona is unchecked|W4|packages/mindstone-gateway/src/agents-write.ts|  const problem = personaProblem(config)(value);|  const problem = value === value ? undefined : personaProblem(config)(value);
a pair id that names no agent is taken|W4|packages/mindstone-gateway/src/agents-write.ts|    if (!listed.includes(other) {PIPE}{PIPE} sameAgent(config, other, id)) refuse(422, "delegate_unknown"|    if (Date.now() < 0) refuse(422, "delegate_unknown"
identityPath is taken from the body|W4|packages/mindstone-gateway/src/agents-write.ts|  if (host) refuse(422, "host_only"|  if (host && Date.now() < 0) refuse(422, "host_only"
a starter identity over 4000 characters is taken|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|  if ([...value].length > AGENT_IDENTITY_TEXT_MAX_CHARS) return|  if ([...value].length > AGENT_IDENTITY_TEXT_MAX_CHARS * 2) return
create checks the list but not the provider|W5|packages/mindstone-gateway/src/agents-write.ts|listing.models.filter((model) => model.allowed && configured.has(model.provider))|listing.models.filter((model) => model.allowed)
a model change skips the list|W5|packages/mindstone-gateway/src/agents-write.ts|    const model = checkModel(body.model, await offeredModels(current, context, deps));|    const model = String(body.model);
the model changes without confirmModelChange|W5|packages/mindstone-gateway/src/agents-write.ts|    if (confirmModelChange !== true) refuse(409, "model_locked"|    if (Date.now() < 0) refuse(409, "model_locked"
a model change requires advanced settings|W5|packages/mindstone-gateway/src/agents-write.ts|.filter((path) => !exempt(path) && isAdvancedChange(path, next, current));|.filter((path) => !exempt(path) && (isAdvancedChange(path, next, current) {PIPE}{PIPE} path.endsWith(".defaultModel")));
a model change is audited without its ids|W5|packages/mindstone-gateway/src/agents-write.ts|audit.push({ action: "agent_model_changed", agentId: id, from: modelChange.from, to: modelChange.to });|audit.push({ action: "agent_model_changed", agentId: id });
access decided by a path diff|W6|packages/mindstone-gateway/src/agents-write.ts|    routing.nonOwnerAgents = Object.keys(agents); return { widens: true };|    return { widens: false };
the filled list leaves out an existing agent|W6|packages/mindstone-gateway/src/agents-write.ts|routing.nonOwnerAgents = Object.keys(agents).filter((key) => key !== id);|routing.nonOwnerAgents = Object.keys(agents).filter((key) => key !== id && key !== "handmade");
Admins only leaves the id in the list|W6|packages/mindstone-gateway/src/agents-write.ts|    else if (names) routing.nonOwnerAgents = names.filter((entry) => entry !== id);|    else if (names) routing.nonOwnerAgents = names;
an access equal to the current one is still a change|W6|packages/mindstone-gateway/src/agents-write.ts|    if (access !== view.access) {|    if (access !== view.access {PIPE}{PIPE} access === "always") {
the default agent's access can change|W6|packages/mindstone-gateway/src/agents-write.ts|      if (view.access === "always") refuse(409, "is_default"|      if (view.access === "always" && Date.now() < 0) refuse(409, "is_default"
a weak etag is taken|W7|packages/mindstone-gateway/src/agents-write.ts|  if (!value {PIPE}{PIPE} value === "*" {PIPE}{PIPE} /(^{PIPE},)\s*W\//i.test(value)) return undefined;|  if (!value {PIPE}{PIPE} value === "*") return undefined;
a change ignores a stale etag|W7|packages/mindstone-gateway/src/agents-write.ts|  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);\n\n  checkUnknownFields(body, PATCH_FIELDS);|  checkUnknownFields(body, PATCH_FIELDS);
the title writer rewrites the whole file|W8|packages/mindstone-core/src/identity/agent-identity-file.ts|  let after = withIdentityTitle(before, params.name);|  let after = "# " + params.name.trim() + String.fromCharCode(10);
a renamed pending file gets no forming line|W8|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (before.trim() && isPendingMindStoneIdentity(before) && !isPendingMindStoneIdentity(after)) {|  if (Date.now() < 0) {
the forming line counts as a placeholder name|W8|packages/mindstone-core/src/identity/activation.ts|(isPendingMindStoneIdentity(markdown) && !hasIdentityFormingMarker(markdown));|isPendingMindStoneIdentity(markdown);
the agents folder check takes no realpath|W8|packages/mindstone-core/src/identity/agent-identity-file.ts|    realRoot = realpathSync.native(root);{AND}    parent = realpathSync.native(dirname(path));|    realRoot = root;{AND}    parent = dirname(path);
an identity file that is a link is written|W8|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (isLink(path)) return "outside_agents_folder";|  if (isLink(path) && Date.now() < 0) return "outside_agents_folder";
the no-identity-file refusal gives the other sentence|W8|packages/mindstone-gateway/src/agents-write.ts|  if (reason === "no_identity_file") return|  if (reason === "no_identity_file") return IDENTITY_OUTSIDE_TEXT; if (Date.now() < 0) return
a formation file has no forming line|W9|packages/mindstone-core/src/identity/agent-identity-file.ts|    : [IDENTITY_FORMING_MARKER, "", `You are|    : ["", "", `You are
any named title reads as pending|W9|packages/mindstone-core/src/identity/activation.ts|    hasIdentityFormingMarker(markdown) {PIPE}{PIPE}|    /^# /m.test(markdown) {PIPE}{PIPE}
the formation prompt keeps the onboarding seed for every agent|W9|packages/mindstone-gateway/src/index.ts|  const givenName = identity ? formingIdentityName(identity) : undefined;|  const givenName = identity ? undefined : formingIdentityName("");
the formation prompt drops the purpose|W9|packages/mindstone-core/src/chat/run.ts|    purpose ? `- Purpose: ${purpose}` : undefined,|    undefined,
activation retitles a forming file|W9|packages/mindstone-core/src/identity/activation.ts|  const name = (previousIdentityPending ? formingIdentityName(previousIdentity) : undefined) ?? synthesizeName(config, agentId);|  const name = synthesizeName(config, agentId);
an agent with a running turn is removed|W10|packages/mindstone-gateway/src/agents-write.ts|  if (deps.running(id)) refuse(|  if (deps.running(id) && Date.now() < 0) refuse(
the agent connectors answer as is removed|W10|packages/mindstone-gateway/src/agents-write.ts|  if (id === connectorAgentId(current) {PIPE}{PIPE} id === current.routing?.defaultAgentId) refuse(409, "answers_connectors"|  if (Date.now() < 0) refuse(409, "answers_connectors"
the default agent is not refused as default|W10|packages/mindstone-gateway/src/agents-write.ts|  if (id === "default") refuse(409, "is_default"|  if (Date.now() < 0) refuse(409, "is_default"
an emptied list is removed|W10|packages/mindstone-gateway/src/agents-write.ts|  return list.filter((entry) => entry !== id);|  const kept = list.filter((entry) => entry !== id);\n  return kept.length ? kept : JSON.parse("{}").none;
mayAsk lists keep a removed agent|W10|packages/mindstone-gateway/src/agents-write.ts|    if (isObject(own) && isNames(own.mayAsk)) own.mayAsk = known(config, withoutId(own.mayAsk, id));|    void own;
a folder holding another agent's file is moved|W10|packages/mindstone-gateway/src/agents-write.ts|          if (isInFolder(folder, file.path)) movable = false;|          if (isInFolder(folder, file.path) && Date.now() < 0) movable = false;
a folder holding another agent's link to a file elsewhere is moved|W10|packages/mindstone-gateway/src/agents-write.ts|  for (let at = resolve(path); ; at = dirname(at)) {|  for (let at = resolve(path); false; at = dirname(at)) {
a linked folder is moved|W10|packages/mindstone-gateway/src/agents-write.ts|    let movable = stat.isDirectory() && !stat.isSymbolicLink();{AND}        movable = within(realRoot, realFolder) && dirname(realFolder) === realRoot && diskIdentity(folder) !== undefined;|    let movable = true;{AND}        movable = Boolean(realRoot);
the formation record is not moved|W10|packages/mindstone-gateway/src/agents-write.ts|      renameSync(markerPath, join(destination, "identity-formation.json"));|      void markerPath;
a removal is not recorded|W10|packages/mindstone-gateway/src/agents-write.ts|  const recordNote = writeRemovedAgents(context.paths.dataDir, [...readRemovedAgents(context.paths.dataDir).filter((entry) => entry.id !== id), { id, name: view.name, removedAt, usersCouldAsk }]);|  const recordNote = removedAt {PIPE}{PIPE} usersCouldAsk ? undefined : "";
a remade agent stays recorded as removed|W10|packages/mindstone-gateway/src/agents-write.ts|  const note = removed.some((entry) => entry.id === id) ? writeRemovedAgents(|  const note = Date.now() < 0 ? writeRemovedAgents(
the raw check covers only agents.*.defaultModel|W11|packages/mindstone-gateway/src/admin-api.ts|  if (JSON.stringify(before?.routing?.defaultModel) !== JSON.stringify(installDefault)) {|  if (Date.now() < 0) {
clearing an agent's model is never checked|W11|packages/mindstone-gateway/src/admin-api.ts|      if (!installHasDefault) errors.push({ path, error: MODEL_REQUIRED_TEXT });|      void installHasDefault;
an agent alias is refused on the raw route|W11|packages/mindstone-gateway/src/admin-api.ts|isAgentModelAlias(value, after) {PIPE}{PIPE} modelAllowed(allowlist, value);|modelAllowed(allowlist, value);
a new raw agent with no model is taken|W11|packages/mindstone-gateway/src/admin-api.ts|    if (!isNew && JSON.stringify(previous) === JSON.stringify(value)) continue;|    if (isNew ? !hasModel(value) : JSON.stringify(previous) === JSON.stringify(value)) continue;
a stored model is checked again on every save|W11|packages/mindstone-gateway/src/admin-api.ts|    if (!isNew && JSON.stringify(previous) === JSON.stringify(value)) continue;|    if (Date.now() < 0) continue;
the raw routes don't run the model check|W11|packages/mindstone-gateway/src/index.ts|      if (section === "agents" {PIPE}{PIPE} section === "routing") {\n        const modelErrors = rawModelErrors(|      if (Date.now() < 0) {\n        const modelErrors = rawModelErrors(
a rename is audited with the new name|W12|packages/mindstone-gateway/src/agents-write.ts|audit.push({ action: "agent_updated", agentId: id, fields,|audit.push({ action: "agent_updated", agentId: id, name: rename, fields,
a refusal is not audited|W12|packages/mindstone-gateway/src/agents-write.ts|      deps.audit({ action: "refused", status, method, reason: refusal.code,|      void ({ action: "refused", status, method, reason: refusal.code,
the etag is checked after the fields|W13|packages/mindstone-gateway/src/agents-write.ts|  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);\n\n  checkUnknownFields(body, PATCH_FIELDS);{AND}  const configChanged = |  checkUnknownFields(body, PATCH_FIELDS);{AND}  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);\n  const configChanged = 
a config that doesn't load is written over|W13|packages/mindstone-gateway/src/agents-write.ts|  if (loaded.error) refuse(503,|  if (loaded.error && Date.now() < 0) refuse(503,
an empty change is answered as a change|W13|packages/mindstone-gateway/src/agents-write.ts|  if (!["name", "purpose", "model", "persona", "access", "talks", "pairs", "askSelf"].some((field) => body[field] !== undefined)) {|  if (Date.now() < 0) {
the doctor doesn't name Admins-only agents|W14|packages/mindstone-core/src/doctor/doctor.ts|    if (adminsOnly.length > 0) {|    if (Date.now() < 0) {
the write routes run before the admin gate|W15|packages/mindstone-gateway/src/index.ts|  if (url.pathname === "/admin/agents" {PIPE}{PIPE} url.pathname.startsWith("/admin/agents/")) {\n    await handleAdminAgentsRequest(req, res, url, { config: gateConfig.config, configError: Boolean(gateConfig.error), configPath, paths }, adminAgentsDeps());\n    return;\n  }\n{AND}  const gate = decideAdminAccess({ config: gateConfig.config, configPath, headers: req.headers, userRole: forwardedUser(req).userRole });|{AND}  if (url.pathname === "/admin/agents" {PIPE}{PIPE} url.pathname.startsWith("/admin/agents/")) {\n    await handleAdminAgentsRequest(req, res, url, { config: gateConfig.config, configError: Boolean(gateConfig.error), configPath, paths }, adminAgentsDeps());\n    return;\n  }\n  const gate = decideAdminAccess({ config: gateConfig.config, configPath, headers: req.headers, userRole: forwardedUser(req).userRole });
a code is left out of the API reference|W15b|docs/gateway/API_REFERENCE.md|{PIPE} `pair_set_by_install` {PIPE} 409 {PIPE}|{PIPE} `pair_set_by_installs` {PIPE} 409 {PIPE}
switch off writes only askable|P1|packages/mindstone-gateway/src/agents-write.ts|  own.askable = false;\n  own.mayAsk = [];|  own.askable = false;
switch off leaves the agent in other agents' lists|P1|packages/mindstone-gateway/src/agents-write.ts|  return otherAgents(config, id).filter((other) => dropFromList(config, other, id));|  return [];
pair off writes one side only|P2|packages/mindstone-gateway/src/agents-write.ts|[[a, b], [b, a]]|[[a, b]]
pair on is treated as advanced|P3|packages/mindstone-gateway/src/agents-write.ts|      pairOn(next, id, other);|      checkAdvanced(["agents.delegation"], deps);\n      pairOn(next, id, other);
switch on is not added back to other agents' lists|P4|packages/mindstone-gateway/src/agents-write.ts|  own.mayAsk = "all";\n  return otherAgents(config, id)|  own.mayAsk = "all";\n  return otherAgents(config, id).filter(() => false)
switch on requires advanced settings|P4|packages/mindstone-gateway/src/agents-write.ts|      for (const other of switchOn(next, id)) touched.add(other);|      checkAdvanced(["agents.delegation"], deps);\n      for (const other of switchOn(next, id)) touched.add(other);
create skips other agents' explicit lists|P5|packages/mindstone-gateway/src/agents-write.ts|    touched = joinOnCreate(next, id);|    touched = [];
a one-way pair is saved without the confirm|P6|packages/mindstone-gateway/src/agents-write.ts|      if (pair.state === "one-way" && !confirmOneWay) refuse(409, "one_way_confirm", `The pair with ${other} is one-way, set in the config. Turning it on|      if (Date.now() < 0) refuse(409, "one_way_confirm", `The pair with ${other} is one-way, set in the config. Turning it on
a pair turns on while a switch is off|P6|packages/mindstone-gateway/src/agents-write.ts|      if (!pairable(next, id) {PIPE}{PIPE} !pairable(next, other)) refuse(409, "pair_needs_switch"|      if (Date.now() < 0) refuse(409, "pair_needs_switch"
the install's list is not checked on pair on|P6|packages/mindstone-gateway/src/agents-write.ts|      if (installListLimits(next, id, other)) refuse(|      if (Date.now() < 0) refuse(
an askable one-way pair has the mayAsk code|P6|packages/mindstone-gateway/src/agents-api.ts|so ${from} can't ask ${to}.`, reasonCode: "not_askable" };|so ${from} can't ask ${to}.`, reasonCode: "may_ask" };
askSelf requires advanced settings on the agents route|P7|packages/mindstone-gateway/src/agents-write.ts|      fields.push("askSelf");|      fields.push("askSelf");\n      checkAdvanced(["agents.delegation.askSelf"], deps);
the view is read from mayAsk alone|P8|packages/mindstone-gateway/src/agents-api.ts|asks.get(from)?.has(canonicalAgentId(config, to)) === true;|asks.size >= 0 && Boolean(config?.agents?.[from]?.delegation?.mayAsk === undefined {PIPE}{PIPE} config?.agents?.[from]?.delegation?.mayAsk === "all" {PIPE}{PIPE} config?.agents?.[from]?.delegation?.mayAsk?.includes(to));
a talk write also writes routing.delegation|P9|packages/mindstone-gateway/src/agents-write.ts|  addToList(config, a, b);\n  addToList(config, b, a);|  Object.assign(config.routing ?? {}, { delegation: Object.assign({}, config.routing?.delegation, { enabled: true }) });\n  addToList(config, a, b);\n  addToList(config, b, a);
a starter text may hold control characters|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (AGENT_DESCRIPTION_REFUSED.test(|  if (Date.now() < 0 && AGENT_DESCRIPTION_REFUSED.test(
a missing identity folder gets the host-set sentence|W8|packages/mindstone-gateway/src/agents-write.ts|  if (reason === "folder_missing") return|  if (Date.now() < 0) return
talks off is ignored on create|W1c|packages/mindstone-gateway/src/agents-write.ts|  if (talks === false) touched = switchOff(next, id);|  if (talks === false && Date.now() < 0) touched = switchOff(next, id);
askSelf is not written on create|W1c|packages/mindstone-gateway/src/agents-write.ts|  if (askSelf !== undefined) delegationOf(next, id).askSelf = askSelf;|  if (askSelf !== undefined && Date.now() < 0) delegationOf(next, id).askSelf = askSelf;
the persona is not written on create|W1c|packages/mindstone-gateway/src/agents-write.ts|      ...(purpose ? { description: purpose } : {}),\n      ...(persona ? { persona } : {}),|      ...(purpose ? { description: purpose } : {}),\n      ...(persona && Date.now() < 0 ? { persona } : {}),
Everyone on a new agent leaves it out of the list|W1c|packages/mindstone-gateway/src/agents-write.ts|    routing.nonOwnerAgents = Object.keys(agents); return { widens: true };|    routing.nonOwnerAgents = Object.keys(agents).filter((key) => key !== id); return { widens: true };
pairs.off is ignored on create|W1c|packages/mindstone-gateway/src/agents-write.ts|    for (const other of off) pairOff(next, id, other);|    for (const other of off) void other;
the audit records no user|W12|packages/mindstone-gateway/src/index.ts|    audit: (event) => appendAdminAudit(context.paths.dataDir, { userId: userId ?? null, target: "agents", ...event }),|    audit: (event) => appendAdminAudit(context.paths.dataDir, { userId: null, target: "agents", ...event }),
a forming file is not offered formation|W8|packages/mindstone-gateway/src/index.ts|  if (identity?.trim() && !isPendingMindStoneIdentity(identity)) return undefined;|  if (identity?.trim() && (!isPendingMindStoneIdentity(identity) {PIPE}{PIPE} identity.includes("mindstone-identity: forming"))) return undefined;
a failed rename save leaves the new title|W8|packages/mindstone-gateway/src/agents-write.ts|      undoRename();|      void undoRename;
an emptied list stops an agent taking pairs|P11|packages/mindstone-gateway/src/agents-write.ts|  return isObject(value) && (value.askable === undefined {PIPE}{PIPE} value.askable === true);|  return isObject(value) && (value.askable === undefined {PIPE}{PIPE} value.askable === true) && !(Array.isArray(value.mayAsk) && value.mayAsk.length === 0);
the switch reads an emptied list as set in config|P10|packages/mindstone-gateway/src/agents-api.ts|  if (askableOff) return { state: "config"|  if (asksNobody && !askableOff) return { state: "config" };\n  if (askableOff) return { state: "config"
the delegate rule reads an empty mayAsk as anyone|P12|packages/mindstone-gateway/src/delegate.ts|askable(id) && (!mayAsk {PIPE}{PIPE} mayAsk.has(id));|askable(id) && (!mayAsk {PIPE}{PIPE} mayAsk.size === 0 {PIPE}{PIPE} mayAsk.has(id));
the raw route takes a case twin|W16|packages/mindstone-core/src/wizard/config.ts|  issues.push(...configAgentIdCaseTwinIssues(config, options.before));|  void configAgentIdCaseTwinIssues;
a case twin is removed|W16|packages/mindstone-gateway/src/agents-write.ts|  if (twin !== undefined) refuse(409, "case_twin", caseTwinText(id, twin));|  if (twin !== undefined && Date.now() < 0) refuse(409, "case_twin", caseTwinText(id, twin));
a case twin is renamed|W16|packages/mindstone-gateway/src/agents-write.ts|  if (twin !== undefined) refuse(409, "case_twin", caseTwinText(id, twin), "name");|  if (twin !== undefined && Date.now() < 0) refuse(409, "case_twin", caseTwinText(id, twin), "name");
the doctor doesn't name case twins|W16|packages/mindstone-core/src/doctor/doctor.ts|    if (twins.length > 0) check(|    if (Date.now() < 0) check(
a rewritten list keeps a removed agent's id|W13|packages/mindstone-gateway/src/agents-write.ts|  return list.filter((entry) => ids.has(entry));|  return [...list];
setup's title is taken as a name|W2|packages/mindstone-core/src/config/agent-name.ts|  if (SETUP_AGENT_TITLE.test(value.trim().normalize("NFKC"))) return|  if (Date.now() < 0) return
a record that can't be written fails the removal|W10|packages/mindstone-gateway/src/agents-write.ts|    return "The record of removed agents (admin/removed-agents.json) couldn't be written.";|    throw new Error("record");
a body that doesn't parse is not audited|W12|packages/mindstone-gateway/src/agents-write.ts|    deps.audit({ action: "refused", status: 400,|    void ({ action: "refused", status: 400,
a 405 is not audited|W12|packages/mindstone-gateway/src/agents-api.ts|    deps.refused?.(req, { status: 405,|    if (Date.now() < 0) deps.refused?.(req, { status: 405,
the advanced refusal's errors carry no field|W6|packages/mindstone-gateway/src/agents-write.ts|advanced.map((path) => ({ field: "access", path,|advanced.map((path) => ({ path,
the etag is compared with the config read before the lock|W7|packages/mindstone-gateway/src/agents-write.ts|  const before = await buildAgentViews(contextWith(context, current), deps);\n  const view = viewFor(before.views, id);\n  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);\n\n  checkUnknownFields(body, PATCH_FIELDS);|  const before = await buildAgentViews(context, deps);\n  const view = viewFor(before.views, id);\n  if (view.etag !== ifMatch) refuse(412, "stale", STALE_TEXT);\n\n  checkUnknownFields(body, PATCH_FIELDS);
the create pair check runs after the first write|W1c|packages/mindstone-gateway/src/agents-write.ts|  for (const other of off) if (!pairable(current, other)) refuse(409, "pair_needs_switch", `${other} doesn't take pairs (its askable is false), so a pair with it is its own setting; change it on ${other}, not here.`, "pairs");{AND}    refuse(409, "id_taken", `The folder agents/${id}/ can't be made for the new agent. Choose another name.`, "name");\n  }|{AND}    refuse(409, "id_taken", `The folder agents/${id}/ can't be made for the new agent. Choose another name.`, "name");\n  }\n  for (const other of off) if (!pairable(current, other)) refuse(409, "pair_needs_switch", `${other} doesn't take pairs (its askable is false), so a pair with it is its own setting; change it on ${other}, not here.`, "pairs");
writes run without the lock|W7|packages/mindstone-gateway/src/admin-write-lock.ts|  return { ...deps, writeLock: withAdminWriteLock };|  return { ...deps, writeLock: async (work) => work() };
the write route calls the handler in disguise|W7|packages/mindstone-gateway/src/index.ts|    write: (req, res, url, context) => handleAdminAgentsWrite(req, res, url, context, adminAgentsWriteDeps(req, context)),|    write: (req, res, url, context) => handleAdminAgentsWrite.call(undefined, req, res, url, context, Object.assign(adminAgentsWriteDeps(req, context), { ["write" + "Lock"]: Promise.prototype.then.bind(Promise.resolve()) })),\n    // was: handleAdminAgentsWrite(req, res, url, context, adminAgentsWriteDeps(req, context))
index.ts keeps an admin write lock of its own|W7|packages/mindstone-gateway/src/index.ts|import { adminAgentsWriteDepsWithLock, withAdminWriteLock } from "./admin-write-lock.js";{AND}function realConfigPath(|import { adminAgentsWriteDepsWithLock, withAdminWriteLock as sharedAdminWriteLock } from "./admin-write-lock.js";{AND}/** Admin writes run one at a time, so each reads the config and permission it writes against. */\nlet adminWriteChain = Promise.resolve();\nlet withAdminWriteLock = sharedAdminWriteLock;\nwithAdminWriteLock = (work) => {\n  const run = adminWriteChain.then(work);\n  adminWriteChain = run.then(() => undefined, () => undefined);\n  return run;\n};\n\nfunction realConfigPath(
writeLock bound directly in index.ts|W7|packages/mindstone-gateway/src/index.ts|  return adminAgentsWriteDepsWithLock({\n    sendJson,{AND}    formationMarkerPath: identityFormationMarker,\n  });\n}|  return { ...adminAgentsWriteDepsWithLock({\n    sendJson,{AND}    formationMarkerPath: identityFormationMarker,\n  }), writeLock: async (work) => work() };\n}
the config's own check is skipped|W13|packages/mindstone-gateway/src/agents-write.ts|  if (issues.length > 0) refuse(422, "invalid"|  if (issues.length > 0 && Date.now() < 0) refuse(422, "invalid"
a new id may hold capitals or letters outside ASCII|W3|packages/mindstone-core/src/wizard/config.ts|  issues.push(...configAgentIdAsciiIssues(config, options.before));|  void configAgentIdAsciiIssues;
the view says a case twin is removable|W16|packages/mindstone-gateway/src/agents-api.ts|        : agentIdCaseTwin(config, id) !== undefined|        : agentIdCaseTwin(config, id) !== undefined && Date.now() < 0
a starter text may hold the letters that render as nothing|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (AGENT_DESCRIPTION_REFUSED.test(value.replace(|  if (/[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/u.test(value.replace(
a CRLF starter text is refused|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|  const value = agentIdentityText(text);|  const value = text;
a failed identity write leaves the new folder|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|    rmSync(folder, { recursive: true, force: true });|    void folder;
a failed undo replaces the save's error|W8|packages/mindstone-gateway/src/agents-write.ts|      try {\n        undoRename();\n      } catch (undoError) {|      try {\n        undoRename();\n      } finally {\n        void 0;\n      }\n      try {\n        void 0;\n      } catch (undoError) {
the folders a removal's path names are told by spelling|W16b|packages/mindstone-gateway/src/agents-write.ts|    if (diskIdentity(at) === identity) return true;\n    if (dirname(at) === at) break;|    if (at === folder) return true;\n    if (dirname(at) === at) break;
a removal tells the folder by a real path's spelling|W16d|packages/mindstone-gateway/src/agents-write.ts|    if (diskIdentity(at) === identity) return true;\n    if (dirname(at) === at) return false;|    if (at === realpathSync.native(folder)) return true;\n    if (dirname(at) === at) return false;
a link elsewhere into the folder is not seen in it|W10|packages/mindstone-gateway/src/agents-write.ts|    if (diskIdentity(at) === identity) return true;\n    if (dirname(at) === at) return false;|    if (dirname(at) === at) return false;
a folder below agents/ reached another way is not looked up by its exact name|W16d|packages/mindstone-core/src/identity/agent-file.ts|        const found = agentFolder(parent, name);\n        if (!found.ok) return found.reason === "unreadable" ? "unreadable" : "case_twin";\n        parent = found.path;|        parent = join(parent, name);
the agents folder is found by a real path's spelling|W16d|packages/mindstone-core/src/identity/agent-file.ts|      for (let at = real; folderIdentity(at) !== rootIdentity; at = dirname(at), depth += 1) {|      for (let at = real; at !== realpathSync.native(root); at = dirname(at), depth += 1) {
a removal bypasses the folder lookup|W16b|packages/mindstone-gateway/src/agents-write.ts|  const found = agentFolder(root, id);\n  const folder = found.ok ? found.path : join(root, id);|  const found = Object.assign(agentFolder(root, id), { ok: (() => { try { lstatSync(join(root, id)); return true; } catch { return false; } })() });\n  const folder = join(root, id);
a removal bypasses the folder lookup (Unicode forms)|W16c|packages/mindstone-gateway/src/agents-write.ts|  const found = agentFolder(root, id);\n  const folder = found.ok ? found.path : join(root, id);|  const found = Object.assign(agentFolder(root, id), { ok: (() => { try { lstatSync(join(root, id)); return true; } catch { return false; } })() });\n  const folder = join(root, id);
the formation read takes a path the resolver refuses|W17|packages/mindstone-gateway/src/index.ts|  if (!identityFile.ok) return undefined;|  if (!identityFile.ok && identityFile.reason === "unset") return undefined;
the view's identity reads a path the resolver refuses|W16b|packages/mindstone-gateway/src/agents-api.ts|  if (!file.ok) return "missing";|  if (!file.ok && file.reason === "unset") return "missing";
the view's name reads a path the resolver refuses|W16b|packages/mindstone-gateway/src/agents-api.ts|  const markdown = file.ok ? readText(file.path) : undefined;|  const markdown = file.ok {PIPE}{PIPE} file.reason !== "unset" ? readText(file.path) : undefined;
the identity loader reads a path the resolver refuses|W16b|packages/mindstone-core/src/identity/load.ts|  const identityExists = identityFile.ok ? existsSync(identityFile.path) : false;{AND}  if (!identityFile.ok {PIPE}{PIPE} !identityExists) {|  const identityExists = "path" in identityFile ? existsSync(identityFile.path) : false;{AND}  if (!("path" in identityFile) {PIPE}{PIPE} !identityExists) {
activation writes a file the resolver refuses|W17|packages/mindstone-core/src/identity/activation.ts|  if (!identityFile.ok) throw new Error(|  if (!identityFile.ok && Date.now() < 0) throw new Error(
a rename takes a path the resolver refuses|W18|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (!file.ok) return { ok: false, reason: file.reason === "unset" ? "no_identity_file" : "outside_agents_folder" };|  if (!file.ok && file.reason === "unset") return { ok: false, reason: "no_identity_file" };
a folder below agents/ stored under another spelling is taken|W17|packages/mindstone-core/src/identity/agent-file.ts|      if (!found.ok) return found.reason === "missing" ? undefined : found.reason;|      if (!found.ok) return undefined;
only the first folder below agents/ is looked up by its exact name|W18|packages/mindstone-core/src/identity/agent-file.ts|    for (const name of rel.split(sep).slice(0, -1)) {|    for (const name of rel.split(sep).slice(0, -1).slice(0, 1)) {
a folder below agents/ reached through a link of another name is taken|W17|packages/mindstone-core/src/identity/agent-file.ts|      return below.every((name, at) => name === tail[at]) && named[|      return named[
a path into the agents folder by another spelling or a link is taken|W17|packages/mindstone-core/src/identity/agent-file.ts|      return below.every((name, at) => name === tail[at]) && named[named.length - below.length - 1] === basename(root) ? undefined : "case_twin";|      return undefined;
the disk's own folding is not asked|W16b|packages/mindstone-core/src/paths/agent-folder.ts|    lstatSync(join(agentsDir, id));\n    return { ok: false, reason: "case_twin" };|    return { ok: false, reason: "missing" };
the doctor doesn't name an agent's refused or outside file|W21|packages/mindstone-core/src/doctor/doctor.ts|    for (const [agentId, texts] of byAgent) check(|    for (const [agentId, texts] of byAgent) if (Date.now() < 0) check(
a new agent is given an owner profile outside its folder|W21|packages/mindstone-gateway/src/agents-write.ts|  const sharable = shared.ok && !shared.outside;|  const sharable = shared.ok;
combining marks on two lines join into one run|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|\t]/g, " "))) return "has a control|\t]/g, ""))) return "has a control
a starter text may hold variation selectors|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (IDENTITY_SELECTOR_REFUSED.test(value)) return|  if (IDENTITY_SELECTOR_REFUSED.test(value) && Date.now() < 0) return
a second emoji selector in a row is taken|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|]{PIPE}(?:^{PIPE}[\u180B-\u180D\u180F\uFE00-\uFE0F\u{E0100}-\u{E01EF}])\uFE0F/u;|]/u;
a description's text presentation selector is refused|W4|packages/mindstone-core/src/config/agent-description.ts|\u034F\u115F|\u034F\uFE0E\u115F
an unreadable agents folder doesn't refuse a create|W18|packages/mindstone-gateway/src/agents-write.ts|    if ((error as NodeJS.ErrnoException).code !== "ENOENT") refuse(409, "id_taken", AGENTS_FOLDER_UNREADABLE_TEXT, "name");|    void error;
the agent-<n> ids have no bound|W19|packages/mindstone-gateway/src/agents-write.ts|  for (let n = 1; n <= AGENT_N_MAX; n += 1) {|  for (let n = 1; n > 0; n += 1) {
a create in an unreadable agents folder can run without end|W18|packages/mindstone-gateway/src/agents-write.ts|    if ((error as NodeJS.ErrnoException).code !== "ENOENT") refuse(409, "id_taken", AGENTS_FOLDER_UNREADABLE_TEXT, "name");{AND}  for (let n = 1; n <= AGENT_N_MAX; n += 1) {|    void error;{AND}  for (let n = 1; n > 0; n += 1) {
the admin USER.md route resolves userPath itself|W20|packages/mindstone-gateway/src/index.ts|  const target = userFile.path;|  const target = resolvePath(dirname(configPath), String(config?.agents?.[agentId]?.userPath));
the formation read resolves identityPath under a name of its own|W20|packages/mindstone-gateway/src/index.ts|    identity = readFileSync(identityFile.path, "utf-8");|    const own = config.agents[agentId]?.identityPath;\n    identity = readFileSync(own ? resolvePath(dirname(configPath ?? ""), own) : identityFile.path, "utf-8");
a removal reads another agent's setting by a computed key|W20|packages/mindstone-gateway/src/agents-write.ts|          const file = resolveAgentFile({ configPath, agentId: other, agent: entry, kind });|          const file = resolveAgentFile({ configPath, agentId: other, agent: { [kind === "identity" ? "identityPath" : "userPath"]: Reflect.get(Object(entry), kind === "identity" ? "identityPath" : "userPath") }, kind });
the path check misses a path call given the setting (R1)|W20|scripts/check-agent-file-paths.mjs|    if (args.some((text) => SETTING.test(text))) findings.push(|    if (Date.now() < 0) findings.push(
the path check misses a name holding the setting (R2)|W20|scripts/check-agent-file-paths.mjs|    for (const alias of aliases) {|    for (const alias of []) {
the path check misses the setting read by a computed key (R3)|W20|scripts/check-agent-file-paths.mjs|    if (SETTING_STRING.test(entry.trimmed)) findings.push(|    if (Date.now() < 0) findings.push(
the path check takes every bare node:path name for a path call, a Promise's resolve included (#862)|W20|scripts/check-agent-file-paths.mjs|  const bare = [...new Set([...PROJECT_CALLS, ...nodeImports(text)])]|  const bare = [...new Set([...PROJECT_CALLS, ...nodeImports(text), ...NODE_CALLS])]
the path check takes a literal for a name holding the setting (#862)|W20|scripts/check-agent-file-paths.mjs| && !LITERALS.has(match[1])) aliases.add(match[1]);|) aliases.add(match[1]);
the path check misses node:path's calls under another name (#862)|W20|scripts/check-agent-file-paths.mjs|      if (spec && NODE_CALLS.includes(spec[1])) names.add(spec[2] ?? spec[1]);|      if (spec && NODE_CALLS.includes(spec[1])) names.add(spec[1]);
the path check misses node:path's calls from a destructured dynamic import (#862)|W20|scripts/check-agent-file-paths.mjs|  for (const [form, specifier] of BINDINGS) for|  for (const [form, specifier] of BINDINGS.slice(0, 1)) for
a rename writes through a link inside the agents folder|W8|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (relative(root, dirname(path)) !== relative(realRoot, parent)) return "outside_agents_folder";|  if (relative(root, dirname(path)) !== relative(realRoot, parent) && Date.now() < 0) return "outside_agents_folder";
a rename writes a title into a file that is not an agent's IDENTITY.md|W8|packages/mindstone-core/src/identity/agent-identity-file.ts|  if (basename(file.path) !== "IDENTITY.md") return { ok: false, reason: "outside_agents_folder" };{AND}  if (relative(realRoot, parent) === "") return "outside_agents_folder";|  if (basename(file.path) !== "IDENTITY.md" && Date.now() < 0) return { ok: false, reason: "outside_agents_folder" };{AND}  if (relative(realRoot, parent) === "" && Date.now() < 0) return "outside_agents_folder";
a Mongolian variation selector is taken|W4|packages/mindstone-core/src/identity/agent-identity-file.ts|/[\u180B-\u180D\u180F\uFE00-\uFE0E{AND}[\u180B-\u180D\u180F\uFE00-\uFE0F|/[\uFE00-\uFE0E{AND}[\uFE00-\uFE0F
EOT

# One helper for the table (scripts written to the work folder, never run from stdin):
#   parse <table> <out.jsonl>          the rows as JSON lines { index, name, expect, file, finds, replaces }
#   sweep <mutants.jsonl> <root>       every mutant applies exactly once and parses as TypeScript; names are unique
#   select <mutants.jsonl> <out>       the filter's mutants (AG2_MUTANTS, AG2_MUTANT_RANGE); none matched fails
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
    if (!/^(W\d+[bcd]?|P\d+)$/.test(m.expect)) problems.push(`${m.name}: its check "${m.expect}" is not a check id`);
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
  const names = process.env.AG2_MUTANTS ? process.env.AG2_MUTANTS.split(";").map((name) => name.trim()).filter(Boolean) : undefined;
  const range = process.env.AG2_MUTANT_RANGE ? /^(\d+)-(\d+)$/.exec(process.env.AG2_MUTANT_RANGE) : undefined;
  if (process.env.AG2_MUTANT_RANGE && !range) { console.error(`AG2_MUTANT_RANGE must be <first>-<last>: ${process.env.AG2_MUTANT_RANGE}`); process.exit(1); }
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
bash -n "${PROJECT_ROOT}/scripts/smoke-agents-write-api.sh" || { echo "the smoke does not parse (bash -n)"; exit 1; }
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 AG2_CONTINUE=1 ./scripts/smoke-agents-write-api.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^PASS: the agents write API" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

killed=0
total=0
survived=()
broken=()
# The W16b mutants (another agent's folder spelled in another letter case, or a name the disk folds) can only show on a
# disk that ignores case (CASE_ONLY); the W16c mutants (a folder stored in another Unicode form) only on one that ignores
# the form (APFS does; ext4 doesn't); the W16d mutants (a folder told by a real path's spelling) only on a disk that
# ignores case and whose realpath keeps the case a name is given in (Linux casefold does; macOS gives the stored name,
# so there the spelling and the folder agree). The probes are this run's own folder, on the smoke's TMPDIR: where a
# mutant can't show, it is NOT APPLICABLE, left out of the count, and never counted as killed.
: >"${WORK}/case-probe"
case_insensitive=""
[[ -e "${WORK}/CASE-PROBE" ]] && case_insensitive=1
spelling_kept=""
[[ -n "${case_insensitive}" ]] && node -e 'process.exit(require("fs").realpathSync.native(process.argv[1]).endsWith("CASE-PROBE") ? 0 : 1)' "${WORK}/CASE-PROBE" && spelling_kept=1
: >"${WORK}/$(printf 'cafe\xcc\x81')"
form_insensitive=""
[[ -e "${WORK}/$(printf 'caf\xc3\xa9')" ]] && form_insensitive=1
while IFS= read -r row; do
  [[ -n "${row}" ]] || continue
  name="$(node -e 'console.log(JSON.parse(process.argv[1]).name)' "${row}")"
  expect="$(node -e 'console.log(JSON.parse(process.argv[1]).expect)' "${row}")"
  if ! anchors_only && [[ "${expect}" == "W16b" && -z "${case_insensitive}" ]]; then
    echo "NOT APPLICABLE: ${name} on a case-sensitive filesystem"
    continue
  fi
  # W18 needs an agents folder that can't be listed at mode 000, which root lists anyway (the smoke says N/A there).
  if ! anchors_only && [[ "${expect}" == "W18" && "$(id -u)" == 0 ]]; then
    echo "NOT APPLICABLE: ${name} when running as root"
    continue
  fi
  if ! anchors_only && [[ "${expect}" == "W16d" && -z "${spelling_kept}" ]]; then
    echo "NOT APPLICABLE: ${name} where the disk is case-sensitive or its realpath gives each name as stored"
    continue
  fi
  if ! anchors_only && [[ "${expect}" == "W16c" && -z "${form_insensitive}" ]]; then
    echo "NOT APPLICABLE: ${name} on a filesystem that keeps Unicode forms apart"
    continue
  fi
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
    echo "SURVIVED: ${name} (failed on: $(grep -oE '^FAIL (W[0-9]+[bcd]?|P[0-9]+)' "${WORK}/smoke.log" | sort -u | tr '\n' ' '))"
  fi
done <"${WORK}/selected.jsonl"
if anchors_only; then anchors_finish agents-write-api "exactly once"; fi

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
