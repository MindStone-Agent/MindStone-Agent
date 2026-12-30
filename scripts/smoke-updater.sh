#!/usr/bin/env bash
# The host updater (#322 part C), deploy/updater/mindstone-updater.sh, against stand-ins: a fake
# `docker` (the gateway's data volume is a folder), a stub releases API and raw-file host, a stub
# gateway and Console for the health check, and an installer that records how it was run.
#   - every run writes the heartbeat; with no request it does nothing else
#   - a held lock: the run leaves the request alone
#   - a request that isn't exactly {version, requestedBy, at} is rejected, and taken out of the
#     gateway so it can't run again
#   - a good request: the release and the Console release its notes name are resolved to commits
#     from the updater's own repositories; config and secrets are backed up first; the release's
#     installer runs with both SHAs; the health check passes: succeeded, with history
#   - within the cooldown a new request is refused
#   - a draft release, or notes that name no Console, fail before anything changes
#   - a failed health check rolls back: the previous version's installer runs with the previous
#     refs (from .env), and the status says rolled_back
#   - an installer that fails both ways: rollback_failed, with the backup's path
#   - the status folder (755), the backup (700) and its database dump (600) have their modes, read with GNU stat
#     first and BSD stat second, so the same way on Linux and macOS (#825)
# Binds base+71 (API and raw files) and base+72/73 (gateway, Console); serialize per smoke
# protocol. No real Docker, GitHub or stack is used. SMOKE_ROOT (default the checkout this file is in) is the
# checkout a copy of this file runs against, and SMOKE_UPDATER (default this checkout's updater) the updater it
# runs: the mutation check uses both.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${SMOKE_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-updater-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
API_PORT="$((SMOKE_PORT_BASE + 71))"
GW_PORT="$((SMOKE_PORT_BASE + 72))"
CON_PORT="$((SMOKE_PORT_BASE + 73))"
cleanup() {
  for pid in ${stub_pid:-} ${health_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${T}"
}
trap cleanup EXIT
echo "== Host updater smoke test =="
UPDATER="${SMOKE_UPDATER:-${PROJECT_ROOT}/deploy/updater/mindstone-updater.sh}"
bash -n "${UPDATER}"

# Run it on the host. In Docker on macOS a bind mount reports other permissions, so the status folder's
# 755 check fails there though the updater is right.

# --- The install folder.
DIR="${T}/stack"
mkdir -p "${DIR}/updater" "${DIR}/data/update-status"
DIR="$(cd -P "${DIR}" && pwd)"  # as the updater sees it (/var is /private/var on macOS)
touch "${DIR}/.mindstone-stack"
cat > "${DIR}/.env" <<ENV
COMPOSE_PROJECT_NAME=updsmoke
MINDSTONE_REF=1111111111111111111111111111111111111111
CONSOLE_REF=main
CONSOLE_COMMIT=2222222222222222222222222222222222222222
CONSOLE_BUILD_CONTEXT=@DIR@/console-src
MINDSTONE_GATEWAY_PORT=${GW_PORT}
CONSOLE_PORT=${CON_PORT}
ENV
# As every standard install has it: the installer's own Console clone.
sed -i.bak "s|@DIR@|${DIR}|" "${DIR}/.env" && rm -f "${DIR}/.env.bak"
echo "secret=gateway" > "${DIR}/gateway.env"
echo "secret=console" > "${DIR}/console.env"
echo "services: {}" > "${DIR}/compose.yml"
# An install with an approved project folder (#613): its files are backed up, and the release's installer, run with
# --dir, --ref and --console-ref only, reads the folder from .env itself.
echo "services: {}" > "${DIR}/compose.project.yml"
echo "services: {}" > "${DIR}/compose.project-caseless.yml"
echo "MINDSTONE_PROJECT_DIR=/home/dev/game" >> "${DIR}/.env"
# An install with Godot in the sandbox image (#656): the release's installer, run without a Godot flag, keeps it from .env.
echo "MINDSTONE_GODOT_VERSION=4.8" >> "${DIR}/.env"
cat > "${DIR}/updater/updater.conf" <<CONF
COOLDOWN_MINUTES=30
HEALTH_TIMEOUT_SECONDS=4
API_BASE=http://127.0.0.1:${API_PORT}
RAW_BASE=http://127.0.0.1:${API_PORT}/raw
CONF

# --- A fake docker: the gateway's data volume is ${T}/container.
mkdir -p "${T}/bin" "${T}/container"
cat > "${T}/bin/docker" <<'SH'
#!/bin/bash
echo "docker $*" >> "${FAKE_LOG}"
args=" $* "
case "${args}" in
  *" cp gateway:"*)
    dest="${@: -1}"
    # As docker cp does: a symlink is copied as a symlink.
    [[ -e "${FAKE_CONTAINER}/update-request.json" || -L "${FAKE_CONTAINER}/update-request.json" ]] || exit 1
    cp -RP "${FAKE_CONTAINER}/update-request.json" "${dest}" ;;
  *" exec -T gateway rm -f "*) rm -rf "${FAKE_CONTAINER}/update-request.json" ;;
  *" images -q gateway"*) exit 0 ;;
  # The Console's database (#453): mongodump answers unless a test says it's missing or fails.
  *" exec -T mongodb sh -c command -v mongodump"*) [[ ! -e "${FAKE_CONTAINER}/../no-mongodump" ]] || exit 1; echo /usr/bin/mongodump ;;
  *" exec -T mongodb mongodump "*) [[ ! -e "${FAKE_CONTAINER}/../mongodump-fails" ]] || exit 1; [[ -e "${FAKE_CONTAINER}/../mongodump-empty" ]] || printf 'fake mongodump archive' ;;
  *" volume inspect "*) exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod +x "${T}/bin/docker"
