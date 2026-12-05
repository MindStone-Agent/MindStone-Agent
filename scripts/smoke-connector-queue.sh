#!/usr/bin/env bash
set -euo pipefail

# Connector delivery queue + reply gating smoke (issue #63):
#   1. an entry enqueued while a drain is sending is not lost, and goes out in
#      the same drain call
#   2. two concurrent drains deliver each entry once
#   3. a stale lock from a crashed writer is broken; an enqueue from another
#      process during a drain is kept; three processes enqueueing at once
#      lose nothing; CLI approve decides first (a draft rejected while the
#      confirm prompt is open is never queued) and undoes the approval when
#      the queue is locked; the approvals file under three processes at once
#      (one proposes, two decide the same actions) loses and doubles nothing
#   4. through the gateway: a failed run posts nothing to the chat (DM or
#      group) and stays recorded in the transcript; a whitespace-only reply
#      posts nothing
# Needs `expect` (for the confirm-prompt race in 3d); macOS ships it, on
# Linux install the expect package.
# Binds gateway port base+24 — serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-connector-queue-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 24))"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"

cd "${PROJECT_ROOT}"
echo "== Connector queue smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- 1-3. Queue units (no ports) ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" PROJECT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, utimesSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { ConnectorDeliveryQueue } from "./packages/mindstone-core/src/index.ts";

// 1. Enqueue during a drain: kept, and delivered by the same drain call.
{
  const queue = new ConnectorDeliveryQueue("unit-concurrent");
  queue.enqueue({ text: "first" });
  const sent: string[] = [];
  let release!: () => void;
  const gate = new Promise<void>((resolve) => (release = resolve));
  const draining = queue.drain(async (entry) => {
    if (entry.message.text === "first") await gate;
    sent.push(entry.message.text);
  });
  await new Promise((resolve) => setTimeout(resolve, 20));
  new ConnectorDeliveryQueue("unit-concurrent").enqueue({ text: "second" });
  // A drain asked for mid-drain (the per-message drain) joins the running one.
  const joined = queue.drain(async (entry) => {
    sent.push(`joined:${entry.message.text}`);
  });
  release();
  await Promise.all([draining, joined]);
  assert.deepEqual(sent, ["first", "second"], `each entry sent once, by the running drain: ${JSON.stringify(sent)}`);
  const status = queue.status();
  assert.equal(status.delivered, 2, "the entry enqueued mid-drain must be kept and delivered");
  assert.equal(status.pending, 0);
}

// 2. Two concurrent drains deliver once.
{
  const queue = new ConnectorDeliveryQueue("unit-double");
  queue.enqueue({ text: "only-once" });
  let sends = 0;
  const deliver = async () => {
    sends += 1;
    await new Promise((resolve) => setTimeout(resolve, 30));
  };
  await Promise.all([queue.drain(deliver), new ConnectorDeliveryQueue("unit-double").drain(deliver)]);
  assert.equal(sends, 1, `delivered ${sends} times`);
}

// 3a. A stale lock from a crashed writer is broken.
{
  const queue = new ConnectorDeliveryQueue("unit-stale");
  const lock = `${queue.path}.lock`;
  mkdirSync(dirname(lock), { recursive: true });
  writeFileSync(lock, "");
  const old = new Date(Date.now() - 60_000);
  utimesSync(lock, old, old);
  queue.enqueue({ text: "after-crash" });
  assert.equal(queue.pending().length, 1);
}

