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
#   L7    mindstone reset puts models.json back with a plain write (no lock, usual mode)      reset (models.json)
#         (that the reset's restore takes the lock can't be seen from outside: the reset removes the runtime
#         folder, and any lock held in it, before it restores; restoreIsolatedModelsFile's lock is W4's)
#   S1    the state file is written with the usual mode, not 0600                             S-3
#   S2    the state file is written as given, not checked field by field                      S-5
#   S3    an update pass "running" is written to the state file                               S-6
#   S4    a state file that doesn't parse reads as empty with no error                        S-4
#   M1    R1 removed: a leading "!" is accepted                                               R1
#   M2    R2 removed: "$" is accepted                                                         R2
#   M2b   R2 narrowed to "${" only                                                            R2
#   M3    R3 removed: any field is accepted, and the values are the body's                    R3 (fields)
#   M10   R10 removed: listed ids that fail R1 or R2 are kept                                 R10
#   W1    upsertIsolatedProvider alone writes without the lock                                T-1.2 (upsert waits)
#   W2    removeIsolatedProvider alone writes without the lock                                T-1.2 (remove waits)
#   W3    recordIsolatedModelInputs alone writes without the lock                             T-1.2 (record waits)
#   W4    restoreIsolatedModelsFile alone writes without the lock                             T-1.2 (restore waits)
#   W5    the CLI setup answers a busy models.json with "fix or remove that file"            CLI setup busy message
#   L7b   mindstone reset puts auth.json back with a plain write (usual mode)                 reset (auth.json)
#   L7c   mindstone reset makes pi-agent with the usual mode, not 0700                        reset (pi-agent 0700)
#   L8    the lock's wait doubled (10 s): the gateway blocks past 5 s                         T-1.2 gateway busy (DELETE)
#   L9    the gateway's DELETE blocks 3 s after its write                                     T-1.2 gateway no lock held (median)
#   L10   the gateway's DELETE blocks 400 ms before every write, with no lock held            T-1.2 gateway no lock held (median)
#   L11   the lock is retried every 300 ms, not 5 ms                                          T-1.2 retry trace (fresh holder)
#   L12   the lock is retried every 900 ms                                                    T-1.2 retry trace (fresh holder)
#   L15   the lock is retried every 150 ms                                                    T-1.2 retry trace (fresh holder)
#   L16   the lock is retried every 225 ms                                                    T-1.2 retry trace (fresh holder)
#   L13   the retry slows to 700 ms after half a second of waiting                            T-1.2 retry trace (fresh holder)
#   L14   the retry backs off exponentially (doubling every 100 ms of waiting, up to 1 s)    T-1.2 retry trace (fresh holder)
#   X1    the retry slows to 700 ms after 1 s of waiting                                      T-1.2 retry trace (fresh holder)
#   X2    the retry sleeps until the deadline after 1 s of waiting                            T-1.2 retry trace (fresh holder)
#   R100  the lock is retried every 100 ms                                                    T-1.2 retry trace (fresh holder)
#   R80   the lock is retried every 80 ms                                                     T-1.2 retry trace (fresh holder)
#   JIT   the retry is jittered (5 ms, plus or minus up to 3 ms)                              T-1.2 retry trace (fresh holder)
#   MC1   the lock's clock is wired from an environment variable                              T-1.2 clock test-only (process.env)
#   MC2   a production caller passes the lock a sleep                                         T-1.2 clock test-only (a call passes a clock)
#   RC1   the real path's sleep does nothing (the waiter spins)                               T-1.2 real clock busy (CPU)
#   RC2   the wait's timeout never fires                                                      T-1.2 real clock busy (never ends)
#   SL100 the lock's own sleep is 100 times too long (500 ms a try)                           T-1.2 real clock busy (tries)
#   SL20  the lock's own sleep is 20 times too long (100 ms a try)                            T-1.2 real clock busy (tries)
#   SLX   an extra real 100 ms sleep beside the injected one                                  T-1.2 real clock busy (tries)
#   BYP   the retry's call site sleeps for real, bypassing the injected sleep                 T-1.2 retry trace (stopped by name)
#   BW1   the busy-wait child crashes at its start (a mutant of the checks)                   T-1.2 real clock busy (a crash)
#   L17   the gateway blocks 800 ms on the first admin write after an idle second             T-1.2 gateway isolated writes (median)
#   X3    the gateway blocks 800 ms just after answering the first write after an idle second T-1.2 gateway isolated writes (median)
#   WS1   a name of only spaces answered with the length rule                                 R3 a name of only spaces
#   P1    the preset registration answers a busy lock as unreadable                           T-1.2 gateway busy (preset)
#   P2    the enterprise registration answers a busy lock as unwritable                       T-1.2 gateway busy (enterprise)
#   P3    the enterprise DELETE answers a busy lock as unreadable                             T-1.2 gateway busy (DELETE)
#   S5    the state's provider map has a prototype ("constructor" finds a function)          S-8
#   S6    a linked state file is read through                                                 S-9
#   S7    a linked state file is written over                                                 S-9
#   A1    the Console id class widened past visible ASCII                                     R3 id outside visible ASCII, U+E0178
#   N1    default-ignorable characters accepted in a name                                     R3 shows nothing, a single U+180B
#   N2    a variation selector allowed after a character that isn't an emoji                  R3 selector, after a Latin letter
#   N4    the joiner placement rule dropped                                                   R3 joiners, a non-joiner at the start
#   N5    the refused classes (control, format, surrogate, private use, separators) dropped   R3 refused classes, U+0000
#   N6    the refused classes widened to punctuation                                          R3 typographic punctuation accepted
#   J1    a joiner allowed next to ASCII                                                      R3 joiners, between Latin letters
#   J2    a joiner no longer allowed before a mark                                            R3 joiners accepted, Bengali ra with ya-phala
#   SP1   a space allowed at the start or the end                                            R3 spaces, a space at the start
#   SP2   two spaces in a row allowed                                                         R3 spaces, two spaces in a row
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
WIZARD="packages/mindstone-core/src/wizard/config.ts"
SMOKE="scripts/smoke-models-json-lock.sh"
CHECKS="scripts/smoke-models-json-lock-checks.mjs"
FILES=("${FILE_LOCK}" "${MODELS_LOCK}" "${LOCAL_MODELS}" "${STATE}" "${VALUES}" "${GATEWAY_INDEX}" "${CLI_INDEX}" "${WIZARD}" "${SMOKE}" "${CHECKS}")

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

