#!/usr/bin/env bash
# Mutation check for the connectors' service URLs and credential settings, the secret names and the host-only file
# settings (GHSA-95v5-rhf2-g45c): each guard is turned off in a copy of the tree, the copy is built, and
# scripts/smoke-connector-endpoints.sh or scripts/smoke-agent-dir.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's ports (base+90, listener base+85), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-connector-endpoints-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Connector endpoints mutation check =="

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
  # Each smoke in turn, the next only when the one before passes; a pass is each smoke's own last line, not only its exit code.
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-connector-endpoints.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Connector endpoints smoke test passed.$" "${WORK}/smoke.log" || return 1
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-agent-dir.sh >>"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Agent directory and secret names smoke test passed.$" "${WORK}/smoke.log" || return 1
  # Setup on the host keeps an id already in the config out of its own check (#467 review, closing check).
  (cd "${WORK}/tree" && ./scripts/smoke-onboard.sh >>"${WORK}/smoke.log" 2>&1) || { echo "FAIL O1: smoke-onboard" >>"${WORK}/smoke.log"; return 1; }
  grep -q "^onboard smoke passed: " "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
# #623: the startup check refuses a gateway credential carried in a longer value (Bearer <token>, or glued to other
# text with no whitespace) or base64-encoded, not only the value itself. The E4 wrapped and glued cases pin the check
# for a credential contained anywhere in the value and the base64 forms. The word split isn't pinned on its own: every
# credential in the smoke has 16 or more characters, so the contained check refuses Bearer <token> as well.
IFS= read -r -d '' MUTANTS <<'EOT' || true
any endpoint URL accepted|packages/mindstone-gateway/src/connectors/endpoints.ts|  return `channels.${connectorId}.${field} may only be ${want}`;|  return undefined;
a loopback stand-in without the stub flag|packages/mindstone-gateway/src/connectors/endpoints.ts|  return process.env[CONNECTOR_STUB_ENV] === "1";|  return true;
Telegram's API base not pinned at startup|packages/mindstone-gateway/src/connectors/telegram.ts|  const configured = connectorEndpoint("telegram", "apiBaseUrl", ctx.channelConfig.apiBaseUrl, "Telegram");|  const configured = typeof ctx.channelConfig.apiBaseUrl === "string" ? ctx.channelConfig.apiBaseUrl : "https://api.telegram.org";
email's token URL not pinned at startup|packages/mindstone-gateway/src/connectors/email.ts|  const tokenUrl = connectorEndpoint("email", "tokenUrl", ctx.channelConfig.tokenUrl, "email");|  const tokenUrl = typeof ctx.channelConfig.tokenUrl === "string" ? ctx.channelConfig.tokenUrl : "https://oauth2.googleapis.com/token";
calendar's API base not pinned at startup|packages/mindstone-gateway/src/connectors/calendar.ts|  const apiBaseUrl = connectorEndpoint("calendar", "apiBaseUrl", ctx.channelConfig.apiBaseUrl, "calendar").replace(|  const apiBaseUrl = String(ctx.channelConfig.apiBaseUrl ?? "https://www.googleapis.com").replace(
host-only settings writable from the admin API|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (hostOnlySetting(key) && consoleTokenFile(connectorId, key) !== value) {|    if (false) {
a setting named ...Env writable from the admin API|packages/mindstone-gateway/src/connectors/endpoints.ts|CONNECTOR_HOST_ONLY_KEYS.suffixes.some((suffix) => key.endsWith(suffix))|key.endsWith("File")
the Console's own token files refused|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (hostOnlySetting(key) && consoleTokenFile(connectorId, key) !== value) {|    if (hostOnlySetting(key)) {
the write check not applied|packages/mindstone-gateway/src/index.ts|        if (connectorProblems.length > 0) {|        if (connectorProblems.length > 999) {
an unchanged host-only value refused (a whole section sent back)|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (value === undefined {PIPE}{PIPE} value === null {PIPE}{PIPE} JSON.stringify(value) === JSON.stringify(was[key])) continue;|    if (value === undefined {PIPE}{PIPE} value === null) continue;
the agent directory writable from the admin API|packages/mindstone-gateway/src/index.ts|^routing\.pi\.(agentDir{PIPE}additionalExtensionPaths|^routing\.pi\.(agentDirX{PIPE}additionalExtensionPaths
the additional extension paths writable from the admin API|packages/mindstone-gateway/src/index.ts|(agentDir{PIPE}additionalExtensionPaths{PIPE}additionalSkillPaths|(agentDir{PIPE}additionalExtensionPathsX{PIPE}additionalSkillPaths
the additional skill paths writable from the admin API|packages/mindstone-gateway/src/index.ts|additionalSkillPaths{PIPE}additionalPromptTemplatePaths{PIPE}additionalThemePaths)(|additionalSkillPathsX{PIPE}additionalPromptTemplatePaths{PIPE}additionalThemePaths)(
the additional prompt-template paths writable from the admin API|packages/mindstone-gateway/src/index.ts|{PIPE}additionalPromptTemplatePaths{PIPE}additionalThemePaths)(|{PIPE}additionalPromptTemplatePathsX{PIPE}additionalThemePaths)(
the additional theme paths writable from the admin API|packages/mindstone-gateway/src/index.ts|{PIPE}additionalThemePaths)(\.{PIPE}$)/,|{PIPE}additionalThemePathsX)(\.{PIPE}$)/,
the working directory writable from the admin API|packages/mindstone-gateway/src/index.ts|/^workspace\.root(\.{PIPE}$)/,|/^workspace\.rootX(\.{PIPE}$)/,
an agent's identity file writable from the admin API|packages/mindstone-gateway/src/index.ts|\.(identityPath{PIPE}userPath)(|\.(identityPathX{PIPE}userPath)(
an agent's user file writable from the admin API|packages/mindstone-gateway/src/index.ts|\.(identityPath{PIPE}userPath)(|\.(identityPath{PIPE}userPathX)(
the memory folder writable from the admin API|packages/mindstone-gateway/src/index.ts|(memoryDir{PIPE}journalsDir{PIPE}logPath{PIPE}indexPath)(|(memoryDirX{PIPE}journalsDir{PIPE}logPath{PIPE}indexPath)(
the memory index file writable from the admin API|packages/mindstone-gateway/src/index.ts|(memoryDir{PIPE}journalsDir{PIPE}logPath{PIPE}indexPath)(|(memoryDir{PIPE}journalsDir{PIPE}logPath{PIPE}indexPathX)(
the personas folder writable from the admin API|packages/mindstone-gateway/src/index.ts|/^(personas{PIPE}workflows{PIPE}skills{PIPE}knowledgebases{PIPE}packs)\.dir(|/^(personasX{PIPE}workflows{PIPE}skills{PIPE}knowledgebases{PIPE}packs)\.dir(
the packs folder writable from the admin API|packages/mindstone-gateway/src/index.ts|/^(personas{PIPE}workflows{PIPE}skills{PIPE}knowledgebases{PIPE}packs)\.dir(|/^(personas{PIPE}workflows{PIPE}skills{PIPE}knowledgebases{PIPE}packsX)\.dir(
the mock provider's capture file writable from the admin API|packages/mindstone-gateway/src/index.ts|/^routing\.mock\.captureFile(|/^routing\.mock\.captureFileX(
a setting named as a file or folder writable unless listed|packages/mindstone-gateway/src/index.ts|  if (!isSetting(leaf) {PIPE}{PIPE} !PATH_SETTING_NAME.test(segments[leaf]!)) return false;|  if (true) return false;
a switch named like a file setting refused|packages/mindstone-gateway/src/index.ts|  return location(configValueAt(current, path)) {PIPE}{PIPE} location(configValueAt(next, path));|  return true;
a location written as an object under a setting named as a file or folder accepted (#467 r3)|packages/mindstone-gateway/src/index.ts|  for (let index = 1; index < segments.length - 1; index += 1) {|  for (let index = 1; index < 1; index += 1) {
memory.files refused as if it were a location (#467 r3)|packages/mindstone-gateway/src/index.ts|&& !SETTING_GROUPS_NAMED_LIKE_PATHS.has(|&& !new Set().has(
an agent's id read as a setting name (#467 r3)|packages/mindstone-gateway/src/index.ts|index > 0 && !(named && index === 1);|index > 0;
deleting a whole agent refused for its host-set files (#467 r3)|packages/mindstone-gateway/src/index.ts|    if (configValueAt(current, entry) !== undefined && configValueAt(next, entry) === undefined) return false;|    if (false) return false;
ids: not checked when the config is validated (#467 r3)|packages/mindstone-core/src/wizard/config.ts|  issues.push(...configIdIssues(config, options.before));|  void configIdIssues;
ids: the default agent id not checked (#467 r3)|packages/mindstone-core/src/security/config-ids.ts|  one("routing.defaultAgentId", c.routing?.defaultAgentId, (value) => value === b.routing?.defaultAgentId);|  void one;
ids: the active workflow not checked (#467 r3)|packages/mindstone-core/src/security/config-ids.ts|  one("workflows.active", c.workflows?.active, (value) => value === b.workflows?.active);|  void 0;
ids: the active persona not checked (#467 r3)|packages/mindstone-core/src/security/config-ids.ts|  one("personas.active", c.personas?.active, (value) => value === b.personas?.active);|  void 0;
ids: route rules not checked (#467 r3)|packages/mindstone-core/src/security/config-ids.ts|    if (!Array.isArray(routes)) continue;|    if (!Array.isArray(routes) {PIPE}{PIPE} routes.length >= 0) continue;
ids: agent keys not checked (#467 r3)|packages/mindstone-core/src/security/config-ids.ts|if (!isConfigId(key) && (checkAll {PIPE}{PIPE} !Object.hasOwn(had, key))) issues.push(|if (false) issues.push(
setup's scaffold written through a link out of the agents folder (#467 r3)|packages/mindstone-core/src/wizard/config.ts|    if (!isConfigId(agentId) {PIPE}{PIPE} !isInsideFolder(agentsRoot, path)) throw|    if (!isConfigId(agentId)) throw
the folder check judged by name only (#467 r3)|packages/mindstone-core/src/security/config-ids.ts|  return real !== "" && !real.startsWith("..") && !isAbsolute(real);|  return true;
setup's scaffold built from any default agent id (#467 r3)|packages/mindstone-core/src/wizard/config.ts|    if (!isConfigId(agentId) {PIPE}{PIPE} !isInsideFolder(agentsRoot, path)) throw|    if (false) throw
the workflow loader takes any id (#467 r3)|packages/mindstone-core/src/workflow/load.ts|  if (!isConfigId(workflowId)) {|  if (false) {
ids: one already in the config blocks a save that doesn't set it (#467 r4)|packages/mindstone-core/src/security/config-ids.ts|(checkAll {PIPE}{PIPE} !kept(value))|true
ids: an agent key already in the config blocks a save (#467 r4)|packages/mindstone-core/src/security/config-ids.ts|(checkAll {PIPE}{PIPE} !Object.hasOwn(had, key))|true
ids: a section save checks every id in the config (#467 r4)|packages/mindstone-gateway/src/index.ts|        issues = validateMindStoneConfig(next, { before: current }); // an id already in the config never blocks an unrelated save|        issues = validateMindStoneConfig(next); // an id already in the config never blocks an unrelated save
ids: turning shell tools off checks every id in the config (#467 r4)|packages/mindstone-gateway/src/index.ts|      issues = validateMindStoneConfig(next, { before: current }); // an id already in the config never blocks turning tools off|      issues = validateMindStoneConfig(next); // an id already in the config never blocks turning tools off
ids: a save doesn't mention a bad id already in the config (#467 r4)|packages/mindstone-gateway/src/index.ts|configIdIssues(next).length > 0 ? [STORED_ID_NOTE] : []|configIdIssues(next).length > 999 ? [STORED_ID_NOTE] : []
setup's scaffold written through a link at the agent's file or its backup (#467 r4)|packages/mindstone-core/src/wizard/config.ts|      if (link) throw new Error("the default agent's files are links, which are never written through");|      void link;
setup's scaffold creating a missing file through a link (#467 r4)|packages/mindstone-core/src/wizard/config.ts|existsSync(path) ? { encoding: "utf-8" } : { encoding: "utf-8", flag: "wx" }|{ encoding: "utf-8" }
manual setup checks every id already in the config (#467 closing check)|packages/mindstone-core/src/wizard/config.ts|    const issues = validateMindStoneConfig(profiledConfig, { before: manualBefore });|    const issues = validateMindStoneConfig(profiledConfig);
doctor: id settings not checked (#467 r3)|packages/mindstone-core/src/doctor/doctor.ts|check(checks, idIssues.length ? "fail" : "pass", "config.ids"|check(checks, "pass", "config.ids"
the Brave key's allowance covers every tools setting|packages/mindstone-gateway/src/index.ts|/^tools\.web\.search\.tokenFile$/]|/^tools\./]
the connector token files' allowance covers every connector setting|packages/mindstone-gateway/src/index.ts|[/^channels\.[^.]+\.[A-Za-z]*File$/,|[/^channels\./,
the doctor names the gateway's own token file|packages/mindstone-core/src/doctor/doctor.ts|nonConformingSecretNames(`${paths.dataDir}/secrets`, gatewayCredentialFiles(loadedConfig.config, configPath))|nonConformingSecretNames(`${paths.dataDir}/secrets`)
extra endpoints: an entry naming more than a connector and a setting allowed|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (parts.length > 2) return problem(|    if (false) return problem(
secret names not checked|packages/mindstone-gateway/src/index.ts|        if (!secretNameAllowed(name)) {|        if (!secretNameAllowed(name) && false) {
any secret name ending in .key or .secret allowed, extensions included|packages/mindstone-core/src/security/secret-names.ts|  /^[a-z0-9][a-z0-9-]{0,63}\.secret$/,|  /\.(secret{PIPE}js{PIPE}json)$/,
the doctor silent about older secret names|packages/mindstone-core/src/doctor/doctor.ts|    if (odd.length > 0) check(|    if (odd.length > 99) check(
startup: another connector's token variable not compared (#467 review X5)|packages/mindstone-gateway/src/index.ts|    if (env && typeof other.tokenEnv === "string" && other.tokenEnv.trim() === env) return "another connector's token";|    void env;
startup: another connector's token file not compared (#467 review X6)|packages/mindstone-gateway/src/index.ts|    if (file && connectorTokenFiles({ channels: { [id]: other } } as MindStoneConfig, configPath, paths).all.some((held) => pointsAtSameFile(held, file))) return "another connector's token";|    void file;
startup: a gateway credential file's identity not compared (#467 review X8)|packages/mindstone-gateway/src/index.ts|      if (hostFiles.some((hostFile) => pointsAtSameFile(hostFile, file))) return "a gateway credential";|      void hostFiles;
startup: a gateway credential variable's name not compared (#467 review X9)|packages/mindstone-gateway/src/index.ts|      if (gatewayEnvs.includes(value)) return "a gateway credential";|      void gatewayEnvs;
write check: any Console token file accepted for any connector or key (#467 review X12)|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (hostOnlySetting(key) && consoleTokenFile(connectorId, key) !== value) {|    if (hostOnlySetting(key) && !Object.values(CONSOLE_TOKEN_FILES).some((files) => Object.values(files).includes(String(value)))) {
startup: Microsoft Teams skipped|packages/mindstone-gateway/src/index.ts|    // Every connector, Microsoft Teams included.\n    const paths = runtimePathsFromEnv();\n    const problem = connectorCredentialProblem(|    // Every connector, Microsoft Teams included.\n    const paths = runtimePathsFromEnv();\n    const problem = connectorId === "teams" ? undefined : connectorCredentialProblem(
write check: Microsoft Teams skipped|packages/mindstone-gateway/src/connectors/endpoints.ts|  for (const [key, value] of Object.entries(now)) {|  if (connectorId === "teams") return problems;\n  for (const [key, value] of Object.entries(now)) {
extra endpoints: a URL with credentials allowed|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (url.username {PIPE}{PIPE} url.password) return problem("its URL has credentials");|    void url.username;
extra endpoints: plain http to another machine allowed|packages/mindstone-gateway/src/connectors/endpoints.ts|    if (!(url.protocol === "https:" {PIPE}{PIPE} (url.protocol === "http:" && isLoopback(url)))) return problem(|    if (false) return problem(
extra endpoints: allowed for every connector|packages/mindstone-gateway/src/connectors/endpoints.ts|filter((entry) => entry.connectorId === connectorId && entry.field === field)|filter((entry) => entry.field === field)
connectors start on a gateway credential|packages/mindstone-gateway/src/index.ts|    if (problem) throw new ConnectorConfigError(`credential refused|    if (problem && false) throw new ConnectorConfigError(`credential refused
a credential file's contents not checked|packages/mindstone-gateway/src/index.ts|      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";\n    }\n  }|      void held;\n    }\n  }
an env var's value not checked|packages/mindstone-gateway/src/index.ts|      const held = process.env[value]?.trim();\n      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";|      const held = process.env[value]?.trim();\n      void held;
startup: an env var's value compared exactly, not for a gateway credential it carries (#623)|packages/mindstone-gateway/src/index.ts|      const held = process.env[value]?.trim();\n      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";|      const held = process.env[value]?.trim();\n      if (held && gatewayEnvs.some((envName) => held === (process.env[envName] ?? "").trim())) return "a gateway credential";
startup: a credential file's contents compared exactly, not for a gateway credential they carry (#623)|packages/mindstone-gateway/src/index.ts|      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";\n    }\n  }|      if (held && hostFiles.some((hostFile) => { try { return readFileSync(hostFile, "utf-8").trim() === held; } catch { return false; } })) return "a gateway credential";\n    }\n  }
startup: an env var's value or a credential file's contents containing whitespace skipped (#623)|packages/mindstone-gateway/src/index.ts|      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";\n    } else if (/File$/.test(key)) {\n      const file = resolveConnectorSecretPath(value, paths);\n      if (hostFiles.some((hostFile) => pointsAtSameFile(hostFile, file))) return "a gateway credential";\n      let held = "";\n      try {\n        if (lstatSync(file).isFile()) held = readFileSync(file, "utf-8").trim();\n      } catch {\n        // Missing: the connector reports it as unresolved.\n      }\n      if (held && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";|      if (held && !/\s/.test(held) && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";\n    } else if (/File$/.test(key)) {\n      const file = resolveConnectorSecretPath(value, paths);\n      if (hostFiles.some((hostFile) => pointsAtSameFile(hostFile, file))) return "a gateway credential";\n      let held = "";\n      try {\n        if (lstatSync(file).isFile()) held = readFileSync(file, "utf-8").trim();\n      } catch {\n        // Missing: the connector reports it as unresolved.\n      }\n      if (held && !/\s/.test(held) && carriesGatewayCredential(held, config, configPath)) return "a gateway credential";
startup: a credential contained anywhere in a value not looked for (#623)|packages/mindstone-gateway/src/gateway-credentials.ts|    .some((credential) => value.includes(credential) {PIPE}{PIPE} base64Forms(credential).some((form) => compact.includes(form)));|    .some((credential) => base64Forms(credential).some((form) => compact.includes(form)));
startup: a credential found only at the end of a value (#623)|packages/mindstone-gateway/src/gateway-credentials.ts|    .some((credential) => value.includes(credential) {PIPE}{PIPE} base64Forms|    .some((credential) => value.endsWith(credential) {PIPE}{PIPE} base64Forms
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
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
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
  elif ! grep -q '^FAIL ' "${WORK}/smoke.log"; then
    # A failure is a kill only when a named check failed, never a crash or a timeout with no FAIL line.
    broken+=("${name} (the smoke failed without a FAIL line: $(tail -1 "${WORK}/smoke.log" | cut -c1-100))")
  else
    killed=$((killed + 1))
    # Which checks failed (E*, A*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [EAO][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish connector-endpoints "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Connector endpoints mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Connector endpoints mutation check passed: all ${killed} mutants killed."
