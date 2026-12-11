#!/usr/bin/env bash
# Mutation check for the stopped-proposal rules (scripts/smoke-stopped-proposal.sh): each rule is broken in a copy
# of the tree, the copy is built, and the smoke must fail on the check named for that mutant (a failure on some
# other check, or a crash, does not count as a kill). Every mutant must build: a mutant that doesn't compile is a
# failure of this check, never a kill. A kill is a FAIL on the named check that isn't a crash (an exception thrown
# inside it). The working tree is never changed: mutants are built in a temporary copy, with node_modules and
# vendor copied (cloned where the file system can), never linked. Ports: the smoke's, from MINDSTONE_SMOKE_PORT_BASE.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-stopped-proposal-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Stopped-proposal mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-stopped-proposal.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Stopped-proposal smoke test passed." "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | the check that must fail (start of its FAIL line) | file | text to find (exactly once; {NL} is a line break;
# {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a block read fail safe isn't proposal text|a turn stopped after a block that is read fail safe|packages/mindstone-core/src/channels/approval.ts|    return read.spans.length > 0 {PIPE}{PIPE} read.unread === true;|    return read.spans.length > 0;
a block cut out isn't proposal text|a turn stopped in the middle of a skill block written on its text's line|packages/mindstone-core/src/channels/approval.ts|    return read.spans.length > 0 {PIPE}{PIPE} read.unread === true;|    return read.unread === true;
any fence name is proposal text (an example too)|a turn stopped after a proposal example shown as written (a quote): no note|packages/mindstone-core/src/channels/approval.ts|    const read = splitProposalBlocks(raw);{NL}    return read.spans.length > 0 {PIPE}{PIPE} read.unread === true;|    return raw.length > 0;
a stopped reply gets no note|a turn stopped in the middle of a skill block written on its text's line|packages/mindstone-gateway/src/index.ts|      return shown.heldProposalText ? (text ? `${text}\n\n${STOPPED_PROPOSAL_NOTE}` : STOPPED_PROPOSAL_NOTE) : text;|      return text;
a broken-off reply says nothing was put up, not what the stored reply decided|a reply whose model call breaks off in the middle of a block|packages/mindstone-gateway/src/index.ts|      if (heldProposal && stored !== undefined) {|      if (heldProposal && stored === "\u0000") {
a held proposal says only "Still writing"|a turn that isn't stopped, with a complete skill block written over a second|packages/mindstone-gateway/src/index.ts|live.status("reply_held", shown.heldProposalText ? REPLY_HELD_PROPOSAL_STATUS_TEXT : REPLY_HELD_STATUS_TEXT);|live.status("reply_held", REPLY_HELD_STATUS_TEXT);
every hold says a proposal is being written|a hold on a bare fence line (no proposal text)|packages/mindstone-gateway/src/index.ts|live.status("reply_held", shown.heldProposalText ? REPLY_HELD_PROPOSAL_STATUS_TEXT : REPLY_HELD_STATUS_TEXT);|live.status("reply_held", REPLY_HELD_PROPOSAL_STATUS_TEXT);
a hold that starts in a push that showed text isn't timed|a hold on a bare fence line (no proposal text)|packages/mindstone-gateway/src/index.ts|                  if (held && !heldTimer && !heldSaid) {|                  if (!more && held && !heldTimer && !heldSaid) {
a block held on its text's line isn't timed|a turn stopped in the middle of a skill block written on its text's line|packages/mindstone-gateway/src/index.ts|                  const held = shown.holding {PIPE}{PIPE} shown.holdingProposalLine;|                  const held = shown.holding;
a non-owner's skill block isn't said|a non-owner's turn with a skill block, and one with a persona block|packages/mindstone-core/src/channels/approval.ts|  const notFromThisChat = (!params.allowSkill && Boolean(extracted.skill {PIPE}{PIPE} extracted.skillProposalError)){NL}|  const notFromThisChat = (!params.allowSkill && Boolean(extracted.skill && false)){NL}
a non-owner's persona block isn't said|a non-owner's turn with a skill block, and one with a persona block|packages/mindstone-core/src/channels/approval.ts|    {PIPE}{PIPE} (!params.allowPersona && Boolean(extracted.persona {PIPE}{PIPE} extracted.personaProposalError));|    {PIPE}{PIPE} (!params.allowPersona && false);
an owner's skill block is said as not from this chat|an owner's turn with the same skill block|packages/mindstone-core/src/channels/approval.ts|  const notFromThisChat = (!params.allowSkill && Boolean(|  const notFromThisChat = (Boolean(
a model-written copy of the stopped note is kept|core has the two notes, word for word|packages/mindstone-core/src/channels/gateway-notes.ts|SKILL_CLASH_EXTRA_NOTE, STOPPED_PROPOSAL_NOTE, PROPOSALS_NOT_FROM_THIS_CHAT_NOTE];|SKILL_CLASH_EXTRA_NOTE, PROPOSALS_NOT_FROM_THIS_CHAT_NOTE];
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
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
  elif grep -F "FAIL ${expect}" "${WORK}/smoke.log" | grep -qv ": CRASH "; then
    killed=$((killed + 1))
    echo "killed: ${name} [FAIL ${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-200)"
  fi
done <<<"${MUTANTS}"

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Stopped-proposal mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Stopped-proposal mutation check passed: all ${killed} mutants killed by name."