// 3b. Another process enqueues while this one is mid-drain: kept.
{
  const queue = new ConnectorDeliveryQueue("unit-crossproc");
  queue.enqueue({ text: "local" });
  let release!: () => void;
  const gate = new Promise<void>((resolve) => (release = resolve));
  const draining = queue.drain(async () => {
    await gate;
  });
  await new Promise((resolve) => setTimeout(resolve, 20));
  execFileSync(
    "npx",
    ["tsx", "-e", `import { ConnectorDeliveryQueue } from "${process.env.PROJECT_ROOT}/packages/mindstone-core/src/index.ts"; new ConnectorDeliveryQueue("unit-crossproc").enqueue({ text: "from-cli" });`],
    { stdio: "inherit", env: process.env },
  );
  release();
  await draining;
  assert.deepEqual(queue.pending().map((entry) => entry.message.text), ["from-cli"], `the other process's entry was lost: ${JSON.stringify(queue.status())}`);
  assert.equal(queue.status().delivered, 1);
}
// 3c. Three processes enqueueing at once: every entry is kept (the lock).
{
  const child = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/enqueue-child.ts`;
  writeFileSync(child, `import { ConnectorDeliveryQueue } from "${process.env.PROJECT_ROOT}/packages/mindstone-core/src/index.ts";
const q = new ConnectorDeliveryQueue("unit-stress");
for (let n = 0; n < 300; n += 1) q.enqueue({ text: process.argv[2] + "-" + n });
`);
  const { spawn } = await import("node:child_process");
  const run = (tag: string) =>
    new Promise<void>((resolve, reject) => {
      const proc = spawn("npx", ["tsx", child, tag], { stdio: "inherit", env: process.env });
      proc.on("exit", (code) => (code === 0 ? resolve() : reject(new Error(`child ${tag} exited ${code}`))));
    });
  await Promise.all(["a", "b", "c"].map(run));
  const kept = new ConnectorDeliveryQueue("unit-stress").pending().length;
  assert.equal(kept, 900, `three processes enqueued 900 entries; ${kept} were kept`);
}
// 3m. The approvals file under three processes at once (#76): one proposes, two decide the same
// actions (one approves, one rejects) and undo and redo what they won. No proposal is lost, each
// action is decided by exactly one of them, and the file agrees with what each was told.
{
  const { ApprovalStore } = await import("./packages/mindstone-core/src/index.ts");
  const { readFileSync } = await import("node:fs");
  const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/approvals-stress/actions.json`;
  const store = new ApprovalStore({ path });
  const ids = Array.from({ length: 200 }, (_, n) => store.propose({ kind: "connector_send", connectorId: "unit-approvals", summary: "seed-" + n, send: { text: "t" } }).id);
  const child = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/approvals-child.ts`;
  writeFileSync(child, `import { writeFileSync } from "node:fs";
import { ApprovalStore } from "${process.env.PROJECT_ROOT}/packages/mindstone-core/src/index.ts";
const [path, mode, out, startAt, ...given] = process.argv.slice(2);
// The rejecter works from the other end, so the two deciders meet in the middle and each wins a share.
const ids = mode === "rejected" ? given.reverse() : given;
// All three start their writes at the same moment, however long each took to load.
while (Date.now() < Number(startAt)) { /* wait */ }
const real = new ApprovalStore({ path });
// A short random pause before every write: a process that writes in a tight loop keeps the lock from the others, and nothing interleaves.
const nap = () => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 1 + Math.random() * 3);
const store = { propose: (a: Parameters<ApprovalStore["propose"]>[0]) => (nap(), real.propose(a)), decide: (id: string, d: Parameters<ApprovalStore["decide"]>[1]) => (nap(), real.decide(id, d)), undoApproval: (id: string, at: string) => (nap(), real.undoApproval(id, at)), markQueued: (id: string, at: string) => (nap(), real.markQueued(id, at)) };
const won: string[] = [];
if (mode === "propose") {
  for (let n = 0; n < 200; n += 1) won.push(store.propose({ kind: "connector_send", connectorId: "unit-approvals", summary: "new-" + n, send: { text: "t" } }).id);
} else {
  for (const id of ids) {
    const now = mode + "-" + id;
    try { store.decide(id, { status: mode as "approved" | "rejected", now, ...(mode === "approved" ? { queueState: "queuing" as const } : {}) }); } catch (error) { if (!/decisions are immutable/.test(String(error))) throw error; continue; }
    // An approval is undone and made again, as a failed queue step does: more writes in the window.
    if (mode === "approved") { if (!store.undoApproval(id, now)) throw new Error("undo refused for " + id); try { store.decide(id, { status: "approved", now, queueState: "queuing" }); } catch { continue; } if (!store.markQueued(id, now)) throw new Error("markQueued refused for " + id); }
    won.push(id);
  }
}
writeFileSync(out, JSON.stringify(won));
`);
  const { spawn } = await import("node:child_process");
  const startAt = String(Date.now() + 4000);
  const run = (mode: string) =>
    new Promise<string[]>((resolve, reject) => {
      const out = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/approvals-${mode}.json`;
      const proc = spawn("npx", ["tsx", child, path, mode, out, startAt, ...ids], { stdio: "inherit", env: process.env });
      proc.on("exit", (code) => (code === 0 ? resolve(JSON.parse(readFileSync(out, "utf8"))) : reject(new Error(`approvals child ${mode} exited ${code}`))));
    });
  const [proposed, approved, rejected] = await Promise.all(["propose", "approved", "rejected"].map(run));
  const actions = new ApprovalStore({ path }).list();
  const byId = new Map(actions.map((action) => [action.id, action]));
  assert.equal(actions.length, 400, `200 seeded and 200 proposed while they were decided; ${actions.length} are in the file`);
  assert.equal(proposed.filter((id) => byId.get(id)?.status === "pending").length, 200, "a proposal made while others were decided was lost or changed");
  assert.equal(approved.filter((id) => rejected.includes(id)).length, 0, "an action was both approved and rejected");
  // The rejecter may also win an action in the moment the approver has undone it; either way one final decision stands.
  assert.equal(ids.filter((id) => byId.get(id)?.status === "pending").length, 0, `every seeded action was decided; ${ids.filter((id) => byId.get(id)?.status === "pending").length} are pending`);
  for (const id of approved) assert.deepEqual([byId.get(id)?.status, byId.get(id)?.queueState], ["approved", "queued"], `the approver was told ${id} is approved and queued; the file says ${JSON.stringify(byId.get(id))}`);
  for (const id of rejected) assert.equal(byId.get(id)?.status, "rejected", `the rejecter was told ${id} is rejected; the file says ${byId.get(id)?.status}`);
  assert.equal(approved.length + rejected.length, 200, `each seeded action has one winner: ${approved.length} approved, ${rejected.length} rejected`);
  assert.ok(approved.length > 0 && rejected.length > 0, `the two deciders did not overlap (${approved.length} approved, ${rejected.length} rejected): the race was not run`);
}
// 3e. An unreadable or corrupt queue file is never replaced by a write (#77 review).
{
  const { chmodSync, readdirSync, writeFileSync: write } = await import("node:fs");
  const queue = new ConnectorDeliveryQueue("unit-unreadable");
  for (let n = 0; n < 5; n += 1) queue.enqueue({ text: `keep-${n}` });
  chmodSync(queue.path, 0o000);
  assert.throws(() => queue.enqueue({ text: "late" }));
  chmodSync(queue.path, 0o600);
  assert.equal(queue.pending().length, 5, "an unreadable queue was overwritten");
  const corrupt = new ConnectorDeliveryQueue("unit-corrupt");
  corrupt.enqueue({ text: "one" });
  write(corrupt.path, '{"entries": [');
  assert.throws(() => corrupt.enqueue({ text: "two" }), /moved aside/);
  assert.ok(readdirSync(dirname(corrupt.path)).some((name) => name.startsWith("queue.json.corrupt-")), "the corrupt file was not kept");
  // Reads outside the lock report it and never move it (#77 review round 2).
  const listed = new ConnectorDeliveryQueue("unit-corrupt-read");
  listed.enqueue({ text: "one" });
  write(listed.path, '{"entries": [');
  assert.throws(() => listed.pending(), /unreadable/);
  assert.throws(() => listed.deadLetters(), /unreadable/);
  assert.match(listed.status().error ?? "", /unreadable/, "status must report an unreadable queue, not 0 entries");
  await assert.rejects(listed.drain(async () => {}), /unreadable/);
  assert.ok(!readdirSync(dirname(listed.path)).some((name) => name.startsWith("queue.json.corrupt-")), "a read-only path moved the queue aside");
}
// 3f. A failed delivery backs off instead of retrying at once; delivered entries are pruned.
{
  const queue = new ConnectorDeliveryQueue("unit-backoff");
  queue.enqueue({ text: "flaky" });
  let calls = 0;
  const failing = async () => {
    calls += 1;
    throw new Error("connector down");
  };
  await queue.drain(failing);
  await queue.drain(failing);
  assert.equal(calls, 1, `a failed entry was retried with no backoff (${calls} attempts)`);
  assert.equal(queue.pending().length, 1, "a failed entry must stay pending, not dead, after one failure");
  const big = new ConnectorDeliveryQueue("unit-prune");
  for (let n = 0; n < 510; n += 1) big.enqueue({ text: `d-${n}` });
  await big.drain(async () => {});
  assert.ok(big.status().delivered <= 500, `delivered entries are not pruned (${big.status().delivered})`);
  // An approval's entry is never pruned: it records that the approval was queued.
  const kept = new ConnectorDeliveryQueue("unit-prune-approval");
  assert.equal(kept.enqueueForApproval({ text: "approved" }, "approval-1").queued, true);
  await kept.drain(async () => {});
  for (let n = 0; n < 510; n += 1) kept.enqueue({ text: `d-${n}` });
  await kept.drain(async () => {});
  assert.equal(kept.enqueueForApproval({ text: "approved" }, "approval-1").queued, false, "a pruned approval entry let the approval be queued again");
  // Past the newest 500 delivered approvals, an approval's record keeps no message body.
  const many = new ConnectorDeliveryQueue("unit-approval-compact");
  for (let n = 0; n < 505; n += 1) many.enqueueForApproval({ text: `body-${n}` }, `approval-c-${n}`);
  await many.drain(async () => {});
  const { readFileSync: readQueue } = await import("node:fs");
  const saved = JSON.parse(readQueue(many.path, "utf8")).entries;
  assert.equal(saved.length, 505, "approval records must all be kept");
  assert.equal(saved.find((e: { approvalId: string }) => e.approvalId === "approval-c-0").message.text, "", "an old approval record kept its body");
  assert.equal(saved.find((e: { approvalId: string }) => e.approvalId === "approval-c-504").message.text, "body-504", "a recent approval record lost its body");
}
// 3h. Backoff doubles from 2 s and the entry dead-letters on its 8th failure (about 4.2 minutes in all).
{
  const queue = new ConnectorDeliveryQueue("unit-deadletter");
  queue.enqueue({ text: "doomed" });
  let t = 1_000_000;
  const waits: number[] = [];
  for (let n = 0; n < 20 && queue.pending().length > 0; n += 1) {
    await queue.drain(async () => {
      throw new Error("down");
    }, { nowMs: t });
    const next = queue.pending()[0]?.nextAttemptAt;
    if (next === undefined) break;
    waits.push(next - t);
    t = next;
  }
  assert.deepEqual(waits, [2_000, 4_000, 8_000, 16_000, 32_000, 64_000, 128_000], `unexpected backoff: ${waits}`);
  const [dead] = queue.deadLetters();
  assert.equal(dead?.attempts, 8, "an entry should dead-letter on its 8th failed attempt");
}
// 3i. A send that never settles times out and counts as a failure, so the drain moves on.
{
  const queue = new ConnectorDeliveryQueue("unit-hung");
  queue.enqueue({ text: "hangs" });
  queue.enqueue({ text: "fine" });
  const sent: string[] = [];
  await queue.drain(async (entry) => {
    if (entry.message.text === "hangs") await new Promise(() => {});
    sent.push(entry.message.text);
  }, { sendTimeoutMs: 100 });
  assert.deepEqual(sent, ["fine"], "a hung send stalled the drain");
  assert.match(queue.pending()[0]?.lastError ?? "", /timed out/);
}
// 3j. A send slower than the timeout is sent once: it isn't retried while still running, and a late success counts (#77 round 3).
{
  const queue = new ConnectorDeliveryQueue("unit-slow");
  queue.enqueue({ text: "slow" });
  let sends = 0;
  const slow = async () => {
    sends += 1;
    await new Promise((resolve) => setTimeout(resolve, 150));
  };
  let t = 2_000_000;
  for (let n = 0; n < 6; n += 1) {
    await queue.drain(slow, { sendTimeoutMs: 50, nowMs: t });
    t += 300_000;
    await new Promise((resolve) => setTimeout(resolve, 60));
  }
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(sends, 1, `a slow send was repeated ${sends} times`);
  assert.equal(queue.status().delivered, 1, "a slow send that succeeded late should count as delivered");
}
// 3k. A drain skips an entry another process delivered meanwhile (the claim re-checks it's pending).
{
  const queue = new ConnectorDeliveryQueue("unit-claim");
  queue.enqueue({ text: "first" });
  queue.enqueue({ text: "second" });
  const other = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/claim-other.mts`;
  writeFileSync(other, `import { ConnectorDeliveryQueue } from "${process.env.PROJECT_ROOT}/packages/mindstone-core/src/index.ts";
await new ConnectorDeliveryQueue("unit-claim").drain(async () => {});
`);
  const sent: string[] = [];
  await queue.drain(async (entry) => {
    sent.push(entry.message.text);
    // While this drain sends "first", another process drains the rest.
    if (entry.message.text === "first") execFileSync("npx", ["tsx", other], { stdio: "inherit", env: process.env });
  });
  assert.deepEqual(sent, ["first"], `an entry another process delivered was sent again: ${sent}`);
}
// 3l. The approval store only changes the decision it was given (#77 round 3 mutants).
{
  const { ApprovalStore } = await import("./packages/mindstone-core/src/index.ts");
  const store = new ApprovalStore();
  const a = store.propose({ kind: "connector_send", connectorId: "unit-store", summary: "s", send: { text: "t" } });
  assert.equal(store.markQueued(a.id, undefined), false, "a pending action can't be marked queued");
  const decided = store.decide(a.id, { status: "approved", now: "2026-09-27T00:00:00Z", queueState: "queuing" });
  assert.equal(store.undoApproval(a.id, "1999-01-01T00:00:00Z"), false, "undo must match the decision");
  assert.equal(store.markQueued(a.id, "1999-01-01T00:00:00Z"), false, "markQueued must match the decision");
  assert.equal(store.get(a.id)?.status, "approved");
  assert.equal(store.get(a.id)?.queueState, "queuing");
  assert.equal(store.markQueued(a.id, decided.decidedAt), true);
  // Once queued, the approval can't be undone to pending.
  const b = store.propose({ kind: "connector_send", connectorId: "unit-store", summary: "s", send: { text: "t" } });
  store.decide(b.id, { status: "rejected", now: "2026-09-27T00:00:00Z" });
  assert.equal(store.undoApproval(b.id, "2026-09-27T00:00:00Z"), false, "a rejection is not undone");
  // A repair re-checks the approval under the queue lock.
  const refused = new ConnectorDeliveryQueue("unit-store").enqueueForApproval({ text: "t" }, a.id, { stillApproved: () => false });
  assert.equal(refused.refused, true);
  assert.equal(new ConnectorDeliveryQueue("unit-store").hasApprovalEntry(a.id), false, "a refused repair queued the send");
}
// 3g. Queueing an approval from three processes at once queues it once.
{
  const child = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/approve-child.ts`;
  writeFileSync(child, `import { ConnectorDeliveryQueue } from "${process.env.PROJECT_ROOT}/packages/mindstone-core/src/index.ts";
new ConnectorDeliveryQueue("unit-approval-race").enqueueForApproval({ text: "once" }, "approval-race");
`);
  const { spawn } = await import("node:child_process");
  const run = () =>
    new Promise<void>((resolve, reject) => {
      const proc = spawn("npx", ["tsx", child], { stdio: "inherit", env: process.env });
      proc.on("exit", (code) => (code === 0 ? resolve() : reject(new Error(`child exited ${code}`))));
    });
  await Promise.all([run(), run(), run()]);
  const entries = new ConnectorDeliveryQueue("unit-approval-race").pending().length;
  assert.equal(entries, 1, `three processes queued one approval ${entries} times`);
}
// 3n. A send that never settles is given up on at the hard cap (#91): dead-lettered, said, and not held or sent again.
{
  const queue = new ConnectorDeliveryQueue("unit-never");
  queue.enqueue({ text: "never" });
  let sends = 0;
  const notices: string[] = [];
  const hang = async () => { sends += 1; await new Promise(() => {}); };
  await queue.drain(hang, { sendTimeoutMs: 40, sendHardCapMs: 200, nowMs: 1_000, onNotice: (m) => notices.push(m) });
  assert.equal(queue.status().dead, 0, "control: dead-lettered before the hard cap");
  await new Promise((resolve) => setTimeout(resolve, 350));
  const [dead] = queue.deadLetters();
  assert.ok(dead, "a send that never settled was not dead-lettered at the hard cap");
  assert.match(dead.lastError ?? "", /given up on; it may or may not have been delivered/);
  assert.equal(notices.filter((m) => /was dead-lettered/.test(m)).length, 1, `the dead-lettering was not said once: ${notices}`);
  await queue.drain(hang, { sendTimeoutMs: 40, sendHardCapMs: 200, nowMs: 9_000_000 });
  assert.equal(sends, 1, "a dead-lettered hung send was sent again");
}
// 3n2. A send that succeeds after the hard cap is still recorded: dead-lettered at the cap, delivered after.
{
  const queue = new ConnectorDeliveryQueue("unit-after-cap");
  queue.enqueue({ text: "after the cap" });
  await queue.drain(async () => { await new Promise((r) => setTimeout(r, 400)); }, { sendTimeoutMs: 30, sendHardCapMs: 100, nowMs: 1_000, onNotice: () => {} });
  await new Promise((r) => setTimeout(r, 250));
  assert.equal(queue.status().dead, 1, "control: not dead-lettered at the cap");
  await new Promise((r) => setTimeout(r, 400));
  assert.equal(queue.status().delivered, 1, "a send that succeeded after the hard cap was not recorded as delivered");
  assert.equal(queue.deadLetters().length, 0);
}
// 3n3. The hard cap only gives up on an entry still waiting: one that already ran out of attempts keeps its own error, and nothing more is said.
{
  const queue = new ConnectorDeliveryQueue("unit-cap-keeps-error");
  queue.enqueue({ text: "x" }, { maxAttempts: 1 });
  const notices: string[] = [];
  await queue.drain(async () => { await new Promise(() => {}); }, { sendTimeoutMs: 30, sendHardCapMs: 100, nowMs: 1_000, onNotice: (m) => notices.push(m) });
  await new Promise((r) => setTimeout(r, 250));
  assert.match(queue.deadLetters()[0]?.lastError ?? "", /send timed out after 30 ms/, "the hard cap rewrote an entry that was no longer pending");
  assert.deepEqual(notices, [], `a dead-lettering was announced for an entry the cap did not give up on: ${notices}`);
}
// 3n4. The queue file can't be written when the hard cap comes, and the send then succeeds: that is
//      still recorded as delivered, so a restart does not send it again.
if (process.getuid?.() !== 0) {
  const { chmodSync } = await import("node:fs");
  const queue = new ConnectorDeliveryQueue("unit-cap-unwritable");
  queue.enqueue({ text: "cap, unwritable" });
  let sends = 0;
  const late = async () => { sends += 1; await new Promise((r) => setTimeout(r, 450)); };
  await queue.drain(late, { sendTimeoutMs: 30, sendHardCapMs: 100, nowMs: 1_000, lateRecordRetryMs: [100, 100, 100, 100, 100, 100], onNotice: () => {} });
  chmodSync(queue.path, 0o000);
  await new Promise((r) => setTimeout(r, 300));
  chmodSync(queue.path, 0o600);
  assert.equal(queue.status().delivered, 0, "control: recorded before the send finished");
  await new Promise((r) => setTimeout(r, 700));
  assert.equal(queue.status().delivered, 1, `a send that succeeded after a failed write at the hard cap was not recorded: ${JSON.stringify(queue.status())}`);
  // What a restarted gateway would do: drain what the file says is pending.
  await queue.drain(late, { sendTimeoutMs: 1_000, nowMs: 9_000_000 });
  assert.equal(sends, 1, "a delivered message would be sent again after a restart");
}
// 3n5. The queue file can't be written when the hard cap comes, and the send never finishes: giving up
//      on it is tried again, so the entry is dead-lettered and said once the file can be written.
if (process.getuid?.() !== 0) {
  const { chmodSync } = await import("node:fs");
  const queue = new ConnectorDeliveryQueue("unit-cap-retry");
  queue.enqueue({ text: "cap, unwritable, never finishes" });
  const notices: string[] = [];
  await queue.drain(async () => { await new Promise(() => {}); }, { sendTimeoutMs: 30, sendHardCapMs: 100, nowMs: 1_000, lateRecordRetryMs: [150, 150, 150], onNotice: (m) => notices.push(m) });
  chmodSync(queue.path, 0o000);
  await new Promise((r) => setTimeout(r, 250));
  chmodSync(queue.path, 0o600);
  assert.equal(queue.status().dead, 0, "control: dead-lettered while the file could not be written");
  await new Promise((r) => setTimeout(r, 400));
  assert.equal(queue.status().dead, 1, `a hung send was not dead-lettered once the file could be written again: ${JSON.stringify(queue.status())} ${notices}`);
  assert.equal(notices.filter((m) => /was dead-lettered/.test(m)).length, 1, `the dead-lettering was not said once: ${notices}`);
}
// 3n6. Every try to dead-letter at the hard cap fails, and the send then succeeds: that is still
//      recorded (the success is listened for before the write), so a restart does not send it again.
if (process.getuid?.() !== 0) {
  const { chmodSync } = await import("node:fs");
  const queue = new ConnectorDeliveryQueue("unit-cap-exhausted");
  queue.enqueue({ text: "cap, never writable, then sent" });
  const notices: string[] = [];
  let sends = 0;
  const late = async () => { sends += 1; await new Promise((r) => setTimeout(r, 600)); };
  await queue.drain(late, { sendTimeoutMs: 30, sendHardCapMs: 100, nowMs: 1_000, lateRecordRetryMs: [50, 50], onNotice: (m) => notices.push(m) });
  chmodSync(queue.path, 0o000);
  await new Promise((r) => setTimeout(r, 400));
  chmodSync(queue.path, 0o600);
  assert.equal(notices.filter((m) => /could not be recorded/.test(m)).length, 1, `giving up on every try was not said: ${notices}`);
  assert.equal(queue.status().pending, 1, "control: the entry should still read as pending");
  await new Promise((r) => setTimeout(r, 450));
  assert.equal(queue.status().delivered, 1, `a success after every dead-letter write failed was not recorded: ${JSON.stringify(queue.status())}`);
  await queue.drain(late, { sendTimeoutMs: 1_000, nowMs: 9_000_000 });
  assert.equal(sends, 1, "a delivered message would be sent again after a restart");
}
// 3n7. A notice that throws harms nothing: the entry is dead-lettered, it is said once, nothing is left unhandled.
{
  const queue = new ConnectorDeliveryQueue("unit-notice-throws");
  queue.enqueue({ text: "x" });
  let unhandled: unknown;
  const onUnhandled = (error: unknown) => { unhandled = error; };
  process.on("unhandledRejection", onUnhandled);
  let said = 0;
  await queue.drain(async () => { await new Promise(() => {}); }, { sendTimeoutMs: 30, sendHardCapMs: 100, nowMs: 1_000, onNotice: () => { said += 1; throw new Error("a notice that throws"); } });
  await new Promise((r) => setTimeout(r, 300));
  process.off("unhandledRejection", onUnhandled);
  assert.equal(queue.status().dead, 1, "control: the hung send should be dead-lettered");
  assert.equal(said, 1, `a notice that threw was treated as a failed record (said ${said} times)`);
  assert.equal(unhandled, undefined, `a notice that threw left a rejection unhandled: ${unhandled}`);
}
// 3o. A send that fails after its timeout is not recorded as delivered, and is retried after its backoff
//     (the in-flight marker is cleared when the send settles) (#91, mutants N07 and N08).
{
  const queue = new ConnectorDeliveryQueue("unit-late-fail");
  queue.enqueue({ text: "late failure" });
  let sends = 0;
  const lateFail = async () => {
    sends += 1;
    await new Promise((resolve) => setTimeout(resolve, 120));
    if (sends === 1) throw new Error("refused late");
  };
  await queue.drain(lateFail, { sendTimeoutMs: 40, nowMs: 1_000 });
  await queue.drain(lateFail, { sendTimeoutMs: 40, nowMs: 9_000_000 });
  assert.equal(sends, 1, "an entry whose send was still running was sent again");
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(queue.status().delivered, 0, "a send that failed late was recorded as delivered");
  assert.equal(queue.status().pending, 1, "a send that failed late should still be pending");
  await queue.drain(lateFail, { sendTimeoutMs: 400, nowMs: 18_000_000 });
  assert.equal(sends, 2, "after a late failure the entry was never sent again (the in-flight marker was not cleared)");
  assert.equal(queue.status().delivered, 1);
}
// 3p. A send that succeeds late while the queue file can't be written (#91): recording it is tried again;
//     if it still can't be recorded the entry is not sent a second time by this process, and that is said.
if (process.getuid?.() !== 0) {
  // (Skipped as root, which a file's mode does not stop.)
  const { chmodSync } = await import("node:fs");
  // Recorded on a later try.
  const queue = new ConnectorDeliveryQueue("unit-late-record");
  queue.enqueue({ text: "late, recorded on a retry" });
  let sends = 0;
  const slow = async () => { sends += 1; await new Promise((resolve) => setTimeout(resolve, 150)); };
  const notices: string[] = [];
  await queue.drain(slow, { sendTimeoutMs: 40, nowMs: 1_000, lateRecordRetryMs: [150, 150], onNotice: (m) => notices.push(m) });
  chmodSync(queue.path, 0o000);
  await new Promise((resolve) => setTimeout(resolve, 200));
  chmodSync(queue.path, 0o600);
  assert.equal(queue.status().delivered, 0, "control: the late success was recorded while the file could not be written");
  await new Promise((resolve) => setTimeout(resolve, 300));
  assert.equal(queue.status().delivered, 1, "a late success was not recorded once the file could be written again");
  assert.deepEqual(notices, [], `nothing should be said when the retry recorded it: ${notices}`);
  // Never recorded: not sent again by this process.
  const stuck = new ConnectorDeliveryQueue("unit-late-unrecorded");
  stuck.enqueue({ text: "late, never recorded" });
  let stuckSends = 0;
  const slowAgain = async () => { stuckSends += 1; await new Promise((resolve) => setTimeout(resolve, 150)); };
  await stuck.drain(slowAgain, { sendTimeoutMs: 40, nowMs: 1_000, lateRecordRetryMs: [30, 30], onNotice: (m) => notices.push(m) });
  chmodSync(stuck.path, 0o000);
  await new Promise((resolve) => setTimeout(resolve, 400));
  chmodSync(stuck.path, 0o600);
  assert.equal(notices.filter((m) => /could not be recorded/.test(m) && /will not be sent again until the gateway restarts/.test(m)).length, 1, `an unrecorded late success was not said: ${notices}`);
  assert.equal(stuck.status().pending, 1, "control: the entry should still read as pending on disk");
  for (const nowMs of [9_000_000, 18_000_000, 27_000_000]) await stuck.drain(slowAgain, { sendTimeoutMs: 400, nowMs });
  assert.equal(stuckSends, 1, `a late success that could not be recorded was sent ${stuckSends} times`);
}
// 3q. The approve's owner check (#91, mutants N01 and N02), and its way out: a claim older than
//     APPROVE_CLAIM_MAX_MS is taken as abandoned, whatever the host or the process id says.
{
  const { APPROVE_CLAIM_MAX_MS, ApprovalStore, approverStillRunning, checkApprovable } = await import("./packages/mindstone-core/src/index.ts");
  const { hostname } = await import("node:os");
  const now = Date.parse("2026-11-01T12:00:00Z");
  const fresh = new Date(now - 60_000).toISOString();
  const old = new Date(now - APPROVE_CLAIM_MAX_MS - 60_000).toISOString();
  const gone = execFileSync(process.execPath, ["-e", "console.log(process.pid)"]).toString().trim();
  assert.equal(approverStillRunning({ pid: Number(gone), host: hostname() }, fresh, now), false, "a process that has exited was taken as still running");
  assert.equal(approverStillRunning({ pid: Number(gone), host: "another-host.example" }, fresh, now), true, "a claim from another host must be taken as still running (it can't be checked here)");
  // A live process we may not signal answers EPERM: it is alive. (Skipped as root, which may signal anything.)
  if (process.getuid?.() !== 0) assert.equal(approverStillRunning({ pid: 1, host: hostname() }, fresh, now), true, "a live process owned by someone else (EPERM) was taken as gone");
  assert.equal(approverStillRunning({ pid: process.pid, host: hostname() }, fresh, now), false, "this process itself is not another approve");
  assert.equal(approverStillRunning({ pid: 1, host: "another-host.example" }, old, now), false, "an old claim from another host should be taken as abandoned");
  if (process.getuid?.() !== 0) assert.equal(approverStillRunning({ pid: 1, host: hostname() }, old, now), false, "an old claim by a live process id should be taken as abandoned");
  assert.equal(approverStillRunning({ pid: 1, host: "another-host.example" }, new Date(now + APPROVE_CLAIM_MAX_MS + 60_000).toISOString(), now), false, "a claim dated far in the future should not block for ever");
  assert.equal(approverStillRunning({ pid: 1, host: "another-host.example" }, new Date(now - APPROVE_CLAIM_MAX_MS + 60_000).toISOString(), now), true, "a claim just inside the limit is still believed");
  assert.equal(approverStillRunning({ pid: 1, host: "another-host.example" }, "not a date", now), true, "a claim with no readable time falls back to the host and process check");
  // Through the store: an interrupted approve claimed from a host that no longer exists.
  const store = new ApprovalStore();
  const stuck = store.propose({ kind: "connector_send", connectorId: "unit-owner", summary: "s", send: { text: "t" } });
  store.decide(stuck.id, { status: "approved", now: new Date().toISOString(), queueState: "queuing", queuingBy: { pid: 1, host: "renamed-host.example" } });
  assert.throws(() => checkApprovable(store, stuck.id), (error: { code?: string; message: string }) => error.code === "approve_running" && /minutes after it started/.test(error.message), "a fresh claim from another host should be refused as still running");
  const abandoned = store.propose({ kind: "connector_send", connectorId: "unit-owner", summary: "s", send: { text: "t2" } });
  store.decide(abandoned.id, { status: "approved", now: new Date(Date.now() - APPROVE_CLAIM_MAX_MS - 60_000).toISOString(), queueState: "queuing", queuingBy: { pid: 1, host: "renamed-host.example" } });
  assert.equal(checkApprovable(store, abandoned.id).repair, true, "an old claim from a host that is gone could not be repaired");
}
// 3r. An approve whose queueing fails after its entry was written is not undone: the entry is live, so the
//     approval stays (#77's fix, mutant N06: undo ignoring an existing entry).
{
  const { ApprovalStore, approveProposedAction, checkApprovable } = await import("./packages/mindstone-core/src/index.ts");
  const store = new ApprovalStore();
  const action = store.propose({ kind: "connector_send", connectorId: "unit-undo", summary: "s", send: { text: "written, then the call failed" } });
  const original = ConnectorDeliveryQueue.prototype.enqueueForApproval;
  ConnectorDeliveryQueue.prototype.enqueueForApproval = function (...args: Parameters<typeof original>) {
    original.apply(this, args);
    throw new Error("the write landed, the call failed");
  };
  let refusal: { code?: string; message: string } | undefined;
  try {
    approveProposedAction(store, checkApprovable(store, action.id), { decidedBy: "unit", memoryDir: `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/unit-undo-memory` });
  } catch (error) {
    refusal = error as { code?: string; message: string };
  } finally {
    ConnectorDeliveryQueue.prototype.enqueueForApproval = original;
  }
  assert.equal(refusal?.code, "queue_busy", `expected the approve to fail as queue_busy: ${refusal?.message}`);
  assert.equal(new ConnectorDeliveryQueue("unit-undo").pending().length, 1, "control: the entry should be in the queue");
  assert.equal(store.get(action.id)?.status, "approved", "an approval whose entry is in the queue was undone: a pending action with a live send");
  assert.match(refusal?.message ?? "", /could not be undone/);
}
// 3s. An interrupted approve can be rejected instead of completed (#91): once its claim has run out the
//     approval is undone, under the queue's lock and only if nothing was queued, and the action is rejected.
{
  const { APPROVE_CLAIM_MAX_MS, ApprovalStore, rejectProposedAction } = await import("./packages/mindstone-core/src/index.ts");
  const store = new ApprovalStore();
  const claim = (text: string, at: number) => {
    const a = store.propose({ kind: "connector_send", connectorId: "unit-reject", summary: "s", send: { text } });
    store.decide(a.id, { status: "approved", now: new Date(at).toISOString(), queueState: "queuing", queuingBy: { pid: 1, host: "renamed-host.example" } });
    return a.id;
  };
  const code = (run: () => unknown) => { try { run(); return "ok"; } catch (error) { return (error as { code?: string }).code ?? String(error); } };
  const fresh = claim("fresh claim", Date.now());
  assert.equal(code(() => rejectProposedAction(store, fresh, { decidedBy: "unit" })), "approve_running", "an approve that may still be running was rejected under it");
  assert.equal(store.get(fresh)?.status, "approved");
  const old = claim("old claim", Date.now() - APPROVE_CLAIM_MAX_MS - 60_000);
  assert.equal(rejectProposedAction(store, old, { decidedBy: "unit", note: "not sending this" }).status, "rejected", "an interrupted approve could not be rejected after its claim ran out");
  assert.equal(new ConnectorDeliveryQueue("unit-reject").pending().length, 0, "rejecting an interrupted approve queued its send");
  assert.equal(store.get(old)?.queueState, undefined);
  // One whose send did get queued is not rejected: that would not stop it.
  const queued = claim("old claim, already queued", Date.now() - APPROVE_CLAIM_MAX_MS - 60_000);
  new ConnectorDeliveryQueue("unit-reject").enqueueForApproval({ text: "old claim, already queued" }, queued);
  assert.equal(code(() => rejectProposedAction(store, queued, { decidedBy: "unit" })), "already_queued", "an approval whose send is queued was rejected");
  assert.equal(store.get(queued)?.status, "approved");
}
console.log("queue unit assertions passed");
TS

