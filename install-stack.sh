#!/usr/bin/env bash
# MindStone, the whole stack in Docker (#171): the MindStone-Agent gateway, the
# MindStone Console and MongoDB, set up and started with one command.
#
#   curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | bash
#
# Re-running it updates the stack. Secrets are generated once, into 600 files,
# and never printed; existing secrets and data are never replaced.
#
# Everything runs inside main(), called on the last line, so a download cut off
# part-way runs nothing.
set -euo pipefail

MSA_REPO="MindStone-Agent/MindStone-Agent"
CONSOLE_REPO="MindStone-Agent/mindstone-console"
RAW_MSA="https://raw.githubusercontent.com/${MSA_REPO}"
RAW_CONSOLE="https://raw.githubusercontent.com/${CONSOLE_REPO}"
CONSOLE_GIT_URL="https://github.com/${CONSOLE_REPO}.git"
MSA_GIT_URL="https://github.com/${MSA_REPO}.git"
# The Console is built from a local shallow clone at the pinned ref (#174), so Docker applies the
# Console's .dockerignore (it doesn't to a git-URL build context). It lives in the install folder.
CONSOLE_CLONE_NAME="console-src"
# The MindStone-Agent checkout this script sits in, when it is run from one
# (empty for curl | bash).
SCRIPT_CHECKOUT=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_CHECKOUT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || SCRIPT_CHECKOUT=""
  [[ -n "${SCRIPT_CHECKOUT}" && -f "${SCRIPT_CHECKOUT}/deploy/docker/compose.yml" ]] || SCRIPT_CHECKOUT=""
fi
INSTALL_URL="${RAW_MSA}/main/install-stack.sh"
DEFAULT_DIR_NAME=".mindstone-stack"
# The file that marks a folder as this installer's, so --dir never takes over another folder.
MARKER=".mindstone-stack"
HOST_OLLAMA_URL="http://host.docker.internal:11434/v1"
STACK_OLLAMA_URL="http://ollama:11434/v1"
# Everything the installer creates in the install folder, and nothing else:
# the printed delete removes exactly these.
CREATED_FILES=(compose.yml compose.project.yml compose.project-caseless.yml compose.agent-sandboxes.yml librechat.yaml console.env.example .env gateway.env console.env search.env admin-password .admin-created "${MARKER}")

usage() {
  cat <<'USAGE'
MindStone stack installer: the MindStone-Agent gateway, the MindStone Console and
MongoDB in Docker.

Usage:
  install-stack.sh [options]

Options:
  --dir PATH            Install folder. Default: ~/.mindstone-stack. It must be new,
                        empty, or an earlier stack install
  --ref REF             MindStone-Agent git ref to install: a release tag (v0.3.5-beta),
                        a branch or a full commit. Default: main. .env keeps the commit
                        it is at, which the host updater reads, and the ref as given
  --console-ref REF     MindStone Console git ref to install, the same way. Default: main
  --source PATH         Build MindStone-Agent from this local checkout instead of
                        GitHub: a fork, or a private copy. --ref is then not used,
                        and the checkout is built as it is, local changes included
  --console-source PATH Build the MindStone Console from this local checkout
  --from-github         Build both from GitHub again (undoes the two above)
  --admin-email EMAIL   Create the Console admin without prompts: the password is
                        generated into <dir>/admin-password (mode 600), never printed
  --admin-name NAME     The admin's display name, 3 to 80 characters. Default: Admin
  --console-port N      The Console's port on 127.0.0.1. Default: 3080. A port you give is
                        never changed: if it is in use the installer stops. Without one, a
                        busy default is replaced by a free port (you are asked at a
                        terminal; otherwise the next free one, 3081 to 3099)
  --gateway-port N      The gateway's port on 127.0.0.1. Default: 19789. The same way
                        (otherwise the next free one, 19790 to 19809)
  --with-ollama         Also run Ollama in a container (Linux, or no Ollama on this machine)
  --without-ollama      Go back to Ollama on this machine (undoes --with-ollama)
  --ollama-url URL      Ollama as the gateway container sees it, ending in /v1.
                        Default: http://host.docker.internal:11434/v1
  --with-updater        The host updater lets an admin update the stack from the Console: run
                        every minute by launchd (macOS) or a systemd user timer (Linux), it acts
                        only when an admin presses Update, and installs a published release by
                        commit, with a backup, a health check and rollback. It is on by default
                        where it can run (python3, launchd or a systemd user session), except
                        for an install built from local checkouts; with this flag the run fails
                        if it can't be installed. The choice is remembered
  --without-updater     Turn the host updater off and remove it; the choice is remembered
  --users-agents on|off Users' agents (each person's own agents) on or off, for a fresh
                        install only: set before the stack first starts, with the same
                        checks, migration and audit as the Console's switch. On needs a
                        Console that signs (its key is set up in this run). An install
                        that has started before is switched in the Console instead
                        (Settings, Users' agents): there this option is refused, unless
                        it gives the value Users' agents already have (it changes nothing)
                        and core's checks pass on that config; otherwise run it without
                        the option
  --project PATH        Approve PATH as the agent's project folder (#613): the sandbox mounts it
                        read-write at /workspace/project, with its .git read-only, and runs
                        as the folder's owner. It must be a git clone (run git init first). A
                        home folder, a system folder, a hidden folder in your home, the install
                        folder and a root-owned folder are refused. Kept in .env, so a re-run
                        keeps it; run again with another PATH to change it. Not to be confused
                        with MINDSTONE_PROJECT below, the Docker Compose project name
  --no-project          Remove the approval: the sandbox no longer mounts the folder (the folder
                        itself is never touched)
  --agent-sandboxes     Per-agent sandboxes: each agent's shell tools run in a sandbox of its own,
                        made on demand by an engine guard, the one service with the Docker socket.
                        Native rootful Linux Docker only for now (other engines are refused: they
                        haven't been tested yet). A fresh install gets them by default where the
                        engine is accepted, and otherwise uses the shared sandbox and says why; an
                        existing install gets them only with this option, which refuses, changing
                        nothing, when they can't run here. Kept in .env, so a re-run and an update
                        keep them. It prints what changes for your agents before it applies
  --no-agent-sandboxes  Remove per-agent sandboxes (this install's sandbox containers and networks
                        first) and go back to the shared sandbox; on a fresh install, don't set
                        them up
  --project-agent ID    With per-agent sandboxes and a project folder: the configured agent that
                        gets the folder (only that agent has it). Default: default. An agent id of
                        lower-case letters, digits, _ and -. Kept in .env with the folder
  --uninstall           Stop and remove the stack's containers. Data is kept; a project folder's
                        approval is removed (the folder itself is never touched), and so are
                        per-agent sandboxes (a reinstall needs --agent-sandboxes again)
  --help                Show this help

Environment (only these names are read; COMPOSE_* and the other variables
compose.yml uses come from <dir>/.env only, and are unset for the installer's
own docker compose commands):
  MINDSTONE_DIR, MINDSTONE_REF, CONSOLE_REF
  CONSOLE_PORT               same as --console-port (the flag wins). Default: 3080
  MINDSTONE_GATEWAY_PORT     same as --gateway-port (the flag wins). Default: 19789
  MINDSTONE_PROJECT          the Docker Compose project name. Default: mindstone-stack.
                             It isn't the project folder: only --project sets that
  MINDSTONE_OLLAMA_BASE_URL  same as --ollama-url
Give a port with its flag, as in
  curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | \
    bash -s -- --console-port 3090 --admin-email you@example.com
A variable goes on bash, not on curl: CONSOLE_PORT=3090 bash -s -- ...

Your own changes to the stack (a GPU for Ollama, extra mounts) go in
<dir>/compose.override.yml: the installer uses it and never overwrites it.

Don't run this with sudo: add yourself to the docker group instead.
USAGE
}

log() { printf '\033[38;5;214m[MindStone]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[MindStone warning]\033[0m %s\n' "$*" >&2; }
fail() {
  printf '\033[31m[MindStone install error]\033[0m %s\n' "$*" >&2
  [[ -z "${ROLLBACK_ARMED}" ]] || rollback_refused_build
  exit 1
}
# A run that stops between the start of the build and the stack's start (#394: a refusal, a failed build, a crash, an
# interrupt): the stack's images go back to the ids they had before it (a tag the build added is taken off), and .env,
# compose.yml, librechat.yaml and console.env.example to what they were, so a later `docker compose up` (or the
# Console's restart, which reads librechat.yaml) runs what was running, never what was refused. main records them
# and arms this from just before the build until gateway.env has its key.
# A run that stops earlier, after the stack's files are fetched and before the build (#590: a failed download, the
# secrets count, the images that can't be read, a crash, an interrupt), puts back the files only: main arms that part
# (ROLLBACK_FILES_ARMED) from the fetch, and the EXIT trap runs it. Both are cleared before the stack starts.
# dc()'s switches (never taken from the calling shell): DC_NO_OVERRIDE leaves compose.override.yml out, DC_NO_PROJECT the
# project folder's files.
DC_NO_OVERRIDE=""
DC_NO_PROJECT=""
ROLLBACK_ARMED=""
ROLLBACK_FILES_ARMED=""
ROLLBACK_IMAGES=""
ROLLBACK_FILES_DIR=""
ROLLBACK_FILES=(compose.yml librechat.yaml console.env.example compose.project.yml compose.project-caseless.yml compose.agent-sandboxes.yml)
rollback_refused_build() {
  local name id now images_failed=""
  # A rollback can't be cut short by Ctrl-C or a TERM: it always runs to its end. A Ctrl-C still reaches the docker call
  # running then, which docker may cancel; the read-back below then names that tag.
  trap '' INT TERM
  ROLLBACK_ARMED=""
  ROLLBACK_FILES_ARMED=""
  # Each tag is then read back: what docker says it names now, not whether the command succeeded (the image it should
  # name may be gone). One that isn't back, or that docker can't read back, is named, and the stack isn't called as it
  # was.
  while read -r name id; do
    [[ -n "${name}" ]] || continue
    if [[ -n "${id}" ]]; then
      docker tag "${id}" "${name}" >/dev/null 2>&1 </dev/null || true
    else
      docker image rm "${name}" >/dev/null 2>&1 </dev/null || true
    fi
    now="$(image_id "${name}")" || now="(unreadable)"
    [[ "${now}" != "${id}" ]] || continue
    images_failed+=" ${name}"
    if [[ -n "${id}" ]]; then
      printf '\033[31m[MindStone install error]\033[0m %s\n' "The image ${name} couldn't be put back to ${id}: tag it back before the next docker compose up." >&2
    else
      printf '\033[31m[MindStone install error]\033[0m %s\n' "The image ${name} couldn't be taken off (it wasn't there before this run): remove it before the next docker compose up." >&2
    fi
  done <<<"${ROLLBACK_IMAGES}"
  if put_back_files && [[ -z "${images_failed}" ]]; then
    printf '\033[38;5;214m[MindStone]\033[0m %s\n' "Nothing was stopped or started: the stack's images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run${AGENT_FRESH_KEPT}${AGENT_SWEPT}." >&2
  fi
}
# A run that stops after the stack's files are fetched and before the build (#590): the files only. Nothing was built.
# Run only from on_exit_rollback, which already ignores INT, TERM and HUP.
rollback_fetched_files() {
  ROLLBACK_FILES_ARMED=""
  if put_back_files; then
    printf '\033[38;5;214m[MindStone]\033[0m %s\n' "Nothing was built, stopped or started: .env, compose.yml, librechat.yaml and console.env.example are as they were before this run${AGENT_FRESH_KEPT}${AGENT_SWEPT}." >&2
  fi
}
# .env and the files the run downloaded, from the copies main saved (byte for byte, with their modes, whatever the
# umask when the run stops; .env's before this run first wrote it): each written beside itself, then renamed over it,
# so a file is the old one or the run's, never part of one (a full disk). A file that can't be put back doesn't stop
# the others; then the saved copies (.env's among them) are kept and named, and this returns 1.
put_back_files() {
  local file failed=""
  if [[ -n "${ENV_FILE:-}" && -f "${ENV_FILE}" && -n "${ROLLBACK_FILES_DIR}" && -f "${ROLLBACK_FILES_DIR}/.env" ]]; then
    if cp -p "${ROLLBACK_FILES_DIR}/.env" "${ENV_FILE}.rollback" && mv -f "${ENV_FILE}.rollback" "${ENV_FILE}"; then :
    else rm -f "${ENV_FILE}.rollback"; failed+=" .env"; fi
  fi
  if [[ -n "${ROLLBACK_FILES_DIR}" && -n "${INSTALL_DIR:-}" ]]; then
    for file in "${ROLLBACK_FILES[@]}"; do
      if [[ -f "${ROLLBACK_FILES_DIR}/${file}" ]]; then
        if cp -p "${ROLLBACK_FILES_DIR}/${file}" "${INSTALL_DIR}/${file}.rollback" && mv -f "${INSTALL_DIR}/${file}.rollback" "${INSTALL_DIR}/${file}"; then :
        else rm -f "${INSTALL_DIR}/${file}.rollback"; failed+=" ${file}"; fi
      else
        rm -f "${INSTALL_DIR}/${file}" || failed+=" ${file}"
      fi
    done
  fi
  if [[ -n "${failed}" ]]; then
    printf '\033[31m[MindStone install error]\033[0m %s\n' "Nothing was stopped or started${AGENT_SWEPT}, but${failed} couldn't be put back: the copies from before this run are in ${ROLLBACK_FILES_DIR:-(none)}. Copy them into ${INSTALL_DIR:-the install folder} before the next docker compose up or Console restart." >&2
    # Kept: on_exit_rollback removes the folder only while this names it.
    ROLLBACK_FILES_DIR=""
    return 1
  fi
  return 0
}
# image_id NAME: the id of the image the tag NAME names, or nothing when docker says there is no such image. Returns 1
# when docker can't say (the daemon not answering, say): a failed inspect counts as "no such image" only when docker
# says so, since both exit 1.
image_id() {
  local id
  if id="$(docker image inspect -f '{{.Id}}' "$1" 2>/dev/null </dev/null)"; then printf '%s' "${id}"; return 0; fi
  [[ "$(docker image inspect -f '{{.Id}}' "$1" 2>&1 >/dev/null </dev/null)" == *"No such image"* ]]
}
# A service's own image in `docker compose config --format json` on stdin (indented two spaces a level, as Compose
# prints it): its image:, or nothing when it names none. Read only inside that service's block of services.
service_image() {
  awk -v want="    \"$1\": {" '
    !in_s { if ($0 == "  \"services\": {") in_s = 1; next }
    !in_v { if ($0 ~ /^  [}]/) exit; if ($0 == want) in_v = 1; next }
    /^    [}]/ { exit }
    /^      "image": "/ { sub(/^      "image": "/, ""); sub(/",?$/, ""); print; exit }'
}
# Armed means the build has started and the stack hasn't: however the run ends (a crash under set -e or set -u, an
# interrupt, a kill), the rollback runs. Decided by ROLLBACK_ARMED, never by $?: bash 3.2 gives an EXIT trap status 0
# after an unbound-variable error, so an armed exit is made non-zero here. Before the build, from the fetch on
# (ROLLBACK_FILES_ARMED), the files are put back the same way, a fail() included (#590). The run is ending, so INT,
# TERM and HUP are ignored from the handler's second line on: one arriving now can't exit from inside it and skip the
# rollback. The status is read first, since trap itself sets $? to 0.
on_exit_rollback() {
  local status=$?
  trap '' INT TERM HUP
  if [[ -n "${ROLLBACK_ARMED:-}" ]]; then
    rollback_refused_build
    [[ "${status}" -ne 0 ]] || status=1
  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" ]]; then
    rollback_fetched_files
    [[ "${status}" -ne 0 ]] || status=1
  fi
  [[ -z "${ROLLBACK_FILES_DIR:-}" ]] || rm -rf "${ROLLBACK_FILES_DIR}"
  exit "${status}"
}
trap on_exit_rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Helpers. Values are passed to awk through the environment, never as
# arguments, so a secret doesn't show in the process list either.

# The value of KEY in an env file (empty when missing). Only for use in $(...).
env_get() {
  [[ -f "$1" ]] || return 0
  K="$2" awk -F= '$1 == ENVIRON["K"] { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$1"
}

# Set KEY in an env file to the value read from stdin (printf is a shell
# builtin, so piping a secret in doesn't show it either): replace the line if
# the key is there, append it if not. The file ends up mode 600.
env_set() {
  local file="$1" key="$2" value tmp
  value="$(cat)"
  tmp="$(mktemp "${file}.XXXXXX")"
  chmod 600 "${tmp}"
  K="${key}" V="${value}" awk '
    BEGIN { done = 0 }
    $0 ~ "^" ENVIRON["K"] "=" { if (!done) { print ENVIRON["K"] "=" ENVIRON["V"]; done = 1 }; next }
    { print }
    END { if (!done) print ENVIRON["K"] "=" ENVIRON["V"] }
  ' "${file}" >"${tmp}"
  mv -f "${tmp}" "${file}"
}

# Remove KEY from an env file.
env_unset() {
  local file="$1" key="$2" tmp
  [[ -f "${file}" ]] || return 0
  tmp="$(mktemp "${file}.XXXXXX")"
  chmod 600 "${tmp}"
  K="${key}" awk '$0 !~ "^" ENVIRON["K"] "=" { print }' "${file}" >"${tmp}"
  mv -f "${tmp}" "${file}"
}

random_hex() {
  # $1 bytes of randomness, as hex.
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$1"
  else
    od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'
  fi
}

random_base64() {
  # $1 bytes of randomness, as base64 on one line.
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 "$1"
  else
    head -c "$1" /dev/urandom | base64
  fi | tr -d '\r\n'
}

# ---------------------------------------------------------------------------
# Signed identity (#394, docs/gateway/SIGNED_IDENTITY.md). The Console signs the identity it forwards with a key only
# it holds (console.env's MINDSTONE_IDENTITY_SIGNING_KEY); the gateway verifies with the public half. Both are set up
# here, in one run, and only when the Console and the gateway being installed both support it.
GATEWAY_IDENTITY_MARKER="deploy/markers/signed-identity-v1"
# Run with node in the Console image just built, which reads console.env: prints NO_SIGNER when the image doesn't
# carry the signer's marker (a Console older than signed identity), NO_KEY when console.env has no usable key, and
# otherwise the public key and its id. Never the private key. install-stack.ps1 runs the same script.
read -r -d '' DERIVE_CONSOLE_KEY_JS <<'JS' || true
const fs = require("fs");
const crypto = require("crypto");
if (!fs.existsSync("/app/packages/api/markers/signed-identity-signer-v1")) {
  console.log("NO_SIGNER");
  process.exit(0);
}
const match = /^ed25519-priv:([A-Za-z0-9+/]{43}=)$/.exec(process.env.MINDSTONE_IDENTITY_SIGNING_KEY || "");
const seed = match ? Buffer.from(match[1], "base64") : Buffer.alloc(0);
if (seed.length !== 32) {
  console.log("NO_KEY");
  process.exit(0);
}
try {
  const privateKey = crypto.createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]), format: "der", type: "pkcs8" });
  const spki = crypto.createPublicKey(privateKey).export({ format: "der", type: "spki" });
  const raw = spki.subarray(spki.length - 32);
  console.log("PUBLIC_KEY=ed25519:" + raw.toString("base64"));
  console.log("KEY_ID=" + crypto.createHash("sha256").update(raw).digest("hex").slice(0, 16));
} catch {
  console.log("NO_KEY");
}
JS
# Run with node in this install's gateway image, its data volume mounted read-only at /v, no network: whether Users'
# agents are on (multiUser.enabled true, as the gateway reads it). Prints on, off (no config yet), or "unknown: " and why.
read -r -d '' USERS_AGENTS_JS <<'JS' || true
const fs = require("fs");
let text;
try {
  text = fs.readFileSync("/v/data/config.json", "utf8");
} catch (error) {
  console.log(error && error.code === "ENOENT" ? "off" : "unknown: it couldn't be opened (" + ((error && error.code) || "error") + ")");
  process.exit(0);
}
let config;
try {
  config = JSON.parse(text.replace(/^\uFEFF/, ""));
} catch {
  console.log("unknown: it doesn't parse as JSON");
  process.exit(0);
}
console.log(config && config.multiUser && config.multiUser.enabled === true ? "on" : "off");
JS
# Run with node in the MindStone-Agent image just built, in its working folder: whether it carries the gateway's
# verifier (signed identity's code, packages/mindstone-gateway/dist/identity-signature.js). Prints HAS_VERIFIER or
# NO_VERIFIER. This covers a build context or a compose.override.yml that the files' marker can't speak for.
read -r -d '' GATEWAY_VERIFIER_JS <<'JS' || true
const fs = require("fs");
console.log(fs.existsSync("packages/mindstone-gateway/dist/identity-signature.js") ? "HAS_VERIFIER" : "NO_VERIFIER");
JS

# Whether the MindStone-Agent being installed verifies signed identity: its files (a local checkout, or GitHub at the
# pinned ref) carry the marker. Prints yes or no; returns 1 when GitHub can't be reached.
gateway_verifies_identity() {
  local files="$1" code
  if [[ "${files}" == /* ]]; then
    if [[ -f "${files}/${GATEWAY_IDENTITY_MARKER}" ]]; then printf yes; else printf no; fi
    return 0
  fi
  code="$(curl -sSL --retry 3 -o /dev/null -w '%{http_code}' "${files}/${GATEWAY_IDENTITY_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200) printf yes ;;
    404) printf no ;;
    *) return 1 ;;
  esac
}

# Whether the Console being installed signs identity: its files (a local checkout, the installer's clone, or GitHub at
# the pinned ref) carry the signer's marker. Prints yes or no; returns 1 when GitHub can't be reached.
CONSOLE_SIGNER_MARKER="packages/api/markers/signed-identity-signer-v1"
console_signs_identity() {
  local files="$1" code
  if [[ "${files}" == /* ]]; then
    if [[ -f "${files}/${CONSOLE_SIGNER_MARKER}" ]]; then printf yes; else printf no; fi
    return 0
  fi
  code="$(curl -sSL --retry 3 -o /dev/null -w '%{http_code}' "${files}/${CONSOLE_SIGNER_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200) printf yes ;;
    404) printf no ;;
    *) return 1 ;;
  esac
}

# The gateway image a read of its volume runs (#842): the one its containers use; else the image the stack builds by
# the name the build's rollback gives it, its image: in the resolved config (compose.override.yml's included); else
# Compose's own name, <project>-gateway (an override not built yet, before this run's build). Only an image docker has;
# nothing when there is none.
gateway_read_image() {
  local image="" config_json="" name
  if [[ -f "${INSTALL_DIR}/compose.yml" ]]; then
    image="$(dc images -q gateway 2>/dev/null | head -n 1)" || image=""
    [[ -z "${image}" ]] || { printf '%s' "${image}"; return 0; }
    # The rollback's read, its options in another order: that line is a mutation anchor, and must stay the only one.
    config_json="$(dc config --no-env-resolution --format json 2>/dev/null)" || config_json=""
  fi
  name="$(service_image gateway <<<"${config_json}")"
  if [[ -n "${name}" ]] && docker image inspect "${name}" >/dev/null 2>&1; then printf '%s' "${name}"; return 0; fi
  docker image inspect "${COMPOSE_PROJECT_NAME}-gateway" >/dev/null 2>&1 || return 0
  printf '%s' "${COMPOSE_PROJECT_NAME}-gateway"
}

# Whether Users' agents are on in this install's gateway: on, off, or "unknown: " and why. Off when it has no data volume
# yet (a fresh install has no flag).
# Read with its own gateway image (gateway_read_image), without network.
users_agents_state() {
  local volume="${COMPOSE_PROJECT_NAME}_gateway-runtime" image out
  docker volume inspect "${volume}" >/dev/null 2>&1 || { printf off; return 0; }
  image="$(gateway_read_image)"
  [[ -n "${image}" ]] || { printf 'unknown: there is no gateway image to read it with'; return 0; }
  out="$(docker run --rm -i --network none --entrypoint node -v "${volume}:/v:ro" "${image}" - <<<"${USERS_AGENTS_JS}" 2>/dev/null)" || out=""
  case "${out}" in
    on | off | "unknown: "*) printf '%s' "${out}" ;;
    *) printf "unknown: the gateway image couldn't read the volume" ;;
  esac
}

# --users-agents (#555): set for a fresh install only. An install whose gateway volume holds a config is switched in the
# Console or with mindstone config instead; the sentence is scripts/stack-users-agents.mjs's (install-stack.ps1 has it
# too).
USERS_AGENTS_EXISTING_TEXT="This install's gateway already has a config, so the installer doesn't change Users' agents here. Turn them on or off in the Console (Settings, Users' agents), or on the gateway host with mindstone config --section multiUser (on the Docker stack: docker compose exec gateway ./scripts/mindstone config --section multiUser). Nothing was changed."
# Run with node in this install's gateway image, its data volume mounted read-only at /v, no network: whether the
# volume holds a gateway config (a link counts, as init-runtime counts it). Prints present, absent, or unknown.
read -r -d '' GATEWAY_CONFIG_JS <<'JS' || true
const fs = require("fs");
try {
  fs.lstatSync("/v/data/config.json");
  console.log("present");
} catch (error) {
  console.log(error && error.code === "ENOENT" ? "absent" : "unknown");
}
JS
# Whether this install's gateway volume holds a config, read before anything is written: present, absent (no volume,
# or no config in it), or unknown (no image to read it with, or the read failed). Only present refuses here; the
# gateway image just built checks again after the build (users_agents_step check), so unknown isn't a pass.
gateway_config_state() {
  local volume="${COMPOSE_PROJECT_NAME}_gateway-runtime" image out
  docker volume inspect "${volume}" >/dev/null 2>&1 || { printf absent; return 0; }
  # Its own gateway image (gateway_read_image).
  image="$(gateway_read_image)"
  [[ -n "${image}" ]] || { printf unknown; return 0; }
  out="$(docker run --rm -i --network none --entrypoint node -v "${volume}:/v:ro" "${image}" - <<<"${GATEWAY_CONFIG_JS}" 2>/dev/null)" || out=""
  case "${out}" in
    present | absent) printf '%s' "${out}" ;;
    *) printf unknown ;;
  esac
}
# users_agents_step check|apply on|off KEY: scripts/stack-users-agents.mjs in the gateway image just built, against the
# install's volume, with KEY as the Console's key (the one this run has just set up; empty is no key). Both runs are
# given it on their command line, ahead of gateway.env, which is written only after the step, so a refusal or a stop
# here leaves gateway.env as it was. check runs with the image's node only (no entrypoint) and writes nothing; apply
# runs through the entrypoint, which writes config.json and the Console's key first, then core's
# applyUsersAgentsChange. A refusal stops the run with core's sentence (the rollback is still armed). An image without
# the step (older than --users-agents) stops it too. A check that answers unchanged (a rerun with the value the install
# already has) sets USERS_AGENTS_UNCHANGED, and then nothing is applied.
users_agents_step() {
  local out="" rc=0 line volume_note=""
  if [[ "$1" == check ]]; then
    out="$(dc run --rm --no-deps -e "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$3" -T --entrypoint node gateway scripts/stack-users-agents.mjs check "$2" </dev/null 2>&1)" || rc=$?
  else
    out="$(dc run --rm --no-deps -e "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$3" -T gateway node scripts/stack-users-agents.mjs apply "$2" </dev/null 2>&1)" || rc=$?
  fi
  line="$(grep -E '^USERS_AGENTS_(OK|REFUSED) ' <<<"${out}" | tail -n 1)" || line=""
  case "${line}" in
    "USERS_AGENTS_OK "*)
      if [[ "${rc}" == 0 ]]; then
        # The check's "what changes" sentences (core's), shown by users_agents_say before the change is applied.
        [[ "$1" != check ]] || USERS_AGENTS_SAYS="$(sed -n 's/^USERS_AGENTS_SAYS //p' <<<"${out}")"
        [[ "$1" != check || "${line}" != *'"unchanged":true'* ]] || USERS_AGENTS_UNCHANGED=1
        return 0
      fi ;;
  esac
  # An apply that didn't finish: the entrypoint writes config.json before the change runs, so the volume may hold a
  # config now. Say what it holds, as read from it.
  [[ "$1" != apply ]] || volume_note=" The gateway's data volume may now hold a config, with Users' agents read as $(users_agents_state); a run of the installer without --users-agents starts with it."
  case "${line}" in
    "USERS_AGENTS_REFUSED "*)
      line="${line#USERS_AGENTS_REFUSED }"
      fail "--users-agents $2: ${line#* }${volume_note}" ;;
  esac
  # An apply with no answer, or one that exited non-zero: the check just ran the same script in the same image, so it
  # isn't an older image; the change didn't finish.
  [[ "$1" != apply ]] || fail "--users-agents $2: the change didn't finish in the MindStone-Agent image just built (docker compose run gateway exited ${rc}): $(tail -n 3 <<<"${out}" | tr '\n' ' ')${volume_note}"
  fail "--users-agents $2: the MindStone-Agent image just built couldn't set Users' agents (docker compose run gateway exited ${rc}; it may be older than this option): $(tail -n 3 <<<"${out}" | tr '\n' ' ')"
}

# What --users-agents changes, before it is applied (#555): the sentences the check step gave (core's, by what the plan
# does: turnOnBeforeFirstStart for turning on, turnOff for turning off, none when it changes nothing). Only a check that
# passed gives any, so a refusal shows none.
USERS_AGENTS_SAYS=""
USERS_AGENTS_UNCHANGED=""
users_agents_say() {
  local line
  [[ -n "${USERS_AGENTS_SAYS}" ]] || return 0
  log "What --users-agents $1 changes:"
  while IFS= read -r line; do [[ -z "${line}" ]] || log "  ${line}"; done <<<"${USERS_AGENTS_SAYS}"
}

sha256_hex() {
  # The sha256 of stdin, as hex.
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

download() {
  # download URL DEST: fetched to a temporary file first, so a failed download
  # never leaves a half-written file in place. A URL starting with / is a file
  # in a local checkout (--source, --console-source), copied the same way.
  local url="$1" dest="$2" tmp backup
  tmp="$(mktemp "${dest}.download.XXXXXX")"
  if [[ "${url}" == /* ]]; then
    if ! cp "${url}" "${tmp}"; then
      rm -f "${tmp}"
      fail "Could not copy ${url}."
    fi
  elif ! curl -fsSL --retry 3 "${url}" -o "${tmp}"; then
    rm -f "${tmp}"
    fail "Could not download ${url}. ${3:-Check the ref and your network.}"
  fi
  if [[ -f "${dest}" ]] && ! cmp -s "${tmp}" "${dest}"; then
    backup="${dest}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "${dest}" "${backup}"
    log "Updated $(basename "${dest}"); the previous copy is ${backup}"
  fi
  chmod 644 "${tmp}"
  mv -f "${tmp}" "${dest}"
}

# docker compose for this install: its folder, its .env, compose.override.yml
# when present, and none of the calling shell's COMPOSE_* or stack variables,
# which would override .env.
dc() {
  local files=(-f "${INSTALL_DIR}/compose.yml") unset=() name
  [[ -f "${INSTALL_DIR}/compose.override.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.override.yml")
  # Per-agent sandboxes (#396), while .env turns them on: after compose.override.yml and before the project folder's
  # files, the order the overlay's header gives. COMPOSE_FILE in .env lists the same files for a bare docker compose.
  agent_sandboxes_on && files+=(-f "${INSTALL_DIR}/${AGENT_SANDBOX_OVERLAY}")
  # The project folder (#613) last, so its binds win over a same-target entry in compose.override.yml.
  [[ -f "${INSTALL_DIR}/compose.project.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project.yml")
  [[ -f "${INSTALL_DIR}/compose.project-caseless.yml" ]] && files+=(-f "${INSTALL_DIR}/compose.project-caseless.yml")
  # Left out on purpose: compose.override.yml while DC_NO_OVERRIDE is set (G11's read of the stack without it, #396), and
  # the project folder's files while DC_NO_PROJECT is set (a --no-project run, which removes them: no compose call of
  # that run names them, even one made before the files step).
  local kept=() i
  for (( i = 0; i < ${#files[@]}; i += 2 )); do
    case "${files[i+1]##*/}" in
      compose.override.yml) [[ -z "${DC_NO_OVERRIDE:-}" ]] || continue ;;
      compose.project.yml | compose.project-caseless.yml) [[ -z "${DC_NO_PROJECT:-}" ]] || continue ;;
    esac
    kept+=("${files[i]}" "${files[i+1]}")
  done
  files=("${kept[@]}")
  # Every COMPOSE_* variable, and every variable the compose files read (the overlay's included), comes from .env only.
  for name in $(compgen -e); do
    case "${name}" in
      COMPOSE_* | OLLAMA_BASE_URL | CONSOLE_PORT | MINDSTONE_GATEWAY_PORT | MINDSTONE_REF | CONSOLE_REF | MINDSTONE_INSTALLER | MINDSTONE_LOCAL_SOURCE | \
        MINDSTONE_REF_NAME | CONSOLE_REF_NAME | MINDSTONE_UPDATER | MINDSTONE_BUILD_CONTEXT | CONSOLE_BUILD_CONTEXT | MINDSTONE_MONGO_DATA | MINDSTONE_MONGO_USER | UID | GID | \
        MINDSTONE_PROJECT_DIR | MINDSTONE_SANDBOX_UID | MINDSTONE_SANDBOX_GID | MINDSTONE_PROJECT_CASELESS | MINDSTONE_SANDBOX_SCRATCH_SIZE | MINDSTONE_PROJECT_ID | \
        MINDSTONE_SANDBOX_MEMORY | MINDSTONE_SANDBOX_CPUS | MINDSTONE_SANDBOX_PIDS | MINDSTONE_SANDBOX_WORKSPACE_SIZE | MINDSTONE_EGRESS_UPSTREAM | MINDSTONE_EGRESS_UPSTREAM_NAMES | \
        MINDSTONE_AGENT_SANDBOXES | MINDSTONE_INSTALL_ID | MINDSTONE_DOCKER_SOCKET | MINDSTONE_DOCKER_SOCKET_GID | MINDSTONE_GUARD_SOCKET_GID | MINDSTONE_SANDBOX_IMAGE | \
        MINDSTONE_SANDBOX_MAX_RUNNING | MINDSTONE_SANDBOX_RUNTIME | MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4 | MINDSTONE_PROJECT_AGENT | MINDSTONE_ENGINE_*) unset+=(-u "${name}") ;;
    esac
  done
  # Docker's build runs no git: buildx otherwise asks the host's git which commit each local build context is at, to
  # label the image, and that git reads the context's own configuration (#613).
  env ${unset[@]+"${unset[@]}"} BUILDX_GIT_INFO=0 BUILDX_GIT_LABELS=0 docker compose --project-directory "${INSTALL_DIR}" "${files[@]}" "$@"
}

