# MindStone-Agent memory strategy: thin context, ephemeral recall, durable files

**Status:** Draft implementation strategy with first-pass file and SQLite index implementation  
**Date:** 2026-06-17  
**Purpose:** Capture the memory strategy for MindStone-Agent and SCRI documentation, especially where it intentionally differs from older MindStone proper behavior.

## Thesis

Memory is not a feature. It is a layered continuity system.

No single layer has to pretend to be memory by itself. LOG is not memory. Vectors are not truth. Handoff is not identity. Memory docs are not the full experience. But together they make continuity much harder to break.

MindStone-Agent should combine the strongest parts of MS4* file memory with MindStone proper's journal/dream-cycle model.

The important distinction:

- **Structured memory files** preserve durable facts, decisions, preferences, cases, detections, references, and operating rules.
- **Narrative journals** preserve experiential continuity: what happened, how it unfolded, what it felt like, and what patterns emerged.
- **Raw transcripts** preserve the full record and texture for escalation.
- **Vectors** make all three searchable without keeping all of them in active context.

This matters especially for agents such as SOC, CTI, threat hunting, incident response, medical/health, business, and operations agents. They need structured factual records and experiential learning. Collapsing both into one giant memory document makes context huge and memory behavior less auditable.

## Design rule: keep standing context thin

Older MindStone behavior can allow context to become very large. MindStone-Agent should default to a thinner active context model.

Standing context should include only what must always be present:

- compact identity essentials
- compact user/collaboration essentials
- active session/task state
- memory/index pointers
- current safety/approval rules

Standing context should not include large memory bodies, long journals, or broad transcript summaries by default.

## Three operational memory layers

### 1. Standing context

Standing context is durable and always present, but deliberately small.

Examples:

```text
IDENTITY.md essentials
USER.md essentials
LOG.md recent tail / active task status
memory/MEMORY.md index pointers
current session brief
```

Standing context is not the place for every remembered fact.

### 2. Ephemeral auto-recall

Auto-recall is a fleeting thought, not a permanent mood.

On each routed turn:

1. Build a recall query from the current user prompt and routing/session context.
2. Search vectorized structured memory files, journals, and transcripts.
3. Select a small number of relevant hits within a strict token budget.
4. Deduplicate against active prompt/session content so the agent does not recall what is already in the live context.
5. Rank hits through SCRI salience: provider similarity, memory kind/source, critical/evergreen flags, hits/prevented counters, recency, and half-life.
6. Inject the selected hits into the current model call only.
7. Record a compact transcript event such as:

```json
{
  "event": "memory_recall_injected",
  "query": "...",
  "hitCount": 3,
  "diagnostics": {
    "rawHitCount": 12,
    "rankedHitCount": 5,
    "selectedHitCount": 3,
    "rejected": [{ "id": "...", "reason": "duplicate-active-context" }]
  },
  "hits": [
    { "id": "...", "title": "...", "score": 0.82, "providerScore": 0.73, "scri": { "reasons": ["critical", "evergreen"] } }
  ]
}
```

The recall block is not appended as standing context. The next turn recomputes recall from scratch.

This gives MindStone the benefit of memory resonance without letting prompt context grow unbounded.

#### Authority ranking parity (#36, cross-substrate spec: mindstone-for-claude-code#63)

Two invariants inside the SCRI ranking, shared with the MS4CC reference
implementation:

- **`hits` is an age-odometer, not a usefulness signal** — it accumulates with
  a memory's presence over time. It enters ranking only dampened
  (`log1p(hits)`) and capped low.
- **`prevented` is the human-confirmed authority signal** ("this memory stopped
  a real mistake"). It is weighted OUTSIDE the log (3:1, matching the
  reference), through a bounded saturation, so an old memory's odometer can
  never numerically swamp it and a runaway value can never dominate the score.
  Behavioral anchor: `prevented: 3` outranks `hits: 2400` at equal similarity;
  `prevented: 1` does not (both match the reference math).

The similarity gate (`minScore`) runs BEFORE ranking, so authority only
reorders already-relevant hits — it can never surface sub-threshold noise.

