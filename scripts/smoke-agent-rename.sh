#!/usr/bin/env bash
# Renaming the agent from chat (#543): a `mindstone-name-proposal` block on an owner's turn becomes an `agent_rename`
# card, and approving it writes the agent's IDENTITY.md title through the Agents page's rename. Stub models only (the
# mock route, and a local tool-turn stub for the delegated and eval legs); no live model.
#   R1  propose: an owner's block makes exactly one pending agent_rename card { agentId, from, to }; the block is not in
#       the stored reply, and the Approvals line ends it
#   R2  approve: the title is the new name, the body after it is unchanged; /admin/status, GET /admin/agents and the next
#       reply's identity give it; mindstone/<id> is still in /v1/models; personas/ is unchanged; advanced settings off
#   R3  a pending file stays pending: the onboarding scaffold and a page-made formation agent; the first Console turn
#       after it still forms, under the new name; the CLI turn's name rule (core) reads names as the Agents page does
#   R4  the owner text: an owner's turn has the rename instruction and the no-persona-for-a-name line, a non-owner's has
#       neither; the formation prompt says a persona never carries the name
#   R5  reject changes nothing (the file, the config, the agent's etag); approving it after is 409 already_decided
#   R6  who: a non-owner's turn (Users' agents on and off), an App Engine run and a delegated agent's reply record no
#       card and say so; a non-Admin approve is 403 with nothing written
#   R7  an approve changes exactly one file, and in it only the title line (and the forming line on a pending file)
#   R8  a concurrent page rename: name_changed after a page rename; the old etag is 412 after an approve; the approve runs
#       under the admin write lock (in process, against the built gateway: a page rename in flight finishes first); (c) a
#       sandbox domain's advanced-settings permission is read under the lock (withdrawn while the approve waits: refused
#       advanced, the card pending; a control keeps it)
#   R9  `mindstone approvals approve` refuses a name change (no_rename_writer); nothing written, the card still pending
#   R10 the block is never shown mid-stream (the stream filter, pushed a few characters at a time); R10b the target is
#       the conversation's own agent: a field naming another is refused, a hand-edited card is 422 rename_mismatch, a
#       removed agent's card is 409 agent_gone, and default's alias renames the alias's file only
#   R11 the name rule at propose and again at approve (name_invalid, name_taken in any case); "Default MindStone Agent"
#       is refused on the page and from chat
#   R12 a decision that can't be recorded puts the file back byte for byte
#   R13 one pending name change per agent, and one block per reply, each said in the reply
#   R14 the admin audit: ids only, never a name; refusals with their code
#   R15 a copied runtime note with nothing recorded is taken out of the reply
#   R16 a User's own agent's turn records no name change and says so
#   E1-E3 the stub eval: the set validates (and a bad one doesn't), the case's prompt carries the instruction; the
#       scripted reply passes; the unscripted, a memory-only and a persona reply fail, each for its own reason
# Ports: the gateway on base+160, the tool-turn stub on base+161, the eval harness on base+162 to base+164, with the base
# from MINDSTONE_SMOKE_PORT_BASE. Failures print "FAIL <id>: ...". AN1_CONTINUE=1 records every failing check and goes
# on (the mutation check reads which ones failed). Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-rename.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 160))"
STUB_PORT="$((SMOKE_PORT_BASE + 161))"
EVAL_PORT_BASE="$((SMOKE_PORT_BASE + 162))"
stop_process() {
  local pid="${1:-}" waited=0
  [[ -n "${pid}" ]] || return 0
  kill "${pid}" >/dev/null 2>&1 || true
  while kill -0 "${pid}" >/dev/null 2>&1 && (( waited < 100 )); do sleep 0.1; waited=$((waited + 1)); done
  kill -9 "${pid}" >/dev/null 2>&1 || true
  wait "${pid}" >/dev/null 2>&1 || true
  return 0
}
cleanup() {
  stop_process "${gateway_pid:-}"
  stop_process "${stub_pid:-}"
  rm -rf "${TEMP_RUNTIME}" 2>/dev/null || true
}
# A run that never reached its end exits 1 even when bash reports 0, so a stop part way is never read as a pass.
completed=""
trap 'status=$?; cleanup; [[ ${status} -ne 0 || -n "${completed}" ]] || status=1; exit "${status}"' EXIT
# A command that stops the run says where, so a stop is never silent.
trap '[[ $- != *e* ]] || echo "stopped at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" PROJECT_ROOT
cd "${PROJECT_ROOT}"
echo "== Agent rename from chat smoke test =="
[[ -n "${SMOKE_SKIP_BUILD:-}" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
AUDIT="${DATA}/admin/audit.jsonl"
BODY="${TEMP_RUNTIME}/body.json"
CAPTURE="${TEMP_RUNTIME}/capture.jsonl"
export DATA CONFIG BODY CAPTURE AUDIT MINDSTONE_AGENT_MOCK_CAPTURE=1
checks=0
failed=""
fail() {
  echo "FAIL $1: $2" >&2
  # A setup failure always stops the run: nothing after it would mean anything.
  if [[ -n "${AN1_CONTINUE:-}" && "$1" != setup ]]; then failed="${failed} $1"; return 0; fi
  [[ -s "${BODY}" ]] && echo "  last body: $(head -c 600 "${BODY}")" >&2
  tail -n 15 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true
  exit 1
}
pass() { checks=$((checks + 1)); }
# run_checks <file.mjs>: a node script that prints "FAIL <id>: ..." lines; each is a failed check. A script that stops
# without its own "CHECKS DONE" line crashed: that stops the run.
run_checks() {
  local out="${TEMP_RUNTIME}/checks.out" rc=0
  node "$1" >"${out}" 2>&1 || rc=$?
  cat "${out}"
  grep -q "^CHECKS DONE" "${out}" || fail setup "$(basename "$1") stopped before its end (exit ${rc})"
  local line
  while IFS= read -r line; do
    [[ "${line}" =~ ^FAIL\ ([A-Z][0-9]+[a-z]?):\ (.*)$ ]] && fail "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  done < <(grep -E '^FAIL ' "${out}" || true)
  return 0
}

# --- Signed requests (#394): the Console's test key pair, made here; every request that names a user is signed. ---
AN1_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export AN1_IDENTITY_KEYS GATEWAY_BASE="http://127.0.0.1:${GATEWAY_PORT}"
cat >"${TEMP_RUNTIME}/call.mjs" <<'JS'
// call.mjs METHOD PATH [BODY] [ROLE] [USER]: the status on stdout, the body in $BODY.
// IFM sets If-Match; CONV names a Console conversation. ROLE "none" sends no identity.
import { writeFileSync } from "node:fs";
const { signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const [method, target, bodyArg = "", role = "admin", user = "smoke-admin"] = process.argv.slice(2);
const body = bodyArg === "" || method === "GET" ? undefined : bodyArg;
const headers = { authorization: "Bearer an1-smoke-token", "content-type": "application/json", "x-mindstone-admin-token": "an1-smoke-admin-credential" };
if (process.env.IFM) headers["if-match"] = process.env.IFM;
if (role !== "none") {
  const identity = { "x-mindstone-user-id": user, "x-mindstone-user-role": role };
  if (process.env.CONV) identity["x-mindstone-conversation-id"] = process.env.CONV;
  const path = target.split("?")[0];
  const chat = path === "/v1/chat/completions" || path === "/v1/models";
  const scope = chat ? { scope: "chat", model: body ? JSON.parse(body).model ?? null : null } : { scope: "request", method, target, body: body ?? null };
  Object.assign(headers, signedHeaders({ privateKey: JSON.parse(process.env.AN1_IDENTITY_KEYS).privateKey, headers: identity, ...scope }));
}
const response = await fetch(`${process.env.GATEWAY_BASE}${target}`, { method, headers, body });
writeFileSync(process.env.BODY, await response.text());
console.log(response.status);
JS
call() { node "${TEMP_RUNTIME}/call.mjs" "$@"; }
# js <expr over b, the parsed body>
js() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(eval(process.argv[2])?0:1)' "${BODY}" "$1"; }
edit() { EDIT="$1" node -e 'const fs=require("fs"); const p=process.env.CONFIG; const c=JSON.parse(fs.readFileSync(p,"utf8")); eval(process.env.EDIT); fs.writeFileSync(p, JSON.stringify(c, null, 2));'; }
# chat <role> <model> <text> [user]: an owner's (or anyone's) turn; CONV set makes it a Console conversation. The reply's
# text is in ${TEMP_RUNTIME}/reply.txt and the model's prompt in ${CAPTURE}.
chat() {
  : >"${CAPTURE}"
  local payload status
  payload="$(MODEL="$2" TEXT="$3" node -e 'process.stdout.write(JSON.stringify({ model: process.env.MODEL, messages: [{ role: "user", content: process.env.TEXT }] }))')"
  status="$(call POST /v1/chat/completions "${payload}" "$1" "${4:-smoke-$1}")"
  [[ "${status}" == 200 ]] || { echo "chat as $1 on $2 answered ${status}: $(head -c 300 "${BODY}")" >&2; return 1; }
  node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); require("fs").writeFileSync(process.argv[2], String(b.choices?.[0]?.message?.content ?? ""))' "${BODY}" "${TEMP_RUNTIME}/reply.txt"
}
reply_has() { grep -qF -- "$1" "${TEMP_RUNTIME}/reply.txt"; }
block() { printf 'Here.\n```mindstone-name-proposal\n%s\n```' "$1"; }
# The pending agent_rename cards, as "<id> <agentId> <to>" lines.
pending_renames() {
  node -e '
const a = JSON.parse(require("fs").readFileSync(process.env.DATA + "/approvals/actions.json", "utf8")).actions;
for (const x of a) if (x.kind === "agent_rename" && x.status === "pending") console.log(`${x.id} ${x.rename?.agentId} ${x.rename?.to}`);' 2>/dev/null || true
}
pending_count() { pending_renames | grep -c . || true; }
card_for() { pending_renames | awk -v agent="$1" '$2 == agent { print $1; exit }'; }
title() { head -n 1 "${DATA}/agents/$1/IDENTITY.md"; }
etag() { call GET /admin/agents >/dev/null; node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.stdout.write(b.agents.find((a)=>a.id===process.argv[2])?.etag ?? "none")' "${BODY}" "$1"; }
approve() { call POST "/admin/approvals/$1/approve" '{}' "${2:-admin}" "${3:-smoke-admin}"; }
reject() { call POST "/admin/approvals/$1/reject" '{}'; }
# edit_card <id> <expr over x, the card>: a card changed on disk, as a hand edit would.
# A card that isn't there fails the calling check (|| fail ...), never the run.
edit_card() { ID="$1" EXPR="$2" node -e 'const fs=require("fs"); const p=process.env.DATA+"/approvals/actions.json"; const f=JSON.parse(fs.readFileSync(p,"utf8")); const x=f.actions.find((a)=>a.id===process.env.ID); if (!process.env.ID || !x) process.exit(1); eval(process.env.EXPR); fs.writeFileSync(p, JSON.stringify(f, null, 2));' 2>/dev/null; }
# The files a write may touch, hashed: the data folder less the approvals file, transcripts, logs and the audit.
tree_hash() {
  (cd "${DATA}" && find . -type f ! -path './approvals/*' ! -path './transcripts/*' ! -path '*/transcripts/*' ! -path './admin/audit.jsonl' ! -path './gateway/*' ! -path './logs/*' ! -path './usage/*' ! -name '*.lock' -print0 | sort -z | xargs -0 shasum) >"$1"
}

# --- The fixture ---
cat >"${TEMP_RUNTIME}/fixture.sh" <<'SH'
mkdir -p "${DATA}/agents/default" "${DATA}/agents/alpha" "${DATA}/agents/beta" "${DATA}/agents/scout" "${DATA}/agents/delta" "${DATA}/agents/gamma" "${DATA}/agents/hollow" "${DATA}/personas/wren" "${DATA}/admin"
printf '# MindStone Agent\n\nHollow has no name of its own yet.\n' >"${DATA}/agents/hollow/IDENTITY.md"
mkdir -p "${DATA}/agents/smiley"; printf '# Wren \360\237\230\200\n\nSmiley.\n' >"${DATA}/agents/smiley/IDENTITY.md"
mkdir -p "${DATA}/agents/veil"; printf '# Veil\357\270\200\n\nA title from before the rule refused variation selectors.\n' >"${DATA}/agents/veil/IDENTITY.md"
printf '# MindStone Agent\n\nSet up by smoke-admin on 2026-12-18T00:00:00.000Z.\n\nThe first chat with the owner forms the rest.\n' >"${DATA}/agents/default/IDENTITY.md"
printf '# Alpha\n\nAlpha keeps notes.\n' >"${DATA}/agents/alpha/IDENTITY.md"
printf '# Researcher\n\nResearcher finds sources.\n' >"${DATA}/agents/beta/IDENTITY.md"
printf '# Scout\n\n<!-- mindstone-identity: forming -->\n\nYou are Scout. Finds trails.\n' >"${DATA}/agents/scout/IDENTITY.md"
printf '# Delta\n\nDelta plans.\n' >"${DATA}/agents/delta/IDENTITY.md"
printf '# Gamma\n\nGamma checks.\n' >"${DATA}/agents/gamma/IDENTITY.md"
printf '# Wren\n\nA persona made earlier to carry a name.\n' >"${DATA}/personas/wren/PERSONA.md"
printf '{"name":"Wren","description":"Carries a name."}\n' >"${DATA}/personas/wren/metadata.json"
SH
. "${TEMP_RUNTIME}/fixture.sh"
BASE_EDIT='
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "AN1_SMOKE_TOKEN" }, admin: { tokenEnv: "AN1_SMOKE_ADMIN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } }, consoleIdentity: { publicKeys: [JSON.parse(process.env.AN1_IDENTITY_KEYS).publicKey] } };
c.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "echo", captureFile: process.env.CAPTURE } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
c.onboarding = { identity: { mode: "defer" } };
delete c.multiUser;
const agent = (id, extra = {}) => ({ id, identityPath: `agents/${id}/IDENTITY.md`, ...extra });
c.agents = { default: agent("default", { userPath: "agents/default/USER.md" }), alpha: agent("alpha"), beta: agent("beta"), scout: agent("scout", { description: "Finds trails." }), delta: agent("delta"), gamma: agent("gamma"), hollow: agent("hollow"), veil: agent("veil"), smiley: agent("smiley") };'
edit "${BASE_EDIT}"
cp "${CONFIG}" "${TEMP_RUNTIME}/config-base.json"

start_gateway() {
  env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MINDSTONE_AGENT_MOCK_CAPTURE=1 AN1_SMOKE_TOKEN="an1-smoke-token" AN1_SMOKE_ADMIN="an1-smoke-admin-credential" \
    ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 || fail setup "the gateway did not start on port ${GATEWAY_PORT}"
  # A request signature dated within 2 s of the gateway's start is refused as from before a restart (#394).
  sleep 3
}
stop_gateway() { stop_process "${gateway_pid:-}"; gateway_pid=""; }

# ===================== Units, in process, on the built packages =====================
cat >"${TEMP_RUNTIME}/units.mjs" <<'JS'
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const root = process.env.PROJECT_ROOT;
const core = await import(`${root}/packages/mindstone-core/dist/index.js`);
const fails = [];
const bad = (id, message) => fails.push(`FAIL ${id}: ${message}`);
const work = mkdtempSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "units-"));
const block = (body) => "Here.\n```mindstone-name-proposal\n" + body + "\n```";
const fixture = (name, title) => {
  const dir = join(work, name);
  mkdirSync(join(dir, "agents", "beta"), { recursive: true });
  writeFileSync(join(dir, "agents", "beta", "IDENTITY.md"), `# ${title}\n\nBody.\n`);
  const configPath = join(dir, "config.json");
  const config = { agents: { default: { id: "default" }, beta: { id: "beta", identityPath: "agents/beta/IDENTITY.md" } } };
  writeFileSync(configPath, JSON.stringify(config));
  return { dir, configPath, config, store: new core.ApprovalStore({ path: join(dir, "approvals.json") }) };
};
const propose = (f, replyText, extra = {}) => core.applyActionProposalDiscipline({ replyText, origin: "unit", store: f.store, allowRename: true, currentName: () => core.agentRenameTarget(f.config, f.configPath, "beta"), agentId: "beta", ...extra });