have_tty() {
  [[ -r /dev/tty && -w /dev/tty ]] && { : </dev/tty; } 2>/dev/null
}

# A folder's physical path, found the way `mkdir -p` and then `cd -P` would,
# without creating anything: an existing component is followed (so /tmp is
# /private/tmp on macOS), a missing one is taken as given, and ".." goes back
# up from wherever that leaves it (so "$HOME/new/.." is $HOME). Prints the path;
# returns 2 when the last component is a symlink, 3 when a component exists
# but isn't a folder, 4 when a symlink can't be followed.
resolve_dir() {
  local path="$1" cur="" comp i last
  local -a parts
  IFS=/ read -r -a parts <<<"${path}"
  last=$(( ${#parts[@]} - 1 ))
  while (( last >= 0 )) && [[ -z "${parts[last]}" || "${parts[last]}" == "." ]]; do last=$((last - 1)); done
  for (( i = 0; i < ${#parts[@]}; i++ )); do
    comp="${parts[i]}"
    case "${comp}" in
      "" | .) continue ;;
      ..) cur="${cur%/*}"; continue ;;
    esac
    if [[ -L "${cur}/${comp}" ]]; then
      (( i != last )) || return 2
      cur="$(cd -P "${cur}/${comp}" 2>/dev/null && pwd -P)" || return 4
      [[ "${cur}" != "/" ]] || cur=""
    elif [[ -d "${cur}/${comp}" ]]; then
      cur="${cur}/${comp}"
    elif [[ -e "${cur}/${comp}" ]]; then
      return 3
    else
      cur="${cur}/${comp}"
    fi
  done
  printf '%s\n' "${cur:-/}"
}

# A local checkout to build from (--source, --console-source): its physical
# path, after checking it holds the files the installer and the build need.
# The path goes into .env, where compose reads it, so it is limited to
# characters that need no quoting there.
# FLAG names where the path came from: the flag, or the .env setting a
# previous run (or a hand edit) left.
check_source() {
  local flag="$1" given="$2" dir file
  shift 2
  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || fail "${flag} ${given}: not a folder that can be read."
  [[ "${dir}" =~ ^/[A-Za-z0-9._/@+-]*$ ]] || fail "${flag} ${dir}: the path may hold only letters, digits and . _ / @ + -. Clone the checkout to a path without spaces."
  for file in Dockerfile "$@"; do
    [[ -f "${dir}/${file}" ]] || fail "${flag} ${dir}: no ${file} there. Give the top folder of the checkout."
  done
  printf '%s' "${dir}"
}

# A ref the Console is cloned at: the refs the installer accepts, and nothing git would read as an
# option or a range. A commit can be given in full (40 hex).
valid_clone_ref() {
  local ref="$1"
  [[ "${ref}" =~ ^[A-Za-z0-9._/-]+$ && "${ref}" != -* && "${ref}" != */ && "${ref}" != *..* && "${ref}" != *//* && "${ref}" != *.lock && "${ref}" != *@\{* ]] || return 1
  # A pull request's ref is whoever opened it, not a version of the Console.
  [[ "${ref}" != pull/* && "${ref}" != refs/pull/* ]] || return 1
  [[ "${ref}" =~ ^[0-9a-f]{40}$ ]] || sgit check-ref-format --allow-onelevel "${ref}" >/dev/null 2>&1
}

# sgit: the one way this installer runs git (#613; scripts/check-git-sink.mjs fails on the other spawn forms it
# knows, listed there). Sealed against the git settings that run programs: no system or user configuration
# (GIT_CONFIG_NOSYSTEM, GIT_CONFIG_GLOBAL=/dev/null), none injected through the environment (GIT_CONFIG_PARAMETERS,
# GIT_CONFIG_COUNT), none of git's location variables (GIT_EXEC_PATH and GIT_COMMON_DIR among them); no fetch of a
# partial clone's missing objects (GIT_NO_LAZY_FETCH, which git 2.45.0 and later honor, and 2.39.4, 2.40.2, 2.41.1,
# 2.42.2, 2.43.4 and 2.44.1 and later in their series: git_lazy_fetch_warning); no template folder (GIT_TEMPLATE_DIR
# empty); no hooks from a hooks folder, no fsmonitor, no credential helper and no SSH command (core.sshCommand empty:
# git can't start it; GIT_SSH_COMMAND unset), no git:// proxy from the environment (GIT_PROXY_COMMAND unset); no
# password program or prompt (GIT_ASKPASS empty, which git takes before core.askPass and SSH_ASKPASS;
# GIT_TERMINAL_PROMPT=0); never the ext:: transport, which runs a command (protocol.ext.allow=never, and
# GIT_ALLOW_PROTOCOL unset, which git would take first); no pager (GIT_PAGER=cat, which git takes as none). So none of
# the settings it turns off can run a program, and the commands it runs fire none of the others
# (scripts/smoke-git-seal.sh). It runs from /, so a command that names no repository reads none from the caller's
# folder: every path given to it is absolute. A setting a command needs (safe.directory for a repository found from a
# folder) is given with -c at the call site, never one of the above. (Proxies set in the environment, HTTPS_PROXY and
# the like, still apply.)
sgit() { ( cd / && exec env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_CEILING_DIRECTORIES -u GIT_ALLOW_PROTOCOL -u GIT_COMMON_DIR -u GIT_NAMESPACE -u GIT_EXEC_PATH -u GIT_CONFIG -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_SSH_COMMAND -u GIT_PROXY_COMMAND GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TEMPLATE_DIR= GIT_TERMINAL_PROMPT=0 GIT_ASKPASS= GIT_NO_LAZY_FETCH=1 GIT_PAGER=cat git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c credential.helper= -c core.sshCommand= -c protocol.ext.allow=never "$@" ); }

# The commit a tag or branch of a repository is at (#461), asked of the repository itself (git
# ls-remote, no API rate limit). A tag is preferred to a branch of the same name, as git does; an
# annotated tag is followed to its commit. Exit 2: the repository couldn't be reached. Exit 1: it has
# no such tag or branch.
resolve_ref() { # resolve_ref GIT_URL REF
  local out sha
  out="$(sgit ls-remote "$1" "refs/tags/$2" "refs/tags/$2^{}" "refs/heads/$2" 2>/dev/null)" || return 2
  sha="$(awk -v r="refs/tags/$2^{}" '$2 == r { print $1; exit }' <<<"${out}")"
  [[ -n "${sha}" ]] || sha="$(awk -v r="refs/tags/$2" '$2 == r { print $1; exit }' <<<"${out}")"
  [[ -n "${sha}" ]] || sha="$(awk -v r="refs/heads/$2" '$2 == r { print $1; exit }' <<<"${out}")"
  [[ "${sha}" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s' "${sha}"
}

# A shallow clone of the Console at the ref, into the install folder, replacing the one an earlier
# run made. Prints the commit it is at.
clone_console() {
  local ref="$1" dir="${INSTALL_DIR:?}/${CONSOLE_CLONE_NAME}" next="${INSTALL_DIR:?}/${CONSOLE_CLONE_NAME}.new" commit
  valid_clone_ref "${ref}" || fail "Not a git ref the Console can be cloned at: ${ref}"
  rm -rf "${next}" "${next}.err"
  sgit init -q --template= "${next}" || fail "git could not make ${next}."
  if ! sgit -C "${next}" fetch -q --depth 1 --no-tags "${CONSOLE_GIT_URL}" "${ref}" 2>"${next}.err"; then
    local why; why="$(tail -n 2 "${next}.err" 2>/dev/null | tr '\n' ' ')"
    rm -rf "${next}" "${next}.err"
    fail "The Console could not be fetched from ${CONSOLE_GIT_URL} at ${ref}. ${why}"
  fi
  rm -f "${next}.err"
  sgit -C "${next}" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD || { rm -rf "${next}"; fail "The Console at ${ref} could not be checked out."; }
  commit="$(sgit -C "${next}" rev-parse HEAD)"
  [[ -f "${next}/Dockerfile" && -f "${next}/mindstone/librechat.yaml" && -f "${next}/mindstone/.env.example" ]] || { rm -rf "${next}"; fail "The Console at ${ref} is not a MindStone Console checkout (no Dockerfile or mindstone/ files)."; }
  # Signed identity (#394): a Console that can't sign, with Users' agents on, is refused before it replaces the stack's.
  # (Refused or not decides whether the fetched files go: with Users' agents off, they replace the stack's as usual.)
  if [[ "$(console_signs_identity "${next}")" == "no" ]]; then
    (refuse_console_lockout) || { rm -rf "${next}"; exit 1; }
  fi
  rm -rf "${dir}"
  [[ ! -e "${dir}" ]] || { rm -rf "${next}"; fail "${dir} could not be replaced (a folder you can't delete, from an earlier run as another user?). Remove it and run this again."; }
  mv "${next}" "${dir}" || fail "The Console's clone could not be moved into ${dir}."
  [[ "$(sgit -C "${dir}" rev-parse HEAD 2>/dev/null)" == "${commit}" ]] || fail "The Console's clone in ${dir} is not at ${commit}."
  printf '%s' "${commit}"
}

# How a pinned ref is shown: its commit, or that it isn't pinned (no git).
shown_commit() { if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then printf 'commit %s' "$1"; else printf 'not pinned to a commit'; fi; }

# How a local checkout is shown: its path and the commit it is at. Nothing about changes in it: telling a changed file
# from the committed one can make git compare their contents, through the clean filter the checkout's configuration
# names. The checkout is found from its folder, so it is named safe to git (an absolute path, from check_source).
describe_source() {
  local commit
  commit="$(sgit -C "$1" -c safe.directory="$1" rev-parse --short HEAD 2>/dev/null || true)"
  if [[ -z "${commit}" ]]; then
    printf '%s (local folder, not a git checkout)' "$1"
  else
    printf '%s (local checkout at %s)' "$1" "${commit}"
  fi
}

# git_lazy_fetch_warning: warns when the host's git ignores GIT_NO_LAZY_FETCH, which the sealed git sets so that a
# partial clone's missing objects aren't fetched (fetching runs the program the checkout's configuration names). From
# git's own source: 2.45.0 and later honor it, and so do the May 2024 maintenance releases and later ones in their
# series (2.39.4, 2.40.2, 2.41.1, 2.42.2, 2.43.4, 2.44.1); every other release ignores it. A suffix after the patch
# number (.windows.1, " (Apple Git-154)") doesn't count. A warning, not a refusal.
git_lazy_fetch_warning() {
  local v ma mi pa min
  # A git that can't say its version gives no warning, and doesn't stop the run (set -e, pipefail).
  v="$(sgit --version 2>/dev/null | sed -nE 's/^git version ([0-9]+)\.([0-9]+)\.([0-9]+).*/\1 \2 \3/p')" || v=""
  [[ -n "${v}" ]] || return 0
  read -r ma mi pa <<<"${v}"
  (( ma < 2 || ( ma == 2 && mi < 45 ) )) || return 0
  case "${ma}.${mi}" in 2.39) min=4 ;; 2.40) min=2 ;; 2.41) min=1 ;; 2.42) min=2 ;; 2.43) min=4 ;; 2.44) min=1 ;; *) min="" ;; esac
  [[ -z "${min}" ]] || (( pa < min )) || return 0
  warn "git ${ma}.${mi}.${pa} ignores GIT_NO_LAZY_FETCH (git 2.45.0 and later honor it, and so do 2.39.4, 2.40.2, 2.41.1, 2.42.2, 2.43.4 and 2.44.1 and later in their series): a git command the installer runs in a checkout that is a partial clone can then fetch the objects it lacks, running the program the checkout's configuration names for that. Update git, or give a full clone."
}

# Whether a folder is a stack from before the marker file existed: it has the
# installer's own files, and its compose file runs the stack's gateway.
legacy_stack() {
  [[ -f "$1/compose.yml" && -f "$1/gateway.env" && -f "$1/console.env" ]] &&
    grep -q "docker-gateway-entrypoint.sh" "$1/compose.yml" 2>/dev/null
}

# Resolve --dir to its physical path (INSTALL_DIR becomes that path), and
# refuse any folder the installer shouldn't own: a symlink, the home folder,
# the root, an ancestor of the home folder, or a folder with other things in
# it. Every check runs on the resolved path, and nothing is created here.
check_install_dir() {
  local given="${INSTALL_DIR}" dir home rc=0
  dir="$(resolve_dir "${given}")" || rc=$?
  case "${rc}" in
    0) ;;
    2) fail "Refusing ${given}: it is a symbolic link. Give the folder itself." ;;
    3) fail "Refusing ${given}: part of that path exists and isn't a folder." ;;
    *) fail "Refusing ${given}: a symbolic link in that path can't be followed." ;;
  esac
  home="$(cd -P "${HOME}" 2>/dev/null && pwd -P)" || fail "Your home folder (${HOME}) can't be read."
  if [[ "${dir}" == "/" || "${dir}" == "${home}" || "${home}/" == "${dir}/"* ]]; then
    fail "Refusing to install into ${given} (${dir}): that is your home folder, the root, or a folder that contains your home folder. Choose a folder of its own, such as ~/${DEFAULT_DIR_NAME}."
  fi
  if [[ -d "${dir}" && ! -f "${dir}/${MARKER}" ]] && ! legacy_stack "${dir}" && [[ -n "$(ls -A "${dir}/" 2>/dev/null)" ]]; then
    fail "${given} isn't empty and isn't a MindStone stack install (no ${MARKER} file), so it was left alone. Choose a new or empty folder with --dir."
  fi
  INSTALL_DIR="${dir}"
  HOME_PHYSICAL="${home}"
}

# Create the install folder, and check it is where check_install_dir resolved it.
make_install_dir() {
  mkdir -p "${INSTALL_DIR}"
  [[ "$(cd -P "${INSTALL_DIR}" && pwd -P)" == "${INSTALL_DIR}" ]] || fail "${INSTALL_DIR} changed while installing (a symbolic link?); stopping."
}

# The commands that delete what the installer created, and nothing else.
print_delete_commands() {
  local project="$1" files
  files="$(printf '%s ' "${CREATED_FILES[@]}")"
  cat <<MSG
To delete the stack's data as well, which can't be undone:
  docker volume rm ${project}_gateway-runtime ${project}_pi-agent ${project}_pi-sessions ${project}_console-data ${project}_meili-data ${project}_sandbox-token ${project}_egress-config ${project}_skill-files
  docker volume rm ${project}_ollama-models    # only if you used --with-ollama
  docker volume rm ${project}_guard-socket ${project}_manager-token ${project}_egress-networks    # only if you used per-agent sandboxes
  cd "${INSTALL_DIR}" && rm -rf data updater backups ${CONSOLE_CLONE_NAME} ${CONSOLE_CLONE_NAME}.new ${CONSOLE_CLONE_NAME}.new.err && rm -f ${files}&& find . -maxdepth 1 -type f \( -name 'compose.yml.bak.*' -o -name 'librechat.yaml.bak.*' -o -name 'console.env.example.bak.*' -o -name 'compose.project.yml.bak.*' -o -name 'compose.project-caseless.yml.bak.*' -o -name 'compose.agent-sandboxes.yml.bak.*' \) -delete && cd .. && rmdir "${INSTALL_DIR}"
(Only the files the installer made are deleted; rmdir then fails, and leaves the folder, if you added files of your own such as compose.override.yml.)
MSG
}

# An email the Console accepts (its zod check), without quotes: the local part
# is letters, digits and _ + - ., with no dot first, last or doubled.
valid_email() {
  [[ "$1" =~ ^[A-Za-z0-9_+-]([A-Za-z0-9_+.-]*[A-Za-z0-9_+-])?@([A-Za-z0-9][A-Za-z0-9-]*\.)+[A-Za-z]{2,}$ ]] && [[ "$1" != *..* ]]
}
valid_name() { [[ "${#1}" -ge 3 && "${#1}" -le 80 && "$1" != *[[:cntrl:]]* ]]; }

# The Console's username from an email's local part: letters, digits, . and _
# (the Console refuses "--", "/", "=" and quotes). Too short: a longer one.
username_for() {
  local name
  name="$(printf '%s' "${1%%@*}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._' '_' | cut -c1-60)"
  if [[ "${#name}" -lt 2 ]]; then
    name="$(fallback_username "${name}")"
  fi
  printf '%s' "${name}"
}

fallback_username() {
  # The name (or "admin") with an underscore and 4 random characters.
  printf '%s_%s' "${1:-admin}" "$(random_hex 2)"
}

# A value from the Console's database, read in the mongodb container (the
# gateway isn't on its network). EXPR is a mongosh expression; the values put in
# it are checked above to hold no quotes. Retries while MongoDB starts.
mongo_query() {
  local out="" tries=0
  while (( tries < 10 )); do
    out="$(dc exec -T -e HOME=/tmp mongodb mongosh --quiet --norc MindStoneConsole \
      --eval "print('OK:' + (${1}))" 2>/dev/null | grep '^OK:' | tail -n 1)" || out=""
    if [[ -n "${out}" ]]; then
      printf '%s' "${out#OK:}"
      return 0
    fi
    tries=$((tries + 1))
    sleep 3
  done
  fail "Could not read the Console's accounts in MongoDB. The stack is running; re-run this command to try again."
}

# The role of the account with this email, or "none".
account_role() {
  mongo_query "(db.users.findOne({ email: '$1' }) || {}).role || 'none'"
}

# The command that makes the account with this email a Console admin
# (printed, not run: the $set is for mongosh).
# shellcheck disable=SC2016
promote_command() {
  printf 'cd "%s" && docker compose exec -T -e HOME=/tmp mongodb mongosh --quiet MindStoneConsole --eval "db.users.updateOne({ email: '"'"'%s'"'"' }, { \\$set: { role: '"'"'ADMIN'"'"' } })"' "${INSTALL_DIR}" "$1"
}

port_in_use() {
  # Whether something answers on 127.0.0.1:PORT.
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

port_is_ours() {
  # Whether this stack's own containers publish 127.0.0.1:PORT (a re-run).
  docker ps --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.Ports}}' 2>/dev/null |
    grep -q "127.0.0.1:$1->"
}

# A compose project belongs to one install folder (#483). Compose labels every container with the
# folder it ran for (com.docker.compose.project.working_dir: INSTALL_DIR, which dc passes as
# --project-directory). Containers of this project from another folder, from one that no longer
# exists, or with no folder recorded stop the run before anything is written or started. Stopped
# containers count (-a). Both sides are compared as physical paths, one line at a time (a path may
# hold spaces). An update of the same folder goes on as before.
check_project_owner() {
  local name="$1" here="${INSTALL_DIR}" errfile listed line dir resolved why rc=0
  if [[ -d "${here}" ]]; then
    here="$(CDPATH='' cd -P -- "${here}" && pwd -P)" || fail "${INSTALL_DIR} can't be read."
  fi
  errfile="$(mktemp "${TMPDIR:-/tmp}/mindstone-ps.XXXXXX")"
  listed="$(docker ps -a --filter "label=com.docker.compose.project=${name}" --format 'dir={{.Label "com.docker.compose.project.working_dir"}}' 2>"${errfile}")" || rc=$?
  why="$(tr '\n' ' ' <"${errfile}")"
  rm -f "${errfile}"
  why="${why%"${why##*[![:space:]]}"}"
  if [[ "${rc}" != 0 ]]; then
    fail "The installer couldn't list Docker's containers to check that the project name ${name} isn't another install's (docker ps -a failed with exit code ${rc}${why:+: ${why}}). Nothing was changed."
  fi
  while IFS= read -r line; do
    # A line ending (CR) is not part of the folder; a space is (a folder's name may end in one).
    line="${line%$'\r'}"
    [[ -n "${line}" ]] || continue
    # docker prints one dir= line per container: a line without it is the rest of a label that holds a
    # line break, so that container's folder can't be read.
    [[ "${line}" == dir=* ]] || fail "A container in Docker carries the compose project name ${name} with a folder label the installer can't read (it holds a line break), so it can't tell which install it belongs to. Install this one under another name with MINDSTONE_PROJECT=<another name>. Nothing was changed."
    dir="${line#dir=}"
    [[ -n "${dir}" ]] || fail "A container in Docker carries the compose project name ${name} but no folder label, so the installer can't tell which install it belongs to. Install this one under another name with MINDSTONE_PROJECT=<another name>. Nothing was changed."
    # This install's own folder, deleted since and installed into again, is still this folder: the label
    # is the very path this run installs into (the installer records the path it resolved), and it goes
    # on, as an update does. Only that exact path counts: no symlink or ".." is followed here.
    [[ -e "${dir}" || "${dir}" != "${here}" ]] || continue
    if ! resolved="$(CDPATH='' cd -P -- "${dir}" 2>/dev/null && pwd -P)"; then
      # A folder this installer can't open: deleted, or another user's, or on Windows or WSL, or on another machine
      # using this Docker. While that stack runs (or when docker can't say), no removal is offered: it would stop a
      # live stack, which is what this check is for.
      local running
      running="$(docker ps -q --filter "label=com.docker.compose.project=${name}" 2>/dev/null)" ||
        fail "A MindStone stack named ${name} is in Docker, installed at ${dir}, a folder this installer can't open from here, and docker ps couldn't say whether it is running. Install this one under another name with MINDSTONE_PROJECT=<another name>, which leaves that stack alone. Nothing was changed."
      [[ -z "${running}" ]] ||
        fail "A MindStone stack named ${name} is running in Docker, installed at ${dir}, a folder this installer can't open from here (another user's, on Windows or WSL, on another machine using this Docker, or deleted). Install this one under another name with MINDSTONE_PROJECT=<another name>, which leaves that stack alone. If that is this install, moved here while it ran, stop its containers and run this again: you'll be offered their removal, and its data volumes are used again. Nothing was changed."
      fail "A MindStone stack named ${name} is in Docker, installed at ${dir}, a folder that no longer exists (or can't be read). Install this one under another name with MINDSTONE_PROJECT=<another name>, which leaves that stack alone. Or remove the old stack's containers first: docker rm -f \$(docker ps -aq --filter \"label=com.docker.compose.project=${name}\") (its data volumes ${name}_* are kept). If you moved that install here, remove its containers with that command and run this again: its data volumes are used again. Nothing was changed."
    fi
    if [[ "${resolved}" != "${here}" ]]; then
      local qdir
      printf -v qdir '%q' "${dir}"
      fail "A MindStone stack named ${name} is already installed at ${dir}. Update that one (run this installer with --dir ${qdir}), or install this one under another name with MINDSTONE_PROJECT=<another name>. Nothing was changed."
    fi
  done <<<"${listed}"
}

# -------------------------------------------------------------------------
# The host updater (#322 part C): a launchd agent (macOS) or a systemd user timer (Linux) that
# runs <dir>/updater/mindstone-updater.sh every minute, as this user.
updater_name() { printf 'mindstone-updater-%s' "${COMPOSE_PROJECT_NAME:-mindstone-stack}"; }
xml_escape() { local v="$1"; v="${v//&/&amp;}"; v="${v//</&lt;}"; v="${v//>/&gt;}"; printf '%s' "${v}"; }

# Why the host updater can't be installed on this machine, or nothing when it can (#453).
updater_prereq_reason() {
  command -v python3 >/dev/null 2>&1 || { printf "it needs python3, which isn't installed"; return; }
  local p
  for p in "${INSTALL_DIR}" "$(dirname "$(command -v docker)")"; do
    [[ "${p}" != *[%\$\"\\\`]* && "${p}" != *$'\n'* ]] || { printf "it can't use a path with %% \$ \" \\ or a backquote in it: %s" "${p}"; return; }
  done
  case "$(uname -s)" in
    Darwin) command -v launchctl >/dev/null 2>&1 || printf 'launchctl, which runs it every minute, is missing' ;;
    Linux) systemctl --user show-environment >/dev/null 2>&1 || printf 'it needs a systemd user session (systemctl --user), which this machine has none of' ;;
    *) printf 'it runs on macOS and Linux only' ;;
  esac
}

# Whether this user's services keep running after they log out (Linux, #453): "already", "enabled" (this
# run turned lingering on), "declined" (an earlier run turned it on and it has been turned off since: left
# off), or "off" (it couldn't without a password). ~/.config/mindstone/linger-set records that a run did.
UPDATER_LINGER=""
# Whether this run unloaded a loaded launchd job to load it again (#453 review 3).
UPDATER_BOOTED_OUT=""
ensure_linger() {
  local user linger_marker; user="$(id -un)"
  # Lingering is per user, so the record is too, not per install folder.
  linger_marker="${XDG_CONFIG_HOME:-${HOME}/.config}/mindstone/linger-set"
  if [[ "$(loginctl show-user "${user}" -p Linger --value 2>/dev/null)" == "yes" ]]; then UPDATER_LINGER=already
  elif [[ -e "${linger_marker}" ]]; then UPDATER_LINGER=declined
  elif loginctl --no-ask-password enable-linger "${user}" >/dev/null 2>&1 && [[ "$(loginctl show-user "${user}" -p Linger --value 2>/dev/null)" == "yes" ]]; then
    UPDATER_LINGER=enabled
    mkdir -p "$(dirname "${linger_marker}")" && : >"${linger_marker}"
  else UPDATER_LINGER=off
  fi
}

# install_updater_agent [soft]: soft (the default on, #453) warns and returns 1 when launchd or systemd
# won't load it; an explicit --with-updater fails the run, as before.
install_updater_agent() {
  local soft="${1:-}"
  agent_failed() { if [[ -n "${soft}" ]]; then warn "$1"; return 1; else fail "$1"; fi; }
  local script="${INSTALL_DIR}/updater/mindstone-updater.sh" name path_dirs docker_dir
  name="$(updater_name)"
  docker_dir="$(dirname "$(command -v docker)")"
  path_dirs="${docker_dir}:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  # The paths go into a launchd plist or a systemd unit, which expands % and $ and splits on spaces
  # in places: refuse the characters those would change.
  local p
  for p in "${INSTALL_DIR}" "${docker_dir}"; do
    [[ "${p}" != *[%\$\"\\\`]* && "${p}" != *$'\n'* ]] || { agent_failed "the host updater can't use a path with % \$ \" \\ or a backquote in it: ${p}"; return 1; }
  done
  [[ -f "${INSTALL_DIR}/updater/updater.conf" ]] || cat > "${INSTALL_DIR}/updater/updater.conf" <<'CONF'
# The host updater's settings (#322). It installs releases of MindStone-Agent/MindStone-Agent and
# MindStone-Agent/mindstone-console only (the repositories install-stack.sh builds from).
# Minutes after an update attempt before another is taken.
COOLDOWN_MINUTES=30
# Seconds to wait for the gateway and the Console to come up after an update.
HEALTH_TIMEOUT_SECONDS=600
CONF
  case "$(uname -s)" in
    Darwin)
      local agents="${HOME}/Library/LaunchAgents" label plist
      label="com.mindstone.${name}"
      plist="${agents}/${label}.plist"
      mkdir -p "${agents}"
      cat > "${plist}.new" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "${script}")</string>
    <string>--dir</string>
    <string>$(xml_escape "${INSTALL_DIR}")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$(xml_escape "${path_dirs}")</string></dict>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$(xml_escape "${INSTALL_DIR}/updater/updater.log")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "${INSTALL_DIR}/updater/updater.log")</string>
</dict>
</plist>
PLIST
      # A job that is loaded with this same plist is left alone (#453 review 3): unloading it to load it again
      # can fail from a session without the user's GUI login (SSH), and leave it unloaded until they log in.
      if [[ -f "${plist}" ]] && cmp -s "${plist}" "${plist}.new" && launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1; then
        rm -f "${plist}.new"
        log "Host updater: launchd agent ${label}, already loaded."
        return 0
      fi
      mv -f "${plist}.new" "${plist}"
      if launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1 && launchctl bootout "gui/$(id -u)/${label}" >/dev/null 2>&1; then
        UPDATER_BOOTED_OUT=1
      fi
      launchctl bootstrap "gui/$(id -u)" "${plist}" || { agent_failed "launchd did not load the updater (${plist})."; return 1; }
      log "Host updater: launchd agent ${label} (every minute)."
      ;;
    Linux)
      command -v systemctl >/dev/null 2>&1 || { agent_failed "the host updater needs systemd (systemctl --user) on Linux."; return 1; }
      local units="${HOME}/.config/systemd/user"
      mkdir -p "${units}"
      cat > "${units}/${name}.service" <<UNIT
[Unit]
Description=MindStone host updater (${INSTALL_DIR})

[Service]
Type=oneshot
Environment="PATH=${path_dirs}"
ExecStart=/bin/bash "${script}" --dir "${INSTALL_DIR}"
StandardOutput=append:${INSTALL_DIR}/updater/updater.log
StandardError=append:${INSTALL_DIR}/updater/updater.log
UNIT
      cat > "${units}/${name}.timer" <<UNIT
[Unit]
Description=Run the MindStone host updater every minute

[Timer]
OnBootSec=60
OnUnitActiveSec=60

[Install]
WantedBy=timers.target
UNIT
      systemctl --user daemon-reload
      systemctl --user enable --now "${name}.timer" || { agent_failed "systemd did not start the updater timer (${name}.timer)."; return 1; }
      ensure_linger
      log "Host updater: systemd user timer ${name}.timer (every minute)."
      ;;
    *) agent_failed "the host updater runs on macOS and Linux only."; return 1 ;;
  esac
}

remove_updater_agent() {
  local name label
  name="$(updater_name)"
  # Its heartbeat goes with it (#453): the gateway then never sees a fresh one from an updater that's gone.
  rm -f "${INSTALL_DIR}/data/update-status/updater.json" 2>/dev/null || true
  label="com.mindstone.${name}"
  case "$(uname -s)" in
    Darwin)
      if [[ -f "${HOME}/Library/LaunchAgents/${label}.plist" ]]; then
        launchctl bootout "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
        rm -f "${HOME}/Library/LaunchAgents/${label}.plist"
        log "Host updater removed (launchd agent ${label})."
      fi
      ;;
    Linux)
      if [[ -f "${HOME}/.config/systemd/user/${name}.timer" ]]; then
        systemctl --user disable --now "${name}.timer" >/dev/null 2>&1 || true
        rm -f "${HOME}/.config/systemd/user/${name}.timer" "${HOME}/.config/systemd/user/${name}.service"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
        log "Host updater removed (systemd user timer ${name}.timer)."
      fi
      ;;
  esac
}

# -------------------------------------------------------------------------
# The approved project folder (#613, docs/operations/SANDBOX.md, Project folder). --project PATH approves one
# folder: checked here, before anything is written, and on every later run (the updater's included), since .env
# keeps it. Approval is this flag only: no shell variable, config key or admin route sets it.
PROJECT_DIR=""
PROJECT_LABEL=""
PROJECT_RESOLVED=""
PROJECT_UID=""
PROJECT_GID=""
PROJECT_CASELESS=""
PROJECT_ID=""
ENGINE_CLASS=""

# (The resolved path, or "not resolved": a quote inside ${...:-} trips bash 3.2.)
project_refuse() { fail "Refusing ${PROJECT_LABEL} (${PROJECT_RESOLVED:-not resolved}): $1. Nothing was changed."; }

# owner_ids PATH: "uid gid" of PATH (GNU stat, else BSD stat).
owner_ids() {
  local ids
  ids="$(stat -c '%u %g' "$1" 2>/dev/null)" || ids="$(stat -f '%u %g' "$1" 2>/dev/null)" || return 1
  [[ "${ids}" =~ ^[0-9]+\ [0-9]+$ ]] || return 1
  printf '%s' "${ids}"
}
# account_home UID: the home folder of the account with this uid; returns 1 when there is no such account.
account_home() {
  local line name
  if command -v getent >/dev/null 2>&1; then
    line="$(getent passwd "$1" 2>/dev/null)" || return 1
    [[ -n "${line}" ]] || return 1
    printf '%s' "$(cut -d: -f6 <<<"${line}")"
  elif command -v dscl >/dev/null 2>&1; then
    name="$(dscl . -search /Users UniqueID "$1" 2>/dev/null | awk 'NR == 1 { print $1 }')"
    [[ -n "${name}" ]] || return 1
    dscl . -read "/Users/${name}" NFSHomeDirectory 2>/dev/null | awk '{ sub(/^NFSHomeDirectory: */, ""); print; exit }'
  else
    line="$(U="$1" awk -F: '$3 == ENVIRON["U"] { print; exit }' /etc/passwd 2>/dev/null)"
    [[ -n "${line}" ]] || return 1
    printf '%s' "$(cut -d: -f6 <<<"${line}")"
  fi
}
# login_defs KEY DEFAULT: a number from /etc/login.defs, or DEFAULT.
login_defs() {
  local value
  value="$(K="$1" awk '$1 == ENVIRON["K"] && $2 ~ /^[0-9]+$/ { v = $2 } END { print v }' /etc/login.defs 2>/dev/null)" || value=""
  printf '%s' "${value:-$2}"
}
inside_or_at() { [[ "$1" == "$2" || "$1" == "$2/"* ]]; }