# --- 3d. CLI approve: decide first, undo if the queue is locked ---
MS="./scripts/mindstone"
propose() {
  PROJECT_ROOT="${PROJECT_ROOT}" TEXT="$1" npx tsx -e '
import { ApprovalStore } from "'"${PROJECT_ROOT}"'/packages/mindstone-core/src/index.ts";
const a = new ApprovalStore().propose({ kind: "connector_send", connectorId: "clitest", summary: "synthetic", send: { text: process.env.TEXT, chatId: "dm-clint" }, createdAt: new Date().toISOString() });
console.log(a.id);'
}
queued() {
  PROJECT_ROOT="${PROJECT_ROOT}" TEXT="$1" npx tsx -e '
import { ConnectorDeliveryQueue } from "'"${PROJECT_ROOT}"'/packages/mindstone-core/src/index.ts";
console.log(new ConnectorDeliveryQueue("clitest").pending().filter((e) => e.message.text === process.env.TEXT).length);'
}
status_of() { ${MS} approvals list --all --json | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).find(a=>a.id===process.argv[1]).status))' "$1"; }
# Its own connector id, so nothing here reaches the loopback gateway test below.
QUEUE_LOCK="${TEMP_RUNTIME}/mindstone/connectors/clitest/queue.json.lock"

# A locked queue: the approval is undone, the action is pending again, nothing is queued.
LOCKED_ID="$(propose SYNTHETIC-DRAFT-LOCKED)"
mkdir -p "$(dirname "${QUEUE_LOCK}")"
printf 'held-by-smoke' > "${QUEUE_LOCK}"
( for _ in $(seq 1 16); do touch "${QUEUE_LOCK}" 2>/dev/null; sleep 0.5; done ) &
toucher_pid=$!
if approve_out="$(${MS} approvals approve "${LOCKED_ID}" --yes 2>&1)"; then
  echo "approve should fail while the queue is locked: ${approve_out}" >&2; exit 1