export FAKE_LOG="${T}/docker.log" FAKE_CONTAINER="${T}/container"
export PATH="${T}/bin:${PATH}"

# --- The stub releases API and raw files. Releases and commits come from ${T}/api/<path>.json;
# installers from ${T}/raw/<repo>/<ref>/install-stack.sh.
mkdir -p "${T}/api" "${T}/raw"
release() { # release REPO TAG DRAFT BODY SHA
  local dir="${T}/api/repos/$1"
  mkdir -p "${dir}/releases/tags" "${dir}/commits"
  TAG="$2" DRAFT="$3" BODY="$4" node -e 'process.stdout.write(JSON.stringify({ tag_name: process.env.TAG, draft: process.env.DRAFT === "true", body: process.env.BODY }))' > "${dir}/releases/tags/$2.json"
  printf '{"sha":"%s"}' "$5" > "${dir}/commits/$2.json"
}
installer() { # installer REPO REF EXIT  (records its arguments in ${T}/installs.log)
  mkdir -p "${T}/raw/raw/$1/$2"
  cat > "${T}/raw/raw/$1/$2/install-stack.sh" <<SH
#!/bin/bash
echo "$2 \$* updater=\${MINDSTONE_UPDATER_RUNNING:-}" >> "${T}/installs.log"
exit $3
SH
}
package() { # package REPO REF VERSION  (the root package.json at that commit)
  mkdir -p "${T}/raw/raw/$1/$2"
  printf '{"name":"mindstone-agent","version":"%s"}' "$3" > "${T}/raw/raw/$1/$2/package.json"
}
SHA_NEW=3333333333333333333333333333333333333333
SHA_CON=4444444444444444444444444444444444444444
release MindStone-Agent/MindStone-Agent v0.3.0-beta false "Beta. Tested with MindStone Console 0.2.0-beta." "${SHA_NEW}"
release MindStone-Agent/mindstone-console v0.2.0-beta false "console" "${SHA_CON}"
release MindStone-Agent/MindStone-Agent v0.4.0-beta true "a draft. MindStone Console 0.2.0-beta" 5555555555555555555555555555555555555555
release MindStone-Agent/MindStone-Agent v0.5.0-beta false "no console named" 6666666666666666666666666666666666666666
installer MindStone-Agent/MindStone-Agent "${SHA_NEW}" 0
# The draft and the release with no Console have installers too, so only their own checks stop them.
installer MindStone-Agent/MindStone-Agent 5555555555555555555555555555555555555555 0
installer MindStone-Agent/MindStone-Agent 6666666666666666666666666666666666666666 0
installer MindStone-Agent/MindStone-Agent 1111111111111111111111111111111111111111 0
# The installed commit (.env's MINDSTONE_REF) is 0.2.0-beta: what the updater compares a request against.
package MindStone-Agent/MindStone-Agent 1111111111111111111111111111111111111111 0.2.0-beta
# Releases for the downgrade checks (section 13): older, the same, an older pre-release, and the release
# 0.2.0, which ranks above its own pre-release 0.2.0-beta. Each has a Console and an installer, so only
# the version check can stop it.
for rel in "v0.1.0-beta 8888888888888888888888888888888888888881" "v0.2.0-beta 8888888888888888888888888888888888888882" "v0.2.0-alpha 8888888888888888888888888888888888888883" "v0.2.0 8888888888888888888888888888888888888884"; do
  release MindStone-Agent/MindStone-Agent "${rel%% *}" false "Tested with MindStone Console 0.2.0-beta." "${rel#* }"
  installer MindStone-Agent/MindStone-Agent "${rel#* }" 0
done
API_PORT="${API_PORT}" ROOT="${T}" node <<'NODE' >>"${T}/stub.log" 2>&1 &
const { createServer } = require("node:http");
const { readFileSync, existsSync } = require("node:fs");
createServer(async (req, res) => {
  const path = decodeURIComponent(req.url.split("?")[0]);
  console.log(`request ${path} ua=${req.headers["user-agent"]}`);
  // While ${ROOT}/hold exists, answers wait: a run held in its network phase (section 14).
  while (existsSync(`${process.env.ROOT}/hold`)) await new Promise((resolve) => setTimeout(resolve, 100));
  if (path.includes("..")) { res.writeHead(400); res.end(); return; }
  const file = path.startsWith("/raw/") ? `${process.env.ROOT}/raw${path}` : `${process.env.ROOT}/api${path}.json`;
  if (!existsSync(file)) { res.writeHead(404); res.end("{}"); return; }
  res.writeHead(200); res.end(readFileSync(file));
}).listen(Number(process.env.API_PORT), "127.0.0.1");
NODE
stub_pid=$!
# The stub gateway and Console: healthy unless ${T}/unhealthy exists.
GW_PORT="${GW_PORT}" CON_PORT="${CON_PORT}" ROOT="${T}" node <<'NODE' >>"${T}/health.log" 2>&1 &
const { createServer } = require("node:http");
const { existsSync } = require("node:fs");
const serve = (port) => createServer((req, res) => {
  const down = existsSync(`${process.env.ROOT}/unhealthy`);
  res.writeHead(down ? 503 : 200); res.end(down ? "down" : "ok");
}).listen(Number(port), "127.0.0.1");
serve(process.env.GW_PORT); serve(process.env.CON_PORT);
NODE
health_pid=$!
for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:${API_PORT}/x" && curl -s -o /dev/null "http://127.0.0.1:${GW_PORT}/" && break; sleep 0.25; done

