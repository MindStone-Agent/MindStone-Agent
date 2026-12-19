#!/usr/bin/env bash
# Shared environment for MindStone-Agent native/dev commands.
# Source this file from wrapper scripts; do not run bare `pi` for this project.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MINDSTONE_AGENT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
export MINDSTONE_AGENT_RUNTIME_DIR="${MINDSTONE_AGENT_RUNTIME_DIR:-${MINDSTONE_AGENT_ROOT}/.runtime}"

# Hard isolation from the user's normal ~/.pi/agent install.
export PI_CODING_AGENT_DIR="${PI_CODING_AGENT_DIR:-${MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent}"
export PI_CODING_AGENT_SESSION_DIR="${PI_CODING_AGENT_SESSION_DIR:-${MINDSTONE_AGENT_RUNTIME_DIR}/pi-sessions}"
export PI_PACKAGE_DIR="${PI_PACKAGE_DIR:-${MINDSTONE_AGENT_ROOT}/vendor/pi/packages/coding-agent}"

# Keep Pi startup deterministic unless explicitly overridden.
export PI_SKIP_VERSION_CHECK="${PI_SKIP_VERSION_CHECK:-1}"
export PI_OFFLINE="${PI_OFFLINE:-1}"

# MindStone-Agent-owned runtime state.
export MINDSTONE_AGENT_DATA_DIR="${MINDSTONE_AGENT_DATA_DIR:-${MINDSTONE_AGENT_RUNTIME_DIR}/mindstone}"
export MINDSTONE_AGENT_TOKEN_DIR="${MINDSTONE_AGENT_TOKEN_DIR:-${MINDSTONE_AGENT_DATA_DIR}/tokens}"
export MINDSTONE_AGENT_VECTOR_DIR="${MINDSTONE_AGENT_VECTOR_DIR:-${MINDSTONE_AGENT_DATA_DIR}/vectors}"
export MINDSTONE_AGENT_TRANSCRIPT_DIR="${MINDSTONE_AGENT_TRANSCRIPT_DIR:-${MINDSTONE_AGENT_DATA_DIR}/transcripts}"
export MINDSTONE_AGENT_MEMORY_DIR="${MINDSTONE_AGENT_MEMORY_DIR:-${MINDSTONE_AGENT_DATA_DIR}/memory}"
export MINDSTONE_AGENT_JOURNAL_DIR="${MINDSTONE_AGENT_JOURNAL_DIR:-${MINDSTONE_AGENT_DATA_DIR}/journals}"
export MINDSTONE_AGENT_LOG_PATH="${MINDSTONE_AGENT_LOG_PATH:-${MINDSTONE_AGENT_DATA_DIR}/LOG.md}"
export MINDSTONE_AGENT_MEMORY_INDEX_PATH="${MINDSTONE_AGENT_MEMORY_INDEX_PATH:-${MINDSTONE_AGENT_MEMORY_DIR}/MEMORY.md}"
export MINDSTONE_AGENT_GATEWAY_HOST="${MINDSTONE_AGENT_GATEWAY_HOST:-127.0.0.1}"
export MINDSTONE_AGENT_GATEWAY_PORT="${MINDSTONE_AGENT_GATEWAY_PORT:-19789}"

mkdir -p \
  "${PI_CODING_AGENT_DIR}" \
  "${PI_CODING_AGENT_SESSION_DIR}" \
  "${MINDSTONE_AGENT_TOKEN_DIR}" \
  "${MINDSTONE_AGENT_VECTOR_DIR}" \
  "${MINDSTONE_AGENT_TRANSCRIPT_DIR}" \
  "${MINDSTONE_AGENT_MEMORY_DIR}" \
  "${MINDSTONE_AGENT_JOURNAL_DIR}" \
  "$(dirname "${MINDSTONE_AGENT_LOG_PATH}")" \
  "$(dirname "${MINDSTONE_AGENT_MEMORY_INDEX_PATH}")"

