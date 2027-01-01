#!/usr/bin/env bash
# Usage and cost report, gateway half (#323): one ledger row per model call, a price table, and the
# admin API's usage routes. Non-live: a stub model server (scripts/stub-openai-tool-turns.mjs) for chat,
# tool rounds, delegation and embeddings.
#   Units (no gateway):
#   U1. usageLedgerId keeps ids, and stores anything that reads like words as a hash of itself.
#   U2. The price table's checks: a valid table, and each kind of bad entry refused; retention.
#   U3. The admin categories: prices are free; setting or shortening retention needs the permission.
#   U4. recordModelUsage: purpose precedence, a delegated child's rounds as delegate_child, tool names only.
#   U5. Ledger maths: priced, reference and unpriced; group sums and paging; retention prune; CSV escaping.
#   U6. The report documents (Word and PDF): a zip whose entries' CRCs check, XML-safe text, a PDF whose
#       cross-reference points at its objects, characters the PDF fonts lack shown as "?" and said so, rows cut to fit.
#   Gateway (token auth and an admin credential, pi-session, the stub for chat and embeddings):
#   G1. A chat turn: a chat_reply row with the turn's run, user, agent, conversation and counts; the recall
#       embedding (memory_recall) and the turn's index update (memory_embed); the background decision.
#   G2. A tool round: tool_round rows naming the tool (read), then the reply, all one run.
#   G3. A title: a title row in the conversation, with no run.
#   G4. Cached and reasoning tokens as the provider reports them; no usage at all is estimated and marked.
#   G5. A delegated child: delegate_child rows linked to the parent's run; the detail nests them.
#   G6. Priced and unpriced: a priced model's cost, an unpriced one's null; a reference price shown apart.
#   G7. Group-by sums equal the totals, for every grouping, across pages.
#   G8. A non-admin sees only their own usage (summary, groups, detail, models, CSV), never a persona;
#       naming another user is 403; no admin credential is 401; no user id is 400.
#   G9. CSV export: one line per call, the header, a grouped export; audited.
#   G10. No message text in the ledger: the prompts, replies, tool arguments and a client's words in the
#        `user` field are nowhere in the database files.
#   G11. The price table (through its route) and retention (through PATCH /admin/config/usage), with the permission rules.
#   G12. The price table route (GET/PUT /admin/usage/prices): admins only, unmasked, a strong If-Match
#        (428, 412 with two editors, nothing lost), a credential in a source refused, audited with counts;
#        the masked config carries no prices, a whole-section round trip leaves them as they are, and PATCH
#        config/usage with prices is refused (400) in favour of the route.
#   G13. The report as Word and PDF (/admin/usage/export.docx, .pdf): an admin's covers everyone, a non-admin's
#        only their own with no price sources; groupings incl. week and month; a bad grouping 400; audited by format.
# Binds gateway port base+81; the stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-usage-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 81))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export USAGE_TOKEN="usage-smoke-service-token-0001" USAGE_ADMIN_TOKEN="usage-smoke-admin-token-0001"
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL || true
cd "${PROJECT_ROOT}"
echo "== Usage ledger smoke test =="
npm run build:mindstone >"${TEMP_RUNTIME}/build.log" 2>&1 || { tail -n 40 "${TEMP_RUNTIME}/build.log" >&2; fail "the build (see above)"; }
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- Units.
node --input-type=module <<'JS' || fail "unit checks (see above)"
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  usageLedgerId, usageConfigIssues, usagePriceTable, recordModelUsage, setModelUsageSink, withUsageAttribution, withUsagePurpose,
  priceSourceHasCredential, priceTableSourceIssues, priceTableForDisplay, PRICE_SOURCE_HIDDEN,
  UsageLedger, usageCallsCsv, usageCsvField, validateMindStoneConfig,
} from "./packages/mindstone-core/dist/index.js";
import { isAdvancedChange } from "./packages/mindstone-gateway/dist/admin-api.js";
import zlib from "node:zlib";
const bad = [];
// A zip's entries, read from its central directory, each CRC checked (a reader apart from the writer).
const unzipEntries = (buf) => {
  const end = buf.lastIndexOf(Buffer.from([0x50, 0x4b, 0x05, 0x06]));
  if (end < 0) throw new Error("no end of central directory");
  const count = buf.readUInt16LE(end + 10);
  let at = buf.readUInt32LE(end + 16);
  const out = new Map();
  for (let n = 0; n < count; n += 1) {
    if (buf.readUInt32LE(at) !== 0x02014b50) throw new Error("bad central entry");
    const method = buf.readUInt16LE(at + 10), crc = buf.readUInt32LE(at + 16), size = buf.readUInt32LE(at + 20);
    const nameLen = buf.readUInt16LE(at + 28), extra = buf.readUInt16LE(at + 30), comment = buf.readUInt16LE(at + 32), local = buf.readUInt32LE(at + 42);
    const name = buf.subarray(at + 46, at + 46 + nameLen).toString("utf8");
    if (buf.readUInt32LE(local) !== 0x04034b50 || method !== 0) throw new Error("bad local entry " + name);
    const start = local + 30 + buf.readUInt16LE(local + 26) + buf.readUInt16LE(local + 28);
    const data = buf.subarray(start, start + size);
    if ((zlib.crc32(data) >>> 0) !== crc) throw new Error("CRC mismatch " + name);
    out.set(name, data.toString("utf8"));
    at += 46 + nameLen + extra + comment;
  }
  return out;
};
// A PDF's structure: header, every xref offset at its "N 0 obj", startxref at "xref"; and its shown text.
const pdfCheck = (buf) => {
  const text = buf.toString("latin1");
  const problems = [];
  if (!text.startsWith("%PDF-1.4\n") || !text.endsWith("%%EOF\n")) problems.push("header or end");
  const startxref = Number(/startxref\n(\d+)\n%%EOF\n$/.exec(text)?.[1]);
  if (text.slice(startxref, startxref + 4) !== "xref") problems.push("startxref");
  const table = /xref\n0 (\d+)\n([\s\S]*?)trailer/.exec(text.slice(startxref));
  const entries = (table?.[2] ?? "").trim().split("\n").slice(1);
  if (!table || entries.length !== Number(table[1]) - 1) problems.push("xref size");
  entries.forEach((entry, i) => { const off = Number(entry.slice(0, 10)); if (!text.startsWith(`${i + 1} 0 obj\n`, off)) problems.push(`object ${i + 1} offset`); });
  for (const m of text.matchAll(/<< \/Length (\d+) >>\nstream\n/g)) { const begin = m.index + m[0].length; if (text.slice(begin + Number(m[1]), begin + Number(m[1]) + 10) !== "\nendstream") problems.push("stream length"); }
  const shown = [...text.matchAll(/<([0-9a-f]+)> Tj/g)].map((m) => Buffer.from(m[1], "hex").toString("latin1")).join("\n");
  return { problems, shown, pages: Number(/\/Type \/Pages \/Kids \[[^\]]*\] \/Count (\d+)/.exec(text)?.[1]) };
};

// U1.
for (const id of ["smoke-admin", "65f0c1a2b3", "agent:console:console:smoke-admin:conv-1", "telegram:12345", "a@b.example"]) {
  if (usageLedgerId(id) !== id) bad.push(`U1 an id was changed: ${id} -> ${usageLedgerId(id)}`);
}
for (const words of ["please summarise my notes", "agent:x:openai:internal:please%20summarise", "line\nbreak", "x".repeat(129)]) {
  const stored = usageLedgerId(words);
  if (!/^h:[0-9a-f]{32}$/.test(stored ?? "")) bad.push(`U1 words were stored as an id: ${JSON.stringify(words)} -> ${stored}`);
  if (usageLedgerId(words) !== stored) bad.push("U1 the same words hashed differently");
}

