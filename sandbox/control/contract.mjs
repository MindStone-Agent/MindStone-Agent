// The frozen contract between the sandbox manager, the engine guard and the engine (#396), and the one validator both
// sides use. No dependencies: the guard's image carries nothing but Node.
//
// - guard-rpc.schema.json: the only calls the guard accepts from the manager, and its answers.
// - engine-requests.schema.json: the only requests the guard may send to the Docker socket.
//
// The validator implements a fixed subset of JSON Schema (draft 2020-12) and nothing else. A schema that uses any other
// keyword is refused when it is loaded, so a keyword this code doesn't check can never be read as a check that passed.
// Design: docs/refactor/MULTI_USER_AGENTS_DESIGN.md section 8.3. Checked by scripts/smoke-sandbox-contract.sh.

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));

/** The keywords the validator checks. */
export const CHECKED_KEYWORDS = Object.freeze([
  "type", "const", "enum", "pattern", "minimum", "maximum", "minLength", "maxLength", "required", "properties",
  "additionalProperties", "minProperties", "maxProperties", "items", "minItems", "maxItems", "oneOf", "allOf", "$ref",
]);
/** Keywords that carry no check: allowed, ignored. */
export const ANNOTATION_KEYWORDS = Object.freeze(["$schema", "$id", "$defs", "title", "description", "examples"]);
const TYPES = new Set(["object", "array", "string", "integer", "number", "boolean", "null"]);

/** Every keyword in a schema must be one of the two lists above. Throws naming the first that isn't. */
export function assertSubset(schema, where = "#") {
  if (typeof schema === "boolean") return;
  if (schema === null || typeof schema !== "object" || Array.isArray(schema)) throw new Error(`contract: ${where} is not a schema`);
  for (const [key, value] of Object.entries(schema)) {
    if (!CHECKED_KEYWORDS.includes(key) && !ANNOTATION_KEYWORDS.includes(key)) {
      throw new Error(`contract: ${where} uses "${key}", which this validator doesn't check`);
    }
    if (key === "type" && !TYPES.has(value)) throw new Error(`contract: ${where}/type "${value}" isn't one this validator knows`);
    if (key === "$ref" && !/^#\/\$defs\/[A-Za-z0-9_]+$/.test(value)) throw new Error(`contract: ${where}/$ref "${value}" isn't a local #/$defs/ reference`);
    if (key === "pattern") new RegExp(value, "u");
    if (key === "properties" || key === "$defs") {
      for (const [name, sub] of Object.entries(value)) assertSubset(sub, `${where}/${key}/${name}`);
    } else if (key === "additionalProperties" || key === "items") {
      assertSubset(value, `${where}/${key}`);
    } else if (key === "oneOf" || key === "allOf") {
      if (!Array.isArray(value) || value.length === 0) throw new Error(`contract: ${where}/${key} must be a non-empty list`);
      value.forEach((sub, i) => assertSubset(sub, `${where}/${key}/${i}`));
    }
  }
}

function deepEqual(a, b) {
  if (a === b) return true;
  if (typeof a !== typeof b || a === null || b === null || typeof a !== "object") return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) return a.length === b.length && a.every((v, i) => deepEqual(v, b[i]));
  const ka = Object.keys(a);
  const kb = Object.keys(b);
  return ka.length === kb.length && ka.every((k) => Object.hasOwn(b, k) && deepEqual(a[k], b[k]));
}

function typeOf(value) {
  if (value === null) return "null";
  if (Array.isArray(value)) return "array";
  if (typeof value === "number") return Number.isInteger(value) ? "integer" : "number";
  return typeof value;
}

function isType(value, type) {
  const actual = typeOf(value);
  if (type === "number") return actual === "number" || actual === "integer";
  return actual === type;
}

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

