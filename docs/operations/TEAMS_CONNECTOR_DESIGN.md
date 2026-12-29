# Microsoft Teams connector — design and MVP path (#20)

Status: **I1 + I2 IMPLEMENTED, smoke-tested non-live (#32); I3 (Agents Playground) DROPPED
(see §7); L1 (live tenant) PENDING.** The connector is `packages/mindstone-gateway/src/connectors/teams.ts`,
the stub Bot Connector is `scripts/stub-teams-server.mjs`, and the smoke is `npm run smoke:teams`.
The catalog lists `teams` as `available`. Claim level per the taxonomy: **smoke-tested**; no live
Teams claim until the L1 leg runs. Where the implementation departs from this design, §9 says how
and why.

Companion docs: `CONNECTORS.md` (the #16 framework this design targets),
`LIVE_UAT_RUNBOOK.md` (where the live leg will go when implementation ships).

---

## 0. Why Teams is different from Telegram/Slack/Discord

Every connector shipped so far is **outbound-initiated**: Telegram long-polls the Bot API,
Slack opens a Socket Mode WebSocket, Discord opens a Gateway WebSocket. None of them needs
an inbound network path — the Gateway can sit behind NAT on a home LAN and everything works.

Teams does not offer an equivalent. There is **no long-poll and no socket mode** for Teams
bots. Inbound messages are delivered by the Azure Bot Service connector as **HTTPS POSTs to
a public messaging endpoint you host** (`POST /api/messages` by convention). This is the
single biggest deploy-shape change the Teams connector introduces, and most of the design
below is about containing it.

A second difference: the platform landscape moved under us in 2025. The **Bot Framework SDK
is archived/deprecated**; its successor is the **Microsoft 365 Agents SDK**, and TeamsFx /
Teams Toolkit became the **Microsoft 365 Agents Toolkit**. The wire protocol (the Activity
protocol, `serviceUrl` replies, Entra-issued JWTs) is unchanged — the deprecation is at the
SDK layer, not the protocol layer. See §1 for what we take a dependency on (spoiler: the
protocol, not the SDK).

---

## 1. Decision: Graph API vs Bot Framework route → **Activity-protocol route**

**Chosen: the bot route (Azure Bot Service + Activity protocol), implemented as raw
protocol handling in the connector — no Bot Framework / Agents SDK dependency.**

### Why not Microsoft Graph

The Graph route (read chat/channel messages via Graph, send via Graph) fails the MVP on
four independent grounds:

1. **Reading messages at scale is a protected/licensed API.** `getAllMessages`-style access
   is gated behind Microsoft approval and the model A/model B payment framework; calls
   against unlicensed users fail with `402 Payment Required`. That is an enterprise
   compliance surface, not a personal-agent surface.
2. **Change notifications require a public webhook anyway** — plus tenant-admin consent for
   the subscription scopes. We would inherit the public-endpoint requirement *and* an
   admin-consent story, and still not get a send path.
3. **Sending as an app via Graph is not a conversational surface.** `POST chatMessage` with
   application permissions is restricted to migration scenarios; interactive sends need
   delegated (user) tokens, which is the wrong identity model for an agent.
4. **Polling Graph for messages** as a webhook-avoidance hack is rate-limited, licensed as
   above, and explicitly not designed for bot-style latency.

The bot route is the path Microsoft designs, documents, and tests for conversational
agents: the bot is an app-registered identity, users @mention it, activities arrive at the
messaging endpoint, replies post back to the `serviceUrl`. RSC/Graph scopes are **not
required** for the basic conversational loop.

### Why raw Activity protocol instead of the Agents SDK

The #16 framework wants connectors to be **pure transport** (`connectors/<id>.ts` maps
platform events ⇄ `ConnectorInbound`/outbound sends; credentials/access/session/queue/
visibility come from the framework). The Agents SDK is a full app-hosting framework —
adapter, middleware pipeline, state management — that duplicates what the framework and the
Gateway already own. Taking it would invert the architecture.

What the connector actually needs from the protocol is small and stable:

- **Inbound:** accept `POST /api/messages`, validate the JWT (§5), map the `message`
  activity to `ConnectorInbound` (sender AAD object id, tenant id, conversation id,
  text with `<at>` mentions stripped, chat type from `conversation.conversationType`).
- **Outbound:** obtain a client-credentials token from Entra
  (`https://api.botframework.com/.default` scope for public cloud, tenant endpoint for
  single-tenant bots), `POST {serviceUrl}/v3/conversations/{conversationId}/activities`
  with the reply activity.

Both legs are plain HTTPS + JSON + one JWKS validation — the same order of complexity as
the Slack Socket Mode envelope handling we already ship. The deprecation churn (Bot
Framework SDK → Agents SDK) is exactly the churn we avoid by sitting on the wire protocol.

**Consequence for the Gateway:** the connector contributes an HTTP route to the Gateway's
existing HTTP server rather than opening an outbound socket. The framework contract
(`startInbound`) already permits this; the connector registers the route on start and
rejects traffic until identify/config validation completes (fail closed, §5).

---

## 2. Decision: tenant/app registration guidance → **single-tenant by default**

The auth/tenant story, start to finish:

1. **Microsoft Entra app registration** (the bot's identity). Recommended: **single-tenant**
   (`SingleTenant` app type). MindStone is a self-hosted personal/team agent; a
   single-tenant registration means tokens are issued and validated against *your* tenant's
   authority only, and the bot is not installable anywhere else. Multi-tenant is the
   enterprise/ISV shape and is explicitly out of MVP scope.
2. **Client credential**: client secret (MVP) or certificate (post-MVP hardening note).
   Stored **only as refs** per the #16 credential rules — `channels.teams.appIdEnv` /
   `appPasswordEnv` (or `*File` variants), `tenantIdEnv` optional-but-recommended for
   single-tenant. Raw values never appear in config, logs, transcripts, queue files, or
   status output.
3. **Azure Bot resource** (Azure Bot Service registration) pointing its messaging endpoint
   at the Gateway's public HTTPS URL for `POST /api/messages`, with the **Teams channel**
   enabled on the resource.
4. **Teams app package** (manifest + icons, generated once) uploaded to the tenant — via
   admin center or sideloading where permitted. The manifest binds the bot id to personal /
   team / group-chat scopes.
5. **Public HTTPS endpoint** for the messaging endpoint. Options, in MindStone deploy
   vocabulary: a reverse proxy (Caddy) on a public box in front of the Gateway; a dev
   tunnel for development; or hosting the Gateway itself on a public host. This is the
   deploy-shape cost of Teams and it is documented, not hidden: **no public endpoint, no
   live Teams** — but see §7 for why validation does not depend on it.

Setup wizard: the connector ships a `setup` flow like Telegram/Slack/Discord that asks for
the three refs + tenant id and prints the manifest/endpoint checklist. It must *never*
attempt Azure resource creation — guidance text only, fail-closed if refs are absent.

---

## 3. Decision: channel/chat mention handling → **platform-enforced, framework-aligned**

Teams enforces the posture we chose for Slack **at the platform level**: in channels and
group chats, a bot receives a `message` activity **only when @mentioned**. In personal
(1:1) chat, the bot receives all messages. There is no configuration in which the connector
sees un-mentioned channel traffic (that would be the Graph/RSC route we rejected).

Mapping onto the framework's trigger gating (`shouldTriggerConnectorReply`):

- `conversation.conversationType == "personal"` → DM semantics: always eligible.
- `"channel"` / `"groupChat"` → group semantics: mention required — trivially satisfied
  because Teams only delivers mentioned messages; the connector still runs the gate for
  defense-in-depth and for prefix-trigger parity.
- Inbound text arrives with `<at>BotName</at>` mention markup + a `mentions` entity array;
  the mapper strips the bot mention from the text (exact analogue of the Slack
  `app_mention` text cleanup) before handing to the framework.
- Replies in channels/group chats go to the same conversation (threaded under the root
  post in channel scope — Teams threads by conversation id natively; no explicit
  `message_reference`/`thread_ts` equivalent needed for MVP).

---

## 4. Decision: outbound send → **serviceUrl replies + queue; proactive is post-MVP**

- **Reply path (MVP):** every inbound activity carries `serviceUrl` + `conversation.id`.
  Reply = client-credentials token + `POST {serviceUrl}/v3/conversations/{id}/activities`.
  Outbound rides the #16 **delivery queue** (retry + dead-letter) exactly like
  Telegram/Slack/Discord — the queue payload stores the conversation reference, never
  tokens.
- **Conversation-reference cache:** the connector persists the latest conversation
  reference per session key (tenant id, conversation id, serviceUrl) so queued/delayed
  outbound after a Gateway restart can still deliver. This is framework session-map data,
  not new machinery.
- **Proactive messages (post-MVP, documented boundary):** messaging a user who has not
  written first requires an existing conversation reference (user must have installed the
  app / talked to the bot before) or admin-driven installation flows. The MVP claims
  **reply-only + resumable replies**; proactive-first-contact is explicitly out.
- **Formatting:** MVP sends plain text/basic markdown. Adaptive Cards are a documented
  post-MVP extension point (they change nothing structural — same activities endpoint).
  *Update (2026-12-28):* a network, connector-action or rename approval raised by an owner's turn can
  now get an Adaptive Card with Approve and Reject, for a sender whose Teams is linked to a MindStone
  Admin, sent right after the reply (#786), and messages' files and images are read (#785); see
  TEAMS_SETUP.md, "Using it in Teams".

---

## 5. Decision: approval/security posture → **fail closed on four axes**

1. **Inbound JWT validation (mandatory, not optional).** Every `POST /api/messages` must
   carry a Bot-Connector-issued JWT: validate signature against the Bot Framework JWKS,
   `aud` == our app id, issuer per single-tenant authority, standard clock checks. Requests
   that fail validation are 401'd and **counted in runtime-status** (visible probe signal,
   §6). This is the Teams analogue of "Slack signs requests" — except here it is the only
   thing standing between the public internet and the Gateway, so the smoke suite must
   cover reject paths explicitly.
2. **Tenant allowlist (fail closed).** Inbound activities carry
   `channelData.tenant.id`; the connector requires it to equal the configured tenant id
   (single-tenant makes this near-tautological, but the check is cheap defense against
   registration misconfiguration — and required if anyone flips to multi-tenant).
   Empty/missing tenant config = **nobody**, consistent with framework access rules.
3. **Sender allowlist (fail closed).** `allowedSenders` matched against AAD object id
   (stable) with UPN as a convenience alias — empty list = nobody, same as every other
   connector. Denials get the standard polite-denial + audit-log treatment via
   `evaluateConnectorAccess`.
4. **Credentials as refs + leak checks.** Per §2; the smoke suite includes the standard
   token-leak grep across config/status/queue/transcript surfaces.

No Graph scopes, no admin consent, no RSC permissions are requested at all in the MVP —
the approval surface is exactly: one Entra app in your own tenant + one Teams app upload.

---

## 6. Decision: status/doctor visibility → **catalog now, runtime-status at implementation**

- **Now (shipped with this design):** `teams` catalog entry, kind `external_channel`,
  status **`planned`** — the honest pre-implementation status (Signal stays the
  `not_implemented` exemplar; `planned` reflects "design approved, implementation
  sequenced"). Catalog remains diagnostic-only: no listeners, no probes, no secrets.
- **At implementation:** the standard framework integration —
  `getConnectorVisibilityStatuses` reports configured/credential-resolvable/running;
  Teams adds two connector-specific signals: (a) messaging-endpoint reachability is
  **reported as guidance, never probed from inside** (the Gateway cannot see its own
  public reachability; doctor prints the expected public URL and a curl one-liner for the
  operator), (b) JWT-rejection counters (§5.1) surface silent misconfiguration — a wrong
  app id shows up as a rising 401 count, not silence.

---

## 7. MVP path — scoped to what we can actually validate

**Claim ceiling without a real tenant: `smoke-tested`.** The Activity protocol is fully
exercisable locally; Entra/Azure Bot registration and Teams-client behavior are not. The
MVP path is staged so each stage's claim is honest:

| Stage | What | Validates | Claim |
|---|---|---|---|
| D0 (this doc) | Design + catalog entry | decisions ↔ ticket | pending |
| I1 | `connectors/teams.ts` on the #16 framework: `/api/messages` route, JWT validation, activity⇄inbound mapping, serviceUrl outbound, conversation-reference cache | build + unit (mapping fns exported, per pattern) | implemented |
| I2 | `scripts/stub-teams-server.mjs`: a mini Bot-Connector — issues real JWTs from a test JWKS, POSTs activities to the connector endpoint, receives serviceUrl replies. Exact live path with the authority/JWKS/serviceUrl URLs swapped | reply loop, fail-closed denial (sender + tenant + bad-JWT), trigger gating, retry→delivery, source metadata, bad-token visibility, token-leak check | smoke-tested |
| ~~I3~~ **dropped** | **Microsoft 365 Agents Playground** leg (`agentsplayground -e http://localhost:<port>/api/messages`) — Microsoft's own protocol client against our endpoint, still **no tenant, no tunnel, no registration** | protocol conformance against Microsoft-authored client | n/a (dropped) |
| L1 | Live leg in `LIVE_UAT_RUNBOOK.md`: real Entra app + Azure Bot + tenant upload + public endpoint (the maintainer runs it) | the whole §2 story end-to-end | live-validated |

The stub-first pattern (I2) is the proven Telegram/Slack/Discord recipe.

**I3 is dropped (#32 design call).** The Playground's no-registration mode sends activities with
no token, and its authenticated mode sends Emulator-style tokens: an Entra or MSA issuer, signed
by keys that carry no Bot Framework endorsements. The connector accepts neither, by design (§5.1,
§9). Accepting them would add Microsoft's Emulator verification path, a second issuer set and a
second key source, to the first public endpoint the Gateway exposes, which is the opposite of
what §5 asks for. The protocol conformance I3 was meant to add comes from I2's stub (real RS256
tokens, the exact claim and endpoint shapes) and, for real, from L1. A later Emulator path, if one
is ever wanted, would be a separate ticket: opt-in, off by default, and loopback-only.

**Sequencing call (the "if feasible, implement" answer):** implementation is feasible on
the framework at roughly Slack-shaped effort (I1+I2 ≈ one session; the new work is JWT
validation + hosting an inbound route). It is **deliberately deferred**: (a) the wishlist
order puts #21 email / #22 calendar ahead; (b) the public-endpoint deploy shape makes the
live leg heavier than any prior connector, so banking an independent design review before code is
cheap insurance; (c) nothing downstream blocks on Teams. When picked up, I1–I3 land as one
PR-shaped unit with the standard receipt.

## 8. Claim boundaries (acceptance criterion 3)

Explicitly: **no enterprise-support claims are made.** Not claimed: multi-tenant
operation, admin-center distribution, Graph/RSC data access, proactive first-contact
messaging, Adaptive Cards, message editing/reactions, compliance/export integration, or
any behavior of the real Teams service beyond what the Activity protocol documents —
until a real single-tenant deployment passes the L1 runbook leg, and then the claim is
exactly "live-validated single-tenant reply-bot," nothing broader.
*Update (2026-12-28):* approval cards (#786), file and image attachments (#785) and the file token
from the certificate (#837) now ship, tested against the stubs only; this live-validation boundary
still applies to them.

## 9. Implementation notes (#32, I1 + I2)

What shipped, against the stages in §7:

- **I1** `connectors/teams.ts` on the #16 framework. The framework contract gained two optional
  host hooks: `registerHttpRoute` (a connector adds one exact-path POST route to the Gateway's
  HTTP server, served before Gateway auth, only while the connector runs, with a body cap) and
  `recordRejected` (a refused request counts as `rejectedCount` in the connector's runtime
  status, §6 (b)). The route is registered last in `startInbound`, after the app id, client
  secret, tenant id and allowlist resolve, the signing keys are fetched and a Bot Connector token
  is acquired, so a misconfigured connector serves nothing and shows `state: error`.
- **The route is absent until validation completes,** rather than present and rejecting: before
  startup finishes (and after a failed start or a stop) `/api/messages` is not served at all, so a
  request falls through to Gateway auth (401 with Gateway auth on, 404 without).
- **Inbound checks, in order:** bearer token present; body is an activity with `serviceUrl` and
  `channelId`; JWT verified (RS256 only; key from the Bot Framework OpenID metadata, the
  `jwks_uri` on the metadata host, refetched daily and on an unknown key id at most every 5
  minutes; key endorsed for the activity's `channelId`; `iss` `https://api.botframework.com`;
  `aud` the app id; `exp`/`nbf` with 5 minutes of skew; the `serviceurl` claim, as the Bot
  Connector spells it, equal to the activity's `serviceUrl`); `channelId` is `msteams`; tenant (`channelData.tenant.id`, else
  `conversation.tenantId`, refused when they disagree) equals the configured tenant; serviceUrl on
  the allowlist. A request with no bearer token is refused before its body is read; bodies over
  256 KB get 413. Failures answer 401 (token), 403 (a signing key not endorsed for the channel,
  as Microsoft prescribes; the tenant, channel or serviceUrl) or 400 (not an activity) and are counted as `rejectedCount`, the latest reason as `lastRejectReason` (never
  `lastError`, so internet noise can't hide a real error); the status file is written at most once
  a second for them.
  Then the message is acknowledged with 200 at once and the turn runs behind it; the framework's
  allowlist decides on the sender. A redelivered activity id is acknowledged and not answered twice.
- **Refused senders get no polite denial and no audit entry.** §5.3 asks for both; the framework
  does neither for any connector today: a sender off the allowlist is dropped and counted as
  `deniedCount`, silently (the sender sees no reply). Adding a denial message and an audit entry is
  framework-wide work, not Teams'.
- **`ownerChannels` matches one thread only.** Teams puts `;messageid=<root post>` in a channel
  conversation id, and that id is the connector's `chatId`, so an `ownerChannels` entry names one
  thread (one root post and its replies), not the whole channel. Owner trust in direct messages
  (`ownerSenders`) is unaffected: a 1:1 chat's id is stable, and the smoke checks that the owner's
  direct message is an owner turn while their channel post is not.
- **Outbound:** client-credentials token from the tenant's Entra token endpoint (cached until 5
  minutes before expiry, dropped on a 401/403 from the connector service), then
  `POST {serviceUrl}/v3/conversations/{id}/activities` with `replyToId`, through the delivery
  queue. The conversation-reference cache is `<dataDir>/connectors/teams/conversations.json`
  (mode 600; serviceUrl, tenant, bot id and conversation type per conversation id; no token;
  at most 2,000 conversations, least recently used dropped first), written only for activities
  that passed the JWT, tenant and serviceUrl checks (before the sender allowlist, which the
  framework applies after the connector hands the message on). A reply to a conversation with
  no reference fails and dead-letters: reply-only, as §4 says.
- **I2** `scripts/stub-teams-server.mjs` serves OpenID metadata, a test JWKS (a key generated per
  run, endorsed for `msteams`), the token endpoint and the serviceUrl reply endpoint, and signs real
  JWTs to POST activities at the Gateway. `smoke:teams` covers the §7 I2 list.

**Deviations from the design:**

1. **App password ref key.** §2 names `appPasswordEnv`; the client secret is the framework-primary
   credential instead (`tokenEnv`/`tokenFile`), as the email connector does with its refresh
   token, so it shows in `mindstone status` credential presence and the Gateway redacts it from
   every error it stores. The app id and tenant id use `appIdEnv`/`appIdFile` and
   `tenantIdEnv`/`tenantIdFile`, as designed.
   The certificate §2 left for after the MVP is in (#480): `certificateFile` and `certificateKeyFile`,
   host-only files, in place of the secret (never both). The token request then carries a client
   assertion signed PS256 with the key, with `x5t#S256`, instead of `client_secret`; the key never
   leaves the host (TEAMS_SETUP.md, step 10, Route 3). `smoke:teams-certificate` covers it.
2. **Tenant id required, as a GUID.** §2 calls it optional-but-recommended; §5.2 says empty tenant
   config allows nobody. The connector refuses to start without a tenant GUID, which is the same
   outcome made visible, and the default token endpoint is that tenant's.
3. **Issuer.** §5.1 says "issuer per single-tenant authority". The Bot Connector's tokens to a bot
   carry `iss` `https://api.botframework.com` and are signed with the Bot Framework keys, so that is
   the only issuer accepted. Entra-tenant-issued tokens (used between agents and skills) are
   refused. The single-tenant binding comes from `aud` = app id plus the tenant check.
4. **serviceUrl allowlist (added).** Replies carry the bot's bearer token to the activity's
   serviceUrl, so besides the JWT's `serviceurl` claim the URL must sit under an allowlist entry:
   `allowedServiceUrls`, default `https://smba.trafficmanager.net/` (Teams public cloud). Other
   clouds need the entry set explicitly.
5. **UPN alias not implemented.** §5.3 mentions UPN as a convenience alias. An activity carries no
   UPN (it would take a roster call per message), so `allowedSenders` matches the Entra object id
   only.
6. **Conversation reference kept beside the queue, not in it.** §4 says the queue payload stores
   the conversation reference. The framework's queue entry is the generic outbound message
   (`chatId`, text, reply id), so the reference (serviceUrl, tenant, bot id) lives in the cache
   above, keyed by conversation id, and `sendOutbound` looks it up and re-checks the tenant and the
   allowlist at send time. Still no token in either.
7. **The URLs that carry secrets, and the key source, pinned.** `tokenUrl` may only be the tenant's
   Microsoft Entra token endpoint (#415 review), and `allowedServiceUrls` must be https.
   `openIdMetadataUrl`, which decides which keys are trusted, is not a way to switch validation off:
   it may only be `https://login.botframework.com/…`, and anything else is refused at startup. A
   loopback stand-in for any of them (the local stub) is accepted only when the gateway's environment
   sets `MINDSTONE_TEAMS_ALLOW_STUB=1`.
8. **Managed identity and scope stamping (tenant design W1) not in this change.** The
   `identity: "managed"` outbound path and the `tenantId`/`agentId` scope on connector turns
   (`MICROSOFT_TENANT_INTEGRATION_DESIGN.md` D2, D4) remain to do; this change is the #20 secret-ref
   path.

**Not done here:** I3 (dropped, see §7: neither Playground mode sends a token this connector
accepts, and an app registration doesn't change that, since its tokens are Emulator-style), L1, Adaptive
Cards, `invoke` activities, attachments, and message splitting beyond Teams' message size limit.
The §6 (a) operator guidance (expected public URL, a curl check) is in the connector's `probe()`,
which no status or doctor surface calls yet for any connector; `rejectedCount` (§6 (b)) is in
`mindstone status --json`.

### L1 checklist additions

When the live leg runs (`LIVE_UAT_RUNBOOK.md`), also:

- Watch the `iss` of the first real tokens (decode one from a request capture, never from a log)
  and confirm it is `https://api.botframework.com`; anything else means §9 deviation 3 needs a
  second look before any change.
- Watch `rejectedCount` and `lastRejectReason` in `mindstone status --json` while sending the first
  messages: a rising count during legitimate traffic is a misconfiguration (app id, tenant,
  serviceUrl allowlist), not an attack.
- Confirm the default serviceUrl allowlist (`https://smba.trafficmanager.net/`) against the
  activities' real `serviceUrl`.

## References

- [Bot Framework SDK → Microsoft 365 Agents SDK migration guidance](https://learn.microsoft.com/en-us/microsoft-365/agents-sdk/bf-migration-guidance) (deprecation + successor)
- [Debug/test locally with the Agents Playground](https://learn.microsoft.com/en-us/microsoft-365/agents-sdk/test-with-toolkit-project) (no tenant / no tunnel / no registration)
- [Teams API payment models and licensing (model A/B)](https://learn.microsoft.com/en-us/graph/teams-licenses) (why not Graph, licensing leg)
- [Teams message change notifications](https://learn.microsoft.com/en-us/graph/teams-changenotifications-chatmessage) (why not Graph, webhook+consent leg)
- [Send chatMessage — application-permission restrictions](https://learn.microsoft.com/en-us/graph/api/chatmessage-post?view=graph-rest-1.0) (why not Graph, send leg)
