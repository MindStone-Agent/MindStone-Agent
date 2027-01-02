#!/usr/bin/env bash
# install-stack.sh, the gateway's Docker entrypoint and the doctor setting up signed identity (#394,
# docs/gateway/SIGNED_IDENTITY.md), with docker, curl and git stubbed as in smoke-install-ports.sh. The stub runs the
# installer's own scripts for the Console image and the gateway's data volume with this machine's node: /app/ is the
# Console tree being installed, /v/ a folder standing in for the volume. Nothing starts a container or calls a model.
#   (fresh)   a new install: console.env gets a signing key, gateway.env its public key; build, derive, up in order
#   (secrets) the private key is never in the installer's output, .env, gateway.env, the docker calls, the entrypoint's
#             output or the doctor's
#   (match)   the entrypoint's config verifies a request signed with console.env's key, and only that key
#   (rerun)   a re-run keeps the key        (upgrade) an install made by v0.3.9-beta's installer gets a key, and keeps
#                                                     its other secrets
#   (rotate)  the key's line deleted and the installer run again: a new pair, the old key refused
#   (older)   a Console without the signer's marker installs with no key, says so, and its chat is trusted as before;
#             a Console downgraded behind a key loses the key at the gateway's next start
#   (guard)   with Users' agents on, a gateway ref without the marker is refused (--ref, MINDSTONE_REF, --source); with
#             them off, it installs; a ref with the marker installs either way
#   (count)   a signing key that couldn't be made stops the run at the secrets count, before the build
#   (entry)   the entrypoint sets one or two keys, removes them when the variable is empty, leaves them when it is
#             absent, and refuses a malformed value without showing it
#   (doctor)  the doctor's identity.consoleKey line for each case
#   (lockout) with Users' agents on, a Console that can't sign is refused before the build (checkout, clone) or, from its
#             image, before anything stops or starts; an install whose Console signs isn't; with them off it proceeds
#   (readme)  every bash block of README B5 step 7, to the section's Check (a source install's key, its rotation, and
#             step 8's switch for Users' agents, its audit line and its gateway restart), run as written, while
#             config.json keeps the gateway port the CLI checks health on; the step's block count must
#             be the number of blocks this group runs, so a block added or removed fails the group, saying which
#   (copyback): a file that can't be put back leaves no part-written file, doesn't stop the rest, and its copies are kept
#   (stop) (unchecked): a half-failed build, a crash, an interrupt, a gateway check that can't run: all put back
#   (prebuild) a stop after the stack's files are fetched and before the build (the images unreadable, the secrets
#             count, a TERM, a download that fails, a crash) puts back .env (byte for byte), compose.yml, librechat.yaml
#             and console.env.example with their modes, and no docker writes; that rollback runs to its end through a
#             TERM, says "as they were" only when every file is back, and a crash still exits non-zero; a stop after the
#             stack starts, or an up that fails, keeps the run's files (#590)
#   (clone) (fork) (verifier) (flag) (rollback): a cloned Console checked before anything is written; a git-URL Console
#             and the gateway image checked after the build; a refusal after the build puts back the stack's images
#             and .env; Users' agents read as on, off, or unreadable with the reason
# CONSOLE_GIT_DIR=<a mindstone-console clone>: the Console trees come from its refs (CONSOLE_OLD_REF, default
# origin/main; CONSOLE_NEW_REF, default origin/feat/394-console-signing) instead of made-up ones.
# INSTALLER (default install-stack.sh), ENTRYPOINT_ROOT (a folder with scripts/docker-gateway-entrypoint.sh, env.sh
# and init-runtime.sh; default this checkout) and README_FILE run other copies (the mutation check does). SMOKE_ROOT
# (default the checkout this file is in) is the checkout a copy of this file runs against (the mutation check's copies).
# Exit 0: passed. Exit 2: SKIP, a port it needs is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="${SMOKE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
ENTRYPOINT_ROOT="${ENTRYPOINT_ROOT:-${ROOT}}"
README_FILE="${README_FILE:-${ROOT}/README.md}"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-signing-key.XXXXXX")" && pwd -P)"
# The run's status survives the cleanup, and a run that stops before its last line (an unbound variable, which bash
# 3.2 reports to an EXIT trap as status 0) fails: only reaching the end sets `completed`.
completed=""
cleanup() {
  local status=$?
  # The (readme) group's gateway, if it is still running: stopped by the CLI, by the PID its own start recorded in
  # this run's checkout.
  if [[ -s "${TMP_DIR}/readme/checkout/.runtime/mindstone/gateway/gateway.pid" && -x "${TMP_DIR}/readme/bin/mindstone" ]]; then
    HOME="${TMP_DIR}/readme/home" "${TMP_DIR}/readme/bin/mindstone" gateway stop --force >/dev/null 2>&1 || true
  fi
  rm -rf "${TMP_DIR}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the smoke stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT
# SMOKE_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if [[ "${SMOKE_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${SMOKE_SELFTEST_NOT_SET}"; fi
cd "${ROOT}"

FAILED=0
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1"
  FAILED=$((FAILED + 1))
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
CPORT=$((BASE + 11))
GPORT=$((BASE + 12))
# A port a refused run asks for, which must not reach .env.
OTHER_PORT=$((BASE + 13))
# The (readme) group's gateway, which README B5 step 8's block restarts.
README_GPORT=$((BASE + 14))
for port in "${CPORT}" "${GPORT}" "${OTHER_PORT}" "${README_GPORT}"; do
  if in_use "${port}"; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; completed=1; exit 2; fi
done
[[ -f packages/mindstone-gateway/dist/identity-signature.js && -f packages/mindstone-core/dist/index.js ]] || { echo "Build first: npm run build:mindstone" >&2; exit 1; }

# --- Stand-ins -------------------------------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; mkdir -p "${STUB}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
PS_OUT="${TMP_DIR}/ps-out"; : >"${PS_OUT}"
USERS_DB="${TMP_DIR}/users-db"; : >"${USERS_DB}"
VOLUMES="${TMP_DIR}/volumes"; : >"${VOLUMES}"
IMAGES="${TMP_DIR}/images"; : >"${IMAGES}"
VOLROOT="${TMP_DIR}/volume-data"; mkdir -p "${VOLROOT}"
GH="${TMP_DIR}/github"; mkdir -p "${GH}"
NETDOWN="${TMP_DIR}/netdown"
# While this file exists, the derive step runs without console.env (the Console image gets no key).
DERIVE_NO_ENV="${TMP_DIR}/derive-no-env"
# While this file exists, the derive step answers NO_SIGNER whatever the Console tree holds (an image that can't sign).
DERIVE_NO_SIGNER="${TMP_DIR}/derive-no-signer"
IMAGE_IDS="${TMP_DIR}/image-ids"; : >"${IMAGE_IDS}"
# Switches for the stubs (each a file that exists or not).
CONFIG_IMAGES_EMPTY="${TMP_DIR}/config-images-empty"; BUILD_HALF_FAIL="${TMP_DIR}/build-half-fail"
CONFIG_JSON_COMPACT="${TMP_DIR}/config-json-compact"; CONFIG_IMAGES_GATEWAY_FIRST="${TMP_DIR}/config-images-gateway-first"
# Image tags (one per line) whose `docker tag` fails (the image it should name is gone), whose `docker tag` exits 0 but
# changes nothing, and whose `docker image rm` changes nothing.
TAG_FAIL="${TMP_DIR}/tag-fail"; TAG_NOOP="${TMP_DIR}/tag-noop"; RM_FAIL="${TMP_DIR}/rm-fail"
# INSPECT_DAEMON_ERR: docker image inspect -f, tag and image rm fail as with a daemon that doesn't answer (exit 1, as
# "No such image" does); INSPECT_ERR_AFTER_BUILD sets it at the end of a build. TERM_AT_TAG: the first docker tag sends
# the installer a TERM first, INT_AT_TAG an INT (Ctrl-C). CONFIG_JSON_FAIL: `config --format json` exits 1 (a Compose without the flags).
# CONFIG_IMAGES_SUBSTRING: `config --images gateway` lists <project>-gateway-x, not <project>-gateway.
INSPECT_DAEMON_ERR="${TMP_DIR}/inspect-daemon-err"; INSPECT_ERR_AFTER_BUILD="${TMP_DIR}/inspect-err-after-build"
TERM_AT_TAG="${TMP_DIR}/term-at-tag"; INT_AT_TAG="${TMP_DIR}/int-at-tag"; CONFIG_JSON_FAIL="${TMP_DIR}/config-json-fail"; CONFIG_IMAGES_SUBSTRING="${TMP_DIR}/config-images-substring"
CRASH_AFTER_BUILD="${TMP_DIR}/crash-after-build"; MKTEMP_FAIL_GATEWAY_ENV="${TMP_DIR}/mktemp-fail-gateway-env"
GATEWAY_CHECK_FAIL="${TMP_DIR}/gateway-check-fail"; INT_AT_CHECK="${TMP_DIR}/int-at-check"
INSTALLER_PID_FILE="${TMP_DIR}/installer-pid"; DERIVE_ODD="${TMP_DIR}/derive-odd"; CP_FAIL_LIBRECHAT="${TMP_DIR}/cp-fail-librechat"
# TERM_AT_CONFIG: the next `config --format json` (just before the images are recorded, after the fetch) sends the
# installer a TERM. CREATE_USER_FAIL: the Console's create-user fails (a stop after the stack has started).
TERM_AT_CONFIG="${TMP_DIR}/term-at-config"; CREATE_USER_FAIL="${TMP_DIR}/create-user-fail"
# TERM_AT_COPYBACK: the file rollback's copy-back of librechat.yaml sends the installer a TERM first.
# CP_FAIL_FETCH_LIBRECHAT: the fetch of librechat.yaml from a local Console tree fails (a download that fails).
# UP_FAIL: `docker compose up -d --remove-orphans` fails (a stack that may be half started).
TERM_AT_COPYBACK="${TMP_DIR}/term-at-copyback"; CP_FAIL_FETCH_LIBRECHAT="${TMP_DIR}/cp-fail-fetch-librechat"; UP_FAIL="${TMP_DIR}/up-fail"
OLD_GATEWAY_TREE="${TMP_DIR}/old-gateway-image"; mkdir -p "${OLD_GATEWAY_TREE}"
# The tree a stubbed `git fetch` of the Console puts in the installer's clone (CLONE_FROM, set per run).
export CALLS PS_OUT USERS_DB VOLUMES IMAGES VOLROOT GH NETDOWN DERIVE_NO_ENV DERIVE_NO_SIGNER IMAGE_IDS OLD_GATEWAY_TREE
export CONFIG_JSON_COMPACT CONFIG_IMAGES_GATEWAY_FIRST TAG_FAIL TAG_NOOP RM_FAIL
export INSPECT_DAEMON_ERR INSPECT_ERR_AFTER_BUILD TERM_AT_TAG INT_AT_TAG CONFIG_JSON_FAIL CONFIG_IMAGES_SUBSTRING
export CONFIG_IMAGES_EMPTY BUILD_HALF_FAIL CRASH_AFTER_BUILD MKTEMP_FAIL_GATEWAY_ENV GATEWAY_CHECK_FAIL INT_AT_CHECK INSTALLER_PID_FILE DERIVE_ODD CP_FAIL_LIBRECHAT
export TERM_AT_CONFIG CREATE_USER_FAIL TERM_AT_COPYBACK CP_FAIL_FETCH_LIBRECHAT UP_FAIL
cat >"${STUB}/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"${CALLS}"
url=""; out=""; fmt=""; fail_flag=0; prev=""
for a in "$@"; do
  case "${prev}" in -o) out="${a}" ;; -w) fmt="${a}" ;; esac
  case "${a}" in http://* | https://*) url="${a}" ;; esac
  [[ ! "${a}" =~ ^-[A-Za-z]*f[A-Za-z]*$ ]] || fail_flag=1
  prev="${a}"
done
case "${url}" in http://127.0.0.1:*) exit 0 ;; esac
if [[ -e "${NETDOWN}" ]]; then [[ -z "${fmt}" ]] || printf '000'; exit 6; fi
prefix="https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/"
if [[ "${url}" == "${prefix}"* && -f "${GH}/${url#"${prefix}"}" ]]; then
  [[ -z "${out}" ]] || cp "${GH}/${url#"${prefix}"}" "${out}"
  [[ -z "${fmt}" ]] || printf '200'
  exit 0
fi
# The Console on GitHub: CONSOLE_GH_FROM's files (default CLONE_FROM's) at any ref.
cprefix="https://raw.githubusercontent.com/MindStone-Agent/mindstone-console/"
ctree="${CONSOLE_GH_FROM:-${CLONE_FROM:-}}"
if [[ "${url}" == "${cprefix}"* && -n "${ctree}" ]]; then
  rest="${url#"${cprefix}"}"; rest="${rest#*/}"
  if [[ -f "${ctree}/${rest}" ]]; then [[ -z "${out}" ]] || cp "${ctree}/${rest}" "${out}"; [[ -z "${fmt}" ]] || printf '200'; exit 0; fi
fi
[[ -z "${fmt}" ]] || printf '404'
if [[ "${fail_flag}" == 1 ]]; then exit 22; fi
exit 0
EOF
cat >"${STUB}/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >>"${CALLS}"
# The installer runs git sealed (sgit): its -c settings come first.
a=("$@"); while [[ "${a[0]:-}" == -c && ${#a[@]} -ge 2 ]]; do a=("${a[@]:2}"); done
case "${a[0]:-}" in --version) echo "git version 2.40.0"; exit 0 ;; check-ref-format) exit 0 ;; esac
# The installer's shallow clone of the Console (clone_console): CLONE_FROM's files at a made-up commit.
dir=""; prev=""
for a in "$@"; do [[ "${prev}" != "-C" ]] || dir="${a}"; prev="${a}"; done
case "$*" in
  *" ls-remote "*) printf '4444444444444444444444444444444444444444\trefs/heads/main\n'; exit 0 ;;
  *" init -q --template= "*) mkdir -p "${@: -1}"; exit 0 ;;
  *" fetch -q --depth 1 "*) [[ -n "${CLONE_FROM:-}" ]] || exit 1; cp -R "${CLONE_FROM}/." "${dir}/"; exit 0 ;;
  *" checkout -q --detach FETCH_HEAD") exit 0 ;;
  *" rev-parse HEAD") echo 4444444444444444444444444444444444444444; exit 0 ;;
esac
exit 1
EOF
cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"${CALLS}"
arg() { printf '%s' "$*" | sed -n "s/.*$1: '\([^']*\)'.*/\1/p"; }
env_value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$1"; }
case "$*" in
  info*) exit 0 ;;
  "compose version --short") echo 2.33.1; exit 0 ;;
  "volume inspect "*) grep -qxF "$3" "${VOLUMES}"; exit $? ;;
  # The stack's image tags: IMAGE_IDS holds "name id" lines; a build gives each built service a new id.
  "image inspect -f {{.Id}} "* | "tag "* | "image rm "*)
    if [[ -e "${INSPECT_DAEMON_ERR}" ]]; then echo "failed to connect to the docker API at unix:///var/run/docker.sock; check if the path is correct and if the daemon is running: dial unix /var/run/docker.sock: connect: no such file or directory" >&2; exit 1; fi ;;
