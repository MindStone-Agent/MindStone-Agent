#!/usr/bin/env bash
# Mutation check for the Teams certificate credential (#480): each guard is turned off in a copy of the tree, the copy
# is built, and scripts/smoke-teams-certificate.sh must fail. The first mutant is the ticket's own: a gateway that
# sends no client assertion. A guard whose removal leaves the smoke green is reported and fails this check. Every
# mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is never
# changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's ports (base+152
# and stub base+153), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cert-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams certificate mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-certificate.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams certificate credential smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the token request carries no client assertion (#480: the ticket's own check)|packages/mindstone-gateway/src/connectors/teams.ts|  return { client_assertion_type: CLIENT_ASSERTION_TYPE, client_assertion: assertion };|  return {};
the assertion says RS256|packages/mindstone-gateway/src/connectors/teams.ts|  const header = encode({ alg: "PS256", typ: "JWT",|  const header = encode({ alg: "RS256", typ: "JWT",
the assertion signed with PKCS#1 v1.5 padding, not PSS|packages/mindstone-gateway/src/connectors/teams.ts|    padding: cryptoConstants.RSA_PKCS1_PSS_PADDING,|    padding: cryptoConstants.RSA_PKCS1_PADDING,
the thumbprint is SHA-1|packages/mindstone-core/src/channels/client-certificate.ts|      thumbprintS256: createHash("sha256").update(certificate.raw).digest("base64url"),|      thumbprintS256: createHash("sha1").update(certificate.raw).digest("base64url"),
aud is the app id, not the token endpoint|packages/mindstone-gateway/src/connectors/teams.ts|aud: new URL(tokenUrl).href, iss: appId,|aud: appId, iss: appId,
an hour-long assertion|packages/mindstone-gateway/src/connectors/teams.ts|export const TEAMS_ASSERTION_LIFETIME_SECONDS = 300;|export const TEAMS_ASSERTION_LIFETIME_SECONDS = 3600;
one jti for every assertion|packages/mindstone-gateway/src/connectors/teams.ts|iss: appId, sub: appId, jti: randomUUID(),|iss: appId, sub: appId, jti: appId,
a secret and a certificate together start the connector|packages/mindstone-gateway/src/connectors/teams.ts|    if (hasSecretRef) throw new ConnectorConfigError("Teams: set the client secret|    if (false) throw new ConnectorConfigError("Teams: set the client secret
the admin write check takes a secret and a certificate together|packages/mindstone-gateway/src/connectors/teams.ts|  if (hasSecret && hasCertificate) problems.push(|  if (false) problems.push(
the admin write check still asks for a secret beside a certificate|packages/mindstone-gateway/src/connectors/teams.ts|  if (!hasSecret && !hasCertificate) problems.push(|  if (!hasSecret) problems.push(
half a certificate passes the admin write check|packages/mindstone-gateway/src/connectors/teams.ts|      if (typeof value !== "string" {PIPE}{PIPE} !value.trim()) problems.push({ field: "certificateFile"|      if (false) problems.push({ field: "certificateFile"
the certificate settings writable from the admin API|packages/mindstone-gateway/src/connectors/teams.ts|"tenantIdFile", "certificateFile", "certificateKeyFile"]|"tenantIdFile"]
a key that isn't the certificate's accepted|packages/mindstone-core/src/channels/client-certificate.ts|    .filter((candidate) => candidate.checkPrivateKey(privateKey))|    .filter((candidate) => Boolean(candidate))
a 1024-bit key accepted|packages/mindstone-core/src/channels/client-certificate.ts|const MIN_RSA_BITS = 2048;|const MIN_RSA_BITS = 1024;
an encrypted key not named as such|packages/mindstone-core/src/channels/client-certificate.ts|  if (keyMatch[1] === "ENCRYPTED PRIVATE KEY" {PIPE}{PIPE} /Proc-Type:\s*4,ENCRYPTED/.test(keyMatch[0])) {|  if (keyMatch.index < 0) {
an EC key not named as such|packages/mindstone-core/src/channels/client-certificate.ts|  if (keyMatch[1] === "EC PRIVATE KEY") return|  if (false) return
an expired certificate accepted|packages/mindstone-core/src/channels/client-certificate.ts|  if (now > notAfter) return|  if (false) return
a certificate not valid yet accepted|packages/mindstone-core/src/channels/client-certificate.ts|  if (now < notBefore) return|  if (false) return
no warning before the certificate expires|packages/mindstone-core/src/channels/client-certificate.ts|  if (daysLeft < CERTIFICATE_EXPIRY_WARNING_DAYS) warnings.push|  if (false) warnings.push
no warning for a key file others can read|packages/mindstone-core/src/channels/client-certificate.ts|    if (fileSetting === "certificateKeyFile" && resolved.warning) warnings.push|    if (fileSetting === "never" && resolved.warning) warnings.push
the doctor doesn't check the key file's owner|packages/mindstone-core/src/doctor/doctor.ts|      if (ownerProblem) problems.push(ownerProblem);|      void ownerProblem;
the doctor passes a certificate that can't be used|packages/mindstone-core/src/doctor/doctor.ts|    } else if (!loaded.ok) {\n      check(checks, "fail",|    } else if (!loaded.ok) {\n      check(checks, "pass",
the doctor doesn't name the thumbprint|packages/mindstone-core/src/doctor/doctor.ts|SHA-256 thumbprint (x5t#S256) ${certificate.thumbprintS256}`,|SHA-256 thumbprint (x5t#S256) set`,
the assertion signed with the maximum PSS salt (#480 review)|packages/mindstone-gateway/src/connectors/teams.ts|    saltLength: cryptoConstants.RSA_PSS_SALTLEN_DIGEST,|    saltLength: cryptoConstants.RSA_PSS_SALTLEN_MAX_SIGN,
aud as tokenUrl is spelled, not as the URL parser writes it (#480 review)|packages/mindstone-gateway/src/connectors/teams.ts|  const payload = encode({ aud: new URL(tokenUrl).href,|  const payload = encode({ aud: tokenUrl,
the doctor passes a certificate beside a client secret (#480 review)|packages/mindstone-core/src/doctor/doctor.ts|    if (section.tokenEnv !== undefined {PIPE}{PIPE} section.tokenFile !== undefined) {|    if (false) {
the admin PATCH doesn't count the certificate as the secret's field (#480 review)|packages/mindstone-gateway/src/connectors/teams.ts|  tokenFile: ["tokenFile", "tokenEnv", "certificateFile", "certificateKeyFile"],|  tokenFile: ["tokenFile", "tokenEnv"],
the admin PATCH doesn't count a secret as the certificate's field (#480 review)|packages/mindstone-gateway/src/connectors/teams.ts|  certificateFile: ["certificateFile", "certificateKeyFile", "tokenFile", "tokenEnv"],|  certificateFile: ["certificateFile"],
the doctor's owner rule passes any owner (#480 review)|packages/mindstone-core/src/channels/client-certificate.ts|  if (keyUid === dataUid) return undefined;|  if (keyUid >= 0) return undefined;
a chain file read for its first certificate only (#480 review)|packages/mindstone-core/src/channels/client-certificate.ts|    .filter((candidate) => candidate.checkPrivateKey(privateKey))|    .filter((candidate, index) => index === 0 && candidate.checkPrivateKey(privateKey))
the key not registered for redaction (#480 review)|packages/mindstone-gateway/src/connectors/teams.ts|    ctx.registerSecret?.(loaded.certificate.keyPem);|    void loaded.certificate.keyPem;
the assertion not registered for redaction (#480 review)|packages/mindstone-gateway/src/connectors/teams.ts|  ctx.registerSecret?.(assertion);|  void assertion;
a key file this user can't open throws instead of being refused (#480 review 2)|packages/mindstone-core/src/channels/client-certificate.ts|    } catch (error) {\n      // A file this user can't open|    } catch (error) {\n      if (error) throw error;\n      // A file this user can't open
of two certificates for the key, the first is used (#480 review 2)|packages/mindstone-core/src/channels/client-certificate.ts|    .sort((a, b) => Date.parse(b.validTo) - Date.parse(a.validTo))[0];|    [0];
the doctor compares the key's owner with the runtime folder's (#480 review 2)|packages/mindstone-core/src/doctor/doctor.ts|clientKeyOwnerProblem(certificate.keyPath, paths.dataDir, options.fileOwner)|clientKeyOwnerProblem(certificate.keyPath, paths.runtimeDir, options.fileOwner)
the doctor's not-both rule reads tokenFile only (#480 review 2)|packages/mindstone-core/src/doctor/doctor.ts|    if (section.tokenEnv !== undefined {PIPE}{PIPE} section.tokenFile !== undefined) {|    if (section.tokenFile !== undefined) {
the admin write check's not-both rule reads tokenFile only (#480 review 2)|packages/mindstone-gateway/src/connectors/teams.ts|  const hasSecret = teams.tokenEnv !== undefined {PIPE}{PIPE} teams.tokenFile !== undefined;|  const hasSecret = teams.tokenFile !== undefined;
of two certificates for the key, the last in the file is used (#480 closing pass)|packages/mindstone-core/src/channels/client-certificate.ts|    .sort((a, b) => Date.parse(b.validTo) - Date.parse(a.validTo))[0];|    .reverse()[0];
the doctor's not-both rule ignores an empty tokenFile (#480 closing pass)|packages/mindstone-core/src/doctor/doctor.ts|    if (section.tokenEnv !== undefined {PIPE}{PIPE} section.tokenFile !== undefined) {|    if (section.tokenEnv {PIPE}{PIPE} section.tokenFile) {
the admin write check's not-both rule ignores an empty tokenFile (#480 closing pass)|packages/mindstone-gateway/src/connectors/teams.ts|  const hasSecret = teams.tokenEnv !== undefined {PIPE}{PIPE} teams.tokenFile !== undefined;|  const hasSecret = Boolean(teams.tokenEnv {PIPE}{PIPE} teams.tokenFile);
the connector starts with an empty tokenFile beside a certificate (#480 final pass)|packages/mindstone-gateway/src/connectors/teams.ts|  const hasSecretRef = ctx.channelConfig.tokenEnv !== undefined {PIPE}{PIPE} ctx.channelConfig.tokenFile !== undefined;|  const hasSecretRef = Boolean(ctx.channelConfig.tokenEnv {PIPE}{PIPE} ctx.channelConfig.tokenFile);
the unreadable-file refusal drops its advice for a doctor run as another user (#480 final pass)|packages/mindstone-core/src/channels/client-certificate.ts|; if this check runs as another user than the gateway's, run it as the gateway's user` };|` };
the bot token sent as the file token (#837)|packages/mindstone-gateway/src/connectors/teams.ts|    return teamsFileToken(ctx, scope, tenantId);|    void scope; void tenantId; return botToken(ctx, teamsSettings(ctx));
the file token asked for the Bot Framework scope (#837)|packages/mindstone-gateway/src/connectors/teams.ts|        scope,\n      }).toString(),\n    },\n    "file token"|        scope: scope && BOT_FRAMEWORK_SCOPE,\n      }).toString(),\n    },\n    "file token"
the bot's tenant used for another tenant's file (#837)|packages/mindstone-gateway/src/connectors/teams.ts|  if (tenant === settings.tenantId.toLowerCase()) return settings.tokenUrl;|  if (tenant) return settings.tokenUrl;
another tenant's file token asked with an assertion for the bot's endpoint (#837)|packages/mindstone-gateway/src/connectors/teams.ts|        ...teamsCredentialForm(ctx, settings, tokenUrl),|        ...teamsCredentialForm(ctx, settings),
the file token sent across a redirect to another host (#837)|packages/mindstone-gateway/src/connectors/teams-files.ts|    if (bearer && url.host === start.host) headers.Authorization|    if (bearer) headers.Authorization
a file token's tenant needn't be a GUID (#837 review)|packages/mindstone-gateway/src/connectors/teams.ts|  if (!GUID.test(tenant)) return undefined;|  void GUID;
a file token asked for any scope (#837 review)|packages/mindstone-gateway/src/connectors/teams.ts|  if (!teamsFileTokenScopeOk(scope)) return undefined;|  void teamsFileTokenScopeOk;
the file token not registered for redaction (#837 review)|packages/mindstone-gateway/src/connectors/teams.ts|  ctx.registerSecret?.(token);\n  fileTokens.set(|  fileTokens.set(
a pre-authorized file whose host refuses the token isn't fetched again (#837 review)|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (!read.ok && bearer && preAuthorized(start) && read.startHostRefused) {|  if (false) {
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
    # The first check that failed (C1 to C9, CF0 to CF5), from the smoke's own FAIL line or the unit's assertion message.
    echo "killed: ${name} ($(grep -m1 -E '^FAIL \(C[0-9A-Z]+\)|AssertionError' "${WORK}/smoke.log" | cut -c1-150))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-certificate "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Teams certificate mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Teams certificate mutation check passed: all ${killed} mutants killed."
