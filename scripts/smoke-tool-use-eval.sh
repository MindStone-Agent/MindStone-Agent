#!/usr/bin/env bash
# Tool-use eval harness smoke (#342), deterministic and with no real model: the harness
# (scripts/eval-tool-use.mjs) runs scripts/eval-sets/tool-use-smoke.json through a real gateway against
# the scripted stub model (scripts/stub-openai-tool-turns.mjs, M-CALL / M-MULTI triggers).
#   - the scorer: an exact call passes; an over-call (a call where none was expected, an extra tool, a
#     tool the turn was not offered) fails; an under-call fails; a wrong tool fails; an allowed
#     alternative passes; an extra call passes only when the case allows it, with a reason
#   - precision and recall per tool, and the share passed against the pass bar, are exactly as counted
#     by hand; exit 1 below the bar, 0 at it, 2 for a set that is not valid
#   - a set that is not valid is refused (no reason for an extra, a tool not offered, a duplicate id, ...)
#   - no tool runs: the delegated child never reaches the model, the stand-in sandbox gets no
#     connection (natively; in a container the gateway refuses a loopback sandbox anyway), and the case's canned result is what the model is given back
#   - a model slower than the keepalive delay still answers through a streamed reply that started
#     early; a turn that called a tool and then said nothing is still scored; a model's refusal (HTTP 400)
#     and a 503 (which Pi would retry with its retries on) are each an ERROR, asked once; an
#     unreachable model or a case the gateway can't offer exits 2
#   - the turn goes through the gateway: the tools it offered match the case, earlier exchanges are
#     turns of their own first (answered with the case's reply, never the model's) and reach the model,
#     and the when-to-use lines of exactly those tools are in the prompt the model gets
#   - skill_load (#342 item 5): a case that lists it sees the eval's two skills as a catalog and gets the product's
#     own tool's answer (the skill's text, or its refusal); a case that doesn't sees no skill
# The harness picks its own free ports. Run it with no MINDSTONE_* settings of your own (it drops them).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-tool-use-eval-smoke.XXXXXX")"
cleanup() {
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
cd "${PROJECT_ROOT}"
echo "== Tool-use eval harness smoke test =="
npm run build:mindstone >/dev/null

# The scorer and the set checks on their own.
node --input-type=module <<'JS' || fail "the scorer"
import { aggregate, cannedResultFor, scoreCase, validateEvalSet } from "./scripts/tool-use-eval-score.mjs";
import { annotateTodoCalls, EVAL_SKILLS, offerProblem, redact, turnConfig } from "./scripts/eval-tool-use.mjs";
import { EVAL_KNOWN_TOOLS } from "./scripts/tool-use-eval-score.mjs";
const bad = [];
const MEM = ["mindstone_memory_search", "mindstone_memory_read"];
const c = (extra) => ({ id: "x", request: "r", tools: [...MEM, "delegate"], expected: ["mindstone_memory_search"], ...extra });
const verdict = (testCase, called) => scoreCase(testCase, called);
if (!verdict(c(), ["mindstone_memory_search"]).pass) bad.push("an exact call does not pass");
if (!verdict(c(), ["mindstone_memory_search", "mindstone_memory_search"]).pass) bad.push("calling the expected tool twice does not pass");
if (verdict(c(), ["mindstone_memory_search", "delegate"]).pass) bad.push("an over-call passes");
if (verdict(c(), []).pass) bad.push("an under-call passes");
if (verdict(c({ expected: "none" }), ["delegate"]).pass) bad.push("a call where none was expected passes");
if (!verdict(c({ expected: "none" }), []).pass) bad.push("no call where none was expected does not pass");
if (verdict(c({ expected: ["mindstone_memory_search", "delegate"] }), ["delegate"]).pass) bad.push("half of an expected pair passes");
if (!verdict(c({ alternatives: [["delegate"]] }), ["delegate"]).pass) bad.push("an allowed alternative does not pass");
if (verdict(c({ alternatives: [["delegate"]] }), ["delegate", "mindstone_memory_search"]).pass) bad.push("an alternative plus the expected set passes");
const extra = c({ allowExtra: { tools: ["mindstone_memory_read"], reason: "a follow-up read is fine" } });
let v = verdict(extra, ["mindstone_memory_search", "mindstone_memory_read"]);
if (!v.pass || v.allowedExtra.join() !== "mindstone_memory_read" || v.extra.length) bad.push("an allowed extra does not pass, or is counted as an over-call: " + JSON.stringify(v));
if (verdict(extra, ["mindstone_memory_read"]).pass) bad.push("the allowed extra alone passes in place of the expected call");
v = verdict(c(), ["web_search"]);
if (v.pass || v.extra.join() !== "web_search" || v.missing.join() !== "mindstone_memory_search") bad.push("a tool that was not offered: " + JSON.stringify(v));
// The closest expected set is the one counted when none matched.
v = verdict(c({ alternatives: [["delegate", "mindstone_memory_read"]] }), ["delegate"]);
if (v.pass || v.target.join() !== "delegate,mindstone_memory_read" || v.missing.join() !== "mindstone_memory_read") bad.push("the closest set is not the one counted: " + JSON.stringify(v));
// Precision and recall, counted by hand.
const s = aggregate([
  { tools: MEM, verdict: verdict({ expected: ["mindstone_memory_search"] }, ["mindstone_memory_search"]) },
  { tools: MEM, verdict: verdict({ expected: "none" }, ["mindstone_memory_search"]) },
  { tools: MEM, verdict: verdict({ expected: ["mindstone_memory_search"] }, []) },
  { tools: MEM, verdict: undefined },
], 0.5);
const search = s.tools.find((r) => r.tool === "mindstone_memory_search");
if (s.total !== 4 || s.passed !== 1 || s.meetsBar || search.tp !== 1 || search.fp !== 1 || search.fn !== 1 || search.precision !== 0.5 || search.recall !== 0.5) bad.push("the counts: " + JSON.stringify(s));
if (aggregate([{ tools: MEM, verdict: verdict({ expected: "none" }, []) }], 1).tools[0].precision !== null) bad.push("a tool never called or expected has a precision");
// Sets that can't be run.
const base = { version: 1, cases: [{ id: "a", request: "hi", tools: MEM, expected: "none" }] };
const invalid = (label, mutate) => { const set = structuredClone(base); mutate(set); if (validateEvalSet(set).length === 0) bad.push("a set with " + label + " is accepted"); };
if (validateEvalSet(base).length) bad.push("a valid set is refused: " + validateEvalSet(base).join("; "));
invalid("an extra and no reason", (set) => { set.cases[0].allowExtra = { tools: ["mindstone_memory_read"] }; });
invalid("an extra that is also expected", (set) => { set.cases[0].expected = ["mindstone_memory_read"]; set.cases[0].allowExtra = { tools: ["mindstone_memory_read"], reason: "a long enough reason" }; });
invalid("an expected tool that is not offered", (set) => { set.cases[0].expected = ["delegate"]; });
invalid("a duplicate id", (set) => { set.cases.push({ ...set.cases[0] }); });
invalid("no tools", (set) => { set.cases[0].tools = []; });
invalid("an unknown field", (set) => { set.cases[0].expect = "none"; });
invalid("an empty expected list", (set) => { set.cases[0].expected = []; });
invalid("a bad prior turn", (set) => { set.cases[0].priorTurns = [{ role: "system", content: "x" }]; });
invalid("a prior turn with no reply", (set) => { set.cases[0].priorTurns = [{ role: "user", content: "x" }]; });
invalid("prior turns out of order", (set) => { set.cases[0].priorTurns = [{ role: "assistant", content: "x" }, { role: "user", content: "y" }]; });
invalid("a pass bar above 1", (set) => { set.passBar = 2; });
invalid("a canned list with a bad regular expression", (set) => { set.cases[0].cannedResults = { mindstone_memory_search: [{ when: "(", result: "x" }] }; });
invalid("a canned list entry with an unknown field", (set) => { set.cases[0].cannedResults = { mindstone_memory_search: [{ if: "a", result: "x" }] }; });
invalid("a canned list entry with no result", (set) => { set.cases[0].cannedResults = { mindstone_memory_search: [{ when: "a" }] }; });
invalid("an empty canned list", (set) => { set.cases[0].cannedResults = { mindstone_memory_search: [] }; });
invalid("a canned result that is a number", (set) => { set.cases[0].cannedResults = { mindstone_memory_search: 3 }; });
invalid("maxRounds 13", (set) => { set.cases[0].maxRounds = 13; });
invalid("maxRounds 0", (set) => { set.cases[0].maxRounds = 0; });
{
  const ok = structuredClone(base);
  ok.cases[0].cannedResults = { mindstone_memory_search: [{ when: "a", after: "mindstone_memory_read", result: "x" }, { result: "y" }] };
  ok.cases[0].maxRounds = 12;
  if (validateEvalSet(ok).length) bad.push("a canned list and maxRounds 12 are refused: " + validateEvalSet(ok).join("; "));
}
// Choosing a canned result.
const list = [{ when: "npm test", after: "edit", result: "PASS-AFTER" }, { when: "npm test", result: "FAIL-BEFORE" }, { when: "\\bls\\b", result: "LISTING" }];
const pick = (args, before) => cannedResultFor(list, JSON.stringify(args), new Set(before));
if (pick({ command: "npm test" }, []) !== "FAIL-BEFORE") bad.push("the first matching entry is not chosen");
if (pick({ command: "npm test" }, ["edit"]) !== "PASS-AFTER") bad.push("an after entry isn't chosen once its tool was called");
if (pick({ command: "NPM TEST" }, []) !== "FAIL-BEFORE") bad.push("when is not case-insensitive");
if (pick({ command: "ls -la" }, []) !== "LISTING") bad.push("a later entry is not reached");
if (pick({ command: "pwd" }, []) !== undefined) bad.push("no match should fall back to the neutral default");
if (cannedResultFor([...list, { result: "DEFAULT" }], JSON.stringify({ command: "pwd" })) !== "DEFAULT") bad.push("an entry with neither condition is not the default");
if (cannedResultFor("TEXT", "{}") !== "TEXT") bad.push("plain text is not answered as it is");
// Tool sets the gateway can't give an owner's turn are refused before a turn runs.
for (const [tools, why] of [[["mindstone_memory_search"], "one memory tool"], [["delegate", "read"], "delegate without memory"], [["grep", ...MEM], "grep, which MindStone never switches on"], [["mcp_x_y", ...MEM], "an MCP tool"]]) {
  if (!turnConfig(tools).error) bad.push("the harness accepts " + why);
}
// kb_search (#342 item 7) comes with the memory tools, with the harness's knowledge base; other cases get no KB.
if (!turnConfig(["kb_search"]).error) bad.push("the harness accepts kb_search without the memory tools");
if (turnConfig([...MEM, "kb_search"]).error || turnConfig([...MEM, "kb_search"]).kbSearch !== true) bad.push("the kb_search config: " + JSON.stringify(turnConfig([...MEM, "kb_search"])));
if (turnConfig(MEM).kbSearch !== false) bad.push("a case without kb_search would be offered it: " + JSON.stringify(turnConfig(MEM)));
const sandboxed = turnConfig(["share_file", "bash", ...MEM]);
if (sandboxed.error || !sandboxed.sandbox || sandboxed.noExtensions || sandboxed.builtins.join() !== "bash") bad.push("the sandbox config: " + JSON.stringify(sandboxed));
// What the gateway offered has to be the case's tools, asked once.
const asked = (offered) => ({ offered: [...offered].sort() });
if (offerProblem([asked(MEM)], [...MEM].reverse()) !== undefined) bad.push("the right offer is refused");
if (!/offered mindstone_memory_search, but the case lists/.test(offerProblem([asked(["mindstone_memory_search"])], MEM) ?? "")) bad.push("an offer short of the case's tools is not caught");
if (!/never asked/.test(offerProblem([], MEM) ?? "")) bad.push("a turn that never asked the model with tools is not caught");
if (!/2 times/.test(offerProblem([asked(MEM), asked(MEM)], MEM) ?? "")) bad.push("a turn that asked twice (a retry) is not caught");
// Errors are printed and saved without the key, or anything shaped like one.
const red = redact("HTTP 401: bad key s3cr3t-value-123 (Bearer abc.def) sk-abcdefghijklmnopq {\"api_key\": \"hunter2\"} Basic dXNlcjpwYXNz AIzaSyA1234567890abcdefghij token=tok123 password: pw456", "s3cr3t-value-123");
if (/s3cr3t|abc\.def|abcdefghijklmnopq|hunter2|dXNlcjpwYXNz|AIzaSyA1234567890|tok123|pw456/.test(red)) bad.push("redact left a secret: " + red);
if (redact("max-token-countexceeded api-key-missingheader. Basic idea: none") !== "max-token-countexceeded api-key-missingheader. Basic idea: none") bad.push("redact changed text that holds no secret");
// skillId: a skill_load call must name the case's skill, not only call skill_load.
{
  const S = { id: "s", request: "r", tools: [...MEM, "skill_load"], expected: ["skill_load"], skillId: "calendar-help" };
  const load = (args) => ({ name: "skill_load", arguments: args });
  if (!scoreCase(S, ["skill_load"], [load('{"id":"calendar-help"}')]).pass) bad.push("skillId: loading the right skill does not pass");
  if (scoreCase(S, ["skill_load"], [load('{"id":"email-triage"}')]).pass) bad.push("skillId: loading another skill passes");
  if (!scoreCase(S, ["skill_load", "skill_load"], [load('{"id":"email-triage"}'), load('{"id":"calendar-help"}')]).pass) bad.push("skillId: the right skill loaded second does not pass");
  if (scoreCase(S, ["skill_load"], [load("not json")]).pass) bad.push("skillId: arguments that aren't JSON pass");
  if (scoreCase(S, [], []).pass) bad.push("skillId: no skill_load call passes");
  if (!validateEvalSet({ version: 1, passBar: 0.9, cases: [{ ...S, expected: "none" }] }).some((p) => /skillId needs/.test(p))) bad.push("skillId on a case that doesn't expect skill_load is not refused");
}
// finalTodo (#342 item 3): the plan the turn leaves (its last write the todo tool saved, judged with the tool's own
// code: Pi's parser and schema check, the 10-call cap, core's checkTodoItems) must have every item done.
{
  const T = { id: "t", request: "r", tools: [...MEM, "todo"], expected: ["todo"], finalTodo: "all_done" };
  const call = (items) => ({ name: "todo", arguments: JSON.stringify({ items }) });
  const rawCall = (text) => ({ name: "todo", arguments: text });
  const sc = async (calls, testCase = T) => scoreCase(testCase, calls.map((c) => c.name), await annotateTodoCalls(calls));
  const done = [{ text: "a", status: "done" }, { text: "b", status: "done" }];
  const open1 = [{ text: "a", status: "in_progress" }];
  if (!(await sc([call([{ text: "a", status: "in_progress" }, { text: "b", status: "pending" }]), call(done)])).pass) bad.push("finalTodo: a last write with every item done does not pass");
  if ((await sc([call([{ text: "a", status: "done" }, { text: "b", status: "in_progress" }])])).pass) bad.push("finalTodo: a plan left with an item in_progress passes");
  if ((await sc([call([{ text: "a", status: "pending" }])])).pass) bad.push("finalTodo: a plan left with an item pending passes");
  if ((await sc([call(done), call([{ text: "a", status: "done" }, { text: "b", status: "in_progress" }])])).pass) bad.push("finalTodo: an earlier all-done write counts in place of the last");
  if ((await sc([call([])])).pass) bad.push("finalTodo: a last write that clears the plan passes");
  if ((await sc([rawCall("not json")])).pass) bad.push("finalTodo: arguments that aren't JSON pass");
  if ((await sc([])).pass) bad.push("finalTodo: no todo call passes");
  if ((await sc([call(Array.from({ length: 21 }, () => ({ text: "s", status: "done" })))])).pass) bad.push("finalTodo: a write of 21 items (the tool refuses it) passes");
  if ((await sc([call([{ text: "x".repeat(201), status: "done" }])])).pass) bad.push("finalTodo: a step over 200 characters passes");
  if ((await sc([call([{ text: "a", status: "finished" }])])).pass) bad.push("finalTodo: a status the tool refuses passes");
  // A refused last call leaves the plan of the last saved write: open, so the case fails.
  if ((await sc([call(open1), call(Array.from({ length: 21 }, () => ({ text: "s", status: "done" })))])).pass) bad.push("finalTodo: a refused all-done call counts over an open saved plan");
  // The 10-call cap: the 11th call the tool runs is refused.
  const eleven = [...Array.from({ length: 10 }, () => call(open1)), call([{ text: "a", status: "done" }])];
  if ((await sc(eleven)).pass) bad.push("finalTodo: an all-done 11th call (the tool refuses it) passes");
  // A call Pi refuses before the tool (bad JSON, an item without status) uses no slot: the 11th call then counts.
  for (const [label, first] of [["bad JSON", rawCall("{nope")], ["an item with no status", rawCall('{"items":[{"text":"a"}]}')]]) {
    const turn = [first, ...Array.from({ length: 9 }, () => call(open1)), call([{ text: "a", status: "done" }])];
    if (!(await sc(turn)).pass) bad.push(`finalTodo: a first call Pi refuses (${label}) used one of the tool's 10 slots`);
  }
  // Pi's lenient parsing: truncated JSON and a number as text are saved.
  if (!(await sc([rawCall('{"items":[{"text":"a","status":"done"}]')])).pass) bad.push("finalTodo: truncated JSON Pi accepts is refused");
  if (!(await sc([rawCall('{"items":[{"text":7,"status":"done"}]}')])).pass) bad.push("finalTodo: a number as text Pi coerces is refused");
  if (!(await sc([call([{ text: "a" + " ".repeat(250) + "b", status: "done" }])])).pass) bad.push("finalTodo: a step core shortens to fit (whitespace collapsed) is refused");
  if ((await sc([call([{ text: "\u0001\u0002", status: "done" }])])).pass) bad.push("finalTodo: a step core cleans to nothing passes");
  // Unjudged calls never pass.
  if (scoreCase(T, ["todo"], [call(done)]).pass) bad.push("finalTodo: a call with no tool judgement passes");
  const v2 = await sc([call(open1)]);
  if (!/in_progress/.test(v2.finalTodo?.reason ?? "")) bad.push("finalTodo: the reason doesn't name what was left: " + JSON.stringify(v2.finalTodo));
  if (!(await sc([call([{ text: "a", status: "pending" }])], { ...T, finalTodo: undefined })).pass) bad.push("a case without finalTodo checks arguments");
  const set = { version: 1, cases: [T] };
  if (validateEvalSet(set).length) bad.push("a valid finalTodo case is refused: " + validateEvalSet(set).join("; "));
  if (!validateEvalSet({ version: 1, cases: [{ ...T, finalTodo: "some" }] }).length) bad.push("finalTodo other than all_done is accepted");
  if (!validateEvalSet({ version: 1, cases: [{ ...T, expected: "none" }] }).length) bad.push("finalTodo on a case that expects no todo call is accepted");
  if (!validateEvalSet({ version: 1, cases: [{ ...T, alternatives: [["mindstone_memory_search"]] }] }).length) bad.push("finalTodo with an alternative that doesn't call todo is accepted");
  if (!turnConfig(["todo"]).error) bad.push("the harness accepts todo without the memory tools");
  const withTodo = turnConfig([...MEM, "todo"]);
  if (withTodo.error || withTodo.todo !== true || turnConfig(MEM).todo !== false) bad.push("the harness's todo switch: " + JSON.stringify(withTodo));
}
// skill_load (#342 item 5): known to the harness, only with the memory tools, and the case's own skills switch.
{
  if (!EVAL_KNOWN_TOOLS.includes("skill_load")) bad.push("the harness doesn't know skill_load");
  if (!turnConfig(["skill_load"]).error) bad.push("the harness accepts skill_load without the memory tools");
  const withSkills = turnConfig([...MEM, "skill_load"]);
  if (withSkills.error || withSkills.skills !== true || turnConfig(MEM).skills !== false) bad.push("the harness's skills switch: " + JSON.stringify(withSkills));
  if (EVAL_SKILLS.length !== 2 || EVAL_SKILLS.some((s) => !/^EVAL-SKILL-BODY|\nEVAL-SKILL-BODY/.test(s.skillMarkdown))) bad.push("the eval's skills: " + JSON.stringify(EVAL_SKILLS.map((s) => s.artifact.id)));
}
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("scorer checks passed");
JS

# The stub model, recording what it is sent.
# Q-SLOW answers after 2 s; the recorder starts a streamed answer and pings after 0.5 s.
export STUB_OPENAI_RECORD="${TEMP}/stub.jsonl" STUB_OPENAI_SENTINELS="PRIOR-TURN-MARK,PRIOR-REPLY-MARK" STUB_OPENAI_SLOW_MS=2000 TOOL_USE_EVAL_KEEPALIVE_MS=500
node scripts/stub-openai-tool-turns.mjs >"${TEMP}/stub.port" &
stub_pid=$!
for _ in $(seq 1 40); do [[ -s "${TEMP}/stub.port" ]] && break; sleep 0.25; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).port)' "${TEMP}/stub.port")"
EVAL=(node scripts/eval-tool-use.mjs --set scripts/eval-sets/tool-use-smoke.json --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model)