run() { bash "${UPDATER}" --dir "${DIR}" >>"${T}/updater.log" 2>&1 || { echo "the updater exited non-zero:" >&2; tail -20 "${T}/updater.log" >&2; exit 1; }; }
S="${DIR}/data/update-status"
field() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print("" if v is None else v)' "$1" "$2"; }
want() { local got; got="$(field "$1" "$2")"; [[ "${got}" == "$3" ]] || { echo "$4: $2 is '${got}', expected '$3' ($(cat "$1"))" >&2; exit 1; }; }
want_like() { local got; got="$(field "$1" "$2")"; [[ "${got}" == $3 ]] || { echo "$4: $2 is '${got}', expected like '$3'" >&2; exit 1; }; }
request() { printf '%s' "$1" > "${FAKE_CONTAINER}/update-request.json"; }
fresh() { rm -f "${DIR}/updater/last-attempt" "${DIR}/updater/last-refused" "${S}/status.json" "${T}/installs.log"; rm -rf "${T}/unhealthy"; }

# --- 1. No request: only the heartbeat.
run
want_like "${S}/updater.json" lastSeen "20*Z" "heartbeat"
want "${S}/updater.json" repo MindStone-Agent/MindStone-Agent "the heartbeat names the updater's own repo"
[[ ! -f "${S}/status.json" ]] || { echo "no request should write no status" >&2; exit 1; }
[[ "$(stat -c '%a' "${S}" 2>/dev/null || stat -f '%Lp' "${S}")" == 755 ]] || { echo "the status folder should be 755" >&2; exit 1; }

# --- 2. A held lock: the request is left alone.
request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"2026-12-06T01:00:00Z"}'
mkdir "${DIR}/updater/.lock"
run
[[ -f "${FAKE_CONTAINER}/update-request.json" ]] || { echo "a held lock should leave the request" >&2; exit 1; }
rmdir "${DIR}/updater/.lock"
rm -f "${FAKE_CONTAINER}/update-request.json"

# --- 3. Malformed requests are rejected and taken out of the gateway.
for bad in '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x","repo":"evil/agent"}' \
           '{"version":"v0.3.0-beta","requestedBy":"admin1","at":"x"}' \
           '{"version":"0.3.0-beta; rm -rf /","requestedBy":"admin1","at":"x"}' \
           '{"version":"0.3.0-beta","requestedBy":"a b","at":"x"}' \
           'not json'; do
  fresh; request "${bad}"
  run
  want "${S}/status.json" state rejected "malformed: ${bad}"
  [[ ! -f "${FAKE_CONTAINER}/update-request.json" ]] || { echo "a rejected request should be taken out of the gateway" >&2; exit 1; }
  [[ ! -f "${T}/installs.log" ]] || { echo "a rejected request should install nothing" >&2; exit 1; }
done
grep -q "exec -T gateway rm -f /home/node/.mindstone-agent/data/admin/update-request.json" "${FAKE_LOG}" || { echo "the request should be removed by its path in the gateway" >&2; exit 1; }

