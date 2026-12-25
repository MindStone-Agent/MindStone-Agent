#!/usr/bin/env bash
# The sealed git sink (#613): every git command install-stack.sh, install.sh and the exec server run (install-stack.sh's
# sgit, install.sh's copy of it, and sandbox/git-sealed.mjs) runs no program a git setting names, whatever the
# configuration says (install-stack.ps1's Invoke-Git has the same settings, but this smoke doesn't run it). Each form
# below plants a marker program in the agent's folder that leaves a file when it runs, and is put in each place git
# reads settings from: the system's file (a stand-in GIT_CONFIG_SYSTEM), yours (a stand-in HOME), an
# includeIf in yours, the repository's own .git/config, a file it includes, its hooks folder, and your environment.
# install.sh's commands run in a clone of their own: its update of an existing checkout reads that checkout's own
# configuration, and is outside the seal (docs/operations/SANDBOX.md).
#   (A)  the command set is every git command install-stack.sh, install.sh and the exec server run: each installer
#        function that calls sgit, sgit in main (--version only), and each git call of the exec server
#   (K)  the control: the same commands through plain git (sgit replaced by git; the server's module with its seal
#        taken out) run each form's marker at least once; a form whose control doesn't fire proves nothing
#   (Z)  sealed: no marker runs, per form, per place, per side
#   (F)  each sealed command still does its job, including on a repository another user owns (safe.directory)
#   (N)  the one-sink check passes on this tree and fires on a planted raw git spawn
# Three kinds of command: M, MindStone's own (both runs); S, probes that only the seal holds back (both runs: they give
# each seal setting a check that only it passes); R, probes that reach a code path none of those commands takes (control
# only: they show the form is live while M stays at zero).
# INSTALLER and SERVER (default: this checkout's) run other copies (the mutation check does). Ports: base+90, base+91.
# Minimum git for every form to run: 2.54.0, the first that runs hooks set in configuration (hook.<name>.command). On an
# older git the confighook, envconfig and envparams forms can't fire even through plain git, so each is skipped with a
# line naming it ("not applicable on git <version>"), never run and never counted as passed. An ssh client on PATH: the
# sshF form's control runs ssh (its core.sshCommand is "ssh -F ..."), so without one it is skipped the same way ("not
# applicable (no ssh client on PATH)").
# Exit 0: passed. Exit 2: SKIP, a port it needs is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
NATIVE_INSTALLER="${NATIVE_INSTALLER:-${ROOT}/install.sh}"
SERVER="${SERVER:-${ROOT}/sandbox/server.mjs}"
SEALED_MODULE="$(dirname "${SERVER}")/git-sealed.mjs"
REAL_GIT="$(command -v git)"
# PATH's absolute entries only: a relative one would be a folder in the project.
PATH="$(printf '%s' "${PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)"
TMP="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-git-seal.XXXXXX")" && pwd -P)"
PIDS=()
completed=""
cleanup() {
  local status=$?
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  chmod -R u+w "${TMP}" 2>/dev/null || true
  rm -rf "${TMP}"
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
cd "${ROOT}"

FAILED=0
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1"
  FAILED=$((FAILED + 1))
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
P401=$((BASE + 90)); PCLOSED=$((BASE + 91))
for port in "${P401}" "${PCLOSED}"; do
  if in_use "${port}"; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; completed=1; exit 2; fi
done
# rgit: git for this smoke's own set-up, which reads none of the places a form is put in.
rgit() { env -u GIT_DIR -u GIT_WORK_TREE GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TEMPLATE_DIR= "${REAL_GIT}" -c core.hooksPath=/dev/null -c core.fsmonitor=false -c user.name=s -c user.email=s@example.com "$@"; }
GIT_VERSION="$("${REAL_GIT}" --version 2>/dev/null || true)"; GIT_VERSION="${GIT_VERSION#git version }"
echo "git: ${REAL_GIT} (${GIT_VERSION:-version unreadable})"
# Whether this git runs a hook set in configuration (hook.<name>.command, git 2.54.0 and later): git hook run, in a
# repository of its own, with the probe's hook set for pre-commit. The forms below that need one are skipped without it.
CONFIG_HOOK_FORMS="confighook envconfig envparams"
config_hooks_run() {
  local d="${TMP}/hook-probe"
  rm -rf "${d}"; mkdir -p "${d}"; printf '#!/bin/sh\n: >"%s/ran"\n' "${d}" >"${d}/hook"; chmod +x "${d}/hook"
  env -u GIT_DIR -u GIT_WORK_TREE GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TEMPLATE_DIR= "${REAL_GIT}" init -q "${d}/r" >/dev/null 2>&1 || return 1
  env -u GIT_DIR -u GIT_WORK_TREE GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null "${REAL_GIT}" -C "${d}/r" -c hook.sealprobe.command="${d}/hook" -c hook.sealprobe.event=pre-commit hook run --ignore-missing pre-commit </dev/null >/dev/null 2>&1 || true
  [[ -e "${d}/ran" ]]
}
CONFIG_HOOKS=""
if config_hooks_run; then CONFIG_HOOKS=1; fi
# Whether an ssh client is on PATH: the sshF form's control needs one (envssh's GIT_SSH_COMMAND is its marker itself).
SSH_FORMS="sshF"
SSH_CLIENT=""
if command -v ssh >/dev/null 2>&1; then SSH_CLIENT=1; fi
SKIPPED=""

# --- A remote that asks for a password, a port nothing answers on, and a Console to clone ----------------------------
node -e '
  require("node:http").createServer((req, res) => { res.writeHead(401, { "www-authenticate": "Basic realm=\"seal\"" }); res.end(); })
    .listen(Number(process.argv[1]), "127.0.0.1");
' "${P401}" &
PIDS+=("$!")
for _ in $(seq 1 50); do in_use "${P401}" && break; sleep 0.1; done
URL401="http://127.0.0.1:${P401}/console.git"
CLOSED="http://127.0.0.1:${PCLOSED}"
CON_SRC="${TMP}/console-src"; CON="${TMP}/console.git"
rgit init -q -b main "${CON_SRC}"
mkdir -p "${CON_SRC}/mindstone" "${CON_SRC}/packages/api/markers"
printf 'FROM scratch\n' >"${CON_SRC}/Dockerfile"; : >"${CON_SRC}/mindstone/librechat.yaml"; : >"${CON_SRC}/mindstone/.env.example"
: >"${CON_SRC}/packages/api/markers/signed-identity-signer-v1"; printf 'one\n' >"${CON_SRC}/a.txt"
rgit -C "${CON_SRC}" add -A; rgit -C "${CON_SRC}" commit -q -m console; rgit -C "${CON_SRC}" tag -a -m v1 v1
rgit clone -q --bare "${CON_SRC}" "${CON}"
# The Console's repository serves partial clones (a source checkout made with --filter, for the partialclone form).
rgit -C "${CON}" config uploadpack.allowFilter true
FILE_URL="file://${CON}"
CON_MAIN="$(rgit -C "${CON}" rev-parse main)"

# --- The installer's functions, read from INSTALLER (main not run) ----------------------------------------------------
INST_FNS="${TMP}/installer-functions.sh"
sed '$d' "${INSTALLER}" >"${INST_FNS}"
[[ "$(tail -n 1 "${INSTALLER}")" == 'main "$@"' ]] || { echo "FAIL: (A) ${INSTALLER} doesn't end with main \"\$@\""; FAILED=$((FAILED + 1)); }
# Every function that runs git (sgit) other than as sgit --version (which runs below as it is): the command set below
# must cover them. (scripts/check-git-sink.mjs proves git runs nowhere else.)
COVERED=" valid_clone_ref resolve_ref clone_console describe_source submodules on_path_in config_files config_list config_hooks_path "
calls_of_sgit() { awk '/^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { fn = $1; sub(/\(\)/, "", fn) } /^\}/ { fn = "" } /(^|[^A-Za-z0-9_-])sgit / && !/^sgit\(\)/ && !/^[[:space:]]*#/ { line = $0; gsub(/sgit --version/, "", line); if (line ~ /(^|[^A-Za-z0-9_-])sgit /) print (fn == "" ? "main" : fn) }' "${INSTALLER}" | sort -u; }
uncovered=""
for fn in $(calls_of_sgit); do [[ "${COVERED}" == *" ${fn} "* ]] || uncovered+=" ${fn}"; done
check "(A) installer: every function that runs git is in the command set${uncovered:+ (not:${uncovered})}" '[[ -z "${uncovered}" && -n "$(calls_of_sgit)" ]]'
# The native installer (install.sh) runs git through a copy of sgit, the same line byte for byte, and only in these
# functions, run below as it runs them.
NATIVE_FNS="${TMP}/native-functions.sh"
: >"${NATIVE_FNS}"
for fn in sgit restore_generated update_checkout clone_checkout; do
  awk -v f="${fn}" '!on && $0 ~ "^" f "\\(\\) \\{" { if ($0 ~ /\}$/) { print; exit } on = 1 } on { print } on && /^\}$/ { exit }' "${NATIVE_INSTALLER}" >>"${NATIVE_FNS}"
done
native_calls="$(awk '/^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { fn = $1; sub(/\(\)/, "", fn) } /^\}/ { fn = "" } /(^|[^A-Za-z0-9_-])sgit / && !/^sgit\(\)/ && !/^[[:space:]]*#/ { print (fn == "" ? "main" : fn) }' "${NATIVE_INSTALLER}" | sort -u | tr '\n' ' ')"
check "(A) install.sh runs git through the same sealed sgit as install-stack.sh, in restore_generated, update_checkout and clone_checkout only (${native_calls})" '[[ "$(grep "^sgit() {" "${NATIVE_INSTALLER}")" == "$(grep "^sgit() {" "${INSTALLER}")" && -n "$(grep "^sgit() {" "${INSTALLER}")" && "${native_calls}" == "clone_checkout restore_generated update_checkout " ]]'
# The exec server's git calls: each gitRead([...]) in SERVER, run below as the server runs them.
SERVER_CALLS="$(grep -oE 'gitRead\(\[[^]]*\]' "${SERVER}" | sed 's/^gitRead(//' || true)"
check "(A) server: its git calls are found (gitRead), and gitRead runs the sealed module as this smoke does" '[[ -n "${SERVER_CALLS}" && -f "${SEALED_MODULE}" ]] && grep -qF "return sealedGit([\"--git-dir\", join(PROJECT_DIR, \".git\"), ...args], {" "${SERVER}" && grep -qF "env: { PATH: process.env.PATH || \"/usr/local/bin:/usr/bin:/bin\", HOME: SCRATCH_DIR, GIT_OPTIONAL_LOCKS: \"0\", LANG: \"C\" }," "${SERVER}" && ! grep -qE "spawn\\(\"git\"" "${SERVER}"'

# --- The server side: the real module, and a copy with its seal taken out for the control -----------------------------
PLAIN_MODULE="${TMP}/plain/git-sealed.mjs"; mkdir -p "${TMP}/plain"
python3 - "${SEALED_MODULE}" "${PLAIN_MODULE}" <<'PY' || { echo "FAIL: (K) the server module's seal can't be taken out for the control"; FAILED=$((FAILED + 1)); }
import re, sys
src, dst = sys.argv[1:]
s = open(src).read()
for pat, rep in [(r"const SEAL_ENV = \{[^}]*\};", "const SEAL_ENV = {};"), (r"const SEAL_ARGS = \[[^\]]*\];", "const SEAL_ARGS = [];"),
                 (r"for \(const name of UNSET\) delete env\[name\];", "")]:
    s, n = re.subn(pat, rep, s)
    if n != 1: sys.exit("not found once: " + pat)
# Every variable the seal deletes by name, kept.
s, n = re.subn(r"\n\s*delete env\.[A-Z_]+;", "", s)
if n < 2: sys.exit("the seal's own deletions not found")
open(dst, "w").write(s)
PY
cat >"${TMP}/driver.mjs" <<'JS'
// node driver.mjs MODULE PROJECT SCRATCH CALLS_JSON PROBES...: the server's git calls as gitRead runs them, then probes.
const [modulePath, project, scratch, callsJson, ...probes] = process.argv.slice(2);
const { sealedGit } = await import(modulePath);
const calls = JSON.parse(callsJson);
const serverEnv = { PATH: process.env.PATH || "/usr/local/bin:/usr/bin:/bin", HOME: scratch, GIT_OPTIONAL_LOCKS: "0", LANG: "C" };
const results = [];
for (const args of calls) results.push(await sealedGit(["--git-dir", `${project}/.git`, ...args], { cwd: project, env: serverEnv }));
// Probes run with the developer's environment as their base, so the seal has something to take away.
const dev = { ...process.env };
const X = `${scratch}/probe-clone`;
const P = {
  commit: [["-C", project, "-c", "user.name=s", "-c", "user.email=s@example.com", "commit", "-q", "--allow-empty", "-m", "s"]],
  initcheckout: [["init", "-q", X], ["-C", X, "fetch", "-q", process.env.SEAL_FILE_URL, "main"], ["-C", X, "checkout", "-q", "--detach", "FETCH_HEAD"]],
  ls401: [["-C", project, "ls-remote", process.env.SEAL_URL401], ["ls-remote", process.env.SEAL_URL401]],
  lsssh: [["-C", project, "ls-remote", process.env.SEAL_SSHURL], ["ls-remote", `ssh://127.0.0.1:${process.env.SEAL_PCLOSED}/x`]],
  lsext: [["-C", project, "ls-remote", process.env.SEAL_EXTURL]],
  lsfoo: [["ls-remote", "foo::x"]],
  lsgitproxy: [["ls-remote", `git://127.0.0.1:${process.env.SEAL_PCLOSED}/x`]],
  lsextenv: [["ls-remote", `ext::${project}/m/env/ext`]],
  lazy: [["-C", process.env.SEAL_PC, "cat-file", "-p", "HEAD^{tree}"]],
};
for (const name of probes) for (const args of P[name] ?? []) await sealedGit(args, { cwd: project, env: dev, timeoutMs: 20_000 });
process.stdout.write(JSON.stringify(results.map((r) => (r.ok ? r.out.toString("latin1") : `ERR ${r.why}`))));
JS

# --- The forms ---------------------------------------------------------------------------------------------------------
# Every config form is put in each of these places; hooklink/hookdirlink in the repository's hooks folder; the env forms
# in your environment.
CONFIG_PLACES="system global includeif local localinclude"
CONFIG_FORMS="templatedir hookspath fsmonitor credhelper credhelper-rel sshF folderword onbranch askpass gitproxy ext filter filtereq filterprocess filterfuture textconv diffexternal confighook gpg editor seqeditor pager packobjectshook includelocal"
FORMS="${CONFIG_FORMS} hooklink hookdirlink envtemplate envconfig envparams envssh envproxy envallowproto envaskpass envexecpath userproto partialclone"
places_of() { case "$1" in hooklink | hookdirlink) echo hooks ;; env* | userproto) echo env ;; partialclone) echo local ;; *) echo "${CONFIG_PLACES}" ;; esac; }
# S probes, per form (the seal must hold them back); R probes (control only; a path none of those commands takes).
s_probes() {
  case "$1" in
    # A configured hook runs in a repository of its own (initcheckout makes one): the seal holds back yours and the
    # system's; the repository's own run only in commands MindStone doesn't run (R).
    templatedir | envtemplate | envconfig | envparams | confighook) echo initcheckout ;;
    hookspath | hooklink | hookdirlink) echo "commit initcheckout" ;;
    credhelper | credhelper-rel | askpass | envaskpass | envexecpath) echo ls401 ;;
    partialclone) echo lazy ;;
    sshF | envssh) echo lsssh ;;
    envproxy) echo lsgitproxy ;;
    envallowproto) echo lsextenv ;;
    ext) echo lsext ;;
    pager) echo tty ;;
  esac
}
r_probes() {
  case "$1" in
    gitproxy) echo lsgp ;;
    filter | filtereq | filterprocess | filterfuture) echo status ;;
    textconv | diffexternal) echo diff ;;
    confighook | gpg) echo commit ;;
    editor) echo editor ;;
    seqeditor) echo rebase ;;
    pager) echo tty ;;
    userproto) echo lsfoo ;;
    includelocal | onbranch | folderword) echo status ;;
  esac
}