esac
case "$*" in
  # A tag that names no image: Docker's own words, exit 1.
  "image inspect -f {{.Id}} "*) awk -v n="$5" '$1 == n { print $2; f = 1 } END { exit !f }' "${IMAGE_IDS}" && exit 0; echo "Error response from daemon: No such image: $5" >&2; exit 1 ;;
  "tag "*)
    if [[ -e "${TERM_AT_TAG}" && -s "${INSTALLER_PID_FILE}" ]]; then rm -f "${TERM_AT_TAG}"; kill -TERM "$(cat "${INSTALLER_PID_FILE}")"; sleep 1; fi
    if [[ -e "${INT_AT_TAG}" && -s "${INSTALLER_PID_FILE}" ]]; then rm -f "${INT_AT_TAG}"; kill -INT "$(cat "${INSTALLER_PID_FILE}")"; sleep 1; fi
    if [[ -f "${TAG_FAIL}" ]] && grep -qxF "$3" "${TAG_FAIL}"; then echo "Error response from daemon: No such image: $2" >&2; exit 1; fi
    if [[ -f "${TAG_NOOP}" ]] && grep -qxF "$3" "${TAG_NOOP}"; then exit 0; fi
    { grep -v "^$3 " "${IMAGE_IDS}"; echo "$3 $2"; } >"${IMAGE_IDS}.new"; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"; exit 0 ;;
  "image rm "*)
    if [[ -f "${RM_FAIL}" ]] && grep -qxF "$3" "${RM_FAIL}"; then exit 0; fi
    grep -v "^$3 " "${IMAGE_IDS}" >"${IMAGE_IDS}.new" || true; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"; exit 0 ;;
  "image inspect "*) grep -qxF "$3" "${IMAGES}"; exit $? ;;
  ps\ *) cat "${PS_OUT}"; exit 0 ;;
esac
if [[ "$1" == "run" ]]; then
  # The installer's read of multiUser.enabled: the image's node, the volume read-only at /v, no network.
  [[ "$*" == *" --network none "* && "$*" == *" --entrypoint node "* && "$*" == *":/v:ro "* && "${@: -1}" == "-" ]] || { echo "stub: unexpected docker run: $*" >&2; exit 1; }
  vol=""; for a in "$@"; do case "${a}" in *:/v:ro) vol="${a%%:/v:ro}" ;; esac; done
  script="$(cat)"
  # The same docker run also reads whether the volume holds a config (#396: install-stack.sh's fresh-install check, on
  # every run that has no per-agent record), so the read of multiUser.enabled (USERS_AGENTS_JS, the only script that
  # answers "off" for a missing config.json) is logged on its own line too, for the (flag) and (guard) rows.
  [[ "${script}" != *'=== "ENOENT" ? "off"'* ]] || echo "users-agents read: docker $*" >>"${CALLS}"
  script="${script//\/v\//${VOLROOT}/${vol}/}"
  exec env -i PATH="${PATH}" node -e "${script}"
