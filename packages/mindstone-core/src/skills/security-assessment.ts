import type { MindStoneSkillDefinition } from "./types.js";

/**
 * The Security Assessment Analyst's skills: scoping an assessment, writing up findings, and summarizing them for
 * leadership. Built-ins an admin installs (a draft from the built-in, then install); none is installed by default.
 * The base persona `security_assessment_analyst` lists their ids in its suggestedSkills (profile/definitions.ts).
 *
 * Each SKILL.md stays under SECURITY_ASSESSMENT_SKILL_MARKDOWN_LIMIT characters, plain ASCII.
 */
export const SECURITY_ASSESSMENT_SKILLS_VERSION = "1.0.0";

export const SECURITY_ASSESSMENT_SKILL_MARKDOWN_LIMIT = 6_000;

export const ASSESSMENT_PLAN_SKILL: MindStoneSkillDefinition = {
  id: "assessment-plan",
  label: "Security assessment plan",
  description: "Scopes a security assessment, penetration test or security review as a step-by-step plan: assets in scope, methods, rules of engagement, authorization, schedule and deliverables.",
  whenToUse: [
    "The owner asks to plan, scope or kick off a security assessment, penetration test, vulnerability assessment or security review",
    "The owner needs rules of engagement, a test plan or a scoping questionnaire for an assessment",
  ],
  outputs: ["A todo plan of assessment phases", "A scope and rules-of-engagement summary with open questions"],
  safetyNotes: [
    "Plan only testing the owner says is authorized in writing; mark authorization as an open item until it is",
    "No exploit code or step-by-step attack instructions in the plan",
  ],
};

export const FINDINGS_WRITEUP_SKILL: MindStoneSkillDefinition = {
  id: "findings-writeup",
  label: "Security findings write-up",
  description: "Writes security assessment findings from the evidence given: each finding with evidence, a severity and its rationale (CVSS-style factors, never a score without inputs), impact and remediation.",
  whenToUse: [
    "The owner asks to write up, document or rate security findings or vulnerabilities from a scan, test or review",
    "The owner gives scanner output, test notes or screenshots and wants report-ready findings",
  ],
  outputs: ["One finding block per issue: title, affected asset, evidence, severity with rationale, impact, remediation, references"],
  safetyNotes: [
    "Assert only what the evidence shows; anything else is marked unverified",
    "No numeric CVSS score unless every base metric is known from the evidence or the owner",
    "Redact credentials, tokens and personal data found in evidence",
  ],
};

export const EXEC_SUMMARY_SKILL: MindStoneSkillDefinition = {
  id: "exec-summary",
  label: "Security executive summary",
  description: "Turns security assessment findings into a leadership summary: overall posture, risk themes, business impact and prioritized next steps, optionally as a slide deck outline (built with the decks tool when installed).",
  whenToUse: [
    "The owner asks for an executive summary, leadership brief or board update on security assessment results",
    "The owner wants findings turned into a deck or slides for management",
  ],
  outputs: ["A one-page executive summary", "A slide-by-slide deck outline, or a deck from the decks tool when it is offered"],
  safetyNotes: [
    "Every statement traces to a finding; no new findings, scores or numbers",
    "Say plainly when no deck tool is available instead of claiming a file was made",
  ],
};

const ASSESSMENT_PLAN_MARKDOWN = `# Security assessment plan

Scope an assessment before anyone tests anything. The plan is the agreement on what may be touched, how, when, and what comes out.

## Authorization first

Only plan testing the owner states is authorized by someone who owns the systems. If authorization is not confirmed in writing, the first todo item is "Get written authorization (signed rules of engagement)" and every testing phase depends on it. Never plan testing of third-party systems (cloud provider infrastructure, SaaS, a vendor's network) without that party's permission or published policy. Do not write exploit code or step-by-step attack instructions; name methods and tools at the level a test plan does.

## Gather (ask for what is missing, in one short list)

- Objective: compliance requirement, pre-release check, incident follow-up, routine assurance.
- Assessment type: external or internal network, web application, API, cloud configuration, wireless, social engineering, physical, code review, architecture review.
- Assets in scope: hostnames, IP ranges, URLs, applications, accounts, environments (production or not). Explicitly out of scope items.
- Constraints: testing windows, blackout dates, rate limits, data handling, no denial of service, change freeze.
- Contacts: owner sponsor, technical contact, emergency stop contact.
- Deliverables and dates.

## Plan

If a todo tool is offered on this turn, write the plan with it, one item per phase, and update it as phases finish. Otherwise write a numbered checklist. Typical phases:

1. Authorization and rules of engagement signed.
2. Kickoff: confirm scope, contacts, windows, credentials or test accounts provided.
3. Discovery and enumeration of in-scope assets only.
4. Vulnerability identification (automated scanning plus manual review).
5. Validation of findings, within the rules of engagement (no destructive testing unless approved).
6. Evidence collection and safe handling (redact secrets, store encrypted).
7. Analysis and severity rating (see the findings-writeup skill if installed).
8. Reporting: technical findings, executive summary, remediation guidance.
9. Readout and retest window.

## Rules of engagement summary

End with a short block: scope (in and out), methods allowed and prohibited, windows, data handling, emergency stop procedure, communication cadence, deliverables. List every open question with who must answer it. Mark anything you assumed as an assumption.
`;

