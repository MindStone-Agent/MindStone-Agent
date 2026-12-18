#!/usr/bin/env bash
# Mutation check for smoke:models-json-lock (#500, slice 1): each mutant below removes one part of the models.json
# lock, the link refusal, the state file's rules or the plain-value rules, and the smoke must fail on it with the
# named check given beside it. A mutant that doesn't build or parse is an error here, never a kill. Run it alone: it
# rewrites source files for a moment and puts every one back (checked by checksum) when it ends, however it ends.
#   M0    withModelsFileLock runs its body without the lock                                   T-1.1
#   M25a  the link refusal removed from upsertIsolatedProvider                                T-1.3 (upsert)
#   M25b  the link refusal removed from removeIsolatedProvider                                T-1.3 (remove)
#   M25c  the link refusal removed from recordIsolatedModelInputs (a regression guard)        T-1.3 (record)
#   M25d  the gateway answers a linked models.json as unreadable, not as a link               T-1.3 (gateway)
#   L1    a live holder's lock is broken at once (stale threshold 0)                          T-1.2 (live holder)
#   L2    a stale lock is never broken                                                        T-1.2 (stale lock)
#   L3    a writer throws on a lock it can't have, instead of answering busy                  T-1.2 (busy, core)
#   L4    the gateway answers a busy lock as unreadable, not as "models.json is busy"         T-1.2 (busy, gateway)
#   L5    withModelsFileLock creates the agent directory with the usual mode, not 0700        T-1.5
#   L6    upsertIsolatedProvider writes over a models.json that doesn't parse                 T-1.4 (upsert)
#   L7    mindstone reset puts models.json back with a plain write (no lock, usual mode)      reset
#   S1    the state file is written with the usual mode, not 0600                             S-3
#   S2    the state file is written as given, not checked field by field                      S-5
#   S3    an update pass "running" is written to the state file                               S-6
#   S4    a state file that doesn't parse reads as empty with no error                        S-4
#   M1    R1 removed: a leading "!" is accepted                                               R1
#   M2    R2 removed: "$" is accepted                                                         R2
#   M2b   R2 narrowed to "${" only                                                            R2
#   M3    R3 removed: any field is accepted, and the values are the body's                    R3 (fields)
#   M10   R10 removed: listed ids that fail R1 or R2 are kept                                 R10
# MUTANT_ONLY="M0 M1" runs just those (exact ids; an id that matches no mutant is an error), and SKIP_UNMUTATED=1
# skips the unmutated run, so the set can be split across several runs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-models-lock-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

