#!/usr/bin/env bash
# Proposal block classification cost (#416 review: a denial-of-service fix). Every budget is a ratio against
# the code before #416 (origin/main c48b77ed, extracted from git and run in the same process, case by case,
# so a loaded machine slows both alike), or a fixed bound in milliseconds where the old code did no parsing.
#   - the review's cases, streamed in 7-character pushes: within 2x of c48b77ed's time
#   - the reviewer's seven shapes (nested sub-list proposals, deep quotes and brackets with blocks after,
#     100,000 `>` with no proposal, a 300-deep nested list): no push over 5 ms, no read of the stored reply
#     over 50 ms, and a streamed total within 2x of c48b77ed's
#   - 2,000-line worst cases and a seeded generator of adversarial nestings (quotes, lists, brackets,
#     indents and fences, with proposal blocks among them): the same bounds
# The fixed bounds are multiplied by this machine's speed against the reference machine (a timed parse),
# capped at 2, so a slow machine gets a little more time and a regression can't hide behind the scale.
# Units only, on the sources (npx tsx); no gateway, no model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BASE_REF="${PERF_BASE_REF:-c48b77ed}"
BASE="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-proposal-perf-base.XXXXXX")"
trap 'rm -rf "${BASE}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Persona proposal block cost smoke test (#416) =="
git archive "${BASE_REF}" package.json tsconfig.base.json packages/mindstone-core/package.json packages/mindstone-core/tsconfig.json packages/mindstone-core/src | tar -x -C "${BASE}" || { echo "FAIL: can't extract ${BASE_REF} to compare against"; exit 1; }
ln -s "${PROJECT_ROOT}/node_modules" "${BASE}/node_modules"
export PERF_BASE_CORE="${BASE}/packages/mindstone-core/src/index.ts"
export PERF_BASE_REF="${BASE_REF}"

npx tsx <<'TS'
import * as core from "./packages/mindstone-core/src/index.ts";
import { parse, postprocess, preprocess } from "micromark";
const loaded = await import(process.env.PERF_BASE_CORE!);
const base: typeof core = (loaded.ReplyStreamFilter ? loaded : loaded.default) as typeof core;
if (!base?.ReplyStreamFilter) throw new Error(`${process.env.PERF_BASE_REF}'s core didn't load`);

const failures: string[] = [];
function check(name: string, test: () => void): void {
  try {
    test();
    console.log(`PASS ${name}`);
  } catch (error) {
    failures.push(name);
    console.log(`FAIL ${name}: ${error instanceof Error ? error.message.split("\n")[0] : String(error)}`);
  }
}

// The reference machine's calibration parse took 71 ms; slower machines get up to twice the fixed bounds.
function calibration(): number {
  const doc = Array.from({ length: 2000 }, (_, index) => `Line ${index} with *some* words, a [link](x) and \`code\`.`).join("\n");
  const times: number[] = [];
  for (let run = 0; run < 7; run += 1) {
    const start = performance.now();
    postprocess(parse().document().write(preprocess()(doc, undefined, true)));
    times.push(performance.now() - start);
  }
  return times.sort((a, b) => a - b)[3]!;
}
const scale = Math.min(2, Math.max(1, calibration() / 71));
const PUSH_MS = 5 * scale;
const READ_MS = 50 * scale;
console.log(`machine scale ${scale.toFixed(2)} (fixed bounds: a push ${PUSH_MS.toFixed(1)} ms, a read ${READ_MS.toFixed(1)} ms); compared against ${process.env.PERF_BASE_REF}`);

type Core = typeof core;
/** The best of three runs (a stray pause on a busy machine isn't the code's cost). */
function stream(lib: Core, text: string): { total: number; slowest: number } {
  let best = { total: Infinity, slowest: Infinity };
  for (let run = 0; run < 3; run += 1) {
    const filter = new lib.ReplyStreamFilter();
    let slowest = 0;
    const start = performance.now();
    for (let at = 0; at < text.length; at += 7) {
      const pushed = performance.now();
      filter.push(text.slice(at, at + 7));
      slowest = Math.max(slowest, performance.now() - pushed);
    }
    filter.segmentBreak();
    best = { total: Math.min(best.total, performance.now() - start), slowest: Math.min(best.slowest, slowest) };
  }
  return best;
}
function read(lib: Core, text: string): number {
  let best = Infinity;
  for (let run = 0; run < 2; run += 1) {
    const start = performance.now();
    lib.extractActionProposals(text);
    best = Math.min(best, performance.now() - start);
  }
  return best;
}
const ms = (value: number) => `${value.toFixed(1)} ms`;

