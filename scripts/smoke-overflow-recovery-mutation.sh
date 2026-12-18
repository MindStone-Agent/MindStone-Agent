#!/usr/bin/env bash
# Mutation check for the overflow recovery smoke (#642): each rule is undone in a copy of the tree, the affected
# package is built, and scripts/smoke-overflow-recovery.sh must fail on the check named for that mutant. A mutant that
# leaves the smoke green, fails it only some other way, or doesn't build fails this check (a build failure is never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and copies
# the Pi packages (keeping their own package links) so Pi source mutants rebuild in the copy. Binds the smoke's
# gateway port (base+145), one mutant at a time.
# MUTATION_ANCHORS_ONLY=1 copies, builds and runs nothing: it checks that each mutant's text is still in its file exactly
# once (scripts/lib/mutation-anchors.sh; npm run check:mutation-anchors runs it for every suite).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
WORK_PARENT="${TMPDIR:-/tmp}"
probe="$(mktemp -d "${WORK_PARENT}/mindstone-agent-overflow-recovery-probe.XXXXXX")"
printf '#!/bin/sh\nexit 0\n' > "${probe}/probe.sh"
chmod +x "${probe}/probe.sh"
if ! "${probe}/probe.sh" >/dev/null 2>&1; then
  rm -rf "${probe}"
  WORK_PARENT="$(dirname "${PROJECT_ROOT}")"
  probe="$(mktemp -d "${WORK_PARENT}/mindstone-agent-overflow-recovery-probe.XXXXXX")"
  printf '#!/bin/sh\nexit 0\n' > "${probe}/probe.sh"
  chmod +x "${probe}/probe.sh"
  "${probe}/probe.sh" || { echo "no executable temporary directory"; exit 1; }
