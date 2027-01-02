#!/usr/bin/env bash
# The stack installer's Users' agents option (#555) on a real Docker engine: install-stack.sh from this checkout
# (--source) with a MindStone Console checkout (--console-source, CONSOLE_SOURCE, required), into new Compose projects
# and new volumes. Needs Docker with Compose, and the time for full builds (the Console's image is built twice: as
# given, and from a copy without the signer's marker). Run it where Docker is available; the lane runs cover the same
# step without Docker (scripts/smoke-installer-users-agents.sh).
#   What changes: D1 says it before the change is made (core's turnOnBeforeFirstStart: turnOn without the restart
#   sentence, since nothing runs yet); D4 (off on a new install, the default, so the plan does nothing), D2 and D3
#   (refused) and D5 (a rerun that changes nothing) say none.
#   D1 a fresh install with --users-agents on: the run finishes; the gateway's config has Users' agents on and the
#      Console's key; the audit line's source is installer; the gateway's own `mindstone config --dry-run` reads them
#      on; the migration marker is there
#   D2 the same install again with --users-agents off: refused with the existing-install sentence before anything is
#      written; the config unchanged; the gateway still running
#   D3 a fresh install with --users-agents on and a Console that can't sign: refused with core's sentence; nothing
#      started; no config in the new volume
#   D4 a fresh install with --users-agents off: says nothing of a change; the config says off, with no turn-on audit
#      line
#   D5 D1's install again with --users-agents on (the value it has; after D2, on D1's ports): the run finishes, saying
#      Users' agents are already on and nothing was changed, with no "what changes" block and no apply step (still one
#      turn-on audit line); gateway.env, the volume's config and its migration marker are byte for byte as they were
#   D3 also (#856): the refusal leaves its project's networks and labeled volume (docker compose run made them;
#      compose.yml was put back), and its cleanup removes every network, container and volume of its project, but not
#      a decoy network labeled with another project whose name starts with this one's
#   D7 an install whose compose.override.yml gives the gateway its own image name (#842): installed with
#      --users-agents on; the override written and the installer run again with --users-agents on (the value it has),
#      so the step reads the volume in the override's image just built: it finishes saying they are already on, and the
#      gateway runs that image. Then the stack taken down with the override's image kept and Compose's own
#      <project>-gateway removed, and the installer run with --users-agents off: the config is read as present through
#      the override's image before anything is written, so it is refused with the existing-install sentence before any
#      build (an installer that reads only <project>-gateway can't read them there, and builds first); the volume's
#      config is unchanged
#   D6 the run's cleanup (#856): before it, the run's projects have networks, containers and volumes; after it, no
#      network, container or volume of any of them is left
# Every container, volume, network and image a project makes is removed on exit, whether or not its compose.yml is
# there: compose down when it is, then its containers, networks and volumes by the project label, which Docker matches
# exactly, and its images by their own tags (SMOKE_KEEP=1 keeps them, and skips D3's cleanup checks and D6). Project
# names end in SMOKE_RUN_ID, else this shell's PID and 8 random hex digits. SMOKE_ONLY=D3 runs D3 alone (the mutation
# suite's run); SMOKE_ONLY=D7 runs D7 alone. Ports:
# MINDSTONE_SMOKE_PORT_BASE+21 to +28 on 127.0.0.1, which must be free. Each check prints "ok:" or "FAIL <row>:"; any
# FAIL exits 1; the last line is "Installer users agents Docker smoke test passed." only when every check passed.
#   CONSOLE_SOURCE=<mindstone-console checkout> MINDSTONE_SMOKE_PORT_BASE=<base> scripts/smoke-installer-users-agents-docker.sh
# shellcheck disable=SC2016
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
[[ -n "${CONSOLE_SOURCE:-}" && -f "${CONSOLE_SOURCE}/mindstone/librechat.yaml" ]] || { echo "FAIL: set CONSOLE_SOURCE to a MindStone Console checkout (one that signs: packages/api/markers/signed-identity-signer-v1)" >&2; exit 1; }
CONSOLE="$(cd -P "${CONSOLE_SOURCE}" && pwd -P)"
[[ -f "${CONSOLE}/packages/api/markers/signed-identity-signer-v1" ]] || { echo "FAIL: ${CONSOLE} doesn't sign (no packages/api/markers/signed-identity-signer-v1)" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "FAIL: Docker Compose is needed" >&2; exit 1; }
WORK="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-installer-users-agents-docker.XXXXXX")" && pwd -P)"
BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
# SMOKE_ONLY=D3 runs D3 alone, with its cleanup checks: the mutation suite's run (#856). SMOKE_ONLY=D7 runs D7 alone.
ONLY="${SMOKE_ONLY:-}"
[[ -z "${ONLY}" || "${ONLY}" == D3 || "${ONLY}" == D7 ]] || { echo "FAIL: SMOKE_ONLY can only be D3 or D7" >&2; exit 1; }
# The end of every project name: two runs on one Docker host never share one, even from different PID namespaces or
# after a PID is reused (#856).
RUN="${SMOKE_RUN_ID:-$$-$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')}"
[[ "${RUN}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "FAIL: SMOKE_RUN_ID must be lowercase letters, digits and -" >&2; exit 1; }
PROJECTS=()
DECOYS=()
FAILED=0
reached_end=0
LABEL=com.docker.compose.project
# The objects a project made, by Docker's exact match on the project label (#856): one ID per line, sorted. Under
# pipefail a docker error fails the function, so read each into its own variable (set -e stops the run there).
project_containers() { docker ps -aq --filter "label=${LABEL}=$1" | sort -u; }
project_networks() { docker network ls -q --filter "label=${LABEL}=$1" | sort -u; }
# Its volumes, by the label. vol_state's probe reads PROJECT_gateway-runtime only when it already exists, so it never
# makes an unlabeled one.
project_volumes() { docker volume ls -q --filter "label=${LABEL}=$1" | sort -u; }
# remove_project PROJECT: everything Compose project PROJECT made, whether or not its compose.yml is there (#856). A
# refused install (D3) has run docker compose run, which made the project's networks, and then removed compose.yml, so
# compose down can't be the only cleanup: the project's containers, networks and volumes are also removed by the label,
# which Docker matches exactly, so another project's objects are never selected. Its images go by their own tags
# (PROJECT-SERVICE), so an image another tag also names (a cached build of the same source) only loses this tag.
remove_project() {
  local project="$1" id ref
  if [[ -f "${WORK}/${project}/compose.yml" ]]; then
    docker compose --project-directory "${WORK}/${project}" -p "${project}" -f "${WORK}/${project}/compose.yml" --profile ollama down -v --remove-orphans --rmi local >/dev/null 2>&1 || true
  fi
  for id in $(project_containers "${project}"); do docker rm -fv "${id}" >/dev/null 2>&1 || true; done
  for id in $(project_networks "${project}"); do docker network rm "${id}" >/dev/null 2>&1 || true; done
  for id in $(project_volumes "${project}"); do docker volume rm "${id}" >/dev/null 2>&1 || true; done
  for ref in $(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter "reference=${project}-*" | grep -v ':<none>$' | sort -u); do docker image rm "${ref}" >/dev/null 2>&1 || true; done
}
cleanup() {
  local rc=$? project
  if [[ "${SMOKE_KEEP:-}" != "1" ]]; then
    for project in $(printf '%s\n' "${PROJECTS[@]+"${PROJECTS[@]}"}" | sort -u); do remove_project "${project}"; done
    for project in "${DECOYS[@]+"${DECOYS[@]}"}"; do docker network rm "${project}" >/dev/null 2>&1 || true; done
    rm -rf "${WORK}"
  else
    echo "kept: ${WORK} and the projects ${PROJECTS[*]+"${PROJECTS[*]}"}"
  fi
  [[ "${reached_end}" == 1 ]] || { [[ "${rc}" -ne 0 ]] || rc=1; }
  exit "${rc}"
}
trap cleanup EXIT
check() { if eval "$3"; then echo "ok: $1 $2"; else echo "FAIL $1: $2"; FAILED=$((FAILED + 1)); fi; }
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
for port in $(seq $((BASE + 21)) $((BASE + 28))); do
  if in_use "${port}"; then echo "FAIL: port ${port} is in use; set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2; exit 1; fi
done

# Core's sentence, from its source (this needs no build here: the installer builds in Docker).
KEY_MISSING="$(sed -n 's/^  keyMissing: "\(.*\)",$/\1/p' "${ROOT}/packages/mindstone-core/src/multi-user/switch.ts")"
[[ -n "${KEY_MISSING}" ]] || { echo "FAIL: core's keyMissing sentence wasn't found in packages/mindstone-core/src/multi-user/switch.ts" >&2; exit 1; }
EXISTING="$(node "${ROOT}/scripts/stack-users-agents.mjs" text existing)"
# Core's turnOnBeforeFirstStart sentences (one per line), and the first of its turnOn and turnOff sentences, from its
# source.
ON_FIRST_START="$(sed -n '/^  turnOnBeforeFirstStart: \[$/,/^  \],$/s/^    "\(.*\)",$/\1/p' "${ROOT}/packages/mindstone-core/src/multi-user/switch.ts")"
FIRST_ON="$(sed -n '/^  turnOn: \[$/{n;s/^    "\(.*\)",$/\1/p;}' "${ROOT}/packages/mindstone-core/src/multi-user/switch.ts")"
FIRST_OFF="$(sed -n '/^  turnOff: \[$/{n;s/^    "\(.*\)",$/\1/p;}' "${ROOT}/packages/mindstone-core/src/multi-user/switch.ts")"
[[ -n "${FIRST_ON}" && -n "${FIRST_OFF}" && "$(wc -l <<<"${ON_FIRST_START}")" -ge 2 ]] || { echo "FAIL: core's turnOn, turnOnBeforeFirstStart and turnOff sentences weren't found in switch.ts" >&2; exit 1; }
# said FLAG SENTENCES: the run said what FLAG changes, each of SENTENCES (one per line) in order after that heading,
# all before it said the change was made.
said() { node -e 'const t = require("fs").readFileSync(0, "utf8"); let at = t.indexOf(`What --users-agents ${process.argv[1]} changes:`); const h = at; for (const s of process.argv[2].split("\n")) { const i = t.indexOf(s, at + 1); if (i <= at) process.exit(1); at = i; } const d = t.indexOf(`Users\x27 agents: ${process.argv[1]} (--users-agents`); process.exit(h >= 0 && d > at ? 0 : 1)' "$1" "$2" <<<"${out}"; }
# install PROJECT CONSOLE_TREE PORT_OFFSET ARGS...: the installer from this checkout into WORK/PROJECT; sets out, rc.
# --no-agent-sandboxes (#396, plan v2.2 2.24 D8): Users' agents on the shared stack are what this smoke checks (dcp reads
# compose.yml alone), so per-agent sandboxes are never set up here, on any engine.
install() {
  local project="$1" console="$2" offset="$3"; shift 3
  PROJECTS+=("${project}")
  out="$(MINDSTONE_PROJECT="${project}" bash "${ROOT}/install-stack.sh" --dir "${WORK}/${project}" --source "${ROOT}" --console-source "${console}" \
    --without-updater --admin-email qa@example.com --console-port "$((BASE + offset))" --gateway-port "$((BASE + offset + 1))" --no-agent-sandboxes "$@" 2>&1 </dev/null)" && rc=0 || rc=$?
  printf '%s\n' "${out}" >"${WORK}/${project}.log"
}
dcp() { local project="$1"; shift; docker compose --project-directory "${WORK}/${project}" -p "${project}" -f "${WORK}/${project}/compose.yml" "$@"; }
# gw_file PROJECT PATH: a file from the gateway's volume (data folder), read in the running gateway container.
gw_file() { dcp "$1" exec -T gateway cat "/home/node/.mindstone-agent/data/$2" 2>/dev/null; }
# vol_state PROJECT PATH: present or absent, whether the project's gateway volume holds PATH under data/, read without
# starting the stack. No volume: absent, and none is made (docker run -v would make one without the project label). A
# probe that can't run prints neither, so a check on "absent" fails closed.
vol_state() {
  local vols
  vols="$(docker volume ls -q)" || return 0
  grep -Fx -- "$1_gateway-runtime" >/dev/null <<<"${vols}" || { echo absent; return 0; }
  docker run --rm --network none -v "$1_gateway-runtime:/v:ro" --entrypoint sh node:24-bookworm-slim -c "if test -e /v/data/$2 || test -L /v/data/$2; then echo present; else echo absent; fi" 2>/dev/null || true
}
json() { node -e 'const c = JSON.parse(require("fs").readFileSync(0, "utf8")); process.exit(eval(process.argv[1]) ? 0 : 1)' "$1"; }
lines() { node -e 'const a = require("fs").readFileSync(0, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)); process.exit(eval(process.argv[1]) ? 0 : 1)' "$1"; }
# file_sum FILE: its sha256, or "unread" when it isn't there.
file_sum() { if [[ -f "$1" ]]; then shasum -a 256 <"$1" | cut -c1-64; else echo unread; fi; }
# gw_sum PROJECT PATH: the sha256 of a file in the gateway's volume, read in the running gateway as gw_file reads it
# (into a file, so byte for byte), or "unread" when the read fails or gives nothing: a check comparing two reads that
# both failed fails closed.
gw_sum() {
  local tmp="${WORK}/gw_sum.out"
  if gw_file "$1" "$2" >"${tmp}" && [[ -s "${tmp}" ]]; then shasum -a 256 <"${tmp}" | cut -c1-64; else echo unread; fi
  rm -f "${tmp}"
}

if [[ -z "${ONLY}" ]]; then
echo "== D1 a fresh install with --users-agents on =="
P1="ua-docker-on-${RUN}"
install "${P1}" "${CONSOLE}" 21 --users-agents on
check D1 "the install finishes and says Users' agents are on" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents: on (--users-agents"* ]]'
check D1 "it says what turning on changes (core's turnOnBeforeFirstStart, in order) before the change is made, and no restart" 'said on "${ON_FIRST_START}" && [[ "${out}" != *"The gateway restarts once."* ]]'
cfg1="$(gw_file "${P1}" config.json || true)"
check D1 "the gateway's config: Users' agents on, with the Console's key" 'json "c.multiUser.enabled === true && Array.isArray(c.gateway.consoleIdentity.publicKeys) && c.gateway.consoleIdentity.publicKeys.length === 1" <<<"${cfg1}"'
check D1 "one turn-on audit line, source installer" 'gw_file "${P1}" admin/audit.jsonl | lines "a.filter((l) => l.action === \"users_agents_turned_on\").length === 1 && a.find((l) => l.action === \"users_agents_turned_on\").source === \"installer\""'
check D1 "the gateway's own CLI reads them on, with nothing to change" 'dcp "${P1}" exec -T gateway ./scripts/mindstone config --section multiUser --users-agents on --dry-run --json 2>/dev/null | tail -n 1 | json "c.ok === true && c.enabled === true && c.actions.length === 0"'
check D1 "the migration marker: version 1, with its steps" 'gw_file "${P1}" admin/multi-user-migration.json | json "c.version === 1 && Object.keys(c.steps).join() === \"defaultStore,approvalsOwner\""'

echo "== D2 the same install again with --users-agents off =="
# Read before and after the same way (gw_sum), so a trailing newline can't differ; two failed reads never match.
sum1="$(gw_sum "${P1}" config.json)"
install "${P1}" "${CONSOLE}" 21 --users-agents off
check D2 "refused with the existing-install sentence" '[[ "${rc}" == 1 && "${out}" == *"--users-agents off: ${EXISTING}"* ]]'
check D2 "the refusal says nothing of a change" '[[ "${out}" != *"What --users-agents"* ]]'
check D2 "before anything is written: no build in this run" '[[ "${out}" != *"Building and starting the stack"* ]]'
check D2 "the config is unchanged" '[[ "${sum1}" != unread && "$(gw_sum "${P1}" config.json)" == "${sum1}" ]]'
check D2 "the gateway is still running" '[[ -n "$(dcp "${P1}" ps -q gateway 2>/dev/null)" ]]'

echo "== D5 the same install again with --users-agents on (a rerun with the value it has) =="
# Before: gateway.env in the install folder, and the volume's config and migration marker read in the running gateway,
# as D1 reads them.
env5="$(file_sum "${WORK}/${P1}/gateway.env")"
cfg5="$(gw_sum "${P1}" config.json)"
marker5="$(gw_sum "${P1}" admin/multi-user-migration.json)"
install "${P1}" "${CONSOLE}" 21 --users-agents on
check D5 "the rerun finishes, saying Users' agents are already on and nothing was changed" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents are already on here (--users-agents), so nothing was changed."* ]]'
check D5 "no What --users-agents on changes block and no apply step (no applied line, still one turn-on audit line)" '[[ "${out}" != *"What --users-agents"* && "${out}" != *"${FIRST_ON}"* && "${out}" != *"Users'"'"' agents: on (--users-agents"* ]] && gw_file "${P1}" admin/audit.jsonl | lines "a.filter((l) => l.action === \"users_agents_turned_on\").length === 1"'
check D5 "gateway.env is byte for byte as it was" '[[ "${env5}" != unread && "$(file_sum "${WORK}/${P1}/gateway.env")" == "${env5}" ]]'
check D5 "the volume's config is byte for byte as it was" '[[ "${cfg5}" != unread && "$(gw_sum "${P1}" config.json)" == "${cfg5}" ]]'
check D5 "the migration marker is byte for byte as it was" '[[ "${marker5}" != unread && "$(gw_sum "${P1}" admin/multi-user-migration.json)" == "${marker5}" ]]'
fi

if [[ -z "${ONLY}" || "${ONLY}" == D3 ]]; then
echo "== D3 a fresh install with --users-agents on and a Console that can't sign =="
OLD_CONSOLE="${WORK}/console-unsigned"
mkdir -p "${OLD_CONSOLE}"
(cd "${CONSOLE}" && git ls-files -z | tar --null -T - -cf -) | (cd "${OLD_CONSOLE}" && tar -xf -)
rm -f "${OLD_CONSOLE}/packages/api/markers/signed-identity-signer-v1"
P3="ua-docker-nokey-${RUN}"
install "${P3}" "${OLD_CONSOLE}" 23 --users-agents on
check D3 "refused with core's sentence" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: ${KEY_MISSING}"* ]]'
check D3 "the refusal says nothing of a change" '[[ "${out}" != *"What --users-agents"* && "${out}" != *"${FIRST_ON}"* ]]'
check D3 "nothing started" '[[ -z "$(docker ps -q --filter "label=com.docker.compose.project=${P3}")" ]]'
check D3 "no config in the new volume (the probe answers absent)" '[[ "$(vol_state "${P3}" config.json)" == absent ]]'
check D3 "the stack's files put back" '[[ "${out}" == *"Nothing was stopped or started"* && ! -e "${WORK}/${P3}/compose.yml" ]]'
# #856: the refusal came after docker compose run (the check in the image just built), which made the project's
# networks and its gateway volume, and the stack's files were put back, so there is no compose.yml. Its cleanup still
# removes them, and only them: a decoy network labeled with another project, whose name starts with this one's, stays.
if [[ "${SMOKE_KEEP:-}" != "1" ]]; then
  nets3="$(project_networks "${P3}")"
  vols3="$(project_volumes "${P3}")"
  check D3 "the refusal left its project's networks (what its cleanup has to remove)" '[[ -n "${nets3}" ]]'
  check D3 "the refusal left its project's labeled volume (docker compose run made it)" '[[ -n "${vols3}" ]]'
  DECOY="${P3}-decoy_net"
  DECOYS+=("${DECOY}")
  check D3 "a decoy network is made, labeled with another project whose name starts with this one's" 'docker network create --label "${LABEL}=${P3}-decoy" "${DECOY}" >/dev/null 2>&1'
  remove_project "${P3}"
  left3="$(project_networks "${P3}")"
  left3+="$(project_containers "${P3}")"
  left3+="$(project_volumes "${P3}")"
  check D3 "its cleanup leaves no network, container or volume of its project (the probe's volume too)" '[[ -z "${left3}" ]] && ! docker volume inspect "${P3}_gateway-runtime" >/dev/null 2>&1'
  check D3 "its cleanup leaves another project's network, whose name starts with this one's" '[[ "$(docker network inspect -f "{{.Name}}" "${DECOY}" 2>/dev/null)" == "${DECOY}" ]]'
  docker network rm "${DECOY}" >/dev/null 2>&1 || true
else
  echo "skipped: D3's cleanup checks (SMOKE_KEEP=1 keeps the projects)"
fi
fi

if [[ -z "${ONLY}" || "${ONLY}" == D7 ]]; then
echo "== D7 an install whose compose.override.yml names the gateway's image (#842) =="
P7="ua-docker-image-${RUN}"
# The override's name starts with the project's, so the cleanup's tag match removes it with the project's images.
GW7="${P7}-renamed-gateway:842"
# vol_sum PROJECT PATH: the sha256 of a file in the gateway's volume (data folder), read without the stack, or "unread".
# No volume: unread, and none is made (docker run -v would make one without the project label).
vol_sum() {
  local tmp="${WORK}/vol_sum.out"
  docker volume inspect "$1_gateway-runtime" >/dev/null 2>&1 || { echo unread; return 0; }
  if docker run --rm --network none -v "$1_gateway-runtime:/v:ro" --entrypoint cat node:24-bookworm-slim "/v/data/$2" >"${tmp}" 2>/dev/null && [[ -s "${tmp}" ]]; then shasum -a 256 <"${tmp}" | cut -c1-64; else echo unread; fi
  rm -f "${tmp}"
}
install "${P7}" "${CONSOLE}" 27 --users-agents on
check D7 "the first install finishes, with Users' agents on" '[[ "${rc}" == 0 ]] && gw_file "${P7}" config.json | json "c.multiUser.enabled === true"'
mkdir -p "${WORK}/${P7}"
printf 'services:\n  gateway:\n    image: %s\n' "${GW7}" >"${WORK}/${P7}/compose.override.yml"
install "${P7}" "${CONSOLE}" 27 --users-agents on
check D7 "with the override, a rerun with --users-agents on finishes, saying they are already on and nothing was changed" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents are already on here (--users-agents), so nothing was changed."* && "${out}" != *"couldn'"'"'t be read"* ]]'
check D7 "the gateway runs the override's image" '[[ "$(docker inspect -f "{{.Config.Image}}" "$(dcp "${P7}" ps -q gateway 2>/dev/null)" 2>/dev/null)" == "${GW7}" ]]'
# docker compose down (the volume and the override's image stay), then Compose's own name for the gateway image removed:
# the override's image is the only gateway image left to read the volume with.
dcp "${P7}" down >/dev/null 2>&1 || true
docker image rm "${P7}-gateway" >/dev/null 2>&1 || true
cfg7="$(vol_sum "${P7}" config.json)"
check D7 "the trigger holds: no container of the project, no <project>-gateway image, the override's image and the volume kept" '[[ -z "$(project_containers "${P7}")" ]] && ! docker image inspect "${P7}-gateway" >/dev/null 2>&1 && docker image inspect "${GW7}" >/dev/null 2>&1 && [[ "${cfg7}" != unread ]]'
install "${P7}" "${CONSOLE}" 27 --users-agents off
check D7 "--users-agents off is refused with the existing-install sentence before anything is written: the config read as present through the override's image, so no build in this run" '[[ "${rc}" == 1 && "${out}" == *"--users-agents off: ${EXISTING}"* && "${out}" != *"Building and starting the stack"* && "${out}" != *"couldn'"'"'t be read"* ]]'
check D7 "the volume's config is byte for byte as it was" '[[ "${cfg7}" != unread && "$(vol_sum "${P7}" config.json)" == "${cfg7}" ]]'
fi

if [[ -z "${ONLY}" ]]; then
echo "== D4 a fresh install with --users-agents off =="
P4="ua-docker-off-${RUN}"
install "${P4}" "${CONSOLE}" 25 --users-agents off
check D4 "the install finishes, saying Users' agents are off" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents: off (--users-agents"* ]]'
check D4 "it says nothing of a change: off is the default on a new install, so the plan does nothing" '[[ "${out}" != *"What --users-agents"* && "${out}" != *"${FIRST_OFF}"* && "${out}" != *"${FIRST_ON}"* ]]'
check D4 "the gateway's config says off" 'gw_file "${P4}" config.json | json "c.multiUser.enabled === false"'
# Read in the running gateway, with a marker after it, so a read that can't run fails the check (it fails closed).
audit4="$(dcp "${P4}" exec -T gateway sh -c "cat /home/node/.mindstone-agent/data/admin/audit.jsonl 2>/dev/null; echo AUDIT_READ" 2>/dev/null || true)"
check D4 "no turn-on audit line (the gateway answered the read)" '[[ "${audit4}" == *AUDIT_READ && "${audit4}" != *users_agents_turned_on* ]]'

echo "== D6 the run's cleanup, for every project it made =="
if [[ "${SMOKE_KEEP:-}" != "1" ]]; then
  # Read with the same selectors as the cleanup, before and after it: each kind the run's projects hold before (D1's and
  # D4's stacks are running), so each selector is shown to select, and that nothing of them is left after. One selector
  # per assignment, so set -e stops the run on a docker error instead of reading it as nothing.
  held_n=""
  held_c=""
  held_v=""
  left=""
  for project in $(printf '%s\n' "${PROJECTS[@]}" | sort -u); do
    held_n+="$(project_networks "${project}")"
    held_c+="$(project_containers "${project}")"
    held_v+="$(project_volumes "${project}")"
  done
  for project in $(printf '%s\n' "${PROJECTS[@]}" | sort -u); do remove_project "${project}"; done
  for project in $(printf '%s\n' "${PROJECTS[@]}" | sort -u); do
    left+="$(project_networks "${project}")"
    left+="$(project_containers "${project}")"
    left+="$(project_volumes "${project}")"
  done
  check D6 "before the cleanup, the run's projects have networks, containers and volumes (each selector selects)" '[[ -n "${held_n}" && -n "${held_c}" && -n "${held_v}" ]]'
  check D6 "after it, no network, container or volume of any of the run's projects is left" '[[ -z "${left}" ]]'
else
  echo "skipped: D6 (SMOKE_KEEP=1 keeps the projects)"
fi
fi

reached_end=1
if [[ "${FAILED}" -gt 0 ]]; then echo "Installer users agents Docker smoke test failed: ${FAILED} check(s). Logs: ${WORK}/*.log (SMOKE_KEEP=1 keeps them)."; exit 1; fi
echo "Installer users agents Docker smoke test passed."