ALL_IDS="M0 M25a M25b M25c M25d L1 L2 L3 L4 L5 L6 L7 S1 S2 S3 S4 M1 M2 M2b M3 M10 W1 W2 W3 W4 W5 L7b L7c L8 L9 L10 P1 P2 P3 S5 S6 S7 A1 N1 N2 N4 N5 N6 J1 J2 SP1 SP2 L11 L12 L15 L16 L13 L14 X1 X2 R100 R80 JIT MC1 MC2 RC1 RC2 SL100 SL20 SLX BYP BW1 L17 X3 WS1"
SELECTED="${MUTANT_ONLY:-${ALL_IDS}}"
for id in ${SELECTED}; do [[ " ${ALL_IDS} " == *" ${id} "* ]] || { echo "ERROR: no mutant ${id}" >&2; exit 1; }; done
TOTAL="$(wc -w <<<"${SELECTED}" | tr -d ' ')"
selected() { [[ " ${SELECTED} " == *" $1 "* ]]; }
killed=0
# A mutant is killed only when the smoke fails with the named check given for it ("^FAIL <name>"); any other failure
# (another check, a crash, a build that fails) is not a kill.
# $3 "checks": the mutant is in the smoke's checks (nothing built changes; the checks must still parse and differ).
run_mutant() {
  local id="$1" expected="$2" where="${3:-source}"
  if ! selected "${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  node --check "${CHECKS}" || { echo "ERROR ${id}: the checks don't parse" >&2; exit 1; }
  bash -n "${SMOKE}" || { echo "ERROR ${id}: the smoke does not parse" >&2; exit 1; }
  if [[ "${where}" == "checks" ]]; then
    ! cmp -s "${CHECKS}" "${BACKUP}/${CHECKS}" || { echo "ERROR ${id}: the mutant did not change the checks" >&2; exit 1; }
  else
    [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  fi
  local out status=0
  # MUTANT_ENV, set on the call, passes a mutant's own settings to the smoke (for example a shorter race).
  # shellcheck disable=SC2086  # word splitting of the settings is wanted
  out="$(env ${MUTANT_ENV:-} SKIP_BUILD=1 ./scripts/smoke-models-json-lock.sh 2>&1)" || status=$?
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

mutate "${MODELS_LOCK}" '  return withFileLock(modelsFileLockPath(agentDir), "models.json", body, clock);' '  return body();'
run_mutant M0 "T-1.1 two processes adding 50 ids each keep all 100"

mutate "${LOCAL_MODELS}" '  if (linkRefusal) return { path: isolatedModelsPath(agentDir), wrote: false, providerId, modelCount: 0, error: linkRefusal };' '  void linkRefusal;'
run_mutant M25a "T-1.3 upsertIsolatedProvider refuses a linked models.json"

mutate "${LOCAL_MODELS}" '  if (linkRefusal) return { path: isolatedModelsPath(agentDir), removed: false, error: linkRefusal };' '  void linkRefusal;'
run_mutant M25b "T-1.3 removeIsolatedProvider refuses a linked models.json"

mutate "${LOCAL_MODELS}" '    if (lstatSync(current.path).isSymbolicLink()) return { path: current.path, recorded: [], error: MODELS_JSON_LINK };' '    lstatSync(current.path);'
run_mutant M25c "T-1.3 recordIsolatedModelInputs refuses a linked models.json"

mutate "${GATEWAY_INDEX}" '  if (error === MODELS_JSON_LINK) return {' '  if (error === "never") return {'
run_mutant M25d "T-1.3 gateway: DELETE /admin/providers/enterprise-openai answers a linked models.json with 409 naming the link"

mutate "${FILE_LOCK}" 'export const STALE_LOCK_MS = 2_000;' 'export const STALE_LOCK_MS = 0;'
run_mutant L1 "T-1.2 upsertIsolatedProvider waits for a live holder and writes only after it releases: the holder's lock was taken from it while it held it"

mutate "${FILE_LOCK}" '        if (now() - statSync(lockPath).mtimeMs > STALE_LOCK_MS) {' '        if (now() - statSync(lockPath).mtimeMs > STALE_LOCK_MS * 1000) {'
run_mutant L2 "T-1.2 a stale lock \(a crashed writer's, 10 s old\) is broken"

mutate "${LOCAL_MODELS}" '    if (isModelsFileBusy(error)) return busy(isolatedModelsPath(agentDir));' '    void busy;'
run_mutant L3 "T-1.2 a lock that can't be had in 5 s gives \"models.json is busy; try again\" and writes nothing: the writer threw"

mutate "${GATEWAY_INDEX}" '  if (error === MODELS_JSON_BUSY) return {' '  if (error === "never") return {'
run_mutant L4 "T-1.2 gateway: DELETE /admin/providers/enterprise-openai answers a lock that can't be had with 409"

mutate "${MODELS_LOCK}" '  mkdirSync(agentDir, { recursive: true, mode: 0o700 });' '  mkdirSync(agentDir, { recursive: true });'
run_mutant L5 "T-1.5 withModelsFileLock creates a missing agent directory at 0700"

mutate "${LOCAL_MODELS}" '  if (current.error) {
    return { path: current.path, wrote: false, providerId, modelCount: 0, error: current.error };
  }' ''
run_mutant L6 "T-1.4 upsertIsolatedProvider never rewrites a models.json that doesn't parse"

mutate "${CLI_INDEX}" '      const restored = restoreIsolatedModelsFile(dirname(path), file.body);
      if (restored.error) throw new Error(`Could not put back ${path}: ${restored.error}`);' '      writeFileSync(path, file.body);'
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

mutate "${LOCAL_MODELS}" '  return underModelsFileLock(
    agentDir,
    (path) => ({ path, wrote: false, providerId, modelCount: 0, error: MODELS_JSON_BUSY }),
    () => upsertIsolatedProviderNow(agentDir, providerId, provider, options),
  );' '  return upsertIsolatedProviderNow(agentDir, providerId, provider, options);'