// U2.
const good = { retentionDays: 90, prices: [{ model: "stub/m1", input: 2, output: 8, cached: 0.5, source: "price page", asOf: "2026-12-01" }, { model: "ollama/qwen3.5:27b", input: 0.1, output: 0.4, source: "reference", asOf: "2026-12-01", referencePrice: true }] };
if (usageConfigIssues(good).length) bad.push("U2 a valid table was refused: " + usageConfigIssues(good));
if (validateMindStoneConfig({ usage: good }).length) bad.push("U2 validateMindStoneConfig refused a valid table");
for (const [label, usage] of [
  ["no provider in the model", { prices: [{ ...good.prices[0], model: "m1" }] }],
  ["a negative price", { prices: [{ ...good.prices[0], input: -1 }] }],
  ["a missing output price", { prices: [{ model: "stub/m1", input: 1, source: "s", asOf: "2026-12-01" }] }],
  ["no source", { prices: [{ ...good.prices[0], source: "" }] }],
  ["a bad date", { prices: [{ ...good.prices[0], asOf: "2026-02-30" }] }],
  ["a duplicate", { prices: [good.prices[0], good.prices[0]] }],
  ["an unknown field", { prices: [{ ...good.prices[0], currency: "EUR" }] }],
  ["reference not a boolean", { prices: [{ ...good.prices[0], referencePrice: "yes" }] }],
  ["retention zero", { retentionDays: 0 }],
  ["retention a fraction", { retentionDays: 1.5 }],
  ["an unknown setting", { keepForever: true }],
  ["prices not a list", { prices: { "stub/m1": {} } }],
]) {
  if (usageConfigIssues(usage).length === 0) bad.push(`U2 ${label} was accepted`);
  if (validateMindStoneConfig({ usage }).length === 0) bad.push(`U2 validateMindStoneConfig accepted ${label}`);
}
if (usagePriceTable({ prices: [{ ...good.prices[0], input: -1 }, good.prices[1]] }).size !== 1) bad.push("U2 an invalid entry priced something");
// A price source is a citation: a credential in a source a save adds or changes is refused, never masked.
for (const source of ["https://user:pass@example.com/pricing", "https://example.com/pricing?api_key=abc123", "https://bucket.example.com/p.pdf?X-Amz-Signature=deadbeef", "https://example.com/p?ACCESS_TOKEN=x", "https://example.com/p?api%5Fkey=x", "contract AKIAIOSFODNN7EXAMPLE",
  ...["api_token", "apiToken", "apitoken", "private_token", "x-api-key", "subscription-key", "secret_key", "client_key", "app_key", "application_key", "access_key_id", "AWSAccessKeyId", "jwt", "sig", "key", "client_secret", "Ocp-Apim-Subscription-Key",
    // One run of letters (review 3): judged as the words would be.
    "accesskey", "ACCESSKEY", "sessiontoken", "refreshtoken", "idtoken", "authtoken", "clientsecret", "apisecret", "secretkey", "privatekey", "authkey", "appkey", "subscriptionkey", "signingkey", "masterkey", "jsessionid", "PHPSESSID", "consumer_key", "oauth_consumer_key", "shared_key", "license_key", "user_key", "oauth_consumerkey", "secretvalue", "passwordhash", "pass_word", "Pass-Word",
    // A credential followed by an id, value or number in the same run (review 4).
    "accesskeyid", "apikeyid", "apikeyvalue", "tokenvalue", "tokenid", "accesstokenvalue", "sessiontokenid", "signaturevalue", "jwtstring", "privatekeypem", "token2", "apikey1", "pwd2", "clienttoken2", "api_key2", "accesstoken_id", "clientsecret_v2", "passphrase", "pass_phrase", "passPhrase", "walletpassphrase", "ASP.NET_SessionId",
    // Whatever follows the credential in the run (review 5), and the start rule on its own.
    "apikeyv2", "clientsecretv2", "accesstokenb64", "pwdhash", "tokenhash", "tokenhex", "signaturev2", "tokenstring", "passphrasehash", "secretsmanager",
    // An s after the credential that does not end its word (review 6), and the start rule on each word.
    "tokensig", "jwtsig", "apikeysig", "pwdsalt", "tokensha256", "webhooksecretsha256", "sessionidsalt", "tokensize", "passwords", "passwds", "passphrases", "my_passwords", "jwtlegacy", "secret_keynote_x",
    // Split or plural, whatever follows (review 7): a credential is refused however the name is split.
    "passWords", "pass_words", "passPhrases", "pass_phrases", "pass_wds", "PassWordsHash", "passWdsSalt", "session_id_legacy", "SessionIdLegacy", "session_id_len", "sessionid_le", "access_tokens", "api_keys", "clientsecrets", "my_passWords", "client_tokens2", "AccessTokens", "accesstokens", "jwtidle", "max_tokens_token", "tokens_ecret", "maxtokens_secret", "tokenizer_key_api_key"].map((name) => `https://example.com/p?${name}=v`)]) {
  if (!priceSourceHasCredential(source)) bad.push("U2 a credential source was accepted: " + source);
}
// Ordinary citations whose parameter names merely contain a credential word are accepted.
for (const source of ["https://platform.openai.com/docs/models/gpt-4o-2024-08-06", "https://example.com/models?max_tokens=128k", "https://example.com/p?sortKey=price", "https://example.com/p?author=jane&design=pro", "https://example.com/p?keyword=gpt&tokens=1M", "monkey business price sheet", "https://example.com/p?monkey=1&keynote=a&client_id=c&region=eu", "https://example.com/p?maxtokens=8k&publickey=x&public_key=y&oauth=1&utm_source=z&format=json&hl=en&order=price&turkey=1&tokenizer=cl100k&tokens2=x&keyid=k&sortkeyid=1&resourcekey=r&mkt_tok=m&gclid=g&srsltid=s&armSkuName=a&meterId=m&kid=k&tokenise=t&tokens_per_minute=1&tokens_training=1&max_tokens_trimmed=1&user_keyword=x&api_keywords=y&session_idle=5&tokenization=bpe&maxtokens8k=1&tokens1M=1&maxTokensPerMinute=1&outputtokens1m=1&tokens_price=1&api_keynotes=1&user_keywords=1"]) {
  if (priceSourceHasCredential(source)) bad.push("U2 an ordinary citation was refused: " + source);
}
const leaked = { ...good.prices[0], source: "https://user:pass@example.com/pricing" };
const credentialIssue = priceTableSourceIssues([leaked], []).join(" ");
if (!credentialIssue.includes("a price source is a citation; remove the credential")) bad.push("U2 the credential refusal says why: " + credentialIssue);
// A stored entry sent back unchanged is not judged; whole-config validation doesn't judge sources at all.
if (priceTableSourceIssues([leaked], [leaked]).length) bad.push("U2 an unchanged stored entry blocked a save");
if (usageConfigIssues({ prices: [leaked] }).length || validateMindStoneConfig({ usage: { prices: [leaked] } }).length) bad.push("U2 a stored credential source blocks whole-config validation");
// Shown hidden by the route, so a save of the table as shown replaces it.
if (priceTableForDisplay([leaked])[0].source !== PRICE_SOURCE_HIDDEN) bad.push("U2 a stored credential source is shown");

// U3.
const cfg = (usage) => ({ usage });
if (isAdvancedChange("usage.prices", cfg({ prices: good.prices }), cfg({}))) bad.push("U3 adding prices needs the permission");
if (isAdvancedChange("usage.prices", cfg({}), cfg({ prices: good.prices }))) bad.push("U3 removing prices needs the permission");
if (!isAdvancedChange("usage.retentionDays", cfg({ retentionDays: 30 }), cfg({}))) bad.push("U3 setting retention is free");
if (!isAdvancedChange("usage.retentionDays", cfg({ retentionDays: 30 }), cfg({ retentionDays: 90 }))) bad.push("U3 shortening retention is free");
if (isAdvancedChange("usage.retentionDays", cfg({ retentionDays: 365 }), cfg({ retentionDays: 90 }))) bad.push("U3 lengthening retention needs the permission");
if (isAdvancedChange("usage.retentionDays", cfg({}), cfg({ retentionDays: 90 }))) bad.push("U3 keeping everything needs the permission");

// U4.
const rows = [];
setModelUsageSink((row) => rows.push(row));
recordModelUsage({ provider: "p", model: "m", inputTokens: 5, outputTokens: 2 }, "chat_reply");
withUsageAttribution({ userId: "u1", runId: "r1" }, () => {
  recordModelUsage({ provider: "p", model: "m", purpose: "tool_round", toolNames: ["read", "{\"path\":\"README.md\"}", "bash"] }, "chat_reply");
  withUsagePurpose("title", () => recordModelUsage({ provider: "p", model: "m" }, "summary"));
  withUsageAttribution({ parentRunId: "r1", runId: "r2" }, () => {
    recordModelUsage({ provider: "p", model: "m", purpose: "tool_round" }, "chat_reply");
    recordModelUsage({ provider: "p", model: "m" }, "chat_reply");
    recordModelUsage({ provider: "p", model: "m", purpose: "compaction" }, "chat_reply");
  });
});
withUsageAttribution({ userId: "u2", runId: "r9" }, () => withUsageAttribution({ userId: "system" }, () => recordModelUsage({ provider: "p", model: "m" }, "memory_embed"), { replace: true }));
setModelUsageSink(undefined);
const purposes = rows.map((r) => r.purpose).join(",");
if (purposes !== "chat_reply,tool_round,title,delegate_child,delegate_child,compaction,memory_embed") bad.push("U4 purposes: " + purposes);
if (rows[1].toolNames.join(",") !== "read,bash") bad.push("U4 tool names: " + JSON.stringify(rows[1].toolNames));
if (rows[3].parentRunId !== "r1" || rows[3].runId !== "r2" || rows[3].userId !== "u1") bad.push("U4 a child row: " + JSON.stringify(rows[3]));
if (rows[6].userId !== "system" || rows[6].runId) bad.push("U4 a replaced attribution kept the turn's: " + JSON.stringify(rows[6]));
if (rows[0].userId || rows[0].runId) bad.push("U4 a call outside any attribution got one: " + JSON.stringify(rows[0]));

