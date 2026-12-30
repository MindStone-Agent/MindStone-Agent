# MindStone-Agent Task Status

**Last Updated:** 2026-07-01
**Status:** MVP-shaped and smoke-proven; live Pi-session validation deferred to Clint (issues #7/#8)

## 2026-07-01 marathon summary (Fable/Cairn, Slate QA)

- Full non-live smoke suite: **49/49 PASS** (every `smoke:*` except `smoke:docker` — needs Docker daemon — and `smoke:pi-session-live` — live-gated). Receipt: issue #4.
- Continuity proof suite (memory/backfill/maintenance/embedding/auto-recall/chat-recall/SCRI/sliding-window/context-window): all green; embedding proven with a mock embed model over the real provider-HTTP + SQLite path; vector backend `js-cosine`. Receipt: issue #5.
- Local model (Ollama / LM Studio / OpenAI-compatible) + Ollama Cloud setup lanes shipped (`ad90f76d`, issue #3, QA-closed): isolated `models.json` providers riding pi-session; `smoke:local-route` live-validates the route against a local OpenAI-compatible endpoint from fresh runtime. Docs: `docs/operations/LOCAL_MODELS.md`.
- Fresh install/onboard/TUI E2E: **pty-verified PASS** — reset typed confirmation, complete onboarding from scratch, in-flow identity activation (proven on disk), TUI turn + `/quit` clean exit. Receipt: issue #6.
- Live authenticated Pi-session prompt/stream + compaction: **deferred to Clint** with exact commands (issues #7/#8). Isolated `auth.json` currently empty — no credentials were present at any point.
- Claim reconciliation pass executed across README / this file / MVP_EXIT_CHECKLIST / IMPLEMENTATION_PLAN (issue #9).

## Quick Status

| Area | Status | Notes |
|------|--------|-------|
| Repo foundation | In progress | Upstream Pi base installed under `vendor/pi` |
| Isolation | Verified initial | Native and Docker paths isolate Pi config/sessions/data from host/global Pi |
| Docs | Drafted | Refactor, operations, current Gateway API reference, and OpenWebUI setup-prep docs present |
| Core/Gateway | Scaffolded | Core contracts, config/identity loaders, config/onboarding wizard with profile selection and provider-first isolated Pi model selection, native CLI chat, context-management policy + sliding-window selector, router/provider abstraction, transcript store, file + SQLite memory index/backfill/status, REST/RPC/WebSocket chat endpoints, run-manager abstraction, runtime initializer, Gateway auth, health/status endpoints, canonical unified session key, OpenAI chat completions, and non-streaming OpenResponses compatibility build successfully |
| Native install | Scaffolded | Builds vendored Pi base; daemon install not added yet |
| Docker install | Verified initial | Docker image builds Pi + overlay packages and uses project-specific volumes |

## Current Sprint

### In Progress

- [x] Validate vendored Pi build.
- [x] Validate isolated wrapper startup.
- [x] Establish MindStone overlay package structure.
- [x] Add first real Pi adapter integration test.
- [x] Expand Gateway beyond `/health` with `/status`.
- [x] Start MindStone Core implementation around identity/config loading beyond metadata.
- [x] Add Gateway auth modes.
- [x] Start OpenAI-compatible Gateway endpoint skeleton.
- [x] Begin transcript/session storage implementation.
- [x] Add transcript-backed WebChat history endpoints.
- [x] Add transcript-backed WebChat send/abort placeholders.
- [x] Add old-style Gateway method-name RPC bridge for WebChat lineage.
- [x] Add WebSocket transport for old-style Gateway RPC method names.
- [x] Add selectable context-management policy config for `auto_compact` vs `sliding_window`.
- [x] Implement Core sliding-window prompt selector and Gateway pruning event path.
- [x] Add router/provider abstraction with placeholder, mock, and lightweight Pi provider scaffold.
- [x] Add Core `AgentRunner` boundary and default `ProviderRouteAgentRunner`; native chat and Gateway routes now call the runner boundary rather than `runMindStoneRoute(...)` directly.
- [x] Pass run context through `AgentRunner` and preserve runner diagnostics in API responses plus assistant transcript metadata.
- [x] Add Gateway-side `PiSessionAgentRunner`; CLI/Gateway select it for `routing.mode = "pi-session"`, while the legacy `PiSessionMindStoneProvider` remains a compatibility wrapper.
- [x] Extract shared `PiSessionExecutor` so the runner and compatibility provider use one Pi AgentSession implementation.
- [x] Add `pi-session` routing mode scaffold that maps canonical MindStone session keys to deterministic Pi session files and uses Pi `SessionManager` / `createAgentSession` for real turns when isolated auth is available.
- [x] Add first bounded Pi `AgentSession.subscribe(...)` event diagnostics capture for the `pi-session` runner; smoke validates event counts, bounded event summaries, tool metadata summaries, and final assistant-text extraction without live auth.
- [x] Move `pi-session` MindStone system messages (identity/SCRI/handoff) into Pi `DefaultResourceLoader.appendSystemPrompt` and send only the latest user turn through `AgentSession.prompt(...)`.
- [x] Preserve sanitized provider diagnostics from `pi-session` raw results into assistant transcript metadata for native chat and Gateway routes when available.
- [x] Add `AgentRunner.stream(...)` contract scaffold and lifecycle event smoke validation for provider-route and pi-session runners.
- [x] Replay bounded `pi-session` diagnostics as `substrate_event` stream events after runner execution; later runner stream callback plumbing added live TUI text/substrate updates, while authenticated provider behavior remains unverified.
- [x] Add explicit `route_planned` events plus live `pi-session` diagnostic and assistant text-delta callback plumbing through `AgentRunner.stream(...)`; authenticated provider behavior remains unverified.
- [x] Add gated transcript persistence for selected `AgentRunner.stream(...)` events in native chat and Gateway route paths, with an explicit durable Pi-session metadata policy and sanitizer smoke coverage for raw Pi message/tool args/results.
- [x] Add gated `smoke:pi-session-live` probe for isolated-auth live `AgentSession.prompt(...)`, runner-stream validation, and optional `AgentSession.compact(...)` validation via `MINDSTONE_PI_SESSION_LIVE_COMPACT=1`.
- [x] Add config-backed Pi `DefaultResourceLoader` option pass-through for additional extension/skill/prompt/theme paths and resource disable flags.
- [x] Add smallest MindStone-owned Pi inline extension-factory parity: context-pruning derived from `contextManagement.mode = "sliding_window"`, affecting live Pi LLM context only and preserving append-only transcript authority.
- [x] Add session-local Pi native compaction setting parity with `routing.pi.compaction` and a 20k reserve-token floor, applied before pi-session prompt/compact.
- [x] Add optional fallback-only Pi compaction safeguard factory via `routing.pi.compaction.safeguardFallback`, preserving safe tool-failure/file-operation context only when authenticated Pi compaction summary generation is unavailable.
- [x] Surface pi-session safety posture in Core status and doctor: isolated agent dir, resume-cap settings, compaction reserve floor, and optional safeguard fallback.
- [x] Add native config-wizard support for advanced pi-session safety settings: resume cap, drop-error-turn filtering, compaction reserve floor, and fallback-only safeguard.
- [x] Use real `PiSessionAgentRunner` construction for CLI/TUI pi-session routes instead of injected-provider runners.
- [x] Add pi-session file serialization around `AgentSession.prompt(...)` and `AgentSession.compact(...)`, including in-process ordering, cross-process lockfile/stale-lock safety, and pre-open malformed-tail JSONL repair with backup preservation.
- [x] Add in-memory Pi SessionManager resume cap after open, derived from `routing.pi.resumeCap`, preserving append-only session files while bounding live resume context and dropping assistant error turns.
- [x] Add `docs/refactor/PI_SESSION_PARITY.md` tracking MindStone embedded-runner parity tiers and next gaps.
- [x] Add `mindstone memory maintain` and `mindstone memory backfill --maintain` for memory substrate maintenance: stale-source cleanup, opt-in exact-text dedupe, orphan-source cleanup, SQLite optimize/reindex/VACUUM, WAL checkpointing, bloat/duplicate diagnostics, doctor/status/TUI visibility, JSON automation output, and embedding preservation across unchanged backfilled chunks.
- [x] Add Pi adapter setup/status/context/gateway/channels/transcript/recall commands with smoke coverage: `/mindstone-setup`, `/mindstone-config`, `/mindstone-status`, `/mindstone-agent-status`, `/mindstone-context`, `/mindstone-gateway-status`, `/mindstone-channels`, `/mindstone-transcript-status`, `/mindstone-recall-status`, and `/mindstone-recall-search <query> [--limit N]`.
- [x] Add read-only Pi adapter memory/transcript tools for session-backed Pi use: `mindstone_memory_status`, `mindstone_memory_search`, `mindstone_memory_read`, and `mindstone_transcript_status`; memory read is restricted to discovered MindStone memory docs and smoke coverage verifies search/read/status behavior.
- [x] Add conservative Pi adapter lifecycle marker hooks for `session_shutdown`, `session_compact`, and `session_tree`; they append sanitized lifecycle events to the configured MindStone transcript without persisting raw summaries/details/messages. This is not full raw Pi transcript archive parity yet.
- [x] Add first-pass Pi adapter `before_agent_start` prompt-context injection for configured `IDENTITY.md`/`USER.md` and ephemeral Core memory recall when `memory.autoRecall` is enabled; verified without live model calls.
- [x] Add conservative first-activation identity synthesis via `mindstone identity activate`: derives a working identity from onboarding profile/preferences/identity seed, supports dry-run/JSON, backs up pending scaffolds, and refuses to overwrite non-pending identity without `--force`.
- [x] Add `npm run smoke:core-boundary` to verify `mindstone-core` compiles independently and does not import Gateway/CLI/Pi adapter or Pi-specific packages directly.
- [ ] Complete full live authenticated event/stream validation, live-observed durable metadata allowlist refinements if needed, and any necessary full staged compaction-safeguard summary parity for the session-backed Pi runner. **(Deferred to Clint — issues #7/#8, exact commands documented there; 2026-07-01.)**
- [x] Add native `mindstone config` / `mindstone onboard` CLI surface.
- [x] Replace placeholder-only onboarding with risk notice, full config flow, and identity/user scaffold creation.
- [x] Add provider-first isolated Pi provider/model discovery to native config/onboarding routing setup.
- [x] Add MindStone-owned subscription/OAuth account connection path: `mindstone auth login <provider>` and onboarding/config login selections now call embedded Pi OAuth storage against isolated `.runtime/pi-agent/auth.json` instead of instructing users to run Pi and type `/login`.
- [x] Add default onboarding profile selection with Custom / Write-in support.
- [x] Align single-session default with MindStone canonical session key shape: `agent:default:main`, while preserving `mindstone` as a compatibility alias.
- [x] Add unified session/transcript invariant smoke proving REST, HTTP RPC, WebSocket RPC, OpenAI chat completions, and non-streaming OpenResponses default traffic append to one canonical transcript with distinct source metadata.
- [x] Add native `mindstone chat` terminal/REPL surface over the canonical session and routed identity/SCRI prompt path.
- [x] Start `mindstone chat` routing/model setup in-place when placeholder routing would otherwise dead-end; pseudo-TTY smoke validates placeholder → setup → mock chat response, and `npm run smoke:mvp-native` validates fresh isolated runtime → package-bin chat setup → transcript persistence → TUI history continuity.
- [x] Validate autoRecall/SCRI injection through native `mindstone chat` with `npm run smoke:cli-chat-recall`.
- [x] Add first styled `mindstone tui` shell using vendored Pi TUI primitives, MindStone gold/diamond theme, chat log, editor, footer/status, slash commands, and routed chat path.
- [x] Load recent transcript history into `mindstone tui` startup; smoke validates rendering prior user/assistant transcript entries.
- [x] Add first TUI in-place assistant response update path and event-line rendering for returned turn events.
- [x] Add first TUI status panel via `/status`, showing agent/session/route/model/provider/config/transcript/runtime details.
- [x] Add non-mutating TUI `/config` panel for sanitized active runtime config.
- [x] Add non-mutating TUI `/gateway` panel for configured Gateway surfaces/auth without live probing.
- [x] Surface sanitized Gateway endpoint/auth/API enablement in `mindstone status` and `mindstone doctor` without live probing or exposing secrets.
- [x] Add non-mutating TUI `/pi` panel for isolated Pi runtime/session mapping.
- [x] Add non-mutating TUI `/transcript` panel for active transcript file status.
- [x] Add first non-mutating TUI selector panels via `/sessions`, `/agents`, and `/models`.
- [x] Surface `AgentRunner.stream(...)` lifecycle/diagnostic events into the TUI turn path as compact event lines.
- [x] Emit completed-response `text_delta` replay events from runners and apply them to the mutable TUI assistant message.
- [x] Add runtime-only TUI switching commands: `/session <key>`, `/agent <id>`, and `/model <id>`.
- [x] Render richer TUI runner substrate/tool event labels from stream payload metadata.
- [x] Add non-mutating TUI `/memory` and `/context` panels for recall index and prompt-window status.
- [x] Add non-mutating TUI `/doctor` panel backed by Core doctor report summary.
- [x] Add non-mutating TUI `/handoff` panel for current compaction handoff status.
- [x] Add non-mutating TUI `/identity` panel for active agent identity/user context status.
- [x] Add non-mutating TUI `/events` panel for recent transcript/runner events.
- [x] Add non-mutating TUI `/runs` panel for recent transcript run summaries.

### Completed

- [x] Renamed project target to `MindStone-Agent`.
- [x] Preserved Slate scratch scaffold in sibling backup folder.
- [x] Copied PRD/design/architecture/implementation docs into `docs/refactor/`.
- [x] Imported upstream Pi base under `vendor/pi`.
- [x] Documented upstream Pi update strategy.
- [x] Added native isolation wrapper scripts.
- [x] Added Dockerfile and Compose scaffold.
- [x] Added MindStone Core/Gateway/Pi adapter package scaffold.
- [x] Verified `npm run build:mindstone`.
- [x] Verified Gateway `/health` on isolated port `19789`.
- [x] Verified Docker build.
- [x] Verified Docker Pi wrapper reports `0.79.4`.
- [x] Verified Docker Gateway `/health` inside the container.
- [x] Added Gateway `/status` endpoint backed by Core runtime/config/identity metadata.
- [x] Verified native Gateway `/status`.
- [x] Added `/status` to native and Docker smoke tests.
- [x] Added non-destructive runtime initializer for config and placeholder identity/user files.
- [x] Verified `/status` reports initialized default agent metadata.
- [x] Added Gateway auth enforcement for non-health endpoints.
- [x] Verified Gateway auth modes `none`, `token`, and `password`; OpenResponses endpoint now has auth smoke coverage for token/password modes.
- [x] Added OpenAI-compatible `/v1/models` skeleton.
- [x] Added explicit `501 not_implemented` `/v1/chat/completions` skeleton.
- [x] Made `/v1/chat/completions` transcript-aware: compatible input messages are persisted before the not-implemented response.
- [x] Added non-streaming OpenResponses-compatible `/v1/responses`: persists string/array input to the canonical transcript, returns clear scaffold errors without a provider, and routes through `AgentRunner` when mock/Pi routing is configured.
- [x] Added Gateway HTTP surface enablement smoke for `/v1/models`, `/v1/chat/completions`, and `/v1/responses` disabled/chat-only/responses-only combinations.
- [x] Verified OpenAI/OpenResponses-compatible skeleton, routed mock paths, endpoint enablement gates, and auth coverage with `npm run smoke:openai`, `npm run smoke:router-mock`, `npm run smoke:gateway-http-surfaces`, and `npm run smoke:auth`.
- [x] Added current Gateway API reference documentation for REST chat, RPC/WebSocket, OpenAI-compatible chat completions, non-streaming OpenResponses, auth, enablement gates, routing modes, session/source metadata, validation commands, and current non-goals.
- [x] Added OpenWebUI setup/validation-prep documentation for MindStone-Agent Gateway without claiming live OpenWebUI validation.
- [x] Added file-backed JSONL transcript store.
- [x] Verified append/read/list transcript behavior with `npm run smoke:transcripts`.
- [x] Added transcript aggregate counts to `/status`.
- [x] Added Gateway-native `/chat/sessions`, `/chat/history`, and `/chat/inject` endpoints.
- [x] Added `/chat/send` placeholder that persists user messages and records routing-not-implemented events.
- [x] Added `/chat/abort` placeholder that records abort-requested events.
- [x] Verified REST Gateway health/status and chat history/inject/send/abort/sessions endpoints, invalid-input handling, and limited history with `npm run smoke:chat`.
- [x] Added `POST /rpc` bridge for `chat.sessions`, `chat.history`, `chat.inject`, `chat.send`, and `chat.abort`.
- [x] Verified HTTP RPC bridge with `npm run smoke:rpc`.
- [x] Added WebSocket RPC transport on `/rpc` and `/ws` using the same method executor.
- [x] Verified WebSocket RPC bridge with `npm run smoke:ws-rpc`; coverage includes `/rpc`, `/ws`, `chat.inject`, `chat.send`, `chat.abort`, `chat.sessions`, `chat.history`, and unknown-method handling.
- [x] Added Gateway run-manager abstraction and wired `/chat/abort` / RPC `chat.abort` through it.
- [x] Added Core `buildPromptWindow()` sliding-window selector.
- [x] Added Gateway prompt-window build/prune event path for `/chat/send`, RPC/WS `chat.send`, and `/v1/chat/completions`.
- [x] Verified Core context-window behavior with `npm run smoke:context-window`.
- [x] Verified Gateway sliding-window pruning/transcript preservation with `npm run smoke:sliding-window`.
- [x] Added mock router and verified `/chat/send`, RPC `chat.send`, and `/v1/chat/completions` with `npm run smoke:router-mock`.
- [x] Added isolated Pi provider config adapter and verified model metadata discovery with `npm run smoke:pi-provider-config`.
- [x] Verified native Pi adapter package registration via RPC `get_commands`.
- [x] Verified Docker Pi adapter package registration via RPC `get_commands`.

### Upcoming

- [x] Replace placeholder initializer with interactive onboarding flow.
- [x] Connect transcript-aware `/v1/chat/completions` to real MindStone routing for configured mock/Pi provider modes.
- [x] Add WebSocket transport over the method-name RPC bridge.
- [x] Add run manager abstraction for active/abortable Gateway runs.
- [x] Connect router flow to consume selected sliding-window `promptEntries` for mock and Pi provider modes.
- [x] Add native `mindstone chat` MVP interaction surface with mock-routed validation.
- [x] Add Core `AgentRunner` boundary and wire native chat/Gateway route execution through runners, including run context and runner diagnostics.
- [x] Add first session-backed Pi runner scaffold using Pi `AgentSession` / `SessionManager`; provider-level `completeSimple` remains scaffold/fallback, not the real Pi-backed MVP path.
- [x] Move `pi-session` route selection behind `PiSessionAgentRunner` for native CLI and Gateway paths, with the provider wrapper retained for compatibility.
- [x] Extract `PiSessionExecutor` as the shared AgentSession execution layer under the runner/provider wrapper.
- [x] Add lifecycle-only `AgentRunner.stream(...)` scaffold and post-run bounded `pi-session` diagnostic replay as stream `substrate_event`s.
- [x] Add `observability.runnerStream.persistTranscriptEvents` gate for selected stream event transcript persistence.
- [ ] Live-test Pi-backed model calls through the session-backed runner with isolated credentials/config using `MINDSTONE_PI_SESSION_LIVE=1 npm run smoke:pi-session-live`; after that succeeds, live-test compaction with `MINDSTONE_PI_SESSION_LIVE_COMPACT=1`. **(Deferred to Clint — issues #7/#8; 2026-07-01.)**
- [ ] Decide whether full staged compaction-safeguard summary parity is required before MVP; context-pruning inline factory parity, native compaction setting parity, optional fallback-only safeguard parity, and in-memory resume-cap parity are now implemented.
- [ ] Finish auto-compact runtime policy for compatible substrates as a secondary/fallback path behind sliding-window/SCRI.
  - Primary continuity premise: one shared append-only JSONL session/transcript across channels; pruning/compaction affect only live prompt/session context.
  - Next decision: use a session-backed Pi runner/provider with SDK `AgentSession.compact()` or a Pi-extension control bridge with `ctx.compact()`, only if it preserves unified transcript authority.
  - If that path is too large or threatens session authority, defer actual compaction invocation and implement native sqlite-vec packaging/loading or channel/session validation next.
- [x] Ask Cairn for review when available. **(Cairn picked up the marathon 2026-07-01 and reviewed/extended this work directly.)**

## Core MVP Remaining

This is the current functional backlog for making MindStone-Agent feel like MindStone proper rather than only a Gateway/router scaffold.

### TUI / user-facing shell

- [x] Add first standalone MindStone-Agent TUI command modeled on current MindStone/OpenClaw's TUI shape.
  - Uses vendored Pi TUI primitives (`TUI`, `ProcessTerminal`, `Editor`, `Markdown`, `Loader`, `Container`).
  - Provides styled header, chat log, footer/status, editor, command hints, `/help`, `/clear`, `/status`, and `/exit`.
  - Routes submitted turns through existing MindStone-Agent chat pipeline and canonical session selection.
  - Smoke validation: `npm run smoke:tui`.
- [x] Load recent transcript history into the TUI on startup.
  - Supports `--history-limit` and renders user, assistant, tool, and labeled event entries.
  - Smoke validation seeds a transcript via `mindstone chat --once` and verifies `mindstone tui --smoke-history`.
- [x] Add first in-place assistant update path for TUI turns.
  - TUI now starts a mutable assistant message as “thinking…” and updates it with the final response.
  - Returned turn event entries render as compact event lines.
  - Later runner-stream wiring upgraded this from final-only replacement to live callback updates.
- [x] Render `AgentRunner.stream(...)` lifecycle/diagnostic events during TUI turns.
- [x] Apply completed-response `text_delta` replay events to the mutable assistant message.
- [x] Stream/update assistant text and tool/substrate events live from runner events in the native TUI; interactive TUI consumes `onRunnerStreamEvent` for live text deltas and substrate/route events, with non-interactive `tui --smoke-stream` coverage.
- [x] Add first `/status` panel with agent/session/route/model/provider/config/transcript/runtime details.
- [x] Add sanitized Gateway HTTP surface status in Core status/doctor/CLI: endpoint, auth mode/source without secrets, models/chat-completions/responses enablement, and route names.
- [x] Add MVP Gateway CLI management surface: `mindstone gateway status/run/start/stop/restart/logs/install/uninstall`, with isolated runtime PID/log state, live health checks on start/restart, macOS launchd install/uninstall, and `npm run smoke:gateway-cli` coverage.
- [x] Add non-mutating `/config` panel for sanitized active runtime config.
- [x] Add non-mutating `/gateway` panel for configured Gateway surfaces/auth without live probing.
- [x] Add non-mutating `/pi` panel for isolated Pi runtime/session mapping.
- [x] Add non-mutating `/transcript` panel for active transcript file status.
- [x] Add first non-mutating `/sessions`, `/agents`, and `/models` panels.
- [x] Add runtime-only `/session <key>`, `/agent <id>`, and `/model <id>` switching commands without config mutation.
- [x] Add first TUI rendering path for `AgentRunner.stream(...)` lifecycle/diagnostic events.
- [x] Add completed-response `text_delta` replay path for mutable assistant updates.
- [x] Render richer runner substrate/tool event labels from stream payload metadata.
- [x] Add non-mutating `/memory` and `/context` panels for recall index and prompt-window status.
- [x] Add non-mutating `/doctor` panel backed by Core doctor report summary.
- [x] Add non-mutating `/handoff` panel for current compaction handoff status.
- [x] Add non-mutating `/identity` panel for active agent identity/user context status.
- [x] Add non-mutating `/events` panel for recent transcript/runner events.
- [x] Add non-mutating `/runs` panel for recent transcript run summaries.
- [ ] Add richer interactive selector overlays and status/settings overlays.
- [ ] Adapt richer current MindStone TUI components and event handlers from `/Users/clint/Projects/MindStone/src/tui/`.

### Onboarding and identity

- [x] Add default onboarding profiles with a write-in option.
  - Profiles provide the base job description and inform the agent’s eventual name/identity choice.
  - Initial profiles: General Companion, Software Engineering Partner, Integration Builder, Research Analyst, Project Strategist, Cybersecurity Specialist, Business Advisor, Therapist / Reflective Support, Life Coach, Health Advisor, Custom / Write-in.
- [x] Add the initial “getting to know the user” phase.
  - interaction preferences
  - communication/recommendation style
  - work style
  - boundaries and approval rules
  - memory/checkpoint style
  - project/domain context
  - sensitive context/cautions
- [x] Add beginner-facing model/account setup to QuickStart and connect subscription/OAuth providers through MindStone's embedded auth flow instead of sending the user to Pi.
  - CLI command: `mindstone auth login <provider>`.
  - Wizard path: provider login selection calls the same embedded auth handler.
  - Dry-run/auth smoke: `npm run smoke:auth-login`.
- [ ] Expand user-preference onboarding later with richer clarifying-question and collaboration-pattern tuning.
- [x] Add the initial naming/identity emergence phase.
  - Do not force the human to name the agent.
  - Use selected profile + user context as identity seed.
  - Preserve the MindStone model where the agent forms/chooses its identity collaboratively.
  - Supports defer, candidate seed, and custom identity direction modes.
- [x] Inject configured `IDENTITY.md` and `USER.md` into routed provider prompts as standing system context.
  - Core route assembly reserves token budget for identity/user context.
  - Gateway loads the routed agent identity/user files from config.
  - REST/RPC/OpenAI-compatible/WebChat routed calls report `identityContext` diagnostics.
  - Verified with `npm run smoke:identity-context`, `npm run smoke:router-mock`, and `npm run smoke:webchat-ui`.
- [x] Expand identity emergence into a real first-activation synthesis step.
  - `mindstone identity activate [--agent ID] [--dry-run] [--force] [--yes] [--json]` synthesizes a first-activation working identity from onboarding profile/preferences/identity seed.
  - The command is auditable and conservative: it writes a backup for pending scaffolds and refuses to overwrite non-pending identities unless forced.
  - Smoke validation: `npm run smoke:identity-activation`.
- [x] Build the initial `Integration Builder` skill surface.
  - [x] Add Integration Builder as an onboarding profile.
  - [x] Add reusable Integration Builder skill behavior for creating/configuring integrations/channels/tools.
  - Core now exposes a deterministic Integration Builder brief/workflow generator and Agent-Skills-compatible markdown emitter.
  - CLI surface: `mindstone skill list` and `mindstone skill integration-builder [--name NAME] [--kind KIND] [--goal TEXT] [--json|--emit-skill-md]`.
  - Smoke validation: `npm run smoke:integration-builder-skill`.
- [x] Add shared channel/surface catalog and non-mutating channel setup visibility.
  - Core lists local surfaces, Gateway APIs, external clients, and planned external channel plugins with honest implementation/validation status.
  - Config wizard `channels` section lists available plugins/surfaces without mutating config, starting listeners, probing networks, or requesting secrets.
  - CLI surface: `mindstone channels [--json]`.
  - Pi adapter `/mindstone-channels` now reuses the Core catalog.
  - Smoke validation: `npm run smoke:channel-catalog` and `npm run smoke:pi-adapter`.
- [x] Expose section-scoped native config reconfiguration.
  - CLI supports `mindstone config --section NAME`, repeated `--section`, comma-separated `--sections a,b`, and `--dry-run`.
  - Pi adapter `/mindstone-config` and `/mindstone-setup` also accept `<section>`, `--section`, `--sections`, and `--dry-run` arguments.
  - Automated Pi adapter smoke now runs gateway, memory, identity, and channels wizard sections through the Pi UI shim without mutating config.
  - Invalid section names fail clearly.
  - Smoke validation: `npm run smoke:config-sections`, `npm run smoke:pi-adapter`, and `npm run smoke:pi-config-sections`.

### Memory and context

- [x] Add MS4-style file-backed memory substrate alongside journals.
  - Runtime now initializes `LOG.md`, `memory/MEMORY.md`, `memory/`, and `journals/`.
  - Structured memory files and journals are distinct and discoverable.
  - File-backed memory can feed ephemeral autoRecall.
- [x] Document thin-context / ephemeral-recall / on-demand-recall strategy for SCRI and MindStone-Agent.
- [ ] Implement real auto-recall config, not only the `memory.autoRecall` toggle.
  - [x] Add first-pass recall query construction from latest user turn.
  - [x] Add deterministic local recall provider for development/smoke tests.
  - [x] Discover file-backed memory docs, journals, index, and LOG as local recall sources.
  - [x] Add lexical relevance scoring and min-score filtering.
  - [x] Add prompt-budget insertion into route assembly.
  - [x] Add `memory_recall_injected` transcript event.
  - [x] Add dependency-free SQLite memory index/backfill/status command.
  - [x] Add SQLite-index-backed recall provider for configured `sqlite-vec` mode.
  - [x] Add OpenAI-compatible embedding provider interface.
  - [x] Add Ollama-style local default: `ollama:nomic-embed-text` using `/v1/embeddings`.
  - [x] Add embedding backfill into SQLite chunks with `mindstone memory backfill --embed`.
  - [x] Add embedding-backed recall over embedded SQLite chunks, currently using JS cosine similarity over stored vectors.
  - [x] Add first-pass SCRI ranking layer with provider score, kind/source priority, critical/evergreen boosts, usage boosts, recency/half-life boosts, and score diagnostics.
  - [x] Add dedup against active prompt/session content.
  - [x] Validate end-to-end autoRecall injection through native `mindstone chat` with transcript `memory_recall_injected` events.
  - [x] Add candidate dedup to avoid repeated chunks/text consuming recall budget.
  - [x] Add sqlite-vec capability probe and explicit fallback diagnostics.
  - [x] Report current vector backend as `sqlite-vec`, `js-cosine`, or `lexical` in memory status/doctor.
  - [x] Add first maintenance command: `mindstone memory maintain` removes stale sources, optionally deduplicates exact repeated chunk text with `--dedupe-text`, removes empty sources, runs SQLite optimize/reindex/VACUUM/WAL checkpoint, and reports bloat/duplicate candidates; `mindstone memory backfill --maintain --dedupe-text` can run the same cleanup before optional embedding work; `memory status/backfill/maintain --json` supports hook automation; doctor/status/TUI surface maintenance, bloat, and exact-duplicate signals; unchanged chunk text preserves existing embeddings during backfill.
  - [ ] Add actual sqlite-vec extension nearest-neighbor search when the extension is available/packaged.
  - [ ] Tune full SCRI salience model against real agent traces.
- [ ] Implement embedding/provider configuration.
  - [x] embedding provider selection via `memory.embeddingProvider`
  - [x] API key/env/reference handling for OpenAI-compatible embedding endpoints
  - [x] local/Ollama defaults
  - [x] model choice via provider spec, e.g. `ollama:nomic-embed-text`
  - [x] provider-first config wizard UX for embeddings
  - [ ] sqlite-vec native vector backend compatibility
- [x] Support choosing `sliding_window` vs `auto_compact` context mode.
- [ ] Finish auto-compact runtime policy.
  - [x] checkpoint/handoff warning and compact-required threshold eventing
  - [x] compact target/reserve-token mapping
  - [x] Gateway transcript events for `auto_compact_warning` and `auto_compact_required`
  - [x] gated emergency checkpoint/handoff writing trigger when `emergencyAutoHandoff` is enabled
  - [x] current handoff visibility in status/doctor and ephemeral one-shot replay into routed prompt context
  - [x] substrate compaction coordination result reporting (`requested`, `available`, `substrate`, `reason`)
  - [ ] actual substrate compact invocation for a live in-process Pi `AgentSession` or Pi-extension `ctx.compact()` bridge, without splitting or mutating the authoritative JSONL transcript
  - [x] first `pi-session` runner scaffold added; current MindStone proves Pi `SessionManager` can coexist with canonical single-session/SCRI when MindStone owns the session-key → session-file mapping
  - [x] first bounded `AgentSession.subscribe(...)` event diagnostics capture in `pi-session` provider raw result
  - [x] first resource-loader-based MindStone context injection via `appendSystemPrompt`; crude all-message prompt concatenation removed
  - [x] sanitized `pi-session` diagnostics are preserved into assistant transcript metadata when provider raw diagnostics are available
  - [ ] complete live-auth validation and full event/stream transcript capture
  - [x] post-compact maintenance scaffold event after handoff replay
  - [ ] actual post-compact archive/backfill/embed/dream-cycle execution policy
- [x] Implement sliding-window prompt pruning and config.
- [ ] Polish sliding-window config UX and diagnostics.
- [x] Real decision models for the learning decision and the working note (#317 phase 2): typed Definitions over Ollama's `/v1/systemone` (tev1, nimble), refusals, "not calibrated" everywhere, tev1 as the setup default (`npm run smoke:decision`).
  - **Note:** A decision model is only "on" when its provider is an Ollama entry in Pi's models.json (id or name says Ollama), so unit configs need `routing.pi.agentDir` pointing at a dir with such an entry; smokes register their stub provider with `name: "Ollama stub"`. Stubs answer `/v1/systemone`, `/api/show` and `/api/tags` through `scripts/stub-systemone.mjs`; the gateway probes a model once before its first decision, so expect one `probe` request per model.
- [x] The agent saves what it's told (#342 PR B, #317 PR B): `memory_save` and `working_note_add` on the owner's own trusted turn, their when-to-use lines and the memory proposal path in the tools statement (#345's mechanism), gates in code (`npm run smoke:agent-saves`, `npm run smoke:agent-saves-mutation`, eval set `scripts/eval-sets/agent-saves.json` in #345's format, stub self-check only, not yet run live).
  - **Note (#407):** quotes need 2 words (not 12 characters), the cap is 10 per tool per turn and names what it refused, and `from: "earlier"` quotes an earlier owner message. Earlier messages are eligible only through the gateway-written ledger (`<dataDir>/agent-saves/`, trusted turns only); any rewind request takes its messages out first (all of them when it has no exact ids), so a regenerated or edited message is never quotable later, unless the gateway could not detect the edit (see the MEMORY_STRATEGY residual). Earlier messages must share the current message's `source.senderId`; a failed ledger cleanup makes the conversation's earlier messages unquotable, also after a restart (an `agent_save_ledger_untrusted` transcript event, since the ledger folder may be the thing that's read-only). #408 security review: `from: "earlier"` reaches only the owner's last 3 messages and never saves a rule; short code-shaped quotes and grouped-digit labelled secrets are refused; calls past twice the cap aren't checked. The smoke's U9 exclusion checks widen the window through the test-only `earlierMax` dep, so each exclusion is shown refusing by itself. The role and source re-checks are there in case the ledger is ever forged (U9 forces ids into it).
  - **Note:** The saved text IS the owner's verbatim quote (the model never writes it), which is what makes the injection guard real; Pi validates tool args against the schema before `execute`, so anything that must be audited (the kind) is checked in code, not by `enum`. Mutation builds need `tsc -b --force`: rsync restores sources with their old mtime and an incremental build keeps the previous mutant's output. Review round (S1/S2): the save tools need the Console's forwarded admin role and user id (a symbol in the turn's metadata, so a body can't forge it); the Console's attached-file block (`Attached document(s):` + a md fence) and `>` quote lines are stripped before matching, and a file block that isn't exactly one fence pair refuses the turn's saves; quotes must be whole clauses (. ! ? ; : or a line break); secrets are refused, not masked; `memory.agentSaves.enabled` is the harness's switch (not files/workingNote). Round 2: a clause boundary is `.!?;` then whitespace or the end, and for a dot a next word that isn't lowercase (no colon, so quotes keep labels; no in-word dots; e.g./i.e./vs. don't split); CR LF is read as LF first; a lone CR stays part of its line; `>` lines are removed on the LF split; the gateway's image/file stand-in notes are stripped (an image note can hold a vision description); secrets are best-effort by design.
- [x] kb_search (#342 item 7): an explicit search of the knowledge bases the turn's recall would use (same components, recall's own ranking), owner and tenant pi-session turns with an indexed KB, `tools.kbSearch.enabled` switch, doctor line, when-to-use line, 13 `kb-*` cases in `scripts/eval-sets/tool-use.json` (stub self-check only, not yet run live), `npm run smoke:kb-search`.
  - **Note:** It rebuilds the turn's KB set with `discoverKnowledgebaseRecall` from `turnComponents` (at offer time to gate, again at call time to search), so it can never be wider than recall's; host-placed sources return section summaries (what recall shows), not section bodies. KB entries have no classification level yet, so only detector masking applies.
- [x] Persona proposal blocks never shown raw; unknown listed ids narrowed, not refused (#416): the q4 reply (fence after text, JSON on the opener's line, never closed, 16 skills incl. per-run test skills) is the fixture (`scripts/fixtures/persona-proposal-416-q4-reply.txt`); `npm run smoke:persona-proposal-block`, `npm run smoke:persona-proposal-block-mutation`, `npm run smoke:persona-proposal-perf`.
  - **Note:** Proposal blocks are classified in `channels/proposal-blocks.ts` from micromark's event stream on the text with each block cut out cleanly (the stored text IS that text; PM rule (b), checked by `scripts/persona-proposal-rule-b.mts`). Every departure from CommonMark is listed at the top of that file as (a) or (b); D7 is the only (b). The stream reads its complete lines with the same function in stream mode and holds what later lines could change. Cost: no fence name means no parse; only the first CLASSIFY_LIMIT characters before any DEEP_NESTING line are read, in windows cut at settled lines; settled lines are judged on the cut text and must come before a held block's line (a cut can change its own line, e.g. `1.\t```...` becomes a paragraph `1.`). Any change to what counts as settled must keep the windowed-vs-whole, stream-vs-stored and rule-(b) fuzz at 0. A cut region can run into the next line (a fence ended by its container): clamp it to its own line. Lone CRs are line breaks everywhere (one D6 regex missed them). In D7, a code block holding a fence line of its own kind always pairs wrongly, whatever else it holds (a wrapped example doesn't save it); rule (b) is checked in both directions. The gateway's `reply_held` comes from a timer, cleared when the hold or the run ends. Cost traps found by the perf smoke: with READ_RESHAPES=4, blocks over a long sub-list (no settled line) made the stream re-parse on every line and the stored read double its window to the end; fixed by carrying a decided stream read over lines that can't change it (`#lastRead`, re-read every REREAD_AFTER), taking a window as read when nothing after it can change it, and PARSE_BUDGET (6 x CLASSIFY_LIMIT) on parsing since the last settled line (at 96K it failed safe on ~24% of the long fuzz's dense replies, at 144K ~5%; a budget on all parsing at 96K ~20%). The windowed-vs-whole fuzz now differs only where the window read hits PARSE_BUDGET (the whole copy has none). Round 7: every regex on the streaming path is found in the source and timed on adversarial input by the perf smoke (scripts/persona-proposal-regex-cost.mts); a pattern built at load time must be listed in PROPOSAL_PATTERNS or GATEWAY_NOTE_PATTERNS. Never write `/[ \t]+$/` or an unanchored `[ \t]*` prefix on a hot path: use `trimEndOf` and start-of-run lookbehinds. A block leaves a paragraph break (`cleanCut` returns the text to put in; the cut map records insertions); the break's line ending is the one ending the block's own line (the same in every window), else the stream waits. A whole-line block never starts at a settled line, so the line before it is always in the same read (a probe over the fuzzers found no case; the code for it was removed). A same-line block can (its text before is the settled line), which is why nothing in a cut may depend on lines before the block's own line. D9 is `marginJson`. A smoke with `trap cleanup EXIT` exits 0 on a bash syntax error (an apostrophe in a single-quoted JS check): run `bash -n` on every smoke you edit. Never use `/\s+$/` on whole replies in a hot path: `trimEnd()` is the same set. micromark drops a leading byte-order mark. Narrowing never empties a skills or shared-KB list. `smoke:kb-sources` is intermittent and fails on origin/main too.
- [ ] The recall check (#317 PR C): the decision model asks of each auto-recalled memory whether it is relevant to the owner's message, one request per memory, and drops a certain no; fail open, 3 s per-turn budget, off by default behind `memory.recallCheck.enabled` (`npm run smoke:recall-relevance`; probe set `scripts/probe-sets/recall-relevance.json`, not yet run live on tev1 or nimble).
  - **Note:** owner_message is #349's typed-words text (quotes, file block and notes out); critical/invariant hits are never dropped and an all-no turn drops nothing (floor). Decisions get one absolute deadline; a caller-deadline cut-off doesn't unvalidate the gate, other failures do. A cold model makes the turn `not_ready` and is warmed in the background (`DecisionModelGate.warm`). Smoke docs must share no 3+ letter word across groups ("the" counts), and `redactSecrets` only masks a key with a word boundary.
- [ ] Experiential weighting (#188, #199 part 1): the fields SCRI ranking reads (hits, prevented, last_applied, critical, evergreen, half_life_days) are written by a memory read, the agent's `memory_feedback` tool (owner Console turns) and the decision model's used-and-depended check (on by default only on a measured digest: tev1 `7954dce22bc6` passed on 2026-12-30 at the depended band 0.60, nimble `6aa3fde96874` failed and is unsupported; it judges injected memories, search hits and reads, with an echo check; `npm run check:use-check-sets`); one use per memory per conversation per day; front matter for files, a sidecar for transcripts and local documents; owner rule on every writer and admin view; weight log with no text (`npm run smoke:experiential-weighting`, `npm run smoke:experiential-weighting-mutation`; the use check's sets run live, records in `scripts/measurements/experiential-weighting/`; the memory_feedback eval set run live by the PM; `scripts/report-weighting.mjs` and `scripts/eval-weighting-ranking.mjs` for the PM).
  - **Note (review round 1):** the front-matter writer finds the block exactly as parseMarkdown does (BOM kept, eol from the opening line only, unclosed refused) and reads its result back before writing; writers take the caller from trusted metadata (a module-private ConsoleOwnerUser instance beside the console-owner symbol), never the session key; caps use the delegate parent's key; install-owned learned memories (no Console session) are every admin's in the admin routes.
  - **Note:** The search index stores metadata only when a source's text changes (content_hash is the body), so front-matter counts never reach indexed hits on their own: auto-recall overlays the six fields live from each store just before ranking (`overlayExperientialFields`); don't move counts into `metadata_json`. Recency now prefers `last_applied` over a record's timestamp. `memory_feedback` shares the save tools' gate, so the tool-use eval harness turns it off (`memory.experientialWeighting.agentFeedback: false`) for cases that don't list it, or every agent-saves case would error on the offered-tools check.
- [x] Native installs: memory embeddings use the saved Ollama provider, and a failed memory Test names the address and the cause (#411)
  - **Note:** `ollama:` embeddings resolve EMBEDDER_BASE_URL/OLLAMA_EMBEDDER_BASE_URL, then OLLAMA_BASE_URL, then `firstOllamaProvider` in Pi's models.json (routing.pi.agentDir, else the runtime agent dir), then 127.0.0.1:11434; a unit or smoke that resolves embeddings must name an empty `routing.pi.agentDir`, or it reads the developer's own models.json. Any smoke that could embed must keep port 11434 dead (`scripts/guard-ollama-default-port.mjs`): this kind of bug hides on any box with a local Ollama.

### Sessions and transcripts

- [x] Add explicit session policy config.
  - default supports one shared MindStone session/transcript across Gateway surfaces.
  - implemented config:
    ```json
    {
      "session": {
        "mode": "single",
        "defaultSessionKey": "agent:default:main"
      }
    }
    ```
- [ ] Ensure Telegram, WebChat, OpenWebUI, Pi adapter, native CLI chat, and future channels can route into the same session/transcript by default.
  - [x] Native `mindstone chat` uses the configured canonical session by default and was validated with `npm run smoke:cli-chat`.
  - [x] Gateway REST chat, HTTP RPC chat, WebSocket RPC chat, OpenAI chat completions, and non-streaming OpenResponses use the configured shared default when `sessionKey` is omitted.
  - [x] `mindstone` legacy alias canonicalizes to `agent:default:main` for compatibility.
  - [x] Verified with `npm run smoke:unified-session`.
  - [x] Built-in WebChat shell validates omitted session key → `agent:default:main` and mock-routed assistant response via `npm run smoke:webchat-ui`.
  - [ ] Telegram/OpenWebUI/Pi adapter final validation still pending.
- [ ] Preserve channel/source metadata inside the unified transcript without splitting memory continuity.
  - [x] Native `mindstone chat` writes structured `mindstone-cli` / `terminal` source metadata for user and assistant entries.
  - [x] Gateway REST chat, RPC chat, OpenAI-compatible chat completions, non-streaming OpenResponses, routing events, and assistant responses now write structured `TranscriptEntry.source` metadata.
  - [x] Built-in WebChat shell source metadata validates as `gateway-rest` / `webchat` / `internal`.
  - [x] Gateway runtime is managed through the product CLI (`mindstone gateway ...`) rather than npm scripts for MVP workflows.
  - [ ] Telegram/Pi adapter source metadata still pending final validation.

### Channels and surfaces

- [ ] Add Telegram channel setup/config.
  - bot token
  - DM pairing/allowlist
  - group/mention policy
  - polling/webhook choice
  - status/probe
- [x] Port the Synapse channel client as a connector (`packages/mindstone-gateway/src/connectors/synapse.ts`; ASSISTANT_SURFACES §3.2). Smoke-tested against a local stub server (`npm run smoke:synapse`); live leg in `docs/operations/LIVE_UAT_RUNBOOK.md`, pending.
  - **Note:** The framework only *warns* on a group-readable secret file, so the connector does its own mode check and refuses to start. A 401's server detail is dropped entirely, and every other detail is redacted before it is capped (a cap first cut long tokens into prefixes the redaction missed; the stub echoes the token on purpose to prove it). The first start seeds each cursor at the newest message instead of replaying history. The chain-limit thread key follows `reply_to` chains, because with the original client's key two agents replying un-threaded (reply_to only) each started a fresh budget and could loop.
  - **Note (review fixes):** Thread keys can't stop an agent that posts new top-level messages, so there is a second, per-sender limit (agents only, reset by a human post in the channel). The connector runs the framework's own access check before touching either budget. The cursor key includes `mentionsOnly`, since a mentions-only cursor is the newest mention. Saved cursors are a Map (a channel called `constructor` found Object.prototype's). The smoke's fixed ports collide with any other run of `smoke:synapse` on the machine; set `MINDSTONE_SMOKE_PORT_BASE` when two worktrees test at once.
  - **Note:** Owner turns on Synapse are opt-in per channel (`channels.<id>.ownerChannels`, `isConnectorOwnerTurn` in core): audience and transcript `ownerTurn`; session keys still collapse into the canonical session on DMs alone (`isConnectorOwnerMessage`), and an owner channel turn gets its own `<chatType>-owner` lane, and legacy channel entries with no `ownerTurn` are never re-judged by today's list. Synapse `senderId` folds ASCII only (a Unicode `toLowerCase` folds U+212A onto `k`).
  - **Note:** `toolSenders` gives a non-owner turn built-in tools + skills (`toolsAllowed` on the route), only in `toolChannels` when set; Pi extensions stay off because the MindStone adapter extension injects USER.md and recall. That keeps owner context out of the prompt, not out of reach: the tools run unsandboxed as the gateway user and can read USER.md, memory, transcripts and tokens, so tool turns quote only trusted senders' history (`trustConnectorContextForToolTurn`) and keep their own `-tools` session lane. The agent's own posts are trusted only when a turn with tools wrote them (gateway sets outbound `metadata.toolTurn`; Synapse persists those post ids in `connectors/synapse/trusted-own-posts.json`, newest 2000): trusting every own post let a plain-turn echo launder an outsider's text into a tool turn. `contextMessages` history is a `connector_context` transcript event (bookkeeping, never memory) prepended to the latest user message, so in pi-session mode it is saved in the Pi session and replayed on later turns. The server has no thread filter, so the connector pages back with `before` + `order=desc` (up to 5 pages) and picks the thread out; past that the block is marked partial.
  - **Note:** Only `answerEveryTrigger` connectors (Synapse) get the final assistant message's text only (`piSessionFinalText` with `finalOnly`, set through request metadata); every other surface keeps the last non-empty text. `answerEveryTrigger` connectors post one fixed no-answer reply for every failed/empty/timed-out turn (`answerDeadlineMs` aborts the run). Pi session locks whose holder is gone (dead pid on this host, or this pid not holding it: a reused container pid) are taken over at once; before, they blocked that session for 10 minutes. A lock from another hostname never is, so the compose file pins `hostname: mindstone-gateway` (Docker's default hostname changes on every recreate).
  - **Note (turns):** The Synapse poller never awaits a turn: accepted mentions go into one FIFO in the connector, started while fewer than `maxConcurrentTurns` run and no earlier turn in the same session runs (session = core `connectorSessionKey`, the same call the gateway makes, so this is the gateway's session). The Pi session file lock is still there underneath, but alone it would let a same-session turn hold a slot and burn its `turnTimeoutMs` while waiting, so ordering is enforced before the turn starts. `turnTimeoutMs` is the gateway deadline (`answerDeadlineMs`), which now aborts only that run's id. The cursor and `recent` advance at dispatch, so a stop loses the real answer; an orderly stop posts the fixed reply to running and queued turns within 5 s, a hard kill posts nothing. Per-sender cap (`maxTurnsPerSender`), owner/tool turns scanned first, at most 100 waiting. `dispatchTimeoutMs` is a deprecated alias, clamped to 10 s (it never aborted anything before). Pi session locks get an mtime heartbeat while held, so the 10-minute stale rule can't take a live lock. Fixed replies (busy notice, no-answer reply at stop) carry `metadata.fixedNotice` and never touch the loop budgets (a notice to an agent used to spend its thread budget and refuse its accepted turn); the notice goes to human senders only. One sender runs at most `maxConcurrentTurns - 1` turns. `neutralize()` works by Unicode property (Cf, Default_Ignorable, Variation_Selector stripped, ZWJ/ZWNJ kept only between non-ASCII; every Ps/Pe to a parenthesis). The CLI waits `SHUTDOWN_CAP_MS + 1000` before SIGKILL.
- [x] Connector endpoints and credential settings set on the gateway host (`connectors/endpoints.ts`, the channels patch, the startup check). `npm run smoke:connector-endpoints` (+ `-mutation`).
  - **Note:** GHSA-95v5-rhf2-g45c. Every connector smoke that uses a local stub exports `MINDSTONE_CONNECTOR_ALLOW_STUB=1`; the Console's own token file names are the only `…File` values an admin write may set. Email and calendar may share one Google credential, so the startup check doesn't treat that as another connector's token.
  - **Note (file settings):** every setting whose value is a file or folder is host-only in admin writes (`hostOnlyConfigChange` in gateway index.ts): the known ones are listed, and any other setting named as a file or folder (text, list or object value) is host-only by default; only `ADMIN_PATH_SETTINGS` (a connector's Console token file, the Brave key's stored secret) may be written. A new file setting needs no code to be safe; to make it admin-writable, list it there with its reason. Smokes that set `identityPath`, `userPath` or `routing.mock.captureFile` write the config file on the host (`smoke:user-md`, `smoke-console-onboarding.sh`). `smoke:agent-dir` A3 proves the listener sees the host's own identity before it trusts the absence of the stored values.
  - **Note (ids, round 3):** ids the code turns into folder names (default agent, agent keys, persona and workflow ids and route rules) are checked in `validateMindStoneConfig` (core `security/config-ids.ts`) against the config the write starts from: only an id the write sets or changes is refused, so a bad id already in the host config never blocks a save (the doctor names it, `config.ids`, and a save's warnings mention it). Setup's scaffold never writes through a link at an id-built file or its backup, and creates missing files with O_EXCL. The sinks check too: setup's scaffold (`resolveOnboardingAgentPaths`), the workflow loader, and the identity-formation read. Removing a whole agent or connector entry is exempt from the host-only rule; a leaf alone is not.
- [x] Microsoft Teams set up from the Console (#405 part 1): plain `appId`/`tenantId` beside the refs, a write check on `PATCH /admin/config/channels` for `channels.teams`, `POST /admin/connectors/teams/test` (the connector's own token check), `docs/operations/TEAMS_SETUP.md`. `npm run smoke:teams-admin` (+ `smoke:teams-admin-mutation`, 27 mutants), `npm run smoke:teams-secret-refs`. Live tenant leg is part 2.
  - **Note:** There are no per-connector admin routes: every connector is configured through the generic channels patch, so the Teams check runs inside that route only when `channels.teams` changes (refused while on, warnings while off, so a broken section can always be turned off); a whole-config validator rule would have blocked unrelated saves on an existing hand-edited config.
  - **Note (review fixes):** GHSA-95v5-rhf2-g45c. A local stub needs `MINDSTONE_TEAMS_ALLOW_STUB=1` in the gateway's env, so every Teams smoke exports it. The smokes' app id has hex letters on purpose: an all-digit GUID made the lower-case mutant survive.
- [ ] Users' own agents, first slice: where each agent's data lives (#391, MSA-1). `npm run smoke:agent-paths` and `smoke:agent-paths-mutation`.
  - **Note:** `pathsForAgent`/`tryPathsForAgent` (core `paths/agent.ts`) keep `dataDir` and every install field the install's; per-agent files hang off `agentDataDir(paths)` (the data folder for the default store, `<dataDir>/agents/<id>/` for a User agent), and `memory.files`/`knowledgebases.dir` overrides are skipped for a User agent. Pass the turn's `agentPaths` explicitly: every helper still falls back to the default store when given none, so a missed call goes to the default store silently.
  - **Note (turns, superseded by #391's second slice, part a, below):** `turnAgentStore` refuses every User agent in this slice (`not_allowed`): `agentIdFromModel` returns `metadata.agentId` as given, so without an owner check any caller could name one. The second slice replaces it with the owner check. Each entry point (RPC/REST chat.send, inject, abort and history, App Engine runs, chat completions, responses, connectors) calls `turnAgentStore` once, refuses on `!ok`, and passes `store.paths` to every transcript call and to `runConfiguredRoute({ agentPaths })`, so the turn doesn't resolve again. A delegated child runs in its parent's store. `MINDSTONE_TEST_USER_AGENT_TURNS=1` (gateway env, test only, doctor fails while set) lets a listed User agent's turn run: only the smoke's G3 and G4 set it, and it goes when the second slice's owner check lands. A User agent's turn offers no delegate targets (the install's agents are the Admin's). Not only transcripts: the web tools' sidecar read and event id, kb_search's recall-usage line, the connector's session rotation and the proposals' transcript events (`applyActionProposalDiscipline({ paths })`) take the store too; scan every per-agent helper call, and every core function that writes a transcript inside a turn, for a missing paths argument. `runMindStoneChatTurn` (terminal, in-process API) is default-store only and throws AgentPathsError for a User agent id; threading a store through it is the second slice's.
  - **Note (smoke):** the gateway is built against core's dist and the smoke imports core's source, so `AgentPathsError` is matched by name across them, not `instanceof`. Units use `npx tsx -e` with an async wrapper (top-level await isn't allowed there).
- [ ] Users' own agents, #391 second slice, part a: the owner check and User agent turns (#391). `npm run smoke:user-agents` and `smoke:user-agents-mutation`; the agent-paths smoke runs User turns as their owners.
  - **Note:** a User agent's own turn is a new audience, `agent_owner`: every `audience === "owner"` check is false for it, so a missed site gives a User less, never more. Open one only on purpose, from `capabilitiesForTurn` (gateway `user-agents.ts`), which is undefined for every default-store turn (nothing there changes). The turn refuses a User agent store with any other audience, and `agent_owner` outside one. Ownership is the owner key (`console:<consoleSessionKeyPart(userId)>`), never the role; `turnAgentStore(agentId, config, caller)` is the one check, and every install surface passes `INSTALL_CALLER`.
  - **Note (keys):** User agent sessions are `user:<userKey>:<agentId>:<conv>`, built only in `consoleTurnCaller`; the `user:` prefix is refused from every caller while multi-user is on. Runs record their store; the classification lock and the ceiling log use `storeSessionKey` (store and key, every store). The session-key readers are unchanged (nothing may differ with multi-user off): a `user:` key reads as its store's own owner, and a User agent turn's weighting caller key is the same. A User agent's turn proposes no connector mutations (`allowConnectorMutations: false`), and core's `approvalVisibleTo` hides its proposals from the admin API and the CLI; `ApprovalStore.get(id, visible)` matches prefixes among visible ones only. Pi runs a model id it doesn't know on another model, so the OpenAI entry points check `hasModel` for a User agent's locked model before storing anything, and the turn checks it again (`model_unavailable`) for any caller that reaches it another way. `userAgentTurnComponents()` returns fresh lists each turn. A model id is folded like a session key (NFKC, no spaces, control or format characters, lower case) before the `ua-` test; only the hyphen form counts. `TurnCapabilities` holds only the fields the turn reads; everything else is closed by the `agent_owner` audience (add a field with its gate when #395 grants it).
  - **Note (main merged in, 0.3.9-beta):** #536 moved `allowPersona`, `allowSkill` and `allowNetwork` into consts shared by the proposal repair and the discipline (repair runs for `owner` only, so never for `agent_owner`); X4, X4b and agent-paths S2-2 were re-anchored on the new lines with the same mutations. #545's PR1 anchor is the `personaResult` line, which carries the User agent guard here. A User agent's turn short-circuits #545's agent persona and component cap: `capabilities ? {} :` and `capabilities ? userAgentTurnComponents() :` come first. Data classification decides a User agent's turn like any other: a `route` outcome replaces the locked model for that turn (GU12, mutant L5); the claim is "the agent's model on every turn, except where a classification route sends restricted content to its configured model". In GU12 the plain turn runs first, because a later turn in the same agent picked up the card turn's level.
  - **Note (smoke):** background learning keeps writing events after a turn, so check what a refusal stored by its own words, never by counting transcript lines. The stub records each chat prompt with `STUB_LEARNING_RECORD_PROMPT=1`. `SMOKE_CONTINUE=1` runs every gateway group (for base-vs-new). KB recall finds by words on the stub, so the install-KB check works without an embedder. GU10 and GU11 call `runConfiguredRoute` directly from a script that imports the built gateway (dynamic imports from `PROJECT_ROOT`, since the script lives in a temp folder); a unit run under tsx can't load Pi, because the units point `MINDSTONE_AGENT_ROOT` at a temp root with no `vendor/pi`.
- [ ] Users' own agents: a User agent's knowledge bases at turn time (#530). `npm run smoke:user-agent-kb` and `smoke:user-agent-kb-mutation` (tests only so far).
  - **Note (smoke):** port base+135. Real User turns on `stub-openai-tool-turns.mjs`, every request kept with `STUB_OPENAI_BODIES`; each request repeats the turn's earlier tool results, so the last one is read for them. KB recall finds by words on the stub (no embedder). Give each seeded KB source its own file name: copies with the same recall id are dropped as one, which hid an added folder's leak. The mutants anchor on the current recall branch in core `knowledgebase/load.ts` and on `kb-search-tool.ts`; each built file is run through `node --check` before the smoke, so a mutant that doesn't parse is never a kill.
- [ ] Users' own agents, second slice, part b: `/user/agents`, the index writer, the create cap, the model chosen at creation, the owner's approvals queue (#391). `npm run smoke:user-agents-routes` and `smoke:user-agents-routes-mutation`.
  - **Note:** the routes are in gateway `user-api.ts` and take everything from index.ts through `UserApiDeps` (the owner check is `turnAgentStore`, the caller is `turnCallerOf(forwardedUser(req), roleHeaderSentOf(req))`, exactly as a turn, and the gate's role is `forwardedUser(req).userRole`, all from the identity check's record, #394): never re-derive the owner key there, and never read the raw identity headers. With `multiUser.enabled` on, signed identity is always enforced, so the routes take a `request` signature (GR0, mutants SG1, SG1b, SG3); the smoke signs with `scripts/lib/sign-identity.mjs` and waits 3 s past each gateway start (`identity_signature_before_restart`). The only index writer is core `paths/user-agent-index.ts` (`updateUserAgentIndex`): one synchronous section under `index.json.lock`, so the cap and name checks and the write can't interleave in this process; keep it free of awaits. Do the async work (the model check) before it.
  - **Note (models):** `installModelAllowlist` is core's `modelAllowlist(config)` (#546): with `routing.availableModels` set, the choices are its members the install can run (GR4, mutant A546); with none, `routing.defaultModel` alone. A version 1 entry is carried forward as `model: null`, which the reader now accepts in version 2; 2a's mutant I3 was re-anchored for it.
  - **Note (removal):** a removal marks the entry `removed: true` first; every background job (learning, working note, use check, recall index, re-embed) runs through `inLiveStore` (gateway `store-work.ts`), which drops it when its User agent store is gone and counts it while it runs, and the route waits for that count (`drainStoreWork`) before removing the folder. A new background job that writes into an agent store must go through `inLiveStore` too. A turn holds its User agent store from its owner check to the end of its request (`holdStoreFor`, released in the server's request handler); a new entry point that resolves a User agent store must take the hold the same way. The owner's approve route writes into a User agent's store without a hold. The memory file and the decision note are written under the admin write lock, and the index right after it, synchronously, in the same step; a removal withdraws every pending proposal under that lock before its folder goes, so an approve either finishes all three writes first or finds the proposal withdrawn. A new writer into an agent store must take the hold, go through `inLiveStore`, or be ordered the same way. `MINDSTONE_TEST_TURN_PAUSE_FILE` (tests only) pauses such a turn right after the hold.
  - **Note (smoke):** port base+130. The routes mutation harness re-copies `packages/` for every mutant from the working tree, so don't edit `packages/` while it runs. The parse sweep checks every mutant's text is found once before anything is built (`MUTANT_SWEEP_ONLY=1` runs only the sweep).
- [x] Add first-pass built-in WebChat shell at `GET /webchat`.
  - thin native MindStone UI over Gateway WebChat REST endpoints
  - blank session key uses `agent:default:main`
  - API calls honor configured Gateway auth
  - mock-routed assistant response appends to canonical transcript
  - `mindstone status` reports WebChat URL/session/source
  - `mindstone doctor` checks WebChat shell/session readiness
  - verified with `npm run smoke:webchat-ui` and `npm run smoke:doctor`
- [ ] Add fuller WebChat setup/config UX.
  - Gateway enablement
  - auth mode
  - session policy
  - WebSocket/REST status
  - user-facing connection instructions
- [ ] Preserve WebChat as an internal Gateway surface, not a deliverable outbound channel, while still making it first-class in setup.
- [ ] Signed forwarded identity from the Console (#394): the contract and vectors (`docs/gateway/SIGNED_IDENTITY.md`, `scripts/fixtures/identity-signature-vectors.json`) and the gateway's verification (`packages/mindstone-gateway/src/identity-signature.ts`; `npm run smoke:signed-identity`, `npm run smoke:signed-identity-mutation`) are built, and so is key provisioning (the installers' key, derive step and guard, the entrypoint, the doctor's `identity.consoleKey` lines, the README rotation steps; `npm run smoke:install-signing-key`, `npm run smoke:install-signing-key-mutation`); the Console's signing is next. The doctor's replacement of MSA-2a's unsigned-identity warning waits for #552.
  - **Note:** Every identity reader goes through `forwardedIdentityOf(req)` (recorded once after the service-token check); a request the check never saw (a connector's own route) is the install caller. `request`-scope signatures dated at or before the process start plus 2 s are refused by design, so a smoke must wait about 3 s after the gateway answers `/health` before sending one. The check reads a `request`-scope body before the route does and stashes it; `readJsonBody` and `readBodyCapped` take the stash first, so a new body reader must too. `publicKeys` is not a secret name (`NOT_SECRET_SUFFIXES`), so an admin write adding a key reaches the host-only rule (422); smoke case 9 grants the advanced-settings permission first so only that rule refuses. Enforcement is on for any `gateway.consoleIdentity` but an empty key list (`consoleIdentitySet`), and a stored `session.defaultSessionKey` naming a User's conversation is ignored in core's `resolveDefaultSessionKey`. The User-agent cases wait for #552 (Users' agents); `multiUser.enabled` is read loosely in core's `console-identity.ts` until then.
  - **Note (key provisioning):** The installers derive the public key with node inside the Console image just built (`docker compose run --rm --no-deps -T --entrypoint node console -`, the script on stdin), so the host needs no node and the private key never leaves `console.env`; the same script text is in both installers (`npm run check:install-signing-key-parity` fails on any difference). The installer smoke's docker stub runs those scripts with the host's node, mapping `/app/` to the Console tree and `/v/` to a fake volume. The entrypoint treats MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS absent (leave the setting) differently from empty (remove it). With Users' agents on, a Console that can't sign is refused (`refuse_console_lockout` / `Stop-ConsoleLockout`) before the build where its files show it, and in the image before any stop or start; keep every `docker compose` stop, `rm --stop` or `up` after the derive step. The gateway image just built is checked for `dist/identity-signature.js` after the build; from just before the build until gateway.env has its key, the rollback (`rollback_refused_build` / `Undo-RefusedBuild`) runs however the run stops (sh: `fail` and an EXIT trap with INT and TERM traps; ps1: `Exit-Install` and a `finally`): it tags the gateway, sandbox, egress and Console images back and restores `.env`, `compose.yml`, `librechat.yaml` and `console.env.example`. The installer's Console clone runs before any `.env` write. There is no pwsh on the build machine: the ps1 is checked statically only.

### Provider/routing validation

- [ ] Live-test Pi-backed model calls through a session-backed Pi runner with isolated credentials/config. **(Deferred to Clint — issues #7/#8; 2026-07-01.)**
- [x] Add first-pass `mindstone doctor` checks for runtime/config/session/identity/memory/routing/provider discovery.
- [ ] Extend `mindstone doctor` with live provider auth/model-call validation.
- [x] Ensure provider setup follows provider → auth method → model, never a flat global model list.
- [x] Ensure MVP provider setup does not resolve by telling the user to operate Pi directly; MindStone owns OAuth login through `mindstone auth login <provider>` and onboard/config integration.
