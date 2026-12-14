#!/usr/bin/env bash
# The Console's Update button, the way a customer gets to it (#461): install with the documented
# command (the installer fetched at a release tag, piped to bash, --ref <tag> --with-updater), then
# ask for the next release and run the host updater the installer put in place. Nothing is stubbed
# between the two: the real installer, the real updater copy it downloads, and the real installer of
# the target release that the updater runs. Stand-ins replace only the outside world:
#   - GitHub: a local git repository per project (MindStone-Agent, the Console), with release tags,
#     served as raw files, the releases and commits API, and git (ls-remote, fetch)
#   - docker (a script that answers what the installer and updater ask), and launchd/systemd
#   - the gateway and Console health checks (a server that answers 200)
# Cases:
#   A. a fresh install at the previous release: Update installs the next one
#   B. an install made before #461 (its installer wrote the tag to .env, and its updater copy is the
#      old one): Update is refused, as on 0.3.5-beta; the one-time step (the new release's install
#      command with --with-updater) pins the install to its commit and refreshes the updater copy,
#      and Update then works
#   C. an install whose .env still names a tag (from an installer before #461) with the new updater:
#      the updater resolves the tag and Update works
# The release before #461 is read from this repository's tag ${PRE_461_REF} (default v0.3.5-beta):
# fetch tags first. Binds base+83 (GitHub stand-in) and base+84/85 (gateway, Console).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PRE_461_REF="${PRE_461_REF:-v0.3.5-beta}"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-customer-path.XXXXXX")"
T="$(cd -P "${T}" && pwd)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
API_PORT="$((SMOKE_PORT_BASE + 83))"
GW_PORT="$((SMOKE_PORT_BASE + 84))"
CON_PORT="$((SMOKE_PORT_BASE + 85))"
cleanup() {
  for pid in ${stub_pid:-} ${health_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${T}"
}
trap cleanup EXIT
echo "== Update from the Console, the customer's path (#461) =="
fail() { echo "FAIL: $*" >&2; exit 1; }
REAL_GIT="$(command -v git)"
REAL_CURL="$(command -v curl)"
git -C "${ROOT}" cat-file -e "${PRE_461_REF}:install-stack.sh" 2>/dev/null \
  || fail "this repository has no ${PRE_461_REF} tag to take the installer before #461 from: git fetch --tags"

# --- GitHub's repositories, as local ones. MindStone-Agent has three releases: v0.2.0-beta has the
# installer and updater from before #461; v0.3.0-beta and v0.4.0-beta have this checkout's.
FAKE_MSA="${T}/github/MindStone-Agent/MindStone-Agent"
FAKE_CONSOLE="${T}/github/MindStone-Agent/mindstone-console"
fgit() { "${REAL_GIT}" -C "$1" -c user.name=smoke -c user.email=smoke@example.com "${@:2}"; }
"${REAL_GIT}" init -q -b main "${FAKE_MSA}"
mkdir -p "${FAKE_MSA}/deploy/docker" "${FAKE_MSA}/deploy/updater"
release_msa() { # release_msa VERSION FILES_FROM (a git rev of this repo, or "worktree")
  local f
  for f in install-stack.sh deploy/updater/mindstone-updater.sh deploy/docker/compose.yml; do
    if [[ "$2" == worktree ]]; then cp "${ROOT}/${f}" "${FAKE_MSA}/${f}"; else git -C "${ROOT}" show "$2:${f}" >"${FAKE_MSA}/${f}"; fi
  done
  # A release that verifies signed identity (#394) carries its marker, which the installer checks for.
  if [[ "$2" == worktree && -f "${ROOT}/deploy/markers/signed-identity-v1" ]] || { [[ "$2" != worktree ]] && git -C "${ROOT}" cat-file -e "$2:deploy/markers/signed-identity-v1" 2>/dev/null; }; then
    mkdir -p "${FAKE_MSA}/deploy/markers"
    if [[ "$2" == worktree ]]; then cp "${ROOT}/deploy/markers/signed-identity-v1" "${FAKE_MSA}/deploy/markers/"; else git -C "${ROOT}" show "$2:deploy/markers/signed-identity-v1" >"${FAKE_MSA}/deploy/markers/signed-identity-v1"; fi
  fi
  # Each release's updater is told apart by a last line, so a case can see which copy an install runs.
  printf '# release v%s\n' "$1" >>"${FAKE_MSA}/deploy/updater/mindstone-updater.sh"
  printf '{"name":"mindstone-agent","version":"%s"}\n' "$1" >"${FAKE_MSA}/package.json"
  fgit "${FAKE_MSA}" add -A && fgit "${FAKE_MSA}" commit -q -m "v$1" && fgit "${FAKE_MSA}" tag -a "v$1" -m "v$1"
}
release_msa 0.2.0-beta "${PRE_461_REF}"
release_msa 0.3.0-beta worktree
release_msa 0.4.0-beta worktree
msa_sha() { fgit "${FAKE_MSA}" rev-parse "v$1^{commit}"; }
"${REAL_GIT}" init -q -b main "${FAKE_CONSOLE}"
mkdir -p "${FAKE_CONSOLE}/mindstone"
printf 'FROM scratch\n' >"${FAKE_CONSOLE}/Dockerfile"
printf 'version: 1.2.8\n' >"${FAKE_CONSOLE}/mindstone/librechat.yaml"
printf 'CREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\n' >"${FAKE_CONSOLE}/mindstone/.env.example"
fgit "${FAKE_CONSOLE}" add -A && fgit "${FAKE_CONSOLE}" commit -q -m console && fgit "${FAKE_CONSOLE}" tag -a v0.2.0-beta -m v0.2.0-beta
fgit "${FAKE_CONSOLE}" config uploadpack.allowAnySHA1InWant true
CONSOLE_SHA="$(fgit "${FAKE_CONSOLE}" rev-parse 'v0.2.0-beta^{commit}')"

# --- The GitHub stand-in: raw files at a ref, the releases and commits API. Each release's notes name
# Console 0.2.0-beta, as a release's do.
GITHUB="${T}/github" REAL_GIT="${REAL_GIT}" API_PORT="${API_PORT}" node <<'NODE' >>"${T}/github.log" 2>&1 &
const { createServer } = require("node:http");
const { execFileSync } = require("node:child_process");
const git = (repo, ...args) => execFileSync(process.env.REAL_GIT, ["-C", `${process.env.GITHUB}/${repo}`, ...args], { stdio: ["ignore", "pipe", "ignore"] });
createServer((req, res) => {
  const path = decodeURIComponent(req.url.split("?")[0]);
  console.log(`request ${path}`);
  const send = (code, body) => { res.writeHead(code); res.end(body); };
  try {
    let m;
    if ((m = path.match(/^\/raw\/([^/]+\/[^/]+)\/([^/]+)\/(.+)$/))) return send(200, git(m[1], "show", `${m[2]}:${m[3]}`));
    if ((m = path.match(/^\/api\/repos\/([^/]+\/[^/]+)\/releases\/tags\/([^/]+)$/))) {
      git(m[1], "rev-parse", "--verify", `refs/tags/${m[2]}`);
      return send(200, JSON.stringify({ tag_name: m[2], draft: false, body: "Beta. Tested with MindStone Console 0.2.0-beta." }));
    }
    if ((m = path.match(/^\/api\/repos\/([^/]+\/[^/]+)\/commits\/([^/]+)$/))) {
      return send(200, JSON.stringify({ sha: git(m[1], "rev-parse", "--verify", `${m[2]}^{commit}`).toString().trim() }));
    }
  } catch { return send(404, "{}"); }
  send(404, "{}");
}).listen(Number(process.env.API_PORT), "127.0.0.1");
NODE
stub_pid=$!
# The gateway and the Console, healthy.
GW_PORT="${GW_PORT}" CON_PORT="${CON_PORT}" node -e '
const { createServer } = require("node:http");
for (const port of [process.env.GW_PORT, process.env.CON_PORT]) createServer((q, r) => { r.writeHead(200); r.end("ok"); }).listen(Number(port), "127.0.0.1");
' >/dev/null 2>&1 &
health_pid=$!
for _ in $(seq 1 50); do
  "${REAL_CURL}" -fsS "http://127.0.0.1:${API_PORT}/api/repos/MindStone-Agent/MindStone-Agent/commits/main" >/dev/null 2>&1 \
    && "${REAL_CURL}" -fsS "http://127.0.0.1:${GW_PORT}/health" >/dev/null 2>&1 && break
  sleep 0.2
done

# --- The machine: curl and git reach the stand-in instead of GitHub; docker, launchctl and systemctl
# answer as a working host does. HOME is the test's, so the updater's launchd or systemd job is
# written there.
BIN="${T}/bin"; mkdir -p "${BIN}" "${T}/home" "${T}/container"
cat >"${BIN}/curl" <<SH
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case "\${a}" in
    https://raw.githubusercontent.com/*) a="http://127.0.0.1:${API_PORT}/raw/\${a#https://raw.githubusercontent.com/}" ;;
    https://api.github.com/*) a="http://127.0.0.1:${API_PORT}/api/\${a#https://api.github.com/}" ;;
  esac
  args+=("\${a}")
done
exec "${REAL_CURL}" "\${args[@]}"
SH
cat >"${BIN}/git" <<SH
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case "\${a}" in
    https://github.com/MindStone-Agent/MindStone-Agent.git) a="file://${FAKE_MSA}" ;;
    https://github.com/MindStone-Agent/mindstone-console.git) a="file://${FAKE_CONSOLE}" ;;
  esac
  args+=("\${a}")
done
exec "${REAL_GIT}" "\${args[@]}"
SH
cat >"${BIN}/docker" <<SH
#!/usr/bin/env bash
echo "docker \$*" >>"${T}/docker.log"
case " \$* " in
  *" compose version --short "*) echo 2.33.1 ;;
  " ps -a "*) ;; # the project-owner check (#483): no containers of this project
  " ps "*) echo "127.0.0.1:${GW_PORT}->19789/tcp, 127.0.0.1:${CON_PORT}->3080/tcp" ;;
  *" cp gateway:"*) [[ -f "${T}/container/update-request.json" ]] || exit 1; cp "${T}/container/update-request.json" "\${@: -1}" ;;
  *" exec -T gateway rm -f "*) rm -f "${T}/container/update-request.json" ;;
  *" up -d "*) d="\$(printf '%s\n' "\$@" | awk 'p { print; exit } \$0 == "--project-directory" { p = 1 }')"; : >"${T}/started-\$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "\${d}/.env" | tail -n 1)" ;;
  " volume inspect "*) v="\${@: -1}"; [[ -e "${T}/started-\${v%_gateway-runtime}" ]] || exit 1 ;;
  *" exec -T mongodb sh -c command -v mongodump"*) echo /usr/bin/mongodump ;;
  *" exec -T mongodb mongodump "*) printf 'fake mongodump archive' ;;
  # The derive step (#394): the fake Console has no signer's marker, so its image answers as an older Console does.
  *" run --rm --no-deps -T --entrypoint node console - "*) echo NO_SIGNER ;;
  # The gateway image just built (#394): this checkout's, which carries the verifier.
  *" run --rm --no-deps -T --entrypoint node gateway - "*) echo HAS_VERIFIER ;;
  # The installer's read of multiUser.enabled from the gateway volume (#394): never turned on in these installs.
  " run --rm -i --network none --entrypoint node "*) echo off ;;
  *mongosh*countDocuments*) echo "OK:1" ;;
  *mongosh*findOne*) echo "OK:ADMIN" ;;
  *mongosh*) echo "OK:1" ;;