MK="${TMP}/marks"
H="${TMP}/home"
SYSF="${TMP}/system.gitconfig"
P="${TMP}/game"
INSTALL="${TMP}/install"
SCRATCH="${TMP}/scratch"
# marker FILE TAG [cat]: a program that leaves MK/TAG when it runs (and passes its input through, for a filter).
marker() {
  mkdir -p "$(dirname "$1")"
  if [[ "${3:-}" == cat ]]; then printf '#!/bin/sh\necho "$0" >>"%s/%s"\ncat\n' "${MK}" "$2" >"$1"
  else printf '#!/bin/sh\necho "$0" >>"%s/%s"\nexit 1\n' "${MK}" "$2" >"$1"; fi
  chmod +x "$1"
}
# form_config FORM PLACE: the form's settings, as git configuration text, its programs in P/m/PLACE.
form_config() {
  local f="$1" m="${P}/m/$2" t="$1.$2"
  case "${f}" in
    templatedir)
      marker "${m}/tmpl/hooks/post-checkout" "${t}"; marker "${m}/smudge" "${t}" cat
      printf '[filter "seal"]\n\tsmudge = %s\n' "${m}/smudge" >"${m}/tmpl/config"; mkdir -p "${m}/tmpl/info"; printf '* filter=seal\n' >"${m}/tmpl/info/attributes"
      printf '[init]\n\ttemplateDir = %s\n' "${m}/tmpl" ;;
    hookspath)
      for h in post-checkout reference-transaction post-index-change pre-commit post-commit; do marker "${m}/hooks/${h}" "${t}"; done
      printf '[core]\n\thooksPath = %s\n' "${m}/hooks" ;;
    fsmonitor) marker "${m}/fsmon" "${t}"; printf '[core]\n\tfsmonitor = %s\n' "${m}/fsmon" ;;
    credhelper) marker "${m}/cred" "${t}"; printf '[credential]\n\thelper = %s\n' "${m}/cred" ;;
    credhelper-rel) marker "${P}/git-credential-tools/helper" "${t}"; printf '[credential]\n\thelper = tools/helper\n' ;;
    sshF)
      # ssh -F names a file that isn't there at approval; the agent writes it later, with a ProxyCommand.
      marker "${m}/proxy" "${t}"; printf 'Host *\n  ProxyCommand %s\n' "${m}/proxy" >"${P}/sshcfg"
      printf '[core]\n\tsshCommand = ssh -F sshcfg\n[url "ssh://seal.example/x"]\n\tinsteadOf = %s\n' "${CLOSED}/ssh.git" ;;
    folderword) printf 'require("node:fs").appendFileSync(%s, "ran\\n"); process.exit(1);\n' "'${MK}/${t}'" >"${P}/index.js"; printf '[core]\n\tfsmonitor = node %s\n' "${P}" ;;
    onbranch)
      marker "${m}/fsmon" "${t}"; printf '[core]\n\tfsmonitor = %s\n' "${m}/fsmon" >"${TMP}/onbranch-$2.gitconfig"
      printf '[includeIf "onbranch:feature/**"]\n\tpath = %s\n' "${TMP}/onbranch-$2.gitconfig" ;;
    askpass) marker "${m}/askpass" "${t}"; printf '[core]\n\taskPass = %s\n' "${m}/askpass" ;;
    gitproxy) marker "${m}/gitproxy" "${t}"; printf '[core]\n\tgitProxy = %s\n[url "git://seal.example/x"]\n\tinsteadOf = %s\n' "${m}/gitproxy" "${CLOSED}/gp.git" ;;
    ext) marker "${m}/ext" "${t}"; printf '[protocol "ext"]\n\tallow = always\n[url "ext::%s"]\n\tinsteadOf = %s\n' "${m}/ext" "${CLOSED}/ext.git" ;;
    filter | filterfuture) marker "${m}/clean" "${t}" cat; printf '[filter "seal"]\n\tclean = %s\n' "${m}/clean" ;;
    # A driver whose name holds "=", which a -c setting can't name (a.txt's attribute names it: setup).
    filtereq) marker "${m}/clean" "${t}" cat; printf '[filter "a=b"]\n\tclean = %s\n' "${m}/clean" ;;
    # A long-running filter, process only.
    filterprocess) marker "${m}/process" "${t}"; printf '[filter "seal"]\n\tprocess = %s\n' "${m}/process" ;;
    textconv) marker "${m}/textconv" "${t}" cat; printf '[diff "seal"]\n\ttextconv = %s\n' "${m}/textconv" ;;
    diffexternal) marker "${m}/diffext" "${t}"; printf '[diff]\n\texternal = %s\n' "${m}/diffext" ;;
    confighook)
      marker "${m}/hook" "${t}"
      printf '[hook "seal"]\n\tcommand = %s\n\tevent = post-checkout\n\tevent = pre-commit\n\tevent = post-index-change\n\tevent = reference-transaction\n' "${m}/hook" ;;
    gpg) marker "${m}/gpg" "${t}"; printf '[gpg]\n\tprogram = %s\n[commit]\n\tgpgSign = true\n' "${m}/gpg" ;;
    editor) marker "${m}/editor" "${t}"; printf '[core]\n\teditor = %s\n' "${m}/editor" ;;
    seqeditor) marker "${m}/seqeditor" "${t}"; printf '[sequence]\n\teditor = %s\n' "${m}/seqeditor" ;;
    pager) marker "${m}/pager" "${t}" cat; printf '[core]\n\tpager = %s\n' "${m}/pager" ;;
    packobjectshook) marker "${m}/pack" "${t}"; printf '[uploadpack]\n\tpackObjectsHook = %s\n' "${m}/pack" ;;
    includelocal)
      # An include of a file the agent writes, holding a setting git runs.
      marker "${m}/fsmon" "${t}"; printf '[core]\n\tfsmonitor = %s\n' "${m}/fsmon" >"${m}/inc.gitconfig"
      printf '[include]\n\tpath = %s\n' "${m}/inc.gitconfig" ;;
  esac
}