fi
grep -q "pending again" <<<"${approve_out}" || { echo "the locked-queue error should say the action is pending again: ${approve_out}" >&2; exit 1; }
[[ "$(status_of "${LOCKED_ID}")" == "pending" ]] || { echo "a locked-queue approval was left approved but never queued" >&2; exit 1; }
kill "${toucher_pid}" 2>/dev/null || true; wait "${toucher_pid}" 2>/dev/null || true
rm -f "${QUEUE_LOCK}"
${MS} approvals approve "${LOCKED_ID}" --yes >/dev/null
[[ "$(queued SYNTHETIC-DRAFT-LOCKED)" == "1" ]] || { echo "the re-approved draft should be queued once" >&2; exit 1; }
[[ "$(status_of "${LOCKED_ID}")" == "approved" ]] || { echo "the re-approval should stand" >&2; exit 1; }

# An approve killed after the decision but before the send was queued leaves
# it approved and unqueued; approving again queues it, exactly once (#77 review).
KILLED_ID="$(propose SYNTHETIC-DRAFT-KILLED)"
printf 'held-by-smoke' > "${QUEUE_LOCK}"
( for _ in $(seq 1 12); do touch "${QUEUE_LOCK}" 2>/dev/null; sleep 0.5; done ) &
toucher_pid=$!
node "${PROJECT_ROOT}/packages/mindstone-cli/dist/index.js" approvals approve "${KILLED_ID}" --yes >/dev/null 2>&1 &
approve_pid=$!
sleep 1.5
kill -INT "${approve_pid}" 2>/dev/null || true
wait "${approve_pid}" 2>/dev/null || true
kill "${toucher_pid}" 2>/dev/null || true; wait "${toucher_pid}" 2>/dev/null || true
rm -f "${QUEUE_LOCK}"
[[ "$(queued SYNTHETIC-DRAFT-KILLED)" == "0" ]] || { echo "the killed approve should not have queued anything" >&2; exit 1; }
if [[ "$(status_of "${KILLED_ID}")" == "approved" ]]; then
  ${MS} approvals approve "${KILLED_ID}" --yes >/dev/null
  [[ "$(queued SYNTHETIC-DRAFT-KILLED)" == "1" ]] || { echo "re-approving an approved but unqueued action should queue it once" >&2; exit 1; }
  if ${MS} approvals approve "${KILLED_ID}" --yes >/dev/null 2>&1; then
    echo "a third approve of a queued action should be refused" >&2; exit 1
  fi
  [[ "$(queued SYNTHETIC-DRAFT-KILLED)" == "1" ]] || { echo "the action was queued twice" >&2; exit 1; }
