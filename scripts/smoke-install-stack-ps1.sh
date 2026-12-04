#!/usr/bin/env bash
# install-stack.ps1's Console step (#264, the PowerShell port of #174), run in PowerShell on this
# machine with docker stubbed, Invoke-WebRequest stubbed (the stack's raw files and health checks),
# and a git stub that sends the Console's GitHub URL to a local repository standing in for it.
#   - the Console is a shallow clone at its ref, in the install folder, and the build context;
#     its commit is in .env; its files come from the clone, not GitHub's raw files
#   - re-runs at a tag and at a full commit; bad refs refused before anything is fetched; a ref the
#     repository doesn't have keeps the last clone and the last good ref; -Ref with .. refused
#   - the calling session's GIT_DIR and a URL rewrite don't reach the clone
#   - a build context set by hand in .env is kept (no clone, files from GitHub)
#   - without a working git, a clear message; an install folder Compose would misread, refused
#   - the delete commands -Uninstall prints remove the clone
# Needs pwsh (PowerShell 7): PWSH=<path> or pwsh on PATH. It never runs on Windows here: the real
# Windows run (Docker Desktop) is separate.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PWSH="${PWSH:-$(command -v pwsh || true)}"
[[ -n "${PWSH}" && -x "${PWSH}" ]] || { echo "FAIL: pwsh (PowerShell 7) is required: brew install powershell, or PWSH=<path>" >&2; exit 1; }
TMP_DIR="$(cd -P "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${TMP_DIR}"' EXIT
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1" >&2; exit 1; fi; }
echo "== install-stack.ps1: the Console's clone (#264) =="

# Parse check first: a syntax error would otherwise read as a run failure.
PS1_FILE="${ROOT}/install-stack.ps1" "${PWSH}" -NoLogo -NoProfile -NonInteractive -Command '$e=$null; $t=$null; [void][System.Management.Automation.Language.Parser]::ParseFile($env:PS1_FILE, [ref]$t, [ref]$e); if ($e.Count) { $e | ForEach-Object { "{0}:{1} {2}" -f $_.Extent.StartLineNumber, $_.Extent.StartColumnNumber, $_.Message }; exit 1 }' || { echo "FAIL: install-stack.ps1 doesn't parse" >&2; exit 1; }
echo "ok: install-stack.ps1 parses"

STUB="${TMP_DIR}/bin"; mkdir -p "${STUB}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
FIXTURES="${TMP_DIR}/fixtures"; mkdir -p "${FIXTURES}"
printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${FIXTURES}/env.example"
printf 'version: 1.2.8\n# from GitHub raw files\n' >"${FIXTURES}/librechat.yaml"

# The Console's repository: main, and a tag at a second commit.
FAKE="${TMP_DIR}/fake-console"
git init -q -b main "${FAKE}"; mkdir -p "${FAKE}/mindstone"
printf 'FROM scratch\n' >"${FAKE}/Dockerfile"
printf 'version: 1.2.8\n# from the clone, at main\n' >"${FAKE}/mindstone/librechat.yaml"
cp "${FIXTURES}/env.example" "${FAKE}/mindstone/.env.example"
fgit() { git -C "${FAKE}" -c user.name=smoke -c user.email=smoke@example.com "$@"; }
fgit add -A && fgit commit -q -m one
MAIN_SHA="$(fgit rev-parse HEAD)"
printf 'second\n' >"${FAKE}/second.txt"; printf 'version: 1.2.8\n# from the clone, at the tag\n' >"${FAKE}/mindstone/librechat.yaml"
fgit add -A && fgit commit -q -m two && fgit tag v-smoke
TAG_SHA="$(fgit rev-parse HEAD)"
fgit reset -q --hard "${MAIN_SHA}"
fgit config uploadpack.allowAnySHA1InWant true