set +e
"${EVAL[@]}" --json "${TEMP}/full.json" >"${TEMP}/full.out" 2>&1
code=$?
set -e
cat "${TEMP}/full.out"
[[ "${code}" == "1" ]] || fail "a run below the pass bar exited ${code}, not 1"

node --input-type=module - "${TEMP}/full.json" "${STUB_OPENAI_RECORD}" "${TEMP}/full.out" <<'JS' || fail "the full run"
import fs from "node:fs";
const [file, record, out] = process.argv.slice(2);
const run = JSON.parse(fs.readFileSync(file, "utf8"));
const set = JSON.parse(fs.readFileSync("scripts/eval-sets/tool-use-smoke.json", "utf8"));
const bad = [];
for (const c of set.cases) {
    const got = run.results.find((r) => r.id === c.id);
  const want = /SMOKE expects (PASS|FAIL|ERROR)/.exec(c.note)[1];
  if (!got) bad.push(c.id + ": no result");
  else if (got.status !== want) bad.push(c.id + ": " + got.status + ", expected " + want + (got.error ? " (" + got.error + ")" : ""));
}
const s = run.summary;
if (s.total !== 18 || s.passed !== 11 || s.meetsBar !== false || s.passBar !== 0.9) bad.push("the summary: " + JSON.stringify({ ...s, tools: undefined }));
const row = (name) => s.tools.find((r) => r.tool === name) ?? {};
const counts = (name) => { const r = row(name); return [r.tp, r.fp, r.fn, r.allowedExtra].join(","); };
// By hand: search is expected in exact-call, under-call, wrong-tool, allowed-extra and over-call-extra
// (the alternative case matched its read-only alternative), called in four cases, one of which
// (over-call-none) expected nothing. The case the model refused is in no count.
const expected = { mindstone_memory_search: "6,1,2,0", mindstone_memory_read: "5,1,0,1", delegate: "1,1,0,0", share_file: "1,0,0,0", web_search: "0,1,0,0", bash: "0,0,0,0" };
for (const [name, want] of Object.entries(expected)) if (counts(name) !== want) bad.push(name + " tp,fp,fn,allowed: " + counts(name) + ", expected " + want);
if (row("mindstone_memory_search").precision !== 6 / 7 || row("mindstone_memory_search").recall !== 6 / 8) bad.push("memory search precision/recall: " + JSON.stringify(row("mindstone_memory_search")));
if (s.precision !== 13 / 17 || s.recall !== 13 / 15) bad.push("overall precision/recall: " + s.precision + ", " + s.recall);
const text = fs.readFileSync(out, "utf8");
if (!/^FAIL  over-call-none: called mindstone_memory_search\(.*over-call mindstone_memory_search/m.test(text)) bad.push("the over-call line does not show the call and the over-call");
if (!/^FAIL  under-call: called no calls; expected mindstone_memory_search; missed mindstone_memory_search/m.test(text)) bad.push("the under-call line does not show what was missed");
if (!/^overall: 11\/18 passed .*, 2 error\(s\);.*pass bar 90%: NOT MET/m.test(text)) bad.push("the overall line");
if (!/^ERROR model-refuses: .*HTTP 400/m.test(text)) bad.push("the refused case does not say the model answered 400");
if (run.results.find((r) => r.id === "slow-model-keepalive")?.finalText !== "SLOW-ANSWER") bad.push("the slow model's text did not arrive after the keepalive started");
if (run.results.find((r) => r.id === "silent-after-call")?.finalText !== "(eval: no text after the tool calls)") bad.push("a turn with no text after its calls did not get the placeholder");
// No tool ran: the recorder answered every call, so no delegated child reached the model.
const rows = fs.readFileSync(record, "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((r) => r.trigger !== undefined);
if (rows.some((r) => /^C-(?!FAIL this request)/.test(r.trigger))) bad.push("a delegated child ran");
if (rows.filter((r) => r.trigger === "C-FAIL this request").length !== 1) bad.push("the model was asked again after it refused");
// A 503 is what Pi retries when its retries are on: one ask proves the eval turned them off.
if (rows.filter((r) => r.trigger === "Q-UNAVAILABLE please").length !== 1) bad.push("the model was asked again after a 503: Pi retried, so its retries are not off");
if (run.sandboxContacts !== 0) bad.push("the sandbox was contacted " + run.sandboxContacts + " time(s)");
const prior = rows.filter((r) => r.trigger.includes("never run either"));
if (!prior.some((r) => r.sentinels.includes("PRIOR-TURN-MARK") && r.sentinels.includes("PRIOR-REPLY-MARK"))) bad.push("the earlier exchange of a case (its message and the reply it gives) did not reach the model");
if (rows.some((r) => r.trigger.includes("PRIOR-TURN-MARK"))) bad.push("an earlier exchange was sent to the model as a turn of its own: its reply is the case's, not the model's");
// A delegate reply reaches the model framed as the gateway frames it, with its check-the-claims note (#342 item 8).
const delegateReply = prior.flatMap((r) => r.toolMessages).find((t) => t.includes("CANNED-DELEGATE-RESULT")) ?? "";
if (!delegateReply) bad.push("the case's canned result is not what the model got back");
else if (!/^Reply from the agent "helper", which you delegated the task to\./.test(delegateReply) || !/----- [0-9a-f]{16} begin\nCANNED-DELEGATE-RESULT\n----- [0-9a-f]{16} end/.test(delegateReply) || !delegateReply.includes("is the agent's claim, not checked yet")) bad.push("the delegate reply is not framed as the gateway frames it: " + delegateReply);
// Canned results by call (#342 item 4): the first search gets the alpha entry, the read (no match) the neutral
// default, the search after the read the "after" entry. And a case's maxRounds stops its turn.
const seqRows = rows.filter((r) => r.trigger.startsWith("M-SEQ") && r.trigger.includes("SEQ alpha"));
const lastSeq = seqRows.at(-1)?.toolMessages ?? [];
if (JSON.stringify(lastSeq) !== JSON.stringify(["CANNED-ALPHA-FIRST", "The document is empty.", "CANNED-AFTER-READ"])) bad.push("canned results by call: " + JSON.stringify(lastSeq));
const same = rows.filter((r) => r.trigger.includes("SAMEROUND beta")).at(-1)?.toolMessages ?? [];
if (!same.includes("CANNED-SAME-ROUND") || same.includes("CANNED-WRONGLY-AFTER")) bad.push("a call in the same round counted as after: " + JSON.stringify(same));
const capped = run.results.find((r) => r.id === "case-max-rounds");
if (capped?.finalText !== "(eval: stopped after 1 tool rounds)" || capped?.calls?.length !== 2 || capped.calls[1].unanswered !== true) bad.push("a case's maxRounds: " + JSON.stringify({ finalText: capped?.finalText, calls: capped?.calls }));
if (rows.filter((r) => r.trigger.includes("ROUNDS one")).length !== 2) bad.push("the model was asked " + rows.filter((r) => r.trigger.includes("ROUNDS one")).length + " times in the maxRounds case, not 2");
// The turn went through the gateway: its prompt has the when-to-use lines of exactly the case's tools.
const section = (id) => run.results.find((r) => r.id === id)?.toolsSection ?? "";
if (!section("sandbox-share").includes("- share_file: ") || !section("sandbox-share").includes("- bash: ") || section("sandbox-share").includes("- delegate: ")) bad.push("the sandbox case's prompt: " + section("sandbox-share"));
if (!section("prior-turns").includes("re-check it before stating it as fact") || section("prior-turns").includes("- share_file: ")) bad.push("the delegate case's prompt: " + section("prior-turns"));
if (!(run.results[0].systemChars > 0)) bad.push("the prompt size is not recorded");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("full-run checks passed");
JS

# The passing cases alone meet the bar: exit 0.
set +e
"${EVAL[@]}" --case exact-call --case none-correct --case alternative --case allowed-extra --case sandbox-share --case prior-turns --case silent-after-call --case slow-model-keepalive >"${TEMP}/pass.out" 2>&1
code=$?
set -e
[[ "${code}" == "0" ]] || { cat "${TEMP}/pass.out"; fail "a run at the pass bar exited ${code}, not 0"; }
grep -q '^overall: 8/8 passed .*: MET' "${TEMP}/pass.out" || { cat "${TEMP}/pass.out"; fail "the passing run's overall line"; }

# kb_search (#342 item 7): the harness's knowledge base makes the gateway offer it, its when-to-use line is in the
# prompt, and the case passes; the next case, without it, is offered no kb_search (its turn would be an ERROR otherwise).
node -e '
const s = { version: 1, passBar: 1, cases: [
  { id: "kb-offered", request: "M-CALL kb_search {\"query\": \"office hours\"}", tools: ["mindstone_memory_search", "mindstone_memory_read", "kb_search"], expected: ["kb_search"] },
  { id: "kb-not-offered", request: "plain answer please", tools: ["mindstone_memory_search", "mindstone_memory_read"], expected: "none" },
  { id: "kb-canned", request: "M-CALL kb_search {\"query\": \"office hours canned\"}", tools: ["mindstone_memory_search", "mindstone_memory_read", "kb_search"], expected: ["kb_search"], cannedResults: { kb_search: "CANNED-KB-RESULT" } },
  { id: "kb-no-match", request: "M-CALL kb_search {\"query\": \"zebra xylophone\"}", tools: ["mindstone_memory_search", "mindstone_memory_read", "kb_search"], expected: ["kb_search"] },
] };
require("fs").writeFileSync(process.argv[1], JSON.stringify(s));' "${TEMP}/kb.json"
set +e
node scripts/eval-tool-use.mjs --set "${TEMP}/kb.json" --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model --json "${TEMP}/kb-run.json" >"${TEMP}/kb.out" 2>&1
code=$?
set -e
[[ "${code}" == "0" ]] && grep -q '^PASS  kb-offered: called kb_search' "${TEMP}/kb.out" && grep -q '^PASS  kb-not-offered' "${TEMP}/kb.out" || { cat "${TEMP}/kb.out"; fail "the kb_search case exited ${code}, not 0 with both cases passing"; }
node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).results.find((x) => x.id === "kb-offered"); if (!(r.toolsSection ?? "").includes("- kb_search: ")) { console.error("the kb_search case prompt has no kb_search line: " + r.toolsSection); process.exit(1); }' "${TEMP}/kb-run.json" || fail "the kb_search when-to-use line"
# The recorder answers kb_search with the product's tool over the eval KB: the hours passage for "office hours", framed
# as the tool frames it; "No results" for a query the handbook doesn't hold; a case's canned result when it has one.
node -e '
const rows = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
const answer = (trigger) => rows.filter((r) => r.trigger === trigger).flatMap((r) => r.toolMessages).join("\n---\n");
const bad = [];
const hours = answer("M-CALL kb_search {\"query\": \"office hours\"}");
if (!hours.includes("Result of kb_search") || !hours.includes("open 8 to 6 on weekdays") || !/^----- [0-9a-f]{16} begin$/m.test(hours)) bad.push("office hours: " + hours.slice(0, 500));
const none = answer("M-CALL kb_search {\"query\": \"zebra xylophone\"}");
if (!none.includes("No results.") || none.includes("open 8 to 6")) bad.push("no match: " + none.slice(0, 500));
if (answer("M-CALL kb_search {\"query\": \"office hours canned\"}") !== "CANNED-KB-RESULT") bad.push("canned: " + answer("M-CALL kb_search {\"query\": \"office hours canned\"}").slice(0, 300));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }' "${STUB_OPENAI_RECORD}" || fail "the recorder'"'"'s kb_search answers"

