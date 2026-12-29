#!/usr/bin/env bash
# Mutation check for the cleanup in scripts/smoke-installer-users-agents-docker.sh (#856). Each mutant is a copy of the
# smoke with one guarantee of its cleanup broken, run as SMOKE_ONLY=D3 (D3 alone, with its cleanup checks), and must
# fail on its named D3 check. A kill by any other check is an error, not a kill.
#   Needs what the smoke needs: Docker with Compose, CONSOLE_SOURCE (a MindStone Console checkout that signs) and
#   MINDSTONE_SMOKE_PORT_BASE. Refuses (non-zero) unless the unmutated smoke passes as SMOKE_ONLY=D3 first.
#   The mutated copies are written next to the smoke (scripts/.mutant-ua-docker-*.sh, so the smoke finds this
#   checkout as it does), and removed on exit. MUTANT_FILTER: an extended regex on the mutant's name; one that matches
#   no mutant exits 1.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
# shellcheck source=lib/mutation-anchors.sh
source "${ROOT}/scripts/lib/mutation-anchors.sh"
T="$(cd -P "$(mktemp -d)" && pwd -P)"
SMOKE_REL=scripts/smoke-installer-users-agents-docker.sh
SMOKE="${ROOT}/${SMOKE_REL}"
trap 'status=$?; rm -rf "${T}"; rm -f "${ROOT}"/scripts/.mutant-ua-docker-*.sh; [[ -z "${CURRENT:-}" ]] || sweep "${CURRENT}"; if [[ "${status}" -eq 0 && "${SUITE_REACHED_END:-}" != "1" ]]; then echo "Installer users agents Docker mutation check stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
FILTER="${MUTANT_FILTER:-}"

cat >"${T}/mutate.py" <<'PY'
import sys
src, dst, *pairs = sys.argv[1:]
s = open(src).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    n = s.count(old)
    if n != 1:
        sys.exit("mutant text must occur exactly once, found %d: %s" % (n, old))
    s = s.replace(old, new, 1)
open(dst, "w").write(s)
PY

# sweep PROJECT: what a mutant's run of D3 may have left, by exact names only: the containers, networks and volumes
# labeled with PROJECT, its probe's volume, the decoy network, and its images.
sweep() {
  local project="$1" id label="com.docker.compose.project"
  for id in $(docker ps -aq --filter "label=${label}=${project}"); do docker rm -fv "${id}" >/dev/null 2>&1 || true; done
  for id in $(docker network ls -q --filter "label=${label}=${project}"); do docker network rm "${id}" >/dev/null 2>&1 || true; done
  for id in $(docker volume ls -q --filter "label=${label}=${project}"); do docker volume rm "${id}" >/dev/null 2>&1 || true; done
  docker volume rm "${project}_gateway-runtime" >/dev/null 2>&1 || true
  docker network rm "${project}0_decoy" >/dev/null 2>&1 || true
  for id in $(docker image ls -q --filter "reference=${project}-*" | sort -u); do docker image rm -f "${id}" >/dev/null 2>&1 || true; done
}

