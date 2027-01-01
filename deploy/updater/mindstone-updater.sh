#!/usr/bin/env bash
# MindStone host updater (#322 part C).
#
# Installed by `install-stack.sh --with-updater` into <dir>/updater/ and run every minute by
# launchd (macOS) or a systemd user timer (Linux), as the user who owns the install. Each run:
#   1. writes a heartbeat the gateway shows (data/update-status/updater.json);
#   2. takes the lock (one update at a time) and looks for an admin's request in the gateway's
#      data volume (docker compose cp), removing it at once so it is never run twice;
#   3. checks the request: exactly {version, requestedBy, at}, a release version;
#   4. refuses within the cooldown after any attempt;
#   5. resolves the version against the releases API of the repository in ITS OWN config (never
#      the request's): a published, non-draft release, its commit SHA, and the Console release its
#      notes name and that release's commit SHA;
#   6. backs up the install's config and secrets and the gateway's data volumes;
#   7. runs that release's install-stack.sh with both SHAs, then health-checks the gateway and the
#      Console; on a failure it runs the previous installer with the previous refs and checks again.
# It writes data/update-status/status.json (the gateway mounts that folder read-only) and appends
# each outcome to data/update-status/history.jsonl.
#
# Usage: mindstone-updater.sh --dir <install dir>
set -euo pipefail
umask 022

UPDATER_VERSION=1
REQUEST_IN_CONTAINER=/home/node/.mindstone-agent/data/admin/update-request.json

