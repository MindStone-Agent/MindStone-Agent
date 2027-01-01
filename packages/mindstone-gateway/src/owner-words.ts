/**
 * The owner's own typed words in a message, for a background decision about the owner (#317). Learning from a turn
 * uses it; it is the one function for this, and a later caller (the working note, which doesn't use it yet) should
 * too, so both read the same words and skip for the same reasons rather than keeping a second copy of the rules.
 * (Agent saves, experiential weighting and the recall check apply quotableOwnerText with the same stand-ins
 * themselves.)
 *
 * What code guarantees is left out: every line that starts with ">" (a quoted excerpt), the Console's attached-file
 * block (an attached document's text), and the gateway's stand-ins for an attachment (an image note, which may hold
 * a vision model's description, and the note for a file it didn't read). What rests on the decision's wording: a
 * quote inside the owner's own sentence, and a pasted or forwarded message with no ">" (its questions say that
 * someone else's words are not the owner's).
 *
 * Fails closed: when the file block can't be told apart from the typed text, or nothing typed is left, nothing is
 * asked about the message.
 */
import { quotableOwnerText } from "@mindstone-agent/core";
import { ATTACHMENT_NOT_READ_NOTE, IMAGE_NOTE_PATTERN } from "./console-conversation-path.js";

/**
 * What the gateway puts in a message in place of an attachment: an image note (which may hold a vision model's
 * description of the image, never the owner's words) and the note for a file it didn't read. Never quotable.
 */
export const AGENT_SAVE_STAND_INS: ReadonlyArray<string | RegExp> = [IMAGE_NOTE_PATTERN, ATTACHMENT_NOT_READ_NOTE];

/** Why nothing is asked about a message: no typed words left, or a file block that can't be cut cleanly. */
export type OwnerWordsSkip = "no_typed_words" | "file_context_unparsed";

/** The owner's own typed words in `message`, or why a decision must not read it. */
export function ownerWordsForDecision(message: string): { ok: true; text: string } | { ok: false; reason: OwnerWordsSkip } {
  const quotable = quotableOwnerText(message, { standIns: AGENT_SAVE_STAND_INS });
  if (!quotable.ok) return { ok: false, reason: "file_context_unparsed" };
  const text = quotable.text.replace(/\n{3,}/g, "\n\n").trim();
  return text ? { ok: true, text } : { ok: false, reason: "no_typed_words" };
}
