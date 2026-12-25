#!/usr/bin/env bash
# Mutation check for Teams set up through the admin API (#405 part 1): each guard is turned off in a copy of the tree, the copy
# is built, and scripts/smoke-teams-admin.sh or scripts/smoke-teams-secret-refs.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smokes' ports (base+96 and stub base+92; base+84 and listener base+83), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-admin-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams admin mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-admin.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams admin setup smoke test passed.$" "${WORK}/smoke.log" || return 1
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-secret-refs.sh >>"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Teams client secret references smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
PATCH check not run on channels.teams|packages/mindstone-gateway/src/index.ts|        const problems = teamsChannelConfigProblems(teamsSection);|        const problems = teamsChannelConfigProblems(undefined);
an invalid section is refused while off (no warnings path)|packages/mindstone-gateway/src/index.ts|        const teamsOn = teamsSectionOn(teamsSection);|        const teamsOn = true;
a section with no enabled key treated as off (#415 review)|packages/mindstone-gateway/src/connectors/teams.ts|  return enabled !== false;|  return enabled === true;
every stored problem refused, changed or not (#415 review)|packages/mindstone-gateway/src/index.ts|{PIPE}{PIPE} (teamsOn && (!wasOn {PIPE}{PIPE} fieldChanged(problem.field)))))|{PIPE}{PIPE} teamsOn))
a stored tokenUrl refused whether or not the save changes it (#415 delta review L2)|packages/mindstone-gateway/src/index.ts|((problem.field === "tokenUrl" && tokenUrlChanged) {PIPE}{PIPE}|((problem.field === "tokenUrl") {PIPE}{PIPE}
a tenant change doesn't count as a tokenUrl change (#415 review, round 3)|packages/mindstone-gateway/src/connectors/teams.ts|  tokenUrl: ["tokenUrl", "tenantId", "tenantIdEnv", "tenantIdFile"],|  tokenUrl: ["tokenUrl"],
the on-or-off tokenUrl rule widened to the tenant (#415 review, round 4)|packages/mindstone-gateway/src/index.ts|        const tokenUrlChanged = !was {PIPE}{PIPE} JSON.stringify(was.tokenUrl) !== JSON.stringify(now.tokenUrl);|        const tokenUrlChanged = fieldChanged("tokenUrl");
a field's other settings ignored when deciding what changed (#415 delta review L1)|packages/mindstone-gateway/src/index.ts|(Object.hasOwn(TEAMS_FIELD_GROUPS, field) ? TEAMS_FIELD_GROUPS[field]! : [field])|[field]
the id refs writable from the admin API (#415 delta review L3)|packages/mindstone-gateway/src/connectors/teams.ts|"openIdMetadataUrl", "appIdEnv", "appIdFile", "tenantIdEnv", "tenantIdFile", "certificateFile"|"openIdMetadataUrl", "certificateFile"
Test keeps its token for the connector (#415 delta review L4)|packages/mindstone-gateway/src/connectors/teams.ts|      await requestBotToken(ctx, settings, undefined);|      await requestBotToken(ctx, settings, botTokenKey(settings));
host-only fields written from the admin API (#415 review)|packages/mindstone-gateway/src/index.ts|        if (hostOnly.length > 0) {|        if (hostOnly.length > 99) {
any tokenUrl accepted (#415 review)|packages/mindstone-gateway/src/connectors/teams.ts|  return ok ? undefined : "tokenUrl must be|  return ok {PIPE}{PIPE} true ? undefined : "tokenUrl must be
a loopback stand-in without the stub flag (#415 review)|packages/mindstone-gateway/src/connectors/teams.ts|  return process.env[TEAMS_STUB_ENV] === "1";|  return true;
Test reads a gateway credential or another connector's token (#415 review)|packages/mindstone-gateway/src/index.ts|    if (credentialProblem) {|    if (credentialProblem && false) {
the connector starts on a gateway credential (#415 review)|packages/mindstone-gateway/src/index.ts|    if (problem) throw new ConnectorConfigError(`credential refused|    if (problem && false) throw new ConnectorConfigError(`credential refused
an app id from a ref not checked as a GUID (#415 review)|packages/mindstone-gateway/src/connectors/teams.ts|  if (!GUID.test(appId)) throw new ConnectorConfigError("Teams app id must|  if (false) throw new ConnectorConfigError("Teams app id must
an app id from a file ref not checked as a GUID (#620 review)|packages/mindstone-gateway/src/connectors/teams.ts|  if (!GUID.test(appId)) throw new ConnectorConfigError("Teams app id must|  if (!GUID.test(appId) && !ctx.channelConfig.appIdFile) throw new ConnectorConfigError("Teams app id must
a GUID with text after it accepted (#620 review)|packages/mindstone-gateway/src/connectors/teams.ts|const GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;|const GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i;
tenantIdFile not host-only from the admin API (#620 review)|packages/mindstone-gateway/src/connectors/teams.ts|"appIdFile", "tenantIdEnv", "tenantIdFile", "certificateFile"|"appIdFile", "tenantIdEnv", "certificateFile"
the app id used as saved, not in lower case (#415 review)|packages/mindstone-gateway/src/connectors/teams.ts|"appIdFile", "app id").toLowerCase();|"appIdFile", "app id");
Test answers from the cached token (#415 review)|packages/mindstone-gateway/src/connectors/teams.ts|      botTokens.delete(botTokenKey(settings));\n      await requestBotToken(ctx, settings, undefined);|      await botToken(ctx, settings);
Test not rate-limited (#415 review)|packages/mindstone-gateway/src/index.ts|    if (teamsTestTimes.length >= TEAMS_TEST_LIMIT) {|    if (teamsTestTimes.length >= 9999) {
the Test route's redaction removed (#415 review)|packages/mindstone-gateway/src/index.ts|    for (const secret of [...secrets].flatMap(credentialForms).sort((a, b) => b.length - a.length)) detail = detail.split(secret).join("***");|    void secrets;
upper-case object ids accepted|packages/mindstone-gateway/src/connectors/teams.ts|const LOWER_GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;|const LOWER_GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
any string accepted as an object id|packages/mindstone-gateway/src/connectors/teams.ts|(entry) => typeof entry !== "string" {PIPE}{PIPE} !LOWER_GUID.test(entry)|(entry) => typeof entry !== "string"
a non-GUID app or tenant id accepted|packages/mindstone-gateway/src/connectors/teams.ts|    if (typeof value !== "string" {PIPE}{PIPE} !GUID.test(value.trim())) problems.push|    if (typeof value !== "string") problems.push
plain value and ref both accepted on write|packages/mindstone-gateway/src/connectors/teams.ts|    if (teams[env] !== undefined {PIPE}{PIPE} teams[file] !== undefined) problems.push|    if (false) problems.push
any https host accepted as a service URL|packages/mindstone-gateway/src/connectors/teams.ts|url.port === "" && (TEAMS_SERVICE_URL_HOSTS as readonly string[]).includes(url.hostname);|url.port === "";
any port accepted on a Microsoft host|packages/mindstone-gateway/src/connectors/teams.ts|return url.protocol === "https:" && url.port === "" && |return url.protocol === "https:" && 
a query accepted on a service URL|packages/mindstone-gateway/src/connectors/teams.ts|  if (!url {PIPE}{PIPE} url.search {PIPE}{PIPE} url.hash) return false;\n  if (isLoopbackHost(url)) return stubAllowed();\n  return url.protocol|  if (!url) return false;\n  if (isLoopbackHost(url)) return stubAllowed();\n  return url.protocol
plain id ignored at startup (refs only)|packages/mindstone-gateway/src/connectors/teams.ts|  if (plain !== undefined) {|  if (plain !== undefined && !plainKey) {
plain id and ref both accepted at startup|packages/mindstone-gateway/src/connectors/teams.ts|    if (hasRef) throw new ConnectorConfigError|    if (hasRef && false) throw new ConnectorConfigError
test route without the advanced-settings permission|packages/mindstone-gateway/src/index.ts|      refuse(403, { error: "testing the Teams settings needs the advanced-settings permission", code: "advanced" }, { reason: "advanced", target: "teams_test" });\n      return;|      void 0;
test route takes a body|packages/mindstone-gateway/src/index.ts|    if (Object.keys(body).length > 0) {\n      refuse(400, { error: "the body must be empty ({})" }|    if (Object.keys(body).length > 99) {\n      refuse(400, { error: "the body must be empty ({})" }
test route not audited|packages/mindstone-gateway/src/index.ts|    appendAdminAudit(paths.dataDir, { userId, action: "connector_tested", connector: "teams", ok: result.ok === true, tokenHost: teamsTokenHost(teamsConfig) });|    void 0;
test route reports ok whatever the probe said|packages/mindstone-gateway/src/index.ts|    sendJson(res, 200, { ok: true, test: { ok: result.ok === true, detail } });|    sendJson(res, 200, { ok: true, test: { ok: true, detail } });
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
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, gateway G*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [UGR][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-admin "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Teams admin mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Teams admin mutation check passed: all ${killed} mutants killed."