die() { printf '[updater] %s\n' "$*" >&2; exit 1; }
log() { printf '[updater] %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) DIR="${2:-}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done
[[ -n "${DIR}" && -d "${DIR}" && -f "${DIR}/.mindstone-stack" ]] || die "--dir must be a stack install folder"
DIR="$(cd -P "${DIR}" && pwd)"
UPD="${DIR}/updater"
STATUS_DIR="${DIR}/data/update-status"
command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v docker >/dev/null 2>&1 || die "docker is required"
command -v curl >/dev/null 2>&1 || die "curl is required"
mkdir -p "${UPD}" "${STATUS_DIR}"
chmod 755 "${STATUS_DIR}"

# --- Settings: the updater's own file, read as KEY=VALUE (never sourced).
conf() { # conf KEY DEFAULT
  local value=""
  if [[ -f "${UPD}/updater.conf" ]]; then
    value="$(sed -n "s/^$1=//p" "${UPD}/updater.conf" | tail -n 1)"
  fi
  printf '%s' "${value:-$2}"
}
envval() { # envval KEY (from the install's .env)
  sed -n "s/^$1=//p" "${DIR}/.env" 2>/dev/null | tail -n 1
}
# The repositories are fixed: install-stack.sh builds from these two (a fork is installed from its
# own checkout with --source, which this updater doesn't update). Never taken from a request.
REPO=MindStone-Agent/MindStone-Agent
CONSOLE_REPO=MindStone-Agent/mindstone-console
COOLDOWN_MINUTES="$(conf COOLDOWN_MINUTES 30)"
REFUSED_PAUSE_MINUTES="$(conf REFUSED_PAUSE_MINUTES 5)"
# How many backups are kept (#453): the newest, the one this run takes included.
BACKUP_KEEP="$(conf BACKUP_KEEP 5)"
HEALTH_TIMEOUT_SECONDS="$(conf HEALTH_TIMEOUT_SECONDS 600)"
API_BASE="$(conf API_BASE https://api.github.com)"
RAW_BASE="$(conf RAW_BASE https://raw.githubusercontent.com)"
# A test setting: makes every health check fail, to prove the rollback.
FORCE_HEALTH_FAIL="$(conf FORCE_HEALTH_FAIL 0)"
[[ "${COOLDOWN_MINUTES}" =~ ^[0-9]{1,5}$ && "${HEALTH_TIMEOUT_SECONDS}" =~ ^[0-9]{1,5}$ && "${REFUSED_PAUSE_MINUTES}" =~ ^[0-9]{1,5}$ && "${BACKUP_KEEP}" =~ ^[1-9][0-9]{0,2}$ ]] || die "COOLDOWN_MINUTES, HEALTH_TIMEOUT_SECONDS, REFUSED_PAUSE_MINUTES and BACKUP_KEEP must be whole numbers (BACKUP_KEEP at least 1)"
# At most an hour per health wait. The lock is also touched between stages, so a run that is still
# working never looks stale (six hours untouched).
(( HEALTH_TIMEOUT_SECONDS <= 3600 )) || HEALTH_TIMEOUT_SECONDS=3600
[[ "${API_BASE}" =~ ^https?://[^[:space:]]+$ && "${RAW_BASE}" =~ ^https?://[^[:space:]]+$ ]] || die "API_BASE and RAW_BASE must be http(s) URLs"

PROJECT="$(envval COMPOSE_PROJECT_NAME)"
PROJECT="${PROJECT:-mindstone-stack}"
[[ "${PROJECT}" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "not a compose project name: ${PROJECT}"
GATEWAY_PORT="$(envval MINDSTONE_GATEWAY_PORT)"; GATEWAY_PORT="${GATEWAY_PORT:-19789}"
CONSOLE_PORT="$(envval CONSOLE_PORT)"; CONSOLE_PORT="${CONSOLE_PORT:-3080}"
# compose.yml alone, whatever COMPOSE_FILE in .env lists: this updater only copies from, runs in and reads the image of
# the running gateway and mongodb containers, which Compose finds by the project's and the service's labels. With
# per-agent sandboxes (#396) the stack's other files (compose.agent-sandboxes.yml among them) are the installer's, which
# this updater runs (step 7), G11's compose check included.
dc() { docker compose -p "${PROJECT}" --project-directory "${DIR}" -f "${DIR}/compose.yml" "$@"; }

# --- JSON helpers (python3, no shell interpolation into JSON).
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
json_write() { # json_write FILE KEY=VALUE... (atomic; values are strings; KEY:=JSON for a raw value)
  local file="$1"; shift
  python3 - "${file}" "$@" <<'PY'
import json, os, sys, tempfile
path, pairs = sys.argv[1], sys.argv[2:]
data = {}
for pair in pairs:
    key, _, value = pair.partition("=")
    if key.endswith(":"):
        data[key[:-1]] = json.loads(value)
    elif value != "":
        data[key] = value
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp.")
with os.fdopen(fd, "w") as f:
    json.dump(data, f)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, path)
PY
}
json_append() { # json_append FILE KEY=VALUE...
  local file="$1"; shift
  python3 - "${file}" "$@" <<'PY'
import json, sys
path, pairs = sys.argv[1], sys.argv[2:]
data = {k: v for k, _, v in (p.partition("=") for p in pairs) if v != ""}
with open(path, "a") as f:
    f.write(json.dumps(data) + "\n")
PY
  chmod 644 "${file}"
}
json_get() { # json_get FILE EXPR  (python expression on `d`; prints "" when missing)
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = eval(sys.argv[2], {"__builtins__": {}}, {"d": d})
    print("" if v is None else v)
except Exception:
    print("")
PY
}

STATUS_FILE="${STATUS_DIR}/status.json"
HISTORY_FILE="${STATUS_DIR}/history.jsonl"
status() { json_write "${STATUS_FILE}" "$@"; }
record() { json_append "${HISTORY_FILE}" "at=$(now)" "$@"; }

# --- 1. Heartbeat, every run. On Linux it says whether this user lingers (#453): without lingering, a systemd
# user timer runs only while the user is logged in, and the Updates card says so. macOS has no such field.
beat() {
  local heartbeat=("lastSeen=$(now)" "updaterVersion=${UPDATER_VERSION}" "repo=${REPO}")
  if [[ "$(uname -s)" == "Linux" ]]; then
    if [[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" == "yes" ]]; then heartbeat+=("linger:=true"); else heartbeat+=("linger:=false"); fi
  fi
  json_write "${STATUS_DIR}/updater.json" "${heartbeat[@]}"
}
beat

# --- 2. One run at a time. The lock names its run (process id) and the boot it ran in (#453 review 5), so a run
# that died (a reboot, a kill) is taken over by the next run at once and marked failed below, instead of
# holding the Updates card at "Updating" for hours.
LOCK="${UPD}/.lock"
# This boot's id: fixed for the whole boot (macOS kern.bootsessionuuid, not kern.boottime, which is worked out
# from the clock and can move). Empty when it can't be read: then only the process id is judged.
boot_id() {
  if [[ -r /proc/sys/kernel/random/boot_id ]]; then
    cat /proc/sys/kernel/random/boot_id
  else
    sysctl -n kern.bootsessionuuid 2>/dev/null || true
  fi
}
BOOT_ID="$(boot_id)"
# True when the lock's run is gone: it was taken in an earlier boot, or no process has its id now (the shell's
# own kill -0, so nothing can fail to tell; an id the system has since given to another process of this user
# counts as alive, and the six-hour rule below covers it). A lock that names no run (an older updater's, or one
# this instant between taking it and naming itself) is never judged here.
lock_owner_gone() {
  local pid boot
  [[ -f "${LOCK}/owner" ]] || return 1
  pid="$(sed -n 's/^pid=//p' "${LOCK}/owner" | head -n 1)"
  boot="$(sed -n 's/^boot=//p' "${LOCK}/owner" | head -n 1)"
  [[ "${pid}" =~ ^[0-9]+$ ]] || return 1
  if [[ -n "${boot}" && -n "${BOOT_ID}" && "${boot}" != "${BOOT_ID}" ]]; then return 0; fi
  kill -0 "${pid}" 2>/dev/null && return 1
  return 0
}
if ! mkdir "${LOCK}" 2>/dev/null; then
  if lock_owner_gone; then
    rm -rf "${LOCK}" && mkdir "${LOCK}" || exit 0
    log "took over the lock of a run that is gone"
  # Any lock older than six hours (one that names no run, or a run that hung) is taken over, as before.
  elif [[ -n "$(find "${LOCK}" -maxdepth 0 -mmin +360 2>/dev/null)" ]]; then
    rm -rf "${LOCK}" && mkdir "${LOCK}" || exit 0
    log "took over a stale lock"
  else
    exit 0
  fi
fi
printf 'pid=%s\nboot=%s\n' "$$" "${BOOT_ID}" > "${LOCK}/owner"
HEARTBEAT_PID=""
trap 'rm -rf "${LOCK}"; [[ -z "${HEARTBEAT_PID}" ]] || kill "${HEARTBEAT_PID}" 2>/dev/null || true' EXIT

# A status still busy while this run holds the lock is from a run that died (a reboot, a kill):
# it is marked failed, so the Console can ask again.
if [[ -f "${STATUS_FILE}" ]]; then
  case "$(json_get "${STATUS_FILE}" 'd.get("state")')" in
    running|rolling_back)
      python3 - "${STATUS_FILE}" "$(now)" <<'PY'
import json, os, sys, tempfile
path, at = sys.argv[1], sys.argv[2]
d = json.load(open(path))
d.update(state="failed", finishedAt=at, error="the update was interrupted (the updater stopped before it finished)")
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp.")
with os.fdopen(fd, "w") as f:
    json.dump(d, f); f.write("\n")
os.chmod(tmp, 0o644); os.replace(tmp, path)
PY
      record "outcome=interrupted" "version=$(json_get "${STATUS_FILE}" 'd.get("version")')"
      log "marked an interrupted update as failed"
      ;;
  esac
fi

REQ="${UPD}/request.json"
rm -rf "${REQ}"
dc cp "gateway:${REQUEST_IN_CONTAINER}" "${REQ}" >/dev/null 2>&1 || exit 0
# Only a plain file is a request: a symlink or a folder copied out of the container is not read.
REQ_OK=1
[[ -f "${REQ}" && ! -L "${REQ}" ]] || REQ_OK=0
# Taken: removed from the gateway at once, so a crash below can't run it again.
dc exec -T gateway rm -f "${REQUEST_IN_CONTAINER}" >/dev/null 2>&1 || log "could not remove the request from the gateway"
log "picked up an update request"
if [[ "${REQ_OK}" != "1" ]]; then
  rm -rf "${REQ}"
  status "state=rejected" "finishedAt=$(now)" "error=the update request was not a plain file"
  record "outcome=rejected" "error=not a plain file"
  log "rejected a request that was not a plain file"
  exit 0
fi

# --- 3. The request: exactly {version, requestedBy, at}.
parsed="$(python3 - "${REQ}" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1]) as f:
        raw = f.read(4097)
    if len(raw) > 4096:
        raise ValueError
    d = json.loads(raw)
    ok = (isinstance(d, dict) and set(d) == {"version", "requestedBy", "at"}
          and all(isinstance(d[k], str) for k in d)
          and re.fullmatch(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?", d["version"])
          and len(d["version"]) <= 40
          and re.fullmatch(r"[A-Za-z0-9_.@:-]{1,100}", d["requestedBy"])
          and len(d["at"]) <= 40)
    print(f'{d["version"]} {d["requestedBy"]}' if ok else "")
except Exception:
    print("")
PY
)" || parsed=""
VERSION=""; REQUESTED_BY=""
if [[ "${parsed}" == *" "* ]]; then VERSION="${parsed%% *}"; REQUESTED_BY="${parsed#* }"; fi
rm -rf "${REQ}"
if [[ -z "${VERSION:-}" || -z "${REQUESTED_BY:-}" ]]; then
  status "state=rejected" "finishedAt=$(now)" "error=the update request was not in the expected form"
  record "outcome=rejected" "error=malformed request"
  log "rejected a malformed request"
  exit 0
fi

# The run is under way from here, before any check that can take time (the cooldown file, the backup
# folder, and above all the network calls of 4b and 5): the request has just been taken out of the
# gateway, so without this status the gateway would see nothing pending and the previous run's status,
# and accept a second request. Every refusal or failure below writes its own terminal state over it.
STARTED="$(now)"
status "state=running" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "startedAt=${STARTED}"

# An install built from local checkouts (--source, --console-source) is updated from those, not by
# this updater: installing a release there would build the checkout and report the release.
# (The installer's own Console clone, <dir>/console-src, is not a checkout of yours: that is how
# every standard install builds the Console.)
console_context="$(envval CONSOLE_BUILD_CONTEXT)"
# The installer's own test, as written (install-stack.sh, CONSOLE_SOURCE): the exact string
# <INSTALL_DIR>/console-src, unresolved. The installer is given --dir "${DIR}", so its INSTALL_DIR is
# this DIR. Any other spelling (a trailing slash, "..", a symlinked path) is a source build to the
# installer, so it is one here too.
[[ "${console_context}" != "${DIR}/console-src" ]] || console_context=""
if [[ -n "$(envval MINDSTONE_BUILD_CONTEXT)" || -n "${console_context}" ]]; then
  status "state=failed" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "finishedAt=$(now)" "error=this install builds from local checkouts (--source or --console-source); update it with install-stack.sh"
  record "outcome=failed" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "error=source install"
  log "refused ${VERSION}: the install builds from local checkouts"
  exit 0
fi

# --- 4. Cooldown after an attempt that reached the backup (#461): a refusal or a failure before it
# changed nothing, so it doesn't count, and the Admin can ask again at once.
LAST="${UPD}/last-attempt"
if [[ -f "${LAST}" ]]; then
  last="$(cat "${LAST}" 2>/dev/null || echo 0)"
  if [[ "${last}" =~ ^[0-9]+$ ]] && (( $(date +%s) - last < COOLDOWN_MINUTES * 60 )); then
    status "state=refused" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "finishedAt=$(now)" "error=an update was attempted less than ${COOLDOWN_MINUTES} minutes ago; ask again later"
    record "outcome=refused" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "error=cooldown"
    log "refused ${VERSION}: cooldown"
    exit 0
  fi
fi
# A short pause after a refusal or an early failure (#461 review): those start no cooldown, but each run
# asks GitHub's API (60 requests an hour for this machine, shared with the gateway's update check) and
# leaves a log, so a request repeated every minute is held to one run per REFUSED_PAUSE_MINUTES. The
# pause's own refusal asks nothing and leaves no log.
REFUSED="${UPD}/last-refused"
if [[ -f "${REFUSED}" ]]; then
  last="$(cat "${REFUSED}" 2>/dev/null || echo 0)"
  if [[ "${last}" =~ ^[0-9]+$ ]] && (( $(date +%s) - last < REFUSED_PAUSE_MINUTES * 60 )); then
    status "state=refused" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "finishedAt=$(now)" "error=a request was refused less than ${REFUSED_PAUSE_MINUTES} minutes ago; ask again in a few minutes"
    record "outcome=refused" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "error=pause after a refusal"
    log "refused ${VERSION}: pause after a refusal"
    exit 0
  fi
fi

TS="$(date -u +%Y%m%dT%H%M%SZ)"
BK="${DIR}/backups/${TS}"
mkdir -p "${BK}"
chmod 700 "${DIR}/backups" "${BK}"
LOGFILE="${BK}/update.log"
exec 3>>"${LOGFILE}"
fail_early() { # fail_early ERROR: nothing was changed
  [[ -n "${STARTED_BACKUP:-}" ]] || date +%s > "${REFUSED}"
  status "state=failed" "version=${VERSION}" "fromVersion=${INSTALLED_VERSION:-}" "requestedBy=${REQUESTED_BY}" "finishedAt=$(now)" "log=${LOGFILE}" "error=$1"
  record "outcome=failed" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "error=$1"
  log "failed ${VERSION}: $1"
  exit 0
}

# --- 4b. Only a newer version: never a downgrade, never the same version again.
# The gateway's own check ("the newest release") is the less trusted side of this design: a gateway
# that is compromised, or anyone who can write the request, must not be able to roll the stack back to
# an older published release. So the installed version is read here from the host's own state: the
# commit .env pins (MINDSTONE_REF), whose root package.json, in this updater's own repository, says
# which version that code is (the gateway reports the same field). A version that can't be read this
# way is refused, never guessed. The rollback below is this updater's own step, not a request, and is
# never checked here.
refuse() { # refuse ERROR: nothing was changed
  date +%s > "${REFUSED}"
  status "state=refused" "version=${VERSION}" "fromVersion=${INSTALLED_VERSION:-}" "requestedBy=${REQUESTED_BY}" "finishedAt=$(now)" "log=${LOGFILE}" "error=$1"
  record "outcome=refused" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "error=$1"
  log "refused ${VERSION}: $1"
  exit 0
}
api() { curl -fsS --max-time 30 -H 'Accept: application/vnd.github+json' -H "User-Agent: MindStone-updater/${UPDATER_VERSION}" "${API_BASE%/}$1"; }
sha_of() { # sha_of REPO TAG
  local out="${BK}/commit-$(printf '%s' "$1$2" | tr -c 'A-Za-z0-9' '_').json"
  api "/repos/$1/commits/$2" > "${out}" 2>&3 || return 1
  local sha; sha="$(json_get "${out}" 'd.get("sha")')"
  [[ "${sha}" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s' "${sha}"
}
INSTALLED_REF="$(envval MINDSTONE_REF)"
# An install made with the documented command pins a release tag (--ref v0.3.4-beta), not a commit
# (#461). The tag is resolved to its commit here, from this updater's own repository, never from the
# request, and the check below reads the version at that commit as for any other install.
if [[ "${INSTALLED_REF}" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]]; then
  installed_tag="${INSTALLED_REF}"
  INSTALLED_REF="$(sha_of "${REPO}" "${installed_tag}")" \
    || refuse "this install's release, ${installed_tag}, couldn't be looked up on GitHub, so its version can't be told; try again later"
  log "the installed release ${installed_tag} is ${INSTALLED_REF}"
fi
[[ "${INSTALLED_REF}" =~ ^[0-9a-f]{40}$ ]] \
  || refuse "this install follows ${INSTALLED_REF:-no release} rather than a release, so its version can't be told and it can't update itself; run the install command once with a release (--ref v<version>) to enable updates"
installed_pkg="${BK}/installed-package.json"
curl -fsS --max-time 30 "${RAW_BASE%/}/${REPO}/${INSTALLED_REF}/package.json" -o "${installed_pkg}" 2>&3 \
  || refuse "this install's version can't be told (no package.json at ${INSTALLED_REF}); run the install command once with a release (--ref v<version>) to enable updates"
# json_get evaluates without builtins; anything but a version string fails the semver match below.
INSTALLED_VERSION="$(json_get "${installed_pkg}" 'd.get("version")')"
order="$(python3 - "${VERSION}" "${INSTALLED_VERSION}" <<'PY'
import re, sys
SEMVER = re.compile(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*))?")
def key(v):
    m = SEMVER.fullmatch(v)
    if not m:
        return None
    core = tuple(int(x) for x in m.groups()[:3])
    pre = m.group(4)
    # Semantic Versioning 2.0.0 section 11: a release ranks above its pre-releases; pre-release
    # identifiers compare one by one, numbers numerically and below text; a longer set ranks higher
    # when the shorter is its prefix.
    if pre is None:
        return (core, 1, ())
    ids = tuple((0, int(i), "") if i.isdigit() else (1, 0, i) for i in pre.split("."))
    return (core, 0, ids)
want, have = key(sys.argv[1]), key(sys.argv[2])
if want is None or have is None:
    print("unknown")
else:
    print("newer" if want > have else "same" if want == have else "older")
PY
)" || order="unknown"
case "${order}" in
  newer) log "v${VERSION} is newer than the installed v${INSTALLED_VERSION} (${INSTALLED_REF})" ;;
  same) refuse "v${VERSION} is not newer than the installed v${INSTALLED_VERSION}" ;;
  older) refuse "v${VERSION} is not newer than the installed v${INSTALLED_VERSION}: a downgrade is never installed by request" ;;
  *) refuse "this install's version can't be told (package.json at ${INSTALLED_REF} holds no semantic version); run the install command once with a release (--ref v<version>) to enable updates" ;;
esac

# --- 5. Resolve the release by commit, from this updater's own repositories.
release_json="${BK}/release.json"
api "/repos/${REPO}/releases/tags/v${VERSION}" > "${release_json}" 2>&3 || fail_early "v${VERSION} is not a published release of ${REPO}"
[[ "$(json_get "${release_json}" 'd.get("draft") is False and d.get("tag_name") == "v'"${VERSION}"'"')" == "True" ]] || fail_early "v${VERSION} is not a published release of ${REPO}"
CONSOLE_VERSION="$(python3 - "${release_json}" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
m = re.search(r"MindStone Console\W{0,4}v?((0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?)", d.get("body") or "")
print(m.group(1) if m else "")
PY
)"
[[ -n "${CONSOLE_VERSION}" ]] || fail_early "the v${VERSION} release notes name no MindStone Console version"
TARGET_SHA="$(sha_of "${REPO}" "v${VERSION}")" || fail_early "v${VERSION} could not be resolved to a commit"
console_release="${BK}/console-release.json"
api "/repos/${CONSOLE_REPO}/releases/tags/v${CONSOLE_VERSION}" > "${console_release}" 2>&3 || fail_early "Console v${CONSOLE_VERSION} is not a published release of ${CONSOLE_REPO}"
[[ "$(json_get "${console_release}" 'd.get("draft") is False')" == "True" ]] || fail_early "Console v${CONSOLE_VERSION} is not a published release"
TARGET_CONSOLE_SHA="$(sha_of "${CONSOLE_REPO}" "v${CONSOLE_VERSION}")" || fail_early "Console v${CONSOLE_VERSION} could not be resolved to a commit"

