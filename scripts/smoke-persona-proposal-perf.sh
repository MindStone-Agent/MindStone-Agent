#!/usr/bin/env bash
# Proposal block classification cost (#416 review: a denial-of-service fix; PM rulings, round 6). CPU time
# (process.threadCpuUsage), so a loaded machine doesn't count; every bound is set from the design's worst case.
#   - The review's cases, streamed in 7-character pushes: the stream's total within 2x of the code before #416
#     (origin/main c48b77ed, extracted from git and run in the same process).
#   - The reviewer's shapes (nested sub-list proposals, deep quotes and brackets with blocks after, `> > >`
#     quotes 30 and 32 deep, 100,000 `>` with no proposal, a 300-deep list, three 6 K sub-lists of blocks),
#     2,000-line cases and a seeded generator of adversarial nestings: no push over 15 ms and no stored read
#     over 150 ms of CPU (the confirmed worst cases are about 12 ms and 120 ms), each times this machine's
#     speed against the reference machine (a timed parse, capped at 2).
#   - Scaling: doubling the input at most 2.5 times the stored read's CPU, the slowest push, and the
#     characters the stream parses, so a regression to superlinear fails by name while still under the bound.
#   - Every regular expression on the streaming path, found in the source, on adversarial input
#     (scripts/persona-proposal-regex-cost.mts): under 5 ms at 16 K characters, and linear.
#   - The characters parsed over a whole reply, stored and streamed, up to 1 MB of the dense shape: a small
#     multiple of its length, and linear.
# PERF_ONLY=<regex> runs only the checks whose names match. Units only, on the sources (npx tsx); no gateway, no model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BASE_REF="${PERF_BASE_REF:-c48b77ed}"
BASE="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-proposal-perf-base.XXXXXX")"
trap 'rm -rf "${BASE}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Persona proposal block cost smoke test (#416) =="
git archive "${BASE_REF}" package.json tsconfig.base.json packages/mindstone-core/package.json packages/mindstone-core/tsconfig.json packages/mindstone-core/src | tar -x -C "${BASE}" || { echo "FAIL: can't extract ${BASE_REF} to compare against"; exit 1; }
# No node_modules for the baseline: its core imports only Node's own modules (never a link to ours).
export PERF_BASE_CORE="${BASE}/packages/mindstone-core/src/index.ts"
export PERF_BASE_REF="${BASE_REF}"

npx tsx <<'TS'
import * as core from "./packages/mindstone-core/src/index.ts";
import { parse, postprocess, preprocess } from "micromark";
const loaded = await import(process.env.PERF_BASE_CORE!);
const base: typeof core = (loaded.ReplyStreamFilter ? loaded : loaded.default) as typeof core;
if (!base?.ReplyStreamFilter) throw new Error(`${process.env.PERF_BASE_REF}'s core didn't load`);
const blocks: any = await import("./packages/mindstone-core/src/channels/proposal-blocks.ts");

const failures: string[] = [];
function check(name: string, test: () => void): void {
  if (process.env.PERF_ONLY && !new RegExp(process.env.PERF_ONLY).test(name)) return;
  try {
    test();
    console.log(`PASS ${name}`);
  } catch (error) {
    failures.push(name);
    console.log(`FAIL ${name}: ${error instanceof Error ? error.message.split("\n")[0] : String(error)}`);
  }
}

const cpu = () => {
  const usage = process.threadCpuUsage();
  return (usage.user + usage.system) / 1000;
};
// The reference machine's calibration parse took 71 ms of CPU; slower machines get up to twice the fixed bounds.
// CPU time, as every timing here (#416 review: wall clock read 1.14 at load 30, loosening every bound).
function calibration(): number {
  const doc = Array.from({ length: 2000 }, (_, index) => `Line ${index} with *some* words, a [link](x) and \`code\`.`).join("\n");
  const times: number[] = [];
  for (let run = 0; run < 7; run += 1) {
    const start = cpu();
    postprocess(parse().document().write(preprocess()(doc, undefined, true)));
    times.push(cpu() - start);
  }
  return times.sort((a, b) => a - b)[3]!;
}
const scale = Math.min(2, Math.max(1, calibration() / 71));
// PM ruling: a push 15 ms of CPU, a stored read 150 ms (the confirmed worst cases, 12 ms and about 120 ms, with headroom).
const PUSH_MS = 15 * scale;
const READ_MS = 150 * scale;
console.log(`machine scale ${scale.toFixed(2)} (fixed bounds: a push ${PUSH_MS.toFixed(1)} ms, a read ${READ_MS.toFixed(1)} ms); compared against ${process.env.PERF_BASE_REF}`);

