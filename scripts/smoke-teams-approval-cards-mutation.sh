#!/usr/bin/env bash
# Mutation check for approval cards in Teams (#786): each guard is turned off in a copy of the tree, the copy is built,
# and scripts/smoke-teams-approval-cards.sh must fail. A guard whose removal leaves the smoke green is reported and
# fails this check. Every mutant must build and be in what was built (a mutant that doesn't compile, or that tsc
# strips, is a failure of this check, never a kill). The working tree is never changed: mutants are built in a
# temporary copy of the whole tree. The copy is made with rsync -a, node_modules and vendor included, so npm's own
# relative workspace links (node_modules/@mindstone-agent/* -> ../../packages/*) resolve inside the copy; this suite
# makes no link of its own, and nothing in the copy points back at this tree. Binds the smoke's ports (base+172 and
# stub base+173), one mutant at a time. Takes a while (each mutant is a full build and up to a full smoke).
# Not mutants, on purpose:
# - "a chat signature is taken" on POST /admin/teams/admins (the route's `identity.scope !== "request"`): the gateway's
#   signature layer takes a chat signature only on the chat routes (identity-signature.ts routeScopes) and answers 403
#   identity_signature_scope before the route runs, so no request can reach the route's own check with one. L8 holds
#   that answer; the route's check is a second guard behind it. (refreshTeamsLinkRoleFromRequest's scope check is
#   reachable, on GET /v1/models and the chat routes, and is a mutant below, killed by L10.)
# - refreshTeamsLinkRole's stored-time check (`entry.roleSignedAt > newest.signedAt`): every accepted request signature
#   is noted first (noteTeamsRoleSignature), so in one process an older one never reaches it as the newest; after a
#   restart the notes are gone, but every stored roleSignedAt is from before the start, and the restart rule refuses
#   any signature from before the start. It only matters for a clock stepped back across a restart. L13 and L15 hold
#   the behavior through the note ("same-role signatures aren't noted", "the newest note ignores order").
# - the reject path's re-check (checkApprovalCaller just before rejectProposedAction in decideAdminApproval): nothing
#   awaits between the press's own checks and that call, so no row can change the link or the list in between; the
#   approve path's re-check, under the lock, is a mutant ("the lock re-check is skipped", L11).
# - the smoke-only overrides (MINDSTONE_TEAMS_CARD_TTL_MS, MINDSTONE_TEAMS_CARD_BUDGET_MS) being honored only with
#   MINDSTONE_TEAMS_ALLOW_STUB=1: the smoke needs the flag to run the stub, so it can't see a mutant that drops it.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cards-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams approval cards mutation check =="

if anchors_only; then
  # Only the sources are edited in this mode: no build, no node_modules.
  mkdir -p "${WORK}/tree"
  rsync -a --exclude node_modules --exclude dist "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/"
else
  rsync -a --exclude .git ./ "${WORK}/tree/"
