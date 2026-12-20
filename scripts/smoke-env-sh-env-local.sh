#!/usr/bin/env bash
# scripts/env.sh never lets text from .runtime/env.local reach any output (#686).
#
# env.local holds keys. Before this, bash's own message for a broken line quoted that line, value included, and a
# bare `declare`, `set` or `export -p` line (or `set -x`) printed every variable. Now scripts/env.sh checks the file
# with the reading `mindstone doctor` uses, refuses the lines bash always stops on, and sources the rest with stdout
# and stderr both sent to /dev/null. When bash stops, it says so by line number only.
#
# Every fixture name and value holds the marker N686. A leak check is: N686 appears nowhere in a run's stdout or
# stderr. Each case also has its exact expected message (or none) and exit status, so a run that prints nothing
# because it never ran fails by name.
#
# Cases run: straight through `source scripts/env.sh`; through the three ways a start sources it
# (scripts/mindstone, which `npm run mindstone` runs; scripts/start-gateway.sh; scripts/docker-gateway-entrypoint.sh)
# with a stub `node` on PATH that stands in for everything but the checker, so no gateway starts; with no node at
# all (the checker can't run, as before a first build); and a fuzz of broken files. Values of the files that load
# are compared by sha256 inside the shell: no value text is printed. Fake values only; no network.
#
# Not covered: a line that writes to /dev/tty reaches the terminal whatever scripts/env.sh does with stdout and
# stderr. This smoke doesn't open a terminal, so it doesn't run that case.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/msa-envsh-686.XXXXXX")"
cleanup() { chmod -R u+rwX "${TEMP}" 2>/dev/null || true; rm -rf "${TEMP}"; }
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s: %s\n' "$1" "$2"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

CHECKER="packages/mindstone-core/dist/doctor/env-local.js"
if [[ ! -f "${CHECKER}" ]]; then
  echo "${CHECKER} isn't built: run npm run build:mindstone first" >&2
  exit 1
fi
REAL_NODE="$(command -v node)"
BASH_BIN="${ENV_SH_SMOKE_BASH:-$(command -v bash)}"
echo "== scripts/env.sh env.local smoke (#686): $("${BASH_BIN}" -c 'echo "bash ${BASH_VERSION}"') =="

sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}

