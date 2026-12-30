#!/usr/bin/env bash
# Missing provider key smoke: a provider whose key reads an environment variable with no usable value (unset,
# empty, or only whitespace) still registers, and a turn on it tells the owner which provider and variable it is,
# in both routing modes (pi-session and pi), instead of "MindStone routing failed". The gateway log has a line for
# it and the provider endpoint gets nothing. Once the variable is set and the gateway restarts, the turn reaches
# the provider with the value as its bearer token.
#   - the message rules: every variable a key template reads is named, a value the stored credential supplies
#     counts, a sign-in or command key names no variable, and odd provider ids are read as plain names
#   - registration with the variable unset, or set to spaces, answers 200 and logs a warning naming the variable
#   - models.json key ($VAR) unset, and set to spaces: both routing modes
#   - auth.json key ($VAR) set to spaces, which Pi itself takes as configured: both routing modes, and the
#     "first available model" fallback never picks that provider
#   - auth.json key ($VAR) unset; and the same key with its value in the credential's own env (reaches the stub)
#   - a header's unset variable keeps Pi's own error, naming that variable, in both routing modes
#   - a local provider's key reading another provider's variable ($OPENAI_API_KEY), which its pinned rule refuses:
#     both routing modes say the refusal, naming both variables, never as a missing key
#   - a key command that fails (allowed only with MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1): both routing modes say
#     Pi's error without the command's text
#   - a provider with no key at all: both routing modes say it has no credentials
#   - the route log line: a refusal the gateway built (a missing key, no credentials, a refused key source) is logged
#     whole; Pi's words (a header's unset variable, a failed key command) only as status, code and length
#   - a provider's error that wraps a refusal the gateway built in its own words (pi-session; the pi route has no route
#     log line for a provider's error): the route log line is the gateway's prefix and the refusal alone, no log line
#     since the turn carries the provider's words, and the answer and the transcript entry are the refusal alone
#   - each failed turn writes a routing_failed transcript entry with no seeded value and no command text
#   - no answer or log line of a turn that doesn't reach the provider carries a seeded value or the command's text
#   - the variable set and the gateway restarted: the stub gets the turn with Authorization: Bearer <value>
# Each check fails with "FAIL <case>: <what>", the names the mutation harness looks for. SMOKE_KEEP_GOING=1 runs
# every check before failing.
#
# A real gateway (base+150) and a recording stub OpenAI-compatible provider (base+151) on loopback.
# Synthetic values only; no live model calls. SKIP_BUILD=1 skips the build (the mutation harness builds).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-missing-key-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
# The smoke's own scripts, apart from the runtime the gateway reads.
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-missing-key-scripts.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 150))"
STUB_PORT="$((SMOKE_PORT_BASE + 151))"
KEY_VAR="MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"
KEY_VALUE="missing-key-smoke-local-openai-7731"
STORED_ENV_VALUE="missing-key-smoke-stored-env-7731"
# Part of the failing key command's text: Pi's error ends with the command, and the gateway cuts it.
COMMAND_TEXT="missing-key-smoke-command-text-7731"
# A provider error around a refusal: the stub answers its words, the refusal, and a 70-character marker. The marker
# alone is over the 64 characters keyRefusalText keeps around a refusal, so the refusal is said alone.
WRAP_WORDS="upstream rejected the request:"
WRAP_MARKER="provider-words-after-the-refusal-$(printf 'x%.0s' {1..37})"
# While WRAP_FILE exists, every chat request gets that error, around the refusal written in it.
WRAP_FILE="${SCRATCH}/wrap-refusal.txt"
[[ "${#WRAP_MARKER}" == "70" ]] || { echo "FAIL setup: the marker is ${#WRAP_MARKER} characters, not 70" >&2; exit 1; }
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi
  stop_port_listeners "${GATEWAY_PORT}"
}
cleanup() {
  stop_gateway
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}" "${SCRATCH}"
}
trap cleanup EXIT
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES MSA_ALLOW_HOST_PROVIDER_ENV SMOKE_HEADER_VALUE_MISSING OPENAI_API_KEY
unset "${KEY_VAR}"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export STUB_LOG="${TEMP_RUNTIME}/stub.log"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT KEY_VAR KEY_VALUE STORED_ENV_VALUE COMMAND_TEXT WRAP_WORDS WRAP_MARKER WRAP_FILE
export SMOKE_GW_TOKEN="missing-key-smoke-service-token-7731"
export SMOKE_ADMIN_TOKEN="missing-key-smoke-admin-token-7731"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/work"
: >"${STUB_LOG}"
cd "${PROJECT_ROOT}"
echo "== Provider missing key smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
rm -f "${TEMP_RUNTIME}/env.local"