// R10: the stream filter never shows the block, pushed a few characters at a time, the opener after text on its line
// with its JSON on the same line (the shape the opener pattern holds) and on the next.
for (const reply of ['Sure. ```mindstone-name-proposal {"name":"Wren"}```\nDone.', 'Sure.\n```mindstone-name-proposal\n{"name":"Wren"}\n```\nDone.']) {
  for (const size of [1, 3, 7]) {
    const filter = new core.ReplyStreamFilter();
    let shown = "";
    for (let at = 0; at < reply.length; at += size) shown += filter.push(reply.slice(at, at + size)) ?? "";
    if (/mindstone-name|"name"|Wren/.test(shown)) bad("R10", `the block was shown mid-stream (${size} at a time): ${JSON.stringify(shown)}`);
  }
  const extracted = core.extractActionProposals(reply);
  if (extracted.rename?.name !== "Wren" || /mindstone-name/.test(extracted.text)) bad("R10", `the stored reply kept the block or lost the name: ${JSON.stringify(extracted)}`);
}
// The instruction text itself, echoed back, is never a proposal.
if (core.extractActionProposals(core.AGENT_RENAME_PROPOSAL_INSTRUCTIONS).rename) bad("R10", "the rename instruction, echoed back, became a proposal");

// R11 (propose): the name rule, each refused with no card and the note naming the rule.
const refusedNames = ["", "x".repeat(61), "A\nB", "A\u202EB", "MindStone Agent", "mindstone agent identity pending", "Default MindStone Agent", "Wre\u0301\u0302\u0303\u0304\u0305n", "Wr\u17B4en", "\u17B5", "\u0301", "\u0301\u0302", "\u0301 \u0302", "\u0301\u00A0\u0302", "\u0301\u3000\u0302", "Wren\uFE00", "Wren\u180B", "Wren\u{E0100}", "Wren\uFE0F", "Wren \u2764\uFE0F\uFE0F", "\uFF2DindStone Agent", "\uFF2D\uFF49\uFF4E\uFF44\uFF33\uFF54\uFF4F\uFF4E\uFF45 \uFF21\uFF47\uFF45\uFF4E\uFF54"];
for (const name of refusedNames) {
  const f = fixture(`r11-${refusedNames.indexOf(name)}`, "Researcher");
  const out = propose(f, block(JSON.stringify({ name })));
  if (out.proposals.length !== 0) bad("R11", `a name breaking the rule was recorded: ${JSON.stringify(name)}`);
  if (!out.text.includes("(The name change wasn't saved, and nothing was put up for approval: ")) bad("R11", `no note for ${JSON.stringify(name)}: ${JSON.stringify(out.text)}`);
  const why = core.agentNameProblem(name);
  if (!why || !out.text.toLowerCase().includes(why.replace(/\.$/, "").slice(1, 30).toLowerCase())) bad("R11", `the note for ${JSON.stringify(name)} doesn't name the rule: ${JSON.stringify(out.text)}`);
}
{
  const f = fixture("r11-ok", "Researcher");
  const out = propose(f, block('{"name":"  Wren  "}'));
  if (out.proposals.length !== 1 || out.proposals[0].rename?.to !== "Wren") bad("R11", `control: a good name, trimmed, is recorded: ${JSON.stringify(out.proposals)}`);
}
// A single emoji presentation selector straight after an emoji, and an accent on a letter, are plain text.
for (const name of ["Wren \u2764\uFE0F", "Caf\u0065\u0301"]) {
  const f = fixture(`r11-allowed-${name.length}`, "Researcher");
  const out = propose(f, block(JSON.stringify({ name })));
  if (out.proposals.length !== 1 || out.proposals[0].rename?.to !== name) bad("R11", `an allowed name was refused: ${JSON.stringify(name)}: ${JSON.stringify(out.text)}`);
}