# A stub node: the checker's call (node --input-type=module -e ...) goes to the real node; anything else prints a
# marker and exits 0, so an entry point that gets past scripts/env.sh says so without starting anything.
STUB_BIN="${TEMP}/stub-bin"
mkdir -p "${STUB_BIN}"
cat >"${STUB_BIN}/node" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--input-type=module" ]]; then exec "${REAL_NODE}" "\$@"; fi
echo "STUB-NODE-RAN"
exit 0
EOF
chmod +x "${STUB_BIN}/node"
# A PATH with no node at all, for the case where the checker can't run.
NONODE_BIN="${TEMP}/nonode-bin"
mkdir -p "${NONODE_BIN}"
for tool in bash sh cat cut dirname mkdir tr grep sed printf env rm ls uname shasum sha256sum perl true false sleep kill mktemp; do
  found="$(type -P "${tool}" 2>/dev/null || true)"
  if [[ -n "${found}" && "${found}" == /* ]]; then ln -sf "${found}" "${NONODE_BIN}/${tool}"; fi
done

FIX="${TEMP}/fix"
mkdir -p "${FIX}"
fixture() { mkdir -p "${FIX}/$1"; printf "$2" >"${FIX}/$1/env.local"; }

# name | file | what scripts/env.sh says (fixed text, or empty) | exit status | "cont" if the start goes on
fixture nbsp 'export\xc2\xa0FAKEKEY_N686=sk-N686-nbsp\n'
fixture bom '\xef\xbb\xbfexport FAKEKEY_N686=sk-N686-bom\n'
fixture space 'export FAKEKEY_N686= sk-N686-space\n'
fixture unbound 'export FAKEKEY_N686="$UNSET_N686_NAME"\n'
fixture unboundlate 'export FAKEKEY_N686=sk-N686-ok\nexport OTHER_N686="$UNSET_N686_LATER"\n'
fixture declare 'export FAKEKEY_N686=sk-N686-declare\ndeclare\n'
fixture typeset 'export FAKEKEY_N686=sk-N686-typeset\ntypeset\n'
fixture setcmd 'export FAKEKEY_N686=sk-N686-set\nset\n'
fixture exportp 'export FAKEKEY_N686=sk-N686-exportp\nexport -p\n'
fixture envcmd 'export FAKEKEY_N686=sk-N686-env\nenv\n'
fixture echo 'export FAKEKEY_N686=sk-N686-echo\necho "$FAKEKEY_N686"\necho "$FAKEKEY_N686" >&2\n'
fixture setx 'set -x\nexport FAKEKEY_N686=sk-N686-setx\n'
fixture setv 'set -v\nexport FAKEKEY_N686=sk-N686-setv\n'
fixture eofif 'if true; then\nexport FAKEKEY_N686=sk-N686-eofif\n'
fixture unclosed 'export FAKEKEY_N686="sk-N686-unclosed\n'
fixture unclosedlate 'export A_N686=1\nexport FAKEKEY_N686="sk-N686-unclosed\n'
fixture badcmd 'export FAKEKEY_N686=sk-N686-badcmd\nnot_a_command_N686 sk-N686-arg\n'
fixture falsecmd 'export FAKEKEY_N686=sk-N686-false\nfalse\n'
fixture exit0 'export FAKEKEY_N686=sk-N686-exit0\nexit 0\nexport LATER_N686=1\n'
fixture exit3 'export FAKEKEY_N686=sk-N686-exit3\nexit 3\n'
fixture exitbare 'export FAKEKEY_N686=sk-N686-exitbare\nfalse || exit\n'
fixture exectrue 'export FAKEKEY_N686=sk-N686-exec\nexec true\n'
fixture execfalse 'export FAKEKEY_N686=sk-N686-execf\nexec false\n'
fixture good 'export FAKEKEY_N686=sk-N686-good\n'
fixture heredoc 'export FAKEPEM_N686="$(cat <<EOF\n-----BEGIN FAKE N686-----\nsk-N686-pem-line\n-----END FAKE N686-----\nEOF\n)"\n'
fixture seta 'set -a\nFAKEA_N686=sk-N686-seta\nset +a\n'
fixture multiline 'export FAKEML_N686="sk-N686-line1\nsk-N686-line2"\n'
# set -x, then a line bash stops on: the trap must not be traced either.
fixture setxfail 'set -x\nexport FAKEKEY_N686=sk-N686-setxfail\nnot_a_command_N686 sk-N686-arg\n'
# Two lines bash stops on: the first is named.
fixture twostops 'export A_N686=1\nexport\xc2\xa0B_N686=sk-N686-two\nexport C_N686="sk-N686-open\n'
# exit with something other than a number: bash's message would quote it.
fixture exitword 'export FAKEKEY_N686=sk-N686-exitword\n[ -f /nonexistent-N686 ] || exit "sk-N686-word missing"\n'
fixture exitkey 'export FAKEKEY_N686=sk-N686-exitkey\nexit "$FAKEKEY_N686"\n'
# A bare exit keeps the status before it; a negative number is a number.
fixture exitbare5 'export FAKEKEY_N686=sk-N686-exitbare5\n(exit 5) || exit\n'
fixture exitneg 'export FAKEKEY_N686=sk-N686-exitneg\nexit -1\n'
fixture exitplus 'export FAKEKEY_N686=sk-N686-exitplus\nexit +3\n'
# A number bash 3.2 can't take: its message would quote the digits.
fixture exithuge 'export FAKEKEY_N686=sk-N686-exithuge\nexit 99999999999999999999\n'
# exec of a program that prints: it replaces the start, with its output hidden. exec that only redirects: undone
# when the source ends, so the start goes on with its own output.
fixture execprint 'export FAKEKEY_N686=sk-N686-execprint\nexec /bin/sh -c "echo sk-N686-out; echo sk-N686-err >&2"\n'
fixture execredir 'exec >>"${MINDSTONE_AGENT_RUNTIME_DIR}/redir.log" 2>&1\nexport FAKEKEY_N686=sk-N686-execredir\n'
# Files that load today and must still load: a shell option read later in the file, set +e before a stray fi, return
# before a stray fi (never reached).
fixture extglob 'shopt -s extglob\ncase x in @(x|y)) export FAKEKEY_N686=sk-N686-extglob ;; esac\n'
fixture setefi 'set +e\nexport FAKEKEY_N686=sk-N686-setefi\nfi\n'
fixture retfi 'export FAKEKEY_N686=sk-N686-retfi\nreturn 0\nfi\n'
# bash stops at line 2, before line 3 where the checker stops reading. The message names line 3 only as the line from
# which the doctor doesn't read the syntax, and says to check every variable, so it doesn't point past line 2.
fixture unboundbefore 'export FAKEKEY_N686=sk-N686-ub\nexport A_N686="$UNSET_N686"\nset -a\nB_N686=1\nset +a\n'
# A background job that is killed after the source ends: bash's report of it would quote its command line.
fixture bgjob '/bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel --token=sk-N686-bg &\nexport FAKEKEY_N686=sk-N686-bgjob\n'
: >"${FIX}/bgjob/wait-after"
# Two such jobs: every job the file started is covered, not only the last.
fixture bgjob2 '/bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel-a --token=sk-N686-bg-a &\n/bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel-b --token=sk-N686-bg-b &\nexport FAKEKEY_N686=sk-N686-bgjob2\n'
: >"${FIX}/bgjob2/wait-after"
# The same with an IFS that would merge a list of PIDs into one word.
fixture ifsjobs 'IFS=:\n/bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel-a --token=sk-N686-ifs-a &\n/bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel-b --token=sk-N686-ifs-b &\nexport FAKEKEY_N686=sk-N686-ifsjobs\n'
: >"${FIX}/ifsjobs/wait-after"
# A job that dies while the rest of the file runs builtins only: bash 3.2 holds its report and prints it at the next
# command after the source, unless the job is disowned straight away inside the hidden redirect.
fixture bgearly 'export FAKEKEY_N686=sk-N686-bgearly\nsh -c "sleep 0.05; kill -TERM \\$\\$" N686JOB &\ni=0; while [ $i -lt 200000 ]; do i=$((i+1)); done\n'
# The same, then a stop: bash 3.2 undoes the source's own redirects before the EXIT trap runs, so stdout and stderr are
# hidden for the whole source. A deliberate exit 3 says nothing; a failing command gets the stop line.
fixture bgstop 'export FAKEKEY_N686=sk-N686-bgstop\nsh -c "sleep 0.05; kill -TERM \\$\\$" N686JOB &\ni=0; while [ $i -lt 200000 ]; do i=$((i+1)); done; exit 3\n'
fixture bgstopfalse 'export FAKEKEY_N686=sk-N686-bgstopfalse\nsh -c "sleep 0.05; kill -TERM \\$\\$" N686JOB &\ni=0; while [ $i -lt 200000 ]; do i=$((i+1)); done; false\n'
# An IFS that is the last digit of the job's PID: `read` would trim that digit, and the disown would miss the job.
# `read` trims that digit only when it appears once in the PID, at the end, so the file starts jobs until it gets
# such a PID (reaping the others).
fixture ifsdigit 'while :; do /bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel --token=sk-N686-ifsd & p=$!; d=${p: -1}; r=${p%%?}; case "$r" in *"$d"*) kill -9 "$p"; wait "$p" || true ;; *) break ;; esac; done\nIFS="$d"\nexport FAKEKEY_N686=sk-N686-ifsdigit\n'
: >"${FIX}/ifsdigit/wait-after"
# Three jobs: the PID list is split past its second line.
fixture jobs3 '/bin/sh -c "sleep 0.3; kill -9 \\$\\$" t-a --token=sk-N686-j3a &\n/bin/sh -c "sleep 0.3; kill -9 \\$\\$" t-b --token=sk-N686-j3b &\n/bin/sh -c "sleep 0.3; kill -9 \\$\\$" t-c --token=sk-N686-j3c &\nexport FAKEKEY_N686=sk-N686-jobs3\n'
: >"${FIX}/jobs3/wait-after"
# A file that uses fd 9 for a lock, or closes fd 9 or 8: the start's own stdout and stderr must come back as they were.
fixture lock9 'exec 9>"${MINDSTONE_AGENT_RUNTIME_DIR}/lock"\nexport FAKEKEY_N686=sk-N686-lock9\n'
fixture close9 'exec 9>&-\nexport FAKEKEY_N686=sk-N686-close9\n'
fixture close8 'exec 8>&-\nexport FAKEKEY_N686=sk-N686-close8\n'
# A file that closes fd 59 (env.sh's saved copy of stderr in an earlier design): the start's streams are untouched.
fixture close59 'exec 59>&-\nexport FAKEKEY_N686=sk-N686-close59\n'

# Names env.sh uses for its own work, made readonly by the file, and a readonly IFS: the file must still load, and an
# exit must keep its status.
fixture rojobs 'readonly job=x pids=x status=x caller_command=x rc=x\nexport FAKEKEY_N686=sk-N686-rojobs\n'
fixture roifs 'readonly IFS\nexport FAKEKEY_N686=sk-N686-roifs\n'
fixture roexit4 'readonly job=x pids=x status=x caller_command=x rc=x\nexport FAKEKEY_N686=sk-N686-roexit4\nexit 4\n'
# For S8: a job like those, then a line bash stops on; and a deliberate exit 5.
fixture bgfail '/bin/sh -c "sleep 0.3; kill -9 \\$\\$" tunnel --token=sk-N686-bgfail &\nsleep 0.05\nexport A_N686="$UNSET_N686_BG"\n'
fixture exit5 'export FAKEKEY_N686=sk-N686-exit5\nexit 5\n'
# set -v, then a line bash stops on: bash echoes env.sh's own trap line (fixed text), which is allowed for this case.
fixture setvfail 'set -v\nexport FAKEKEY_N686=sk-N686-setvfail\nnot_a_command_N686 sk-N686-arg\n'
# bash 4.1 and later send the trace to the fd named here (stdout); on bash 3.2 it is only a variable.
fixture xtracefd1 'BASH_XTRACEFD=1\nset -x\nexport FAKEKEY_N686=sk-N686-xtracefd1\n'
# A file that sets its own EXIT trap that prints: it runs when the child ends, with the child's streams on /dev/null.
fixture filetrap 'trap "echo sk-N686-trap-out; echo sk-N686-trap-err >&2" EXIT\nexport FAKEKEY_N686=sk-N686-filetrap\n'
# A file that moves its own positional parameters, turns on noclobber, or holds values with a tilde: the load list
# must still go to its own file, be written, and carry each value as it is.
fixture setdash 'export FAKEKEY_N686=sk-N686-setdash\nset -- one two three\nshift\n'
fixture noclob 'set -C\nexport FAKEKEY_N686=sk-N686-noclob\n'
fixture tilde 'export FAKEKEY_N686="~/keys/sk-N686-tilde"\n'
# A file that reads its positional parameters: it sees none.
fixture posparams 'export FAKEKEY_N686="sk-N686-pos-${1-none}-${#}"\n'
# A non-exported MSA_ array: it stays in the file (not handed back as its first element).
fixture msaarr 'MSA_ARR_N686=(sk-N686-a sk-N686-b)\nexport FAKEKEY_N686=sk-N686-msaarr\n'
# An exported array: it isn't handed back (not even as its first element).
fixture xarr 'export ARRX_N686=(sk-N686-xa sk-N686-xb)\nexport FAKEKEY_N686=sk-N686-xarr\n'
# A file that kills its own bash with a signal: the fixed stop line and bash's status, and no job report.
fixture segv 'export FAKEKEY_N686=sk-N686-segv\nkill -SEGV $$\n'
# A file that reads $0: it sees the sourcing shell's $0, as it did when it was sourced there.
fixture zero 'export FAKEKEY_N686="sk-N686-zero-${0##*/}"\n'
# A file this user can't read (mode 000). As root every file is readable, so the case is left out then.
fixture unreadable 'export FAKEKEY_N686=sk-N686-unreadable\n'
chmod 000 "${FIX}/unreadable/env.local"

M_SPACES1="scripts/env.sh: env.local line 1 has a character bash doesn't treat as a space (a byte order mark, a no-break space, a form feed or a carriage return). Replace it with a plain space. Nothing from env.local was loaded."
M_SPACES2="scripts/env.sh: env.local line 2 has a character bash doesn't treat as a space (a byte order mark, a no-break space, a form feed or a carriage return). Replace it with a plain space. Nothing from env.local was loaded."
M_UNCLOSED1="scripts/env.sh: env.local line 1 opens a quote that is never closed. Nothing from env.local was loaded."
M_UNCLOSED2="scripts/env.sh: env.local line 2 opens a quote that is never closed. Nothing from env.local was loaded."
m_stopped_unchecked() { printf 'scripts/env.sh: bash stopped loading env.local. Its message is hidden because it can print values. Run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set; the doctor doesn'"'"'t read the shell syntax from line %s on, so check those lines by hand too.' "$1"; }
m_stopped() { printf '%s' "scripts/env.sh: bash stopped loading env.local. Its message is hidden because it can print values. Run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set."; }
m_stopped_nochecker() { printf '%s' "scripts/env.sh: bash stopped loading env.local. Its message is hidden because it can print values. Build MindStone-Agent and run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set."; }
# bash 3.2 hands the EXIT trap a status of 0 for a file that ends inside a quote or a block; scripts/env.sh exits 1
# then. Newer bash hands it 2, bash's own status.
BASH_MAJOR="$("${BASH_BIN}" -c 'echo "${BASH_VERSINFO[0]}"')"
EOF_RC=2
# bash's own status for `exit` with a word or a number it can't take.
if [[ "${BASH_MAJOR}" == "3" ]]; then BADEXIT_RC=255; else BADEXIT_RC=2; fi
M_EARLY="scripts/env.sh: env.local ended its own load early (an exit or exec in the file, or the load was cut short). Nothing from env.local was loaded."
TRAP_LINE='{ _msa_env_local_status=$?; set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1; _msa_env_local_stopped "${_msa_env_local_status}"'
M_UNREADABLE="scripts/env.sh: env.local can't be read by this user; check its owner and mode. Nothing from env.local was loaded."

# The expected message and status with the checker, then without it (no node).
# The stop line for a file the checker reads up to line N, or (no checker) the one without a line number.
stopmsg() { if [[ "$1" == "checker" ]]; then m_stopped_unchecked "$2"; else m_stopped_nochecker; fi; }
expect() {
  local m="$2"
  case "$1:$m" in
    nbsp:checker|bom:checker) printf '%s\n127\nstop' "${M_SPACES1}" ;;
    nbsp:nochecker|bom:nochecker) printf '%s\n127\nstop' "$(m_stopped_nochecker)" ;;
    space:*) printf '%s\n1\nstop' "$(stopmsg "$m" 1)" ;;
    unbound:checker|unboundlate:checker) printf '%s\n1\nstop' "$(m_stopped)" ;;
    unbound:nochecker|unboundlate:nochecker) printf '%s\n1\nstop' "$(m_stopped_nochecker)" ;;
    unboundbefore:*) printf '%s\n1\nstop' "$(stopmsg "$m" 3)" ;;
    eofif:*) printf '%s\n2\nstop' "$(stopmsg "$m" 1)" ;;
    unclosed:checker) printf '%s\n2\nstop' "${M_UNCLOSED1}" ;;
    unclosedlate:checker) printf '%s\n2\nstop' "${M_UNCLOSED2}" ;;
    unclosed:nochecker|unclosedlate:nochecker) printf '%s\n2\nstop' "$(m_stopped_nochecker)" ;;
    badcmd:*) printf '%s\n127\nstop' "$(stopmsg "$m" 2)" ;;
    falsecmd:*) printf '%s\n1\nstop' "$(stopmsg "$m" 2)" ;;
    setxfail:*|setvfail:*) printf '%s\n127\nstop' "$(stopmsg "$m" 1)" ;;
    twostops:checker) printf '%s\n127\nstop' "${M_SPACES2}" ;;
    twostops:nochecker) printf '%s\n127\nstop' "$(m_stopped_nochecker)" ;;
    unreadable:*) printf '%s\n1\nstop' "${M_UNREADABLE}" ;;
    # An exit in the file, with any status, and an exec, now stop the start with a fixed line.
    exit0:*|exectrue:*|execprint:*) printf '%s\n1\nstop' "${M_EARLY}" ;;
    exit3:*|bgstop:*|exitplus:*) printf '%s\n3\nstop' "$(stopmsg "$m" 2)" ;;
    exitbare:*|execfalse:*|bgstopfalse:*) printf '%s\n1\nstop' "$(stopmsg "$m" 2)" ;;
    exitbare5:*) printf '%s\n5\nstop' "$(stopmsg "$m" 2)" ;;
    exitneg:*) printf '%s\n255\nstop' "$(stopmsg "$m" 2)" ;;
    exitword:*|exitkey:*|exithuge:*) printf '%s\n%s\nstop' "$(stopmsg "$m" 2)" "${BADEXIT_RC}" ;;
    roexit4:*) printf '%s\n4\nstop' "$(stopmsg "$m" 1)" ;;
    segv:*) printf '%s\n139\nstop' "$(stopmsg "$m" 2)" ;;
    *) printf '\n0\ncont' ;;
  esac
}

