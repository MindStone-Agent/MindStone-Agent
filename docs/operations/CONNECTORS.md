# Channel connector framework (v1)

Issue #16: the shared contract every production channel connector (Telegram,
Slack, Discord, email, …) implements, plus the **loopback** reference connector
— the first end-to-end implementation and the template for #17+.

## The contract (`MindStoneConnector`, core `channels/`)

| Ticket requirement | Framework surface |
|---|---|
| Setup wizard | `setup: ConnectorSetupAdapter` (configure/disable; collects REFS + policy, never raw secrets) |
| Credential storage | `tokenEnv` / `tokenFile` REFS in `config.channels.<id>`; `resolveConnectorCredential` (env wins, file fallback, 0600 warning); `maskCredential` for display — raw secrets never enter config or status. Every `…Env` and `…File` setting is set on the gateway host: the admin API refuses a new value (`422`), except the token file the Console stores for a connector (`secrets/telegram-bot.token`, `secrets/slack-bot.token`, `secrets/slack-app.token`, `secrets/discord-bot.token`). The Console's admin proxy refuses the same settings, from the same list (`connectors/endpoints.ts` `CONNECTOR_HOST_ONLY_KEYS`). A connector doesn't start when one of them names one of the gateway's own credentials, when the value it names holds one (`carriesGatewayCredential`: the credential itself inside a longer value such as `Bearer <token>`, or base64-encoded), or when its token (outside email and calendar, which may share one Google credential) is another connector's. |
| API and token addresses | A connector's API and token addresses (`apiBaseUrl`, `baseUrl`, `tokenUrl`, `openIdMetadataUrl`) and its `…Env` and `…File` settings are set on the gateway host (`CONNECTOR_HOST_ONLY_KEYS` in `connectors/endpoints.ts`), as is the loopback connector's `spoolDir`. The Microsoft Teams card's **Service URLs** list (`allowedServiceUrls`) isn't one of them: the card still saves it. `apiBaseUrl` (and `tokenUrl` for email and calendar) may only be the service's own: `https://api.telegram.org`, `https://slack.com/api`, `https://discord.com/api/v10`, `https://gmail.googleapis.com`, `https://www.googleapis.com`, `https://oauth2.googleapis.com/token`. A local stub stands in only when the gateway's environment sets `MINDSTONE_CONNECTOR_ALLOW_STUB=1` (the smokes do). These, Synapse's `baseUrl` and the loopback connector's `spoolDir` are set on the gateway host: the admin API refuses any new value (`422`). Microsoft Teams' `tokenUrl` and `openIdMetadataUrl` are set on the gateway host too, and its stored secret (`secrets/teams-app.secret`) is the one value an admin write may give its token file. Slack also accepts GovSlack's `https://slack-gov.com/api`. Another host (a self-hosted Telegram Bot API server, for example) is allowed only through `MINDSTONE_CONNECTOR_EXTRA_HOSTS` in the gateway's own environment: entries separated by spaces or commas, each `<connector>=<url>` (its `apiBaseUrl`) or `<connector>.<field>=<url>` (nothing more after the field); https only (http only on a loopback address), no credentials, query or fragment. The gateway logs the extra endpoints it allows, and each entry it ignores by place and reason. It can't be set in the config file, the admin API or the Console. |
| Allowlist/pairing | `allowedSenders` / `allowedChats` / `pairedSenders`; `evaluateConnectorAccess` **fails closed** (no policy ⇒ deny; no senderId ⇒ deny) |
| Inbound listener | `startInbound(ctx, onMessage) → handle.stop()`; normalized `ConnectorInboundMessage` |
| Outbound send | `sendOutbound(ctx, message)` — called by the delivery-queue worker; throw to retry |
| Thread/session mapping | `connectorSessionKey` → standard session discipline: `single` collapses the owner's direct messages to the canonical session, `per_surface` keys by connector/chat/chatType and prefers `threadId`. Every other turn (group, channel, thread, missing chat type, unverified sender) gets its own per-surface key in either mode (#61). In a channel or thread, an owner turn (`ownerChannels`) and a tool sender's turn each get their own lane (`<chatType>-owner`, `<chatType>-tools` in the key), so a plain turn never resumes a Pi session holding what a tool turn read |
| Owner trust boundary | `isOwnerDirectMessage`: the owner is a `direct` message from one of `channels.<id>.ownerSenders` (exact ids; `*` and domain rules never count), sent by a sender the connector could vouch for (`senderVerified !== false`). Being allowed to talk to the agent (`allowedSenders`, pairing, domains) is not being the owner. Every other turn routes with no Ranked Recall, no `USER.md`, no memory index, no handoff replay, only the invariants marked `invariant_audience: all`, and in `pi-session` mode none of the owner's Pi extensions, skills, context files or built-in tools. `IDENTITY.md` still applies. With no `ownerSenders`, nobody is the owner and `mindstone doctor` warns (#61). Opt-in per channel: `channels.<id>.ownerChannels` (default empty) makes the owner's turns in the listed channels and their threads owner turns too (`isConnectorOwnerTurn`), for audience only: they keep their own session key. Every member of those channels sees the replies, so list only private channels whose members are all trusted. Tools are a separate setting: `channels.<id>.toolSenders` (default empty) gives a verified listed sender's turns the built-in tools in `routing.pi.gatewayBuiltinTools` (never the terminal's `routing.pi.builtinTools`, #49) and the skills (`isConnectorToolSender`, `toolsAllowed` on the route), only in `channels.<id>.toolChannels` when that is set (default empty: every channel). The turn stays non-owner: no owner context is put in the prompt and no Pi extensions load, but the tools run unsandboxed as the gateway user and can read anything it can (`USER.md`, memory, transcripts, tokens, mounted CLI logins), so list only trusted people and use `toolChannels` to keep tools out of channels with outside members. On a turn with tools (owner or tool sender), a connector's earlier-messages context quotes only trusted senders (`trustConnectorContextForToolTurn`: toolSenders, the owner in an owner channel, and only those own posts the connector marks `trustedSelf` because a turn with tools wrote them; Synapse keeps their ids on disk, and the Gateway marks such replies `metadata.toolTurn`); others become one fixed omitted line, the agent's plain-turn replies included (a plain turn can be asked to echo anything) |
| Source metadata | `connectorTranscriptSource` → `substrate: connector:<id>`, channel/chatType/sender on every transcript entry |
| Mention/trigger behavior | `shouldTriggerConnectorReply`: DMs always; group/channel, and a message with no chat type, need a mention or `triggerPrefix` (which strips) unless `respondWithoutMention` |
| Delivery queue | `ConnectorDeliveryQueue` — persistent per-connector JSON queue, retry to `maxAttempts` then dead-letter with the error kept; survives Gateway restarts. Every change is a read-change-write under a lock file (stale after 2 s), so enqueues from the CLI and the Gateway never overwrite each other. One drain per queue runs at a time within a process; a drain asked for mid-drain runs one more pass. Delivery is at-least-once: a crash between a successful send and recording it re-sends on the next drain. A failed send backs off exponentially (2 s, doubling) and dead-letters on its 8th failure, about 4.2 minutes after the first: an outage longer than that dead-letters the reply for good, and nothing re-sends dead letters (the 5 min cap on a single wait is not reached at 8 attempts). An unreadable or corrupt queue file is never read as empty: reads report it (`mindstone status` shows the queue as UNREADABLE, and the Gateway logs it), and a write under the lock moves a corrupt file aside as `queue.json.corrupt-<time>` and throws, so the next write starts a new queue. A reply the queue refuses is retried in the Gateway for about 13 minutes (1 s, 5 s, 30 s, 2 min, 10 min), each failure logged; a restart meanwhile, or running out of retries, loses it and logs that. A send that hangs times out after 60 s; it isn't sent again while it may still be running, and if it later succeeds the entry counts as delivered. A send still running 15 minutes after it timed out is dead-lettered (its error says it may or may not have been delivered) and logged, and is not retried; a success after that is still recorded. A late success that can't be written is retried for about 90 s; failing that, the gateway does not send the entry again while it runs and logs it, and a restart sends it again. A drain still waits up to 60 s for each hung message (#91). Delivered entries beyond 500 are pruned, except entries that send an approved action, which keep their approval id and, past the newest 500, lose their message text (#63, #77) |
| Send policy / approvals (#21) | `defaultSendPolicy: "approval_required"` on the contract diverts routed replies into the durable `ApprovalStore` (ProposedAction) instead of the queue; `mindstone approvals approve` records the decision and then enqueues (a locked queue undoes the approval, so the action is pending again; the decision is written under the approvals file's own lock (#76) and read again under the queue's lock just before the send is queued, as a backstop: a record edited by hand or unreadable at that moment queues nothing, and the approve says so (#91); an approval records whether its queue entry was written; if an approve is killed in between, approving again queues it, and the check and the write share the queue's lock, so concurrent approves add one entry; approvals from before this was recorded are never re-queued; a second approve while the first is still running is refused; an approve's claim is believed for ten minutes, after which approving again completes it and rejecting undoes it (only if nothing was queued), so a claim left by a renamed host or a reused process id can't block for ever (#91)), `reject` archives (and refuses an action whose send is already queued) — both auditable via `approval_proposed`/`approval_decided` transcript events. Chat connectors stay `auto`; config `sendPolicy` overrides explicitly |
| Action proposals / mutations (#22) | `applyActionProposalDiscipline` runs at BOTH assistant-reply finalization sites (core chat turn + Gateway configured-route): fenced `mindstone-memory-proposal`/`mindstone-calendar-proposal` blocks become pending ProposedActions (kind `connector_mutation` for mutations) and are stripped from the visible reply. On an owner turn that records one, the reply (stored and sent) ends with `(Waiting for your approval: open Approvals in the MindStone Console.)`, and the line is posted even for a reply that was only a proposal block, except on connectors whose sends wait for approval (`approval_required`, email's default), which add no line: there a proposal-only reply posts nothing and makes no send card. A non-owner turn gets no such line (#298). Approve enqueues the typed payload onto the target connector's queue; its `sendOutbound` applies it with apply-time fail-closed validation |
| Status/doctor/TUI visibility | per-connector `status.json` (state/lastError/inbound/denied counts) written by the Gateway runtime, read anywhere; `getConnectorVisibilityStatuses` consolidates credential-presence (masked) + runtime + queue depth into `mindstone status [--json]` and the `connectors.catalog` doctor check |
| Inbound HTTP (#32) | `ctx.registerHttpRoute({ method, path, maxBodyBytes, precheck?, handle })` adds one exact-path route under `/api/` to the Gateway's HTTP server for a platform that POSTs to you (Teams `/api/messages`). It is served **before** Gateway auth (the connector must authenticate every request itself), exists only while the connector runs, and is removed when it stops or fails to start; any path outside `/api/` is refused, so no connector route can shadow a Gateway route. `precheck` sees only the headers and can refuse before the body is read. `ctx.recordRejected(reason)` counts a refused request as `rejectedCount` in the runtime status, with the latest fixed reason label as `lastRejectReason` (never `lastError`) |
| Tests/smokes | `npm run smoke:connector`, `npm run smoke:connector-queue`, `npm run smoke:channel-trust`; the endpoint and credential startup rules by `npm run smoke:connector-endpoints`, with `npm run smoke:connector-endpoints-mutation` |

## Gateway connector runtime

The Gateway starts every configured+enabled connector at boot
(`config.channels.<id>` present, `enabled !== false`). Inbound pipeline:

```text
inbound message
→ allowlist/pairing (deny ⇒ counted, dropped — fail closed)
→ trigger policy (no-reply messages still land in the transcript)
→ session key + source metadata → user transcript entry
→ standard configured route (same path as chat/gateway surfaces)
→ successful, non-empty reply enqueued on the connector's delivery queue → sendOutbound (retry/dead-letter)
   (a failed run posts nothing: the error stays in the transcript as routing_failed)
```

**Failure isolation:** a connector with no registered implementation, an
unresolvable credential ref, a throwing `startInbound`, or a failing inbound
handler writes its error into `connectors/<id>/status.json` — the Gateway HTTP
surface stays up regardless (smoke-proven: `/health` 200 with broken
connectors configured; doctor reports `connectors.catalog` as a warn).

### Start retries (#486)

A connector that cannot start at boot used to stay down until the next
restart, so a token request that failed while the network or the identity
provider was briefly unreachable (seen with Microsoft Teams, Telegram and
email) took the connector out until someone restarted the gateway. The
start is now retried when the failure is transient, and only then
(`packages/mindstone-gateway/src/connectors/start-retry.ts`):

| Start failure | Verdict |
| --- | --- |
| Network error (`ECONNREFUSED`, `ENOTFOUND`, `EAI_AGAIN`, `ETIMEDOUT`, `ECONNRESET`, …, or a `fetch failed` whose cause is one), an abort or a timeout | retried |
| A WebSocket the platform refused or never opened in time (Slack Socket Mode, the Discord gateway) | retried |
| HTTP 5xx, 429, 408 | retried |
| HTTP 401/403 and any other 4xx (`invalid_client`, bad token, forbidden) | **not** retried |
| A TLS code this gateway won't accept (`CERT_*`, `SELF_SIGNED_CERT_IN_CHAIN`, `UNABLE_TO_VERIFY_LEAF_SIGNATURE`, `ERR_TLS_*`, `ERR_SSL_*`) | **not** retried (`config`) |
| A configuration problem (missing/unresolved secret, bad setting, refused host) | **not** retried |
| Anything else | **not** retried |

The verdict is read from facts the error carries (the status of the
connector's typed `ConnectorHttpError`, its `ConnectorConfigError`, the code
on a failed fetch's `cause`), never from the message text, so a provider
wording its 401 as "timed out" is still not retried. A fetch `TypeError` is
not by itself a network gap: undici throws it for a self-signed certificate, a
redirect the request refused and an invalid URL too, and retrying those every
5 minutes fixes nothing, so only a listed code (or a named abort/timeout)
counts, and the TLS certificate codes above are a configuration verdict. That
includes `CERT_HAS_EXPIRED` and `CERT_NOT_YET_VALID`, which are read the same
way on purpose: another attempt meets the same certificate, and a "not yet
valid" one usually means the gateway host's own clock is wrong (a host with no
real-time clock, before NTP syncs), which is worth seeing in the status rather
than hiding behind a retry loop. Such a start is not retried: restart the
gateway once the clock is right. Slack
and Discord start over a WebSocket rather than HTTP, so there is no status to
read: their socket helper throws `ConnectorTransientError`, which is retried.
That matters because their REST calls can answer (the token is good) while the
gateway socket is briefly refused, and a start left `unclassified` would be the
same "down until the next restart" this section is about. A failed socket
start tears its socket down: it sets its `stopped` flag, clears the reconnect
timer it armed and closes the socket, and the fail-timer branch (a socket that
never opens) closes it before it throws. So a failed start leaves no reconnect
loop to open a second session beside the gateway's retry. A provider that
answers `200` but with no usable payload (no Socket
Mode URL, no `/gateway/bot` URL, no `access_token`) is still not retried: the
connection worked and the answer is the problem.

Waits after the 1st, 2nd, 3rd and later failed attempts are 5 s, 15 s, 1 min,
then every 5 min (the last wait repeats). While a connector waits, its status
is `state: "retrying"` with `retryAttempt` and `nextRetryAt` (ISO) and the
latest reason in `lastError`; when an attempt succeeds it becomes `running`
and the log says `started after N failed attempt(s)`. `doctor` and
`mindstone status` show a retrying connector as retrying (a warn/note with
the next retry time), never as a failure. A failure that is not retried stays
`state: "error"` with its reason and says no retry is coming, `… (not retried:
config)`, so the status file alone tells the two apart. The reason also carries
what a failed fetch only says on its cause: `fetch failed` alone names neither
the code nor the certificate, so the status and the log read `fetch failed:
DEPTH_ZERO_SELF_SIGNED_CERT self-signed certificate`.

Nothing waits on a retry: the retry is a single unref'd timer, so the
Gateway's start, `/health`, and every other connector come up at once, and a
retry never holds the process open. Every reason written to the log or the
status file goes through `redactConnectorText`, so a provider echoing the
credential back cannot store it.

The log and the status file keep at most 300 characters of a reason, and
redaction is applied before that cut, never after: `redactConnectorText`
replaces whole credentials, so a cap applied first would keep whatever part of
one happened to cross the cut. The text that is written is therefore the
redacted text, capped, and nothing of a credential survives either the log line
or `lastError`.

A retry fires with nobody awaiting it, so it must not throw: a status write
that fails there (a full or read-only runtime directory, hours into a retry
loop) is reported on stderr as `connector <id>: could not record its status (…)`
and the retry is scheduled anyway, rather than becoming an unhandled rejection
that would take down the whole gateway, or leaving the connector `retrying`
with no timer, stuck until the next restart. The same write failing at boot
doesn't make a connector that is already running look like a failed one.

Pending retries are canceled by `stopConfiguredConnectors` (gateway
shutdown, and so a restart, which is how a new setting or `enabled: false` takes
effect): the connector's status becomes `stopped` and keeps no
`retryAttempt`/`nextRetryAt`. Saving a setting cancels it too: an admin
`PATCH /admin/config` that touches `channels.<id>` (turning the connector off,
say) clears the retry as it writes, and a config edited on the gateway host is
caught by the retry's own re-read when it fires, which compares the connector's
section with the one the retry was armed with. Either way the status becomes
`stopped`, so a connector that was waiting does not come up with settings that
were already replaced, and `lastError` says which case it was:

- a connector the current settings no longer configure, or that they disable,
  reads `turned off while a start retry was waiting or under way`, and
  promises no return;
- a connector that is still configured and enabled, given other settings,
  reads `settings changed while a start retry was waiting or under way; it
  starts again when the gateway restarts with the new settings`.

The same holds for a retry that was already under
way: the timer's own re-read cannot cover an attempt that has fired and is
awaiting the connector, so the attempt checks the settings again when its start
returns and stands down the same way, `stopped` with that message and no
session. Turning a connector off therefore takes effect for an attempt in
flight, not only for one still waiting.

A start is an await, so a stop can land while a connector is mid-start and has
no handle to take down yet. The boot counts its generation into every attempt:
the attempt checks it when the connector's own start returns, and on a stop (or
another boot) since then it stops the handle it just got, takes down the
routes it registered and returns without registering the connector, its drain
timer or a `running` status. The stop writes `stopped` for each attempt under
way, so a connector whose start the stop cut off neither stays `retrying` nor
turns up `running` and polling behind a stopped gateway. A retry a previous
boot armed is dropped the same way, by its own timer's generation check, so
starting twice in one process leaves one session.

Two more checks cover the start that got furthest, where a connector registers
its HTTP route and then returns. The registration itself is refused once a stop
or a new boot has happened (`connector <id>: start superseded by a stop or a new
boot`), so a start cut off this way registers nothing: it cannot take
`/api/messages` from the boot that owns it, which before this turned into
`already served`, an unclassified failure the live boot never retried, leaving
Teams up but unreachable. And the routes such a start takes down are only the
ones it registered itself, so a path a later boot has claimed since stays
served.

Every connector that starts through
`startConfiguredConnectors` (Telegram, Slack, Discord, email, calendar,
Microsoft Teams, loopback, and any connector added later) gets this
behavior; Synapse is the exception, since its own poll loop already
reconnects.

Back-off is checked by `npm run smoke:connector-start-retry` (stub Telegram and
Teams: a 503/429/408 start failure comes up without a restart, a 401/403/
`invalid_client` is tried exactly once, a retrying connector blocks nothing,
a stop cancels the wait, doctor/status show retrying, and a status write that
fails when a retry fires is reported without killing the gateway or stalling
the loop). The same smoke
runs Slack, Discord, email and calendar's own start paths in process, with
`fetch` and `WebSocket` replaced, so the rule is checked where it is hardest
(a refused socket, an OAuth token endpoint that fails, an `invalid_grant`)
without binding a port; there a socket that fails fires `error` then `close`, as
a real one does, and the leg checks that no second socket appears on its own and
that exactly one is open after the retry. It also holds the stub's `getMe`
across a stop (no poll after the stop, in one process, a restart included),
checks that the stop cancels the timer it armed, that a retry armed by an
earlier boot stands down, that saving `enabled: false` through `/admin/config`
and a hand edit both leave the connector stopped with the settings reason, that
a missing secret fails fast as `not retried: config`, and that the retry path's
log line is redacted like the rest. The later legs check the cuts the first
round missed: a retry already in flight when the connector is turned off comes
up stopped and never polls; a Teams start a stop and start cut off registers
nothing, so one session is live and `/api/messages` stays with the boot that
owns it; a start whose route path comes from its settings takes down its own
path only; a cut-off start that then fails leaves the live boot's status, timer
and log alone; and a certificate failure carries its cause's code and `not
retried` into both the status file and `mindstone doctor`. The schedule can be
shortened for tests only, with `MINDSTONE_CONNECTOR_START_RETRY_MS`
(comma-separated milliseconds, last entry repeating); the defaults above apply
when it is unset, and so does anything that is not a list of whole
milliseconds from 100 to 600000 (a fraction, `0`, a stray entry), since a
value like that would otherwise retry about every millisecond or never.

## Loopback reference connector

Transport is a local file spool — no network, no external service — so the
entire contract is exercisable deterministically:

```text
<dataDir>/connectors/loopback/inbox.jsonl   # append ConnectorInboundMessage JSON lines
<dataDir>/connectors/loopback/outbox.jsonl  # replies appear here via the delivery queue
```

```jsonc
// config.channels.loopback
{ "enabled": true, "allowedSenders": ["owner"], "triggerPrefix": "!ms", "pollMs": 100 }
```

Production connectors replace the spool with their native transport and keep
everything else.

## Claim status

Implemented + smoke-tested (`npm run smoke:connector`, 2026-07-02): contract
units (credential env/file/masking/0600-warning, fail-closed access matrix,
trigger matrix incl. prefix stripping, single/per-thread session mapping,
queue retry + dead-letter), the loopback connector end-to-end through a
running Gateway (inbound spool → allowlist denial counted → trigger gating →
connector source metadata in the transcript → mock-routed reply in the outbox
with `inReplyToMessageId` correlation), and failure visibility (no-impl and
credential-unresolved connectors error in status/doctor while `/health` stays
200). No live external-service claims — those are per-connector issues
(#17–#22) with live legs in `LIVE_UAT_RUNBOOK.md`. Start retries (#486) are
smoke-tested non-live too (`npm run smoke:connector-start-retry`, 2026-12-12,
stub Telegram and Teams, plus Slack, Discord, email and calendar's start
paths in process): see *Start retries* above.

## Microsoft Teams (#32)

Implemented and smoke-tested non-live (`npm run smoke:teams`): the Activity-protocol connector from
`TEAMS_CONNECTOR_DESIGN.md` (stages I1 + I2). It is the first connector that needs a **public
HTTPS endpoint**: the Azure Bot Service POSTs activities to the Gateway's `/api/messages`, which a
reverse proxy must expose. At the proxy:

- expose that one path only (the rest of the Gateway stays private);
- rate-limit it (it is reachable by anyone on the internet, and every request costs a token check);
- never log the `Authorization` header (it carries a live Bot Connector token) or request bodies (they carry message text).

Every request needs a valid Bot Connector JWT; the tenant must be the
configured one and the serviceUrl on `allowedServiceUrls`; refusals are counted as
`rejectedCount`. Replies go through the delivery queue to the serviceUrl remembered for the
conversation. Reply-only: no proactive first contact. While a turn the bot answers runs, the connector sends a
typing indicator (not in a channel) and, past `stillWorkingAfterSeconds`, one "still working" line (#784), each sent
directly, never through the queue (see TEAMS_SETUP.md, "Using it in Teams"). A text file sent in a 1:1 chat
(#785) is downloaded from its SharePoint address (with a certificate, with an app-only file token for that host,
sent only to it, #837) (connectors/teams-files.ts: the address checked, redirects
followed with every hop's host checked, 1 MiB, text types, strict UTF-8) and put in front of the message as the
Console does; a file that can't be read refuses the turn with a fixed line. An image pasted into a Teams message in
any chat goes to the turn as a Console chat image does (turn-images.ts: read by the model, described by the vision model,
or noted), downloaded with the Bot Framework token only from under the message's own service address
(connectors/teams-files.ts `fetchTeamsImage`, the same download path as files); one sent inside the message (a `data:`
address) is read by turn-images.ts's reader, never fetched, in the same 4-image count.

```jsonc
// config.channels.teams
{
  "enabled": true,
  "appIdEnv": "MINDSTONE_TEAMS_APP_ID",        // Entra app (client) id
  "tokenEnv": "MINDSTONE_TEAMS_APP_PASSWORD",  // client secret (or tokenFile)
  "tenantIdEnv": "MINDSTONE_TEAMS_TENANT_ID",  // directory (tenant) GUID; required
  "allowedSenders": ["<Entra object id>"]      // lower-case GUIDs; empty = nobody
  // optional: "allowedServiceUrls": ["https://smba.trafficmanager.net/"]
  // optional: "stillWorkingAfterSeconds": 30                    // whole seconds, 10 to 3600 (#784)
}
```

The app id and tenant id are identifiers, not secrets, so they can also be plain values (#405):
`"appId": "<GUID>"` and `"tenantId": "<GUID>"`, which is what the Console saves, with the client
secret stored through `POST /admin/secrets` and referenced as `tokenFile`. Set each one either way,
not both: the connector refuses to start when both are set. The Console's setup (Settings >
Microsoft Teams, or the connector step) and the Microsoft side are in
[TEAMS_SETUP.md](TEAMS_SETUP.md). A Console save of `channels.teams` is checked when it is written
(`PATCH /admin/config/channels`) the way the connector reads it: GUIDs, lower-case object ids with no
`*` (in `allowedSenders`, `ownerSenders`, `toolSenders` and `pairedSenders`), the app id, tenant id and
client secret present, and `allowedServiceUrls` entries that are https on a documented Teams Bot
Connector host (public, GCC; GCC High and DoD are not supported yet). A problem in a field the save
changes is refused (`422`) while the connector is on, and the rest come back as `warnings`.
`tokenEnv`, `tokenFile` (except `secrets/teams-app.secret`), the id refs (`appIdEnv`, `appIdFile`, `tenantIdEnv`, `tenantIdFile`) and `openIdMetadataUrl` are set on the
gateway host only. So is `tokenUrl`: the admin API refuses any new value (`422`; `tokenUrl` is in
`CONNECTOR_HOST_ONLY_KEYS.settingKeys` in `connectors/endpoints.ts`, applied to every connector by
`connectorWriteProblems`), and set on the host it may only be the tenant's
Entra token endpoint (`teamsTokenUrlProblem`, checked at Test and at startup); a local stub stands
in for Microsoft only with `MINDSTONE_TEAMS_ALLOW_STUB=1` in the gateway's environment
([TEAMS_SETUP.md](TEAMS_SETUP.md#settings-that-stay-on-the-gateway-host)). `POST
/admin/connectors/teams/test` runs the connector's own check, a client-credentials token request to
the tenant's Entra endpoint, every time (never a cached token), at most 5 a minute (`npm run
smoke:teams-admin`, `npm run smoke:teams-secret-refs`).

`ownerChannels` names one Teams thread, not a whole channel: a channel conversation id carries
`;messageid=<root post>`. A refused sender is dropped and counted (`deniedCount`) with no reply and
no audit entry, as for every connector. The Agents Playground leg (I3) is dropped (the design's §7
says why); the live tenant leg (L1) is pending. The design's §9 lists the deviations and the L1
checklist.
