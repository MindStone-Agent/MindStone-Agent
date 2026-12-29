#!/usr/bin/env bash
# The install's model allowlist, routing.availableModels (#538). Two stub providers (alpha, beta), no live model.
#   A1  unset: every model in GET /admin/models is allowed:true, and nothing else about a model changes
#   A2  a set list marks the rest allowed:false (and the listed ones true)
#   A3  the doctor flags an agent on a model outside the list (its own model, the install default it follows, the
#       routing default agent), flags an agent that names no model (it runs on Pi's own default, which the list
#       can't check) and never passes while one exists, stays quiet off the Pi routes, warns on a list it can't read
#   A4  a flagged agent's turn still runs on its own model (nothing is enforced at turn time)
#   A5  the admin API saves the key without advanced settings: narrowing, widening, replacing and clearing
#   A6  another routing key (routing.nonOwnerAgents) still needs advanced settings
#   A7  invalid values are refused (422, with or without advanced settings) and never written; the limits hold
#       at their edges; every model id Pi lists is accepted
#   A8  unset: the doctor says nothing about the list
#   A9  ids are compared exactly as /admin/models writes them (no case folding)
#   A10 a value already stored that is invalid never blocks another save, and an Admin can clear it or replace it
#       with a valid list without advanced settings
# Binds gateway port base+130; stubs pick free ports. Failures print "FAIL A<n>". Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-model-allowlist.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 130))"
cleanup() {
  for pid in ${gateway_pid:-} ${alpha_pid:-} ${beta_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Model allowlist smoke test =="
[[ -n "${SMOKE_SKIP_BUILD:-}" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
PERMS="${DATA}/admin/permissions.json"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
checks=0
# SMOKE_CONTINUE=1 records each failure and goes on (to list what a tree fails); otherwise the first stops the run.
failed=()
fail() {
  echo "FAIL $1: $2" >&2
  if [[ -n "${SMOKE_CONTINUE:-}" ]]; then failed+=("$1"); return 0; fi
  [[ -s "${BODY}" ]] && echo "  last body: $(head -c 600 "${BODY}")" >&2
  tail -n 15 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true
  exit 1
}
pass() { checks=$((checks + 1)); }

start_stub() {
  STUB_OPENAI_SENTINEL="$2" node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/$1.json" &
  echo $!
}
alpha_pid="$(start_stub alpha ALPHA-ANSWERED)"
beta_pid="$(start_stub beta BETA-ANSWERED)"
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/alpha.json" && -s "${TEMP_RUNTIME}/beta.json" ]] && break; sleep 0.1; done
port() { node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$1"; }
export ALPHA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/alpha.json")/v1" BETA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/beta.json")/v1"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
for (const [id, url] of [["alpha", process.env.ALPHA_URL!], ["beta", process.env.BETA_URL!]]) {
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: [{ id: "stub-model" }] });
  if (!result.wrote) throw new Error(`registering ${id} failed: ${result.error ?? "unknown"}`);
}
TS

# config <json>: a JS expression over `c` (the config), run against config.json.
edit() {
  EDIT="$1" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8")); eval(process.env.EDIT); fs.writeFileSync(p, JSON.stringify(c, null, 2));'
}
BASE_EDIT='
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, admin: { tokenEnv: "MS_SMOKE_ADMIN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "beta/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
c.agents = { default: { id: "default", defaultModel: "beta/stub-model" }, research: { id: "research", defaultModel: "alpha/stub-model" } };'
edit "${BASE_EDIT}"
mkdir -p "${DATA}/admin"
printf '{"advancedSettings":false}\n' > "${PERMS}"

env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="allowlist-smoke-token" MS_SMOKE_ADMIN="allowlist-smoke-admin" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done

ADMIN=(-H "Authorization: Bearer allowlist-smoke-token" -H "x-mindstone-admin-token: allowlist-smoke-admin" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
patch() { curl -s -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d "$2" "${BASE}/admin/config/$1"; }
post() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
models() { curl -s -o "${BODY}" "${ADMIN[@]}" "${BASE}/admin/models"; }
# js <expr over b, the parsed body>: exits 0 when the expression is true
js() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(eval(process.argv[2])?0:1)' "${BODY}" "$1"; }
config_has() { node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(String(JSON.stringify(c.routing?.availableModels))===process.argv[2]?0:1)' "${CONFIG}" "$1"; }
# The check's title and detail: the line naming it and the line after.
doctor() { ./scripts/mindstone doctor 2>&1 || true; }
alist() { doctor | grep -A1 -E "routing.availableModels" | tr '\n' ' '; echo; }
chat() {
  curl -s -X POST "${ADMIN[@]}" -H "x-mindstone-conversation-id: $2" \
    -d "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"which model answers?\"}]}" "${BASE}/v1/chat/completions" \
    | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{process.stdout.write(JSON.parse(s).choices?.[0]?.message?.content??s)}catch{process.stdout.write(s)}})'
}

# A8 first: with the list unset, the doctor says nothing about it.
doctor > "${TEMP_RUNTIME}/doctor.txt"
grep -q "routing.availableModels" "${TEMP_RUNTIME}/doctor.txt" && fail A8 "the doctor mentions routing.availableModels while it is unset"
grep -q "routing.model" "${TEMP_RUNTIME}/doctor.txt" || fail A8 "the doctor output is not the real report"
pass

# A1: unset lists every model as allowed, and no other field of a model changes.
models
js 'Array.isArray(b.models) && b.models.length >= 2 && b.models.every((m) => m.allowed === true)' || fail A1 "with the list unset every model should be allowed:true"
js 'b.models.some((m) => m.id === "alpha/stub-model") && b.models.some((m) => m.id === "beta/stub-model")' || fail A1 "the stub providers' models are not listed"
js 'b.models.every((m) => Object.keys(m).every((k) => ["id","provider","name","contextWindowTokens","input","allowed"].includes(k)))' || fail A1 "a model has a field other than the known ones plus allowed"
cp "${BODY}" "${TEMP_RUNTIME}/models-unset.json"
pass

# A5: the admin API saves the key without advanced settings, in both directions.
[[ "$(patch routing '{"availableModels":["alpha/stub-model","beta/stub-model"]}')" == 200 ]] || fail A5 "setting the list was refused without advanced settings"
config_has '["alpha/stub-model","beta/stub-model"]' || fail A5 "the list was not written"
[[ "$(patch routing '{"availableModels":["beta/stub-model"]}')" == 200 ]] || fail A5 "narrowing the list was refused without advanced settings"
config_has '["beta/stub-model"]' || fail A5 "the narrowed list was not written"
[[ "$(patch routing '{"availableModels":["beta/stub-model","alpha/stub-model","gamma/not-installed"]}')" == 200 ]] || fail A5 "widening the list was refused without advanced settings"
config_has '["beta/stub-model","alpha/stub-model","gamma/not-installed"]' || fail A5 "the widened list was not written"
[[ "$(patch routing '{"availableModels":["alpha/stub-model"]}')" == 200 ]] || fail A5 "replacing the list was refused without advanced settings"
[[ "$(patch routing '{"availableModels":null}')" == 200 ]] || fail A5 "clearing the list was refused without advanced settings"
config_has 'undefined' || fail A5 "clearing did not remove the list"
[[ "$(patch routing '{"availableModels":["beta/stub-model"]}')" == 200 ]] || fail A5 "setting the list again was refused"
pass

# A2: a set list marks the rest not allowed.
models
js 'b.models.filter((m) => m.allowed).map((m) => m.id).join() === "beta/stub-model"' || fail A2 "only beta/stub-model should be allowed"
js 'b.models.find((m) => m.id === "alpha/stub-model").allowed === false && b.models.length >= 2' || fail A2 "alpha/stub-model should be allowed:false"
# Nothing but the flag differs from the unset listing.
node -e 'const s=(f)=>JSON.stringify(JSON.parse(require("fs").readFileSync(f,"utf8")).models.map(({allowed,...m})=>m)); process.exit(s(process.argv[1])===s(process.argv[2])?0:1)' "${BODY}" "${TEMP_RUNTIME}/models-unset.json" || fail A2 "a field other than allowed changed when the list was set"
pass

# A3 and A4: the agent "research" is on alpha, outside the list ["beta/stub-model"]; "default" is on beta.
doctor > "${TEMP_RUNTIME}/doctor.txt"
grep -A1 -E "routing.availableModels" "${TEMP_RUNTIME}/doctor.txt" | grep -q "research (alpha/stub-model)" || fail A3 "the doctor does not flag research on alpha/stub-model: $(alist)"
grep -A1 -E "routing.availableModels" "${TEMP_RUNTIME}/doctor.txt" | grep -q "default (" && fail A3 "the doctor flags the default agent, which is on a listed model"
grep -A1 -E "routing.availableModels" "${TEMP_RUNTIME}/doctor.txt" | grep -q "\[warn\]" || fail A3 "the flag is not a warning"
grep -A1 -E "routing.availableModels" "${TEMP_RUNTIME}/doctor.txt" | grep -qi "keep working" || fail A3 "the doctor does not say the agent keeps working"
reply="$(chat mindstone/research a4)"
[[ "${reply}" == *ALPHA-ANSWERED* ]] || fail A4 "the flagged agent's turn did not run on its own model: ${reply:0:300}"
[[ "$(chat mindstone/default a4b)" == *BETA-ANSWERED* ]] || fail A4 "the default agent's turn did not run on its model"
# The same through the admin route the Console reads.
curl -s -o "${BODY}" "${ADMIN[@]}" "${BASE}/admin/doctor"
js 'b.report.checks.some((c) => c.id === "routing.availableModels" && c.severity === "warn" && /research/.test(JSON.stringify(c)))' || fail A3 "/admin/doctor does not carry the flag"
pass
# Everything listed: a pass.
edit 'c.routing.availableModels = ["alpha/stub-model", "beta/stub-model"]'
alist | grep -E "routing.availableModels" | grep -qi "pass\|ok\|✓" || fail A3 "no pass line when every agent is on a listed model: $(alist)"
alist | grep -E "routing.availableModels" | grep -q "research" && fail A3 "research flagged although alpha/stub-model is listed"
# An agent that follows the install default is flagged when the default is outside the list; an alias is skipped.
edit 'c.routing.availableModels = ["alpha/stub-model"]; c.routing.defaultModel = "gamma/other"; c.agents.follower = { id: "follower" }; c.agents.default = { id: "default", defaultModel: "mindstone/default" }'
alist | grep -E "routing.availableModels" | grep -q "follower (gamma/other)" || fail A3 "an agent following an install default outside the list is not flagged"
# An agent that names no model and has no install default runs on Pi's own default: reported, never a pass.
edit 'delete c.routing.defaultModel; delete c.agents.follower; c.agents.research.defaultModel = "alpha/stub-model"'
alist | grep -q "\[warn\].*may use a model outside" || fail A3 "an agent with no model at all is not reported: $(alist)"
alist | grep -q "no model is set for agent default" || fail A3 "the agent with no model is not named: $(alist)"
alist | grep -q "\[pass\]" && fail A3 "a pass while an agent runs on Pi's own default"
# With the install default in the list, the alias is that model: nothing to report.
edit 'c.routing.defaultModel = "alpha/stub-model"'
alist | grep -q "\[pass\]" || fail A3 "no pass although every agent resolves to a listed model: $(alist)"
alist | grep -q "no model is set for" && fail A3 "an agent on the alias is reported although routing.defaultModel is set"
# The routing default agent is checked even with no agents entry of its own.
edit 'c.routing.defaultModel = "gamma/other"; c.routing.defaultAgentId = "main"; delete c.agents.default; delete c.agents.research'
alist | grep -q "main (gamma/other)" || fail A3 "the routing default agent is not checked: $(alist)"
# A model id with no provider is flagged, and says why.
edit "${BASE_EDIT}"; edit 'c.routing.availableModels = ["alpha/stub-model"]; c.agents.research.defaultModel = "bare"'
alist | grep -q "research (bare, no provider named)" || fail A3 "a bare model id is not flagged with its reason: $(alist)"
# Off the Pi routes (the mock route runs its own models) the list says nothing about agents.
edit 'c.routing.mode = "mock"; c.agents.research.defaultModel = "gamma/other"'
alist | grep -q "may use a model outside\|no model is set for" && fail A3 "the mock route is flagged: $(alist)"
alist | grep -q "\[pass\]" && fail A3 "a pass on the mock route, which the list is not checked on: $(alist)"
alist | grep -q "aren't checked on this route" || fail A3 "the mock route does not say the list is not checked there: $(alist)"
# The plain pi route is checked like pi-session.
edit 'c.routing.mode = "pi"'
alist | grep -q "research (gamma/other)" || fail A3 "the pi route is not checked: $(alist)"
edit "${BASE_EDIT}"
# A list that can't be read (hand-edited): warned, ignored.
edit 'c.routing.availableModels = ["nonsense"]; c.routing.defaultModel = "beta/stub-model"'
alist | grep -E "routing.availableModels" | grep -q "\[warn\].*ignored" || fail A3 "an unreadable list is not reported as ignored"
models
js 'b.models.every((m) => m.allowed === true)' || fail A2 "an unreadable list should leave every model allowed"
pass

# A9: ids are exact. The ids /admin/models writes, used verbatim, are allowed; a case-changed id matches nothing.
edit 'c.routing.availableModels = ["beta/stub-model"]'
models
ids="$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(JSON.stringify(b.models.filter((m)=>m.provider==="alpha").map((m)=>m.id)))' "${BODY}")"
[[ "${ids}" == '["alpha/stub-model"]' ]] || fail A9 "the id /admin/models writes for alpha is ${ids}"
[[ "$(patch routing "{\"availableModels\":${ids}}")" == 200 ]] || fail A9 "the id as listed was refused"
models
js 'b.models.find((m) => m.id === "alpha/stub-model").allowed === true' || fail A9 "the id as /admin/models lists it is not allowed"
[[ "$(patch routing '{"availableModels":["Alpha/Stub-Model"]}')" == 200 ]] || fail A9 "a case-changed id was refused"
models
js 'b.models.every((m) => m.allowed === false)' || fail A9 "a case-changed id matched a model; ids are compared exactly"
pass

# A6: another routing key still needs advanced settings.
[[ "$(patch routing '{"nonOwnerAgents":["research"]}')" == 403 ]] || fail A6 "routing.nonOwnerAgents was free"
grep -q '"nonOwnerAgents"' "${CONFIG}" && fail A6 "routing.nonOwnerAgents was written"
[[ "$(patch routing '{"availableModels":["beta/stub-model"],"nonOwnerAgents":["research"]}')" == 403 ]] || fail A6 "a patch that adds another routing key beside the list was free"
[[ "$(patch routing '{"availableModelsExtra":["beta/stub-model"]}')" == 403 ]] || fail A6 "a key named like the list was free"
pass

# A7: invalid values are refused (422, with or without advanced settings; validation runs first) and never written.
config_has '["Alpha/Stub-Model"]' || fail A7 "setup: unexpected list before the refusals"
BAD=('[]' '"beta/stub-model"' '{"a":1}' '[1]' '["beta/stub-model",null]' '[["beta/stub-model"]]' '[" beta/stub-model"]' '["beta/x\u001b[2J"]' '["beta/x\u0000"]' '["beta/x\u200by"]' '["beta/\u202ex"]' '["gpt5"]' '["beta/stub-model "]' '["beta/\nstub"]' '["/stub"]' '["beta/"]')
BAD+=("$(node -e 'console.log(JSON.stringify(Array.from({length:501},(_,i)=>"p/m"+i)))')" "$(node -e 'console.log(JSON.stringify(["p/"+"x".repeat(200)]))')")
for bad in "${BAD[@]}"; do
  [[ "$(patch routing "{\"availableModels\":${bad}}")" == 422 ]] || fail A7 "an invalid value was not refused without advanced settings: ${bad:0:60}"
done
[[ "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" == 200 ]] || fail A7 "granting advanced settings for the test failed"
for bad in "${BAD[@]}"; do
  [[ "$(patch routing "{\"availableModels\":${bad}}")" == 422 ]] || fail A7 "an invalid value was not refused with advanced settings: ${bad:0:60}"
done
[[ "$(patch routing '{"availableModels":[]}')" == 422 ]] && grep -q "remove the setting" "${BODY}" || fail A7 "the empty-list refusal does not say to remove the setting"
config_has '["Alpha/Stub-Model"]' || fail A7 "an invalid value was written"
# The edges hold: exactly 200 characters and exactly 500 ids are accepted.
[[ "$(patch routing "$(node -e 'console.log(JSON.stringify({availableModels:["p/"+"x".repeat(198)]}))')")" == 200 ]] || fail A7 "an id of exactly 200 characters was refused"
[[ "$(patch routing "$(node -e 'console.log(JSON.stringify({availableModels:Array.from({length:500},(_,i)=>"p/m"+i)}))')")" == 200 ]] || fail A7 "exactly 500 ids were refused"
# Every id Pi lists is accepted, so the format refuses no real model; and a missing entry is a problem.
models
MODELS_BODY="${BODY}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail A7 "an id Pi lists is refused, or a missing entry is accepted"
import { readFileSync } from "node:fs";
import { modelAllowlistProblem } from "./packages/mindstone-core/src/index.ts";
const ids: string[] = JSON.parse(readFileSync(process.env.MODELS_BODY!, "utf8")).models.map((m: { id: string }) => m.id);
if (ids.length < 100) { console.error("too few Pi models listed:", ids.length); process.exit(1); }
const refused = ids.filter((id) => modelAllowlistProblem([id]) !== undefined);
if (refused.length) { console.error("refused:", refused.slice(0, 5).join(", ")); process.exit(1); }
const sparse: string[] = ["a/b"]; sparse[2] = "c/d";
if (modelAllowlistProblem(sparse) === undefined) { console.error("a missing entry was accepted"); process.exit(1); }
TS
# The permission check on its own: a value that is not a valid list is never free, a valid one or clearing always is.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail A7 "the permission check treats an invalid list as free, or a valid one as advanced"
import { isAdvancedChange } from "./packages/mindstone-gateway/src/admin-api.ts";
const ask = (value: unknown, before?: unknown) => isAdvancedChange("routing.availableModels", { routing: { availableModels: value } }, { routing: { availableModels: before } });
const expectations: Array<[string, boolean]> = [
  ["clear", ask(undefined, ["a/b"]) === false],
  ["set", ask(["a/b"]) === false],
  ["widen", ask(["a/b", "c/d"], ["a/b"]) === false],
  ["narrow", ask(["a/b"], ["a/b", "c/d"]) === false],
  ["empty", ask([]) === true],
  ["not a list", ask("a/b") === true],
  ["no slash", ask(["ab"]) === true],
  ["recover from an object: clear", isAdvancedChange("routing.availableModels.a", { routing: {} }, { routing: { availableModels: { a: "x" } } }) === false],
  ["recover from an object: valid list", isAdvancedChange("routing.availableModels.a", { routing: { availableModels: ["a/b"] } }, { routing: { availableModels: { a: "x" } } }) === false],
  ["an object stays advanced", isAdvancedChange("routing.availableModels.a", { routing: { availableModels: { a: "x/y", b: "c/d" } } }, { routing: { availableModels: { a: "x/y" } } }) === true],
  ["recover from an object: an invalid list stays advanced", isAdvancedChange("routing.availableModels.a", { routing: { availableModels: ["zz"] } }, { routing: { availableModels: { a: "x" } } }) === true],
  ["a valid list turned into an object", isAdvancedChange("routing.availableModels.a", { routing: { availableModels: { a: "x/y" } } }, { routing: { availableModels: ["a/b"] } }) === true],
  ["non-string", ask([1]) === true],
  ["a sibling key", isAdvancedChange("routing.nonOwnerAgents", { routing: { nonOwnerAgents: ["x"] } }, {}) === true],
];
const wrong = expectations.filter(([, ok]) => !ok).map(([name]) => name);
if (wrong.length) { console.error("wrong:", wrong.join(", ")); process.exit(1); }
TS
# A well-formed id that names no installed model is accepted, as defaultModel is.
[[ "$(patch routing '{"availableModels":["gamma/not-installed"]}')" == 200 ]] || fail A7 "a well-formed id for a model that isn't installed was refused"
printf '{"advancedSettings":false}\n' > "${PERMS}"
pass

# A10: a value already stored that is invalid (hand-edited) never blocks another save, and can be recovered from.
printf '{"advancedSettings":false}\n' > "${PERMS}"
edit "${BASE_EDIT}"; edit 'c.routing.availableModels = []'
[[ "$(patch memory '{"index":{"enabled":true}}')" == 200 ]] || fail A10 "a stored [] blocks an unrelated memory save"
[[ "$(patch agents '{"research":{"id":"research","defaultModel":"alpha/stub-model","description":"Research"}}')" == 200 ]] || fail A10 "a stored [] blocks an agents save"
config_has '[]' || fail A10 "the unrelated saves changed the stored value"
[[ "$(patch routing '{"availableModels":null}')" == 200 ]] || fail A10 "clearing a stored [] was refused"
config_has 'undefined' || fail A10 "the stored [] was not cleared"
edit 'c.routing.availableModels = { a: "x/y" }'
[[ "$(patch memory '{"autoRecall":false}')" == 200 ]] || fail A10 "a stored object blocks an unrelated memory save"
[[ "$(patch routing '{"availableModels":null}')" == 200 ]] || fail A10 "clearing a stored object needs advanced settings"
config_has 'undefined' || fail A10 "the stored object was not cleared"
edit 'c.routing.availableModels = { a: "x/y" }'
[[ "$(patch routing '{"availableModels":["beta/stub-model"]}')" == 200 ]] || fail A10 "replacing a stored object with a valid list needs advanced settings"
config_has '["beta/stub-model"]' || fail A10 "the replacing list was not written"
# The doctor still says it is ignored, and /admin/models still lists everything as allowed.
edit 'c.routing.availableModels = []'
alist | grep -q "\[warn\].*ignored" || fail A10 "the doctor does not report a stored [] as ignored"
models
js 'b.models.every((m) => m.allowed === true)' || fail A10 "a stored [] hides models"
# Writing an invalid value is still refused (the stored value is replaced, not kept).
[[ "$(patch routing '{"availableModels":["nonsense"]}')" == 422 ]] || fail A10 "writing a new invalid value over a stored one was accepted"
pass

if [[ ${#failed[@]} -gt 0 ]]; then echo "Failed checks: $(printf '%s\n' "${failed[@]}" | sort | uniq -c | tr '\n' ' ')" >&2; exit 1; fi
echo "Model allowlist smoke test passed (${checks} check groups)."
