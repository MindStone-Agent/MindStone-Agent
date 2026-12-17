# Context management: auto-compact vs sliding window

MindStone-Agent supports two context-management modes. They are related but not equivalent.

MindStone’s continuity premise is a single shared, append-only JSONL session/transcript across channels. `sliding_window` is the primary live-context policy. `auto_compact` is secondary/fallback behavior for substrates that require summarization under context pressure. In both modes, pruning and compaction affect only the live prompt/session context; they must never delete transcript entries, split continuity by channel, or promote a compaction summary/handoff into durable memory by itself.

MindStone-Agent uses the canonical single-session key shape `agent:<agentId>:<mainKey>`. The default is `agent:default:main`. The legacy early-rebuild alias `mindstone` canonicalizes to `agent:default:main` for compatibility.

## `auto_compact`

`auto_compact` matches the Pi/Claude-style flow used by MS4PI:

1. Watch context utilization.
2. Before the compaction danger zone, prompt/write a checkpoint and rich handoff according to policy.
3. Native substrate compaction summarizes older context.
4. The next turn replays the handoff and resumes continuity.
5. Transcript archive/indexing preserves full texture outside the prompt window.

This mode is appropriate for substrates that do not expose or do not want live prompt-window pruning. It is not MindStone-Agent's first-choice continuity model.

Config shape:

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

For native Pi compaction, `compactTargetPercent` maps to `reserveTokens` using:

```text
reserveTokens = contextWindow * (1 - compactTargetPercent / 100)
```

Current first-pass runtime behavior:

