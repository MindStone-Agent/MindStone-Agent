#!/usr/bin/env bash
# The Docker stack (#171) without Docker: the gateway container's entrypoint
# merges the Console's settings into config.json and keeps everything else, and
# install-stack.sh generates its secrets once, into 600 files, without printing
# them. `docker` and `curl` are stubbed; `docker compose config` checks the
# compose file when Docker is installed.
# Each check is a string that check() evals, so its variables are expanded
# there, not where it is written.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Physical, as the installer prints paths (on macOS the temp folder is under a symlink).
TMP_DIR="$(cd -P "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${TMP_DIR}"' EXIT
cd "${ROOT}"

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1" >&2; exit 1; fi; }

echo "== entrypoint: Console settings merged into config.json =="
RT="${TMP_DIR}/runtime"
GW_TOKEN="$(openssl rand -hex 32)"
ADMIN_CRED="$(openssl rand -hex 32)"
ADMIN_SHA="$(printf %s "${ADMIN_CRED}" | sha)"
entry() {
  MINDSTONE_AGENT_RUNTIME_DIR="${RT}" MINDSTONE_AGENT_DATA_DIR="${RT}/data" MINDSTONE_AGENT_CONFIG="" \
    MINDSTONE_AGENT_GATEWAY_TOKEN="${1}" MINDSTONE_ADMIN_TOKEN_SHA256="${2}" \
    ./scripts/docker-gateway-entrypoint.sh bash -c 'printf "%s" "${MINDSTONE_AGENT_GATEWAY_TOKEN:-unset}"'
}
out="$(entry "${GW_TOKEN}" "${ADMIN_SHA}")"
CONFIG="${RT}/data/config.json"
check "the token variable isn't passed on" '[[ "${out}" == *unset ]]'
check "the token isn't printed" '[[ "${out}" != *"${GW_TOKEN}"* ]]'
node -e '
const assert = require("assert");
const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
assert.deepEqual(c.gateway.auth, { mode: "token", tokenFile: "secrets/gateway-token" });
assert.equal(c.gateway.http.chatCompletions.enabled, true);
assert.equal(c.gateway.http.responses.enabled, false, "other http settings kept");
assert.equal(c.gateway.admin.tokenSha256, process.argv[2]);
assert.equal(c.routing.mode, "placeholder", "routing untouched");
' "${CONFIG}" "${ADMIN_SHA}"
echo "ok: auth, chat completions and admin digest set; routing untouched"
check "token file holds the token" '[[ "$(cat "${RT}/data/secrets/gateway-token")" == "${GW_TOKEN}" ]]'
check "token file is 600" '[[ "$(mode "${RT}/data/secrets/gateway-token")" == 600 ]]'
check "the runtime dir exists" '[[ -d "${RT}" ]]'
# The sandbox's token (#218): generated once, 64 hex; kept on the next start; not without the variable. It is 640 in
# a 750 folder, group the gateway's (#613): the sandbox, running as a project folder's owner, reads it through that group.
SBX_TOKEN="${TMP_DIR}/sandbox/token"
MINDSTONE_SANDBOX_TOKEN_FILE="${SBX_TOKEN}" entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null
check "the sandbox token is generated: 64 hex characters" '[[ "$(cat "${SBX_TOKEN}")" =~ ^[0-9a-f]{64}$ ]]'
group() { stat -c '%g' "$1" 2>/dev/null || stat -f '%g' "$1"; }
check "the sandbox token file is 640 and its folder 750 (#613)" '[[ "$(mode "${SBX_TOKEN}")" == 640 && "$(mode "${TMP_DIR}/sandbox")" == 750 ]]'
check "the token and its folder belong to the gateway's group (#613)" '[[ "$(group "${SBX_TOKEN}")" == "$(id -g)" && "$(group "${TMP_DIR}/sandbox")" == "$(id -g)" ]]'
# An install from before #613 (600 and 700) is put right on its next start, keeping the token.
chmod 600 "${SBX_TOKEN}"; chmod 700 "${TMP_DIR}/sandbox"
kept_sbx="$(cat "${SBX_TOKEN}")"
MINDSTONE_SANDBOX_TOKEN_FILE="${SBX_TOKEN}" entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null
check "an existing 600 token in a 700 folder becomes 640 in 750 on the next start, the same token (#613)" '[[ "$(mode "${SBX_TOKEN}")" == 640 && "$(mode "${TMP_DIR}/sandbox")" == 750 && "$(cat "${SBX_TOKEN}")" == "${kept_sbx}" ]]'
# A token whose group isn't the gateway's (here: another group this user is in) is given the gateway's.
other_gid="$(id -G | tr ' ' '\n' | grep -vx "$(id -g)" | head -n 1 || true)"
if [[ -n "${other_gid}" ]] && chgrp "${other_gid}" "${SBX_TOKEN}" 2>/dev/null; then
  MINDSTONE_SANDBOX_TOKEN_FILE="${SBX_TOKEN}" entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null
  check "a token in another group is given the gateway's group again (#613)" '[[ "$(group "${SBX_TOKEN}")" == "$(id -g)" ]]'
fi
first_sbx="$(cat "${SBX_TOKEN}")"
MINDSTONE_SANDBOX_TOKEN_FILE="${SBX_TOKEN}" entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null
check "a restart keeps the sandbox token" '[[ "$(cat "${SBX_TOKEN}")" == "${first_sbx}" ]]'
printf 'short\n' >"${SBX_TOKEN}"
MINDSTONE_SANDBOX_TOKEN_FILE="${SBX_TOKEN}" entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null
check "a short sandbox token is replaced" '[[ "$(cat "${SBX_TOKEN}")" =~ ^[0-9a-f]{64}$ ]]'
check "the sandbox token is not printed" '[[ "$(MINDSTONE_SANDBOX_TOKEN_FILE="${TMP_DIR}/sandbox2/token" entry "${GW_TOKEN}" "${ADMIN_SHA}" 2>&1)" != *"$(cat "${TMP_DIR}/sandbox2/token" 2>/dev/null || echo none)"* ]]'

# An onboarded config keeps its routing and everything else on the next start.
node -e '
const fs = require("fs"); const f = process.argv[1]; const c = JSON.parse(fs.readFileSync(f, "utf8"));
c.routing = { mode: "pi-session", defaultAgentId: "default", pi: { model: "ollama/some-model" } };
c.memory.embeddingProvider = "ollama:nomic-embed-text";
c.gateway.admin.note = "kept";
fs.writeFileSync(f, JSON.stringify(c, null, 2));
' "${CONFIG}"
before_routing="$(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).routing))' "${CONFIG}")"
entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null
node -e '
const assert = require("assert");
const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
assert.equal(JSON.stringify(c.routing), process.argv[2]);
assert.equal(c.memory.embeddingProvider, "ollama:nomic-embed-text");
assert.equal(c.gateway.admin.note, "kept");
' "${CONFIG}" "${before_routing}"
echo "ok: a restart keeps routing, memory and other settings"

cp "${CONFIG}" "${TMP_DIR}/config.before"
check "no token: refused" '! entry "" "${ADMIN_SHA}" >/dev/null 2>&1'
check "digest of the token itself: refused" '! entry "${GW_TOKEN}" "$(printf %s "${GW_TOKEN}" | sha)" >/dev/null 2>&1'
check "digest of an empty credential: refused" '! entry "${GW_TOKEN}" "$(printf "" | sha)" >/dev/null 2>&1'
printf '{ not json' >"${CONFIG}"
check "unreadable config: refused" '! entry "${GW_TOKEN}" "${ADMIN_SHA}" >/dev/null 2>&1'
check "unreadable config: left unchanged" '[[ "$(cat "${CONFIG}")" == "{ not json" ]]'

echo "== install-stack.sh with docker and curl stubbed =="
STUB="${TMP_DIR}/bin"
mkdir -p "${STUB}"
CALLS="${TMP_DIR}/docker-calls"
FIXTURES="${TMP_DIR}/fixtures"
# The stubbed Console database: one "email username role" line per account.
# Like the Console, create-user makes only the first account ADMIN.
export USERS_DB="${TMP_DIR}/users-db" NO_PROMOTE="${TMP_DIR}/no-promote" CALLS
: >"${USERS_DB}"
mkdir -p "${FIXTURES}"
cat >"${FIXTURES}/env.example" <<'EOF'
APP_TITLE=MindStone Console
CREDS_KEY=
CREDS_IV=
JWT_SECRET=
JWT_REFRESH_SECRET=
MINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1
MINDSTONE_GATEWAY_TOKEN=
MINDSTONE_ADMIN_TOKEN=
ALLOW_REGISTRATION=false
EOF
printf 'version: 1.2.8\n' >"${FIXTURES}/librechat.yaml"
cat >"${STUB}/curl" <<EOF
#!/usr/bin/env bash
# Downloads come from fixtures; health checks answer.
out=""; url=""; fmt=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in -o) out="\$2"; shift 2 ;; -w) fmt="\$2"; shift 2 ;; --retry|--max-time) shift 2 ;; -*) shift ;; *) url="\$1"; shift ;; esac
done
echo "curl \${url}" >>"${CALLS}"
case "\${url}" in
  */deploy/docker/compose.yml) cp "${ROOT}/deploy/docker/compose.yml" "\${out}" ;;
  */deploy/updater/mindstone-updater.sh) cp "${ROOT}/deploy/updater/mindstone-updater.sh" "\${out}" ;;
  # The release verifies signed identity (#394): the installer checks for its marker.
  */deploy/markers/signed-identity-v1) cp "${ROOT}/deploy/markers/signed-identity-v1" "\${out}"; [[ -z "\${fmt}" ]] || printf 200 ;;
  # The fixture Console doesn't sign (#394): no signer's marker at its ref.
  */packages/api/markers/signed-identity-signer-v1) [[ -z "\${fmt}" ]] || printf 404 ;;
  */mindstone/librechat.yaml) cp "${FIXTURES}/librechat.yaml" "\${out}" ;;
  */mindstone/.env.example) cp "${FIXTURES}/env.example" "\${out}" ;;
  http://127.0.0.1:*) exit 0 ;;
  *) exit 22 ;;
