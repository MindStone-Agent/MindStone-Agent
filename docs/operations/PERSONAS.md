# Persona overlays (MVP)

Personas are reusable role/domain overlays that sit **below** the core agent
identity: the standing `IDENTITY.md`/`USER.md` context always comes first in the
prompt, and the overlay explicitly states that it never overrides the core
identity, user boundaries, or safety rules. This is the persona-package MVP from
`docs/refactor/AGENT_PACKS.md` (Persona Packs), scoped to local artifacts.

## Built-in personas

MindStone ships persona overlays of its own, in the repository at `packages/mindstone-core/assets/personas/<id>/`
(PERSONA.md, metadata.json, skills.json and safety.md, in the layout below). The gateway adds each one to the
install's personas folder the first time it starts with it (`persona/defaults.ts`, logged and audited as the
system's):

- **Once, and inactive.** Each id added is remembered in `<personas dir>/defaults-seeded.json`. Deleting a built-in
  persona sticks, an edited one is never overwritten, and nothing in the config changes: the Personas page shows it
  as available, not active, until an admin activates it.
- **Never over anything.** A persona already there under the same id is kept as it is, and an id the config already
  names (an active persona, a route's, a workflow step's) is never filled in, since a folder appearing there would be
  active at once.
- **With its skills, which it turns on only while it answers** (#462). A persona's skills.json limits the turn to
  those skills while it's active. The gateway installs every built-in skill before it adds the personas, with only
  `qa` on and the rest **off by default** (docs/operations/SKILLS.md, "Default skills"). A skill that is off by
  default comes on for a turn whose persona (or workflow step) lists it, and only then: adding a persona that stays
  inactive turns nothing on, and making it active brings its skills with it, with no install. An Admin's Disable
  wins over the list; Turn on on the Skills page turns a skill on for every turn. If a listed built-in isn't installed
  when the persona is added (a fallback: the skills are seeded first), it is installed off by default, unless an
  admin removed it before (the audit log records the uninstall, or it's a default skill like `qa` seeded once and
  gone since). A removed skill is left off the added persona's list (unless every skill it lists was removed: an
  empty list would mean every skill, so it keeps its list). A folder already in the skills folder under a listed id is
  left as it is. A persona naming a skill that isn't installed gets that skill reported missing while it's active,
  and the gateway refuses an edit that keeps it on the list until it's installed or taken off. If the skills wouldn't
  fit in the skills prompt budget, the persona waits for a later start. The budget is measured in the form the
  install's gateway turns use; on a fresh install, before setup, in the form `skills.loadOnDemand` asks for (guided
  setup's model providers turn on skills on demand; the terminal wizard's mock and skip choices don't).

Adding a built-in persona is adding a folder there; its skills.json may list only built-in skills.

**What this changes on every install.** On a new install, with no persona active, an Admin's turns carry only
`qa`'s catalog line (and what every turn is told, in [AGENT_DEFAULTS.md](AGENT_DEFAULTS.md)); the personas' skills are listed under "Available to turn on" with what each does and that it
comes on with its persona. With a persona active, its skills are in the turn's catalog (about 400 characters each with
skills on demand, the gateway's default; `mindstone chat` and routes without skills on demand put each skill's full
text in the prompt, and past the 24,000-character budget some are listed by name only, which `mindstone doctor` and
the Skills page say). An install upgraded from an earlier release keeps the personas' skills on, as they were; an
Admin can turn any of them off, or uninstall it, and it stays so.

| Persona | Id | Skills |
| --- | --- | --- |
| Business Development Specialist | `business-development` | `market-research`, `proposal-writer`, `deck-review`, `deck-builder`, `qa` |
| Personal Assistant | `personal-assistant` | `email-triage`, `calendar-help`, `meeting-notes`, `deliverable-tracker`, `deck-builder` |
| Security Assessment Analyst | `security-assessment-analyst` | `assessment-plan`, `findings-writeup`, `exec-summary`, `qa` |
| GRC / Compliance Analyst | `grc-compliance-analyst` | `control-mapping`, `policy-gap-review`, `qa` |