# SMOKE_KEEP_GOING=1 reports every failed check and fails at the end, instead of stopping at the first.
FAILED=0
die() {
  echo "FAIL $*" >&2
  echo "--- gateway log (last 40 lines)" >&2; tail -n 40 "${TEMP_RUNTIME}/gateway.log" >&2 || true
  exit 1
}
fail() {
  FAILED=1
  if [[ "${SMOKE_KEEP_GOING:-}" == "1" ]]; then echo "FAIL $*" >&2; else die "$@"; fi
}

# $1 routing mode; $2 the default model, or "none" for no default.
set_routing() {
  ROUTING_MODE="$1" DEFAULT_MODEL="$2" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
gw.setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": os.environ["ROUTING_MODE"], "defaultAgentId": "default", "pi": {"gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
if os.environ["DEFAULT_MODEL"] != "none":
    c["routing"]["defaultModel"] = os.environ["DEFAULT_MODEL"]
c["workspace"] = {"root": str(root / "work")}
c.setdefault("memory", {})["autoRecall"] = False
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}

# $1: "none" removes auth.json; otherwise the local provider's stored key is "$KEY_VAR", with the variable's value
# in the credential's own env when $1 is "with-env".
set_stored_key() {
  STORED="$1" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["PI_CODING_AGENT_DIR"]) / "auth.json"
mode = os.environ["STORED"]
if mode == "none":
    p.unlink(missing_ok=True)
else:
    entry = {"type": "api_key", "key": "$" + os.environ["KEY_VAR"]}
    if mode == "with-env":
        entry["env"] = {os.environ["KEY_VAR"]: os.environ["STORED_ENV_VALUE"]}
    p.write_text(json.dumps({"local-openai": entry}, indent=2) + "\n")
    p.chmod(0o600)
PY
}

# $1: "unset" starts the gateway without the key variable, "blank" with it set to spaces, "set" with its value,
# "commands" with its value and MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1, so a key command runs.
start_gateway() {
  stop_gateway
  case "$1" in
    set) env -u SMOKE_HEADER_VALUE_MISSING "${KEY_VAR}=${KEY_VALUE}" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 & ;;
    commands) env -u SMOKE_HEADER_VALUE_MISSING "${KEY_VAR}=${KEY_VALUE}" MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 & ;;
    blank) env -u SMOKE_HEADER_VALUE_MISSING "${KEY_VAR}=   " ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 & ;;
    *) env -u SMOKE_HEADER_VALUE_MISSING -u "${KEY_VAR}" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 & ;;
  esac
  gateway_pid=$!
  local _
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  die "startup: the gateway did not start"
}

# The recording stub: OpenAI-compatible model list and chat completions, every request written down.
cat >"${SCRATCH}/stub.cjs" <<'STUB'
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ method: req.method, path: req.url, headers: req.headers }) + "\n");
    if (req.method === "GET" && req.url.endsWith("/models")) { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: [{ id: "m1" }] })); return; }
    if (req.method === "POST" && req.url.endsWith("/chat/completions")) {
      // Plain text: in a JSON body Pi passes the body on as JSON, with the refusal's quotes escaped, and that is no
      // longer the refusal (the route line is then the status and the length).
      if (fs.existsSync(process.env.WRAP_FILE)) {
        const refusal = fs.readFileSync(process.env.WRAP_FILE, "utf8");
        res.writeHead(400, { "content-type": "text/plain" });
        res.end(`${process.env.WRAP_WORDS} ${refusal} ${process.env.WRAP_MARKER}`);
        return;
      }
      const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: "stub reply" }, null));
      res.write(chunk({}, "stop"));
      res.end("data: [DONE]\n\n");
      return;
    }
    res.writeHead(404); res.end();
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");
STUB
node "${SCRATCH}/stub.cjs" &
stub_pid=$!

