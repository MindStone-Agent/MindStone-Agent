# Multi-user agents, Admin permissions, sign-in providers, sandboxes and browser access: design

Status: **DESIGN APPROVED / NOT IMPLEMENTED.** Nothing in this document changes code, config or a README
claim. The project lead approved this design on 2026-12-07, with every recommended option in section 17.
The issues in section 19 are filed; build follows the dependency order in section 16.

**Amended 2026-12-12 for #395** (sections 5, 8.6, 9.4, 16 and 17, with small follow-on edits in
4.1, 4.2, 9.1 and 14): the Admin permissions policy contract, after the project manager's rulings
on #395's plan (17, "Decided 2026-12-12"). The routes are drafted, marked planned, in
`docs/gateway/API_REFERENCE.md`.

**Amended 2026-12-24 for #554** (sections 4.2, 4.3, 5.1, 5.2, 5.3, 16 and 17): Chosen Users needs the
advanced-settings permission, #394 has shipped (0.3.11-beta), the Agents page's write routes are the
only writers of Chosen Users, `memory.autoRecall` is a creation default, the policy applies to every
surface, the router (#477) is decided, the built-in `qa` skill is decided to be on for User agents (not yet built),
every skill surface is limited to the User's grants, and the refusal order on `POST /user/agents` is stated.

**Amended 2026-12-31 for #396** (sections 2.3, 5.1, 8, 14 and the defaults table, with follow-on edits in
4.4 and 7): section 8 as #396 builds it. Citations in 8.1 and 2.3's sandbox row are re-read at
MindStone-Agent `868a671b`. The engine guard's call schema and the engine requests it may send are frozen
in `sandbox/control/` (`guard-rpc.schema.json`, `engine-requests.schema.json`), checked by
`npm run smoke:sandbox-contract`.

Evidence is pinned to two commits, read on 2026-12-07, plus the revision above:

- MindStone-Agent `origin/main` at `f092bb3e` (Release 0.3.1-beta). Paths with no repo prefix
  are in this repo.
- mindstone-console `origin/main` at `4f80c33fb` (Release 0.2.1-beta). Paths prefixed `console:`
  are in that repo.
- The 2026-12-24 revision's code citations are read at MindStone-Agent `origin/main` at
  `7a1a9e4e`. In the sections this revision amends, a citation from the first pin that had moved by then is updated to this one.

A claim with no file:line is marked as a proposal, an inference, or unknown.

---

## 0. Context and the ask

The main enterprise setup is MindStone-Agent and the MindStone Console on one server, with
employees using a browser, Copilot-style ("an enterprise deploying on its own server" below).

Today only the Admin gets the agent features (memory, Documents, tools, skills, personas), and
Users get plain chat. `console:README.md:39` says: "A Console admin is the agent's owner. Memory
and recall, the Documents page, tools (the sandbox, MCP servers and the plan) and delegation apply
to admins' chats only." The project lead expected Users to have agents, several each, eventually in the
style of a consumer assistant where a person keeps many named agents.

The project lead's spec, verbatim:

> "The admin is there for user management and setting what users are allowed to do. The users
> should be able to create agents and enable/disable personas on their agents. The admin can
> create skills and personas and make them available to users/agents. Users should be able to use
> the skill builder, and the skills they create are available to their agents. There should be an
> option to share their skills upon admin approval. They should also be able to request personas
> to be built by the admin."

The project lead's later corrections and additions:

- **Entra ID is an option, not a requirement.** The Admin turns it on. Local accounts stay the
  default.
- **Identity and integrations are pluggable.** Microsoft comes first, then Google and AWS. That
  covers sign-in, model-endpoint identity and integrations.
- **Many agents per User.** Each agent has its own memory, personas and skills.
- **A sandbox per agent**, at minimum per User. It needs an isolated workspace, resource limits,
  egress approvals scoped to the User and agent, an Admin policy over who may use it, and cleanup.
