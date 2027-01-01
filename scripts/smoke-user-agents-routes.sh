#!/usr/bin/env bash
set -euo pipefail

# A User's own agents through /user/agents (#391, second slice, part b). Non-live: a local model stub, no model is ever called.
#   UR1 the index writer: version 2 written whole (temp file and rename, 0600) under its lock; a version 1 file's
#       entries carried forward and still read; an entry the reader leaves out kept; a file in an unknown version, one
#       that isn't JSON, an index.json link and an agents folder link refused with nothing written
#   UR2 new ids: ua- and 12 letters and digits; never a config agent id, an index id or anything already in the agents
#       folder (a folder, a dangling link, another case); the doctor's list of folders with no record; an agent's
#       folder found by its exact name (agentFolder): a listing with the name in another case refused, with or without
#       the exact one (the rule alone, so it holds on every disk); removing an agent's folder never takes a folder or a
#       link of another case; spellings this disk treats as the agent's name ("ß", "ẞ", "ſ", "ﬁ"; probed per pair) in
#       its place: the store refused where the disk folds them, and on every disk that folder is never read, written
#       into or removed; a name in another normalization form refused; a create that fails after its mkdir removes the
#       folder it made, never an entry of another case
#   UR3 the models a User may choose: routing.defaultModel alone with no list; a list's members the install can run;
#       none (readably) with neither, or with a list that can't be read; never every model
#   UR4 fields: names, etags, the cap setting and its validation
#   UR6 who is asking, as the gateway gives it to the routes (userApiDeps): read from the identity check's record
#       (#394), never the raw headers, even where the two differ
#   Signed identity (#394): with Users' agents on, the gateway always enforces it. The gateway gets the public key of a
#   test Console key pair this run makes, and every request below that names a user is signed as the Console signs it
#   (scripts/lib/sign-identity.mjs): the chat scope on the two OpenAI turn routes and /v1/models, the request scope
#   everywhere else, the /user routes included. A request with no identity headers is the install caller.
#   GR0 the /user routes need a signed identity: unsigned headers (a User's and an Admin's) on every route get 401
#       identity_signature_required and never an agent, with nothing changed; a header changed after signing gets 401
#       identity_signature_invalid and a chat-scope signature gets 403 identity_signature_scope, each on every route,
#       as a User and as an Admin
#   GR1 two Users: create, list, rename, purpose, Ranked Recall, delete; files and modes on disk; each sees only their
#       own; a created agent answers its owner only; the default store is unchanged by all of it
#   GR2 refusals: each code, readable; another User's id, an unknown, a removed and a malformed id get the same 404
#       bytes, with nothing changed; an owner key in the body is ignored; a signed user id ending in 0xA0 is refused on
#       the routes and on a turn; the routes off, without the admin credential, and without a user (the install caller)
#   GR3 the cap: 5 and the readable refusal; ten creates at once make 5; multiUser.maxAgentsPerUser; the index lock held
#   GR4 the model: only the allowed choice offered; another refused; fixed after creation (the route and the turn);
#       with the install's list (routing.availableModels), a model outside it refused (another case or a padded id
#       included: compared exactly) and one in it accepted; an agent alias is never offered (UR3);
#       no routing.defaultModel and no list refuses creation readably
#   GR4c a mindstone/ id is never a User agent's model: on mock routing, with the install's list holding a model, an id
#       that names no agent yet (mindstone/later-agent) and a configured agent's alias, neither id is offered and a
#       create with either is refused with its own sentence; an Admin then makes Later Agent (id later-agent), and no
#       User agent's stored model is mindstone/later-agent
#   GR5 links: an index.json link and an agents folder link refuse creation, with nothing written through them
#   GR6 removing an agent while it answers is refused; afterwards its folder and record are gone and its id is a 404
#   GR7 an Admin owns a ua- agent: only that Admin reaches it; the install caller has no User agents
#   GR8 the owner's approvals queue: an agent's memory proposals, its owner's only; approving writes into its own
#       memory folder (never through a link), notes the decision in its own store, and indexes it there
#   GR9 a version 1 index on disk: its agent is listed and answers after the first write makes the file version 2
#   GR10 the audit log: ids only, never a name or a purpose
#   GR11b a User agent whose name the agents folder holds only in another case: the doctor's multiUser.caseTwins line
#       names it; a removal is a 404 with nothing removed; one already marked never finishes and never says to send
#       it again; once the entry is back, the owner's retry finishes it
#   Binds gateway port base+130 (serialize per smoke protocol); starts a local model stub on a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes-units.XXXXXX")"
OUTSIDE="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes-outside.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 130))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
# Without MINDSTONE_SMOKE_PORT_BASE, refuse to start when something already listens on the default gateway port:
# another smoke on the same default would take this one's requests, or this one would take its.
if [[ -z "${MINDSTONE_SMOKE_PORT_BASE:-}" ]] && (exec 3<>"/dev/tcp/127.0.0.1/${GATEWAY_PORT}") 2>/dev/null; then
  echo "FAIL: port ${GATEWAY_PORT} is already in use; set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2
  exit 1
fi

cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  # SMOKE_KEEP=1: the runtime and logs are kept, for a failure to be read.
  # A check that failed half way can leave a folder it made read-only (GR4b, GR6c, GR12a): writable again first, so it goes.
  if [[ "${SMOKE_KEEP:-}" == "1" ]]; then echo "kept: ${TEMP_RUNTIME}" >&2; else chmod -R u+w "${TEMP_RUNTIME}" "${UNIT_DIR}" "${OUTSIDE}" 2>/dev/null || true; rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}" "${OUTSIDE}"; fi
}
# The exit status survives the trap: macOS bash 3.2 exits 0 after an unbound-variable error in a script with an EXIT
# trap, so a run that didn't reach its last line is a failure here unless it already exited non-zero.
trap 'status=$?; cleanup; if [[ "${status}" -eq 0 && "${SMOKE_REACHED_END:-}" != "1" ]]; then echo "User agent routes smoke stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export UR_GATEWAY_TOKEN="user-agent-routes-gateway-${RAND}"
export UR_ADMIN_TOKEN="user-agent-routes-admin-${RAND}"

cd "${PROJECT_ROOT}"
echo "== User agent routes smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE OUTSIDE

# --- UR1 to UR4: units, against the sources ---
cat >"${UNIT_DIR}/units.mts" <<'TS'
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const api = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/user-api.ts");
const F = (group: string, what: string) => { console.error(`FAIL ${group}: ${what}`); process.exit(1); };
const throwsCode = (run: () => unknown): string | undefined => { try { run(); return undefined; } catch (error) { return (error as { code?: string }).code ?? (error as Error).message; } };

const base = process.env.UNIT_DIR + "/u";
process.env.MINDSTONE_AGENT_ROOT = base + "/root";
process.env.MINDSTONE_AGENT_RUNTIME_DIR = base + "/rt";
const D = core.runtimePathsFromEnv().dataDir;
mkdirSync(D, { recursive: true });
const indexPath = join(D, "agents", "index.json");
const raw = () => JSON.parse(readFileSync(indexPath, "utf8"));
const record = (id: string, extra: Record<string, unknown> = {}) => ({ id, ownerKey: "console:one", name: `Agent ${id}`, description: "", model: "stub/chat", rankedRecall: true, createdAt: "2026-12-11T00:00:00Z", updatedAt: "2026-12-11T00:00:00Z", ...extra });
const add = (id: string) => core.updateUserAgentIndex(D, (draft: { entries: unknown[] }) => { draft.entries.push(core.userAgentIndexEntry(record(id))); return { result: undefined, write: true }; });

// UR1: the writer.
if (core.userAgentsFolder(D) !== join(D, "agents") || (statSync(join(D, "agents")).mode & 0o777) !== 0o700) F("UR1", "the agents folder was not made, mode 0700");
const BAD = { id: "Not-An-Id", note: "kept" };
writeFileSync(indexPath, JSON.stringify({ version: 1, agents: [{ id: "ua-old1", ownerKey: "console:one", name: "Old", createdAt: "2026-01-01T00:00:00Z" }, BAD] }));
add("ua-new1");
{
  const file = raw();
  if (file.version !== 2 || file.agents.length !== 3) F("UR1", `a version 1 file was not carried forward to version 2: ${JSON.stringify(file)}`);
  if (JSON.stringify(file.agents[1]) !== JSON.stringify(BAD)) F("UR1", "an entry the reader leaves out was not kept as it was");
  const index = core.readUserAgentIndex(D);
  const old = index.agents.find((a: { id: string }) => a.id === "ua-old1");
  if (!old || old.model !== null || old.rankedRecall !== true || old.name !== "Old") F("UR1", `the version 1 entry no longer reads as version 1 (no model, Ranked Recall on): ${JSON.stringify(index)}`);
  if (!index.agents.some((a: { id: string }) => a.id === "ua-new1") || index.problems.length !== 1) F("UR1", `the written index: ${JSON.stringify(index)}`);
  if ((statSync(indexPath).mode & 0o777) !== 0o600) F("UR1", "the index is not mode 0600");
}
{
  const before = statSync(indexPath).ino;
  add("ua-new2");
  if (statSync(indexPath).ino === before) F("UR1", "the index was rewritten in place, not written whole and renamed");
  if (readdirSync(join(D, "agents")).some((name) => name.includes(".tmp-") || name.endsWith(".lock"))) F("UR1", "a temp or lock file was left behind");
  if (!raw().agents.some((entry: unknown) => JSON.stringify(entry) === JSON.stringify(BAD))) F("UR1", "an entry the reader leaves out was dropped by a later write");
}
for (const [label, text] of [["an unknown version", JSON.stringify({ version: 3, agents: [] })], ["text that isn't JSON", "{ not json"]] as const) {
  const kept = readFileSync(indexPath, "utf8");
  writeFileSync(indexPath, text);
  if (throwsCode(() => add("ua-new3")) !== "index_unreadable") F("UR1", `${label} was replaced`);
  if (readFileSync(indexPath, "utf8") !== text) F("UR1", `${label} was changed`);
  writeFileSync(indexPath, kept);
}
{
  const target = join(process.env.OUTSIDE!, "index-target.json");
  writeFileSync(target, JSON.stringify({ version: 2, agents: [] }));
  renameSync(indexPath, indexPath + ".real");
  symlinkSync(target, indexPath);
  if (throwsCode(() => add("ua-new3")) !== "index_unsafe") F("UR1", "an index.json link was written through or replaced");
  if (readFileSync(target, "utf8") !== JSON.stringify({ version: 2, agents: [] }) || !lstatSync(indexPath).isSymbolicLink()) F("UR1", "an index.json link was written through or replaced");
  renameSync(indexPath + ".real", indexPath);
}
{
  const D2 = join(base, "linked-data");
  mkdirSync(D2, { recursive: true });
  mkdirSync(join(process.env.OUTSIDE!, "agents-out"));
  symlinkSync(join(process.env.OUTSIDE!, "agents-out"), join(D2, "agents"));
  if (throwsCode(() => core.userAgentsFolder(D2)) !== "agents_folder_unsafe") F("UR1", "an agents folder that is a link was used");
  if (throwsCode(() => core.createUserAgent(D2, { ownerKey: "console:one", name: "X", description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: [] })) !== "agents_folder_unsafe") F("UR1", "an agent was made through an agents folder link");
  if (readdirSync(join(process.env.OUTSIDE!, "agents-out")).length !== 0) F("UR1", "something was written through an agents folder link");
}
{
  // An index past 8 MiB is refused, never read whole or replaced.
  const kept = readFileSync(indexPath, "utf8");
  const big = JSON.stringify({ version: 2, agents: [{ id: "ua-pad1", pad: "x".repeat(9 * 1024 * 1024) }] });
  writeFileSync(indexPath, big);
  if (throwsCode(() => add("ua-big1")) !== "index_unreadable") F("UR1", "an index past 8 MiB was read");
  writeFileSync(indexPath, kept);
  // A removal that started (removed: true): gone for everyone, listed as removing, its id still taken.
  writeFileSync(indexPath, JSON.stringify({ version: 2, agents: [record("ua-gone1", { removed: true }), record("ua-here1")] }));
  const index = core.readUserAgentIndex(D);
  if (index.agents.map((a: { id: string }) => a.id).join() !== "ua-here1" || JSON.stringify(index.removing) !== JSON.stringify([{ id: "ua-gone1", ownerKey: "console:one", name: "Agent ua-gone1" }]) || index.problems.length !== 0) F("UR1", `an agent marked removed: ${JSON.stringify(index)}`);
  if (core.userAgentRecord(D, "ua-gone1")) F("UR1", "an agent marked removed still has a record");
  writeFileSync(indexPath, kept);
}
console.log("UR1 ok");