esac
EOF
cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"${CALLS}"
arg() { printf '%s' "$*" | sed -n "s/.*$1: '\([^']*\)'.*/\1/p"; }
case "$*" in
  info*) exit 0 ;;
  # What .env tells compose when the stack starts (#453: the updater's mode must be final by then).
  *" up -d "*) d="$(printf '%s\n' "$@" | awk 'p { print; exit } $0 == "--project-directory" { p = 1 }')"; grep '^MINDSTONE_UPDATER=' "${d}/.env" >"$(dirname "${CALLS}")/env-at-up" 2>/dev/null
    # A started stack has its volumes: what the installer reads to tell an upgrade from a first run (#453).
    : >"$(dirname "${CALLS}")/started-$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "${d}/.env" | tail -n 1)" ;;
  "volume inspect "*) v="${@: -1}"; [[ -e "$(dirname "${CALLS}")/started-${v%_gateway-runtime}" ]] || exit 1 ;;
  "compose version --short") echo "${STUB_COMPOSE_VERSION:-2.33.1}" ;;
  # The derive step (#394): the fixture Console has no signer's marker, so its image answers as an older Console does.
  *" run --rm --no-deps -T --entrypoint node console -") echo NO_SIGNER ;;
  # The gateway image just built (#394): this checkout's, which carries the verifier.
  *" run --rm --no-deps -T --entrypoint node gateway -") echo HAS_VERIFIER ;;
  # The installer's read of multiUser.enabled from the gateway volume (#394): never turned on in these installs.
  "run --rm -i --network none --entrypoint node "*) echo off ;;
  ps\ *) exit 0 ;;
  *mongosh*"findOne({ email:"*)
    role="$(awk -v e="$(arg email "$*")" '$1 == e { print $3 }' "${USERS_DB}")"
    echo "OK:${role:-none}" ;;
  *mongosh*"countDocuments({})"*) echo "OK:$(wc -l <"${USERS_DB}" | tr -d ' ')" ;;
  *mongosh*"countDocuments({ username:"*) echo "OK:$(awk -v u="$(arg username "$*")" '$2 == u' "${USERS_DB}" | wc -l | tr -d ' ')" ;;
  *mongosh*"updateOne({ email:"*)
    if [[ ! -e "${NO_PROMOTE}" ]]; then
      e="$(arg email "$*")"
      awk -v e="${e}" '$1 == e { $3 = "ADMIN" } { print }' "${USERS_DB}" >"${USERS_DB}.tmp" && mv "${USERS_DB}.tmp" "${USERS_DB}"
    fi
    echo "OK:1" ;;
  *" exec -T console npm run --silent create-user -- "*)
    IFS= read -r password
    [[ ${#password} -ge 8 ]] || { echo "Error: password too short"; exit 1; }
    args="$*"
    set -- ${args##*create-user -- }
    role=USER; [[ -s "${USERS_DB}" ]] || role=ADMIN
    echo "$1 $3 ${role}" >>"${USERS_DB}"
    echo "User created successfully!" ;;
esac
exit 0
EOF
# The Console's repository (#174): a local one standing in for GitHub, with main and a tag at a
# second commit. The git stub sends the Console's GitHub URL there and records every call.
FAKE_CONSOLE="${TMP_DIR}/fake-console"
git init -q -b main "${FAKE_CONSOLE}"
mkdir -p "${FAKE_CONSOLE}/mindstone"
printf 'FROM scratch\n' >"${FAKE_CONSOLE}/Dockerfile"
printf 'version: 1.2.8\n# from the clone, at main\n' >"${FAKE_CONSOLE}/mindstone/librechat.yaml"
cp "${FIXTURES}/env.example" "${FAKE_CONSOLE}/mindstone/.env.example"
fgit() { git -C "${FAKE_CONSOLE}" -c user.name=smoke -c user.email=smoke@example.com "$@"; }
fgit add -A && fgit commit -q -m one
MAIN_SHA="$(fgit rev-parse HEAD)"
printf 'second\n' >"${FAKE_CONSOLE}/second.txt"
printf 'version: 1.2.8\n# from the clone, at the tag\n' >"${FAKE_CONSOLE}/mindstone/librechat.yaml"
fgit add -A && fgit commit -q -m two && fgit tag v-smoke
TAG_SHA="$(fgit rev-parse HEAD)"
fgit reset -q --hard "${MAIN_SHA}"
fgit config uploadpack.allowAnySHA1InWant true
CLONE_YAML_MAIN="$(printf 'version: 1.2.8\n# from the clone, at main')"
# MindStone-Agent's repository (#461), for the installer's ls-remote: main, and an annotated release
# tag at an earlier commit.
FAKE_MSA="${TMP_DIR}/fake-msa"
git init -q -b main "${FAKE_MSA}"
mgit() { git -C "${FAKE_MSA}" -c user.name=smoke -c user.email=smoke@example.com "$@"; }
printf 'one\n' >"${FAKE_MSA}/f" && mgit add -A && mgit commit -q -m one && mgit tag -a v9.9.9 -m "release v9.9.9"
MSA_TAG_SHA="$(mgit rev-parse HEAD)"
printf 'two\n' >"${FAKE_MSA}/f" && mgit commit -q -am two
MSA_MAIN_SHA="$(mgit rev-parse HEAD)"
REAL_GIT="$(command -v git)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'echo "git $*" >>"%s"\n' "${CALLS}"
  printf 'args=()\n'
  printf 'for a in "$@"; do [[ "${a}" == "https://github.com/MindStone-Agent/mindstone-console.git" ]] && a="file://%s"; [[ "${a}" == "https://github.com/MindStone-Agent/MindStone-Agent.git" ]] && a="file://%s"; args+=("${a}"); done\n' "${FAKE_CONSOLE}" "${FAKE_MSA}"
  printf 'exec "%s" "${args[@]}"\n' "${REAL_GIT}"
} >"${STUB}/git"
# The host updater is on by default (#453): every installer run here gets a scratch HOME, so a launchd agent
# or systemd unit is written there, and launchctl, systemctl and loginctl only record what they're asked.
# loginctl answers Linger from ${LINGER_STATE} ("no" unless enable-linger has been allowed, LINGER_ALLOW=1).
export HOME="${TMP_DIR}/home/run" JOBS_LOG="${TMP_DIR}/jobs.log" LINGER_STATE="${TMP_DIR}/linger" LAUNCHD_LOADED="${TMP_DIR}/launchd-loaded"
unset XDG_CONFIG_HOME  # the installer's per-user records go under the scratch HOME, never the real config folder
mkdir -p "${HOME}"
cat >"${STUB}/launchctl" <<'SH'
#!/usr/bin/env bash
# What launchd has loaded is kept in ${LAUNCHD_LOADED}, one label per line (#453 review 3).
echo "launchctl $*" >>"${JOBS_LOG}"
touch "${LAUNCHD_LOADED}"
case "$1" in
  bootstrap) [[ "${LAUNCHCTL_FAIL:-0}" != 1 ]] || exit 1; basename "$3" .plist >>"${LAUNCHD_LOADED}" ;;
  bootout) l="${2##*/}"; [[ "${BOOTOUT_FAIL:-0}" != 1 ]] || exit 5; grep -qx "${l}" "${LAUNCHD_LOADED}" || exit 3; grep -vx "${l}" "${LAUNCHD_LOADED}" >"${LAUNCHD_LOADED}.t"; mv "${LAUNCHD_LOADED}.t" "${LAUNCHD_LOADED}" ;;
  print) grep -qx "${2##*/}" "${LAUNCHD_LOADED}" ;;
esac
SH
printf '#!/usr/bin/env bash\necho "systemctl $*" >>"${JOBS_LOG}"\n[[ "${SYSTEMD_USER:-1}" == 1 ]] || exit 1\n' >"${STUB}/systemctl"
cat >"${STUB}/loginctl" <<'SH'
#!/usr/bin/env bash
echo "loginctl $*" >>"${JOBS_LOG}"
case " $* " in
  *" show-user "*) cat "${LINGER_STATE}" 2>/dev/null || echo no ;;
  *" enable-linger "*) [[ "${LINGER_ALLOW:-0}" == 1 ]] && echo yes >"${LINGER_STATE}" ;;
esac
SH
REAL_UNAME="$(command -v uname)"
printf '#!/usr/bin/env bash\nif [[ "$1" == "-s" ]]; then echo "${UNAME_S:-Darwin}"; else exec "%s" "$@"; fi\n' "${REAL_UNAME}" >"${STUB}/uname"
chmod +x "${STUB}/curl" "${STUB}/docker" "${STUB}/git" "${STUB}/launchctl" "${STUB}/systemctl" "${STUB}/loginctl" "${STUB}/uname"

# Every run here passes --no-agent-sandboxes (#396, plan v2.2 2.24): this smoke is about the installer on the shared
# stack, and per-agent sandboxes have their own smoke (smoke-agent-sandbox-install.sh). --uninstall takes no such flag.
# The calling shell's generic variables must not be adopted (#173 review, 5).
run_installer() {
  local dir="$1"
  shift
  PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 \
    COMPOSE_PROJECT_NAME=other-project COMPOSE_PROFILES=ollama OLLAMA_BASE_URL=http://localhost:11434 \
    MINDSTONE_PROJECT=smoketest bash ./install-stack.sh --dir "${dir}" --no-agent-sandboxes "$@" </dev/null
}
INSTALL="${TMP_DIR}/install"
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "${INSTALL}/$1"; }
creates() { grep -c "create-user" "${CALLS}" 2>/dev/null || true; }

first_out="$(run_installer "${INSTALL}" --admin-email Owner@Example.com 2>&1)"
check "a first install doesn't claim to have upgraded anything (#453)" '[[ "${first_out}" != *"Upgrading turned on"* ]]'
check "prints the Console address" '[[ "${first_out}" == *"Open http://localhost:27990"* ]]'
check "prints the password file, not the password" '[[ "${first_out}" == *"${INSTALL}/admin-password"* ]]'
check "install dir is 700 and carries the marker" '[[ "$(mode "${INSTALL}")" == 700 && -f "${INSTALL}/.mindstone-stack" ]]'
for f in .env gateway.env console.env admin-password; do
  check "${f} is 600" '[[ "$(mode "${INSTALL}/${f}")" == 600 ]]'