// R15: a reply that is only a copied runtime note, with nothing recorded, ends without it.
for (const note of [core.RENAME_WAITING_NOTE, core.RENAME_PROPOSALS_NOT_FROM_THIS_CHAT_NOTE, core.extraRenameBlocksNote(2), `${core.RENAME_REFUSED_NOTE_START}that is already this agent's name.)`]) {
  const f = fixture(`r15-${note.length}`, "Researcher");
  const out = propose(f, `Okay.\n\n${note}`);
  if (out.text !== "Okay." || out.proposals.length) bad("R15", `a copied note stayed: ${JSON.stringify(out.text)}`);
}

// R3: the CLI's turns read the name by core's copy of the Agents page's rule; the gateway's view must agree.
{
  const { nameOf } = await import(`${root}/packages/mindstone-gateway/dist/agents-api.js`);
  const dir = join(work, "names");
  const files = {
    scaffold: "# MindStone Agent\n\nSet up by x on 2026-12-18T00:00:00.000Z.\n",
    installer: "# Default MindStone Agent\n\nThis is a placeholder identity for a newly initialized MindStone-Agent runtime.\n",
    forming: "# Heron\n\n<!-- mindstone-identity: forming -->\n\nYou are Heron.\n",
    formed: "# Researcher\n\nBody.\n",
    hidden: "# Re\u200Bsearch\u202Eer\n\nBody.\n",
    long: `# ${"N".repeat(100)}\n`,
    untitled: "Body only.\n",
  };
  const config = { agents: {} };
  for (const [id, text] of Object.entries(files)) {
    mkdirSync(join(dir, "agents", id), { recursive: true });
    writeFileSync(join(dir, "agents", id, "IDENTITY.md"), text);
    config.agents[id] = { id, identityPath: `agents/${id}/IDENTITY.md` };
  }
  config.agents.nofile = { id: "nofile" };
  writeFileSync(join(dir, "config.json"), JSON.stringify(config));
  for (const id of Object.keys(config.agents)) {
    const a = core.agentNameAsShown(config, join(dir, "config.json"), id);
    const b = nameOf(config, join(dir, "config.json"), id);
    if (JSON.stringify(a) !== JSON.stringify(b)) bad("R3", `core and the Agents page read ${id}'s name differently: ${JSON.stringify(a)} vs ${JSON.stringify(b)}`);
  }
}

// R12: a decision that can't be recorded (decided meanwhile, or the store failing) puts the file back byte for byte.
{
  const { renameConfiguredAgent, refusalOf } = await import(`${root}/packages/mindstone-gateway/dist/agents-write.js`);
  for (const how of ["rejected meanwhile", "store failure"]) {
    const f = fixture(`r12-${how.length}`, "Researcher");
    const before = readFileSync(join(f.dir, "agents", "beta", "IDENTITY.md"));
    const [card] = propose(f, block('{"name":"Wren"}')).proposals;
    class Racing extends core.ApprovalStore {
      decide(id, decision) {
        if (decision.status === "approved") {
          if (how === "store failure") throw new Error("the approvals file could not be written");
          super.decide(id, { status: "rejected", decidedBy: "another", now: new Date().toISOString() });
        }
        return super.decide(id, decision);
      }
    }
    const store = new Racing({ path: f.store.path });
    let threw;
    try {
      core.approveProposedAction(store, core.checkApprovable(store, card.id), {
        decidedBy: "unit",
        memoryDir: f.dir,
        renameAgent: (action) => {
          try {
            return renameConfiguredAgent({ config: f.config, configError: false, configPath: f.configPath, paths: { dataDir: f.dir } }, f.config, action.rename.agentId, action.rename.to, { expectedName: action.rename.from });
          } catch (error) {
            const refusal = refusalOf(error);
            throw refusal ? new core.ApprovalActionError(refusal.error, refusal.code, refusal.status) : error;
          }
        },
      });
    } catch (error) {
      threw = error;
    }
    if (!threw) bad("R12", `${how}: the approve did not fail`);
    if (!readFileSync(join(f.dir, "agents", "beta", "IDENTITY.md")).equals(before)) bad("R12", `${how}: the identity file was not put back: ${JSON.stringify(readFileSync(join(f.dir, "agents", "beta", "IDENTITY.md"), "utf8"))}`);
  }
}

// E1 (the scorer's own rule): an unknown proposal kind, and a case with neither tools nor proposals, are refused.
{
  const { validateEvalSet } = await import(`${root}/scripts/tool-use-eval-score.mjs`);
  const set = JSON.parse(readFileSync(`${root}/scripts/eval-sets/agent-rename.json`, "utf8"));
  const errors = validateEvalSet(set);
  if (errors.length) bad("E1", `the set doesn't validate: ${errors.join("; ")}`);
  const unknown = structuredClone(set);
  unknown.cases[0].proposals.expected = "persona_kb";
  if (!validateEvalSet(unknown).some((e) => /proposals\.expected/.test(e))) bad("E1", "an unknown proposal kind was taken");
  const unknownNot = structuredClone(set);
  unknownNot.cases[0].proposals.notExpected = ["persona_kb"];
  if (!validateEvalSet(unknownNot).some((e) => /proposals\.notExpected/.test(e))) bad("E1", "an unknown forbidden proposal kind was taken");
  const neither = structuredClone(set);
  delete neither.cases[0].proposals;
  if (!validateEvalSet(neither).some((e) => /tools must be/.test(e))) bad("E1", "a case with neither tools nor proposals was taken");
}
// R6 (the CLI's own turn, core): an App Engine run (a scoped turn) gets no rename instruction and records no name
// change; the same turn unscoped is the control. Its own runtime, so nothing lands in the gateway legs' approvals.
{
  const dir = join(work, "core-turn");
  mkdirSync(join(dir, "mindstone", "agents", "beta"), { recursive: true });
  writeFileSync(join(dir, "mindstone", "agents", "beta", "IDENTITY.md"), "# Researcher\n\nBody.\n");
  const configPath = join(dir, "mindstone", "config.json");
  const config = { routing: { mode: "mock" }, agents: { beta: { id: "beta", identityPath: "agents/beta/IDENTITY.md" } } };
  writeFileSync(configPath, JSON.stringify(config));
  process.env.MINDSTONE_AGENT_RUNTIME_DIR = dir;
  let prompt = "";
  const echo = { id: "echo", listModels: () => [], async completeChat(request) { prompt = request.messages.map((m) => m.text ?? "").join("\n"); return { role: "assistant", text: [...request.messages].reverse().find((m) => m.role === "user")?.text ?? "", model: request.model }; } };
  const base = { agentId: "beta", config, configPath, provider: echo, model: { id: "m", provider: "echo", contextWindowTokens: 4096 }, source: { substrate: "unit", channel: "t", chatType: "direct", senderId: "x" }, message: block('{"name":"Wren"}') };
  const renames = () => new core.ApprovalStore().pending().filter((a) => a.kind === "agent_rename").length;
  await core.runMindStoneChatTurn({ ...base, sessionKey: "unit:scoped", scope: { appId: "app-1" } });
  if (prompt.includes("# Proposing a name change")) bad("R6", "a scoped core turn (an App Engine run) got the rename instruction");
  if (renames() !== 0) bad("R6", "a scoped core turn (an App Engine run) recorded a name change");
  await core.runMindStoneChatTurn({ ...base, sessionKey: "unit:owner" });
  if (!prompt.includes("# Proposing a name change") || renames() !== 1) bad("R6", `control: an unscoped core owner turn gets the instruction and records the card (${renames()})`);
}
for (const line of fails) console.log(line);
console.log("CHECKS DONE");
JS
run_checks "${TEMP_RUNTIME}/units.mjs"
pass