fi

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-approval-cards.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams approval cards smoke test passed$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -m3 '^FAIL' "${WORK}/smoke.log"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
any sender may decide (the holder check removed)|packages/mindstone-gateway/src/index.ts|  if (card.conversationId !== action.chatId {PIPE}{PIPE} !action.senderId {PIPE}{PIPE} card.holder !== action.senderId) {|  if (card.conversationId !== action.chatId {PIPE}{PIPE} !action.senderId) {
the conversation not checked|packages/mindstone-gateway/src/index.ts|  if (card.conversationId !== action.chatId {PIPE}{PIPE} !action.senderId {PIPE}{PIPE} card.holder !== action.senderId) {|  if (!action.senderId {PIPE}{PIPE} card.holder !== action.senderId) {
the advanced check skipped|packages/mindstone-gateway/src/index.ts|    if ((kindNow === "skill_install" {PIPE}{PIPE} kindNow === "sandbox_egress") && !readAdminPermissions(paths.dataDir).advancedSettings) {|    if ((kindNow === "skill_install" {PIPE}{PIPE} kindNow === "sandbox_egress") && Number.isNaN(0)) {
a used card decides again (the pending check removed)|packages/mindstone-gateway/src/index.ts|  if (approval.status !== "pending") {\n    return answered({ outcome: "decided"|  if (Number.isNaN(0)) {\n    return answered({ outcome: "decided"
an expired card decides (the TTL check removed)|packages/mindstone-gateway/src/index.ts|  if (!(cardAge >= -TEAMS_CARD_CLOCK_SLACK_MS && cardAge <= teamsCardTtlMs())) return answered(|  if (Number.isNaN(0)) return answered(
the invoke skips the JWT (the card path before verification)|packages/mindstone-gateway/src/connectors/teams.ts|      const verified = await verifyBotFrameworkJwt(|      const early = teamsCardActionOf(activity);\n      if (early && cardActionHandler) {\n        const answer = await cardActionHandler(ctx, early);\n        return early.form === "execute" ? cardInvokeAnswer(answer) : { status: 200 };\n      }\n      const verified = await verifyBotFrameworkJwt(
an unlinked or demoted holder decides (the role check removed)|packages/mindstone-gateway/src/index.ts|  if (!link {PIPE}{PIPE} link.role !== "admin") return answered(refused(TEAMS_CARD_ADMIN_ONLY_TEXT,|  if (!link) return answered(refused(TEAMS_CARD_ADMIN_ONLY_TEXT,
the allowed senders not checked|packages/mindstone-gateway/src/index.ts|  if (!access.allowed) {\n    if (running) running.deniedCount += 1;|  if (Number.isNaN(0)) {\n    if (running) running.deniedCount += 1;
a card under approval_required|packages/mindstone-gateway/src/index.ts|  if (connectorSendPolicy(connectorId, channelConfig) === "approval_required") return {};|  if (Number.isNaN(0)) return {};
a card for any kind|packages/mindstone-gateway/src/index.ts|TEAMS_CARD_KINDS.has(String(|Boolean(String(
the edit carries the summary|packages/mindstone-gateway/src/index.ts|      void connector.editCard(ctx, { chatId: action.chatId, activityId }, answer).catch(|      void connector.editCard(ctx, { chatId: action.chatId, activityId }, { ...answer, text: `${answer.text} ${approval.summary}` }).catch(
the cardId in a log line|packages/mindstone-gateway/src/index.ts|an approval card's button wasn't acted on (${why})|an approval card's button wasn't acted on (${why}, card ${action.cardId})
via not audited|packages/mindstone-gateway/src/index.ts|  const viaAudit = via ? { via, ...(input.conversation ? { conversation: input.conversation } : {}) } : {};|  const viaAudit = via ? { ...(input.conversation ? { conversation: input.conversation } : {}) } : {};
the conversation not audited|packages/mindstone-gateway/src/index.ts|  const viaAudit = via ? { via, ...(input.conversation ? { conversation: input.conversation } : {}) } : {};|  const viaAudit = via ? { via } : {};
decidedVia not recorded|packages/mindstone-core/src/channels/approval.ts|    if (decision.decidedVia) target.decidedVia = decision.decidedVia;|    void decision.decidedVia;
the budget not applied|packages/mindstone-gateway/src/index.ts|    budgetTimer = setTimeout(() => resolve(undefined), teamsCardDecideBudgetMs());|    budgetTimer = setTimeout(() => resolve(undefined), TEAMS_CARD_DECIDE_BUDGET_MS);
the other approvals aren't counted|packages/mindstone-gateway/src/index.ts|...(others > 0 ? { hint: teamsCardMoreText(others) } : {})|...(others < 0 ? { hint: teamsCardMoreText(others) } : {})
the card's own approval counted among the others|packages/mindstone-gateway/src/index.ts|.id !== action.id).length|.id !== "").length
a redelivered press is acted on again|packages/mindstone-gateway/src/connectors/teams.ts|        if (cardSeenKey && seen.has(cardSeenKey)) return cardAction.form|        if (cardSeenKey && Number.isNaN(0)) return cardAction.form
a choice that isn't approve or reject is taken|packages/mindstone-gateway/src/connectors/teams.ts|  if (typeof record.c !== "string" {PIPE}{PIPE} !CARD_ID.test(record.c) {PIPE}{PIPE} (record.d !== "approve" && record.d !== "reject")) return undefined;\n  const aad = typeof activity.from?.aadObjectId === "string" && activity.from.aadObjectId.trim() ? activity.from.aadObjectId.trim().toLowerCase() : undefined;\n  const tenantId = teamsActivityTenant(activity);\n  return {\n    cardId: record.c,\n    choice: record.d,|  if (typeof record.c !== "string" {PIPE}{PIPE} !CARD_ID.test(record.c) {PIPE}{PIPE} record.d === undefined) return undefined;\n  const aad = typeof activity.from?.aadObjectId === "string" && activity.from.aadObjectId.trim() ? activity.from.aadObjectId.trim().toLowerCase() : undefined;\n  const tenantId = teamsActivityTenant(activity);\n  return {\n    cardId: record.c,\n    choice: record.d === "approve" ? "approve" : "reject",
data that isn't a card id is taken|packages/mindstone-gateway/src/connectors/teams.ts|  if (typeof record.c !== "string" {PIPE}{PIPE} !CARD_ID.test(record.c) {PIPE}{PIPE}|  if (typeof record.c !== "string" {PIPE}{PIPE}
a card for a linked User|packages/mindstone-gateway/src/index.ts|  if (link.role !== "admin") return {};|  void link.role;
no link line for an owner with no link|packages/mindstone-gateway/src/index.ts|  if (!link) return { hint: TEAMS_CARD_LINK_HINT_TEXT };|  if (!link) return {};
an Action.Submit press gets no reply line|packages/mindstone-gateway/src/index.ts|    if (action.form === "submit" && running) void sendConnectorNotice(|    if (Number.isNaN(0) && running) void sendConnectorNotice(
the card's activity isn't edited|packages/mindstone-gateway/src/index.ts|    if ((answer.outcome === "approved" {PIPE}{PIPE} answer.outcome === "rejected") && activityId && connector?.editCard) {|    if (Number.isNaN(0) && activityId && connector?.editCard) {
the activity holding the card isn't noted|packages/mindstone-gateway/src/connectors/teams.ts|        if (sentId) noteTeamsCardActivity(connectorDataDir("teams"), message.card.cardId, sentId);|        if (sentId) noteTeamsCardActivity(connectorDataDir("teams"), message.card.cardId, "");
the model's reason on the card|packages/mindstone-gateway/src/index.ts|    if (action.egress) facts.push({ title: "Domain", value: action.egress.domain });|    if (action.egress) facts.push({ title: "Domain", value: action.egress.domain }, { title: "Why", value: action.egress.reason });
the transcript event says the Console|packages/mindstone-gateway/src/index.ts|(from ${via === "teams" ? "Teams" : "the Console"})|(from ${via === "teams" ? "the Console" : "the Console"})
the card path skips the tenant and serviceUrl checks|packages/mindstone-gateway/src/connectors/teams.ts|      if (activity.channelId !== TEAMS_CHANNEL_ID) return refuse(403, "activity channel is not msteams");|      const early = teamsCardActionOf(activity);\n      if (early && cardActionHandler) {\n        const answer = await cardActionHandler(ctx, early);\n        return early.form === "execute" ? cardInvokeAnswer(answer) : { status: 200 };\n      }\n      if (activity.channelId !== TEAMS_CHANNEL_ID) return refuse(403, "activity channel is not msteams");
the card's refusal audited without via|packages/mindstone-gateway/src/index.ts|approvalId: approval.id, decision, via: "teams", conversation: action.chatId });|approvalId: approval.id, decision, conversation: action.chatId });
the detail route drops decidedVia|packages/mindstone-gateway/src/index.ts|    ...(action.decidedVia ? { decidedVia: action.decidedVia } : {}),|    ...({}),
a non-owner's turn gets a card|packages/mindstone-gateway/src/index.ts|&& !userTurn && ownerTurn) {|&& !userTurn) {
a card for an approval that isn't pending|packages/mindstone-gateway/src/index.ts|  if (!action {PIPE}{PIPE} action.status !== "pending" {PIPE}{PIPE} action.ownerKey !== undefined) return {};|  if (!action) return {};
markdown isn't stripped from card text|packages/mindstone-gateway/src/connectors/teams-cards.ts|    .replace(/[[\]()*_`<>#{PIPE}\\~]/g, "")|    .replace(/(?!)/g, "")
a URL's :// isn't broken on a card|packages/mindstone-gateway/src/connectors/teams-cards.ts|    .replace(/:\/\//g, "\uff1a//")|    .replace(/(?!)/g, "\uff1a//")
the card rides on the reply text|packages/mindstone-gateway/src/connectors/teams.ts|        textFormat: "markdown",|        textFormat: "markdown",\n        ...(message.card ? { attachments: [{ contentType: ADAPTIVE_CARD_CONTENT_TYPE, content: teamsApprovalCardJson(message.card) }] } : {}),
an answer to act on replaces the card|packages/mindstone-gateway/src/connectors/teams.ts|  if (answer.keepCard) return { status: 200,|  if (Number.isNaN(0)) return { status: 200,
the advanced refusal doesn't keep the card|packages/mindstone-gateway/src/index.ts|      if (outcome.code === "advanced") return { outcome: "refused", text: TEAMS_CARD_ADVANCED_TEXT, keepCard: true };|      if (outcome.code === "advanced") return { outcome: "refused", text: TEAMS_CARD_ADVANCED_TEXT };
still deciding doesn't keep the card|packages/mindstone-gateway/src/index.ts|text: TEAMS_CARD_STILL_DECIDING_TEXT, keepCard: true }|text: TEAMS_CARD_STILL_DECIDING_TEXT }
a shared card shows a connector action's data|packages/mindstone-gateway/src/index.ts|    const facts = message.chatType === "direct" {PIPE}{PIPE}|    const facts = Boolean(message) {PIPE}{PIPE}
a card with Users' agents off|packages/mindstone-gateway/src/index.ts|  if (!multiUserEnabled(loadGatewayConfig().config)) return {};|  if (Number.isNaN(0)) return {};
a press reads links with Users' agents off|packages/mindstone-gateway/src/index.ts|  if (!multiUserEnabled(loadGatewayConfig().config)) return answered(refused(TEAMS_CARD_ADMIN_ONLY_TEXT,|  if (Number.isNaN(0)) return answered(refused(TEAMS_CARD_ADMIN_ONLY_TEXT,
a used card is used again (the usedAt check removed)|packages/mindstone-gateway/src/index.ts|  if (card.usedAt) return answered(|  if (Number.isNaN(0)) return answered(
a card refusal isn't audited|packages/mindstone-gateway/src/index.ts|    appendAdminAudit(dataDir, { action: "refused", reason: why, via: "teams", conversation: action.chatId, ...(action.senderId ? { sender: action.senderId } : {}) });|    void why;
the card id in a refusal's audit line|packages/mindstone-gateway/src/index.ts|    appendAdminAudit(dataDir, { action: "refused", reason: why, via: "teams", conversation: action.chatId, ...(action.senderId ? { sender: action.senderId } : {}) });|    appendAdminAudit(dataDir, { action: "refused", reason: why, via: "teams", conversation: action.chatId, cardId: action.cardId, ...(action.senderId ? { sender: action.senderId } : {}) });
a sender who isn't allowed gets a reply line|packages/mindstone-gateway/src/index.ts|    return refused(TEAMS_CARD_NOT_YOURS_TEXT, "a sender who isn't allowed");|    return answered(refused(TEAMS_CARD_NOT_YOURS_TEXT, "a sender who isn't allowed"));
either check is enough at post (the Admin list not needed)|packages/mindstone-gateway/src/index.ts|  if (teamsAdminListSays(dataDir, link.userId) !== "yes") return {};|  if (Number.isNaN(0)) return {};
either check is enough at press (the Admin list not needed)|packages/mindstone-gateway/src/index.ts|  if (listed !== "yes") return answered(refused(TEAMS_CARD_ADMIN_ONLY_TEXT, "the Console's Admin list doesn't hold the sender"));|  if (Number.isNaN(0)) return answered(refused(TEAMS_CARD_ADMIN_ONLY_TEXT, "the Console's Admin list doesn't hold the sender"));
a press on a stale list decides|packages/mindstone-gateway/src/index.ts|  if (listed === "stale") return answered(|  if (Number.isNaN(0)) return answered(
the paused answer replaces the card|packages/mindstone-gateway/src/index.ts|refused(TEAMS_CARD_PAUSED_TEXT, "no fresh Admin list from the Console", true)|refused(TEAMS_CARD_PAUSED_TEXT, "no fresh Admin list from the Console")
the sequence isn't checked|packages/mindstone-core/src/channels/teams-admin-list.ts|  if (sequence <= file.lastSequence) {|  if (Number.isNaN(0)) {
the purpose isn't checked|packages/mindstone-core/src/channels/teams-admin-list.ts|  if (!record {PIPE}{PIPE} record.purpose !== TEAMS_ADMIN_LIST_PURPOSE) return { ok: false, reason: "purpose" };|  if (!record) return { ok: false, reason: "purpose" };
the list never goes stale|packages/mindstone-core/src/channels/teams-admin-list.ts|  return age >= -TEAMS_ADMIN_LIST_CLOCK_SLACK_MS && age <= teamsAdminListTtlMs();|  return age >= -TEAMS_ADMIN_LIST_CLOCK_SLACK_MS;
validity from issuedAt|packages/mindstone-core/src/channels/teams-admin-list.ts|  const age = now.getTime() - Date.parse(list.receivedAt);|  const age = now.getTime() - Date.parse(list.issuedAt);
the skew isn't checked|packages/mindstone-core/src/channels/teams-admin-list.ts|  if (Math.abs(Date.parse(issuedAt) - now.getTime()) > TEAMS_ADMIN_LIST_SKEW_MS) return { ok: false, reason: "skew" };|  if (Number.isNaN(0)) return { ok: false, reason: "skew" };
the behind record isn't kept|packages/mindstone-core/src/channels/teams-admin-list.ts|    writeFile(dataDir, { ...file, behind: { held: file.lastSequence, sent: sequence, at: now.toISOString() } });|    void sequence;
the reset doesn't reset|packages/mindstone-core/src/channels/teams-admin-list.ts|  writeFile(dataDir, { version: 1, lastSequence: 0 });|  writeFile(dataDir, { version: 1, lastSequence: previous });
the refresh skips requests|packages/mindstone-gateway/src/index.ts|  refreshTeamsLinkRoleFromRequest(req);|  void refreshTeamsLinkRoleFromRequest;
the refresh takes chat signatures|packages/mindstone-gateway/src/index.ts|  if (identity.state !== "signed" {PIPE}{PIPE} identity.scope !== "request") return;|  if (identity.state !== "signed") return;
the receiver accepts any user id|packages/mindstone-gateway/src/index.ts|    if (identity.state !== "signed" {PIPE}{PIPE} identity.scope !== "request" {PIPE}{PIPE} identity.headers["x-mindstone-user-id"] !== TEAMS_ADMIN_LIST_SENDER) {|    if (identity.state !== "signed" {PIPE}{PIPE} identity.scope !== "request") {
a receipt ahead of the clock counts|packages/mindstone-core/src/channels/teams-admin-list.ts|  return age >= -TEAMS_ADMIN_LIST_CLOCK_SLACK_MS && age <= teamsAdminListTtlMs();|  return age <= teamsAdminListTtlMs();
no slack for a clock step|packages/mindstone-core/src/channels/teams-admin-list.ts|export const TEAMS_ADMIN_LIST_CLOCK_SLACK_MS = 5_000;|export const TEAMS_ADMIN_LIST_CLOCK_SLACK_MS = 0;
a card issued ahead counts|packages/mindstone-gateway/src/index.ts|  if (!(cardAge >= -TEAMS_CARD_CLOCK_SLACK_MS && cardAge <= teamsCardTtlMs())) return answered(|  if (!(cardAge <= teamsCardTtlMs())) return answered(
user-api refreshes without the time|packages/mindstone-gateway/src/user-api.ts|        refreshTeamsLinkRole(paths.dataDir, userId, role, signedAt);\n        const link = teamsLinkOfUser|        refreshTeamsLinkRole(paths.dataDir, userId, role);\n        const link = teamsLinkOfUser
codes aren't refreshed|packages/mindstone-gateway/src/teams-links.ts|  for (const code of Object.values(file.codes)) if (code.userId === userId) refresh(code);|  void file.codes;
the lock re-check is skipped|packages/mindstone-gateway/src/index.ts|    checkApprovalCaller(input.stillAllowed);\n    const current = readGatewayConfigFile(configPath).config;|    const current = readGatewayConfigFile(configPath).config;
the press passes no re-check|packages/mindstone-gateway/src/index.ts|conversation: action.chatId, stillAllowed, configPath:|conversation: action.chatId, configPath:
same-role signatures aren't noted|packages/mindstone-gateway/src/teams-links.ts|  const newest = signedAt !== undefined ? noteTeamsRoleSignature(userId, role, signedAt) : { role, signedAt: undefined };|  const newest = { role, signedAt };
the newest note ignores order|packages/mindstone-gateway/src/teams-links.ts|  if (newest && newest.signedAt > signedAt) return newest;|  if (newest && newest.signedAt > signedAt && Number.isNaN(0)) return newest;
the code takes the request's role|packages/mindstone-gateway/src/teams-links.ts|  const role = newest?.role ?? account.role;|  const role = account.role;
confirm ignores a later signature|packages/mindstone-gateway/src/teams-links.ts|  const role = later?.role ?? entry.role;|  const role = entry.role;
user-api issues without the time|packages/mindstone-gateway/src/user-api.ts|const issued = issueTeamsLinkCode(paths.dataDir, { userId, role, signedAt });|const issued = issueTeamsLinkCode(paths.dataDir, { userId, role });
paused answers admin-only|packages/mindstone-gateway/src/index.ts|      return listed === "yes" ? true : listed === "stale" ? "paused" : "not_allowed";|      return listed === "yes" ? true : "not_allowed";
the paused refusal isn't answered as paused|packages/mindstone-gateway/src/index.ts|      if (outcome.code === "paused") return { outcome: "refused", text: TEAMS_CARD_PAUSED_TEXT, keepCard: true };|      void 0;
an unreadable links file under the lock answers admin-only|packages/mindstone-gateway/src/index.ts|      return "unavailable";|      return "not_allowed";
the unavailable refusal isn't answered as unavailable|packages/mindstone-gateway/src/index.ts|      if (outcome.code === "unavailable") return { outcome: "refused", text: TEAMS_CARD_UNAVAILABLE_TEXT, keepCard: true };|      void 0;
the caller check drops unavailable|packages/mindstone-gateway/src/index.ts|  if (verdict !== true) throw new ApprovalCallerRefused(verdict === "paused" {PIPE}{PIPE} verdict === "unavailable" ? verdict : "not_allowed");|  if (verdict !== true) throw new ApprovalCallerRefused(verdict === "paused" ? verdict : "not_allowed");
confirm ignores a same-second signature|packages/mindstone-gateway/src/teams-links.ts|newest.signedAt >= entry.roleSignedAt|newest.signedAt > entry.roleSignedAt
EOT

killed=0
survived=()
broken=()
kills=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  # TEAMS_CARDS_MUTANTS (a regex on the name) runs some mutants only, to look at one; never in anchors-only mode.
  if ! anchors_only && [[ -n "${TEAMS_CARDS_MUTANTS:-}" ]] && ! [[ "${name}" =~ ${TEAMS_CARDS_MUTANTS} ]]; then continue; fi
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
    [[ -z "${TEAMS_CARDS_MUTATION_KEEP_LOGS:-}" ]] || cp "${WORK}/smoke.log" "${TEAMS_CARDS_MUTATION_KEEP_LOGS}/$(echo "${name}" | tr -c 'A-Za-z0-9' '-').log"
    # Which row failed, and its line.
    # A smoke that died without naming a row is named by its phase line (FAIL <phase>: see above), or "no FAIL line".
    rows="$({ grep -oE '^FAIL (C[0-9]+[a-z]*|L[0-9]+[a-z]*|CP|setup)' "${WORK}/smoke.log" || grep -oE '^FAIL [a-z-]+' "${WORK}/smoke.log" || echo "FAIL no-FAIL-line"; } | sort -u | cut -c6- | tr '\n' ' ')"
    echo "killed: ${name} [${rows% }] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-200))"
    kills+=("${name} => ${rows% }")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-approval-cards "exactly once"; fi

if [[ ${#kills[@]} -gt 0 ]]; then printf 'KILL: %s\n' "${kills[@]}"; fi
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Teams approval cards mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Teams approval cards mutation check passed: all ${killed} mutants killed."