fi
rm -rf "${probe}"
WORK="$(mktemp -d "${WORK_PARENT}/mindstone-agent-overflow-recovery-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Overflow recovery mutation check (#642) =="

if ! anchors_only; then

mkdir -p "${WORK}/tree"
tar -C "${PROJECT_ROOT}" --exclude=./node_modules --exclude=./vendor --exclude=./.git --exclude=./.runtime -cf - . | tar -C "${WORK}/tree" -xf -
mkdir -p "${WORK}/tree/vendor/pi"
tar -C "${PROJECT_ROOT}/vendor/pi" --exclude=./node_modules --exclude=node_modules -cf - . | tar -C "${WORK}/tree/vendor/pi" -xf -
mkdir -p "${WORK}/tree/vendor/pi/node_modules/@earendil-works"
for entry in "${PROJECT_ROOT}/vendor/pi/node_modules"/* "${PROJECT_ROOT}/vendor/pi/node_modules"/.bin "${PROJECT_ROOT}/vendor/pi/node_modules"/.package-lock.json; do
  [[ -e "${entry}" || -L "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@earendil-works" ]] && continue
  ln -s "${entry}" "${WORK}/tree/vendor/pi/node_modules/${name}"
done
for entry in "${PROJECT_ROOT}/vendor/pi/node_modules/@earendil-works"/*; do
  [[ -e "${entry}" || -L "${entry}" ]] || continue
  name="$(basename "${entry}")"
  if [[ -L "${entry}" ]]; then
    ln -s "$(readlink "${entry}")" "${WORK}/tree/vendor/pi/node_modules/@earendil-works/${name}"
  else
    ln -s "${entry}" "${WORK}/tree/vendor/pi/node_modules/@earendil-works/${name}"
  fi
done
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back keeps its old time, so an incremental build would keep the last mutant's output.
build_mindstone() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
build_pi_full() { (cd "${WORK}/tree" && npm run build:pi >"${WORK}/build.log" 2>&1); }
build_ai() { (cd "${WORK}/tree/vendor/pi" && npm --prefix packages/ai run build >"${WORK}/build.log" 2>&1); }
build_coding_agent() { (cd "${WORK}/tree/vendor/pi" && npm --prefix packages/coding-agent run build:unbundled >"${WORK}/build.log" 2>&1); }
build_for() {
  case "$1" in
    vendor/pi/packages/ai/*) build_ai ;;
    vendor/pi/packages/coding-agent/*) build_coding_agent ;;
    *) build_mindstone ;;
  esac
}
restore_tree() {
  # Restore the baseline source and build artifacts so a previous mutant's dist can never be reused.
  rm -rf "${WORK}/tree/packages" "${WORK}/tree/vendor/pi/packages"
  tar -C "${WORK}/built" -cf - packages vendor/pi/packages | tar -C "${WORK}/tree" -xf -
}
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-overflow-recovery.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Overflow recovery smoke test passed.$" "${WORK}/smoke.log"
}

# Build every Pi package from the copied source (a clean checkout has ignored dist absent), then MindStone.
find "${WORK}/tree/vendor/pi/packages" -type d -name dist -prune -exec rm -rf {} + 2>/dev/null || true
find "${WORK}/tree/vendor/pi/packages" -name '*.tsbuildinfo' -delete 2>/dev/null || true
find "${WORK}/tree/packages" -type d -name dist -prune -exec rm -rf {} + 2>/dev/null || true
find "${WORK}/tree/packages" -name '*.tsbuildinfo' -delete 2>/dev/null || true
build_pi_full || { echo "the unmutated copy's Pi does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
build_mindstone || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
CHECKS="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")"
mkdir -p "${WORK}/built"
tar -C "${WORK}/tree" --exclude='*/node_modules' --exclude='*/node_modules/*' -cf - packages vendor/pi/packages | tar -C "${WORK}/built" -xf -
echo "unmutated copy: smoke passes (${CHECKS} checks)"
fi

# name ~ file ~ text to find (exactly once) ~ replacement ~ a check that must fail (the start of its name)
# No field may hold a "~" (the separator).
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the near-zero length stop is back to zero output~vendor/pi/packages/ai/src/utils/overflow.ts~isNearZeroOutput(message.usage.output, maxOutputTokens)~message.usage.output === 0~a length stop with one output token at a full window counts as overflow
a reply that used its whole output limit counts as overflow~vendor/pi/packages/ai/src/utils/overflow.ts~return !(maxOutputTokens !== undefined && maxOutputTokens > 0 && output >= maxOutputTokens);~return true;~a length stop that used its whole output limit is not overflow
the no-model overflow fallback is removed~vendor/pi/packages/coding-agent/src/core/agent-session.ts~if (this._overflowFallbackAttempts >= MAX_OVERFLOW_FALLBACK_ATTEMPTS) return { applied: false, continue: false };~if (this._overflowFallbackAttempts >= 0) return { applied: false, continue: false };~recover: failed summary falls back without a model call, answers both turns under the window, and is logged by the gateway
the gateway does not log a failed recovery~packages/mindstone-gateway/src/pi-session-executor.ts~if (overflowLog) console.warn(overflowLog);~void overflowLog;~recover: failed summary falls back without a model call, answers both turns under the window, and is logged by the gateway
the fallback does not replace the current turn's oldest tool results~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (!isEditableFallbackEntry(entry) || entry.messages[0]?.role !== "toolResult") continue;~if (entry) continue;~current: with no earlier turn, the fallback replaces the current turn's oldest tool results and both turns answer under the window
the fallback ignores the provider's token ratio~vendor/pi/packages/coding-agent/src/core/agent-session.ts~providerScale: this._providerTokenScale(pathEntries, overheadTokens),~providerScale: 1,~scale: a failed-summary fallback sized by the provider count drops history and answers under the window
a retried overflow is not cut deeper~vendor/pi/packages/coding-agent/src/core/agent-session.ts~keepWindowShare: FALLBACK_KEEP_WINDOW_SHARE / 2 ** this._overflowFallbackAttempts,~keepWindowShare: FALLBACK_KEEP_WINDOW_SHARE,~refused: an overflow refused with no usage is cut deeper on each retry until the turn answers under the window
the fallback does not shorten oversized non-tool messages~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (!fits(keptTokens) && targetTokens !== undefined) {~if (targetTokens === -1) {~big: a 600,000-character user turn is shortened by the fallback and both turns answer under the window
the fallback keeps tool call arguments verbatim~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (name.length + json.length <= maxChars) return call;~if (name.length + json.length >= 0) return call;~the fallback shortens oversized tool call arguments to fit
large summary spans are not summarized in parts~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (promptBudget === undefined || conversationTokens + singleRequestTokens <= promptBudget) {~if (promptBudget !== 0) {~chunk: a large summary span is sent in parts and recovery uses the summary
summary parts are not sized by the provider's count~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~Math.floor((room * SUMMARY_PROMPT_WINDOW_SHARE) / providerScale)~Math.floor((room * SUMMARY_PROMPT_WINDOW_SHARE) / Math.min(1, providerScale))~summary requests are sized by the provider's count and leave room for the summary
an overflowing summary part is not split~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (overflowed && chunk.length >= 2 * MIN_SUMMARY_CHUNK_CHARS && splits < MAX_SUMMARY_CHUNK_SPLITS) {~if (overflowed && splits < 0) {~a summary part the provider reports as overflowing is split and sent again
the provider's own ratio is not a floor under the window count~packages/mindstone-gateway/src/pi-context-pruning-extension.ts~return Math.max(counts.margin, counts.providerRatio ?? 0);~return counts.margin;~loop: the window cuts a growing tool loop before the provider ceiling and the next turn stays under the window
the retry cap is raised from three fallbacks to twelve~vendor/pi/packages/coding-agent/src/core/agent-session.ts~const MAX_OVERFLOW_FALLBACK_ATTEMPTS = 3;~const MAX_OVERFLOW_FALLBACK_ATTEMPTS = 12;~capped: a provider that refuses every retry gets three fallbacks, each at half the share, then recovery stops and says so
the third fallback is not cut deeper than the second~vendor/pi/packages/coding-agent/src/core/agent-session.ts~keepWindowShare: FALLBACK_KEEP_WINDOW_SHARE / 2 ** this._overflowFallbackAttempts,~keepWindowShare: FALLBACK_KEEP_WINDOW_SHARE / 2 ** Math.min(1, this._overflowFallbackAttempts),~capped: a provider that refuses every retry gets three fallbacks, each at half the share, then recovery stops and says so
the scale pairs each reply with the whole stored conversation~vendor/pi/packages/coding-agent/src/core/agent-session.ts~return normalizeProviderScale(Math.max(branchScale, reportedScale));~return normalizeProviderScale(Math.max(branchScale, 0 * reportedScale));~pruned-scale: after the window has pruned every request, the fallback is sized by the provider's ratio for what was sent and the first retry fits
the window does not report its provider ratio to Pi~packages/mindstone-gateway/src/pi-context-pruning-extension.ts~      requestProviderRatio = providerRatio;~      requestProviderRatio = undefined;~window: the provider's own ratio is a floor under the window count, and a reply kept across a compaction and a retry does not inflate it
fallback step 4 is removed~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (laterCuts.length > 0) {~if (laterCuts.length < 0) {~current-turn-cut: a turn of small tool rounds is cut at a reply, leaving out its oldest rounds with no orphaned tool result
step 4 cuts to the newest round~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~const nextCut = laterCuts.find((index) => fits(suffixTokens(index))) ?? laterCuts[laterCuts.length - 1]!;~const nextCut = laterCuts[laterCuts.length - 1]!;~current-turn-cut: a turn of small tool rounds is cut at a reply, leaving out its oldest rounds with no orphaned tool result
the step-4 cut can land on a tool result~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~if (entry.sourceEntry.type !== "compaction" && entry.messages.some(isCutPointMessage)) laterCuts.push(i);~if (entry.sourceEntry.type !== "compaction") laterCuts.push(i);~current-turn-cut: a turn of small tool rounds is cut at a reply, leaving out its oldest rounds with no orphaned tool result
the fallback leaves out the system prompt and tools~vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts~Math.floor(targetProviderTokens / scale) - overheadTokens)~Math.floor(targetProviderTokens / scale) - 0 * overheadTokens)~the fallback shortens oversized tool call arguments to fit
a model switch keeps the provider ratio~packages/mindstone-gateway/src/pi-context-pruning-extension.ts~  if (last.modelKey !== modelKey) return { margin: WINDOW_FIXED_MARGIN, source: "fixed" };~  if (last.modelKey === "never") return { margin: WINDOW_FIXED_MARGIN, source: "fixed" };~window: the provider's own ratio is a floor under the window count, and a reply kept across a compaction and a retry does not inflate it
the reported scale is reused for another model~vendor/pi/packages/coding-agent/src/core/extensions/runner.ts~return reported && reported.modelKey === `${model.provider}/${model.id}` ? reported.scale : undefined;~return reported ? reported.scale : undefined;~model-switch: a provider scale learned on one model sizes neither a summary nor a fallback for another
the branch scale reads another model's replies~vendor/pi/packages/coding-agent/src/core/agent-session.ts~if (assistant.provider !== model.provider || assistant.model !== model.id) continue;~if (assistant.provider === "never") continue;~model-switch: a provider scale learned on one model sizes neither a summary nor a fallback for another
a reply kept across a compaction and a retry calibrates the next request~packages/mindstone-gateway/src/pi-context-pruning-extension.ts~const answered = Boolean(reply) && newestReplyTime(messages) > last.seenReply;~const answered = Boolean(reply);~window: the provider's own ratio is a floor under the window count, and a reply kept across a compaction and a retry does not inflate it
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  IFS='~' read -r name file find replace expected <<<"${line}"
  # MUTANT_ONLY=<text>[;<text>...]: run only the mutants whose name contains one of them.
  if ! anchors_only && [[ -n "${MUTANT_ONLY:-}" ]]; then
    wanted=0
    IFS=';' read -r -a parts <<<"${MUTANT_ONLY}"
    for part in "${parts[@]}"; do [[ "${name}" == *"${part}"* ]] && wanted=1; done
    if [[ "${wanted}" -eq 0 ]]; then total=$((total - 1)); continue; fi
  fi
  if anchors_only; then
    # The same \n and \t escapes the real edit below turns into a newline and a tab.
    find="${find//\\n/$'\n'}"; find="${find//\\t/$'\t'}"
    replace="${replace//\\n/$'\n'}"; replace="${replace//\\t/$'\t'}"
    anchors_edit "${file}" "${find}" "${replace}"; anchors_mutant "${name}"; continue
  fi
  restore_tree
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${WORK}/tree/${file}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n").replace(/\\t/g, "\t"), replace = process.env.REPLACE.replace(/\\n/g, "\n").replace(/\\t/g, "\t");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
    echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if ! build_for "${file}"; then echo "DOES NOT BUILD: ${name}"; tail -8 "${WORK}/build.log"; survivors+=("${name} (does not build)"); continue; fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif [[ "$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")" != "${CHECKS}" ]]; then
    echo "STOPPED EARLY: ${name} ($(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log") of ${CHECKS} checks reported)"; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (the smoke stopped early)")
  elif grep -qF "FAIL ${expected}" "${WORK}/smoke.log"; then
    echo "killed: ${name} (FAIL ${expected}; ok $(grep -c "^ok " "${WORK}/smoke.log") of ${CHECKS})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"

if anchors_only; then anchors_finish overflow-recovery "exactly once"; fi
if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Overflow recovery mutation check passed (${total} mutants)."