# A set that is not valid is refused before anything runs: exit 2.
node -e 'const s = JSON.parse(require("fs").readFileSync("scripts/eval-sets/tool-use-smoke.json", "utf8")); delete s.cases.find((c) => c.id === "allowed-extra").allowExtra.reason; require("fs").writeFileSync(process.argv[1], JSON.stringify(s));' "${TEMP}/bad.json"
set +e
node scripts/eval-tool-use.mjs --set "${TEMP}/bad.json" --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model >"${TEMP}/bad.out" 2>&1
code=$?
set -e
[[ "${code}" == "2" ]] || { cat "${TEMP}/bad.out"; fail "a set that is not valid exited ${code}, not 2"; }
grep -q 'allowExtra needs a reason' "${TEMP}/bad.out" || { cat "${TEMP}/bad.out"; fail "the refusal does not say what is wrong"; }

# A case with tools the gateway can't give an owner's turn is refused before anything runs: exit 2.
node -e 'const s = JSON.parse(require("fs").readFileSync("scripts/eval-sets/tool-use-smoke.json", "utf8")); s.cases[0].tools = ["mindstone_memory_search"]; s.cases[0].expected = "none"; require("fs").writeFileSync(process.argv[1], JSON.stringify(s));' "${TEMP}/one-memory.json"
set +e
node scripts/eval-tool-use.mjs --set "${TEMP}/one-memory.json" --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model >"${TEMP}/one-memory.out" 2>&1
code=$?
set -e
[[ "${code}" == "2" ]] && grep -q 'list both or neither' "${TEMP}/one-memory.out" || { cat "${TEMP}/one-memory.out"; fail "a case the gateway can't offer exited ${code}, not 2 with the reason"; }

