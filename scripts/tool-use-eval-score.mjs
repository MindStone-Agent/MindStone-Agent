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
  "memory_feedback",
  "kb_search",
  "todo",
  "skill_load",
]);

/**
 * The approval kinds a case's `proposals` may name (#543): what core's ProposedActionKind holds. A proposal is a block in
 * the reply, not a tool call, so a case that checks one names the card kind the turn must record (`expected`) and any
 * kinds it must not (`notExpected`), read from the `approval_proposed` events of the case's own session.
 */
export const EVAL_PROPOSAL_KINDS = Object.freeze([
  "connector_send",
  "memory_write",
  "connector_mutation",
  "persona_create",
  "skill_install",
  "workflow_create",
  "persona_kb_create",
  "sandbox_egress",
  "agent_rename",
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

/** The most tool rounds a case may ask for with maxRounds. */
export const MAX_CASE_ROUNDS = 12;

/**
 * A canned result is text, or a list of { when, after, result } read in order: the first that matches gives the
 * answer. `when` (a regular expression, case-insensitive) must match the call's arguments as JSON text; `after`
 * (a tool name) must have been called in an earlier round of this turn (so a build run again after the edit can
 * pass). An entry with neither matches any call, so it can close the list as its default. No match: the tool's
 * neutral default.
 */
function cannedResultProblems(value) {
  if (typeof value === "string") return [];
  if (!Array.isArray(value) || value.length === 0) return ["must be text or a non-empty list of {when, result}"];
  const problems = [];
  value.forEach((entry, n) => {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return problems.push(`[${n}] must be an object`);
    for (const key of Object.keys(entry)) if (key !== "when" && key !== "after" && key !== "result") problems.push(`[${n}] has an unknown field ${key}`);
    if (entry.after !== undefined && (typeof entry.after !== "string" || !entry.after)) problems.push(`[${n}].after must be a tool name`);
    if (typeof entry.result !== "string") problems.push(`[${n}].result must be text`);
    if (entry.when !== undefined) {
      if (typeof entry.when !== "string" || !entry.when) problems.push(`[${n}].when must be a non-empty regular expression`);
      else {
        try {
          new RegExp(entry.when, "i");
        } catch {
          problems.push(`[${n}].when is not a valid regular expression`);
        }
      }
    }
  });
  return problems;
}

/**
 * What a canned result answers for one call: its arguments as the model sent them, and the tools called in this
 * turn's earlier rounds. Undefined when nothing matches.
 */
export function cannedResultFor(value, argumentsText, calledBefore = new Set()) {
  if (typeof value === "string") return value;
  if (!Array.isArray(value)) return undefined;
  const text = typeof argumentsText === "string" ? argumentsText : "";
  for (const entry of value) {
    if (entry?.when !== undefined && !new RegExp(entry.when, "i").test(text)) continue;
    if (entry?.after !== undefined && !calledBefore.has(entry.after)) continue;
    return entry?.result;
  }
  return undefined;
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
    const known = new Set(["id", "request", "priorTurns", "tools", "expected", "alternatives", "allowExtra", "cannedResults", "finalTodo", "skillId", "maxRounds", "proposals", "note"]);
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
    // proposals (#543): the card kind the turn must record, and kinds it must not; a known kind each.
    if (c.proposals !== undefined) {
      const p = c.proposals;
      const kindOk = (kind) => typeof kind === "string" && EVAL_PROPOSAL_KINDS.includes(kind);
      if (!p || typeof p !== "object" || Array.isArray(p) || Object.keys(p).some((key) => key !== "expected" && key !== "notExpected")) errors.push(`${at}: proposals must be {expected, notExpected}`);
      else {
        if (!kindOk(p.expected)) errors.push(`${at}: proposals.expected must be one approval kind (${EVAL_PROPOSAL_KINDS.join(", ")})`);
        if (p.notExpected !== undefined && (!Array.isArray(p.notExpected) || !p.notExpected.every(kindOk))) errors.push(`${at}: proposals.notExpected must be a list of approval kinds (${EVAL_PROPOSAL_KINDS.join(", ")})`);
        else if (p.notExpected?.includes(p.expected)) errors.push(`${at}: proposals.notExpected names the expected kind`);
      }
    }
    // A case with no tools tests nothing about when to use one, unless it checks what the reply proposes (#543).
    if (!isToolList(c.tools) || (c.tools.length === 0 && c.proposals === undefined)) {
      errors.push(`${at}: tools must be a non-empty list of tool names (a turn with no tools tests nothing about when to use one), or an empty list in a case with proposals`);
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
      else for (const [name, value] of Object.entries(c.cannedResults)) {
        if (!offered.has(name)) errors.push(`${at}: cannedResults names ${name}, which is not in tools`);
        for (const problem of cannedResultProblems(value)) errors.push(`${at}: cannedResults.${name} ${problem}`);
      }
    }
    if (c.maxRounds !== undefined && !(Number.isInteger(c.maxRounds) && c.maxRounds >= 1 && c.maxRounds <= MAX_CASE_ROUNDS)) errors.push(`${at}: maxRounds must be a whole number from 1 to ${MAX_CASE_ROUNDS}`);
    // finalTodo (#342 item 3): a check on the arguments of the turn's last todo call, not only which tools were called.
    if (c.finalTodo !== undefined) {
      if (c.finalTodo !== "all_done") errors.push(`${at}: finalTodo must be "all_done"`);
      else if (!targets.length || targets.some((t) => !t.includes("todo"))) errors.push(`${at}: finalTodo needs every expected set to call todo`);
    }
    // skillId: the skill a skill_load call must name, not only that skill_load was called.
    if (c.skillId !== undefined) {
      if (typeof c.skillId !== "string" || !/^[a-z0-9][a-z0-9-]*$/.test(c.skillId)) errors.push(`${at}: skillId must be a skill id`);
      else if (!targets.length || targets.some((t) => !t.includes("skill_load"))) errors.push(`${at}: skillId needs every expected set to call skill_load`);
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
export function scoreCase(testCase, calledNames, calls = [], proposedKinds = []) {
  const called = toolSet(calledNames);
  const proposals = testCase.proposals ? proposalsVerdict(testCase.proposals, proposedKinds) : undefined;
  const finalTodo = testCase.finalTodo === "all_done" ? finalTodoVerdict(calls) : undefined;
  const skill = typeof testCase.skillId === "string" ? skillIdVerdict(calls, testCase.skillId) : undefined;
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
    pass: matched !== undefined && (finalTodo === undefined || finalTodo.ok) && (skill === undefined || skill.ok) && (proposals === undefined || proposals.ok),
    ...(finalTodo ? { finalTodo } : {}),
    ...(proposals ? { proposals } : {}),
    ...(skill ? { skillId: skill } : {}),
    called,
    target,
    extra: effective.filter((name) => !target.includes(name)),
    missing: target.filter((name) => !effective.includes(name)),
    allowedExtra: called.filter((name) => allowed.includes(name)),
  };
}

/**
 * finalTodo "all_done": the plan the turn leaves (its last write the todo tool saved) is non-empty with every
 * step done. Each todo call carries the tool's own judgement (`todo`: { reached, saved, items, reason }), made by
 * scripts/eval-tool-use.mjs with the tool's code (Pi's parser and schema check, its per-turn cap, core's
 * checkTodoItems); this file copies none of those rules. A call with no judgement counts as not saved.
 */
export function finalTodoVerdict(calls) {
  const todoCalls = calls.filter((call) => call?.name === "todo");
  if (todoCalls.length === 0) return { ok: false, reason: "no todo call" };
  const saved = todoCalls.filter((call) => call.todo?.saved === true);
  const last = saved.at(-1);
  if (!last) return { ok: false, reason: `no todo call was saved by the tool (${todoCalls.map((call) => call.todo?.reason ?? "not judged").join("; ")})` };
  const items = Array.isArray(last.todo.items) ? last.todo.items : [];
  if (items.length === 0) return { ok: false, reason: "the plan the turn leaves is empty" };
  const open = items.filter((item) => item?.status !== "done");
  if (open.length) return { ok: false, reason: `the plan the turn leaves has ${open.length} item(s) not done (${[...new Set(open.map((item) => String(item?.status)))].join(", ")})` };
  return { ok: true };
}

/**
 * proposals (#543): the kinds of the cards the case's own turn recorded (its session's `approval_proposed` events) hold
 * the expected kind and none of the kinds the case forbids.
 */
export function proposalsVerdict(proposals, recordedKinds) {
  const recorded = [...new Set(recordedKinds)].sort();
  const forbidden = (proposals.notExpected ?? []).filter((kind) => recorded.includes(kind));
  if (forbidden.length) return { ok: false, recorded, reason: `proposed ${forbidden.join(", ")}, which the case forbids` };
  if (!recorded.includes(proposals.expected)) return { ok: false, recorded, reason: `no ${proposals.expected} recorded` };
  return { ok: true, recorded };
}

/** skillId: some skill_load call in the turn names exactly this skill (its `id` argument). */
export function skillIdVerdict(calls, id) {
  const loads = calls.filter((call) => call?.name === "skill_load");
  if (loads.length === 0) return { ok: false, reason: "no skill_load call" };
  const named = loads.map((call) => {
    try {
      const parsed = JSON.parse(typeof call.arguments === "string" ? call.arguments : "");
      return typeof parsed?.id === "string" ? parsed.id : undefined;
    } catch {
      return undefined;
    }
  });
  if (named.includes(id)) return { ok: true };
  return { ok: false, reason: `skill_load named ${named.map((n) => n ?? "(no id)").join(", ")}, not ${id}` };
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