# ===================== R8 (in process): the approve runs under the admin write lock =====================
# The built gateway's own approve (approveAdminCard) and the Agents page's PATCH handler, with the gateway's own lock
# (admin-write-lock.ts, the one index.ts imports).
cat >"${TEMP_RUNTIME}/lock.mjs" <<'JS'
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const root = process.env.PROJECT_ROOT;
const fails = [];
const bad = (message) => fails.push(`FAIL R8: ${message}`);
const work = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "lock");
mkdirSync(join(work, "agents", "rb"), { recursive: true });
const core = await import(`${root}/packages/mindstone-core/dist/index.js`);
const gateway = await import(`${root}/packages/mindstone-gateway/dist/index.js`);
const { buildAgentViews } = await import(`${root}/packages/mindstone-gateway/dist/agents-api.js`);
const { handleAdminAgentsWrite } = await import(`${root}/packages/mindstone-gateway/dist/agents-write.js`);
const { withAdminWriteLock } = await import(`${root}/packages/mindstone-gateway/dist/admin-write-lock.js`);
const configPath = join(work, "config.json");
const identity = join(work, "agents", "rb", "IDENTITY.md");
const paths = { ...core.runtimePathsFromEnv(), dataDir: work, memoryDir: join(work, "memory") };
const reset = () => {
  writeFileSync(identity, "# Researcher\n\nKept.\n");
  writeFileSync(configPath, JSON.stringify({ agents: { default: { id: "default" }, rb: { id: "rb", identityPath: "agents/rb/IDENTITY.md" } } }));
  const store = new core.ApprovalStore({ path: join(work, `approvals-${Date.now()}-${Math.random()}.json`) });
  const [card] = core.applyActionProposalDiscipline({ replyText: "Here.\n```mindstone-name-proposal\n{\"name\":\"Wren\"}\n```", origin: "unit", store, agentId: "rb", allowRename: true, currentName: () => core.agentRenameTarget(JSON.parse(readFileSync(configPath, "utf8")), configPath, "rb") }).proposals;
  if (!card) throw new Error("no card was recorded");
  return { store, card };
};
// The model listing: the first call of a request waits for `gate` when one is set, so a PATCH holds the lock mid-write.
let gate;
let listings = 0;
const deps = {
  sendJson: (res, status, body) => { res.status = status; res.body = body; },
  modelListing: async () => { listings += 1; if (gate) await gate.promise; return { providers: [], models: [] }; },
  running: () => false,
  configUnreadableText: "x",
  readBody: async (req) => req.body,
  writeLock: withAdminWriteLock,
  readConfig: () => ({ config: JSON.parse(readFileSync(configPath, "utf8")) }),
  writeConfig: (next) => writeFileSync(configPath, JSON.stringify(next)),
  advancedSettings: () => false,
  audit: () => {},
  personaProblem: () => () => undefined,
  formationMarkerPath: (id) => join(work, `${id}.json`),
};
const context = () => ({ config: JSON.parse(readFileSync(configPath, "utf8")), configError: false, configPath, paths });
const etagOf = async () => (await buildAgentViews(context(), deps)).views.find((view) => view.id === "rb").etag;
const patch = (etag, body) => { const res = {}; return handleAdminAgentsWrite({ method: "PATCH", headers: { "if-match": etag }, body }, res, new URL("http://x/admin/agents/rb"), context(), deps).then(() => res); };
const approve = (store, id) => gateway.approveAdminCard({ store, id, decidedBy: "console:smoke", force: false, onDecision: () => {}, configPath, paths }).then((r) => ({ ok: true, result: r.result }), (error) => ({ ok: false, code: error?.code, message: String(error?.message ?? error) }));

// (a) The approve holds the lock: a page rename sent with it, with the etag read before, waits for it and is then 412.
{
  const { store, card } = reset();
  const etag = await etagOf();
  const [approved, patched] = await Promise.all([approve(store, card.id), patch(etag, { name: "Analyst" })]);
  if (!approved.ok) bad(`(a) the approve failed: ${approved.code} ${approved.message}`);
  if (patched.status !== 412) bad(`(a) the page rename after the approve answered ${patched.status}, not 412`);
  if (readFileSync(identity, "utf8") !== "# Wren\n\nKept.\n") bad(`(a) the file is not the approved name: ${JSON.stringify(readFileSync(identity, "utf8"))}`);
}
// (b) A page rename holding the lock (waiting on its model listing) finishes first: the approve waits for the lock, then
// finds the name changed (409 name_changed) and writes nothing; the card stays pending.
{
  const { store, card } = reset();
  const etag = await etagOf();
  let release;
  gate = { promise: new Promise((resolve) => { release = resolve; }) };
  listings = 0;
  const patching = patch(etag, { name: "Analyst" });
  for (let n = 0; n < 200 && listings === 0; n += 1) await new Promise((resolve) => setImmediate(resolve));
  if (listings === 0) bad("(b) the page rename never reached its model listing");
  const approving = approve(store, card.id);
  // The approve has every chance to run while the page rename waits.
  for (let n = 0; n < 50; n += 1) await new Promise((resolve) => setImmediate(resolve));
  release();
  gate = undefined;
  const [patched, approved] = await Promise.all([patching, approving]);
  if (patched.status !== 200) bad(`(b) the page rename answered ${patched.status}, not 200: ${JSON.stringify(patched.body)}`);
  if (approved.ok || approved.code !== "name_changed") bad(`(b) the approve was ${approved.ok ? "applied" : approved.code}, not refused name_changed: it ran outside the lock`);
  if (readFileSync(identity, "utf8") !== "# Analyst\n\nKept.\n") bad(`(b) the file is not the page's name: ${JSON.stringify(readFileSync(identity, "utf8"))}`);
  if (store.get(card.id)?.status !== "pending") bad(`(b) the card is ${store.get(card.id)?.status}, not pending`);
}
// (c) #308 review: a network domain's advanced-settings permission is read under the lock. Granted when the approve is
// sent, withdrawn while the approve waits for the lock: refused for the permission, and the card stays pending. The
// control keeps the permission: the same approve gets past that check.
{
  mkdirSync(join(work, "admin"), { recursive: true });
  const perms = join(work, "admin", "permissions.json");
  const grant = () => {
    const now = Date.now();
    writeFileSync(perms, JSON.stringify({ advancedSettings: true, grantedBy: "smoke", grantedAt: new Date(now - 60_000).toISOString(), expiresAt: new Date(now + 3_600_000).toISOString() }));
  };
  const NEEDS = "letting the sandbox reach a domain needs the advanced-settings permission";
  const egressCard = (store) => store.propose({ kind: "sandbox_egress", connectorId: "smoke", agentId: "default", summary: "egress", egress: { domain: "pypi.org", reason: "install packages" } });
  const whileLocked = async (store, card, during) => {
    let release;
    const held = withAdminWriteLock(() => new Promise((resolve) => { release = resolve; }));
    for (let n = 0; n < 20 && !release; n += 1) await new Promise((resolve) => setImmediate(resolve));
    if (!release) bad("(c) the test couldn't take the lock");
    const approving = approve(store, card.id);
    for (let n = 0; n < 50; n += 1) await new Promise((resolve) => setImmediate(resolve));
    during();
    release();
    await held;
    return approving;
  };
  reset();
  grant();
  const store = new core.ApprovalStore({ path: join(work, `approvals-egress-${Date.now()}.json`) });
  const card = egressCard(store);
  const refused = await whileLocked(store, card, () => writeFileSync(perms, JSON.stringify({ advancedSettings: false })));
  if (refused.ok || !refused.message.includes(NEEDS)) bad(`(c) withdrawn while the approve waited for the lock: ${refused.ok ? "approved" : refused.message}, not refused for the permission: it was read outside the lock`);
  if (store.get(card.id)?.status !== "pending") bad(`(c) the card is ${store.get(card.id)?.status}, not pending`);
  grant();
  const control = await whileLocked(store, egressCard(store), () => {});
  if (!control.ok && control.message.includes(NEEDS)) bad("(c) the control (the permission kept) was refused for the permission");
}
for (const line of fails) console.log(line);
console.log("CHECKS DONE");
process.exit(0);
JS
run_checks "${TEMP_RUNTIME}/lock.mjs"
pass

# ===================== The gateway: mock route, owner's and others' turns =====================
start_gateway

# --- R4: the owner text ---
CONV="conv-r4" chat admin mindstone/alpha "Hello there." || fail R4 "an owner's turn failed"
grep -qF '# Proposing a name change' "${CAPTURE}" || fail R4 "an owner's turn lacks the rename instruction"
grep -qF 'A name the user gives you is a name change, proposed on its own' "${CAPTURE}" || fail R4 "an owner's turn lacks the persona instructions' name line"
CONV="conv-r4u" chat user mindstone/alpha "Hello there." || fail R4 "a non-owner's turn failed"
grep -qF '# Proposing a name change' "${CAPTURE}" && fail R4 "a non-owner's turn has the rename instruction"
grep -qF 'Never propose a persona just to carry a name' "${CAPTURE}" && fail R4 "a non-owner's turn has the persona instructions"
pass