fi
[[ "$1" == "compose" ]] || exit 0
dir=""; prev=""
for a in "$@"; do [[ "${prev}" != "--project-directory" ]] || dir="${a}"; prev="${a}"; done
# A service's image name: compose.override.yml's "image:" for the gateway, else <project>-<service>.
image_name() {
  local over="${dir}/compose.override.yml"
  if [[ "$1" == gateway && -f "${over}" ]] && grep -q "image: " "${over}"; then sed -n 's/^ *image: *//p' "${over}" | head -n 1; return; fi
  printf '%s-%s\n' "$(env_value "${dir}/.env" COMPOSE_PROJECT_NAME)" "$1"
}
# What the gateway image is built from: an override's image or a git URL at v0.3.9-beta is the release before
# signed identity (OLD_GATEWAY_TREE); a checkout is itself; GitHub at MINDSTONE_REF is GH's tree for it.
gateway_tree() {
  local ctx
  if [[ -f "${dir}/compose.override.yml" ]] && grep -q "image: " "${dir}/compose.override.yml"; then printf '%s' "${OLD_GATEWAY_TREE}"; return; fi
  ctx="$(env_value "${dir}/.env" MINDSTONE_BUILD_CONTEXT)"
  case "${ctx}" in
    /*) printf '%s' "${ctx}" ;;
    "") printf '%s/%s' "${GH}" "$(env_value "${dir}/.env" MINDSTONE_REF)" ;;
    *) printf '%s' "${OLD_GATEWAY_TREE}" ;;
  esac
}
# `config --format json` as Compose prints it (two spaces a level, keys sorted): the services' own image: lines only
# where compose.yml or compose.override.yml sets one. A network named like a service comes first. CONFIG_JSON_COMPACT:
# the same on one line.
config_json() {
  local p gw_image=""
  p="$(env_value "${dir}/.env" COMPOSE_PROJECT_NAME)"
  [[ "$(image_name gateway)" == "${p}-gateway" ]] || gw_image="      \"image\": \"$(image_name gateway)\",
"
  cat <<JSON
{
  "name": "${p}",
  "networks": {
    "sandbox": {
      "name": "${p}_sandbox",
      "ipam": {},
      "internal": true
    }
  },
  "services": {
    "console": {
      "build": {
        "context": "https://github.com/MindStone-Agent/mindstone-console.git#main",
        "dockerfile": "Dockerfile"
      },
      "depends_on": {
        "gateway": {
          "condition": "service_healthy",
          "required": true
        },
        "meilisearch": {
          "condition": "service_started",
          "required": true
        },
        "mongodb": {
          "condition": "service_started",
          "required": true
        }
      },
      "labels": {
        "image": "decoy/a-label-not-the-image:1"
      },
      "networks": {
        "app": null,
        "db": null
      }
    },
    "egress": {
      "build": {
        "context": "${dir}",
        "dockerfile": "Dockerfile"
      }
    },
    "gateway": {
      "build": {
        "context": "${dir}",
        "dockerfile": "Dockerfile"
      },
${gw_image}      "networks": {
        "app": null
      }
    },
    "meilisearch": {
      "image": "getmeili/meilisearch:v1.35.1",
      "networks": {
        "db": null
      }
    },
    "mongodb": {
      "image": "mongo:8.0.20",
      "networks": {
        "db": null
      }
    },
    "sandbox": {
      "build": {
        "context": "${dir}",
        "dockerfile": "Dockerfile"
      }
    }
  },
  "volumes": {
    "console-data": {
      "name": "${p}_console-data"
    }
  }
}
JSON
}
case "$*" in
  # CONFIG_IMAGES_EMPTY: a Compose whose config prints nothing (the installer falls back to <project>-<service>).
  *" config --format json"*)
    if [[ -e "${TERM_AT_CONFIG}" && -s "${INSTALLER_PID_FILE}" ]]; then rm -f "${TERM_AT_CONFIG}"; kill -TERM "$(cat "${INSTALLER_PID_FILE}")"; sleep 1; fi
    if [[ -e "${CONFIG_JSON_FAIL}" ]]; then echo "unknown flag: --no-env-resolution" >&2; exit 1; fi
    [[ ! -e "${CONFIG_IMAGES_EMPTY}" ]] || exit 0
    if [[ -e "${CONFIG_JSON_COMPACT}" ]]; then config_json | node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(0, "utf8"))) + "\n")'; else config_json; fi
    exit 0 ;;
  # `config --images <service>`: the service's image and its dependencies', as Compose prints them for the Console
  # (seen on Compose 5.1.4): meilisearch, the gateway, the Console, mongo; CONFIG_IMAGES_GATEWAY_FIRST: the gateway first.
  *" config --images "*)
    [[ ! -e "${CONFIG_IMAGES_EMPTY}" ]] || exit 0
    svc="${@: -1}"
    if [[ "${svc}" == console ]]; then
      if [[ -e "${CONFIG_IMAGES_GATEWAY_FIRST}" ]]; then printf '%s\n' "$(image_name gateway)" "$(image_name console)" getmeili/meilisearch:v1.35.1 mongo:8.0.20
      else printf '%s\n' getmeili/meilisearch:v1.35.1 "$(image_name gateway)" "$(image_name console)" mongo:8.0.20; fi
    elif [[ "${svc}" == gateway && -e "${CONFIG_IMAGES_SUBSTRING}" ]]; then
      printf '%s-x\n' "$(image_name gateway)"
    else
      image_name "${svc}"
    fi
    exit 0 ;;
  *" build")
    # Every service with a build: in compose.yml (gateway, sandbox, egress, console). BUILD_HALF_FAIL: the gateway is
    # built and tagged, then the build fails. CRASH_AFTER_BUILD: the next write of gateway.env fails (mktemp).
    for svc in gateway sandbox egress console; do
      n="$(image_name "${svc}")"
      { grep -v "^${n} " "${IMAGE_IDS}"; echo "${n} sha256:built$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"; } >"${IMAGE_IDS}.new"; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"
      if [[ -e "${BUILD_HALF_FAIL}" ]]; then echo "stub: the console's build failed" >&2; exit 1; fi
    done
    [[ ! -e "${CRASH_AFTER_BUILD}" ]] || : >"${MKTEMP_FAIL_GATEWAY_ENV}"
    [[ ! -e "${INSPECT_ERR_AFTER_BUILD}" ]] || : >"${INSPECT_DAEMON_ERR}"
    exit 0 ;;
  *" run --rm --no-deps -T --entrypoint node gateway -")
    # The check of the gateway image just built: its node, in its working folder. GATEWAY_CHECK_FAIL: it can't run.
    # INT_AT_CHECK: the installer is interrupted (SIGINT) while it waits for this check.
    if [[ -e "${GATEWAY_CHECK_FAIL}" ]]; then echo "stub: the gateway image couldn't start" >&2; exit 1; fi
    if [[ -e "${INT_AT_CHECK}" && -s "${INSTALLER_PID_FILE}" ]]; then kill -INT "$(cat "${INSTALLER_PID_FILE}")"; sleep 1; fi
    script="$(cat)"
    cd "$(gateway_tree)" && exec env -i PATH="${PATH}" node -e "${script}" ;;
  *" images -q gateway") if grep -qxF gateway "${IMAGES}"; then echo "sha256:5ab1e"; fi; exit 0 ;;
  *" up -d --remove-orphans") if [[ -e "${UP_FAIL}" ]]; then echo "stub: up failed" >&2; exit 1; fi; exit 0 ;;
  *" run --rm --no-deps -T --entrypoint node console -")
    # The derive step: the Console image (the tree compose builds from) with console.env as its environment.
    ctx="$(env_value "${dir}/.env" CONSOLE_BUILD_CONTEXT)"
    # A git URL context: a fork that signs (#signing) or one that doesn't.
    case "${ctx}" in /*) ;; *"#signing") ctx="${CON_NEW}" ;; *) ctx="${CON_OLD}" ;; esac
    script="$(cat)"
    script="${script//\/app\//${ctx}/}"
    vars=()
    while IFS= read -r line; do [[ ! "${line}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || vars+=("${line}"); done <"${dir}/console.env"
    [[ ! -e "${DERIVE_NO_ENV}" ]] || vars=()
    if [[ -e "${DERIVE_NO_SIGNER}" ]]; then echo NO_SIGNER; exit 0; fi
    # DERIVE_ODD: a line that only contains NO_SIGNER, which isn't the answer.
    if [[ -e "${DERIVE_ODD}" ]]; then echo "WAS NO_SIGNER"; exit 0; fi
    exec env -i PATH="${PATH}" "${vars[@]}" node -e "${script}" ;;
  *mongosh*"findOne({ email:"*) echo "OK:$(awk -v e="$(arg email "$*")" '$1 == e { print $3 }' "${USERS_DB}" | grep . || echo none)" ;;
  *mongosh*"countDocuments({})"*) echo "OK:$(wc -l <"${USERS_DB}" | tr -d ' ')" ;;
  *mongosh*"countDocuments({ username:"*) echo "OK:0" ;;
  *" exec -T console npm run --silent create-user -- "*)
    IFS= read -r password
    if [[ -e "${CREATE_USER_FAIL}" ]]; then echo "stub: create-user failed" >&2; exit 1; fi
    args="$*"; set -- ${args##*create-user -- }
    echo "$1 $3 ADMIN" >>"${USERS_DB}"; echo "User created successfully!" ;;
esac
exit 0
EOF
for tool in launchctl systemctl loginctl; do printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/${tool}"; done
# cp: the real one, except that with CP_FAIL_LIBRECHAT the rollback's copy of librechat.yaml fails part-way, as on a
# full disk: the target gets 5 bytes and cp exits 1. Its source and target are its last two arguments (after -p).
# TERM_AT_COPYBACK: that copy sends the installer a TERM first. CP_FAIL_FETCH_LIBRECHAT: the fetch of librechat.yaml
# from a local tree (to librechat.yaml.download.*) fails.
REAL_CP="$(command -v cp)"
cat >"${STUB}/cp" <<EOF
#!/usr/bin/env bash
src="\${@: -2:1}"; dst="\${@: -1}"
if [[ -e "\${CP_FAIL_LIBRECHAT}" && "\${src}" == */mindstone-install-files.*/librechat.yaml ]]; then printf 'versi' >"\${dst}"; echo "cp: No space left on device" >&2; exit 1; fi
if [[ -e "\${TERM_AT_COPYBACK}" && "\${src}" == */mindstone-install-files.*/librechat.yaml && -s "\${INSTALLER_PID_FILE}" ]]; then rm -f "\${TERM_AT_COPYBACK}"; kill -TERM "\$(cat "\${INSTALLER_PID_FILE}")"; sleep 1; fi
if [[ -e "\${CP_FAIL_FETCH_LIBRECHAT}" && "\${dst}" == */librechat.yaml.download.* ]]; then echo "cp: Input/output error" >&2; exit 1; fi
exec "${REAL_CP}" "\$@"
EOF
# mktemp: the real one, except that it fails for gateway.env once MKTEMP_FAIL_GATEWAY_ENV exists (a full disk).
REAL_MKTEMP="$(command -v mktemp)"
cat >"${STUB}/mktemp" <<EOF
#!/usr/bin/env bash
if [[ -e "\${MKTEMP_FAIL_GATEWAY_ENV}" && "\${1:-}" == */gateway.env.XXXXXX ]]; then echo "mktemp: No space left on device" >&2; exit 1; fi
exec "${REAL_MKTEMP}" "\$@"
EOF
chmod +x "${STUB}"/*
# (count): an openssl that makes no base64 randomness, in front of the stubs for one run.
STUB_COUNT="${TMP_DIR}/bin-count"; mkdir -p "${STUB_COUNT}"
REAL_OPENSSL="$(command -v openssl || true)"
cat >"${STUB_COUNT}/openssl" <<EOF
#!/usr/bin/env bash
[[ "\$*" != "rand -base64 "* ]] || exit 0
exec "${REAL_OPENSSL:-false}" "\$@"
EOF
chmod +x "${STUB_COUNT}/openssl"
export HOME="${TMP_DIR}/home"; mkdir -p "${HOME}"
unset XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF

# --- Console trees ---------------------------------------------------------------------------------------------------
# NEW signs (it carries packages/api/markers/signed-identity-signer-v1); OLD doesn't (Console main before #394).
CON_NEW="${TMP_DIR}/console-new"; CON_OLD="${TMP_DIR}/console-old"
export CON_NEW CON_OLD
console_tree() { # console_tree DIR GITREF: the files the installer and the derive step read, from a Console clone
  local dir="$1" ref="$2" file
  mkdir -p "${dir}/mindstone"
  for file in Dockerfile mindstone/librechat.yaml mindstone/.env.example; do git -C "${CONSOLE_GIT_DIR}" show "${ref}:${file}" >"${dir}/${file}"; done
  if git -C "${CONSOLE_GIT_DIR}" cat-file -e "${ref}:packages/api/markers/signed-identity-signer-v1" 2>/dev/null; then
    mkdir -p "${dir}/packages/api/markers"
    git -C "${CONSOLE_GIT_DIR}" show "${ref}:packages/api/markers/signed-identity-signer-v1" >"${dir}/packages/api/markers/signed-identity-signer-v1"
  fi
}
if [[ -n "${CONSOLE_GIT_DIR:-}" ]]; then
  console_tree "${CON_NEW}" "${CONSOLE_NEW_REF:-origin/feat/394-console-signing}"
  console_tree "${CON_OLD}" "${CONSOLE_OLD_REF:-origin/main}"
  echo "Console trees: ${CONSOLE_NEW_REF:-origin/feat/394-console-signing} (new) and ${CONSOLE_OLD_REF:-origin/main} (old) from ${CONSOLE_GIT_DIR}"
else
  for dir in "${CON_NEW}" "${CON_OLD}"; do
    mkdir -p "${dir}/mindstone"
    printf 'FROM scratch\n' >"${dir}/Dockerfile"
    printf 'version: 1.2.8\n' >"${dir}/mindstone/librechat.yaml"
    printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${dir}/mindstone/.env.example"
  done
  printf 'MINDSTONE_IDENTITY_SIGNING_KEY=\n' >>"${CON_NEW}/mindstone/.env.example"
  mkdir -p "${CON_NEW}/packages/api/markers"
  printf 'This release of the Console signs forwarded identity.\n' >"${CON_NEW}/packages/api/markers/signed-identity-signer-v1"
  echo "Console trees: made up (set CONSOLE_GIT_DIR to use a Console clone's refs)"
fi
check "(setup) the new Console tree carries the signer's marker and the old one doesn't" '[[ -f "${CON_NEW}/packages/api/markers/signed-identity-signer-v1" && ! -e "${CON_OLD}/packages/api/markers/signed-identity-signer-v1" ]]'

# --- MindStone-Agent on "GitHub": NEW_SHA has the marker, OLD_SHA (v0.3.9-beta's files) doesn't ---------------------
NEW_SHA=2222222222222222222222222222222222222222
OLD_SHA=3333333333333333333333333333333333333333
mkdir -p "${GH}/${NEW_SHA}/deploy/docker" "${GH}/${NEW_SHA}/deploy/markers" "${GH}/${OLD_SHA}/deploy/docker"
cp deploy/docker/compose.yml "${GH}/${NEW_SHA}/deploy/docker/compose.yml"
# GH's trees also stand for the images built from them: NEW_SHA's carries the gateway's verifier, OLD_SHA's doesn't.
mkdir -p "${GH}/${NEW_SHA}/packages/mindstone-gateway/dist"; : >"${GH}/${NEW_SHA}/packages/mindstone-gateway/dist/identity-signature.js"
cp deploy/markers/signed-identity-v1 "${GH}/${NEW_SHA}/deploy/markers/signed-identity-v1"
git show v0.3.9-beta:deploy/docker/compose.yml >"${GH}/${OLD_SHA}/deploy/docker/compose.yml"
# A local checkout without the marker (--source), for the guard: this checkout's files, minus the marker.
OLD_CHECKOUT="${TMP_DIR}/msa-old"
mkdir -p "${OLD_CHECKOUT}/deploy/docker"
cp Dockerfile "${OLD_CHECKOUT}/Dockerfile"; cp deploy/docker/compose.yml "${OLD_CHECKOUT}/deploy/docker/compose.yml"
OLD_INSTALLER="${TMP_DIR}/install-stack-v0.3.9-beta.sh"
git show v0.3.9-beta:install-stack.sh >"${OLD_INSTALLER}"

# --- Drivers ---------------------------------------------------------------------------------------------------------
# run DIR PROJECT [ARGS...]: the installer with the stubs and no terminal; sets out and rc. EXTRA_PATH goes first.
# This checkout's installer (and the copies made from it) gets --no-agent-sandboxes (#396, plan v2.2 2.24): signed
# identity is what this smoke checks, on the shared stack. v0.3.9-beta's installer doesn't know the flag.
run() {
  local dir="$1" project="$2" agent_flag=(--no-agent-sandboxes); shift 2
  [[ "${RUN_INSTALLER:-${INSTALLER}}" != "${OLD_INSTALLER}" ]] || agent_flag=()
  : >"${CALLS}"; : >"${USERS_DB}"
  rc=0
  : >"${INSTALLER_PID_FILE}"
  # Through launch.py: the installer with SIGINT at its default (not ignored, as a background job's is) and SIGHUP too
  # (not ignored, as under nohup), and its pid in INSTALLER_PID_FILE, so a stub can interrupt it.
  out="$(PATH="${EXTRA_PATH:-}${EXTRA_PATH:+:}${STUB}:${PATH}" MINDSTONE_PROJECT="${project}" python3 "${TMP_DIR}/launch.py" bash "${RUN_INSTALLER:-${INSTALLER}}" --dir "${dir}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" ${agent_flag[@]+"${agent_flag[@]}"} "$@" 2>&1 </dev/null)" || rc=$?
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then echo "--- run rc=${rc}"; printf '%s\n' "${out}" | tail -n 15; fi
}
cat >"${TMP_DIR}/launch.py" <<'PY'
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[1:], preexec_fn=lambda: (signal.signal(signal.SIGINT, signal.SIG_DFL), signal.signal(signal.SIGHUP, signal.SIG_DFL)))
open(os.environ["INSTALLER_PID_FILE"], "w").write(str(p.pid))
p.wait()
sys.exit(p.returncode if p.returncode >= 0 else 128 - p.returncode)
PY
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$1"; }
has_line() { grep -q "^$2=" "$1"; }
key_format() { [[ "$(value "$1" MINDSTONE_IDENTITY_SIGNING_KEY)" =~ ^ed25519-priv:[A-Za-z0-9+/]{43}=$ ]]; }
pub_format() { [[ "$(value "$1" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" =~ ^ed25519:[A-Za-z0-9+/]{43}=$ ]]; }
digest() { shasum -a 256 "$1" | cut -d' ' -f1; }
# The private key's text (seed) in a file, or in this run's output and calls: never printed, only searched for.
leaks() { # leaks INSTALL_DIR TEXT...: whether the seed or "ed25519-priv:" is in any of the texts or files given
  local dir="$1" seed; shift
  seed="$(value "${dir}/console.env" MINDSTONE_IDENTITY_SIGNING_KEY)"; seed="${seed#ed25519-priv:}"
  local text
  for text in "$@"; do
    if [[ -f "${text}" ]]; then text="$(cat "${text}")"; fi
    if [[ "${text}" == *"ed25519-priv:"* ]] || { [[ -n "${seed}" ]] && [[ "${text}" == *"${seed}"* ]]; }; then return 0; fi
  done
  return 1
}
# entry RUNTIME ENVFILE: the gateway's entrypoint as compose starts it, with ENVFILE's variables only, on RUNTIME (its
# config at RUNTIME/data/config.json); `true` runs instead of the gateway. Sets eout and erc.
entry() {
  local runtime="$1" envfile="$2" line
  local -a vars=()
  while IFS= read -r line; do [[ ! "${line}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || vars+=("${line}"); done <"${envfile}"
  erc=0
  eout="$(env -i PATH="${PATH}" HOME="${HOME}" MINDSTONE_AGENT_RUNTIME_DIR="${runtime}" MINDSTONE_AGENT_DATA_DIR="${runtime}/data" PI_CODING_AGENT_DIR="${runtime}/pi-agent" ${vars[@]+"${vars[@]}"} bash "${ENTRYPOINT_ROOT}/scripts/docker-gateway-entrypoint.sh" true 2>&1)" || erc=$?
}
new_runtime() { # new_runtime DIR [CONFIG_JSON]: a gateway runtime with that config (default {}) already in place
  local config="${2:-}"
  [[ -n "${config}" ]] || config="{}"
  mkdir -p "$1/data"; printf '%s\n' "${config}" >"$1/data/config.json"
}
config_keys() { node -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); const b = c.gateway && c.gateway.consoleIdentity; console.log(b === undefined ? "absent" : JSON.stringify(b.publicKeys))' "$1/data/config.json"; }
# verify RUNTIME CONSOLE_ENV [OLD_CONSOLE_ENV]: the built gateway's own check, on RUNTIME's config, for GET /v1/models
# signed with CONSOLE_ENV's key, with another key, with OLD_CONSOLE_ENV's key, and unsigned. Prints the outcome of each.
cat >"${TMP_DIR}/verify.mjs" <<'JS'
import { readFileSync } from "node:fs";
const root = process.env.ROOT;
const { ForwardedIdentityCheck, forwardedIdentityOf } = await import(`${root}/packages/mindstone-gateway/dist/identity-signature.js`);
const { signedHeaders, generateIdentityKeys } = await import(`${root}/scripts/lib/sign-identity.mjs`);
const config = JSON.parse(readFileSync(`${process.env.RUNTIME}/data/config.json`, "utf8"));
const keyOf = (file) => (file ? (/^MINDSTONE_IDENTITY_SIGNING_KEY=(.*)$/m.exec(readFileSync(file, "utf8")) || [])[1] || "" : "");
const identity = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b802", "x-mindstone-user-role": "USER" };
const check = new ForwardedIdentityCheck({ log: () => {} });
async function attempt(headers) {
  const req = { method: "GET", url: "/v1/models", headers: Object.fromEntries(Object.entries(headers).map(([name, value]) => [name.toLowerCase(), value])) };
  const refusal = await check.check(req, config);
  return refusal ? refusal.code : forwardedIdentityOf(req).state;
}
const signedWith = async (privateKey) => (privateKey ? attempt(signedHeaders({ privateKey, scope: "chat", model: null, headers: identity })) : "no-key");
console.log(JSON.stringify({
  own: await signedWith(keyOf(process.env.CONSOLE_ENV)),
  other: await signedWith(generateIdentityKeys().privateKey),
  old: await signedWith(keyOf(process.env.OLD_CONSOLE_ENV)),
  unsigned: await attempt(identity),
  bare: await attempt({}),
}));
JS
verify() { ROOT="${ROOT}" RUNTIME="$1" CONSOLE_ENV="$2" OLD_CONSOLE_ENV="${3:-}" node "${TMP_DIR}/verify.mjs"; }
# doctor RUNTIME ENVFILE [EXTRA_VAR=VALUE...]: the doctor's identity.consoleKey lines (DOCTOR_IDS: the lines whose id
# starts with it instead), with ENVFILE's variables.
cat >"${TMP_DIR}/doctor.mjs" <<'JS'
const { getMindStoneDoctorReport } = await import(`${process.env.ROOT}/packages/mindstone-core/dist/index.js`);
const env = JSON.parse(process.env.DOCTOR_ENV);
const report = getMindStoneDoctorReport({ env, inContainer: false });
const ids = process.env.DOCTOR_IDS || "identity.consoleKey";
const lines = report.checks.filter((entry) => entry.id.startsWith(ids)).map((entry) => `[${entry.severity}] ${entry.id}: ${entry.title}${entry.detail ? ` (${entry.detail})` : ""}`);
console.log(lines.join("\n"));
JS
doctor() {
  local runtime="$1" envfile="$2" line; shift 2
  local json
  json="$(node -e '
    const fs = require("fs");
    const env = { PATH: process.env.PATH, MINDSTONE_AGENT_RUNTIME_DIR: process.argv[1], MINDSTONE_AGENT_DATA_DIR: process.argv[1] + "/data", PI_CODING_AGENT_DIR: process.argv[1] + "/pi-agent" };
    for (const line of fs.readFileSync(process.argv[2], "utf8").split("\n")) { const m = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/.exec(line); if (m) env[m[1]] = m[2]; }
    for (const pair of process.argv.slice(3)) { const i = pair.indexOf("="); env[pair.slice(0, i)] = pair.slice(i + 1); }
    console.log(JSON.stringify(env));' "${runtime}" "${envfile}" "$@")"
  ROOT="${ROOT}" DOCTOR_ENV="${json}" node "${TMP_DIR}/doctor.mjs"
}
NO_ENV="${TMP_DIR}/empty.env"; : >"${NO_ENV}"

echo "== (fresh) a new install with a Console that signs =="
F="${TMP_DIR}/fresh"
run "${F}" freshproj --source "${ROOT}" --console-source "${CON_NEW}"
fresh_out="${out}"
fresh_calls="$(cat "${CALLS}")"
check "(fresh) the install goes ahead" '[[ "${rc}" == 0 ]]'
check "(fresh) console.env has a signing key, ed25519-priv:<base64 of 32 bytes>, mode 600" 'key_format "${F}/console.env" && [[ "$(node -e "console.log((require(\"fs\").statSync(process.argv[1]).mode & 0o777).toString(8))" "${F}/console.env")" == 600 ]]'
check "(fresh) gateway.env has the Console's public key" 'pub_format "${F}/gateway.env"'
build_line="$(grep -n "compose.* build$" <<<"${fresh_calls}" | head -n 1 | cut -d: -f1)"
derive_line="$(grep -n "compose.* run --rm --no-deps -T --entrypoint node console -$" <<<"${fresh_calls}" | head -n 1 | cut -d: -f1)"
up_line="$(grep -n "compose.* up -d --remove-orphans$" <<<"${fresh_calls}" | head -n 1 | cut -d: -f1)"
check "(fresh) compose builds, then derives the key in the Console image, then starts: no up --build" '[[ -n "${build_line}" && -n "${derive_line}" && -n "${up_line}" ]] && (( build_line < derive_line && derive_line < up_line )) && ! grep -q "up -d --build" <<<"${fresh_calls}"'
check "(crosscheck) a run with Compose's config as it prints it: no warning that an image may not be put back" '[[ "${fresh_out}" != *"may not be put back"* ]]'
check "(fresh) it names the key id it set up" 'grep -qE "Signed identity: the gateway verifies the Console.s key \(key id [0-9a-f]{16}\)\." <<<"${fresh_out}"'

# A Console that signs but whose image can't read the key: the run stops after the build, before the stack starts.
FN="${TMP_DIR}/fresh-nokey"
touch "${DERIVE_NO_ENV}"
run "${FN}" freshnokeyproj --source "${ROOT}" --console-source "${CON_NEW}"
rm -f "${DERIVE_NO_ENV}"
check "(fresh) a signing Console that can't read its key: stops after the build, before up, saying so" '[[ "${rc}" != 0 && "${out}" == *"The Console in this stack signs identity, but its key in"* ]] && grep -qE "compose.* build$" "${CALLS}" && ! grep -qE "compose.* up -d" "${CALLS}"'
check "(fresh) and gateway.env gets no Console key line from that run" '! has_line "${FN}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS'
# A first install with --no-agent-sandboxes (run's flag) keeps that decision in .env (#396, plan v2.2 2.24 C4), and
# the message names it.
check "(rollback) a first install refused after the build: the tags the build added taken off, and it says the stack is as it was" '[[ -z "$(grep -E "^freshnokeyproj-" "${IMAGE_IDS}")" && "${out}" == *"Nothing was stopped or started: the stack'"'"'s images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run (except MINDSTONE_AGENT_SANDBOXES_FRESH=shared, kept in .env so the next run sets up the same)."* ]]'
printf 'freshnokeyproj-egress\n' >"${RM_FAIL}"
touch "${DERIVE_NO_ENV}"
run "${FN}" freshnokeyproj --source "${ROOT}" --console-source "${CON_NEW}"
rm -f "${DERIVE_NO_ENV}" "${RM_FAIL}"
check "(retag) a tag the build added that can't be taken off: named, and the stack never called as it was" '[[ "${rc}" != 0 && "${out}" == *"The image freshnokeyproj-egress couldn'"'"'t be taken off (it wasn'"'"'t there before this run): remove it before the next docker compose up."* && "${out}" != *"as they were before this run"* ]] && grep -q "^freshnokeyproj-egress " "${IMAGE_IDS}"'
grep -v "^freshnokeyproj-" "${IMAGE_IDS}" >"${IMAGE_IDS}.new" || true; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"
# The daemon stops answering after the build: tag, rm and inspect fail (exit 1, as "No such image" does). Tags the build
# added can't be read back, so they count as not taken off.
touch "${DERIVE_NO_ENV}" "${INSPECT_ERR_AFTER_BUILD}"
run "${FN}" freshnokeyproj --source "${ROOT}" --console-source "${CON_NEW}"
rm -f "${DERIVE_NO_ENV}" "${INSPECT_ERR_AFTER_BUILD}" "${INSPECT_DAEMON_ERR}"
check "(daemon) docker not answering during the rollback, a first install: each tag the build added named, never as they were" '[[ "${rc}" != 0 && "${out}" == *"The image freshnokeyproj-console couldn'"'"'t be taken off (it wasn'"'"'t there before this run)"* && "${out}" == *"The image freshnokeyproj-gateway couldn'"'"'t be taken off"* && "${out}" != *"as they were before this run"* ]]'
grep -v "^freshnokeyproj-" "${IMAGE_IDS}" >"${IMAGE_IDS}.new" || true; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"

echo "== (entry) and (match): the gateway's start with that gateway.env =="
FR="${TMP_DIR}/fresh-runtime"
new_runtime "${FR}"
entry "${FR}" "${F}/gateway.env"
fresh_entry_out="${eout}"
check "(entry) the entrypoint starts with the installer's gateway.env" '[[ "${erc}" == 0 ]]'
check "(entry) config.json gets gateway.consoleIdentity.publicKeys: [the key in gateway.env]" '[[ "$(config_keys "${FR}")" == "[\"$(value "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)\"]" ]]'
fresh_verify="$(verify "${FR}" "${F}/console.env")"
check "(match) a request signed with console.env's key is accepted: the pair matches" '[[ "${fresh_verify}" == *"\"own\":\"signed\""* ]]'
check "(match) one signed with another key is refused, and an unsigned claim too" '[[ "${fresh_verify}" == *"\"other\":\"identity_signature_invalid\""* && "${fresh_verify}" == *"\"unsigned\":\"identity_signature_required\""* && "${fresh_verify}" == *"\"bare\":\"none\""* ]]'
fresh_doctor="$(doctor "${FR}" "${F}/gateway.env")"
fresh_kid="$(node -e 'const k = process.argv[1].slice(8); console.log(require("crypto").createHash("sha256").update(Buffer.from(k, "base64")).digest("hex").slice(0, 16))' "$(value "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)")"
check "(doctor) a key: passes, naming its id" '[[ "${fresh_doctor}" == *"[pass] identity.consoleKey: Signed identity is enforced with 1 Console key (key id: ${fresh_kid})"* ]]'

echo "== (secrets) the private key is never shown or passed to the gateway =="
check "(secrets) not in the installer's output, .env, gateway.env or the docker and curl calls" '! leaks "${F}" "${fresh_out}" "${F}/.env" "${F}/gateway.env" "${fresh_calls}"'
check "(secrets) not in the entrypoint's output or the doctor's" '! leaks "${F}" "${fresh_entry_out}" "${fresh_doctor}"'
check "(secrets) not in the gateway's config.json" '! leaks "${F}" "${FR}/data/config.json"'
check "(secrets) the image names are read with config --format json --no-env-resolution (console.env not resolved), never without it" 'grep -qE "compose.* config --format json --no-env-resolution$" <<<"${fresh_calls}" && ! grep -qE "compose.* config --format json$" <<<"${fresh_calls}"'

echo "== (rerun) a re-run keeps the key =="
key_before="$(value "${F}/console.env" MINDSTONE_IDENTITY_SIGNING_KEY | shasum -a 256)"
pub_before="$(value "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)"
run "${F}" freshproj
check "(rerun) the re-run goes ahead" '[[ "${rc}" == 0 ]]'
check "(rerun) console.env keeps its key, and gateway.env the same public key" '[[ "$(value "${F}/console.env" MINDSTONE_IDENTITY_SIGNING_KEY | shasum -a 256)" == "${key_before}" && "$(value "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" == "${pub_before}" ]]'
check "(secrets) the re-run doesn't show it either" '! leaks "${F}" "${out}" "${CALLS}" "${F}/gateway.env"'
# A Compose whose config --format json fails (no --no-env-resolution, say): Compose's own names, and the run goes on.
touch "${CONFIG_JSON_FAIL}"
run "${F}" freshproj
rm -f "${CONFIG_JSON_FAIL}"
check "(fallback) config --format json fails: the install goes on with Compose's own names, built and started, no warning" '[[ "${rc}" == 0 && "${out}" != *"may not be put back"* ]] && grep -qE "compose.* build$" "${CALLS}" && grep -qE "compose.* up -d --remove-orphans$" "${CALLS}"'
# config --images lists <project>-gateway-x for the gateway: a name that only contains the chosen one isn't it.
touch "${CONFIG_IMAGES_SUBSTRING}"
run "${F}" freshproj
rm -f "${CONFIG_IMAGES_SUBSTRING}"
check "(crosscheck) config --images lists freshproj-gateway-x, not freshproj-gateway: the warning names the gateway" '[[ "${rc}" == 0 && "${out}" == *"docker compose config --images doesn'"'"'t list freshproj-gateway for the gateway service"* && "$(grep -c "may not be put back" <<<"${out}")" == 1 ]]'
# Docker not answering before the build: the images can't be recorded, so nothing is built.
touch "${INSPECT_DAEMON_ERR}"
run "${F}" freshproj
rm -f "${INSPECT_DAEMON_ERR}"
check "(daemon) docker not answering when the images are recorded: stops before the build, saying so" '[[ "${rc}" != 0 && "${out}" == *"The stack'"'"'s images couldn'"'"'t be read (docker image inspect freshproj-gateway failed with an error other than No such image): is the Docker daemon answering? Nothing was built"* ]] && ! grep -qE "compose.* (build|up)( |$)" "${CALLS}"'

echo "== (upgrade) an install made by v0.3.9-beta's installer =="
U="${TMP_DIR}/upgrade"
# A current stack: v0.3.9-beta's installer and a Console from before signing. The upgrade brings both up to date.
RUN_INSTALLER="${OLD_INSTALLER}" run "${U}" upgradeproj --source "${ROOT}" --console-source "${CON_OLD}"
check "(upgrade) v0.3.9-beta's installer installs, with no signing key" '[[ "${rc}" == 0 ]] && ! has_line "${U}/console.env" MINDSTONE_IDENTITY_SIGNING_KEY && ! has_line "${U}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS'
others_before="$(grep -E '^(CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=' "${U}/console.env" | sort | shasum -a 256)"
gateway_before="$(grep -E '^(MINDSTONE_AGENT_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN_SHA256)=' "${U}/gateway.env" | sort | shasum -a 256)"
UR="${TMP_DIR}/upgrade-runtime"; new_runtime "${UR}" '{"gateway":{"auth":{"mode":"token"}}}'
run "${U}" upgradeproj --console-source "${CON_NEW}"
check "(upgrade) this installer upgrades it" '[[ "${rc}" == 0 ]]'
check "(upgrade) console.env gets a signing key and gateway.env its public key" 'key_format "${U}/console.env" && pub_format "${U}/gateway.env"'
check "(upgrade) the other secrets are unchanged" '[[ "$(grep -E "^(CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=" "${U}/console.env" | sort | shasum -a 256)" == "${others_before}" && "$(grep -E "^(MINDSTONE_AGENT_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN_SHA256)=" "${U}/gateway.env" | sort | shasum -a 256)" == "${gateway_before}" ]]'
entry "${UR}" "${U}/gateway.env"
upgrade_verify="$(verify "${UR}" "${U}/console.env")"
check "(upgrade) the gateway's next start verifies the Console's key" '[[ "${erc}" == 0 && "${upgrade_verify}" == *"\"own\":\"signed\""* ]]'
check "(secrets) the upgrade doesn't show it" '! leaks "${U}" "${out}" "${CALLS}" "${U}/gateway.env" "${eout}"'

echo "== (rotate) the key's line deleted, and the installer run again =="
cp "${F}/console.env" "${TMP_DIR}/console-before-rotation.env"
grep -v '^MINDSTONE_IDENTITY_SIGNING_KEY=' "${F}/console.env" >"${TMP_DIR}/rotated.env"; cat "${TMP_DIR}/rotated.env" >"${F}/console.env"
run "${F}" freshproj
check "(rotate) the run goes ahead with a new key and a new public key" '[[ "${rc}" == 0 ]] && key_format "${F}/console.env" && [[ "$(value "${F}/console.env" MINDSTONE_IDENTITY_SIGNING_KEY | shasum -a 256)" != "${key_before}" && "$(value "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" != "${pub_before}" ]] && pub_format "${F}/gateway.env"'
entry "${FR}" "${F}/gateway.env"
rotate_verify="$(verify "${FR}" "${F}/console.env" "${TMP_DIR}/console-before-rotation.env")"
check "(rotate) the gateway's next start verifies the new key and refuses the old one" '[[ "${erc}" == 0 && "${rotate_verify}" == *"\"own\":\"signed\""* && "${rotate_verify}" == *"\"old\":\"identity_signature_invalid\""* ]]'
check "(secrets) the rotation doesn't show the new key" '! leaks "${F}" "${out}" "${CALLS}" "${F}/gateway.env" "${eout}"'

echo "== (older) a Console without the signer's marker =="
O="${TMP_DIR}/older"
run "${O}" olderproj --source "${ROOT}" --console-source "${CON_OLD}"
older_out="${out}"
check "(older) the install goes ahead" '[[ "${rc}" == 0 ]]'
check "(older) console.env still gets a signing key, and gateway.env an empty public key" 'key_format "${O}/console.env" && has_line "${O}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS && [[ -z "$(value "${O}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" ]]'
check "(older) it says the Console is older and enforcement stays off, while running and in the summary" '[[ "$(grep -c "The Console in this stack is older than signed identity; enforcement stays off until it is updated." <<<"${older_out}")" -ge 2 && "${older_out##*MindStone is running.}" == *"older than signed identity; enforcement stays off"* ]]'
OR="${TMP_DIR}/older-runtime"; new_runtime "${OR}"
entry "${OR}" "${O}/gateway.env"
older_verify="$(verify "${OR}" "${O}/console.env")"
check "(older) the gateway starts with no key, and the Console's chat (identity forwarded, unsigned) is trusted as before" '[[ "${erc}" == 0 && "$(config_keys "${OR}")" == absent && "${older_verify}" == *"\"unsigned\":\"unsigned\""* ]]'
older_doctor="$(doctor "${OR}" "${O}/gateway.env")"
check "(doctor) an older Console on a stack: passes, saying to update the Console" '[[ "${older_doctor}" == *"[pass] identity.consoleKey: Signed identity isn'"'"'t enforced: the Console in this stack is older than signed identity. Update the Console"* ]]'
check "(secrets) the older-Console install doesn't show the key" '! leaks "${O}" "${older_out}" "${CALLS}" "${O}/gateway.env" "${eout}" "${older_doctor}"'
# A Console downgraded behind a key (the fresh install, its Console moved to one that doesn't sign).
run "${F}" freshproj --console-source "${CON_OLD}"
check "(older) a downgraded Console: the run empties gateway.env's public key" '[[ "${rc}" == 0 && -z "$(value "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" ]] && has_line "${F}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS'
entry "${FR}" "${F}/gateway.env"
check "(older) a downgraded Console: the gateway's next start removes its key, so its chat isn't refused" '[[ "${erc}" == 0 && "$(config_keys "${FR}")" == absent && "$(verify "${FR}" "${F}/console.env")" == *"\"unsigned\":\"unsigned\""* ]]'

echo "== (lockout) Users' agents on, and a Console that can't sign =="
# untouched: no docker compose build, stop, restart, down, up or rm reached the stub.
untouched() { ! grep -qE "compose.* (build|stop|restart|down|up|rm)( |$)" "${CALLS}"; }
LOCKOUT_MSG="Users' agents are on, but this Console can't sign requests: update the Console (CONSOLE_REF) or turn multiUser.enabled off, then re-run."
OF="${TMP_DIR}/older-flag"
# A running install with a Console that signs, then Users' agents turned on.
run "${OF}" olderflagproj --source "${ROOT}" --console-source "${CON_NEW}"
echo "olderflagproj_gateway-runtime" >>"${VOLUMES}"; echo gateway >"${IMAGES}"
mkdir -p "${VOLROOT}/olderflagproj_gateway-runtime/data"; printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/olderflagproj_gateway-runtime/data/config.json"
pub_signing="$(value "${OF}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)"
run "${OF}" olderflagproj
check "(lockout) Users' agents on, re-running an install whose Console signs: not refused, the key kept (the normal update path)" '[[ "${rc}" == 0 && "${out}" != *"can'"'"'t sign requests"* && "$(value "${OF}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" == "${pub_signing}" ]] && grep -qE "compose.* up -d --remove-orphans$" "${CALLS}"'
env_before="$(digest "${OF}/.env")"; genv_before="$(digest "${OF}/gateway.env")"
run "${OF}" olderflagproj --console-source "${CON_OLD}"
check "(lockout) Users' agents on, a Console checkout that can't sign: refused with the message, exit non-zero" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* ]]'
check "(lockout) refused before the build: the stack untouched (no build, stop, restart or up), .env and gateway.env as they were" 'untouched && [[ "$(digest "${OF}/.env")" == "${env_before}" && "$(digest "${OF}/gateway.env")" == "${genv_before}" ]]'
# A refusal after the build puts back the stack's images (their ids from the docker stub) and .env.
images_of() { grep -E "^($1-gateway|$1-sandbox|$1-egress|$1-console|stub-old-gateway) " "${IMAGE_IDS}" | LC_ALL=C sort || true; }
id_of() { awk -v n="$1" '$1 == n { print $2 }' "${IMAGE_IDS}"; }
# docker_stub_tag ID NAME: the stub's own tag, outside an installer run (a test's setup).
docker_stub_tag() { { grep -v "^$2 " "${IMAGE_IDS}"; echo "$2 $1"; } >"${IMAGE_IDS}.new"; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"; }
four_images() { [[ "$(images_of "$1" | grep -cE "^$1-(gateway|sandbox|egress|console) ")" == 4 ]]; }
tree_digest() { if [[ -d "$1" ]]; then (cd "$1" && find . -type f | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256; else echo none; fi; }
no_stop_or_start() { ! grep -qE "compose.* (stop|restart|down|up|rm)( |$)" "${CALLS}"; }
# The backstop: the Console's files look like a Console that signs, but its image can't (NO_SIGNER). The refused run
# also asks for another Console port, which must not reach .env.
imgs_before="$(images_of olderflagproj)"; env_before="$(digest "${OF}/.env")"; genv_before="$(digest "${OF}/gateway.env")"
console_before="$(id_of olderflagproj-console)"
touch "${DERIVE_NO_SIGNER}"
run "${OF}" olderflagproj --console-source "${CON_NEW}" --console-port "${OTHER_PORT}"
rm -f "${DERIVE_NO_SIGNER}"
check "(lockout) an image that can't sign though its files say it does: refused after the build, before anything stops or starts" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(rollback) the image path: the stack's gateway, sandbox, egress and console image ids, .env and gateway.env as before the run" '[[ -n "${imgs_before}" ]] && four_images olderflagproj && [[ "$(images_of olderflagproj)" == "${imgs_before}" && "$(digest "${OF}/.env")" == "${env_before}" && "$(digest "${OF}/gateway.env")" == "${genv_before}" && "$(value "${OF}/.env" CONSOLE_PORT)" == "${CPORT}" ]]'
check "(rollback) the Console's own tag put back though config --images lists meilisearch first, and the run says the stack is as it was" '[[ -n "${console_before}" && "$(id_of olderflagproj-console)" == "${console_before}" && "${out}" == *"Nothing was stopped or started: the stack'"'"'s images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run."* && "${out}" != *"may not be put back"* ]]'
# A tag that can't be put back: the image it should name is gone (docker tag fails), or docker tag exits 0 and the
# tag stays where the build put it. Either way the tag is named and the stack is never called as it was.
printf 'olderflagproj-console\n' >"${TAG_FAIL}"
touch "${DERIVE_NO_SIGNER}"
run "${OF}" olderflagproj --console-source "${CON_NEW}" --console-port "${OTHER_PORT}"
rm -f "${DERIVE_NO_SIGNER}" "${TAG_FAIL}"
check "(retag) the Console's pre-build image removed, so docker tag can't restore it: refused, the tag named, never as they were" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* && "${out}" == *"The image olderflagproj-console couldn'"'"'t be put back to ${console_before}: tag it back before the next docker compose up."* && "${out}" != *"as they were before this run"* ]] && [[ "$(id_of olderflagproj-console)" != "${console_before}" ]]'
docker_stub_tag "${console_before}" olderflagproj-console
sandbox_before="$(id_of olderflagproj-sandbox)"
printf 'olderflagproj-sandbox\n' >"${TAG_NOOP}"
touch "${DERIVE_NO_SIGNER}"
run "${OF}" olderflagproj --console-source "${CON_NEW}" --console-port "${OTHER_PORT}"
rm -f "${DERIVE_NO_SIGNER}" "${TAG_NOOP}"
check "(retag) docker tag exits 0 but the tag stays on the image just built: the tag named, never as they were" '[[ "${rc}" != 0 && "${out}" == *"The image olderflagproj-sandbox couldn'"'"'t be put back to ${sandbox_before}: tag it back before the next docker compose up."* && "${out}" != *"as they were before this run"* ]]'
docker_stub_tag "${sandbox_before}" olderflagproj-sandbox
check "(retag) setup: the stack's tags back where they were before these two runs" '[[ "$(images_of olderflagproj)" == "${imgs_before}" ]]'
cp "${IMAGE_IDS}" "${TMP_DIR}/image-ids-before-daemon"
touch "${DERIVE_NO_SIGNER}" "${INSPECT_ERR_AFTER_BUILD}"
run "${OF}" olderflagproj --console-source "${CON_NEW}" --console-port "${OTHER_PORT}"
rm -f "${DERIVE_NO_SIGNER}" "${INSPECT_ERR_AFTER_BUILD}" "${INSPECT_DAEMON_ERR}"
check "(daemon) docker not answering during the rollback of a running stack: the Console's tag named, never as they were" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* && "${out}" == *"The image olderflagproj-console couldn'"'"'t be put back to ${console_before}: tag it back before the next docker compose up."* && "${out}" != *"as they were before this run"* ]]'
cp "${TMP_DIR}/image-ids-before-daemon" "${IMAGE_IDS}"

echo "== (clone) the Console cloned at its ref, Users' agents on =="
CL="${TMP_DIR}/clone-flag"
CLONE_FROM="${CON_NEW}" run "${CL}" cloneflagproj --ref "${NEW_SHA}"
check "(clone) setup: the cloned Console that signs installs with a key" '[[ "${rc}" == 0 && "$(value "${CL}/.env" CONSOLE_BUILD_CONTEXT)" == "${CL}/console-src" ]] && pub_format "${CL}/gateway.env"'
echo "cloneflagproj_gateway-runtime" >>"${VOLUMES}"; echo gateway >"${IMAGES}"
mkdir -p "${VOLROOT}/cloneflagproj_gateway-runtime/data"; printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/cloneflagproj_gateway-runtime/data/config.json"
CLONE_FROM="${CON_NEW}" run "${CL}" cloneflagproj
check "(clone) Users' agents on, the cloned Console signs: a re-run isn't refused" '[[ "${rc}" == 0 && "${out}" != *"can'"'"'t sign requests"* ]]'
src_before="$(tree_digest "${CL}/console-src")"; env_before="$(digest "${CL}/.env")"; genv_before="$(digest "${CL}/gateway.env")"
CLONE_FROM="${CON_OLD}" run "${CL}" cloneflagproj --console-port "${OTHER_PORT}"
check "(clone) GitHub at the pinned commit says it can't sign: refused before the fetch and before anything is written" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* ]] && untouched && ! grep -q " fetch -q " "${CALLS}"'
check "(clone) after that refusal: console-src byte-identical, the new Console port not in .env, .env and gateway.env unchanged" '[[ "$(tree_digest "${CL}/console-src")" == "${src_before}" && "$(value "${CL}/.env" CONSOLE_PORT)" == "${CPORT}" && "$(digest "${CL}/.env")" == "${env_before}" && "$(digest "${CL}/gateway.env")" == "${genv_before}" ]]'
CONSOLE_GH_FROM="${CON_NEW}" CLONE_FROM="${CON_OLD}" run "${CL}" cloneflagproj --console-port "${OTHER_PORT}"
check "(clone) GitHub says it signs but the files fetched don't: refused before they replace console-src or anything is written" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* ]] && untouched && grep -q " fetch -q " "${CALLS}" && [[ ! -e "${CL}/console-src.new" ]]'
check "(clone) after that refusal too: console-src byte-identical, the new Console port not in .env, .env and gateway.env unchanged" '[[ "$(tree_digest "${CL}/console-src")" == "${src_before}" && "$(value "${CL}/.env" CONSOLE_PORT)" == "${CPORT}" && "$(digest "${CL}/.env")" == "${env_before}" && "$(digest "${CL}/gateway.env")" == "${genv_before}" ]]'
printf '{"multiUser":{"enabled":false}}\n' >"${VOLROOT}/cloneflagproj_gateway-runtime/data/config.json"
CLONE_FROM="${CON_OLD}" run "${CL}" cloneflagproj
check "(clone) Users' agents off, a cloned Console that can't sign: installs with no key, its files in console-src" '[[ "${rc}" == 0 && "${out}" == *"enforcement stays off until it is updated."* && ! -e "${CL}/console-src/packages/api/markers/signed-identity-signer-v1" && ! -e "${CL}/console-src.new" ]] && [[ -z "$(value "${CL}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" ]]'
CLONE_FROM="${CON_NEW}" run "${CL}" cloneflagproj
printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/cloneflagproj_gateway-runtime/data/config.json"
src_before="$(tree_digest "${CL}/console-src")"
touch "${NETDOWN}"
CLONE_FROM="${CON_NEW}" run "${CL}" cloneflagproj --source "${ROOT}"
rm -f "${NETDOWN}"
check "(clone) GitHub unreachable for the Console's check: stops, saying so, before the fetch, untouched" '[[ "${rc}" != 0 && "${out}" == *"couldn'"'"'t be reached to check the MindStone Console"* ]] && untouched && ! grep -q " fetch -q " "${CALLS}" && [[ "$(tree_digest "${CL}/console-src")" == "${src_before}" ]]'

echo "== (fork) a Console built from a git URL, Users' agents on =="
# Its files on GitHub (CONSOLE_GH_FROM) are upstream's, not the fork's: the image decides, after the build.
printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/olderflagproj_gateway-runtime/data/config.json"
printf 'CONSOLE_BUILD_CONTEXT=https://github.com/example/mindstone-console.git#signing\n' >>"${OF}/.env"
CONSOLE_GH_FROM="${CON_OLD}" run "${OF}" olderflagproj
check "(fork) a fork that signs, upstream without the marker: not refused, the key set up from its image" '[[ "${rc}" == 0 && "${out}" != *"can'"'"'t sign requests"* ]] && pub_format "${OF}/gateway.env" && ! grep -q "mindstone-console/.*signed-identity-signer-v1" "${CALLS}"'
grep -v '^CONSOLE_BUILD_CONTEXT=' "${OF}/.env" >"${OF}/.env.tmp"; printf 'CONSOLE_BUILD_CONTEXT=https://github.com/example/mindstone-console.git#older\n' >>"${OF}/.env.tmp"; cat "${OF}/.env.tmp" >"${OF}/.env"; rm -f "${OF}/.env.tmp"
imgs_before="$(images_of olderflagproj)"; env_before="$(digest "${OF}/.env")"; genv_before="$(digest "${OF}/gateway.env")"
console_before="$(id_of olderflagproj-console)"
touch "${CONFIG_IMAGES_GATEWAY_FIRST}"
CONSOLE_GH_FROM="${CON_NEW}" run "${OF}" olderflagproj --console-port "${OTHER_PORT}"
rm -f "${CONFIG_IMAGES_GATEWAY_FIRST}"
check "(fork) a fork that can't sign, upstream with the marker: refused after the build, before anything stops or starts" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(rollback) the fork path: the stack's gateway, sandbox, egress and console image ids, .env and gateway.env as before the run" '[[ -n "${imgs_before}" ]] && four_images olderflagproj && [[ "$(images_of olderflagproj)" == "${imgs_before}" && "$(digest "${OF}/.env")" == "${env_before}" && "$(digest "${OF}/gateway.env")" == "${genv_before}" && "$(value "${OF}/.env" CONSOLE_PORT)" == "${CPORT}" ]]'
check "(rollback) the fork path: the Console's own tag put back though config --images lists the gateway first" '[[ -n "${console_before}" && "$(id_of olderflagproj-console)" == "${console_before}" && "${out}" == *"Nothing was stopped or started: the stack'"'"'s images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run."* ]]'
grep -v '^CONSOLE_BUILD_CONTEXT=' "${OF}/.env" >"${OF}/.env.tmp"; cat "${OF}/.env.tmp" >"${OF}/.env"; rm -f "${OF}/.env.tmp"

echo "== (verifier) the MindStone-Agent image built, Users' agents on =="
GW="${TMP_DIR}/gateway-image"
run "${GW}" gwimgproj --ref "${NEW_SHA}" --console-source "${CON_NEW}"
check "(verifier) setup: an install from a ref with the verifier, with a key, says the gateway verifies" '[[ "${rc}" == 0 && "${out}" == *"Signed identity: the gateway verifies the Console'"'"'s key"* ]] && pub_format "${GW}/gateway.env"'
echo "gwimgproj_gateway-runtime" >>"${VOLUMES}"
mkdir -p "${VOLROOT}/gwimgproj_gateway-runtime/data"; printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/gwimgproj_gateway-runtime/data/config.json"
printf 'MINDSTONE_BUILD_CONTEXT=https://github.com/MindStone-Agent/MindStone-Agent.git#v0.3.9-beta\n' >>"${GW}/.env"
imgs_before="$(images_of gwimgproj)"; env_before="$(digest "${GW}/.env")"; genv_before="$(digest "${GW}/gateway.env")"
run "${GW}" gwimgproj --ref "${NEW_SHA}" --console-port "${OTHER_PORT}"
check "(verifier) a git-URL build context without the verifier: refused after the build, before anything stops or starts" '[[ "${rc}" != 0 && "${out}" == *"The MindStone-Agent image just built predates signed identity, which Users'"'"' agents need"* && "${out}" != *"Signed identity: the gateway verifies"* ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(rollback) the gateway-verifier path: the stack's gateway, sandbox, egress and console image ids, .env and gateway.env as before the run" '[[ -n "${imgs_before}" ]] && four_images gwimgproj && [[ "$(images_of gwimgproj)" == "${imgs_before}" && "$(digest "${GW}/.env")" == "${env_before}" && "$(digest "${GW}/gateway.env")" == "${genv_before}" ]]'
grep -v '^MINDSTONE_BUILD_CONTEXT=' "${GW}/.env" >"${GW}/.env.tmp"; cat "${GW}/.env.tmp" >"${GW}/.env"; rm -f "${GW}/.env.tmp"
printf 'services:\n  gateway:\n    image: stub-old-gateway\n' >"${GW}/compose.override.yml"
imgs_before="$(images_of gwimgproj)"; env_before="$(digest "${GW}/.env")"; genv_before="$(digest "${GW}/gateway.env")"
run "${GW}" gwimgproj --ref "${NEW_SHA}" --console-port "${OTHER_PORT}"
check "(verifier) a compose.override.yml image without the verifier: refused after the build, before anything stops or starts" '[[ "${rc}" != 0 && "${out}" == *"The MindStone-Agent image just built predates signed identity"* ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(rollback) the override path: image ids (the override's tag taken off), .env and gateway.env as before the run" 'four_images gwimgproj && [[ "$(images_of gwimgproj)" == "${imgs_before}" && "$(digest "${GW}/.env")" == "${env_before}" && "$(digest "${GW}/gateway.env")" == "${genv_before}" ]]'
check "(crosscheck) the override path, Compose's config as it prints it: the override's image read, no warning" '[[ "${out}" != *"may not be put back"* ]]'
# Compose's JSON on one line (a layout the reader doesn't know): the gateway's image: isn't read, so the name recorded
# is <project>-gateway, which config --images doesn't list for it. The run says so; it doesn't stop for it.
touch "${CONFIG_JSON_COMPACT}"
run "${GW}" gwimgproj --ref "${NEW_SHA}" --console-port "${OTHER_PORT}"
rm -f "${CONFIG_JSON_COMPACT}"
check "(crosscheck) Compose's JSON in another layout, an image: in compose.override.yml: a warning names the gateway and its image" '[[ "${out}" == *"docker compose config --images doesn'"'"'t list gwimgproj-gateway for the gateway service: if this run stops before the stack starts, the gateway image may not be put back."* && "${out}" == *"The MindStone-Agent image just built predates signed identity"* ]] && grep -qE "compose.* build$" "${CALLS}"'
check "(crosscheck) and only the gateway: no warning for sandbox, egress or the Console" '[[ "$(grep -c "may not be put back" <<<"${out}")" == 1 ]]'
# The run above left the override's tag the build added (it wasn't recorded): taken off, as before it.
grep -v "^stub-old-gateway " "${IMAGE_IDS}" >"${IMAGE_IDS}.new" || true; mv "${IMAGE_IDS}.new" "${IMAGE_IDS}"
rm -f "${GW}/compose.override.yml"
printf '{"multiUser":{"enabled":false}}\n' >"${VOLROOT}/gwimgproj_gateway-runtime/data/config.json"
printf 'MINDSTONE_BUILD_CONTEXT=https://github.com/MindStone-Agent/MindStone-Agent.git#v0.3.9-beta\n' >>"${GW}/.env"
touch "${CONFIG_JSON_COMPACT}"
run "${GW}" gwimgproj --ref "${NEW_SHA}"
rm -f "${CONFIG_JSON_COMPACT}"
check "(crosscheck) Compose's JSON in another layout, no image: set: each name is Compose's own, which config --images lists, so no warning" '[[ "${rc}" == 0 && "${out}" != *"may not be put back"* ]]'
check "(verifier) Users' agents off, a built gateway without the verifier: installs with no key, and never says the gateway verifies" '[[ "${rc}" == 0 && -z "$(value "${GW}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" && "${out}" != *"Signed identity: the gateway verifies"* && "${out}" == *"the MindStone-Agent image just built doesn'"'"'t verify it, so no Console key is set up."* ]]'
grep -v '^MINDSTONE_BUILD_CONTEXT=' "${GW}/.env" >"${GW}/.env.tmp"; cat "${GW}/.env.tmp" >"${GW}/.env"; rm -f "${GW}/.env.tmp"

echo "== (stop) a run that stops between the start of the build and the stack's start =="
files_digest() { local f; for f in compose.yml librechat.yaml console.env.example; do if [[ -f "$1/${f}" ]]; then shasum -a 256 <"$1/${f}"; else echo none; fi; done | shasum -a 256; }
state_of() { printf '%s|%s|%s|%s' "$(images_of "$2")" "$(digest "$1/.env")" "$(digest "$1/gateway.env")" "$(files_digest "$1")"; }
# The run's downloads differ from the stack's: a Console tree with another librechat.yaml and console.env.example, and
# compose.yml changed upstream. Each run also asks for another Console port.
CON_ALT="${TMP_DIR}/console-alt"; mkdir -p "${CON_ALT}"; cp -R "${CON_NEW}/." "${CON_ALT}/"; printf '# changed\n' >>"${CON_ALT}/mindstone/librechat.yaml"; printf '# changed\n' >>"${CON_ALT}/mindstone/.env.example"
cp "${GH}/${NEW_SHA}/deploy/docker/compose.yml" "${TMP_DIR}/compose-upstream.yml"; printf '# changed upstream\n' >>"${GH}/${NEW_SHA}/deploy/docker/compose.yml"
GW_ARGS=(--ref "${NEW_SHA}" --console-source "${CON_ALT}" --console-port "${OTHER_PORT}")
state_before="$(state_of "${GW}" gwimgproj)"
touch "${BUILD_HALF_FAIL}" "${CONFIG_IMAGES_EMPTY}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${BUILD_HALF_FAIL}" "${CONFIG_IMAGES_EMPTY}"
check "(stop) a build that fails halfway (the gateway re-tagged, then the build fails): exits non-zero, nothing stopped or started" '[[ "${rc}" != 0 && "${out}" == *"docker compose build failed"* ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(stop) after it, with Compose naming no image: the four image ids, .env, gateway.env, compose.yml and librechat.yaml as before" 'four_images gwimgproj && [[ "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]]'
touch "${CRASH_AFTER_BUILD}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${CRASH_AFTER_BUILD}" "${MKTEMP_FAIL_GATEWAY_ENV}"
check "(stop) a crash after the build (gateway.env can't be written): exits non-zero, nothing stopped or started" '[[ "${rc}" != 0 && "${out}" == *"No space left on device"* ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(stop) after the crash: the four image ids, .env, gateway.env, compose.yml and librechat.yaml as before" '[[ "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]]'
touch "${INT_AT_CHECK}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${INT_AT_CHECK}"
check "(stop) an interrupt (SIGINT) during the image checks: exits 130, nothing stopped or started" '[[ "${rc}" == 130 ]] && grep -qE "compose.* build$" "${CALLS}" && no_stop_or_start'
check "(stop) after the interrupt: the four image ids, .env, gateway.env, compose.yml and librechat.yaml as before" '[[ "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]]'
touch "${DERIVE_ODD}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${DERIVE_ODD}"
check "(stop) a derive line that only contains NO_SIGNER isn't the answer: refused as an unreadable key, put back" '[[ "${rc}" != 0 && "${out}" == *"The Console in this stack signs identity, but its key in"* && "${out}" != *"enforcement stays off"* && "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]]'
# A TERM while a refusal's rollback runs (sent by its first docker tag): the rollback runs to its end.
touch "${DERIVE_ODD}" "${TERM_AT_TAG}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${DERIVE_ODD}" "${TERM_AT_TAG}"
check "(interrupt) a TERM during a refusal's rollback: it runs to its end, the images and files put back, as they were said" '[[ "${rc}" != 0 && ! -e "${TERM_AT_TAG}" && "${out}" == *"as they were before this run"* && "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]] && grep -q "^docker tag " "${CALLS}"'
# The same with an INT (Ctrl-C) sent to the installer.
touch "${DERIVE_ODD}" "${INT_AT_TAG}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${DERIVE_ODD}" "${INT_AT_TAG}"
check "(interrupt) an INT (Ctrl-C) during a refusal's rollback: it runs to its end, the images and files put back, as they were said" '[[ "${rc}" != 0 && ! -e "${INT_AT_TAG}" && "${out}" == *"as they were before this run"* && "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]] && grep -q "^docker tag " "${CALLS}"'
# A copy-back that fails part-way (a full disk on librechat.yaml).
file_sum() { if [[ -f "$1" ]]; then shasum -a 256 <"$1"; else echo none; fi; }
cp "${GW}/librechat.yaml" "${TMP_DIR}/librechat-before.yaml"
lib_before="$(file_sum "${GW}/librechat.yaml")"; compose_before="$(file_sum "${GW}/compose.yml")"
example_before="$(file_sum "${GW}/console.env.example")"; env_before="$(digest "${GW}/.env")"
touch "${CP_FAIL_LIBRECHAT}" "${BUILD_HALF_FAIL}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${CP_FAIL_LIBRECHAT}" "${BUILD_HALF_FAIL}"
kept_dir="$(sed -n 's/.*the copies from before this run are in \([^ ]*\)\. Copy them.*/\1/p' <<<"${out}" | head -n 1)"
check "(copyback) a copy-back that fails part-way: librechat.yaml whole (the run's, never part of one); compose.yml, console.env.example and .env still put back" '[[ "${rc}" != 0 ]] && { cmp -s "${GW}/librechat.yaml" "${CON_ALT}/mindstone/librechat.yaml" || [[ "$(file_sum "${GW}/librechat.yaml")" == "${lib_before}" ]]; } && [[ "$(file_sum "${GW}/compose.yml")" == "${compose_before}" && "$(file_sum "${GW}/console.env.example")" == "${example_before}" && "$(digest "${GW}/.env")" == "${env_before}" && ! -e "${GW}/librechat.yaml.rollback" ]]'
check "(copyback) and the saved copies are kept and named, with the file that failed" '[[ "${out}" == *"but librechat.yaml couldn'"'"'t be put back: the copies from before this run are in "* && -n "${kept_dir}" && -d "${kept_dir}" && -f "${kept_dir}/.env" ]] && cmp -s "${kept_dir}/librechat.yaml" "${TMP_DIR}/librechat-before.yaml"'
[[ -z "${kept_dir}" || ! -d "${kept_dir}" ]] || rm -rf "${kept_dir}"
cp "${TMP_DIR}/librechat-before.yaml" "${GW}/librechat.yaml"
# The gateway image check can't run (X7): never counted as a verifier.
printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/gwimgproj_gateway-runtime/data/config.json"
touch "${GATEWAY_CHECK_FAIL}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
check "(unchecked) the gateway image check can't run, Users' agents on: refused, nothing stopped or started, all put back" '[[ "${rc}" != 0 && "${out}" == *"The MindStone-Agent image just built couldn'"'"'t be checked for signed identity (docker compose run gateway failed; see above), which Users'"'"' agents need."* && "${out}" != *"Signed identity: the gateway verifies"* ]] && no_stop_or_start && [[ "$(state_of "${GW}" gwimgproj)" == "${state_before}" ]]'
# A first run into a new folder (no .env before it) whose stack volume exists: .env is put back empty (X13).
# The stack's gateway image, by Compose's own name (the folder has no compose.yml yet to ask), is there too, so the
# installer reads the volume's config and knows the install isn't a fresh one (#396, plan v2.2 2.24 C4): a fresh one
# (no volume, or one it can't read) gets its per-agent record in .env before the copy a stop puts back.
XE="${TMP_DIR}/empty-env-first"
imgs_before="$(images_of gwimgproj)"
cp "${IMAGES}" "${TMP_DIR}/images-before-xe"; echo gwimgproj-gateway >>"${IMAGES}"
run "${XE}" gwimgproj --ref "${NEW_SHA}" --console-source "${CON_NEW}"
cp "${TMP_DIR}/images-before-xe" "${IMAGES}"
check "(unchecked) a first run into a new folder, refused after the build: .env put back empty, no compose.yml left, image ids as before" '[[ "${rc}" != 0 && -f "${XE}/.env" && ! -s "${XE}/.env" && ! -e "${XE}/compose.yml" && ! -e "${XE}/librechat.yaml" && "$(images_of gwimgproj)" == "${imgs_before}" ]]'
printf '{"multiUser":{"enabled":false}}\n' >"${VOLROOT}/gwimgproj_gateway-runtime/data/config.json"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${GATEWAY_CHECK_FAIL}"
check "(unchecked) the gateway image check can't run, Users' agents off: installs with no Console key, never says the gateway verifies" '[[ "${rc}" == 0 && -z "$(value "${GW}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" && "${out}" != *"Signed identity: the gateway verifies"* && "${out}" == *"couldn'"'"'t be checked for it, so no Console key is set up."* ]]'