else
  echo "the killed approve did not get past the decision (status $(status_of "${KILLED_ID}")); the repair path was not exercised" >&2; exit 1
fi

# The repair only runs for an approval marked mid-queue (#77 review round 2).
decide_raw() {
  PROJECT_ROOT="${PROJECT_ROOT}" ID="$1" STATE="$2" npx tsx -e '
import { ApprovalStore } from "'"${PROJECT_ROOT}"'/packages/mindstone-core/src/index.ts";
new ApprovalStore().decide(process.env.ID, { status: "approved", decidedBy: "smoke", now: new Date().toISOString(), ...(process.env.STATE ? { queueState: process.env.STATE } : {}) });'
}
queue_raw() {
  PROJECT_ROOT="${PROJECT_ROOT}" ID="$1" TEXT="$2" npx tsx -e '
import { ConnectorDeliveryQueue } from "'"${PROJECT_ROOT}"'/packages/mindstone-core/src/index.ts";
new ConnectorDeliveryQueue("clitest").enqueueForApproval({ text: process.env.TEXT, chatId: "dm-clint" }, process.env.ID);'
}
# An approval from before queueState (delivered long ago, entry pruned) is never re-queued.
OLD_ID="$(propose SYNTHETIC-DRAFT-OLD)"
decide_raw "${OLD_ID}" ""
if ${MS} approvals approve "${OLD_ID}" --yes >/dev/null 2>&1; then
  echo "re-approving an old approval (no queueState) should be refused" >&2; exit 1
