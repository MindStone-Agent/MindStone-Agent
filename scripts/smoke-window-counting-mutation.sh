#!/usr/bin/env bash
# Mutation check for the window's counting rules (#519 review): each rule is undone in a copy of the tree, the copy is
# built, and scripts/smoke-window-counting.sh must fail on the check named for that mutant. A mutant
# that leaves the smoke green, fails it only some other way, or doesn't build fails this check (a build failure is
# never a kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's gateway port (none: no gateway, no port).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-window-counting-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Window counting mutation check (#519) =="

rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime ./ "${WORK}/tree/"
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-window-counting.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Window counting smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || CHECKS="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")"
anchors_only || echo "unmutated copy: smoke passes (${CHECKS} checks)"

# name | file | text to find (exactly once; \n is a line break) | replacement | a check that must fail (the start of its name)
# No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the margin's upper bound is 10|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|const WINDOW_MARGIN_MAX = 1.5;|const WINDOW_MARGIN_MAX = 10;|the margin is held at 1.50 against a provider counting 2.0 times
an image counts nothing|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|const IMAGE_CHARS = 4_800;|const IMAGE_CHARS = 0;|an image counts 4,800 characters
thinking counts nothing|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    else if (typeof record.thinking === "string") chars += record.thinking.length;|    else if (typeof record.thinking === "string") chars += 0;|thinking counts its characters
a tool call counts nothing|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    else if (record.type === "toolCall") chars += String(record.name ?? "").length + JSON.stringify(record.arguments ?? {}).length;|    else if (record.type === "toolCall") chars += 0;|a tool call counts its name and arguments
the usage rewrite also applies to uncut requests|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|      if (!cut) return undefined;|      if (!cut) return { messages: withCurrentUsage(sent, counts) };|a request the window doesn't cut comes back untouched (no usage rewrite)
a summary counts nothing|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (typeof message.summary === "string") chars += message.summary.length;|  if (typeof message.summary === "string") chars += 0;|a compaction summary counts its text
a shell run counts nothing|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (message.role === "bashExecution") chars += String(message.command ?? "").length + String(message.output ?? "").length;|  if (message.role === "bashExecution") chars += 0;|a shell run counts its command and output
a retry calibrates from a stale reply|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const answered = Boolean(reply) && newestReplyTime(messages) > last.seenReply;|  const answered = Boolean(reply) && last.seenReply >= 0;|a retry keeps the margin (no new reply since the last request)
the session's reply budget isn't the reservation|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  return reserved > 0 && reserved < asked ? { ...model, maxTokens: reserved } : model;|  return reserved < 0 ? { ...model, maxTokens: reserved } : model;|sliding_window on a 32,768 window: the reply budget is the window's reservation (8,192)
the model info reports the catalog's maxTokens|packages/mindstone-gateway/src/pi-session-executor.ts|    maxOutputTokens: effective.maxTokens,|    maxOutputTokens: model.maxTokens,|model info, sliding_window: a model whose maxTokens is above a quarter of its window reports the capped value
listModels ignores the configured mode|packages/mindstone-gateway/src/pi-session-executor.ts|    return registry.getAll().map((model) => toModelInfo(model, this.#contextManagement));|    return registry.getAll().map((model) => toModelInfo(model, { mode: "sliding_window" }));|listModels, auto_compact: the catalog value
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  IFS='|' read -r name file find replace expected <<<"${line}"
  # MUTANT_ONLY=<text>[;<text>...]: run only the mutants whose name contains one of them (a full run takes over an hour).
  if ! anchors_only && [[ -n "${MUTANT_ONLY:-}" ]]; then
    wanted=0
    IFS=';' read -r -a parts <<<"${MUTANT_ONLY}"
    for part in "${parts[@]}"; do [[ "${name}" == *"${part}"* ]] && wanted=1; done
    if [[ "${wanted}" -eq 0 ]]; then total=$((total - 1)); continue; fi
  fi
  rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/"
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${WORK}/tree/${file}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then echo "DOES NOT BUILD: ${name}"; tail -5 "${WORK}/build.log"; survivors+=("${name} (does not build)"); continue; fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif [[ "$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")" != "${CHECKS}" ]]; then
    # A kill needs the whole smoke to have run: a crash or a hang that stops it early fails checks for the wrong reason.
    echo "STOPPED EARLY: ${name} ($(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log") of ${CHECKS} checks reported)"; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (the smoke stopped early)")
  elif grep -qF "FAIL ${expected}" "${WORK}/smoke.log"; then
    echo "killed: ${name} (FAIL ${expected}; ok $(grep -c "^ok " "${WORK}/smoke.log") of ${CHECKS})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish window-counting "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Window counting mutation check passed (${total} mutants)."