# is_or_under A B: A is the folder B or is inside it, by identity (-ef, so a link, another case or another path to the
# same folder counts): some ancestor of A, A included, is B. B may not exist (then never).
is_or_under() {
  local a="$1"
  while :; do
    [[ ! "${a}" -ef "$2" ]] || return 0
    [[ "${a}" != "/" && -n "${a}" ]] || return 1
    a="$(dirname "${a}")"
  done
}

# fs_type DIR: the type of the file system DIR is on (its own mount), in lower case, or nothing when it can't be read.
# findmnt (Linux), else df -P for the mount point and mount(8)'s table read exactly: the line whose mount point is that
# one, character for character, in its macOS ("DEV on MP (T, ...)": the type is the last " (" group) or Linux
# ("DEV on MP type T (...)") form. No line, or more than one, is nothing: another mount whose path starts with this
# one's (a folder named "V (apfs, local)" beside V) can't stand in for it.
fs_type() {
  local t mp
  if t="$(findmnt -n -o FSTYPE -T "$1" 2>/dev/null)" && [[ -n "${t}" ]]; then
    printf '%s' "${t}" | head -n 1 | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  mp="$(df -P "$1" 2>/dev/null | awk 'NR == 2 { for (i = 6; i <= NF; i++) printf "%s%s", (i > 6 ? " " : ""), $i }')" || mp=""
  [[ -n "${mp}" ]] || return 0
  mount 2>/dev/null | MP="${mp}" awk '
    {
      line = $0; mac = ""; linux = ""
      # macOS: everything before the last " (" must end in exactly " on MP".
      last = 0; rest = line
      while ((i = index(rest, " (")) > 0) { last += i + 1; rest = substr(rest, i + 2) }
      if (last > 0 && substr(line, length(line)) == ")") {
        head = substr(line, 1, last - 2); want = " on " ENVIRON["MP"]
        if (length(head) > length(want) && substr(head, length(head) - length(want) + 1) == want) {
          mac = substr(line, last + 1); sub(/[,)].*/, "", mac)
        }
      }
      # Linux: " on MP type T (OPTIONS)" with nothing else after the mount point.
      want = " on " ENVIRON["MP"] " type "
      if ((j = index(line, want)) > 0) {
        rest = substr(line, j + length(want))
        if (rest ~ /^[^ ]+ \(.*\)$/) { linux = rest; sub(/ .*/, "", linux) }
      }
      if (mac != "" || linux != "") { n++; t = (mac != "" ? mac : linux) }
    }
    END { if (n == 1) print tolower(t) }'
}

# casefold DIR: 0 when DIR, or a folder above it on the same file system, has ext4's casefold attribute (lsattr shows
# F: names compared without case, so other spellings reach .git), 1 when none has, 2 when it can't be read.
casefold() {
  local a="$1" dev here flags
  dev="$(stat -c '%d' "$1" 2>/dev/null || stat -f '%d' "$1" 2>/dev/null)" || return 2
  [[ -n "${dev}" ]] || return 2
  while :; do
    flags="$(lsattr -d "${a}" 2>/dev/null)" || return 2
    flags="${flags%% *}"
    [[ -n "${flags}" ]] || return 2
    [[ "${flags}" != *F* ]] || return 0
    [[ "${a}" != "/" ]] || return 1
    a="$(dirname "${a}")"
    here="$(stat -c '%d' "${a}" 2>/dev/null || stat -f '%d' "${a}" 2>/dev/null)" || return 2
    [[ "${here}" == "${dev}" ]] || return 1
  done
}

# fs_refusal DIR: why DIR's file system can't hold a project folder, with what to use instead, or nothing. Only file
# systems measured for other names that reach .git are accepted: APFS (macOS: only the ASCII spellings of .git, which
# the installer binds read-only), and ext4, xfs and btrfs (Linux: case-sensitive; ext4 only without casefold). HFS+ and
# exFAT have more names for .git than those; the others weren't measured.
fs_refusal() {
  local t use rc
  t="$(fs_type "$1")"
  if [[ "$(uname -s)" == "Darwin" ]]; then use="use a folder on an APFS volume"; else use="use a folder on an ext4, xfs or btrfs file system"; fi
  case "${t}" in
    ext4)
      # ext4's casefold (chattr +F) makes a folder's names caseless, inherited by every folder made in it.
      rc=0; casefold "$1" || rc=$?
      case "${rc}" in
        0) printf "this folder is on ext4 with casefold (lsattr shows F) on it or a folder above it, so other names reach .git; use a folder without casefold" ;;
        2) printf "this folder is on ext4, and whether it has casefold can't be read (lsattr -d, from e2fsprogs, failed or is missing); install e2fsprogs, or use a folder on xfs or btrfs" ;;
      esac
      return 0 ;;
    apfs | xfs | btrfs) return 0 ;;
    "") printf "this folder's file system can't be read; %s" "${use}" ;;
    hfs | hfsplus) printf "this folder is on HFS+ (Mac OS Extended), where other names reach .git; %s" "${use}" ;;
    exfat) printf "this folder is on exFAT, where other names reach .git; %s" "${use}" ;;
    msdos | vfat | fat | fat32 | msdosfs) printf "this folder is on FAT, which a project folder hasn't been checked on; %s" "${use}" ;;
    ntfs | ntfs3 | fuseblk) printf "this folder is on NTFS, which a project folder hasn't been checked on; %s" "${use}" ;;
    9p | v9fs | drvfs) printf "this folder is a Windows drive shared into Linux, which a project folder hasn't been checked on; %s" "${use}" ;;
    nfs | nfs4 | smbfs | cifs | smb3 | afpfs | webdav | fuse.sshfs)
      printf "this folder is on a network file system (%s), which a project folder doesn't support; %s on this computer's own disk" "${t}" "${use}" ;;
    *) printf "this folder is on %s, which a project folder hasn't been checked on; %s" "${t}" "${use}" ;;
  esac
}

# submodules DIR: 0 when the repository in DIR has a submodule (a .gitmodules with an entry, a [submodule] section in
# .git/config, a .git/modules folder, or a submodule, a gitlink, in the index), 1 when it has none, 2 when its index
# can't be read. git reads the index sealed (sgit), the repository named safe (the folder may be another user's).
submodules() {
  local dir="$1" staged
  if [[ -f "${dir}/.gitmodules" ]] && grep -qiE '^[[:space:]]*\[submodule' "${dir}/.gitmodules"; then return 0; fi
  if [[ -f "${dir}/.git/config" ]] && grep -qiE '^[[:space:]]*\[submodule' "${dir}/.git/config"; then return 0; fi
  [[ ! -e "${dir}/.git/modules" ]] || return 0
  [[ -f "${dir}/.git/index" ]] || return 1
  staged="$(sgit -C "${dir}" -c safe.directory="${dir}" ls-files --stage 2>/dev/null)" || return 2
  if grep -q '^160000 ' <<<"${staged}"; then return 0; fi
  return 1
}

# nested_git DIR: the first other git repository below DIR (any depth; links aren't followed), relative to DIR: a .git
# other than DIR's own (a folder, file or link, any case), printed and 0; or a folder git would use as a repository
# without one (HEAD beside refs, objects or commondir; not DIR itself), printed and 3. 1 when there is none; 2 when
# part of DIR can't be read. The second form is asked of the file system, as git asks it: the names are looked up, not
# compared, so they match as the disk matches them (on APFS, head and OBJECTS, and objects with a long s, U+017F).
nested_git() {
  local dir="$1" found rc=0
  # Each path found ends "//", which no path find prints holds, so a name with a newline in it stays whole. The inner
  # shell ends "exit 0": find fails when a batch it runs fails, which would read as a part that can't be read.
  # shellcheck disable=SC2016
  found="$(find "${dir}" -path "${dir}/.git" -prune -o \( -iname .git -exec printf '%s//' {} \; -quit \) -o \( -type d ! -path "${dir}" -exec sh -c '
    for d; do
      { [ -e "$d/HEAD" ] || [ -L "$d/HEAD" ]; } && { [ -e "$d/refs" ] || [ -e "$d/objects" ] || [ -e "$d/commondir" ]; } && printf "%s/HEAD//" "$d"
    done; exit 0' sh {} + \) 2>/dev/null)" || rc=$?
  found="${found%%//*}"
  if [[ -n "${found}" ]]; then
    case "${found##*/}" in [Hh][Ee][Aa][Dd]) printf '%s' "$(dirname "${found#"${dir}"/}")"; return 3 ;; esac
    printf '%s' "${found#"${dir}"/}"; return 0
  fi
  [[ "${rc}" == 0 ]] || return 2
  return 1
}

# in_folder DIR PATH BASE: the one rule for every path the installer trusts (a configuration file, an include, a hooks
# folder and each hook in it, a command's words and the program the shell finds on PATH). 0 when PATH, as git or the
# shell it starts would use it ("~" the home folder, a relative path from BASE), leads into DIR where the agent can
# write. PATH is followed a part at a time as the kernel follows it: every link followed, the last part's included, and
# a part that doesn't exist yet kept as written (the agent could make it). It leads in when, at any step, a part's
# folder is DIR by identity (-ef: another case, another path or a link to DIR is DIR) and the part isn't DIR's own .git.
# For a path that exists this is "its real path is inside DIR's real path"; it also holds for a path that only passes
# through DIR (the agent could swap that part for a link) and for a link whose target isn't made yet. DIR itself and its
# .git are mounts, never replaced. IN_FOLDER_HIT is then the rest of the path from DIR. 40 links (a loop) count as in.
in_folder() {
  local dir="$1" p="$2" base="$3" out="" rest part target hops=0
  IN_FOLDER_HIT=""
  case "${p}" in
    "~") p="${HOME}" ;;
    "~/"*) p="${HOME}/${p#"~/"}" ;;
    /*) ;;
    *) p="${base}/${p}" ;;
  esac
  rest="${p}"
  while :; do
    while [[ "${rest}" == /* ]]; do rest="${rest#/}"; done
    [[ -n "${rest}" ]] || return 1
    part="${rest%%/*}"
    if [[ "${rest}" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "${part}" in
      .) continue ;;
      ..) out="${out%/*}"; continue ;;
    esac
    if [[ "${out:-/}" -ef "${dir}" && "${part}" != .git && ! "${out}/${part}" -ef "${dir}/.git" ]]; then
      IN_FOLDER_HIT="${part}${rest:+/${rest}}"; return 0
    fi
    if [[ -L "${out}/${part}" ]]; then
      hops=$((hops + 1))
      if (( hops > 40 )); then IN_FOLDER_HIT="${out}/${part}"; return 0; fi
      target="$(readlink "${out}/${part}")" || return 1
      [[ "${target}" != /* ]] || out=""
      rest="${target}${rest:+/${rest}}"
    else
      out="${out}/${part}"
    fi
  done
}

# command_words VALUE: sets WORDS to the words of VALUE as the shell splits one simple command: a quoted run is part of
# its word ('/Applications/Sublime Text.app/x' is one word; p"".sh is p.sh), the quotes taken out, an unclosed quote
# running to the end; a leading "!" dropped from each.
command_words() {
  local s="$1" i c q="" w="" have="" word
  WORDS=()
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    if [[ -n "${q}" ]]; then
      if [[ "${c}" == "${q}" ]]; then q=""; else w+="${c}"; fi
    elif [[ "${c}" == "'" || "${c}" == '"' ]]; then
      q="${c}"; have=1
    elif [[ "${c}" == [[:space:]] ]]; then
      if [[ -n "${have}" ]]; then word="${w#!}"; [[ -z "${word}" ]] || WORDS+=("${word}"); fi
      w=""; have=""
    else
      w+="${c}"; have=1
    fi
  done
  if [[ -n "${have}" ]]; then word="${w#!}"; [[ -z "${word}" ]] || WORDS+=("${word}"); fi
}

# path_word DIR WORD: 0 when WORD is read as a path: it starts with /, ~, ./ or ../; its first part names something at
# DIR's top; or it holds a / with no = before it (a relative path whose folder isn't made yet, which the agent could
# make). Not one: an option such as ControlPath=~/.ssh/cm (its value is read on its own).
path_word() {
  case "$2" in /* | "~"* | ./* | ../*) return 0 ;; esac
  [[ ! -e "$1/${2%%/*}" && ! -L "$1/${2%%/*}" ]] || return 0
  [[ "$2" == */* && "${2%%/*}" != *=* ]]
}

# on_path_in DIR NAME: 0 when the shell git starts would look for the program NAME in a folder that leads into DIR before
# it finds it: git's own folder first (git puts it at the front of PATH), then each PATH entry, an empty or relative one
# taken at DIR's top, where git runs commands. PATH_ENTRY is then that entry.
on_path_in() {
  local dir="$1" name="$2" rest e
  rest="${PATH}"
  e="$(sgit --exec-path 2>/dev/null)" && [[ -n "${e}" ]] && rest="${e}:${rest}"
  while :; do
    e="${rest%%:*}"
    case "${e}" in "") e="${dir}" ;; /*) ;; *) e="${dir}/${e}" ;; esac
    if in_folder "${dir}" "${e}/${name}" "${dir}"; then PATH_ENTRY="${rest%%:*}"; PATH_ENTRY="${PATH_ENTRY:-.}"; return 0; fi
    [[ ! -f "${e}/${name}" || ! -x "${e}/${name}" ]] || return 1
    [[ "${rest}" == *:* ]] || return 1
    rest="${rest#*:}"
  done
}

# words_point_in DIR VALUE [PREFIX]: 0 when the simple command VALUE leads into DIR (in_folder): a word that is a path
# (path_word), or the value of a word NAME=value that is one, taken at DIR's top, where git runs it; or the program (the
# first word, without a /; PREFIX before it: a credential helper "x" is the program git-credential-x) found on PATH in a
# folder that leads there (on_path_in; PATH_ENTRY set, else empty).
words_point_in() {
  local dir="$1" word first=1 cand prefix="${3:-}"
  PATH_ENTRY=""
  command_words "$2"
  for word in ${WORDS[@]+"${WORDS[@]}"}; do
    if [[ -n "${first}" && ( -n "${prefix}" || ( "${word}" != */* && "${word}" != "~"* ) ) ]]; then
      if on_path_in "${dir}" "${prefix}${word}"; then return 0; fi
    else
      for cand in "${word}" "${word#*=}"; do
        if path_word "${dir}" "${cand}" && in_folder "${dir}" "${cand}" "${dir}"; then return 0; fi
        [[ "${word}" == *=* ]] || break
      done
    fi
    first=""
  done
  return 1
}

