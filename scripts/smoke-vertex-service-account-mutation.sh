#!/usr/bin/env bash
# Mutation check for smoke:vertex-service-account (#717): each mutant below brings back one part of the defect, and
# the smoke must fail on it with the named check given beside it. A mutant that doesn't build is an error here, never
# a kill. Run it alone: it rewrites source files for a moment and puts every one back (checked by checksum) when it
# ends, however it ends.
#   VX1  the rule takes models.json's apiKey before auth.json's key again, so a service account provider's marker
#        reads as an express-mode key and the rule expects Google's global host                    V2 turn
#   VX2  the rule takes only models.json's apiKey (auth.json's key never read)                         V2 turn
#   VX3  the rule never reads a key, so an API key registration looks like a service account one and,
#        with a location set, the rule expects the location's host, not the global one it is bound to  V5 agrees
#   VX4  the gateway doesn't move the bindings 0.3.14-beta's upgrade step left at Google's global host,
#        so an upgraded install's service account turns are refused                                     V7 turn
#   VX5  the move takes a binding whoever made it (both "upgrade" checks dropped)                      V9 registration
#   VX6  the move doesn't check the old key order gave the global host                                 V10 old order
#   VX7  the move takes any address the provider sends to, not only one regional Vertex host           V11 host
#   VX8  the regional host check loses its end anchor, so a host that only starts like Vertex passes  V11 host
#   VX9  the move doesn't check the secret is the provider's own, so another owner's binding moves    V12 other owner
#   VX10 the move checks neither that the provider sends to one address nor the old order's address  V13 two addresses
#        (dropping the one-address check alone is an equivalent mutant while the old order's check stands: a
#        provider whose old order gives only the global host sends to one address in Pi's order, or puts the
#        global host first, which the regional host check refuses. The check is kept as defense in depth, and
#        VX10 covers the pair)
# MUTANT_ONLY="VX1" runs just those (exact ids; an id that matches no mutant is an error), and SKIP_UNMUTATED=1 skips
# the unmutated run.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-vertex-sa-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

OWNERS="packages/mindstone-core/src/security/secret-owners.ts"
GATEWAY="packages/mindstone-gateway/src/index.ts"
SMOKE="scripts/smoke-vertex-service-account.sh"
FILES=("${OWNERS}" "${GATEWAY}" "${SMOKE}")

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

echo "== Vertex service account mutation check =="
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only && [[ "${SKIP_UNMUTATED:-}" != "1" ]]; then
  echo "-- unmutated: the smoke passes"
  SKIP_BUILD=1 ./scripts/smoke-vertex-service-account.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }
fi

ALL_IDS="VX1 VX2 VX3 VX4 VX5 VX6 VX7 VX8 VX9 VX10"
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
  out="$(SKIP_BUILD=1 ./scripts/smoke-vertex-service-account.sh 2>&1)" || status=$?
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

mutate "${OWNERS}" ' : credential ? credential.key : provider?.apiKey;' ' : (provider?.apiKey ?? credential?.key);'
run_mutant VX1 "V2 turn"

mutate "${OWNERS}" ' : credential ? credential.key : provider?.apiKey;' ' : provider?.apiKey;'
run_mutant VX2 "V2 turn"

mutate "${OWNERS}" ' : credential ? credential.key : provider?.apiKey;' ' : undefined;'
run_mutant VX3 "V5 agrees"

mutate "${GATEWAY}" '      const moved = await withAdminWriteLock(() => rebindVertexUpgradeBindings({ dataDir: paths.dataDir, agentDirs: [agentDir], skip: hostCredentialFiles(loaded.config, configPath) }));' '      const moved: Array<{ name: string; from: string; to: string }> = [];'
run_mutant VX4 "V7 turn"

mutate "${OWNERS}" 'filter(([, record]) => record.boundBy === "upgrade" && record.address === VERTEX_GLOBAL_ADDRESS);' 'filter(([, record]) => record.address === VERTEX_GLOBAL_ADDRESS);'
mutate "${OWNERS}" 'if (!record || record.boundBy !== "upgrade" || record.address !== VERTEX_GLOBAL_ADDRESS) return;' 'if (!record || record.address !== VERTEX_GLOBAL_ADDRESS) return;'
run_mutant VX5 "V9 registration"

mutate "${OWNERS}" 'if (legacy.length !== 1 || legacy[0] !== VERTEX_GLOBAL_ADDRESS || current.length' 'if (current.length'
run_mutant VX6 "V10 old order"

mutate "${OWNERS}" '|| current.length !== 1 || !VERTEX_REGIONAL_ADDRESS.test(current[0]!)) continue;' '|| current.length < 1) continue;'
run_mutant VX7 "V11 host"

mutate "${OWNERS}" 'aiplatform\.(?:us|eu)\.rep\.googleapis\.com):443$/;' 'aiplatform\.(?:us|eu)\.rep\.googleapis\.com)/;'
run_mutant VX8 "V11 host"

mutate "${OWNERS}" 'candidates.some(([candidate]) => candidate === name) && sameSecretOwner(storedSecretOwner(options.dataDir, name, ownersOf(read.records)), user));' 'candidates.some(([candidate]) => candidate === name));'
run_mutant VX9 "V12 other owner"

mutate "${OWNERS}" 'if (legacy.length !== 1 || legacy[0] !== VERTEX_GLOBAL_ADDRESS || current.length !== 1 || !VERTEX_REGIONAL_ADDRESS.test(current[0]!)) continue;' 'if (!VERTEX_REGIONAL_ADDRESS.test(current[0]!)) continue;'
run_mutant VX10 "V13 two addresses"

if anchors_only; then anchors_finish vertex-service-account "exactly once"; fi
[[ "${TOTAL}" -gt 0 && "${killed}" == "${TOTAL}" ]] || { echo "ERROR: ${killed} of ${TOTAL} mutants ran" >&2; exit 1; }
echo "== Vertex service account mutation check passed: ${killed} of ${TOTAL} mutants killed =="
