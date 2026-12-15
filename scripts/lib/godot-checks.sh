# Shared by the Godot smokes (#443, #449): the commands the `godot` skill tells the agent to run, and the verdict on
# their output. Sourced, not run. The skill's text and the smokes use these same strings (scripts/smoke-godot-skill.sh
# checks that), so the docs and the tests can't drift.
#
# Godot returns 0 on a parse error, and GUT returns 0 when it ran no tests, so a verdict reads the output, not the
# exit code.

GODOT_CMD_VERSION='godot --version'
GODOT_CMD_IMPORT='godot --headless --path . --import'
GODOT_CMD_QUIT='godot --headless --path . --quit'
GODOT_CMD_CHECK_ONLY='godot --headless --path . --check-only --script res://path/to/script.gd'
GODOT_CMD_GUT='godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors'

# godot_error_lines <log>: prints every line that starts a Godot error, and returns 0 when there are none.
godot_error_lines() {
  local bad
  bad="$(grep -E '^(SCRIPT ERROR|ERROR:)|Parse Error' "$1" || true)"
  if [[ -n "${bad}" ]]; then printf '%s\n' "${bad}"; return 1; fi
  return 0
}

# godot_gut_verdict <log> <minimum tests> <test name>...: 0 when the log shows a real pass, else 1 with the reasons.
# A pass is all of: no error lines; no "class_names have not been imported"; Tests equal to Passing Tests and at least the
# minimum; no failing tests; "All tests passed"; each named test in the output.
godot_gut_verdict() {
  local log="$1" min="$2" n pass name why="" errs
  shift 2
  errs="$(godot_error_lines "${log}" || true)"
  [[ -z "${errs}" ]] || why="${why}error lines: $(printf '%s' "${errs}" | head -2 | tr '\n' ' '); "
  grep -q 'class_names have not been imported' "${log}" && why="${why}GUT says the project needs an import; "
  n="$(sed -n 's/^Tests  *\([0-9][0-9]*\).*$/\1/p' "${log}" | head -1)"
  pass="$(sed -n 's/^Passing Tests  *\([0-9][0-9]*\).*$/\1/p' "${log}" | head -1)"
  if [[ -z "${n}" ]]; then why="${why}no Tests line; "
  else
    [[ "${n}" -ge "${min}" ]] || why="${why}Tests ${n} is under ${min}; "
    [[ "${pass}" == "${n}" ]] || why="${why}Passing Tests '${pass}' is not Tests ${n}; "
  fi
  grep -qE '^(Failing Tests|Risky/Pending|Errors)  *[1-9]' "${log}" && why="${why}failing, risky or error tests are counted; "
  grep -q 'All tests passed' "${log}" || why="${why}no 'All tests passed'; "
  for name in "$@"; do
    grep -qF -- "${name}" "${log}" || why="${why}test ${name} is not in the output; "
  done
  if [[ -n "${why}" ]]; then printf '%s\n' "${why}"; return 1; fi
  return 0
}
