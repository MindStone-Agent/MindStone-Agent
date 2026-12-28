#!/usr/bin/env bash
# Mutation check for smoke:gateway-auth-compare: each mutant breaks one part of the comparison and the
# check must fail on it. A mutant that doesn't build is an error, never a kill. The source is put back
# (checked by checksum) when this ends, however it ends.
#   M1 the token compare goes back to ===                     (killed by the structure check)
#   M2 the password compare goes back to ===                  (killed by the structure check)
#   M3 the helper compares the strings with ===                (killed by the structure check)
#   M4 the helper compares with timingSafeEqual but accepts empty values (killed by the behaviour check)
#   M5 the helper skips the type check (non-string reaches the hash) (killed by the behaviour check)
# Timing can't be asserted in a test, so M1-M3 behave the same as the real code on every input; only the
# structure check can kill them, and it is a check of the source, not of the clock.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
FILE="packages/mindstone-core/src/security/gateway-auth.ts"
BACKUP="$(mktemp "${TMPDIR:-/tmp}/mindstone-agent-auth-compare.XXXXXX")"
cp -p "${FILE}" "${BACKUP}"
BEFORE="$(shasum -a 256 "${FILE}")"
restore() { cp "${BACKUP}" "${FILE}"; [[ "$(shasum -a 256 "${FILE}")" == "${BEFORE}" ]] || { echo "ERROR: file not put back" >&2; exit 1; }; npx tsc -b packages/mindstone-core >/dev/null; rm -f "${BACKUP}"; }
if anchors_only; then trap 'rm -f "${BACKUP}"' EXIT; else trap restore EXIT; fi
mutate() {
  FILE="${FILE}" OLD="$1" NEW="$2" python3 - <<'PY'
import os, sys
path, old, new = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"]
text = open(path).read()
if text.count(old) != 1: sys.exit(f"anchor found {text.count(old)} times: {old!r}")
open(path, "w").write(text.replace(old, new))
PY
}
echo "== Gateway auth comparison mutation check =="
anchors_only || ./scripts/smoke-gateway-auth-compare.sh >/dev/null 2>&1 || { echo "the check fails without a mutant" >&2; exit 1; }
anchors_only || echo "-- unmutated: passes"
run_mutant() {
  local name="$1" old="$2" new="$3"
  cp "${BACKUP}" "${FILE}"
  mutate "${old}" "${new}"
  npx tsc -b packages/mindstone-core >/dev/null 2>&1 || { echo "ERROR: ${name} does not build" >&2; exit 1; }
  if ./scripts/smoke-gateway-auth-compare.sh >/dev/null 2>&1; then echo "SURVIVED: ${name}" >&2; exit 1; fi
  echo "-- ${name}: killed"
}
if anchors_only; then run_mutant() { anchors_edit "${FILE}" "$2" "$3"; anchors_mutant "$1"; }; fi
run_mutant M1 "secretsMatch(suppliedToken, requirement.token)" "suppliedToken === requirement.token"
run_mutant M2 "secretsMatch(suppliedPassword, requirement.password)" "suppliedPassword === requirement.password"
run_mutant M3 "const equal = timingSafeEqual(presentedDigest, expectedDigest);" "const equal = presented === expected; void timingSafeEqual;"
run_mutant M4 "return equal && presented.length > 0 && expected.length > 0;" "return equal;"
run_mutant M5 $'secretsMatch(presented: unknown, expected: unknown): boolean {\n  if (typeof presented !== "string" || typeof expected !== "string") return false;' $'secretsMatch(presentedRaw: unknown, expected: unknown): boolean {\n  if (typeof expected !== "string") return false;\n  const presented = String(presentedRaw);'
if anchors_only; then anchors_finish gateway-auth-compare "exactly once"; fi
echo "PASS: every mutant killed"
