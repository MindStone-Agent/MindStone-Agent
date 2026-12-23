import { MODEL_ID_PATTERN } from "./local-models.js";

/**
 * The plain-value rules for model values the Console sends and provider listings
 * report, before anything reaches Pi's isolated models.json (#500 plan 3.6). One
 * module, so every route that writes such a value checks it the same way:
 *
 * - R1: a written string (`id`, `name`) never starts with "!", which Pi would run
 *   as a shell command where it reads a template.
 * - R2: a written string never holds "$" anywhere, which covers "$VAR", "${VAR}"
 *   and the escapes "$$" and "$!".
 * - R3: an add-by-id body holds only `id`, `name`, `contextWindow` and
 *   `readsImages`, each of its own type; any other field is refused by name. The
 *   result is built from those four alone, never from the body itself. An id is
 *   visible ASCII only; a name follows the name rule below.
 * - R10: a provider-reported id that fails R1 or R2 is skipped and counted, never
 *   written. Ids that fail MODEL_ID_PATTERN are dropped by the listing itself and
 *   are not counted here.
 *
 * These are refusals rather than escapes: Pi doesn't read ids and names as
 * templates, so an escape would change the id itself. A refusal names the field
 * and never repeats the value.
 */

/** The fields an add-by-id body may hold (R3). */
export const CONSOLE_MODEL_FIELDS = Object.freeze(["id", "name", "contextWindow", "readsImages"] as const);

export type ConsoleModelField = (typeof CONSOLE_MODEL_FIELDS)[number];

/** An add-by-id body that passed R1 to R3: only these four fields, each checked. */
export type ConsoleModelValues = {
  id: string;
  name?: string;
  contextWindow?: number;
  readsImages?: boolean;
};

export type ConsoleModelValuesResult =
  | { ok: true; values: ConsoleModelValues }
  | { ok: false; field?: string; error: string };

/** The bounds of an added model's context window. Pi refuses a window of 0 or less. */
export const CONSOLE_MODEL_CONTEXT_WINDOW_MIN = 1_000;
export const CONSOLE_MODEL_CONTEXT_WINDOW_MAX = 10_000_000;
/** The longest display name, in characters. */
export const CONSOLE_MODEL_NAME_MAX = 100;

// The patterns are built from String.raw, so the escapes stay escapes in this file.

// An id the Console adds: visible ASCII only (U+0021 to U+007E, written here as the range "!" to "~"). Every real
// Ollama, Hugging Face and LM Studio id is ASCII, and an id outside it could show exactly like another.
const CONSOLE_ID = new RegExp(String.raw`^[!-~]+$`);

// A display name (#500 plan 3.1: 1 to 100 characters, no control or bidi characters, the plain-value rule), with
// the characters that can hide text refused as well:
// - refused: control, format (which covers bidi), surrogate, private-use, line separator and paragraph separator
//   characters (categories Cc, Cf, Cs, Co, Zl, Zp); default-ignorable code points; every space but U+0020; the blank
//   Braille pattern (U+2800) and the Hangul fillers (U+115F, U+1160, U+3164, U+FFA0);
// - U+0020 not at the start or the end, and never two in a row;
// - exceptions, by placement:
//   - a zero-width joiner or non-joiner (U+200D, U+200C) only between two characters that aren't ASCII: after a
//     letter, a mark, an emoji, or a U+FE0E, U+FE0F or skin-tone modifier that follows an emoji; and before a letter,
//     a mark, a digit or an emoji. So Hindi half forms, the Bengali ra with ya-phala, Persian words and emoji
//     sequences pass, and a joiner between ASCII letters (which could carry hidden bits) doesn't;
//   - a variation selector U+FE0E or U+FE0F only straight after a character that is an emoji (\p{Emoji}, which
//     includes the keycap bases #, * and 0 to 9). A selector after a letter or punctuation could carry hidden bits.
// Everything else is accepted, in any script and with any number of combining marks.
const REFUSED_CLASS = new RegExp(String.raw`^[\p{Cc}\p{Cf}\p{Cs}\p{Co}\p{Zl}\p{Zp}]$`, "u");
const DEFAULT_IGNORABLE = new RegExp(String.raw`^\p{Default_Ignorable_Code_Point}$`, "u");
const SPACE_SEPARATOR = new RegExp(String.raw`^\p{Zs}$`, "u");
const LETTER = new RegExp(String.raw`^\p{L}$`, "u");
const MARK = new RegExp(String.raw`^\p{M}$`, "u");
const DIGIT = new RegExp(String.raw`^\p{N}$`, "u");
const EMOJI = new RegExp(String.raw`^\p{Extended_Pictographic}$`, "u");
const EMOJI_PROPERTY = new RegExp(String.raw`^\p{Emoji}$`, "u");
const EMOJI_MODIFIER = new RegExp(String.raw`^\p{Emoji_Modifier}$`, "u");
const ZERO_WIDTH_NON_JOINER = 0x200c;
const ZERO_WIDTH_JOINER = 0x200d;
const TEXT_SELECTOR = 0xfe0e;
const EMOJI_SELECTOR = 0xfe0f;
const SPACE = 0x20;
const BLANK_LOOKING: ReadonlySet<number> = new Set([0x2800, 0x115f, 0x1160, 0x3164, 0xffa0]);
const SPACE_RULE = "name can't start or end with a space, or hold two spaces in a row";

