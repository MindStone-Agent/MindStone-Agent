// OpenAI-compatible stub for the context-fill smoke (#642). Synthetic data only, no live model.
//
// node stub-context-fill.mjs --fixtures <dir>   writes the tool-result files the smoke's turns read, and exits:
//   mix-N.txt (46,000 characters: prose and JSON lines, which this stub counts at about 1.4 times characters / 4, the
//   ratio measured on a real QA agent's session), small-N.txt (2,000 characters of the same), shot-N.png (screenshots).
// node stub-context-fill.mjs                     serves on 127.0.0.1:STUB_PORT (an explicit port, never 0):
// - Tokens are counted as a provider does, not as characters / 4: one token per run of up to 4 letters (with its
//   leading space), per 1 to 3 digits, per CJK character, per run of up to 3 other marks, per run of spaces; an image
//   part costs STUB_IMAGE_TOKENS (1,950, what the real provider charged a screenshot).
// - A request counted at 99% of STUB_WINDOW or more is answered with 1 token and finish "length".
// - max_tokens / max_completion_tokens is honoured (a longer reply is cut there with finish "length"), unless
//   STUB_IGNORE_MAX=1 (a provider that writes past the budget it was given).
// - A turn's user message "TURN-NN FILL calls=K files=a,b,..." makes the turn a tool loop of K `read` calls (one per
//   file, cycling), then the reply "ACK TURN-NN" (the turn's own marker: a reply naming another turn's was written
//   without the turn's request).
// - Summary requests (Pi's "context summarization assistant" system prompt) follow STUB_SUMMARY, or the first word of
//   the file STUB_CONTROL when it exists (so a smoke can switch it between turns):
//     short  a short summary;
//     fail   finish "length" at the budget (a summary that can't be written);
//     error-echo  HTTP 400 whose message carries SECRET-MARKER-642 and an echo of the request;
//     ollama400  HTTP 400 with Ollama's "prompt too long" body (a summary call refused as too big);
//     grow   a model that keeps all of the previous summary's history (Pi's update prompt says to) and adds
//            STUB_SUMMARY_ADD tokens; the first history is STUB_SUMMARY_FIRST tokens (default: the same as the add).
//            With the gateway's condense ask in the request, STUB_CONDENSE=obey keeps 30% of the previous history and
//            adds STUB_SUMMARY_ADD; STUB_CONDENSE=ignore writes as if it wasn't asked.
//   A split turn's prefix summary (Pi's "# Conversation" prompt) is short, or STUB_PREFIX_CJK dense characters.
// - A reply that spends tokens on reasoning (STUB_REASON_MARKER, or STUB_FULL_FORM=reasoning-full) streams its reasoning
//   as `delta.reasoning_content` (`message.reasoning_content` unstreamed) and reports it as
//   `usage.completion_tokens_details.reasoning_tokens`, as OpenAI-compatible servers do (#750). Every other reply's
//   bytes are as before.
// - Each request is appended to STUB_RECORD as one JSON line, with the TURN markers its messages carry (`markers`) and
//   the reasoning tokens it reported (`reasoning`).
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { deflateSync } from "node:zlib";

const TOKEN_RE = /\s?[A-Za-z]{1,4}|\d{1,3}|[　-鿿]|[^\sA-Za-z\d　-鿿]{1,3}|\s+/gu;
const count = (text) => (String(text).match(TOKEN_RE) ?? []).length;
/** The gateway's condense ask starts with this (pi-context-pruning-extension.ts, CONDENSE_ASK_START). */
const CONDENSE_ASK = "The previous summary is long.";
/** Pi's split-turn marker (compaction.ts). */
const SPLIT_MARKER = "\n\n---\n\n**Turn Context (split turn):**\n\n";

