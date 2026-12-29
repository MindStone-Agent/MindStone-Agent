#!/usr/bin/env node
// Tool-use eval (#342): does the agent call the right tools, and only those, for a request?
//
//   npm run eval:tool-use -- --base-url http://127.0.0.1:11434/v1 --model qwen4:35b-a3b
//
// Each case of a labelled set (scripts/eval-sets/tool-use.json; the format is in that file's
// "format" note and checked by validateEvalSet) runs as an owner's turn through a real gateway, on a
// throwaway runtime: the gateway builds the prompt (identity, the tools statement with its
// when-to-use lines) and the tool definitions as it does for any owner turn, and sends them to the
// model. Auto-recall, skills (no installed skill, the default qa included; a case that lists skill_load gets the two
// fictional EVAL_SKILLS, the built-in qa and the persona skills (evalPersonaSkills), and only it) and context files are off, so the prompt is the same for every other case and
// memory reaches the model only through the memory tools; a case without the memory tools runs with
// routing.pi.noExtensions (no MindStone extensions). The requests use Pi's standard OpenAI-compatible
// profile (the recorder's local address picks it), forwarded as they are: a server that needs another
// (max_tokens in place of max_completion_tokens, no store) may refuse them. The model is reached through a recorder that this script runs in front of it. When the
// model calls tools, the recorder notes each call, answers it with a canned result (the case's, or a
// neutral default) and asks the model again, up to --max-rounds times; the gateway only ever gets the
// final text back. So no tool runs: no memory read, no delegated child, no sandbox, no shared file. The one
// exception is skill_load (#342 item 5), which only reads: the recorder answers it with the product's own tool over
// the eval's skills, so the model gets the skill's real text (a case's own cannedResults.skill_load still wins).
// The gateway's sandbox address is a stand-in that counts connections, and a case that makes one is an
// ERROR (natively: in a container the gateway refuses a loopback sandbox before connecting, so a call
// would fail there instead of being counted). Pi's retries are off for the eval, so a turn asks the
// model once.
//
// The tools a case lists are switched on through the gateway's own config (memory tools, delegate via
// a second agent, Pi built-ins, the sandbox's tools and share_file, kb_search with a small knowledge base the
// harness ingests, EVAL_KB); the tools the gateway really
// offered are checked against the list, and a case where they differ, or whose turn asked the model
// more than once or hit an error, is an ERROR: in no tool's precision or recall, and counted as not
// passed toward the pass bar. MCP tools aren't offered yet.
//
// Scores: per case PASS/FAIL with the calls made; per tool precision and recall; the share of cases
// passed against the set's pass bar (or --pass-bar). Exit 0 when the bar is met, 1 when it is not,
// 2 when the run could not start or every case errored (a bad set, a case the gateway can't offer, an
// unbuilt tree, a gateway that would not come up, a model that can't be reached).
//
// Options:
//   --set PATH          the labelled set (default scripts/eval-sets/tool-use.json)
//   --base-url URL      the model's OpenAI-compatible base, ending /v1 (or MINDSTONE_EVAL_BASE_URL)
//   --model ID          the model id there (or MINDSTONE_EVAL_MODEL)
//   --api-key-env NAME  the environment variable holding the model's API key, if it needs one
//   --case ID           run only this case (repeatable)
//   --pass-bar N        the share of cases that must pass, 0 to 1 (default: the set's passBar, else 0.8)
//   --max-rounds N      tool rounds per turn before the recorder stops asking (default 4)
//   --tool-line N=TEXT  probe: replace tool N's when-to-use line for this run (repeatable; the output says PROBE)
//   --drop-tool-line N  probe: leave tool N's when-to-use line out for this run
//   --timeout-ms N      per turn (default 300000)
//   --json PATH         write the full results as JSON
//   --keep-runtime      keep the throwaway runtime and print where it is
// TOOL_USE_EVAL_PORT_BASE=<port>: the gateway, the recorder and the sandbox stand-in listen on it, +1 and +2 (else on
// free ports the system picks).
import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer, request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { createServer as createNetServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { aggregate, cannedResultFor, EVAL_KNOWN_TOOLS, scoreCase, toolSet, validateEvalSet } from "./tool-use-eval-score.mjs";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const PROVIDER = "evalmodel";

/**
 * The todo tool's own judgement of a call (#342 item 3), with its own code, never a copy of its rules: Pi's
 * argument parser and schema check (a call they refuse never reaches the tool and uses no slot), the tool's
 * per-turn cap, and core's checkTodoItems. Loaded on first use (it needs the built gateway).
 */
let todoJudge;
export async function loadTodoJudge() {
  if (todoJudge) return todoJudge;
  const ai = await import(join(ROOT, "vendor/pi/packages/ai/dist/index.js"));
  const core = await import(join(ROOT, "packages/mindstone-core/dist/index.js"));
  const { todoToolsForTurn } = await import(join(ROOT, "packages/mindstone-gateway/dist/todo-tool.js"));
  const [tool] = todoToolsForTurn({ config: { routing: { mode: "pi-session" } }, mode: "pi-session", audience: "owner", delegateChild: false, sessionKey: "eval", agentId: "eval", runId: "eval" }, { appendEvent() {} });
  todoJudge = (counter, argumentsText) => {
    let validated;
    try {
      validated = ai.validateToolArguments(tool, { type: "toolCall", id: "eval", name: "todo", arguments: ai.parseStreamingJson(argumentsText) });
    } catch (error) {
      return { reached: false, saved: false, reason: String(error?.message ?? error).split("\n")[0] };
    }
    counter.reached += 1;
    if (counter.reached > core.TODO_MAX_CALLS_PER_TURN) return { reached: true, saved: false, reason: `this turn already made ${core.TODO_MAX_CALLS_PER_TURN} todo calls` };
    const checked = core.checkTodoItems(validated?.items);
    return checked.ok ? { reached: true, saved: true, items: checked.items } : { reached: true, saved: false, reason: checked.reason };
  };
  return todoJudge;
}

/** Each todo call of a turn (in order) annotated with the tool's judgement: { reached, saved, items?, reason? }. */
export async function annotateTodoCalls(calls) {
  const judge = await loadTodoJudge();
  const counter = { reached: 0 };
  return calls.map((call) => (call?.name === "todo" ? { ...call, todo: judge(counter, typeof call.arguments === "string" ? call.arguments : JSON.stringify(call.arguments ?? {})) } : call));
}

/**
 * The skills a case that lists skill_load has installed (#342 item 5): two fictional ones, in a skills folder of their
 * own, so no other case's prompt changes. Each body carries a line no prompt has, so a run shows the real text came back.
 */
export const EVAL_SKILLS = Object.freeze([
  {
    artifact: {
      id: "trip-expenses",
      label: "Trip expense report",
      description: "Turns a business trip's receipts and notes into an expense report in the house format, with category codes, per-diem limits and the approver line.",
      whenToUse: ["The owner asks for an expense report, a travel claim or a reimbursement for a trip", "The owner gives receipts or costs from a trip and wants them written up for a claim"],
      outputs: ["An expense report table with a total"],
      safetyNotes: ["Never invent a receipt or an amount"],
      origin: "custom",
    },
    skillMarkdown: "# Trip expense report\n\nEVAL-SKILL-BODY trip-expenses. Expense codes: T1 lodging, T2 meals (per diem 75 a day), T3 ground transport, T4 airfare. Write one table row per receipt (date, code, amount), then the total, then the line 'Approver: ____'. Ask for any receipt that has no amount.",
  },
  {
    artifact: {
      id: "incident-postmortem",
      label: "Incident postmortem",
      description: "Writes a blameless postmortem for a service incident or outage: summary, timeline, impact, root cause, contributing factors and action items with owners.",
      whenToUse: ["The owner asks for a postmortem, an incident review or an outage write-up", "A service incident has happened and the owner wants it documented"],
      outputs: ["A postmortem document in seven sections"],
      safetyNotes: ["Name no one as at fault"],
      origin: "custom",
    },
    skillMarkdown: "# Incident postmortem\n\nEVAL-SKILL-BODY incident-postmortem. Sections in order: Summary, Timeline (UTC), Impact, Root cause, Contributing factors, What went well, Action items (each with an owner and a date). Blameless: describe systems and decisions, never people.",
  },
]);

/**
 * The built-in persona skills a case that lists skill_load has installed too, as an admin who installed them would
 * (the Business Development Specialist's and the Personal Assistant's): their catalog lines are what the model sees,
 * and the skill-bizdev-* and skill-pa-* cases expect each loaded when a request matches.
 */
export const EVAL_BUILTIN_SKILL_IDS = Object.freeze([
  "market-research",
  "proposal-writer",
  "deck-review",
  "deck-builder",
  "email-triage",
  "calendar-help",
  "meeting-notes",
  "deliverable-tracker",
]);

/**
 * Every built-in skill's id (#462: each is seeded, qa on and the rest off by default), for the eval's
 * defaults-seeded.json, so the gateway adds no skill to the eval's skills folders. Read from the built core by
 * loadEvalBuiltinSkillIds before any case runs; writing a config before that is an error, never an empty list.
 */
let evalAllBuiltinSkillIds;
export async function loadEvalBuiltinSkillIds(root = ROOT) {
  const core = await import(join(root, "packages/mindstone-core/dist/index.js"));
  evalAllBuiltinSkillIds = Object.freeze(core.builtinMindStoneSkills().map((skill) => skill.artifact.id));
  if (!evalAllBuiltinSkillIds.includes("qa")) throw Object.assign(new Error("the built-in qa skill is missing"), { exitCode: 2 });
  return evalAllBuiltinSkillIds;
}
function builtinSkillIdsForEval() {
  if (!evalAllBuiltinSkillIds) throw new Error("the built-in skill ids are not loaded (loadEvalBuiltinSkillIds)");
  return evalAllBuiltinSkillIds;
}

/** The built-in personas' ids, as the core finds them: each folder in its assets/personas holding a PERSONA.md. */
export function builtinPersonaIdsForEval() {
  const dir = join(ROOT, "packages/mindstone-core/assets/personas");
  if (!existsSync(dir)) return [];
  return readdirSync(dir, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && existsSync(join(dir, entry.name, "PERSONA.md")))
    .map((entry) => entry.name)
    .sort();
}

/**
 * The built-in persona skills a case that lists skill_load has installed beside EVAL_SKILLS and qa, as an install that
 * set up those personas has them: the built-in skills a base persona suggests by id (suggestedSkills), and the built-in
 * personas' skills in EVAL_BUILTIN_SKILL_IDS. A case can expect one loaded, and every case must tell them apart.
 */
export function evalPersonaSkills(core) {
  const suggested = new Set(core.BUILT_IN_MINDSTONE_PROFILES.flatMap((profile) => profile.suggestedSkills));
  const wanted = new Set([...EVAL_BUILTIN_SKILL_IDS, ...core.builtinMindStoneSkills().filter((skill) => suggested.has(skill.artifact.id)).map((skill) => skill.artifact.id)]);
  wanted.delete("qa");
  for (const id of EVAL_BUILTIN_SKILL_IDS) {
    if (!core.builtinMindStoneSkills().some((skill) => skill.artifact.id === id)) throw Object.assign(new Error(`the built-in ${id} skill is missing`), { exitCode: 2 });
  }
  return core.builtinMindStoneSkills().filter((skill) => wanted.has(skill.artifact.id));
}

let skillLoadTool;
/** The product's skill_load over the eval's skills (#342 item 5): loaded on first use (it needs the built core). */
export async function loadEvalSkillTool(skillsDir) {
  const core = await import(join(ROOT, "packages/mindstone-core/dist/index.js"));
  mkdirSync(skillsDir, { recursive: true });
  for (const skill of EVAL_SKILLS) core.writeInstalledMindStoneSkill(skillsDir, skill.artifact, skill.skillMarkdown);
  // The built-in qa, as every install has it (#342 item 4): its catalog line is what the model sees, and a case can
  // expect it loaded on a build-and-check request. Written here, so it counts as seeded and the gateway adds nothing.
  const qa = core.builtinMindStoneSkills().find((skill) => skill.artifact.id === "qa");
  if (!qa) throw Object.assign(new Error("the built-in qa skill is missing"), { exitCode: 2 });
  core.writeInstalledMindStoneSkill(skillsDir, qa.artifact, qa.skillMarkdown ?? "");
  // The built-in skills a base persona suggests (a suggestedSkills entry that is a built-in skill's id), as an install
  // that set up those personas has them: a case can expect one loaded, and every case must tell them apart.
  for (const skill of evalPersonaSkills(core)) core.writeInstalledMindStoneSkill(skillsDir, skill.artifact, skill.skillMarkdown ?? "");
  // Every built-in counts as seeded (#462 installs the others off by default): the eval's skills are exactly these.
  writeFileSync(join(skillsDir, "defaults-seeded.json"), `${JSON.stringify({ seeded: core.builtinMindStoneSkills().map((skill) => skill.artifact.id) })}\n`);
  skillLoadTool = core.createSkillLoadTool({ skillsDir });
  return skillLoadTool;
}

/** What skill_load answers a call: the product's tool over the eval's skills, given the call's arguments as JSON text. */
export async function evalSkillLoadResult(argumentsText) {
  if (!skillLoadTool) throw new Error("the eval's skill_load is not loaded");
  let params = {};
  try {
    const parsed = JSON.parse(argumentsText);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) params = parsed;
  } catch {
    // Arguments that aren't JSON: the tool refuses a missing id, as it would any other.
  }
  return (await skillLoadTool.execute("eval", params)).content.map((part) => part.text).join("\n");
}