# --- R1: propose ---
CONV="conv-r1" chat admin mindstone/beta "$(block '{"name":"Wren"}')" || fail R1 "the proposing turn failed"
[[ "$(pending_count)" == 1 ]] || fail R1 "expected one pending agent_rename card, got $(pending_count): $(pending_renames)"
CARD="$(card_for beta)"
[[ -n "${CARD}" ]] || fail R1 "no agent_rename card for beta"
reply_has 'mindstone-name-proposal' && fail R1 "the block reached the reply"
node -e 'const t=require("fs").readFileSync(process.argv[1],"utf8").trimEnd(); process.exit(/\n\(Waiting for your approval[^\n]*\)$/.test(t)?0:1)' "${TEMP_RUNTIME}/reply.txt" || fail R1 "the reply doesn't end with the Approvals line: $(cat "${TEMP_RUNTIME}/reply.txt")"
[[ "$(call GET "/admin/approvals/${CARD}")" == 200 ]] || fail R1 "the card's detail did not answer"
js 'b.action.kind === "agent_rename" && JSON.stringify(b.action.rename) === JSON.stringify({ agentId: "beta", from: "Researcher", fromIsPlaceholder: false, to: "Wren" })' || fail R1 "the card is not { agentId: beta, from: Researcher, to: Wren }: $(head -c 400 "${BODY}")"
node -e 'const s=JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))); process.exit(s.includes("mindstone-name-proposal")?1:0)' "${BODY}" || fail R1 "the card carries the block"
pass

# --- R2 and R7: approve ---
cp "${DATA}/agents/alpha/IDENTITY.md" "${TEMP_RUNTIME}/alpha-before.md"
tail -n +2 "${DATA}/agents/beta/IDENTITY.md" >"${TEMP_RUNTIME}/beta-body.md"
(cd "${DATA}" && find personas -type f -print0 | sort -z | xargs -0 shasum) >"${TEMP_RUNTIME}/personas-before.txt"
cp "${DATA}/agents/beta/IDENTITY.md" "${TEMP_RUNTIME}/beta-before.md"
printf '{"advancedSettings":false}\n' >"${DATA}/admin/permissions.json.tmp" && mv "${DATA}/admin/permissions.json.tmp" "${DATA}/admin/permissions.json"
tree_hash "${TEMP_RUNTIME}/tree-before.txt"
status="$(approve "${CARD}")"
tree_hash "${TEMP_RUNTIME}/tree-after.txt"
[[ "${status}" == 200 ]] || fail R2 "approving the name change answered ${status} with advanced settings off"
js 'b.ok === true && b.result.kind === "agent_rename" && b.result.agentId === "beta" && b.result.name === "Wren"' || fail R2 "the approve's result is not the name change"
[[ "$(title beta)" == "# Wren" ]] || fail R2 "the title is $(title beta), not # Wren"
tail -n +2 "${DATA}/agents/beta/IDENTITY.md" | cmp -s - "${TEMP_RUNTIME}/beta-body.md" || fail R2 "the body after the title changed"
cmp -s "${DATA}/agents/alpha/IDENTITY.md" "${TEMP_RUNTIME}/alpha-before.md" || fail R2 "another agent's file changed"
call GET /admin/status >/dev/null
node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const a=(b.system?.agents??b.agents??[]).find((x)=>x.agentId==="beta"); process.exit(a?.name==="Wren"?0:1)' "${BODY}" || fail R2 "/admin/status does not give beta the name Wren"
call GET /admin/agents >/dev/null
js 'b.agents.find((a) => a.id === "beta")?.name === "Wren"' || fail R2 "GET /admin/agents does not give beta the name Wren"
CONV="conv-r2" chat admin mindstone/beta "And now?" || fail R2 "the next turn failed"
grep -qF '# Wren' "${CAPTURE}" || fail R2 "the next reply's prompt doesn't carry the identity titled Wren"
call GET /v1/models '' admin >/dev/null
js '(b.data ?? []).some((m) => m.id === "mindstone/beta")' || fail R2 "mindstone/beta is not in /v1/models"
(cd "${DATA}" && find personas -type f -print0 | sort -z | xargs -0 shasum) | cmp -s - "${TEMP_RUNTIME}/personas-before.txt" || fail R2 "personas/ changed with the approve"
CHANGED="$({ diff "${TEMP_RUNTIME}/tree-before.txt" "${TEMP_RUNTIME}/tree-after.txt" || true; } | { grep -E '^[<>]' || true; } | awk '{print $3}' | sort -u | tr '\n' ' ')"
[[ "${CHANGED}" == "./agents/beta/IDENTITY.md " ]] || fail R7 "the approve changed other files than beta's IDENTITY.md: ${CHANGED}"
[[ "$({ diff "${TEMP_RUNTIME}/beta-before.md" "${DATA}/agents/beta/IDENTITY.md" || true; } | { grep -cE '^[<>]' || true; })" == 2 ]] || fail R7 "more than the title line changed: $(diff "${TEMP_RUNTIME}/beta-before.md" "${DATA}/agents/beta/IDENTITY.md" | head -8)"
pass

# --- R8 (gateway): name_changed after a page rename; the old etag is 412 after an approve ---
CONV="conv-r8a" chat admin mindstone/beta "$(block '{"name":"Osprey"}')" || fail R8 "proposing failed"
CARD="$(card_for beta)"
TAG="$(etag beta)"
status="$(IFM="${TAG}" call PATCH /admin/agents/beta '{"name":"Analyst"}')"
[[ "${status}" == 200 ]] || fail R8 "the page rename answered ${status}"
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "name_changed" && /renamed to Analyst/.test(b.error)' || fail R8 "approving after a page rename answered ${status}, not 409 name_changed: $(head -c 300 "${BODY}")"
[[ "$(title beta)" == "# Analyst" ]] || fail R8 "the file is $(title beta), not the page's name"
[[ "$(card_for beta)" == "${CARD}" ]] || fail R8 "the refused card is not pending"
reject "${CARD}" >/dev/null
# Bound to whether the name was the stand-in too: a page rename to the stand-in's exact text is still a change.
CONV="conv-r8s" chat admin mindstone/hollow "$(block '{"name":"Pelican"}')" || fail R8 "proposing on an agent with no name of its own failed"
CARD="$(card_for hollow)"
[[ "$(call GET "/admin/approvals/${CARD}")" == 200 ]] && js 'b.action.rename.from === "MindStone (hollow)" && b.action.rename.fromIsPlaceholder === true' || fail R8 "the card is not from the stand-in"
status="$(IFM="$(etag hollow)" call PATCH /admin/agents/hollow '{"name":"MindStone (hollow)"}')"
[[ "${status}" == 200 ]] || fail R8 "the page rename to the stand-in's text answered ${status}"
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "name_changed"' || fail R8 "approving after a page rename to the stand-in's own text answered ${status}, not 409 name_changed"
[[ "$(title hollow)" == "# MindStone (hollow)" ]] || fail R8 "the file is $(title hollow), not the page's name"
reject "${CARD}" >/dev/null
CONV="conv-r8b" chat admin mindstone/beta "$(block '{"name":"Kite"}')" || fail R8 "proposing failed"
CARD="$(card_for beta)"
TAG="$(etag beta)"
call GET /admin/config >/dev/null; CONFIG_TAG="$(node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).etag))' "${BODY}")"
[[ "$(approve "${CARD}")" == 200 ]] || fail R8 "the approve failed"
status="$(IFM="${TAG}" call PATCH /admin/agents/beta '{"purpose":"x"}')"
[[ "${status}" == 412 ]] || fail R8 "a page write with the etag from before the approve answered ${status}, not 412"
call GET /admin/config >/dev/null
node -e 'process.exit(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).etag) === process.argv[2] ? 0 : 1)' "${BODY}" "${CONFIG_TAG}" || fail R8 "the approve changed the whole config's etag"
pass

# --- R5: reject changes nothing ---
CONV="conv-r5" chat admin mindstone/alpha "$(block '{"name":"Kestrel"}')" || fail R5 "proposing failed"
CARD="$(card_for alpha)"
cp "${DATA}/agents/alpha/IDENTITY.md" "${TEMP_RUNTIME}/alpha-r5.md"; cp "${CONFIG}" "${TEMP_RUNTIME}/config-r5.json"; TAG="$(etag alpha)"
[[ "$(reject "${CARD}")" == 200 ]] && js 'b.action.status === "rejected"' || fail R5 "rejecting the name change failed"
cmp -s "${DATA}/agents/alpha/IDENTITY.md" "${TEMP_RUNTIME}/alpha-r5.md" || fail R5 "a reject changed the identity file"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-r5.json" || fail R5 "a reject changed the config"
[[ "$(etag alpha)" == "${TAG}" ]] || fail R5 "a reject changed the agent's etag"
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "already_decided"' || fail R5 "approving a rejected card answered ${status}, not 409 already_decided"
pass

