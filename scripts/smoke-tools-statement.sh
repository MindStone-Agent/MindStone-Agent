#!/usr/bin/env bash
# Tools statement smoke: every Pi-session turn is told exactly which tools it has.
#   - a regular Console user's turn has no tools: the prompt says so, names none, points to an
#     administrator, describes no coding agent and no working directory; no tool definitions are sent
#   - an admin's (owner's) turn names exactly the tools it was given, and no longer says the agent
#     runs commands or may have other tools; the same with the MindStone adapter loaded, which
#     replaces the prompt with its own rendering
#   - an owner with no tools is told so as the owner: an admin can enable them in the Console, no setting names
#   - with no tools, the agent is told to bring up a limit only when a request needs it
#   - the statement is built from the session's real tool list
#   - each known tool of the turn, and only those, gets a short when-to-use line (#342)
#   - a Console turn is told to build the working thing when asked for something to use (#902): with write and
#     share_file, one self-contained file it checks and shares; with write alone on the owner's turn, the file and its
#     path; anything else (write without share_file on anyone else's turn included), one page in the reply.
#     No other surface gets those lines (a connector such as Teams or email, the webchat page's REST turn, a request
#     with no Console headers, the CLI): their statement is exactly what it was before
# A stub OpenAI-compatible provider on base+50 records what the model is sent; the gateway is on base+49.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-tools-statement-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 49))"
STUB_PORT="$((SMOKE_PORT_BASE + 50))"
cleanup() {
  for pid in "${gateway_pid:-}" "${stub_pid:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
cd "${PROJECT_ROOT}"
echo "== Tools statement smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
mkdir -p "${TEMP_RUNTIME}/stub-pi-agent" "${TEMP_RUNTIME}/work"
fail() { echo "FAIL: $*" >&2; tail -n 20 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }

# The statement on its own.
node --input-type=module <<'JS' || fail "the tools statement"
import { NO_TOOLS_PREAMBLE, PI_DEFAULT_PREAMBLE, PI_OTHER_TOOLS_LINE, TOOLS_PREAMBLE, TOOL_WHEN_TO_USE, createMindStoneToolsStatementExtension, toolsStatement } from "./packages/mindstone-gateway/dist/pi-tools-statement-extension.js";
import { piSessionRunnerOptions } from "./packages/mindstone-gateway/dist/index.js";
import fs from "node:fs";
const bad = [];
// Whose turn it is: only a turn that isn't the owner's says so. Unset is the owner (the CLI, the terminal UI).
const piConfig = { routing: { mode: "pi-session", pi: { gatewayBuiltinTools: ["read"] } } };
if (piSessionRunnerOptions(piConfig, "owner").ownerTurn === false) bad.push("an owner turn is marked as not the owner's");
for (const [audience, tools] of [["non_owner", false], ["non_owner", true], ["tenant", false], ["tenant", true]]) {
  if (piSessionRunnerOptions(piConfig, audience, tools).ownerTurn !== false) bad.push("a " + audience + " turn (tools " + tools + ") is not marked as not the owner's");
}
// The two sentences taken out of Pi's prompt are the ones Pi really writes.
const piSource = fs.readFileSync("vendor/pi/packages/coding-agent/src/core/system-prompt.ts", "utf8");
if (!piSource.includes(PI_DEFAULT_PREAMBLE) || !piSource.includes(PI_OTHER_TOOLS_LINE)) bad.push("Pi's prompt no longer has the sentences this replaces: update PI_DEFAULT_PREAMBLE / PI_OTHER_TOOLS_LINE");
const none = toolsStatement([], { owner: false });
if (!none.includes("You have no tools") || /exactly these/.test(none)) bad.push("no tools: " + none);
if (!none.includes("they can ask an administrator of this MindStone install") || !none.includes("Do not tell the user how to turn tools on")) bad.push("a turn with no tools is not told to point to an administrator, without setup advice");
if (/Do not suggest commands/.test(none) || !none.includes("Answer questions as usual")) bad.push("the no-tools text reads as a ban on ordinary answers");
const ownerNone = toolsStatement([]);
if (!ownerNone.includes("You have no tools") || !ownerNone.includes("This conversation is the owner's") || ownerNone.includes("they can ask an administrator")) bad.push("an owner with no tools gets the other audience's text: " + ownerNone);
// The agent repeats this text to the user: an owner gets a short pointer to the Console, never a setting's name.
if (/routing\.|builtinTools|gatewayBuiltinTools|MCP servers page|config/i.test(ownerNone)) bad.push("the owner's no-tools text names settings, which the agent repeats to the user: " + ownerNone);
if (!ownerNone.includes("an admin can enable it in the MindStone Console")) bad.push("the owner is not told an admin can enable tools in the Console: " + ownerNone);
// Neither audience is to open an ordinary answer ("Who are you?", "Hi!") with its tool setup.
for (const [who, text] of [["owner", ownerNone], ["non-owner", none]]) {
  if (!text.includes("Bring up a limit only when the user asks for something that needs it")) bad.push("the " + who + "'s no-tools text does not keep the tool setup out of answers that don't need it: " + text);
}
// #902, build the usable thing: every turn is told to make the working thing when asked for something to use, in
// the form its tools allow (a file it checks and shares, or one page in the reply), with a short reply and checked
// facts. The rows read the text as the model gets it, not the constants, so a changed constant is caught too.
const buildCases = {
  "an owner with no tools": [[], {}],
  "a turn with no tools that isn't the owner's": [[], { owner: false }],
  "a User agent's turn (memory and todo, no file tools)": [["mindstone_memory_search", "mindstone_memory_read", "todo", "memory_save"], { owner: false }],
  "a turn with share_file but no write": [["read", "share_file"], {}],
  "the sandbox's tools": [["bash", "edit", "read", "share_file", "write"], {}],
  "write on the server, no share_file": [["read", "write"], {}],
  "write without share_file, not the owner's": [["read", "write"], { owner: false }],
};
// A Console turn (build: true) gets the build lines; any other surface's statement is exactly what it was.
const buildTurns = Object.fromEntries(Object.entries(buildCases).map(([who, [tools, options]]) => [who, toolsStatement(tools, { ...options, build: true })]));
const TRIGGER = "When the user asks you to create something they'll use (a tracker, calculator, form, game, planner), build the working thing, not a description of it.";
const FILE = "Write it as one self-contained file: an interactive HTML page when it is meant to be clicked or filled in, with its CSS and script inside it and nothing loaded from outside. Run what you can to check it.";
const INLINE = "Give one complete, self-contained HTML page in a single ```html block in your reply (its CSS and script inside it, nothing loaded from outside), then one line on saving it as a .html file and opening it in a browser.";
const count = (text, part) => text.split(part).length - 1;
for (const [who, text] of Object.entries(buildTurns)) {
  if (count(text, TRIGGER) !== 1) bad.push("B1 every turn is told to build the working thing, once: " + who + ": " + text);
  if (count(text, "Leave details the user didn't give (names, sizes) editable in it instead of asking first, and don't answer with a text version instead.") !== 1) bad.push("B1 every turn fills gaps instead of asking, with no text version instead: " + who);
  if (count(text, "Keep the reply short: what you made and how to use it, not the steps you took.") !== 1) bad.push("B1 every turn keeps the reply short: " + who);
  if (count(text, "Check counts, arithmetic and rules before you state them.") !== 1) bad.push("B7 every turn checks counts and rules before stating them: " + who);
  if (text.includes("When to use them.") && text.indexOf(TRIGGER) < text.indexOf("When to use them.")) bad.push("B1 the build lines come after the when-to-use lines: " + who);
}
{
  const text = buildTurns["the sandbox's tools"];
  if (count(text, FILE) !== 1 || text.includes(INLINE)) bad.push("B2 a turn with write builds one self-contained file, not a page in the reply: the sandbox's tools: " + text);
  if (!text.includes(FILE + " Then give it to the user with share_file.")) bad.push("B2 with share_file, the file is shared with it: " + text);
}
// Write without share_file (Hearth's ruling on #904): on the owner's own turn (tools on the server, which the owner
// can reach) the file and its path; on anyone else's turn (a User agent before it can share, another person) a file
// would be out of their reach, so the page goes in the reply.
{
  const text = buildTurns["write on the server, no share_file"];
  if (count(text, FILE + " Then tell the user where you saved it.") !== 1 || text.includes(INLINE) || text.includes("Then give it to the user with share_file.")) bad.push("B3 the owner with write alone gets the file and its path: " + text);
}
{
  const text = buildTurns["write without share_file, not the owner's"];
  if (count(text, TRIGGER + " " + INLINE) !== 1 || text.includes(FILE) || /Then give it to the user with share_file|where you saved it/.test(text)) bad.push("B3b write without share_file on a turn that isn't the owner's gives the page in the reply: " + text);
}
for (const who of ["an owner with no tools", "a turn with no tools that isn't the owner's", "a User agent's turn (memory and todo, no file tools)", "a turn with share_file but no write"]) {
  const text = buildTurns[who];
  if (count(text, TRIGGER + " " + INLINE) !== 1 || text.includes(FILE) || /Then give it to the user with share_file|where you saved it/.test(text)) bad.push("B4 a turn without write gives one self-contained page in the reply: " + who + ": " + text);
}
// The wording names no test case (Hearth's ruling on #902): its examples are kinds of things, not the litmus's task.
const buildText = Object.values(buildTurns).join("\n").split("\n").filter((line) => line.includes("create something they'll use") || line.startsWith("Leave details")).join("\n");
if (/bracket|tournament|pool|elimination|seed/i.test(buildText)) bad.push("B5 the build lines name no test case: " + buildText);
// Examples of interactive things only (Hearth's ruling): a schedule or a checklist is fine as text.
if (/schedule|checklist/i.test(buildText)) bad.push("B5 the build lines' examples include a schedule or a checklist: " + buildText);
for (const [who, text] of Object.entries(buildTurns)) {
  const lines = text.split("\n").filter((line) => line.startsWith(TRIGGER) || line.startsWith("Leave details"));
  const size = lines.join("\n").length;
  if (lines.length !== 2 || size > 720) bad.push("B6 the build lines are two lines of at most 720 characters: " + who + ": " + lines.length + " lines, " + size);
}
const TRIGGER_START = "When the user asks you to create something they'll use";
for (const [who, [tools, options]] of Object.entries(buildCases)) {
  for (const [how, text] of [["no build option", toolsStatement(tools, options)], ["build false", toolsStatement(tools, { ...options, build: false })]]) {
    const withBuild = buildTurns[who].split("\n").filter((line) => !line.startsWith(TRIGGER_START) && !line.startsWith("Leave details")).join("\n");
    if (text.includes(TRIGGER_START) || text.includes("Leave details the user didn't give") || text !== withBuild) bad.push("B9 a turn that isn't the Console's gets no build lines, and otherwise the same text: " + who + " (" + how + "): " + text);
  }
}
// The runner passes the mark on only for a Console turn, whoever's turn it is.
const consoleConfig = { routing: { mode: "pi-session", pi: { gatewayBuiltinTools: ["read"] } } };
for (const [audience, tools] of [["owner", false], ["non_owner", false], ["non_owner", true]]) {
  if (piSessionRunnerOptions(consoleConfig, audience, tools, { consoleTurn: true }).consoleTurn !== true) bad.push("B10 a Console turn's runner isn't told it is one: " + audience + ", tools " + tools);
  if (piSessionRunnerOptions(consoleConfig, audience, tools).consoleTurn !== undefined || piSessionRunnerOptions(consoleConfig, audience, tools, { sessionKey: "k" }).consoleTurn !== undefined) bad.push("B10 a turn that isn't the Console's is told it is: " + audience + ", tools " + tools);
}
// Only the Console entry point marks a turn, and the CLI's runners never do (the terminal chat and the terminal UI).
const gatewaySource = fs.readFileSync("packages/mindstone-gateway/src/index.ts", "utf8");
// The mark is set once, and that once is inside consoleTurnCaller: its body, from its signature to its closing brace.
const callerStart = gatewaySource.indexOf("function consoleTurnCaller(");
const callerBody = callerStart < 0 ? "" : gatewaySource.slice(callerStart, gatewaySource.indexOf("\n}\n", callerStart) + 3);
if ((gatewaySource.match(/\[CONSOLE_TURN_METADATA_KEY\]: CONSOLE_TURN_TOKEN/g) || []).length !== 1 || !/\[CONSOLE_TURN_METADATA_KEY\]: CONSOLE_TURN_TOKEN/.test(callerBody)) bad.push("B11 the Console turn mark is set somewhere other than the Console entry point, or in more than one place");
for (const file of ["packages/mindstone-cli/src/index.ts", "packages/mindstone-cli/src/tui.ts"]) if (/consoleTurn/.test(fs.readFileSync(file, "utf8"))) bad.push("B11 the CLI marks its turns as the Console's: " + file);
if (!TOOL_WHEN_TO_USE.write.includes("or they ask you to create something they'll use") || !TOOL_WHEN_TO_USE.share_file.includes("or when you built something for them")) bad.push("B8 write and share_file are told they serve a thing built for the user: " + TOOL_WHEN_TO_USE.write + " | " + TOOL_WHEN_TO_USE.share_file);
const some = toolsStatement(["read", "mcp_docs_search", "read", "bad name", "x".repeat(65)]);
if (!some.includes("exactly these: mcp_docs_search, read.") || some.includes("bad name") || some.includes("xxxx")) bad.push("the list is not the valid names, once each, sorted: " + some);
if (!some.includes("No other tool exists here.")) bad.push("a turn with tools is not told there are no others");
if (!some.includes("outside server") || toolsStatement(["read", "memory_x"]).includes("outside server")) bad.push("the outside-server line does not follow the mcp_ tools");
// When to use each tool (#342): a line for each known tool of the turn, and none for a tool it doesn't have.
const guided = toolsStatement(["mindstone_memory_search", "delegate"]);
if (!guided.includes("When to use them.") || !guided.includes("- mindstone_memory_search: search before you answer or act on anything about the owner")) bad.push("memory search has no when-to-use line: " + guided);
if (!guided.includes("- delegate: ") || !guided.includes("Treat its result as a hypothesis: re-check it before stating it as fact.")) bad.push("delegate is not told to re-check a child's result: " + guided);
if (/- (share_file|bash|read|write|edit|mindstone_memory_read): |mcp_ tools/.test(guided)) bad.push("a when-to-use line for a tool the turn doesn't have: " + guided);
if (!guided.includes("No other tool exists here.") || !guided.includes("an administrator of this MindStone install decides")) bad.push("the guidance pushed out a safety line: " + guided);
if (!some.includes("- read: ") || !some.includes("- mcp_ tools: ") || some.includes("- mindstone_memory_search: ")) bad.push("the lines do not follow the turn's tools: " + some);
if (toolsStatement(["custom_tool"]).includes("When to use") || toolsStatement([]).includes("When to use") || toolsStatement([], { owner: false }).includes("When to use")) bad.push("a turn with no known tool has a when-to-use section");
for (const [name, line] of Object.entries(TOOL_WHEN_TO_USE)) {
  const text = toolsStatement([name]);
  if ((text.match(new RegExp("^- " + name + ": ", "gm")) || []).length !== 1) bad.push(name + " does not get exactly one when-to-use line");
  if (line.length > 200) bad.push(name + "'s when-to-use line is longer than 200 characters: keep the prompt short");
}
// A handler run: options as Pi gives them, with the prompt rendered from them as Pi renders it.
const CONTEXT = "<addendum>\nIDENTITY keep this.\n<cwd>\nNOT-THE-CWD-SECTION rules that must stay.\nMORE-RULES stay too.\n</addendum>";
const piPrompt = (o) => [o.customPrompt ?? PI_DEFAULT_PREAMBLE, ...(o.customPrompt ? [] : ["<tools>\n- read: Read a file\n\n" + PI_OTHER_TOOLS_LINE + "\n</tools>"]), CONTEXT, "<cwd>\n/srv/internal/path\n</cwd>", ...Object.entries(o.sections).map(([k, v]) => "<" + k + ">\n" + v + "\n</" + k + ">")].join("\n\n");
const run = (active, extra = {}, statementOptions = {}) => {
  let handler;
  createMindStoneToolsStatementExtension(statementOptions)({ on: (_event, h) => { handler = h; }, getActiveTools: active });
  const options = { sections: {}, selectedTools: ["write"], cwd: "/srv/internal/path", ...extra };
  const event = { type: "before_agent_start", systemPromptOptions: options, get systemPrompt() { return options.forceSystemPrompt ?? piPrompt(options); } };
  return { result: handler(event), options };
};
let out = run(() => []);
if (!out.result.systemPrompt.startsWith(NO_TOOLS_PREAMBLE) || !out.result.systemPrompt.includes("You have no tools")) bad.push("a turn with no tools does not get the plain preamble and the statement");
if (/<cwd>\n\/srv|\/srv\/internal\/path/.test(out.result.systemPrompt)) bad.push("a turn with no tools is told the working directory");
if (!out.result.systemPrompt.includes("NOT-THE-CWD-SECTION rules that must stay.\nMORE-RULES stay too.\n</addendum>\n\n<available_tools>\n")) bad.push("taking the working directory out took context with it, or left a gap: " + out.result.systemPrompt);
// The same lines quoted in the context: the copy taken out is the one Pi wrote, after it.
out = run(() => [], { customPrompt: "OWN PROMPT.\n\n<cwd>\n/srv/internal/path\n</cwd>\nQUOTED-COPY-STAYS" });
if (!out.result.systemPrompt.includes("<cwd>\n/srv/internal/path\n</cwd>\nQUOTED-COPY-STAYS") || (out.result.systemPrompt.match(/\/srv\/internal\/path/g) || []).length !== 1) bad.push("a quoted copy of the section was removed in place of the one Pi wrote: " + out.result.systemPrompt);
// Names that can't be shown count as no tools, everywhere.
out = run(() => ["bad name", "x".repeat(65)]);
if (!out.result.systemPrompt.startsWith(NO_TOOLS_PREAMBLE) || !out.result.systemPrompt.includes("You have no tools") || out.result.systemPrompt.includes("exactly these")) bad.push("tools with unusable names are not treated as none throughout");
out = run(() => ["read"]);
if (!out.result.systemPrompt.startsWith(TOOLS_PREAMBLE) || !out.result.systemPrompt.includes("exactly these: read.")) bad.push("a turn with tools does not get its preamble and its tools: " + out.result.systemPrompt);
if (out.result.systemPrompt.includes(PI_OTHER_TOOLS_LINE) || out.result.systemPrompt.includes("executing commands")) bad.push("a turn with tools still carries Pi's lines about other tools and running commands");
if (!out.result.systemPrompt.includes("/srv/internal/path") || !out.result.systemPrompt.includes("- read: Read a file")) bad.push("a turn with tools lost its working directory or Pi's tool notes");
const OWN = "The install's own prompt. Unlike pi, whose prompt says: " + PI_DEFAULT_PREAMBLE + " And: " + PI_OTHER_TOOLS_LINE + " END-OWN";
out = run(() => [], { customPrompt: OWN });
if (!out.result.systemPrompt.startsWith(OWN)) bad.push("an install's own system prompt was changed: " + out.result.systemPrompt.slice(0, 300));
out = run(() => ["read"], { customPrompt: OWN });
if (!out.result.systemPrompt.startsWith(OWN)) bad.push("an install's own system prompt was changed on a turn with tools");
out = run(undefined);
if (!out.result.systemPrompt.includes("exactly these: write.")) bad.push("without the session's list, the prompt's own tool list is not used");
out = run(() => { throw new Error("stale"); });
if (!out.result.systemPrompt.includes("exactly these: write.")) bad.push("a failing tool lookup broke the statement");
// An earlier handler replaced the prompt (the MindStone adapter does): the statement still reaches the model, once.
out = run(() => ["read", "mindstone_memory_search"], { forceSystemPrompt: piPrompt({ sections: {} }) + "\n\nIDENTITY-TEXT-FROM-ADAPTER" });
const forced = out.result.systemPrompt;
if (!forced.includes("IDENTITY-TEXT-FROM-ADAPTER") || (forced.match(/<available_tools>/g) || []).length !== 1 || !forced.includes("exactly these: mindstone_memory_search, read.")) bad.push("a replaced prompt lost the statement or the earlier handler's text: " + forced);
if (forced.includes(PI_OTHER_TOOLS_LINE) || forced.includes(PI_DEFAULT_PREAMBLE)) bad.push("a replaced prompt still carries Pi's lines");
// A replaced prompt on a turn with no tools: the plain preamble, no working directory, the statement once.
out = run(() => [], { forceSystemPrompt: piPrompt({ sections: {} }) + "\n\nIDENTITY-TEXT-FROM-ADAPTER" });
if (!out.result.systemPrompt.startsWith(NO_TOOLS_PREAMBLE) || out.result.systemPrompt.includes("/srv/internal/path") || !out.result.systemPrompt.includes("IDENTITY-TEXT-FROM-ADAPTER") || !out.result.systemPrompt.includes("You have no tools")) bad.push("a replaced prompt on a turn with no tools: " + out.result.systemPrompt);
out = run(() => [], {}, { owner: false });
if (!out.result.systemPrompt.includes("they can ask an administrator")) bad.push("the handler does not pass the audience on");
out = run(() => ["read", "write"], {}, { build: true });
if (!out.result.systemPrompt.includes("Write it as one self-contained file")) bad.push("B10 the handler does not pass the build option on");
out = run(() => ["read", "write"]);
if (out.result.systemPrompt.includes("build the working thing")) bad.push("B10 the handler adds the build lines without the build option");
out = run(() => []);
if (!out.result.systemPrompt.includes("This conversation is the owner's")) bad.push("with no audience given the turn is not treated as the owner's");
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
console.log("statement checks passed");
JS

WORK="${TEMP_RUNTIME}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "gatewayBuiltinTools": ["read"], "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": os.environ["WORK"]}
# A loopback connector (#902's channel rows): the same connector path Teams and email take to the model.
c["channels"] = {**c.get("channels", {}), "loopback": {"enabled": True, "allowedSenders": ["owner1"], "ownerSenders": ["owner1"], "pollMs": 100}}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub provider: records the system text and the tool names of each request, and answers in a sentence.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : JSON.stringify(m.content);
    const messages = Array.isArray(body.messages) ? body.messages : [];
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ system: messages.filter((m) => m.role === "system" || m.role === "developer").map(text).join("\n"), user: messages.filter((m) => m.role === "user").map(text).join("\n"), tools: (body.tools || []).map((t) => t.function && t.function.name) }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "A plain answer." }, null));
    res.write(chunk({}, "stop"));
    res.end("data: [DONE]\n\n");
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!
STUB_PORT="${STUB_PORT}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/stub-pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${URL}/health" >/dev/null 2>&1 && break; sleep 0.5; done