echo "== (prebuild) a run that stops after the stack's files are fetched and before the build (#590) =="
# The stack's files as an earlier release left them, so each differs from what the run fetches, and .env as a hand edit
# left it: its lines in another order, a blank line, and a last line with no final newline whose value the run replaces
# (MINDSTONE_UPDATER_CHOSEN=maybe: the run writes off), so the run's own writes change .env's bytes, and so would a
# text round trip. Each leg starts from these bytes, modes included.
PB_SNAP="${TMP_DIR}/prebuild-start"; mkdir -p "${PB_SNAP}"
for f in compose.yml librechat.yaml console.env.example; do printf '# from an earlier release\n' >>"${GW}/${f}"; done
awk '{ line[NR] = $0 } END { for (i = NR; i > 0; i--) print line[i] }' "${GW}/.env" >"${TMP_DIR}/env-reversed"
printf '\nMINDSTONE_UPDATER_CHOSEN=maybe' >>"${TMP_DIR}/env-reversed"; cp "${TMP_DIR}/env-reversed" "${GW}/.env"; chmod 600 "${GW}/.env"
for f in .env compose.yml librechat.yaml console.env.example console.env; do cp -p "${GW}/${f}" "${PB_SNAP}/${f}"; done
prebuild_start() { local f; for f in .env compose.yml librechat.yaml console.env.example console.env; do cp -p "${PB_SNAP}/${f}" "${GW}/${f}"; done; }
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
prebuild_same() { local f; for f in .env compose.yml librechat.yaml console.env.example; do cmp -s "${PB_SNAP}/${f}" "${GW}/${f}" && [[ "$(mode_of "${PB_SNAP}/${f}")" == "$(mode_of "${GW}/${f}")" ]] || return 1; done; }
no_docker_writes() { ! grep -qE "^docker (tag|image rm) |compose.* (build|stop|restart|down|up|rm)( |$)" "${CALLS}"; }
no_rollback_files() { [[ -z "$(find "${GW}" -maxdepth 1 -name '*.rollback' -print)" ]]; }
PB_MSG="Nothing was built, stopped or started: .env, compose.yml, librechat.yaml and console.env.example are as they were before this run."
# The run did replace them before it stopped: the downloads say so.
fetched() { [[ "${out}" == *"Updated compose.yml; the previous copy is"* && "${out}" == *"Updated librechat.yaml; the previous copy is"* && "${out}" == *"Updated console.env.example; the previous copy is"* ]]; }
pb_images="$(images_of gwimgproj)"
prebuild_start
touch "${INSPECT_DAEMON_ERR}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${INSPECT_DAEMON_ERR}"
check "(prebuild) the images can't be read: stops before the build with its own message, after the files were fetched, and says they are as they were" '[[ "${rc}" != 0 && "${out}" == *"The stack'"'"'s images couldn'"'"'t be read (docker image inspect"* && "${out}" == *"${PB_MSG}"* ]] && fetched'
check "(prebuild) after it: .env byte for byte, compose.yml, librechat.yaml and console.env.example as at the start, modes too; no docker writes, no .rollback file, image ids as before" 'prebuild_same && no_docker_writes && no_rollback_files && [[ "$(images_of gwimgproj)" == "${pb_images}" ]]'
prebuild_start
sed 's/^MINDSTONE_IDENTITY_SIGNING_KEY=.*/MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:short/' "${PB_SNAP}/console.env" >"${GW}/console.env"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
check "(prebuild) the secrets count: stops before the build with its own message, after the files were fetched, and says they are as they were" '[[ "${rc}" != 0 && "${out}" == *"console.env should have 8 secrets set; it has 7."* && "${out}" == *"${PB_MSG}"* ]] && fetched'
check "(prebuild) after the count: .env byte for byte, compose.yml, librechat.yaml and console.env.example as at the start, modes too; no docker writes, no .rollback file" 'prebuild_same && no_docker_writes && no_rollback_files'
prebuild_start
touch "${TERM_AT_CONFIG}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${TERM_AT_CONFIG}"
check "(prebuild) a TERM just before the images are recorded: exits 143, after the files were fetched, and says they are as they were" '[[ "${rc}" == 143 && "${out}" == *"${PB_MSG}"* ]] && fetched'
check "(prebuild) after the TERM: .env byte for byte, compose.yml, librechat.yaml and console.env.example as at the start, modes too; no docker writes, no .rollback file" 'prebuild_same && no_docker_writes && no_rollback_files'
prebuild_start
# A download that fails: compose.yml is already the run's, librechat.yaml can't be fetched.
touch "${CP_FAIL_FETCH_LIBRECHAT}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${CP_FAIL_FETCH_LIBRECHAT}"
check "(prebuild) a download that fails (librechat.yaml, after compose.yml was replaced): stops with its own message and says they are as they were" '[[ "${rc}" != 0 && "${out}" == *"Could not copy "*"/mindstone/librechat.yaml."* && "${out}" == *"Updated compose.yml; the previous copy is"* && "${out}" == *"${PB_MSG}"* ]]'
check "(prebuild) after the failed download: .env byte for byte, compose.yml, librechat.yaml and console.env.example as at the start, modes too; no docker writes, no .rollback file" 'prebuild_same && no_docker_writes && no_rollback_files'
prebuild_start
# A TERM while the file rollback runs (sent by its copy-back of librechat.yaml): it runs to its end.
touch "${INSPECT_DAEMON_ERR}" "${TERM_AT_COPYBACK}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${INSPECT_DAEMON_ERR}"
check "(prebuild) a TERM during the file rollback: it runs to its end and says they are as they were" '[[ "${rc}" != 0 && ! -e "${TERM_AT_COPYBACK}" && "${out}" == *"${PB_MSG}"* ]] && prebuild_same && no_rollback_files'
rm -f "${TERM_AT_COPYBACK}"
prebuild_start
# A copy-back that fails part-way (a full disk on librechat.yaml): the others still go back, and "as they were" isn't said.
touch "${INSPECT_DAEMON_ERR}" "${CP_FAIL_LIBRECHAT}"
run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${INSPECT_DAEMON_ERR}" "${CP_FAIL_LIBRECHAT}"
pb_kept="$(sed -n 's/.*the copies from before this run are in \([^ ]*\)\. Copy them.*/\1/p' <<<"${out}" | head -n 1)"
check "(prebuild) a copy-back that fails: names librechat.yaml and keeps the copies, never says they are as they were" '[[ "${rc}" != 0 && "${out}" == *"but librechat.yaml couldn'"'"'t be put back: the copies from before this run are in "* && "${out}" != *"${PB_MSG}"* && -n "${pb_kept}" && -d "${pb_kept}" ]] && cmp -s "${pb_kept}/librechat.yaml" "${PB_SNAP}/librechat.yaml"'
check "(prebuild) after it: .env, compose.yml and console.env.example as at the start, librechat.yaml whole (the run's), no .rollback file" 'cmp -s "${PB_SNAP}/.env" "${GW}/.env" && cmp -s "${PB_SNAP}/compose.yml" "${GW}/compose.yml" && cmp -s "${PB_SNAP}/console.env.example" "${GW}/console.env.example" && cmp -s "${GW}/librechat.yaml" "${CON_ALT}/mindstone/librechat.yaml" && no_rollback_files'
[[ -z "${pb_kept}" || ! -d "${pb_kept}" ]] || rm -rf "${pb_kept}"
prebuild_start
# A crash in the window while the secrets are written (umask 077): an unbound variable, put into a copy of the installer.
# Under bash 3.2 its EXIT trap sees status 0, so the run must make it non-zero itself; the files keep their modes.
PB_CRASH_INSTALLER="${TMP_DIR}/install-stack-crash.sh"
python3 - "${RUN_INSTALLER:-${INSTALLER}}" "${PB_CRASH_INSTALLER}" <<'INJECT'
import sys
s = open(sys.argv[1]).read()
anchor = '  fill_signing_key_if_empty "${console_env}"\n'
open(sys.argv[2], "w").write(s.replace(anchor, '  : "${SMOKE_UNBOUND_IN_WINDOW}"\n' + anchor) if s.count(anchor) == 1 else "exit 0\n")
INJECT
RUN_INSTALLER="${PB_CRASH_INSTALLER}" run "${GW}" gwimgproj "${GW_ARGS[@]}"
check "(prebuild) a crash in the window (an unbound variable while the secrets are written): exits non-zero and says they are as they were" '[[ "${rc}" != 0 && "${out}" == *"SMOKE_UNBOUND_IN_WINDOW: unbound variable"* && "${out}" == *"${PB_MSG}"* ]]'
check "(prebuild) after the crash: .env byte for byte, compose.yml, librechat.yaml and console.env.example as at the start, modes too (not the umask's 600)" 'prebuild_same && no_docker_writes && no_rollback_files'
prebuild_start
# The same window left with an explicit exit 0: the EXIT trap sees status 0 on every bash (not only 3.2), so the run must still make it non-zero.
PB_EXIT0_INSTALLER="${TMP_DIR}/install-stack-exit0.sh"
python3 - "${RUN_INSTALLER:-${INSTALLER}}" "${PB_EXIT0_INSTALLER}" <<'INJECT'
import sys
s = open(sys.argv[1]).read()
anchor = '  fill_signing_key_if_empty "${console_env}"\n'
open(sys.argv[2], "w").write(s.replace(anchor, '  exit 0\n' + anchor) if s.count(anchor) == 1 else "exit 0\n")
INJECT
RUN_INSTALLER="${PB_EXIT0_INSTALLER}" run "${GW}" gwimgproj "${GW_ARGS[@]}"
check "(prebuild) an exit 0 in the window (any bash): exits non-zero and says they are as they were" '[[ "${rc}" != 0 && "${out}" == *"${PB_MSG}"* ]] && prebuild_same'
prebuild_start
# An INT, a TERM and a HUP at the top of the exit handler (a copy of the installer sends them to itself there, after a
# stop at the images that can't be read): ignored, so none of them exits from inside the handler and skips the rollback.
PB_SIG_INSTALLER="${TMP_DIR}/install-stack-exit-signals.sh"
python3 - "${RUN_INSTALLER:-${INSTALLER}}" "${PB_SIG_INSTALLER}" <<'INJECT'
import sys
s = open(sys.argv[1]).read()
anchor = '  if [[ -n "${ROLLBACK_ARMED:-}" ]]; then\n'
open(sys.argv[2], "w").write(s.replace(anchor, '  kill -INT $$; kill -TERM $$; kill -HUP $$\n' + anchor) if s.count(anchor) == 1 else "exit 0\n")
INJECT
touch "${INSPECT_DAEMON_ERR}"
RUN_INSTALLER="${PB_SIG_INSTALLER}" run "${GW}" gwimgproj "${GW_ARGS[@]}"
rm -f "${INSPECT_DAEMON_ERR}"
check "(prebuild) an INT, a TERM and a HUP at the top of the exit handler: ignored, exits 1 with its own message and says they are as they were" '[[ "${rc}" == 1 && "${out}" == *"The stack'"'"'s images couldn'"'"'t be read (docker image inspect"* && "${out}" == *"${PB_MSG}"* ]] && prebuild_same && no_rollback_files'
prebuild_start
# A stop after the stack has started (the admin account can't be created) keeps the run's files: the stack runs them.
PU="${TMP_DIR}/prebuild-after-up"
touch "${CREATE_USER_FAIL}"
run "${PU}" postupproj --source "${ROOT}" --console-source "${CON_NEW}"
rm -f "${CREATE_USER_FAIL}"
check "(prebuild) a stop after the stack started: the run's own error, and nothing said to be put back" '[[ "${rc}" != 0 && "${out}" == *"Could not create the admin account owner@example.com. The stack is running"* && "${out}" != *"as they were before this run"* ]] && grep -qE "compose.* up -d --remove-orphans$" "${CALLS}"'
check "(prebuild) after it: the files the stack started with are kept (compose.yml, librechat.yaml, console.env.example as fetched; .env as written)" 'cmp -s "${PU}/compose.yml" "${ROOT}/deploy/docker/compose.yml" && cmp -s "${PU}/librechat.yaml" "${CON_NEW}/mindstone/librechat.yaml" && cmp -s "${PU}/console.env.example" "${CON_NEW}/mindstone/.env.example" && [[ "$(value "${PU}/.env" COMPOSE_PROJECT_NAME)" == postupproj ]]'
# An up that fails: the stack may be half started with the run's files, so they are kept.
PU2="${TMP_DIR}/prebuild-up-fails"
touch "${UP_FAIL}"
run "${PU2}" upfailproj --source "${ROOT}" --console-source "${CON_NEW}"
rm -f "${UP_FAIL}"
check "(prebuild) an up that fails: exits non-zero, nothing said to be put back, the files the stack was started with kept" '[[ "${rc}" != 0 && "${out}" == *"stub: up failed"* && "${out}" != *"as they were before this run"* ]] && cmp -s "${PU2}/compose.yml" "${ROOT}/deploy/docker/compose.yml" && cmp -s "${PU2}/librechat.yaml" "${CON_NEW}/mindstone/librechat.yaml" && cmp -s "${PU2}/console.env.example" "${CON_NEW}/mindstone/.env.example" && [[ "$(value "${PU2}/.env" COMPOSE_PROJECT_NAME)" == upfailproj ]]'
cp "${TMP_DIR}/compose-upstream.yml" "${GH}/${NEW_SHA}/deploy/docker/compose.yml"

