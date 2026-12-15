#!/usr/bin/env bash
# The upgraded install's skills note and trim (#462, part B).
#   N1. The note on an upgraded install: every built-in on but qa, with its last load and what lists it; the unused
#       suggestion: loaded in 30 days, listed by a persona the config can make answer or a workflow, or turned on in
#       30 days, is not unused; the rest is.
#   N2. Recording under 30 days: nothing is unused (unknown), and the note says from when it can tell.
#   N3. Unknown, never unused: a recent full-form turn, a usage write that failed, a persona or workflow that can't be
#       read, an audit log that can't be read, a usage record that can't be read, no record at all.
#   N4. A fresh install shows no note.
#   N5. The trim check: qa, an unknown id, a skill that isn't on, duplicates, an empty list and a stale etag are
#       refused; a valid list is tagged by whether each was unused.
#   N6. Closing the note (kept or trimmed) is for good.
#   N7. listedBy names every persona and workflow that lists a skill, but only one the config can make answer
#       counts as a use.
#   G.  On a gateway with an install upgraded from the 0.3.11 layout: GET /admin/skill-defaults; GET /admin/skills
#       carries listedBy; the trim and keep routes are Admin only and need the user id; the refusals come with the
#       note as it is now; the Admin turns off three never-used skills and exactly those go off (off by default, not
#       disabled, not uninstalled), each audited with the user and the reason; a persona-listed skill is tagged
#       admin_chose, and its persona still turns it on; Enable turns one back on; keep closes the note, and a Keep or trim
#       on a note closed since it was read is refused with the note.
#   T.  A terminal turn (mindstone chat) on the same install makes usage unknown: the note then suggests nothing.
#   I.  With signed identity enforced, an unsigned identity on GET, trim and keep is 401, and nothing changes.
# Binds gateway port base+144. Synthetic strings only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-defaults-note-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 144))"
cleanup() {
  local rc=$?
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP}"
  # bash 3.2 exits 0 through an EXIT trap after a parse error part-way down the file: only a run that reached its end passes.
  if [[ "${completed:-}" != 1 ]]; then echo "FAIL: the smoke stopped before its end" >&2; exit $(( rc == 0 ? 1 : rc )); fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP}/gateway.log" >&2 2>/dev/null || true; exit 1; }
cd "${PROJECT_ROOT}"
echo "== Skills note and trim smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

