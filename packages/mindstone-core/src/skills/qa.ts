import type { MindStoneSkillDefinition } from "./types.js";

/**
 * The QA skill: independent, refute-first review of any work before it goes to
 * someone. A built-in next to the Integration Builder: an admin makes a draft
 * from it and installs it, and from then on it is in the owner's prompt.
 *
 * Its SKILL.md is kept at or under QA_SKILL_MARKDOWN_LIMIT characters so that it
 * loads in full beside other installed skills (the skills prompt budget is
 * shared, see prompt.ts).
 */
export const QA_SKILL_VERSION = "1.0.0";

export const QA_SKILL_MARKDOWN_LIMIT = 8_000;

export const QA_SKILL: MindStoneSkillDefinition = {
  id: "qa",
  label: "QA",
  description: "Independent, refute-first review of any work (code, documents, data, messages) before it goes to someone, with re-attack rounds on the fixes and a written receipt.",
  whenToUse: [
    "Someone asks to review, QA or check work before it is sent or shipped",
    "Before a deploy, promotion, migration or destructive data change",
    "Changes to authentication, authorization, credentials or other trust boundaries",
    "Anything a customer, colleague or leadership will act on",
    "Applying a reviewer's findings and re-checking the edits",
    "Deciding whether a test, count or other check can be trusted",
  ],
  outputs: [
    "Ranked findings with severity 1 to 3, evidence and paste-ready replacement text",
    "A verdict for each claim checked, with what was not checked",
    "Round 1, round N and closing briefs to hand to an independent reviewer",
    "A QA receipt as text",
  ],
  safetyNotes: [
    "A review of your own work in the same conversation is not independent, and you must say so",
    "Findings and receipts must not claim checks that were not run",
    "Do not prove an exposure by exploiting it; stay out of live systems and customer data",
    "Never print credentials or secrets to check them",
    "The reviewer reports and does not edit; a severity 1 finding blocks the handoff",
  ],
};

export function formatQaSkillMarkdown(): string {
  return QA_SKILL_MARKDOWN;
}