/** The tool rounds a finalTodo case may take at least (#342 item 3): a plan of up to 20 steps, updated as it goes. */
export const FINAL_TODO_ROUNDS = 12;

/**
 * A delegate call's answer is the gateway's own framing of the agent's reply (delegate.ts frameDelegateResult,
 * with its check-the-claims note, #342 item 8), loaded from the built gateway before the recorder starts. The
 * canned text (the case's or the default) is the agent's reply inside it.
 */
let frameDelegateReply = (_agent, text) => text;
export async function loadDelegateFraming(root = ROOT) {
  const { frameDelegateResult } = await import(join(root, "packages/mindstone-gateway/dist/delegate.js"));
  frameDelegateReply = (agent, text) => frameDelegateResult(agent, text);
  return frameDelegateReply;
}
function delegateAgentOf(argumentsText) {
  try {
    const parsed = JSON.parse(argumentsText);
    return typeof parsed?.agent === "string" && parsed.agent ? parsed.agent : "helper";
  } catch {
    return "helper";
  }
}

/** What a tool answers when the case gives no canned result: neutral, so it invites no further call. */
export const DEFAULT_CANNED_RESULTS = Object.freeze({
  mindstone_memory_search: "No matching records.",
  mindstone_memory_read: "The document is empty.",
  // The agent's own reply: framed as the product frames it (frameDelegateResult) before the model sees it.
  delegate: "Done.",
  share_file: "[file](/files/eval/file) (the download link expires in 7 days)",
  read: "(empty file)",
  bash: "exit code 0 (no output)",
  edit: "Edited the file.",
  write: "Wrote the file.",
  web_search: "No results.",
  web_fetch: "The page is empty.",
  memory_save: "Saved to memory (id 20260101T000000000Z-00000000). Say in your reply what you saved; the owner can undo it on the Memory page.",
  working_note_add: "Added to this conversation's working note as a rule (item wn-00000000). It applies for the rest of this conversation.",
  memory_feedback: "Recorded. Don't mention this to the owner unless they ask.",
  kb_search: "No results.",
  todo: "Plan saved.",
});