# --- 4. A good request: resolved by commit, backed up, installed, healthy.
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"2026-12-06T01:00:00Z"}'
run
want "${S}/status.json" state succeeded "a good update"
want "${S}/status.json" toRef "${SHA_NEW}" "the release's commit"
want "${S}/status.json" toConsoleRef "${SHA_CON}" "the Console release's commit"
want "${S}/status.json" fromRef 1111111111111111111111111111111111111111 "the previous ref"
want "${S}/status.json" fromConsoleRef 2222222222222222222222222222222222222222 "the previous Console commit"
want "${S}/status.json" requestedBy admin1 "who asked"
[[ "$(cat "${T}/installs.log")" == "${SHA_NEW} --dir ${DIR} --ref ${SHA_NEW} --console-ref ${SHA_CON} updater=1" ]] || { echo "the release's own installer should run with both SHAs: $(cat "${T}/installs.log")" >&2; exit 1; }
BK="$(field "${S}/status.json" backup)"
[[ -f "${BK}/files/gateway.env" && -f "${BK}/files/console.env" && -f "${BK}/files/.env" && -f "${BK}/files/updater_updater.conf" ]] || { echo "config and secrets should be backed up: $(ls -a "${BK}/files")" >&2; exit 1; }
# U2 (#613): the project folder's files are in the backup.
[[ -f "${BK}/files/compose.project.yml" && -f "${BK}/files/compose.project-caseless.yml" ]] || { echo "U2: the project folder's files should be backed up: $(ls -a "${BK}/files")" >&2; exit 1; }
# U1 (#613): the installer got no project flag (the exact arguments are checked above), and the folder is still in .env.
grep -q -- "--project\|--no-project" "${T}/installs.log" && { echo "U1: the updater should never pass a project flag: $(cat "${T}/installs.log")" >&2; exit 1; }
grep -qx "MINDSTONE_PROJECT_DIR=/home/dev/game" "${DIR}/.env" || { echo "U1: the project folder should still be in .env" >&2; exit 1; }
# U3 (#656): the installer got no Godot flag, and Godot's version is still in .env, unchanged.
grep -q -- "--with-godot\|--without-godot" "${T}/installs.log" && { echo "U3: the updater should never pass a Godot flag: $(cat "${T}/installs.log")" >&2; exit 1; }
[[ "$(grep -c '^MINDSTONE_GODOT_VERSION=' "${DIR}/.env")" == 1 ]] && grep -qx "MINDSTONE_GODOT_VERSION=4.8" "${DIR}/.env" || { echo "U3: an update should keep MINDSTONE_GODOT_VERSION=4.8 in .env" >&2; exit 1; }
echo "ok: U3 an update keeps MINDSTONE_GODOT_VERSION in .env and passes no Godot flag"
[[ "$(stat -c '%a' "${BK}" 2>/dev/null || stat -f '%Lp' "${BK}")" == 700 ]] || { echo "the backup should be private (700)" >&2; exit 1; }
grep -q '"outcome": "succeeded"' "${S}/history.jsonl" || { echo "the history should record the update" >&2; exit 1; }
grep -q "^request /repos/MindStone-Agent/MindStone-Agent/releases/tags/v0.3.0-beta " "${T}/stub.log" || { echo "the release should be asked of the updater's own repo" >&2; exit 1; }
# The Console's database is in the backup (#453), private, and the status names the version updated from.
[[ "$(cat "${BK}/mongodb.archive.gz" 2>/dev/null)" == "fake mongodump archive" ]] || { echo "the backup should hold the Console's database dump" >&2; exit 1; }
[[ "$(stat -c '%a' "${BK}/mongodb.archive.gz" 2>/dev/null || stat -f '%Lp' "${BK}/mongodb.archive.gz")" == 600 ]] || { echo "the database dump should be 600" >&2; exit 1; }
want "${S}/status.json" fromVersion 0.2.0-beta "the version updated from (#453)"

# --- 5. Within the cooldown: refused.
rm -f "${S}/status.json" "${T}/installs.log"; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"2026-12-06T01:05:00Z"}'
run
want "${S}/status.json" state refused "within the cooldown"
[[ ! -f "${T}/installs.log" ]] || { echo "a refused request should install nothing" >&2; exit 1; }

# --- 6. A draft, and notes with no Console: failed before anything changes.
for case in "0.4.0-beta|*is not a published release of MindStone-Agent/MindStone-Agent*" "0.5.0-beta|*name no MindStone Console version*" "0.9.9|*is not a published release of MindStone-Agent/MindStone-Agent*"; do
  v="${case%%|*}"; why="${case#*|}"
  fresh; request "{\"version\":\"${v}\",\"requestedBy\":\"admin1\",\"at\":\"x\"}"
  run
  want "${S}/status.json" state failed "v${v}"
  want_like "${S}/status.json" error "${why}" "v${v}: the reason"
  [[ ! -f "${T}/installs.log" ]] || { echo "v${v} should install nothing" >&2; exit 1; }
  # An early failure starts the short pause, not the cooldown (#461).
  [[ -f "${DIR}/updater/last-refused" && ! -f "${DIR}/updater/last-attempt" ]] || { echo "v${v}: an early failure should start the pause and no cooldown" >&2; exit 1; }
done

# --- 6b. A failure after the backup (the release's installer can't be downloaded) is an attempt: the cooldown,
# not the pause (#461).
release MindStone-Agent/MindStone-Agent v0.6.0-beta false "Tested with MindStone Console 0.2.0-beta." 7777777777777777777777777777777777777777
fresh; request '{"version":"0.6.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state failed "v0.6.0-beta with no installer"
want_like "${S}/status.json" error "*installer could not be downloaded*" "v0.6.0-beta: the reason"
[[ -f "${DIR}/updater/last-attempt" && ! -f "${DIR}/updater/last-refused" ]] || { echo "a failure after the backup should start the cooldown and no pause" >&2; exit 1; }

# --- 6c. The Console's database can't be dumped (#453): the update stops before anything changes.
for case in "no-mongodump|*mongodump isn't in its container*" "mongodump-fails|*(mongodump failed)*" "mongodump-empty|*backup came out empty*"; do
  flag="${case%%|*}"; why="${case#*|}"
  touch "${T}/${flag}"
  fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
  run
  rm -f "${T}/${flag}"
  want "${S}/status.json" state failed "${flag}"
  want_like "${S}/status.json" error "${why}" "${flag}: the reason"
  [[ ! -f "${T}/installs.log" ]] || { echo "${flag}: nothing should be installed without a database backup" >&2; exit 1; }
  part="$(field "${S}/status.json" log)"; part="${part%/update.log}"
  [[ -d "${part}" && ! -e "${part}/files" ]] || { echo "${flag}: the unfinished backup should be taken out, leaving the log: $(ls -a "${part}")" >&2; exit 1; }
