#!/usr/bin/env bash
# The skill-files volume on a real Docker engine (#403). Needs Docker with Compose. Builds the gateway and
# sandbox images from a tree (this checkout, or MINDSTONE_VOLUME_SMOKE_CONTEXT), starts the two services of
# deploy/docker/compose.yml with brand-new named volumes, and checks, whichever of the two mounts the new
# skill-files volume last (the gateway, then the sandbox), that:
#   - the gateway becomes healthy (it manages the volume: its marker is there);
#   - the volume's root belongs to uid 1000 (the gateway's user), so the gateway can write it;
#   - the sandbox still mounts it read-only at /skills.
# Docker fills a named volume from a container's image each time one mounts it while it is still empty
# (when the container is created), so until the gateway has written to it, the last image to mount it
# decides who owns it: each image's mount point must belong to uid 1000. The containers are created one
# at a time, in a set order, and then started, so the order is the same on every run. scripts/smoke-sandbox.sh can't see this: it runs the gateway
# on the host and binds a host folder in place of the volume.
#
# With MINDSTONE_VOLUME_SMOKE_UPDATE_FROM=<git ref> (for example v0.3.10-beta), also an update: a stack of
# that ref (whose compose file has no skill-files volume) runs healthy, then the compose file and images are
# replaced by this tree's and `up -d --build --remove-orphans` (what an update runs) must bring the gateway
# back healthy with the new volume.
#
# Every container, volume, network and image it makes is removed on exit. Each check prints "ok:" or
# "FAIL:"; any FAIL exits 1.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONTEXT="${MINDSTONE_VOLUME_SMOKE_CONTEXT:-${PROJECT_ROOT}}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-skill-files-volume.XXXXXX")"
PROJECTS=()
FAILED=0

if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose); elif command -v docker-compose >/dev/null; then COMPOSE=(docker-compose); else echo "FAIL: Docker Compose is needed" >&2; exit 1; fi

reached_end=0
cleanup() {
  local rc=$?
  for project in "${PROJECTS[@]+"${PROJECTS[@]}"}"; do
    (cd "${WORK}/${project}" 2>/dev/null && "${COMPOSE[@]}" -p "${project}" -f compose.yml down -v --remove-orphans --rmi local >/dev/null 2>&1) || true
    for volume in $(docker volume ls -q --filter "label=com.docker.compose.project=${project}"); do docker volume rm "${volume}" >/dev/null 2>&1 || true; done
  done
  rm -rf "${WORK}"
  [[ "${reached_end}" == 1 ]] || exit 1
  exit "${rc}"
}
trap cleanup EXIT
ok() { echo "ok: $1"; }
fail() { echo "FAIL: $1" >&2; FAILED=$((FAILED + 1)); }

# A compose project folder: the compose file from `$2` (a tree), the secrets the gateway's entrypoint needs,
# empty Console files (the Console isn't started), and the updater's status folder.
setup_project() {
  local project="$1" tree="$2" dir="${WORK}/$1"
  mkdir -p "${dir}/data/update-status"
  cp "${tree}/deploy/docker/compose.yml" "${dir}/compose.yml"
  local token admin
  token="$(node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))')"
  admin="$(node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))')"
  printf 'MINDSTONE_AGENT_GATEWAY_TOKEN=%s\nMINDSTONE_ADMIN_TOKEN_SHA256=%s\n' "${token}" "$(printf %s "${admin}" | shasum -a 256 | cut -d' ' -f1)" >"${dir}/gateway.env"
  : >"${dir}/console.env"; : >"${dir}/search.env"; : >"${dir}/librechat.yaml"
  PROJECTS+=("${project}")
}
# dc PROJECT CONTEXT ARGS...: compose for one project, building from CONTEXT, on free loopback ports.
dc() {
  local project="$1" context="$2"
  shift 2
  (cd "${WORK}/${project}" && MINDSTONE_BUILD_CONTEXT="${context}" CONSOLE_BUILD_CONTEXT="${context}" MINDSTONE_GATEWAY_PORT=0 MINDSTONE_SANDBOX_WORKSPACE_SIZE=64m \
    "${COMPOSE[@]}" -p "${project}" -f compose.yml "$@")
}
# The gateway's health, waited for up to 4 minutes; prints the final state.
gateway_health() {
  local project="$1" context="$2" id state=""
  id="$(dc "${project}" "${context}" ps -q gateway)"
  for _ in $(seq 1 120); do
    state="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${id}" 2>/dev/null || echo gone)"
    [[ "${state}" == healthy ]] && break
    sleep 2
  done
  echo "${state}"
}
# Asserts on one running project: healthy gateway, the volume's owner and marker, the sandbox's read-only mount.
check_project() {
  local project="$1" context="$2" label="$3" health owner listing mounts
  health="$(gateway_health "${project}" "${context}")"
  if [[ "${health}" == healthy ]]; then ok "${label}: the gateway is healthy"; else
    fail "${label}: the gateway is ${health}: $(dc "${project}" "${context}" logs --tail 8 gateway 2>&1 | tail -8 | tr '\n' ' ' | cut -c1-600)"
  fi
  owner="$(docker run --rm -v "${project}_skill-files:/v" --entrypoint stat "${project}-sandbox" -c '%u:%g' /v 2>&1 || true)"
  if [[ "${owner}" == "1000:1000" ]]; then ok "${label}: the skill-files volume belongs to uid 1000"; else fail "${label}: the skill-files volume belongs to ${owner}, not 1000:1000"; fi
  listing="$(docker run --rm -v "${project}_skill-files:/v" --entrypoint ls "${project}-sandbox" -A /v 2>&1 || true)"
  if [[ "${listing}" == *".mindstone-skill-files"* ]]; then ok "${label}: the gateway wrote its marker in the volume"; else fail "${label}: no marker in the volume: ${listing}"; fi
  mounts="$(docker inspect --format '{{range .Mounts}}{{.Name}}:{{.Destination}}:{{.RW}} {{end}}' "$(dc "${project}" "${context}" ps -q sandbox)" 2>/dev/null || true)"
  if [[ "${mounts}" == *"${project}_skill-files:/skills:false"* ]]; then ok "${label}: the sandbox mounts it read-only at /skills"; else fail "${label}: the sandbox's mounts are: ${mounts}"; fi
}