# One owner turn, checked. TURN_EXPECT: "missing" (the answer names the provider and each of TURN_VARS, the stub
# gets nothing, a route log line names the model and the variables), "refused" (the same, but the answer is the key
# source refusal, never a missing key), "nocreds" (the answer says the provider has no credentials), "header" (the
# answer is Pi's own error naming TURN_VARS, the stub gets nothing), "command" (the answer is Pi's error for a key command that failed, without the command's text),
# "nothing-sent" (only that the stub gets nothing), "reach" (the stub gets the turn with Authorization: Bearer
# TURN_BEARER and the reply is the stub's), or "wrapped" (the stub gets the turn and answers 400 with its words around
# the refusal in WRAP_FILE: the TURN_ROUTE route log line is exactly the gateway's prefix and that refusal, no line
# since the turn carries the stub's words or marker, and the answer and the transcript entry are the refusal alone).
# On every case but "reach", neither the answer nor the gateway log since the turn carries KEY_VALUE,
# STORED_ENV_VALUE or COMMAND_TEXT. TURN_SAVE: a file to write the answer to, without "the model call failed: ".
cat >"${SCRATCH}/turn.mjs" <<'JS'
import fs from "node:fs";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, STUB_LOG, MINDSTONE_AGENT_RUNTIME_DIR, TURN_LABEL, TURN_MODEL, TURN_EXPECT, TURN_VARS = "", TURN_BEARER = "", TURN_ROUTE = "", TURN_SAVE = "", KEY_VALUE, STORED_ENV_VALUE, COMMAND_TEXT, WRAP_WORDS, WRAP_MARKER, WRAP_FILE } = process.env;
const gatewayLog = `${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`;
const logOffset = fs.existsSync(gatewayLog) ? fs.statSync(gatewayLog).size : 0;
const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const stubBefore = stubLines().length;
const turnStarted = new Date().toISOString();
const response = await fetch(`http://127.0.0.1:${GATEWAY_PORT}/v1/chat/completions`, {
  method: "POST",
  headers: { authorization: `Bearer ${SMOKE_GW_TOKEN}`, "content-type": "application/json", "x-mindstone-conversation-id": `missing-key-${TURN_LABEL.replace(/[^a-z0-9]+/gi, "-")}` },
  body: JSON.stringify({ model: TURN_MODEL, messages: [{ role: "user", content: "hello" }] }),
  signal: AbortSignal.timeout(90000),
});
const text = await response.text();
let body = {};
try { body = JSON.parse(text); } catch {}
const message = typeof body?.error?.message === "string" ? body.error.message : "";
const shown = message || text.slice(0, 300);
if (TURN_SAVE) fs.writeFileSync(TURN_SAVE, message.replace(/^the model call failed: /, ""));
// The route's log line comes just after the answer; give it a moment.
await new Promise((resolve) => setTimeout(resolve, 300));
const log = fs.readFileSync(gatewayLog).subarray(logOffset).toString("utf8");
const sent = stubLines().slice(stubBefore);
const vars = TURN_VARS.split(",").filter(Boolean);
// A variable is named as a whole name: OPENAI_API_KEY is not named by MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY.
const names = (said, name) => new RegExp(`(?<![A-Za-z0-9_])${name}(?![A-Za-z0-9_])`).test(said);
const provider = TURN_MODEL.split("/")[0];
const problems = [];
const seeded = [["KEY_VALUE", KEY_VALUE], ["STORED_ENV_VALUE", STORED_ENV_VALUE], ["COMMAND_TEXT", COMMAND_TEXT]];
// The routing_failed transcript entries written since the turn started.
const routingFailedEntries = () => {
  const entries = [];
  const walk = (dir) => {
    for (const item of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = `${dir}/${item.name}`;
      if (item.isDirectory()) walk(full);
      else if (item.name.endsWith(".jsonl")) for (const raw of fs.readFileSync(full, "utf8").split("\n")) {
        let entry;
        try { entry = JSON.parse(raw); } catch { continue; }
        if (entry?.metadata?.event === "routing_failed" && typeof entry.timestamp === "string" && entry.timestamp >= turnStarted) entries.push(entry);
      }
    }
  };
  walk(MINDSTONE_AGENT_RUNTIME_DIR);
  return entries;
};
if (TURN_EXPECT === "reach") {
  if (response.status !== 200) problems.push(`the turn answered ${response.status}, not 200: ${shown}`);
  if (!String(body?.choices?.[0]?.message?.content ?? "").includes("stub reply")) problems.push(`the turn did not get the stub's reply: ${shown}`);
  const chat = sent.find((request) => request.method === "POST" && request.path.endsWith("/chat/completions"));
  if (!chat) problems.push("the provider endpoint got no chat request");
  else if (chat.headers.authorization !== `Bearer ${TURN_BEARER}`) problems.push(`the provider request carried ${JSON.stringify(chat.headers.authorization ?? null)}, not the key's value as its bearer token`);
} else if (TURN_EXPECT === "wrapped") {
  // A refusal this gateway built, inside a provider's error (#642): only the gateway's own text is logged, and the
  // answer and the transcript keep the refusal alone (keyRefusalText: more than 64 characters around it).
  const refusal = fs.existsSync(WRAP_FILE) ? fs.readFileSync(WRAP_FILE, "utf8") : "";
  if (!refusal) problems.push("no refusal was saved to wrap");
  if (!WRAP_WORDS || !WRAP_MARKER) problems.push("WRAP_WORDS or WRAP_MARKER is not set for the check");
  if (response.status !== 500) problems.push(`the turn answered ${response.status}, not 500: ${shown}`);
  if (!sent.some((request) => request.method === "POST" && request.path.endsWith("/chat/completions"))) problems.push("the provider endpoint got no chat request");
  const escaped = (said) => said.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const exact = new RegExp(`^\\[mindstone\\] \\[route\\] run [A-Za-z0-9_-]+ failed \\(${escaped(`${TURN_ROUTE}/${TURN_MODEL}`)}\\): the model call failed: ${escaped(refusal)}$`);
  const routeLines = log.split("\n").filter((entry) => entry.includes("[route]") && entry.includes(`${TURN_MODEL}): `));
  if (routeLines.length !== 1 || !exact.test(routeLines[0])) problems.push(`the route log line isn't the gateway's prefix and the refusal alone: ${routeLines.join(" | ").slice(0, 600) || "(no route line)"}`);
  for (const [name, value] of [["WRAP_WORDS", WRAP_WORDS], ["WRAP_MARKER", WRAP_MARKER], ...seeded]) {
    if (!value) continue;
    if (log.includes(value)) problems.push(`the gateway log since the turn carries ${name}`);
    if (text.includes(value)) problems.push(`the answer carries ${name}`);
  }
  if (refusal && message !== refusal) problems.push(`the answer isn't the refusal alone: ${shown}`);
  const entries = routingFailedEntries();
  if (entries.length !== 1) problems.push(`the turn wrote ${entries.length} routing_failed transcript entries, not 1`);
  for (const entry of entries) {
    if (refusal && entry.text !== refusal) problems.push(`the transcript entry isn't the refusal alone: ${String(entry.text).slice(0, 400)}`);
    for (const [name, value] of [["WRAP_WORDS", WRAP_WORDS], ["WRAP_MARKER", WRAP_MARKER], ...seeded]) if (value && JSON.stringify(entry).includes(value)) problems.push(`the transcript entry carries ${name}`);
  }
} else {
  if (sent.length !== 0) problems.push(`the provider endpoint got ${sent.length} request(s): ${JSON.stringify(sent[0])}`);
  // A model the gateway doesn't know is refused before the fallback runs (#638), which would pass this case unseen.
  if (TURN_EXPECT === "nothing-sent" && body?.error?.code === "model_not_found") problems.push(`the turn was refused as an unknown model, so the first-available fallback never ran: ${shown}`);
  for (const [name, value] of seeded) {
    if (!value) problems.push(`${name} is not set for the check`);
    else {
      if (text.includes(value)) problems.push(`the answer carries ${name}`);
      if (log.includes(value)) problems.push(`the gateway log carries ${name}`);
    }
  }
  if (TURN_EXPECT === "missing" || TURN_EXPECT === "refused" || TURN_EXPECT === "header" || TURN_EXPECT === "command" || TURN_EXPECT === "nocreds") {
    if (response.status !== 500) problems.push(`the turn answered ${response.status}, not 500: ${shown}`);
    if (message.includes("MindStone routing failed")) problems.push(`the answer is the generic routing failure: ${shown}`);
    if (!message.includes(`"${provider}"`)) problems.push(`the answer doesn't name the provider: ${shown}`);
    for (const name of vars) if (!names(message, name)) problems.push(`the answer doesn't name ${name}: ${shown}`);
  }
  if (TURN_EXPECT === "missing" && !message.includes("has no API key")) problems.push(`the answer doesn't say the provider has no API key: ${shown}`);
  if (TURN_EXPECT === "refused") {
    if (!message.includes("isn't used")) problems.push(`the answer isn't the key source refusal: ${shown}`);
    if (message.includes("has no API key")) problems.push(`the refused variable was said as a missing API key: ${shown}`);
  }
  if (TURN_EXPECT === "nocreds" && !message.includes("has no credentials")) problems.push(`the answer doesn't say the provider has no credentials: ${shown}`);
  if (TURN_EXPECT === "missing" || TURN_EXPECT === "refused") {
    const line = log.split("\n").find((entry) => entry.includes("[route]") && entry.includes(TURN_MODEL) && vars.every((name) => names(entry, name)));
    if (!line) problems.push("no route log line names the model and the variable");
  }
  // The route log line (#642): a refusal the gateway built from its own templates is logged whole, after the
  // gateway's own "the model call failed: " (the form smoke:provider-key-sources checks too); Pi's words (a header's
  // unset variable, a key command that failed) only as the status, a known code and the length.
  const routeLines = log.split("\n").filter((entry) => entry.includes("[route]") && entry.includes(`${TURN_MODEL}): `));
  if (TURN_EXPECT === "missing" || TURN_EXPECT === "refused" || TURN_EXPECT === "nocreds") {
    const refusal = message.replace(/^the model call failed: /, "");
    if (!refusal || !routeLines.some((entry) => entry.endsWith(`): the model call failed: ${refusal}`))) problems.push(`the route log line doesn't carry the refusal whole: ${routeLines.join(" | ").slice(0, 400) || "(no route line)"}`);
  }
  if (TURN_EXPECT === "header" || TURN_EXPECT === "command") {
    if (!routeLines.length || !routeLines.every((entry) => /\): provider error(, status \d{3})?(, code [\w.-]+)?, \d+ characters$/.test(entry))) problems.push(`the route log line isn't Pi's error reduced to status, code and length: ${routeLines.join(" | ").slice(0, 400) || "(no route line)"}`);
  }
  // The turn's transcript entry (routing_failed) is written, and carries no seeded value and no command text.
  if (TURN_EXPECT !== "nothing-sent") {
    const entries = routingFailedEntries();
    if (!entries.length) problems.push("the turn wrote no routing_failed transcript entry");
    for (const [name, value] of seeded) {
      if (value && entries.some((entry) => JSON.stringify(entry).includes(value))) problems.push(`the transcript entry carries ${name}`);
    }
  }
  if (TURN_EXPECT === "command" && !message.includes("from shell command")) problems.push(`the answer isn't Pi's error for a key command that failed: ${shown}`);
  if (TURN_EXPECT === "header" && message.includes("has no API key")) problems.push(`the header variable's error was said as a missing API key: ${shown}`);
}
for (const problem of problems) console.error(`FAIL ${TURN_LABEL}: ${problem}`);
if (problems.length) process.exit(1);
console.log(`ok: ${TURN_LABEL}${message ? `: ${message.slice(0, 400)}` : ""}`);
JS

