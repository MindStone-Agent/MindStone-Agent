#!/usr/bin/env bash
# Check for scripts/lib/port-listeners.sh (#705): the smokes find a gateway by its port with lsof or ss, and on a host
# with neither they must stop at once, saying which tool is missing and how to add it, never hang or pass.
#   H1  with the host's tool, a test listener's PID is listed; require_port_free fails on its port; stop_port_listeners
#       ends it; a free port lists nothing and passes require_port_free
#   H2  with lsof and ss hidden from the PATH: port_listener_pids returns 2, require_port_free and
#       port_listeners_require exit 1, each naming lsof and iproute2
#   H3  with only BusyBox's lsof (a stand-in that ignores its options and lists open files, one of them with
#       "revision" in its path): it doesn't count as a tool, and the message says why
#   H4  with an lsof that answers with something other than PIDs: port_listener_pids returns 4 and nothing is signaled
#       (the signals are written to a file by a stand-in kill); with one that answers 0 (the process group), the same
#   H5  with an lsof that sees no listener while one holds the port (another user's, to lsof): require_port_free still
#       fails, through its bind test
#   H6  with an lsof that takes 30 s, and PORT_LISTENERS_TIMEOUT=1: port_listener_pids returns 3 within 5 s, and
#       require_port_free fails (a lookup that couldn't finish is never a free port)
#   H6b the same with only an ss that takes 30 s: the ss lookup returns 3 within 5 s, never "free"
#   H6c with an lsof that ignores ALRM and takes 30 s: the watcher's KILL ends it, the lookup returns 3 within 6 s
#       (a KILL, exit 137, is reported like ALRM's 142), never "free"
#   H7  with a real lsof whose -v keeps writing after its revision line, under pipefail as in the smokes: it still
#       counts as lsof (a piped `grep -q` made lsof's SIGPIPE read as "no lsof")
#   H8  under pipefail, with an lsof whose answer is a long run of lines that aren't PIDs (one bad line, then 400000
#       zeros): port_listener_pids returns 4 and nothing is signaled; and a lookup that can't make its temp file says
#       so and returns 3, never an empty answer
#   S0  every smoke that looks up a port (lsof, ss, fuser, netstat, /proc/net/tcp or the helper) is on this check's
#       list, calls port_listeners_require, and runs no lookup tool itself
#   S0b on a copy of the smokes, planted smokes off the list (one runs lsof itself, one runs ss, one only calls
#       require_port_free): S0's comparison fails and names each (#863)
#   S1  each smoke on the list, run with lsof and ss hidden: exits 1 within 5 s (before it builds or starts anything)
#       with the helper's message, and never hangs past CHECK_SMOKE_SECONDS (default 60) or passes
# The tools are hidden by a PATH of links to every other program on it; the stand-ins are small scripts on a scratch
# PATH. Nothing is installed or removed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-port-listeners.XXXXXX")"
cleanup() {
  if [[ -n "${listener_pid:-}" ]]; then kill "${listener_pid}" >/dev/null 2>&1 || true; wait "${listener_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP}"
}
trap cleanup EXIT
SMOKES=(admin-api agent-removed agents-write-api api-error-codes local-provider-keys memory-learning models-json-lock ollama-cloud-vision project-folder-mutation provider-key-sources provider-missing-key sandbox-confinement stored-secret-owner teams-approval-cards teams-files teams-images teams-links teams-progress users-agents-switch)
MESSAGE="neither lsof nor ss is on the PATH"
LOOKUP='lsof|(^|[^[:alnum:]_.-])(ss +-[a-zA-Z]|fuser |netstat )|/proc/net/tcp'
failures=0
fail() { failures=$((failures + 1)); echo "FAIL $1: $2" >&2; }
ok() { echo "ok: $1"; }