// U4b. A tool name the turn didn't offer is not kept (it is text the model wrote).
const { toolNamesOfAssistantMessage } = await import(`${process.cwd()}/packages/mindstone-gateway/dist/usage-ledger.js`);
const msg = { content: [{ type: "toolCall", name: "read" }, { type: "toolCall", name: "ssn_123456789" }, { type: "text", text: "x" }] };
if (toolNamesOfAssistantMessage(msg, new Set(["read"])).join() !== "read,unknown_tool") bad.push("U4b known tools: " + toolNamesOfAssistantMessage(msg, new Set(["read"])));
if (toolNamesOfAssistantMessage(msg).join() !== "unknown_tool,unknown_tool") bad.push("U4b no tools offered: " + toolNamesOfAssistantMessage(msg));

// U5.
const dir = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "usage-unit-"));
const ledger = new UsageLedger(path.join(dir, "usage.sqlite"));
const prices = usagePriceTable({ prices: [{ model: "p/priced", input: 1, output: 2, cached: 0.5, source: "s", asOf: "2026-12-01" }, { model: "p/ref", input: 10, output: 10, source: "s", asOf: "2026-12-01", referencePrice: true }] });
const add = (over) => ledger.append({ at: "2026-12-04T10:00:00.000Z", provider: "p", model: "priced", purpose: "chat_reply", inputTokens: 0, outputTokens: 0, cachedTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0, estimated: false, toolNames: [], ...over });
add({ userId: "a", inputTokens: 1_000_000, outputTokens: 1_000_000, cachedTokens: 1_000_000, conversationId: "c1" });
add({ userId: "a", model: "ref", inputTokens: 1_000_000, conversationId: "c1", at: "2026-12-05T10:00:00.000Z" });
add({ userId: "b", model: "free", inputTokens: 500, outputTokens: 100, conversationId: "c2", estimated: true, purpose: "title" });
add({ userId: "old", at: "2020-01-01T00:00:00.000Z", inputTokens: 1 });
const all = ledger.summary({ filter: { from: "2026-01-01" }, prices });
if (all.totals.calls !== 3 || all.totals.cost !== 3.5 || all.totals.referenceCost !== 10 || all.totals.unpricedCalls !== 1 || all.totals.pricing !== "partial" || all.totals.estimatedCalls !== 1) bad.push("U5 totals: " + JSON.stringify(all.totals));
const free = ledger.summary({ filter: { model: "p/free" }, prices });
if (free.totals.cost !== null || free.totals.pricing !== "unpriced") bad.push("U5 an unpriced model's cost: " + JSON.stringify(free.totals));
for (const groupBy of ["day", "user", "agent", "model", "purpose", "conversation"]) {
  const seen = [];
  let cursor;
  do {
    const page = ledger.summary({ filter: { from: "2026-01-01" }, prices, groupBy, limit: 1, cursor });
    seen.push(...page.groups);
    cursor = page.next;
  } while (cursor);
  const sum = (key) => seen.reduce((total, g) => total + (g[key] ?? 0), 0);
  if (sum("calls") !== 3 || sum("totalTokens") !== all.totals.totalTokens || Math.abs(sum("cost") - 3.5) > 1e-9) bad.push(`U5 ${groupBy} groups don't sum to the totals: ${JSON.stringify(seen)}`);
}
try { ledger.summary({ filter: {}, prices, groupBy: "user", cursor: "not-a-cursor!" }); bad.push("U5 a bad cursor was taken"); } catch {}
try { ledger.summary({ filter: { from: "yesterday" }, prices }); bad.push("U5 a bad date was taken"); } catch {}
if (ledger.prune(30, Date.parse("2026-12-05T12:00:00Z")) !== 1 || ledger.summary({ filter: {}, prices }).totals.calls !== 3) bad.push("U5 retention did not delete exactly the old row");
if (usageCsvField("=HYPERLINK(1)") !== "'=HYPERLINK(1)" || usageCsvField('a,"b"') !== '"a,""b"""' || usageCsvField(-1) !== "-1") bad.push("U5 CSV escaping");
const csv = usageCallsCsv(ledger.calls({ filter: {}, prices }).calls, ["persona"]);
if (csv.header.includes("persona") || csv.lines.split("\r\n").filter(Boolean).length !== 3) bad.push("U5 CSV rows: " + csv.header + csv.lines);
ledger.close();