/**
 * A streamed case: its total within 2x of the old code's (and 20 ms, for cases too short to time), no push
 * over the fixed bound (or 3x the old code's slowest push, if that is higher), and the stored reply read
 * within the fixed bound.
 */
function bounded(name: string, text: string, options: { streamed?: boolean } = {}): void {
  check(name, () => {
    const now = options.streamed === false ? undefined : stream(core, text);
    const then = options.streamed === false ? undefined : stream(base, text);
    const readNow = read(core, text);
    const parts = [`stored reply read ${ms(readNow)}`];
    if (now && then) parts.unshift(`stream ${ms(now.total)} (c48b77ed ${ms(then.total)}), slowest push ${ms(now.slowest)} (c48b77ed ${ms(then.slowest)})`);
    console.log(`  ${name}: ${parts.join(", ")}`);
    if (now && then && now.total > Math.max(2 * then.total, 20)) throw new Error(`the stream took ${ms(now.total)}, over 2x c48b77ed's ${ms(then.total)}`);
    if (now && then && now.slowest > Math.max(PUSH_MS, 3 * then.slowest)) throw new Error(`a push took ${ms(now.slowest)}, over ${ms(Math.max(PUSH_MS, 3 * then.slowest))}`);
    if (readNow > READ_MS) throw new Error(`the read took ${ms(readNow)}, over ${ms(READ_MS)}`);
  });
}

const B = "```";
const MEMORY = JSON.stringify({ path: "a.md", content: "b" });
const PERSONA = JSON.stringify({ id: "wren", name: "Wren", voice: "Plain." });
const mentionLines = (count: number) => Array.from({ length: count }, (_, index) => `Mention ${index}: ${B}mindstone-memory-proposal {"x":${index}} like that.`);
const plainLines = (count: number) => Array.from({ length: count }, (_, index) => `Line ${index} of a long answer with some words in it.`);
const subBlocks = (count: number) => Array.from({ length: count }, (_, index) => `  - s${index}: ${B}mindstone-memory-proposal\n    ${MEMORY}\n    ${B}`).join("\n");
const lazyBlocks = (count: number) => Array.from({ length: count }, (_, index) => `Save ${index}: ${B}mindstone-memory-proposal\n${MEMORY}\n${B}`).join("\n");
const continuation = (count: number) => Array.from({ length: count }, (_, index) => ` c${index}`).join("\n");

// The review's cases.
bounded("300 lines with a same-line mention each", `${mentionLines(300).join("\n")}\n`);
bounded("200 mentions", mentionLines(200).join("\n"));
bounded("300 prose mentions", `${Array.from({ length: 300 }, (_, index) => `Point ${index}: the ${B}mindstone-memory-proposal fence saves a memory, see the docs.`).join("\n")}\n`);
bounded("1,000 plain lines", plainLines(1000).join("\n"));
check("1,000 mention lines read once", () => {
  const time = read(core, mentionLines(1000).join("\n"));
  console.log(`  1,000 mentions read: ${ms(time)}`);
  if (time > READ_MS) throw new Error(`${ms(time)}, over ${ms(READ_MS)}`);
});

// The reviewer's seven shapes (#421 review of f88dfed6).
bounded("4 next-line blocks in sub-bullets, then 2,000 short sub-bullets", `- top\n${subBlocks(4)}\n${Array.from({ length: 2000 }, (_, index) => `  - m${index}`).join("\n")}\n`);
bounded("4 next-line blocks in sub-bullets, then 250 sub-bullets", `- top\n${subBlocks(4)}\n${Array.from({ length: 250 }, (_, index) => `  - more ${index} words words words`).join("\n")}\n`);
bounded("6,000 > then 4 next-line blocks on lazy lines", `${">".repeat(6000)} x\n${lazyBlocks(4)}\n${continuation(200)}\n`);
bounded("6,000 [ in a list item then 4 blocks", `- t\n  ${"[".repeat(6000)}\n${subBlocks(4)}\n${continuation(200)}\n`);
for (const count of [25_000, 50_000, 100_000]) bounded(`${count.toLocaleString("en-US")} > with no proposal, read once`, `${">".repeat(count)} x`, { streamed: false });
bounded("16 blocks in a sub-list, then 3,000 sub-bullets, read once", `- top\n${subBlocks(16)}\n${Array.from({ length: 3000 }, (_, index) => `  - sub ${index} words words`).join("\n")}`, { streamed: false });
bounded("a 300-deep nested list with no proposal, read once", Array.from({ length: 300 }, (_, index) => `${" ".repeat(index * 2)}- x`).join("\n"), { streamed: false });

