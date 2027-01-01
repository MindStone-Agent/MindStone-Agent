#!/usr/bin/env bash
# Mutation check for the agent defaults (#902): the build lines a Console turn is told (and no other surface is), and
# the .html download. Each rule
# is broken in a copy of the tree, the copy is built, and the smoke named for that mutant must fail on the check named
# for it (its text in the smoke's output; a failure on some other check is not a kill):
#   - tools-statement: scripts/smoke-tools-statement.sh (binds base+49 and base+50)
#   - files: scripts/smoke-files.sh (binds base+56 and base+57)
# Every mutant must build (a mutant that doesn't compile is a failure of this check, never a kill). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. One mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-defaults-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Agent defaults mutation check =="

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
# run_smoke SMOKE: 0 when it passes, by its own last line as well as its exit code.
run_smoke() {
  local script pass
  case "$1" in
    tools-statement) script=smoke-tools-statement.sh; pass="PASS: every Console turn is told to build the working thing" ;;
    files) script=smoke-files.sh; pass="Files out smoke test passed." ;;
    *) echo "unknown smoke $1" >&2; return 2 ;;
  esac
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 "./scripts/${script}" </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -qF "${pass}" "${WORK}/smoke.log"
}

if ! anchors_only; then
  build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
  for smoke in tools-statement files; do
    run_smoke "${smoke}" || { echo "the unmutated copy fails ${smoke}:"; tail -30 "${WORK}/smoke.log"; exit 1; }
  done
  echo "unmutated copy: both smokes pass"
fi