const codeOf = (character: string | undefined): number => (character === undefined ? -1 : (character.codePointAt(0) ?? -1));
const isJoiner = (character: string | undefined): boolean => codeOf(character) === ZERO_WIDTH_JOINER || codeOf(character) === ZERO_WIDTH_NON_JOINER;
const isSelector = (character: string | undefined): boolean => codeOf(character) === TEXT_SELECTOR || codeOf(character) === EMOJI_SELECTOR;
const test = (pattern: RegExp, character: string | undefined): boolean => character !== undefined && pattern.test(character);
const notAscii = (character: string | undefined): boolean => codeOf(character) > 0x7f;

// Whether a joiner may stand after `before` (with `beforeThat` ahead of it).
function joinsAfter(before: string | undefined, beforeThat: string | undefined): boolean {
  if (!notAscii(before)) return false;
  if (test(LETTER, before) || test(MARK, before) || test(EMOJI, before)) return true;
  return (isSelector(before) || test(EMOJI_MODIFIER, before)) && test(EMOJI, beforeThat);
}

// Whether a joiner may stand before `after`.
function joinsBefore(after: string | undefined): boolean {
  if (!notAscii(after)) return false;
  return test(LETTER, after) || test(MARK, after) || test(DIGIT, after) || test(EMOJI, after);
}

/**
 * Why a display name can't be written under the name rule above, or undefined when it can. The reason names the
 * rule and never repeats the name.
 */
export function consoleModelNameProblem(name: string): string | undefined {
  // A name of only spaces (a tab or an ideographic space included) gets the space rule's answer. So does a name of
  // only other whitespace, such as a newline or U+FEFF: refused either way, in the space rule's words (a known residual).
  if (name.trim() === "") return SPACE_RULE;
  const characters = [...name];
  for (let index = 0; index < characters.length; index += 1) {
    const character = characters[index]!;
    const code = codeOf(character);
    if (isJoiner(character)) {
      if (!joinsAfter(characters[index - 1], characters[index - 2]) || !joinsBefore(characters[index + 1])) {
        return "a zero-width joiner or non-joiner may only stand between two characters that aren't ASCII";
      }
      continue;
    }
    if (isSelector(character)) {
      if (!test(EMOJI_PROPERTY, characters[index - 1])) return "a variation selector may only follow an emoji";
      continue;
    }
    if (code === SPACE) {
      if (index === 0 || index === characters.length - 1 || codeOf(characters[index + 1]) === SPACE) return SPACE_RULE;
      continue;
    }
    if (REFUSED_CLASS.test(character)) return "name can't hold control, format, private-use or separator characters";
    if (DEFAULT_IGNORABLE.test(character) || BLANK_LOOKING.has(code)) return "name can't hold characters that show nothing";
    if (SPACE_SEPARATOR.test(character)) return "name can't hold a space other than the plain space";
  }
  return undefined;
}