- When utilization reaches `checkpointWarningPercent`, Gateway records an `auto_compact_warning` transcript event.
- When utilization reaches `compactTargetPercent`, Gateway records an `auto_compact_required` transcript event.
- The event includes token counts, utilization, warning/target thresholds, `keepRecentTokens`, computed `reserveTokens`, and the recommended action.
- If `emergencyAutoHandoff` is enabled and the required threshold is reached, Gateway writes a local emergency handoff artifact and appends a compact checkpoint entry to runtime `LOG.md`.
- The current handoff is written to `transcripts/.handoff.md` and may be overwritten by the next compaction boundary; durable continuity belongs in LOG, transcripts, journals, and structured memory, not in archived handoff files.
- `/status`, `mindstone status`, and `mindstone doctor` report current handoff presence/path/size/hash where available.
- On a subsequent routed model call, Gateway replays the current handoff ephemerally into prompt context, only into the session that wrote it (its `- Session:` line; core's chat turn checks the same), if that handoff hash has not already been replayed in the session, then records a `handoff_replayed` transcript event with `durable: false`.
- After `handoff_replayed`, Gateway records a `post_compact_maintenance` scaffold event with `archive`, `backfill`, and `dreamCycle` statuses; it does not automatically write durable memory or journals.
- Gateway records an explicit substrate compaction coordination result with `requested`, `available`, `substrate`, and `reason` fields.
- Pi exposes `AgentSession.compact(customInstructions?)`, but MindStone-Agent Gateway currently has no live in-process Pi `AgentSession` handle. The lightweight/stateless Pi provider path therefore reports compaction as unavailable rather than pretending to request it. The intended fix is not to rebuild compaction outside Pi; it is to add a session-backed Pi runner that owns a real `AgentSession` and can use Pi lifecycle features directly.

## `sliding_window`

`sliding_window` is MindStone proper's preferred long-running behavior and first-choice continuity model.

The transcript is authoritative and append-only. Pruning removes older messages from the active prompt window only; it must not delete transcript entries or fork continuity by channel.

Sequence:

1. Track prompt context utilization against the current model's configured max context window.
2. When utilization reaches `ceilingPercent`, prune older prompt-window messages.
3. Prune down toward `floorPercent`, while retaining at least `minRecentMessages` recent messages.
4. Keep full transcript/session history on disk for recall, replay, audit, dream cycle, and WebChat history.
5. Record a `context_window_pruned` transcript event when pruning happens.
6. SCRI/vector recall can reintroduce relevant older material without keeping the full transcript in prompt context.

Config shape:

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

## Default for MindStone-Agent

MindStone-Agent defaults to `sliding_window` because it is rebuilding MindStone proper, not merely adapting Pi's compaction model. Compaction remains useful as a substrate fallback, but it is not the primary memory or continuity strategy.

MS4PI should keep the `auto_compact` checkpoint/handoff/compact behavior because it runs inside Pi and inherits Pi's episodic session constraints.

MindStone-Agent should also keep standing context thin. Large memory bodies, journals, and transcripts should usually enter the prompt through ephemeral per-turn auto-recall or deliberate on-demand reads, not permanent standing context. See `MEMORY_STRATEGY.md`.

## Current implementation status

Implemented:

- Core `buildPromptWindow()` selector.
- Prompt roles: `system`, `user`, `assistant`, and `tool` are eligible for prompt-window selection.
- Transcript `event` entries remain transcript-only by default.
- Sliding-window pruning by old prompt units/turn-ish groups.
- System entries and explicit protected entries stay pinned.
- At least `minRecentMessages` recent prompt entries are retained.
- Gateway `/chat/send`, HTTP RPC `chat.send`, WebSocket RPC `chat.send`, and `/v1/chat/completions` default to the canonical shared session `agent:default:main` when no explicit session key is supplied.
- Gateway `/chat/send`, RPC `chat.send`, WebSocket RPC `chat.send`, and `/v1/chat/completions` build a prompt-window summary after persisting inbound messages.
- When pruning occurs, Gateway appends a transcript event with `event: context_window_pruned` and pruned/kept entry IDs.
- In `auto_compact` mode, Gateway appends `auto_compact_warning` or `auto_compact_required` transcript events when configured thresholds are crossed.
- When `emergencyAutoHandoff` is enabled, `auto_compact_required` writes the current emergency handoff to `transcripts/.handoff.md`, then records that path in transcript metadata.
- Gateway replays the current handoff once per handoff hash/session, only into the session that wrote it, as ephemeral prompt context and records `handoff_replayed`; it is not indexed or promoted to durable memory.
- Gateway records `post_compact_maintenance` after handoff replay with archive/backfill/dream-cycle policy diagnostics only.
- Smoke coverage:
  - `npm run smoke:context-window`
  - `npm run smoke:sliding-window`
  - `npm run smoke:unified-session`
  - `npm run smoke:overflow-recovery` (a turn that fills the window inside its tool loop, and failed overflow recovery)

Still pending:

- Auto-compact eventing, gated emergency handoff writing, status/doctor visibility, ephemeral handoff replay, post-compact maintenance scaffold eventing, and explicit compaction coordination-result reporting are implemented, but actual in-process Pi `AgentSession.compact()` invocation and post-compact archive/backfill/embed/dream-cycle execution policy are not yet wired. The preferred path is a session-backed Pi runner, modeled on current MindStone's embedded Pi runner, so MindStone-Agent can use Pi `AgentSession` / `SessionManager` features instead of reimplementing the harness. Any future compaction bridge must preserve the single authoritative transcript and remain secondary to sliding-window/SCRI continuity.
- Real model routing must consume `promptEntries` as the actual model input.
- Token estimation is character-based (characters / 4). On the pi-session route the sliding window (#509) counts the system prompt, the tool schemas and the messages (with tool calls, thinking, images at 4,800 characters and Pi's summaries), times a margin calibrated per session from the provider's own usage (held in [1.0, 1.5]; 1.10 until known and after a model switch), plus the reply's reservation (the model's maxTokens, at most a quarter of the window) and Pi's own 4,096. `ceilingPercent` and `floorPercent` are shares of the window measured that way. The same calibration also keeps the provider's own ratio (its prompt tokens over the window's characters / 4 for the same request, held at most 4) as a floor under the margin, so when the provider counts more than 1.5 times, growth inside one tool loop still crosses the ceiling before the provider's limit, and the window drops earlier turns. It drops only earlier turns: a turn whose own tool loop outgrows the window is still sent, and recovery depends on the provider reporting the overflow. A reply is only paired with the request it answered, so a reply kept across a compaction or a retry never calibrates a later, smaller request. When a provider still refuses an over-window request (an overflow error, or a `length` stop with up to 32 output tokens at 99 percent of the window that did not use its whole output limit), Pi's overflow recovery sizes its work by the provider scale: the provider's prompt tokens over the characters / 4 estimate of the same request, held in [1, 4]. It is the larger of Pi's own estimate from the newest replies on the branch and the ratio the window reports with each request it sends (`providerScale` on the context handler's result). Pi's own estimate pairs each reply with the whole stored conversation, so once the window trims requests it reads low; the window's ratio is paired with what it actually sent. Both are kept per model, so neither is reused after a model switch. A summary span that would leave the model no room to write the summary is sent in parts, and a part the provider still refuses is split again. If the summary fails, recovery cuts without a model call to 60 percent of the window by the provider's count (system prompt and tools included): the oldest turns go first, then the oldest kept tool results become a note, then the largest kept messages are shortened (tool call arguments included), and last the oldest messages of the current turn are left out with its request kept in the summary. The summary says what was dropped. A retry that still overflows is cut to half the share, at most three times, then recovery stops and says so, naming how many cuts it applied. Shortening an earlier fallback's summary again does not count as a cut, so a fallback that removes nothing is not applied. A reply's timestamp is the time its request started, and a recovery's retry goes out as soon as its compaction entry is written, so the retry can start in that entry's own millisecond, after a model summary as after a fallback. While a recovery is in progress, or after a fallback, a retry's overflow written after the compaction entry is recovered even when both carry the same millisecond. The turn answers, the next turn starts under the window, and the gateway logs `context overflow recovery failed` with what the fallback cut. The core window on the other routes still counts characters / 4 of the transcript plus its reserved prompt parts.
- Tool-call/tool-result semantics need richer grouping once real tool transcripts are flowing.
- SCRI recall integration should happen after pruning and before final prompt assembly.

## Implementation notes

- Percentages are always relative to the current model's configured maximum context window.
- `floorPercent` is the target utilization after pruning, not a transcript-retention setting.
- `minRecentMessages` is the hard recent-message floor for the active prompt window; if the recent floor alone exceeds the floor token target, the recent floor wins.
- `preserveTranscript` should remain true for normal MindStone behavior.
- Runtime routing must choose exactly one policy mode per agent/session unless an explicit migration flow changes it.
