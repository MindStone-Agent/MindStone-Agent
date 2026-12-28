#!/usr/bin/env bash
# Mutation check for Teams turns reaching the sender's own agent (#491): each guard is turned off in a copy of the tree,
# the copy is built, and scripts/smoke-teams-links.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor.
# Binds the smoke's ports (base+156 and stub base+157), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-links-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Teams links mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-teams-links.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Teams links smoke test passed$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# Not a mutant, on purpose (#786): "the role isn't refreshed from the Console" (user-api's own refreshTeamsLinkRole on
# GET /user/teams/link). Every request that reaches that route is signed in request scope: the route answers 404 without
# Users' agents (multiUser), and with them the gateway enforces the Console's identity (consoleIdentityEnforced). Since
# #786 the gateway refreshes the role from every such request before any route runs (refreshTeamsLinkRoleFromRequest),
# so removing the route's own call changes nothing a request can see. The global refresh is pinned by the approval
# cards suite (rows L9, L10 and L13).
# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a reused code links again|packages/mindstone-gateway/src/teams-links.ts|  delete file.codes[hash];\n  if (entry.expiresAt <= now) {|  if (entry.expiresAt <= now) {\n    delete file.codes[hash];
an expired code links|packages/mindstone-gateway/src/teams-links.ts|  if (entry.expiresAt <= now) {\n    writeLinksFile(dataDir, file);|  if (entry.expiresAt <= now - 3_600_000) {\n    writeLinksFile(dataDir, file);
a code from a sender the allowlist refuses is taken|packages/mindstone-gateway/src/index.ts|  if (!access.allowed) {\n    running.deniedCount += 1;|  if (!access.allowed && !(connectorId === "teams" && teamsLinkCodeIn(message.text))) {\n    running.deniedCount += 1;
a code in a group chat links|packages/mindstone-gateway/src/index.ts|    const code = direct ? teamsLinkCodeIn(params.triggerText) ?? teamsLinkCodeIn(message.text) : undefined;|    const code = teamsLinkCodeIn(params.triggerText) ?? teamsLinkCodeIn(message.text);
a live code in a group chat or inside other text is not thrown away|packages/mindstone-gateway/src/index.ts|        discarded = discardTeamsLinkCodes(dataDir, within);|        discarded = discardTeamsLinkCodes(dataDir, []);
a thrown-away code goes on to the model and the transcript|packages/mindstone-gateway/src/index.ts|        if (params.respond) await notice(direct ? TEAMS_LINK_ALONE_TEXT : TEAMS_LINK_GROUP_TEXT);\n        return { kind: "handled" };|        if (params.respond) await notice(direct ? TEAMS_LINK_ALONE_TEXT : TEAMS_LINK_GROUP_TEXT);\n        return undefined;
the confirm goes on to the model and the transcript|packages/mindstone-gateway/src/index.ts|        await notice(TEAMS_LINK_BROKEN_TEXT);\n      }\n      return { kind: "handled" };|        await notice(TEAMS_LINK_BROKEN_TEXT);\n      }\n      return undefined;
codes asked for without a limit|packages/mindstone-gateway/src/teams-links.ts|  if (!issueLimiter.hit(account.userId, now)) return|  if (!issueLimiter.hit(account.userId, now) && false) return
confirms sent without a limit|packages/mindstone-gateway/src/teams-links.ts|  if (!confirmLimiter.hit(sender, now)) return|  if (!confirmLimiter.hit(sender, now) && false) return
a code from account X unlinks every other account|packages/mindstone-gateway/src/teams-links.ts|    if (link.userId === entry.userId && aad !== sender) {|    if (aad !== sender) {
an account keeps its old sender when it links again|packages/mindstone-gateway/src/teams-links.ts|    if (link.userId === entry.userId && aad !== sender) {|    if (link.userId === entry.userId && aad !== sender && false) {
a code sent with other text is confirmed|packages/mindstone-gateway/src/teams-links.ts|const CODE_ALONE = new RegExp(`^\\s*${GROUP}${DASH}${GROUP}${DASH}${GROUP}${DASH}${GROUP}\\s*$`);|const CODE_ALONE = new RegExp(`${GROUP}${DASH}${GROUP}${DASH}${GROUP}${DASH}${GROUP}`);
the code is sent cacheable|packages/mindstone-gateway/src/user-api.ts|        res.setHeader("Cache-Control", "no-store");|        void 0;
a revoked or deleted account keeps routing|packages/mindstone-gateway/src/teams-links.ts|    if (link.userId === userId) {\n      delete file.links[aad];|    if (link.userId === userId && false) {\n      delete file.links[aad];
the Admin's revoke removes nothing|packages/mindstone-gateway/src/index.ts|      removed = removeTeamsLinksOfUser(paths.dataDir, target);|      removed = removeTeamsLinksOfUser(paths.dataDir, `${target}-not-this`) {PIPE}{PIPE} true;
a linked sender is answered as an unlinked one|packages/mindstone-gateway/src/index.ts|  if (!link) return undefined;\n  const caller = turnCallerOf|  if (!link {PIPE}{PIPE} link.userId !== "") return undefined;\n  const caller = turnCallerOf
a linked sender's group chat goes to their agent|packages/mindstone-gateway/src/index.ts|  if (!direct {PIPE}{PIPE} !message.senderId {PIPE}{PIPE} !multiUserEnabled(config)) return undefined;|  if (!message.senderId {PIPE}{PIPE} !multiUserEnabled(config)) return undefined;
the default is the newest agent, not the first|packages/mindstone-gateway/src/teams-links.ts|  return [...owned].sort((a, b) => a.createdAt.localeCompare(b.createdAt))[0]?.id;|  return [...owned].sort((a, b) => b.createdAt.localeCompare(a.createdAt))[0]?.id;
the Console's refusal of an agent a User can't use names it, so the answers split|packages/mindstone-gateway/src/index.ts|    if (!store.ok) { // openai chat completions\n      sendJson(res, 404, openAiError(AGENT_UNAVAILABLE_TEXT,|    if (!store.ok) { // openai chat completions\n      sendJson(res, 404, openAiError(`${AGENT_UNAVAILABLE_TEXT} (${agentId})`,
the plan routes keep the conversation's own key after a reset|packages/mindstone-gateway/src/agent-data-routes.ts|      return conversationTurnKey(store.sessionKeyFor(input.conversationId), input.classification, store.paths);|      return store.sessionKeyFor(input.conversationId);
the plan routes read the old key when the rotations record can't be read|packages/mindstone-gateway/src/agent-data-routes.ts|    } catch {\n      return undefined;\n    }\n  };|    } catch {\n      return store.sessionKeyFor(input.conversationId);\n    }\n  };
the owner's working note edits keep the conversation's own key after a reset|packages/mindstone-gateway/src/agent-data-routes.ts|    return conversationTurnKey(store.sessionKeyFor(conversationId), classification, store.paths);|    return store.sessionKeyFor(conversationId);
the working note read keeps the conversation's own key after a reset|packages/mindstone-gateway/src/agent-data-routes.ts|    sessionKey = conversationTurnKey(baseSessionKey, classification, store.paths);|    sessionKey = baseSessionKey;
an Admin's default is their own agent|packages/mindstone-gateway/src/teams-links.ts|  if (role === "admin") return undefined;\n  return [...owned]|  if (role === "admin" && false) return undefined;\n  return [...owned]
the agent chosen in the Console is ignored|packages/mindstone-gateway/src/index.ts|  const agentId = link.agentId ?? teamsDefaultAgentId(link.role, ownedUserAgents(config, caller));|  const agentId = teamsDefaultAgentId(link.role, ownedUserAgents(config, caller));
another User's agent can be chosen|packages/mindstone-gateway/src/user-api.ts|          const owned = claimsUserAgent(agentId) ? deps.agentStore(agentId, config, caller) : undefined; // teams agent\n          if (!owned?.ok {PIPE}{PIPE} !owned.record) return notFound(agentId);|          const owned = claimsUserAgent(agentId) ? deps.agentStore(agentId, config, caller) : undefined; // teams agent\n          if (owned === null) return notFound(agentId);
a chosen agent that isn't usable falls back to the connector's agent|packages/mindstone-gateway/src/index.ts|  if (!store?.ok {PIPE}{PIPE} !isUserAgentStore(store.paths) {PIPE}{PIPE} !holdStoreFor(message, store.paths)) {\n    if (params.respond) await notice(TEAMS_AGENT_UNAVAILABLE_TEXT);\n    return { kind: "handled" };|  if (!store?.ok {PIPE}{PIPE} !isUserAgentStore(store.paths) {PIPE}{PIPE} !holdStoreFor(message, store.paths)) {\n    return undefined;
a linked turn runs as the connector's audience|packages/mindstone-gateway/src/index.ts|    audience: userTurn ? "agent_owner" : ownerTurn ? "owner" : "non_owner",|    audience: ownerTurn ? "owner" : "non_owner",
a links file that can't be read is read as no link|packages/mindstone-gateway/src/index.ts|    if (params.respond) await notice(TEAMS_LINK_BROKEN_TEXT);\n    return { kind: "handled" };\n  }\n  if (!link) return undefined;|    return undefined;\n  }\n  if (!link) return undefined;
the reset without the owner check|packages/mindstone-gateway/src/user-api.ts|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller });|    const data = deps.agentDataStore({ surface: "owner", agentId: dataRoute.agentId, config, caller: dataRoute.name === "classification-reset" ? { ...caller, ownerKey: readUserAgentIndex(paths.dataDir).agents.find((agent) => agent.id === dataRoute.agentId)?.ownerKey } : caller });
the reset moves another session than the Teams one|packages/mindstone-gateway/src/user-api.ts|    const answer = await classificationResetAnswer(store, { conversationId: teamsConversationPart(conversation),|    const answer = await classificationResetAnswer(store, { conversationId: conversation,
the reset isn't audited|packages/mindstone-gateway/src/user-api.ts|    if (answer.status === 200) audit({ action: "user_classification_session_reset",|    if (answer.status === 0) audit({ action: "user_classification_session_reset",
the reset served with classification off|packages/mindstone-gateway/src/user-api.ts|    if (!deps.classificationOn(config)) return { status: 404, body: NOT_FOUND };|    void deps.classificationOn;
the Teams conversation the reset needs is not remembered|packages/mindstone-gateway/src/index.ts|    if (message.chatId) noteTeamsLinkConversation(dataDir, message.senderId, message.chatId);|    void noteTeamsLinkConversation;
ordinary words taken for a code|packages/mindstone-gateway/src/teams-links.ts|const CODE_ALONE = new RegExp(`^\\s*${GROUP}${DASH}${GROUP}${DASH}${GROUP}${DASH}${GROUP}\\s*$`);|const CODE_ALONE = new RegExp(`^\\s*${GROUP}${DASH}?${GROUP}${DASH}?${GROUP}${DASH}?${GROUP}\\s*$`);
link codes handled with Users' agents off|packages/mindstone-gateway/src/index.ts|  if (multiUserEnabled(config)) {\n    // A code sent alone|  if (true) {\n    // A code sent alone
a User's replies held in the install's approval queue|packages/mindstone-gateway/src/index.ts|  if (connectorSendPolicy(connectorId, channelConfig) === "approval_required") return undefined;|  void connectorSendPolicy;
the Teams name isn't kept|packages/mindstone-gateway/src/index.ts|tenantId, senderLabel: message.senderLabel });|tenantId });
the audit doesn't name the sender|packages/mindstone-gateway/src/index.ts|relinked: confirmed.relinked, sender: message.senderId,|relinked: confirmed.relinked,
a gone agent shows as available|packages/mindstone-gateway/src/user-api.ts|          agentAvailable: !link?.agentId {PIPE}{PIPE} owned.some((agent) => agent.id === link.agentId),|          agentAvailable: true,
the unlink refused with Users' agents off|packages/mindstone-gateway/src/user-api.ts|  const unlinkWhileOff = url.pathname === "/user/teams/link" && req.method === "DELETE";|  const unlinkWhileOff = url.pathname === "/never";
an agent with no model to run on is asked anyway|packages/mindstone-gateway/src/index.ts|  const modelRefusal = await userAgentModelRequestRefusal(config, store.record, agentId, undefined);|  const modelRefusal = (await userAgentModelRequestRefusal(config, store.record, agentId, undefined)) && undefined;
the reviewed confirmation is held, not sent|packages/mindstone-gateway/src/index.ts|, ...(reviewed ? { unreviewed: "teams_linked_reviewed" as const } : {}) });|, ...(reviewed ? {} : {}) });
the confirmation doesn't say replies are reviewed|packages/mindstone-gateway/src/index.ts|replyText: reviewed ? TEAMS_LINKED_REVIEWED_TEXT : TEAMS_LINKED_TEXT,|replyText: TEAMS_LINKED_TEXT,
the link state doesn't say replies are reviewed|packages/mindstone-gateway/src/user-api.ts|          repliesReviewed: deps.teamsRepliesReviewed(config),|          repliesReviewed: false,
any text can skip review under its id|packages/mindstone-gateway/src/index.ts|  return typeof id === "string" && Object.hasOwn(UNREVIEWED_NOTICES, id) && UNREVIEWED_NOTICES[id] === text;|  return typeof id === "string" && Object.hasOwn(UNREVIEWED_NOTICES, id);
every held notice skips review|packages/mindstone-gateway/src/index.ts|    if (!unreviewedNoticeAllowed(params.unreviewed, replyText)) {|    if (replyText === "") {
an unreviewed send isn't audited|packages/mindstone-gateway/src/index.ts|    appendAdminAudit(runtimePathsFromEnv().dataDir, { action: "connector_notice_unreviewed",|    void ({ action: "connector_notice_unreviewed",
a code typed with spaces isn't checked|packages/mindstone-gateway/src/teams-links.ts|const SEP = "[^A-Za-z0-9]{0,12}";|const SEP = "-";
a code after other four-letter words isn't seen|packages/mindstone-gateway/src/teams-links.ts|const CODE_LOOSE = new RegExp(`(?<![A-Za-z0-9])(?=${LOOSE_GROUP}${SEP}${LOOSE_GROUP}${SEP}${LOOSE_GROUP}${SEP}${LOOSE_GROUP}(?![A-Za-z0-9]))`, "g");|const CODE_LOOSE = new RegExp(`(?<![A-Za-z0-9])${LOOSE_GROUP}${SEP}${LOOSE_GROUP}${SEP}${LOOSE_GROUP}${SEP}${LOOSE_GROUP}(?![A-Za-z0-9])`, "g");
a rich-text paste isn't read as the code|packages/mindstone-gateway/src/teams-links.ts|  return text\n    .replace(/<[^<>]*>/g, " ")\n|  return text\n
the discard check's failure passes the message on|packages/mindstone-gateway/src/index.ts|        if (params.respond) await notice(TEAMS_LINK_BROKEN_TEXT);\n        return { kind: "handled" };\n      }\n      if (discarded > 0) {|        return undefined;\n      }\n      if (discarded > 0) {
the tag strip backtracks on a run of <|packages/mindstone-gateway/src/teams-links.ts|    .replace(/<[^<>]*>/g, " ")|    .replace(/<[^>]*>/g, " ")
compatibility forms aren't folded|packages/mindstone-gateway/src/teams-links.ts|    })\n    .normalize("NFKC")\n    .replace(/\p{Cf}/gu, "");|    })\n    .replace(/\p{Cf}/gu, "");
invisible format characters aren't taken out|packages/mindstone-gateway/src/teams-links.ts|    .normalize("NFKC")\n    .replace(/\p{Cf}/gu, "");|    .normalize("NFKC");
entities aren't decoded|packages/mindstone-gateway/src/teams-links.ts|      return Object.hasOwn(ENTITIES, key) ? ENTITIES[key]! : whole;|      return whole;
the text as it came isn't scanned|packages/mindstone-gateway/src/teams-links.ts|  for (const form of [text, plainTextOf(text)]) {|  for (const form of [plainTextOf(text)]) {
digits typed for letters aren't folded|packages/mindstone-gateway/src/teams-links.ts|  const folded = loose.toUpperCase().replace(/0/g, "O").replace(/8/g, "B");|  const folded = loose.toUpperCase();
a failed link audit is taken for a broken links file|packages/mindstone-gateway/src/index.ts|          } catch (error) {\n            // The link is made and the code used|          } catch (error) {\n            if (error) throw error;\n            // The link is made and the code used
the unreviewed notice goes out without its audit line|packages/mindstone-gateway/src/index.ts|    if (!auditUnreviewedNotice(connectorId, params.unreviewed, message.chatId)) return;|    auditUnreviewedNotice(connectorId, params.unreviewed, message.chatId);
a 1 isn't read as L|packages/mindstone-gateway/src/teams-links.ts|[folded.replace(/1/g, "I"), folded.replace(/1/g, "L")]|[folded.replace(/1/g, "I")]
the tag strip runs after the entities are decoded|packages/mindstone-gateway/src/teams-links.ts|  return text\n    .replace(/<[^<>]*>/g, " ")\n|  return text\n    .replace(/&lt;/gi, "<").replace(/&gt;/gi, ">")\n    .replace(/<[^<>]*>/g, " ")\n
every 1 read as I, then every I as L (the round-4 defect)|packages/mindstone-gateway/src/teams-links.ts|[folded.replace(/1/g, "I"), folded.replace(/1/g, "L")]|[folded.replace(/1/g, "I"), folded.replace(/1/g, "I").replace(/I/g, "L")]
the link state never offers the reset|packages/mindstone-gateway/src/user-api.ts|          levelReset: deps.teamsRepliesReviewed(config) ? null : teamsLevelResetOf(link, owned, role, deps.classificationOn(config)),|          levelReset: null,
the reset is offered with classification off|packages/mindstone-gateway/src/user-api.ts|  if (!link?.lastConversationId {PIPE}{PIPE} !classificationOn) return null;|  if (!link?.lastConversationId) return null;
the reset is offered with no Teams conversation|packages/mindstone-gateway/src/user-api.ts|  if (!link?.lastConversationId {PIPE}{PIPE} !classificationOn) return null;|  if (!link {PIPE}{PIPE} !classificationOn) return null;
the reset is offered on an agent that isn't the caller's|packages/mindstone-gateway/src/user-api.ts|  return agentId && owned.some((agent) => agent.id === agentId) ? { agentId } : null;|  return agentId ? { agentId } : null;
the reset is offered while replies are reviewed|packages/mindstone-gateway/src/user-api.ts|          levelReset: deps.teamsRepliesReviewed(config) ? null : teamsLevelResetOf(|          levelReset: teamsLevelResetOf(
#772 the /agent list names nothing|packages/mindstone-gateway/src/index.ts|      await notice(teamsAgentListText(choices, current, stale));|      await notice(TEAMS_AGENT_NONE_TEXT);
#772 a switch from Teams isn't saved|packages/mindstone-gateway/src/index.ts|      saved = setTeamsLinkAgent(dataDir, agentLink.userId, chosen.id);|      saved = true;
#772 another person's agent can be named|packages/mindstone-gateway/src/index.ts|    const owned = ownedUserAgents(config, agentCaller).sort(|    const owned = readUserAgentIndex(runtimePathsFromEnv().dataDir).agents.slice().sort(
#772 /agent switches in a group chat|packages/mindstone-gateway/src/index.ts|    if (!direct) {\n      // Never switches anything here|    if (!direct && message.text === "") {\n      // Never switches anything here
#772 /agent shows a choice the Console didn't make|packages/mindstone-gateway/src/index.ts|    const current = agentLink.agentId ?? teamsDefaultAgentId(agentLink.role, owned);|    const current = teamsDefaultAgentId(agentLink.role, owned);
#772 an ambiguous name switches the first match|packages/mindstone-gateway/src/index.ts|    if (matches.length > 1) {|    if (matches.length > 99) {
#772 a switch isn't audited|packages/mindstone-gateway/src/index.ts|      appendAdminAudit(dataDir, { action: "teams_agent_switched",|      void ({ action: "teams_agent_switched",
#772 /agent switches while replies are reviewed|packages/mindstone-gateway/src/index.ts|    if (reviewed) {\n      await notice(TEAMS_AGENT_REVIEWED_TEXT|    if (reviewed && message.text === "") {\n      await notice(TEAMS_AGENT_REVIEWED_TEXT
#772 the reviewed reply carries the name list|packages/mindstone-gateway/src/index.ts|      await notice(TEAMS_AGENT_REVIEWED_TEXT, "teams_agent_reviewed");|      await notice(teamsAgentListText([{ id: "x", name: "Xavier one" }], undefined, false), "teams_agent_reviewed");
#772 an unlinked sender's /agent goes to the model|packages/mindstone-gateway/src/index.ts|    if (!agentLink) {\n      await notice(TEAMS_AGENT_LINK_FIRST_TEXT);\n      return { kind: "handled" };|    if (!agentLink) {\n      return undefined;
#772 /agent works with Users' agents off|packages/mindstone-gateway/src/index.ts|  const agentCommand = multiUserEnabled(config) ?|  const agentCommand = true ?
#772 an exact name doesn't win over one it begins|packages/mindstone-gateway/src/index.ts|    const matches = exact.length > 0 ? exact :|    const matches = [].length > 0 ? exact :
#772 /agent inside other text is a command|packages/mindstone-gateway/src/teams-links.ts|  if (!/^\/agent(?:\s{PIPE}$)/i.test(whole)) return undefined;|  if (!/\/agent(?:\s{PIPE}$)/i.test(whole)) return undefined;
#772 the /agent parse backtracks on a long message|packages/mindstone-gateway/src/teams-links.ts|  if (!/^\/agent(?:\s{PIPE}$)/i.test(whole)) return undefined;|  if (!/^\s*\/agent(?:\s+([^\u000A]+?))?\s*$/i.test(whole)) return undefined;
#772 a blank name matches every agent|packages/mindstone-gateway/src/teams-links.ts|  const name = whole.slice("/agent".length).trim();|  const name = plain.slice(plain.indexOf("/agent") + "/agent".length);
#772 a switch not saved has no second audit line|packages/mindstone-gateway/src/index.ts|      linkStoreBroken(error);\n      notSaved("links_file");|      linkStoreBroken(error);
#772 rich text hides /agent|packages/mindstone-gateway/src/teams-links.ts|  const plain = plainTextOf(text.replace(|  const plain = text.normalize("NFKC").replace(/\p{Cf}/gu, "") || (text.replace(
#772 a choice that is gone is listed as fine|packages/mindstone-gateway/src/index.ts|    const stale = agentLink.agentId !== undefined &&|    const stale = agentLink.agentId !== undefined && owned.length < 0 &&
#772 an Admin's shared loses to their own Shared|packages/mindstone-gateway/src/index.ts|    const keyword = agentLink.role === "admin" &&|    const keyword = false &&
#772 an audit failure is blamed on the links file|packages/mindstone-gateway/src/index.ts|      // Not the links file's fault: said in the log only, and nothing switches.|      linkStoreBroken(error);
#772 an audit failure still switches|packages/mindstone-gateway/src/index.ts|      return { kind: "handled" };\n    }\n    // The switch was audited but didn't happen|    }\n    // The switch was audited but didn't happen
#772 the switch's audit line has no role|packages/mindstone-gateway/src/index.ts|userId: agentLink.userId, role: agentLink.role, from:|userId: agentLink.userId, from:
#772 rich-text paragraphs run together|packages/mindstone-gateway/src/teams-links.ts|  const plain = plainTextOf(text.replace(/<br|  const plain = plainTextOf(text || text.replace(/<br
#772 an Admin's ambiguity names the shared agent "shared"|packages/mindstone-gateway/src/index.ts|(choice.id === undefined ? "the shared agent (/agent shared)" : choice.name)|(choice.name)
#772 a gone choice with no agents is listed as no agents|packages/mindstone-gateway/src/index.ts|    return choices.length === 0\n      ? "The agent you chose|    return choices.length < 0\n      ? "The agent you chose
#772 a User's shared means the shared agent|packages/mindstone-gateway/src/index.ts|    const keyword = agentLink.role === "admin" &&|    const keyword = true &&
EOT

killed=0
skipped=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  # TA20 needs macOS's immutable flag (chflags uchg); elsewhere the smoke skips it, so this mutant can't be killed there.
  if ! anchors_only && [[ "${name}" == "#772 a switch not saved has no second audit line" && "$(uname -s)" != "Darwin" ]]; then
    echo "skipped: ${name} (TA20 needs macOS: chflags uchg)"
    skipped=$((skipped + 1))
    continue
  fi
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
    echo "killed: ${name} [$(grep -oE '^FAIL T[LRA][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish teams-links "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  skip_note=""; [[ ${skipped} -eq 0 ]] || skip_note=", ${skipped} skipped (TA20 needs macOS)"
  echo "Teams links mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken${skip_note}."
  exit 1
fi
skip_note=""; [[ ${skipped} -eq 0 ]] || skip_note=", ${skipped} skipped (TA20 needs macOS)"
echo "Teams links mutation check passed: all ${killed} mutants killed${skip_note}."
