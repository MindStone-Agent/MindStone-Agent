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
/** The most combining marks one character may carry in a name. */
export const CONSOLE_MODEL_NAME_MAX_MARKS = 4;

// The patterns are built from String.raw, so the escapes stay escapes in this file.

// An id the Console adds: visible ASCII only (U+0021 to U+007E, written here as the range "!" to "~"). Every real
// Ollama, Hugging Face and LM Studio id is ASCII, and an id outside it could show exactly like another.
const CONSOLE_ID = new RegExp(String.raw`^[!-~]+$`);

// A name is checked against an allowlist, code point by code point:
// - allowed: letters, marks, numbers, punctuation and symbols (categories L, M, N, P, S) and U+0020 SPACE. Nothing
//   else: no other space, no control, format, surrogate, private-use, unassigned or noncharacter code point;
// - always refused, even inside an allowed category: default-ignorable code points (which show nothing: the Hangul
//   fillers, the variation selectors, the combining grapheme joiner, the Mongolian free variation selectors, the
//   tag characters and others), and the blank Braille pattern (U+2800);
// - placement-checked exceptions to that refusal:
//   - the zero-width joiner and non-joiner (U+200D, U+200C) stand only after a letter, a mark that isn't a variation
//     selector, an emoji, or a U+FE0F or skin-tone modifier that follows an emoji, and only before a letter or an
//     emoji; never first, last or doubled. This keeps Hindi half forms and eyelash ra, Persian words and emoji
//     sequences;
//   - the variation selectors U+FE0E and U+FE0F stand only singly, straight after a letter, number, punctuation
//     mark or symbol (so keycaps such as 1 and # with U+FE0F and U+20E3 pass);
// - no mark at the start, and at most CONSOLE_MODEL_NAME_MAX_MARKS marks in a row after any one character;
// - at least one letter, number, punctuation mark or symbol.
const NAME_ALLOWED = new RegExp(String.raw`^[\p{L}\p{M}\p{N}\p{P}\p{S} ]$`, "u");
const DEFAULT_IGNORABLE = new RegExp(String.raw`^\p{Default_Ignorable_Code_Point}$`, "u");
const LETTER = new RegExp(String.raw`^\p{L}$`, "u");
const MARK = new RegExp(String.raw`^\p{M}$`, "u");
const VISIBLE = new RegExp(String.raw`^[\p{L}\p{N}\p{P}\p{S}]$`, "u");
const EMOJI = new RegExp(String.raw`^\p{Extended_Pictographic}$`, "u");
const EMOJI_MODIFIER = new RegExp(String.raw`^\p{Emoji_Modifier}$`, "u");
const ZERO_WIDTH_NON_JOINER = 0x200c;
const ZERO_WIDTH_JOINER = 0x200d;
const TEXT_SELECTOR = 0xfe0e;
const EMOJI_SELECTOR = 0xfe0f;
const BRAILLE_BLANK = 0x2800;

const codeOf = (character: string | undefined): number => (character === undefined ? -1 : (character.codePointAt(0) ?? -1));
const isJoiner = (character: string | undefined): boolean => codeOf(character) === ZERO_WIDTH_JOINER || codeOf(character) === ZERO_WIDTH_NON_JOINER;
const isSelector = (character: string | undefined): boolean => codeOf(character) === TEXT_SELECTOR || codeOf(character) === EMOJI_SELECTOR;
const test = (pattern: RegExp, character: string | undefined): boolean => character !== undefined && pattern.test(character);

// Whether a joiner may stand after `before` (with `beforeThat` ahead of it).
function joinsAfter(before: string | undefined, beforeThat: string | undefined): boolean {
  if (test(LETTER, before) || test(EMOJI, before)) return true;
  if (test(MARK, before) && !isSelector(before)) return true;
  return (codeOf(before) === EMOJI_SELECTOR || test(EMOJI_MODIFIER, before)) && test(EMOJI, beforeThat);
}

/**
 * Why a display name can't be written under the name rule above, or undefined when it can. The reason names the
 * rule and never repeats the name.
 */
export function consoleModelNameProblem(name: string): string | undefined {
  const characters = [...name];
  let marksInARow = 0;
  let visible = false;
  for (let index = 0; index < characters.length; index += 1) {
    const character = characters[index]!;
    const before = characters[index - 1];
    if (isJoiner(character)) {
      if (!joinsAfter(before, characters[index - 2]) || !(test(LETTER, characters[index + 1]) || test(EMOJI, characters[index + 1]))) {
        return "a zero-width joiner or non-joiner may only join two letters or emoji";
      }
      marksInARow = 0;
      continue;
    }
    if (isSelector(character)) {
      if (!test(VISIBLE, before) || isSelector(characters[index + 1])) return "a variation selector may only follow a visible character, once";
      marksInARow += 1;
      continue;
    }
    if (!NAME_ALLOWED.test(character)) return "name can hold only letters, marks, digits, punctuation, symbols and spaces";
    if (DEFAULT_IGNORABLE.test(character) || codeOf(character) === BRAILLE_BLANK) return "name can't hold characters that show nothing";
    if (MARK.test(character)) {
      if (index === 0) return "name can't start with a combining mark";
      marksInARow += 1;
      if (marksInARow > CONSOLE_MODEL_NAME_MAX_MARKS) return `name can't stack more than ${CONSOLE_MODEL_NAME_MAX_MARKS} combining marks on one character`;
      continue;
    }
    marksInARow = 0;
    if (VISIBLE.test(character)) visible = true;
  }
  return visible ? undefined : "name must show at least one character";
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
    if (length < 1 || length > CONSOLE_MODEL_NAME_MAX || name.trim() === "") return { ok: false, field: "name", error: `name must be 1 to ${CONSOLE_MODEL_NAME_MAX} characters` };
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