# Avoid accidentally reusing host/account provider credentials. Put project-local
# credentials in .runtime/env.local, or set MSA_ALLOW_HOST_PROVIDER_ENV=1.
if [[ "${MSA_ALLOW_HOST_PROVIDER_ENV:-0}" != "1" ]]; then
  unset ANTHROPIC_API_KEY || true
  unset ANTHROPIC_OAUTH_TOKEN || true
  unset ANTHROPIC_AUTH_TOKEN || true
  unset HF_TOKEN || true
  unset OPENAI_API_KEY || true
  unset AZURE_OPENAI_API_KEY || true
  unset AZURE_OPENAI_BASE_URL || true
  unset GEMINI_API_KEY || true
  unset GOOGLE_API_KEY || true
  unset OPENROUTER_API_KEY || true
  unset GROQ_API_KEY || true
  unset XAI_API_KEY || true
  unset TOGETHER_API_KEY || true
  unset FIREWORKS_API_KEY || true
  unset MISTRAL_API_KEY || true
  unset CEREBRAS_API_KEY || true
  unset DEEPSEEK_API_KEY || true
  unset NVIDIA_API_KEY || true
  unset AWS_PROFILE || true
  unset AWS_ACCESS_KEY_ID || true
  unset AWS_SECRET_ACCESS_KEY || true
  unset AWS_BEARER_TOKEN_BEDROCK || true
  unset AWS_SESSION_TOKEN || true
fi

# env.local holds keys, so nothing bash says while it reads the file may reach the terminal or a log (#686): bash's
# error for a broken line quotes that line, value included, and a bare `declare`, `set` or `export -p` line prints
# every variable. The file is checked first by the same reading `mindstone doctor` uses, which gives back fixed words
# and a line number only, then sourced with stdout and stderr both sent to /dev/null. If bash stops, the EXIT trap
# says so in one fixed line, never with bash's text. What this changes in the shell that sources env.sh (its EXIT
# trap, set -x and -v, an `exit` function, its background jobs and open file descriptors) is put back afterwards.
_msa_env_local_say() {
  printf 'scripts/env.sh: %s\n' "$1" >&2
}
# During the source, stderr is /dev/null, so the trap writes to a copy of stderr made just before the source, on a
# file descriptor the caller doesn't hold open, and closed straight after. With stderr closed there is no copy, and
# nothing is said.
_msa_env_local_say_saved() {
  [[ -n "${_msa_env_local_fd}" ]] || return 0
  printf 'scripts/env.sh: %s\n' "$1" >&"${_msa_env_local_fd}" 2>/dev/null || true
}
_msa_env_local_close_saved() {
  [[ -z "${_msa_env_local_fd}" ]] || eval "exec ${_msa_env_local_fd}>&-"
  [[ -z "${_msa_env_local_out_fd}" ]] || eval "exec ${_msa_env_local_out_fd}>&-"
  _msa_env_local_fd=""
  _msa_env_local_out_fd=""
}
# Disowns each job env.local started in the background (not the caller's own): the job keeps running, but bash no
# longer reports how it ended, a report that quotes the job's command line. The PIDs are read one per line, so an IFS
# the file set can't merge them.
# Its names carry the env.sh prefix, and it assigns no IFS, so a name the file made readonly can't stop it. It runs
# inside a hidden redirect straight after the source: bash 3.2 can print a held job report at the next command.
_msa_env_local_disown_new() {
  local _msa_env_local_j _msa_env_local_pids
  _msa_env_local_pids="$(jobs -p 2>/dev/null)" || _msa_env_local_pids=""
  # Split on newlines by hand: `read` would trim a PID by the file's IFS (IFS=5 turns 12345 into 1234).
  while [[ -n "${_msa_env_local_pids}" ]]; do
    _msa_env_local_j="${_msa_env_local_pids%%$'\n'*}"
    if [[ "${_msa_env_local_pids}" == *$'\n'* ]]; then _msa_env_local_pids="${_msa_env_local_pids#*$'\n'}"; else _msa_env_local_pids=""; fi
    [[ -n "${_msa_env_local_j}" ]] || continue
    case "${_msa_env_local_caller_jobs}" in
      *" ${_msa_env_local_j} "*) ;;
      *) disown "${_msa_env_local_j}" 2>/dev/null || true ;;
    esac
  done
}
# Puts stdout and stderr back from their saved copies, after the source and before the caller's own EXIT trap. A copy
# the file closed can't be used: that stream then stays hidden, and the start goes on.
_msa_env_local_restore_streams() {
  if [[ -n "${_msa_env_local_out_fd}" ]] && { true >&"${_msa_env_local_out_fd}"; } 2>/dev/null; then
    eval "exec 1>&${_msa_env_local_out_fd}"
  fi
  if [[ -n "${_msa_env_local_fd}" ]] && { true >&"${_msa_env_local_fd}"; } 2>/dev/null; then
    eval "exec 2>&${_msa_env_local_fd}"
  fi
}

