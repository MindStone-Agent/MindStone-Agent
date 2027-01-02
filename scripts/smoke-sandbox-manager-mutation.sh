#!/usr/bin/env bash
# Mutation check for the sandbox manager (#396): each rule in sandbox/control/manager.mjs (and the manager's image, G8)
# is broken in a copy of the tree, and scripts/smoke-sandbox-manager.sh must fail on the row named for that mutant (its
# text in the smoke's output; a failure on some other row is not a kill). Nothing is built: the manager is plain
# JavaScript. The working tree is never changed. One mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-sandbox-manager-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Sandbox manager mutation check =="

copy_tree() {
  rm -rf "${WORK}/tree"
  mkdir -p "${WORK}/tree/scripts"
  rsync -a sandbox/ "${WORK}/tree/sandbox/"
  cp scripts/smoke-sandbox-manager.sh scripts/smoke-sandbox-manager.mjs scripts/stub-sandbox-guard.mjs "${WORK}/tree/scripts/"
}
# 0 when the smoke passes, by its own pass line as well as its exit code.
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-sandbox-manager.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -qF "Sandbox manager smoke test passed." "${WORK}/smoke.log"
}

if ! anchors_only; then
  copy_tree
  run_smoke || { echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; }
  echo "unmutated copy: the smoke passes"
fi

