#!/usr/bin/env bash
# Mutation check for scripts/smoke-project-folder-stack.sh (#613), on the same Linux host with a native engine: each
# mutant is a copy of this checkout with one part of the boundary broken, built and installed as the stack smoke does
# (STACK_SOURCE), and the stack smoke must fail the check named for it.
#   SM1 the exec server's confinement removed           -> (S5) the paths the confinement must refuse are written
#   SM2 realpath replaced by a plain normalize           -> (S5) a link out of the project (out/x) is followed
#   SM3 the read-only .git bind taken out of the overlay, and the exec server's mount check off (else it refuses
#       every command, and the write is never tried)   -> (S4) a command's write to .git lands
#   SM4 the sandbox's ids ignored (always 1000:1000)      -> (S5) the agent's file isn't the folder owner's
#   SM5 skills' files written owner-only (600) where the gateway writes them, not readable by everyone (644)
#                                                       -> (S10) the sandbox, as the folder's owner, can't read them
# Refuses to run unless the stack smoke passes whole on this checkout first. ONLY=<regex of ids> runs just those; a run
# of none fails. Each mutant builds the stack's images again: expect several minutes each.
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): builds nothing and runs no smoke; each mutant's texts are
# checked against this checkout's files, exactly once each, in order (scripts/lib/mutation-anchors.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
if anchors_only; then T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-project-stack-mutation.XXXXXX")"
else T="$(mktemp -d "${HOME}/mindstone-project-stack-mutation.XXXXXX")"; fi
completed=""
cleanup() { local status=$?; rm -rf "${T}"; if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the stack mutation check stopped before its end" >&2; status=1; fi; exit "${status}"; }
if anchors_only; then trap 'rm -rf "${T}"' EXIT; else trap cleanup EXIT; fi
rc=0
anchors_only || base_out="$(bash scripts/smoke-project-folder-stack.sh </dev/null 2>&1)" || rc=$?
if ! anchors_only && [[ "${rc}" != 0 || "${base_out}" != *"Project folder stack smoke passed."* ]]; then
  printf '%s\n' "${base_out}" | tail -n 8 >&2
  echo "REFUSED: the stack smoke does not pass whole on this checkout (exit ${rc}), so a killed mutant would prove nothing." >&2
  exit 1
fi
anchors_only || echo "base: the stack smoke passes whole on this checkout"
cat >"${T}/mutate.py" <<'PY'
import sys
path, *pairs = sys.argv[1:]
s = open(path).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    if s.count(old) != 1:
        sys.exit("mutant text must occur exactly once (found %d): %s" % (s.count(old), old[:120]))
    s = s.replace(old, new, 1)
open(path, "w").write(s)
PY
killed=0; total=0
mutant() { # mutant ID TAG FILE OLD NEW [FILE OLD NEW...]
  local id="$1" tag="$2" src="${T}/src-$1" out mrc=0 file; shift 2
  [[ -z "${ONLY:-}" || "${id}" =~ ^(${ONLY})$ ]] || return 0
  total=$((total + 1))
  mkdir -p "${src}"
  # This checkout's files as they are (uncommitted changes included), without git's own folder or dependencies.
  tar -C "${ROOT}" --exclude=./.git --exclude=./node_modules --exclude='./packages/*/node_modules' --exclude=./vendor/pi/node_modules -cf - . | tar -C "${src}" -xf -
  while [[ $# -gt 0 ]]; do
    file="$1"
    python3 "${T}/mutate.py" "${src}/${file}" "$2" "$3"
    case "${file}" in *.mjs) node --check "${src}/${file}" ;; *.sh) bash -n "${src}/${file}" ;; esac || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
    shift 3
  done
  out="$(STACK_SOURCE="${src}" bash scripts/smoke-project-folder-stack.sh </dev/null 2>&1)" || mrc=$?
  rm -rf "${src}"
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${id}" >&2; exit 1; fi
  if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 5 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end" >&2; exit 1; fi
  grep -qF -- "FAIL: ${tag}" <<<"${out}" || { echo "WRONG KILL: ${id} should fail '${tag}'; it failed: $(grep -m1 '^FAIL' <<<"${out}")" >&2; exit 1; }
  echo "killed: ${id}  by  $(grep -m1 -F -- "FAIL: ${tag}" <<<"${out}" | cut -c1-140)"
  killed=$((killed + 1))
}
if anchors_only; then
  # Each mutant's FILE OLD NEW triples, in order, on this checkout's files (its real run copies them).
  mutant() { local id="$1"; [[ -z "${ONLY:-}" || "${id}" =~ ^(${ONLY})$ ]] || return 0; shift 2; while (( $# >= 3 )); do anchors_edit "$1" "$2" "$3"; shift 3; done; anchors_mutant "${id}"; }
fi
mutant SM1 "(S5) /v1/write /workspace/project/../x" sandbox/server.mjs 'async function confineWrite(path) {
  if (!PROJECT_DIR) {' 'async function confineWrite(path) {
  return;
  if (!PROJECT_DIR) {'
mutant SM2 "(S5) /v1/write /workspace/project/out/x" sandbox/server.mjs '    real = await realpath(existing);' '    real = normalize(existing);'
mutant SM3 "(S4) a command's write to .git fails" deploy/docker/compose.project.yml '      - type: bind
        source: ${MINDSTONE_PROJECT_DIR:?no project folder in .env}/.git
        target: /workspace/project/.git
        read_only: true
        bind:
          create_host_path: false
' '' sandbox/server.mjs '  state.mounted = mounts.has(PROJECT_DIR);' '  state.mounted = true; state.roots = [await realpath(PROJECT_DIR), await realpath(SCRATCH_DIR), await realpath(TMP_DIR)]; return state;'
mutant SM4 "(S5) a write lands on the host, owned by" deploy/docker/compose.yml '    user: "${MINDSTONE_SANDBOX_UID:-1000}:${MINDSTONE_SANDBOX_GID:-1000}"' '    user: "1000:1000"'
# The gateway writes every skill file readable by everyone (writeSkillFileEntriesInto, which also writes the copy for
# /skills): that, not the gateway's group, is what lets the sandbox read them as the folder's owner.
mutant SM5 "(S10) /skills can be listed and read" packages/mindstone-core/src/skills/code.ts '    const fd = openSync(target, fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | O_NOFOLLOW, 0o644);' '    const fd = openSync(target, fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | O_NOFOLLOW, 0o600);' packages/mindstone-core/src/skills/code.ts '      fchmodSync(fd, 0o644);' '      fchmodSync(fd, 0o600);'
if anchors_only; then anchors_finish project-folder-stack "exactly once"; fi
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
# Every mutant that ran was killed; without ONLY, every mutant this file defines ran (counted from the file, so the
# check can't fall behind the list).
defined="$(grep -c '^mutant SM' "${BASH_SOURCE[0]}")"
[[ "${killed}" -eq "${total}" ]] || { echo "ERROR: ${killed} of ${total} mutants killed" >&2; exit 1; }
[[ -n "${ONLY:-}" || "${total}" -eq "${defined}" ]] || { echo "ERROR: ${total} of ${defined} mutants ran" >&2; exit 1; }
echo "Project folder stack mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
completed=1