# shell_syntax VALUE: 0 when a command git runs through the shell is more than one simple command with plain words:
# operators and redirections, a subshell or substitution, an escape, a newline, a glob, a brace (outside ${NAME}), a
# leading NAME=value, a $'...' or $"..." quote, or a word the shell would build by expansion: one that holds a $ without
# being a single parameter ($NAME, ${NAME}, or a special one such as $@ or ${1}), such as sh${IFS}p.sh. Parameters such
# as "$LOCAL" and $@ (git's own arguments, as in AWS CodeCommit's credential helper) and git's %f placeholders are plain
# words. The same patterns name a parameter for the syntax rule (a brace or * of one is not syntax) and the word rule.
SHELL_SYNTAX_RE=$'[][;&|<>()`\\\\*?{}]'
SHELL_PARAM_BRACED='[$][{][A-Za-z_][A-Za-z0-9_]*[}]'
SHELL_PARAM_SPECIAL='[$][@*#?0-9]|[$][{][@*#?0-9][}]'
PLAIN_PARAM_RE="^(${SHELL_PARAM_BRACED}|[$][A-Za-z_][A-Za-z0-9_]*|${SHELL_PARAM_SPECIAL})\$"
shell_syntax() {
  local stripped word
  [[ "$1" != *$'\n'* && "$1" != *$'\r'* ]] || return 0
  stripped="$(printf '%s' "$1" | sed -E -e "s/${SHELL_PARAM_BRACED}//g" -e "s/${SHELL_PARAM_SPECIAL}//g")"
  [[ ! "${stripped}" =~ ${SHELL_SYNTAX_RE} ]] || return 0
  [[ ! "$1" =~ ^[[:space:]]*!?[[:space:]]*[A-Za-z_][A-Za-z0-9_]*= ]] || return 0
  [[ "$1" != *'$'[\'\"]* ]] || return 0
  command_words "$1"
  for word in ${WORDS[@]+"${WORDS[@]}"}; do
    [[ "${word}" != *'$'* || "${word}" =~ ${PLAIN_PARAM_RE} ]] || return 0
  done
  return 1
}

# git_config_points_in DIR: prints why the git configuration used in DIR (the system's, yours, the repository's, and every
# file they include) makes git run, or read configuration from, something in DIR the agent could write, then \037 and
# the fix, and returns 0; 1 when nothing does; 2 when it can't be read. git only lists the configuration here; nothing
# it names runs. The scope of each setting (git config --show-scope) decides how it is read:
# - every scope: a configuration file in DIR; core.hooksPath in DIR (husky's .husky/_, ignored by git status, is one);
#   an include or includeIf path into DIR (whether or not its condition holds now);
# - the repository's own (local and worktree scopes, and what they include), which the agent could write: every alias
#   that starts with "!", any command with shell syntax beyond one simple command (shell_syntax), and a command a word
#   of which names a file in DIR (words_point_in);
# - the system's and yours (system and global scopes, and what they include), which only you write: the settings git
#   runs on its own (core.fsmonitor, core.sshCommand, diff.external, diff, merge and filter drivers, and the like),
#   refused when a word names a file in DIR or the command can't be checked; a pipeline is read a part at a time, each
#   held to those rules. Your aliases run only when you type them.
# config_files DIR: "scope<TAB>path" for each configuration file git would read in DIR whether or not it is there now (a
# link whose target isn't made yet is one the agent could make): yours (GIT_CONFIG_GLOBAL, or XDG git/config and
# ~/.gitconfig, as git finds them), the system's (the file git config --system names: GIT_CONFIG_SYSTEM or git's own;
# else /etc/gitconfig; none with GIT_CONFIG_NOSYSTEM), and the repository's own .git/config and .git/config.worktree.
# git is asked sealed (sgit), and git config --system reads that one file as text, whatever GIT_CONFIG_NOSYSTEM says.
config_files() {
  local dir="$1" out f
  if [[ -n "${GIT_CONFIG_GLOBAL:-}" ]]; then out="${GIT_CONFIG_GLOBAL}"
  else out="${XDG_CONFIG_HOME:-${HOME}/.config}/git/config"$'\n'"${HOME}/.gitconfig"
  fi
  while IFS= read -r f; do [[ -z "${f}" ]] || printf 'global\t%s\n' "${f}"; done <<<"${out}"
  if [[ -z "${GIT_CONFIG_NOSYSTEM:-}" ]]; then
    # The file's name: from its first setting's origin, or from git's words when it can't be read.
    out="$(LC_ALL=C sgit config --system --list --show-origin 2>&1 | sed -nE "1{s/^file:([^	]*)	.*/\1/p;s/^fatal: unable to read config file '(.*)': .*/\1/p;}")" || out=""
    [[ "${out}" == /* ]] || out="${GIT_CONFIG_SYSTEM:-/etc/gitconfig}"
    printf 'system\t%s\n' "${out}"
  fi
  printf 'local\t%s\nworktree\t%s\n' "${dir}/.git/config" "${dir}/.git/config.worktree"
}

# config_list DIR: every setting git uses in DIR, as git config --list --show-scope --show-origin --includes -z lists
# them, each "scope\037origin\037key<newline>value\037", in git's order (the system's, yours, the repository's, its
# worktree's when extensions.worktreeConfig is on). git can't read those scopes sealed (sgit), so each file config_files
# names is read on its own as text (git config --file, which follows its includes and their conditions in DIR as the
# scope would) and given its scope. A file that isn't there is skipped, as git skips it. 2 when one can't be read.
config_list() {
  local dir="$1" scope file out fields=() i sys="" glob="" own="" files
  files="$(config_files "${dir}")"
  while IFS=$'\t' read -r scope file; do
    [[ -n "${file}" ]] || continue
    case "${scope}" in
      system) sys+="${scope}"$'\t'"${file}"$'\n' ;;
      global) glob+="${scope}"$'\t'"${file}"$'\n' ;;
      worktree) [[ "$(sgit --git-dir="${dir}/.git" config --file "${dir}/.git/config" --bool --get extensions.worktreeConfig 2>/dev/null)" == true ]] || continue
        own+="${scope}"$'\t'"${file}"$'\n' ;;
      *) own+="${scope}"$'\t'"${file}"$'\n' ;;
    esac
  done <<<"${files}"
  while IFS=$'\t' read -r scope file; do
    [[ -n "${file}" && -e "${file}" ]] || continue
    out="$(sgit --git-dir="${dir}/.git" config --file "${file}" --includes --list --show-origin -z | tr '\0' '\037')" || return 2
    fields=()
    IFS=$'\037' read -r -d '' -a fields <<<"${out}" || true
    for (( i = 0; i + 1 < ${#fields[@]}; i += 2 )); do printf '%s\037%s\037%s\037' "${scope}" "${fields[i]}" "${fields[i + 1]}"; done
  done <<<"${sys}${glob}${own}"
}

# config_hooks_path DIR: core.hooksPath as git uses it in DIR (the last one set, with git's own ~ expansion), from the
# same files config_list reads; nothing when none is set. 2 when a file can't be read.
config_hooks_path() {
  local dir="$1" scope file out last=""
  while IFS=$'\t' read -r scope file; do
    [[ -n "${file}" && -e "${file}" ]] || continue
    [[ "${scope}" != worktree ]] || [[ "$(sgit --git-dir="${dir}/.git" config --file "${dir}/.git/config" --bool --get extensions.worktreeConfig 2>/dev/null)" == true ]] || continue
    out="" ; out="$(sgit --git-dir="${dir}/.git" config --file "${file}" --includes --path --get-all core.hooksPath)" || [[ $? == 1 ]] || return 2
    [[ -z "${out}" ]] || last="${out##*$'\n'}"
  done <<<"$(config_files "${dir}" | awk -F'\t' '$1 == "system"' ; config_files "${dir}" | awk -F'\t' '$1 != "system"')"
  printf '%s' "${last}"
}

# command_why: sets why and fix (git_config_points_in's) for a command words_point_in found leading into the folder: by
# a word, or by the program the shell would find on PATH there (PATH_ENTRY).
command_why() {
  if [[ -n "${PATH_ENTRY}" ]]; then
    why="git runs a command the shell would look for in the folder (${key} = ${value}, ${where}; your PATH holds ${PATH_ENTRY}, which leads to ${IN_FOLDER_HIT} in the folder)"
    fix="take ${PATH_ENTRY} off PATH, or give ${key} the program's full path"
  else
    why="git runs a command from the folder (${key} = ${value}, ${where})"; fix="point ${key} outside the folder, or remove it from ${shown}"
  fi
}

# leads_shown DIR PATH: PATH for a message, and where in DIR it leads when that isn't PATH itself (IN_FOLDER_HIT).
leads_shown() {
  if [[ "$2" == "$1/${IN_FOLDER_HIT}" ]]; then printf '%s' "$2"; else printf '%s, which leads to %s in the folder' "$2" "${IN_FOLDER_HIT}"; fi
}

git_config_points_in() {
  local dir="$1" list scope origin kv key value file shown where strict rest part prefix why="" fix="" checked="" fields=() i
  # Each file git would read, followed as a path (in_folder), whether it is there now or not.
  while IFS=$'\t' read -r scope file; do
    [[ -n "${file}" ]] || continue
    if in_folder "${dir}" "${file}" "${dir}"; then printf '%s\037%s' "git reads its ${scope} configuration from a file in the folder ($(leads_shown "${dir}" "${file}"))" "move that file out of the folder"; return 0; fi
  done <<<"$(config_files "${dir}")"
  # Each setting is its scope, its origin and then "key<newline>value" (config_list), with paths as they are (-z: without
  # it git quotes a path with an accented letter in it, which would read as a relative one), ended by \037.
  list="$(config_list "${dir}" 2>/dev/null)" || return 2
  IFS=$'\037' read -r -d '' -a fields <<<"${list}" || true
  for (( i = 0; i + 2 < ${#fields[@]}; i += 3 )); do
    scope="${fields[i]}"; origin="${fields[i + 1]}"; kv="${fields[i + 2]}"
    key="${kv%%$'\n'*}"; value=""; [[ "${kv}" != *$'\n'* ]] || value="${kv#*$'\n'}"
    case "${origin}" in file:*) file="${origin#file:}" ;; *) continue ;; esac
    # Only the system's and yours are read for what git runs on its own; any other scope is read strictly.
    case "${scope}" in system | global) strict="" ;; *) strict=1 ;; esac
    [[ "${file}" == /* ]] || file="${dir}/${file}"
    shown="${file#"${dir}/"}"
    where="${scope} configuration, set in ${shown}"
    if [[ "${file}" != "${checked}" ]]; then
      checked="${file}"
      if in_folder "${dir}" "${file}" "${dir}"; then why="git reads its ${scope} configuration from a file in the folder ($(leads_shown "${dir}" "${file}"))"; fix="move that file out of the folder"; break; fi
    fi
    case "${key}" in
      core.hookspath)
        # A hooks folder is in the folder when a hook in it would be.
        if [[ -n "${value}" ]] && in_folder "${dir}" "${value%/}/pre-commit" "${dir}"; then why="git runs its hooks from the folder (core.hooksPath = ${value}, ${where})"; fix="point core.hooksPath outside the folder, or remove it from ${shown}"; break; fi ;;
      include.path | includeif.*.path)
        if [[ -n "${value}" ]] && in_folder "${dir}" "${value}" "$(dirname "${file}")"; then why="git reads configuration from the folder (${key} = ${value}, ${where})"; fix="point ${key} outside the folder, or remove it from ${shown}"; break; fi ;;
      core.fsmonitor | core.sshcommand | core.gitproxy | core.askpass | core.editor | core.pager | core.alternaterefscommand | \
      sequence.editor | diff.external | gpg.program | credential.helper | uploadpack.packobjectshook | \
      diff.*.command | diff.*.textconv | merge.*.driver | filter.*.clean | filter.*.smudge | filter.*.process | \
      gpg.*.program | credential.*.helper | difftool.*.cmd | difftool.*.path | mergetool.*.cmd | mergetool.*.path | \
      hook.*.command | gpg.ssh.defaultkeycommand | interactive.difffilter | trailer.*.cmd | trailer.*.command | \
      pager.* | remote.*.uploadpack | remote.*.receivepack | alias.*)
        case "${key}" in core.fsmonitor) [[ ! "${value}" =~ ^([Tt][Rr][Uu][Ee]|[Ff][Aa][Ll][Ss][Ee]|[Yy][Ee][Ss]|[Nn][Oo]|[Oo][Nn]|[Oo][Ff][Ff]|1|0)$ ]] || continue ;; alias.*) [[ "${value}" == '!'* ]] || continue ;; esac
        # Your own aliases and the system's run only when you type them, like any command you run yourself.
        case "${key}" in alias.*) [[ -n "${strict}" ]] || continue ;; esac
        # An alias with "!" in the repository's configuration is a shell command git runs at the top of the folder (one
        # without runs git itself).
        case "${key}" in alias.*) why="git runs an alias through the shell at the top of the folder (${key} = ${value}, ${where})"; fix="move ${key} to your own configuration (git config --global), or remove it from ${shown}"; break ;; esac
        # A credential helper that doesn't start with "!" or "/" is git's own command git credential-<it>: the program
        # git looks for is git-credential-<its first word> (git's folder first, then PATH).
        prefix=""
        case "${key}" in credential.helper | credential.*.helper) [[ "${value}" == '!'* || "${value}" == /* ]] || prefix="git-credential-" ;; esac
        # Yours and the system's: a pipeline (diff-so-fancy | less) is read a part at a time, each part held to the rules
        # for one simple command; an empty part (||, or a pipe at either end) can't be checked.
        if [[ -z "${strict}" && "${value}" == *"|"* ]]; then
          rest="${value}"
          while :; do
            part="${rest%%|*}"
            if [[ -z "${part//[[:space:]]/}" ]] || shell_syntax "${part}"; then why="git runs a command through the shell whose parts can't be checked (${key} = ${value}, ${where})"; fix="write ${key} without that shell syntax, or remove it from ${shown}"; break 2; fi
            if words_point_in "${dir}" "${part}" "${prefix}"; then command_why; break 2; fi
            [[ "${rest}" == *"|"* ]] || break
            rest="${rest#*|}"
          done
          continue
        fi
        # Shell syntax beyond one simple command with plain words (shell_syntax), whose words can't be checked.
        if shell_syntax "${value}"; then why="git runs a command through the shell whose parts can't be checked (${key} = ${value}, ${where})"; fix="write ${key} without that shell syntax, or remove it from ${shown}"; break; fi
        if words_point_in "${dir}" "${value}" "${prefix}"; then command_why; break; fi ;;
    esac
  done
  [[ -n "${why}" ]] || return 1
  printf '%s\037%s' "${why}" "${fix}"
}

# Hooks (#613). A hook that is itself in the folder (the hooks folder, or a hook in it, leading there: in_folder) is
# refused, as core.hooksPath there is (check_project_dir, step 14b). Any other hook that runs files the agent can edit is
# not refused: named at approval, so the developer reads the agent's changes before running that git command. Hook
# managers run the commands listed in a file in the folder (pre-commit's .pre-commit-config.yaml, lefthook.yml, husky's,
# lint-staged's, npm's pre-commit package and yorkie from package.json, CaptainHook's captainhook.json, hk's hk.pkl);
# other hooks are named by what they run (hook_runs). The exec server reports the same notices for .git/hooks.
# Git's hook names (githooks(5)): an executable file of one of these names in the hooks folder runs; *.sample don't.
GIT_HOOK_NAMES=" applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit prepare-commit-msg commit-msg post-commit pre-rebase post-checkout post-merge pre-push pre-receive update proc-receive post-receive post-update reference-transaction push-to-checkout pre-auto-gc post-rewrite sendemail-validate fsmonitor-watchman p4-changelist p4-prepare-changelist p4-post-changelist p4-pre-submit post-index-change "
LEFTHOOK_FILES="lefthook.yml .lefthook.yml lefthook.yaml .lefthook.yaml lefthook.toml .lefthook.toml lefthook.json .lefthook.json"
HUSKY_FILES=".huskyrc .huskyrc.json .huskyrc.yaml .huskyrc.yml .huskyrc.js .huskyrc.cjs husky.config.js husky.config.cjs"
LINT_STAGED_FILES=".lintstagedrc .lintstagedrc.json .lintstagedrc.yaml .lintstagedrc.yml .lintstagedrc.mjs .lintstagedrc.cjs .lintstagedrc.js lint-staged.config.js lint-staged.config.mjs lint-staged.config.cjs"
MAKE_FILES="GNUmakefile Makefile makefile"
# What names each kind in a notice, in notice order (its number is its place here).
HOOK_KINDS=(pre-commit lefthook husky lint-staged "pre-commit (npm)" yorkie CaptainHook hk npm yarn pnpm bun make hook hook)

# first_present DIR NAME...: the first NAME there is at DIR's top (anything of that name), or nothing.
first_present() {
  local dir="$1" name; shift
  for name in "$@"; do
    if [[ -e "${dir}/${name}" || -L "${dir}/${name}" ]]; then printf '%s' "${name}"; return 0; fi
  done
}

# hook_runs DIR TEXT: what a hook no manager matched runs that the agent can edit, from its TEXT (comment lines left
# out), one per line, in order, once each: "path<TAB>FILE" for a word naming something at DIR's top (a word holding a /
# or starting ./; a leading /. part, as in "$(dirname "$0")/../../scripts/x", and leading ./ and ../ parts dropped; a
# word starting with any other / is a path outside), and "npm", "yarn", "pnpm", "bun" or "make" for those programs
# (package.json or a Makefile lists what they run). Words split at spaces, tabs, quotes, ( ) ; & | < > = and `. "lfs"
# alone when every line is git-lfs's own (command -v git-lfs, git lfs ...): git-lfs reads no command from the folder.
hook_runs() {
  local dir="$1" body w first seen=" " lfs='^[[:space:]]*(command -v git-lfs |git lfs )'
  body="$(printf '%s\n' "$2" | grep -vE '^[[:space:]]*#' || true)"
  if grep -qE "${lfs}" <<<"${body}" && ! grep -vE '^[[:space:]]*$' <<<"${body}" | grep -qvE "${lfs}"; then echo lfs; return 0; fi
  while IFS= read -r w; do
    case "${w}" in
      npm | yarn | pnpm | bun | make)
        if [[ "${seen}" != *" ${w} "* ]]; then seen+="${w} "; printf '%s\n' "${w}"; fi
        continue ;;
    esac
    [[ "${w}" == */* ]] || continue
    if [[ "${w}" == /* ]]; then [[ "${w}" == /.* ]] || continue; w="${w#/}"; fi
    while [[ "${w}" == ./* || "${w}" == ../* ]]; do w="${w#*/}"; done
    first="${w%%/*}"
    [[ -n "${first}" && "${first}" != . && "${first}" != .. ]] || continue
    [[ -e "${dir}/${first}" || -L "${dir}/${first}" ]] || continue
    [[ ! "${dir}/${first}" -ef "${dir}/.git" ]] || continue
    if [[ "${seen}" != *" path:${w} "* ]]; then seen+="path:${w} "; printf 'path\t%s\n' "${w}"; fi
  done <<<"$(printf '%s\n' "${body}" | tr " \t\"'();&|<>=\`" '\n')"
}

# hook_notices DIR [HOOKS]: one line per hook (or group of hooks) in the hooks folder HOOKS (default DIR/.git/hooks) that
# runs files the agent can edit in DIR, naming the hooks and what they run (each hook's first 64 KiB read, never run),
# and 0; 2 when HOOKS or a hook in it can't be read.
hook_notices() {
  local dir="$1" hooks="${2:-$1/.git/hooks}" from f name content manager i file section lines="" line key="" prev="" group=() g
  local cmds=() c n verb where found run kind
  from="${hooks#"${dir}/"}"
  [[ -e "${hooks}" || -L "${hooks}" ]] || return 0
  [[ -d "${hooks}" && -r "${hooks}" && -x "${hooks}" ]] || return 2
  for f in "${hooks}"/*; do
    name="${f##*/}"
    [[ "${GIT_HOOK_NAMES}" == *" ${name} "* && -f "${f}" && -x "${f}" ]] || continue
    [[ -r "${f}" ]] || return 2
    content="$(head -c 65536 "${f}" 2>/dev/null | LC_ALL=C tr -d '\000')" || return 2
    i=0; found=""
    for manager in pre-commit lefthook husky lint-staged pre-commit-npm yorkie captainhook hk; do
      i=$((i + 1)); file=""; section=""
      case "${manager}" in
        pre-commit)
          [[ "${content}" == *pre-commit.com* || "${content}" == *hook-impl* ]] || continue
          file="$(printf '%s' "${content}" | LC_ALL=C grep -oE -- '--config=[^ '$'\t\r\f\v''"'"'"')]+' | head -n 1)"
          file="${file#--config=}"; file="${file:-.pre-commit-config.yaml}" ;;
        lefthook)
          [[ "${content}" == *lefthook* ]] || continue
          # shellcheck disable=SC2086
          file="$(first_present "${dir}" ${LEFTHOOK_FILES})"; file="${file:-lefthook.yml}" ;;
        husky)
          [[ "${content}" == *husky* ]] || continue
          # shellcheck disable=SC2086
          if [[ "${content}" == *.husky/* ]]; then file=".husky/${name}"; else file="$(first_present "${dir}" ${HUSKY_FILES})"; fi
          [[ -n "${file}" ]] || { file=package.json; section=husky; } ;;
        lint-staged)
          [[ "${content}" == *lint-staged* ]] || continue
          # shellcheck disable=SC2086
          file="$(first_present "${dir}" ${LINT_STAGED_FILES})"
          [[ -n "${file}" ]] || { file=package.json; section=lint-staged; } ;;
        pre-commit-npm)
          [[ "${content}" == *"require.resolve('pre-commit')"* || "${content}" == *node_modules/pre-commit/* ]] || continue
          file=package.json; section=pre-commit ;;
        yorkie)
          [[ "${content}" == *yorkie* ]] || continue
          file=package.json; section=gitHooks ;;
        captainhook)
          [[ "${content}" == *captainhook* ]] || continue
          file="$(printf '%s' "${content}" | LC_ALL=C grep -oE -- '--configuration=[^ '$'\t\r\f\v''"'"'"')]+' | head -n 1)"
          file="${file#--configuration=}"; file="${file:-captainhook.json}" ;;
        hk)
          [[ "${content}" == *"hk run"* ]] || continue
          file=hk.pkl ;;
      esac
      found=1
      lines+="$(printf '%02d' "$((i - 1))")"$'\t'"${file}"$'\t'"${section}"$'\t'"${name}"$'\n'
    done
    [[ -z "${found}" ]] || continue
    # No manager: what the hook runs, by its words; a hook whose words name nothing is named itself.
    found=""
    while IFS=$'\t' read -r run file; do
      case "${run}" in
        "") continue ;;
        lfs) found=1; break ;;
        path) kind=13; section="" ;;
        make) kind=12; file="$(first_present "${dir}" ${MAKE_FILES})"; file="${file:-Makefile}"; section="" ;;
        *) case "${run}" in npm) kind=8 ;; yarn) kind=9 ;; pnpm) kind=10 ;; *) kind=11 ;; esac; file=package.json; section=scripts ;;
      esac
      found=1
      lines+="$(printf '%02d' "${kind}")"$'\t'"${file}"$'\t'"${section}"$'\t'"${name}"$'\n'
    done <<<"$(hook_runs "${dir}" "${content}")"
    [[ -n "${found}" ]] || lines+="14"$'\t'"${from}/${name}"$'\t'$'\t'"${name}"$'\n'
  done
  # One notice per kind and file, the hooks that run it together, in a set order.
  lines="$(printf '%s' "${lines}" | LC_ALL=C sort)"
  while :; do
    IFS= read -r line || line=""
    key="${line%$'\t'*}"
    if [[ -n "${prev}" && "${key}" != "${prev}" ]]; then
      IFS=$'\t' read -r i file section <<<"${prev}"
      i=$((10#${i})); manager="${HOOK_KINDS[i]}"
      cmds=()
      for g in "${group[@]}"; do case "${g}" in pre-commit | prepare-commit-msg | commit-msg | post-commit) cmds+=("git commit"); break ;; esac; done
      for g in "${group[@]}"; do case "${g}" in pre-push) cmds+=("git push"); break ;; esac; done
      for g in "${group[@]}"; do case "${g}" in post-checkout) cmds+=("git checkout"); break ;; esac; done
      for g in "${group[@]}"; do case "${g}" in pre-merge-commit | post-merge) cmds+=("git merge"); break ;; esac; done
      for g in "${group[@]}"; do case "${g}" in pre-rebase | post-rewrite) cmds+=("git rebase"); break ;; esac; done
      for g in "${group[@]}"; do case "${g}" in pre-commit | prepare-commit-msg | commit-msg | post-commit | pre-push | post-checkout | pre-merge-commit | post-merge | pre-rebase | post-rewrite) ;; *) cmds+=("other git commands"); break ;; esac; done
      n=${#cmds[@]}; c="${cmds[n - 1]}"; verb=runs
      if (( n > 1 )); then verb=run; c="$(printf '%s, ' "${cmds[@]:0:n-1}")"; c="${c%, } and ${cmds[n - 1]}"; fi
      where="${file}"; [[ -z "${section}" ]] || where="${file} (its \"${section}\" section)"
      g="$(printf '%s, ' "${group[@]}" | sed 's/, $//')"
      case "${i}" in
        13) printf '%s in this folder %s %s, which the agent can edit (from %s: %s)\n' "${c}" "${verb}" "${file}" "${from}" "${g}" ;;
        14) printf '%s in this folder %s %s, which can run files the agent can edit (from %s: %s)\n' "${c}" "${verb}" "${file}" "${from}" "${g}" ;;
        *) printf '%s in this folder %s the commands listed in %s, which the agent can edit (%s, from %s: %s)\n' "${c}" "${verb}" "${where}" "${manager}" "${from}" "${g}" ;;
      esac
      group=()
    fi
    [[ -n "${line}" ]] || break
    prev="${key}"; group+=("${line##*$'\t'}")
  done <<<"${lines}"
  return 0
}

# hooks_folder DIR: the hooks folder git uses in DIR (core.hooksPath, from any scope, else .git/hooks: config_hooks_path,
# read as text; sealed git would only name its own /dev/null), a relative one taken at DIR's top. 1 when it can't be
# read.
hooks_folder() {
  local dir="$1" h
  h="$(config_hooks_path "${dir}" 2>/dev/null)" || return 1
  [[ -n "${h}" ]] || h="${dir}/.git/hooks"
  [[ "${h}" == /* ]] || h="${dir}/${h}"
  printf '%s' "${h}"
}

# Whether this runs in WSL (Windows): a project folder there waits for its Windows test, as install-stack.ps1's does.
in_wsl() { [[ -n "${WSL_DISTRO_NAME:-}" ]] || grep -qi microsoft /proc/version 2>/dev/null; }

# system_folder PATH: the system folder PATH is or is inside (/etc, /Library, /private/var, ...), or nothing. Compared
# without case, as on a case-insensitive disk (macOS) /LIBRARY is /Library; shown as written.
system_folder() {
  local lower first shown h
  lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  first="${lower#/}"; first="${first%%/*}"
  shown="${1#/}"; shown="${shown%%/*}"
  case "${first}" in
    etc | usr | var | opt | bin | sbin | lib | lib[0-9]* | libx32 | boot | proc | sys | dev | run | system | library | applications)
      printf '/%s' "${shown}" ;;
    private)
      # macOS: /etc, /var and /tmp are links into /private.
      for h in /private/etc /private/var /private/tmp; do
        if inside_or_at "${lower}" "${h}"; then printf '%s' "${h}"; return 0; fi
      done ;;
  esac
  return 0
}

# engine_class: what kind of Docker engine runs the sandbox, from one docker info call against this host. Sets
# ENGINE_CLASS to native-linux (this host's own kernel: the sandbox's files are this host's files, and the owner's
# uid must be a person's) or vm (Docker Desktop, colima, OrbStack: a VM's kernel). Refuses what a project folder
# can't work with: an engine it can't describe, Windows containers, rootless Docker, user namespaces (files would
# land as ids the owner can't delete) and an engine on another machine (the folder would be that machine's path).
# A wrong class never widens what is mounted; it changes only the uid floor, which only native Linux checks.
engine_class() {
  local info endpoint ostype kernel name os rest
  info="$(docker info --format '{{.OSType}}|{{.KernelVersion}}|{{.Name}}|{{.OperatingSystem}}|{{json .SecurityOptions}}|{{json .Labels}}' 2>/dev/null)" || info=""
  [[ -n "${info}" ]] || project_refuse "Docker's engine couldn't be described (docker info --format failed), so the folder's ownership can't be set safely"
  IFS='|' read -r ostype kernel name os rest <<<"${info}"
  [[ "${ostype}" == "linux" ]] || project_refuse "Docker is running ${ostype:-unknown} containers; the sandbox needs Linux containers"
  [[ "${rest}" != *'name=rootless'* ]] || project_refuse "rootless Docker isn't supported with a project folder yet"
  [[ "${rest}" != *'name=userns'* ]] || project_refuse "Docker remaps user ids (userns-remap), so the agent's files would belong to ids the folder's owner can't delete; that isn't supported with a project folder"
  if [[ -n "${DOCKER_HOST:-}" ]]; then endpoint="${DOCKER_HOST}"
  else endpoint="$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" || endpoint=""
  fi
  case "${endpoint}" in
    unix://* | npipe://*) ;;
    "") project_refuse "Docker's endpoint couldn't be read (docker context inspect failed)" ;;
    *) project_refuse "Docker runs on another machine (${endpoint}), where this path isn't this folder" ;;
  esac
  if [[ "$(uname -s)" != "Linux" ]]; then
    ENGINE_CLASS=vm
  elif [[ "${os}" == "Docker Desktop" || "${rest}" == *'com.docker.desktop.'* || "${kernel}" != "$(uname -r)" || "${name}" != "$(uname -n)" ]]; then
    ENGINE_CLASS=vm
  else
    ENGINE_CLASS=native-linux
  fi
}

# check_project_dir GIVEN: resolves GIVEN and refuses a folder the sandbox shouldn't have (docs/operations/SANDBOX.md
# lists them; a denylist: the Admin's approval is the control), in this order, every check on the resolved path.
# Sets PROJECT_DIR, PROJECT_UID, PROJECT_GID, PROJECT_CASELESS and ENGINE_CLASS. Creates, changes and runs nothing
# in the folder.
check_project_dir() {
  local given="$1" dir user home homes=() h owner first uid_min uid_max workspaces in_workspaces shown a why rc real nested fix notices hooks
  user="$(id -un 2>/dev/null || id -u)"
  PROJECT_RESOLVED=""
  # 1. It exists, is a folder, can be read; links and ".." are followed (the resolved path is what is mounted).
  [[ -e "${given}" ]] || project_refuse "it doesn't exist"
  [[ -d "${given}" ]] || project_refuse "it isn't a folder"
  dir="$(cd -P "${given}" 2>/dev/null && pwd -P)" || project_refuse "it can't be read by ${user}"
  # The path as the file system names it: on a case-insensitive disk (macOS) cd -P keeps the case it was given, so
  # /users/me/.ssh would pass the checks below as a folder other than ~/.ssh. realpath gives the real names.
  if command -v realpath >/dev/null 2>&1; then
    dir="$(realpath "${dir}" 2>/dev/null)" || project_refuse "its real name can't be read (realpath failed)"
  elif [[ "$(uname -s)" == "Darwin" ]]; then
    project_refuse "its real name can't be read: realpath is missing (macOS 13 and later have it)"
  fi
  PROJECT_RESOLVED="${dir}"
  [[ -r "${dir}" && -x "${dir}" ]] || project_refuse "it can't be read by ${user}"
  # 2. Characters: the path goes into .env, which Compose reads unquoted.
  [[ "${dir}" =~ ^/[A-Za-z0-9._/@+\ -]*$ ]] || project_refuse "the path may hold only letters, digits, spaces and . _ / @ + -"
  # A part that starts or ends with a space: Compose drops a value's trailing spaces when it reads .env, so it would
  # mount another folder than the one checked here.
  [[ "${dir}/" != *"/ "* && "${dir}/" != *" /"* ]] || project_refuse "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space"
  # 3. The root.
  [[ "${dir}" != "/" ]] || project_refuse "it is the root folder"
  # 4. A system folder, or anything inside one.
  first="$(system_folder "${dir}")"
  [[ -z "${first}" ]] || project_refuse "it is a system folder (${first}), or inside one"
  # 5-7. A home folder (yours, and the folder owner's), a folder that contains one, anything inside a folder directly
  # under one whose name starts with "." (~/.ssh, ~/.config), and on macOS ~/Library. Strictly inside the install
  # folder's data/workspaces/ is allowed (the default install folder is ~/.mindstone-stack). Compared by identity, not
  # as text: another case, a link or another path to the same folder (/Volumes/<boot disk>/...) is the same folder.
  owner="$(owner_ids "${dir}")" || project_refuse "its owner can't be read"
  PROJECT_UID="${owner% *}"; PROJECT_GID="${owner#* }"
  for h in "${HOME}" "$(account_home "$(id -u)" || true)" "$(account_home "${PROJECT_UID}" || true)"; do
    [[ -n "${h}" && -d "${h}" ]] || continue
    homes+=("${h}")
    # A home that is a link: the folder it names too, since "contains one" walks up from the path as written.
    real="$(realpath "${h}" 2>/dev/null)" || real="$(cd -P "${h}" 2>/dev/null && pwd -P)" || real=""
    if [[ -n "${real}" && "${real}" != "${h}" ]]; then homes+=("${real}"); fi
  done
  workspaces="${INSTALL_DIR}/data/workspaces"
  in_workspaces=""
  if is_or_under "${dir}" "${workspaces}" && [[ ! "${dir}" -ef "${workspaces}" ]]; then in_workspaces=1; fi
  for home in ${homes[@]+"${homes[@]}"}; do
    shown="$(realpath "${home}" 2>/dev/null)" || shown="$(cd -P "${home}" 2>/dev/null && pwd -P)" || shown="${home}"
    if is_or_under "${home}" "${dir}"; then
      project_refuse "it is a home folder (${shown}), or contains one; use a folder of its own, such as ${shown}/projects/my-game"
    fi
    a="${dir}"
    while [[ "${a}" != "/" && -n "${a}" && -z "${in_workspaces}" ]]; do
      if [[ "$(basename "${a}")" == .* && "$(dirname "${a}")" -ef "${home}" ]]; then
        project_refuse "it is inside a hidden folder of ${shown} (one whose name starts with .); use a folder that isn't hidden, such as ${shown}/projects/my-game"
      fi
      a="$(dirname "${a}")"
    done
    if [[ "$(uname -s)" == "Darwin" ]] && is_or_under "${dir}" "${home}/Library"; then
      project_refuse "it is ${shown}/Library, or inside it; use a folder outside it, such as ${shown}/projects/my-game"
    fi
  done
  # 8. The install folder, anything inside it (but data/workspaces/), or a folder that contains it.
  if is_or_under "${INSTALL_DIR}" "${dir}"; then
    project_refuse "it is the install folder (${INSTALL_DIR}), or contains it; use a folder outside the install folder"
  fi
  if is_or_under "${dir}" "${INSTALL_DIR}" && [[ -z "${in_workspaces}" ]]; then
    project_refuse "it is inside the install folder (${INSTALL_DIR}); use a folder outside it, or one inside its data/workspaces/"
  fi
  # 8b. A file system measured for other names that reach .git (fs_refusal).
  why="$(fs_refusal "${dir}")"
  [[ -z "${why}" ]] || project_refuse "${why}"
  # The engine decides the uid floor below, and refuses an engine a folder can't be used with.
  engine_class
  # 9. Owned by root, or in root's group: the sandbox runs as the folder's owner and group, never as root.
  [[ "${PROJECT_UID}" != 0 ]] || project_refuse "it is owned by root (uid 0)"
  [[ "${PROJECT_GID}" != 0 ]] || project_refuse "its group is root's (gid 0)"
  # 10. An owner with no account here; on native Linux, a system account's uid (below UID_MIN) or one above UID_MAX.
  account_home "${PROJECT_UID}" >/dev/null || project_refuse "it is owned by uid ${PROJECT_UID}, which has no account here"
  if [[ "${ENGINE_CLASS}" == "native-linux" ]]; then
    uid_min="$(login_defs UID_MIN 1000)"; uid_max="$(login_defs UID_MAX 60000)"
    (( PROJECT_UID >= uid_min )) || project_refuse "it is owned by uid ${PROJECT_UID}, below UID_MIN (${uid_min}, /etc/login.defs): a system account"
    (( PROJECT_UID <= uid_max )) || project_refuse "it is owned by uid ${PROJECT_UID}, above UID_MAX (${uid_max}, /etc/login.defs)"
  fi
  # 11. Last: a .git folder of its own, mounted read-only over the project.
  [[ ! -L "${dir}/.git" ]] || project_refuse "its .git is a symbolic link (the read-only mount would follow it out of the folder): use a full clone"
  [[ -e "${dir}/.git" ]] || project_refuse "it has no .git: run git init there first"
  [[ -d "${dir}/.git" ]] || project_refuse "its .git is a file (a worktree checkout or a submodule): use a full clone"
  [[ -r "${dir}/.git" && -x "${dir}/.git" ]] || project_refuse "its .git can't be read by ${user}"
  # 12. Submodules: the agent could change what a submodule points to, and git run in the folder would then run its
  # code (in the sandbox, the exec server refuses work while a submodule is there too).
  rc=0; submodules "${dir}" || rc=$?
  case "${rc}" in
    0) project_refuse "this repository has submodules, which a project folder doesn't support yet (the agent could change what a submodule points to, and git commands you run in the folder would then run its code); use a clone without submodules" ;;
    2) project_refuse "its git index can't be read to check for submodules (is git installed?); install git, or use a clone git can read" ;;
  esac
  # 13. Another git repository inside it (a .git folder, file or link below its own, any case, or a folder git would use
  # as one without a .git): git you run there would treat it as a repository of its own and run what its config says,
  # and git add -A would make a .git one a submodule.
  rc=0; nested="$(nested_git "${dir}")" || rc=$?
  case "${rc}" in
    0) project_refuse "it holds another git repository (${nested}), which a project folder doesn't support yet (git you run in the folder could then run code the agent put in it); remove that .git, or move that repository out of the folder" ;;
    3) project_refuse "it holds another git repository (${nested}, a folder git would use as one: it holds HEAD with refs, objects or commondir), which a project folder doesn't support yet (git you run in that folder could then run code the agent put in it); remove that folder, or move it out of the project" ;;
    2) project_refuse "a part of it can't be read to check for other git repositories inside it; make the whole folder readable by ${user}, or use another folder" ;;
  esac
  # 14. A git configuration that makes git run, or read configuration from, a file in the folder (git_config_points_in).
  rc=0; why="$(git_config_points_in "${dir}")" || rc=$?
  fix="${why#*$'\037'}"; why="${why%%$'\037'*}"
  case "${rc}" in
    0) project_refuse "${why}, which a project folder doesn't support yet (the agent could put code there that your git would run); ${fix}" ;;
    2)
      # git before 2.26 can't say where each setting comes from (git config --show-scope).
      a="$(sgit --version 2>/dev/null | sed -nE 's/^git version ([0-9]+)\.([0-9]+).*/\1 \2/p')" || a=""
      if [[ -n "${a}" ]] && (( ${a% *} < 2 || ( ${a% *} == 2 && ${a#* } < 26 ) )); then
        project_refuse "its git configuration can't be checked: git ${a% *}.${a#* } is older than 2.26, which can't say where each setting comes from (git config --show-scope); update git"
      fi
      project_refuse "its git configuration can't be read (git config --list failed); install git, or fix the configuration so git can read it" ;;
  esac
  # 14b. The hooks folder git uses (hooks_folder), and each hook in it, followed as a path (in_folder): one that leads
  # into the folder (the hooks folder, or a hook, a link to a place there) is a hook the agent could write.
  hooks="$(hooks_folder "${dir}")" || project_refuse "the hooks folder git uses here can't be read (git config failed); install git, or fix the configuration so git can read it"
  shown="${hooks#"${dir}/"}"
  for a in "" ${GIT_HOOK_NAMES}; do
    if in_folder "${dir}" "${hooks}${a:+/${a}}" "${dir}"; then
      project_refuse "git runs its hooks from the folder (${shown}${a:+/${a}} leads to ${IN_FOLDER_HIT} in the folder), which a project folder doesn't support yet (the agent could put code there that your git would run); replace the link with a copy of what it points to, or remove it"
    fi
  done
  # 15. Hooks that run files the agent can edit (hook managers, scripts in the folder): not refused, named (hook_notices).
  rc=0; notices="$(hook_notices "${dir}" "${hooks}")" || rc=$?
  if [[ "${rc}" != 0 ]]; then
    warn "Project folder ${dir}: whether a git hook in ${shown} runs commands from files the agent can edit can't be checked (${shown} or a hook in it can't be read). Read the agent's changes before you commit there."
  fi
  while IFS= read -r a; do
    [[ -z "${a}" ]] || warn "Project folder ${dir}: ${a}. Read the agent's changes before you run that git command there."
  done <<<"${notices}"
  # A case-insensitive folder (the macOS default): .GIT is .git, so the installer binds every spelling read-only.
  PROJECT_CASELESS=""
  if [[ -e "${dir}/.GIT" && "${dir}/.GIT" -ef "${dir}/.git" ]]; then PROJECT_CASELESS=1; fi
  # What the folder is (its engine class, device and inode), so doctor can tell when the mounted folder is another one.
  local project_ino
  project_ino="$(stat -c '%d:%i' "${dir}" 2>/dev/null || stat -f '%d:%i' "${dir}" 2>/dev/null)" || project_refuse "its device and inode can't be read"
  PROJECT_ID="${ENGINE_CLASS}:${project_ino}"
  PROJECT_DIR="${dir}"
}

# -------------------------------------------------------------------------
# Per-agent sandboxes (#396; docs/operations/SANDBOX.md, Per-agent sandboxes): each agent's shell tools in a sandbox of
# its own, made on demand by the engine guard (sandbox-guard, the one service with the Docker socket) for the sandbox
# manager. compose.agent-sandboxes.yml adds both; dc() uses it while .env has MINDSTONE_AGENT_SANDBOXES=1. A fresh install
# gets them where the engine is accepted, unless --no-agent-sandboxes; an existing one only with --agent-sandboxes (an
# update never installs them: plan v2.2 2.17). Every check here has its own wording, never the project folder's.
AGENT_SANDBOX_OVERLAY="compose.agent-sandboxes.yml"
# A fresh install's decision (per-agent or shared), kept in .env until the install completes once (plan v2.2 2.24 C4), so
# a fresh run that stops re-runs with the same decision even when the gateway's volume holds a config by then.
AGENT_SANDBOXES_FRESH_KEY="MINDSTONE_AGENT_SANDBOXES_FRESH"
# Option (b)'s mark (2.24 D4): a changed project approval whose old sandbox isn't removed yet. Only this installer reads
# it; no compose file does, so dc() needn't unset it.
AGENT_RESET_PENDING_KEY="MINDSTONE_AGENT_PROJECT_RESET_PENDING"
AGENT_FRESH_KEPT=""
AGENT_OVERRIDE_REFUSED="Per-agent sandboxes don't use compose.override.yml. Move its settings into the installer's options, or remove it. To keep the override, run with --no-agent-sandboxes."
# Set once --no-agent-sandboxes's early sweep has run (it stops the guard and the manager and removes this install's
# sandboxes before the rollback is armed), to what a rollback then adds, since it can't put those back.
AGENT_SWEPT=""
AGENT_SWEPT_TEXT=", except that --no-agent-sandboxes already removed this install's sandboxes and stopped the engine guard and the sandbox manager; run this again to finish"
# The engine verdict (2.24 C5): written on every run, in both modes, and passed to the gateway, whose doctor shows it
# "as recorded at install".
ENGINE_VERDICT_KEYS=(MINDSTONE_ENGINE_CLASS MINDSTONE_ENGINE_VERDICT MINDSTONE_ENGINE_VERSION MINDSTONE_ENGINE_API MINDSTONE_ENGINE_LIMITS MINDSTONE_ENGINE_SECCOMP MINDSTONE_ENGINE_LSM MINDSTONE_ENGINE_RECORDED_AT)
# The refusal for every engine but native rootful Linux: colima too, until its legs have run (2.23 ruling 3, 2.24 D1).
AGENT_ENGINE_UNTESTED="per-agent sandboxes haven't been tested on this engine yet"
# The engine guard's user (G7: the overlay's user:, never root, never the manager's 10402).
AGENT_GUARD_UID=65534
# The keys the project folder's approval is made of (option (b), 2.24 D4): when any of them changes, the sandbox made for
# the old approval goes at once.
AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_DIR MINDSTONE_PROJECT_ID MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID MINDSTONE_PROJECT_AGENT)

agent_sandboxes_on() { [[ "$(env_get "${ENV_FILE:-${INSTALL_DIR}/.env}" MINDSTONE_AGENT_SANDBOXES)" == 1 ]]; }

# A value docker reports, as .env can hold it unquoted: one line, no $ (Compose expands it), # (a comment), quote or
# backslash, at most 200 characters.
env_safe() { printf '%s' "$1" | tr -d '\r\n' | tr -c "A-Za-z0-9 ._:,;()/+=@'-" '_' | cut -c1-200; }

# agent_approval FILE: the approval keys' values in an env file, one KEY=value a line.
agent_approval() {
  local key
  for key in "${AGENT_APPROVAL_KEYS[@]}"; do printf '%s=%s\n' "${key}" "$(env_get "$1" "${key}")"; done
}

# The engine's version floor: a bash copy of sandbox/control/guard.mjs's MIN_VERSIONS and versionOk (26.0 and later;
# 25.0.5 and later in 25; 23.0.11 and later in 23; CVE-2024-29018). Keep the two the same (2.24 D6's static row compares
# them).
AGENT_ENGINE_MIN_VERSIONS="26.0.0 25.0.5 23.0.11"
engine_version_ok() {
  local ma mi pa floor fma fmi fpa
  [[ "$1" =~ ^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9}) ]] || return 1
  ma=$((10#${BASH_REMATCH[1]})); mi=$((10#${BASH_REMATCH[2]})); pa=$((10#${BASH_REMATCH[3]}))
  (( ma < 26 )) || return 0
  for floor in ${AGENT_ENGINE_MIN_VERSIONS}; do
    IFS=. read -r fma fmi fpa <<<"${floor}"
    [[ "${fma}" == "${ma}" ]] || continue
    (( mi > fmi || ( mi == fmi && pa >= fpa ) ))
    return
  done
  return 1
}

# api_number V: a Docker API version (1.47) as one number to compare (1047); returns 1 when it isn't one.
api_number() {
  [[ "$1" =~ ^([0-9]{1,4})\.([0-9]{1,4})$ ]] || return 1
  printf '%d' $(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} ))
}

# size_mb VALUE: a size in MB, read exactly as sandbox/control/guard.mjs's sizeMb reads it (2.24 D6): whole digits, then
# k, m or g and an optional b, any case, spaces around ("2g", "512m", "1024k", or bytes); k and bytes round down. Returns 1
# when it isn't one, so 1.5g is refused here as the guard refuses it. (More than 15 digits is refused too: bash can't
# count that high, and no host has that much.)
size_mb() {
  local v n unit
  v="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [[ "${v}" =~ ^[[:space:]]*([0-9]{1,15})[[:space:]]*([kmg]?)b?[[:space:]]*$ ]] || return 1
  n=$((10#${BASH_REMATCH[1]})); unit="${BASH_REMATCH[2]}"
  case "${unit}" in
    g) printf '%d' $(( n * 1024 )) ;;
    m) printf '%d' "${n}" ;;
    k) printf '%d' $(( n / 1024 )) ;;
    *) printf '%d' $(( n / 1048576 )) ;;
  esac
}

# agent_memory_problem PROJECT: why the host's sandbox sizes in .env break the memory rule (plan v1.2 2.6), or nothing.
# Every in-memory folder (/workspace, /tmp 512 MB, /dev/shm 64 MB) plus 256 MB for the exec server must fit in
# MINDSTONE_SANDBOX_MEMORY; with a project folder (PROJECT non-empty) the project agent's too, whose workspace is 64 MB
# and which adds /scratch (MINDSTONE_SANDBOX_SCRATCH_SIZE). The guard and the manager refuse every ensure otherwise
# (422 limits_inconsistent), so it is checked here, on every per-agent run. The defaults are compose's.
agent_memory_problem() {
  local name value mem ws scratch sum key
  for key in MINDSTONE_SANDBOX_MEMORY:2g MINDSTONE_SANDBOX_WORKSPACE_SIZE:1g MINDSTONE_SANDBOX_SCRATCH_SIZE:1g; do
    name="${key%%:*}"
    value="$(env_get "${ENV_FILE}" "${name}")"; value="${value:-${key#*:}}"
    if ! value="$(size_mb "${value}")" || (( value < 1 )); then
      printf "%s in %s (%s) isn't a size the engine guard reads: a whole number of 1 MB or more with k, m or g, as 2g or 2048m" "${name}" "${ENV_FILE}" "$(env_get "${ENV_FILE}" "${name}")"
      return 0
    fi
    case "${name}" in MINDSTONE_SANDBOX_MEMORY) mem="${value}" ;; MINDSTONE_SANDBOX_WORKSPACE_SIZE) ws="${value}" ;; *) scratch="${value}" ;; esac
  done
  sum=$(( ws + 512 + 64 + 256 ))
  if (( sum > mem )); then
    printf 'the memory rule: the workspace (%s MB) + /tmp (512 MB) + /dev/shm (64 MB) + the exec server (256 MB) = %s MB, over MINDSTONE_SANDBOX_MEMORY (%s MB); raise MINDSTONE_SANDBOX_MEMORY or lower MINDSTONE_SANDBOX_WORKSPACE_SIZE in %s' "${ws}" "${sum}" "${mem}" "${ENV_FILE}"
    return 0
  fi
  [[ -n "$1" ]] || return 0
  sum=$(( 64 + 512 + 64 + scratch + 256 ))
  if (( sum > mem )); then
    printf "the memory rule for the project agent: its workspace (64 MB) + /tmp (512 MB) + /dev/shm (64 MB) + /scratch (%s MB) + the exec server (256 MB) = %s MB, over MINDSTONE_SANDBOX_MEMORY (%s MB); raise MINDSTONE_SANDBOX_MEMORY or lower MINDSTONE_SANDBOX_SCRATCH_SIZE in %s" "${scratch}" "${sum}" "${mem}" "${ENV_FILE}"
  fi
}