# The refs installed now, to roll back to.
FROM_REF="${INSTALLED_REF}"
FROM_CONSOLE_REF="$(envval CONSOLE_COMMIT)"; FROM_CONSOLE_REF="${FROM_CONSOLE_REF:-$(envval CONSOLE_REF)}"
[[ -n "${FROM_REF}" && -n "${FROM_CONSOLE_REF}" ]] || fail_early "the install's current refs are not in .env"

running() { # running STATE [ERROR]
  status "state=$1" "version=${VERSION}" "fromVersion=${INSTALLED_VERSION:-}" "requestedBy=${REQUESTED_BY}" "startedAt=${STARTED}" \
    "fromRef=${FROM_REF}" "toRef=${TARGET_SHA}" "fromConsoleRef=${FROM_CONSOLE_REF}" "toConsoleRef=${TARGET_CONSOLE_SHA}" \
    "backup=${BK}" "log=${LOGFILE}" "error=${2:-}" ${3:+"finishedAt=$3"}
}
running running
log "updating to v${VERSION} (${TARGET_SHA}), Console v${CONSOLE_VERSION} (${TARGET_CONSOLE_SHA}); backup ${BK}"

# --- 6. Backup: config and secrets, then the gateway's data volumes. From here the run counts as an
# attempt for the cooldown.
date +%s > "${LAST}"
STARTED_BACKUP=1
# A run can take longer than the gateway waits for a heartbeat (a rebuild, then up to HEALTH_TIMEOUT_SECONDS):
# it keeps beating once a minute until it ends (#453), so the Updates card never takes it for silent.
# It stops on its own if this run is killed outright, so a dead run never looks alive.
( while sleep 60 && kill -0 "$$" 2>/dev/null; do beat; done ) >/dev/null 2>&1 &
HEARTBEAT_PID=$!
touch "${LOCK}" 2>/dev/null || true
mkdir -p "${BK}/files"
# A backup that couldn't be finished is taken out again, leaving only the run's log (#453): it must never
# count as one of the kept backups and push a complete one out.
drop_partial_backup() { rm -rf -- "${BK}/files" "${BK}/mongodb.archive.gz"; rm -f -- "${BK}"/*.tgz; }
# The project folder's files (#613) and per-agent sandboxes' overlay (#396) too: a rollback re-runs the installer, which
# writes them again from .env.
for f in .env gateway.env console.env search.env compose.yml compose.override.yml compose.project.yml compose.project-caseless.yml compose.agent-sandboxes.yml librechat.yaml updater/updater.conf; do
  [[ -f "${DIR}/${f}" ]] && cp -p "${DIR}/${f}" "${BK}/files/$(printf '%s' "${f}" | tr '/' '_')"
done
chmod -R go-rwx "${BK}/files"
gateway_image="$(dc images -q gateway 2>/dev/null | head -n 1)"
for vol in gateway-runtime pi-agent; do
  if [[ -n "${gateway_image}" ]] && docker volume inspect "${PROJECT}_${vol}" >/dev/null 2>&1; then
    docker run --rm --network none --entrypoint tar -v "${PROJECT}_${vol}:/v:ro" "${gateway_image}" czf - -C /v . > "${BK}/${vol}.tgz" 2>&3 \
      || { drop_partial_backup; fail_early "the ${vol} volume could not be backed up"; }
  fi
done
chmod 600 "${BK}"/*.tgz 2>/dev/null || true
# The Console's database (#453): a dump from inside its container, before anything changes. An update never
# runs without one: no mongodump there, a dump that fails or comes out empty stops it.
dc exec -T mongodb sh -c 'command -v mongodump' >/dev/null 2>&3 \
  || { drop_partial_backup; fail_early "the Console's database couldn't be backed up: mongodump isn't in its container (or the database isn't running); nothing was changed"; }
dc exec -T mongodb mongodump --archive --gzip --quiet > "${BK}/mongodb.archive.gz" 2>&3 \
  || { drop_partial_backup; fail_early "the Console's database couldn't be backed up (mongodump failed); nothing was changed"; }
[[ -s "${BK}/mongodb.archive.gz" ]] || { drop_partial_backup; fail_early "the Console's database backup came out empty; nothing was changed"; }
chmod 600 "${BK}/mongodb.archive.gz"
# Only the newest BACKUP_KEEP backups are kept, this one included. A folder from a run that stopped before
# the backup holds only its log; those go after 7 days.
prune_backups() {
  local all=() kept=0 dir
  while IFS= read -r dir; do all+=("${dir}"); done < <(ls -1d "${DIR}/backups"/*/ 2>/dev/null | sort -r)
  for dir in "${all[@]+"${all[@]}"}"; do
    dir="${dir%/}"
    [[ "${dir}" != "${BK}" ]] || { kept=$((kept + 1)); continue; }
    if [[ -d "${dir}/files" ]]; then
      kept=$((kept + 1))
      (( kept <= BACKUP_KEEP )) || rm -rf -- "${dir}"
    elif [[ -n "$(find "${dir}" -maxdepth 0 -mtime +7 2>/dev/null)" ]]; then
      rm -rf -- "${dir}"
    fi
  done
}
prune_backups