- **Computer use (#229) is a later phase.** It is off by default, runs under approval policy,
  and runs in an isolated desktop or VM.

Two more requirements from the PM: Admins never read Users' chats (also in #324), and browser
access must work out of the box. It is off at install, and the Admin turns it on from the Console.

---

## 1. Terms

This document uses the project lead's terms throughout.

| Term | Meaning |
|---|---|
| **Admin** | The overall governing admin. Manages users and sets what Users may do. In LibreChat this is `SystemRoles.ADMIN` (`console:packages/data-provider/src/roles.ts:27-36`). |
| **User** | A standard user (`SystemRoles.USER`). New accounts get this role by default (`console:packages/data-schemas/src/schema/user.ts:64-67`). |
| **Owner** | The owner of a user account, or whoever created an agent. An agent's Owner is a User or an Admin. |
| **Agent** | (new) A named assistant with its own memory, recall index, transcripts, Documents, weights, personas, skills and sandbox, owned by one Owner. An Owner can have many. |
| **Persona** | An Admin-made overlay (`PERSONA.md`, skills, workflows, knowledge bases), as in `docs/operations/PERSONAS.md`. |
| **Skill** | Instructions the agent loads. Three kinds: Admin-made, User-private, and shared (User-made, approved by an Admin). |
| **Sign-in provider** | (new) An external identity source for Console accounts, for example Entra ID. Optional. Local accounts are the default. |
| **Workload identity provider** | (new) How the gateway itself authenticates to a model endpoint or an integration without a stored key, for example an Azure managed identity. |

**Why the terms matter.** In the code and docs today, "owner" mostly means the Admin, and that hid
this gap. "Owner" means three things now:

1. **The Console admin.** A Console turn whose role header is `admin` gets the `"owner"`
   audience (`packages/mindstone-gateway/src/index.ts:2079-2084`).
2. **The install owner.** Any caller holding the service token with no role header: the CLI,
   webchat, REST, RPC and integrations (`index.ts:2083`; `packages/mindstone-core/src/memory/experiential-weights.ts:90`).
3. **A connector's owner.** The verified sender of a direct message, or the connector owner's turns in an
   `ownerChannels` channel (#61; `index.ts:1070-1077`).

In the target, meaning 1 becomes **Admin** and meaning 2 becomes **the Admin's agent** (section
13). Meaning 3 already matches §1's sense of Owner (the person who owns the agent), so it stays
"owner" and is qualified as `agentOwner`. Section 12 has the renames.

**"Agent" collides too.** Today `config.agents` is an install-level list of persona profiles
shown as models `mindstone/<agentId>` (`index.ts:1400-1413`; `console:mindstone/librechat.yaml:2-3`).
In this document those are **Admin agents**. Users' agents are new records (section 4.2).

---

## 2. Current state

### 2.1 How the Console forwards user and role

- **Chat.** The only custom endpoint, `MindStone`, uses the gateway service token as its `apiKey`
  (`console:mindstone/librechat.yaml:51-53`). It sends these templated headers
  (`console:mindstone/librechat.yaml:76-90`):
  - `x-mindstone-user-id: {{LIBRECHAT_USER_ID}}`
  - `x-mindstone-user-role: {{LIBRECHAT_USER_ROLE}}`
  - `x-mindstone-conversation-id`
  - `x-mindstone-history: full`
  - `x-mindstone-parent-message-id`

  The fork's custom-endpoint initialization copies these headers unresolved
  (`console:packages/api/src/endpoints/custom/initialize.ts:114-116`). They are resolved at request
  time by `resolveConfigHeaders` (`console:packages/api/src/utils/headers.ts:163`) and
  `resolveHeaders` (`console:packages/api/src/utils/env.ts:637`). Those cover chat
  (`console:packages/api/src/agents/run.ts:2340`), titles
  (`console:api/server/controllers/agents/client.js:6085`), activity labels
  (`console:packages/api/src/agents/activityLabels/host.ts:483`) and the model list
  (`console:packages/api/src/endpoints/models.ts:97`, `:241`). Chat requests carry no admin token.
- **Admin proxy.** `/api/mindstone/admin/*` and `/api/mindstone/files/*` require `ACCESS_ADMIN`,
  plus `READ_CONFIGS` for GET and `MANAGE_CONFIGS` for writes
  (`console:api/server/routes/mindstone.js:23-26`, `:283-285`). Only allow-listed paths pass
  (`:48` onward; 404 at `:431-439`). It sends the service token, the admin credential, the user
  id, and a **hard-coded** `x-mindstone-user-role: 'admin'` (`:454-460`; files `:363-368`).
  Forged browser `x-mindstone-*` headers are replaced (`console:api/server/routes/__tests__/mindstone.spec.js:1218-1231`).
- **Routes for any signed-in user:**
  - `/api/mindstone-usage` sends `admin` when the user has `ACCESS_ADMIN` and `READ_CONFIGS`
    (capabilities, not the role), else `user` (`console:api/server/routes/mindstoneUsage.js:60-78`, `:117-123`).
  - `/api/mindstone-plan` sends the real LibreChat role (`console:api/server/routes/mindstonePlan.js:5-8`, `:52-58`).
  - `/api/mindstone-model-names` uses a fixed identity: user `mindstone-console`, role `admin`
    (`console:api/server/routes/mindstoneModelNames.js:118-126`).
- **`req.user` is reloaded from the database on every request** by the JWT strategy
  (`console:api/strategies/jwtStrategy.js:38`). A role change in the database therefore shows in
  the next request's role header.
- **Gateway side.** `forwardedUser` reads the headers (`index.ts:2116-2119`). The admin API
  checks three things (`packages/mindstone-gateway/src/admin-api.ts:82-105`):
  - the service token (`index.ts:8690-8692`; `packages/mindstone-core/src/security/gateway-auth.ts:105`);
  - the admin credential `x-mindstone-admin-token`;
  - by default, the role `admin`.

  A caller with the service token and no role header is the install caller, the code's `owner` audience (`index.ts:2083`).

  Two routes pass any role and hold a non-admin to their own data: the plan
  (`index.ts:4266-4300`) and usage (`index.ts:4310-4322`). Every admin write needs a user id
  (`index.ts:4975-4979`).

### 2.2 The audience model: who gets which tools, and why

- `RouteAudience` is `"owner" | "non_owner" | "tenant"` (`index.ts:1070-1078`).
- `requestAudience`: role `admin` is `"owner"`; any other role, or an empty role header, is
  `"non_owner"`; no role header at all is `"owner"` (`index.ts:2079-2084`).
- `consoleTurnCaller` (`index.ts:2162-2209`):
  - drops a `non_owner` turn's `sessionKey` and `agentId` metadata (`:2178-2180`);
  - sets the `CONSOLE_OWNER` marker only for an `owner` turn with a user id and role `admin`
    (`:2186`; marker `:2134-2144`; admin user holder `:2146-2160`);
  - requires a `non_owner` turn's user id (`:2190`);
  - keys a `non_owner` turn as `non-owner:<userId>` (`:2191-2193`).
- `toolsAllowed = audience === "owner" || input.toolsAllowed === true` (`index.ts:3050`). The
  second term is a connector's `toolSenders` (`index.ts:9992`). A Console User never gets it.
- A `non_owner` Pi turn gets no extensions, skills, prompt templates, context files or built-in
  tools, except skills and built-ins under `toolsAllowed` (`index.ts:1146-1162`, `:1260-1272`).
  The sandbox and MCP tools are for `owner` turns only (`index.ts:1249-1259`).
- Agent addressing: an `owner` turn may address any agent. A User may address every agent until
  `routing.nonOwnerAgents` is set, then only those listed plus `default` (`index.ts:1609-1622`;
  model list `:1404-1406`).

| Surface | Rule today | Evidence |
|---|---|---|
| Ranked Recall | `owner` or `tenant` | `index.ts:3259` |
| Recall of `owner` transcripts | excluded for all but `owner` turns | `index.ts:3276` |
| Memory index in prompt | `owner` only | `index.ts:3290` |
| Invariants | `owner`, or documents marked `invariant_audience: all` | `index.ts:3285` |
| USER.md | removed for `non_owner` | `index.ts:2574-2580` |
| Agent identity (IDENTITY.md) | loaded per `config.agents` entry | `index.ts:2555-2560` |
| Handoff replay | `owner`, unscoped, one handoff file per runtime | `index.ts:2840-2848`, `:3397-3400` |
| Identity formation, persona proposal instructions | `owner` only | `index.ts:3255-3257` |
| Skills block | `toolsAllowed` | `index.ts:3297` |
| Proposing a skill, a persona or a sandbox domain | `owner` only | `index.ts:3530-3534` |
| Memory tools | `owner`, unscoped | `packages/mindstone-gateway/src/memory-tools.ts:47` |
| `memory_save`, `working_note_add` | `CONSOLE_OWNER` marker only | `packages/mindstone-gateway/src/agent-saves.ts:96-98` |
| `memory_feedback` | same as saves | `index.ts:3199-3216` |
| Learning from chats | `owner`, unscoped, pi-session | `packages/mindstone-gateway/src/memory-learning.ts:123` |
| Recall check | `owner` only | `packages/mindstone-gateway/src/recall-check.ts:54` |
| `kb_search` | `owner` or `tenant` | `packages/mindstone-gateway/src/kb-search-tool.ts:155` |
| `web_search`, `web_fetch` | `tools.web.audiences`, `owner` by default | `packages/mindstone-gateway/src/web-tools.ts:4`, `:475` |
| `todo` | `tools.todo.audiences`, `owner` by default | `packages/mindstone-core/src/tools/todo.ts:57` |
| `delegate` | `owner`, or `non_owner` with `routing.delegation.nonOwner` | `packages/mindstone-gateway/src/delegate.ts:100-118` |
| Reply metadata (persona, skills, diagnostics, recall chunk ids) | stripped for `non_owner` | `index.ts:2225-2247` |

### 2.3 Where memory, recall, Documents, skills, personas and the sandbox live

All paths come from `runtimePathsFromEnv` (`packages/mindstone-core/src/paths/runtime.ts:16-33`).
Every store below is **one per install**.

| Store | Location | Scope today | Evidence |
|---|---|---|---|
| Memory files, MEMORY.md, journals | `<dataDir>/memory`, `<dataDir>/journals` | one per install, `class: "shared"` | `runtime.ts:29-32`; `experiential-weights.ts:110-111` |
| Transcripts | `<dataDir>/transcripts` | one folder; the session key names the Console user (`console:<user>` or `non-owner:<user>`) | `runtime.ts:28`; `experiential-weights.ts:92-105` |
| Recall index (SQLite) | `<dataDir>/vectors` | one database; `non_owner` turns left out unless `memory.transcripts.includeNonOwner` | `sqlite-memory.ts:803-806`, `:927-937`; `packages/mindstone-core/src/config/types.ts:157` |
| Recall filter | (in the query) | App Engine scope only, so an unscoped `owner` query sees every unscoped transcript; every Console admin's chats reach every other admin's recall (inference from the filter, not tested live) | `sqlite-memory.ts:1860-1872`, `:2040-2054` |
| Documents | shared KB `documents` under `<dataDir>/knowledgebases` | `owner` turns and App Engine runs; "A regular Console user's chat: no." | `docs/operations/KNOWLEDGEBASES.md:523-575` |
| Skills | `skillsDirFromConfig`, one directory plus drafts | `owner` and `toolsAllowed` turns | `index.ts:4737-4770`, `:3297` |
| Personas | `personasDirFromConfig`; one install-wide `personas.active` | install-wide | `index.ts:4743`, `:4800-4840`; `docs/operations/PERSONAS.md:89-100` |
| Experiential weights | front matter, `<dataDir>/memory-weights/state.json`, `<dataDir>/logs/memory-weights.jsonl` | `mayWeighMemory` rule by the conversation's `ownerKey` | `experiential-weights.ts:24`, `:66-70`, `:134-148` |
| Learned list | admin route | each admin sees their own plus every "install" memory | `index.ts:4422-4464` |
| Working note | per session; admin route takes any session key | no ownership check on the route | `index.ts:4500-4530` |
| Handoff | one current handoff file per runtime | replayed only into its own session | `index.ts:2840-2848` |
| Files out (#219) | `<dataDir>` file store, with session key and audience in meta | any admin downloads any file id | `index.ts:1080-1081`, `:4532-4558` |
| Approvals | `<dataDir>/approvals/actions.json` | one queue, Admin-only in the Console | `packages/mindstone-core/src/channels/approval.ts:205-208`; `console:client/src/routes/index.tsx:183` |
| Admin permissions | `readAdminPermissions(dataDir)`, `advancedSettings` only | install-wide | `admin-api.ts:773-779`; `index.ts:4418-4420` |
| Pi sessions | `<runtimeDir>/pi-sessions` | one folder | `runtime.ts:24` |
| Sandbox | one container, uid 1000, `/workspace` tmpfs, a working folder per conversation | no isolation between folders; one exec token; one egress allow-list | `deploy/docker/compose.yml:121-153`; `packages/mindstone-gateway/src/sandbox-tools.ts:21`, `:86-89`; `index.ts:1657-1666` (at `868a671b`) |

### 2.4 The approval flow

`ApprovalStore` holds these proposed-action kinds (`approval.ts:39-47`): `connector_send`,
`memory_write`, `connector_mutation`, `persona_create`, `skill_install`, `workflow_create`,
`persona_kb_create` and `sandbox_egress`. A skill proposal writes nothing until approved
(`approval.ts:76-90`).

The admin API lists and reads approvals (`index.ts:4707-4736`) and decides them at
`index.ts:5715-5730`. Approving `skill_install` or `sandbox_egress` needs advanced settings
(`:5721`, `:5727`). Approval applies the skill install in core
(`packages/mindstone-core/src/channels/approval-actions.ts:410-413`).

The Console's Approvals page and pending badge are Admin-only
(`console:client/src/components/MindStone/ApprovalsView.tsx:518-519`, `:575`, `:605-606`;
`console:client/src/components/MindStone/pendingApprovals.tsx:73-110`). So is the Skill Builder,
whose install step needs advanced settings
(`console:client/src/components/MindStone/SkillsView.tsx:5-16`, `:113-116`, `:252`, `:304`, `:365`).

### 2.5 LibreChat's user model, roles and sign-in

- **Roles.** Two roles, `ADMIN` and `USER` (`console:packages/data-provider/src/roles.ts:27-36`),
  with defaults at `roles.ts:143-225`. Every system capability goes to `ADMIN` at startup
  (`console:packages/data-schemas/src/methods/systemGrant.ts:516-540`).
- **First account.** The first registered account becomes ADMIN
  (`console:api/server/services/AuthService.js:415-426`), and so does `create-user`
  (`console:config/create-user.js:110`). This does not hold for OpenID (section 6.2).
- **Accounts today.** Sign-up is off and the Admin makes accounts with `create-user`, setting
  their first password (`docs/operations/STACK_DEPLOYMENT.md:83-91`;
  `console:mindstone/.env.example:18-21`).
- **Strategies.** Upstream LibreChat ships these sign-in strategies: local, LDAP, SAML, OpenID
  (one issuer, from `OPENID_*`), Google, GitHub, Discord, Facebook and Apple
  (`console:api/strategies/`). Of these, only OpenID maps a token claim to roles (section 6.2).
- **What the fork turns off.** LibreChat's own agents, memories, MCP, skills and web search
  (`console:mindstone/librechat.yaml:6-39`).
- **Admin pages.** The MindStone pages are gated on the role in the client, for display only
  (`console:client/src/routes/MindStoneAdminRoute.tsx:41-60`;
  `console:client/src/routes/index.tsx:156-255`).

### 2.6 The existing `non_owner` audience

A Console User is `non_owner`. Their transcripts are under `non-owner:<userId>` session keys, not
indexed unless `memory.transcripts.includeNonOwner` (`sqlite-memory.ts:883-888`, `:936-937`).
They get no tools, skills, recall, USER.md or memory index (section 2.2). Only J14's U5 and U6 run
as a non-admin (`console:e2e/mindstone-journey/README.md:176`).

---

## 3. The spec mapped to the design

| Spec clause | Design | Section |
|---|---|---|
| "The admin is there for user management and setting what users are allowed to do." | Accounts (local by default, or an optional sign-in provider) and a User policy enforced at the gateway. The Admin does not read Users' chats. | 4.4, 5, 6 |
| "The users should be able to create agents" | Many agents per User, each with isolated data and its own sandbox, under an Admin cap. | 4.2, 4.3, 8 |
| "and enable/disable personas on their agents." | Per-agent persona toggles over available personas. | 9.4 |
| "The admin can create skills and personas and make them available to users/agents." | Availability lists in the policy: for all Users, per User, or per agent. | 5 |
| "Users should be able to use the skill builder, and the skills they create are available to their agents." | A User-private skill store, with a per-agent choice of which private skills each agent uses. | 9.1 |
| "There should be an option to share their skills upon admin approval." | `skill_share` in the existing approval store. | 9.2 |
| "They should also be able to request personas to be built by the admin." | `persona_request` in the approval store. | 9.3 |
| Entra optional; Google and AWS later | Sign-in provider interface; workload identity provider interface. | 6 |
| A sandbox per agent | Per-agent sandbox with isolation options, limits, scoped egress, policy and cleanup. | 8 |
| Computer use later | Later phase, gated and isolated. | 10 |

---

## 4. Per-User agents with isolation

### 4.1 Everywhere the code treats an admin as `"owner"`, and the rework

The guiding change: "is this an `owner` turn?" becomes two questions. **Who is asking** (role: Admin or
User), and **does the asker own the agent addressed** (`agentOwner`). Every per-agent feature then
serves the agent's Owner, whoever that is, and the User policy (section 5) limits what a User's
agent can do.

| # | Place | Today | Rework |
|---|---|---|---|
| 1 | `requestAudience`, `index.ts:2079-2084` | role `admin`, or no role header, is `"owner"` | Returns the role (Admin, User, install caller). The audience is `agentOwner` when the forwarded user owns the addressed agent. |
| 2 | `consoleTurnCaller`, `index.ts:2162-2209` | strips `non_owner` metadata; `non-owner:` key | Resolves `{role, userKey, agent}`. The agent comes from the model id, checked against the caller's own agents and any Admin agents they may address. Session key `user:<userKey>:<agentId>:<conversation>`. |
| 3 | `CONSOLE_OWNER` marker, `index.ts:2134-2160` | marks the Console's logged-in admin | Becomes the agent-owner marker: the forwarded user id plus ownership of the agent, set by the gateway. |
| 4 | Admin-only tools: `index.ts:3050`; Pi options `:1249-1273`; MCP `:1257-1259`; sandbox `:1252-1256` | `owner` turns get everything | One function, `capabilitiesForTurn(policy, caller, agent)`, is read by every tool surface. Admin agents keep today's set. A User's agent gets what the policy grants. |
| 5 | `owner`-only memory: `memory-tools.ts:47`; `agent-saves.ts:96-98`; `index.ts:3199-3216`; `memory-learning.ts:123`; `recall-check.ts:54`; `index.ts:3290` | install memory, `owner` turns only | Serves the agent's Owner, on that agent's own store (4.3), gated by policy. |
| 6 | `adminMayManageMemory`, `experiential-weights.ts:144-148` | an admin manages shared, their own, and every install memory | Replaced by an ownership check: only the agent's Owner, only that agent's memories. |
| 7 | Learned list (#188, #377), `index.ts:4433-4446` | own plus "install" memories | Per-agent route for the agent's Owner. The Admin route lists the Admin's own agents only. |
| 8 | Weights (#377): `mayWeighMemory` `experiential-weights.ts:134-137`; `weightingCallerKey` `:125`; route `index.ts:4466-4498`; settings `:6662-6690` | caller key from the `CONSOLE_OWNER` marker | Caller key is the agent's Owner. Weights files are per agent (4.3). |
| 9 | Recall scope, `index.ts:3259`, `:3276`; `sqlite-memory.ts:1860-1872`, `:2040-2054` | one index | One recall database per agent. App Engine scope filtering stays inside it. |
| 10 | Documents, `KNOWLEDGEBASES.md:523-575` | one shared `documents` KB | One `documents` KB per agent. Admin shared KBs reach a User's agent only through `knowledgebases.available` (5.1); an enabled persona's KB lists are intersected with it (amended 2026-12-12, 5.1). A User's agent never gets today's "every shared KB" default. |
| 11 | Skills, `index.ts:4737-4770`, `:3297`; proposing `:3531` | one directory | Admin skills directory plus a private directory per User. Section 9. |
| 12 | Personas, `index.ts:4743`, `:4800-4840`; proposing `:3530` | one active persona per install | Admin-made. Availability set by policy, enablement per agent (9.4). |
| 13 | USER.md, `index.ts:2574-2580`; `/admin/user` `:4946-4971` | the install's profile, for `owner` turns | One USER.md per agent Owner, kept in the agent folder. |
| 14 | Agent identity, `loadRouteIdentityContext` `index.ts:2555-2560` | read from `config.agents` | An IDENTITY.md per User agent in its folder. Admin agents unchanged. |
| 15 | Handoff, `index.ts:2840-2848`, `:3397-3400` | one handoff file per runtime | One handoff file per agent. |
| 16 | Working-note route, `index.ts:4500-4530` | any admin reads any session key's note | Per-agent route checked against ownership. The admin route serves Admin agents only. |
| 17 | Egress proposals (`allowNetwork`), `index.ts:3534` | `owner` turns, one install allow-list | Per-agent egress (section 8.4). |
| 18 | Files out, `index.ts:4532-4558` | any admin, any id | Download checks the file's session key belongs to the caller's agent. |
| 19 | Approvals, `approval.ts:205-208`; `index.ts:4707-4736` | one Admin queue | Records gain `ownerKey` and `agentId`. Private proposals go to the Owner's own queue. Share, persona and egress requests reach the Admin. |
| 20 | Usage attribution, `index.ts:2219-2223` | install caller counted as `"owner"` | Counted as `admin-agent`. |
| 21 | Console admin proxy role, `console:api/server/routes/mindstone.js:454-460` | always role `admin`, gated on capabilities | Also checks `req.user.role === ADMIN` (T1). New user routes forward the real role, as `mindstonePlan.js:52-58` does. |
| 22 | Console usage route, `console:api/server/routes/mindstoneUsage.js:60-78`, `:122` | capabilities decide `admin` | Same fix as row 21 (T1). |
| 23 | Model names, `console:api/server/routes/mindstoneModelNames.js:118-126` | fixed admin identity | Per-user listing (4.2). |

**Built in #391's second slice (part a).** Rows 1 to 3: a User agent's own turn is a new audience, `agent_owner`,
decided where the store is resolved (`turnAgentStore(agentId, config, caller)`, the caller's owner key against the
record's), so every check written for `owner` is false for it unless opened on purpose. Row 4: a minimal
`capabilitiesForTurn` (Q6 A: own memory, todo and kb_search on its own Documents; web, MCP, delegation, sandbox,
built-in tools, skills and personas off), read by the turn's tool assembly; #395 turns it into the policy. Rows 13 to
15: a User agent's own IDENTITY.md, USER.md and handoff, from its folder. Row 19: approvals carry `ownerKey` and
`agentId`, and only the owner sees or decides a User agent's. Session keys are `user:<userKey>:<agentId>:<conversation>`.

**Built in part b.** `/user/agents` (list, options, create, rename, purpose, Ranked Recall, remove) and the owner's
approvals routes, every one through the same owner check as a turn, with the same 404. The model is chosen at creation
from the install's list of available models (`routing.availableModels`, #546), or `routing.defaultModel` with no list,
then fixed; with neither set, creation is refused readably. The cap is `multiUser.maxAgentsPerUser` (default 5, on the
gateway host until #395 moves it into the User policy). The index writer writes version 2 under a lock, carries version
1 entries forward as `model: null` (they follow `routing.defaultModel`), and keeps entries the reader leaves out.

**Built in #531's first slice.** Row 16, and the plan: one sink, `agentDataStore`, resolves the store every route
outside the turn acts on, through the turn's own owner check (`turnAgentStore`), before the route reads its
parameters. Its answer is the only way to get the store type the route bodies (`agent-data-routes.ts`) take. The
conversation plan and the working note have one body each, mounted twice: the admin routes resolve the default store
only, whoever asks, and `/user/agents/<ua-id>/conversations/<id>/plan` and `/working-note` resolve the named agent's
store for its owner only (an Admin reaches their own User agents here), with the session key built from the signed
user as the turn builds it, never taken from the request. Those routes take a signed User identity (the install
caller gets `user_required`, as on every `/user` route), check the id's format before any lookup, and give everyone
else the turn's 404, with the same status, body and headers. A source scan in CI (`smoke:agent-data-routes`, check
S) covers the gateway's `src` folder and its subfolders, test files included. It's a tripwire for the
common way a new reader would be added, not a proof that every reader goes through the sink: isolation rests on the
sink and the owner check. Its cast check
counts `as AgentDataStore`, `as unknown as AgentDataStore` and `as any` in files that name the type; other ways of
forging the type are outside what it sees. Timing is a residual too: an existing agent id answers a fraction of a
millisecond slower than a missing one, because only an existing id goes on to the folder checks; agent ids are random, so that gives nothing
usable.

**Built in #531's second slice.** Rows 7 and 8: the learned list, undo, a memory's weights and its settings have one
body each in `agent-data-routes.ts`, mounted on the admin routes (the default store only, with the same answers as
before) and under `/user/agents/<ua-id>/memory/…` for the agent's owner, through the same sink and with the same
identity rules. In a User agent's store every memory is its owner's. Such a store never resolves the install's
`memory.localDocuments` (`resolveWeightableMemories`), as #552 did for its memory tools, so an install document's id
answers there as an unknown memory. The undo and the settings write hold the store. Check S also covers these readers.
Row 18 (files out) follows in a later slice.

**Built in #782.** The owner clears or replaces their own agent's working note: `DELETE` and `PUT` on
`/user/agents/<ua-id>/conversations/<id>/working-note`, beside the first slice's `GET`, with bodies in
`agent-data-routes.ts` that take the sink's store, the same identity rules and the same 404 for any agent the caller
can't use. Each holds the store while it writes, so a removal waits for it. A clear empties the items and the waiting
owner messages and keeps the taken-back list; a replace writes the owner's items (`origin: "owner_edit"`, citing no
message), which no taken-back message closes. Only that route writes `owner_edit`: the core's update path carries
`agent_save` only, and an item read from the file is kept with no sources only when it is `owner_edit`, and as
`owner_edit` only with none. With data classification on, the text of each item an edit doesn't keep as it is is
labeled; above what memory keeps it is refused, and otherwise it raises the conversation's level.
The routes reach the note under the key the conversation's turns run under (`conversationTurnKey`). There is no admin clear or edit, and the default agent's
route is unchanged. One residual: the last write wins until #796 adds a precondition on the note's `updatedAt`. The
owner's text holding the note's exact markers is refused, and the render shows every item's `<` as `‹` (#797), so no
writer's item can close the note's block. The design is in [MEMORY_STRATEGY.md](MEMORY_STRATEGY.md) ("The owner's edits").

### 4.2 Target entities

The data model is User, then many agents, each with its own memory, personas, skills and sandbox.

| Entity | Fields (proposal) | Notes |
|---|---|---|
| Admin | LibreChat account, role ADMIN | Can be several. Each can own many agents (Q2). |
| User | LibreChat account, role USER; `userKey = consoleSessionKeyPart(LibreChat user id)` | Key from `experiential-weights.ts:80-83`. The LibreChat id stays the same when a sign-in provider is turned on, provided the account is relinked first (13). |
| Agent | `id` (opaque, prefixed `ua-`, so it cannot collide with `config.agents`), `ownerKey`, `name`, `description`, `enabledPersonas[]`, `skills[]` (which of the Owner's private skills it uses), `sandbox` settings, `createdAt` | Kept in `<dataDir>/agents/index.json` (version 2 adds `model`, locked at creation, `rankedRecall`, on unless turned off, and `updatedAt`; version 1 entries are read with no model and Ranked Recall on; the Admin's per-agent "off" lives in the policy, not here, so the Owner's switch can't undo it, 5.1). A User may have up to `users.agents.max` agents (an Admin cap, 5.1). Admin agents are today's `config.agents`. |
| Persona | unchanged on disk, plus availability in the policy | Admin-made only. |
| Skill | Admin (`skillsDir`), User-private (`<dataDir>/users/<userKey>/skills`), shared (copied into `skillsDir` with `sharedFrom` and the approval id) | Section 9. |

**How a User's agents are listed.** The model id is the agent selector. LibreChat's model fetch
resolves per-user header templates, and it skips the shared models cache when user-scoped headers
are set (`console:packages/api/src/endpoints/models.ts:186-197`). So `/v1/models` can return each
User their own agents as `mindstone/ua-<id>`. **Still to check:** whether a cache above the fetch
(the model config LibreChat builds per request or per role) or the picker shares one list. If
one does, the Console gets its own picker. Either way, the gateway checks ownership on every turn
(4.1 row 2).

**The chat surface (#417).** The User talks to an agent, not to a model, and the Console shows that:
- **The agent's own name.** Replies, the conversation header and the conversation list show the
  agent's name from its IDENTITY.md, never "MindStone". The Console already reads these names for
  the model menu (`console:api/server/routes/mindstoneModelNames.js`: control, bidi and zero-width
  characters removed, the setup placeholders read as MindStone, a 10-second cache). The same source
  feeds the new places; names are rendered as text (escaped), capped in length for display, and a
  rename shows within the cache window without a reload. This part doesn't depend on multi-user
  and can ship first for single-agent installs (16).
- **The header dropdown is the agent picker.** It lists the signed-in person's agents (an Admin's
  agents, or a User's own) and "New agent" when the policy allows it (5.1). It never lists raw
  models. Choosing an agent starts or continues a conversation with that agent.
- **The model is chosen when the agent is created, then locked to it.** Models differ in context
  window, tool quality and cost, and an agent's memory and behaviour settle around its model, so a
  switch later (or per message) can drop context silently or change what the agent can do.
  **Amended 2026-12-24 (#477):** the model that is locked is the agent's default model. With the
  agent's routing switch on, the router may pick another allowed model per request (5.2).
  - **The Admin decides which models are available:** the install's list (`routing.availableModels`,
    #546), narrowed per role or per User by the policy's `models.from` (5.1).
  - **The User picks the model when creating a new agent,** from that allowlist. The creation form
    shows each allowed model's context size in plain terms (for example "about 300 pages of text")
    and its notes, with the line "This choice is permanent for this agent."
  - **After creation the model is fixed.** The agent's settings show it read-only, with the
    explanation: "Chosen at creation and fixed so the agent keeps a consistent memory window and
    behaviour. To use a different model, create a new agent."
  - **The gateway enforces it on every turn:** a request for an agent naming any other model, or a
    model not on the allowlist at creation, is refused with a human-readable message in the reply
    ("This agent uses <model>, chosen when it was created. To use a different model, create a new
    agent."), never a bare 403.
  - **Data classification still decides** (#324): with the routing switch off (the default), the
    agent's default model is the one picked for every turn, and data classification follows that model,
    as it does today: where a level's outcome is `route` and the content is above that model's clearance,
    the turn runs on the route's model instead, as any other turn would, and the agent's record keeps its
    model. The data-protection rule wins over the lock. Routing a User agent's own turns isn't on yet;
    #477's build must route classification by the model actually picked.
  - **The Admin's model change** (Q21, decided): if the Admin changes a locked agent's model, for example when a
    model is retired, the Console shows the new model's context size, warns if the conversation is
    longer than the new window, applies the change from the next message, and audits it. This is
    the only case the smaller-window warning applies to. Built in #395 (ruled 2026-12-12, #395 Q3),
    through `PATCH /admin/user-agents/<ua-id>`, which also holds the Admin's per-agent Ranked Recall
    switch (5.1).
  - **Docs:** a short section for Admins (setting the allowlist, what happens when a model is
    removed, the Admin's model change in Q21) and one for Users (choosing at creation, why it's fixed, how to
    get a different model by creating a new agent).
  - **Done when** (with issue 3, #391): a component test covers the creation-time choice with
    context sizes and the permanence note, and the locked read-only display with its explanation.
    J17 creates an agent choosing a model from the allowlist and sees it locked; J19 asserts that a
    model outside the allowlist can't be chosen, and that a direct API attempt to change or override
    an agent's model gets the readable refusal.
- **Persona toggles from the header,** under the agent's name: the agent's `enabledPersonas` (9.4),
  one active at a time (Q4 A), plus "Request a persona" (9.3).

### 4.3 Data isolation

Each agent gets a folder, `<dataDir>/agents/<agentId>/`, holding:

- `memory/` (with MEMORY.md), `journals/`, learned memories, working notes, plans and the handoff;
- `knowledgebases/documents/` (that agent's Documents);
- `vectors/` (its own SQLite recall database);
- `memory-weights/state.json` and `logs/memory-weights.jsonl`;
- `USER.md` and `IDENTITY.md`.

Transcripts go under `<dataDir>/agents/<agentId>/transcripts/`, and Pi sessions under
`<dataDir>/agents/<agentId>/pi-sessions/`. The agent's sandbox workspace is in section 8.

**One root per User agent (amended in #391's first slice).** Everything a User's agent keeps is
under `<dataDir>/agents/<agentId>/`: memory, journals, LOG.md, vectors, transcripts (with the
handoff), Pi sessions, weights and their log, the recall-usage log, working notes, plans, the agent-saves ledger,
files out, the Console's conversation paths, the classification sidecar and the Documents KB. The
`MINDSTONE_AGENT_*` and `PI_CODING_AGENT_SESSION_DIR` settings and the config's `memory.files`
and `knowledgebases.dir` settings apply to the default store only. Earlier drafts put transcripts
and Pi sessions under their own override folders; one root is one place to confine and check, a
smaller surface for the isolation tests. The cost: an install that keeps transcripts or Pi
sessions on a separate volume through those settings gets a User agent's under `<dataDir>`
(a known limit).

**The default store.** `default`, every configured agent and any id without the `ua-` prefix keep
today's paths exactly: nothing moves. A `ua-` id resolves only when it matches `^ua-[a-z0-9]+$`,
is listed in `<dataDir>/agents/index.json` and `multiUser.enabled` is on; any other `ua-` id is
refused (a typed error, never the default store). So is a listed id whose folder isn't itself:
when the store is resolved, `<dataDir>/agents/<id>` must be exactly that folder inside
`<dataDir>/agents` (links followed, compared in the case it has on disk), and each top-level store
entry inside it (the store's folders and LOG.md) that exists must be that entry, not a link. Links
below the top level aren't checked, nor is a link planted after the check: both need write access to
the host's data folder, which is the trust boundary. The files the gateway reads or creates by name in a User agent's
folder (IDENTITY.md and USER.md, which are also checked as store entries) are opened without following links. A
`config.agents` key (or `routing.defaultAgentId`) that already starts with `ua-`, in any case, keeps working while
`multiUser.enabled` is off; a new one can't be saved. The core chat turn (the terminal's, and the
in-process App Engine API) is default-store only for now and refuses a User agent's id. Every gateway
entry point resolves the store once and
uses it for the message it stores and for the turn.

Unchanged by the slice, and still the install's: IDENTITY.md and USER.md, the identity-formation
marker, approvals, the usage ledger, the admin audit and update state, and every knowledge base
other than Documents.

**Why a database per agent.** A query can never reach another agent's rows, whatever its filter
says. #71 found the shared index ignored the `agentId` it was given. The cost is one SQLite file
and one backfill per agent, which grows with the number of agents (many per User). The
alternative is a shared index with the agent's Owner in the SQL `WHERE`, as
`MICROSOFT_TENANT_INTEGRATION_DESIGN.md` W3b plans for its own store. It puts isolation back on
one filter.

**Chats with Admin agents (if Q3 allows them).** They go in a per-User subfolder of that Admin
agent's transcripts. They are never indexed or learned from, and no Admin route serves them.

| Data | Per agent | Shared, and how it reaches an agent |
|---|---|---|
| Memory, MEMORY.md, journals, learned, handoff | yes | Admin memory reaches Users' agents only per Q1 |
| Recall index, transcripts, Pi sessions, weights | yes | none |
| Documents | yes | Admin shared KBs only through `knowledgebases.available`; an enabled persona's KB lists are intersected with it (5.1); a persona's private KBs only through `knowledgebases.personaKnowledgebases`, while that persona answers |
| Working note, plan, files out | yes | none |
| Skills | private skills per User; each agent chooses which | Admin and shared skills through the policy |
| Personas | enablement per agent | definitions through availability |
| Sandbox workspace | yes (section 8) | none |

**Persona private KBs are Admin content.** They reach configured Admin agents with their persona.
A `ua-` agent, whether a User's or an Admin's own, gets one only through the persona knowledge base
grant (`knowledgebases.personaKnowledgebases`, 5.1, #766): each entry names one persona and one of its
private KBs, and it is read only while that persona answers the agent's turn. Otherwise a persona
brings only its text there (5.1). The persona's availability control says what it brings.

**Status (#766, https://github.com/MindStone-Agent/MindStone-Agent/issues/766).** Part 1 ships the
grant's contract (5.1) and the decision below. Production passes an empty grant until #395's policy
fills it and #398 sets the answering persona on a User agent's turn, so no persona's private KB
reaches a `ua-` agent yet. Part 2 wires the two and adds the real-turn checks. The write rules in
5.1's `knowledgebases.personaKnowledgebases` row (the `422` for a persona that isn't available, and the
advanced-settings permission) are #395's routes, wired in part 2.

**One decision for a turn's knowledge bases (#530).** `knowledgebasesForTurn`
(`packages/mindstone-core/src/knowledgebase/turn.ts`) decides which knowledge base folders a turn
reads, from the turn's agent store, its audience, its components and the agent's grants. KB recall,
`kb_search` and the core chat turn read only its output, and `kb_search` names a knowledge base from
the folder its documents were read from. The readers refuse any object `knowledgebasesForTurn` didn't
make (each output is recorded when it is made and frozen through its lists), so a copy or a spread with
more folders reads nothing. Each output also records the agent store it was made for, and every reader
takes the turn's own store and refuses an output made for another store when it reads it. The default
agent and every configured agent share the default store. A second copy of the core module loaded in one process records its own
outputs, and its readers refuse the first copy's. The rules:

- The default store (the default agent and every configured agent) reads what it read before: the
  install's knowledge bases with the persona's list and a workflow step's narrowing, then the persona's
  private knowledge bases on the turns that may have them. Grants don't apply to it.
- A `ua-` agent's store reads only on its owner's turn (`agent_owner`); any other audience reads no
  knowledge base. In this order: its own Documents knowledge base, the folder the upload routes write,
  with links refused; then the install knowledge bases its `knowledgebases.available` grant names,
  never the install's `documents`; then the persona knowledge base grant's KBs for the persona
  answering the turn (below). Production grants name none until #395, and the turn's persona lists and
  its `privateKnowledgebases` are not read for this store.
- The persona knowledge base grant (#766). The decision intersects the grant's entries with the
  persona answering the turn (none when no persona answers or it failed to load), by exact list: only
  the KBs the entries name, never every KB of that persona. It works out the persona's folder itself,
  from the personas folder and the persona's id, with the same folder check the default store uses (one
  folder name, a real directory under exactly that name, a `knowledgebases` folder that is not a
  link), and never takes a folder from the turn's components. A persona the install can't load grants
  nothing. Each entry applies only when the persona and the KB both have the install id recorded when
  it was granted (5.1, "Grants follow the item"), read without following links when the turn starts.
  `kb_search` works out the turn's KBs again at call time and doesn't check the install ids again, so a
  KB made again under the same id during a turn can be read until that turn ends. Such a KB is read with
  the rules of the agent's own Documents: links refused, and only its own source files, never its
  folder or URL sources. Only its indexed entries are read, so a KB's text reaches the agent as last
  ingested (the published copy): a source added but not ingested isn't read, and a persona or KB made
  again under the same id isn't read on a later turn until it is granted again. Its name and description
  come from its `kb.json` as it is now, read on every turn, so an Admin's edit to them reaches the agent
  at once. An empty intersection adds no folder.
  A workflow step's list can only narrow within it. A delegated child's share is decided in #395's
  delegation slice (P-3).
- The rule for its own files: "a User agent's knowledge base reads only files in its own sources/
  (written by the upload route or by the host), never folder or URL sources." Links stay refused: a
  source file that is a link, or that resolves outside its own `sources/`, is left out. This holds for
  recall and `kb_search`.

A source check in `npm run smoke:user-agent-kb`, R1, is a tripwire for the common way a new reader
would be added, not a proof that every reader goes through the sink: isolation rests on
`knowledgebasesForTurn` and its runtime brand.

**Residual.** Host write access to the data folder is the trust boundary: anyone who holds it can
already rewrite an agent's store, so a link or rename made there after a turn's store check is outside
what this defends against. The store check (`turnAgentStore`) runs when the turn starts; a link or a
rename of a store folder made on the host after it, between the turn's start and a `kb_search` call, is
read as it then is.

**The knowledge base re-embed covers each User agent's own Documents (#767).** After an embedder change, the gateway
embeds a User agent's Documents knowledge base again from its index, as it does the install's. Each scope is its own
background job: the install's (its own and the personas' knowledge bases, while the install's Auto Recall is on) is
one, and each User agent's own Documents is its own, keyed by that store's in-flight key (`userAgentKbJobKey`). An
owner's chat starts the install's job and every listed User agent's job, each unless that scope's job is already
queued or running. A User agent's own chat starts its own store's job only. The User stores are embedded again
whatever the install's Auto Recall says (a User agent's recall follows its own Ranked Recall), and an agent with Ranked
Recall off is still embedded again. At most two jobs run at
once (an internal limit, not a setting); the others wait in a first-in, first-out queue and are never dropped. A
job's checks run when it starts, not when it was queued: the config, its scope's pause, and for a User store its
listing and its folder checks. Before each batch (one entry a request) a job reads the config again and stops when
the embedder's destination changes: its provider, model, address and key as resolved, the same the memory re-embed
compares. A key moved to another source with an identical value doesn't stop a job. A User store's job also stops
when Users' agents are turned off or its store is no longer listed, and the install's job when its Auto Recall or
knowledge base recall is turned off. At most one entry in flight per running job (so at most two) reaches the old destination after a change. A
stopped job records nothing for that knowledge base and sets no pause, so a later chat queues it again. The queue is kept in memory: a gateway restart loses the jobs in it, and the next chat
scans again. Each job embeds at most one knowledge base again, and each scope has its own pause after a job that finds
nothing to do: 30 minutes, or until the embedder changes; the install's also ends when its Auto Recall is turned on,
and an Admin's retry (the install's or the one for User agents) ends every scope's. The list comes from the agent index through `tryPathsForAgent`, and each
folder from `knowledgebasesForTurn` as that agent's own turn reads it, with no grants. A store's job is background
work in that store (`inLiveStore`) and stops when its agent is removed. Before its folder is read or written it is
checked that the agent's folder is still `<data>/agents/<id>` itself once links are resolved (not a link to another
agent's folder or anywhere else), that the knowledge bases folder resolves inside it, and that the KB folder is a real
folder there, not a link. A store that can't be read is skipped; the gateway log gets one line with a count, no path
and no id. Only the entries that agent's own turn may read are sent to the embedder: this matches #530's own-sources
rule (no folder or URL source, no source file that is a link or resolves outside its `sources` folder, no part of a
removed document). The doctor (`knowledgebases.userAgents.vectors`) counts them, a store whose `sources` folder can't
be listed as one that can't be read, and the Admin's retry for User agents
(`POST /admin/user-agents/knowledgebases/reembed`) clears given-up ones; both give counts only, as do the gateway log and
the admin audit for them, never an agent's id or name (4.4). Residuals: a link or folder swap made on the host after
that check and before the job's last read or write in that store (the re-read of its index and vectors after the vectors
file is moved into place, or its re-embed state written or cleared) is not seen; write access to the host data folder
is the trust boundary, as above. A change that stops a job (a removal, Users' agents turned off, a store no longer listed, the install's Auto Recall or knowledge base recall turned off, or the embedder's destination changed) made after a knowledge base's last entry was sent to the embedder still lets that one vectors file and its audit line be written. A removal waits for the job, then deletes the folder. Jobs run at most two at a time, in queue order, and a job also waits while
any chat turn runs. A User agent's own job may wait behind other jobs, and on an install with few User agents that wait
can hint that someone else's job is running. The smoke `smoke:user-agent-kb-reembed` covers this, and
`smoke:user-agent-kb-reembed-mutation` shows each of its checks can fail.

### 4.4 What an Admin can and cannot see

| An Admin can see | An Admin cannot see, through any MindStone surface |
|---|---|
| Accounts and roles | A User's transcripts, Pi sessions and conversations |
| The User policy and overrides | A User's agents' memory, recall results, learned list, weights, working note, plan |
| Per User: number of agents and storage used (agent names per Q10) | A User's Documents, files out and sandbox workspaces |
| Usage numbers per User (#323) | A User's private skills, until a share request |
| The audit log: actions with ids, never content | |
| A share request's full skill text | |
| A persona request's text | |
| An egress request's domain and reason | |
| #324 classification events (excerpts per Q14) | |

**What this does not protect against.**

- **Host access.** Anyone with shell or Docker access to the host reads every volume. The
  Console's MongoDB holds every conversation (`deploy/docker/compose.yml:203-214`; MongoDB runs
  `--noauth`, on the `db` network only).
- **Where turns go.** The Admin controls where Users' turns are sent: the model providers and
  endpoints, the background decision model, and MCP servers (`docs/operations/STACK_DEPLOYMENT.md:109-126`;
  the Console's Model providers and Models pages). An Admin could point an endpoint at a service
  that logs prompts.
  - *Mitigation:* every provider, endpoint and background-model change is audited, and a User can
    see where their agents' turns go (provider name and host) on their own page.
- **First passwords.** With local accounts, the Admin sets each account's first password
  (`create-user`, `STACK_DEPLOYMENT.md:87-91`), so the Admin could sign in as that User until it
  changes.
  - *Mitigation (proposal, built later):* force a password change at first sign-in, and audit
    Admin-set passwords.
- **The engine guard (option A or D in 8.3).** It holds the Docker socket, which is root on
  the host. The sandbox manager, which parses the gateway's requests, holds no socket. The guard's
  fixed calls and its full check of every engine request (T16) narrow what it does on request, but a
  compromise of the guard is a compromise of the host.
- **Encryption.** Encryption per User at rest is not in this design.

"Admins never read Users' chats" is accurate for the product's surfaces only, and the docs say so.

---

## 5. Admin permissions for what Users may do

**Amended for #395 on 2026-12-12.** Sections 5.1 to 5.3 are the contract #395's slices build to,
after the project manager's rulings on #395's plan (17, "Decided 2026-12-12"). They replace the
earlier draft schema; the draft's key names map to version 1 in the table at the end of 5.1. The
routes are drafted in `docs/gateway/API_REFERENCE.md`, "Users' permissions (#395)", marked planned
until they ship. Everything in this section is behind `multiUser.enabled`.

### 5.1 Where the data lives, and the policy

**Where.** `<dataDir>/admin/user-policy.json`, in the gateway volume, beside the advanced-settings
permission (`admin/permissions.json`).

- **Not in `config.json`.** Neither the Console's raw settings editor nor
  `PATCH /admin/config/<section>` can reach it, so no setting #395 adds can be typed into JSON from
  the Console. Like the advanced-settings permission, it is runtime state, so a config patch can't
  grant it.
- **Writers.** Four, and no others:
  - the `/admin/user-policy` routes;
  - `PATCH /admin/user-agents/<ua-id>`, which writes only
    `overrides.<owner>.perAgent.<ua-id>.rankedRecall` in the policy (its model change writes the
    agent's record);
  - the Agents page's write routes (`POST /admin/agents`, `PATCH /admin/agents/<id>` and
    `DELETE /admin/agents/<id>`, which only clears the agent's entry), the only writers of
    `adminAgentAccess` ("Chosen Users", below the key table). Their `access` field (`"admins"` or
    `"everyone"` today, #683) gains `"chosen"` plus a users list in #534; no new routes are added
    for it;
  - the admin API's routes that remove or uninstall a skill, persona or KB, which remove that id
    from every list in the policy in the same locked write: ids only, always a narrowing, audited.
    This is tidy-up; the control is the install id ("Grants follow the item", below).

  Every write happens under the admin write lock, reads the stored file inside the lock, checks the
  result's shape in full and each id it adds or changes, writes a temporary file and renames it
  (mode 0600), and is audited. Etags: one policy etag for every writer. Before the first write `GET` returns the etag `"missing"`; for an invalid file it returns `null`: Reset is the only policy write accepted, and writes that don't touch the policy still proceed (a `model`-only `PATCH /admin/user-agents`, Agents page moves other than to Chosen, agent create and delete, and removals, which skip the tidy-up, since Reset writes no lists and the install-id rule covers the rest). Otherwise a write sends the `GET`'s etag as `If-Match` (`428` without one; `412`, `stale`, when the policy changed). `If-Match: *` is accepted only on Reset. Every write returns the policy's new etag. The Agents page's write routes and the
  removal routes change only their own entries, inside the lock, and take no policy etag.
- **A marker for "written before".** After the rename succeeds, a write also creates
  `admin/user-policy.written`, so a policy file that later goes missing reads as invalid, not as
  "use the defaults". A crash between the two leaves a valid file and no marker, never a marker with
  no file. Deleting both on the host gives the defaults: host access is the trust boundary (T20).
- **Reading.** Fresh on every User-agent turn, every User write, and every User's chat with an
  Admin agent (which reads only `adminAgentAccess`), with no cache. The file is
  opened without following links, must be a regular file with exactly one name (one hard link), and
  its size is checked on the open file (at most 256 KB) before it is read, as USER.md is read since
  the #140 review. Any refusal reads as invalid (the fail-safe table below).
- **The agent cap moves here.** #391's host-only `multiUser.maxAgentsPerUser` seeds both
  `users.agents.max` and `admins.agents.max` while the policy doesn't set them. The first write puts both
  caps into the file (the seeded values, unless that write sets them). Design decision: the cap's
  range is inherited from `multiUser.maxAgentsPerUser`, which accepts 1 to 1000
  (`MAX_AGENTS_PER_USER_LIMIT`, checked at `packages/mindstone-core/src/wizard/config.ts:310`), so a value that check accepted seeds the file as it is, and none is clamped. The check runs on config writes only; a value a hand edit stored outside the range seeds what main reads from the key (5, `packages/mindstone-core/src/paths/user-agent-index.ts:407-410`). `mindstone doctor` then says the config key is
  ignored and can be removed, and config validation keeps accepting it, so an install mid-upgrade
  doesn't fail. Nothing else #395 adds lives in config.

**The policy, version 1.**

```json
{
  "version": 1,
  "users": {
    "agents":   { "create": true, "max": 5 },
    "models":   { "from": "install" },
    "tools": {
      "memory": true, "todo": true, "kbSearch": true,
      "webSearch": false, "webFetch": false,
      "mcp": { },
      "delegate": { "ownAgents": false }
    },
    "skills":         { "available": [], "builder": true, "sharing": true },
    "personas":       { "available": [] },
    "knowledgebases": { "documents": true, "available": [], "personaKnowledgebases": [] }
  },
  "admins": { "agents": { "create": true, "max": 10 }, "...": "the same keys as users, same defaults" },
  "overrides": {
    "<userKey>": {
      "userId": "<Console user id, set by the gateway>",
      "...any key above, replacing the role's value for this User (merge depth below)...": null,
      "perAgent": {
        "<ua-id>": { "...narrowing keys only...": null, "rankedRecall": false }
      }
    }
  },
  "adminAgentAccess": { "<configured agent id>": { "users": ["<userKey>"] } }
}
```

| Key | Type | Meaning |
|---|---|---|
| `*.agents.create` | bool | May this role or User create agents (`POST /user/agents`). |
| `*.agents.max` | int 1 to 1000 | Cap on agents owned, counted under the agent index's lock. To stop creation, use `create: false`. |
| `*.models.from` | `"install"` or `{ "only": [ids] }` | The models offered at creation, and the bound on the router's picks on every turn (5.2): the install's User choices (#391's rule over #546's list: `routing.availableModels` when it is set, else only `routing.defaultModel`), or a subset of them. |
| `tools.memory` | bool | The agent's own memory: memory search and read, saves (with the scoring done when a memory is saved), `memory_feedback`, MEMORY.md, the agent's own invariants and Ranked Recall. It never turns on background learning or the working note by itself ("Own memory, and the background models", below). |
| `tools.todo`, `tools.kbSearch` | bool | The plan tool; `kb_search`. |
| `tools.webSearch`, `tools.webFetch` | bool | Each web tool separately. |
| `tools.mcp` | map of `"<server>/<tool>"` to a binding, or `false` | A grant per pinned MCP tool, never a wildcard. The binding is `{ schemaHash, url, secret, secretStamp, serverAddedAt }`: the pinned tool's hash, the server's address, the stored secret's name, a stamp of the secret file (its device, inode, size, modification time and change time, read with `fstat`, never its value) and the server entry's `addedAt`. The Console sends only `schemaHash`; the gateway computes the rest at write time. Any mismatch later (the tool re-pinned, the address or secret changed, the secret rewritten under the same name, the server removed and added back) makes the grant inert until the Admin allows it again. `false` is an explicit deny in an override. The gateway binds an entry only when a write adds it, changes its `schemaHash`, or carries `"allowAgain": true` (the Console's "Allow again"); every other entry in the result keeps its stored binding exactly, so a save that resends an inert entry leaves it inert. Any fresh binding is an MCP widening and needs the advanced-settings permission, whatever the before-and-after comparison shows. In a request body an entry is `false`, or an object holding `schemaHash` and, optionally, `allowAgain`; a `state` field is ignored, and any other field is `400`. A fresh binding's `schemaHash` must be the tool's current pin (`409`, `code: "tool_changed"`, otherwise, so the editor reloads). "Allow again" on the MCP page re-binds only the role levels' entries; a User's override entry for the tool is re-bound only on that User's page, and the MCP page's row says how many Users' overrides hold an inert entry for it. Responses show each entry as `{ schemaHash, state }`, where `state` is `granted` or the reason it is inert: never the address, the secret's name or the stamp. |
| `tools.delegate.ownAgents` | bool | The agent may ask its Owner's other agents, and itself for a fresh start (5.3). Admin agents are never targets in #395. |
| `skills.available` | list of Admin skill ids, each stored with its install id | Admin skills offered to User agents. Code-running skills can't be listed (below). |
| `skills.builder`, `skills.sharing` | bool | Read by #397 (Skill Builder in User mode; `skill_share`). Stored, validated and served by #395. |
| `personas.available` | list of persona ids, each stored with its install id | Personas a User may enable on their agents (#398 reads it). |
| `knowledgebases.documents` | bool | The agent's own Documents KB, in recall and `kb_search`. |
| `knowledgebases.available` | list of install KB ids, each stored with its install id | Admin KBs added to the agent's recall and `kb_search`. The install's own `documents` KB can never be listed: it holds the Admin's uploads (4.1 row 10). |
| `knowledgebases.personaKnowledgebases` | list of `{ persona, kb }` pairs, each id stored with its install id | A persona's private KBs added to the agent's recall and `kb_search` (#766), each only while that persona answers the agent's turn (9.4). An entry names one persona and one of its private KBs, never every KB of the persona. Its own key, apart from `knowledgebases.available`: a private KB's id is the persona's, not the install's. An entry whose persona isn't in the same level's effective `personas.available` is refused when written (`422`). An entry whose persona or KB no longer has its recorded install id grants nothing until it is granted again. Granting one needs the advanced-settings permission, as Admin KBs do; granting the persona itself doesn't. Only the KB's own source files are read, and links are refused (4.3). |
| `overrides.<userKey>` | object | One User's override of the role's values. Keyed by the User's key (`consoleSessionKeyPart` of the Console user id, 4.2); the routes name Users by Console user id, and the gateway computes the key and keeps the id in `userId`. When a write knows only the key (`PATCH /admin/user-agents` reads the owner from the agent's record), `userId` is the key decoded, for a key that isn't hashed; a hashed key's entry is listed by key until the per-User page names the id. A request body never names a key. An Admin's own `ua-` agents take overrides and per-agent entries the same way, under the Admin's key. |
| `overrides.<userKey>.perAgent.<ua-id>` | narrowing keys | One agent's narrowing; the keys it may hold are listed under "How the levels compose". Kept apart from the role keys under `agents` (`create`, `max`), so the two never merge. The agent must be owned by that User. |
| `overrides.<userKey>.perAgent.<ua-id>.rankedRecall` | `false` only | The Admin's per-agent Ranked Recall switch (#395 Q3). Kept here, not in the agent's record, so the Owner's switch can't undo it. Removing it (Ranked Recall back on) is free, and like the "off" it is Admin-only and audited. |
| `adminAgentAccess.<id>.users` | list of userKeys | "Chosen Users" for a configured Admin agent (#534): the Users who may chat with it beyond `routing.nonOwnerAgents`. A chosen chat is plain chat (Q3 A), still `non_owner`. Written only by the Agents page's write routes, in the order under "Chosen Users" below. `default` can't be chosen (it is always addressable). The reader ignores an entry whose agent isn't configured. |

**Chosen Users: one writer, and the order of its writes.** `adminAgentAccess` is written only by
the Agents page's write routes (#534, extending #683's `access` field with `"chosen"` and a users list), under the admin write lock, in an order that never leaves an
Admin agent wider than that page shows:
- **To Chosen:** in `config.json`, if `routing.nonOwnerAgents` is unset, set it to every configured
  agent except this one; otherwise remove this id from it. Then write the agent's entry. If the
  policy write fails, the agent is left Admins only, never Everyone, and the response says so.
- **To Everyone** (from Chosen): add the id to `routing.nonOwnerAgents`, then clear the entry.
- **To Admins only** (from Chosen or Everyone): clear the entry first; then, if
  `routing.nonOwnerAgents` is unset (which makes every agent addressable), set it to every configured
  agent, and remove this id. A crash between the two leaves the agent no wider than it was.
- **Deleting an agent** clears its entry in the same locked write, before the config change.
  **Creating one** clears any entry for its id first, so a recreated id starts with no Chosen Users.
- **While the policy file is invalid,** the list can't be read. A move to Chosen is refused
  (`409`, `policy_invalid`). A move to Admins only or Everyone, and creating or deleting an agent,
  change only `config.json`, so narrowing still works. Reset, the only way out of an invalid file,
  writes no list, so no old entry survives, except where the host repairs the file by hand (host
  access, T20).
- **The policy routes carry the stored list over.** A body that omits `adminAgentAccess` keeps it
  (`PUT` and Reset included); a body that names it with another value, or `null`, gets `422`,
  `use_agents_page`. From an invalid file the list can't be read, and `config.json` doesn't record
  who was chosen, so Reset writes none: each formerly Chosen agent stays Admins only (its id is
  already out of `routing.nonOwnerAgents`), and the banner says so before the Admin confirms.
- **Chosen Users widens access, so it needs the permission.** Moving an agent from Admins only to
  Chosen, or adding a User to its list, needs the advanced-settings permission, the same as
  "Everyone" (`agents-write.ts:12-14`: "Everyone" is decided by the `access` field and always needs
  the permission). Moving from Everyone to Chosen narrows access, so it is free, as is removing a User
  from the list or moving to Admins only.
- **Residual:** an entry left by a crash after the first step of "To Everyone" is cleared by the
  next write of that agent's `access` field. Until then it only covers an agent that is already Everyone.

**Not in version 1, on purpose:** `sandbox`, its limits, and `computerUse`. Each would be a
setting that does nothing until #396 or #399. **Amended 2026-12-31 (#396):** #395's reader doesn't
exist yet, so #396 doesn't add a policy key. Users' sandboxed tools are an interim setting instead,
on unless the Admin turns them off (8.6): `multiUser.userSandbox` for the install, and
`admin/user-sandbox.json` for each User turned off. When #395's reader lands, it takes both as its
seed, and its `sandbox` key is the one exception to "absent is off": absent reads on.

**Roles.** The gateway sees two: Admin, and User (any role other than `admin`, so LibreChat
custom roles count as Users). `admins` is a full role level for the Admins' own `ua-` agents, with
the same keys and defaults as `users` except the agent cap. Grants per custom role are later work;
#394 signs the role, which makes them possible.

**How the levels compose.** For a User agent `A` owned by User `U`:

```
granted(A)   = install(A) ∩ (overrides[U] ⊕ role(U)) ∩ overrides[U].perAgent[A] ∩ narrowing(record(A))
effective(A) = granted(A) + ownPrivateSkills(A)
```

- **`install(A)`, the envelope:** what the install has and has turned on, decided only by install
  settings the Admin already controls.
  - Web: `tools.web.enabled`, the `pi-session` route, no `routing.pi.noExtensions`, and the
    classification ceiling.
  - MCP: the tool is pinned and intact, and its binding still matches the registry and the stored
    secret.
  - The plan tool: `tools.todo.enabled`. `kb_search` and KBs: `tools.kbSearch.enabled` and
    `knowledgebases.recall.enabled`.
  - Skills: installed, not disabled, not code-running. Personas and KBs: loadable; never the
    install's `documents` KB. For all three, the item's install id matches the one the grant
    recorded ("Grants follow the item", below).
  - Models: the install's User choices (#391's rule over #546's list).
  - Background learning and the working note: `memory.learning.enabled` and
    `memory.workingNote.enabled` (turning either back on needs the advanced-settings permission, as
    it does today).
  - Delegation: `routing.mode` is `pi-session`, no `routing.pi.noExtensions`, and
    `routing.delegation.enabled` is not false. The install's other delegation settings
    (`routing.delegation.nonOwner`, `routing.delegation.agents`, and each configured agent's own
    delegation switches) are about configured agents and don't gate a User agent asking its Owner's
    agents; the policy's grant does.

  `tools.web.audiences` and `tools.todo.audiences` stay settings for Admin agents. A User agent's
  access comes from the policy.
- **`overrides[U] ⊕ role(U)`:** the role's values, with what the User's override sets replacing
  them. Merge depth:
  - an override replaces a scalar or a list whole (`skills.available`, `models.from`,
    `knowledgebases.personaKnowledgebases`);
  - `tools.mcp` merges per tool: an override entry replaces the role's entry for that tool, and
    `false` denies it;
  - nested objects (`tools`, `skills`, `agents`, `knowledgebases`) merge per key down to those
    leaves;
  - `perAgent` is never merged into the role object.
- **`overrides[U].perAgent[A]`:** narrowing only. The keys it may hold: the `tools` booleans
  (`tools.delegate.ownAgents` included) and `tools.mcp` entries, `false` only; `skills.available`,
  `personas.available`, `knowledgebases.available` and `knowledgebases.personaKnowledgebases`, each
  intersected with the User level;
  `knowledgebases.documents`, `false` only; and `rankedRecall`, `false` only. A key not set leaves
  the User level as it is, so an empty `tools.mcp` narrows nothing. Any other key, or a value that
  would widen, is refused when written (`422`, `would_widen`); one edited in by hand is ignored,
  and `mindstone doctor` names it.
- **`narrowing(record(A))`:** the agent's own record narrows. Ranked Recall is on only when the
  record allows it, the Admin's per-agent switch isn't `false`, and `tools.memory` holds; from #398,
  `enabledPersonas` narrows too.
- **`ownPrivateSkills(A)`, added after the intersection:** #397's per-agent choice of the Owner's
  private skills (9.1). They live in the User's own folder, outside the install, so they are not
  intersected with it. They are added only while `skills.builder` holds, and only after the
  code-running drop below. #395 defines this seam with an empty list; #397 fills it.

**Every level can only narrow, with one exception.** The role level, the per-agent level and the
agent's record each narrow what they are given. The one level that may grant more than the role's
default is a User's override, so the Admin can give one User web search without giving it to every
User. Even that stays inside the install envelope: no level grants what the install doesn't have,
or has turned off. (This replaces the draft's "the most specific level wins, but it can never grant
beyond the User level".)

**Own memory, and the background models (#395 Q1, ruled 2026-12-12).**
- `tools.memory` on gives a User's agent the memory tools and the scoring done when a memory is
  saved, over its own memory only.
- Every path that sends a User's turn to a background model follows an install switch (in the
  envelope above) as well as the policy; `tools.memory` alone never turns one on:
  - background learning follows `memory.learning.enabled`;
  - the working note follows `memory.workingNote.enabled`;
  - the recall check follows `memory.recallCheck.enabled` and a decision model being set, as it
    does today for a User agent's own turn, and runs only while Ranked Recall is on for that agent.
- Test requirement, one case per path: with the install's learning off and the policy's
  `tools.memory` on, no User turn reaches the learning model; with the install's working note off
  and `tools.memory` on, no User turn reaches the working-note model; with the recall check off and
  `tools.memory` on, no User turn reaches the decision model for a recall check.
- **Turning own memory back on is not a memory widening.** When the Admin turns `tools.memory` back
  on, or removes their per-agent Ranked Recall "off", the agent returns to the approved default
  (both are on for Users' agents) and reads only its own memory and Documents, plus Admin KBs the
  policy already grants, so it grants nothing new and needs no advanced settings. Both switches stay
  Admin-only and audited. #395 Q1's memory widening means memory beyond the agent's own (shared or
  Admin memory); version 1 has no key for it, and a key that adds it will need the permission.

**`memory.autoRecall` is a creation default, not an envelope term.** For a `ua-` agent,
`memory.autoRecall` (on when absent) sets only the starting value of the agent's own Ranked Recall
switch, and only when the create request doesn't set `rankedRecall` (`user-api.ts:351-352`); a later change to it changes no existing
agent. A turn follows the agent's own `capabilities.rankedRecall` (`user-agents.ts:104-106`,
`index.ts:4237`), which the Admin's per-agent "off" and `tools.memory` can narrow, as above.
**Open item, not designed here:** stopping Users from turning Ranked Recall on would be its own
policy key; version 1 has none.

**Personas bring only their text (#395 Q1).** On a User's agent, a persona's own lists (its
`skills`, its `knowledgebases` and its workflow steps' KB lists) are intersected with the User's
skill and KB grants, and a persona that lists none brings none, never "every installed". Personas
list no tools. So a persona adds its text and nothing the User's other grants don't already allow.
Its private knowledge bases reach a User's agent only through their own grant
(`knowledgebases.personaKnowledgebases`, #766), which needs the advanced-settings permission. That is
why granting a persona needs no advanced settings. On a User's agent the answering persona can only be
the one the agent has enabled (9.4) that the User's grants still allow (`personas.available`). A
persona named by the request, a workflow step, a route rule or `personas.active` that isn't that one
is not loaded: the enabled persona answers, or none does. Every list a persona or a workflow step
carries (skills and KBs) is intersected with the User's grants.

**Skills on a User's agent.** Decided: the built-in `qa` skill is on for `ua-` agents by default, and the
Admin can remove it (matching #462). It isn't on yet. Until the build that turns it on lands, a User
agent's turn has only the Admin skills the policy grants (none by default), and with none granted it
keeps main's empty skill list. The grant filter on every skill surface (the design rule below) ships,
with its own named mutation row, in the first change that can make a User agent's list non-empty:
#395's `skills.available`, or the `qa` build if that lands first. The `qa` build must also specify, and
test with named mutation rows: (a) how the grant binds to the `qa` folder that default seeding
installed, never to an Admin skill with the same id; (b) whether Reset then needs the permission.
Every other Admin skill is on only when granted.

Design rule: for a `ua-` agent's turn, each skill surface answers an id outside the User's grants exactly
as that surface answers an id that doesn't exist. The surfaces are the prompt's "Available to turn on"
catalog, `skill_describe` and `skill_load`, including each of main's four states that confirm a skill
exists (`off`, `outside_list`, `disabled`, `not_installed`). No Admin-only name, group or count appears;
where something needs a grant, the text reads "ask your Admin to grant it" and names nothing else.

Main enforces this today only through the empty skill list (`core/skills/prompt.ts:331-334`,
`core/skills/describe-tool.ts:58`): a User agent's list is empty, so each surface answers as if no
skill exists, and `skill_load` isn't offered on a `ua-` turn (`packages/mindstone-gateway/src/skill-tool.ts:54-57`).

**Code-running skills stay away from Users' agents until #396.** A skill is text-only only when
`skill.json` and `SKILL.md` are present and readable, every other entry under its folder (at any
depth) is a directory or a regular file, never a link, and every regular file is named `*.md`,
`*.txt`, `*.json`, `*.png`, `*.jpg`, `*.jpeg`, `*.gif` or `*.webp`, with no file #403 defines as
code. `.DS_Store` and the skill writer's own temporary names are ignored, and `.mindstone-install.json`
("Grants follow the item", below) is an ordinary text file to this check. Every other skill is
code-running:
- a grant naming it is refused (`422`, `skill_runs_code`, naming the file);
- every turn drops it from every list a User's agent reads (the skills block, `skill_load`, a
  persona's skills, a delegated child's skills, the Owner's private skills), whatever the policy
  file says, so a skill that gains a file after it was granted is dropped too.

#403's checks for skill files live in `core/skills/code.ts`, and any code keeping or serving skill
files outside the skill's folder calls them. The drop lifts only when #396 gives each agent its own
sandbox **and** #403's mount shows each agent only the files of the skills it is granted. Built-in
skills are text-only. Configured Admin agents load code-running skills as today; an Admin's own `ua-` agents follow
the User rule. A pack skill with
other data files (YAML, CSV or HTML, say) is hidden from Users, and the refusal names the file.

**Fail-safe reading.** "Never more" means: nothing a User agent gets can exceed what a valid policy,
as the Admin last set it, grants.

| State of the file | Effective policy | Console | Doctor |
|---|---|---|---|
| Missing, and the marker is absent (never written) | The defaults (5.3) | Normal page | Nothing |
| Missing but the marker is present; unreadable; not JSON; over 256 KB; a link; more than one name; `version` not 1; or any known key of the wrong type | **Chat only.** No tools, no learning, no working note, no Ranked Recall, no skills, no Admin KBs, no new agents. Existing agents still answer. Chosen Users can't be read either, so each Admin agent falls back to its `routing.nonOwnerAgents` access. | A banner naming the problem, and "Reset to defaults" (classified like any write, measured from chat only; with version 1's defaults it needs no permission) | Error `userPolicy.invalid` |
| Unknown keys, known version | Known keys read; unknown ones ignored (they never grant) | A note listing them | Warning |
| A per-agent key that would widen | Ignored | Shown as "has no effect" | Warning |
| An id that names nothing any more ("Dangling ids") | That grant is ignored | Listed as dangling | Warning |

Chat only is below every valid policy, because a valid policy can only add to it. So an invalid
file can't bring back a grant the Admin removed, such as memory turned off to keep User turns away
from the background decision model. The file only becomes invalid through the host (T20); the
gateway's own writes are validated first.

**Dangling ids.** Ids are checked only where a write adds or changes them (`422`, `unknown_id`), as
the admin API checks only an agent description a change sets. An id already stored that no longer
names anything (a skill, persona or KB removed, an MCP tool unpinned, a model off the install's
list, an agent deleted) grants nothing, is reported (`problems`, kind `dangling`; a doctor warning),
and never blocks a write; removing it is free.

**Grants follow the item, not just its id.** A skill, persona or KB grant is bound to the item's
install identity, checked where grants are read, as MCP grants are bound to the tool:
- Every product path that installs or creates a skill, persona or KB (the admin API, the CLI, a
  shared skill's approval, pack install) writes a random install id into a small file in the item's
  folder, `.mindstone-install.json`, which goes when the folder goes. Install paths always write a
  fresh id, replacing any `.mindstone-install.json` the source carried, and pack validation refuses
  an archive that contains that file name at any depth, so the name is reserved. The reader never
  accepts the value `builtin` from a file: that identity belongs only to skills that come from code.
  The file is `{ "installId": "<id>" }`: 8 to 128 letters, digits, hyphens and underscores (a random
  UUID fits). A reader refuses any other shape, a link, a file over 4 KiB and the value `builtin`.
- The file is ordinary text to the rest of the product: it passes the code-running check (a regular
  `.json` file), and KB recall never indexes it (only markdown files are indexed, and dotfiles are
  skipped). No other rule should treat it as unexpected, or every granted item would be hidden.
- The policy stores, beside each id it lists, the install id it was granted under. The gateway
  records it when a write adds the id or carries "Allow again", first writing one for an item that
  has none (one made by hand on the host).
- At turn time a grant applies only when the item's current install id, read without following
  links, matches the recorded one. An item removed by any path (the CLI's `mindstone skill
  uninstall`, pack uninstall, the host) and created again under the same id has a new install id, or
  none, so the old grant is inert: shown like an inert MCP grant, with "Allow again", which is
  classified like a new grant of that kind (skills and KBs need the advanced-settings permission;
  personas don't).
- It fails closed: an item with no install id, or a different one, is never granted. An install path
  that misses the file (a pack update that replaces the folder and can't keep it, say) can only hide
  the item from Users until it is allowed again, never expose one.
- Built-in skills come from code, not a folder, and have the fixed identity `builtin`; an installed
  skill under a built-in's id has its own install id, so a grant of the built-in doesn't carry over.
- Editing an item in place keeps its install id, which is right: it is the same item.
- **Residual:** copying an item's whole folder on the host copies its install id (host access, T20).

Why a new file: none of the existing metadata identifies one install. A skill's `createdAt` in
`skill.json` is optional, and in a pack it is written by the pack's author, so a copy or a new skill
can carry the same value. `kb.json` holds only `id`, `name` and `version`. A persona's
`metadata.json` has a timestamp on some paths and none on others. A random id in its own file,
written only at install, changes exactly when the item is replaced.

**#288.** Its per-tool "allow for all users" on the MCP page writes `users.tools.mcp` entries.

**The draft's names, mapped.** Section 15's J19 and the issue text in section 19 keep the draft
names; read them through this table.

| Draft name | Version 1 |
|---|---|
| `users.canCreateAgents` | `users.agents.create` |
| `users.maxAgentsPerUser` | `users.agents.max` |
| `admins.maxAgents` | `admins.agents.max` |
| `tools.kb_search`, `tools.web_search`, `tools.web_fetch` | `tools.kbSearch`, `tools.webSearch`, `tools.webFetch` |
| `tools.delegate` | `tools.delegate.ownAgents` |
| `tools.mcp."<server>/<tool>": false` | `tools.mcp."<server>/<tool>"`: a binding, or `false` |
| `skills.adminSkillsAvailable`, `skills.skillBuilder` | `skills.available`, `skills.builder` |
| `documents.enabled` | `knowledgebases.documents` |
| `overrides.<userKey>.agents.<agentId>` | `overrides.<userKey>.perAgent.<ua-id>` |
| `sandbox`, `computerUse` | not in version 1; `sandbox` is #396's interim setting until #395's reader (8.6), `computerUse` is #399 |

### 5.2 Enforcement at the gateway

- **Every turn.** `capabilitiesForTurn` reads the policy fresh, as each chat request loads the
  config fresh, with no cache. It returns `effective(A)` (5.1) as one frozen object, read once per
  turn and passed to every surface: tools, skills, personas, KBs, delegation and Ranked Recall.
  Ungranted tools are never offered, so a call is Pi's unknown-tool error, the mechanism the save
  tools use (`agent-saves.ts:13-14`). A User agent's turn always carries explicit skill and KB
  lists (`[]` when nothing is granted), never "absent means every one". An Admin agent's turn
  takes no capabilities from the policy and is unchanged; a User's chat with an Admin agent reads
  only `adminAgentAccess`, to decide whether that User may address it.
- **Only owned agents in a User's store.** A User's store runs only `ua-` agents whose record its
  owner owns. A configured agent's id there gets the same 404 as an id that doesn't exist.
- **An unsigned caller.** #394 has shipped. With `multiUser.enabled` on, a request that sends
  identity headers with no signature gets `401 identity_signature_required`, and one whose signature
  doesn't verify is refused with the other `identity_signature_*` codes (`401`, `403` for
  `identity_signature_scope`) or `503 identity_replay_cache_full`; a request carrying a `request`
  signature whose body is over the limit gets `413 request_too_large` before its signature is verified (after the header is parsed and its scope is checked against the route).
  All of this happens before any route runs
  (`user-api.ts:10-13`, `identity-signature.ts:461-482`), so the policy only ever sees a
  signed owner. There is no second guard for an unsigned caller.
- **Every user route.** `/user/*` routes check ownership and the policy (for example
  `agents.create`, the model choices and `agents.max` on create). On `POST /user/agents` the order
  is main's: the model's `422` comes before the cap's `409` (`user-api.ts:342-343`, then `:359`).
- **Every surface.** The per-turn capability object applies to every User-agent turn, whatever the
  surface: the Console, Teams or any other connector. Reaching a User agent from a connector is
  separate work: #491 maps a Teams sender to a User and then to that User's `ua-` agents. Until that
  ships, connector turns run as the install's agent and never reach a User agent.
- **The router (#477, decided 2026-12-10).** Each User agent has a routing switch, which the User turns
  on or off, and a default model: the one the User picked at creation, which stays locked. With the
  switch off, every turn uses the default model. With it on, the router picks per request from the
  allowed set and falls back to the default model. The allowed set is the install's offered models that
  are also in `models.from` as the policy reads it on that turn (its per-User level included): the
  router picks only from those, never from the install's wider list or a model the Admin has since
  removed from `models.from`. The fallback is the agent's default model even when the Admin has since removed it from `models.from`; the Admin changes the default only with the model change below (Q21). Helpers are routed first; Auto for the agent's own turns comes later, once routing
  quality is measured. So "locked at creation" (4.2) means the default model, not every request. The
  Admin's model change on `PATCH /admin/user-agents` (Q21, for example a retired model) is a separate
  rule and changes the default model only.
  **Decided 2026-12-30 (#477):** the User can turn the routing switch on or off after creation.
  The default model stays locked: changing the switch doesn't change it, and only
  the Admin's model change (Q21) does. A change applies from the next turn (below).
- **Never only in the UI.** The Console reads `GET /user/capabilities` to hide what is not
  granted, the same split as `MindStoneAdminRoute.tsx:41-48`. It is display only; the gateway
  enforces.
- **When changes apply.** On the next turn. **Amended 2026-12-12:** a running turn keeps its tool
  list, except that each call of an outbound tool (web search, web fetch, an MCP tool, delegation)
  checks the policy again, and that check may only remove: a call goes ahead only when both the
  turn's frozen grant and the current policy allow it. A call already in flight completes. Memory
  and the plan touch only the agent's own data and are not re-checked mid-turn.

### 5.3 Defaults (decided with Q5, Q6 and Q8; amended 2026-12-12)

These apply when the policy file is missing (and was never written) and to any key it doesn't set.

| Setting | Default | Why |
|---|---|---|
| Users can create agents | on, up to 5 each | The spec, with many agents per User. The cap guards disk and index count (Q5). |
| Admins can create agents | on, up to 10 each | The draft's `admins.maxAgents`. #391's plan caps every owner at 5, so this is the one default that differs from #391's. With `multiUser.maxAgentsPerUser` set, it seeds both caps (5.1). With it unset, the Admins' cap goes from 5 today (`user-agent-index.ts:402-403`) to 10: a change in behavior that gets a CHANGELOG line when it ships. |
| Models | the install's User choices | #391's rule: `routing.availableModels` (#546) when it is set, else only `routing.defaultModel` (Q19). #546 alone reads an unset list as every model. |
| Memory tools on own agent | on | Own memory. Background learning and the working note also need the install's switches (5.1). |
| `todo`, `kb_search`, own Documents | on | Touch only the User's own agent. |
| Ranked Recall | on, per agent | The agent's own switch (4.2). The Admin's per-agent "off" is an exception, not the default (#395 Q3). |
| `webSearch`, `webFetch` | off | #288 opt-in; `owner`-only today (`web-tools.ts:4`). |
| MCP tools | off, per tool | #288; the calls use org credentials (T7). |
| Sandbox | on in per-agent mode, with shell tools In the sandbox; off per User or install-wide | Amended 2026-12-31 (#396): an interim setting, not a policy key (8.6). |
| Computer use | off; not a policy key until #399 | Section 10. |
| Delegation | off; grantable among the User's own agents only | Amended 2026-12-12 (#395 Q5), below. |
| Admin personas, skills, KBs | none available | The Admin chooses (Q8). |
| Skill Builder, sharing | on (no effect until #397) | The spec. |
| Chosen Users | none | An Admin agent's audience is chosen on the Agents page (#534). |
| Admins' own `ua-` agents | the same grants as Users' agents | `admins` is a role level of its own, so "per role" covers both roles. |

**Delegation for Users' agents (amended 2026-12-12, #395 Q5).** The draft said delegation among a
User's own agents was later work. It is now off by default and grantable
(`tools.delegate.ownAgents`):
- A User's agent may ask only its Owner's other agents, and itself for a fresh start. Each target
  passes the ownership check. Configured Admin agents are never offered.
- The child runs with the asking agent's audience (`agent_owner`, never `owner`), in the **asking
  agent's** store, with capabilities that are the asking agent's intersected with the target's, so
  never more than the asker has.
- It answers with the target's identity (its IDENTITY.md and USER.md, read from the target's own
  store after the ownership check) and the target's locked model, **over the asking agent's memory,
  Documents and plan**, never the target's. The delegate tool's description says so.
- In a User's store, a turn's identity comes only from the owned-record loader; any other loader's
  USER.md is stripped for `agent_owner`.
- The install's `routing.delegation.enabled: false` turns it off for Users' agents too.
- Children of Users' agents share the gateway-wide delegation pool (`maxConcurrentTotal`), so Users'
  agents can delay the Admin's delegation. That is not a grant past the policy; a pool per User is a
  follow-up if it shows up in use.

Asking agents the Admin publishes (the delegation form of Q3 C) is not in #395: it is #553, which
carries the rulings it still needs (whose memory and identity apply; the Admin's persona and model).

---

## 6. Sign-in providers and workload identity, pluggable

### 6.1 Principles

- **Local accounts stay the default.** A sign-in provider is an option the Admin turns on.
  Nothing in sections 4, 5, 8 or 9 depends on one.
- **Providers sit behind interfaces.** One interface for sign-in, and one for workload identity
  (model endpoints and integrations). Microsoft is the first provider of each. Google and AWS come
  later. No Entra-specific assumption sits outside its provider.
- **The gateway's trust stays the same.** It trusts the Console's forwarded identity
  (section 14), whichever provider signed the person in.

### 6.2 What LibreChat already has

- **OpenID strategy.** `console:api/strategies/openidStrategy.js`, with
  `console:packages/api/src/auth/openidRoleSync.ts`. It turns on only with `ALLOW_SOCIAL_LOGIN`
  (`console:api/server/index.js:390-391`) and with client id, PKCE or secret, issuer, scope and
  session secret set (`console:api/server/socialLogins.js:111-118`). It reads one issuer from
  `OPENID_*`, so it serves **one OpenID provider at a time**.
- **Required role.** `OPENID_REQUIRED_ROLE` is a comma-separated list, checked first. A sign-in
  is refused unless one value is present at the configured claim path
  (`openidStrategy.js:609-663`). This role gate, with `registration.allowedDomains`
  (`openidStrategy.js:576`), is the **only gate** on who may have an OpenID account; a new
  account is created for anyone who passes (`openidStrategy.js:675-692`). It runs **before** the
  admin mapping, so the list must hold both the Users value and the Admins
  value. Azure group overage is resolved through Microsoft Graph (`:630-643`).
- **Admin mapping.** `OPENID_ADMIN_ROLE`, with its path and token kind, makes the user ADMIN. An
  ADMIN whose value is gone is demoted at that sign-in (`openidStrategy.js:708-750`). Generic role
  sync never changes an existing ADMIN (`:754-763`; `openidRoleSync.ts:101`).
- **New accounts.** A new OpenID user gets USER (`openidStrategy.js:679-692`). The provider's
  object id is stored as `idOnTheSource` (`:701`). The first-user-is-admin rule does not apply.
- **An existing local account with the same email is refused.** A user found by email whose
  `provider` is not `openid` fails with `AUTH_FAILED`
  (`console:packages/api/src/auth/openid.ts:251-264`). Turning a provider on for an install whose
  accounts were made with `create-user` therefore needs a relink step first (section 13).
- **Session length.** By default, sessions last 15 minutes and refresh tokens 7 days
  (`console:.env.example:891-892`).
- **Other strategies.** Google and the other social strategies sign people in but map no roles.
  SAML and LDAP exist upstream; their role mapping is not checked here.
- **The fork adds nothing** for OpenID or any provider: no config, docs or journey. It sets
  `ALLOW_SOCIAL_LOGIN=false` (`console:mindstone/.env.example:20-21`).

### 6.3 The sign-in provider interface (Console side)

A provider is a record the Admin creates in a new Console page, **Sign-in** (proposal). It is
stored without its secret in `<dataDir>/admin/sign-in.json`. The client secret is write-only:
the Console never shows it again, and it goes only to `console.env` (7.4).

```json
{
  "kind": "entra | google | aws-cognito | oidc",
  "enabled": false,
  "issuer": "https://...",
  "clientId": "...",
  "clientSecret": "(secret, see 7.4)",
  "usePkce": false,
  "roles": { "tokenKind": "id", "claimPath": "groups", "userValues": ["..."], "adminValues": ["..."] },
  "localSignIn": "on | breakglass | off"
}
```

**Each kind fills defaults and checks its own rules.** The rendering step writes LibreChat's
`OPENID_*` values: `OPENID_REQUIRED_ROLE` is the union of `userValues` and `adminValues`, and
`OPENID_ADMIN_ROLE` is `adminValues`. They are applied through the host agent (7.3).

| Kind | Renders to | Issuer | Who may sign in | Role source | Status |
|---|---|---|---|---|---|
| `entra` (first) | LibreChat OpenID strategy (`OPENID_*`) | `https://login.microsoftonline.com/<tenant id>/v2.0` (a single tenant) | the Users and Admins values (union) | `groups` (object ids) or `roles` (app roles, Q15) | First provider. Untested in this fork (6.4). |
| `aws-cognito` (later) | OpenID strategy | the user pool's issuer | the Users and Admins groups | `cognito:groups` through the generic claim path | Inference from the generic strategy; not tested. |
| `google` (later) | OpenID strategy, with Google's issuer | `https://accounts.google.com` | the Workspace domain: `OPENID_REQUIRED_ROLE_PARAMETER_PATH=hd`, `OPENID_REQUIRED_ROLE=<domain>`, plus `registration.allowedDomains` | Google's tokens carry no groups. Roles are set in the Console (Q18 A) or read from Google's directory (Q18 B, new code). | Not tried. |
| `oidc` | OpenID strategy | any | configured values | configurable claim path | Same mechanism as `entra`. |

**Never render a provider with an empty required-role list.** With no required role, the OpenID
strategy creates an account for anyone the issuer signs in (`openidStrategy.js:675-692`). The
Console refuses to save such a record.

**Google is rendered through the OpenID strategy, not LibreChat's Google strategy.** The Google
strategy has no role or domain gate beyond `allowedDomains`, and its accounts use
`provider: "google"` (`console:api/strategies/socialLogin.js:98-105`). Going through OpenID
keeps one gate and one relink path. The cost is that Google then takes the single OpenID slot.

**One OpenID provider at a time.** LibreChat reads one issuer, so the Console offers one OpenID
provider at a time. Several would mean changing LibreChat's strategy registration, and is not
designed here.

**Entra specifics** (inside the `entra` kind only):

- The app registration: web redirect URI `https://<public address>/oauth/openid/callback`.
- A groups claim carries group **object ids**, not names.
- Assigning app roles to groups needs Entra ID P1 or higher. Assigning them to individuals does
  not.
- Overage past 200 groups needs Graph access (`OPENID_GRAPH_SCOPES`,
  `console:.env.example:1076`).
- `DOMAIN_SERVER` must be on HTTPS, since the callback is built from it
  (`openidStrategy.js:947`).

**Mapping to the gateway's headers.** Nothing changes on the wire. `x-mindstone-user-id` is the
LibreChat user id, and `x-mindstone-user-role` is LibreChat's role, which the provider's mapping
sets at sign-in.

### 6.4 What is verified and what is untested

| Item | State |
|---|---|
| Role placeholder after a role change | **Verified:** `req.user` is reloaded per request (`jwtStrategy.js:38`), so the header follows the database. The database role changes only at a sign-in. |
| Existing local account with the same email | **Verified:** refused (`openid.ts:251-264`); relink needed (13). |
| Required role checked before admin role | **Verified** (`openidStrategy.js:609-663`). |
| A real Entra tenant end to end | Untested. |
| Group overage through Graph | Untested. |
| Whether a refresh re-reads claims, or only an interactive sign-in does | Not verified. The demotion code is in the sign-in callback (`openidStrategy.js:746-750`). |
| Email sign-in beside a provider (`ALLOW_EMAIL_LOGIN`) | Untested. |
| Sign-out and the provider's end-session redirect | Untested. |
| AWS Cognito and Google | Not tried. |

### 6.5 Group drift

When someone is removed from the Admins group, the demotion happens at their next sign-in (6.2).
Until then, with the default refresh lifetime of 7 days (`console:.env.example:892`), they keep
ADMIN. Q11 has the options.

When someone is removed from every allowed group, their next sign-in is refused, but a live
session is not ended. This is an inference from the same code.

### 6.6 The workload identity provider interface (gateway side)

**What exists today.** The enterprise provider form already lists a keyless option as "planned"
for each cloud:

- Azure: "Microsoft Entra ID / managed identity" (`packages/mindstone-core/src/provider/enterprise.ts:67`);
- Bedrock: assume an IAM role (`:82`), and access keys, also planned (`:83`);
- Vertex: workload identity federation (`:98`).

The Azure key reaches the embedder as an `api-key` header (`enterprise.ts:461-464`). Chat goes
through Pi's `azure-openai-responses` provider, which takes a key
(`MICROSOFT_TENANT_INTEGRATION_DESIGN.md` §2, W2).

**One interface (proposal):**

```ts
interface WorkloadCredentialProvider {
  kind: "azure-managed-identity" | "azure-workload-federation" | "azure-certificate"
      | "aws-instance-role" | "aws-assume-role" | "gcp-workload-identity";
  // Returns what a request needs: a Bearer token for Azure, signed-request credentials for AWS,
  // an access token for Google. Cached per audience and refreshed before expiry.
  credentialsFor(audience: string): Promise<Credential>;
}
```

- **Model endpoints.**
  - Azure is first. A wrapper gives Pi's `azure-openai-responses` provider a token provider in
    place of a key, and the embedder sends Bearer. The audience is the one W2 settles
    (`MICROSOFT_TENANT_INTEGRATION_DESIGN.md` §2 W2, §5).
  - Token sources: a managed identity on an Azure VM or Container App; or workload identity
    federation, or a certificate, for a server outside Azure. No client secret is stored
    (`MICROSOFT_TENANT_INTEGRATION_DESIGN.md` D2).
  - Bedrock (role) and Vertex (workload identity) come later, behind the same interface.
- **Integrations.** Connectors (`docs/operations/CONNECTORS.md`, #16) ask the same interface for
  credentials by audience. Microsoft Graph (mail, Teams) is first, matching the tenant design's W4
  token module ("cached per audience"), which this design adopts rather than adding a second one.
  Google and AWS integrations later reuse the interface.
- **Two deployments side by side.** The tenant design's Digital Employee keeps a channel's memory
  as the employee's (D4). A connector turn runs as the agent that owns the connector, normally an
  Admin agent, so D4 is unchanged.

---

## 7. Browser access, turned on by the Admin

### 7.1 Today

Both ports are published on loopback only. A TLS reverse proxy is added by hand
(`deploy/docker/compose.yml:25-26`, `:86-89`, `:168-170`; `docs/operations/STACK_DEPLOYMENT.md:42-81`).
Sign-in needs HTTPS, because the session cookies are `Secure` (`STACK_DEPLOYMENT.md:46`).
Changing `console.env` needs `docker compose up -d` (`STACK_DEPLOYMENT.md:81`).

**Scope.** This section covers the stack install (`install-stack.sh`). Native installs keep the
manual proxy in `STACK_DEPLOYMENT.md` §3 and `console:README.md:155-157`.

### 7.2 Which proxy

| Option | For | Against |
|---|---|---|
| **Caddy** (proposed) | Automatic certificates built in; takes an uploaded certificate; small config; already documented (`STACK_DEPLOYMENT.md:57-63`) | One more image to pin and update |
| nginx | In the console repo already (`console:client/nginx.conf:92-106`, HTTPS commented out) | Needs certbot for automatic certificates; buffering must be right for streaming (`STACK_DEPLOYMENT.md:65-79`) |
| Traefik | Automatic certificates | Usually reads the Docker socket. The internet-facing proxy must never hold it; in this design the engine guard (8.3) is its only holder. |

**How Caddy fits the stack:**

- It runs as compose service `proxy`, under a `web` profile that is not active at install, so a
  fresh install stays loopback-only.
- It joins a new `edge` network with the Console only, never `app` (the gateway) or `db`.
- It publishes 443, and 80 only for the certificate challenge and the redirect.
- Its `/data` (certificates, ACME account) is a named volume.

**The profile must survive updates.** `install-stack.sh` overwrites `COMPOSE_PROFILES` when
`--with-ollama` or `--without-ollama` sets the Ollama mode (`install-stack.sh:663-668`, written at
`:819-823`). The updater re-runs the installer. The installer must keep `web` in both cases.
Issue 1 changes that.

### 7.3 How the Console triggers the change safely

The Console cannot restart its host and holds no Docker socket. The stack already has a host
agent: the #322 updater. An Admin's request goes into the gateway's data folder. The updater, run
every minute by launchd or a systemd user timer as the install's user, reads it with the host's
Docker, checks it, applies it, health-checks and rolls back. Its status comes back read-only
(`packages/mindstone-gateway/src/update-apply.ts:1-11`; `deploy/updater/mindstone-updater.sh:1-19`;
`install-stack.sh:64-68`; `compose.yml:61-62`, `:84-85`).

**The host agent becomes the default for new stack installs** (proposal), since browser access
and sign-in settings need it. Per-agent sandboxes do not use it: they use the sandbox manager and
the engine guard (8.3), because a start must take seconds. `--without-updater` still opts out.
Without it, the Console shows the exact command for each change, as the Updates card does (#357).

Browser access is a second request type:

1. **The Admin's form.** Public host name; certificate mode (automatic or uploaded); the uploaded
   certificate and key (PEM).
2. **Gateway checks** (`POST /admin/web-access`, advanced settings, audited):
   - the host name is a valid DNS name;
   - for an upload: the key matches the certificate, the names cover the host name, the
     certificate is in date, and the chain is complete.

   It then writes the request (7.4).
3. **The host agent:**
   - takes the request, removes it at once, and checks it again with its own rules;
   - backs up `console.env`, the Caddyfile and `.env`;
   - writes `DOMAIN_CLIENT` and `DOMAIN_SERVER` (`STACK_DEPLOYMENT.md:48-53`), the Caddyfile and
     the certificate files (host folder, mode 600, mounted read-only into Caddy), and keeps
     `COMPOSE_PROFILES` with `web`;
   - runs `docker compose up -d proxy console`.
4. **Health checks from the host:**
   - Caddy is running;
   - a TLS handshake to the public name on the host's address shows the expected certificate;
   - `https://<host>/api/config` answers through the proxy;
   - the sign-in page loads.
5. **Rollback.** A failed check restores the backups, runs `docker compose up -d` again (stopping
   the proxy if it was off), checks the loopback Console, and records `rolled_back` with the step
   that failed.
6. **Off** is the same request with `mode: off`.

The Console warns before confirming that the Admin will sign in again at the new address.

### 7.4 Secrets in host-agent requests

The TLS key, and a sign-in provider's client secret (6.3), pass from the Console through the
gateway's data volume to the host agent. They:

- are written to a separate file, mode 600;
- are removed when the host agent picks the request up;
- are left out of the updater's backup of the gateway volumes (`mindstone-updater.sh:14`);
- are never logged, audited or echoed.

They end up only in `console.env` (mode 600, `compose.yml:9-10`) or the certificate folder.

### 7.5 Certificates

| Mode | Works when | Notes |
|---|---|---|
| Automatic (ACME HTTP challenge) | The name resolves publicly to this server and port 80 is reachable | Renewed by Caddy. Many internal servers can't meet this. |
| Automatic, internal ACME directory | The enterprise CA speaks ACME | A setting for the directory URL. Untested. |
| Uploaded | Any network | The Console warns 30 days before expiry (proposal). |
| DNS challenge | Public DNS with an API | Needs DNS credentials. Not in issue 1. |

### 7.6 Checking sign-in from another machine

The host checks prove the proxy and the certificate. They cannot prove that another machine
reaches the server, so the Console adds a guided check:

1. It shows a one-time link and QR code, `https://<host>/mindstone/access-check/<nonce>`, valid for
   15 minutes.
2. The Admin opens it on another device and signs in.
3. The page records success when the request arrives through the proxy, from an address other
   than the server's own, with a valid session.
4. After that sign-in, the server checks that the `Set-Cookie` it sent marked the session
   cookie `Secure`, and that the cookie came back over HTTPS.

The result ("Signed in from another device at <time>, from <address>") is kept in the web-access
status. A failure names the step that failed: name resolution, TLS or sign-in. The nonce works
once.

### 7.7 Security of exposing it

- **What is reachable.** Only the Console. The gateway, MongoDB (`--noauth`, `compose.yml:214`)
  and Meilisearch stay on networks the proxy does not join.
- **Accounts.** Self sign-up stays off (`STACK_DEPLOYMENT.md:85`). With local accounts, the Admin
  makes each account. Forcing a password change at first sign-in is a proposal, built later
  (4.4).
- **Proxy settings.**
  - `TRUST_PROXY=1` matches one hop (`STACK_DEPLOYMENT.md:55`).
  - TLS 1.2 or later, and HTTP redirects to HTTPS.
  - HSTS is a setting, not forced.
  - Caddy's admin endpoint is off.
  - The body limit stays 50 MB (`STACK_DEPLOYMENT.md:77`).
- **Sign-in rate limits** are LibreChat's. Not verified in this fork; issue 1 checks them.
- **Address allow-list.** An optional one (Caddy `remote_ip`), off by default.
- **Exposure widens every threat in section 14.**

---

## 8. A sandbox per agent

**A prerequisite that ships first.** A separate, small item is already in progress: an
Admin-configurable shell tools control in the Console, with three settings: **Off**, **Sandbox**
or **On-server**. The per-agent sandbox below builds on top of it. That item is not one of this
epic's issues.

### 8.1 Today

- **One sandbox container** on an internal network with no route out except the egress proxy.
  It runs as uid 1000 with a read-only root, no capabilities and no new privileges, with limits on
  memory, CPU and processes (`deploy/docker/compose.yml:121-153`, at `868a671b`).
- **One shared workspace.** Each conversation gets a working folder under `/workspace`
  (`packages/mindstone-gateway/src/sandbox-tools.ts:21`, `:86-89`). All folders belong to the
  same uid in the same container, so a command in one conversation can read every other
  conversation's folder. The folders are a convention, not isolation.
- **One exec token** for the exec server (`index.ts:1663`; `sandbox-tools.ts:93-100`).
- **One install-wide allow-list** (`sandbox.egress.allow`) for egress, with `owner`-only domain
  proposals (`index.ts:4850`).
- **Only `owner` turns** get the sandbox (`index.ts:1731-1737`).

### 8.2 Requirements (project lead)

1. An isolated workspace per agent (at minimum per User): no User or agent can read another's
   files.
2. Resource limits per sandbox.
3. Network egress approvals scoped per User and agent.
4. An Admin policy over who may use the sandbox, turned on per User.
5. Cleanup when an agent or a User is removed.

### 8.3 The isolation mechanism: options (decided in Q7: A, or D where the host supports it)

| Option | Isolation | Limits | Egress per agent | Cost and risk |
|---|---|---|---|---|
| **A. A container per agent, started on demand and stopped when idle** (proposed) | Separate filesystem, process and network namespaces per agent; one workspace volume each | Docker's own memory, CPU, pids and tmpfs size, per container | Each container gets its own proxy credential; the egress proxy maps it to that agent's list | A **sandbox manager** service must create containers, so it holds the Docker socket or rootless Podman: a high-privilege component (T16). Start-up latency on first use. Memory grows with active agents. |
| B. A container per User, a uid per agent inside it, through a small privileged launcher | Strong between Users, weaker between one User's agents (same kernel namespaces, shared `/tmp` unless private mounts) | Per-container limits only; per-agent limits need cgroup delegation inside the container | Per-User credential, per-agent lists by uid at the proxy (needs the launcher to tag traffic) | **Main cost:** the launcher needs `CAP_SETUID` and `CAP_SETGID` and can't run under `no-new-privileges`, so the container loses today's baseline (`compose.yml:133-136`). Fewer containers. The launcher is setuid-like code inside the sandbox (T15). |
| C. One container, a uid per agent, through a privileged launcher | Separate home folders, mode 0700; same kernel namespaces for all | Hard: needs cgroup v2 delegation to the container, often unavailable | By uid, through the launcher | **Main cost:** the same loss of the baseline as B. Least resource use. An escape from one uid reaches everyone (T15). |
| D. A as above, under a hardened runtime (gVisor or Kata Containers) | Strongest against kernel escapes | as A | as A | The host must install the runtime. More latency. Not every host supports it. |

**What every option keeps:**

- the sandbox network has no route out except the egress proxy;
- each sandbox gets its own exec token, so one sandbox's token cannot drive another's exec server.

**What A and D also keep, and B and C cannot:** a read-only root, no capabilities and no new
privileges (`compose.yml:133-136`).

**Networks (A and D).** Each running agent container gets its own internal network, so sandboxes
cannot reach each other.
- The manager creates the network when the container starts and removes it when the container
  stops for idleness.
- The manager connects the egress proxy and the gateway to each new network, and disconnects
  them on stop.
- Docker's default address pool allows about 30 bridge networks (configurable in the host's
  `daemon.json`), so running sandboxes are capped below that pool (`sandbox.maxRunning`, 8.4).

**The manager.** (As first approved; the amendment below replaces it.) With A or D, a `sandbox-manager`
service is the only holder of the Docker socket, which is root on the host.

> **Amended 2026-12-31 (#396): as built, the list below is replaced by this one.**
> - **Two services, not one.** The `sandbox-manager` takes the gateway's requests and holds no socket.
>   The **engine guard** (`sandbox-guard`) holds the socket, has no network, and accepts only a fixed
>   set of calls from the manager over a Unix socket (`sandbox/control/guard-rpc.schema.json`). It
>   builds every engine request from its own template, compares the whole body with the template
>   before sending, and sends only the requests in `sandbox/control/engine-requests.schema.json`. A
>   path filter can't stop a privileged create, since that is an allowed path, so a filtering socket
>   proxy isn't used.
> - **One request type with four actions:** `ensure`, `stop`, `remove` and `retain`. `retain` lists
>   the ids the gateway still has, so the manager can remove the rest and stop idle sandboxes without
>   reading the gateway's data.
> - **Ids.** A User agent's id matches `^ua-[a-z0-9]+$`, at most 40 characters. A configured agent
>   (`config.agents` keys and `default`) gets `ca-` plus the first 20 hex characters of SHA-256 of
>   `"mindstone-configured-agent\0" + id`, matching `^ca-[0-9a-f]{20}$`. The test vector:
>   `default` gives `ca-8b7bf71d41eeef49e327`, and `helper` gives `ca-43649dd6642d69aa4a9d`
>   (`sandbox/control/ca-test-vector.json`). Any other id is refused.
> - **Limits.** Each limit has a ceiling in the host's `.env`, read by the manager and the guard. A
>   request above a ceiling is refused, not capped, so a mismatch is visible.
> - **The project folder.** It is mounted for one configured agent only, named on the host at approval
>   (`--project-agent`, default `default`). Every other configured agent and every `ua-` agent works in
>   its own in-memory workspace. The check that the folder is the approved one runs on the host at
>   every installer run, as today, and in the container before every request but the health and project
>   status routes. On a VM-backed engine the in-container check can't compare the folder's device and
>   inode, which is the same residual as the shared sandbox has today.
> - **Option D** is gVisor (`runsc`), the only runtime the engine schema accepts. It is a host choice
>   (`--sandbox-runtime`), never picked automatically.
> - **The host's side of each sandbox network** may be reachable from a sandbox, depending on the
>   engine. The stack's gate measures it on every accepted engine before Users' agents get sandboxes.
>   Until then "no route to the host" holds only for the host's default-route address.
> - **Per-agent mode** is on by default for fresh installs on an accepted engine (native rootful Linux
>   and colima), unless `--no-agent-sandboxes` is given, and off elsewhere, where the install keeps
>   today's shared sandbox. **An update never turns it on:** an existing install turns it on with
>   `--agent-sandboxes`, which prints what changes for Users before it applies. `--users-sandbox on|off`
>   sets Users' sandboxed tools install-wide on a fresh install, or on the run that installs per-agent
>   mode, and is never written to `.env`, so the updater can't replay it over the Admin's later choice.
> - **Networks.** Each sandbox network is created internal (no default route) with IPv6 off, labeled for
>   this install, and has three members: the sandbox (alias `sbx-<id>`), the gateway (no alias) and
>   egress (alias `egress`). The egress proxy picks an agent's list by the network a connection arrives
>   on; the credential must also match.
> - **The gateway's port is closed to sandboxes.** In per-agent mode the gateway closes every inbound
>   connection whose local address isn't loopback or on the interface carrying its default route. Every
>   sandbox network is internal, so none carries one, and no sandbox reaches the gateway.
> - **`retain`** carries the ids the gateway still has and, of those, the ids leased now (`leased`):
>   the manager removes every other sandbox of this install and never evicts a leased one.
> - **`hasOwnSandbox(agentId)`** is true exactly when the agent is entitled to its own container now
>   (per-agent mode installed, shell tools In the sandbox, and the agent configured or a live `ua-` agent
>   its User's setting allows). It doesn't mean the container is running: containers start on the first
>   tool call and stop when idle.
> - **Removing a User** is a new route, `POST /admin/users/<userId>/remove-agents` (Admin role, audited
>   as `user_agents_removed`), which the Console calls before it deletes the account.

The list as first approved:
- It reaches Docker through a filtering socket proxy, or runs against rootless Docker or Podman.
- It accepts one fixed request type, "start, stop or remove the sandbox for agent X with limits
  L", from the gateway, with its own token.
- It validates agent ids against `^ua-[a-z0-9]+$` and caps limits at the policy maximum.
- It refuses every other image and every added capability.
- It refuses every host mount except, for the Admin's own agent only, the project folder recorded in
  the host's approval file (which the gateway can't write), named in the request by its approval id,
  never by a path. It mounts it only at /workspace/project, with every spelling of its .git
  read-only, and before each start it checks that the folder is still the one approved (same device
  and inode, not a link), refusing otherwise. It runs that mount only on an engine the installer
  accepts for a project folder (docs/operations/SANDBOX.md, Project folder).
- The Admin's own agent has no `ua-` id, so accepting it is part of that one exception: a request
  for a `ua-` agent never gets the mount.
- It shares a network only with the gateway.
- It audits every request.

The host agent (7.3) is not used here, because a start must take seconds, not up to a minute.

### 8.4 Resource limits and egress approvals

- **Limits.** The policy sets them per User and per agent (5.1; until #395's reader exists, #396's fixed
  defaults below): memory, CPUs, pids, workspace
  size and a command timeout (today `sandbox.commandTimeoutSeconds`, `index.ts:1660-1665`). The
  manager applies them at container creation. **Amended 2026-12-31 (#396):** until #395's reader
  exists, Users' agents get fixed defaults (memory 2g, 1 CPU, 256 processes, a 1g workspace, a
  300-second command timeout), and configured agents keep today's values.
- **How many run at once.** `sandbox.maxRunning` (proposal: 8, kept below the network pool,
  8.3). At the limit, the manager stops the least-recently-used sandbox, or refuses the start if
  every running one is busy.
- **Egress lists.** An agent's list is the Admin's install list plus domains approved for that
  agent. **Amended 2026-12-31 (#396):** that holds for configured agents. A User's agent gets only the
  domains approved for it (or for all of that User's agents): the install list was built while only
  the Admin's turns had a sandbox, so it doesn't reach Users' agents.
- **Proposals.** A `sandbox_egress` proposal from a User's agent (`allowNetwork`, today `owner`-only
  at `index.ts:4850`) carries `ownerKey` and `agentId`.
- **Who approves.** An Admin approves, with advanced settings as today (`index.ts:9514`).
  Approval adds the domain to that agent only, unless the Admin chooses "all of this User's
  agents" or "install-wide". Q17 asks whether a User may approve within an Admin allow-list.

### 8.5 Cleanup

- **Removing an agent:**
  - the manager stops and removes its container and network;
  - its workspace goes with its container (in memory, decided below);
  - its exec token and proxy credential are revoked;
  - its egress entries are removed;
  - its files-out entries expire as today.
- **Removing a User** does the same for each of their agents.
- **Idle agents.** Containers stop after a set idle time (proposal: 30 minutes). **Amended
  2026-12-31 (#396):** the default is never for configured agents and 30 minutes for Users' agents,
  both settable.
- **Workspace persistence and size.** A plain Docker volume can't be size-capped. The choices
  (Q7 sub-question):
  - tmpfs, capped, lost on restart (today's behaviour);
  - a persistent folder on an XFS filesystem with a project quota per agent;
  - a fixed-size loop image per agent, mounted when the container starts.

  **Decided (#396):** tmpfs now, so a sandbox's files are lost when it stops. The persistent, capped
  workspace is #628. An agent's lasting work belongs in the approved project folder.
- **Reconciliation.** The manager labels every container, network and volume it makes. On start,
  and periodically, it removes labelled objects with no live agent, and stops sandboxes that
  exceed policy.
- **Updates.** An update stops running sandboxes, so they restart on the new image.
- **Uninstall.** `--uninstall` removes manager-labelled containers and networks and keeps the
  workspaces, as it keeps other data (`STACK_DEPLOYMENT.md:142`).

### 8.6 Admin policy

**Superseded 2026-12-31 (#396) by the amendment below.** As first approved:
- `users.sandbox.enabled` is off by default and turned on per User (and optionally per agent).
  **Amended 2026-12-12:** the key is not in the policy's version 1 (5.1). #396 adds `sandbox` as an
  optional key in the same version, and until then a User's agent has no sandbox at all.
- A User without it gets no sandbox tools, so a call fails at the gateway.
- The Admin's own agents keep today's behaviour until the manager exists. After that, each Admin
  agent also gets its own sandbox.

**Amended 2026-12-31 (#396): on by default, off per User or install-wide.** A User's agent gets
sandboxed tools when all four hold:
1. per-agent mode is installed;
2. the install's shell tools are set to **In the sandbox** (`sandbox.enabled` true);
3. Users' sandboxed tools aren't turned off install-wide;
4. that User isn't turned off.

- **The interim setting** (until #395's reader exists): `multiUser.userSandbox: { enabled }` for the
  install, absent meaning on, written only through `PUT /admin/users-agents`; and
  `<dataDir>/admin/user-sandbox.json` (`{ version: 1, off: { "<userKey>": { at, by } } }`, mode 600)
  for each User turned off. An unreadable file reads as every User off, with a doctor warning. No
  generic config write reaches either.
- **Turning a User, or everyone, back on** needs the advanced-settings permission. Turning off is free.
- **"On the server"** never reaches Users, and without per-agent mode Users' agents get nothing: the
  shared sandbox stays the Admin's alone.
- **Users' agents themselves** are still off until the Admin turns them on (#555's switch).

---

## 9. Users' work

### 9.1 Skill Builder for private skills

**Gateway routes.** `/user/skills/*` mirror the admin skill routes (`index.ts:4737-4800`; drafts
`:5178`), on `<dataDir>/users/<userKey>/skills` only.
- The gate is the any-role pattern of the plan and usage routes (`index.ts:4266-4322`): the
  Console credential, any role, held to the forwarded user. `skills.builder` must be on (5.1).
- A User's install of a private skill needs no Admin approval and no advanced settings. It
  reaches only that User's agents, and only the agents where the User adds it (`skills[]`, 4.2).

**Console.** The Skill Builder (`console:client/src/components/MindStone/SkillsView.tsx`) gets a
User mode through a new proxy, `/api/mindstone-user/*`, that forwards the real role as
`mindstonePlan.js:52-58` does.

**The agent's own proposals.** A skill proposal in a User's chat (`allowSkill`, `index.ts:3531`)
goes to the User's own queue.

**What an agent loads.** Admin skills the policy allows, plus the private skills chosen for that
agent. The Pi options already take `additionalSkillPaths` (`index.ts:1228`, `:1266`). An id clash
goes to the Admin skill (proposal).

### 9.2 Sharing a skill, with Admin approval

- **Request.** "Share" adds a `skill_share` record to `ApprovalStore` (a new kind,
  `approval.ts:39-47`). It holds a frozen copy and the author's key.
- **Review.** The Admin sees it on Approvals with the full text, as for `skill_install`
  (`index.ts:4716-4736`). Approval needs advanced settings, as `skill_install` does
  (`index.ts:5721`).
- **Approve** installs the frozen copy into the Admin skills directory, through the same install
  step (`approval-actions.ts:410-413`), with `sharedFrom` and the approval id. Availability is then
  set in the policy, as for any Admin skill.
- **Reject** keeps the record with the Admin's note.
- **Later edits.** An author's edit doesn't change the shared copy. Sharing it is a new request
  (Q9).

### 9.3 Persona requests

- A User writes a name, a purpose and free text. That adds a `persona_request` record, which is a
  request, not an executable action: approving it applies nothing.
- The Admin builds the persona in the existing persona editor
  (`console:client/src/components/MindStone/PersonaEditor.tsx`), marks the request done, and links
  the persona.
- The persona becomes available to the requesting User through the policy. The User sees the
  request's state on their own page.

### 9.4 Persona toggles per agent

- Each agent has `enabledPersonas[]`. Only personas available to that User, or to that agent,
  can be enabled. The gateway checks this on save and on every turn, so removing availability
  turns a persona off at once.
- How enabled personas take part in a turn is Q4. Today the order is a persona named by the
  request, then a workflow step, then route rules, then `personas.active`
  (`PERSONAS.md:94-100`, `:208-211`).
- **Amended 2026-12-12:** Q4 is decided A, one persona active at a time, so the toggles below are
  single-select: turning one persona on turns the previous one off. `enabledPersonas[]` stays a
  list, so Q4 B can be added later without a migration.
- A persona's skills and private KBs reach the agent only while it is enabled. On a User's agent,
  its skill and KB lists are also intersected with the User's grants (5.1), so it brings only its
  text. Its private KBs reach a User's agent only where the persona knowledge base grant names them
  (`knowledgebases.personaKnowledgebases`, 5.1, #766), and only while it is the persona answering.
- **Where the toggles live (#417):** under the agent's name in the chat header, as well as on the
  agent's settings page. The header lists the personas available to that agent, choosing one at a
  time (Q4 A), and "Request a persona", which opens the request form (9.3). A switch saves through
  the same route and the same checks as the settings page; nothing in the header can enable a
  persona that isn't available.

---

## 10. Computer use (#229): a later phase

#229 says: "The agent drives desktop apps." It is size L and timing "later".

**Design constraints for that phase:**

- **Off by default.** The Admin turns it on per User and per agent (`computerUse.enabled` in the
  policy, 5.1).
- **Never the host.** It runs in an isolated desktop container or a VM per agent, managed like
  option A or D in 8.3: its own display server, no host display or input devices, no Docker
  socket, egress through the same per-agent proxy.
- **Out of this phase:** driving any other real machine or workstation. That would be a separate
  project-lead decision.
- **Approval policy.** The Admin sets the apps allowed inside the agent's desktop, and one of two
  modes:
  - *prompt*: each action, or each new app, waits for the agent Owner's approval;
  - *allowlist*: actions inside allowed apps run without asking.

  Anything outside the allowlist is refused.
- **Audit.** Every action is recorded with time, agent, Owner, action type, app and window.
  Typed text is never recorded. Screenshots stay in the agent's own store, not the Admin's.
- **Dependencies:** per-agent sandboxes (issue 4b), the User policy (issue 4), signed identity
  (issue 3b), and an approval-store extension for live action prompts.

---

## 11. Purview hooks (#324): noted only

#324's design has a later Purview phase: read labels, map them to levels, and report events
(`docs/operations/DATA_CLASSIFICATION_DESIGN.md:173`, §8 at `:1116`).

- Each event's actor carries `userId`, audience and `agentId` (`web-tools.ts:497`). With per-User
  agents it names the Owner and the agent.
- A User's Documents and memory writes are entry points like the Admin's.

Nothing else is in scope.

---

## 12. The renames plan ("owner" to "admin" where it means the Admin)

Stored data is never rewritten (the record is append-only, `MICROSOFT_TENANT_INTEGRATION_DESIGN.md`
§3), so old stored values are read forever.

### 12.1 Code identifiers

| Place | Means | Becomes |
|---|---|---|
| `RouteAudience`, `index.ts:1078` | agent owner (admin today) | `"agentOwner" \| "other" \| "tenant"`, role separate |
| `requestAudience`, `index.ts:2079-2084` | admin | `requestRole` (`admin`, `user`, `install`) |
| `CONSOLE_OWNER_METADATA_KEY`, `CONSOLE_OWNER_TOKEN`, `isConsoleOwnerTurn`, `ConsoleOwnerUser`, `index.ts:2134-2160` | Console admin | `CONSOLE_AGENT_OWNER_*`, `isConsoleAgentOwnerTurn`, `ConsoleAgentOwner` |
| `consoleOwner`, `agent-saves.ts:10`, `:75`, `:98`; `index.ts:3191`, `:3209` | Console admin | `consoleAgentOwner` |
| `INSTALL_OWNER_KEY`, `experiential-weights.ts:90` | install caller | `ADMIN_AGENT_KEY`, still reading `install-owner` |
| `adminMayManageMemory`, `experiential-weights.ts:144` | admin | removed (4.1 row 6) |
| `weightingCallerKey` comment, `experiential-weights.ts:119-125` | Console admin | agent owner |
| `mcpOwnerExtension`, `index.ts:1098-1099` | `owner` turn | `mcpExtensionForTurn` |
| `ownerTurn: false`, `index.ts:1262-1263` | not the admin | `agentOwnerTurn: false` |
| `consoleUsageAttribution` `"owner"`, `index.ts:2222` | install caller | `"admin-agent"` |
| `UsageAudience` (`packages/mindstone-core/src/usage/attribution.ts:48`), `ClassificationAudience` (`packages/mindstone-core/src/classification/types.ts:115`), `MemoryToolsAudience` (`memory-tools.ts:28`) | admin or agent owner | follow `RouteAudience` |
| `createdBy: "owner"`, `packages/mindstone-core/src/persona/compose.ts:207` | Admin | `"admin"` |
| Session prefix `non-owner:`, `index.ts:2193`; `experiential-weights.ts:92-105`; `sqlite-memory.ts:805`, `:888` | User | new keys `user:`; old still read |

### 12.2 Config keys

| Place | Means | Becomes |
|---|---|---|
| `routing.nonOwnerAgents`, `config/types.ts:227` | User | `routing.userAgents` |
| `routing.delegation.nonOwner`, `config/types.ts:244` | User or other sender | `routing.delegation.others` |
| `memory.transcripts.includeNonOwner`, `config/types.ts:157` | User or other sender | `memory.transcripts.includeOthers` |
| `tools.web.audiences` (`packages/mindstone-core/src/tools/web-config.ts:19`), `tools.todo.audiences` (`todo.ts:51-57`) | admin's turns | the User policy for Users; values `agentOwner`, `other`, `tenant` for connectors |

### 12.3 API fields and headers

| Place | Means | Becomes |
|---|---|---|
| Learned item `owner: "you" \| "install"`, `index.ts:4451-4459` | which admin | `"you" \| "admin-agent"` on the per-agent route |
| `x-mindstone-admin-token`, `admin-api.ts:4-9` | the Console server's credential | `x-mindstone-console-token`; old accepted for two releases |

### 12.4 Docs

| Place | Means | Becomes |
|---|---|---|
| `STACK_DEPLOYMENT.md:124`, `:126` | admin | Admin, plus the User policy |
| `KNOWLEDGEBASES.md:566-568` | admin | per-agent Documents |
| `console:README.md:39` | admin | the Admin and Users each own agents |
| `console:MINDSTONE.md:20` | admin role (the code checks capabilities) | capabilities wording, plus the role check (4.1 row 21) |

### 12.5 Console strings and comments

| Place | Means | Becomes |
|---|---|---|
| `com_mindstone_onb_auto_recall_hint`, `console:client/src/locales/en/translation.json:2948` | admin and connector owner | "each agent's owner" |
| `com_mindstone_models_bg_hint`, `_bg_decision_hint`, `_bg_needs_advanced`, `translation.json:3469-3477` | admin | "the agent owner's chats" |
| `com_mindstone_appr_confirm_egress`, `translation.json:3212` | admin | "this agent's conversations" (egress is per agent, 8.4) |
| `approvalLabels.ts:62-63` (`OWNER_ONLY`) | admin | `AGENT_OWNER_ONLY` |
| Comments: `SettingsView.tsx:344`, `:354`; `PlanTool.tsx:2`; `WebTools.tsx:3`; `SkillsView.tsx:5`; `MemoryLearning.tsx:3-6`; `MemoryWeights.tsx:3-10`, key `com_mindstone_weights_source_owner` (`:49`); `console:api/server/routes/mindstone.js:106-116` | admin | Admin |

### 12.6 Not renamed

- Connector `ownerSenders` and `ownerChannels` (`console:client/src/components/MindStone/OnboardingView.tsx:65`,
  `:720`; `translation.json:2965-2968`) mean the agent's owner, which is §1's sense of the
  word.
- LibreChat's upstream "owner" strings for its own features (for example
  `translation.json:2023-2024`) are left alone.

### 12.7 Stages

1. Docs and Console strings.
2. Internal identifiers.
3. Config keys and the credential header, with old names accepted and a `mindstone doctor`
   warning.
4. Wire and stored values: new values written, old ones read (forever for stored data, two
   releases for config and headers).
5. Old config names and the old header removed after two releases.

Each stage gets a CHANGELOG entry.

---

## 13. Migration

**Off until the Admin turns it on (proposal).** A `multiUser.enabled` setting, off on upgrade.
Until then, section 2's rules stand. Whether fresh installs start with it on is part of Q5.

**When the Admin turns it on:**

1. **The Admin's memory.** The install's memory, journals, learned memories, Documents, weights,
   handoff and transcripts become the store of the `default` Admin agent. At first the agent
   index points at the old paths, so no files move.
2. **Other Admin agents.** The other existing `config.agents` keep sharing that store until Q16
   is decided.
3. **Several Admins.** Today they share recall (2.3). Q2 decides whether that continues.
4. **Each User's first agent.** Created only when agent creation is on for that User. They can
   create more, up to the cap.
   - Their past transcripts (under `non-owner:` keys, normally never indexed) are indexed into
     that first agent after the User agrees at first sign-in (proposal). With agent creation off,
     the transcripts wait, unindexed, until an agent exists.
   - On installs that set `includeNonOwner`, those rows are **removed from the Admin agent's
     index** in the same step, with counts logged.
   - **Existing User conversations bound to an Admin agent.** Under Q3 A they continue as plain
     chat, stored per User (4.3). Under Q3 B they become read-only, with a note pointing the User
     to their own agents.
5. **Approvals** get `ownerKey` set to the default Admin agent's owner key (`install-owner`
   today; formats at `experiential-weights.ts:85-90`). **Config:** `routing.nonOwnerAgents` is read as
   `routing.userAgents`.
6. **Sandbox.** The shared sandbox container keeps serving Admin agents until the sandbox manager
   (issue 4b) ships. Users have no sandbox until then.

**Before turning on a sign-in provider: relink.** Existing local accounts would be refused on
first provider sign-in (6.2). The Console's Sign-in page offers a relink step (proposal):

1. **The Admin selects accounts.** For each one, relink sets only `provider: "openid"`.
2. **LibreChat completes the link.** On that person's next provider sign-in, LibreChat's own
   email fallback fills in `openidId` (the token's `sub`, not the object id), the issuer and
   `idOnTheSource` (`console:packages/api/src/auth/openid.ts:281-289`;
   `console:api/strategies/openidStrategy.js:694-701`).
3. **The password is cleared.** The local strategy does not check `provider`
   (`console:api/strategies/localStrategy.js:26-43`), so a relinked account would otherwise still
   sign in with its old password. The exception is a break-glass Admin kept under Q12.

The email fallback trusts the provider's email claim. For Entra, the issuer is a single tenant,
which limits whose email claim is accepted. A Google account made through LibreChat's Google
strategy would need its own relink (`provider: "google"`, `socialLogin.js:98-105`); this design
renders Google through OpenID, so it doesn't arise (6.3).

Untested; issue 2 tests it.

**Rollback.** Turning `multiUser.enabled` off restores today's rules. Users' agent folders are
kept, and their agents stop answering.

**The marker.** `<dataDir>/admin/multi-user-migration.json` (versioned) makes each step run once,
and `mindstone doctor` reports it.

---

## 14. Security model and threats

**The trust boundary.** The Console server is the only trusted forwarder of identity. The browser
is never trusted (forged headers are replaced, 2.1). The gateway trusts the forwarded user and
role because the caller holds the service token (`gateway-auth.ts:105`), plus the admin credential
for admin and user routes (`admin-api.ts:97-100`). A service token with no role header is the
install caller, the code's `owner` audience, today (`index.ts:2083`).

**Why signing is needed, and where.** Templated headers can't carry a signature, and
initialization only copies them unresolved (2.1). So issue 3b signs where the headers are
resolved: in `resolveConfigHeaders` and `resolveHeaders`. That covers chat, titles, activity
labels and the model list. The model list is signed too, because it names a User's agents.

- **The signature.** Ed25519, not an HMAC: an HMAC key would have to sit on the gateway too, and
  the key must be the Console's only. The gateway holds public keys only. The contract, with test
  vectors, is `docs/gateway/SIGNED_IDENTITY.md`.
- **What is signed.** `userId`, role, model, `conversationId` and a timestamp, plus the history
  and parent-message headers (they decide whether a request takes back recorded turns) and the
  key id. Absent and empty headers sign differently.
- **The key.** Only the Console holds it, and it is separate from the service token.
- **No single-use nonce for chat.** `run.ts` resolves the headers once at `:2340` and reuses them
  for every model call in the run, so a single-use nonce would break multi-call runs. The gateway
  instead accepts a `chat` signature until its timestamp window ends (300 s back, 30 s ahead).
  A replay inside that window can send any message to that User's agent in that conversation
  and read the answer; this is a stated residual.
- **The Console's own proxy routes** sign with a second scope, `request`, which also binds the
  method, the path and query and the body, carries a random nonce, and is single-use within a
  30 s window.
- **Body metadata.** A signed request's `metadata.agentId` and `metadata.sessionKey` are ignored:
  the signed model and conversation decide the agent and session.
- **Where the gateway checks it.** Once per request, right after the service-token check, in
  `packages/mindstone-gateway/src/identity-signature.ts`; every reader of who a request is for
  reads that result. It is enforced where a Console key is configured or `multiUser.enabled` is
  on, and there the install caller's session routes don't serve Users' Console conversations.

| # | Threat | Today | Target mitigation |
|---|---|---|---|
| T1 | A User escalating to Admin | Admin pages gate on capabilities, and the proxy hard-codes role `admin` (`mindstone.js:23-26`, `:459`); the usage route maps capabilities to admin (`mindstoneUsage.js:60-78`) | Both also check `req.user.role === ADMIN`. The gateway refuses admin routes when the signed role is USER. Role changes are audited. |
| T2 | Cross-User reads: recall, memory tools, weights views, learned list, working note, files | Users get none; admins share one store (2.3) | One store per agent (4.3). Ownership checked on every route and turn. Two-User, two-agent smoke and journeys (15). |
| T3 | Forged headers | Any service-token holder can claim any user and role | Signed identity (above). User agents answer only signed requests. A bare service token reaches only Admin agents. The gateway port stays on loopback and the `app` network. |
| T4 | Service token or credential leak | Full `owner` access | Narrowed by T3. Rotation documented. Mode-600 env files (`compose.yml:9-10`). |
| T5 | Admin controls where turns go | n/a | 4.4: audit and show Users their providers. |
| T6 | Admin-set first passwords | n/a | 4.4: forced change at first sign-in. |
| T7 | A User's MCP tool calls | Org MCP credentials; audit says `userId: "agent"` (`index.ts:1112-1114`) | Per-tool grants (#288). Audit names the Owner and agent. Files from MCP tools are stored under the agent (`index.ts:1120-1132`). |
| T8 | Web tools for Users | `owner` only | Policy grant; the classification ceiling still applies (`web-tools.ts:475-497`). |
| T9 | Shared skills as a prompt-injection route | n/a | Full text shown on approval; frozen copy; a skill is never a tool grant; availability limited by policy; #324 detectors scan it on share (proposal); the approval card says the text becomes instructions in other people's agents. |
| T10 | Persona private KBs reaching Users | `owner` and `tenant` only | On a User's agent a persona's skill and KB lists are intersected with the User's grants (5.1, amended 2026-12-12). Its private KBs reach it only through their own grant (`knowledgebases.personaKnowledgebases`, #766): one entry per KB, read only while that persona answers, bound to both install ids, with links and folder and URL sources left out (4.3). Granting one needs the advanced-settings permission. A granted KB is Admin-written text in another person's agent, a prompt-injection route like T9's, so it is framed as reference material, never as instructions. The availability control says what each persona brings (4.3). |
| T11 | Group drift | n/a | 6.5, Q11. |
| T12 | Network exposure | Loopback only | 7.7. |
| T13 | An Admin reading User data through admin routes | Files by id, install memories, working note by session key (`index.ts:4532-4558`; `experiential-weights.ts:146`; `index.ts:4500-4530`) | 4.1 rows 6, 7, 16, 18. The gateway log tail (`/admin/logs`, `index.ts:4689-4705`) is masked for secrets, not verified for message text; issue 3 checks it. |
| T14 | Cross-sandbox access | One container, one uid, folders by convention (8.1) | Per-agent sandbox (8.3). Separate networks and exec tokens. A workspace per agent (in memory, #396). The journey checks that agent B can't list agent A's workspace (15). |
| T15 | Sandbox escape | Hardened container on a shared kernel (`compose.yml:133-139`, at `868a671b`) | Keep the hardening. Option D where the host supports it: under #396, gVisor (`runsc`) only; `engine-requests.schema.json` refuses any other runtime. A uid launcher (options B and C) is extra setuid-like code and is the weakest point. Egress through the proxy only. |
| T16 | The sandbox manager or the engine guard compromised | n/a | The Docker socket is root on the host, so this is listed in 4.4. Mitigations (8.3, amended 2026-12-31): the manager holds no socket; the engine guard, with no network, holds it and accepts only the calls in `guard-rpc.schema.json`; every engine request is built from the guard's template, compared in full and limited to `engine-requests.schema.json`; one request type with its own token; limits refused above the host's ceilings; ids checked against `^ua-[a-z0-9]+$` (at most 40 characters) or `^ca-[0-9a-f]{20}$`; no other images, host mounts or capabilities; a network shared only with the gateway; every request audited. The internet-facing proxy never holds the socket. |
| T17 | Egress approvals leaking across agents | One install-wide list | Per-agent lists and proxy credentials (8.4). |
| T18 | Computer use acting outside its bounds (later) | n/a | Section 10: off by default, isolated desktop, allowlist or prompt, full audit. |
| T19 | Host-agent request secrets | n/a | 7.4. |
| T20 | Host access | Reads everything | Out of scope; stated in 4.4. |
| T21 | A User filling the disk | n/a | `agents.max` (5.1), sandbox workspace limits, Documents limits per KB (`KNOWLEDGEBASES.md:579-581`), a per-User total (proposal). |

---

## 15. Acceptance plan

**Who runs it.** The team's UAT tester (not the author) runs both the User journeys and the Admin
journeys, each on a fresh install, through `run-journey.sh <msa-ref> <console-ref>`
(`console:e2e/mindstone-journey/README.md:7-11`). The tester did not write the code under test,
and records the refs, install mode and each journey's result.

**Where the journeys go.** Into the existing structure: J journeys are UI-only in
`journey.spec.ts`, numbered as added (`README.md:148-177`), with optional ones behind
`UAT_EXPECT_*` flags (`README.md:39-45`).
- Each issue adds its own J row behind its own flag.
- J15 is the shell tools journey (#401), already in the gate. The user journeys start at J16.
- J16 onward run on the stack install (`UAT_INSTALL=stack`, with the host agent). J1 to J15
  keep running in the modes they run in today.
- User journeys use a second account made with `create-user`, as J14 U5 does (`README.md:176`).
- Steps marked **(API probe)** call the gateway or Console routes directly rather than the UI, as
  J14 U6 does.

| Journey | Flag | As | Steps and pass condition |
|---|---|---|---|
| J16 Browser access | `UAT_EXPECT_WEB_ACCESS` | Admin, on a second machine or VM | Turn on access with an uploaded test certificate; host checks pass. On a **second machine or VM** on the same network, open the access-check link and sign in. It passes, and the cookie is `Secure` after sign-in. Turn it off: loopback works. A bad certificate is refused before any change. A forced failed check rolls back. After `--with-ollama` and after an update through the host agent, the `web` profile is still set. |
| J17 User agents | `UAT_EXPECT_MULTIUSER` | User | Create two agents, each choosing its model from the Admin's allowlist at creation (the context size and the permanence note are shown); both appear in the picker, and each agent's settings show its model locked, read-only, with the explanation. A fact told to agent 1 in chat 1 is recalled in chat 2 of agent 1, and not by agent 2. |
| J18 No cross-User leakage | `UAT_EXPECT_MULTIUSER` | User, User 2, Admin | User 1's agent is told a marker fact. User 2's agent and the Admin's agent don't recall it; their memory search and learned list don't show it. **(API probe)** the Admin's memory, Documents, working-note and file routes don't return it. **(API probe)** User 2 naming User 1's agent id as the model is refused. |
| J19 Admin permissions | `UAT_EXPECT_USER_POLICY` | Admin, then User | The Admin allows `web_fetch` for Users; the User's agent fetches a page. The Admin turns it off; on the next turn the tool is absent, and **(API probe)** a direct call is refused. The same for one MCP tool. Over `maxAgentsPerUser`, create is refused. With `canCreateAgents` off, the control is hidden, and **(API probe)** the route returns 403. A model outside the allowlist can't be chosen at creation, and **(API probe)** an attempt to change an agent's model, or to send a turn naming another model, gets the readable refusal. |
| J20 Private skill | `UAT_EXPECT_USER_SKILLS` | User | Build and install a skill, add it to agent 1; agent 1 uses it, and agent 2 (not chosen) and User 2's agents don't list it. The Admin's Skills page doesn't list it. |
| J21 Share a skill | `UAT_EXPECT_USER_SKILLS` | User, Admin | Share; the Admin sees the full text and approves; it shows as shared. After availability to User 2, User 2's agent lists it. An author edit doesn't change the shared copy. |
| J22 Persona request and toggle | `UAT_EXPECT_PERSONA_REQUESTS` | User, Admin | Request; the Admin builds it, marks it done, makes it available. Enabled on an agent, the reply's metadata names it. Disabled, it doesn't. Availability removed, it's off on the next turn. |
| J23 Sign-in provider (Entra) | `UAT_EXPECT_SIGNIN_PROVIDER` | Provider User, provider Admin | Only where a test tenant exists. A Users-group member signs in as USER, an Admins-group member as ADMIN, a non-member is refused. Removed from Admins, the next sign-in is USER. A relinked local account signs in through the provider. |
| J24 Sandbox per agent | `UAT_EXPECT_AGENT_SANDBOX` | Admin, User, User 2 | The Admin turns the sandbox on for User 1 only. User 1's agent writes a file. **(API probe)** User 1's other agent and User 2's agent (sandbox on for this step) can't list or read it. User 2 with the sandbox off gets no sandbox tools. A command over the memory limit is stopped. An egress approval for agent 1 doesn't open the domain for agent 2. Removing agent 1 removes its container and workspace. |

Each of J17 to J22 also runs as the Admin on the Admin's own agents.

**Migration** is checked by a gateway smoke script on a fixture install (multi-user off: today's
behaviour; on: the Admin agent recalls old memories, a User's past chats are in that User's agent
only). The journey harness installs fresh, so it doesn't cover upgrades. The smoke and the
two-User, two-agent smoke are the developer's checks and don't replace the tester's journeys.

---

## 16. Build order

| Issue no. | GitHub | Issue | Go-live | Depends on |
|---|---|---|---|---|
| 1 | #389 | Browser access from the Console | **[go-live]** (the MUST) | none |
| 2 | #393 | Sign-in providers, Entra first (optional) | no: local accounts are the default. Only where an enterprise's policy requires single sign-on. | 1 |
| 2b | #390 | Workload identity providers for model endpoints and integrations, Azure first | no; only where keys are forbidden | none |
| 3 | #391 | Per-User agents, many per User, with isolation (#71) | **[go-live]** | 8 (scaffolding) |
| 3b | #394 | Signed forwarded identity | **[go-live]** | 3 |
| 4 | #395 | Admin permissions for Users (#288) | **[go-live]** | 3; builds once 3b is review-complete, and doesn't merge before 3b |
| 4b | #396 | A sandbox per agent | only if Users get the sandbox (off by default) | 3, 4, 3b |
| 5 | #397 | User Skill Builder and sharing | **[go-live]** (launch scope, amended 2026-12-12) | 3, 4; after 6 in the launch order |
| 6 | #398 | Persona requests and toggles | **[go-live]** (launch scope, amended 2026-12-12) | 3, 4 |
| 7 | #392 | Renames, staged | no (stage 1 worth doing before go-live) | none (stages 3 and 4 after 3) |
| 8 | #388 | User journeys scaffolding in the fresh-install gate | **[go-live]** | none (scaffolding first; each issue adds its row) |
| 9 | #399 | Computer use (#229), later phase | no | 3b, 4, 4b |

**Chat surface (#417):** the agent's own name on replies, the header and the conversation list can ship first, for single-agent installs (Q20). The header agent picker, the model chosen at creation from the Admin's allowlist and locked to the agent (Q19, Q21), and the header persona toggles are part of issue 3 (#391) and issue 6 (#398), and must follow 4.2 and 9.4.

**Prerequisite, already in progress (not one of this epic's issues):** the Admin-configurable
shell tools control in the Console (Off / Sandbox / On-server). Issue 4b builds on it.

The issue numbers follow the original proposed order; the "Depends on" column sets the real order.
Issue 8's scaffolding goes first. **Issue 3 must not be released with `multiUser.enabled` on
before 3b ships**, since Users' agents would otherwise trust unsigned identity. **Issue 4 must not
merge before 3b merges**, since its grants would otherwise rest on unsigned identity (5.2). Both
conditions are met: #394 has shipped.

**Launch scope (amended 2026-12-12).** Issues 5 (#397) and 6 (#398) were "not go-live". They are
now launch scope: the project manager ruled that Users toggle personas and use the Skill Builder
at launch, as the project lead's spec (0) describes. The order is 4 (#395), then 6 (#398), then 5
(#397). #395 defines and enforces their policy keys (`skills.builder`, `skills.sharing`,
`personas.available`); they build the features. The epic's (#387) go-live list should follow this
table.

---

## 17. Open questions for the project lead

**Decided 2026-12-07:** the project lead approved the **Recommended** option on every question below. Where an option table still says "proposed", the Recommended line is the decision.

**Q1. Does a User's agent get any of the Admin's memory?** (#71)

| Option | Effect |
|---|---|
| A. None | Strongest isolation. Org facts come through Documents or personas. |
| B. Only memories marked `invariant_audience: all` (today's `non_owner` rule, `index.ts:3285`) | The Admin decides per file. |
| C. An Admin-chosen set | More control, more to manage. |

**Recommended:** B, because it is today's rule for Users, it is explicit per memory file, and org-wide rules still reach every agent.

**Q2. Several Admins: shared or own agents?**

| Option | Effect |
|---|---|
| A. The `default` Admin agent stays shared by all Admins; each Admin may also create their own | No change for current installs. Admins see each other's chats in the shared agent's recall. |
| B. Each Admin has only their own agents (many each); `default` becomes a shared agent for connectors | "Never read chats" holds between Admins too. |

**Recommended:** B, because "Admins never read Users' chats" should hold between Admins too, and connectors still get a shared agent.

**Q3. Can Users chat with Admin agents (`config.agents`)?**

| Option | Effect |
|---|---|
| A. Yes, plain chat as today, limited by `routing.userAgents`; chats kept per User, never indexed or served to Admins (4.3) | Keeps today's behaviour safely. |
| B. No, Users see only their own agents | Simpler. |
| C. Yes, with tools per the policy | Needs a rule on whose memory they write. |

**Recommended:** A, because it keeps today's behaviour without letting Users' chats reach an Admin agent's memory.

*Amended 2026-12-12 (#395 Q4, Q5):* a User chatting with an Admin agent stays tool-free under A;
Users get tools through their own agents. An Admin may also choose which Users chat with an Admin
agent ("Chosen Users", 5.1), still as plain chat. The delegation form of C, a User's agent asking
an agent the Admin publishes, is #553.

**Q4. Personas on an agent.**

| Option | Effect |
|---|---|
| A. One active at a time | Simple. |
| B. Several enabled, with route rules per turn | Richer. Needs a User-facing rule editor. |

**Recommended:** A, because it is simple, matches `personas.active`, and B can be added later without a migration.

**Q5. Agent creation defaults.**

| Option | Effect |
|---|---|
| A. On, up to N agents per User (proposed N = 5, Admin-set), multi-user on for fresh installs | The spec out of the box, with many agents per User. |
| B. Off until the Admin turns it on | Cautious. |
| C. On, no cap | No disk or index guard. |

**Recommended:** A, because it delivers the spec out of the box while the cap guards disk and index count.

**Q6. Default tools for Users' agents.**

| Option | Effect |
|---|---|
| A. Own memory, todo, kb_search on; web, MCP, delegate off (proposed) | Safe. Matches #288. |
| B. A plus web tools | What a Copilot-style user expects. |
| C. All off until granted | Plain chat to start. |

**Recommended:** A, because it matches #288's opt-in, and the Admin can widen it per User, and narrow it per agent.

**Q7. Sandbox isolation mechanism** (8.3).

| Option | Effect |
|---|---|
| A. A container per agent, through a sandbox manager (proposed) | Meets every requirement in 8.2. Adds a Docker-socket holder. |
| B. A container per User, a uid per agent inside | Meets the minimum (per User). Weaker between one User's agents. |
| C. One container, a uid per agent | Least resource use. Weakest. Per-agent limits are hard. |
| D. A under gVisor or Kata | Strongest. Host must support it. |

**Recommended:** A (or D where the host supports it), with tmpfs workspaces at first, because it is the only option that meets every requirement in 8.2 and keeps today's container baseline.

Sub-question: how is a workspace kept and capped (8.5)? The options are tmpfs, lost on restart
(as today); a persistent folder with an XFS project quota; or a fixed-size loop image per agent.

**Q8. Which Admin skills, personas and KBs Users get by default.**

| Option | Effect |
|---|---|
| A. None until made available (proposed) | Explicit. |
| B. The built-ins only | Useful start (`PERSONAS.md:16-18`). |
| C. All | Least setup. |

**Recommended:** A, because nothing reaches Users that the Admin didn't choose.

**Q9. A shared skill when its author edits it.**

| Option | Effect |
|---|---|
| A. Frozen copy; an edit is a new request (proposed) | No unreviewed text reaches others. |
| B. Follows the author, each edit approved again | The Admin reviews diffs. |

**Recommended:** A, because no unreviewed text reaches other people's agents.

**Q10. When a User leaves, and what the Admin sees of Users' agents.**

| Option | Effect |
|---|---|
| A. The Admin deletes a User's agents and data unseen; agent names hidden | Privacy first. |
| B. As A, with agent names visible | Easier support. |
| C. Data kept for a retention period, then deleted | Needs a setting. |

**Recommended:** A, because it puts privacy first, and a retention setting (C) can be added later.

**Q11. Group drift: how fast removal takes effect.**

| Option | Effect |
|---|---|
| A. At next sign-in, with a shorter refresh lifetime than the 7-day default (for example 8 hours) | No extra permission. Drift window of one session. |
| B. Sign-in again for Admin actions | Admin changes re-checked at once. |
| C. Periodic check through the provider's directory API | Closest to live. Needs a directory permission per provider. |

**Recommended:** A with an 8-hour refresh lifetime, because it needs no extra directory permission and keeps the drift window to one working day.

**Q12. Local sign-in when a provider is on.**

| Option | Effect |
|---|---|
| A. Off | One identity source. A lockout needs host access. |
| B. One break-glass local Admin | Recovery without the provider. |
| C. Local accounts stay on for everyone | Mixed accounts. Simplest move. |

**Recommended:** B, because it allows recovery without the provider while everyone else signs in through one identity source.

**Q13. Which certificate mode comes first.**

| Option | Effect |
|---|---|
| A. Uploaded | Works on any network. |
| B. Automatic | One click when public. |
| C. Both in issue 1 | More to test. |

**Recommended:** A, because closed enterprise networks are the main target and automatic certificates often can't work there.

**Q14. #324 event excerpts and "Admins never read chats".**

| Option | Effect |
|---|---|
| A. Keep the redacted excerpt | Useful. Some chat text shown. |
| B. Counts, labels and flows only | Strict. |
| C. A deployment setting, default B | Each enterprise decides. |

**Recommended:** C, with B as the default, because it is strict out of the box and each enterprise can opt in to excerpts.

**Q15. Entra: groups or app roles.**

| Option | Effect |
|---|---|
| A. Security groups (object ids) | Familiar. Overage needs Graph. |
| B. App roles (proposed for docs) | No overage. Assigning to groups needs Entra ID P1. |

**Recommended:** B, because app roles avoid group overage and keep the role claim small.

**Q16. Existing non-default Admin agents' memory.**

| Option | Effect |
|---|---|
| A. Keep sharing the `default` store (proposed until decided) | No change. |
| B. Each gets its own store, starting empty | Clean separation. Their past knowledge stays in `default`. |
| C. Each gets its own store, with the shared history copied | Separation with history. A copy step. |

**Recommended:** A, because nothing changes for existing Admin agents until there is a reason to split them.

**Q17. Who approves egress for a User's agent.**

| Option | Effect |
|---|---|
| A. The Admin, per agent (proposed) | Central control. |
| B. The User, within a list of domains the Admin pre-approved | Fewer requests to the Admin. |

**Recommended:** A, because an egress approval opens the network, so it stays a central decision.

**Q18. Google sign-in roles.**

| Option | Effect |
|---|---|
| A. Sign-in only, roles set by the Admin in the Console | No new Console code for roles. |
| B. Roles from Google groups through the directory API | New Console code and a Google admin permission. |

**Recommended:** A, because it needs no new Console code and no Google admin permission.

**Q19. Who chooses an agent's model, and from what list (#417).**

| Option | Effect |
|---|---|
| A. The Admin picks each agent's model; Users can't change it | Cost and tool quality stay under the Admin's control. Users ask the Admin for a change. |
| B. Users may pick their own agents' model from an Admin allowlist | Users choose speed or depth themselves, within the Admin's bounds. |
| C. Any configured model, chosen by anyone | Least control. |

**Decided 2026-12-08 (project lead): the Admin sets the allowlist; the User chooses the model at agent
creation; it is locked to the agent after that.** None of A to C above as written: the Admin
decides which models are available, the User picks from them when creating an agent, and the agent
keeps that model. The gateway enforces the agent's model and the allowlist on every turn.

**Q21. Can an Admin change a locked agent's model, for example when a model is retired? (#417)**
*Decided 2026-12-08 (project lead): A.*

| Option | Effect |
|---|---|
| A. Admin-only override, audited, with the smaller-window warning; plus a defined fallback when an allowlisted model is removed (agents on it are flagged, keep working until the model is actually unavailable, then the Admin picks a replacement per agent) | Keeps agents usable through model retirements, under the Admin's control. |
| B. No override: a retired model's agents stop, and the User creates a new agent | Simplest rule, but Users lose their agent's history and memory continuity on every retirement. |

**Decided 2026-12-08 (project lead): A.** The Admin can change a locked agent's model: Admin-only, audited,
with the smaller-window warning to the agent's Owner, and the retirement flow above. In one line: the
Admin sets the available models; the User picks one at agent creation; it is locked to the agent;
only the Admin can change it later, with an audit entry and a warning.

*Amended 2026-12-12 (#395 Q3):* the override is built in #395, beside the Admin's per-agent Ranked
Recall switch, and #391 closes when that part merges.

**Q20. Ship the agent's own name before multi-user (#417 item 1)?**

| Option | Effect |
|---|---|
| A. Yes, as a small separate Console change for today's single-agent installs | Users see the agent's real name now. The multi-user work reuses it. |
| B. No, wait for the picker in issue 3 | One change instead of two, but the "MindStone" label stays until then. |

**Decided 2026-12-08 (project lead): A,** because it is user-visible today, small, and reuses
the names source the model menu already has.

### Decided 2026-12-12: the project manager's rulings on #395's plan

#395's plan (linked from #395) asked five questions. They are recorded here as #395 Q1 to Q5, so
they don't collide with the numbering above. Section 5 is amended to match.

**#395 Q1. Which widenings need the advanced-settings permission?** Widening web, MCP, delegation,
memory, Admin skills or Admin KBs needs it. Everything else is free, and narrowing is always free.
Granting personas is free, on one condition: on a User's agent, a persona's own skill and KB lists
are intersected with the User's grants, so a persona brings only its text (5.1). The memory
widening that needs the permission is memory beyond the agent's own (shared or Admin memory);
version 1 has no key for it. Turning `tools.memory`, or the Admin's per-agent Ranked Recall switch,
back on after an Admin "off" is free: each returns the agent to the User default and reads only the
agent's own memory and Documents, plus Admin KBs the policy already grants. Both stay Admin-only and
audited. `tools.memory` gives the memory tools and the scoring done when a memory is saved;
background learning on a User's turn follows the install's learning switch (which needs the
permission to turn back on), never `tools.memory` alone.

**#395 Q2. Can the Admin see agent names on the per-agent permissions view?** No. Per-agent rows
show the creation date, the model and the Owner, never the agent's name, as Q10 A decided. To be
revisited with data if Admin testing shows the view can't be used.

**#395 Q3. Are the Admin's actions on a User's agent part of #395?** Yes. The Admin's Ranked Recall
"off" for one agent lives in the policy, so the Owner can't undo it. The model change (Q21) is
audited and warns the Owner. #391 closes when this part of #395 merges. Ranked Recall stays on by
default for Users' agents; the Admin's switch is an exception.

**#395 Q4. What does #395 close for #288?** #395 closes #288 for multi-user installs, and a
follow-up covers single-user installs. A User chatting with an Admin agent stays tool-free (Q3 A),
because Users now get tools through their own agents.

**#395 Q5. May Users' agents ask Admin agents?** Not in #395. Delegation from a User's agent reaches
only that User's own agents (5.3). Asking agents the Admin publishes (the delegation form of Q3 C)
is #553, with the rulings it still needs.

---

## 18. Effort, from this repo's own history

Ranges come from squash-merge dates and sizes in `git log origin/main`, counted in commit days.
They are not a conventional estimate. Squash dates show when work merged, not when it started.
**Console UI PRs are not counted**, except where named.

| Comparable feature | Commit days | Size |
|---|---|---|
| #322 Update from the Console (host updater) | 2 (2026-12-05 to 12-06) | `a26008b1` 601 lines, `7c2c1b55` 1,201 lines (Console `d66f2dd3c`, `dd803fd02` the same days) |
| #324 Data classification: design plus 5 PRs | 2 (12-05 to 12-06) | design `2e089c0b` 1,106; `43fee9d1` 1,883; `0a9cb209` 2,617; `c55ac027` 76; `5673f29a` 284; `ef0ed60c` 1,481 |
| #188 Experiential weighting | 1 (12-06) | `62fe572a` 4,041; `5c60ac5f` 280 |
| #125 Persona components (4 PRs) | 2 (09-28 to 09-29) | 996 to 2,482 a PR |
| #104 Skill Builder | 1 (09-28) | 796 |
| #103 Console users get the `non_owner` audience | 1 (09-28) | 885 |
| #218 Sandboxed shell | 1 (12-04) | `ac5e5579` 1,445 |
| #220 Sandbox egress | 1 (12-05) | `4f180d35` 1,682 |

| Issue | Range (commit days) | Based on |
|---|---|---|
| 1 Browser access | 2 to 3 | #322 |
| 2 Sign-in providers (Entra first) | 2 to 3, plus tenant time | Config, the provider page, relink, journeys |
| 2b Workload identity (Azure first) | 2 to 3 | Pi provider wrapper and embedder; no comparable feature |
| 3 Per-User agents | 3 to 5 | Larger than #188 and #125 |
| 3b Signed identity | 2 to 3 | Console and gateway PRs; #103 for scale |
| 4 Admin permissions | 2 to 3 | #125; #324's config section |
| 4b Sandbox per agent | 3 to 5 | #218 plus #220, plus a manager service |
| 5 Skill Builder and sharing | 1 to 2 | #104 |
| 6 Persona requests and toggles | 1 to 2 | #125 part 3 |
| 7 Renames | 1 to 2, across releases | none |
| 8 Journey scaffolding | 1 to 2 | Unknown; Console journey work not counted above |
| 9 Computer use | not estimated | No comparable feature; #229 is sized L |

---

## 19. Filed issues

**Filed on 2026-12-07, after the project lead approved this design.** Each child references the epic and lists
what it depends on. Each issue adds its own journey row behind its flag (section 15).

### Epic #387: Multi-user agents, Admin permissions, sign-in providers, sandboxes and browser access

Body: Users own many agents, each with isolated memory, recall, transcripts, Documents, weights,
personas, skills and sandbox. The Admin manages users and sets what Users may do, enforced at the
gateway. Local accounts are the default. Sign-in providers (Entra first, then Google and AWS) are
optional. The Admin turns on browser access from the Console. Computer use follows as a later
phase. Design: `docs/refactor/MULTI_USER_AGENTS_DESIGN.md`. Children: 1 (#389), 2 (#393), 2b (#390), 3 (#391), 3b (#394), 4 (#395), 4b (#396),
5 (#397), 6 (#398), 7 (#392), 8 (#388), 9 (#399). Go-live set: #389, #391, #394, #395, #388 (and
#396 if Users get the sandbox).

Done when:
- Every go-live child is closed.
- The team's UAT tester (not the author) has passed J16 to J22 on a fresh stack install, as a
  User and as an Admin.
- J23 is passed where a provider is configured.
- J24 is passed if Users get the sandbox.

### 1. (#389) Browser access from the Console: HTTPS, public address and a sign-in check from another machine [go-live]

Depends on: none.

Body:
- Off at install (loopback only). The Admin turns it on from the Console.
- A Caddy `proxy` service under a `web` profile, on an `edge` network with the Console only, with
  `/data` in a named volume.
- The installer keeps `web` in `COMPOSE_PROFILES` (`install-stack.sh:662-668`, `:819-823`).
- The host agent becomes the default on new stack installs and applies `DOMAIN_*`, the
  Caddyfile and certificates, with health checks and rollback. Request secrets are handled per
  7.4.
- Native installs keep the manual proxy.

Design section 7.

Done when:
- A fresh stack install listens only on loopback.
- With an uploaded certificate, the host checks pass, and the access check from a second machine
  passes, with a `Secure` session cookie after sign-in.
- A forced failure rolls back to loopback and names the failing step.
- Off restores loopback.
- A bad certificate or name is refused, and nothing changes.
- After `--with-ollama`, and after an update run, `web` is still in `COMPOSE_PROFILES`.
- The request's key file is gone after pickup and absent from the backup.
- LibreChat's sign-in rate limits are confirmed in this fork, with the result written in
  `STACK_DEPLOYMENT.md`.
- J16 passes, run by the team's UAT tester (not the author).
- `STACK_DEPLOYMENT.md` §3 is rewritten.

### 2. (#393) Sign-in providers for the Console, behind one interface, with Entra ID first (optional)

Depends on: 1.

Body:
- A Console **Sign-in** page with provider records (6.3). Local accounts stay the default; the
  page turns a provider on.
- The `entra` kind renders `OPENID_*`, with `OPENID_REQUIRED_ROLE` holding both the Users and the
  Admins values.
- The relink step for existing local accounts (13).
- The provider's client secret is handled per 7.4.
- Google and AWS kinds are listed as later. The interface takes them without Entra-specific code.
- The Console refuses to save a provider with an empty required-role list.

Design section 6.

Done when:
- In a test tenant: a Users-group member signs in as USER, an Admins-group member as ADMIN, and a
  non-member is refused. Removal from Admins demotes at the next sign-in.
- A relinked local account signs in through Entra and keeps its data, and its old password no
  longer works.
- Each untested item in 6.4 has a written result.
- Q11 and Q12 are implemented as decided.
- With no provider set, sign-in is unchanged.
- J23 passes, run by the team's UAT tester (not the author).

### 2b. (#390) Workload identity providers for model endpoints and integrations, Azure first

Depends on: none. Shares `MICROSOFT_TENANT_INTEGRATION_DESIGN.md` W2 and W4.

Body:
- The `WorkloadCredentialProvider` interface (6.6).
- Azure first: managed identity, workload identity federation and certificate sources; a wrapper
  giving Pi's `azure-openai-responses` provider a token provider; Bearer for the embedder; the
  audience W2 settles.
- Connectors ask the same interface for credentials by audience (Graph first).
- Replaces the planned field at `enterprise.ts:67`. Bedrock and Vertex (`:82-83`, `:98`) come
  later behind the same interface.

Done when:
- Chat and embeddings work against an Azure OpenAI deployment with no key, from an Azure VM with
  a managed identity.
- A token expiring mid-run is refreshed without a failed turn.
- No secret is stored.
- A second provider kind can be added without changing callers (shown by a test double).
- The live leg is added to `LIVE_UAT_RUNBOOK.md`.

### 3. (#391) Per-User agents, many per User, with isolated memory, recall, transcripts, Documents and weights (#71) [go-live]

Depends on: 8 (journey scaffolding).

Body:
- Agent records owned by a User or the Admin; many per User, up to the Admin cap.
- A folder per agent (4.3), including the handoff, IDENTITY.md and the weights state file.
- The audience splits into role and `agentOwner`. Every row of 4.1 is reworked.
- `/user/agents/*` routes, and a Console proxy that forwards the real role.
- First, finish the picker check in 4.2.
- Migration per section 13. #71's persona-memory setting: whether personas on one agent share
  that agent's memory.

Done when:
- A two-User, two-agent smoke shows no recall, memory tool, weights, learned-list, working-note,
  Documents or file result crosses an agent or a User.
- Admin routes return no User data.
- With multi-user off, J1 to J14 pass unchanged, and the migration smoke passes.
- The `/admin/logs` content check (T13) has a written result.
- #71's persona-memory setting exists, with a CHANGELOG entry.
- J17 and J18 pass, run by the team's UAT tester (not the author).
- Closes #71.

### 3b. (#394) Signed forwarded identity from the Console [go-live]

Depends on: 3.

Body:
- Sign where headers are resolved, `resolveConfigHeaders` (`console:packages/api/src/utils/headers.ts:163`)
  and `resolveHeaders` (`console:packages/api/src/utils/env.ts:637`). That covers chat, titles,
  activity labels and the model list.
- An HMAC over `userId`, role, model, `conversationId` and a timestamp, with a Console-only key.
- The Console's proxy routes sign the same way.
- The gateway accepts a signature until its timestamp window ends. There is no single-use nonce,
  since a run reuses its headers (section 14).
- User agents answer only signed requests. A bare service token reaches Admin agents only.
- The admin and usage proxies also check the ADMIN role (T1, T3, T4).
- Console and gateway PRs.

Done when:
- A request with the service token and no valid signature, or with an expired one, cannot reach a
  User agent, a user route or a User's model list. Shown by tests that fail on the unfixed code.
- A multi-call run (tool calls) completes with one signature.
- A User with admin capabilities but role USER can't use admin or all-usage routes.
- Key rotation is documented.

### 4. (#395) Admin permissions for what Users may do: tools, sandbox, personas, skills, KBs, agent creation (#288) [go-live]

Depends on: 3.

Body:
- `<dataDir>/admin/user-policy.json` with User, per-User and per-agent levels (5.1).
- `capabilitiesForTurn` as the one source.
- `/user/capabilities` for the Console.
- The MCP page's per-tool "allow for Users".
- Defaults per Q5, Q6 and Q8.

Done when:
- Each tool in 5.1 is offered to a User's agent exactly when granted, on the next turn after a
  change.
- A direct call to an ungranted tool fails at the gateway.
- Availability at the per-agent level works.
- A User agent never gets an Admin KB that isn't listed.
- Policy writes are audited.
- J19 passes, run by the team's UAT tester (not the author).
- Closes #288.

### 4b. (#396) A sandbox per agent: isolated workspace, limits, scoped egress, Admin policy and cleanup

Depends on: 3, 4, 3b.

Body:
- The isolation mechanism decided in Q7: a container per agent through a sandbox manager (D where
  the host supports it), with tmpfs workspaces at first.
- Per-agent exec tokens and networks.
- Limits from the policy.
- Per-agent egress lists, and proposals carrying the Owner and agent.
- Admin approval per Q17.
- Off for Users until the Admin turns it on per User.
- Cleanup on agent and User removal.

Design section 8.

Done when:
- One agent's sandbox can't read, list or reach another agent's, across Users and within one
  User, shown by tests that fail on today's shared container.
- Limits stop a runaway command.
- An egress approval opens a domain for that agent only.
- Removing an agent or a User leaves no container, network, volume, token or egress entry.
- The manager refuses any request outside its fixed type, and an id that fails `^ua-[a-z0-9]+$`.
- Reconciliation removes an orphaned labelled container, network and volume.
- `sandbox.maxRunning` is enforced.
- J24 passes, run by the team's UAT tester (not the author).

### 5. (#397) User Skill Builder for private skills, and sharing a skill with Admin approval

Depends on: 3, 4.

Body:
- `/user/skills/*` on a per-User folder.
- A per-agent choice of private skills.
- The Skill Builder in User mode.
- The agent's skill proposals go to the User's queue.
- `skill_share` with a frozen copy, installed on approval and made available through the policy
  (Q9).

Design 9.1 and 9.2.

Done when:
- A private skill added to agent 1 is offered to agent 1 only. It is not in agent 2's, User 2's
  or the Admin's lists (shown by the turn's skills block).
- A share request's detail view returns the full text.
- Approval installs exactly the frozen text (byte-compared).
- An author's edit afterwards leaves the installed copy unchanged.
- J20 and J21 pass, run by the team's UAT tester (not the author).

### 6. (#398) Persona requests to the Admin, and persona toggles per agent

Depends on: 3, 4.

Body:
- A `persona_request` kind, with its state shown to the User.
- Per-agent `enabledPersonas`, limited to available personas and checked every turn.
- Turn behaviour per Q4.

Design 9.3 and 9.4.

Done when:
- A request appears in the Admin's approvals list and can be marked done with a persona id.
- Enabling a persona on an agent makes the next reply's metadata name it; disabling removes it.
- Removing availability removes it from the next turn, shown by the reply metadata.
- J22 passes, run by the team's UAT tester (not the author).

### 7. (#392) Renames: "owner" to "admin" where it means the Admin, staged

Depends on: none for stages 1 and 2; 3 for stages 3 and 4.

Body: Section 12, in five stages.

Done when:
- Each stage merges with CI green and J1 to J14 passing.
- `mindstone doctor` warns on each old config name.
- Old stored values still read (fixture test).
- CHANGELOG entries name every rename.

### 8. (#388) User journeys scaffolding in the fresh-install gate [go-live]

Depends on: none. This comes first; each issue then adds its own row.

Body:
- A second-account helper (as J14 U5) and the API-probe helpers.
- Stack-install mode with the host agent for J16 onward.
- The flags in section 15, and README rows in the existing table.

Done when:
- The scaffolding runs on a fresh stack install with an empty journey that passes, and one
  deliberately broken assertion that fails.
- J1 to J14 still pass in both install modes.

### 9. (#399) Computer use (#229): an isolated desktop the agent drives, under approval policy [later]

Depends on: 3b, 4, 4b, and an approval-store extension for live action prompts.

Body:
- Off by default; the Admin turns it on per User and per agent.
- It runs in an isolated desktop container or VM per agent, never the host.
- The Admin's policy names the allowed apps, in prompt or allowlist mode. Driving other machines
  is out of this phase.
- Every action is audited (type, app, window; never typed text), with screenshots kept in the
  agent's own store.

Design section 10. Updates #229.

Done when:
- With it off, no computer-use tool is offered.
- With it on for one agent, that agent can drive only allowed apps in its own desktop.
- An action outside the allowlist is refused.
- Prompt mode waits for the Owner.
- Every action has an audit line.
- The host's display and input are unreachable, shown by a test.
- A journey row is added, run by the team's UAT tester (not the author).
