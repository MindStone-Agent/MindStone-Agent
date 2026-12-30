#!/usr/bin/env bash
# Mutation check for scripts/smoke-install-project.sh (#483). Each mutant is a copy of install-stack.sh
# or install-stack.ps1 with one guarantee of the project-owner check broken, and the smoke must fail on
# a check of the case that guards it. A mutant that no longer parses, or whose installer run broke
# (bash's own error rather than the installer's refusal), is an error, not a kill; so is a kill by
# another case's check.
#   install-stack.sh mutants: bash -n first, then the whole smoke, run by behaviour.
#   install-stack.ps1 mutants: pwsh isn't assumed. Each must pass a structural parse check (brackets
#   balanced outside strings and comments; PowerShell's parser too when pwsh is installed), and is
#   killed by the smoke's text checks of the ps1 (case h), not by running it.
# Refuses (non-zero) unless the smoke passes whole on the real installers first. MUTANT_FILTER: an
# extended regex on the mutant's full name; one that matches no mutant exits 1, and the harness proves
# that first (MUTATION_SELFTEST=0 skips it).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
# shellcheck source=lib/mutation-anchors.sh
source "${ROOT}/scripts/lib/mutation-anchors.sh"
T="$(cd -P "$(mktemp -d)" && pwd -P)"
trap 'status=$?; rm -rf "${T}"; if [[ "${status}" -eq 0 && "${SMOKE_REACHED_END:-}" != "1" ]]; then echo "Install project mutation check stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT
SMOKE="${ROOT}/scripts/smoke-install-project.sh"
FILTER="${MUTANT_FILTER:-}"

if ! anchors_only && [[ "${MUTATION_SELFTEST:-1}" == 1 ]]; then
  self_rc=0
  self_out="$(MUTATION_SELFTEST=0 MUTANT_FILTER='^no-such-mutant$' bash "${BASH_SOURCE[0]}" </dev/null 2>&1)" || self_rc=$?
  if [[ "${self_rc}" != 1 || "${self_out}" != *"matches no mutant"* ]]; then
    echo "SELFTEST FAILED: a filter that matches nothing exited ${self_rc}; it must exit 1" >&2
    exit 1
  fi
  echo "selftest: a filter that matches no mutant exits 1"
fi

cat >"${T}/mutate.py" <<'PY'
import sys
src, dst, *pairs = sys.argv[1:]
s = open(src).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    n = s.count(old)
    if n != 1:
        sys.exit("mutant text must occur exactly once, found %d: %s" % (n, old))
    s = s.replace(old, new, 1)
open(dst, "w").write(s)
PY
# Brackets balanced outside PowerShell strings, here-strings and comments: a structural parse check for
# when pwsh isn't installed. It catches a mutant that breaks the file's structure, not every syntax error.
cat >"${T}/ps1-balance.py" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
i, n, stack = 0, len(s), []
pairs = {")": "(", "]": "[", "}": "{"}
while i < n:
    c = s[i]
    if s.startswith("<#", i):
        j = s.find("#>", i + 2); i = n if j < 0 else j + 2; continue
    if c == "#":
        j = s.find("\n", i); i = n if j < 0 else j; continue
    if s.startswith('@"\n', i) or s.startswith('@"\r\n', i):
        j = s.find('\n"@', i); i = n if j < 0 else j + 3; continue
    if s.startswith("@'\n", i) or s.startswith("@'\r\n", i):
        j = s.find("\n'@", i); i = n if j < 0 else j + 3; continue
    if c == "'":
        i += 1
        while i < n:
            if s[i] == "'" and i + 1 < n and s[i + 1] == "'": i += 2; continue
            if s[i] == "'": break
            i += 1
        i += 1; continue
    if c == '"':
        i += 1
        while i < n:
            if s[i] == "`": i += 2; continue
            if s[i] == '"' and i + 1 < n and s[i + 1] == '"': i += 2; continue
            if s[i] == '"': break
            i += 1
        i += 1; continue
    if c == "`":
        i += 2; continue
    if c in "([{": stack.append(c)
    elif c in ")]}":
        if not stack or stack[-1] != pairs[c]:
            sys.exit("unbalanced %s at offset %d" % (c, i))
        stack.pop()
    i += 1
