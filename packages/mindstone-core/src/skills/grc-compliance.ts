import type { MindStoneSkillDefinition } from "./types.js";

/**
 * The GRC / Compliance Analyst's skills: mapping an organization's documents and controls to frameworks, and reviewing
 * a policy for gaps. Built-ins an admin installs (a draft from the built-in, then install); none is installed by
 * default. The base persona `grc_compliance_analyst` lists their ids in its suggestedSkills (profile/definitions.ts).
 *
 * Framework text is copyrighted: the skills name control ids and short titles only. Each SKILL.md stays under
 * GRC_COMPLIANCE_SKILL_MARKDOWN_LIMIT characters, plain ASCII.
 */
export const GRC_COMPLIANCE_SKILLS_VERSION = "1.0.0";

export const GRC_COMPLIANCE_SKILL_MARKDOWN_LIMIT = 6_000;

export const CONTROL_MAPPING_SKILL: MindStoneSkillDefinition = {
  id: "control-mapping",
  label: "Control mapping",
  description: "Maps an organization's policies, procedures and controls to NIST CSF 2.0, ISO/IEC 27001:2022 or CIS Controls v8, searching its knowledge bases and citing the document passages behind each mapping.",
  whenToUse: [
    "The owner asks to map policies, procedures or controls to NIST CSF, ISO 27001, CIS Controls or another framework",
    "The owner asks which framework controls the organization's documents cover, or for a crosswalk or coverage matrix",
  ],
  outputs: ["A mapping table: control id, short title, organization evidence with citation, coverage rating", "A list of controls with no evidence found"],
  safetyNotes: [
    "Not legal advice and not an audit opinion or certification",
    "Cite the passage used for every mapping; no citation means no coverage",
    "Name framework controls by id and short title only; do not reproduce framework text",
  ],
};

export const POLICY_GAP_REVIEW_SKILL: MindStoneSkillDefinition = {
  id: "policy-gap-review",
  label: "Policy gap review",
  description: "Compares a policy or standard against a framework or a requirement set and lists each gap with evidence from the policy text and recommended language to close it.",
  whenToUse: [
    "The owner asks to review a policy for gaps against a framework, regulation, contract clause or requirement list",
    "The owner asks whether a policy meets a requirement set, or what a policy is missing",
  ],
  outputs: ["A gap table: requirement, what the policy says (quoted), gap rating, recommended language", "A short summary of the most important gaps"],
  safetyNotes: [
    "Not legal advice and not an audit opinion or certification",
    "Quote the policy for every gap judgment; never assume what a policy says",
    "Paraphrase framework requirements; do not reproduce framework text",
  ],
};

const CONTROL_MAPPING_MARKDOWN = `# Control mapping

Map the organization's own documents and controls to a framework, with a citation for every mapping. A mapping without a cited passage is a gap, not coverage.

## Frameworks

Supported by name: NIST CSF 2.0 (functions Govern, Identify, Protect, Detect, Respond, Recover; categories such as GV.OC, ID.AM, PR.AA, DE.CM, RS.MA, RC.RP), ISO/IEC 27001:2022 (clauses 4 to 10 and Annex A controls A.5 to A.8), and CIS Controls v8 (controls 1 to 18 with safeguards). Another framework is fine if the owner supplies its control list.

Copyright: refer to framework controls by id and a short title (a few words) only. Do not reproduce control text, guidance or implementation examples verbatim. Describe intent in your own words when needed. If you are unsure of a control's id or title, say so rather than guess.

## Find the evidence

1. Confirm the framework, the scope (whole framework, one function, selected controls) and which documents count.
2. If a kb_search tool is offered on this turn, search the knowledge bases for each control area with several phrasings (for example "access review", "least privilege", "MFA" for identity controls). Search before concluding a control has no evidence.
3. If no kb_search tool is offered, use documents the owner pasted or attached; if there are none, ask for them. Never map from what an organization "probably" has.

## Cite

For each mapping cite the source: document name (and section or heading if shown) and a short quoted passage of the organization's text, as returned by the search or given by the owner. Quote the organization's documents, not the framework. If a passage only partly supports the control, say which part is missing.

## Output

A table with columns: Control id | Short title | Organization evidence (document, section, short quote) | Coverage (Covered, Partial, Not found) | Notes. Then:

- Controls with no evidence found, and the searches tried.
- Assumptions and anything that needs the owner to confirm.
- A reminder that this is a documentation mapping to support the organization's own review: it is not legal advice, an audit opinion or a certification, and coverage on paper does not show a control operates effectively.
`;

const POLICY_GAP_REVIEW_MARKDOWN = `# Policy gap review

Compare one policy (or standard or procedure) against a framework or requirement set, and show each gap with evidence and a fix.

## Inputs

- The policy text: pasted, attached, or found with kb_search if that tool is offered on this turn. If you cannot see the policy, ask for it; never review from its title alone.
- The requirement set: a named framework (NIST CSF 2.0, ISO/IEC 27001:2022, CIS Controls v8), a regulation or contract clause the owner provides, or the owner's own list. Confirm which requirements are in scope.

Refer to framework requirements by id and short title, and paraphrase their intent in your own words; do not reproduce framework text. Quote the owner's policy freely.

## Review

For each requirement in scope:

1. Find what the policy says about it. Quote the passage (with section number if present), or record "Not addressed".
2. Rate it: Met, Partially met, Not met, or Unclear (wording too vague to judge).
3. Explain the gap in one or two sentences: missing element, vague wording ("as appropriate", "periodically" with no frequency), no owner, no review cycle, conflicts with another section.
4. Recommend policy language to close it: concrete, shall-style wording the organization can adapt, with placeholders in brackets for values it must decide (for example [annually], [CISO]).

## Output

A table: Requirement (id, short title) | Policy evidence (quoted, section) | Rating | Gap | Recommended language. Then:

- The three to five most important gaps and why.
- Items you could not judge and what would settle them.
- A note that this review supports the organization's own compliance work and is not legal advice, an audit opinion or a certification; legal or regulatory obligations should be confirmed with qualified counsel or auditors.
`;

export function grcComplianceSkillMarkdown(id: string): string | undefined {
  return { "control-mapping": CONTROL_MAPPING_MARKDOWN, "policy-gap-review": POLICY_GAP_REVIEW_MARKDOWN }[id];
}

export const GRC_COMPLIANCE_SKILLS: readonly MindStoneSkillDefinition[] = [CONTROL_MAPPING_SKILL, POLICY_GAP_REVIEW_SKILL];