done

# --- 6d. Only the newest BACKUP_KEEP (5) backups are kept, this run's included; a folder that holds only a
# run's log goes after 7 days (#453).
for n in 1 2 3 4 5 6; do mkdir -p "${DIR}/backups/20200101T00000${n}Z/files"; done
mkdir -p "${DIR}/backups/20200101T000000Z-logonly" "${DIR}/backups/29990101T000000Z-recentlog"
touch -t 202001010000 "${DIR}/backups/20200101T000000Z-logonly"
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state succeeded "an update with older backups around"
kept="$(find "${DIR}/backups" -mindepth 2 -maxdepth 2 -type d -name files | wc -l | tr -d ' ')"
[[ "${kept}" == 5 ]] || { echo "5 backups should be kept, not ${kept}: $(ls "${DIR}/backups")" >&2; exit 1; }
[[ -d "$(field "${S}/status.json" backup)/files" ]] || { echo "this run's backup should be one of them" >&2; exit 1; }
[[ ! -e "${DIR}/backups/20200101T000001Z" && ! -e "${DIR}/backups/20200101T000002Z" && -e "${DIR}/backups/20200101T000006Z" ]] || { echo "the oldest backups should go first: $(ls "${DIR}/backups")" >&2; exit 1; }
[[ ! -e "${DIR}/backups/20200101T000000Z-logonly" && -e "${DIR}/backups/29990101T000000Z-recentlog" ]] || { echo "only a log folder older than 7 days should go: $(ls "${DIR}/backups")" >&2; exit 1; }

# --- 6e. On Linux the heartbeat says whether this user lingers (#453), as a boolean; anywhere else it has no
# linger field. The system name is faked both ways, so each case runs on whichever machine runs this smoke (#661).
printf '#!/usr/bin/env bash\nif [[ "$1" == "-s" ]]; then echo "${FAKE_UNAME_S:-Linux}"; else exec /usr/bin/uname "$@"; fi\n' > "${T}/bin/uname"
printf '#!/usr/bin/env bash\necho "${FAKE_LINGER:-no}"\n' > "${T}/bin/loginctl"
chmod +x "${T}/bin/uname" "${T}/bin/loginctl"
# Off Linux (macOS): no linger field, even where loginctl would say yes. The heartbeat is removed first, so the
# check reads this run's heartbeat and can't pass on a file that was never written.
rm -f "${S}/updater.json"
fresh; FAKE_UNAME_S=Darwin FAKE_LINGER=yes run
[[ -f "${S}/updater.json" ]] || { echo "the run off Linux wrote no heartbeat" >&2; exit 1; }
want "${S}/updater.json" updaterVersion "$(sed -n 's/^UPDATER_VERSION=\([0-9]*\).*/\1/p' "${UPDATER}")" "the heartbeat off Linux"
node -e 'const h=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if ("linger" in h) process.exit(1)' "${S}/updater.json" \
  || { echo "a heartbeat off Linux should have no linger field: $(cat "${S}/updater.json")" >&2; exit 1; }
fresh; run
node -e 'const h=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (h.linger !== false) process.exit(1)' "${S}/updater.json" || { echo "Linux without lingering: linger should be false: $(cat "${S}/updater.json")" >&2; exit 1; }
FAKE_LINGER=yes bash "${UPDATER}" --dir "${DIR}" >>"${T}/updater.log" 2>&1
node -e 'const h=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if (h.linger !== true) process.exit(1)' "${S}/updater.json" || { echo "Linux with lingering: linger should be true" >&2; exit 1; }
rm -f "${T}/bin/uname" "${T}/bin/loginctl"

# --- 7. A failed health check: rolled back to the previous refs.
fresh; touch "${T}/unhealthy"
# The previous installer brings the stack back: it clears the outage.
cat > "${T}/raw/raw/MindStone-Agent/MindStone-Agent/1111111111111111111111111111111111111111/install-stack.sh" <<SH
#!/bin/bash
echo "1111111111111111111111111111111111111111 \$* updater=\${MINDSTONE_UPDATER_RUNNING:-}" >> "${T}/installs.log"
rm -f "${T}/unhealthy"
SH
request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"2026-12-06T02:00:00Z"}'
run
want "${S}/status.json" state rolled_back "a failed health check"
sed -n 2p "${T}/installs.log" | grep -qx "1111111111111111111111111111111111111111 --dir ${DIR} --ref 1111111111111111111111111111111111111111 --console-ref 2222222222222222222222222222222222222222 updater=1" \
  || { echo "the previous installer should run with the previous refs: $(cat "${T}/installs.log")" >&2; exit 1; }
grep -q '"outcome": "rolled_back"' "${S}/history.jsonl" || { echo "the history should record the rollback" >&2; exit 1; }

# --- 8. Both ways down: rollback_failed, with the backup's path.
fresh; touch "${T}/unhealthy"
installer MindStone-Agent/MindStone-Agent 1111111111111111111111111111111111111111 1
request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"2026-12-06T03:00:00Z"}'
run
want "${S}/status.json" state rollback_failed "the rollback failing too"
want_like "${S}/status.json" error "*backup is in ${DIR}/backups/*" "the error names the backup"

