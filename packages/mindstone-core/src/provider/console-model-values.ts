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
 *   result is built from those four alone, never from the body itself.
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

// The character rule for an added model's id and display name. The patterns are built from String.raw, so the
// escapes stay escapes in this file. Refused outright:
// - control, format, surrogate (a lone half of a pair), private-use, line separator and paragraph separator
//   characters (Unicode categories Cc, Cf, Cs, Co, Zl and Zp): these include the bidi marks, embeddings, overrides
//   and isolates, zero-width spaces, the soft hyphen and the invisible operators;
// - the tag characters, U+E0000 to U+E007F, which can hide ASCII text after a visible name;
// - characters that show nothing but aren't in those categories: the combining grapheme joiner (U+034F), the Hangul
//   fillers (U+115F, U+1160, U+3164, U+FFA0) and the blank Braille pattern (U+2800).
// The zero-width non-joiner and joiner (U+200C, U+200D) are format characters that some text needs: a Persian word,
// an emoji sequence such as a family or a rainbow flag. Each is allowed only between two characters that may stand
// beside it (not a space, not refused, not another joiner), so never at the start or the end, and never doubled.
const REFUSED_CATEGORY = new RegExp(String.raw`[\p{Cc}\p{Cf}\p{Cs}\p{Co}\p{Zl}\p{Zp}]`, "u");
const WHITE_SPACE = new RegExp(String.raw`\p{White_Space}`, "u");
const MARK = new RegExp(String.raw`\p{M}`, "u");
const ZERO_WIDTH_NON_JOINER = 0x200c;
const ZERO_WIDTH_JOINER = 0x200d;
const TAG_FIRST = 0xe0000;
const TAG_LAST = 0xe007f;
const BLANK_LOOKING: ReadonlySet<number> = new Set([0x034f, 0x115f, 0x1160, 0x3164, 0xffa0, 0x2800]);

function isJoiner(code: number): boolean {
  return code === ZERO_WIDTH_NON_JOINER || code === ZERO_WIDTH_JOINER;
}

// A character refused wherever it stands (the joiners are judged by where they stand).
function refusedOutright(character: string, code: number): boolean {
  if (isJoiner(code)) return false;
  return REFUSED_CATEGORY.test(character) || (code >= TAG_FIRST && code <= TAG_LAST) || BLANK_LOOKING.has(code);
}

// A character a joiner may stand beside: not a space, not refused, not another joiner. Marks are allowed, since an
// emoji's presentation selector (U+FE0F) comes before the joiner in a sequence such as the rainbow flag.
function joinable(character: string | undefined): boolean {
  if (character === undefined) return false;
  const code = character.codePointAt(0) ?? 0;
  return !isJoiner(code) && !refusedOutright(character, code) && !WHITE_SPACE.test(character);
}

/**
 * Whether `text` holds a character the rule above refuses: a control, format, surrogate, private-use or separator
 * character, a tag character, a blank-looking filler, or a zero-width joiner or non-joiner that isn't between two
 * characters it may stand beside.
 */
export function holdsRefusedCharacter(text: string): boolean {
  const characters = [...text];
  for (let index = 0; index < characters.length; index += 1) {
    const character = characters[index]!;
    const code = character.codePointAt(0) ?? 0;
    if (isJoiner(code)) {
      if (!joinable(characters[index - 1]) || !joinable(characters[index + 1])) return true;
      continue;
    }
    if (refusedOutright(character, code)) return true;
  }
  return false;
}

/** Whether `text` shows nothing: no character but spaces, marks, joiners and refused or blank-looking characters. */
export function showsNothing(text: string): boolean {
  for (const character of text) {
    const code = character.codePointAt(0) ?? 0;
    if (isJoiner(code) || refusedOutright(character, code) || WHITE_SPACE.test(character) || MARK.test(character)) continue;
    return false;
  }
  return true;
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
 * MODEL_ID_PATTERN; `name` is 1 to 100 characters; each holds no character the
 * character rule refuses (holdsRefusedCharacter) and shows something (showsNothing);
 * `contextWindow` is a whole number from 1,000 to 10,000,000; `readsImages` is true
 * or false. Returns a new object with only those fields.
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
  if (holdsRefusedCharacter(id)) return { ok: false, field: "id", error: "id can't hold control, format, private-use, separator or blank-looking characters" };
  if (showsNothing(id)) return { ok: false, field: "id", error: "id must show at least one character" };
  const idProblem = plainValueProblem("id", id);
  if (idProblem) return { ok: false, field: "id", error: idProblem };
  const values: ConsoleModelValues = { id };

  if (record.name !== undefined) {
    const name = record.name;
    if (typeof name !== "string") return { ok: false, field: "name", error: "name must be a string" };
    const length = [...name].length;
    if (length < 1 || length > CONSOLE_MODEL_NAME_MAX || name.trim() === "") return { ok: false, field: "name", error: `name must be 1 to ${CONSOLE_MODEL_NAME_MAX} characters` };
    if (holdsRefusedCharacter(name)) return { ok: false, field: "name", error: "name can't hold control, format, private-use, separator or blank-looking characters" };
    if (showsNothing(name)) return { ok: false, field: "name", error: "name must show at least one character" };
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