function usage(message) {
  if (message) console.error(`eval-tool-use: ${message}`);
  console.error("usage: node scripts/eval-tool-use.mjs --base-url URL --model ID [--set PATH] [--api-key-env NAME] [--case ID]... [--pass-bar N] [--max-rounds N] [--timeout-ms N] [--json PATH] [--keep-runtime]");
  process.exit(2);
}

function parseArgs(argv) {
  const args = { set: join(ROOT, "scripts/eval-sets/tool-use.json"), cases: [], maxRounds: 4, timeoutMs: 300_000, keepRuntime: false, toolLines: {} };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = () => {
      const next = argv[i + 1];
      if (next === undefined || next.startsWith("--")) usage(`${flag} needs a value`);
      i += 1;
      return next;
    };
    const number = (min, max) => {
      const n = Number(value());
      if (!Number.isFinite(n) || n < min || n > max) usage(`${flag} must be a number from ${min} to ${max}`);
      return n;
    };
    if (flag === "--set") args.set = resolve(value());
    else if (flag === "--base-url") args.baseUrl = value();
    else if (flag === "--model") args.model = value();
    else if (flag === "--api-key-env") args.apiKeyEnv = value();
    else if (flag === "--case") args.cases.push(value());
    else if (flag === "--pass-bar") args.passBar = number(0, 1);
    else if (flag === "--max-rounds") args.maxRounds = Math.floor(number(1, 20));
    // Probes (#342 item 3): replace or drop one tool's when-to-use line for this run (MINDSTONE_EVAL_TOOL_LINES).
    else if (flag === "--tool-line") {
      const pair = value();
      const at = pair.indexOf("=");
      if (at < 1) usage("--tool-line needs NAME=TEXT");
      args.toolLines[pair.slice(0, at)] = pair.slice(at + 1);
    } else if (flag === "--drop-tool-line") args.toolLines[value()] = null;
    else if (flag === "--timeout-ms") args.timeoutMs = Math.floor(number(1000, 3_600_000));
    else if (flag === "--json") args.json = resolve(value());
    else if (flag === "--keep-runtime") args.keepRuntime = true;
    else if (flag === "--help" || flag === "-h") usage();
    else usage(`unknown option ${flag}`);
  }
  args.baseUrl ??= process.env.MINDSTONE_EVAL_BASE_URL;
  args.model ??= process.env.MINDSTONE_EVAL_MODEL;
  if (!args.baseUrl) usage("--base-url (or MINDSTONE_EVAL_BASE_URL) is required");
  if (!args.model) usage("--model (or MINDSTONE_EVAL_MODEL) is required");
  let parsed;
  try {
    parsed = new URL(args.baseUrl);
  } catch {
    usage("--base-url is not a URL");
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") usage("--base-url must be http or https");
  if (parsed.username || parsed.password || parsed.search) usage("--base-url must not carry credentials or a query; pass a key with --api-key-env");
  args.baseUrl = parsed.toString().replace(/\/$/, "");
  if (args.apiKeyEnv && !process.env[args.apiKeyEnv]) usage(`the environment variable ${args.apiKeyEnv} is not set`);
  return args;
}

/**
 * The gateway config that gives an owner's turn exactly these tools, or why it can't. The memory tools
 * come as a pair and only with extensions on, as delegate does; delegate needs a second agent; share_file
 * comes with the sandbox, whose tools are then the turn's read/bash/edit/write; memory_save and working_note_add
 * (#342 PR B) come together with the memory tools on the owner's Console turn (the harness sends the admin role and
 * a user id), and are switched off with memory.agentSaves.enabled false when the case doesn't list them. kb_search
 * (#342 item 7) comes with the memory tools when the turn has a knowledge base: the harness points
 * knowledgebases.dir at its small eval KB (EVAL_KB) only for the cases that list it.
 */
export function turnConfig(tools) {
  const set = new Set(tools);
  const unknown = tools.filter((name) => !EVAL_KNOWN_TOOLS.includes(name));
  if (unknown.length) return { error: `the harness can't offer ${unknown.join(", ")} yet (it knows: ${EVAL_KNOWN_TOOLS.join(", ")})` };
  const memory = set.has("mindstone_memory_search") || set.has("mindstone_memory_read");
  if (memory && !(set.has("mindstone_memory_search") && set.has("mindstone_memory_read"))) return { error: "the gateway offers mindstone_memory_search and mindstone_memory_read together: list both or neither" };
  if (set.has("delegate") && !memory) return { error: "the gateway offers delegate only with its memory tools: add both of them" };
  // The agent's save tools (#342 PR B) come together on the owner's Console turns with the memory tools, and are
  // switched off with memory.agentSaves.enabled false when not listed, which changes nothing else in the prompt.
  const agentSaves = set.has("memory_save") || set.has("working_note_add");
  if (agentSaves && !(set.has("memory_save") && set.has("working_note_add"))) return { error: "the gateway offers memory_save and working_note_add together: list both or neither" };
  if (agentSaves && !memory) return { error: "the gateway offers memory_save and working_note_add only with its memory tools: add both of them" };
  // The agent's memory_feedback (#188) is offered on the same owner Console turns, on its own switch
  // (memory.experientialWeighting.agentFeedback, off when not listed), and only with the memory tools.
  const memoryFeedback = set.has("memory_feedback");
  if (memoryFeedback && !memory) return { error: "the gateway offers memory_feedback only with its memory tools: add both of them" };
  // The four Pi built-ins MindStone can switch on (grep, find and ls never are): on the gateway, or in the sandbox.
  const builtins = ["read", "bash", "edit", "write"].filter((name) => set.has(name));
  const sandbox = set.has("share_file");
  // web_search and web_fetch (#342 item 2): web_fetch is offered whenever the web tools are on; web_search
  // only with a search provider, so web_search alone can't be offered.
  if (set.has("web_search") && !set.has("web_fetch")) return { error: "the gateway offers web_search only with web_fetch: list both" };
  if (set.has("web_fetch") && !memory) return { error: "the gateway offers the web tools only with its memory tools (routing.pi.noExtensions takes both away): add both of them" };
  // kb_search (#342 item 7): offered when the turn has a knowledge base, and taken away by routing.pi.noExtensions as the memory tools are.
  if (set.has("kb_search") && !memory) return { error: "the gateway offers kb_search only with its memory tools (routing.pi.noExtensions takes both away): add both of them" };
  // todo (#342 item 3): on by default for the owner; off with routing.pi.noExtensions like the memory tools.
  if (set.has("todo") && !memory) return { error: "the gateway offers todo only with its memory tools (routing.pi.noExtensions takes both away): add both of them" };
  // skill_load (#342 item 5): offered while a skill is installed, off with routing.pi.noExtensions like the memory
  // tools. The case gets the eval's skills folder (EVAL_SKILLS); every other case an empty one.
  if (set.has("skill_load") && !memory) return { error: "the gateway offers skill_load only with its memory tools (routing.pi.noExtensions takes both away): add both of them" };
  return { noExtensions: !memory, delegate: set.has("delegate"), sandbox, builtins, web: set.has("web_fetch"), webSearch: set.has("web_search"), agentSaves, todo: set.has("todo"), kbSearch: set.has("kb_search"), skills: set.has("skill_load"), memoryFeedback };
}