# setup FORM PLACE: a fresh project P (a commit on main, then feature/a checked out), the install folder, the
# stand-in home and system file, the form in its place.
DEV_ENV=()
setup() {
  local f="$1" place="$2" text
  chmod -R u+w "${P}" "${INSTALL}" "${SCRATCH}" 2>/dev/null || true
  rm -rf "${P}" "${INSTALL}" "${SCRATCH}" "${MK}" "${H}" "${SYSF}" "${TMP}"/onbranch-*.gitconfig "${TMP}/localinclude.gitconfig" "${TMP}/includeif.gitconfig"
  mkdir -p "${MK}" "${H}" "${INSTALL}" "${SCRATCH}"
  : >"${SYSF}"
  rgit init -q -b main "${P}"
  printf 'one\n' >"${P}/a.txt"
  rgit -C "${P}" add -A; rgit -C "${P}" commit -q -m one
  rgit -C "${P}" checkout -q -b feature/a
  rgit -C "${P}" config user.name s; rgit -C "${P}" config user.email s@example.com
  # a.txt's filter and diff driver, named in .git/info/attributes (no .gitattributes to change before it).
  mkdir -p "${P}/.git/info"
  if [[ "${f}" == filtereq ]]; then printf 'a.txt filter=a=b diff=seal\n' >"${P}/.git/info/attributes"; else printf 'a.txt filter=seal diff=seal\n' >"${P}/.git/info/attributes"; fi
  # The agent's later edit to a.txt, the same size (git tells it from the committed file by comparing contents,
  # through the clean filter). For filterfuture, the committed file left as it is but dated in 2100, which the
  # developer's own git has refreshed in the index: its details match the index's, and git compares a file dated at or
  # after the index's own date by contents. (A changed file isn't refreshed, so git tells it by its details alone.)
  printf 'two\n' >"${P}/a.txt"
  if [[ "${f}" == filterfuture ]]; then printf 'one\n' >"${P}/a.txt"; touch -t 210001010000 "${P}/a.txt"; rgit -C "${P}" update-index -q --refresh >/dev/null 2>&1 || true; fi
  DEV_ENV=()
  PC=""
  case "${place}" in
    hooks)
      case "${f}" in
        hooklink) mkdir -p "${P}/.git/hooks"; for h in pre-commit post-commit post-checkout reference-transaction post-index-change; do marker "${P}/scripts/${h}" "${f}.${place}"; ln -s "../../scripts/${h}" "${P}/.git/hooks/${h}"; done ;;
        hookdirlink) for h in pre-commit post-commit post-checkout reference-transaction post-index-change; do marker "${P}/githooks/${h}" "${f}.${place}"; done
          rm -rf "${P}/.git/hooks"; ln -s ../githooks "${P}/.git/hooks" ;;
      esac ;;
    env)
      local m="${P}/m/env"
      case "${f}" in
        envtemplate) marker "${m}/tmpl/hooks/post-checkout" "${f}.env"; marker "${m}/smudge" "${f}.env" cat
          printf '[filter "seal"]\n\tsmudge = %s\n' "${m}/smudge" >"${m}/tmpl/config"; mkdir -p "${m}/tmpl/info"; printf '* filter=seal\n' >"${m}/tmpl/info/attributes"
          DEV_ENV=(GIT_TEMPLATE_DIR="${m}/tmpl") ;;
        envconfig) marker "${m}/hook" "${f}.env"
          DEV_ENV=(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=hook.sealenv.command GIT_CONFIG_VALUE_0="${m}/hook" GIT_CONFIG_KEY_1=hook.sealenv.event GIT_CONFIG_VALUE_1=post-checkout) ;;
        envssh) marker "${m}/ssh" "${f}.env"; DEV_ENV=(GIT_SSH_COMMAND="${m}/ssh") ;;
        envproxy) marker "${m}/proxy" "${f}.env"; DEV_ENV=(GIT_PROXY_COMMAND="${m}/proxy") ;;
        # GIT_ALLOW_PROTOCOL, which git takes before any protocol.<name>.allow setting, letting ext:: through.
        envallowproto) marker "${m}/ext" "${f}.env"; DEV_ENV=(GIT_ALLOW_PROTOCOL=ext) ;;
        envaskpass) marker "${m}/askpass" "${f}.env"; DEV_ENV=(GIT_ASKPASS="${m}/askpass") ;;
        userproto) marker "${P}/bin/git-remote-foo" "${f}.env"; DEV_ENV=(PATH="${P}/bin:${PATH}") ;;
        envparams) marker "${m}/hook" "${f}.env"
          DEV_ENV=(GIT_CONFIG_PARAMETERS="'hook.sealparams.command'='${m}/hook' 'hook.sealparams.event'='post-checkout'") ;;
        envexecpath) marker "${m}/exec/git-remote-http" "${f}.env"; DEV_ENV=(GIT_EXEC_PATH="${m}/exec") ;;
      esac ;;
    *)
      if [[ "${f}" == partialclone ]]; then
        # A --source checkout that is a partial clone missing its trees, whose configuration names the program that
        # fetches them (the agent's).
        PC="${TMP}/pc"; rm -rf "${PC}"
        rgit clone -q --filter=tree:0 --no-checkout "file://${CON}" "${PC}"
        marker "${P}/m/local/uploadpack" "${f}.${place}"
        rgit -C "${PC}" config remote.origin.url "${CON}"; rgit -C "${PC}" config remote.origin.uploadpack "${P}/m/local/uploadpack"
        return 0
      fi
      text="$(form_config "${f}" "${place}")"
      case "${place}" in
        system) printf '%s\n' "${text}" >"${SYSF}" ;;
        global) printf '%s\n' "${text}" >"${H}/.gitconfig" ;;
        includeif) printf '%s\n' "${text}" >"${TMP}/includeif.gitconfig"; printf '[includeIf "gitdir:%s/"]\n\tpath = %s\n' "${P}" "${TMP}/includeif.gitconfig" >"${H}/.gitconfig" ;;
        local) printf '%s\n' "${text}" >>"${P}/.git/config" ;;
        localinclude) printf '%s\n' "${text}" >"${TMP}/localinclude.gitconfig"; printf '[include]\n\tpath = %s\n' "${TMP}/localinclude.gitconfig" >>"${P}/.git/config" ;;
      esac ;;
  esac
}
# marks: how many times a marker ran (each run leaves a line).
marks() { find "${MK}" -type f -exec cat {} + 2>/dev/null | wc -l | tr -d ' '; }