// A field name that is safe to repeat in a refusal; any other is "an unknown field".
const NAMEABLE_FIELD = /^[A-Za-z][A-Za-z0-9_]{0,39}$/;

/**
 * Why a value can't be written into models.json under R1 and R2, naming the field
 * and never the value; undefined when it can.
 */
export function plainValueProblem(field: string, value: string): string | undefined {
  if (value.startsWith("!")) return `${field} can't start with "!"`;
  if (value.includes("$")) return `${field} can't contain "$"`;
  return undefined;
}

/**
 * Checks an add-by-id body under R1 to R3 and the field table: `id` matches
 * MODEL_ID_PATTERN and is visible ASCII; `name` is 1 to 100 characters and passes
 * the name rule (consoleModelNameProblem); `contextWindow` is a whole number from
 * 1,000 to 10,000,000; `readsImages` is true or false. Returns a new object with
 * only those fields.
 */
export function checkConsoleModelValues(body: unknown): ConsoleModelValuesResult {
  if (!body || typeof body !== "object" || Array.isArray(body)) return { ok: false, error: "the body must be a JSON object" };
  const record = body as Record<string, unknown>;
  for (const key of Object.keys(record)) {
    if ((CONSOLE_MODEL_FIELDS as readonly string[]).includes(key)) continue;
    return NAMEABLE_FIELD.test(key)
      ? { ok: false, field: key, error: `${key} isn't a field this form takes` }
      : { ok: false, error: "the body holds a field this form doesn't take" };
  }

  const id = record.id;
  if (typeof id !== "string") return { ok: false, field: "id", error: "id must be a string" };
  if (!MODEL_ID_PATTERN.test(id)) return { ok: false, field: "id", error: "id must be 1 to 200 characters with no spaces, control or bidi characters" };
  if (!CONSOLE_ID.test(id)) return { ok: false, field: "id", error: "id: model ids are letters, digits and ASCII punctuation" };
  const idProblem = plainValueProblem("id", id);
  if (idProblem) return { ok: false, field: "id", error: idProblem };
  const values: ConsoleModelValues = { id };

  if (record.name !== undefined) {
    const name = record.name;
    if (typeof name !== "string") return { ok: false, field: "name", error: "name must be a string" };
    const length = [...name].length;
    if (length < 1 || length > CONSOLE_MODEL_NAME_MAX) return { ok: false, field: "name", error: `name must be 1 to ${CONSOLE_MODEL_NAME_MAX} characters` };
    const characterProblem = consoleModelNameProblem(name);
    if (characterProblem) return { ok: false, field: "name", error: characterProblem.startsWith("name") ? characterProblem : `name: ${characterProblem}` };
    const nameProblem = plainValueProblem("name", name);
    if (nameProblem) return { ok: false, field: "name", error: nameProblem };
    values.name = name;
  }

  if (record.contextWindow !== undefined) {
    const contextWindow = record.contextWindow;
    if (typeof contextWindow !== "number" || !Number.isInteger(contextWindow)) return { ok: false, field: "contextWindow", error: "contextWindow must be a whole number" };
    if (contextWindow < CONSOLE_MODEL_CONTEXT_WINDOW_MIN || contextWindow > CONSOLE_MODEL_CONTEXT_WINDOW_MAX) {
      return { ok: false, field: "contextWindow", error: "contextWindow must be from 1,000 to 10,000,000" };
    }
    values.contextWindow = contextWindow;
  }

  if (record.readsImages !== undefined) {
    if (typeof record.readsImages !== "boolean") return { ok: false, field: "readsImages", error: "readsImages must be true or false" };
    values.readsImages = record.readsImages;
  }
  return { ok: true, values };
}

/**
 * R10: the provider-reported ids that may be written, in their order, and how many
 * were skipped for failing R1 or R2.
 */
export function plainListedModelIds(ids: readonly string[]): { ids: string[]; skipped: number } {
  const kept: string[] = [];
  let skipped = 0;
  for (const id of ids) {
    if (plainValueProblem("id", id)) skipped += 1;
    else kept.push(id);
  }
  return { ids: kept, skipped };
}
