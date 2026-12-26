# Data classification, model-per-classification, data zones and leak monitoring: implementation design (#324)

Status: **DESIGN; PRs 1, 2 AND 3 BUILT; EVERY MODEL CALL CHECKED, READS AND EGRESS NOT YET.** PR 1
(§9: the policy core in `packages/mindstone-core/src/classification/`, with its doctor checks and
`scripts/smoke-classification.sh`), PR 2 (the turn ledger, preflight, notices, the conversation level
and the stub event writer: `ledger.ts`, `sidecar.ts`, `events.ts`, `turn.ts`, the gateway's
`classification-gate.ts`, and `scripts/smoke-classification-preflight.sh`) and PR 3 (the call scope
and the guarded Pi runtime, the payload backstop, titles, summaries, the vision describer and the
background jobs: `scope.ts`, the gateway's `classification-runtime.ts`, and
`scripts/smoke-classification-ticketed.sh` and `scripts/smoke-classification-inventory.sh`) are built.
With classification on, each turn's required content is labelled and routed or refused before its
first model call, and every Pi model call (tool rounds, Pi's compaction, a fallback, cache warming,
titles, summaries, the vision describer, learning and the working note) is checked against the model
it actually reaches. Recall, embedders, reads and egress are not checked yet (PRs 4 to 7). An
`approval` outcome refuses until PR 10, and its notice says so. With the `classification` block
absent, or off, nothing changes. PRs 4 onwards are not built. Every statement
about how the gateway behaves today names the file and function it comes from; everything else is
proposed. Not for the Monday evaluation: this is roadmap work.

PR 1 settles three points this design left open:
- **Monotone table.** The clearance list is monotone by construction (the level → models view
  lists a rule at its level and every level below). Validation instead refuses a rule an earlier
  one shadows, since a first-match list would never reach it and the table would not say what applies.
- **Unknown level ids** count as the top level: an unknown label is treated as the most sensitive,
  never as unlabelled. Content with no label at all takes `defaultLevel` (fail-open, D5).
- **A level with no outcome** refuses an uncleared destination. Under fail-open no destination is
  uncleared until an admin adds a rule, so this changes nothing by itself.
- **Over-long model ids fail closed (accepted exception to D5).** The matcher doesn't read an id
  over 512 characters, which no registry id reaches but a client-supplied id can. Such an id takes
  the top level when there are no rules (fail-open holds), the catch-all's level when one covers
  every `provider/model` id (`*` or `*/*`), and the lowest level when rules exist but none covers
  every id, since it can't be checked against the rules that would restrict it (§4.1).

PR 2 settles these:
- **`pi-session` history is the conversation level, not the old transcript entries.** Pi sends its
  own session file, which holds only messages that were sent; a refused message never entered it. So
  on `pi-session` the ledger takes the sidecar's level for the history, plus the turn's newest user
  entry, the newest entry with text and the system entries. On the `pi` route (and the mock provider)
  every stored entry counts, as §3.2 says, so a refused message keeps that conversation at its level.
- **An entry with no label** (stored before classification was on, or by a writer that doesn't label)
  is `legacyLevel` raised by detectors over its text in the ledger, so a missed label can't carry a
  credential past preflight.
- **The rewind.** A raise records the raising user message's hash and run. An edit or regenerate is
  decided on the conversation as it will be once the rewind settles, but only when the conversation
  as it is would not allow the same model; the session must then move (`mustRewind`), or the turn is
  refused unsent. Settling drops the taken-back messages' raises (never the run's own); an undone
  rewind changes nothing, since nothing was lowered.
- **Every sent turn records its level**, on every route: read back only on `pi-session`, and on any
  route it is what a connector conversation's reset finds. A level that can't be written fails the
  turn. A damaged sidecar counts as the top level.
- **Reset** (`POST /admin/classification/sessions/<id>/reset`, advanced settings, audited) works on a
  connector conversation only: its later turns run in `<key>:reset-<n>`, a fresh transcript and Pi
  session. Any other conversation gets `409`: the user starts a new one. Rotation applies only while
  classification is on.
- **An `enabled: true` block that doesn't validate refuses every turn** until it is fixed (the doctor
  fails it too), and entries stored meanwhile are labelled at the top level. Off and invalid changes nothing.
- **Core's chat turn replays a handoff only into the session that wrote it**, with or without the
  block (the follow-up to PR 2), as the gateway has since #38.
- **One turn at a time per conversation** decides and records its level (an in-process lock in the
  gateway, and in CLI chat), so a concurrent turn never reads a level that is about to rise. The lock
  doesn't span processes (CLI chat and the gateway on one session key); the last check below covers
  that on `pi-session`.