// Errors are { at, rule }: where in the value, and which keyword refused it.
function check(root, schema, value, at, errors) {
  if (schema === true) return;
  if (schema === false) { errors.push({ at, rule: "false" }); return; }
  if (schema.$ref !== undefined) {
    const name = schema.$ref.slice("#/$defs/".length);
    const target = root.$defs?.[name];
    if (target === undefined) throw new Error(`contract: $ref ${schema.$ref} doesn't resolve`);
    check(root, target, value, at, errors);
  }
  if (schema.type !== undefined && !isType(value, schema.type)) { errors.push({ at, rule: `type ${schema.type}` }); return; }
  if (schema.const !== undefined && !deepEqual(value, schema.const)) errors.push({ at, rule: "const" });
  if (schema.enum !== undefined && !schema.enum.some((v) => deepEqual(value, v))) errors.push({ at, rule: "enum" });
  if (typeof value === "string") {
    const length = [...value].length;
    if (schema.minLength !== undefined && length < schema.minLength) errors.push({ at, rule: "minLength" });
    if (schema.maxLength !== undefined && length > schema.maxLength) errors.push({ at, rule: "maxLength" });
    if (schema.pattern !== undefined && !new RegExp(schema.pattern, "u").test(value)) errors.push({ at, rule: "pattern" });
  }
  if (typeof value === "number") {
    if (schema.minimum !== undefined && value < schema.minimum) errors.push({ at, rule: "minimum" });
    if (schema.maximum !== undefined && value > schema.maximum) errors.push({ at, rule: "maximum" });
  }
  if (isPlainObject(value)) {
    const keys = Object.keys(value);
    for (const key of schema.required ?? []) if (!Object.hasOwn(value, key)) errors.push({ at: `${at}/${key}`, rule: "required" });
    if (schema.minProperties !== undefined && keys.length < schema.minProperties) errors.push({ at, rule: "minProperties" });
    if (schema.maxProperties !== undefined && keys.length > schema.maxProperties) errors.push({ at, rule: "maxProperties" });
    for (const key of keys) {
      const sub = schema.properties && Object.hasOwn(schema.properties, key) ? schema.properties[key] : undefined;
      if (sub !== undefined) check(root, sub, value[key], `${at}/${key}`, errors);
      else if (schema.additionalProperties !== undefined) {
        if (schema.additionalProperties === false) errors.push({ at: `${at}/${key}`, rule: "additionalProperties" });
        else check(root, schema.additionalProperties, value[key], `${at}/${key}`, errors);
      }
    }
  }
  if (Array.isArray(value)) {
    if (schema.minItems !== undefined && value.length < schema.minItems) errors.push({ at, rule: "minItems" });
    if (schema.maxItems !== undefined && value.length > schema.maxItems) errors.push({ at, rule: "maxItems" });
    if (schema.items !== undefined) value.forEach((item, i) => check(root, schema.items, item, `${at}/${i}`, errors));
  }
  if (schema.allOf !== undefined) for (const sub of schema.allOf) check(root, sub, value, at, errors);
  if (schema.oneOf !== undefined) {
    const matched = schema.oneOf.filter((sub) => { const e = []; check(root, sub, value, at, e); return e.length === 0; }).length;
    if (matched !== 1) errors.push({ at, rule: `oneOf (${matched} matched)` });
  }
}

/** A validator for one schema, or for one of its $defs. Throws on load if the schema leaves the subset. */
export function compile(root, entry) {
  assertSubset(root);
  const schema = entry === undefined ? root : root.$defs?.[entry];
  if (schema === undefined) throw new Error(`contract: no $defs/${entry}`);
  return (value) => {
    const errors = [];
    check(root, schema, value, "#", errors);
    return { valid: errors.length === 0, errors };
  };
}

export function loadSchema(name) {
  return JSON.parse(readFileSync(join(HERE, name), "utf8"));
}

export const GUARD_RPC_SCHEMA = loadSchema("guard-rpc.schema.json");
export const ENGINE_REQUESTS_SCHEMA = loadSchema("engine-requests.schema.json");

/** The manager's call to the guard. */
export const validateGuardCall = compile(GUARD_RPC_SCHEMA);
/** The guard's answer to the manager. */
export const validateGuardAnswer = compile(GUARD_RPC_SCHEMA, "answer");
/** A request the guard is about to send to the engine: { method, path, query?, body? }. */
export const validateEngineRequest = compile(ENGINE_REQUESTS_SCHEMA);

/** The largest guard call body, in bytes. */
export const GUARD_CALL_MAX_BYTES = 16384;

/**
 * A configured agent's sandbox id: ca- plus the first 20 hex characters of SHA-256 of
 * "mindstone-configured-agent\0" + the configured id. Written three times (the gateway, the manager, the guard), so
 * each asserts ca-test-vector.json.
 */
export function configuredAgentSandboxId(configuredId) {
  if (typeof configuredId !== "string" || configuredId === "") throw new Error("contract: a configured agent id is a non-empty string");
  return `ca-${createHash("sha256").update(`mindstone-configured-agent\0${configuredId}`, "utf8").digest("hex").slice(0, 20)}`;
}
