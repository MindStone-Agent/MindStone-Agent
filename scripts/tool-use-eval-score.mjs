// Scoring for the tool-use eval (#342): which tools a turn should call, against the tools it did call.
// Pure functions, no I/O: scripts/eval-tool-use.mjs runs the turns, scripts/smoke-tool-use-eval.sh
// checks this file's verdicts.
//
// A case's expected calls are an exact set: the turn passes when the tools it called, less the ones the
// case explicitly allows as extras (each with a reason), are exactly the expected set or one of the
// case's allowed alternatives. Calling more fails (an over-call), calling less fails (an under-call).

/** Tools the harness knows how to switch on for a turn (scripts/eval-tool-use.mjs, turnConfig). */
export const EVAL_KNOWN_TOOLS = Object.freeze([
  "mindstone_memory_search",
  "mindstone_memory_read",
  "delegate",
  "share_file",
  "read",
  "bash",
  "edit",
  "write",
  "web_search",
  "web_fetch",
  "memory_save",
  "working_note_add",
  "todo",
]);

const TOOL_NAME = /^[A-Za-z0-9_-]{1,64}$/;
const CASE_ID = /^[a-z0-9][a-z0-9-]{0,63}$/;

/** "none" or a list of tool names, as a sorted, de-duplicated list. */
export function toolSet(value) {
  if (value === "none") return [];
  return [...new Set(value)].sort();
}

function sameSet(a, b) {
  return a.length === b.length && a.every((name, index) => name === b[index]);
}

function isToolList(value) {
  return Array.isArray(value) && value.every((name) => typeof name === "string" && TOOL_NAME.test(name));
}