# $1 label, $2 model, $3 expectation, $4 variables (comma-separated), $5 bearer value. TURN_ROUTE and TURN_SAVE pass
# through from the caller's environment.
turn() {
  TURN_LABEL="$1" TURN_MODEL="$2" TURN_EXPECT="$3" TURN_VARS="${4:-}" TURN_BEARER="${5:-}" node "${SCRATCH}/turn.mjs" || fail "$1: see above"
}

ADMIN_AUTH=(-H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" -H "content-type: application/json")
BASE="http://127.0.0.1:${GATEWAY_PORT}"
STUB="http://127.0.0.1:${STUB_PORT}"

# $1 label. Registers the local provider with the key variable; the answer is 200 and the log warns, naming it.
register() {
  local offset registration
  offset="$(wc -c <"${TEMP_RUNTIME}/gateway.log" | tr -d ' ')"
  registration="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "{\"env\":\"${KEY_VAR}\",\"baseUrl\":\"${STUB}/local/v1\",\"models\":[\"m1\"]}")"
  [[ "${registration}" == *"(200)" ]] || fail "$1: registration was refused: ${registration}"
  tail -c +"$((offset + 1))" "${TEMP_RUNTIME}/gateway.log" | grep "registered, but" | grep -q "${KEY_VAR}" || fail "$1: registration logged no warning naming ${KEY_VAR}"
}

# The message rules, on the built module: no gateway needed.
node --input-type=module <<'JS' || fail "message rules: see above"
import fs from "node:fs";
import path from "node:path";
const { providerMissingKeyMessage } = await import(path.resolve("packages/mindstone-gateway/dist/provider-key-sources.js"));
const root = fs.mkdtempSync(path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "rules-"));
let dirs = 0;
const agent = ({ models, auth }) => {
  const dir = path.join(root, `agent-${dirs++}`);
  fs.mkdirSync(dir, { recursive: true });
  if (models) fs.writeFileSync(path.join(dir, "models.json"), JSON.stringify({ providers: models }));
  if (auth) fs.writeFileSync(path.join(dir, "auth.json"), JSON.stringify(auth));
  return dir;
};
const provider = (apiKey) => ({ baseUrl: "http://127.0.0.1:1/v1", api: "openai-completions", apiKey, models: [{ id: "m1" }] });
for (const name of ["RULES_FIRST_KEY", "RULES_SECOND_KEY", "RULES_BLANK_KEY", "RULES_SET_KEY"]) delete process.env[name];
process.env.RULES_BLANK_KEY = "   ";
process.env.RULES_SET_KEY = "rules-set-value";
const problems = [];
const check = (name, ok, detail) => { if (!ok) problems.push(`${name}: ${detail}`); };