# agent_engine_check: identifies the engine for per-agent sandboxes (plan v1.2 2.12.1, its table and refusals; 2.24 C1,
# D1, D6) from docker info and docker version, the endpoint and this host's uname, and records the verdict (AGENT_ENGINE_*,
# the keys ENGINE_VERDICT_KEYS names). Only native rootful Linux is accepted: #618's native-linux class (engine_class's
# rule, read again here without its project folder refusals), neither rootless nor userns, the engine at
# unix:///var/run/docker.sock or unix:///run/docker.sock, a version at the guard's floor, API 1.47 between MinAPIVersion
# and ApiVersion, memory, pids, CPU and swap limits, and seccomp with the engine's built-in profile. AGENT_ENGINE_REASON is
# empty when it is accepted, and otherwise the first reason it isn't; it never exits (the mode decision refuses or falls
# back). AGENT_DOCKER_SOCKET and AGENT_DOCKER_SOCKET_GID: the host socket the endpoint names and its group (stat, 2.24
# C1: no probe image, since the guard's image is built only with the overlay).
agent_engine_check() {
  local info ostype kernel name os version memlimit pidslimit cpuquota swaplimit secopts labels endpoint socket gid api="" min_api="" seccomp profile
  AGENT_ENGINE_CLASS=unknown; AGENT_ENGINE_VERSION=""; AGENT_ENGINE_API=""; AGENT_ENGINE_LIMITS=""; AGENT_ENGINE_SECCOMP=""; AGENT_ENGINE_LSM=""
  AGENT_ENGINE_REASON=""; AGENT_ENGINE_SHOWN=""; AGENT_DOCKER_SOCKET=""; AGENT_DOCKER_SOCKET_GID=""
  info="$(docker info --format '{{.OSType}}|{{.KernelVersion}}|{{.Name}}|{{.OperatingSystem}}|{{.ServerVersion}}|{{.MemoryLimit}}|{{.PidsLimit}}|{{.CpuCfsQuota}}|{{.SwapLimit}}|{{json .SecurityOptions}}|{{json .Labels}}' 2>/dev/null </dev/null)" || info=""
  info="$(head -n 1 <<<"${info}")"
  if [[ -z "${info}" ]]; then
    AGENT_ENGINE_REASON="Docker's engine couldn't be described (docker info --format failed), so it can't be identified"
    return 0
  fi
  IFS='|' read -r ostype kernel name os version memlimit pidslimit cpuquota swaplimit secopts labels <<<"${info}"
  # engine_class's rule: this host's own kernel and name, not Docker Desktop's or another VM's.
  local host_kernel host_name
  host_kernel="$(uname -r)"; host_name="$(uname -n)"
  if [[ "$(uname -s)" != "Linux" || "${os}" == "Docker Desktop" || "${secopts}|${labels}" == *'com.docker.desktop.'* || "${kernel}" != "${host_kernel}" || "${name}" != "${host_name}" ]]; then
    AGENT_ENGINE_CLASS=vm
  else
    AGENT_ENGINE_CLASS=native-linux
  fi
  # WSL2's Docker Engine runs in the WSL VM's own kernel, which uname here reports: its class is its own, wsl2.
  [[ "${AGENT_ENGINE_CLASS}" != native-linux ]] || ! in_wsl || AGENT_ENGINE_CLASS=wsl2
  AGENT_ENGINE_VERSION="${version}"
  AGENT_ENGINE_LIMITS="memory=${memlimit},pids=${pidslimit},cpu=${cpuquota},swap=${swaplimit}"
  seccomp="$(grep -oE '"name=seccomp[^"]*"' <<<"${secopts}" | head -n 1 | tr -d '"')" || seccomp=""
  profile="$(sed -n 's/.*,profile=\([^,]*\).*/\1/p' <<<"${seccomp}")"
  if [[ -z "${seccomp}" ]]; then AGENT_ENGINE_SECCOMP=none; else AGENT_ENGINE_SECCOMP="${profile:-no profile}"; fi
  AGENT_ENGINE_LSM=""
  [[ "${secopts}" != *'"name=apparmor'* ]] || AGENT_ENGINE_LSM="apparmor"
  [[ "${secopts}" != *'"name=selinux'* ]] || AGENT_ENGINE_LSM="${AGENT_ENGINE_LSM:+${AGENT_ENGINE_LSM},}selinux"
  AGENT_ENGINE_LSM="${AGENT_ENGINE_LSM:-none}"
  AGENT_ENGINE_SHOWN="${AGENT_ENGINE_CLASS} engine, ${os:-unknown system}, Docker ${version:-unknown}"
  # The endpoint as engine_class reads it: DOCKER_HOST, else the current context's.
  endpoint="${DOCKER_HOST:-}"
  [[ -n "${endpoint}" ]] || endpoint="$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null </dev/null)" || endpoint=""
  endpoint="$(head -n 1 <<<"${endpoint}")"
  if [[ "${ostype}" != "linux" ]]; then
    AGENT_ENGINE_REASON="Docker is running ${ostype:-unknown} containers (Windows containers?), and per-agent sandboxes need Linux containers"
  elif [[ -z "${endpoint}" ]]; then
    AGENT_ENGINE_REASON="Docker's endpoint couldn't be read (docker context inspect failed)"
  elif [[ "${endpoint}" != unix://* ]]; then
    AGENT_ENGINE_REASON="Docker's engine is reached at $(env_safe "${endpoint}"), not through a socket on this machine: per-agent sandboxes need the engine here, at unix:///var/run/docker.sock or unix:///run/docker.sock"
  elif [[ "${secopts}" == *'name=rootless'* ]]; then
    AGENT_ENGINE_REASON="this is rootless Docker, which per-agent sandboxes haven't been tested on yet"
  elif [[ "${secopts}" == *'name=userns'* ]]; then
    AGENT_ENGINE_REASON="Docker remaps user ids (userns-remap), which per-agent sandboxes don't support"
  elif in_wsl; then
    # WSL2's Docker Engine runs in the WSL VM's own kernel, which uname here reports, so the class below would take it
    # for native Linux: it is refused as untested, as Docker Desktop is.
    AGENT_ENGINE_REASON="${AGENT_ENGINE_UNTESTED}"
  elif [[ "${AGENT_ENGINE_CLASS}" != "native-linux" ]]; then
    AGENT_ENGINE_REASON="${AGENT_ENGINE_UNTESTED}"
  elif [[ "${endpoint}" != "unix:///var/run/docker.sock" && "${endpoint}" != "unix:///run/docker.sock" ]]; then
    AGENT_ENGINE_REASON="Docker's endpoint is $(env_safe "${endpoint}") (a context or DOCKER_HOST pointing at another socket), not unix:///var/run/docker.sock or unix:///run/docker.sock, the engine's own socket per-agent sandboxes need"
  fi
  if [[ -z "${AGENT_ENGINE_REASON}" ]]; then
    socket="${endpoint#unix://}"
    gid="$(stat -L -c '%g' "${socket}" 2>/dev/null)" || gid=""
    if [[ ! -S "${socket}" ]]; then
      AGENT_ENGINE_REASON="the engine's socket ${socket} isn't a socket on this machine"
    elif [[ ! "${gid}" =~ ^[0-9]{1,10}$ ]]; then
      AGENT_ENGINE_REASON="the group of the engine's socket ${socket} can't be read (stat -L -c %g failed)"
    else
      AGENT_DOCKER_SOCKET="${socket}"; AGENT_DOCKER_SOCKET_GID="${gid}"
    fi
  fi
  # docker version: the API versions the engine serves. Read only for an engine that got this far.
  if [[ -z "${AGENT_ENGINE_REASON}" ]]; then
    IFS='|' read -r api min_api <<<"$(docker version --format '{{.Server.APIVersion}}|{{.Server.MinAPIVersion}}' 2>/dev/null </dev/null | head -n 1)" || true
    AGENT_ENGINE_API="${min_api}-${api}"
  fi
  if [[ -n "${AGENT_ENGINE_REASON}" ]]; then :
  elif ! engine_version_ok "${version}"; then
    AGENT_ENGINE_REASON="the engine ${version:-(unknown)} isn't 26.0 or newer, 25.0.5 or newer in the 25 series, or 23.0.11 or newer in the 23 series (24 is refused; CVE-2024-29018)"
  elif ! api_number "${api}" >/dev/null || ! api_number "${min_api}" >/dev/null; then
    AGENT_ENGINE_REASON="the engine's API versions can't be read (docker version gave ${api:-nothing} and ${min_api:-nothing})"
  elif (( $(api_number "${min_api}") > 10047 || $(api_number "${api}") < 10047 )); then
    AGENT_ENGINE_REASON="the engine serves Docker API ${min_api} to ${api}, which doesn't include 1.47, the version the engine guard speaks"
  elif [[ "${memlimit}" != true || "${pidslimit}" != true || "${cpuquota}" != true ]]; then
    AGENT_ENGINE_REASON="the engine doesn't enforce memory, process or CPU limits"
  elif [[ "${swaplimit}" != true ]]; then
    AGENT_ENGINE_REASON="the engine doesn't account swap (SwapLimit is false), so memory and swap can't be held equal"
  elif [[ -z "${seccomp}" ]]; then
    AGENT_ENGINE_REASON="the engine runs containers without seccomp"
  elif [[ "${profile}" != builtin && "${profile}" != default ]]; then
    AGENT_ENGINE_REASON="the engine's seccomp profile is ${profile:-(none)}, not its built-in one"
  fi
  AGENT_ENGINE_VERSION="$(env_safe "${AGENT_ENGINE_VERSION}")"; AGENT_ENGINE_API="$(env_safe "${AGENT_ENGINE_API}")"
  AGENT_ENGINE_LIMITS="$(env_safe "${AGENT_ENGINE_LIMITS}")"; AGENT_ENGINE_SECCOMP="$(env_safe "${AGENT_ENGINE_SECCOMP}")"
  AGENT_ENGINE_SHOWN="$(env_safe "${AGENT_ENGINE_SHOWN}")"
  return 0
}

# agent_guard_gid STORED AVOID...: the guard socket's group (2.23 ruling 8, G6): STORED when it is a gid of 1 or more that
# none of AVOID is, else the first of 10403 to 10499 that none is. Written once and kept; picked again only on a
# collision. Returns 1 when every one is taken.
agent_guard_gid() {
  local stored="$1" avoid g
  shift
  avoid=" $* "
  if [[ "${stored}" =~ ^[1-9][0-9]{0,9}$ && "${avoid}" != *" ${stored} "* ]]; then printf '%s' "${stored}"; return 0; fi
  for (( g = 10403; g <= 10499; g++ )); do
    [[ "${avoid}" == *" ${g} "* ]] || { printf '%s' "${g}"; return 0; }
  done
  return 1
}

# Run with node in this install's gateway image, its data volume mounted read-only at /v, no network: what the notice
# (2.17, 2.24 D2) and --project-agent need from the gateway's config and its Users' agent index. Prints ALIAS= (the
# default agent's alias, routing.defaultAgentId), SHELL= (on when shell tools are In the sandbox, sandbox.enabled),
# USERS_AGENTS= (multiUser.enabled) and USERS_WITH_AGENTS= (how many Users have an agent: the owners the index lists, each
# once; ? when the index can't be read), or "UNKNOWN " and why.
read -r -d '' AGENT_STACK_JS <<'JS' || true
const fs = require("fs");
const read = (path) => {
  try {
    return { text: fs.readFileSync(path, "utf8") };
  } catch (error) {
    return { code: (error && error.code) || "error" };
  }
};
const file = read("/v/data/config.json");
let config = {};
if (file.code && file.code !== "ENOENT") {
  console.log("UNKNOWN its config.json couldn't be opened (" + file.code + ")");
  process.exit(0);
}
if (file.text !== undefined) {
  try {
    config = JSON.parse(file.text.replace(/^﻿/, "")) || {};
  } catch {
    console.log("UNKNOWN its config.json doesn't parse as JSON");
    process.exit(0);
  }
}
const alias = config.routing && typeof config.routing.defaultAgentId === "string" ? config.routing.defaultAgentId : "";
console.log("ALIAS=" + (/^[\x21-\x7e]{0,200}$/.test(alias) ? alias : "?"));
console.log("SHELL=" + (config.sandbox && config.sandbox.enabled === true ? "on" : "off"));
console.log("USERS_AGENTS=" + ((config.multiUser && config.multiUser.enabled === true) ? "on" : "off"));
const index = read("/v/data/agents/index.json");
let count = "0";
if (index.text !== undefined) {
  try {
    const parsed = JSON.parse(index.text);
    const owners = new Set();
    for (const agent of parsed && Array.isArray(parsed.agents) ? parsed.agents : []) {
      if (agent && typeof agent.id === "string" && agent.id.startsWith("ua-") && typeof agent.ownerKey === "string" && agent.ownerKey.trim() !== "" && agent.removed !== true) owners.add(agent.ownerKey);
    }
    count = String(owners.size);
  } catch {
    count = "?";
  }
} else if (index.code !== "ENOENT") {
  count = "?";
}
console.log("USERS_WITH_AGENTS=" + count);
JS
# agent_stack_state: AGENT_STACK_ALIAS, AGENT_STACK_SHELL, AGENT_STACK_USERS_AGENTS and AGENT_STACK_USERS from the
# gateway's volume, with its own gateway image (gateway_read_image), without network. No volume (a fresh install): no
# alias, shell tools and Users' agents off, no Users. Returns 1, with AGENT_STACK_WHY, when it can't be read.
agent_stack_state() {
  local volume="${COMPOSE_PROJECT_NAME}_gateway-runtime" image out
  AGENT_STACK_ALIAS=""; AGENT_STACK_SHELL=off; AGENT_STACK_USERS_AGENTS=off; AGENT_STACK_USERS=0; AGENT_STACK_WHY=""
  docker volume inspect "${volume}" >/dev/null 2>&1 </dev/null || return 0
  # The stack's own gateway image, never an image this run's compose.override.yml names (G9K rule 6).
  image="$(DC_NO_OVERRIDE=1 gateway_read_image)"
  [[ -n "${image}" ]] || { AGENT_STACK_WHY="there is no gateway image to read it with"; return 1; }
  out="$(docker run --rm -i --network none --entrypoint node -v "${volume}:/v:ro" "${image}" - <<<"${AGENT_STACK_JS}" 2>/dev/null)" || out=""
  if grep -q '^UNKNOWN ' <<<"${out}"; then AGENT_STACK_WHY="$(sed -n 's/^UNKNOWN //p' <<<"${out}" | head -n 1)"; return 1; fi
  grep -q '^USERS_WITH_AGENTS=' <<<"${out}" || { AGENT_STACK_WHY="the gateway image couldn't read the volume"; return 1; }
  AGENT_STACK_ALIAS="$(sed -n 's/^ALIAS=//p' <<<"${out}" | head -n 1)"
  AGENT_STACK_SHELL="$(sed -n 's/^SHELL=//p' <<<"${out}" | head -n 1)"
  AGENT_STACK_USERS_AGENTS="$(sed -n 's/^USERS_AGENTS=//p' <<<"${out}" | head -n 1)"
  AGENT_STACK_USERS="$(sed -n 's/^USERS_WITH_AGENTS=//p' <<<"${out}" | head -n 1)"
  return 0
}

# What per-agent sandboxes change, printed before they are applied (plan v1.2 2.12.1 "What is printed" and 2.14; v2.2
# 2.17, 2.24 D2): for the Admin's own agents, the engine's class and the guard's user, how many Users have agents, and
# whether shell tools are In the sandbox and Users' agents are on.
agent_sandboxes_notice() {
  local shell users
  log "What per-agent sandboxes change for your own agents ($1):"
  log "  Each configured agent gets a sandbox of its own and sees only its own files and installs (pip, npm); a delegated"
  log "  child shares its parent's. Today they share one sandbox."
  log "  A sandbox's files are deleted when it stops: after sandbox.idleMinutes unused (by default never, for your configured"
  log "  agents), when it is evicted because sandbox.maxRunning (8 by default) are running, and at an update."
  log "  Only the agent --project-agent names (default: default) has the project folder, when there is one."
  log "  Each running sandbox can use up to MINDSTONE_SANDBOX_MEMORY (2g by default), with swap off (equal to memory), so"
  log "  sandbox.maxRunning times that must fit this machine."
  log "  An approved domain opens for the agent it was approved for, unless the approval card says install-wide. A refused"
  log "  domain is named, with how to ask for it."
  log "  A sandbox command can't reach the gateway's port, and each sandbox gets at most 64 of the egress proxy's connections."
  log "  A tool call can fail with \"Every sandbox on this install is busy\" when sandbox.maxRunning sandboxes are all in use,"
  log "  and the first one after a sandbox stopped starts a container (a few seconds)."
  log "  Engine: ${AGENT_ENGINE_SHOWN}. The engine guard runs as uid ${AGENT_GUARD_UID} in the Docker socket's group (${AGENT_DOCKER_SOCKET_GID}), which gives it"
  log "  control of Docker, and so root on this machine. It is the only service with it, and it makes only this install's sandboxes."
  if [[ -n "${AGENT_STACK_WHY}" ]]; then
    log "  This install's Users and settings couldn't be read from the gateway's volume (${AGENT_STACK_WHY})."
    return 0
  fi
  if [[ "${AGENT_STACK_SHELL}" == on ]]; then shell="In the sandbox"; else shell="not In the sandbox (sandbox.enabled is off), so no agent runs shell tools until an Admin turns them on"; fi
  users="${AGENT_STACK_USERS}"; [[ "${users}" != "?" ]] || users="an unknown number (the agent index can't be read)"
  log "  Shell tools: ${shell}. Users' agents: ${AGENT_STACK_USERS_AGENTS}. Users with agents: ${users}."
}

# agent_sandbox_sweep ID: the labeled sweep (2.23 ruling 10, plan v1.2 2.11.5, 2.24 C6), run by --no-agent-sandboxes and
# --uninstall before anything else is removed. The guard and the manager are stopped first (found by their compose
# labels, since the overlay may already be out of dc's files), so nothing new is made meanwhile. Then every network
# labeled com.mindstone.install=ID (the guard labels what it makes so) has the gateway and egress (labeled
# com.mindstone.stack=ID) disconnected, and every container and network with that label is removed. Only this install's
# objects: another install's id is another label. Fails, naming what is left, when something can't be removed. No id:
# nothing to sweep. An id that isn't 32 lower-case hex fails before anything is stopped or removed: its label finds
# nothing of this install's, so a sweep by it would say they are gone when they aren't.
agent_sandbox_sweep() {
  local id="$1" service ids networks containers members net member left left_c left_n count
  [[ -n "${id}" ]] || return 0
  [[ "${id}" =~ ^[0-9a-f]{32}$ ]] ||
    fail "Per-agent sandboxes: MINDSTONE_INSTALL_ID in ${ENV_FILE} ($(env_safe "${id}" | cut -c1-40)) isn't 32 lower-case hex characters, so this install's sandbox containers and networks can't be found by their label to remove them. Nothing was removed; put back the id it had (the com.mindstone.install label on this install's sandboxes), then run this again."
  for service in sandbox-manager sandbox-guard; do
    ids="$(docker ps -q --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --filter "label=com.docker.compose.service=${service}" 2>/dev/null </dev/null)" ||
      fail "Per-agent sandboxes: docker ps couldn't list the ${service} container to stop it before this install's sandboxes are removed. Nothing was removed; run this again once Docker answers."
    for member in ${ids}; do
      docker stop "${member}" >/dev/null 2>&1 </dev/null || fail "Per-agent sandboxes: the ${service} container (${member}) couldn't be stopped before this install's sandboxes are removed. Nothing was removed; run this again."
    done
  done
  containers="$(docker ps -aq --filter "label=com.mindstone.install=${id}" 2>/dev/null </dev/null)" &&
    networks="$(docker network ls -q --filter "label=com.mindstone.install=${id}" 2>/dev/null </dev/null)" ||
    fail "Per-agent sandboxes: this install's sandboxes (label com.mindstone.install=${id}) couldn't be listed. Nothing was removed; run this again once Docker answers."
  members="$(docker ps -aq --filter "label=com.mindstone.stack=${id}" 2>/dev/null </dev/null)" || members=""
  for net in ${networks}; do
    for member in ${members}; do docker network disconnect -f "${net}" "${member}" >/dev/null 2>&1 </dev/null || true; done
  done
  # shellcheck disable=SC2086
  [[ -z "${containers}" ]] || docker rm -f ${containers} >/dev/null 2>&1 </dev/null || true
  # shellcheck disable=SC2086
  [[ -z "${networks}" ]] || docker network rm ${networks} >/dev/null 2>&1 </dev/null || true
  # Each listing's own status: one that fails never reads as "nothing left".
  left_c="$(docker ps -aq --filter "label=com.mindstone.install=${id}" 2>/dev/null </dev/null)" || left_c="(the containers couldn't be listed again)"
  left_n="$(docker network ls -q --filter "label=com.mindstone.install=${id}" 2>/dev/null </dev/null)" || left_n="(the networks couldn't be listed again)"
  left="${left_c} ${left_n}"
  if [[ -n "${left//[[:space:]]/}" ]]; then
    fail "Per-agent sandboxes: some of this install's sandbox containers or networks couldn't be removed, or couldn't be listed again to check ($(tr '\n' ' ' <<<"${left}")). The sandbox manager and the engine guard are stopped. Remove them with docker rm -f and docker network rm, then run this again."
  fi
  count="$(wc -w <<<"${containers}" | tr -d ' ')"
  log "Per-agent sandboxes: this install's sandboxes are removed (${count} container(s), $(wc -w <<<"${networks}" | tr -d ' ') network(s))."
}

# agent_project_reset ID: option (b) (2.23 ruling 9, 2.24 D4). The project folder's approval changed in this run, so the
# sandbox made for the old one goes now, not at its next ensure: the manager and the guard stop, then, with the host's
# docker, every sandbox of this install whose com.mindstone.sandbox.project label isn't none (one made before that label
# counts as the project's) has the gateway and egress disconnected from its network, is removed, and its network is
# removed. up starts the manager and the guard again.
agent_project_reset() {
  local id="$1" sandboxes cid label sid net nets member members
  dc stop sandbox-manager sandbox-guard >/dev/null 2>&1 </dev/null ||
    fail "Per-agent sandboxes: the project folder's approval changed, and the sandbox manager and the engine guard couldn't be stopped to remove the sandbox made for the old one. Run this again."
  sandboxes="$(docker ps -a --filter "label=com.mindstone.install=${id}" --filter "label=com.mindstone.sandbox=1" --format '{{.ID}}|{{.Label "com.mindstone.sandbox.project"}}|{{.Label "com.mindstone.sandbox.id"}}' 2>/dev/null </dev/null)" ||
    fail "Per-agent sandboxes: the project folder's approval changed, and this install's sandboxes couldn't be listed to remove the one made for the old approval. The sandbox manager and the engine guard are stopped; run this again."
  members="$(docker ps -aq --filter "label=com.mindstone.stack=${id}" 2>/dev/null </dev/null)" || members=""
  while IFS='|' read -r cid label sid; do
    [[ -n "${cid}" && "${label}" != none ]] || continue
    nets=""
    [[ -z "${sid}" ]] || nets="$(docker network ls -q --filter "label=com.mindstone.install=${id}" --filter "label=com.mindstone.sandbox.id=${sid}" 2>/dev/null </dev/null)" || nets=""
    for net in ${nets}; do
      for member in ${members}; do docker network disconnect -f "${net}" "${member}" >/dev/null 2>&1 </dev/null || true; done
    done
    docker rm -f "${cid}" >/dev/null 2>&1 </dev/null ||
      fail "Per-agent sandboxes: the project folder's approval changed, and the sandbox made for the old one (${cid}) couldn't be removed. The sandbox manager and the engine guard are stopped; remove it with docker rm -f ${cid}, then run this again."
    for net in ${nets}; do
      docker network rm "${net}" >/dev/null 2>&1 </dev/null ||
        fail "Per-agent sandboxes: the project folder's approval changed, and the old project sandbox's network (${net}) couldn't be removed. The sandbox manager and the engine guard are stopped; remove it with docker network rm ${net}, then run this again."
    done
    log "Per-agent sandboxes: the project folder's approval changed, so the sandbox made for the old one (${sid:-${cid}}) is removed."
  done <<<"${sandboxes}"
}

# G11 (plan v2.2 2.20, 2.23 ruling 14, 2.24 C2, and G9K, the key allowlist ruled after the second review): on every
# per-agent run, before anything that reads compose.override.yml is built, pulled or run, the stack is resolved twice,
# both with every profile on and env files not resolved (--no-env-resolution): FULL, dc's files with
# compose.override.yml; BASE, the same files without it (DC_NO_OVERRIDE; never without the overlay or the project
# folder's files). scripts/agent-sandbox-compose-rules.mjs, run with node in the gateway image built from the stack's
# own files (DC_NO_OVERRIDE=1 dc build gateway, just before: BASE's gateway image), reads {"full":FULL,"base":BASE} and
# checks G1 (only sandbox-guard and sandbox-manager mount the guard's socket), G7 (the guard's mounts, exactly), G9 (no
# service gets the host's or the guard's and the manager's namespaces, privileges, devices or the guard socket's volume
# by another name), the engine containment (no service's bind or bind-backed volume reaches the engine but the guard's
# socket bind, the stack's own files' included) and G9K: compose.override.yml is untrusted input, so FULL must equal
# BASE key by key but a short positive list (docs/operations/SANDBOX.md, Per-agent sandboxes), and nothing of the guard
# or the manager may differ. gateway.env's and console.env's values never reach what it reads. A .env value a compose
# file interpolates does (an Admin's MINDSTONE_EGRESS_UPSTREAM can carry a proxy's user and password): it reaches only
# the checker's stdin, in a container with no network, no mounts and no env file, never its output, this installer's
# output or a file. It refuses to go on, naming the service, the key and the rule, and when the check can't run (fail
# closed). Of the checker's output, only its G11_REFUSED and G11_WARN lines and its exit code are ever shown: a
# G11_WARN (a port an override publishes on every address) is printed as a warning, and the run goes on.
agent_compose_check() {
  local profiles=(--profile shared-sandbox --profile ollama) p full base errfile out rc=0 line refused="" image warnings=()
  # Every profile the files define (an override's own too); the stack's two always, whatever config --profiles says.
  while IFS= read -r p; do [[ -z "${p}" ]] || profiles+=(--profile "${p}"); done <<<"$(dc config --profiles 2>/dev/null </dev/null)"
  errfile="$(mktemp "${TMPDIR:-/tmp}/mindstone-g11.XXXXXX")"
  if ! full="$(dc "${profiles[@]}" config --format json --no-env-resolution </dev/null 2>"${errfile}")" ||
    ! base="$(DC_NO_OVERRIDE=1; dc "${profiles[@]}" config --format json --no-env-resolution </dev/null 2>"${errfile}")"; then
    out="$(tail -n 3 "${errfile}" | tr '\n' ' ')"; rm -f "${errfile}"
    fail "Per-agent sandboxes: the stack's compose config couldn't be read to check the engine guard's boundary (G11: docker compose config failed: ${out}). Nothing was started; fix what the message names and run this again."
  fi
  rm -f "${errfile}"
  # The checker needs node and stdin only: the gateway image built from the stack's own files (its image: in BASE, never
  # FULL's, which the override could name; else Compose's own name), run with plain docker (never dc run, which would
  # give it the gateway's volumes, networks and env file), with no network, no mounts, no capabilities and a read-only
  # root.
  image="$(service_image gateway <<<"${base}")"
  [[ -n "${image}" ]] || image="${COMPOSE_PROJECT_NAME}-gateway"
  out="$(printf '{"full":%s,"base":%s}\n' "${full}" "${base}" | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint node "${image}" scripts/agent-sandbox-compose-rules.mjs 2>/dev/null)" || rc=$?
  while IFS= read -r line; do
    case "${line}" in
      "G11_REFUSED "*) refused+="${refused:+; }${line#G11_REFUSED }" ;;
      "G11_WARN "*) warnings+=("${line#G11_WARN }") ;;
    esac
  done <<<"${out}"
  if [[ -n "${refused}" ]]; then
    fail "Per-agent sandboxes: the stack's compose files break the engine guard's boundary, so the stack wasn't built or started (G11): ${refused}. Take that out of the file or the .env value that adds it and run this again; anything else needs --no-agent-sandboxes."
  fi
  [[ "${rc}" == 0 ]] && grep -qx "G11_OK" <<<"${out}" ||
    fail "Per-agent sandboxes: the engine guard's boundary couldn't be checked in the MindStone-Agent image just built (G11: scripts/agent-sandbox-compose-rules.mjs exited ${rc} without G11_OK), so the stack wasn't started. Run this again; if the image is older than per-agent sandboxes, install a newer release or run with --no-agent-sandboxes."
  for line in ${warnings[@]+"${warnings[@]}"}; do warn "Per-agent sandboxes: ${line}."; done
  log "Per-agent sandboxes: the stack's compose files keep the engine guard's boundary (G11)."
}

# G5 (2.20, 2.24 D3): after up, on every per-agent run, the guard socket's folder (the root of the guard-socket volume,
# read-only, in a control image container with no network and a read-only root) is owned by the guard (65534) with mode
# 0711 or 0750, so the manager's uid (10402) can reach the socket but never replace it. Otherwise the guard and the
# manager are stopped and the run fails with the owner and mode found.
agent_guard_socket_check() {
  local volume="${COMPOSE_PROJECT_NAME}_guard-socket" image listed found owner mode
  # The guard's own image (it has no dependencies, so config --images lists only it), else the overlay's name for it.
  listed="$(dc config --images sandbox-guard 2>/dev/null </dev/null | head -n 1)" || listed=""
  image="${listed:-${COMPOSE_PROJECT_NAME}-sandbox-control}"
  found="$(docker run --rm --network none --read-only --entrypoint stat -v "${volume}:/g:ro" "${image}" -c '%u %a' /g 2>/dev/null </dev/null | head -n 1)" || found=""
  owner="${found%% *}"; mode="${found#* }"
  if [[ "${found}" =~ ^[0-9]+\ [0-7]+$ && "${owner}" == "${AGENT_GUARD_UID}" && ( "${mode}" == 711 || "${mode}" == 750 ) ]]; then return 0; fi
  dc stop sandbox-manager sandbox-guard >/dev/null 2>&1 </dev/null || true
  fail "Per-agent sandboxes: the guard socket's folder (the ${volume} volume) is owned by uid ${owner:-(unreadable)} with mode ${mode:-(unreadable)}, not by the engine guard (${AGENT_GUARD_UID}) with mode 0711 or 0750, so the sandbox manager could replace the guard's socket (G5). The engine guard and the sandbox manager are stopped, so no agent's sandbox starts. Remove their containers, then the volume, from the install folder (cd \"${INSTALL_DIR}\" && docker compose rm -sf sandbox-guard sandbox-manager && docker volume rm ${volume}), and run this again."
}

main() {
  local arg_ref="" arg_console_ref="" arg_ollama_url="" admin_email="" admin_name="" ollama_mode="" uninstall=0
  local arg_source="" arg_console_source="" from_github=0 updater_mode="" updater_flag=""
  local arg_console_port="" arg_gateway_port="" users_agents_flag=""
  local arg_project="" no_project=0
  local agent_on_flag=0 agent_off_flag=0 arg_project_agent=""

  INSTALL_DIR="${MINDSTONE_DIR:-${HOME}/${DEFAULT_DIR_NAME}}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dir) [[ $# -ge 2 ]] || fail "--dir needs a path"; INSTALL_DIR="$2"; shift 2 ;;
      --ref) [[ $# -ge 2 ]] || fail "--ref needs a git ref"; arg_ref="$2"; shift 2 ;;
      --console-ref) [[ $# -ge 2 ]] || fail "--console-ref needs a git ref"; arg_console_ref="$2"; shift 2 ;;
      --source) [[ $# -ge 2 && -n "$2" ]] || fail "--source needs the path of a MindStone-Agent checkout"; arg_source="$2"; shift 2 ;;
      --console-source) [[ $# -ge 2 && -n "$2" ]] || fail "--console-source needs the path of a MindStone Console checkout"; arg_console_source="$2"; shift 2 ;;
      --from-github) from_github=1; shift ;;
      --admin-email) [[ $# -ge 2 ]] || fail "--admin-email needs an address"; admin_email="$2"; shift 2 ;;
      --admin-name) [[ $# -ge 2 ]] || fail "--admin-name needs a name"; admin_name="$2"; shift 2 ;;
      --console-port) [[ $# -ge 2 ]] || fail "--console-port needs a port number"; arg_console_port="$2"; shift 2 ;;
      --gateway-port) [[ $# -ge 2 ]] || fail "--gateway-port needs a port number"; arg_gateway_port="$2"; shift 2 ;;
      --with-ollama) ollama_mode="stack"; shift ;;
      --without-ollama) ollama_mode="host"; shift ;;
      --ollama-url) [[ $# -ge 2 ]] || fail "--ollama-url needs a URL"; arg_ollama_url="$2"; shift 2 ;;
      --with-updater) updater_mode="on"; updater_flag=1; shift ;;
      --without-updater) updater_mode="off"; updater_flag=1; shift ;;
      --project) [[ $# -ge 2 && -n "$2" ]] || fail "--project needs the path of a folder"; arg_project="$2"; shift 2 ;;
      --no-project) no_project=1; shift ;;
      --agent-sandboxes) agent_on_flag=1; shift ;;
      --no-agent-sandboxes) agent_off_flag=1; shift ;;
      --project-agent) [[ $# -ge 2 && -n "$2" ]] || fail "--project-agent needs an agent id"; arg_project_agent="$2"; shift 2 ;;
      --users-agents)
        [[ $# -ge 2 && ( "$2" == on || "$2" == off ) ]] || fail "--users-agents takes on or off"
        users_agents_flag="$2"; shift 2 ;;
      --uninstall) uninstall=1; shift ;;
      --help|-h) usage; exit 0 ;;
      *) fail "Unknown option: $1 (see --help)" ;;
    esac
  done

  [[ -z "${arg_project}" || "${no_project}" == 0 ]] || fail "--project and --no-project can't be combined."
  if [[ "${uninstall}" == "1" && ( -n "${arg_project}" || "${no_project}" == "1" ) ]]; then
    fail "--uninstall can't be combined with --project or --no-project (it removes the project folder's approval itself)."
  fi
  # Per-agent sandboxes (#396): the flags' conflicts, before anything is read or written.
  [[ "${agent_on_flag}" == 0 || "${agent_off_flag}" == 0 ]] || fail "--agent-sandboxes and --no-agent-sandboxes can't be combined."
  [[ -z "${arg_project_agent}" || "${no_project}" == 0 ]] || fail "--project-agent and --no-project can't be combined: without a project folder, no agent gets one."
  if [[ "${uninstall}" == "1" && ( "${agent_on_flag}" == 1 || "${agent_off_flag}" == 1 || -n "${arg_project_agent}" ) ]]; then
    fail "--uninstall can't be combined with --agent-sandboxes, --no-agent-sandboxes or --project-agent (it removes per-agent sandboxes itself)."
  fi
  # --no-project removes the project folder's files: no compose call of this run names them (dc, DC_NO_PROJECT).
  [[ "${no_project}" != 1 ]] || DC_NO_PROJECT=1
  # A literal ~ (from a quoted --dir or --project) means the home folder.
  # shellcheck disable=SC2088
  case "${INSTALL_DIR}" in
    "~" | "~/"*) INSTALL_DIR="${HOME}${INSTALL_DIR:1}" ;;
  esac
  # shellcheck disable=SC2088
  case "${arg_project}" in
    "~" | "~/"*) arg_project="${HOME}${arg_project:1}" ;;
  esac
  [[ "${INSTALL_DIR}" == /* ]] || INSTALL_DIR="${PWD}/${INSTALL_DIR}"
  while [[ "${INSTALL_DIR}" == */ && "${INSTALL_DIR}" != "/" ]]; do INSTALL_DIR="${INSTALL_DIR%/}"; done
  check_install_dir
  ENV_FILE="${INSTALL_DIR}/.env"
  # How to name this install again in the commands printed at the end.
  local dir_flag=""
  [[ "${INSTALL_DIR}" == "${HOME_PHYSICAL}/${DEFAULT_DIR_NAME}" ]] || dir_flag=" --dir \"${INSTALL_DIR}\""

  # -------------------------------------------------------------------------
  # Uninstall: stop and remove the containers. Volumes and files stay.
  if [[ "${uninstall}" == "1" ]]; then
    [[ -z "${users_agents_flag}" ]] || fail "--users-agents is for installing, not with --uninstall."
    [[ -f "${INSTALL_DIR}/compose.yml" ]] || fail "No MindStone stack found in ${INSTALL_DIR} (no compose.yml)."
    command -v docker >/dev/null 2>&1 || fail "docker is not installed."
    COMPOSE_PROJECT_NAME="$(env_get "${ENV_FILE}" COMPOSE_PROJECT_NAME)"
    COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-mindstone-stack}"
    log "Stopping the MindStone stack (project ${COMPOSE_PROJECT_NAME})..."
    # Per-agent sandboxes (#396): this install's sandboxes go first, before anything else is removed (the labeled sweep,
    # 2.24 C6), whether or not .env still turns them on (a --no-agent-sandboxes run that stopped part-way).
    local had_agent_sandboxes agent_install_id
    had_agent_sandboxes="$(env_get "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES)"
    agent_install_id="$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)"
    [[ -z "${agent_install_id}" ]] || agent_sandbox_sweep "${agent_install_id}"
    remove_updater_agent
    # The shared sandbox is under an inactive profile with them, so it is taken out by name.
    if agent_sandboxes_on; then dc --profile shared-sandbox rm --stop --force sandbox >/dev/null 2>&1 || true; fi
    dc --profile ollama down --remove-orphans
    # The project folder's approval goes with the stack (#613): its files and .env keys, never the folder itself.
    local had_project
    had_project="$(env_get "${ENV_FILE}" MINDSTONE_PROJECT_DIR)"
    rm -f "${INSTALL_DIR}/compose.project.yml" "${INSTALL_DIR}/compose.project-caseless.yml"
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_DIR
    env_unset "${ENV_FILE}" MINDSTONE_SANDBOX_UID
    env_unset "${ENV_FILE}" MINDSTONE_SANDBOX_GID
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_CASELESS
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_AGENT
    # Per-agent sandboxes go too (2.24 C6): the key, the engine verdict, the overlay and the COMPOSE_FILE that names it.
    # MINDSTONE_INSTALL_ID and both socket groups stay, so a reinstall's sandboxes carry the same label.
    local key
    env_unset "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES
    env_unset "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}"
    # The sweep above removed every sandbox, the old project one included, so an option (b) mark goes too.
    env_unset "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}"
    for key in "${ENGINE_VERDICT_KEYS[@]}"; do env_unset "${ENV_FILE}" "${key}"; done
    [[ "$(env_get "${ENV_FILE}" COMPOSE_FILE)" != *"${AGENT_SANDBOX_OVERLAY}"* ]] || env_unset "${ENV_FILE}" COMPOSE_FILE
    rm -f "${INSTALL_DIR}/${AGENT_SANDBOX_OVERLAY}"
    cat <<MSG