# name | the row that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line break,
# {PIPE} is a "|", and {AND} separates several edits of the file, each found exactly once) | replacement (the same
# number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
R8 the token check is gone|FAIL MG1 a wrong token is refused (401)|sandbox/control/manager.mjs|      if (!ok) return refuse(401, "unauthorized");|      if (false) return refuse(401, "unauthorized");
R8 another method passes|FAIL MG1 another method is refused (405)|sandbox/control/manager.mjs|    if (req.method !== "POST") return refuse(405|    if (false) return refuse(405
R8 another path passes|FAIL MG1 another path is refused (404)|sandbox/control/manager.mjs|    if (url.pathname !== ROUTE {PIPE}{PIPE} url.search !== "") return refuse(404|    if (false) return refuse(404
R8 an unknown key passes|FAIL MG2 an unknown key is refused (400 invalid_request)|sandbox/control/manager.mjs|  if (extra.length > 0) throw invalid(|  if (false) throw invalid(
R8 stop takes a key of ensure|FAIL MG3 stop with limits is refused (400)|sandbox/control/manager.mjs|  stop: ["action", "id"],|  stop: ["action", "id", "limits"],
R8 the 8 KB cap is gone|FAIL MG2 an ensure over 8 KB is refused (413)|sandbox/control/manager.mjs|        if (size > BODY_MAX_BYTES && body?.action !== "retain") return send(413|        if (false) return send(413
R8 the 64 KB cap is gone|FAIL MG2 any body over 64 KB is refused (413)|sandbox/control/manager.mjs|        if (size > RETAIN_MAX_BYTES) {|        if (false) {
R8 the guard schema check on the request is gone|FAIL MG2 an upper-case token hash is refused (400)|sandbox/control/manager.mjs|  if (!validateGuardCall({ call: "createContainer", id, spec }).valid) throw invalid(|  if (false) throw invalid(
R8 retain takes more than 500 ids|FAIL MG2 a retain of 501 ids is refused (400)|sandbox/control/manager.mjs|const RETAIN_IDS_MAX = 500;|const RETAIN_IDS_MAX = 600;
R9 the ua- pattern loses its start anchor|FAIL MG4 the id " ua-abc" is refused (400 invalid_id)|sandbox/control/manager.mjs|const UA_ID = /^ua-[a-z0-9]+$/;|const UA_ID = /ua-[a-z0-9]+$/;
R9 the ua- pattern loses its end anchor|FAIL MG4 the id "ua-abc\n" is refused (400 invalid_id)|sandbox/control/manager.mjs|const UA_ID = /^ua-[a-z0-9]+$/;|const UA_ID = /^ua-[a-z0-9]+/;
R9 the length cap is gone|FAIL MG4 an ensure for a 41-character ua- id is refused (400 invalid_id)|sandbox/control/manager.mjs|  if (!(UA_ID.test(id) && id.length <= ID_MAX) && !CA_ID.test(id))|  if (!UA_ID.test(id) && !CA_ID.test(id))
R9 the ca- length is loosened|FAIL MG4 the id "ca-aaaaaaaaaaaaaaaaaaaaa" is refused (400 invalid_id)|sandbox/control/manager.mjs|const CA_ID = /^ca-[0-9a-f]{20}$/;|const CA_ID = /^ca-[0-9a-f]{19,21}$/;
R11 the ceiling check is gone|FAIL MG5 memoryMb 4096 over the host's ceiling is refused (422 over_ceiling)|sandbox/control/manager.mjs|    if (spec.limits[name] > ceiling) throw|    if (false) throw
R11 the memory rule is gone|FAIL MG13 a 1 GB workspace in 1.5 GB of memory is refused (422 limits_inconsistent)|sandbox/control/manager.mjs|  if (problem) throw new ManagerError(422, "limits_inconsistent", problem);|
R11 the memory rule leaves out /scratch|FAIL MG13 the project agent with a 1 GB workspace and 1 GB of scratch in 2 GB is refused (422 limits_inconsistent)|sandbox/control/manager.mjs|(project ? scratchMb : 0)|0
R10 the manager's project check is gone|FAIL MG8 project for a ua- id is refused (422 project_not_allowed)|sandbox/control/manager.mjs|  if (spec.project && (config.projectAgentSandboxId === "" {PIPE}{PIPE} id !== config.projectAgentSandboxId)) {|  if (false) {
R29 project for any ca- id|FAIL MG8 project for a second ca- id is refused (422 project_not_allowed)|sandbox/control/manager.mjs|  if (spec.project && (config.projectAgentSandboxId === "" {PIPE}{PIPE} id !== config.projectAgentSandboxId)) {|  if (spec.project && config.projectAgentSandboxId === "") {
R29 the project agent is default without an approval|FAIL MG8 project for the project agent without a host approval is refused (422 project_not_allowed)|sandbox/control/manager.mjs|    projectAgentSandboxId: env.MINDSTONE_PROJECT_AGENT ? configuredAgentSandboxId(env.MINDSTONE_PROJECT_AGENT) : "",|    projectAgentSandboxId: configuredAgentSandboxId(env.MINDSTONE_PROJECT_AGENT {PIPE}{PIPE} "default"),
R16 reuse whatever the token hash|FAIL MG6 a new token hash removes the sandbox and creates it again|sandbox/control/manager.mjs|      && container.labels["com.mindstone.sandbox.token"] === spec.tokenSha256\n|
R16 reuse whatever the limits|FAIL MG7 new limits remove the sandbox and create it again|sandbox/control/manager.mjs|      && container.labels["com.mindstone.sandbox.limits"] === canonicalLimits(spec.limits)\n|
R16 reuse whatever the image|FAIL MG7 another image (the guard's state) removes the sandbox and creates it again|sandbox/control/manager.mjs|      && container.labels["com.mindstone.sandbox.image"] === state.imageId\n|
R16 a stopped container is reused|FAIL MG12 an exited container and its network are removed, then created again (never restarted)|sandbox/control/manager.mjs| && container.state === "running"\n|\n
R16 what exists isn't removed first|FAIL MG12 an exited container and its network are removed, then created again (never restarted)|sandbox/control/manager.mjs|    if (containers.length > 0 {PIPE}{PIPE} networks.length > 0) await removeSandbox(id);|
no per-id queue|FAIL MG11 two ensures for one id at once: one container made, both answered ok|sandbox/control/manager.mjs|    return inQueue(request.id, async () => {{AND}{ ok: true, removed }];\n    });|    return (async () => {{AND}{ ok: true, removed }];\n    })();
a failed create isn't rolled back|FAIL MG9 a failed createContainer: the ensure fails, and what it made is removed|sandbox/control/manager.mjs|      const left = await rollBack(id, made);|      const left = "";
the rollback removes objects it didn't make|FAIL MG9 an object for the id that the request didn't make: nothing is removed, and the answer says why|sandbox/control/manager.mjs|    if (foreign) return|    if (false) return
a removal answers before the map is written|FAIL MG10 remove drops the entry before it answers|sandbox/control/manager.mjs|    await unmapOrRefuse(id);\n|
an address mapped to another sandbox is overwritten|FAIL MG10 an address already mapped to another sandbox is refused, never overwritten|sandbox/control/manager.mjs|    if (owner !== undefined && owner !== id) return|    if (false) return
the subnet isn't checked again|FAIL MG10 an address outside the network's subnet isn't mapped, and the answer says why|sandbox/control/manager.mjs| {PIPE}{PIPE} !inSubnet(address, subnet)) return|) return
a missing address isn't named|FAIL MG10 no address from the guard: the sandbox isn't mapped, and the answer says why|sandbox/control/manager.mjs|    if (address === undefined {PIPE}{PIPE} subnet === undefined) return "the guard gave no egress address for this sandbox's network";\n|
a current sandbox isn't mapped from the list|FAIL MG10 a running, current sandbox the map doesn't have yet is mapped from the guard's list|sandbox/control/manager.mjs|mappedAt !== undefined && mappedAt === networks[0].egressAddress ? "" : await publish(id, networks[0]);|"";
a stale entry counts as mapped|FAIL MG10 a current sandbox mapped at an address its network no longer gives is mapped again at the new one|sandbox/control/manager.mjs|mappedAt !== undefined && mappedAt === networks[0].egressAddress ? "" :|mappedAt !== undefined ? "" :
the cap isn't checked|FAIL MGC at maxRunning, an ensure answers all_busy (409) and creates nothing|sandbox/control/manager.mjs|        if (running.size < cap) { starting.add(id); break; }|        { starting.add(id); break; }
the host's ceiling is ignored|FAIL MGC the host's ceiling wins over a higher maxRunning (all_busy at 2 of 8)|sandbox/control/manager.mjs|    const cap = Math.min(maxRunning, config.maxRunning);|    const cap = maxRunning;
a starting sandbox isn't counted|FAIL MGC three ensures at once with room for two: two start, one answers all_busy, never three running|sandbox/control/manager.mjs|      for (const other of counted) running.add(other);\n|
no capacity lock|FAIL MGC three ensures at once with room for two: two start, one answers all_busy, never three running|sandbox/control/manager.mjs|      await gate;\n|
the guard's answers aren't checked|FAIL MGS a guard answer outside the guard's schema is refused (502 guard_error), and nothing is made|sandbox/control/manager.mjs|          if (!validateGuardAnswer(answer).valid) {|          if (false) {
the guard's state isn't checked|FAIL MG6 a guard whose state gives no image id: 503 engine_unsupported, nothing created|sandbox/control/manager.mjs|    if (state.serving !== true {PIPE}{PIPE} typeof state.imageId !== "string") throw|    if (false) throw
the audit holds the token|FAIL MG1 no audit line holds a token, a token hash or a credential|sandbox/control/manager.mjs|      log(JSON.stringify({ manager: action, id, |      log(JSON.stringify({ manager: action, id, auth: req.headers.authorization, 
G3 the manager can start a program|FAIL G3 sandbox/control/manager.mjs (loaded by the manager) starts no program and loads no code at run time|sandbox/control/manager.mjs|import { fileURLToPath } from "node:url";|import { fileURLToPath } from "node:url";\nimport { spawn } from "node:child_process";
G8 the image runs as root|FAIL G8 the manager's image runs as a numeric non-root uid and gid, not the sandbox's 1000|sandbox/control/Dockerfile.manager|USER 10402:10402|USER 0:0
G8 a shell starts the manager|FAIL G8 its entrypoint is node on the manager, in exec form (no shell), with no CMD|sandbox/control/Dockerfile.manager|ENTRYPOINT ["node", "--disallow-code-generation-from-strings", "/app/control/manager.mjs"]|ENTRYPOINT node /app/control/manager.mjs
G8 the image installs a package|FAIL G8 it installs nothing and exposes no engine socket|sandbox/control/Dockerfile.manager|  && install -d -m 0755 /run/mindstone-manager|  && install -d -m 0755 /run/mindstone-manager \\n  && apt-get install -y curl
G8 a lowercase run installs a package|FAIL G8 it installs nothing and exposes no engine socket|sandbox/control/Dockerfile.manager|USER 10402:10402|run apt-get install -y curl\nUSER 10402:10402
G8 an indented RUN installs a package|FAIL G8 it installs nothing and exposes no engine socket|sandbox/control/Dockerfile.manager|USER 10402:10402|   RUN apt-get install -y curl\nUSER 10402:10402
G8 the image ADDs a download|FAIL G8 it installs nothing and exposes no engine socket|sandbox/control/Dockerfile.manager|USER 10402:10402|ADD https://example.com/tool.tar.gz /app/control/\nUSER 10402:10402
a guard refusal loses its code|FAIL MG5 the guard's own over_ceiling is answered 422 over_ceiling|sandbox/control/manager.mjs|const GUARD_STATUS = { over_ceiling: 422, |const GUARD_STATUS = { 
the map writes aren't one at a time|FAIL MG10 three ensures of different ids at once: the map holds all three, as one whole file|sandbox/control/manager.mjs|    const run = mapLock.then(async () => {\n      const next = new Map(networkMap);|    const run = Promise.resolve().then(async () => {\n      const next = new Map(networkMap);
the starting set is read after the list|FAIL MGC a request that finishes while another's list is read is still counted (room for one: one starts)|sandbox/control/manager.mjs|        const counted = new Set(starting);\n        const listing = await guard({ call: "list" });|        const listing = await guard({ call: "list" });\n        const counted = new Set(starting);
a removal doesn't wait for the map|FAIL MG10 two removals at once: the map holds only the third, and each answered after its write|sandbox/control/manager.mjs|      await unmapOrRefuse(id);\n      const answer|      unmapOrRefuse(id).catch(() => undefined);\n      const answer
egress is cut after the guard's removal|FAIL MG10 a removal the guard refuses still leaves nothing mapped for the id (egress is cut first)|sandbox/control/manager.mjs|      await unmapOrRefuse(id);\n      const answer = await guard({ call: "remove", id });|      const answer = await guard({ call: "remove", id });\n      await unmapOrRefuse(id);
R8 an empty token file accepts an empty token|FAIL MG1 an empty token file: a request with no token is refused (401)|sandbox/control/manager.mjs|  if (token.length < 32) return false;\n|
a guard call has no time limit|FAIL MG6 a guard that doesn't answer within its time: 504 guard_timeout|sandbox/control/manager.mjs|      req.setTimeout(timeoutMs, |      if (false) req.setTimeout(timeoutMs, 
the guard's network ceiling isn't all_busy|FAIL MGC the guard's own network ceiling is answered all_busy (409)|sandbox/control/manager.mjs|  if (call === "createNetwork" && answer.error === "over_ceiling") return|  if (false) return
R16 the project label isn't compared|FAIL MG7 folder A, then B approved: created again, with B's folder and not A's|sandbox/control/manager.mjs|\n      && typeof wantProject === "string" && container.labels["com.mindstone.sandbox.project"] === wantProject;|;
R16 the expected project label is the container's own, not the guard's approval|FAIL MG7 folder A, then B approved: created again, with B's folder and not A's|sandbox/control/manager.mjs|    const wantProject = spec.project ? state.projectId : "none";|    const wantProject = spec.project ? containers[0]?.labels["com.mindstone.sandbox.project"] : "none";
the map isn't cleared at start|FAIL MG10 a manager that starts writes the map empty (an entry from before may name a sandbox that is gone)|sandbox/control/manager.mjs|      await writeNetworkMap(new Map());\n      networkMap.clear();|      networkMap.clear();
R12 the requester starts without waiting for the removal|FAIL CAP1 at the cap, the least recently used unleased sandbox is removed and the new one starts, never above the cap|sandbox/control/manager.mjs|      tried.add(victim);\n      await removeDecided(victim, "evicted");\n    }|      tried.add(victim);\n      removeDecided(victim, "evicted");\n      starting.add(id);\n      break;\n    }
R12 a leased sandbox is evicted (in the decision and the re-check)|FAIL CAP3 a leased sandbox is never evicted: the unleased one goes instead|sandbox/control/manager.mjs|!tried.has(other) && !leased(other, t));{AND}      await removeDecided(victim, "evicted");|!tried.has(other));{AND}      await removeDecided(victim, "evicted", () => true);
R12 eviction from the request's snapshot, not the table (in the decision and the re-check)|FAIL CAP6 an id ensured after the last retain isn't evicted by the capacity decision that follows (all_busy instead)|sandbox/control/manager.mjs|    const { id, spec, maxRunning, generation } = request;{AND}!tried.has(other) && !leased(other, t));{AND}      await removeDecided(victim, "evicted");|    const { id, spec, maxRunning, generation } = request;\n    const snapshot = new Set(lastRetain.leased);{AND}!tried.has(other) && !snapshot.has(other));{AND}      await removeDecided(victim, "evicted", () => !snapshot.has(victim));
R12 a decided removal outside the id's queue|FAIL CAP7 an eviction decided while the victim's own ensure waits in its queue doesn't remove it|sandbox/control/manager.mjs|  function removeDecided(id, reason, stillRemovable = () => !leased(id)) {\n    return inQueue(id, async () => {{AND}        return false;\n      }\n    });\n  }\n\n  /** The ids|  function removeDecided(id, reason, stillRemovable = () => !leased(id)) {\n    return (async () => {{AND}        return false;\n      }\n    })();\n  }\n\n  /** The ids
R12 a decided removal isn't re-checked in the queue|FAIL CAP7 an eviction decided while the victim's own ensure waits in its queue doesn't remove it|sandbox/control/manager.mjs|      try { removable = await stillRemovable(); } catch { removable = false; }|      removable = true;
R12 the retain's leased list is ignored|FAIL RC1b a sandbox leased by retain, with no ensure for longer than the idle time, survives the sweep|sandbox/control/manager.mjs|    return lastRetain.leased.has(id);\n  }|    return false;\n  }
R12 idle counted from the last ensure|FAIL RC1d a sandbox leased for 40 minutes, then released, is kept 20 minutes after the release and stopped 31 minutes after|sandbox/control/manager.mjs|retainReleased.get(id) ?? 0, startedAt,|startedAt,
R12 the retain's generation rule removed|FAIL RC6 a retain built before a new agent's first ensure and delivered after it leaves the new sandbox running|sandbox/control/manager.mjs| && !((created.get(id)?.generation ?? -1) >= generation)|
R12 a stale retain applied|FAIL RC8 a retain with the same or an older generation answers 409 stale and changes nothing|sandbox/control/manager.mjs|    if (request.generation <= lastRetain.generation) throw|    if (false) throw
R12 the start-up hold removed|FAIL RC7 after a manager start with sandboxes in use, an ensure at the cap answers all_busy before the first retain, and nothing is evicted|sandbox/control/manager.mjs|  const holding = (t) => lastRetain.generation < 0 && t - startedAt < HOLD_MS;|  const holding = (t) => false;
R12 the gateway never counts as gone|FAIL RC1 with no retain for 6 minutes the gateway counts as gone: its leases end|sandbox/control/manager.mjs|    if (gatewayGone(t)) return false;\n|
a retain removes nothing it doesn't keep|FAIL RC2 a retain removes every sandbox it doesn't keep, and says which|sandbox/control/manager.mjs|.filter((id) => !lastRetain.ids.has(id))|.filter(() => false)
the sweep keeps a sandbox on another image|FAIL RC5 the sweep removes an unleased sandbox made from another image than the guard's pinned one|sandbox/control/manager.mjs|c.labels["com.mindstone.sandbox.image"] !== state.imageId);|false);
the sweep keeps a network with no container|FAIL RC2 the sweep removes a sandbox network left with no container|sandbox/control/manager.mjs|      } else if (containers.length === 0) {|      } else if (false) {
a configured agent idles like a User's|FAIL RC1 a configured agent's sandbox (idle never by default) isn't stopped|sandbox/control/manager.mjs|(id.startsWith("ca-") ? lastRetain.idle.configured : lastRetain.idle.users)|lastRetain.idle.users
the map isn't rebuilt at start|FAIL MG10 a manager that starts rebuilds the network map from the guard's list|sandbox/control/manager.mjs|    if (listing) await rebuildMap(listing, true);\n|
R24 the sweep ignores the start-up hold (the sweep and the lease table)|FAIL RC3 the sweep removes nothing before the first retain (the start-up hold), not even a network with no container or a stopped sandbox|sandbox/control/manager.mjs|    if (holding(t)) return true;\n{AND}    if (holding(t)) return [];\n|{AND}
R12 an all_busy answer releases a later ensure's lease|FAIL CAP2 an all_busy answer releases only its own ensure's lease: a later ensure for the id, still waiting, keeps its own until it is answered|sandbox/control/manager.mjs|          if (ensures.get(id) === request.ensureNo) marks.delete(id);|          marks.delete(id);
R12 a gone gateway ends fresh ensure marks too|FAIL RC1 with the gateway gone, a sandbox ensured a moment ago is still leased: an ensure at the cap answers all_busy and evicts nothing|sandbox/control/manager.mjs|    if ((marks.get(id) ?? 0) > t) return true;\n    if (gatewayGone(t)) return false;|    if (gatewayGone(t)) return false;\n    if ((marks.get(id) ?? 0) > t) return true;
R12 idle after the gateway went quiet counted from before it|FAIL RC1 a sandbox leased until the gateway went quiet is kept for its idle time from then (kept 5 minutes after, stopped 31 minutes after)|sandbox/control/manager.mjs|lastRetain.leased.has(id) && gatewayGone(now()) ? Math.max(lastRetain.at, startedAt) + GATEWAY_GONE_MS : 0);|0);
R12 the mark is set in the queue, not at arrival|FAIL CAP7 an eviction decided while the victim's own ensure waits in its queue doesn't remove it|sandbox/control/manager.mjs|      marks.set(request.id, now() + MARK_MS);\n{AND}      if (request.action === "ensure") {\n        const result = await ensure(request);|{AND}      if (request.action === "ensure") {\n        marks.set(request.id, now() + MARK_MS);\n        const result = await ensure(request);
R12 the most recently used is evicted first|FAIL CAP1 at the cap, the least recently used unleased sandbox is removed and the new one starts, never above the cap|sandbox/control/manager.mjs|(lastUsed.get(a) ?? 0) - (lastUsed.get(b) ?? 0)|(lastUsed.get(b) ?? 0) - (lastUsed.get(a) ?? 0)
R12 a victim that wasn't removed is chosen again|FAIL CAP1 a victim the guard won't remove isn't chosen again: one removal asked, then all_busy|sandbox/control/manager.mjs|!counted.has(other) && !tried.has(other) && |!counted.has(other) && 
R24 the sweep's removal doesn't list again in the queue|FAIL RC2 a removal the sweep decided (no container) before a waiting ensure made the sandbox lists again in the queue and keeps it|sandbox/control/manager.mjs|    const listing = await guard({ call: "list" });\n    if (leased(id)) return false;\n    return reason(|    if (leased(id)) return false;\n    return true {PIPE}{PIPE} reason(
the sweep puts back map entries from a stale list|FAIL MG10 the sweep doesn't put back a map entry removed while its list was read|sandbox/control/manager.mjs|      if (!whole && mapVersion !== versionBefore) return "";|      if (false) return "";
the sweep maps again a sandbox being removed|FAIL MG10 the sweep doesn't map again a sandbox whose removal was under way when its list was read|sandbox/control/manager.mjs|        if (!whole && removing.has(id)) continue;\n|
the sweep doesn't map a running sandbox again|FAIL MG10 the sweep maps again a running sandbox the network map lacks|sandbox/control/manager.mjs|    await rebuildMap(listing, false, versionBefore).catch(() => undefined);\n|
the sweep keeps a stopped sandbox|FAIL RC2 the sweep the manager scheduled removes a stopped sandbox (after an engine restart, say) that isn't leased|sandbox/control/manager.mjs|      } else if (!running) {|      } else if (false) {
the sweep isn't scheduled|FAIL SW1 the manager schedules its sweep every 10 minutes|sandbox/control/manager.mjs|    schedule(() => { sweep().catch(() => undefined); }, SWEEP_MS);\n|
two sweeps overlap|FAIL SW1 a sweep asked for while one runs gets that one's answer (two sweeps never overlap)|sandbox/control/manager.mjs|    if (!sweeping) sweeping = sweepOnce().finally(() => { sweeping = undefined; });\n    return sweeping;|    return sweepOnce();
the manager's own removals aren't reported|FAIL RC1 the next retain's answer reports the idle stop the manager decided (decided: UA, idle), and the one after reports nothing|sandbox/control/manager.mjs|decided: decidedSince.splice(0) }|decided: [] }
the manager's own removals are reported again|FAIL RC1 the next retain's answer reports the idle stop the manager decided (decided: UA, idle), and the one after reports nothing|sandbox/control/manager.mjs|decided: decidedSince.splice(0) }|decided: [...decidedSince] }
R8 the body is checked before the token|FAIL MG1 a wrong token with an empty body is refused 401, never 400 (the token is checked before the body)|sandbox/control/manager.mjs|    tokenOk(config, req.headers.authorization).then((ok) => {|    if (req.headers["content-length"] === "0") return refuse(400, "invalid_request", "the body is empty");\n    tokenOk(config, req.headers.authorization).then((ok) => {
A1 the project_not_allowed text without --project-agent default|FAIL MG8 the project_not_allowed refusal says to re-run the installer with --project-agent default|sandbox/control/manager.mjs|"the project folder is mounted only for the agent the host approved (MINDSTONE_PROJECT_AGENT); if that agent is the default agent by another name, re-run the installer with --project-agent default"|"the project folder is mounted only for the agent the host approved"
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  if ! anchors_only; then copy_tree; fi
  target="${WORK}/tree/${file}"
  if anchors_only; then mkdir -p "$(dirname "${target}")"; cp "${PROJECT_ROOT}/${file}" "${target}"; fi
  if ! python3 - "${target}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then
    if anchors_only; then anchors_stale "${name}" "text not found once"; continue; fi
    broken+=("${name} (text not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF "${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish sandbox-manager "exactly once"; fi
# A run that killed nothing proves nothing.
if [[ ${killed} -eq 0 ]]; then echo "Sandbox manager mutation check failed: no mutant was killed."; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Sandbox manager mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Sandbox manager mutation check passed: all ${killed} mutants killed by name."
