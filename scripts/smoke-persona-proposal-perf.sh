#!/usr/bin/env bash
# Proposal block classification cost (#416 review): the stream filter and the final read stay close to
# linear, and no single push of streamed text takes more than a few milliseconds.
#   - the review's cases, streamed in 7-character pushes, each within 2x of origin/main as measured on the
#     reference machine: 300 lines with a same-line mention each, 200 mentions, 300 prose mentions, and
#     1,000 plain lines; the final read of 1,000 mention lines
#   - 2,000-line worst cases (a list, a quote, a code block, a list of next-line blocks, a paragraph of
#     same-line blocks, plain prose): a budget on the whole stream, on its slowest push, and on the read
#     of the stored reply
# Budgets scale with this machine's speed: a fixed micromark parse is timed, and every budget is
# multiplied by how much slower it runs here than on the reference machine (never by less than 1).
# Units only, on the sources (npx tsx); no gateway, no model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Persona proposal block cost smoke test (#416) =="

npx tsx <<'TS'
import * as core from "./packages/mindstone-core/src/index.ts";
import { parse, postprocess, preprocess } from "micromark";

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

// The reference machine: the calibration parse took 71 ms, and origin/main (c48b77ed, before #416) streamed
// the review's cases in the times below (7-character pushes, the same text as here).
const REFERENCE = { calibration: 71, main: { mention300: 44, mentions200: 19, prose300: 134, plain1000: 513, prose2000: 4000 } };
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
const scale = Math.max(1, calibration() / REFERENCE.calibration);
console.log(`machine scale ${scale.toFixed(2)} (1 = the reference machine or faster)`);

function stream(text: string): { total: number; slowest: number } {
  // The better of two runs: a stray pause on a busy machine isn't the code's cost.
  let best = { total: Infinity, slowest: Infinity };
  for (let run = 0; run < 2; run += 1) {
    const filter = new core.ReplyStreamFilter();
    let slowest = 0;
    const start = performance.now();
    for (let at = 0; at < text.length; at += 7) {
      const pushed = performance.now();
      filter.push(text.slice(at, at + 7));
      slowest = Math.max(slowest, performance.now() - pushed);
    }
    filter.segmentBreak();
    const total = performance.now() - start;
    if (total < best.total) best = { total, slowest: Math.min(slowest, best.slowest) };
    else best.slowest = Math.min(best.slowest, slowest);
  }
  return best;
}
function extract(text: string): number {
  let best = Infinity;
  for (let run = 0; run < 2; run += 1) {
    const start = performance.now();
    core.extractActionProposals(text);
    best = Math.min(best, performance.now() - start);
  }
  return best;
}
const B = "```";
const PERSONA = JSON.stringify({ id: "wren", name: "Wren", voice: "Plain." });
const mentionLines = (count: number) => Array.from({ length: count }, (_, index) => `Mention ${index}: ${B}mindstone-memory-proposal {"x":${index}} like that.`);
const plainLines = (count: number) => Array.from({ length: count }, (_, index) => `Line ${index} of a long answer with some words in it.`);

const ms = (value: number) => `${value.toFixed(1)} ms`;
function withinMain(name: keyof typeof REFERENCE.main, text: string): void {
  check(`${name}: streamed within 2x of origin/main`, () => {
    const budget = 2 * REFERENCE.main[name] * scale;
    const { total, slowest } = stream(text);
    console.log(`  ${name}: ${ms(total)} (budget ${ms(budget)}), slowest push ${ms(slowest)}`);
    if (total > budget) throw new Error(`${ms(total)}, over ${ms(budget)}`);
  });
}
withinMain("mention300", `${mentionLines(300).join("\n")}\n`);
withinMain("mentions200", mentionLines(200).join("\n"));
withinMain("prose300", `${Array.from({ length: 300 }, (_, index) => `Point ${index}: the ${B}mindstone-memory-proposal fence saves a memory, see the docs.`).join("\n")}\n`);
withinMain("plain1000", plainLines(1000).join("\n"));
check("the final read of 1,000 mention lines stays within 50 ms", () => {
  const time = extract(mentionLines(1000).join("\n"));
  console.log(`  1,000 mentions read: ${ms(time)}`);
  if (time > 50 * scale) throw new Error(`${ms(time)}, over ${ms(50 * scale)}`);
});

// 2,000-line worst cases: the stream within origin/main's time for plain prose, no push over 15 ms, and
// the stored reply read within 150 ms.
const worst: Record<string, string> = {
  "a list": Array.from({ length: 2000 }, (_, index) => `- item ${index} with a few words`).join("\n"),
  "a quote": Array.from({ length: 2000 }, (_, index) => `> quoted line ${index} with words`).join("\n"),
  "a code block": `Here:\n\n${B}ts\n${Array.from({ length: 2000 }, (_, index) => `const x${index} = ${index}; // padding`).join("\n")}\n${B}\n\nDone.`,
  "a list of next-line blocks": Array.from({ length: 2000 }, (_, index) => index % 10 === 0 ? `- Save ${index}: ${B}mindstone-memory-proposal\n  {"path":"a${index}.md","content":"b"}\n  ${B}` : `- item ${index}`).join("\n"),
  "a paragraph of same-line blocks": Array.from({ length: 2000 }, (_, index) => `Note ${index}: ${B}mindstone-persona-proposal ${PERSONA}`).join("\n"),
  "plain prose": plainLines(2000).join("\n"),
};
for (const [name, text] of Object.entries(worst)) {
  check(`2,000-line worst case, ${name}: within budget`, () => {
    const { total, slowest } = stream(text);
    const read = extract(text);
    console.log(`  ${name}: stream ${ms(total)}, slowest push ${ms(slowest)}, stored reply read ${ms(read)}`);
    if (total > REFERENCE.main.prose2000 * scale) throw new Error(`the stream took ${ms(total)}, over ${ms(REFERENCE.main.prose2000 * scale)}`);
    if (slowest > 15 * scale) throw new Error(`a push took ${ms(slowest)}, over ${ms(15 * scale)}`);
    if (read > 150 * scale) throw new Error(`the read took ${ms(read)}, over ${ms(150 * scale)}`);
  });
}

if (failures.length) {
  console.log(`Persona proposal block cost smoke failed: ${failures.length} check(s): ${failures.join("; ")}`);
  process.exit(1);
}
console.log("Persona proposal block cost smoke passed.");
TS
