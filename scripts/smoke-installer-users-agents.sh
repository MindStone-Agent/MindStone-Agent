#!/usr/bin/env bash
# The stack installer's Users' agents option (#555) without Docker. scripts/stack-users-agents.mjs, which
# install-stack.sh --users-agents (and install-stack.ps1 -UsersAgents) runs in the gateway image just built, runs here
# with this machine's node, a folder standing in for the gateway's volume, and the gateway's own Docker entrypoint for
# the apply step, as `docker compose run gateway` runs it. install-stack.sh runs with docker and curl stubbed, as in
# smoke-install-signing-key.sh: the stub runs those steps the same way. Nothing starts a container or calls a model.
#   I1 on: the check writes nothing and passes with the Console's key; the change, through the entrypoint, turns Users'
#      agents on, with the key in the config, the migration marker, and one audit line whose source is "installer"
#   I2 off: no key needed; the config says off; no migration marker, no turn-on audit line
#   I3 refused without a usable key: the check (the key empty or absent) and the change answer core's sentence; the
#      check writes nothing; the change leaves the flag off, writes no marker, and audits the refusal as the installer's
#   I4 an existing install: a volume with a config is refused with the existing-install sentence when the option would
#      change it (on where they are off, off where they are on), when its config doesn't parse, or for a link where
#      it would be (even a dangling one); a rerun with the value the config has answers unchanged, saying nothing;
#      the volume is unchanged either way
#   I5 the option: on or off only, not with --uninstall, and in --help
#   I6 install-stack.sh --users-agents on, on a volume that holds a config: refused before anything is written
#   I7 install-stack.sh --users-agents on, a fresh install with a Console that signs: the check, then the change, then
#      the stack starts; the volume's config is on, with an audit line from the installer
#   I8 install-stack.sh --users-agents on, a fresh install with a Console that can't sign: core's sentence, nothing
#      started, nothing written to the volume, the stack's files put back
#   I9 install-stack.sh --users-agents on with a gateway image older than the option: the run stops, saying so, and
#      nothing starts
#   I10 install-stack.sh --users-agents off, a fresh install: the config says off
#   I11 install-stack.sh --users-agents on, a volume with a config but no gateway image (the early read can't tell):
#      the check in the image just built refuses it, the change doesn't run, nothing starts, the volume is unchanged
#   I12 install-stack.sh --users-agents on, refused (a Console that can't sign) on an install whose gateway.env already
#      holds a Console key: gateway.env is byte for byte as it was (the key is written only after the step)
#   I13 install-stack.sh --users-agents on again, on an install where Users' agents are on (a rerun of the same
#      command): it goes ahead, the check answers unchanged, the change doesn't run, the volume is unchanged (no audit
#      line), the stack starts; the other value there is still refused before anything is built
#   I14 install-stack.sh --users-agents on, the apply step exits 1 after the entrypoint wrote the config: the run stops,
#      saying the change didn't finish (not that the image may be older than the option: the check just ran in it) and
#      naming what the volume now holds (Users' agents read as on), and nothing starts
#   I15 install-stack.sh --users-agents on, a fresh install where the verifier check can't run (so no Console key): the
#      run stops with its own sentence before the step, nothing starts, nothing is written to the volume
#   I16 install-stack.sh --users-agents off, a kept install where Users' agents are on, whose .env was saved by hand
#      with a byte order mark and CRLF line endings, and whose gateway image is gone (the early read can't tell): the
#      check in the image just built refuses it, and .env, gateway.env, compose.yml and librechat.yaml are byte for
#      byte as they were (the rollback puts .env and the stack's files back from the copies made at the fetch)
#   I17 an install whose compose.override.yml gives the gateway its own image name, taken down with its local images
#      and run again, read after the build (the verifier check can't run): Users' agents are read with that image, as
#      off (the install goes ahead and starts) or as on (refused with the on sentence), never as unreadable (#842)
#   What changes (#555): the check prints what the plan does, by its actions: turning on prints core's
#   turnOnBeforeFirstStart (turnOn without the restart sentence: nothing runs yet), and off on a new volume (the
#   default, so no action) prints nothing (I1, I2); a refusal prints none (I3, I4); the installer shows them after the
#   check and before the apply step runs (I7), and shows none when there are none (I10, I13) or when it refuses or
#   stops (I6, I8, I9, I11)
# TREE (default this checkout) runs another copy (the mutation check does). Needs the built core (npm run
# build:mindstone). Binds no port; the installer runs are given ports MINDSTONE_SMOKE_PORT_BASE+1 and +2, which must be
# free. Every row runs; each failure prints a "FAIL <row>:" line. Exit 0 only when every check passed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TREE="${TREE:-${ROOT}}"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-installer-users-agents.XXXXXX")" && pwd -P)"
# The run's status survives the cleanup, and a run that stops before its last line fails: only reaching the end sets
# `completed` (bash 3.2 reports an unbound variable to an EXIT trap as status 0).
completed=""
cleanup() {
  local status=$?
  rm -rf "${TMP_DIR}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the smoke stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT

FAILED=0
# check ROW NAME CONDITION: the condition is eval'd here.
check() {
  if eval "$3"; then echo "ok: $1 $2"; return 0; fi
  echo "FAIL $1: $2"
  FAILED=$((FAILED + 1))
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

STEP="${TREE}/scripts/stack-users-agents.mjs"
CORE="${TREE}/packages/mindstone-core/dist/index.js"
[[ -f "${ROOT}/packages/mindstone-core/dist/index.js" ]] || { echo "Build first: npm run build:mindstone" >&2; exit 1; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
CPORT=$((BASE + 1))
GPORT=$((BASE + 2))
for port in "${CPORT}" "${GPORT}"; do
  if in_use "${port}"; then echo "FAIL: port ${port} is in use; set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2; exit 1; fi
done

export HOME="${TMP_DIR}/home"; mkdir -p "${HOME}"
GW_TOKEN="$(node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))')"
ADMIN_SHA="$(node -e 'console.log(require("crypto").createHash("sha256").update(require("crypto").randomBytes(32)).digest("hex"))')"
# A Console public key as the installer writes it to gateway.env (ed25519:<base64 of 32 bytes>), and its id.
KEY="$(node -e 'const { publicKey } = require("crypto").generateKeyPairSync("ed25519"); console.log("ed25519:" + publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("base64"))')"
KEY_ID="$(node -e 'console.log(require("crypto").createHash("sha256").update(Buffer.from(process.argv[1].slice(8), "base64")).digest("hex").slice(0, 16))' "${KEY}")"
export KEY KEY_ID
KEY_MISSING="$(node --input-type=module -e 'const core = await import(process.argv[1]); console.log(core.USERS_AGENTS_TEXT.keyMissing)' "${ROOT}/packages/mindstone-core/dist/index.js")"
EXISTING="$(node "${STEP}" text existing 2>/dev/null || true)"
# What turning on and off changes, in core's sentences (USERS_AGENTS_TEXT.turnOn and turnOff), one per line.
TURN_ON="$(node --input-type=module -e 'const core = await import(process.argv[1]); console.log(core.USERS_AGENTS_TEXT.turnOn.join("\n"))' "${ROOT}/packages/mindstone-core/dist/index.js")"
TURN_OFF="$(node --input-type=module -e 'const core = await import(process.argv[1]); console.log(core.USERS_AGENTS_TEXT.turnOff.join("\n"))' "${ROOT}/packages/mindstone-core/dist/index.js")"
# Turning on before the stack first starts (the installer's): turnOn without its restart sentence.
TURN_ON_FIRST="$(node --input-type=module -e 'const core = await import(process.argv[1]); console.log(core.USERS_AGENTS_TEXT.turnOnBeforeFirstStart.join("\n"))' "${ROOT}/packages/mindstone-core/dist/index.js")"
[[ "$(wc -l <<<"${TURN_ON}")" -ge 2 && "$(wc -l <<<"${TURN_OFF}")" -ge 2 && "$(wc -l <<<"${TURN_ON_FIRST}")" -ge 2 ]] || { echo "core's turnOn, turnOnBeforeFirstStart and turnOff sentences weren't read" >&2; exit 1; }
RESTART="The gateway restarts once."
# The "what changes" lines a step printed.
says() { sed -n 's/^USERS_AGENTS_SAYS //p' <<<"${out}"; }

# The environment a step sees in the gateway container, with RT standing in for the volume
# (/home/node/.mindstone-agent): the image's paths, and gateway.env's key when KEYS is set (KEYS unset: no variable).
step_env() {
  local rt="$1"
  STEP_ENV=(PATH="${PATH}" HOME="${HOME}" MINDSTONE_AGENT_RUNTIME_DIR="${rt}/runtime" MINDSTONE_AGENT_DATA_DIR="${rt}/data"
    PI_CODING_AGENT_DIR="${rt}/pi-agent" PI_CODING_AGENT_SESSION_DIR="${rt}/pi-sessions"
    MINDSTONE_AGENT_GATEWAY_TOKEN="${GW_TOKEN}" MINDSTONE_ADMIN_TOKEN_SHA256="${ADMIN_SHA}")
  [[ -z "${KEYS+x}" ]] || STEP_ENV+=(MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS="${KEYS}")
}
# check_step RT on|off: `docker compose run --entrypoint node gateway scripts/stack-users-agents.mjs check ...`.
check_step() { step_env "$1"; out="$(cd "${TREE}" && env -i "${STEP_ENV[@]}" node scripts/stack-users-agents.mjs check "$2" 2>&1)" && rc=0 || rc=$?; }
# apply_step RT on|off: `docker compose run gateway node scripts/stack-users-agents.mjs apply ...`, entrypoint first.
apply_step() { step_env "$1"; out="$(env -i "${STEP_ENV[@]}" bash "${TREE}/scripts/docker-gateway-entrypoint.sh" node scripts/stack-users-agents.mjs apply "$2" 2>&1)" && rc=0 || rc=$?; }
answer() { grep -E '^USERS_AGENTS_(OK|REFUSED) ' <<<"${out}" | tail -n 1; }
tree_sum() { if [[ -e "$1" ]]; then (cd "$1" && find . \( -type f -o -type l \) | LC_ALL=C sort | while IFS= read -r f; do if [[ -L "${f}" ]]; then echo "${f} -> $(readlink "${f}")"; else echo "${f} $(shasum -a 256 <"${f}" | cut -c1-64)"; fi; done) | shasum -a 256 | cut -c1-64; else echo none; fi; }
# json FILE EXPRESSION: node evaluates EXPRESSION with c the parsed file; exit 0 when it is true.
json() { node -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.exit(eval(process.argv[2]) ? 0 : 1)' "$1" "$2" 2>/dev/null; }
# audit DATA_DIR EXPRESSION: true when EXPRESSION holds for the audit lines (a, a list of objects).
audit() { [[ -f "$1/admin/audit.jsonl" ]] && node -e 'const a = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => JSON.parse(line)); process.exit(eval(process.argv[2]) ? 0 : 1)' "$1/admin/audit.jsonl" "$2" 2>/dev/null; }
marker_state() { node --input-type=module -e 'const core = await import(process.argv[1]); const r = core.readMultiUserMigrationMarker(process.argv[2]); console.log(r.state === "ok" ? `ok ${r.marker.version} ${Object.keys(r.marker.steps).join(",")}` : r.state)' "${CORE}" "$1" 2>/dev/null || echo error; }

echo "== I1 on =="
RT="${TMP_DIR}/i1"; mkdir -p "${RT}"
KEYS="${KEY}"
check_step "${RT}" on
check I1 "the check passes with the Console's key" '[[ "${rc}" == 0 && "$(answer)" == "USERS_AGENTS_OK "*"\"enabled\":true"* ]]'
check I1 "the check says what turning on changes before the first start: core's turnOnBeforeFirstStart sentences, in order, without the restart sentence" '[[ "$(says)" == "${TURN_ON_FIRST}" && "$(says)" != *"${RESTART}"* ]]'
check I1 "core's turnOnBeforeFirstStart is turnOn's first three sentences, word for word, and turnOn's last is the restart" '[[ "${TURN_ON_FIRST}" == "$(head -n 3 <<<"${TURN_ON}")" && "$(wc -l <<<"${TURN_ON}")" -eq 4 && "$(tail -n 1 <<<"${TURN_ON}")" == "${RESTART}"* ]]'
check I1 "the check writes nothing" '[[ -z "$(ls -A "${RT}")" ]]'
apply_step "${RT}" on
check I1 "the change answers on" '[[ "${rc}" == 0 && "$(answer)" == "USERS_AGENTS_OK "*"\"enabled\":true"*"\"turned_on\""* ]]'
check I1 "the config has Users' agents on and the Console's key (the key the plan counts)" 'json "${RT}/data/config.json" "c.multiUser.enabled === true && JSON.stringify(c.gateway.consoleIdentity.publicKeys) === JSON.stringify([process.env.KEY])"'
check I1 "the migration ran: the marker, version 1, with its steps" '[[ "$(marker_state "${RT}/data")" == "ok 1 defaultStore,approvalsOwner" ]]'
check I1 "one audit line: users_agents_turned_on, source installer, no user, no kid, the cap" 'audit "${RT}/data" "a.length === 1 && a[0].action === \"users_agents_turned_on\" && a[0].source === \"installer\" && a[0].userId === null && a[0].kid === null && a[0].cap === 5 && a[0].migration.version === 1 && typeof a[0].at === \"string\""'
unset KEYS

echo "== I2 off =="
RT="${TMP_DIR}/i2"; mkdir -p "${RT}"
KEYS=""
check_step "${RT}" off
check I2 "the check passes without a key" '[[ "${rc}" == 0 && "$(answer)" == "USERS_AGENTS_OK "*"\"enabled\":false"* ]]'
check I2 "the check says nothing of a change: off is the default on a new volume, so the plan does nothing" '[[ -z "$(says)" ]]'
apply_step "${RT}" off
check I2 "the change answers off" '[[ "${rc}" == 0 && "$(answer)" == "USERS_AGENTS_OK "*"\"enabled\":false"* ]]'
check I2 "the config says off, and has no Console key" 'json "${RT}/data/config.json" "c.multiUser.enabled === false && c.gateway.consoleIdentity === undefined"'
check I2 "no migration marker" '[[ "$(marker_state "${RT}/data")" == absent ]]'
check I2 "no turn-on audit line" '! audit "${RT}/data" "a.some((line) => line.action === \"users_agents_turned_on\")"'
unset KEYS

echo "== I3 refused without a usable key =="
i3n=0
for keys in "(empty)" "(absent)" "ed25519:not-a-key"; do
  RT="${TMP_DIR}/i3-$((++i3n))"; mkdir -p "${RT}"
  case "${keys}" in "(empty)") KEYS="" ;; "(absent)") unset KEYS ;; *) KEYS="${keys}" ;; esac
  check_step "${RT}" on
  check I3 "the check, key ${keys}: core's sentence, exit 1" '[[ "${rc}" == 1 && "$(answer)" == "USERS_AGENTS_REFUSED console_key_missing ${KEY_MISSING}" ]]'
  check I3 "the check, key ${keys}: nothing written" '[[ -z "$(ls -A "${RT}")" ]]'
  check I3 "the check, key ${keys}: says nothing of a change" '[[ -z "$(says)" ]]'
done
RT="${TMP_DIR}/i3-apply"; mkdir -p "${RT}"
KEYS=""
apply_step "${RT}" on
check I3 "the change without a key: core's sentence, exit 1" '[[ "${rc}" == 1 && "$(answer)" == "USERS_AGENTS_REFUSED console_key_missing ${KEY_MISSING}" ]]'
check I3 "the change without a key: the flag isn't on" 'json "${RT}/data/config.json" "!(c.multiUser && c.multiUser.enabled === true)"'
check I3 "the change without a key: no migration marker" '[[ "$(marker_state "${RT}/data")" == absent ]]'
check I3 "the change without a key: the refusal audited as the installer's" 'audit "${RT}/data" "a.length === 1 && a[0].action === \"refused\" && a[0].reason === \"console_key_missing\" && a[0].source === \"installer\""'
unset KEYS

echo "== I4 an existing install: refused, unless a rerun changes nothing =="
# A volume the entrypoint has set up (Users' agents off, the Console's key in the config).
RT="${TMP_DIR}/i4"; mkdir -p "${RT}"
KEYS="${KEY}"
step_env "${RT}"; env -i "${STEP_ENV[@]}" bash "${TREE}/scripts/docker-gateway-entrypoint.sh" true >/dev/null
before="$(tree_sum "${RT}")"
check_step "${RT}" on
check I4 "on on a volume with a config (Users' agents off there): the existing-install sentence, exit 1" '[[ "${rc}" == 1 && -n "${EXISTING}" && "$(answer)" == "USERS_AGENTS_REFUSED existing_install ${EXISTING}" ]]'
check I4 "on on a volume with a config (off there): says nothing of a change" '[[ -z "$(says)" ]]'
check_step "${RT}" off
check I4 "a rerun with the value the config has (off): unchanged, exit 0, saying nothing" '[[ "${rc}" == 0 && "$(answer)" == "USERS_AGENTS_OK "*"\"unchanged\":true"* && -z "$(says)" ]]'
check I4 "the volume is unchanged" '[[ "$(tree_sum "${RT}")" == "${before}" ]]'
# A volume where Users' agents are on (turned on through the entrypoint, as I1).
RT="${TMP_DIR}/i4-on"; mkdir -p "${RT}"
apply_step "${RT}" on
before="$(tree_sum "${RT}")"
check_step "${RT}" on
check I4 "a rerun with the value the config has (on): unchanged, exit 0, saying nothing" '[[ "${rc}" == 0 && "$(answer)" == "USERS_AGENTS_OK "*"\"unchanged\":true"* && -z "$(says)" ]]'
check_step "${RT}" off
check I4 "off on a volume with a config (Users' agents on there): the existing-install sentence, exit 1, saying nothing" '[[ "${rc}" == 1 && "$(answer)" == "USERS_AGENTS_REFUSED existing_install ${EXISTING}" && -z "$(says)" ]]'
check I4 "the volume where they are on is unchanged" '[[ "$(tree_sum "${RT}")" == "${before}" ]]'
# A config that doesn't parse: neither value is planned on it.
RT="${TMP_DIR}/i4-bad"; mkdir -p "${RT}/data"
printf '{ not json\n' >"${RT}/data/config.json"
for value in on off; do
  check_step "${RT}" "${value}"
  check I4 "a config that isn't JSON, ${value}: the existing-install sentence, exit 1" '[[ "${rc}" == 1 && "$(answer)" == "USERS_AGENTS_REFUSED existing_install ${EXISTING}" ]]'
done
RT="${TMP_DIR}/i4-link"; mkdir -p "${RT}/data"
ln -s "${TMP_DIR}/nowhere/config.json" "${RT}/data/config.json"
check_step "${RT}" on
check I4 "a dangling link where the config would be: refused as an existing install" '[[ "${rc}" == 1 && "$(answer)" == "USERS_AGENTS_REFUSED existing_install ${EXISTING}" && -L "${RT}/data/config.json" && ! -e "${TMP_DIR}/nowhere" ]]'
check I4 "the sentence points to the Console's Settings and to mindstone config" '[[ "${EXISTING}" == *"in the Console (Settings, Users'"'"' agents)"* && "${EXISTING}" == *"mindstone config --section multiUser"* && "${EXISTING}" == *"Nothing was changed." ]]'
unset KEYS

# --- install-stack.sh with docker and curl stubbed --------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; mkdir -p "${STUB}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
VOLROOT="${TMP_DIR}/volumes"; mkdir -p "${VOLROOT}"
CONSOLE_SIGNS="${TMP_DIR}/console-signs"
OLD_IMAGE="${TMP_DIR}/old-image"
USERS_DB="${TMP_DIR}/users-db"
INSTALL_OUT="${TMP_DIR}/install-out"
# UNCHECKED: the gateway image's verifier check can't run. APPLY_FAILS: the apply step runs (the entrypoint writes the
# config, then the change), then exits 1.
UNCHECKED="${TMP_DIR}/unchecked"
APPLY_FAILS="${TMP_DIR}/apply-fails"
export CALLS VOLROOT CONSOLE_SIGNS OLD_IMAGE USERS_DB TREE INSTALL_OUT UNCHECKED APPLY_FAILS
cat >"${STUB}/curl" <<'EOF'
#!/usr/bin/env bash
# Only the health checks reach here (the stack's files come from the checkouts): they answer.
echo "curl $*" >>"${CALLS}"
for a in "$@"; do case "${a}" in http://127.0.0.1:*) exit 0 ;; esac; done
exit 22
EOF
cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
# A docker for install-stack.sh: a volume is a folder in VOLROOT (named <volume>), an image is there while the folder
# <volume>.image is; `docker run` and `compose run` of the gateway run the step with this machine's node, against that
# folder, as the installer's containers would.
echo "docker $*" >>"${CALLS}"
env_value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$1"; }
case "$*" in
  info*) exit 0 ;;
  "compose version --short") echo 2.33.1; exit 0 ;;
  "volume inspect "*) [[ -d "${VOLROOT}/$3" ]]; exit $? ;;
  "image inspect -f {{.Id}} "*) echo "Error response from daemon: No such image: $5" >&2; exit 1 ;;
  # Compose's own name (<project>-gateway, built as <volume>.image), or a name compose.override.yml gives (#842).
  "image inspect "*) [[ -d "${VOLROOT}/${3%-gateway}_gateway-runtime.image" || -d "${VOLROOT}/image-${3//[\/:]/_}" ]]; exit $? ;;
  "ps "*) exit 0 ;;