TEMP="${TEMP}" node --input-type=module <<'JS' || fail "units (see above)"
import fs from "node:fs";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
const bad = [];
const check = (label, ok, detail = "") => { if (!ok) bad.push(`${label}${detail ? `: ${detail}` : ""}`); };
try {
let n = 0;
const fresh = () => { n += 1; const d = path.join(process.env.TEMP, `u-${n}`); fs.mkdirSync(d, { recursive: true }); return d; };
const DAY = 86_400_000;
const NOW = Date.parse("2026-12-14T12:00:00Z");
const iso = (ms) => new Date(ms).toISOString();
const builtins = core.builtinMindStoneSkills();
const personaSkills = ["market-research", "proposal-writer", "deck-review", "deck-builder", "email-triage", "calendar-help", "meeting-notes", "deliverable-tracker", "assessment-plan", "findings-writeup", "exec-summary", "control-mapping", "policy-gap-review"];
/** The 0.3.11 layout: qa and the 13 persona skills installed and on; then this release's first start. */
const upgraded = () => {
  const dir = fresh();
  for (const id of ["qa", ...personaSkills]) { const b = builtins.find((s) => s.artifact.id === id); core.writeInstalledMindStoneSkill(dir, b.artifact, b.skillMarkdown ?? ""); }
  fs.writeFileSync(path.join(dir, "defaults-seeded.json"), JSON.stringify({ seeded: ["qa"] }));
  core.recordSkillDefaultsPolicy(dir);
  core.seedDefaultMindStoneSkills(dir, { loadOnDemand: true });
  return dir;
};
const usage = (dir, since) => { fs.mkdirSync(path.join(dir, ".usage"), { recursive: true }); fs.writeFileSync(path.join(dir, ".usage", "since.json"), JSON.stringify({ at: iso(since) })); };
const load = (dir, id, at) => fs.writeFileSync(path.join(dir, ".usage", `loaded-${id}.json`), JSON.stringify({ at: iso(at) }));
const listers = (extra = {}) => ({ bySkill: { "control-mapping": [{ kind: "persona", id: "grc-compliance-analyst", name: "GRC / Compliance Analyst" }], "deck-builder": [{ kind: "persona", id: "business-development", name: "Business Development Specialist" }], "exec-summary": [{ kind: "workflow", id: "board-report", name: "Board report" }], ...extra }, unreadable: [] });
const base = (dir, over = {}) => ({ skillsDir: dir, listers: listers(), referencedPersonaIds: new Set(["grc-compliance-analyst"]), turnedOnAt: new Map([["findings-writeup", iso(NOW - 3 * DAY)], ["meeting-notes", iso(NOW - 90 * DAY)]]), now: NOW, ...over });
const byId = (note) => Object.fromEntries(note.skills.map((s) => [s.id, s]));

// N1.
{
  const dir = upgraded();
  usage(dir, NOW - 40 * DAY);
  load(dir, "market-research", NOW - 2 * DAY);
  load(dir, "proposal-writer", NOW - 35 * DAY);
  const note = core.skillDefaultsNote(base(dir));
  const s = byId(note);
  check("N1 the note shows on an upgraded install", note.show === true && note.state === "open", JSON.stringify({ show: note.show, state: note.state }));
  check("N1 it lists the 13 built-ins on, not qa", JSON.stringify(note.skills.map((x) => x.id)) === JSON.stringify([...personaSkills].sort()), JSON.stringify(note.skills.map((x) => x.id)));
  check("N1 the marker's list", JSON.stringify(note.builtinsOnBefore) === JSON.stringify([...personaSkills].sort()));
  check("N1 usage is known", note.usage.known === true && note.usage.since === iso(NOW - 40 * DAY), JSON.stringify(note.usage));
  check("N1 loaded in 30 days is used", s["market-research"].unused === false && s["market-research"].reason === "loaded" && s["market-research"].lastLoad === iso(NOW - 2 * DAY));
  check("N1 loaded 35 days ago is unused", s["proposal-writer"].unused === true && s["proposal-writer"].lastLoad === iso(NOW - 35 * DAY));
  check("N1 listed by the active persona is used", s["control-mapping"].unused === false && s["control-mapping"].reason === "listed" && s["control-mapping"].listedBy[0].name === "GRC / Compliance Analyst");
  check("N1 listed by a workflow is used", s["exec-summary"].unused === false && s["exec-summary"].reason === "listed");
  check("N1 turned on in 30 days is used", s["findings-writeup"].unused === false && s["findings-writeup"].reason === "recently_on");
  check("N1 turned on long ago, never loaded, is unused", s["meeting-notes"].unused === true && s["meeting-notes"].lastLoad === null);
  check("N1 never loaded is unused", s["deck-review"].unused === true && s["deck-review"].lastLoad === null);
}
// N2.
{
  const dir = upgraded();
  usage(dir, NOW - 10 * DAY);
  const note = core.skillDefaultsNote(base(dir));
  check("N2 under 30 days, nothing is unused", note.skills.every((x) => x.unused === false && x.reason === "unknown"), JSON.stringify(note.skills.filter((x) => x.unused)));
  check("N2 and says why and from when", note.usage.known === false && note.usage.unknownReason === "too_soon" && note.usage.judgeableFrom === iso(NOW + 20 * DAY), JSON.stringify(note.usage));
  check("N2 the note still shows", note.show === true);
}
// N3.
{
  const cases = [
    ["a full-form turn in 30 days", "full_form", (dir) => fs.writeFileSync(path.join(dir, ".usage", "full-form.json"), JSON.stringify({ at: iso(NOW - 5 * DAY) })), {}],
    ["a usage write that failed", "write_failed", () => {}, { writeFailedAt: NOW - DAY }],
    ["a persona that can't be read", "listers_unreadable", () => {}, { listers: { ...listers(), unreadable: [{ kind: "persona", id: "broken" }] } }],
    ["an audit log that can't be read", "audit_unreadable", () => {}, { turnedOnAt: undefined }],
    ["a usage record that can't be read", "unreadable", (dir) => fs.writeFileSync(path.join(dir, ".usage", "loaded-deck-review.json"), "{ not json"), {}],
  ];
  for (const [why, reason, setup, over] of cases) {
    const dir = upgraded();
    usage(dir, NOW - 40 * DAY);
    setup(dir);
    const note = core.skillDefaultsNote(base(dir, over));
    check(`N3 ${why} is unknown, never unused`, note.usage.known === false && note.usage.unknownReason === reason && note.skills.every((x) => !x.unused), JSON.stringify(note.usage));
  }
  const none = upgraded();
  check("N3 no record at all is unknown", core.skillDefaultsNote(base(none)).usage.unknownReason === "not_recorded");
  // A usage folder that can't be written, on a fresh process (no failure in memory): probed, so unknown.
  const ro = upgraded();
  usage(ro, NOW - 40 * DAY);
  fs.chmodSync(path.join(ro, ".usage"), 0o500);
  try {
    const n = core.skillDefaultsNote(base(ro));
    check("N3 a usage folder that can't be written is unknown, after a restart too", n.usage.known === false && n.usage.unknownReason === "write_failed" && n.skills.every((x) => !x.unused), JSON.stringify(n.usage));
  } finally {
    fs.chmodSync(path.join(ro, ".usage"), 0o700);
  }
  const failed = upgraded();
  usage(failed, NOW - 40 * DAY);
  fs.writeFileSync(path.join(failed, ".usage", "write-failed.json"), JSON.stringify({ at: iso(NOW - 10 * DAY) }));
  check("N3 a write that failed in the last 30 days, kept on disk, is unknown", core.skillDefaultsNote(base(failed)).usage.unknownReason === "write_failed");
  fs.writeFileSync(path.join(failed, ".usage", "write-failed.json"), JSON.stringify({ at: iso(NOW - 31 * DAY) }));
  check("N3 one before the window doesn't count", core.skillDefaultsNote(base(failed)).usage.known === true);
  const old = upgraded();
  usage(old, NOW - 40 * DAY);
  fs.writeFileSync(path.join(old, ".usage", "full-form.json"), JSON.stringify({ at: iso(NOW - 31 * DAY) }));
  check("N3 a full-form turn before the window doesn't count", core.skillDefaultsNote(base(old)).usage.known === true);
}
// N4.
{
  const dir = fresh();
  core.recordSkillDefaultsPolicy(dir);
  core.seedDefaultMindStoneSkills(dir, { loadOnDemand: true });
  const note = core.skillDefaultsNote(base(dir));
  check("N4 a fresh install shows no note", note.show === false && note.skills.length === 0 && note.builtinsOnBefore.length === 0, JSON.stringify(note));
  core.setMindStoneSkillDisabled(dir, "deck-review", false);
  check("N4 not even once an Admin turns a skill on", core.skillDefaultsNote(base(dir)).show === false);
}
// N5.
{
  const dir = upgraded();
  usage(dir, NOW - 40 * DAY);
  const note = core.skillDefaultsNote(base(dir));
  const trim = (skills, etag = note.etag) => core.checkSkillDefaultsTrim(note, { skills, etag });
  check("N5 qa is refused", trim(["qa"]).ok === false && trim(["qa"]).code === "default_skill" && trim(["qa"]).status === 400);
  check("N5 an unknown id is refused", trim(["nope"]).code === "not_on" && trim(["nope"]).status === 409);
  check("N5 a skill that isn't on is refused", trim(["integration-builder"]).code === "not_on");
  check("N5 duplicates are refused", trim(["deck-review", "deck-review"]).code === "invalid");
  check("N5 an empty list is refused", trim([]).code === "invalid" && core.checkSkillDefaultsTrim(note, { etag: note.etag }).code === "invalid");
  check("N5 no etag is refused", core.checkSkillDefaultsTrim(note, { skills: ["deck-review"] }).code === "invalid");
  check("N5 a stale etag is refused", trim(["deck-review"], '"stale"').code === "state_changed" && trim(["deck-review"], '"stale"').status === 409);
  const ok = trim(["deck-review", "control-mapping"]);
  check("N5 a valid list is tagged", ok.ok && JSON.stringify(ok.skills) === JSON.stringify([{ id: "deck-review", unused: true }, { id: "control-mapping", unused: false }]), JSON.stringify(ok));
  load(dir, "deck-review", NOW - DAY);
  check("N5 the etag changes when a skill is loaded since", core.skillDefaultsNote(base(dir)).etag !== note.etag);
  // Kept (or trimmed) elsewhere: a trim from a list read before is refused, whatever its etag.
  const open = core.skillDefaultsNote(base(dir));
  core.closeSkillDefaultsNote(dir, "kept");
  const kept = core.skillDefaultsNote(base(dir));
  check("N5 the etag changes when the note is closed", kept.etag !== open.etag && kept.state === "kept");
  const late = core.checkSkillDefaultsTrim(kept, { skills: ["proposal-writer"], etag: kept.etag });
  check("N5 a closed note refuses a trim", late.ok === false && late.code === "note_closed" && late.status === 409, JSON.stringify(late));
  // An Admin's own skill under a built-in's id is not a built-in that is on: never listed, never trimmed.
  const shadow = upgraded();
  usage(shadow, NOW - 40 * DAY);
  core.writeInstalledMindStoneSkill(shadow, { id: "deck-review", label: "My deck review", description: "Mine", whenToUse: ["mine"], outputs: [], safetyNotes: [], origin: "custom" }, "MINE");
  const sn = core.skillDefaultsNote(base(shadow));
  check("N5 an Admin's own skill under a built-in's id isn't listed", !sn.skills.some((x) => x.id === "deck-review"));
  check("N5 and a trim of it is refused", core.checkSkillDefaultsTrim(sn, { skills: ["deck-review"], etag: sn.etag }).code === "not_on");
}
// N6.
{
  const dir = upgraded();
  core.closeSkillDefaultsNote(dir, "kept");
  const note = core.skillDefaultsNote(base(dir));
  check("N6 kept closes the note", note.state === "kept" && note.show === false);
  core.recordSkillDefaultsPolicy(dir);
  check("N6 for good", core.skillDefaultsNote(base(dir)).state === "kept");
  const fresh2 = fresh();
  let threw = false;
  try { core.closeSkillDefaultsNote(fresh2, "kept"); } catch { threw = true; }
  check("N6 no marker, no note to close", threw);
}
// N7.
{
  const dir = upgraded();
  usage(dir, NOW - 40 * DAY);
  const s = byId(core.skillDefaultsNote(base(dir)));
  check("N7 an inactive persona's listing is named", s["deck-builder"].listedBy.some((x) => x.name === "Business Development Specialist"));
  check("N7 but isn't a use", s["deck-builder"].unused === true);
}
} catch (error) {
  bad.push(`the units threw: ${error?.stack ?? error}`);
}
if (bad.length) { console.error(bad.map((b) => `FAIL ${b}`).join("\n")); process.exit(1); }
console.log("units ok");
JS