/** Everything wrong with a labelled set, as sentences; empty when the set can be run. */
export function validateEvalSet(set) {
  const errors = [];
  if (!set || typeof set !== "object" || Array.isArray(set)) return ["the set is not a JSON object"];
  if (set.version !== 1) errors.push("version must be 1");
  if (set.passBar !== undefined && !(typeof set.passBar === "number" && set.passBar > 0 && set.passBar <= 1)) errors.push("passBar must be a number above 0 and at most 1");
  if (!Array.isArray(set.cases) || set.cases.length === 0) return [...errors, "cases must be a non-empty list"];
  const ids = new Set();
  set.cases.forEach((c, index) => {
    const at = `case ${typeof c?.id === "string" ? c.id : `#${index + 1}`}`;
    if (!c || typeof c !== "object") return errors.push(`${at}: not an object`);
    const known = new Set(["id", "request", "priorTurns", "tools", "expected", "alternatives", "allowExtra", "cannedResults", "finalTodo", "note"]);
    for (const key of Object.keys(c)) if (!known.has(key)) errors.push(`${at}: unknown field ${key}`);
    if (typeof c.id !== "string" || !CASE_ID.test(c.id)) errors.push(`${at}: id must be lower-case letters, digits and dashes`);
    else if (ids.has(c.id)) errors.push(`${at}: duplicate id`);
    else ids.add(c.id);
    if (typeof c.request !== "string" || !c.request.trim()) errors.push(`${at}: request must be non-empty text`);
    if (c.priorTurns !== undefined) {
      // Each earlier exchange is run as a turn of its own (a user message, the reply given), so they alternate.
      const turns = c.priorTurns;
      const shaped = Array.isArray(turns) && turns.length > 0 && turns.length % 2 === 0 && turns.every((t, n) => t && t.role === (n % 2 === 0 ? "user" : "assistant") && typeof t.content === "string" && t.content.trim() && Object.keys(t).length === 2);
      if (!shaped) errors.push(`${at}: priorTurns must be user/assistant pairs, {role, content}, starting with user`);
    }
    if (!isToolList(c.tools) || c.tools.length === 0) {
      errors.push(`${at}: tools must be a non-empty list of tool names (a turn with no tools tests nothing about when to use one)`);
      return;
    }
    if (new Set(c.tools).size !== c.tools.length) errors.push(`${at}: tools lists a name twice`);
    const offered = new Set(c.tools);
    const checkTarget = (value, label) => {
      if (value === "none") return [];
      if (!isToolList(value) || value.length === 0) {
        errors.push(`${at}: ${label} must be "none" or a non-empty list of tool names`);
        return undefined;
      }
      for (const name of value) if (!offered.has(name)) errors.push(`${at}: ${label} names ${name}, which is not in tools`);
      return toolSet(value);
    };
    const expected = checkTarget(c.expected, "expected");
    const targets = expected ? [expected] : [];
    if (c.alternatives !== undefined) {
      if (!Array.isArray(c.alternatives) || c.alternatives.length === 0) errors.push(`${at}: alternatives must be a non-empty list of sets`);
      else c.alternatives.forEach((alt, n) => { const t = checkTarget(alt, `alternatives[${n}]`); if (t) targets.push(t); });
    }
    if (c.allowExtra !== undefined) {
      const extra = c.allowExtra;
      if (!extra || typeof extra !== "object" || !isToolList(extra.tools) || extra.tools.length === 0 || Object.keys(extra).some((k) => k !== "tools" && k !== "reason")) {
        errors.push(`${at}: allowExtra must be {tools: [names], reason}`);
      } else {
        if (typeof extra.reason !== "string" || extra.reason.trim().length < 10) errors.push(`${at}: allowExtra needs a reason (a sentence on why the extra call is acceptable)`);
        for (const name of extra.tools) {
          if (!offered.has(name)) errors.push(`${at}: allowExtra names ${name}, which is not in tools`);
          if (targets.some((t) => t.includes(name))) errors.push(`${at}: allowExtra names ${name}, which an expected set already holds`);
        }
      }
    }
    if (c.cannedResults !== undefined) {
      if (!c.cannedResults || typeof c.cannedResults !== "object" || Array.isArray(c.cannedResults)) errors.push(`${at}: cannedResults must be an object of tool name to text`);
      else for (const [name, text] of Object.entries(c.cannedResults)) {
        if (!offered.has(name)) errors.push(`${at}: cannedResults names ${name}, which is not in tools`);
        if (typeof text !== "string") errors.push(`${at}: cannedResults.${name} must be text`);
      }
    }
    // finalTodo (#342 item 3): a check on the arguments of the turn's last todo call, not only which tools were called.
    if (c.finalTodo !== undefined) {
      if (c.finalTodo !== "all_done") errors.push(`${at}: finalTodo must be "all_done"`);
      else if (!targets.length || targets.some((t) => !t.includes("todo"))) errors.push(`${at}: finalTodo needs every expected set to call todo`);
    }
    if (c.note !== undefined && typeof c.note !== "string") errors.push(`${at}: note must be text`);
  });
  return errors;
}

/**
 * One case's verdict from the tools the turn called (names, in any order, repeats allowed).
 * `target` is the expected set the precision and recall count against: the one that matched, or else
 * the closest (fewest differences; the primary expected set on a tie).
 */
export function scoreCase(testCase, calledNames, calls = []) {
  const called = toolSet(calledNames);
  const finalTodo = testCase.finalTodo === "all_done" ? finalTodoVerdict(calls) : undefined;
  const allowed = toolSet(testCase.allowExtra?.tools ?? []);
  const effective = called.filter((name) => !allowed.includes(name));
  const targets = [toolSet(testCase.expected), ...(testCase.alternatives ?? []).map(toolSet)];
  const distance = (target) => effective.filter((n) => !target.includes(n)).length + target.filter((n) => !effective.includes(n)).length;
  const matched = targets.find((target) => sameSet(effective, target));
  let target = matched;
  if (!target) {
    target = targets[0];
    for (const candidate of targets.slice(1)) if (distance(candidate) < distance(target)) target = candidate;
  }
  return {
    pass: matched !== undefined && (finalTodo === undefined || finalTodo.ok),
    ...(finalTodo ? { finalTodo } : {}),
    called,
    target,
    extra: effective.filter((name) => !target.includes(name)),
    missing: target.filter((name) => !effective.includes(name)),
    allowedExtra: called.filter((name) => allowed.includes(name)),
  };
}

