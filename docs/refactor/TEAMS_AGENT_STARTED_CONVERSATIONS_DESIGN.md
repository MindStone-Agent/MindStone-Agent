# Agent-started conversations in Teams: design (#405 part 3)

**Status:** design only. Nothing here is built. Cairn reviews, then Aegis, then Clint decides the open questions in section 9.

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
2. The gateway checks, in order: the Admin has turned agent-started messages on for this Owner and this agent; the Owner hasn't opted out; the Owner is paired with a Teams identity (section 5); it isn't quiet hours for the Owner; the caps aren't used up (section 6). Any failure: the message isn't sent; it goes to the Console notification list instead (or is held to the end of quiet hours, section 6), and the reason is recorded.
3. The message goes to the Owner's 1:1 conversation with the bot, through the delivery queue.
4. One audit record is written (section 7), and the message is added to that agent's transcript as an agent-started turn, so a reply in Teams continues the same conversation.

## 3. Triggers

**May start a conversation, once Clint picks them (section 9, Q1).** Each is something the Owner asked for, so the message answers the Owner, not the agent's own initiative:

| | Trigger | Example | Risk |
|---|---|---|---|
| A | A scheduled task the Owner created (#342 schedules) | "Remind me every Monday at 9 to send the status report"; a daily check's result | Low: the Owner approved the schedule |
| B | An approval waiting on the Owner | The agent drafted a reply and needs the Owner's yes before it goes | Low; only a notice, the approval itself stays on the Approvals page or a Teams card (tenant design D5) |
| C | A notice the Owner asked for | "Tell me when the report finishes"; delegated work completing | Low to medium: the agent decides when "done" is |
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
- Content the Owner hasn't already been able to see in the Console: the message is a notice or a result, never a new channel for something the Console would refuse (data classification gates still apply to what the agent writes).

## 4. Who controls it

- **The Admin**, per User and per agent, in the User policy of the multi-user design (section 5.1 there): `agentStartedMessages: { enabled, triggers: [ "A", "B", ... ] }`. Off by default. The Admin also sets the caps and the default quiet hours (section 6), and has a kill switch that pauses all agent-started messages at once.
- **The User**, in the Console: turn agent-started messages off (for all their agents, or one agent), and set their own quiet hours within the Admin's bounds. In Teams, replying "stop" to an agent-started message opens the same setting, so a User can always stop it from where it arrived.
- **The Owner's trigger.** Each trigger the Owner sets up (a schedule, "tell me when") carries its own "send it to me in Teams" choice, on by default when everything above allows it. So the Owner sees, at the moment they ask, where the answer will go.

## 5. How it works in Teams

**The 1:1 conversation.** Sending to a person who hasn't written to the bot needs a 1:1 conversation with the bot, which needs the app installed for that person (personal scope). Two ways:
1. **The Teams admin pre-installs the app** with an app setup policy in the Teams admin center. No extra permission for MindStone. **Recommended for the first phase.**
2. **MindStone installs it** through Microsoft Graph (`POST /users/{id}/teamwork/installedApps`), which needs the application permission `TeamsAppInstallation.ReadWriteSelfForUser.All` with admin consent. Later phase, and only if Clint wants MindStone to install for people itself.

**Creating or finding the conversation.** With the app installed:
- If the person has written to the bot, the stored reference for that 1:1 conversation is used.
- If not, the bot creates the 1:1 conversation through the Bot Connector (`POST {serviceUrl}/v3/conversations`, the person's Entra object id as the member, the tenant id, the bot as itself). The `serviceUrl` is the tenant's regional one from an earlier activity, and must pass `allowedServiceUrls`.
- The reference is stored keyed by the person's Entra object id as well as the conversation id, so the agent can find "the Owner's 1:1 chat" without an inbound message.

**Pairing a Teams identity with a MindStone Owner** (fits #387):
- **With Entra sign-in** (the sign-in provider of the multi-user design, section 6): the Console account and the Teams sender share the Entra object id, so the link is automatic.
- **Without it:** the User pairs once. In the Console, **Link Teams** shows a short code; the User sends it to the bot in a 1:1 chat; the bot links that Entra object id to that Console User. Codes expire in 10 minutes and are single-use.
- An unpaired person never gets an agent-started message.

**Permissions.** The connector already holds what replies need (the bot's client credentials). The first phase needs nothing more. Graph installation (option 2) and anything that reads Teams through Graph are separate, consented additions.

**Teams' own limits.** The Bot Connector throttles messages per bot and per conversation; the exact figures come from Microsoft's documentation at build time, and a 429 is retried by the delivery queue with backoff. MindStone's own caps (section 6) sit well under them.

## 6. Limits

- **Caps** (Admin-set, with defaults Clint picks; section 9, Q2): per Owner per day across all their agents, per agent per day, and per install per hour. A trigger over its cap goes to the Console notification list with the reason.
- **Quiet hours:** per User, in the User's time zone (from their settings), within the Admin's default. A message due in quiet hours is held to the end of them, then sent if it's still current (a reminder for a time that has passed is sent with "this was due at ..."). Held messages count toward the next day's cap.
- **No repeats:** one message per trigger occurrence; a retry after a failure never sends a second copy.
- **Only paired and allowed:** the recipient must be paired (section 5) and in `allowedSenders`.
- **The kill switch** (section 4) stops everything at once and is audited.

## 7. Audit

Every agent-started message, sent or not, writes one record to `<dataDir>/logs/agent-started.jsonl` (0600):
- time, agent id, Owner key, recipient's Entra object id, trigger type and id (the schedule, approval or request), the decision (`sent`, `held`, `capped`, `opted_out`, `not_paired`, `quiet_hours`, `failed`) and the delivery result;
- the message's length and a hash of its text, never the text itself.

The text is in that agent's transcript, which the Owner can read. Admins see the audit records (who was messaged, when and why) but not the text, matching "Admins never read Users' chats" in the multi-user design (section 4.4 there). The Console's notification list shows the Owner their own records.

## 8. Phases

1. **Owner notices, 1:1 only:** triggers A and B (and C if chosen), the app pre-installed by the Teams admin, pairing by Entra sign-in or code, caps, quiet hours, opt-out, the audit, the kill switch. Needs #342 schedules (part b) and the #387 Owner model.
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

**Q2. Default limits.** For example (illustrative numbers): 5 messages per Owner per day, 3 per agent per day, quiet hours 18:00 to 08:00 in the User's time zone. What should the defaults be, and can a User widen their own quiet hours or only narrow them?

**Q3. Admin announcements (E):** in scope at all? If yes, should they go through the Admin's own agent (one sender, clearly the Admin) or through each User's agent?

**Q4. Pairing without Entra sign-in:** allow the one-time code, or require Entra sign-in for agent-started messages?

**Q5. Installing the app:** is pre-install by the Teams admin enough, or should MindStone be able to install it for a User (the Graph permission, with admin consent)?

**Q6. Group chats and channels:** out for now (recommended), or a first-phase need?

## 10. Testing, when it's built

- Each refusal path: Admin off, trigger type not allowed, Owner opted out, not paired, not allowed, quiet hours (held, then sent), cap reached, kill switch on. Each goes to the notification list with its reason, and writes its audit record.
- A trigger can't be created from inbound text: a channel message asking the agent to message someone produces no agent-started message.
- A User's agent can't message another User; an unpaired Entra object id is refused.
- Pairing: an expired code, a reused code and a code for another User are refused.
- Teams: the 1:1 conversation is created against a stub Bot Connector; a 429 is retried without a duplicate; a `serviceUrl` outside the allow-list is refused.
- The live tenant leg (#405 part 2's runbook) gets an agent-started step once part 2 has run.

## References

- #405 (this), #32 (the connector), #387 and `docs/refactor/MULTI_USER_AGENTS_DESIGN.md`, #342 (schedules), `docs/operations/TEAMS_CONNECTOR_DESIGN.md` (section 4: proactive was post-MVP), `docs/operations/MICROSOFT_TENANT_INTEGRATION_DESIGN.md` (D5: approvals surfaced in Teams), `packages/mindstone-gateway/src/connectors/teams.ts`.