# After scripts/env.sh, in the shell that sourced it: what loaded (by hash), and that it left nothing behind.
AFTER='
[[ ! -f "${MINDSTONE_AGENT_RUNTIME_DIR}/wait-after" ]] || sleep 0.8
echo "CONT-STDERR" >&2
st=""
[[ "${FAKEKEY_N686:-}" == "" ]] || st+="K"
h() { if command -v sha256sum >/dev/null 2>&1; then printf "%s" "$1" | sha256sum | cut -d" " -f1; else printf "%s" "$1" | shasum -a 256 | cut -d" " -f1; fi; }
printf "CONT key=%s pem=%s seta=%s ml=%s fds=%s exit=%s xtrace=%s verbose=%s arr=%s\n" \
  "$(h "${FAKEKEY_N686:-}")" "$(h "${FAKEPEM_N686:-}")" "$(h "${FAKEA_N686:-}")" "$(h "${FAKEML_N686:-}")" \
  "$(o=""; for f in 3 4 5 6 7 8 9 50 51 52 53 54 55 56 57 58 59; do { : >&"$f"; } 2>/dev/null && o="${o}${f},"; done; echo "${o:-closed}")" "$(type -t exit)" \
  "$([[ $- == *x* ]] && echo on || echo off)" "$([[ $- == *v* ]] && echo on || echo off)" "${MSA_ARR_N686+crossed}${ARRX_N686+xcrossed}"
'

# What the CONT line must say for each file that loads.
expect_cont() {
  local key pem="" seta="" ml=""
  case "$1" in
    declare) key="sk-N686-declare" ;; typeset) key="sk-N686-typeset" ;; setcmd) key="sk-N686-set" ;;
    exportp) key="sk-N686-exportp" ;; envcmd) key="sk-N686-env" ;; echo) key="sk-N686-echo" ;;
    setx) key="sk-N686-setx" ;; setv) key="sk-N686-setv" ;; good) key="sk-N686-good" ;;
    extglob) key="sk-N686-extglob" ;; setefi) key="sk-N686-setefi" ;; retfi) key="sk-N686-retfi" ;;
    bgjob) key="sk-N686-bgjob" ;; bgjob2) key="sk-N686-bgjob2" ;; ifsjobs) key="sk-N686-ifsjobs" ;;
    bgearly) key="sk-N686-bgearly" ;; ifsdigit) key="sk-N686-ifsdigit" ;; jobs3) key="sk-N686-jobs3" ;;
    lock9) key="sk-N686-lock9" ;; close9) key="sk-N686-close9" ;; close8) key="sk-N686-close8" ;; close59) key="sk-N686-close59" ;; filetrap) key="sk-N686-filetrap" ;;
    setdash) key="sk-N686-setdash" ;; posparams) key="sk-N686-pos-none-0" ;; xarr) key="sk-N686-xarr" ;; zero) key="sk-N686-zero-${BASH_BIN##*/}" ;; msaarr) key="sk-N686-msaarr" ;; noclob) key="sk-N686-noclob" ;; tilde) key="~/keys/sk-N686-tilde" ;; rojobs) key="sk-N686-rojobs" ;; roifs) key="sk-N686-roifs" ;; execredir) key="sk-N686-execredir" ;; xtracefd1) key="sk-N686-xtracefd1" ;;
    heredoc) key=""; pem="$(printf -- '-----BEGIN FAKE N686-----\nsk-N686-pem-line\n-----END FAKE N686-----')" ;;
    seta) key=""; seta="sk-N686-seta" ;;
    multiline) key=""; ml="$(printf 'sk-N686-line1\nsk-N686-line2')" ;;
    *) key="" ;;
  esac
  local fds="closed"
  printf 'CONT key=%s pem=%s seta=%s ml=%s fds=%s exit=builtin xtrace=off verbose=off arr=' \
    "$(printf '%s' "${key}" | sha)" "$(printf '%s' "${pem}" | sha)" "$(printf '%s' "${seta}" | sha)" "$(printf '%s' "${ml}" | sha)" "${fds}"
}

CASES="nbsp bom space unbound unboundlate declare typeset setcmd exportp envcmd echo setx setv eofif unclosed unclosedlate badcmd falsecmd setxfail twostops exit0 exit3 exitbare exectrue execfalse good heredoc seta multiline exitword exitkey exitbare5 exitneg exitplus exithuge execprint execredir extglob setefi retfi unboundbefore bgjob bgjob2 ifsjobs bgearly bgstop bgstopfalse ifsdigit jobs3 lock9 close9 close8 close59 filetrap setdash noclob tilde posparams msaarr rojobs roifs roexit4 setvfail xtracefd1 xarr segv zero"
if [[ "$(id -u)" != "0" ]]; then CASES="${CASES} unreadable"; else echo "(running as root: the unreadable-file case is left out)"; fi

