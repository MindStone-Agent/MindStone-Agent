#!/usr/bin/env bash
# Mutation check for the same-turn proposal repair (scripts/smoke-proposal-repair.sh, #448): each rule is broken in a copy
# of the tree, the copy is built, and the smoke must fail on the check named for that mutant (a failure on some
# other check, or a crash, does not count as a kill). Every mutant must build: a mutant that doesn't compile is a
# failure of this check, never a kill. A kill is a FAIL on the named check that isn't a crash (an exception thrown
# inside it). The working tree is never changed: mutants are built in a temporary copy, with node_modules and
# vendor copied (cloned where the file system can), never linked. Ports: the smoke's, from MINDSTONE_SMOKE_PORT_BASE.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-proposal-repair-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Proposal repair mutation check (#448) =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
# Copies, never links (the workspace links inside node_modules are relative, so in the copy they reach the copy's
# packages): an APFS clone (cp -c), a reflink, or a plain copy, whichever the file system takes. The gateway runs
# the vendored Pi base, so vendor (built) is copied too.
for dir in node_modules vendor; do
  cp -Rc "${dir}" "${WORK}/tree/${dir}" 2>/dev/null || cp -R --reflink=auto "${dir}" "${WORK}/tree/${dir}" 2>/dev/null || cp -R "${dir}" "${WORK}/tree/${dir}"
