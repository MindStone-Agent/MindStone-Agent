#!/usr/bin/env bash
# install-stack.sh and its two host ports (#525), with docker, curl and git stubbed: a busy default
# port is replaced (asked at a terminal, picked when there is none), a port the person gave is never
# changed, and a re-run keeps the stored port. A dummy listener holds 3080 (the Console's default) and
# 19789 (the gateway's), as a real second install would.
#   (a) no terminal, ports not given: the next free ports, said in the output and the summary
#   (b) a port given by flag or variable and busy: the run stops, naming it, before anything ran
#   (c) a terminal: the exact prompt, asked again until the answer is a free port in 1024-65535
#   (d) a re-run keeps the stored port its own containers hold
#   (e) a stored port another program took: changed, and the summary says so
# Everything else it binds is in 45800-45999. Set INSTALLER to run another copy of the installer (the
# mutation harness does). Exit 0: passed. Exit 2: "SKIP", a port it needs is in use here, so nothing
# was checked. Any other non-zero: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
TMP_DIR="$(cd -P "$(mktemp -d)" && pwd -P)"
LISTENERS=()
cleanup() {
  for pid in ${LISTENERS[@]+"${LISTENERS[@]}"}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT
cd "${ROOT}"

# SMOKE_KEEP_GOING=1: report every failed check, then exit 1 (to see which cases an installer fails).
FAILED=0
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1" >&2
  if [[ -n "${SMOKE_KEEP_GOING:-}" ]]; then FAILED=$((FAILED + 1)); return 0; fi
  echo "--- last output:" >&2; printf '%s\n' "${out:-}" | head -n 12 >&2; exit 1
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# The ports this needs must be free to start with, or nothing here proves anything.
busy=""
for port in $(seq 3080 3099) $(seq 19789 19809) 45801 45802 45803 45804 45805; do
  ! in_use "${port}" || busy="${busy} ${port}"
done
if [[ -n "${busy}" ]]; then
  echo "SKIP: in use on this machine:${busy}. Free them and run again; nothing was checked." >&2
  exit 2
fi

hold() { # hold PORT: a dummy listener on 127.0.0.1:PORT, until release PORT
  python3 -c 'import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(5)
while True:
    s.accept()[0].close()' "$1" &
  eval "HOLD_$1=$!"
  LISTENERS+=("$!")
  for _ in $(seq 1 50); do in_use "$1" && return 0; sleep 0.1; done
  echo "the dummy listener on $1 did not start" >&2; exit 1
}
release() {
  local var="HOLD_$1"
  kill "${!var}" >/dev/null 2>&1 || true; wait "${!var}" >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do in_use "$1" || return 0; sleep 0.1; done
  echo "the dummy listener on $1 did not stop" >&2; exit 1
}

# --- Stand-ins ---------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; mkdir -p "${STUB}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
PS_OUT="${TMP_DIR}/ps-out"; : >"${PS_OUT}"
USERS_DB="${TMP_DIR}/users-db"; : >"${USERS_DB}"
export CALLS PS_OUT USERS_DB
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
# What the installer asks before it looks anything up: the version, and whether a ref's name is valid. It runs git
# sealed (sgit): its -c settings come first.
a=("$@"); while [[ "${a[0]:-}" == -c && ${#a[@]} -ge 2 ]]; do a=("${a[@]:2}"); done
case "${a[0]:-}" in --version) echo "git version 2.40.0"; exit 0 ;; check-ref-format) exit 0 ;; esac
exit 1
EOF
cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"${CALLS}"
arg() { printf '%s' "$*" | sed -n "s/.*$1: '\([^']*\)'.*/\1/p"; }
case "$*" in
  info*) exit 0 ;;
  "compose version --short") echo 2.33.1 ;;
  "volume inspect "*) exit 1 ;;
  "ps -a "*) ;; # the project-owner check (#483): no containers of this project
  ps\ *) cat "${PS_OUT}" ;;
  # The derive step (#394): the fixture Console has no signer's marker, so its image answers as an older Console does.
  *" run --rm --no-deps -T --entrypoint node console -") echo NO_SIGNER ;;
  # The gateway image just built (#394): this checkout's, which carries the verifier.
  *" run --rm --no-deps -T --entrypoint node gateway -") echo HAS_VERIFIER ;;
  *mongosh*"findOne({ email:"*) echo "OK:$(awk -v e="$(arg email "$*")" '$1 == e { print $3 }' "${USERS_DB}" | grep . || echo none)" ;;
  *mongosh*"countDocuments({})"*) echo "OK:$(wc -l <"${USERS_DB}" | tr -d ' ')" ;;
  *mongosh*"countDocuments({ username:"*) echo "OK:0" ;;
  *" exec -T console npm run --silent create-user -- "*)
    IFS= read -r password
    args="$*"; set -- ${args##*create-user -- }
    echo "$1 $3 ADMIN" >>"${USERS_DB}"; echo "User created successfully!" ;;
esac
exit 0
EOF
for tool in launchctl systemctl loginctl; do printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/${tool}"; done
chmod +x "${STUB}"/*
export HOME="${TMP_DIR}/home"; mkdir -p "${HOME}"
unset XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF

# A driver for the two ways the installer is run. "notty": a session of its own, so /dev/tty doesn't
# exist (as under automation), whatever terminal this smoke runs from. "tty": a terminal made for it,
# the answers typed ahead, input not echoed. Output and exit code go to files.
cat >"${TMP_DIR}/drive.py" <<'EOF'
import os, pty, select, signal, sys, termios, time
mode, outfile, rcfile, answers = sys.argv[1:5]
cmd = sys.argv[5:]
if mode == "notty":
    pid = os.fork()
    if pid == 0:
        os.setsid()
        fd = os.open(outfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
        os.dup2(fd, 1); os.dup2(fd, 2)
        os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
        os.execvp(cmd[0], cmd)
    _, status = os.waitpid(pid, 0)
else:
    pid, master = pty.fork()
    if pid == 0:
        attrs = termios.tcgetattr(0); attrs[3] &= ~termios.ECHO; termios.tcsetattr(0, termios.TCSANOW, attrs)
        os.execvp(cmd[0], cmd)
    os.write(master, open(answers, "rb").read())
    chunks = []
    deadline = time.time() + 60
    while True:
        # A run that waits for an answer nobody typed is killed, not waited for.
        if time.time() > deadline:
            os.kill(pid, signal.SIGKILL)
            chunks.append(b"\n[smoke: killed after 60 s waiting]\n")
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
# Every run passes --no-agent-sandboxes (#396, plan v2.2 2.24): the ports are what this smoke checks, on the shared stack.
# run MODE DIR [ANSWERS_FILE] -- INSTALLER ARGS...: sets out and rc.
run() {
  local mode="$1" dir="$2" answers="$3"; shift 4
  : >"${CALLS}"
  PATH="${STUB}:${PATH}" MINDSTONE_PROJECT=portsproj python3 "${TMP_DIR}/drive.py" "${mode}" "${TMP_DIR}/out" "${TMP_DIR}/rc" "${answers}" \
    bash "${INSTALLER}" --dir "${dir}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --no-agent-sandboxes --admin-email owner@example.com "$@" || true
  out="$(cat "${TMP_DIR}/out")"; rc="$(cat "${TMP_DIR}/rc")"
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then echo "--- run ${mode} rc=${rc} 3080:$(in_use 3080 && echo busy || echo free)"; printf '%s\n' "${out}" | head -n 8; fi
}
# run_plain MODE ANSWERS_FILE -- ARGS...: the installer with exactly these arguments (the GitHub path when
# no --source or --ref is given), sets out and rc.
run_plain() {
  local mode="$1" answers="$2"; shift 3
  : >"${CALLS}"
  PATH="${STUB}:${PATH}" MINDSTONE_PROJECT=portsproj python3 "${TMP_DIR}/drive.py" "${mode}" "${TMP_DIR}/out" "${TMP_DIR}/rc" "${answers}" \
    bash "${INSTALLER}" "$@" || true
  out="$(cat "${TMP_DIR}/out")"; rc="$(cat "${TMP_DIR}/rc")"
}
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "$1/.env"; }
NONE="${TMP_DIR}/no-answers"; : >"${NONE}"

echo "== --help =="
help_out="$(bash "${INSTALLER}" --help)"
out="${help_out}"
check "(help) --help shows --console-port and --gateway-port" '[[ "${help_out}" == *"--console-port N"* && "${help_out}" == *"--gateway-port N"* ]]'

hold 3080
hold 19789

echo "== (a) no terminal, ports not given =="
A="${TMP_DIR}/a"
run notty "${A}" "${NONE}" --
check "(a) the install goes ahead" '[[ "${rc}" == 0 ]]'
check "(a) the Console takes 3081 and the gateway 19790, kept in .env" '[[ "$(value "${A}" CONSOLE_PORT)" == 3081 && "$(value "${A}" MINDSTONE_GATEWAY_PORT)" == 19790 ]]'
check "(a) it says so while choosing" '[[ "${out}" == *"Console port changed from 3080 to 3081 because 3080 is in use."* && "${out}" == *"Gateway port changed from 19789 to 19790 because 19789 is in use."* ]]'
check "(a) the summary says so, and opens the chosen port" '[[ "${out##*MindStone is running.}" == *"Open http://localhost:3081"*"Console port changed from 3080 to 3081 because 3080 is in use."* ]]'

echo "== (b) a port given and busy: stopped, naming it, before anything ran =="
stops() { # stops LABEL EXPECT_IN_MESSAGE ARGS... (env goes before: EXTRA_ENV)
  local label="$1" expect="$2"; shift 2
  local dir="${TMP_DIR}/b-${label}"
  : >"${CALLS}"
  run notty "${dir}" "${NONE}" -- "$@"
  check "(b) ${label}: stops with a failure" '[[ "${rc}" != 0 ]]'
  check "(b) ${label}: the message names ${expect}" '[[ "${out}" == *"in use"* && "${out}" == *"${expect}"* ]]'
  check "(b) ${label}: nothing ran after it (no folder, no .env, no curl, no git, no docker build)" '[[ ! -e "${dir}" ]] && ! grep -qE "^(curl|git) |compose.* (up|build)" "${CALLS}"'
}
stops flag-console "--console-port" --console-port 3080
stops flag-gateway "--gateway-port" --gateway-port 19789
b_env="${TMP_DIR}/b-env"
: >"${CALLS}"
CONSOLE_PORT=3080 run notty "${b_env}" "${NONE}" --
check "(b) CONSOLE_PORT=3080: stops, naming CONSOLE_PORT, nothing made" '[[ "${rc}" != 0 && "${out}" == *"(CONSOLE_PORT)"* && ! -e "${b_env}" ]] && ! grep -qE "^(curl|git) " "${CALLS}"'
run notty "${TMP_DIR}/b-env2" "${NONE}" -- --console-port 45805
MINDSTONE_GATEWAY_PORT=19789 run notty "${TMP_DIR}/b-env2" "${NONE}" --
check "(b) MINDSTONE_GATEWAY_PORT=19789: stops, naming it" '[[ "${rc}" != 0 && "${out}" == *"(MINDSTONE_GATEWAY_PORT)"* ]]'
D0="${TMP_DIR}/given"
run notty "${D0}" "${NONE}" -- --console-port 45801 --gateway-port 45802
check "(b) free ports given by flag are used as given, with no note" '[[ "${rc}" == 0 && "$(value "${D0}" CONSOLE_PORT)" == 45801 && "$(value "${D0}" MINDSTONE_GATEWAY_PORT)" == 45802 && "${out}" != *"port changed"* && "${out}" == *"Open http://localhost:45801"* ]]'
run notty "${TMP_DIR}/prec" "${NONE}" -- --console-port 45803
CONSOLE_PORT=45804 run notty "${TMP_DIR}/prec2" "${NONE}" -- --console-port 45803
check "(b) a flag wins over the variable" '[[ "${rc}" == 0 && "$(value "${TMP_DIR}/prec2" CONSOLE_PORT)" == 45803 ]]'
run notty "${TMP_DIR}/same" "${NONE}" -- --console-port 45803 --gateway-port 45803
check "(b) the same port for both is refused, naming a flag" '[[ "${rc}" != 0 && "${out}" == *"can not share port 45803"* && "${out}" == *"--console-port"* && ! -e "${TMP_DIR}/same" ]]'

# Checked first (Done-when 2): on the GitHub path (no --source, no --ref) a busy port stops the run before the
# ref is looked up, and at a terminal before the admin is asked for anything.
CONSOLE_PORT=3080 run_plain notty "${NONE}" -- --dir "${TMP_DIR}/b-github" --without-updater --no-agent-sandboxes --admin-email owner@example.com
check "(b) GitHub path: a busy CONSOLE_PORT stops before any ref lookup, clone or folder" '[[ "${rc}" != 0 && "${out}" == *"(CONSOLE_PORT)"* && ! -e "${TMP_DIR}/b-github" ]] && ! grep -qE "ls-remote|clone|^curl " "${CALLS}"'
# (local sources and a full ref, so no lookup comes first: only the admin's questions can tell when the port was checked)
CONSOLE_PORT=3080 run_plain tty "${NONE}" -- --dir "${TMP_DIR}/b-tty" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --no-agent-sandboxes
check "(b) at a terminal with no --admin-email: a busy CONSOLE_PORT stops before the admin is asked" '[[ "${rc}" != 0 && "${out}" == *"(CONSOLE_PORT)"* && "${out}" != *"Email:"* && ! -e "${TMP_DIR}/b-tty" ]] && ! grep -qE "ls-remote|clone|^curl " "${CALLS}"'
run notty "${TMP_DIR}/b-big" "${NONE}" -- --console-port 18446744073709555616
check "(b) a port number with too many digits is refused, naming the flag, not wrapped to 4000" '[[ "${rc}" != 0 && "${out}" == *"Not a port number: 18446744073709555616 (--console-port)"* && ! -e "${TMP_DIR}/b-big" ]]'
run notty "${TMP_DIR}/b-abc" "${NONE}" -- --gateway-port abc
check "(b) --gateway-port abc names the flag" '[[ "${rc}" != 0 && "${out}" == *"Not a port number: abc (--gateway-port)"* ]]'
run notty "${TMP_DIR}/b-abc2" "${NONE}" -- --console-port abc
check "(b) --console-port abc names the flag" '[[ "${rc}" != 0 && "${out}" == *"Not a port number: abc (--console-port)"* ]]'

echo "== (c) a terminal: asked, and asked again until it is a free port =="
release 19789
C1="${TMP_DIR}/c1"
printf 'abc\n80\n19789\n3080\n\n' >"${TMP_DIR}/answers-c1"
run tty "${C1}" "${TMP_DIR}/answers-c1" --
prompt1='Port 3080 is in use. Port for the Console [3081]: '
count1="$(grep -cF "${prompt1}" <<<"${out}" || true)"
check "(c) the Console prompt is exactly '${prompt1}'" '[[ "${out}" == *"${prompt1}"* ]]'
check "(c) it asks 5 times: not a number, below 1024, the other port, a busy port, then the offer" '[[ "${count1}" == 5 && "${out}" == *"That is not a port number."* && "${out}" == *"from 1024 to 65535"* && "${out}" == *"the other port the stack uses (19789)"* && "${out}" == *"Port 3080 is in use too."* ]]'
check "(c) the offer was taken, and the run finished on it" '[[ "${rc}" == 0 && "$(value "${C1}" CONSOLE_PORT)" == 3081 && "$(value "${C1}" MINDSTONE_GATEWAY_PORT)" == 19789 ]]'
# A Console port given alone that is the gateway's default moves the gateway (it does not stop the run).
N5="${TMP_DIR}/n5"
run notty "${N5}" "${NONE}" -- --console-port 19789
check "(c) --console-port 19789 alone: the Console keeps it and the gateway moves, with a note that says why" '[[ "${rc}" == 0 && "$(value "${N5}" CONSOLE_PORT)" == 19789 && "$(value "${N5}" MINDSTONE_GATEWAY_PORT)" == 19790 && "${out}" == *"Gateway port changed from 19789 to 19790 because 19789 is the Console'"'"'s port."* && "${out}" != *"Console port changed"* ]]'
hold 19789
release 3080
C2="${TMP_DIR}/c2"
printf '45801\n1000\nx\n19789\n45802\n' >"${TMP_DIR}/answers-c2"
run tty "${C2}" "${TMP_DIR}/answers-c2" -- --console-port 45801
prompt2='Port 19789 is in use. Port for the gateway [19790]: '
count2="$(grep -cF "${prompt2}" <<<"${out}" || true)"
check "(c) the gateway prompt is exactly '${prompt2}', asked 5 times" '[[ "${count2}" == 5 && "${out}" == *"the other port the stack uses (45801)"* ]]'
check "(c) the typed gateway port is used" '[[ "${rc}" == 0 && "$(value "${C2}" CONSOLE_PORT)" == 45801 && "$(value "${C2}" MINDSTONE_GATEWAY_PORT)" == 45802 ]]'
# A gateway port given alone that is the Console's default (3080, free here) moves the Console, and the note
# does not claim 3080 is in use.
N2="${TMP_DIR}/n2"
run notty "${N2}" "${NONE}" -- --gateway-port 3080
check "(c) --gateway-port 3080 alone, 3080 free: the Console moves, and the note says why, not \"in use\"" '[[ "${rc}" == 0 && "$(value "${N2}" CONSOLE_PORT)" == 3081 && "$(value "${N2}" MINDSTONE_GATEWAY_PORT)" == 3080 && "${out}" == *"Console port changed from 3080 to 3081 because 3080 is the gateway'"'"'s port."* && "${out}" != *"3080 is in use"* ]]'
hold 3080

echo "== (d) a re-run keeps the stored port its own containers hold =="
D="${TMP_DIR}/d"
run notty "${D}" "${NONE}" -- --console-port 45803 --gateway-port 45804
check "(d) first run on the given ports" '[[ "${rc}" == 0 && "$(value "${D}" CONSOLE_PORT)" == 45803 ]]'
hold 45803; hold 45804
printf '0.0.0.0:7700->7700/tcp, 127.0.0.1:45803->3080/tcp, 127.0.0.1:45804->19789/tcp\n' >"${PS_OUT}"
run notty "${D}" "${NONE}" --
check "(d) the re-run goes ahead with no prompt and no change" '[[ "${rc}" == 0 && "${out}" != *"port changed"* && "${out}" != *"is in use"* ]]'
check "(d) the stored ports are kept, and the summary opens the stored Console port" '[[ "$(value "${D}" CONSOLE_PORT)" == 45803 && "$(value "${D}" MINDSTONE_GATEWAY_PORT)" == 45804 && "${out}" == *"Open http://localhost:45803"* ]]'
# The same with the ports first given as variables, which main's installer has too: this one passes there,
# so it guards the behaviour (the case above fails there only because main has no flags).
D2="${TMP_DIR}/d2"
release 45803; release 45804
CONSOLE_PORT=45803 MINDSTONE_GATEWAY_PORT=45804 run notty "${D2}" "${NONE}" --
hold 45803; hold 45804
printf '127.0.0.1:45803->3080/tcp, 127.0.0.1:45804->19789/tcp\n' >"${PS_OUT}"
run notty "${D2}" "${NONE}" --
check "(d) given as variables the first time, the re-run keeps both stored ports too" '[[ "${rc}" == 0 && "$(value "${D2}" CONSOLE_PORT)" == 45803 && "$(value "${D2}" MINDSTONE_GATEWAY_PORT)" == 45804 && "${out}" != *"port changed"* ]]'
: >"${PS_OUT}"

echo "== (e) a stored port another program took is changed, and the summary says so =="
hold 3081; hold 19790
run notty "${A}" "${NONE}" --
check "(e) the Console and the gateway move on, kept in .env" '[[ "${rc}" == 0 && "$(value "${A}" CONSOLE_PORT)" == 3082 && "$(value "${A}" MINDSTONE_GATEWAY_PORT)" == 19791 ]]'
check "(e) the summary says the address changed" '[[ "${out##*MindStone is running.}" == *"Open http://localhost:3082"*"Console port changed from 3081 to 3082 because 3081 is in use."* ]]'

echo "== (f) every port in the Console's range is busy =="
for port in $(seq 3082 3099); do hold "${port}"; done
run notty "${TMP_DIR}/f-nt" "${NONE}" --
check "(f) no terminal: stops, naming --console-port" '[[ "${rc}" != 0 && "${out}" == *"No port from 3081 to 3099 is free"* && "${out}" == *"--console-port"* && ! -e "${TMP_DIR}/f-nt" ]]'
F="${TMP_DIR}/f-tty"
printf '\n45805\n\n' >"${TMP_DIR}/answers-f"
run tty "${F}" "${TMP_DIR}/answers-f" --
check "(f) at a terminal it asks with no offer, and an empty answer is asked again" '[[ "${out}" == *"Port 3080 is in use. Port for the Console: "* && "${out}" == *"Enter a port number."* && "${out}" == *"Port 19789 is in use. Port for the gateway [19791]: "* ]]'
check "(f) the typed port and the offered gateway port are used" '[[ "${rc}" == 0 && "$(value "${F}" CONSOLE_PORT)" == 45805 && "$(value "${F}" MINDSTONE_GATEWAY_PORT)" == 19791 ]]'

[[ "${FAILED}" == 0 ]] || { echo "${FAILED} check(s) failed." >&2; exit 1; }
echo "Install ports smoke passed."