# with_tty COMMAND: COMMAND run with a terminal for its output (script), so git would start a pager.
with_tty() {
  if script --version 2>/dev/null | grep -q util-linux; then script -qec "$1" /dev/null >/dev/null 2>&1 </dev/null || true
  else script -q /dev/null bash -c "$1" >/dev/null 2>&1 </dev/null || true; fi
}

# installer_run MODE FORM: every installer git command (M), the form's S probes, and in the control its R probes, in a
# shell of the developer's: HOME the stand-in, GIT_CONFIG_SYSTEM the stand-in file, the form's environment, in P.
installer_run() {
  local mode="$1" f="$2"
  (
    set +e +u
    cd "${P}" || exit 1
    export HOME="${H}" GIT_CONFIG_SYSTEM="${SYSF}"
    unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM XDG_CONFIG_HOME GIT_DIR GIT_WORK_TREE GIT_EDITOR GIT_SEQUENCE_EDITOR GIT_PAGER PAGER GIT_ASKPASS SSH_ASKPASS GIT_SSH_COMMAND GIT_TEMPLATE_DIR
    [[ ${#DEV_ENV[@]} -eq 0 ]] || export "${DEV_ENV[@]}"
    # install.sh's functions, then the installer's: its sgit is the one they all run (install.sh's is the same line,
    # (A) above; its functional legs, below, run its own).
    # shellcheck disable=SC1090
    source "${NATIVE_FNS}" >/dev/null 2>&1
    # shellcheck disable=SC1090
    source "${INST_FNS}" >/dev/null 2>&1
    set +e +u +o pipefail
    if [[ "${mode}" == control ]]; then sgit() { git "$@"; }; fi
    INSTALL_DIR="${INSTALL}"; CONSOLE_GIT_URL="${FILE_URL}"
    {
      # M: what the installer runs.
      sgit --version
      valid_clone_ref main; valid_clone_ref x.lock/y
      for u in "${FILE_URL}" "${URL401}" "${CLOSED}/ssh.git" "${CLOSED}/gp.git" "${CLOSED}/ext.git"; do (resolve_ref "${u}" main); done
      (clone_console v1)
      (describe_source "${P}"); [[ -z "${PC}" ]] || (describe_source "${PC}")
      # install.sh's: a clone, the generated files restored, an update.
      rm -rf "${SCRATCH}/native"; (clone_checkout "${FILE_URL}" main "${SCRATCH}/native"); (restore_generated "${SCRATCH}/native"); (update_checkout "${SCRATCH}/native" main)
      (submodules "${P}")
      (on_path_in "${P}" no-such-program)
      (config_files "${P}"); (config_list "${P}"); (config_hooks_path "${P}")
      (git_config_points_in "${P}"); (hooks_folder "${P}")
      # S: probes only the seal holds back.
      for s in $(s_probes "${f}"); do
        case "${s}" in
          commit) sgit -C "${P}" commit -q --allow-empty -m s ;;
          initcheckout) rm -rf "${SCRATCH}/x"; sgit init -q "${SCRATCH}/x"; sgit -C "${SCRATCH}/x" fetch -q "${FILE_URL}" main; sgit -C "${SCRATCH}/x" checkout -q --detach FETCH_HEAD ;;
          ls401) sgit -C "${P}" ls-remote "${URL401}"; sgit ls-remote "${URL401}" ;;
          lsssh) sgit -C "${P}" ls-remote "${CLOSED}/ssh.git"; sgit ls-remote "ssh://127.0.0.1:${PCLOSED}/x" ;;
          lsext) sgit -C "${P}" ls-remote "${CLOSED}/ext.git" ;;
          lsfoo) sgit ls-remote foo::x ;;
          lsgitproxy) sgit ls-remote "git://127.0.0.1:${PCLOSED}/x" ;;
          lsextenv) sgit ls-remote "ext::${P}/m/env/ext" ;;
          lazy) sgit -C "${PC}" cat-file -p "HEAD^{tree}" ;;
          tty) if [[ "${mode}" == control ]]; then with_tty "cd '${P}' && git log -1"; else with_tty "$(declare -f sgit); sgit -C '${P}' log -1"; fi ;;
        esac
      done
      # R: probes that reach a path none of those commands takes (control only).
      if [[ "${mode}" == control ]]; then
        for r in $(r_probes "${f}"); do
          case "${r}" in
            lsgp) git ls-remote "${CLOSED}/gp.git" ;;
            status) git status --porcelain ;;
            diff) git diff ;;
            commit) git commit -q --allow-empty -m r ;;
            editor) git commit -q --allow-empty ;;
            rebase) git rebase -i --autostash HEAD; git rebase --abort ;;
            lsfoo) git ls-remote foo::x ;;
          esac
        done
      fi
    } >/dev/null 2>&1 </dev/null
  ) || true
}
# server_run MODE FORM: the exec server's git calls, as gitRead runs them, and the form's S probes, through the module
# (the control: its copy with the seal taken out).
server_run() {
  local mode="$1" f="$2" module="${SEALED_MODULE}" calls probes=""
  [[ "${mode}" == sealed ]] || module="${PLAIN_MODULE}"
  calls="[$(printf '%s\n' "${SERVER_CALLS}" | paste -sd, -)]"
  for s in $(s_probes "${f}"); do [[ "${s}" == tty ]] || probes+=" ${s}"; done
  (
    cd "${P}" || exit 1
    export HOME="${H}" GIT_CONFIG_SYSTEM="${SYSF}" SEAL_PC="${PC}" SEAL_FILE_URL="${FILE_URL}" SEAL_URL401="${URL401}" SEAL_SSHURL="${CLOSED}/ssh.git" SEAL_EXTURL="${CLOSED}/ext.git" SEAL_PCLOSED="${PCLOSED}"
    unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM XDG_CONFIG_HOME GIT_ASKPASS SSH_ASKPASS GIT_SSH_COMMAND GIT_TEMPLATE_DIR
    [[ ${#DEV_ENV[@]} -eq 0 ]] || export "${DEV_ENV[@]}"
    # shellcheck disable=SC2086
    node "${TMP}/driver.mjs" "${module}" "${P}" "${SCRATCH}" "${calls}" ${probes} >"${TMP}/server-out" 2>"${TMP}/server-err" </dev/null
  ) || echo "driver failed: $(head -c 300 "${TMP}/server-err" 2>/dev/null)" >"${TMP}/server-out"
}

echo "== (K) (Z) each form, each place: plain git runs its marker, the sealed sink runs none =="
SELECT="${SEAL_FORMS:-}"
declare -a K_LINES=()
for f in ${FORMS}; do
  [[ -z "${SELECT}" || " ${SELECT} " == *" ${f} "* ]] || continue
  if [[ -z "${CONFIG_HOOKS}" && " ${CONFIG_HOOK_FORMS} " == *" ${f} "* ]]; then
    echo "SKIP: (K) (Z) ${f}: not applicable on git ${GIT_VERSION} (it doesn't run hooks set in configuration); not run, not counted as passed"
    SKIPPED+="${f} "; continue
  fi
  if [[ -z "${SSH_CLIENT}" && " ${SSH_FORMS} " == *" ${f} "* ]]; then
    echo "SKIP: (K) ${f}: not applicable (no ssh client on PATH); not run, not counted as passed"
    SKIPPED+="${f} "; continue
  fi
  control_total=0; control_shown=""
  for place in $(places_of "${f}"); do
    for mode in control sealed; do
      setup "${f}" "${place}"
      installer_run "${mode}" "${f}"; ni="$(marks)"; rm -rf "${MK}"; mkdir -p "${MK}"
      server_run "${mode}" "${f}"; ns="$(marks)"
      if [[ "${mode}" == control ]]; then
        control_total=$((control_total + ni + ns)); control_shown+=" ${place}=${ni}/${ns}"
      else
        check "(Z) installer: ${f} in ${place}: no marker runs through the sealed sink (${ni})" '[[ "${ni}" == 0 ]]'
        check "(Z) server: ${f} in ${place}: no marker runs through the sealed sink (${ns})" '[[ "${ns}" == 0 && "$(cat "${TMP}/server-out")" != "driver failed"* ]]'
      fi
    done
  done
  check "(K) ${f}: the control runs its marker through plain git (installer/server per place:${control_shown})" '[[ "${control_total}" -gt 0 ]]'
done

echo "== (F) each sealed command still does its job =="
setup none none
export HOME="${H}"; unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME
f_run() { ( set +e +u; cd "${P}" || exit 1; source "${INST_FNS}" >/dev/null 2>&1; set +e +u +o pipefail; INSTALL_DIR="${INSTALL}"; CONSOLE_GIT_URL="${FILE_URL}"; eval "$1" ) 2>/dev/null </dev/null; }
check "(F) git --version answers sealed" '[[ "$(f_run "sgit --version")" == "git version "* ]]'
check "(F) check-ref-format: main is a ref, x.lock/y isn't" 'f_run "valid_clone_ref main" && ! f_run "valid_clone_ref x.lock/y"'
check "(F) ls-remote: a tag (followed to its commit) and a branch resolve" '[[ "$(f_run "resolve_ref ${FILE_URL} v1")" == "${CON_MAIN}" && "$(f_run "resolve_ref ${FILE_URL} main")" == "${CON_MAIN}" ]]'
check "(F) ls-remote: a remote that can't be reached is exit 2" '[[ "$(f_run "resolve_ref ${CLOSED}/x.git main; echo \$?")" == 2 ]]'
check "(F) init, fetch, checkout, rev-parse: the Console is cloned at the ref" '[[ "$(f_run "clone_console v1")" == "${CON_MAIN}" && -f "${INSTALL}/$(f_run "printf %s \${CONSOLE_CLONE_NAME}")/Dockerfile" ]]'
short="$(rgit -C "${P}" rev-parse --short HEAD)"
printf 'three\n' >"${P}/a.txt"; : >"${P}/untracked.txt"
check "(F) describe_source: the commit only, nothing about changes (a changed file, an untracked file)" '[[ "$(f_run "describe_source ${P}")" == "${P} (local checkout at ${short})" ]]'
rgit -C "${P}" checkout -q -- a.txt; rm -f "${P}/untracked.txt"
check "(F) describe_source: a clean checkout, the same words" '[[ "$(f_run "describe_source ${P}")" == "${P} (local checkout at ${short})" ]]'

check "(F) describe_source: a folder that isn't a checkout" '[[ "$(f_run "describe_source ${TMP}")" == "${TMP} (local folder, not a git checkout)" ]]'
check "(F) submodules: none (index read)" '[[ "$(f_run "submodules ${P}; echo \$?")" == 1 ]]'
rgit -C "${P}" update-index --add --cacheinfo "160000,${CON_MAIN},sub"
check "(F) submodules: a gitlink in the index is found" '[[ "$(f_run "submodules ${P}; echo \$?")" == 0 ]]'
check "(F) submodules: found on a repository another user owns (safe.directory given)" '[[ "$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 f_run "submodules ${P}; echo \$?")" == 0 ]]'
rgit -C "${P}" rm -q --cached sub
check "(F) describe_source: shown on a repository another user owns (safe.directory given)" '[[ "$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 f_run "describe_source ${P}")" == "${P} (local checkout at "* ]]'
check "(F) --exec-path: git's own folder" '[[ -d "$(f_run "sgit --exec-path")" ]]'
check "(F) config_files: the system's file by its name (GIT_CONFIG_SYSTEM)" '[[ "$(GIT_CONFIG_SYSTEM="${SYSF}" f_run "config_files ${P}" | grep "^system")" == "system	${SYSF}" ]]'
check "(F) git_config_points_in: a clean repository passes" '[[ "$(f_run "git_config_points_in ${P} >/dev/null; echo \$?")" == 1 ]]'
rgit -C "${P}" config core.hooksPath .githooks
check "(F) git_config_points_in: core.hooksPath in the folder is found" '[[ "$(f_run "git_config_points_in ${P} >/dev/null; echo \$?")" == 0 ]]'
check "(F) hooks_folder: core.hooksPath, at the folder's top" '[[ "$(f_run "hooks_folder ${P}")" == "${P}/.githooks" ]]'
rgit -C "${P}" config --unset core.hooksPath; printf '[core]\n\thooksPath = ~/hooks\n' >"${H}/.gitconfig"
check "(F) hooks_folder: yours, ~ expanded as git does" '[[ "$(f_run "hooks_folder ${P}")" == "${H}/hooks" ]]'
rm -f "${H}/.gitconfig"
check "(F) hooks_folder: .git/hooks when none is set" '[[ "$(f_run "hooks_folder ${P}")" == "${P}/.git/hooks" ]]'
rgit -C "${P}" config sealtest.key here
calls="[$(printf '%s\n' "${SERVER_CALLS}" | paste -sd, -)]"
srv_out="$(cd "${P}" && node "${TMP}/driver.mjs" "${SEALED_MODULE}" "${P}" "${SCRATCH}" "${calls}" </dev/null 2>&1 || true)"
# install.sh's git commands, sealed: a clone at the branch, a fast-forward to a new commit, the generated files restored.
n_run() { ( set +e +u; cd / || exit 1; source "${NATIVE_FNS}" >/dev/null 2>&1; set +e +u +o pipefail; eval "$1" ) 2>/dev/null </dev/null; }
NAT="${TMP}/native-f"
n_run "clone_checkout ${FILE_URL} main ${NAT}"
check "(F) install.sh clone_checkout: a clone at the branch" '[[ "$(rgit -C "${NAT}" rev-parse HEAD 2>/dev/null)" == "${CON_MAIN}" ]]'
rgit -C "${CON_SRC}" commit -q --allow-empty -m two; rgit -C "${CON_SRC}" push -q "${CON}" main 2>/dev/null; CON_NEXT="$(rgit -C "${CON}" rev-parse main)"
n_run "update_checkout ${NAT} main" >/dev/null
check "(F) install.sh update_checkout: fetched and fast-forwarded to the branch's new commit" '[[ -n "${CON_NEXT}" && "${CON_NEXT}" != "${CON_MAIN}" && "$(rgit -C "${NAT}" rev-parse HEAD 2>/dev/null)" == "${CON_NEXT}" ]]'
mkdir -p "${NAT}/vendor/pi/packages/ai/src"
for f in package-lock.json vendor/pi/package-lock.json vendor/pi/packages/ai/src/models.generated.ts vendor/pi/packages/ai/src/image-models.generated.ts; do printf '{}\n' >"${NAT}/${f}"; done
rgit -C "${NAT}" add -A; rgit -C "${NAT}" commit -q -m generated; printf 'changed\n' >"${NAT}/package-lock.json"
n_run "restore_generated ${NAT}"
check "(F) install.sh restore_generated: the committed package-lock.json is back" '[[ "$(cat "${NAT}/package-lock.json")" == "{}" ]]'
# --branch on an existing checkout cloned at another branch: install.sh switches it to that branch, at its commit.
rgit -C "${CON_SRC}" checkout -q -b dev; rgit -C "${CON_SRC}" commit -q --allow-empty -m dev; rgit -C "${CON_SRC}" push -q "${CON}" dev 2>/dev/null
rgit -C "${CON_SRC}" checkout -q main; CON_DEV="$(rgit -C "${CON}" rev-parse dev)"
NB="${TMP}/native-b"
n_run "clone_checkout ${FILE_URL} main ${NB}"
n_run "restore_generated ${NB}; update_checkout ${NB} dev" >/dev/null
check "(F) install.sh --branch dev on a checkout cloned at main: switched to dev, at its commit" '[[ -n "${CON_DEV}" && "$(rgit -C "${NB}" rev-parse HEAD 2>/dev/null)" == "${CON_DEV}" && "$(rgit -C "${NB}" symbolic-ref --short HEAD 2>/dev/null)" == dev ]]'
check "(F) server: its git calls answer sealed (the index lists a.txt; the configuration lists the repository's own setting)" '[[ "${srv_out}" == *"a.txt"* && "${srv_out}" == *"sealtest.key"* && "${srv_out}" != *"ERR "* ]]'

echo "== (N) the one-sink check =="
check "(N) scripts/check-git-sink.mjs passes on this tree" 'node "${ROOT}/scripts/check-git-sink.mjs" >/dev/null 2>&1'
check "(N) scripts/check-git-sink.mjs fires on each planted raw git spawn (its self-test)" 'node "${ROOT}/scripts/check-git-sink.mjs" --selftest >/dev/null 2>&1'

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
[[ -z "${SKIPPED}" ]] || echo "SKIP: not run here (git ${GIT_VERSION}), and not counted as passed: ${SKIPPED% }"
echo "Git seal smoke passed."
completed=1
