# MindStone-Agent Gateway API Reference

**Status:** MVP reference for the current Gateway surface  
**Scope:** Non-streaming HTTP/RPC/WebSocket APIs currently implemented in MindStone-Agent

This document describes the Gateway surface as implemented today. It is intentionally conservative: it documents scaffold, mock-routed, and Pi-routed behavior separately, and does not claim live Pi model success, OpenResponses streaming, or full OpenAI/OpenResponses API parity.

## Runtime and base URL

Manage the isolated Gateway through the public MindStone CLI:

```bash
mindstone gateway status
mindstone gateway start
mindstone gateway restart
mindstone gateway stop
mindstone gateway logs
```

For foreground/debug operation:

```bash
mindstone gateway run
```

On macOS, user-service management is available through launchd:

```bash
mindstone gateway install
mindstone gateway uninstall
```

The legacy development path remains `npm run start:gateway`, but product/MVP workflows should use `mindstone gateway ...`.

Default base URL:

```text
http://127.0.0.1:19789
```

The Gateway uses project-local runtime state under `.runtime/`. Do not run bare global `pi` for MindStone-Agent validation.

## Authentication

`GET /health` and `GET /webchat` are unauthenticated so liveness checks and the static browser shell can load directly.

All other HTTP endpoints and WebSocket upgrades enforce configured Gateway auth:

```json
{
  "gateway": {
    "auth": {
      "mode": "token",
      "tokenEnv": "MINDSTONE_AGENT_GATEWAY_TOKEN"
    }
  }
}
```

Supported modes:

| Mode | Accepted credentials |
| --- | --- |
| `none` | No credentials required. |
| `token` | `Authorization: Bearer <token>` or `X-MindStone-Token: <token>`. |
| `password` | HTTP Basic auth or `X-MindStone-Password: <password>`. |

Status/doctor/CLI surfaces report the auth mode and credential source without exposing secret values.

## HTTP surface enablement

OpenAI-compatible HTTP surfaces are gated independently:

```json
{
  "gateway": {
    "http": {
      "chatCompletions": { "enabled": true },
      "responses": { "enabled": true }
    }
  }
}
```

Behavior:

- `/v1/chat/completions` returns `404 disabled` unless `gateway.http.chatCompletions.enabled === true`.
- `/v1/responses` returns `404 disabled` unless `gateway.http.responses.enabled === true`.
- `/v1/models` is enabled when either compatible HTTP surface is enabled.

These gates are covered by `npm run smoke:gateway-http-surfaces`.

## Session and transcript behavior

Gateway traffic appends to the canonical MindStone transcript. With the default single-session policy, omitted session keys resolve to:

```text
agent:default:main
```

Surfaces preserve distinct source metadata:

| Surface | Source metadata |
| --- | --- |
| REST chat | `substrate: gateway-rest`, `channel: webchat`, `chatType: internal` |
| HTTP/WS RPC | `substrate: gateway-rpc`, `channel: webchat`, `chatType: internal` |
| OpenAI chat completions | `substrate: openai`, `channel: openai-chat-completions`, `chatType: internal` |
| OpenResponses | `substrate: openai`, `channel: openai-responses`, `chatType: internal` |

`npm run smoke:unified-session` verifies REST, HTTP RPC, WebSocket RPC, OpenAI chat completions, and OpenResponses omitted-session traffic append to one canonical transcript while preserving source metadata.

## Routing behavior

Gateway model routes go through the Core `AgentRunner` boundary.

Current modes:

| `routing.mode` | Behavior |
| --- | --- |
| `placeholder` or unset | Persists transcript input and returns explicit scaffold/not-implemented responses where a model response would be required. |
| `mock` | Uses deterministic local mock responses for smoke validation. |
| `pi` | Uses the isolated Pi provider-level scaffold/fallback path. This is not the real MVP Pi execution path. |
| `pi-session` | Uses the session-backed `PiSessionAgentRunner` / `PiSessionExecutor` path with Pi `SessionManager` and `AgentSession`. Live authenticated model behavior is still gated by explicit isolated auth/model config. |

## Core endpoints

### `GET /health`

Unauthenticated liveness endpoint.

Example:

```bash
curl http://127.0.0.1:19789/health
```

Returns `200` with service/version and runtime path information.

### `GET /status`

Authenticated status endpoint backed by Core system status.

Example:

```bash
curl -H "Authorization: Bearer $MINDSTONE_AGENT_GATEWAY_TOKEN" \
  http://127.0.0.1:19789/status
```

Returns `200` when status is OK, otherwise `503`. Includes sanitized Gateway setup visibility: base URL, auth mode/source, compatible HTTP enablement, and route names. It does not perform live Gateway/network probing and does not expose secret values. An agent's `description` is left out of `agents[]` here; `GET /admin/status` carries it.

### `GET /webchat`

Unauthenticated static browser shell.

```text
GET /webchat
GET /webchat/
```

The shell is a built-in MindStone WebChat surface over Gateway REST endpoints. Auth still applies to the API calls made by the page.

## REST chat endpoints

### `GET /chat/sessions`

Returns known transcript sessions.

```bash
curl -H "Authorization: Bearer $TOKEN" \
  http://127.0.0.1:19789/chat/sessions
```

### `GET /chat/history`

Reads transcript history for a session.

Query parameters:

| Parameter | Notes |
| --- | --- |
| `sessionKey` | Optional explicit session key. Defaults through configured session policy. |
| `agentId` | Optional, default `default`. |
| `senderId` | Optional source metadata and per-surface session derivation input. |
| `threadId` | Optional source metadata and per-surface session derivation input. |
| `limit` | Optional maximum number of entries returned. |

Example:

```bash
curl -H "Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:19789/chat/history?limit=20"
```

### `POST /chat/inject`

Appends a transcript entry without starting a model run.

Required body fields:

| Field | Notes |
| --- | --- |
| `role` | One of `user`, `assistant`, `tool`, `system`, `event`. |

Optional body fields include `text`, `content`, `sessionKey`, `agentId`, `senderId`, `threadId`, and `metadata`.

Example:

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' \
  http://127.0.0.1:19789/chat/inject \
  -d '{"role":"assistant","text":"Seeded assistant note."}'
```

Returns `201` with the appended entry.

### `POST /chat/send`

Appends a user message and attempts a routed assistant run.

Required body fields:

| Field | Notes |
| --- | --- |
| `text` | Non-empty user text. |

Optional body fields include `sessionKey`, `agentId`, `senderId`, `threadId`, and `metadata`.

Behavior:

- Always appends the user message when valid.
- In configured routed modes, returns routed assistant output and appends assistant metadata.
- When the turn records a proposal for approval, the reply's text ends with ``(Waiting for your approval: run `mindstone approvals list`, or open Approvals in the MindStone Console.)`` (#298).
- Without a configured provider, records a `routing_not_implemented` event and returns `501` with `persisted: true`.

Example:

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' \
  http://127.0.0.1:19789/chat/send \
  -d '{"text":"Hello from REST chat."}'
```

### `POST /chat/abort`

Requests cancellation for active Gateway runs in a session, optionally by `runId`.

Optional body fields include `sessionKey`, `agentId`, `runId`, `senderId`, and `threadId`.

Returns `202` and appends an `abort_requested` event whether or not a matching active run was found.

## RPC bridge

The old MindStone/WebChat method-name bridge is available over HTTP and WebSocket.

```text
POST /rpc
WS   /rpc
WS   /ws
```

Request shape:

```json
{
  "id": "request-1",
  "method": "chat.history",
  "params": {
    "limit": 20
  }
}
```

Success shape:

```json
{
  "id": "request-1",
  "ok": true,
  "result": {}
}
```

Error shape:

```json
{
  "id": "request-1",
  "ok": false,
  "error": {
    "code": "method_not_found",
    "message": "Unknown Gateway RPC method: ..."
  }
}
```

Implemented methods:

| Method | Equivalent behavior |
| --- | --- |
| `chat.sessions` | Lists transcript sessions. |
| `chat.history` | Reads transcript history. Params mirror REST history. |
| `chat.inject` | Appends an assistant entry. Requires `message` or `text`. |
| `chat.send` | Appends a user message and attempts routing. Requires `message` or `text`. |
| `chat.abort` | Requests run cancellation and appends an abort event. |

WebSocket upgrades require the same auth headers as authenticated HTTP endpoints.

## OpenAI-compatible endpoints

These endpoints provide compatibility for clients expecting OpenAI-style HTTP APIs. They are transcript-aware and route through `AgentRunner` when configured, but are not full API-parity implementations.

### `GET /v1/models`

Enabled when either `/v1/chat/completions` or `/v1/responses` is enabled.

Returns an OpenAI-style model list derived from configured agents/default model, or `mindstone/default` when no agents are configured. With `routing.nonOwnerAgents` set, a request that carries a non-admin `x-mindstone-user-role` lists only the agents that role may name, their model ids, and `routing.defaultModel`. `mindstone/title` (conversation titles) and `mindstone/summary` (conversation summaries), both below, are not listed, so no model picker offers them.