turn() { # turn ROLE USER CONVERSATION TEXT
  curl -s --max-time 60 -o "${TEMP_RUNTIME}/reply.json" -w '%{http_code}' -H 'Content-Type: application/json' -H "x-mindstone-user-id: $2" -H "x-mindstone-user-role: $1" -H "x-mindstone-conversation-id: $3" \
    -d '{"model":"mindstone/default","messages":[{"role":"user","content":"'"$4"'"}]}' "${URL}/v1/chat/completions"
}
# sent MARKER CHECKS: the request the stub recorded whose user text holds MARKER, checked by the JS in CHECKS.
sent() { node -e 'const rows = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((r) => r.user.includes(process.argv[2])); const r = rows.at(-1); const bad = []; if (!r) bad.push("the model was never sent that turn"); else new Function("r", "bad", process.argv[3])(r, bad); if (bad.length) { console.error(bad.join("; ") + (r ? "\n--- system text sent ---\n" + r.system.slice(0, 2500) + "\n--- tools: " + JSON.stringify(r.tools) : "")); process.exit(1); }' "${STUB_LOG}" "$1" "$2"; }

# set_pi KEY JSON: one routing.pi setting, read by the next turn.
set_pi() {
  K="$1" V="$2" python3 -c '
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c["routing"]["pi"][os.environ["K"]] = json.loads(os.environ["V"])
p.write_text(json.dumps(c, indent=2) + "\n")'
}