esac
if [[ "$1" == run ]]; then
  # A read of the volume: the image's node, the volume read-only at /v, no network, the script on stdin.
  [[ "$*" == *" --network none "* && "$*" == *" --entrypoint node "* && "$*" == *":/v:ro "* && "${@: -1}" == "-" ]] || { echo "stub: unexpected docker run: $*" >&2; exit 1; }
  vol=""; for a in "$@"; do case "${a}" in *:/v:ro) vol="${a%%:/v:ro}" ;; esac; done
  script="$(cat)"
  exec env -i PATH="${PATH}" node -e "${script//\/v\//${VOLROOT}/${vol}/}"
fi
[[ "$1" == compose ]] || exit 0
dir=""; prev=""
for a in "$@"; do [[ "${prev}" != "--project-directory" ]] || dir="${a}"; prev="${a}"; done
project="$(env_value "${dir}/.env" COMPOSE_PROJECT_NAME)"
rt="${VOLROOT}/${project}_gateway-runtime"
# A gateway image: line in compose.override.yml (#842): the resolved config names it, and the build makes that image.
override_image=""
[[ ! -f "${dir}/compose.override.yml" ]] || override_image="$(sed -n 's/^ *image: *//p' "${dir}/compose.override.yml" | head -n 1)"
# The gateway container's environment: the image's paths with the volume's folder, gateway.env, then each `run -e`
# (which wins over gateway.env, as in Compose: env sets them in order, so the last one stands).
gw_env=(PATH="${PATH}" HOME="${HOME}" MINDSTONE_AGENT_RUNTIME_DIR="${rt}/runtime" MINDSTONE_AGENT_DATA_DIR="${rt}/data" PI_CODING_AGENT_DIR="${rt}/pi-agent" PI_CODING_AGENT_SESSION_DIR="${rt}/pi-sessions")
while IFS= read -r line; do [[ ! "${line}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || gw_env+=("${line}"); done <"${dir}/gateway.env" 2>/dev/null || true
prev=""
for a in "$@"; do [[ "${prev}" != "-e" ]] || gw_env+=("${a}"); prev="${a}"; done
case "$*" in
  *" build") if [[ -n "${override_image}" ]]; then mkdir -p "${VOLROOT}/image-${override_image//[\/:]/_}"; else mkdir -p "${rt}.image"; fi; exit 0 ;;
  # The resolved config, as Compose prints it (two spaces a level): the gateway's image: when the override names one.
  *" config --format json --no-env-resolution" | *" config --no-env-resolution --format json")
    [[ -n "${override_image}" ]] || exit 0
    printf '{\n  "services": {\n    "gateway": {\n      "image": "%s"\n    }\n  }\n}\n' "${override_image}"
    exit 0 ;;
  # `compose run` makes the service's volumes.
  *" run --rm --no-deps -T --entrypoint node gateway -") mkdir -p "${rt}"; [[ ! -e "${UNCHECKED}" ]] || exit 1; script="$(cat)"; cd "${TREE}" && exec env -i PATH="${PATH}" node -e "${script}" ;;
  *" run --rm --no-deps -T --entrypoint node console -")
    if [[ -e "${CONSOLE_SIGNS}" ]]; then printf 'PUBLIC_KEY=%s\nKEY_ID=%s\n' "${KEY}" "${KEY_ID}"; else echo NO_SIGNER; fi
    exit 0 ;;
  # OLD_IMAGE: an image older than the option (no step script), as node answers for a missing file.
  *" run --rm --no-deps "*"-T --entrypoint node gateway scripts/stack-users-agents.mjs "*)
    mkdir -p "${rt}"
    if [[ -e "${OLD_IMAGE}" ]]; then echo "Error: Cannot find module '/workspace/MindStone-Agent/scripts/stack-users-agents.mjs'" >&2; exit 1; fi
    # Where the step ran, in the installer's own output (both append to it), so a row can order what it printed.
    echo "STUB: the check step runs" >>"${INSTALL_OUT}"
    cd "${TREE}" && exec env -i "${gw_env[@]}" node "${@: -3}" ;;
  *" run --rm --no-deps "*"-T gateway node scripts/stack-users-agents.mjs "*)
    mkdir -p "${rt}"
    echo "STUB: the apply step runs" >>"${INSTALL_OUT}"
    if [[ -e "${OLD_IMAGE}" ]]; then echo "Error: Cannot find module '/workspace/MindStone-Agent/scripts/stack-users-agents.mjs'" >&2; exit 1; fi
    if [[ -e "${APPLY_FAILS}" ]]; then env -i "${gw_env[@]}" bash "${TREE}/scripts/docker-gateway-entrypoint.sh" "${@: -4}"; exit 1; fi
    exec env -i "${gw_env[@]}" bash "${TREE}/scripts/docker-gateway-entrypoint.sh" "${@: -4}" ;;
  # The Console's accounts: none until the installer creates its admin, which the Console makes ADMIN.
  *mongosh*"findOne({ email:"*) if [[ -s "${USERS_DB}" ]]; then echo "OK:ADMIN"; else echo "OK:none"; fi; exit 0 ;;
  *mongosh*"countDocuments("*) echo "OK:0"; exit 0 ;;
  *" exec -T console npm run --silent create-user -- "*) IFS= read -r _; echo admin >"${USERS_DB}"; echo "User created successfully!"; exit 0 ;;