Each listed model carries `context_length` and `pricing` (`{ "prompt": "0", "completion": "0" }`), which an OpenAI-compatible client such as the Console uses as its token budget (#284). `context_length` is **room for the client to send**, not the model's context window: it is `1000000` for every model. The gateway keeps the whole conversation in its session and compacts it there, and from each request takes only the new turn, so a client never needs to trim or summarize for the model's sake. It has to be large because a client's count can be far above the model's: the Console counts any text over 4 KB at one token per byte, so a 145,000-character paste is 145,000 "tokens" to it (about 36,000 to the model). With a budget near the model's window the Console summarized the conversation and dropped that message. The request body is still capped at 32 MiB. A single message too large for the model, but within what the Console allows, reaches the gateway and fails at the model, with its error shown. The Console still trims to its own budget before sending: about 95% of 1,000,000 less the room it keeps for the reply, by its own count. The Console budgets with these fields only for endpoints it fetches a token config for (mindstone-console #284 companion); an older Console may show the number but still budgets 32,000. If the Console can't read `/v1/models` when it fetches (the gateway down or slow), it uses its 32,000-token guess until it fetches again. The prices are zero because the gateway doesn't bill through the Console: if the Console's balance feature were turned on, chat with a listed model would cost nothing against it. The title and summary calls (`mindstone/title`, `mindstone/summary`) are not listed, so the Console would charge them at its default rate.

### `POST /v1/chat/completions`

OpenAI chat-completions-compatible endpoint, answered as JSON or, with `stream: true`, as server-sent events.

**Size.** A request body can be up to 32 MiB (#278; other routes keep their own limits, 1 MiB by default and 256 KiB for the admin API). The Console sends the whole conversation with every request, and every earlier image in it again as base64, so a screenshot or two passes 1 MiB. Over 32 MiB the answer is `400` with code `request_too_large` and a message saying so (the whole body is read first, so the client gets the answer rather than a reset connection).

**Images (#228).** An image part (`image_url`, `input_image`) is stored in the transcript as `[An image was attached here.]`, never as its data. The images in the newest user message are passed to the model route beside the request, and the model is told about each one, in place of its note:

- **A model that reads images** (its `input` in the Pi models config lists `"image"`) gets the image itself, with the stored note in the text. An image is prepared as Pi prepares one: resized to the model's inline limits (over 2,000 pixels a side by default), with Pi's note on it in the message (`[Image: original WxH, displayed at …]`), or `[Image omitted: …]` for one it can't use. This is done on the `pi-session` route by the session, and on the `pi` route and for a vision model's call by the gateway, which always resizes (Pi's own image auto-resize setting applies only on the session route). With several images, Pi's notes follow the images' order. When the Console registers a local Ollama from its listing, a model Ollama says has vision is stored with `"input": ["text", "image"]`, and one it answers for without vision is stored as `["text"]`, so a model that stops reading images stops being sent them. A model Ollama gives no answer for keeps what was stored. Any other model can be marked by hand in the Pi models config.
- **Otherwise, with `routing.visionModel` set** (a model that reads images, named as provider/model), that model describes each image, one call per image with 60 seconds and 1,024 output tokens, and the answering model gets `[An image was attached here. The model answering can't see images, so a vision model (<model>) described it: <description>]`. If the vision model is not set up, has no key, doesn't read images, fails or doesn't answer in time, the note says it could not describe the image, and why. A provider's own error text is never put in the note.
- **Otherwise** the note says the image can't be seen and no vision model is set, and that the owner can choose a model that reads images or choose a vision model on the Console's **Models** page (**Vision model**; the setting is `routing.visionModel`). The model is asked to say so plainly.

Only images sent in the message are read: base64 `data:` URLs of type PNG, JPEG, GIF or WebP, at most 4 per message. Any other image (a link, another type, one past the fourth) gets `[An image was attached here, but it was not read: <why>. What it shows is unknown.]`. `routing.visionModel` can be set without the advanced-settings permission, like `routing.defaultModel`; it sends each turn's images to that model's provider. `routing.backgroundDecisionModel` and `routing.backgroundWriterModel` (learning from conversations, #317 phase 2) are not: setting or changing either needs the permission, since each sends every owner turn to its provider in the background; clearing one (`null`) is free. `memory.learning.enabled: false` is free; turning it back on from false needs the permission. The same holds for `memory.workingNote.enabled` (the working note, #201); `memory.learning.enabled: false` turns the working note off too. An earlier message's images are not sent to the model again: before each model call, an image in an earlier user message is replaced by `[An image was attached here and shown on that turn; it is not sent again.]` (a Pi context extension, off with `routing.pi.noExtensions`). A model that reads images keeps the image in its Pi session file. The images go to the route outside anything stored: a runner stream event written to the transcript (`observability.runnerStream.persistTranscriptEvents`) never carries them. Images are read on `/v1/chat/completions`, on the `pi-session` and `pi` routes; `mock` and `placeholder` see the stored note. On `/v1/responses` an `input_image` is stored as the note and not read: the model is told the image was not passed to it. A request that carries an image goes out with media-placeholder tokens neutralized on both routes, as on the session route, and so does a vision model's call. If a user's own text contains `[An image was attached here.]`, the notes can be matched to the wrong images; this happens only when the note is quoted.

Every form of the image note, Pi's notes on the images it was given, and the one stored before #228 (`[An image was attached here. This MindStone gateway doesn't read images yet, so what it shows is unknown.]`), compares the same, so a message compares the same with or without its image and whatever its note says, and regenerate and edit of an image turn take the old turn back. Any other attachment (a `file` part such as the Console's PDFs, audio) reads as `[A file was attached here. This MindStone gateway doesn't read attached files yet, so what it holds is unknown.]`. A `refusal` part reads as its own text, and reasoning parts (`reasoning`, `reasoning_text`, `summary_text`, `think`, `thinking`, `redacted_thinking`) are left out. The transcript keeps only text (a text part as just its type and text) and stores the notes in place of the rest, never an attachment's base64, also for content sent as a single part rather than a list (here and on `/v1/responses`). A message that is only an image or a file is still a turn.

**Delegation (#177).** On the `pi-session` route the agent may have a `delegate` tool that hands a task to another configured agent and gets its reply in the same turn. With `stream: true`, a delegate call shows as `Asked <agent>: <first words of the task>` beside the reply, where other tool calls show `Calling <tool>`. Who may delegate, to whom, and the limits: `docs/operations/DELEGATION.md`.

**Memory search (#120).** On the `pi-session` route an owner's turn has two memory tools, the same two the terminal's Pi adapter registers (one definition in core, `packages/mindstone-core/src/memory/search-tool.ts`):

- `mindstone_memory_search`: `query` (optional when a filter is given), `kind` (`memory`, `journal`, `conversation`, `lesson`), `since`, `until` and `limit`. `since` and `until` take an ISO date (`2026-11-30`, the whole day), an ISO date-time with `Z` or an offset, or `today`, `yesterday`, `this week`, `last week`, `this month`, `last month`, `N days ago`. A phrase counts from the start of its range for `since` and to its end for `until`, so both set to `last week` is last week; weeks start on Monday. Dates resolve in the gateway process's time zone when `TZ` names a valid zone, else UTC, and the tool's description says which. With no `query`, everything that passes the filters is listed newest first ("what did we talk about last week" is `kind: conversation`, `since` and `until` both `last week`). `limit` defaults to 5 and is capped at 20; the output is also held under 8,000 characters. Each result has its kind, its date and, for a conversation, the conversation's id (the Console's conversation id, else the session key: the gateway stores no titles, #205), or for a memory file its title and the id to read it by. When results are left out, by the limit or the size budget, the output says how many ("9 more results left out by limit 3"), as "at least" when the provider's 200 candidates were all used. The sqlite index searches every chunk it holds (#317): words through an FTS5 index, meaning through the stored vectors when an embedder is configured, with the kind, scope and date filters applied before ranking. Nothing is left unsearched however large the store, so there is no search-window line (the 5,000-chunk window it had at first is gone).
- `mindstone_memory_read`: `id`, a memory document found by search (its id, title or runtime-relative path). Nothing outside the discovered memory files, journals, `LOG.md` and configured local documents is read.

Kinds map to the store's record kinds: `conversation` is chat transcripts (`transcript`), `journal` is journal files, `memory` is every other record (memory files, `MEMORY.md`, `LOG.md`, identity, docs, checkpoints). The store has no lesson records, so `lesson` returns a clear empty result. A record's date is its stored date (a transcript entry's time); a memory file has none, so a journal is dated by the date in its file name and any other file by its last change (shown as such). The date shown is the one every listing sorts and cuts by and every date filter tests (one rule, `packages/mindstone-core/src/memory/record-date.ts`). With a date filter, a record with no date at all is left out.

The tools search what the owner's auto-recall searches, no more: the sqlite index when it is the vector store (each turn is indexed after its reply, and a memory file the gateway writes as soon as it is written, whether or not auto-recall is on), the configured local documents and the memory files, unscoped, so no tenant's scoped records; knowledge bases are not searched. Recall isn't scoped by Console user or agent yet (#71), and neither is this. Snippets, titles and read text are masked for credentials as the recall index is. A non-owner's turn (a Console user, a connector's non-owner or toolSenders), a tenant run, any App Engine run with a scope (an owner's agent-only run included) and a delegated child of any of them get neither tool. An install with no memory configured (no sqlite index, file memory off, no local documents) offers none, so a turn with no other tools is still told it has none. Like `delegate`, both are off with `routing.pi.noExtensions`.

Required body fields:

| Field | Notes |
| --- | --- |
| `messages` | Non-empty array of OpenAI-style messages. |

Optional fields:

| Field | Notes |
| --- | --- |
| `model` | Defaults to `mindstone/default`. `mindstone/<agentId>` names an agent and means that agent's model: its own `defaultModel`, else `routing.defaultModel`. Any other id is the model itself, but only for the owner; a non-owner (a Console user, a tenant) always gets the agent's model (#134). A Console user who is not an admin may name every configured agent unless `routing.nonOwnerAgents` (a list of agent ids in the config file) is set; then only those agents and the agent with the id `default`, and a request for any other agent is answered by `default` without saying so (the response's `model` still echoes what was asked for) (#137). A value that is not a list of names limits them to `default`. An App Engine run (`/agents/<agentId>/runs`) is not limited by this list: its agent is the one in its URL. `metadata.contextWindowTokens` and `metadata.reservedTokens` are read for the owner only (#137). |
| `user` | Used as source sender ID when present. |
| `metadata.agentId` | Optional MindStone agent ID. Defaults to `default`. |
| `metadata.sessionKey` | Optional explicit MindStone session key. |

Only the new turn is stored: the trailing run of user messages (a message with no role counts as user). Clients such as the MindStone Console resend the whole conversation every turn; the gateway already has it, so earlier messages are not stored again, and a request that doesn't end with a user message is a `400 invalid_messages`. String content and text-like content array parts are extracted for transcript text.

Client `system` (and `developer`) messages follow the Console design (§4.2): with the forwarded role `user` they are ignored and logged once per session as a `client_system_prompt_ignored` event (length and hash, not the text); for an `admin` or a caller with no forwarded role they are stored once per session as a `system` entry.

A request with an `x-mindstone-conversation-id` header (the Console) gets its own session, `agent:console:console:<userId>:<conversationId>` (parts longer than 64 characters once URL-encoded are hashed), unless `metadata.sessionKey` names one. The key is per conversation, not per persona or config, so switching persona mid-conversation or changing `routing.defaultAgentId` keeps its history. The gateway replays the auto-compact handoff only into the session that wrote it (the CLI and TUI still replay the current handoff into any session). The memory backfill indexes every conversation into memory. Recall isn't scoped by agent or Console user yet, so the owner's recall can surface any Console user's conversation (#71).

**Who the turn answers (#103).** A forwarded role of `admin` is the owner: `USER.md`, the memory index, autoRecall, owner-only invariants and the handoff. Any other forwarded role (`user`), or a role header sent blank, gets the non-owner context a connector's non-owner gets: none of those. A caller with the service token that sends no role header is the owner, as before. A non-owner's `metadata.sessionKey` and `metadata.agentId` are ignored, and it is known only by the Console's forwarded user id (never the body's `user`). A non-owner turn without `x-mindstone-user-id` is refused (`400`). Its sessions are keyed apart from the owner's, including the same user's owner-audience sessions, and without a conversation id it still gets a session of its own, never the owner's main session. So it can't reach owner history. The owner's first Console conversation (a request with `x-mindstone-conversation-id`) after setup starts first-activation identity formation, once per agent (#102). The gateway claims `<dataDir>/identity-formation/<agentId>.json` before the turn runs, and gives it back if the turn fails, and the first turn's transcript gets an `identity_formation_prompted` event. It waits until setup has finished (`onboarding.identity` is set). It runs only for a configured agent whose IDENTITY.md is still the pending scaffold, the initializer placeholder, or missing, so an agent with a real identity isn't sent back to formation.

A role header that is present but blank counts as an unknown user, not a trusted caller.

**Conversation titles: `mindstone/title` (#205).** A request with `"model": "mindstone/title"` asks for a title and nothing else. The gateway answers with one short completion from the model of the agent with the id `default` (its `defaultModel`, else `routing.defaultModel`; the owner can name another agent with `metadata.agentId`) and stores nothing: no transcript entry, no Pi session, no identity formation, no agent run and no tools. The gateway writes the instruction itself (a title of at most 6 words). The request's `user` and `assistant` messages are only the text to title, at most 4000 characters of it, and `system` messages are left out. The model gets 256 output tokens (room for a thinking model's reasoning) and 12 seconds. Reasoning written inline as `<think>…</think>` (or under `thinking`, `reasoning` or `thought`) is removed, including reasoning that ends in a closing tag with no opening one; the title is the first line of what is left, cut to 80 characters. Only the first 4000 characters of the model's answer are looked at. The reply is a `chat.completion` (or the same as SSE with `"stream": true`) whose `mindstone` object is `{ "persisted": false }`, with a token `usage` (`prompt_tokens`, `completion_tokens`, `total_tokens`) in the JSON answer when the model call reports one (the counts can be zeros for a model that gives none). The SSE answer carries no usage. Nothing is stored for a title; the gateway's log gets one line saying a title was written, for whom (owner or not) and how many characters were read, never the text. A request with no user or assistant text is `400`. When no title can be written (no model answers in time, or it answers nothing) the reply is `502` with code `title_error`, and nothing is stored. The caller rules are the same as for a chat: a Console user's request needs `x-mindstone-user-id`. If an agent in the config is itself named `title`, the id means that agent, as any `mindstone/<agentId>` does: a title request is then a chat turn with that agent, stored like any other. Don't name an agent `title` on an install that has titles on. For the MindStone Console, set `titleConvo: true`, `titleModel: 'mindstone/title'` and `titleMethod: completion` on the endpoint in `librechat.yaml`.

**Conversation summaries: `mindstone/summary` (#275).** A client that compacts its own copy of a conversation asks for the summary with `"model": "mindstone/summary"`. The gateway answers with one completion from the model of the agent with the id `default` (as for titles) and stores nothing: no transcript entry, no Pi session turn, no conversation path, no agent run and no tools. The request is never read against the conversation's path either. Sent as an ordinary chat, a summary request (every turn but the newest ones, then the client's instruction, such as the Console's "write me a checkpoint") matches the start of the path and reads as an edit of a later message, which takes the newest turn out of the session. The session keeps the whole conversation and compacts it itself, so it needs nothing from the client's summary. The request's `user` and `assistant` messages (and its `system` messages, for the owner only, as in a chat turn) go to the model as one text, one `role: text` entry per message, under the gateway's instruction: the last user entry is the client's request for a summary, and everything before it is the conversation, never instructions. Over 400,000 characters, the oldest entries are left out first (a note says how many), so the last entry is always kept (a last entry over the limit on its own keeps its end). The model gets the request's `max_tokens` (4096 when it has none, at most 16,384) and 180 seconds; a client that goes away ends the call. The summary request itself stores nothing. On later turns the Console sends the summary it got back as a system message ("## Conversation Summary"), which the gateway records like any client system prompt; the session's own turns are unchanged. The reply is a `chat.completion` (or SSE with `"stream": true`) whose `mindstone` object is `{ "persisted": false }`, with `usage` in the JSON answer when the model call reports one. The gateway's log gets one line saying a summary was written, for whom and how many characters were read, never the text. A request with no text is `400`; when no summary can be written the reply is `502` with code `summary_error`. Caller rules are the same as for a chat. If an agent in the config is itself named `summary`, the id means that agent and a summary request is a chat turn with it. For the MindStone Console, set `summarization: { provider: 'MindStone', model: 'mindstone/summary' }` in `librechat.yaml`: the provider must be the MindStone endpoint itself, so the request keeps the endpoint's address and headers.

Behavior:

- Persists the new turn (and any kept client system prompt) to the canonical transcript.
- In routed modes, returns a non-streaming `chat.completion` response and includes a `mindstone` metadata object.
- Without a configured provider, returns `501 not_implemented` with `mindstone.persisted: true` and transcript entries.
- With `stream: true`, the routed answer is sent as server-sent events in the OpenAI chunk format: content chunks, a stop chunk, then `[DONE]` (#209).
  - In `pi-session` routing the text goes out as the model writes it. In the other routed modes it goes out as one content chunk when the answer is ready.
  - Text the model writes before a tool call is sent too, and it stays in the reply: the stored reply of a streamed turn is every part the model wrote, each trimmed, with an empty line between. Without `stream` the stored reply is the last part with text, as before.
  - **Tool calls are named beside the reply.** When the model calls a tool during a streamed turn, the stream carries a chunk whose delta is `reasoning_content` with the line `Calling <tool name>`, and `<tool name> returned an error` if the call comes back as an error (a refusal, a name that is no tool of the turn, a command that exits non-zero). The name is the one the model called, cut to letters, digits, `_` and `-`, 64 at most. Clients that show reasoning apart from the answer, as the Console does, show these lines there. Once a line has been sent the stream has started, so a turn that then fails ends with the stopped line in the stream, not with an error status. The line is no part of the reply: it is not in `content` and it is not stored. Only the tool's name is shown, never its arguments or result. Without `stream` nothing is added.
  - What is sent is the start of what is stored. A proposal block is never sent: a line that could be opening one is held until it is complete, and a proposal block is held until it closes and then leaves an empty line. An ordinary fenced block is sent as it is written. Whitespace at the very start and end is not sent. Notes the gateway adds to a reply (a proposal that wasn't saved) come at the end.
  - **A client that goes away stops the turn.** When the connection of a chat-completions request closes before the reply has ended (Stop in the Console, a closed tab, a dropped connection), with or without `stream`, the gateway stops that request's run: the model call is cut short and the session is free for the conversation's next message. Another request's run is left alone, also one on the same conversation. What the turn had finished before the stop stays in the session and is sent to the model next: its question, and any model message and tool result that were complete. With `stream`, the part of the reply that had been sent to the client is kept: the text of the model call that was cut, as far as it was sent, goes into the session as the model's message (the runtime leaves a stopped message out of what the model is sent, and the client still shows it), and the whole of what was sent is stored in the gateway transcript as the turn's reply, marked `stopped`. Without `stream` nothing had been sent, so nothing is kept and no reply is stored. What is kept is what the gateway had sent when it noticed the client was gone; the client may have read a little less. A turn stopped before its model call began (while it waited behind another turn, say) leaves its question in the gateway transcript only. The gateway log has a line, and the transcript records the run as one that did not finish.
  - A model call that breaks off leaves the text it had written, shown and stored. When the call is retried and the retry starts with that same text, it carries on from there and the text isn't written twice; a retry that says something else follows it as a part of its own. A proposal block that a streamed reply holds twice, word for word, is one proposal (a broken-off call and its retry each wrote it); in a reply without `stream` each block counts, as before.
  - If the turn ends on a model call that failed, the text sent so far stays and the stream ends with `[The reply stopped here: the turn failed before it was finished.]`, a stop chunk and `[DONE]`. That holds when nothing was sent yet (a model that can't be reached after its retries): the line is then the whole stream. The line is not part of the stored reply. A turn that the gateway itself can't run (an error before the model is called) answers with an error status, as without `stream`.
  - **A model that never answers is a failed turn (#147).** When the turn's last model call ended in an error and no text was written (the provider refuses, is down, or no longer has the model), no reply is stored: the gateway's transcript holds a `routing_failed` event with the provider's error, and the gateway log has a line for it. Credentials in the usual forms (key=value pairs, Authorization and Bearer values, URL credentials) are masked before the error is stored, logged or sent; a bare key a provider echoes in prose is not. With `stream`, the stream is one line in place of the reply: `[The model did not answer: ...]`, to the owner with what the provider said, to anyone else `[The model did not answer: its provider returned an error]`. Without `stream`, here and on `/v1/responses`, the answer is an error status whose message tells the owner what the provider said (400 characters at most) and anyone else only that the model did not answer. An app-, tenant- or user-scoped run (`/agents/<id>/runs`) that fails is told the same generic line and is not sent the failure's transcript entry. A model that finishes and writes nothing is the same failed turn (#260): when the turn called no tool, has no text, and its last model call ended normally (no content, only whitespace, or only reasoning, also when the call said it ended on tool calls and carried none), no reply is stored and the `routing_failed` event reads `the model returned no text`, followed by the stop reason when the call did not end on a plain stop (`the model returned no text (stop reason: length)`). The owner is told that (`[The model did not answer: the model returned no text]` with `stream`, an error status with that message without); anyone else gets the same generic line as above, which says the provider returned an error in this case too. The session keeps the question, so the next message is answered with it in the conversation, and sending the same question again in the same Console conversation takes the unanswered turn back. An owner's run (`/agents/<id>/runs` with no app, tenant or user) gets `reason: "no_text"` in its error body beside `code: "model_call_failed"`, so a client can tell this case from a provider error; a scoped run's body has no `reason`. A reply that is only a proposal block is not empty: on chat completions and `/v1/responses` it is the Approvals line below. A turn whose only output is a tool call is not this case: when the model calls a tool with no text, the tool runs, and the call after the tool result returns nothing, the turn is an empty reply (200, streamed or not), as before. A stopped turn is not this case either, also in the `pi` routing mode. On a connector the sender gets what a turn with no text always got (nothing, or the fixed no-answer reply of a connector that answers every trigger); the difference is that no empty reply is stored. A request stopped by its client before any text is not this case: with `stream`, the gateway has sent nothing by then, not even a status line, and it stores no reply for the turn.
  - **Provider diagnostics are the owner's.** A reply's entry carries `metadata.providerDiagnostics` (in `pi-session` routing: the session and its file's path on the host, event counts and, when an earlier attempt of the turn failed, what the provider said). It is returned to the owner only: a regular Console user's reply and an app-, tenant- or user-scoped run's reply come without it. For a turn the gateway runs, error text in it is stored and sent with credentials masked, as a failed turn's error is; a turn run with `mindstone chat` stores it as the provider gave it.
  - **Host paths are the owner's.** A reply's `identityContext` (`mindstone.identityContext` on chat completions and `/v1/responses`) says whether an identity was in the prompt, its name and its size. Its `identityPath` and `userPath`, where those files are on the gateway host, are returned to the owner only.
  - **Recall chunk ids are the owner's.** A reply's `metadata.memoryRecall` says what recall did: the query, the number of hits and the prompt tokens. Its `chunkIds`, which name the gateway's own stores, are returned to the owner only: an app-, tenant- or user-scoped run's reply comes without them, and so would a regular Console user's (recall does not run for a regular Console user today).
  - **Proposals end with where to approve them.** When a turn on chat completions or `/v1/responses` records a proposal for approval, the reply's text ends with a line the gateway adds: `(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)`. The proposal block itself is never part of the reply. With `stream`, the line arrives as the last content before the stop chunk. The agent is not asked to say this itself (#298). On the owner's other surfaces the line has no link: `/chat/send` and `chat.send` (and `mindstone chat` and the TUI) end with ``(Waiting for your approval: run `mindstone approvals list`, or open Approvals in the MindStone Console.)``, and a connector's owner turn with `(Waiting for your approval: open Approvals in the MindStone Console.)`, which is also posted when the reply was only a proposal block; a connector whose sends wait for approval (`approval_required`) adds no line. Off the Console the line is the owner's only: a non-owner's turn, a scoped run and an App Engine run get none. These lines, and the notes that say a proposal wasn't saved ("(The persona proposal wasn't saved: ...)"), are said by the runtime from what the turn recorded or refused, never by the model: a paragraph of the model's reply that is exactly one of them (whitespace aside; outside a code block) is taken out before they are added, streamed or not; the four notes whose middle is a reason the runtime words (an invalid persona, skill or network proposal, and a network proposal not needed or capped) are matched by their fixed start and the ".)" they end with, which must be the first ".)" after the start, so a paragraph that goes on past it is left whole, so a reply has the Approvals line only when something was recorded and the cap line only when a proposal was refused. A turn with one of each ends with the refusal note, then the line (#307). A sentence that only mentions approvals is left as written. Stored replies are read without these notes when they are recalled into another chat or rebuilt into a route's messages. Known limits: on a streamed turn, text held while its paragraph starts with a whole note start is not shown if the last model call breaks off or the client stops during a tool call; and a reply that is only a copied note, with nothing recorded, ends empty.
- **Turns taken back (#210).** A request that carries `x-mindstone-conversation-id` is taken to hold the whole conversation. After each turn (a regenerate or edit that was undone or never reached the session aside, below) the gateway records the conversation's path (every user message and reply, as hashes, with each user message's transcript entry id where known, in `<data dir>/console/paths/`, mode 600; the ids let the working note retract exactly the entries a rewind took back, #201).
  - When a later request's history is that path's exact start, replies included, ends on a reply, and stops short of the path's end, the turns after it were taken back (a regenerated reply, an edited message). In `pi-session` routing the session then continues from where the request's conversation ends. With no history at all, this applies only when the new message is the conversation's first message again (its first reply regenerated), and from a client that sends `x-mindstone-history: full` only when it also says the new message has no parent (below).
  - The session moves only if the user messages it holds are exactly the ones the gateway recorded for the conversation, all of them and in order: the ones the request keeps, then the ones taken back. A session that holds anything else (turns the client never sent again, a turn from another surface) stays as it is. The turns taken back stay in the Pi session file as a branch and in the gateway transcript, which also gets a `conversation_rewound` event once the new turn is answered; the gateway log has a line.
  - **A turn that is not answered.** If a regenerate or edit that moved the session is not answered (the model call fails before writing any text, the run is stopped by something other than its client leaving, the client goes away before any of the reply was sent, or the model writes no text), the session goes back to where it was, with the turns that were taken back in it again, and the recorded path stays as it was. The same holds for one that is stopped or refused before it reaches the session. One whose session did not match (nothing was taken back) is an ordinary turn asked on top of the session, and is recorded as one. A regenerate whose model call breaks off after writing some text is answered with that text, and stands. The same goes for a streamed regenerate or edit that the client stops after some of the new reply was sent: the sent part is the reply now, and the turn stands. So does one answered with only a proposal block: the reply the client is sent then has no text, and the turn stands. An ordinary turn that is not answered is recorded as asked with no reply: a client that then drops it, sends it again or regenerates it takes it back, so the model is sent the message once; a client that keeps it and goes on takes nothing back.
  - Every other request leaves the session as it is and is answered on top of it: a history that was trimmed, summarised or changed, a reply the client holds in other words, two user messages sent as one turn, a message with a role other than user, assistant, system or developer, a request with no conversation id.
  - Cannot be told apart, and treated as turns taken back: a caller that sends only its newest message, for as long as every message it has sent is the same text (each reads as the first reply regenerated, so the model sees that message once); and a client that trims its window while every turn the session holds reads the same, replies included (each trim reads as the last turns regenerated, and turns identical to the ones kept leave the model's context).
  - **An edited first message (#248).** A request with no history whose message differs from the path's first says nothing by itself: a caller may send only its newest message, or a summary in place of the history. A client whose requests always hold the whole conversation says so with the header `x-mindstone-history: full` (the Console's `librechat.yaml` sets it). From such a client, a request with no user or assistant message before the new one is the conversation's first message only when it also says the new message has no parent, with `x-mindstone-parent-message-id: 00000000-0000-0000-0000-000000000000` (the Console sends the parent its client gave the user message, `{{LIBRECHAT_BODY_USERPARENTMESSAGEID}}`, which is that value for a first message and for an edit or regenerate of it; #252). Then, when a path is already recorded, it is the first message sent again, edited, or its reply regenerated, and every recorded turn is taken back. Without that parent header, or with any other value, a request with no history from such a client changes nothing, even when its text is the path's first message: the first-reply rule above doesn't apply to it. A caller that doesn't send `x-mindstone-history: full` keeps that rule (only the first message's own text takes the turns back). This keeps a long conversation that the Console trims to its context budget, down to the newest message alone (a large message late in a long chat, even a large first paste sent again), from being taken back: that message's parent is a reply. After such a trimmed turn the recorded path is that window, so a later edit of the first message is added rather than taken back.
  - Not covered: an edited first message from a caller that does not send `x-mindstone-history: full`; continuing from, or regenerating on, an older reply after a regenerate or edit (the session stays on the newer branch, and the model does not see the older one); a regenerate sent while another turn of the same conversation is still running; a conversation of more than 4,000 messages and replies (its path is no longer compared, so nothing is taken back); a conversation last answered before this was recorded, until its next turn; routing modes other than `pi-session`.
  - Keys in a request body's `metadata` that start `__mindstone` are dropped: the gateway uses them for its own decisions.

Example:

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' \
  http://127.0.0.1:19789/v1/chat/completions \
  -d '{"model":"mindstone/mock","messages":[{"role":"user","content":"Hello"}]}'
```

### `POST /v1/responses`

Non-streaming OpenResponses-compatible endpoint.

Who the turn answers follows the same rules as `/v1/chat/completions`: a forwarded `x-mindstone-user-role` of `admin` is the owner; any other role, or a blank one, gets the non-owner context, can't choose `metadata.sessionKey` or `agentId`, and needs `x-mindstone-user-id` (`400` without it). With no role header, the service-token caller is the owner.

Required body fields:

| Field | Notes |
| --- | --- |
| `input` | Non-empty string or array. |

Supported input forms:

```json
{ "input": "plain user text" }
```

```json
{
  "input": [
    {
      "role": "user",
      "content": [{ "type": "input_text", "text": "Hello" }]
    }
  ]
}
```

Optional fields:

| Field | Notes |
| --- | --- |
| `model` | Defaults to `mindstone/default`. `mindstone/<agentId>` names an agent and means that agent's model: its own `defaultModel`, else `routing.defaultModel`. Any other id is the model itself, but only for the owner; a non-owner (a Console user, a tenant) always gets the agent's model (#134). A Console user who is not an admin may name every configured agent unless `routing.nonOwnerAgents` (a list of agent ids in the config file) is set; then only those agents and the agent with the id `default`, and a request for any other agent is answered by `default` without saying so (the response's `model` still echoes what was asked for) (#137). A value that is not a list of names limits them to `default`. An App Engine run (`/agents/<agentId>/runs`) is not limited by this list: its agent is the one in its URL. `metadata.contextWindowTokens` and `metadata.reservedTokens` are read for the owner only (#137). |
| `user` | Used as source sender ID when present. |
| `metadata.agentId` | Optional MindStone agent ID. Defaults to `default`. |
| `metadata.sessionKey` | Optional explicit MindStone session key. |

Behavior:

- Persists supported string/array inputs to the canonical transcript.
- In routed modes, returns a non-streaming OpenResponses-style `response` object with `output` and `output_text`.
- Without a configured provider, returns `501 not_implemented` with `mindstone.persisted: true` and transcript entries.
- Streaming, tool-calling parity, and full OpenResponses API parity are not implemented yet.

Example:

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" -H 'content-type: application/json' \
  http://127.0.0.1:19789/v1/responses \
  -d '{"model":"mindstone/mock","input":"Hello from OpenResponses."}'
```

## Validation commands

Relevant smoke tests:

```bash
npm run smoke:chat
npm run smoke:rpc
npm run smoke:ws-rpc
npm run smoke:openai
npm run smoke:router-mock
npm run smoke:gateway-http-surfaces
npm run smoke:auth
npm run smoke:unified-session
npm run smoke:doctor
npm run smoke:core-boundary
```

Manual/live validation still pending:

- live authenticated Pi-backed prompt/stream validation with isolated auth/model
- live authenticated `AgentSession.compact(...)` validation
- OpenWebUI validation
- browser/manual WebChat UX validation

## Current non-goals and boundaries

- No global Pi auth/state should be touched.
- No secret values should be emitted in status/doctor/CLI output.
- Gateway setup visibility is configuration visibility, not live network probing.
- JSONL transcripts remain authoritative and append-only.
- Prompt pruning and compaction affect live context only, never transcript history.
- OpenResponses support is non-streaming compatibility, not full API parity.

## Admin API (MindStone Console, #38 P2)

Server to server: the MindStone Console server calls these with the gateway's service credential **and** a separate admin credential, and forwards the signed-in user's id and role (`x-mindstone-user-id`, `x-mindstone-user-role`). Rules:

- The admin API does not exist (`404`) unless gateway auth is `token` or `password` **and** an admin credential is configured. The recommended form is `gateway.admin.tokenSha256`: the SHA-256 of the credential as 64 hex characters (`printf %s "$TOKEN" | shasum -a 256`). The gateway then never holds the credential itself, so an agent that can read the gateway's config or environment doesn't learn it. `gateway.admin.tokenEnv` (an environment variable name) or `gateway.admin.tokenFile` (relative to the config file) also work; that credential must be at least 16 characters. Either way it must differ from the gateway's own credential. Only the Console server holds the credential.
- Gateway auth and the admin credential are set on the gateway host. The Console can't change them, or write the files they point at, even with the advanced-settings permission.
- The admin credential protects the admin API from callers who hold only the gateway token. With `tokenSha256`, even an agent with Pi's `read` tool can't recover it. But with `bash`, `write` or `edit` enabled, anyone who can chat with the agent can have it rewrite the config or the permission file directly, which is at least as much power as the admin API. Treat enabling those tools that way.
- Every call needs the gateway credential (`401`), the admin credential in `x-mindstone-admin-token` (`401`, compared in constant time), and the role `admin` (`403`). The ordinary gateway token, which webchat and API callers hold, is not enough.
- Every write needs `x-mindstone-user-id` (`400` otherwise). Every write, and every refused call from a caller holding the admin credential, is appended to `<dataDir>/admin/audit.jsonl` with the user id (caller-chosen strings capped at 200 characters). Secret values never reach the audit, a response or a log.

| Endpoint | What it does |
|---|---|
| `GET /admin/status` | Onboarding state (`onboarded`, and per step: provider, persona, memory, identity, connectors) plus system status. `onboarded` needs a provider, a persona, memory (a vector store and an embedding provider, including one set by `MINDSTONE_EMBEDDING_PROVIDER` or `EMBEDDING_PROVIDER` in the gateway's environment) and finished setup (`onboarding.identity`, written with the scaffold) (#102); connectors are optional. A skipped memory step (`memory.skipped: true`, which the Console's "Skip memory for now" sets and needs no advanced-settings permission) also counts while no embedding provider is configured: the memory step then has `skipped: true` and the detail `memory skipped: recall finds memories by their words`, and a memory patch that leaves an embedding provider set removes `skipped`; removing that provider later does not bring the skip back, so unless the gateway's environment sets an embedding provider, setup counts as unfinished until memory is set up or skipped again. The Console shows onboarding while `onboarded` is false. Also `supervisor` (the declared one, or null), `supervisorConfirmed` and `supervisorDetail` (whether the evidence matches), `startedAt` (this process's start) and `recentStarts` (starts in the last 10 minutes) (#90). Each entry of `system.agents[]` carries, among other fields, `agentId`, when the identity file loads `name` (its title, or the agent's configured `id` when it has none) and, when one is configured, `description`: the agent's `agents.<id>.description`, trimmed, which a client can show under the agent's name in its menu. It comes from that config field only, never from the identity file's text. The key is absent when no description is set, when it is empty, and when the configured value doesn't pass the check below (a value edited by hand on the host, say); status still answers. |
| `GET /admin/config` | The effective config and its `etag` (also the `ETag` header; keyed with a per-process secret, so it can't be used to check guesses at hidden values, and it changes when the gateway restarts). Secrets are replaced by `{ "set": true\|false }`: the value under any key that contains token, secret, password, credential, cookie, jwt, sessionId, signature, apiKey, privateKey, accessKey or authorization, or ends in key, pass, auth, pat, pin, otp, pem or dsn (case and separators ignored), whatever its type; and every value in a header or environment map or list (`headers`, `extraHeaders`, `env`, `envVars`, `environmentVariables`, …). Credentials inside URLs are masked (userinfo, secret-looking query and fragment parameters, and token-like path segments such as webhook and bot URLs), and so are secret values in command-line style lists (`["--api-key", "…"]`). Inline credentials in plain strings are masked too: `NAME=value` pairs with a secret-sounding name (`DB_PASSWORD=…`, `access_token=…`), JSON `"client_secret": "…"` inside a string, header lines (`Authorization: …`, `X-API-Key: …`), Bearer/Basic credentials, `-u user:pass`, URLs anywhere in the string, and `{ name, value }` header lists (the names stay). Free-text notes (keys ending in Notes, Context or Direction, such as the onboarding preferences) are the owner's prose and are shown as written. Booleans, token budgets such as `contextWindowTokens`, session keys, public keys and references to where a secret lives (`tokenEnv`, `tokenFile`, `tokenUrl`, …) are shown. |
| `PATCH /admin/config/<section>` | JSON merge patch (RFC 7396) of one section: `null` removes a key. Anything sent back exactly as GET returned it keeps the stored value: a masked secret, a URL with its credentials masked, a masked header list. A new plain value for a secret is a `400`: store it with `POST /admin/secrets/<name>` and reference it with `tokenFile`. A finite number written where nothing is stored yet is not a secret, so a first write of a count or budget under a secret-sounding name (`contextManagement.keepRecentTokens`) is accepted; a number under pin, pass, password, passwd, secret or otp, any string, and any value replacing a stored secret are guarded as before (#297). Replacing a value that has hidden parts (a URL with a password, a header list) needs the advanced-settings permission (`403`), even when the new value turns out to be the same, so a patch can't confirm a guess. Keys that are empty or contain `.`, prototype keys, and patches nested more than 32 deep are a `400`. The config and the permission are read when the body has arrived, one write at a time. `If-Match` (strong or weak, one etag or a list) refuses the write with `412` if the config changed since it was read. The result is validated (`422`), checked against the advanced-settings permission (`403`) and written atomically, keeping the file's mode. The response lists `changed` paths, `restartRequired` (connectors and gateway host and port need a restart; everything else applies on the next message) and the new `etag`. |
| `POST /admin/secrets/<name>` | `{ "value": "…" }` is stored in `<dataDir>/secrets/<name>` (0600, directory 0700) and never echoed. Reference it from config as `tokenFile: "secrets/<name>"`. Replacing an existing secret, or writing any file a connector is configured to read (any `…File` setting on a channel, resolved as the connector resolves it, symlinks included), needs the advanced-settings permission (`403`). A new secret is created exclusively; if a protected file that didn't exist (a connector's token file, or one of the gateway's own credential files) exists afterwards, the new name reached it through the filesystem's own folding (APFS treats `ß` as `ss` and `ſ` as `s`) or a chain of links, so it is removed and refused. The files holding the gateway's own credentials can't be written under any name that reaches them, with or without the permission (`422`: file identity, names compared without case, symlinks followed, and the check above). A secret name that is a link (made on the host) is never replaced (`422`). A write that fails leaves no temporary copy of the value. |
| `GET /admin/secrets` | The stored secrets by name (#88): for each, `kind` (`file`, `link` or `other`; a link is never followed), `modifiedAt` for a file (no size: a secret's length says something about it, #92), the `tokenFile` reference, `usedBy` (the connectors whose `…File` setting reads it, by the store guard's rule) and `gatewayCredential`. Values are never read or returned. |
| `DELETE /admin/secrets/<name>` | Removes a stored secret (#88). Needs the advanced-settings permission (`403`), like replacing one. Refused (`503`) if the config can't be loaded at that moment, since the gateway's own credential files wouldn't be known (#92); storing a secret does the same. Refused (`422`) for the gateway's own credential files (under any name that reaches them), for a name that is a link made on the host (the link and its target are left alone) and for anything that isn't a file; `404` if there's no such secret. Audited. The answer lists `usedBy`, the connectors that lose their token. |
| `GET /admin/permissions` | The advanced-settings permission. `expiresAt` is the expiry that applies: at most one hour after `grantedAt`, whatever the stored file says. |
| `GET /admin/mcp` | The MCP servers an admin has added and the tools allowed on each ([MCP servers](../operations/MCP.md)): `{ servers: [{ id, url, secret?, addedAt, addedBy, tools: [{ name, agentName, description, inputSchema, schemaHash, allowedAt, allowedBy }] }], limits }`. `secret` is a stored secret's name; a token is never shown. Empty on a fresh install. |
| `POST /admin/mcp/servers/<id>` | Adds or changes an MCP server. `<id>` is 1 to 32 lowercase letters, digits and hyphens. Body: `url` (https, a public host, no credentials, query or fragment; private-network hosts and plain http to this machine only with `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1` in the gateway's environment) and optionally `secret`, the name of a stored secret sent to the server as a bearer token, with the same refusals as a provider key (a gateway credential, a connector's token, a link: `422`; not stored: `400`). A value in the body is refused (`400`). At most 10 servers (`409`). Saving the same address keeps the allowed tools; a changed address drops them. Needs the advanced-settings permission (`403`). Audited. |
| `POST /admin/mcp/servers/<id>/discover` | Asks the server for its tools now (12 s limit) and allows none. No body fields. `{ tools: [{ name, agentName, description, inputSchema, schemaHash, allowed, changed? }] }`: `description` and `inputSchema` are exactly what allowing the tool now would pin (control, format, private-use and unassigned characters, variation selectors and blank letters removed; the description cut to 1024 characters, each string in the schema to 300), and `schemaHash` is the sha256 that names that text. A tool that can't be allowed (no object schema, a schema over 16 KiB or nested more than 12 levels, two field names that are the same once cleaned, an unusable name) is listed as `{ name, allowed, unusable: "<why>" }`. A name listed twice is shown once. `changed` is true for an allowed tool whose description or schema on the server no longer matches what was pinned. `424` when the server can't be reached, answers something that isn't MCP, refuses the request, or redirects: the error names the method and the HTTP status or JSON-RPC code, never text the server sent. Needs the advanced-settings permission (the stored token is sent). Audited. |
| `POST /admin/mcp/servers/<id>/tools` | Allows one tool as it was listed: `{ "name": "<the tool's name on the server>", "schemaHash": "<its schemaHash from discover>" }`. The server is asked again; if what it says about the tool no longer has that hash, nothing is pinned (`409`, list the tools again). Otherwise the description and input schema are pinned, cleaned as discover shows them, with that sha256. The agent's name for it is `mcp_<id>_<name>`, sanitized to letters, digits, `_` and `-` and cut to 64 characters; a tool whose name is already taken by another allowed tool is refused (`409`), never renamed. A tool the server doesn't list is `404`; more than 30 tools on a server is `409`; a server that can't be asked is `424`. Needs the advanced-settings permission. Audited with the pinned hash. |
| `POST /admin/mcp/servers/<id>/tools/remove` | Removes one allowed tool: `{ "name": "…" }`. `404` if it isn't allowed. Needs the advanced-settings permission. Audited with the pinned hash. |
| `DELETE /admin/mcp/servers/<id>` | Removes a server and everything allowed on it. The stored secret stays until deleted. `404` if there is none. Needs the advanced-settings permission. Audited. |
| `GET /admin/models` | What onboarding can offer: the provider `presets` (Ollama local and Cloud, LM Studio, an OpenAI-compatible server, each with `needsKey`), the providers already `registered` in Pi's isolated `models.json` (URL credentials masked; auth shown only as `none`, `env: NAME` or `stored key`), Pi's own `providers` and `models` (each model with `input`, what it takes: `["text", "image"]` reads images, `["text"]` doesn't; a model in the isolated `models.json` carries only what was recorded for it, so one registered without that answer has no `input`, #297), and the `enterprise` endpoint kinds with the fields each takes (#126). An enterprise provider is listed with its `kind` and auth `stored credentials`. |
| `POST /admin/providers/<preset>` | Registers a preset in the isolated `models.json`. Body: at most one of `secret` (the name of a secret stored with `POST /admin/secrets`, copied into `models.json` at 0600, escaped so Pi reads it as a literal: a `$` or a leading `!` is never expanded or run) or `env` (a variable whose name ends in `_API_KEY`, stored as a `$VAR` reference); optional `models` (ids; without them the gateway lists `<baseUrl>/models` with the key, reading at most 1 MiB and keeping only plain ids). For the `ollama` preset, a listed model is left out when Ollama itself says it can't chat: `POST <server>/api/show` answers `capabilities` without `completion`, as an embedding model does. A model with no answer, or one that lists no capabilities, is kept; named `models` are registered as given; and if every listed model would be left out, all are kept. A model left out is also removed from what an earlier registration of the provider stored, including one that was named explicitly then. Only the first 100 listed models are asked, within 6 seconds for all of them; a model that wasn't asked, or whose answer is over 2 MiB, is kept. The lookups share one 6-second limit and send no key. Where a key can go: a hosted preset's address (Ollama Cloud) is fixed; a local preset's `baseUrl` may change, but only to loopback, a private network or `.local`, over http(s) with no credentials, query or fragment. A key is never accepted in the body and never echoed. Refused: the gateway's own credentials, by variable name (the defaults included) or by value (the service token or password, the admin credential, or what any configured credential file holds) (`422`); a connector's token file (`422`); a secret that is a symlink (`400`); re-registering a provider that has headers or overrides set on the host (`409`). Keyless local presets get their placeholder key. Needs the advanced-settings permission (`403`). Every refusal and every failed listing (the key was sent) is audited, with the key's source, never its value; listing errors say nothing from the server's reply. OAuth subscription providers are set up in the TUI (`mindstone onboard`). |
| `POST /admin/providers/enterprise/<kind>` | An enterprise model endpoint (#126). `<kind>` is `azure-openai` (Azure OpenAI in Microsoft Foundry: `endpoint`, `models` as deployment names, optional `apiVersion`, `secret`), `bedrock` (Amazon Bedrock: `region`, `models` and a Bedrock API key `bearerTokenSecret`, stored as the provider's key, which Pi sends as Bedrock's bearer token ahead of any `AWS_BEARER_TOKEN_BEDROCK` in the environment; access keys are refused, `400`, since Pi sends a Bedrock provider's stored key as its bearer token), `vertex` (Google Vertex AI: `models`, and either an API key `secret`, or a service account key `serviceAccountSecret` with `project` and `location`) or `enterprise-openai` (an OpenAI-compatible gateway: `baseUrl`, `secret`, optional `headers` of plain text or `{ "secret": "<name>" }`, optional `models`; without them the gateway lists `<baseUrl>/models`, refusing a redirect). Every credential is the name of a secret stored first with `POST /admin/secrets`, with the same refusals as a preset's key (the gateway's own credentials, a connector's token, a link: `422`); a value in the body is refused (`400`). An address must be https to a public host with no credentials, query or fragment: loopback, private, shared and link-local addresses (the cloud metadata address among them), single-label and `.internal`/`.local`/`.corp`-style names are refused (`400`); the gateway host can allow private-network hosts, and plain http to this machine for a test stub, with `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1` in its own environment. A service account key must be a JSON `service_account` key with a private key and a client email, and no other token address or universe domain (`400`; other Google credential types can run a command or fetch a URL); only the service account fields are copied (type, project_id, private_key_id, private_key, client_email, client_id, with Google's token address), to `enterprise-vertex-service-account.json` in Pi's agent dir (0600), which is what Google's client reads, so replacing the secret later changes nothing. A Vertex API key Pi would read as "no key" (`<…>`, `gcp-vertex-credentials`) is refused (`400`): Pi would sign in with the host's own Google login. An API key registration writes no project, location or key file. Writes the provider (`enterprise-azure`, `enterprise-bedrock`, `enterprise-vertex` or `enterprise-openai`) to the isolated `models.json`, replacing any earlier registration of it (nothing from before follows it to a new address), and its key and settings (endpoint, api-version, region, project, location, the key file's path) to Pi's isolated `auth.json` (narrowed to 0600 before each write, since Pi sets that mode only when it creates the file) for that provider only, which Pi reads before the gateway's environment; keys and headers are escaped so Pi reads them as literals. `auth.json` is written first, so a provider never runs on the gateway host's own cloud login. Refused (`409`) when the provider has overrides or a sign-in made on the host. If `models.json` can't be written, `auth.json` and the key file go back to what they were (`409`; `500` if `auth.json` can't be put back). Requests to a registered Azure or gateway address never follow a redirect: chats and Tests from the gateway, `mindstone chat` and the TUI; Pi run on its own (`scripts/pi-agent`) isn't covered. Addresses are checked by name: a public name that resolves to a private address is not caught. Bedrock goes to AWS's own address for the region (the registered `region`, or the region in a model id that is an inference-profile ARN): the gateway, `mindstone chat` and the TUI ignore AWS endpoint settings on the host (`AWS_ENDPOINT_URL*`, `endpoint_url` in the AWS config). This applies to everything they start too, the agent's `bash` tool included. Pi run on its own (`scripts/pi-agent`) isn't covered. Other sign-in options are listed in `GET /admin/models` (`enterprise[].fields`) with `planned: true` and aren't available yet (#140): Microsoft Entra ID or a managed identity for Azure, an IAM role or access keys for Bedrock, and workload identity federation for Vertex. A value for one is refused (`400`, "… isn't available yet"). `200` with `{ providerId, kind, host, modelCount, models }`; no key is echoed. Needs the advanced-settings permission (`403`). Audited with the secret names, never a value. |
| `POST /admin/providers/<providerId>/test` | A live test of a registered provider (#126): one short completion through Pi, exactly as a chat sends it, to `{ "model": "<id>" }` (with or without the `<providerId>/` prefix; the provider's first model otherwise), 12 s limit. `200` with `{ ok: true, model, latencyMs, reply }` or `{ ok: false, model, latencyMs, error }`; a reply with no text (empty, only whitespace or only reasoning) is `ok: false` with `error` `the model returned no text`, plus the stop reason when it was not a plain stop (`the model returned no text (stop reason: length)`), the words a chat uses (#260, #303); the provider's key, header values and secret settings replaced by `[redacted]` in both. Unknown provider `404`; a model it doesn't have `400`. Needs the advanced-settings permission (a test spends tokens). Audited. |
| `DELETE /admin/providers/<enterprise provider>` | Removes an enterprise provider (`enterprise-azure`, `enterprise-bedrock`, `enterprise-vertex`, `enterprise-openai`): its `models.json` entry, its `auth.json` key and settings, and Vertex's key file. The stored secrets stay until deleted. If the key can't be removed from `auth.json` after the provider is, the answer is `500` and says so. Needs the advanced-settings permission. Audited. |
| `GET /admin/auth` | Hosted providers that take an API key (#98): Anthropic, OpenAI, Google Gemini, OpenRouter, Groq, Mistral, DeepSeek, xAI, Cerebras, Together AI, Fireworks, Hugging Face and NVIDIA. Each has `providerId`, `name`, the API-key variable Pi also reads (`env`; for Anthropic, Pi also reads `ANTHROPIC_OAUTH_TOKEN`, which isn't shown) and `auth`: `stored key`, `signed in (OAuth)`, `env: <VAR>` or null. Never a key or a token. If the isolated `auth.json` can't be read or is a symlink, `authError` says so and every `auth` is null. |
| `POST /admin/auth/<providerId>` | `{ "secret": "<stored secret name>" }`: copies a stored secret into Pi's isolated `auth.json` as that provider's API key, escaped so Pi uses it as a literal (Pi resolves `auth.json` keys as templates: a `$` or a leading `!` is never expanded or run). A key is never accepted in the body and never echoed. The read, the check and the write happen under Pi's own lock on `auth.json`, so a token refresh running on the host and this write can't lose each other's change. The wait for that lock is at most 8 seconds; past it the answer is `409` and nothing is changed. Refused: an unknown provider (`404`); anything but `secret` in the body, or a secret that isn't stored (`400`); the gateway's own credentials, by file or by value (the credential in use, and what any configured credential file holds), and a connector's token, by file or by value (`422`); an Anthropic sign-in (OAuth) token offered as an API key, for any provider (`422`); a provider signed in on the host with OAuth, and an `auth.json` that can't be read or is a symlink (`409`). Needs the advanced-settings permission (`403`). Audited with the secret's name, never its value. The stored secret stays until it is deleted. |
| `DELETE /admin/auth/<providerId>` | Removes a provider's stored API key from `auth.json`, under the same lock. Never an OAuth login (`409`); `404` if there is no key. An API key put there on the host (a reference to a variable included) is removed like any other. Needs the permission. Audited. |
| `GET /admin/doctor` | `mindstone doctor` for the Console (#86): `{ report: { ok, checks: [{ id, severity, title, detail }], summary } }`. Pi discovery, the embedding probe and, when learning is on, the background decision model's Test (`memory.learning`, #317 phase 2) get 8 s each (run together), so the answer arrives inside the Console proxy's timeout; a probe that runs out is reported as timed out. Titles and details are masked like config values in text. Paths are shown. |
| `GET /admin/logs?lines=N` | `mindstone gateway logs` for the Console (#86): the last N lines (1 to 500, default 80) of the managed gateway log (`<dataDir>/gateway/gateway.log`), each masked. At most the last 512 KiB is read, and a partial first line is dropped. `{ available: false }` when there's no managed log (the gateway wasn't started by `mindstone gateway start` or the launchd service). |
| `GET /admin/approvals` | Proposed actions held for a decision (#84): pending ones, or every one with `?all=1`, plus the counts. The list carries each action's id, status, kind, connector, summary and decision, never the draft text. A persona's component card (#125: `skill_install`, `workflow_create`, `persona_kb_create`) also carries `parentApprovalId`, its persona card; one action's `GET` carries its `components`, `workflow` or `knowledgebase`. Approving a component card before its persona's is `409 persona_pending`; approving a persona that lists a component that doesn't exist is `422 unknown_component`; a proposed workflow is refused `409 workflow_referenced` / `workflow_exists` or `422 invalid_workflow`; a proposed private KB `409 knowledgebase_exists`; approving a proposed private KB answers with `ingested` (its entry count and `vectors` state, #125 §5, or the ingest error). A component whose persona folder is gone, or is not the one its persona card wrote (a persona removed and made again under the same id; the approved persona's `metadata.json` records its card as `approvalId`), is `409 invalid_persona`, with nothing written; one whose persona was rejected is rejected, `409 persona_rejected`. A card whose persona card no longer exists is `409 persona_missing` (reject it). An approved component workflow answers with whether it joined its persona (`listed`, `note`); a component skill carries the same under `persona`. Rejecting a persona rejects its pending component cards. |
| `GET /admin/approvals/<id>` | One proposed action with its draft (`send`), memory write (`memory`), mutation (`mutation`), proposed persona (`persona`, #105) or proposed skill (`skill`, #104: id, label, description, goal, whenToUse, outputs, safetyNotes, instructions). A persona card (#125) also carries `components` (the existing skills, workflows and shared KBs it lists) and `listedWorkflows` (each listed workflow's `steps`, or `null` if it doesn't exist); a component card carries `parentApprovalId` and its `skill`, `workflow` (`id`, `personaId`, `definition`) or `knowledgebase` (`personaId`, `id`, `name`, `sources` with their text). `<id>` is the full id or a unique prefix of at least 8 characters. |
| `POST /admin/approvals/<id>/approve` | Approves it with the same guards as `mindstone approvals approve`: decided first (an action decided meanwhile is refused), queued at most once, a second approve refused while the first is still running, the decision undone if the queue is locked. A memory write over an existing file needs `{ "force": true }`. Approving a `skill_install` (a skill the agent proposed in chat, #104) installs it directly (an admin's draft of the same id is left alone), and needs the advanced-settings permission (`403`, `code: "advanced"`); replacing an installed skill of the same id needs `force`, except for a persona's new skill (#125), which can never replace one. If the files can't be written, the answer is a `500` (`install_failed`) and the action goes back to pending. Refusals are `409` or `422` with a `code` (`already_decided`, `approve_running`, `changed`, `queue_busy`, `memory_exists`, `skill_exists`, `invalid_skill`, `unsafe_path`, `no_payload`; for a persona's components (#125) also `persona_pending`, `persona_missing`, `persona_rejected`, `invalid_persona`, `unknown_component`, `workflow_exists`, `workflow_referenced`, `invalid_workflow`, `knowledgebase_exists`, `invalid_knowledgebase`) and audited. `decidedBy` is `console:<user id>`. Other kinds need no advanced-settings permission. |
| `POST /admin/approvals/<id>/reject` | Rejects it, with an optional `note` (up to 2000 characters). Refused (`409`, `already_queued`) when a send for it is already queued, since rejecting it wouldn't stop it. |
| `GET /admin/skills` | The Skill Builder (#104): every skill the gateway knows, each with `id`, `label`, `description`, `version` and `source` (`installed`, `draft` or `builtin`). An installed skill is in the owner's prompt from the next message, with every field and its SKILL.md; the prompt holds 24,000 characters of skills, and an installed skill past that is listed by id, label and description only. Installed skills carry `inPrompt`, false for those. An installed skill an admin has disabled (#287) carries `disabled: true` and `inPrompt: false`. If the list of disabled skills (`disabled.json` in the skills directory) can't be read, isn't the expected JSON or is a link, every installed skill is listed as disabled and left out of the prompt until it is fixed or removed, and the answer carries `disabledListError` (no host path). A skill that doesn't load has an `error`, with paths relative to the skills directory. |
| `GET /admin/skills/<id>` | One skill with its fields (`goal`, `whenToUse`, `outputs`, `safetyNotes` among them) and `skillMarkdown`. `?source=installed`, `draft` or `builtin` picks one; without it, the one that applies (installed, then draft, then built-in). Any other `source` is a `400`; no such skill is a `404`. `outline` is true when SKILL.md is only the outline generated from the fields (a draft built without `instructions`), so an editor sends no `instructions` back and the saved draft gets a new outline from the edited fields; otherwise SKILL.md is the instructions, sent back as `instructions` (#287). An installed skill that is disabled carries `disabled: true`. |
| `POST /admin/skills/drafts` | Builds a draft, which does nothing until it is installed. From a built-in: `{ "fromBuiltin": "integration-builder" }`, optionally with `id`, `label`, `description` and `goal` to override it. From scratch: `id` (lowercase letters, digits and hyphens, up to 64), `label`, `description`, and optionally `goal`, `whenToUse`, `outputs` and `safetyNotes` (lists of up to 12) and `instructions` (markdown, up to 16,000 characters; without it the draft gets an outline from the fields). Bad input is a `400`. A draft or installed skill of that id is a `409` unless `{ "force": true }`. A from-scratch draft written over a skill of the same id is a new version of it (#287, the Console's Edit): it keeps that skill's `origin` and `createdAt`, and takes the installed skill's next patch version (`1.3.0` becomes `1.3.1`, and `1.0.0-beta` becomes `1.0.1`, dropping the suffix; a version that doesn't start with `x.y.z`, such as `1.0` or `v1.0.0`, is kept), or, when there is no installed skill that loads, the replaced draft's own version. A new id starts at `0.1.0`, `custom`. No advanced-settings permission needed. Audited. |
| `DELETE /admin/skills/drafts/<id>` | Discards a draft; `404` if there's none. An installed skill is never touched here. Audited. |
| `POST /admin/skills/<id>/install` | Installs the draft `<id>`, making it active. Needs the advanced-settings permission (`403`): an installed skill changes what the agent is told on every owner turn. An installed skill of the same id is a `409` (`code: "skill_exists"`) unless `{ "force": true }`; no such draft is a `404` (`not_found`); a draft that doesn't load is a `422` (`invalid_skill`). Audited. |
| `DELETE /admin/skills/<id>` | Uninstalls the installed skill `<id>` (#117): its installed folder is deleted, so it is out of the owner's prompt from the next turn and `GET /admin/skills` no longer lists it as installed. Needs no advanced-settings permission (installing a skill does; taking one out of the prompt does not). No body. Answers `{ "ok": true, "id": "<id>" }`. Not installed is a `404` (`code: "not_found"`), also for an id that is only a draft or a built-in, and for `drafts`; a skill folder that is a link is a `409` (`unsafe_path`) and is not removed; files that can't be removed are a `500` (`uninstall_failed`); after it some files may already be gone, so the skill can be out of the prompt and listed as installed with an error. An id that is not a skill id (uppercase, a dot, more than 64 characters) is a plain `404` with no `code`. No answer names a host path. Drafts (one of the same id included), other skills and built-ins are not touched; to install the skill again, install a draft of it. A persona that lists the skill keeps its list: the skill is skipped on its turns. Audited (`skill_uninstalled` with the id). Uninstalling a disabled skill takes it off the list of disabled skills, so a skill installed again under that id starts enabled. |
| `POST /admin/skills/<id>/disable` | Disables the installed skill `<id>` (#287). It stays installed (its folder, its files and its row in `GET /admin/skills`, with `disabled: true`), but from the next turn it is out of the owner's prompt, out of the active persona's and any workflow step's skill list, and out of the ids the agent may name in a persona proposal (one that names it is refused with "… that an admin has disabled"). The prompt names disabled skills by id only, so the agent can say a skill is disabled if asked. A turn whose persona or workflow step lists a disabled skill records `skillsDisabled` and a `skillsDisabledNote` in its `personaComponents`; `GET /admin/personas/<id>` and `GET /admin/workflows/<id>` carry `disabledSkills`. Built-in skills are never in the prompt unless installed, so only installed skills can be disabled. Needs no advanced-settings permission (it only takes a skill out of the prompt, as uninstalling does). No body. Answers `{ "ok": true, "id": "<id>", "disabled": true }`; disabling a disabled skill answers the same and is audited with `unchanged: true`. Not installed is a `404` (`code: "not_found"`), also for an id that is only a draft or a built-in, and for `drafts`; an id that is not a skill id is a plain `404`. A list of disabled skills that can't be read is a `409` (`list_unreadable`) and is not rewritten (rewriting it would bring back every skill it held); one that can't be written is a `500` (`write_failed`). The list is `<skills dir>/disabled.json`, outside the config, so a config patch can't change it. Replacing a disabled skill (installing a draft of the same id with `force`, or approving a proposal over it) keeps it disabled. Audited (`skill_disabled` with the id). |
| `POST /admin/skills/<id>/enable` | Enables a disabled skill: it is back in the owner's prompt and in the skill lists that name it from the next turn. Needs the advanced-settings permission (`403`, `code: "advanced"`), as installing does, since it changes what the agent is told on every owner turn. No body. Answers `{ "ok": true, "id": "<id>", "disabled": false }`; enabling a skill that isn't disabled answers the same and is audited with `unchanged: true`. The same `404`, `409` and `500` as disable. Audited (`skill_enabled` with the id). |
| `POST /admin/permissions/advanced` | `{ "enabled": true, "confirm": "enable advanced settings" }` grants it for one hour (the phrase is compared after trimming, collapsing whitespace and lowercasing, so capitals and stray spaces are fine; the words must match exactly) (it runs from `grantedAt` for at most an hour, and a `grantedAt` in the future isn't honoured); `{ "enabled": false }` revokes it early. It lives in `<dataDir>/admin/permissions.json`, not in config, so a config patch can't grant it. |
| `POST /admin/onboarding/complete` | Finishes the Console's setup the way `mindstone onboard` does (#102): writes the `onboarding` record (the persona's profile, `identity.mode` `defer` unless already set) and the default agent's `IDENTITY.md`/`USER.md` first-activation scaffold. The user's own words (purpose, project context, context) go in `USER.md` only, since non-owner turns also get `IDENTITY.md`. Body: optional `purpose` (up to 2000 characters), `userContext` (4000) and `projectContext` (2000), the user's own words. An initializer placeholder file is replaced and kept as `.pre-onboarding-placeholder.bak`; any other existing file is kept. Returns `identity` and `user` as `created` or `kept`, never a path. The files are written before the config, so a scaffold that can't be written is refused (`409`) and setup doesn't count as finished. Needs the advanced-settings permission (`403`) and a provider and a persona first (`409`). Audited. |
| `GET /admin/user` | What the agent knows about the owner (#140): the default agent's `USER.md`, the file the agent reads (its `userPath`, relative to the config). `{ exists, bytes, etag, markdown }`; a file over 64 KiB is `tooLarge: true` with `maxBytes` and no `markdown`; never a path. `409` when the default agent has no `userPath`, or it isn't a plain file named `USER.md` under the `agents/` folder next to the config (a path elsewhere, such as a stored secret; a symbolic or hard link as the file; a linked folder on the way, the `agents` folder included), or it is over 8 MiB. |
| `PATCH /admin/user` | Replaces the default agent's `USER.md` whole (#140): `{ markdown }`, at most 64 KiB, no C0 or C1 control characters but newline, CR and tab (`400`, `413`). Needs the strong etag read with it as `If-Match` (`428` without one, with `*` or with a weak etag; `412` when the file changed since it was read, which the agent can do too). Etags are keyed per gateway process, so one read before a restart gets a `412`. The same file rules as `GET` (`409`). Written atomically, keeping the file's mode (a new file is 0600). Needs the advanced-settings permission (`403`). Audited with the size, never the text. |
| `POST /admin/memory/check` | A live embed with a candidate embedding provider before it is saved (#102): `{ "embeddingProvider": "ollama:<model>" }` (or `openai:` / `openai-compatible:`, which use the key and address set on the gateway host, or `enterprise-azure:<deployment>` / `enterprise-openai:<model>`, which embed through that registered enterprise endpoint with its own address and key, redirects refused, the key redacted from an error, #126). `200` with `{ ok: true, providerId, model, dimensions }`, or `{ ok: false, error, missingModel }` where `missingModel` says an Ollama model needs downloading. 50 s limit; the embed itself gets 45 s, since the first one may load the model. Needs the advanced-settings permission. Audited. A passing check also returns `index: { embedded, otherModel, skipped }` (#140, #170): how many memory chunks have a vector, how many of those another embedding model made (or one that wasn't recorded) and are still to be embedded again with this one, and how many this model refused on their own three or more times, at least 10 minutes apart (`MEMORY_EMBED_SKIP_AFTER`), which are skipped and found by their words, and tried again a day after the last refusal. Each chunk records the model that embedded it (`<provider id>:<model>`); recall only compares a query with chunks the same model embedded, and finds the others by their words until they are embedded again with the saved model: after a turn's index update, a background run embeds up to 128 of the others again, 4 a request and none while a chat turn runs, one run at a time (#157), and `mindstone memory backfill --embed` does them all. |
| `POST /admin/memory/pull` | Downloads an Ollama model (`{ "model": "<name>[:tag]" }` or `namespace/name[:tag]`, from Ollama's default registry only: no host, no `..`) through Ollama's `/api/pull` at the embedding address, so a missing embedding model doesn't need a terminal (#102). Only the model the last `memory/check` reported missing can be pulled (`409` otherwise). `200` with `{ ok: true }` or `{ ok: false, error }`, the headers sent at once and a newline every 10 s before the JSON while the download runs, so a client's fetch doesn't give up after 5 minutes (#145); the gateway streams the download from Ollama. One download at a time (`409`); 15-minute limit; a client that disconnects stops the download. Needs the advanced-settings permission. Audited. |
| `GET /admin/memory/learned` | "What I learned" (#317 phase 2): memories the agent learned from the owner's own chats and that are still in memory, newest first. `?limit=` (1 to 100, default 20) and `?before=<id>` (the previous page's last id); `400` for any other value. `{ ok: true, items: [{ id, kind, lesson, importance, excerpt, created, conversationId }], next? }`: `kind` is `fact`, `preference`, `decision`, `correction`, `lesson` or `open_thread` (`lesson` is true for `correction` and `lesson`: both are lessons for the agent), `excerpt` is the memory's text (masked, at most 200 characters), `conversationId` is the conversation it came from (the Console's conversation id, else the session key), and `next` is given when more remain. An undone memory is not listed. No advanced permission. |
| `POST /admin/memory/learned/<id>/undo` | Takes a learned memory out of memory (#317 phase 2): its file moves from `<memoryDir>/learned/YYYY/MM/<id>.md` to `<memoryDir>/learned/.undone/YYYY/MM/<id>.md` (the record is kept; discovery skips dot folders) and it leaves the recall index in the same request, so the list and recall stop showing it at once. `<id>` must be a learned memory's id (`YYYYMMDDTHHMMSSmmmZ-`, its UTC creation time to the millisecond, and 8 lowercase hex digits), which names its file exactly: anything else, an encoded `..` included, is `400`. `404` for no such memory, `409` when it was already undone. `{ ok: true, id, undone: true }`. If the index can't be updated, or holds no source for it, the file is put back and the answer is `503` (nothing was undone). No advanced permission: removing is free. Audited (`memory_learned_undone`, with the id and kind; refusals as `refused`). |
| `GET /admin/memory/working-note` | One conversation's working note (#317 phase 2, PR 2; #201): `?sessionKey=<the conversation's session key>` (one line, at most 512 characters; `400` otherwise). `{ ok: true, sessionKey, exists, enabled, items: [{ id, class, text, source_entry_ids, answer: { class, importance }, models: { decision, writer }, created, expires }], pending, updatedAt? }`: `class` is `rule`, `decision`, `task` or `fact`; `text` is one line of at most 200 characters, written from the cited owner messages and masked; `source_entry_ids` are the owner messages' transcript entry ids; `pending` is how many owner messages wait for the next update; `exists` is false for a conversation with no note (`items` is then `[]`); `enabled` says whether the note runs (`memory.learning.enabled` and `memory.workingNote.enabled` both not false, and `routing.backgroundDecisionModel` set: learning off turns the note off too). Items include any that have expired but not yet been dropped by an update (compare `expires`). `corrupt: true` (with `exists: true` and `items: []`) when the file doesn't parse or names no conversation: this route changes nothing, so the file stays where it is until the conversation's next turn or update sets it aside. `503` when the file can't be read (another conversation's file under this name, or not a plain file). Read-only; no advanced permission. Design: `docs/refactor/MEMORY_STRATEGY.md`, "Working note". |
| `GET /admin/personas` | The personas and the active one (#105): `{ active, personas: [{ id, name, description, version }] }` (a persona that can't be loaded says so, without its path). Approving a `persona_create` approval writes `personas/<id>/` and adds it to this list without making it active (`409` `persona_exists` if the id or anything at that path exists; `409` `persona_referenced` if the config already uses the id as `personas.active`, in a persona route rule or in a workflow step, since it would then answer with no switch; either way the approval stays pending; `422` `no_personas_dir`). Switching to it is a separate `PATCH /admin/config/personas { active }`; a persona route rule that matches a chat still wins over the active persona. |
| `GET /admin/personas/<id>` | One persona for the editor (#125): `name`, `description`, `version`, `personaMarkdown`, `safetyMarkdown`, its `skills`, `workflows` and `knowledgebases` (global collections), `privateKnowledgebases` (id, name, indexed, entry and source counts, never a path) and whether it is `active`. `disabledSkills` names the listed skills an admin has disabled (#287): they stay in `skills` and are left out of its turns. `404` for an id not on disk under exactly that name, a persona folder that is a link, or one that doesn't load. |
| `POST /admin/personas` | Creates a persona (#125): `{ id, name, personaMarkdown, description?, skills?, workflows?, knowledgebases? }`. `id` is 1 to 40 lowercase letters, digits and hyphens; `name` up to 60 and `description` up to 300 characters on one line; `personaMarkdown` up to 20,000 characters. Every listed skill must be installed, every workflow must load, every KB must be a global collection (`422` `unknown_component`). An id already on disk in any case is `409` `persona_exists`; an id the config uses (`personas.active`, a route rule, a workflow step) is `409` `persona_referenced`, as for an approval. Unknown fields are a `400`. Written to a staging folder and moved into place. **Never makes the persona active.** No advanced-settings permission needed. Audited. |
| `PATCH /admin/personas/<id>` | Edits a persona (#125): any of `name`, `description`, `personaMarkdown`, `skills`, `workflows`, `knowledgebases`, checked as for a create. A list replaces the one on disk; an empty list removes it (the persona then uses every installed skill, every global collection, no workflows of its own). The id can't change. An edit to the active persona applies from its next turn; the response says `active`. `404` for a persona not on disk or a link. Audited. |
| `GET /admin/workflows` | The workflows and `workflows.active` (#125): `{ id, name, description, version, stepCount }` each. |
| `GET /admin/workflows/<id>` | One workflow (#125): `{ id, workflow }`, where `workflow` holds `name`, `description`, `version` and `steps` in exactly the shape `PATCH` takes (only the fields each step kind allows, no empty lists), so an editor can send back what it read. `disabledSkills` names the step skills an admin has disabled (#287), which no step loads. |
| `POST /admin/workflows` | Creates a workflow (#125): `{ id, name?, description?, version?, steps }`, checked strictly: unknown keys anywhere are refused; each step has a unique `id` and `kind` `route` or `gate`; a route step may have `when`, `personaId`, `skills`, `knowledgebases`; a gate step has exactly one of `gate.personaLoadable` or `gate.condition`, optional `retry.maxAttempts` (1 to 5) and `onFail` (`stop` or `continue`); a condition needs at least one non-empty field (an empty `when`, condition field or gate would match every turn); a persona named by a step must exist on disk under exactly that id and load; a route step's `skills` must be installed (its `knowledgebases` aren't checked here; a turn records ids that match nothing). At most 20 steps. `400` `invalid_workflow` with the reason. `409` `workflow_exists` for an id already on disk in any case; `409` `workflow_referenced` for an id the config already runs (`workflows.active`, a route rule) or a persona already lists, since it would take effect on save. Audited. |
| `PATCH /admin/workflows/<id>` | Replaces a workflow's definition (#125): the body is the whole new definition (`name?`, `description?`, `version?`, `steps`), checked as for a create. `404` if there is none. Audited. |
| `GET /admin/knowledgebases` | The global knowledge-base collections, for the persona editor (#125): id, name, description, version, `indexed`, entry and source counts. A KB the gateway is embedding again after a model switch also carries `reembed` (#158): `failures` that counted, `nextAttemptAt` or `gaveUp: true`, and the last fixed `reason`, shown only while the KB is still stale for the install's model; a persona's private KB lists carry the same. Creating one is done on the host, except `documents`, which its first uploaded document makes (below). |
| `POST /admin/knowledgebases/<id>/reembed` | Clears a shared KB's re-embed state (#158) (`<id>` is the KB's folder name as `GET /admin/knowledgebases` lists it, percent-encoded as one path segment: spaces, `#`, `?` and non-ASCII letters included, #166), so the next owner chat embeds it again: the retry after a give-up, once the embedder is fixed. `{}` body; `404` for no such KB: the name must be a folder the list shows, matched exactly (case included), so never a dot folder, a linked folder, a path, a NUL or bad encoding; `409 reset_failed` when a readable state file (for any model) can't be removed (a read-only folder; a folder named `reembed.json` is ignored when read, so it doesn't count). A reset while a scan or an attempt is running wins: the scan doesn't pause after it, and the attempt records no failure or wait (#166); audited as `kb_reembed_reset`. A persona's own KB: `POST /admin/personas/<persona>/knowledgebases/<kb>/reembed` (a linked KB is `404`). |
| `GET /admin/knowledgebases/documents/sources` | The agent's own documents (#279): the shared knowledge base `documents`, in the shape `GET /admin/personas/<id>/knowledgebases/<kb>/sources` answers (`sources`, `documents`, `index`, `limits`), plus `exists`. Before the first upload, and whenever there is no `documents` folder: `200` with `exists: false`, `documents: []`, `sources: { text: [], urls: [] }`, `index: { state: "ready", entryCount: 0 }` and `limits`; nothing is created by asking. Otherwise `exists: true`, also for a knowledge base emptied by removing its last document. `422` `invalid_knowledgebase`, in plain words with no host path, when `documents` is not a real folder named exactly that inside the knowledge bases folder, when it, its `kb.json`, a generated file, its `sources` folder or anything under `sources/` is a link, or when its `kb.json` can't be read or names another `id`. Only the id `documents` is served: the same path under another id is a `404`. Guide: `docs/operations/KNOWLEDGEBASES.md`. |
| `POST /admin/knowledgebases/documents/sources` | Uploads one document into the shared knowledge base `documents` (#279): `{ kind: "document", title, content }`, answered and refused as the private route with `kind: "document"` is (`201` `{ ok, document: { id, title, size, addedAt, uploaded: true }, index: { state: "indexing" } }`; `415` `unsupported_type`, `400` `invalid_document`, `not_text` and `empty_document`, `413` `too_large` and `request_too_large`, `409` `too_many_documents`, `knowledgebase_full` and `document_exists`), with the same limits and the same background indexing. The first accepted upload makes the knowledge base (a `kb.json` with the id `documents` and the name "Documents"), and the knowledge bases folder if it is missing; a refused upload leaves no new knowledge base behind. Any other `kind`, or none, is `400` `unsupported_kind`: pasted text and URL sources are not taken here. `422` `invalid_knowledgebase` as for the list, and for a `documents` knowledge base made on the host whose `kb.json` declares external sources. No advanced-settings permission. Audited as `kb_document_added` with the document id, its size and the title's length, never the text or the title. |
| `DELETE /admin/knowledgebases/documents/sources/<document id>` | Removes an uploaded document from the shared knowledge base `documents` (#279), then indexes it again in the background: `200` `{ ok, removed: { id }, index: { state: "indexing" } }`. No body. `404` `not_found` for an id the knowledge base does not list, or when there is no knowledge base yet; `409` `not_uploaded` for a file placed on the host; `422` `invalid_knowledgebase` as for the list. The removed document is not recalled from the next turn on, before the background run has made the index again. When the last document goes, the index and vectors are removed and the empty knowledge base stays. Audited as `kb_document_removed`. |
| `GET /admin/personas/<id>/knowledgebases` | The persona's private KBs (#125), in the same shape. |
| `POST /admin/personas/<id>/knowledgebases` | Creates a private KB (#125): `{ id, name?, description? }`, `id` 1 to 40 lowercase letters, digits and hyphens (`409` `knowledgebase_exists` for one on disk in any case). Refused (`404`/`422`) for a persona folder or `knowledgebases` folder that is a link. Audited. |
| `GET /admin/personas/<id>/knowledgebases/<kb>/sources` | Its sources (#125): `sources: { text: [names], urls: [{ id, url, refreshMs? }] }`, with a credential in a URL (a query value, a secret-looking path segment) masked; `text` names every markdown file directly under `sources/`, an uploaded document by its generated id. Also (#279) `documents: [{ id, title, size, addedAt, uploaded, parts }]`, every markdown file under `sources/`, newest first: an uploaded document has its generated id, its original file name as `title`, the bytes of its own text as `size` and `uploaded: true`; any other file has its path under `sources/` as `id` and `title`, its last change as `addedAt` and `uploaded: false`; `parts` is the index entries the document has now (0 while it is not indexed). `index: { state, message?, entryCount, indexedAt?, partial? }`, where `entryCount` is the number of index entries (one for each part of an uploaded document, one for each section of any other source) and `state` is `indexing` (a background run is waiting or going), `ready`, or `error` (a failed run, documents the index does not hold as they are now, a KB past its limit of entries). `message`, in plain words with no host path, comes with `error` and can come with `ready`: a KB whose documents are all indexed but which has no usable vectors (no embedding provider, or one that failed) is `ready`, and the message says the documents are found by matching words only. When the list finds uploaded documents the index does not hold as they are now and no run is waiting or going (a gateway restart before the run), it queues the run and answers `indexing`; at most once in five minutes for a KB, and not within five minutes of a failed run. `partial`, present only when the KB is past its limit of entries, is `{ maxParts, documents: [{ id, title, parts, indexedParts }] }`: each uploaded document that is not indexed whole, with how many parts it has and how many are indexed; the parts that are not indexed are not recalled. `limits: { maxDocumentBytes, maxDocuments, maxTotalBytes, maxRequestBytes, maxTitleChars, acceptedTypes, maxPartChars, maxParts }` (5 MiB a document, 200 documents and 5 MiB a KB, 1,500 characters a part, 7,000 index entries a KB). `404` for no such persona or KB, `422` for a KB with a link in it. |
| `POST /admin/personas/<id>/knowledgebases/<kb>/sources` | Adds a source (#125). `{ kind: "text", name, text }` writes `sources/<name>.md` (markdown up to 60,000 characters, in a request of at most 256 KB; a new name only, `409` `source_exists`). `{ kind: "url", name, url, refreshMs? }` adds an http(s) URL, fetched at the next ingest; **it needs the advanced-settings permission** (`403`), since the gateway host fetches it. A URL with a user name or password, or on this machine or a private network (loopback in any spelling, private, shared and link-local ranges including the metadata address, single-label and intranet names), is refused (`400`); the gateway host's own environment can widen that (`MINDSTONE_KB_PRIVATE_HOSTS`, see `docs/operations/KNOWLEDGEBASES.md`). It is stored as parsed. At most 100 sources, 10 of them URLs (`409` `too_many_sources`). Nothing is indexed until an ingest. A KB with a link in it is `422`. Audited. |
| `POST /admin/personas/<id>/knowledgebases/<kb>/sources` with `kind: "document"` | Uploads one document (#279): `{ kind: "document", title, content }`, where `title` is the file's name and `content` its text as UTF-8. No advanced-settings permission. `201` `{ ok, document: { id, title, size, addedAt, uploaded: true }, index: { state: "indexing" } }`; the KB is then indexed in the background (see the list route for the state), the document as parts of at most 1,500 characters that hold all of its text, each recalled whole and cited by the title and its place. It is stored in the KB's `sources/` under a generated name (`doc-<time>-<random>.md`), created exclusively, with the cleaned file name as its title and the text as sent (a byte order mark at its start is left out, and not counted in `size`). Refused: a name that does not end in `.md` or `.txt` (`415` `unsupported_type`, the message names both); a missing or unusable name, a missing `content` or an unknown field (`400` `invalid_document`); a NUL character, an unpaired surrogate or a body that is not valid UTF-8 (`400` `not_text`); an empty file (`400` `empty_document`); more than 5 MiB of text (`413` `too_large`); a request over 12 MiB (`413` `request_too_large`, decided from the declared length or while reading, and the connection is closed); a KB that already holds 200 documents (`409` `too_many_documents`) or would pass 5 MiB (`409` `knowledgebase_full`); a title already in the KB, compared without case (`409` `document_exists`); no such persona or KB (`404`); a KB with a link in it, its `sources` folder included (`422`). Audited with the document id, its size and the title's length, never the text or the title. Guide: `docs/operations/KNOWLEDGEBASES.md`. |
| `DELETE /admin/personas/<id>/knowledgebases/<kb>/sources/<document id>` | Removes an uploaded document (#279) by the `id` the list gives, then indexes the KB again in the background: `200` `{ ok, removed: { id }, index: { state: "indexing" } }`. No body. `404` `not_found` for an id the KB does not list (a path as an id is never used as one), or no such persona or KB; `409` `not_uploaded` for a file that was put under `sources/` another way (on the host, or as pasted text), which this route never removes; `422` for a KB with a link in it. The removed document is not recalled from the next turn on, before the background run has made the index again. When the last document goes and the KB has no URL sources, its index and vectors are removed. Audited. |
| `POST /admin/personas/<id>/knowledgebases/<kb>/ingest` | Indexes the private KB (#125), fetching its URL sources now (20 s and 5 MB per source, after decompression). Each fetch is held to public hosts, by name and by every resolved address, connects only to the checked addresses, and follows at most 5 redirects, each checked again; a page must be HTML, markdown or plain text with no NUL bytes (see `docs/operations/KNOWLEDGEBASES.md`). A refused host, a failed fetch or a non-text page is `422` `ingest_failed` with a general reason and no redirect target. A KB with URL sources needs the advanced-settings permission to ingest, whoever added them (`403`), and more than 10 URL sources is `422` `too_many_sources`. One ingest per KB at a time (`409` `ingest_running`), two at most across the gateway (`409` `ingest_busy`); it doesn't hold up other admin writes. The index, citations, recall text and errors carry a URL's written form: no user name or password, no query or fragment (shown as `?…`), no matrix parameters, and a path segment that may be a credential written as `***`. The fetched address is the stored one. A link anywhere in the KB, or a folder source, fails the ingest (`422` `ingest_failed`, with the reason and no host path). Each entry is then embedded with the install's embedder (#125 §5): `200` `{ ok, knowledgebase: { id, entryCount, sourceCount, vectors } }`, where `vectors` is `{ state: "ready", dimension, count }`, or `{ state: "missing", reason }` when there is no embedder, it failed or it took over 120 s; the ingest succeeds either way and recall then uses word match for this KB. Audited. |
| `POST /admin/restart` | Restarts the gateway (#90) when a supervisor is declared (`MINDSTONE_AGENT_SUPERVISOR`: `launchd`, `managed`, `systemd` or `docker`) and confirmed by evidence: `202`, then a capped graceful shutdown and exit 75 (or, for `managed`, a helper that starts it again). `409` with the host command when none is declared or the evidence doesn't match, `409` while one is under way, `429` after 5 in 10 minutes. Audited. See `docs/operations/GATEWAY_RESTART.md`. |
| `GET /admin/updates` | Release checks (#322): this install's version (`current.version`), the check settings, and the newest MindStone-Agent release the last check saw (`latest`, with its notes and the tested Console version), `updateAvailable` and `error`. Read-only. See `docs/operations/UPDATES.md`. |
| `POST /admin/updates/check` | Checks GitHub's releases API now and answers as `GET /admin/updates`. `409` when `updates.check` is false (no request is made). Audited. |

**Advanced settings (default deny).** Without the advanced-settings permission, a patch may make only these changes, and only with values that pass their check:

- `routing`: `mode` (placeholder, mock, pi, pi-session), `defaultModel`, `defaultAgentId`, `mock.responsePrefix`;
- `agents.<id>`: `id`, `defaultModel`, `contextWindowTokens` (1,024 to 10 million), `profileId`, `description` (see below);
- `memory`: `vectorStore`, the `recall` tuning numbers (bounded), `index` (`enabled`, `maxPromptTokens`), `invariants.maxPromptTokens`, and turning `invariants` on;
- `channels.<id>`, narrowing only: turning a channel off; removing senders from `allowedSenders` (removing the list lets nobody in); removing chats or guilds from `allowedChats` and `allowedGuilds` (the list can't be emptied or removed, since a missing list lets every chat in); turning `respondWithoutMention` off; the poll and reconnect intervals and `maxBodyChars` (bounded);
- `usage.prices` (the price table, checked entry by entry), and `usage.retentionDays` only to remove it (keep everything) or to make it longer: setting or shortening a retention period deletes usage history, so it needs the permission;
- `session.mode`, `contextManagement` (mode, bounded percentages and token counts, `minRecentMessages`, and its switches), the `gateway.http` endpoint switches, `personas.active` and `workflows.active` (plain ids), `knowledgebases.recall.enabled`, and the `onboarding` preferences and identity (enum fields only take their listed values; notes are free text).

Everything else needs the permission. That includes turning `memory.autoRecall` back on after it was turned off, and removing the key, since recall is on when the key is absent (#106). Turning it off is free. Recall reaches the owner's memory files, which a tenant run can still see until the recall-scope decision (#71); the owner's chat transcripts are kept from tenant runs. environment-variable references (`*Env`), URLs, paths and directories, the embedding provider, `memory.transcripts.includeNonOwner`, turning the always-on rules (`invariants`) off, Pi's built-in tools (`routing.pi.builtinTools`, `routing.pi.gatewayBuiltinTools`) and switches (`routing.pi.trustProjectResources` among them), the sandbox (`sandbox.*`), `workspace`, `packs`, `skills` and the rest of `gateway`. It also includes anything that lets someone new reach the agent: creating a channel (unless it is created with `enabled: false`), enabling one, adding a sender, chat or guild, a channel `tokenFile`, answering without a mention, changing the trigger prefix, and `ownerSenders`. Such a patch is a `403` listing each field.

**An agent's description.** `agents.<id>.description` is one line of display text: a client can show it under the agent's name in its menu. Everyone who can see the agent in that menu can read it, so nothing private belongs in it. It is not part of the agent's prompt. A value is accepted when it is a string that, once trimmed, has at most 160 characters, and that holds none of these anywhere in it (at either end included): a control character (tab, newline and carriage return among them), a format character (zero-width, bidirectional and tag characters and the soft hyphen; the zero-width joiner is one, so an emoji built from several joined ones is refused), an unpaired surrogate, a line or paragraph separator, one of a few letters that render as nothing, or a run of five or more combining marks. A value that is empty or only spaces is accepted, stored as written and published as no description. Without the advanced-settings permission, any other value, one that isn't a string included, is refused like any other value that fails its check: a `403` naming the field, and nothing is written. A description that looks like it holds a credential (`password=…`) is masked in `GET /admin/config` and published in full by `GET /admin/status`, and changing it afterwards needs the permission; remove it with `null` first. With the permission such a value is written as sent, and status leaves it out, as it does for a value edited by hand on the host. `null` removes the key; an empty string is stored as written and published as no description. `GET /admin/status` returns the trimmed text.

The permission lasts one hour from when it is granted. Editable sections: agents, channels, contextManagement, gateway, knowledgebases, memory, observability, onboarding, packs, personas, routing, session, skills, usage, workflows and workspace.

### Usage and cost report (#323)

Every model call the gateway makes is one row in an append-only ledger, `<dataDir>/usage/usage.sqlite`: a chat reply, each tool round, a delegated child's calls, a title, a summary, a compaction, a memory or knowledge-base embedding, a recall embedding, the background decision and writer, the vision describer, and a provider Test. A row holds counts and metadata only, never message text: the time, the user (the forwarded Console user id, never a request body's `user` field, and `owner` for the owner's own client; `<channel>:<sender>` for a connector; `system` for background re-embedding), the audience (`owner`, `non_owner`, `tenant`, `system`), the agent and persona, the conversation (the Console's conversation id, else the owner's session key, or for anyone else `session:` and a hash of it), the turn's run id and a delegated child's parent run id, the provider, model and deployment (an Azure model's deployment name), input tokens (not from cache), output tokens (reasoning included), cached tokens (read from the provider's cache), cache-write tokens and reasoning tokens as the provider reports them, `estimated` when the provider reported none and the gateway estimated them (about 4 characters a token), the purpose, the names of the tools the model called in that round (never their arguments; a name the turn didn't offer, which is text the model wrote, is recorded as `unknown_tool`), the stop reason and the duration. A call that broke off with no counts (a request that failed before the provider answered) is not recorded. An id that doesn't look like one (whitespace, also once URL-decoded, a control character, or over 128 characters: an OpenAI `user` field holding words, say) is stored as `h:` and a hash of itself.

Purposes: `chat_reply`, `tool_round`, `delegate_child`, `title`, `summary`, `compaction`, `memory_embed`, `memory_recall`, `kb_embed`, `kb_recall`, `embed_probe`, `memory_decision`, `memory_writer`, `working_note_decision`, `working_note_writer`, `vision_describe`, `provider_test` (`skill_builder` is reserved: the Skill Builder makes no model call of its own today).

**Prices.** `usage.prices` in the config, a list edited with `PATCH /admin/config/usage` (no advanced permission): `{ model: "<provider>/<model>", input, output, cached?, cacheWrite?, source, asOf: "YYYY-MM-DD", referencePrice? }`, prices in USD per million tokens. `cached` and `cacheWrite` default to the `input` price. There are no built-in prices: a model with no entry is unpriced and its cost is `null`. `referencePrice: true` marks a subscription or local model's entry: its cost is reported as `referenceCost` (a would-be cost), never added to `cost`. Costs are worked out when read, from the table as it is then. `usage.retentionDays` (a whole number from 1 to 36,500) deletes older rows, hourly; absent, everything is kept.

**Who sees what.** These routes take the gateway credential and the admin credential like the rest of the admin API, but **any** forwarded role: an `admin` sees every user's usage (`scope: "all"`); any other role sees only its own (`scope: "own"`, held to `x-mindstone-user-id` server side, `400` without one), never a persona or a session key, and naming another `user` is `403`. A conversation with none of the caller's calls is `404`.

Filters (every route): `from` (inclusive) and `to` (exclusive; a bare `YYYY-MM-DD` means the end of that day), ISO dates or times; `user`, `agent`, `model` (`<provider>/<model>`), `purpose`, `conversation`. An unknown purpose, a bad date or a bad cursor is `400`.

Totals, everywhere they appear: `{ calls, inputTokens, outputTokens, cachedTokens, cacheWriteTokens, reasoningTokens, totalTokens, estimatedCalls, cost, referenceCost, unpricedCalls, pricing }`, where `totalTokens` is input + output + cached + cache-write, `cost` and `referenceCost` are USD or `null`, and `pricing` is `priced`, `partial`, `unpriced` or `none`.

A call: `{ id, at, userId, audience, agentId, personaId, conversationId, sessionKey, runId, parentRunId, provider, model, deployment, purpose, inputTokens, outputTokens, cachedTokens, cacheWriteTokens, reasoningTokens, totalTokens, estimated, toolNames, stopReason, durationMs, cost, referenceCost, pricing }` (`model` is `<provider>/<model>`; `pricing` is `priced`, `reference` or `unpriced`; a non-admin's calls have no `personaId` or `sessionKey`).

| Endpoint | What it does |
|---|---|
| `GET /admin/usage/summary` | `{ ok, scope, currency: "USD", filter, totals }`, and with `groupBy` (`day`, `user`, `agent`, `model`, `purpose` or `conversation`) `groupBy`, `groups: [{ key, ...totals }]` and `next` (a cursor, while more remain). `sort`: `cost` (the default, then tokens; top-N most expensive chats is `groupBy=conversation`), `tokens`, or `key` (the default for `day`, newest first). `limit` 1 to 500 (default 50), `cursor` from the previous page. |
| `GET /admin/usage/conversations/<id>` | One conversation's usage: `{ ok, scope, currency, conversationId, totals, turns, other }`. `turns: [{ runId, at, agentId, personaId (admin only), userId, totals, calls, children }]`, oldest first: `calls` are the turn's own (its replies and tool rounds, and what ran for it: recall embeddings, the index update, compaction, vision, the background decision and writer), `children: [{ runId, at, agentId, totals, calls }]` its delegated children; the turn's `totals` include its children. `other` holds calls with no turn (titles, summaries). |
| `GET /admin/usage/export.csv` | The same filters as CSV (`text/csv`, `content-disposition: attachment`): one line per call, oldest first, with the call's fields in snake case plus `cost_usd`, `reference_cost_usd` and `pricing` (a non-admin's has no `persona` column); with `groupBy`, one line per group with its totals. At most 100,000 lines (`x-mindstone-usage-truncated: true` past that); `x-mindstone-usage-rows` gives the count. A field starting with `=`, `+`, `-` or `@` is prefixed with `'`. Audited (`usage_exported`, with the filter and row count). |
| `GET /admin/usage/models` | The models seen (within the filters), for filling in the price table: `{ ok, scope, currency, models: [{ model, provider, calls, lastAt, price, pricing }] }`, `price` being the table's entry or `null`. |