[[ "$(turn user smoke-user conv-tools-user 'USER-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "a regular user's turn was not answered"; }
WORKDIR="${TEMP_RUNTIME}/work" sent USER-TURN-MARK '
if (r.tools.length) bad.push("tool definitions were sent on a turn with no tools: " + r.tools.join(","));
if (!r.system.includes("<available_tools>") || !r.system.includes("You have no tools in this conversation")) bad.push("the prompt does not say the turn has no tools");
if (/exactly these/.test(r.system)) bad.push("the prompt lists tools on a turn with none");
if (/expert coding assistant|executing commands|you may have access to other custom tools/i.test(r.system)) bad.push("the prompt still describes a coding agent with tools");
if (!r.system.includes("they can ask an administrator of this MindStone install")) bad.push("the prompt does not point a regular user to an administrator");
if (!r.system.includes("Do not tell the user how to turn tools on")) bad.push("the prompt does not rule out setup advice");
if (r.system.includes("This conversation is the owner")) bad.push("a regular user is given the owner text");
if (r.system.includes("<cwd>") || r.system.includes(process.env.WORKDIR)) bad.push("a turn with no tools is told the working directory");
if (!r.system.includes("build the working thing") || !r.system.includes("in a single ```html block in your reply") || r.system.includes("one self-contained file:")) bad.push("B4 live: a regular user turn is not told to give one page in the reply (#902)");
' || fail "what a regular user's turn tells the model"

[[ "$(turn admin smoke-admin conv-tools-admin 'ADMIN-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "an admin's turn was not answered"; }
OWNER_CHECKS='
const line = /The tools you can call in this conversation are exactly these: ([^\n]*)\./.exec(r.system);
if (!line) bad.push("the prompt does not name the tools of the turn");
else if (line[1].split(", ").sort().join(",") !== [...r.tools].sort().join(",")) bad.push("the tools named (" + line[1] + ") are not the tools sent (" + r.tools.join(", ") + ")");
if ((r.system.match(/<available_tools>/g) || []).length !== 1) bad.push("the statement is not in the prompt exactly once");
if (!r.system.includes("No other tool exists here.")) bad.push("the prompt does not say there are no other tools");
if (r.system.includes("You have no tools")) bad.push("a turn with tools is told it has none");
if (/expert coding assistant|executing commands|you may have access to other custom tools/i.test(r.system)) bad.push("the prompt still says the agent runs commands or may have other tools");
if (!r.system.includes("working inside MindStone-Agent")) bad.push("the turn does not have the preamble for a turn with tools");
'
sent ADMIN-TURN-MARK "${OWNER_CHECKS}"'
if (!r.tools.includes("read")) bad.push("control: the owner turn was not given the read tool: " + r.tools.join(","));
if (!r.tools.includes("mindstone_memory_search") || !r.system.includes("mindstone_memory_search")) bad.push("the owner turn was not given, or not told about, the memory search tool (#120): " + r.tools.join(","));
if (!r.system.includes("- mindstone_memory_search: search before") || !r.system.includes("- read: ") || r.system.includes("- delegate: ")) bad.push("the owner turn is not told when to use exactly its own tools (#342)");
if (!r.system.includes("<cwd>")) bad.push("a turn with tools lost its working directory");
if (!r.system.includes("in a single ```html block in your reply") || r.system.includes("one self-contained file:")) bad.push("B4 live: an owner turn with read but no write is not told to give one page in the reply (#902)");
' || fail "what an owner's turn tells the model"

# With the MindStone adapter loaded, which replaces the prompt with its own rendering and adds the memory
# tools: the statement still reaches the model, and names those tools.
set_pi additionalExtensionPaths "[\"${PROJECT_ROOT}/packages/mindstone-pi-adapter\"]"
[[ "$(turn admin smoke-admin conv-tools-adapter 'ADAPTER-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "an admin's turn with the adapter was not answered"; }
sent ADAPTER-TURN-MARK "${OWNER_CHECKS}"'
if (!r.tools.some((name) => name.startsWith("mindstone_memory"))) bad.push("control: the memory tools of the adapter were not sent, so this case tested nothing: " + r.tools.join(","));
' || fail "what an owner's turn with the adapter tells the model"
set_pi additionalExtensionPaths '[]'

# #902: an owner whose turn can write but not share (tools on the server, so no share_file) is told to build one file
# and say where it is: the owner can reach the server's path.
set_pi gatewayBuiltinTools '["read","write"]'
[[ "$(turn admin smoke-admin conv-tools-write 'WRITE-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "an admin's turn with write was not answered"; }
sent WRITE-TURN-MARK "${OWNER_CHECKS}"'
if (!r.tools.includes("write") || r.tools.includes("share_file")) bad.push("control: the turn was not given write without share_file: " + r.tools.join(","));
if (!r.system.includes("Write it as one self-contained file:") || !r.system.includes("Then tell the user where you saved it.") || r.system.includes("in a single ```html block in your reply") || r.system.includes("Then give it to the user with share_file.")) bad.push("B3 live: an owner with write and no share_file is not told to build one file and say where it is (#902)");
' || fail "what an owner's turn with write tells the model"

# #902: only a Console turn gets the build lines. The same owner, with the same tools (read and write), through three
# other surfaces: a chat completions request with no Console headers, the webchat page's REST turn, and a connector
# (loopback, the path Teams and email take). None of them is told to build, and each keeps the rest of the statement.
NO_BUILD_CHECKS='
if (r.system.includes("build the working thing") || r.system.includes("Leave details the user") || r.system.includes("Write it as one self-contained file")) bad.push("B12 live: a turn that is not the Console gets the build lines (#902)");
if (!r.system.includes("<available_tools>") || !r.system.includes("exactly these")) bad.push("B12 live: the statement itself is missing");
'
curl -s --max-time 60 -o "${TEMP_RUNTIME}/reply.json" -w '%{http_code}' -H 'Content-Type: application/json' -d '{"model":"mindstone/default","messages":[{"role":"user","content":"NOHEADER-TURN-MARK what can you do?"}]}' "${URL}/v1/chat/completions" | grep -q 200 || { cat "${TEMP_RUNTIME}/reply.json"; fail "a request with no Console headers was not answered"; }
sent NOHEADER-TURN-MARK "${NO_BUILD_CHECKS}" || fail "what a request with no Console headers tells the model"
curl -s --max-time 60 -o "${TEMP_RUNTIME}/reply.json" -w '%{http_code}' -H 'Content-Type: application/json' -d '{"text":"WEBCHAT-TURN-MARK what can you do?"}' "${URL}/chat/send" | grep -q 200 || { cat "${TEMP_RUNTIME}/reply.json"; fail "a webchat REST turn was not answered"; }
sent WEBCHAT-TURN-MARK "${NO_BUILD_CHECKS}" || fail "what a webchat REST turn tells the model"
mkdir -p "${TEMP_RUNTIME}/mindstone/connectors/loopback"
printf '%s\n' '{"messageId":"k902","text":"CONNECTOR-TURN-MARK make me a packing checklist","senderId":"owner1","chatId":"dm","chatType":"direct"}' >> "${TEMP_RUNTIME}/mindstone/connectors/loopback/inbox.jsonl"
for _ in $(seq 1 100); do grep -q CONNECTOR-TURN-MARK "${STUB_LOG}" 2>/dev/null && break; sleep 0.2; done
sent CONNECTOR-TURN-MARK "${NO_BUILD_CHECKS}" || fail "what a connector turn tells the model"

# An owner with no tools switched on is told so, as the owner. The memory tools (#120) and delegate are
# off with routing.pi.noExtensions, so that is set here too.
set_pi gatewayBuiltinTools '[]'
set_pi noExtensions 'true'
[[ "$(turn admin smoke-admin conv-tools-owner-none 'OWNER-NONE-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "an owner's turn with no tools was not answered"; }
sent OWNER-NONE-MARK '
if (r.tools.length) bad.push("control: tools were sent: " + r.tools.join(","));
if (!r.system.includes("You have no tools in this conversation") || !r.system.includes("This conversation is the owner")) bad.push("an owner with no tools is not told so as the owner");
if (r.system.includes("they can ask an administrator")) bad.push("an owner with no tools is told to ask an administrator");
' || fail "what an owner's turn with no tools tells the model"

set_pi noExtensions 'false'

# Delegation (#177): with only the default agent there is no delegate tool (the turn above has none). With
# a second agent configured, the owner's turn is offered delegate, and is told so in the same statement.
python3 -c '
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("agents", {})["helper"] = {"id": "helper", "defaultModel": "stub/m1"}
p.write_text(json.dumps(c, indent=2) + "\n")'
[[ "$(turn admin smoke-admin conv-tools-delegate 'DELEGATE-TURN-MARK what can you do?')" == "200" ]] || { cat "${TEMP_RUNTIME}/reply.json"; fail "an owner's turn with a second agent was not answered"; }
sent DELEGATE-TURN-MARK "${OWNER_CHECKS}"'
if (JSON.stringify([...r.tools].sort()) !== JSON.stringify(["delegate", "memory_feedback", "memory_save", "mindstone_memory_read", "mindstone_memory_search", "skill_describe", "skill_load", "todo", "web_fetch", "working_note_add"])) bad.push("with a second agent and no built-in tools, the owner should be offered delegate, the memory tools (#120), the save tools (#342 PR B), memory_feedback (#188, the same turns as the save tools), todo (#342 item 3), web_fetch (#342, on for owner turns by default), skill_load (#342 item 5, with the default qa skill installed) and skill_describe (#462, with the other built-ins off) only: " + r.tools.join(","));
if (!r.system.includes("- skill_describe: ")) bad.push("the delegate turn is not told when to use skill_describe (#462)");
if (!r.system.includes("- skill_load: ")) bad.push("the delegate turn is not told when to use skill_load (#342 item 5)");
if (!r.system.includes("- delegate: ") || !r.system.includes("re-check it before stating it as fact") || r.system.includes("- read: ")) bad.push("the delegate turn is not told when to use delegate, or is told about read it does not have (#342)");
' || fail "what an owner's turn with a second agent tells the model"

echo "PASS: every Console turn is told to build the working thing when asked for something to use, as one checked file with write or one page in the reply without, and no other surface is (#902); delegate is offered only when there is another agent to hand a task to; a turn with no tools is told so (a regular user is pointed to an administrator, an owner to the Console, with no setting names; neither brings up its tools unasked), in a prompt that describes no coding agent and no working directory, and is sent no tool definitions; a turn with tools is told exactly the tools it was sent, once, with the adapter loaded too, and no longer that it runs commands or may have other tools"