// 2,000-line worst cases.
bounded("2,000 lines: a list", Array.from({ length: 2000 }, (_, index) => `- item ${index} with a few words`).join("\n"));
bounded("2,000 lines: a quote", Array.from({ length: 2000 }, (_, index) => `> quoted line ${index} with words`).join("\n"));
bounded("2,000 lines: a code block", `Here:\n\n${B}ts\n${Array.from({ length: 2000 }, (_, index) => `const x${index} = ${index}; // padding`).join("\n")}\n${B}\n\nDone.`);
bounded("2,000 lines: a list of next-line blocks", Array.from({ length: 2000 }, (_, index) => (index % 10 === 0 ? `- Save ${index}: ${B}mindstone-memory-proposal\n  {"path":"a${index}.md","content":"b"}\n  ${B}` : `- item ${index}`)).join("\n"));
bounded("2,000 lines: a paragraph of same-line blocks", Array.from({ length: 2000 }, (_, index) => `Note ${index}: ${B}mindstone-persona-proposal ${PERSONA}`).join("\n"));
bounded("2,000 lines: plain prose", plainLines(2000).join("\n"));

// Adversarial nestings (seeded): deep quotes and lists, long bracket and indent runs, fences, and blocks among them.
let seed = 416;
const random = () => {
  seed |= 0;
  seed = (seed + 0x6d2b79f5) | 0;
  let value = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  value = (value + Math.imul(value ^ (value >>> 7), 61 | value)) ^ value;
  return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
};
const between = (low: number, high: number) => low + Math.floor(random() * (high - low));
const nestings = [
  () => `${">".repeat(between(10, 4000))} deep`,
  () => Array.from({ length: between(20, 400) }, (_, index) => `${" ".repeat(index * 2)}- x`).join("\n"),
  () => `${"[".repeat(between(100, 3000))}x${"]".repeat(between(0, 50))}`,
  () => Array.from({ length: between(10, 300) }, (_, index) => `${">".repeat(1 + (index % 40))} q`).join("\n"),
  () => `- top\n${Array.from({ length: between(50, 1500) }, (_, index) => `  - sub ${index}`).join("\n")}`,
  () => `${" ".repeat(between(4, 200))}indented`,
  () => `${B}\n${Array.from({ length: between(10, 500) }, (_, index) => `code ${index}`).join("\n")}\n${B}`,
  () => `${"*a ".repeat(between(100, 2000))}b`,
  () => `Here ${B}mindstone-memory-proposal\n${MEMORY}\n${B}`,
  () => `- s: ${B}mindstone-persona-proposal ${PERSONA}`,
  () => `> lazy\n${lazyBlocks(between(1, 6))}`,
];
check("adversarial nestings: 40 seeded replies, no push over the bound, no read over the bound", () => {
  let slowestPush = 0;
  let slowestRead = 0;
  let worstPush = "";
  let worstRead = "";
  for (let reply = 0; reply < 40; reply += 1) {
    const text = Array.from({ length: between(3, 12) }, () => nestings[between(0, nestings.length)]!()).join(random() < 0.5 ? "\n" : "\n\n");
    // Fixed bounds only: the old code's stream is quadratic on these, and timing it would take hours.
    const now = stream(core, text);
    const time = read(core, text);
    const pushBound = PUSH_MS;
    if (process.env.PERF_DUMP === String(reply)) console.log(JSON.stringify(text));
    if (now.slowest > pushBound && now.slowest - pushBound > slowestPush) {
      slowestPush = now.slowest - pushBound;
      worstPush = `reply ${reply} (${text.length} characters): a push took ${ms(now.slowest)}, over ${ms(pushBound)}`;
    }
    if (time > READ_MS && time - READ_MS > slowestRead) {
      slowestRead = time - READ_MS;
      worstRead = `reply ${reply} (${text.length} characters): the read took ${ms(time)}, over ${ms(READ_MS)}`;
    }
  }
  // Both, so a slow read isn't hidden behind a slow push.
  if (worstPush || worstRead) throw new Error([worstPush, worstRead].filter(Boolean).join("; "));
});

if (failures.length) {
  console.log(`Persona proposal block cost smoke failed: ${failures.length} check(s): ${failures.join("; ")}`);
  process.exit(1);
}
console.log("Persona proposal block cost smoke passed.");
TS