done
check "console.env has its 7 secrets" '[[ "$(grep -cE "^(CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=.+" "${INSTALL}/console.env")" == 7 ]]'
check "search.env is 600 and holds console.env's search key" '[[ "$(mode "${INSTALL}/search.env")" == 600 && -n "$(value search.env MEILI_MASTER_KEY)" && "$(value search.env MEILI_MASTER_KEY)" == "$(value console.env MEILI_MASTER_KEY)" ]]'
check "nobody deletes their own account by default (console #160)" '[[ "$(value console.env ALLOW_ACCOUNT_DELETION)" == false ]]'
check "one gateway token in both files" '[[ "$(value gateway.env MINDSTONE_AGENT_GATEWAY_TOKEN)" == "$(value console.env MINDSTONE_GATEWAY_TOKEN)" ]]'
check "the gateway gets only the admin digest" '[[ "$(value gateway.env MINDSTONE_ADMIN_TOKEN_SHA256)" == "$(printf %s "$(value console.env MINDSTONE_ADMIN_TOKEN)" | sha)" ]] && ! grep -q "^MINDSTONE_ADMIN_TOKEN=" "${INSTALL}/gateway.env"'
check "the Console reaches the gateway on the stack network" '[[ "$(value console.env MINDSTONE_GATEWAY_URL)" == "http://gateway:19789/v1" ]]'
check ".env names the project and ports" '[[ "$(value .env COMPOSE_PROJECT_NAME)" == smoketest && "$(value .env CONSOLE_PORT)" == 27990 && "$(value .env MINDSTONE_GATEWAY_PORT)" == 27991 ]]'
check "the shell's COMPOSE_PROFILES and OLLAMA_BASE_URL aren't adopted" '! grep -q "^COMPOSE_PROFILES=" "${INSTALL}/.env" && [[ "$(value .env OLLAMA_BASE_URL)" == "http://host.docker.internal:11434/v1" ]]'
check "compose runs without the shell's COMPOSE_* (stub saw the install's project dir)" 'grep -q -- "--project-directory ${INSTALL}" "${CALLS}"'
leaks=0
for key in CREDS_KEY CREDS_IV JWT_SECRET JWT_REFRESH_SECRET MINDSTONE_GATEWAY_TOKEN MINDSTONE_ADMIN_TOKEN MEILI_MASTER_KEY; do
  secret="$(value console.env "${key}")"
  [[ "${first_out}" != *"${secret}"* ]] || leaks=$((leaks + 1))
done
[[ "${first_out}" != *"$(head -n 1 "${INSTALL}/admin-password")"* ]] || leaks=$((leaks + 1))
check "no secret in the installer's output (${leaks} found)" '[[ "${leaks}" == 0 ]]'
check "the install makes data/images for the Console's chat images" '[[ -d "${INSTALL}/data/images" ]]'
check "the stack was built and started: build, then up (#394: the Console's key is read in between)" 'grep -qE " build$" "${CALLS}" && grep -q "up -d --remove-orphans" "${CALLS}" && ! grep -q "up -d --build" "${CALLS}"'
# #174: the Console is a shallow clone at its ref, in the install folder, and the build context.
check "the Console is cloned at main, shallow, into console-src" 'grep -q "fetch -q --depth 1 --no-tags https://github.com/MindStone-Agent/mindstone-console.git main" "${CALLS}" && [[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" ]]'
check ".env builds the Console from the clone and records its commit" '[[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" && "$(value .env CONSOLE_COMMIT)" == "${MAIN_SHA}" ]]'
check "MindStone-Agent's ref is pinned to the commit main is at, and the ref as given is kept (#461)" '[[ "$(value .env MINDSTONE_REF)" == "${MSA_MAIN_SHA}" && "$(value .env MINDSTONE_REF_NAME)" == main ]]'
check "the Console's ref is the commit its clone is at, and the ref as given is kept (#461)" '[[ "$(value .env CONSOLE_REF)" == "${MAIN_SHA}" && "$(value .env CONSOLE_REF_NAME)" == main ]]'
check "the stack's files come from GitHub at that commit (#461)" 'grep -qx "curl https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/${MSA_MAIN_SHA}/deploy/docker/compose.yml" "${CALLS}"'
check "the output names the ref and its commit (#461)" '[[ "${first_out}" == *"github.com/MindStone-Agent/MindStone-Agent at main (commit ${MSA_MAIN_SHA})"* ]]'
check "an install from GitHub (the Console as its clone) isn't a local source (#375)" '[[ "$(value .env MINDSTONE_LOCAL_SOURCE)" == "0" ]]'
check "the Console's files come from the clone (not GitHub's raw files), and no half-made clone is left" '[[ "$(cat "${INSTALL}/librechat.yaml")" == "${CLONE_YAML_MAIN}" ]] && ! cmp -s "${INSTALL}/librechat.yaml" "${FIXTURES}/librechat.yaml" && [[ ! -e "${INSTALL}/console-src.new" ]]'
check "the output says where the Console is built from, and its commit" '[[ "${first_out}" == *"a shallow clone in ${INSTALL}/console-src, built there"* && "${first_out}" == *"commit ${MAIN_SHA}"* ]]'
check "the admin was created once, lowercased, with its local part as username" '[[ "$(creates)" == 1 ]] && grep -q "create-user -- owner@example.com Admin owner --email-verified=true" "${CALLS}"'

sums_before="$(cat "${INSTALL}/gateway.env" "${INSTALL}/console.env" "${INSTALL}/admin-password" | sha)"
second_out="$(run_installer "${INSTALL}" 2>&1)"
sums_after="$(cat "${INSTALL}/gateway.env" "${INSTALL}/console.env" "${INSTALL}/admin-password" | sha)"
check "a re-run keeps every secret" '[[ "${sums_before}" == "${sums_after}" ]]'
check "a re-run doesn't create the admin again" '[[ "$(creates)" == 1 ]] && [[ "${second_out}" == *"set up by an earlier run"* ]]'
# A re-run clones again at the ref it is given: a tag, then a full commit.
tag_out="$(run_installer "${INSTALL}" --console-ref v-smoke 2>&1)"
check "a re-run at a tag clones the Console again at that tag, files and all" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${TAG_SHA}" && "$(value .env CONSOLE_COMMIT)" == "${TAG_SHA}" && "$(value .env CONSOLE_REF)" == "${TAG_SHA}" && "$(value .env CONSOLE_REF_NAME)" == v-smoke && -f "${INSTALL}/console-src/second.txt" ]] && grep -q "at the tag" "${INSTALL}/librechat.yaml"'
sha_out="$(run_installer "${INSTALL}" --console-ref "${MAIN_SHA}" 2>&1)"
check "a full commit works as the ref" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" && ! -e "${INSTALL}/console-src/second.txt" ]]'
for bad_ref in "-upload-pack" "main..v-smoke" "main/" "a//b" "x.lock" "pull/9/head" "refs/pull/9/head"; do
  bad_out="$(run_installer "${INSTALL}" --console-ref "${bad_ref}" 2>&1 || true)"
  check "the ref ${bad_ref} is refused before anything is fetched" '[[ "${bad_out}" == *"Not a git ref"* ]] && ! grep "^git .*fetch" "${CALLS}" | grep -qF -- "${bad_ref}"'