# S0: every smoke that looks up a port, by any tool or through the helper, is in SMOKES, so a new one can't be missed.
# The smokes under a root that look up a port, by name, sorted.
port_smokes() { (cd "$1" && grep -l -E "${LOOKUP}|port_listener|stop_port_listeners|require_port_free" scripts/smoke-*.sh | sed -e 's#scripts/smoke-##' -e 's#\.sh$##' | LC_ALL=C sort); }
expected="$(printf '%s\n' "${SMOKES[@]}" | LC_ALL=C sort)"
# S0's comparison, for the tree and for S0b's copy: passes when the smokes under a root that look up a port are SMOKES,
# and otherwise prints what it found and fails.
s0_list() {
  local listed
  listed="$(port_smokes "$1")"
  [[ "${listed}" == "${expected}" ]] && return 0
  echo "found [$(echo ${listed})], checking [$(echo ${expected})]"
  return 1
}
if out="$(s0_list "${PROJECT_ROOT}")"; then ok "S0: the ${#SMOKES[@]} smokes that look up ports are the ones checked"; else fail "S0 list" "the smokes that look up ports aren't the ones this check runs: ${out}"; fi
for smoke in "${SMOKES[@]}"; do
  # A smoke with a mode that runs no smoke (the mutation check's anchors mode) may skip the call in that mode only.
  grep -q -E '^(anchors_only \|\| )?port_listeners_require$' "scripts/smoke-${smoke}.sh" || fail "S0 ${smoke}" "smoke-${smoke}.sh doesn't call port_listeners_require"
  if grep -v '^[[:space:]]*#' "scripts/smoke-${smoke}.sh" | grep -E "${LOOKUP}" >/dev/null; then fail "S0 ${smoke}" "smoke-${smoke}.sh still looks up ports itself"; fi
done
# S0b: a smoke left off the list fails S0's comparison, whether it runs lsof itself or only calls the helper.
mkdir -p "${TEMP}/s0b/scripts"
cp scripts/smoke-*.sh "${TEMP}/s0b/scripts/"
printf '%s\n' '#!/usr/bin/env bash' 'for pid in $(lsof -t -nP -iTCP:19999 -sTCP:LISTEN); do kill "${pid}"; done' > "${TEMP}/s0b/scripts/smoke-planted-own-lookup.sh"
printf '%s\n' '#!/usr/bin/env bash' 'ss -ltnp "sport = :19999"' > "${TEMP}/s0b/scripts/smoke-planted-ss.sh"
printf '%s\n' '#!/usr/bin/env bash' 'source scripts/lib/port-listeners.sh' 'require_port_free 19999' > "${TEMP}/s0b/scripts/smoke-planted-helper-only.sh"
s0b=0
if out="$(s0_list "${TEMP}/s0b")"; then fail "S0b" "S0's comparison passes with three planted smokes that look up a port and aren't on the list"; s0b=1
else
  found="${out#found [}"; found="${found%%]*}"
  for name in planted-own-lookup planted-ss planted-helper-only; do
    [[ " ${found} " == *" ${name} "* ]] || { fail "S0b ${name}" "S0's comparison failed without naming ${name}, which looks up a port: ${out}"; s0b=1; }
  done
fi
if [[ "${s0b}" == 0 ]]; then ok "S0b: a smoke off the list that runs lsof or ss itself, or calls only the helper, fails S0's comparison"; fi

