#!/usr/bin/env bash
# Handoff replay is per session in core's chat turn too (#324 follow-up to PR 2, #38).
# The auto-compact handoff (`<transcripts>/.handoff.md`) is one install-wide file holding a session's
# verbatim tail. The gateway has replayed it only into the session that wrote it since #38; core's
# `runMindStoneChatTurn` (CLI chat, the TUI and core App Engine runs) replayed it into any owner turn.
# Now core checks the session too, with or without a `classification` block:
#   - another session's handoff is not replayed, and the model is not sent its tail
#   - the session that wrote it still gets it, once
#   - a handoff with no "- Session:" line (only a hand-made one) is replayed nowhere
#   - a non-owner (scoped) turn still never gets one
# No config block involved; binds no port. Synthetic data only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
cd "${PROJECT_ROOT}"
echo "== Handoff session smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
MINDSTONE_AGENT_RUNTIME_DIR="${TMP_DIR}" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module <<'NODE'
import assert from "node:assert/strict";
import fs from "node:fs";
const core = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-core/dist/index.js`);
const { runMindStoneChatTurn, writeAutoCompactHandoff, readCurrentHandoff, currentHandoffPath } = core;
let count = 0;
const ok = (value, message) => { assert.ok(value, message); count += 1; };
const calls = [];
const provider = { id: "fake", async completeChat(request) { calls.push(request); return { role: "assistant", text: "fine", model: request.model }; } };
const config = { routing: { mode: "mock" } };
const turn = (sessionKey, extra = {}) => runMindStoneChatTurn({ agentId: "default", sessionKey, message: "hello", config, provider, model: { id: "mindstone/mock", provider: "fake", contextWindowTokens: 128000 }, ...extra });
const sent = () => JSON.stringify(calls.at(-1).messages);
const event = { event: "auto_compact_required", action: "checkpoint", tokens: 10, contextWindowTokens: 100, utilizationPercent: 90, checkpointWarningPercent: 70, compactTargetPercent: 50, keepRecentTokens: 1000, reserveTokens: 0, emergencyAutoHandoff: true };
const entry = { id: "e1", timestamp: "t", sessionKey: "agent:default:writer", agentId: "default", role: "user", text: "TAIL-CANARY from the writing session" };
writeAutoCompactHandoff({ sessionKey: "agent:default:writer", agentId: "default", event, entries: [entry] });
ok(readCurrentHandoff().text.includes("- Session: agent:default:writer"), "control: the handoff names its session");

const other = await turn("agent:default:another");
ok(other.handoffReplay === undefined, "another session's handoff is not replayed");
ok(!sent().includes("TAIL-CANARY"), "and the model is not sent its tail");
const own = await turn("agent:default:writer");
ok(own.handoffReplay !== undefined && sent().includes("TAIL-CANARY"), "the session that wrote it still gets it");
const again = await turn("agent:default:writer");
ok(again.handoffReplay === undefined, "once");
// A non-owner turn in the very session that wrote it still gets none: the owner gate, on its own.
writeAutoCompactHandoff({ sessionKey: "agent:default:writer2", agentId: "default", event, entries: [{ ...entry, id: "e2", sessionKey: "agent:default:writer2" }] });
const scoped = await turn("agent:default:writer2", { ownerContext: false, scope: { appId: "a1", agentId: "default" } });
ok(scoped.handoffReplay === undefined && !sent().includes("TAIL-CANARY"), "a non-owner turn never gets one, even in the writing session");

// A handoff with no session line: nothing says whose it is, so it goes nowhere.
fs.writeFileSync(currentHandoffPath(), "# MindStone-Agent Auto-Compact Handoff\n\n## Recent transcript tail\n\nTAIL-CANARY legacy\n");
const legacy = await turn("agent:default:main");
ok(legacy.handoffReplay === undefined && !sent().includes("TAIL-CANARY"), "a handoff with no session line is replayed nowhere");
console.log(`handoff session assertions passed (${count})`);
NODE
echo "Handoff session smoke test passed."