// U6. The report documents.
{
  const { renderDocx, renderPdf, xmlSafe, pdfChars, zipStored } = await import("./packages/mindstone-gateway/dist/report-document.js");
  const { reportCost, rollUpDays, reportWeekOf } = await import("./packages/mindstone-gateway/dist/usage-report.js");
  const doc = {
    title: "Usage and cost report",
    lines: [["Covers", "Everyone's usage"], ["Odd", "ctl\u0001\u0007 <&> \"q\" \ud800 lone"]],
    totalsTitle: "Totals",
    totals: [["Cost", "$1.00"]],
    tables: [{ title: "By user", columns: [{ label: "User" }, { label: "Calls", align: "right" }], rows: [["Zoë名前🙂", "3"], ["x".repeat(400), "1"]], note: "a note" }, { title: "Empty", columns: [{ label: "K" }], rows: [] }],
    notesTitle: "Notes",
    notes: ["word ".repeat(80)],
  };
  try {
    const entries = unzipEntries(renderDocx(doc));
    const xml = entries.get("word/document.xml") ?? "";
    for (const part of ["[Content_Types].xml", "_rels/.rels", "word/document.xml", "word/_rels/document.xml.rels", "word/styles.xml", "docProps/core.xml"]) if (!entries.has(part)) bad.push("U6 the docx has no " + part);
    if (!xml.includes("Zoë名前🙂") || !xml.includes("&lt;&amp;&gt;") || /[\u0001\u0007]/.test(xml) || /\ud800/.test(xml) || !xml.includes("Nothing in this range.")) bad.push("U6 the docx text: " + xml.slice(0, 300));
    if (!xml.includes('w:orient="landscape"') || !xml.includes("<w:tblHeader/>")) bad.push("U6 the docx layout");
  } catch (error) { bad.push("U6 the docx zip: " + error.message); }
  const stored = zipStored([{ name: "a.txt", data: Buffer.from("hello") }, { name: "b/c.txt", data: Buffer.from("") }]);
  try { const e = unzipEntries(stored); if (e.get("a.txt") !== "hello" || e.get("b/c.txt") !== "") bad.push("U6 zip contents"); } catch (error) { bad.push("U6 zip: " + error.message); }
  if (xmlSafe("a\u0000b\u000bc\ud83d\ude42\udc00\ufffe") !== "a\ufffdb\ufffdc\ud83d\ude42\ufffd\ufffd") bad.push("U6 xmlSafe: " + JSON.stringify(xmlSafe("a\u0000b\u000bc\ud83d\ude42\udc00\ufffe")));
  const latin = pdfChars("Zoë €5 “q” — ok");
  const cjk = pdfChars("名前🙂x");
  if (latin.lossy || latin.chars.join("") !== "Zoë €5 “q” — ok" || !cjk.lossy || cjk.chars.join("") !== "???x") bad.push("U6 pdfChars: " + JSON.stringify([latin, cjk]));
  const pdf = pdfCheck(renderPdf(doc));
  if (pdf.problems.length) bad.push("U6 the PDF structure: " + pdf.problems.join(", "));
  if (!pdf.shown.includes("Usage and cost report") || !pdf.shown.includes("Zo\u00eb???") || !pdf.shown.includes('shown as "?"') || !pdf.shown.includes("\x85")) bad.push("U6 the PDF text: " + pdf.shown.slice(0, 400));
  if (pdf.shown.split("\n").some((line) => line.length > 136)) bad.push("U6 a PDF line is wider than the page");
  const wide = pdfCheck(renderPdf({ ...doc, tables: [{ title: "Wide", columns: Array.from({ length: 30 }, (_, i) => ({ label: `Column ${i}` })), rows: [Array.from({ length: 30 }, (_, i) => `value ${i}`)] }] }));
  if (wide.shown.split("\n").some((line) => line.length > 136)) bad.push("U6 a table too wide to fit was not cut to the page");
  const plain = pdfCheck(renderPdf({ ...doc, lines: [], tables: [] }));
  if (plain.shown.includes('shown as "?"')) bad.push("U6 the PDF said characters were lost when none were");
  const long = pdfCheck(renderPdf({ ...doc, tables: [{ title: "Many", columns: [{ label: "K" }], rows: Array.from({ length: 200 }, (_, i) => [`row ${i}`]) }] }));
  if (long.pages < 3 || !long.shown.includes("row 199") || (long.shown.match(/^K\s*$/gm) ?? []).length < long.pages - 1) bad.push(`U6 a long table: ${long.pages} pages, header repeated ${(long.shown.match(/^K\s*$/gm) ?? []).length} times`);
  if (reportCost({ pricing: "none", cost: null, unpricedCalls: 0 }) !== "—" || reportCost({ pricing: "unpriced", cost: null, unpricedCalls: 2 }) !== "Unpriced" || reportCost({ pricing: "partial", cost: 1.5, unpricedCalls: 2 }) !== "$1.50 + 2 unpriced calls" || reportCost({ pricing: "partial", cost: null, unpricedCalls: 2 }) !== "+ 2 unpriced calls" || reportCost({ pricing: "priced", cost: 0.01234, unpricedCalls: 0 }) !== "$0.0123") bad.push("U6 reportCost");
  const day = (key, calls, cost, unpriced) => ({ key, calls, inputTokens: calls, outputTokens: 0, cachedTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0, totalTokens: calls, estimatedCalls: 0, cost, referenceCost: null, unpricedCalls: unpriced, pricing: "priced" });
  let weeks = [];
  try { weeks = rollUpDays([day("2026-11-30", 1, 1, 0), day("2026-12-06", 2, null, 2), day("2026-12-07", 4, 0.5, 0), day(null, 9, 9, 0)], "week"); } catch (error) { bad.push("U6 a day with no key broke the roll-up: " + error.message); }
  if (weeks.length !== 2 || weeks[0].key !== "2026-12-07" || weeks[1].key !== "2026-11-30" || weeks[1].calls !== 3 || weeks[1].cost !== 1 || weeks[1].pricing !== "partial") bad.push("U6 weeks: " + JSON.stringify(weeks));
  const months = rollUpDays([day("2026-11-30", 1, null, 1), day("2026-12-01", 1, null, 1)], "month");
  if (months.length !== 2 || months[0].key !== "2026-12" || months[0].cost !== null || months[0].pricing !== "unpriced") bad.push("U6 months: " + JSON.stringify(months));
  if (reportWeekOf("2026-12-06") !== "2026-11-30" || reportWeekOf("2026-12-07") !== "2026-12-07") bad.push("U6 week of");
}
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# --- Gateway.
export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_OPENAI_RECORD}"
node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
export EMBEDDER_BASE_URL="http://127.0.0.1:${STUB_PORT}/v1"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'
mkdir -p "${TEMP_RUNTIME}/work"
echo "README-FILE-BODY-SENTINEL" >"${TEMP_RUNTIME}/work/README.md"
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "USAGE_TOKEN" }, admin: { tokenEnv: "USAGE_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", backgroundDecisionModel: "stub/nimble:latest", pi: { agentDir: root + "/pi-agent", gatewayBuiltinTools: ["read"], noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/m1" }, helper: { id: "helper", defaultModel: "stub/m1", description: "Answers delegated questions" } };
c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
c.memory = { ...(c.memory ?? {}), vectorStore: "sqlite-vec", embeddingProvider: "openai-compatible:stub-embed", autoRecall: true, implicitLearning: { enabled: true } };
c.workspace = { root: root + "/work" };
c.usage = { prices: [{ model: "stub/m1", input: 2, output: 8, cached: 0.5, source: "smoke price sheet", asOf: "2026-12-01" }] };
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
import { DatabaseSync } from "node:sqlite";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const dbPath = `${root}/mindstone/usage/usage.sqlite`;
const bad = [];
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const auth = { authorization: `Bearer ${process.env.USAGE_TOKEN}` };
const as = (role, user) => ({ ...auth, "x-mindstone-admin-token": process.env.USAGE_ADMIN_TOKEN, "x-mindstone-user-role": role, ...(user ? { "x-mindstone-user-id": user } : {}), "content-type": "application/json" });
const ADMIN = as("admin", "smoke-admin");
const USER = as("user", "smoke-user");
const P = "PROMPT-SENTINEL-HERON";
async function chat(role, user, conversation, text, extra = {}) {
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": conversation }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }], ...extra }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${conversation}: ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
}
const db = () => new DatabaseSync(dbPath, { readOnly: true });
const rowsWhere = (sql, ...params) => { const d = db(); try { return d.prepare(`SELECT * FROM usage_calls WHERE ${sql} ORDER BY id`).all(...params); } finally { d.close(); } };
async function waitRows(sql, params, want, ms = 15_000) {
  const until = Date.now() + ms;
  while (Date.now() < until) {
    const found = rowsWhere(sql, ...params);
    if (found.length >= want) return found;
    await sleep(150);
  }
  return rowsWhere(sql, ...params);
}
const get = async (path, headers = ADMIN) => { const res = await fetch(`${process.env.BASE}${path}`, { headers }); const text = await res.text(); let body; try { body = JSON.parse(text); } catch { body = text; } return { status: res.status, body, headers: res.headers }; };
const near = (a, b) => typeof a === "number" && Math.abs(a - b) < 1e-9;
import zlib from "node:zlib";
// A zip's entries, read from its central directory, each CRC checked (a reader apart from the writer).
const unzipEntries = (buf) => {
  const end = buf.lastIndexOf(Buffer.from([0x50, 0x4b, 0x05, 0x06]));
  if (end < 0) throw new Error("no end of central directory");
  const count = buf.readUInt16LE(end + 10);
  let at = buf.readUInt32LE(end + 16);
  const out = new Map();
  for (let n = 0; n < count; n += 1) {
    if (buf.readUInt32LE(at) !== 0x02014b50) throw new Error("bad central entry");
    const method = buf.readUInt16LE(at + 10), crc = buf.readUInt32LE(at + 16), size = buf.readUInt32LE(at + 20);
    const nameLen = buf.readUInt16LE(at + 28), extra = buf.readUInt16LE(at + 30), comment = buf.readUInt16LE(at + 32), local = buf.readUInt32LE(at + 42);
    const name = buf.subarray(at + 46, at + 46 + nameLen).toString("utf8");
    if (buf.readUInt32LE(local) !== 0x04034b50 || method !== 0) throw new Error("bad local entry " + name);
    const start = local + 30 + buf.readUInt16LE(local + 26) + buf.readUInt16LE(local + 28);
    const data = buf.subarray(start, start + size);
    if ((zlib.crc32(data) >>> 0) !== crc) throw new Error("CRC mismatch " + name);
    out.set(name, data.toString("utf8"));
    at += 46 + nameLen + extra + comment;
  }
  return out;
};
// A PDF's structure: header, every xref offset at its "N 0 obj", startxref at "xref"; and its shown text.
const pdfCheck = (buf) => {
  const text = buf.toString("latin1");
  const problems = [];
  if (!text.startsWith("%PDF-1.4\n") || !text.endsWith("%%EOF\n")) problems.push("header or end");
  const startxref = Number(/startxref\n(\d+)\n%%EOF\n$/.exec(text)?.[1]);
  if (text.slice(startxref, startxref + 4) !== "xref") problems.push("startxref");
  const table = /xref\n0 (\d+)\n([\s\S]*?)trailer/.exec(text.slice(startxref));
  const entries = (table?.[2] ?? "").trim().split("\n").slice(1);
  if (!table || entries.length !== Number(table[1]) - 1) problems.push("xref size");
  entries.forEach((entry, i) => { const off = Number(entry.slice(0, 10)); if (!text.startsWith(`${i + 1} 0 obj\n`, off)) problems.push(`object ${i + 1} offset`); });
  for (const m of text.matchAll(/<< \/Length (\d+) >>\nstream\n/g)) { const begin = m.index + m[0].length; if (text.slice(begin + Number(m[1]), begin + Number(m[1]) + 10) !== "\nendstream") problems.push("stream length"); }
  const shown = [...text.matchAll(/<([0-9a-f]+)> Tj/g)].map((m) => Buffer.from(m[1], "hex").toString("latin1")).join("\n");
  return { problems, shown, pages: Number(/\/Type \/Pages \/Kids \[[^\]]*\] \/Count (\d+)/.exec(text)?.[1]) };
};

// G1. A chat turn.
const reply1 = await chat("admin", "smoke-admin", "u-chat", `${P} plain question about the ledger`);
if (reply1 !== "STUB-TOOL-TURNS-OK") bad.push("G1 control: the reply: " + reply1);
const chat1 = await waitRows("conversation_id = ? AND purpose = 'chat_reply'", ["u-chat"], 1);
const r1 = chat1[0];
if (!r1 || r1.user_id !== "smoke-admin" || r1.audience !== "owner" || r1.agent_id !== "default" || !r1.run_id || r1.provider !== "stub" || r1.model !== "m1" || r1.input_tokens !== 8 || r1.output_tokens !== 6 || r1.estimated !== 0 || r1.stop_reason !== "stop") bad.push("G1 the chat_reply row: " + JSON.stringify(r1));
if (!String(r1?.session_key ?? "").endsWith(":u-chat")) bad.push("G1 the session key: " + r1?.session_key);
const embed1 = await waitRows("conversation_id = ? AND purpose = 'memory_embed'", ["u-chat"], 1);
if (!embed1.length || embed1[0].user_id !== "smoke-admin" || embed1[0].input_tokens % 7 !== 0) bad.push("G1 the index update's embedding row: " + JSON.stringify(embed1));
const decision1 = await waitRows("conversation_id = ? AND purpose = 'memory_decision'", ["u-chat"], 2);
// The decision model (#317 phase 2): one row per /v1/systemone request (the shared one and from_owner alone),
// its model and latency, and no tokens (the protocol reports none, and none are estimated).
if (decision1.length < 2 || decision1.some((d) => d.run_id !== r1?.run_id || d.user_id !== "smoke-admin" || d.provider !== "stub" || d.model !== "nimble:latest" || d.input_tokens !== 0 || d.output_tokens !== 0 || d.estimated !== 0 || typeof d.duration_ms !== "number")) bad.push("G1 the background decision rows: " + JSON.stringify(decision1));
const probeRows = rowsWhere("purpose = 'provider_test' AND model = 'nimble:latest'");
if (probeRows.length !== 1) bad.push("G1 the decision model's probe should be one provider_test row: " + JSON.stringify(probeRows));

// G2. A tool round.
const reply2 = await chat("admin", "smoke-admin", "u-tool", `Q-TOOL-TURN ${P} read the readme`);
if (reply2 !== "FINAL-ANSWER-OK") bad.push("G2 control: the reply: " + reply2);
const rounds = rowsWhere("conversation_id = ? AND purpose IN ('tool_round', 'chat_reply')", "u-tool");
const toolRounds = rounds.filter((r) => r.purpose === "tool_round");
if (toolRounds.length !== 2 || !toolRounds.every((r) => r.tool_names === '["read"]' && r.stop_reason === "toolUse") || rounds.filter((r) => r.purpose === "chat_reply").length !== 1) bad.push("G2 the rounds: " + JSON.stringify(rounds));
if (new Set(rounds.map((r) => r.run_id)).size !== 1) bad.push("G2 the rounds are not one run");
// The recall embedding (the first turn had no index yet, so the second one's).
const recall2 = rowsWhere("conversation_id = ? AND purpose = 'memory_recall'", "u-tool");
if (!recall2.length || recall2[0].run_id !== rounds[0]?.run_id || recall2[0].provider !== "openai-compatible" || recall2[0].model !== "stub-embed" || recall2[0].input_tokens !== 7 || recall2[0].estimated !== 0) bad.push("G1 the recall embedding row: " + JSON.stringify(recall2));

// G3. A title.
const titleRes = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "x-mindstone-conversation-id": "u-chat" }, body: JSON.stringify({ model: "mindstone/title", messages: [{ role: "user", content: `user: ${P} planning the harbor survey` }] }) });
if (titleRes.status !== 200) bad.push("G3 the title request: " + titleRes.status);
const titles = rowsWhere("purpose = 'title'");
if (titles.length !== 1 || titles[0].conversation_id !== "u-chat" || titles[0].run_id !== null || titles[0].user_id !== "smoke-admin" || titles[0].agent_id !== "default" || titles[0].input_tokens !== 8) bad.push("G3 the title row: " + JSON.stringify(titles));