done
missing_out="$(run_installer "${INSTALL}" --console-ref no-such-branch 2>&1 || true)"
check "a ref the repository doesn't have fails clearly, before anything is fetched, and keeps the last clone" '[[ "${missing_out}" == *"No release tag or branch no-such-branch of the MindStone Console on github.com/MindStone-Agent/mindstone-console. Give a release, as in --console-ref v0.2.4-beta"* && "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" && ! -e "${INSTALL}/console-src.new" ]]'
# An install by hand clears the host updater's finished status and its pause after a refusal (#461), so the
# Updates card shows no stale refusal and the Admin can ask at once. A run under way is left alone, and so is
# everything while the updater holds its lock.
printf '{"state": "refused", "version": "9.9.9", "error": "the installed version can\x27t be determined (.env pins no commit)"}\n' >"${INSTALL}/data/update-status/status.json"
printf '{"outcome": "refused"}\n' >"${INSTALL}/data/update-status/history.jsonl"
mkdir -p "${INSTALL}/updater" && date +%s >"${INSTALL}/updater/last-refused"
run_installer "${INSTALL}" >/dev/null 2>&1
check "an install by hand clears a finished updater status and the pause, and keeps the history (#461)" '[[ ! -e "${INSTALL}/data/update-status/status.json" && ! -e "${INSTALL}/updater/last-refused" && -s "${INSTALL}/data/update-status/history.jsonl" ]]'
printf '{"state": "refused", "version": "9.9.9"}\n' >"${INSTALL}/data/update-status/status.json"
mkdir "${INSTALL}/updater/.lock" && date +%s >"${INSTALL}/updater/last-refused"
run_installer "${INSTALL}" >/dev/null 2>&1
check "while the updater holds its lock, an install by hand leaves its status and its pause alone (#461)" 'grep -q "\"refused\"" "${INSTALL}/data/update-status/status.json" && [[ -f "${INSTALL}/updater/last-refused" ]]'
rmdir "${INSTALL}/updater/.lock" && rm -f "${INSTALL}/updater/last-refused"
printf '{"state": "running", "version": "9.9.9"}\n' >"${INSTALL}/data/update-status/status.json"
run_installer "${INSTALL}" >/dev/null 2>&1
check "an install by hand leaves an updater run under way alone (#461)" 'grep -q "\"running\"" "${INSTALL}/data/update-status/status.json"'
rm -f "${INSTALL}/data/update-status/status.json" "${INSTALL}/data/update-status/history.jsonl"
# The #461 review's cases: a new MindStone-Agent ref with a Console ref GitHub doesn't have, a tag or branch
# (looked up before anything is written) or a full commit (which only the clone can check). Either way .env
# never names a release this run didn't install.
msa_before="$(value .env MINDSTONE_REF)"; msa_name_before="$(value .env MINDSTONE_REF_NAME)"
both_out="$(run_installer "${INSTALL}" --ref v9.9.9 --console-ref no-such-branch 2>&1 || true)"
check "a bad Console ref with a new --ref leaves MindStone-Agent's ref in .env as it was (#461)" '[[ "${both_out}" == *"No release tag or branch no-such-branch of the MindStone Console"* && "$(value .env MINDSTONE_REF)" == "${msa_before}" && "$(value .env MINDSTONE_REF_NAME)" == "${msa_name_before}" ]]'
commit_out="$(run_installer "${INSTALL}" --ref v9.9.9 --console-ref 0123456789abcdef0123456789abcdef01234567 2>&1 || true)"
check "a full Console commit GitHub doesn't have, with a new --ref, leaves MindStone-Agent's ref in .env as it was (#461)" '[[ "${commit_out}" == *"could not be fetched"* && "$(value .env MINDSTONE_REF)" == "${msa_before}" && "$(value .env MINDSTONE_REF_NAME)" == "${msa_name_before}" ]]'
check "a refused or failed ref is not kept in .env: the last good one is" '[[ "$(value .env CONSOLE_REF)" == "${MAIN_SHA}" && "$(value .env CONSOLE_REF_NAME)" == "${MAIN_SHA}" ]]'
# #461: MindStone-Agent's ref pinned to its commit. A release tag (annotated) is the commit it tags; a
# bare re-run follows the ref as given; a ref GitHub doesn't have fails before .env changes.
run_installer "${INSTALL}" --ref v9.9.9 >/dev/null 2>&1
check "a release tag is pinned to the commit it tags, not the tag object (#461)" '[[ "$(value .env MINDSTONE_REF)" == "${MSA_TAG_SHA}" && "$(value .env MINDSTONE_REF_NAME)" == v9.9.9 ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
check "a bare re-run stays on the tag's commit (#461)" '[[ "$(value .env MINDSTONE_REF)" == "${MSA_TAG_SHA}" && "$(value .env MINDSTONE_REF_NAME)" == v9.9.9 ]]'
nosuch_out="$(run_installer "${INSTALL}" --ref v0.0.0-nope 2>&1 || true)"
check "a ref MindStone-Agent doesn't have fails clearly, and .env keeps the last good one (#461)" '[[ "${nosuch_out}" == *"No release tag or branch v0.0.0-nope of MindStone-Agent on github.com/MindStone-Agent/MindStone-Agent. Give a release, as in --ref v0.3.5-beta"* && "$(value .env MINDSTONE_REF)" == "${MSA_TAG_SHA}" && "$(value .env MINDSTONE_REF_NAME)" == v9.9.9 ]]'
run_installer "${INSTALL}" --ref main >/dev/null 2>&1
mgit commit -q --allow-empty -m three; MSA_MAIN_SHA2="$(mgit rev-parse HEAD)"
run_installer "${INSTALL}" >/dev/null 2>&1
check "a bare re-run of a branch install follows the branch (#461)" '[[ "$(value .env MINDSTONE_REF)" == "${MSA_MAIN_SHA2}" && "$(value .env MINDSTONE_REF_NAME)" == main ]]'
# An install made before #461: tags in .env, no names. A bare re-run pins both to their commits.
sed -i.bak -e "s/^MINDSTONE_REF=.*/MINDSTONE_REF=v9.9.9/" -e "s/^CONSOLE_REF=.*/CONSOLE_REF=v-smoke/" -e "/^MINDSTONE_REF_NAME=/d" -e "/^CONSOLE_REF_NAME=/d" "${INSTALL}/.env" && rm -f "${INSTALL}/.env.bak"
run_installer "${INSTALL}" >/dev/null 2>&1
check "a bare re-run of an install from before #461 pins its tags to their commits (#461)" '[[ "$(value .env MINDSTONE_REF)" == "${MSA_TAG_SHA}" && "$(value .env MINDSTONE_REF_NAME)" == v9.9.9 && "$(value .env CONSOLE_REF)" == "${TAG_SHA}" && "$(value .env CONSOLE_REF_NAME)" == v-smoke ]]'
run_installer "${INSTALL}" --ref main --console-ref "${MAIN_SHA}" >/dev/null 2>&1

# A first install that stopped early (a Console commit GitHub doesn't have) leaves a .env but never started the
# stack: the next run is a first install too, not an upgrade (#453 review 2).
FRESH="${TMP_DIR}/fresh-after-fail"
fresh_install() { PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 MINDSTONE_PROJECT=freshproj bash ./install-stack.sh --dir "${FRESH}" --no-agent-sandboxes "$@" </dev/null; }
fresh_install --console-ref 0123456789abcdef0123456789abcdef01234567 >/dev/null 2>&1 || true
fresh_out="$(fresh_install 2>&1)"
check "a run after a first install that stopped early doesn't claim an upgrade (#453 review 2)" '[[ -s "${FRESH}/.env" && "${fresh_out}" != *"Upgrading turned on"* ]]'
# An explicit --with-updater that launchd won't load stops the run after the stack is up, before the admin account;
# running it again once launchd can load it finishes the install, admin included (#453 review 4).
EXPL="${TMP_DIR}/explicit-fail"
expl_rc=0
PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 MINDSTONE_PROJECT=explproj LAUNCHCTL_FAIL=1 \
  bash ./install-stack.sh --dir "${EXPL}" --no-agent-sandboxes --with-updater --admin-email explicit-fail@example.com </dev/null >/dev/null 2>&1 || expl_rc=$?
check "an explicit --with-updater that won't load fails, after the stack started (#453 review 4)" '[[ "${expl_rc}" != 0 && -e "${TMP_DIR}/started-explproj" ]]'
check "and what it leaves in effect is unavailable, the choice kept and no plist left (#453 review 5)" '[[ "$(sed -n "s/^MINDSTONE_UPDATER=//p" "${EXPL}/.env")" == unavailable && "$(sed -n "s/^MINDSTONE_UPDATER_CHOSEN=//p" "${EXPL}/.env")" == on && ! -e "${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-explproj.plist" ]]'
expl_again="$(PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 MINDSTONE_PROJECT=explproj \
  bash ./install-stack.sh --dir "${EXPL}" --no-agent-sandboxes --with-updater --admin-email explicit-fail@example.com </dev/null 2>&1)"
check "and running it again once launchd can load it finishes the install, admin and password pointer included (#453 review 4)" '[[ -f "${EXPL}/.admin-created" && "${expl_again}" == *"${EXPL}/admin-password"* && "$(sed -n "s/^MINDSTONE_UPDATER=//p" "${EXPL}/.env")" == on ]]'
# The same failure, then a run again without the flag that still can't load it: never taken for one that was on.
EXPL2="${TMP_DIR}/explicit-fail-noflag"
PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 MINDSTONE_PROJECT=explproj2 LAUNCHCTL_FAIL=1 \
  bash ./install-stack.sh --dir "${EXPL2}" --no-agent-sandboxes --with-updater --admin-email explicit-fail2@example.com </dev/null >/dev/null 2>&1 || true
expl_noflag="$(PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 MINDSTONE_PROJECT=explproj2 LAUNCHCTL_FAIL=1 \
  bash ./install-stack.sh --dir "${EXPL2}" --no-agent-sandboxes --admin-email explicit-fail2@example.com </dev/null 2>&1)" || true