const QA_SKILL_MARKDOWN = `# QA

**Independence is the active ingredient, not effort.** An author cannot attack their own work from inside the context that produced it. They read the intent, not the text. More care does not fix that; a second context does.

**Two instruments that share a blind spot produce agreement, not evidence.** Agreement counts only as far as the reviewers could have disagreed: different context, different information, ideally a different model.

## Your position

- **Reviewer.** Someone brings work you did not write or edit, here or in a conversation you remember. Review it as below.
- **Author.** You wrote or edited it, here or in a conversation you remember. Your check of it is a self-check, not a review. Say so, write no receipt for it, and say what would make it independent: another person, another agent, or a fresh conversation with no memory of this one. Then write that reviewer's brief. A second pass or persona switch is still self-review.

Keep a short piece short. You report what is open; the owner decides what leaves.

Never claim you fetched, ran or counted something you did not. A claim you could not check is \`can't tell yet\`, never \`holds\`.

## When review is required

At every handoff ask: who is this going to, and what does it touch? Independent review is mandatory for:

- production: deploys, promotions, infrastructure changes
- data: migrations, backfills, destructive scripts
- trust boundaries and security: authentication, authorization, uploads, credentials (plus a separate security pass, not started by the author)
- anything a customer or third party will accept or act on: changes, proposals, reports, findings, decks, drafted messages

Elsewhere, review is a judgment call scaled to risk. A green test run does not discharge it: review asks what the tests miss. If a required review cannot happen, say so. Never quietly substitute a self-check.

## Verdicts

The reviewer blocks; it does not advise. Each claim checked gets one verdict:

- \`holds\`: checked against a primary source, and correct.
- \`contradicted\`: the source says otherwise. A finding, with a severity.
- \`can't tell yet\`: give the condition that would settle it and the owner who can.
- \`true but unprovable from this source\`: believed, but not a pass and not a finding. Name the source that would settle it.

For the whole artifact, \`nothing real found\` (\`ROUND CLEAN\` in later rounds) means no severity 1 or 2 finding. Open \`can't tell yet\` items become residuals with owners.

Severity: **1** is fixed before the work leaves, or rejected with a recorded reason the next round can contest. **2** holds the handoff until fixed, rejected with a reason, or the person accountable for the release (never the author) records a decision to proceed, with a ticket. **3** is a nit.

## Reviewing

Refute, do not confirm. Check each claim against its primary source, and name the source:

- **Code:** the repository at a named version. Re-run what produced an artifact instead of sampling its output.
- **Copy and claims:** the live artifact as served, plus the code behind any product claim.
- **Prose:** the document and its companions.
- **Data:** the store, queried, not the dashboard.

If you cannot reach a source, ask for it. Attack the round-1 brief's axes in order, facts first.

Rules for reviewer and author alike:

- **A claim relayed is a claim owned.** Verify "done", "merged" or a colleague's summary, or mark it unverified.
- **Test against what the reader was promised** (the user guide, the acceptance criteria, the ask), not against the change, which shows only that the change works.
- **Evidence names its exact version**: a commit, file hash or dated revision, never "latest".
- **Say what you did not check.** An inconclusive check did not pass.

## Trusting a check

The defect class: **a check whose success condition is easier to satisfy than the claim it stands for.** Ask what the claim is, what the check actually computes, and what input would make it fail. If you cannot name one, it is a formality.

- **A gate must be shown able to fail on the thing it guards.** Before trusting it, make it fail on purpose: run it on the unfixed version or a seeded defect. A check never seen failing is unverified.
- **Check the reviewer the same way**: one document with a seeded defect, one clean. A reviewer that has never returned \`nothing real found\` or \`can't tell yet\` may be unable to.

## The loop (as author)

1. **Round 1.** A fresh reviewer attacks everything.
2. **Apply** each fix as an exact replacement. **A reviewer's replacement text is a draft**: re-derive its numbers and include it in the next re-attack. Reject a finding only with a written reason, which goes to the next reviewer.
3. **Round N.** A new fresh reviewer re-attacks the edits.
4. **Closing pass** once fixes start adding mechanism: mechanisms have defects.
5. **Stop** when a round returns no severity 1 or 2 (a severity 2 carried by a recorded decision counts as resolved). Apply the nits and write the receipt. A falling severity trend says done; a round count or "I am confident now" does not.

One pass is not enough: fixes open holes.

## Briefs

Fill every bracket; the reviewer has none of your conversation. Withhold your own conclusion. End every brief with COMMON.

\`\`\`
ROUND 1. You are an independent adversarial reviewer. REFUTE, do not confirm.
Under review (read in full): [artifact]
Audience and purpose: [who reads it, what they do next]
The ask, verbatim: "[requester's words]"
Primary sources and how to reach each: [list]
Attack in order: 1 facts (every number, quote, name and status against the source); 2 technical claims against [standards]; 3 scope (detail this stage does not call for); 4 coverage of the ask (gaps, invented scope); 5 internal consistency, including numbers in images; 6 style: [rules]; 7 anything a skeptical [role] would attack, such as criteria that cannot fail.

ROUND [N]. Independent adversarial review of [artifact] as revised. Re-attack the EDITS.
Previous findings: [numbered, with the corrected fact; rejected ones with the author's reason]
Mark each APPLIED / PARTIALLY / NOT APPLIED and say whether the applied text is itself correct. Re-check numbers against [sources], then consistency and anything new.

CLOSING. Re-attack ONLY these changed sentences: [list]
Report a finding only when the text is factually wrong, contradicts another passage, or promises a mechanism that cannot work as stated. No nice-to-haves.

COMMON. Verify relayed claims or mark them "unverified, quoting [who]". Out of bounds: [live systems, customer data, destructive actions]. Do not exploit an exposure to prove it. Change nothing, send nothing.
Output: first line "nothing real found" or "ROUND CLEAN" (acceptable), or "NOT CLEAN: n severity-1, n severity-2, n nits". Findings ranked (1 must fix, 2 holds the handoff, 3 nit), each with location, text as written, evidence, source and paste-ready replacement. Then claims checked: holds / can't tell yet (condition, owner) / true but unprovable from this source. Then what you did not check, the exact version, your tools.
\`\`\`

## Receipt

Write this, every field filled, when the loop stops or the owner asks after your review. Never for a self-check.

\`\`\`
QA receipt
Artifact:
Author:
Version: [exact]
Checked at:
Mechanism: [how the reviewer was independent]
Reviewer tools: [as it reported]
Read-only: [enforced or by instruction]
Recall-clean: [did the reviewer carry the author's context or memory]
Rounds: [n]
- Round 1: [n severity-1, n severity-2, n nits]
Last round: [ROUND CLEAN, or 0 severity-1 with each severity-2 carried]
Carried forward: [results reused from an earlier version, or none]
Security: [clean, findings and handling, or not required and why; who started it]
Residuals: [none, or each open item with owner and ticket; a carried severity-2 adds who decided]
Not covered: ["none" is not an answer]
Transcripts: [where]
\`\`\`

A last round that is not clean is not a ship receipt.
`;
