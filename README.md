# MindStone-Agent

> ⚠️ **BETA — not guaranteed to be functional yet.**
> MindStone-Agent is currently released as **BETA** and is under active
> development. No part of it is guaranteed to work in your environment yet.
> Read every capability below at its stated maturity — see
> [Current status](#current-status) for the exact claim taxonomy
> (**implemented** / **smoke-tested** / **live-validated** / **pending**) — and
> expect rough edges. Do not depend on it for production or unattended use.

> 🚀 **Quick start:** one command installs everything (the gateway, the web Console and its database) in Docker. See [Quick start](#quick-start).

> 🤖 **AI agents:** to install this, follow [Install guide for AI agents](#install-guide-for-ai-agents). It works step by step, with a check after each step.

🔶 **An AI agent built for the enterprise: persistent identity, memory and recall, governed by an admin, on your own infrastructure.**

MindStone-Agent is the gateway behind [MindStone Console](https://github.com/MindStone-Agent/mindstone-console). Together they give an organization a persistent AI agent that runs on its own server or cloud tenant, with its own models, and is administered entirely in the browser after a one-command install. The agent keeps its identity, history, working context and accumulated judgment across sessions; an admin decides what it may do, approves changes to its behaviour, and keeps its memory and documents away from regular users. It combines a local Gateway, the web Console, a native CLI/TUI, structured memory, append-only transcripts, Ranked Recall, context management, approvals, a sandboxed shell and Pi-backed model execution inside an isolated runtime.

MindStone-Agent is not just a chat wrapper. It is a continuity substrate: the transcript is authoritative history, the prompt is a managed working set, and memory is a layered system rather than a single retrieval feature.

## What's new in this build

Merged to main in December 2026; each item is on main now. The agent's new tools work in the owner's (admin's) own chats in the Console.

- **A plan for longer requests.** On work of three or more steps, the agent writes a short plan first, keeps it current, and marks each step done before it says the work is done. The Console shows the plan above the message box, where you can collapse it or clear it; **Plans for longer requests** on the MindStone settings page turns it off. See [docs/operations/TODO_TOOL.md](docs/operations/TODO_TOOL.md).
- **It checks before it claims, and QA comes installed.** When the agent has tools that do work or can check it, it checks before saying something is done, fixed or true, and says what it checked. A new install comes with the built-in `qa` skill installed, once: if you uninstall it, it stays uninstalled.
- **It searches your knowledge bases on purpose.** With `kb_search`, the agent can look something up in the knowledge bases its persona uses, beyond what automatic recall brought in. See [docs/operations/KNOWLEDGEBASES.md](docs/operations/KNOWLEDGEBASES.md).
- **Only QA is on by default.** The other built-in skills come installed and Off. The agent is told which skills are Off and how each is turned on (unless an Admin sets `skills.listAvailable` to `false`), so when a request needs one it can name it, say what it would do, and say how to turn it on: an Admin turns it on with **Turn on** on the Console's Skills page (it needs advanced settings), or a persona that lists it brings it on while that persona answers. See [docs/operations/SKILLS.md](docs/operations/SKILLS.md).
- **Skills load when a request needs them.** The prompt lists each skill that is on in one line, and the agent loads a skill's full instructions (`skill_load`) when a request matches it. More skills fit in the prompt: `qa` now takes about 520 characters of it instead of about 9,300. See [docs/operations/SKILLS.md](docs/operations/SKILLS.md).
- **It checks what a helper agent reports.** When the agent delegates work, it treats the reply's "done", "fixed" or "tested" as the helper's claim: it checks it before telling you, or says it's unchecked. Delegation is off on a fresh install; [docs/operations/DELEGATION.md](docs/operations/DELEGATION.md) says how to turn it on.
- **It saves what you tell it to keep.** Tell the agent a fact about yourself, a preference, a correction or a standing rule, and it saves it to memory in the same turn and says so; a rule for this conversation only goes in the conversation's working note. Undo a save on the Memory page. It doesn't save the context you give to get a task done, such as who a draft is for or a deadline.
- **It learns which memories are worth recalling.** Every memory carries the fields recall ranks it by: how often it was used, whether it prevented a mistake, when it was last used, and the owner's settings (important, long-lasting, how fast it fades). Until now nothing wrote the first three, so those boosts were always zero. The agent now writes them itself: opening a memory counts as a use, and its `memory_feedback` tool records that a memory helped or prevented a mistake. That is the agent's judgment. It never asks you whether a memory helped. A use counts at most once per memory per conversation per day, and every change is logged. Automatic recall then ranks with them. An automatic check by a decision model is available and off by default. The Console's Memory page shows each learned memory's use, and the owner can mark their own memories important or long-lasting through the admin API. See the Experiential weighting entry in [CHANGELOG.md](CHANGELOG.md).
- **It can search the web and read pages.** `web_fetch` reads a public page, and `web_search` works once a search provider (SearXNG or Brave) is set. A switch on the MindStone settings page turns them off. See [docs/operations/WEB_TOOLS.md](docs/operations/WEB_TOOLS.md).
- **The Windows installer catches up with the bash one.** `install-stack.ps1` builds from local checkouts (`-Source`, `-ConsoleSource`; `-FromGitHub` goes back to GitHub) and builds the Console from a clone at its ref, and the repository sets LF line endings (`.gitattributes`), so a clone made with Git for Windows builds. The host updater is still macOS and Linux only. See [A6](#a6-windows-powershell).
- **The Updates card shows your installer's command.** When a newer release is out, the Console's Updates card shows the command that installs it with the installer you used: PowerShell on Windows, bash on macOS and Linux. With the host updater (macOS and Linux), an admin can install it from the card. For an install built from local checkouts, the card says to pull the new release into the checkout and gives that layout's own command.

- **Built-in personas, with their own skills.** Business Development Specialist and Personal Assistant (and Security Assessment Analyst and GRC / Compliance Analyst) are on the Personas page of every install, available (not active) until you activate one; the gateway adds each once, with the built-in skills it lists, and deleting one sticks. The agent loads each skill when a request matches it. See [docs/operations/PERSONAS.md](docs/operations/PERSONAS.md#built-in-personas).
  - **Business Development Specialist:** market and customer research with cited sources (`market-research`), proposals and scopes of work with marked blanks instead of invented figures (`proposal-writer`), sales deck review and outlines (`deck-review`), and PowerPoint decks (`deck-builder`, with the deck service turned on).
  - **Personal Assistant:** email triage with draft replies (`email-triage`) and calendar events (`calendar-help`), both through the Gmail and Google Calendar connectors and both waiting for your approval; meeting notes from a transcript or notes you give it (`meeting-notes`); a deliverables list it keeps (`deliverable-tracker`); and PowerPoint decks (`deck-builder`). It can't join or record a live meeting, and it has no timed reminders.

**Coming:** scheduled tasks (#342 item 6), and with them reminders for the Personal Assistant.

## Why MindStone-Agent exists

Most AI agent sessions start over. Context windows fill, summaries flatten the work, and the next session has to infer what mattered from a lossy snapshot. Retrieval helps, but retrieval alone does not create continuity.

MindStone-Agent is designed for agents that should become better collaborators over time:

- know their role and operating rules;
- remember the human or organization they work with;
- preserve an append-only record of what happened;
- promote durable decisions and lessons into structured memory;
- automatically recall relevant prior context before inference;
- manage live context without deleting history;
- expose Gateway, WebChat, CLI, TUI, and API surfaces over the same continuity substrate.

## Core ideas

### Layered continuity

MindStone-Agent treats memory as multiple cooperating layers:

1. **Identity and standing context** — `IDENTITY.md`, `USER.md`, agent profile, and role/project rules.
2. **Authoritative history** — append-only JSONL transcripts with source metadata.
3. **Structured memory** — curated memory files, journals, `LOG.md`, and a memory index.
4. **Ranked Recall** — automatic pre-inference recall from memory and transcript sources.
5. **Live context management** — sliding-window prompt selection and compaction-aware handoff paths.
6. **Gateway and surfaces** — CLI, TUI, WebChat, REST, RPC, WebSocket, OpenAI-compatible, and OpenResponses-compatible APIs.
7. **Checkpoint and handoff discipline** — durable continuity across compaction, interruption, and session restart.

### Ranked Recall

Ranked Recall is not the agent deciding to run a search. It is an automatic continuity step between the user prompt and model inference. The current prompt, task, role, project, and channel become retrieval cues; relevant memory/transcript chunks are ranked and injected into the model’s working context before the model answers.

Manual memory search can still exist, but Ranked Recall is the substrate bringing the relevant past forward before the turn begins.

### Authoritative transcripts

The transcript is history. The prompt is a working set.

MindStone-Agent can prune, summarize, compact, or rebuild the live prompt, but those operations must not silently rewrite or delete the append-only transcript. This keeps recovery, audit, and re-indexing possible.

## Current status

MindStone-Agent is **BETA** and in active development. Claim taxonomy used throughout: **implemented** (code exists), **smoke-tested** (proven by the non-live smoke suite), **live-validated** (proven against a real endpoint/terminal), **pending** (not yet proven).

The non-live smoke suite is the source of truth for what works and is invoked
per-area with `npm run smoke:*` (see [Development and validation](#development-and-validation)).
The last recorded green pass of the *whole* suite was **49/49 on 2026-07-01**;
every subsystem that landed since ships with its own smoke leg, and those are
listed below at their individual maturity rather than folded into a single
whole-suite number.

**In the Console, proven by the fresh-install journey on main (December 2026).** The journey (`e2e/mindstone-journey` in the Console repo) installs the whole stack from scratch and drives it through the browser only. As of 2026-12-05 it passes on main:
- one-command install; guided setup in the browser (provider, model, persona, memory with a live embedding test, optional connector, About you); every setup choice can be changed later in MindStone settings;
- MindStone settings opens on an **Overview** (where setup stands, your choices, what the agent knows about you); configuration, secrets and restart sit under **Advanced**, behind a one-hour advanced-settings permission;
- **Skills page:** view, edit, install, turn on, disable and re-enable each skill; the agent can draft a skill in chat and send it to **Approvals**;
- personas built in the Console or by the agent, approved in the Console;
- **automatic recall on by default**, across chats; regular users never see the owner's memory or documents.

**Enterprise model endpoints (#126): smoke-tested, not live-validated** (the website labels them Preview). The Console registers Azure OpenAI in Microsoft Foundry, Amazon Bedrock and Google Vertex AI (with keys), and OpenAI-compatible gateways, each with a Test that sends one short message through the endpoint. None has been tested against a live service yet:
- **Azure, Bedrock and OpenAI-compatible gateways:** registration is smoke-tested through the admin API, and the Test against local stubs of their APIs (`smoke:enterprise-endpoints`). The Console journey's J11 also drives Azure through the Console against a stub; it counts in the gate only with `UAT_EXPECT_ENTERPRISE=1`.
- **Vertex:** registration, the Test and chat turns are smoke-tested through the admin API against a local stub of Google's token endpoint and Vertex (`smoke:vertex-service-account`; after an upgrade from 0.3.13-beta and 0.3.14-beta, `smoke:vertex-upgrade`). With a service account key, the Test and turns are signed by that service account and sent to the location's own Vertex host. With an API key, a turn is checked as far as Pi sending it to Google's global host with the key; no answer to it is shown, not even from the stub.

Entra ID sign-in is planned (#393), and keyless workload identity for model endpoints (#390).

**Checked in browser UAT, not yet in the journey:** chat with streaming, Stop, interrupt-and-send and a queued follow-up; automatic conversation titles; memory search in chat (owner turns only): the agent can search its memory by words, by date ("what did we talk about last week?") and by kind (conversation, journal, memory), and read a memory document.

**Usage and cost (#323), in the gateway and the Console's My usage and Usage pages:** a usage and cost ledger: one row per model call (tokens by user, agent, model, purpose and conversation, never message text), an admin-edited price table with no built-in prices, and the admin API's usage report and CSV export, where an admin sees everyone's usage and anyone else only their own (`smoke:usage`).

**Data classification (in progress, #324):** off by default. An admin turns it on and edits it in `config.json` or through the admin API (`PATCH /admin/config/classification`, advanced settings; the Console screen comes later). When it is on, each turn's message, history and handoff are labelled (detectors for credentials, card numbers, SSNs and IBANs, plus the user's pick), and a turn whose model isn't cleared for that level is routed to a cleared model or refused, with a notice from the gateway; an `approval` outcome refuses until approval exceptions land. Every model call (tool rounds, titles and summaries, image descriptions, learning) is checked against the model it actually reaches; recall, reads and tool egress aren't checked yet. Design: `docs/operations/DATA_CLASSIFICATION_DESIGN.md`.

**Agent toolbelt (in progress, #342):** the agent's instructions now say when to use each tool it has (memory search before anything about the owner, memory save and the working note for what the owner says to keep, delegate for self-contained work with its result re-checked, share_file, the sandbox's tools), and `npm run eval:tool-use` scores which tools a model calls for a labeled set of requests, with precision and recall per tool (`smoke:tool-use-eval` runs it through a gateway against a scripted stub model, with no real model). Web search and page reading, the plan (`todo`), check-before-claiming, `kb_search`, skills on demand (`skill_load`) and the delegated-claims check are on main, each with its own eval cases (see [What's new in this build](#whats-new-in-this-build)). **Coming:** schedules.

**Known limits on main** (#317): nothing writes journals yet. With `multiUser.enabled` on (it is off by default), the gateway has the `/user/agents` routes for each User's own agents (#391), for the Console to call with the admin credential and a user it signs (#394). They are switched with `mindstone config --section multiUser` on the gateway host, `PUT /admin/users-agents`, or the **Users' agents** card in the Console's MindStone settings, for an Admin with advanced settings (MindStone Console 0.2.16-beta and later) (#555). The Console's pages for Users' agents come with #534. The Console's chat model menu lists a User's own agents by name, under "Your agents", from MindStone Console 0.2.17-beta; an earlier Console lists each by its id (`mindstone/ua-...`). A User's agent answers its owner only, with its own memory, plan and Documents and no other tools, and keeps everything under `<dataDir>/agents/<id>/`, even on an install whose transcript, Pi session, memory or knowledge base settings point elsewhere (those apply to the default agent only). Nothing is learned from chats by default: implicit learning (the background decision model keeping facts, preferences and lessons, and keeping the working note) is opt-in (`memory.implicitLearning.enabled`, plus a decision model on a local Ollama, see docs/operations/LOCAL_MODELS.md), and learning from conversations runs only on a decision model whose digest passed its measurement: today nimble:latest (memory_decision v3: no line worse than the wording it replaced and nothing leaked on the dev and held-out sets, though not every line passes, which is why it stays off by default). On tev1, learning doesn't run: it has no measured entry. Doctor and the Console say which model learning runs on; connector chats are never learned from. The working note is still placed in the prompt when one exists. The agent saves what the owner tells it to keep (#342 PR B: `memory_save`, `working_note_add`), but only a whole sentence or clause (at least two words, so "Call me Ana." counts) of the owner's own typed words in a Console turn, quoted verbatim, from the current message or an earlier one of the same conversation (an attached file's text, quoted excerpts, replies, tool results, other people's messages and messages taken back by an edit or regenerate don't count, unless the gateway could not detect the edit (see the MEMORY_STRATEGY residual), and one Console admin can't save another's words; text pasted into the typed message does); up to 10 saves per tool per turn, and a save the cap stops is named so the owner can say "save the rest"; secrets are refused; there are no saves on an edited or regenerated message, from a bare service-token caller, the REST or RPC routes, the gateway's webchat page, `mindstone chat` (terminal and TUI) or a connector chat, and `memory.agentSaves.enabled` false turns them off; secret detection is best-effort; and a saved memory stays when its message is later edited away (undo it on the Memory page). Whether a model picks the right save tool is measured by a labeled eval set (`scripts/eval-sets/agent-saves.json`); on 2026-12-06, `memory_save` scored precision and recall 1.00 on `glm-5.3:cloud`, `deepseek-v4.1-flash:1017-cloud` and `qwen4:35b-a3b` (through Ollama). Memory search and Ranked Recall search the whole index (full-text plus vectors), with no row window. Experiential weighting (#188) is live: a memory the agent reads, and one the agent marks with `memory_feedback` (helped or prevented) on the owner's Console turns, gains `hits` or `prevented` and a fresh `last_applied`, at most once per memory per conversation per day, and Ranked Recall ranks with them; the decision-model use check (#199) is opt-in (tev1 recommended: 0 false uses on its labeled set, but it finds few uses; nimble over-counted). Chat-derived memories are weighted only on their owner's own turns; an admin's Console turn without a conversation id lands on the default session, so its memories are the install's and every admin sees them. LOG.md, MEMORY.md and knowledge-base sources are not weighted. The Console's Memory page shows each memory's weights read-only (times used, prevented, last used, last recalled and history); the critical, evergreen and half-life settings are in the admin API. Proposal blocks (#416): Known limit: after a list, quote or code block, runs of five or more proposal blocks can be read fail safe (raw blocks and a note asking to try again) and hold the stream until the reply ends; main records them (#515). In rare long replies with five or more proposals right after a list, a quote or code, the agent may offer none of them for approval: some can show as raw text, the others are left out, and the reply ends by asking you to ask again; the rest of the reply is kept. **Roadmap:** the rest of the learning loop (#317: working note, nightly journal), several agents in one Console (#203), Microsoft Teams live validation (#32), a Teams cloud setting for GCC High and DoD that switches the token, scope, issuer and signing-key hosts together (see #406 Q8 in [TEAMS_AGENT_STARTED_CONVERSATIONS_DESIGN.md](docs/refactor/TEAMS_AGENT_STARTED_CONVERSATIONS_DESIGN.md)), data classification and protection (#324), releases with admin-only updates (#322), the agent toolbelt (#342).

**Smoke-tested (non-live), through the 2026-07-01 full-suite pass:**

- isolated runtime under `.runtime/`, separate from global `~/.pi/agent`;
- native `mindstone` CLI, onboarding/config/auth flows, `mindstone chat`, styled `mindstone tui`;
- Gateway management through `mindstone gateway ...`;
- REST chat, HTTP RPC, WebSocket RPC, OpenAI-compatible chat completions, and non-streaming OpenResponses-compatible endpoints;
- built-in WebChat shell; canonical shared session key `agent:default:main`; append-only transcript store with source metadata;
- continuity proof suite: file-backed memory, journals, LOG, SQLite indexing/backfill/maintenance, embedding vectorization (mock embed model over the real provider-HTTP + SQLite path), Ranked Recall injection, CLI chat recall, SCRI ranking/dedup, sliding-window pruning with transcript preservation;
- local model (Ollama / LM Studio / OpenAI-compatible) and Ollama Cloud setup lanes (`docs/operations/LOCAL_MODELS.md`);
- Pi adapter commands/tools/hooks for Pi-side use;
- Pi `AgentSession` / `SessionManager` execution path (non-live).

**Smoke-tested (non-live), landed since the 2026-07-01 pass — each with its own smoke leg:**

- content system — persona overlays (`mindstone persona`), skills plus the Skill/Integration Builder (`mindstone skill`), extractive knowledgebases (`mindstone kb`), and the deterministic workflow router; every artifact sits *below* the core `IDENTITY.md`/`USER.md` and never overrides identity, user boundaries, or safety (`smoke:persona`, `smoke:skill`, `smoke:kb`, `smoke:kb-sources`, `smoke:workflow`);
- content packs — Phase 1 signed local pack lifecycle: `build` / `inspect` / `install` / `verify` / `remove` / `status` / `keygen` / `trust-add`, ed25519-signed `.mspack` bundles with a shipped-publisher trust seed, an extraction guard (path traversal refused), a prompt-surface integrity gate, and a knowledgebase whitelist (`smoke:packs` — green **2026-07-14**);
- channel connector framework v1 — a deterministic loopback reference connector, a persistent delivery queue with retry/dead-letter, fail-closed allowlist/pairing, and the approval framework (send policies + fenced action proposals); Telegram / Slack / Discord / Synapse / email / calendar / Microsoft Teams connectors implemented against the shared contract (`smoke:connector`, `smoke:telegram`, `smoke:slack`, `smoke:discord`, `smoke:synapse`, `smoke:email`, `smoke:calendar`, `smoke:teams`); Teams receives on a Gateway route (`/api/messages`) that verifies every Bot Connector token itself, against a local stub Bot Connector and test signing keys;
- App Engine / Agent Mesh v1 scaffold — in-process `runMindStone()` runtime and logically-isolated multi-agent mode (`smoke:app-engine`);
- the newest features, each with its own smoke, non-live: the sandboxed shell and its owner-approved network access (`scripts/smoke-sandbox.sh`, `smoke:egress-proxy`, `smoke:egress-approval`), files the agent hands the user (`scripts/smoke-files.sh`), MCP tools, the deck service and stack MCP add-ons (`smoke:mcp`, `smoke:decks`, `smoke:stack-mcp-urls`), delegation (`scripts/smoke-delegate.sh`), each agent's own persona and delegation switches (`smoke:agent-persona-delegation`, with its mutation check `smoke:agent-persona-delegation-mutation`), images in a chat turn (`scripts/smoke-chat-vision.sh`), and document upload into knowledge bases (`smoke:kb-upload`).

**Live-validated (2026-07-01):**

- fresh install/onboard/TUI E2E in a real terminal (pty): `mindstone reset --keep-pi-auth` typed confirmation → complete onboarding from scratch with in-flow identity activation → TUI turn → `/quit` clean exit;
- local/OpenAI-compatible model route end-to-end: fresh runtime → isolated `models.json` provider → pi-session `AgentSession` → live local HTTP endpoint → response in the canonical transcript (`smoke:local-route`);
- Ollama local probe (real Ollama daemon model listing) and Ollama Cloud model listing (`https://ollama.com/v1/models`).

**Live-validated (2026-08-05), all three unblocked by connecting the first authenticated provider:**

- Ollama Cloud live chat, on aarch64 (Debian 11, Node 24): isolated `models.json` provider → pi-session route → `deepseek-v4-pro:cloud` → real answer with tool use, persisted to the canonical transcript, reachable identically through `mindstone chat --once` and the Gateway REST surface, and surviving a reboot under systemd (issue #3 residual);
- live authenticated Pi-session prompt/**stream** validation (issue #7): `smoke:pi-session-live` exit 0, `ok: true`, 25 stream events with 24 persisted;
- live **compaction** validation (issue #8): `smoke:pi-session-live` with `MINDSTONE_PI_SESSION_LIVE_COMPACT=1`, exit 0, a real `AgentSession.compact()` summary. The probe session was 4 entries, so this proves the mechanism, not summary quality on a long conversation.

Bounds and what remains untested for these three: `docs/operations/LOCAL_MODELS.md`.

**Pending (documented, not claimed):**

- human-at-keyboard TUI `/quit` spot-check (pty-verified already);
- live validation of the production channel connectors against real Telegram / Slack / Discord / Synapse / email / calendar / Microsoft Teams services (the framework and connectors are smoke-tested non-live only);
- pack registry Phase 2 — the signed static registry index and a `mindstone packs install <id>` auto-resolver (Phase 1 install is manual from a local `.mspack` + `.sig`);
- Microsoft Teams: the live tenant leg (a real Entra app, Azure Bot and public HTTPS endpoint) of `docs/operations/TEAMS_CONNECTOR_DESIGN.md` §7 (#32); the connector is smoke-tested non-live only.

## Media and demos

- YouTube channel: <https://www.youtube.com/@MindStoneAgent>
- Videos playlist: <https://www.youtube.com/playlist?list=PLFgIjBvcsqPrZPVf5AIH0gBQXUvvk4gkG>
- First video: <https://www.youtube.com/watch?v=kMPmOvRrg2c>

## Quick start

### Install everything (Docker)

The gateway, the web Console and its database, all in Docker. You need Docker with Compose v2 or newer (Docker Desktop on macOS or Windows; Docker Engine on Linux), and `git`:

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | bash
```

The installer asks for the Console admin's email, name and password (the password isn't shown), builds and starts the stack, and ends with `Open http://localhost:3080` (if 3080 is in use it asks for another port first). Sign in there: the **Set up MindStone** banner walks you through the model, the persona and memory. For memory, setup finishes after an embedding test passes, or when you choose **Skip memory for now** (recall then works by words only); Ollama is the simplest source for it (see [A4](#a4-finish-setup-in-the-console), which also covers Ollama Cloud models). On macOS, Ollama on this machine is used as it is, for chat and for embeddings. On Linux, Ollama on the host has to listen on the Docker bridge address, or add `--with-ollama` to run it in the stack (see path A0 below).

Don't run it with `sudo`: on Linux, add your user to the `docker` group instead.

On Windows, run this in PowerShell (Windows PowerShell 5.1 or PowerShell 7), with [Docker Desktop](https://docs.docker.com/desktop/) running, [Git for Windows](https://git-scm.com/download/win) installed and, for local models, [Ollama for Windows](https://ollama.com):

```powershell
irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.ps1 | iex
```

It does what the bash installer does, into `%USERPROFILE%\.mindstone-stack`, with the Console's database in a Docker volume; it needs no WSL shell. For its options and checks, see [path A6](#a6-windows-powershell). Alternatively, run the bash command above in a WSL 2 terminal (Ubuntu, for example) with Docker Desktop's WSL integration turned on for that distribution; Ollama for Windows is reached the same way as on macOS. The WSL 2 path has not been tested on Windows yet.

Everything lives in `~/.mindstone-stack`. Running the same command again updates the stack and keeps your secrets and data. For the options, and a step-by-step with a check after each step, see [Install guide for AI agents](#install-guide-for-ai-agents), path A; for what runs where, see [Docker](#docker).

### Install from the public repository

The gateway and the `mindstone` CLI only, natively on this machine (Node.js 22.19 or newer):

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install.sh | bash
mindstone onboard
```

Custom install directory:

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install.sh | \
  bash -s -- --dir "$HOME/Projects/MindStone-Agent"
```

The installer clones or updates the repository, installs dependencies, builds the vendored Pi base, initializes isolated runtime directories and, on a first install, the runtime config (not onboarded yet), and links the `mindstone` CLI onto your PATH unless `--no-link` is used. `mindstone onboard` finishes setup in a terminal; to set up in the web Console instead, see the [install guide for AI agents](#install-guide-for-ai-agents), step B2(b).

### Install from source

```bash
git clone https://github.com/MindStone-Agent/MindStone-Agent.git
cd MindStone-Agent
npm install
npm run install:native
npm run link:cli
mindstone onboard
```

For an unlinked checkout, use:

```bash
./node_modules/.bin/mindstone status
```

### Install from one repository (the Console in `console/`)

If you keep MindStone-Agent and the Console in one repository, with the Console's checkout in a `console` folder at its top, install the stack from it with both local-checkout options. From the top of that repository:

```bash
./install-stack.sh --source . --console-source ./console --admin-email <the person's email>
```

```powershell
powershell -ExecutionPolicy Bypass -File .\install-stack.ps1 -Source . -ConsoleSource .\console -AdminEmail <the person's email>
```

Both images are built from the folders as they are, and the compose file and the Console's config come from them. The paths are kept in `.env`, so to update, pull the repository and run the same command again. The PowerShell command has been run end to end on Windows 11. The bash installer checks that each folder holds what the build needs (its `Dockerfile`, and the Console folder its `mindstone/` config) and refuses a path with spaces; unlike the PowerShell installer, it doesn't check line endings. This layout hasn't been run end to end with the bash installer yet. When a newer release is out, the Console's Updates card says the same: pull it into the repository (git pull, or check out the tag), then run the command again. Options and checks: [A1](#a1-install) (bash) and [A6](#a6-windows-powershell) (Windows).

### Choosing a model

We recommend a model from the Qwen, DeepSeek, GLM, Kimi or MiniMax families, run locally where its size fits your machine, or through Ollama Cloud (see [A4](#a4-finish-setup-in-the-console)). The tool-use evals for this build were run through Ollama on `qwen4:35b-a3b`, `deepseek-v4.1-flash:1017-cloud` and `glm-5.3:cloud`. Small local models (`qwen4:35b-a3b` in our tests) often skip the plan (`todo`) on multi-step requests (recall 0.25), while larger models such as `glm-5.3` and `deepseek-v4.1-flash` use it more (0.63 to 0.75). Saving what you tell it worked on all three (`memory_save` precision and recall 1.00). To measure your own model, from a built source checkout ([Install from source](#install-from-source)), run `npm run eval:tool-use -- --base-url <url> --model <model>` (add `--set scripts/eval-sets/agent-saves.json` for the save tools); see [docs/operations/LOCAL_MODELS.md](docs/operations/LOCAL_MODELS.md).

## What to try after setup

These are in the Console, signed in as an admin, from the **MindStone** section of the left sidebar. Changes marked "advanced" need advanced settings turned on first (MindStone settings, **Advanced settings**; it lasts one hour).

- **Documents.** On the **Documents** page, add a `.md` or `.txt` file. The agent then recalls it in chat and cites it by its file name. A persona can have documents of its own, added on the **Personas** page. See [docs/operations/KNOWLEDGEBASES.md](docs/operations/KNOWLEDGEBASES.md).
- **Images.** Attach a screenshot in a chat and ask about it. The image is read by the answering model when that model is recorded as reading images (the Console's setup records this for a local Ollama or Ollama Cloud model that Ollama says has vision, and the gateway records it at start for a model set up before that), or else described by the **Vision model** chosen on the **Models** page. With neither, the agent is told it can't see the image and where a vision model is set.
- **The sandbox and network approvals.** Turn on the sandboxed shell (advanced): in MindStone settings, choose the config section `sandbox` and save `{ "enabled": true }`. The agent's shell and file tools then run in the stack's `sandbox` container, which reaches no network until you approve a domain. When a task needs one (a package index, say), the agent asks, and you approve (advanced) or reject the card on the **Approvals** page. See [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md); files the agent hands you are in [docs/operations/FILES.md](docs/operations/FILES.md).
- **Web search and reading pages.** The owner's turns have `web_fetch` (read a public page) by default, and `web_search` once a search provider (SearXNG or Brave) is set; Settings has the switch to turn them off. See [docs/operations/WEB_TOOLS.md](docs/operations/WEB_TOOLS.md).
- **A plan for multi-step work.** The owner's turns have `todo`: the agent writes the steps of a longer request, keeps them current, and marks them done before it says the work is done. The Console shows the plan beside the chat; edits and regenerates take it back. See [docs/operations/TODO_TOOL.md](docs/operations/TODO_TOOL.md).
- **MCP tools.** On the **MCP servers** page (advanced), add an MCP server by its https address and allow its tools one at a time. See [docs/operations/MCP.md](docs/operations/MCP.md). The optional deck service adds a PowerPoint builder this way: [docs/operations/DECKS.md](docs/operations/DECKS.md). Plain http is accepted only for the stack's own MCP services, at the exact addresses the gateway's environment names: the deck service's `MINDSTONE_DECKS_MCP_URL`, and `MINDSTONE_STACK_MCP_URLS` for an add-on's container in a compose override ([Stack MCP add-ons](docs/operations/MCP.md#stack-mcp-add-ons)).
- **Delegation.** A fresh install has one agent, `default`, so there is no `delegate` tool yet. Add a second agent to turn it on: see "Trying it on a fresh install" in [docs/operations/DELEGATION.md](docs/operations/DELEGATION.md).

## Install guide for AI agents

This section is written so an AI coding agent (Claude Code, Codex and similar) can install and run MindStone-Agent from start to finish; humans can follow it too. Every step ends with a check, and you shouldn't move on until the check passes. **Never print a token, password or credential into your output.** Write secrets straight to files, as the commands below do, and check them by counting, never by showing them.

Choose **one** path:
- **A. The whole stack in Docker (recommended).** The gateway, the web Console and MongoDB run in Docker, set up by one installer. Nothing is built on the host, and setup finishes in the Console.
- **B. Native.** The gateway and the `mindstone` CLI run on this machine (Node.js 22.19 or newer). Set it up in a terminal (`mindstone onboard`), or add the Console separately from its own repo.

### A. The whole stack in Docker

The commands below assume the default install folder `~/.mindstone-stack` and the default ports: the Console on `127.0.0.1:3080` and the gateway on `127.0.0.1:19789`. Both listen on loopback only.

#### A0. Requirements

- macOS or Linux (arm64 or x86_64), with `curl` and `git`. On macOS, `git` comes with the Command Line Tools: `xcode-select --install` if `git --version` asks for them. For Windows, see [A6](#a6-windows-powershell).
- Docker with Compose v2 or newer: Docker Desktop on macOS, or Docker Engine with the Compose plugin on Linux. Docker must be running.
- About 10 GB of free disk space for the images. The first build takes 10 to 20 minutes.
- Your user can run Docker. On Linux, that means being in the `docker` group (`sudo usermod -aG docker $USER`, then log in again). Don't run the installer with `sudo`: it would install into root's home, with root's ids.
- Optional: [Ollama](https://ollama.com) on this machine, for local models and embeddings.
  - **macOS (Docker Desktop):** nothing to do.
  - **Linux:** the containers reach the host at its Docker bridge address (usually `172.17.0.1`; see `ip -4 addr show docker0`), and Ollama listens on `127.0.0.1` by default. The simplest choice is `--with-ollama` (step A1), which runs Ollama in the stack. To use the host's Ollama instead, set `OLLAMA_HOST=172.17.0.1` (the Docker bridge address) in its service's environment. `OLLAMA_HOST` takes one address, so this replaces `127.0.0.1`: the host's own `ollama` command and anything else that uses `localhost:11434` then need `OLLAMA_HOST=172.17.0.1` too. Don't bind it to `0.0.0.0`: Ollama's API has no authentication, so that opens it to your whole network.

**Check:**

```bash
docker info >/dev/null && docker compose version
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3080
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:19789/health
```

The first prints `Docker Compose version` and a version of 2 or newer (for example `v2.33.1`, or `5.3.1` on current Docker Desktop); 1.x is too old. The other two print `000`: nothing is using port 3080 or port 19789 yet. A native MindStone gateway (path B) uses 19789; stop it, or choose other ports in step A1. The installer checks both ports first too: if a default is taken it asks for another (or picks one when there is no terminal), and if a port you gave with `--console-port` or `--gateway-port` is taken it stops with a clear message.

#### A1. Install

Without a terminal to type into, pass the admin's email. The installer then generates the admin password into `~/.mindstone-stack/admin-password` (mode 600) and prints the file's path, never the password:

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | \
  bash -s -- --admin-email <the person's email>
```

A person at a terminal can leave out `--admin-email` and answer the prompts instead. Either way the details are checked before the build: the email must be one the Console accepts (no quotes, and no dot first, last or doubled before the `@`), the name must be 3 to 80 characters, and the Console username is the email's local part (letters, digits, `.` and `_`), made longer when it's under 2 characters or already taken.

The Console makes only its first account an admin. When it already has accounts, the installer sets the new account's role to `ADMIN` in its database and says so; either way it checks that the role is `ADMIN` before reporting success. If an account with that email already exists, the installer creates none and sets no password: an admin signs in with its own password, and for a regular user it prints the command that makes it an admin (or re-run with another `--admin-email`).

Options go after `bash -s --`:
- `--dir <path>`: the install folder. It must be new, empty, or an earlier stack install (it carries a `.mindstone-stack` marker file). The installer resolves the path physically first (following `..` and any symlinked parent, as `/tmp` is on macOS), then refuses any other folder, a symlink given as the folder itself, your home folder, and any folder that contains it.
- `--ref <git ref>` and `--console-ref <git ref>`: the MindStone-Agent and Console versions to build, `main` by default: a branch, a tag or a full commit. The Console is fetched at its ref as a shallow clone into `console-src` in the install folder and built from there; the installer prints the commit and keeps it in `.env` as `CONSOLE_COMMIT`. Each run fetches it again at the ref it is given.
- `--source <path>` and `--console-source <path>`: build from local checkouts instead, such as a fork or a private copy cloned with your own credentials. The compose file and the Console's config come from the checkouts too, and `.env` keeps both paths for later runs; `--from-github` goes back to GitHub. To serve the stack to other people (HTTPS, accounts, branding, a cloud provider), see [docs/operations/STACK_DEPLOYMENT.md](docs/operations/STACK_DEPLOYMENT.md).
- `--admin-name <name>`.
- `--console-port <n>` and `--gateway-port <n>`: the Console's and the gateway's ports on 127.0.0.1 (3080 and 19789 by default). The installer checks both first, before it downloads or builds anything. A port you give is never changed: if it is in use, the run stops and names the flag. When you don't give one and the default is in use, a person at a terminal is asked (`Port 3080 is in use. Port for the Console [3081]:`, with the next free port offered and the answer checked); with no terminal, the installer takes the next free port (Console 3081 to 3099, gateway 19790 to 19809) and says so, in the output and at the end. A re-run keeps the ports saved in `.env`; if another program has taken one since, it is changed the same way and the summary says the address changed.
- `--with-ollama` runs Ollama in the stack too, and `--without-ollama` goes back to Ollama on this machine. If you switch after setup is done, also change the Ollama provider's address in the Console (Settings, **Your setup**, model provider): chat keeps the address it was set up with, while memory follows the new one, because memory embeddings take the first address set in this order: `EMBEDDER_BASE_URL` (or `OLLAMA_EMBEDDER_BASE_URL`), then `OLLAMA_BASE_URL` (the stack sets it), then the first Ollama provider in models.json (the one the Console's provider step saves), then `http://127.0.0.1:11434/v1`.
- **The host updater is on by default** (macOS and Linux): an Admin can install a newer release from the Console (MindStone settings > Updates). It runs every minute but acts only when an Admin presses Update there, and it backs up first (the Console's database included), checks health and rolls back. `--without-updater` turns it off, and the choice is remembered; `--with-updater` turns it back on. Upgrading an install whose updater was left off without a choice turns it on, and the summary says so. It needs `python3` and launchd or a systemd user session; without them the installer goes on without it and says why. See [docs/operations/UPDATES.md](docs/operations/UPDATES.md).
- `--ollama-url <url>`: Ollama as the gateway container sees it, ending in `/v1`. Inside the container `localhost` is the container itself, so the installer warns about it. For Ollama on another machine, give its fully qualified name or its address: the gateway's resolver doesn't add your host's search domain to a short name.
- `--project <path>` approves a folder of yours, a git clone, as the agent's project folder (#613): the sandbox mounts it read-write at `/workspace/project`, with its `.git` read-only, and runs as the folder's owner, so its edits are yours and yours are its. The installer checks it first and refuses, naming the reason and writing nothing, a folder the sandbox shouldn't have: a home folder or a hidden folder in one, a system folder, the install folder, a root-owned folder, a folder without `.git`, a repository with submodules, a folder on a file system other than APFS (macOS) or ext4, xfs and btrfs (Linux), and the rest listed in [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md#project-folder). Each refusal says what to use instead. In WSL (Windows), `--project` is refused for now with the same words as `-Project` below. `.env` keeps it (`MINDSTONE_PROJECT_DIR`), so a re-run keeps it; run with another path to change it, and `--no-project` to remove it. The folder itself is never touched. Only this flag sets it: `MINDSTONE_PROJECT` below is the Docker Compose project name, not the folder.
- `--agent-sandboxes` and `--no-agent-sandboxes` (#396): per-agent sandboxes, where each agent's shell tools run in a sandbox of its own, made on demand by an engine guard (`sandbox-guard`, the only container with the Docker socket). A fresh install gets them by default on an accepted engine, which for now is Docker Engine on a native Linux host (rootful, at `/var/run/docker.sock` or `/run/docker.sock`); on any other engine, and when a check fails, it uses the shared sandbox and prints why. An existing install gets them only with `--agent-sandboxes`, which refuses, changing nothing, when a check fails; an update never sets them up. Before setting them up, the installer prints what changes for your agents. `.env` keeps them, so later runs and updates keep them. `--no-agent-sandboxes` removes this install's sandboxes first, then goes back to the shared sandbox. `--project-agent <id>` names the one configured agent that gets the project folder with them (`default` by default). The checks, the `.env` keys and what changes are in [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md#per-agent-sandboxes). With them, `.env` holds `COMPOSE_FILE`, so a plain `docker compose` in the install folder uses the same files the installer does.
- `--users-agents on|off` (#555): Users' agents (each person's own agents, with their own memory, Documents and conversations) on or off, for a fresh install. It is set in the gateway image just built, before the stack first starts, through the same core function as `PUT /admin/users-agents` (the Console's switch) and `mindstone config --section multiUser` (the same checks, migration and audit, with `source` `installer` in the gateway's admin audit log). Before it applies the change, the installer prints what the change does, in the same sentences as `mindstone config`: turning on says that signed identity is enforced and the Console's signing key is required, without the restart `mindstone config` mentions, since nothing runs yet; `off` on a fresh install is already the default, so there is nothing to print. A refused run prints none of them. Turning on needs a Console that signs requests: the installer sets up its key in the same run, and with a Console that can't sign the run stops with "Users' agents need the Console's signing key, and this gateway has none. ..." before anything starts, puts the stack's files back, and leaves `gateway.env` as it was (the key is written there only after this step). If the MindStone-Agent image just built couldn't be checked for signed identity, no key is set up, and `--users-agents on` stops and asks you to run it again. If the change itself fails after the gateway's entrypoint has written its config, the run stops and says what the gateway's volume now holds. An install whose gateway already has a config (one that has started before) is switched in the Console (Settings, Users' agents) or with `mindstone config --section multiUser` (step B5.8 says how, on the Docker stack too). There the installer refuses an option that would change Users' agents: before it writes anything when it can read the gateway's volume first, and otherwise after the build, with the stack's files put back. Running the same command again with the value Users' agents already have (the way to update) goes ahead and leaves Users' agents as they are, when core's checks pass on that config; otherwise it is refused as above, and the same command without the option updates the install. Without the option nothing changes, and Users' agents stay off. The limit per person isn't an installer option: set it in the Console or with `mindstone config`. On Windows it is `-UsersAgents On` or `-UsersAgents Off` ([path A6](#a6-windows-powershell)).

The Compose project name (`mindstone-stack` by default) is an environment variable, and so are the ports (the flags above win over them). Set them on `bash` (not on `curl`). The installer reads only its own variables from your shell (`CONSOLE_PORT`, `MINDSTONE_GATEWAY_PORT`, `MINDSTONE_PROJECT`, `MINDSTONE_REF`, `CONSOLE_REF`, `MINDSTONE_OLLAMA_BASE_URL`, `MINDSTONE_DIR`), and runs its own `docker compose` commands with every `COMPOSE_*` variable and every variable `compose.yml` reads unset, so those come from `.env`. Ports are chosen in this order: the flag, then the variable, then the value saved in `.env`, then the default. A port given by a variable is a choice you made, so the installer stops if it is in use, as it does for a flag:

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | \
  bash -s -- --console-port 3090 --gateway-port 19790 --admin-email <email>
```

Flags and variables accept any port from 1 to 65535, as before; the questions the installer asks accept 1024 to 65535.

A project name belongs to one install folder. Before it changes anything, the installer looks for containers of that name, running or stopped, and reads the folder Compose recorded for them. Containers from another folder stop the run, and the message names that folder: update that install, or install this one under another name, as in `curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | MINDSTONE_PROJECT=mindstone-two bash -s -- --dir ~/mindstone-two`. A recorded folder that no longer exists, or that the installer can't open, stops the run too, unless it is this install's own folder given again with the same `--dir`. While that stack is running (another user's install, Docker shared with Windows or WSL, or another machine using this Docker), or when Docker can't say whether it is, the only way on is another name, which leaves that stack alone; if it is this install, moved to the new folder while it ran, stop its containers and run the installer again, and it offers their removal. When it is stopped, you can also remove its containers first with `docker rm -f $(docker ps -aq --filter "label=com.docker.compose.project=<name>")` (its data volumes are kept); if you moved that install to the new folder, do that and run the installer again, and its data volumes are used again. Running the installer again for the same folder updates it as before, also after that folder was deleted.

If the installer chose or you gave other ports, use them in place of 3080 and 19789 in the checks below (the summary says which). The installer saves them in `~/.mindstone-stack/.env`, so later runs and `docker compose` commands use them too.

What it does:
- checks Docker and Compose v2 or newer;
- downloads the compose file and the Console's config, pinned to the refs;
- generates every secret into two 600 files, `gateway.env` and `console.env`. The admin credential's plaintext is only in `console.env`; the gateway gets its sha256;
- sets up signed identity ([docs/gateway/SIGNED_IDENTITY.md](docs/gateway/SIGNED_IDENTITY.md)): the Console's signing key goes in `console.env` (`MINDSTONE_IDENTITY_SIGNING_KEY`, made once), and its public key in `gateway.env` (`MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS`), read from the Console image it has just built. The gateway gets the public key only when that Console signs (its image carries the signer's marker) and the MindStone-Agent being installed verifies; the private key never leaves `console.env`. With a Console older than signed identity, the gateway gets no key and the installer says so: enforcement stays off until the Console is updated. While Users' agents are on (`multiUser.enabled`), it refuses a MindStone-Agent version that doesn't verify signed identity, and a Console that can't sign requests ("update the Console (CONSOLE_REF) or turn multiUser.enabled off, then re-run"). Where the files show it (a checkout, the installer's clone, a release on GitHub), that is before anything is written or built. The images it builds are checked too: a refusal there comes after the build and before anything stops or starts. A Console built from a git URL (`CONSOLE_BUILD_CONTEXT` in `.env`) is checked in its image only, so on that path the build comes first. A MindStone-Agent built from a git URL (`MINDSTONE_BUILD_CONTEXT`) or set by a `compose.override.yml` is checked twice: its files on GitHub at `MINDSTONE_REF` (the marker), before anything is written, and then the image built (the verifier). A run that stops between the start of the build and the stack's start (a refusal, a failed build, a crash, Ctrl-C) puts back the stack's images (gateway, sandbox, egress and Console), `.env`, `compose.yml`, `librechat.yaml` and `console.env.example` as they were. There is no flag that skips either check;
- builds the stack (`docker compose build`), reads the Console's public key, starts it (`docker compose up -d`) and waits until the gateway and the Console answer;
- if it stops after getting the stack's files and before starting the stack (an error, Ctrl-C), puts `.env`, `compose.yml`, `librechat.yaml` and `console.env.example` back as they were at the start of the run (a first install is left with an empty `.env`), and once the build has started the stack's images too, so a later `docker compose up` runs what was running;
- creates the Console admin account;
- prints `Open http://localhost:<the Console's port>` (3080 unless another was chosen), and how to stop, update and uninstall.

**Check:** the installer exits 0 and prints `Open http://localhost:3080` (or the Console port it says it chose). Then:

```bash
cd ~/.mindstone-stack && docker compose ps --format '{{.Service}} {{.Status}}'
```

It lists `gateway` as `Up … (healthy)`, and `console`, `mongodb`, `meilisearch`, `sandbox` and `egress` as `Up`. With `--with-ollama`, `ollama` is listed too.

#### A2. Check the secrets and the gateway

Run these in `~/.mindstone-stack`. They count and compare, and never show a value:

```bash
cd ~/.mindstone-stack
grep -cE '^(CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN)=.+' console.env
grep -cE '^MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:' console.env
grep -cE '^MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=ed25519:' gateway.env
grep -c 'ed25519-priv:' gateway.env
ls -l gateway.env console.env | cut -c1-10
curl -s http://127.0.0.1:19789/health
TOKEN_HEADER="Authorization: Bearer $(sed -n 's/^MINDSTONE_AGENT_GATEWAY_TOKEN=//p' gateway.env)"
curl -s -o /dev/null -w '%{http_code}\n' -H "$TOKEN_HEADER" http://127.0.0.1:19789/v1/models
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:19789/v1/models
unset TOKEN_HEADER
```

**Check:**
- the counts are `6`, `1`, `1` and `0`: the Console's signing key is in `console.env`, its public key in `gateway.env`, and no private key in `gateway.env`. With a Console older than signed identity the third count is `0` (the installer said so); `mindstone doctor` then says to update the Console. Both files show `-rw-------`;
- `/health` prints JSON with `"ok":true`;
- `/v1/models` prints `200` with the token and `401` without it.

#### A3. Check the Console and sign in

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3080
```

**Check:** it prints `200`. Signing in works: with a generated password, this prints `200` without showing it (`--data @-` reads the request from stdin):

```bash
cd ~/.mindstone-stack
printf '{"email":"%s","password":"%s"}' "<the admin's email>" "$(head -n 1 admin-password)" | \
  curl -s -o /dev/null -w '%{http_code}\n' -H 'Content-Type: application/json' --data @- http://127.0.0.1:3080/api/auth/login
```

Tell the person where the password file is. They should sign in once, store the password somewhere safe, and delete the file.

#### A4. Finish setup in the Console

Setup is done in the Console, in a browser: skip `mindstone onboard`, and don't set `routing` yourself. The person signs in at <http://localhost:3080> (or the Console port the installer's summary gave). Until setup is finished, an admin sees a **Set up MindStone** banner; the same setup is at <http://localhost:3080/mindstone/onboarding>. It chooses the model provider, the model and the persona, then sets up memory (an embedding model with a live check; with Ollama the Console can download it; or **Skip memory for now**, so recall finds memories by their words until memory is set up in Settings), optional chat connectors, and a short **About you** step. Its first step asks the person to type `enable advanced settings`.

Ollama on this machine is reached from the gateway container as `http://host.docker.internal:11434/v1`: the Ollama choice in setup is already filled in with it. To check the container reaches it:

```bash
cd ~/.mindstone-stack && docker compose exec gateway curl -s -o /dev/null -w '%{http_code}\n' http://host.docker.internal:11434/api/tags
```

**Check:**
- that prints `200` (only if you use Ollama on this machine);
- before setup, `docker compose exec gateway ./scripts/mindstone doctor` ends with `Result: failed`, and its one failure is `routing.mode: No model configured`, with the fix (expected until setup finishes); `memory.sqlite` warns that it has no index yet;
- once setup is finished, the banner is gone, `routing.mode` shows `pi-session`, and a chat message gets a real answer; the doctor still ends with `Result: ok`, and its `piSession.isolation` line passes with a note: the agent dir is `/home/node/.pi/agent`, but in the container that is the stack's own `pi-agent` volume (#242).

The `mindstone` CLI runs inside the gateway container as `docker compose exec gateway ./scripts/mindstone <command>`, for example `status`, `doctor` or `config`. Interactive commands (`onboard`, `auth login`) need `docker compose exec -it`.

**The memory step.** Setup is finished once memory is set up (you choose an embedding source and model, press **Test**, and the test has to pass) or skipped: **Skip memory for now** finishes the step without an embedding model, and recall then finds memories and documents by their words only, until memory is set up from the Console's **Your setup** or Memory page. Until one of the two, the banner stays. With an embedding model set, every turn is embedded after its reply so memory search can find it, **also when automatic recall is off**: turning recall off stops memory being added to prompts, not turn text going to the embedding model. With memory skipped, turns are indexed by their words and nothing is sent anywhere. The memory step offers:
- **Ollama (local)**: the simplest. Ollama on this machine, or in the stack with `--with-ollama` (step A1). It suggests `nomic-embed-text` or `mxbai-embed-large`, and when the model is missing it offers **Download model**. It embeds at the address in `OLLAMA_BASE_URL` on the stack, or, on a native install (which sets no variable), at the first Ollama provider in models.json (the one the Console's provider step saves). `EMBEDDER_BASE_URL` (or `OLLAMA_EMBEDDER_BASE_URL`) set on the gateway sends embeddings elsewhere. If that Ollama needs a key, put it in `EMBEDDER_API_KEY` on the gateway: on the stack, add it to `~/.mindstone-stack/gateway.env` and run `cd ~/.mindstone-stack && docker compose up -d gateway` (a restart from the Console or `docker compose restart gateway` keeps the old environment); on a native install, add it as an `export` line in `.runtime/env.local`, then restart the gateway. That key is sent only to an address the gateway's host set (a variable, or the default `http://127.0.0.1:11434/v1`), never to a saved provider address. Memory doesn't read `OLLAMA_API_KEY`, which is Ollama Cloud's. When **Test** fails it says why, with the address it tried: for example `couldn't reach http://192.168.5.2:11434/v1/embeddings (connection refused: nothing is listening at that address; ECONNREFUSED)`, a host name that doesn't resolve, a TLS error, a closed connection, no answer within 45 s, or the HTTP status Ollama answered with.
- **OpenAI** or an **OpenAI-compatible endpoint**: these use the key and address set in the gateway's environment, not a key typed in the page. Use `EMBEDDER_API_KEY` for the key, not `OPENAI_API_KEY`, and `EMBEDDER_BASE_URL` for a compatible endpoint's address. **OpenAI** embeds at `https://api.openai.com/v1` unless `EMBEDDER_BASE_URL` sets another address (it doesn't read `OPENAI_BASE_URL` as its address: set to another address with no `EMBEDDER_BASE_URL`, memory sends nothing and the **Test** says so). It sends `EMBEDDER_API_KEY` to whichever address it embeds at, and falls back to `OPENAI_API_KEY` only at OpenAI's own address. In the Docker stack, add them as lines (for example `EMBEDDER_API_KEY=…`) to `~/.mindstone-stack/gateway.env` and run `cd ~/.mindstone-stack && docker compose up -d gateway`; a variable exported in your shell doesn't reach the container. On a native install, write them as `export` lines in `.runtime/env.local` (for example `export EMBEDDER_API_KEY="..."`; see [Runtime isolation](#runtime-isolation)). An OpenAI-compatible endpoint never reads `OPENAI_API_KEY`, and by default the gateway removes it, with the other hosted provider keys, from the environment it inherits. Without Ollama on this machine, `--with-ollama` (step A1) is the simplest source for memory.
- **Your Azure OpenAI endpoint** or **your enterprise gateway**, when one is registered as a model provider: it uses that endpoint's saved address and key, and you type the name of its embedding model or deployment.

Ollama Cloud is not one of the memory choices, so an install that chats on Ollama Cloud still needs one of these for memory, or skips it for now.

**Using Ollama Cloud (for example `glm-5.3`).** There are two ways to reach an Ollama Cloud model from the stack:
- **Through Ollama on this machine.** Sign Ollama in to your ollama.com account and pull the cloud model: `ollama signin`, then `ollama pull glm-5.3:cloud`. In setup, choose **Ollama (local)**: the gateway reaches the host's Ollama at `http://host.docker.internal:11434/v1` (above) and lists the models that Ollama lists. On Linux the host's Ollama must listen on the Docker bridge address first (see A0). This way the same Ollama can also serve the embedding model for memory. The tool-use evals for this build reached `glm-5.3:cloud` and `deepseek-v4.1-flash:1017-cloud` this way, through the eval harness rather than the Console's setup; the signing in and the `:cloud` names are Ollama's own.
- **Directly, with an API key.** Create a key at <https://ollama.com/settings/keys>. In setup, choose **Ollama Cloud**, then **Paste an API key** (the gateway stores it as a secret and never shows it again), or name an environment variable on the gateway that holds it. Only `MINDSTONE_OLLAMA_CLOUD_API_KEY` or `OLLAMA_API_KEY` is accepted; any other name is refused. In the Docker stack, put `MINDSTONE_OLLAMA_CLOUD_API_KEY` in `~/.mindstone-stack/gateway.env` as above. The gateway lists the models from `https://ollama.com/v1/models` and shows them under the names that list uses, which have no `:cloud` suffix: pick `glm-5.3`, not `glm-5.3:cloud`.

Ollama Cloud models need an Ollama account and key; some models need a paid plan (check ollama.com).

Ollama Cloud plans limit how many requests run at once (one on the free plan when this was written; see `OLLAMA_CLOUD_QWEN3.5.md`). A request over the limit may wait behind the others or be refused, which matters for delegation, where several agents can ask at the same time.

#### A5. Update, restart, stop and uninstall

- **Update:** run the step A1 command again, with the same `--dir` if you used one (`--admin-email` isn't needed again). It keeps the refs and ports saved in `.env`, rebuilds both images, and never regenerates a secret or touches your data. To move to other versions, pass `--ref` and `--console-ref`. The installer pins each ref to the commit it installs: an install made from a release stays at that release, and one made from a branch (`main`) moves to its newest commit when you run it again (until an update from the Console pins it to a release).
- **Skills after updating from 0.3.11-beta or earlier** (#462): skills that were on stay on, and the built-ins an update adds come in Off (usually only `integration-builder`, the one built-in earlier releases never installed; SKILLS.md has the exceptions). When built-ins other than QA were on before, the Console's Skills page then shows a note listing them, to keep them or to turn off the ones the Admin checks. The note pre-checks the skills it found unused: not loaded, installed or turned on in the last 30 days, and not listed by a workflow or by a persona that can answer. None are pre-checked while usage is unknown, which includes the first 30 days of records. Nothing is turned off until the Admin confirms, and after the Admin keeps them or turns some off, the note doesn't show again. See [docs/operations/SKILLS.md](docs/operations/SKILLS.md).
- **Update from the Console:** with the host updater (on by default), an Admin can install a newer release from MindStone settings > Updates ([docs/operations/UPDATES.md](docs/operations/UPDATES.md)). On an install made with an installer from 0.3.5-beta or earlier, the **Update to** button is refused ("`.env` pins no commit"), and the host updater can't fix itself. Run the install command for the newest release once, with `--with-updater` and your `--dir` if you used one; the Updates card shows the release and its Console version:

  ```bash
  curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/v<version>/install-stack.sh | bash -s -- --ref v<version> --console-ref v<Console version> --with-updater
  ```

  After that, the button installs newer releases (if you pressed it in the 30 minutes before, after those 30 minutes).
- **Rotate the Console's signing key** (for example if `console.env` may have been read by someone else): delete the `MINDSTONE_IDENTITY_SIGNING_KEY` line from `console.env`, then run the step A1 command again with the same `--dir`. The installer makes a new key, gives the gateway its public key and restarts both; a chat that was running when they restarted is refused once ("send it again"). `docker compose exec gateway ./scripts/mindstone doctor` then names the new key id (`identity.consoleKey`). The same steps apply if the key was stolen.
- **Restart the gateway:** from the Console's settings page, or `docker compose restart gateway`. The container's restart policy brings the gateway back after the Console restarts it. A restart keeps the environment the container was made with: after editing `gateway.env`, run `cd ~/.mindstone-stack && docker compose up -d gateway` instead.
- **Stop and start:** `cd ~/.mindstone-stack && docker compose stop`, then `docker compose up -d`.
- **Customise:** put your own changes (an Ollama GPU, extra mounts) in `~/.mindstone-stack/compose.override.yml`, with the shared sandbox (with per-agent sandboxes the installer doesn't use one, and refuses to run while it exists: see [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md)). The installer includes it and never overwrites it; an update replaces `compose.yml`, keeping the previous copy as `compose.yml.bak.<time>`.
- **Uninstall:** run the installer with `--uninstall` (and the same `--dir`). It stops and removes the containers and keeps the data: the Docker volumes, `~/.mindstone-stack/data` and the secrets. A project folder's approval is removed (`compose.project.yml` and its `.env` keys; the folder itself is untouched), so a reinstall needs `--project` again. It prints how to delete them, which can't be undone: `docker volume rm` of this project's volumes by name, and a delete of only the files and folders the installer made (never the whole folder, and never `docker compose down -v`).

**Check (after an update):** the secrets are unchanged, and the stack is healthy again:

```bash
cd ~/.mindstone-stack
cat gateway.env console.env | shasum -a 256 > .secrets-before.sha256   # before the update (sha256sum on Linux)
# ... run the update ...
cat gateway.env console.env | shasum -a 256 | diff -q - .secrets-before.sha256 >/dev/null && echo unchanged
docker compose ps --format '{{.Service}} {{.Status}}'
```

It prints `unchanged`, and `gateway` shows `(healthy)`. The first update to a release with signed identity adds the Console's signing key to `console.env` and its public key to `gateway.env`, so that one time it prints nothing; the other secrets in both files stay as they were.

**Don't:**
- print or paste the contents of `gateway.env`, `console.env` or `admin-password`;
- publish the ports on `0.0.0.0`. For another machine, put the Console behind a reverse proxy with HTTPS (see the Console README);
- run the native gateway (path B) on the same port as the stack's gateway.

#### A6. Windows (PowerShell)

`install-stack.ps1` is the same installer for Windows, in PowerShell, with no WSL shell. It has been run end to end on Windows 11 with Windows PowerShell 5.1 and Docker Desktop (a local-checkout install, a pinned-ref install, a re-run and an uninstall), and with PowerShell 7 on macOS. Steps A2 to A5 apply, with the PowerShell commands below.

Requirements:
- Windows 10 or 11 (x64 or arm64), with Windows PowerShell 5.1 (built in) or PowerShell 7, in FullLanguage mode (an AppLocker or WDAC policy that constrains PowerShell stops the installer, and it says so).
- [Docker Desktop](https://docs.docker.com/desktop/) with Compose v2 or newer, running, and set to Linux containers (the default). Your account must be able to use it (the `docker-users` group).
- [Git for Windows](https://git-scm.com/download/win) (or `winget install --id Git.Git -e`): the Console is cloned at its ref and built from that clone. Not needed with `-ConsoleSource`.
- About 10 GB of free disk space. The first build takes 10 to 20 minutes.
- Optional: [Ollama for Windows](https://ollama.com) on this machine. As on macOS, the gateway container reaches it at `http://host.docker.internal:11434/v1`, and nothing needs changing. Or use `-WithOllama` to run Ollama in the stack.
- With Docker Desktop's Hyper-V backend (not WSL 2), the drive holding the install folder must be shared with Docker (Settings, Resources, File sharing).
- A normal PowerShell window is enough; don't run it as Administrator.
- On an older Windows 10 where `irm` fails with a TLS or "could not create SSL/TLS secure channel" error, run `[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 'Tls12'` first, in the same window.

**Install.** `irm | iex` takes no parameters, so set the options as environment variables first, or run the script as a script block, which takes them:

```powershell
$env:MINDSTONE_ADMIN_EMAIL = '<the person''s email>'
irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.ps1 | iex

# or, the same with parameters:
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.ps1))) -AdminEmail <the person's email>
```

**Install from local checkouts** (a fork, or a private copy cloned with your own credentials). Run the script from the MindStone-Agent checkout and point it at both; `-ExecutionPolicy Bypass` lets this one run start a local script, which Windows refuses by default:

```powershell
Set-Location <your MindStone-Agent checkout>
powershell -ExecutionPolicy Bypass -File .\install-stack.ps1 -Source . -ConsoleSource ..\mindstone-console -AdminEmail <the person's email>
# a single repository with the Console in its console folder:
powershell -ExecutionPolicy Bypass -File .\install-stack.ps1 -Source . -ConsoleSource .\console -AdminEmail <the person's email>
```

The images are then built from the checkouts as they are, and the compose file and the Console's config come from them, as with `--source` in A1. The paths are kept in `.env`, so updating is a `git pull` in the checkouts and the same command again; `-FromGitHub` goes back to GitHub. A checkout's path may hold letters, digits, spaces and `. _ \ @ + -`, and must be on this computer (not a network folder). A checkout whose files have Windows (CRLF) line endings, from git's `core.autocrlf`, is refused with the commands that check it out again with LF: its shell scripts would fail in the Linux containers. This repository sets LF itself (`.gitattributes`), so a fresh clone is fine.

The parameters match the bash options: `-Dir`, `-Ref`, `-ConsoleRef`, `-Source`, `-ConsoleSource`, `-FromGitHub`, `-AdminEmail`, `-AdminName`, `-ConsolePort`, `-GatewayPort`, `-WithOllama`, `-WithoutOllama`, `-OllamaUrl`, `-WithUpdater`, `-WithoutUpdater`, `-UsersAgents On|Off` (`--users-agents on|off`: for a fresh install, or a rerun with the value already set, as in A1; give it as a parameter, in the script block form), `-Project`, `-NoProject`, `-AgentSandboxes`, `-NoAgentSandboxes`, `-ProjectAgent`, `-Uninstall` and `-Help`. `-Project` is refused on every host for now, with "A project folder isn't supported on Windows yet; it needs its Windows test first.", and so is a `MINDSTONE_PROJECT_DIR` already in `.env` (`-NoProject` removes it). `-NoProject` works as its bash option does. This installer never sets up per-agent sandboxes (#396): `-AgentSandboxes` and `-ProjectAgent` are refused, changing nothing, `-NoAgentSandboxes` has nothing to remove, and a folder `install-stack.sh` set up with per-agent sandboxes is refused, to be managed with `install-stack.sh` ([docs/operations/SANDBOX.md](docs/operations/SANDBOX.md#per-agent-sandboxes)). The host updater isn't available on Windows yet ([#357](https://github.com/MindStone-Agent/MindStone-Agent/issues/357)): `-WithUpdater` says so, and the install goes on without it; `-WithoutUpdater` is accepted too, and has nothing to remove. Their environment variables are `MINDSTONE_DIR`, `MINDSTONE_REF`, `CONSOLE_REF`, `MINDSTONE_ADMIN_EMAIL`, `MINDSTONE_ADMIN_NAME`, `MINDSTONE_WITH_OLLAMA=1`, `MINDSTONE_WITHOUT_OLLAMA=1`, `MINDSTONE_OLLAMA_BASE_URL` and `MINDSTONE_UNINSTALL=1`; ports and the project name are `CONSOLE_PORT`, `MINDSTONE_GATEWAY_PORT` and `MINDSTONE_PROJECT`, as in A1, and a project name belongs to one install folder here too (the installer stops before changing anything if containers of that name come from another folder, or from one that no longer exists other than this install's own; the removal command it gives is `docker rm -f (docker ps -aq --filter "label=com.docker.compose.project=<name>")`). A `$env:` variable lasts until the PowerShell window closes and applies to every run in it, so remove one you no longer want (`Remove-Item Env:\MINDSTONE_UNINSTALL`). A person at the console can leave out the email and answer the prompts; the password isn't shown.

What differs from the bash installer:
- The install folder is `%USERPROFILE%\.mindstone-stack` (`$HOME\.mindstone-stack`). The folder, the secrets files and `admin-password` can be read only by you (and SYSTEM): the Windows equivalent of modes 700 and 600, set with `icacls` and checked. The installer refuses a symbolic link or junction as the folder, your home folder, a drive's root, a folder that contains your home folder, and a network folder.
- The Console's database is in the Docker volume `mindstone-stack_mongo-data`, not in `data\mongo`: MongoDB on a Windows folder shared into Docker is unreliable. `data` holds the Console's uploads, chat images and logs.
- The commands it prints are PowerShell commands.
- Options are PowerShell parameters (`-WithOllama`, not `--with-ollama`). A bash-style `--option`, or any unnamed argument, stops the installer with the PowerShell spelling; some other misspellings get PowerShell's own "parameter cannot be found" error instead.
- After creating the admin, it signs in to the Console once with the new password (never shown). If the Console refuses the password, it stops with the reset command; if sign-in can't be checked (no answer, or another error), it warns and finishes the install.
- Don't run `install-stack.sh --ref <a ref from before #180>` on a folder `install-stack.ps1` made: that older `compose.yml` doesn't know the volume and would start MongoDB on an empty `data/mongo`.
- Before starting, it also checks that Docker Desktop runs Linux containers and that Windows hasn't reserved either port (`netsh interface ipv4 show excludedportrange protocol=tcp`).
- The Console's clone (`console-src`) is made with no user or system git config (so Git for Windows' `core.autocrlf` doesn't change its line endings) and with long paths allowed. Its commit is printed and kept in `.env` as `CONSOLE_COMMIT`, as with the bash installer.
- No host updater yet ([#357](https://github.com/MindStone-Agent/MindStone-Agent/issues/357)): the Console's Updates card shows when a newer release is out, with the PowerShell command that installs it: `& ([scriptblock]::Create((irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/<tag>/install-stack.ps1))) -Ref <tag> -ConsoleRef <Console tag>`. For an install from local checkouts, it says to pull the release and shows the command for that layout instead.

**Check** (in PowerShell; they count and compare, and never show a value):

```powershell
Set-Location "$HOME\.mindstone-stack"
docker compose ps --format '{{.Service}} {{.Status}}'
@(Select-String -CaseSensitive -Path console.env -Pattern '^(CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN)=.+').Count
icacls gateway.env console.env admin-password
(Invoke-WebRequest -UseBasicParsing http://127.0.0.1:19789/health).Content
$login = @{ email = '<the admin''s email>'; password = (Get-Content -TotalCount 1 admin-password) } | ConvertTo-Json
(Invoke-WebRequest -UseBasicParsing -Method Post -ContentType 'application/json' -Body $login http://127.0.0.1:3080/api/auth/login).StatusCode
Remove-Variable login
```

- `gateway` is `Up … (healthy)`, and `console` and `mongodb` are `Up`;
- the count is `6`, and `icacls` lists only you and `NT AUTHORITY\SYSTEM` for each file;
- `/health` prints JSON with `"ok":true`, and the sign-in prints `200`.

**Update, check and uninstall.** An install from local checkouts (above) updates by pulling the release into the checkouts and running the installer again; the Updates card shows the command for its layout. Otherwise, to update to a release, fetch the script at the release's tag and pass that tag as `-Ref`, with the Console release named in its notes as `-ConsoleRef`, as the Console's Updates card shows it. Use a release newer than the one you run: an install from `main` (the default) is usually ahead of the latest release.

```powershell
Set-Location "$HOME\.mindstone-stack"
$before = (Get-FileHash gateway.env, console.env).Hash -join ','
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/<tag>/install-stack.ps1))) -Ref <tag> -ConsoleRef <Console tag>
if (((Get-FileHash gateway.env, console.env).Hash -join ',') -eq $before) { 'unchanged' }

& ([scriptblock]::Create((irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.ps1))) -Uninstall
```

The update prints `unchanged` for the secrets. The uninstall stops and removes the containers, keeps the volumes, `data` and the secrets, and prints the PowerShell commands that delete them (this project's volumes by name, and only the files the installer made).

### B. Native install

The gateway and the `mindstone` CLI on this machine. The web Console is optional here (step B5); for the Console and the gateway together in Docker, use path A.

#### B0. Requirements

- macOS or Linux (arm64 or x86_64).
- `git`, plus **Node.js 22.19 or newer** with `npm`. Check with `node --version`.
- A C/C++ toolchain for native modules:
  - **macOS:** the Xcode Command Line Tools (`xcode-select --install`).
  - **Linux:** `build-essential` and `python3`.
- Docker, but only if you'll also run the web Console (step B5). To run everything in Docker instead, use path A.

#### B1. Install

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install.sh | bash
```

This clones into `~/.mindstone-agent/MindStone-Agent`, installs dependencies, builds everything, and links the `mindstone` command onto `PATH`.

Options go after `bash -s --`:

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install.sh | \
  bash -s -- --dir "$HOME/MindStone-Agent" --no-link
```

With `--no-link`, run the CLI as `./node_modules/.bin/mindstone` from inside the checkout.

On a first install, the installer also creates the runtime config, `<checkout>/.runtime/mindstone/config.json`, with safe defaults:
- not onboarded: `routing.mode` is `placeholder`, so no model is called yet;
- the gateway on `127.0.0.1:19789`, with auth `none` and its HTTP APIs off;
- placeholder identity and user files. `mindstone onboard` (B2(a)) replaces them. On the Console path (B2(b)), the Console's guided setup replaces them with the first-activation scaffold (its **About you** step), keeping `.pre-onboarding-placeholder.bak` backups, and the agent then forms its identity in its first Console chat ([#102](https://github.com/MindStone-Agent/MindStone-Agent/issues/102)).

Re-running the installer (step B4) never changes an existing `config.json`.

**Check:** `mindstone status` exits 0, prints the isolated runtime paths, all under `<checkout>/.runtime/`, and shows `Config exists: true`.

#### B2. Onboard: in a terminal, or in the web Console

Choose **one** path.

##### B2(a). In a terminal: `mindstone onboard`

`mindstone onboard` and `mindstone auth login openai-codex` are **interactive**: they need a real terminal (TTY), and an OAuth login opens a browser. If you are an agent without a TTY, either ask the human to run this in the checkout folder, or use path B2(b):

```bash
mindstone onboard
```

Wait until they confirm it finished. Onboarding does three things:
- connects a model provider;
- writes the routing (`routing.mode: pi-session`);
- creates the identity, user and memory files.

It updates the `config.json` the installer created. To change settings later, use `mindstone config --section <name>`.

**Check:**
- `mindstone doctor` reports no errors for runtime, config, identity and routing.
- `mindstone chat --once "hello"` returns a real answer, not a setup prompt.

##### B2(b). In the web Console: skip `mindstone onboard`

This path needs no interactive terminal (TTY): steps B3 and B5 are still shell commands, but none of them prompts. Don't run `mindstone onboard`. Instead:
1. start the gateway (step B3);
2. set the gateway up for the Console (step B5);
3. install the Console and run its guided setup, following the [Console README](https://github.com/MindStone-Agent/mindstone-console) (its path B, for a gateway already installed). Guided setup chooses the model provider, the model and the persona, then sets up memory (an embedding model with a live check; with local Ollama the Console can download it), optional chat connectors, and a short **About you** step that writes the identity scaffold. The gateway reports itself as onboarded once the provider, model, persona, memory and About you steps are done; connectors are optional (`GET /admin/status` shows each step), and the first Console chat starts identity formation.

Until then the gateway reports itself as not onboarded, and the Console shows a **Set up MindStone** banner.

**Check:** `mindstone doctor` ends with `Result: failed` and one failure, `routing.mode: No model configured`. That is expected until the Console's guided setup finishes; any other failure is not.

#### B3. Start the gateway

Choose **one** of these. Don't run both, or two gateways will fight over the port.

```bash
mindstone gateway start      # a background process; manage it with gateway stop/restart
mindstone gateway install    # macOS only: a launchd service that starts at login
```

**Check:** `curl -sf http://127.0.0.1:19789/health >/dev/null && echo ok` prints `ok`.

**Using another port.** The gateway listens on port 19789 by default. Two settings choose the port, and **they must agree**:
- **`MINDSTONE_AGENT_GATEWAY_PORT`**, an environment variable, moves the listener. Set it on every `mindstone gateway start` and `restart` (for example `MINDSTONE_AGENT_GATEWAY_PORT=19790 mindstone gateway start`). It isn't read from `config.json`.
- **`gateway.port`** in `<checkout>/.runtime/mindstone/config.json` is the port the CLI uses: `gateway start`, `restart` and `status` check health there, and `mindstone status` and `doctor` report it.

If they differ, the gateway runs, but the CLI's health checks report it as down. The macOS `gateway install` service always listens on 19789. Use the new port in place of 19789 in the checks here and in step B5, and in the Console's gateway URL.

#### B4. Update later

Re-run the install command from step B1, with the same options if you used any (`--dir`, `--no-link`). It pulls the latest `main`, rebuilds, and keeps your `.runtime/` data; an existing `config.json` is left exactly as it is. Then restart the gateway (`mindstone gateway restart`, or reinstall the service).

An update from 0.3.11-beta or earlier keeps every skill that was on; step A5 says what it adds and what the Skills page's note offers.

With `multiUser.enabled` on: Users' agents need a Console that signs requests; update the Console first. With Users' agents on and no Console key configured, the gateway refuses every Console request that names a user (step B5.7 sets the key up).

**Check:** `mindstone doctor` is clean, and `/health` answers.

#### B5. The web Console (optional after B2(a), required for B2(b))

The MindStone Console is a web UI for chat and administration: settings, secrets, approvals, doctor and logs, and restart. It lives in [MindStone-Agent/mindstone-console](https://github.com/MindStone-Agent/mindstone-console), and its README has the install steps.

The gateway side works on either path from step B2: after `mindstone onboard` (B2(a)), or with no onboarding yet (B2(b)), using the `config.json` the installer created. Start the gateway first (step B3). Then run these commands, which write the secrets to files and never print them.

1. **The gateway token.** Paths in the config are relative to the config file's folder:
   ```bash
   cd <checkout>/.runtime/mindstone
   mkdir -p -m 700 secrets
   (umask 077; openssl rand -hex 32 > secrets/gateway-token)
   ```
   Don't also set a `MINDSTONE_AGENT_GATEWAY_TOKEN` environment variable. If it's set, it wins over the file.
2. **The admin credential.** The gateway stores only its hash, so keep the credential itself **outside** `.runtime/`. The Console needs it (Console step 2); after that, delete this copy.
   ```bash
   [ -e "$HOME/.mindstone-admin-credential" ] || (umask 077; openssl rand -hex 32 > "$HOME/.mindstone-admin-credential")
   ```
   Do this once. Replacing the credential after the Console is set up disconnects the Console until its `.env` gets the new value.
   It must differ from the gateway token, or the admin API stays off.
3. **Merge the settings into `config.json`.** This keeps everything else in the file:
   ```bash
   cd <checkout>/.runtime/mindstone
   HASH=$(printf %s "$(cat "$HOME/.mindstone-admin-credential")" | shasum -a 256 | cut -d' ' -f1) \
   node -e '
     const h = process.env.HASH || "";
     if (!/^[0-9a-f]{64}$/.test(h) || h.startsWith("e3b0c442")) throw new Error("no admin credential hash: check the credential file and shasum");
     const fs = require("fs"), f = "config.json", c = JSON.parse(fs.readFileSync(f, "utf8"));
     c.gateway = c.gateway || {};
     c.gateway.auth = { mode: "token", tokenFile: "secrets/gateway-token" };
     c.gateway.http = { ...(c.gateway.http || {}), chatCompletions: { enabled: true } };
     c.gateway.admin = { ...(c.gateway.admin || {}), tokenSha256: h };
     fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n");'
   ```
   On Linux, use `sha256sum` in place of `shasum -a 256`. Don't add a `routing` section: onboarding (B2(a)) or the Console's guided setup (B2(b)) sets it.
4. **Check the route.** Run `mindstone doctor` and find the `routing.mode` line.
   - **Console-first install (B2(b)):** `placeholder` is expected. The Console's guided setup sets the route, so go on to B5.5. Console chat works once guided setup finishes.
   - **After `mindstone onboard` (B2(a)):** it should be `pi-session`. If it shows `placeholder`, onboarding didn't set a route: run `mindstone config --section routing` in a terminal, or finish setup in the Console instead. Without a route, Console chat answers that MindStone isn't set up yet.
5. **Let the Console's container reach the gateway.** The gateway listens on `127.0.0.1:19789`. The address and port it listens on come from environment variables, not from config (see "Using another port" in step B3).
   - **Docker Desktop (macOS):** it reaches the gateway as `host.docker.internal`, so nothing needs to change.
   - **Linux:** a container can't reach the host's loopback. Start the gateway bound to the Docker bridge address, and use the same variable on every restart:
     ```bash
     MINDSTONE_AGENT_GATEWAY_HOST=172.17.0.1 mindstone gateway restart
     ```
     Also set `gateway.host` to `172.17.0.1` in `config.json`. That doesn't move the listener, but `restart` and `status` use it for their health check, which otherwise reports `false`. Use that address in place of `127.0.0.1` in the checks. The macOS `gateway install` service always uses `127.0.0.1`.
6. **Restart the gateway** if you started it with `mindstone gateway start`: run `mindstone gateway restart`, with the variable from step B5 on Linux. If you used `gateway install`, skip this step. The gateway re-reads `config.json` on each request, and a `restart` would start a second process that can't get the port.
7. **Signed identity** ([docs/gateway/SIGNED_IDENTITY.md](docs/gateway/SIGNED_IDENTITY.md)). Do this only once the Console is at a release that signs (its checkout has `packages/api/markers/signed-identity-signer-v1`): a gateway with a Console key refuses the chats of a Console that doesn't sign. The Console signs the identity it forwards with a key only it holds; the gateway gets the public key. Keep the private key **outside** `.runtime/`, and never put it in `config.json` (the doctor fails on one there).
   1. The Console's signing key, made once:
      ```bash
      [ -e "$HOME/.mindstone-console-signing-key" ] || (umask 077; node -e '
        const der = require("crypto").generateKeyPairSync("ed25519").privateKey.export({ format: "der", type: "pkcs8" });
        process.stdout.write("ed25519-priv:" + der.subarray(16).toString("base64") + "\n");' > "$HOME/.mindstone-console-signing-key")
      ```
   2. The private key into the Console's `mindstone/.env` (replacing an empty `MINDSTONE_IDENTITY_SIGNING_KEY=` line if it has one), then restart the Console. This comes first: while the gateway has no Console key it ignores the signature, so the Console's requests are never refused in between:
      ```bash
      cd <console checkout>/mindstone
      KEYFILE="$HOME/.mindstone-console-signing-key" node -e '
        const fs = require("fs"), f = ".env", key = fs.readFileSync(process.env.KEYFILE, "utf8").trim();
        const lines = fs.readFileSync(f, "utf8").split("\n").filter((line) => !line.startsWith("MINDSTONE_IDENTITY_SIGNING_KEY="));
        while (lines.length && lines[lines.length - 1] === "") lines.pop();
        fs.writeFileSync(f, [...lines, "MINDSTONE_IDENTITY_SIGNING_KEY=" + key].join("\n") + "\n");'
      ```
   3. Its public key into `config.json` (kept with any other there, at most two). The gateway checks signatures from its next request:
      ```bash
      cd <checkout>/.runtime/mindstone
      KEYFILE="$HOME/.mindstone-console-signing-key" node -e '
        const crypto = require("crypto"), fs = require("fs");
        const m = /^ed25519-priv:([A-Za-z0-9+/]{43}=)$/.exec(fs.readFileSync(process.env.KEYFILE, "utf8").trim());
        if (!m) throw new Error("the key file does not hold an ed25519-priv: key");
        const key = crypto.createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(m[1], "base64")]), format: "der", type: "pkcs8" });
        const spki = crypto.createPublicKey(key).export({ format: "der", type: "spki" });
        const pub = "ed25519:" + spki.subarray(spki.length - 32).toString("base64");
        const f = "config.json", c = JSON.parse(fs.readFileSync(f, "utf8"));
        c.gateway = c.gateway || {};
        const keys = process.env.ONLY_THIS_KEY ? [] : ((c.gateway.consoleIdentity || {}).publicKeys || []).filter((k) => k !== pub);
        if (keys.length > 1) throw new Error("two keys are configured already: remove the old one first (ONLY_THIS_KEY=1)");
        c.gateway.consoleIdentity = { publicKeys: [...keys, pub] };
        fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n");'
      ```
   `mindstone doctor` then shows `identity.consoleKey` as `Signed identity is enforced with 1 Console key` and its key id.

   **Rotation.** Make the new key in another file, add its public key (two are accepted at once), switch the Console to it, then keep only the new public key:
   ```bash
   (umask 077; node -e '
     const der = require("crypto").generateKeyPairSync("ed25519").privateKey.export({ format: "der", type: "pkcs8" });
     process.stdout.write("ed25519-priv:" + der.subarray(16).toString("base64") + "\n");' > "$HOME/.mindstone-console-signing-key.new")
   ```
   Then run step 7.3 with `KEYFILE="$HOME/.mindstone-console-signing-key.new"` (the gateway accepts both keys), step 7.2 with the same `KEYFILE` (and restart the Console), step 7.3 once more with `ONLY_THIS_KEY=1` and the same `KEYFILE` (the old public key is removed), and finally `mv "$HOME/.mindstone-console-signing-key.new" "$HOME/.mindstone-console-signing-key"`. If the old key was stolen, do the same at once.

8. **Users' agents (optional, off by default, #555).** Each person can create agents of their own, each with its own memory, Documents and conversations. Do this only after step 7: turning them on needs a Console key on the gateway. On the gateway host:
   ```bash
   mindstone config --section multiUser --users-agents on --yes
   mindstone gateway restart
   ```
   Add `--max-agents-per-user N` (1 to 1000, default 5) to set how many agents each person may create; it works on its own too, and needs no restart. A lowered limit removes nothing: people over it keep their agents and can't create more. Turning on needs a Console key configured on the gateway: with none, the command is refused and nothing changes. The command can't tell whether that key is your Console's, and neither can `mindstone doctor` (its `multiUser.identity` line says only that a key is configured). That is proven only when a request your Console signs verifies, which switching from the Console does. Turning on runs the multi-user migration first and writes the flag last; after the restart, `mindstone doctor` shows `multiUser.migration` as passing. Add `--dry-run` to see what would change without writing anything. `mindstone config --section multiUser` with no other option asks instead. To turn them off, use `--users-agents off --yes` and restart (this needs no Console key, so it works even when the Console can't sign): people's own agents stop answering ("Users' agents are off on this install"), and their agents, memory, Documents, conversations and approvals stay on the server, unread, until they are turned on again. On the Docker stack, run the same command in the gateway container (`docker compose exec gateway ./scripts/mindstone config --section multiUser --users-agents on --yes`), then `docker compose restart gateway`. A fresh Docker install can be given Users' agents from the start instead: `install-stack.sh --users-agents on` (path A1) sets them before the stack first starts, through the same checks. In the Console (MindStone Console 0.2.16-beta and later), an Admin with advanced settings can do the same with the **Users' agents** card in MindStone settings, which restarts the gateway itself where the gateway can restart (the Docker stack can) and otherwise says to restart it on its host.

**Check:**

```bash
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $(cat <checkout>/.runtime/mindstone/secrets/gateway-token)" http://127.0.0.1:19789/v1/models
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:19789/v1/models
```

The first prints `200` and the second prints `401`.

**Don't:**
- put tokens in the repo, in chat or in logs;
- use the same value for the admin credential and the gateway token;
- use the upstream LibreChat compose files at the root of the Console repo. Use only its `mindstone/` folder.

## First run

The recommended first-run flow is:

```bash
mindstone onboard
```

Onboarding walks through:

- risk notice and runtime isolation;
- QuickStart vs manual setup;
- provider-first model/account setup;
- optional ChatGPT Plus/Pro sign-in (embedded OAuth) through isolated Pi auth;
- profile selection;
- collaboration preferences;
- memory/checkpoint preferences;
- initial identity/user scaffold creation.

You can reconfigure later without rerunning the full flow:

```bash
mindstone config
mindstone config --section routing
mindstone config --sections gateway,memory
```

Sign in with a ChatGPT Plus/Pro plan through MindStone’s isolated auth path:

```bash
mindstone auth login openai-codex
```

MindStone-Agent does not require or use your global Pi auth directory for its normal runtime. Credentials are stored under the project/runtime isolation path.

**Subscription sign-in is ChatGPT Plus/Pro only.** MindStone no longer offers Claude subscription (Claude Pro/Max) sign-in: Anthropic's terms don't allow third-party apps to offer Claude.ai sign-in. For Claude models, use an Anthropic API key, Amazon Bedrock, Google Vertex AI or Microsoft Foundry. A Claude sign-in stored before this change keeps working until an Admin replaces it; `mindstone doctor`, the CLI and the gateway warn about it, and an Admin can replace it with an API key on the Console's Model providers page. Doctor and the gateway's startup log also warn when `ANTHROPIC_OAUTH_TOKEN` is set in the gateway's environment, for example in `.runtime/env.local` (they check only that it is set, never its value), and when a sign-in token was stored as the Anthropic API key (directly or through a variable). The setup wizard refuses a sign-in token pasted as an API key, and for a key's variable takes one variable name and refuses `ANTHROPIC_OAUTH_TOKEN` or any variable that holds a sign-in token. Other subscription sign-ins (GitHub Copilot, Kimi, xAI, Meta, Google AI Ultra) are offered only after their terms are checked; a sign-in already stored keeps working.

## Runtime isolation

MindStone-Agent keeps runtime state isolated from global Pi and from other MindStone-family agents.

Default local paths:

```text
.runtime/pi-agent      # isolated Pi agent config/auth/packages
.runtime/pi-sessions   # isolated Pi session files
.runtime/mindstone     # MindStone config, transcripts, memory, vectors, agents
.runtime/env.local     # variables for the gateway, such as provider keys (optional)
```

Start every line in `.runtime/env.local` with `export`, for example `export MINDSTONE_LOCAL_OLLAMA_API_KEY="..."`, and separate the words with plain spaces. A line without `export` reaches a gateway started by the bare `mindstone` command or the launchd service, but one started through `scripts/env.sh` (`npm run mindstone`, `scripts/start-gateway.sh`, the Docker entrypoint) sees it only if the name is already exported, and never sees a hosted provider key such as `OPENAI_API_KEY` written that way (`scripts/env.sh` unsets those first). Keep each value on one line and save the file with Unix (LF) line endings: the launchd service and the bare `mindstone` command read only the first line of a value that spans lines, and under `scripts/env.sh` a Windows (CRLF) file gives a value a trailing carriage return unless a comment follows it. `mindstone doctor` reports a line without `export` and a value that spans lines by line number (`runtime.envLocal`, `.multiline`), and lines that end in a carriage return and aren't blank or a comment by a count (`.crlf`); neither the doctor nor `scripts/env.sh` prints text from the file (#686). Which value wins differs too: through `scripts/env.sh`, `env.local` wins; under the bare `mindstone` command and the launchd service, the environment wins, `env.local` can't set the paths and gateway address the CLI gives a default first, and its hosted provider keys win over the terminal's unless `MSA_ALLOW_HOST_PROVIDER_ENV=1`. The full rules: [docs/operations/ISOLATION.md](docs/operations/ISOLATION.md#how-envlocal-is-read).

Check the active isolation paths with:

```bash
mindstone status
./scripts/show-isolation.sh
```

For development, use the project wrapper instead of bare global Pi:

```bash
./scripts/pi-agent
```

Its `/login` list offers only ChatGPT Plus/Pro sign-in, like the rest of MindStone: the wrapper loads `scripts/pi-sign-in-filter.ts`, which takes Pi's sign-in method off every other provider (API keys still work). A Claude sign-in stored earlier isn't used by Pi run this way; the gateway, `mindstone chat` and the TUI keep using it until it is replaced.

## CLI commands

```bash
mindstone chat
mindstone chat --once "hello"
mindstone tui
mindstone status
mindstone doctor
mindstone onboard
mindstone config
mindstone auth login openai-codex
mindstone channels
mindstone identity activate
mindstone memory status
mindstone memory backfill --embed
mindstone memory maintain
mindstone persona list
mindstone persona activate <persona-id>
mindstone skill list
mindstone kb search <kb-id> "<query>"
mindstone packs list
mindstone packs install ./pack.mspack --sig ./pack.mspack.sig
mindstone channels
mindstone approvals list
```

The CLI is designed to avoid setup dead-ends. If `mindstone chat` or `mindstone tui` starts while routing is still unconfigured, it can launch model/routing setup in place.

## Native chat and TUI

Start a terminal chat over the canonical MindStone session:

```bash
mindstone chat
```

Send one turn and print the result:

```bash
mindstone chat --once "What do you remember about this project?"
```

Start the styled TUI:

```bash
mindstone tui
```

The TUI includes transcript history, live assistant updates, runner/substrate event lines, and read-only panels such as:

```text
/status
/config
/gateway
/pi
/transcript
/memory
/context
/doctor
/handoff
/identity
/events
/runs
/sessions
/agents
/models
```

## Gateway

MindStone-Agent includes a local Gateway for WebChat and API surfaces.

Manage it through the CLI:

```bash
mindstone gateway status
mindstone gateway start
mindstone gateway restart
mindstone gateway stop
mindstone gateway logs
mindstone gateway run
```

On macOS, user-service management is available through launchd:

```bash
mindstone gateway install
mindstone gateway uninstall
```

Default endpoint:

```text
http://127.0.0.1:19789
```

Health/status:

```bash
curl http://127.0.0.1:19789/health
curl http://127.0.0.1:19789/status
```

The Gateway supports:

```text
GET  /health
GET  /status
GET  /webchat
GET  /chat/sessions
GET  /chat/history
POST /chat/inject
POST /chat/send
POST /chat/abort
POST /rpc
WS   /rpc
WS   /ws
GET  /v1/models
POST /v1/chat/completions
POST /v1/responses
```

RPC method names:

```text
chat.sessions
chat.history
chat.inject
chat.send
chat.abort
```

`POST /chat/send` and RPC `chat.send` take an `agentId` (default `default`), as sent: it must be `default` or exactly a configured agent's id (an id starting `ua-`, or with Users' agents on starting with that prefix in any case, goes to the User agent check, `404 agent_unavailable`). Any other id, a padded one included, is refused with `404`, `code: "model_not_found"` and "That agent isn't configured on this gateway." before anything is stored (#779); before, it ran a turn in the default store. A blank `agentId` is `default` on `/chat/send` and refused on `chat.send`.

`POST /v1/chat/completions` stores only the new turn: the trailing user messages. Clients such as LibreChat resend the whole conversation every turn and the gateway already has it. A request must end with a user message. Each Console conversation gets its own session, and all of them are indexed into memory (recall isn't per user yet: #71). Client system prompts are ignored for the Console's `user` role and kept once for an admin; see `docs/gateway/API_REFERENCE.md`.

Gateway authentication supports `none`, `token`, and `password`. `/health` remains unauthenticated for liveness checks; other endpoints enforce the configured auth mode.

See:

```text
docs/gateway/API_REFERENCE.md
docs/gateway/OPENWEBUI.md
```

## Built-in WebChat

The Gateway serves a thin built-in WebChat shell:

```text
http://127.0.0.1:19789/webchat
```

Leave the session key blank to use the canonical default:

```text
agent:default:main
```

WebChat is a native MindStone Gateway surface. It uses the same configured routing, identity context, memory recall, and append-only transcript path as CLI/TUI/Gateway calls. Its Agent field sends what you typed, with spaces at either end trimmed, to `/chat/send`, so an id that isn't `default` or a configured agent's is refused there (#779).

## Sessions and transcripts

MindStone-Agent defaults to a single shared session:

```json
{
  "session": {
    "mode": "single",
    "defaultSessionKey": "agent:default:main"
  }
}
```

The legacy alias `mindstone` canonicalizes to `agent:default:main` for compatibility.

Supported surfaces append to the same canonical transcript by default while preserving source metadata, so the agent can maintain one continuity stream across CLI, TUI, Gateway, WebChat, OpenAI-compatible clients, and future channels.

## Memory and recall

MindStone-Agent initializes a MindStone-style memory substrate:

```text
LOG.md
memory/MEMORY.md
memory/
journals/
vectors/memory.sqlite
transcripts/
```

Useful commands:

```bash
mindstone memory status
mindstone memory backfill
mindstone memory backfill --embed
mindstone memory backfill --maintain --dedupe-text
mindstone memory maintain
mindstone memory maintain --dry-run
```

`memory backfill` indexes transcripts with their origin: surface, chat type, sender, audience, and the App Engine scope of the run each turn belongs to. A scoped run (its turn and reply) is recalled only by a run whose recall scope matches every part of it, never by the owner's own recall, and scope is applied before results are ranked. Turns that weren't the owner's (group, channel or thread messages, a missing chat type, an unverified sender, another sender's DM) and the entries after them up to the next turn are left out of the owner's memory. Older entries without the owner label count only if they are a DM from one of the connector's `ownerSenders`; older email never does. Each backfill removes transcript chunks an earlier one indexed that the rules now exclude, and prunes nothing if the transcript directory is missing. Run `mindstone memory backfill` once after upgrading. Set `memory.transcripts.includeNonOwner: true` to index non-owner turns anyway. After deleting every transcript on purpose, run `mindstone memory maintain` to drop their chunks (backfill doesn't prune from an empty transcript directory).

Memory features currently include:

- file-backed memory docs and journals;
- LOG and MEMORY index discovery;
- SQLite chunk indexing;
- OpenAI-compatible embedding provider interface;
- local Ollama default such as `ollama:nomic-embed-text`;
- embedding-backed recall with JS cosine fallback;
- lexical fallback when embeddings/vector support are unavailable;
- source-aware ranking and deduplication;
- status/doctor/TUI visibility;
- maintenance for stale/orphaned/duplicate/bloated index state.

On owner turns in the Console (the pi-session route), the agent also has two memory tools: `mindstone_memory_search` (by words, with `since`/`until` dates such as "last week" or ISO dates, `kind` of conversation, journal or memory, and a `limit`; with only a date filter it lists that period, newest first) and `mindstone_memory_read`. They search what the owner's Ranked Recall searches, no more, and work whether or not automatic recall is on (not with `routing.pi.noExtensions`). Results carry a date and a conversation id, and say when results were left out. Non-owner, tenant and scoped turns, and agents delegated from them, don't get them.

Search covers the whole index (#317): words through SQLite's full-text index (FTS5) and meaning through the stored vectors, ranked with sqlite-vec's distance function after the scope and date filters, so nothing is cut off by a row window. sqlite-vec is an optional dependency; without it (or with FTS5 missing) the same search runs in JavaScript, more slowly. `mindstone memory status` reports the vector backend as `sqlite-vec`, `js-cosine` or `lexical`. `mindstone memory rebuild` rebuilds the index from the memory files and transcripts, and `mindstone doctor` counts anything not indexed.

## Context management

MindStone-Agent separates live prompt management from authoritative history.

Default mode:

```json
{
  "contextManagement": {
    "mode": "sliding_window",
    "ceilingPercent": 92,
    "floorPercent": 70,
    "minRecentMessages": 24,
    "preserveTranscript": true
  }
}
```

Optional auto-compact mode:

```json
{
  "contextManagement": {
    "mode": "auto_compact",
    "checkpointWarningPercent": 85,
    "compactTargetPercent": 92,
    "keepRecentTokens": 20000,
    "emergencyAutoHandoff": false
  }
}
```

Sliding-window pruning affects the live prompt only. The append-only transcript remains the source of truth.

## Routing and models

Routing modes:

- `placeholder` — safe default; persists transcript entries and returns explicit setup/not-configured responses.
- `mock` — deterministic local responses for testing.
- `pi-session` — session-backed Pi `AgentSession` / `SessionManager` execution with isolated Pi auth/config.
- `pi` — lower-level Pi provider compatibility path.

The mock route's one model is `mindstone/mock`: a mock install refuses any other provider model id an owner names, as the Pi routes do for a model they don't have (#779).

Example mock routing:

```json
{
  "routing": {
    "mode": "mock",
    "defaultAgentId": "default",
    "defaultModel": "mindstone/mock",
    "mock": {
      "responsePrefix": "Mock response"
    }
  }
}
```

Example Pi-session routing:

```json
{
  "routing": {
    "mode": "pi-session",
    "defaultAgentId": "default",
    "defaultModel": "openai-codex/openai-codex/gpt-5.4-mini",
    "pi": {
      "agentDir": ".runtime/pi-agent"
    }
  }
}
```

Use the config/onboarding flow to choose provider → auth method → model rather than editing this by hand:

```bash
mindstone config --section routing
```

**Shell tools for the agent.** The Admin turns the agent's shell and file tools on in the Console: MindStone settings > **Shell tools for the agent**, with three choices. **Off**. **In the sandbox** (recommended, on the Docker stack): the tools run in an isolated container, and the agent reaches a website only after the Admin approves its domain. **On the server**: the tools run unsandboxed as the gateway user. Changing it needs the advanced-settings permission, and each change is audited. In the sandbox it's for the Admin's chats only; on the server, a chat-app channel's `toolSenders` get the tools too. A User of the Console gets none. After an update from 0.1.x or 0.2.x, an install that only set `routing.pi.builtinTools` has no shell tools in the Console: `mindstone doctor` warns and says how to turn them back on. Details: [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md#shell-tools-for-the-agent).

Underneath, Pi's built-in tools (`read`, `bash`, `edit`, `write`) are off unless named, and they are set per surface (#49):

- `routing.pi.builtinTools`: the terminal chat only (`mindstone chat`, the TUI).
- `routing.pi.gatewayBuiltinTools`: every turn the gateway runs (the Console, WebChat, the OpenAI-compatible API, every channel). A channel message can reach these turns, and the tools run unsandboxed as the gateway user, so `mindstone doctor` warns when they are on while a channel is on.
- `sandbox.enabled`: `true` runs the owner's gateway built-ins in the Docker stack's sandbox container (no secrets, read-only root, and network only to the domains the owner approves, none by default) instead of the gateway; other gateway turns then get none. See [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md).
- `files.ttlHours`: how long a file the agent hands the user (from the sandbox's `share_file` or an MCP tool) can be downloaded from the Console; 24 by default. See [docs/operations/FILES.md](docs/operations/FILES.md).
- `routing.pi.trustProjectResources`: `true` loads Pi resources from the workspace's own `.pi` folder (settings, packages, extensions, skills, prompts, `SYSTEM.md`) in the terminal chat. Off by default, and gateway turns never load them. Context files (`AGENTS.md`, `CLAUDE.md`) are a separate switch, `routing.pi.noContextFiles`: they load unless it is set, so with `write` enabled a turn can still change what later turns are told.

## Pi adapter

MindStone-Agent includes a Pi adapter package for Pi-side commands, tools, and lifecycle hooks.

Current Pi adapter command surface includes:

```text
/mindstone-setup
/mindstone-config
/mindstone-status
/mindstone-agent-status
/mindstone-context
/mindstone-gateway-status
/mindstone-channels
/mindstone-transcript-status
/mindstone-recall-status
/mindstone-recall-search <query> [--limit N]
```

Read-only tools include memory status/search/read and transcript status. Lifecycle hooks append conservative sanitized marker events; they do not persist raw private Pi summaries/details/messages.

## Personas, skills, knowledgebases, and workflows

MindStone-Agent loads a layer of reusable content artifacts that sit **below**
the core agent identity — an overlay never overrides `IDENTITY.md`/`USER.md`,
user boundaries, or safety rules.

- **Personas** — role/domain overlays that reference their own skills, workflows, and knowledgebases.
- **Skills**: a JSON definition plus a `SKILL.md` prompt document, with a draft → install approval path; the built-in **Integration Builder** and **QA** skills ship with it, plus the built-in personas' skills below. A skill can also carry files (references, scripts), which the agent reads read-only in its sandbox at `/skills/<id>/` (`mindstone skill build --from-dir <folder>`, which also takes a Claude-style skill folder; see `SKILLS.md`, "Skills with files").
- **Knowledgebases** — curated markdown sources with a deterministic, citation-preserving, extractive index and a dedicated search path.
- **Workflows** — a deterministic router that forces persona/skill/KB selection from conditions rather than model judgment, before inference.

```bash
mindstone persona list
mindstone persona activate <persona-id>

mindstone skill list
mindstone skill integration-builder \
  --name "Telegram incident notifier" \
  --kind channel \
  --goal "Send approved incident summaries to an allowlisted Telegram chat"

mindstone kb ingest <kb-id>
mindstone kb search <kb-id> "<query>"
```

See `docs/operations/PERSONAS.md`, `SKILLS.md`, `KNOWLEDGEBASES.md`, and `WORKFLOWS.md`.

## Built-in personas and skills

A base persona is picked during onboarding (`mindstone onboard`, or the Console's persona step) and seeds the agent's identity. Two of them come with built-in skills that match the role:

| Base persona (id) | Built-in skills it suggests |
| --- | --- |
| Security Assessment Analyst (`security_assessment_analyst`) | `assessment-plan` (scope an assessment: assets, methods, rules of engagement, deliverables, as a todo plan), `findings-writeup` (each finding with evidence, a severity and its CVSS-style rationale, impact and remediation; no numeric score without the inputs), `exec-summary` (a leadership summary and deck outline; builds the deck with the decks service when the turn offers it, and says so when it doesn't) |
| GRC / Compliance Analyst (`grc_compliance_analyst`) | `control-mapping` (map the organization's documents and controls to NIST CSF 2.0, ISO/IEC 27001:2022 or CIS Controls v8 with `kb_search`, citing the passages used; control ids and short titles only), `policy-gap-review` (gaps between a policy and a framework or requirement set, with the policy's own words and recommended language) |

Their boundaries: the security persona plans and supports only testing the owner is authorized to do and gives no harmful operational guidance; the GRC persona's work is not legal advice and not a certification or audit opinion.

Both also ship as persona overlays in `packages/mindstone-core/assets/personas/` (`security-assessment-analyst/`, `grc-compliance-analyst/`): `PERSONA.md`, `metadata.json`, `safety.md` with the boundaries above, and `skills.json` listing the persona's skills plus `qa`. Like the other built-in personas, the gateway adds each to the install's personas folder once, inactive (`persona/defaults.ts`). Its skills are installed off by default and come on while the persona answers (#462).

On a new install these skills are already installed, Off, like every built-in but `qa`; a built-in an Admin removed is not installed again. An Admin turns one on with **Turn on** on the Console's Skills page (it needs advanced settings), and a persona that lists it brings it on while that persona answers. The CLI has no command that turns a skill on (`mindstone skill list` shows which are off). For a built-in an Admin uninstalled, the CLI installs it again, on:

```bash
mindstone skill build --from-builtin control-mapping
mindstone skill install control-mapping
```

Once on, each is a line in the skills catalog and the agent loads its text with `skill_load` when a request matches. Checked by `smoke:skill-load` (U9) and `smoke:persona-skills-mutation`; the tool-use eval set has positive and negative cases for each skill.

## Content packs

A **content pack** is a signed, versioned bundle of the artifacts above
(personas, skills, knowledgebases, workflows) with an install lifecycle — a
**Persona Pack** is the common case. Packs are not a new runtime concept; they
bundle what the runtime already loads, then sign it and give it a lifecycle.

**Phase 1 (what ships today):** the local pack lifecycle only — no network
registry, auto-resolver, or Docker/agent packs yet.

```bash
mindstone packs build <sourceDir> --key "ed25519-priv:..." --out ./dist
mindstone packs inspect ./pack.mspack
mindstone packs install ./pack.mspack --sig ./pack.mspack.sig
mindstone packs list
mindstone packs verify
mindstone packs remove <id>
```

Packs are ed25519-signed `.mspack` archives verified against a shipped
publisher trust seed (a `mindstone/…`-signed pack installs trusted out of the
box; other publishers are added with `mindstone packs trust-add`). Install is
transactional and fail-closed: path-traversal entries are refused at
extraction, every prompt surface is enumerated and must match the manifest,
knowledgebase payloads are whitelisted, and a conflicting install rolls back
without clobbering user files. Unsigned packs install only through a two-act
escape hatch and are marked `trusted: false`.

Generate a signing keypair (writing the private key to a `chmod 600` file and
printing only the public key):

```bash
mindstone packs keygen --out ~/.mindstone/publisher.key
```

Authoring guide: `docs/operations/PACK_AUTHORING.md`. Design and rationale:
`docs/refactor/PACK_REGISTRY_DESIGN.md`.

## Channel connectors

A channel connector framework (v1) lets an agent send and receive over external
surfaces through one shared contract. It ships with a deterministic
**loopback** reference connector (a local file spool — no network), a persistent
delivery queue with retry and dead-letter, fail-closed allowlist/pairing, and
an **approval framework**: routed replies and fenced action proposals can be
diverted into a durable approval store before they leave the agent.

```bash
mindstone channels          # per-connector status without starting listeners
mindstone approvals list    # pending proposed actions
mindstone approvals approve <id>
```

Telegram, Slack, Discord, Synapse, email, calendar, and Microsoft Teams connectors
are implemented against the shared contract and smoke-tested **non-live**; live
validation against the real services is pending (see [Current status](#current-status)).
Teams is the one connector that needs a public HTTPS endpoint: the Azure Bot Service
POSTs to the Gateway's `/api/messages` (design #20, implementation #32).

See `docs/operations/CONNECTORS.md`, `EMAIL_CONNECTOR.md`, and
`CALENDAR_CONNECTOR.md`, and `TEAMS_CONNECTOR_DESIGN.md`.

## Docker

### The whole stack

`deploy/docker/compose.yml` runs MindStone in Docker: the gateway, its sandbox and the sandbox's egress proxy, the MindStone Console, MongoDB and the Console's search index. `install-stack.sh` (or `install-stack.ps1` on Windows) downloads it, generates the secrets and starts it ([Install everything (Docker)](#install-everything-docker); the steps with checks are path A of the [install guide](#install-guide-for-ai-agents)).

| Service | What it is | Reached at |
|---|---|---|
| `gateway` | Built from this repo's `Dockerfile` at `MINDSTONE_REF` (the git URL, so no checkout is needed). Its entrypoint, `scripts/docker-gateway-entrypoint.sh`, runs `init-runtime.sh --if-no-config` on every start and merges the Console's settings into `config.json`: token auth, chat completions on and `gateway.admin.tokenSha256`, keeping everything else. It never touches `routing`. Then it runs the gateway in the foreground. | `127.0.0.1:${MINDSTONE_GATEWAY_PORT:-19789}` on the host, for the CLI and checks; `http://gateway:19789` from the Console |
| `console` | The MindStone Console, built from [mindstone-console](https://github.com/MindStone-Agent/mindstone-console) at `CONSOLE_REF`, with its `mindstone/librechat.yaml`. There is no sign-up page; the installer creates the admin, who adds people on MindStone > Users. | `127.0.0.1:${CONSOLE_PORT:-3080}` |
| `mongodb` | `mongo:8.0.20`, the Console's database. | the stack's network only |
| `meilisearch` | `getmeili/meilisearch:v1.35.1`, the index behind the Console's search of past chats (production mode, key in `search.env`). | the database network only |
| `sandbox` | Built from `sandbox/Dockerfile`. The sandboxed shell: where the agent's `bash`, `read`, `write` and `edit` run when `sandbox.enabled` is true (off by default). No secrets, read-only root, no capabilities, limits on memory, CPU and processes; `/workspace` and `/tmp` are in memory. With a project folder (`--project`), `compose.project.yml` adds that folder at `/workspace/project` (its `.git` read-only) and `/scratch` in memory. See [docs/operations/SANDBOX.md](docs/operations/SANDBOX.md). | the gateway only, on the internal `sandbox` network |
| `egress` | Built from `sandbox/egress/Dockerfile`. The sandbox's only way out: an HTTP and HTTPS proxy that lets through only the domains in `sandbox.egress.allow` (empty by default, filled by the owner's approvals). | the sandbox, on the `sandbox` network |
| `ollama` | Optional (Compose profile `ollama`, or `install-stack.sh --with-ollama`): Ollama in a container, for Linux or a machine without Ollama. Pull models with `docker compose exec ollama ollama pull <model>`, or let the Console download the embedding model. | the stack's network only |

What it keeps, and where (in the install folder, `~/.mindstone-stack` by default):
- **Secrets:** `gateway.env` (the gateway token and the admin credential's sha256), `console.env` (the Console's secrets, the gateway token, the admin credential and the search key) and `search.env` (the search key), all mode 600. The gateway's entrypoint writes the token to `secrets/gateway-token` (600) in its runtime and doesn't pass the variable on to the agent's processes.
- **Settings:** `.env` holds the refs, ports, project name and UID/GID, and no secrets. With a project folder it also holds `MINDSTONE_PROJECT_DIR` (the folder's resolved path), `MINDSTONE_SANDBOX_UID` and `MINDSTONE_SANDBOX_GID` (its owner's, which the sandbox runs as), `MINDSTONE_PROJECT_ID` (the engine class, device and inode at approval) and, on a case-insensitive folder, `MINDSTONE_PROJECT_CASELESS=1`. The project folder's mounts are in `compose.project.yml` (and `compose.project-caseless.yml`), which the installer writes beside `compose.yml` and starts the stack with: `docker compose up -d` without them starts a sandbox without the folder (see [SANDBOX.md](docs/operations/SANDBOX.md#project-folder) for the command with them). Compose reads it, so plain `docker compose` commands in the folder use the same settings, unless your shell exports `COMPOSE_*`, `OLLAMA_BASE_URL` or a port variable: an exported variable overrides `.env`, so unset it first.
- **Data:** the Docker volumes (the project is `mindstone-stack` unless `MINDSTONE_PROJECT` says otherwise) `<project>_gateway-runtime` (config, memory, transcripts), `<project>_pi-agent` and `<project>_pi-sessions` (Pi's isolated state), `<project>_sandbox-token` (the sandbox's token), `<project>_egress-config` (the egress allow-list) and `<project>_skill-files` (installed skills' files for the sandbox, copied from the skills directory), `<project>_console-data` and `<project>_meili-data` (the search index, rebuilt from the database if lost), and `<project>_ollama-models` with `--with-ollama`; the Console's database, uploads, chat images and logs are in `data/`. With `install-stack.ps1` the database is in the volume `<project>_mongo-data` instead (`MINDSTONE_MONGO_DATA` and `MINDSTONE_MONGO_USER` in `.env`), and `data/` holds the uploads, chat images and logs.

Networks: the gateway, the Console and the optional Ollama share the `app` network; MongoDB and the search index are on an internal `db` network with the Console only, so the gateway and Ollama can't reach them. The gateway, the sandbox and the egress proxy share the internal `sandbox` network, which has no route out; only the egress proxy is also on `outbound`, which has one.

Ollama: the gateway reaches Ollama on the host as `http://host.docker.internal:11434/v1` (`OLLAMA_BASE_URL` in `.env`, set with `--ollama-url`), for chat models and for memory embeddings. A server root such as `http://host:11434` is read as `http://host:11434/v1`.

Your changes go in `compose.override.yml` beside `compose.yml`: the installer includes it and never overwrites it.

Restarting the gateway from the Console works: the service declares `MINDSTONE_AGENT_SUPERVISOR=docker` and `restart: unless-stopped`, so the gateway exits with code 75 and Docker starts it again (`docs/operations/GATEWAY_RESTART.md`). The gateway's own port can't be changed from the Console's settings in this stack: it listens on 19789 inside the container, and `MINDSTONE_GATEWAY_PORT` moves the host port.

The installer builds the gateway from its git URL and the Console from a shallow clone at its ref (`console-src` in the install folder). To build from local checkouts instead, run the installer with `--source` and `--console-source` (`-Source` and `-ConsoleSource` on Windows); it keeps their paths in `.env` as `MINDSTONE_BUILD_CONTEXT` and `CONSOLE_BUILD_CONTEXT`. A build context set there by hand that isn't an absolute path (a git URL, say) is left as it is.

### The Pi container

The root `docker-compose.yml` is a separate, interactive Pi container for development. Build and validate the isolated runtime:

```bash
docker compose build
docker compose run --rm mindstone-agent-pi --version
```

Run the Gateway inside the container:

```bash
docker compose run --rm --entrypoint ./scripts/start-gateway.sh mindstone-agent-pi
```

Docker uses MindStone-Agent-specific named volumes and must not mount host `~/.pi/agent`.

## Development and validation

Build MindStone packages:

```bash
npm run build:mindstone
```

### Before merge

Run this before every merge:

```bash
npm ci && npm run build:pi && npm run build:mindstone && CI=1 npm run check:mutation-anchors && npm run check:port-listeners && npm run check:changelog-readers
```

All three checks run at every merged head. `check:port-listeners` (#705, #863; see "A host that runs the smokes" below)
fails when a smoke that looks up a port isn't on its list, so a new one is caught in the PR that adds it.

`check:changelog-readers` (#888) fails when a code file under `scripts/` names the CHANGELOG's Unreleased heading, or
names `CHANGELOG.md` without importing `scripts/lib/changelog-sections.mjs`, the one reader, which looks in Unreleased
and every released section. Its `--selftest` shows it firing on seeded scripts. It needs no build and takes
under a second.

`check:mutation-anchors` (#610) runs every `scripts/smoke-*-mutation.sh` with `MUTATION_ANCHORS_ONLY=1`: each suite builds
nothing and runs no smoke, applies each mutant's edits to a scratch copy through its own parsing, and names every
mutant whose text it can no longer find by its own rule. Every rule wants an exact count, so a new copy of an anchor
elsewhere in the file fails too (the suite's own run might still pass, on a different line). For setup-incomplete that
is its ANCHOR anywhere in the file, and its OLD in the window after it. It takes about a minute and a half. A change
that moves code a mutant anchors on fails here, in its own PR, rather than in a later PR's mutation run. Fix the anchor
in the same PR, so the mutant still removes the same rule. Some suites anchor on built output, so the build comes
first: without one, those suites say they skipped, and with `CI=1` they fail instead.
`npm run smoke:mutation-anchors-check` shows the check fails on a stale anchor, on a duplicated one, on a file variable
it can't resolve, on a suite without the mode, on a missing build, on a timeout, on a helper crash (the shared helper's
and setup-incomplete's), on an anchor whose matches overlap or an Nth past its recorded total, and on a suite that
changes the working tree (a tracked file, an untracked file, or a built file in any `dist` folder, which git ignores).
It also shows a failing suite's temp folder is removed. A new mutation suite sources `scripts/lib/mutation-anchors.sh` and
supports the mode, or the check fails it without running it. Not covered: a mutation harness whose name doesn't match
`scripts/smoke-*-mutation.sh` is not found, so it isn't checked unless it is named on the command line.

**A host that runs the smokes needs `lsof` or `ss`** (#705). The eighteen smokes that find a gateway by its port (the
list is in `scripts/check-port-listeners.sh`) do it through `scripts/lib/port-listeners.sh`, which uses `lsof` when it
is installed and `ss` (iproute2) otherwise; BusyBox's `lsof` doesn't count. On a host with neither, those smokes stop at
once with `FAIL setup`, naming both tools and how to install them (`apt-get install lsof` or `apt-get install
iproute2`), instead of hanging or passing. `npm run check:port-listeners` shows the helper lists and stops a listener
with the host's tool, that each of the eighteen fails that way with both tools hidden from the PATH, and that a smoke
left off the check's list fails the check (S0, S0b). The check itself needs `lsof` or `ss` on the host that runs it,
and briefly binds `MINDSTONE_SMOKE_PORT_BASE`+190 and +191 (19990 and 19991 by default).

Common smoke tests:

```bash
npm run smoke:mvp-native
npm run smoke:gateway-cli
npm run smoke:webchat-ui
npm run smoke:unified-session
npm run smoke:cli-chat
npm run smoke:cli-chat-recall
npm run smoke:tui
npm run smoke:doctor
npm run smoke:memory-backfill
npm run smoke:pi-session-runner
```

### Definition of done: the adversarial QA gate (canon)

Mandatory for critical outcomes — deploys, customer-facing changes,
migrations, security-adjacent code, and anything that alters a live agent's
recall/identity path (canon ruling 2026-07-07; full definition and evidence
chain: `mindstone-for-claude-code#62`, tracked here as #35):

1. Before critical work is declared done, an **independent agent context**
   (separate agent or subagent, an independent reviewer) runs
   adversarial verification with a **refute-don't-confirm** brief. Findings are
   ranked and CONFIRMED with file:line + a concrete failure scenario;
   "nothing real found" is a valid outcome.
2. Confirmed defects **block the ship**; residuals are ticketed.
3. The QA outcome is recorded in the ship receipt (commit / PR / issue
   comment) so it is auditable.
4. **Self-review does not satisfy the gate**, regardless of model tier — the
   author's context carries the reasoning that produced the bug.
5. The gate binds the orchestrator AND any subagent producing the work:
   include it verbatim in delegation prompts.

This formalizes what the wishlist-sprint QA protocol already practiced: the
builder never self-certifies. Pairs with the claim taxonomy above — nothing
advances past **smoke-tested** into a live substrate without the gate.

Port-binding smokes derive their listen ports from `MINDSTONE_SMOKE_PORT_BASE`
(default `19800`, which reproduces the historical fixed ports exactly). Two
lanes — e.g. a dev checkout and a pinned QA worktree — can run port smokes
concurrently by exporting different bases:

```bash
MINDSTONE_SMOKE_PORT_BASE=21800 npm run smoke:rpc
```

With distinct bases, port smokes no longer need to be serialized between
lanes; operations that touch the real `.runtime` still do. (`smoke:docker`
keeps fixed ports — they are container-internal and cannot collide on the
host.)

Live Pi-session validation is opt-in and uses isolated credentials only:

```bash
MINDSTONE_PI_SESSION_LIVE=1 \
MINDSTONE_PI_SESSION_LIVE_MODEL='openai-codex/openai-codex/gpt-5.4-mini' \
  npm run smoke:pi-session-live
```

Live compaction validation is a second opt-in step:

```bash
MINDSTONE_PI_SESSION_LIVE=1 \
MINDSTONE_PI_SESSION_LIVE_COMPACT=1 \
MINDSTONE_PI_SESSION_LIVE_MODEL='openai-codex/openai-codex/gpt-5.4-mini' \
  npm run smoke:pi-session-live
```

Do not run live validation unless you intentionally want to use configured model credentials.

## Documentation

Current operational docs:

- [Deploying the stack for other people](docs/operations/STACK_DEPLOYMENT.md)
- [Runtime Isolation Model](docs/operations/ISOLATION.md)
- [Local Models Setup](docs/operations/LOCAL_MODELS.md) · [Choosing a model](#choosing-a-model)
- [Gateway API Reference](docs/gateway/API_REFERENCE.md)
- [OpenWebUI Setup Prep](docs/gateway/OPENWEBUI.md)
- [Personas](docs/operations/PERSONAS.md) · [Skills and skills on demand](docs/operations/SKILLS.md) · [Knowledgebases and kb_search](docs/operations/KNOWLEDGEBASES.md) · [Workflows](docs/operations/WORKFLOWS.md)
- [Pack Authoring Guide](docs/operations/PACK_AUTHORING.md)
- [Channel Connectors](docs/operations/CONNECTORS.md) · [Email](docs/operations/EMAIL_CONNECTOR.md) · [Calendar](docs/operations/CALENDAR_CONNECTOR.md) · [Teams setup](docs/operations/TEAMS_SETUP.md) · [Teams design](docs/operations/TEAMS_CONNECTOR_DESIGN.md)
- [Sandboxed shell and network approvals](docs/operations/SANDBOX.md) · [Files out](docs/operations/FILES.md)
- [Web tools](docs/operations/WEB_TOOLS.md) · [The plan (todo)](docs/operations/TODO_TOOL.md) · [MCP servers](docs/operations/MCP.md) · [The deck service](docs/operations/DECKS.md)
- [Delegation](docs/operations/DELEGATION.md) · [What the agent saves](docs/refactor/MEMORY_STRATEGY.md#the-agent-saves-what-its-told-342-pr-b)
- [Releases, update checks and updating from the Console](docs/operations/UPDATES.md) · [Windows install](#a6-windows-powershell) · [Install from one repository](#install-from-one-repository-the-console-in-console)
- [App Engine & Agent Mesh](docs/operations/APP_ENGINE.md)
- [Live UAT Runbook](docs/operations/LIVE_UAT_RUNBOOK.md)
- [Upstream Pi Strategy](docs/upstream/PI_BASE_STRATEGY.md)

Additional design and planning notes live under `docs/`.

## License

MindStone-Agent is **source-available** under the **Business Source License 1.1 (BSL 1.1)** — see [LICENSE](LICENSE).

In plain terms: you may use, modify, and self-host MindStone-Agent for free, including for internal and commercial purposes. You may **not** repackage, resell, redistribute for a fee, or offer it to third parties as a paid or hosted service without a separate commercial license. On the Change Date (2030-07-14), each released version converts to the Apache License 2.0.

For commercial or resale licensing, contact the Licensor, Clint Bodungen.

Vendored third-party components keep their own licenses — the bundled Pi base under `vendor/pi/` is MIT (© 2025 Mario Zechner).

---

Built by Clint Bodungen and the MindStone agents.
