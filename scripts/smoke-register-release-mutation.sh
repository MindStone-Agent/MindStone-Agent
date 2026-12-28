#!/usr/bin/env bash
# Mutation check for smoke:register-release (#704): each mutant below removes one part of a provider registration's
# release, and the smoke must fail on it with the named check given beside it. A mutant that doesn't build is an error
# here, never a kill. Run it alone: it rewrites source files for a moment and puts every one back (checked by
# checksum) when it ends, however it ends.
#   RL1  the release does nothing (both routes)                                                  E1 released
#   RL2  the enterprise route counts itself complete once auth.json is written, so a models.json
#        that can't be written is never released (a late path skipped)                          E9 released
#   RL3  the enterprise route binds under the lock without refreshing the stamp it holds, so its
#        release matches nothing                                                                 E7 released
#   RL4  a binding that was there before the registration is counted as its own, and released   E12 kept
#   RL5  the enterprise route never counts itself complete, so a success is released             E11 kept
#   RL6  the local provider route binds under the lock without refreshing the stamp it holds      P1 released
#   RL7  the local provider route never counts itself complete                                   P3 kept
#   RL8  the bind under the lock takes the new stamp even when another registration relied on
#        the binding since, so a late failure releases a binding a completed one uses            E13 kept
# Not rows:
# - That the release runs in the same hold of the lock as the refusal, before any other admin write. Removing the
#   inner finally (in the lock section) isn't killed: the outer finally still releases, in a second hold of the lock,
#   after any admin write already queued on it. The smoke checks that the release runs under the lock, not that
#   ordering.
# - The outer finally's release, which runs only when something throws before the lock section (the listing, the
#   Ollama checks). Those turn their errors into answers, so nothing a request can do makes them throw; removing it
#   passes the smoke.
# MUTANT_ONLY="RL1 RL2" runs just those (exact ids; an id that matches no mutant is an error), and SKIP_UNMUTATED=1
# skips the unmutated run.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-register-release-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

GATEWAY_INDEX="packages/mindstone-gateway/src/index.ts"
SMOKE="scripts/smoke-register-release.sh"
FILES=("${GATEWAY_INDEX}" "${SMOKE}")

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

echo "== Register release mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-register-release.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="RL1 RL2 RL3 RL4 RL5 RL6 RL7 RL8"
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
  bash -n "${SMOKE}" || { echo "ERROR ${id}: the smoke does not parse" >&2; exit 1; }
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 ./scripts/smoke-register-release.sh 2>&1)" || status=$?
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

mutate "${GATEWAY_INDEX}" '      released = true;
      unbindRegistration(dataDir, bound, address);' '      released = true;
      void unbindRegistration;'
run_mutant RL1 "E1 released"

mutate "${GATEWAY_INDEX}" '            refuse(409, { error: "the isolated auth.json can'"'"'t be written; fix it on the gateway host" }, { reason: "auth_json_unwritable", provider: info.providerId });
            return;
          }' '            refuse(409, { error: "the isolated auth.json can'"'"'t be written; fix it on the gateway host" }, { reason: "auth_json_unwritable", provider: info.providerId });
            return;
          }
          release.complete();'
run_mutant RL2 "E9 released"

mutate "${GATEWAY_INDEX}" '            const bindRefusal = bindHeldForRegistration(paths.dataDir, boundHere, name, { kind: "provider", id: info.providerId }, enterpriseAddress);' '            const bindRefusal = bindForRegistration(paths.dataDir, name, { kind: "provider", id: info.providerId }, enterpriseAddress);'
run_mutant RL3 "E7 released"

mutate "${GATEWAY_INDEX}" '      if (!before.get(name)?.address && boundAt) bound.push({ name, boundAt });' '      if (boundAt) bound.push({ name, boundAt });'
run_mutant RL4 "E12 kept"

mutate "${GATEWAY_INDEX}" '          release.complete();
          invalidateEnterpriseOrigins();' '          invalidateEnterpriseOrigins();'
run_mutant RL5 "E11 kept"

mutate "${GATEWAY_INDEX}" '          const bindRefusal = parsed.secret ? bindHeldForRegistration(paths.dataDir, boundHere, parsed.secret, { kind: "provider", id: preset.providerId }, parsed.baseUrl) : undefined;' '          const bindRefusal = parsed.secret ? bindForRegistration(paths.dataDir, parsed.secret, { kind: "provider", id: preset.providerId }, parsed.baseUrl) : undefined;'
run_mutant RL6 "P1 released"

mutate "${GATEWAY_INDEX}" '          release.complete();
          appendAdminAudit(paths.dataDir, { userId, action: "provider_registered", provider: preset.providerId' '          appendAdminAudit(paths.dataDir, { userId, action: "provider_registered", provider: preset.providerId'
run_mutant RL7 "P3 kept"

mutate "${GATEWAY_INDEX}" '  if (before?.address && before.boundAt !== held.boundAt) {
    held.boundAt = "";
    return undefined;
  }
' ''
run_mutant RL8 "E13 kept"

if anchors_only; then anchors_finish register-release "exactly once"; fi
[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== Register release mutation check passed: ${killed} of ${TOTAL} mutants killed =="
