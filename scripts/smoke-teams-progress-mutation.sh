#!/usr/bin/env bash
# Mutation check for Teams progress on long replies (#784): each guard is turned off in a copy of the tree, the copy is
# built, and scripts/smoke-teams-progress.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor.
# Binds the smoke's ports (base+164 and stub base+165), one mutant at a time. Takes a while.
# One finally stops progress for every ending of the run; besides "progress never stops", one mutant per ending skips
# the stop for that ending only: answered (P0, P1), failed (P2), held for approval (P5).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-progress-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams progress mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-progress.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams progress smoke test passed$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
no typing indicator|packages/mindstone-gateway/src/index.ts|  if (message.chatType !== "channel") {\n    const first = setTimeout(() => {|  if (message.chatType !== "channel" && Date.now() < 0) {\n    const first = setTimeout(() => {
typing isn't sent again|packages/mindstone-gateway/src/index.ts|      const every = setInterval(typeOnce, TEAMS_TYPING_EVERY_MS);|      const every = setTimeout(() => undefined, TEAMS_TYPING_EVERY_MS);
the first typing doesn't wait|packages/mindstone-gateway/src/index.ts|    }, TEAMS_TYPING_FIRST_MS);|    }, 0);
progress never stops|packages/mindstone-gateway/src/index.ts|    stopped = true;\n    for (const timer of timers) clearTimeout(timer);|    void timers;
a failed typing send is retried|packages/mindstone-gateway/src/index.ts|    track(connector.sendTyping(ctx, { chatId }).catch(failed("a typing indicator")));|    track(connector.sendTyping(ctx, { chatId }).catch(() => connector?.sendTyping?.(ctx, { chatId })).catch(failed("a typing indicator")));
typing in a channel|packages/mindstone-gateway/src/index.ts|  if (message.chatType !== "channel") {\n    const first = setTimeout(() => {|  if (message.chatType !== "channel" {PIPE}{PIPE} true) {\n    const first = setTimeout(() => {
the line comes back every threshold|packages/mindstone-gateway/src/index.ts|  const stillWorking = setTimeout(() => {|  const stillWorking = setInterval(() => {
the configured threshold is ignored|packages/mindstone-gateway/src/index.ts|  }, teamsStillWorkingAfterMs(channelConfig));|  }, 30_000);
the threshold has no lower bound|packages/mindstone-gateway/src/connectors/teams.ts|value >= TEAMS_STILL_WORKING_MIN_SECONDS &&|value >= 0 &&
the threshold has no upper bound|packages/mindstone-gateway/src/connectors/teams.ts|&& value <= TEAMS_STILL_WORKING_MAX_SECONDS;|&& value > 0;
the threshold takes a fraction|packages/mindstone-gateway/src/connectors/teams.ts|return typeof value === "number" && Number.isInteger(value) && value >=|return typeof value === "number" && value >=
the line waits for approval|packages/mindstone-gateway/src/index.ts|  teams_still_working: TEAMS_STILL_WORKING_TEXT,\n|
no "still working" line|packages/mindstone-gateway/src/index.ts|    track(sendConnectorOutbound(connectorId, connector, ctx, line).catch(failed('the "still working" line')));|    void line;
the line is sent twice|packages/mindstone-gateway/src/index.ts|    track(sendConnectorOutbound(connectorId, connector, ctx, line).catch(failed('the "still working" line')));|    track(sendConnectorOutbound(connectorId, connector, ctx, line).catch(failed('the "still working" line')));\n    track(sendConnectorOutbound(connectorId, connector, ctx, line).catch(failed('the "still working" line')));
the line rides the retrying queue|packages/mindstone-gateway/src/index.ts|    track(sendConnectorOutbound(connectorId, connector, ctx, line).catch(failed('the "still working" line')));|    void sendConnectorNotice({ ...params, replyText: TEAMS_STILL_WORKING_TEXT, unreviewed: "teams_still_working" }).catch(() => undefined);
the end of a turn doesn't wait for sends on their way|packages/mindstone-gateway/src/index.ts|    if (inFlight.size > 0) {|    if (inFlight.size > 99) {
the line under approval isn't audited|packages/mindstone-gateway/src/index.ts|      if (!auditUnreviewedNotice(connectorId, "teams_still_working", chatId)) return;|      void auditUnreviewedNotice;
the line goes out without its audit line|packages/mindstone-gateway/src/index.ts|      if (!auditUnreviewedNotice(connectorId, "teams_still_working", chatId)) return;|      auditUnreviewedNotice(connectorId, "teams_still_working", chatId);
typing skips the reply's conversation checks|packages/mindstone-gateway/src/connectors/teams.ts|    const reference = replyReference(target.chatId, settings);\n    const token = await botToken(ctx, settings);\n    const url = `${reference.serviceUrl.replace(/\/+$/, "")}/v3/conversations/${encodeURIComponent(target.chatId)}/activities`;|    const reference = readConversationCache().conversations[target.chatId] ?? replyReference(target.chatId, settings);\n    const token = await botToken(ctx, settings);\n    const url = `${reference.serviceUrl.replace(/\/+$/, "")}/v3/conversations/${encodeURIComponent(target.chatId)}/activities`;
group chats get no typing|packages/mindstone-gateway/src/index.ts|  if (message.chatType !== "channel") {\n    const first = setTimeout(() => {|  if (message.chatType === "direct") {\n    const first = setTimeout(() => {
the stop is skipped when replies are held|packages/mindstone-gateway/src/index.ts|    await stopProgress?.();|    if (connectorSendPolicy(connectorId, channelConfig) !== "approval_required") await stopProgress?.();
the stop is skipped when the turn fails|packages/mindstone-gateway/src/index.ts|    await stopProgress?.();|    if (await route.then((ended) => ended.kind === "routed" && ended.routed.status === 200)) await stopProgress?.();
the stop is skipped when the turn is answered|packages/mindstone-gateway/src/index.ts|    await stopProgress?.();|    if (await route.then((ended) => ended.kind !== "routed" {PIPE}{PIPE} ended.routed.status !== 200)) await stopProgress?.();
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
    echo "killed: ${name} [$(grep -oE '^FAIL P[0-9A-Za-z]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-progress "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Teams progress mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Teams progress mutation check passed: all ${killed} mutants killed."
