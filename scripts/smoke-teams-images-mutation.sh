#!/usr/bin/env bash
# Mutation check for images pasted into a Teams message (#785, slice b): each guard is turned off in a copy of the tree,
# the copy is built, and scripts/smoke-teams-images.sh must fail. A guard whose removal leaves the smoke green is
# reported and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check,
# never a kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's ports (base+168 and stub base+169), one mutant at a time. Takes a while.
# The shared download path (checkedDownload: https hops, the address check, redirects, the size cap) is mutated in
# smoke-teams-files-mutation.sh; the rows here that hold it for images are I7 and I8.
# Not mutants, on purpose:
# - fetchTeamsImage's `if (!bearer)`: an empty token. "no token for images" makes every token empty, so that mutant
#   holds the check (I1).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-images-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams images mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-images.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams images smoke test passed$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
fetches any contentUrl (off the serviceUrl)|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (!teamsUnderServiceUrl(image.contentUrl, image.serviceUrl)) return unavailable("its address isn't under the activity's service URL");|  void teamsUnderServiceUrl;
another origin counts as the serviceUrl|packages/mindstone-gateway/src/connectors/teams-files.ts| {PIPE}{PIPE} target.origin !== base.origin) return false;|) return false;
the serviceUrl's path isn't checked|packages/mindstone-gateway/src/connectors/teams-files.ts|  return normalizeEscapes(target.pathname).startsWith(normalizeEscapes(basePath));|  return true;
the serviceUrl's path without its slash (/amer takes /americas)|packages/mindstone-gateway/src/connectors/teams-files.ts|  const basePath = `${base.pathname.replace(/\/+$/, "")}/`;|  const basePath = base.pathname.replace(/\/+$/, "");
an http serviceUrl is trusted|packages/mindstone-gateway/src/connectors/teams-files.ts|  if ((base.protocol !== "https:" && !stubFilesOrigins().has(base.origin)) {PIPE}{PIPE}|  if ((false) {PIPE}{PIPE}
sends the bot token to a download host|packages/mindstone-gateway/src/connectors/teams-files.ts|    if (bearer && url.host === start.host) headers.Authorization|    if (bearer) headers.Authorization
the token wait has no time limit|packages/mindstone-gateway/src/connectors/teams-files.ts|    bearer = await untilAborted(options.token(), AbortSignal.timeout(options.tokenTimeoutMs ?? TEAMS_FILE_TOKEN_TIMEOUT_MS));|    bearer = await options.token();
an image over 5 MiB is read|packages/mindstone-gateway/src/connectors/teams-files.ts|    maxBytes: TEAMS_IMAGE_MAX_BYTES,|    maxBytes: 64 * 1024 * 1024,
bytes that aren't an image are read|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (!mimeType) return { ok: false, reason: "unsupported", why: "not a PNG, JPEG, GIF or WebP image" };|  if (!mimeType) return { ok: true, mimeType: "image/png", data: read.body.toString("base64") };
any bytes are a PNG|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (startsWith([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return "image/png";|  if (bytes.length > 0) return "image/png";
WebP's second signature isn't checked|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (startsWith([0x52, 0x49, 0x46, 0x46]) && startsWith([0x57, 0x45, 0x42, 0x50], 8)) return "image/webp";|  if (startsWith([0x52, 0x49, 0x46, 0x46])) return "image/webp";
the inline path is matched on the whole URL|packages/mindstone-gateway/src/connectors/teams-files.ts|    return INLINE_IMAGE_PATH.test(new URL(contentUrl).pathname);|    return INLINE_IMAGE_PATH.test(new URL(contentUrl).href);
no token for images|packages/mindstone-gateway/src/connectors/teams.ts|    return botToken(ctx, teamsSettings(ctx));|    return "";
an attachment that isn't an image is taken|packages/mindstone-gateway/src/connectors/teams.ts|    if (typeof attachment?.contentType !== "string" {PIPE}{PIPE} !/^image\//i.test(attachment.contentType)) continue;|    void 0;
images are read only in 1:1 chats|packages/mindstone-gateway/src/connectors/teams.ts|  if (typeof activity.serviceUrl !== "string" {PIPE}{PIPE} !activity.serviceUrl) return [];|  if (typeof activity.serviceUrl !== "string" {PIPE}{PIPE} activity.conversation?.conversationType !== "personal") return [];
an image-only message is dropped|packages/mindstone-gateway/src/connectors/teams.ts|  if (!text && files.length === 0 && images.length === 0) return undefined;|  if (!text && files.length === 0) return undefined;
the fifth image is fetched|packages/mindstone-gateway/src/index.ts|    if (full) {\n      turnImages.push(countNote);|    if (false) {\n      turnImages.push(countNote);
the images aren't passed to the model|packages/mindstone-gateway/src/index.ts|read, described or noted per the model.\n      ...(turnImages.length > 0 ? turnImagesMetadata({ images: turnImages, visionModel: loadedConfig.config?.routing?.visionModel }) : {}),|read, described or noted per the model.\n      ...({}),
the vision model isn't passed|packages/mindstone-gateway/src/index.ts|read, described or noted per the model.\n      ...(turnImages.length > 0 ? turnImagesMetadata({ images: turnImages, visionModel: loadedConfig.config?.routing?.visionModel })|read, described or noted per the model.\n      ...(turnImages.length > 0 ? turnImagesMetadata({ images: turnImages, visionModel: undefined })
the image note isn't stored|packages/mindstone-gateway/src/index.ts|, ...files.images.map(() => IMAGE_ATTACHED_NOTE)]|]
an image-only message gets the attachment-only text|packages/mindstone-gateway/src/index.ts|    else if (!userText && files.images.length === 0) userText = TEAMS_ATTACHMENT_ONLY_TEXT;|    else if (!userText) userText = TEAMS_ATTACHMENT_ONLY_TEXT;
an image that isn't read is refused as unavailable|packages/mindstone-gateway/src/index.ts|        ? refuse(TEAMS_FILE_UNSUPPORTED_TEXT, "teams_file_unsupported", undefined, `an image: ${result.why}`)|        ? refuse(TEAMS_FILE_UNAVAILABLE_TEXT, "teams_file_unavailable", undefined, `an image: ${result.why}`)
the image's address in the log line|packages/mindstone-gateway/src/index.ts|        : refuse(TEAMS_FILE_UNAVAILABLE_TEXT, "teams_file_unavailable", undefined, `an image: ${result.why}`);|        : refuse(TEAMS_FILE_UNAVAILABLE_TEXT, "teams_file_unavailable", undefined, `an image: ${result.why} ${image.contentUrl}`);
the new wording isn't the constant|packages/mindstone-gateway/src/index.ts|and images (PNG, JPEG, GIF, WebP) up to 5 MB each.|and images up to 5 MB each.
data: images are dropped|packages/mindstone-gateway/src/connectors/teams.ts|    if (!teamsInlineImageUrl(attachment.contentUrl) && !TEAMS_DATA_IMAGE.test(attachment.contentUrl)) continue;|    if (!teamsInlineImageUrl(attachment.contentUrl)) continue;
data: images skip the shared count|packages/mindstone-gateway/src/index.ts|      turnImages.push(read && read.ok && full ? countNote : read ?? countNote);|      turnImages.push(read ?? countNote);
data: images are fetched as hosted ones|packages/mindstone-gateway/src/index.ts|    if (TEAMS_DATA_IMAGE.test(image.contentUrl)) {|    if (false) {
blank text isn't left out|packages/mindstone-gateway/src/index.ts|    if (files.images.length > 0) {\n      userText = [...(userText.trim() ? [userText] : []), ...files.images|    if (files.images.length > 0) {\n      userText = [userText, ...files.images
any attachment URL is an image's|packages/mindstone-gateway/src/connectors/teams.ts|    if (!teamsInlineImageUrl(attachment.contentUrl) && !TEAMS_DATA_IMAGE.test(attachment.contentUrl)) continue;|    void 0;
a user name in the contentUrl is under the serviceUrl|packages/mindstone-gateway/src/connectors/teams-files.ts|  if (target.username {PIPE}{PIPE} target.password) return false;|  void 0;
an unanswered message's images are fetched|packages/mindstone-gateway/src/index.ts|  if (!trigger.respond && connectorId === "teams" && message.images|  if (Number.isNaN(0) && connectorId === "teams" && message.images
past four, a data: image the reader can't use gets the count note|packages/mindstone-gateway/src/index.ts|      turnImages.push(read && read.ok && full ? countNote : read ?? countNote);|      turnImages.push(read && full ? countNote : read ?? countNote);
an unanswered message's image notes aren't stored|packages/mindstone-gateway/src/index.ts|    userText = [...(userText.trim() ? [userText] : []), ...message.images.map(() => IMAGE_ATTACHED_NOTE)]|    userText = [...(userText.trim() ? [userText] : [])]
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
    echo "killed: ${name} [$(grep -oE '^FAIL (I[0-9A-Za-z]+|IU|IA|FLi)' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-images "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Teams images mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Teams images mutation check passed: all ${killed} mutants killed."
