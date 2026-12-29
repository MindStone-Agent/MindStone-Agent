#!/usr/bin/env bash
# Mutation check for files sent in a Teams 1:1 chat (#785, slice a): each guard is turned off in a copy of the tree, the
# copy is built, and scripts/smoke-teams-files.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor.
# Binds the smoke's ports (base+166 and stub base+167), one mutant at a time. Takes a while.
# Not mutants, on purpose:
# - the early refusal on Content-Length: the capped read refuses the same file, so turning the early check off changes
#   nothing a row can see ("the capped read takes any size" is the mutant for the size rule; F3 and F3b hold both).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-files-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams files mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-files.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams files smoke test passed$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a host not on SharePoint is taken|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (!host.endsWith(SHAREPOINT_SUFFIX) {PIPE}{PIPE} host.length === SHAREPOINT_SUFFIX.length) return "not a SharePoint host";|  void SHAREPOINT_SUFFIX;
the suffix without its dot (evilsharepoint.com)|packages/mindstone-gateway/src/connectors/teams-files.ts|const SHAREPOINT_SUFFIX = ".sharepoint.com";|const SHAREPOINT_SUFFIX = "sharepoint.com";
a user name or password is taken|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (url.username {PIPE}{PIPE} url.password) return "has a user name or password";|  void url.username;
a port is taken|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (url.port) return "names a port";|  void url.port;
a punycode label is taken|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (host.split(".").some((label) => label.startsWith("xn--"))) return "not a SharePoint host";|  void host;
an http downloadUrl is taken|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (url.protocol !== "https:") return "not https";|  void url.protocol;
the stub origin without the stub flag|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (process.env.MINDSTONE_TEAMS_ALLOW_STUB !== "1") return new Set();|  void 0;
a URL that isn't pre-authorized is fetched with no token|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (!bearer && !preAuthorized(start)) return unavailable(|  if (false && !preAuthorized(start)) return unavailable(
the token goes to another host|packages/mindstone-gateway/src/connectors/teams-files.ts|    if (bearer && url.host === start.host) headers.Authorization|    if (bearer) headers.Authorization
the conversation's tenant over the file's|packages/mindstone-gateway/src/connectors/teams-files.ts|    const tenantId = file.tenantId {PIPE}{PIPE} options.conversationTenantId;|    const tenantId = options.conversationTenantId {PIPE}{PIPE} file.tenantId;
a hop's address isn't checked|packages/mindstone-gateway/src/connectors/teams-files.ts| : await checkedAddresses(url.hostname, publicHostRefused, signal);| : await checkedAddresses(url.hostname, () => false, signal);
a redirect to http is followed|packages/mindstone-gateway/src/connectors/teams-files.ts|    if (!stubHop && url.protocol !== "https:") return unavailable("a redirect that isn't https");|    void stubHop;
redirects aren't capped|packages/mindstone-gateway/src/connectors/teams-files.ts|      if (hop >= TEAMS_FILE_MAX_REDIRECTS) return unavailable("too many redirects");|      void hop;
the capped read takes any size|packages/mindstone-gateway/src/connectors/teams-files.ts|      body = await readCappedBody(response, options.maxBytes);|      body = await readCappedBody(response, 64 * 1024 * 1024);
a type that isn't read is fetched|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (!responseTypes) return unsupported("a type that isn't read");|  if (!responseTypes) return fetchTeamsAttachment({ ...file, fileType: "txt" }, options);
the response type isn't checked|packages/mindstone-gateway/src/connectors/teams-files.ts|    acceptsType: (responseType: string) => NEUTRAL_RESPONSE_TYPES.has(responseType) {PIPE}{PIPE} responseTypes.includes(responseType),|    acceptsType: () => true,
bytes that aren't UTF-8 are read|packages/mindstone-gateway/src/connectors/teams-files.ts|    text = new TextDecoder("utf-8", { fatal: true }).decode(body);|    text = new TextDecoder("utf-8").decode(body);
an address in the log line|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (problem) return unavailable(`its address is ${problem}`);|  if (problem) return unavailable(`its address is ${problem} ${file.downloadUrl}`);
the names' markdown isn't removed|packages/mindstone-gateway/src/connectors/teams-files.ts|    .replace(/[[\]()*_`<>#{PIPE}\\~"]/g, "")|    .replace(/[*]/g, "")
a scheme in a name isn't broken|packages/mindstone-gateway/src/connectors/teams-files.ts|  cleaned = cleaned.replace(/:\/\//g, "\uFF1A//")|  cleaned = cleaned
a long name isn't cut|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (characters.length > 100) cleaned = |  if (characters.length > 999) cleaned = 
the block isn't the Console's|packages/mindstone-gateway/src/connectors/teams-files.ts|}# "${file.name}"|}# ${file.name}
more than 5 files are read|packages/mindstone-gateway/src/index.ts|  if (files.length > TEAMS_FILE_MAX_COUNT) return refuse(|  if (files.length > 99) return refuse(
a refused file still sends the message|packages/mindstone-gateway/src/index.ts|    return { ok: false };\n  };|    return JSON.parse('{"ok":true,"images":[]}');\n  };
the block and the message aren't joined the Console's way|packages/mindstone-gateway/src/index.ts|(files.block !== undefined) userText = `${files.block}|(files.block !== undefined) userText = `${files.block} 
the name goes out while replies are reviewed|packages/mindstone-gateway/src/index.ts|    const replyText = reviewed {PIPE}{PIPE} name === undefined ? constant :|    const replyText = name === undefined ? constant :
the refusal never names the file|packages/mindstone-gateway/src/index.ts|    const replyText = reviewed {PIPE}{PIPE} name === undefined ? constant : `${constant} ("${teamsQuotedFileName(name)}")`;|    const replyText = constant; void teamsQuotedFileName;
a refusal under approval isn't allowlisted|packages/mindstone-gateway/src/index.ts|  teams_file_unsupported: TEAMS_FILE_UNSUPPORTED_TEXT,\n|
a group chat's file is read|packages/mindstone-gateway/src/connectors/teams.ts|  if (activity.conversation?.conversationType !== "personal") return [];|  void activity;
a NUL byte is read as text|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (body.includes(0)) return unsupported("not text");|  void body;
an empty file goes in the block|packages/mindstone-gateway/src/connectors/teams-files.ts|    if (!file.text) continue;|    void file;
a message with only empty files gets no reply|packages/mindstone-gateway/src/index.ts|    else if (!userText && files.images.length === 0) userText = TEAMS_ATTACHMENT_ONLY_TEXT;|    else if (!userText && files.images.length === 0) return;
the token wait has no time limit|packages/mindstone-gateway/src/connectors/teams-files.ts|        bearer = await untilAborted(options.token(`${start.origin}/.default`, tenantId), AbortSignal.timeout(options.tokenTimeoutMs ?? TEAMS_FILE_TOKEN_TIMEOUT_MS));|        bearer = await options.token(`${start.origin}/.default`, tenantId);
a file-only message is dropped|packages/mindstone-gateway/src/connectors/teams.ts|  if (!text && files.length === 0 && images.length === 0) return undefined;|  if (!text && images.length === 0) return undefined;
a client-secret install asks for a file token (#837)|packages/mindstone-gateway/src/connectors/teams.ts|  if (settings.credential.kind !== "certificate") return undefined;\n|  void "no credential check";\n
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
    # Which rows failed, and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL (F[0-9A-Za-z]+|FU|FL|M|N|C)' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-files "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Teams files mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Teams files mutation check passed: all ${killed} mutants killed."
