// A labeled probe or calibration set's two hashes (#882). This module is the one reference implementation: a cases hash
// is computed with it and with nothing else, since another tool's JSON (Python's json, jq) can write numbers or escapes
// differently, and identical cases would then look changed. It takes any path, so a set outside the repo hashes with the
// same code.
//
// - file sha256: the sha256 of the file's raw bytes, for provenance.
// - cases sha256: the sha256 of the UTF-8 bytes of a canonical JSON of the parsed set (object keys sorted at every depth
//   by JavaScript's default string order, no whitespace, strings and numbers as JSON.stringify writes them, arrays in
//   their order), with only its free-text prose left out: the top-level `about`, `description` and `scoring`, and
//   `why` at any depth, each only when its value is a string. Everything else stays in, so a description-only edit
//   leaves the cases hash as it was and any edit to what a scorer reads changes it.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

/** Top-level keys of free-text prose (the set's description and scoring text), left out when their value is a string. */
export const PROBE_SET_TOP_LEVEL_PROSE_KEYS = ["about", "description", "scoring"];
/** The key of free-text prose at any depth (a case's or a gold entry's why), left out when its value is a string. */
export const PROBE_SET_ANY_DEPTH_PROSE_KEY = "why";

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

/** Canonical JSON: object keys sorted at every depth, no whitespace, values as JSON.stringify writes them. */
export function canonicalJson(value) {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
  if (value && typeof value === "object") return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonicalJson(value[key])}`).join(",")}}`;
  return JSON.stringify(value);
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
      const kept = {};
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

/** Both hashes of a set file's bytes. Throws when the bytes aren't JSON. */
export function probeSetHashes(bytes) {
  const raw = Buffer.from(bytes);
  const { kept, leftOut } = probeSetCaseInputs(JSON.parse(raw.toString("utf8")));
  return { fileSha256: sha256(raw), casesSha256: sha256(Buffer.from(canonicalJson(kept), "utf8")), leftOut };
}

/** Both hashes of the set at `path` (any path, in the repo or not). */
export function probeSetHashesOfFile(path) {
  return probeSetHashes(readFileSync(path));
}

/** The left-out keys as one line: top-level keys by name, then each other key name with its total and its paths. */
export function describeLeftOut(leftOut) {
  if (!leftOut.length) return "nothing";
  const parts = [];
  const nested = new Map();
  for (const { path, count } of leftOut) {
    if (!path.includes(".") && !path.includes("[]")) {
      parts.push(`${path} (top level)`);
      continue;
    }
    const key = path.slice(path.lastIndexOf(".") + 1);
    const group = nested.get(key) ?? { total: 0, paths: [] };
    group.total += count;
    group.paths.push(`${path} x${count}`);
    nested.set(key, group);
  }
  for (const [key, group] of nested) parts.push(`${key} x${group.total} (${group.paths.join(", ")})`);
  return parts.join("; ");
}
