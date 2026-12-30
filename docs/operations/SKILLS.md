# Skill Builder (v1)

Skills are reusable capability surfaces: a stable JSON definition plus a
`SKILL.md` prompt document. Issue #13 adds on-disk skill artifacts with an
explicit draft → install approval path. The existing **Integration Builder**
(`mindstone skill integration-builder`) is the first built-in example and the
template the artifact schema generalizes.

## Built-in skills

Sixteen skills ship with MindStone, and a new install has all sixteen installed. **Only `qa` is on**
(#342 item 4, #462). The other fifteen are installed **off by default**: an Admin turns one on with
**Turn on** on the Console's Skills page (it needs advanced settings), and a persona or workflow step whose
skill list names one brings it on while that persona or step answers (docs/operations/PERSONAS.md). Adding a
persona that stays inactive turns nothing on. The agent still knows what each skill that is off does, and how
it is turned on ("Available to turn on", below). See "Default skills" for installs upgraded from an earlier
release, which keep every skill that was on.

| Id | What it is for | Full text | Catalog line |
| --- | --- | --- | --- |
| `integration-builder` | Plans a connection to an outside system (an API, a webhook, a chat app, a tool or an automation): a brief with the safety checks and an implementation checklist. | about 3,100 characters | about 600 characters |
| `qa` | Independent, refute-first review of any work before it goes to someone: when review is required, verdicts and severities, how to tell whether a check can be trusted, the review loop, the briefs to hand a reviewer, and the receipt. On by default. | about 9,300 characters | about 560 characters |
| `godot` | Works on a Godot 4 project from the sandbox shell: layout, import, a headless load check, GUT tests, and the rules for reading the result (the exit code is not the verdict). Needs Godot in the sandbox image (`install-stack.sh --with-godot`, or `install-stack.ps1 -WithGodot` on Windows; `mindstone doctor` shows whether the sandbox has it) and the shell tools on; see [SANDBOX.md](SANDBOX.md#godot-optional). Text only, no files. Written against Godot 4.8's [command line](https://docs.godotengine.org/en/stable/tutorials/editor/command_line_tutorial.html) and [GUT 9.7.1](https://gut.readthedocs.io/en/v9.7.1/). | about 4,000 characters | about 410 characters |
| `market-research` | Business Development Specialist: market, competitor and customer research on the web, every claim cited to a page read; a plan for briefs with several parts. | about 2,700 characters | about 430 characters |
| `proposal-writer` | Business Development Specialist: proposals and scopes of work (scope, deliverables, assumptions, exclusions, timeline) with marked blanks for every price and date the owner hasn't given. | about 2,500 characters | about 470 characters |
| `deck-review` | Business Development Specialist: reviews a sales deck from its text or slide screenshots, or outlines one. | about 1,800 characters | about 400 characters |
| `deck-builder` | Both personas: builds a .pptx with the deck service's `build_deck` tool, on the slide master when there is one; without it, says the deck service isn't turned on and gives the outline. | about 1,900 characters | about 380 characters |
| `email-triage` | Personal Assistant: summaries, commitments and draft replies for mail the email connector brings in or the owner pastes; every reply waits for approval. | about 3,800 characters | about 460 characters |
| `calendar-help` | Personal Assistant: proposes Google Calendar events to create or change (applied after approval) and plans from an agenda the owner gives. | about 3,500 characters | about 390 characters |
| `meeting-notes` | Personal Assistant: notes (summary, decisions, action items with owners and dates, open questions) from a transcript or notes the owner gives. | about 2,100 characters | about 440 characters |
| `deliverable-tracker` | Personal Assistant: saves the deliverables the owner asks to track, lists them back from memory, and plans one with `todo`. | about 2,500 characters | about 420 characters |
| `assessment-plan` | Scopes a security assessment as a plan: assets, methods, rules of engagement, authorization, deliverables. Suggested by the Security Assessment Analyst base persona. | about 3,300 characters | about 460 characters |
| `findings-writeup` | Security findings from the evidence given: evidence, severity with a CVSS-style rationale (no numeric score without every input), impact, remediation. Security Assessment Analyst. | about 3,500 characters | about 450 characters |
| `exec-summary` | A leadership summary of findings, risk themes and prioritized next steps, with a deck outline; calls the decks service's `build_deck` when the turn offers it, and says so when it doesn't. Security Assessment Analyst. | about 2,700 characters | about 450 characters |
| `control-mapping` | Maps the organization's documents and controls to NIST CSF 2.0, ISO/IEC 27001:2022 or CIS Controls v8, using `kb_search` when offered and citing the passage behind each mapping; control ids and short titles only, no framework text. GRC / Compliance Analyst. | about 3,100 characters | about 470 characters |
| `policy-gap-review` | Compares a policy with a framework or requirement set: each gap with the policy's own words and recommended language. GRC / Compliance Analyst. | about 2,600 characters | about 410 characters |

With skills on demand (the default on the gateway, see "How skills reach the
prompt"), the prompt carries the catalog line and the agent loads the full
text with `skill_load` when a request needs it.

**What the QA skill tells the agent.** For work it did not write, to review it:
findings ranked by severity with evidence, a verdict for each claim checked,
and what it did not check. For its own work, to say that its check is a
self-check and not an independent review, and to write the brief for another
person, another agent or a fresh conversation with no memory of this one.
Nothing in the skill starts that reviewer: the owner takes the brief to one.
These are instructions to the model, not something the gateway enforces. Its
`SKILL.md` is kept to 8,000 characters so it loads in full beside other skills.

**The persona skills say what works today, and what doesn't.** The Business
Development Specialist's skills need the web tools for research (`web_search`
needs a search provider), and `deck-builder` needs the deck service for a .pptx;
each says so when the tool isn't there, and `deck-builder` never says a file was
made unless `build_deck` returned one. The Personal Assistant's skills are bounded by the
connectors: the email connector (Gmail) brings new mail in as its own turn and
holds every reply for approval, and the agent can't search the mailbox or email
someone new; the calendar connector (Google Calendar) applies an event the agent
proposes once the owner approves it, and the agent can't read the agenda in a
chat; meeting notes come only from a transcript or notes the owner gives, since
nothing joins or records a meeting (the Teams connector is a design, not live);
and there are no timed reminders until scheduled tasks ship. Each skill says
how to set up its connector when it isn't there: Gmail and Google Calendar are
set up on the gateway host for now, not in the Console, and the skill says not
to give Console steps for them. Test steps, written for a source install, are
in [LIVE_UAT_RUNBOOK.md](LIVE_UAT_RUNBOOK.md) (its email and calendar parts),
and the settings in [EMAIL_CONNECTOR.md](EMAIL_CONNECTOR.md) and
[CALENDAR_CONNECTOR.md](CALENDAR_CONNECTOR.md). A full setup guide is tracked
in [#501](https://github.com/MindStone-Agent/MindStone-Agent/issues/501). A
Console card for them is coming, and so are Microsoft 365 mail and calendar. The email and calendar
connectors are smoke-tested against stub servers; live Gmail and Google
Calendar haven't been validated yet.

The tool-use eval has 29 cases for them (`skill-bizdev-*`, `skill-deck-builder-*`, `skill-pa-*`): a
request that matches a skill expects `skill_load` with that skill's id (the
case's `skillId`), and one that names the subject only in passing, or asks a
definition, expects no tool.

Every built-in's id is reserved: `qa`, `integration-builder`, `godot` and the thirteen persona skills above. A custom skill already
installed under one of them stays as it is and shadows the built-in. Since every built-in is installed (on or
off), building a draft from one under its own id is refused as already installed unless it is forced
(`--force`, or `force` in the admin API); give the draft a new id to keep the built-in as it is. A persona proposal can't bring a new
skill under a built-in's id.

**The descriptions are what the agent knows a skill by** (#462). Each built-in's description and when-to-use
lines say plainly what it does and when, in the words of the person asking, and fit the catalog's limits (a
description of at most 300 characters and 1 to 5 when-to-use lines of at most 160), so no catalog line is cut.
`scripts/smoke-skill-availability.sh` (A8) fails a built-in that breaks this.

## Default skills

The gateway installs every built-in skill the first time it starts on an install, once, and remembers each in
`<skills dir>/defaults-seeded.json`. `qa` goes in on; the other fifteen go in **off by default** (#462). It
needs no advanced-settings permission, and the admin audit log records each as `skill_installed` by user
`system`, with `reason: "default_skill"` for `qa` and `reason: "default_skill_off"` (and `offByDefault: true`)
for the others.

- **Off by default** is its own list, `offByDefault` in `<skills dir>/disabled.json`, beside an Admin's
  `disabled`. A skill on it is out of every turn unless the turn's skill list (the active persona's, or a
  workflow step's) names it. An Admin's Disable wins over the list. **Turn on** (the Enable action,
  `POST /admin/skills/<id>/enable`) takes a skill off both lists, so it is on everywhere. The entry is written before the skill's folder, so a stop part-way leaves the skill off,
  never on.
- **Uninstalling or disabling a built-in afterwards sticks**: a restart doesn't bring it back. On an install
  from before `defaults-seeded.json` existed, an uninstall the admin audit log records counts too. Deleting
  `defaults-seeded.json` (with no such audit entry) installs the missing built-ins again at the next start.
- **A skill already installed under a built-in's id** (a custom one, or a built-in an earlier release installed)
  is never replaced, and stays on or off as it was.
- **`qa` never pushes another skill out of the prompt budget.** If installing it would leave an installed skill
  over the budget (or skills are over it already), the gateway skips it, logs a warning, and tries again at each
  start until there is room. The budget is measured in the form the install's turns use at that start: with
  skills on demand, `qa` takes its catalog line (about 560 characters). The skills that go in off take no room
  on any turn until they are on.
- **A config file that doesn't load** installs nothing; the next start tries again.
- **Who gets `qa`:** like any skill that is on, every turn that gets skills, which includes the turns of channel
  senders allowed tools, not only the owner's own.

**Installs upgraded from an earlier release keep what is on** (#462). Earlier releases turned on the built-in
personas' thirteen skills with the personas. An upgrade never turns a skill off: those skills, `qa` and any
skill an Admin installed stay exactly as they were, on or off. A default built-in of those releases (`qa` and the
thirteen persona skills, `PRE_462_DEFAULT_SKILL_IDS`) that is missing counts as removed by an Admin (with the admin
API, the CLI, whose releases wrote no audit line, or by hand) only with evidence it was installed in this skills
folder: this folder's `defaults-seeded.json` lists it (`qa`); or this folder has its own `defaults-seeded.json` and
the admin audit log (`<data dir>/admin/audit.jsonl`) has a `skill_installed` line for it, whatever its reason; or,
as well, when the audit log is missing, can't be read, or holds no seeding line (a `skill_installed` line with reason
`default_skill`, `default_persona` or `default_skill_off`: deleted, emptied or rotated since), this folder has its
own `defaults-seeded.json` and a seeded built-in persona lists it. The personas' lists are added to the log's install
lines, never put in their place. A removed
one is never installed again, and a persona that lists it doesn't bring it back. A skills folder without its own
`defaults-seeded.json` was never seeded (a release before 0.3.1, or a new folder the config points at): nothing in
it counts as removed, so the defaults come in as on a new install, `qa` on and the other built-ins off. The same
holds for a default built-in with no evidence (a release that left the personas out over the budget, or a first
start that stopped part-way). The built-in no earlier release installed (`integration-builder`) comes in off,
unless the audit log records an Admin uninstalling it. Known gaps: when the config moved to a new skills folder and
that folder was later seeded too, `skill_installed` lines the audit log holds from the old folder still count for
the new one, so a default built-in installed only in the old folder stays out of the new one (an Admin installs it
from the Skills page); and a log an Admin cut down by hand that still holds some seeding lines is believed as it is,
so a default whose install line was cut and that is gone comes back, off by default (on with a persona that lists
it). The first start of
this release writes `<skills dir>/defaults-policy.json` once, before anything is seeded: `upgradedInstall` says
whether the install predates the rule (skills, or seeded skills or personas, were there), and `builtinsOnBefore`
lists the built-ins other than `qa` that were on then (never one that is off by default). A fresh install's list is
empty; an upgraded install's names the skills earlier releases turned on, and the gateway logs how many stay on.
When the list of disabled skills can't be read, no marker is written and the next start tries again.
`mindstone skill install` and `uninstall` write the admin audit log, as the admin API does.

**Going back to an earlier release, then forward again.** An earlier release doesn't know off by default, so it
turns every installed built-in on; a Disable or Enable made there rewrites `disabled.json` without the off list, so
coming back to this release keeps those skills on (and, since the marker is already written, shows no note).

## How skills reach the prompt

Skills reach the owner's prompt in one of two forms.

**On demand (the default on the gateway).** The prompt carries a catalog: one
line per skill with its id, its label, its description and its when-to-use
lines. Each line is cleaned to a single line and capped: the label at 80
characters, the description at 300, and at most 5 when-to-use lines of 160
characters each. The prompt tells the agent to call `skill_load` with a skill's
id before it follows a skill whose description matches the request, and not to
load a skill that is only mentioned in passing. `skill_load` returns the
skill's full text (every reviewed field and its `SKILL.md`), the same text the
full form puts in the prompt. Installed skills are admin-approved, so that text
is instructions the agent follows, as before.

What `skill_load` enforces, whatever the model asks for:

- **Only this turn's skills.** The id must be an installed skill that loads,
  is on the turn's skill list (the active persona's, or a workflow step's), and
  is not disabled. The skills are read again at each call, so a skill disabled
  or uninstalled during a turn is not loaded. Anything else is refused, and the
  refusal names the ids the turn can load. An id that is not a skill id
  (lowercase letters, digits and hyphens) is refused before anything is read.
- **Size.** At most 40,000 characters of a skill's text come back; past that it
  is cut, with a line that says so. For a skill with files whose files the
  sandbox has, the cut line names the line of `SKILL.md` to read on from:
  `[cut at line L of SKILL.md: read /skills/<id>/SKILL.md from line L (read's
  offset) for the rest]` (see [Skills with files](#skills-with-files)).
- **What it can't take back.** A skill's text the agent loaded is a tool result
  in that conversation's history, and it stays there on later turns (until the
  conversation is compacted or pruned), even after the skill is disabled,
  uninstalled or replaced. The catalog is rebuilt on every turn, a disabled
  skill is named in it with the instruction not to act on it, and `skill_load`
  refuses to load it again; an older copy already in the conversation is not
  removed. The same goes for a skill the turn's list no longer holds (another persona, or a
  workflow step that narrows it): the catalog tells the agent that a skill loaded
  earlier and not listed now no longer applies, but the text stays in the
  history. Start a new conversation to be sure the agent has none of it.
- **Who gets it.** Exactly the turns that get the catalog: a turn that gets
  skills at all (the owner's, and a connector's tool senders'), on the
  `pi-session` route, without `routing.pi.noExtensions`, while
  `skills.loadOnDemand` is not `false`, and only while the turn has a skill to
  load.

**In full.** Every skill's full text is in the prompt. This is the form for
`skills.loadOnDemand: false`, for the `placeholder`, `mock` and `pi` routes,
for `routing.pi.noExtensions` (which takes away every tool the gateway adds),
for `mindstone chat`, and for the Pi adapter in the terminal. None of those has
`skill_load`, so none of them gets the catalog. On the gateway the form is the
install's, not the turn's: a Docker stack set up with guided setup (the
`pi-session` route) gives every turn that gets skills the catalog.

`skills.loadOnDemand` is set in the config file or with
`PATCH /admin/config/skills`, and changing it needs no advanced-settings
permission either way: both forms put only installed skills in the prompt. It
applies from the next turn. `mindstone doctor` has a `skills.loadOnDemand`
check, present once a skill is installed, that says which form the gateway's
turns use and, for the full form, why.

## The prompt budget

Installed skills share 24,000 characters of the owner's prompt. They are
measured in order of id, in the form the turn uses:

- **On demand**, the budget bounds the catalog. A skill whose catalog line no
  longer fits gets a short line instead: its id, its label and the first 120
  characters of its description. The agent can still load it with
  `skill_load`. A catalog line is at most about 1,450 characters (the built-in
  ones are about 430 and 520), so the budget holds at least 16 skills before any line
  is cut short, and usually 40 or more. When the catalog itself is too big,
  narrow it: give the active persona its own skill list, shorten long
  descriptions and when-to-use lines, or remove skills.
- **In full**, a skill that no longer fits is listed by id, label and
  description only, and the agent is told its instructions are not loaded.

A skill's instructions are never cut part-way in the prompt (`skill_load`
cuts a skill's text only past 40,000 characters). Two places say when a skill
is over the budget: the
Console's Skills page marks the skill. With skills on demand it reads
"Installed, past the prompt budget: the agent sees a short entry for it and can
still load it when a request matches". In the full form it reads "Installed,
but over the prompt budget: the agent sees only its name and description", and
that line also shows for a skill the active persona's list leaves out, which
is in neither form. `mindstone doctor` has a
`skills.promptBudget` check, present once a skill is installed, that warns and
names the skills over the budget (it passes with the count and the characters
used otherwise). Both measure what an owner's gateway turn loads: the form it
uses and, with an active persona that has its own skill list, only that list.
`GET /admin/skills` also carries `loadOnDemand`, the form the Skills page
measured, and `overBudget: true` on a skill past the budget (as opposed to one
left out by the persona's list). To make room, remove or shorten a skill, or give a persona its own
skill list: a persona with one loads only those.

## Available to turn on

The agent knows every skill it could turn on, not only the ones that are on (#462). Each turn that gets skills
also gets an **Available to turn on** block, after its own skills: one line per skill that is here but not on for
that turn, in the same form as the catalog (id, label, description and when-to-use lines, each on one line and
capped), grouped by how the skill is turned on:

| Group | Which skills | How it is turned on (the words the agent is given) |
| --- | --- | --- |
| Off here | installed, off by default, and not named by this turn's list | Turn on on the Skills page (advanced settings), or a persona or workflow that lists it; the line names those, "comes on with: ..." |
| On here, but not in this turn's list | on, but left out by the active persona's or workflow step's list | an Admin adds it to that persona's skills on the Personas page, or makes another persona active |
| Disabled by an Admin | on the `disabled` list | Enable on the Skills page (advanced settings) |
| Built in, not installed here | a built-in an Admin uninstalled | on the Skills page, under Built-in skills: Build a skill from this, then Install |

The block tells the agent, when a request needs one of these skills, to name it (its name and id), say in one
sentence what it would do and how it is turned on (an Admin does it if the person asking can't), and offer to go
ahead once it is on; never to follow such a skill or say it used one; to name only skills in its prompt; when
nothing covers a request that needs a specific skill, to say so and point to the Skill Builder; and to bring none
of this up otherwise. The reply is plain text, so it reads the same in the Console and over a connector (#429).
These are instructions to the model; what the code enforces is below.

- **Trusted text only.** The lines come from installed skills (an Admin installed each, with advanced settings,
  or it shipped) and the shipped built-ins. Drafts (`<skills dir>/drafts/`) and pending skill proposals are never
  read. Every line goes through the same one-line, capped rendering as the catalog, and no text can close the
  block. MindStone has no skills a User installs: Users' own agents get no skills at all (#391), and their turns
  get no block.
- **Its own budget.** Full lines up to 8,000 characters, then short lines (id, label and the start of the
  description), then ids only, then a count: "and N more skills; an Admin can see them all on the Skills page".
  The whole block, its instructions included, never passes 12,000 characters, however many skills there are. The
  fifteen built-ins' lines take about 6,600 characters (the block, with its instructions, under 2,200 tokens). The groups come in the order of the table, so built-ins that aren't installed, then disabled skills,
  lose their full lines first. The block never takes from the 24,000 characters of the turn's own skills.
- **`skill_describe`.** On the turns that get the catalog and `skill_load`, a read-only tool returns a skill's
  full description: label, description, goal, when to use, outputs, safety notes, what a built-in needs (web
  search, a connector, the deck service, a knowledge base, memory saving), and whether it is on for this turn or
  how it is turned on. Never its instructions: those come only from `skill_load`, for a skill that is on. An
  unknown id, a draft, or an id that isn't a skill id gets "no skill by that id". It is offered while the turn
  has a skill to describe.
- **`skill_load` says how to turn a skill on.** Asked for a skill that is off here, not in the turn's list, or a
  built-in that isn't installed, it refuses with the same words as the block, and the ids the turn can load.
- **`skills.listAvailable`** (on unless set `false`, in the config file or with `PATCH /admin/config/skills`)
  is an Admin setting. `false` takes the block and `skill_describe` away, so the agent knows only the skills that
  are on, and a disabled skill is named by id only, as before. The tool-use eval sets it `false` so its cases'
  prompts stay as they were.

**Tools that are off** get the same treatment, on an Admin's own turns (a Console Admin's, and a connector's
`ownerSenders` in their direct messages). The turn's tools statement lists what is off on this install and where
it is turned on: shell tools (MindStone settings, Shell tools for the agent), web search and pages (MindStone
settings, Web search and pages, or a search provider there), Microsoft Teams (MindStone settings), and the email
and Google Calendar connectors (set up on the gateway host). The agent is told to name them only when a request
needs one. Other turns are told, as before, to ask an administrator, without the settings.

**How it is checked.** `scripts/smoke-skill-availability.sh` checks the defaults, the block, `skill_describe`,
the refusals, the usage records and an upgrade from the 0.3.11 layout, and
`scripts/smoke-skill-availability-mutation.sh` breaks each rule in a copy and checks the smoke catches it.
`scripts/probe-skill-availability.mjs` measures the agent itself: on a fresh install, one request for each of the
fifteen skills that are off, in a Console chat and over a connector, counting how many replies name the right
skill and where it is turned on, and any made-up skill name; plus a skill turned on first (it must load it), a
request no skill covers, ordinary questions (no mention of skills), and shell tools and web search off. Run it
against a model with `--base-url` and `--model`; `--stub` runs it against a scripted stub, which is what
`scripts/smoke-skill-availability-probe.sh` does.

## Which skills are used

So an Admin can later turn off the built-ins no one uses, the gateway records which skills are loaded (#462), in
`<skills dir>/.usage/` (a dot folder no skill id can name):

- `since.json`: when recording started here, written once at the first start of this release (written again as
  now if it is missing, can't be read, or is in the future, which can only shorten the record).
- `loaded-<id>.json`: the last time `skill_load` loaded that skill on a gateway turn, written at most once an
  hour. A refused load is not a use. Nothing about who loaded it, in which conversation, or how often is kept.
- `full-form.json`: the last time a turn carried skills in full, written at most once an hour. On such a turn
  nothing is loaded, so nothing can be counted. Two kinds of turn write it: a gateway turn on an install set up
  that way (see "How skills reach the prompt"), and every terminal turn (`mindstone chat`, the TUI, App Engine from
  the CLI, and the Pi adapter), which always carries skills in full.

**What counts as used, and what is unknown.** A skill is used when `skill_load` loaded it in the last 30 days, or
when a persona the config can make answer, or a workflow, lists it. Nothing else counts, and nothing is ever
counted as unused for want of a record. Usage is **unknown**, and no skill is suggested as unused, until recording
has run 30 days, and for 30 days after any turn that carried skills in full (gateway or terminal). It is also
unknown while a usage record can't be read, while the `.usage` folder can't be written (checked at every gateway
start and every time the Skills page reads its note), for 30 days after a record couldn't be written (kept in
`.usage/write-failed.json` where it can be, so a restart remembers), and while a persona, a workflow or
the admin audit log can't be read.

**Where a terminal turn's marker goes.** Into the skills directory the turn read its skills from, the one its config
names, so a terminal turn always marks the skills it could have used:

- **Covered:** a native install, where the CLI and the gateway share one data folder; the Docker stack with the CLI
  run inside the gateway's container (`docker compose exec gateway ./scripts/mindstone chat`), which reads the stack's
  volume; and a CLI on the host whose config points `skills.dir` at the stack's skills folder.
- **Not affected:** a CLI on the host with its own data folder reads its own skills folder, not the stack's, so its
  turns can't use the stack's skills and its marker lands in its own folder.
- **Not covered:** a terminal that reads a skills folder it can't write to (a host user without write access to the
  stack's folder). Its turns use those skills but leave no marker; the CLI says so once, on stderr, and the
  gateway can't see it. The Admin still chooses what to turn off, and each skill is one click back on.

No record goes back before this release: the usage ledger keeps only the tool's name, not which skill it
loaded, and session transcripts are people's conversations, so neither is read for it. A failed gateway write is
remembered by the gateway, so a skill is never counted as unused for want of a record.

## Turning built-ins back to the default (upgraded installs)

An install upgraded from a release that turned the personas' skills on keeps them on (see "Default skills"). The
Console's Skills page offers a way back to the new default, once (#462, `GET /admin/skill-defaults`):

- **When it shows:** the policy marker lists built-ins that were on before this release (`builtinsOnBefore`), the
  note hasn't been closed, and a built-in other than `qa` is on now. A fresh install never shows it, even after an
  Admin turns skills on.
- **What it lists:** every built-in other than `qa` that is on now, with the last time `skill_load` loaded it (or no
  record yet), and the personas and workflows whose lists name it (`listedBy`).
- **The suggestion, `unused`:** loaded in the last 30 days, listed by a persona the config can make answer (the
  active one, a route's, an agent's own, a workflow step's) or by a workflow, or installed or turned on in the last
  30 days (the admin audit log) is not unused; the rest is. Unknown is never unused: until recording has run 30 days
  (`usage.judgeableFrom`), and while a gateway turn carried skills in full in the last 30 days, a usage record can't
  be read or written, a persona or workflow can't be read, or the audit log can't be read, nothing is suggested
  (`usage.known: false` with `unknownReason`).
- **Turning skills off** (`POST /admin/skill-defaults/trim`, `{ "skills": [ids], "etag": "<the note's etag>" }`):
  any of the listed skills, chosen by the Admin. Each is put back **off by default**, never disabled and never
  uninstalled: Enable turns it on again, and a persona or workflow that lists it still brings it on while it
  answers. `qa` is refused (`400`, `default_skill`), as is a skill that isn't on or an unknown id (`409`,
  `not_on`), anything changed since the note was read (`409`, `state_changed`, its etag, which covers the note's
  state too), a note already kept or trimmed elsewhere (`409`, `note_closed`: nothing more is turned off), and a list
  of disabled skills that can't be read (`409`, `list_unreadable`); each `409` carries the note as it is now. Each skill is audited on its own line, `skill_turned_off` with the user and a reason:
  `unused_30_days` when it was in the unused set when checked, otherwise `admin_chose`.
- **Keeping them** (`POST /admin/skill-defaults/keep`, `{}`): nothing changes; audited
  (`skill_defaults_note_kept`). A note already kept or trimmed elsewhere is refused (`409`, `note_closed`, with the
  note as it is now) and stays as it was; with no marker, `409` (`no_note`). Keeping or turning any off closes the note for good (`note.state` in
  `defaults-policy.json`).
- Both need the Admin role and, like every admin write, the user id (signed, where the gateway enforces signed
  identity). Neither needs advanced settings: they only turn skills off.

`scripts/smoke-skill-defaults-note.sh` checks the note, the suggestion's rules and the routes on a gateway upgraded
from the 0.3.11 layout; `scripts/smoke-skill-defaults-note-mutation.sh` breaks each rule and checks the smoke fails.

## Artifact layout

```text
<dataDir>/skills/<id>/skill.json + SKILL.md [+ files/]          # installed (approved)
<dataDir>/skills/drafts/<id>/skill.json + SKILL.md [+ files/]   # drafts awaiting approval
```

`files/` is optional: a skill's references and scripts (#403). See
[Skills with files](#skills-with-files).

`skill.json` (stable schema — the same shape as the built-in
`MindStoneSkillDefinition`, plus provenance):

```json
{
  "id": "threat-triage",
  "label": "Threat Triage",
  "description": "Deterministic triage checklist for inbound threat reports",
  "whenToUse": ["triaging a new threat report"],
  "outputs": ["triage checklist"],
  "safetyNotes": ["never auto-block without approval"],
  "version": "0.1.0",
  "origin": "custom",
  "createdAt": "2026-07-02T00:00:00.000Z"
}
```

`SKILL.md` is the loadable prompt surface (`mindstone skill load <id>` prints it).

A skill with files also has a `files` list in `skill.json`, which MindStone
writes when it reads the files: each file's path, size and sha256, sorted by
path. Absent (or `[]`) means a text-only skill, exactly as before.

```json
"files": [
  { "path": "references/checklist.md", "size": 12034, "sha256": "<64 lowercase hex>" },
  { "path": "scripts/check_receipt.py", "size": 4410, "sha256": "..." }
]
```

## Skills with files

A skill can carry files: reference documents, scripts and small data files
(#403). They sit in the skill's `files/` folder, beside `skill.json`
and `SKILL.md`, and the agent reads them, read-only, in its sandbox at
`/skills/<id>/`. A text-only skill is unchanged.

**What the sandbox sees.** `/skills/<id>/` holds a copy of the skill's
`SKILL.md` and the contents of `files/`, one level up. So a `references/x.md`
that `SKILL.md` names is at `/skills/<id>/references/x.md`, and paths in a
skill's instructions are relative to `/skills/<id>/`. For that reason a file
named `SKILL.md` or `skill.json` at the top of `files/` is refused (in any
case); one in a subfolder is fine.

A change made on the Skills page or through the admin API reaches `/skills`
at once; a change made with the `mindstone` command line arrives within a few
seconds.

**The limits**, and why:

| Limit | Value | Why |
|---|---|---|
| Files | 200 | A references-and-scripts skill has tens. It keeps the manifest small, and `skill.json` is read for every skill on every turn. |
| One file | 2 MiB | Text, scripts and small data. Anything bigger belongs in an MCP service or a package index. |
| All files | 8 MiB | Fits one admin API request as base64. The gateway keeps two or three copies (draft, installed, the sandbox's). |
| Admin API request with files | 12 MiB | 8 MiB of files as base64 is about 10.7 MiB, plus the JSON around it. |
| Depth | 8 parts, the file name included | Real trees are two or three deep. It bounds the walk. |
| One part of a path | ASCII letters, digits and `_ . + -`; starts with a letter, digit or `_`; doesn't end in a dot; at most 100 bytes | No `.`, `..` or hidden files, no name that reads as an option (`-rf`), no spaces, backslashes or control characters, and no two names that look alike or differ only in Unicode form. |
| A whole path | at most 240 bytes, `/` between parts, no empty part | Stays well inside the system's path limit under `/skills/<id>/`. No leading or trailing `/`, no `//`. |
| Clashes | refused | Two paths that are the same once case is ignored (`A.md`, `a.md`): one would overwrite the other on a disk that ignores case. A path that is also a folder of another (`a` and `a/b`). |
| `SKILL.md` from `--from-dir` | 200,000 characters | It is read on every load. The admin API keeps its own limit (below). |

**What is refused.** Besides the limits, wherever MindStone reads a skill's
files from disk (the CLI's `--from-dir`, a draft's files at install, a
re-draft that keeps a skill's files, the sandbox's copy): a link of any kind
(a linked file, a linked folder, a `files/` folder that is a link), a hard link
(a file with another name elsewhere), and anything that isn't a regular file or
a folder (a FIFO, a socket, a device). The admin API receives file contents
only, so the gateway has no link to refuse in an upload; the Console refuses a
zip that stores a link, and can't see one in a chosen folder (see "From the
Console" below). What holds while the files are read: the
`files/` folder is opened without following a link; every folder below it is
held open from before it is listed until every file is read, and must be the
folder its parent's listing showed; every entry is looked at without following
it; and each file is read through one open handle, opened without following a
link, that must be the very file the listing showed, so the bytes checked are
the bytes installed. On Linux (the gateway's container), entries are named
through the open folder. On macOS, a source folder must be writable only by
you: the read refuses a folder another user can change, and a folder above it
that another user can change, judged by its real path, links resolved (a sticky
folder such as `/tmp` is fine). On every
platform the read ends by checking that each folder's path, the `files` folder's
included, still leads to the folder that was opened. The total size is checked
while reading, and folders are counted as they are found, so no more than the
limits is ever held. A `version` in `skill.json` is at most 64 letters, digits
and `. + -`. An install interrupted part-way (a crash) leaves a folder starting
with a dot in the skills directory; one untouched for a minute (no change and no
rename) is removed the next time skills are listed or installed. Installing a draft
reads its files again: a file changed, added, removed or swapped for a link
since the draft was built is refused (`invalid_files`), and the installed skill
is left as it was. An install writes the whole skill (files, `SKILL.md`,
`skill.json`) into a new folder beside the installed one and only then swaps it
in, so a failure part-way also leaves the installed skill as it was. One module (`packages/mindstone-core/src/skills/code.ts`)
holds every check on a skill's files, and every path that reads, keeps or
serves them calls it, never a copy of its rules: the CLI's `--from-dir`, the
admin API's upload, a draft's build, an install, the installed-skill writer,
the loader's manifest check, the sandbox's copy (the `/skills` mount source),
chat proposals and packs. `npm run smoke:skill-files` (F6) fails, naming the
path, when one of them stops calling it or a new path handles skill files
itself. It reads the code with the TypeScript parser and denies by default:
any path to a folder named `files` anywhere else in the packages, and any use
of `code.ts`'s folder name or readers, fails until it goes through `code.ts`
or gets an allow-list entry in the smoke with the reason; a renamed import of
any `code.ts` internal always fails. What it can't see: a folder name built at
run time (from pieces, the config or input) and code outside
`packages/*/src`.

**From the CLI.** `mindstone skill build --from-dir <folder> [--id X]
[--label ...] [--description ...] [--force]` drafts a skill from a folder, in
one of two layouts:

- MindStone's: `SKILL.md`, an optional `skill.json` (`label`, `description`,
  `goal`, `whenToUse`, `outputs`, `safetyNotes`, `version`), and a `files/`
  folder. Anything else at the top is refused ("put references under files/").
  A `files` list in your `skill.json` must match the files exactly, or the build
  is refused.
- Claude-style (no `files/` folder): `SKILL.md` with a YAML header, and
  everything beside it (`references/`, `scripts/`, `assets/`, `LICENSE.txt`)
  is the skill's files, at the same paths. The header's `name` is the id and
  its `description` the description (plain, quoted or `>`/`|` values; other
  keys are ignored); the label is the first `# Heading`, or the name. A hidden
  file such as `.DS_Store` is refused like any other: remove it first.

Flags win over `skill.json`, which wins over the header. The label, the
description, the other fields and `SKILL.md` get the same text checks as the
admin API: one-line label and description, and no control, hidden or direction
characters (`SKILL.md` up to 200,000 characters). The folder itself may be a
link (it is resolved once); below it the rules above apply, and `SKILL.md` and
`skill.json` must be regular files, not links. The build prints the file count and bytes,
and where to review them before install: `mindstone skill files <id> --draft`
lists each file's path, size and sha256, and the files are in the draft's
`files/` folder. `mindstone skill install <id>` then installs it (and prints the
count). `mindstone skill list --json` carries `fileCount` and `fileBytes`.

On the Docker stack the CLI runs in the gateway container, so copy the folder
in first:

```bash
docker compose cp ./my-skill gateway:/tmp/my-skill
docker compose exec gateway ./scripts/mindstone skill build --from-dir /tmp/my-skill
docker compose exec gateway ./scripts/mindstone skill install my-skill
```

`docker compose cp` keeps links as links, and the build refuses them. The
sandbox gets the files within about 3 seconds of a CLI install.

**From the admin API.** `POST /admin/skills/drafts` takes
`files: [{ "path": "...", "contentBase64": "...", "sha256": "..." }]`
(`sha256` optional; when given it must match). The base64 must be canonical
(it must decode and encode back to the same text). With `files`, the request
may be up to 12 MiB; without it, the admin API's 256 KB still applies. A draft
built from scratch without `files` over a skill that has them keeps them (the
Console's Edit sends every field from scratch); `files: []` removes them.
`instructions` stay at most 16,000 characters through the API, so a longer
`SKILL.md` comes in with `--from-dir` (up to 200,000). See [API_REFERENCE.md](../gateway/API_REFERENCE.md) for the
answers and error codes. `POST /admin/skills/<id>/install` answers with the
installed files' paths, sizes and sha256, as `mindstone skill install` prints
them.

**From the Console.** On the Skills page, an Admin uses **Upload a skill with
files**:

1. Choose the skill's folder, or a zip of it. Both layouts the CLI reads are
   read here: MindStone's (`SKILL.md`, an optional `skill.json`, a `files/`
   folder) and the Claude-style one (`SKILL.md` with a YAML header, and
   everything else beside it). A zip whose skill sits inside one folder is
   read from that folder; for a folder upload, the chosen folder's own name is
   taken off every path. A `version` in `skill.json` isn't carried: the gateway
   sets the draft's version as for an edit (a new id starts at `0.1.0`; over an
   installed skill, its next patch version; over a draft alone, that draft's
   version).
2. Review what the page read: the id, label and description (plain fields you
   can change), every file's path and size, and anything left out. Nothing is
   written until you choose **Create draft**.
3. Create the draft. The draft and an installed skill then show the gateway's
   own file list, with each file's path, size and sha256. Install checks the
   files against that list, so read it before you choose **Install**. If a
   draft or an installed skill already has that id, the page offers **Replace
   it with this upload**: it replaces the draft, or makes a new draft over the
   installed skill, which stays as it is until you install the draft (Install
   asks first).
4. Install. The skill list shows "N files, X bytes" for a skill with files.

*The rules are the gateway's.* The page checks the count and size limits,
plainly wrong paths and duplicates before it sends anything, so you get
feedback early. Those checks are not the rule: whatever they let through, the
gateway decides, and a file it refuses is shown with its path and the
gateway's reason, when you create the draft and when you install it. A request too large to send is
said so, and an install the gateway refuses for lack of the advanced-settings
permission shows the gateway's words.

*`SKILL.md` is at most 16,000 characters* through the admin API, and so from
the Console, as for `instructions` above. A longer one is refused, and the
message points to `mindstone skill build --from-dir` on the gateway host, which
takes up to 200,000.

*macOS metadata.* A top-level `__MACOSX/` folder in a zip, and `.DS_Store` at
any depth, are left out of the skill, and the review lists how many. Every
other hidden file or folder (a name starting with a dot) is refused with its
path: remove it and choose again.

*Links.* A skill's files are regular files and folders only.

- A zip that stores a link is refused.
- A browser can't tell a link from a file in a chosen folder, so a folder
  upload sends the contents of any file a link points to, as an ordinary file.
  Neither the page nor the gateway can see that it was a link. The page says
  so before the folder picker.
- So review the page's file list before you create the draft, and the
  gateway's file list before you install.
- The CLI refuses a link anywhere below the folder it reads (the folder
  itself may be a link; it is resolved once). The admin API takes file
  contents, not links, so the gateway can't tell whether a file a client sent
  was read through a link; a client that reads a folder must refuse links
  itself, as the CLI does. Install reads the draft's files
  again and refuses a link it finds there.

*Uninstall.* **Uninstall** on the Skills page deletes the installed skill and
its files, and on the Docker stack takes them out of the sandbox's `/skills`
before it answers; a draft of the same id is left alone. Its confirmation says
the files are deleted with it.

*Who can.* The Skills page is for an Admin only. Install needs the
advanced-settings permission, which the gateway checks itself; the button
stays disabled until you unlock advanced settings.

**Running scripts.** The files have no exec bit and `/skills` is read-only,
so the agent runs a script through its interpreter
(`python3 /skills/<id>/scripts/x.py`, `bash /skills/<id>/scripts/x.sh`,
`node ...`) and writes any output in its working folder. `skill_load` tells
it so.

**What the agent is told.** `skill_load` returns a skill with files with a
note at the very top, before its text, so the 40,000-character cut can never
remove it: where the files are (`/skills/<id>/`), how many, and their paths (up
to 30; past that, the top-level folders with counts). When the text is cut, the
cut line names the line of `SKILL.md` to read on from, and the agent pages the
rest with `read`. The note is given only on an owner's turn in sandbox mode
whose sandbox tools include `read` or `bash`, and only for the version the
sandbox has right now. On any other turn, or before the sandbox has a new
version, the note says the skill has files that only the sandbox has, so the
agent doesn't look for them. The full form of the prompt (no `skill_load`)
gets that same note. The sandbox tools themselves say that installed skills'
files are under `/skills`.

**Native installs.** With no sandbox service (the native gateway, or the
stack with `sandbox.enabled` off) the files are still checked and stored with
the skill, but nothing is copied for the agent, and `skill_load` says the files
aren't available. `mindstone doctor`'s `skills.files` check warns when an
installed skill has files and they can't reach the agent, and fails when the
gateway won't manage the folder it was given. Running your own sandbox
container is possible (set `MINDSTONE_SKILL_FILES_DIR` on the gateway to a
folder only it writes, and mount that folder read-only at `/skills` in the
sandbox) but it is not the supported setup.

**Chat proposals and packs.** An approved chat proposal can't replace a skill
that has files, with or without force (`409`, `skill_has_files`): the proposal
carries text only. Replace it from the Console's upload, the CLI or the admin API. Packs can't carry
skill files yet: a pack with a skill's `files/` folder, or a `files` list in a
packed `skill.json`, is refused, and so is a pack that would replace an
installed skill that has files. Defaults and built-in personas never replace an
installed skill.

**Limits that remain.**

- The Console and the admin API show a skill's file list (path, size and
  sha256, from `GET /admin/skills/<id>`), but not the files' contents. To read
  a file before installing, open the draft's folder on the gateway host.
- A folder upload on the Console sends the contents of any file a link points
  to, as an ordinary file, and neither the Console nor the gateway can tell it
  was a link. That is a stated limit, not a refusal: the page says so before
  the folder picker, and you review the page's file list before you create the
  draft and the gateway's file list before you install. A zip that stores a
  link is refused.
- **The rule until #396:** the `skill-files` volume is mounted only into the
  owner's sandbox, never into a User's sandbox or a second agent's. Today every
  owner turn in sandbox mode sees every enabled installed skill's files in
  `/skills`, whatever the active persona's skill list says. That is acceptable
  only because the sandbox is the owner's alone (see [SANDBOX.md](SANDBOX.md)).
  Per-agent sandboxes, where an agent sees only the skills it may use and a
  User's private skill never reaches another agent, come with #396.
- Packs can't carry files.
## Draft → install approval path

- `mindstone skill build --id X --label ... --description ... [--when ...]
  [--output ...] [--safety ...]` writes a **draft**. Drafts are visible in
  discovery but are not approved surfaces.
- `mindstone skill build --from-builtin integration-builder [--id my-copy]`
  seeds a draft from the built-in example (`origin: "builtin:integration-builder"`).
- `mindstone skill install <id>` validates the draft loads cleanly, promotes it
  to the installed area, and removes the draft. This is the named approval
  boundary — the same principle the Integration Builder skill itself teaches.
- Overwrites (draft over draft, install over installed) require `--force`.

## Uninstalling a skill

Uninstalling deletes the skill's installed folder, `<skills dir>/<id>`, its
files included. The skill is out of the owner's prompt from the next turn, and
the Skills list no longer shows it as installed. A skill with files also leaves
the sandbox's `/skills`: at once from the admin API, within about 3 seconds
from the CLI.

- Admin API: `DELETE /admin/skills/<id>`. It needs no advanced-settings
  permission (installing a skill does; taking one out of the prompt does
  not), and is audited as `skill_uninstalled` with the skill's id.
- CLI, on the gateway host: `mindstone skill uninstall <id> [--json]`.

What it leaves alone: drafts (a draft of the same id included), every other
skill, and the built-ins. A built-in that was installed is still listed as a
built-in afterwards.

The installed files are deleted, not kept anywhere. To install the skill
again, install a draft of it: one that is already there, or a new one (for a
built-in, `skill build --from-builtin <id>` or the Console's Skills page). A
custom skill with no draft has to be written again, so copy its text first if
you may want it back (`mindstone skill load <id>`, or `GET /admin/skills/<id>`).
A skill's files aren't served by any API, so keep the folder or zip you uploaded.

Uninstalling a skill that is not installed is refused: `404` from the API
(`not_found`), an error from the CLI. A skill folder that is a link is never
removed (`409`, `unsafe_path`): remove the link on the host. A folder the list
shows as installed with an error (a skill that doesn't load) can be
uninstalled like any other when its name is a skill id (lowercase letters,
digits and hyphens; up to 64 characters for the API). A folder under any other
name is not a skill id: remove it on the host. When some files can't be
removed (`500`, `uninstall_failed`), others may already be gone: the skill can
be out of the prompt and listed as installed with an error. List again, fix
the folder on the host, and uninstall again.

**Personas that list the skill.** A persona's `skills.json` is not changed.
While that persona is active, the missing skill is skipped and its other
listed skills load as before; if none of its listed skills is installed, the
prompt says the persona has no installed skills. The turn's transcript entry
records the skipped id (`personaComponents.skillsMissing`), and
`mindstone skill status` shows the reference as `missing` (or as `builtin`
or `draft`, if the id is a built-in's or a draft of it exists; neither is in
the prompt). Saving that persona's skill list again through the
admin API with the uninstalled skill still in it is refused (`422`,
`unknown_component`): take the skill off the list, or install it again.

## Disabling a skill

Disabling switches an installed skill off without removing it (#287). It
stays installed and listed (`disabled: true` in `GET /admin/skills`, "Disabled"
on the Console's Skills page), and from the next turn it is out of every path
to the agent: the owner's prompt, the active persona's skill list, any workflow
step's skill list, and the ids the agent may name when it proposes a persona.
The prompt lists disabled skills under "Available to turn on" (by id only with `skills.listAvailable`
false), so the agent can say a skill is disabled, and what it does, when the owner asks for it. Only installed
skills can be disabled; every built-in is installed on a new install.

- Admin API: `POST /admin/skills/<id>/disable` needs no advanced-settings
  permission (it only takes a skill out of the prompt, as uninstalling does).
  `POST /admin/skills/<id>/enable` puts it back and needs the permission, as
  installing does. Both are audited (`skill_disabled`, `skill_enabled`). Enable
  also takes a skill off the off-by-default list (#462), so it turns on a
  built-in a new install left off.
- The list is `<skills dir>/disabled.json` (`{"disabled": [ids]}`, with `"offByDefault": [ids]` beside it, #462), outside the
  config, so a config patch can't change it. If it can't be read, isn't that
  JSON, or is a link, every installed skill is left out of the prompt until it
  is fixed or removed (fail closed); `mindstone doctor` warns about it.
- Uninstalling a disabled skill takes it off the list; a fresh install of that
  id starts enabled. Replacing a disabled skill with a new version keeps it
  disabled until an admin enables it.
- A skill that is off by default keeps its files in the sandbox's `/skills` (a persona or workflow that lists it
  brings it on), so with shell tools on they can be read while `skill_load` refuses it. No built-in ships files
  today, and only built-ins are off by default, so nothing is exposed; a built-in with files would need this settled.
- A disabled skill's files leave the sandbox's `/skills`, and come back when it
  is enabled (at once from the admin API).

**Personas and workflows that list it** keep their lists and say so: the
turn's transcript entry records `personaComponents.skillsDisabled` with a note,
`GET /admin/personas/<id>` and `GET /admin/workflows/<id>` carry
`disabledSkills`, `mindstone skill status` shows the reference as `disabled`,
and `mindstone skill list` marks it. Saving a persona or workflow that lists a
disabled skill is allowed (it is installed).

## Discovery / status

- `mindstone skill list [--json]` — built-ins + installed + drafts; broken
  artifacts surface their parse/validation error instead of vanishing.
- `mindstone skill status [--json]` — counts by source, broken artifacts, and
  the active persona's `skills.json` references resolved against the catalog
  (`installed` / `builtin` / `draft` / `missing` / `disabled`).
- `mindstone skill load <id> [--json]` — resolution order: installed → draft →
  built-in (an installed artifact shadows a draft of the same id).
- `mindstone skill files <id> [--draft] [--json]`: a skill's files, the path,
  size and sha256 of each.
- `mindstone doctor` includes a `skills.catalog` check and, once a skill is
  installed, `skills.promptBudget` and `skills.loadOnDemand`; once a skill with
  files is installed, `skills.files`; `mindstone status` reports skill counts.

Persona packages reference skills by id in `skills.json`
([PERSONAS.md](PERSONAS.md)). While a persona is active, only its listed
installed skills go into the owner's prompt; with none listed, all of them do
(#125). A workflow route step's `skills` narrow that set
([WORKFLOWS.md](WORKFLOWS.md)).

## Claim status

The built-in QA skill and the prompt budget check: `npm run smoke:qa-skill`
(no model is run; what the agent does with the skill is not tested there).

Skills on demand: `npm run smoke:skill-load` (the catalog, `skill_load`'s set,
refusals, a skill disabled during a turn, the caps, and a running gateway with
a scripted stub model: the catalog in the prompt without any skill's text, the
loaded text reaching the model, a refusal, and no tool with
`routing.pi.noExtensions`). Whether a real model loads the right skill is the
tool-use eval's `skill-*` cases (`npm run eval:tool-use`).

Uninstall: `npm run smoke:skill-uninstall` (the admin API on a running
gateway, with the prompt the mock provider receives) and `npm run smoke:skill`
(the CLI). No model is run.

Disable and enable: `npm run smoke:skill-disable` (the admin API on a running
gateway, with the prompt the mock provider receives, a persona, a workflow step,
the Pi adapter's prompt section and the persona catalog). No model is run.

Skills with files: `npm run smoke:skill-files` (no Docker: the CLI's
`--from-dir` in both layouts, install and uninstall, every refusal, the
sandbox's copy, the admin API on a running gateway, and `skill_load`'s note and
cut line), `npm run smoke:skill-files-mutation` (each guard broken in turn; the
smoke must fail on the check named for it), and `npm run smoke:sandbox` (needs
Docker with Compose: the read-only mount, reading and running the files from the
agent's tools, and every write refused). No model is run.

Implemented + smoke-tested (`npm run smoke:skill`, 2026-07-02): artifact schema
round-trip, draft/install approval path with refusal-without---force, built-in
seeding, discovery/status including broken-artifact surfacing, persona skill
ref resolution, and generate+load of a local skill via the CLI. No
live-provider claims.