**Business Development Specialist:** market research and customer briefs with every claim cited to a page read,
proposals and scopes of work with marked blanks instead of invented figures, sales deck review and outlines, and
.pptx decks with the deck service.

**Personal Assistant:** says exactly what works today. Email works through the Gmail connector: new mail reaches the
agent as it arrives, and every reply waits for approval; the agent can't search the mailbox or email someone new.
Calendar works through the Google Calendar connector: the agent proposes an event and it's applied when the owner
approves it; it can't read the calendar in a chat. Both connectors are set up on the gateway host for now, not in
the Console. Test steps, written for a source install, are in [LIVE_UAT_RUNBOOK.md](LIVE_UAT_RUNBOOK.md) (its email
and calendar parts), and the settings in [EMAIL_CONNECTOR.md](EMAIL_CONNECTOR.md) and
[CALENDAR_CONNECTOR.md](CALENDAR_CONNECTOR.md). A full setup guide is tracked in
[#501](https://github.com/MindStone-Agent/MindStone-Agent/issues/501). A Console card for them is coming, and so are
Microsoft 365 mail and calendar. Both are smoke-tested against stub servers, not yet validated against live Gmail and
Google Calendar. Meeting notes come from a transcript or notes the owner gives: nothing joins or records a meeting
(the Teams connector is a design, not live). There are no timed
reminders until scheduled tasks ship. It also builds .pptx decks with the deck service.

Both are also base personas in guided setup's persona step (`business_development_specialist`,
`personal_assistant` in `packages/mindstone-core/src/profile/definitions.ts`, returned by `GET /admin/status` as
`profiles`), which writes the role into the agent's identity; the overlay is what brings the skills.

## Artifact layout

```text
<dataDir>/personas/<persona-id>/
  PERSONA.md          required — the role/domain overlay text
  metadata.json       optional — { "name", "version", "description" }
  safety.md           optional — appended to the overlay prompt
  skills.json         optional — ["skill-id", ...] installed skills it uses
  workflows.json      optional — ["workflow-id", ...] its workflows, in order
  knowledgebases.json optional — ["kb-id", ...] global KB collections it uses
  knowledgebases/     optional — its own private knowledge bases
    <kb-id>/          the global KB format: kb.json, sources/*.md, index.json
```

Default personas dir: `.runtime/mindstone/personas/` (override with
`personas.dir` in config).

## Activation

**Static (CLI):**

```bash
mindstone persona list
mindstone persona activate <persona-id>   # writes personas.active + transcript event persona_activated
mindstone persona status
mindstone persona deactivate              # clears personas.active + transcript event persona_deactivated
```

**Deterministic route rules (config)** — first matching rule wins, falling back
to `personas.active`:

```json
{
  "personas": {
    "active": "general-helper",
    "routes": [
      { "personaId": "cyber-analyst", "sessionKeyPrefix": "agent:default:sec" },
      { "personaId": "support", "sourceChannel": "webchat" }
    ]
  }
}
```

Rule fields (`sessionKeyPrefix`, `sourceChannel`, `sourceSubstrate`) AND
together within a rule. Resolution runs per turn in both the native chat/TUI
path and all Gateway routes.

**An agent's own persona (#534):** `agents.<id>.persona` names the persona
that answers that agent's turns:

```json
{
  "agents": {
    "default": { "id": "default", "persona": "general-helper" },
    "research": { "id": "research", "persona": "cyber-analyst" }
  }
}
```

The order for a turn, first match wins:

1. a persona the request names (App Engine);
2. a workflow step that routes to a persona;
3. the agent's own persona;
4. the route rules;
5. `personas.active`.

