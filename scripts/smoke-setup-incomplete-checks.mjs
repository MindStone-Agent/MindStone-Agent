// Checks for smoke-setup-incomplete.sh (#561): what each entry point answers while no model or routing is set up,
// and that a configured install is never told so. Run by the shell script against a live gateway.
//   PHASE=unconfigured  routing.mode is placeholder, or unset
//   PHASE=configured    routing.mode is mock (the control: a configured install must never get the setup answer)
// Every check carries a tag. A failure prints `FAIL[tag]: ...` and the run ends with `CHECKS_DONE phase=<p> count=<n> failed=<m>`:
// the mutation harness needs both the tag it expects and that last line (a run that crashed first never prints it).
// OBSERVED lines say what each entry point answered, for a run on the base and a run after the fix to be read side by side.
const base = process.env.GATEWAY_URL;
const phase = process.env.PHASE;
const ADMIN = "MindStone isn't set up yet. Open MindStone settings in the Console and choose Set up MindStone to finish.";
const USER = "MindStone isn't set up yet. Ask your Admin to finish setup.";

let count = 0;
const failures = [];
function check(tag, ok, detail) {
  count += 1;
  if (!ok) {
    failures.push(tag);
    console.log(`FAIL[${tag}]: ${detail}`);
  }
}
const short = (value) => JSON.stringify(value)?.slice(0, 300);

const consoleHeaders = (role) => ({ "x-mindstone-user-role": role, "x-mindstone-user-id": `u-${role}`, "x-mindstone-conversation-id": `conv-${role}` });

async function call(path, body, headers = {}) {
  const response = await fetch(`${base}${path}`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) });
  const text = await response.text();
  let json;
  try { json = JSON.parse(text); } catch { /* an SSE body */ }
  return { status: response.status, headers: response.headers, text, json };
}

/** What the chat showed: the reply's text, from a JSON answer, an error body or an SSE stream. */
function shown(answer) {
  if (answer.json?.choices?.[0]?.message?.content !== undefined) return answer.json.choices[0].message.content;
  if (answer.json?.error?.message !== undefined) return answer.json.error.message;
  if (typeof answer.json?.error === "string") return answer.json.error;
  if (answer.json?.error?.message) return answer.json.error.message;
  const deltas = [...answer.text.matchAll(/^data: (.*)$/gm)].map((m) => { try { return JSON.parse(m[1]).choices?.[0]?.delta?.content ?? ""; } catch { return ""; } });
  return deltas.join("");
}
function observe(entry, answer) {
  console.log(`OBSERVED ${entry}: status=${answer.status} code=${answer.json?.error?.code ?? answer.json?.code ?? "-"} text=${short(shown(answer))}`);
}