The MindStone stack is stopped and its containers are removed.
Your data is kept: the Docker volumes ${COMPOSE_PROJECT_NAME}_*, ${INSTALL_DIR}/data
(the Console's database, uploads and logs) and the secrets in ${INSTALL_DIR}.
MSG
    [[ -z "${had_project}" ]] || cat <<MSG
The project folder's approval is removed (${had_project} itself is untouched): a reinstall
needs --project again.
MSG
    [[ "${had_agent_sandboxes}" != 1 ]] || cat <<MSG
Per-agent sandboxes are removed, with this install's sandbox containers and networks: a
reinstall needs --agent-sandboxes again.
MSG
    cat <<MSG

Start it again:  cd "${INSTALL_DIR}" && docker compose up -d
MSG
    print_delete_commands "${COMPOSE_PROJECT_NAME}"
    exit 0
  fi

  # -------------------------------------------------------------------------
  # Requirements
  if [[ "$(id -u)" == "0" ]]; then
    warn "Running as root: the stack would be installed for root (in its home folder, with its ids). If that's because of curl | sudo bash, stop and add your user to the docker group instead."
  fi
  command -v curl >/dev/null 2>&1 || fail "curl is required."
  command -v docker >/dev/null 2>&1 || fail "Docker is required: install Docker Desktop (macOS) or Docker Engine (Linux), then run this again."
  if ! docker info >/dev/null 2>&1; then
    fail "Docker isn't reachable (docker info failed). Start Docker. On Linux, if Docker is running, your user may not be in the docker group: run 'sudo usermod -aG docker \$USER', log out and back in, then run this again. Don't run this installer with sudo: it would install into root's home with root's ids."
  fi
  local compose_version
  compose_version="$(docker compose version --short 2>/dev/null || true)"
  # Compose v2 or newer: Docker Desktop ships 5.x today (#182).
  if ! [[ "${compose_version#v}" =~ ^([0-9]+)\. ]] || (( BASH_REMATCH[1] < 2 )); then
    fail "Docker Compose v2 or newer is required ('docker compose version'); found: ${compose_version:-none}."
  fi
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    fail "sha256sum or shasum is required."
  fi

  # -------------------------------------------------------------------------
  # The project folder (#613), settled before anything is downloaded, cloned, built or written: a refusal
  # leaves a new install folder without .env, compose.yml or compose.project.yml, and an existing one as it was. The
  # folder comes from --project, else from .env (an earlier run), and is checked again either way.
  local wsl_hold="A project folder isn't supported on Windows yet; it needs its Windows test first. This is Windows (WSL): run the installer without --project for now, or with --no-project to remove one. Nothing was changed."
  if [[ "${no_project}" == "1" ]]; then
    PROJECT_DIR=""
  elif in_wsl && [[ -n "${arg_project}" || -n "$(env_get "${ENV_FILE}" MINDSTONE_PROJECT_DIR)" ]]; then
    fail "${wsl_hold}"
  elif [[ -n "${arg_project}" ]]; then
    [[ "${arg_project}" == /* ]] || arg_project="${PWD}/${arg_project}"
    PROJECT_LABEL="--project ${arg_project}"
    check_project_dir "${arg_project}"
  else
    local stored_project
    stored_project="$(env_get "${ENV_FILE}" MINDSTONE_PROJECT_DIR)"
    if [[ -n "${stored_project}" ]]; then
      PROJECT_LABEL="MINDSTONE_PROJECT_DIR in ${ENV_FILE} (from an earlier run; --no-project removes it): ${stored_project}"
      [[ "${stored_project}" == /* ]] || project_refuse "it isn't an absolute path"
      check_project_dir "${stored_project}"
    fi
  fi

  # -------------------------------------------------------------------------
  # Settings: a flag, else the stack's own environment variable, else .env,
  # else the default. No other variable of the calling shell is read.
  setting() {
    # setting KEY FLAG_VALUE ENV_NAME DEFAULT
    local key="$1" value="$2" env_name="$3" default="$4"
    [[ -n "${value}" || -z "${env_name}" ]] || value="${!env_name:-}"
    [[ -n "${value}" ]] || value="$(env_get "${ENV_FILE}" "${key}")"
    [[ -n "${value}" ]] || value="${default}"
    printf '%s' "${value}"
  }

  # The refs as given (#461): a flag, else the stack's variable, else the name an earlier run kept
  # (MINDSTONE_REF_NAME), else .env's ref (an install from before #461, or a commit), else main. A bare
  # re-run so follows what was given: a branch moves on, a tag stays. .env's MINDSTONE_REF and
  # CONSOLE_REF get the commit that is installed, set below.
  MINDSTONE_REF_NAME="$(setting MINDSTONE_REF_NAME "${arg_ref}" MINDSTONE_REF "")"
  [[ -n "${MINDSTONE_REF_NAME}" ]] || MINDSTONE_REF_NAME="$(setting MINDSTONE_REF "" "" main)"
  CONSOLE_REF_NAME="$(setting CONSOLE_REF_NAME "${arg_console_ref}" CONSOLE_REF "")"
  [[ -n "${CONSOLE_REF_NAME}" ]] || CONSOLE_REF_NAME="$(setting CONSOLE_REF "" "" main)"
  MINDSTONE_REF="${MINDSTONE_REF_NAME}"
  CONSOLE_REF="${CONSOLE_REF_NAME}"
  # Local checkouts to build from: a flag, else the one an earlier run kept in
  # .env. No shell variable is read for these. A build context set in .env by
  # hand that isn't an absolute path (a git URL, say) is left as it is, and the
  # stack's files then come from GitHub as usual.
  MINDSTONE_SOURCE=""
  CONSOLE_SOURCE=""
  if [[ "${from_github}" == "1" ]]; then
    [[ -z "${arg_source}${arg_console_source}" ]] || fail "--from-github can't be combined with --source or --console-source."
  else
    MINDSTONE_SOURCE="$(setting MINDSTONE_BUILD_CONTEXT "${arg_source}" "" "")"
    CONSOLE_SOURCE="$(setting CONSOLE_BUILD_CONTEXT "${arg_console_source}" "" "")"
    [[ -n "${arg_source}" || "${MINDSTONE_SOURCE}" == /* ]] || MINDSTONE_SOURCE=""
    [[ -n "${arg_console_source}" || "${CONSOLE_SOURCE}" == /* ]] || CONSOLE_SOURCE=""
    # The clone an earlier run made (#174) is the installer's own, cloned again at the ref each run.
    [[ -n "${arg_console_source}" || "${CONSOLE_SOURCE}" != "${INSTALL_DIR}/${CONSOLE_CLONE_NAME}" ]] || CONSOLE_SOURCE=""
  fi
  local msa_flag="--source" console_flag="--console-source"
  [[ -n "${arg_source}" ]] || msa_flag="MINDSTONE_BUILD_CONTEXT in ${ENV_FILE} (from an earlier run; --from-github clears it):"
  [[ -n "${arg_console_source}" ]] || console_flag="CONSOLE_BUILD_CONTEXT in ${ENV_FILE} (from an earlier run; --from-github clears it):"
  [[ -z "${MINDSTONE_SOURCE}" ]] || MINDSTONE_SOURCE="$(check_source "${msa_flag}" "${MINDSTONE_SOURCE}" deploy/docker/compose.yml)"
  [[ -z "${CONSOLE_SOURCE}" ]] || CONSOLE_SOURCE="$(check_source "${console_flag}" "${CONSOLE_SOURCE}" mindstone/librechat.yaml mindstone/.env.example)"
  # A build context set by hand that isn't a checkout path (a git URL), kept as it is.
  local msa_other_context="" console_other_context=""
  if [[ "${from_github}" != "1" ]]; then
    [[ -n "${MINDSTONE_SOURCE}" ]] || msa_other_context="$(env_get "${ENV_FILE}" MINDSTONE_BUILD_CONTEXT)"
    [[ -n "${CONSOLE_SOURCE}" ]] || console_other_context="$(env_get "${ENV_FILE}" CONSOLE_BUILD_CONTEXT)"
    [[ "${console_other_context}" != "${INSTALL_DIR}/${CONSOLE_CLONE_NAME}" ]] || console_other_context=""
  fi
  # No checkout and no build context of your own: the Console is cloned at its ref (#174).
  local console_clone=0
  [[ -n "${CONSOLE_SOURCE}" || -n "${console_other_context}" ]] || console_clone=1
  if [[ "${console_clone}" == "1" ]]; then
    # `command -v` isn't enough: on a Mac without the Command Line Tools, /usr/bin/git is a stub that fails.
    sgit --version >/dev/null 2>&1 || fail "git is required: the Console is cloned at its ref and built locally. Install git (on macOS: xcode-select --install), or give a Console checkout with --console-source."
    valid_clone_ref "${CONSOLE_REF}" || fail "Not a git ref the Console can be cloned at: ${CONSOLE_REF}"
    # Compose reads the build context from .env: a path with characters it treats specially would be misread.
    [[ "${INSTALL_DIR}" =~ ^/[A-Za-z0-9._/@+\ -]*$ ]] || fail "${INSTALL_DIR}: the install folder's path may hold only letters, digits, spaces and . _ / @ + - for the Console to be built there. Choose another --dir."
  fi
  COMPOSE_PROJECT_NAME="$(setting COMPOSE_PROJECT_NAME "" MINDSTONE_PROJECT mindstone-stack)"
  [[ "${COMPOSE_PROJECT_NAME}" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || fail "MINDSTONE_PROJECT must be lowercase letters, digits, - and _."
  # The name compose will use is this folder's, or the run stops here (#483).
  check_project_owner "${COMPOSE_PROJECT_NAME}"

  # -------------------------------------------------------------------------
  # Per-agent sandboxes (#396), settled here, before anything is downloaded, asked, built or written: a refusal changes
  # nothing. The mode (plan v2.2 2.17, PQ-R1, 2.24 C4): --no-agent-sandboxes, shared; --agent-sandboxes, per-agent or a
  # refusal; a fresh install's recorded decision (a first run that didn't complete), the same again; .env's
  # MINDSTONE_AGENT_SANDBOXES=1 (an earlier run), per-agent or a refusal that names --no-agent-sandboxes; otherwise a fresh
  # install (the gateway's volume holds no config) gets per-agent where every check passes and falls back to shared,
  # saying why, where one doesn't, and an existing install stays as it is (an update never installs them). The engine is
  # identified on every run, since its verdict is recorded in both modes (2.24 C5).
  local agent_mode=shared agent_required="" agent_turn_on="" agent_fresh="" agent_fresh_record="" agent_state="" agent_problem="" agent_note=""
  local agent_stored agent_fresh_prev agent_install_id="" agent_guard_gid_value="" agent_guard_gid_stored="" agent_project_agent="" agent_max_running=""
  agent_stored="$(env_get "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES)"
  agent_fresh_prev="$(env_get "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}")"
  [[ "${agent_fresh_prev}" == per-agent || "${agent_fresh_prev}" == shared ]] || agent_fresh_prev=""
  # Whether this is a fresh install, asked only when nothing recorded says: absent, present or unknown.
  # Read without this run's compose.override.yml, so never with an image it names: nothing this run's override names
  # runs before G11 has checked it (G9K rule 6).
  [[ "${agent_stored}" == 1 || -n "${agent_fresh_prev}" ]] || agent_state="$(DC_NO_OVERRIDE=1 gateway_config_state)"
  [[ -z "${agent_fresh_prev}" && "${agent_state}" != absent && "${agent_state}" != unknown ]] || agent_fresh=1
  if [[ "${agent_off_flag}" == 1 ]]; then
    agent_mode=shared
  elif [[ "${agent_on_flag}" == 1 ]]; then
    agent_mode=per-agent; agent_required="--agent-sandboxes"; agent_turn_on=1
  elif [[ -n "${agent_fresh_prev}" ]]; then
    agent_mode="${agent_fresh_prev}"
    [[ "${agent_mode}" != per-agent ]] || agent_turn_on=1
  elif [[ "${agent_stored}" == 1 ]]; then
    agent_mode=per-agent; agent_required="MINDSTONE_AGENT_SANDBOXES=1 in ${ENV_FILE}, from an earlier run"
  elif [[ "${agent_state}" == absent ]]; then
    agent_mode=per-agent; agent_turn_on=1
  elif [[ "${agent_state}" == unknown ]]; then
    agent_note="whether this is a fresh install couldn't be read from the gateway's volume (${COMPOSE_PROJECT_NAME}_gateway-runtime: there is no gateway image to read it with, or the read failed), so it keeps the shared sandbox; run the installer with --agent-sandboxes to set them up"
  fi
  agent_engine_check
  if [[ "${agent_mode}" == per-agent ]]; then
    agent_install_id="$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)"
    agent_max_running="$(env_get "${ENV_FILE}" MINDSTONE_SANDBOX_MAX_RUNNING)"
    agent_guard_gid_stored="$(env_get "${ENV_FILE}" MINDSTONE_GUARD_SOCKET_GID)"
    # Per-agent sandboxes don't use compose.override.yml (the override threshold, decided before S5b1's closing review
    # and fired by it: a key allowlist over the override still let a new named volume reach an existing engine volume).
    # Checked here, before anything that would read it. Asked for (the flag or the stored key): refused. A fresh
    # install's default: the shared sandbox instead, keeping the override, with the reason printed.
    if [[ -e "${INSTALL_DIR}/compose.override.yml" || -L "${INSTALL_DIR}/compose.override.yml" ]]; then
      [[ -z "${agent_required}" && "${agent_stored}" != 1 ]] || fail "${AGENT_OVERRIDE_REFUSED} Nothing was changed."
      agent_problem="there is a compose.override.yml here, and per-agent sandboxes don't use one. To set them up, move its settings into the installer's options or remove it, then run the installer with --agent-sandboxes; to keep the override, keep the shared sandbox, which needs nothing more"
    fi
    [[ -n "${agent_problem}" ]] || agent_problem="${AGENT_ENGINE_REASON}"
    # 2.24 D7: the guard names every sandbox <project>-sbx-<id>, and takes a project name of at most 63 characters.
    if [[ -z "${agent_problem}" && ! "${COMPOSE_PROJECT_NAME}" =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]]; then
      agent_problem="the compose project name ${COMPOSE_PROJECT_NAME} is ${#COMPOSE_PROJECT_NAME} characters long, and the engine guard takes one of at most 63 (MINDSTONE_PROJECT)"
    fi
    [[ -n "${agent_problem}" ]] || agent_problem="$(agent_memory_problem "${PROJECT_DIR}")"
    if [[ -z "${agent_problem}" && -n "${agent_install_id}" && ! "${agent_install_id}" =~ ^[0-9a-f]{32}$ ]]; then
      agent_problem="MINDSTONE_INSTALL_ID in ${ENV_FILE} isn't 32 lower-case hex characters (it is written once, and this install's sandboxes are labeled with it): put back the one it had"
    fi
    if [[ -z "${agent_problem}" && -n "${agent_max_running}" && ! "${agent_max_running}" =~ ^[1-9][0-9]{0,5}$ ]]; then
      agent_problem="MINDSTONE_SANDBOX_MAX_RUNNING in ${ENV_FILE} (${agent_max_running}) isn't a whole number of 1 or more"
    fi
    if [[ -z "${agent_problem}" ]]; then
      # G6: not 0, the Docker socket's group, the sandbox's or the project agent's, the gateway's 1000, the manager's 10402,
      # the guard's own 65534, or yours (the Console's).
      agent_guard_gid_value="$(agent_guard_gid "${agent_guard_gid_stored}" 0 "${AGENT_DOCKER_SOCKET_GID}" "$(env_get "${ENV_FILE}" MINDSTONE_SANDBOX_GID)" "${PROJECT_GID}" 1000 10402 65534 "$(id -g)")" ||
        agent_problem="no group from 10403 to 10499 is free for the engine guard's socket (each is 0, the Docker socket's, the sandbox's, yours or another service's)"
    fi
    if [[ -n "${agent_problem}" ]]; then
      if [[ -n "${agent_required}" ]]; then
        if [[ "${agent_required}" == "--agent-sandboxes" ]]; then
          fail "--agent-sandboxes: per-agent sandboxes can't be set up here: ${agent_problem}${AGENT_ENGINE_SHOWN:+ (${AGENT_ENGINE_SHOWN})}. Nothing was changed."
        fi
        fail "Per-agent sandboxes (${agent_required}) can't run here: ${agent_problem}${AGENT_ENGINE_SHOWN:+ (${AGENT_ENGINE_SHOWN})}. Nothing was changed. To go back to the shared sandbox, run the installer with --no-agent-sandboxes."
      fi
      # A fresh install's default: the shared sandbox instead, and why (2.24 C1, C4, D7).
      agent_mode=shared; agent_turn_on=""
      agent_note="${agent_problem}${AGENT_ENGINE_SHOWN:+ (${AGENT_ENGINE_SHOWN})}"
    fi
    [[ "${agent_mode}" != per-agent ]] || agent_install_id="${agent_install_id:-$(random_hex 16)}"
  fi
  [[ -z "${agent_note}" ]] || warn "Per-agent sandboxes aren't set up, so this install uses the shared sandbox: ${agent_note}."
  # In per-agent mode, every read before G11 (Users' agents, the fresh-install state) resolves the gateway image without
  # compose.override.yml: nothing this run's override names runs before G11 has checked it (G9K rule 6).
  local agent_pre_g11=""
  [[ "${agent_mode}" != per-agent ]] || agent_pre_g11=1
  # The fresh install's decision, kept in .env until the install completes once (2.24 C4): per-agent whenever that is this
  # fresh run's mode; shared only when it came from the explicit --no-agent-sandboxes on any fresh state (no gateway
  # volume, one that can't be read, or an earlier record), or from an earlier shared record (which only that flag
  # writes). A fallback (an engine or a check that fails) and an unknown fresh state without the flag record nothing,
  # and a run that records nothing clears an earlier record, so the next run decides again (an existing install stays as
  # it is, and unknown is shared).
  if [[ -n "${agent_fresh}" && "${agent_mode}" == per-agent ]]; then
    agent_fresh_record=per-agent
  elif [[ -n "${agent_fresh}" && "${agent_mode}" == shared && -z "${agent_note}" ]] &&
    [[ "${agent_off_flag}" == 1 || ( "${agent_on_flag}" == 0 && "${agent_fresh_prev}" == shared ) ]]; then
    agent_fresh_record=shared
  fi
  # --project-agent (2.24 A1, D5): with a project folder and per-agent sandboxes; an id .env can carry; the default agent's
  # alias is kept as default, the name the gateway gives its sandbox. Without the flag: .env's, else default.
  if [[ -n "${arg_project_agent}" ]]; then
    [[ -n "${PROJECT_DIR}" ]] || fail "--project-agent ${arg_project_agent}: there is no project folder here, so no agent can get one. Give --project <path> with it, or run it on an install that has one. Nothing was changed."
    [[ "${agent_mode}" == per-agent ]] || fail "--project-agent ${arg_project_agent}: it names the one agent that gets the project folder with per-agent sandboxes, and this install uses the shared sandbox, where every configured agent has the folder${agent_note:+ (per-agent sandboxes are not set up: ${agent_note})}. Nothing was changed."
    [[ "${arg_project_agent}" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fail "--project-agent ${arg_project_agent}: not an agent id the installer can keep in .env (1 to 64 lower-case letters, digits, _ and -, starting with a letter or a digit). Nothing was changed."
    agent_project_agent="${arg_project_agent}"
    if [[ "${agent_project_agent}" != default ]]; then
      agent_stack_state || fail "--project-agent ${arg_project_agent}: whether it is the default agent's alias couldn't be read from the gateway's config (${AGENT_STACK_WHY}). Nothing was changed."
      if [[ "${AGENT_STACK_ALIAS}" == "${agent_project_agent}" ]]; then
        log "--project-agent ${arg_project_agent}: that is the default agent's alias (routing.defaultAgentId), so it is kept as default, the name its sandbox has."
        agent_project_agent=default
      fi
    fi
  elif [[ -n "${PROJECT_DIR}" ]]; then
    agent_project_agent="$(env_get "${ENV_FILE}" MINDSTONE_PROJECT_AGENT)"
    agent_project_agent="${agent_project_agent:-default}"
    if [[ "${agent_mode}" == per-agent && ! "${agent_project_agent}" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]; then
      fail "MINDSTONE_PROJECT_AGENT in ${ENV_FILE} (${agent_project_agent}) isn't an agent id the installer can keep (1 to 64 lower-case letters, digits, _ and -). Run the installer with --project-agent <id>. Nothing was changed."
    fi
  fi
  # What they change, before anything applies them (2.17, 2.24 D2).
  if [[ -n "${agent_turn_on}" ]]; then
    agent_stack_state || true
    if [[ -n "${agent_required}" ]]; then
      agent_sandboxes_notice "--agent-sandboxes"
    else
      agent_sandboxes_notice "on by default for a fresh install on this engine; --no-agent-sandboxes keeps the shared sandbox"
    fi
  fi

  # -------------------------------------------------------------------------
  # The two host ports (#525), settled before anything is downloaded, cloned, built or asked.
  # A port given by a flag or by CONSOLE_PORT / MINDSTONE_GATEWAY_PORT is the person's choice and is
  # never changed: if it is in use, the run stops. A port nobody chose (the default, or the one .env
  # kept) that is in use is replaced: at a terminal the person is asked, otherwise the next free port
  # in a small range is taken and said so. A port this stack's own containers publish is free (a re-run).
  PORT_NOTES=()
  port_usable() { # whether PORT is free, or published by this stack already
    ! port_in_use "$1" || port_is_ours "$1"
  }
  valid_port_number() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
  next_free_port() { # next_free_port LOW HIGH START AVOID: the first free port from START up, then from LOW; empty when none
    local low="$1" high="$2" start="$3" avoid="$4" p
    (( start >= low && start <= high )) || start="${low}"
    for (( p = start; p <= high; p++ )); do
      [[ "${p}" != "${avoid}" ]] && ! port_in_use "${p}" && { printf '%s' "${p}"; return; }
    done
    for (( p = low; p < start; p++ )); do
      [[ "${p}" != "${avoid}" ]] && ! port_in_use "${p}" && { printf '%s' "${p}"; return; }
    done
    return 0
  }
  choose_port() { # choose_port VAR LABEL FLAG ENV_NAME ARG DEFAULT LOW HIGH OTHER OTHER_LABEL OTHER_EXPLICIT  (sets VAR)
    local var="$1" label="$2" flag="$3" env_name="$4" arg="$5" default="$6" low="$7" high="$8" other="$9" other_label="${10}" other_explicit="${11}"
    local explicit_via="" value stored suggestion answer reason heading
    if [[ -n "${arg}" ]]; then explicit_via="${flag}"
    elif [[ -n "${!env_name:-}" ]]; then explicit_via="${env_name}"
    fi
    value="$(setting "${env_name}" "${arg}" "${env_name}" "${default}")"
    valid_port_number "${value}" || fail "Not a port number: ${value}${explicit_via:+ (${explicit_via})}"
    value=$((10#${value}))
    if [[ -n "${explicit_via}" ]]; then
      # Both ports given, and the same: the only conflict that stops the run. A port given alone that
      # is the other one's default moves the other one.
      [[ "${value}" != "${other}" || "${other_explicit}" != 1 ]] || fail "The Console and the gateway can not share port ${value} (${explicit_via}). Choose another with ${flag} <port>."
      port_usable "${value}" || fail "Port ${value} on 127.0.0.1 is already in use (${explicit_via}). Stop what uses it, or choose another port with ${flag} <port>."
      printf -v "${var}" '%s' "${value}"
      return
    fi
    if [[ "${value}" != "${other}" ]] && port_usable "${value}"; then
      printf -v "${var}" '%s' "${value}"
      return
    fi
    stored="${value}"
    if [[ "${value}" == "${other}" ]]; then
      reason="${stored} is the ${other_label}'s port"
      heading="Port ${stored} is the ${other_label}'s port."
    else
      reason="${stored} is in use"
      heading="Port ${stored} is in use."
    fi
    suggestion="$(next_free_port "${low}" "${high}" "$((value + 1))" "${other}")"
    if have_tty; then
      while :; do
        if [[ -n "${suggestion}" ]]; then printf '%s Port for the %s [%s]: ' "${heading}" "${label}" "${suggestion}" >/dev/tty
        else printf '%s Port for the %s: ' "${heading}" "${label}" >/dev/tty
        fi
        IFS= read -r answer </dev/tty || fail "No answer for the ${label} port. Choose one with ${flag} <port>."
        [[ -n "${answer}" ]] || answer="${suggestion}"
        if [[ -z "${answer}" ]]; then printf 'Enter a port number.\n' >/dev/tty
        elif ! [[ "${answer}" =~ ^[0-9]{1,5}$ ]]; then printf 'That is not a port number.\n' >/dev/tty
        elif (( 10#${answer} < 1024 || 10#${answer} > 65535 )); then printf 'The port must be from 1024 to 65535.\n' >/dev/tty
        elif [[ "$((10#${answer}))" == "${other}" ]]; then printf 'That is the other port the stack uses (%s).\n' "${other}" >/dev/tty
        elif ! port_usable "$((10#${answer}))"; then printf 'Port %s is in use too.\n' "$((10#${answer}))" >/dev/tty
        else suggestion="$((10#${answer}))"; break
        fi
      done
    else
      [[ -n "${suggestion}" ]] || fail "${heading} No port from ${low} to ${high} is free. Stop what uses it, or choose a port with ${flag} <port>."
    fi
    printf -v "${var}" '%s' "${suggestion}"
    PORT_NOTES+=("$(printf '%s' "${label:0:1}" | tr '[:lower:]' '[:upper:]')${label:1} port changed from ${stored} to ${suggestion} because ${reason}.")
    log "${PORT_NOTES[${#PORT_NOTES[@]}-1]}"
  }
  local gateway_first gateway_given=0 console_given=0 gateway_via=""
  gateway_first="$(setting MINDSTONE_GATEWAY_PORT "${arg_gateway_port}" MINDSTONE_GATEWAY_PORT 19789)"
  if [[ -n "${arg_gateway_port}" ]]; then gateway_given=1; gateway_via=" (--gateway-port)"
  elif [[ -n "${MINDSTONE_GATEWAY_PORT:-}" ]]; then gateway_given=1; gateway_via=" (MINDSTONE_GATEWAY_PORT)"
  fi
  if [[ -n "${arg_console_port}" || -n "${CONSOLE_PORT:-}" ]]; then console_given=1; fi
  valid_port_number "${gateway_first}" || fail "Not a port number: ${gateway_first}${gateway_via}"
  choose_port CONSOLE_PORT Console --console-port CONSOLE_PORT "${arg_console_port}" 3080 3081 3099 "$((10#${gateway_first}))" gateway "${gateway_given}"
  choose_port MINDSTONE_GATEWAY_PORT gateway --gateway-port MINDSTONE_GATEWAY_PORT "${arg_gateway_port}" 19789 19790 19809 "${CONSOLE_PORT}" Console "${console_given}"
  local profiles ollama_url
  profiles="$(env_get "${ENV_FILE}" COMPOSE_PROFILES)"
  case "${ollama_mode}" in
    stack) profiles="ollama"; ollama_url="${STACK_OLLAMA_URL}" ;;
    host) profiles=""; ollama_url="${HOST_OLLAMA_URL}" ;;
    *) ollama_url="" ;;
  esac
  [[ -z "${arg_ollama_url}" ]] || ollama_url="${arg_ollama_url}"
  local previous_ollama_url
  previous_ollama_url="$(env_get "${ENV_FILE}" OLLAMA_BASE_URL)"
  ollama_url="$(setting OLLAMA_BASE_URL "${ollama_url}" MINDSTONE_OLLAMA_BASE_URL "${HOST_OLLAMA_URL}")"

  for ref in "${MINDSTONE_REF}" "${CONSOLE_REF}"; do
    # The refs go into download URLs and into git: no "..", which a URL path collapses into
    # another repository, no leading "-", no empty path segment.
    [[ "${ref}" =~ ^[A-Za-z0-9._/-]+$ && "${ref}" != -* && "${ref}" != *..* && "${ref}" != *//* && "${ref}" != /* && "${ref}" != */ ]] || fail "Not a git ref: ${ref}"
  done
  # Pin a ref from GitHub to its commit (#461), before anything is written: the host updater reads
  # the installed version at that commit, and compose builds and the files come from that same
  # commit. A local checkout ignores its ref, so it isn't looked up. The Console's clone gives its
  # own commit (below); a Console built from a URL in .env still takes its files from GitHub.
  pin_ref() { # pin_ref WHAT GIT_URL REPO REF EXAMPLE
    local sha rc=0
    if [[ "$4" =~ ^[0-9a-f]{40}$ ]]; then printf '%s' "$4"; return; fi
    if ! sgit --version >/dev/null 2>&1; then
      warn "git isn't installed, so $1's ref $4 isn't pinned to a commit in .env. Install git and run this again for the Console's Update button to work, or give a full commit as the ref."
      printf '%s' "$4"; return
    fi
    sha="$(resolve_ref "$2" "$4")" || rc=$?
    case "${rc}" in
      0) printf '%s' "${sha}" ;;
      2) fail "github.com/$3 couldn't be reached to look up $1's ref $4. Check this machine's internet connection and run this again." ;;
      *) fail "No release tag or branch $4 of $1 on github.com/$3. Give a release, as in $5, a branch, or a full 40-character commit." ;;
    esac
  }
  if [[ -z "${MINDSTONE_SOURCE}" ]]; then
    MINDSTONE_REF="$(pin_ref MindStone-Agent "${MSA_GIT_URL}" "${MSA_REPO}" "${MINDSTONE_REF_NAME}" "--ref v0.3.5-beta")" || exit 1
  fi
  if [[ -n "${console_other_context}" ]]; then
    CONSOLE_REF="$(pin_ref "the MindStone Console" "${CONSOLE_GIT_URL}" "${CONSOLE_REPO}" "${CONSOLE_REF_NAME}" "--console-ref v0.2.4-beta")" || exit 1
  fi
  # The Console's clone gives its commit later, after .env is written: its ref is looked up now, so a ref
  # GitHub doesn't have stops the run before anything changes (git is there: the clone needs it).
  local console_ref_check=""
  if [[ "${console_clone}" == "1" ]]; then
    console_ref_check="$(pin_ref "the MindStone Console" "${CONSOLE_GIT_URL}" "${CONSOLE_REPO}" "${CONSOLE_REF_NAME}" "--console-ref v0.2.4-beta")" || exit 1
  fi
  # Signed identity (#394): whether the MindStone-Agent being installed verifies it, which Users' agents need. Checked
  # here on its files, before anything is written, and again on the image built (after the build, before anything
  # stops or starts), which a build context or compose.override.yml can change.
  local gateway_verifies="" users_agents=""
  # A refusal when Users' agents can't be read: refuse_unreadable_flag STATE WHAT WAY_OUT.
  refuse_unreadable_flag() {
    fail "Whether Users' agents are on couldn't be read from the gateway's config.json (data/config.json in the ${COMPOSE_PROJECT_NAME}_gateway-runtime volume): ${1#unknown: }. $2, which Users' agents need. Fix config.json (the gateway's mindstone doctor names the problem; if its image is gone, start the stack once), or $3, then re-run."
  }
  local identity_files="${RAW_MSA}/${MINDSTONE_REF}"
  [[ -z "${MINDSTONE_SOURCE}" ]] || identity_files="${MINDSTONE_SOURCE}"
  gateway_verifies="$(gateway_verifies_identity "${identity_files}")" || fail "github.com/${MSA_REPO} couldn't be reached to check MindStone-Agent at ${MINDSTONE_REF_NAME}. Check this machine's internet connection and run this again."
  if [[ "${gateway_verifies}" != "yes" ]]; then
    users_agents="$(DC_NO_OVERRIDE="${agent_pre_g11}" users_agents_state)"
    case "${users_agents}" in
      off) ;;
      on) fail "MindStone-Agent at ${MINDSTONE_REF_NAME} predates signed identity (it has no ${GATEWAY_IDENTITY_MARKER}), which Users' agents need: install a version that has it, or turn multiUser.enabled off first. Nothing was changed." ;;
      *) refuse_unreadable_flag "${users_agents}" "MindStone-Agent at ${MINDSTONE_REF_NAME} predates signed identity" "install a version that has it" ;;
    esac
  fi
  # A Console that can't sign, while Users' agents are on: the gateway would have no Console key and refuse every
  # Console request that names a user. Refused, never installed with enforcement quietly off (#394). Checked as early
  # as the Console's files can be read (a checkout here; a clone here on GitHub at its pinned commit, then its files
  # before they replace the stack's), and in every case again in the Console image, before anything is stopped or
  # started. A Console built from a git URL (CONSOLE_BUILD_CONTEXT in .env) is checked in its image only: GitHub's files
  # at CONSOLE_REF aren't what compose builds there, so its build comes first.
  refuse_console_lockout() {
    [[ -n "${users_agents}" ]] || users_agents="$(DC_NO_OVERRIDE="${agent_pre_g11}" users_agents_state)"
    case "${users_agents}" in
      off) ;;
      on) fail "Users' agents are on, but this Console can't sign requests: update the Console (CONSOLE_REF) or turn multiUser.enabled off, then re-run." ;;
      *) refuse_unreadable_flag "${users_agents}" "This Console can't sign requests" "install a Console release that signs (CONSOLE_REF)" ;;
    esac
  }
  local console_signs=""
  if [[ -n "${CONSOLE_SOURCE}" ]]; then
    console_signs="$(console_signs_identity "${CONSOLE_SOURCE}")"
  elif [[ "${console_clone}" == "1" ]]; then
    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || fail "github.com/${CONSOLE_REPO} couldn't be reached to check the MindStone Console at ${CONSOLE_REF_NAME}. Check this machine's internet connection and run this again."
  fi
  [[ "${console_signs}" != "no" ]] || refuse_console_lockout
  # --users-agents (#555): a fresh install only. A volume that already holds a gateway config is refused here, before
  # anything is written, unless Users' agents there are read as the value asked for (a rerun of the same command, which
  # changes nothing; the check in the image just built makes sure of that). One this can't read is checked again in
  # the image just built, after the build.
  if [[ -n "${users_agents_flag}" && "$(DC_NO_OVERRIDE="${agent_pre_g11}" gateway_config_state)" == "present" ]]; then
    [[ -n "${users_agents}" ]] || users_agents="$(DC_NO_OVERRIDE="${agent_pre_g11}" users_agents_state)"
    [[ "${users_agents}" == "${users_agents_flag}" ]] || fail "--users-agents ${users_agents_flag}: ${USERS_AGENTS_EXISTING_TEXT}"
  fi
  # The address the gateway container uses for Ollama.
  [[ "${ollama_url}" =~ ^https?://[^/[:space:]]+(/[^[:space:]]*)?$ ]] || fail "Not an http(s) URL for Ollama: ${ollama_url}"
  local ollama_host="${ollama_url#*://}"
  ollama_host="${ollama_host%%/*}"
  ollama_host="${ollama_host%:*}"
  case "${ollama_host}" in
    localhost|127.*|0.0.0.0|"[::1]"|"[::]")
      warn "Ollama at ${ollama_url}: inside the gateway container, ${ollama_host} is the container itself, not this machine. Use ${HOST_OLLAMA_URL} for Ollama on this machine." ;;
  esac
  [[ "${ollama_url%/}" == */v1 ]] || warn "Ollama at ${ollama_url}: the address should end in /v1 (Ollama's OpenAI-compatible API), as in ${HOST_OLLAMA_URL}."

  # -------------------------------------------------------------------------
  # The admin account's details, asked for or checked before the long build.
  local admin_marker="${INSTALL_DIR}/.admin-created" admin_mode="none" admin_username="" admin_password=""
  if [[ -f "${admin_marker}" ]]; then
    admin_mode="done"
  elif [[ -n "${admin_email}" ]]; then
    valid_email "${admin_email}" || fail "--admin-email is not an email address the Console accepts (letters, digits and _ + - . before the @, no dot first, last or doubled)."
    admin_name="${admin_name:-Admin}"
    valid_name "${admin_name}" || fail "--admin-name must be 3 to 80 characters."
    admin_mode="generated"
  elif have_tty; then
    printf '\nThe MindStone Console admin account.\n' >/dev/tty
    while :; do
      printf 'Email: ' >/dev/tty; IFS= read -r admin_email </dev/tty
      valid_email "${admin_email}" && break
      printf 'That is not an email address.\n' >/dev/tty
    done
    while :; do
      printf 'Name [Admin]: ' >/dev/tty; IFS= read -r admin_name </dev/tty
      admin_name="${admin_name:-Admin}"
      valid_name "${admin_name}" && break
      printf 'The name must be 3 to 80 characters.\n' >/dev/tty
    done
    local again=""
    while :; do
      printf 'Password (8 to 128 characters, not shown): ' >/dev/tty; IFS= read -rs admin_password </dev/tty; printf '\n' >/dev/tty
      printf 'Password again: ' >/dev/tty; IFS= read -rs again </dev/tty; printf '\n' >/dev/tty
      if [[ "${#admin_password}" -lt 8 || "${#admin_password}" -gt 128 ]]; then
        printf 'It must be 8 to 128 characters.\n' >/dev/tty
      elif [[ "${admin_password}" != "${again}" ]]; then
        printf 'They do not match.\n' >/dev/tty
      else
        break
      fi
    done
    again=""
    admin_mode="asked"
  fi
  if [[ "${admin_mode}" == "generated" || "${admin_mode}" == "asked" ]]; then
    admin_email="$(printf '%s' "${admin_email}" | tr '[:upper:]' '[:lower:]')"
    admin_username="$(username_for "${admin_email}")"
  fi

  # -------------------------------------------------------------------------
  # The install folder and its settings
  log "Install dir:        ${INSTALL_DIR}"
  [[ -z "${MINDSTONE_SOURCE}${CONSOLE_SOURCE}" ]] || git_lazy_fetch_warning
  if [[ -n "${MINDSTONE_SOURCE}" ]]; then
    log "MindStone-Agent:    $(describe_source "${MINDSTONE_SOURCE}")"
  elif [[ -n "${msa_other_context}" ]]; then
    log "MindStone-Agent:    built from ${msa_other_context} (MINDSTONE_BUILD_CONTEXT in .env); files from github.com/${MSA_REPO} at ${MINDSTONE_REF_NAME} ($(shown_commit "${MINDSTONE_REF}"))"
  else
    log "MindStone-Agent:    github.com/${MSA_REPO} at ${MINDSTONE_REF_NAME} ($(shown_commit "${MINDSTONE_REF}"))"
  fi
  if [[ -n "${CONSOLE_SOURCE}" ]]; then
    log "MindStone Console:  $(describe_source "${CONSOLE_SOURCE}")"
  elif [[ -n "${console_other_context}" ]]; then
    log "MindStone Console:  built from ${console_other_context} (CONSOLE_BUILD_CONTEXT in .env); files from github.com/${CONSOLE_REPO} at ${CONSOLE_REF_NAME} ($(shown_commit "${CONSOLE_REF}"))"
  else
    log "MindStone Console:  github.com/${CONSOLE_REPO} at ${CONSOLE_REF_NAME} (a shallow clone in ${INSTALL_DIR}/${CONSOLE_CLONE_NAME}, built there)"
  fi
  # Run from a checkout (a fork, say) without --source: say it isn't what gets built.
  if [[ -z "${MINDSTONE_SOURCE}" && -z "${msa_other_context}" && -n "${SCRIPT_CHECKOUT}" ]]; then
    warn "This installs from GitHub (github.com/${MSA_REPO}), not from this checkout (${SCRIPT_CHECKOUT}). To install this checkout: --source ${SCRIPT_CHECKOUT}"
  fi
  log "Console port:       127.0.0.1:${CONSOLE_PORT}   gateway port: 127.0.0.1:${MINDSTONE_GATEWAY_PORT}"
  log "Compose project:    ${COMPOSE_PROJECT_NAME}"
  local project_line=""
  if [[ -n "${PROJECT_DIR}" ]]; then
    project_line="Project folder: ${PROJECT_DIR}, read-write at /workspace/project in the sandbox (.git read-only); the sandbox runs as ${PROJECT_UID}:${PROJECT_GID} (${ENGINE_CLASS} engine)"
    [[ -z "${PROJECT_CASELESS}" ]] || project_line+="; the folder is case-insensitive, so every spelling of .git is mounted read-only"
    log "${project_line}"
  fi
  # Per-agent sandboxes (#396): which mode this run installs, said here and in the summary.
  local agent_line=""
  if [[ "${agent_mode}" == per-agent ]]; then
    agent_line="Per-agent sandboxes: on (${AGENT_ENGINE_SHOWN}; the engine guard runs as uid ${AGENT_GUARD_UID})${PROJECT_DIR:+; the project folder goes to ${agent_project_agent:-default} only}. docker compose in the install folder reads its files from COMPOSE_FILE in .env, and compose.override.yml isn't used"
  elif [[ "${agent_off_flag}" == 1 && ( "${agent_stored}" == 1 || -n "$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)" ) ]]; then
    agent_line="Per-agent sandboxes: removed (--no-agent-sandboxes), with this install's sandbox containers and networks; the shared sandbox is back"
  elif [[ -n "${agent_note}" ]]; then
    agent_line="Per-agent sandboxes: not set up (${agent_note})"
  fi
  # (A fallback's reason was warned about above.)
  [[ -z "${agent_line}" || -n "${agent_note}" ]] || log "${agent_line}"

  make_install_dir
  chmod 700 "${INSTALL_DIR}"
  [[ -f "${INSTALL_DIR}/${MARKER}" ]] || printf 'This folder is a MindStone stack install (install-stack.sh). Delete it only with the commands --uninstall prints.\n' >"${INSTALL_DIR}/${MARKER}"
  # Whether this run upgrades an earlier install (#453: the summary says when an upgrade turns the updater
  # on): its stack has started before, so the gateway's volume is there. A first run that stopped early left
  # a .env but never started the stack. And whether that install was built from local checkouts.
  local existing_install=0 previous_local_source
  ! docker volume inspect "${COMPOSE_PROJECT_NAME}_gateway-runtime" >/dev/null 2>&1 || existing_install=1
  previous_local_source="$(env_get "${ENV_FILE}" MINDSTONE_LOCAL_SOURCE 2>/dev/null || true)"
  [[ -f "${ENV_FILE}" ]] || { (umask 077; : >"${ENV_FILE}"); }
  chmod 600 "${ENV_FILE}"
  # --no-agent-sandboxes (#396, 2.23 ruling 10, 2.24 C6): this install's sandboxes go first, the labeled sweep, before
  # this run writes .env or removes the overlay, so a sweep that fails leaves everything as it was. The later sweep (just
  # before up) still runs, for a run that stops between the two.
  if [[ "${agent_off_flag}" == 1 && -n "$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)" ]]; then
    agent_sandbox_sweep "$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)"
    AGENT_SWEPT="${AGENT_SWEPT_TEXT}"
  fi
  # A fresh install's decision (#396, 2.24 C4), before .env is copied for a rollback below: a run that stops puts .env
  # back with it, so the next run decides the same way.
  if [[ -n "${agent_fresh_record}" ]]; then
    env_set "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}" <<<"${agent_fresh_record}"
    AGENT_FRESH_KEPT=" (except ${AGENT_SANDBOXES_FRESH_KEY}=${agent_fresh_record}, kept in .env so the next run sets up the same)"
  elif [[ -n "${agent_fresh_prev}" ]]; then
    env_unset "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}"
  fi
  # The project folder's approval as it was before this run (option (b), 2.24 D4).
  local agent_approval_before
  agent_approval_before="$(agent_approval "${ENV_FILE}")"

  # .env as it was, byte for byte, for a rollback (put_back_files): before this run writes it. It holds no secrets.
  ROLLBACK_FILES_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-files.XXXXXX")"
  cp -p "${ENV_FILE}" "${ROLLBACK_FILES_DIR}/.env"
  # The Console's clone (#174), before .env is written: its files are checked before they replace the stack's (#394).
  local console_commit=""
  if [[ "${console_clone}" == "1" ]]; then
    log "Cloning the Console at ${CONSOLE_REF_NAME}..."
    console_commit="$(clone_console "${CONSOLE_REF_NAME}")"
    log "MindStone Console:  commit ${console_commit}"
  fi

  # Compose's own settings (no secrets): read by every `docker compose` in the install dir.
  env_set "${ENV_FILE}" COMPOSE_PROJECT_NAME <<<"${COMPOSE_PROJECT_NAME}"
  # Which installer made this install (#357): the Console's Updates card shows this installer's update command.
  env_set "${ENV_FILE}" MINDSTONE_INSTALLER <<<"sh"
  # Which half is built from a local checkout (#375): both, msa, console, or 0 (none). A half from a checkout
  # ignores its ref, a half from GitHub doesn't, so the Updates card gives each case its own command. Only which
  # half: the gateway is never told the paths.
  local local_source=0
  if [[ -n "${MINDSTONE_SOURCE}" && -n "${CONSOLE_SOURCE}" ]]; then local_source=both
  elif [[ -n "${MINDSTONE_SOURCE}" ]]; then local_source=msa
  elif [[ -n "${CONSOLE_SOURCE}" ]]; then local_source=console
  fi
  env_set "${ENV_FILE}" MINDSTONE_LOCAL_SOURCE <<<"${local_source}"
  # A ref the Console is cloned at is written once the clone worked (below), so a bad one isn't kept.
  if [[ "${console_clone}" != "1" ]]; then
    env_set "${ENV_FILE}" CONSOLE_REF <<<"${CONSOLE_REF}"
    env_set "${ENV_FILE}" CONSOLE_REF_NAME <<<"${CONSOLE_REF_NAME}"
  fi
  env_set "${ENV_FILE}" CONSOLE_PORT <<<"${CONSOLE_PORT}"
  env_set "${ENV_FILE}" MINDSTONE_GATEWAY_PORT <<<"${MINDSTONE_GATEWAY_PORT}"
  env_set "${ENV_FILE}" OLLAMA_BASE_URL <<<"${ollama_url}"
  if [[ -n "${MINDSTONE_SOURCE}" ]]; then
    env_set "${ENV_FILE}" MINDSTONE_BUILD_CONTEXT <<<"${MINDSTONE_SOURCE}"
  elif [[ "${from_github}" == "1" ]]; then
    env_unset "${ENV_FILE}" MINDSTONE_BUILD_CONTEXT
  fi
  if [[ "${console_clone}" == "1" ]]; then
    # The commit the clone is at is the Console's ref (#461), as MINDSTONE_REF is MindStone-Agent's.
    CONSOLE_REF="${console_commit}"
    env_set "${ENV_FILE}" CONSOLE_REF <<<"${CONSOLE_REF}"
    env_set "${ENV_FILE}" CONSOLE_REF_NAME <<<"${CONSOLE_REF_NAME}"
    env_set "${ENV_FILE}" CONSOLE_BUILD_CONTEXT <<<"${INSTALL_DIR}/${CONSOLE_CLONE_NAME}"
    env_set "${ENV_FILE}" CONSOLE_COMMIT <<<"${console_commit}"
  elif [[ -n "${CONSOLE_SOURCE}" ]]; then
    env_set "${ENV_FILE}" CONSOLE_BUILD_CONTEXT <<<"${CONSOLE_SOURCE}"
    env_unset "${ENV_FILE}" CONSOLE_COMMIT
  elif [[ "${from_github}" == "1" ]]; then
    env_unset "${ENV_FILE}" CONSOLE_BUILD_CONTEXT
    env_unset "${ENV_FILE}" CONSOLE_COMMIT
  fi
  # MindStone-Agent's ref is written once the Console's clone has worked (#461 review): a Console ref that
  # can't be cloned (a full commit GitHub doesn't have, which ls-remote can't look up) then leaves .env
  # naming the release that is installed, not one this run never got to.
  env_set "${ENV_FILE}" MINDSTONE_REF <<<"${MINDSTONE_REF}"
  env_set "${ENV_FILE}" MINDSTONE_REF_NAME <<<"${MINDSTONE_REF_NAME}"
  env_set "${ENV_FILE}" UID <<<"$(id -u)"
  env_set "${ENV_FILE}" GID <<<"$(id -g)"
  if [[ -n "${profiles}" ]]; then
    env_set "${ENV_FILE}" COMPOSE_PROFILES <<<"${profiles}"
  else
    env_unset "${ENV_FILE}" COMPOSE_PROFILES
  fi
  # Option (b) (#396, 2.24 D4): the mark is written before the approval keys, so a signal between them can't leave a new
  # approval without it; it is dropped below when the approval turns out unchanged (and no earlier run left it).
  local agent_pending_before
  agent_pending_before="$(env_get "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}")"
  if [[ "${agent_mode}" == per-agent ]]; then
    env_set "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}" <<<"1"
  fi
  # The project folder (#613): its resolved path and its owner's ids, which compose.yml gives the sandbox.
  if [[ -n "${PROJECT_DIR}" ]]; then
    env_set "${ENV_FILE}" MINDSTONE_PROJECT_DIR <<<"${PROJECT_DIR}"
    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_UID <<<"${PROJECT_UID}"
    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_GID <<<"${PROJECT_GID}"
    env_set "${ENV_FILE}" MINDSTONE_PROJECT_ID <<<"${PROJECT_ID}"
    if [[ -n "${PROJECT_CASELESS}" ]]; then env_set "${ENV_FILE}" MINDSTONE_PROJECT_CASELESS <<<"1"; else env_unset "${ENV_FILE}" MINDSTONE_PROJECT_CASELESS; fi
    # The one agent that gets the folder with per-agent sandboxes (#396, 2.24 D5), in step with the folder's keys.
    env_set "${ENV_FILE}" MINDSTONE_PROJECT_AGENT <<<"${agent_project_agent:-default}"
  else
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_DIR
    env_unset "${ENV_FILE}" MINDSTONE_SANDBOX_UID
    env_unset "${ENV_FILE}" MINDSTONE_SANDBOX_GID
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_CASELESS
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID
    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_AGENT
  fi
  # Option (b) (#396, 2.24 D4): a changed approval stays marked in .env until the old project sandbox is removed (at the
  # start, below). A run that stops before then puts .env back, the approval and the mark with it; one that stops in the
  # removal (a docker call that fails, a signal) keeps both, so the next run removes it though the approval it compares
  # no longer changes. An unchanged approval drops the mark written above, unless an earlier run left it.
  if [[ "${agent_mode}" == per-agent && "${agent_pending_before}" != 1 && "$(agent_approval "${ENV_FILE}")" == "${agent_approval_before}" ]]; then
    env_unset "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}"
  fi
  # Per-agent sandboxes (#396): the keys the overlay reads, all written before the first docker compose call that uses it
  # (2.24 C1: its required keys make every call fail until they are here), then the key that turns it on.
  local agent_key
  if [[ "${agent_mode}" == per-agent ]]; then
    # Written once, never changed: the label on every container and network the guard makes for this install.
    env_set "${ENV_FILE}" MINDSTONE_INSTALL_ID <<<"${agent_install_id}"
    # The engine's socket on this host, and its group (stat, 2.24 C1): the guard's bind and its group_add.
    env_set "${ENV_FILE}" MINDSTONE_DOCKER_SOCKET <<<"${AGENT_DOCKER_SOCKET}"
    env_set "${ENV_FILE}" MINDSTONE_DOCKER_SOCKET_GID <<<"${AGENT_DOCKER_SOCKET_GID}"
    # The guard socket's group (ruling 8): kept, and picked again only on a collision.
    if [[ -n "${agent_guard_gid_stored}" && "${agent_guard_gid_stored}" != "${agent_guard_gid_value}" ]]; then
      log "Per-agent sandboxes: the guard socket's group ${agent_guard_gid_stored} is also another group the stack uses, so it is now ${agent_guard_gid_value}."
    fi
    env_set "${ENV_FILE}" MINDSTONE_GUARD_SOCKET_GID <<<"${agent_guard_gid_value}"
    # The host's ceiling on running sandboxes (plan v1.2 2.10: 16), written when there is none; one you set is kept.
    [[ -n "${agent_max_running}" ]] || env_set "${ENV_FILE}" MINDSTONE_SANDBOX_MAX_RUNNING <<<"16"
    # The shared sandbox image's tag, which the guard pins: Compose's own name for it until the files are fetched, when
    # the resolved config says (below).
    [[ -n "$(env_get "${ENV_FILE}" MINDSTONE_SANDBOX_IMAGE)" ]] || env_set "${ENV_FILE}" MINDSTONE_SANDBOX_IMAGE <<<"${COMPOSE_PROJECT_NAME}-sandbox"
    env_set "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES <<<"1"
    # A bare docker compose in the install folder (the printed Start and Manage commands, 2.24 C3) reads the files from
    # here, in dc's order. Compose takes COMPOSE_FILE from .env, splits it at ":" and reads each name from the folder it
    # runs in, which every printed command cds into first. compose.override.yml is never listed: per-agent sandboxes
    # don't use one (the installer refuses to run while one exists), and while COMPOSE_FILE is set a bare docker compose
    # doesn't read one added later either.
    local compose_files="compose.yml"
    compose_files+=":${AGENT_SANDBOX_OVERLAY}"
    [[ -z "${PROJECT_DIR}" ]] || compose_files+=":compose.project.yml"
    [[ -z "${PROJECT_DIR}" || -z "${PROJECT_CASELESS}" ]] || compose_files+=":compose.project-caseless.yml"
    env_set "${ENV_FILE}" COMPOSE_FILE <<<"${compose_files}"
  else
    env_unset "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES
    [[ "$(env_get "${ENV_FILE}" COMPOSE_FILE)" != *"${AGENT_SANDBOX_OVERLAY}"* ]] || env_unset "${ENV_FILE}" COMPOSE_FILE
  fi
  # The engine verdict (2.24 C5), on every run in both modes; --no-agent-sandboxes takes it out with the mode (C6).
  if [[ "${agent_off_flag}" == 1 ]]; then
    for agent_key in "${ENGINE_VERDICT_KEYS[@]}"; do env_unset "${ENV_FILE}" "${agent_key}"; done
  else
    if [[ -n "${AGENT_ENGINE_REASON}" ]]; then env_safe "refused:${AGENT_ENGINE_REASON}" | env_set "${ENV_FILE}" MINDSTONE_ENGINE_VERDICT; else env_set "${ENV_FILE}" MINDSTONE_ENGINE_VERDICT <<<"accepted"; fi
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_CLASS <<<"${AGENT_ENGINE_CLASS}"
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_VERSION <<<"${AGENT_ENGINE_VERSION}"
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_API <<<"${AGENT_ENGINE_API}"
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_LIMITS <<<"${AGENT_ENGINE_LIMITS}"
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_SECCOMP <<<"${AGENT_ENGINE_SECCOMP}"
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_LSM <<<"${AGENT_ENGINE_LSM}"
    env_set "${ENV_FILE}" MINDSTONE_ENGINE_RECORDED_AT <<<"$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  fi

  # -------------------------------------------------------------------------
  # Files, pinned to the refs, or from the local checkouts
  local msa_files="${RAW_MSA}/${MINDSTONE_REF}" console_files="${RAW_CONSOLE}/${CONSOLE_REF}"
  [[ -z "${MINDSTONE_SOURCE}" ]] || msa_files="${MINDSTONE_SOURCE}"
  [[ -z "${CONSOLE_SOURCE}" ]] || console_files="${CONSOLE_SOURCE}"
  [[ "${console_clone}" != "1" ]] || console_files="${INSTALL_DIR}/${CONSOLE_CLONE_NAME}"
  log "Getting the stack's files..."
  # The files below as they were, for a rollback (put_back_files).
  local kept_file
  for kept_file in "${ROLLBACK_FILES[@]}"; do
    [[ ! -f "${INSTALL_DIR}/${kept_file}" ]] || cp -p "${INSTALL_DIR}/${kept_file}" "${ROLLBACK_FILES_DIR}/${kept_file}"
  done
  # From here until the stack starts, a stop puts back .env and these files (#590); from the build on, the images too.
  ROLLBACK_FILES_ARMED=1
  download "${msa_files}/deploy/docker/compose.yml" "${INSTALL_DIR}/compose.yml"
  # The project folder's files (#613), from the same ref as compose.yml; without a project, none.
  local no_project_files="A MindStone-Agent from before project folders (#613) has none: install a newer release, or run with --no-project."
  if [[ -n "${PROJECT_DIR}" ]]; then
    download "${msa_files}/deploy/docker/compose.project.yml" "${INSTALL_DIR}/compose.project.yml" "${no_project_files}"
    if [[ -n "${PROJECT_CASELESS}" ]]; then
      download "${msa_files}/deploy/docker/compose.project-caseless.yml" "${INSTALL_DIR}/compose.project-caseless.yml" "${no_project_files}"
    else
      rm -f "${INSTALL_DIR}/compose.project-caseless.yml"
    fi
  else
    rm -f "${INSTALL_DIR}/compose.project.yml" "${INSTALL_DIR}/compose.project-caseless.yml"
  fi
  # Per-agent sandboxes' overlay (#396), from the same ref; in shared mode, none.
  if [[ "${agent_mode}" == per-agent ]]; then
    download "${msa_files}/deploy/docker/${AGENT_SANDBOX_OVERLAY}" "${INSTALL_DIR}/${AGENT_SANDBOX_OVERLAY}" "A MindStone-Agent from before per-agent sandboxes (#396) has none: install a newer release, or run with --no-agent-sandboxes."
    # The tag Compose gives the shared sandbox image it builds (<project>-sandbox, or the image: compose.override.yml
    # names), read from the resolved config now that every file is here, with the overlay's profile on. The guard's config
    # takes any tag of that form (guard.mjs: MINDSTONE_SANDBOX_IMAGE).
    local sandbox_config="" sandbox_image
    sandbox_config="$(dc --profile shared-sandbox config --format json --no-env-resolution </dev/null 2>/dev/null)" || sandbox_config=""
    sandbox_image="$(service_image sandbox <<<"${sandbox_config}")"
    env_set "${ENV_FILE}" MINDSTONE_SANDBOX_IMAGE <<<"${sandbox_image:-${COMPOSE_PROJECT_NAME}-sandbox}"
  else
    rm -f "${INSTALL_DIR}/${AGENT_SANDBOX_OVERLAY}"
  fi
  download "${console_files}/mindstone/librechat.yaml" "${INSTALL_DIR}/librechat.yaml"
  download "${console_files}/mindstone/.env.example" "${INSTALL_DIR}/console.env.example"
  mkdir -p "${INSTALL_DIR}/data/mongo" "${INSTALL_DIR}/data/uploads" "${INSTALL_DIR}/data/images" "${INSTALL_DIR}/data/logs"
  # The host updater's status (#322), mounted read-only into the gateway. Made on every install,
  # so the mount always has a folder the stack's user owns.
  mkdir -p "${INSTALL_DIR}/data/update-status"
  chmod 755 "${INSTALL_DIR}/data/update-status"
  # The host updater (#453): on by default, so an Admin can update from the Console. It acts only when an
  # Admin presses Update there. MINDSTONE_UPDATER_CHOSEN is the user's choice (on or off, from --with-updater
  # or --without-updater; absent: never chose). MINDSTONE_UPDATER is what is in effect (on, off, or
  # unavailable). Never chose: on, except an install built from local checkouts (the updater doesn't update
  # one). An install whose old installer left it off, or never wrote it, never chose: an upgrade turns it on
  # and the summary says so. A machine that can't run it (no python3, launchd or systemd user session): an
  # explicit --with-updater fails; otherwise an updater already on is left exactly as it was (this run may
  # come from a shell without the user's session), and one that wasn't on is "unavailable", with the reason.
  local previous_updater updater_choice updater_desired updater_upgraded="" updater_skip="" updater_left=""
  previous_updater="$(env_get "${ENV_FILE}" MINDSTONE_UPDATER)"
  updater_choice="$(env_get "${ENV_FILE}" MINDSTONE_UPDATER_CHOSEN)"
  [[ "${updater_choice}" == "on" || "${updater_choice}" == "off" ]] || updater_choice=""
  [[ -z "${updater_flag}" ]] || updater_choice="${updater_mode}"
  if [[ -n "${updater_choice}" ]]; then
    updater_desired="${updater_choice}"
  elif [[ "${local_source}" != "0" ]]; then
    updater_desired="off"
  else
    updater_desired="on"
  fi
  updater_mode="${updater_desired}"
  if [[ "${updater_desired}" == "on" ]]; then
    updater_skip="$(updater_prereq_reason)"
    if [[ -n "${updater_skip}" ]]; then
      [[ -z "${updater_flag}" ]] || fail "--with-updater: ${updater_skip}."
      if [[ "${previous_updater}" == "on" ]]; then updater_left=1; else updater_mode="unavailable"; fi
    elif [[ -z "${updater_choice}" && "${existing_install}" == "1" && "${previous_updater}" != "on" && ( -z "${previous_local_source}" || "${previous_local_source}" == "0" ) ]]; then
      updater_upgraded=1
    fi
  fi
  # Written before the stack starts, so the gateway reports it (compose passes MINDSTONE_UPDATER in).
  env_set "${ENV_FILE}" MINDSTONE_UPDATER <<<"${updater_mode}"
  if [[ -n "${updater_choice}" ]]; then env_set "${ENV_FILE}" MINDSTONE_UPDATER_CHOSEN <<<"${updater_choice}"; else env_unset "${ENV_FILE}" MINDSTONE_UPDATER_CHOSEN; fi
  # The updater's script, from this release, whenever the updater is on: also when the updater itself runs
  # this installer, so an update from the Console brings the new release's updater (#453 review).
  if [[ "${updater_mode}" == "on" && -z "${updater_left}" ]]; then
    mkdir -p "${INSTALL_DIR}/updater"
    download "${msa_files}/deploy/updater/mindstone-updater.sh" "${INSTALL_DIR}/updater/mindstone-updater.sh"
    chmod 755 "${INSTALL_DIR}/updater/mindstone-updater.sh"
  fi
  if [[ -f "${INSTALL_DIR}/compose.override.yml" ]]; then
    log "Using your compose.override.yml."
  fi

  # -------------------------------------------------------------------------
  # Secrets: generated once, into 600 files, never printed. A re-run keeps them.
  local gateway_env="${INSTALL_DIR}/gateway.env" console_env="${INSTALL_DIR}/console.env" search_env="${INSTALL_DIR}/search.env" created_console_env=0
  umask 077
  if [[ ! -f "${console_env}" ]]; then
    cp "${INSTALL_DIR}/console.env.example" "${console_env}"
    created_console_env=1
  fi
  [[ -f "${gateway_env}" ]] || : >"${gateway_env}"
  [[ -f "${search_env}" ]] || : >"${search_env}"
  chmod 600 "${console_env}" "${gateway_env}" "${search_env}"

  fill_if_empty() {
    # fill_if_empty FILE KEY BYTES: a new random value, only when KEY has none.
    if [[ -z "$(env_get "$1" "$2")" ]]; then
      random_hex "$3" | env_set "$1" "$2"
    fi
  }
  fill_if_empty "${console_env}" CREDS_KEY 32
  fill_if_empty "${console_env}" CREDS_IV 16
  fill_if_empty "${console_env}" JWT_SECRET 32
  fill_if_empty "${console_env}" JWT_REFRESH_SECRET 32
  fill_if_empty "${console_env}" MINDSTONE_ADMIN_TOKEN 32
  fill_if_empty "${console_env}" MEILI_MASTER_KEY 32
  fill_if_empty "${gateway_env}" MINDSTONE_AGENT_GATEWAY_TOKEN 32
  fill_signing_key_if_empty() {
    # fill_signing_key_if_empty FILE: the Console's identity signing key (#394), an Ed25519 seed written as
    # ed25519-priv:<base64 of 32 bytes>, only when FILE has none. Only a whole key is written; the count below
    # stops the run when there is none.
    local seed
    if [[ -z "$(env_get "$1" MINDSTONE_IDENTITY_SIGNING_KEY)" ]]; then
      seed="$(random_base64 32)"
      [[ ! "${seed}" =~ ^[A-Za-z0-9+/]{43}=$ ]] || printf 'ed25519-priv:%s' "${seed}" | env_set "$1" MINDSTONE_IDENTITY_SIGNING_KEY
      seed=""
    fi
  }
  fill_signing_key_if_empty "${console_env}"
  # The search index's key is the same in both files: console.env holds it.
  local meili_key
  meili_key="$(env_get "${console_env}" MEILI_MASTER_KEY)"
  [[ "$(env_get "${search_env}" MEILI_MASTER_KEY)" == "${meili_key}" ]] || printf '%s' "${meili_key}" | env_set "${search_env}" MEILI_MASTER_KEY
  meili_key=""

  # The gateway token is the same in both files: gateway.env holds it.
  local gateway_token
  gateway_token="$(env_get "${gateway_env}" MINDSTONE_AGENT_GATEWAY_TOKEN)"
  if [[ "$(env_get "${console_env}" MINDSTONE_GATEWAY_TOKEN)" != "${gateway_token}" ]]; then
    printf '%s' "${gateway_token}" | env_set "${console_env}" MINDSTONE_GATEWAY_TOKEN
    [[ "${created_console_env}" == "1" ]] || log "console.env: the gateway token was brought in line with gateway.env."
  fi
  gateway_token=""
  # The admin credential's plaintext lives only in console.env; the gateway gets its sha256.
  printf '%s' "$(env_get "${console_env}" MINDSTONE_ADMIN_TOKEN)" | sha256_hex | env_set "${gateway_env}" MINDSTONE_ADMIN_TOKEN_SHA256
  # The Console reaches the gateway on the stack's network (compose.yml sets it too).
  env_set "${console_env}" MINDSTONE_GATEWAY_URL <<<"http://gateway:19789/v1"
  # Sign-up from the page stays off: the admin is created below.
  if [[ -z "$(env_get "${console_env}" ALLOW_REGISTRATION)" ]]; then
    env_set "${console_env}" ALLOW_REGISTRATION <<<"false"
  fi
  # Nobody deletes their own account, Admins included: an Admin removes accounts on the Users
  # page, with its guards and an audit entry (console #160).
  if [[ -z "$(env_get "${console_env}" ALLOW_ACCOUNT_DELETION)" ]]; then
    env_set "${console_env}" ALLOW_ACCOUNT_DELETION <<<"false"
  fi
  umask 022

  local secret_count
  # The signing key counts only in its own form (ed25519-priv:<base64 of 32 bytes>).
  secret_count="$(grep -cE '^((CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=.+|MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:[A-Za-z0-9+/]{43}=)$' "${console_env}" || true)"
  [[ "${secret_count}" == "8" ]] || fail "console.env should have 8 secrets set; it has ${secret_count}. A MINDSTONE_IDENTITY_SIGNING_KEY that isn't ed25519-priv:<base64 of 32 bytes> doesn't count: delete its line, and this run makes a new one."
  log "Secrets are in ${console_env}, ${gateway_env} and ${search_env} (mode 600)."

  # -------------------------------------------------------------------------
  # Build and start
  log "Building and starting the stack. The first build takes several minutes..."
  # The stack's images before the build (#394): every service the build builds, so a refusal, a failed build or an
  # interrupt puts them back (rollback_refused_build). Each service's own image: its image: in the resolved config
  # (compose.override.yml's included), else Compose's own name, <project>-<service>. Never a line of `config --images`
  # for it, which lists the service's dependencies too, in no set order; that list only cross-checks the name.
  # Read without resolving env_file (--no-env-resolution): the image names need none of console.env's secrets. A Compose
  # that can't do this falls back to Compose's own names, with the cross-check below.
  local service image_name image_id_before config_json listed
  config_json="$(dc config --format json --no-env-resolution 2>/dev/null)" || config_json=""
  ROLLBACK_IMAGES=""
  for service in gateway sandbox egress console; do
    image_name="$(service_image "${service}" <<<"${config_json}")"
    [[ -n "${image_name}" ]] || image_name="${COMPOSE_PROJECT_NAME}-${service}"
    listed="$(dc config --images "${service}" 2>/dev/null)" || listed=""
    if [[ -n "${listed}" ]] && ! grep -qxF "${image_name}" <<<"${listed}"; then
      warn "docker compose config --images doesn't list ${image_name} for the ${service} service: if this run stops before the stack starts, the ${service} image may not be put back."
    fi
    image_id_before="$(image_id "${image_name}")" || fail "The stack's images couldn't be read (docker image inspect ${image_name} failed with an error other than No such image): is the Docker daemon answering? Nothing was built; run this again once it is."
    ROLLBACK_IMAGES+="${image_name} ${image_id_before}"$'\n'
  done
  # Per-agent sandboxes (#396): the control image the guard's service builds (the manager runs it too) joins them.
  if agent_sandboxes_on; then
    image_name="$(service_image sandbox-guard <<<"${config_json}")"
    image_name="${image_name:-${COMPOSE_PROJECT_NAME}-sandbox-control}"
    if ! image_id_before="$(image_id "${image_name}")"; then
      fail "The stack's images couldn't be read (docker image inspect ${image_name}, the engine guard's and the sandbox manager's image, failed with an error other than No such image): is the Docker daemon answering? Nothing was built; run this again once it is."
    fi
    ROLLBACK_IMAGES+="${image_name} ${image_id_before}"$'\n'
    # G11's checker runs in the gateway image built from the stack's own files, whose name is BASE's: when it isn't the
    # one above (an override that renames the gateway, which G11 then refuses), it is put back too.
    config_json="$(DC_NO_OVERRIDE=1; dc config --format json --no-env-resolution </dev/null 2>/dev/null)" || config_json=""
    image_name="$(service_image gateway <<<"${config_json}")"
    image_name="${image_name:-${COMPOSE_PROJECT_NAME}-gateway}"
    if ! N="${image_name}" awk '$1 == ENVIRON["N"] { found = 1 } END { exit !found }' <<<"${ROLLBACK_IMAGES}"; then
      if ! image_id_before="$(image_id "${image_name}")"; then
        fail "The stack's images couldn't be read (docker image inspect ${image_name}, the gateway image built from the stack's own files, failed with an error other than No such image): is the Docker daemon answering? Nothing was built; run this again once it is."
      fi
      ROLLBACK_IMAGES+="${image_name} ${image_id_before}"$'\n'
    fi
  fi
  ROLLBACK_ARMED=1
  if agent_sandboxes_on; then
    # G11 (#396, G9K): compose.override.yml is untrusted input in per-agent mode, so nothing that reads it is built,
    # pulled or run before G11 passes. The gateway image G11's checker runs in is built from the stack's own files first
    # (BASE: every file but compose.override.yml); then the check; then the full build, which reuses that image (G9K
    # refuses any difference in the gateway's build).
    DC_NO_OVERRIDE=1 dc build gateway || fail "docker compose build of the gateway image from the stack's own files (without compose.override.yml, for G11's check) failed (see above). Run this again."
    agent_compose_check
  fi
  dc build || fail "docker compose build failed (see above). Run this again."
  if agent_sandboxes_on; then
    # The shared sandbox's image is the one every agent's sandbox runs, and its service is under the shared-sandbox
    # profile, which up and build leave out: it is built here (plan v1.2 2.12.1). The guard pins it when it starts.
    dc --profile shared-sandbox build sandbox || fail "docker compose build of the sandbox image (the one each agent's sandbox runs) failed (see above). Run this again."
  fi
  # The MindStone-Agent image just built (#394): whether it carries the gateway's verifier. Without it, and with
  # Users' agents on (or unreadable), refused here, before anything stops or starts.
  local gateway_built="" built=""
  built="$(dc run --rm --no-deps -T --entrypoint node gateway - <<<"${GATEWAY_VERIFIER_JS}")" || built=""
  if grep -qx "HAS_VERIFIER" <<<"${built}"; then gateway_built=yes
  elif grep -qx "NO_VERIFIER" <<<"${built}"; then gateway_built=no
  else gateway_built=unchecked
  fi
  # A check that couldn't run counts as no verifier (never as one): refused with Users' agents on, and no key otherwise.
  if [[ "${gateway_built}" == "unchecked" ]]; then
    [[ -n "${users_agents}" ]] || users_agents="$(users_agents_state)"
    case "${users_agents}" in
      off) ;;
      on) fail "The MindStone-Agent image just built couldn't be checked for signed identity (docker compose run gateway failed; see above), which Users' agents need. Run this again, or turn multiUser.enabled off first." ;;
      *) refuse_unreadable_flag "${users_agents}" "The MindStone-Agent image just built couldn't be checked for signed identity" "run this again once it can be checked" ;;
    esac
  elif [[ "${gateway_built}" != "yes" ]]; then
    [[ -n "${users_agents}" ]] || users_agents="$(users_agents_state)"
    case "${users_agents}" in
      off) ;;
      on) fail "The MindStone-Agent image just built predates signed identity, which Users' agents need: build a version that has it (check MINDSTONE_BUILD_CONTEXT in .env and compose.override.yml), or turn multiUser.enabled off first." ;;
      *) refuse_unreadable_flag "${users_agents}" "The MindStone-Agent image just built predates signed identity" "build a version that has it (MINDSTONE_BUILD_CONTEXT in .env, compose.override.yml)" ;;
    esac
  fi
  # The Console's public key for the gateway (#394), from the Console image just built: the key pair is set up only
  # when that Console signs (its image carries the signer's marker) and the gateway image just built verifies.
  # Otherwise gateway.env's MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS is left empty, and the gateway's entrypoint removes
  # any key it had. Only the public key leaves the Console's container.
  local identity_public_key="" identity_key_id="" identity_note="" derived=""
  if [[ "${gateway_built}" == "yes" ]]; then
    derived="$(dc run --rm --no-deps -T --entrypoint node console - <<<"${DERIVE_CONSOLE_KEY_JS}")" || fail "The Console's public key couldn't be read from its image (docker compose run console failed; see above). The stack wasn't restarted; run this again."
    identity_public_key="$(sed -n 's|^PUBLIC_KEY=\(ed25519:[A-Za-z0-9+/]\{43\}=\)$|\1|p' <<<"${derived}" | tail -n 1)"
    identity_key_id="$(sed -n 's|^KEY_ID=\([0-9a-f]\{16\}\)$|\1|p' <<<"${derived}" | tail -n 1)"
    if [[ -n "${identity_public_key}" && -n "${identity_key_id}" ]]; then
      log "Signed identity: the gateway verifies the Console's key (key id ${identity_key_id})."
    elif grep -qx "NO_SIGNER" <<<"${derived}"; then
      identity_public_key=""
      # The backstop: a Console image that can't sign, with Users' agents on, is refused before anything stops.
      refuse_console_lockout
      identity_note="The Console in this stack is older than signed identity; enforcement stays off until it is updated."
      warn "${identity_note}"
    else
      fail "The Console in this stack signs identity, but its key in ${console_env} couldn't be read (MINDSTONE_IDENTITY_SIGNING_KEY must be ed25519-priv:<base64 of 32 bytes>). The stack wasn't restarted; delete that line and run this again for a new key."
    fi
    derived=""
  else
    if [[ "${gateway_built}" == "unchecked" ]]; then
      warn "Signed identity: the MindStone-Agent image just built couldn't be checked for it, so no Console key is set up."
    else
      log "Signed identity: the MindStone-Agent image just built doesn't verify it, so no Console key is set up."
    fi
  fi
  # --users-agents (#555), in the gateway image just built, before the stack starts and while a refusal still puts
  # everything back: first the check, which writes nothing (core's plan with the key just set up, so no usable key is
  # refused with core's sentence; on an install that has started before, only a rerun that changes nothing goes ahead),
  # then what the change does, in core's sentences, then the change itself. Both are given the key just set up, before
  # gateway.env has it: gateway.env isn't one of the files the rollback puts back, so it is written only after them.
  if [[ -n "${users_agents_flag}" ]]; then
    # No key because the verifier check couldn't run: said so, not as a Console that can't sign.
    if [[ "${users_agents_flag}" == on && "${gateway_built}" == unchecked && -z "${identity_public_key}" ]]; then
      fail "--users-agents on: the MindStone-Agent image just built couldn't be checked for signed identity, so no Console key was set up. Run this again."
    fi
    users_agents_step check "${users_agents_flag}" "${identity_public_key}"
    if [[ -n "${USERS_AGENTS_UNCHANGED}" ]]; then
      log "Users' agents are already ${users_agents_flag} here (--users-agents), so nothing was changed."
    else
      users_agents_say "${users_agents_flag}"
      users_agents_step apply "${users_agents_flag}" "${identity_public_key}"
      log "Users' agents: ${users_agents_flag} (--users-agents; the same checks, migration and audit as the Console's switch)."
    fi
  fi
  printf '%s' "${identity_public_key}" | env_set "${gateway_env}" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS
  # gateway.env has the key that goes with the images just built: from here a stop puts back nothing.
  ROLLBACK_ARMED=""
  ROLLBACK_FILES_ARMED=""
  # Nothing is stopped or started before the checks above.
  if [[ -z "${profiles}" ]]; then
    # Back from --with-ollama: the in-stack Ollama stops; its models volume stays.
    dc --profile ollama rm --stop --force ollama >/dev/null 2>&1 || true
  fi
  # Per-agent sandboxes (#396), now that nothing is put back.
  local agent_install_id_now
  agent_install_id_now="$(env_get "${ENV_FILE}" MINDSTONE_INSTALL_ID)"
  if agent_sandboxes_on; then
    # Option (b): a changed approval, or one an earlier run changed and didn't finish removing for (its mark), takes the old
    # project sandbox away before the guard and the manager start again. The mark goes only once that is done.
    if [[ "$(env_get "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}")" == 1 || "$(agent_approval "${ENV_FILE}")" != "${agent_approval_before}" ]]; then
      agent_project_reset "${agent_install_id_now}"
      env_unset "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}"
    fi
    # The shared sandbox is under the inactive shared-sandbox profile now, which --remove-orphans doesn't take out: it
    # is stopped and removed by name (2.23).
    dc --profile shared-sandbox rm --stop --force sandbox >/dev/null 2>&1 ||
      fail "Per-agent sandboxes: the shared sandbox couldn't be stopped and removed (docker compose rm sandbox failed), so the stack wasn't started: it would keep running beside the agents' own sandboxes. Remove it with: cd \"${INSTALL_DIR}\" && docker compose --profile shared-sandbox rm --stop --force sandbox, then run this again."
  elif [[ -n "${agent_install_id_now}" ]]; then
    # Back to the shared sandbox (--no-agent-sandboxes, or a run after one that stopped part-way): this install's
    # sandboxes are removed first, the labeled sweep (ruling 10), before up takes out the guard and the manager. Every
    # sandbox is gone then, so an option (b) mark is too.
    agent_sandbox_sweep "${agent_install_id_now}"
    env_unset "${ENV_FILE}" "${AGENT_RESET_PENDING_KEY}"
  fi
  dc up -d --remove-orphans
  if agent_sandboxes_on; then
    # A rebuilt sandbox image changes neither the guard's nor the manager's own config, so up may leave them as they
    # were: both are made again, so the guard pins the image just built (IN7).
    dc up -d --no-deps --force-recreate sandbox-guard sandbox-manager || fail "The engine guard and the sandbox manager couldn't be started again with the images just built (docker compose up --force-recreate failed; see above). Run this again."
    # G5, now that the guard has made its socket's folder.
    agent_guard_socket_check
  fi

  wait_for() {
    # wait_for NAME URL SECONDS
    local waited=0
    until curl -fsS -o /dev/null --max-time 5 "$2" 2>/dev/null; do
      if (( waited >= $3 )); then
        dc ps >&2 || true
        fail "$1 did not answer at $2 within $3s. See: cd \"${INSTALL_DIR}\" && docker compose logs $1"
      fi
      sleep 3
      waited=$((waited + 3))
    done
    log "$1 is up."
  }
  wait_for gateway "http://127.0.0.1:${MINDSTONE_GATEWAY_PORT}/health" 180
  wait_for console "http://127.0.0.1:${CONSOLE_PORT}/" 300
  # The install has completed once: from here .env's MINDSTONE_AGENT_SANDBOXES, or its absence, carries the fresh
  # install's per-agent decision (2.24 C4).
  env_unset "${ENV_FILE}" "${AGENT_SANDBOXES_FRESH_KEY}"

  # Run by hand, this install is now the state of the stack, so the host updater's last finished run (a
  # refusal, a failure, an update) is about an earlier one (#461): it is cleared, and the Console's Updates
  # card shows no stale line. A run under way is left alone, and its history stays.
  # The pause after a refusal (updater/last-refused) is cleared too: the Admin can ask at once. While the
  # updater holds its lock, a run may be about to write its status: nothing is touched then.
  local update_status="${INSTALL_DIR}/data/update-status/status.json" update_state
  if [[ "${MINDSTONE_UPDATER_RUNNING:-}" != "1" && ! -e "${INSTALL_DIR}/updater/.lock" ]]; then
    rm -f "${INSTALL_DIR}/updater/last-refused" 2>/dev/null || true
  fi
  if [[ "${MINDSTONE_UPDATER_RUNNING:-}" != "1" && ! -e "${INSTALL_DIR}/updater/.lock" && -f "${update_status}" ]]; then
    update_state="$(sed -n 's/.*"state": *"\([a-z_]*\)".*/\1/p' "${update_status}" 2>/dev/null | head -n 1)" || update_state=""
    case "${update_state}" in
      running | rolling_back) ;;
      *) rm -f "${update_status}" 2>/dev/null || true ;;
    esac
  fi


  # The updater's job (#322), after the stack is up. An explicit --with-updater that launchd or systemd won't
  # load stops the run here, before the admin account and the summary: running it again once it can load, or
  # without the flag, finishes the install.
  # When the updater itself runs this installer, its job is left as it is: re-loading it would stop the
  # update. Only an explicit --with-updater on this run fails when launchd or systemd won't load it. Otherwise
  # an updater that was on is left as it was (a session without the user's GUI or systemd, such as SSH, su or
  # cron), and one that wasn't is unavailable, its files taken out and the gateway told.
  if [[ "${MINDSTONE_UPDATER_RUNNING:-}" == "1" && -z "${updater_flag}" ]]; then
    log "Run by the host updater: its job is left as it is."
  elif [[ -n "${updater_left}" ]]; then
    warn "The host updater couldn't be checked from here (${updater_skip}): it's left as it was."
  elif [[ "${updater_mode}" == "on" ]]; then
    if [[ -n "${updater_flag}" ]]; then
      if ! install_updater_agent soft; then
        # The choice stays recorded; what is in effect is put right first (#453 review 5): an updater that was on
        # is left as it was, one that wasn't is unavailable, its plist or units taken out and the gateway told. So a run
        # again without the flag never takes it for one that was on.
        if [[ "${previous_updater}" != "on" ]]; then
          remove_updater_agent >/dev/null 2>&1 || true
          env_set "${ENV_FILE}" MINDSTONE_UPDATER <<<"unavailable"
          dc up -d --no-deps gateway >/dev/null 2>&1 || true
        fi
        fail "--with-updater: launchd or systemd didn't load the host updater (see the warning above). The admin account isn't set up yet: run the installer again once it can load, or without --with-updater, to finish the install."
      fi
    elif ! install_updater_agent soft; then
      updater_upgraded=""
      if [[ "${previous_updater}" == "on" ]]; then
        updater_left=1
        if [[ -n "${UPDATER_BOOTED_OUT}" ]]; then
          updater_skip="launchd unloaded it to load the new one and couldn't load it again from this session; it loads again at $(id -un)'s next login"
        else
          updater_skip="launchd or systemd didn't load it from this session"
        fi
      else
        remove_updater_agent >/dev/null 2>&1 || true
        updater_mode="unavailable"
        updater_skip="launchd or systemd didn't load it (see the warning above)"
        env_set "${ENV_FILE}" MINDSTONE_UPDATER <<<"unavailable"
        # The gateway read "on" when the stack started: it's recreated with what is in effect.
        dc up -d --no-deps gateway >/dev/null 2>&1 || warn "The gateway couldn't be restarted to learn the updater isn't installed; the next run tells it."
      fi
    fi
  else
    remove_updater_agent
  fi

  # -------------------------------------------------------------------------
  # The Console's admin account
  local password_file="${INSTALL_DIR}/admin-password" admin_status="${admin_mode}" output existing_role="" other_accounts=0 role=""
  if [[ "${admin_mode}" == "done" ]]; then
    log "The admin account was set up by an earlier run: $(head -n 1 "${admin_marker}")."
  elif [[ "${admin_mode}" == "generated" || "${admin_mode}" == "asked" ]]; then
    existing_role="$(account_role "${admin_email}")"
    if [[ "${existing_role}" != "none" ]]; then
      # The account exists already: it keeps its own password and role. No
      # marker, so a later run with another --admin-email still creates one.
      admin_status="exists"
    else
      # The Console makes only its first account an admin: count them first.
      other_accounts="$(mongo_query "db.users.countDocuments({})")"
      # A username another account has gets a longer one.
      local tries=0
      while [[ "$(mongo_query "db.users.countDocuments({ username: '${admin_username}' })")" != "0" ]]; do
        tries=$((tries + 1))
        (( tries <= 5 )) || fail "Could not find a free username for ${admin_email}. The stack is running; re-run this command to try again."
        admin_username="$(fallback_username "$(username_for "${admin_email}")")"
      done
      if [[ "${admin_mode}" == "generated" ]]; then
        [[ -s "${password_file}" ]] || (umask 077; random_hex 18 >"${password_file}")
        chmod 600 "${password_file}"
        admin_password="$(head -n 1 "${password_file}")"
      fi
      if ! { output="$(printf '%s\n' "${admin_password}" | dc exec -T console npm run --silent create-user -- "${admin_email}" "${admin_name}" "${admin_username}" --email-verified=true 2>&1)" &&
        grep -q "User created successfully" <<<"${output}"; }; then
        # Only the tool's own error lines, which never contain the password.
        grep -iE "error" <<<"${output}" | head -n 5 >&2 || true
        fail "Could not create the admin account ${admin_email}. The stack is running; re-run this command to try again."
      fi
      if [[ "${other_accounts}" != "0" ]]; then
        # The Console created it as a regular user: the installer was asked for
        # the admin, so it sets the role in the database (no Console script does).
        mongo_query "db.users.updateOne({ email: '${admin_email}' }, { \$set: { role: 'ADMIN' } }).matchedCount" >/dev/null
        log "The Console already had ${other_accounts} account(s), so it made ${admin_email} a regular user; the installer set its role to ADMIN."
      fi
      role="$(account_role "${admin_email}")"
      if [[ "${role}" != "ADMIN" ]]; then
        fail "The account ${admin_email} was created, but its role is ${role}, not ADMIN. Make it an admin with: $(promote_command "${admin_email}")"
      fi
      printf '%s (username %s, role ADMIN)\n' "${admin_email}" "${admin_username}" >"${admin_marker}"
      log "Admin account created: ${admin_email} (username ${admin_username}, role ADMIN)"
    fi
  fi
  admin_password=""

  # -------------------------------------------------------------------------
  # Done
  cat <<MSG