# check ID CASE WHERE OUT RC MODE: the leak check, the message, the status, and (for a start that goes on) the CONT line.
check() {
  local id="$1" case="$2" where="$3" out="$4" rc="$5" mode="$6"
  local exp msg status flow
  exp="$(expect "${case}" "${mode}")"
  msg="$(sed -n 1p <<<"${exp}")"
  status="$(sed -n 2p <<<"${exp}")"
  flow="$(sed -n 3p <<<"${exp}")"
  local leaks
  leaks="$(grep -c 'N686' <<<"${out}" || true)"
  if [[ "${leaks}" == "0" ]]; then pass "${id}" "${case} ${where}: no text from env.local in the output"; else fail "${id}" "${case} ${where}: ${leaks} output line(s) hold text from env.local"; fi
  local said
  said="$(grep '^scripts/env.sh: ' <<<"${out}" || true)"
  if [[ "${said}" == "${msg}" ]]; then pass "${id}" "${case} ${where}: scripts/env.sh says exactly what's expected$([[ -z "${msg}" ]] && echo ' (nothing)')"; else fail "${id}" "${case} ${where}: scripts/env.sh's message isn't the expected one"; fi
  if [[ "${rc}" == "${status}" ]]; then pass "${id}" "${case} ${where}: exit ${rc}"; else fail "${id}" "${case} ${where}: exit ${rc}, expected ${status}"; fi
  local others
  others="$(grep -v -e '^scripts/env.sh: ' -e '^CONT ' -e '^CONT-STDERR$' -e '^STUB-NODE-RAN$' <<<"${out}" | { if [[ "${case}" == "setvfail" ]]; then grep -vxF -e "${TRAP_LINE}" || true; else cat; fi; } | grep -c . || true)"
  if [[ "${others}" == "0" ]]; then pass "${id}" "${case} ${where}: no other output"; else fail "${id}" "${case} ${where}: ${others} other output line(s)"; fi
  if [[ "${flow}" == "cont" ]]; then
    if [[ "${where}" == sourced* ]]; then
      if [[ "$(grep '^CONT ' <<<"${out}" || true)" == "$(expect_cont "${case}")" ]]; then pass "${id}" "${case} ${where}: the file loaded (values match by hash) and env.sh left no fd, exit function or trace on"; else fail "${id}" "${case} ${where}: what loaded, or what env.sh left behind, isn't as expected"; fi
      local want_err=1
      if [[ "$(grep -c '^CONT-STDERR$' <<<"${out}" || true)" == "${want_err}" ]]; then pass "${id}" "${case} ${where}: stderr after the load is $([[ ${want_err} == 1 ]] && echo "the start's own" || echo "hidden, as documented for a closed saved copy")"; else fail "${id}" "${case} ${where}: stderr after the load isn't what it should be"; fi
    else
      if grep -q '^STUB-NODE-RAN$' <<<"${out}"; then pass "${id}" "${case} ${where}: the start went on"; else fail "${id}" "${case} ${where}: the start didn't go on"; fi
    fi
  else
    if grep -q -e '^CONT ' -e '^STUB-NODE-RAN$' <<<"${out}"; then fail "${id}" "${case} ${where}: the start went on, but bash stops on this file"; else pass "${id}" "${case} ${where}: the start stopped"; fi
  fi
}

run_sourced() { # CASE PATH: source scripts/env.sh in a shell, then report what it left
  local out rc=0
  out="$(PATH="$2" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/$1" "${BASH_BIN}" -c "source scripts/env.sh; ${AFTER}" 2>&1)" || rc=$?
  printf '%s\n%s' "${rc}" "${out}"
}
run_entry() { # CASE SCRIPT: an entry point with the stub node. The docker entrypoint runs its arguments, so it gets none.
  local out rc=0 args=(--version)
  [[ "$2" == *docker-gateway-entrypoint.sh ]] && args=()
  out="$(PATH="${STUB_BIN}:${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/$1" MINDSTONE_AGENT_GATEWAY_TOKEN=fake-gateway-token-0000 "${BASH_BIN}" "$2" ${args[@]+"${args[@]}"} 2>&1 </dev/null)" || rc=$?
  printf '%s\n%s' "${rc}" "${out}"
}

for case in ${CASES}; do
  r="$(run_sourced "${case}" "${PATH}")"
  check S1 "${case}" sourced "$(sed 1d <<<"${r}")" "$(sed -n 1p <<<"${r}")" checker
done
for case in ${CASES}; do
  r="$(run_sourced "${case}" "${NONODE_BIN}")"
  check S2 "${case}" sourced-no-node "$(sed 1d <<<"${r}")" "$(sed -n 1p <<<"${r}")" nochecker
done
for entry in scripts/mindstone scripts/start-gateway.sh scripts/docker-gateway-entrypoint.sh; do
  for case in ${CASES}; do
    r="$(run_entry "${case}" "${entry}")"
    check S3 "${case}" "via ${entry}" "$(sed 1d <<<"${r}")" "$(sed -n 1p <<<"${r}")" checker
  done
done

# S4: no env.local at all: scripts/env.sh says nothing and the start goes on.
mkdir -p "${FIX}/none"
r="$(run_sourced none "${PATH}")"
if [[ "$(sed -n 1p <<<"${r}")" == "0" && "$(sed 1d <<<"${r}" | grep -c '^scripts/env.sh: ' || true)" == "0" ]] && grep -q '^CONT .*fds=closed exit=builtin' <<<"${r}"; then pass S4 "no env.local: nothing said, the start goes on"; else fail S4 "no env.local: unexpected output or status"; fi

# S5: the checker's verdict is used only in its fixed shape. A checker that prints file text is ignored, not echoed.
EVIL="${TEMP}/evil"
mkdir -p "${EVIL}/packages/mindstone-core/dist/doctor" "${EVIL}/scripts"
cp scripts/env.sh "${EVIL}/scripts/env.sh"
printf 'export function envLocalShellVerdict() { return "spaces 1 sk-N686-from-checker"; }\n' >"${EVIL}/packages/mindstone-core/dist/doctor/env-local.js"
out5=""; rc5=0
out5="$(cd "${EVIL}" && MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/unbound" "${BASH_BIN}" -c 'source scripts/env.sh' 2>&1)" || rc5=$?
if [[ "$(grep -c N686 <<<"${out5}" || true)" == "0" && "${out5}" == "$(m_stopped_nochecker)" && "${rc5}" == "1" ]]; then pass S5 "a verdict not in the fixed shape is ignored: no text from it is printed"; else fail S5 "a verdict not in the fixed shape reached the output, or the fallback message is wrong"; fi

# S7: NODE_OPTIONS meant for the gateway must not reach the checker: a preload that prints would change the verdict
# (and so the message) and its own output.
printf 'process.stdout.write("PRELOAD-OUT "); process.stderr.write("PRELOAD-ERR\\n");\n' >"${TEMP}/preload.cjs"
out7=""; rc7=0
out7="$(NODE_OPTIONS="--require ${TEMP}/preload.cjs" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/nbsp" perl -e 'alarm shift; exec @ARGV' 30 "${BASH_BIN}" -c 'source scripts/env.sh' 2>&1)" || rc7=$?
if [[ "${rc7}" == "127" && "${out7}" == "${M_SPACES1}" ]]; then pass S7 "NODE_OPTIONS with a preload: the checker runs without it, and nothing else is printed"; else fail S7 "NODE_OPTIONS with a preload: exit ${rc7}, or the message or other output isn't as expected"; fi

# S8: the shell that sources env.sh keeps its own state: its EXIT trap (which still runs, also when bash stops on the
# file), a background job it started, an fd 9 it holds open, set -x, and an exit function of its own.
caller='
trap "echo CALLER-TRAP-RAN rc=\$?" EXIT
(sleep 0.6; echo CALLER-BG-DONE) &
exec 9>/dev/null
exit() { builtin exit "$@"; }
set -xv
source scripts/env.sh
st="$-"
set +xv
printf "CALLER fd9=%s trap=%s exitfn=%s xtrace=%s verbose=%s\n" "$( { : >&9; } 2>/dev/null && echo open || echo closed)" "$(trap -p EXIT | grep -c CALLER-TRAP-RAN)" "$(type -t exit)" "$([[ ${st} == *x* ]] && echo on || echo off)" "$([[ ${st} == *v* ]] && echo on || echo off)"
wait
'
out8=""; rc8=0
out8="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c "${caller}" 2>/dev/null)" || rc8=$?
if [[ "${rc8}" == "0" && "$(grep '^CALLER ' <<<"${out8}")" == "CALLER fd9=open trap=1 exitfn=function xtrace=on verbose=on" ]] && grep -q '^CALLER-BG-DONE$' <<<"${out8}" && [[ "$(tail -1 <<<"${out8}")" == "CALLER-TRAP-RAN rc=0" ]]; then pass S8 "a file that loads: the caller's trap, job, fd 9, set -x, set -v and exit function are all as they were"; else fail S8 "a file that loads: the caller's own state changed"; fi
out8=""; rc8=0
out8="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/unbound" "${BASH_BIN}" -c "${caller}" 2>&1)" || rc8=$?
# The caller's own background job may still print after the shell exits (it never reaches its wait), as it always
# did: the order checked is the message, then the caller's trap.
m8="$(grep -n -x -F "$(m_stopped)" <<<"${out8}" | head -1 | cut -d: -f1 || true)"
t8="$(grep -n -x 'CALLER-TRAP-RAN rc=1' <<<"${out8}" | head -1 | cut -d: -f1 || true)"
if [[ "${rc8}" == "1" && "$(grep -c N686 <<<"${out8}" || true)" == "0" && -n "${m8}" && -n "${t8}" && "${t8}" -gt "${m8}" ]]; then pass S8 "a file bash stops on: the message, then the caller's own trap runs, and no text from the file"; else fail S8 "a file bash stops on: the caller's trap didn't run after the message, or text from the file showed"; fi

# The caller's trap gets the status the start ends with as $?: a deliberate exit 5 gets the stop line and ends with 5.
out8=""; rc8=0
out8="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/exit5" "${BASH_BIN}" -c 'trap "echo CALLER-TRAP-RAN rc=\$?" EXIT; source scripts/env.sh; echo NOT-REACHED' 2>&1)" || rc8=$?
if [[ "${rc8}" == "5" && "${out8}" == "$(m_stopped_unchecked 2)"$'\n'"CALLER-TRAP-RAN rc=5" ]]; then pass S8 "exit 5 in the file: the stop line, then the caller's trap sees 5, and the start ends with 5"; else fail S8 "exit 5 in the file: exit ${rc8}, or not the stop line then the caller's trap with 5"; fi
# A job the file started, then a stop, with a caller trap that runs a command in the foreground: bash must not report
# the job (the report quotes its command line).
out8=""; rc8=0
out8="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/bgfail" "${BASH_BIN}" -c 'trap "sleep 0.8; echo CALLER-TRAP-RAN" EXIT; source scripts/env.sh' 2>&1)" || rc8=$?
if [[ "${rc8}" == "1" && "$(grep -c N686 <<<"${out8}" || true)" == "0" ]] && grep -qx 'CALLER-TRAP-RAN' <<<"${out8}"; then pass S8 "a job, then a stop, then a caller trap that waits: no text from the file"; else fail S8 "a job, then a stop, then a caller trap that waits: exit ${rc8}, or text from the file showed"; fi