fi
[[ "$(queued SYNTHETIC-DRAFT-OLD)" == "0" ]] || { echo "an old approval was queued again" >&2; exit 1; }
# Killed after the entry was written but before it was marked queued: nothing is added.
WRITTEN_ID="$(propose SYNTHETIC-DRAFT-WRITTEN)"
decide_raw "${WRITTEN_ID}" queuing
queue_raw "${WRITTEN_ID}" SYNTHETIC-DRAFT-WRITTEN
written_out="$(${MS} approvals approve "${WRITTEN_ID}" --yes 2>&1)"
grep -q "Already queued" <<<"${written_out}" || { echo "expected 'Already queued': ${written_out}" >&2; exit 1; }
[[ "$(queued SYNTHETIC-DRAFT-WRITTEN)" == "1" ]] || { echo "an already-queued approval was queued twice" >&2; exit 1; }
if ${MS} approvals approve "${WRITTEN_ID}" --yes >/dev/null 2>&1; then
  echo "once marked queued, the approval should be refused" >&2; exit 1
fi
# Two repairs at once, released together from a held lock: queued once.
TWICE_ID="$(propose SYNTHETIC-DRAFT-TWICE)"
decide_raw "${TWICE_ID}" queuing
printf 'held-by-smoke' > "${QUEUE_LOCK}"
${MS} approvals approve "${TWICE_ID}" --yes >"${TEMP_RUNTIME}/twice-a.log" 2>&1 &
twice_a=$!
${MS} approvals approve "${TWICE_ID}" --yes >"${TEMP_RUNTIME}/twice-b.log" 2>&1 &
twice_b=$!
sleep 1
rm -f "${QUEUE_LOCK}"
wait "${twice_a}" || true; wait "${twice_b}" || true
[[ "$(queued SYNTHETIC-DRAFT-TWICE)" == "1" ]] || { echo "two concurrent repairs queued the draft $(queued SYNTHETIC-DRAFT-TWICE) times" >&2; cat "${TEMP_RUNTIME}"/twice-*.log >&2; exit 1; }
# The repair asks first, like any approve.
ASK_ID="$(propose SYNTHETIC-DRAFT-ASK)"
decide_raw "${ASK_ID}" queuing
if ask_out="$(${MS} approvals approve "${ASK_ID}" </dev/null 2>&1)"; then
  echo "a repair with no --yes and no terminal should be refused: ${ask_out}" >&2; exit 1
fi
[[ "$(queued SYNTHETIC-DRAFT-ASK)" == "0" ]] || { echo "the repair queued without confirmation" >&2; exit 1; }

# Hearth's round-3 race: a second approve while the first still waits for the
# lock must not repair it; when the first gives up, nothing is queued and a
# reject really stops it (#77 round 3).
RACE2_ID="$(propose SYNTHETIC-DRAFT-RACE2)"
printf 'held-by-smoke' > "${QUEUE_LOCK}"
( for _ in $(seq 1 16); do touch "${QUEUE_LOCK}" 2>/dev/null; sleep 0.5; done ) &
toucher_pid=$!
node "${PROJECT_ROOT}/packages/mindstone-cli/dist/index.js" approvals approve "${RACE2_ID}" --yes >"${TEMP_RUNTIME}/race2-first.log" 2>&1 &
first_pid=$!
sleep 2.5
if second_out="$(${MS} approvals approve "${RACE2_ID}" --yes 2>&1)"; then
  echo "a second approve repaired an action whose first approve was still running: ${second_out}" >&2; exit 1