const both = providerMissingKeyMessage(agent({ models: { custom: provider("$RULES_FIRST_KEY-${RULES_SECOND_KEY}") } }), "custom", "m1", false) ?? "";
check("every variable of a template is named", both.includes("RULES_FIRST_KEY and RULES_SECOND_KEY are unset or empty"), both);

const partial = providerMissingKeyMessage(agent({ auth: { custom: { type: "api_key", key: "$RULES_FIRST_KEY-$RULES_SECOND_KEY", env: { RULES_FIRST_KEY: "stored-value" } } } }), "custom", "m1", false) ?? "";
check("a variable the stored credential supplies is not named", partial.includes("RULES_SECOND_KEY is unset") && !partial.includes("RULES_FIRST_KEY"), partial);

const blank = providerMissingKeyMessage(agent({ models: { custom: provider("$RULES_BLANK_KEY") } }), "custom", "m1", false) ?? "";
check("a whitespace-only variable is named", blank.includes("RULES_BLANK_KEY is unset or empty"), blank);

const storedBlank = agent({ auth: { custom: { type: "api_key", key: "$RULES_BLANK_KEY" } }, models: { custom: provider("$RULES_SET_KEY") } });
const storedBlankMessage = providerMissingKeyMessage(storedBlank, "custom", "m1", true) ?? "";
check("a stored key Pi takes as configured but resolves to whitespace is named", storedBlankMessage.includes("RULES_BLANK_KEY is unset or empty") && !storedBlankMessage.includes("RULES_SET_KEY"), storedBlankMessage || "(no message)");