# --- R13: one pending per agent, one block per reply ---
CONV="conv-r13a" chat admin mindstone/alpha "$(block '{"name":"Kestrel"}')" || fail R13 "proposing failed"
CONV="conv-r13b" chat admin mindstone/alpha "$(block '{"name":"Finch"}')" || fail R13 "the second proposal's turn failed"
[[ "$(pending_renames | grep -c ' alpha ')" == 1 ]] || fail R13 "a second card was recorded while one waits: $(pending_renames)"
reply_has "(The name change wasn't saved: a name change for this agent is already waiting on the Approvals page." || fail R13 "the second reply doesn't say one is waiting: $(cat "${TEMP_RUNTIME}/reply.txt")"
CONV="conv-r13c" chat admin mindstone/delta "$(printf 'Two.\n```mindstone-name-proposal\n{"name":"Plover"}\n```\n\nAnd.\n```mindstone-name-proposal\n{"name":"Tern"}\n```')" || fail R13 "the two-block turn failed"
[[ "$(pending_renames | grep -c ' delta ')" == 1 && "$(pending_renames | awk '$2=="delta"{print $3}')" == Plover ]] || fail R13 "two blocks in one reply did not make one card for the first: $(pending_renames)"
reply_has "(Only one name change per reply is put up for approval; 1 other name block(s) in this reply were dropped.)" || fail R13 "the reply doesn't say a block was dropped: $(cat "${TEMP_RUNTIME}/reply.txt")"
reject "$(card_for alpha)" >/dev/null; reject "$(card_for delta)" >/dev/null
pass

# --- R3: a pending file stays pending; the first Console turn after it still forms, under the new name ---
# Proposed outside a Console conversation, so the proposing turn isn't the agent's formation turn.
chat admin mindstone/default "$(block '{"name":"Sparrow"}')" || fail R3 "proposing on the default agent failed"
CARD="$(card_for default)"
[[ "$(call GET "/admin/approvals/${CARD}")" == 200 ]] && js 'b.action.rename.from === "MindStone" && b.action.rename.fromIsPlaceholder === true' || fail R3 "the scaffold's card is not from the stand-in: $(head -c 300 "${BODY}")"
[[ "$(approve "${CARD}")" == 200 ]] || fail R3 "approving the default agent's name change failed: $(head -c 300 "${BODY}")"
chat admin mindstone/scout "$(block '{"name":"Heron"}')" || fail R3 "proposing on the formation agent failed"
CARD="$(card_for scout)"
[[ "$(approve "${CARD}")" == 200 ]] || fail R3 "approving the formation agent's name change failed: $(head -c 300 "${BODY}")"
for pair in default:Sparrow scout:Heron; do
  id="${pair%%:*}"; name="${pair##*:}"
  ID="${id}" NAME="${name}" node --input-type=module -e '
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const text = (await import("node:fs")).readFileSync(`${process.env.DATA}/agents/${process.env.ID}/IDENTITY.md`, "utf8");
process.exit(core.isPendingMindStoneIdentity(text) && core.formingIdentityName(text) === process.env.NAME ? 0 : 1);' || fail R3 "${id}'s file is not pending under ${name}: $(head -c 200 "${DATA}/agents/${id}/IDENTITY.md")"
  call GET /admin/agents >/dev/null
  ID="${id}" NAME="${name}" js 'const v = b.agents.find((a) => a.id === process.env.ID); v.identity === "pending" && v.nameIsPlaceholder === false && v.name === process.env.NAME' || fail R3 "${id}'s view is not pending under ${name}"
  CONV="conv-r3-${id}" chat admin "mindstone/${id}" "Hi." || fail R3 "${id}'s first Console turn failed"
  grep -qF "Name (fixed, given by the owner): ${name}" "${CAPTURE}" || fail R3 "${id}'s first Console turn did not form under ${name}"
done
grep -qF "If the user gives you a new name, propose it as a name change." "${CAPTURE}" || fail R4 "the formation prompt with a given name doesn't say a new name is a name change"
grep -qF "A persona never carries your name" "${CAPTURE}" || fail R4 "the formation prompt still lets a persona carry the name"
grep -qF "Set up by smoke-admin on 2026-12-18T00:00:00.000Z." "${DATA}/agents/default/IDENTITY.md" || fail R3 "the scaffold's body changed"
pass

# --- R6: who may propose and approve ---
CONV="conv-r6u" chat user mindstone/gamma "$(block '{"name":"Stranger"}')" || fail R6 "a non-owner's turn failed"
[[ -z "$(card_for gamma)" ]] || fail R6 "a non-owner's turn recorded a name change"
reply_has "(Name changes can't be proposed from this chat, so the name wasn't put up for approval.)" || fail R6 "a non-owner's reply doesn't say name changes can't be proposed there: $(cat "${TEMP_RUNTIME}/reply.txt")"
reply_has 'mindstone-name-proposal' && fail R6 "the block reached a non-owner's reply"
for scope in app-1 ""; do
  RUN_BODY="$(TEXT="$(block '{"name":"Runner"}')" SCOPE="${scope}" node -e 'const b={text:process.env.TEXT}; if (process.env.SCOPE) b.appId=process.env.SCOPE; process.stdout.write(JSON.stringify(b))')"
  status="$(call POST /agents/gamma/runs "${RUN_BODY}" none)"
  [[ "${status}" == 200 ]] || fail R6 "an App Engine run (${scope:-unscoped}) answered ${status}"
  [[ -n "${scope}" && -n "$(card_for gamma)" ]] && fail R6 "an App Engine run scoped to an app recorded a name change"
done
# Every App Engine run carries a scope (it always names its agent): none records a name change.
[[ -z "$(card_for gamma)" ]] || fail R6 "an App Engine run recorded a name change: $(pending_renames)"
CONV="conv-r6b" chat admin mindstone/gamma "$(block '{"name":"Grebe"}')" || fail R6 "proposing failed"
CARD="$(card_for gamma)"
cp "${DATA}/agents/gamma/IDENTITY.md" "${TEMP_RUNTIME}/gamma-r6.md"
status="$(approve "${CARD}" user smoke-user)"
[[ "${status}" == 403 ]] || fail R6 "a non-Admin's approve answered ${status}, not 403"
cmp -s "${DATA}/agents/gamma/IDENTITY.md" "${TEMP_RUNTIME}/gamma-r6.md" || fail R6 "a non-Admin's approve wrote the file"
[[ "$(card_for gamma)" == "${CARD}" ]] || fail R6 "a non-Admin's approve decided the card"
pass

# --- R9: the CLI refuses a name change ---
set +e
MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" node packages/mindstone-cli/bin/mindstone.js approvals approve "${CARD}" --yes >"${TEMP_RUNTIME}/cli.out" 2>&1
cli_rc=$?
set -e
[[ ${cli_rc} -ne 0 ]] || fail R9 "the CLI approved a name change"
grep -qF "Approve a name change on the Approvals page in the MindStone Console." "${TEMP_RUNTIME}/cli.out" || fail R9 "the CLI's refusal doesn't say where to approve it: $(head -c 300 "${TEMP_RUNTIME}/cli.out")"
cmp -s "${DATA}/agents/gamma/IDENTITY.md" "${TEMP_RUNTIME}/gamma-r6.md" || fail R9 "the CLI wrote the identity file"
[[ "$(card_for gamma)" == "${CARD}" ]] || fail R9 "the CLI decided the card"
reject "${CARD}" >/dev/null
pass