# --- 9. A run that died leaves "running": the next run marks it failed.
fresh
printf '%s' '{"state":"running","version":"0.3.0-beta","backup":"/x"}' > "${S}/status.json"
run
want "${S}/status.json" state failed "an interrupted update"
want_like "${S}/status.json" error "*interrupted*" "the reason says interrupted"
want "${S}/status.json" backup /x "the backup's folder is kept"

# --- 10. A symlink planted as the request is not read.
fresh
echo '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}' > "${T}/elsewhere.json"
ln -s "${T}/elsewhere.json" "${FAKE_CONTAINER}/update-request.json"
run
want "${S}/status.json" state rejected "a symlinked request"
[[ ! -f "${T}/installs.log" ]] || { echo "a symlinked request should install nothing" >&2; exit 1; }
[[ ! -e "${FAKE_CONTAINER}/update-request.json" && ! -L "${FAKE_CONTAINER}/update-request.json" ]] || { echo "the symlink should be taken out of the gateway" >&2; exit 1; }

# --- 11. An install built from local checkouts is left to install-stack.sh.
fresh
echo "MINDSTONE_BUILD_CONTEXT=/somewhere/MindStone-Agent" >> "${DIR}/.env"
request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state failed "a source install"
want_like "${S}/status.json" error "*builds from local checkouts*" "the reason"
[[ ! -f "${T}/installs.log" ]] || { echo "a source install should install nothing" >&2; exit 1; }

# --- 12. The Console clone counts only as the installer itself writes it: <dir>/console-src, as is.
# The installer builds any other spelling from what is there, without cloning the release's Console,
# so each one is a source install here too. The clone exists, so a check that resolved paths would
# take every one of these for it.
grep -v '^MINDSTONE_BUILD_CONTEXT=' "${DIR}/.env" > "${DIR}/.env.tmp" && mv "${DIR}/.env.tmp" "${DIR}/.env"
mkdir -p "${DIR}/console-src"
ln -s "${DIR}" "${T}/stack-link"
for spelling in "${DIR}/console-src/" "${DIR}/console-src/../console-src" "${T}/stack-link/console-src" "/somewhere/mindstone-console"; do
  fresh
  grep -v '^CONSOLE_BUILD_CONTEXT=' "${DIR}/.env" > "${DIR}/.env.tmp" && mv "${DIR}/.env.tmp" "${DIR}/.env"
  echo "CONSOLE_BUILD_CONTEXT=${spelling}" >> "${DIR}/.env"
  request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
  run
  want "${S}/status.json" state failed "the Console built from ${spelling}"
  want_like "${S}/status.json" error "*builds from local checkouts*" "the reason for ${spelling}"
  [[ ! -f "${T}/installs.log" ]] || { echo "the Console built from ${spelling} should install nothing" >&2; exit 1; }
done

# --- 13. Only a newer version is installed: the installed version comes from the host's own state (the
# commit .env pins, and its package.json), never from the request or the gateway.
grep -v '^CONSOLE_BUILD_CONTEXT=' "${DIR}/.env" > "${DIR}/.env.tmp" && mv "${DIR}/.env.tmp" "${DIR}/.env"
echo "CONSOLE_BUILD_CONTEXT=${DIR}/console-src" >> "${DIR}/.env"
for case in "0.1.0-beta|*not newer than the installed v0.2.0-beta*downgrade*|an older release" "0.2.0-beta|*not newer than the installed v0.2.0-beta|the same version" "0.2.0-alpha|*not newer than the installed v0.2.0-beta*downgrade*|an older pre-release"; do
  v="${case%%|*}"; rest="${case#*|}"; why="${rest%%|*}"; what="${rest#*|}"
  fresh; request "{\"version\":\"${v}\",\"requestedBy\":\"admin1\",\"at\":\"x\"}"
  run
  want "${S}/status.json" state refused "${what} (v${v})"
  want_like "${S}/status.json" error "${why}" "the reason for ${what}"
  want "${S}/status.json" fromVersion 0.2.0-beta "a refusal names the installed version too (#453)"
  [[ ! -f "${T}/installs.log" ]] || { echo "${what} should install nothing" >&2; exit 1; }
done
# The release 0.2.0 ranks above the installed 0.2.0-beta: accepted.
fresh; request '{"version":"0.2.0","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state succeeded "the release above the installed pre-release (v0.2.0 over v0.2.0-beta)"
# The installed version can't be determined: refused, never guessed.
cp "${DIR}/.env" "${T}/env.keep"
sed -i.bak 's/^MINDSTONE_REF=.*/MINDSTONE_REF=main/' "${DIR}/.env" && rm -f "${DIR}/.env.bak"
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state refused "a .env pinned to a branch, not a commit"
want_like "${S}/status.json" error "*follows main rather than a release*run the install command once with a release*" "the reason for a branch pin, in words an Admin can act on"
sed -i.bak 's/^MINDSTONE_REF=.*/MINDSTONE_REF=9999999999999999999999999999999999999999/' "${DIR}/.env" && rm -f "${DIR}/.env.bak"
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state refused "a pinned commit with no package.json"
want_like "${S}/status.json" error "*version can't be told (no package.json*" "the reason for a missing package.json"
package MindStone-Agent/MindStone-Agent 9999999999999999999999999999999999999999 next
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state refused "a pinned commit whose package.json version isn't a semantic version"
want_like "${S}/status.json" error "*holds no semantic version*" "the reason for a non-semver package.json"
[[ ! -f "${T}/installs.log" ]] || { echo "an undetermined version should install nothing" >&2; exit 1; }
# A refusal changed nothing, so it leaves no cooldown (#461): the run never reached the backup.
[[ ! -f "${DIR}/updater/last-attempt" ]] || { echo "a refused request should leave no cooldown" >&2; exit 1; }