REAL_GIT="$(command -v git)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'echo "git $*" >>"%s"\n' "${CALLS}"
  printf 'echo "git-env ssl=${GIT_SSL_CAINFO:-unset} dir=${GIT_DIR:-unset}" >>"%s"\n' "${CALLS}"
  printf 'args=()\nfor a in "$@"; do [[ "${a}" == "https://github.com/MindStone-Agent/mindstone-console.git" ]] && a="file://%s"; args+=("${a}"); done\n' "${FAKE}"
  printf 'exec "%s" "${args[@]}"\n' "${REAL_GIT}"
} >"${STUB}/git"
cat >"${STUB}/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >>"${CALLS}"
case "\$*" in
  "compose version --short") echo "2.33.1" ;;
  info*OSType*) echo "linux" ;;
esac
exit 0
EOF
chmod +x "${STUB}/git" "${STUB}/docker"

# Invoke-WebRequest, stubbed: the stack's compose file and the Console's raw files from fixtures,
# health checks answered; every URL recorded.
cat >"${TMP_DIR}/stubs.ps1" <<EOF
function global:Invoke-WebRequest {
    param([string]\$Uri, [switch]\$UseBasicParsing, [int]\$TimeoutSec)
    Add-Content -LiteralPath '${CALLS}' -Value "web \$Uri"
    \$file = \$null
    if (\$Uri -like '*/deploy/docker/compose.yml') { \$file = '${ROOT}/deploy/docker/compose.yml' }
    elseif (\$Uri -like '*/mindstone/librechat.yaml') { \$file = '${FIXTURES}/librechat.yaml' }
    elseif (\$Uri -like '*/mindstone/.env.example') { \$file = '${FIXTURES}/env.example' }
    elseif (\$Uri -like 'http://127.0.0.1:*') { return [pscustomobject]@{ StatusCode = 200; RawContentStream = [IO.MemoryStream]::new() } }
    if (-not \$file) { throw "no such URL: \$Uri" }
    return [pscustomobject]@{ StatusCode = 200; RawContentStream = [IO.MemoryStream]::new([IO.File]::ReadAllBytes(\$file)) }
}
EOF

# One installer run: extra PowerShell arguments as one string (values single-quoted there).
run_ps1() {
  local dir="$1" extra="$2" path="${3:-${STUB}:${PATH}}"
  PATH="${path}" MINDSTONE_REF="" CONSOLE_REF="" CONSOLE_PORT=27880 MINDSTONE_GATEWAY_PORT=27881 MINDSTONE_PROJECT=smokeps1 \
    "${PWSH}" -NoLogo -NoProfile -NonInteractive -Command ". '${TMP_DIR}/stubs.ps1'; & '${ROOT}/install-stack.ps1' -Dir '${dir}' ${extra}" </dev/null 2>&1
}
INSTALL="${TMP_DIR}/install"
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "${INSTALL}/$1"; }

out="$(run_ps1 "${INSTALL}" "" || true)"
check "the first run finishes (the stack was built and started)" 'grep -q "docker compose .*up -d --build --remove-orphans" "${CALLS}" || grep -q "up -d --build --remove-orphans" "${CALLS}"'
check "the Console is cloned at main, shallow, into console-src" 'grep -q "fetch -q --depth 1 --no-tags https://github.com/MindStone-Agent/mindstone-console.git main" "${CALLS}" && [[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" ]]'
check ".env builds the Console from the clone and records its commit and ref" '[[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" && "$(value .env CONSOLE_COMMIT)" == "${MAIN_SHA}" && "$(value .env CONSOLE_REF)" == main ]]'
check "the Console's files come from the clone, not GitHub's raw files" 'grep -q "from the clone, at main" "${INSTALL}/librechat.yaml" && ! grep -q "web .*mindstone-console/.*/mindstone/" "${CALLS}" && [[ ! -e "${INSTALL}/console-src.new" ]]'
check "the output says where the Console is built from, and its commit" '[[ "${out}" == *"a shallow clone in ${INSTALL}/console-src, built there"* && "${out}" == *"commit ${MAIN_SHA}"* ]]'

