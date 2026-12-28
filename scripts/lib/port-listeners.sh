# The processes listening on a TCP port, for the smokes (#705). Sourced, not run.
#
# Uses lsof when it is installed and `ss` (iproute2) otherwise. A host with neither can't answer "who is listening on
# this port", and a smoke that asks it anyway hangs or passes for want of an answer, so:
#   port_listeners_require         call once at the start of a smoke: with neither tool on the PATH it prints which
#                                  tools are missing and how to add them, and exits 1 (FAIL setup)
#   port_listener_pids PORT        prints the PIDs listening on PORT, one per line (nothing when this user sees none);
#                                  returns 2 with neither tool, 3 when the lookup took longer than
#                                  PORT_LISTENERS_TIMEOUT seconds (default 10; lsof can be slow on a busy machine),
#                                  4 when the tool's answer isn't PIDs; 3 too when it can't make its temp file
#   require_port_free PORT         exits 1 (FAIL setup) when PORT is in use, whoever holds it, or when it can't tell
#   stop_port_listeners PORT [SIG] sends SIG (default TERM) to each listener; for cleanup, so it never exits, but says
#                                  when it couldn't look
# lsof and `ss -p` list only the processes this user may see: a smoke's own gateway always is. require_port_free also
# tries to bind the port, which a listener of any user's blocks.

# lsof counts only when it is the real one: BusyBox's lsof (Alpine) ignores its options and lists every open file.
# Captured, not piped: under a smoke's pipefail, `grep -q` closing the pipe early made lsof's SIGPIPE a failure.
port_listener_lsof_is_real() { local version; version="$(lsof -v 2>&1)" || true; [[ "${version}" == *"revision: "* ]]; }

port_listener_tool() {
  if command -v lsof >/dev/null 2>&1 && port_listener_lsof_is_real; then echo lsof
  elif command -v ss >/dev/null 2>&1; then echo ss
  else return 1
  fi
}

port_listeners_missing_message() {
  local busybox=""
  if command -v lsof >/dev/null 2>&1 && ! port_listener_lsof_is_real; then busybox=" (the lsof at $(command -v lsof) is BusyBox's, which takes no options)"; fi
  echo "can't list the processes listening on a port: neither lsof nor ss is on the PATH${busybox}. Install one: lsof (apt-get install lsof, dnf install lsof, apk add lsof) or ss (apt-get install iproute2, dnf install iproute, apk add iproute2); macOS ships lsof in /usr/sbin. PATH is ${PATH}"
}

port_listeners_require() {
  if ! port_listener_tool >/dev/null; then
    echo "FAIL setup: $(port_listeners_missing_message)" >&2
    exit 1
  fi
}

# Runs "$@" for at most PORT_LISTENERS_TIMEOUT seconds and prints its output: a watcher sends it ALRM at the limit and
# KILL 2 s later (for a program that ignores ALRM); either is returned as 142. The output goes through a file, not a
# pipe, so a child the program leaves behind can't hold a caller's $(...) open past the limit.
port_listeners_timed() {
  local limit="${PORT_LISTENERS_TIMEOUT:-10}" pid watcher rc=0 file
  file="$(mktemp "${TMPDIR:-/tmp}/port-listeners.XXXXXX" 2>/dev/null)" || return 125
  "$@" >"${file}" &
  pid=$!
  ( sleep "${limit}"; kill -ALRM "${pid}" 2>/dev/null; sleep 2; kill -KILL "${pid}" 2>/dev/null ) >/dev/null 2>&1 &
  watcher=$!
  wait "${pid}" || rc=$?
  kill "${watcher}" 2>/dev/null || true
  wait "${watcher}" 2>/dev/null || true
  [[ "${rc}" == 137 ]] && rc=142
  cat "${file}"
  rm -f "${file}"
  return "${rc}"
}

port_listener_pids() {
  local port="$1" tool out rc=0
  tool="$(port_listener_tool)" || { echo "$(port_listeners_missing_message)" >&2; return 2; }
  if [[ "${tool}" == lsof ]]; then
    # lsof exits 1 when nothing matches: that is a free port, not an error.
    out="$(port_listeners_timed lsof -t -nP -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null)" || rc=$?
    if [[ "${rc}" == 142 ]]; then echo "lsof took longer than ${PORT_LISTENERS_TIMEOUT:-10}s to list port ${port}" >&2; return 3; fi
    if [[ "${rc}" == 125 ]]; then echo "can't make a temp file in ${TMPDIR:-/tmp} to list port ${port}" >&2; return 3; fi
  else
    out="$(port_listeners_timed ss -ltnp "sport = :${port}" 2>/dev/null)" || rc=$?
    if [[ "${rc}" == 142 ]]; then echo "ss took longer than ${PORT_LISTENERS_TIMEOUT:-10}s to list port ${port}" >&2; return 3; fi
    if [[ "${rc}" == 125 ]]; then echo "can't make a temp file in ${TMPDIR:-/tmp} to list port ${port}" >&2; return 3; fi
    # A free port has no pid= at all: grep's "no match" is an empty answer, under errexit and pipefail too.
    out="$(printf '%s\n' "${out}" | grep -o 'pid=[0-9]*' | cut -d= -f2)" || true
  fi
  [[ -z "${out}" ]] && return 0
  # Only PIDs are an answer; anything else would be signaled as if it were one (0 is the process group). No `grep -q`:
  # under pipefail, grep closing the pipe early on a long answer made printf's SIGPIPE read as "all PIDs".
  if printf '%s\n' "${out}" | grep -vE '^[1-9][0-9]*$' >/dev/null; then echo "${tool} at $(command -v "${tool}") didn't answer with PIDs for port ${port}; install lsof or iproute2" >&2; return 4; fi
  printf '%s\n' "${out}" | sort -u
}

require_port_free() {
  local port="$1" pids rc=0
  pids="$(port_listener_pids "${port}")" || rc=$?
  if [[ "${rc}" != 0 ]]; then echo "FAIL setup: can't tell whether port ${port} is free (see above)" >&2; exit 1; fi
  if [[ -n "${pids}" ]]; then echo "FAIL setup: port ${port} is already in use (pid $(echo ${pids}))" >&2; exit 1; fi
  # The lookup lists only this user's processes: a bind finds a listener of any user's.
  if ! node -e 'const s = require("net").createServer(); s.once("error", () => process.exit(1)); s.listen(Number(process.argv[1]), "127.0.0.1", () => s.close(() => process.exit(0)))' "${port}"; then
    echo "FAIL setup: port ${port} is already in use, by a process this user can't see" >&2
    exit 1
  fi
}

stop_port_listeners() {
  local port="$1" signal="${2:-TERM}" pids pid rc=0
  pids="$(port_listener_pids "${port}")" || rc=$?
  if [[ "${rc}" != 0 ]]; then echo "cleanup: the listeners on port ${port} weren't stopped (the lookup returned ${rc})" >&2; return 0; fi
  for pid in ${pids}; do kill "-${signal}" "${pid}" >/dev/null 2>&1 || true; done
}