run_mutant W1 "T-1.2 upsertIsolatedProvider waits for a live holder and writes only after it releases: it wrote"

mutate "${LOCAL_MODELS}" '  return underModelsFileLock(
    agentDir,
    (path) => ({ path, removed: false, error: MODELS_JSON_BUSY }),
    () => removeIsolatedProviderNow(agentDir, providerId),
  );' '  return removeIsolatedProviderNow(agentDir, providerId);'
run_mutant W2 "T-1.2 removeIsolatedProvider waits for a live holder and writes only after it releases: it wrote"

mutate "${LOCAL_MODELS}" '  return underModelsFileLock(
    agentDir,
    (path) => ({ path, recorded: [], error: MODELS_JSON_BUSY }),
    () => recordIsolatedModelInputsNow(agentDir, providerId, inputs),
  );' '  return recordIsolatedModelInputsNow(agentDir, providerId, inputs);'
run_mutant W3 "T-1.2 recordIsolatedModelInputs waits for a live holder and writes only after it releases: it wrote"

mutate "${LOCAL_MODELS}" '  return underModelsFileLock(
    agentDir,
    (path) => ({ path, restored: false, error: MODELS_JSON_BUSY }),
    () => restoreIsolatedModelsFileNow(agentDir, content),
  );' '  return restoreIsolatedModelsFileNow(agentDir, content);'