out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "a re-run at a tag clones the Console again at that tag, files and all" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${TAG_SHA}" && "$(value .env CONSOLE_COMMIT)" == "${TAG_SHA}" && "$(value .env CONSOLE_REF)" == v-smoke && -f "${INSTALL}/console-src/second.txt" ]] && grep -q "at the tag" "${INSTALL}/librechat.yaml"'
out="$(run_ps1 "${INSTALL}" "-ConsoleRef '${MAIN_SHA}'" || true)"
check "a full commit works as the ref" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" && ! -e "${INSTALL}/console-src/second.txt" ]]'

for bad in "-upload-pack" "main..v-smoke" "main/" "a//b" "x.lock" "pull/9/head" "refs/pull/9/head"; do
  out="$(run_ps1 "${INSTALL}" "-ConsoleRef '${bad}'" || true)"
  check "the ref ${bad} is refused before anything is fetched" '[[ "${out}" == *"Not a git ref"* ]] && ! grep "^git .*fetch" "${CALLS}" | grep -qF -- "${bad}"'
done
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'no-such-branch'" || true)"
check "a ref the repository doesn't have fails clearly and keeps the last clone and ref" '[[ "${out}" == *"could not be fetched"* && "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" && "$(value .env CONSOLE_REF)" == "${MAIN_SHA}" && ! -e "${INSTALL}/console-src.new" ]]'
out="$(run_ps1 "${INSTALL}" "-Ref '../../attacker/evil/main'" || true)"
check "a -Ref with .. is refused and not kept" '[[ "${out}" == *"Not a git ref: ../../attacker/evil/main"* && "$(value .env MINDSTONE_REF)" != *..* ]]'

VICTIM="${TMP_DIR}/victim"; git init -q "${VICTIM}"; before="$(ls -A "${VICTIM}/.git" | sort | tr '\n' ' ')"
# The rewrite matches the URL git is really given (the stub's file:// address for the fake repo):
# if it reached git, the fetch would go to a folder that doesn't exist and the clone would fail.
out="$(GIT_DIR="${VICTIM}/.git" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file:///nonexistent/.insteadOf" GIT_CONFIG_VALUE_0="file://${FAKE}" run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "the session's GIT_DIR and a URL rewrite don't change the clone" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${TAG_SHA}" && "$(ls -A "${VICTIM}/.git" | sort | tr "\n" " ")" == "${before}" ]]'

# The same rewrite in the user's own git config (~/.gitconfig) doesn't reach the clone either.
FAKE_HOME="${TMP_DIR}/home"; mkdir -p "${FAKE_HOME}"
printf '[url "file:///nonexistent/"]\n\tinsteadOf = file://%s\n' "${FAKE}" >"${FAKE_HOME}/.gitconfig"
[[ "$(HOME="${FAKE_HOME}" git config --global --get-regexp '^url\.' )" == *nonexistent* ]] || { echo "FAIL: the smoke's ~/.gitconfig isn't read by git" >&2; exit 1; }
out="$(HOME="${FAKE_HOME}" XDG_CONFIG_HOME="${FAKE_HOME}/.config" run_ps1 "${INSTALL}" "-ConsoleRef 'main'" || true)"
check "a URL rewrite in the user's ~/.gitconfig doesn't change the clone" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" ]]'