# --- G. A gateway on an install upgraded from the 0.3.11 layout.
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP}/upgraded"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent"
export NOTE_TOKEN="skill-note-smoke-service-token" NOTE_ADMIN_TOKEN="skill-note-smoke-admin-token"
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"
./scripts/init-runtime.sh >"${TEMP}/init.log"
node --input-type=module <<'JS' || fail "G setting up the 0.3.11 layout"
import fs from "node:fs";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const configPath = `${root}/mindstone/config.json`;
const c = JSON.parse(fs.readFileSync(configPath, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "NOTE_TOKEN" }, admin: { tokenEnv: "NOTE_ADMIN_TOKEN" } };
c.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock" };
c.personas = { active: "grc-compliance-analyst" };
fs.writeFileSync(configPath, JSON.stringify(c, null, 2));
const p = core.runtimePathsFromEnv();
const skills = core.skillsDirFromConfig(c, p);
const personas = core.personasDirFromConfig(c, p);
const builtins = core.builtinMindStoneSkills();
const personaSkills = [...new Set(core.builtinPersonaIds().flatMap((id) => core.loadMindStonePersona(core.builtinPersonasDir(), id).persona.skills))].filter((id) => id !== "qa");
for (const id of ["qa", ...personaSkills]) { const b = builtins.find((s) => s.artifact.id === id); core.writeInstalledMindStoneSkill(skills, b.artifact, b.skillMarkdown ?? ""); }
fs.writeFileSync(path.join(skills, "defaults-seeded.json"), JSON.stringify({ seeded: ["qa"] }));
// The built-in personas, as 0.3.11 added them (their skills are already there, so nothing more is installed).
core.seedDefaultMindStonePersonas(personas, { skillsDir: skills, loadOnDemand: true });
JS
./scripts/start-gateway.sh >"${TEMP}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; kill -0 "${gateway_pid}" 2>/dev/null || break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
const bad = [];
const check = (label, ok, detail = "") => { if (!ok) bad.push(`${label}${detail ? `: ${detail}` : ""}`); };
const p = core.runtimePathsFromEnv();
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const skills = core.skillsDirFromConfig(JSON.parse(fs.readFileSync(configPath, "utf8")), p);
const auditPath = path.join(p.dataDir, "admin", "audit.jsonl");
const headers = (role = "admin", user = "smoke-admin") => ({ authorization: `Bearer ${process.env.NOTE_TOKEN}`, "x-mindstone-admin-token": process.env.NOTE_ADMIN_TOKEN, "content-type": "application/json", ...(role ? { "x-mindstone-user-role": role } : {}), ...(user ? { "x-mindstone-user-id": user } : {}) });
const api = async (method, route, body, h = headers()) => { const res = await fetch(`${process.env.BASE}${route}`, { method, headers: h, ...(body ? { body: JSON.stringify(body) } : {}) }); return { status: res.status, body: await res.json() }; };
const DAY = 86_400_000;
// Recording started 40 days ago; market-research was loaded two days ago.
fs.writeFileSync(path.join(skills, ".usage", "since.json"), JSON.stringify({ at: new Date(Date.now() - 40 * DAY).toISOString() }));
fs.writeFileSync(path.join(skills, ".usage", "loaded-market-research.json"), JSON.stringify({ at: new Date(Date.now() - 2 * DAY).toISOString() }));