# name | smoke | the check that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line
# break and {PIPE} is a "|", in both the text and its replacement; {AND} separates several edits of the file, each found
# exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a turn with tools gets no build lines|tools-statement|B1 every turn is told to build the working thing, once: the sandbox's tools|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|    // #902: with file tools the agent still answered with a text table; a Console turn with tools gets the build lines.\n    ...(options.build === true ? buildLines(names, options.owner !== false) : []),\n|
a turn with no tools gets no build lines|tools-statement|B1 every turn is told to build the working thing, once: an owner with no tools|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|      // #902: without tools the agent answered a request for something to use with a text table. Console turns only.\n      ...(options.build === true ? buildLines(names, options.owner !== false) : []),\n|
the build branches are swapped|tools-statement|B2 a turn with write builds one self-contained file|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  const made = fileTools ?|  const made = !fileTools ?
a turn without write is told to write a file|tools-statement|B4 a turn without write gives one self-contained page in the reply|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  const made = fileTools ?|  const made = true ?
the owner clause is dropped (write alone on the owner's turn gets the page)|tools-statement|B3 the owner with write alone gets the file and its path|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  const fileTools = names.includes("write") && (share {PIPE}{PIPE} owner);|  const fileTools = names.includes("write") && share;
the share_file clause is dropped (write alone on anyone's turn gets the file)|tools-statement|B3b write without share_file on a turn that isn't the owner's gives the page in the reply|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  const fileTools = names.includes("write") && (share {PIPE}{PIPE} owner);|  const fileTools = names.includes("write");
the path line is given with share_file|tools-statement|B2 with share_file, the file is shared with it|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|share ? BUILD_SHARE_LINE : BUILD_PATH_LINE|BUILD_PATH_LINE
the share line is given without share_file|tools-statement|B3 the owner with write alone gets the file and its path|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|share ? BUILD_SHARE_LINE : BUILD_PATH_LINE|BUILD_SHARE_LINE
the statement doesn't pass whose turn it is|tools-statement|B3b write without share_file on a turn that isn't the owner's gives the page in the reply|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|    // #902: with file tools the agent still answered with a text table; a Console turn with tools gets the build lines.\n    ...(options.build === true ? buildLines(names, options.owner !== false) : []),|    // #902: with file tools the agent still answered with a text table; a Console turn with tools gets the build lines.\n    ...(options.build === true ? buildLines(names) : []),
share_file alone gets the file variant|tools-statement|B4 a turn without write gives one self-contained page in the reply: a turn with share_file but no write|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  const fileTools = names.includes("write") && (share {PIPE}{PIPE} owner);|  const fileTools = share;
share_file is never named|tools-statement|B2 with share_file, the file is shared with it|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  const made = fileTools ? [BUILD_FILE_LINE, share ? BUILD_SHARE_LINE : BUILD_PATH_LINE] :|  const made = fileTools ? [BUILD_FILE_LINE] :
the check-counts sentence is dropped|tools-statement|B7 every turn checks counts and rules before stating them|packages/mindstone-gateway/src/pi-tools-statement-extension.ts| Check counts, arithmetic and rules before you state them.";|";
the ask-first line is dropped|tools-statement|B1 every turn fills gaps instead of asking|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  return [[BUILD_TRIGGER, ...made].join(" "), [BUILD_ASK_LINE, BUILD_REPLY_LINE].join(" ")];|  return [[BUILD_TRIGGER, ...made].join(" "), BUILD_REPLY_LINE];
the page in the reply may load from outside|tools-statement|B4 a turn without write gives one self-contained page in the reply|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|in a single ```html block in your reply (its CSS and script inside it, nothing loaded from outside), then|in a single ```html block in your reply (its CSS and script inside it), then
the file may load from outside|tools-statement|B2 a turn with write builds one self-contained file|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|with its CSS and script inside it and nothing loaded from outside. Run what you can|with its CSS and script inside it. Run what you can
the wording names the test case|tools-statement|B5 the build lines name no test case|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|(a tracker, calculator, form, game, planner)|(a bracket, tracker, calculator, form, game, planner)
the examples bring back a checklist|tools-statement|B5 the build lines' examples include a schedule or a checklist|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|(a tracker, calculator, form, game, planner)|(a tracker, checklist, calculator, form, game, planner)
a channel turn with tools gets the build lines|tools-statement|B9 a turn that isn't the Console's gets no build lines|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|a Console turn with tools gets the build lines.\n    ...(options.build === true ? buildLines(names, options.owner !== false) : []),|a Console turn with tools gets the build lines.\n    ...buildLines(names, options.owner !== false),
a channel turn with no tools gets the build lines|tools-statement|B9 a turn that isn't the Console's gets no build lines|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|Console turns only.\n      ...(options.build === true ? buildLines(names, options.owner !== false) : []),|Console turns only.\n      ...buildLines(names, options.owner !== false),
a Console turn loses them (the route drops the mark)|tools-statement|B4 live: a regular user turn is not told to give one page in the reply|packages/mindstone-gateway/src/index.ts|paths: agentPaths, consoleTurn: isConsoleTurn(input.metadata) });|paths: agentPaths, consoleTurn: false });
a Console turn loses them (the runner options drop it)|tools-statement|B10 a Console turn's runner isn't told it is one|packages/mindstone-gateway/src/index.ts|  if (turn?.consoleTurn === true) options.consoleTurn = true;\n|
a Console turn loses them (the extension isn't told)|tools-statement|B4 live: a regular user turn is not told to give one page in the reply|packages/mindstone-gateway/src/pi-session-executor.ts|, ...(options.consoleTurn === true ? { build: true } : {}) })|, ...({}) })
the Console mark is set in another entry point|tools-statement|B11 the Console turn mark is set somewhere other than the Console entry point|packages/mindstone-gateway/src/index.ts|    ...(forwarded.userId && roleHeaderSent ? { [CONSOLE_TURN_METADATA_KEY]: CONSOLE_TURN_TOKEN } : {}),\n{AND}      metadata: { source: "gateway-rpc", method: "chat.send", threadId: stringParam(params.threadId) },|{AND}      metadata: { source: "gateway-rpc", method: "chat.send", threadId: stringParam(params.threadId), [CONSOLE_TURN_METADATA_KEY]: CONSOLE_TURN_TOKEN },
every request is marked as the Console's|tools-statement|B12 live: a turn that is not the Console gets the build lines|packages/mindstone-gateway/src/index.ts|    ...(forwarded.userId && roleHeaderSent ? { [CONSOLE_TURN_METADATA_KEY]: CONSOLE_TURN_TOKEN } : {}),|    ...({ [CONSOLE_TURN_METADATA_KEY]: CONSOLE_TURN_TOKEN }),
the build lines come before the when-to-use lines|tools-statement|B1 the build lines come after the when-to-use lines|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|    ...whenToUse(names),\n    // #902: with file tools|    ...buildLines(names),\n    ...whenToUse(names),\n    // #902: with file tools
the build lines grow without a cap|tools-statement|B6 the build lines are two lines of at most 720 characters|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|export const BUILD_SHARE_LINE = "Then give it to the user with share_file.";|export const BUILD_SHARE_LINE = "Then give it to the user with share_file, say what it is, how big it is, what it holds, how to open it, how to move it to another folder, how to share it with someone else, and what to do when it will not open in the browser they use.";
write isn't told it serves a thing built for the user|tools-statement|B8 write and share_file are told they serve a thing built for the user|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|, the work needs it, or they ask you to create something they'll use.",| or the work needs it.",
an outside server's html is served as html|files|an MCP server's .html still gets .bin (#902)|packages/mindstone-gateway/src/file-store.ts|sanitizeFileName(input.name, { allowHtml: input.source.kind === "sandbox" })|sanitizeFileName(input.name, { allowHtml: true })
html is kept without allowHtml|files|without allowHtml a .html name gets .bin (#902)|packages/mindstone-gateway/src/file-store.ts| {PIPE}{PIPE} (ext === "html" && options.allowHtml !== true)) {|) {
share_file isn't told it serves a thing built for the user|tools-statement|B8 write and share_file are told they serve a thing built for the user|packages/mindstone-gateway/src/pi-tools-statement-extension.ts| (a report, a deck, an archive), or when you built something for them.",| (a report, a deck, an archive).",
an html page isn't served|files|a .html name is kept (#902)|packages/mindstone-gateway/src/file-store.ts|  html: "text/html",\n|
another page type is served as html|files|another page type still gets .bin (#902): a.htm|packages/mindstone-gateway/src/file-store.ts|  html: "text/html",\n|  html: "text/html",\n  htm: "text/html",\n
an html page is shown inline|files|a .html file's content-disposition (#902)|packages/mindstone-gateway/src/index.ts|      "content-disposition": contentDisposition(stored.meta.name),|      "content-disposition": stored.meta.type === "text/html" ? "inline" : contentDisposition(stored.meta.name),
an html page is sniffable|files|a .html file: nosniff (#902)|packages/mindstone-gateway/src/index.ts|      "x-content-type-options": "nosniff",\n      "content-security-policy": "sandbox; default-src 'none'",\n      "cache-control": "no-store",\n      "x-mindstone-file-sha256"|      ...(stored.meta.type === "text/html" ? {} : { "x-content-type-options": "nosniff" }),\n      "content-security-policy": "sandbox; default-src 'none'",\n      "cache-control": "no-store",\n      "x-mindstone-file-sha256"
an html page's scripts may run|files|a .html file's csp (#902)|packages/mindstone-gateway/src/index.ts|      "content-security-policy": "sandbox; default-src 'none'",\n      "cache-control": "no-store",\n      "x-mindstone-file-sha256"|      ...(stored.meta.type === "text/html" ? {} : { "content-security-policy": "sandbox; default-src 'none'" }),\n      "cache-control": "no-store",\n      "x-mindstone-file-sha256"
an html page is cached|files|a .html file: cache-control (#902)|packages/mindstone-gateway/src/index.ts|      "cache-control": "no-store",\n      "x-mindstone-file-sha256"|      "cache-control": stored.meta.type === "text/html" ? "max-age=3600" : "no-store",\n      "x-mindstone-file-sha256"
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name smoke expect file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
# {AND} separates several edits of the same file, each found exactly once.
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then
    if anchors_only; then anchors_stale "${name}" "text not found once"; continue; fi
    broken+=("${name} (text not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  if run_smoke "${smoke}"; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF "${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [${smoke}: ${expect}]"
  else
    survived+=("${name} (${smoke} failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E 'FAIL|^B[0-9]' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish agent-defaults "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Agent defaults mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Agent defaults mutation check passed: all ${killed} mutants killed by name."