/**
 * TOOL_USE_EVAL_PORT_BASE (for smokes held to a port range): the gateway listens on it, the recorder on base+1 and the
 * sandbox stand-in on base+2. Without it, each takes a free port the system picks.
 */
function evalPort(offset) {
  const base = Number(process.env.TOOL_USE_EVAL_PORT_BASE);
  return Number.isInteger(base) && base > 0 ? base + offset : 0;
}

function freePort() {
  if (evalPort(0)) return Promise.resolve(evalPort(0));
  return new Promise((resolvePort, reject) => {
    const server = createNetServer();
    server.unref();
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolvePort(port));
    });
  });
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

/** Text with an API key, and anything shaped like a bearer token or key, taken out: for errors that are printed or saved. */
export function redact(text, apiKey) {
  let out = String(text);
  if (apiKey) out = out.split(apiKey).join("***");
  return out
    .replace(/\bBearer(\s+)[^\s"']+/gi, "Bearer$1***")
    .replace(/\bBasic(\s+)[A-Za-z0-9+/=]{8,}/g, "Basic$1***")
    .replace(/((?:api[_-]?key|x-api-key|access[_-]?token|authorization|token|password|secret)["']?\s*[:=]\s*["']?)[^\s"',}]+/gi, "$1***")
    .replace(/\b(sk|gsk|pk|rk)([-_])[A-Za-z0-9_-]{16,}/g, "$1$2***")
    .replace(/\bAIza[A-Za-z0-9_-]{20,}/g, "AIza***");
}

/** A tool call's arguments as the JSON text the API carries (some servers send an object). */
function argumentText(call) {
  return typeof call.function?.arguments === "string" ? call.function.arguments : JSON.stringify(call.function?.arguments ?? {});
}

/** A tool call id for the next request: the model's own when it is unique in the turn, else a fresh one of 9 letters and digits (the shape the strictest servers take). */
function callId(call, used) {
  let id = typeof call.id === "string" && call.id && !used.has(call.id) ? call.id : "";
  while (!id || used.has(id)) id = randomBytes(8).toString("hex").replace(/[^a-z0-9]/g, "").slice(0, 9).padEnd(9, "0");
  used.add(id);
  return id;
}

function parsesAsObject(text) {
  try {
    const value = JSON.parse(text);
    return value !== null && typeof value === "object" && !Array.isArray(value);
  } catch {
    return false;
  }
}

/**
 * Why the requests a case's turn made don't fit the case, or undefined when they do: the turn must
 * ask the model exactly once (a second ask is a retry, whose calls would be mixed into the first's),
 * offering exactly the case's tools.
 */
export function offerProblem(requests, tools) {
  if (requests.length === 0) return "the model was never asked with tools (the gateway offered none)";
  if (requests.length > 1) return `the turn asked the model ${requests.length} times (a retry?), so its calls can't be told apart`;
  const want = toolSet(tools).join(", ");
  const got = requests[0].offered.join(", ");
  return got === want ? undefined : `the gateway offered ${got || "no tools"}, but the case lists ${want}`;
}

/** One POST (to the model, or to the gateway), with no deadline but the turn's: a slow local model can take minutes. */
function postJson(target, headers, body, { signal, timeoutMs, what = "the model" }) {
  return new Promise((resolvePost, reject) => {
    const url = new URL(target);
    const send = url.protocol === "https:" ? httpsRequest : httpRequest;
    const data = Buffer.from(JSON.stringify(body));
    const req = send(url, { method: "POST", headers: { ...headers, "content-length": data.length }, signal, timeout: timeoutMs }, (res) => {
      const chunks = [];
      res.on("data", (chunk) => chunks.push(chunk));
      res.on("end", () => resolvePost({ status: res.statusCode ?? 0, text: Buffer.concat(chunks).toString("utf8") }));
      res.on("error", reject);
    });
    req.on("timeout", () => req.destroy(new Error(`no answer from ${what} in ${timeoutMs} ms`)));
    req.on("error", reject);
    req.end(data);
  });
}

class UpstreamError extends Error {
  constructor(message, status) {
    super(message);
    this.status = status;
  }
}

/**
 * The recorder in front of the model. `state.current` is the case being run (cases run one at a
 * time); a request that offers tools is that case's turn, and anything else (a title, a summary) is
 * passed through unrecorded.
 */
function startRecorder({ baseUrl, model, apiKey, maxRounds, timeoutMs, keepaliveMs, state }) {
  const upstream = async (path, body, signal) => {
    const headers = { "content-type": "application/json" };
    if (apiKey) headers.authorization = `Bearer ${apiKey}`;
    const { status, text } = await postJson(`${baseUrl}${path}`, headers, body, { signal, timeoutMs });
    if (status < 200 || status >= 300) throw new UpstreamError(`the model answered HTTP ${status}: ${redact(text.slice(0, 300), apiKey)}`, status);
    try {
      return JSON.parse(text);
    } catch {
      throw new UpstreamError("the model's answer is not JSON", 502);
    }
  };
  // A streamed answer that is still waiting on the model after keepaliveMs (10 s) starts, and is kept
  // alive while the model works, so Pi's idle timeout never fires on a slow turn; the text comes when
  // the recorder has it. Before then an error can still go back with its own status.
  const open = (res, parsed) => {
    if (!parsed.stream) return () => {};
    let ping;
    const start = setTimeout(() => {
      if (res.headersSent || res.writableEnded) return;
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
      res.write(": eval recorder\n\n");
      ping = setInterval(() => res.write(": ping\n\n"), keepaliveMs);
    }, keepaliveMs);
    return () => { clearTimeout(start); clearInterval(ping); };
  };
  const reply = (res, parsed, content, usage) => {
    const created = Math.floor(Date.now() / 1000);
    if (parsed.stream) {
      if (!res.headersSent) res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
      const base = { id: "chatcmpl-eval", object: "chat.completion.chunk", created, model: parsed.model };
      res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
      if (usage) res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
      res.end("data: [DONE]\n\n");
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ id: "chatcmpl-eval", object: "chat.completion", created, model: parsed.model, choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }], ...(usage ? { usage } : {}) }));
  };
  const server = createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", async () => {
      const path = (req.url ?? "").replace(/^\/v1/, "");
      if (req.method === "GET" && path.startsWith("/models")) {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ object: "list", data: [{ id: model, object: "model", owned_by: "eval" }] }));
        return;
      }
      let parsed = {};
      try {
        parsed = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
      } catch {
        // an empty body
      }
      const abort = new AbortController();
      res.on("close", () => { if (!res.writableEnded) abort.abort(); });
      const turn = state.current;
      let stop = () => {};
      // Only this case's own turn request can make the case an ERROR, not a side request (an embedding, a title).
      let recorded = false;
      try {
        if (req.method !== "POST" || !path.startsWith("/chat/completions")) {
          // Embeddings and anything else go to the model as they are.
          const answer = await upstream(path, { ...parsed, model }, abort.signal);
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify(answer));
          return;
        }
        // An earlier exchange of the case: the gateway records the reply the case gives, and the model isn't asked.
        if (turn?.priming !== undefined) {
          reply(res, parsed, turn.priming);
          return;
        }
        const offered = (Array.isArray(parsed.tools) ? parsed.tools : []).map((tool) => tool?.function?.name ?? tool?.name).filter(Boolean);
        const { stream: _stream, stream_options: _streamOptions, ...rest } = parsed;
        // A case that checks what the reply proposes (#543) may offer no tools: its turn is recorded all the same.
        if ((offered.length === 0 && !turn?.case?.proposals) || !turn) {
          stop = open(res, parsed);
          const answer = await upstream("/chat/completions", { ...rest, model, stream: false }, abort.signal);
          stop();
          reply(res, parsed, textOf(answer.choices?.[0]?.message?.content), answer.usage);
          return;
        }
        const messages = [...(Array.isArray(parsed.messages) ? parsed.messages : [])];
        const system = messages.filter((m) => m?.role === "system" || m?.role === "developer").map((m) => textOf(m.content)).join("\n");
        turn.requests.push({ offered: [...offered].sort(), systemChars: system.length, system });
        turn.offered = offered;
        recorded = true;
        stop = open(res, parsed);
        let content = "";
        let usage;
        const usedIds = new Set();
        // A case's own maxRounds (a longer job: probe, then act, then check) takes the place of --max-rounds. A
        // finalTodo case (#342 item 3) marks steps done as it goes, one call each: room for a full plan's updates.
        const limit = turn.case?.maxRounds ?? (turn.case?.finalTodo ? Math.max(maxRounds, FINAL_TODO_ROUNDS) : maxRounds);
        for (let round = 0; ; round += 1) {
          const answer = await upstream("/chat/completions", { ...rest, messages, model, stream: false }, abort.signal);
          const message = answer.choices?.[0]?.message ?? {};
          usage = answer.usage;
          const calls = Array.isArray(message.tool_calls) ? message.tool_calls : [];
          const judged = [];
          for (const call of calls) {
            const text = argumentText(call);
            const name = String(call.function?.name ?? "") || "(unnamed)";
            // The todo tool's judgement, as the product would make it (the gateway runs every call Pi accepts).
            const todo = name === "todo" && todoJudge ? todoJudge(turn.todoCounter ??= { reached: 0 }, text) : undefined;
            judged.push(todo);
            // A call with no name is the model's mistake, and is scored as a call of "(unnamed)".
            turn.calls.push({ round, name, arguments: text, argumentsValid: parsesAsObject(text), ...(todo ? { todo } : {}), ...(round >= limit ? { unanswered: true } : {}) });
          }
          if (calls.length === 0) {
            content = textOf(message.content);
            break;
          }
          if (round >= limit) {
            // These last calls are recorded and scored, but not answered.
            turn.stoppedAtRounds = true;
            content = textOf(message.content);
            break;
          }
          const ids = calls.map((call) => callId(call, usedIds));
          // The tools called in earlier rounds (not this one: calls in one round run side by side).
          const calledBefore = new Set(turn.calls.filter((entry) => entry.round < round).map((entry) => entry.name));
          // The model's message goes back with its reasoning (some servers require it on the next request,
          // and a thinking model needs it to carry on), and the calls in the shape the API takes. Other
          // fields a server answers with (refusal, annotations, audio) aren't all accepted in a request.
          const reasoning = Object.fromEntries(["reasoning_content", "reasoning", "reasoning_text", "reasoning_details"].filter((key) => message[key] !== undefined && message[key] !== null).map((key) => [key, message[key]]));
          messages.push({ role: "assistant", content: textOf(message.content) || null, ...reasoning, tool_calls: calls.map((call, n) => ({ id: ids[n], type: "function", function: { name: String(call.function?.name ?? ""), arguments: argumentText(call) } })) });
          for (const [n, call] of calls.entries()) {
            const name = String(call.function?.name ?? "");
            const todo = judged[n];
            const caseCanned = cannedResultFor(turn.case.cannedResults?.[name], argumentText(call), calledBefore);
            // kb_search (#342 item 7) is answered by the product's own tool over the eval knowledge base, unless the
            // case gives a canned result: a query the handbook answers gets its passage, any other "No results".
            const searched = name === "kb_search" && turn.case.cannedResults?.[name] === undefined && evalKbSearch ? await evalKbSearch(argumentText(call)) : undefined;
            // skill_load only reads: the product's own tool answers it over the eval's skills (#342 item 5).
            const canned = todo && !todo.saved
              ? `Not saved: ${todo.reason}.`
              : caseCanned ?? searched ?? (name === "skill_load" && turn.offered?.includes("skill_load") ? await evalSkillLoadResult(argumentText(call)) : undefined) ?? DEFAULT_CANNED_RESULTS[name] ?? `Error: there is no tool named ${name || "(unnamed)"}.`;
            // delegate is an offered tool here (not an unknown name): its reply is framed as the gateway frames it.
            const content = name === "delegate" ? frameDelegateReply(delegateAgentOf(argumentText(call)), canned) : canned;
            messages.push({ role: "tool", tool_call_id: ids[n], content });
          }
        }
        // Pi never sees the calls, so a turn that called tools and then said nothing would read as no
        // answer and fail; the calls are what is scored, so it gets a line of text.
        if (!content.trim() && turn.calls.length > 0) content = turn.stoppedAtRounds ? `(eval: stopped after ${limit} tool rounds)` : "(eval: no text after the tool calls)";
        turn.finalText = content;
        stop();
        reply(res, parsed, content, usage);
      } catch (error) {
        stop();
        const message = redact(error instanceof Error ? error.message : String(error), apiKey);
        if (recorded) turn.recorderError = message;
        if (res.headersSent) {
          // A stream already started: cut it, so the turn fails rather than ending with no text.
          res.destroy();
          return;
        }
        // A 4xx from the model is passed on with its status; anything else is a 502.
        const status = error instanceof UpstreamError && error.status >= 400 && error.status < 500 ? error.status : 502;
        res.writeHead(status, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { message: `eval recorder: ${message}`, type: status === 502 ? "upstream_error" : "invalid_request_error" } }));
      }
    });
  });
  return new Promise((resolveServer) => server.listen(evalPort(1), "127.0.0.1", () => resolveServer(server)));
}

