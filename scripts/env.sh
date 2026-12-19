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
# every variable. So the file is checked first by the same reading `mindstone doctor` uses (fixed words and a line
# number only), then sourced in a child bash whose every stream is /dev/null. The child writes the environment it ends
# with to a private file in the runtime folder (where env.local and its keys already are), one name per line in
# `printf %q` form; this shell reads that in and deletes the file. Nothing in this shell (its file descriptors, traps,
# jobs, options or functions) is touched by env.local.
# The line goes to stderr; if stderr is closed, it is dropped without a message about that.
_msa_env_local_say() {
  printf 'scripts/env.sh: %s\n' "$1" >&2 2>/dev/null || true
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

# The child: source env.local as this script always did (set -euo pipefail), with no stream, then write the names it
# ends with. `x` lines are exported names; `v` lines are shell variables named MINDSTONE_*, MSA_* or PI_* that aren't
# exported (the scripts that source env.sh read such names). The last line is END, so a file that ran `exit 0`, or an
# `exec` that succeeded, is told apart from a load that finished.
_msa_env_local_child='
set -euo pipefail
source "$1" </dev/null >/dev/null 2>/dev/null
{ set +xv; } >/dev/null 2>&1
unset IFS 2>/dev/null || true
{
  _msa_x=" "
  for _msa_n in $(compgen -e); do
    [[ "${_msa_n}" == _msa_* ]] && continue
    _msa_x="${_msa_x}${_msa_n} "
    printf "x %s %q\n" "${_msa_n}" "${!_msa_n}"
  done
  for _msa_n in $(compgen -v); do
    case "${_msa_n}" in
      MINDSTONE_*|MSA_*|PI_*) [[ "${_msa_x}" == *" ${_msa_n} "* ]] || printf "v %s %q\n" "${_msa_n}" "${!_msa_n}" ;;
    esac
  done
  printf "END\n"
} >"$2"
'