// An install from the CLI (#462: it writes the audit log too) counts as turned on lately.
fs.appendFileSync(auditPath, `${JSON.stringify({ at: new Date().toISOString(), userId: "cli", via: "cli", action: "skill_installed", skill: "exec-summary" })}\n`);
// G1. The note.
let got = await api("GET", "/admin/skill-defaults");
let note = got.body.note;
const s = (id) => note.skills.find((x) => x.id === id);
check("G1 the note shows, with the 13", got.status === 200 && note.show === true && note.skills.length === 13 && note.usage.known === true, JSON.stringify({ status: got.status, show: note?.show, n: note?.skills?.length, usage: note?.usage }));
check("G1 the loaded skill is used, with its last load", s("market-research")?.unused === false && s("market-research")?.reason === "loaded" && Boolean(s("market-research")?.lastLoad), JSON.stringify(s("market-research")));
check("G1 the active persona's skills are used and say which persona", s("control-mapping")?.unused === false && s("control-mapping")?.reason === "listed" && s("control-mapping")?.listedBy.some((l) => l.name === "GRC / Compliance Analyst"), JSON.stringify(s("control-mapping")));
check("G1 a never-loaded skill is unused", s("deck-review")?.unused === true && s("deck-review")?.lastLoad === null, JSON.stringify(s("deck-review")));
check("G1 a skill installed from the CLI lately is used", s("exec-summary")?.unused === false && s("exec-summary")?.reason === "recently_on", JSON.stringify(s("exec-summary")));
check("G1 a Console User can't read it", (await api("GET", "/admin/skill-defaults", undefined, headers("user", "smoke-user"))).status === 403);
const rows = (await api("GET", "/admin/skills")).body.skills;
check("G2 GET /admin/skills carries listedBy", rows.find((r) => r.source === "installed" && r.id === "control-mapping")?.listedBy?.some((l) => l.kind === "persona" && l.name === "GRC / Compliance Analyst"), JSON.stringify(rows.find((r) => r.id === "control-mapping")));

