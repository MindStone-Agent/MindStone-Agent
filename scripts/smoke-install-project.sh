#!/usr/bin/env bash
# install-stack.sh and its compose project name (#483): a second install in another folder never takes
# over a stack of the same name. docker, curl and git are stubbed, nothing is started: the docker stub
# records every call, and keeps the containers a `compose up` would leave (project, folder, running or
# stopped) in a rows file, which is what it answers `docker ps -a --filter label=... --format ...` from.
# A case can also write that file itself (a fixture).
#   (a) two folders: the second refuses by default, goes ahead with MINDSTONE_PROJECT=other, and the
#       first is left as it was (its files, its containers, no compose call names it)
#   (a2) the same under a name of your own, and for an install into the default folder (no --dir)
#   (b) an update of the same folder goes ahead: run as `bash -s` (curl | bash) and as `bash <file>`,
#       from a folder that is neither the install nor the script's
#   (c) the folder recorded through a symlink: the same folder goes ahead; a link to another one refuses
#   (d) the recorded folder no longer exists: refused, naming it, the other name first, then the removal
#   (d2) this install's own folder was deleted and is installed into again: it goes ahead, as before
#   (d3) a running stack in a folder this installer can't open (another user's, WSL, remote): refused, no
#        removal offered; the same when docker can't say whether it runs; stopped, the removal is offered
#   (e) the other stack's containers are stopped: still refused
#   (f) a COMPOSE_PROJECT_NAME left in the shell: the check uses the name compose gets (from the installer)
#   (g) several folders for one name; a container with no folder label; docker ps -a failing (with and
#       without a message); a name compose can't use; a label line ending in a CR; a line that isn't
#       a label (the rest of one with a line break); a folder whose name ends in a space; a label
#       recorded through a link since pointed at this folder
#   (h) install-stack.ps1, checked by its text (pwsh, where installed, also parses it)
#   (i) where the sh check runs: at a terminal, before a port is checked and before anything is asked
# Every install folder here has a space in its path. Ports: MINDSTONE_SMOKE_PORT_BASE+1 to +5 (+5 is
# held by a listener of the smoke's own, as a busy port).
# INSTALLER and PS1_INSTALLER run other copies (the mutation harness does); SMOKE_ONLY=ps1 runs (h)
# alone; SMOKE_KEEP_GOING=1 reports every failed check, then exits 1. Exit 0: passed. Exit 2: SKIP, a
# port it needs is in use here, nothing was checked. Any other non-zero: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
PS1_INSTALLER="${PS1_INSTALLER:-${ROOT}/install-stack.ps1}"
# Absolute: the installer runs from other folders.
INSTALLER="$(cd "$(dirname "${INSTALLER}")" && pwd)/$(basename "${INSTALLER}")"
TMP_DIR="$(cd -P "$(mktemp -d)" && pwd -P)"
HOLDER=""
cleanup() {
  if [[ -n "${HOLDER}" ]]; then kill "${HOLDER}" >/dev/null 2>&1 || true; wait "${HOLDER}" >/dev/null 2>&1 || true; fi
  chmod -R u+rwx "${TMP_DIR}" 2>/dev/null || true
  rm -rf "${TMP_DIR}"
}
trap 'status=$?; cleanup; if [[ "${status}" -eq 0 && "${SMOKE_REACHED_END:-}" != "1" ]]; then echo "Install project smoke stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
cd "${ROOT}"

FAILED=0
out=""
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1" >&2
  if [[ -n "${SMOKE_KEEP_GOING:-}" ]]; then FAILED=$((FAILED + 1)); return 0; fi
  echo "--- last output:" >&2; printf '%s\n' "${out}" | tail -n 12 >&2; exit 1
}