const FINDINGS_WRITEUP_MARKDOWN = `# Security findings write-up

Write each finding so a reader can verify it, judge it and fix it. The evidence is the source of truth.

## Verify before you assert

Read the evidence the owner provided (scanner output, request and response, screenshots described, notes). For every claim in a finding, ask: does the evidence show this? If not, either leave it out, or keep it and mark it "Unverified: needs <what would confirm it>". A scanner's guess (a version banner, a "possible" match) is a lead, not a confirmed finding: say so. Never invent hosts, versions, CVE numbers, payloads or results that are not in the evidence. If a CVE or advisory is named, give its id only as the evidence or the owner gives it.

## Severity with a rationale

Rate Critical, High, Medium, Low or Informational, and show why using CVSS-style factors:

- Attack vector (network, adjacent, local, physical) and whether authentication is needed.
- Attack complexity and any user interaction required.
- Scope and what an attacker gains: confidentiality, integrity, availability impact.
- Exploitability evidence: was it demonstrated, is a public exploit known (only if stated), or is it theoretical.
- Context: internet exposure, data sensitivity, compensating controls.

Give a numeric CVSS score and vector only when every base metric is known from the evidence or stated by the owner. Otherwise write "CVSS: not scored (missing: <metrics>)" and keep the qualitative rating with its rationale. Never present an estimate as a computed score.

## Finding block

For each finding:

- **Title**: the weakness and where, in a few words.
- **Affected asset(s)**: exactly as in the evidence.
- **Evidence**: the specific lines, requests or observations, quoted or summarized, with secrets, tokens and personal data redacted.
- **Severity**: rating, then the rationale above, then CVSS or "not scored".
- **Impact**: what an attacker could do, in business terms, without exaggeration.
- **Remediation**: specific fix first, then compensating controls, then how to verify the fix.
- **References**: standards or advisories given by the owner or well known by name (for example OWASP category), no invented links.
- **Status**: confirmed, unverified, or false positive suspected.

Order findings by severity. End with a short list of what was not verified and what evidence would settle each.

## Boundaries

Describe the weakness, not a weaponized exploit: no working exploit code or step-by-step attack chains beyond what is needed to reproduce the finding safely for the system owner.
`;

const EXEC_SUMMARY_MARKDOWN = `# Security executive summary

Leadership needs the posture, the risk, and what to do next, in plain language. Every sentence must trace to a finding the owner provided.

## Inputs

Use the findings the owner gave (or the findings written earlier in this conversation). If there are none, ask for them. Do not add findings, change severities, or invent counts, dollar figures or dates. If a number is not in the inputs, leave it out or ask.

## Summary (one page)

1. **Overall posture**: two or three sentences. State the assessment scope and period as given.
2. **Results at a glance**: counts by severity, computed from the findings list (recount them; do not estimate).
3. **Key risk themes**: group findings into three to five themes (for example identity and access, patching, exposed services, data protection, monitoring). For each: what it is, why it matters to the business, which findings support it.
4. **Business impact**: what could happen if the top risks are not addressed, without sensationalizing.
5. **Prioritized next steps**: ordered by risk reduction for effort. Label each as immediate (days), near term (weeks) or longer term (quarter), with a suggested owner role.
6. **What went well**: controls that held, if the findings show any.
7. **Limits**: what was out of scope or not verified.

Avoid jargon; spell out acronyms once. No blame on individuals.

## Deck

If the owner wants slides, write a slide-by-slide outline first: title, posture, results at a glance, one slide per risk theme, roadmap of next steps, limits and appendix. Then, if a deck-building tool is offered on this turn (the decks service's build_deck, which may appear with an MCP prefix), call it with that outline. If no such tool is offered, say that the decks tool is not installed on this install and give the outline so it can be pasted into a presentation, and do not claim a file was made.
`;

export function securityAssessmentSkillMarkdown(id: string): string | undefined {
  return { "assessment-plan": ASSESSMENT_PLAN_MARKDOWN, "findings-writeup": FINDINGS_WRITEUP_MARKDOWN, "exec-summary": EXEC_SUMMARY_MARKDOWN }[id];
}

export const SECURITY_ASSESSMENT_SKILLS: readonly MindStoneSkillDefinition[] = [ASSESSMENT_PLAN_SKILL, FINDINGS_WRITEUP_SKILL, EXEC_SUMMARY_SKILL];
