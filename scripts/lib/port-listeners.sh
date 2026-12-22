# The processes listening on a TCP port, for the smokes (#705). Sourced, not run.
#
# Uses lsof when it is installed and `ss` (iproute2) otherwise. A host with neither can't answer "who is listening on
# this port", and a smoke that asks it anyway hangs or passes for want of an answer, so:
#   port_listeners_require         call once at the start of a smoke: with neither tool on the PATH it prints which
#                                  tools are missing and how to add them, and exits 1 (FAIL setup)
#   port_listener_pids PORT        prints the PIDs listening on PORT, one per line (nothing when the port is free);
#                                  returns 2 with neither tool, 3 when the lookup took longer than
#                                  PORT_LISTENERS_TIMEOUT seconds (default 10; lsof can be slow on a busy machine)
#   require_port_free PORT         exits 1 (FAIL setup) when PORT is in use, or when it can't tell
#   stop_port_listeners PORT [SIG] sends SIG (default TERM) to each listener; for cleanup, so it never exits
# Only processes this user may see are listed: a smoke's own gateway always is.

port_listener_tool() {
  if command -v lsof >/dev/null 2>&1; then echo lsof
  elif command -v ss >/dev/null 2>&1; then echo ss
  else return 1
  fi
}

port_listeners_missing_message() {
  echo "can't list the processes listening on a port: neither lsof nor ss is installed. Install one: lsof (apt-get install lsof, dnf install lsof, apk add lsof) or ss (apt-get install iproute2, dnf install iproute, apk add iproute2); macOS ships lsof"
}

port_listeners_require() {
  if ! port_listener_tool >/dev/null; then
    echo "FAIL setup: $(port_listeners_missing_message)" >&2
    exit 1
  fi
}

# Runs "$@" for at most PORT_LISTENERS_TIMEOUT seconds when perl is there to time it (exit 142 on the limit).
port_listeners_timed() {
  local limit="${PORT_LISTENERS_TIMEOUT:-10}"
  if command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV or exit 127' "${limit}" "$@"; else "$@"; fi
}

port_listener_pids() {
  local port="$1" tool out rc=0
  tool="$(port_listener_tool)" || { echo "$(port_listeners_missing_message)" >&2; return 2; }
  if [[ "${tool}" == lsof ]]; then
    # lsof exits 1 when nothing matches: that is a free port, not an error.
    out="$(port_listeners_timed lsof -t -nP -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null)" || rc=$?
    if [[ "${rc}" == 142 ]]; then echo "lsof took longer than ${PORT_LISTENERS_TIMEOUT:-10}s to list port ${port}" >&2; return 3; fi
  else
    out="$(port_listeners_timed ss -ltnp "sport = :${port}" 2>/dev/null)" || rc=$?
    if [[ "${rc}" == 142 ]]; then echo "ss took longer than ${PORT_LISTENERS_TIMEOUT:-10}s to list port ${port}" >&2; return 3; fi
    out="$(printf '%s\n' "${out}" | grep -o 'pid=[0-9]*' | cut -d= -f2)"
  fi
  [[ -n "${out}" ]] && printf '%s\n' "${out}" | sort -u
  return 0
}

require_port_free() {
  local port="$1" pids rc=0
  pids="$(port_listener_pids "${port}")" || rc=$?
  if [[ "${rc}" != 0 ]]; then echo "FAIL setup: can't tell whether port ${port} is free (see above)" >&2; exit 1; fi
  if [[ -n "${pids}" ]]; then echo "FAIL setup: port ${port} is already in use (pid $(echo ${pids}))" >&2; exit 1; fi
}

stop_port_listeners() {
  local port="$1" signal="${2:-TERM}" pid
  for pid in $(port_listener_pids "${port}" 2>/dev/null); do kill "-${signal}" "${pid}" >/dev/null 2>&1 || true; done
}