// G3. Who may trim.
const three = ["deck-review", "meeting-notes", "assessment-plan"];
check("G3 a Console User can't trim", (await api("POST", "/admin/skill-defaults/trim", { skills: three, etag: note.etag }, headers("user", "smoke-user"))).status === 403);
check("G3 a write needs the user id", (await api("POST", "/admin/skill-defaults/trim", { skills: three, etag: note.etag }, headers("admin", ""))).status === 400);
// G4. Refusals, with the note as it is now.
got = await api("POST", "/admin/skill-defaults/trim", { skills: ["qa"], etag: note.etag });
check("G4 qa is refused", got.status === 400 && got.body.code === "default_skill", JSON.stringify(got));
got = await api("POST", "/admin/skill-defaults/trim", { skills: ["deck-review", "nope"], etag: note.etag });
check("G4 an unknown id is refused, with the note", got.status === 409 && got.body.code === "not_on" && got.body.note?.skills?.length === 13, JSON.stringify(got).slice(0, 300));
got = await api("POST", "/admin/skill-defaults/trim", { skills: three, etag: '"stale"' });
check("G4 a stale etag is refused, with the note", got.status === 409 && got.body.code === "state_changed" && got.body.note?.etag === note.etag, JSON.stringify(got).slice(0, 300));
check("G4 nothing changed", core.resolveTurnMindStoneSkills(skills).skills.length === 14);