# S10: a caller that holds fds 3 to 9 open: env.sh's saved copies go above them, so a job report on a stop stays
# hidden (bash 3.2 prints it before the EXIT trap otherwise).
out10=""; rc10=0
out10="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/bgstopfalse" "${BASH_BIN}" -c 'exec 3>/dev/null 4>/dev/null 5>/dev/null 6>/dev/null 7>/dev/null 8>/dev/null 9>/dev/null; source scripts/env.sh' 2>&1)" || rc10=$?
if [[ "${rc10}" == "1" && "${out10}" == "$(m_stopped_unchecked 2)" ]]; then pass S10 "caller holds fds 3 to 9: a job, then a stop: only the stop line"; else fail S10 "caller holds fds 3 to 9: exit ${rc10}, or text other than the stop line"; fi

# S11: values arrive byte for byte (compared by sha256 only): a here-doc PEM, newlines, tabs, quotes and $, an empty
# value, a value ending in spaces, and non-ASCII text. `unset` in the file removes a name env.sh exported, `export -n`
# un-exports one, a non-exported MINDSTONE_ name reaches the sourcing shell, and SHLVL, _, PWD and BASH* never cross.
mkdir -p "${FIX}/roundtrip"
cat >"${FIX}/roundtrip/env.local" <<'RT'
export RT_PEM_N686="$(cat <<EOF
-----BEGIN FAKE N686-----
sk-N686-pem-A
sk-N686-pem-B
-----END FAKE N686-----
EOF
)"
export RT_MIX_N686=$'line1 sk-N686\nline2\ttab "dq" \'sq\' $notvar `bt` \\ end'
export RT_EMPTY_N686=""
export RT_SPACES_N686="sk-N686 trailing  "
export RT_UTF_N686="sk-N686-é漢字🙂"
RT_ALLB_N686=""; for i in $(seq 1 255); do RT_ALLB_N686="${RT_ALLB_N686}$(printf "\\$(printf '%03o' "$i")")"; done; RT_ALLB_N686="${RT_ALLB_N686}sk-N686"; export RT_ALLB_N686
unset MINDSTONE_AGENT_GATEWAY_HOST
export -n MINDSTONE_AGENT_GATEWAY_PORT
export -n RT_EXPN_N686
MINDSTONE_AGENT_CONFIG=/nonexistent/sk-N686-config.json
cd /
export BASH_ENV=/nonexistent/sk-N686-bashenv
export SHLVL=99
RT
rt_expect() {
  local pem mix
  pem=$'-----BEGIN FAKE N686-----\nsk-N686-pem-A\nsk-N686-pem-B\n-----END FAKE N686-----'
  mix=$'line1 sk-N686\nline2\ttab "dq" \'sq\' $notvar `bt` \\ end'
  printf '%s %s %s %s %s %s' "$(printf '%s' "${pem}" | sha)" "$(printf '%s' "${mix}" | sha)" "$(printf '' | sha)" \
    "$(printf '%s' "sk-N686 trailing  " | sha)" "$(printf '%s' "sk-N686-é漢字🙂" | sha)" "$(printf '%s' "/nonexistent/sk-N686-config.json" | sha)"
  local RT_ALLB_N686="" i
  for i in $(seq 1 255); do RT_ALLB_N686="${RT_ALLB_N686}$(printf "\\$(printf '%03o' "$i")")"; done
  printf ' %s' "$(printf '%s' "${RT_ALLB_N686}sk-N686" | sha)"
}
rt_after='
h() { if command -v sha256sum >/dev/null 2>&1; then printf "%s" "$1" | sha256sum | cut -d" " -f1; else printf "%s" "$1" | shasum -a 256 | cut -d" " -f1; fi; }
printf "RT %s %s %s %s %s %s %s\n" "$(h "${RT_PEM_N686-}")" "$(h "${RT_MIX_N686-}")" "$(h "${RT_EMPTY_N686-UNSET}")" "$(h "${RT_SPACES_N686-}")" "$(h "${RT_UTF_N686-}")" "$(h "${MINDSTONE_AGENT_CONFIG-}")" "$(h "${RT_ALLB_N686-}")"
printf "RTSTATE host=%s port=%s portexported=%s cfgexported=%s pwd=%s shlvl=%s bashenv=%s lcall=%s expn=%s\n" "${MINDSTONE_AGENT_GATEWAY_HOST-unset}" "${MINDSTONE_AGENT_GATEWAY_PORT-unset}" "$(declare -p MINDSTONE_AGENT_GATEWAY_PORT 2>/dev/null | grep -q -- "-x" && echo yes || echo no)" "$(declare -p MINDSTONE_AGENT_CONFIG 2>/dev/null | grep -q -- "-x" && echo yes || echo no)" "$([[ "$PWD" == "$_pwd0" ]] && echo same || echo changed)" "$([[ "$SHLVL" == "$_shlvl0" ]] && echo same || echo changed)" "${BASH_ENV-unset}" "$([[ "${LC_ALL-unset}" == "$_lc0" ]] && echo same || echo changed)" "$(declare -p RT_EXPN_N686 2>/dev/null | grep -q -- "-x" && echo exported || echo "${RT_EXPN_N686-unset}")"
'
out11=""; rc11=0
out11="$(cd "${ROOT}" && RT_EXPN_N686=keep MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/roundtrip" "${BASH_BIN}" -c '_pwd0="$PWD"; _shlvl0="$SHLVL"; _lc0="${LC_ALL-unset}"; source scripts/env.sh; '"${rt_after}" 2>&1)" || rc11=$?
if [[ "${rc11}" == "0" && "$(grep '^RT ' <<<"${out11}" | cut -d' ' -f2-)" == "$(rt_expect)" ]]; then pass S11 "the values arrive byte for byte (PEM, newlines, tabs, quotes, \$, empty, trailing spaces, non-ASCII, every byte 1 to 255 but the newline), by hash"; else fail S11 "a value didn't arrive byte for byte (exit ${rc11})"; fi
if [[ "$(grep '^RTSTATE ' <<<"${out11}")" == "RTSTATE host=unset port=19789 portexported=no cfgexported=no pwd=same shlvl=same bashenv=unset lcall=same expn=keep" ]]; then pass S11 "unset and export -n carry over (also for a name with no MINDSTONE_ prefix); a non-exported MINDSTONE_ name arrives unexported; PWD, SHLVL and BASH_ENV don't cross; the caller's LC_ALL is unchanged"; else fail S11 "unset, export -n or the names that must not cross aren't as expected"; fi
if [[ "$(grep -c N686 <<<"${out11}" || true)" == "0" ]]; then pass S11 "no text from the file in the output"; else fail S11 "text from the file in the output"; fi
if [[ -z "$(ls -A "${FIX}/roundtrip" | grep '^\.env\.local\.load\.' || true)" ]]; then pass S11 "the private load file is gone"; else fail S11 "the private load file was left in the runtime folder"; fi

# S12: a background subshell in the file (a token refresher, say) doesn't hold up the start; and a caller running under
# bash -x sees no value from the file in its trace.
mkdir -p "${FIX}/bgsub"
printf '( sleep 4; : ) &\nexport FAKEKEY_N686=sk-N686-bgsub\n' >"${FIX}/bgsub/env.local"
t0="$(date +%s)"
out12="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/bgsub" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || true
t1="$(date +%s)"
if [[ "${out12}" == "CONT K" && $((t1 - t0)) -lt 3 ]]; then pass S12 "a background subshell in the file doesn't hold up the start ($((t1 - t0)) s)"; else fail S12 "a background subshell held up the start, or the file didn't load ($((t1 - t0)) s)"; fi
out12="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -x -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || true
if [[ "$(grep -c N686 <<<"${out12}" || true)" == "0" ]] && grep -q '^CONT K$' <<<"${out12}"; then pass S12 "a caller under bash -x: no value from the file in its trace"; else fail S12 "a caller under bash -x: a value from the file showed in its trace"; fi
# Every case above leaves nothing but env.local in its runtime folder.
left="$(find "${FIX}" -name '.env.local.load.*' 2>/dev/null | wc -l | tr -d ' ')"
if [[ "${left}" == "0" ]]; then pass S12 "no private load file left in any runtime folder"; else fail S12 "${left} private load file(s) left behind"; fi

# S13: what the child hands back is checked before any of it is taken in. A copy of env.sh whose child writes a line
# with a bad name, or no END, must stop with the fixed line (and a count), take nothing in, and print no line's content.
for kind in badline noend afterend; do
  W="${TEMP}/s13-${kind}"
  mkdir -p "${W}/scripts" "${W}/packages/mindstone-core/dist/doctor"
  cp packages/mindstone-core/dist/doctor/env-local.js "${W}/packages/mindstone-core/dist/doctor/env-local.js"
  # A copy of env.sh without the child's END record to change can't be tested this way: that is a failure by name.
  if ! python3 - "${W}/scripts/env.sh" "${kind}" <<'PY'