const storedUnset = providerMissingKeyMessage(agent({ auth: { openai: { type: "api_key", key: "$RULES_FIRST_KEY" } } }), "openai", "m1", true);
check("a stored key with an unset variable leaves Pi's fallback alone when Pi says configured", storedUnset === undefined, storedUnset);

// The stored credential's own env gives the variable only spaces, while the gateway's environment has a value: the
// message says where the blank came from, and doesn't ask to set a variable that is already set.
const storedEnvBlank = providerMissingKeyMessage(agent({ auth: { custom: { type: "api_key", key: "$RULES_SET_KEY", env: { RULES_SET_KEY: "  " } } } }), "custom", "m1", true) ?? "";
check("the stored credential's own value is read first, as Pi reads it", storedEnvBlank.includes("RULES_SET_KEY"), storedEnvBlank || "(no message)");
check("a blank value from the stored key's own env is said as the stored key's", storedEnvBlank.includes("its stored key in auth.json gives RULES_SET_KEY an empty value") && storedEnvBlank.includes("Fix or remove that stored key") && !storedEnvBlank.includes("gateway's environment") && !storedEnvBlank.includes("Set it"), storedEnvBlank || "(no message)");

const mixed = providerMissingKeyMessage(agent({ auth: { custom: { type: "api_key", key: "$RULES_FIRST_KEY-$RULES_SET_KEY", env: { RULES_SET_KEY: " " } } } }), "custom", "m1", false) ?? "";
check("a host variable and a stored blank are each said where they come from", mixed.includes("RULES_FIRST_KEY is unset or empty in the gateway's environment") && mixed.includes("its stored key in auth.json gives RULES_SET_KEY an empty value"), mixed || "(no message)");

const withValue = providerMissingKeyMessage(agent({ models: { custom: provider("$RULES_SET_KEY-$RULES_FIRST_KEY") } }), "custom", "m1", false) ?? "";
check("a template with one variable set names only the unset one", withValue.includes("RULES_FIRST_KEY is unset") && !withValue.includes("RULES_SET_KEY"), withValue);

const configured = providerMissingKeyMessage(agent({ models: { custom: provider("$RULES_SET_KEY") } }), "custom", "m1", true);
check("a usable key has no message", configured === undefined, configured);

const oauth = providerMissingKeyMessage(agent({ auth: { custom: { type: "oauth", access: "a", refresh: "r", expires: 1 } } }), "custom", "m1", false) ?? "";
check("a sign-in is not told to set a variable or add an API key", oauth.includes("has no credentials") && !oauth.includes("API key") && !oauth.includes("RULES_"), oauth);