# A build context set by hand in .env (a git URL, say) is kept: no clone, the files from GitHub.
grep -v "^CONSOLE_BUILD_CONTEXT=" "${INSTALL}/.env" >"${INSTALL}/.env.tmp" && mv "${INSTALL}/.env.tmp" "${INSTALL}/.env"
printf 'CONSOLE_BUILD_CONTEXT=https://github.com/example/console.git#v1\n' >>"${INSTALL}/.env"
fetches_before="$(grep -c "^git .*fetch" "${CALLS}" || true)"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'main'" || true)"
check "a build context set by hand is kept: no clone, the files from GitHub" '[[ "$(value .env CONSOLE_BUILD_CONTEXT)" == "https://github.com/example/console.git#v1" && "$(grep -c "^git .*fetch" "${CALLS}" || true)" == "${fetches_before}" && "${out}" == *"built from https://github.com/example/console.git#v1"* ]] && grep -q "from GitHub raw files" "${INSTALL}/librechat.yaml"'
check "with a build context set by hand, the clone's commit is no longer in .env" '! grep -q "^CONSOLE_COMMIT=" "${INSTALL}/.env"'
grep -v "^CONSOLE_BUILD_CONTEXT=" "${INSTALL}/.env" >"${INSTALL}/.env.tmp" && mv "${INSTALL}/.env.tmp" "${INSTALL}/.env"

# The managed path written another way (a doubled separator) is still the installer's own: cloned again.
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
printf 'CONSOLE_BUILD_CONTEXT=%s//console-src\n' "${INSTALL}" >>"${INSTALL}/.env"
fetches_before="$(grep -c "^git .*fetch" "${CALLS}" || true)"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'main'" || true)"
check "the clone's own path written with a doubled separator is cloned again, not kept as set by hand" '[[ "$(grep -c "^git .*fetch" "${CALLS}" || true)" -gt "${fetches_before}" && "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" && "$(value .env CONSOLE_BUILD_CONTEXT)" == "${INSTALL}/console-src" ]]'

# An edit to librechat.yaml is kept as a .bak when a re-run brings another version; an unchanged one makes none.
printf '# my edit\n' >>"${INSTALL}/librechat.yaml"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "an edited librechat.yaml is kept as librechat.yaml.bak.<time> before the clone's replaces it" 'grep -lq "# my edit" "${INSTALL}"/librechat.yaml.bak.* 2>/dev/null && ! grep -q "# my edit" "${INSTALL}/librechat.yaml" && grep -q "at the tag" "${INSTALL}/librechat.yaml"'
baks_before="$(ls "${INSTALL}"/librechat.yaml.bak.* | wc -l)"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "a re-run that changes nothing makes no backup" '[[ "$(ls "${INSTALL}"/librechat.yaml.bak.* | wc -l)" == "${baks_before}" ]]'

# TLS: the system config's sslBackend and sslCAInfo reach the clone, and the session's GIT_SSL_CAINFO;
# nothing else from that config (its URL rewrite would send the fetch nowhere).
SYSCFG="${TMP_DIR}/system.gitconfig"
printf '[http]\n\tsslBackend = schannel\n\tsslCAInfo = /etc/company-ca.pem\n[url "file:///nonexistent/"]\n\tinsteadOf = file://%s\n' "${FAKE}" >"${SYSCFG}"
: >"${CALLS}"
out="$(GIT_CONFIG_SYSTEM="${SYSCFG}" GIT_SSL_CAINFO=/etc/session-ca.pem run_ps1 "${INSTALL}" "-ConsoleRef 'main'" || true)"
check "the system git config's TLS settings and GIT_SSL_CAINFO reach the clone, and nothing else from it" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" ]] && grep -q "^git .*-c http.sslBackend=schannel -c http.sslCAInfo=/etc/company-ca.pem.* fetch" "${CALLS}" && [[ "$(awk '"'"'f { print; exit } /^git .* fetch /{ f = 1 }'"'"' "${CALLS}")" == "git-env ssl=/etc/session-ca.pem dir=unset" ]]'