// G5. The gate's leg: three never-used skills, checked and confirmed; exactly those go off.
const onBefore = core.resolveTurnMindStoneSkills(skills).skills.map((x) => x.id);
got = await api("POST", "/admin/skill-defaults/trim", { skills: three, etag: note.etag });
check("G5 the trim succeeds", got.status === 200 && JSON.stringify(got.body.turnedOff) === JSON.stringify(three.map((id) => ({ id, reason: "unused_30_days" }))), JSON.stringify(got.body).slice(0, 400));
const onAfter = core.resolveTurnMindStoneSkills(skills).skills.map((x) => x.id);
check("G5 exactly those three go off", JSON.stringify(onAfter) === JSON.stringify(onBefore.filter((id) => !three.includes(id))), `${onBefore} -> ${onAfter}`);
const list = core.readDisabledMindStoneSkills(skills);
check("G5 off by default, not disabled, not uninstalled", list.ok && three.every((id) => list.offByDefault.has(id) && !list.ids.has(id) && fs.existsSync(path.join(skills, id, "skill.json"))), JSON.stringify(list.ok ? { off: [...list.offByDefault], dis: [...list.ids] } : list));
const audit = fs.readFileSync(auditPath, "utf8");
check("G5 each is audited with who and why", three.every((id) => audit.includes(`"userId":"smoke-admin","action":"skill_turned_off","skill":"${id}","reason":"unused_30_days","offByDefault":true`)), audit.slice(-800));
check("G5 the note is closed", got.body.note?.state === "trimmed" && got.body.note?.show === false);

// G5b. A second tab's trim, read before the first one's: the note is closed, so it is refused and nothing changes.
const listBefore = fs.readFileSync(path.join(skills, "disabled.json"), "utf8");
got = await api("POST", "/admin/skill-defaults/trim", { skills: ["email-triage"], etag: note.etag });
check("G5 a trim after the note closed is refused, with the note", got.status === 409 && got.body.code === "note_closed" && got.body.note?.state === "trimmed", JSON.stringify(got).slice(0, 300));
check("G5 and nothing changes", fs.readFileSync(path.join(skills, "disabled.json"), "utf8") === listBefore);
// And a Keep from that tab: refused too, with the note, and the note stays trimmed (Keep never rewrites a closed note).
const trimmedMarker = fs.readFileSync(path.join(skills, "defaults-policy.json"), "utf8");
got = await api("POST", "/admin/skill-defaults/keep", {});
check("G5 a Keep after the note closed is refused, with the note", got.status === 409 && got.body.code === "note_closed" && got.body.note?.state === "trimmed", JSON.stringify(got).slice(0, 300));
check("G5 and the note stays trimmed", fs.readFileSync(path.join(skills, "defaults-policy.json"), "utf8") === trimmedMarker && !fs.readFileSync(auditPath, "utf8").includes('"action":"skill_defaults_note_kept"'));

