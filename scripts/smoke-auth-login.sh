#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/env.sh"
cd "${MINDSTONE_AGENT_ROOT}"

npm run build:mindstone >/tmp/mindstone-agent-auth-login-build.log

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT
RUNTIME_DIR="${TMP_ROOT}/runtime"
AUTH_PATH="${RUNTIME_DIR}/pi-agent/auth.json"

output="$(PATH="${MINDSTONE_AGENT_ROOT}/node_modules/.bin:${PATH}" \
  MINDSTONE_AGENT_RUNTIME_DIR="${RUNTIME_DIR}" \
  PI_CODING_AGENT_DIR="${RUNTIME_DIR}/pi-agent" \
  PI_CODING_AGENT_SESSION_DIR="${RUNTIME_DIR}/pi-sessions" \
  MINDSTONE_AGENT_DATA_DIR="${RUNTIME_DIR}/mindstone" \
  mindstone auth login openai-codex --dry-run)"

echo "${output}"

if ! grep -q "MindStone would start embedded subscription/OAuth login for openai-codex" <<<"${output}"; then
  echo "auth login dry-run did not use the embedded MindStone OAuth path" >&2
  exit 1
fi
if ! grep -q "Credential target: ${AUTH_PATH}" <<<"${output}"; then
  echo "auth login dry-run did not target isolated auth.json" >&2
  exit 1
fi
if ! grep -q "Global Pi auth is not used" <<<"${output}"; then
  echo "auth login dry-run did not state global Pi auth is avoided" >&2
  exit 1
fi
if grep -Eq "scripts/pi-agent|/login|type:|cannot be completed" <<<"${output}"; then
  echo "auth login dry-run regressed to instructing users to operate Pi directly" >&2
  exit 1
fi
if [[ -f "${AUTH_PATH}" ]]; then
  echo "auth login dry-run created an auth file" >&2
  exit 1
fi