import sys
src = open("scripts/env.sh").read()
path, kind = sys.argv[1], sys.argv[2]
old = 'printf "END\\0\\0\\0"'
if kind == "badline":
    new = 'printf "x\\0bad-name\\0sk-N686-bad\\0END\\0\\0\\0"'
elif kind == "afterend":
    new = 'printf "END\\0\\0\\0x\\0EXTRA_N686\\0sk-N686-extra\\0"'
else:
    new = ':'
if src.count(old) != 1:
    sys.exit(1)
open(path, "w").write(src.replace(old, new))
PY
  then fail S13 "${kind}: this env.sh has no child list to corrupt"; continue; fi
  out13=""; rc13=0
  out13="$(cd "${W}" && MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc13=$?
  if [[ "${kind}" == "badline" || "${kind}" == "afterend" ]]; then want="scripts/env.sh: 1 line(s) of what env.local's load handed back couldn't be read. Nothing from env.local was loaded."; else want="${M_EARLY}"; fi
  if [[ "${rc13}" == "1" && "${out13}" == "${want}" ]]; then pass S13 "${kind}: the fixed line, exit 1, nothing taken in, no line's content"; else fail S13 "${kind}: exit ${rc13}, or not exactly the fixed line"; fi
done

# S14: the private load file is mode 600 even under the caller's umask 000 (the file records it while it loads).
mkdir -p "${FIX}/perm"
printf 'ls -l "$MINDSTONE_AGENT_RUNTIME_DIR"/.env.local.load.* >"$MINDSTONE_AGENT_RUNTIME_DIR/perm.txt" 2>&1\nexport FAKEKEY_N686=sk-N686-perm\n' >"${FIX}/perm/env.local"
(umask 000; MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/perm" "${BASH_BIN}" -c 'source scripts/env.sh' >/dev/null 2>&1) || true
if [[ "$(cut -c1-10 "${FIX}/perm/perm.txt" 2>/dev/null)" == "-rw-------" ]]; then pass S14 "the private load file is mode 600 under umask 000"; else fail S14 "the private load file isn't mode 600 under umask 000"; fi

# S15: the child is the same bash as the shell that sources env.sh, not whatever `bash` PATH finds.
mkdir -p "${TEMP}/badbash"
printf '#!/bin/sh\nexit 99\n' >"${TEMP}/badbash/bash"
chmod +x "${TEMP}/badbash/bash"
out15=""; rc15=0
out15="$(PATH="${TEMP}/badbash:${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc15=$?
if [[ "${rc15}" == "0" && "${out15}" == "CONT K" ]]; then pass S15 "a bash on PATH that fails doesn't matter: the child is \$BASH"; else fail S15 "the child isn't \$BASH (exit ${rc15})"; fi

# S16 (bash 4.1 and later): a caller tracing to its own fd with BASH_XTRACEFD sees no value from the file.
if [[ "${BASH_MAJOR}" != "3" ]]; then
  (MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'exec 7>"$1"; BASH_XTRACEFD=7; set -x; source scripts/env.sh' _ "${TEMP}/xtrace.txt" >/dev/null 2>&1) || true
  if [[ -s "${TEMP}/xtrace.txt" && "$(grep -c N686 "${TEMP}/xtrace.txt" || true)" == "0" ]]; then pass S16 "a caller with BASH_XTRACEFD: no value from the file in its trace"; else fail S16 "a caller with BASH_XTRACEFD: a value from the file in its trace, or no trace written"; fi
else
  echo "(bash 3.2 has no BASH_XTRACEFD: S16 is left out)"
fi

# S17: a Turkish locale, where a range like A-Z leaves out I and i, still loads a file (when this machine has it).
tr_locale="$(locale -a 2>/dev/null | grep -i -m1 '^tr_TR\.utf' || true)"
if [[ -n "${tr_locale}" ]]; then
  out17=""; rc17=0
  out17="$(LC_ALL="${tr_locale}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${MINDSTONE_AGENT_DATA_DIR:+D}"' 2>&1)" || rc17=$?
  if [[ "${rc17}" == "0" && "${out17}" == "CONT K D" ]]; then pass S17 "LC_ALL=${tr_locale}: the file loads"; else fail S17 "LC_ALL=${tr_locale}: exit ${rc17}, the file didn't load"; fi
  # A caller that made LC_ALL readonly keeps its Turkish locale for the read too (the names are read in the C locale
  # otherwise), so only the explicit letter list keeps names with I and i readable there.
  out17=""; rc17=0
  out17="$(LC_ALL="${tr_locale}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'set -euo pipefail; readonly LC_ALL; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${MINDSTONE_AGENT_DATA_DIR:+D}"' 2>&1)" || rc17=$?
  if [[ "${rc17}" == "0" && "${out17}" == "CONT K D" ]]; then pass S17 "readonly LC_ALL=${tr_locale}: the file loads"; else fail S17 "readonly LC_ALL=${tr_locale}: exit ${rc17}, the file didn't load"; fi
else
  echo "(no tr_TR UTF-8 locale on this machine: S17 is left out)"
fi

# S18: a caller with an IFS of its own, and an exported array of its own: an unset in the file still carries, and the
# caller's array is left alone.
mkdir -p "${FIX}/unsethost"
printf 'unset MINDSTONE_AGENT_GATEWAY_HOST\nexport FAKEKEY_N686=sk-N686-unsethost\n' >"${FIX}/unsethost/env.local"
out18=""
out18="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/unsethost" "${BASH_BIN}" -c 'export IFS=,; export CALLER_ARR; CALLER_ARR=(a b); source scripts/env.sh; printf "host=%s arr=%s key=%s ifs=[%s]\n" "${MINDSTONE_AGENT_GATEWAY_HOST-unset}" "${CALLER_ARR[1]-gone}" "${FAKEKEY_N686:+K}" "${IFS}"' 2>&1)" || true
if [[ "${out18}" == "host=unset arr=b key=K ifs=[,]" ]]; then pass S18 "caller exports IFS=, and an array: the unset carries, the array and IFS stay"; else fail S18 "caller exports IFS=, or an array: not as expected"; fi

# S19: a relative runtime folder and a `cd` in the file: the load list still lands in, and is read from, its own file.
mkdir -p "${FIX}/cdrel"
printf 'cd /\nexport FAKEKEY_N686=sk-N686-cdrel\n' >"${FIX}/cdrel/env.local"
out19=""; rc19=0
out19="$(cd "${FIX}" && MINDSTONE_AGENT_RUNTIME_DIR=cdrel "${BASH_BIN}" -c 'source "$1"; echo "CONT ${FAKEKEY_N686:+K}"' _ "${ROOT}/scripts/env.sh" 2>&1)" || rc19=$?
if [[ "${rc19}" == "0" && "${out19}" == "CONT K" && -z "$(ls -A "${FIX}/cdrel" | grep '^\.env\.local\.load\.' || true)" ]]; then pass S19 "a relative runtime folder and a cd in the file: the file loads, no load file left"; else fail S19 "a relative runtime folder and a cd in the file: exit ${rc19}, or not loaded"; fi

# S20: a caller with readonly exported names (one the file leaves alone, one it sets), in normal and POSIX mode: the
# file loads, and each readonly name keeps the caller's value.
mkdir -p "${FIX}/rocaller"
printf 'export ROX_N686=sk-N686-new\nexport FAKEKEY_N686=sk-N686-rocaller\n' >"${FIX}/rocaller/env.local"
for mode in normal posix; do
  flag=""; [[ "${mode}" == "posix" ]] && flag="--posix"
  out20=""; rc20=0
  out20="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/rocaller" "${BASH_BIN}" ${flag} -c 'export ROX_N686=old ROY_N686=keep; readonly ROX_N686 ROY_N686; . scripts/env.sh; echo "CONT ${ROX_N686} ${ROY_N686} ${FAKEKEY_N686:+K}"' 2>&1)" || rc20=$?
  if [[ "${rc20}" == "0" && "${out20}" == "CONT old keep K" ]]; then pass S20 "${mode} mode, readonly exported names in the caller: the file loads, they keep their values"; else fail S20 "${mode} mode, readonly exported names in the caller: exit ${rc20}, or not as expected"; fi
done

