# The git fsmonitor daemons that hold a file in given folders, for the project folder mutation check (#613). Sourced,
# not run.
#
#   fsmonitor_daemons_holding DIR...   prints the PID of each running `git fsmonitor--daemon` holding a file under any
#                                      DIR, one per line (nothing when none does, or lsof isn't there to tell)
#
# lsof here lists the files one process holds (lsof -p), not who listens on a port; the smokes' port lookups go
# through port-listeners.sh. The answer is captured, not piped into grep -q, so pipefail can't read lsof's SIGPIPE as
# "holds nothing".
fsmonitor_daemons_holding() {
  local pid files dir
  for pid in $(pgrep -f 'git fsmonitor--daemon' 2>/dev/null || true); do
    files="$(lsof -p "${pid}" -Fn 2>/dev/null)" || true
    for dir in "$@"; do
      if [[ "${files}" == "n${dir}/"* || "${files}" == *$'\n'"n${dir}/"* ]]; then echo "${pid}"; break; fi
    done
  done
}