esac
exit 0
EOF
for tool in launchctl systemctl loginctl; do printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/${tool}"; done
chmod +x "${STUB}"/*
# A Console checkout: the files the installer reads, and the signer's marker.
CON="${TMP_DIR}/console"; mkdir -p "${CON}/mindstone" "${CON}/packages/api/markers"
printf 'FROM scratch\n' >"${CON}/Dockerfile"
printf 'version: 1.2.8\n' >"${CON}/mindstone/librechat.yaml"
printf 'CREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nMINDSTONE_IDENTITY_SIGNING_KEY=\n' >"${CON}/mindstone/.env.example"
printf 'This release of the Console signs forwarded identity.\n' >"${CON}/packages/api/markers/signed-identity-signer-v1"
# install DIR PROJECT ARGS...: the installer from TREE, building TREE and the Console checkout; sets out and rc.
# --no-agent-sandboxes (#396, plan v2.2 2.24) on every run but an --uninstall (which takes no such flag): Users' agents
# on the shared stack are what this smoke checks.
install() {
  local dir="$1" project="$2" agent_flag=(--no-agent-sandboxes) a; shift 2
  for a in "$@"; do [[ "${a}" != --uninstall ]] || agent_flag=(); done
  : >"${CALLS}"; : >"${USERS_DB}"; : >"${INSTALL_OUT}"
  # Appended, as the stub's step markers are, so the file keeps the order things happened in.
  PATH="${STUB}:${PATH}" MINDSTONE_PROJECT="${project}" bash "${TREE}/install-stack.sh" --dir "${dir}" --source "${TREE}" --console-source "${CON}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" ${agent_flag[@]+"${agent_flag[@]}"} "$@" >>"${INSTALL_OUT}" 2>&1 </dev/null && rc=0 || rc=$?
  out="$(cat "${INSTALL_OUT}")"
}
started() { grep -qE "compose .* up( |$)" "${CALLS}"; }
# in_order TEXT...: each text is in the installer's output, each after the one before (its first line after it).
in_order() { node -e 'const t = require("fs").readFileSync(process.argv[1], "utf8"); let at = -1; for (const s of process.argv.slice(2)) { const i = t.indexOf(s, at + 1); if (i <= at) process.exit(1); at = i; }' "${INSTALL_OUT}" "$@"; }
# shown FLAG SENTENCES: the installer showed what FLAG changes, every sentence, after the check and before the apply.
shown() {
  local args=("STUB: the check step runs" "What --users-agents $1 changes:") line
  while IFS= read -r line; do args+=("  ${line}"); done <<<"$2"
  in_order "${args[@]}" "STUB: the apply step runs"
}
# shown_none: no "what changes" text at all (neither turnOn nor turnOff, nor the heading).
shown_none() { [[ "${out}" != *"What --users-agents"* &&"${out}" != *"$(head -n 1 <<<"${TURN_ON}")"* && "${out}" != *"$(head -n 1 <<<"${TURN_OFF}")"* ]]; }

echo "== I5 the option =="
install "${TMP_DIR}/i5a" ua5 --users-agents maybe
check I5 "--users-agents maybe: refused (on or off only), nothing made" '[[ "${rc}" == 1 && "${out}" == *"--users-agents takes on or off"* && ! -e "${TMP_DIR}/i5a" && ! -s "${CALLS}" ]]'
install "${TMP_DIR}/i5b" ua5 --users-agents
check I5 "--users-agents with no value: refused" '[[ "${rc}" == 1 && "${out}" == *"--users-agents takes on or off"* && ! -e "${TMP_DIR}/i5b" ]]'
install "${TMP_DIR}/i5c" ua5 --users-agents on --uninstall
check I5 "--users-agents with --uninstall: refused, nothing made" '[[ "${rc}" == 1 && "${out}" == *"--users-agents is for installing, not with --uninstall."* && ! -e "${TMP_DIR}/i5c" && ! -s "${CALLS}" ]]'
out="$(bash "${TREE}/install-stack.sh" --help 2>&1)" || true
check I5 "--help names the option" '[[ "${out}" == *"--users-agents on|off Users'"'"' agents"* ]]'

echo "== I6 install-stack.sh on a volume that holds a config =="
mkdir -p "${VOLROOT}/ua6_gateway-runtime/data" "${VOLROOT}/ua6_gateway-runtime.image"
printf '{}\n' >"${VOLROOT}/ua6_gateway-runtime/data/config.json"
before="$(tree_sum "${VOLROOT}/ua6_gateway-runtime")"
install "${TMP_DIR}/i6" ua6 --users-agents on
check I6 "refused with the existing-install sentence" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: ${EXISTING}"* ]]'
check I6 "a refusal says nothing of a change" 'shown_none'
check I6 "before anything is written: no install folder, no build, nothing started, the volume unchanged" '[[ ! -e "${TMP_DIR}/i6" ]] && ! grep -qE "compose .* (build|run|up)( |$)" "${CALLS}" &&[[ "$(tree_sum "${VOLROOT}/ua6_gateway-runtime")" == "${before}" ]]'

echo "== I7 install-stack.sh, a fresh install, a Console that signs =="
: >"${CONSOLE_SIGNS}"
install "${TMP_DIR}/i7" ua7 --users-agents on
RT="${VOLROOT}/ua7_gateway-runtime"
check I7 "the install finishes" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents: on (--users-agents"* ]]'
check I7 "the check, then the change, then the stack starts" 'node -e '"'"'const t = require("fs").readFileSync(process.argv[1], "utf8"); const at = (s) => t.indexOf(s); const c = at("--entrypoint node gateway scripts/stack-users-agents.mjs check on"), a = at("-T gateway node scripts/stack-users-agents.mjs apply on"), u = at(" up -d"); process.exit(c >= 0 && a > c && u > a ? 0 : 1)'"'"' "${CALLS}"'
check I7 "it says what turning on changes (core's turnOnBeforeFirstStart sentences, in order) after the check and before the apply step runs, and no restart" 'shown on "${TURN_ON_FIRST}" && [[ "${out}" != *"${RESTART}"* ]]'
check I7 "the volume's config: on, with the Console's key" 'json "${RT}/data/config.json" "c.multiUser.enabled === true && JSON.stringify(c.gateway.consoleIdentity.publicKeys) === JSON.stringify([process.env.KEY])"'
check I7 "the migration ran, and the installer's audit line" '[[ "$(marker_state "${RT}/data")" == "ok 1 defaultStore,approvalsOwner" ]] && audit "${RT}/data" "a.length === 1 && a[0].action === \"users_agents_turned_on\" && a[0].source === \"installer\""'
rm -f "${CONSOLE_SIGNS}"

echo "== I8 install-stack.sh, a fresh install, a Console that can't sign =="
install "${TMP_DIR}/i8" ua8 --users-agents on
RT="${VOLROOT}/ua8_gateway-runtime"
check I8 "refused with core's sentence" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: ${KEY_MISSING}"* ]]'
check I8 "a refusal says nothing of a change" 'shown_none'
check I8 "nothing started, and the change didn't run" '! started && ! grep -q "stack-users-agents.mjs apply" "${CALLS}"'
check I8 "nothing written to the volume (no config)" '[[ ! -e "${RT}/data/config.json" ]]'
check I8 "the stack's files put back (the rollback ran)" '[[ "${out}" == *"Nothing was stopped or started"* && ! -e "${TMP_DIR}/i8/compose.yml" ]]'

echo "== I9 install-stack.sh, a gateway image older than the option =="
: >"${CONSOLE_SIGNS}"; : >"${OLD_IMAGE}"
install "${TMP_DIR}/i9" ua9 --users-agents on
RT="${VOLROOT}/ua9_gateway-runtime"
check I9 "an image without the step: the run stops and says why" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: the MindStone-Agent image just built couldn'"'"'t set Users'"'"' agents"* && "${out}" == *"Cannot find module"* ]]'
check I9 "nothing started, nothing written to the volume" '! started && [[ ! -e "${RT}/data/config.json" ]]'
check I9 "a run that stops says nothing of a change" 'shown_none'
rm -f "${CONSOLE_SIGNS}" "${OLD_IMAGE}"

echo "== I10 install-stack.sh --users-agents off, a fresh install =="
: >"${CONSOLE_SIGNS}"
install "${TMP_DIR}/i10" ua10 --users-agents off
RT="${VOLROOT}/ua10_gateway-runtime"
check I10 "the install finishes" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents: off (--users-agents"* ]]'
check I10 "it says nothing of a change: off is the default on a new install, so the plan does nothing" 'shown_none && grep -q "stack-users-agents.mjs apply off" "${CALLS}"'
check I10 "the volume's config says off" 'json "${RT}/data/config.json" "c.multiUser.enabled === false"'
rm -f "${CONSOLE_SIGNS}"

echo "== I11 install-stack.sh, a volume with a config and no image to read it with =="
# The early read can't tell (no gateway image yet), so it is the check in the image just built that refuses.
mkdir -p "${VOLROOT}/ua11_gateway-runtime/data"
printf '{}\n' >"${VOLROOT}/ua11_gateway-runtime/data/config.json"
before="$(tree_sum "${VOLROOT}/ua11_gateway-runtime")"
: >"${CONSOLE_SIGNS}"
install "${TMP_DIR}/i11" ua11 --users-agents on
check I11 "refused by the check in the image just built, with the existing-install sentence" '[[ "${rc}" == 1 && "${out}" == *"STUB: the check step runs"* && "${out}" == *"--users-agents on: ${EXISTING}"* ]]'
check I11 "the change didn't run, nothing started, the volume unchanged, the stack's files put back" '! grep -q "stack-users-agents.mjs apply" "${CALLS}" && ! started && [[ "$(tree_sum "${VOLROOT}/ua11_gateway-runtime")" == "${before}" && "${out}" == *"Nothing was stopped or started"* ]]'
check I11 "a refusal says nothing of a change" 'shown_none'
rm -f "${CONSOLE_SIGNS}"

echo "== I12 install-stack.sh, refused, on an install whose gateway.env already holds a key =="
# First an install without the option, with a Console that signs: gateway.env gets the Console's key.
: >"${CONSOLE_SIGNS}"
install "${TMP_DIR}/i12" ua12
check I12 "the install without the option finishes, and gateway.env holds the Console's key" '[[ "${rc}" == 0 ]] && grep -qxF "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=${KEY}" "${TMP_DIR}/i12/gateway.env"'
rm -f "${CONSOLE_SIGNS}"
env_before="$(shasum -a 256 <"${TMP_DIR}/i12/gateway.env" | cut -c1-64)"
# Then --users-agents on with a Console that can't sign (this run's key is none): refused at the check, as I8.
install "${TMP_DIR}/i12" ua12 --users-agents on
check I12 "the run with --users-agents on is refused with core's sentence, nothing started" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: ${KEY_MISSING}"* ]] && ! started'
check I12 "the refused run leaves gateway.env as it was, byte for byte (still the earlier key)" '[[ "$(shasum -a 256 <"${TMP_DIR}/i12/gateway.env" | cut -c1-64)" == "${env_before}" ]] && grep -qxF "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=${KEY}" "${TMP_DIR}/i12/gateway.env"'

echo "== I13 install-stack.sh --users-agents on again, where Users' agents are on (a rerun) =="
: >"${CONSOLE_SIGNS}"
RT="${VOLROOT}/ua7_gateway-runtime"
before="$(tree_sum "${RT}")"
install "${TMP_DIR}/i7" ua7 --users-agents on
check I13 "a rerun with the same value goes ahead: the install finishes and says Users' agents are already on" '[[ "${rc}" == 0 && "${out}" == *"Users'"'"' agents are already on here (--users-agents), so nothing was changed."* ]] && started'
check I13 "the check runs and the change doesn't (unchanged), and it says nothing of a change" 'grep -q "stack-users-agents.mjs check on" "${CALLS}" && ! grep -q "stack-users-agents.mjs apply" "${CALLS}" && shown_none'
check I13 "the volume is unchanged: no audit line written, the config as it was" '[[ "$(tree_sum "${RT}")" == "${before}" ]] && audit "${RT}/data" "a.length === 1"'
install "${TMP_DIR}/i7" ua7 --users-agents off
check I13 "the other value there is still refused with the existing-install sentence, before anything is built" '[[ "${rc}" == 1 && "${out}" == *"--users-agents off: ${EXISTING}"* ]] && ! grep -qE "compose .* (build|run|up)( |$)" "${CALLS}" && [[ "$(tree_sum "${RT}")" == "${before}" ]]'
rm -f "${CONSOLE_SIGNS}"

echo "== I14 install-stack.sh --users-agents on, an apply that fails after the entrypoint wrote the config =="
: >"${CONSOLE_SIGNS}"; : >"${APPLY_FAILS}"
install "${TMP_DIR}/i14" ua14 --users-agents on
check I14 "the run stops, naming what the volume now holds (Users' agents read as on) and how the next run starts with it, in the apply's own sentence (not an older image's)" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: the change didn'"'"'t finish in the MindStone-Agent image just built (docker compose run gateway exited 1): "* && "${out}" != *"it may be older than this option"* &&"${out}" == *"The gateway'"'"'s data volume may now hold a config, with Users'"'"' agents read as on; a run of the installer without --users-agents starts with it."* ]]'
check I14 "nothing started" '! started'
rm -f "${CONSOLE_SIGNS}" "${APPLY_FAILS}"

echo "== I15 install-stack.sh --users-agents on, the verifier check can't run (so no Console key) =="
: >"${CONSOLE_SIGNS}"; : >"${UNCHECKED}"
install "${TMP_DIR}/i15" ua15 --users-agents on
RT="${VOLROOT}/ua15_gateway-runtime"
check I15 "refused with its own sentence, not core's no-key one" '[[ "${rc}" == 1 && "${out}" == *"--users-agents on: the MindStone-Agent image just built couldn'"'"'t be checked for signed identity, so no Console key was set up. Run this again."* && "${out}" != *"${KEY_MISSING}"* ]]'
check I15 "before the step: the check didn't run, nothing started, nothing written to the volume, nothing said of a change" '! grep -q "stack-users-agents.mjs" "${CALLS}" && ! started && [[ ! -e "${RT}/data/config.json" ]] && shown_none'
rm -f "${CONSOLE_SIGNS}" "${UNCHECKED}"

echo "== I16 install-stack.sh --users-agents off, a kept install whose .env was saved with a byte order mark and CRLF =="
# The kept install: installed with --users-agents on and a Console that signs, so its volume's config says on.
: >"${CONSOLE_SIGNS}"
I16="${TMP_DIR}/i16"
install "${I16}" ua16 --users-agents on
check I16 "the kept install finishes, with Users' agents on in its volume" '[[ "${rc}" == 0 ]] && json "${VOLROOT}/ua16_gateway-runtime/data/config.json" "c.multiUser.enabled === true"'
# Then .env saved by hand in an editor that writes a byte order mark and CRLF line endings, and compose.yml and
# librechat.yaml as an earlier release had them (this run's come from the checkouts). The gateway image is gone, so the
# early read can't tell what the volume holds, and the check in the image just built is what refuses.
{ printf '\357\273\277'; awk '{ printf "%s\r\n", $0 }' "${I16}/.env"; } >"${I16}/.env.edited"
chmod 600 "${I16}/.env.edited"
mv -f "${I16}/.env.edited" "${I16}/.env"
printf '# as an earlier release had it\n' >>"${I16}/compose.yml"
printf '# as an earlier release had it\n' >>"${I16}/librechat.yaml"
rm -rf "${VOLROOT}/ua16_gateway-runtime.image"
# The refused run records the fresh-install decision its --no-agent-sandboxes makes on a state it can't read (#396,
# plan v2.2 2.24 C4): .env is put back as it was, plus that one line, and the message says so.
{ cat "${I16}/.env"; printf 'MINDSTONE_AGENT_SANDBOXES_FRESH=shared\n'; } >"${TMP_DIR}/i16-env-expected"
three_sums() { (cd "${I16}" && shasum -a 256 gateway.env compose.yml librechat.yaml); }
three_before="$(three_sums)"
vol_before="$(tree_sum "${VOLROOT}/ua16_gateway-runtime")"
bom="$(head -c 3 "${I16}/.env" | od -An -tx1 | tr -d ' \n')"
crlf_lines="$(grep -c $'\r$' "${I16}/.env" || true)"
all_lines="$(wc -l <"${I16}/.env" | tr -d ' ')"
check I16 "the hand-saved .env starts with a byte order mark and ends every line with CRLF" '[[ "${bom}" == efbbbf && "${all_lines}" -gt 0 && "${crlf_lines}" == "${all_lines}" ]]'
# Rerun with --users-agents off. The refs and Ollama's address are given on the command line: a value read from a
# CRLF .env ends in a carriage return, which the ref and URL checks refuse before anything is written, so without them
# the run would stop there and never reach the fetch.
install "${I16}" ua16 --users-agents off --ref main --console-ref main --ollama-url "http://host.docker.internal:11434/v1"
check I16 "--users-agents off is refused by the check in the image just built, with the existing-install sentence; the change doesn't run and nothing starts" '[[ "${rc}" == 1 && "${out}" == *"STUB: the check step runs"* && "${out}" == *"--users-agents off: ${EXISTING}"* ]] && ! grep -q "stack-users-agents.mjs apply" "${CALLS}" && ! started'
check I16 ".env (its byte order mark and CRLF included), gateway.env, compose.yml and librechat.yaml are byte for byte as they were, but for the fresh-install record .env gains, which the message names" 'cmp -s "${TMP_DIR}/i16-env-expected" "${I16}/.env" && [[ "$(three_sums)" == "${three_before}" && "${out}" == *"(except MINDSTONE_AGENT_SANDBOXES_FRESH=shared, kept in .env so the next run sets up the same)"* ]]'
check I16 "the volume is unchanged" '[[ "$(tree_sum "${VOLROOT}/ua16_gateway-runtime")" == "${vol_before}" ]]'
rm -f "${CONSOLE_SIGNS}"

echo "== I17 an install whose compose.override.yml names the gateway's image, read after the build (#842) =="
# As a user gets there: an install, then an image: for the gateway in compose.override.yml, then the stack taken down
# with its local images (and, for the off case, its volumes), then the installer again. The verifier check can't run,
# so Users' agents are read after the build, with the image just built: the override's name. Compose's own name,
# <project>-gateway, is taken off with the old images and not built again.
GW_IMAGE="registry.example.com/team/mindstone-gateway:842"
GW_IMAGE_DIR="${VOLROOT}/image-registry.example.com_team_mindstone-gateway_842"
: >"${CONSOLE_SIGNS}"
install "${TMP_DIR}/i17" ua17
check I17 "the first install finishes" '[[ "${rc}" == 0 ]]'
printf 'services:\n  gateway:\n    image: %s\n' "${GW_IMAGE}" >"${TMP_DIR}/i17/compose.override.yml"
# docker compose down -v --rmi local: the volumes and the local images go.
rm -rf "${VOLROOT}/ua17_gateway-runtime" "${VOLROOT}/ua17_gateway-runtime.image"
: >"${UNCHECKED}"
install "${TMP_DIR}/i17" ua17
check I17 "the trigger holds: the override's image was built, and Compose's own name was not" '[[ -d "${GW_IMAGE_DIR}" && ! -e "${VOLROOT}/ua17_gateway-runtime.image" ]]'
check I17 "Users' agents read as off with the override's image, so the install goes ahead (no key) and starts; never refused as unreadable" '[[ "${rc}" == 0 ]] && grep -qF -- "docker run --rm -i --network none --entrypoint node -v ua17_gateway-runtime:/v:ro ${GW_IMAGE} -" "${CALLS}" && started && [[ "${out}" != *"couldn'"'"'t be read from the gateway'"'"'s config.json"* ]]'
rm -f "${UNCHECKED}"
# The on case: an install with Users' agents on, then the override, then docker compose down --rmi local (the volume,
# with its config, stays). Its own build makes the override's image again (the first case's is removed first).
install "${TMP_DIR}/i17b" ua17b --users-agents on
check I17 "the first install with Users' agents on finishes" '[[ "${rc}" == 0 && -f "${VOLROOT}/ua17b_gateway-runtime/data/config.json" ]]'
printf 'services:\n  gateway:\n    image: %s\n' "${GW_IMAGE}" >"${TMP_DIR}/i17b/compose.override.yml"
rm -rf "${VOLROOT}/ua17b_gateway-runtime.image" "${GW_IMAGE_DIR}"
: >"${UNCHECKED}"
install "${TMP_DIR}/i17b" ua17b
check I17 "Users' agents read as on with the override's image: refused with the on sentence, not as unreadable, and nothing starts" '[[ "${rc}" == 1 && "${out}" == *"The MindStone-Agent image just built couldn'"'"'t be checked for signed identity (docker compose run gateway failed; see above), which Users'"'"' agents need."* && "${out}" != *"couldn'"'"'t be read from the gateway'"'"'s config.json"* ]] && grep -qF -- "docker run --rm -i --network none --entrypoint node -v ua17b_gateway-runtime:/v:ro ${GW_IMAGE} -" "${CALLS}" && [[ -d "${GW_IMAGE_DIR}" && ! -e "${VOLROOT}/ua17b_gateway-runtime.image" ]] && ! started'
rm -f "${CONSOLE_SIGNS}" "${UNCHECKED}"

completed=1
if [[ "${FAILED}" -gt 0 ]]; then echo "Installer users agents smoke test failed: ${FAILED} check(s)."; exit 1; fi
echo "Installer users agents smoke test passed."
