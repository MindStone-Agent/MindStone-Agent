#!/usr/bin/env bash
# Mutation check for data classification PR 2 (#324): each guard the PR adds is turned off in a copy
# of the tree, the copy is built, and scripts/smoke-classification-preflight.sh or
# scripts/smoke-classification-config.sh must fail. A guard
# whose removal leaves the smoke green is reported and fails this check.
#   The six guards the PR is about: the refuse path, the route path, the sticky conversation level,
#   the rewind, ignoring a client-sent classification, the handoff session check. And the ones around
#   them: core's own refuse and route, the raise, the detectors, a required rewind, invalid config,
#   approval refusing, the context-window fit, the reset's permission and a connector's rotation.
# The working tree is never changed: mutants are built in a temporary copy that links node_modules
# and vendor. Binds base+75..78 (the preflight and config smokes' ports), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-classification-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Classification mutation check =="

# The copy: everything but node_modules, vendor and .git; node_modules entries are links to this
# tree's, except the workspace packages, which point at the copy's own.
rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

run_smoke() {
  (cd "${WORK}/tree" && npm run build:mindstone >"${WORK}/build.log" 2>&1) || { echo "build failed:"; tail -20 "${WORK}/build.log"; return 2; }
  # Each smoke must pass, and a pass is its own last line, not only its exit code.
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-classification-preflight.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Classification preflight smoke test passed.$" "${WORK}/smoke.log" || return 1
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-classification-config.sh >>"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Classification config section smoke test passed.$" "${WORK}/smoke.log"
}

