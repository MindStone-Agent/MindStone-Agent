# Anchors-only mode for the scripts/smoke-*-mutation.sh suites (#610). Each suite sources this file.
#
# With MUTATION_ANCHORS_ONLY=1 a suite builds nothing and runs no smoke. It applies each mutant's edits to its scratch
# copy through its own parsing and in its own order, names every anchor that doesn't match by its own rule, prints one
# line starting "MUTATION ANCHORS <suite> (<rule>):", and exits: 0 when every anchor matched, 1 otherwise. A suite with
# no mutant checked fails. Without the variable nothing here changes what a suite does.
#
# npm run check:mutation-anchors (scripts/check-mutation-anchors.sh) runs every suite this way.

anchors_only() { [[ "${MUTATION_ANCHORS_ONLY:-0}" == "1" ]]; }

_MUTATION_ANCHORS_MATCHED=0
_MUTATION_ANCHORS_STALE=0

# A mutant whose anchors all matched.
anchors_ok() { _MUTATION_ANCHORS_MATCHED=$((_MUTATION_ANCHORS_MATCHED + 1)); }

# anchors_stale NAME WHY: a mutant with an anchor that didn't match (or a file that isn't there).
anchors_stale() {
  _MUTATION_ANCHORS_STALE=$((_MUTATION_ANCHORS_STALE + 1))
  echo "STALE ANCHOR: $1: $2"
}

# anchors_need_built SUITE PATH...: a suite whose anchors are in built output. When one is missing, the check can't
# be made: under CI=1 or MUTATION_ANCHORS_REQUIRE_DIST=1 that is a failure, otherwise the suite says it skipped and why.
anchors_need_built() {
  local suite="$1" path
  shift
  for path in "$@"; do
    [[ -e "${path}" ]] && continue
    if [[ "${CI:-}" == "true" || "${CI:-}" == "1" || "${MUTATION_ANCHORS_REQUIRE_DIST:-0}" == "1" ]]; then
      echo "MUTATION ANCHORS ${suite}: FAILED, built output missing (${path}); build first"
      exit 1
    fi
    echo "MUTATION ANCHORS ${suite}: SKIPPED, built output missing (${path}); build first"
    exit 0
  done
}

# For suites that declare mutants as calls (mutate FILE OLD NEW ..., then run_mutant NAME): in anchors-only mode the
# suite points its mutate at anchors_edit and its run_mutant at anchors_mutant. Edits go to a scratch copy, never to
# the working tree; each edit of a mutant sees the edits before it, as the suite's own run does; a stale anchor is
# recorded and the next mutant still runs.
_MUTATION_ANCHORS_SCRATCH=""
_MUTATION_ANCHORS_PENDING=""
_MUTATION_ANCHORS_EDITS=0

# anchors_edit FILE OLD NEW [RULE]: OLD must be in FILE, as the mutant's earlier edits left it, by RULE:
#   once (the default)  exactly once, and that occurrence is replaced;
#   first               at least once, and the first occurrence is replaced;
#   nth:N               at least N times, and the Nth is replaced (each search starts one character after the last
#                       match, as the suites' own mutate does, so matches may overlap).
anchors_edit() {
  local file="$1" old="$2" new="$3" rule="${4:-once}" copy why
  [[ -n "${_MUTATION_ANCHORS_SCRATCH}" ]] || _MUTATION_ANCHORS_SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/mutation-anchors.XXXXXX")"
  _MUTATION_ANCHORS_EDITS=$((_MUTATION_ANCHORS_EDITS + 1))
  copy="${_MUTATION_ANCHORS_SCRATCH}/$(printf '%s' "${file}" | tr '/' '_')"
  if [[ ! -f "${copy}" ]]; then
    if [[ ! -f "${file}" ]]; then
      _MUTATION_ANCHORS_PENDING="${_MUTATION_ANCHORS_PENDING:+${_MUTATION_ANCHORS_PENDING}; }no file ${file}"
      return 0
    fi
    cp "${file}" "${copy}"
  fi
  if ! why="$(ANCHOR_FILE="${copy}" ANCHOR_OLD="${old}" ANCHOR_NEW="${new}" ANCHOR_RULE="${rule}" ANCHOR_NAME="${file}" python3 - <<'PY' 2>&1
import os, sys
path, old, new, rule = os.environ["ANCHOR_FILE"], os.environ["ANCHOR_OLD"], os.environ["ANCHOR_NEW"], os.environ["ANCHOR_RULE"]
text = open(path).read()
count = text.count(old)
first = old.splitlines()[0] if old else ""
if rule.startswith("nth:"):
    nth = int(rule[4:])
    at = -1
    for _ in range(nth):
        at = text.find(old, at + 1)
        if at < 0:
            sys.exit(f"{os.environ['ANCHOR_NAME']}: found {count} times, wanted occurrence {nth}: {first[:100]!r}")
    open(path, "w").write(text[:at] + new + text[at + len(old):])
    sys.exit(0)
if (rule == "first" and count < 1) or (rule == "once" and count != 1) or rule not in ("once", "first"):
    sys.exit(f"{os.environ['ANCHOR_NAME']}: found {count} times ({rule}): {first[:100]!r}")
open(path, "w").write(text.replace(old, new, 1))
PY
  )"; then
    _MUTATION_ANCHORS_PENDING="${_MUTATION_ANCHORS_PENDING:+${_MUTATION_ANCHORS_PENDING}; }${why}"
  fi
  return 0
}

# anchors_mutant NAME: the edits since the last mutant were NAME's. Records it, then starts the next from the tree.
anchors_mutant() {
  if [[ ${_MUTATION_ANCHORS_EDITS} -eq 0 ]]; then
    anchors_stale "$1" "no edit was made for it"
  elif [[ -n "${_MUTATION_ANCHORS_PENDING}" ]]; then
    anchors_stale "$1" "${_MUTATION_ANCHORS_PENDING}"
  else
    anchors_ok
  fi
  _MUTATION_ANCHORS_PENDING=""
  _MUTATION_ANCHORS_EDITS=0
  [[ -z "${_MUTATION_ANCHORS_SCRATCH}" ]] || rm -rf "${_MUTATION_ANCHORS_SCRATCH:?}"/*
  return 0
}

# anchors_finish SUITE RULE: the own-line, then exit.
anchors_finish() {
  local suite="$1" rule="$2"
  if [[ ${_MUTATION_ANCHORS_EDITS} -gt 0 ]]; then anchors_stale "(edits after the last mutant)" "made but never run as a mutant"; fi
  [[ -z "${_MUTATION_ANCHORS_SCRATCH}" ]] || rm -rf "${_MUTATION_ANCHORS_SCRATCH:?}"
  local total=$((_MUTATION_ANCHORS_MATCHED + _MUTATION_ANCHORS_STALE))
  if (( total == 0 )); then
    echo "MUTATION ANCHORS ${suite} (${rule}): FAILED, no mutant was checked"
    exit 1
  fi
  if (( _MUTATION_ANCHORS_STALE > 0 )); then
    echo "MUTATION ANCHORS ${suite} (${rule}): FAILED, ${_MUTATION_ANCHORS_STALE} of ${total} mutants have a stale anchor"
    exit 1
  fi
  echo "MUTATION ANCHORS ${suite} (${rule}): ${total} mutants, all match"
  exit 0
}