echo "== (flag) reading Users' agents =="
FLAGCFG="${VOLROOT}/olderflagproj_gateway-runtime/data/config.json"
UNREADABLE="couldn't be read from the gateway's config.json (data/config.json in the olderflagproj_gateway-runtime volume)"
printf '{not json\n' >"${FLAGCFG}"
run "${OF}" olderflagproj --console-source "${CON_OLD}"
check "(flag) a config.json that doesn't parse, a Console that can't sign: refused, naming the file, why, and both ways out" '[[ "${rc}" != 0 && "${out}" == *"${UNREADABLE}: it doesn'"'"'t parse as JSON. This Console can'"'"'t sign requests, which Users'"'"' agents need. Fix config.json (the gateway'"'"'s mindstone doctor names the problem"*"or install a Console release that signs (CONSOLE_REF), then re-run."* ]] && untouched'
run "${OF}" olderflagproj --console-source "${CON_NEW}"
check "(flag) a config.json that doesn't parse, a Console that signs: proceeds, and the flag is never read" '[[ "${rc}" == 0 ]] && ! grep -q "^users-agents read: " "${CALLS}"'
rm -f "${FLAGCFG}"; mkdir -p "${FLAGCFG}"
run "${OF}" olderflagproj --console-source "${CON_OLD}"
check "(flag) a config.json that can't be opened (a folder), a Console that can't sign: refused, saying why" '[[ "${rc}" != 0 && "${out}" == *"${UNREADABLE}: it couldn'"'"'t be opened (EISDIR)."* ]] && untouched'
rmdir "${FLAGCFG}"; printf '{"multiUser":{"enabled":true}}\n' >"${FLAGCFG}"
: >"${IMAGES}"
run "${OF}" olderflagproj --console-source "${CON_OLD}"
check "(flag) no gateway image to read it with, a Console that can't sign: refused, saying why, untouched" '[[ "${rc}" != 0 && "${out}" == *"${UNREADABLE}: there is no gateway image to read it with."* ]] && untouched'
echo "olderflagproj-gateway" >"${IMAGES}"
run "${OF}" olderflagproj --console-source "${CON_OLD}"
check "(flag) read with the image compose built (<project>-gateway) when no container has one: on, so refused with the lockout message" '[[ "${rc}" != 0 && "${out}" == *"${LOCKOUT_MSG}"* ]] && grep -qx "users-agents read: docker run --rm -i --network none --entrypoint node -v olderflagproj_gateway-runtime:/v:ro olderflagproj-gateway -" "${CALLS}"'
echo gateway >"${IMAGES}"
FV="${TMP_DIR}/fresh-older"
run "${FV}" fresholderproj --source "${ROOT}" --console-source "${CON_OLD}"
check "(flag) a fresh install (no volume), a Console that can't sign: proceeds with no key, the flag never read" '[[ "${rc}" == 0 && "${out}" == *"enforcement stays off until it is updated."* ]] && ! grep -q "docker run --rm -i --network none" "${CALLS}"'
printf '{"multiUser":{"enabled":false}}\n' >"${FLAGCFG}"
run "${OF}" olderflagproj --console-source "${CON_OLD}"
check "(lockout) Users' agents off, a Console that can't sign: proceeds with no key, saying enforcement stays off" '[[ "${rc}" == 0 && "${out}" == *"enforcement stays off until it is updated."* && -z "$(value "${OF}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" ]] && grep -qE "compose.* up -d --remove-orphans$" "${CALLS}"'
check "(lockout) nothing stops before the checks: the Ollama stop comes after the build and the derive" '[[ "$(grep -nE "compose.* build$" "${CALLS}" | cut -d: -f1)" -lt "$(grep -nE "compose.* rm --stop --force ollama$" "${CALLS}" | cut -d: -f1)" ]]'
: >"${IMAGES}"

