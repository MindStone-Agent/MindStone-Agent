#!/usr/bin/env bash
# Godot in the sandbox image through the installer (#443, #449, #656), on a Linux host with a native Docker engine: the
# real installer from STACK_SOURCE (default this checkout), real images, a whole stack, as smoke-project-folder-stack.sh.
# Not for a laptop: it builds and starts a whole stack, twice from a copy for the tamper leg.
#   (N1) a fresh install without the flag: the stack starts, .env has no Godot, `godot --version` in the sandbox is
#        "command not found", and the doctor says the sandbox image has no Godot
#   (N2) --with-godot: .env holds 4.8, `godot --version` in the sandbox prints 4.8.stable.official.*, the doctor and the
#        installer's summary say so
#   (N3) a bare re-run keeps it: the installer says it comes from .env, and the sandbox still has Godot 4.8
#   (N4) --without-godot: .env has none, `godot --version` is "command not found" again, the doctor says none
#   (N5) a copy of the checkout with one digit of this architecture's pin changed: --with-godot fails at the sandbox's
#        build, naming both hashes, and the error line names Godot 4.8 and the way back; the stack is left as it was
#   (N6) once the smoke has taken its stack down, nothing with its Compose project's label or name is left: containers,
#        volumes, networks, images
#   (N7) a `godot` planted in the running sandbox's ~/.local/bin, which a PATH lookup there runs: without Godot in the
#        image the doctor still says no Godot, and with it the doctor reports the image's 4.8, not the planted 9.9
# GODOT_STACK_LEGS picks the legs ("without with rerun off spoof tamper", the default, in that order, on one install
# folder); a leg run alone installs what it needs first. GODOT_STACK_PROJECT names the Compose project (default
# msagodot<pid>): Compose labels every container, volume, network and image it makes with it (com.docker.compose.project),
# the smoke removes its images by that label, and a project that already has containers or volumes is refused at start. Needs: a native Docker engine, a route to github.com (Godot's download, and the Console's
# clone unless SMOKE_CONSOLE_SOURCE names a checkout). The sandbox runs only inside Compose here, never on the host.
# Ports: base+176 and base+177. Exit 0: passed. Anything else: a check failed, or a requirement is missing (never a skip).
# shellcheck disable=SC2016
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STACK_SOURCE="${STACK_SOURCE:-${ROOT}}"
LEGS="${GODOT_STACK_LEGS:-without with rerun off spoof tamper}"
NAME="${GODOT_STACK_PROJECT:-msagodot$$}"
FAILED=0
completed=""
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1"
  FAILED=$((FAILED + 1))
}
need() { echo "FAIL: (N0) $1" >&2; exit 1; }
leg() { [[ " ${LEGS} " == *" $1 "* ]]; }
[[ "$(uname -s)" == Linux ]] || need "this runs on a Linux host with a native Docker engine"
docker info >/dev/null 2>&1 || need "docker info failed"
[[ "${NAME}" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || need "GODOT_STACK_PROJECT must be a Compose project name: ${NAME}"
# The smoke takes its project down at the end (down --volumes, its images): a project that already has containers or
# volumes is someone else's, and is refused before anything is made or touched.
if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=${NAME}")$(docker volume ls -q --filter "label=com.docker.compose.project=${NAME}")" ]]; then
  need "Compose project ${NAME} already has containers or volumes; give GODOT_STACK_PROJECT a name of its own"
fi
case "$(uname -m)" in x86_64 | amd64) ARCH=x86_64 ;; aarch64 | arm64) ARCH=arm64 ;; *) need "no Godot pin for $(uname -m)" ;; esac
PIN_NAME="Godot_v4.8-stable_linux.${ARCH}.zip"

BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
CPORT=$((BASE + 176)); GPORT=$((BASE + 177))
WORK="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-godot-stack.XXXXXX")" && pwd -P)"
INSTALL="${WORK}/install"; mkdir -p "${INSTALL}"
teardown() {
  (cd "${INSTALL}" && docker compose -p "${NAME}" --profile ollama down --volumes --remove-orphans >/dev/null 2>&1) || true
  # Its images by the Compose project's label (Compose labels the images it builds), not by a name prefix another
  # project could share. No image left is not a failure, here or in the EXIT trap.
  docker image ls -q --filter "label=com.docker.compose.project=${NAME}" | sort -u | while IFS= read -r image; do docker image rm -f "${image}" >/dev/null 2>&1 || true; done
}
cleanup() {
  local status=$?
  teardown || true
  chmod -R u+rwx "${WORK}" 2>/dev/null || true
  rm -rf "${WORK}" || { echo "ERROR: ${WORK} could not be removed" >&2; status=1; }
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
echo "== Godot stack smoke (project ${NAME}, ${ARCH}, legs: ${LEGS}) =="

console_args=(--console-ref "${SMOKE_CONSOLE_REF:-main}")
[[ -z "${SMOKE_CONSOLE_SOURCE:-}" ]] || console_args=(--console-source "${SMOKE_CONSOLE_SOURCE}")
install() { # install SOURCE ARGS...: the real installer from SOURCE; sets out and rc
  local source="$1"; shift
  rc=0
  out="$(env -u MINDSTONE_GODOT_VERSION -u MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT="${NAME}" bash "${source}/install-stack.sh" --dir "${INSTALL}" --source "${source}" "${console_args[@]}" --without-updater --admin-email smoke@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" "$@" </dev/null 2>&1)" || rc=$?
  printf '%s\n' "${out}" >"${WORK}/install-$(date +%s).log"
}
dc() { (cd "${INSTALL}" && docker compose --project-directory "${INSTALL}" -f "${INSTALL}/compose.yml" "$@"); }
value() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print }' "${INSTALL}/.env"; }
keys() { grep -c "^$1=" "${INSTALL}/.env" 2>/dev/null || true; }
wait_sandbox() { for _ in $(seq 1 60); do dc exec -T sandbox true >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
# godot_in_sandbox: `godot --version` as the godot skill runs it, in the running sandbox (a docker exec process, which the
# sandbox's reaper keeps, #848 rule 4): its output, then "[exit N]".
godot_in_sandbox() { local o r=0; o="$(dc exec -T sandbox bash -c 'godot --version' 2>&1)" || r=$?; printf '%s\n[exit %s]' "${o}" "${r}"; }
doctor_godot() { dc exec -T gateway ./scripts/mindstone doctor 2>&1 | grep -E -A1 "sandbox\.godot" || true; }
STORED="Godot in the sandbox: 4.8 (MINDSTONE_GODOT_VERSION in ${INSTALL}/.env, from an earlier run; --without-godot removes it)"

if leg without; then
  echo "== (N1) a fresh install without the flag =="
  install "${STACK_SOURCE}"
  check "(N1) the installer finishes" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
  check "(N1) .env has no Godot" '[[ "$(keys MINDSTONE_GODOT_VERSION)" == 0 ]]'
  wait_sandbox || true
  g="$(godot_in_sandbox)"
  check "(N1) godot --version in the sandbox: command not found ($(tail -n 2 <<<"${g}" | tr '\n' ' '))" '[[ "${g}" == *"godot: command not found"*"[exit 127]" ]]'
  d="$(doctor_godot)"
  check "(N1) the doctor says the sandbox image has no Godot" '[[ "${d}" == *"[info] sandbox.godot: No Godot in the sandbox image (install-stack.sh --with-godot adds it)"* ]]'
fi

if leg with; then
  echo "== (N2) --with-godot =="
  install "${STACK_SOURCE}" --with-godot
  check "(N2) the installer finishes" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
  check "(N2) .env holds MINDSTONE_GODOT_VERSION=4.8" '[[ "$(value MINDSTONE_GODOT_VERSION)" == 4.8 ]]'
  check "(N2) the summary says Godot 4.8, from --with-godot" '[[ "${out##*MindStone is running.}" == *"Godot in the sandbox: 4.8 (--with-godot)"* ]]'
  wait_sandbox || true
  g="$(godot_in_sandbox)"
  check "(N2) godot --version in the sandbox is the pinned build ($(grep -m1 -E '^[0-9]' <<<"${g}" || head -n 1 <<<"${g}"))" '[[ "${g}" == *"4.8.stable.official."*"[exit 0]" ]]'
  d="$(doctor_godot)"
  check "(N2) the doctor reports it" '[[ "${d}" == *"[info] sandbox.godot: Godot in the sandbox: 4.8.stable.official."* ]]'
fi

if leg rerun; then
  echo "== (N3) a bare re-run =="
  [[ "$(value MINDSTONE_GODOT_VERSION 2>/dev/null)" == 4.8 ]] || install "${STACK_SOURCE}" --with-godot
  install "${STACK_SOURCE}"
  check "(N3) a bare re-run keeps 4.8 and says it comes from .env" '[[ "${rc}" == 0 && "$(value MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"${STORED}"* ]]'
  wait_sandbox || true
  g="$(godot_in_sandbox)"
  check "(N3) the sandbox still has Godot 4.8" '[[ "${g}" == *"4.8.stable.official."*"[exit 0]" ]]'
fi

if leg off; then
  echo "== (N4) --without-godot =="
  install "${STACK_SOURCE}" --without-godot
  check "(N4) the installer finishes, and .env has no Godot" '[[ "${rc}" == 0 && "$(keys MINDSTONE_GODOT_VERSION)" == 0 && "${out}" != *"Godot in the sandbox"* ]]'
  wait_sandbox || true
  g="$(godot_in_sandbox)"
  check "(N4) godot --version in the sandbox: command not found again" '[[ "${g}" == *"godot: command not found"*"[exit 127]" ]]'
  d="$(doctor_godot)"
  check "(N4) the doctor says the sandbox image has no Godot" '[[ "${d}" == *"[info] sandbox.godot: No Godot in the sandbox image"* ]]'
fi

# plant_godot: a `godot` the agent could write, ~/.local/bin/godot printing 9.9.stable.fake, in the running sandbox's home
# (the exec server puts ~/.local/bin first on a command's PATH). Prints what a PATH lookup there now runs.
plant_godot() {
  dc exec -T sandbox bash -c 'mkdir -p ~/.local/bin && printf "#!/bin/sh\necho 9.9.stable.fake\n" > ~/.local/bin/godot && chmod +x ~/.local/bin/godot && PATH="$HOME/.local/bin:$PATH" godot --version' 2>&1 || true
}
if leg spoof; then
  echo "== (N7) a godot planted on the agent's PATH isn't what the doctor reports =="
  [[ -f "${INSTALL}/.env" && "$(keys MINDSTONE_GODOT_VERSION)" == 0 ]] || install "${STACK_SOURCE}" --without-godot
  wait_sandbox || true
  p="$(plant_godot)"
  check "(N7) without Godot in the image: a planted ~/.local/bin/godot is what a PATH lookup in the sandbox runs (${p})" '[[ "${p}" == "9.9.stable.fake" ]]'
  d="$(doctor_godot)"
  check "(N7) and the doctor still says the sandbox image has no Godot, not 9.9" '[[ "${d}" == *"[info] sandbox.godot: No Godot in the sandbox image"* && "${d}" != *"9.9"* ]]'
  install "${STACK_SOURCE}" --with-godot
  wait_sandbox || true
  p="$(plant_godot)"
  check "(N7) with Godot in the image: the planted godot is what a PATH lookup runs again (${p})" '[[ "${p}" == "9.9.stable.fake" ]]'
  d="$(doctor_godot)"
  check "(N7) and the doctor reports the image's 4.8, not 9.9" '[[ "${d}" == *"[info] sandbox.godot: Godot in the sandbox: 4.8.stable.official."* && "${d}" != *"9.9"* ]]'
fi

if leg tamper; then
  echo "== (N5) a changed pin in a copy of the checkout =="
  [[ -f "${INSTALL}/.env" ]] || install "${STACK_SOURCE}"
  COPY="${WORK}/tampered"; mkdir -p "${COPY}"
  # The checkout's files as they are (uncommitted changes included), without what a build makes or git keeps.
  (cd "${STACK_SOURCE}" && tar -cf - --exclude=node_modules --exclude='./packages/*/dist' --exclude=./.git .) | (cd "${COPY}" && tar -xf -)
  pinned="$(awk -v n="${PIN_NAME}" '$2 == n { print $1 }' "${COPY}/sandbox/godot-sha512.txt")"
  last="${pinned: -1}"; [[ "${last}" == 0 ]] && swap=1 || swap=0
  changed="${pinned:0:127}${swap}"
  awk -v n="${PIN_NAME}" -v h="${changed}" '$2 == n { print h "  " n; next } { print }' "${COPY}/sandbox/godot-sha512.txt" >"${COPY}/pins.new" && mv "${COPY}/pins.new" "${COPY}/sandbox/godot-sha512.txt"
  env_before="$(sha256sum "${INSTALL}/.env" | cut -d' ' -f1)"
  install "${COPY}" --with-godot
  check "(N5) the install fails at the sandbox's build" '[[ "${rc}" != 0 && "${out}" == *"docker compose build failed (see above). Run this again."* ]]'
  check "(N5) the build names both hashes: the changed pin and the download's" '[[ "${pinned}" =~ ^[0-9a-f]{128}$ && "${out}" == *"SHA-512 mismatch for ${PIN_NAME}: pinned ${changed}, downloaded ${pinned}"* ]]'
  check "(N5) the error line names Godot 4.8 and the way back" '[[ "${out}" == *"The sandbox image was being built with Godot 4.8"*"If Godot'"'"'s download or its checksum failed, run the installer again with"* ]]'
  check "(N5) .env is as it was before the run" '[[ "$(sha256sum "${INSTALL}/.env" | cut -d" " -f1)" == "${env_before}" ]]'
fi

echo "== (N6) the smoke's own teardown leaves nothing of its project =="
teardown
left_c="$(docker ps -a -q --filter "label=com.docker.compose.project=${NAME}" | wc -l | tr -d ' ')"
left_v="$(docker volume ls -q --filter "label=com.docker.compose.project=${NAME}" | wc -l | tr -d ' ')"
left_n="$(docker network ls -q --filter "label=com.docker.compose.project=${NAME}" | wc -l | tr -d ' ')"
left_i="$(( $(docker image ls -q --filter "label=com.docker.compose.project=${NAME}" | wc -l) + $(docker image ls --format '{{.Repository}}' | grep -c "^${NAME}-" || true) ))"
check "(N6) no container, volume, network or image of project ${NAME} is left (${left_c} ${left_v} ${left_n} ${left_i})" '[[ "${left_c}${left_v}${left_n}${left_i}" == 0000 ]]'

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
echo "Godot stack smoke passed."
completed=1
