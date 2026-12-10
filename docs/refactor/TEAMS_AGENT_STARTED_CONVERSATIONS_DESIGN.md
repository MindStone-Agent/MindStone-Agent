# Agent-started conversations in Teams: design (#405 part 3)

**Status:** design only. Nothing here is built. Cairn's review is applied (agent naming and reply routing, confirmed pairing, recorded completions for trigger C, the keyed audit hash, exact "stop", the first `serviceUrl`), and so are Aegis's asks (a countable decision for every refusal, held versus capped, an expiry bound for held messages, announcements never in the agent's own voice). Aegis confirms, then Clint decides the open questions in section 9.

**The ask (Clint, 2026-12-07, through #405):** today the Teams connector only replies. Some situations will need the agent to start a conversation; which ones is still to be decided. Before any build, the design has to cover:
- which triggers may start a conversation, and which never may;
- who controls it: the Admin turns it on per User and per agent, and the User can opt out;
- how it works in Teams: installing the app, conversation references, permissions;
- limits: rate caps, quiet hours, no messages to people who aren't paired or allowed, and an audit record of every message the agent starts;
- how it fits the multi-user design (#387, `docs/refactor/MULTI_USER_AGENTS_DESIGN.md`).

**Terms** are the multi-user design's (section 1 there): **Admin** (the governing admin), **User** (a standard user), **Owner** (the owner of an account, or whoever created an agent). An "agent-started message" is one the agent sends without the person having just written to it.

---

## 1. Today

- **Reply only.** The connector answers an inbound Teams activity at the `serviceUrl` and conversation id that activity carried (`TEAMS_CONNECTOR_DESIGN.md` section 4). Outbound goes through the delivery queue with retry and dead-letter, like every connector.
- **A conversation reference is kept per conversation** (`connectors/teams.ts`, `rememberConversation`): tenant id, `serviceUrl` and the conversation id, from the last inbound activity. `sendOutbound` refuses a chat with no stored reference, a reference from another tenant, or a `serviceUrl` outside `allowedServiceUrls`. That's why proactive messages fail today: a conversation the agent hasn't been written to in has no reference.
- **Who can talk to it:** `allowedSenders` (Entra object ids), fail closed. A connector turn runs as the agent that owns the connector, normally an Admin agent (multi-user design, section 6.6).
- **What already decides where a scheduled result goes** (the schedule design calls, provisional): every run's result lands in the Console's notification list; if the Owner has a connector set up, it's also sent to the Owner's own channel; anything to anyone else goes through approval. This design is how "the Owner's own channel" works in Teams.

## 2. How it works

One rule carries most of the safety: **an agent starts a conversation only with its own Owner, in a 1:1 chat, for a reason the Owner set up.** Everything else is either a later phase or never.

The flow, when a trigger fires:
1. The trigger (section 3) names the agent and the reason.
2. The gateway checks, in this order, and stops at the first that fails:
   1. the kill switch is off;
   2. the Admin has turned agent-started messages on for this Owner and this agent;
   3. the Admin allows this trigger type;
   4. the Owner hasn't opted out (for all agents, or this one);
   5. the Owner is paired with a Teams identity (section 5), and a conversation reference exists;
   6. that identity is in `allowedSenders`;
   7. it isn't the Owner's quiet hours (section 6);
   8. the caps aren't used up (section 6).

   Each check that fails has its own audit decision (section 7), so every refusal can be counted. A failure at 7 holds the message to the end of quiet hours. Any other failure means it's not sent: it goes to the Console notification list instead, with the reason.
3. The message goes to the Owner's 1:1 conversation with the bot, through the delivery queue. It opens with the agent's name (section 5, "Many agents, one chat"), because every agent the Owner has shares that one chat.
4. One audit record is written (section 7), and the message is added to that agent's transcript as an agent-started turn. A reply in Teams is routed back to that agent (section 5) and continues the same conversation.

## 3. Triggers

**May start a conversation, once Clint picks them (section 9, Q1).** Each is something the Owner asked for, so the message answers the Owner, not the agent's own initiative:

| | Trigger | Example | Risk |
|---|---|---|---|
| A | A scheduled task the Owner created (#342 schedules) | "Remind me every Monday at 9 to send the status report"; a daily check's result | Low: the Owner approved the schedule |
| B | An approval waiting on the Owner | The agent drafted a reply and needs the Owner's yes before it goes | Low; only a notice, the approval itself stays on the Approvals page or a Teams card (tenant design D5) |
| C | A notice the Owner asked for | "Tell me when the report finishes"; delegated work completing | Low to medium. It fires only on a completion the gateway itself records (a schedule run ending, a delegated task's recorded result), never because the model says the work is done |
| D | A late answer to an earlier request | The agent said it would come back after a long task | Medium: needs a record that the Owner asked in that conversation |
| E | An Admin announcement through an agent | The Admin sends a notice to many Users through their agents | Medium to high: one person messaging many; separate from the Owner rule |
| F | The agent's own initiative | The agent notices a deadline in memory and follows up unasked | High: unasked, and memory can be wrong or planted |

**Never:**
- A message to anyone who isn't the agent's Owner (except E, if Clint chooses it, under its own rules).
- A message caused by text from outside: a chat message, an email, a fetched page or a document can't make the agent message someone. Triggers come only from the gateway's own records (a schedule, an approval, a recorded request), never from the model reading something. This is the prompt-injection wall.
- A message to someone not paired or not in `allowedSenders`.
- A message to a User from another User's agent.
- A group chat or channel the agent wasn't added to; and, in the first phase, any group chat or channel at all.
- A message after the Owner has opted out, or during the Owner's quiet hours (held, not dropped).
- An Admin announcement (E, if Clint chooses it) presented as the agent's own message (Q3).
- Content the Owner hasn't already been able to see in the Console: the message is a notice or a result, never a new channel for something the Console would refuse (data classification gates still apply to what the agent writes).

## 4. Who controls it

- **The Admin**, per User and per agent, in the User policy of the multi-user design (section 5.1 there): `agentStartedMessages: { enabled, triggers: [ "A", "B", ... ] }`. Off by default. The Admin also sets the caps and the default quiet hours (section 6), and has a kill switch that pauses all agent-started messages at once.
- **The User**, in the Console: turn agent-started messages off (for all their agents, or one agent), and set their own quiet hours within the Admin's bounds.
- **"stop" in Teams.** A User can always stop it from where it arrived. A message whose whole text is `stop` (trimmed, any case, nothing else in it) turns off agent-started messages from the agent that sent the most recent one, at once, and the bot confirms in one line with a link to the Console setting. It's an exact command so that a sentence like "stop the backup job" still reaches the agent as an ordinary request. `stop all` turns them off for every one of the User's agents. Turning them back on is done in the Console only, so a stray message can't re-enable them.
- **The Owner's trigger.** Each trigger the Owner sets up (a schedule, "tell me when") carries its own "send it to me in Teams" choice, on by default when everything above allows it. So the Owner sees, at the moment they ask, where the answer will go.

## 5. How it works in Teams

**The 1:1 conversation.** Sending to a person who hasn't written to the bot needs a 1:1 conversation with the bot, which needs the app installed for that person (personal scope). Two ways:
1. **The Teams admin pre-installs the app** with an app setup policy in the Teams admin center. No extra permission for MindStone. **Recommended for the first phase.**
2. **MindStone installs it** through Microsoft Graph (`POST /users/{id}/teamwork/installedApps`), which needs the application permission `TeamsAppInstallation.ReadWriteSelfForUser.All` with admin consent. Later phase, and only if Clint wants MindStone to install for people itself.

**Creating or finding the conversation.** With the app installed:
- If the person has written to the bot, the stored reference for that 1:1 conversation is used.
- If not, the bot creates the 1:1 conversation through the Bot Connector (`POST {serviceUrl}/v3/conversations`, the person's Entra object id as the member, the tenant id, the bot as itself).
- The reference is stored keyed by the person's Entra object id as well as the conversation id, so the agent can find "the Owner's 1:1 chat" without an inbound message.

**Where the `serviceUrl` comes from for the first conversation.** The Bot Connector needs a `serviceUrl` before the bot can create a conversation, and a person who has never written to the bot hasn't supplied one. In order of preference:
1. **The install event.** When the Teams admin pre-installs the app for a person, Teams sends the bot an `installationUpdate` activity (and a `conversationUpdate` with the bot as the member added) for that person's personal scope. It carries the `serviceUrl` and the new 1:1 conversation id. The connector stores them as that person's reference, so with pre-install (option 1) the reference usually exists before any trigger fires.
2. **Any earlier activity from the same tenant.** The `serviceUrl` is per tenant and region, not per person, so one stored from another person's activity in the same tenant serves.
3. **Neither:** the trigger isn't sent; it goes to the Console notification list with the decision `refused_no_teams_reference`, and the Admin sees an "install not seen yet" note on the connector page. MindStone doesn't guess a regional endpoint.

Whatever its source, the `serviceUrl` must pass `allowedServiceUrls`, as replies already do. Build checks the install activities against Microsoft's current documentation and the live tenant leg.

**Many agents, one chat.** A User can have many agents (#391), but the Teams app is one bot, so all of a User's agents share one 1:1 chat with it. So:
- **Every agent-started message names its agent** in its first line ("**Research assistant:** the weekly report is ready"), sent as a small Adaptive Card with the agent's name and avatar where Teams allows it, plain text with the name otherwise.
- **A reply goes back to the right agent.** The connector records which agent sent each outbound activity (by activity id). An inbound message is routed, in this order: (a) a reply quoting an agent's message (Teams carries the quoted message's id) goes to that agent; (b) a message naming an agent at the start ("Research assistant: thanks, send it to Dana") goes to that agent; (c) otherwise the agent that sent the most recent agent-started message, if it was within a reply window (illustrative: 30 minutes; Clint picks, section 9 Q7); (d) otherwise the User's default agent. The agent that answers always names itself, so a misroute is visible at once.
- **Dependency.** Today a connector turn runs as the agent that owns the connector, normally an Admin agent (multi-user design, section 6.6). Routing a Teams reply to the User's *own* agent needs the per-User agents of #391 and a verified mapping from the Teams sender to the Console User (the pairing below; the Console side of that identity is #394). Phase 1 can't ship before those. Until then, the replies to an agent-started message would land in the Admin's agent, which breaks "Admins never read Users' chats".

**Pairing a Teams identity with a MindStone Owner** (fits #387). A pairing decides who receives an agent's messages, so a wrong pairing sends one User's agent results to someone else. It's built so that the person in Teams can't complete it alone.
- **With Entra sign-in** (the sign-in provider of the multi-user design, section 6), **preferred whenever it's on**: the Console account and the Teams sender share the Entra object id, so the link is automatic and needs no code. When Entra sign-in is on, code pairing is off.
- **Without it, a one-time code with a Console confirmation:**
  1. In the Console, the signed-in User clicks **Link Teams** and gets a short code (8 characters, random, readable). It's shown only on that screen, expires in 10 minutes and is single-use.
  2. The User sends the code to the bot in a 1:1 chat. The code is bound to the install's tenant: one sent from any other tenant is refused. The bot doesn't link anything yet. It replies "Open the Console to confirm this link" and nothing more.
  3. The Console screen that showed the code now shows who sent it: their Teams display name, their UPN (user principal name, the sign-in address) and the tenant name. The User confirms or rejects. Only the confirmation links that Entra object id to that Console User.

  Someone who sees the code over the User's shoulder and sends it first gets nothing: the User sees a stranger's name and UPN, rejects it, and the code is spent. Limits: 5 wrong codes per Teams sender per hour, and 3 codes issued per Console User per hour; the next attempt waits. A rejected or expired code needs a new one.
- **Every link, unlink and refused attempt is audited** (section 7), with the Teams object id, UPN, tenant and Console User, and both the User and the Admin can see the User's current link. The User can unlink in the Console at any time, and the Admin can unlink any User.
- One Teams identity links to one Console User, and one Console User to one Teams identity. Re-linking replaces the old link and notifies both.
- An unpaired person never gets an agent-started message.

**Permissions.** The connector already holds what replies need (the bot's client credentials). The first phase needs nothing more. Graph installation (option 2) and anything that reads Teams through Graph are separate, consented additions.

**Teams' own limits.** The Bot Connector throttles messages per bot and per conversation; the exact figures come from Microsoft's documentation at build time, and a 429 is retried by the delivery queue with backoff. MindStone's own caps (section 6) sit well under them.

## 6. Limits

- **Caps** (Admin-set, with defaults Clint picks; section 9, Q2): per Owner per day across all their agents, per agent per day, and per install per hour. A trigger over its cap goes to the Console notification list with the reason.
- **Quiet hours:** per User, in the User's time zone (from their settings), within the Admin's default. A message due in quiet hours is **held**, not dropped: deferred to the end of the quiet hours. Then it goes through every check in section 2 again, since the Admin may have turned messages off or the Owner may have opted out overnight. It's sent only if it's still current (below). A held message counts toward the cap of the day it's sent, so a held message can still be capped at 08:00. That is recorded as `capped`, linked to the earlier `held_quiet_hours` record.
- **Still current.** Every trigger occurrence carries a `valid_until`, set when it fires:
  - a reminder with a due time (trigger A): the due time plus a grace period (illustrative: 1 hour);
  - an approval waiting (B): while the approval is still pending. Once it's decided or expired, the notice is never sent;
  - a scheduled result or a completion notice (A, C): 24 hours after the event (illustrative). These stay true, but a day-old notice is no longer one;
  - a late answer (D), if chosen: the same 24 hours.

  At the end of quiet hours, a held message past its `valid_until` is not sent. It's recorded as `expired_while_held`, and the Console notification list keeps it. So a reminder that was true at 18:00 is never delivered at 09:00 as if it were current. A held message that is sent says when it was raised ("Held for your quiet hours, raised at 18:04"). Clint picks the grace and the 24 hours with the other defaults (Q2).
- **Held is not capped.** A held message is deferred and re-checked later. A capped one is dropped from Teams for good and lands only in the Console notification list. They're recorded as different decisions, and the Console shows them differently.
- **No repeats:** one message per trigger occurrence; a retry after a failure never sends a second copy.
- **Only paired and allowed:** the recipient must be paired (section 5) and in `allowedSenders`.
- **The kill switch** (section 4) stops everything at once and is audited.

## 7. Audit

Every agent-started message, sent or not, writes one record to `<dataDir>/logs/agent-started.jsonl` (0600):
- time, agent id, Owner key, recipient's Entra object id, trigger type and id (the schedule, approval or request), an occurrence id (shared by every record about the same occurrence, so a hold and its outcome link up), the decision and the delivery result;
- the message's length and an HMAC-SHA256 of its text under a per-install key, never the text itself. A plain hash of a short message ("Report ready") could be reversed by hashing likely messages; the keyed hash can't be checked without the key. The key is generated at install, stored with the gateway's other secrets (0600), and never shown in the Console. It lets support confirm that a given text was the one sent, when the Owner supplies the text.

Pairing events (link requested, confirmed, rejected, expired, unlinked, refused for tenant or rate) write their own records to the same file, without the code itself.

**Decisions.** One value per outcome, one per check in section 2, so every path is countable:

| Decision | When | What happens to the message |
|---|---|---|
| `sent` | every check passed and delivery succeeded | delivered in Teams |
| `refused_kill_switch` | check 1 | notification list |
| `refused_admin_off` | check 2 | notification list |
| `refused_trigger_not_allowed` | check 3 | notification list |
| `refused_opted_out` | check 4 | notification list |
| `refused_not_paired` | check 5, no pairing | notification list |
| `refused_no_teams_reference` | check 5, paired but no conversation reference yet (section 5) | notification list |
| `refused_not_allowed` | check 6, not in `allowedSenders` | notification list |
| `held_quiet_hours` | check 7: deferred, not dropped | re-checked at the end of quiet hours; a second record follows |
| `expired_while_held` | a held message past its `valid_until` | notification list |
| `capped` | check 8: dropped from Teams for good | notification list |
| `duplicate_suppressed` | a retry of an occurrence already sent | nothing new sent |
| `failed` | every check passed, but delivery failed after the queue's retries | notification list, with the delivery error |

**Why the counts matter.** Admins never see message text, so these counts are the only way to answer "why did my agent never message me?". The Admin's view shows them per User and per agent, by decision and trigger type. The `refused_kill_switch`, `refused_admin_off` and `refused_not_allowed` counts also show security controls doing their job. The Owner sees their own records in the Console notification list.

The text is in that agent's transcript, which the Owner can read. Admins see the audit records (who was messaged, when and why) but not the text, matching "Admins never read Users' chats" in the multi-user design (section 4.4 there). The Console's notification list shows the Owner their own records.

## 8. Phases

1. **Owner notices, 1:1 only:** triggers A and B (and C if chosen), the app pre-installed by the Teams admin, pairing by Entra sign-in or a confirmed code, the agent's name on every message and reply routing, caps, quiet hours, opt-out and "stop", the audit, the kill switch. Needs #342 schedules (part b), the #387 Owner model, and #391's per-User agents with the #394 identity, so replies reach the User's own agent.
2. **MindStone installs the app** through Graph, if wanted.
3. **More triggers** (D, E, F) and group chats or channels, each as its own decision.

## 9. Open questions for Clint

Each is a choice, not a default this design assumes.

**Q1. Which situations may start a conversation?** Pick any of:
- A. Scheduled tasks the Owner created.
- B. Approvals waiting on the Owner.
- C. Notices the Owner asked for ("tell me when ...").
- D. Late answers to an earlier request.
- E. Admin announcements through Users' agents.
- F. The agent's own initiative.

A and B carry the least risk, since the Owner set each one up. F carries the most.

**Q2. Default limits.** For example (illustrative numbers): 5 messages per Owner per day, 3 per agent per day, quiet hours 18:00 to 08:00 in the User's time zone. What should the defaults be, and can a User widen their own quiet hours or only narrow them? Also: how long a held message stays current (section 6; illustrative: a reminder's due time plus 1 hour, other notices 24 hours).

**Q3. Admin announcements (E):** in scope at all? If yes, should they go through the Admin's own agent (one sender, clearly the Admin) or through each User's agent?

Whichever you pick, an announcement never arrives as the agent's own message (Aegis). It's marked as an announcement from the named Admin, in its own card style, and the agent never repeats it in its own words or vouches for it. Otherwise a User's trusted agent becomes a phishing channel: a compromised Admin account could speak through every agent at once. That's why the Admin's own agent, as the single sender, is the safer of the two.

**Q4. Pairing without Entra sign-in:** allow the one-time code, or require Entra sign-in for agent-started messages?

**Q5. Installing the app:** is pre-install by the Teams admin enough, or should MindStone be able to install it for a User (the Graph permission, with admin consent)?

**Q6. Group chats and channels:** out for now (recommended), or a first-phase need?

**Q7. Reply window.** When a User replies without quoting or naming an agent, how long after an agent-started message should the reply go to that agent rather than the User's default agent? Illustrative: 30 minutes.

**Q8. US government clouds (GCC High, DoD).** Not settled yet, and it decides whether option 2 in section 5 (the agent creating the 1:1 conversation) is available to federal customers at all: does `POST /v3/conversations` against a GCC High or DoD `serviceUrl` behave as it does in the commercial cloud, and does Microsoft publish the same throttling there? Until that's checked against Microsoft's sovereign-cloud documentation (and, ideally, a government tenant), agent-started messages are commercial-cloud only, and the Console says so (Aegis). The connector itself doesn't support GCC High or DoD yet either (#415 review): they need other token, scope, issuer and signing-key hosts, and a cloud setting that switches all four is on the README's roadmap.

## 10. Testing, when it's built

- Each decision in section 7 has a test that reaches it and checks its audit record: kill switch on, Admin off, trigger type not allowed, opted out, not paired, no conversation reference, not in `allowedSenders`, held, expired while held, capped, duplicate suppressed, failed, and sent. Every refusal lands in the notification list with its reason.
- Held is not capped: a message held overnight and then sent records `held_quiet_hours`, then `sent`, under one occurrence id. One held while the Admin turns messages off overnight records `held_quiet_hours`, then `refused_admin_off`. One that reaches 08:00 over the cap records `held_quiet_hours`, then `capped`.
- Still current: a reminder due at 18:00, held to 08:00, records `expired_while_held` and is never sent. An approval decided overnight is never sent. A completion notice raised at 18:04 is sent at 08:00, saying when it was raised.
- A trigger can't be created from inbound text: a channel message asking the agent to message someone produces no agent-started message.
- A User's agent can't message another User; an unpaired Entra object id is refused.
- Pairing: an expired code, a reused code, a code sent from another tenant and a code past the attempt limit are refused. A code sent by a second Teams user shows that user's name and UPN in the Console, and rejecting it links nothing. No link exists until the Console confirmation. Each case writes its audit record.
- "stop": the exact word turns off the sending agent and confirms; "stop the backup job" reaches the agent as a request; `stop all` turns off every agent; nothing in Teams turns them back on.
- Many agents: each agent-started message names its agent; a quoted reply, a named reply, a reply inside the window and one outside it each reach the agent the rules in section 5 pick; a reply never reaches an Admin agent.
- Trigger C: a model reply saying "done" with no recorded completion sends nothing.
- The audit holds the keyed hash, not a plain one: the same text under two installs gives different values.
- A first conversation with no stored reference and no install event goes to the notification list as `refused_no_teams_reference`; an install event creates the reference.
- Teams: the 1:1 conversation is created against a stub Bot Connector; a 429 is retried without a duplicate; a `serviceUrl` outside the allow-list is refused.
- The live tenant leg (#405 part 2's runbook) gets an agent-started step once part 2 has run.

## References

- #405 (this), #32 (the connector), #391 (per-User agents), #394 (signed forwarded identity), #387 and `docs/refactor/MULTI_USER_AGENTS_DESIGN.md`, #342 (schedules), `docs/operations/TEAMS_CONNECTOR_DESIGN.md` (section 4: proactive was post-MVP), `docs/operations/MICROSOFT_TENANT_INTEGRATION_DESIGN.md` (D5: approvals surfaced in Teams), `packages/mindstone-gateway/src/connectors/teams.ts`.