echo "== (guard) a gateway without the marker while Users' agents are on =="
GD="${TMP_DIR}/guard"
mkdir -p "${VOLROOT}/guardproj_gateway-runtime/data"
# An earlier install in GD (this installer, a ref with the marker), whose volume and gateway image the stub then has.
run "${GD}" guardproj --ref "${NEW_SHA}" --console-source "${CON_NEW}"
check "(guard) setup: an install from a GitHub ref with the marker goes ahead, with a key" '[[ "${rc}" == 0 ]] && pub_format "${GD}/gateway.env"'
echo "guardproj_gateway-runtime" >>"${VOLUMES}"; echo gateway >"${IMAGES}"
env_before="$(digest "${GD}/.env")"; genv_before="$(digest "${GD}/gateway.env")"
printf '{"multiUser":{"enabled":true}}\n' >"${VOLROOT}/guardproj_gateway-runtime/data/config.json"
run "${GD}" guardproj --ref "${OLD_SHA}"
check "(guard) Users' agents on, --ref to a gateway without the marker: refused, naming the setting, with no claim about that version" '[[ "${rc}" != 0 && "${out}" == *"predates signed identity (it has no deploy/markers/signed-identity-v1), which Users'"'"' agents need: install a version that has it, or turn multiUser.enabled off first."* && "${out}" != *"would let"* ]]'
check "(guard) refused before anything changed: no build, .env and gateway.env as they were" '! grep -qE "compose.* (build|up)" "${CALLS}" && [[ "$(digest "${GD}/.env")" == "${env_before}" && "$(digest "${GD}/gateway.env")" == "${genv_before}" ]]'
check "(guard) the flag was read from the install's volume with its gateway image, without network" 'grep -qx "users-agents read: docker run --rm -i --network none --entrypoint node -v guardproj_gateway-runtime:/v:ro sha256:5ab1e -" "${CALLS}"'
MINDSTONE_REF="${OLD_SHA}" run "${GD}" guardproj
check "(guard) the same with MINDSTONE_REF: refused" '[[ "${rc}" != 0 && "${out}" == *"multiUser.enabled"* ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
run "${GD}" guardproj --source "${OLD_CHECKOUT}"
check "(guard) the same with a --source checkout without the marker: refused" '[[ "${rc}" != 0 && "${out}" == *"multiUser.enabled"* ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
: >"${IMAGES}"
run "${GD}" guardproj --ref "${OLD_SHA}"
check "(guard) Users' agents can't be read (no gateway image): refused, naming the file and why" '[[ "${rc}" != 0 && "${out}" == *"couldn'"'"'t be read from the gateway'"'"'s config.json (data/config.json in the guardproj_gateway-runtime volume): there is no gateway image to read it with."* ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
echo gateway >"${IMAGES}"
run "${GD}" guardproj --ref "${NEW_SHA}"
check "(guard) Users' agents on, a ref with the marker: installs" '[[ "${rc}" == 0 ]] && pub_format "${GD}/gateway.env"'
touch "${NETDOWN}"
run "${GD}" guardproj --ref "${OLD_SHA}"
rm -f "${NETDOWN}"
check "(guard) GitHub unreachable: stops, saying so, before anything changed" '[[ "${rc}" != 0 && "${out}" == *"couldn'"'"'t be reached to check MindStone-Agent"* ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
printf '{"multiUser":{"enabled":false}}\n' >"${VOLROOT}/guardproj_gateway-runtime/data/config.json"
run "${GD}" guardproj --ref "${OLD_SHA}"
check "(guard) Users' agents off, --ref to a gateway without the marker: installs" '[[ "${rc}" == 0 && "$(value "${GD}/.env" MINDSTONE_REF)" == "${OLD_SHA}" ]]'
check "(guard) that gateway doesn't verify, so no Console key is set up, and it says so" '[[ -z "$(value "${GD}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)" && "${out}" == *"doesn'"'"'t verify it, so no Console key is set up."* ]] && ! grep -q -- "--entrypoint node console" "${CALLS}"'
: >"${IMAGES}"