const command = providerMissingKeyMessage(agent({ models: { custom: provider("!printf $RULES_FIRST_KEY") } }), "custom", "m1", false) ?? "";
check("a command key names no variable", command.includes("has no credentials") && !command.includes("RULES_FIRST_KEY"), command);

const odd = agent({ models: { constructor: provider("$RULES_FIRST_KEY") } });
for (const id of ["constructor", "toString", "__proto__", "hasOwnProperty"]) {
  let said = "";
  try { said = providerMissingKeyMessage(odd, id, "m1", false) ?? ""; } catch (error) { said = `threw ${error}`; }
  check(`provider id ${id} is read as a plain name`, said.includes(`provider "${id}"`) && (id === "constructor" ? said.includes("RULES_FIRST_KEY") : said.includes("has no credentials")), said);
}
// No message carries a value: the gateway's ("rules-set-value") or a stored credential's own ("stored-value").
for (const [name, said] of Object.entries({ both, partial, blank, storedBlankMessage, storedEnvBlank, mixed, withValue, oauth, command })) {
  for (const value of ["rules-set-value", "stored-value"]) check(`no message carries a seeded value (${name})`, !said.includes(value), said);
}
for (const problem of problems) console.error(`FAIL message rules: ${problem}`);
if (problems.length) process.exit(1);
console.log("ok: message rules");
JS

# 1. pi-session, the key variable unset: registration answers 200 and warns; the turn names it.
set_routing pi-session local-openai/m1
start_gateway unset
curl -s "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/permissions/advanced" -d '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null
register "registration unset"
[[ ! -s "${STUB_LOG}" ]] || fail "registration unset: the registration reached the provider endpoint"
turn "pi-session unset" local-openai/m1 missing "${KEY_VAR}"

# 2. pi, the same.
set_routing pi local-openai/m1
start_gateway unset
turn "pi unset" local-openai/m1 missing "${KEY_VAR}"

# 3. The variable set to spaces: registration warns, and both routing modes name it.
start_gateway blank
register "registration whitespace"
turn "pi whitespace" local-openai/m1 missing "${KEY_VAR}"
set_routing pi-session local-openai/m1
start_gateway blank
turn "pi-session whitespace" local-openai/m1 missing "${KEY_VAR}"

# 4. A stored auth.json key "$VAR" with the variable set to spaces: Pi takes it as configured and would send it.
set_stored_key plain
start_gateway blank
turn "pi-session stored whitespace" local-openai/m1 missing "${KEY_VAR}"
set_routing pi local-openai/m1
start_gateway blank
turn "pi stored whitespace" local-openai/m1 missing "${KEY_VAR}"

# 5. With no default model, the agent alias falls back to the first available model, which is never that provider.
# (An unknown model id would be refused before the fallback runs, #638.)
set_routing pi-session none
start_gateway blank
turn "pi-session fallback stored whitespace" mindstone/default nothing-sent
set_routing pi none
start_gateway blank
turn "pi fallback stored whitespace" mindstone/default nothing-sent

# 6. A stored auth.json key "$VAR" with the variable unset; then with its value in the credential's own env.
set_routing pi-session local-openai/m1
start_gateway unset
turn "pi-session stored unset" local-openai/m1 missing "${KEY_VAR}"
set_stored_key with-env
start_gateway unset
turn "pi-session stored credential env" local-openai/m1 reach "" "${STORED_ENV_VALUE}"
set_stored_key none

# 7. A header's unset variable: Pi's own error, naming that variable, in both routing modes.
python3 - <<'PY'
import json, os, pathlib
mp = pathlib.Path(os.environ["PI_CODING_AGENT_DIR"]) / "models.json"
m = json.loads(mp.read_text())
m.setdefault("providers", {})["smoke-header"] = {
    "baseUrl": f"http://127.0.0.1:{os.environ['STUB_PORT']}/header/v1",
    "api": "openai-completions",
    "apiKey": "missing-key-smoke-header-api-key-7731",
    "headers": {"X-Custom-Auth": "$SMOKE_HEADER_VALUE_MISSING"},
    "models": [{"id": "m1"}],
}
mp.write_text(json.dumps(m, indent=2) + "\n")
PY
set_routing pi smoke-header/m1
start_gateway set
turn "pi header variable" smoke-header/m1 header SMOKE_HEADER_VALUE_MISSING
set_routing pi-session smoke-header/m1
start_gateway set
turn "pi-session header variable" smoke-header/m1 header SMOKE_HEADER_VALUE_MISSING