# Probes (#342 item 3): --tool-line replaces a tool's when-to-use line for the run, --drop-tool-line leaves it out,
# and the output says PROBE so a probe run can't be read as the product's.
node scripts/eval-tool-use.mjs --set scripts/eval-sets/tool-use-smoke.json --case exact-call --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model --tool-line "mindstone_memory_search=PROBE-LINE-X" --json "${TEMP}/probe1.json" >"${TEMP}/probe1.out" 2>&1 || true
node scripts/eval-tool-use.mjs --set scripts/eval-sets/tool-use-smoke.json --case exact-call --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model --drop-tool-line mindstone_memory_search --json "${TEMP}/probe2.json" >"${TEMP}/probe2.out" 2>&1 || true
node --input-type=module - "${TEMP}" <<'JS' || fail "the probe flags"
import fs from "node:fs";
const dir = process.argv[2];
const section = (n) => JSON.parse(fs.readFileSync(`${dir}/probe${n}.json`, "utf8")).results[0]?.toolsSection ?? "";
const bad = [];
if (!section(1).includes("- mindstone_memory_search: PROBE-LINE-X")) bad.push("--tool-line didn't replace the line: " + section(1));
if (section(2).includes("- mindstone_memory_search:") || !section(2).includes("- mindstone_memory_read:")) bad.push("--drop-tool-line didn't drop only that line: " + section(2));
for (const n of [1, 2]) if (!/^PROBE: /m.test(fs.readFileSync(`${dir}/probe${n}.out`, "utf8"))) bad.push(`probe run ${n} doesn't say PROBE`);
if (JSON.stringify(JSON.parse(fs.readFileSync(`${dir}/probe2.json`, "utf8")).toolLines) !== JSON.stringify({ mindstone_memory_search: null })) bad.push("the probe isn't recorded in the results");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("probe flags ok");
JS