// G4. Cached and reasoning tokens; no usage at all.
await chat("admin", "smoke-admin", "u-cached", `Q-USAGE-CACHED ${P}`);
const cached = rowsWhere("conversation_id = ? AND purpose = 'chat_reply'", "u-cached")[0];
if (!cached || cached.input_tokens !== 60 || cached.cached_tokens !== 40 || cached.reasoning_tokens !== 12 || cached.output_tokens !== 30) bad.push("G4 the cached row: " + JSON.stringify(cached));
await chat("admin", "smoke-admin", "u-none", `Q-USAGE-NONE ${P}`);
const none = rowsWhere("conversation_id = ? AND purpose = 'chat_reply'", "u-none")[0];
if (!none || none.estimated !== 1 || none.output_tokens < 1) bad.push("G4 a call with no usage is not estimated: " + JSON.stringify(none));

// G5. A delegated child.
const reply5 = await chat("admin", "smoke-admin", "u-delegate", `P-ONE ${P}`);
if (reply5 !== "P-ONE-DONE") bad.push("G5 control: the reply: " + reply5);
const parentRounds = rowsWhere("conversation_id = ? AND parent_run_id IS NULL AND purpose IN ('tool_round', 'chat_reply')", "u-delegate");
const childRows = rowsWhere("conversation_id = ? AND purpose = 'delegate_child'", "u-delegate");
const parentRun = parentRounds[0]?.run_id;
if (!parentRun || parentRounds.find((r) => r.purpose === "tool_round")?.tool_names !== '["delegate"]') bad.push("G5 the parent's rounds: " + JSON.stringify(parentRounds));
if (childRows.length !== 1 || childRows[0].parent_run_id !== parentRun || childRows[0].run_id === parentRun || childRows[0].agent_id !== "helper" || childRows[0].user_id !== "smoke-admin") bad.push("G5 the child's rows: " + JSON.stringify(childRows));
const detail5 = await get("/admin/usage/conversations/u-delegate");
const turn5 = detail5.body.turns?.find((t) => t.runId === parentRun);
if (detail5.status !== 200 || !turn5 || turn5.children?.length !== 1 || turn5.children[0].runId !== childRows[0]?.run_id || !turn5.children[0].calls.some((c) => c.purpose === "delegate_child") || turn5.calls.filter((c) => c.purpose === "tool_round").length !== 1) bad.push("G5 the detail: " + JSON.stringify(detail5.body).slice(0, 800));
if (turn5 && turn5.totals.calls !== turn5.calls.length + turn5.children[0].calls.length) bad.push("G5 the turn's totals don't include its child");
const detail2 = await get("/admin/usage/conversations/u-tool");
if (detail2.body.turns?.[0]?.calls?.filter((c) => c.purpose === "tool_round").length !== 2 || detail2.body.turns[0].calls.find((c) => c.purpose === "tool_round")?.toolNames?.[0] !== "read") bad.push("G2 the detail's tool rounds: " + JSON.stringify(detail2.body).slice(0, 600));
const detail3 = await get("/admin/usage/conversations/u-chat");
if (!detail3.body.other?.some((c) => c.purpose === "title")) bad.push("G3 the title isn't in the conversation's other calls: " + JSON.stringify(detail3.body.other));

// G8 first part: a non-admin's own turn.
await chat("user", "smoke-user", "u-user", `${P} the non-admin's own question`);
await waitRows("user_id = ? AND purpose = 'chat_reply'", ["smoke-user"], 1);
// The index update and decision may still be running for earlier turns; let them settle.
await sleep(1500);

// G6. Priced and unpriced.
const sum = await get("/admin/usage/summary");
const t = sum.body.totals;
if (sum.status !== 200 || sum.body.scope !== "all" || sum.body.currency !== "USD" || t.pricing !== "partial" || !(t.cost > 0) || t.unpricedCalls < 1 || t.referenceCost !== null) bad.push("G6 the totals: " + JSON.stringify(sum.body));
const byModel = await get("/admin/usage/summary?groupBy=model");
const priced = byModel.body.groups?.find((g) => g.key === "stub/m1");
const unpriced = byModel.body.groups?.find((g) => g.key === "openai-compatible/stub-embed");
const d = db();
const m1 = d.prepare("SELECT SUM(input_tokens) i, SUM(output_tokens) o, SUM(cached_tokens) c, SUM(cache_write_tokens) w, COUNT(*) n FROM usage_calls WHERE provider = 'stub' AND model = 'm1'").get();
const totalCalls = d.prepare("SELECT COUNT(*) n FROM usage_calls").get().n;
d.close();
const m1Cost = (m1.i * 2 + m1.o * 8 + m1.c * 0.5 + m1.w * 2) / 1e6;
if (!priced || !near(priced.cost, Math.round(m1Cost * 1e8) / 1e8) || priced.pricing !== "priced" || priced.calls !== m1.n) bad.push(`G6 the priced model: ${JSON.stringify(priced)} (want ${m1Cost})`);
if (!unpriced || unpriced.cost !== null || unpriced.pricing !== "unpriced" || unpriced.unpricedCalls !== unpriced.calls) bad.push("G6 the unpriced model: " + JSON.stringify(unpriced));
const models = await get("/admin/usage/models");
const embedModel = models.body.models?.find((m) => m.model === "openai-compatible/stub-embed");
if (models.body.models?.find((m) => m.model === "stub/m1")?.price?.source !== "smoke price sheet" || embedModel?.pricing !== "unpriced" || embedModel?.price !== null) bad.push("G6 the models: " + JSON.stringify(models.body));