run_mutant W4 "T-1.2 restoreIsolatedModelsFile waits for a live holder and writes only after it releases: it wrote"

mutate "${WIZARD}" '  return error === MODELS_JSON_BUSY' '  return error === "never"'
run_mutant W5 "the CLI setup answers a busy models.json with \"try again\""

mutate "${CLI_INDEX}" '    writeFileAtomicSync(path, file.body, 0o600);' '    writeFileSync(path, file.body);'
run_mutant L7b "reset --keep-pi-auth puts auth.json back byte for byte at 0600"

mutate "${CLI_INDEX}" '    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });' '    mkdirSync(dirname(path), { recursive: true });'
run_mutant L7c "reset --keep-pi-auth makes pi-agent 0700 whichever files were kept"

mutate "${FILE_LOCK}" 'export const LOCK_WAIT_MS = 5_000;' 'export const LOCK_WAIT_MS = 10_000;'
run_mutant L8 "T-1.2 gateway: DELETE /admin/providers/enterprise-openai answers a lock that can't be had .*: /health took up to [0-9]+ ms, past the lock's"

mutate "${GATEWAY_INDEX}" '      const removed = removeIsolatedProvider(agentDir, providerId);' '      const removed = removeIsolatedProvider(agentDir, providerId);
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 3000);'
run_mutant L9 "T-1.2 gateway: with no lock held, /health's median during back-to-back admin writes .*: /health's median during the writes was"

mutate "${GATEWAY_INDEX}" '      const removed = removeIsolatedProvider(agentDir, providerId);' '      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 400);
      const removed = removeIsolatedProvider(agentDir, providerId);'
run_mutant L10 "T-1.2 gateway: with no lock held, /health's median during back-to-back admin writes .*: /health's median during the writes was"

mutate "${GATEWAY_INDEX}" 'modelsJsonRefusal(result.error, {' 'modelsJsonRefusal("", {'
run_mutant P1 "T-1.2 gateway: POST /admin/providers/lmstudio answers a lock that can't be had"

mutate "${GATEWAY_INDEX}" 'modelsJsonRefusal(result?.error ?? "", {' 'modelsJsonRefusal("", {'
run_mutant P2 "T-1.2 gateway: POST /admin/providers/enterprise/enterprise-openai answers a lock that can't be had"

mutate "${GATEWAY_INDEX}" 'modelsJsonRefusal(removed.error, {' 'modelsJsonRefusal("", {'
run_mutant P3 "T-1.2 gateway: DELETE /admin/providers/enterprise-openai answers a lock that can't be had"

mutate "${STATE}" '    providers: Object.create(null) as Record<string, ProviderListState>,' '    providers: {} as Record<string, ProviderListState>,'
run_mutant S5 "S-8 state file: provider ids constructor, toString and __proto__ find only what was stored"

mutate "${STATE}" '  if (stateFileIsLink(path)) return { path, exists: true,' '  if (false && stateFileIsLink(path)) return { path, exists: true,'
run_mutant S6 "S-9 state file: a linked state file is neither read through nor written over: the link was read through"

mutate "${STATE}" '  if (stateFileIsLink(path)) return { path, state:' '  if (false && stateFileIsLink(path)) return { path, state:'
run_mutant S7 "S-9 state file: a linked state file is neither read through nor written over: the write over the link wasn't refused"

mutate "${VALUES}" 'const CONSOLE_ID = new RegExp(String.raw`^[!-~]+$`);' 'const CONSOLE_ID = new RegExp(String.raw`^[^ ]+$`, "u");'
run_mutant A1 "R3 an id outside visible ASCII is refused: case gpt-4o and a variation selector supplement"

mutate "${VALUES}" '    if (DEFAULT_IGNORABLE.test(character) || BLANK_LOOKING.has(code)) return' '    if (BLANK_LOOKING.has(code)) return'
run_mutant N1 "R3 a name holding a character that shows nothing is refused .*: case a single U\+180B"