# S22: a value that ends in an incomplete multibyte character (Latin-1 é in a UTF-8 locale), in the file and in the
# caller's own environment: the file loads and the values arrive byte for byte (bash 4 and later read the byte and the
# NUL after it as one character outside the C locale).
utf_locale="$(locale -a 2>/dev/null | grep -i -m1 -E '^(C|en_US)\.utf-?8$' || true)"
if [[ -n "${utf_locale}" ]]; then
  mkdir -p "${FIX}/mbend"
  printf 'export MB_N686="sk-N686-caf\351"\nexport MB2_N686=sk-N686-second\n' >"${FIX}/mbend/env.local"
  out22=""; rc22=0
  out22="$(CALLER_MB_N686="$(printf 'sk-N686-caller\351')" LC_ALL="${utf_locale}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/mbend" "${BASH_BIN}" -c 'export CALLER_MB_N686; h() { if command -v sha256sum >/dev/null 2>&1; then printf "%s" "$1" | sha256sum | cut -d" " -f1; else printf "%s" "$1" | shasum -a 256 | cut -d" " -f1; fi; }; source scripts/env.sh; echo "MB $(h "${MB_N686-}") $(h "${MB2_N686-}") $(h "${CALLER_MB_N686-}")"' 2>&1)" || rc22=$?
  want22="MB $(printf 'sk-N686-caf\351' | sha) $(printf 'sk-N686-second' | sha) $(printf 'sk-N686-caller\351' | sha)"
  if [[ "${rc22}" == "0" && "${out22}" == "${want22}" ]]; then pass S22 "LC_ALL=${utf_locale}: a value ending in a lone Latin-1 byte loads byte for byte, in the file and in the caller"; else fail S22 "LC_ALL=${utf_locale}: a value ending in a lone Latin-1 byte didn't load byte for byte (exit ${rc22})"; fi
else
  echo "(no UTF-8 locale on this machine: S22 is left out)"
fi

# S23 (bash 4.1 and later): the caller exports BASH_XTRACEFD to its own fd, and the file turns on set -x: the file's
# trace doesn't reach that fd.
if [[ "${BASH_MAJOR}" != "3" ]]; then
  : >"${TEMP}/xtrace23.txt"
  (MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/setx" "${BASH_BIN}" -c 'exec 7>"$1"; export BASH_XTRACEFD=7; source scripts/env.sh' _ "${TEMP}/xtrace23.txt" >/dev/null 2>&1) || true
  if [[ "$(grep -c N686 "${TEMP}/xtrace23.txt" || true)" == "0" ]]; then pass S23 "a caller's exported BASH_XTRACEFD: the file's own set -x traces nothing to it"; else fail S23 "a caller's exported BASH_XTRACEFD: the file's trace reached it, values included"; fi
else
  echo "(bash 3.2 has no BASH_XTRACEFD: S23 is left out)"
fi

# S24: a file that sets PATH to a folder without the usual commands still loads.
mkdir -p "${FIX}/pathless"
printf 'export PATH=/nonexistent-pathless-bin\nexport FAKEKEY_N686=sk-N686-pathless\n' >"${FIX}/pathless/env.local"
out24=""; rc24=0
out24="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/pathless" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${PATH}"' 2>&1)" || rc24=$?
if [[ "${rc24}" == "0" && "${out24}" == "CONT K /nonexistent-pathless-bin" ]]; then pass S24 "a file that sets a PATH without the usual commands still loads"; else fail S24 "a file that sets a PATH without the usual commands: exit ${rc24}, not loaded"; fi

# S25: the file reads no input: text piped into the start doesn't reach it.
mkdir -p "${FIX}/stdin"
printf 'read -r _line || true\nexport FAKEKEY_N686="got-${_line-}"\n' >"${FIX}/stdin/env.local"
out25=""; rc25=0
out25="$(printf 'piped-text\n' | MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/stdin" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686-unset}"' 2>&1)" || rc25=$?
if [[ "${rc25}" == "0" && "${out25}" == "CONT got-" ]]; then pass S25 "the file reads no input: piped text doesn't reach it"; else fail S25 "the file read the start's input (exit ${rc25})"; fi

# S27: in a single-byte locale, a non-ASCII name in the caller's environment doesn't stop the load.
iso_locale="$(locale -a 2>/dev/null | grep -i -m1 -E '\.(iso8859-1|iso88591)$' || true)"
if [[ -n "${iso_locale}" ]]; then
  out27=""; rc27=0
  out27="$(env "$(printf 'caf\351')=1" LC_ALL="${iso_locale}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc27=$?
  if [[ "${rc27}" == "0" && "${out27}" == "CONT K" ]]; then pass S27 "LC_ALL=${iso_locale} and a non-ASCII name in the environment: the file loads"; else fail S27 "LC_ALL=${iso_locale} and a non-ASCII name in the environment: exit ${rc27}"; fi
  mkdir -p "${FIX}/iso27"
  printf 'MSA_caf\351_N686=sk-N686-v\nunset caf\351\nexport FAKEKEY_N686=sk-N686-iso27\n' >"${FIX}/iso27/env.local"
  out27=""; rc27=0
  out27="$(env "$(printf 'caf\351')=1" LC_ALL="${iso_locale}" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/iso27" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc27=$?
  if [[ "${rc27}" == "0" && "${out27}" == "CONT K" ]]; then pass S27 "LC_ALL=${iso_locale}: a file that sets a non-ASCII MSA_ name and unsets a non-ASCII name still loads"; else fail S27 "LC_ALL=${iso_locale}: a file that sets a non-ASCII MSA_ name or unsets a non-ASCII name: exit ${rc27}"; fi
else
  echo "(no ISO-8859-1 locale on this machine: S27 is left out)"
fi

# S28: a file that sets LC_ALL to a locale this machine doesn't have: bash's warning, which quotes the value, isn't shown.
mkdir -p "${FIX}/badloc"
printf 'export LC_ALL=sk-N686-badloc\nexport FAKEKEY_N686=sk-N686-badloc\n' >"${FIX}/badloc/env.local"
out28=""; rc28=0
out28="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/badloc" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${LC_ALL:+L}"' 2>&1)" || rc28=$?
if [[ "${rc28}" == "0" && "${out28}" == "CONT K L" ]]; then pass S28 "a file that sets LC_ALL to a missing locale: it loads, and no warning with the value is shown"; else fail S28 "a file that sets LC_ALL to a missing locale: exit ${rc28}, or other output"; fi

# S29: a caller that made LC_ALL readonly loads the file; one that made IFS readonly stops with a fixed line. Either
# way no private load file is left behind.
M_ROIFS="scripts/env.sh: this shell's IFS is readonly, so what env.local's load handed back can't be read unchanged. Nothing from env.local was loaded."
mkdir -p "${FIX}/ro29"
printf 'export FAKEKEY_N686=sk-N686-ro29\n' >"${FIX}/ro29/env.local"
out29=""; rc29=0
out29="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/ro29" "${BASH_BIN}" -c 'set -euo pipefail; export LC_ALL=C; readonly LC_ALL; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc29=$?
left29="$(ls -A "${FIX}/ro29" | grep -c '^\.env\.local\.load\.' || true)"
if [[ "${rc29}" == "0" && "${out29}" == "CONT K" && "${left29}" == "0" ]]; then pass S29 "a caller with a readonly LC_ALL: the file loads, no load file left"; else fail S29 "a caller with a readonly LC_ALL: exit ${rc29}, not loaded, or ${left29} load file(s) left"; fi
out29=""; rc29=0
out29="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/ro29" "${BASH_BIN}" -c 'set -euo pipefail; readonly IFS; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc29=$?
left29="$(ls -A "${FIX}/ro29" | grep -c '^\.env\.local\.load\.' || true)"
if [[ "${rc29}" == "1" && "${out29}" == "${M_ROIFS}" && "${left29}" == "0" ]]; then pass S29 "a caller with a readonly IFS: the fixed line, exit 1, no load file left"; else fail S29 "a caller with a readonly IFS: exit ${rc29}, not the fixed line, or ${left29} load file(s) left"; fi
# A caller whose IFS holds the last letter of a readonly name it holds, a letter found nowhere else in the line
# (`read` without `IFS=` would drop it): the name is still seen as readonly.
mkdir -p "${FIX}/ro29b"
printf 'export ROFOO_N686Q=sk-N686-ro29b\nexport FAKEKEY_N686=sk-N686-ro29b\n' >"${FIX}/ro29b/env.local"
out29=""; rc29=0
out29="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/ro29b" "${BASH_BIN}" -c 'set -euo pipefail; readonly ROFOO_N686Q; IFS=Q; source scripts/env.sh; echo "CONT ${ROFOO_N686Q-unset} ${FAKEKEY_N686:+K}"' 2>&1)" || rc29=$?
if [[ "${rc29}" == "0" && "${out29}" == "CONT unset K" ]]; then pass S29 "a caller with IFS=Q and a readonly name ending in Q: the file loads, the name keeps the caller's value"; else fail S29 "a caller with IFS=Q and a readonly name ending in Q: exit ${rc29}, or not as expected"; fi