check "a run again without the flag, still unable to load it, doesn't call it left as it was: unavailable (#453 review 5)" '[[ "$(sed -n "s/^MINDSTONE_UPDATER=//p" "${EXPL2}/.env")" == unavailable && "${expl_noflag}" != *"left as it was"* && "${expl_noflag}" == *"launchd or systemd didn'"'"'t load it"* && -f "${EXPL2}/.admin-created" ]]'
# --- #453: the host updater is on by default. MINDSTONE_UPDATER_CHOSEN is the choice (on/off), MINDSTONE_UPDATER
# what is in effect (on/off/unavailable). Never chose: on; an old off or no key, upgraded: on, and the summary says so.
default_out="$(run_installer "${INSTALL}" 2>&1)"
check "by default the host updater is on, with no choice recorded (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == on ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env" && [[ -x "${INSTALL}/updater/mindstone-updater.sh" ]] && grep -q "launchctl bootstrap" "${JOBS_LOG}"'
check "the summary says the updater acts only when an Admin presses Update (#453)" '[[ "${default_out}" == *"The host"*"updater acts only when an Admin presses Update there."* ]]'
check "a re-run that was already on doesn't say it turned it on (#453)" '[[ "${default_out}" != *"Upgrading turned on"* ]]'
check "compose passes MINDSTONE_UPDATER to the gateway (#453)" 'grep -q "MINDSTONE_UPDATER: \${MINDSTONE_UPDATER:-}" "${INSTALL}/compose.yml"'
# --without-updater: off, the choice recorded and kept; its job and heartbeat taken out.
mkdir -p "${INSTALL}/data/update-status" && printf '{"lastSeen":"x"}\n' >"${INSTALL}/data/update-status/updater.json"
off_out="$(run_installer "${INSTALL}" --without-updater 2>&1)"
check "--without-updater turns it off and records the choice (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == off && "$(value .env MINDSTONE_UPDATER_CHOSEN)" == off ]] && [[ "${off_out}" == *"the host updater is off (--without-updater)"* ]]'
check "--without-updater takes out the updater's heartbeat, so the gateway never sees a fresh one (#453)" '[[ ! -e "${INSTALL}/data/update-status/updater.json" ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
check "a bare re-run keeps the choice: still off (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == off && "$(value .env MINDSTONE_UPDATER_CHOSEN)" == off ]]'
# An install an installer from 0.3.6-beta or earlier made without --with-updater: off, no choice recorded.
sed -i.bak -e "/^MINDSTONE_UPDATER_CHOSEN=/d" "${INSTALL}/.env" && rm -f "${INSTALL}/.env.bak"
upgraded_out="$(run_installer "${INSTALL}" 2>&1)"
check "an old off with no choice recorded counts as never chose: an upgrade turns it on and says so (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == on ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env" && [[ "${upgraded_out}" == *"Upgrading turned on the host updater, which only acts when an Admin presses"*"Update. To keep it off, run the installer with --without-updater."* ]]'
second_out="$(run_installer "${INSTALL}" 2>&1)"
check "the next run on that install: still on, still no choice, and it doesn't claim to turn it on again (#453, Gauge)" '[[ "$(value .env MINDSTONE_UPDATER)" == on ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env" && [[ "${second_out}" != *"Upgrading turned on"* ]]'
# An install from an installer that never wrote the key (v0.2.0-beta and earlier): the same, said the same way.
sed -i.bak -e "/^MINDSTONE_UPDATER=/d" -e "/^MINDSTONE_UPDATER_CHOSEN=/d" "${INSTALL}/.env" && rm -f "${INSTALL}/.env.bak"
nokey_out="$(run_installer "${INSTALL}" 2>&1)"
check "an install that never had the key, upgraded: on, and the summary says so (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && "${nokey_out}" == *"Upgrading turned on the host updater"* ]]'
# A machine (or a shell) that can't run it. An updater already on is left exactly as it was; an explicit
# --with-updater fails; one that wasn't on is unavailable, with the reason.
: >"${JOBS_LOG}"
left_out="$(UNAME_S=FreeBSD run_installer "${INSTALL}" 2>&1)"
check "an updater already on is left as it was when this run can't check it (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && -f "${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-smoketest.plist" ]] && ! grep -q "launchctl bootout" "${JOBS_LOG}" && [[ "${left_out}" == *"the host updater is left as it was: this run couldn'"'"'t check it (it runs on macOS and Linux only)"* ]]'
run_installer "${INSTALL}" --with-updater >/dev/null 2>&1
left_chosen_out="$(UNAME_S=Linux SYSTEMD_USER=0 run_installer "${INSTALL}" 2>&1)"
check "a chosen updater is never turned off by a run without the user's session (#453 review)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && "$(value .env MINDSTONE_UPDATER_CHOSEN)" == on && "${left_chosen_out}" == *"left as it was"* ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
check "and the next normal run keeps it on, as chosen (#453 review)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && "$(value .env MINDSTONE_UPDATER_CHOSEN)" == on ]]'
explicit_out="$(UNAME_S=FreeBSD run_installer "${INSTALL}" --with-updater 2>&1 || true)"
check "where it can't run, an explicit --with-updater fails (#453)" '[[ "${explicit_out}" == *"--with-updater: it runs on macOS and Linux only."* ]]'
sed -i.bak -e "s/^MINDSTONE_UPDATER=.*/MINDSTONE_UPDATER=off/" -e "/^MINDSTONE_UPDATER_CHOSEN=/d" "${INSTALL}/.env" && rm -f "${INSTALL}/.env.bak"
unavailable_out="$(UNAME_S=Linux SYSTEMD_USER=0 run_installer "${INSTALL}" 2>&1)"
check "an updater that wasn't on, where it can't run: unavailable, with the reason, no choice recorded (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == unavailable ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env" && [[ "${unavailable_out}" == *"the host updater isn'"'"'t installed: it needs a systemd user session (systemctl --user)"* ]]'
# launchd won't load it (an install over SSH with no GUI session): unavailable, and its plist taken out.
# A Mac where the updater was never loaded (the runs above switched the stub's system: clear what they left).
rm -f "${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-smoketest.plist"; : >"${LAUNCHD_LOADED}"
launchd_out="$(LAUNCHCTL_FAIL=1 run_installer "${INSTALL}" 2>&1)"
check "when launchd won't load it, the default is unavailable and leaves no plist behind (#453 review)" '[[ "$(value .env MINDSTONE_UPDATER)" == unavailable && ! -e "${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-smoketest.plist" && "${launchd_out}" == *"launchd or systemd didn'"'"'t load it"* ]]'
check "and the gateway is recreated, so it reports unavailable (#453 review)" 'grep -q "up -d --no-deps gateway" "${CALLS}"'
run_installer "${INSTALL}" >/dev/null 2>&1
check "a later run on a machine that can run it turns it on (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == on ]]'
# A loaded job with the same plist is left alone: no unload, no load (#453 review 3).
: >"${JOBS_LOG}"
run_installer "${INSTALL}" >/dev/null 2>&1
check "a loaded updater job with an unchanged plist isn't unloaded or loaded again (#453 review 3)" '! grep -qE "launchctl (bootout|bootstrap)" "${JOBS_LOG}"'
# An updater that is on but not loaded, and launchd won't load it from this session (SSH, su, cron): left as it was.
grep -vx com.mindstone.mindstone-updater-smoketest "${LAUNCHD_LOADED}" >"${LAUNCHD_LOADED}.t" || true; mv "${LAUNCHD_LOADED}.t" "${LAUNCHD_LOADED}"
left_load_out="$(LAUNCHCTL_FAIL=1 run_installer "${INSTALL}" 2>&1)"
check "an updater already on is left as it was when launchd won't load it from this session (#453 review 2)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && -f "${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-smoketest.plist" && "${left_load_out}" == *"left as it was: this run couldn'"'"'t check it (launchd or systemd didn'"'"'t load it from this session)"* ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
# A loaded job whose plist changed is unloaded to load the new one; when that load fails, the summary says it
# is unloaded until the user's next login, not that it was left as it was (#453 review 3).
printf '<!-- older -->\n' >>"${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-smoketest.plist"
booted_out="$(LAUNCHCTL_FAIL=1 run_installer "${INSTALL}" 2>&1)"
check "an updater unloaded to load a new plist, and not loaded again: the summary says when it loads (#453 review 3)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && "${booted_out}" == *"the host updater is on, but launchd unloaded it to load the new one and couldn'"'"'t load it again from this session; it loads again at $(id -un)'"'"'s next login"* && "${booted_out}" != *"left as it was"* ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
# The unload itself fails (the old job stays loaded), then the load: that is left as it was, not unloaded.
printf '<!-- older -->\n' >>"${HOME}/Library/LaunchAgents/com.mindstone.mindstone-updater-smoketest.plist"
stuck_out="$(BOOTOUT_FAIL=1 LAUNCHCTL_FAIL=1 run_installer "${INSTALL}" 2>&1)"
check "when launchd won't even unload the old job, the summary says left as it was, not unloaded (#453 review 4)" '[[ "${stuck_out}" == *"left as it was: this run couldn'"'"'t check it (launchd or systemd didn'"'"'t load it from this session)"* && "${stuck_out}" != *"loads again at"* ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
# Linux: lingering turned on when allowed, said so; turned off by the user later, never turned on again.
: >"${JOBS_LOG}"; rm -f "${LINGER_STATE}"
nolinger_out="$(UNAME_S=Linux run_installer "${INSTALL}" 2>&1)"
check "Linux, lingering not allowed: on, and the summary says it runs only while logged in, with the fix (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && -f "${HOME}/.config/systemd/user/mindstone-updater-smoketest.timer" ]] && [[ "${nolinger_out}" == *"runs only while $(id -un) is logged in"*"sudo loginctl enable-linger $(id -un)"* ]] && grep -q "loginctl --no-ask-password enable-linger" "${JOBS_LOG}"'
linger_out="$(UNAME_S=Linux LINGER_ALLOW=1 run_installer "${INSTALL}" 2>&1)"
check "Linux, lingering allowed: turned on, and the summary says so and how to undo it, recorded for this user (#453)" '[[ "${linger_out}" == *"Lingering is now on for $(id -un) (loginctl enable-linger)"*"loginctl disable-linger $(id -un)"* && -e "${HOME}/.config/mindstone/linger-set" ]]'
again_out="$(UNAME_S=Linux run_installer "${INSTALL}" 2>&1)"
check "Linux, lingering already on: nothing said about it (#453)" '[[ "${again_out}" != *"Lingering is now on"* && "${again_out}" != *"runs only while"* ]]'
rm -f "${LINGER_STATE}"; : >"${JOBS_LOG}"
declined_out="$(UNAME_S=Linux LINGER_ALLOW=1 run_installer "${INSTALL}" 2>&1)"
check "Linux, lingering turned off by the user after a run turned it on: left off, never turned on again (#453 review)" '! grep -q "enable-linger" "${JOBS_LOG}" && [[ "${declined_out}" == *"runs only while $(id -un) is logged in"* ]]'
rm -f "${LINGER_STATE}"
# The summary's update and uninstall commands are the installed release's own installer, never main's.
tag_out="$(run_installer "${INSTALL}" --ref v9.9.9 --console-ref v-smoke 2>&1)"
check "a release install's summary gives that release's pinned installer, never main's (#453)" '[[ "${tag_out}" == *"curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/v9.9.9/install-stack.sh | bash -s -- --dir \"${INSTALL}\" --ref v9.9.9 --console-ref v-smoke"* && "${tag_out}" == *"Uninstall:  curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/v9.9.9/install-stack.sh"* && "${tag_out}" != *"/main/install-stack.sh"* ]]'
# After an update from the Console the saved name is the commit it installed: that's a release, not a branch.
commit_out="$(run_installer "${INSTALL}" --ref "${MSA_TAG_SHA}" --console-ref "${TAG_SHA}" 2>&1)"
check "a commit-named install (as the updater leaves it) gets the release text, not 'follows', and a pinned command (#453 review)" '[[ "${commit_out}" == *"a newer release: the Update button"* && "${commit_out}" == *"--ref ${MSA_TAG_SHA} --console-ref ${TAG_SHA}"* && "${commit_out}" != *"not a release"* ]]'
main_out="$(run_installer "${INSTALL}" --ref main --console-ref "${MAIN_SHA}" 2>&1)"
check "a branch install's summary says it follows the branch, and pins its uninstall to the commit (#453)" '[[ "${main_out}" == *"this install follows main, not a release"* && "${main_out}" == *"Uninstall:  curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/$(value .env MINDSTONE_REF)/install-stack.sh"* && "${main_out}" != *"/main/install-stack.sh"* ]]'
# --ref with ".." would point the raw downloads at another repository: refused, and not kept.
dotdot_out="$(run_installer "${INSTALL}" --ref ../../attacker/evil/main 2>&1 || true)"
check "a --ref with .. is refused and not kept" '[[ "${dotdot_out}" == *"Not a git ref: ../../attacker/evil/main"* && "$(value .env MINDSTONE_REF)" != *..* ]]'
# The calling shell's git settings don't reach the clone: GIT_DIR, a URL rewrite, a hook.
VICTIM="${TMP_DIR}/victim"; git init -q "${VICTIM}"; victim_before="$(ls -A "${VICTIM}/.git" | sort | tr "\n" " ")"
env_out="$(GIT_DIR="${VICTIM}/.git" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file:///nonexistent/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/" run_installer "${INSTALL}" --console-ref v-smoke 2>&1 || true)"
check "GIT_DIR and a URL rewrite in the calling shell don't change the clone" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${TAG_SHA}" && "$(ls -A "${VICTIM}/.git" | sort | tr "\n" " ")" == "${victim_before}" ]]'
# An old clone that can't be removed fails the run; it is never kept under the new commit's name.
chmod 555 "${INSTALL}/console-src"
stuck_out="$(run_installer "${INSTALL}" --console-ref main 2>&1 || true)"
chmod 755 "${INSTALL}/console-src"
check "an old clone that can't be replaced fails the run, and the commit isn't claimed" '[[ "${stuck_out}" == *"could not be replaced"* && "$(value .env CONSOLE_COMMIT)" == "${TAG_SHA}" ]]'
# git that is only the macOS stub: a clear message, and --console-source needs no git.
STUB_NOGIT="${TMP_DIR}/bin-nogit"; mkdir -p "${STUB_NOGIT}"
printf '#!/usr/bin/env bash\necho "xcode-select: note: No developer tools were found" >&2\nexit 1\n' >"${STUB_NOGIT}/git"; chmod +x "${STUB_NOGIT}/git"
nogit_out="$(PATH="${STUB_NOGIT}:${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 MINDSTONE_PROJECT=smoketest bash ./install-stack.sh --dir "${INSTALL}" --no-agent-sandboxes --console-ref main </dev/null 2>&1 || true)"
check "without a working git, the install says git is required (and how to get it on macOS)" '[[ "${nogit_out}" == *"git is required"*"xcode-select --install"* ]]'
# An install folder whose path Compose would misread (" #", "$") is refused when the Console is cloned there.
hash_out="$(run_installer "${TMP_DIR}/ms #2" --admin-email owner@example.com 2>&1 || true)"
check "an install folder with a # in its path is refused" '[[ "${hash_out}" == *"may hold only letters, digits, spaces"* && ! -e "${TMP_DIR}/ms #2/.env" ]]'
run_installer "${INSTALL}" --console-ref main >/dev/null 2>&1

# An earlier install without the marker (before #173's review) is still adopted.
rm "${INSTALL}/.mindstone-stack"
check "an earlier stack install is adopted and marked" 'run_installer "${INSTALL}" >/dev/null 2>&1 && [[ -f "${INSTALL}/.mindstone-stack" ]]'

ollama_out="$(run_installer "${INSTALL}" --with-ollama 2>&1)"
check "--with-ollama turns the profile and in-stack address on" '[[ "$(value .env COMPOSE_PROFILES)" == ollama && "$(value .env OLLAMA_BASE_URL)" == "http://ollama:11434/v1" ]]'
check "--with-ollama says Ollama runs in the stack, and how to switch back" '[[ "${ollama_out}" == *"Ollama runs in the stack"* && "${ollama_out}" == *"--without-ollama"* && "${ollama_out}" != *"Ollama on this machine is reached"* ]]'
check "switching tells to change the provider address in Settings" '[[ "${ollama_out}" == *"change the Ollama provider"* ]]'
back_out="$(run_installer "${INSTALL}" --without-ollama 2>&1)"
check "--without-ollama goes back" '! grep -q "^COMPOSE_PROFILES=" "${INSTALL}/.env" && [[ "$(value .env OLLAMA_BASE_URL)" == "http://host.docker.internal:11434/v1" && "${back_out}" == *"Ollama is reached by the gateway as http://host.docker.internal"* ]]'
check "--without-ollama stops the in-stack Ollama" 'grep -q "rm --stop --force ollama" "${CALLS}"'
warn_out="$(run_installer "${INSTALL}" --ollama-url http://localhost:11434 2>&1)"
check "a loopback Ollama address and a missing /v1 are warned about" '[[ "${warn_out}" == *"is the container itself"* && "${warn_out}" == *"should end in /v1"* ]]'

# --source / --console-source: build a fork or private copy from local checkouts.
SRC_MSA="${TMP_DIR}/src/msa" SRC_CONSOLE="${TMP_DIR}/src/console"
mkdir -p "${SRC_MSA}/deploy/docker" "${SRC_CONSOLE}/mindstone"
: >"${SRC_MSA}/Dockerfile"; : >"${SRC_CONSOLE}/Dockerfile"
cp "${ROOT}/deploy/docker/compose.yml" "${SRC_MSA}/deploy/docker/compose.yml"
printf 'version: 1.2.8\n# from the local checkout\n' >"${SRC_CONSOLE}/mindstone/librechat.yaml"
cp "${FIXTURES}/env.example" "${SRC_CONSOLE}/mindstone/.env.example"
ROOT_PHYS="$(cd -P "${ROOT}" && pwd -P)"
phys_msa="$(cd -P "${SRC_MSA}" && pwd -P)" phys_console="$(cd -P "${SRC_CONSOLE}" && pwd -P)"
src_rc=0
src_out="$(run_installer "${INSTALL}" --source "${SRC_MSA}" --console-source "${SRC_CONSOLE}" 2>&1)" || src_rc=$?
check "an install from local checkouts leaves the host updater off, with no choice recorded: it doesn't update one (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == off ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env"'
check "and that install succeeds (#453)" '[[ "${src_rc}" == 0 ]]'
check "--source and --console-source go into .env as build contexts" '[[ "$(value .env MINDSTONE_BUILD_CONTEXT)" == "${phys_msa}" && "$(value .env CONSOLE_BUILD_CONTEXT)" == "${phys_console}" ]]'
check "a --console-source install records no clone commit" '! grep -q "^CONSOLE_COMMIT=" "${INSTALL}/.env"'
check "a --source and --console-source install is local on both halves (#375)" '[[ "$(value .env MINDSTONE_LOCAL_SOURCE)" == "both" ]]'
check "the stack's files come from the checkouts" 'cmp -s "${INSTALL}/librechat.yaml" "${SRC_CONSOLE}/mindstone/librechat.yaml"'
check "the checkouts are named, and Update says git pull" '[[ "${src_out}" == *"MindStone Console:  ${phys_console}"* && "${src_out}" == *"git pull in your checkout"* ]]'
check "a --source install uninstalls from the checkout, and doesn't warn about GitHub" '[[ "${src_out}" == *"./install-stack.sh --dir"*"--uninstall"* && "${src_out}" != *"curl -fsSL"*"--uninstall"* && "${src_out}" != *"installs from GitHub"* ]]'
run_installer "${INSTALL}" >/dev/null 2>&1
check "a re-run keeps the checkouts" '[[ "$(value .env MINDSTONE_BUILD_CONTEXT)" == "${phys_msa}" && "$(value .env CONSOLE_BUILD_CONTEXT)" == "${phys_console}" ]]'
check "a re-run with the saved checkouts is still local on both halves (#375)" '[[ "$(value .env MINDSTONE_LOCAL_SOURCE)" == "both" ]]'
gh_out="$(run_installer "${INSTALL}" --from-github 2>&1)"
check "going back to GitHub from local checkouts turns the updater on without calling it an upgrade (#453 review 2)" '[[ "$(value .env MINDSTONE_UPDATER)" == on && "${gh_out}" != *"Upgrading turned on"* ]]'
check "from a checkout without --source, the log names the GitHub repository and warns it isn't this checkout" '[[ "${gh_out}" == *"MindStone-Agent:    github.com/MindStone-Agent/MindStone-Agent at main"* && "${gh_out}" == *"installs from GitHub"*"--source ${ROOT_PHYS}"* ]]'
check "--from-github goes back to GitHub (the Console as a clone at its ref)" '! grep -qE "^MINDSTONE_BUILD_CONTEXT=" "${INSTALL}/.env" && [[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" && "$(cat "${INSTALL}/librechat.yaml")" == "${CLONE_YAML_MAIN}" ]] && [[ "${gh_out}" == *"curl -fsSL"*"install-stack.sh | bash"* ]]'
check "--from-github is no longer a local source (#375)" '[[ "$(value .env MINDSTONE_LOCAL_SOURCE)" == "0" ]]'
# One repository with the Console in its console folder (#375), given relative to it, as the README shows.
ONE="${TMP_DIR}/src/one"
mkdir -p "${ONE}/deploy/docker" "${ONE}/console/mindstone"
: >"${ONE}/Dockerfile"; : >"${ONE}/console/Dockerfile"
cp "${ROOT}/deploy/docker/compose.yml" "${ONE}/deploy/docker/compose.yml"
cp "${SRC_CONSOLE}/mindstone/librechat.yaml" "${SRC_CONSOLE}/mindstone/.env.example" "${ONE}/console/mindstone/"
phys_one="$(cd -P "${ONE}" && pwd -P)"
(cd "${ONE}" && PATH="${STUB}:${PATH}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 \
  MINDSTONE_PROJECT=smoketest bash "${ROOT}/install-stack.sh" --dir "${INSTALL}" --no-agent-sandboxes --source . --console-source ./console </dev/null >/dev/null 2>&1) && one_rc=0 || one_rc=$?
check "an install from local checkouts leaves the host updater off by default, with no choice recorded (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == off ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env"'
check "and that install succeeds (#453)" '[[ "${one_rc}" == 0 ]]'
check "one repository with the Console in console/ builds both from it, local on both halves" '[[ "$(value .env MINDSTONE_BUILD_CONTEXT)" == "${phys_one}" && "$(value .env CONSOLE_BUILD_CONTEXT)" == "${phys_one}/console" && "$(value .env MINDSTONE_LOCAL_SOURCE)" == "both" ]]'
run_installer "${INSTALL}" --from-github >/dev/null 2>&1
run_installer "${INSTALL}" --source "${SRC_MSA}" >/dev/null 2>&1
check "a local MindStone-Agent with the Console as its clone is local on msa only" '[[ "$(value .env MINDSTONE_BUILD_CONTEXT)" == "${phys_msa}" && "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" && "$(value .env MINDSTONE_LOCAL_SOURCE)" == "msa" ]]'
check "an install built from a local checkout leaves the updater off, with no choice recorded: it doesn't update one (#453)" '[[ "$(value .env MINDSTONE_UPDATER)" == off ]] && ! grep -q "^MINDSTONE_UPDATER_CHOSEN=" "${INSTALL}/.env"'
# The Updates card's command for msa (#375): run again with the Console's release as its ref. The checkout is kept,
# and the Console is cloned again at the release.
run_installer "${INSTALL}" --console-ref v-smoke >/dev/null 2>&1
check "the card's msa command updates the Console to its release and keeps the checkout" '[[ "$(value .env CONSOLE_REF)" == "${TAG_SHA}" && "$(value .env CONSOLE_REF_NAME)" == v-smoke && "$(value .env CONSOLE_COMMIT)" == "${TAG_SHA}" && "$(value .env MINDSTONE_BUILD_CONTEXT)" == "${phys_msa}" && "$(value .env MINDSTONE_LOCAL_SOURCE)" == "msa" ]]'
run_installer "${INSTALL}" --from-github >/dev/null 2>&1
run_installer "${INSTALL}" --console-source "${SRC_CONSOLE}" >/dev/null 2>&1
check "a local Console with MindStone-Agent from GitHub is local on console only" '! grep -qE "^MINDSTONE_BUILD_CONTEXT=" "${INSTALL}/.env" && [[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "${phys_console}" && "$(value .env MINDSTONE_LOCAL_SOURCE)" == "console" ]]'
# The Updates card's command for console (#375): MindStone-Agent at the release's ref, no Console ref. The Console
# checkout is kept.
run_installer "${INSTALL}" --ref v9.9.9 >/dev/null 2>&1
check "the card's console command moves MindStone-Agent to the release and keeps the Console checkout" '[[ "$(value .env MINDSTONE_REF)" == "${MSA_TAG_SHA}" && "$(value .env MINDSTONE_REF_NAME)" == v9.9.9 && "$(value .env CONSOLE_BUILD_CONTEXT)" == "${phys_console}" && "$(value .env MINDSTONE_LOCAL_SOURCE)" == "console" ]]'
run_installer "${INSTALL}" --from-github >/dev/null 2>&1
check "a checkout without compose.yml is refused" '! run_installer "${INSTALL}" --source "${SRC_CONSOLE}" >/dev/null 2>&1'
mkdir -p "${TMP_DIR}/src/with space"
cp -R "${SRC_CONSOLE}/." "${TMP_DIR}/src/with space/"
check "a checkout path with a space is refused" '! run_installer "${INSTALL}" --console-source "${TMP_DIR}/src/with space" >/dev/null 2>&1'
check "--from-github with --source is refused" '! run_installer "${INSTALL}" --from-github --source "${SRC_MSA}" >/dev/null 2>&1'
check "a refused run leaves .env on GitHub (the Console as its clone)" '! grep -qE "^MINDSTONE_BUILD_CONTEXT=" "${INSTALL}/.env" && [[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" ]]'
# Set by hand, as an admin would: the line the installer wrote (the clone, #174) is changed.
grep -v "^CONSOLE_BUILD_CONTEXT=" "${INSTALL}/.env" >"${INSTALL}/.env.tmp" && mv "${INSTALL}/.env.tmp" "${INSTALL}/.env" && chmod 600 "${INSTALL}/.env"
printf 'CONSOLE_BUILD_CONTEXT=https://github.com/example/console.git#v1\n' >>"${INSTALL}/.env"
url_out="$(run_installer "${INSTALL}" 2>&1)"
check "a hand-set URL context is named in the log" '[[ "${url_out}" == *"MindStone Console:  built from https://github.com/example/console.git#v1"* ]]'
check "a git URL set in .env by hand isn't a local source" '[[ "$(value .env MINDSTONE_LOCAL_SOURCE)" == "0" ]]'
check "a git URL set in .env by hand is kept, and files still come from GitHub" '[[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "https://github.com/example/console.git#v1" ]] && cmp -s "${INSTALL}/librechat.yaml" "${FIXTURES}/librechat.yaml" && [[ "${url_out}" == *"curl -fsSL"*"install-stack.sh | bash"* ]]'
run_installer "${INSTALL}" --from-github >/dev/null 2>&1
check "--from-github clears it too (back to the Console's clone)" '! grep -qE "^MINDSTONE_BUILD_CONTEXT=" "${INSTALL}/.env" && [[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" ]]'
printf 'MINDSTONE_BUILD_CONTEXT=%s/gone\n' "${TMP_DIR}" >>"${INSTALL}/.env"
envbad_out="$(run_installer "${INSTALL}" 2>&1 || true)"
check "a saved checkout that is gone names the .env setting, not a flag" '[[ "${envbad_out}" == *"MINDSTONE_BUILD_CONTEXT in ${INSTALL}/.env"*"--from-github clears it"* ]]'
run_installer "${INSTALL}" --from-github >/dev/null 2>&1
run_installer "${INSTALL}" --without-ollama >/dev/null 2>&1

uninstall_out="$(PATH="${STUB}:${PATH}" bash ./install-stack.sh --dir "${INSTALL}" --uninstall 2>&1)"
check "uninstall stops the stack and keeps volumes" 'tail -n 1 "${CALLS}" | grep -q " down --remove-orphans$"'
check "uninstall never prints down -v or rm -rf of the folder" '[[ "${uninstall_out}" != *"down -v"* && "${uninstall_out}" != *"rm -rf \"${INSTALL}\""* ]]'
check "uninstall names only this project's volumes" '[[ "${uninstall_out}" == *"docker volume rm smoketest_gateway-runtime smoketest_pi-agent smoketest_pi-sessions smoketest_console-data"* ]]'
check "uninstall keeps the files" '[[ -f "${INSTALL}/console.env" && -d "${INSTALL}/data/mongo" ]]'
check "the printed delete names the Console clone (#174)" '[[ "${uninstall_out}" == *"rm -rf data updater backups console-src console-src.new console-src.new.err && rm -f "* && -d "${INSTALL}/console-src" ]]'
# The printed delete removes the installer's files and leaves a file of the user's.
touch "${INSTALL}/compose.override.yml" "${INSTALL}/compose.yml.bak.20260101000000"
delete_line="$(grep -E '^  cd ".*" && rm -rf data' <<<"${uninstall_out}")"
# The host updater's folders (#453: on by default) are the installer's and the updater's: the delete takes them.
mkdir -p "${INSTALL}/backups/20260101T000000Z/files"
(eval "${delete_line}") 2>/dev/null || true
check "the printed delete removes only what the installer made" '[[ -d "${INSTALL}" && "$(ls -A "${INSTALL}")" == "compose.override.yml" ]]'

echo "== --dir refusals =="
FAKE_HOME="${TMP_DIR}/home/me"
mkdir -p "${FAKE_HOME}"
refuse() { HOME="${FAKE_HOME}" run_installer "$1" --admin-email owner@example.com 2>&1; }
OTHER="${TMP_DIR}/project"
mkdir -p "${OTHER}"
printf 'console.log(1)\n' >"${OTHER}/app.js"
printf 'PROJECT_SETTING=1\n' >"${OTHER}/.env"
chmod 755 "${OTHER}"
calls_before="$(wc -l <"${CALLS}")"
out="$(refuse "${OTHER}" || true)"
check "a folder with other files is refused" '[[ "${out}" == *"isn'"'"'t empty and isn'"'"'t a MindStone stack install"* ]]'
check "a refused folder is left exactly as it was" '[[ "$(cat "${OTHER}/.env")" == "PROJECT_SETTING=1" && "$(mode "${OTHER}")" == 755 && ! -e "${OTHER}/.mindstone-stack" ]]'
out="$(refuse "${FAKE_HOME}" || true)"
check "the home folder is refused" '[[ "${out}" == *"Refusing to install"* ]]'
out="$(refuse "${TMP_DIR}/home" || true)"
check "a folder that contains the home folder is refused" '[[ "${out}" == *"Refusing to install"* ]]'
out="$(refuse / || true)"
check "the root is refused" '[[ "${out}" == *"Refusing to install"* ]]'
# A symlink as the folder: refused whatever it points at (#173 review, round 2).
ln -s "${OTHER}" "${TMP_DIR}/link-to-project"
out="$(refuse "${TMP_DIR}/link-to-project" || true)"
check "a symlink to a full folder is refused" '[[ "${out}" == *"is a symbolic link"* ]]'
check "the folder behind it is left exactly as it was" '[[ "$(cat "${OTHER}/.env")" == "PROJECT_SETTING=1" && "$(mode "${OTHER}")" == 755 && ! -e "${OTHER}/.mindstone-stack" ]]'
mkdir -p "${TMP_DIR}/empty-target"
ln -s "${TMP_DIR}/empty-target" "${TMP_DIR}/link-to-empty"
out="$(refuse "${TMP_DIR}/link-to-empty/" || true)"
check "a symlink to an empty folder (with a trailing slash) is refused too" '[[ "${out}" == *"is a symbolic link"* && -z "$(ls -A "${TMP_DIR}/empty-target")" ]]'
# ".." after a folder that doesn't exist yet resolves to where mkdir -p would land.
printf 'HOME_SETTING=1\n' >"${FAKE_HOME}/.env"
out="$(refuse "${FAKE_HOME}/newdir/.." || true)"
check "HOME/newdir/.. is refused as the home folder" '[[ "${out}" == *"Refusing to install"* ]]'
check "and nothing was created or changed" '[[ ! -e "${FAKE_HOME}/newdir" && "$(cat "${FAKE_HOME}/.env")" == "HOME_SETTING=1" && ! -e "${FAKE_HOME}/.mindstone-stack" ]]'
out="$(refuse "${OTHER}/new/../" || true)"
check "a full folder reached through .. is refused" '[[ "${out}" == *"isn'"'"'t empty"* && ! -e "${OTHER}/new" ]]'
check "nothing ran for any refused folder" '[[ "$(wc -l <"${CALLS}")" == "${calls_before}" ]]'
# A symlink earlier in the path (as /tmp is on macOS) is followed: the install
# goes to the physical folder, and every check ran on that path.
mkdir -p "${TMP_DIR}/real-parent"
ln -s "${TMP_DIR}/real-parent" "${TMP_DIR}/linked-parent"
out="$(run_installer "${TMP_DIR}/linked-parent/stack" 2>&1)"
real_parent="$(cd -P "${TMP_DIR}/real-parent" && pwd -P)"
check "a symlinked parent is followed to the physical folder" '[[ -f "${real_parent}/stack/.mindstone-stack" && "${out}" == *"Install dir:        ${real_parent}/stack"* ]]'
mkdir -p "${TMP_DIR}/empty"
check "an empty folder is adopted" 'run_installer "${TMP_DIR}/empty" >/dev/null 2>&1 && [[ -f "${TMP_DIR}/empty/.mindstone-stack" ]]'

echo "== admin account =="
fresh() { rm -rf "${TMP_DIR}/a"; mkdir -p "${TMP_DIR}/a"; }
fresh
out="$(run_installer "${TMP_DIR}/a" --admin-email owner@example.com --admin-name Al 2>&1 || true)"
check "a name under 3 characters is refused before the build" '[[ "${out}" == *"3 to 80 characters"* && "${out}" != *"Building"* ]]'
fresh
out="$(run_installer "${TMP_DIR}/a" --admin-email "o'\''x@example.com" 2>&1 || true)"
check "an email with a quote is refused" '[[ "${out}" == *"is not an email address"* ]]'
fresh
run_installer "${TMP_DIR}/a" --admin-email a@example.com >/dev/null 2>&1 || true
check "a one-letter local part gets a longer username" 'grep -qE "create-user -- a@example.com Admin a_[0-9a-f]{4} --email-verified=true" "${CALLS}"'
fresh; : >"${USERS_DB}"
printf 'owner@home.example owner ADMIN\n' >"${USERS_DB}"
out="$(run_installer "${TMP_DIR}/a" --admin-email owner@work.example 2>&1 || true)"
check "a taken username gets a longer one" 'grep -qE "create-user -- owner@work.example Admin owner_[0-9a-f]{4} --email-verified=true" "${CALLS}" && [[ "${out}" == *"(username owner_"* ]]'
check "with other accounts, the new one is made ADMIN and it says so" 'grep -q "^owner@work.example owner_.* ADMIN$" "${USERS_DB}" && [[ "${out}" == *"already had 1 account(s)"* && "${out}" == *"role ADMIN"* ]]'
fresh; : >"${USERS_DB}"
run_installer "${TMP_DIR}/a" --admin-email first@example.com >/dev/null 2>&1 || true
check "the first account is ADMIN without a promotion" 'grep -q "^first@example.com first ADMIN$" "${USERS_DB}" && ! tail -n 3 "${CALLS}" | grep -q updateOne'
fresh; printf 'someone@example.com someone ADMIN\n' >"${USERS_DB}"; touch "${NO_PROMOTE}"
out="$(run_installer "${TMP_DIR}/a" --admin-email second@example.com 2>&1 || true)"
rm -f "${NO_PROMOTE}"
check "an account that doesn't end up ADMIN fails, with the command to promote it" '[[ "${out}" == *"its role is USER, not ADMIN"* && "${out}" == *"updateOne({ email: '"'"'second@example.com'"'"' }"* && ! -e "${TMP_DIR}/a/.admin-created" ]]'
fresh; printf 'owner@example.com owner USER\n' >"${USERS_DB}"
creates_before="$(creates)"
out="$(run_installer "${TMP_DIR}/a" --admin-email owner@example.com 2>&1 || true)"
check "an existing email: its own status, no account created" '[[ "$(creates)" == "${creates_before}" && "${out}" == *"already exists in this Console as a"* && "${out}" != *"The password is in"* ]]'
check "an existing regular user: the message gives the promote command" '[[ "${out}" == *"regular user (role USER)"* && "${out}" == *"\$set: { role: '"'"'ADMIN'"'"' }"* ]]'
check "an existing email: no password file is claimed or made, and no marker" '[[ ! -e "${TMP_DIR}/a/admin-password" && ! -e "${TMP_DIR}/a/.admin-created" ]]'
out="$(run_installer "${TMP_DIR}/a" --admin-email other@example.com 2>&1 || true)"
check "after that, another --admin-email creates an admin" 'grep -q "^other@example.com other ADMIN$" "${USERS_DB}" && [[ "${out}" == *"Admin account created: other@example.com"* ]]'
fresh; printf 'boss@example.com boss ADMIN\n' >"${USERS_DB}"
out="$(run_installer "${TMP_DIR}/a" --admin-email boss@example.com 2>&1 || true)"
check "an existing admin: says so, nothing created" '[[ "${out}" == *"An admin account with the email boss@example.com already exists"* ]]'
: >"${USERS_DB}"
for bad in .lead@example.com trail.@example.com two..dots@example.com pct%x@example.com; do
  fresh
  out="$(run_installer "${TMP_DIR}/a" --admin-email "${bad}" 2>&1 || true)"
  check "the Console's email rules: ${bad} is refused before the build" '[[ "${out}" == *"is not an email address"* && "${out}" != *"Building"* ]]'
done

echo "== ports and truncation =="
fresh
node -e 'require("net").createServer().listen(27993, "127.0.0.1", () => setTimeout(() => process.exit(0), 20000))' &
listener=$!
disown "${listener}" 2>/dev/null || true
for _ in $(seq 1 50); do (exec 3<>/dev/tcp/127.0.0.1/27993) 2>/dev/null && break; sleep 0.1; done
out="$(CONSOLE_PORT=27993 PATH="${STUB}:${PATH}" MINDSTONE_GATEWAY_PORT=27991 bash ./install-stack.sh --dir "${TMP_DIR}/a" --no-agent-sandboxes 2>&1 || true)"
kill "${listener}" 2>/dev/null || true
check "a taken port stops the install with its name" '[[ "${out}" == *"Port 27993 on 127.0.0.1 is already in use (CONSOLE_PORT)"* && "${out}" != *"Building"* ]]'
head -n "$(( $(wc -l <install-stack.sh) - 1 ))" install-stack.sh >"${TMP_DIR}/truncated.sh"
PATH="${STUB}:${PATH}" bash "${TMP_DIR}/truncated.sh" --dir "${TMP_DIR}/cut" --admin-email owner@example.com >/dev/null 2>&1 || true
check "a download cut before its last line runs nothing" '[[ ! -e "${TMP_DIR}/cut" ]]'
# Docker Desktop ships Compose 5.x (#182): any major version from 2 up passes the check; 1.x doesn't.
out="$(STUB_COMPOSE_VERSION=5.3.1 PATH="${STUB}:${PATH}" CONSOLE_PORT=27990 MINDSTONE_GATEWAY_PORT=27991 bash ./install-stack.sh --dir "${TMP_DIR}/c5" --no-agent-sandboxes --admin-email owner@example.com 2>&1 || true)"
check "Compose 5.3.1 passes the version check" '[[ "${out}" != *"Docker Compose v2 or newer is required"* && "${out}" == *"Open http://localhost:27990"* ]]'
out="$(STUB_COMPOSE_VERSION=1.29.2 PATH="${STUB}:${PATH}" bash ./install-stack.sh --dir "${TMP_DIR}/c1" --no-agent-sandboxes --admin-email owner@example.com 2>&1 || true)"
check "Compose 1.29.2 is refused, and nothing is made" '[[ "${out}" == *"Docker Compose v2 or newer is required"*"found: 1.29.2"* && ! -e "${TMP_DIR}/c1" ]]'

# The gateway's and the egress proxy's DNS search domains are pinned (#267, #308): read from the file itself, so this
# runs without Docker. The compose check below also checks that no other service pins one (#666).
gateway_block="$(awk '/^  gateway:$/{on=1; next} on && /^  [a-z]/{exit} on' "${ROOT}/deploy/docker/compose.yml")"
check "the gateway's DNS search domain is pinned (dns_search: [\".\"])" 'grep -qE "^    dns_search: \[\"\.\"\][[:space:]]*$" <<<"${gateway_block}"'
check "the gateway block was found (the check above reads it)" 'grep -q "MINDSTONE_SANDBOX_URL: http://sandbox:8080" <<<"${gateway_block}"'
egress_block="$(awk '/^  egress:$/{on=1; next} on && /^  [a-z]/{exit} on' "${ROOT}/deploy/docker/compose.yml")"
check "the egress proxy's DNS search domain is pinned (dns_search: [\".\"])" 'grep -qE "^    dns_search: \[\"\.\"\][[:space:]]*$" <<<"${egress_block}"'
check "the egress block was found (the check above reads it)" 'grep -q "MINDSTONE_EGRESS_UPSTREAM:" <<<"${egress_block}"'

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  echo "== compose file =="
  CFG_DIR="${TMP_DIR}/cfg"
  mkdir -p "${CFG_DIR}"
  touch "${CFG_DIR}/gateway.env" "${CFG_DIR}/console.env" "${CFG_DIR}/search.env"
  cfg="$(docker compose --project-directory "${CFG_DIR}" -f "${ROOT}/deploy/docker/compose.yml" --profile ollama config 2>&1)"
  check "compose file is valid" '[[ "${cfg}" == *"services:"* ]]'
  check "only loopback ports are published" '[[ "$(grep -c "host_ip: 127.0.0.1" <<<"${cfg}")" == 2 && "$(grep -c "published:" <<<"${cfg}")" == 2 ]]'
  check "the Console's chat images are in a folder the stack's user owns (data/images)" 'grep -q "target: /app/client/public/images" <<<"${cfg}" && grep -q "${CFG_DIR}/data/images" <<<"${cfg}"'
  check "the gateway declares docker as its supervisor" 'grep -q "MINDSTONE_AGENT_SUPERVISOR: docker" <<<"${cfg}"'
  dns="$(docker compose --project-directory "${CFG_DIR}" -f "${ROOT}/deploy/docker/compose.yml" --profile ollama config --format json 2>/dev/null |
    node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s);console.log(Object.entries(c.services).filter(([,v])=>v.dns_search).map(([k,v])=>k+":"+JSON.stringify(v.dns_search)).sort().join(" "))})')"
  check "only the gateway and the egress proxy pin their DNS search domain, both to \".\" (${dns})" '[[ "${dns}" == "egress:[\".\"] gateway:[\".\"]" ]]'
  nets="$(docker compose --project-directory "${CFG_DIR}" -f "${ROOT}/deploy/docker/compose.yml" --profile ollama config --format json 2>/dev/null |
    node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s);console.log(Object.entries(c.services).map(([k,v])=>k+":"+Object.keys(v.networks||{}).sort().join(",")).sort().join(" "))})')"
  # The egress proxy (#308) is on the sandbox network, where the sandbox reaches it, and is alone on outbound (#666).
  check "MongoDB and the search index share a network with the Console only, the sandbox one with the gateway and the egress proxy only, and only the egress proxy is on outbound (${nets})" '[[ "${nets}" == "console:app,db egress:outbound,sandbox gateway:app,sandbox meilisearch:db mongodb:db ollama:app sandbox:sandbox" ]]'
fi

echo "Docker stack smoke passed."