echo "== (count) a signing key that couldn't be made =="
C="${TMP_DIR}/count"
EXTRA_PATH="${STUB_COUNT}" run "${C}" countproj --source "${ROOT}" --console-source "${CON_NEW}"
check "(count) the run stops at the secrets count, naming 8, before any build" '[[ "${rc}" != 0 && "${out}" == *"console.env should have 8 secrets set; it has 7."* ]] && ! grep -qE "compose.* (build|up)" "${CALLS}" && [[ -z "$(value "${C}/console.env" MINDSTONE_IDENTITY_SIGNING_KEY)" ]]'
# A first install stopped before the build is put back to the start of the run (#590): .env as the run made it before
# writing (empty, but for the fresh install's decision, which --no-agent-sandboxes makes shared and which is kept: #396,
# plan v2.2 2.24 C4), and none of the fetched files. The run is then made again as it was.
check "(prebuild) a first install stopped at the secrets count: .env holds only MINDSTONE_AGENT_SANDBOXES_FRESH=shared again, no compose.yml, librechat.yaml or console.env.example left" '[[ -f "${C}/.env" && "$(cat "${C}/.env")" == "MINDSTONE_AGENT_SANDBOXES_FRESH=shared" && ! -e "${C}/compose.yml" && ! -e "${C}/librechat.yaml" && ! -e "${C}/console.env.example" && "${out}" == *"Nothing was built, stopped or started: .env, compose.yml, librechat.yaml and console.env.example are as they were before this run (except MINDSTONE_AGENT_SANDBOXES_FRESH=shared, kept in .env so the next run sets up the same)."* ]]'
printf 'MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:short\n' >>"${C}/console.env"
run "${C}" countproj --source "${ROOT}" --console-source "${CON_NEW}"
check "(count) a key that isn't ed25519-priv:<base64 of 32 bytes> doesn't count, and the message says what to do" '[[ "${rc}" != 0 && "${out}" == *"should have 8 secrets set; it has 7. A MINDSTONE_IDENTITY_SIGNING_KEY that isn'"'"'t"* ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'

