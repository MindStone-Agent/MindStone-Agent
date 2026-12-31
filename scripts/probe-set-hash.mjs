// A labeled probe or calibration set's two hashes (#882). This module is the one reference implementation: a cases hash
// is computed with it and with nothing else, since another tool's JSON (Python's json, jq) can write numbers or escapes
// differently, and identical cases would then look changed. It takes any path, so a set outside the repo hashes with the
// same code.
//
// - file sha256: the sha256 of the file's raw bytes, for provenance.
// - cases sha256: the sha256 of the UTF-8 bytes of a canonical JSON of the parsed set (object keys sorted at every depth
//   by JavaScript's default string order, UTF-16 code units; no whitespace; strings and numbers as JSON.stringify writes
//   them; arrays in their order), with only its free-text prose left out: the top-level `about`, `description` and
//   `scoring`, and `why` at any depth, each only when its value is a string. Everything else stays in (a `__proto__`,
//   `constructor` or `prototype` key too), so a description-only edit leaves the cases hash as it was and any edit to
//   what a scorer reads changes it. A number too large for a double is refused: JSON.stringify would write it as null.
// A path that isn't a regular file is refused before it is read (a FIFO would wait for a writer).
import { createHash } from "node:crypto";
import { readFileSync, statSync } from "node:fs";

/** Top-level keys of free-text prose (the set's description and scoring text), left out when their value is a string. */
export const PROBE_SET_TOP_LEVEL_PROSE_KEYS = ["about", "description", "scoring"];
/** The key of free-text prose at any depth (a case's or a gold entry's why), left out when its value is a string. */
export const PROBE_SET_ANY_DEPTH_PROSE_KEY = "why";

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

/** Canonical JSON: object keys sorted at every depth, no whitespace, values as JSON.stringify writes them. */
export function canonicalJson(value) {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
  if (value && typeof value === "object") return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonicalJson(value[key])}`).join(",")}}`;
  if (typeof value === "number" && !Number.isFinite(value)) throw new Error("a number too large for a double (JSON.stringify would write it as null)");
  return JSON.stringify(value);
}

/**
 * Whether a code point is shown escaped: a C0 or C1 control character or a line or paragraph separator (each can break
 * a line), or a bidi override, isolate or mark, or a zero-width character (each can reorder or hide what a line shows).
 */
const shownEscaped = (code) =>
  code < 0x20 || (code >= 0x7f && code <= 0x9f) || code === 0x2028 || code === 0x2029
  || (code >= 0x202a && code <= 0x202e) || (code >= 0x2066 && code <= 0x2069) || (code >= 0x200b && code <= 0x200f) || code === 0xfeff;

const BACKSLASH = String.fromCharCode(92);

/**
 * Text to print on one line as it shows: as it is, or as a JSON string when it holds a character `shownEscaped`.
 * JSON.stringify escapes the C0 controls but writes the others as they are, so those are escaped here (backslash-u).
 */
export function printable(text) {
  if (![...text].some((ch) => shownEscaped(ch.codePointAt(0)))) return text;
  return [...JSON.stringify(text)].map((ch) => (shownEscaped(ch.codePointAt(0)) ? `${BACKSLASH}u${ch.codePointAt(0).toString(16).padStart(4, "0")}` : ch)).join("");
}

/** Whether a key holds free-text prose the cases hash leaves out. `depth` is 0 for the set's own keys. */
const isProse = (key, value, depth) =>
  (key === PROBE_SET_ANY_DEPTH_PROSE_KEY && typeof value === "string")
  || (depth === 0 && PROBE_SET_TOP_LEVEL_PROSE_KEYS.includes(key) && typeof value === "string");

/** The set with its prose left out, and where each left-out key sat (`cases[].add[].why`; arrays as []) with a count. */
export function probeSetCaseInputs(set) {
  const leftOut = new Map();
  const strip = (value, path, depth) => {
    if (Array.isArray(value)) return value.map((item) => strip(item, `${path}[]`, depth + 1));
    if (value && typeof value === "object") {
      // No prototype, so a "__proto__" key is an own key like any other (on {} it would set the prototype and vanish).
      const kept = Object.create(null);
      for (const [key, item] of Object.entries(value)) {
        const at = path ? `${path}.${key}` : key;
        if (isProse(key, item, depth)) {
          leftOut.set(at, (leftOut.get(at) ?? 0) + 1);
          continue;
        }
        kept[key] = strip(item, at, depth + 1);
      }
      return kept;
    }
    return value;
  };
  return { kept: strip(set, "", 0), leftOut: [...leftOut].map(([path, count]) => ({ path, count })) };
}

/** Both hashes of a set file's bytes. Throws when the bytes aren't JSON, or hold a number too large for a double. */
export function probeSetHashes(bytes) {
  const raw = Buffer.from(bytes);
  const { kept, leftOut } = probeSetCaseInputs(JSON.parse(raw.toString("utf8")));
  return { fileSha256: sha256(raw), casesSha256: sha256(Buffer.from(canonicalJson(kept), "utf8")), leftOut };
}

/** Both hashes of the set at `path` (any path, in the repo or not; a link is followed). Throws unless it's a regular file. */
export function probeSetHashesOfFile(path) {
  if (!statSync(path).isFile()) throw new Error("not a regular file");
  return probeSetHashes(readFileSync(path));
}

/**
 * The left-out keys as one line: top-level keys by name, then each other key name with its total and its paths. A path
 * holding a line break or another control character is printed as a JSON string, so a key name can't add a line.
 */
export function describeLeftOut(leftOut) {
  if (!leftOut.length) return "nothing";
  const parts = [];
  const nested = new Map();
  for (const { path, count } of leftOut) {
    if (!path.includes(".") && !path.includes("[]")) {
      parts.push(`${printable(path)} (top level)`);
      continue;
    }
    const key = path.slice(path.lastIndexOf(".") + 1);
    const group = nested.get(key) ?? { total: 0, paths: [] };
    group.total += count;
    group.paths.push(`${printable(path)} x${count}`);
    nested.set(key, group);
  }
  for (const [key, group] of nested) parts.push(`${printable(key)} x${group.total} (${group.paths.join(", ")})`);
  return parts.join("; ");
}