# --- (h) install-stack.ps1, by its text ---------------------------------------------------------
ps1_checks() {
  echo "== (h) install-stack.ps1: the same check, read from its text =="
  local results line
  # The checks are written to a file first: a heredoc inside $( ) is scanned for quotes and parentheses by
  # bash, so JavaScript text there can break the script's parse.
  cat >"${TMP_DIR}/ps1-checks.js" <<'NODE'
const s = require("fs").readFileSync(process.argv[2], "utf8");
const out = [];
const t = (name, ok) => out.push(`${ok ? "PASS" : "MISS"}\t${name}`);
const start = s.indexOf("    function Assert-ProjectOwner([string]$Name) {");
const end = start < 0 ? -1 : s.indexOf("\n    }\n", start);
const body = start < 0 || end < 0 ? "" : s.slice(start, end);
t("the check exists as a function of its own", body.length > 0);
const at = (re) => { const m = re.exec(s); return m ? m.index : -1; };
const calls = s.split("\n").filter((l) => /^\s+Assert-ProjectOwner\b/.test(l));
const call = at(/\n\s+Assert-ProjectOwner \$S\.Project\n/);
const name = at(/\n\s+\$S\.Project = Get-Setting 'COMPOSE_PROJECT_NAME' '' 'MINDSTONE_PROJECT' 'mindstone-stack'\n/);
const ports = at(/\n\s+\$consolePort = Select-Port /);
const folder = at(/\n\s+Initialize-InstallDir\s*\n/);
const up = s.indexOf("'up', '-d'");
const docker = at(/\n\s+\$info = Invoke-Native -FilePath \$S\.Docker -ArgumentList @\('info'/);
t("it is called once, on the name the installer resolved ($S.Project)", calls.length === 1 && call > 0);
t("it is called after Docker is checked and the name is set", call > docker && docker > 0 && call > name && name > 0);
t("it is called before the ports, the folder and compose up", call > 0 && call < ports && call < folder && call < up && ports > 0 && folder > 0 && up > 0);
t("it lists stopped containers too, by the project label, reading the working_dir label",
  body.includes(`@('ps', '-a', '--filter', "label=com.docker.compose.project=$Name", '--format', 'dir={{.Label "com.docker.compose.project.working_dir"}}')`));
t("it reads one folder per line, never split on spaces", body.includes('-split "\\r?\\n"') && !/-split\s+'\\s|-split\s+' '|\.Split\(' '\)|-split\s+"\\s/.test(body));
t("it compares with the install folder, physically, not the script's or the current folder",
  body.includes("$here = $S.InstallDir") && body.includes("Resolve-PhysicalDir -Path $here -FollowLast") && !/\$PSScriptRoot|\$MyInvocation|Get-Location|\$PWD\b|\$PSCommandPath/.test(body));
t("each recorded folder is resolved physically, links and junctions followed", body.includes("$found = Resolve-PhysicalDir -Path $dir -FollowLast"));
t("a recorded folder it can not open refuses: docker unable to say, running, and stopped each with its own message",
  /if \(\$found\.Code -ne 0 -or -not \[IO\.Directory\]::Exists\(\$found\.Path\)\) \{\s*\n(\s+#[^\n]*\n)*\s+\$running = Invoke-Native -FilePath \$S\.Docker -Capture -ArgumentList @\('ps', '-q', '--filter', "label=com\.docker\.compose\.project=\$Name"\)\n\s+if \(\$running\.ExitCode -ne 0\) \{\s*\n\s+Exit-Install "A MindStone stack named \$Name is in Docker, installed at \$dir, a folder this installer can't open from here, and docker ps couldn't say whether it is running\.[^"\n]*"\s*\n\s+\}\s*\n\s+if \(\(\[string\]\$running\.Output\)\.Trim\(\)\) \{\s*\n\s+Exit-Install "A MindStone stack named \$Name is running in Docker, installed at \$dir, a folder this installer can't open from here[^"\n]*"\s*\n\s+\}\s*\n\s+Exit-Install "[^"\n]*a folder that no longer exists/.test(body));
const lineAt = (needle) => { const at = body.indexOf(needle); return at < 0 ? "" : body.slice(at, body.indexOf("\n", at)); };
const runningMsg = lineAt("is running in Docker, installed at $dir");
const unsureMsg = lineAt("and docker ps couldn't say whether it is running");
t("the running refusal offers another name, says what to do for this install moved while it ran, and no removal",
  runningMsg.includes("`$env:MINDSTONE_PROJECT = '<another name>', which leaves that stack alone.") && runningMsg.includes("If that is this install, moved here while it ran, stop its containers and run this again") && !runningMsg.includes("docker rm"));
t("when docker can not say whether it runs: another name, no removal",
  unsureMsg.includes("`$env:MINDSTONE_PROJECT = '<another name>', which leaves that stack alone. Nothing was changed.") && !unsureMsg.includes("docker rm"));
t("a different folder refuses, and the same one goes on", /if \(-not \(Test-SamePath \$found\.Path \$here\)\) \{\s*\n\s*Exit-Install "A MindStone stack named \$Name is already installed at \$dir\./.test(body));
t("a container with no folder label refuses", /if \(-not \$dir\) \{\s*\n\s*Exit-Install "[^"\n]*no folder label/.test(body));
t("docker ps -a failing refuses, with docker's own error when it gave one", /if \(\$listed\.ExitCode -ne 0\) \{\s*\n\s*\$why = \(\$listed\.Errors \+ ' ' \+ \$listed\.Output\)\.Trim\(\)\s*\n\s*if \(\$why\) \{ \$why = ": \$why" \}\s*\n\s*Exit-Install "The installer couldn't list Docker's containers[^"\n]*exit code \$\(\$listed\.ExitCode\)\$why\)/.test(body));
t("the name is checked as one compose can use before the check prints it", /\n\s+\$S\.Project = Get-Setting 'COMPOSE_PROJECT_NAME' '' 'MINDSTONE_PROJECT' 'mindstone-stack'\n\s+if \(\$S\.Project -cnotmatch '\\A\[a-z0-9\]\[a-z0-9_-\]\*\\z'\) \{ Exit-Install 'MINDSTONE_PROJECT must be lowercase letters, digits, - and _\.' \}\n(\s+#[^\n]*\n)*\s+Assert-ProjectOwner \$S\.Project\n/.test(s));
const loop = body.slice(body.indexOf("foreach ($line"));
// The label handling only: it ends where each folder is resolved (the running branch's Output.Trim() comes later).
const labelPart = loop.slice(0, Math.max(0, loop.indexOf("$found = Resolve-PhysicalDir -Path $dir -FollowLast")));
t("label lines keep a trailing space (nothing trims them), and a line that isn't a dir= label refuses",
  labelPart.length > 0 && !/Trim/.test(labelPart) && /if \(-not \$line\) \{ continue \}\s*\n\s*if \(-not \$line\.StartsWith\('dir=', \[StringComparison\]::Ordinal\)\) \{\s*\n\s*Exit-Install "[^"\n]*holds a line break[^"\n]*"\s*\n\s*\}\s*\n\s*\$dir = \$line\.Substring\(4\)/.test(loop));
t("this install's own folder, deleted, goes on: the exact path only, before the deleted-folder refusal",
  /\$found = Resolve-PhysicalDir -Path \$dir -FollowLast\n(\s+#[^\n]*\n)*\s+if \(-not \[IO\.Directory\]::Exists\(\$dir\) -and \(Test-SamePath \$dir \$here\)\) \{ continue \}\n\s+if \(\$found\.Code -ne 0 -or/.test(body));
const gone = body.indexOf("a folder that no longer exists");
const lineEnd = body.indexOf("\n", gone);
const msg = gone < 0 ? "" : body.slice(gone, lineEnd);
t("the deleted-folder message offers another name first, then the removal by the exact filter, volumes kept",
  msg.indexOf("MINDSTONE_PROJECT") >= 0 && msg.indexOf("MINDSTONE_PROJECT") < msg.indexOf("docker rm -f (docker ps -aq --filter `\"label=com.docker.compose.project=$Name`\")") && msg.includes("data volumes ${Name}_* are kept"));
t("the deleted-folder message says what to do for an install moved here",
  msg.includes("If you moved that install here, remove its containers with that command and run this again: its data volumes are used again. Nothing was changed."));
console.log(out.join("\n"));
NODE
  results="$(node "${TMP_DIR}/ps1-checks.js" "${PS1_INSTALLER}")"
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    check "(h) ps1: ${line#*	}" '[[ "${line%%	*}" == PASS ]]'
  done <<<"${results}"
  if command -v pwsh >/dev/null 2>&1; then
    check "(h) ps1: PowerShell parses it" 'pwsh -NoProfile -Command "\$e = \$null; [void][System.Management.Automation.Language.Parser]::ParseFile('"'"'${PS1_INSTALLER}'"'"', [ref]\$null, [ref]\$e); exit ([int](\$e.Count -gt 0))" </dev/null >/dev/null'
  else
    echo "note: pwsh is not installed here, so install-stack.ps1 was checked by its text only, not run or parsed by PowerShell."
  fi
}

if [[ "${SMOKE_ONLY:-}" == ps1 ]]; then
  ps1_checks
  [[ "${FAILED}" == 0 ]] || { echo "${FAILED} check(s) failed." >&2; exit 1; }
  SMOKE_REACHED_END=1
  echo "Install project smoke (ps1 only) passed."
  exit 0
fi

# --- Ports: the installs here are given theirs, so they must be free --------------------------------
BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
P1=$((BASE + 1)); P2=$((BASE + 2)); P3=$((BASE + 3)); P4=$((BASE + 4)); P5=$((BASE + 5))
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
busy=""
for port in "${P1}" "${P2}" "${P3}" "${P4}" "${P5}"; do ! in_use "${port}" || busy="${busy} ${port}"; done
if [[ -n "${busy}" ]]; then
  echo "SKIP: in use on this machine:${busy}. Free them, or set MINDSTONE_SMOKE_PORT_BASE; nothing was checked." >&2
  exit 2
fi

# --- Stand-ins ---------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; mkdir -p "${STUB}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
ROWS="${TMP_DIR}/rows"; : >"${ROWS}"
USERS_DB="${TMP_DIR}/users-db"; : >"${USERS_DB}"
export CALLS ROWS USERS_DB
CON="${TMP_DIR}/console-checkout"
mkdir -p "${CON}/mindstone"
printf 'FROM scratch\n' >"${CON}/Dockerfile"
printf 'version: 1.2.8\n' >"${CON}/mindstone/librechat.yaml"
printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${CON}/mindstone/.env.example"
cat >"${STUB}/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"${CALLS}"
case " $* " in *" http://127.0.0.1:"*) exit 0 ;; esac
exit 22
EOF
cat >"${STUB}/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >>"${CALLS}"
case "$1" in --version) echo "git version 2.40.0"; exit 0 ;; check-ref-format) exit 0 ;; esac
exit 1
EOF
cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
# Every call is recorded. Containers live in ${ROWS}: "state|project|folder" lines.
printf 'docker %s\n' "$*" >>"${CALLS}"
arg() { printf '%s' "$*" | sed -n "s/.*$1: '\([^']*\)'.*/\1/p"; }
case "$1" in
  info) exit 0 ;;
  volume) exit 1 ;;
  ps)
    shift; all=0; quiet=0; project=""; format=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -a | --all) all=1; shift ;;
        -q | --quiet) quiet=1; shift ;;
        -aq | -qa) all=1; quiet=1; shift ;;
        --filter)
          case "$2" in label=com.docker.compose.project=*) project="${2#label=com.docker.compose.project=}" ;; *) echo "docker stub: unexpected filter $2" >&2; exit 64 ;; esac
          shift 2 ;;
        --format) format="$2"; shift 2 ;;
        *) echo "docker stub: unexpected ps argument $1" >&2; exit 64 ;;
      esac
    done
    if [[ -n "${PS_FAIL:-}" && "${all}" == 1 ]]; then echo "Cannot connect to the Docker daemon (stub)" >&2; exit 1; fi
    if [[ -n "${PS_FAIL_QUIET:-}" && "${all}" == 1 ]]; then exit 1; fi
    # -q: one id per container (each stack has three), running only unless -a. PS_FAIL_RUNNING: docker can't say.
    if [[ "${quiet}" == 1 ]]; then
      [[ -z "${PS_FAIL_RUNNING:-}" ]] || { echo "Cannot connect to the Docker daemon (stub)" >&2; exit 1; }
      while IFS='|' read -r state p dir; do
        [[ "${p}" == "${project}" ]] || continue
        [[ "${state}" == running || "${all}" == 1 ]] || continue
        for n in 1 2 3; do printf 'c0ffee%s%s\n' "${n}" "${#dir}"; done
      done <"${ROWS}"
      exit 0
    fi
    label='{{.Label "com.docker.compose.project.working_dir"}}'
    # Only the folder label is answered; the ports query ({{.Ports}}) finds nothing published.
    [[ "${format}" == *"${label}"* ]] || exit 0
    pre="${format%%"${label}"*}"; post="${format#*"${label}"}"
    while IFS='|' read -r state p dir; do
      [[ "${p}" == "${project}" ]] || continue
      [[ "${state}" == running || "${all}" == 1 ]] || continue
      # A stack has several containers: each prints its own line.
      for _ in 1 2 3; do printf '%s%s%s\n' "${pre}" "${dir}" "${post}"; done
    done <"${ROWS}"
    # A line docker might print that isn't one of the labels asked for.
    [[ -z "${PS_EXTRA_LINE:-}" ]] || printf '%s\n' "${PS_EXTRA_LINE}"
    exit 0 ;;
  compose)
    d=""; prev=""
    for a in "$@"; do [[ "${prev}" != --project-directory ]] || d="${a}"; prev="${a}"; done
    case " $* " in
      *" version --short "*) echo 2.33.1 ;;
      *" up "*)
        # compose up takes the project over: its containers become this folder's.
        p="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "${d}/.env" | tail -n 1)"
        { grep -v "^[a-z]*|${p}|" "${ROWS}" || true; printf 'running|%s|%s\n' "${p}" "${d}"; } >"${ROWS}.new"
        mv "${ROWS}.new" "${ROWS}" ;;
      *mongosh*"findOne({ email:"*) echo "OK:$(awk -v e="$(arg email "$*")" '$1 == e { print $3 }' "${USERS_DB}" | grep . || echo none)" ;;
      *mongosh*"countDocuments({})"*) echo "OK:$(wc -l <"${USERS_DB}" | tr -d ' ')" ;;
      *mongosh*"countDocuments({ username:"*) echo "OK:0" ;;
      *" exec -T console npm run --silent create-user -- "*)
        IFS= read -r password
        args="$*"; set -- ${args##*create-user -- }
        echo "$1 $3 ADMIN" >>"${USERS_DB}"; echo "User created successfully!" ;;
    esac
    exit 0 ;;
esac
exit 0
EOF
for tool in launchctl systemctl loginctl; do printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/${tool}"; done
chmod +x "${STUB}"/*
export HOME="${TMP_DIR}/home"; mkdir -p "${HOME}"
unset XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF MINDSTONE_PROJECT COMPOSE_PROJECT_NAME PS_FAIL PS_FAIL_QUIET PS_FAIL_RUNNING PS_EXTRA_LINE

# The installer in a session of its own (no /dev/tty, as under automation), in a given folder, with a
# given stdin; killed after 120 s. Output and exit code go to files.
cat >"${TMP_DIR}/drive.py" <<'EOF'
import os, signal, sys, time
outfile, rcfile, cwd, stdin = sys.argv[1:5]
cmd = sys.argv[5:]
pid = os.fork()
if pid == 0:
    os.setsid()
    os.chdir(cwd)
    fd = os.open(outfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
    os.dup2(fd, 1); os.dup2(fd, 2)
    os.dup2(os.open(stdin, os.O_RDONLY), 0)
    os.execvp(cmd[0], cmd)
deadline = time.time() + 120
while True:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    if time.time() > deadline:
        os.killpg(pid, signal.SIGKILL)
        _, status = os.waitpid(pid, 0)
        open(outfile, "ab").write(b"\n[smoke: killed after 120 s]\n")
        break
    time.sleep(0.05)
open(rcfile, "w").write(str(os.waitstatus_to_exitcode(status)))
EOF
# The installer at a terminal made for it, the answers typed ahead, input not echoed.
cat >"${TMP_DIR}/drive-tty.py" <<'EOF'
import os, pty, select, signal, sys, termios, time
outfile, rcfile, cwd, answers = sys.argv[1:5]
cmd = sys.argv[5:]
pid, master = pty.fork()
if pid == 0:
    os.chdir(cwd)
    attrs = termios.tcgetattr(0); attrs[3] &= ~termios.ECHO; termios.tcsetattr(0, termios.TCSANOW, attrs)
    os.execvp(cmd[0], cmd)
os.write(master, open(answers, "rb").read())
chunks = []
deadline = time.time() + 60
while True:
    if time.time() > deadline:
        os.kill(pid, signal.SIGKILL)
        chunks.append(b"\n[smoke: no answer at the terminal after 60 s]\n")
        deadline = time.time() + 600
    ready, _, _ = select.select([master], [], [], 1)
    if not ready:
        continue
    try:
        data = os.read(master, 4096)
    except OSError:
        break
    if not data:
        break
    chunks.append(data)
_, status = os.waitpid(pid, 0)
open(outfile, "wb").write(b"".join(chunks).replace(b"\r\n", b"\n"))
open(rcfile, "w").write(str(os.waitstatus_to_exitcode(status)))
EOF

SHA=1111111111111111111111111111111111111111
ELSEWHERE="${TMP_DIR}/elsewhere"; mkdir -p "${ELSEWHERE}"
# run_install MODE CWD [NAME=VALUE ...] -- ARGS...: one installer run; sets out and rc. Every run passes
# --no-agent-sandboxes (#396, plan v2.2 2.24): the compose project name is what this smoke checks, on the shared stack.
#   MODE file: bash <installer> ARGS. MODE pipe: the installer on stdin, as curl | bash -s -- ARGS.
#   MODE tty: bash <installer> ARGS at a terminal, with ${TTY_ANSWERS} typed ahead and no --admin-email,
#   so the installer would ask for the admin's details.
run_install() {
  local mode="$1" cwd="$2" stdin=/dev/null driver="${TMP_DIR}/drive.py"
  shift 2
  local envs=()
  while [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  local cmd=(bash "${INSTALLER}") admin=(--admin-email owner@example.com)
  if [[ "${mode}" == pipe ]]; then cmd=(bash -s --); stdin="${INSTALLER}"; fi
  if [[ "${mode}" == tty ]]; then driver="${TMP_DIR}/drive-tty.py"; stdin="${TTY_ANSWERS}"; admin=(); fi
  : >"${CALLS}"
  perl -e 'alarm 180; exec @ARGV' env PATH="${STUB}:${PATH}" ${envs[@]+"${envs[@]}"} python3 "${driver}" "${TMP_DIR}/out" "${TMP_DIR}/rc" "${cwd}" "${stdin}" \
    "${cmd[@]}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --no-agent-sandboxes ${admin[@]+"${admin[@]}"} "$@" || true
  out="$(cat "${TMP_DIR}/out" 2>/dev/null || true)"; rc="$(cat "${TMP_DIR}/rc" 2>/dev/null || echo 999)"
  # A run that broke (bash's own error, not the installer's) is reported: the mutation harness counts
  # no kill from it.
  if grep -qE '(line [0-9]+: .*(syntax error|unbound variable|command not found))|smoke: killed' <<<"${out}"; then
    echo "CRASH: $(grep -m1 -E 'line [0-9]+:|smoke: killed' <<<"${out}")" >&2
  fi
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then echo "--- ${mode} rc=${rc}"; printf '%s\n' "${out}" | tail -n 4; fi
}
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$1/.env"; }
tree_hash() { [[ -d "$1" ]] || { echo missing; return 0; }; (cd "$1" && find . -type f -print | LC_ALL=C sort | while IFS= read -r f; do shasum -a 256 "$f"; done) | shasum -a 256 | cut -d' ' -f1; }
rows_for() { grep "|$1|" "${ROWS}" | LC_ALL=C sort -u || true; }
# Nothing was started, stopped, built or removed: no compose call but its version, no docker rm.
nothing_ran() { ! grep -qE '^docker (compose .*(up|build|down|rm|stop|start|restart|create|kill|pull)( |$)|(container )?rm |stop |kill |volume rm )' "${CALLS}"; }
compose_named() { grep -F -- "--project-directory $1 " "${CALLS}" >/dev/null; }

A="${TMP_DIR}/first folder"
B="${TMP_DIR}/second folder"

echo "== (a) two folders, one project name =="
run_install pipe "${ELSEWHERE}" -- --dir "${A}" --console-port "${P1}" --gateway-port "${P2}"
check "(a) the first install goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
check "(a) its containers are labelled with its folder" '[[ "$(rows_for mindstone-stack)" == "running|mindstone-stack|${A}" ]]'
a_tree="$(tree_hash "${A}")"; a_rows="$(rows_for mindstone-stack)"
run_install pipe "${ELSEWHERE}" -- --dir "${B}" --console-port "${P3}" --gateway-port "${P4}"
check "(a) the second folder, same name: refused" '[[ "${rc}" != 0 ]]'
printf -v QA '%q' "${A}"
check "(a) the message names the first folder in full and the way out, its --dir shell-quoted" '[[ "${QA}" == *'"'\\ '"'* && "${out}" == *"A MindStone stack named mindstone-stack is already installed at ${A}. Update that one (run this installer with --dir ${QA}), or install this one under another name with MINDSTONE_PROJECT=<another name>. Nothing was changed."* ]]'
check "(a) the refused run started, stopped, built and removed nothing" 'nothing_ran'
check "(a) the refused run made no folder" '[[ ! -e "${B}" ]]'
check "(a) the first is untouched: its files, its containers, no compose call names it" '[[ "$(tree_hash "${A}")" == "${a_tree}" && "$(rows_for mindstone-stack)" == "${a_rows}" ]] && ! compose_named "${A}"'
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT=other -- --dir "${B}" --console-port "${P3}" --gateway-port "${P4}"
check "(a) with MINDSTONE_PROJECT=other the second goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* && "$(value "${B}" COMPOSE_PROJECT_NAME)" == other && "$(rows_for other)" == "running|other|${B}" ]]'
check "(a) the first is still untouched" '[[ "$(tree_hash "${A}")" == "${a_tree}" && "$(rows_for mindstone-stack)" == "${a_rows}" ]] && ! compose_named "${A}"'
run_install pipe "${ELSEWHERE}" -- --dir "${B}"
check "(a) the second, re-run with no variable, keeps its name from .env and goes ahead" '[[ "${rc}" == 0 && "$(value "${B}" COMPOSE_PROJECT_NAME)" == other ]] && compose_named "${B}"'

echo "== (a2) a name of your own, and the default folder =="
T1="${TMP_DIR}/team one"; T2="${TMP_DIR}/team two"
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT=team -- --dir "${T1}" --console-port "${P3}" --gateway-port "${P4}"
check "(a2) a first install under a name of your own (team) goes ahead" '[[ "${rc}" == 0 && "$(rows_for team)" == "running|team|${T1}" ]]'
t1_tree="$(tree_hash "${T1}")"
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT=team -- --dir "${T2}" --console-port "${P3}" --gateway-port "${P4}"
check "(a2) a second folder under that name: refused, the first untouched" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named team is already installed at ${T1}."* && ! -e "${T2}" && "$(tree_hash "${T1}")" == "${t1_tree}" && "$(rows_for team)" == "running|team|${T1}" ]] && nothing_ran'
run_install pipe "${ELSEWHERE}" -- --console-port "${P3}" --gateway-port "${P4}"
check "(a2) the default folder (no --dir), its name held by another folder: refused, no folder made" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named mindstone-stack is already installed at ${A}."* && ! -e "${HOME}/.mindstone-stack" ]] && nothing_ran'

echo "== (b) an update of the same folder goes ahead =="
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(b) as curl | bash -s, from another folder: goes ahead and updates the stack" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]] && compose_named "${A}" && grep -qE "^docker compose .* up -d" "${CALLS}"'
check "(b) its name and ports are as they were" '[[ "$(value "${A}" COMPOSE_PROJECT_NAME)" == mindstone-stack && "$(value "${A}" CONSOLE_PORT)" == "${P1}" && "$(value "${A}" MINDSTONE_GATEWAY_PORT)" == "${P2}" && "$(rows_for mindstone-stack)" == "running|mindstone-stack|${A}" ]]'
run_install file "${ELSEWHERE}" -- --dir "${A}"
check "(b) as bash <file>, from another folder: goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]] && compose_named "${A}"'

echo "== (c) the folder recorded through a symlink =="
ln -s "${A}" "${TMP_DIR}/link to first"
ln -s "${B}" "${TMP_DIR}/link to second"
printf 'running|mindstone-stack|%s\n' "${TMP_DIR}/link to first" >"${ROWS}"
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(c) a link to this folder is this folder: goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
printf 'running|mindstone-stack|%s\n' "${TMP_DIR}/link to second" >"${ROWS}"
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(c) a link to another folder: refused, naming the recorded path" '[[ "${rc}" != 0 && "${out}" == *"already installed at ${TMP_DIR}/link to second."* ]] && nothing_ran'

echo "== (d) the recorded folder no longer exists, its stack stopped =="
GONE="${TMP_DIR}/gone folder"; mkdir -p "${GONE}"; rmdir "${GONE}"
printf 'exited|mindstone-stack|%s\n' "${GONE}" >"${ROWS}"
D="${TMP_DIR}/d folder"
run_install pipe "${ELSEWHERE}" -- --dir "${D}" --console-port "${P3}" --gateway-port "${P4}"
check "(d) refused" '[[ "${rc}" != 0 ]]'
check "(d) the message names the old path and says it no longer exists" '[[ "${out}" == *"A MindStone stack named mindstone-stack is in Docker, installed at ${GONE}, a folder that no longer exists"* ]]'
gone_msg="${out#*a folder that no longer exists}"
check "(d) it offers another name first, then the removal by the exact filter, volumes kept" '[[ "${gone_msg}" == *"MINDSTONE_PROJECT=<another name>, which leaves that stack alone. Or remove the old stack'"'"'s containers first: docker rm -f \$(docker ps -aq --filter \"label=com.docker.compose.project=mindstone-stack\") (its data volumes mindstone-stack_* are kept). If you moved that install here,"* ]]'
check "(d) it says what to do for an install moved here: remove its containers, run again, volumes used again" '[[ "${gone_msg}" == *"If you moved that install here, remove its containers with that command and run this again: its data volumes are used again. Nothing was changed."* ]]'
check "(d) nothing ran and no folder was made" 'nothing_ran && [[ ! -e "${D}" ]]'
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(d) the same for an update of another existing folder" '[[ "${rc}" != 0 && "${out}" == *"installed at ${GONE}, a folder that no longer exists"* ]] && nothing_ran'

echo "== (d2) this install's own folder was deleted, its containers remain =="
G="${TMP_DIR}/deleted self"
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT=selfgone -- --dir "${G}" --console-port "${P3}" --gateway-port "${P4}"
check "(d2) a first install (selfgone) goes ahead" '[[ "${rc}" == 0 && "$(rows_for selfgone)" == "running|selfgone|${G}" ]]'
rm -rf "${G}"
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT=selfgone -- --dir "${G}" --console-port "${P3}" --gateway-port "${P4}"
check "(d2) installing again into the same, deleted folder goes ahead, as before" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* && -d "${G}" && "$(rows_for selfgone)" == "running|selfgone|${G}" ]]'
rm -rf "${G}"
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT=selfgone -- --dir "${TMP_DIR}/not deleted self" --console-port "${P3}" --gateway-port "${P4}"
check "(d2) another folder, with that deleted folder recorded and its stack running: refused, naming it, no removal offered" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named selfgone is running in Docker, installed at ${G}, a folder this installer can'"'"'t open from here"* && "${out}" != *"docker rm"* && ! -e "${TMP_DIR}/not deleted self" ]] && nothing_ran'

echo "== (d3) a running stack in a folder this installer can't open =="
# Another user's install, Docker shared with Windows or WSL, a remote DOCKER_HOST: the folder can't be opened
# from here while its stack runs. The removal would stop that live stack, so it is never offered.
R="${TMP_DIR}/locked parent"; mkdir -p "${R}/their stack"
printf 'running|mindstone-stack|%s\n' "${R}/their stack" >"${ROWS}"
chmod 000 "${R}"
if [[ "$(id -u)" == 0 ]] || (cd "${R}/their stack" 2>/dev/null); then
  chmod 755 "${R}"; echo "note: (d3)'s unreadable parent can't be made here (root, or permissions ignored); its rows use a deleted folder instead."
  rm -rf "${R}"; printf 'running|mindstone-stack|%s\n' "${R}/their stack" >"${ROWS}"
fi
D3="${TMP_DIR}/d3 folder"
run_install pipe "${ELSEWHERE}" -- --dir "${D3}" --console-port "${P3}" --gateway-port "${P4}"
check "(d3) refused, naming the folder and that its stack runs" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named mindstone-stack is running in Docker, installed at ${R}/their stack, a folder this installer can'"'"'t open from here"* ]]'
check "(d3) another name is offered, and no removal (it would stop that live stack)" '[[ "${out}" == *"MINDSTONE_PROJECT=<another name>, which leaves that stack alone. If that is this install,"* && "${out}" != *"docker rm"* && "${out}" != *"no longer exists"* ]]'
check "(d3) it says what to do for this install, moved here while it ran: stop it, run again, the removal is offered" '[[ "${out}" == *"If that is this install, moved here while it ran, stop its containers and run this again: you'"'"'ll be offered their removal, and its data volumes are used again. Nothing was changed."* ]]'
check "(d3) nothing ran and no folder was made" 'nothing_ran && [[ ! -e "${D3}" ]]'
run_install pipe "${ELSEWHERE}" PS_FAIL_RUNNING=1 -- --dir "${D3}" --console-port "${P3}" --gateway-port "${P4}"
check "(d3) when docker can't say whether it runs: refused, saying so, another name offered, no removal" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named mindstone-stack is in Docker, installed at ${R}/their stack, a folder this installer can'"'"'t open from here, and docker ps couldn'"'"'t say whether it is running. Install this one under another name with MINDSTONE_PROJECT=<another name>, which leaves that stack alone. Nothing was changed."* && "${out}" != *"docker rm"* && "${out}" != *"is running in Docker"* ]] && nothing_ran'
sed -i.bak 's/^running|/exited|/' "${ROWS}" && rm -f "${ROWS}.bak"
run_install pipe "${ELSEWHERE}" -- --dir "${D3}" --console-port "${P3}" --gateway-port "${P4}"
check "(d3) the same folder with the stack stopped: the removal is offered (control)" '[[ "${rc}" != 0 && "${out}" == *"docker rm -f"* && "${out}" != *"is running in Docker"* ]] && nothing_ran'
[[ ! -d "${R}" ]] || chmod 755 "${R}"

echo "== (e) the other stack is stopped =="
printf 'exited|mindstone-stack|%s\n' "${A}" >"${ROWS}"
E="${TMP_DIR}/e folder"
run_install pipe "${ELSEWHERE}" -- --dir "${E}" --console-port "${P3}" --gateway-port "${P4}"
check "(e) stopped containers count: refused, naming the first folder" '[[ "${rc}" != 0 && "${out}" == *"already installed at ${A}."* && ! -e "${E}" ]] && nothing_ran'

echo "== (f) a COMPOSE_PROJECT_NAME left in the shell =="
printf 'running|mindstone-stack|%s\n' "${A}" >"${ROWS}"
F="${TMP_DIR}/f folder"
run_install pipe "${ELSEWHERE}" COMPOSE_PROJECT_NAME=unused-name -- --dir "${F}" --console-port "${P3}" --gateway-port "${P4}"
check "(f) the check uses the name compose gets (mindstone-stack): refused" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named mindstone-stack is already installed at ${A}."* && ! -e "${F}" ]] && nothing_ran'

echo "== (g) several folders, no folder label, docker ps failing =="
printf 'running|mindstone-stack|%s\nrunning|mindstone-stack|%s\n' "${A}" "${B}" >"${ROWS}"
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(g) this folder and another under one name: refused, naming the other" '[[ "${rc}" != 0 && "${out}" == *"already installed at ${B}."* ]] && nothing_ran'
printf 'running|mindstone-stack|\n' >"${ROWS}"
run_install pipe "${A}" -- --dir "${A}"
check "(g) a container with no folder label: refused, even run from inside the install folder" '[[ "${rc}" != 0 && "${out}" == *"A container in Docker carries the compose project name mindstone-stack but no folder label, so the installer can'"'"'t tell which install it belongs to. Install this one under another name with MINDSTONE_PROJECT=<another name>. Nothing was changed."* ]] && nothing_ran'
printf 'running|mindstone-stack|%s\n' "${A}" >"${ROWS}"
run_install pipe "${ELSEWHERE}" PS_FAIL=1 -- --dir "${A}"
check "(g) docker ps -a failing: refused, saying the check could not list containers, with docker's error" '[[ "${rc}" != 0 && "${out}" == *"The installer couldn'"'"'t list Docker'"'"'s containers to check that the project name mindstone-stack isn'"'"'t another install'"'"'s (docker ps -a failed with exit code 1: Cannot connect to the Docker daemon (stub)). Nothing was changed."* ]] && nothing_ran'
run_install pipe "${ELSEWHERE}" PS_FAIL_QUIET=1 -- --dir "${A}"
check "(g) docker ps -a failing with no message: refused, the message whole" '[[ "${rc}" != 0 && "${out}" == *"(docker ps -a failed with exit code 1). Nothing was changed."* ]] && nothing_ran'
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(g) with docker answering again, the same folder goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
BAD='Bad"$(name)'
printf 'running|%s|%s\n' "${BAD}" "${TMP_DIR}/nowhere" >"${ROWS}"
run_install pipe "${ELSEWHERE}" MINDSTONE_PROJECT="${BAD}" -- --dir "${A}"
check "(g) a name compose can't use is refused as such, before the check could print it in a command" '[[ "${rc}" != 0 && "${out}" == *"MINDSTONE_PROJECT must be lowercase letters, digits, - and _."* && "${out}" != *"docker rm -f"* ]] && nothing_ran'
printf 'running|mindstone-stack|%s\r\n' "${A}" >"${ROWS}"
run_install pipe "${ELSEWHERE}" -- --dir "${A}"
check "(g) this folder's label line ending in a carriage return: the same folder, goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
printf 'running|mindstone-stack|%s\n' "${A}" >"${ROWS}"
run_install pipe "${ELSEWHERE}" PS_EXTRA_LINE="other" -- --dir "${A}"
check "(g) a line that isn't a dir= label (the rest of a label with a line break): refused" '[[ "${rc}" != 0 && "${out}" == *"with a folder label the installer can'"'"'t read (it holds a line break)"* ]] && nothing_ran'
# A folder whose name ends in a space is another folder: a stack there holds the name.
SP="${TMP_DIR}/space end"; SPS="${TMP_DIR}/space end "
mkdir -p "${SPS}"; printf 'running|mindstone-stack|%s\n' "${SPS}" >"${ROWS}"
run_install pipe "${ELSEWHERE}" -- --dir "${SP}" --console-port "${P3}" --gateway-port "${P4}"
check "(g) a stack at a folder whose name ends in a space: an install into the name without it is refused" '[[ "${rc}" != 0 && "${out}" == *"already installed at ${SPS}."* && ! -e "${SP}" ]] && nothing_ran'
# A label recorded through a link that has since been pointed at this new folder: not this folder.
mkdir -p "${TMP_DIR}/was/link self" "${TMP_DIR}/now"; ln -s "${TMP_DIR}/was" "${TMP_DIR}/a link"
printf 'exited|mindstone-stack|%s\n' "${TMP_DIR}/a link/link self" >"${ROWS}"
rm "${TMP_DIR}/a link"; ln -s "${TMP_DIR}/now" "${TMP_DIR}/a link"
run_install pipe "${ELSEWHERE}" -- --dir "${TMP_DIR}/now/link self" --console-port "${P3}" --gateway-port "${P4}"
check "(g) a label through a link now pointed at this new folder: refused, naming the label" '[[ "${rc}" != 0 && "${out}" == *"installed at ${TMP_DIR}/a link/link self, a folder that no longer exists"* && ! -e "${TMP_DIR}/now/link self" ]] && nothing_ran'

echo "== (i) where the sh check runs =="
order="$(awk '/^  COMPOSE_PROJECT_NAME="\$\(setting COMPOSE_PROJECT_NAME "" MINDSTONE_PROJECT mindstone-stack\)"$/ { n = NR } /^ *check_project_owner / { c = NR; cc++ } /^  choose_port CONSOLE_PORT / && !p { p = NR } END { print n + 0, c + 0, cc + 0, p + 0 }' "${INSTALLER}")"
check "(i) sh text: the check is called once, right after the name is resolved, before the ports are chosen" 'read -r n c cc p <<<"${order}"; [[ "${cc}" == 1 && "${n}" -gt 0 && "${c}" -gt "${n}" && "${c}" -le $((n + 3)) && "${p}" -gt "${c}" ]]'
# A busy port of the smoke's own, and the admin's details typed ahead at a terminal.
python3 -c 'import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(5)
while True:
    s.accept()[0].close()' "${P5}" &
HOLDER=$!
for _ in $(seq 1 50); do in_use "${P5}" && break; sleep 0.1; done
in_use "${P5}" || { echo "the listener on ${P5} did not start" >&2; exit 1; }
TTY_ANSWERS="${TMP_DIR}/tty-answers"
printf 'owner@example.com\nAdmin\npassword123\npassword123\n' >"${TTY_ANSWERS}"
printf 'running|mindstone-stack|%s\n' "${A}" >"${ROWS}"
I="${TMP_DIR}/i folder"
run_install tty "${ELSEWHERE}" -- --dir "${I}" --console-port "${P5}" --gateway-port "${P4}"
check "(i) at a terminal, given a busy port: refused for the project, before the port is checked" '[[ "${rc}" != 0 && "${out}" == *"A MindStone stack named mindstone-stack is already installed at ${A}."* && "${out}" != *"in use"* && ! -e "${I}" ]] && nothing_ran'
run_install tty "${ELSEWHERE}" -- --dir "${I}" --console-port "${P3}" --gateway-port "${P4}"
check "(i) at a terminal with no --admin-email: refused before the admin is asked anything" '[[ "${rc}" != 0 && "${out}" == *"already installed at ${A}."* && "${out}" != *"Email:"* && ! -e "${I}" ]] && nothing_ran'
# Controls: with a name nobody holds, the same runs do reach the port check and the questions.
run_install tty "${ELSEWHERE}" MINDSTONE_PROJECT=ttyfree -- --dir "${I}" --console-port "${P5}" --gateway-port "${P4}"
check "(i) control: with a free name, the busy port is what stops the run" '[[ "${rc}" != 0 && "${out}" == *"Port ${P5} on 127.0.0.1 is already in use (--console-port)"* ]]'
run_install tty "${ELSEWHERE}" MINDSTONE_PROJECT=ttyfree -- --dir "${I}" --console-port "${P3}" --gateway-port "${P4}"
check "(i) control: with a free name, the admin is asked, and the install goes ahead" '[[ "${rc}" == 0 && "${out}" == *"Email:"* && "${out}" == *"MindStone is running."* ]]'

ps1_checks

[[ "${FAILED}" == 0 ]] || { echo "${FAILED} check(s) failed." >&2; exit 1; }
SMOKE_REACHED_END=1
echo "Install project smoke passed."
