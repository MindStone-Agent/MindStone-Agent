/**
 * The notes the runtime itself adds to the end of a reply (#272, #298, #307):
 * where to approve what the turn put up for approval, and why a proposal
 * wasn't saved. They are said by the runtime, from the turn's state, never by
 * the model. A stored reply ends with them, so a model that reads earlier
 * replies (history, recall) can write one itself, and then the reply says
 * something the turn didn't do (#307). So the exact strings live here, in one
 * place: the code that writes them and the code that takes a copied one out
 * use the same text.
 *
 * Nothing here imports anything: the memory indexer and the prompt builder use it too.
 */

/** What a Console reply ends with when the turn put something up for approval: a link the Console opens (#272). */
export const CONSOLE_APPROVALS_NOTE = "(Waiting for your approval on the [Approvals](/mindstone/approvals) page.)";

/**
 * The `approvalsNote` an owner's reply ends with, on a surface that isn't the
 * Console (#298): the Console's own line carries a link. In a terminal (CLI
 * chat, the TUI, the gateway's webchat), where the owner can run the CLI.
 */
export const TERMINAL_APPROVALS_NOTE = "(Waiting for your approval: run `mindstone approvals list`, or open Approvals in the MindStone Console.)";

/** The same on a connector (Telegram, Slack, email...), where the owner may be on a phone without the CLI. */
export const CONNECTOR_APPROVALS_NOTE = "(Waiting for your approval: open Approvals in the MindStone Console.)";

/** A persona proposal dropped because too many are waiting (#105, #125). */
export const PERSONA_CAPPED_NOTE = "(The persona proposal wasn't saved: too many persona proposals, or proposed skills, workflows or knowledge bases, are already waiting on the Approvals page. Approve or reject those first.)";

/** The fixed start of the notes whose middle is a reason the runtime words: each ends ".)". */
export const PERSONA_REFUSED_NOTE_START = "(The persona proposal wasn't saved, and nothing was put up for approval: ";
/**
 * Ids a recorded persona proposal listed that this install doesn't have, left out of it (#416).
 * The middle names them (ids can't hold ")"), and it ends ".)" like the others.
 */
export const PERSONA_DROPPED_NOTE_START = "(The persona proposal was put up for approval without ";
export const SKILL_REFUSED_NOTE_START = "(The skill proposal wasn't saved, and nothing was put up for approval: ";
export const NETWORK_DROPPED_NOTE_START = "(The network proposal wasn't saved: ";
export const NETWORK_REFUSED_NOTE_START = "(The network proposal wasn't saved, and nothing was put up for approval: ";
/** A name change (#543) refused for what it holds, or not needed: the middle is the runtime's reason. */
export const RENAME_REFUSED_NOTE_START = "(The name change wasn't saved, and nothing was put up for approval: ";

/** A name change dropped because one for this agent is already waiting (#543): at most one waits per agent. */
export const RENAME_WAITING_NOTE = "(The name change wasn't saved: a name change for this agent is already waiting on the Approvals page. Approve or reject that one first.)";

/** A name block on a chat that can't propose one (#543): anyone but the owner, an App Engine run, a User's own agent. */
export const RENAME_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Name changes can't be proposed from this chat, so the name wasn't put up for approval.)";

/**
 * A streamed reply stopped (Stop, a closed tab, a dropped connection, or an abort) while it had proposal text:
 * nothing in a stopped reply is put up for approval, and the reply says so instead of ending where the shown text
 * stopped. A reply whose last model call broke off, after the turn finished, is decided as usual instead.
 */
export const STOPPED_PROPOSAL_NOTE = "(The reply was stopped, so its proposal wasn't put up for approval.)";

/**
 * A skill or persona proposal block in a reply on a chat that can't propose that kind (a non-owner's chat can
 * propose neither; an owner's App Engine run can propose a skill, not a persona): the block is taken out and
 * nothing is recorded for it, and the reply says so, per kind refused. Worded for the chat, not the person, so it
 * stays true if more people may propose later. Not "nothing was put up": a memory proposal in the same reply is
 * still recorded.
 */
