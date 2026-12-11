# Skill Builder (v1)

Skills are reusable capability surfaces: a stable JSON definition plus a
`SKILL.md` prompt document. Issue #13 adds on-disk skill artifacts with an
explicit draft → install approval path. The existing **Integration Builder**
(`mindstone skill integration-builder`) is the first built-in example and the
template the artifact schema generalizes.

## Built-in skills

Fifteen skills ship with MindStone. **`qa` is installed by default** (#342 item 4); see
"Default skills" below. The built-in personas' skills are installed with the persona the first time the gateway
adds it (docs/operations/PERSONAS.md, "Built-in personas"). Any other built-in
is in the agent's prompt only after an admin makes a draft from it and installs it
(installing needs advanced settings turned on): on the Console's Skills page (build one
from a built-in skill), or `mindstone skill build --from-builtin <id>` then
`mindstone skill install <id>`.

| Id | What it is for | Full text | Catalog line |
| --- | --- | --- | --- |
| `integration-builder` | Briefs and checklists for APIs, webhooks, channel adapters and tools. | about 2,900 characters | about 430 characters |
| `qa` | Independent, refute-first review of any work before it goes to someone: when review is required, verdicts and severities, how to tell whether a check can be trusted, the review loop, the briefs to hand a reviewer, and the receipt. | about 9,300 characters | about 520 characters |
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

Every built-in's id is reserved: `qa`, `integration-builder` and the thirteen above. A custom skill already
installed under one of them stays as it is and shadows the built-in;
`skill build --from-builtin` then needs `--force`. A persona proposal can't
bring a new skill under a built-in's id.

## Default skills

The gateway installs the built-in `qa` skill the first time it starts on an install, once,
and remembers that in `<skills dir>/defaults-seeded.json`. It needs no advanced-settings
permission, and the admin audit log records it as `skill_installed` by user `system`.

- **Uninstalling or disabling it afterwards sticks**: a restart doesn't bring it back.
  On an install from before this file existed, an uninstall the admin audit log records
  counts too. Deleting `defaults-seeded.json` (with no such audit entry) installs it again
  at the next start.
- **A skill already installed under the id `qa`** (a custom one) is never replaced.
- **It never pushes another skill out of the prompt budget.** If installing it would
  leave an installed skill over the budget (or skills are over it already), the gateway
  skips it, logs a warning, and tries again at each start until there is room. Disabled
  skills aren't counted, so enabling one later can still go over. The budget is measured
  in the form the install's turns use at that start: with skills on demand, `qa` takes
  its catalog line (about 520 characters), not its full text. Turning skills on demand
  off later can leave a skill over the budget; `mindstone doctor` says so.
- **A config file that doesn't load** installs nothing; the next start tries again.
- **Who gets it:** like any installed skill, every turn that gets skills, which includes
  the turns of channel senders allowed tools, not only the owner's own.
- **Editing it:** it is installed, so building a draft from the built-in `qa` is refused
  (`409`, "already installed") without force: `skill build --from-builtin qa --force`,
  or uninstall it first.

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
  is cut, with a line that says so.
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
`skill_load`, so none of them gets the catalog.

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

## Artifact layout

```text
<dataDir>/skills/<id>/skill.json + SKILL.md          # installed (approved)
<dataDir>/skills/drafts/<id>/skill.json + SKILL.md   # drafts awaiting approval
```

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

Uninstalling deletes the skill's installed folder, `<skills dir>/<id>`. The
skill is out of the owner's prompt from the next turn, and the Skills list no
longer shows it as installed.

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
The prompt names disabled skills by id only, so the agent can say a skill is
disabled when the owner asks for it. Built-in skills reach the prompt only
once installed, so only installed skills can be disabled.

- Admin API: `POST /admin/skills/<id>/disable` needs no advanced-settings
  permission (it only takes a skill out of the prompt, as uninstalling does).
  `POST /admin/skills/<id>/enable` puts it back and needs the permission, as
  installing does. Both are audited (`skill_disabled`, `skill_enabled`).
- The list is `<skills dir>/disabled.json` (`{"disabled": [ids]}`), outside the
  config, so a config patch can't change it. If it can't be read, isn't that
  JSON, or is a link, every installed skill is left out of the prompt until it
  is fixed or removed (fail closed); `mindstone doctor` warns about it.
- Uninstalling a disabled skill takes it off the list; a fresh install of that
  id starts enabled. Replacing a disabled skill with a new version keeps it
  disabled until an admin enables it.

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
- `mindstone doctor` includes a `skills.catalog` check and, once a skill is
  installed, `skills.promptBudget` and `skills.loadOnDemand`; `mindstone status`
  reports skill counts.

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

Implemented + smoke-tested (`npm run smoke:skill`, 2026-07-02): artifact schema
round-trip, draft/install approval path with refusal-without---force, built-in
seeding, discovery/status including broken-artifact surfacing, persona skill
ref resolution, and generate+load of a local skill via the CLI. No
live-provider claims.