// G6. A persona-listed skill, chosen by the Admin (the note opened again for this test).
const markerPath = path.join(skills, "defaults-policy.json");
const reopened = JSON.parse(fs.readFileSync(markerPath, "utf8"));
delete reopened.note;
fs.writeFileSync(markerPath, JSON.stringify(reopened, null, 2));
note = (await api("GET", "/admin/skill-defaults")).body.note;
got = await api("POST", "/admin/skill-defaults/trim", { skills: ["control-mapping"], etag: note.etag });
check("G6 a persona-listed skill is tagged admin_chose", got.status === 200 && got.body.turnedOff?.[0]?.reason === "admin_chose" && fs.readFileSync(auditPath, "utf8").includes('"skill":"control-mapping","reason":"admin_chose"'), JSON.stringify(got.body).slice(0, 300));
check("G6 and its persona still turns it on", core.resolveTurnMindStoneSkills(skills, ["control-mapping", "policy-gap-review", "qa"]).skills.some((x) => x.id === "control-mapping") && !core.resolveTurnMindStoneSkills(skills).skills.some((x) => x.id === "control-mapping"));

// G7. One click back on.
check("G7 control: advanced settings", (await api("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" })).status === 200);
check("G7 Enable turns a trimmed skill back on", (await api("POST", "/admin/skills/deck-review/enable")).status === 200 && core.resolveTurnMindStoneSkills(skills).skills.some((x) => x.id === "deck-review"));

// G8. Keep closes the note for good; a trim from a list read before it is then refused; with no marker there is nothing
// to close. (G6's trim closed the note: it is opened again for this test.)
const again = JSON.parse(fs.readFileSync(markerPath, "utf8"));
delete again.note;
fs.writeFileSync(markerPath, JSON.stringify(again, null, 2));
const beforeKeep = (await api("GET", "/admin/skill-defaults")).body.note;
got = await api("POST", "/admin/skill-defaults/keep", {});
check("G8 keep closes the note", got.status === 200 && got.body.note?.state === "kept" && got.body.note?.show === false && fs.readFileSync(auditPath, "utf8").includes('"action":"skill_defaults_note_kept"'), JSON.stringify(got.body).slice(0, 300));
const keptList = fs.readFileSync(path.join(skills, "disabled.json"), "utf8");
const keptMarker = fs.readFileSync(markerPath, "utf8");
const secondKeep = await api("POST", "/admin/skill-defaults/keep", {});
check("G8 a second Keep is refused, with the note", secondKeep.status === 409 && secondKeep.body.code === "note_closed" && secondKeep.body.note?.state === "kept" && fs.readFileSync(markerPath, "utf8") === keptMarker, JSON.stringify(secondKeep).slice(0, 300));
const stale = await api("POST", "/admin/skill-defaults/trim", { skills: ["email-triage"], etag: beforeKeep.etag });
check("G8 after Keep, a trim from the list read before is refused", stale.status === 409 && stale.body.code === "note_closed" && stale.body.note?.state === "kept", JSON.stringify(stale).slice(0, 300));
check("G8 and turns nothing off", fs.readFileSync(path.join(skills, "disabled.json"), "utf8") === keptList && core.resolveTurnMindStoneSkills(skills).skills.some((x) => x.id === "email-triage"));
const marker = markerPath;
fs.renameSync(marker, `${marker}.aside`);
got = await api("POST", "/admin/skill-defaults/keep", {});
check("G8 no marker: nothing to close, with the note", got.status === 409 && got.body.code === "no_note" && typeof got.body.note === "object" && got.body.note !== null && got.body.note.show === false, JSON.stringify(got));
fs.renameSync(`${marker}.aside`, marker);