// UR2: new ids.
{
  // The folder lookup's rule on a listing alone (what a Linux casefold folder lists, or a case-sensitive disk holding both).
  const rule = (names: string[], id: string) => JSON.stringify(core.matchAgentFolderName(names, id));
  const refusedTwin = JSON.stringify({ ok: false, reason: "case_twin" });
  for (const names of [["ua-cased1", "UA-CASED1"], ["UA-CASED1", "ua-cased1"], ["UA-CASED1"], ["other", "Ua-Cased1"]]) {
    if (rule(names, "ua-cased1") !== refusedTwin) F("UR2", `the folder lookup did not refuse a listing with the name in another case: ${JSON.stringify(names)} gave ${rule(names, "ua-cased1")}`);
  }
  if (rule(["ua-cased1", "ua-other1"], "ua-cased1") !== JSON.stringify({ ok: true }) || rule(["ua-other1"], "ua-cased1") !== JSON.stringify({ ok: false, reason: "missing" }) || rule(["ua-cased1"], "../ua-cased1") !== JSON.stringify({ ok: false, reason: "missing" })) F("UR2", "the folder lookup refused an exact name, or found one that isn't listed");
  const seen = new Set<string>();
  for (let i = 0; i < 200; i += 1) seen.add(core.randomUserAgentId());
  if (seen.size !== 200 || [...seen].some((id) => !/^ua-[a-z0-9]{12}$/.test(id))) F("UR2", "a new id is not ua- and 12 lower-case letters and digits");
  mkdirSync(join(D, "agents", "ua-folder1"));
  symlinkSync(join(process.env.OUTSIDE!, "dangling-target"), join(D, "agents", "ua-dangle1"));
  mkdirSync(join(D, "agents", "UA-CASED1"));
  writeFileSync(indexPath, JSON.stringify({ version: 2, agents: [record("ua-indexed1"), { id: "ua-rawonly1", junk: true }] }));
  {
    const odd = ["ua-UPPER", "ua-okid1"];
    let picked: string | undefined;
    try { const r = core.createUserAgent(D, { ownerKey: "console:odd", name: "Odd", description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: [], newId: () => odd.shift()! }); picked = r.ok ? r.record.id : undefined; } catch { picked = undefined; }
    if (picked !== "ua-okid1") F("UR2", `a new id that isn't ua- and lower-case letters and digits was used: ${picked}`);
    const before = readdirSync(join(D, "agents")).length;
    const bad = core.createUserAgent(D, { ownerKey: "console:odd", name: "Unread", description: "", model: "mock", rankedRecall: true, maxPerOwner: 5, configAgentIds: [] });
    if (bad.ok || bad.code !== "record_invalid" || readdirSync(join(D, "agents")).length !== before) F("UR2", `a record its reader would leave out was written: ${JSON.stringify(bad)}`);
  }
  const ids = ["ua-UPPER", "ua-cfgkey1", "ua-indexed1", "ua-rawonly1", "ua-folder1", "ua-dangle1", "ua-cased1", "ua-fresh1"];
  let made: { ok: boolean; record?: { id: string } } | undefined;
  try {
    made = core.createUserAgent(D, { ownerKey: "console:one", name: "Fresh", description: "For tests", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: ["default", "UA-CFGKEY1"], newId: () => ids.shift()! });
  } catch (error) {
    F("UR2", `a new id took one already in use (a config agent id, an index id or something in the agents folder): ${(error as Error).message}`);
  }
  if (!made) throw new Error("unreachable");
  if (!made.ok || made.record?.id !== "ua-fresh1") F("UR2", `a new id took one already in use (a config agent id, an index id or something in the agents folder): ${JSON.stringify(made)} (left: ${ids.join(",")})`);
  if (existsSync(join(process.env.OUTSIDE!, "dangling-target")) || readdirSync(join(D, "agents", "ua-folder1")).length !== 0) F("UR2", "a new agent was made in a place already taken");
  const identity = readFileSync(join(D, "agents", "ua-fresh1", "IDENTITY.md"), "utf8");
  if (identity !== "# Fresh\n\nFor tests\n" || (statSync(join(D, "agents", "ua-fresh1", "IDENTITY.md")).mode & 0o777) !== 0o600 || readFileSync(join(D, "agents", "ua-fresh1", "USER.md"), "utf8") !== "") F("UR2", `the new agent's IDENTITY.md and USER.md: ${JSON.stringify(identity)}`);
  if (throwsCode(() => core.createUserAgent(D, { ownerKey: "console:one", name: "Never", description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: [], newId: () => "ua-indexed1" })) !== "no_free_id") F("UR2", "no free id did not refuse");
  if (core.readUserAgentIndex(D).agents.some((a: { name: string }) => a.name === "Never")) F("UR2", "an agent with no free id was listed");
  const unlisted = core.unlistedUserAgentFolders(D, new Set(core.readUserAgentIndex(D).agents.map((a: { id: string }) => a.id)));
  if (!unlisted.includes("ua-folder1") || unlisted.includes("ua-fresh1")) F("UR2", `the doctor's folders with no record: ${unlisted.join(",")}`);
  core.writeUserAgentIdentity(join(D, "agents", "ua-fresh1"), "Renamed", "New purpose");
  // An id that isn't a User agent's never names a folder to remove (no "../", no other folder).
  // A folder in the agents folder under a name that isn't a User agent id (a configured agent's, say) is never taken either.
  mkdirSync(join(D, "victim"), { recursive: true });
  writeFileSync(join(D, "victim", "keep.txt"), "keep");
  mkdirSync(join(D, "agents", "helper"));
  writeFileSync(join(D, "agents", "helper", "keep.txt"), "keep");
  if (core.removeUserAgentFolder(join(D, "agents", "x"), "../victim") || core.removeUserAgentFolder(D, "../victim") || core.removeUserAgentFolder(D, "helper") || !existsSync(join(D, "victim", "keep.txt")) || !existsSync(join(D, "agents", "helper", "keep.txt"))) F("UR2", "removing an agent folder took a folder that isn't a User agent's");
  // Removing a folder: a link in its place goes as a link (its target stays); a folder in another case is never taken for it.
  mkdirSync(join(process.env.OUTSIDE!, "rm-target"));
  writeFileSync(join(process.env.OUTSIDE!, "rm-target", "keep.txt"), "keep");
  symlinkSync(join(process.env.OUTSIDE!, "rm-target"), join(D, "agents", "ua-rmlink1"));
  writeFileSync(join(D, "agents", "UA-CASED1", "keep.txt"), "keep");
  // A link of another case: on a disk where case doesn't matter, ua-casedlink1 opens it (lstat finds the link).
  symlinkSync(join(process.env.OUTSIDE!, "rm-target"), join(D, "agents", "UA-CASEDLINK1"));
  const linkGone = core.removeUserAgentFolder(D, "ua-rmlink1");
  const casedKept = !core.removeUserAgentFolder(D, "ua-cased1");
  const casedLinkKept = !core.removeUserAgentFolder(D, "ua-casedlink1");
  if (!linkGone || existsSync(join(D, "agents", "ua-rmlink1")) || readFileSync(join(process.env.OUTSIDE!, "rm-target", "keep.txt"), "utf8") !== "keep") F("UR2", "removing an agent folder that is a link did not remove just the link");
  const casedLinkThere = (() => { try { return lstatSync(join(D, "agents", "UA-CASEDLINK1")).isSymbolicLink(); } catch { return false; } })();
  const casedFolderThere = existsSync(join(D, "agents", "UA-CASED1", "keep.txt"));
  if (!casedKept || !casedFolderThere || !casedLinkKept || !casedLinkThere) F("UR2", `removing an agent folder removed a folder or a link of another case (folder: ${casedKept && casedFolderThere ? "kept" : "taken"}, link: ${casedLinkKept && casedLinkThere ? "kept" : "taken"})`);
  if (readFileSync(join(D, "agents", "ua-fresh1", "IDENTITY.md"), "utf8") !== "# Renamed\n\nNew purpose\n") F("UR2", "IDENTITY.md was not written whole from the name and purpose");
}
{
  // Spellings a disk may treat as the agent's name that the lookup's own listing rule doesn't (macOS APFS and Linux
  // casefold fold "ß" and "ẞ" to "ss", "ſ" to "s", "ﬁ" to "fi"). The index lists the plain id and the folder in its
  // place is the other spelling, holding another's file. Whether this disk folds each pair is probed the way the
  // mutation suite's case probe is: the other spelling is made, and the disk folds it when the plain name then exists.
  // Where it folds, the store is refused (store_outside); on every disk, the other folder is never read, written into or
  // removed through the agent's store or its removal.
  const FD = join(base, "fold-data");
  const FP = { ...core.runtimePathsFromEnv(), dataDir: FD };
  const on = { multiUser: { enabled: true } };
  mkdirSync(join(FD, "agents"), { recursive: true });
  const probe = join(base, "fold-probe");
  mkdirSync(probe);
  const pairs = [["ua-ss1", "ua-ß1"], ["ua-ss2", "ua-ẞ2"], ["ua-s1", "ua-ſ1"], ["ua-fi1", "ua-ﬁ1"]];
  let folded = 0;
  for (const [plain, other] of pairs) {
    mkdirSync(join(probe, other));
    const folds = existsSync(join(probe, plain));
    if (folds) folded += 1;
    core.updateUserAgentIndex(FD, (draft: { entries: unknown[] }) => { draft.entries.push(core.userAgentIndexEntry(record(plain))); return { result: undefined, write: true }; });
    mkdirSync(join(FD, "agents", other));
    writeFileSync(join(FD, "agents", other, "IDENTITY.md"), "# TWIN-SECRET\n");
    const resolved = core.tryPathsForAgent(plain, { config: on, paths: FP });
    // What a turn does with the store it resolved: read its identity, write its todos.
    let readSecret = false;
    if (resolved.ok) {
      readSecret = String(core.loadUserAgentIdentity(plain, resolved.paths.agentRoot, "x").identity?.identityMarkdown ?? "").includes("TWIN-SECRET");
      core.writeTodoItems({ sessionKey: "agent:fold:main", items: [{ text: "planted", status: "pending" }] }, resolved.paths);
    }
    const removed = core.removeUserAgentFolder(FD, plain);
    const left = existsSync(join(FD, "agents", other)) ? readdirSync(join(FD, "agents", other)).join(",") : "(gone)";
    const text = existsSync(join(FD, "agents", other, "IDENTITY.md")) ? readFileSync(join(FD, "agents", other, "IDENTITY.md"), "utf8") : "";
    if (readSecret || left !== "IDENTITY.md" || text !== "# TWIN-SECRET\n") F("UR2", `the agent's store or removal reached another entry this disk treats as its name (${JSON.stringify(plain)} and ${JSON.stringify(other)}: secret read ${readSecret}, that folder now holds ${left}, removal said ${removed})`);
    if (folds && (resolved.ok || resolved.error.code !== "store_outside")) F("UR2", `${JSON.stringify(other)} in the place of ${plain} was not refused on a disk that folds them (${resolved.ok ? resolved.paths.agentRoot : resolved.error.code})`);
    if (folds && removed) F("UR2", `removing ${plain} reported a removal on a disk that folds it onto ${JSON.stringify(other)}`);
  }
  // A name in another normalization form (NFD in the folder, NFC asked): refused on every disk, by the listing rule.
  mkdirSync(join(FD, "agents", "ua-é1"));
  if (JSON.stringify(core.agentFolder(join(FD, "agents"), "ua-é1")) !== JSON.stringify({ ok: false, reason: "case_twin" })) F("UR2", `the folder lookup did not refuse a name in another normalization form: ${JSON.stringify(core.agentFolder(join(FD, "agents"), "ua-é1"))}`);
  // Only a single name asks the disk: "", ".", ".." and a path are "missing", never the folder itself or its parent.
  for (const id of ["", ".", "..", "x/..", "..\\x", "a\u0000b"]) {
    if (JSON.stringify(core.agentFolder(join(FD, "agents"), id)) !== JSON.stringify({ ok: false, reason: "missing" })) F("UR2", `the folder lookup did not take ${JSON.stringify(id)} as missing: ${JSON.stringify(core.agentFolder(join(FD, "agents"), id))}`);
  }
  console.log(`UR2 fold cases: ${folded} of ${pairs.length} spellings fold on this disk`);
}
{
  // A create that fails after its mkdir removes the folder it made, even when an entry of another case is there by then
  // (the exact-name lookup refuses it), and never that entry. The failure is a later step that throws (reading `now`
  // once the folder exists); on a disk where case matters the entry of another case is added at that moment too.
  const CD = join(base, "cleanup-data");
  mkdirSync(join(CD, "agents"), { recursive: true });
  const newDir = join(CD, "agents", "ua-halfmade1");
  let planted = false;
  const input = {
    ownerKey: "console:one", name: "Half", description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: [], newId: () => "ua-halfmade1",
    get now() {
      if (!existsSync(newDir)) return undefined;
      try { mkdirSync(join(CD, "agents", "UA-HALFMADE1")); writeFileSync(join(CD, "agents", "UA-HALFMADE1", "keep.txt"), "keep"); planted = true; } catch { /* the same folder where case doesn't matter */ }
      throw new Error("a later step failed");
    },
  };
  const thrown = throwsCode(() => core.createUserAgent(CD, input));
  const names = readdirSync(join(CD, "agents")).filter((name) => name.toLowerCase().startsWith("ua-"));
  if (thrown !== "a later step failed" || names.includes("ua-halfmade1") || (planted && (!names.includes("UA-HALFMADE1") || !existsSync(join(CD, "agents", "UA-HALFMADE1", "keep.txt"))))) F("UR2", `a create that failed after its mkdir left its folder, or took another (${thrown}; left: ${names.join(",")}; another case planted: ${planted})`);
  if (core.readUserAgentIndex(CD).agents.length !== 0) F("UR2", "a create that failed after its mkdir was listed");
  // The cleanup also checks that the folder is the one its own mkdir made (same inode and device). That check can only
  // matter in a race (the folder replaced between the mkdir and the cleanup), so no mutant is run for it.
}
{
  // A name this disk can't store (longer than a folder name may be) is "missing": it can't be stored under another spelling either.
  const long = core.agentFolder(join(D, "agents"), "ua-" + "a".repeat(300));
  if (JSON.stringify(long) !== JSON.stringify({ ok: false, reason: "missing" })) F("UR2", `a name too long for this disk was not "missing": ${JSON.stringify(long)}`);
}
console.log("UR2 ok");

// UR3: the models a User may choose.
{
  const yes = async () => true;
  const cfg = { routing: { defaultModel: "stub/chat" }, agents: { helper: {} } };
  const unset = api.installModelAllowlist(cfg);
  if (unset.kind !== "unset") F("UR3", "with no routing.availableModels, the install list is not unset");
  const a = await api.userModelChoices(cfg, unset, yes);
  if (!a.ok || a.models.join() !== "stub/chat") F("UR3", `with no list, the choices are not routing.defaultModel alone: ${JSON.stringify(a)}`);
  for (const [label, config] of [["no routing.defaultModel", { routing: {} }], ["an agent alias as the default", { routing: { defaultModel: "mindstone/helper" }, agents: { helper: {} } }]] as const) {
    const none = await api.userModelChoices(config, unset, yes);
    if (none.ok || none.code !== "no_models" || none.error !== api.NO_MODELS_TEXT) F("UR3", `${label}: ${JSON.stringify(none)}`);
  }
  if (!/routing\.defaultModel/.test(api.NO_MODELS_TEXT) || !/administrator/.test(api.NO_MODELS_TEXT)) F("UR3", "the no-models text does not tell the Admin what to set");
  const listed = await api.userModelChoices(cfg, { kind: "list", ids: new Set(["stub/a", "stub/b"]) }, async (m: string) => m === "stub/b");
  if (!listed.ok || listed.models.join() !== "stub/b") F("UR3", `a list's choices are not its members the install can run: ${JSON.stringify(listed)}`);
  // An agent alias in the install's list is not a model either: never offered, as with no list.
  const aliased = await api.userModelChoices(cfg, { kind: "list", ids: new Set(["mindstone/default", "mindstone/helper", "stub/chat"]) }, yes);
  if (!aliased.ok || aliased.models.join() !== "stub/chat") F("UR3", `an agent alias in the install's list was offered: ${JSON.stringify(aliased)}`);
  const aliasOnly = await api.userModelChoices(cfg, { kind: "list", ids: new Set(["mindstone/default"]) }, yes);
  if (aliasOnly.ok || aliasOnly.code !== "no_models") F("UR3", `an agent alias in the install's list was offered: ${JSON.stringify(aliasOnly)}`);
  const invalid = await api.userModelChoices(cfg, { kind: "invalid", problem: "x" }, yes);
  if (invalid.ok || invalid.code !== "model_list_invalid") F("UR3", `a list that can't be read gave choices: ${JSON.stringify(invalid)}`);
  const unkept = await api.userModelChoices({ routing: { defaultModel: "mock" } }, unset, yes);
  if (unkept.ok) F("UR3", `a default model an agent's record can't keep (no provider) was offered: ${JSON.stringify(unkept)}`);
  const gone = await api.userModelChoices(cfg, unset, async () => false);
  if (gone.ok) F("UR3", "a default model the install can't run was offered");
}
console.log("UR3 ok");