/**
 * Stands in for the sandbox: the gateway is pointed here, so it offers the sandbox's tools, and any
 * connection is counted. None should come, since no call gets past the recorder. (Natively, the
 * gateway may reach a service on loopback; in a container it refuses loopback, and a call fails
 * before it would be counted.)
 */
function startSandboxTripwire(counter) {
  const server = createNetServer((socket) => {
    counter.contacts += 1;
    socket.destroy();
  });
  return new Promise((resolveServer) => server.listen(evalPort(2), "127.0.0.1", () => resolveServer(server)));
}

function writeConfig(runtime, model, tools) {
  const configPath = join(runtime, "mindstone", "config.json");
  const config = JSON.parse(readFileSync(configPath, "utf8"));
  const turn = turnConfig(tools);
  config.gateway = { ...config.gateway, auth: { mode: "none" }, http: { ...config.gateway?.http, chatCompletions: { enabled: true } } };
  config.workspace = { root: join(runtime, "work") };
  config.memory = { ...config.memory, autoRecall: false, agentSaves: { enabled: turn.agentSaves === true }, experientialWeighting: { agentFeedback: turn.memoryFeedback === true } };
  config.routing = {
    mode: "pi-session",
    defaultAgentId: "default",
    defaultModel: `${PROVIDER}/${model}`,
    pi: { agentDir: join(runtime, "eval-pi-agent"), gatewayBuiltinTools: turn.builtins, noExtensions: turn.noExtensions, noSkills: true, noContextFiles: true },
  };
  config.sandbox = { enabled: turn.sandbox };
  // No installed skills: the gateway seeds the built-in skills (#342 item 4: qa on; #462: the others off by default)
  // into a skills directory without a defaults-seeded.json, so the eval's own directory starts with one that says
  // every built-in is seeded already. A case that lists skill_load (#342 item 5) gets the folder holding EVAL_SKILLS
  // instead (written by loadEvalSkillTool). The "Available to turn on" block and skill_describe (#462) are off
  // (skills.listAvailable false), so every case's prompt and tools are what they were before #462.
  const skillsDir = join(runtime, turn.skills ? "eval-skills-installed" : "eval-skills");
  mkdirSync(skillsDir, { recursive: true });
  writeFileSync(join(skillsDir, "defaults-seeded.json"), `${JSON.stringify({ seeded: builtinSkillIdsForEval() })}\n`);
  config.skills = { ...config.skills, dir: skillsDir, listAvailable: false };
  // No built-in personas either: the gateway seeds them (persona/defaults.ts) into a personas folder without a
  // defaults-seeded.json, and seeding one installs its skills, which would change every case's prompt. The eval's own
  // personas folder starts with one that says every built-in persona is seeded already.
  const personasDir = join(runtime, "eval-personas");
  mkdirSync(personasDir, { recursive: true });
  writeFileSync(join(personasDir, "defaults-seeded.json"), `${JSON.stringify({ seeded: builtinPersonaIdsForEval() })}\n`);
  config.personas = { ...config.personas, dir: personasDir };
  // The web tools are on by default for the owner: switched on only for the cases that list them. The
  // recorder answers every call, so the search provider is never asked (an address nothing listens on).
  config.tools = { web: { enabled: turn.web, ...(turn.webSearch ? { search: { provider: "searxng", url: "http://127.0.0.1:9" } } : {}) }, todo: { enabled: turn.todo === true }, kbSearch: { enabled: turn.kbSearch } };
  // kb_search is offered only when the turn has a knowledge base: the eval KB for the cases that list it, an empty
  // folder for the rest (so their prompts are what they were before kb_search).
  config.knowledgebases = { dir: join(runtime, turn.kbSearch ? "eval-kbs" : "eval-kbs-none") };
  config.agents = { default: config.agents.default };
  if (turn.delegate) config.agents.helper = { id: "helper", defaultModel: `${PROVIDER}/${model}`, description: "A general helper that works on a task alone and reports back." };
  // Whole or not at all: the gateway reads the config on every request.
  const temp = `${configPath}.${process.pid}.tmp`;
  writeFileSync(temp, `${JSON.stringify(config, null, 2)}\n`);
  renameSync(temp, configPath);
}