FILE_LOCK="packages/mindstone-core/src/config/file-lock.ts"
MODELS_LOCK="packages/mindstone-core/src/provider/models-file-lock.ts"
LOCAL_MODELS="packages/mindstone-core/src/provider/local-models.ts"
STATE="packages/mindstone-core/src/provider/provider-models-state.ts"
VALUES="packages/mindstone-core/src/provider/console-model-values.ts"
GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
CLI_INDEX="packages/mindstone-cli/src/index.ts"
SMOKE="scripts/smoke-models-json-lock.sh"
CHECKS="scripts/smoke-models-json-lock-checks.mjs"
FILES=("${FILE_LOCK}" "${MODELS_LOCK}" "${LOCAL_MODELS}" "${STATE}" "${VALUES}" "${GATEWAY_INDEX}" "${CLI_INDEX}" "${SMOKE}" "${CHECKS}")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
# Every build is forced, so the built files are always the sources'.
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { find packages/*/dist -name '*.js' -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
restore() {
  for file in "${FILES[@]}"; do cp "${BACKUP}/${file}" "${file}"; done
  if [[ "$(checksums)" != "${BEFORE}" ]]; then echo "ERROR: a file was not put back" >&2; exit 1; fi
}
cleanup() {
  restore
  build >/dev/null
  if [[ -n "${CLEAN_BUILT:-}" && "$(built_sum)" != "${CLEAN_BUILT}" ]]; then echo "ERROR: the built files differ from the clean build after the run" >&2; exit 1; fi
  rm -rf "${BACKUP}"
}
if anchors_only; then trap 'rm -rf "${BACKUP}"' EXIT; else trap cleanup EXIT; fi

# Replace exactly one occurrence of $2 with $3 in $1 (an error when it occurs zero or several times).
mutate() {
  FILE="$1" OLD="$2" NEW="$3" python3 - <<'PY'
import os, sys
path, old, new = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"]
text = open(path).read()
count = text.count(old)
if count != 1:
    sys.exit(f"mutation anchor found {count} times in {path}: {old!r}")
open(path, "w").write(text.replace(old, new))
PY
}

echo "== models.json lock mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-models-json-lock.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="M0 M25a M25b M25c M25d L1 L2 L3 L4 L5 L6 L7 S1 S2 S3 S4 M1 M2 M2b M3 M10"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
# A mutant is killed only when the smoke fails with the named check given for it ("^FAIL <name>"); any other failure
# (another check, a crash, a build that fails) is not a kill.
run_mutant() {
  local id="$1" expected="$2"
  if ! selected "${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  node --check "${CHECKS}" || { echo "ERROR ${id}: the checks don't parse" >&2; exit 1; }
  bash -n "${SMOKE}" || { echo "ERROR ${id}: the smoke does not parse" >&2; exit 1; }
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 ./scripts/smoke-models-json-lock.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  if ! grep -Eq "^FAIL ${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected check /^FAIL ${expected}/" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "^FAIL ${expected}" <<<"${out}" | cut -c1-220)"
  killed=$((killed + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}
if anchors_only; then mutate() { anchors_edit "$1" "$2" "$3"; }; run_mutant() { anchors_mutant "$1"; }; fi

mutate "${MODELS_LOCK}" '  return withFileLock(modelsFileLockPath(agentDir), "models.json", body);' '  return body();'
run_mutant M0 "T-1.1 two processes adding 50 ids each keep all 100"

mutate "${LOCAL_MODELS}" '  if (linkRefusal) return { path: isolatedModelsPath(agentDir), wrote: false, providerId, modelCount: 0, error: linkRefusal };' '  void linkRefusal;'
run_mutant M25a "T-1.3 upsertIsolatedProvider refuses a linked models.json"

mutate "${LOCAL_MODELS}" '  if (linkRefusal) return { path: isolatedModelsPath(agentDir), removed: false, error: linkRefusal };' '  void linkRefusal;'
run_mutant M25b "T-1.3 removeIsolatedProvider refuses a linked models.json"

mutate "${LOCAL_MODELS}" '    if (lstatSync(current.path).isSymbolicLink()) return { path: current.path, recorded: [], error: MODELS_JSON_LINK };' '    lstatSync(current.path);'
run_mutant M25c "T-1.3 recordIsolatedModelInputs refuses a linked models.json"

mutate "${GATEWAY_INDEX}" '  if (error === MODELS_JSON_LINK) return {' '  if (error === "never") return {'
run_mutant M25d "T-1.3 gateway: removing a provider from a linked models.json answers 409 naming the link"

mutate "${FILE_LOCK}" 'export const STALE_LOCK_MS = 2_000;' 'export const STALE_LOCK_MS = 0;'
run_mutant L1 "T-1.2 a live holder is not broken"

mutate "${FILE_LOCK}" '        if (Date.now() - statSync(lockPath).mtimeMs > STALE_LOCK_MS) {' '        if (Date.now() - statSync(lockPath).mtimeMs > STALE_LOCK_MS * 1000) {'
run_mutant L2 "T-1.2 a stale lock \(a crashed writer's, 10 s old\) is broken"

mutate "${LOCAL_MODELS}" '    if (isModelsFileBusy(error)) return busy(isolatedModelsPath(agentDir));' '    void busy;'
run_mutant L3 "T-1.2 a lock that can't be had in 5 s gives \"models.json is busy; try again\" and writes nothing: the writer threw"

mutate "${GATEWAY_INDEX}" '  if (error === MODELS_JSON_BUSY) return {' '  if (error === "never") return {'
run_mutant L4 "T-1.2 gateway: a lock that can't be had answers 409"

mutate "${MODELS_LOCK}" '  mkdirSync(agentDir, { recursive: true, mode: 0o700 });' '  mkdirSync(agentDir, { recursive: true });'
run_mutant L5 "T-1.5 withModelsFileLock creates a missing agent directory at 0700"

mutate "${LOCAL_MODELS}" '  if (current.error) {
    return { path: current.path, wrote: false, providerId, modelCount: 0, error: current.error };
  }' ''
run_mutant L6 "T-1.4 upsertIsolatedProvider never rewrites a models.json that doesn't parse"

mutate "${CLI_INDEX}" '    if (file.relativePath === "pi-agent/models.json") {' '    if (file.relativePath === "never") {'
run_mutant L7 "reset --keep-pi-auth puts models.json back byte for byte at 0600"

mutate "${STATE}" '  writeFileAtomicSync(path, `${JSON.stringify(stored, null, 2)}\n`, 0o600);' '  writeFileAtomicSync(path, `${JSON.stringify(stored, null, 2)}\n`);'
run_mutant S1 "S-3 state file: written at 0600"

mutate "${STATE}" '  const stored = normalizeProviderModelsState(state);' '  const stored = state;'
run_mutant S2 "S-5 state file: keys, addresses and replies are never written"

mutate "${STATE}" '  if (!isRecord(value) || value.state !== "done") return undefined;' '  if (!isRecord(value)) return undefined;'
run_mutant S3 "S-6 state file: an update pass \"running\" is never written"

mutate "${STATE}" '  } catch {
    return { path, exists: true, state: emptyProviderModelsState(), error: PROVIDER_MODELS_STATE_UNREADABLE };' '  } catch {
    return { path, exists: true, state: emptyProviderModelsState() };'
run_mutant S4 "S-4 state file: a file that doesn't parse reads as empty with the error"

mutate "${VALUES}" '  if (value.startsWith("!")) return' '  if (false && value.startsWith("!")) return'
run_mutant M1 "R1 an id or name starting with \"!\" is refused"

mutate "${VALUES}" '  if (value.includes("$")) return' '  if (false && value.includes("$")) return'
run_mutant M2 "R2 an id or name holding \"\\$\" anywhere is refused"

mutate "${VALUES}" '  if (value.includes("$")) return' '  if (value.includes("${")) return'
run_mutant M2b "R2 an id or name holding \"\\$\" anywhere is refused"

mutate "${VALUES}" '    if ((CONSOLE_MODEL_FIELDS as readonly string[]).includes(key)) continue;' '    continue;'
mutate "${VALUES}" '  return { ok: true, values };' '  return { ok: true, values: { ...record, ...values } as ConsoleModelValues };'
run_mutant M3 "R3 a field outside id, name, contextWindow and readsImages is refused by name"

mutate "${VALUES}" '    if (plainValueProblem("id", id)) skipped += 1;
    else kept.push(id);' '    kept.push(id);'
run_mutant M10 "R10 listed ids that fail R1 or R2 are skipped and counted"

if anchors_only; then anchors_finish models-json-lock "exactly once"; fi
[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== models.json lock mutation check passed: ${killed} of ${TOTAL} mutants killed =="
