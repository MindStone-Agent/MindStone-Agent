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
# says so in one fixed line, never with bash's text.
# Before the source, stderr is still the terminal's. During it, stderr is /dev/null, so the trap writes to fd 9, a copy
# made just before the source and closed straight after it.
_msa_env_local_say() {
  printf 'scripts/env.sh: %s\n' "$1" >&2
}
_msa_env_local_say_saved() {
  printf 'scripts/env.sh: %s\n' "$1" >&9 2>/dev/null || true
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
# meant is told apart by the function below rather than by the status. An `exit` whose argument isn't a number gets a
# fixed line instead of bash's message, which would quote the argument.
_msa_env_local_stopped() {
  local status="$1"
  trap - EXIT
  if [[ "${_msa_env_local_exit_status}" =~ ^-?[0-9]+$ ]]; then
    exec 9>&-
    builtin exit "${_msa_env_local_exit_status}"
  fi
  if ! [[ "${status}" =~ ^[0-9]+$ ]] || [[ "${status}" -eq 0 ]]; then status=1; fi
  if [[ "${_msa_env_local_exit_status}" == "bad" ]]; then
    _msa_env_local_say_saved "env.local ran exit with something other than a number. Bash's message is hidden because it would quote it."
  else
    case "${_msa_env_local_verdict_now}" in
      unchecked\ *)
        _msa_env_local_say_saved "bash stopped loading env.local. Its message is hidden because it can print values. Run mindstone doctor, and check that every variable the file uses is set; the doctor doesn't read the shell syntax from line ${_msa_env_local_verdict_now#unchecked } on, so check those lines by hand too." ;;
      "")
        _msa_env_local_say_saved "bash stopped loading env.local. Its message is hidden because it can print values. Build MindStone-Agent and run mindstone doctor, and check that every variable the file uses is set." ;;
      *)
        _msa_env_local_say_saved "bash stopped loading env.local. Its message is hidden because it can print values. Run mindstone doctor, and check that every variable the file uses is set." ;;
    esac
  fi
  exec 9>&-
  builtin exit "${status}"
}

if [[ -f "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then
  _msa_env_local_verdict_now="$(_msa_env_local_verdict)"
  # The checker reads only plain assignments, comments and blank lines up to the first line it doesn't read, so a line
  # it names here is one bash always reaches and stops on. The start stops with bash's own status for it.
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
  _msa_env_local_exit_status=""
  exit() {
    local status=$?
    if [[ $# -eq 0 ]]; then _msa_env_local_exit_status="${status}"; builtin exit "${status}"; fi
    if [[ $# -eq 1 && "$1" =~ ^-?[0-9]+$ ]]; then _msa_env_local_exit_status="$1"; builtin exit "$1"; fi
    _msa_env_local_exit_status="bad"
    builtin exit 1
  }
  exec 9>&2
  # The trap's first step hides its own trace, so an env.local `set -x` can't trace the trap either.
  trap '{ _msa_env_local_status=$?; set +xv; } >/dev/null 2>&1; _msa_env_local_stopped "${_msa_env_local_status}"' EXIT
  # shellcheck disable=SC1091
  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null
  { set +xv; } >/dev/null 2>&1
  trap - EXIT
  unset -f exit
  exec 9>&-
  # A job env.local started in the background stays running, but bash no longer reports how it ended: that report
  # quotes the job's command line.
  disown -a 2>/dev/null || true
  unset -v _msa_env_local_exit_status _msa_env_local_verdict_now _msa_env_local_status
fi
unset -f _msa_env_local_say _msa_env_local_say_saved _msa_env_local_verdict _msa_env_local_stopped