# S30: a runtime folder this user can't write to (env.local only has to be readable) still loads, through a private
# file in mktemp's own folder that is gone afterwards. The file records the load file's path while it loads.
if [[ "$(id -u)" != "0" ]]; then
  mkdir -p "${FIX}/rofolder" "${TEMP}/tmp30"
  printf 'printf "%%s\\n" "${_msa_d}" >"${S30_MARK}"\nexport FAKEKEY_N686=sk-N686-rofolder\n' >"${FIX}/rofolder/env.local"
  (S30_MARK="${TEMP}/mark30-warm" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/rofolder" "${BASH_BIN}" -c 'export S30_MARK; source scripts/env.sh' >/dev/null 2>&1) || true
  chmod 555 "${FIX}/rofolder"
  out30=""; rc30=0
  out30="$(S30_MARK="${TEMP}/mark30" TMPDIR="${TEMP}/tmp30" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/rofolder" "${BASH_BIN}" -c 'export S30_MARK; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc30=$?
  chmod 755 "${FIX}/rofolder"
  load30="$(cat "${TEMP}/mark30" 2>/dev/null || true)"
  if [[ "${rc30}" == "0" && "${out30}" == "CONT K" && -n "${load30}" && "${load30}" != "${FIX}/rofolder/"* && ! -e "${load30}" ]]; then pass S30 "a runtime folder that can't be written to: the file loads through a load file outside it, which is gone afterwards"; else fail S30 "a runtime folder that can't be written to: exit ${rc30}, not loaded, or its load file [${load30}] is in the folder or left behind"; fi
else
  echo "(running as root: S30 is left out)"
fi

# S31: a startup file the caller exports in BASH_ENV doesn't run in the child: a key it sets, which env.sh unset,
# doesn't come back.
printf 'export OPENAI_API_KEY=sk-N686-bashenv\n' >"${TEMP}/bashenv31.sh"
out31=""; rc31=0
out31="$(env -u MSA_ALLOW_HOST_PROVIDER_ENV BASH_ENV="${TEMP}/bashenv31.sh" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${OPENAI_API_KEY:+back}"' 2>&1)" || rc31=$?
if [[ "${rc31}" == "0" && "${out31}" == "CONT K " ]]; then pass S31 "a caller's BASH_ENV doesn't run in the child: a hosted key env.sh unset stays unset"; else fail S31 "a caller's BASH_ENV ran in the child, or the file didn't load (exit ${rc31})"; fi
# A caller with a readonly BASH_ENV still loads (its startup file then runs in the child too, as documented), and a
# caller's exported ENV is left as it is.
out31=""; rc31=0
out31="$(env -u MSA_ALLOW_HOST_PROVIDER_ENV BASH_ENV="${TEMP}/bashenv31.sh" MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'readonly BASH_ENV; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K}"' 2>&1)" || rc31=$?
if [[ "${rc31}" == "0" && "${out31}" == "CONT K" ]]; then pass S31 "a caller with a readonly BASH_ENV: the file loads"; else fail S31 "a caller with a readonly BASH_ENV: exit ${rc31}, or not loaded"; fi
out31=""; rc31=0
out31="$(ENV=/nonexistent/env31 MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'export ENV; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${ENV-unset}"' 2>&1)" || rc31=$?
if [[ "${rc31}" == "0" && "${out31}" == "CONT K /nonexistent/env31" ]]; then pass S31 "a caller's exported ENV is left as it is"; else fail S31 "a caller's exported ENV changed, or the file didn't load (exit ${rc31})"; fi

# S32: the caller's exported OPTIND is left as it is.
out32=""; rc32=0
out32="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'OPTIND=3; export OPTIND; source scripts/env.sh; echo "CONT ${FAKEKEY_N686:+K} ${OPTIND}"' 2>&1)" || rc32=$?
if [[ "${rc32}" == "0" && "${out32}" == "CONT K 3" ]]; then pass S32 "the caller's exported OPTIND is kept"; else fail S32 "the caller's exported OPTIND changed, or the file didn't load (exit ${rc32})"; fi

# S9: with stderr closed, a file that loads still loads, and one bash stops on still stops (with nothing to say it on).
out9=""; rc9=0
out9="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/good" "${BASH_BIN}" -c 'source scripts/env.sh; echo "LOADED ${FAKEKEY_N686:+K}"' 2>&-)" || rc9=$?
if [[ "${rc9}" == "0" && "${out9}" == "LOADED K" ]]; then pass S9 "stderr closed: the file still loads"; else fail S9 "stderr closed: exit ${rc9}, the file didn't load"; fi
out9=""; rc9=0
out9="$(MINDSTONE_AGENT_RUNTIME_DIR="${FIX}/unbound" "${BASH_BIN}" -c 'source scripts/env.sh; echo LOADED' 2>&-)" || rc9=$?
if [[ "${rc9}" == "1" && -z "${out9}" ]]; then pass S9 "stderr closed: a stop still stops, exit 1, nothing on stdout"; else fail S9 "stderr closed: a stop exit ${rc9}, or something on stdout"; fi

# S6: a fuzz of broken files. Lines are drawn from fragments that break bash in different ways; each holds N686.
FRAGS=(
  'export FAKE_N686_%d=sk-N686-%d'
  'FAKE_N686_%d=sk-N686-%d'
  'export\xc2\xa0FAKE_N686_%d=sk-N686-%d'
  '\xef\xbb\xbfexport FAKE_N686_%d=sk-N686-%d'
  'export FAKE_N686_%d= sk-N686-%d'
  'export FAKE_N686_%d="$UNSET_N686_%d"'
  'export FAKE_N686_%d="sk-N686-%d'
  "export FAKE_N686_%d='sk-N686-%d"
  'declare FAKE_N686_%d=sk-N686-%d'
  'declare'
  'set'
  'export -p'
  'set -x'
  'echo sk-N686-%d-%d'
  'echo sk-N686-%d-%d >&2'
  'not_a_cmd_N686_%d sk-N686-%d'
  'export FAKE_N686_%d=$(printf sk-N686-%d)'
  'export FAKE_N686_%d=`printf sk-N686-%d`'
  'if [ -n "sk-N686-%d-%d" ]; then'
  'cat <<EOF'
  'sk-N686-%d-%d'
  'export FAKE_N686_%d=sk-N686-%d\r'
  'export FAKE_N686_%d=sk-N686-%d # sk-N686-c'
  ')'
  'export FAKE_N686_%d=(sk-N686-%d)'
  'local FAKE_N686_%d=sk-N686-%d'
  'readonly FAKE_N686_%d=sk-N686-%d'
  'unset UNSET_N686_%d; : "${UNSET_N686_%d:?sk-N686}"'
)
# Every line scripts/env.sh may print in the fuzz, exactly; anything else (bash's own errors from env.sh's lines start
# "scripts/env.sh: " too, since the smoke sources it by that path) counts as other output.
{
  printf '%s\n' "$(m_stopped)" "$(m_stopped_nochecker)" "${M_EARLY}" "${M_UNREADABLE}"
  for n in $(seq 1 10); do
    m_stopped_unchecked "${n}"; printf '\n'
    printf "scripts/env.sh: env.local line %s has a character bash doesn't treat as a space (a byte order mark, a no-break space, a form feed or a carriage return). Replace it with a plain space. Nothing from env.local was loaded.\n" "${n}"
    printf 'scripts/env.sh: env.local line %s opens a quote that is never closed. Nothing from env.local was loaded.\n' "${n}"
  done
} >"${TEMP}/messages.txt"
RANDOM=686
fuzz_runs="${ENV_SH_SMOKE_FUZZ:-150}"
fuzz_leaks=0
fuzz_other=0
fuzz_cont=0
for i in $(seq 1 "${fuzz_runs}"); do
  dir="${FIX}/fuzz${i}"
  mkdir -p "${dir}"
  : >"${dir}/env.local"
  n=$((RANDOM % 5 + 1))
  for _ in $(seq 1 "${n}"); do
    frag="${FRAGS[$((RANDOM % ${#FRAGS[@]}))]}"
    # shellcheck disable=SC2059
    printf "${frag}\n" "${RANDOM}" "${RANDOM}" >>"${dir}/env.local"
  done
  out=""; rc=0
  out="$(MINDSTONE_AGENT_RUNTIME_DIR="${dir}" "${BASH_BIN}" -c 'source scripts/env.sh; echo CONT' 2>&1 </dev/null)" || rc=$?
  if grep -q N686 <<<"${out}"; then fuzz_leaks=$((fuzz_leaks + 1)); [[ "${fuzz_leaks}" -le 3 ]] && cp "${dir}/env.local" "${TEMP}/fuzz-leak-${i}.env.local"; fi
  if [[ "$(grep -v -x -F -f "${TEMP}/messages.txt" <<<"${out}" | grep -v -x 'CONT' | grep -c . || true)" != "0" ]]; then fuzz_other=$((fuzz_other + 1)); [[ "${fuzz_other}" -le 3 ]] && cp "${dir}/env.local" "${FUZZ_KEEP:-${TEMP}}/fuzz-other-${i}.env.local"; fi
  if [[ "${out}" == *CONT* ]]; then fuzz_cont=$((fuzz_cont + 1)); fi
done
if [[ "${fuzz_leaks}" == "0" ]]; then pass S6 "fuzz: ${fuzz_runs} broken files, no text from any reached the output (${fuzz_cont} loaded, $((fuzz_runs - fuzz_cont)) stopped)"; else fail S6 "fuzz: ${fuzz_leaks} of ${fuzz_runs} files leaked text"; fi
if [[ "${fuzz_other}" == "0" ]]; then pass S6 "fuzz: no output but scripts/env.sh's own lines"; else fail S6 "fuzz: ${fuzz_other} of ${fuzz_runs} runs printed something else"; fi
if [[ "$((fuzz_runs - fuzz_cont))" -gt 0 && "${fuzz_cont}" -gt 0 ]]; then pass S6 "fuzz: both outcomes happened (the fuzz reached both paths)"; else fail S6 "fuzz: only one outcome happened, so one path went untested"; fi

echo
echo "PASS ${PASS}, FAIL ${FAIL}"
if [[ "${FAIL}" -ne 0 ]]; then
  echo "scripts/env.sh env.local smoke failed: ${FAIL} check(s)"
  exit 1
fi
echo "scripts/env.sh env.local smoke passed"
