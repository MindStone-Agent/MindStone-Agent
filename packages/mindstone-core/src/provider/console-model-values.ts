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

/**
 * The code points an added model's id or display name never holds, as inclusive ranges:
 * C0 and C1 controls (U+0000-U+001F, U+007F-U+009F, which include NEL, U+0085); the Arabic
 * letter mark (U+061C); zero-width characters and the left-to-right and right-to-left marks
 * (U+200B-U+200F); the line and paragraph separators (U+2028, U+2029); the bidi embeddings and
 * overrides (U+202A-U+202E); the word joiner and invisible operators (U+2060-U+2064); the bidi
 * isolates (U+2066-U+2069); and the zero-width no-break space (U+FEFF). MODEL_ID_PATTERN
 * refuses most of these for an id but not all (U+061C, U+2060-U+2064), so ids are checked
 * against this set too.
 */
export const CONSOLE_MODEL_REFUSED_CODE_POINTS: ReadonlyArray<readonly [number, number]> = Object.freeze([
  [0x0000, 0x001f],
  [0x007f, 0x009f],
  [0x061c, 0x061c],
  [0x200b, 0x200f],
  [0x2028, 0x2029],
  [0x202a, 0x202e],
  [0x2060, 0x2064],
  [0x2066, 0x2069],
  [0xfeff, 0xfeff],
] as const);

/** Whether `text` holds a control, bidi or invisible character (CONSOLE_MODEL_REFUSED_CODE_POINTS). */
export function holdsRefusedCharacter(text: string): boolean {
  for (const character of text) {
    const code = character.codePointAt(0) ?? 0;
    if (CONSOLE_MODEL_REFUSED_CODE_POINTS.some(([low, high]) => code >= low && code <= high)) return true;
  }
  return false;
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
 * MODEL_ID_PATTERN and holds no control, bidi or invisible character; `name` is 1 to
 * 100 characters with none either; `contextWindow` is a whole number from 1,000 to
 * 10,000,000; `readsImages` is true or false. Returns a new object with only those fields.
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
  if (holdsRefusedCharacter(id)) return { ok: false, field: "id", error: "id can't hold control, bidi or invisible characters" };
  const idProblem = plainValueProblem("id", id);
  if (idProblem) return { ok: false, field: "id", error: idProblem };
  const values: ConsoleModelValues = { id };

  if (record.name !== undefined) {
    const name = record.name;
    if (typeof name !== "string") return { ok: false, field: "name", error: "name must be a string" };
    const length = [...name].length;
    if (length < 1 || length > CONSOLE_MODEL_NAME_MAX || name.trim() === "") return { ok: false, field: "name", error: `name must be 1 to ${CONSOLE_MODEL_NAME_MAX} characters` };
    if (holdsRefusedCharacter(name)) return { ok: false, field: "name", error: "name can't hold control, bidi or invisible characters" };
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
