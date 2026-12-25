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
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Proposal repair mutation check (#448) =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
# Copies, never links (the workspace links inside node_modules are relative, so in the copy they reach the copy's
# packages): an APFS clone (cp -c), a reflink, or a plain copy, whichever the file system takes. The gateway runs
# the vendored Pi base, so vendor (built) is copied too.
anchors_only || for dir in node_modules vendor; do
  cp -Rc "${dir}" "${WORK}/tree/${dir}" 2>/dev/null || cp -R --reflink=auto "${dir}" "${WORK}/tree/${dir}" 2>/dev/null || cp -R "${dir}" "${WORK}/tree/${dir}"
done
anchors_only || [[ ! -L "${WORK}/tree/node_modules" && -L "${WORK}/tree/node_modules/@mindstone-agent/core" && "$(readlink "${WORK}/tree/node_modules/@mindstone-agent/core")" == ../../packages/mindstone-core ]] || { echo "the copied node_modules isn't a copy with relative workspace links"; exit 1; }

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npx tsc -b packages/mindstone-core packages/mindstone-gateway --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-proposal-repair.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Proposal repair smoke test passed." "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | the failure it must report (text in that FAIL line,
# so a timing miss on the right check is not a kill) | file | text to find (exactly once; {NL} is a line break;
# {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
no repair at all|a skill block refused for what it holds|not one repair call|packages/mindstone-gateway/src/index.ts|      ? proposalRepairCandidates(replyText, { allowPersona, allowSkill, allowNetwork, repeatedBlocksOnce, componentCatalog }){NL}      : [];|      ? []{NL}      : [];
a repair on a non-owner's turn|no repair on a non-owner's turn|a repair ran on a non-owner's turn|packages/mindstone-core/src/channels/proposal-repair.ts|    && turn.audience === "owner"{NL}|
a repair on a reply cut at the length limit|no repair on a reply cut at the length limit|a repair ran on a length-cut reply|packages/mindstone-core/src/channels/proposal-repair.ts|    && turn.stopReason !== "length";|    && true;
the pi-session result carries no stop reason|no repair on a reply cut at the length limit|a repair ran on a length-cut reply|packages/mindstone-gateway/src/pi-session-executor.ts|            ...(capture.finalAssistantCall?.stopReason ? { stopReason: capture.finalAssistantCall.stopReason } : {}),|
a turn stopped during the repair still records its reply as finished|a stop during the repair|a reply stored as finished|packages/mindstone-gateway/src/index.ts|        throw new Error("the turn was stopped while a proposal was being repaired");|
the repair doesn't share the turn's abort signal|a stop during the repair|the repair call kept running after the stop|packages/mindstone-gateway/src/index.ts|componentCatalog() : undefined), run.abortController.signal);|componentCatalog() : undefined), new AbortController().signal);
no time cap on the repair call|a repair slower than PROPOSAL_REPAIR_TIMEOUT_MS|the reply:|packages/mindstone-gateway/src/index.ts|    timeoutMs: PROPOSAL_REPAIR_TIMEOUT_MS,{NL}    signal,{NL}  }));{NL}  return answer.text;|    timeoutMs: 600_000,{NL}    signal,{NL}  }));{NL}  return answer.text;
the time cap is 60 s, not 30|a repair slower than PROPOSAL_REPAIR_TIMEOUT_MS|the cap is|packages/mindstone-core/src/channels/proposal-repair.ts|export const PROPOSAL_REPAIR_TIMEOUT_MS = 30_000;|export const PROPOSAL_REPAIR_TIMEOUT_MS = 60_000;
the repair isn't counted as proposal_repair usage|a skill block refused for what it holds|not counted as proposal_repair usage|packages/mindstone-gateway/src/index.ts|withUsagePurpose("proposal_repair",|withUsagePurpose("summary",
no proposal_repair event|a skill block refused for what it holds|the event:|packages/mindstone-gateway/src/index.ts|          event: "proposal_repair",|          event: "proposal_repair_x",
a refused memory block isn't a repair candidate|a memory block refused for what it holds|not one repair call|packages/mindstone-core/src/channels/approval.ts|            refuse("memory", blockIndex, body, decisiveFieldsRepairable("memory", body));|            void blockIndex;
a refused calendar block isn't a repair candidate|a calendar block refused for what it holds|not one repair call|packages/mindstone-core/src/channels/approval.ts|          refuse("calendar", blockIndex, body, decisiveFieldsRepairable("calendar", body));|          void blockIndex;
an unreadable block isn't a repair candidate|an unreadable skill block (broken JSON) is repaired|not repaired|packages/mindstone-core/src/channels/approval.ts|        refuse(kind, blockIndex, body, decisiveFieldsRepairable(kind, body));|        void blockIndex;
only the first refused kind is repaired|a skill and a memory block refused in one reply|the cards|packages/mindstone-core/src/channels/proposal-repair.ts|  for (const { kind, index, body, repairable } of extracted.refusedBlocks ?? []) {|  for (const { kind, index, body, repairable } of (extracted.refusedBlocks ?? []).slice(0, 1)) {
the skill feedback line isn't said|the next turn after a still-invalid skill is told why|no feedback line|packages/mindstone-core/src/skills/prompt.ts|    ...(options.lastProposalFeedback?.trim() ? [options.lastProposalFeedback.trim()] : []),|
the skill instructions lose the list shape|the instructions give each list field's exact shape|the skill instructions|packages/mindstone-core/src/skills/prompt.ts|    `The JSON is ${PROPOSAL_SHAPES.skill.shape.replace(/^One JSON object: /, "one object: ")}`,|
the persona instructions lose the list shape|the instructions give each list field's exact shape|the persona instructions|packages/mindstone-core/src/persona/create.ts|  if (!catalog) return [PERSONA_PROPOSAL_INSTRUCTIONS, lists, ...feedback].join("\n");|  if (!catalog) return [PERSONA_PROPOSAL_INSTRUCTIONS, ...feedback].join("\n");{NL}  void lists;
the persona instructions lose the list shape (with a catalog)|the instructions give each list field's exact shape|the persona instructions|packages/mindstone-core/src/persona/create.ts|    PERSONA_PROPOSAL_INSTRUCTIONS,{NL}    lists,{NL}|    PERSONA_PROPOSAL_INSTRUCTIONS,{NL}
a network block is a candidate where network isn't allowed|network proposals (offline)|a candidate where network isn't allowed|packages/mindstone-core/src/channels/proposal-repair.ts|kind === "network" ? scope.allowNetwork === true : true;|kind === "network" ? true : true;
the repair request carries the reply's text too|network proposals (offline)|the request carries more than the block|packages/mindstone-core/src/channels/proposal-repair.ts|  return { system: REPAIR_SYSTEM, user: parts.join("\n\n") };|  return { system: REPAIR_SYSTEM, user: parts.join("\n\n") + "\n\nNeed a domain." };
a repair on a delegated child's turn|no repair on a delegated child's turn|a repair ran on the delegated child's turn|packages/mindstone-core/src/channels/proposal-repair.ts|  return !turn.delegateChild{NL}    && turn.audience|  return turn.audience
a repair on a stopped turn|no repair on a turn already stopped before the repair|a repair ran on a stopped turn|packages/mindstone-core/src/channels/proposal-repair.ts|    && !turn.stopped{NL}|
a repair in a routing mode other than pi|no repair in a routing mode other than pi and pi-session|a repair ran in mock mode|packages/mindstone-core/src/channels/proposal-repair.ts|    && (turn.routingMode === "pi" {PIPE}{PIPE} turn.routingMode === "pi-session"){NL}|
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
a persona whose lists can't be read is a candidate|offline: a persona whose lists can't be read where the shape puts them|is a repair candidate|packages/mindstone-core/src/channels/proposal-repair.ts|    if (kind === "persona" && !personaRepairable(body)) continue;|
components added to an unreadable persona are taken|offline: a persona repair may only take away|components added to an unreadable persona were taken|packages/mindstone-core/src/channels/proposal-repair.ts|    if (repaired.components !== undefined) return "it lists components the block didn't";|    if (repaired.components !== undefined && false) return "it lists components the block didn't";
a persona field it doesn't have is sent for repair|not sent for repair: a persona with a field it doesn't have|a repair ran|packages/mindstone-core/src/channels/approval.ts|          if (!persona) refuse("persona", blockIndex, body, !extra);|          if (!persona) refuse("persona", blockIndex, body);
a calendar operation other than create or update is sent for repair|not sent for repair: a calendar operation other than create or update|a repair ran|packages/mindstone-core/src/channels/approval.ts|    { field: "operation", refused: (value) => value !== "create" && value !== "update" },|    { field: "operation", refused: () => false },
a network address is sent for repair|network proposals (offline): a wildcard, an address or a single name|is a repair candidate|packages/mindstone-core/src/channels/approval.ts|  network: [{ field: "domain", required: true, refused: (value) => value.trim().startsWith("*") {PIPE}{PIPE} !normalEgressHost(value) {PIPE}{PIPE} Boolean(egressProposalRefusal(normalEgressHost(value)!)) }],|  network: [{ field: "domain", required: true, refused: () => false }],
the persona shape puts new beside components|a persona repair that follows the shape|the persona shape|packages/mindstone-core/src/channels/proposal-repair.ts|and "new", inside "components" (an object with|and, beside "components", "new" (an object with
a network block's local or internal name is sent for repair|offline: a refusal made on purpose isn't sent|block is a repair candidate|packages/mindstone-core/src/channels/approval.ts| {PIPE}{PIPE} Boolean(egressProposalRefusal(normalEgressHost(value)!)) }],| }],
a network block without a domain is sent for repair|offline: a refusal made on purpose isn't sent|block is a repair candidate|packages/mindstone-core/src/channels/approval.ts|field: "domain", required: true,|field: "domain", required: false,
a calendar resource with hidden characters is sent for repair|offline: a refusal made on purpose isn't sent|block is a repair candidate|packages/mindstone-core/src/channels/approval.ts|    { field: "resource", refused: (value) => PROPOSAL_UNSAFE_NAME.test(value.trim()) },|    { field: "resource", refused: () => false },
a memory path with hidden characters is sent for repair|offline: a refusal made on purpose isn't sent|block is a repair candidate|packages/mindstone-core/src/channels/approval.ts|  memory: [{ field: "path", refused: (value) => PROPOSAL_UNSAFE_NAME.test(value.trim()) }],|  memory: [{ field: "path", refused: () => false }],
a key written with a \u escape is read as absent|offline: a refusal made on purpose isn't sent|block is a repair candidate|packages/mindstone-core/src/channels/approval.ts|  if (body.includes("\\u")) return { state: "ambiguous" };|
a field name written twice is read by its first|offline: a field the owner approves written any way but once|is a repair candidate|packages/mindstone-core/src/channels/approval.ts|  if (words.length !== 1 {PIPE}{PIPE} body.normalize("NFKC") !== body) return { state: "ambiguous" };|  if (body.normalize("NFKC") !== body) return { state: "ambiguous" };
a key that folds to a field's name is read as absent in JSON that parses|offline: a field the owner approves written any way but once|folded twin key is a repair candidate|packages/mindstone-core/src/channels/approval.ts|.filter((key) => foldedKey(key) === field.toLowerCase());|.filter((key) => key === field);
a repair may change a field the owner approves|offline: a repair never changes a network domain|a changed domain was taken|packages/mindstone-core/src/channels/proposal-repair.ts|  for (const { field } of PROPOSAL_DECISIVE_FIELDS[kind] ?? []) {{NL}    const given = proposalFieldAsWritten(originalBody, field);{NL}    if (given.state === "absent") continue;|  for (const { field } of PROPOSAL_DECISIVE_FIELDS[kind] ?? []) {{NL}    const given = proposalFieldAsWritten(originalBody, field);{NL}    if (given.state === "absent" {PIPE}{PIPE} field) continue;
an unreadable persona naming a list without the word components is a candidate|offline: a persona whose lists can't be read where the shape puts them|an unreadable persona naming a list or a field is a candidate|packages/mindstone-core/src/channels/proposal-repair.ts|  if (!readable(body)) return !/components{PIPE}boundaries{PIPE}"new"{PIPE}skills{PIPE}workflows{PIPE}knowledge{PIPE}tools{PIPE}permissions{PIPE}\\u/i.test(body);|  if (!readable(body)) return !/components{PIPE}boundaries{PIPE}"new"/i.test(body);
a persona with components the shape can't read is a candidate|not sent for repair: a persona listing under a key the shape doesn't have|a repair ran|packages/mindstone-core/src/channels/proposal-repair.ts|  return Boolean(record) && Object.keys(record!).every((key) => COMPONENT_KEYS.includes(key));|  return true;
a repair may drop components that aren't an object|offline: a persona whose lists can't be read where the shape puts them|a repair dropping a list-shaped components was taken|packages/mindstone-core/src/channels/proposal-repair.ts|  if (original.components !== undefined && !before) return|  if (original.components !== undefined && !before && false) return
a repair may drop a list under a key the shape doesn't have|offline: a persona whose lists can't be read where the shape puts them|a repair dropping a misnamed list was taken|packages/mindstone-core/src/channels/proposal-repair.ts|  if (before && Object.keys(before).some((key) => !COMPONENT_KEYS.includes(key))) return|  if (before && Object.keys(before).some((key) => !COMPONENT_KEYS.includes(key)) && false) return
R1 a list written as a string may be dropped|offline: a persona whose lists can't be read where the shape puts them|a repair dropping a list written as a string was taken|packages/mindstone-core/src/channels/proposal-repair.ts|const listGiven = (list: unknown): boolean => list !== undefined &&|const listGiven = (list: unknown): boolean => list !== undefined && typeof list !== "string" &&
R2 boundaries written as one string may be dropped|offline: a persona whose lists can't be read where the shape puts them|a repair dropping boundaries written as one string was taken|packages/mindstone-core/src/channels/proposal-repair.ts|  const boundaries = Array.isArray(original.boundaries) ? original.boundaries : [original.boundaries];|  const boundaries = Array.isArray(original.boundaries) ? original.boundaries : [];
a persona repair may change the id or name|offline: a persona repair keeps the id, the name and the boundaries|a changed id was taken|packages/mindstone-core/src/channels/proposal-repair.ts|    if (given.state === "found" && repaired[field] !== given.value) return|    if (given.state === "found" && repaired[field] !== given.value && false) return
a persona repair may add a boundary|offline: a persona repair keeps the id, the name and the boundaries|an added boundary was taken|packages/mindstone-core/src/channels/proposal-repair.ts|  if ([...keptBoundaries].some((item) => !givenBoundaries.has(item))) return|  if ([...keptBoundaries].some((item) => !givenBoundaries.has(item)) && false) return
a repair may add boundaries to an unreadable persona|offline: a persona repair keeps the id, the name and the boundaries|boundaries added to an unreadable persona were taken|packages/mindstone-core/src/channels/proposal-repair.ts|    return repaired.boundaries === undefined ? undefined :|    return true ? undefined :
R4 the rebuild doesn't compare the bodies|offline: the rebuild's body comparison|a body read back as another body was taken|packages/mindstone-core/src/channels/proposal-repair.ts|block.kind === split.blocks[index]!.kind && block.body.trim() === bodies[index])|block.kind === split.blocks[index]!.kind)
a stop during the repair writes no event|a stop during the repair|no proposal_repair event for the stopped repair|packages/mindstone-gateway/src/index.ts|        writeRepairEvent({ ...report, failure: "stopped" }, "failed", report.kinds);|
a field name written but not as the double-quoted key is read as absent|offline: a field the owner approves written any way but once|is a repair candidate|packages/mindstone-core/src/channels/approval.ts|  if (at === 0 {PIPE}{PIPE} !match) return { state: "ambiguous" };|  if (at === 0 {PIPE}{PIPE} !match) return { state: "absent" };
a persona whose id or name can't be read as written is a candidate|offline: a field the owner approves written any way but once|is a repair candidate|packages/mindstone-core/src/channels/proposal-repair.ts|  if (["id", "name"].some((field) => proposalFieldAsWritten(body, field).state === "ambiguous")) return false;|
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
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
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
if anchors_only; then anchors_finish proposal-repair "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Proposal repair mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Proposal repair mutation check passed: all ${killed} mutants killed by name."