// G7. Group sums equal the totals, across pages.
for (const groupBy of ["day", "user", "agent", "model", "purpose", "conversation"]) {
  const groups = [];
  let cursor = "";
  for (let i = 0; i < 50; i += 1) {
    const page = await get(`/admin/usage/summary?groupBy=${groupBy}&limit=2${cursor ? `&cursor=${cursor}` : ""}`);
    if (page.status !== 200) { bad.push(`G7 ${groupBy}: ${page.status} ${JSON.stringify(page.body)}`); break; }
    groups.push(...page.body.groups);
    if (!page.body.next) break;
    cursor = page.body.next;
  }
  const s = (k) => groups.reduce((total, g) => total + (g[k] ?? 0), 0);
  if (s("calls") !== t.calls || s("calls") !== totalCalls || s("inputTokens") !== t.inputTokens || s("outputTokens") !== t.outputTokens || s("cachedTokens") !== t.cachedTokens || !near(Math.round(s("cost") * 1e8) / 1e8, t.cost)) bad.push(`G7 ${groupBy} groups don't sum to the totals: ${JSON.stringify({ calls: s("calls"), totals: t })}`);
}
const purposeGroups = (await get("/admin/usage/summary?groupBy=purpose&limit=50")).body.groups.map((g) => g.key).sort().join(",");
for (const want of ["chat_reply", "tool_round", "delegate_child", "title", "memory_embed", "memory_recall", "memory_decision"]) {
  if (!purposeGroups.split(",").includes(want)) bad.push(`G7 no ${want} rows: ${purposeGroups}`);
}
const filtered = await get("/admin/usage/summary?purpose=tool_round");
if (filtered.body.totals?.calls !== rowsWhere("purpose = 'tool_round'").length) bad.push("G7 the purpose filter: " + JSON.stringify(filtered.body.totals));
for (const [query, status] of [["groupBy=team", 400], ["purpose=chat", 400], ["from=yesterday", 400], ["groupBy=user&cursor=zz!", 400], ["limit=0", 400]]) {
  const r = await get(`/admin/usage/summary?${query}`);
  if (r.status !== status) bad.push(`G7 ${query}: ${r.status}, not ${status}`);
}