export const SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Skill proposals can't be made from this chat, so the skill wasn't put up for approval.)";
export const PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Persona proposals can't be made from this chat, so the persona wasn't put up for approval.)";
export const PROPOSALS_NOT_FROM_THIS_CHAT_NOTE = "(Skill and persona proposals can't be made from this chat, so neither was put up for approval.)";

/** A separate skill proposal dropped because the persona brings a skill with the same id. */
export const SKILL_CLASH_NOTE = "(The separate skill proposal wasn't saved: the persona brings a skill with the same id, on its own card.)";
export const SKILL_CLASH_EXTRA_NOTE = "(The separate skill proposal wasn't saved: the persona brings a skill with the same id, on its own card. The other skill block(s) in this reply weren't saved either: one skill proposal per reply is read.)";

export function extraPersonaBlocksNote(count: number): string {
  return `(Only one persona proposal per reply is put up for approval; ${count} other persona block(s) in this reply were dropped.)`;
}

export function extraSkillBlocksNote(count: number): string {
  return `(Only one skill proposal per reply is put up for approval; ${count} other skill block(s) were dropped.)`;
}

export function extraNetworkBlocksNote(count: number): string {
  return `(Only one network proposal per reply is put up for approval; ${count} other network block(s) were dropped.)`;
}

export function extraRenameBlocksNote(count: number): string {
  return `(Only one name change per reply is put up for approval; ${count} other name block(s) in this reply were dropped.)`;
}

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/** A count slot: the templates above with "N" where the number goes. */
const COUNT_TEMPLATES = [extraPersonaBlocksNote, extraSkillBlocksNote, extraNetworkBlocksNote, extraRenameBlocksNote].map((note) => {
  const [before, after] = note(0).split("0") as [string, string];
  return { start: before, pattern: new RegExp(`^${escapeRegExp(before)}\\d+${escapeRegExp(after)}$`) };
});
/** The patterns built at load time, for `smoke:persona-proposal-perf`'s timing of every pattern on the streaming path. */
export const GATEWAY_NOTE_PATTERNS: readonly RegExp[] = COUNT_TEMPLATES.map((template) => template.pattern);

/**
 * The start of data classification's route note (#324): "(This conversation holds <Level> data, which
 * <model> isn't cleared for, so <model> answered.)". The runtime's, after the reply; never the model's,
 * so a model that reads earlier replies (the `pi` route's window, recall) doesn't see it or repeat it.
 */
export const CLASSIFICATION_ROUTE_NOTE_START = "(This conversation holds ";

const EXACT_NOTES = [CONSOLE_APPROVALS_NOTE, TERMINAL_APPROVALS_NOTE, CONNECTOR_APPROVALS_NOTE, PERSONA_CAPPED_NOTE, SKILL_CLASH_NOTE, SKILL_CLASH_EXTRA_NOTE, STOPPED_PROPOSAL_NOTE, SKILL_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, PERSONA_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, RENAME_WAITING_NOTE, RENAME_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE];

/**
 * The notes whose reason is free text: the fixed start, then anything, then
 * the ".)" every one of them ends with, within the one paragraph. The reason
 * can't be matched exactly (it names ids, domains, limits), but the start is
 * the runtime's own wording and nothing a model would write by chance. No
 * reason the runtime writes has ".)" in it, so the first ".)" after the start
 * closes the note: a paragraph that goes on past it is the model's own text,
 * and is left whole.
 */
const REASON_NOTE_STARTS = [PERSONA_REFUSED_NOTE_START, PERSONA_DROPPED_NOTE_START, SKILL_REFUSED_NOTE_START, NETWORK_DROPPED_NOTE_START, NETWORK_REFUSED_NOTE_START, RENAME_REFUSED_NOTE_START];

/**
 * Data classification's route note, matched as its whole template only (no prefix hold while a reply
 * streams), so a model's own paragraph that merely starts the same way is never touched, with
 * classification on or off.
 */