if stack:
    sys.exit("unclosed %s" % "".join(stack))
PY
ps1_parses() { # ps1_parses FILE
  python3 -I "${T}/ps1-balance.py" "$1" || return 1
  if command -v pwsh >/dev/null 2>&1; then
    pwsh -NoProfile -Command "\$e = \$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$1', [ref]\$null, [ref]\$e); exit ([int](\$e.Count -gt 0))" </dev/null >/dev/null || return 1
  fi
}

# The real files must pass both parse checks too, or the checks prove nothing.
bash -n install-stack.sh
ps1_parses install-stack.ps1 || { echo "REFUSED: install-stack.ps1 fails the structural parse check unmutated." >&2; exit 1; }
if command -v pwsh >/dev/null 2>&1; then echo "ps1 parse check: brackets, and PowerShell's parser"; else echo "ps1 parse check: brackets only (pwsh is not installed here)"; fi

PASS=count
matched=0; killed=0; total=0
mutant() { # mutant sh|ps1 CASE NAME OLD NEW [OLD NEW ...]
  local kind="$1" tag="$2" name="$3"
  shift 3
  if [[ -n "${FILTER}" ]] && ! grep -qE -- "${FILTER}" <<<"${name}"; then return 0; fi
  if [[ "${PASS}" == anchors ]]; then
    # Anchors-only mode (#610): the mutant's edits, in order, on the file its real run copies from.
    local afile="install-stack.${kind}"
    while (( $# >= 2 )); do anchors_edit "${afile}" "$1" "$2"; shift 2; done
    anchors_mutant "${name}"
    return 0
  fi
  if [[ "${PASS}" == count ]]; then matched=$((matched + 1)); return 0; fi
  total=$((total + 1))
  local src="${ROOT}/install-stack.${kind}" file="${T}/${name}.${kind}" out mrc=0
  python3 -I "${T}/mutate.py" "${src}" "${file}" "$@" || { echo "INVALID: ${name}: the mutant could not be made" >&2; exit 1; }
  cmp -s "${src}" "${file}" && { echo "INVALID: ${name} changes nothing" >&2; exit 1; }
  if [[ "${kind}" == sh ]]; then
    bash -n "${file}" || { echo "INVALID: ${name} does not parse (bash -n)" >&2; exit 1; }
    out="$(INSTALLER="${file}" SMOKE_KEEP_GOING=1 perl -e 'alarm 900; exec @ARGV' bash "${SMOKE}" </dev/null 2>&1)" || mrc=$?
  else
    ps1_parses "${file}" || { echo "INVALID: ${name} fails the structural parse check" >&2; exit 1; }
    out="$(PS1_INSTALLER="${file}" SMOKE_ONLY=ps1 SMOKE_KEEP_GOING=1 perl -e 'alarm 120; exec @ARGV' bash "${SMOKE}" </dev/null 2>&1)" || mrc=$?
  fi
  if grep -q '^CRASH:' <<<"${out}"; then echo "INVALID: ${name}: an installer run broke ($(grep -m1 '^CRASH:' <<<"${out}")), which is no kill" >&2; exit 1; fi
  [[ "${mrc}" != 2 ]] || { echo "INVALID: ${name}: the smoke skipped (exit 2)" >&2; exit 1; }
  [[ "${mrc}" != 0 ]] || { echo "SURVIVED: ${name}" >&2; exit 1; }
  if ! grep -q "^FAIL: (${tag})" <<<"${out}"; then
    echo "WRONG KILL: ${name} (exit ${mrc}) should fail a (${tag}) check; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1
  fi
  echo "killed: ${kind} ${name}  by  $(grep -m1 "^FAIL: (${tag})" <<<"${out}" | cut -c1-120)"
  killed=$((killed + 1))
}

VALIDATE=$'  [[ "${COMPOSE_PROJECT_NAME}" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || fail "MINDSTONE_PROJECT must be lowercase letters, digits, - and _."\n'
CHECK_CALL=$'  # The name compose will use is this folder\'s, or the run stops here (#483).\n  check_project_owner "${COMPOSE_PROJECT_NAME}"\n'
NAME_ONLY=$'  COMPOSE_PROJECT_NAME="$(setting COMPOSE_PROJECT_NAME "" MINDSTONE_PROJECT mindstone-stack)"\n'"${VALIDATE}"
CALL="${NAME_ONLY}${CHECK_CALL}"
LOCALS=$'  local name="$1" here="${INSTALL_DIR}" errfile listed line dir resolved why rc=0\n'
PORTS_DONE=$'  local profiles ollama_url\n'
MAKE_DIR=$'  make_install_dir\n'
UP=$'  dc up -d --remove-orphans\n'
PS_CALL=$'        # The name compose will use is this folder\'s, or the run stops here (#483).\n        Assert-ProjectOwner $S.Project\n'
PS_VALIDATE=$'        if ($S.Project -cnotmatch \'\\A[a-z0-9][a-z0-9_-]*\\z\') { Exit-Install \'MINDSTONE_PROJECT must be lowercase letters, digits, - and _.\' }\n'
PS_PIN=$'        foreach ($gitRef in @($agentGitRef, $consoleGitRef)) {\n'
PS_UP=$'        if ($code -ne 0) { Exit-Install "docker compose up failed (exit code $code). See the output above; then run this again." }\n'

all_mutants() {
  # --- install-stack.sh, by behaviour
  mutant sh b compare-to-dollar0-not-install-dir 'local name="$1" here="${INSTALL_DIR}"' 'local name="$1" here="$(cd "$(dirname "$0")" && pwd -P)"'
  mutant sh b compare-to-current-folder-not-install-dir 'local name="$1" here="${INSTALL_DIR}"' 'local name="$1" here="$(pwd -P)"'
  mutant sh c recorded-folder-not-resolved-physically 'resolved="$(CDPATH='"''"' cd -P -- "${dir}" 2>/dev/null && pwd -P)"' 'resolved="$([[ -d "${dir}" ]] && printf "%s" "${dir}")"'
  mutant sh b folders-split-on-spaces-for-loop $'while IFS= read -r line; do\n    # A line ending (CR) is not part of the folder' $'for line in ${listed}; do\n    # A line ending (CR) is not part of the folder' 'done <<<"${listed}"' 'done'
  mutant sh d deleted-folder-skipped '      fail "A MindStone stack named ${name} is in Docker, installed at ${dir}, a folder that no longer exists' '      continue; : "A MindStone stack named ${name} is in Docker, installed at ${dir}, a folder that no longer exists'
  mutant sh b same-folder-refused 'if [[ "${resolved}" != "${here}" ]]; then' 'if [[ "${resolved}" == "${here}" ]]; then'
  mutant sh a check-runs-after-compose-up "${CALL}" "${NAME_ONLY}" "${UP}" "${UP}"$'  check_project_owner "${COMPOSE_PROJECT_NAME}"\n'
  mutant sh e stopped-containers-not-listed 'docker ps -a --filter "label=com.docker.compose.project=${name}"' 'docker ps --filter "label=com.docker.compose.project=${name}"'
  mutant sh f name-recomputed-from-shell "${CALL}" $'  check_project_owner "${MINDSTONE_PROJECT:-${COMPOSE_PROJECT_NAME:-mindstone-stack}}"\n'"${NAME_ONLY}"
  # The guard removed: the empty label reaches cd, which stays in the current folder.
  mutant sh g empty-folder-label-let-through '[[ -n "${dir}" ]] || fail "A container in Docker' ': || fail "A container in Docker'
  mutant sh g docker-ps-failure-let-through '2>"${errfile}")" || rc=$?' '2>"${errfile}")" || true'
  # (review of #583) where the check runs, which names it covers, and this install's own deleted folder
  mutant sh i check-after-port-choice "${CALL}" "${NAME_ONLY}" "${PORTS_DONE}" "${CHECK_CALL}${PORTS_DONE}"
  mutant sh i check-after-the-questions "${CALL}" "${NAME_ONLY}" "${MAKE_DIR}" "${CHECK_CALL}${MAKE_DIR}"
  mutant sh a2 check-only-for-the-default-name "${LOCALS}" "${LOCALS}"$'  [[ "${name}" == mindstone-stack ]] || return 0\n'
  mutant sh a2 default-folder-skips-check "${LOCALS}" "${LOCALS}"$'  [[ "${INSTALL_DIR}" != "${HOME_PHYSICAL}/.mindstone-stack" ]] || return 0\n'
  mutant sh d2 own-deleted-folder-refused '[[ -e "${dir}" || "${dir}" != "${here}" ]] || continue' ':'
  # (second review of #583) exact path for this install's own deleted folder; spaces kept; a broken label refuses
  mutant sh g own-deleted-folder-through-links '[[ -e "${dir}" || "${dir}" != "${here}" ]] || continue' '[[ -e "${dir}" || "$(resolve_dir "${dir}" 2>/dev/null)" != "${here}" ]] || continue'
  mutant sh g trailing-spaces-trimmed "line=\"\${line%\$'\\r'}\"" 'while [[ "${line}" == *[[:space:]] ]]; do line="${line%?}"; done'
  mutant sh g non-label-line-skipped '[[ "${line}" == dir=* ]] || fail' '[[ "${line}" == dir=* ]] || continue; : fail'
  mutant sh g name-validated-after-check "${CALL}" "${NAME_ONLY%"${VALIDATE}"}${CHECK_CALL}${VALIDATE}"
  # (review of the fix round) a running stack in a folder the installer can't open; the printed --dir quoted
  mutant sh d3 running-stack-offered-removal '      [[ -z "${running}" ]] ||' '      : ||'
  mutant sh d3 running-unknown-taken-as-stopped $'        fail "A MindStone stack named ${name} is in Docker, installed at ${dir}, a folder this installer can\'t open from here, and docker ps' $'        : "A MindStone stack named ${name} is in Docker, installed at ${dir}, a folder this installer can\'t open from here, and docker ps'
  mutant sh d3 moved-while-running-line-dropped $' If that is this install, moved here while it ran, stop its containers and run this again: you\'ll be offered their removal, and its data volumes are used again. Nothing was changed."' ' Nothing was changed."'
  mutant sh d3 stopped-stack-taken-as-running 'running="$(docker ps -q --filter' 'running="$(docker ps -aq --filter'
  mutant sh d moved-install-line-dropped ' If you moved that install here, remove its containers with that command and run this again: its data volumes are used again. Nothing was changed."' ' Nothing was changed."'
  mutant sh a printed-dir-not-quoted '(run this installer with --dir ${qdir})' '(run this installer with --dir \"${dir}\")'
  # --- install-stack.ps1, by its text
  mutant ps1 h ps1-compare-to-script-folder '$here = $S.InstallDir' '$here = $PSScriptRoot'
  mutant ps1 h ps1-compare-to-current-folder '$here = $S.InstallDir' '$here = (Get-Location).ProviderPath'
  mutant ps1 h ps1-recorded-folder-not-resolved '$found = Resolve-PhysicalDir -Path $dir -FollowLast' '$found = @{ Code = 0; Path = $dir }'
  mutant ps1 h ps1-folders-split-on-spaces '-split "\r?\n"' "-split '\\s+'"
  mutant ps1 h ps1-deleted-folder-skipped 'Exit-Install "A MindStone stack named $Name is in Docker, installed at $dir, a folder that no longer exists' 'continue; "A MindStone stack named $Name is in Docker, installed at $dir, a folder that no longer exists'
  mutant ps1 h ps1-same-folder-refused 'if (-not (Test-SamePath $found.Path $here)) {' 'if (Test-SamePath $found.Path $here) {'
  mutant ps1 h ps1-check-runs-after-compose-up "${PS_CALL}" '' "${PS_UP}" "${PS_UP}"$'        Assert-ProjectOwner $S.Project\n'
  mutant ps1 h ps1-stopped-containers-not-listed "@('ps', '-a', '--filter'" "@('ps', '--filter'"
  mutant ps1 h ps1-empty-folder-label-let-through 'if (-not $dir) {' 'if ($false) {'
  mutant ps1 h ps1-docker-ps-failure-let-through 'if ($listed.ExitCode -ne 0) {' 'if ($false) {'
  mutant ps1 h ps1-own-deleted-folder-refused 'if (-not [IO.Directory]::Exists($dir) -and (Test-SamePath $dir $here)) { continue }' 'if (-not [IO.Directory]::Exists($dir) -and (Test-SamePath $dir $here)) { }'
  mutant ps1 h ps1-own-deleted-folder-through-links 'if (-not [IO.Directory]::Exists($dir) -and (Test-SamePath $dir $here)) { continue }' 'if ($found.Code -eq 0 -and -not [IO.Directory]::Exists($found.Path) -and (Test-SamePath $found.Path $here)) { continue }'
  mutant ps1 h ps1-trailing-spaces-trimmed '            if (-not $line) { continue }' '            $line = $line.TrimEnd(); if (-not $line) { continue }'
  mutant ps1 h ps1-non-label-line-skipped $'if (-not $line.StartsWith(\'dir=\', [StringComparison]::Ordinal)) {\n                Exit-Install "A container' $'if (-not $line.StartsWith(\'dir=\', [StringComparison]::Ordinal)) {\n                continue; "A container'
  mutant ps1 h ps1-running-stack-offered-removal 'if (([string]$running.Output).Trim()) {' 'if ($false) {'
  mutant ps1 h ps1-running-unknown-taken-as-stopped 'if ($running.ExitCode -ne 0) {' 'if ($false) {'
  mutant ps1 h ps1-moved-while-running-line-dropped " If that is this install, moved here while it ran, stop its containers and run this again: you'll be offered their removal, and its data volumes are used again. Nothing was changed.\"" " Nothing was changed.\""
  mutant ps1 h ps1-moved-install-line-dropped " If you moved that install here, remove its containers with that command and run this again: its data volumes are used again. Nothing was changed.\"
            }" " Nothing was changed.\"
            }"
  mutant ps1 h ps1-name-validated-after-check "${PS_VALIDATE}${PS_CALL}" "${PS_CALL}" "${PS_PIN}" "${PS_VALIDATE}${PS_PIN}"
}

if anchors_only; then PASS=anchors; all_mutants; SMOKE_REACHED_END=1; anchors_finish install-project "exactly once"; fi
all_mutants
if [[ "${matched}" == 0 ]]; then echo "MUTANT_FILTER '${FILTER}' matches no mutant: nothing would be checked." >&2; exit 1; fi

rc=0
base_out="$(perl -e 'alarm 900; exec @ARGV' bash "${SMOKE}" </dev/null 2>&1)" || rc=$?
if [[ "${rc}" != 0 || "${base_out}" != *"Install project smoke passed."* ]]; then
  printf '%s\n' "${base_out}" | tail -n 5 >&2
  echo "REFUSED: the smoke does not pass whole on the real installers (exit ${rc}), so a killed mutant would prove nothing." >&2
  exit 1
fi
echo "base: the smoke passes whole on the real installers"

PASS=run
all_mutants
[[ "${total}" == "${matched}" && "${killed}" == "${total}" && "${total}" -gt 0 ]] || { echo "COUNT MISMATCH: matched ${matched}, ran ${total}, killed ${killed}" >&2; exit 1; }
SMOKE_REACHED_END=1
echo "Install project mutation check passed: ${killed} of ${total} mutants killed by a check of their own case."