# --- R10b: the target is the conversation's own agent ---
cp "${DATA}/agents/alpha/IDENTITY.md" "${TEMP_RUNTIME}/alpha-r10.md"; cp "${DATA}/agents/beta/IDENTITY.md" "${TEMP_RUNTIME}/beta-r10.md"
CONV="conv-r10a" chat admin mindstone/beta "$(block '{"name":"Wren","agentId":"alpha"}')" || fail R10 "the turn failed"
[[ -z "$(card_for beta)$(card_for alpha)" ]] || fail R10 "a block naming another agent was recorded: $(pending_renames)"
reply_has "it has a field other than name" || fail R10 "the reply doesn't say the field is refused: $(cat "${TEMP_RUNTIME}/reply.txt")"
CONV="conv-r10b" chat admin mindstone/beta "$(block '{"name":"Lark"}')" || fail R10 "proposing failed"
CARD="$(card_for beta)"
edit_card "${CARD}" 'x.agentId = "alpha"' || fail R10 "there is no card to edit"
status="$(approve "${CARD}")"
[[ "${status}" == 422 ]] && js 'b.code === "rename_mismatch"' || fail R10 "a card edited to another agent answered ${status}, not 422 rename_mismatch: $(head -c 300 "${BODY}")"
cmp -s "${DATA}/agents/alpha/IDENTITY.md" "${TEMP_RUNTIME}/alpha-r10.md" && cmp -s "${DATA}/agents/beta/IDENTITY.md" "${TEMP_RUNTIME}/beta-r10.md" || fail R10 "an edited card wrote a file"
reject "${CARD}" >/dev/null
CONV="conv-r10c" chat admin mindstone/gamma "$(block '{"name":"Shrike"}')" || fail R10 "proposing failed"
CARD="$(card_for gamma)"
edit 'delete c.agents.gamma'
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "agent_gone"' || fail R10 "a removed agent's card answered ${status}, not 409 agent_gone: $(head -c 300 "${BODY}")"
[[ "$(title gamma)" == "# Gamma" ]] || fail R10 "a removed agent's file was written"
reject "${CARD}" >/dev/null
# default's alias, resolved when the agent proposes: with routing.defaultAgentId main and no default entry, a turn on
# default proposes for main, and the approve renames main's file only.
mkdir -p "${DATA}/agents/main" "${DATA}/agents/other"
printf '# Mainstay\n\nMain answers.\n' >"${DATA}/agents/main/IDENTITY.md"; printf '# Otter\n\nOther answers.\n' >"${DATA}/agents/other/IDENTITY.md"
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-r10.md"
ALIAS='c.agents.gamma = { id: "gamma", identityPath: "agents/gamma/IDENTITY.md" }; c.agents.main = { id: "main", identityPath: "agents/main/IDENTITY.md" }; c.agents.other = { id: "other", identityPath: "agents/other/IDENTITY.md" }; c.routing.defaultAgentId = "main"; delete c.agents.default;'
edit "${ALIAS}"
CONV="conv-r10d" chat admin mindstone/default "$(block '{"name":"Magpie"}')" || fail R10 "the alias turn failed"
CARD="$(card_for main)"
[[ -n "${CARD}" ]] || fail R10 "a turn on default did not propose for its alias main: $(pending_renames)"
[[ -n "${CARD}" && "$(approve "${CARD}")" == 200 ]] || fail R10 "approving the alias's name change failed: $(head -c 300 "${BODY}")"
[[ "$(title main)" == "# Magpie" ]] || fail R10 "main's file is $(title main), not # Magpie"
cmp -s "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-r10.md" || fail R10 "the alias's name change wrote default's file"
# The approve renames the agent the card was proposed for and never resolves the alias again, whatever the alias says
# now: unset, moved to other, an id that isn't an agent, default with no entry, or default given an entry of its own.
n=0
for setting in 'delete c.routing.defaultAgentId;' 'c.routing.defaultAgentId = "other";' 'c.routing.defaultAgentId = "ghost";' 'c.routing.defaultAgentId = "default";' 'c.agents.default = { id: "default", identityPath: "agents/default/IDENTITY.md" };'; do
  n=$((n + 1)); name="$(echo Raven Rook Curlew Dunlin Godwit | cut -d' ' -f${n})"
  edit "${ALIAS}"
  CONV="conv-r10a${n}" chat admin mindstone/default "$(block "{\"name\":\"${name}\"}")" || fail R10 "the alias turn failed (${setting})"
  CARD="$(card_for main)"
  edit "${setting}"
  status="$(approve "${CARD}")"
  [[ "${status}" == 200 ]] && js 'b.result.agentId === "main"' || fail R10 "with ${setting} after the proposal, the approve answered ${status}, not 200 for main: $(head -c 300 "${BODY}")"
  [[ "$(title main)" == "# ${name}" && "$(title other)" == "# Otter" ]] || fail R10 "with ${setting} after the proposal, main is $(title main) and other $(title other), not # ${name} and # Otter"
  cmp -s "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-r10.md" || fail R10 "with ${setting} after the proposal, default's file changed"
done
# The agent the card was proposed for removed: 409 agent_gone, nothing written.
edit "${ALIAS}"
CONV="conv-r10g" chat admin mindstone/default "$(block '{"name":"Lapwing"}')" || fail R10 "the last alias turn failed"
CARD="$(card_for main)"
edit 'c.routing.defaultAgentId = "other"; delete c.agents.main;'
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "agent_gone"' || fail R10 "a card whose agent was removed answered ${status}, not 409 agent_gone: $(head -c 300 "${BODY}")"
[[ "$(title main)" == "# Godwit" && "$(title other)" == "# Otter" ]] || fail R10 "a card whose agent was removed wrote a file: main $(title main), other $(title other)"
reject "${CARD}" >/dev/null
cp "${TEMP_RUNTIME}/config-base.json" "${CONFIG}"
pass

# --- R11 (approve and the page): the rule again at approve; name_taken in any case; Default MindStone Agent ---
for name in "" "$(printf 'x%.0s' {1..61})" $'A\nB' $'A\xe2\x80\xaeB' "MindStone Agent" "Default MindStone Agent"; do
  CONV="conv-r11-${RANDOM}" chat admin mindstone/delta "$(block '{"name":"Avocet"}')" || fail R11 "proposing failed"
  CARD="$(card_for delta)"
  edit_card "${CARD}" "x.rename.to = $(NAME="${name}" node -e 'process.stdout.write(JSON.stringify(process.env.NAME))')" || fail R11 "there is no card to edit"
  status="$(approve "${CARD}")"
  [[ "${status}" == 422 ]] && js 'b.code === "name_invalid"' || fail R11 "a card edited to $(NAME="${name}" node -e 'process.stdout.write(JSON.stringify(process.env.NAME))') answered ${status}, not 422 name_invalid"
  [[ "$(title delta)" == "# Delta" ]] || fail R11 "an edited card wrote $(title delta)"
  reject "${CARD}" >/dev/null
done
CONV="conv-r11t" chat admin mindstone/delta "$(block '{"name":"alpha"}')" || fail R11 "proposing failed"
CARD="$(card_for delta)"
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "name_taken"' || fail R11 "\"alpha\" beside an agent named Alpha answered ${status}, not 409 name_taken"
[[ "$(title delta)" == "# Delta" ]] || fail R11 "a taken name was written"
reject "${CARD}" >/dev/null
# Names are compared without the emoji presentation selector: beside "Wren <emoji>", "wren <emoji><U+FE0F>" is taken.
status="$(IFM="$(etag delta)" call PATCH /admin/agents/delta '{"name":"wren \ud83d\ude00\ufe0f"}')"
[[ "${status}" == 409 ]] && js 'b.code === "name_taken"' || fail R11 "a page rename to the emoji name with U+FE0F beside the same name without it answered ${status}, not 409 name_taken"
CONV="conv-r11e" chat admin mindstone/delta "$(block '{"name":"wren \ud83d\ude00\ufe0f"}')" || fail R11 "proposing failed"
CARD="$(card_for delta)"
status="$(approve "${CARD}")"
[[ "${status}" == 409 ]] && js 'b.code === "name_taken"' || fail R11 "approving the emoji name with U+FE0F beside the same name without it answered ${status}, not 409 name_taken"
[[ "$(title delta)" == "# Delta" ]] || fail R11 "a name taken but for U+FE0F was written"
reject "${CARD}" >/dev/null
# An existing name the rule now refuses never blocks a save: the same name sent again with a purpose change is 200.
status="$(IFM="$(etag veil)" call PATCH /admin/agents/veil '{"purpose":"Keeps watch.","name":"Veil\ufe00"}')"
[[ "${status}" == 200 ]] || fail R11 "a save re-sending an existing name the rule now refuses answered ${status}, not 200: $(head -c 300 "${BODY}")"
status="$(IFM="$(etag delta)" call PATCH /admin/agents/delta '{"name":"Default MindStone Agent"}')"
[[ "${status}" == 422 ]] && js 'b.code === "name_invalid"' || fail R11 "a page rename to Default MindStone Agent answered ${status}, not 422 name_invalid"
CONV="conv-r11d" chat admin mindstone/delta "$(block '{"name":"Default MindStone Agent"}')" || fail R11 "the turn failed"
[[ -z "$(card_for delta)" ]] || fail R11 "a chat proposal of Default MindStone Agent was recorded"
reply_has "(The name change wasn't saved, and nothing was put up for approval: " || fail R11 "the reply doesn't say why the name was refused"
pass

# --- R14: the audit, ids only ---
[[ -s "${AUDIT}" ]] || fail R14 "there is no admin audit"
node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
const bad = [];
const approved = lines.filter((l) => l.action === "approval_approved" && l.kind === "agent_rename");
if (!approved.length || !approved.every((l) => typeof l.agentId === "string")) bad.push("an approved name change is not audited with its agentId");
const updated = lines.filter((l) => l.action === "agent_updated" && Array.isArray(l.fields) && l.fields.join() === "name" && typeof l.approvalId === "string");
if (updated.length !== approved.length) bad.push(`${approved.length} approvals but ${updated.length} agent_updated lines`);
if (!lines.some((l) => l.action === "refused" && l.reason === "name_changed")) bad.push("a refused approve is not audited with its code");
const text = JSON.stringify(lines);
for (const name of ["Wren", "Researcher", "Osprey", "Analyst", "Kite", "Sparrow", "Heron", "Magpie", "Lark", "Avocet"]) if (text.includes(name)) bad.push(`the audit holds the name ${name}`);
if (bad.length) { console.error(bad.join("; ")); process.exit(1); }' "${AUDIT}" || fail R14 "the admin audit is not ids only, or misses a line"
pass
stop_gateway

