# Skill Builder (v1)

Skills are reusable capability surfaces: a stable JSON definition plus a
`SKILL.md` prompt document. Issue #13 adds on-disk skill artifacts with an
explicit draft → install approval path. The existing **Integration Builder**
(`mindstone skill integration-builder`) is the first built-in example and the
template the artifact schema generalizes.

## Built-in skills

Two skills ship with MindStone. **`qa` is installed by default** (#342 item 4); see
"Default skills" below. `integration-builder`
is in the agent's prompt only after an admin makes a draft from it and installs it
(installing needs advanced settings turned on): on the Console's Skills page (build one
from a built-in skill), or `mindstone skill build --from-builtin <id>` then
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
  skills aren't counted, so enabling one later can still go over.
- **A config file that doesn't load** installs nothing; the next start tries again.
- **Who gets it:** like any installed skill, every turn that gets skills, which includes
  the turns of channel senders allowed tools, not only the owner's own.
- **Editing it:** it is installed, so building a draft from the built-in `qa` is refused
  (`409`, "already installed") without force: `skill build --from-builtin qa --force`,
  or uninstall it first.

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
  installed, `skills.promptBudget`; `mindstone status` reports skill counts.

Persona packages reference skills by id in `skills.json`
([PERSONAS.md](PERSONAS.md)). While a persona is active, only its listed
installed skills go into the owner's prompt; with none listed, all of them do
(#125). A workflow route step's `skills` narrow that set
([WORKFLOWS.md](WORKFLOWS.md)).

## Claim status

The built-in QA skill and the prompt budget check: `npm run smoke:qa-skill`
(no model is run; what the agent does with the skill is not tested there).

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