// G8. A non-admin sees only their own.
const own = await get("/admin/usage/summary", USER);
const ownCount = rowsWhere("user_id = ?", "smoke-user").length;
if (own.status !== 200 || own.body.scope !== "own" || own.body.totals.calls !== ownCount || own.body.filter?.user !== "smoke-user") bad.push(`G8 a non-admin's summary: ${JSON.stringify(own.body)} (own rows ${ownCount})`);
const ownUsers = await get("/admin/usage/summary?groupBy=user", USER);
if (ownUsers.body.groups?.length !== 1 || ownUsers.body.groups[0].key !== "smoke-user") bad.push("G8 a non-admin's user groups: " + JSON.stringify(ownUsers.body.groups));
const ownConvs = await get("/admin/usage/summary?groupBy=conversation", USER);
if (ownConvs.body.groups?.some((g) => g.key !== "u-user")) bad.push("G8 a non-admin sees another conversation: " + JSON.stringify(ownConvs.body.groups));
if ((await get("/admin/usage/summary?user=smoke-admin", USER)).status !== 403) bad.push("G8 a non-admin naming another user was not refused");
if ((await get("/admin/usage/summary?user=smoke-user", USER)).status !== 200) bad.push("G8 a non-admin naming themselves was refused");
if ((await get("/admin/usage/conversations/u-chat", USER)).status !== 404) bad.push("G8 a non-admin read another user's conversation");
const ownDetail = await get("/admin/usage/conversations/u-user", USER);
if (ownDetail.status !== 200 || JSON.stringify(ownDetail.body).includes("personaId") || JSON.stringify(ownDetail.body).includes("sessionKey") || ownDetail.body.turns?.[0]?.userId !== "smoke-user") bad.push("G8 a non-admin's own detail: " + JSON.stringify(ownDetail.body).slice(0, 600));
const ownModels = await get("/admin/usage/models", USER);
if (ownModels.body.models?.reduce((n, m) => n + m.calls, 0) !== ownCount) bad.push("G8 a non-admin's models count others' calls: " + JSON.stringify(ownModels.body));
if ((await get("/admin/usage/summary", as("user"))).status !== 400) bad.push("G8 a non-admin with no user id was not refused");
if ((await get("/admin/usage/summary", { ...auth, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" })).status !== 401) bad.push("G8 no admin credential was not 401");
// The rest of the admin API still needs the admin role.
if ((await get("/admin/status", USER)).status !== 403) bad.push("G8 a non-admin reached /admin/status");

// G9. CSV export.
const csv = await get("/admin/usage/export.csv");
const lines = String(csv.body).split("\r\n").filter(Boolean);
if (csv.status !== 200 || !csv.headers.get("content-type")?.startsWith("text/csv") || !lines[0].startsWith("id,at,user,audience,agent,persona,conversation,run,parent_run,provider,model") || lines.length - 1 !== totalCalls || csv.headers.get("x-mindstone-usage-rows") !== String(totalCalls)) bad.push(`G9 the CSV: ${csv.status} ${lines.length - 1} rows of ${totalCalls}: ${lines.slice(0, 2).join(" | ")}`);
const ownCsv = await get("/admin/usage/export.csv", USER);
const ownLines = String(ownCsv.body).split("\r\n").filter(Boolean);
if (ownLines.length - 1 !== ownCount || ownLines[0].includes("persona") || ownLines.slice(1).some((l) => !l.split(",")[2]?.includes("smoke-user"))) bad.push("G9 a non-admin's CSV: " + ownLines.slice(0, 3).join(" | "));
const groupedCsv = await get("/admin/usage/export.csv?groupBy=purpose");
if (!String(groupedCsv.body).startsWith("key,calls,input_tokens") || !/\r\ntool_round,3,/.test(String(groupedCsv.body))) bad.push("G9 the grouped CSV: " + String(groupedCsv.body).slice(0, 300));
const audit = fs.readFileSync(`${root}/mindstone/admin/audit.jsonl`, "utf8");
if (!audit.includes('"action":"usage_exported"')) bad.push("G9 the export was not audited");

// G10. No message text anywhere in the ledger's files.
const ownerUser = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify({ model: "mindstone/default", user: `${P} words in the user field`, messages: [{ role: "user", content: "hello from the owner" }] }) });
if (ownerUser.status !== 200) bad.push("G10 the owner request: " + ownerUser.status);
await waitRows("user_id = 'owner' AND purpose = 'chat_reply'", [], 1);
if (rowsWhere("user_id LIKE 'h:%' OR user_id LIKE '%words%'").length) bad.push("G10 the body's user field was used as the user");
if (!rowsWhere("user_id = 'owner' AND purpose = 'chat_reply'").length) bad.push("G10 an owner request with no forwarded user is not counted as the owner's");
await sleep(1000);
const files = fs.readdirSync(`${root}/mindstone/usage`).map((name) => `${root}/mindstone/usage/${name}`);
const bytes = Buffer.concat(files.map((file) => fs.readFileSync(file))).toString("latin1");
for (const text of [P, "plain question", "read the readme", "harbor survey", "words in the user field", "hello from the owner", "STUB-TOOL-TURNS-OK", "FINAL-ANSWER-OK", "INTERMEDIATE-ONE", "CHILD-ANSWER-OK", "README-FILE-BODY-SENTINEL", "README.md", "USAGE-CACHED-OK", "C-ECHO please answer"]) {
  if (bytes.includes(text)) bad.push(`G10 the ledger holds message text: ${text}`);
}
const columns = (() => { const x = db(); try { return x.prepare("PRAGMA table_info(usage_calls)").all().map((c) => c.name).join(","); } finally { x.close(); } })();
if (/text|content|prompt|message|reply|args|argument|error/i.test(columns)) bad.push("G10 the table has a column for text: " + columns);

// G11. The price table and retention through the admin API.
const patch = (body, headers = ADMIN) => fetch(`${process.env.BASE}/admin/config/usage`, { method: "PATCH", headers, body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
const withRef = [{ model: "stub/m1", input: 2, output: 8, cached: 0.5, source: "smoke price sheet", asOf: "2026-12-01" }, { model: "openai-compatible/stub-embed", input: 0.02, output: 0, source: "local model, reference", asOf: "2026-12-02", referencePrice: true }];
const putPrices = async (prices, headers = ADMIN) => {
  const etag = (await get("/admin/usage/prices")).body.etag;
  return fetch(`${process.env.BASE}/admin/usage/prices`, { method: "PUT", headers: { ...headers, "if-match": etag }, body: JSON.stringify({ prices }) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
};
let p = await putPrices(withRef);
if (p.status !== 200 || p.body.added + p.body.changed < 1) bad.push("G11 setting prices (no permission needed): " + JSON.stringify(p));
const sum2 = await get("/admin/usage/summary");
if (!(sum2.body.totals.referenceCost > 0) || !(sum2.body.totals.cost >= t.cost)) bad.push("G11 a reference price is not shown apart: " + JSON.stringify(sum2.body.totals));
const refGroup = (await get("/admin/usage/summary?groupBy=model")).body.groups.find((g) => g.key === "openai-compatible/stub-embed");
if (!refGroup || refGroup.cost !== null || !(refGroup.referenceCost > 0) || refGroup.pricing !== "priced") bad.push("G11 the reference-priced model: " + JSON.stringify(refGroup));
p = await putPrices([{ model: "stub/m1", input: -2, output: 8, source: "x", asOf: "2026-12-01" }]);
if (p.status !== 422) bad.push("G11 a bad price was not refused: " + JSON.stringify(p));
p = await patch({ retentionDays: 30 });
if (p.status !== 403) bad.push("G11 setting retention without the permission: " + JSON.stringify(p));
p = await putPrices(withRef, USER);
if (p.status !== 403) bad.push("G11 a non-admin saved the price table: " + p.status);

// G12. The price table route: read and saved whole, unmasked, admins only, with a strong etag.
const PRICES = "/admin/usage/prices";
const put = (body, etag, headers = ADMIN) => fetch(`${process.env.BASE}${PRICES}`, { method: "PUT", headers: { ...headers, ...(etag === undefined ? {} : { "if-match": etag }) }, body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
if ((await get(PRICES, USER)).status !== 403) bad.push("G12 a non-admin read the price table");
let read = await get(PRICES);
if (read.status !== 200 || !Array.isArray(read.body.prices) || !/^"[0-9a-f]{32}"$/.test(read.body.etag)) bad.push("G12 the price table read: " + JSON.stringify(read.body).slice(0, 300));
const citation = "https://platform.openai.com/docs/models/gpt-4o-2024-08-06";
const table = [{ model: "stub/m1", input: 2, output: 8, source: citation, asOf: "2026-12-03" }, { model: "openai-compatible/stub-embed", input: 0.02, output: 0, source: "contract ref 2026-A", asOf: "2026-12-03", referencePrice: true }];
if ((await put({ prices: table }, read.body.etag, USER)).status !== 403) bad.push("G12 a non-admin saved the price table");
if ((await put({ prices: table })).status !== 428) bad.push("G12 a save with no If-Match was not 428");
if ((await put({ prices: table }, "*")).status !== 428) bad.push("G12 a save with If-Match * was not 428");
if ((await put({ prices: table }, `W/${read.body.etag}`)).status !== 428) bad.push("G12 a save with a weak etag was not 428");
const saved = await put({ prices: table }, read.body.etag);
if (saved.status !== 200 || saved.body.added === undefined) bad.push("G12 a save: " + JSON.stringify(saved));
read = await get(PRICES);
if (read.body.prices?.[0]?.source !== citation) bad.push("G12 the source is not shown as written: " + JSON.stringify(read.body.prices?.[0]));
// The masked config no longer carries the table, so a whole-section round trip can't write masked text back.
const masked = await get("/admin/config");
if (masked.body.config?.usage && "prices" in masked.body.config.usage) bad.push("G12 the masked config still carries usage.prices");
const roundTrip = await fetch(`${process.env.BASE}/admin/config/usage?`, { method: "PATCH", headers: ADMIN, body: JSON.stringify(masked.body.config?.usage ?? {}) });
if (roundTrip.status !== 200) bad.push("G12 the usage section round trip: " + roundTrip.status);
const afterTrip = await get(PRICES);
if (JSON.stringify(afterTrip.body.prices) !== JSON.stringify(table)) bad.push("G12 the round trip changed the price table: " + JSON.stringify(afterTrip.body.prices));
// Two editors: both read, the first saves, the second is 412, and nothing the first saved is lost.
const first = await get(PRICES);
const second = await get(PRICES);
const editA = await put({ prices: [...table, { model: "stub/m2", input: 1, output: 1, source: "editor A", asOf: "2026-12-04" }] }, first.body.etag);
const editB = await put({ prices: [table[0]] }, second.body.etag);
if (editA.status !== 200 || editB.status !== 412) bad.push(`G12 two editors: A ${editA.status}, B ${editB.status}`);
const afterTwo = await get(PRICES);
if (afterTwo.body.prices?.length !== 3 || !afterTwo.body.prices.some((p) => p.source === "editor A")) bad.push("G12 the second editor lost the first one's save: " + JSON.stringify(afterTwo.body.prices));
// A credential in a source is refused at the route too, with the reason, and nothing is saved.
for (const source of ["https://user:pass@example.com/pricing", "https://example.com/pricing?access_token=abc", "contract AKIAIOSFODNN7EXAMPLE"]) {
  const r = await put({ prices: [{ ...table[0], source }] }, afterTwo.body.etag);
  if (r.status !== 422 || !JSON.stringify(r.body).includes("a price source is a citation; remove the credential")) bad.push(`G12 a credential source was not refused (${source}): ${JSON.stringify(r)}`);
}
if ((await get(PRICES)).body.etag !== afterTwo.body.etag) bad.push("G12 a refused save changed the table");
// Audited with counts: editor A added one model.
const auditLines = fs.readFileSync(`${root}/mindstone/admin/audit.jsonl`, "utf8").trim().split("\n").map((line) => JSON.parse(line)).filter((e) => e.action === "usage_prices_saved");
const lastSave = auditLines[auditLines.length - 1];
if (!lastSave || lastSave.added !== 1 || lastSave.changed !== 0 || lastSave.removed !== 0 || lastSave.userId !== "smoke-admin") bad.push("G12 the save's audit entry: " + JSON.stringify(lastSave));
// A source stored before the check (here written into the config directly) that holds a credential:
// shown hidden, never sent; other settings still save; a save of the table as shown replaces it.
const configFile = `${root}/mindstone/config.json`;
const onDisk = JSON.parse(fs.readFileSync(configFile, "utf8"));
onDisk.usage = { ...(onDisk.usage ?? {}), prices: [{ model: "stub/m1", input: 1, output: 1, source: "https://bob:hunter2pass@prices.example.com/sheet", asOf: "2026-12-01" }] };
fs.writeFileSync(configFile, JSON.stringify(onDisk, null, 2));
const seeded = await get(PRICES);
if (JSON.stringify(seeded.body).includes("hunter2pass") || seeded.body.prices?.[0]?.source !== "[hidden: this source held a credential; replace it with a citation]") bad.push("G12 a stored credential was shown: " + JSON.stringify(seeded.body).slice(0, 200));
// A real change, so whole-config validation runs: it must pass (the change is then refused for the
// advanced permission, 403, which comes after validation), never 422 over the stored source.
// The models route (any role) hides it too: hidden for an admin, no source at all for a user.
const modelsAdmin = await get("/admin/usage/models");
const modelsUser = await get("/admin/usage/models", USER);
const m1Admin = modelsAdmin.body.models?.find((m) => m.model === "stub/m1");
if (JSON.stringify(modelsAdmin.body).includes("hunter2pass") || m1Admin?.price?.source !== "[hidden: this source held a credential; replace it with a citation]") bad.push("G12 the models route showed a stored credential to an admin: " + JSON.stringify(m1Admin));
if (JSON.stringify(modelsUser.body).includes("hunter2pass") || JSON.stringify(modelsUser.body).includes('"source"')) bad.push("G12 the models route showed a price source to a non-admin: " + JSON.stringify(modelsUser.body).slice(0, 300));
const otherSave = await patch({ retentionDays: 36500 });
if (otherSave.status !== 403) bad.push("G12 a stored credential source blocked a config save (expected the permission's 403, not validation): " + JSON.stringify(otherSave));
const resaved = await put({ prices: seeded.body.prices }, seeded.body.etag);
if (resaved.status !== 200 || fs.readFileSync(configFile, "utf8").includes("hunter2pass")) bad.push("G12 saving the table as shown did not replace the stored credential: " + JSON.stringify(resaved));
const afterSeed = await get(PRICES);

// PATCH config/usage with prices is refused, pointing to the route (it would meet the masked copy);
// the rest of the usage section (retention) still patches as before, which G11 checks.
const legacy = await patch({ prices: table });
if (legacy.status !== 400 || !String(legacy.body.error).includes("PUT /admin/usage/prices")) bad.push("G12 PATCH config/usage with prices: " + JSON.stringify(legacy));
if ((await get(PRICES)).body.etag !== afterSeed.body.etag) bad.push("G12 the refused PATCH changed the table");

// G13. The report as Word and PDF.
// A docx's headed tables, in order: the Heading1 before each table is its title (a reader apart from the writer).
const wText = (frag) => [...frag.matchAll(/<w:t[^>]*>([^<]*)<\/w:t>/g)].map((m) => m[1]).join("").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&amp;/g, "&");
const docxTables = (xml) => {
  const out = [];
  let title = null;
  for (const m of xml.matchAll(/<w:p><w:pPr><w:pStyle w:val="Heading1"\/><\/w:pPr>([\s\S]*?)<\/w:p>|<w:tbl>([\s\S]*?)<\/w:tbl>/g)) {
    if (m[1] !== undefined) title = wText(m[1]);
    else out.push({ title, rows: [...m[2].matchAll(/<w:tr>([\s\S]*?)<\/w:tr>/g)].map((r) => [...r[1].matchAll(/<w:tc>([\s\S]*?)<\/w:tc>/g)].map((c) => wText(c[1]))) });
  }
  return out;
};
const figure = (text) => Number(String(text).replace(/,/g, ""));
const callsSum = (table) => table.rows.slice(1).reduce((sum, row) => sum + figure(row[1]), 0);
const modelCalls = (xml) => figure(/Model calls: ([\d,]+)/.exec(wText(xml))?.[1] ?? "NaN");
const getBin = async (path, headers = ADMIN) => { const res = await fetch(`${process.env.BASE}${path}`, { headers }); return { status: res.status, buf: Buffer.from(await res.arrayBuffer()), headers: res.headers }; };
const storedSource = (await get(PRICES)).body.prices?.find((p) => p.model === "stub/m1")?.source;
const adminDocx = await getBin("/admin/usage/export.docx?groupBy=user");
let adminXml = "";
try { adminXml = unzipEntries(adminDocx.buf).get("word/document.xml") ?? ""; } catch (error) { bad.push("G13 the admin docx zip: " + error.message); }
if (adminDocx.status !== 200 || adminDocx.headers.get("content-type") !== "application/vnd.openxmlformats-officedocument.wordprocessingml.document" || !/attachment; filename="usage-report-by-user\.docx"/.test(adminDocx.headers.get("content-disposition") ?? "")) bad.push(`G13 the admin docx response: ${adminDocx.status} ${adminDocx.headers.get("content-type")}`);
if (!adminXml.includes("Usage and cost report") || !adminXml.includes("Everyone&apos;s usage") && !adminXml.includes("Everyone's usage") || !adminXml.includes("smoke-user") || !adminXml.includes("smoke-admin") || !adminXml.includes("Prices used") || !storedSource || !adminXml.includes(storedSource.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;"))) bad.push(`G13 the admin docx text (source ${storedSource}): ${adminXml.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").slice(0, 600)}`);
if (adminXml.includes(P)) bad.push("G13 message text in the admin docx");
const ownDocx = await getBin("/admin/usage/export.docx?groupBy=conversation", USER);
let ownXml = "";
try { ownXml = unzipEntries(ownDocx.buf).get("word/document.xml") ?? ""; } catch (error) { bad.push("G13 the non-admin docx zip: " + error.message); }
if (ownDocx.status !== 200 || !ownXml.includes("Your own usage") || ownXml.includes("smoke-admin") || ownXml.includes("u-chat") || (storedSource && ownXml.includes(storedSource)) || ownXml.includes(">Source<")) bad.push("G13 the non-admin docx: " + ownXml.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").slice(0, 600));
const adminPdf = await getBin("/admin/usage/export.pdf?groupBy=user");
const ap = pdfCheck(adminPdf.buf);
if (adminPdf.status !== 200 || adminPdf.headers.get("content-type") !== "application/pdf" || ap.problems.length || !ap.shown.includes("Usage and cost report") || !ap.shown.includes("smoke-user") || !ap.shown.includes("smoke-admin")) bad.push(`G13 the admin PDF: ${adminPdf.status} ${ap.problems.join(", ")} ${ap.shown.slice(0, 300)}`);
const ownPdf = pdfCheck((await getBin("/admin/usage/export.pdf?groupBy=day", USER)).buf);
if (ownPdf.problems.length || !ownPdf.shown.includes("Your own usage") || ownPdf.shown.includes("smoke-admin") || ownPdf.shown.includes("u-chat") || (storedSource && ownPdf.shown.includes(storedSource))) bad.push("G13 the non-admin PDF: " + ownPdf.problems.join(", ") + " " + ownPdf.shown.slice(0, 400));
for (const view of ["day", "week", "month", "agent", "model", "purpose", "conversation"]) {
  const r = await getBin(`/admin/usage/export.pdf?groupBy=${view}`);
  if (r.status !== 200 || pdfCheck(r.buf).problems.length || Number(r.headers.get("x-mindstone-usage-rows")) < 1) bad.push(`G13 groupBy=${view}: ${r.status} rows ${r.headers.get("x-mindstone-usage-rows")}`);
}
// A non-admin's figures are their own: the totals and every table's calls add up to their rows.
for (const view of ["conversation", "week"]) {
  const ownBefore = rowsWhere("user_id = ?", "smoke-user").length;
  const r = await getBin(`/admin/usage/export.docx?groupBy=${view}`, USER);
  const ownAfter = rowsWhere("user_id = ?", "smoke-user").length;
  if (ownBefore !== ownAfter) bad.push(`G13 control: the non-admin's rows changed during the ${view} report (${ownBefore} to ${ownAfter})`);
  const ownCount = ownBefore;
  let xml = "";
  try { xml = unzipEntries(r.buf).get("word/document.xml") ?? ""; } catch (error) { bad.push(`G13 the non-admin ${view} docx zip: ${error.message}`); }
  const tables = docxTables(xml);
  if (modelCalls(xml) !== ownCount) bad.push(`G13 a non-admin's ${view} report's Model calls: ${modelCalls(xml)}, not their ${ownCount}`);
  const want = view === "week" ? ["By week (Monday to Sunday, UTC)", "By model", "By task", "Prices used (USD per million tokens)"] : ["Chats, most expensive first", "By model", "By task", "Prices used (USD per million tokens)"];
  for (const title of want) {
    const table = tables.find((t) => t.title === title);
    if (!table || callsSum(table) !== ownCount) bad.push(`G13 a non-admin's ${view} report, "${title}": calls ${table ? callsSum(table) : "missing"}, not their ${ownCount}`);
  }
}
// An admin's report has every table, and the rows header counts the rows written.
{
  const xmlTables = docxTables(adminXml);
  const titles = xmlTables.map((t) => t.title);
  for (const title of ["By user", "By model", "By task", "The 10 most expensive chats", "Prices used (USD per million tokens)"]) if (!titles.includes(title)) bad.push(`G13 the admin report has no "${title}" table: ${JSON.stringify(titles)}`);
  const written = xmlTables.reduce((sum, t) => sum + t.rows.length - 1, 0);
  if (adminDocx.headers.get("x-mindstone-usage-rows") !== String(written)) bad.push(`G13 x-mindstone-usage-rows ${adminDocx.headers.get("x-mindstone-usage-rows")}, but ${written} rows written`);
  const allBefore = rowsWhere("1 = 1").length;
  const again = await getBin("/admin/usage/export.docx?groupBy=user");
  const allAfter = rowsWhere("1 = 1").length;
  let againXml = "";
  try { againXml = unzipEntries(again.buf).get("word/document.xml") ?? ""; } catch (error) { bad.push("G13 the admin docx zip (again): " + error.message); }
  const shownCalls = modelCalls(againXml);
  if (!(shownCalls >= allBefore && shownCalls <= allAfter)) bad.push(`G13 the admin report's Model calls: ${shownCalls}, not between ${allBefore} and ${allAfter}`);
  if (adminDocx.headers.get("x-mindstone-usage-truncated") !== null) bad.push("G13 a report under 500 rows said it was cut short");
}
if ((await get("/admin/usage/export.docx?groupBy=team")).status !== 400) bad.push("G13 a bad grouping was not refused");
if ((await get("/admin/usage/export.pdf?user=smoke-admin", USER)).status !== 403) bad.push("G13 a non-admin's report of another user was not refused");
const emptyRange = pdfCheck((await getBin("/admin/usage/export.pdf?from=2001-01-01&to=2001-01-02")).buf);
if (emptyRange.problems.length || !emptyRange.shown.includes("Nothing in this range.") || !emptyRange.shown.includes("2001-01-01 to 2001-01-02")) bad.push("G13 an empty range: " + emptyRange.shown.slice(0, 300));
// Past 500 rows a table is cut short: the header says so and the document says what to do.
{
  const { UsageLedger } = await import(`${process.cwd()}/packages/mindstone-core/dist/index.js`);
  const seeder = new UsageLedger(dbPath);
  for (let i = 0; i < 501; i += 1) seeder.append({ at: "2026-12-04T10:00:00.000Z", provider: "stub", model: "m1", purpose: "chat_reply", userId: "smoke-seed", agentId: `seed-agent-${i}`, inputTokens: 1, outputTokens: 1, cachedTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0, estimated: false, toolNames: [] });
  seeder.close();
  const cut = await getBin("/admin/usage/export.docx?groupBy=agent");
  let xml = "";
  try { xml = unzipEntries(cut.buf).get("word/document.xml") ?? ""; } catch (error) { bad.push("G13 the cut-short docx zip: " + error.message); }
  const agents = docxTables(xml).find((t) => t.title === "By agent");
  if (cut.headers.get("x-mindstone-usage-truncated") !== "true" || agents?.rows.length !== 501 || !wText(xml).includes("Only the first 500 rows are shown: narrow the dates or filters for the rest.")) bad.push(`G13 a cut-short report: truncated ${cut.headers.get("x-mindstone-usage-truncated")}, ${agents ? agents.rows.length - 1 : "no"} agent rows`);
}
const exported = fs.readFileSync(`${root}/mindstone/admin/audit.jsonl`, "utf8").trim().split("\n").map((line) => JSON.parse(line)).filter((e) => e.action === "usage_exported");
if (!exported.some((e) => e.format === "docx" && e.scope === "all" && e.groupBy === "user") || !exported.some((e) => e.format === "pdf" && e.scope === "own")) bad.push("G13 the document exports' audit entries: " + JSON.stringify(exported.slice(-3)));

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log(`gateway ok (${totalCalls} calls in the ledger)`);
JS

echo "Usage ledger smoke test passed."