MindStone is running.

  Open http://localhost:${CONSOLE_PORT}
MSG
  local note_index
  for (( note_index = 0; note_index < ${#PORT_NOTES[@]}; note_index++ )); do printf '  %s\n' "${PORT_NOTES[note_index]}"; done
  [[ -z "${project_line}" ]] || printf '  %s\n' "${project_line}"
  [[ -z "${agent_line}" ]] || printf '  %s\n' "${agent_line}"
  [[ -z "${identity_note}" ]] || printf '  %s\n' "${identity_note}"
  case "${admin_status}" in
    generated)
      cat <<MSG
  Sign in as ${admin_email}. The password is in ${password_file} (mode 600).
  Read it from there, then delete the file once you've stored it somewhere safe.
MSG
      ;;
    asked) printf '  Sign in as %s with the password you chose.\n' "${admin_email}" ;;
    exists)
      if [[ "${existing_role}" == "ADMIN" ]]; then
        cat <<MSG
  An admin account with the email ${admin_email} already exists in this Console,
  so no account was created and no password was set. Sign in with its own
  password. If you've lost it:
    cd "${INSTALL_DIR}" && docker compose exec console npm run reset-password
MSG
      else
        cat <<MSG
  An account with the email ${admin_email} already exists in this Console as a
  regular user (role ${existing_role}), so no account was created and no password
  was set. To make it an admin:
    $(promote_command "${admin_email}")
  Or re-run with another --admin-email: the installer then creates that account
  and makes it an admin.