if [[ -f "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" ]]; then
  _msa_env_local_verdict_now="$(_msa_env_local_verdict)"
  # The checker reads only plain assignments, comments and blank lines up to the first line it doesn't read, so bash
  # reaches a line it names here unless an earlier line stops it first.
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
  _msa_env_local_dump="$(umask 077 && mktemp "${MINDSTONE_AGENT_RUNTIME_DIR}/.env.local.load.XXXXXX" 2>/dev/null)" || _msa_env_local_dump=""
  if [[ -z "${_msa_env_local_dump}" ]]; then
    _msa_env_local_say "can't make a private file in the runtime folder to load env.local through; check that it is writable. Nothing from env.local was loaded."
    exit 1
  fi
  _msa_env_local_rc=0
  "${BASH}" -c "${_msa_env_local_child}" _msa_env_local "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" "${_msa_env_local_dump}" \
    </dev/null >/dev/null 2>/dev/null || _msa_env_local_rc=$?
  # Reading what the child left, checking it and taking it in all run with stderr on /dev/null, so the values never pass
  # through a trace, even for a caller running under `bash -x`. The lines to say are said afterwards.
  _msa_env_local_result=""
  {
    _msa_env_local_lines=""
    [[ ! -f "${_msa_env_local_dump}" ]] || _msa_env_local_lines="$(cat "${_msa_env_local_dump}")" || _msa_env_local_lines=""
    rm -f "${_msa_env_local_dump}"
    if [[ "${_msa_env_local_rc}" -eq 0 ]]; then
      # Every line is checked before any is taken in: each must be `x NAME VALUE` or `v NAME VALUE` with a plain name,
      # and the last must be END. A file that ran `exit` (with any status) or an `exec`, or a load that was cut short,
      # has no END.
      _msa_env_local_bad=0
      _msa_env_local_end=0
      while IFS= read -r _msa_env_local_line; do
        if [[ "${_msa_env_local_end}" == "1" ]]; then _msa_env_local_bad=$((_msa_env_local_bad + 1)); continue; fi
        if [[ "${_msa_env_local_line}" == "END" ]]; then _msa_env_local_end=1; continue; fi
        _msa_env_local_kind="${_msa_env_local_line%% *}"
        _msa_env_local_rest="${_msa_env_local_line#* }"
        _msa_env_local_name="${_msa_env_local_rest%% *}"
        if [[ "${_msa_env_local_kind}" != "x" && "${_msa_env_local_kind}" != "v" ]] \
          || [[ "${_msa_env_local_line}" != *" "*" "* ]] \
          || ! [[ "${_msa_env_local_name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
          _msa_env_local_bad=$((_msa_env_local_bad + 1))
        fi
      done <<<"${_msa_env_local_lines}"
      if [[ "${_msa_env_local_end}" != "1" ]]; then
        _msa_env_local_result="early"
      elif [[ "${_msa_env_local_bad}" -ne 0 ]]; then
        _msa_env_local_result="bad ${_msa_env_local_bad}"
      else
        _msa_env_local_before=" $(compgen -e | tr '\n' ' ') "
        _msa_env_local_after=" "
        while IFS= read -r _msa_env_local_line; do
          [[ "${_msa_env_local_line}" != "END" ]] || continue
          _msa_env_local_kind="${_msa_env_local_line%% *}"
          _msa_env_local_rest="${_msa_env_local_line#* }"
          _msa_env_local_name="${_msa_env_local_rest%% *}"
          _msa_env_local_value="${_msa_env_local_rest#* }"
          case "${_msa_env_local_name}" in
            SHLVL|_|PWD|OLDPWD|SHELLOPTS|BASHOPTS|BASH|BASH_*|PPID|UID|EUID) continue ;;
          esac
          case "${_msa_env_local_kind}" in
            x)
              _msa_env_local_after="${_msa_env_local_after}${_msa_env_local_name} "
              eval "export ${_msa_env_local_name}=${_msa_env_local_value}" || true ;;
            v)
              if [[ "${_msa_env_local_before}" == *" ${_msa_env_local_name} "* ]]; then export -n "${_msa_env_local_name}" || true; fi
              eval "${_msa_env_local_name}=${_msa_env_local_value}" || true ;;
          esac
        done <<<"${_msa_env_local_lines}"
        # A name this shell exported that the child no longer has: env.local unset it.
        for _msa_env_local_name in ${_msa_env_local_before}; do
          case "${_msa_env_local_name}" in
            SHLVL|_|PWD|OLDPWD|SHELLOPTS|BASHOPTS|BASH|BASH_*|PPID|UID|EUID|_msa_*) continue ;;
          esac
          [[ "${_msa_env_local_after}" == *" ${_msa_env_local_name} "* ]] && continue
          [[ "${_msa_env_local_lines}" == *$'\n'"v ${_msa_env_local_name} "* || "${_msa_env_local_lines}" == "v ${_msa_env_local_name} "* ]] && continue
          unset -v "${_msa_env_local_name}" || true
        done
      fi
    fi
  } 2>/dev/null
  if [[ "${_msa_env_local_rc}" -ne 0 ]]; then
    case "${_msa_env_local_verdict_now}" in
      unchecked\ *)
        _msa_env_local_say "bash stopped loading env.local. Its message is hidden because it can print values. Run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set; the doctor doesn't read the shell syntax from line ${_msa_env_local_verdict_now#unchecked } on, so check those lines by hand too." ;;
      "")
        _msa_env_local_say "bash stopped loading env.local. Its message is hidden because it can print values. Build MindStone-Agent and run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set." ;;
      *)
        _msa_env_local_say "bash stopped loading env.local. Its message is hidden because it can print values. Run the bare doctor (node packages/mindstone-cli/bin/mindstone.js doctor), and check that every variable the file uses is set." ;;
    esac
    exit "${_msa_env_local_rc}"
  fi
  case "${_msa_env_local_result}" in
    early)
      _msa_env_local_say "env.local ended its own load early (an exit or exec in the file, or the load was cut short). Nothing from env.local was loaded."
      exit 1 ;;
    bad\ *)
      _msa_env_local_say "${_msa_env_local_result#bad } line(s) of what env.local's load handed back couldn't be read. Nothing from env.local was loaded."
      exit 1 ;;
  esac
  unset -v _msa_env_local_lines _msa_env_local_line _msa_env_local_kind _msa_env_local_rest _msa_env_local_name \
    _msa_env_local_value _msa_env_local_before _msa_env_local_after _msa_env_local_rc _msa_env_local_dump \
    _msa_env_local_verdict_now _msa_env_local_bad _msa_env_local_end _msa_env_local_result
fi
unset -v _msa_env_local_child
unset -f _msa_env_local_say _msa_env_local_verdict
