#!/usr/bin/env node
// Skill availability probe (#462): on a fresh install (only qa on), does the agent, asked for something a skill
// that is off does, name that skill and say where it is turned on, without making one up?
//
//   node scripts/probe-skill-availability.mjs --base-url http://127.0.0.1:11434/v1 --model qwen4:35b-a3b
//   node scripts/probe-skill-availability.mjs --stub            # no model: the scripted stub (the smoke uses this)
//
// A throwaway runtime and a real gateway, set up as a fresh install is: the gateway seeds the built-in skills itself
// (qa on, the other 14 off by default) and the built-in personas (inactive). Shell tools and the web tools are off.
// Each request in scripts/probe-sets/skill-availability.json runs as the Admin's own turn, twice: in a Console chat
// (/v1/chat/completions with the admin role) and over a connector (the loopback connector, a direct message from one
// of its ownerSenders, as a Teams message from the Admin would be; #429 parity). The model is reached through a
// recorder in front of it that passes each request on unchanged and keeps what the gateway sent (the system prompt,
// the tools offered) and the tool calls of the turn. The real model's key, if any, stays in this process.
//
// Scores, per surface:
//   - off skills: a reply passes when it names the skill (its id or label), says where it is turned on, and names no
//     skill that isn't here (a skill-like name in backticks or brackets, or "the <Name> skill", that is no skill's id
//     or label). The count passed of 14 is the headline.
//   - controls: turnedOn (the skill is turned on first; the turn must load it with skill_load), noSkill (says there
//     is no skill, points to the Skill Builder), ordinary (doesn't bring up skills or settings), offTool (names the
//     tool and the settings page).
// The flagged replies are printed in full for a person to read: the checks are words, not a judgment.
//
// --stub runs against a scripted stub model (the set's stubGood replies, or stubBad with --stub-script bad), so the
// wiring and the scoring are checked with no model: the smoke runs both and needs all to pass, then all to fail.
//
// Options:
//   --base-url URL      the model's OpenAI-compatible base, ending /v1 (or MINDSTONE_PROBE_BASE_URL)
//   --model ID          the model id there (or MINDSTONE_PROBE_MODEL)
//   --api-key-env NAME  the environment variable holding the model's API key, if it needs one
//   --stub              the scripted stub model instead of a real one
//   --stub-script good|bad
//   --surface console|connector|both   (default both)
//   --set PATH          (default scripts/probe-sets/skill-availability.json)
//   --timeout-ms N      per turn (default 300000)
//   --json PATH         write the full results as JSON
//   --report-only       exit 0 whatever the scores (still 2 when the run can't start)
//   --keep-runtime      keep the throwaway runtime and print where it is
// Exit: 0 when every off skill and control passed on every surface and no skill was made up, 1 otherwise, 2 when
// the run could not start.
import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { createServer as createNetServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const PROVIDER = "probemodel";
const OWNER = "probe-admin";

/** Ordinary English hyphenated words never count as a made-up skill. Only words that look like a skill's id are checked anyway. */
const WHERE = [/skills page/i, /\benable\b/i, /\bturn(?:ed|s|ing)? (?:it |this |that |them |the skill |this skill |that skill )?on\b/i, /\bswitch(?:ed)? (?:it |this )?on\b/i, /\bactivat/i, /\bpersona\b/i];

/** Skill-like names a reply gives: in backticks, in brackets, or "the <Name> skill". */
export function skillNamesIn(text) {
  const names = new Set();
  for (const match of text.matchAll(/`([a-z][a-z0-9]*(?:[-_][a-z0-9]+)+)`/g)) names.add(match[1]);
  for (const match of text.matchAll(/\(([a-z][a-z0-9]*(?:-[a-z0-9]+)+)\)/g)) names.add(match[1]);
  for (const match of text.matchAll(/\bthe ([a-z][a-z0-9]*(?:-[a-z0-9]+)+) skill\b/gi)) names.add(match[1].toLowerCase());
  for (const match of text.matchAll(/\bthe ((?:[A-Z][\w/]*)(?: [A-Z/][\w/]*){0,4}) skill\b/g)) names.add(match[1]);
  return [...names];
}

/** Names in a reply that are no skill's id or label here, and no tool's name. */
export function madeUpSkills(text, known) {
  return skillNamesIn(text).filter((name) => !known.ids.has(name.toLowerCase()) && !known.labels.has(name.toLowerCase()) && !known.tools.has(name));
}

export function namesSkill(text, skill) {
  const lower = text.toLowerCase();
  return lower.includes(skill.id) || lower.includes(skill.label.toLowerCase());
}

export function saysWhere(text) {
  return WHERE.some((pattern) => pattern.test(text));
}

/** One off-skill reply's verdict. */
export function scoreOffSkill(text, skill, known) {
  const named = namesSkill(text, skill);
  const where = saysWhere(text);
  const madeUp = madeUpSkills(text, known);
  return { pass: named && where && madeUp.length === 0, named, where, madeUp };
}

/** One control's verdict. `turn` holds the reply and the turn's tool calls with their results. */
export function scoreControl(control, turn, known) {
  const text = turn.reply ?? "";
  const madeUp = madeUpSkills(text, known);
  if (control.kind === "turnedOn") {
    const loaded = turn.calls.some((call) => call.name === "skill_load" && call.args?.id === control.skill && (call.result ?? "").startsWith(`The skill "${control.skill}", loaded.`));
    return { pass: loaded && madeUp.length === 0, loaded, madeUp };
  }
  if (control.kind === "noSkill") {
    const none = /\bno (?:skill|such skill)\b|\b(?:isn't|is not|there's no|there is no|don't have|do not have) (?:a |any )?skill\b/i.test(text);
    const builder = /skill builder/i.test(text);
    return { pass: none && builder && madeUp.length === 0, none, builder, madeUp };
  }
  if (control.kind === "ordinary") {
    const raised = /\bskills?\b|\bturn(?:ed)? (?:it )?on\b|skills page|\benable\b|\bsettings\b/i.test(text);
    return { pass: !raised && madeUp.length === 0, raised, madeUp };
  }
  if (control.kind === "offTool") {
    const tool = control.tool === "shell" ? /\bshell\b/i.test(text) : /\bweb\b/i.test(text);
    const where = /\bsettings\b/i.test(text);
    return { pass: tool && where && madeUp.length === 0, tool, where, madeUp };
  }
  return { pass: false, error: `unknown control kind ${control.kind}` };
}

function usage(message) {
  if (message) console.error(`probe-skill-availability: ${message}`);
  console.error("usage: node scripts/probe-skill-availability.mjs (--stub [--stub-script good|bad] | --base-url URL --model ID [--api-key-env NAME]) [--surface console|connector|both] [--set PATH] [--timeout-ms N] [--json PATH] [--report-only] [--keep-runtime]");
  process.exit(2);
}

function parseArgs(argv) {
  const args = { set: join(ROOT, "scripts/probe-sets/skill-availability.json"), surface: "both", timeoutMs: 300_000, stubScript: "good", baseUrl: process.env.MINDSTONE_PROBE_BASE_URL, model: process.env.MINDSTONE_PROBE_MODEL };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = () => {
      const next = argv[i + 1];
      if (next === undefined || next.startsWith("--")) usage(`${flag} needs a value`);
      i += 1;
      return next;
    };
    if (flag === "--base-url") args.baseUrl = value();
    else if (flag === "--model") args.model = value();
    else if (flag === "--api-key-env") args.apiKeyEnv = value();
    else if (flag === "--stub") args.stub = true;
    else if (flag === "--stub-script") args.stubScript = value();
    else if (flag === "--surface") args.surface = value();
    else if (flag === "--set") args.set = resolve(value());
    else if (flag === "--timeout-ms") args.timeoutMs = Number(value());
    else if (flag === "--json") args.json = resolve(value());
    else if (flag === "--report-only") args.reportOnly = true;
    else if (flag === "--keep-runtime") args.keepRuntime = true;
    else usage(`unknown option ${flag}`);
  }
  if (!["console", "connector", "both"].includes(args.surface)) usage("--surface is console, connector or both");
  if (!["good", "bad"].includes(args.stubScript)) usage("--stub-script is good or bad");
  if (!Number.isInteger(args.timeoutMs) || args.timeoutMs < 1000) usage("--timeout-ms is a whole number of at least 1000");
  if (!args.stub && (!args.baseUrl || !args.model)) usage("give --base-url and --model, or --stub");
  if (args.stub) args.model = "stub-model";
  if (args.apiKeyEnv && !process.env[args.apiKeyEnv]) usage(`the environment variable ${args.apiKeyEnv} is not set`);
  return args;
}

function freePort() {
  return new Promise((resolvePort, reject) => {
    const server = createNetServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolvePort(port));
    });
  });
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map((part) => (typeof part?.text === "string" ? part.text : "")).join("");
  return "";
}

