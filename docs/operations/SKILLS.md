# Skill Builder (v1)

Skills are reusable capability surfaces: a stable JSON definition plus a
`SKILL.md` prompt document. Issue #13 adds on-disk skill artifacts with an
explicit draft → install approval path. The existing **Integration Builder**
(`mindstone skill integration-builder`) is the first built-in example and the
template the artifact schema generalizes.

## Built-in skills

Two skills ship with MindStone. Neither is in the agent's prompt until an admin
makes a draft from it and installs it (installing needs advanced settings turned
on): on the Console's Skills page (build one from a built-in skill), or `mindstone skill build --from-builtin <id>` then
`mindstone skill install <id>`.

| Id | What it is for | Size in the prompt |
| --- | --- | --- |
| `integration-builder` | Briefs and checklists for APIs, webhooks, channel adapters and tools. | about 2,900 characters |
| `qa` | Independent, refute-first review of any work before it goes to someone: when review is required, verdicts and severities, how to tell whether a check can be trusted, the review loop, the briefs to hand a reviewer, and the receipt. | about 9,300 characters |

**What the QA skill tells the agent.** For work it did not write, to review it:
findings ranked by severity with evidence, a verdict for each claim checked,
and what it did not check. For its own work, to say that its check is a
self-check and not an independent review, and to write the brief for another
person, another agent or a fresh conversation with no memory of this one.
Nothing in the skill starts that reviewer: the owner takes the brief to one.
These are instructions to the model, not something the gateway enforces. Its
`SKILL.md` is kept to 8,000 characters so it loads in full beside other skills.

`qa` and `integration-builder` are built-in ids. A custom skill already
installed under one of them stays as it is and shadows the built-in;
`skill build --from-builtin` then needs `--force`. A persona proposal can't
bring a new skill under a built-in's id.

## The prompt budget

Installed skills share 24,000 characters of the owner's prompt. They load in
order of id; one that no longer fits is listed by id, label and description
only, and the agent is told its instructions are not loaded. Nothing is cut
part-way. Two places say when that happens: the Console's Skills page marks the
skill "Installed, but over the prompt budget: the agent sees only its name and
description" (it shows the same line for a skill the active persona's list
leaves out), and `mindstone doctor` has a `skills.promptBudget` check, present
once a skill is installed, that warns and names the skills left out (it passes
with the count and the characters used otherwise). Both measure what a turn
loads: with an active persona that has its own skill list, only that list. To make room, remove
or shorten a skill, or give a persona its own skill list: a persona with one
loads only those.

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

## Discovery / status

- `mindstone skill list [--json]` — built-ins + installed + drafts; broken
  artifacts surface their parse/validation error instead of vanishing.
- `mindstone skill status [--json]` — counts by source, broken artifacts, and
  the active persona's `skills.json` references resolved against the catalog
  (`installed` / `builtin` / `draft` / `missing`).
- `mindstone skill load <id> [--json]` — resolution order: installed → draft →
  built-in (an installed artifact shadows a draft of the same id).
- `mindstone doctor` includes a `skills.catalog` check and, once a skill is
  installed, `skills.promptBudget`; `mindstone status` reports skill counts.

Persona packages reference skills by id in `skills.json`
([PERSONAS.md](PERSONAS.md)). While a persona is active, only its listed
installed skills go into the owner's prompt; with none listed, all of them do
(#125). A workflow route step's `skills` narrow that set
([WORKFLOWS.md](WORKFLOWS.md)).

## Claim status

The built-in QA skill and the prompt budget check: `npm run smoke:qa-skill`
(no model is run; what the agent does with the skill is not tested there).

Implemented + smoke-tested (`npm run smoke:skill`, 2026-07-02): artifact schema
round-trip, draft/install approval path with refusal-without---force, built-in
seeding, discovery/status including broken-artifact surfacing, persona skill
ref resolution, and generate+load of a local skill via the CLI. No
live-provider claims.