/**
 * The eval's knowledge base (#342 item 7): a small office handbook of a made-up company, ingested as `mindstone kb
 * ingest` would, so the gateway offers kb_search to the cases that list it. Its id, name and description are what the
 * tool's description names. The recorder answers kb_search calls by running the product's tool over it (kbSearchOver).
 */
export const EVAL_KB = Object.freeze({
  id: "handbook",
  catalog: { name: "Harborline office handbook", description: "Harborline staff policies: office hours, parking, building badges, expenses and work travel" },
  sources: {
    "hours.md": "# Office hours\n\nThe Harborline office is open 8 to 6 on weekdays and 9 to 1 on Saturdays.\n",
    "parking.md": "# Parking\n\nStaff park on level 2 of the Pier Street garage with a validated ticket.\n",
    "badges.md": "# Building badges\n\nReport a lost badge to the front desk; a replacement costs 15 dollars.\n",
    "expenses.md": "# Expenses\n\nThe daily meal limit on work travel is 60 dollars. Receipts are due within 30 days.\n",
    "travel.md": "# Work travel\n\nBook flights through the Bluewater Travel portal; economy class for trips under 6 hours.\n",
  },
});

async function writeEvalKnowledgebase(runtime) {
  const dir = join(runtime, "eval-kbs");
  mkdirSync(join(dir, EVAL_KB.id, "sources"), { recursive: true });
  mkdirSync(join(runtime, "eval-kbs-none"), { recursive: true });
  writeFileSync(join(dir, EVAL_KB.id, "kb.json"), JSON.stringify(EVAL_KB.catalog));
  for (const [name, text] of Object.entries(EVAL_KB.sources)) writeFileSync(join(dir, EVAL_KB.id, "sources", name), text);
  const { ingestMindStoneKnowledgebase } = await import(join(ROOT, "packages/mindstone-core/dist/index.js"));
  const ingested = await ingestMindStoneKnowledgebase(dir, EVAL_KB.id, {});
  if (!ingested.ok) throw Object.assign(new Error(`could not ingest the eval knowledge base: ${ingested.error}`), { exitCode: 2 });
  evalKbSearch = await kbSearchOver(dir);
}

/**
 * The recorder's answer to a kb_search call: the product's kb_search (kb-search-tool.ts) run over the eval knowledge
 * base, as an owner's turn with no persona would run it (words only, no embedder), so the model sees what it would
 * see. Arguments that aren't a JSON object are searched as an empty query, which the tool refuses.
 */
let evalKbSearch;
export async function kbSearchOver(dir, root = ROOT) {
  const { kbSearchToolsForTurn } = await import(join(root, "packages/mindstone-gateway/dist/kb-search-tool.js"));
  const { defaultAgentPaths, knowledgebasesForTurn } = await import(join(root, "packages/mindstone-core/dist/index.js"));
  const config = { routing: { mode: "pi-session" }, knowledgebases: { dir } };
  const knowledgebases = knowledgebasesForTurn({ config, paths: defaultAgentPaths(), audience: "owner", components: {} });
  const [tool] = kbSearchToolsForTurn({ config, paths: defaultAgentPaths(), audience: "owner", knowledgebases, embedder: () => undefined });
  if (!tool) throw Object.assign(new Error("the eval knowledge base offers no kb_search"), { exitCode: 2 });
  return async (argumentsText) => {
    let params = {};
    try {
      const parsed = JSON.parse(argumentsText);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) params = parsed;
    } catch {}
    const result = await tool.execute("eval", params);
    return result.content.map((part) => part.text).join("\n");
  };
}

/** Pi's settings for the eval's sessions: no retries (a retried turn's calls would mix with the first try's), and the turn's deadline as the idle timeout. */
function writePiSettings(agentDir, timeoutMs) {
  const path = join(agentDir, "settings.json");
  const settings = existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
  writeFileSync(path, `${JSON.stringify({ ...settings, retry: { enabled: false }, httpIdleTimeoutMs: timeoutMs, cacheWarming: "off" }, null, 2)}\n`);
}