# A PATH with every program but lsof and ss.
HIDDEN="${TEMP}/bin"
mkdir -p "${HIDDEN}"
IFS=: read -r -a dirs <<<"${PATH}"
for dir in "${dirs[@]}"; do
  [[ -d "${dir}" ]] || continue
  for program in "${dir}"/*; do
    name="$(basename "${program}")"
    [[ "${name}" == lsof || "${name}" == ss ]] && continue
    [[ -x "${program}" && ! -d "${program}" && ! -e "${HIDDEN}/${name}" ]] && ln -s "${program}" "${HIDDEN}/${name}"
  done
done
if PATH="${HIDDEN}" command -v lsof >/dev/null 2>&1 || PATH="${HIDDEN}" command -v ss >/dev/null 2>&1; then echo "ERROR: lsof or ss is still on the hidden PATH" >&2; exit 2; fi

# H1
tool="$(bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listener_tool')" || { echo "ERROR: this host has neither lsof nor ss, so H1 can't run" >&2; exit 2; }
PORT="$((${MINDSTONE_SMOKE_PORT_BASE:-19800} + 190))"
node -e 'require("net").createServer().listen(Number(process.argv[1]), "127.0.0.1")' "${PORT}" &
listener_pid=$!
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null && break; sleep 0.1; done
listed_pids="$(bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listener_pids "$1"' _ "${PORT}")"
if [[ "${listed_pids}" != "${listener_pid}" ]]; then fail "H1 listed" "with ${tool}, port ${PORT} lists [${listed_pids}], not the listener ${listener_pid}"
elif out="$(bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; require_port_free "$1"' _ "${PORT}" 2>&1)"; then fail "H1 in use" "require_port_free passed on port ${PORT}, which ${listener_pid} holds"
elif [[ "${out}" != *"port ${PORT} is already in use (pid ${listener_pid})"* ]]; then fail "H1 in use" "require_port_free's message doesn't name the port and pid: ${out}"
else
  bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; stop_port_listeners "$1"' _ "${PORT}"
  for _ in $(seq 1 50); do kill -0 "${listener_pid}" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "${listener_pid}" 2>/dev/null; then fail "H1 stopped" "stop_port_listeners didn't end the listener ${listener_pid}"
  else
    wait "${listener_pid}" 2>/dev/null || true
    unset listener_pid
    free="$(bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listener_pids "$1"' _ "${PORT}")"
    if [[ -n "${free}" ]]; then fail "H1 free" "a free port lists [${free}]"
    elif ! bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; require_port_free "$1"' _ "${PORT}" 2>/dev/null; then fail "H1 free" "require_port_free failed on a free port"
    else ok "H1: with ${tool}, a listener is listed and stopped, and a free port lists nothing"
    fi
  fi
fi

# H2
h2=0
rc=0; out="$(PATH="${HIDDEN}" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listener_pids 1' 2>&1)" || rc=$?
if [[ "${rc}" != 2 || "${out}" != *"${MESSAGE}"* || "${out}" != *"iproute2"* || "${out}" != *"apt-get install lsof"* ]]; then fail "H2 pids" "with no tool, port_listener_pids returned ${rc}: ${out}"; h2=1; fi
for call in "require_port_free 1" "port_listeners_require"; do
  rc=0; out="$(PATH="${HIDDEN}" bash -c "set -euo pipefail; source scripts/lib/port-listeners.sh; ${call}; echo continued" 2>&1)" || rc=$?
  if [[ "${rc}" != 1 || "${out}" == *continued* || "${out}" != *"FAIL setup"* || "${out}" != *"${MESSAGE}"* ]]; then fail "H2 ${call%% *}" "with no tool, ${call} returned ${rc}: ${out}"; h2=1; fi
done
if [[ "${h2}" == 0 ]]; then ok "H2: with neither tool, the helper returns 2 or exits 1 and names lsof and iproute2"; fi

# H3 to H5: stand-in lsof programs on a PATH of their own, with ss hidden.
fake_lsof() {
  local dir="${TEMP}/fake-$1"
  mkdir -p "${dir}"
  cp -R "${HIDDEN}/." "${dir}/" 2>/dev/null || true
  printf '%s\n' '#!/bin/sh' "$2" > "${dir}/lsof"
  chmod +x "${dir}/lsof"
  echo "${dir}"
}
BUSYBOX="$(fake_lsof busybox 'printf "1\t/bin/busybox\t0\t/dev/null\n9\t/usr/local/bin/node\t0\t/dev/null\n12\t/var/lib/app/revision-history.db\n"')"
rc=0; out="$(PATH="${BUSYBOX}" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listeners_require; echo continued' 2>&1)" || rc=$?
if [[ "${rc}" != 1 || "${out}" == *continued* || "${out}" != *"BusyBox"* || "${out}" != *"${MESSAGE}"* ]]; then fail "H3 busybox" "with only BusyBox's lsof, port_listeners_require returned ${rc}: ${out}"; else ok "H3: BusyBox's lsof doesn't count as a tool, and the message says so"; fi
JUNK="$(fake_lsof junk 'case "$1" in -v) echo "lsof version information: revision: 9.99" >&2 ;; *) printf "1\t/bin/busybox\n0\n" ;; esac')"
: > "${TEMP}/signaled"
rc=0; out="$(PATH="${JUNK}" SIGNALED="${TEMP}/signaled" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; kill() { if [[ "$1" == -TERM ]]; then echo "$*" >> "${SIGNALED}"; else builtin kill "$@"; fi; }; r=0; port_listener_pids 1 || r=$?; echo "rc=$r"; stop_port_listeners 1' 2>&1)" || rc=$?
if [[ "${out}" != *"rc=4"* || -s "${TEMP}/signaled" || "${out}" != *"didn't answer with PIDs"* ]]; then fail "H4 junk" "an lsof answering with something other than PIDs gave: ${out}"; else ok "H4: an answer that isn't PIDs returns 4 and nothing is signaled"; fi
ZERO="$(fake_lsof zero 'case "$1" in -v) echo "lsof version information: revision: 9.99" >&2 ;; *) echo 0 ;; esac')"
: > "${TEMP}/signaled"
rc=0; PATH="${ZERO}" SIGNALED="${TEMP}/signaled" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; kill() { if [[ "$1" == -TERM ]]; then echo "$*" >> "${SIGNALED}"; else builtin kill "$@"; fi; }; port_listener_pids 1 >/dev/null || exit $?; stop_port_listeners 1' 2>/dev/null || rc=$?
if [[ "${rc}" != 4 || -s "${TEMP}/signaled" ]]; then fail "H4 zero" "an lsof answering 0 returned ${rc} and signaled: $(sort -u "${TEMP}/signaled" | tr '\n' ' ')"; else ok "H4: an answer of 0 (the process group) returns 4 and nothing is signaled"; fi
BLIND="$(fake_lsof blind 'case "$1" in -v) echo "lsof version information: revision: 9.99" >&2 ;; *) exit 1 ;; esac')"
node -e 'require("net").createServer().listen(Number(process.argv[1]), "127.0.0.1")' "$((PORT + 1))" &
listener_pid=$!
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$((PORT + 1))") 2>/dev/null && break; sleep 0.1; done
rc=0; out="$(PATH="${BLIND}" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; require_port_free "$1"; echo continued' _ "$((PORT + 1))" 2>&1)" || rc=$?
kill "${listener_pid}" >/dev/null 2>&1 || true; wait "${listener_pid}" 2>/dev/null || true; unset listener_pid
if [[ "${rc}" != 1 || "${out}" == *continued* || "${out}" != *"by a process this user can't see"* ]]; then fail "H5 unseen" "with a listener lsof doesn't see, require_port_free returned ${rc}: ${out}"; else ok "H5: a listener the lookup can't see still fails require_port_free (bind test)"; fi

SLOW="$(fake_lsof slow 'case "$1" in -v) echo "lsof version information: revision: 9.99" >&2 ;; *) sleep 30 ;; esac')"
started="$(date +%s)"
rc=0; out="$(PATH="${SLOW}" PORT_LISTENERS_TIMEOUT=1 bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; r=0; port_listener_pids 1 || r=$?; echo "rc=$r"; require_port_free 1; echo continued' 2>&1)" || rc=$?
took=$(( $(date +%s) - started ))
if [[ "${out}" != *"rc=3"* || "${out}" == *continued* || "${rc}" != 1 || "${took}" -gt 5 ]]; then fail "H6 slow" "with a 30 s lsof and a 1 s limit (took ${took} s, exit ${rc}): ${out}"; else ok "H6: a lookup past its time limit returns 3 in ${took} s, and require_port_free fails"; fi

CHATTY="$(fake_lsof chatty 'case "$1" in -v) echo "lsof version information: revision: 9.99"; i=0; while [ $i -lt 20000 ]; do echo "    compile-time option line $i"; i=$((i+1)); done ;; *) exit 1 ;; esac')"
rc=0; out="$(PATH="${CHATTY}" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listener_tool' 2>&1)" || rc=$?
if [[ "${rc}" != 0 || "${out}" != lsof ]]; then fail "H7 chatty" "an lsof whose -v keeps writing didn't count as lsof under pipefail (exit ${rc}): ${out}"; else ok "H7: an lsof whose -v keeps writing still counts as lsof under pipefail"; fi

BIGJUNK="$(fake_lsof bigjunk 'case "$1" in -v) echo "lsof version information: revision: 9.99" >&2 ;; *) echo junk; yes 0 | head -n 400000 ;; esac')"
: > "${TEMP}/signaled"
rc=0; PATH="${BIGJUNK}" SIGNALED="${TEMP}/signaled" bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; kill() { if [[ "$1" == -TERM ]]; then echo "$*" >> "${SIGNALED}"; else builtin kill "$@"; fi; }; port_listener_pids 1 >/dev/null || exit $?; stop_port_listeners 1' 2>/dev/null || rc=$?
if [[ "${rc}" != 4 || -s "${TEMP}/signaled" ]]; then fail "H8 long junk" "under pipefail, a long answer that isn't PIDs returned ${rc} and signaled: $(sort -u "${TEMP}/signaled" | tr '\n' ' ')"; else ok "H8: under pipefail, a long answer that isn't PIDs returns 4 and nothing is signaled"; fi
rc=0; out="$(TMPDIR=/nonexistent-port-listeners bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; port_listener_pids 1' 2>&1)" || rc=$?
if [[ "${rc}" != 3 || "${out}" != *"can't make a temp file"* ]]; then fail "H8 temp file" "with no temp folder, port_listener_pids returned ${rc}: ${out}"; else ok "H8: a lookup that can't make its temp file returns 3 and says so"; fi

# H6b: an ss stand-in on a PATH with no lsof.
SLOWSS="${TEMP}/fake-slowss"
mkdir -p "${SLOWSS}"
cp -R "${HIDDEN}/." "${SLOWSS}/" 2>/dev/null || true
printf '%s\n' '#!/bin/sh' 'sleep 30' > "${SLOWSS}/ss"
chmod +x "${SLOWSS}/ss"
started="$(date +%s)"
rc=0; out="$(PATH="${SLOWSS}" PORT_LISTENERS_TIMEOUT=1 bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; echo "tool=$(port_listener_tool)"; r=0; port_listener_pids 1 || r=$?; echo "rc=$r"; require_port_free 1; echo continued' 2>&1)" || rc=$?
took=$(( $(date +%s) - started ))
if [[ "${out}" != *"tool=ss"* || "${out}" != *"rc=3"* || "${out}" == *continued* || "${rc}" != 1 || "${took}" -gt 5 ]]; then fail "H6b slow ss" "with a 30 s ss and a 1 s limit (took ${took} s, exit ${rc}): ${out}"; else ok "H6b: an ss lookup past its time limit returns 3 in ${took} s, and require_port_free fails"; fi
# H6c: an lsof that ignores ALRM, so only the KILL 2 s later ends it.
STUBBORN="$(fake_lsof stubborn 'case "$1" in -v) echo "lsof version information: revision: 9.99" >&2 ;; *) trap "" ALRM; sleep 30 ;; esac')"
started="$(date +%s)"
rc=0; out="$(PATH="${STUBBORN}" PORT_LISTENERS_TIMEOUT=1 bash -c 'set -euo pipefail; source scripts/lib/port-listeners.sh; r=0; port_listener_pids 1 || r=$?; echo "rc=$r"' 2>&1)" || rc=$?
took=$(( $(date +%s) - started ))
if [[ "${out}" != *"rc=3"* || "${took}" -gt 6 ]]; then fail "H6c ignores ALRM" "with an lsof that ignores ALRM and a 1 s limit (took ${took} s): ${out}"; else ok "H6c: an lsof that ignores ALRM is killed and the lookup returns 3 in ${took} s"; fi

# S1
source scripts/lib/port-listeners.sh
limit="${CHECK_SMOKE_SECONDS:-60}"
for smoke in "${SMOKES[@]}"; do
  started="$(date +%s)"
  rc=0
  PORT_LISTENERS_TIMEOUT="${limit}" port_listeners_timed env PATH="${HIDDEN}" MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}" bash "scripts/smoke-${smoke}.sh" > "${TEMP}/${smoke}.log" 2>&1 || rc=$?
  took=$(( $(date +%s) - started ))
  if [[ "${rc}" == 142 ]]; then fail "S1 ${smoke}" "smoke-${smoke}.sh was still running after ${limit} s with no lsof or ss: it hangs"
  elif [[ "${rc}" == 0 ]]; then fail "S1 ${smoke}" "smoke-${smoke}.sh passed with no lsof or ss"
  elif [[ "${rc}" != 1 ]]; then fail "S1 ${smoke}" "smoke-${smoke}.sh exited ${rc}, not 1: $(tail -3 "${TEMP}/${smoke}.log" | tr '\n' ' ')"
  elif [[ "${took}" -gt 5 ]]; then fail "S1 ${smoke}" "smoke-${smoke}.sh took ${took} s to stop: it did work before checking for a tool"
  elif ! grep -q "FAIL setup: .*${MESSAGE}" "${TEMP}/${smoke}.log"; then fail "S1 ${smoke}" "smoke-${smoke}.sh failed (${rc}), but not with the helper's message: $(tail -3 "${TEMP}/${smoke}.log" | tr '\n' ' ')"
  else ok "S1 ${smoke}: exits ${rc} in ${took} s with the helper's message"
  fi
done

if [[ "${failures}" != 0 ]]; then echo "== port listeners check FAILED: ${failures} check(s) ==" >&2; exit 1; fi
echo "== port listeners check passed =="
