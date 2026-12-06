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
import { aggregate, scoreCase, validateEvalSet } from "./scripts/tool-use-eval-score.mjs";
import { offerProblem, redact, turnConfig } from "./scripts/eval-tool-use.mjs";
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
// Tool sets the gateway can't give an owner's turn are refused before a turn runs.
for (const [tools, why] of [[["mindstone_memory_search"], "one memory tool"], [["delegate", "read"], "delegate without memory"], [["grep", ...MEM], "grep, which MindStone never switches on"], [["mcp_x_y", ...MEM], "an MCP tool"]]) {
  if (!turnConfig(tools).error) bad.push("the harness accepts " + why);
}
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
// finalTodo (#342 item 3): the turn's last todo call must leave every item done; anything else fails the case.
{
  const T = { id: "t", request: "r", tools: [...MEM, "todo"], expected: ["todo"], finalTodo: "all_done" };
  const call = (items) => ({ name: "todo", arguments: JSON.stringify({ items }) });
  const done = [{ text: "a", status: "done" }, { text: "b", status: "done" }];
  if (!scoreCase(T, ["todo", "todo"], [call([{ text: "a", status: "in_progress" }, { text: "b", status: "pending" }]), call(done)]).pass) bad.push("finalTodo: a last call with every item done does not pass");
  if (scoreCase(T, ["todo"], [call([{ text: "a", status: "done" }, { text: "b", status: "in_progress" }])]).pass) bad.push("finalTodo: a last call leaving an item in_progress passes");
  if (scoreCase(T, ["todo"], [call([{ text: "a", status: "pending" }])]).pass) bad.push("finalTodo: a last call leaving an item pending passes");
  if (scoreCase(T, ["todo", "todo"], [call(done), call([{ text: "a", status: "done" }, { text: "b", status: "in_progress" }])]).pass) bad.push("finalTodo: an earlier all-done call counts in place of the last");
  if (scoreCase(T, ["todo"], [call([])]).pass) bad.push("finalTodo: a last call that clears the plan passes");
  if (scoreCase(T, ["todo"], [{ name: "todo", arguments: "not json" }]).pass) bad.push("finalTodo: arguments that aren't JSON pass");
  if (scoreCase(T, [], []).pass) bad.push("finalTodo: no todo call passes");
  if (scoreCase(T, ["todo"], [call(Array.from({ length: 21 }, () => ({ text: "s", status: "done" })))]).pass) bad.push("finalTodo: a last call of 21 items (the tool refuses it) passes");
  if (scoreCase(T, ["todo"], [call([{ text: "x".repeat(201), status: "done" }])]).pass) bad.push("finalTodo: a last call with a step over 200 characters passes");
  if (scoreCase(T, ["todo"], [call([{ text: "a", status: "finished" }])]).pass) bad.push("finalTodo: a status the tool refuses passes");
  const eleven = [...Array.from({ length: 10 }, () => call([{ text: "a", status: "in_progress" }])), call([{ text: "a", status: "done" }])];
  if (scoreCase(T, eleven.map(() => "todo"), eleven).pass) bad.push("finalTodo: an all-done 11th call (the tool refuses it) passes");
  if (!scoreCase(T, ["todo"], [call([{ text: "a" + " ".repeat(250) + "b", status: "done" }])]).pass) bad.push("finalTodo: a step core shortens to fit (whitespace collapsed) is refused");
  if (scoreCase(T, ["todo"], [call([{ text: "\u0001\u0002", status: "done" }])]).pass) bad.push("finalTodo: a step core cleans to nothing passes");
  const v2 = scoreCase(T, ["todo"], [call([{ text: "a", status: "in_progress" }])]);
  if (!/in_progress/.test(v2.finalTodo?.reason ?? "")) bad.push("finalTodo: the reason doesn't name what was left: " + JSON.stringify(v2.finalTodo));
  if (!scoreCase({ ...T, finalTodo: undefined }, ["todo"], [call([{ text: "a", status: "pending" }])]).pass) bad.push("a case without finalTodo checks arguments");
  const set = { version: 1, cases: [T] };
  if (validateEvalSet(set).length) bad.push("a valid finalTodo case is refused: " + validateEvalSet(set).join("; "));
  if (!validateEvalSet({ version: 1, cases: [{ ...T, finalTodo: "some" }] }).length) bad.push("finalTodo other than all_done is accepted");
  if (!validateEvalSet({ version: 1, cases: [{ ...T, expected: "none" }] }).length) bad.push("finalTodo on a case that expects no todo call is accepted");
  if (!validateEvalSet({ version: 1, cases: [{ ...T, alternatives: [["mindstone_memory_search"]] }] }).length) bad.push("finalTodo with an alternative that doesn't call todo is accepted");
  if (!turnConfig(["todo"]).error) bad.push("the harness accepts todo without the memory tools");
  const withTodo = turnConfig([...MEM, "todo"]);
  if (withTodo.error || withTodo.todo !== true || turnConfig(MEM).todo !== false) bad.push("the harness's todo switch: " + JSON.stringify(withTodo));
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
if (s.total !== 15 || s.passed !== 8 || s.meetsBar !== false || s.passBar !== 0.9) bad.push("the summary: " + JSON.stringify({ ...s, tools: undefined }));
const row = (name) => s.tools.find((r) => r.tool === name) ?? {};
const counts = (name) => { const r = row(name); return [r.tp, r.fp, r.fn, r.allowedExtra].join(","); };
// By hand: search is expected in exact-call, under-call, wrong-tool, allowed-extra and over-call-extra
// (the alternative case matched its read-only alternative), called in four cases, one of which
// (over-call-none) expected nothing. The case the model refused is in no count.
const expected = { mindstone_memory_search: "3,1,2,0", mindstone_memory_read: "2,1,0,1", delegate: "1,1,0,0", share_file: "1,0,0,0", web_search: "0,1,0,0", bash: "0,0,0,0" };
for (const [name, want] of Object.entries(expected)) if (counts(name) !== want) bad.push(name + " tp,fp,fn,allowed: " + counts(name) + ", expected " + want);
if (row("mindstone_memory_search").precision !== 0.75 || row("mindstone_memory_search").recall !== 0.6) bad.push("memory search precision/recall: " + JSON.stringify(row("mindstone_memory_search")));
if (s.precision !== 7 / 11 || s.recall !== 7 / 9) bad.push("overall precision/recall: " + s.precision + ", " + s.recall);
const text = fs.readFileSync(out, "utf8");
if (!/^FAIL  over-call-none: called mindstone_memory_search\(.*over-call mindstone_memory_search/m.test(text)) bad.push("the over-call line does not show the call and the over-call");
if (!/^FAIL  under-call: called no calls; expected mindstone_memory_search; missed mindstone_memory_search/m.test(text)) bad.push("the under-call line does not show what was missed");
if (!/^overall: 8\/15 passed .*, 2 error\(s\);.*pass bar 90%: NOT MET/m.test(text)) bad.push("the overall line");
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
if (!prior.some((r) => r.toolMessages.includes("CANNED-DELEGATE-RESULT"))) bad.push("the case's canned result is not what the model got back");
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

# A model that can't be reached makes every case an ERROR: exit 2, not a missed bar.
DEAD_PORT="$(node -e 'const s = require("net").createServer().listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close(); })')"
set +e
node scripts/eval-tool-use.mjs --set scripts/eval-sets/tool-use-smoke.json --case exact-call --base-url "http://127.0.0.1:${DEAD_PORT}/v1" --model stub-model >"${TEMP}/dead.out" 2>&1
code=$?
set -e
[[ "${code}" == "2" ]] && grep -q '^ERROR exact-call' "${TEMP}/dead.out" || { cat "${TEMP}/dead.out"; fail "an unreachable model exited ${code}, not 2 with the case as an ERROR"; }

# The starter set is valid.
node --input-type=module -e '
import { validateEvalSet } from "./scripts/tool-use-eval-score.mjs";
import { turnConfig } from "./scripts/eval-tool-use.mjs";
import fs from "node:fs";
const set = JSON.parse(fs.readFileSync("scripts/eval-sets/tool-use.json", "utf8"));
const errors = validateEvalSet(set);
for (const c of set.cases ?? []) { const setup = turnConfig(c.tools ?? []); if (setup.error) errors.push(c.id + ": " + setup.error); }
if (errors.length) { console.error(errors.join("\n")); process.exit(1); }' || fail "the starter set scripts/eval-sets/tool-use.json is not valid"

echo "PASS: the tool-use eval scores exact calls, over-calls, under-calls, wrong and unoffered tools, alternatives and allowed extras as labelled, with per-tool precision and recall as counted by hand and exit codes for the pass bar and a bad set; turns go through the gateway with the case's tools and when-to-use lines, earlier turns and canned results reach the model, and no tool runs"