echo "== Skill-files volume smoke (building from ${CONTEXT}) =="
docker info >/dev/null 2>&1 || { echo "FAIL: Docker isn't running" >&2; exit 1; }

# start_in_order PROJECT CONTEXT FIRST SECOND: build, create FIRST then SECOND (each mounts the new volume
# when it is created), then start both.
start_in_order() {
  local project="$1" context="$2" first="$3" second="$4"
  dc "${project}" "${context}" build gateway sandbox >"${WORK}/${project}-build.log" 2>&1 || { tail -20 "${WORK}/${project}-build.log" >&2; fail "building the images"; }
  { dc "${project}" "${context}" create "${first}" && dc "${project}" "${context}" create "${second}" && dc "${project}" "${context}" start gateway sandbox; } >"${WORK}/${project}-up.log" 2>&1 \
    || { tail -20 "${WORK}/${project}-up.log" >&2; fail "creating ${first}, then ${second}, and starting them"; }
}

# 1. The gateway mounts the new volume last.
P1="msvolgwl$$"
setup_project "${P1}" "${CONTEXT}"
start_in_order "${P1}" "${CONTEXT}" sandbox gateway
check_project "${P1}" "${CONTEXT}" "the gateway mounts the new volume last"
dc "${P1}" "${CONTEXT}" down -v --remove-orphans >/dev/null 2>&1 || true

# 2. The sandbox mounts the new volume last.
P2="msvolsbl$$"
setup_project "${P2}" "${CONTEXT}"
start_in_order "${P2}" "${CONTEXT}" gateway sandbox
check_project "${P2}" "${CONTEXT}" "the sandbox mounts the new volume last"
dc "${P2}" "${CONTEXT}" down -v --remove-orphans >/dev/null 2>&1 || true

# 3. An update from a release without the volume.
if [[ -n "${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM:-}" ]]; then
  FROM="${WORK}/from-tree"
  mkdir -p "${FROM}"
  git -C "${PROJECT_ROOT}" archive "${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM}" | tar -x -C "${FROM}"
  P3="msvolupd$$"
  setup_project "${P3}" "${FROM}"
  if grep -q "skill-files" "${WORK}/${P3}/compose.yml"; then fail "${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM}'s compose file already has the skill-files volume, so it can't show an update"; fi
  dc "${P3}" "${FROM}" up -d --build gateway sandbox >"${WORK}/up3.log" 2>&1 || { tail -20 "${WORK}/up3.log" >&2; fail "starting ${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM}"; }
  before="$(gateway_health "${P3}" "${FROM}")"
  if [[ "${before}" == healthy ]]; then ok "${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM}: the gateway is healthy before the update"; else fail "${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM}: the gateway is ${before} before the update"; fi
  # The update: this tree's compose file, then what the updater runs.
  cp "${CONTEXT}/deploy/docker/compose.yml" "${WORK}/${P3}/compose.yml"
  dc "${P3}" "${CONTEXT}" up -d --build --remove-orphans gateway sandbox >>"${WORK}/up3.log" 2>&1 || { tail -20 "${WORK}/up3.log" >&2; fail "updating to this tree"; }
  check_project "${P3}" "${CONTEXT}" "updated from ${MINDSTONE_VOLUME_SMOKE_UPDATE_FROM}"
  dc "${P3}" "${CONTEXT}" down -v --remove-orphans >/dev/null 2>&1 || true
fi

reached_end=1
if [[ "${FAILED}" -gt 0 ]]; then
  echo "Skill-files volume smoke failed: ${FAILED} check(s)."
  exit 1
fi
echo "Skill-files volume smoke passed."
