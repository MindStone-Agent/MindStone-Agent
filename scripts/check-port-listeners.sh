#!/usr/bin/env bash
# Check for scripts/lib/port-listeners.sh (#705): the smokes find a gateway by its port with lsof or ss, and on a host
# with neither they must stop at once, saying which tool is missing and how to add it, never hang or pass.
#   H1  with the host's tool, a test listener's PID is listed; require_port_free fails on its port; stop_port_listeners
#       ends it; a free port lists nothing and passes require_port_free
#   H2  with lsof and ss hidden from the PATH: port_listener_pids returns 2, require_port_free and
#       port_listeners_require exit 1, each naming lsof and iproute2
#   S1  each smoke that uses the helper, run with lsof and ss hidden: exits 1 within CHECK_SMOKE_SECONDS (default 60),
#       with the helper's message, before it builds or starts anything
# The tools are hidden by a PATH of links to every other program on it. Nothing is installed or removed.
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
SMOKES=(admin-api agent-removed agents-write-api local-provider-keys models-json-lock ollama-cloud-vision provider-key-sources stored-secret-owner)
MESSAGE="neither lsof nor ss is installed"
failures=0
fail() { failures=$((failures + 1)); echo "FAIL $1: $2" >&2; }
ok() { echo "ok: $1"; }

# Every smoke that names lsof, ss or the helper is in SMOKES, so a new one can't be missed.
listed="$(grep -l -E 'lsof|port_listener|stop_port_listeners|require_port_free' scripts/smoke-*.sh | sed -e 's#scripts/smoke-##' -e 's#\.sh$##' | LC_ALL=C sort)"
expected="$(printf '%s\n' "${SMOKES[@]}" | LC_ALL=C sort)"
if [[ "${listed}" != "${expected}" ]]; then fail "S0 list" "the smokes that look up ports aren't the ones this check runs: found [$(echo ${listed})], checking [$(echo ${expected})]"; else ok "S0: the ${#SMOKES[@]} smokes that look up ports are the ones checked"; fi
for smoke in "${SMOKES[@]}"; do
  grep -q '^port_listeners_require$' "scripts/smoke-${smoke}.sh" || fail "S0 ${smoke}" "smoke-${smoke}.sh doesn't call port_listeners_require"
  if grep -v '^\s*#' "scripts/smoke-${smoke}.sh" | grep -q 'lsof'; then fail "S0 ${smoke}" "smoke-${smoke}.sh still runs lsof itself"; fi
done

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
tool="$(bash -c 'source scripts/lib/port-listeners.sh; port_listener_tool')" || { echo "ERROR: this host has neither lsof nor ss, so H1 can't run" >&2; exit 2; }
PORT="$((${MINDSTONE_SMOKE_PORT_BASE:-19800} + 190))"
node -e 'require("net").createServer().listen(Number(process.argv[1]), "127.0.0.1")' "${PORT}" &
listener_pid=$!
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null && break; sleep 0.1; done
listed_pids="$(bash -c 'source scripts/lib/port-listeners.sh; port_listener_pids "$1"' _ "${PORT}")"
if [[ "${listed_pids}" != "${listener_pid}" ]]; then fail "H1 listed" "with ${tool}, port ${PORT} lists [${listed_pids}], not the listener ${listener_pid}"
elif out="$(bash -c 'source scripts/lib/port-listeners.sh; require_port_free "$1"' _ "${PORT}" 2>&1)"; then fail "H1 in use" "require_port_free passed on port ${PORT}, which ${listener_pid} holds"
elif [[ "${out}" != *"port ${PORT} is already in use (pid ${listener_pid})"* ]]; then fail "H1 in use" "require_port_free's message doesn't name the port and pid: ${out}"
else
  bash -c 'source scripts/lib/port-listeners.sh; stop_port_listeners "$1"' _ "${PORT}"
  for _ in $(seq 1 50); do kill -0 "${listener_pid}" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "${listener_pid}" 2>/dev/null; then fail "H1 stopped" "stop_port_listeners didn't end the listener ${listener_pid}"
  else
    wait "${listener_pid}" 2>/dev/null || true
    unset listener_pid
    free="$(bash -c 'source scripts/lib/port-listeners.sh; port_listener_pids "$1"' _ "${PORT}")"
    if [[ -n "${free}" ]]; then fail "H1 free" "a free port lists [${free}]"
    elif ! bash -c 'source scripts/lib/port-listeners.sh; require_port_free "$1"' _ "${PORT}" 2>/dev/null; then fail "H1 free" "require_port_free failed on a free port"
    else ok "H1: with ${tool}, a listener is listed and stopped, and a free port lists nothing"
    fi
  fi
fi

# H2
h2=0
rc=0; out="$(PATH="${HIDDEN}" bash -c 'source scripts/lib/port-listeners.sh; port_listener_pids 1' 2>&1)" || rc=$?
if [[ "${rc}" != 2 || "${out}" != *"${MESSAGE}"* || "${out}" != *"iproute2"* || "${out}" != *"apt-get install lsof"* ]]; then fail "H2 pids" "with no tool, port_listener_pids returned ${rc}: ${out}"; h2=1; fi
for call in "require_port_free 1" "port_listeners_require"; do
  rc=0; out="$(PATH="${HIDDEN}" bash -c "source scripts/lib/port-listeners.sh; ${call}; echo continued" 2>&1)" || rc=$?
  if [[ "${rc}" != 1 || "${out}" == *continued* || "${out}" != *"FAIL setup"* || "${out}" != *"${MESSAGE}"* ]]; then fail "H2 ${call%% *}" "with no tool, ${call} returned ${rc}: ${out}"; h2=1; fi
done
if [[ "${h2}" == 0 ]]; then ok "H2: with neither tool, the helper returns 2 or exits 1 and names lsof and iproute2"; fi

# S1
limit="${CHECK_SMOKE_SECONDS:-60}"
for smoke in "${SMOKES[@]}"; do
  started="$(date +%s)"
  rc=0
  PATH="${HIDDEN}" perl -e 'alarm shift; exec @ARGV or exit 127' "${limit}" bash "scripts/smoke-${smoke}.sh" > "${TEMP}/${smoke}.log" 2>&1 || rc=$?
  took=$(( $(date +%s) - started ))
  if [[ "${rc}" == 142 ]]; then fail "S1 ${smoke}" "smoke-${smoke}.sh was still running after ${limit} s with no lsof or ss: it hangs"
  elif [[ "${rc}" == 0 ]]; then fail "S1 ${smoke}" "smoke-${smoke}.sh passed with no lsof or ss"
  elif ! grep -q "FAIL setup: .*${MESSAGE}" "${TEMP}/${smoke}.log"; then fail "S1 ${smoke}" "smoke-${smoke}.sh failed (${rc}), but not with the helper's message: $(tail -3 "${TEMP}/${smoke}.log" | tr '\n' ' ')"
  else ok "S1 ${smoke}: exits ${rc} in ${took} s with the helper's message"
  fi
done

if [[ "${failures}" != 0 ]]; then echo "== port listeners check FAILED: ${failures} check(s) ==" >&2; exit 1; fi
echo "== port listeners check passed =="