const CLASSIFICATION_ROUTE_NOTE = /^\(This conversation holds [^()\n]{1,64} data, which [^()\n\s]{1,200} isn't cleared for, so [^()\n\s]{1,200} answered\.\)$/;

/** True when the first ".)" after a reason note's start is where the text ends, or there is none yet. */
function firstCloseAtEnd(text: string, start: string): boolean {
  const at = text.indexOf(".)", start.length);
  return at === -1 || at === text.length - 2;
}

/** Whitespace only: runs of spaces and line breaks are one space, none at either end. */
function normalized(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

/** True when a paragraph is exactly one of the runtime's notes (whitespace aside). */
export function isGatewayNote(paragraph: string): boolean {
  const text = normalized(paragraph);
  if (!text.startsWith("(") || !text.endsWith(")")) return false;
  if (EXACT_NOTES.includes(text)) return true;
  if (COUNT_TEMPLATES.some((template) => template.pattern.test(text))) return true;
  if (CLASSIFICATION_ROUTE_NOTE.test(text)) return true;
  return REASON_NOTE_STARTS.some((start) => text.length > start.length + 2 && text.startsWith(start) && text.endsWith(".)") && firstCloseAtEnd(text, start));
}

/** True when a paragraph still being written may yet turn out to be one of the notes. */
function mayBecomeGatewayNote(paragraph: string): boolean {
  const text = normalized(paragraph);
  if (!text.startsWith("(")) return false;
  if (REASON_NOTE_STARTS.some((start) => start.startsWith(text) || (text.startsWith(start) && firstCloseAtEnd(text, start)))) return true;
  return [...EXACT_NOTES, ...COUNT_TEMPLATES.map((template) => template.start)].some((start) => start.startsWith(text) || text.startsWith(start));
}

/**
 * The text with every paragraph that is one of the runtime's notes taken out,
 * along with the blank lines before it (after it, for the first paragraph), so
 * the text around it keeps one break. A paragraph is a run of non-blank lines
 * outside a fenced block; a note inside a fence (quoted as code) is left. Text
 * with no note comes back unchanged.
 *
 * `holdOpenTail`: the text is a reply still being written. Its last paragraph
 * is complete only when a blank line follows it; until then, one that may yet
 * be a note is left out too, so what is shown never has a note the stored
 * reply won't.
 */
export function stripGatewayNotes(text: string, options: { holdOpenTail?: boolean } = {}): string {
  if (!text.includes("(")) return text;
  const lines = text.split("\n");
  const drop = new Array<boolean>(lines.length).fill(false);
  const paragraphs: Array<{ start: number; end: number }> = [];
  let fence: { char: string; length: number } | undefined;
  let start = -1;
  const endParagraph = (end: number) => {
    if (start >= 0) paragraphs.push({ start, end });
    start = -1;
  };
  lines.forEach((line, index) => {
    if (fence) {
      const close = /^ {0,3}(`{3,}|~{3,})[ \t\r]*$/.exec(line);
      if (close && close[1]![0] === fence.char && close[1]!.length >= fence.length) fence = undefined;
      return;
    }
    const open = /^ {0,3}(`{3,}|~{3,})(.*?)\r?$/.exec(line);
    if (open && !(open[1]![0] === "`" && open[2]!.includes("`"))) {
      endParagraph(index);
      fence = { char: open[1]![0]!, length: open[1]!.length };
      return;
    }
    if (!line.trim()) {
      endParagraph(index);
      return;
    }
    if (start < 0) start = index;
  });
  const openTail = start >= 0 && options.holdOpenTail === true;
  endParagraph(lines.length);
  paragraphs.forEach((paragraph, index) => {
    const body = lines.slice(paragraph.start, paragraph.end).join("\n");
    const last = index === paragraphs.length - 1;
    if (!isGatewayNote(body) && !(last && openTail && mayBecomeGatewayNote(body))) return;
    for (let line = paragraph.start; line < paragraph.end; line += 1) drop[line] = true;
    // The blank lines before it go with it; when only notes come before it, the ones after it.
    let before = paragraph.start - 1;
    while (before >= 0 && (drop[before] || !lines[before]!.trim())) before -= 1;
    if (before >= 0) {
      for (let line = before + 1; line < paragraph.start; line += 1) drop[line] = true;
    } else {
      let after = paragraph.end;
      while (after < lines.length && !lines[after]!.trim()) drop[after++] = true;
    }
  });
  if (!drop.includes(true)) return text;
  return lines.filter((_, index) => !drop[index]).join("\n");
}