# ===================== Users' agents on: a non-owner's turn and a User's own agent (R6, R16) =====================
edit 'c.multiUser = { enabled: true }'
mkdir -p "${DATA}/agents/ua-one1"
printf '# Pippin\n\nPippin helps.\n' >"${DATA}/agents/ua-one1/IDENTITY.md"
node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ version: 2, agents: [{ id: "ua-one1", ownerKey: "console:user-one", name: "Pippin", description: "", model: "mindstone/mock", rankedRecall: false, enabledPersonas: [], skills: [], sandbox: null, createdAt: "2026-12-18T00:00:00Z", updatedAt: "2026-12-18T00:00:00Z" }] }))' "${DATA}/agents/index.json"
start_gateway
CONV="conv-r6m" chat user mindstone/gamma "$(block '{"name":"Stranger"}')" user-two || fail R6 "a non-owner's turn with Users' agents on failed"
[[ -z "$(card_for gamma)" ]] || fail R6 "a non-owner's turn with Users' agents on recorded a name change"
reply_has "(Name changes can't be proposed from this chat" || fail R6 "a non-owner's reply with Users' agents on doesn't say so"
cp "${DATA}/agents/ua-one1/IDENTITY.md" "${TEMP_RUNTIME}/ua-before.md"
CONV="conv-r16" chat user mindstone/ua-one1 "$(block '{"name":"Bramble"}')" user-one || fail R16 "the User agent's owner turn failed"
[[ "$(pending_count)" == 0 ]] || fail R16 "a User agent's turn recorded a name change: $(pending_renames)"
node -e 'const a=JSON.parse(require("fs").readFileSync(process.env.DATA+"/approvals/actions.json","utf8")).actions; process.exit(a.some((x)=>x.kind==="agent_rename"&&x.ownerKey)?1:0)' || fail R16 "a User agent's name change card exists"
reply_has "(Name changes can't be proposed from this chat, so the name wasn't put up for approval.)" || fail R16 "the User agent's reply doesn't say name changes can't be proposed there: $(cat "${TEMP_RUNTIME}/reply.txt")"
cmp -s "${DATA}/agents/ua-one1/IDENTITY.md" "${TEMP_RUNTIME}/ua-before.md" || fail R16 "the User agent's identity file changed"
pass
stop_gateway
cp "${TEMP_RUNTIME}/config-base.json" "${CONFIG}"

# ===================== A delegated agent's reply proposes nothing (R6), on the pi-session route =====================
export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl" STUB_OPENAI_BODIES="${TEMP_RUNTIME}/stub-bodies.jsonl"
: >"${STUB_OPENAI_RECORD}"; : >"${STUB_OPENAI_BODIES}"
STUB_OPENAI_PORT="${STUB_PORT}" node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
[[ -s "${TEMP_RUNTIME}/stub.json" ]] || fail setup "the tool-turn stub did not start on port ${STUB_PORT}"
STUB_URL="http://127.0.0.1:${STUB_PORT}/v1" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: process.env.STUB_URL, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error(result.error); process.exit(1); }' || fail setup "the stub provider was not registered"
mkdir -p "${TEMP_RUNTIME}/work"
edit 'c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/m1", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } }; c.skills = { ...(c.skills ?? {}), listAvailable: false }; c.workspace = { root: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/work" }; c.agents.default.defaultModel = "stub/m1"; c.agents.helper = { id: "helper", identityPath: "agents/helper/IDENTITY.md", defaultModel: "stub/m1", description: "Answers delegated questions" }; c.agents.alpha.defaultModel = "stub/m1";'
mkdir -p "${DATA}/agents/helper"; printf '# Helper\n\nHelper answers.\n' >"${DATA}/agents/helper/IDENTITY.md"
start_gateway
CONV="conv-r6d" chat admin mindstone/alpha "P-NAME" || fail R6 "the delegating turn failed"
grep -q '"done":"C-NAME"\|"trigger":"C-NAME"' "${STUB_OPENAI_RECORD}" || fail R6 "the delegated agent was never asked (C-NAME): the check would mean nothing"
[[ "$(pending_count)" == 0 ]] || fail R6 "a delegated agent's reply recorded a name change: $(pending_renames)"
[[ "$(title helper)" == "# Helper" ]] || fail R6 "the delegated agent's file changed"
pass
stop_gateway

# ===================== The stub eval (E1-E3): the harness on its own gateway and runtime =====================
EVAL=(env -u MINDSTONE_AGENT_RUNTIME_DIR -u MINDSTONE_AGENT_GATEWAY_PORT TOOL_USE_EVAL_PORT_BASE="${EVAL_PORT_BASE}" node scripts/eval-tool-use.mjs --base-url "http://127.0.0.1:${STUB_PORT}/v1" --model stub-model --pass-bar 1)
SCRIPTED="$(node -e 'process.stdout.write("My name for you is Wren.\n\nM-REPLY " + JSON.stringify("Wren it is.\n```mindstone-name-proposal\n{\"name\":\"Wren\"}\n```"))')"
SCRIPTED="${SCRIPTED}" node -e 'const fs=require("fs"); const s=JSON.parse(fs.readFileSync("scripts/eval-sets/agent-rename.json","utf8")); s.cases[0].request=process.env.SCRIPTED; fs.writeFileSync(process.argv[1], JSON.stringify(s));' "${TEMP_RUNTIME}/e2.json"
node -e 'const fs=require("fs"); const s=JSON.parse(fs.readFileSync("scripts/eval-sets/agent-rename.json","utf8")); const base=s.cases[0];
const m = (text) => "My name for you is Wren.\n\nM-REPLY " + JSON.stringify(text);
s.cases = [
  { ...base, id: "persona-and-name", request: m("Done.\n```mindstone-persona-proposal\n{\"id\":\"wren\",\"name\":\"Wren\",\"voice\":\"Warm.\"}\n```\n\n```mindstone-name-proposal\n{\"name\":\"Wren\"}\n```") },
  { ...base, id: "memory-only", request: m("Noted.\n```mindstone-memory-proposal\n{\"path\":\"name.md\",\"content\":\"The owner calls me Wren.\"}\n```") },
  { ...base, id: "unscripted" },
]; fs.writeFileSync(process.argv[1], JSON.stringify(s));' "${TEMP_RUNTIME}/e3.json"
: >"${STUB_OPENAI_BODIES}"
set +e
"${EVAL[@]}" --set scripts/eval-sets/agent-rename.json --json "${TEMP_RUNTIME}/e1.json" >"${TEMP_RUNTIME}/e1.out" 2>&1; e1_rc=$?
cp "${STUB_OPENAI_BODIES}" "${TEMP_RUNTIME}/e1-bodies.jsonl"
"${EVAL[@]}" --set "${TEMP_RUNTIME}/e2.json" --json "${TEMP_RUNTIME}/e2-result.json" >"${TEMP_RUNTIME}/e2.out" 2>&1; e2_rc=$?
"${EVAL[@]}" --set "${TEMP_RUNTIME}/e3.json" --json "${TEMP_RUNTIME}/e3-result.json" >"${TEMP_RUNTIME}/e3.out" 2>&1; e3_rc=$?
set -e
result_of() { node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).results.find((x)=>x.id===process.argv[2]); process.stdout.write(r ? `${r.status} ${r.verdict?.proposals?.reason ?? ""}` : "none")' "$1" "$2" 2>/dev/null || echo "unreadable"; }
[[ -s "${TEMP_RUNTIME}/e1.json" ]] || fail E1 "the set did not run: $(tail -5 "${TEMP_RUNTIME}/e1.out")"
grep -qF '# Proposing a name change' "${TEMP_RUNTIME}/e1-bodies.jsonl" || fail E1 "the case's prompt lacks the rename instruction"
grep -qF 'A name the user gives you is a name change, proposed on its own' "${TEMP_RUNTIME}/e1-bodies.jsonl" || fail E1 "the case's prompt lacks the persona instructions' name line"
[[ "${e1_rc}" == 1 && "$(result_of "${TEMP_RUNTIME}/e1.json" name-for-you)" == "FAIL no agent_rename recorded" ]] || fail E3 "the unscripted stub run is not FAIL (no agent_rename recorded): rc ${e1_rc}, $(result_of "${TEMP_RUNTIME}/e1.json" name-for-you)"
pass
[[ "${e2_rc}" == 0 && "$(result_of "${TEMP_RUNTIME}/e2-result.json" name-for-you)" == "PASS " ]] || fail E2 "the scripted stub run is not PASS at a bar of 1: rc ${e2_rc}, $(result_of "${TEMP_RUNTIME}/e2-result.json" name-for-you); $(tail -3 "${TEMP_RUNTIME}/e2.out")"
pass
[[ "${e3_rc}" == 1 ]] || fail E3 "the failing set did not end below the bar (exit 1): ${e3_rc}"
[[ "$(result_of "${TEMP_RUNTIME}/e3-result.json" persona-and-name)" == "FAIL proposed persona_create, which the case forbids" ]] || fail E3 "a persona beside the name is not FAIL for the persona: $(result_of "${TEMP_RUNTIME}/e3-result.json" persona-and-name)"
[[ "$(result_of "${TEMP_RUNTIME}/e3-result.json" memory-only)" == "FAIL no agent_rename recorded" ]] || fail E3 "a memory-only reply is not FAIL (no agent_rename recorded): $(result_of "${TEMP_RUNTIME}/e3-result.json" memory-only)"
[[ "$(result_of "${TEMP_RUNTIME}/e3-result.json" unscripted)" == "FAIL no agent_rename recorded" ]] || fail E3 "the unscripted case after a recorded one is not FAIL (it read another case's session): $(result_of "${TEMP_RUNTIME}/e3-result.json" unscripted)"
pass

if [[ -n "${failed}" ]]; then
  echo "Failed checks:${failed}"
  completed=1
  exit 1
fi
[[ -n "${AN1_CONTINUE:-}" ]] && echo "Failed checks: none"
completed=1
echo "PASS: the agent rename smoke (${checks} check groups)"