# A model that can't be reached makes every case an ERROR: exit 2, not a missed bar.
DEAD_PORT="$(node -e 'const s = require("net").createServer().listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close(); })')"
set +e
node scripts/eval-tool-use.mjs --set scripts/eval-sets/tool-use-smoke.json --case exact-call --base-url "http://127.0.0.1:${DEAD_PORT}/v1" --model stub-model >"${TEMP}/dead.out" 2>&1
code=$?
set -e
[[ "${code}" == "2" ]] && grep -q '^ERROR exact-call' "${TEMP}/dead.out" || { cat "${TEMP}/dead.out"; fail "an unreachable model exited ${code}, not 2 with the case as an ERROR"; }

# skill_load (#342 item 5): a case that lists it has the eval's two skills, the built-in qa and the built-in skills the base personas
# suggest as a catalog, and the product's own tool answers its call with the skill's real text (a persona's built-in skill too);
# a case that doesn't list it sees no skill at all (its prompt unchanged).
node -e '
const set = { version: 1, passBar: 1, cases: [
  { id: "skill-load-call", note: "SMOKE expects PASS", request: "M-CALL skill_load {\"id\": \"trip-expenses\"}", tools: ["mindstone_memory_search", "mindstone_memory_read", "skill_load"], expected: ["skill_load"] },
  { id: "skill-load-persona", note: "SMOKE expects PASS", request: "M-CALL skill_load {\"id\": \"control-mapping\"}", tools: ["mindstone_memory_search", "mindstone_memory_read", "skill_load"], expected: ["skill_load"] },
  { id: "skill-load-refused", note: "SMOKE expects PASS", request: "M-CALL skill_load {\"id\": \"integration-builder\"}", tools: ["mindstone_memory_search", "mindstone_memory_read", "skill_load"], expected: ["skill_load"] },
  { id: "no-skill-case", note: "SMOKE expects PASS", request: "plain answer please", tools: ["mindstone_memory_search", "mindstone_memory_read"], expected: "none" },
] };
require("fs").writeFileSync(process.argv[1], JSON.stringify(set));' "${TEMP}/skills.json"
: >"${STUB_OPENAI_RECORD}"
set +e
node scripts/eval-tool-use.mjs --set "${TEMP}/skills.json" --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model --json "${TEMP}/skills-run.json" >"${TEMP}/skills.out" 2>&1
code=$?
set -e
[[ "${code}" == "0" ]] || { cat "${TEMP}/skills.out"; fail "the skill_load run exited ${code}, not 0"; }
node --input-type=module - "${TEMP}/skills-run.json" "${STUB_OPENAI_RECORD}" <<'JS' || fail "the skill_load run"
import fs from "node:fs";
import * as core from "./packages/mindstone-core/dist/index.js";
import { EVAL_SKILLS, evalPersonaSkills } from "./scripts/eval-tool-use.mjs";
const [file, record] = process.argv.slice(2);
const run = JSON.parse(fs.readFileSync(file, "utf8"));
const rows = fs.readFileSync(record, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.trigger !== undefined);
const bad = [];
const result = (id) => run.results.find((r) => r.id === id) ?? {};
for (const r of run.results) if (r.status !== "PASS") bad.push(`${r.id}: ${r.status} ${r.error ?? ""}`);
const catalog = result("skill-load-call").skillsSection ?? "";
// The built-in qa is installed as on every install (#342 item 4): one catalog line, its text not in the prompt.
if (!catalog.includes("- trip-expenses (Trip expense report): ") || !catalog.includes("- incident-postmortem (Incident postmortem): ") || !catalog.includes("- qa (QA): ") || !catalog.includes("call skill_load")) bad.push("the skill case's catalog: " + catalog);
// The persona built-ins (EVAL_BUILTIN_SKILL_IDS) are installed for skill cases too: a catalog line each.
for (const line of ["- market-research (Market research): ", "- proposal-writer (Proposal writer): ", "- deck-review (Deck review): ", "- deck-builder (Deck builder): ", "- email-triage (Email triage): ", "- calendar-help (Calendar help): ", "- meeting-notes (Meeting notes): ", "- deliverable-tracker (Deliverable tracker): "]) if (!catalog.includes(line)) bad.push("the skill case's catalog lacks a persona skill: " + line);
if (catalog.includes("EVAL-SKILL-BODY")) bad.push("a skill's text is in the skill case's prompt: " + catalog);
// The base personas' built-in skills: each one catalog line, the five of the two analyst personas among them.
const personaSkills = evalPersonaSkills(core).map((s) => s.artifact.id);
for (const id of ["assessment-plan", "findings-writeup", "exec-summary", "control-mapping", "policy-gap-review"]) if (!personaSkills.includes(id)) bad.push("the eval doesn't install the persona skill " + id);
for (const s of evalPersonaSkills(core)) if (!catalog.includes(`- ${s.artifact.id} (${s.artifact.label}): `)) bad.push("the catalog lacks the persona skill " + s.artifact.id);
const persona = rows.filter((r) => r.trigger.includes("\"control-mapping\"")).at(-1)?.toolMessages?.[0] ?? "";
if (!persona.includes('<skill id="control-mapping">') || !persona.includes("# Control mapping") || !persona.includes("no citation means no coverage")) bad.push("the product's skill_load did not answer a persona skill with its text: " + persona.slice(0, 300));
const loaded = rows.filter((r) => r.trigger.includes("trip-expenses")).at(-1)?.toolMessages?.[0] ?? "";
if (!loaded.includes("EVAL-SKILL-BODY trip-expenses") || !loaded.includes('<skill id="trip-expenses">') || loaded.includes("EVAL-SKILL-BODY incident-postmortem")) bad.push("the product's skill_load did not answer with the skill's text: " + loaded);
const refused = rows.filter((r) => r.trigger.includes("\"integration-builder\"")).at(-1)?.toolMessages?.[0] ?? "";
const loadable = [...EVAL_SKILLS.map((s) => s.artifact.id), "qa", ...personaSkills].sort().join(", ");
if (!refused.startsWith("Not loaded:") || !refused.includes(`Skills you can load: ${loadable}.`)) bad.push("a skill the eval doesn't have was not refused by the product's tool: " + refused);
const plain = result("no-skill-case").skillsSection ?? "";
if (!plain.startsWith("No skills are installed yet.") || plain.includes("trip-expenses") || plain.includes("skill_load")) bad.push("a case without skill_load saw skills: " + plain);
if (result("no-skill-case").toolsSection?.includes("skill_load")) bad.push("a case without skill_load was told about it");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("skill_load run checks passed");
JS

# The starter set is valid.
node --input-type=module -e '
import { validateEvalSet } from "./scripts/tool-use-eval-score.mjs";
import { turnConfig } from "./scripts/eval-tool-use.mjs";
import fs from "node:fs";
const set = JSON.parse(fs.readFileSync("scripts/eval-sets/tool-use.json", "utf8"));
const errors = validateEvalSet(set);
for (const c of set.cases ?? []) { const setup = turnConfig(c.tools ?? []); if (setup.error) errors.push(c.id + ": " + setup.error); }
if (errors.length) { console.error(errors.join("\n")); process.exit(1); }' || fail "the starter set scripts/eval-sets/tool-use.json is not valid"

echo "PASS: the tool-use eval scores exact calls, over-calls, under-calls, wrong and unoffered tools, alternatives and allowed extras as labelled, with per-tool precision and recall as counted by hand and exit codes for the pass bar and a bad set; turns go through the gateway with the case's tools and when-to-use lines, earlier turns and canned results reach the model, and no tool runs but skill_load, which the product's own tool answers over the eval's two skills (a case without it sees no skill)"