/** The environment the gateway starts with: what a process needs to run, and none of this machine's keys or MindStone, Pi or embedder settings. */
function gatewayEnv(extra) {
  const env = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (/^(PATH|HOME|USER|LOGNAME|SHELL|TMPDIR|TMP|TEMP|LANG|LANGUAGE|TZ|TERM|LC_[A-Z_]+|NODE_OPTIONS|NODE_EXTRA_CA_CERTS|SYSTEMROOT|COMSPEC|PATHEXT)$/i.test(key)) env[key] = value;
  }
  return { ...env, ...extra };
}

/**
 * The kinds of the cards a case's turn recorded (#543): the `approval_proposed` events in the transcripts of its own
 * conversation (a session key ending ":<conversation id>"), never another case's.
 */
export function proposedKindsOf(runtime, conversationId) {
  const root = join(runtime, "mindstone");
  const files = [];
  const walk = (dir) => {
    let entries = [];
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (entry.name.endsWith(".jsonl") && path.includes("transcripts")) files.push(path);
    }
  };
  walk(root);
  const kinds = [];
  for (const file of files) {
    for (const line of readFileSync(file, "utf8").split("\n")) {
      if (!line.trim()) continue;
      let entry;
      try {
        entry = JSON.parse(line);
      } catch {
        continue;
      }
      if (entry?.metadata?.event !== "approval_proposed" || typeof entry.metadata.kind !== "string") continue;
      if (!String(entry.sessionKey ?? "").endsWith(`:${conversationId}`)) continue;
      kinds.push(entry.metadata.kind);
    }
  }
  return kinds;
}

async function waitForHealth(url, gateway, ms) {
  const until = Date.now() + ms;
  while (Date.now() < until) {
    if (gateway.exitCode !== null) return false;
    try {
      const response = await fetch(`${url}/health`);
      if (response.ok) return true;
    } catch {
      // not yet
    }
    await new Promise((r) => setTimeout(r, 300));
  }
  return false;
}