# The checker's verdict ("spaces N", "unclosed N", "unchecked N", "ok", ...), or nothing when it can't run (the
# packages aren't built yet, or there's no node). Anything not in that shape counts as nothing. NODE_OPTIONS is
# cleared for it, so a debugger or preload flag meant for the gateway can't hold the start or print.
_msa_env_local_verdict() {
  local checker="${MINDSTONE_AGENT_ROOT}/packages/mindstone-core/dist/doctor/env-local.js"
  local verdict=""
  if [[ -f "${checker}" ]] && command -v node >/dev/null 2>&1; then
    verdict="$(NODE_OPTIONS= node --input-type=module -e 'const { pathToFileURL } = await import("node:url"); const m = await import(pathToFileURL(process.argv[1]).href); process.stdout.write(m.envLocalShellVerdict(process.argv[2]));' "${checker}" "${MINDSTONE_AGENT_RUNTIME_DIR}" 2>/dev/null </dev/null)" || verdict=""
  fi
  if [[ "${verdict}" =~ ^(ok|absent|unreadable|tooLarge|(spaces|unclosed|unchecked)\ [1-9][0-9]{0,6})$ ]]; then
    printf '%s' "${verdict}"
  fi
}

# Runs when bash stops while it sources env.local. An `exit N` in env.local ends the start as it always did, with its
# own status and nothing printed. Bash 3.2 hands this trap a status of 0 for an unset variable, so the `exit` the file
# meant is told apart by the function below rather than by the status. An `exit` whose argument isn't a number bash
# takes gets a fixed line instead of bash's message, which would quote the argument. The caller's own EXIT trap still
# runs, after that line, as the start ends.
_msa_env_local_stopped() {
  local _msa_env_local_st="$1" _msa_env_local_cmd=""
  # The shell is ending: nothing here may end it early.
  set +e
  trap - EXIT
  # The caller's own EXIT trap would not run now (bash runs the EXIT trap once), so its command is run here, last.
  # `trap -p` gives it as `trap -- 'COMMAND' EXIT`; a stand-in `trap` takes the command from that.
  if [[ -n "${_msa_env_local_caller_trap}" ]]; then
    trap() { _msa_env_local_cmd="${@: -2:1}"; }
    eval "${_msa_env_local_caller_trap}"
    unset -f trap
  fi
  if [[ "${_msa_env_local_exit_status}" =~ ^[-+]?[0-9]{1,9}$ ]]; then
    _msa_env_local_restore_streams
    _msa_env_local_close_saved
    _msa_env_local_run_caller_trap "${_msa_env_local_cmd}" "${_msa_env_local_exit_status}"
    builtin exit "${_msa_env_local_exit_status}"
  fi
  if ! [[ "${_msa_env_local_st}" =~ ^[0-9]+$ ]] || [[ "${_msa_env_local_st}" -eq 0 ]]; then _msa_env_local_st=1; fi
  if [[ "${_msa_env_local_exit_status}" == "bad" ]]; then
    _msa_env_local_say_saved "env.local ran exit with something other than a number. Bash's message is hidden because it would quote it."
  else
    case "${_msa_env_local_verdict_now}" in
      unchecked\ *)
        _msa_env_local_say_saved "bash stopped loading env.local. Its message is hidden because it can print values. Run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set; the doctor doesn't read the shell syntax from line ${_msa_env_local_verdict_now#unchecked } on, so check those lines by hand too." ;;
      "")
        _msa_env_local_say_saved "bash stopped loading env.local. Its message is hidden because it can print values. Build MindStone-Agent and run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set." ;;
      *)
        _msa_env_local_say_saved "bash stopped loading env.local. Its message is hidden because it can print values. Run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set." ;;
    esac
  fi
  _msa_env_local_restore_streams
  _msa_env_local_close_saved
  _msa_env_local_run_caller_trap "${_msa_env_local_cmd}" "${_msa_env_local_st}"
  builtin exit "${_msa_env_local_st}"
}
# The caller's EXIT trap command, with $? set to the status the start ends with, as bash would give it.
_msa_env_local_run_caller_trap() {
  [[ -n "$1" ]] || return 0
  ( builtin exit "$2" ) 2>/dev/null
  eval "$1"
}