- **The last check before a turn is sent.** The Pi providers call a check with the model they
  actually resolved (Pi answers an id it doesn't know on its default model), inside the Pi session's
  file lock on `pi-session`, after any rewind: the turn's level and the conversation's level as it is
  then (a concurrent turn may have raised it since preflight) must be within that model's clearance,
  or nothing is sent (a moved rewind is put back) and the turn is refused with a notice. PR 3's
  runtime wrapper extends this to every call; this check covers the turn's first call only.
- **A route target must be in Pi's registry** on the Pi routes: Pi answers an id it doesn't know on
  its default model, usually the one the turn was routed away from. CLI chat doesn't check the
  context-window fit yet, and a routed turn keeps the agent's window setting.
- **Unlabelled entries on `pi-session`** (stored before classification was on) are scanned by the
  detectors every turn, since the conversation level holds no raise for them.
- **On the `pi` route a refused or edited-away message stays in the transcript**, so it holds that
  conversation at its level for good (the Console's "edit the message" helps only on `pi-session`).
- **An auto-compact handoff is recorded at the level of every entry its tail can copy**, refused and
  taken-back messages included, never below the turn's level.
- **Open items with an owner PR** (so they aren't lost):
  - **A refused or edited-away message pins the conversation's level on the `pi` route** (the
    transcript-built window still holds it). Owner: **PR 5**, which can leave refused entries out of
    the window and give the `pi` route its own rewind of labels.
  - ~~No context-window check when CLI chat routes.~~ Done in PR 3: a CLI route target must be one
    the provider lists, and its window must take the conversation.
  - ~~CLI chat's handoff session check applies only with classification on.~~ Done: the follow-up PR
    makes it always on (`scripts/smoke-handoff-session.sh`).
- ~~Known gaps until PR 3~~ (titles, summaries, the vision describer, learning and the working note,
  the route note read back on the `pi` route): closed by PR 3, below. A delegated child's task is
  labelled by detectors only; the parent's level as its floor is PR 7's.

PR 3 settles these:
- **The ticket travels in the call scope, not in `MindStoneChatRequest`.** Each turn and background
  job runs in an `AsyncLocalStorage` scope (`withClassificationScope`, core `scope.ts`) holding the
  policy, the ticket preflight minted and the content's level, read again on each call. Both Pi
  providers' runtimes are wrapped (`guardModelRuntime`), so every method that sends to a model
  (`completeSimple`, `complete`, `streamSimple`, `stream`, `streamDeferred`, `fetchDeferred`; the
  registry an extension gets calls the same runtime) checks the model it is actually handed against
  that scope before sending: a forged or other-policy
  ticket, a call outside any scope (once the gateway's config source says classification is on), a
  call after the turn's scope closed (a cache-warming timer), and a model not cleared for the level
  are all refused. A refused stream ends at once with an error message, the way Pi's own setup
  failures do, and a refused promise rejects; the message is a fixed phrase with no digits
  (`CLASSIFICATION_REFUSAL_MARKER`), so Pi's retry rule (status codes anywhere in the text) never
  retries a refusal, and the gateway reports a turn as refused only when its failure carries that
  phrase (a refusal Pi swallowed, such as a threshold compaction, never mislabels a later failure). Threading the ticket through every
  request type would add a type check but no runtime protection the scope doesn't already give.
- **The backstop** (M3) runs in the Pi session's `onPayload`: detectors over the whole request (the
  system prompt, history, tool results, tool-call arguments), with the turn's level, against the model
  actually called. A hit the model isn't cleared for stops the request, raises the conversation to
  what it carried (with no message hash: no rewind lowers it), and the turn ends with the usual
  refusal notice. Until PR 7 masks detector hits in tool output, a credential in a tool's output on a
  model cleared below it ends that turn and raises the conversation (D1's false-positive cost).
- **Pi's compaction and fallback** (M4, the first call's fallback) are the runtime wrapper's: the
  model Pi actually calls is checked. An overflow compaction refused mid-turn ends the turn with the
  notice; a threshold compaction refused is skipped by Pi itself (the turn goes on, uncompacted). The
  gateway-requested compaction (M5) runs inside the turn's scope; refused, it fails and is skipped
  (the handoff is still written). A refusal raises the conversation only for a payload hit (content
  that entered unlabelled); a model refusal raises nothing, since nothing new entered.
- **Titles and summaries** (M6, M7) are judged at the highest of the conversation's stored level and
  transcript labels (when the request names a conversation), the level any supplied message was
  stored at (a per-user index under `<dataDir>/classification/content/`, text hashes keyed with the
  install key and level ids only, newest 5,000 per user; writes aren't locked), the detectors, and the top level when no conversation is named. A
  title no model is cleared for is made without one (its first words, detector spans masked); a
  summary is refused (`409 classification_refused`, with the notice).
- **The vision describer** (M9): a vision model not cleared for the turn's level isn't sent the
  image; the image gets the usual "can't be seen" note with the reason, and the turn goes on.
- **Memory learning and the working note** (M8, M11) are skipped (`skipped_classification`, nothing
  sent) when the conversation's level is above `memory.maxLevel` or above what the decision model or
  the writer is cleared for; otherwise their calls run in a scope at that level. The decision model's
  own wire call (`/v1/systemone`) is checked like any model call.
- **Pi resources:** with classification on, every turn, the gateway's and CLI chat's and the TUI's,
  gets `noDiscoveredExtensions` and `noContextFiles` (no configured extension paths either);
  MindStone's own extension factories still load. No setting turns them back on, so there is no `classification.pi_resources` doctor line.
- **The route note is a gateway note:** its whole template is taken out of stored replies before a
  model reads them, like the approvals note. The template is recognised whether or not classification
  is on (the strip doesn't know the config), so a model reply whose own paragraph is exactly that
  sentence ("(This conversation holds X data, which A isn't cleared for, so B answered.)") would lose
  it; that is the only change with classification off, and no model writes it unprompted.
- **A refusal after the model already wrote text** (round 1 wrote and called a tool, round 2 was
  stopped) still ends the turn as refused: the executor throws on a final error carrying the marker,
  so the notice, the event and the raise happen, and round 1's text is not stored as the answer.
- **The inventory** is `scripts/smoke-classification-inventory.sh` (the repo has no unit test runner):
  every low-level model call in every package, counted per file, with a self-test that an unguarded
  call and an unwrapped runtime fail. Embedders are listed and checked from PR 4.
- **Known gap until PR 5:** a refused or routed message is still indexed for recall after the turn,
  as every message is today, so recall could later bring it into a turn on a less-cleared model.

Companion and prior docs:

- `../refactor/SENSITIVE_CONTEXT_ROUTING.md` (June design spike). This design builds a narrower
  part of it: ordered levels, not free label sets, and no declassification bridge in v1 (§10).
- `MICROSOFT_TENANT_INTEGRATION_DESIGN.md` (the Purview phase, §8, builds on its D6 and §5).
- `KNOWLEDGEBASES.md`, `SANDBOX.md`, `FILES.md`, `DELEGATION.md`, `../refactor/MEMORY_STRATEGY.md`.
- Issues: #324 (this), #323 (usage ledger and export, which shares the admin dashboard), #317
  (the decision-model pattern), #223 (per-conversation sandboxes).

There is no separate approvals or memory operations doc. Approvals live in
`packages/mindstone-core/src/channels/approval.ts` and `approval-actions.ts`. Their gateway
routes are in `handleAdminRequest` (`/admin/approvals`, index.ts). Memory is covered by
`MEMORY_STRATEGY.md` and by the code cited below.

---

## 0. Clint's model, restated as requirements

From the issue comment of 2026-12-05:

| # | Requirement | Where in this doc |
|---|---|---|
| R1 | An admin maps each level to the models allowed to see data at that level. | §1, §4 |
| R2 | The gateway enforces this when a call is made. If the turn holds data the model isn't cleared for, the turn is routed to an allowed model, the data is redacted, or the turn is refused, per policy. The user is told which happened and why. | §3, §4 |
| R3 | An admin designates a folder, KB, connector or upload area as a zone with a level. File, KB, memory and tool reads from the zone are filtered by the model doing the reading, including delegated children and the sandbox. | §5 |
| R4 | Upload and ingest assign a level. Either the user picks one, or the decision model proposes one and the user confirms. The level is never below the zone's. Labels carry through memory and recall. | §2 |
| R5 | Purview later: read sensitivity labels, map them to levels, report events back. | §8 |
| R6 | There is one policy check in the gateway before every model call and every read, so every surface (Console, connectors, CLI, App Engine) gets the same rules. | §3 |
| R7 (issue body) | Admins see flagged events, never chats. Each event has a redacted excerpt. Aggregates and export work as in #323. | §6 |

The feature is **off by default** (`classification.enabled: false`). Off, no code path changes
behaviour. That keeps every PR in §9 shippable on its own.

---

## 1. Levels

### 1.1 Config

```jsonc
"classification": {
  "enabled": false,
  "levels": [                       // lowest first; the order IS the ordering
    { "id": "public",       "name": "Public" },
    { "id": "internal",     "name": "Internal" },
    { "id": "confidential", "name": "Confidential" },
    { "id": "restricted",   "name": "Restricted" }
  ],
  "defaultLevel": "public",         // content with no label from any source (§2.6); fail-open, D5
  "models": { ... },                // §4.1
  "outcomes": { ... },              // §4.2
  "zones": [ ... ],                 // §5
  "detectors": { ... },             // §2.5
  "events": { ... }                 // §6
}
```

- **Ordering is the array order.** Level comparison is index comparison. Labels form a total
  order, not a lattice: `restricted` outranks `confidential`, and nothing else is expressed.
  Category labels ("credentials", "customer data") are kept as *reasons* on a label, not as levels
  (§2.7). They show in events and notices but are never compared.
- **Ids are stable; names are display text.** Renaming a level changes `name` only. Removing or
  reordering a level that labelled content exists at is refused by validation. The Console shows
  how many labelled items, chunks and zones each level holds, so it is never silently remapped.
- **2 to 8 levels.** The default set is the four above. An admin can rename them (for example to a
  government-style scheme) or add one between two others.
- **Validation** lives in core config (`packages/mindstone-core/src/config/types.ts` gains a
  `classification` block; it is parsed in `config/load.ts`) and is reported by `mindstone doctor`.
  It checks: unique ids, `defaultLevel` names a level, every zone and model rule names a level, and
  the §4.1 table is monotone.
- **Who may edit:** every `classification.*` change needs the advanced-settings permission. That is
  the same gate as `sandbox.*` and `routing.pi.*` (`AdminPermissions.advancedSettings`, admin-api.ts),
  and each change is audited through `appendAdminAudit` (index.ts).
  **Built (pulled forward from C1's gateway half):** `classification` is an editable section of
  `PATCH /admin/config/<section>`, with `GET /admin/config/classification` for the block, whether it
  is on and valid, its errors and warnings, fail-open, the levels and the doctor's lines. Every change needs
  the advanced-settings permission, checked before the block is validated. A block that doesn't validate can't be turned on
  (`422`, not written), so an invalid `enabled: true` is never stored from the API; an invalid block
  that is off is stored with its problems as warnings, so a broken block can always be turned off. The detector named `credential` is shown and edited like any
  setting (the admin API's secret masking would otherwise hide it). Not yet: refusing the removal or
  reordering of a level that labelled content exists at (it needs the label counts the Console shows,
  C1), and the Console screen itself (C1).

### 1.2 The label

One shape everywhere: transcript entries, memory and KB chunks, stored files, events.

```ts
type ClassificationLabel = {
  level: string;                     // a level id
  by: "zone" | "user" | "decision" | "detector" | "inherited" | "purview" | "default";
  zone?: string;                     // the zone id, when one set or floored it
  reasons?: string[];                // detector categories / decision reason codes, never text
  decision?: { model: string; confidence: number; schema: number };   // when the decision model proposed it
  confirmedBy?: string;              // the user id that confirmed or picked it
};
```

The effective level of any piece of content is the **maximum** of every label that applies to it.
A source can raise a level but never lower it, except by the explicit, audited relabel in §2.8.

**Only the gateway writes labels.** Today client metadata is spread into transcript entries:
`requestBodyMetadata` (index.ts) strips only keys starting `__mindstone`, and `/chat/send`, App
Engine runs and connector user entries copy it in. So the label lives in a top-level entry field,
`classification`, never in `metadata`. `requestBodyMetadata` also drops any client-sent
`classification` key. A user's level pick (§2.2 step 5) arrives as its own request field. The
gateway validates it and treats it as a floor; it never takes it as the label.

---

## 2. Where labels come from

### 2.1 Zones (the floor)

A zone is a named place with a level (§5). Everything read from a zone is labelled at least the
zone's level (`by: "zone"`). The zone level is a floor: a user, a detector or the decision model
can raise an item above it, never below.

### 2.2 Upload and ingest

**Today.** There are two upload paths and both store text without a label:

- KB document upload: `POST /admin/personas/<id>/knowledgebases/<kb>/sources` and
  `POST /admin/knowledgebases/documents/sources`. Both go to `addKbDocument`, then
  `storeKbTargetDocument` (index.ts, in `handleAdminRequest`), then `storeKbDocument`
  (core `knowledgebase/documents.ts`), which writes a `mindstone-upload: 1` header and the text.
- KB ingest: `ingestMindStoneKnowledgebase` (core `knowledgebase/load.ts`) for host-placed, folder
  and URL sources, and `ingestApprovedPrivateKnowledgebase` for an agent-proposed private KB. Folder
  and URL sources already take an operator-written `sensitivity` string. It is stamped on every
  entry (`parseExternalSources`, core `knowledgebase/sources.ts`) and shown in recall text
  (`load.ts`, "Sensitivity: …"), but nothing enforces it.

Chat attachments are a third path:

- A non-image file part that reaches the gateway is not read. It is stored as
  `ATTACHMENT_NOT_READ_NOTE` (`partText`, index.ts).
- The Console can extract a file's text itself and put it into the message
  (`BaseClient.addFileContextToMessage` in the Console repo). The gateway then sees that text as
  part of the user's message.

**Proposed.**

1. **The upload route takes a `classification` field** (a level id). The gateway refuses a level
   below the zone's floor with `422 below_zone_floor`, and below the detectors' finding with
   `422 below_detected_level` (§2.5). Without the field, the item is stored at the floor
   (`by: "zone"`) and the detectors run. A Console upload always sends the field, because the
   picker in step 3 makes the user choose. The CLI and the API keep working without it.
2. **The decision model proposes.** A new `POST /admin/classification/propose` takes
   `{ zone, title, content }` and returns
   `{ floor, detected, proposed, confidence, reasons, reliability }`. It stores nothing, and it
   follows the decision-model pattern of `MemoryLearningQueue.#learn` (memory-learning.ts):
   - one structured call with a JSON schema (`CLASSIFICATION_DECISION_SCHEMA` in core, beside
     `MEMORY_DECISION_SCHEMA`);
   - an answer validated strictly in code whatever the provider promised (`parseClassificationDecision`,
     modelled on `parseMemoryDecision`);
   - an invalid answer or a failed call proposes nothing. The page then asks the user to pick, with
     the floor preselected;
   - the same timeout and backoff shape (`LEARNING_*_TIMEOUT_MS`, `LEARNING_BACKOFF_*`);
   - a usage record whose purpose is `classification_decision`, for #323.

   The model is `classification.decisionModel`, else `routing.backgroundDecisionModel`. **It sees
   the content, so it must itself be cleared for the zone's level** (§4.1). If it isn't, nothing is
   proposed and the page says why.
3. **The user confirms.** The Console's Documents page and each persona's KB documents list get a
   level picker. It shows the proposal with its confidence and **reliability**: how often this
   decision model's proposals matched what users confirmed, as "agreed with 47 of the last 52
   confirmed labels", counted per model from the confirm events (§6). This is the net-arbiter
   rule: a decision comes with its track record shown. Levels below the floor are not offered.
   Confirming sends the upload with `classification` and `confirmedBy`.
4. **KB ingest** labels each index entry: the source's own level (the zone, or the KB's
   `kb.json` level, or the existing `sensitivity` field mapped to a level id when it names one),
   raised by detectors over each entry's text. The label is stored on the entry in `index.json`
   (`MindStoneKbIndexEntry` in core `knowledgebase/types.ts` gains `classification`; the existing
   `sensitivity` string stays for compatibility). Ingest makes no decision-model call: it is
   extractive and makes no model calls today (KNOWLEDGEBASES.md, top), and stays that way. A
   folder or URL source the decision model should classify is uploaded instead, or relabelled by
   an admin.
5. **Chat attachments and prompts.** The Console's composer gets an optional level picker for the
   message and its attachments. It goes to the gateway as request metadata
   (`mindstone.classification`, read beside the existing `turnImagesMetadata` in the
   `/v1/chat/completions` handler, index.ts). Detectors run on the message text, including text
   the Console added from a file. The message's label is the max of the picker, the detectors and
   the connector zone (§5). The exact shape of `addFileContextToMessage` output must be checked
   in the Console PR, so that attached text can be told apart from typed text where possible.

### 2.3 Memory carry-through

**Today.** Labels have nowhere to live in memory:

- Transcripts are indexed for recall after each turn: `queueRecallIndex` (index.ts) calls
  `indexSqliteMemoryTurn` (core `memory/sqlite-memory.ts`).
- Learned memories are written by `writeLearnedMemory` (core `memory/learning.ts`), called from
  `MemoryLearningQueue.#learn`.
- Approved memory writes go through `approveProposedAction` (core `channels/approval-actions.ts`).
- Chunks and sources have a `metadata_json` column, and `memory_search` has a `scope_json` column
  that recall filters on in SQL (`sqlite-memory.ts`, the `json_extract(s.scope_json, …)` clause).

**Proposed.**

- **Transcript entries carry their label** in the gateway-only `classification` field (§1.2). One
  helper, `labelEntry`, is called at every append site. User entries are appended by each surface's
  handler *before* the route runs:
  - `runDelegateChild`;
  - `executeGatewayRpc`;
  - the App Engine run handler;
  - `/chat/send`;
  - `/v1/chat/completions`;
  - `/v1/responses`;
  - `handleConnectorInbound`.

  Labels:
  - A user entry gets the label from §2.2 step 5.
  - An assistant entry gets the turn's high-water level (§3.3): a reply written from Restricted
    context is Restricted.
  - Tool and event entries get the level of what they hold.
  - **`/chat/inject`** (index.ts) writes any role with caller-chosen metadata. Its entries get
    detectors plus `classification.injectLevel` (default: `defaultLevel`, so Public under fail-open;
    an admin who restricts models should raise it, and the enable-step warning list says so).
- **Writers outside the gateway** label too:
  - The Pi terminal adapter appends transcript entries itself (`mindstone-pi-adapter/src/index.ts`).
  - CLI chat and core App Engine runs append through `runMindStoneChatTurn` (core `chat/run.ts`).
  - Both are labelled at `classification.hostLevel` (default: `defaultLevel`), because they share
    the recall index with the gateway. The same advice applies as for `injectLevel`.
- **Labels are raised by overlay, never by rewrite.** Transcripts are append-only. A later raise
  (§6.4) is a `classification_raised` event entry naming the entry ids. Readers take the max.
  Re-labelling a chunk must not go through the `memory_chunks_search_rewrite` trigger
  (`sqlite-memory.ts`), which drops the chunk's search row until reconcile. The `level_rank` update
  is a direct write to `memory_search`.
- **Chunks inherit their entry's level.** `indexSqliteMemorySources` writes it into the chunk's
  `metadata_json` and into a new `memory_search.level_rank` integer column. That column is added
  by a migration, like the existing `ALTER TABLE memory_chunks ADD COLUMN embedding_spec`. Recall
  can then filter in SQL (`level_rank <= ?`) *before* ranking, so chunks the model can't see don't
  use up the top-k.
- **The #317 nightly journal** (PR 4, not on main yet) is a memory file written from stored
  content. It gets `classification` frontmatter like a learned memory: the max level of what it
  summarises, capped by `memory.maxLevel` the same way.
- **Learned memories** get `classification` frontmatter: the max level of the user entry, the
  reply and every recalled memory id the decision saw (`LearningTurn.recalledMemoryIds`).
- **`classification.memory.maxLevel`** (default `confidential`) answers the issue's example
  "memory doesn't store Restricted text":
  - A turn above it makes no learning call. `MemoryLearningQueue.enqueue` records a new outcome,
    `skipped_classification`, beside `skipped_queue`.
  - Entries above it aren't indexed for recall either. `indexSqliteMemorySources` writes a
    placeholder chunk ("a Restricted turn on <date>") with no text and no embedding. `redactSecrets`
    masks only credentials today, so card numbers or zone-labelled text would otherwise be indexed
    as they are.
  - The transcript itself is the record and keeps the text, as it does today.
- **Approved proposals carry their turn's level.** `approveProposedAction` (core
  `channels/approval-actions.ts`) writes these from text the model wrote in a turn:
  - `memory_write` memory files;
  - `skill_install` skills;
  - `workflow_create` workflows;
  - `persona_kb_create` private KBs;
  - `persona_create` personas.

  Each proposal records the proposing turn's high-water level when it is made. Approval writes the
  file with that label (frontmatter, or the KB entries' label). Approval is refused when the level
  is above `memory.maxLevel` (memory) or above the agent-files zone's level (skills, workflows and
  personas, which reach every later turn as `defaultLevel` content, §2.6). Without this rule,
  approval would turn Restricted text into unlabelled agent files.
- **Owner-written memory files** (discovered by `discoverFileMemoryDocuments`, core
  `memory/file-memory.ts`) take an optional `classification:` frontmatter key, floored by the
  memory zone (§5).
- **Handoffs.** An auto-compact handoff (`writeAutoCompactHandoff`, core
  `lifecycle/auto-compact.ts`) is the session's verbatim tail, written to one install-wide file.
  - The gateway replays it only into the session that wrote it (`handoffSessionKey` check in
    `runConfiguredRouteUncounted`).
  - **Core's CLI path didn't check:** `runMindStoneChatTurn` (core `chat/run.ts`) replayed the
    current handoff into any owner turn, so a Restricted gateway conversation's tail could reach CLI
    chat on any model.
  - The fix: PR 2 gave core's replay the same session check with classification on, and its
    follow-up makes it always on. The handoff file records its session's level, and a replay checks
    it like any required content.

### 2.4 Recall carry-through

`recallMindStoneMemory` (core `memory/recall.ts`) already filters hits in stages and records why
each was dropped: `owner_only`, `scope_mismatch`, `duplicate_text`. Classification adds one
stage, `above_clearance`. It drops hits above the clearance of the model the turn will run on
(§3.2), and records the hit ids, never their text. Hits that survive keep their label, so a
Restricted fact recalled into a turn raises that turn's level (R4). The same filter applies to:

- KB hits: `KnowledgebaseRecallProvider` (core `knowledgebase/recall.ts`), using the entry label
  from §2.2 step 4;
- the memory tools: `runMemorySearch` and `runMemoryRead` (core `memory/search-tool.ts`), added
  per turn by `memoryToolsForTurn` (memory-tools.ts);
- the Pi terminal adapter, which calls `recallMindStoneMemory` itself
  (`packages/mindstone-pi-adapter/src/index.ts`). It gets the filter by passing its model id.

### 2.5 Deterministic detectors

**Today.** `redactSecrets` (core `memory/redact.ts`) masks recognisable credentials: PEM and PGP
private keys, `sk-` keys, Stripe, Slack, GitHub, GitLab and npm tokens, AWS key ids, Google API
keys and JWTs. It is used before chat text is indexed and on error text. The patterns are linear
by construction and timed by `scripts/smoke-redact.sh`.

**Proposed.** A `detectClassified(text)` function in core `classification/detectors.ts` returns
`{ category, start, end }[]` and reuses those patterns. It adds:

| Category | Rule | Default level |
|---|---|---|
| `credential` | the `redactSecrets` patterns | restricted |
| `payment_card` | 13 to 19 digits with optional separators that pass the Luhn check and an issuer prefix | confidential |
| `us_ssn` | `ddd-dd-dddd` minus the invalid ranges | confidential |
| `iban` | country code, check digits and length per country, mod-97 check | confidential |

- An admin maps each category to a level in `classification.detectors` and can turn any of them
  off.
- `payment_card` defaults to Confidential, not Restricted. A Luhn-valid 16-digit string turns up
  in logs and test data often enough that a Restricted default would refuse whole conversations
  on false positives.
- **In tool results and command output, a detector hit masks the span** (as `redactSecrets`
  does) rather than raising the turn. The model gets "[payment card]", and the turn stays at its
  level. Raising instead is a per-category option. This keeps one stray JWT in `bash` output from
  making a conversation sticky (§3.3). In user messages and uploads, hits raise the level as
  described next.
- A path rule (`id_rsa`, `*.pem`, `.env` read through the sandbox's `read`) lives in the read
  wrapper (§5.4), not in `detectClassified`.
- New patterns must keep the linear-time rule and join the smoke test.
- Detectors are cheap and run inline on every labelled path: prompts, tool results, uploads and
  ingest entries.
- A detector hit raises the level with `by: "detector"` and the category as a reason.
- Detectors never lower a level. A clean scan proves nothing.

### 2.6 Content no source labels

Identity files, persona prompts, skills, invariants, owner instructions and text with no zone take
`classification.defaultLevel` (default `public`, because the install fails open, D5). An admin
who wants them treated as Internal sets the "agent files" zone (§5) to `internal`.

### 2.7 Reasons, not extra levels

Category labels ("credentials", "customer data") ride as `reasons` on a label. They appear in the
user notice ("contains a credential") and in events. They don't change the comparison. If an
organisation needs a category rule ("credentials never go to any model whatever their level"),
it maps that category to the top level and gives the top level no models (§4.1).

### 2.8 Relabelling

An admin with advanced settings can relabel a KB document, a zone or a memory file down. Each
relabel is audited with the old level, the new level and who did it. It never happens implicitly.
A turn's level only goes up within a conversation (§3.3).

---

## 3. One enforcement point

### 3.1 The shape

- **Core gets a function that is pure apart from minting the ticket** (it records each ticket it
  issues, below), in `packages/mindstone-core/src/classification/policy.ts`:

  ```ts
  decide(request: PolicyRequest, policy: ClassificationPolicy): PolicyDecision
  type PolicyRequest = {
    flow: "model_call" | "embed" | "read" | "tool_egress" | "memory_write";
    destination: { kind: "model" | "embedder" | "tool" | "connector" | "zone" | "memory"; id: string };
    level: string;                         // the max level of what would cross
    labels: ClassificationLabel[];         // for the reasons and the event
    actor: { audience: RouteAudience; userId?: string; agentId: string; sessionKey: string; delegateChild: boolean };
    purpose: string;                       // #323's purpose names: chat_reply, tool_round, title, summary, compaction, …
  };
  type PolicyDecision =
    | { outcome: "allow"; ticket: PolicyTicket }
    | { outcome: "route"; to: string; ticket: PolicyTicket }
    | { outcome: "redact"; drop: LabelRef[]; ticket: PolicyTicket }
    | { outcome: "refuse"; notice: Notice }
    | { outcome: "approval"; proposal: ExceptionProposal; notice: Notice };
  ```

- **Tickets are enforced in the types and at runtime.** Every path that sends text to a model or
  embedder must hold a `PolicyTicket` for that destination and level.
  - A ticket is bound to one destination id and one maximum level.
  - **The type check:** the guarded entry points require a ticket. For `completeChat` it goes in
    `MindStoneChatRequest`, not the `MindStoneModelProvider` signature (core `provider/types.ts`),
    so the mock provider, the CLI and core's runner change only by passing it through. The others
    are `completeBrief`, `completeExact`, the vision describer, `compactSession` and `embedTexts`.
  - **The runtime check:** a brand type can be forged with `as PolicyTicket`, so `decide` also
    records each ticket it mints in a module-private `WeakSet`. The guarded entry points refuse a
    ticket it doesn't hold.
  - **The low-level runtime is wrapped too.** The Pi `ModelRuntime` that `#load()` returns (in
    pi-provider.ts and pi-session-executor.ts) is wrapped so that `completeSimple` and
    `streamSimple` refuse a call made without a ticket for the turn in scope, **and check the
    actual `model` argument's clearance against the turn ledger's live level**. Holding a ticket
    isn't enough: the model the runtime is asked to call is the one that receives the text. That catches calls the
    gateway never wrote: Pi's cache warmer re-sends the whole context with `streamSimple` when
    `cacheWarming` is set (vendored Pi `cache-warmer.ts`; the gateway turns it off unless the owner
    sets it, `disablePiCacheWarmingUnlessSet`), and Pi's compaction and branch summarization run
    inside the session.
  - Off (`enabled: false`), `decide` always returns `allow` with a ticket, so the signatures change
    but the behaviour doesn't.
- **An inventory test keeps it whole.** `classification-inventory.test.ts` greps **every package**
  (gateway, core, CLI, Pi adapter) for the low-level calls: `completeSimple(`, `streamSimple(`,
  `session.prompt(`, `session.compact(`, `embedTexts(`. It fails when one appears outside the
  guarded wrappers listed in §3.4.
- **Pi's discovered extensions and context files.** On owner turns, Pi loads discovered
  extensions, which are arbitrary code with network and model access, and context files (AGENTS.md
  and the like), which enter the system prompt unlabelled. Only non-owner turns get
  `noDiscoveredExtensions` today (`piSessionResourceOptions`, pi-session-executor.ts). With
  classification on, every turn gets `noDiscoveredExtensions` and `noContextFiles`; MindStone's own
  extension factories still load. `mindstone doctor` fails `classification.pi_resources` when a
  config turns them back on.
- **Every decision that isn't a plain `allow` writes one event** (§6). So does an `allow` that
  crossed a zone or carried a detector hit.

"One policy check" means one function and one config, called at each crossing. It does not mean
one physical place. A turn crosses several boundaries (the first call, tool rounds, background
calls, embeddings), and each needs the check at the point where its destination is known.

### 3.2 Preflight: required content routes, optional content filters

At the start of a turn, `runConfiguredRouteUncounted` (index.ts) builds a **turn ledger**. That
function is where every surface's turn goes: the Console and the OpenAI-compatible API
(`/v1/chat/completions`, `/v1/responses`), WebChat (`/chat/send`), RPC (`executeGatewayRpc`),
connectors (`handleConnectorInbound`), App Engine, and delegated children (`runDelegateChild`).
The ledger records:

- the **required** content and its level: the user's message (§2.2 step 5), the conversation
  history the prompt window will send (transcript entry labels, §2.3), the connector zone, the
  handoff replay, and the agent files (§2.6);
- the session's stored high-water level (§3.3).

Planning happens inside the runner (`PiSessionAgentRunner.run`, pi-session-runner.ts; the
provider route runner, core `runner/provider-route-runner.ts`), and the runner also picks the prompt
window. So the preflight can't wait for the window. It takes **every** transcript entry of the
session as required content, which is conservative.

- The ledger level goes to `decide({ flow: "model_call", destination: <model from
  resolveRouteModel> })` in `runConfiguredRouteUncounted`, before `runGatewayRunner` is called.
- The chosen model's clearance is passed into `runInput.memoryRecall`, so `planMindStoneRoute`
  (core `routing/run.ts`) recalls only at that clearance.

The outcomes:

- `allow`: the turn runs on the chosen model.
- `route`: the model is replaced for this turn by the policy's target for that level (§4.2). The
  agent's model setting doesn't change.
- `redact`: the required content can't be dropped, so `redact` is treated as `refuse` for required
  content. History is the exception: a redact policy can leave older above-clearance entries out of
  the prompt window (they are replaced with a one-line placeholder in
  `buildMindStoneRoutePlan`, core `routing/run.ts`) when the window is built from the transcript
  (the `pi` route). On `pi-session` the history is inside Pi's session file, which the gateway
  does not rebuild each turn, so §3.3 applies.
- `refuse` or `approval`: no model is called. The gateway writes the reply itself (§4.3).

Only then is **optional** content gathered at the chosen model's clearance: recall hits, KB hits
and the memory index. Above-clearance optional content is dropped and counted (§2.4); it never
escalates the route. Optional content can't drag a turn onto another model, so a stray recalled
memory never makes a turn slower or refused.

**Two kinds of memory file need a rule of their own:**

- **Invariants** (`buildInvariantPromptFromDocuments`, from `runConfiguredRouteUncounted`'s
  `invariants`) are always injected. They count as *required*: a Confidential invariant routes the
  turn.
- **The memory index** (`buildMemoryIndexPromptFromDocuments`) lists every memory file's
  description. It is *optional* and filtered per document, so an above-clearance file's entry is
  left out of the list.

**The #317 working note is required content.** #317 PR 2 adds a working note to every prompt.
It is now on main (`packages/mindstone-core/src/memory/working-note.ts`). Because the note is
in every prompt, it counts as *required*. The design: its level is the max level of the entries it
cites, and the note records those levels when it is written. In the code today the note file records no level:
an item an update adds cites owner messages, which the conversation's level already counts. An
owner's edit (#782, `origin: "owner_edit"`) cites no message, so its level is set when it is
written: with classification on, `workingNoteReplaceAnswer`
(`packages/mindstone-gateway/src/agent-data-routes.ts`) labels the text of each item that isn't
kept as it is (a new item, a changed text, or a stored item's text sent with another class or after
it expired: each is written as the owner's own) with `labelEntry`, as sent and as stored. Above
`memory.maxLevel` the edit is refused (`422 classification_refused`, nothing written, though a note
file that doesn't parse is still set aside, as on every edit); with the settings invalid every edit
is refused with a fixed line naming the settings; otherwise the conversation's stored level (§3.3) is
raised to it with `raiseConversationLevel` before the note is written. The raise carries no
message hash and no run id, so no rewind lowers it and no refused turn's drop
(`dropConversationRaise`) removes it. The edit passes `durableOnly`, so it adds its own raise
unless a raise with neither a message hash nor a run id already holds that level: a message's
raise, or a turn's run-tied raise, at that level doesn't stand in for it. Every other caller's
skip is unchanged. Clearing the note leaves the level. An owner's item saved while classification
was off is labeled only once it is sent again in a form that isn't kept as it is. The note's
routes, the connector turn and a User agent's owner turn take the note's key from one function,
`conversationTurnKey`: with classification on, the conversation's key as rotated in the store's
record, and with it off, its own key. So after #324's reset of a connector conversation, the admin read reaches the fresh
session's note. No reset reaches a User agent's conversation today, so the owner's routes and
turn use its own key. Counting the note itself as required content of every turn is still
step 9b.

**Routing has to fit the context window.** A long `pi-session` conversation routed to a local
model with a small window could overflow it. `routeTo` takes an ordered list, and the first model
whose `contextWindowTokens` fits the session is chosen. A mid-conversation switch of model
(thinking blocks, tool-call ids) must be verified against vendored Pi before PR 2 lands.

**The gateway records the routed model itself.** Pi doesn't, on this path: `createAgentSession`
(vendored Pi `sdk.ts`) appends a `model_change` entry only when it creates a *new* session, and the
gateway passes the model in on every turn (`PiSessionExecutor.completeChat`). So the session file
can't say which model answered which turn. The assistant entry's `classification` field and the
turn's `classification_decision` event record the model the turn actually ran on, and the
requested model when it was routed.

**Thinking crosses models as plain text.** When a conversation moves to another model, Pi turns
the earlier model's thinking blocks into plain text for the new one. That text came from the
conversation's own context, so the conversation's sticky level (§3.3) already covers it. No
separate label is needed.

### 3.3 The conversation label (pi-session)

On the `pi-session` route, each turn opens the Pi session file and Pi sends its whole history
(`PiSessionExecutor.completeChat`, pi-session-executor.ts). Once a conversation holds Restricted
content, every later call in it carries that content. So the ledger persists a **conversation
high-water level**, a small sidecar keyed by session key under
`<dataDir>/classification/sessions/`. It holds the level, the reasons and when it was raised. It
never holds text.

- Every later turn's required level includes it, so the conversation keeps routing to a cleared
  model or is refused.
- The level falls when the conversation is rewound below the turn that raised it. A Pi rewind is
  keyed by user-text hashes (`piSessionRewindPoint`, `rewindPiSession`, pi-session-executor.ts), so
  the sidecar stores the raising turn's `piSessionUserTextHash`. It is lowered only when the rewind
  settles; a rewind's `undo()` puts it back.
- **The backstop raises it too.** When M3 aborts a call, the offending tool result is already in
  the Pi session file. So M3 raises the sidecar before aborting, and the next turn is routed or
  refused with a notice, rather than detecting the same content and aborting again with no
  explanation.
- The sidecar applies only to `pi-session`. The `pi` route rebuilds its window from the transcript
  every turn, where entry labels already do the job.

Ways out:

- The Console user starts a new conversation, and the notice says so.
- The user edits the message that raised the level. A refused message stays in the transcript, so
  "send it again" without editing would be refused again; the notice says "edit the message".
- **Connector conversations** (a Slack DM, an email thread) are one permanent session, so "new
  conversation" doesn't exist there. The owner or an admin can **reset a conversation's level**
  (an audited `POST /admin/classification/sessions/<hmac>/reset`, advanced settings). It rotates the
  connector's session to a fresh one, so the old history isn't sent again. It doesn't relabel the
  old content.

Redacting history inside the Pi session's wire payload (hashing labelled blocks and replacing
them in `onPayload`) is possible in principle. It depends on the provider wire format matching
what was labelled, so it is deferred (decision D1).

### 3.4 The call sites

Model and embedder calls (`flow: model_call` / `embed`):

| # | Call | Where today | Level checked | Outcome when uncleared |
|---|---|---|---|---|
| M1 | Main turn, stateless `pi` route | `completeMindStoneRoutePlan` (core `routing/run.ts`), then `PiMindStoneProvider.completeChat` (pi-provider.ts) | ledger level | preflight outcome (§3.2) |
| M2 | Main turn, `pi-session` route, first call and every tool round | `PiSessionExecutor.completeChat` → `session.prompt` (pi-session-executor.ts) | ledger level, live (raised by reads during the turn) | preflight decides the first call. Later rounds go through the backstop M3 |
| M3 | Backstop on every provider request of a Pi session | `guardPiSessionProviderPayloads` wraps `agent.onPayload` (pi-session-executor.ts). It already sees the system prompt, history, tool results and tool-call arguments for every request, with the **actual** model | ledger level, plus detectors over the payload's text, against the model Pi is actually calling | refuse: abort the turn (`session.abort`) and say why. This catches Pi falling back to another model (`modelFallbackMessage`, `createAgentSession`), and anything that entered unlabelled |
| M4 | Pi's own compaction during a turn | inside `session.prompt`. It doesn't call `onPayload` (the `guardPiSessionProviderPayloads` comment), but it calls `compact(..., this.agent.streamFunction)` (vendored Pi `agent-session.ts`), which reaches `modelRuntime.streamSimple(model, …)` with the actual model | conversation level | **covered by the runtime wrapper** (§3.1), which checks that model's clearance against the ledger. Auto-compaction stays on. An uncleared compaction is refused and the turn ends with a notice, as at M3 |
| M5 | Gateway-requested compaction | `appendAutoCompactTranscriptEvent` → `runner.compact` (index.ts) → `PiSessionAgentRunner.compact` → `PiSessionExecutor.compactSession` → `session.compact` | conversation level | route to a cleared model, else skip (a handoff is still written) |
| M6 | Conversation title | `conversationTitle` → `PiMindStoneProvider.completeBrief` (index.ts), answered in the `/v1/chat/completions` handler **before any turn or ledger exists**, from client-supplied messages | the sidecar's level, looked up by the session key `consoleTurnCaller` gives, max detectors over the source text; with no session key (a bare service-token call), detectors plus the top level. **Bypass check:** a Console call can supply a fresh session key for an old conversation, which finds an empty sidecar. So the level is also taken from the content: the gateway keeps a hash index of labelled entries above `defaultLevel` (`conversationTextHash`, console-conversation-path.ts), keyed per user, and any supplied message whose hash matches carries that entry's level, whatever session key came with it | route, else a title made without a model (first words, detector spans masked) |
| M7 | Conversation summary (the Console's summarization, #275) | `conversationSummary` → `completeBrief` (index.ts), same handler, before any ledger; its source includes system messages (`summarySourceText`, `includeSystem`) | as M6, including the content-hash check | route, else refuse with a notice |
| M8 | Memory learning decision and writer | `MemoryLearningQueue.#learn` → the `call` dep → `PiMindStoneProvider.completeExact` (index.ts, `memoryLearning`) | max(user entry, reply, recalled ids) | skip with outcome `skipped_classification` (also when above `memory.maxLevel`) |
| M9 | Vision describer | `visionModelDescriber` → `runtime.completeSimple` (turn-images.ts), from both `completeChat`s | the message's level (the picker; images aren't scanned) | the existing "image can't be seen" note (`imageNotReadNote`) with the reason |
| M10 | Classification decision model | new, §2.2 step 2 and §6.4 | the content's floor | nothing proposed; the user picks |
| M11 | #317 working note: decision and writer calls | #317 PR 2 (not on main yet); same queue shape as M8 | max level of the entries the note would cite | skip above clearance, as M8; the note keeps its previous text |
| M12 | #317 session-end review | #317 PR 3 (not on main yet): a model call over a finished session's stored content | the session's high-water level | skip above clearance, recorded as an event |
| M13 | #317 nightly journal | #317 PR 4 (not on main yet): a model call over the day's stored content | max level of the content it reads, per conversation | conversations above the journal model's clearance are left out, with a count in the event |
| E1 | Query embedding for recall | `SqliteMemoryRecallProvider.#embeddingSearch` and `KnowledgebaseRecallProvider.#semanticSearch`, through `sharedQueryEmbedder` (core `memory/embedding.ts`) | the user message's level | skip the meaning search; word match only |
| E2 | Embedding memory chunks | `backfillSqliteMemoryEmbeddings` (core `sqlite-memory.ts`), from `indexSqliteMemoryTurn` and the re-embed job | each chunk's level | that chunk isn't embedded and is found by word match. Recorded like `memory_embed_rejections` |
| E4 | The memory tool's query | `runMemorySearch` → a fresh embedder from `createSqliteMemoryRecallProvider({ config })` (memory-tools.ts, sqlite-memory.ts), not `sharedQueryEmbedder`; the query is written by the **model** mid-turn | the turn's live level | word match only |
| E5 | The Pi adapter's own embedder | `mindstone-pi-adapter/src/index.ts` (recall inside a plain Pi session) | `hostLevel` (§2.3) | word match only |
| E3 | Embedding KB entries | `writeKbVectors` (core `knowledgebase/vectors.ts`), from ingest and the background re-embed | each entry's level | entry left unembedded; `vectors` state says why |
| — | Model probes (`testModel`, `probeLearningDecisionModel`, embedder probes) | pi-provider.ts, memory-learning.ts, embedding.ts | fixed text, no user data | exempt, and listed as exempt in the inventory test |

The embedder is a destination like a model. `OpenAiCompatibleEmbeddingProvider.embedTexts`
(core `memory/embedding.ts`) sends text to whatever `memory.embeddingProvider` names, and
KNOWLEDGEBASES.md already warns that a hosted embedder takes KB text off the machine. Embedders
are listed in §4.1 by their `memoryEmbeddingSpec`.

Reads (`flow: read`, checked against the model of the turn doing the reading):

| # | Read | Where today | Check |
|---|---|---|---|
| R1 | Ranked Recall (memory, transcripts, learned, KB) | `recallMindStoneMemory` (core `memory/recall.ts`), from `planMindStoneRoute` | filter, §2.4 |
| R2 | Memory tools | `runMemorySearch`, `runMemoryRead` (core `memory/search-tool.ts`) | filter search hits; `read` of an above-clearance id returns "withheld: Restricted" |
| R3 | Sandbox `read`, `edit` | `createSandboxToolDefinitions` wraps each tool's `execute` (sandbox-tools.ts) | path → zone lookup before the call; result labelled and detector-scanned after (§5.4) |
| R4 | Sandbox `bash` | same wrapper | output labelled at the folder's level plus detectors (§5.4) |
| R5 | `share_file` | `createShareFileTool` (sandbox-tools.ts) → file store (`storeFileStream`, file-store.ts) | stored file meta gets the level; download audit records it |
| R6 | MCP tool results | `mcpExtensionFactory` → `execute` (mcp-extension.ts), framed by `frameMcpResult` (core `mcp/registry.ts`) | the server's zone level plus detectors; above-clearance result withheld with a notice |
| R7 | Delegated child's reply | `createDelegateTool` → `runDelegateChild` → `frameDelegateResult` (delegate.ts, index.ts) | labelled at the child's high-water, merged into the parent's ledger (§5.5) |
| R8 | Connector inbound and quoted history | `handleConnectorInbound` (index.ts), `connectorContext` in `buildMindStoneRoutePlan` | connector zone level plus detectors; email keeps `sensitiveSource` (connectors/email.ts) |
| R9 | KB URL and folder sources at ingest | `loadUrlSourceDocument`, `loadFolderSourceDocuments` (core `knowledgebase/sources.ts`) | labelled, not filtered: ingest has no model |
| R10 | Gateway built-in tools without the sandbox | Pi's own `read`/`bash` in the gateway container (`routing.pi.gatewayBuiltinTools`, SANDBOX.md) | **can't be enforced**: they read the gateway's whole disk. Whenever classification is on (they can read every transcript, sidecar and memory database on disk, zones or not), these tools are withheld and `mindstone doctor` fails `classification.unsandboxed_tools` |

Egress of content to a non-model destination (`flow: tool_egress`; the issue's "Confidential never
goes to a web or email tool"):

| # | Egress | Where today | Check |
|---|---|---|---|
| T1 | MCP tool arguments | `mcpExtensionFactory` (mcp-extension.ts): at registration, and in `execute` before `callTool` | a server whose `maxLevel` is below the turn's level isn't registered for the turn, so the model isn't offered it (like the delegate filter, §5.5); `execute` checks again at the live level |
| T2 | Connector outbound replies | each adapter's `sendOutbound` (e.g. connectors/email.ts) fed by `ConnectorDeliveryQueue` (core `channels/queue.ts`) | the reply's level against the connector's `maxLevel`. Uncleared means held for approval (the existing `enqueueForApproval` path) or refused |
| T3 | Sandbox network | egress proxy (SANDBOX.md); the gateway sees only `bash` arguments | the sandbox's ceiling (§5.4); the proxy can't see content |
| T4 | Files out | `share_file`, MCP files (FILES.md); downloads through `GET /admin/files/<id>` (index.ts), open to any signed-in admin | level stored in meta. Above `events.excerptMaxLevel` the download is refused unless the viewer is the conversation's own user (§6.5) |
| T5 | Approved connector sends and mutations | `approveProposedAction`: `connector_send` and `connector_mutation` cards queued to `ConnectorDeliveryQueue` on approval; the calendar connector creates and updates event bodies (connectors/calendar.ts) | the proposing turn's level, recorded on the card, against the connector's `maxLevel`, at approval and again at send |
| T6 | Web tools: `web_search`'s query and `web_fetch`'s URL (#342 item 2) | `webToolsForTurn` (web-tools.ts): when the turn's tools are built, and in each tool's `execute` before anything is sent | `tools.web.maxLevel` (the policy's lowest level when unset): a turn above it isn't offered the tools; `execute` checks again at the live level (the ledger's, raised by the conversation's sidecar) and refuses with a `tool_egress` event (rule `tools.web.maxLevel`). A delegated child's turn isn't offered them while classification is on (its level doesn't carry the parent's until PR 7). Results are web content: they don't raise the turn's level, and detector hits in them are masked ([WEB_TOOLS.md](WEB_TOOLS.md)) |
| T7 | The conversation's plan: the `todo` tool's steps (#342 item 3) | `todoToolsForTurn` and `todoPromptFor` (todo-tool.ts); the plan route | Required content of its own conversation: written from it, placed only in its own turns and shown only to its own user, so it carries the conversation's level. Detector hits are masked when it's written and again when it's read (TODO_TOOL.md) |

Egress checks compare a turn's level, not a payload's content. A model that paraphrases
Confidential text into a tool argument is still caught, because the turn is Confidential. The
cost is false positives: a Confidential turn can't call a Public-only tool at all, even for
something harmless. The notice says so, and the admin chooses per tool.

### 3.5 Surfaces

Every surface's turn runs through `runConfiguredRouteUncounted`, so preflight, the backstop and the
read wrappers cover all of them. The exceptions:

- **The CLI's terminal chat** (`mindstone chat`, the TUI) builds its own provider
  (`resolveChatProvider` in `packages/mindstone-cli/src/index.ts`, `resolveTuiProvider` in `tui.ts`) and runs on the
  host as the owner. It uses the same `PiMindStoneProvider` and `PiSessionExecutor` classes and core
  route (`runMindStoneChatTurn`, core `chat/run.ts`), so the ticketed entry points and the backstop
  cover it. The preflight ledger moves into a core helper that both `runConfiguredRouteUncounted`
  and `runMindStoneChatTurn` call.
- **The Pi terminal adapter** (`mindstone-pi-adapter`) runs inside a plain Pi session the gateway
  doesn't control. It gets the recall filter (§2.4) and nothing else, and doctor says so.
- **The host CLI's `kb search` and `memory` commands** print to the owner's terminal. That is a
  person reading, not a model, and is out of scope.

---

## 4. Model allowlist and policy outcomes

### 4.1 The model table

Clint's table is level → allowed models. Stored per model pattern as a **clearance** (the highest
level it may see). The Console edits it as his table, where adding a model to a level adds it to
every level below. That keeps the table monotone by construction.

```jsonc
"models": {
  "clearance": [
    { "match": "ollama/*",                  "level": "restricted" },
    { "match": "azure-foundry/*",           "level": "confidential" },
    { "match": "embedding:ollama/*",        "level": "restricted" },
    { "match": "embedding:openai/*",        "level": "internal" },
    { "match": "*",                         "level": "public" }
  ]
}
```

- **Matching.** Rules match the `provider/model` id the registry uses (`resolveAgentModelId`, core),
  first match wins, and `*` is the catch-all. Embedders match `embedding:<memoryEmbeddingSpec>`.
- **An unmatched model gets the top level (fail-open, decided D5).** The one exception is an id
  over 512 characters while rules exist and none covers every id: it gets the lowest level (see the
  status notes at the top). Every model is allowed until
  an admin restricts it. Restricting means adding rules: a model or pattern at a lower level, or a
  catch-all such as `{ "match": "*", "level": "public" }` that turns the install fail-closed. The
  example above is a restricted install.
- **A level with no models** (Clint's "Restricted: local only, or none") can only exist once a
  catch-all below it is set, because unmatched models are cleared for everything. It means content at that
  level is never sent to any model. It can be stored and read by people, and any turn that needs it
  is refused.
- **"Local" is not inferred** from a provider name. A provider id says where it's registered, not
  where it runs; a registered `ollama` can point at a cloud host. The admin states it. The Console
  can *suggest* local for providers whose address is on the host or the stack network (the check
  `stackAddressDoctorResult` makes, index.ts), never apply it.
- **Doctor** lists each configured model and agent with its clearance, plus the agents whose
  `defaultModel` isn't cleared for a level its zones or labels use, which are the turns that would
  be refused. Under fail-open (D5) this list is empty until an admin adds a clearance rule.

### 4.2 Outcomes

Per level, what happens when the chosen model isn't cleared:

```jsonc
"outcomes": {
  "internal":     { "uncleared": "route",    "routeTo": "azure-foundry/gpt-4.1" },
  "confidential": { "uncleared": "route",    "routeTo": "ollama/qwen3:32b", "else": "refuse" },
  "restricted":   { "uncleared": "approval", "else": "refuse" }
}
```

| Outcome | Applies to | What happens |
|---|---|---|
| `route` | required content (§3.2), compaction, title, summary | Runs on `routeTo` (it must be cleared for the level; validation checks). If `routeTo` is missing or fails, `else` applies |
| `redact` | optional content, older history on the `pi` route, tool results | The labelled item is left out and replaced by a one-line placeholder naming its level and kind ("[a Restricted KB section was withheld]"), never its text |
| `refuse` | anything | No call. The gateway writes the reply (§4.3) |
| `history: "redact"` (per level, `pi` route only) | older history above clearance | Those entries are replaced by placeholders in the window instead of routing the whole turn (§3.2). On `pi-session` it has no effect (§3.3) |
| `approval` | required content | No call now. A `classification_exception` card goes to Approvals (§4.4); the reply says so |

The highest level present decides. `route` never goes *down*: a turn routed for Confidential that
then reads Restricted content mid-turn isn't re-routed mid-call. The read is withheld (§3.4 R3,
R6) and the notice offers to continue in a conversation on a Restricted-cleared model.

### 4.3 How the user is told

The gateway writes the notice, never the model. It uses the same mechanism as the approvals line
(`approvalsNoteFor`, index.ts): a gateway-owned string from core, added after the model's text, on
every surface.

| Outcome | Notice (examples) |
|---|---|
| route | "This conversation holds Confidential data, which gpt-5 isn't cleared for, so qwen3:32b answered." |
| redact | "2 recalled items marked Restricted were left out: this model isn't cleared for them." |
| refuse | "Not sent. Your message contains a credential (Restricted), and no model here is cleared for Restricted data. Edit the message to take it out, or start a new conversation." |
| approval | "Not sent yet. Sending Restricted data to qwen3:32b needs an admin's approval; it's waiting in Approvals. Send again once it's approved." |
| read withheld | "I couldn't read reports/q3.xlsx: it's in a Confidential folder and this model is cleared for Internal." |

- Notices name levels, reasons (categories) and model display names. They never quote the content.
- **Streaming:** the route notice is sent before the first token as a status line, like
  `Asked <agent>: …` (`delegateToolNote`, delegate.ts), so the user knows the model changed before
  reading the answer.
- **Refusals** are stored as transcript events with `metadata.event = "classification_decision"`,
  never as assistant text and never in the Pi session. The model never sees its own refusal.
- **A refusal during a turn** (the round after a tool result, a compaction inside the turn: M3, M4)
  answers with the notice wherever the notice can be the whole reply. A streamed turn that had
  already written text has no reply to replace: the client already holds what the turn sent, so the
  stream ends where it stopped, with the reply-stopped line, as after a failed model call (#551). A
  refusal before anything was shown (a preflight, the model check, a required rewind, a first call
  the backstop refused) answers with the notice, streamed like any other reply. The refusal is still
  recorded, and the run's result carries the refusal outcome for the surfaces that answer it.
- **API clients** get a `mindstone.classification` object in the response
  (`{ outcome, level, model, reasons }`) beside the text.
- **Connectors** get the notice as text. A refused connector turn replies with the notice, unless
  the connector's send policy holds replies for approval.

### 4.4 Approval exceptions

The `approval` outcome uses the existing approval store (core `channels/approval.ts`). It adds a
new kind, `classification_exception`, beside `sandbox_egress` and `memory_write`. The card shows:

- the level;
- the reasons;
- the destination model;
- the conversation's owner (the user id);
- **not** the content. An approver who must see the content to decide is reading the chat, which
  Clint's rule forbids. The card is about the destination, like the egress card is about the domain
  (SANDBOX.md, "The card is the guard").

Approving grants one conversation, one model and one level for 24 hours (configurable). Approving
needs advanced settings, the same as approving egress. The grant is recorded in the conversation
sidecar (§3.3) and audited. The user sends again; nothing re-runs automatically.

An approval can't grant what the config forbids. A level with no cleared model (Clint's
"Restricted: none") has no approval outcome, and validation refuses `uncleared: "approval"` for it.
Otherwise an approval would quietly turn "none" into "any model an admin clicks".

---

## 5. Data zones

### 5.1 Config

```jsonc
"zones": [
  { "id": "agent-files",   "kind": "agent_files",      "level": "internal" },
  { "id": "memory",        "kind": "memory",           "level": "internal" },
  { "id": "documents",     "kind": "kb",               "target": "documents",          "level": "internal" },
  { "id": "finance-kb",    "kind": "kb",               "target": "persona:cfo/finance", "level": "confidential" },
  { "id": "hr-folder",     "kind": "kb_source",        "target": "kb:policies/hr-vault", "level": "restricted" },
  { "id": "email",         "kind": "connector",        "target": "email",              "level": "confidential", "maxLevel": "confidential" },
  { "id": "web-search",    "kind": "mcp_server",       "target": "web-search",         "level": "public",       "maxLevel": "public" },
  { "id": "sbx-scratch",   "kind": "sandbox_path",     "target": "/workspace/shared-data/**", "level": "internal" }
]
```

- `level` is the floor for what is **read from** the zone.
- `maxLevel` (connectors, MCP servers) is the ceiling for what may be **sent to** it (§3.4 T1, T2).
- An upload area is a `kb` zone: the shared `documents` KB or a persona's private KB.
- A KB's `kb.json` may also carry `classification` for KBs placed on the host.

### 5.2 File and KB reads

KB content reaches a model through recall (R1) and, for the owner, through the sandbox if it is
copied there. KB entries carry their label (§2.2 step 4), so the recall filter does the zoning.
`resolveTurnComponents` (index.ts) already decides which KBs a turn can see by persona and step.
Classification narrows that set by the reading model; it never widens it.

### 5.3 Memory reads

The `memory` zone floors owner-written memory files. Recall and the memory tools filter on chunk
level (§2.4). A Console user's turn already gets no owner memory (`memoryToolsForTurn` and the
`excludeOwnerTranscripts` rule in `runConfiguredRouteUncounted`). Classification adds the
clearance filter for the owner's own turns on lower-cleared models.

### 5.4 The sandbox

**Today** (SANDBOX.md, sandbox-tools.ts):

- There is one sandbox per install, shared by the owner's conversations.
- Each conversation has a folder, `sandboxWorkdirForSession`, and "a command can read another
  conversation's folder".
- A delegated child works in its parent's folder (`delegateParentSessionKey`).
- `bash` runs anything, so a path check on `bash` is not a boundary.

**Proposed:**

- **`read` and `edit`**: the wrapper resolves the path, looks up the zone (`sandbox_path` globs)
  and the folder label, and checks against the turn's model before the call. A result that runs
  is detector-scanned and labelled, raising the turn's level.
- **`write`, `edit` and `bash`** record the turn's level against the conversation folder: a
  gateway-side map of folder → high-water level, kept in memory and in the sidecar, reset when the
  sandbox restarts (the files are gone then too).
- **`bash` output** is labelled at the max of the conversation folder's level, every
  `sandbox_path` zone the command line names, and detectors over the output.
- **`sandbox.maxLevel`** (default `internal`): content above it is never put into the sandbox.
  A turn whose level is above it gets no sandbox tools; its preflight withholds them with a
  notice. This is what makes the shared sandbox safe: a `bash` in one conversation can read
  another conversation's folder, but no folder holds anything above the ceiling.
- **`sandbox.egress.maxLevel`** (default `public`): the approved domains (`sandbox.egress.allow`)
  are a destination like any tool. A turn above this level gets sandbox tools only while no domain
  is allowed; otherwise its `bash` could `curl` the content out. A per-domain level is a later
  refinement.
- A sandbox for Restricted work needs a per-conversation or per-zone sandbox, which is #223's
  broker. Until that lands, `sandbox_path` zones above `sandbox.maxLevel` are refused by
  validation. So in v1 a `sandbox_path` zone can only *raise* paths up to the ceiling (Public
  turns can't read an Internal path), which is modest. Decision D4.

### 5.5 Delegated children

**Today** (DELEGATION.md, delegate.ts, index.ts):

- A child is one turn of the named agent through `runConfiguredRoute`, on **its own agent's
  model**, with the parent's audience, scope and components (`runDelegateChild`).
- The task text is written by the parent model from the parent's context.

**Proposed:**

- **The child's floor is the parent's live level.** `runDelegateChild` passes it in a new
  `classificationFloor` input beside `componentBounds`, so the child's preflight includes it. The
  task text is derived from the parent's context and is labelled as such.
- **The delegate tool offers only agents whose model is cleared for the parent's current level.**
  `delegateAgentsForTurn` (delegate.ts) gains the filter. The tool description lists the others as
  unavailable "for this conversation's data", so the parent model doesn't try them.
- **A child refused mid-way** comes back as the existing `<agent> did not answer: …` with the
  reason "its model isn't cleared for Confidential data".
- **A child's reply raises the parent's level only when it is delivered.** The reply is labelled at
  the child's high-water (R7). If the parent's model is cleared for that level, the reply is
  delivered and the parent's level rises. If not, the reply is withheld with a notice and the
  parent's level stays as it was, because withheld content never entered the parent's context.
- **Children share the parent's sandbox folder**, so the folder level in §5.4 covers them.

---

## 6. Leak monitoring

### 6.1 The event

One append-only JSONL file, `<dataDir>/admin/classification-events.jsonl`, mode 0600. It is kept
beside `audit.jsonl` (`appendAdminAudit`, index.ts) and written by one function in
`classification/events.ts`.

```ts
type ClassificationEvent = {
  id: string;                 // 128-bit random
  at: string;                 // ISO time
  schema: 1;
  flow: "model_call" | "embed" | "read" | "tool_egress" | "memory_write" | "upload" | "relabel" | "label_confirmed";
  outcome: "allow" | "route" | "redact" | "refuse" | "approval" | "withheld" | "approved" | "flagged";
  level: string;              // effective level that crossed or tried to
  reasons: string[];          // detector categories and decision reason codes
  labelSources: Array<"zone" | "user" | "decision" | "detector" | "inherited" | "purview" | "default">;
  zone?: string;
  destination: { kind: "model" | "embedder" | "tool" | "connector" | "memory" | "file"; id: string; display?: string };
  requestedModel?: string;    // when routed: the model the user or agent asked for
  purpose: string;            // #323 purpose name
  actor: { userId?: string; audience: string; agentId: string; persona?: string; surface: string; senderId?: string };
  conversation: string;       // HMAC of the session key; groups events, opens nothing
  runId?: string;
  ruleId: string;             // which config rule decided
  excerpt?: { text: string; masked: number; truncated: boolean };   // §6.2
  decision?: { model: string; confidence: number };                 // when the decision model labelled it
};
```

**Recorded:**

- every non-`allow` outcome;
- every `allow` that crossed a zone above `defaultLevel`, or carried a detector hit;
- every relabel and every confirmed upload label (these feed the reliability count in §2.2);
- the after-reply audit's `flagged` events (§6.4).

**Not recorded:** message text, file names of conversations, or anything that opens a chat. The
`conversation` field is an HMAC with a per-install key (the same idea as the hashed session-key
parts in `consoleConversationSessionKey`, index.ts). Admins can group an incident's events but
can't map them to a transcript through this API.

### 6.2 Redacted excerpts

Clint's rule: admins never read chats. The issue asks for a redacted excerpt. Both can hold if:

- **excerpts only for detector-triggered events from non-chat sources**: a KB entry, an upload, a
  tool or MCP result. Never from a user message, a reply or a recalled transcript chunk, which are
  the chat. Events triggered by a zone, the user's label or the decision model have no match to
  centre on and get no excerpt;
- **every detector span is masked** to its category ("[payment card]", "[credential]") before
  anything is cut;
- **it is at most 80 characters** (40 either side of the first match) and never crosses a message
  boundary;
- **no excerpt is kept at or above `events.excerptMaxLevel`**. Those events
  show level, reasons, destination and size only;
- `events.excerptMaxLevel` defaults to `confidential`, so Confidential and Restricted events carry
  none even when excerpts are on;
- **excerpts are off by default** (`events.excerpts: false`, decided D3). An admin can turn them
  on, and then every rule above applies.

### 6.3 The admin view

**Gateway API** (admin credential and role, as every `/admin/*` route):

- `GET /admin/classification/events?from&to&level&outcome&flow&user&agent&destination&cursor`
  returns a page of events, newest first.
- `GET /admin/classification/summary?from&to&groupBy=day|user|agent|model|level|outcome|flow`
  returns counts.
- `GET /admin/classification/export?format=csv|jsonl&…` returns the same filters as a download,
  audited as `classification_exported` with the filter and row count.

**Console page** ("Data protection", admin only), with three parts:

- **Totals:** blocked, routed, redacted and approval counts by day, and top destinations.
- **Event table:** time, user, agent, level, flow, destination, outcome and excerpt. Its filters
  match the API's.
- **Detail drawer:** the event's fields and its rule. The drawer has **no link to the
  conversation**.

PDF and Word export come with #323's exporter when it lands. Until then the CSV and JSONL exports
are the export.

**Access:**

- Only admins see the page.
- A non-admin user sees their own refusals in their own chats (§4.3), and nothing here.
- Retention is `events.retentionDays` (default 90). Expired lines are dropped when the file is next
  written, the way the file store prunes on write (`pruneFileStore`, file-store.ts), with an audit line.

### 6.4 The after-reply audit (the decision model on turns)

Running the decision model on every prompt before the reply would add a model call ahead of every
answer. `MemoryLearningQueue` (memory-learning.ts) shows the pattern for doing it after the reply
instead:

- one queue for the gateway;
- off the reply path, at most N waiting;
- a strict schema with code validation;
- backoff on failure;
- one transcript event per decision, holding no prose.

A `ClassificationAuditQueue` classifies each completed turn's user message and reply with the
decision model. When it judges a turn above the level the turn ran at, three things happen:

1. a `flagged` event is written;
2. the conversation's high-water level (§3.3) is raised, so the *next* turn routes or refuses;
3. the transcript entries' labels are raised and the recall index re-labels their chunks.

It can't un-send what was sent. It is the monitor, not the gate: the detectors, the user's label
and the zones are the gate. A strict mode that runs it inline before the call, per level, is
decision D2.

### 6.5 Existing admin surfaces that show chat content

The rule "admins never read chats" is already bent by surfaces that exist today, and
classification would add weight to them:

- `GET /admin/approvals/<id>` returns a card's full `send`, `memory`, `mutation`, `skill` and
  `knowledgebase` text (index.ts, `handleAdminRequest`). Those are drafts written in someone's
  conversation.
- `GET /admin/files/<id>` lets any signed-in admin download any conversation's `share_file` or MCP
  output (FILES.md: "for now, only signed-in Console admins").
- `GET /admin/memory/learned` lists learned-memory text.

With classification on, each of these hides the body (showing level, reasons, size and the
action) when the item's level is at or above `events.excerptMaxLevel`, unless the viewer is the
conversation's own user. Deciding an approval card then rests on the destination, as §4.4 already
requires. Per-user downloads need the session key and audience already stored in file meta
(FILES.md, "so per-user access can be added later without a migration").

---

## 7. What the policy can't do (stated limits)

- **Labels track where content came from, not what a model makes of it.** A model can summarise or
  paraphrase Confidential content. That is why a reply takes the turn's high-water level (§2.3) and
  egress checks compare levels, not content (§3.4).
- **Detectors find shapes, not meaning.** A secret with no shape, or customer data with no fixed
  format, is caught only by a zone, the user's label or the decision model.
- **Images aren't scanned.** They take the message's label.
- **The shared sandbox** is safe only below its ceiling (§5.4).
- **Gateway built-in tools without the sandbox** can't be zoned (R10) and are withheld.
- **Purview labels on encrypted files** can't be read without Microsoft's decryption (§8).
- **The conversation label is sticky** (§3.3). That is safe, and sometimes inconvenient.
- **The Console keeps its own copies** of conversations and files: its database and search index,
  and an optional fan-out of traces to a hosted Langfuse (`deploy-compose.langfuse-fanout.yml` in
  the Console repo). The gateway can't enforce on those. A deployment with Confidential data turns
  off the hosted fan-out, and the Console PR (C1) shows a warning while it is on.
- **The after-reply audit has gaps.** It skips turns its own model isn't cleared for, and drops
  turns when its queue is full. Both are counted and shown on the Data protection page.
- **Turning it on over existing data.** Every existing chunk and KB entry starts at `defaultLevel`
  (or `classification.legacyLevel` when set; both default to Public under fail-open). The enable step offers a detector backfill over the
  recall index and KB indexes that raises what it finds. It can't find what detectors can't.
- **Clearance follows the provider id, so an edited endpoint keeps it.** The Console records a
  fingerprint of each cleared provider's base address. When a provider's address is edited, its
  explicit rule is suspended until an admin confirms it again. The model then falls to the catch-all
  (the top level under fail-open, D5), and the Console flags it as unconfirmed.

---

## 8. Purview (later phase)

**Not in the v1 PRs.** Every Microsoft claim below is unverified until it is checked against current
Microsoft Learn when the phase starts. The tenant design's references (`MICROSOFT_TENANT_
INTEGRATION_DESIGN.md` §7) were read in September 2026 and don't cover Purview's APIs.

### 8.1 Reading labels

- **Label definitions.** The plan is to read the tenant's sensitivity labels (id, name, parent,
  priority) through Microsoft Graph with the agent identity from the tenant design (W4) and map
  each label id to a MindStone level in `classification.purview.map`. Labels the map doesn't name
  get the top level. This is not at odds with fail-open (D5): fail-open covers *unlabelled*
  content, and these items carry a label the tenant applied on purpose. The label priority could seed a suggested mapping that an
  admin confirms. **Verify:** which Graph endpoint lists labels for an app identity (v1.0 or beta),
  the permission it needs, and the licensing.
- **Labelled Office files that are uploaded.** Office files are expected to carry the applied
  label's id in the file's metadata. Older versions used custom document properties named
  `MSIP_Label_<id>_…`; newer ones use a separate label-info part in the package. MindStone would
  read the label id at upload (`by: "purview"`) and use the mapped level as the floor. **Verify:**
  both formats, which one the tenant's Office versions write, and that the label id read this way
  matches the Graph id. Note that today the upload route accepts only `.md` and `.txt`
  (`documentTitleFromFileName`, core `knowledgebase/documents.ts`), so this needs Office-file
  upload first.
- **Files in SharePoint or OneDrive** read through a future Graph connector: Graph is expected to
  expose a driveItem action that returns a file's labels without downloading it. **Verify:** its
  name, availability, permissions and whether it is metered.
- **Encrypted (rights-protected) files** can't be read without Microsoft's protection SDK or
  service. MindStone would refuse them with a notice, not try to decrypt them.

### 8.2 Reporting events back

The tenant design (D6) sends governance signals through the Agent 365 SDK's observability, and
leaves open (§5) whether Purview covers a custom agent's interactions at all. For classification
events, two candidate routes:

- Purview's APIs for AI applications in Microsoft Graph. Microsoft has published endpoints for
  apps to submit prompts and responses for policy evaluation and audit. **Verify:** names, GA
  status, licensing, whether a non-Copilot custom agent may call them, and what they store. They
  may take the *content*, which would send it to Microsoft. That is a data-flow decision of its
  own, gated on the Restricted level's rules.
- Agent 365 observability spans (D6) carrying the classification event's fields (level, outcome,
  destination, no excerpt).

Neither is designed further here. The event schema (§6.1) keeps `labelSources: "purview"` and the
mapped label id in `reasons` so a later exporter has what it needs.

---

## 9. Phased PR plan

Each PR ships with `classification.enabled: false` behaviour unchanged, and has its own tests. The
gateway suite runs whole (the full-suite gate catches global-state pollution). Console work is in
the Console repo.

| PR | Scope | Tests |
|---|---|---|
| **1. Core policy, levels, detectors** | `packages/mindstone-core/src/classification/`: config types and validation, level ordering, the clearance matcher, `decide()`, `PolicyTicket`, `detectClassified()` (reusing `redactSecrets` patterns, plus Luhn, IBAN and SSN), doctor checks (including the `classification.fail_open` warning). Defaults are fail-open (D5). No call sites | Unit: ordering, monotone table, first-match, unmatched → top level (fail-open), a catch-all rule restricts, each outcome, ticket can't be forged (type test), detectors' true and false positives, linear-time timing joins `smoke-redact.sh` |
| **2. Ledger, preflight, notices** | The turn ledger (a core helper called by `runConfiguredRouteUncounted` and `runMindStoneChatTurn`); `labelEntry` at every append site, the gateway-only `classification` field, `requestBodyMetadata` stripping it, `/chat/inject` at `injectLevel`; core handoff replay gets the session check; conversation sidecar, rewind by turn hash, and level reset; route and refuse at preflight (approval lands in PR 10; until then `approval` behaves as `refuse`); notices via the approvals-note mechanism; `mindstone.classification` in API responses; a **stub event writer** (same schema as PR 8, file only) so every later PR can assert its events | Route tests with the mock provider: allowed, routed (model replaced, agent setting unchanged, context-window fit), refused (no provider call, event written, nothing in the Pi session), sticky conversation, rewind lowers it and `undo()` restores it, reset rotates a connector session, a client-sent `classification` is ignored, CLI chat no longer replays another session's handoff, notice text per surface (Console, connector, REST) |
| **3. Ticketed entry points and backstop** | **Requirement from PR 1:** a ticket is bound to the exact `ClassificationPolicy` object that minted it (`verifyPolicyTicket` returns `wrong_policy` otherwise), so resolve one policy per loaded config and pass that same object to `decide()` and to every guarded entry point; a policy resolved again, even with classification off, would refuse every send. Tickets carry no flow or turn binding yet: add the "turn in scope" binding here. Tickets (type and `WeakSet` runtime check; `completeChat`'s ticket in `MindStoneChatRequest`); the wrapped Pi `ModelRuntime` (`completeSimple`, `streamSimple`, checking the actual model's clearance); the `onPayload` backstop with detectors, the actual model, and raising the sidecar; Pi fallback model refused; `noDiscoveredExtensions`/`noContextFiles` when on; M6/M7 sidecar lookup in the chat handler; the inventory test over every package | Pi fallback to an uncleared model aborts and raises the sidecar; a credential in user text aborts on a Public model; a forged `as PolicyTicket` is refused at runtime; a `streamSimple` without a ticket (cache warming on) is refused; inventory test fails on an unguarded call in any package; titles fall back to non-model text; a fresh session key for an old conversation still gets its level from the content-hash index (M6/M7); compaction on an uncleared model is refused by the runtime wrapper (M4) with auto-compaction on; M5, M7 and M8 behaviour |
| **4. Embedders** | E1 to E5 checks; per-chunk and per-entry skip with word match | An embedder cleared for Internal never receives a Confidential chunk or query (stub embedder records inputs); word-match recall still finds it for a cleared model |
| **5. Recall carry-through** | `memory_search.level_rank` migration (direct write, not through the rewrite trigger); chunk labels from entries and `classification_raised` overlays; learned-memory frontmatter; `memory.maxLevel`, `skipped_classification` and placeholder chunks above it; proposals carry their turn's level and approval refuses above the limit; invariants as required, memory index filtered per document; file-memory frontmatter; `above_clearance` recall stage; memory tools filter; KB entry labels (extending `sensitivity`) | Restricted fact never recalled into an Internal-model turn and doesn't use up top-k; recalled Confidential fact raises the turn; learning skipped above `maxLevel`; migration on an existing index |
| **6. Zones, uploads and ingest** | Zone config; upload route `classification` field with floor and detector checks; KB ingest stamping; connector zone on inbound; `kb.json` level | 422 below floor; missing field → floor; detector raises an upload; ingest stamps entries; connector inbound labelled |
| **7. Mid-turn reads and egress** | Wrappers for sandbox tools (with span masking in output and the path rule), `share_file`, MCP results, MCP registration filter and argument check, memory tools, delegate (child floor, agent filter, labelling on delivery); connector outbound (T2) and approved sends and mutations (T5); `sandbox.maxLevel` and `sandbox.egress.maxLevel`; built-in tools withheld whenever on | Sandbox `read` of a zoned path withheld; `bash` output labelled by folder; sandbox tools withheld above ceiling; child on uncleared model not offered; child's Restricted reply withheld from an Internal parent; MCP call refused by `maxLevel`; email reply held |
| **8. Events and admin API** | Event store replaces PR 2's stub writer; HMAC conversation id, excerpt builder (non-chat sources only), list, summary and export routes, retention; §6.5 body hiding on approvals, file downloads and learned memory | No event holds unmasked detector text; excerpts off by default, and when on, Restricted events have none; HMAC stable per install; export audited; non-admin 403; retention drops old lines |
| **9. Decision model** | `CLASSIFICATION_DECISION_SCHEMA`, `parseClassificationDecision`, the `/admin/classification/propose` route, reliability counts, `ClassificationAuditQueue` | Strict validation (invalid → nothing proposed), decision model uncleared for the floor → nothing sent, backoff, reliability count from confirm events, audit raises the conversation level |
| **9b. #317 background calls** | M11, M12 and M13 checks, the working note's level as required content, and journal frontmatter, once #317 PRs 2 to 4 are on main | Working note above clearance routes the turn; decision, writer, review and journal calls skip above clearance; the journal is labelled and capped by `memory.maxLevel` |
| **10. Approval exceptions** | `classification_exception` approval kind, grant in the sidecar, expiry | Card holds no content; approve needs advanced settings; grant scoped to one conversation, model and level; expiry |
| **C1–C3 (Console)** | C1 Settings → Classification (its gateway half, the editable config section, is built: §1.1) (levels, model table as Clint's level → models view, outcomes, zones; the fail-open banner and the warning list of agents that would be refused); C2 upload picker with proposal and reliability, composer picker; C3 Data protection page | Console unit and e2e: picker never offers below the floor; route notice shown before the stream; the page has no conversation links; export downloads |
| **P1–P2 (later)** | Purview label read and map; event reporting (§8) | After verification against Microsoft Learn |

**Order:**

- 1 → 2 → 3 is the spine.
- 5 and 6 can run in parallel after 3. 4 comes after 5 and 6, because its tests need chunk and
  entry labels to exist. 7 comes after 5 and 6. 8 can come any time after 2. 9 comes after 6 and
  8. 9b comes after 5 and #317's PRs. 10 comes after 2.
- C1 after 1; C2 after 6 and 9; C3 after 8.

---

## 10. Not in this design

- The declassification bridge from `SENSITIVE_CONTEXT_ROUTING.md` §9: a structured, safe summary
  that lets a lower-cleared model use the result of higher-classified work. In v1, derived output
  stays at its source's level.
- Physically separating transcripts or memory stores by level. v1 uses labels in one store.
- Payload-level redaction of Pi session history (decision D1).

---

## 11. Risks and decisions

Clint decided D1, D3, D4 and D5 on 2026-12-05. He wasn't asked about D2, so it stays Hearth's call
and can be revised.

1. **D1. Conversation label stickiness on pi-session. Decided (2026-12-05): the conversation stays
   restricted,** as recommended. Once a conversation holds Restricted content, Pi sends it with
   every later call, so every later turn is routed or refused.
   - The ways out are a new conversation, editing the message, or an audited level reset that
     rotates a connector's session.
   - Detector hits in tool output mask the span instead of raising the level, so false positives
     don't make a conversation sticky.
   - Redacting history inside the provider payload is deferred. It depends on provider wire
     formats matching what was labelled, and a mismatch would leak. Revisit after v1 with real
     usage.
2. **D2. Where the decision model runs on chat turns. Hearth's call, revisable.** Detectors, zones
   and the user's label run inline. The decision model runs at upload (propose and confirm) and
   after the reply (the audit queue, which raises the conversation level for the next turn).
   Running it inline before the call, which adds a model call ahead of every reply, is an opt-in
   per level for Restricted-heavy deployments.
3. **D3. Excerpts in the admin view. Decided (2026-12-05): off by default, can be switched on,** as
   recommended. Switched on, excerpts:
   - come only from non-chat sources (KB entries, uploads, tool results);
   - have every detector span masked;
   - are at most 80 characters;
   - are never kept at Confidential or above;
   - never link to the conversation.
4. **D4. The shared sandbox. Decided (2026-12-05): capped at Internal** (`sandbox.maxLevel`), as
   recommended. `bash` in one conversation can read every other conversation's folder, so the
   sandbox can't be zoned per path.
   - Turns above the cap get no sandbox tools until #223's per-conversation sandboxes exist.
   - Above `sandbox.egress.maxLevel` (default Public), a turn gets the shell only while no egress
     domain is approved.
   - The cost is that Confidential work can't use the shell for now.
5. **D5. Defaults when an admin turns it on. Decided (2026-12-05): fail open.** Clint chose this
   over the fail-closed recommendation.
   - Unlabelled content counts as Public (`defaultLevel: "public"`; `injectLevel`, `hostLevel`
     and `legacyLevel` follow it).
   - Every model is allowed until the admin restricts it (an unmatched model gets the top level,
     §4.1).
   - Turning classification on refuses no model call by itself. Enforcement of model clearance
     begins as the admin adds clearance rules. Some safety caps do apply at once to content a
     detector, an upload label or a zone marks: memory above `memory.maxLevel` (default
     Confidential) isn't learned or indexed as text, turns above `sandbox.maxLevel` (default
     Internal) get no sandbox tools, turns above Public get the shell only while no egress domain
     is approved, and the gateway's unsandboxed built-in tools and Pi's discovered extensions and
     context files are off whenever classification is on.
   - The enable step and the model-table editor keep the warning list: the agents whose model
     would be refused at the configured levels, and the zones and detector categories that no
     cleared model can read.
   - **The risk this accepts:** until an admin restricts models, Confidential and Restricted labels
     are recorded and monitored but don't stop any model call. Doctor reports
     `classification.fail_open` as a warning while no clearance rule below the top level exists,
     and its message lists the safety caps above that are already enforced, so the warning
     doesn't imply nothing is.