const chat = (content, headers, extra = {}) => call("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content }], ...extra }, headers);
const responses = (input, headers) => call("/v1/responses", { model: "mindstone/default", input }, headers);
const rpcSend = (message) => call("/rpc", { id: "1", method: "chat.send", params: { message } });
const restSend = (text) => call("/chat/send", { text });
const run = (input, scope = {}) => call("/agents/default/runs", { input, ...scope });

if (phase === "unconfigured") {
  // The answers a caller that is not the Console's chat gets: 503, setup_incomplete, never a 501 or a provider's words.
  const direct = await chat("hello direct");
  observe("chat-completions/direct", direct);
  check("E_CHAT", direct.status === 503 && direct.json?.error?.code === "setup_incomplete" && direct.json?.error?.type === "setup_incomplete" && direct.json?.error?.message === ADMIN, `chat completions: ${direct.status} ${short(direct.json)}`);
  check("E_CHAT_RETRY", direct.headers.get("x-should-retry") === "false", `x-should-retry on chat completions: ${direct.headers.get("x-should-retry")}`);
  check("E_NOT_PROVIDER", !/provider|not_implemented|not connected/i.test(shown(direct)) && direct.status !== 501, `chat completions answer reads as a provider failure: ${shown(direct)}`);

  // The Console's chat (it forwards the user's role): an assistant reply, in the chat itself.
  const admin = await chat("hello console admin", consoleHeaders("admin"));
  observe("chat-completions/console-admin", admin);
  check("E_CONSOLE_ADMIN", admin.status === 200 && admin.json?.choices?.[0]?.message?.content === ADMIN && admin.json?.error === undefined, `console admin: ${admin.status} ${short(admin.json)}`);
  const user = await chat("hello console user", consoleHeaders("user"));
  observe("chat-completions/console-user", user);
  check("E_CONSOLE_USER", user.status === 200 && user.json?.choices?.[0]?.message?.content === USER, `console user: ${user.status} ${short(user.json)}`);
  check("E_USER_NOLINK", !/set up mindstone|settings|console/i.test(shown(user)), `a User was shown where setup is: ${shown(user)}`);
  const streamed = await chat("hello console stream", consoleHeaders("admin"), { stream: true });
  observe("chat-completions/console-admin-stream", streamed);
  check("E_CONSOLE_STREAM", streamed.status === 200 && streamed.text.includes("data: [DONE]") && shown(streamed) === ADMIN, `console stream: ${streamed.status} ${short(streamed.text)}`);
  const streamedUser = await chat("hello console stream user", consoleHeaders("user"), { stream: true });
  check("E_CONSOLE_STREAM_USER", streamedUser.status === 200 && shown(streamedUser) === USER, `console user stream: ${streamedUser.status} ${short(streamedUser.text)}`);

  const resp = await responses("hello responses");
  observe("responses/direct", resp);
  check("E_RESP", resp.status === 503 && resp.json?.error?.code === "setup_incomplete" && resp.json?.error?.message === ADMIN, `responses: ${resp.status} ${short(resp.json)}`);
  check("E_RESP_RETRY", resp.headers.get("x-should-retry") === "false", `x-should-retry on responses: ${resp.headers.get("x-should-retry")}`);
  const respUser = await responses("hello responses user", consoleHeaders("user"));
  check("E_RESP_USER", respUser.status === 503 && respUser.json?.error?.code === "setup_incomplete" && respUser.json?.error?.message === USER, `responses as a User: ${respUser.status} ${short(respUser.json)}`);

  const rpc = await rpcSend("hello rpc");
  console.log(`OBSERVED rpc/chat.send: status=${rpc.status} code=${rpc.json?.error?.code ?? rpc.json?.result?.code ?? "-"} text=${short(rpc.json?.error?.message ?? rpc.json?.result?.entries?.[1]?.text)}`);
  check("E_RPC", rpc.status === 503 && rpc.json?.ok === false && rpc.json?.error?.code === "setup_incomplete" && rpc.json?.error?.message === ADMIN && rpc.json?.persisted === true, `rpc: ${rpc.status} ${short(rpc.json)}`);

  const rest = await restSend("hello rest");
  observe("rest/chat-send", rest);
  check("E_REST", rest.status === 503 && rest.json?.code === "setup_incomplete" && rest.json?.error === ADMIN && rest.json?.persisted === true, `rest chat/send: ${rest.status} ${short(rest.json)}`);

  const runs = await run("hello run");
  observe("rest/agent-runs", runs);
  check("E_RUNS", runs.status === 503 && runs.json?.code === "setup_incomplete" && runs.json?.error === ADMIN, `rest runs: ${runs.status} ${short(runs.json)}`);
  const runsUser = await run("hello run tenant", { tenantId: "t1", userId: "u1" });
  check("E_RUNS_USER", runsUser.status === 503 && runsUser.json?.code === "setup_incomplete" && runsUser.json?.error === USER, `rest runs as a tenant user: ${runsUser.status} ${short(runsUser.json)}`);

  // The transcript says why, under the new event name, and nothing says routing is not implemented.
  const history = await (await fetch(`${base}/chat/history`)).json();
  const events = (history.entries ?? []).map((entry) => entry.metadata?.event);
  check("E_EVENT", events.includes("setup_incomplete") && !events.includes("routing_not_implemented"), `transcript events: ${short(events)}`);
} else if (phase === "configured") {
  // The control: a configured install is never answered with the setup line, on any entry point.
  const notSetup = (text) => typeof text === "string" && !/isn't set up yet/.test(text);
  const direct = await chat("hello direct");
  check("CTL_CHAT", direct.status === 200 && notSetup(shown(direct)) && shown(direct) !== "", `configured chat completions: ${direct.status} ${short(direct.json)}`);
  const admin = await chat("hello console admin", consoleHeaders("admin"));
  check("CTL_CONSOLE", admin.status === 200 && notSetup(shown(admin)) && shown(admin) !== "", `configured console admin: ${admin.status} ${short(admin.json)}`);
  const user = await chat("hello console user", consoleHeaders("user"));
  check("CTL_CONSOLE_USER", user.status === 200 && notSetup(shown(user)) && shown(user) !== "", `configured console user: ${user.status} ${short(user.json)}`);
  const resp = await responses("hello responses");
  check("CTL_RESP", resp.status === 200 && resp.json?.error === undefined, `configured responses: ${resp.status} ${short(resp.json)}`);
  const rpc = await rpcSend("hello rpc");
  check("CTL_RPC", rpc.status === 200 && rpc.json?.ok === true, `configured rpc: ${rpc.status} ${short(rpc.json)}`);
  const rest = await restSend("hello rest");
  check("CTL_REST", rest.status === 200 && rest.json?.error === undefined, `configured rest chat/send: ${rest.status} ${short(rest.json)}`);
  const runs = await run("hello run");
  check("CTL_RUNS", runs.status === 200 && runs.json?.code !== "setup_incomplete", `configured rest runs: ${runs.status} ${short(runs.json)}`);
  const history = await (await fetch(`${base}/chat/history`)).json();
  const events = (history.entries ?? []).map((entry) => entry.metadata?.event);
  check("CTL_EVENT", !events.includes("setup_incomplete"), `a configured install recorded a setup_incomplete event: ${short(events)}`);
} else if (phase === "unit") {
  // The detection and the texts, read from the built core; and the detection against the gateway's own source:
  // the modes the gateway builds a provider for (resolveProvider) are exactly the modes that are not "not set up".
  const core = await import(new URL(`file://${process.env.ROOT}/packages/mindstone-core/dist/index.js`));
  const cfg = (mode) => (mode === undefined ? { routing: {} } : { routing: { mode } });
  const matrix = [[undefined, true], ["placeholder", true], ["bogus", true], ["mock", false], ["pi", false], ["pi-session", false]];
  for (const [mode, expected] of matrix) {
    check("D_DETECT", core.isSetupIncomplete(cfg(mode)) === expected, `isSetupIncomplete(routing.mode=${mode}) should be ${expected}`);
  }
  check("D_DETECT", core.isSetupIncomplete(undefined) === true && core.isSetupIncomplete({}) === true, "no config at all is not set up");
  check("D_TEXT", core.setupIncompleteText("owner") === ADMIN && core.setupIncompleteText("non_owner") === USER && core.SETUP_INCOMPLETE_STATUS === 503 && core.SETUP_INCOMPLETE_CODE === "setup_incomplete", "the texts, status or code changed");
  const { readFileSync } = await import("node:fs");
  const source = readFileSync(process.env.GATEWAY_SRC, "utf8");
  const start = source.indexOf("function resolveProvider(");
  const body = source.slice(start, source.indexOf("\n}\n", start));
  const built = [...body.matchAll(/mode === "([a-z-]+)"/g)].map((m) => m[1]).sort();
  check("D_DERIVED", JSON.stringify(built) === JSON.stringify([...core.CONFIGURED_ROUTING_MODES].sort()), `resolveProvider builds a provider for ${short(built)}; CONFIGURED_ROUTING_MODES is ${short(core.CONFIGURED_ROUTING_MODES)}`);
} else if (phase === "doctor") {
  // `mindstone doctor` on the same runtime: no model configured is a failure with the fix, and a configured install has no such line.
  const { readFileSync } = await import("node:fs");
  const out = readFileSync(process.env.DOCTOR_OUT, "utf8").replace(/\u001b\[[0-9;]*m/g, "");
  const rc = Number(process.env.DOCTOR_RC);
  if (process.env.MODE === "unconfigured") {
    check("DOC_LINE", /\[fail\] routing\.mode: No model configured/.test(out), `no failure line for routing.mode: ${short(out.split("\n").filter((l) => /routing\.mode/.test(l)))}`);
    check("DOC_FIX", out.includes("Open MindStone settings in the Console and choose Set up MindStone to finish.") && out.includes("mindstone onboard"), "the failure does not carry the fix");
    check("DOC_RC", rc !== 0 && /Result: failed/.test(out), `doctor exit ${rc}`);
  } else {
    check("CTL_DOCTOR", !out.includes("No model configured") && /\[pass\] routing\.mode/.test(out), `a configured install's doctor: ${short(out.split("\n").filter((l) => /routing\.mode|No model/.test(l)))}`);
  }
} else {
  console.log(`unknown PHASE ${phase}`);
  process.exit(2);
}

console.log(`CHECKS_DONE phase=${phase} count=${count} failed=${failures.length}`);
process.exit(failures.length > 0 ? 1 : 0);