if [[ -f "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then
  # Whether stderr is open, asked before anything here opens a file: a closed fd 2 is the first one a new file or pipe
  # would get. `{ :; } 3>&2` fails when it is closed (a temporary redirect, so it can't end the shell the way a failed
  # exec would).
  _msa_env_local_stderr_open=0
  if { :; } 3>&2; then _msa_env_local_stderr_open=1; fi
  _msa_env_local_verdict_now="$(_msa_env_local_verdict)"
  # The checker reads only plain assignments, comments and blank lines up to the first line it doesn't read, so a line
  # it names here is one bash reaches unless an earlier assignment stops it first (an unset variable, a readonly name).
  case "${_msa_env_local_verdict_now}" in
    spaces\ *)
      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces } has a character bash doesn't treat as a space (a byte order mark, a no-break space, a form feed or a carriage return). Replace it with a plain space. Nothing from env.local was loaded."
      exit 127 ;;
    unclosed\ *)
      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#unclosed } opens a quote that is never closed. Nothing from env.local was loaded."
      exit 2 ;;
  esac
  if [[ ! -r "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then
    _msa_env_local_say "env.local can't be read by this user; check its owner and mode. Nothing from env.local was loaded."
    exit 1
  fi
  # The caller's state the source and its cleanup touch, to put back afterwards.
  _msa_env_local_caller_trap="$(trap -p EXIT)"
  _msa_env_local_caller_flags="$-"
  _msa_env_local_caller_exit="$(declare -f exit 2>/dev/null || true)"
  _msa_env_local_caller_jobs=" $(jobs -p 2>/dev/null | tr '\n' ' ') "
  # A free descriptor for the saved stderr, one the caller doesn't hold open, from 59 down to 50: high enough that a
  # file using fd 9 for a lock, or a caller holding 3 to 9, doesn't meet it. With stderr closed there is nothing to
  # copy, and nothing is said.
  # Stdout is saved the same way, on the next free one, for the caller's own EXIT trap.
  _msa_env_local_fd=""
  _msa_env_local_out_fd=""
  for _msa_env_local_try in 59 58 57 56 55 54 53 52 51 50; do
    if ! { true >&"${_msa_env_local_try}"; } 2>/dev/null; then
      if [[ -z "${_msa_env_local_fd}" ]]; then
        [[ "${_msa_env_local_stderr_open}" == "1" ]] || break
        eval "exec ${_msa_env_local_try}>&2"
        _msa_env_local_fd="${_msa_env_local_try}"
      elif { :; } 3>&1; then
        eval "exec ${_msa_env_local_try}>&1"
        _msa_env_local_out_fd="${_msa_env_local_try}"
        break
      else
        break
      fi
    fi
  done
  _msa_env_local_exit_status=""
  exit() {
    local _msa_env_local_rc=$?
    if [[ $# -eq 0 ]]; then _msa_env_local_exit_status="${_msa_env_local_rc}"; builtin exit "${_msa_env_local_rc}"; fi
    if [[ $# -eq 1 && "$1" =~ ^[-+]?[0-9]{1,9}$ ]]; then _msa_env_local_exit_status="$1"; builtin exit "$1"; fi
    _msa_env_local_exit_status="bad"
    builtin exit 1
  }
  # The trap's first step hides its own trace, so an env.local `set -x` can't trace the trap either.
  trap '{ _msa_env_local_status=$?; set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1; _msa_env_local_stopped "${_msa_env_local_status}"' EXIT
  # Stdout and stderr are hidden for the whole source, not only for the source command: when bash stops, bash 3.2
  # undoes a command's own redirects before the EXIT trap runs, and can print a held job report (which quotes the job's
  # command line) in between. Each is hidden this way only when its saved copy exists to put it back from.
  [[ -z "${_msa_env_local_out_fd}" ]] || exec 1>/dev/null
  [[ -z "${_msa_env_local_fd}" ]] || exec 2>/dev/null
  # shellcheck disable=SC1091
  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null
  { set +xv; _msa_env_local_disown_new; } >/dev/null 2>&1
  _msa_env_local_restore_streams
  trap - EXIT
  [[ -z "${_msa_env_local_caller_trap}" ]] || eval "${_msa_env_local_caller_trap}"
  unset -f exit
  [[ -z "${_msa_env_local_caller_exit}" ]] || eval "${_msa_env_local_caller_exit}"
  _msa_env_local_close_saved
  _msa_env_local_restore_flags="${_msa_env_local_caller_flags}"
  unset -v _msa_env_local_exit_status _msa_env_local_verdict_now _msa_env_local_status _msa_env_local_caller_trap \
    _msa_env_local_caller_flags _msa_env_local_caller_exit _msa_env_local_caller_jobs _msa_env_local_fd \
    _msa_env_local_out_fd _msa_env_local_try _msa_env_local_stderr_open
  # The caller's own trace settings, last, so the lines above aren't traced for it.
  [[ "${_msa_env_local_restore_flags}" != *v* ]] || set -v
  [[ "${_msa_env_local_restore_flags}" != *x* ]] || set -x
  unset -v _msa_env_local_restore_flags
fi
unset -f _msa_env_local_say _msa_env_local_say_saved _msa_env_local_close_saved _msa_env_local_restore_streams \
  _msa_env_local_verdict _msa_env_local_stopped _msa_env_local_disown_new _msa_env_local_run_caller_trap