esac
exit 0
SH
printf '#!/usr/bin/env bash\necho "launchctl $*" >>"%s/jobs.log"\n' "${T}" >"${BIN}/launchctl"
printf '#!/usr/bin/env bash\necho "systemctl $*" >>"%s/jobs.log"\n' "${T}" >"${BIN}/systemctl"
# On a Linux host the installer would turn lingering on for this user (#453): loginctl only records it here.
printf '#!/usr/bin/env bash\necho "loginctl $*" >>"%s/jobs.log"\ncase " $* " in *" show-user "*) echo no ;; *" enable-linger "*) exit 1 ;; esac\n' "${T}" >"${BIN}/loginctl"
chmod +x "${BIN}"/*
export PATH="${BIN}:${PATH}" HOME="${T}/home"
unset XDG_CONFIG_HOME  # per-user records go under the scratch HOME

# The documented command: the installer fetched at the release's own tag and piped to bash.
install_release() { # install_release DIR PROJECT TAG [FLAG...]  (default flag: --with-updater; "-" for none)
  local dir="$1" project="$2" tag="$3"; shift 3
  local flags=("$@"); [[ ${#flags[@]} -gt 0 ]] || flags=(--with-updater)
  [[ "${flags[0]}" != "-" ]] || flags=()
  curl -fsSL "https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/${tag}/install-stack.sh" \
    | MINDSTONE_PROJECT="${project}" CONSOLE_PORT="${CON_PORT}" MINDSTONE_GATEWAY_PORT="${GW_PORT}" \
      bash -s -- --dir "${dir}" --ref "${tag}" --console-ref v0.2.0-beta ${flags[@]+"${flags[@]}"} > "${T}/last-install.log" 2>&1 \
    || { cat "${T}/last-install.log" >> "${T}/install.log"; tail -25 "${T}/last-install.log" >&2; fail "the documented install command at ${tag} failed"; }
  cat "${T}/last-install.log" >> "${T}/install.log"
}
value() { sed -n "s/^$2=//p" "$1/.env" | tail -n 1; }
# The Admin presses "Update to v<version>": the gateway writes the request into its data volume. The host
# updater's job runs it within a minute; here it is run once, as the job would.
press_update() { # press_update DIR VERSION
  printf '{"version":"%s","requestedBy":"admin1","at":"2026-12-09T00:00:00Z"}' "$2" >"${T}/container/update-request.json"
  bash "$1/updater/mindstone-updater.sh" --dir "$1" >>"${T}/updater.log" 2>&1 || { tail -20 "${T}/updater.log" >&2; fail "the updater exited non-zero"; }
}
state() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2]) or "")' "$1/data/update-status/status.json" "$2"; }
expect_update() { # expect_update DIR VERSION WHAT
  [[ "$(state "$1" state)" == succeeded ]] || { tail -30 "${T}/updater.log" >&2; fail "$3: the update to v$2 should succeed; status: $(cat "$1/data/update-status/status.json")"; }
  [[ "$(value "$1" MINDSTONE_REF)" == "$(msa_sha "$2")" ]] || fail "$3: .env should pin v$2's commit after the update, not $(value "$1" MINDSTONE_REF)"
  echo "ok: $3"
}

# --- A. A fresh install at the previous release; Update installs the next one. Update is pressed before
# anything else is checked, so on code from before #461 this case fails at the press, with the customer's error.
A="${T}/a"
install_release "${A}" custa v0.3.0-beta
[[ "$(tail -n 1 "${A}/updater/mindstone-updater.sh")" == "# release v0.3.0-beta" ]] || fail "A: the updater copy should be the release's"
press_update "${A}" 0.4.0-beta
expect_update "${A}" 0.4.0-beta "A. fresh install at the previous release, Update to the next"
[[ "$(tail -n 1 "${A}/updater/mindstone-updater.sh")" == "# release v0.4.0-beta" ]] || fail "A: an update from the Console should bring the new release's updater (#453 review 2)"

# --- B. An install made before #461: refused as on 0.3.5-beta; after the one-time step, Update works.
B="${T}/b"
install_release "${B}" custb v0.2.0-beta
[[ "$(value "${B}" MINDSTONE_REF)" == v0.2.0-beta ]] || fail "B: the installer before #461 should write the tag to .env (the starting point of this case)"
press_update "${B}" 0.3.0-beta
[[ "$(state "${B}" state)" == refused && "$(state "${B}" error)" == *"pins no commit"* ]] \
  || fail "B: the updater before #461 should refuse with its 'pins no commit' reason (what the Console's card keys on); status: $(cat "${B}/data/update-status/status.json")"
echo "ok: B. before #461, Update is refused ('pins no commit')"
# The one-time step: the new release's install command, with --with-updater.
install_release "${B}" custb v0.3.0-beta
[[ "$(value "${B}" MINDSTONE_REF)" == "$(msa_sha 0.3.0-beta)" ]] || fail "B: the one-time step should pin the install to v0.3.0-beta's commit"
[[ "$(tail -n 1 "${B}/updater/mindstone-updater.sh")" == "# release v0.3.0-beta" ]] || fail "B: the one-time step should refresh the updater copy"
[[ ! -f "${B}/data/update-status/status.json" ]] || fail "B: the one-time step should clear the old refusal, so the Updates card doesn't show it: $(cat "${B}/data/update-status/status.json")"
# The old updater's refusal started its 30-minute cooldown. A real Admin's next Update is for a later
# release, days on, so the stamp is moved back an hour here rather than waiting.
[[ -f "${B}/updater/last-attempt" ]] && echo "$(( $(date +%s) - 3600 ))" >"${B}/updater/last-attempt"
press_update "${B}" 0.4.0-beta
expect_update "${B}" 0.4.0-beta "B. after the one-time step, Update works"

# --- C. .env still names a tag (an installer before #461), with the new updater: the tag is resolved.
C="${T}/c"
install_release "${C}" custc v0.3.0-beta
# What the install wrote: both refs pinned to commits, with the refs as given kept as their names.
[[ "$(value "${C}" MINDSTONE_REF)" == "$(msa_sha 0.3.0-beta)" && "$(value "${C}" MINDSTONE_REF_NAME)" == v0.3.0-beta ]] \
  || fail "C: the install should pin v0.3.0-beta's commit and keep the tag as its name: $(grep -E '^(MINDSTONE|CONSOLE)_REF' "${C}/.env" | tr '\n' ' ')"
[[ "$(value "${C}" CONSOLE_REF)" == "${CONSOLE_SHA}" && "$(value "${C}" CONSOLE_REF_NAME)" == v0.2.0-beta ]] || fail "C: the Console's ref should be its clone's commit, named v0.2.0-beta"
sed -i.bak -e 's/^MINDSTONE_REF=.*/MINDSTONE_REF=v0.3.0-beta/' -e '/^MINDSTONE_REF_NAME=/d' "${C}/.env" && rm -f "${C}/.env.bak"
press_update "${C}" 0.4.0-beta
expect_update "${C}" 0.4.0-beta "C. a tag in .env with the new updater, Update works"
grep -q "the installed release v0.3.0-beta is $(msa_sha 0.3.0-beta)" "${T}/updater.log" || fail "C: the updater should resolve the tag to its commit"