# $1 provider id; $2 a JSON object merged into its models.json entry (a new entry when it has none).
edit_provider() {
  PROVIDER_ID="$1" PROVIDER_EDIT="$2" python3 - <<'PY'
import json, os, pathlib
mp = pathlib.Path(os.environ["PI_CODING_AGENT_DIR"]) / "models.json"
m = json.loads(mp.read_text())
m.setdefault("providers", {}).setdefault(os.environ["PROVIDER_ID"], {}).update(json.loads(os.environ["PROVIDER_EDIT"]))
mp.write_text(json.dumps(m, indent=2) + "\n")
PY
}
cp -p "${PI_CODING_AGENT_DIR}/models.json" "${SCRATCH}/models.before-7b.json"

# 7b. The local provider's key reads another provider's variable ($OPENAI_API_KEY, unset here), which its pinned
# rule refuses: both routing modes say the refusal, naming that variable and the provider's own, never as a missing
# key, nothing is sent, and the route logs it. The refusal is checked before the missing key.
edit_provider local-openai '{"apiKey": "$OPENAI_API_KEY"}'
set_routing pi local-openai/m1
start_gateway set
turn "pi refused key variable" local-openai/m1 refused "OPENAI_API_KEY,${KEY_VAR}"
set_routing pi-session local-openai/m1
start_gateway set
turn "pi-session refused key variable" local-openai/m1 refused "OPENAI_API_KEY,${KEY_VAR}"

# 7c. A key command that fails (run only with MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1): both routing modes say Pi's
# error without the command's text, in the answer and in the log.
edit_provider smoke-command "{\"baseUrl\": \"http://127.0.0.1:${STUB_PORT}/command/v1\", \"api\": \"openai-completions\", \"apiKey\": \"!false ${COMMAND_TEXT}\", \"models\": [{\"id\": \"m1\"}]}"
set_routing pi smoke-command/m1
start_gateway commands
turn "pi command key" smoke-command/m1 command
set_routing pi-session smoke-command/m1
start_gateway commands
turn "pi-session command key" smoke-command/m1 command

# 7d. A provider with no key at all (no apiKey, no stored key, no sign-in): both routing modes say it has no
# credentials, nothing is sent, and the route logs that answer whole.
edit_provider smoke-nocreds "{\"baseUrl\": \"http://127.0.0.1:${STUB_PORT}/nocreds/v1\", \"api\": \"openai-completions\", \"models\": [{\"id\": \"m1\"}]}"
set_routing pi smoke-nocreds/m1
start_gateway set
turn "pi no credentials" smoke-nocreds/m1 nocreds
set_routing pi-session smoke-nocreds/m1
start_gateway set
turn "pi-session no credentials" smoke-nocreds/m1 nocreds
cp -p "${SCRATCH}/models.before-7b.json" "${PI_CODING_AGENT_DIR}/models.json"

# 8. The variable set, the gateway restarted: the same registration carries the turn, with the value as the bearer.
set_routing pi-session local-openai/m1
start_gateway set
turn "pi-session set" local-openai/m1 reach "" "${KEY_VALUE}"
set_routing pi local-openai/m1
start_gateway set
turn "pi set" local-openai/m1 reach "" "${KEY_VALUE}"

# 9. A provider's error that wraps a refusal the gateway built: the stub answers 400 with its words, the refusal and a
# 70-character marker. The refusal is the no-credentials one, made in the same gateway process just before (the
# gateway knows only the refusals it made itself, in memory), so one process has both turns.
# The route log line is the gateway's prefix and the refusal alone, and nothing of the provider's words is logged.
# pi-session only: on the pi route a provider's error is a plain error, which writes no route log line at all.
edit_provider smoke-nocreds "{\"baseUrl\": \"http://127.0.0.1:${STUB_PORT}/nocreds/v1\", \"api\": \"openai-completions\", \"models\": [{\"id\": \"m1\"}]}"
set_routing pi-session local-openai/m1
start_gateway set
rm -f "${WRAP_FILE}"
TURN_SAVE="${WRAP_FILE}" turn "pi-session refusal to wrap" smoke-nocreds/m1 nocreds
TURN_ROUTE=pi-session turn "pi-session wrapped refusal" local-openai/m1 wrapped
rm -f "${WRAP_FILE}"
cp -p "${SCRATCH}/models.before-7b.json" "${PI_CODING_AGENT_DIR}/models.json"

if [[ "${FAILED}" != "0" ]]; then echo "Provider missing key smoke FAILED." >&2; exit 1; fi
echo "Provider missing key smoke passed."