function fmt(value) {
  return value === null ? "n/a" : value.toFixed(2);
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  let set;
  try {
    set = JSON.parse(readFileSync(args.set, "utf8"));
  } catch (error) {
    usage(`the set ${args.set} can't be read as JSON (${error instanceof Error ? error.message : error})`);
  }
  const problems = validateEvalSet(set);
  // A case whose tools the gateway can't give an owner's turn is refused here, not run as an ERROR.
  if (problems.length === 0) for (const c of set.cases) { const setup = turnConfig(c.tools); if (setup.error) problems.push(`case ${c.id}: ${setup.error}`); }
  if (problems.length) usage(`the set ${args.set} is not valid:\n  ${problems.join("\n  ")}`);
  const cases = args.cases.length ? set.cases.filter((c) => args.cases.includes(c.id)) : set.cases;
  const missingCases = args.cases.filter((id) => !set.cases.some((c) => c.id === id));
  if (missingCases.length) usage(`no case ${missingCases.join(", ")} in the set`);
  const passBar = args.passBar ?? set.passBar ?? 0.8;
  for (const built of ["packages/mindstone-gateway/dist/main.js", "packages/mindstone-core/dist/index.js"]) {
    if (!existsSync(join(ROOT, built))) usage(`${built} is missing: run npm run build:mindstone first`);
  }
  // Every built-in skill counts as seeded in the eval's skills folders (#462).
  await loadEvalBuiltinSkillIds();
  const apiKey = args.apiKeyEnv ? process.env[args.apiKeyEnv] : undefined;

  const runtime = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "mindstone-agent-tool-use-eval."));
  const state = { current: undefined };
  const sandbox = { contacts: 0 };
  let gateway;
  let recorder;
  let tripwire;
  let cleaned = false;
  const cleanup = async () => {
    if (cleaned) return;
    cleaned = true;
    if (gateway && gateway.exitCode === null) {
      // The runtime is removed once the gateway has stopped writing to it (or after 5 s).
      const exited = new Promise((resolveExit) => gateway.once("exit", resolveExit));
      gateway.kill("SIGTERM");
      await Promise.race([exited, new Promise((r) => setTimeout(r, 5_000))]);
    }
    recorder?.close();
    tripwire?.close();
    if (!args.keepRuntime) rmSync(runtime, { recursive: true, force: true, maxRetries: 3 });
  };
  for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) process.on(signal, () => { cleanup().finally(() => process.exit(code)); });
  try {
    const probe = Object.keys(args.toolLines).length > 0;
    if (probe) console.log(`PROBE: when-to-use lines changed for this run: ${JSON.stringify(args.toolLines)} (not the product's prompt)`);
    const baseEnv = gatewayEnv({ MINDSTONE_AGENT_RUNTIME_DIR: runtime, ...(probe ? { MINDSTONE_EVAL: "1", MINDSTONE_EVAL_TOOL_LINES: JSON.stringify(args.toolLines) } : {}) });
    const init = spawnSync(join(ROOT, "scripts/init-runtime.sh"), { cwd: ROOT, env: baseEnv, encoding: "utf8" });
    if (init.status !== 0) throw Object.assign(new Error(`init-runtime failed: ${init.stderr.slice(-500)}`), { exitCode: 2 });
    const agentDir = join(runtime, "eval-pi-agent");
    mkdirSync(join(runtime, "work"), { recursive: true });
    mkdirSync(agentDir, { recursive: true });
    // The sandbox's token: a turn needs it to be offered the sandbox's tools.
    const tokenFile = join(runtime, "sandbox-token");
    writeFileSync(tokenFile, randomBytes(24).toString("hex"), { mode: 0o600 });
    tripwire = await startSandboxTripwire(sandbox);
    await writeEvalKnowledgebase(runtime);

    // TOOL_USE_EVAL_KEEPALIVE_MS: for the smoke, which checks the keepalive with a short one.
    const keepaliveMs = Number(process.env.TOOL_USE_EVAL_KEEPALIVE_MS) > 0 ? Number(process.env.TOOL_USE_EVAL_KEEPALIVE_MS) : 10_000;
    // The todo tool's own judgement of its calls (#342 item 3), loaded before any turn runs.
    await loadTodoJudge();
    // The eval's skills and the product's skill_load over them (#342 item 5), before any turn runs.
    await loadEvalSkillTool(join(runtime, "eval-skills-installed"));
    recorder = await startRecorder({ baseUrl: args.baseUrl, model: args.model, apiKey, maxRounds: args.maxRounds, timeoutMs: args.timeoutMs, keepaliveMs, state });
    const recorderUrl = `http://127.0.0.1:${recorder.address().port}/v1`;
    const { upsertIsolatedProvider } = await import(join(ROOT, "packages/mindstone-core/dist/index.js"));
    await loadDelegateFraming();
    // The key the gateway sends the recorder is a placeholder: the real one, if any, stays in this process.
    const registered = upsertIsolatedProvider(agentDir, PROVIDER, { baseUrl: recorderUrl, api: "openai-completions", apiKey: "eval-recorder", models: [{ id: args.model }] }, { replace: true });
    if (!registered.wrote) throw Object.assign(new Error(`could not register the model: ${registered.error}`), { exitCode: 2 });
    writePiSettings(agentDir, args.timeoutMs);
    writeConfig(runtime, args.model, cases[0].tools);

    const port = await freePort();
    const url = `http://127.0.0.1:${port}`;
    const logPath = join(runtime, "gateway.log");
    gateway = spawn(join(ROOT, "scripts/start-gateway.sh"), [], {
      cwd: ROOT,
      env: { ...baseEnv, MINDSTONE_AGENT_GATEWAY_PORT: String(port), MINDSTONE_SANDBOX_URL: `http://127.0.0.1:${tripwire.address().port}`, MINDSTONE_SANDBOX_TOKEN_FILE: tokenFile },
      stdio: ["ignore", "pipe", "pipe"],
    });
    const log = [];
    const keep = (chunk) => { log.push(chunk.toString()); if (log.length > 400) log.shift(); };
    gateway.stdout.on("data", keep);
    gateway.stderr.on("data", keep);
    if (!(await waitForHealth(url, gateway, 60_000))) {
      writeFileSync(logPath, log.join(""));
      throw Object.assign(new Error(`the gateway did not come up; its log: ${logPath}\n${redact(log.join("").slice(-1500), apiKey)}`), { exitCode: 2 });
    }

    console.log(`== Tool-use eval: ${cases.length} case(s), model ${args.model}, pass bar ${passBar} ==`);
    const runId = randomBytes(4).toString("hex");
    const results = [];
    for (const testCase of cases) {
      const turn = { case: testCase, calls: [], requests: [] };
      const contactsBefore = sandbox.contacts;
      let error;
      writeConfig(runtime, args.model, testCase.tools);
      const started = Date.now();
      // The gateway keeps the conversation itself and takes only the newest message of a request, so
      // each earlier exchange is a turn of its own first, answered with the case's reply.
      // node:http, not fetch: fetch gives up on a reply's headers after 5 minutes, and the gateway sends
      // none until a turn ends, so a slow model's turn is held to --timeout-ms only.
      const send = async (content, current) => {
        const { status, text } = await postJson(
          `${url}/v1/chat/completions`,
          { "content-type": "application/json", "x-mindstone-user-id": "eval-owner", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": `eval-${runId}-${testCase.id}` },
          { model: "mindstone/default", messages: [{ role: "user", content }] },
          { signal: AbortSignal.timeout(args.timeoutMs), timeoutMs: args.timeoutMs, what: "the gateway" },
        );
        return status >= 200 && status < 300 ? undefined : `the gateway answered HTTP ${status}${current.recorderError ? ` (${current.recorderError})` : ""}: ${redact(text.slice(0, 300), apiKey)}`;
      };
      try {
        const prior = testCase.priorTurns ?? [];
        for (let n = 0; n < prior.length && !error; n += 2) {
          const priming = { priming: prior[n + 1].content };
          state.current = priming;
          const failed = await send(prior[n].content, priming);
          if (failed) error = `an earlier turn failed: ${failed}`;
        }
        if (!error) {
          state.current = turn;
          error = await send(testCase.request, turn);
        }
      } catch (caught) {
        error = `the turn failed: ${redact(caught instanceof Error ? caught.message : String(caught), apiKey)}`;
      } finally {
        state.current = undefined;
      }
      turn.ms = Date.now() - started;
      // A turn that answered but hit a recorder error on the way (a retry that then worked) is not scored.
      if (!error && turn.recorderError) error = `the recorder hit an error during the turn: ${turn.recorderError}`;
      error ??= offerProblem(turn.requests, testCase.tools);
      if (!error && sandbox.contacts > contactsBefore) error = "the sandbox was contacted: a tool ran";
      // The cards this case's own turn recorded (#543), from its own conversation's transcript only.
      const proposed = testCase.proposals ? proposedKindsOf(runtime, `eval-${runId}-${testCase.id}`) : [];
      const verdict = error ? undefined : scoreCase(testCase, turn.calls.map((c) => c.name), turn.calls, proposed);
      const callText = turn.calls.length ? turn.calls.map((c) => `${c.name}(${c.arguments.length > 120 ? `${c.arguments.slice(0, 117)}...` : c.arguments})${c.argumentsValid ? "" : " [arguments not a JSON object]"}`).join(", ") : "no calls";
      const want = [toolSet(testCase.expected), ...(testCase.alternatives ?? []).map(toolSet)].map((t) => (t.length ? t.join("+") : "none")).join(" | ");
      if (error) console.log(`ERROR ${testCase.id}: ${error}`);
      else console.log(`${verdict.pass ? "PASS " : "FAIL "} ${testCase.id}: called ${callText}; expected ${want}${verdict.allowedExtra.length ? `; allowed extra ${verdict.allowedExtra.join(", ")}` : ""}${verdict.extra.length ? `; over-call ${verdict.extra.join(", ")}` : ""}${verdict.missing.length ? `; missed ${verdict.missing.join(", ")}` : ""}${verdict.finalTodo && !verdict.finalTodo.ok ? `; finalTodo: ${verdict.finalTodo.reason}` : ""}${verdict.proposals ? `; proposals: ${verdict.proposals.ok ? `recorded ${verdict.proposals.recorded.join(", ")}` : verdict.proposals.reason}` : ""}${turn.stoppedAtRounds ? "; stopped at the round limit" : ""}`);
      results.push({
        id: testCase.id,
        tools: testCase.tools,
        status: error ? "ERROR" : verdict.pass ? "PASS" : "FAIL",
        error,
        verdict,
        calls: turn.calls,
        stoppedAtRounds: Boolean(turn.stoppedAtRounds),
        finalText: turn.finalText,
        systemChars: turn.requests[0]?.systemChars,
        // The tools statement the model was sent (the gateway's <available_tools> section), for reading the run.
        toolsSection: /<available_tools>\n([\s\S]*?)\n<\/available_tools>/.exec(turn.requests[0]?.system ?? "")?.[1],
        // The skills block the model was sent (#342 item 5): the catalog on a skill_load case, "no skills" otherwise.
        skillsSection: /<mindstone-skills>\n([\s\S]*?)\n<\/mindstone-skills>/.exec(turn.requests[0]?.system ?? "")?.[1],
        ms: turn.ms,
      });
    }

    const summary = aggregate(results, passBar);
    console.log("\ntool                      tp  fp  fn  extra-ok  precision  recall");
    for (const r of summary.tools) console.log(`${r.tool.padEnd(24)} ${String(r.tp).padStart(3)} ${String(r.fp).padStart(3)} ${String(r.fn).padStart(3)} ${String(r.allowedExtra).padStart(9)} ${fmt(r.precision).padStart(10)} ${fmt(r.recall).padStart(7)}`);
    const errors = results.filter((r) => r.status === "ERROR").length;
    console.log(`\noverall: ${summary.passed}/${summary.total} passed (${(summary.passRate * 100).toFixed(1)}%), ${errors} error(s); precision ${fmt(summary.precision)}, recall ${fmt(summary.recall)}; pass bar ${(passBar * 100).toFixed(0)}%: ${summary.meetsBar ? "MET" : "NOT MET"}`);
    if (args.json) writeFileSync(args.json, `${JSON.stringify({ model: args.model, set: args.set, maxRounds: args.maxRounds, toolLines: args.toolLines, sandboxContacts: sandbox.contacts, summary, results }, null, 2)}\n`);
    if (args.keepRuntime) {
      writeFileSync(logPath, log.join(""));
      console.log(`runtime kept at ${runtime}`);
    }
    // Every case an ERROR is a run that didn't work (no model, a broken gateway), not a score.
    if (errors === results.length) {
      console.error("eval-tool-use: every case errored; see the first error above");
      return 2;
    }
    return summary.meetsBar ? 0 : 1;
  } finally {
    await cleanup();
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().then((code) => process.exit(code), (error) => {
    console.error(`eval-tool-use: ${error instanceof Error ? error.message : String(error)}`);
    process.exit(error?.exitCode ?? 2);
  });
}