fi
grep -q "still running" <<<"${second_out}" || { echo "expected 'still running': ${second_out}" >&2; exit 1; }
wait "${first_pid}" 2>/dev/null || true
kill "${toucher_pid}" 2>/dev/null || true; wait "${toucher_pid}" 2>/dev/null || true
rm -f "${QUEUE_LOCK}"
[[ "$(status_of "${RACE2_ID}")" == "pending" ]] || { echo "the first approve should have undone itself: $(cat "${TEMP_RUNTIME}/race2-first.log")" >&2; exit 1; }
[[ "$(queued SYNTHETIC-DRAFT-RACE2)" == "0" ]] || { echo "an undone approval left a queued send" >&2; exit 1; }
${MS} approvals reject "${RACE2_ID}" >/dev/null
[[ "$(queued SYNTHETIC-DRAFT-RACE2)" == "0" ]] || { echo "a rejected action is queued" >&2; exit 1; }
# A repair re-checks the approval under the queue lock: undone while the repair waited, nothing is queued.
RECHECK_ID="$(propose SYNTHETIC-DRAFT-RECHECK)"
decide_raw "${RECHECK_ID}" queuing
printf 'held-by-smoke' > "${QUEUE_LOCK}"
${MS} approvals approve "${RECHECK_ID}" --yes >"${TEMP_RUNTIME}/recheck.log" 2>&1 &
recheck_pid=$!
sleep 1
PROJECT_ROOT="${PROJECT_ROOT}" ID="${RECHECK_ID}" npx tsx -e '
import { ApprovalStore } from "'"${PROJECT_ROOT}"'/packages/mindstone-core/src/index.ts";
const store = new ApprovalStore(); const a = store.get(process.env.ID);
if (!store.undoApproval(a.id, a.decidedAt)) process.exit(1);'
rm -f "${QUEUE_LOCK}"
wait "${recheck_pid}" 2>/dev/null || true
[[ "$(queued SYNTHETIC-DRAFT-RECHECK)" == "0" ]] || { echo "a repair queued an approval that was undone while it waited: $(cat "${TEMP_RUNTIME}/recheck.log")" >&2; exit 1; }
grep -q "while it was being queued; nothing was queued" "${TEMP_RUNTIME}/recheck.log" || { echo "expected the repair to say the approval changed: $(cat "${TEMP_RUNTIME}/recheck.log")" >&2; exit 1; }
# A pending action that somehow has a queued send (a lost update) can't be "rejected" as if nothing were sent.
LOST_ID="$(propose SYNTHETIC-DRAFT-LOSTUPDATE)"
queue_raw "${LOST_ID}" SYNTHETIC-DRAFT-LOSTUPDATE
if lost_out="$(${MS} approvals reject "${LOST_ID}" 2>&1)"; then
  echo "rejecting an action whose send is queued should be refused: ${lost_out}" >&2; exit 1
fi
grep -q "already queued" <<<"${lost_out}" || { echo "expected 'already queued': ${lost_out}" >&2; exit 1; }

# Rejected while the confirm prompt is open: approving must not queue it.
command -v expect >/dev/null || { echo "smoke-connector-queue needs expect (install the expect package)" >&2; exit 1; }
RACE_ID="$(propose SYNTHETIC-DRAFT-RACE)"
cat > "${TEMP_RUNTIME}/approve-race.exp" <<EXP
set timeout 60
spawn ${MS} approvals approve ${RACE_ID}
expect "Approve this action now?"
exec -ignorestderr ${MS} approvals reject ${RACE_ID} --note owner-said-no
# The confirm is an arrow-key list that starts on "No": up to "Yes", then Enter.
send "\033\[A"
sleep 0.3
send "\r"
expect {
  eof {}
  timeout { puts "approve-race: the CLI never exited"; exit 99 }
}
catch wait result
exit [lindex \$result 3]
EXP
if race_out="$(expect "${TEMP_RUNTIME}/approve-race.exp" 2>&1)"; then
  echo "approving a draft rejected during the prompt should fail: ${race_out}" >&2; exit 1
fi
grep -q "already rejected" <<<"${race_out}" || { echo "expected an 'already rejected' refusal: ${race_out}" >&2; exit 1; }
[[ "$(queued SYNTHETIC-DRAFT-RACE)" == "0" ]] || { echo "a draft the owner rejected was queued for sending" >&2; exit 1; }
[[ "$(status_of "${RACE_ID}")" == "rejected" ]] || { echo "the rejection should stand" >&2; exit 1; }
echo "CLI approve assertions passed"

# The first approve re-checks the approval under the queue lock too (#91): an approval that changes
# while it waits for the lock (here written straight into the store) means nothing is queued.
RACE3_ID="$(propose SYNTHETIC-DRAFT-RACE3)"
printf 'held-by-smoke' > "${QUEUE_LOCK}"
( for _ in $(seq 1 16); do touch "${QUEUE_LOCK}" 2>/dev/null; sleep 0.5; done ) &
toucher_pid=$!
${MS} approvals approve "${RACE3_ID}" --yes >"${TEMP_RUNTIME}/race3.log" 2>&1 &
race3_pid=$!
for _ in $(seq 1 40); do [[ "$(status_of "${RACE3_ID}")" == approved ]] && break; sleep 0.1; done
[[ "$(status_of "${RACE3_ID}")" == approved ]] || { echo "control: the approve never recorded its decision while the queue was locked" >&2; exit 1; }
ACTIONS_FILE="${TEMP_RUNTIME}/mindstone/approvals/actions.json" ID="${RACE3_ID}" node -e '
const fs = require("fs"); const f = JSON.parse(fs.readFileSync(process.env.ACTIONS_FILE, "utf8"));
const a = f.actions.find((x) => x.id === process.env.ID); a.status = "rejected"; delete a.queueState; delete a.queuingBy;
fs.writeFileSync(process.env.ACTIONS_FILE, JSON.stringify(f, null, 2));'
kill "${toucher_pid}" 2>/dev/null || true; wait "${toucher_pid}" 2>/dev/null || true
rm -f "${QUEUE_LOCK}"
wait "${race3_pid}" 2>/dev/null || true
[[ "$(queued SYNTHETIC-DRAFT-RACE3)" == "0" ]] || { echo "an approve queued a send that changed while it waited: $(cat "${TEMP_RUNTIME}/race3.log")" >&2; exit 1; }
grep -q "while it was being queued; nothing was queued" "${TEMP_RUNTIME}/race3.log" || { echo "expected the approve to say the approval changed: $(cat "${TEMP_RUNTIME}/race3.log")" >&2; exit 1; }

# --- 4. Gateway: failed and empty runs post nothing ---
node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = {
  mode: "mock",
  defaultAgentId: "default",
  defaultModel: "mindstone/mock",
  mock: { responsePrefix: "Mock response", failWhenTextIncludes: "PLEASE-FAIL", emptyWhenTextIncludes: "PLEASE-SILENCE" },
};
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" } };
config.session = { mode: "per_surface" };
config.channels = { loopback: { enabled: true, allowedSenders: ["clint"], pollMs: 100 } };
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

./scripts/start-gateway.sh >${TEMP_RUNTIME}/gateway.log 2>&1 &
gateway_pid=$!
for _ in $(seq 1 20); do
  curl -s "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break
  sleep 0.5
done

SPOOL_DIR="${TEMP_RUNTIME}/mindstone/connectors/loopback"
INBOX="${SPOOL_DIR}/inbox.jsonl"
OUTBOX="${SPOOL_DIR}/outbox.jsonl"
mkdir -p "${SPOOL_DIR}"

printf '%s\n' '{"messageId":"f1","text":"PLEASE-FAIL in a DM","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${INBOX}"
printf '%s\n' '{"messageId":"f2","text":"PLEASE-FAIL in a group","senderId":"clint","chatId":"ops","chatType":"group","mentioned":true}' >> "${INBOX}"
printf '%s\n' '{"messageId":"s1","text":"PLEASE-SILENCE","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${INBOX}"
# A normal DM last: once its reply lands, the earlier three have been handled.
printf '%s\n' '{"messageId":"ok1","text":"hello","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${INBOX}"

for _ in $(seq 1 60); do
  grep -q '"inReplyToMessageId":"ok1"' "${OUTBOX}" 2>/dev/null && break
  sleep 0.25
done
grep -q '"inReplyToMessageId":"ok1"' "${OUTBOX}" || { echo "control reply never arrived" >&2; tail -30 ${TEMP_RUNTIME}/gateway.log >&2; exit 1; }
sleep 1
lines="$(grep -c . "${OUTBOX}")"
if [[ "${lines}" -ne 1 ]]; then
  echo "expected only the control reply in the outbox, got ${lines} line(s):" >&2
  cat "${OUTBOX}" >&2
  exit 1
fi
if grep -q 'not available' "${OUTBOX}"; then
  echo "a run error was posted into a chat" >&2
  exit 1