**Usage instrumentation (logging ≠ weighting):** every ranked candidate on the
auto path is appended, fail-open, to `<dataDir>/memory/recall-usage.jsonl`
using the shared cross-substrate schema (`ts, path, query, source_type,
source_path, chunk_id, similarity, rank, authority_factor, injected`). The
manual surface, the `mindstone_memory_search` tool (#120, below), logs
`path: "manual"` with `authority_factor: null` and stays raw-ranked — manual /
on-demand recall is deliberately unweighted (2026-06-10 ruling).

### 3. On-demand recall

Auto-recall should often provide pointers, not exhaustive detail. When more detail is needed, the agent should deliberately read the source:

- structured memory file
- journal entry
- transcript segment
- case note
- detection record
- project document

This preserves a thin prompt while still allowing deep recovery.

The tools for it are `mindstone_memory_search` and `mindstone_memory_read`
(#120), one definition in core (`packages/mindstone-core/src/memory/search-tool.ts`)
offered in the terminal by the Pi adapter and, on the gateway's `pi-session`
route, on the owner's turns only. Search filters by kind (`memory`, `journal`,
`conversation`; `lesson` has no records in this store) and by date (`since`,
`until`: ISO dates or phrases such as `last week`, in the gateway's `TZ`, else
UTC), and with no query lists a period newest first. It searches what the
owner's auto-recall searches and masks credentials the same way. Parameters and
output: `docs/gateway/API_REFERENCE.md` ("Memory search").

## File layout

MindStone-Agent should use a private runtime memory layout like:

```text
.runtime/mindstone/
├── agents/default/
│   ├── IDENTITY.md
│   └── USER.md
├── LOG.md
├── memory/
│   ├── MEMORY.md
│   ├── project_*.md
│   ├── design_*.md
│   ├── feedback_*.md
│   ├── reference_*.md
│   ├── detection_*.md
│   ├── incident_*.md
│   └── case_*.md
├── journals/
│   └── YYYY-MM-DD.md
├── transcripts/
└── vectors/
    └── memory.sqlite
```

## Structured memory files

Structured memory files should follow MS4-style frontmatter so they can be ranked, audited, indexed, and migrated.

Recommended schema:

```yaml
---
name: project_example
description: One-line description.
type: feedback | project | reference | design | identity | user | log | index | roadmap | lineage | detection | incident | case | custom
tags: [auto-inferred, optional]
projects: [auto-inferred, optional]
hits: 0
prevented: 0
last_applied: null
created: YYYY-MM-DD
half_life_days: 30
critical: false
evergreen: false
---
```

Guidance:

- Put durable, reusable, auditable facts here.
- Keep individual files focused.
- Update `memory/MEMORY.md` as an index of memory files.
- Use frontmatter for salience and lifecycle metadata, not as decoration.
- Do not store secrets or raw credentials.

SOC/threat examples:

```text
memory/incident_acme_2026_06_auth_anomaly.md
memory/detection_suspicious_plc_write.md
memory/reference_adversary_ttp_ics_remote_access.md
memory/case_false_positive_shift_change_telemetry.md
```

## Journals

Journals are narrative, not just facts.

They should capture:

- what unfolded
- what was surprising
- how the agent reasoned
- what patterns emerged
- what mistakes or near misses happened
- what experiential texture would be lost in a bare summary

Journals are especially useful because embeddings over narrative preserve more associative texture than isolated bullet facts.

## LOG.md

`LOG.md` is not the memory store. It is the operational ledger.

Use it for:

- checkpoint/session entries
- decisions made
- work completed
- drift flagged
- memory docs proposed/written
- verification/lint status

This keeps auditability separate from structured fact memory and narrative journals.

## Vectorization

The vector index should include:

- structured memory files
- `memory/MEMORY.md` index
- journals
- LOG entries, when useful
- transcripts
- selected docs/wiki/project files

Default local store should be:

```text
SQLite + sqlite-vec
```

Rationale:

- SQLite is common, embedded, portable, and backup-friendly.
- sqlite-vec is a good local vector extension for single-user/self-hosted agents.
- pgvector can be added later for hosted/multi-user deployments.
- LanceDB should remain optional/compatibility-oriented, not the default.

## Prompt injection policy

Auto-recall injection must be ephemeral by default.

Recommended block shape:

```text
<ephemeral-recall>
Relevant memory for this turn. Use if helpful; ignore if not. Recall is probabilistic and may be stale.
...
</ephemeral-recall>
```

Implementation rules:

- inject only into the current model call
- keep strict token budgets
- deduplicate against standing context and active prompt entries
- log compact recall metadata in transcript events
- never promote recalled text into durable memory without checkpoint/approval flow

## Checkpoint/dream-cycle relationship

Checkpoint/dream-cycle should bridge active experience into durable files and vectors.

At checkpoint or dream-cycle boundary:

1. Decide whether durable structured memories are warranted.
2. Write/update approved structured memory files.
3. Update `memory/MEMORY.md` index.
4. Append `LOG.md` entry.
5. Write narrative journal when experiential texture matters.
6. Archive/vectorize transcript.
7. Verify vector chunks/search status.

This is stricter than older MindStone proper behavior and intentionally closer to MS4* discipline.

## Current implementation state

Implemented in MindStone-Agent first pass:

- runtime paths for `LOG.md`, `memory/`, `memory/MEMORY.md`, and `journals/`
- initializer creates `LOG.md`, memory index, and journal README
- config surface for file-backed memory discovery
- file-backed Markdown discovery for structured memory, journals, and LOG
- deterministic local recall provider can recall discovered files
- recall is injected ephemerally into current routed provider call
- transcript event records `memory_recall_injected`
- smoke test proves structured memory file recall reaches chat context
- dependency-free SQLite memory index at `.runtime/mindstone/vectors/memory.sqlite` using Node's built-in `node:sqlite`
- `mindstone memory backfill` indexes structured memory, journals, LOG, and existing JSONL transcript entries into SQLite chunks
- `mindstone memory status` reports SQLite memory index status, and how many chunks the configured embedding model refused on their own three or more times, at least 10 minutes apart, and skips, trying each again a day after its last refusal (#170)
- Gateway autoRecall prefers the SQLite memory index when `memory.vectorStore` is `sqlite-vec`, with file/local fallback
- `mindstone doctor` reports SQLite memory index presence/chunk counts when `sqlite-vec` is configured
- OpenAI-compatible embedding provider interface
- Ollama-style local embedding config, e.g. `memory.embeddingProvider = "ollama:nomic-embed-text"`
- `EMBEDDER_BASE_URL`, `EMBEDDER_API_KEY`, `EMBEDDER_MODEL`, and related env hooks
- `mindstone memory backfill --embed` stores embeddings in SQLite chunk rows
- embedding-backed recall over embedded SQLite chunks (cosine similarity; sqlite-vec's `vec_distance_cosine` when it is loaded, see "The search index (#317)")
- `mindstone doctor` runs a sample embedding probe when an embedding provider is configured
- smoke test proves embedding recall can retrieve a chunk with no lexical overlap
- first-pass SCRI ranking layer with provider score, memory kind/source priority, critical/evergreen boosts, usage boosts, recency/half-life boosts, and score diagnostics
- active prompt/session dedup so recall does not re-inject content already present in the live context
- candidate dedup so repeated chunks/text do not consume recall budget
- smoke test proves active-context dedup and SCRI score diagnostics
- sqlite-vec capability probe with explicit fallback status
- `mindstone memory status` reports `sqlite-vec`, `js-cosine`, or `lexical` as the active vector backend
- `mindstone doctor` reports when sqlite-vec native search is unavailable and which fallback is in use
- index search over every chunk (FTS5 words, sqlite-vec vectors), indexing on every turn and memory write, `mindstone memory rebuild` and the doctor's coverage check (#317, below)

Still pending:

- deeper embedding setup UX for provider-specific endpoint/env validation
- tuning SCRI weights against real traces
- richer source-specific salience policies
- checkpoint/dream-cycle automation for journal writing and memory index updates

## The search index (#317)

Memory files and transcripts are the permanent record; `memory.sqlite` is an index of them, rebuilt from them at any time. Until #317 a search read the newest 5,000 chunks and ranked those, so an older fact in a large store was never found. Now every search runs over every chunk.

### Tables

- `memory_sources` and `memory_chunks` are unchanged: the text, its metadata, and the vector as JSON with the model that made it (`embedding_spec`, #140).
- `memory_search` holds one narrow row per chunk: what search filters and ranks by. That is the kind, the scope (`metadata.scope` as JSON), the source's stored date, and the vector as float32 with its model. Its `id` is an `INTEGER PRIMARY KEY`, so VACUUM (which `mindstone memory maintain` runs) never renumbers it. `memory_chunks` has a text primary key, and its rowid can change on VACUUM.
- `memory_fts` is an FTS5 table keyed by `memory_search.id`. It is **contentless** (`content=''`, `contentless_delete=1`): the chunk text isn't stored a second time as text, but the inverted index itself holds every word, so a chunk's words are on disk twice (in its text and in the index). It indexes each chunk's words as recall counts them (`words()`: lowercased, split on anything but `a-z0-9_+-`, three letters or more) with a tokenizer that splits only between them. A chunk's FTS matches are therefore exactly the query words it holds, so the count of matched words orders chunks as `lexicalScore` does. External content (`content=memory_chunks`) was not used because it would key on `memory_chunks`' rowid.
- Triggers keep it in line with `memory_chunks` however a row changes: re-indexing, the backfill's prune, maintenance, a source's cascade, an older version, or a hand edit. A chunk deleted, or its text, metadata, kind or source changed, loses its search row and words. A changed vector or model updates the row's model, and a vector changed outside the embedder's path also drops the float32 copy. A source's date is copied to its rows. The triggers are plain SQL, so they also fire for an older version writing to the store. Rows are added in JS (`addSearchRow`, called from `indexDocument`, the one path every write takes), because the words and the float32 vector are made there.

### Search

- **Words.** One FTS5 `MATCH` per distinct query word, counted per chunk, joined to `memory_search` for the filters, best first, at most `limit` read. Those rows are then scored with `lexicalScore` as before. Ties at the cut are broken by chunk id in byte order; the old window broke them by locale order among the 5,000 rows it read. A query of more than 400 distinct words (`MEMORY_FTS_MAX_WORDS`, a pasted document) sends only its first 400 to FTS5, because each word is one term of one compound SELECT and SQLite caps those at 500; four times as many candidates are read then, and every one is still scored on all of the query's words, so above 400 words the candidate order is close to, not equal to, `lexicalScore`'s.
- **Never throws.** A search that fails for any reason (a store that can't be read, a query SQLite refuses) is logged and answers with no hits, so auto-recall degrades and the turn goes on.
- **Meaning.** Rows with a vector from the query's model, filtered, ordered by `vec_distance_cosine` on the float32 copy, `limit + 8` read, then scored from the stored JSON vector with `cosineSimilarity` as before, so the scores don't change. Without sqlite-vec the same rows are compared in JS over the float32 copy.
- **Listing** (the search tool with no query). Rows with a stored date, newest first through an index on `julianday(source_ts)`, plus every row without one.
- **Filters before ranking** (#62, #120): scope (each scope dimension a chunk carries must equal the query's), no owner transcripts for a scoped query, the tool's kinds, and the stored date. Memory files and journals have no stored date; they are dated in code by the one rule in `record-date.ts` (a journal's file-name date in the query's time zone, else the file's last change). Those rows are ranked apart, all of them, and dated before the cut, so a row the rule puts out of range takes no slot. There are few of them. The date is not filled in at index time because a journal's date depends on the query's time zone and a file's last change can move without a re-index.
- No window, and so no window line. The tool still says "at least" when its 200 candidates were all used.

### Why not a vec0 table

sqlite-vec's `vec0` virtual table can filter inside its KNN on partition keys and metadata columns, but only with simple comparisons on one column. The index's filters don't fit that: the scope rule is, per dimension, "absent or equal to the query's" (`x IS NULL OR x = ?`), which vec0 metadata filters can't express, and the date filters compare `julianday()` of the stored date. Filtering after vec0's KNN instead would let one tenant's volume or another kind crowd a query's own rows out of the top k, which the filter-before-rank rule (#62) exists to prevent. vec0 also fixes the vector size per table (one table per model size) and caps k at 4,096. An exact filtered scan with `vec_distance_cosine` over a float32 blob measured 39 ms at 50,000 x 768 against 31 ms for vec0 KNN, so the index uses the scan. sqlite-vec 0.1.x KNN is itself a brute-force scan; an ANN index would change this trade.

### sqlite-vec

`sqlite-vec` (0.1.9) is an optional dependency of core. It is loaded from the package's build for the platform; `MINDSTONE_SQLITE_VEC_EXTENSION` names another build, and `off` turns it off. Before #317 the extension was never loaded, because `node:sqlite` refuses extensions unless the connection allows them (`allowExtension`), so `mindstone memory status` always said `js-cosine`. The build is looked for only where this package's own install puts it (core's `node_modules`, or the workspace root's), never in a parent folder's `node_modules` or a global one as `require()` would search, and none of the package's code is run: the platform build (`sqlite-vec-<os>-<arch>/vec0.<ext>`) is found by the name the package's `getLoadablePath` uses. Every connection turns extension loading off as soon as it opens (`allowExtension` alone leaves it on); a connection's first vector search turns it on for its one load and off again. The lockfile pins all six packages (the base and five platform builds) with registry integrity hashes.

### FTS5

Node bundles SQLite with FTS5 (checked on Node 24.16, SQLite 3.53.0, which the Docker image's `node:24` also bundles). Without it the tables are made without `memory_fts`, and a word search reads and scores every row that passes the filters: no window, slower, the same results. `MINDSTONE_MEMORY_FTS=off` takes that path on purpose, for tests and timing.

### Migration

On every open, the search index is checked against `memory_chunks`: two counts, plus a count over a partial index of rows whose float32 copy a trigger dropped. That takes a few milliseconds at 50,000 chunks. A store from before #317, or one with chunks added by an older version or by hand, gets a search row for every chunk without one, 1,000 chunks per transaction in rowid order, and rows whose chunk is gone are dropped. A row whose float32 copy was dropped gets it again from the chunk's JSON. It is idempotent, and safe to interrupt: what was committed stays, and the next open goes on. If another process holds the lock past `busy_timeout`, the search runs on what is there and a later open finishes it. The first open after upgrading a large store pauses that process while it builds the index: about 2.7 s at 50,000 chunks, once. It runs inside whatever opened the store first (often the first turn's recall), and its batches are synchronous, so the gateway answers nothing else meanwhile; run `mindstone memory status` (or `rebuild`) on the host after upgrading to take the pause there instead.

A source's stored date is kept as an ISO instant, normalized in JS (and by the date trigger for an edit outside it); one that isn't a date, such as `now`, is stored as no date and dated by `record-date.ts`. A raw `now` in the `julianday()` index failed every insert.

### Writes

`indexSqliteMemorySources` is the one entry point for indexing what was just written: memory files that are new or changed (by content hash), and, given one, a transcript file. It works synchronously and indexes words only, so what it indexes is found by word search as soon as it returns. Vectors follow from `backfillSqliteMemoryEmbeddings`.

- After each reply the gateway queues an update: the turn's transcript and changed memory files, then the turn's own chunks embedded if an embedder is configured. It runs on every install whose vector store is `sqlite-vec`, whatever `autoRecall` says, starts on a later tick so it never holds up the reply, and keeps the refusal tracking and per-run limits of #170. With no embedder (memory skipped) only the words are indexed.
- After the gateway writes a memory file (an approved memory write, USER.md through the admin API, the setup scaffold), it indexes it at once, then queues the vector. IDENTITY.md and USER.md are only in the index when they sit where memory files are discovered; by default they don't, since identity is read into every turn anyway. `mindstone approvals approve` indexes an approved memory file too.
- Later lesson and journal writers call `indexSqliteMemorySources` the same way.
- A memory file edited on disk outside the gateway is indexed by the next turn's update, which looks at every memory file. A transcript other than the turn's own is indexed by `mindstone memory rebuild` or `mindstone memory backfill`. `mindstone doctor` counts what isn't indexed.

### Rebuild

`mindstone memory rebuild` works in place, in batches, rather than building a new file and swapping it in, because a running gateway holds connections and a WAL on the old file. Sources nothing produces any more are removed first; then every source is indexed again, 1,000 a transaction (`MEMORY_REBUILD_BATCH`) with a short pause between batches, so a gateway write waits for one batch, never the whole rebuild; last, search rows and words left without a chunk are dropped. Each source changes in one transaction, so a reader sees each as it was or as it is now, never half of one, and never an empty index. The gateway's own writes (a turn's update, a memory file it wrote, a re-embed) wait at most 500 ms for the lock (`MEMORY_GATEWAY_BUSY_TIMEOUT_MS`), since that wait holds its event loop. A rebuild pauses 250 ms between batches, longer than SQLite's lock re-check interval, so a waiting write gets in. A turn update that still finds the index locked is retried after 1, 3 and 10 s (a delay that doesn't hold the event loop); one that fails after that is indexed by that session's next turn, a backfill or a rebuild, and the doctor counts it until then. Interrupted, a rebuild leaves an index the next rebuild or turn completes. A vector is kept when the same source has a chunk with the same text, with the model that made it; another model's vector is embedded again by the paced re-embed (#157). Nothing is sent to an embedder unless `--embed` is given. It refuses, and changes nothing, when the transcript folder is missing or empty while the index holds transcripts.

### Maintenance

`mindstone memory maintain` runs FTS5's `optimize` on the word index before `VACUUM`: until its segments are merged, the index keeps a deleted chunk's words, so without it the words of deleted memory would stay in the file.

### Doctor

`memory.sqlite.coverage` compares what discovery and the transcripts produce (the same rules as the backfill) with `memory_sources` by content hash. It reports memory files and transcript entries not indexed or changed since, plus chunks missing from `memory_search` and rows left over. Counts only: never a path, a name or any text, and a failure to check says so in a fixed sentence (an error message can name a private file).

### Measured

`node scripts/bench-memory-index.mjs [--core <dist/index.js>] [--build-core <dist/index.js>]` builds a synthetic store (default 50,000 chunks, 768 dimensions, a deterministic embedder, no network) and times a keyword search, a vector search, a filtered listing and auto-recall end to end, with whether each found the oldest row. `--core` points it at another checkout's build for a before/after comparison, and `--build-core` builds the store with one checkout and queries it with another, which times the migration.

## Learning from conversations (#317 phase 2, PR 1)

Memory files and full append-only transcripts stay the permanent record and the database an index of them. Phase 2 adds what the agent learns on its own. PR 1 is the gateway half: the after-turn decision, the writer, the files, and the API the Console's "What I learned" list needs. Weighting (used and helped counters feeding ranking) and the session review that proposes behaviour changes are later PRs.

### The approval line

Facts, preferences, decisions, corrections, lessons and open threads are saved automatically and shown on the Memory page's "What I learned" list, each with undo. Anything that would change behaviour (a skill, a persona, a workflow, a rule marked critical or an invariant) is never written by this path: the decision's schema has no slot for one, and the frontmatter written here never carries `critical`, `invariant` or `type`. Those go to Approvals in a later PR.

### Two models

- `routing.backgroundDecisionModel` (the Models page's "Background decision model"): makes every decision, in structured output only. It is meant to be a small local model; most turns cost this one short call. Unset means learning is off.
- `routing.backgroundWriterModel` ("Background writer", optional): writes a memory's text, only when the decision keeps something. Unset means the model the turn actually ran on, else the decision model.
- Setting or changing either model needs the advanced-settings permission in the admin API (each sends every owner turn to its provider); clearing one is free.
- `memory.learning.enabled`: absent means on, but nothing runs until a decision model is set, so choosing that model is the opt-in and this switch turns learning off without losing the choice. Turning it off is free; turning it back on from false needs the advanced-settings permission. Discovery must walk the memory folder too (`memory.files`), or there is nothing to learn into.

Both models are called by their exact name (`PiMindStoneProvider.completeExact`). The title and summary helper (`completeBrief`) falls back to the default model when a name doesn't resolve; that would send every owner turn to the chat model, so the background calls never fall back. A model that isn't registered is a failure.

### After every turn

- **Which turns:** the owner's own (`audience` owner), unscoped, on the `pi-session` route, not a delegated child's (its message is the asking agent's), that came through the Console or the gateway's own chat APIs (OpenAI-compatible, REST, RPC; `learningSourceAllowed`, an allowlist). A connector turn (Telegram, Slack, Discord, email, Synapse, and every other connector) makes no call, and neither does a turn that rewound the conversation (an edit or a regenerate that took turns back; one whose session did not match is answered on top of it and can be learned from again). Others make no call.
- **When:** after the reply is stored, on a queue that starts on a later tick, one turn at a time, at most 16 waiting (a turn past that records `skipped_queue`). The reply never waits for it.
- **The decision:** the system prompt is `MEMORY_DECISION_SYSTEM_PROMPT` in `packages/mindstone-core/src/memory/learning.ts`. The user message is the turn (the owner's message and the reply, each masked and cut at 4,000 characters, each with its transcript id) and the ids, only the ids, of up to 20 memories recall put in the turn's prompt. The answer must be `{ keep: none | fact | preference | decision | correction | lesson | open_thread, importance: 0..1, source_message_ids, used_memory_ids, helped: bool | null }` (`MEMORY_DECISION_SCHEMA`). On the OpenAI chat-completions API it is asked for with `response_format: { type: "json_schema", strict: true }`; a provider that answers that with an error naming the format is asked once more without it and is asked in the prompt only from then on. Other APIs get the prompt only. Ollama Cloud's preset uses the chat-completions API, so it is asked with `response_format` first; a provider that ignores the field without an error is recorded as `structured: true` although nothing held it to the schema, and the parse below is what checks the answer. `parseMemoryDecision` finds the first JSON object in the answer (a code fence or words around it are tolerated, a JSON array is not). It is strict only where a write must be trusted: no object, unparseable JSON, a `keep` outside the allowed values, `source_message_ids` that is present but isn't a list of strings, or a kept memory whose sources don't name the owner's message is `invalid`, and nothing is kept. Everything else is repaired rather than refused, so one bad optional field doesn't lose a clear fact: unknown source and memory ids are dropped, a missing or null source list is `[]` (so only `keep: none` passes), a bad or missing `used_memory_ids` is `[]`, a bad or missing `helped` is `null`, a missing or non-number `importance` is 0.5 and one outside 0..1 is clamped, and other fields are ignored. Each repair is named, with counts only, in the event's `repairs` and in the gateway log; the log never holds the answer's text.
- **Timeouts:** the decision and the writer each get 60 s warm and 120 s cold (off the reply path and one turn at a time, so a slow local model gets room). Cold means a model's first call, its first after a failure, or its first after 4 minutes without an answer, since a local model may be loading (Ollama unloads an idle model after 5 minutes by default).
- **Failures:** a call that fails (the model missing, an error, no answer in time, counted from the start of the call, loading the model registry and resolving its key included) is not retried. A structured call is asked again without `response_format` only when the provider refused that field (a 400 or "unsupported" naming it). Decisions pause for 30 s, doubling with each failure in a row up to 30 minutes, and a turn in the pause records `skipped_backoff` and makes no call.
- **The record:** one `memory_decision` event in the turn's transcript: `outcome` (`kept`, `none`, `invalid`, `failed`, `writer_failed`, `writer_empty`, `write_failed`, `skipped_backoff`, `skipped_queue`), the decision, the decision model's id, `durationMs`, `usage`, `purpose: "memory_decision"` and whether structured output was used, and for a kept memory the writer's id, time, usage and `purpose: "memory_writer"` and the learned memory's id. It holds none of the models' prose. There is no usage ledger yet (#323), so the purpose is recorded here. The event is bookkeeping, so the recall index leaves it out, as it does `memory_recall_injected`.
- `used_memory_ids` and `helped` are recorded in the event only. Ranking does not change in PR 1.

### The writer and the file

The writer is `routing.backgroundWriterModel` when set, else the model the turn actually ran on (the route result's model: Pi can fall back from the configured chat model, so the configured name may not resolve), else the decision model. A writer that fails pauses decisions like a failing decision model. The writer gets `memoryWriterSystemPrompt(kind)`: one to three plain sentences, under 400 characters, neutral third person about the owner, or first person ("I should ...") for a correction or lesson, only what the owner's message says, `NONE` when it doesn't state it, no secrets, no headings, lists, code or front matter. Its answer is cleaned (`cleanLearnedMemoryText`: fences and heading or list marks out, one paragraph, secrets masked with the recall indexer's `redactSecrets`, at most 600 characters) and written as `<memoryDir>/learned/YYYY/MM/<id>.md` (0600), where `<id>` is the UTC creation time to the millisecond and 8 random hex digits (`20261205T140233123Z-1a2b3c4d`; one process never gives two the same millisecond, so ids sort as written). The frontmatter: `learned: true`, `name`, `description` (the first 120 characters, for the title), `kind`, `lesson` (true for correction and lesson), `importance`, `created`, `conversation` (the Console's conversation id, else the session key), `session_key`, `agent`, `run_id`, `turn_ids` (the owner's message and the reply), `source_message_ids`, `why` (the decision as JSON), `decision_model` and `writer_model`. Every value is one line. The file is then indexed at once through `indexSqliteMemorySources`, the one entry point.

### Scope and safety

- A learned memory carries what the owner's own chats said, so it follows the owner's transcripts' audience rule, not that of ordinary memory files (which a tenant run's recall can still reach, #71). Discovery gives a file marked `learned: true`, or any file under `<memoryDir>/learned/`, the id `learned:<path>` in place of `memory:<path>`, and a query that leaves out the owner's chat transcripts (a scoped query, or one with `excludeOwnerTranscripts`) leaves out `learned:` sources too: in the sqlite index's filters, before ranking, and in `recallMindStoneMemory` for any other provider.
- Owner memory comes from owner turns only, and "owner" here is the gateway's audience owner: the owner's own clients and **every Console admin** (verified owner direct messages on a connector are owner turns too, but connector turns are not learned from). A second Console admin's turns are learned from too, into the same memory. Console users who aren't admins, connector strangers and tenants never write into it, and PR 1 makes no decision on a tenant or scoped run at all.
- Someone else's words are kept out where the gateway can tell, and the rest is a stated risk:
  - Connector turns are not learned from at all (a forward, a quote or an email envelope can hold someone else's words as the owner's message). A turn marked `sensitiveSource` or with a `connector_context` event makes no call either, whatever its route.
  - Every kept memory, lessons and open threads included, must name the owner's own message among its sources, and the writer is given the owner's message only, never the reply. A reply can hold a tool's result (an email, a web page) from this turn or an earlier one, or a recalled passage. The writer is told to answer with exactly `NONE` when the owner's message alone does not state it; that answer keeps nothing (`writer_empty`), and so does a bare none, nothing, n/a, empty or no note (optionally followed by "at all" or "to record", in round or square brackets, straight quotes or emphasis). A writer that words it otherwise ("Nothing worth keeping.") is saved as a note; Undo removes it.
  - Not covered: text the owner pastes into their own message (a quoted email, a forwarded scam), and text an automation sends with the gateway's service token on the chat APIs, is the owner's message to the gateway and can be learned as theirs. A memory learned from a turn that is later edited or regenerated stays until it is undone (the rewound turn itself makes no call). Undo removes either.
- Secrets are masked, not guaranteed out. The decision and the writer are sent text masked with the recall indexer's `redactSecrets`, and the note is masked again as it is written. That masking is pattern-based: it catches keys and tokens with a recognisable shape (API keys, JWTs, private key blocks) and not a secret without one, such as a passphrase or a password written in plain words.
- A note keeps a markdown link's words and drops its address, and drops images, so a recalled memory never carries a link to follow or an image to load.

### What I learned and undo

`listLearnedMemories` reads `learned/YYYY/MM/` (numeric folders only, files named by a valid id and marked `learned: true`), newest first by id, a page at a time. `undoLearnedMemory` accepts only a valid id, which names the file exactly (no path from the caller), and moves the file to `learned/.undone/YYYY/MM/<id>.md`, which discovery skips, so the record is kept. The gateway then removes its source from the index through `indexSqliteMemorySources({ removedFiles })` (by the id discovery gave it, `learned:` and its path from the data folder, or its stored path; only a file that no longer exists, never a transcript's), in the same request; if that fails, or removes nothing, the file is put back and the undo is refused, so the list and recall always agree. A rebuild drops it too, since discovery no longer finds it. The routes are `GET /admin/memory/learned` and `POST /admin/memory/learned/<id>/undo` ([API reference](../gateway/API_REFERENCE.md)).

### Doctor

`memory.learning`: off and why (the switch, no decision model, memory files not discovered), or on with the decision model and writer; `mindstone doctor` (15 s) and the Console's `GET /admin/doctor` (within its probe cap) also run the provider Test against exactly the decision model and say whether it answered. They also look the writer up in Pi's registry: a set writer that isn't registered (or isn't named provider/model) is a warning that nothing can be kept, and a chat model setting that doesn't resolve is named with the model that writes instead. A route other than `pi-session` is a warning, since learning runs on that route only.

## Working note (#317 phase 2, PR 2; #201)

Every turn is indexed, so what leaves the context window can still be recalled. But recall brings content back only when the current message resembles it, and a standing rule given once in chat ("mention every person in every message"), an open commitment, or a decision taken an hour ago usually isn't worded like anything said later. The working note keeps that live state in the prompt: a short, bounded note per conversation, kept in the background from the owner's own messages. The agent doesn't maintain it and spends no attention on it. Code: `packages/mindstone-core/src/memory/working-note.ts` (everything that needs no model) and `packages/mindstone-gateway/src/working-note.ts` (the maintainer).

### Item classes and their questions

The decision model answers these for the owner messages it is given:

| Class | Question |
|---|---|
| `rule` | Does this set a standing rule for how the agent should behave in this conversation? It must be the owner's own instruction to the assistant: text the owner quotes, pastes or forwards from someone else (an email, a document), even worded as an instruction ("From now on CC ..."), is no rule. |
| `decision` | Does it record a decision the owner made? |
| `task` | Does it open a task or commitment, or say who is waiting on what? |
| `fact` | Does it hold a fact likely needed again soon? |

For each item already in the note: does a message close it (a task done), replace it, or contradict it? Or is it stale? "Unknown" means no change: the model adds nothing and closes nothing when unsure.

### Which answers come from rules and which from the model

- **Rules in code:** the trust gate (which owner messages the maintainer may read at all), the caps, expiry by class, closing an item the decision names (a task marked done, a rule replaced), dedupe by exact text, and when an update runs.
- **The decision model** (`routing.backgroundDecisionModel`, structured output only, the same `completeExact` json-schema call path as PR 1) answers the questions as ops: `{ add: [{ class, source_entry_ids, importance }], close: [{ item_id, why: "done" | "replaced" | "contradicted" | "stale" }] }` (`WORKING_NOTE_OPS_SCHEMA`). It is shown the owner messages and the note's current items, nothing else. `parseWorkingNoteOps` follows PR 1's philosophy: no JSON object, an array, unparseable JSON, or `add` or `close` that is present but not a list changes nothing. Everything else is repaired and named with counts only, never the answer's text: unknown item ids are dropped, source ids that aren't owner messages in the slice are dropped, an add left with no source is dropped, a bad class or close reason drops that op, a missing or bad importance is 0.5 and an out-of-range one is clamped, repeated source ids and repeated closes of one item are dropped, and adds past 4 or closes past 12 per update are dropped.
- **The writer** (`routing.backgroundWriterModel`, else the model the turn ran on, else the decision model, as in PR 1) writes one short line per added item, from the cited owner messages only. The line goes through PR 1's `cleanLearnedMemoryText` (fences, headings, list marks, links and images out, secrets masked with `redactSecrets`) and is cut to one line of at most 200 characters. `NONE` (or a bare none, nothing, n/a) drops that item.

### Item format

Each item records `id` (`wn-` and 8 hex digits), `class`, `text` (one line, at most 200 characters), `source_entry_ids` (the owner messages' transcript entry ids, never empty), `answer` (the decision's class and importance), `models` (`decision`, `writer`), `created` and `expires`. The citation is what makes an item auditable: every item points back to the turns it came from, which stay in the transcript and the index.

### Cap, expiry, placement and cadence

- **Cap:** at most 12 items and 1,500 characters for the rendered note. Over the cap, the lowest-importance item ages out first, then the oldest.
- **Expiry by class:** rule 30 days, decision 7 days, task 14 days, fact 1 day. A closed item leaves at the update that closes it. An expired item is left out of the rendered note as soon as it expires and dropped from the file at the next update. Nothing is lost either way: the turns stay indexed and recallable.
- **Placement:** on each of the owner's own unscoped `pi-session` turns for that conversation (the turns PR 1 calls `memoryLearningEligible`), the rendered note is a system part after the stable prefix (identity, always-in-force rules, the memory index, persona, owner instructions, skills, identity formation, handoff replay) and just before recall, delimited as `<working-note>` ... `</working-note>`. Its first line says it is the gateway's running note of this conversation's live state, written from the owner's own messages, and that the owner's newest message wins over it. Its text changes only when an update changes the items or an item expires, which keeps the prompt prefix stable for the cache.
- **Cadence:** the maintainer runs off the reply path, on a sibling of PR 1's queue with the same rules (one update at a time, at most 16 waiting, no retry, PR 1's 60 s warm and 120 s cold timeouts, a pause from 30 s doubling to 30 minutes after a failure). A conversation already waiting is not queued twice, and while updates are paused nothing is queued (one `skipped_backoff` event per pause). In every context policy, an update is due after a turn when either holds:
  - 6 trusted owner messages are waiting unread (the 6th owner turn since the last update, at the default policy usually long before anything leaves the window); or
  - an owner message no update has read yet left the window this turn: the turn's prompt-window result (`context_window_pruned`, the same record the transcript keeps) names it among the pruned entries.

  An update reads the waiting messages oldest first, up to 12; any left over keep the next update due. Waiting messages are never dropped silently: only past a hard ceiling of 200 (a long pause, for example) are the oldest dropped, counted as `droppedUnread` in the next update's event and logged when it happens. On the `pi-session` route that record is the gateway's own window over the transcript, sized by `agents.<id>.contextWindowTokens` (default 128,000); the Pi session's pruning extension (`pi-context-pruning-extension.ts`) applies the same policy to the session's messages, sized by the Pi model's window. When the two sizes differ, the note follows the gateway's record, so set the agent's `contextWindowTokens` to the model's window to keep them close (they estimate tokens over different message lists, so they need not prune on the same turn).

### Trust

- Only owner messages that pass PR 1's gate are recorded for the note: `memoryLearningEligible` (the owner's own, unscoped, `pi-session`, not a delegated child), `learningSourceAllowed` (the Console and the gateway's own chat APIs, not a connector), not `learningTurnHasOutsideText` (no `sensitiveSource`, no connector quoted history). Unlike learning, an edited or regenerated message is read too (see Edits and regenerates below). The gateway records the message's id at the end of the turn; the maintainer reads only those ids' text from the transcript. It never sees an assistant reply or a tool's output, and neither does the writer.
- Every item cites at least one owner message in the slice it was made from.
- Rules fail closed: a rule is added only from an answer that needed no repair at all. Any repair (an invented id, a bad field) or any writer fault adds no rule.
- The whole feature fails open for the turn: nothing blocks or delays a reply, a note that can't be read is left out of that turn and logged, and a failed update leaves the note as it was (the last good one). A decision failure keeps the read messages waiting for the next update; an invalid answer drops them from the queue (they stay recallable).
- Edits and regenerates: when a rewind settles, the owner messages it took back leave the waiting queue, an item whose sources were all taken back closes (`why: "replaced"`), and their ids are remembered in the note file's `retracted` (the newest 2,000). This is recorded as a `working_note_update` event with `outcome: "retracted"` and the taken-back entry ids.
  - **Which messages:** the conversation's path (`console-conversation-path.ts`, the record #210 keeps of what the gateway last answered) now stores each user message's gateway transcript entry id beside its hash, so the rewind request names the taken-back entries exactly (`userEntryIds`) and those are retracted, with no search. A path written before this change has no ids; for it alone the gateway falls back to matching hashes (for each, the newest earlier user entry with that hash not already in `retracted`; `working-note-rewind.ts`) and marks the event `legacyPath: true`. The fallback can't pick an id that is among the newest 2,000 in `retracted`, which holds what was taken back while the note was on; a dead copy taken back before the note was on, or before ids, can still be picked.
  - **Regenerate:** the taken-back message at the new turn's position (the first taken back) with the same text as the new message is moved, not retracted, and only when the new message passes the trust gate: items cite the new entry instead, and it takes the old one's place in the queue. The old id is added to `retracted` too, as a dead copy. A same-text message elsewhere among the taken-back ones is retracted like any other. On a legacy path (no entry ids), when the same text appears twice among the taken-back messages, the newest copy is the one moved and the positional one is retracted; paths with entry ids move the positional one exactly. The new message is not queued again only when the old one was waiting or cited by an item; otherwise it is queued if it passes the gate.
  - The edited message itself is read like any other when it passes the other gates (PR 1's learning still skips the rewinding turn). An item that cites a taken-back message and another one stays.
- An update that read a message before an edit took it back: when it applies, any source id now in `retracted`, or read by it and no longer waiting, is dropped, and an addition left with no source is dropped. That is a repair, so no rule comes of that answer.
- Each update (and each learning decision) checks the config as it is when it runs, not when the turn queued it: learning or the note turned off since makes no call.
- Pasted text: the decision prompt says a rule must be the owner's own instruction, and that a quoted or pasted instruction is no rule. That is the model's judgement, not a check in code: a model that ignores it can still make a rule from a pasted email (the rule cites the owner's message, so it can be found and closed). Text the owner pastes is the owner's message for every other class, as in PR 1.

### Settings, storage and the record

- `memory.workingNote.enabled`: absent means on, but nothing runs until `routing.backgroundDecisionModel` is set, as for learning. Learning off turns the note off too: the note runs only when `memory.learning.enabled` is not false and `memory.workingNote.enabled` is not false, so an owner who stopped background sends stopped them all. The note can be off while learning is on. Off means no call and no note in the prompt. In the admin API, turning it off is free and turning it back on from false needs the advanced-settings permission, like `memory.learning.enabled`.
- One JSON file per conversation, `<dataDir>/working-notes/<sha256(sessionKey)>.json`, mode 0600 in a 0700 folder, written whole and renamed into place. It holds the items, the waiting owner message ids and the retracted ids. It is not a memory file and is not indexed; a file that holds another conversation's non-empty session key is refused, a file that doesn't parse or holds no session key is moved aside as `<name>.corrupt-<time>` (logged) and a fresh note starts (on the turn and maintainer paths only; the admin API reports it as `corrupt` and moves nothing), and an item without a valid `answer` is dropped on read. The decision model is shown only live (unexpired) items.
- Each update records a `working_note_update` transcript event: `outcome` (`updated`, `unchanged`, `retracted`, `invalid`, `failed`, `writer_failed`, `write_failed`, `skipped_backoff`, `skipped_queue`, `nothing_to_read`), the decision model's id, `durationMs`, `usage`, `purpose: "working_note_decision"`, whether structured output was used, `repairs` (names and counts), each writer call's id, time and usage, the ops (`added` with item ids, class, importance and sources; `closed` with item ids and why; `expired`; `aged`; `deduped`; `writerEmpty`; `rulesRefused`; `droppedUnread`), the note's item ids after the update and the slice's entry ids. No prose. The recall index leaves the event out as bookkeeping.
- `GET /admin/memory/working-note?sessionKey=...` returns a conversation's items with their citations ([API reference](../gateway/API_REFERENCE.md)). No Console UI yet.

### The #200 third arm

#200 compares `sliding_window` against `auto_compact` with a handoff, with the same model, tools, persona, memory snapshot and recall settings, a small context budget (for example 32k) so the window slides many times, a scripted long session with planted facts and an answer key, and probes at fixed points just after each slide (fact recall, decision consistency, rule adherence, in-flight work, re-asking, honesty). The working note adds a third arm, run the same way:

- **The arm:** `contextManagement.mode: sliding_window`, automatic recall on, and the working note on (`routing.backgroundDecisionModel` set, `memory.workingNote.enabled` not false), with learning on (the note runs only when it is) and learned memories set aside for the arm, for example by undoing what it learned between runs or starting each run from the same memory snapshot, so the arm measures the note and not learned memories. The other two arms set `memory.workingNote.enabled: false`.
- **Same script and probes:** the same replayed session, timing and answer key as the other two arms, sent through the Console or the gateway's chat APIs (the only sources the note reads). Rule adherence and in-flight work are the probes this arm should win; fact recall and decision consistency show whether the note adds to recall or only repeats it.
- **The maintainer's cost per turn:** summed from the `working_note_update` events (each decision and writer call's `usage` and `durationMs`), divided by the arm's owner turns, reported beside the arm's own tokens per turn. The events' outcomes give how often an update ran, and how often it failed, was invalid or was repaired.
- **The cache:** the arm's cache hit rate against plain `sliding_window`, since the note sits after the stable prefix and changes only on an update or an expiry.

## Session-end review (#317 phase 2, PR 3)

Per-turn learning (PR 1) sees one turn at a time, so it misses what only shows across a conversation: a correction the owner had to make twice, a reply that helped and one that didn't, a task the owner keeps asking for that a skill would handle. The session-end review looks back over a whole conversation once it has gone quiet. Code: `packages/mindstone-core/src/memory/session-review.ts` (everything that needs no model) and `packages/mindstone-gateway/src/session-review.ts` (the queue and the sweep).

### Trigger

- **No end signal.** The Console sends nothing when a conversation ends (a tab closed, a chat left), so idle time is the trigger. A conversation is reviewed once it has been idle for 30 minutes after its last eligible owner turn, and only if its marker holds at least 4 unreviewed trusted owner turns, or any turn an earlier review left over because its slice was full (`carryOver`), which is due once idle without the minimum. The minimum is checked against the marker, never against how much text fits the decision's budget.
- **Eligible turns** pass the same gate as learning: `memoryLearningEligible` (the owner's own, unscoped, `pi-session`, not a delegated child), `learningSourceAllowed` (the Console and the gateway's own chat APIs, not a connector), not `learningTurnHasOutsideText`, and not a turn that rewound the conversation. The gateway records each such turn at the end of the turn, in the conversation's marker, while the review is on.
- **The marker:** one JSON file per conversation, `<dataDir>/session-reviews/<sha256(sessionKey)>.json`, mode 0600 in a 0700 folder, written whole and renamed into place. It holds the last eligible turn's time, the unreviewed turns (the owner message's transcript id, its reply's id, the ids of the memories recall put in that turn, and when it was recorded), the last review time, the last turn's agent, run and chat model (the review's event is written under that run), and a review in progress (below). Past 200 unreviewed turns the oldest are dropped and counted, never one a review in progress is reading. A marker left with no turns and no review in progress is deleted, whether by a review finishing or by a retract. A marker under the minimum, with nothing carried over or in progress, and no new turn for 7 days is deleted by the sweep. A file that doesn't parse or is incomplete is moved aside as `<name>.corrupt-<time>`; a file under another conversation's name is refused, and the sweep ignores a copied one.
- **Edits and regenerates:** when a rewind settles, the owner messages it took back leave the marker (found as the working note finds them, `working-note-rewind.ts`), and their ids are remembered (the newest 500), so a review already running drops a lesson or skill idea that cites one. This runs whatever the review's setting, since it sends nothing. The working note's own retraction (PR 2) now runs whatever the note's setting too, on a conversation that has a note.
- **The sweep:** a gateway timer, every 5 minutes, started with the gateway, unref'd and stopped when the gateway closes, queues every conversation that is due. A marker modified more recently than 20 minutes (the shorter of the idle time and the resume time below) can't be due, so it is skipped by its modification time without being read, and doesn't count toward the 5,000 markers one sweep reads; a modification time in the future (a clock change) is read anyway. The rest are read in file-name order from where the last capped sweep stopped, wrapping around, so every marker is read within a few sweeps however many there are. Reviews run one at a time, off any reply path, on a sibling of PR 1's queue with its rules: at most 16 waiting, a conversation already waiting is not queued twice, PR 1's 60 s warm and 120 s cold timeouts, and a pause from 30 s doubling to 30 minutes after a failure, during which nothing is queued. `MINDSTONE_SESSION_REVIEW_SWEEP_MS` shortens the sweep for tests (at least 200 ms); it is not a setting.
- **A review in progress:** before the decision call, the review writes a review id, the turns it reads and its start time into the marker; after each lesson or card it writes, it records the memory or approval id and the owner messages it cites. A review still in progress 20 minutes after it started (its gateway restarted mid-review), or whose start time is unreadable or in the future, is due again and resumes under the same id with the same turns: it never writes a lesson citing an owner message it already wrote a lesson from, nor a card for one it already made a card from. Before proposing a card it also skips one when a pending card already carries this review id and an overlapping source, in case the `done` record was lost. Turns recorded meanwhile wait for the next review.

### Inputs

- **The decision model** (`routing.backgroundDecisionModel`, structured output only, the same `completeExact` json-schema path as PR 1) is given the unreviewed turns, oldest first, up to 40 messages (each owner message and the reply to it, with its transcript id, and with each reply the ids of the memories recall put in that turn). Reading stops at the first turn that doesn't fit, so what is read is contiguous; that turn and every later one stay in the marker, marked `carryOver`, for the next review. The text is masked with `redactSecrets` and fitted to 24,000 characters by cutting text, never by dropping a turn: owner messages first, sharing 60% of the budget (short ones whole, the rest evenly, at most 4,000 each), then replies sharing what is left. Each message cut is counted as `over_bound` in the event. It is also given the ids of memories already learned from this conversation (at most 20). Tool output is never included; a reply's stored text is the reply only. The replies are included because judging what helped needs them.
- **The writer** (`routing.backgroundWriterModel`, else the conversation's last chat model, else the decision model, as in PR 1) is given only the owner messages a lesson or skill idea cites, never a reply. Both writer prompts say that text the owner quotes, pastes or forwards from someone else is not the owner's, and to write nothing from it.

### Outputs

The decision answers `SESSION_REVIEW_SCHEMA`, ids and enums only, no prose field:

```
{ lessons:     [{ source_message_ids, importance }],
  helped:      [{ message_id, memory_id | null, note_code: answered | followed_preference | used_memory | completed_task | owner_thanked }],
  didnt_help:  [{ message_id, memory_id | null, note_code: owner_corrected | owner_repeated | wrong_fact | ignored_preference | memory_misled | incomplete }],
  skill_ideas: [{ source_message_ids, kind: procedure | checklist | template | writing | research | other }] }
```

A lesson's and a skill idea's sources are owner messages. A helped or didn't-help entry judges one reply: `message_id` is that reply's id, and `memory_id` is a memory that reply relied on (or that misled it), one recalled into that conversation's turns or learned from it, else `null`.

`parseSessionReviewDecision` follows PR 1's philosophy. Refused, so the review keeps nothing: no JSON object, an array, unparseable JSON, or one of the four lists present but not a list. Refused per item and counted: a lesson or skill idea that cites no owner message in the slice (a reply alone is never a source). Repaired and named with counts only, never the answer's text: a missing list is `[]`; source ids not in the slice are dropped, and so are reply ids among a lesson's or skill idea's sources; a helped or didn't-help entry whose `message_id` is not a reply in the slice, or whose code is outside its set, is dropped; an unknown memory id becomes `null`; a bad importance is 0.5 or clamped; a bad skill kind is `other`; lessons past 4, skill ideas past 2 and signals past 20 per list are dropped; unknown fields are ignored.

- **Lessons:** first, in code, a lesson whose cited owner messages are all already sources of a memory learned from this conversation (by PR 1's per-turn learning, an earlier review, or this one), including memories the owner undid (under `learned/.undone/`, so an undo sticks), is dropped and counted as `already_learned`, with no writer call. Learned memories keep their `source_message_ids` and `turn_ids` whole in the frontmatter (up to 8,000 characters), so long id lists aren't cut. The decision model is shown those memories' ids, but the check does not depend on it. Otherwise the writer writes one to three sentences in the first person ("I should ...") from the cited owner messages only, and answers `NONE` when the owner's words don't state it (the lesson is then dropped). The text goes through `cleanLearnedMemoryText` and is saved with PR 1's `writeLearnedMemory`: kind `lesson`, `lesson: true`, frontmatter `source: session_review`, plus the usual provenance (conversation, session key, the cited owner messages and their replies as turn ids, source message ids, the decision, both model ids, the run and agent). It is indexed at once through the single entry point (`indexSqliteMemorySources`), and it shows in What I learned with Undo; the list and undo code is PR 1's, unchanged. A lesson whose cleaned text exactly equals a memory already learned from the same conversation is also skipped (`deduped`); this rarely matches, since two writers seldom word a lesson the same way.
- **What helped and what didn't:** recorded in the review's transcript event only, as the structured ids and codes above. Nothing in ranking reads them yet; they are for PR 5's weighting signals.
- **Skill ideas go to Approvals, never installed directly.** For each, the writer drafts a skill from the cited owner messages and the idea's kind, as one JSON object in the shape the agent's own `mindstone-skill-proposal` block uses (`id`, `label`, `description`, `goal`, `whenToUse`, `outputs`, `safetyNotes`, `instructions`), every string masked. The draft goes through the same validator as an agent-proposed skill (`parseSkillProposal`), and a valid one becomes a normal `skill_install` card on the Approvals page, with connector `session-review`. Its summary, which the Console's Approvals list and card show, says it is a skill idea from the session review, names the cited owner message ids, and quotes a masked one-line excerpt of the first cited owner message (at most 200 characters, cut by code point), labelled "Excerpt of the owner's message (may quote others)", so an admin can see where it came from; the card also carries `sessionReview: { reviewId, sourceMessageIds }` (in `GET /admin/approvals/<id>`, not shown by the Console). An admin approves it like any proposed skill: approving needs the advanced-settings permission and installs it, exactly as today. When the card is made, a draft that fails validation, a `NONE`, an id already installed or built in, and an id already waiting on another `skill_install` card make no card (counted); a later approval follows the normal skill rules. At most 2 skill ideas per review, and none while 6 session-review cards (`MAX_PENDING_COMPONENTS`) wait for the same agent. Each card also gets an `approval_proposed` transcript event with origin `session-review`.

### Trust

- Only turns that pass the learning gate are recorded, so a Console user's, a connector's, a tenant's or any scoped run's conversation is never reviewed.
- Every lesson and skill idea cites at least one owner message, and the writer sees only those messages. The decision model sees the replies, so a reply that carries someone else's words (an email a tool read) can sway which owner messages it cites, but it can't put words in a lesson: the writer answers from the owner's messages alone, or `NONE`. Text the owner pastes is still the owner's message; the writers are told to write nothing from quoted, pasted or forwarded text, which is the model's judgement, not a check in code.
- Lessons are saved automatically (the approval line: facts, preferences and lessons are saved and shown with undo); skill ideas change behaviour, so they wait for an admin's approval.
- The live config is read before every background call: learning or the review turned off since makes no call.
- **Turning the review or learning off forgets every pending review.** When the sweep or the queue reads the live config without error and finds `memory.sessionReview.enabled` or `memory.learning.enabled` explicitly false, it deletes every session-review marker, a review in progress included, and does nothing else. A config that can't be read changes nothing, and neither does a missing decision model or memory files being off: the review can't run, but pending reviews are kept. A review already running checks the live config before each writer call and again before each write; if it finds its marker gone, it stops (`outcome: "forgotten"`) and writes nothing more.
- A failed decision call, or anything that throws after the review began (a store that can't be written, for example), keeps the review in progress, due again once the queue's pause ends and the marker is old enough for the sweep to read (about 20 minutes); after 3 failures of the same review its turns are dropped (no endless retry), and turns recorded since are not. An invalid answer drops the turns it read (they stay in the transcript, recallable). A failed writer ends that review: what was already written stays, and the turns it read leave the marker.

### Settings

- `memory.sessionReview.enabled`: absent means on, but nothing runs until `routing.backgroundDecisionModel` is set. It runs only while `memory.learning.enabled` is not false, the same consent rule as the working note: learning off turns the review off too. Off means no call and no turns recorded, and turning the review or learning off forgets every pending review. A config that can't be read changes nothing.
- In the admin API, turning it off is free and turning it back on from false needs the advanced-settings permission, like `memory.learning.enabled` and `memory.workingNote.enabled`.
- `mindstone doctor` and `GET /admin/doctor` report `memory.sessionReview`: off and why, or on (a warning when `routing.mode` is not `pi-session`). The decision model's reachability is the `memory.learning` line's.

### Record

One `session_review` transcript event per review: `outcome` (`reviewed`, `invalid`, `failed`, `writer_failed`, `nothing_to_read`, `forgotten`), the review id, the decision model's id, `purpose: "session_review"`, `durationMs`, `usage`, whether structured output was used, `repairs` (names and counts), the slice's counts (turns, read, missing, left for later, `over_bound`, dropped past the ceiling, whether it resumed) and entry ids, the lessons written (memory id, importance, source ids), lesson counts (proposed, written, writer empty, `already_learned`, deduped, already written before a restart, retracted, write failed, refused, turned off), `helped` and `didnt_help` as parsed, the skill ideas carded (approval id, kind, source ids), skill counts (proposed, carded, writer empty, invalid, clash, capped, already carded before a restart, retracted, refused, turned off), each writer call's model, purpose (`session_review_lesson_writer`, `session_review_skill_writer`), time and usage, and on a failure the pause and attempt count. No prose: never the conversation's text, a lesson's text or a skill's fields. The recall index leaves the event out as bookkeeping, like `memory_decision` and `working_note_update`. There is no new admin route: lessons show in What I learned, skill ideas on the Approvals page.