done
[[ ! -L "${WORK}/tree/node_modules" && -L "${WORK}/tree/node_modules/@mindstone-agent/core" && "$(readlink "${WORK}/tree/node_modules/@mindstone-agent/core")" == ../../packages/mindstone-core ]] || { echo "the copied node_modules isn't a copy with relative workspace links"; exit 1; }

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npx tsc -b packages/mindstone-core packages/mindstone-gateway --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-proposal-repair.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Proposal repair smoke test passed." "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | the failure it must report (text in that FAIL line,
# so a timing miss on the right check is not a kill) | file | text to find (exactly once; {NL} is a line break;
# {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
no repair at all|a skill block refused for what it holds|not one repair call|packages/mindstone-gateway/src/index.ts|      ? proposalRepairCandidates(replyText, { allowPersona, allowSkill, allowNetwork, repeatedBlocksOnce, componentCatalog }){NL}      : [];|      ? []{NL}      : [];
a repair on a non-owner's turn|no repair on a non-owner's turn|a repair ran on a non-owner's turn|packages/mindstone-gateway/src/index.ts|!delegateChild && input.audience === "owner" && (routingMode|!delegateChild && (routingMode
a repair on a reply cut at the length limit|no repair on a reply cut at the length limit|a repair ran on a length-cut reply|packages/mindstone-gateway/src/index.ts| && resultStopReason(route.result) !== "length"|
the pi-session result carries no stop reason|no repair on a reply cut at the length limit|a repair ran on a length-cut reply|packages/mindstone-gateway/src/pi-session-executor.ts|            ...(capture.finalAssistantCall?.stopReason ? { stopReason: capture.finalAssistantCall.stopReason } : {}),|
a turn stopped during the repair still records its reply as finished|a stop during the repair|a reply stored as finished|packages/mindstone-gateway/src/index.ts|      if (run.abortController.signal.aborted) throw new Error("the turn was stopped while a proposal was being repaired");|
the repair doesn't share the turn's abort signal|a stop during the repair|the repair call kept running after the stop|packages/mindstone-gateway/src/index.ts|componentCatalog() : undefined), run.abortController.signal);|componentCatalog() : undefined), new AbortController().signal);
no time cap on the repair call|a repair slower than PROPOSAL_REPAIR_TIMEOUT_MS|the reply:|packages/mindstone-gateway/src/index.ts|    timeoutMs: PROPOSAL_REPAIR_TIMEOUT_MS,{NL}    signal,{NL}  }));{NL}  return answer.text;|    timeoutMs: 600_000,{NL}    signal,{NL}  }));{NL}  return answer.text;
the time cap is 60 s, not 30|a repair slower than PROPOSAL_REPAIR_TIMEOUT_MS|the cap is|packages/mindstone-core/src/channels/proposal-repair.ts|export const PROPOSAL_REPAIR_TIMEOUT_MS = 30_000;|export const PROPOSAL_REPAIR_TIMEOUT_MS = 60_000;
the repair isn't counted as proposal_repair usage|a skill block refused for what it holds|not counted as proposal_repair usage|packages/mindstone-gateway/src/index.ts|withUsagePurpose("proposal_repair",|withUsagePurpose("summary",
no proposal_repair event|a skill block refused for what it holds|the event:|packages/mindstone-gateway/src/index.ts|          event: "proposal_repair",|          event: "proposal_repair_x",
a refused memory block isn't a repair candidate|a memory block refused for what it holds|not one repair call|packages/mindstone-core/src/channels/approval.ts|            refuse("memory", blockIndex, body, !(path && content));|            void blockIndex;
a refused calendar block isn't a repair candidate|a calendar block refused for what it holds|not one repair call|packages/mindstone-core/src/channels/approval.ts|          refuse("calendar", blockIndex, body, !otherOperation && !(operation && data));|          void otherOperation;
an unreadable block isn't a repair candidate|an unreadable skill block (broken JSON) is repaired|not repaired|packages/mindstone-core/src/channels/approval.ts|(kind === "memory" && !memory) {PIPE}{PIPE} kind === "calendar") {{NL}        refuse(kind, blockIndex, body);|(kind === "memory" && !memory) {PIPE}{PIPE} kind === "calendar") {{NL}        void blockIndex;
only the first refused kind is repaired|a skill and a memory block refused in one reply|the cards|packages/mindstone-core/src/channels/proposal-repair.ts|  for (const { kind, index, body, repairable } of extracted.refusedBlocks ?? []) {|  for (const { kind, index, body, repairable } of (extracted.refusedBlocks ?? []).slice(0, 1)) {
the skill feedback line isn't said|the next turn after a still-invalid skill is told why|no feedback line|packages/mindstone-core/src/skills/prompt.ts|    ...(options.lastProposalFeedback?.trim() ? [options.lastProposalFeedback.trim()] : []),|
the skill instructions lose the list shape|the instructions give each list field's exact shape|the skill instructions|packages/mindstone-core/src/skills/prompt.ts|    `The JSON is ${PROPOSAL_SHAPES.skill.shape.replace(/^One JSON object: /, "one object: ")}`,|
the persona instructions lose the list shape|the instructions give each list field's exact shape|the persona instructions|packages/mindstone-core/src/persona/create.ts|  if (!catalog) return [PERSONA_PROPOSAL_INSTRUCTIONS, lists, ...feedback].join("\n");|  if (!catalog) return [PERSONA_PROPOSAL_INSTRUCTIONS, ...feedback].join("\n");{NL}  void lists;
the persona instructions lose the list shape (with a catalog)|the instructions give each list field's exact shape|the persona instructions|packages/mindstone-core/src/persona/create.ts|    PERSONA_PROPOSAL_INSTRUCTIONS,{NL}    lists,{NL}|    PERSONA_PROPOSAL_INSTRUCTIONS,{NL}
a network block is a candidate where network isn't allowed|network proposals (offline)|a candidate where network isn't allowed|packages/mindstone-core/src/channels/proposal-repair.ts|kind === "network" ? scope.allowNetwork === true : true;|kind === "network" ? true : true;
the repair request carries the reply's text too|network proposals (offline)|the request carries more than the block|packages/mindstone-core/src/channels/proposal-repair.ts|  return { system: REPAIR_SYSTEM, user: parts.join("\n\n") };|  return { system: REPAIR_SYSTEM, user: parts.join("\n\n") + "\n\nNeed a domain." };
a repair on a delegated child's turn|no repair on a delegated child's turn|a repair ran on the delegated child's turn|packages/mindstone-gateway/src/index.ts|!delegateChild && input.audience === "owner" && (routingMode|input.audience === "owner" && (routingMode
a repair on a turn already stopped|no repair on a turn already stopped before the repair|a repair ran on a stopped turn|packages/mindstone-gateway/src/index.ts|      && !run.abortController.signal.aborted && resultStopReason(route.result) !== "length"|      && resultStopReason(route.result) !== "length"
a repair in a routing mode other than pi|no repair in a routing mode other than pi and pi-session|a repair ran in mock mode|packages/mindstone-gateway/src/index.ts|&& (routingMode === "pi" {PIPE}{PIPE} routingMode === "pi-session"){NL}|&& (routingMode !== "placeholder"){NL}
the repair call carries more than the built user text|the repair request, captured whole|the messages aren't exactly the built request|packages/mindstone-gateway/src/index.ts|    user: request.user,|    user: request.user + "\n" + modelId,
the repair call carries more than the built system text|the repair request, captured whole|the messages aren't exactly the built request|packages/mindstone-gateway/src/index.ts|    system: request.system,|    system: request.system + "\nBe brief.",
a body with a fence line isn't refused|a nested fence in the repair answer is refused|the event:|packages/mindstone-core/src/channels/proposal-repair.ts|    const reason = FENCE_LINE.test(body)|    const reason = FENCE_LINE.test("")
a body naming a proposal fence isn't refused|offline: a repaired body that names a proposal fence is refused|a body naming a proposal fence was taken|packages/mindstone-core/src/channels/proposal-repair.ts|      : ANY_PROPOSAL_NAME.test(body)|      : ANY_PROPOSAL_NAME.test("")
the answer's other kinds are read|offline: the answer's other kinds are never read|read more than the candidate kinds|packages/mindstone-core/src/channels/proposal-repair.ts|    const candidate = byKind.get(kind);|    const candidate = byKind.get(kind) ?? candidates[0];
a block of another kind with the same text is replaced|offline: a repaired body that names a proposal fence is refused|the rebuilt blocks|packages/mindstone-core/src/channels/proposal-repair.ts|(block.kind === candidate.kind && block.body.trim() === candidate.body.trim())|(block.body.trim() === candidate.body.trim())
the rebuilt reply isn't read again|a rebuild that would change the reply's other blocks is refused|something was recorded|packages/mindstone-core/src/channels/proposal-repair.ts|  return same ? { reply } :|  return same {PIPE}{PIPE} replace.size > 0 ? { reply } :
repaired without a record made|a repair that is still invalid|the event:|packages/mindstone-gateway/src/index.ts|repairReport.outcome === "still_invalid" && stillInvalid.length === 0 ? "repaired"|repairReport.outcome === "still_invalid" ? "repaired"
a persona repair may drop or empty a list|a persona repair that widens the persona (drops the list)|a persona was recorded|packages/mindstone-core/src/channels/proposal-repair.ts|    if (!Array.isArray(kept) {PIPE}{PIPE} kept.length === 0) return|    if (!Array.isArray(kept)) continue;{NL}    if (kept.length === -1) return
a persona repair may add ids|a persona repair that widens the persona (fills the list)|a persona was recorded|packages/mindstone-core/src/channels/proposal-repair.ts|!named.has(id))) return|!named.has(id) && false)) return
a persona repair may add a list|offline: a persona repair may only take away|an added list was taken|packages/mindstone-core/src/channels/proposal-repair.ts|      if (listGiven(kept)) return `it adds|      if (listGiven(kept) && false) return `it adds
a persona repair may bring a new component|offline: a persona repair may only take away|a new skill the block didn't bring was taken|packages/mindstone-core/src/channels/proposal-repair.ts|    if (items.some((item) => !brought.has(canonical(item)))) return|    if (items.some((item) => !brought.has(canonical(item)) && false)) return
a persona repair may drop a boundary|offline: a persona repair may only take away|a dropped boundary was taken|packages/mindstone-core/src/channels/proposal-repair.ts|item.trim() && !keptBoundaries.has(item.trim()))) return|item.trim() && !keptBoundaries.has(item.trim()) && false)) return
an unreadable persona naming components is a candidate|offline: a persona repair may only take away|an unreadable persona naming components is a candidate|packages/mindstone-core/src/channels/proposal-repair.ts|    if (kind === "persona" && !readable(body) && /components{PIPE}boundaries{PIPE}"new"/i.test(body)) continue;|
components added to an unreadable persona are taken|offline: a persona repair may only take away|components added to an unreadable persona were taken|packages/mindstone-core/src/channels/proposal-repair.ts|  if (!original) return repaired.components === undefined ? undefined :|  if (!original) return true ? undefined :
a persona field it doesn't have is sent for repair|not sent for repair: a persona with a field it doesn't have|a repair ran|packages/mindstone-core/src/channels/approval.ts|          if (!persona) refuse("persona", blockIndex, body, !extra);|          if (!persona) refuse("persona", blockIndex, body);
a calendar operation other than create or update is sent for repair|not sent for repair: a calendar operation other than create or update|a repair ran|packages/mindstone-core/src/channels/approval.ts|refuse("calendar", blockIndex, body, !otherOperation && !(operation && data));|refuse("calendar", blockIndex, body, !(operation && data));
a network address is sent for repair|network proposals (offline): a wildcard, an address or a single name|is a repair candidate|packages/mindstone-core/src/channels/approval.ts|a name with other characters can't be proposed)", repairable: false };|a name with other characters can't be proposed)", repairable: true };
a network wildcard is sent for repair|network proposals (offline): a wildcard, an address or a single name|is a repair candidate|packages/mindstone-core/src/channels/approval.ts|not a wildcard", repairable: false };|not a wildcard", repairable: true };
the persona shape puts new beside components|a persona repair that follows the shape|the persona shape|packages/mindstone-core/src/channels/proposal-repair.ts|and "new", inside "components" (an object with|and, beside "components", "new" (an object with
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect fragment file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("{NL}", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("{NL}", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then broken+=("${name} (text not found once)"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -F "FAIL ${expect}" "${WORK}/smoke.log" | grep -v ": CRASH " | grep -qF "${fragment}"; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect} ... ${fragment}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect} ... ${fragment})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-200)"
  fi
done <<<"${MUTANTS}"

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Proposal repair mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Proposal repair mutation check passed: all ${killed} mutants killed by name."