fi
# The turn whose model returned only whitespace (#260) is a failed turn: no assistant entry is stored
# for it, the transcript holds the failure, and the sender gets what a turn with no text always got: nothing.
grep -q 'the turn for message s1 ended with no text; nothing posted' "${TEMP_RUNTIME}/gateway.log" || { echo "a turn whose model returned no text was not logged as ended with no text" >&2; tail -30 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
TEMP_RUNTIME="${TEMP_RUNTIME}" node -e '
const fs = require("fs"), path = require("path");
const files = []; const walk = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) { const p = path.join(d, e.name); if (e.isDirectory()) walk(p); else if (p.endsWith(".jsonl")) files.push(p); } };
walk(process.env.TEMP_RUNTIME);
let failed = 0, answered = 0; const empty = [];
for (const file of files) for (const line of fs.readFileSync(file, "utf8").split("\n")) {
  if (!line.trim()) continue; let e; try { e = JSON.parse(line); } catch { continue; }
  if (e.role === "assistant" && typeof e.text === "string" && !e.text.trim()) empty.push(file);
  if (e.role === "assistant" && typeof e.text === "string" && e.text.includes("Mock response")) answered += 1;
  if (e.role === "event" && e.metadata && e.metadata.event === "routing_failed" && e.text === "the model returned no text") failed += 1;
}
if (empty.length) { console.error("an empty assistant reply was stored in " + empty.join(", ")); process.exit(1); }
if (failed !== 1) { console.error(failed + " failures recorded for the one turn whose model returned no text"); process.exit(1); }
if (answered < 1) { console.error("control: the answered turn has no stored reply, so the check above proves nothing"); process.exit(1); }
' || exit 1
# A reply the queue refuses is retried and still sent, and the failure is logged (#77 review round 2).
chmod 000 "${SPOOL_DIR}/queue.json"
printf '%s\n' '{"messageId":"r1","text":"hello again","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${INBOX}"
for _ in $(seq 1 40); do
  grep -q "could not queue a reply" "${TEMP_RUNTIME}/gateway.log" && break
  sleep 0.25
done
chmod 600 "${SPOOL_DIR}/queue.json"
grep -q "could not queue a reply" "${TEMP_RUNTIME}/gateway.log" || { echo "a refused enqueue was not logged" >&2; tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
for _ in $(seq 1 60); do
  grep -q '"inReplyToMessageId":"r1"' "${OUTBOX}" 2>/dev/null && break
  sleep 0.25
done
grep -q '"inReplyToMessageId":"r1"' "${OUTBOX}" || { echo "the refused reply was never sent after the queue recovered" >&2; tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
# Once queued, the retries stop: past the next retry (5 s) the reply is still there once.
sleep 7
[[ "$(grep -c '"inReplyToMessageId":"r1"' "${OUTBOX}")" == "1" ]] || { echo "a retried reply was queued more than once" >&2; exit 1; }
${MS} status 2>&1 | grep -q "queued on attempt" && { echo "a successful retry was recorded as the connector's error" >&2; exit 1; }
# Both failures stay visible to the owner: the transcripts record them.
failed_runs="$(cat "${TEMP_RUNTIME}"/mindstone/transcripts/*.jsonl | grep -c '"routing_failed"' || true)"
if [[ "${failed_runs}" -lt 2 ]]; then
  echo "expected 2 routing_failed transcript events, got ${failed_runs}" >&2
  exit 1
fi

# A corrupt queue is reported by the drain timer and status, and left where it is.
printf '{"entries": [' > "${SPOOL_DIR}/queue.json"
for _ in $(seq 1 40); do
  grep -q "delivery queue: .*unreadable" "${TEMP_RUNTIME}/gateway.log" && break
  sleep 0.25
done
grep -q "delivery queue: .*unreadable" "${TEMP_RUNTIME}/gateway.log" || { echo "an unreadable queue was not reported by the drain timer" >&2; tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
[[ -f "${SPOOL_DIR}/queue.json" ]] || { echo "a read-only path moved the corrupt queue aside" >&2; exit 1; }
${MS} status 2>&1 | grep -q "queue UNREADABLE" || { echo "mindstone status should show the queue as unreadable" >&2; ${MS} status >&2; exit 1; }

# Replies still waiting to be queued when the gateway stops are logged as LOST,
# and each reply's failures are logged, not merged (#77 round 3).
printf '{"entries": []}\n' > "${SPOOL_DIR}/queue.json"
chmod 000 "${SPOOL_DIR}/queue.json"
printf '%s\n' '{"messageId":"l1","text":"first while down","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${INBOX}"
printf '%s\n' '{"messageId":"l2","text":"second while down","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${INBOX}"
for _ in $(seq 1 60); do
  [[ "$(grep -c "could not queue a reply (attempt 1)" "${TEMP_RUNTIME}/gateway.log")" -ge 3 ]] && break
  sleep 0.25
done
kill -TERM "${gateway_pid}" 2>/dev/null; wait "${gateway_pid}" 2>/dev/null || true; unset gateway_pid
chmod 600 "${SPOOL_DIR}/queue.json"
[[ "$(grep -c "could not queue a reply (attempt 1)" "${TEMP_RUNTIME}/gateway.log")" -ge 3 ]] || { echo "each refused reply should be logged" >&2; tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
[[ "$(grep -c "was LOST: the gateway stopped" "${TEMP_RUNTIME}/gateway.log")" -ge 2 ]] || { echo "replies waiting at shutdown should be logged as LOST" >&2; tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }

# A reply queued on a retry is the queue's from then on: a stop while it is being sent does not log
# it as LOST (it is still queued and goes out on restart, so a manual re-send would double it) (#91).
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" PROJECT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { chmodSync } from "node:fs";
import { ConnectorDeliveryQueue } from "./packages/mindstone-core/src/index.ts";
import { enqueueConnectorReply, stopConfiguredConnectors } from "./packages/mindstone-gateway/src/index.ts";
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const logged: string[] = [];
const write = process.stderr.write.bind(process.stderr);
process.stderr.write = ((chunk: unknown, ...rest: unknown[]) => { logged.push(String(chunk)); return (write as (...a: unknown[]) => boolean)(chunk, ...rest); }) as typeof process.stderr.write;
const running = { connectorId: "lost-unit", handle: { stop: () => undefined }, inboundCount: 0, deniedCount: 0 };
const queue = new ConnectorDeliveryQueue("lost-unit");
queue.enqueue({ text: "seed", chatId: "c" });
// The first attempt is refused (the queue can't be read); the retry, 150 ms later, is accepted.
chmodSync(queue.path, 0o000);
let draining = false;
const never = new Promise<void>(() => undefined);
const first = enqueueConnectorReply("lost-unit", { text: "queued on the retry", chatId: "c" }, running as never, () => { draining = true; return never; }, [150]);
assert.equal(first, undefined, "the refused first attempt should not return the queue");
await sleep(50);
chmodSync(queue.path, 0o600);
for (let i = 0; i < 60 && !draining; i += 1) await sleep(25);
assert.equal(draining, true, "control: the retry never queued the reply and started the send");
assert.equal(queue.pending().filter((entry) => entry.message.text === "queued on the retry").length, 1, "control: the reply is not in the queue");
await stopConfiguredConnectors();
const lost = logged.filter((line) => line.includes("was LOST"));
assert.deepEqual(lost, [], "a reply that is queued and being sent was logged as LOST at stop: " + lost.join(" | "));
// A reply still waiting for its retry at stop is lost, and said so.
chmodSync(queue.path, 0o000);
enqueueConnectorReply("lost-unit", { text: "never queued", chatId: "c" }, running as never, () => never, [60_000]);
await stopConfiguredConnectors();
chmodSync(queue.path, 0o600);
assert.equal(logged.filter((line) => line.includes("was LOST: the gateway stopped")).length, 1, "a reply still waiting to be queued at stop should be logged as LOST once");
// A reply whose retry was refused too is still waiting, so a stop says it is lost.
chmodSync(queue.path, 0o000);
enqueueConnectorReply("lost-unit", { text: "refused twice", chatId: "c2" }, running as never, () => never, [50, 60_000]);
for (let i = 0; i < 80 && !logged.some((line) => line.includes("could not queue a reply (attempt 2)")); i += 1) await sleep(25);
assert.ok(logged.some((line) => line.includes("could not queue a reply (attempt 2)")), "control: the retry was never refused");
await stopConfiguredConnectors();
chmodSync(queue.path, 0o600);
assert.equal(logged.filter((line) => line.includes("was LOST: the gateway stopped")).length, 2, "a reply whose retry was refused should be logged as LOST at stop");
console.log("reply retry checks passed");
process.exit(0);
TS

echo "Connector queue smoke test passed."