mutate "${VALUES}" '      if (!test(EMOJI_PROPERTY, characters[index - 1])) return' '      if (characters[index - 1] === undefined) return'
run_mutant N2 "R3 a variation selector is refused unless it follows an emoji: case a selector after a Latin letter"

mutate "${VALUES}" '      if (!joinsAfter(characters[index - 1], characters[index - 2]) || !joinsBefore(characters[index + 1])) {' '      if (characters.length < 0) {'
run_mutant N4 "R3 a zero-width non-joiner or joiner is refused unless it stands between two characters that aren't ASCII and may be joined: case a non-joiner at the start"

mutate "${VALUES}" '    if (REFUSED_CLASS.test(character)) return' '    if (character.length < 0) return'
run_mutant N5 "R3 a name holding a control, format, surrogate, private-use or separator character, or a space other than U\+0020, is refused: case U\+0000"

mutate "${VALUES}" '^[\p{Cc}\p{Cf}\p{Cs}\p{Co}\p{Zl}\p{Zp}]$' '^[\p{Cc}\p{Cf}\p{Cs}\p{Co}\p{Zl}\p{Zp}\p{Pi}\p{Pf}\p{Pd}\p{Po}]$'
run_mutant N6 "R3 typographic punctuation is accepted in a name: case a right single quote"

mutate "${VALUES}" '  if (!notAscii(before)) return false;' '  void before;'
mutate "${VALUES}" '  if (!notAscii(after)) return false;' '  void after;'
run_mutant J1 "R3 a zero-width non-joiner or joiner is refused unless it stands between two characters that aren't ASCII and may be joined: case a joiner between Latin letters"

mutate "${VALUES}" '  return test(LETTER, after) || test(MARK, after) || test(DIGIT, after) || test(EMOJI, after);' '  return test(LETTER, after) || test(DIGIT, after) || test(EMOJI, after);'
run_mutant J2 "R3 joiners inside words and emoji sequences are accepted: case Bengali ra with ya-phala"

mutate "${VALUES}" '      if (index === 0 || index === characters.length - 1 || codeOf(characters[index + 1]) === SPACE) return SPACE_RULE;' '      if (codeOf(characters[index + 1]) === SPACE) return SPACE_RULE;'
run_mutant SP1 "R3 a name with a space at the start or the end, or two spaces in a row, is refused: case a space at the start"

mutate "${VALUES}" '      if (index === 0 || index === characters.length - 1 || codeOf(characters[index + 1]) === SPACE) return SPACE_RULE;' '      if (index === 0 || index === characters.length - 1) return SPACE_RULE;'
run_mutant SP2 "R3 a name with a space at the start or the end, or two spaces in a row, is refused: case two spaces in a row"

# Every other retry fails the retry trace on every run (TRACE). A slow retry also slows T-1.1's 20 races of 100
# contended writes to many minutes, so these run the race once.
TRACE="T-1.2 retry trace \(withFileLock\): a fresh holder makes the waiter sleep exactly 5 ms between tries .*: sleep [0-9]+ of [0-9]+ was"
mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(300);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant L11 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(900);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant L12 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(150);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant L15 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(225);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant L16 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(now() > deadline - 4500 ? 700 : LOCK_RETRY_MS);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant L13 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(Math.min(1000, LOCK_RETRY_MS * 2 ** Math.floor((now() - (deadline - LOCK_WAIT_MS)) / 100)));'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant L14 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(now() > deadline - 4000 ? 700 : LOCK_RETRY_MS);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant X1 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(now() > deadline - 4000 ? Math.max(LOCK_RETRY_MS, deadline - now()) : LOCK_RETRY_MS);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant X2 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(100);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant R100 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(80);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant R80 "${TRACE}"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(LOCK_RETRY_MS + Math.floor(Math.random() * 7) - 3);'
run_mutant JIT "${TRACE}"

# The clock is test-only: wired from the environment, or passed by a production caller.
mutate "${FILE_LOCK}" '  const now = clock?.now ?? Date.now;' '  const now = clock?.now ?? (process.env.MINDSTONE_LOCK_CLOCK_SKEW_MS ? () => Date.now() + Number(process.env.MINDSTONE_LOCK_CLOCK_SKEW_MS) : Date.now);'
run_mutant MC1 "T-1.2 the lock's clock and sleep are test-only: no built call passes them, and the lock reads no setting: packages/mindstone-core/dist/config/file-lock.js holds process.env"

