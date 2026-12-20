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
# with to a private file in the runtime folder (where env.local and its keys already are), as NUL-separated raw bytes;
# this shell reads that in, with nothing evaluated, and deletes the file. Nothing in this shell (its file descriptors, traps,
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
  if [[ "${verdict}" =~ ^(ok|absent|unreadable|tooLarge|(spaces|unclosed|unchecked)\ [123456789][0123456789]{0,6})$ ]]; then
    printf '%s' "${verdict}"
  fi
}

# The child: source env.local as this script always did (set -euo pipefail), run with every stream on /dev/null (so
# the file prints nothing, and a trap it sets prints nothing when the child ends), with no BASH_XTRACEFD (so a trace
# the file turns on can't reach a descriptor the caller opened), then write the names it
# ends with as NUL-separated records of raw bytes (kind, name, value), so no quoting and no eval are involved:
#   x NAME VALUE  an exported name          e NAME   exported, with no value
#   v NAME VALUE  a non-exported MINDSTONE_*, MSA_* or PI_* shell variable (the scripts that source env.sh read these)
#   u NAME        a name this shell exported that the file unset
#   n NAME        a name this shell exported that the file un-exported
# The last record is END. The two paths are kept in readonly names and the positional parameters cleared before the
# source, so a `set --` or `shift` in the file can't move the list elsewhere; `>|` writes it even under `set -C`. The
# lists are built with builtins only, so a PATH the file sets can't break them. A name that isn't plain ASCII, and an
# array (exported or not), aren't handed back. The child starts with BASH_ENV empty, so a startup file the caller
# exported can't put back keys this script unset (a non-interactive bash never reads ENV), and its $0 is this shell's
# $0, as it was when the file was sourced here.
_msa_env_local_child='
set -euo pipefail
readonly _msa_f="$1" _msa_d="$2"
set --
unset BASH_XTRACEFD 2>/dev/null || true
_msa_nl=$'\''\n'\''
_msa_plain() {
  case "$1" in ""|[0123456789]*|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]*) return 1 ;; esac
}
_msa_before="${_msa_nl}$(compgen -e)${_msa_nl}"
source "${_msa_f}"
{ set +xv; } >/dev/null 2>&1
unset IFS BASH_XTRACEFD 2>/dev/null || true
_msa_now="${_msa_nl}$(compgen -e)${_msa_nl}"
_msa_arr="${_msa_nl}$(compgen -A arrayvar)${_msa_nl}"
{
  for _msa_n in ${_msa_now}; do
    [[ "${_msa_n}" == _msa_* ]] && continue
    _msa_plain "${_msa_n}" || continue
    [[ "${_msa_arr}" == *"${_msa_nl}${_msa_n}${_msa_nl}"* ]] && continue
    if [[ -n "${!_msa_n+set}" ]]; then printf "x\0%s\0%s\0" "${_msa_n}" "${!_msa_n}"; else printf "e\0%s\0\0" "${_msa_n}"; fi
  done
  for _msa_n in $(compgen -v); do
    case "${_msa_n}" in
      MINDSTONE_*|MSA_*|PI_*)
        _msa_plain "${_msa_n}" || continue
        [[ "${_msa_now}" == *"${_msa_nl}${_msa_n}${_msa_nl}"* ]] && continue
        case "$(declare -p "${_msa_n}" 2>/dev/null)" in "declare -a"*|"declare -A"*) continue ;; esac
        printf "v\0%s\0%s\0" "${_msa_n}" "${!_msa_n-}" ;;
    esac
  done
  for _msa_n in ${_msa_before}; do
    _msa_plain "${_msa_n}" || continue
    [[ "${_msa_now}" == *"${_msa_nl}${_msa_n}${_msa_nl}"* ]] && continue
    if declare -p "${_msa_n}" >/dev/null 2>&1; then printf "n\0%s\0\0" "${_msa_n}"; else printf "u\0%s\0\0" "${_msa_n}"; fi
  done
  printf "END\0\0\0"
} >|"${_msa_d}"
'