# --- 7. Install by commit, health-check, roll back on failure.
fetch_installer() { # fetch_installer REF OUT
  curl -fsS --max-time 60 "${RAW_BASE%/}/${REPO}/$1/install-stack.sh" -o "$2" 2>&3 && [[ -s "$2" ]]
}
fetch_installer "${TARGET_SHA}" "${BK}/install-stack.sh" || fail_early "the v${VERSION} installer could not be downloaded"
fetch_installer "${FROM_REF}" "${BK}/install-stack.previous.sh" || fail_early "the current version's installer could not be downloaded, so a rollback would not be possible; nothing was changed"

healthy() {
  touch "${LOCK}" 2>/dev/null || true
  [[ "${FORCE_HEALTH_FAIL}" == "1" ]] && { echo "health check forced to fail (FORCE_HEALTH_FAIL=1)" >&3; return 1; }
  local deadline=$(( $(date +%s) + HEALTH_TIMEOUT_SECONDS ))
  while (( $(date +%s) < deadline )); do
    if curl -fsS --max-time 10 "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 \
      && [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${CONSOLE_PORT}/login")" == "200" ]]; then
      return 0
    fi
    sleep 10
  done
  return 1
}
install_refs() { # install_refs INSTALLER REF CONSOLE_REF
  touch "${LOCK}" 2>/dev/null || true
  echo "== $(now) install-stack.sh --ref $2 --console-ref $3" >&3
  # MINDSTONE_UPDATER_RUNNING: the installer leaves the updater's own launchd/systemd job alone
  # (re-loading it would stop this run, which is that job).
  MINDSTONE_UPDATER_RUNNING=1 bash "$1" --dir "${DIR}" --ref "$2" --console-ref "$3" >&3 2>&3
}