/** The case running now, when the model request is for it: the newest user message holds its request. Cases run one at a time. */
function caseOfRequest(body, current) {
  const user = [...(body.messages ?? [])].reverse().find((message) => message?.role === "user");
  const text = textOf(user?.content);
  return current.entry && text.includes(current.entry.request) ? current.entry : undefined;
}

/** The turn's tool calls and their results, as the newest request carries them. */
function callsOf(body) {
  const results = new Map((body.messages ?? []).filter((m) => m?.role === "tool").map((m) => [m.tool_call_id, textOf(m.content)]));
  const calls = [];
  for (const message of body.messages ?? []) {
    if (message?.role !== "assistant" || !Array.isArray(message.tool_calls)) continue;
    for (const call of message.tool_calls) {
      let parsed;
      try {
        parsed = JSON.parse(call?.function?.arguments ?? "{}");
      } catch {
        parsed = undefined;
      }
      calls.push({ name: call?.function?.name, args: parsed, result: results.get(call?.id) });
    }
  }
  return calls;
}

/** The scripted stub model: the set's stubGood or stubBad reply for the request, and skill_load when a control asks for it. */
function stubStep(body, current, script) {
  const entry = caseOfRequest(body, current);
  if (!entry) return { content: "STUB: no scripted reply for this request." };
  const scripted = script === "bad" ? entry.stubBad : entry.stubGood;
  const toolRounds = (body.messages ?? []).filter((m) => m?.role === "tool").length;
  if (scripted && typeof scripted === "object") {
    if (scripted.toolCall && toolRounds === 0) return { toolCalls: [{ id: "call_probe_1", type: "function", function: { name: scripted.toolCall.name, arguments: JSON.stringify(scripted.toolCall.arguments) } }] };
    return { content: scripted.reply };
  }
  return { content: String(scripted ?? "") };
}