# A link at console-src is refused, and what it points at is left alone.
VICTIM2="${TMP_DIR}/victim2"; mkdir -p "${VICTIM2}"; printf 'keep\n' >"${VICTIM2}/keep.txt"
mv "${INSTALL}/console-src" "${INSTALL}/console-src.real" && ln -s "${VICTIM2}" "${INSTALL}/console-src"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "a link at console-src is refused, and what it points at is kept" '[[ "${out}" == *"is a symbolic link or junction"* && -f "${VICTIM2}/keep.txt" ]]'
rm "${INSTALL}/console-src" && mv "${INSTALL}/console-src.real" "${INSTALL}/console-src"

# A file where the clone goes is replaced; a relative build context naming the clone is the clone.
mv "${INSTALL}/console-src" "${INSTALL}/console-src.keep" && printf 'stale\n' >"${INSTALL}/console-src"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'main'" || true)"
check "a file at console-src is replaced by the clone" '[[ -d "${INSTALL}/console-src" && "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" ]]'
rm -rf "${INSTALL}/console-src.keep"
grep -v "^CONSOLE_BUILD_CONTEXT=" "${INSTALL}/.env" >"${INSTALL}/.env.tmp" && mv "${INSTALL}/.env.tmp" "${INSTALL}/.env"
printf 'CONSOLE_BUILD_CONTEXT=console-src\n' >>"${INSTALL}/.env"
fetches_before="$(grep -c "^git .*fetch" "${CALLS}" || true)"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "a relative build context naming the clone (as Compose reads it, from the install folder) is cloned again" '[[ "$(grep -c "^git .*fetch" "${CALLS}" || true)" -gt "${fetches_before}" && "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${TAG_SHA}" ]]'

# A file left where the next clone goes doesn't stop it.
printf 'stale\n' >"${INSTALL}/console-src.new"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'v-smoke'" || true)"
check "a file left at console-src.new doesn't stop the clone" '[[ "$(git -C "${INSTALL}/console-src" rev-parse HEAD)" == "${TAG_SHA}" && ! -e "${INSTALL}/console-src.new" ]]'

# git that doesn't work (the macOS stub, a missing install): a clear message.
NOGIT="${TMP_DIR}/bin-nogit"; mkdir -p "${NOGIT}"; printf '#!/usr/bin/env bash\nexit 1\n' >"${NOGIT}/git"; chmod +x "${NOGIT}/git"
out="$(run_ps1 "${INSTALL}" "-ConsoleRef 'main'" "${NOGIT}:${STUB}:${PATH}" || true)"
check "without a working git, the install says git is required and how to get it" '[[ "${out}" == *"git is required"*"winget install --id Git.Git"* ]]'
# An install folder whose path Compose would misread.
out="$(run_ps1 "${TMP_DIR}/ms #2" "" || true)"
check "an install folder with a # in its path is refused" '[[ "${out}" == *"can'"'"'t hold #"* && ! -e "${TMP_DIR}/ms #2/.env" ]]'
out="$(run_ps1 "${TMP_DIR}/ms\$2" "" || true)"
check "an install folder with a \$ in its path is refused" '[[ "${out}" == *"can'"'"'t hold #"* && ! -e "${TMP_DIR}/ms\$2/.env" ]]'
QUOTED="${TMP_DIR}/o'brien \`x\""
sq="'"; out="$(run_ps1 "${QUOTED//${sq}/${sq}${sq}}" "" || true)"
check "an install folder with quotes and a backtick in its path installs, the clone there" '[[ "$(git -C "${QUOTED}/console-src" rev-parse HEAD)" == "${MAIN_SHA}" ]] && grep -qxF "CONSOLE_BUILD_CONTEXT=${QUOTED}/console-src" "${QUOTED}/.env"'

out="$(run_ps1 "${INSTALL}" "-Uninstall" || true)"
check "the delete commands -Uninstall prints remove the clone" '[[ "${out}" == *"Remove-Item -LiteralPath '"'"'data'"'"', '"'"'console-src'"'"', '"'"'console-src.new'"'"'"* ]]'

echo "install-stack.ps1 Console clone smoke passed."