// UR4: fields and the cap setting.
{
  for (const bad of ["", "   ", "a".repeat(61), "two\nlines", "tab\there", "zero​width", "bidi‮flip", 7, null]) if (!api.userAgentNameProblem(bad)) F("UR4", `the name ${JSON.stringify(bad)} was accepted`);
  for (const good of ["Research", "a".repeat(60), "Café notes", " padded "]) if (api.userAgentNameProblem(good)) F("UR4", `the name ${JSON.stringify(good)} was refused`);
  const r = { ...record("ua-e1"), description: "x" };
  const tags = new Set([r, { ...r, name: "y" }, { ...r, description: "y" }, { ...r, rankedRecall: false }, { ...r, model: "stub/other" }, { ...r, updatedAt: "later" }, { ...r, ownerKey: "console:two" }].map(api.userAgentEtag));
  if (tags.size !== 7 || ![...tags].every((t) => /^"[0-9a-f]{32}"$/.test(t as string))) F("UR4", "an etag doesn't change with every field");
  if (core.maxAgentsPerUser({ multiUser: { maxAgentsPerUser: 1001 } }) !== 5 || core.maxAgentsPerUser({ multiUser: { maxAgentsPerUser: 1000 } }) !== 1000) F("UR4", "the cap's upper limit (1000) is not kept");
  if (core.maxAgentsPerUser(undefined) !== 5 || core.maxAgentsPerUser({ multiUser: { maxAgentsPerUser: 2 } }) !== 2 || core.maxAgentsPerUser({ multiUser: { maxAgentsPerUser: "9" } }) !== 5) F("UR4", "the cap is not multiUser.maxAgentsPerUser, 5 by default");
  for (const bad of [0, 1.5, "3", 1001, -1]) if (!core.validateMindStoneConfig({ multiUser: { enabled: true, maxAgentsPerUser: bad } }).some((issue: string) => issue.includes("multiUser.maxAgentsPerUser"))) F("UR4", `multiUser.maxAgentsPerUser ${JSON.stringify(bad)} passed validation`);
  if (core.validateMindStoneConfig({ multiUser: { enabled: true, maxAgentsPerUser: 5 } }).some((issue: string) => issue.includes("maxAgentsPerUser"))) F("UR4", "multiUser.maxAgentsPerUser 5 was refused");
}
console.log("UR4 ok");

// UR5: a User agent's owner never sees or decides the install's proposals; the Admin and the CLI still do.
{
  const install = { id: "a1", kind: "memory_write", connectorId: "agent", summary: "s", status: "pending" };
  const mine = { ...install, id: "a2", ownerKey: "console:one" };
  if (core.approvalVisibleTo(install, "console:one")) F("UR5", "an install proposal is visible to a User agent's owner");
  if (!core.approvalVisibleTo(install, undefined) || !core.approvalVisibleTo(mine, "console:one") || core.approvalVisibleTo(mine, "console:two") || core.approvalVisibleTo(mine, undefined)) F("UR5", "who may see a proposal");
}
console.log("UR5 ok");
TS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then npx tsx "${UNIT_DIR}/units.mts" || echo "FAIL UR: the units did not all pass (see above)" >&2; else npx tsx "${UNIT_DIR}/units.mts" || fail UR "units (see above)"; fi
rm -rf "${OUTSIDE:?}"/*

# UR6: who is asking, as the gateway gives it to the routes (userApiDeps, from the build). Over HTTP the identity check
# records exactly the headers the request carries, so a reader of the raw headers can't be told apart there; here a
# request's record is set apart from its raw headers, and the caller and the gate's role must follow the record.
cat >"${UNIT_DIR}/caller.mjs" <<'JS'
const { userApiDeps } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const { recordForwardedIdentity } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/identity-signature.js`);
const F = (what) => { console.error(`FAIL UR6: ${what}`); process.exit(1); };
const deps = userApiDeps();
const recorded = (headers) => ({ state: "signed", scope: "request", kid: "0000000000000000", model: null, headers: { "x-mindstone-user-id": null, "x-mindstone-user-role": null, "x-mindstone-conversation-id": null, "x-mindstone-history": null, "x-mindstone-parent-message-id": null, ...headers } });
const request = (raw, record) => { const req = { method: "GET", url: "/user/agents", headers: raw }; if (record) recordForwardedIdentity(req, record); return req; };
const show = (caller) => JSON.stringify(caller);
// Raw headers naming User 1, nothing recorded (the check never saw them): the install caller, which owns nothing.
const none = request({ "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one" });
if (show(deps.callerOf(none)) !== JSON.stringify({ role: "install" })) F(`raw headers with nothing recorded gave ${show(deps.callerOf(none))}, not the install caller`);
if (deps.userRoleOf(none) !== undefined) F(`raw headers with nothing recorded gave the gate the role ${deps.userRoleOf(none)}`);
// Raw headers naming the Admin and User 1, the record naming User 2 as a User: User 2, a User, everywhere.
const differ = request({ "x-mindstone-user-role": "admin", "x-mindstone-user-id": "user-one" }, recorded({ "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-two" }));
if (deps.callerOf(differ).ownerKey !== "console:user-two" || deps.callerOf(differ).role !== "user") F(`a record naming User 2 under raw headers naming the Admin gave ${show(deps.callerOf(differ))}`);
if (deps.userRoleOf(differ) !== "user") F(`the gate's role is ${deps.userRoleOf(differ)}, not the recorded user`);
// A role header sent raw but not in the record: no role was sent, so the install caller, never User 2.
const noRole = request({ "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-two" }, recorded({ "x-mindstone-user-id": "user-two" }));
if (deps.callerOf(noRole).ownerKey !== undefined) F(`a role header that isn't in the record selected a caller: ${show(deps.callerOf(noRole))}`);
console.log("UR6 ok");
process.exit(0);
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/caller.mjs" || echo "FAIL UR6: (see above)" >&2; else node "${UNIT_DIR}/caller.mjs" || fail UR6 "who is asking (see above)"; fi

# --- Gateway phase: pi-session on a local model stub, Users' agents on ---
export STUB_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_RECORD}"
cat >"${UNIT_DIR}/stub.mjs" <<'JS'
// An OpenAI-compatible stub: GET /v1/models (chat, other), POST /v1/chat/completions (SSE or JSON), and the decision
// routes (scripts/stub-systemone.mjs). A message holding HOLD-MARK is answered after STUB_HOLD_MS. Each chat request is
// recorded to STUB_RECORD: { role: "chat", model, user, prompt }; each decision { role: "decision", slow }.
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";
const { handleOllamaDecisionRoutes, defaultAnswer, workingNoteNeeds } = await import(process.env.PROJECT_ROOT + "/scripts/stub-systemone.mjs");
// Decisions keep nothing, except about a message holding a marker for that kind of job, which is kept (so the job writes
// into the agent's store) and whose first request is answered after STUB_SLOW_MS (the job in flight):
//   SLOW-MARK  learning (every keep_<kind> yes; from_owner, asked alone, is no: the job records not_owner and an event)
//   SLOW-NOTE  the working note (every message question yes; the job writes the note and an event)
//   SLOW-USE   the use check (used yes; the job writes the memory's weight and an event)
const SLOW_MS = Number(process.env.STUB_SLOW_MS ?? 4000);
const kindOf = (questions) => ("keep_fact" in questions ? "learning" : Object.keys(questions).some((id) => /^m\d+_/.test(id)) ? "note" : "used" in questions ? "use" : "other");
const MARKER = { learning: "SLOW-MARK", note: "SLOW-NOTE", use: "SLOW-USE" };
const marked = (questions, state) => Boolean(MARKER[kindOf(questions)]) && JSON.stringify(state).includes(MARKER[kindOf(questions)]);
const USE_NEEDS = { used: ["owner_message", "memory", "reply"], depended: ["owner_message", "memory", "reply"], contradicted: ["owner_message", "memory"] };
const decisions = {
  needs: (id, state) => USE_NEEDS[id] ?? workingNoteNeeds(id, state),
  answer: ({ question, state, questions, id }) => (question.type === "noul" ? { noul: id !== "this_conversation_only" && !/^contradicted$|^depended$/.test(id) && marked(questions, state) ? 0.95 : 0.05 } : defaultAnswer({ question })),
  delayMs: ({ state, questions }) => (state.probe !== true && marked(questions ?? {}, state) && ("keep_fact" in questions || "used" in questions || "m1_rule" in questions || Object.keys(questions).some((id) => /^m1_/.test(id))) ? SLOW_MS : 0),
  record: (entry) => { if (entry.route === "systemone" && entry.state?.probe !== true) appendFileSync(process.env.STUB_RECORD, `${JSON.stringify({ role: "decision", kind: kindOf(entry.questions ?? {}), slow: marked(entry.questions ?? {}, entry.state ?? {}), at: Date.now() })}\n`); },
};
const textOf = (c) => (typeof c === "string" ? c : Array.isArray(c) ? c.map((p) => (typeof p === "string" ? p : p?.text ?? "")).join("") : "");
const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    if (handleOllamaDecisionRoutes(req, Buffer.concat(chunks), res, decisions)) return;
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ object: "list", data: [{ id: "chat", object: "model" }, { id: "other", object: "model" }] }));
    }
    if (!(req.method === "POST" && req.url?.startsWith("/v1/chat/completions"))) { res.writeHead(404); return res.end("{}"); }
    let parsed = {};
    try { parsed = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"); } catch {}
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const user = textOf([...messages].reverse().find((m) => m?.role === "user")?.content ?? "");
    const prompt = messages.map((m) => `${m?.role}: ${textOf(m?.content)}`).join("\n");
    appendFileSync(process.env.STUB_RECORD, `${JSON.stringify({ role: "chat", model: parsed.model, user: user.slice(-200), prompt, at: Date.now() })}\n`);
    const send = () => {
      const created = Math.floor(Date.now() / 1000);
      // PROPOSE-MARK: the reply proposes a memory write (a turn's proposal, recorded with its owner and agent).
      const content = user.includes("PROPOSE-MARK") ? "Noted.\n\n```mindstone-memory-proposal\n{\"path\":\"notes/held.md\",\"content\":\"HELD-PROPOSAL a note.\"}\n```" : "STUB-REPLY-OK";
      if (parsed.stream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        const base = { id: "c1", object: "chat.completion.chunk", created, model: parsed.model };
        res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
        res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
        res.write(`data: ${JSON.stringify({ ...base, choices: [], usage: { prompt_tokens: 5, completion_tokens: 2, total_tokens: 7 } })}\n\n`);
        res.write("data: [DONE]\n\n");
        return res.end();
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ id: "c1", object: "chat.completion", created, model: parsed.model, choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }], usage: { prompt_tokens: 5, completion_tokens: 2, total_tokens: 7 } }));
    };
    if (user.includes("HOLD-MARK")) setTimeout(send, Number(process.env.STUB_HOLD_MS ?? 3000)); else send();
  });
});
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
JS
node "${UNIT_DIR}/stub.mjs" >"${TEMP_RUNTIME}/stub.json" 2>"${LOG_DIR}/stub.log" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")" || fail GR1 "the model stub did not start"
export STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat", contextWindow: 32000 }, { id: "other" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail GR1 "the stub provider was not registered"

# Signed identity (#394): a test Console key pair made for this run; the gateway gets its public key, and every request
# that names a user is signed with its private key, as the Console signs it.
UR_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export UR_IDENTITY_KEYS
cat >"${UNIT_DIR}/identity.mjs" <<'JS'
const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const { privateKey } = JSON.parse(process.env.UR_IDENTITY_KEYS);
const CHAT_SCOPE_PATHS = new Set(["/v1/chat/completions", "/v1/responses", "/v1/models"]);
/** The identity headers in a header map (any case), as the signer takes them. */
export const identityOf = (headers) => Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())).map(([name, value]) => [name.toLowerCase(), value]));
/** The headers as sent, with the Console's signature when they name a user (or any other identity header). */
export function signFor(method, target, bodyText, headers) {
  const identity = identityOf(headers);
  if (Object.keys(identity).length === 0) return headers;
  const scope = CHAT_SCOPE_PATHS.has(target.split("?")[0])
    ? { scope: "chat", model: bodyText ? JSON.parse(bodyText).model ?? null : null }
    : { scope: "request", method, target, body: bodyText ?? null };
  return { ...headers, ...signedHeaders({ privateKey, headers: identity, ...scope }) };
}
/** A signature in another scope than its route takes, for the refusals. */
export const signAs = (options) => signedHeaders({ privateKey, ...options });
JS

python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
d = os.environ["DATA"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/chat", "backgroundDecisionModel": "stub/decider",
  "pi": {"agentDir": root + "/pi-agent", "noSkills": True, "noContextFiles": True}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/chat"}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec", "implicitLearning": {"enabled": True}}
