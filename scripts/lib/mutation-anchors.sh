# Anchors-only mode for the scripts/smoke-*-mutation.sh suites (#610). Each suite sources this file.
#
# With MUTATION_ANCHORS_ONLY=1 a suite builds nothing and runs no smoke. It applies each mutant's edits to its scratch
# copy through its own parsing and in its own order, names every anchor that doesn't match by its own rule (each rule
# wants an exact count, so a duplicated anchor doesn't match), prints one line starting "MUTATION ANCHORS <suite>
# (<rule>):", and exits: 0 when every anchor matched, 1 otherwise. That line is printed only here (anchors_finish), so it
# is the proof a suite ran in the mode. A suite with no mutant checked fails. Without the variable nothing here changes
# what a suite does.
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
# recorded and the next mutant still runs. The scratch folder is removed when the suite exits, however it exits.
_MUTATION_ANCHORS_SCRATCH=""
_MUTATION_ANCHORS_PENDING=""
_MUTATION_ANCHORS_EDITS=0

# The scratch folder, made on the first edit and removed on exit ahead of the suite's own EXIT trap, which still runs
# and still sees the exit status. Every suite sets its trap before its first mutant, so nothing replaces this one.
_anchors_scratch() {
  [[ -z "${_MUTATION_ANCHORS_SCRATCH}" ]] || return 0
  _MUTATION_ANCHORS_SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/mutation-anchors.XXXXXX")"
  local current=""
  eval "set -- $(trap -p EXIT)"
  [[ $# -lt 3 ]] || current="$3"
  # set +e, or under set -e the (exit rc) below ends the trap and the suite's own EXIT trap never runs.
  # shellcheck disable=SC2064  # the folder's name is fixed now, on purpose
  trap "_anchors_rc=\$?; rm -rf '${_MUTATION_ANCHORS_SCRATCH}'; set +e; (exit \${_anchors_rc})${current:+; ${current}}" EXIT
}

# anchors_edit FILE OLD NEW [RULE]: OLD must be in FILE, as the mutant's earlier edits left it, by RULE. Occurrences
# are counted without overlap (Python's str.count, as the suites' own mutate does). Every rule wants an exact count,
# so a duplicate of an anchor added anywhere in the file is stale even where the suite's own run would still find one:
#   once (the default)  exactly once, and that occurrence is replaced;
#   first               exactly once, and that (first) occurrence is replaced;
#   nth:N:T             exactly T times, no two overlapping, and the Nth is replaced (each search starts at the end of
#                       the last match). T is the total recorded beside N; nth:N without it is stale.
# A stale anchor is recorded for the mutant. Anything else going wrong (the helper failing on a file it can't read, a
# rule it can't parse) is a crash: the suite stops with a "MUTATION ANCHORS HELPER CRASHED: ..." line and no own-line.
anchors_edit() {
  local file="$1" old="$2" new="$3" rule="${4:-once}" copy why rc=0
  _anchors_scratch
  _MUTATION_ANCHORS_EDITS=$((_MUTATION_ANCHORS_EDITS + 1))
  copy="${_MUTATION_ANCHORS_SCRATCH}/$(printf '%s' "${file}" | tr '/' '_')"
  if [[ ! -f "${copy}" ]]; then
    if [[ ! -f "${file}" ]]; then
      _MUTATION_ANCHORS_PENDING="${_MUTATION_ANCHORS_PENDING:+${_MUTATION_ANCHORS_PENDING}; }no file ${file}"
      return 0
    fi
    cp "${file}" "${copy}"
  fi
  why="$(ANCHOR_FILE="${copy}" ANCHOR_OLD="${old}" ANCHOR_NEW="${new}" ANCHOR_RULE="${rule}" ANCHOR_NAME="${file}" python3 - <<'PY' 2>&1
import os, sys
path, old, new, rule = os.environ["ANCHOR_FILE"], os.environ["ANCHOR_OLD"], os.environ["ANCHOR_NEW"], os.environ["ANCHOR_RULE"]
first = old.splitlines()[0] if old else ""
def stale(why):  # exit 3: a stale anchor; any other failure is a crash
    print(f"{os.environ['ANCHOR_NAME']}: {why}: {first[:100]!r}")
    sys.exit(3)
text = open(path).read()
count = text.count(old)
if not old:
    stale("the text to find is empty")
if rule.startswith("nth:"):
    parts = rule.split(":")
    if len(parts) == 2:
        stale(f"found {count} times, wanted occurrence {int(parts[1])} with no total recorded beside it")
    nth, total = int(parts[1]), int(parts[2])
    if count != total:
        stale(f"found {count} times, wanted exactly {total} (occurrence {nth} of {total})")
    overlapping, at = 0, text.find(old)
    while at >= 0:
        overlapping, at = overlapping + 1, text.find(old, at + 1)
    if overlapping != count:
        stale(f"found {count} times without overlap but {overlapping} with it, so occurrence {nth} is ambiguous")
    if not 1 <= nth <= total:
        stale(f"occurrence {nth} asked of {total}")
    at = -len(old)
    for _ in range(nth):
        at = text.find(old, at + len(old))
    open(path, "w").write(text[:at] + new + text[at + len(old):])
    sys.exit(0)
if rule not in ("once", "first"):
    raise SystemExit(f"unknown rule {rule!r}")
if count != 1:
    stale(f"found {count} times, wanted exactly 1 ({rule})")
open(path, "w").write(text.replace(old, new, 1))
PY
  )" || rc=$?
  if [[ ${rc} -eq 3 ]]; then
    _MUTATION_ANCHORS_PENDING="${_MUTATION_ANCHORS_PENDING:+${_MUTATION_ANCHORS_PENDING}; }${why}"
  elif [[ ${rc} -ne 0 ]]; then
    echo "MUTATION ANCHORS HELPER CRASHED: anchors_edit ${file} (${rule}) exited ${rc}: $(printf '%s' "${why}" | tail -3 | tr '\n' ' ')"
    exit 2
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
  _MUTATION_ANCHORS_SCRATCH=""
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
