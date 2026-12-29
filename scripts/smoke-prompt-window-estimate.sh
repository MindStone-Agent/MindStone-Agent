#!/usr/bin/env bash
# The prompt-window estimate counts each transcript entry's text once (#508). A chat turn is stored with the same
# message as `text` and `content`; adding both counted it twice, so the auto-compact events and core's sliding window
# fired at about half the size they name. The estimate for a known transcript is pinned (worked by hand below), and
# each threshold that reads it is checked on the side of the line the real size puts it. Core only: no gateway, no port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Prompt-window estimate smoke test (#508) =="

# PROMPT_WINDOW_CORE: a module exporting buildPromptWindow, core's index.ts by default (the mutation check points it
# at a mutated copy of context/window.ts).
export PROMPT_WINDOW_CORE="${PROMPT_WINDOW_CORE:-${PROJECT_ROOT}/packages/mindstone-core/src/index.ts}"
npx tsx <<'TS'
import type { TranscriptEntry } from "./packages/mindstone-core/src/index.ts";
const { buildPromptWindow } = (await import(process.env.PROMPT_WINDOW_CORE!)) as typeof import("./packages/mindstone-core/src/index.ts");

let failed = 0;
const check = (name: string, ok: boolean, detail: string) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
let index = 0;
const ceil4 = (text: string) => Math.ceil(text.length / 4) + 4;
const entry = (role: TranscriptEntry["role"], text: string | undefined, content?: unknown): TranscriptEntry => ({
  id: `e${index}`,
  timestamp: new Date(2026, 0, 1, 0, 0, index++).toISOString(),
  sessionKey: "agent:default:test:direct:estimate",
  agentId: "default",
  role,
  ...(text !== undefined ? { text } : {}),
  ...(content !== undefined ? { content } : {}),
});
const A = "a".repeat(400), B = "b".repeat(200), C = "c".repeat(100), D = "d".repeat(80);
const imageTurn = [{ type: "text", text: C }, { type: "image", data: "aGVsbG8=", mimeType: "image/png" }];
const entries: TranscriptEntry[] = [
  entry("system", "system prompt"),
  // A chat turn as the gateway stores it: the same message as text and content.
  entry("user", A, A),
  // A reply with text only.
  entry("assistant", B),
  // A turn with an image: content carries the text part and the image.
  entry("user", C, imageTurn),
  // A reply whose text adds a note to its content.
  entry("assistant", `${D}\n\nNote: answered by another model.`, D),
  entry("event", "an event is not sent to the model"),
];
// Worked by hand (estimatePromptTokens is ceil(characters / 4) + 4, each entry adds 4):
//   system "system prompt" (13):        ceil(13/4)+4 = 8, +4 = 12
//   user A as text and content (400):    ceil(400/4)+4 = 104 once, +4 = 108   (counted twice before: 212)
//   assistant B (200):                   54, +4 = 58
//   user with an image (content JSON 185 characters, holding the text): ceil(185/4)+4 = 51, +4 = 55   (before: 84)
//   assistant text D + note (114) holding its content D: ceil(114/4)+4 = 33, +4 = 37   (before: 61)
//   total 270 (before: 427); the event isn't counted.
const EXPECTED = 270;
const auto = (contextWindowTokens: number) => buildPromptWindow({ entries, contextWindowTokens, policy: { mode: "auto_compact" } });
const estimate = auto(1_000).tokensBefore;
check("the estimate for a known transcript is pinned", estimate === EXPECTED, `estimated ${estimate}, expected ${EXPECTED}`);

// Each threshold, on the side of the line the real size puts it.
// 270 of 317 is 85.2%: the warning (85%), not the required event (92%). Counted twice it was 134.7%.
const warning = auto(317).autoCompactEvent;
check("the 85% warning fires at 85% of the real size", warning?.event === "auto_compact_warning", `event ${warning?.event ?? "none"} at ${warning?.utilizationPercent?.toFixed(1) ?? "-"}%`);
// 270 of 293 is 92.2%: the required event. 270 of 330 is 81.8%: none.
const required = auto(293).autoCompactEvent;
check("the 92% required event fires at 92% of the real size", required?.event === "auto_compact_required", `event ${required?.event ?? "none"}`);
const none = auto(330).autoCompactEvent;
check("no auto-compact event below 85% of the real size", none === undefined, `event ${none?.event} at ${none?.utilizationPercent?.toFixed(1)}%`);
// Core's sliding window: 270 of 300 is 90%, under a 92% ceiling, so nothing is dropped (counted twice it was 142%).
const window = (contextWindowTokens: number) => buildPromptWindow({ entries, contextWindowTokens, policy: { mode: "sliding_window", ceilingPercent: 92, floorPercent: 70, minRecentMessages: 1 } });
const under = window(300);
check("the sliding window doesn't drop below its ceiling", under.pruned === false, `pruned ${under.prunedEntries.length} entries at ${under.utilizationBeforePercent.toFixed(1)}%`);
// 270 of 280 is 96.4%: dropped down toward the 70% floor (196 tokens). Dropping the oldest turn (user A, 108,
// with its reply B, 58) leaves 104: under the floor, with the newest turn kept.
const over = window(280);
check("the sliding window drops to its floor measured on the real size", over.pruned === true && over.tokensAfter === 104, `pruned ${over.pruned}, tokens after ${over.tokensAfter}, expected 104`);
// Other shapes the gateway stores (review): bare string parts, and a lone part object, each holding the text.
const shape = (content: unknown) => buildPromptWindow({ entries: [entry("user", A, content)], contextWindowTokens: 1_000, policy: { mode: "auto_compact" } }).tokensBefore;
const once = 108;
check("a content of bare string parts holding the text is counted once", shape([A]) === ceil4(JSON.stringify([A])) + 4 && shape([A]) < once + 104, `estimated ${shape([A])}`);
check("a lone part object holding the text is counted once", shape({ type: "text", text: A }) === ceil4(JSON.stringify({ type: "text", text: A })) + 4, `estimated ${shape({ type: "text", text: A })}`);
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
TS
echo "Prompt-window estimate smoke test passed."