# mindstone auth remove <provider>: takes one entry out of the isolated auth.json, creates
# nothing, and fails with a clear message when there is nothing to remove.
ms() {
  PATH="${MINDSTONE_AGENT_ROOT}/node_modules/.bin:${PATH}" \
    MINDSTONE_AGENT_RUNTIME_DIR="${RUNTIME_DIR}" \
    PI_CODING_AGENT_DIR="${RUNTIME_DIR}/pi-agent" \
    PI_CODING_AGENT_SESSION_DIR="${RUNTIME_DIR}/pi-sessions" \
    MINDSTONE_AGENT_DATA_DIR="${RUNTIME_DIR}/mindstone" \
    mindstone "$@"
}
fail() { echo "$1" >&2; exit 1; }
ms auth help | grep -q "mindstone auth remove <provider>" || fail "auth help does not list remove"
# No auth.json: an error, and none is created (the launcher makes the folder on every command).
rm -rf "${RUNTIME_DIR}/pi-agent"
if out="$(ms auth remove anthropic 2>&1)"; then fail "auth remove with no auth.json should fail: ${out}"; fi
grep -q "has no entry for anthropic" <<<"${out}" || fail "auth remove with no auth.json should say there is no entry: ${out}"
[[ ! -e "${AUTH_PATH}" && ! -L "${AUTH_PATH}" && ! -e "${AUTH_PATH}.lock" ]] || fail "auth remove with no auth.json created one"
if out="$(ms auth remove 2>&1)"; then fail "auth remove without a provider should fail: ${out}"; fi
grep -q "Provider is required" <<<"${out}" || fail "auth remove without a provider should say so: ${out}"
# One entry goes; the others, an OAuth sign-in among them, stay byte for byte. No key is printed.
mkdir -p "${RUNTIME_DIR}/pi-agent"
cat > "${AUTH_PATH}" <<'JSON'
{
  "anthropic": { "type": "api_key", "key": "REMOVE-SENTINEL-KEY-1" },
  "openai": { "type": "api_key", "key": "KEEP-SENTINEL-KEY-2", "managedBy": "mindstone-admin-api" },
  "openai-codex": { "type": "oauth", "access": "KEEP-SENTINEL-TOKEN-3", "refresh": "r", "expires": 1 }
}
JSON
chmod 644 "${AUTH_PATH}"
before="$(cksum < "${AUTH_PATH}")"
if out="$(ms auth remove groq 2>&1)"; then fail "auth remove of a provider with no entry should fail: ${out}"; fi
grep -q "has no entry for groq" <<<"${out}" || fail "auth remove of a missing entry should say so: ${out}"
[[ "$(cksum < "${AUTH_PATH}")" == "${before}" ]] || fail "a refused auth remove rewrote auth.json"
# One provider at a time: a second name is refused, and neither entry is removed.
if out="$(ms auth remove anthropic openai-codex 2>&1)"; then fail "auth remove with two providers should fail: ${out}"; fi
grep -qF "One provider at a time. Example: mindstone auth remove anthropic" <<<"${out}" || fail "auth remove with two providers should say one at a time: ${out}"
[[ "$(cksum < "${AUTH_PATH}")" == "${before}" ]] || fail "auth remove with two providers changed auth.json"
# While something else holds Pi's lock on the file (a directory beside it, auth.json.lock, which
# counts as held for 30 seconds), the command waits 8 seconds, says so and changes nothing.
mkdir "${AUTH_PATH}.lock"
lock_started="${SECONDS}"
if out="$(ms auth remove anthropic 2>&1)"; then rmdir "${AUTH_PATH}.lock" 2>/dev/null; fail "auth remove under a held lock should fail: ${out}"; fi
lock_waited="$((SECONDS - lock_started))"
[[ -d "${AUTH_PATH}.lock" ]] || fail "control: the held lock was gone when auth remove returned"
rmdir "${AUTH_PATH}.lock"
grep -qF "Nothing was changed: ${AUTH_PATH} is locked by another process (waited 8 seconds). Try again." <<<"${out}" || fail "auth remove under a held lock should say the file is locked: ${out}"
if grep -q "operation was aborted" <<<"${out}"; then fail "auth remove under a held lock printed the raw abort: ${out}"; fi
[[ "${lock_waited}" -ge 7 && "${lock_waited}" -le 25 ]] || fail "auth remove under a held lock should wait about 8 seconds, waited ${lock_waited}"
[[ "$(cksum < "${AUTH_PATH}")" == "${before}" ]] || fail "auth remove under a held lock changed auth.json"
# (Control for both: the same command with one provider and the lock released removes the entry.)
out="$(ms auth remove anthropic 2>&1)" || fail "auth remove failed: ${out}"
grep -q "Removed the anthropic entry (api_key) from the isolated auth file: ${AUTH_PATH}" <<<"${out}" || fail "auth remove should say what it did: ${out}"
if grep -q "SENTINEL" <<<"${out}"; then fail "auth remove printed a credential"; fi
node -e '
const a = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const want = { openai: { type: "api_key", key: "KEEP-SENTINEL-KEY-2", managedBy: "mindstone-admin-api" }, "openai-codex": { type: "oauth", access: "KEEP-SENTINEL-TOKEN-3", refresh: "r", expires: 1 } };
if (JSON.stringify(a) !== JSON.stringify(want)) { console.error("auth remove left: " + JSON.stringify(a)); process.exit(1); }
if ((require("fs").statSync(process.argv[1]).mode & 0o077) !== 0) { console.error("auth remove left auth.json readable by others"); process.exit(1); }' "${AUTH_PATH}" || exit 1
[[ ! -e "${AUTH_PATH}.lock" ]] || fail "auth remove left its lock"
out="$(ms auth remove openai-codex 2>&1)" || fail "auth remove of a sign-in failed: ${out}"
grep -q "Removed the openai-codex entry (oauth)" <<<"${out}" || fail "auth remove should name the entry type: ${out}"
# A symlinked auth.json is refused, as the gateway refuses it: neither the link nor its target changes.
mv "${AUTH_PATH}" "${TMP_ROOT}/elsewhere-auth.json"
ln -s "${TMP_ROOT}/elsewhere-auth.json" "${AUTH_PATH}"
before="$(cksum < "${TMP_ROOT}/elsewhere-auth.json")"
if out="$(ms auth remove openai 2>&1)"; then fail "auth remove through a symlink should fail: ${out}"; fi
grep -q "a symlink is refused" <<<"${out}" || fail "auth remove through a symlink should say why: ${out}"
[[ -L "${AUTH_PATH}" && "$(cksum < "${TMP_ROOT}/elsewhere-auth.json")" == "${before}" ]] || fail "auth remove wrote through a symlink"
rm "${AUTH_PATH}"
# Not a JSON object: refused and left alone.
printf '[1, 2]\n' > "${AUTH_PATH}"
if out="$(ms auth remove openai 2>&1)"; then fail "auth remove on a file that is not a JSON object should fail: ${out}"; fi
[[ "$(cat "${AUTH_PATH}")" == "[1, 2]" ]] || fail "auth remove rewrote a file it could not read"

echo "mindstone auth login and remove smoke passed."