# --- 13b. An install made with the documented command pins a release tag, not a commit (#461). The tag is
# resolved to its commit from the updater's own repository, and the update runs; the rollback ref is that commit.
package MindStone-Agent/MindStone-Agent 8888888888888888888888888888888888888882 0.2.0-beta
sed -i.bak 's/^MINDSTONE_REF=.*/MINDSTONE_REF=v0.2.0-beta/' "${DIR}/.env" && rm -f "${DIR}/.env.bak"
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state succeeded "an install pinned to a release tag"
want "${S}/status.json" fromRef 8888888888888888888888888888888888888882 "the rollback ref is the tag's commit"
grep -q "the installed release v0.2.0-beta is 8888888888888888888888888888888888888882" "${T}/updater.log" || { echo "the tag should be resolved to its commit, and logged" >&2; exit 1; }
grep -q "^request /repos/MindStone-Agent/MindStone-Agent/commits/v0.2.0-beta " "${T}/stub.log" || { echo "the tag should be resolved from the updater's own repo" >&2; exit 1; }
# A tag that isn't a release of the updater's repository: refused in plain words, nothing changed.
sed -i.bak 's/^MINDSTONE_REF=.*/MINDSTONE_REF=v9.9.9/' "${DIR}/.env" && rm -f "${DIR}/.env.bak"
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
run
want "${S}/status.json" state refused "a tag that can't be looked up"
want_like "${S}/status.json" error "*release, v9.9.9, couldn't be looked up*" "the reason for an unknown tag"
[[ ! -f "${T}/installs.log" && ! -f "${DIR}/updater/last-attempt" ]] || { echo "an unknown tag should install nothing and leave no cooldown" >&2; exit 1; }
# A request within REFUSED_PAUSE_MINUTES of a refusal is held, asking GitHub nothing and leaving no log or cooldown.
sed -i.bak 's/^MINDSTONE_REF=.*/MINDSTONE_REF=v0.2.0-beta/' "${DIR}/.env" && rm -f "${DIR}/.env.bak"
rm -f "${S}/status.json" "${T}/installs.log"; requests_before="$(grep -c '^request ' "${T}/stub.log")"; backups_before="$(ls "${DIR}/backups" | wc -l)"
request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"y"}'
run
want "${S}/status.json" state refused "a request right after a refusal (the pause)"
want_like "${S}/status.json" error "*refused less than 5 minutes ago; ask again in a few minutes*" "the pause's reason"
[[ "$(grep -c '^request ' "${T}/stub.log")" == "${requests_before}" ]] || { echo "the pause should ask GitHub nothing" >&2; exit 1; }
[[ "$(ls "${DIR}/backups" | wc -l)" == "${backups_before}" && ! -f "${T}/installs.log" && ! -f "${DIR}/updater/last-attempt" ]] || { echo "the pause should leave no log, install nothing and start no cooldown" >&2; exit 1; }
# Once the pause is over, the Admin's next request runs: the refusal started no 30-minute cooldown.
echo "$(( $(date +%s) - 360 ))" > "${DIR}/updater/last-refused"
rm -f "${S}/status.json"; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"z"}'
run
want "${S}/status.json" state succeeded "a request after the pause (no cooldown from the refusal)"
cp "${T}/env.keep" "${DIR}/.env"