/**
 * finalTodo "all_done": the turn's last todo call (in call order) leaves a non-empty plan with every item
 * done. `calls` are {name, arguments} with arguments as the model sent them (JSON text).
 */
export function finalTodoVerdict(calls) {
  // The tool refuses every call past its tenth in a turn (TODO_MAX_CALLS_PER_TURN), whatever the harness answered:
  // the last call that counts is the last of the first ten.
  const counted = calls.filter((call) => call?.name === "todo").slice(0, 10);
  const last = counted.at(-1);
  if (!last) return { ok: false, reason: "no todo call" };
  let args;
  try {
    args = typeof last.arguments === "string" ? JSON.parse(last.arguments) : last.arguments;
  } catch {
    return { ok: false, reason: "the last todo call's arguments are not JSON" };
  }
  const items = Array.isArray(args?.items) ? args.items : undefined;
  if (!items || items.length === 0) return { ok: false, reason: "the last todo call leaves no plan" };
  // The tool's own rules (core's checkTodoItems): a call it would refuse saves nothing, whatever the harness answered.
  if (items.length > 20) return { ok: false, reason: "the last todo call has more than 20 items, which the tool refuses" };
  // Cleaned as core's cleanTodoText does (line breaks and control characters out, whitespace collapsed, trimmed),
  // then measured; its secret redaction can't be mirrored here.
  const clean = (text) => text.replace(/[\r\n\u0085\u2028\u2029]+/g, " ").replace(/[\u0000-\u001f\u007f-\u009f]/g, "").replace(/\s+/g, " ").trim();
  if (items.some((item) => typeof item?.text !== "string" || !clean(item.text) || clean(item.text).length > 200)) return { ok: false, reason: "the last todo call has an item with no text or over 200 characters, which the tool refuses" };
  if (items.some((item) => !["pending", "in_progress", "done"].includes(item?.status))) return { ok: false, reason: "the last todo call has an item with a status the tool refuses" };
  const open = items.filter((item) => item?.status !== "done");
  if (open.length) return { ok: false, reason: `the last todo call leaves ${open.length} item(s) not done (${[...new Set(open.map((item) => String(item?.status)))].join(", ")})` };
  return { ok: true };
}

function ratio(numerator, denominator) {
  return denominator === 0 ? null : numerator / denominator;
}

/**
 * Precision and recall per tool, and overall, from scored cases ({tools, verdict}); `verdict` is
 * scoreCase's, or undefined for a case that could not run (it counts as failed, and in no tool's
 * numbers). A call of a tool the turn was not offered counts against that name's precision.
 */
export function aggregate(results, passBar) {
  const perTool = new Map();
  const row = (name) => {
    if (!perTool.has(name)) perTool.set(name, { tool: name, tp: 0, fp: 0, fn: 0, allowedExtra: 0 });
    return perTool.get(name);
  };
  let passed = 0;
  for (const { tools, verdict } of results) {
    for (const name of tools) row(name);
    if (!verdict) continue;
    if (verdict.pass) passed += 1;
    for (const name of new Set([...tools, ...verdict.called])) {
      const inTarget = verdict.target.includes(name);
      const wasCalled = verdict.called.includes(name);
      if (inTarget && wasCalled) row(name).tp += 1;
      else if (inTarget) row(name).fn += 1;
      else if (wasCalled && verdict.allowedExtra.includes(name)) row(name).allowedExtra += 1;
      else if (wasCalled) row(name).fp += 1;
    }
  }
  const tools = [...perTool.values()].sort((a, b) => a.tool.localeCompare(b.tool)).map((r) => ({ ...r, precision: ratio(r.tp, r.tp + r.fp), recall: ratio(r.tp, r.tp + r.fn) }));
  const sum = (key) => tools.reduce((total, r) => total + r[key], 0);
  const total = results.length;
  const passRate = total === 0 ? 0 : passed / total;
  return {
    total,
    passed,
    passRate,
    precision: ratio(sum("tp"), sum("tp") + sum("fp")),
    recall: ratio(sum("tp"), sum("tp") + sum("fn")),
    passBar,
    meetsBar: passRate >= passBar,
    tools,
  };
}