c["memory"].pop("embeddingProvider", None)
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UR_GATEWAY_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "UR_ADMIN_TOKEN"}
# The Console's public key (#394): requests that name a user are signed with the matching test key.
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["UR_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}, "responses": {"enabled": True}}
json.dump(c, open(p, "w"), indent=2)
# A version 1 index already on disk (GR9): one agent of User 1's, and an entry the reader leaves out.
os.makedirs(d + "/agents/ua-legacy1", exist_ok=True)
json.dump({"version": 1, "agents": [{"id": "ua-legacy1", "ownerKey": "console:user-one", "name": "Legacy", "createdAt": "2026-01-01T00:00:00Z"}, {"id": "Not-An-Id", "kept": True}]}, open(d + "/agents/index.json", "w"))
PY

export MINDSTONE_TEST_TURN_PAUSE_FILE="${UNIT_DIR}/turn-pause"
start_gateway() {
  mkdir -p "${DATA}/gateway"
  local up
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
  # A request signature dated within 2 s of the gateway process's start is refused (identity_signature_before_restart,
  # #394). The process started before it first answered, so the first signed request waits until 3 s past that second.
  up="$(date +%s)"
  while [[ "$(date +%s)" -le "$((up + 3))" ]]; do sleep 0.25; done
}
start_gateway GR1

cat >"${UNIT_DIR}/gateway.mjs" <<'JS'
import { createHash } from "node:crypto";
import { chmodSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { basename, join, relative } from "node:path";
import { connect } from "node:net";
import { request as httpRequest } from "node:http";
import { DatabaseSync } from "node:sqlite";
import { identityOf, signAs, signFor } from "./identity.mjs";
const D = process.env.DATA;
const rt = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const OUT = process.env.OUTSIDE;
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
// SMOKE_CONTINUE=1 (base-vs-new runs): a failed check ends its group only, and every group is tried.
const CONTINUE = process.env.SMOKE_CONTINUE === "1";
class GroupFail extends Error {}
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); if (!CONTINUE) process.exit(1); throw new GroupFail(what); };
const group = async (name, run) => {
  try { await run(); console.log(`${name} ok`); } catch (error) {
    if (!(error instanceof GroupFail)) console.error(`FAIL ${name}: it threw ${error?.stack ?? error}`);
    if (!CONTINUE) process.exit(1);
  }
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const auth = { authorization: `Bearer ${process.env.UR_GATEWAY_TOKEN}`, "content-type": "application/json" };
const ADMIN_TOKEN = { "x-mindstone-admin-token": process.env.UR_ADMIN_TOKEN };
const as = (user, role = "user") => ({ ...ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
// Every request that names a user is signed (identity.mjs); `unsignedCall` sends the same headers with no signature.
const call = async (method, path, headers = {}, body) => {
  const text = body === undefined ? undefined : JSON.stringify(body);
  const res = await fetch(process.env.BASE + path, { method, headers: signFor(method, path, text ?? null, { ...auth, ...headers }), ...(text === undefined ? {} : { body: text }) });
  const out = await res.text();
  let json; try { json = JSON.parse(out); } catch {}
  return { status: res.status, text: out, json };
};
const unsignedCall = async (method, path, headers = {}, body) => {
  const res = await fetch(process.env.BASE + path, { method, headers: { ...auth, ...headers }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
  const text = await res.text();
  let json; try { json = JSON.parse(text); } catch {}
  return { status: res.status, text, json };
};
const list = async (user, role) => (await call("GET", "/user/agents", as(user, role))).json?.agents ?? [];
const create = (user, body, role) => call("POST", "/user/agents", as(user, role), body);
const patch = (user, id, etag, body, role) => call("PATCH", `/user/agents/${id}`, { ...as(user, role), ...(etag ? { "if-match": etag } : {}) }, body);
const remove = (user, id, etag, role) => call("DELETE", `/user/agents/${id}`, { ...as(user, role), ...(etag ? { "if-match": etag } : {}) });
const chat = (user, model, text, role = "user", extra = {}) => call("POST", "/v1/chat/completions", { "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": "c-" + model.slice(-6) }, { model, messages: [{ role: "user", content: text }], ...extra });
const stubRecords = () => readFileSync(process.env.STUB_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
const stubCalls = () => stubRecords().filter((r) => r.role === "chat");
const slowCount = (kind) => stubRecords().filter((r) => r.role === "decision" && r.slow && (!kind || r.kind === kind)).length;
const waitSlow = async (kind, before, group, what) => {
  const until = Date.now() + 15_000;
  while (slowCount(kind) === before && Date.now() < until) await sleep(50);
  if (slowCount(kind) === before) F(group, `control: ${what} never started`);
};
const SLOW_MS = Number(process.env.STUB_SLOW_MS ?? 4000);
// A raw request, for header bytes fetch won't send (a user id ending in 0xA0, which HTTP passes and trim() takes off).
const rawCall = (method, path, headerLines, body) => new Promise((resolve, reject) => {
  const url = new URL(process.env.BASE);
  const payload = body === undefined ? Buffer.alloc(0) : Buffer.from(JSON.stringify(body));
  const head = [Buffer.from(`${method} ${path} HTTP/1.1\r\nhost: ${url.host}\r\nconnection: close\r\nauthorization: Bearer ${process.env.UR_GATEWAY_TOKEN}\r\ncontent-type: application/json\r\ncontent-length: ${payload.length}\r\n`, "latin1")];
  for (const line of headerLines) head.push(Buffer.isBuffer(line) ? line : Buffer.from(line, "latin1"), Buffer.from("\r\n"));
  head.push(Buffer.from("\r\n"));
  const socket = connect(Number(url.port), url.hostname, () => socket.write(Buffer.concat([...head, payload])));
  const chunks = [];
  socket.on("data", (c) => chunks.push(c));
  socket.on("error", reject);
  socket.on("close", () => {
    const all = Buffer.concat(chunks).toString("utf8");
    const split = all.indexOf("\r\n\r\n");
    const headers = all.slice(0, split);
    let bodyText = all.slice(split + 4);
    if (/transfer-encoding:\s*chunked/i.test(headers)) {
      let out = "";
      for (let rest = bodyText; ; ) { const nl = rest.indexOf("\r\n"); const size = parseInt(rest.slice(0, nl), 16); if (!size) break; out += rest.slice(nl + 2, nl + 2 + size); rest = rest.slice(nl + 2 + size + 2); }
      bodyText = out;
    }
    let json; try { json = JSON.parse(bodyText); } catch {}
    resolve({ status: Number(headers.split(" ")[1]), text: bodyText, json });
  });
});
const padded = (user) => Buffer.concat([Buffer.from(`x-mindstone-user-id: ${user}`, "latin1"), Buffer.from([0xa0])]);
// A PATCH whose body is sent only after `between` runs. The identity check (#394) reads a signed request's whole body
// before any route runs, so the route sees this change only once the body is in, after `between`.
const slowPatch = (user, id, etag, body, between) => new Promise((resolve) => {
  const url = new URL(process.env.BASE);
  const text = JSON.stringify(body);
  const path = `/user/agents/${id}`;
  const req = httpRequest({ host: url.hostname, port: url.port, path, method: "PATCH", headers: signFor("PATCH", path, text, { ...auth, ...as(user), "if-match": etag, "content-length": Buffer.byteLength(text) }) }, (res) => {
    let out = "";
    res.on("data", (c) => { out += c; });
    res.on("end", () => resolve({ status: res.statusCode, text: out }));
  });
  req.flushHeaders();
  between().then(() => req.end(text));
});
const editConfig = (change) => { const c = JSON.parse(readFileSync(process.env.CONFIG, "utf8")); change(c); writeFileSync(process.env.CONFIG, JSON.stringify(c, null, 2)); };
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = lstatSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
const DEFAULT_STORE = ["transcripts", "vectors", "memory", "journals", "working-notes", "todos", "files", "console", "classification", "memory-weights", "agent-saves", "LOG.md", "logs/recall-usage.jsonl", "logs/memory-weights.jsonl"].map((x) => join(D, x)).concat([join(rt, "pi-sessions")]);
const snapshot = () => JSON.stringify(Object.fromEntries(DEFAULT_STORE.flatMap((p) => (existsSync(p) && statSync(p).isFile() ? [p] : walk(p))).sort().map((f) => [relative(rt, f), createHash("sha256").update(readFileSync(f)).digest("hex")])));
const indexFile = () => JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8"));
const mode = (p) => statSync(p).mode & 0o777;
const indexed = (agent, needle) => {
  const db = join(D, "agents", agent, "vectors", "memory.sqlite");
  if (!existsSync(db)) return false;
  // The gateway's recall index queue can hold the database for a while after a write: wait for it, never read it as absent.
  let conn;
  try { conn = new DatabaseSync(db, { readOnly: true, timeout: 10_000 }); } catch { return false; }
  try { return conn.prepare("SELECT COUNT(*) AS n FROM memory_chunks WHERE text LIKE ?").get(`%${needle}%`).n > 0; } catch { return false; } finally { conn.close(); }
};
const UNKNOWN = "ua-zzzzzzzzzzzz";
const unknownChat = (await chat("user-one", `mindstone/${UNKNOWN}`, "hello")).text;
const unknownRoute = (await call("GET", `/user/agents/${UNKNOWN}/approvals`, as("user-one"))).text;
const defaultBefore = snapshot();
const ids = {};

// GR9 (first): the version 1 index is read before any write.
await group("GR9", async () => {
  if (indexFile().version !== 1) F("GR9", "control: the index on disk is not version 1");
  const mine = await list("user-one");
  if (mine.length !== 1 || mine[0].id !== "ua-legacy1" || mine[0].model.follows !== "install-default" || mine[0].model.id !== null || mine[0].rankedRecall !== true) F("GR9", `a version 1 agent is not listed as one: ${JSON.stringify(mine)}`);
});

// GR0: the /user routes need a signed identity (#394). With Users' agents on, signed identity is always enforced: the
// identity check runs before any route, and the /user routes take a request-scope signature, as the gateway's other
// any-role routes do. Headers sent without one never reach a User's agents.
await group("GR0", async () => {
  const made = await create("user-zero", { name: "Signed", model: "stub/chat" });
  if (made.status !== 201) F("GR0", `control: a signed create: ${made.status} ${made.text.slice(0, 200)}`);
  const agent = made.json.agent;
  if (!(await list("user-zero")).some((x) => x.id === agent.id)) F("GR0", "control: a signed list doesn't show the agent");
  const indexBefore = readFileSync(join(D, "agents", "index.json"), "utf8");
  const foldersBefore = readdirSync(join(D, "agents")).sort().join();
  const shapes = [
    ["GET", "/user/agents"],
    ["GET", "/user/agents/options"],
    ["POST", "/user/agents", { name: "Unsigned", model: "stub/chat" }],
    ["PATCH", `/user/agents/${agent.id}`, { name: "Unsigned" }, { "if-match": agent.etag }],
    ["DELETE", `/user/agents/${agent.id}`, undefined, { "if-match": agent.etag }],
    ["GET", `/user/agents/${agent.id}/approvals`],
    ["POST", `/user/agents/${agent.id}/approvals/abcdef12/approve`, {}],
  ];
  for (const role of ["user", "admin"]) {
    for (const [method, path, body, extra] of shapes) {
      const r = await unsignedCall(method, path, { ...as("user-zero", role), ...(extra ?? {}) }, body);
      if (r.status !== 401 || r.json?.code !== "identity_signature_required" || r.text.includes(agent.id) || r.text.includes("Signed")) F("GR0", `unsigned headers (${role}) on ${method} ${path}: ${r.status} ${r.text.slice(0, 200)}`);
    }
  }
  if (readFileSync(join(D, "agents", "index.json"), "utf8") !== indexBefore || readdirSync(join(D, "agents")).sort().join() !== foldersBefore) F("GR0", "an unsigned request changed the index or the agents folder");
  if ((await list("user-zero")).find((x) => x.id === agent.id)?.etag !== agent.etag) F("GR0", "an unsigned request changed the agent");
  // Signed as a User, sent as the Admin: the role header changed after signing.
  const forged = { ...signFor("GET", "/user/agents", null, { ...auth, ...as("user-zero") }), "x-mindstone-user-role": "admin" };
  const forgedRes = await fetch(process.env.BASE + "/user/agents", { headers: forged });
  const forgedText = await forgedRes.text();
  if (forgedRes.status !== 401 || !forgedText.includes("identity_signature_invalid") || forgedText.includes(agent.id)) F("GR0", `a role header changed after signing: ${forgedRes.status} ${forgedText.slice(0, 200)}`);
  // A chat-scope signature (the Console's model calls) on a /user route: the wrong scope.
  const chatSigned = { ...auth, ...as("user-zero"), ...signAs({ headers: identityOf(as("user-zero")), scope: "chat", model: null }) };
  const chatRes = await fetch(process.env.BASE + "/user/agents", { headers: chatSigned });
  const chatText = await chatRes.text();
  if (chatRes.status !== 403 || !chatText.includes("identity_signature_scope") || chatText.includes(agent.id)) F("GR0", `a chat-scope signature on /user/agents: ${chatRes.status} ${chatText.slice(0, 200)}`);
  // The same two refusals on every route shape, as a User and as an Admin.
  for (const role of ["user", "admin"]) {
    for (const [method, path, body, extra] of shapes) {
      const bodyText = body === undefined ? null : JSON.stringify(body);
      const sent = { ...auth, ...as("user-zero", role), ...(extra ?? {}) };
      const changed = { ...signFor(method, path, bodyText, sent), "x-mindstone-user-role": role === "admin" ? "user" : "admin" };
      const c1 = await fetch(process.env.BASE + path, { method, headers: changed, ...(bodyText === null ? {} : { body: bodyText }) });
      const t1 = await c1.text();
      if (c1.status !== 401 || !t1.includes("identity_signature_invalid") || t1.includes(agent.id)) F("GR0", `a role header changed after signing (${role}) on ${method} ${path}: ${c1.status} ${t1.slice(0, 200)}`);
      const chatScoped = { ...sent, ...signAs({ headers: identityOf(as("user-zero", role)), scope: "chat", model: null }) };
      const c2 = await fetch(process.env.BASE + path, { method, headers: chatScoped, ...(bodyText === null ? {} : { body: bodyText }) });
      const t2 = await c2.text();
      if (c2.status !== 403 || !t2.includes("identity_signature_scope") || t2.includes(agent.id)) F("GR0", `a chat-scope signature (${role}) on ${method} ${path}: ${c2.status} ${t2.slice(0, 200)}`);
    }
  }
  if (readFileSync(join(D, "agents", "index.json"), "utf8") !== indexBefore || readdirSync(join(D, "agents")).sort().join() !== foldersBefore) F("GR0", "a forged or chat-scope request changed the index or the agents folder");
});

await group("GR1", async () => {
  const options = (await call("GET", "/user/agents/options", as("user-one"))).json;
  if (!options?.ok || options.models.map((m) => m.id).join() !== "stub/chat" || options.defaultModelForNew !== "stub/chat" || options.limits.max !== 5 || options.limits.remaining !== 4 || options.rankedRecallDefault !== true || options.canCreate !== true) F("GR1", `User 1's options: ${JSON.stringify(options)}`);
  if (options.models[0].contextWindowTokens !== 32000 || options.models[0].provider !== "stub") F("GR1", `the model's size and provider are not offered: ${JSON.stringify(options.models)}`);
  const research = await create("user-one", { name: "Research", purpose: "Finds things", model: "stub/chat" });
  if (research.status !== 201 || !/^ua-[a-z0-9]{12}$/.test(research.json?.agent?.id ?? "")) F("GR1", `User 1 creating Research: ${research.status} ${research.text}`);
  const a = research.json.agent;
  if (a.kind !== "owned" || a.owner !== "you" || a.name !== "Research" || a.purpose !== "Finds things" || a.model.id !== "stub/chat" || a.model.follows !== "own" || a.rankedRecall !== true || a.persona !== null) F("GR1", `the created agent's view: ${JSON.stringify(a)}`);
  ids.research1 = a.id;
  const root = join(D, "agents", a.id);
  if (mode(root) !== 0o700 || mode(join(root, "IDENTITY.md")) !== 0o600 || mode(join(root, "USER.md")) !== 0o600 || mode(join(D, "agents", "index.json")) !== 0o600) F("GR1", "the agent's folder is not 0700, or its files and the index 0600");
  if (readFileSync(join(root, "IDENTITY.md"), "utf8") !== "# Research\n\nFinds things\n" || readFileSync(join(root, "USER.md"), "utf8") !== "") F("GR1", "the agent's IDENTITY.md and USER.md");
  const writer = await create("user-one", { name: "Writer", model: "stub/chat" });
  const research2 = await create("user-two", { name: "Research", model: "stub/chat" });
  if (writer.status !== 201 || research2.status !== 201) F("GR1", `Writer (User 1) and Research (User 2): ${writer.status} ${research2.status} ${research2.text}`);
  ids.writer1 = writer.json.agent.id;
  ids.research2 = research2.json.agent.id;
  const one = await list("user-one");
  const two = await list("user-two");
  if (one.map((x) => x.id).join() !== [ids.writer1, ids.research1, "ua-legacy1"].join()) F("GR1", `User 1's list (newest first): ${one.map((x) => x.name).join(", ")}`);
  if (two.map((x) => x.id).join() !== ids.research2) F("GR1", `User 2's list: ${two.map((x) => x.name).join(", ")}`);
  // A created agent answers its owner, on its model, and no one else.
  const before = stubCalls().length;
  const own = await chat("user-one", `mindstone/${ids.research1}`, "hello Research");
  if (own.status !== 200 || stubCalls().slice(before).at(-1)?.model !== "chat") F("GR1", `User 1 chatting with Research: ${own.status} ${own.text.slice(0, 200)}`);
  const crossed = await chat("user-two", `mindstone/${ids.research1}`, "hello");
  if (crossed.status !== 404 || crossed.text !== unknownChat) F("GR1", `User 2 chatting with User 1's Research: ${crossed.status} ${crossed.text}`);
  // Rename, purpose, Ranked Recall.
  const renamed = await patch("user-one", ids.research1, a.etag, { name: "Scout" });
  if (renamed.status !== 200 || renamed.json.agent.name !== "Scout" || renamed.json.agent.etag === a.etag) F("GR1", `renaming Research: ${renamed.status} ${renamed.text}`);
  if (readFileSync(join(root, "IDENTITY.md"), "utf8") !== "# Scout\n\nFinds things\n") F("GR1", "IDENTITY.md's title did not follow the rename");
  const described = await patch("user-one", ids.research1, renamed.json.agent.etag, { purpose: "Scouts ahead" });
  const off = await patch("user-one", ids.research1, described.json?.agent?.etag, { rankedRecall: false });
  if (described.status !== 200 || described.json.agent.purpose !== "Scouts ahead" || off.status !== 200 || off.json.agent.rankedRecall !== false) F("GR1", `purpose and Ranked Recall off: ${described.status} ${off.status} ${off.text}`);
  if (core.readUserAgentIndex(D).agents.find((x) => x.id === ids.research1)?.rankedRecall !== false) F("GR1", "Ranked Recall off is not in the record");
  if (readFileSync(join(root, "IDENTITY.md"), "utf8") !== "# Scout\n\nScouts ahead\n") F("GR1", `a purpose change did not reach IDENTITY.md: ${JSON.stringify(readFileSync(join(root, "IDENTITY.md"), "utf8"))}`);
  const purposeTurn = stubCalls().length;
  if ((await chat("user-one", `mindstone/${ids.research1}`, "what are you for")).status !== 200 || !stubCalls().slice(purposeTurn).at(-1)?.prompt?.includes("Scouts ahead")) F("GR1", "the next turn's prompt doesn't carry the new purpose");
  const on = await patch("user-one", ids.research1, off.json.agent.etag, { rankedRecall: true });
  if (on.status !== 200 || on.json.agent.rankedRecall !== true) F("GR1", "Ranked Recall back on");
  ids.research1Etag = on.json.agent.etag;
  if ((await list("user-two")).map((x) => `${x.id}:${x.name}`).join() !== `${ids.research2}:Research`) F("GR1", "User 2's list changed with User 1's changes");
  // Ranked Recall at creation follows memory.autoRecall then, not later.
  editConfig((c) => { c.memory.autoRecall = false; });
  const quietOptions = (await call("GET", "/user/agents/options", as("user-two"))).json;
  const quiet = await create("user-two", { name: "Quiet", model: "stub/chat" });
  editConfig((c) => { delete c.memory.autoRecall; });
  if (quietOptions?.rankedRecallDefault !== false || quiet.status !== 201 || quiet.json.agent.rankedRecall !== false) F("GR1", `Ranked Recall at creation with memory.autoRecall off: ${JSON.stringify(quietOptions?.rankedRecallDefault)} ${quiet.text}`);
  if ((await list("user-two")).find((x) => x.name === "Quiet")?.rankedRecall !== false) F("GR1", "an agent's Ranked Recall changed when the install setting changed later");
  ids.quiet2 = quiet.json.agent.id;
  // Remove Writer.
  const w = one.find((x) => x.id === ids.writer1);
  const removed = await remove("user-one", ids.writer1, w.etag);
  if (removed.status !== 200 || removed.json.removed !== ids.writer1) F("GR1", `removing Writer: ${removed.status} ${removed.text}`);
  if (existsSync(join(D, "agents", ids.writer1)) || core.readUserAgentIndex(D).agents.some((x) => x.id === ids.writer1) || JSON.stringify(indexFile().agents).includes(ids.writer1)) F("GR1", "Writer's folder or record is still there");
  if ((await chat("user-one", `mindstone/${ids.writer1}`, "hello")).text !== unknownChat) F("GR1", "a removed agent's chat is not the unknown id's 404");
  if (snapshot() !== defaultBefore) F("GR1", "the default store changed");
});

await group("GR2", async () => {
  const research = (await list("user-one")).find((x) => x.id === ids.research1);
  const indexBefore = readFileSync(join(D, "agents", "index.json"), "utf8");
  // Another User's agent, an unknown id, a removed one and a malformed one: the same bytes, nothing changed.
  for (const [label, run] of [
    ["User 2 renaming User 1's agent", () => patch("user-two", ids.research1, research.etag, { name: "Mine" })],
    ["User 2 removing User 1's agent", () => remove("user-two", ids.research1, research.etag)],
    ["User 2 reading User 1's agent's approvals", () => call("GET", `/user/agents/${ids.research1}/approvals`, as("user-two"))],
    ["User 2 approving on User 1's agent", () => call("POST", `/user/agents/${ids.research1}/approvals/abcdef12/approve`, as("user-two"), {})],
    ["an unknown id", () => patch("user-one", UNKNOWN, research.etag, { name: "X" })],
    ["a removed id", () => remove("user-one", ids.writer1, research.etag)],
    ["a malformed id", () => patch("user-one", "default", research.etag, { name: "X" })],
    ["the prefix in another case", () => remove("user-one", ids.research1.toUpperCase(), research.etag)],
  ]) {
    const r = await run();
    if (r.status !== 404 || r.text !== unknownRoute) F("GR2", `${label}: ${r.status} ${r.text}`);
  }
  // The turn's own refusal body (REST), the same bytes for every reason.
  if (JSON.stringify(JSON.parse(unknownRoute)) !== JSON.stringify({ ok: false, error: "there is no agent with that id that this request can use", code: "agent_unavailable" })) F("GR2", `the 404 is not the turn's: ${unknownRoute}`);
  if (readFileSync(join(D, "agents", "index.json"), "utf8") !== indexBefore) F("GR2", "a refused request changed the index");
  // The owner comes from the forwarded user, never the body.
  const forged = await create("user-two", { name: "Forged", model: "stub/chat", ownerKey: "console:user-one", owner: "user-one" });
  if (forged.status !== 201 || !(await list("user-two")).some((x) => x.id === forged.json.agent.id) || (await list("user-one")).some((x) => x.name === "Forged")) F("GR2", `an owner key in the body was used: ${forged.text}`);
  ids.forged2 = forged.json.agent.id;
  // Each refusal, readable.
  const readable = (r, status, code, what) => {
    if (r.status !== status || r.json?.code !== code || typeof r.json?.error !== "string" || !/[a-z].*[.)]$/i.test(r.json.error.trim())) F("GR2", `${what}: ${r.status} ${r.text}`);
  };
  readable(await create("user-one", { name: "", model: "stub/chat" }), 422, "name_invalid", "an empty name");
  readable(await create("user-one", { name: "two\nlines", model: "stub/chat" }), 422, "name_invalid", "a name with a line break");
  readable(await create("user-one", { name: "x".repeat(61), model: "stub/chat" }), 422, "name_invalid", "a long name");
  readable(await create("user-one", { name: "Ok", purpose: "a\nb", model: "stub/chat" }), 422, "purpose_invalid", "a purpose with a line break");
  readable(await create("user-one", { name: "Ok", model: "stub/chat", rankedRecall: "yes" }), 422, "ranked_recall_invalid", "Ranked Recall as text");
  readable(await create("user-one", { name: "Ok" }), 422, "model_not_allowed", "no model");
  readable(await create("user-one", { name: "scout", model: "stub/chat" }), 409, "name_taken", "a name taken in another case");
  readable(await patch("user-one", ids.research1, undefined, { name: "Y" }), 428, "etag_required", "a rename with no etag");
  readable(await patch("user-one", ids.research1, "*", { name: "Y" }), 428, "etag_required", "a rename with If-Match *");
  readable(await patch("user-one", ids.research1, '"00000000000000000000000000000000"', { name: "Y" }), 412, "stale", "a rename with an old etag");
  readable(await remove("user-one", ids.research1, '"00000000000000000000000000000000"'), 412, "stale", "a removal with an old etag");
  readable(await patch("user-one", ids.research1, research.etag, {}), 422, "nothing_to_change", "a rename with nothing to change");
  readable(await patch("user-one", ids.research1, research.etag, { name: "Legacy" }), 409, "name_taken", "a rename to another agent's name");
  readable(await patch("user-one", ids.research1, research.etag, { rankedRecall: 1 }), 422, "ranked_recall_invalid", "Ranked Recall as a number");
  readable(await patch("user-one", ids.research1, research.etag, { name: "a\nb" }), 422, "name_invalid", "a rename with a line break");
  readable(await patch("user-one", ids.research1, research.etag, { purpose: "a\u202eb" }), 422, "purpose_invalid", "a purpose change with a bidi character");
  readable(await remove("user-one", ids.research1, undefined), 428, "etag_required", "a removal with no etag");
  readable(await patch("user-one", ids.research1, `W/${research.etag}`, { name: "Weak" }), 428, "etag_required", "a rename with a weak etag");
  readable(await call("POST", `/user/agents/${ids.research1}/approvals/abcdef12/approve`, as("user-one"), { force: "yes" }), 400, "force_invalid", "an approve with force as text");
  readable(await call("POST", `/user/agents/${ids.research1}/approvals/abcdef12/reject`, as("user-one"), { note: 7 }), 400, "note_invalid", "a reject with a note that isn't text");
  readable(await call("PUT", "/user/agents", as("user-one"), {}), 405, "method_not_allowed", "PUT on the agents list");
  readable(await call("POST", "/user/agents/options", as("user-one"), {}), 405, "method_not_allowed", "POST on the options");
  readable(await call("GET", `/user/agents/${ids.research1}`, as("user-one")), 405, "method_not_allowed", "GET on one agent");
  readable(await call("GET", `/user/agents/${ids.research1}/approvals/abcdef12/approve`, as("user-one")), 405, "method_not_allowed", "GET on a decision");
  readable(await call("POST", `/user/agents/${ids.research1}/approvals`, as("user-one"), {}), 405, "method_not_allowed", "POST on the approvals list");
  // A user id ending in 0xA0 reaches the gateway (HTTP strips only spaces and tabs), and the gateway trims what it acts
  // on. Signed, it is refused (#394: a signed value the gateway would change is identity_signature_invalid), on the routes
  // and on a turn alike, so it never authenticates as the plain id.
  const paddedSignature = (scope) => signAs({ headers: { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one ", ...(scope.conversation ? { "x-mindstone-conversation-id": scope.conversation } : {}) }, ...scope.sign })["x-mindstone-identity-signature"];
  const paddedList = await rawCall("GET", "/user/agents", [`x-mindstone-admin-token: ${process.env.UR_ADMIN_TOKEN}`, "x-mindstone-user-role: user", padded("user-one"), `x-mindstone-identity-signature: ${paddedSignature({ sign: { scope: "request", method: "GET", target: "/user/agents" } })}`]);
  if (paddedList.status !== 401 || paddedList.json?.code !== "identity_signature_invalid" || paddedList.text.includes("agents")) F("GR2", `a signed padded user id on the routes: ${paddedList.status} ${paddedList.text.slice(0, 200)}`);
  const paddedBody = { model: `mindstone/${ids.research1}`, messages: [{ role: "user", content: "hello" }] };
  const paddedTurn = await rawCall("POST", "/v1/chat/completions", ["x-mindstone-user-role: user", padded("user-one"), "x-mindstone-conversation-id: padded-c1", `x-mindstone-identity-signature: ${paddedSignature({ conversation: "padded-c1", sign: { scope: "chat", model: paddedBody.model } })}`], paddedBody);
  if (paddedTurn.status !== 401 || paddedTurn.json?.code !== "identity_signature_invalid") F("GR2", `a signed padded user id on a turn: ${paddedTurn.status} ${paddedTurn.text.slice(0, 200)}`);
  if ((await list("user-one")).find((x) => x.id === ids.research1)?.etag !== research.etag) F("GR2", "a refused change changed the agent");
  // The routes: off with Users' agents off (the gateway's own not found text, with code user_api_disabled, #845), the
  // admin credential, a user.
  const plain = await call("GET", "/no-such-route", as("user-one"));
  editConfig((c) => { c.multiUser.enabled = false; });
  for (const [method, path] of [["GET", "/user/agents"], ["POST", "/user/agents"], ["GET", "/user/agents/options"], ["DELETE", `/user/agents/${ids.research1}`]]) {
    const r = await call(method, path, as("user-one"), method === "POST" ? { name: "Off", model: "stub/chat" } : undefined);
    if (r.status !== 404 || r.text !== JSON.stringify({ ...plain.json, code: "user_api_disabled" }, null, 2)) F("GR2", `with Users' agents off, ${method} ${path}: ${r.status} ${r.text}`);
  }
  editConfig((c) => { c.multiUser.enabled = true; });
  if (existsSync(join(D, "agents", ids.research1)) !== true) F("GR2", "control: Research is gone");
  const noAdmin = await call("GET", "/user/agents", { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one" });
  if (noAdmin.status !== 401) F("GR2", `without the admin credential: ${noAdmin.status}`);
  const noUser = await call("GET", "/user/agents", { ...ADMIN_TOKEN, "x-mindstone-user-role": "user" });
  const install = await call("GET", "/user/agents", ADMIN_TOKEN);
  if (noUser.status !== 400 || noUser.json?.code !== "user_required" || install.status !== 400) F("GR2", `with no user (a User, the install): ${noUser.status} ${install.status}`);
  readable(noUser, 400, "user_required", "with no user");
});

await group("GR3", async () => {
  for (let i = 1; i <= 5; i += 1) {
    const r = await create("user-three", { name: `Three ${i}`, model: "stub/chat" });
    if (r.status !== 201) F("GR3", `User 3's agent ${i}: ${r.status} ${r.text}`);
  }
  const sixth = await create("user-three", { name: "Three 6", model: "stub/chat" });
  if (sixth.status !== 409 || sixth.json?.code !== "limit_reached" || !sixth.json.error.includes("You have 5 agents, the most allowed")) F("GR3", `a sixth agent: ${sixth.status} ${sixth.text}`);
  const full = (await call("GET", "/user/agents/options", as("user-three"))).json;
  if (full.limits.remaining !== 0 || full.canCreate !== false || full.code !== "limit_reached") F("GR3", `options at the cap: ${JSON.stringify(full)}`);
  const burst = await Promise.all(Array.from({ length: 10 }, (_, i) => create("user-four", { name: `Four ${i}`, model: "stub/chat" })));
  const made = burst.filter((r) => r.status === 201).length;
  const owned = core.readUserAgentIndex(D).agents.filter((x) => x.ownerKey === "console:user-four").length;
  if (made !== 5 || owned !== 5 || burst.some((r) => r.status !== 201 && r.json?.code !== "limit_reached")) F("GR3", `ten creates at once made ${made} (${owned} in the index): ${burst.map((r) => r.status).join(",")}`);
  editConfig((c) => { c.multiUser.maxAgentsPerUser = 2; });
  const five = [];
  for (let i = 1; i <= 3; i += 1) five.push(await create("user-five", { name: `Five ${i}`, model: "stub/chat" }));
  editConfig((c) => { delete c.multiUser.maxAgentsPerUser; });
  if (five[0].status !== 201 || five[1].status !== 201 || five[2].status !== 409 || !five[2].json.error.includes("You have 2 agents")) F("GR3", `multiUser.maxAgentsPerUser 2: ${five.map((r) => r.status).join(",")}`);
  // Another holder of the index lock: a create waits for it, then refuses readably, writing nothing.
  const lock = join(D, "agents", "index.json.lock");
  writeFileSync(lock, "another-process");
  const toucher = setInterval(() => { try { const now = new Date(); utimesSync(lock, now, now); } catch {} }, 200);
  const held = await create("user-six", { name: "Six", model: "stub/chat" });
  clearInterval(toucher);
  rmSync(lock, { force: true });
  if (held.status !== 503 || held.json?.code !== "busy" || core.readUserAgentIndex(D).agents.some((x) => x.ownerKey === "console:user-six")) F("GR3", `a create while another holds the index lock: ${held.status} ${held.text}`);
  if ((await create("user-six", { name: "Six", model: "stub/chat" })).status !== 201) F("GR3", "control: a create once the lock is free");
});

await group("GR3b", async () => {
  // A default model no record can keep ("mock": no provider), in mock routing where the install runs any model: nothing is made.
  const folders = () => readdirSync(join(D, "agents")).filter((name) => /^ua-/.test(name)).length;
  const before = folders();
  editConfig((c) => { c.routing.mode = "mock"; c.routing.defaultModel = "mock"; c.agents.default.defaultModel = "mock"; c.multiUser.maxAgentsPerUser = 2; });
  const made = [];
  for (let i = 0; i < 4; i += 1) made.push(await create("user-seven", { name: "Same", model: "mock" }));
  const options = (await call("GET", "/user/agents/options", as("user-seven"))).json;
  editConfig((c) => { c.routing.mode = "pi-session"; c.routing.defaultModel = "stub/chat"; c.agents.default.defaultModel = "stub/chat"; delete c.multiUser.maxAgentsPerUser; });
  if (made.some((r) => r.status !== 503 || r.json?.code !== "no_models") || folders() !== before || core.readUserAgentIndex(D).agents.some((x) => x.ownerKey === "console:user-seven")) F("GR3b", `creates with a model no record can keep: ${made.map((r) => r.status).join(",")}, folders ${before} to ${folders()}`);
  if (options?.canCreate !== false || options.models.length !== 0) F("GR3b", `options with a model no record can keep: ${JSON.stringify(options)}`);
});

await group("GR4", async () => {
  const options = (await call("GET", "/user/agents/options", as("user-two"))).json;
  if (options.models.map((m) => m.id).join() !== "stub/chat") F("GR4", `a model other than routing.defaultModel offered with no list: ${JSON.stringify(options.models)}`);
  const other = await create("user-two", { name: "Other", model: "stub/other" });
  if (other.status !== 422 || other.json?.code !== "model_not_allowed" || !other.json.error.includes("stub/chat")) F("GR4", `a model outside the choices: ${other.status} ${other.text}`);
  const r2 = (await list("user-two")).find((x) => x.id === ids.research2);
  const fixed = await patch("user-two", ids.research2, r2.etag, { model: "stub/other" });
  if (fixed.status !== 403 || fixed.json?.code !== "model_fixed" || !fixed.json.error.includes("create a new agent")) F("GR4", `changing the model: ${fixed.status} ${fixed.text}`);
  const confirm = await patch("user-two", ids.research2, r2.etag, { confirmModelChange: true });
  if (confirm.status !== 403 || confirm.json?.code !== "admin_only") F("GR4", `confirmModelChange from a User: ${confirm.status} ${confirm.text}`);
  if (core.readUserAgentIndex(D).agents.find((x) => x.id === ids.research2)?.model !== "stub/chat") F("GR4", "the model changed");
  // The turn holds it too: another model named gets the readable answer, and no model is called.
  const before = stubCalls().length;
  const turn = await chat("user-two", `mindstone/${ids.research2}`, "use the other model", "user", { metadata: { model: "stub/other" } });
  if (turn.status !== 200 || !turn.text.includes("This agent uses stub/chat, chosen when it was created") || stubCalls().length !== before) F("GR4", `a turn naming another model: ${turn.status} ${turn.text.slice(0, 300)}`);
  // The install's list of models (routing.availableModels, #546): the choices are its members, not routing.defaultModel.
  // A model outside it (here the default, stub/chat) is refused; one in it (stub/other) makes the agent, on that model.
  editConfig((c) => { c.routing.availableModels = ["stub/other"]; });
  const listOptions = (await call("GET", "/user/agents/options", as("user-list"))).json;
  const outside = await create("user-list", { name: "Outside", model: "stub/chat" });
  const inside = await create("user-list", { name: "Inside", model: "stub/other" });
  // Compared exactly, as #546 compares: another case, or a padded id, is outside the list.
  const variants = [];
  for (const model of ["STUB/OTHER", "Stub/Other", " stub/other", "stub/other ", "other"]) variants.push([model, await create("user-list", { name: `Variant ${variants.length}`, model })]);
  editConfig((c) => { delete c.routing.availableModels; });
  for (const [model, r] of variants) if (r.status !== 422 || r.json?.code !== "model_not_allowed") F("GR4", `with the install's list, ${JSON.stringify(model)}: ${r.status} ${r.text.slice(0, 200)}`);
  if (listOptions?.models?.map((m) => m.id).join() !== "stub/other") F("GR4", `with the install's list, the choices are not its members: ${JSON.stringify(listOptions?.models)}`);
  if (outside.status !== 422 || outside.json?.code !== "model_not_allowed" || !outside.json.error.includes("stub/other")) F("GR4", `with the install's list, a model outside it: ${outside.status} ${outside.text.slice(0, 200)}`);
  if (inside.status !== 201 || inside.json?.agent?.model?.id !== "stub/other" || core.readUserAgentIndex(D).agents.find((x) => x.id === inside.json?.agent?.id)?.model !== "stub/other") F("GR4", `with the install's list, a model in it: ${inside.status} ${inside.text.slice(0, 200)}`);
  if (core.readUserAgentIndex(D).agents.some((x) => x.name === "Outside")) F("GR4", "with the install's list, an agent was made on a model outside it");
  // Neither routing.defaultModel nor a list: creation refused, readably, telling the Admin what to set.
  editConfig((c) => { delete c.routing.defaultModel; delete c.agents.default.defaultModel; });
  const none = await create("user-two", { name: "None", model: "stub/chat" });
  const noneOptions = (await call("GET", "/user/agents/options", as("user-two"))).json;
  editConfig((c) => { c.routing.defaultModel = "stub/chat"; c.agents.default.defaultModel = "stub/chat"; });
  if (none.status !== 503 || none.json?.code !== "no_models" || !none.json.error.includes("routing.defaultModel") || !none.json.error.includes("administrator")) F("GR4", `no default model and no list: ${none.status} ${none.text}`);
  if (noneOptions.canCreate !== false || noneOptions.models.length !== 0 || noneOptions.code !== "no_models") F("GR4", `options with no model: ${JSON.stringify(noneOptions)}`);
  if (core.readUserAgentIndex(D).agents.some((x) => x.name === "None")) F("GR4", "an agent with no model was made");
});

await group("GR4c", async () => {
  // A mindstone/ id is never a User agent's model, even one that names no agent yet: on mock routing (where the install
  // runs any model), with the install's list holding a model, an id that names no configured agent, and the alias of a
  // configured one. An Admin then makes the agent that id names, and no User agent has it as its model.
  const LATER = "mindstone/later-agent";
  editConfig((c) => { c.routing.mode = "mock"; c.routing.availableModels = ["stub/chat", LATER, "mindstone/default"]; });
  const options = (await call("GET", "/user/agents/options", as("user-later"))).json;
  const later = await create("user-later", { name: "Later", model: LATER });
  const alias = await create("user-later", { name: "Alias", model: "mindstone/default" });
  const control = await create("user-later", { name: "Plain", model: "stub/chat" });
  const admin = await call("POST", "/admin/agents", as("boss", "admin"), { name: "Later Agent", model: "stub/chat", identity: { mode: "formation" } });
  const afterOptions = (await call("GET", "/user/agents/options", as("user-later"))).json;
  const afterLater = await create("user-later", { name: "Later again", model: LATER });
  const stored = indexFile().agents.filter((entry) => entry?.model === LATER).map((entry) => entry.id);
  // Put back: the Admin agent removed, the install's list and the routing mode as they were.
  const adminEtag = (await call("GET", "/admin/agents", as("boss", "admin"))).json?.agents?.find((a) => a.id === "later-agent")?.etag;
  const removed = adminEtag ? await call("DELETE", "/admin/agents/later-agent", { ...as("boss", "admin"), "if-match": adminEtag }) : undefined;
  editConfig((c) => { c.routing.mode = "pi-session"; delete c.routing.availableModels; });
  const NOT_A_MODEL = "An id starting mindstone/ names an agent, not a model. Choose one of the models listed.";
  const offered = options?.models?.map((m) => m.id) ?? [];
  if (offered.includes(LATER)) F("GR4c", `the options offer mindstone/later-agent, an id that names no agent yet: ${JSON.stringify(offered)}`);
  if (later.status !== 422 || later.json?.code !== "model_not_allowed" || later.json?.field !== "model" || later.json?.error !== NOT_A_MODEL) F("GR4c", `creating an agent on mindstone/later-agent: ${later.status} ${later.text.slice(0, 200)}`);
  if (offered.join() !== "stub/chat") F("GR4c", `the options offer a configured agent's alias, or not the model: ${JSON.stringify(offered)}`);
  if (alias.status !== 422 || alias.json?.code !== "model_not_allowed" || alias.json?.error !== NOT_A_MODEL) F("GR4c", `creating an agent on mindstone/default: ${alias.status} ${alias.text.slice(0, 200)}`);
  if (control.status !== 201 || control.json?.agent?.model?.id !== "stub/chat") F("GR4c", `control: creating an agent on the listed model: ${control.status} ${control.text.slice(0, 200)}`);
  if (admin.status !== 201 || admin.json?.agent?.id !== "later-agent") F("GR4c", `control: the Admin making Later Agent: ${admin.status} ${admin.text.slice(0, 200)}`);
  if (stored.length) F("GR4c", `a User agent's stored model is mindstone/later-agent once an Admin agent has that id: ${stored.join(", ")}`);
  if ((afterOptions?.models ?? []).some((m) => m.id === LATER) || afterLater.status !== 422 || afterLater.json?.error !== NOT_A_MODEL) F("GR4c", `with Later Agent made: ${JSON.stringify(afterOptions?.models)} ${afterLater.status} ${afterLater.text.slice(0, 200)}`);
  if (removed?.status !== 200 || JSON.parse(readFileSync(process.env.CONFIG, "utf8")).agents?.["later-agent"]) F("GR4c", `control: removing Later Agent: ${removed?.status} ${removed?.text?.slice(0, 200)}`);
});

await group("GR4b", async () => {
  // A change whose IDENTITY.md can't be written is refused, with its own readable error, and the record is unchanged.
  const agent = (await create("user-two", { name: "Fixed files", model: "stub/chat" })).json.agent;
  const root = join(D, "agents", agent.id);
  chmodSync(root, 0o500);
  let refused;
  try {
    refused = await patch("user-two", agent.id, agent.etag, { purpose: "Never written" });
  } finally {
    chmodSync(root, 0o700);
  }
  if (refused.status !== 503 || refused.json?.code !== "agent_files_unavailable" || !/files/.test(refused.json?.error ?? "")) F("GR4b", `a failed IDENTITY.md write: ${refused.status} ${refused.text}`);
  if ((await list("user-two")).find((x) => x.id === agent.id)?.purpose !== "") F("GR4b", "a refused change changed the record");
});

await group("GR5", async () => {
  const agentsDir = join(D, "agents");
  const index = join(agentsDir, "index.json");
  // index.json as a link: refused, never written through.
  const target = join(OUT, "index-target.json");
  writeFileSync(target, readFileSync(index));
  const targetText = readFileSync(target, "utf8");
  renameSync(index, index + ".real");
  symlinkSync(target, index);
  const viaLink = await create("user-two", { name: "Linked index", model: "stub/chat" });
  rmSync(index);
  renameSync(index + ".real", index);
  if (viaLink.status !== 503 || viaLink.json?.code !== "agents_unavailable" || readFileSync(target, "utf8") !== targetText) F("GR5", `a create with index.json a link: ${viaLink.status} ${viaLink.text}`);
  // The agents folder as a link: refused, nothing written where it leads.
  const away = join(D, "agents-away");
  mkdirSync(join(OUT, "agents-out"));
  renameSync(agentsDir, away);
  symlinkSync(join(OUT, "agents-out"), agentsDir);
  const viaFolder = await create("user-two", { name: "Linked folder", model: "stub/chat" });
  rmSync(agentsDir);
  renameSync(away, agentsDir);
  if (viaFolder.status !== 503 || viaFolder.json?.code !== "agents_unavailable" || readdirSync(join(OUT, "agents-out")).length !== 0) F("GR5", `a create with the agents folder a link: ${viaFolder.status} ${viaFolder.text} (${readdirSync(join(OUT, "agents-out")).join(",")})`);
  if (!(await list("user-one")).some((x) => x.id === ids.research1)) F("GR5", "control: User 1's agents after the links were put back");
});

await group("GR6", async () => {
  const research = (await list("user-one")).find((x) => x.id === ids.research1);
  const before = stubCalls().length;
  const running = chat("user-one", `mindstone/${ids.research1}`, "HOLD-MARK take your time");
  const until = Date.now() + 15_000;
  while (stubCalls().length === before && Date.now() < until) await sleep(100);
  if (stubCalls().length === before) F("GR6", "control: the held turn never reached the model");
  const refused = await remove("user-one", ids.research1, research.etag);
  if (refused.status !== 409 || refused.json?.code !== "running") F("GR6", `removing an agent while it answers: ${refused.status} ${refused.text}`);
  if ((await running).status !== 200) F("GR6", "control: the held turn did not finish");
  await sleep(1500); // the turn's own after-work (its recall index) settles first
  const removed = await remove("user-one", ids.research1, research.etag);
  if (removed.status !== 200) F("GR6", `removing it afterwards: ${removed.status} ${removed.text}`);
  if (existsSync(join(D, "agents", ids.research1)) || core.readUserAgentIndex(D).agents.some((x) => x.id === ids.research1)) F("GR6", "its folder or record is still there");
  for (const r of [await patch("user-one", ids.research1, research.etag, { name: "Back" }), await call("GET", `/user/agents/${ids.research1}/approvals`, as("user-one")), await remove("user-one", ids.research1, research.etag)]) {
    if (r.status !== 404 || r.text !== unknownRoute) F("GR6", `the removed id is not the unknown id's 404: ${r.status} ${r.text}`);
  }
  if ((await chat("user-one", `mindstone/${ids.research1}`, "hello")).text !== unknownChat) F("GR6", "a turn for the removed id is not the unknown id's 404");
});

await group("GR6b", async () => {
  // Background work a reply leaves (learning, the working note) never writes into a removed agent's folder.
  const make = async (name) => (await create("user-eight", { name, model: "stub/chat" })).json.agent;
  const p = await make("Pace");
  const q = await make("Queue");
  const slowBefore = stubRecords().filter((r) => r.role === "decision" && r.slow).length;
  if ((await chat("user-eight", `mindstone/${p.id}`, "SLOW-MARK the first")).status !== 200 || (await chat("user-eight", `mindstone/${q.id}`, "SLOW-MARK the second")).status !== 200) F("GR6b", "control: the turns");
  const until = Date.now() + 10_000;
  while (stubRecords().filter((r) => r.role === "decision" && r.slow).length === slowBefore && Date.now() < until) await sleep(50);
  if (stubRecords().filter((r) => r.role === "decision" && r.slow).length === slowBefore) F("GR6b", "control: no background decision started");
  // Queue's jobs wait behind Pace's: removed now, they must be dropped when they come up.
  const removedQ = await remove("user-eight", q.id, q.etag);
  if (removedQ.status !== 200) F("GR6b", `removing an agent with background work queued: ${removedQ.status} ${removedQ.text}`);
  await sleep(Number(process.env.STUB_SLOW_MS ?? 4000) * 2 + 4000);
  if (existsSync(join(D, "agents", q.id))) F("GR6b", `background work queued before the removal wrote into the removed agent's folder: ${walk(join(D, "agents", q.id)).map((f) => relative(D, f)).join(", ")}`);
  // Pace's own job running when it is removed: the removal waits for it, then nothing is left.
  const thirdBefore = slowCount("learning");
  if ((await chat("user-eight", `mindstone/${p.id}`, "SLOW-MARK the third")).status !== 200) F("GR6b", "control: the third turn");
  await waitSlow("learning", thirdBefore, "GR6b", "the third turn's learning job");
  const pNow = (await list("user-eight")).find((x) => x.id === p.id);
  const started = Date.now();
  const removedP = await remove("user-eight", p.id, pNow.etag);
  const waited = Date.now() - started;
  await sleep(SLOW_MS + 3000);
  if (removedP.status !== 200 || existsSync(join(D, "agents", p.id))) F("GR6b", `background work running at the removal wrote into the removed agent's folder (the removal took ${waited} ms): ${removedP.status}`);
  if (core.readUserAgentIndex(D).removing.length !== 0 || JSON.stringify(JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8")).agents).includes(p.id)) F("GR6b", "a finished removal left its entry");
  if (waited < SLOW_MS / 2) F("GR6b", `the removal did not wait for the running learning job (it took ${waited} ms)`);
});

await group("GR6c", async () => {
  // Pending proposals are withdrawn with the agent; a removal that can't finish says so, and the owner's retry finishes it.
  const stuck = (await create("user-nine", { name: "Stuck", model: "stub/chat" })).json.agent;
  const store = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() });
  const pending = store.propose({ kind: "memory_write", connectorId: "agent", agentId: stuck.id, ownerKey: "console:user-nine", sessionKey: `user:user-nine:${stuck.id}:c1`, summary: "memory", memory: { path: "notes/x.md", content: "WITHDRAW-MARK" } });
  const locked = join(D, "agents", stuck.id, "files", "locked");
  mkdirSync(locked, { recursive: true });
  writeFileSync(join(locked, "x.txt"), "x");
  chmodSync(locked, 0o500);
  const first = await remove("user-nine", stuck.id, stuck.etag);
  const withdrawn = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() }).get(pending.id);
  if (withdrawn?.status !== "rejected" || withdrawn.decisionNote !== "its agent was removed") F("GR6c", `a removed agent's pending proposal was not withdrawn: ${JSON.stringify(withdrawn?.status)}`);
  const adminView = await call("GET", "/admin/approvals?all=1", { ...ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "boss" });
  if (adminView.text.includes(pending.id)) F("GR6c", "the Admin's approvals show a removed agent's proposal");
  if (first.status !== 202 || first.json?.finished !== false || !/again/.test(first.json?.error ?? "")) F("GR6c", `a removal whose folder can't be removed: ${first.status} ${first.text}`);
  if ((await list("user-nine")).length !== 0 || (await chat("user-nine", `mindstone/${stuck.id}`, "hello")).text !== unknownChat) F("GR6c", "an agent whose removal hasn't finished is still listed or answers");
  const listing = (await call("GET", "/user/agents", as("user-nine"))).json;
  if (JSON.stringify(listing?.removing) !== JSON.stringify([{ id: stuck.id, name: "Stuck", status: "removing" }])) F("GR6c", `an unfinished removal is not listed for its owner: ${JSON.stringify(listing?.removing)}`);
  if ((await call("GET", "/user/agents", as("user-two"))).json?.removing?.length !== 0) F("GR6c", "another User's listing shows someone's unfinished removal");
  // It still counts toward the cap until its files are gone.
  editConfig((c) => { c.multiUser.maxAgentsPerUser = 2; });
  const remainingWhile = (await call("GET", "/user/agents/options", as("user-nine"))).json?.limits?.remaining;
  const second = await create("user-nine", { name: "Second", model: "stub/chat" });
  const third = await create("user-nine", { name: "Third", model: "stub/chat" });
  editConfig((c) => { delete c.multiUser.maxAgentsPerUser; });
  if (remainingWhile !== 1) F("GR6c", `the options don't count an unfinished removal toward the cap: ${remainingWhile} left`);
  if (second.status !== 201 || third.status !== 409 || third.json?.code !== "limit_reached") F("GR6c", `an unfinished removal doesn't count toward the cap: ${second.status} ${third.status}`);
  const other = await remove("user-two", stuck.id, stuck.etag);
  if (other.status !== 404 || other.text !== unknownRoute) F("GR6c", `another User finishing someone's removal: ${other.status} ${other.text}`);
  chmodSync(locked, 0o700);
  const retry = await remove("user-nine", listing.removing[0].id, undefined);
  if (retry.status !== 200 || existsSync(join(D, "agents", stuck.id)) || JSON.stringify(JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8")).agents).includes(stuck.id)) F("GR6c", `the owner's retry did not finish the removal: ${retry.status} ${retry.text}`);
  const again = await remove("user-nine", stuck.id, undefined);
  if (again.status !== 404 || again.text !== unknownRoute) F("GR6c", "a finished removal is not the unknown id's 404");
  // A change whose body arrives after the agent was removed finds it gone: the unknown id's 404, nothing written. With
  // Users' agents on, signed identity is always enforced, and the identity check reads a signed request's whole body
  // before any route runs (#394), so this change reaches the route after the removal and is refused by its owner check.
  // The `gone` result under the index lock can't be reached this way over HTTP; it stays as defense in depth.
  const racer = (await create("user-nine", { name: "Racer", model: "stub/chat" })).json.agent;
  const raced = await slowPatch("user-nine", racer.id, racer.etag, { name: "Too late" }, async () => { await sleep(300); await remove("user-nine", racer.id, racer.etag); });
  if (raced.status !== 404 || raced.text !== unknownRoute || existsSync(join(D, "agents", racer.id))) F("GR6c", `a change that arrived after the removal: ${raced.status} ${raced.text}`);
});

await group("GR6d", async () => {
  // A turn past its owner check holds its agent's store: a removal waits for it, and nothing it writes lands after the
  // removal. MINDSTONE_TEST_TURN_PAUSE_FILE holds the turn right after its owner check (store-work.ts).
  const pause = process.env.MINDSTONE_TEST_TURN_PAUSE_FILE;
  for (const surface of ["chat completions", "responses"]) {
    const agent = (await create("user-twelve", { name: `Held ${surface}`, model: "stub/chat" })).json.agent;
    rmSync(`${pause}.reached`, { force: true });
    writeFileSync(pause, "");
    const headers = { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-twelve", "x-mindstone-conversation-id": `held-${surface.length}` };
    const turn = surface === "responses"
      ? call("POST", "/v1/responses", headers, { model: `mindstone/${agent.id}`, input: "HELD-MARK hello" })
      : call("POST", "/v1/chat/completions", headers, { model: `mindstone/${agent.id}`, messages: [{ role: "user", content: "HELD-MARK PROPOSE-MARK hello" }] });
    const until = Date.now() + 10_000;
    while (!existsSync(`${pause}.reached`) && Date.now() < until) await sleep(50);
    if (!existsSync(`${pause}.reached`)) { rmSync(pause, { force: true }); F("GR6d", `control: the ${surface} turn never reached its pause`); }
    const removal = remove("user-twelve", agent.id, agent.etag);
    await sleep(800);
    rmSync(pause, { force: true });
    const [turned, removed] = await Promise.all([turn, removal]);
    await sleep(2000);
    if (removed.status !== 200 || existsSync(join(D, "agents", agent.id))) F("GR6d", `a ${surface} turn past its owner check wrote into a removed agent's folder (removal ${removed.status}, turn ${turned.status}): ${walk(join(D, "agents", agent.id)).map((f) => relative(D, f)).join(", ")}`);
    if (turned.status >= 500) F("GR6d", `the ${surface} turn did not end cleanly: ${turned.status} ${turned.text.slice(0, 200)}`);
    const left = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() }).list().filter((a) => a.agentId === agent.id && a.status === "pending");
    if (left.length) F("GR6d", `a proposal from a turn that ended after the removal is still pending (${surface})`);
  }
});

await group("GR6e", async () => {
  // The working note's job, running when its agent is removed: the removal waits for it, and nothing is left.
  const agent = (await create("user-thirteen", { name: "Noter", model: "stub/chat" })).json.agent;
  const before = slowCount("note");
  // The note updates once every 6 owner messages in a conversation (WORKING_NOTE_TURNS_PER_UPDATE).
  for (let i = 1; i <= 6; i += 1) if ((await chat("user-thirteen", `mindstone/${agent.id}`, `SLOW-NOTE item ${i}: remember to call the bank tomorrow`)).status !== 200) F("GR6e", `control: turn ${i}`);
  await waitSlow("note", before, "GR6e", "the working note's job");
  const now = (await list("user-thirteen")).find((x) => x.id === agent.id);
  const started = Date.now();
  const removed = await remove("user-thirteen", agent.id, now.etag);
  const waited = Date.now() - started;
  await sleep(SLOW_MS + 3000);
  if (removed.status !== 200 || existsSync(join(D, "agents", agent.id))) F("GR6e", `the working note's job wrote into a removed agent's folder (the removal took ${waited} ms): ${walk(join(D, "agents", agent.id)).map((f) => relative(D, f)).join(", ")}`);
  if (waited < SLOW_MS / 2) F("GR6e", `the removal did not wait for the working note's job (it took ${waited} ms)`);
});

await group("GR6f", async () => {
  // The use check's job (opt-in), running when its agent is removed: the removal waits for it, and nothing is left.
  editConfig((c) => { c.memory.experientialWeighting = { enabled: true }; });
  try {
    const agent = (await create("user-fourteen", { name: "User", model: "stub/chat" })).json.agent;
    if ((await chat("user-fourteen", `mindstone/${agent.id}`, "my locker code is 5521-USECODE")).status !== 200) F("GR6f", "control: telling the fact");
    const until = Date.now() + 30_000;
    while (!indexed(agent.id, "5521-USECODE") && Date.now() < until) await sleep(250);
    if (!indexed(agent.id, "5521-USECODE")) F("GR6f", "control: the fact was never indexed");
    const before = slowCount("use");
    const asked = await call("POST", "/v1/chat/completions", { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-fourteen", "x-mindstone-conversation-id": "use-c2" }, { model: `mindstone/${agent.id}`, messages: [{ role: "user", content: "SLOW-USE what is my locker code" }] });
    if (asked.status !== 200) F("GR6f", "control: asking again");
    await waitSlow("use", before, "GR6f", "the use check's job");
    const now = (await list("user-fourteen")).find((x) => x.id === agent.id);
    const started = Date.now();
    const removed = await remove("user-fourteen", agent.id, now.etag);
    const waited = Date.now() - started;
    await sleep(SLOW_MS + 3000);
    if (removed.status !== 200 || existsSync(join(D, "agents", agent.id))) F("GR6f", `the use check's job wrote into a removed agent's folder (the removal took ${waited} ms): ${walk(join(D, "agents", agent.id)).map((f) => relative(D, f)).join(", ")}`);
    if (waited < SLOW_MS / 2) F("GR6f", `the removal did not wait for the use check's job (it took ${waited} ms)`);
  } finally {
    editConfig((c) => { delete c.memory.experientialWeighting; });
  }
});

await group("GR6g", async () => {
  // The recall index's jobs (one at a time per store): one held by a lock on the agent's index, the next queued behind
  // it. The removal waits for the running one; the queued one is dropped; nothing is left.
  const agent = (await create("user-fifteen", { name: "Indexer", model: "stub/chat", rankedRecall: false })).json.agent;
  if ((await chat("user-fifteen", `mindstone/${agent.id}`, "INDEX-ONE first words")).status !== 200) F("GR6g", "control: the first turn");
  const until = Date.now() + 30_000;
  while (!indexed(agent.id, "INDEX-ONE") && Date.now() < until) await sleep(250);
  if (!indexed(agent.id, "INDEX-ONE")) F("GR6g", "control: the first turn was never indexed");
  await sleep(1500);
  const lock = new DatabaseSync(join(D, "agents", agent.id, "vectors", "memory.sqlite"), { timeout: 5_000 });
  lock.exec("BEGIN EXCLUSIVE");
  let released = false;
  const release = () => { if (released) return; released = true; lock.exec("ROLLBACK"); lock.close(); };
  try {
    if ((await chat("user-fifteen", `mindstone/${agent.id}`, "INDEX-TWO second words")).status !== 200) F("GR6g", "control: the second turn");
    if ((await chat("user-fifteen", `mindstone/${agent.id}`, "INDEX-THREE third words")).status !== 200) F("GR6g", "control: the third turn");
    await sleep(300);
    const now = (await list("user-fifteen")).find((x) => x.id === agent.id);
    const started = Date.now();
    const removal = remove("user-fifteen", agent.id, now.etag);
    await sleep(1500);
    release();
    const removed = await removal;
    const waited = Date.now() - started;
    await sleep(6000);
    if (removed.status !== 200 || existsSync(join(D, "agents", agent.id))) F("GR6g", `a recall index job wrote into a removed agent's folder (the removal took ${waited} ms): ${walk(join(D, "agents", agent.id)).map((f) => relative(D, f)).join(", ")}`);
    if (waited < 1200) F("GR6g", `the removal did not wait for the running recall index job (it took ${waited} ms)`);
  } finally {
    release();
  }
});

await group("GR12a", async () => {
  // A removal that can't finish, left for the next start of the gateway (GR12b checks it after a restart).
  const agent = (await create("user-sixteen", { name: "Restarted", model: "stub/chat" })).json.agent;
  const locked = join(D, "agents", agent.id, "files", "locked");
  mkdirSync(locked, { recursive: true });
  writeFileSync(join(locked, "x.txt"), "x");
  chmodSync(locked, 0o500);
  const first = await remove("user-sixteen", agent.id, agent.etag);
  chmodSync(locked, 0o700);
  if (first.status !== 202 || !core.readUserAgentIndex(D).removing.some((x) => x.id === agent.id)) F("GR12a", `control: an unfinished removal: ${first.status}`);
  writeFileSync(join(process.env.UNIT_DIR, "restart-id"), agent.id);
});

await group("GR7", async () => {
  const before = snapshot();
  const ledger = await create("boss", { name: "Ledger", model: "stub/chat" }, "admin");
  if (ledger.status !== 201) F("GR7", `an Admin creating an agent: ${ledger.status} ${ledger.text}`);
  ids.ledger = ledger.json.agent.id;
  const boss = await list("boss", "admin");
  if (boss.map((x) => x.id).join() !== ids.ledger) F("GR7", `the Admin's list: ${boss.map((x) => x.name).join(", ")}`);
  if ((await chat("boss", `mindstone/${ids.ledger}`, "hello Ledger", "admin")).status !== 200) F("GR7", "the Admin chatting with their own agent");
  for (const [label, user, role] of [["another Admin", "other-admin", "admin"], ["a User", "user-one", "user"]]) {
    const r = await chat(user, `mindstone/${ids.ledger}`, "hello", role);
    const routeR = await patch(user, ids.ledger, ledger.json.agent.etag, { name: "Taken" }, role);
    if (r.text !== unknownChat || routeR.text !== unknownRoute) F("GR7", `${label} reaching the Admin's agent: ${r.status} ${routeR.status}`);
  }
  if ((await list("other-admin", "admin")).length !== 0) F("GR7", "another Admin lists the Admin's agent");
  if (snapshot() !== before) F("GR7", "the default store changed with an Admin's agent");
});

await group("GR8", async () => {
  // Proposals as the turns record them (part a): owner key and agent id on each.
  const legacy = "ua-legacy1";
  const two = ids.research2;
  const mine = (await create("user-one", { name: "Keeper", model: "stub/chat" })).json.agent.id;
  ids.keeper = mine;
  const store = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() });
  const propose = (agentId, ownerKey, path, content, kind = "memory_write") => store.propose({ kind, connectorId: "agent", agentId, ...(ownerKey ? { ownerKey } : {}), sessionKey: `user:${(ownerKey ?? "x").split(":")[1]}:${agentId}:c1`, summary: `memory ${path}`, ...(kind === "memory_write" ? { memory: { path, content } } : { send: { connectorId: "email", to: "x", text: "y" } }), createdAt: new Date().toISOString() });
  const a = propose(mine, "console:user-one", "notes/keep.md", "APPROVE-KEEP a note.");
  const b = propose(legacy, "console:user-one", "notes/legacy.md", "LEGACY-NOTE");
  const c = propose(two, "console:user-two", "notes/two.md", "TWO-NOTE");
  const d = store.propose({ kind: "memory_write", connectorId: "agent", agentId: "default", summary: "install", memory: { path: "notes/install.md", content: "INSTALL-NOTE" } });
  const e = propose(mine, "console:user-one", "sub/deeper/linked.md", "LINKED-DIR-NOTE");
  const f = propose(mine, "console:user-one", "planted.md", "LINKED-FILE-NOTE");
  const g = propose(mine, "console:user-one", "", "", "connector_send");
  // A record naming this agent with another owner (no turn makes one): never in this owner's queue.
  const h = propose(mine, "console:user-two", "notes/odd.md", "ODD-NOTE");
  const queue = (await call("GET", `/user/agents/${mine}/approvals`, as("user-one"))).json;
  if (!queue?.ok || queue.actions.map((x) => x.id).sort().join() !== [a.id, e.id, f.id].sort().join()) F("GR8", `the owner's queue for one agent: ${JSON.stringify(queue?.actions?.map((x) => x.summary))}`);
  if (queue.actions.find((x) => x.id === a.id)?.memory?.content !== "APPROVE-KEEP a note.") F("GR8", "the owner can't read what they approve");
  if ((await call("GET", `/user/agents/${mine}/approvals`, as("user-two"))).text !== unknownRoute) F("GR8", "another User read the owner's queue");
  const unavailable = async (label, user, agent, id) => {
    const r = await call("POST", `/user/agents/${agent}/approvals/${id}/approve`, as(user), {});
    if (r.status !== 404 || r.json?.code !== "approval_unavailable") F("GR8", `${label}: ${r.status} ${r.text}`);
  };
  await unavailable("User 2 approving User 1's proposal through their own agent", "user-two", two, a.id);
  await unavailable("User 1 approving another agent's proposal through this one", "user-one", mine, b.id);
  await unavailable("User 1 approving an install proposal", "user-one", mine, d.id);
  await unavailable("User 1 approving a send proposal", "user-one", mine, g.id);
  await unavailable("User 1 approving an unknown proposal", "user-one", mine, "ffffffff-0000-0000-0000-000000000000");
  if (new core.ApprovalStore({ paths: core.runtimePathsFromEnv() }).get(a.id)?.status !== "pending") F("GR8", "a refused decision changed the proposal");
  const approved = await call("POST", `/user/agents/${mine}/approvals/${a.id}/approve`, as("user-one"), {});
  const file = join(D, "agents", mine, "memory", "notes", "keep.md");
  if (approved.status !== 200 || !existsSync(file) || readFileSync(file, "utf8") !== "APPROVE-KEEP a note.\n" || mode(file) !== 0o600) F("GR8", `approving into the agent's own memory: ${approved.status} ${approved.text}`);
  if (existsSync(join(D, "memory", "notes", "keep.md"))) F("GR8", "the approved memory reached the install's memory");
  const until = Date.now() + 60_000;
  while (!indexed(mine, "APPROVE-KEEP") && Date.now() < until) await sleep(250);
  if (!indexed(mine, "APPROVE-KEEP")) {
    const db = join(D, "agents", mine, "vectors", "memory.sqlite");
    let detail = existsSync(db) ? "db" : "no db";
    try { const conn = new DatabaseSync(db, { readOnly: true, timeout: 10_000 }); detail += ` chunks=${JSON.stringify(conn.prepare("SELECT count(*) AS n, group_concat(substr(text,1,30), ' / ') AS t FROM memory_chunks").all())} sources=${JSON.stringify(conn.prepare("SELECT id FROM memory_sources").all())}`; conn.close(); } catch (error) { detail += ` error=${error.message}`; }
    F("GR8", `the approved memory is not indexed in the agent's own store (${detail}; ${readFileSync(join(D, "gateway", "gateway.log"), "utf8").split("\n").filter((l) => /index|memory/i.test(l)).slice(-5).join(" | ")})`);
  }
  const noted = walk(join(D, "agents", mine, "transcripts")).some((p) => readFileSync(p, "utf8").includes(`approval approved: memory_write ${a.id}`));
  if (!noted) F("GR8", "the decision is not noted in the agent's own conversation");
  // Links planted below the agent's memory folder: never written through.
  const out = join(OUT, "memory-out");
  mkdirSync(out);
  symlinkSync(out, join(D, "agents", mine, "memory", "sub"));
  const viaDir = await call("POST", `/user/agents/${mine}/approvals/${e.id}/approve`, as("user-one"), {});
  if (viaDir.status !== 422 || viaDir.json?.code !== "unsafe_path" || readdirSync(out).length !== 0) F("GR8", `a proposal through a linked folder: ${viaDir.status} ${viaDir.text} (${readdirSync(out).join(",")})`);
  symlinkSync(join(out, "target.md"), join(D, "agents", mine, "memory", "planted.md"));
  const viaFile = await call("POST", `/user/agents/${mine}/approvals/${f.id}/approve`, as("user-one"), {});
  const viaFileForced = await call("POST", `/user/agents/${mine}/approvals/${f.id}/approve`, as("user-one"), { force: true });
  if (viaFile.status !== 409 || viaFileForced.status !== 422 || viaFileForced.json?.code !== "unsafe_path" || existsSync(join(out, "target.md"))) F("GR8", `a proposal onto a linked file: ${viaFile.status} ${viaFileForced.status} ${viaFileForced.text}`);
  const after = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() });
  if (after.get(e.id)?.status !== "pending" || after.get(f.id)?.status !== "pending") F("GR8", "a refused link left a proposal decided");
  const rejected = await call("POST", `/user/agents/${legacy}/approvals/${b.id}/reject`, as("user-one"), { note: "not now" });
  if (rejected.status !== 200 || rejected.json?.action?.status !== "rejected") F("GR8", `rejecting on the owner's other agent: ${rejected.status} ${rejected.text}`);
  if (after.get(c.id)?.status !== "pending" || after.get(d.id)?.status !== "pending") F("GR8", "another owner's or the install's proposal changed");
});

await group("GR9", async () => {
  const file = indexFile();
  if (file.version !== 2) F("GR9", "the index is not version 2 after a write");
  const legacy = file.agents.find((x) => x?.id === "ua-legacy1");
  if (!legacy || legacy.model !== null || legacy.rankedRecall !== true || !file.agents.some((x) => x?.id === "Not-An-Id" && x.kept === true)) F("GR9", `the version 1 entries were not carried forward: ${JSON.stringify(file.agents.slice(0, 3))}`);
  const listed = (await list("user-one")).find((x) => x.id === "ua-legacy1");
  if (!listed || listed.model.follows !== "install-default") F("GR9", "the version 1 agent is not listed after the write");
  if ((await chat("user-one", "mindstone/ua-legacy1", "hello Legacy")).status !== 200) F("GR9", "the version 1 agent does not answer its owner after the write");
});

await group("GR9b", async () => {
  // An agent whose folder is a link out of place isn't listed (a turn couldn't use it).
  const odd = (await create("user-ten", { name: "Odd", model: "stub/chat" })).json.agent;
  const root = join(D, "agents", odd.id);
  renameSync(root, root + ".real");
  symlinkSync(root + ".real", root);
  const shown = (await list("user-ten")).map((x) => x.id);
  rmSync(root);
  renameSync(root + ".real", root);
  if (shown.includes(odd.id)) F("GR9b", "an agent whose folder is a link was listed");
  if (!(await list("user-ten")).some((x) => x.id === odd.id)) F("GR9b", "control: the agent once its folder is back");
});

await group("GR11", async () => {
  // The doctor names a folder with a User agent's id and no record.
  mkdirSync(join(D, "agents", "ua-orphanzz9q1"), { recursive: true });
  const report = core.getMindStoneDoctorReport({ env: process.env });
  const line = report.checks.find((c) => c.id === "multiUser.unlistedFolders");
  rmSync(join(D, "agents", "ua-orphanzz9q1"), { recursive: true });
  if (!line || line.severity !== "warn" || !String(line.detail ?? "").includes("ua-orphanzz9q1")) F("GR11", `the doctor's line for a folder with no record: ${JSON.stringify(line)}`);
  if (!readFileSync(join(D, "gateway", "gateway.log"), "utf8").includes("MINDSTONE_TEST_TURN_PAUSE_FILE is set: a test setting that pauses")) F("GR11", "the gateway doesn't say at start that the test turn pause is set");
  const pauseLine = report.checks.find((c) => c.id === "multiUser.testTurnPause");
  if (!pauseLine || pauseLine.severity !== "fail") F("GR11", `the doctor doesn't fail while the test turn pause is set: ${JSON.stringify(pauseLine)}`);
});

await group("GR11b", async () => {
  // A User agent whose name the agents folder holds only in another case (its folder renamed so, through a temporary name:
  // a rename that only changes the case does nothing on a Linux casefold disk): the doctor names it; its store is refused, so a removal is the unknown id's 404 with nothing removed; a
  // removal already marked never finishes while that entry is there and says it must be moved, never to send the
  // removal again; once the entry is back under the agent's name, the owner's retry finishes it.
  const twin = (await create("user-fourteen", { name: "Twin", model: "stub/chat" })).json.agent;
  const root = join(D, "agents", twin.id);
  const moved = join(D, "agents", twin.id.toUpperCase());
  const respell = (from, to) => {
    const tmp = from + ".case-tmp";
    renameSync(from, tmp);
    renameSync(tmp, to);
    const names = readdirSync(join(D, "agents"));
    if (!names.includes(basename(to)) || names.includes(basename(from))) F("GR11b", `the fixture couldn't make the twin: wanted ${basename(to)} and not ${basename(from)}, the folder lists ${JSON.stringify(names)}`);
  };
  respell(root, moved);
  writeFileSync(join(moved, "keep.txt"), "keep");
  const lineFor = () => core.getMindStoneDoctorReport({ env: process.env }).checks.find((c) => c.id === "multiUser.caseTwins");
  const listed = lineFor();
  if (!listed || listed.severity !== "warn" || !String(listed.detail ?? "").split(", ").includes(twin.id)) F("GR11b", `the doctor's line for a User agent behind an entry of another case: ${JSON.stringify(listed)}`);
  const refused = await remove("user-fourteen", twin.id, twin.etag);
  if (refused.status !== 404 || refused.text !== unknownRoute || !existsSync(join(moved, "keep.txt"))) F("GR11b", `removing an agent behind an entry of another case: ${refused.status} ${refused.text}`);
  // Marked removed, as a removal that started before the entry was moved leaves it: the owner's retry can't finish.
  core.updateUserAgentIndex(D, (draft) => { draft.entries = draft.entries.map((e) => (e?.id === twin.id ? { ...e, removed: true, removedAt: new Date().toISOString() } : e)); return { result: undefined, write: true }; });
  const blocked = await remove("user-fourteen", twin.id, undefined);
  if (blocked.status !== 202 || blocked.json?.finished !== false || !existsSync(join(moved, "keep.txt")) || !JSON.stringify(indexFile().agents).includes(twin.id)) F("GR11b", `a removal finished with an entry of another case in its place: ${blocked.status} ${blocked.text}`);
  if (/again/i.test(blocked.json?.error ?? "") || !/another case or spelling/.test(blocked.json?.error ?? "")) F("GR11b", `a removal an entry of another case blocks says to send it again: ${blocked.text}`);
  const removingLine = lineFor();
  if (!removingLine || !String(removingLine.detail ?? "").split(", ").includes(twin.id)) F("GR11b", `the doctor's line for a User agent behind an entry of another case (its removal unfinished): ${JSON.stringify(removingLine)}`);
  respell(moved, root);
  const finished = await remove("user-fourteen", twin.id, undefined);
  if (finished.status !== 200 || existsSync(root) || JSON.stringify(indexFile().agents).includes(twin.id)) F("GR11b", `the owner's retry once the entry was back: ${finished.status} ${finished.text}`);
  if (lineFor()) F("GR11b", "the doctor still names an agent whose removal finished");
});

await group("GR10", async () => {
  const lines = readFileSync(join(D, "admin", "audit.jsonl"), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((x) => String(x.action).startsWith("user_") || x.ownerKey);
  if (!lines.some((x) => x.action === "user_agent_created") || !lines.some((x) => x.action === "user_agent_updated" && x.fields?.includes("name")) || !lines.some((x) => x.action === "user_agent_removed") || !lines.some((x) => x.action === "refused" && x.reason === "limit_reached")) F("GR10", "the audit misses a create, an update, a removal or a refusal");
  const text = JSON.stringify(lines);
  for (const word of ["Research", "Scout", "Finds things", "Scouts ahead", "Ledger", "APPROVE-KEEP"]) if (text.includes(word)) F("GR10", `the audit holds a name, a purpose or a memory (${word})`);
});
JS
node "${UNIT_DIR}/gateway.mjs"

restart_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 || break; sleep 0.25; done
  start_gateway "$1"
}

# --- GR12c: with the audit log unwritable, a start leaves the unfinished removal pending and keeps running ---
chmod 0400 "${DATA}/admin/audit.jsonl"
restart_gateway GR12c
sleep 3
if ! curl -s "${BASE}/health" >/dev/null 2>&1; then chmod 0600 "${DATA}/admin/audit.jsonl"; fail GR12c "the gateway didn't stay up with an unfinished removal and an audit log it can't write"; fi
node --input-type=module -e '
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
const D = process.env.DATA;
const id = readFileSync(join(process.env.UNIT_DIR, "restart-id"), "utf8");
const index = JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8"));
const entry = index.agents.find((a) => a?.id === id);
if (!entry || entry.removed !== true || !existsSync(join(D, "agents", id))) { console.error(`FAIL GR12c: an unfinished removal was finished without its audit line (${id})`); process.exit(1); }
console.log("GR12c ok");' || { chmod 0600 "${DATA}/admin/audit.jsonl"; fail GR12c "an unfinished removal was finished without its audit line"; }
grep -q "admin audit log can't be written, so unfinished removals" "${DATA}/gateway/gateway.log" || { chmod 0600 "${DATA}/admin/audit.jsonl"; fail GR12c "the gateway didn't say why the removal was left pending"; }
chmod 0600 "${DATA}/admin/audit.jsonl"

# --- GR12b: a restart finishes a removal the previous run couldn't ---
restart_gateway GR12b
node --input-type=module -e '
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
const D = process.env.DATA;
const id = readFileSync(join(process.env.UNIT_DIR, "restart-id"), "utf8");
const until = Date.now() + 10_000;
const index = () => readFileSync(join(D, "agents", "index.json"), "utf8");
while ((existsSync(join(D, "agents", id)) || index().includes(id)) && Date.now() < until) await new Promise((r) => setTimeout(r, 100));
if (existsSync(join(D, "agents", id)) || index().includes(id)) { console.error(`FAIL GR12b: a restart did not finish an unfinished removal (${id})`); process.exit(1); }
console.log("GR12b ok");' || fail GR12b "a restart did not finish an unfinished removal"
SMOKE_REACHED_END=1
echo "User agent routes smoke test passed."