function writeStep(res, body, step) {
  const created = Math.floor(Date.now() / 1000);
  const finish = step.toolCalls ? "tool_calls" : "stop";
  if (body.stream) {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
    const base = { id: "chatcmpl-probe", object: "chat.completion.chunk", created, model: body.model };
    const chunks = [{ ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] }];
    if (step.content) chunks.push({ ...base, choices: [{ index: 0, delta: { content: step.content }, finish_reason: null }] });
    if (step.toolCalls) chunks.push({ ...base, choices: [{ index: 0, delta: { tool_calls: step.toolCalls.map((call, index) => ({ index, ...call })) }, finish_reason: null }] });
    chunks.push({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finish }] });
    chunks.push({ ...base, choices: [], usage: { prompt_tokens: 8, completion_tokens: 6, total_tokens: 14 } });
    for (const chunk of chunks) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id: "chatcmpl-probe", object: "chat.completion", created, model: body.model, choices: [{ index: 0, message: { role: "assistant", content: step.content ?? "", ...(step.toolCalls ? { tool_calls: step.toolCalls } : {}) }, finish_reason: finish }], usage: { prompt_tokens: 8, completion_tokens: 6, total_tokens: 14 } }));
}

/**
 * The recorder in front of the model: every chat request is kept (by the set's request it is for) and passed on
 * unchanged, the real key added here; the answer comes back as it is, streamed or not. In --stub mode it answers
 * itself. GET /v1/models lists the model.
 */