MSG
      fi
      ;;
    done) ;;
    none)
      cat <<MSG
  No admin account yet (no terminal to ask in, and no --admin-email). Create one:
    curl -fsSL ${INSTALL_URL} | bash -s --${dir_flag} --admin-email you@example.com
MSG
      ;;
  esac
  if [[ "${profiles}" == *ollama* && "${ollama_url}" == "${STACK_OLLAMA_URL}" ]]; then
    cat <<MSG

  Ollama runs in the stack (service ollama), reached by the gateway as ${ollama_url}.
  Pull a chat model with: cd "${INSTALL_DIR}" && docker compose exec ollama ollama pull <model>
  Back to Ollama on this machine: run the install command again with --without-ollama.
MSG
  elif [[ "${profiles}" == *ollama* ]]; then
    cat <<MSG

  Ollama also runs in the stack (service ollama), but the gateway uses ${ollama_url}.
  To use the stack's Ollama, re-run with --with-ollama; to stop it, with --without-ollama.
MSG
  else
    printf '\n  Ollama is reached by the gateway as %s.\n' "${ollama_url}"
  fi
  if [[ -n "${previous_ollama_url}" && "${previous_ollama_url}" != "${ollama_url}" ]]; then
    cat <<MSG
  The Ollama address changed (it was ${previous_ollama_url}). If setup is already
  done, change the Ollama provider's address to ${ollama_url} in the Console
  (Settings, Your setup, model provider): chat keeps the address it was set up
  with, while memory follows the new one.
MSG
  fi
  cat <<MSG

  The Console shows a "Set up MindStone" banner until guided setup is done: it
  picks the model, the persona and memory.

Manage it (in ${INSTALL_DIR}; plain docker compose there reads .env, but a
COMPOSE_* or OLLAMA_BASE_URL exported in your shell overrides it, so unset those first):
  Status:     cd "${INSTALL_DIR}" && docker compose ps
  Logs:       cd "${INSTALL_DIR}" && docker compose logs -f gateway
  CLI:        cd "${INSTALL_DIR}" && docker compose exec gateway ./scripts/mindstone status
  Stop:       cd "${INSTALL_DIR}" && docker compose stop
  Start:      cd "${INSTALL_DIR}" && docker compose up -d
MSG
  # compose.override.yml: the shared sandbox reads it; per-agent sandboxes (#396) don't, and the installer refuses to
  # run while one exists, so per-agent mode never tells you to put changes there.
  if [[ "${agent_mode}" == per-agent ]]; then
    cat <<MSG
  Customise:  with per-agent sandboxes, compose.override.yml isn't used: the installer refuses
              to run while one exists. Change settings with the installer's options, or keep
              an override with the shared sandbox (--no-agent-sandboxes).
MSG
  else
    cat <<MSG
  Customise:  put your changes in ${INSTALL_DIR}/compose.override.yml (never overwritten)
MSG
  fi
  if [[ -n "${MINDSTONE_SOURCE}${CONSOLE_SOURCE}" ]]; then
    cat <<MSG
  Updates:    MindStone settings shows when a newer release is out, and how to install it
              here. The host updater doesn't update an install built from local checkouts.
MSG
  elif [[ -n "${updater_left}" && -n "${UPDATER_BOOTED_OUT}" ]]; then
    cat <<MSG
  Updates:    the host updater is on, but ${updater_skip}. To load it now, run the installer
              again from $(id -un)'s own login session.
MSG
  elif [[ -n "${updater_left}" ]]; then
    cat <<MSG
  Updates:    the host updater is left as it was: this run couldn't check it (${updater_skip}).
              To check it, run the installer again as its user, in a login session.
MSG
  elif [[ "${updater_mode}" == "on" ]]; then
    cat <<MSG
  Updates:    an Admin can update from the Console (MindStone settings > Updates). The host
              updater acts only when an Admin presses Update there. It backs up to
              ${INSTALL_DIR}/backups first and rolls back if the new version doesn't come up.
              Its log: ${INSTALL_DIR}/updater/updater.log
MSG
    [[ -z "${updater_upgraded}" ]] || cat <<MSG
              Upgrading turned on the host updater, which only acts when an Admin presses
              Update. To keep it off, run the installer with --without-updater.
MSG
    case "${UPDATER_LINGER}" in
      enabled) cat <<MSG
              Lingering is now on for $(id -un) (loginctl enable-linger), so the updater keeps
              running after you log out. To undo it: loginctl disable-linger $(id -un)
MSG
      ;;
      off | declined) cat <<MSG
              The updater runs only while $(id -un) is logged in, so Update from the Console
              works only then. To keep it running: sudo loginctl enable-linger $(id -un)
MSG
      ;;
    esac
  elif [[ -n "${updater_skip}" ]]; then
    cat <<MSG
  Updates:    the host updater isn't installed: ${updater_skip}. MindStone settings shows when a
              newer release is out and the command to install it. Run this again once that's
              fixed, and the updater is installed.
MSG
  else
    cat <<MSG
  Updates:    the host updater is off (--without-updater). MindStone settings shows when a newer
              release is out and the command to install it. To update from the Console, run
              this again with --with-updater.
MSG
  fi
  # The installed release's own installer, pinned (#453): never main's, which installs unreleased code.
  local msa_url_ref="${MINDSTONE_REF}" this_release=""
  [[ ! "${MINDSTONE_REF_NAME}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || msa_url_ref="${MINDSTONE_REF_NAME}"
  this_release="curl -fsSL ${RAW_MSA}/${msa_url_ref}/install-stack.sh | bash -s --${dir_flag} --ref ${MINDSTONE_REF_NAME} --console-ref ${CONSOLE_REF_NAME}"
  if [[ -n "${MINDSTONE_SOURCE}" && -n "${CONSOLE_SOURCE}" ]]; then
    cat <<MSG
  Update:     git pull in your checkout(s), then run install-stack.sh again${dir_flag}
              (it builds from the same checkouts; secrets and data are kept;
              --from-github goes back to GitHub)
MSG
  elif [[ -n "${MINDSTONE_SOURCE}" ]]; then
    cat <<MSG
  Update:     git pull in your checkout, then run install-stack.sh again${dir_flag}
              with --console-ref <the Console's release tag> (the Console is cloned at
              its ref; secrets and data are kept; --from-github goes back to GitHub)
MSG
  elif [[ -n "${CONSOLE_SOURCE}" ]]; then
    cat <<MSG
  Update:     git pull in your Console checkout, then
              curl -fsSL ${RAW_MSA}/<the release tag>/install-stack.sh | bash -s --${dir_flag} --ref <the release tag>
              (MindStone-Agent comes from GitHub at its ref; secrets and data are kept)
MSG
  elif [[ "${MINDSTONE_REF_NAME}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ || "${MINDSTONE_REF_NAME}" =~ ^[0-9a-f]{40}$ ]]; then
    # A release, or the commit the host updater installed (it installs by commit).
    cat <<MSG
  Update:     a newer release: the Update button, or its command in MindStone settings >
              Updates. This install's installer again (secrets and data are kept):
              ${this_release}
MSG
  else
    cat <<MSG
  Update:     this install follows ${MINDSTONE_REF_NAME}, not a release. To install a release
              (secrets and data are kept; MindStone settings > Updates names the newest):
              curl -fsSL ${RAW_MSA}/v<version>/install-stack.sh | bash -s --${dir_flag} --ref v<version> --console-ref v<Console version>
MSG
  fi
  if [[ -n "${MINDSTONE_SOURCE}" ]]; then
    cat <<MSG
  Uninstall:  ./install-stack.sh${dir_flag} --uninstall   (from your checkout)
              (stops the stack; data is kept, and it says how to delete it)
MSG
  else
    cat <<MSG
  Uninstall:  curl -fsSL ${RAW_MSA}/${msa_url_ref}/install-stack.sh | bash -s --${dir_flag} --uninstall
              (stops the stack; data is kept, and it says how to delete it)
MSG
  fi
}

main "$@"