echo "== (entry) the entrypoint on its own =="
PUB1="$(value "${GD}/gateway.env" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS)"
[[ -n "${PUB1}" ]] || PUB1="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(generateIdentityKeys().publicKey)')"
PUB2="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(generateIdentityKeys().publicKey)')"
PUB3="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(generateIdentityKeys().publicKey)')"
PRIV="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(generateIdentityKeys().privateKey)')"
BASE_ENV="${TMP_DIR}/entry-base.env"
printf 'MINDSTONE_AGENT_GATEWAY_TOKEN=entry-smoke-gateway-token-0001\nMINDSTONE_ADMIN_TOKEN_SHA256=%s\n' "$(printf 'entry-smoke-admin' | shasum -a 256 | cut -d' ' -f1)" >"${BASE_ENV}"
with_keys() { cp "${BASE_ENV}" "${TMP_DIR}/entry.env"; [[ "$#" == 0 ]] || printf 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=%s\n' "$1" >>"${TMP_DIR}/entry.env"; }
ER="${TMP_DIR}/entry-runtime"
new_runtime "${ER}" '{"gateway":{"consoleIdentity":{"publicKeys":["'"${PUB3}"'"]}},"multiUser":{"enabled":false}}'
with_keys "${PUB1},${PUB2}"
entry "${ER}" "${TMP_DIR}/entry.env"
check "(entry) two keys, comma-separated: both set, in order, replacing what was there" '[[ "${erc}" == 0 && "$(config_keys "${ER}")" == "[\"${PUB1}\",\"${PUB2}\"]" ]]'
check "(entry) the other settings are kept" '[[ "$(node -e "console.log(JSON.parse(require(\"fs\").readFileSync(process.argv[1], \"utf8\")).multiUser.enabled)" "${ER}/data/config.json")" == false ]]'
with_keys "${PUB2}"
entry "${ER}" "${TMP_DIR}/entry.env"
check "(entry) one key: set" '[[ "${erc}" == 0 && "$(config_keys "${ER}")" == "[\"${PUB2}\"]" ]]'
with_keys
entry "${ER}" "${TMP_DIR}/entry.env"
check "(entry) the variable absent: the key setting is left as it is" '[[ "${erc}" == 0 && "$(config_keys "${ER}")" == "[\"${PUB2}\"]" ]]'
no_var_doctor="$(doctor "${ER}" "${TMP_DIR}/entry.env")"
with_keys ""
entry "${ER}" "${TMP_DIR}/entry.env"
check "(entry) the variable empty: the key setting is removed" '[[ "${erc}" == 0 && "$(config_keys "${ER}")" == absent ]]'
# The same 32 bytes in a non-canonical spelling: the last character's unused low bits set.
NONCANON="$(node -e 'const k = process.argv[1], a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"; console.log(k.slice(0, 50) + a[a.indexOf(k[50]) | 1] + "=")' "${PUB1}")"
check "(entry) setup: the non-canonical spelling decodes to the same key" '[[ "${NONCANON}" != "${PUB1}" && "$(node -e "console.log(Buffer.from(process.argv[1].slice(8), \"base64\").equals(Buffer.from(process.argv[2].slice(8), \"base64\")))" "${NONCANON}" "${PUB1}")" == true ]]'
for bad in "${PRIV}" "${PUB1},${PUB2},${PUB3}" "${PUB1},${PUB1}" "ed25519:not-a-key" "${PUB1};${PUB2}" "," "   " "${PUB1}," "${NONCANON}"; do
  cp "${ER}/data/config.json" "${TMP_DIR}/entry-config-before.json"
  with_keys "${bad}"
  entry "${ER}" "${TMP_DIR}/entry.env"
  check "(entry) a malformed value (${#bad} characters) stops the start, config.json unchanged" '[[ "${erc}" != 0 && "${eout}" == *"MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS must be one or two different ed25519:<base64> public keys"* ]] && cmp -s "${ER}/data/config.json" "${TMP_DIR}/entry-config-before.json"'
  check "(entry) the malformed value isn't shown" '[[ ( ${#bad} -lt 8 || "${eout}" != *"${bad}"* ) && "${eout}" != *"ed25519-priv:"* ]]'
done

echo "== (doctor) the other cases =="
plain_doctor="$(doctor "${ER}" "${NO_ENV}")"
check "(doctor) no key and Users' agents off: passes with a note, no warning" '[[ "${plain_doctor}" == *"[pass] identity.consoleKey: Signed identity isn'"'"'t enforced: no Console key is configured and Users'"'"' agents are off"* && "${plain_doctor}" != *"[warn]"* && "${plain_doctor}" != *"[fail]"* ]]'
printf '{"multiUser":{"enabled":true}}\n' >"${ER}/data/config.json"
flag_doctor="$(doctor "${ER}" "${O}/gateway.env")"
check "(doctor) Users' agents on with an older Console on a stack: fails, naming both fixes (update the Console, or multiUser.enabled off)" '[[ "${flag_doctor}" == *"[fail] identity.consoleKey: Users'"'"' agents are on (multiUser.enabled), but the Console in this stack is older than signed identity"*"Update the Console (run the installer with a Console release that signs), or turn multiUser.enabled off"* ]]'
native_flag_doctor="$(doctor "${ER}" "${NO_ENV}")"
check "(doctor) Users' agents on and no key, not a stack: fails, naming both fixes" '[[ "${native_flag_doctor}" == *"[fail] identity.consoleKey: Users'"'"' agents are on (multiUser.enabled), but no Console public key is configured"*"Update the Console to a release that signs and configure its key on the gateway host, or turn multiUser.enabled off"* ]]'
check "(doctor) with the variable absent, the key set: passes naming the key id (the doctor reads config, not the variable)" '[[ "${no_var_doctor}" == *"[pass] identity.consoleKey: Signed identity is enforced with 1 Console key"* ]]'

echo "== (readme) README B5 step 7, run as written, with its rotation and step 8's switch =="
# The bash blocks from step 7 to the section's Check, in order, one line each: the blocks this group runs. The step's
# count is checked against this list, so a block added to the README or removed from it fails the group; a new block
# gets its line here, its run below as written, and a check of what it does.
README_BLOCKS=(
  "1 the Console's signing key, made once"
  "2 the private key into the Console's .env"
  "3 the public key into config.json"
  "4 the rotation's new key"
  "5 step 8: Users' agents on, and the gateway restarted"
)
readme_expected="${#README_BLOCKS[@]}"
# <checkout> and <console checkout> are this run's folders, and HOME a folder of its own. The mindstone command is the
# one a source install links onto PATH, for <checkout>: this tree's CLI with <checkout>/.runtime, on its own port.
README_DIR="${TMP_DIR}/readme"; mkdir -p "${README_DIR}/home" "${README_DIR}/checkout/.runtime/mindstone/data" "${README_DIR}/console/mindstone" "${README_DIR}/bin"
README_DATA="${README_DIR}/checkout/.runtime/mindstone"
readme_found="$(python3 - "${README_FILE}" "${README_DIR}" <<'PY'
import re, sys, textwrap
text = open(sys.argv[1]).read()
start = text.index("7. **Signed identity**")
end = text.index("\n**Check:**", start)
blocks = [textwrap.dedent(b) for b in re.findall(r"```bash\n(.*?)```", text[start:end], re.S)]
for i, block in enumerate(blocks, 1):
    block = block.replace("<checkout>", sys.argv[2] + "/checkout").replace("<console checkout>", sys.argv[2] + "/console")
    open("%s/block%d.sh" % (sys.argv[2], i), "w").write(block)
print(len(blocks))
PY
)"
if (( readme_found != readme_expected )); then
  if (( readme_found > readme_expected )); then readme_which="a block was added to the step, or one was taken off README_BLOCKS"; else readme_which="a block was removed from the step, or one was named in README_BLOCKS that the step doesn't have"; fi
  echo "README B5 step 7 has ${readme_found} bash blocks, and this group runs ${readme_expected}: ${readme_which}. Name each block in README_BLOCKS, run it below as written, and check what it does. No block was run."
fi
check "(readme) README B5 step 7 has the ${readme_expected} bash blocks this group runs (${readme_found} found)" '[[ "${readme_found}" == "${readme_expected}" ]]'
# gateway.port and MINDSTONE_AGENT_GATEWAY_PORT agree, as README B3's "Using another port" says they must.
printf '{\n  "gateway": {\n    "port": %s\n  }\n}\n' "${README_GPORT}" >"${README_DATA}/config.json"
printf 'APP_TITLE=MindStone Console\nMINDSTONE_IDENTITY_SIGNING_KEY=\n' >"${README_DIR}/console/mindstone/.env"
cat >"${README_DIR}/bin/mindstone" <<EOF
#!/usr/bin/env bash
exec env -i PATH="\${PATH}" HOME="\${HOME}" \${TMPDIR:+"TMPDIR=\${TMPDIR}"} MINDSTONE_AGENT_RUNTIME_DIR="${README_DIR}/checkout/.runtime" MINDSTONE_AGENT_GATEWAY_PORT="${README_GPORT}" node "${ROOT}/packages/mindstone-cli/bin/mindstone.js" "\$@"
EOF
chmod +x "${README_DIR}/bin/mindstone"
readme_cli() { HOME="${README_DIR}/home" "${README_DIR}/bin/mindstone" "$@" >/dev/null 2>&1; }
# readme_run FILE: one block, as written, in this group's HOME with the mindstone command on PATH; each block's file
# name is kept in README_DIR/ran.
: >"${README_DIR}/ran"
readme_run() {
  basename "$1" >>"${README_DIR}/ran"
  PATH="${README_DIR}/bin:${PATH}" HOME="${README_DIR}/home" ONLY_THIS_KEY="${ONLY_THIS_KEY:-}" bash -e "$1" >/dev/null 2>"${README_DIR}/err" || { echo "README block $1 failed: $(head -c 300 "${README_DIR}/err")"; return 1; }
}
readme_all_ran() { local i; for ((i = 1; i <= readme_found; i++)); do grep -qxF "block${i}.sh" "${README_DIR}/ran" || return 1; done; }
with_new_key() { sed 's|"$HOME/.mindstone-console-signing-key"|"$HOME/.mindstone-console-signing-key.new"|g' "$1" >"$1.new.sh"; printf '%s' "$1.new.sh"; }
readme_health() { curl -sf --max-time 2 "http://127.0.0.1:${README_GPORT}/health" 2>/dev/null | grep -qE '"ok": *true'; }
readme_wait_health() { local i; for ((i = 0; i < 300; i++)); do readme_health && return 0; sleep 0.1; done; return 1; }
readme_pid() { tr -d '[:space:]' <"${README_DATA}/gateway/gateway.pid" 2>/dev/null || true; }
readme_alive() { [[ -n "$1" ]] && kill -0 "$1" 2>/dev/null; }
readme_multiuser() { node -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); console.log(String((c.multiUser || {}).enabled))' "${README_DATA}/config.json"; }
# The users_agents_turned_on lines the CLI wrote to the data folder's audit (0 when there is no audit yet).
readme_audits() { [[ -f "${README_DATA}/admin/audit.jsonl" ]] || { echo 0; return; }; grep -c '"action":"users_agents_turned_on".*"source":"cli"' "${README_DATA}/admin/audit.jsonl" || true; }
# The config's gateway.port, the port the CLI's own health checks (gateway start, restart, status) use.
readme_port() { node -e 'const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).gateway || {}; console.log(g.port === undefined ? "absent" : String(g.port))' "${README_DATA}/config.json"; }
readme_doctor() { DOCTOR_IDS="multiUser." doctor "${README_DIR}/checkout/.runtime" "${NO_ENV}" MINDSTONE_AGENT_DATA_DIR="${README_DATA}"; }
# config_keys and verify read RUNTIME/data/config.json: the checkout's config, seen through a runtime folder.
README_RT="${README_DIR}/rt"; mkdir -p "${README_RT}/data"
readme_config() { cp "${README_DATA}/config.json" "${README_RT}/data/config.json"; }
readme_steps() {
  # The gateway is running first, as step B3 leaves it ("Start the gateway first (step B3)").
  readme_cli gateway start || true
  readme_wait_health || true
  readme_started_pid="$(readme_pid)"
  check "(readme) setup: the checkout's gateway is running, as step B3 leaves it, and answers /health on its port" 'readme_alive "${readme_started_pid}" && readme_health'
  readme_ok=1
  for block in 1 2 3; do readme_run "${README_DIR}/block${block}.sh" || readme_ok=0; done
  readme_config
  check "(readme) the three steps run as written: the key file is 600, config.json gets one public key, the Console's .env one key line" '[[ "${readme_ok}" == 1 && "$(node -e "console.log((require(\"fs\").statSync(process.argv[1]).mode & 0o777).toString(8))" "${README_DIR}/home/.mindstone-console-signing-key")" == 600 && "$(grep -c "^MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:" "${README_DIR}/console/mindstone/.env")" == 1 && "$(config_keys "${README_RT}")" =~ ^\[\"ed25519:[A-Za-z0-9+/]{43}=\"\]$ ]]'
  check "(readme) the Console's key verifies against the gateway's config" '[[ "$(verify "${README_RT}" "${README_DIR}/console/mindstone/.env")" == *"\"own\":\"signed\""* ]]'
  cp "${README_DIR}/console/mindstone/.env" "${README_DIR}/console-before-rotation.env"
  readme_ok=1
  readme_run "${README_DIR}/block4.sh" || readme_ok=0
  readme_run "$(with_new_key "${README_DIR}/block3.sh")" || readme_ok=0
  readme_config
  two_keys="$(config_keys "${README_RT}")"
  readme_run "$(with_new_key "${README_DIR}/block2.sh")" || readme_ok=0
  ONLY_THIS_KEY=1 readme_run "$(with_new_key "${README_DIR}/block3.sh")" || readme_ok=0
  mv "${README_DIR}/home/.mindstone-console-signing-key.new" "${README_DIR}/home/.mindstone-console-signing-key"
  readme_config
  check "(readme) rotation as written: two keys while both are accepted, then only the new one" '[[ "${readme_ok}" == 1 && "${two_keys}" =~ ^\[\"ed25519:[^\"]+\",\"ed25519:[^\"]+\"\]$ && "$(config_keys "${README_RT}")" =~ ^\[\"ed25519:[A-Za-z0-9+/]{43}=\"\]$ ]]'
  readme_verify="$(verify "${README_RT}" "${README_DIR}/console/mindstone/.env" "${README_DIR}/console-before-rotation.env")"
  check "(readme) after the rotation the new key verifies and the old one is refused" '[[ "${readme_verify}" == *"\"own\":\"signed\""* && "${readme_verify}" == *"\"old\":\"identity_signature_invalid\""* ]]'
  # Block 5, step 8: Users' agents on (the CLI refuses with no Console key, which step 7 left in config.json), then
  # the gateway restarted. Before it, Users' agents are off and the gateway is the one started above.
  readme_multiuser_before="$(readme_multiuser)"
  readme_doctor_before="$(readme_doctor)"
  readme_pid_before="$(readme_pid)"
  readme_audit_before="$(readme_audits)"
  # The CLI's restart checks health on config.json's gateway.port (19789 when it is absent), so block 5 runs only
  # while the earlier blocks have kept it: a README change that drops it fails this row, and probes no other port.
  readme_port_before="$(readme_port)"
  check "(readme) before block 5, config.json keeps gateway.port ${README_GPORT}, the port the CLI's health checks use (it has ${readme_port_before})" '[[ "${readme_port_before}" == "${README_GPORT}" ]]'
  readme_ok=1
  if [[ "${readme_port_before}" == "${README_GPORT}" ]]; then
    readme_run "${README_DIR}/block5.sh" || readme_ok=0
  else
    readme_ok=0; echo "Block 5 was not run: config.json lost gateway.port, so the CLI's restart would check health on another port."
  fi
  readme_wait_health || true
  readme_pid_after="$(readme_pid)"
  readme_doctor_after="$(readme_doctor)"
  check "(readme) block 5 (step 8) as written turns Users' agents on: off before, then multiUser.enabled true in config.json, and the doctor's multiUser.identity and multiUser.migration pass" '[[ "${readme_ok}" == 1 && "${readme_multiuser_before}" != true && "${readme_doctor_before}" == *"[pass] multiUser.migration: Users'"'"' agents are off; no migration is needed"* && "$(readme_multiuser)" == true && "${readme_doctor_after}" == *"[pass] multiUser.identity: Users'"'"' agents are on, and the user a request names is verified"* && "${readme_doctor_after}" == *"[pass] multiUser.migration: The multi-user migration marker is version 1"* && "${readme_doctor_after}" != *"[fail]"* ]]'
  check "(readme) block 5 (step 8) as written restarts the gateway: a new process answers /health on the checkout's port, and the one before it is gone" '[[ "${readme_pid_after}" != "${readme_pid_before}" ]] && readme_alive "${readme_pid_after}" && ! readme_alive "${readme_pid_before}" && readme_health'
  check "(readme) block 5 (step 8) as written records the switch: one users_agents_turned_on audit line from the CLI, none before" '[[ "${readme_audit_before}" == 0 && "$(readme_audits)" == 1 ]]'
  check "(readme) every bash block of the step ran as written (blocks 1 to ${readme_found})" 'readme_all_ran'
  readme_cli gateway stop || true
}
if (( readme_found == readme_expected )); then readme_steps; fi

[[ "${FAILED}" == 0 ]] || { echo "${FAILED} check(s) failed." >&2; exit 1; }
echo "Install signing key smoke passed."
completed=1