if (process.argv[2] === "--fixtures") {
  const dir = process.argv[3];
  mkdirSync(dir, { recursive: true });
  let seed = 7;
  const rnd = () => ((seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648);
  const prose = "The team reviewed the incident timeline, agreed on the follow-up actions, and asked the owner to send the summary on Friday. ";
  const jsonLine = (i) => JSON.stringify({ id: `evt_${i}`, ts: `2026-12-22T15:${String(i % 60).padStart(2, "0")}:${String((i * 7) % 60).padStart(2, "0")}.${Math.floor(rnd() * 999)}Z`, sev: ["low", "med", "high"][i % 3], src: `10.${i % 255}.${(i * 3) % 255}.${(i * 11) % 255}`, port: 1024 + ((i * 37) % 60000), score: Number((rnd() * 100).toFixed(2)) });
  const mixed = (n, size) => {
    let text = "";
    for (let i = 0; text.length < size; i += 1) text += `${prose.repeat(5).slice((i * 31) % 100, ((i * 31) % 100) + 260)}\n${jsonLine(n * 1000 + i)}\n`;
    return text.slice(0, size);
  };
  for (let n = 1; n <= 40; n += 1) writeFileSync(`${dir}/mix-${n}.txt`, mixed(n, 46_000));
  for (let n = 1; n <= 70; n += 1) writeFileSync(`${dir}/small-${n}.txt`, mixed(100 + n, 2_000));
  const crcTable = Array.from({ length: 256 }, (_, n) => { let c = n; for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; return c >>> 0; });
  const crc = (bytes) => { let r = 0xffffffff; for (const b of bytes) r = crcTable[(r ^ b) & 255] ^ (r >>> 8); return (r ^ 0xffffffff) >>> 0; };
  const chunk = (type, data) => { const len = Buffer.alloc(4); len.writeUInt32BE(data.length); const body = Buffer.concat([Buffer.from(type), data]); const sum = Buffer.alloc(4); sum.writeUInt32BE(crc(body)); return Buffer.concat([len, body, sum]); };
  for (let n = 1; n <= 30; n += 1) {
    const w = 320, h = 200, raw = Buffer.alloc((w * 3 + 1) * h);
    for (let y = 0; y < h; y += 1) for (let x = 0; x < w; x += 1) { const o = y * (w * 3 + 1) + 1 + x * 3; raw[o] = (x * n) & 255; raw[o + 1] = (y * 3 + n) & 255; raw[o + 2] = ((x ^ y) + n * 7) & 255; }
    const header = Buffer.alloc(13); header.writeUInt32BE(w, 0); header.writeUInt32BE(h, 4); header[8] = 8; header[9] = 2;
    writeFileSync(`${dir}/shot-${n}.png`, Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", header), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]));
  }
  const sample = readFileSync(`${dir}/mix-1.txt`, "utf8");
  console.log(JSON.stringify({ ratio: Number((count(sample) / (sample.length / 4)).toFixed(2)) }));
  process.exit(0);
}

const PORT = Number(process.env.STUB_PORT);
if (!Number.isInteger(PORT) || PORT <= 0) { console.error("STUB_PORT must name the port"); process.exit(2); }
const WINDOW = Number(process.env.STUB_WINDOW ?? 262144);
const RECORD = process.env.STUB_RECORD;
const IMAGE_TOKENS = Number(process.env.STUB_IMAGE_TOKENS ?? 1950);
const IGNORE_MAX = process.env.STUB_IGNORE_MAX === "1";
const ADD = Number(process.env.STUB_SUMMARY_ADD ?? 2500);
const FIRST = Number(process.env.STUB_SUMMARY_FIRST ?? ADD);
const CONDENSE = process.env.STUB_CONDENSE ?? "obey";
// STUB_MUTE_MARKER=TURN-NN: that turn's calls always stop at "length" with 1 token, as at a window the provider counts
// far fuller than the caller does.
const MUTE_MARKER = process.env.STUB_MUTE_MARKER;
// STUB_CUT_MARKER=TURN-NN: that turn's answer is long and cut off at the output cap (finish "length"), as a real answer
// that hit its limit, not a full window.
const CUT_MARKER = process.env.STUB_CUT_MARKER;
// STUB_REASON_MARKER=TURN-NN: that turn's calls stop at "length" having spent their whole budget on reasoning, as a
// reasoning model whose output cap ran out before it wrote any text (#750): completion = reasoning = the budget sent
// (STUB_REASON_TOKENS, default 32,768, when none is), no text, and the reasoning text "Thinking about TURN-NN ...".
// STUB_REASON_HIDDEN=1: no reasoning text is sent (only its count), as OpenAI's API gives it.
const REASON_MARKER = process.env.STUB_REASON_MARKER;
const REASON_TOKENS = Number(process.env.STUB_REASON_TOKENS ?? 32768);
const REASON_HIDDEN = process.env.STUB_REASON_HIDDEN === "1";
// STUB_NO_USAGE=1: no usage is streamed or returned, as some providers do.
const NO_USAGE = process.env.STUB_NO_USAGE === "1";
// STUB_FULL_ABOVE=<characters> with STUB_FULL_FORM=<form>: a turn's request (not a summary's) longer than that, as
// this stub measures it (its messages and tools), gets the window-full answer of that form, as providers give it:
//   empty         finish "length", nothing written, usage reported;
//   one-token     finish "length", 1 token written ("Certainly"), usage reported;
//   one-nousage   finish "length", 1 short token written ("Sure"), no usage;
//   reasoning-full  finish "length", the whole budget (at least 2 tokens) spent on reasoning, reasoning text, no text,
//                 usage reported (a reasoning model that spends whatever budget the full window left it, #750);
//   llama400      HTTP 400 "request (N tokens) exceeds the available context size (W tokens), try increasing it";
//   ollama400     HTTP 400 "prompt too long; exceeded max context length by N tokens";
//   silent        finish "stop", nothing written, usage input over the window (a provider that takes the request).
const FULL_ABOVE = Number(process.env.STUB_FULL_ABOVE ?? 0);
const FULL_FORM = process.env.STUB_FULL_FORM ?? "empty";
// STUB_400_CHARS=<characters>: every request longer than that (summaries too) is refused with llama.cpp's 400, and
// the 0.99-window length stop is off (such a server answers in full up to its limit).
const LIMIT400 = Number(process.env.STUB_400_CHARS ?? 0);
// STUB_ERROR_MARKER=TURN-NN: that turn's calls are refused with a 400 whose message echoes the request and carries
// SECRET-MARKER-642 (not a window-full refusal): the gateway must never log the provider's words.
const ERROR_MARKER = process.env.STUB_ERROR_MARKER;
// STUB_SILENT=1: a turn's request this stub counts at the window or over is taken and answered with nothing (finish
// "stop", its count as usage), as a provider that overflows silently does. STUB_ONE_TOKEN=<word>: the 1-token answer
// at a full window (or at a 1-token budget) is that word instead of "I", as models answer ("Certainly").
const SILENT = process.env.STUB_SILENT === "1";
const ONE_TOKEN = process.env.STUB_ONE_TOKEN;

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return content == null ? "" : JSON.stringify(content);
  return content.map((part) => (typeof part === "string" ? part : typeof part?.text === "string" ? part.text : "")).join("\n");
}

function summaryMode() {
  const control = process.env.STUB_CONTROL;
  if (control && existsSync(control)) return readFileSync(control, "utf8").trim().split(/\s+/)[0] || "short";
  return process.env.STUB_SUMMARY ?? "short";
}

/** Text of about `tokens` tokens. */
function filler(label, tokens) {
  const words = " the qa run checked the endpoint, recorded the status and the latency, and noted the follow-up";
  let text = `\n## ${label}\n`;
  while (count(text) < tokens) text += words;
  return text;
}

/** The previous summary's history, as the gateway measures it: before the split marker, without Pi's file lists. */
function previousHistory(prompt) {
  const match = prompt.match(/<previous-summary>\n([\s\S]*?)\n<\/previous-summary>/);
  if (!match) return "";
  let text = match[1];
  const notes = text.indexOf("\n\n[Left out without a summary");
  if (notes >= 0) text = text.slice(0, notes);
  for (const tag of ["modified-files", "read-files"]) {
    if (!text.endsWith(`\n</${tag}>`)) continue;
    const start = text.lastIndexOf(`\n\n<${tag}>\n`);
    if (start >= 0) text = text.slice(0, start);
  }
  const split = text.indexOf(SPLIT_MARKER);
  return split >= 0 ? text.slice(0, split) : text;
}

let seq = 0;
/** The tool calls made for each turn marker. */
const callsMade = new Map();
/** STUB_PREFIX_CJK=N: a split turn's prefix summary is N CJK characters (dense: one token each), for a lopsided pair. */
const PREFIX_CJK = Number(process.env.STUB_PREFIX_CJK ?? 0);
createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ object: "list", data: [{ id: "fill-model", object: "model" }] }));
    }
    let parsed = {};
    try { parsed = JSON.parse(body || "{}"); } catch { parsed = {}; }
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const system = messages.filter((m) => m?.role === "system" || m?.role === "developer").map((m) => textOf(m.content)).join("\n");
    const users = messages.filter((m) => m?.role === "user").map((m) => textOf(m.content));
    const isSummary = /context summarization assistant/i.test(system) && users.length === 1 && !(parsed.tools?.length);
    const messageText = (m) => [textOf(m?.content), typeof m?.reasoning_content === "string" ? m.reasoning_content : "", Array.isArray(m?.tool_calls) ? JSON.stringify(m.tool_calls) : ""].join("");
    const allText = messages.map(messageText).join("\n");
    const toolsText = Array.isArray(parsed.tools) && parsed.tools.length > 0 ? JSON.stringify(parsed.tools) : "";
    const images = messages.reduce((n, m) => n + (Array.isArray(m?.content) ? m.content.filter((part) => part?.type === "image_url").length : 0), 0);
    const promptTokens = count(allText) + count(toolsText) + 4 * messages.length + images * IMAGE_TOKENS;
    const budget = Number(parsed.max_completion_tokens ?? parsed.max_tokens ?? 0);
    // The turn's own user message: the newest one with a TURN marker (Pi sends a tool result's image as a user message).
    const turnIndex = messages.findLastIndex((m) => m?.role === "user" && /TURN-\d+/.test(textOf(m.content)));
    const turnText = turnIndex >= 0 ? textOf(messages[turnIndex].content) : "";
    const marker = (turnText.match(/TURN-\d+/g) ?? []).at(-1) ?? "no-marker";
    const fill = turnText.match(/FILL calls=(\d+) files=([\w.,-]+)/);
    // A turn's progress: the tool results it was sent, or the calls this stub already made for its marker, whichever
    // is more (a turn whose oldest exchanges were left out carries on where it was, as a model that read the latest
    // result does).
    const sentResults = turnIndex >= 0 ? messages.slice(turnIndex + 1).filter((m) => m?.role === "tool").length : 0;
    const callsSoFar = Math.max(sentResults, callsMade.get(marker) ?? 0);
    seq += 1;

    let kind = isSummary ? (users[0].includes("<conversation>") ? "summary-history" : "summary-prefix") : "turn";
    let reply = "";
    let toolCall;
    let finish = "stop";
    let completion = 0;
    let condenseAsked = false;
    let previousHistoryTokens = 0;
    let reasoning = 0;
    let reasoningText = "";
    const chars = allText.length + toolsText.length;
    const markers = [...new Set(allText.match(/TURN-\d+/g) ?? [])];
    const refuse = (message) => {
      if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ seq, kind, marker, markers, promptTokens, chars, budget, finish: "error400", completion: 0 })}\n`);
      res.writeHead(400, { "content-type": "application/json" });
      return res.end(JSON.stringify({ error: { message, type: "invalid_request_error" } }));
    };
    if (LIMIT400 > 0 && chars > LIMIT400) return refuse(`request (${promptTokens} tokens) exceeds the available context size (${WINDOW} tokens), try increasing it`);
    if (!isSummary && ERROR_MARKER && marker === ERROR_MARKER) return refuse(`SECRET-MARKER-642 the request was refused: ${users.at(-1)?.slice(0, 60) ?? ""}`);
    const full = !isSummary && FULL_ABOVE > 0 && chars > FULL_ABOVE ? FULL_FORM : undefined;
    if (full === "llama400") return refuse(`request (${promptTokens} tokens) exceeds the available context size (${WINDOW} tokens), try increasing it`);
    if (full === "ollama400") return refuse(`prompt too long; exceeded max context length by ${Math.max(1, promptTokens - WINDOW)} tokens`);
    let omitUsage = NO_USAGE;
    let usageInput = promptTokens;
    if (isSummary && summaryMode() === "ollama400") return refuse(`prompt too long; exceeded max context length by ${Math.max(1, promptTokens - WINDOW)} tokens`);
    if (isSummary && summaryMode() === "error-echo") {
      // A provider error whose text echoes the request (as some do), with a marker no other text carries: the gateway
      // must never write it to its log or the session.
      if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ seq, kind, marker, promptTokens, budget, finish: "error", completion: 0 })}\n`);
      res.writeHead(400, { "content-type": "application/json" });
      return res.end(JSON.stringify({ error: { message: `SECRET-MARKER-642 could not summarize: ${users[0].slice(0, 60)}`, type: "invalid_request_error", code: "invalid_request_error" } }));
    }
    if (full === "empty") {
      finish = "length"; completion = 0; reply = "";
    } else if (full === "one-token") {
      finish = "length"; completion = 1; reply = "Certainly";
    } else if (full === "one-nousage") {
      finish = "length"; completion = 1; reply = "Sure"; omitUsage = true;
    } else if (full === "reasoning-full") {
      finish = "length"; completion = reasoning = Math.max(2, budget); reply = ""; reasoningText = `Thinking about ${marker} ...`;
    } else if (full === "silent") {
      finish = "stop"; completion = 0; reply = ""; usageInput = Math.max(promptTokens, WINDOW + 1);
    } else if (!isSummary && SILENT && promptTokens >= WINDOW) {
      finish = "stop"; completion = 0; reply = ""; usageInput = promptTokens;
    } else if ((LIMIT400 === 0 && promptTokens >= WINDOW * 0.99) || (!isSummary && MUTE_MARKER && marker === MUTE_MARKER)) {
      finish = "length"; completion = 1; reply = ONE_TOKEN ?? "I";
    } else if (!isSummary && REASON_MARKER && marker === REASON_MARKER) {
      finish = "length"; completion = reasoning = budget > 0 ? budget : REASON_TOKENS; reply = "";
      reasoningText = REASON_HIDDEN ? "" : `Thinking about ${marker} ...`;
    } else if (isSummary) {
      const mode = summaryMode();
      condenseAsked = users[0].includes(CONDENSE_ASK);
      const previous = previousHistory(users[0]);
      previousHistoryTokens = count(previous);
      if (mode === "fail") {
        finish = "length"; reply = "## Goal";
      } else if (kind === "summary-prefix" && PREFIX_CJK > 0) {
        // The request it summarizes (Pi's prefix summary names it), then dense text.
        reply = `## Original Request\n${[...new Set(allText.match(/TURN-\d+/g) ?? [])].join(", ")}\n${"系统记录了异常登录来源地址不在允许列表中".repeat(Math.ceil(PREFIX_CJK / 20)).slice(0, PREFIX_CJK)}`;
      } else if (kind === "summary-prefix" || mode !== "grow") {
        reply = `## Original Request\nSTUB-SUMMARY ${seq}: the earlier part covered ${[...new Set(allText.match(/TURN-\d+/g) ?? [])].join(", ") || "nothing marked"}.`;
      } else if (!previous) {
        reply = `## Goal\nThe QA run.${filler(`Progress ${seq}`, FIRST)}`;
      } else if (condenseAsked && CONDENSE === "obey") {
        const kept = previous.match(TOKEN_RE).slice(0, Math.floor(previousHistoryTokens * 0.3)).join("");
        reply = `${kept}${filler(`Progress ${seq}`, ADD)}`;
      } else {
        reply = `${previous}${filler(`Progress ${seq}`, ADD)}`;
      }
    } else if (fill && callsSoFar < Number(fill[1]) && Array.isArray(parsed.tools) && parsed.tools.some((tool) => tool?.function?.name === "read")) {
      const files = fill[2].split(",");
      toolCall = { id: `call_${seq}`, type: "function", function: { name: "read", arguments: JSON.stringify({ path: files[callsSoFar % files.length] }) } };
      callsMade.set(marker, callsSoFar + 1);
      finish = "tool_calls";
      completion = count(JSON.stringify(toolCall));
    } else {
      reply = `ACK ${marker}`;
    }
    if (!isSummary && CUT_MARKER && marker === CUT_MARKER && finish !== "length") {
      reply = `ACK ${marker} partial answer cut at the output cap ${"word ".repeat(400)}`.trim(); finish = "length"; completion = 450; toolCall = undefined;
    }
    if (!toolCall && completion === 0 && !full) {
      completion = finish === "length" && budget > 0 ? budget : count(reply);
      if (!IGNORE_MAX && budget > 0 && completion > budget) { completion = budget; finish = "length"; reply = budget === 1 && ONE_TOKEN ? ONE_TOKEN : reply.match(TOKEN_RE).slice(0, budget).join(""); }
    }
    if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ seq, kind, marker, markers, messages: messages.length, images, promptTokens, chars, budget, finish, completion, condenseAsked, previousHistoryTokens, full: full ?? null, tool: toolCall?.function?.arguments ?? null, reasoning })}\n`);
    const usage = { prompt_tokens: usageInput, completion_tokens: completion, total_tokens: usageInput + completion, ...(reasoning > 0 ? { completion_tokens_details: { reasoning_tokens: reasoning } } : {}) };
    const created = Math.floor(Date.now() / 1000);
    const base = { id: `chatcmpl-${seq}`, object: "chat.completion.chunk", created, model: parsed.model ?? "fill-model" };
    if (parsed.stream) {
      res.writeHead(200, { "content-type": "text/event-stream" });
      const chunks = [{ ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] }];
      if (reasoningText) chunks.push({ ...base, choices: [{ index: 0, delta: { reasoning_content: reasoningText }, finish_reason: null }] });
      chunks.push(toolCall
        ? { ...base, choices: [{ index: 0, delta: { tool_calls: [{ index: 0, ...toolCall }] }, finish_reason: null }] }
        : { ...base, choices: [{ index: 0, delta: { content: reply }, finish_reason: null }] });
      chunks.push({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finish }] });
      if (!omitUsage) chunks.push({ ...base, choices: [], usage });
      for (const c of chunks) res.write(`data: ${JSON.stringify(c)}\n\n`);
      res.write("data: [DONE]\n\n");
      return res.end();
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ id: base.id, object: "chat.completion", created, model: base.model, choices: [{ index: 0, message: toolCall ? { role: "assistant", content: null, tool_calls: [toolCall] } : { role: "assistant", content: reply, ...(reasoningText ? { reasoning_content: reasoningText } : {}) }, finish_reason: finish }], ...(omitUsage ? {} : { usage }) }));
  });
}).listen(PORT, "127.0.0.1", () => console.log(JSON.stringify({ port: PORT })));