type Core = typeof core;
/** The best of three runs (a stray pause on a busy machine isn't the code's cost). */
function stream(lib: Core, text: string): { total: number; slowest: number } {
  let best = { total: Infinity, slowest: Infinity };
  for (let run = 0; run < 3; run += 1) {
    const filter = new lib.ReplyStreamFilter();
    let slowest = 0;
    const start = cpu();
    for (let at = 0; at < text.length; at += 7) {
      const pushed = cpu();
      filter.push(text.slice(at, at + 7));
      slowest = Math.max(slowest, cpu() - pushed);
    }
    filter.segmentBreak();
    best = { total: Math.min(best.total, cpu() - start), slowest: Math.min(best.slowest, slowest) };
  }
  return best;
}
function read(lib: Core, text: string): number {
  let best = Infinity;
  for (let run = 0; run < 2; run += 1) {
    const start = cpu();
    lib.extractActionProposals(text);
    best = Math.min(best, cpu() - start);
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
// The deep-nesting guard itself (#421 review of 3dfbc77a, S1-1): `> > >` quotes, which the old guard took 2^depth on.
bounded("a 30-deep quote written with spaces (> > > ...), no proposal, streamed", `Quote:\n\n${"> ".repeat(30)}deep\n\nThanks.`);
bounded("a 32-deep quote written with spaces (> > > ...), no proposal, streamed", `Quote:\n\n${"> ".repeat(32)}deep\n\nThanks.`);
// A run of openers on one line, then words (#416 review round 8: `(?:opener)+$` was quadratic on it): under
// OPEN_LINE_LIMIT the line is read as it arrives, past it held whole until it ends (PM ruling).
bounded("a 7.9 K line of openers, then words, streamed (under the open-line limit)", `Intro.\n\nHere ${"```mindstone-memory-proposal".repeat(270)} ${"word ".repeat(40)}\n\nDone.`);
bounded("a 30 K line of openers, then words, streamed (past the open-line limit)", `Intro.\n\nHere ${"```mindstone-memory-proposal".repeat(1000)} ${"word ".repeat(40)}\n\nDone.`);
check("stripping trailing openers is linear: a run of openers then a word, 32 K then 64 K characters, and a run of openers alone", () => {
  for (const [name, make] of [
    ["openers then a word", (size: number) => `Here ${"```mindstone-memory-proposal".repeat(Math.round(size / 28))} word`],
    ["openers alone", (size: number) => `Here ${"```mindstone-memory-proposal ".repeat(Math.round(size / 29))}`],
    ["backticks then a word", (size: number) => `Here ${"`".repeat(size)} word mindstone-memory-proposal`],
  ] as const) {
    const time = (text: string) => {
      let best = Infinity;
      for (let run = 0; run < 3; run += 1) {
        const start = cpu();
        blocks.stripTrailingOpeners(text);
        best = Math.min(best, cpu() - start);
      }
      return best;
    };
    const small = time(make(32_000));
    const large = time(make(64_000));
    console.log(`  ${name}: ${ms(small)} -> ${ms(large)}`);
    if (large > 5 * scale) throw new Error(`${name}: ${ms(large)} at 64 K`);
    if (large >= 1 && large / Math.max(small, 0.25) > 2.5) throw new Error(`${name}: doubling took ${(large / Math.max(small, 0.25)).toFixed(2)} times the time`);
  }
});
bounded("50 lines of a 32-deep quote written with spaces, then a block, read", `${Array.from({ length: 50 }, () => `${"> ".repeat(32)}x`).join("\n")}\n\n${B}mindstone-memory-proposal\n${MEMORY}\n${B}`, { streamed: false });
// The reviewer's slowest ordinary-shaped read (h/budget.mts): three sections, each a 6 K sub-list with 4 blocks.
const sections = (size: number) => Array.from({ length: 3 }, (_, section) => {
  let part = `- Section ${section}\n${subBlocks(4)}`;
  for (let item = 0; part.length < size; item += 1) part += `\n  - item ${item} of section ${section} with a few words`;
  return `${part}\nParagraph after section ${section}.\n`;
}).join("\n");
bounded("three 6 K sub-lists with 4 blocks each, read", sections(6_000), { streamed: false });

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
  () => `${"> ".repeat(between(10, 33))}deep`,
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

// Scaling (PM ruling): doubling the input at most 2.5 times the work. Retried once, so one slow sample
// isn't a failure; a superlinear cost fails both times.
function scaling(name: string, make: (size: number) => string, size: number, options: { streamed?: boolean } = {}): void {
  check(`scaling: ${name}, ${size.toLocaleString("en-US")} then ${(2 * size).toLocaleString("en-US")} characters`, () => {
    const sample = () => {
      const small = make(size);
      const large = make(2 * size);
      const counted = () => blocks.PARSE_COUNT?.characters ?? 0;
      const parsed = (text: string) => {
        const before = counted();
        const filter = new core.ReplyStreamFilter();
        for (let at = 0; at < text.length; at += 7) filter.push(text.slice(at, at + 7));
        return counted() - before;
      };
      const out = { read: [read(core, small), read(core, large)], push: [0, 0], parsed: [0, 0] };
      if (options.streamed !== false) {
        out.push = [stream(core, small).slowest, stream(core, large).slowest];
        out.parsed = [parsed(small), parsed(large)];
      }
      return out;
    };
    // Below a floor the ratio is noise: a garbage collection inside one push costs a few milliseconds whatever
    // the input, so the slowest push is compared only from a third of its bound.
    const ratio = (pair: number[], floor: number) => (pair[1]! < floor ? 0 : pair[1]! / Math.max(pair[0]!, floor / 4));
    const worst = (out: ReturnType<typeof sample>) => Math.max(ratio(out.read, 2), ratio(out.push, PUSH_MS / 3), ratio(out.parsed, 4_000));
    let out = sample();
    if (worst(out) > 2.5) out = sample();
    console.log(`  ${name}: read ${ms(out.read[0]!)} -> ${ms(out.read[1]!)}, slowest push ${ms(out.push[0]!)} -> ${ms(out.push[1]!)}, characters parsed streaming ${out.parsed[0]} -> ${out.parsed[1]}`);
    if (worst(out) > 2.5) throw new Error(`doubling the input took ${worst(out).toFixed(2)} times the work`);
  });
}
scaling("a > > > quote line, deeper, then a block", (size) => `${"> ".repeat(Math.round(size / 2))}deep\n\n${B}mindstone-memory-proposal\n${MEMORY}\n${B}\n\nThanks.`, 24);
scaling("lines with a same-line mention", (size) => mentionLines(Math.round(size / 55)).join("\n"), 6_000);
scaling("plain lines", (size) => plainLines(Math.round(size / 50)).join("\n"), 6_000);
scaling("a list", (size) => Array.from({ length: Math.round(size / 30) }, (_, index) => `- item ${index} with a few words`).join("\n"), 6_000);
scaling("a list of next-line blocks", (size) => Array.from({ length: Math.round(size / 25) }, (_, index) => (index % 10 === 0 ? `- Save ${index}: ${B}mindstone-memory-proposal\n  {"path":"a${index}.md","content":"b"}\n  ${B}` : `- item ${index}`)).join("\n"), 6_000);
scaling("4 blocks in sub-bullets, then sub-bullets", (size) => `- top\n${subBlocks(4)}\n${Array.from({ length: Math.round(size / 9) }, (_, index) => `  - m${index}`).join("\n")}\n`, 6_000);
scaling("sub-lists of blocks in sections", (size) => sections(size / 3), 6_000, { streamed: false });

// Every pattern on the streaming path (PM ruling): found in the source, timed on adversarial input.
const { streamingPatterns, measure } = await import("./scripts/persona-proposal-regex-cost.mts");
const found = await streamingPatterns(process.cwd());
check(`every pattern on the streaming path is found and registered (${found.patterns.length} found)`, () => {
  if (found.unregistered.length) throw new Error(`patterns built at load time that no list registers: ${found.unregistered.join(", ")}`);
  if (found.patterns.length < 40) throw new Error(`only ${found.patterns.length} patterns found: the source walk missed some`);
});
for (const pattern of found.patterns) {
  check(`pattern ${pattern.file}:${pattern.line} ${pattern.name}: linear on adversarial input, under ${ms(5 * scale)} at 16 K`, () => {
    let result = measure(pattern.re, 8_000);
    if (!result.exponential && (result.slowest.large > 5 * scale || result.ratio.value > 2.5)) result = measure(pattern.re, 8_000);
    if (result.exponential) throw new Error(`exponential: ${result.exponential}`);
    if (result.slowest.large > 5 * scale) throw new Error(`${result.slowest.input}: ${ms(result.slowest.small)} at 8 K, ${ms(result.slowest.large)} at 16 K`);
    if (result.ratio.value > 2.5) throw new Error(`${result.ratio.input}: doubling the input took ${result.ratio.value.toFixed(2)} times as long`);
  });
}

// The characters parsed over a whole reply (PM ruling): stored and streamed, up to 1 MB of the dense shape that
// drove the fail-safe figures (the long fuzz's generator). A small multiple of its length, and linear.
let denseSeed = 416;
const denseRandom = () => {
  denseSeed |= 0;
  denseSeed = (denseSeed + 0x6d2b79f5) | 0;
  let value = Math.imul(denseSeed ^ (denseSeed >>> 15), 1 | denseSeed);
  value = (value + Math.imul(value ^ (value >>> 7), 61 | value)) ^ value;
  return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
};
const pickDense = <T,>(items: T[]) => items[Math.floor(denseRandom() * items.length)]!;
const words = () => Array.from({ length: 3 + Math.floor(denseRandom() * 14) }, () => pickDense(["the", "plan", "works", "and", "then", "we", "save", "a", "note", "for", "you", "later", "[link](x)", "`code`", "*em*"])).join(" ");
const prose = () => Array.from({ length: 1 + Math.floor(denseRandom() * 6) }, () => `${words().replace(/^./, (char) => char.toUpperCase())}.`).join(pickDense([" ", "\n"]));
const densePieces: Array<() => string> = [
  prose, prose, prose, prose,
  () => Array.from({ length: 2 + Math.floor(denseRandom() * 30) }, (_, index) => `- item ${index} ${words()}`).join("\n"),
  () => Array.from({ length: 2 + Math.floor(denseRandom() * 40) }, () => `> ${words()}`).join("\n"),
  () => `${B}ts\n${Array.from({ length: 2 + Math.floor(denseRandom() * 60) }, (_, index) => `const x${index} = ${index};`).join("\n")}\n${B}`,
  () => `Here: ${B}mindstone-persona-proposal ${PERSONA}`,
  () => `Here: ${B}mindstone-persona-proposal\n${PERSONA}\n${B}`,
  () => `I'll save this: ${B}mindstone-memory-proposal\n${MEMORY}\n${B}`,
  () => `${B}mindstone-memory-proposal\n${MEMORY}\n${B}`,
  () => `${B}markdown\n${B}mindstone-persona-proposal\n${PERSONA}\n${B}\n${B}`,
  () => `- save: ${B}mindstone-memory-proposal\n  ${MEMORY}\n  ${B}`,
  () => `Title ${words()}\n===`,
  () => `Now run:\n${B}bash\nnpm i\n${B}`,
];
// One seeded reply; a size is its prefix (for the bound), or its first 3 K repeated (uniform, for doubling).
let denseReply = "";
while (denseReply.length < 1_100_000) denseReply += (denseReply ? pickDense(["\n\n", "\n\n", "\n"]) : "") + pickDense(densePieces)();
const prefix = (size: number) => denseReply.slice(0, denseReply.lastIndexOf("\n", size));
const chunk = `${prefix(3_000)}\n\n`;
const repeated = (size: number) => chunk.repeat(Math.max(1, Math.round(size / chunk.length)));
const parsedBy = (work: () => void) => {
  const before = blocks.PARSE_COUNT.characters;
  work();
  return blocks.PARSE_COUNT.characters - before;
};
check("the characters parsed over a whole reply are linear in its length: stored up to 1 MB, streamed up to 48 K (beyond the readable part nothing is parsed)", () => {
  const rows: string[] = [];
  let previous: { stored: number; streamed: number } | undefined;
  const parse = (text: string, size: number) => ({
    stored: parsedBy(() => core.extractActionProposals(text)),
    streamed: size <= 48_000 ? parsedBy(() => {
      const filter = new core.ReplyStreamFilter();
      for (let at = 0; at < text.length; at += 7) filter.push(text.slice(at, at + 7));
    }) : 0,
  });
  for (const size of [3_000, 6_000, 12_000, 24_000, 48_000, 131_072, 262_144, 524_288, 1_048_576]) {
    // Uniform content: doubling it at most 2.5 times the parsing.
    const uniform = repeated(size);
    const now = parse(uniform, size);
    if (previous && (now.stored > 2.5 * previous.stored + 2_000 || now.streamed > 2.5 * previous.streamed + 2_000)) throw new Error(`doubling the reply more than 2.5 times the parsing: ${JSON.stringify(previous)} -> ${JSON.stringify(now)} at ${uniform.length}`);
    previous = now;
    const text = prefix(size);
    const stored = parsedBy(() => core.extractActionProposals(text));
    // The stream's other per-push work is linear in the reply's length (outside this check): it is timed to 48 K.
    const streamed = size <= 48_000 ? parsedBy(() => {
      const filter = new core.ReplyStreamFilter();
      for (let at = 0; at < text.length; at += 7) filter.push(text.slice(at, at + 7));
    }) : 0;
    rows.push(`${text.length}: stored ${stored} (${(stored / text.length).toFixed(2)}x), streamed ${size <= 48_000 ? `${streamed} (${(streamed / text.length).toFixed(2)}x)` : "-"}`);
    if (stored > 16 * text.length || streamed > 16 * text.length) throw new Error(`more than 16 times the reply's length parsed: ${rows.at(-1)}`);
  }
  console.log(`  characters parsed: ${rows.join("; ")}`);
});

// A memory proposal as a model may write one: pretty-printed JSON, a step with code on each line (round 9).
const PRETTY_MEMORY = `Saving your setup notes:\n\n${B}mindstone-memory-proposal\n${JSON.stringify({ path: "notes/setup.md", steps: Array.from({ length: 34 }, (_, index) => `Step ${index + 1}: run \`npm run build:${index}\` and check it`) }, null, 2)}\n${B}\n\nNext paragraph one.\n\nNext paragraph two.\n\nDone.`;

// PM ruling (round 8): the characters the stream parses stay within 16 times the reply's length at every push
// size, as the stored path does (#416 review S2-1: short lines inside an open block re-read the whole stretch
// on every line, 133 times the length at 7-character pushes and 459 times at 1).
check("the characters the stream parses are at most 16 times the reply's length, at pushes of 1, 7, 64, 512 and 4,096 characters", () => {
  const shapes: Array<[string, string]> = [
    ["12 blocks of 900 short lines, each closed, then a line", Array.from({ length: 12 }, () => `${B}mindstone-memory-proposal\n${Array.from({ length: 900 }, () => "a").join("\n")}\n${B}\n\nOk.\n\n`).join("")],
    ["one block of 900 short lines", `${B}mindstone-memory-proposal\n${Array.from({ length: 900 }, () => "a").join("\n")}\n${B}\n\nOk.\n\n`],
    ["12 blocks of 200 JSON lines", Array.from({ length: 12 }, () => `${B}mindstone-memory-proposal\n{\n${Array.from({ length: 200 }, (_, index) => `"k${index}":${index},`).join("\n")}\n"path":"n.md","content":"x"}\n${B}\n\nOk.\n\n`).join("")],
    ["the dense shape, 24 K", prefix(24_000)],
    ["blocks in a row, each on its own lines (12)", `Here:\n\n${Array.from({ length: 12 }, (_, index) => `${B}mindstone-memory-proposal\n{"path":"n${index}.md","content":"x"}\n${B}`).join("\n\n")}\n\nDone.`],
    // Round 9 (pass 9 S2): a fence character on every line inside the held block.
    ["12 blocks of 900 lines of a backtick", Array.from({ length: 12 }, () => `${B}mindstone-memory-proposal\n${Array.from({ length: 900 }, () => "`").join("\n")}\n${B}\n\nOk.\n\n`).join("")],
    ["one block of 1,000 lines of a tilde", `${B}mindstone-memory-proposal\n${Array.from({ length: 1_000 }, () => "~").join("\n")}\n${B}\n\nOk.\n\n`],
    ["a 1.9 K pretty-printed memory proposal, code on each line", PRETTY_MEMORY],
  ];
  const rows: string[] = [];
  for (const [name, text] of shapes) {
    for (const size of [1, 7, 64, 512, 4_096]) {
      const parsed = parsedBy(() => {
        const filter = new core.ReplyStreamFilter();
        for (let at = 0; at < text.length; at += size) filter.push(text.slice(at, at + size));
      });
      rows.push(`${name} @${size}: ${(parsed / text.length).toFixed(2)}x`);
      if (parsed > 16 * text.length) throw new Error(`${name} at ${size}-character pushes: ${parsed} characters parsed for ${text.length} (${(parsed / text.length).toFixed(1)}x)`);
    }
  }
  console.log(`  streamed: ${rows.join("; ")}`);
  // The fence-only line that closes a held block, split across pushes ("``", then "`" and its line break): the
  // stream reads it once the line is complete, and shows the text after the block before the reply ends.
  const close = PRETTY_MEMORY.indexOf(`\n${B}\n`) + 1;
  const after = PRETTY_MEMORY.indexOf("Next paragraph two.");
  const filter = new core.ReplyStreamFilter();
  filter.push(PRETTY_MEMORY.slice(0, close));
  filter.push(PRETTY_MEMORY.slice(close, close + 2));
  filter.push(PRETTY_MEMORY.slice(close + 2, close + 4));
  for (let at = close + 4; at < after; at += 3) filter.push(PRETTY_MEMORY.slice(at, Math.min(at + 3, after)));
  if (!filter.shown.includes("Next paragraph one.") || filter.holding) throw new Error(`the split closing line was missed: shown ${JSON.stringify(filter.shown.slice(-200))}`);
});

// The gateway's per-push hold check (holdingProposalLine, after every push the read isn't holding): one line
// still being written grows to 100 K characters (base64, minified JSON), in 5-character pushes. Its work must stay
// bounded per push however long the line gets (#416 review round 2: it walked the whole open line each time,
// 4.7 to 8.8 s of CPU at 100 K).
check("one long line still being written: the per-push hold check stays bounded (100 K characters, 5-character pushes)", () => {
  const rows: string[] = [];
  for (const piece of ["lore ", "abcd", "mmmm"]) {
    const filter = new core.ReplyStreamFilter();
    filter.push("Here is the data: ");
    let checks = 0;
    let slowest = 0;
    for (let at = 0; at < 100_000; at += piece.length) {
      const pushed = cpu();
      filter.push(piece);
      const before = cpu();
      void filter.holdingProposalLine;
      const after = cpu();
      checks += after - before;
      slowest = Math.max(slowest, after - pushed);
    }
    rows.push(`"${piece}": checks ${ms(checks)}, slowest push and check ${ms(slowest)}`);
    if (slowest > PUSH_MS) throw new Error(`a push and its hold check took ${ms(slowest)}, over ${ms(PUSH_MS)} ("${piece}")`);
    if (checks > 300 * scale) throw new Error(`the hold checks over a 100 K line took ${ms(checks)}, over ${ms(300 * scale)} ("${piece}")`);
  }
  console.log(`  long open line: ${rows.join("; ")}`);
});

if (failures.length) {
  console.log(`Persona proposal block cost smoke failed: ${failures.length} check(s): ${failures.join("; ")}`);
  process.exit(1);
}
console.log("Persona proposal block cost smoke passed.");
TS
