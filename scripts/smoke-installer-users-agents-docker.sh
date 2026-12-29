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
# Every container, volume, network and image a project makes is removed on exit (SMOKE_KEEP=1 keeps them). Ports:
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
PROJECTS=()
FAILED=0
reached_end=0
cleanup() {
  local rc=$? project volume
  if [[ "${SMOKE_KEEP:-}" != "1" ]]; then
    for project in "${PROJECTS[@]+"${PROJECTS[@]}"}"; do
      if [[ -f "${WORK}/${project}/compose.yml" ]]; then
        docker compose --project-directory "${WORK}/${project}" -p "${project}" -f "${WORK}/${project}/compose.yml" --profile ollama down -v --remove-orphans --rmi local >/dev/null 2>&1 || true
      fi
      for volume in $(docker volume ls -q --filter "name=^${project}_"); do docker volume rm "${volume}" >/dev/null 2>&1 || true; done
      for image in $(docker image ls -q --filter "reference=${project}-*" | sort -u); do docker image rm -f "${image}" >/dev/null 2>&1 || true; done
    done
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
install() {
  local project="$1" console="$2" offset="$3"; shift 3
  PROJECTS+=("${project}")
  out="$(MINDSTONE_PROJECT="${project}" bash "${ROOT}/install-stack.sh" --dir "${WORK}/${project}" --source "${ROOT}" --console-source "${console}" \
    --without-updater --admin-email qa@example.com --console-port "$((BASE + offset))" --gateway-port "$((BASE + offset + 1))" "$@" 2>&1 </dev/null)" && rc=0 || rc=$?
  printf '%s\n' "${out}" >"${WORK}/${project}.log"
}
dcp() { local project="$1"; shift; docker compose --project-directory "${WORK}/${project}" -p "${project}" -f "${WORK}/${project}/compose.yml" "$@"; }
# gw_file PROJECT PATH: a file from the gateway's volume (data folder), read in the running gateway container.
gw_file() { dcp "$1" exec -T gateway cat "/home/node/.mindstone-agent/data/$2" 2>/dev/null; }
# vol_state PROJECT PATH: present or absent, whether the project's gateway volume holds PATH under data/, read without
# starting the stack. A probe that can't run prints neither, so a check on "absent" fails closed.
vol_state() { docker run --rm --network none -v "$1_gateway-runtime:/v:ro" --entrypoint sh node:24-bookworm-slim -c "if test -e /v/data/$2 || test -L /v/data/$2; then echo present; else echo absent; fi" 2>/dev/null || true; }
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

echo "== D1 a fresh install with --users-agents on =="
P1="ua-docker-on-$$"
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

echo "== D3 a fresh install with --users-agents on and a Console that can't sign =="
OLD_CONSOLE="${WORK}/console-unsigned"
mkdir -p "${OLD_CONSOLE}"
(cd "${CONSOLE}" && git ls-files -z | tar --null -T - -cf -) | (cd "${OLD_CONSOLE}" && tar -xf -)
rm -f "${OLD_CONSOLE}/packages/api/markers/signed-identity-signer-v1"
P3="ua-docker-nokey-$$"
install "${P3}" "${OLD_CONSOLE}" 23 --users-agents on
check D3 "refused with core's sentence" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: ${KEY_MISSING}"* ]]'
check D3 "the refusal says nothing of a change" '[[ "${out}" != *"What --users-agents"* && "${out}" != *"${FIRST_ON}"* ]]'
check D3 "nothing started" '[[ -z "$(docker ps -q --filter "label=com.docker.compose.project=${P3}")" ]]'
check D3 "no config in the new volume (the probe answers absent)" '[[ "$(vol_state "${P3}" config.json)" == absent ]]'
check D3 "the stack's files put back" '[[ "${out}" == *"Nothing was stopped or started"* && ! -e "${WORK}/${P3}/compose.yml" ]]'

echo "== D4 a fresh install with --users-agents off =="
P4="ua-docker-off-$$"
install "${P4}" "${CONSOLE}" 25 --users-agents off
check D4 "the install finishes, saying Users' agents are off" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents: off (--users-agents"* ]]'
check D4 "it says nothing of a change: off is the default on a new install, so the plan does nothing" '[[ "${out}" != *"What --users-agents"* && "${out}" != *"${FIRST_OFF}"* && "${out}" != *"${FIRST_ON}"* ]]'
check D4 "the gateway's config says off" 'gw_file "${P4}" config.json | json "c.multiUser.enabled === false"'
# Read in the running gateway, with a marker after it, so a read that can't run fails the check (it fails closed).
audit4="$(dcp "${P4}" exec -T gateway sh -c "cat /home/node/.mindstone-agent/data/admin/audit.jsonl 2>/dev/null; echo AUDIT_READ" 2>/dev/null || true)"
check D4 "no turn-on audit line (the gateway answered the read)" '[[ "${audit4}" == *AUDIT_READ && "${audit4}" != *users_agents_turned_on* ]]'

reached_end=1
if [[ "${FAILED}" -gt 0 ]]; then echo "Installer users agents Docker smoke test failed: ${FAILED} check(s). Logs: ${WORK}/*.log (SMOKE_KEEP=1 keeps them)."; exit 1; fi
echo "Installer users agents Docker smoke test passed."