mutate "${LOCAL_MODELS}" '    return withModelsFileLock(agentDir, body);' '    return withModelsFileLock(agentDir, body, { sleep: () => undefined });'
run_mutant MC2 "T-1.2 the lock's clock and sleep are test-only: no built call passes them, and the lock reads no setting: packages/mindstone-core/dist/provider/local-models.js passes withModelsFileLock a clock"

# The real-clock wiring: a sleep that does nothing (the waiter spins), and a timeout that never fires.
mutate "${FILE_LOCK}" '  const sleep = clock?.sleep ?? sleepSync;' '  const sleep = clock?.sleep ?? ((ms: number) => void ms);'
run_mutant RC1 "T-1.2 real clock: a lock that can't be had times out .*: the wait used [0-9]+ ms of CPU"

mutate "${FILE_LOCK}" '      if (now() > deadline) throw new FileLockTimeoutError(what);' '      if (now() < 0) throw new FileLockTimeoutError(what);'
run_mutant RC2 "T-1.2 real clock: a lock that can't be had times out .*: the wait hadn't ended after"

# The production sleep too long: 500 ms or 100 ms a try, or an extra real sleep beside the injected one. The
# real-clock check counts the tries (only its `now` is passed), so each fails there.
mutate "${FILE_LOCK}" '  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);' '  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms * 100);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant SL100 "T-1.2 real clock: a lock that can't be had times out .*: the waiter tried only [0-9]+ times"

mutate "${FILE_LOCK}" '  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);' '  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms * 20);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant SL20 "T-1.2 real clock: a lock that can't be had times out .*: the waiter tried only [0-9]+ times"

mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleep(LOCK_RETRY_MS);
      sleepSync(LOCK_RETRY_MS * 20);'
MUTANT_ENV="MODELS_LOCK_RACE_RUNS=1" run_mutant SLX "T-1.2 real clock: a lock that can't be had times out .*: the waiter tried only [0-9]+ times"

# The retry's call site bypasses the injected sleep: the fake clock never moves; the trace stops it by name.
mutate "${FILE_LOCK}" '      sleep(LOCK_RETRY_MS);' '      sleepSync(LOCK_RETRY_MS);'
run_mutant BYP "T-1.2 retry trace \(withFileLock\): a fresh holder .*: the wait ended with Error: the wait read the clock [0-9]+ times without ending"

# The busy-wait child crashes at its start: the check says it crashed, not that the wait never ended.
mutate "${CHECKS}" '  mkdirSync(join(agentDir, "models.json.lock"), { recursive: true });
  let clockReads = 0;' '  throw new Error("the busy-wait child crashes on purpose");'
run_mutant BW1 "T-1.2 real clock: a lock that can't be had times out .*: the busy-wait child exited with code 1 before answering" checks

# The gateway blocks 800 ms just after answering the first write after an idle second.
mutate "${GATEWAY_INDEX}" '      sendJson(res, 200, { ok: true, providerId, removed: removed.removed });' '      sendJson(res, 200, { ok: true, providerId, removed: removed.removed });
      const idleFor = Date.now() - ((globalThis as { lastAdminWriteAt?: number }).lastAdminWriteAt ?? 0);
      (globalThis as { lastAdminWriteAt?: number }).lastAdminWriteAt = Date.now();
      if (idleFor > 1000) setImmediate(() => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 800));'
run_mutant X3 "T-1.2 gateway: with no lock held, an admin write after an idle spell .*: /health was held a median of"

# A name of only spaces answered with the length rule again.
mutate "${VALUES}" '    if (length < 1 || length > CONSOLE_MODEL_NAME_MAX) return' '    if (length < 1 || length > CONSOLE_MODEL_NAME_MAX || name.trim() === "") return'
run_mutant WS1 "R3 a name of only spaces .*: case only a tab: answered"

mutate "${GATEWAY_INDEX}" '      const removed = removeIsolatedProvider(agentDir, providerId);' '      const idleFor = Date.now() - ((globalThis as { lastAdminWriteAt?: number }).lastAdminWriteAt ?? 0);
      if (idleFor > 1000) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 800);
      (globalThis as { lastAdminWriteAt?: number }).lastAdminWriteAt = Date.now();
      const removed = removeIsolatedProvider(agentDir, providerId);'
run_mutant L17 "T-1.2 gateway: with no lock held, an admin write after an idle spell .*: /health was held a median of"

if anchors_only; then anchors_finish models-json-lock "exactly once"; fi
[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== models.json lock mutation check passed: ${killed} of ${TOTAL} mutants killed =="