# Reads every record the child wrote (from stdin) and checks it, before any is taken in: a known kind, a plain name,
# and END last. A file that ran `exit` (with any status) or an `exec`, or a list cut short, has no END. It runs in the
# C locale: in a multibyte locale bash would take a value's last byte and the NUL after it for one character. It is
# called as a condition (`|| true`), so where the caller made LC_ALL readonly, the failed `local` doesn't end this shell
# and the read keeps the caller's locale; in a multibyte locale that can make a record unreadable, and the load then
# stops with the fixed line.
_msa_env_local_read() {
  local LC_ALL=C
  while IFS= read -r -d '' _msa_env_local_kind; do
    IFS= read -r -d '' _msa_env_local_name || { _msa_env_local_bad=$((_msa_env_local_bad + 1)); break; }
    IFS= read -r -d '' _msa_env_local_value || { _msa_env_local_bad=$((_msa_env_local_bad + 1)); break; }
    if [[ "${_msa_env_local_end}" == "1" ]]; then _msa_env_local_bad=$((_msa_env_local_bad + 1)); continue; fi
    if [[ "${_msa_env_local_kind}" == "END" ]]; then _msa_env_local_end=1; continue; fi
    case "${_msa_env_local_kind}" in x|e|v|u|n) ;; *) _msa_env_local_bad=$((_msa_env_local_bad + 1)); continue ;; esac
    # Explicit letters, no ranges: a range like A-Z doesn't match I or i in a Turkish locale.
    case "${_msa_env_local_name}" in
      ""|[0123456789]*|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]*)
        _msa_env_local_bad=$((_msa_env_local_bad + 1)); continue ;;
    esac
    _msa_env_local_kinds[${#_msa_env_local_kinds[@]}]="${_msa_env_local_kind}"
    _msa_env_local_names[${#_msa_env_local_names[@]}]="${_msa_env_local_name}"
    _msa_env_local_values[${#_msa_env_local_values[@]}]="${_msa_env_local_value}"
  done
}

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
  # mktemp makes the file mode 600, whatever the umask. A runtime folder this user can't write to (env.local only has
  # to be readable) falls back to mktemp's own default folder (TMPDIR or /tmp on Linux, the per-user temporary folder
  # on macOS).
  _msa_env_local_dump="$(mktemp "${MINDSTONE_AGENT_RUNTIME_DIR}/.env.local.load.XXXXXX" 2>/dev/null)" \
    || _msa_env_local_dump="$(mktemp 2>/dev/null)" || _msa_env_local_dump=""
  # Absolute, so a `cd` in the file can't send the list elsewhere.
  [[ -z "${_msa_env_local_dump}" || "${_msa_env_local_dump}" == /* ]] || _msa_env_local_dump="${PWD}/${_msa_env_local_dump}"
  if [[ -z "${_msa_env_local_dump}" ]]; then
    _msa_env_local_say "can't make a private file to load env.local through, in the runtime folder or in the temporary folder; check that one of them is writable. Nothing from env.local was loaded."
    exit 1
  fi
  # From here to the end of the take-in, this shell's own trace is off and stderr is on /dev/null, so the values never
  # pass through a trace, even under `bash -x` with BASH_XTRACEFD. The lines to say are said afterwards.
  _msa_env_local_result=""
  {
    _msa_env_local_traced=0
    [[ "$-" != *x* ]] || { _msa_env_local_traced=1; set +x; }
    # A readonly IFS can't be cleared to read the values back, and would trim them, so nothing is loaded then. The test
    # assigns IFS in a subshell only.
    if ( IFS= ) 2>/dev/null; then
      # The names that are readonly in this shell, from `readonly -p`, one line each (a line that only continues a
      # value adds a name that matches nothing).
      _msa_env_local_ro=" "
      while IFS= read -r _msa_env_local_line; do
        case "${_msa_env_local_line}" in
          "declare -"*" "*|"readonly "*)
            _msa_env_local_line="${_msa_env_local_line#* }"
            [[ "${_msa_env_local_line}" != -* ]] || _msa_env_local_line="${_msa_env_local_line#* }"
            _msa_env_local_ro="${_msa_env_local_ro}${_msa_env_local_line%%=*} " ;;
        esac
      done <<<"$(readonly -p 2>/dev/null)"
    else
      _msa_env_local_result="roifs"
    fi
  } 2>/dev/null
  _msa_env_local_rc=0
  if [[ -z "${_msa_env_local_result}" ]]; then
    # The child starts with BASH_ENV empty, so a startup file the caller exported doesn't run in it. A readonly BASH_ENV
    # can't be emptied (the assignment would end this shell), so the child runs with it then (if it is exported). Each call is in a group
    # with stderr on /dev/null, so a child killed by a signal leaves no report from this shell either.
    _msa_env_local_args=(-c "${_msa_env_local_child}" "${0}" "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" "${_msa_env_local_dump}")
    if [[ "${_msa_env_local_ro}" == *" BASH_ENV "* ]]; then
      { "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null || _msa_env_local_rc=$?; } 2>/dev/null
    else
      { BASH_ENV= "${BASH}" "${_msa_env_local_args[@]}" </dev/null >/dev/null 2>/dev/null || _msa_env_local_rc=$?; } 2>/dev/null
    fi
  fi
  # Reading what the child left, checking it and taking it in. Nothing is evaluated: each value is assigned as it is.
  {
    _msa_env_local_kinds=()
    _msa_env_local_names=()
    _msa_env_local_values=()
    _msa_env_local_bad=0
    _msa_env_local_end=0
    # Read as a condition (`|| true`), so a failure while reading can't end this shell under `set -e` before the file is
    # deleted.
    if [[ "${_msa_env_local_rc}" -eq 0 && -z "${_msa_env_local_result}" && -f "${_msa_env_local_dump}" ]]; then
      _msa_env_local_read <"${_msa_env_local_dump}" || true
    fi
    rm -f "${_msa_env_local_dump}"
    if [[ "${_msa_env_local_rc}" -eq 0 && -z "${_msa_env_local_result}" ]]; then
      if [[ "${_msa_env_local_end}" != "1" ]]; then
        _msa_env_local_result="early"
      elif [[ "${_msa_env_local_bad}" -ne 0 ]]; then
        _msa_env_local_result="bad ${_msa_env_local_bad}"
      else
        # A name that is readonly in this shell is left as it is: assigning to it would end this shell.
        _msa_env_local_i=0
        while [[ "${_msa_env_local_i}" -lt "${#_msa_env_local_names[@]}" ]]; do
          _msa_env_local_kind="${_msa_env_local_kinds[${_msa_env_local_i}]}"
          _msa_env_local_name="${_msa_env_local_names[${_msa_env_local_i}]}"
          _msa_env_local_value="${_msa_env_local_values[${_msa_env_local_i}]}"
          _msa_env_local_i=$((_msa_env_local_i + 1))
          case "${_msa_env_local_name}" in
            SHLVL|_|PWD|OLDPWD|SHELLOPTS|BASHOPTS|BASH|BASH_*|PPID|UID|EUID|IFS|PS1|PS2|PS4|OPTIND|OPTARG|OPTERR|_msa_*) continue ;;
          esac
          [[ "${_msa_env_local_ro}" != *" ${_msa_env_local_name} "* ]] || continue
          case "${_msa_env_local_kind}" in
            x) export "${_msa_env_local_name}=${_msa_env_local_value}" || true ;;
            e) export "${_msa_env_local_name}" || true ;;
            v)
              # Assigned through export, then un-exported: no eval, and no process substitution (which POSIX mode lacks).
              export "${_msa_env_local_name}=${_msa_env_local_value}" || true
              export -n "${_msa_env_local_name}" || true ;;
            u) unset -v "${_msa_env_local_name}" || true ;;
            n) export -n "${_msa_env_local_name}" || true ;;
          esac
        done
      fi
    fi
    [[ "${_msa_env_local_traced}" != "1" ]] || set -x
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
    roifs)
      _msa_env_local_say "this shell's IFS is readonly, so what env.local's load handed back can't be read unchanged. Nothing from env.local was loaded."
      exit 1 ;;
    early)
      _msa_env_local_say "env.local ended its own load early (an exit or exec in the file, or the load was cut short). Nothing from env.local was loaded."
      exit 1 ;;
    bad\ *)
      _msa_env_local_say "${_msa_env_local_result#bad } line(s) of what env.local's load handed back couldn't be read. Nothing from env.local was loaded."
      exit 1 ;;
  esac
  unset -v _msa_env_local_kind _msa_env_local_name _msa_env_local_value _msa_env_local_kinds _msa_env_local_names \
    _msa_env_local_values _msa_env_local_i _msa_env_local_rc _msa_env_local_dump _msa_env_local_verdict_now \
    _msa_env_local_bad _msa_env_local_end _msa_env_local_result _msa_env_local_traced _msa_env_local_ro \
    _msa_env_local_line _msa_env_local_args
fi
unset -v _msa_env_local_child
unset -f _msa_env_local_say _msa_env_local_verdict _msa_env_local_read