if install_refs "${BK}/install-stack.sh" "${TARGET_SHA}" "${TARGET_CONSOLE_SHA}" && healthy; then
  running succeeded "" "$(now)"
  record "outcome=succeeded" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "toRef=${TARGET_SHA}" "toConsoleRef=${TARGET_CONSOLE_SHA}" "fromRef=${FROM_REF}" "backup=${BK}"
  log "updated to v${VERSION}"
  exit 0
fi

reason="the update to v${VERSION} did not come up healthy"
running rolling_back "${reason}; rolling back"
log "${reason}; rolling back to ${FROM_REF} / ${FROM_CONSOLE_REF}"
if install_refs "${BK}/install-stack.previous.sh" "${FROM_REF}" "${FROM_CONSOLE_REF}" && FORCE_HEALTH_FAIL=0 healthy; then
  running rolled_back "${reason}; rolled back to the previous version" "$(now)"
  record "outcome=rolled_back" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "fromRef=${FROM_REF}" "backup=${BK}"
  log "rolled back"
else
  running rollback_failed "${reason}, and the rollback did not come up healthy either; the backup is in ${BK}" "$(now)"
  record "outcome=rollback_failed" "version=${VERSION}" "requestedBy=${REQUESTED_BY}" "fromRef=${FROM_REF}" "backup=${BK}"
  log "rollback failed; backup in ${BK}"
fi
exit 0