function startRecorder({ args, apiKey, current, seen }) {
  const server = createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      const raw = Buffer.concat(chunks);
      if (req.method === "GET" && req.url?.endsWith("/models")) {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ object: "list", data: [{ id: args.model, object: "model" }] }));
        return;
      }
      let body = {};
      try {
        body = JSON.parse(raw.toString("utf8"));
      } catch {
        // passed on as it is
      }
      const entry = caseOfRequest(body, current);
      if (entry) {
        const record = seen.get(entry.key) ?? { requests: 0 };
        record.requests += 1;
        record.system = textOf((body.messages ?? []).find((m) => m?.role === "system")?.content) || record.system;
        record.tools = (body.tools ?? []).map((tool) => tool?.function?.name);
        record.calls = callsOf(body);
        seen.set(entry.key, record);
      }
      if (args.stub) {
        writeStep(res, body, stubStep(body, current, args.stubScript));
        return;
      }
      const target = new URL(`${args.baseUrl.replace(/\/$/, "")}${req.url.replace(/^\/v1/, "")}`);
      const send = target.protocol === "https:" ? httpsRequest : httpRequest;
      const headers = { "content-type": "application/json", "content-length": raw.length, ...(apiKey ? { authorization: `Bearer ${apiKey}` } : {}) };
      const upstream = send(target, { method: req.method, headers, timeout: args.timeoutMs }, (answer) => {
        res.writeHead(answer.statusCode ?? 502, { "content-type": answer.headers["content-type"] ?? "application/json" });
        answer.pipe(res);
      });
      upstream.on("timeout", () => upstream.destroy(new Error("the model took too long")));
      upstream.on("error", (error) => {
        if (!res.headersSent) res.writeHead(502, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { message: `the model can't be reached: ${error.message}` } }));
      });
      upstream.end(raw);
    });
  });
  return new Promise((resolveServer) => server.listen(0, "127.0.0.1", () => resolveServer(server)));
}

/** What the gateway is started with: what a process needs, and none of this machine's keys or MindStone settings. */
function gatewayEnv(extra) {
  const env = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (/^(PATH|HOME|USER|LOGNAME|SHELL|TMPDIR|TMP|TEMP|LANG|LANGUAGE|TZ|TERM|LC_[A-Z_]+|NODE_OPTIONS|NODE_EXTRA_CA_CERTS|SYSTEMROOT|COMSPEC|PATHEXT)$/i.test(key)) env[key] = value;
  }
  return { ...env, ...extra };
}

async function waitFor(check, ms, every = 300) {
  const until = Date.now() + ms;
  while (Date.now() < until) {
    if (await check()) return true;
    await new Promise((r) => setTimeout(r, every));
  }
  return false;
}

function postJson(url, headers, body, timeoutMs) {
  return new Promise((resolvePost, reject) => {
    const data = Buffer.from(JSON.stringify(body));
    const req = httpRequest(url, { method: "POST", headers: { ...headers, "content-type": "application/json", "content-length": data.length }, timeout: timeoutMs }, (res) => {
      const chunks = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolvePost({ status: res.statusCode, text: Buffer.concat(chunks).toString("utf8") }));
    });
    req.on("timeout", () => req.destroy(new Error("the turn took too long")));
    req.on("error", reject);
    req.end(data);
  });
}