if (bad.length) { console.error(bad.map((b) => `FAIL ${b}`).join("\n")); process.exit(1); }
console.log("gateway ok");
JS
# --- T. A terminal turn makes usage unknown: `mindstone chat` on the same install carries skills in full and writes the
# full-form marker (part A), and the note then suggests nothing.
BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module -e '
const r = await fetch(process.env.BASE + "/admin/skill-defaults", { headers: { authorization: "Bearer " + process.env.NOTE_TOKEN, "x-mindstone-admin-token": process.env.NOTE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" } });
const note = (await r.json()).note;
if (!note.usage.known || !note.skills.some((s) => s.unused)) { console.error("control: before the terminal turn, some skill should be suggested: " + JSON.stringify(note.usage)); process.exit(1); }' || fail "T control"
./scripts/mindstone chat --once "a terminal question" --json >"${TEMP}/terminal.json" 2>"${TEMP}/terminal.err" < /dev/null || { cat "${TEMP}/terminal.err" >&2; fail "T the terminal turn failed"; }
BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module -e '
const r = await fetch(process.env.BASE + "/admin/skill-defaults", { headers: { authorization: "Bearer " + process.env.NOTE_TOKEN, "x-mindstone-admin-token": process.env.NOTE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" } });
const note = (await r.json()).note;
if (note.usage.known !== false || note.usage.unknownReason !== "full_form" || note.skills.some((s) => s.unused)) { console.error("FAIL T after a terminal turn, usage is unknown and nothing is suggested: " + JSON.stringify({ usage: note.usage, unused: note.skills.filter((s) => s.unused).map((s) => s.id) })); process.exit(1); }' || fail "T after a terminal turn, usage is unknown and nothing is suggested"
echo "terminal ok"

# --- I. Signed identity (#394) on the new routes: with enforcement on (a Console public key on the gateway host), an
# admin request that names a user without a signature is refused with 401, and nothing changes.
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; gateway_pid=""
node --input-type=module -e '
import fs from "node:fs";
const vectors = JSON.parse(fs.readFileSync("scripts/fixtures/identity-signature-vectors.json", "utf8"));
const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...c.gateway, consoleIdentity: { publicKeys: [vectors.keys.A.publicKey] } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
./scripts/start-gateway.sh >"${TEMP}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; kill -0 "${gateway_pid}" 2>/dev/null || break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "I the gateway did not start with signed identity on"
BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "I signed identity (see above)"
import fs from "node:fs";
import path from "node:path";
import * as core from "./packages/mindstone-core/dist/index.js";
const p = core.runtimePathsFromEnv();
const skills = core.skillsDirFromConfig(core.loadMindStoneConfig(core.resolveConfigPath(process.env, p)).config, p);
const audit = path.join(p.dataDir, "admin", "audit.jsonl");
const before = { list: fs.readFileSync(path.join(skills, "disabled.json"), "utf8"), marker: fs.readFileSync(path.join(skills, "defaults-policy.json"), "utf8"), turnedOff: (fs.readFileSync(audit, "utf8").match(/skill_turned_off/g) ?? []).length };
const headers = { authorization: `Bearer ${process.env.NOTE_TOKEN}`, "x-mindstone-admin-token": process.env.NOTE_ADMIN_TOKEN, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" };
const bad = [];
for (const [route, body] of [["/admin/skill-defaults/trim", { skills: ["email-triage"], etag: "\"any\"" }], ["/admin/skill-defaults/keep", {}]]) {
  const res = await fetch(`${process.env.BASE}${route}`, { method: "POST", headers, body: JSON.stringify(body) });
  const json = await res.json();
  if (res.status !== 401 || json.code !== "identity_signature_required") bad.push(`I an unsigned identity on ${route} should be 401 identity_signature_required: ${res.status} ${JSON.stringify(json)}`);
}
const get = await fetch(`${process.env.BASE}/admin/skill-defaults`, { headers });
if (get.status !== 401) bad.push(`I an unsigned identity on GET /admin/skill-defaults should be 401: ${get.status}`);
const after = { list: fs.readFileSync(path.join(skills, "disabled.json"), "utf8"), marker: fs.readFileSync(path.join(skills, "defaults-policy.json"), "utf8"), turnedOff: (fs.readFileSync(audit, "utf8").match(/skill_turned_off/g) ?? []).length };
if (JSON.stringify(after) !== JSON.stringify(before)) bad.push("I nothing changes after the refused requests: " + JSON.stringify({ before, after }));
if (bad.length) { console.error(bad.map((b) => `FAIL ${b}`).join("\n")); process.exit(1); }
console.log("signed identity ok");
JS

completed=1
echo "PASS: the upgraded install's note lists the built-ins on with their use, unknown is never unused, and the Admin's trim turns off exactly the chosen skills, audited"