So route rules and `personas.active` apply only to agents with no persona of
their own. Unset, `null` or `""` means none; a value of spaces only is
refused (the admin API and `mindstone doctor` say so). A persona that doesn't load fails
the turn closed (no skills and no knowledge bases, and a `persona_load_failed`
event), as a route rule's does: it never falls back to a rule. With no workflow
configured, the agent's persona's own workflows are the candidates, as with
any answering persona. The reply records the persona as activated via
`agent:<id>`. The id must be the persona folder's own name, letter case
included, so macOS and Linux read the same persona: the admin API refuses a
case variant, and the doctor reports one. `default` and `routing.defaultAgentId` name the same agent, so a
persona under either key answers it; when both keys set one, the agent's own
key wins. An Admin can set it without advanced settings; the admin API refuses
a persona that doesn't load, and `mindstone doctor` reports one in the file
(`agents.persona`). A delegated child answers with its own agent's persona,
capped at the asking turn's skills and knowledge bases (see `DELEGATION.md`).

## A persona the agent proposes, with its components (#125)

The agent's `mindstone-persona-proposal` can carry `components`:
- `skills`, `workflows`, `knowledgebases`: existing ones, by id. The owner's
  turns tell the agent the ids this install has (installed skills, workflows
  that load, shared knowledge bases; up to 40 of each, then how many more),
  and the example in its instructions lists none (#160); it is asked to list
  only the ones the persona needs, up to 40 per list (#416). A listed id the
  install doesn't have (or a disabled skill) is left out and the proposal is
  recorded without it: the card's summary and `componentsDropped`, and the
  reply's note, name each one (#416). A skills or knowledge-base list whose
  ids are all left out is refused, because an empty list means every one;
  nothing is ever added. An id a new workflow's steps name that isn't here
  (and isn't brought by the persona) still drops the whole proposal in the
  same turn, and the reply says which. A refusal's reason also reaches the
  agent on its next owner turn, and the gateway logs a line for it.
- Same-turn repair (#448), for every proposal kind (persona, skill, memory,
  calendar, network): a block refused for how it was written (its JSON can't
  be read, or a field doesn't hold up) gets one corrected try before the
  reply is stored. A refusal made on purpose is never sent, whether the
  block's JSON can be read or not: a persona field it doesn't have, a persona
  whose listed ids aren't on this install (the only fixes would add ids or
  widen the persona), a persona whose lists aren't where the shape puts them
  (`components` not an object, or a key such as `knowledge_bases`), a network
  address, wildcard or refused name, a calendar operation other than create
  or update, a name with hidden characters. The gateway asks
  the turn's own model in an isolated brief call that carries only the
  refused block, the exact reason, the field's expected shape and, for a
  persona, the install's ids: no conversation, no tool results, no secrets.
  The corrected block is read by the same rules as any block: a card when it
  holds up, today's note when it doesn't. What the owner approves is bound
  in code: a network domain, a calendar operation and resource, and a memory
  path stay as the block wrote them; a persona repair keeps its id, name and
  boundaries, may remove ids from a list that is too long or write an id
  given as an object as its plain id, and never adds or drops a list, adds an
  id or a new component, or adds or drops a boundary. Such a field is read
  only when it is written plainly: in JSON that can't be parsed, its name must
  occur once, as the double-quoted key; any other spelling keeps today's
  note, with no repair. Text fields (a voice, a description, a memory's
  content, a missing reason) may be written or rewritten to fit the shape,
  and so may a bound field the block left out (a memory path, a calendar
  operation or resource, a persona's id or name): the owner reads every one
  on the card. A network block without a domain is never sent, a memory file
  that already exists still needs force to overwrite, and a calendar delete
  can't be produced. An answer
  that breaks these rules, or would add a block or change the reply's text,
  is refused, and the original reply stands. One repair per turn, at most 30 s
  (`PROPOSAL_REPAIR_TIMEOUT_MS`), on the turn's own abort signal, counted as
  `proposal_repair` usage, and recorded as a `proposal_repair` event (the
  kinds and the outcome, never the block). Never on a non-owner's turn, a
  delegated child's turn, a stopped turn, a reply cut at the length limit, a
  reply whose blocks are valid, or a routing mode other than `pi` and
  `pi-session`; a stop during the repair is a stopped turn, with nothing put up
  for approval (its event says `failed`, `stopped`). Nothing of the repair is streamed or kept in the agent's
  session. A skill refusal's reason now also reaches the agent on its next
  turn, as a persona's does.
  Approving the persona checks again that they exist (`422 unknown_component`
  otherwise, for one removed since) and writes them as its lists.
- The block is read where a CommonMark parser (micromark) puts it, which is
  how the Console shows the reply (#416): a proposal fence at the top level
  or in a list item is a block; one on a blockquote line with its own `>`,
  in an indented code block or in another fenced block is an example, left
  as written, never proposed and with no note. A block is cut out (with its
  indent and line break when it is its lines' whole text) and leaves a
  paragraph break: an empty line after the text before it, or, where the
  block is in a list that goes on after it, a hard line break (two spaces)
  on the line before, so a tight list stays tight. "In a list" follows where
  CommonMark puts the line (an item's line, a continuation or lazy line of
  an item, or an item's content column), so an indented top-level block
  doesn't make a heading or a table. A list item that is only a block goes
  with its marker. The rest of the reply shows as CommonMark shows it with
  each block replaced that way.
  What is streamed is always the start of what is stored.
- Departures from CommonMark are allowed for two reasons (PM ruling): (a)
  CommonMark alone would show real proposal JSON raw: the ticket's shape
  (JSON on the opener's line after text), an opener at the end of a line,
  a bare fence with the kind on its first line, JSON on the fence's info
  line, doubled openers, a block whose JSON ends before more text, an opener
  on a quote's lazy line, a block in an HTML block (shown as literal text),
  and a proposal fence in a list item with nothing in it whose JSON comes
  after that list, at the margin or an outer item's indent, empty lines
  between or not (D9; CommonMark shows the JSON as a paragraph);
  (b) our own removal of a block changes how the remaining text
  pairs: a fence-only line right after a block's JSON is its closing fence
  where, with the block cut, CommonMark would pair that line wrongly. Example:
  `Here it is: ```mindstone-persona-proposal {...}`, a lone fence, `Now run:`
  and a bash block; cut the block and the lone fence pairs with the bash
  block's, putting `Now run:` in a code box, so the lone fence is taken as the
  block's close. A proposal name inside a code line (`grep -n
  '```mindstone-persona-proposal {' notes.md`) counts as a fence only with a
  JSON object that parses after it. A body
  that isn't whole JSON, or a field the persona doesn't
  have, is refused and said.
- A persona block written in text is decided by content: JSON with the
  persona's name and its voice or working style (`PERSONA_PROPOSAL_SHAPE_KEYS`,
  no id needed) is a block, validated with `PERSONA_PROPOSAL_REQUIRED_KEYS`
  (a card if it holds up, the note if not); anything else stays as written,
  with no note.
- Limits (a denial-of-service fix): a reply with no proposal fence name isn't
  parsed. Otherwise proposals are read in its first 24,000 characters, before
  any deeply nested line, within a parse budget for text with no settled
  line. Past a limit the reply is read fail safe: nothing in it is proposed,
  blocks before the place reading stopped are taken out without a card, the
  rest shows as written (raw JSON included), and it ends with "(I couldn't
  read a proposal in that reply; ask me again.)". That happens to a reply of
  more than about 24,000 characters with a block after that point, five or
  more blocks in one sub-list (blocks in a row at the top level are all
  read), or a block after a long sub-list or quote. Known limit: after a
  list, quote or code block, runs of five or more proposal blocks can be
  read fail safe (raw blocks and a note asking to try again) and hold the
  stream until the reply ends; main records them (#515). A line still being
  written past 8,000 characters is held whole until it ends. Past 16 blocks the reply is
  cut at the 17th, and the rest of it, text included, isn't shown or stored;
  it ends with "(This reply was too long to show in full; ask me to
  continue.)". While a block is held back for more than a second, the Console
  stream gets one `reply_held` status: "Writing a proposal for your
  approval…" when what is held is proposal text, "Still writing…" for any
  other hold (a fence line waiting on its next line, say); connectors post
  only the finished reply.
- A reply stopped while it had proposal text is never put up for
  approval, and says so: it ends with "(The reply was stopped, so its
  proposal wasn't put up for approval.)". Stopped means the client went
  away (Stop, a closed tab, a dropped connection) or the turn was aborted
  (`POST /chat/abort`). A client that went away keeps the shown text and the
  note in the stored reply (the note alone if nothing was shown); an
  aborted turn stores no reply, as before, and the note ends its stream.
  "Proposal text" is read as the stored reply is: a block, a fence name read
  fail safe, or a fence name still being written ("```mindstone-ski", at
  least "mind": a bare "m" also starts markdown or mermaid), read as the
  block it would open. A proposal example gets no note: in a quote
  or a code block, shown or still being written, or in inline code in
  single backticks. A triple-backtick code span still being written can't
  be told from a block until its closing backticks arrive, so a stop there
  gets the note. A reply whose last model call broke off, after the turn
  finished, is decided as usual: a complete block is recorded and the
  approvals line shows, a cut block is refused with its note; then the
  stopped line.
- Skill and persona proposals are made only from the owner's chats, and a
  persona only from an unscoped one: an owner's App Engine run
  (`POST /agents/<id>/runs`) can propose a skill but not a persona. A block
  of a kind the chat can't propose is cut out as usual, nothing is recorded
  for it, and the reply ends with a note for the kind refused: "(Skill
  proposals can't be made from this chat, so the skill wasn't put up for
  approval.)", "(Persona proposals can't be made from this chat, so the
  persona wasn't put up for approval.)", or, with both in one reply, "(Skill
  and persona proposals can't be made from this chat, so neither was put
  up for approval.)". Another proposal in the same reply (a memory, say) is
  still recorded.
- Known limits, as CommonMark shows them: after a ```` ```markdown ````
  example, a real block is shown as code (the user sees the raw JSON; no
  card, no note), and a later ````` ```` `````-wrapped example can become a
  card. A code block left open by mistake before a real block shows it as
  code too: the user sees the raw JSON; no card, no note. An opener inside a
  link reference definition's title (not displayed) is read as text. Two
  lists with only a block between them become one loose list. A same-line
  block in a table row ends the table there, and one on a quote's lazy line
  moves the text after it out of the quote (the paragraph break the rule
  puts there).
- `new.skills` (up to 3), `new.workflows` (up to 3), `new.privateKnowledgebases`
  (up to 2, each up to 5 markdown text sources): each becomes **its own
  approval card**, linked to the persona's card.
  - A component card can be approved only after its persona's
    (`409 persona_pending`); rejecting the persona rejects its components
    that are still waiting.
  - An approved component joins its persona's list, except that a new skill
    for a persona that lists no skills adds nothing: that persona already uses
    every installed skill, the new one included. A new skill goes through the
    install gate (advanced settings), and one already installed, or with a
    built-in skill's id, is refused, force or not. Approving it installs it
    like any skill: it is also in the prompt with no persona active, and for
    every persona that lists no skills. A new workflow is checked strictly, can't hand the
    turn to or gate on a persona, its skills must be installed by then, and an
    id the config runs or a persona lists is refused. A new private KB is
    written and ingested.
  - If the persona's folder is gone when a component is approved, or is a
    different persona made later under the same id (the approved persona's
    `metadata.json` records its card's id), it is refused
    (`409 invalid_persona`) before anything is installed or written.
    A card left waiting under a rejected persona is rejected when someone
    tries to approve it (`409 persona_rejected`); one whose persona card no
    longer exists is refused (`409 persona_missing`) and can only be rejected.
  - Some components can only be checked at approval: a new workflow whose
    step names a skill that isn't installed by then, or whose id is already
    taken, is refused then (`422 invalid_workflow`, `409 workflow_exists`),
    and its card can be rejected. The persona itself is unaffected.
  - `mindstone approvals show` prints everything a card holds: a persona's
    listed skills, shared KBs and workflows (with their steps) and its linked
    cards; a workflow card's `workflow.json`; a KB card's source text. The
    approve prompt shows the same.
- A persona proposal that doesn't hold up (its own fields, its JSON, or its
  components) is dropped whole, and the reply says why. So is one that would
  put a kind it brings over its pending cap (6 component cards of a kind per
  agent whose persona isn't rejected; a plain skill proposal doesn't count).
  Only one persona proposal per reply is put up for approval; the reply says
  how many other persona blocks were dropped. A separate skill proposal with
  the id of a skill the persona brings isn't saved. A skill's label is one
  line. A persona's new components may not hold characters that can't be
  seen. A plain skill proposal may not hold escape sequences, C1 or other
  control characters (line breaks and tabs aside, and not those in its label
  or description, which are one line), bidi overrides, separators or tag
  characters; it may hold zero-width joiners and variation selectors, which
  real writing needs. A memory write's path and a calendar mutation's
  resource are one line with none of those either (zero-width joiners stay
  allowed there, for Persian, Indic and emoji names; a private KB's name,
  a persona component, refuses them); a proposal that breaks this is dropped.
  The CLI shows invisible characters as `\u{..}` in `approvals show` and the
  approve prompt, for drafts, memory writes and mutations too (stacked
  combining marks are shown as they are). Every drop on an owner's turn,
  persona or skill, is said in the reply and is a transcript event.
  Approving a proposed KB ingests its text sources only; if a URL
  source was added to it in between, ingest it from the persona editor. A
  component approved into a persona that no longer loads is added to its
  list but reported as not in use (`listed: false`); a skill for one that
  lists no skills adds nothing. A list file of the wrong shape is never
  rewritten: the component is reported as not added, to fix it by hand.
  Components are refused for: invisible characters or stacked combining marks
  in any of their text, a skill or workflow id both listed and brought as new
  (a shared KB and a private KB may share an id: they are separate), or a new
  skill with a built-in skill's id. Approving never activates, and a non-owner's
  proposal is dropped.
- The links live in the approval store (`parentApprovalId`), so a persona's
  lists only ever hold components that exist.

## Building a persona in the Console (#125)

The admin API creates and edits personas, workflows and private knowledge
bases ([API_REFERENCE.md](../gateway/API_REFERENCE.md), "Admin API"). The
rules:
- Saving never activates a persona; switching to it is a separate step.
- A new persona id is lowercase; an id already on disk in any case, or one
  the config uses, is refused, as for an approved proposal (#105).
- Every component a persona lists must exist: installed skills, workflows
  that load, global collections. A new skill goes through the Skill Builder
  and the advanced-settings install gate first.
- Private KBs take markdown text sources, and URL sources with the
  advanced-settings permission (the gateway host fetches them at ingest).
- Creates are staged in a dot folder and moved into place; nothing
  half-written is ever listed.

## Components at run time (#125)

While a persona is active, its components are the ones in play. The active
persona is the one that answers the turn: one named by an App Engine request,
then one a workflow step routes to, then the agent's own persona
(`agents.<id>.persona`), then the route rules and `personas.active`.
With no persona active, nothing changes.

- **Skills.** Only the skills in `skills.json` go into the owner's prompt,
  including any that are off by default (#462): the persona brings them on while
  it answers. A skill an Admin disabled stays out. With no `skills.json` (or an
  empty list), every installed skill that is on goes in, as before. A listed skill that isn't installed is skipped, and the turn records
  it. A persona pack's existing `skills.json` now restricts the prompt to
  those skills.
- **Global knowledge bases.** Only the collections in `knowledgebases.json`
  are searched. With none listed, every global collection is searched, whether
  or not the persona has private KBs.
- **Private knowledge bases.** A persona's own KBs, under
  `personas/<id>/knowledgebases/`, are searched only while that persona is
  active: on the owner's turns and on tenant App Engine runs under it, never
  under another persona. Non-owner chats get no recall at all. Their recall
  ids are `pkb:<persona-id>:<kb-id>:<source>`, so a private and a global KB
  with the same id stay apart. They are the persona's own files: a persona
  folder, `knowledgebases` folder, KB folder, `kb.json`, `index.json`,
  `vectors.json` or `sources` that is a symbolic link is not used, and ingesting one refuses
  linked source files and folder sources outside it. Like global collections, they are embedded at ingest when the install has an embedder, and then also recalled by meaning (#125 §5). Manage them with `mindstone kb … --persona <id>`
  ([KNOWLEDGEBASES.md](KNOWLEDGEBASES.md)). "Private" is a recall rule, not a
  security boundary: anything a reply quotes lands in the transcript, the
  agent's file tools (off by default) can read any file it can reach, and
  anyone who can write the data folder can place content anywhere (hard
  links, or a global KB whose files point at a private one).
- **Workflows.** Every workflow in `workflows.json` is a candidate, in order;
  the first to reach a decision is used, and a gate with `onFail: "stop"`
  ends the selection ([WORKFLOWS.md](WORKFLOWS.md)). `workflows.active` and
  workflow route rules still come first. A persona named by an App Engine
  request uses its own `workflows.json`.
- **Workflow steps.** When a step routes to another persona, that persona's
  components apply. A step's `skills` narrow the skill set. Its
  `knowledgebases` narrow global collections and private KBs each on its own:
  a kind is narrowed only if the step names one of its KBs, so naming a
  private KB never turns global recall off. A step id that matches no KB
  narrows nothing, and the turn records it (`stepKnowledgebasesUnknown`). When a persona named by the
  request answers instead of the one a step routed to, that step doesn't
  narrow it. With no persona active, a step's lists are only logged, as
  before.
- Each assistant entry, and the gateway's native chat response, records
  `personaComponents`: the persona, its skill list (or `all`) and the skills
  in the prompt, any listed skill that is missing, its global KB list (or
  `all`), a step's KB list, and whether its own private KBs were searched.
  Like `personaContext`, it is left out of the entries a non-owner's response
  returns. The Console's Skills page marks a skill the persona set in
  `personas.active` leaves out as not in the prompt (route rules and
  workflows aren't reflected there).

## Behavior notes

- A resolved-but-unloadable persona (missing `PERSONA.md`, bad `metadata.json`,
  a list file that isn't a list) never blocks the turn: the turn runs without
  the overlay and a `persona_load_failed` event is appended to the transcript.
  It runs with **no skills and no knowledge bases** (#142 review), not with
  every skill and every collection, and its `personaComponents` say
  `loadFailed: true`.
- `skills.json`, `workflows.json` and `knowledgebases.json` are `["id", …]` or
  `{"<name>": ["id", …]}` with only that key; ids are non-empty strings. Any
  other shape (`{}`, `null`, a misspelt key, `[1]`, `[""]`) makes the persona
  fail to load, since reading it as "no list" would mean everything.
- Route/chat responses report the injected persona in `personaContext`
  (`personaId`, `reason`, `tokenEstimate`), mirroring `identityContext`.
- Visibility: `mindstone status` (Personas/Persona active lines),
  `mindstone doctor` (`personas.catalog`, `personas.active` checks — broken
  persona dirs are flagged), TUI `/persona` panel.

## Claim status

Implemented + smoke-tested (`npm run smoke:persona`, 2026-07-01): artifact
loading, identity-first precedence (asserted on the built prompt plan),
CLI activate/deactivate with transcript events, deterministic route rules
(rule beats static active), mock-routed chat turn carrying `personaContext`,
status/doctor visibility, and load-failure surfacing. Not yet validated with a
live provider (no live-LLM claims). Components take effect at run time (#125,
`scripts/smoke-persona-components.sh`): skills, global and private knowledge
bases, and workflows, as described above.
