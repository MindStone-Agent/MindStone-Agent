#!/usr/bin/env bash
# Mutation check for the long-conversation smoke (#509 and the window counting): each rule is undone in a copy of the
# tree, the copy is built, and scripts/smoke-long-conversation.sh must fail on the check named for that mutant. A mutant
# that leaves the smoke green, fails it only some other way, or doesn't build fails this check (a build failure is
# never a kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's gateway port (base+132), one mutant at a time. Takes a while (several long conversations each).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-long-conversation-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Long conversation mutation check (#509) =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-long-conversation.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Long conversation smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || CHECKS="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")"
anchors_only || echo "unmutated copy: smoke passes (${CHECKS} checks)"

# name | file | text to find (exactly once; \n is a line break) | replacement | a check that must fail (the start of its name)
# No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
Pi's threshold compaction isn't cancelled in sliding_window mode|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (compaction?.enabled !== false && resolveContextManagementPolicy(contextManagement).mode !== "sliding_window") return undefined;|  if (compaction?.enabled !== false) return undefined;|threshold: Pi's threshold comes before the window's and still doesn't summarize
the system prompt isn't counted|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|        systemTokens: Math.ceil(systemPrompt.length / 4),|        systemTokens: 0 * systemPrompt.length,|owner: the window counts the system prompt and the tool schemas it is sent
the tool schemas aren't counted|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|        toolTokens: toolSchemaTokens(api),|        toolTokens: 0 * toolSchemaTokens(api),|owner: the window counts the system prompt and the tool schemas it is sent
the reply's reservation isn't counted|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|        replyTokens: replyReservation(ctx.model?.maxTokens, contextWindow),|        replyTokens: 0 * replyReservation(ctx.model?.maxTokens, contextWindow),|owner: every request leaves the reply its full budget (16,384)
Pi's 4,096 isn't counted|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|counts.replyTokens + PI_CONTEXT_SAFETY_TOKENS;|counts.replyTokens + 0 * PI_CONTEXT_SAFETY_TOKENS;|band: every request leaves the reply its full budget
calibration can lower the count|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|const WINDOW_MARGIN_MIN = 1;|const WINDOW_MARGIN_MIN = 0.5;|sparse: calibration never lowers the count below characters / 4
the fixed margin is 1.0|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|export const WINDOW_FIXED_MARGIN = 1.1;|export const WINDOW_FIXED_MARGIN = 1.0;|after a model switch the margin is the fixed 1.10
the margin is kept across a model switch|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (last.modelKey !== modelKey) return { margin: WINDOW_FIXED_MARGIN, source: "fixed" };|  if (last.modelKey === "never") return { margin: WINDOW_FIXED_MARGIN, source: "fixed" };|after a model switch the margin is the fixed 1.10
the stale usage isn't replaced after a cut|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|      return { messages: withCurrentUsage(cut.messages, counts) };|      return { messages: cut.messages };|threshold: every request leaves the reply its full budget
the reply's reservation isn't capped|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  return Math.min(asked, Math.floor(contextWindowTokens * WINDOW_REPLY_SHARE_MAX));|  return asked + 0 * WINDOW_REPLY_SHARE_MAX;|wide: the window still keeps a sensible conversation
the window also loads in auto_compact mode|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    createMindStoneContextPruningExtension(options.contextManagement),|    createMindStoneContextPruningExtension(options.contextManagement ? { ...options.contextManagement, mode: "sliding_window" } : options.contextManagement),|auto_compact: the window writes nothing
the reply budget isn't the window's reservation|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  return reserved > 0 && reserved < asked ? { ...model, maxTokens: reserved } : model;|  return reserved < 0 ? { ...model, maxTokens: reserved } : model;|small: a reply that fills its budget stays in the conversation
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
if anchors_only; then anchors_finish long-conversation "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Long conversation mutation check passed (${total} mutants)."