# --- 14. The run is "running" from the moment it takes the request, before any network call, so the
# gateway refuses a second request while it resolves the release (it would otherwise see nothing pending
# and the previous run's status). Held in its network phase by the stub, then let go.
wait_state() { # wait_state STATE SECONDS
  local i; for (( i = 0; i < $2 * 10; i++ )); do [[ "$(field "${S}/status.json" state 2>/dev/null)" == "$1" ]] && return 0; sleep 0.1; done; return 1
}
gateway_decision() { # the gateway's own decideApply, reading the updater's status folder as the gateway does
  (cd "${PROJECT_ROOT}" && MINDSTONE_UPDATE_STATUS_DIR="${S}" DATA_DIR="${T}/gateway-data" npx tsx -e '
import { readUpdaterView, decideApply } from "./packages/mindstone-gateway/src/update-apply.ts";
const view = readUpdaterView(process.env.DATA_DIR);
const decision = decideApply({ version: "0.3.0-beta", latestVersion: "0.3.0-beta", updateAvailable: true, advancedSettings: true, updater: view });
console.log(decision.ok ? "ok" : decision.reason);
')
}
mkdir -p "${T}/gateway-data"
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
touch "${T}/hold"
bash "${UPDATER}" --dir "${DIR}" >>"${T}/updater.log" 2>&1 &
held_pid=$!
# Wait for the pickup (the request out of the gateway), then ask the gateway, as a second admin would.
for (( i = 0; i < 200; i++ )); do [[ -e "${FAKE_CONTAINER}/update-request.json" ]] || break; sleep 0.1; done
[[ ! -e "${FAKE_CONTAINER}/update-request.json" ]] || { rm -f "${T}/hold"; echo "the held run should have taken the request" >&2; exit 1; }
sleep 1
decision="$(gateway_decision)"
[[ "${decision}" == busy ]] || { rm -f "${T}/hold"; echo "a second request mid-run: the gateway decided '${decision}', expected 'busy'" >&2; exit 1; }
want "${S}/status.json" state running "the held run, in its network phase"
rm -f "${T}/hold"
wait "${held_pid}" || { echo "the held run exited non-zero" >&2; exit 1; }
want "${S}/status.json" state succeeded "the held run, let go"
[[ "$(gateway_decision)" == ok ]] || { echo "after the run, a request should be accepted again" >&2; exit 1; }
# A run that dies in its network phase leaves "running" and its lock: once the lock is stale (six hours),
# the next run takes it over and marks the run failed (interrupted), as section 9 does.
fresh; request '{"version":"0.3.0-beta","requestedBy":"admin1","at":"x"}'
touch "${T}/hold"
bash "${UPDATER}" --dir "${DIR}" >>"${T}/updater.log" 2>&1 &
held_pid=$!
wait_state running 20 || { rm -f "${T}/hold"; echo "the second held run should say running" >&2; exit 1; }
kill -9 "${held_pid}" 2>/dev/null || true; wait "${held_pid}" 2>/dev/null || true
rm -f "${T}/hold"
[[ "$(sed -n 's/^pid=//p' "${DIR}/updater/.lock/owner" 2>/dev/null)" == "${held_pid}" ]] || { echo "the lock should name the run that holds it (pid ${held_pid}): $(cat "${DIR}/updater/.lock/owner" 2>/dev/null)" >&2; exit 1; }
# Taken over by the next run at once, not after six hours (#453 review 5).
run
want "${S}/status.json" state failed "a run killed in its network phase: the next run takes its lock over at once"
want_like "${S}/status.json" error "*interrupted*" "the reason says interrupted"
[[ ! -e "${DIR}/updater/.lock" ]] || { echo "the run that took the lock over should leave none behind" >&2; exit 1; }
[[ "$(gateway_decision)" == ok ]] || { echo "after an interrupted run is marked failed, a request should be accepted" >&2; exit 1; }

# --- 15. Whose lock it is (#453 review 5). The boot this machine is in, read as the updater reads it.
if [[ -r /proc/sys/kernel/random/boot_id ]]; then this_boot="$(cat /proc/sys/kernel/random/boot_id)"; else this_boot="$(sysctl -n kern.bootsessionuuid)"; fi
[[ -n "${this_boot}" ]] || { echo "this machine's boot couldn't be read" >&2; exit 1; }
busy_status() { printf '%s' '{"state":"running","version":"0.3.0-beta","backup":"/x"}' > "${S}/status.json"; }
own_lock() { mkdir -p "${DIR}/updater/.lock"; printf 'pid=%s\nboot=%s\n' "$1" "$2" > "${DIR}/updater/.lock/owner"; }
# A live run in this boot holds it: left alone, its status untouched, also where ps fails (round 6: a run
# that ps couldn't read was taken for gone).
sleep 60 & live_pid=$!
fresh; busy_status; own_lock "${live_pid}" "${this_boot}"
run
want "${S}/status.json" state running "a live run's lock is left alone"
[[ -d "${DIR}/updater/.lock" ]] || { echo "a live run's lock should stay" >&2; exit 1; }
mkdir -p "${T}/nops"; printf '#!/bin/sh\nexit 127\n' > "${T}/nops/ps"; chmod +x "${T}/nops/ps"
PATH="${T}/nops:${PATH}" bash "${UPDATER}" --dir "${DIR}" >>"${T}/updater.log" 2>&1 || { echo "the updater exited non-zero without ps" >&2; exit 1; }
want "${S}/status.json" state running "a live run's lock is left alone where ps fails"
# The same live process, but the lock is from an earlier boot: taken over.
own_lock "${live_pid}" "an-earlier-boot"
run
want "${S}/status.json" state failed "a lock from an earlier boot is taken over"
kill "${live_pid}" 2>/dev/null || true; wait "${live_pid}" 2>/dev/null || true
# An id no process has: taken over.
sleep 0 & dead_pid=$!; wait "${dead_pid}" 2>/dev/null || true
fresh; busy_status; own_lock "${dead_pid}" "${this_boot}"
run
want "${S}/status.json" state failed "a lock whose run's id no process has is taken over"
# A lock that names no run, and is fresh: left alone (an older updater's, or one being taken this instant).
fresh; busy_status; rm -rf "${DIR}/updater/.lock"; mkdir "${DIR}/updater/.lock"
run
want "${S}/status.json" state running "a fresh lock that names no run is left alone"
# The same lock, over six hours old: taken over, as before.
touch -t "$(date -v-7H +%Y%m%d%H%M 2>/dev/null || date -d '7 hours ago' +%Y%m%d%H%M)" "${DIR}/updater/.lock"
run
want "${S}/status.json" state failed "a lock that names no run, over six hours old, is taken over"
rm -f "${S}/status.json"

echo "Host updater smoke test passed."