# --- D. #453: a default install (no --with-updater) has the host updater, and the first Update runs end to end:
# the database dump and the backup, the install, the finished status.
D="${T}/d"
install_release "${D}" custd v0.3.0-beta -
[[ "$(value "${D}" MINDSTONE_UPDATER)" == on && -x "${D}/updater/mindstone-updater.sh" ]] || fail "D: a default install should have the host updater"
grep -q "The host" "${T}/last-install.log" && grep -q "updater acts only when an Admin presses Update there." "${T}/last-install.log" || fail "D: the summary should say the updater acts only when an Admin presses Update"
press_update "${D}" 0.4.0-beta
expect_update "${D}" 0.4.0-beta "D. a default install: the first Update, end to end"
[[ "$(tail -n 1 "${D}/updater/mindstone-updater.sh")" == "# release v0.4.0-beta" ]] || fail "D: an update from the Console should bring the new release's updater, not keep the old one"
[[ "$(cat "$(state "${D}" backup)/mongodb.archive.gz" 2>/dev/null)" == "fake mongodump archive" ]] || fail "D: the backup should hold the Console's database dump"
[[ "$(state "${D}" fromVersion)" == 0.3.0-beta ]] || fail "D: the status should name the version updated from"
# The update_finished audit row the gateway writes from this run's own status file (the gateway's code, built).
(cd "${ROOT}" && npm run --silent build:mindstone >/dev/null) || fail "the gateway couldn't be built for the audit check"
audit_row="$(node --input-type=module -e '
const { auditFinishedUpdate } = await import(process.argv[1]);
const { readFileSync, mkdtempSync } = await import("node:fs");
const status = JSON.parse(readFileSync(process.argv[2], "utf8"));
const rows = [];
auditFinishedUpdate(mkdtempSync(process.argv[3] + "/audit-"), status, (entry) => rows.push(entry));
console.log(JSON.stringify(rows));
' "${ROOT}/packages/mindstone-gateway/dist/update-apply.js" "${D}/data/update-status/status.json" "${T}")"
[[ "${audit_row}" == '[{"requestedBy":"admin1","version":"0.4.0-beta","fromVersion":"0.3.0-beta","outcome":"succeeded","backup":"'"$(state "${D}" backup)"'"}]' ]] \
  || fail "D: the gateway should audit this run as update_finished, from 0.3.0-beta to 0.4.0-beta: ${audit_row}"

# --- E. #453: an install the 0.3.5-beta installer made without --with-updater (MINDSTONE_UPDATER=off, no choice
# recorded) counts as never chose. The new release's command with no flag turns the updater on and says so,
# and Update then works.
E="${T}/e"
install_release "${E}" custe v0.2.0-beta -
[[ "$(value "${E}" MINDSTONE_UPDATER)" == off && ! -e "${E}/updater/mindstone-updater.sh" ]] || fail "E: the old installer without --with-updater should leave the updater off (the starting point of this case)"
install_release "${E}" custe v0.3.0-beta -
[[ "$(value "${E}" MINDSTONE_UPDATER)" == on && -z "$(value "${E}" MINDSTONE_UPDATER_CHOSEN)" && -x "${E}/updater/mindstone-updater.sh" ]] || fail "E: an upgrade of an install that never chose should turn the updater on, recording no choice"
grep -q "Upgrading turned on the host updater" "${T}/last-install.log" || fail "E: the summary should say the upgrade turned the updater on"
press_update "${E}" 0.4.0-beta
expect_update "${E}" 0.4.0-beta "E. an old off with no choice, upgraded: the updater is on and Update works"

echo "Update from the Console, the customer's path: passed."