PASS=count
matched=0; killed=0; total=0
mutant() { # mutant NAME CHECK OLD NEW [OLD NEW ...]: CHECK is the text of the D3 check that must fail
  local name="$1" want="$2"
  shift 2
  if [[ -n "${FILTER}" ]] && ! grep -qE -- "${FILTER}" <<<"${name}"; then return 0; fi
  if [[ "${PASS}" == anchors ]]; then
    while (( $# >= 2 )); do anchors_edit "${SMOKE_REL}" "$1" "$2"; shift 2; done
    anchors_mutant "${name}"
    return 0
  fi
  if [[ "${PASS}" == count ]]; then matched=$((matched + 1)); return 0; fi
  total=$((total + 1))
  local file="${ROOT}/scripts/.mutant-ua-docker-${name}.sh" out mrc=0
  python3 -I "${T}/mutate.py" "${SMOKE}" "${file}" "$@" || { echo "INVALID: ${name}: the mutant could not be made" >&2; exit 1; }
  cmp -s "${SMOKE}" "${file}" && { echo "INVALID: ${name} changes nothing" >&2; exit 1; }
  bash -n "${file}" || { echo "INVALID: ${name} does not parse (bash -n)" >&2; exit 1; }
  # Run in the background for its PID (perl execs bash, so it is the smoke's $$): D3's project is ua-docker-nokey-PID.
  SMOKE_ONLY=D3 perl -e 'alarm 1800; exec @ARGV' bash "${file}" </dev/null >"${T}/out" 2>&1 &
  local pid=$!
  CURRENT="ua-docker-nokey-${pid}"
  wait "${pid}" || mrc=$?
  out="$(cat "${T}/out")"
  rm -f "${file}"
  # The mutant's cleanup is the broken one, so what it leaves is removed here, by exact names.
  sweep "ua-docker-nokey-${pid}"
  CURRENT=""
  [[ "${mrc}" != 0 ]] || { echo "SURVIVED: ${name}" >&2; exit 1; }
  local fails
  fails="$(grep '^FAIL' <<<"${out}" || true)"
  if [[ "${fails}" != "FAIL D3: ${want}" ]]; then
    echo "WRONG KILL: ${name} (exit ${mrc}) should fail only \"D3: ${want}\"; it failed: ${fails:-nothing named}" >&2
    exit 1
  fi
  echo "killed: ${name}  by  ${fails}"
  killed=$((killed + 1))
}

NONE_LEFT="its cleanup leaves no network, container or volume of its project (the probe's volume too)"
DECOY_STAYS="its cleanup leaves another project's network, whose name starts with this one's"
BY_LABEL=$'  for id in $(project_containers "${project}"); do docker rm -fv "${id}" >/dev/null 2>&1 || true; done\n  for id in $(project_networks "${project}"); do docker network rm "${id}" >/dev/null 2>&1 || true; done\n  for id in $(project_volumes "${project}"); do docker volume rm "${id}" >/dev/null 2>&1 || true; done\n'
NETWORKS_BY_LABEL='project_networks() { docker network ls -q --filter "label=${LABEL}=$1" | sort -u; }'
PROBE_VOLUME=' docker volume ls -q | grep -Fx -- "$1_gateway-runtime" || true;'

all_mutants() {
  # The bug itself: only compose down, which a refused install (no compose.yml) never reaches.
  mutant label-cleanup-dropped "${NONE_LEFT}" "${BY_LABEL}" ''
  # Networks chosen by name (Docker's name filter matches a substring), so another project's are removed too.
  mutant networks-by-name-not-label "${DECOY_STAYS}" "${NETWORKS_BY_LABEL}" 'project_networks() { docker network ls -q --filter "name=$1" | sort -u; }'
  # The probe's unlabeled volume not chosen, so it's left.
  mutant probe-volume-left "${NONE_LEFT}" "${PROBE_VOLUME}" ''
}

if anchors_only; then PASS=anchors; all_mutants; SUITE_REACHED_END=1; anchors_finish installer-users-agents-docker "exactly once"; fi
all_mutants
if [[ "${matched}" == 0 ]]; then echo "MUTANT_FILTER '${FILTER}' matches no mutant: nothing would be checked." >&2; exit 1; fi

rc=0
base_out="$(SMOKE_ONLY=D3 perl -e 'alarm 1800; exec @ARGV' bash "${SMOKE}" </dev/null 2>&1)" || rc=$?
if [[ "${rc}" != 0 || "${base_out}" != *"Installer users agents Docker smoke test passed."* ]]; then
  printf '%s\n' "${base_out}" | tail -n 8 >&2
  echo "REFUSED: the smoke does not pass as SMOKE_ONLY=D3 unmutated (exit ${rc}), so a killed mutant would prove nothing." >&2
  exit 1
fi
echo "base: the smoke passes as SMOKE_ONLY=D3 unmutated"

PASS=run
all_mutants
[[ "${total}" == "${matched}" && "${killed}" == "${total}" && "${total}" -gt 0 ]] || { echo "COUNT MISMATCH: matched ${matched}, ran ${total}, killed ${killed}" >&2; exit 1; }
SUITE_REACHED_END=1
echo "Installer users agents Docker mutation check passed: ${killed} of ${total} mutants killed by their own D3 check."
