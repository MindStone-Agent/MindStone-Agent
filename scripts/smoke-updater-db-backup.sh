#!/usr/bin/env bash
# The host updater's backup of the Console's database can be restored (#453). With the stack's own MongoDB
# image, a known document is written, dumped with the updater's command (mongodump --archive --gzip --quiet,
# run inside the database's container, its output saved as the backup's mongodb.archive.gz), restored into a
# fresh database with the restore command docs/operations/UPDATES.md gives (mongorestore --archive --gzip
# --drop), and read back. Needs Docker; uses no ports and removes its containers.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
IMAGE="$(sed -n 's/^    image: \(mongo:[^ ]*\)$/\1/p' "${ROOT}/deploy/docker/compose.yml" | head -n 1)"
[[ -n "${IMAGE}" ]] || { echo "FAIL: no mongo image in deploy/docker/compose.yml" >&2; exit 1; }
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-db-backup.XXXXXX")"
A="ms-db-backup-a-$$"
B="ms-db-backup-b-$$"
cleanup() { docker rm -f "${A}" "${B}" >/dev/null 2>&1 || true; rm -rf "${T}"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
echo "== The updater's database backup restores (${IMAGE}) =="
docker info >/dev/null 2>&1 || fail "Docker isn't reachable"
ready() { for _ in $(seq 1 60); do docker exec "$1" mongosh --quiet --eval 'db.runCommand({ ping: 1 }).ok' 2>/dev/null | grep -qx 1 && return 0; sleep 0.5; done; return 1; }
docker run -d --name "${A}" "${IMAGE}" mongod --noauth >/dev/null
docker run -d --name "${B}" "${IMAGE}" mongod --noauth >/dev/null
ready "${A}" || fail "the first database didn't start"
ready "${B}" || fail "the second database didn't start"

# A known document, in the Console's database.
docker exec "${A}" mongosh --quiet MindStoneConsole --eval 'db.users.insertOne({ email: "restore-check@example.com", role: "ADMIN" }).acknowledged' | grep -qx true \
  || fail "the known document couldn't be written"

# The updater's own dump command (deploy/updater/mindstone-updater.sh: dc exec -T mongodb mongodump ...).
dump_args="$(sed -n 's/.*dc exec -T mongodb mongodump \(--archive --gzip --quiet\) >.*/\1/p' "${ROOT}/deploy/updater/mindstone-updater.sh" | head -n 1)"
[[ "${dump_args}" == "--archive --gzip --quiet" ]] || fail "the updater's mongodump command isn't the one this test restores: '${dump_args}'"
# shellcheck disable=SC2086
# As the stack's database runs it: not as root (compose sets the installing user, or the image's mongodb user).
docker exec -i -u 999:999 "${A}" mongodump ${dump_args} > "${T}/mongodb.archive.gz" || fail "mongodump failed"
[[ -s "${T}/mongodb.archive.gz" ]] || fail "the dump came out empty"

# The restore command UPDATES.md gives, into a fresh database.
grep -q 'mongorestore --archive --gzip --drop < backups/<time>/mongodb.archive.gz' "${ROOT}/docs/operations/UPDATES.md" \
  || fail "UPDATES.md should give the restore command this test runs"
docker exec -i "${B}" mongorestore --archive --gzip --drop --quiet < "${T}/mongodb.archive.gz" || fail "mongorestore failed"
got="$(docker exec "${B}" mongosh --quiet MindStoneConsole --eval 'const u = db.users.findOne({ email: "restore-check@example.com" }); print(u ? u.role : "missing")')"
[[ "${got}" == "ADMIN" ]] || fail "the restored database should hold the known document, got: ${got}"
echo "ok: a dump made the updater's way restores into a fresh database, and the known document reads back"
echo "The updater's database backup restores: passed."