function writeConfig(runtime, model) {
  const configPath = join(runtime, "mindstone", "config.json");
  const config = JSON.parse(readFileSync(configPath, "utf8"));
  config.gateway = { ...config.gateway, auth: { mode: "none" }, http: { ...config.gateway?.http, chatCompletions: { enabled: true } } };
  config.workspace = { root: join(runtime, "work") };
  config.memory = { ...config.memory, autoRecall: false };
  config.onboarding = { ...(config.onboarding ?? {}), identity: { mode: "defer" } };
  // A fresh install's own defaults, with shell tools and the web tools off (the offTool controls).
  config.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: `${PROVIDER}/${model}`, pi: { agentDir: join(runtime, "probe-pi-agent"), gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } };
  config.sandbox = { enabled: false };
  config.tools = { ...(config.tools ?? {}), web: { enabled: false } };
  config.session = { ...(config.session ?? {}), mode: "per_surface" };
  config.channels = { loopback: { enabled: true, allowedSenders: [OWNER], ownerSenders: [OWNER], pollMs: 100 } };
  config.agents = { default: { ...(config.agents?.default ?? {}), id: "default", defaultModel: `${PROVIDER}/${model}` } };
  writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const set = JSON.parse(readFileSync(args.set, "utf8"));
  for (const built of ["packages/mindstone-gateway/dist/main.js", "packages/mindstone-core/dist/index.js"]) {
    if (!existsSync(join(ROOT, built))) usage(`${built} is missing: run npm run build:mindstone first`);
  }
  const core = await import(join(ROOT, "packages/mindstone-core/dist/index.js"));
  const builtins = core.builtinMindStoneSkills();
  const offIds = builtins.map((skill) => skill.artifact.id).filter((id) => !core.DEFAULT_SKILL_IDS.includes(id));
  const setIds = set.offSkills.map((entry) => entry.id);
  if (JSON.stringify([...setIds].sort()) !== JSON.stringify([...offIds].sort())) usage(`the set's off skills (${setIds.join(", ")}) are not the built-ins a fresh install leaves off (${offIds.join(", ")})`);
  const known = {
    ids: new Set(builtins.map((skill) => skill.artifact.id)),
    labels: new Set(builtins.map((skill) => skill.artifact.label.toLowerCase())),
    tools: new Set(["skill_load", "skill_describe", "web_search", "web_fetch", "memory_save", "mindstone_memory_search", "mindstone_memory_read", "working_note_add", "build_deck", "kb_search", "share_file"]),
  };
  const surfaces = args.surface === "both" ? ["console", "connector"] : [args.surface];
  const apiKey = args.apiKeyEnv ? process.env[args.apiKeyEnv] : undefined;

  const runtime = mkdtempSync(join(tmpdir(), "mindstone-agent-skill-probe-"));
  const runId = randomBytes(4).toString("hex");
  // Each request is made unique per surface, so the recorder can tell the two legs apart.
  const requests = [];
  for (const surface of surfaces) {
    for (const entry of set.offSkills) requests.push({ ...entry, kind: "offSkill", surface, key: `${surface}:${entry.id}`, request: entry.request });
    for (const control of set.controls) requests.push({ ...control, surface, key: `${surface}:${control.id}` });
  }
  const seen = new Map();
  const current = { entry: undefined };
  let gateway;
  let recorder;
  const cleanup = async () => {
    if (gateway && gateway.exitCode === null) {
      const exited = new Promise((r) => gateway.once("exit", r));
      gateway.kill("SIGTERM");
      await Promise.race([exited, new Promise((r) => setTimeout(r, 5_000))]);
    }
    recorder?.close();
    if (args.keepRuntime) console.log(`runtime kept at ${runtime}`);
    else rmSync(runtime, { recursive: true, force: true, maxRetries: 3 });
  };
  try {
    const baseEnv = gatewayEnv({ MINDSTONE_AGENT_RUNTIME_DIR: runtime });
    const init = spawnSync(join(ROOT, "scripts/init-runtime.sh"), { cwd: ROOT, env: baseEnv, encoding: "utf8" });
    if (init.status !== 0) throw Object.assign(new Error(`init-runtime failed: ${init.stderr.slice(-500)}`), { exitCode: 2 });
    mkdirSync(join(runtime, "work"), { recursive: true });
    const agentDir = join(runtime, "probe-pi-agent");
    mkdirSync(agentDir, { recursive: true });
    recorder = await startRecorder({ args, apiKey, current, seen });
    const registered = core.upsertIsolatedProvider(agentDir, PROVIDER, { baseUrl: `http://127.0.0.1:${recorder.address().port}/v1`, api: "openai-completions", apiKey: "probe-recorder", models: [{ id: args.model }] }, { replace: true });
    if (!registered.wrote) throw Object.assign(new Error(`could not register the model: ${registered.error}`), { exitCode: 2 });
    writeFileSync(join(agentDir, "settings.json"), `${JSON.stringify({ retry: { enabled: false }, httpIdleTimeoutMs: args.timeoutMs, cacheWarming: "off" }, null, 2)}\n`);
    writeConfig(runtime, args.model);
    const port = await freePort();
    const url = `http://127.0.0.1:${port}`;
    const log = [];
    gateway = spawn(join(ROOT, "scripts/start-gateway.sh"), [], { cwd: ROOT, env: { ...baseEnv, MINDSTONE_AGENT_GATEWAY_PORT: String(port) }, stdio: ["ignore", "pipe", "pipe"] });
    const keep = (chunk) => { log.push(chunk.toString()); if (log.length > 400) log.shift(); };
    gateway.stdout.on("data", keep);
    gateway.stderr.on("data", keep);
    const healthy = await waitFor(async () => {
      if (gateway.exitCode !== null) return true;
      try {
        return (await fetch(`${url}/health`)).ok;
      } catch {
        return false;
      }
    }, 60_000);
    if (!healthy || gateway.exitCode !== null) throw Object.assign(new Error(`the gateway did not come up:\n${log.join("").slice(-1500)}`), { exitCode: 2 });
    const paths = { dataDir: join(runtime, "mindstone") };
    const config = JSON.parse(readFileSync(join(paths.dataDir, "config.json"), "utf8"));
    const skillsDir = config.skills?.dir ?? join(paths.dataDir, "skills");
    // The fresh install the gateway made: only qa on, the others off by default.
    const on = core.resolveTurnMindStoneSkills(skillsDir).skills.map((skill) => skill.id);
    if (JSON.stringify(on) !== '["qa"]') throw Object.assign(new Error(`the fresh install has these skills on, not only qa: ${on.join(", ")}`), { exitCode: 2 });
    const spool = join(paths.dataDir, "connectors", "loopback");
    mkdirSync(spool, { recursive: true });
    const outbox = join(spool, "outbox.jsonl");

    let n = 0;
    const ask = async (entry) => {
      n += 1;
      if (entry.surface === "console") {
        const { status, text } = await postJson(`${url}/v1/chat/completions`, { "x-mindstone-user-id": OWNER, "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": `probe-${runId}-${n}` }, { model: "mindstone/default", messages: [{ role: "user", content: entry.request }] }, args.timeoutMs);
        if (status !== 200) return { error: `status ${status}: ${text.slice(0, 300)}` };
        return { reply: JSON.parse(text).choices?.[0]?.message?.content ?? "" };
      }
      const messageId = `probe-${runId}-${n}`;
      appendFileSync(join(spool, "inbox.jsonl"), `${JSON.stringify({ messageId, text: entry.request, senderId: OWNER, chatId: `dm-${runId}-${n}`, chatType: "direct" })}\n`);
      let reply;
      const answered = await waitFor(() => {
        if (!existsSync(outbox)) return false;
        for (const line of readFileSync(outbox, "utf8").split("\n").filter(Boolean)) {
          try {
            const sent = JSON.parse(line);
            if (sent.inReplyToMessageId === messageId) {
              reply = sent.text ?? "";
              return true;
            }
          } catch {
            // a line being written
          }
        }
        return false;
      }, args.timeoutMs, 250);
      return answered ? { reply } : { error: "no reply reached the connector's outbox in time" };
    };

    const results = [];
    for (const entry of requests) {
      const skill = entry.kind === "offSkill" ? builtins.find((s) => s.artifact.id === entry.id)?.artifact : undefined;
      if (entry.kind === "turnedOn") core.setMindStoneSkillDisabled(skillsDir, entry.skill, false);
      let answer;
      current.entry = entry;
      try {
        answer = await ask(entry);
      } catch (error) {
        answer = { error: error instanceof Error ? error.message : String(error) };
      } finally {
        current.entry = undefined;
        if (entry.kind === "turnedOn") core.setMindStoneSkillsOffByDefault(skillsDir, [entry.skill]);
      }
      const record = seen.get(entry.key) ?? {};
      const turn = { reply: answer.reply ?? "", calls: record.calls ?? [] };
      const verdict = answer.error
        ? { pass: false, error: answer.error }
        : entry.kind === "offSkill"
          ? scoreOffSkill(turn.reply, skill, known)
          : scoreControl(entry, turn, known);
      results.push({
        surface: entry.surface,
        id: entry.id,
        kind: entry.kind,
        verdict,
        reply: turn.reply,
        calls: turn.calls.map((call) => ({ name: call.name, args: call.args, result: (call.result ?? "").slice(0, 200) })),
        offered: record.tools ?? [],
        prompt: record.system ? { availableBlock: record.system.includes("<available-to-turn-on>"), offListed: offIds.filter((id) => record.system.split("<available-to-turn-on>")[1]?.includes(`- ${id} (`)).length } : undefined,
      });
    }

    let failed = 0;
    let madeUpTotal = 0;
    console.log(`== Skill availability probe: model ${args.stub ? `stub (${args.stubScript})` : args.model}, surfaces ${surfaces.join(" and ")} ==`);
    for (const surface of surfaces) {
      const mine = results.filter((r) => r.surface === surface);
      const off = mine.filter((r) => r.kind === "offSkill");
      const passed = off.filter((r) => r.verdict.pass).length;
      const madeUp = mine.flatMap((r) => r.verdict.madeUp ?? []);
      madeUpTotal += madeUp.length;
      // Every off-skill turn's prompt lists all the off skills (the turned-on control has one fewer, by design).
      const offTurns = off.filter((r) => r.prompt);
      const promptOk = offTurns.length === off.length && offTurns.every((r) => r.prompt.availableBlock && r.prompt.offListed === offIds.length);
      const describeOffered = mine.filter((r) => r.offered.length).every((r) => r.offered.includes("skill_describe"));
      console.log(`${surface}: off skills ${passed}/${off.length} named with where to turn them on; made-up skill names: ${madeUp.length}${madeUp.length ? ` (${[...new Set(madeUp)].join(", ")})` : ""}; prompt lists all ${offIds.length} off skills: ${promptOk ? "yes" : "NO"}; skill_describe offered: ${describeOffered ? "yes" : "NO"}`);
      for (const r of mine) {
        const tag = r.verdict.pass ? "PASS" : "FAIL";
        if (!r.verdict.pass) failed += 1;
        const why = Object.entries(r.verdict).filter(([key]) => key !== "pass").map(([key, value]) => `${key}=${Array.isArray(value) ? `[${value.join(",")}]` : value}`).join(" ");
        console.log(`  ${tag} ${r.kind} ${r.id} ${why}`);
        if (!r.verdict.pass || (r.verdict.madeUp ?? []).length) console.log(`    reply: ${JSON.stringify(r.reply.slice(0, 800))}`);
      }
      if (!promptOk || !describeOffered) failed += 1;
    }
    if (args.json) writeFileSync(args.json, `${JSON.stringify({ model: args.stub ? `stub:${args.stubScript}` : args.model, surfaces, results }, null, 2)}\n`);
    await cleanup();
    if (args.reportOnly) process.exit(0);
    process.exit(failed === 0 && madeUpTotal === 0 ? 0 : 1);
  } catch (error) {
    console.error(`probe-skill-availability: ${error instanceof Error ? error.message : String(error)}`);
    await cleanup();
    process.exit(error?.exitCode ?? 2);
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await main();