# The unmutated copy passes first, or nothing below means anything.
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once) | replacement
# (read, not $(cat <<EOF): bash 3.2 misparses a quote inside a heredoc in a command substitution.)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOF' || true
refuse path (gateway)|packages/mindstone-gateway/src/index.ts|  if (classified?.outcome.outcome === "refuse") {|  if (classified?.outcome.outcome === "refuse" && (false as boolean)) {
route path (gateway)|packages/mindstone-gateway/src/index.ts|  if (classified?.outcome.outcome === "route") model = { ...model, id: classified.outcome.model };|  if (classified?.outcome.outcome === "route" && (false as boolean)) model = { ...model, id: classified.outcome.model };
sticky level (the conversation level read back)|packages/mindstone-core/src/classification/turn.ts|    sessionLevel: sidecar ? sidecarLevel(policy, sidecar, rewind) : undefined,|    sessionLevel: undefined,
rewind lowers the level when it settles|packages/mindstone-gateway/src/index.ts|              lowerConversationLevelForRewind({ sessionKey: input.sessionKey, takenBack: hashes.takenBack, kept: hashes.kept, runId: raiseToken });|              void hashes;
client-sent classification ignored|packages/mindstone-gateway/src/classification-gate.ts|  if (!classificationOn \|\| !metadata \|\| !Object.hasOwn(metadata, "classification")) return metadata;|  if (!classificationOn \|\| !metadata \|\| !Object.hasOwn(metadata, "classification") \|\| (true as boolean)) return metadata;
handoff session check (CLI chat)|packages/mindstone-core/src/chat/run.ts|    && (!classification.enabled \|\| handoffSessionKey(currentHandoff.text) === input.sessionKey)|    && true
refuse path (core chat turn)|packages/mindstone-core/src/chat/run.ts|    if (classified.outcome.outcome === "refuse") {|    if (classified.outcome.outcome === "refuse" && (false as boolean)) {
route path (core chat turn)|packages/mindstone-core/src/chat/run.ts|  const turnModel: MindStoneModelInfo = classified?.outcome.outcome === "route" ? { ...input.model, id: classified.outcome.model } : input.model;|  const turnModel: MindStoneModelInfo = input.model;
the conversation level is raised|packages/mindstone-core/src/classification/turn.ts|  if (outcome.outcome !== "refuse") {|  if (outcome.outcome !== "refuse" && (false as boolean)) {
detectors raise a label|packages/mindstone-core/src/classification/ledger.ts|  const detected = detectedLevel(policy, hits);|  const detected = undefined as string \| undefined;
a required rewind that doesn't happen stops the turn|packages/mindstone-gateway/src/pi-session-executor.ts|?.mustRewind === true && !rewind.rewound) throw new PiSessionRewindRequiredError();|?.mustRewind === true && false) throw new PiSessionRewindRequiredError();
an invalid enabled config refuses|packages/mindstone-core/src/classification/ledger.ts|  if (loaded.invalid) {|  if (loaded.invalid && (false as boolean)) {
approval refuses until PR 10, and says so|packages/mindstone-core/src/classification/ledger.ts|  if (decision.outcome === "approval") return refusal("approval_pending");|  if (decision.outcome === "approval") return refusal("uncleared");
a route target must fit the conversation|packages/mindstone-core/src/classification/ledger.ts|      if (input.fits && !(await input.fits(candidate))) continue;|      void input.fits;
a reset needs advanced settings|packages/mindstone-gateway/src/index.ts|    if (!readAdminPermissions(paths.dataDir).advancedSettings) {\n      refuse(403, { error: "resetting a conversation's classification level|    if ((false as boolean) && !readAdminPermissions(paths.dataDir).advancedSettings) {\n      refuse(403, { error: "resetting a conversation's classification level
concurrent turns on a conversation decide one at a time|packages/mindstone-core/src/classification/turn.ts|  await previous;\n  try {|  void previous;\n  try {
a route target Pi's registry doesn't list never fits|packages/mindstone-gateway/src/classification-gate.ts|  if (!listed) return false;|  if (!listed) return true;
the last check on the model Pi resolved (pi-session)|packages/mindstone-gateway/src/pi-session-executor.ts|      if (typeof classificationCheck === "function") (classificationCheck|      if (typeof classificationCheck === "function" && (false as boolean)) (classificationCheck
the last check counts a level risen since preflight|packages/mindstone-core/src/classification/turn.ts|      if (now) levels.push(now.level);|      void now;
a turn records only what it adds|packages/mindstone-core/src/classification/turn.ts|      level: classified.ledger.added.level,|      level: classified.ledger.level,
a late refusal drops the turn's raise|packages/mindstone-gateway/src/index.ts|        dropConversationRaise({ sessionKey: input.sessionKey, runId: raiseToken });|        void raiseToken;
a refused turn doesn't move the conversation path|packages/mindstone-gateway/src/index.ts|    if (!classificationRefused(routed.body)) recordConversationPath(|    if (true as boolean) recordConversationPath(
the last check on the model Pi resolved (pi route)|packages/mindstone-gateway/src/pi-provider.ts|    if (typeof classificationCheck === "function") (classificationCheck|    if (typeof classificationCheck === "function" && (false as boolean)) (classificationCheck
a handoff is recorded at the level of its whole tail|packages/mindstone-core/src/classification/ledger.ts|  return maxLevel(policy.order, entries.filter((entry) => entry.role !== "event").map((entry) => ledgerEntryLabel(policy, entry).level), turnLevel);|  return maxLevel(policy.order, [], turnLevel);
an unreadable raise makes the sidecar unreadable|packages/mindstone-core/src/classification/sidecar.ts|    if (raises.length !== parsed.raises.length) return undefined;|    void raises;
entries stored while the config is invalid are labelled at the top|packages/mindstone-core/src/classification/ledger.ts|  else loaded = askedOn ? Object.freeze({ policy: INVALID_LABEL_POLICY,|  else loaded = askedOn ? Object.freeze({ policy: OFF_POLICY,
a stopped reply is labelled at its turn's level|packages/mindstone-gateway/src/index.ts|          decidedTurn = decided;|          void decided;
the invalid-config notice tells the user an admin must fix the settings|packages/mindstone-core/src/classification/ledger.ts|no message is sent to any model until an admin fixes the classification settings|no message is sent to any model for now
a reset connector conversation uses its fresh session|packages/mindstone-gateway/src/index.ts|  const sessionKey = connectorClassification.enabled ? rotatedSessionKey(baseSessionKey) : baseSessionKey;|  const sessionKey = baseSessionKey;
classification is an editable config section|packages/mindstone-gateway/src/admin-api.ts|  "classification",\n  "contextManagement",|  "contextManagement",
a classification block that doesn't validate can't be turned on|packages/mindstone-gateway/src/index.ts|        if (!resolved.ok && turnsOn) {|        if (!resolved.ok && turnsOn && (false as boolean)) {
classification's permission is checked before validation|packages/mindstone-gateway/src/index.ts|        if (!readAdminPermissions(paths.dataDir).advancedSettings) {\n          refuse(403, {\n            error: "these settings need the advanced-settings permission",\n            errors: changed.map(|        if ((false as boolean) && !readAdminPermissions(paths.dataDir).advancedSettings) {\n          refuse(403, {\n            error: "these settings need the advanced-settings permission",\n            errors: changed.map(
classification problems don't quote the value|packages/mindstone-gateway/src/index.ts|  return maskInlineSecrets(issue.replace(/([,;] got )|  return maskInlineSecrets(issue.replace(/(DISABLED)
the credential detector isn't masked as a secret|packages/mindstone-gateway/src/admin-api.ts|  if (isDetectorSettings(key, value)) return false;|  void isDetectorSettings;
the credential detector can be written|packages/mindstone-gateway/src/admin-api.ts|  const secretSlot = !detectorSlot && (|  const secretSlot = (detectorSlot \|\| true) && (
classification warnings are returned|packages/mindstone-gateway/src/index.ts|...(classificationWarnings.length ? { warnings: classificationWarnings } : {})|...({})
EOF

killed=0
survived=()
total=0
while IFS= read -r line; do
  [[ -z "${line}" ]] && continue
  total=$((total + 1))
  name="${line%%|*}"; rest="${line#*|}"
  file="${rest%%|*}"; rest="${rest#*|}"
  # Split on the first unescaped "|": the find text and the replacement may hold "\|".
  find_text="$(python3 -c 'import re,sys; parts=re.split(r"(?<!\\)\|", sys.argv[1], maxsplit=1); print(parts[0].replace("\\|","|").replace("\\n","\n"), end="")' "${rest}")"
  replace_text="$(python3 -c 'import re,sys; parts=re.split(r"(?<!\\)\|", sys.argv[1], maxsplit=1); print(parts[1].replace("\\|","|").replace("\\n","\n"), end="")' "${rest}")"
  cp "${WORK}/tree/${file}" "${WORK}/original"
  FIND="${find_text}" REPLACE="${replace_text}" python3 - "${WORK}/tree/${file}" <<'PY'
import os, sys
path = sys.argv[1]
text = open(path).read()
find, replace = os.environ["FIND"], os.environ["REPLACE"]
if text.count(find) != 1:
    sys.exit(f"the mutant's text is found {text.count(find)} times in {path}: {find[:80]!r}")
open(path, "w").write(text.replace(find, replace))
PY
  if run_smoke; then
    echo "SURVIVED: ${name}"
    survived+=("${name}")
  else
    status=$?
    if [[ "${status}" -eq 2 ]]; then echo "BUILD FAILED: ${name}"; cp "${WORK}/original" "${WORK}/tree/${file}"; exit 1; fi
    failed_at="$(grep -E '^FAIL|AssertionError|Error \[ERR_ASSERTION\]|^  message:|^[a-z].*!= ' "${WORK}/smoke.log" | head -1 | cut -c1-160)"
    echo "killed: ${name} (${failed_at:-smoke failed})"
    killed=$((killed + 1))
  fi
  cp "${WORK}/original" "${WORK}/tree/${file}"
done <<<"${MUTANTS}"

if [[ "${total}" -lt 36 ]]; then echo "only ${total} mutants were read; expected 36"; exit 1; fi
echo "${killed} of ${total} mutants killed"
if [[ ${#survived[@]} -gt 0 ]]; then
  printf 'survived: %s\n' "${survived[@]}"
  exit 1
fi
echo "Classification mutation check passed."
