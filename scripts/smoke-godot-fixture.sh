#!/usr/bin/env bash
# The Godot fixture (#443, #449): scripts/fixtures/godot-fixture. Checks the folder's structure with no Godot and no
# Docker: every script has a unique .uid, no .godot/ or .git or link, the main scene loads the scripts it names
# (Godot's --quit only reports a parse error in a script a scene loads), the vendored GUT matches the recorded
# per-file hashes, the licence and the version record are present, one test, no image or audio.
# Then each rule is broken in a copy and the check named for it must fail (a failure on another check does not count
# as a kill; a run that tried fewer mutants than there are is a failure, never a pass).
# GODOT_SMOKE_GUT_TARBALL=<path to v9.7.1.tar.gz> adds a leg that checks the vendored files against the archive.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FIXTURE="${PROJECT_ROOT}/scripts/fixtures/godot-fixture"
MANIFEST="${PROJECT_ROOT}/scripts/fixtures/godot-gut-9.7.1.sha256"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-godot-fixture.XXXXXX")"
completed=0
cleanup() {
  local rc=$?
  rm -rf "${WORK}"
  # bash 3.2 exits 0 through an EXIT trap after a crash (an unset variable): only a run that reached its end passes.
  if [[ "${completed}" != "1" ]]; then echo "FAIL: the smoke stopped before its end" >&2; exit $(( rc == 0 ? 1 : rc )); fi
  exit "${rc}"
}
trap cleanup EXIT
echo "== Godot fixture smoke test =="

if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum "$1" | cut -d' ' -f1; }; else sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }; fi

# check_fixture <dir>: prints one "FAIL <id> <what>" line per broken rule; nothing when the folder is sound.
check_fixture() {
  local d="$1" f id n
  # C1 and C2: every script has a uid, every uid has a script (outside addons/gut, which the manifest covers)
  while IFS= read -r f; do
    [[ -f "${d}/${f}.uid" ]] || echo "FAIL C1 ${f} has no .uid file"
  done < <(cd "${d}" && find . -path ./addons -prune -o -name '*.gd' -type f -print | sed 's#^\./##' | LC_ALL=C sort)
  while IFS= read -r f; do
    [[ -f "${d}/${f%.uid}" ]] || echo "FAIL C2 ${f} has no script"
  done < <(cd "${d}" && find . -path ./addons -prune -o -name '*.gd.uid' -type f -print | sed 's#^\./##' | LC_ALL=C sort)
  # C3: uids look like uids and are unique (all .uid files, GUT's too)
  local uids dup
  uids="$(cd "${d}" && find . -name '*.uid' -type f -not -path './.godot/*' -print0 | xargs -0 cat | sed '/^$/d')"
  if [[ -n "${uids}" ]]; then
    if printf '%s\n' "${uids}" | grep -vqE '^uid://[a-z0-9]+$'; then echo "FAIL C3 a .uid file is not in the uid://... format"; fi
    dup="$(printf '%s\n' "${uids}" | LC_ALL=C sort | uniq -d | head -1)"
    [[ -z "${dup}" ]] || echo "FAIL C3 uid ${dup} is used twice"
  else
    echo "FAIL C3 no uid files at all"
  fi
  # C4: .godot/ is ignored
  grep -qxF '.godot/' "${d}/.gitignore" 2>/dev/null || echo "FAIL C4 .gitignore does not hold .godot/"
  # C5: no cache folder, no git folder, no link
  [[ ! -e "${d}/.godot" ]] || echo "FAIL C5 .godot exists in the fixture"
  [[ ! -e "${d}/.git" ]] || echo "FAIL C5 .git exists in the fixture"
  n="$(find "${d}" -type l | wc -l | tr -d ' ')"
  [[ "${n}" == "0" ]] || echo "FAIL C5 ${n} symbolic link(s) in the fixture"
  # C6: the pinned engine version
  grep -qE '^config/features=PackedStringArray\("4\.8"\)$' "${d}/project.godot" 2>/dev/null || echo "FAIL C6 project.godot features is not exactly 4.8"
  grep -qxF 'run/main_scene="res://scenes/main.tscn"' "${d}/project.godot" 2>/dev/null || echo "FAIL C6 the main scene is not res://scenes/main.tscn"
  grep -qxF 'enabled=PackedStringArray("res://addons/gut/plugin.cfg")' "${d}/project.godot" 2>/dev/null || echo "FAIL C6 the GUT plugin is not enabled"
  # C7: every res:// path a scene names exists
  local p
  while IFS= read -r p; do
    [[ -e "${d}/${p#res://}" ]] || echo "FAIL C7 a scene names ${p}, which is not in the fixture"
  done < <(grep -hoE 'path="res://[^"]+"' "${d}"/scenes/*.tscn 2>/dev/null | sed 's/^path="//; s/"$//' | LC_ALL=C sort -u)
  # C8: the main scene loads main.gd and instances the collectible scene three times, and so on down
  grep -qE '^\[ext_resource type="Script" path="res://scripts/main\.gd" id="[^"]+"\]$' "${d}/scenes/main.tscn" 2>/dev/null || echo "FAIL C8 main.tscn does not load scripts/main.gd"
  grep -qE '^script = ExtResource\(' "${d}/scenes/main.tscn" 2>/dev/null || echo "FAIL C8 main.tscn's root has no script"
  n="$(grep -cE '^\[node name="Collectible[0-9]" parent="Collectibles" instance=ExtResource' "${d}/scenes/main.tscn" 2>/dev/null || true)"
  [[ "${n}" == "3" ]] || echo "FAIL C8 main.tscn has ${n} collectible instances under Collectibles, not 3"
  grep -qE '^\[ext_resource type="Script" path="res://scripts/collectible\.gd" id="[^"]+"\]$' "${d}/scenes/collectible.tscn" 2>/dev/null || echo "FAIL C8 collectible.tscn does not load scripts/collectible.gd"
  grep -qE '^\[ext_resource type="Script" path="res://scripts/player\.gd" id="[^"]+"\]$' "${d}/scenes/player.tscn" 2>/dev/null || echo "FAIL C8 player.tscn does not load scripts/player.gd"
  # C9: addons/gut is exactly the recorded files with the recorded hashes
  local want got line h rel
  (cd "${d}" && find addons/gut -type f | LC_ALL=C sort) >"${WORK}/gut-files.txt"
  cut -c67- "${MANIFEST}" | LC_ALL=C sort >"${WORK}/gut-want.txt"
  if ! cmp -s "${WORK}/gut-files.txt" "${WORK}/gut-want.txt"; then
    echo "FAIL C9 addons/gut's file list differs from the manifest: $(LC_ALL=C diff "${WORK}/gut-want.txt" "${WORK}/gut-files.txt" | grep -E '^[<>]' | head -3 | tr '\n' ' ')"
  fi
  while IFS= read -r line; do
    h="${line%% *}"; rel="${line:66}"
    [[ -f "${d}/${rel}" ]] || continue
    got="$(sha256 "${d}/${rel}")"
    [[ "${got}" == "${h}" ]] || echo "FAIL C9 ${rel} differs from the vendored hash"
  done <"${MANIFEST}"
  # C10: the licence
  grep -q 'The MIT License (MIT)' "${d}/addons/gut/LICENSE.md" 2>/dev/null || echo "FAIL C10 addons/gut/LICENSE.md is missing or is not the MIT licence"
  # C11: the version record
  for want in 'GUT (Godot Unit Test)' '9.7.1' 'aeb5d4f3f7f0a6c9b5e178876d6c99b791fda605' '6da99c4e9228d9bec3fb4bd1730a487770a989f0f511dac82a2897a964613385' 'MIT' '4.7.999' '4.8'; do
    grep -qF -- "${want}" "${d}/THIRD_PARTY.md" 2>/dev/null || echo "FAIL C11 THIRD_PARTY.md does not record ${want}"
  done
  # C12: no image, audio or font of the project's own
  n="$(cd "${d}" && find . -path ./addons -prune -o -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.svg' -o -iname '*.webp' -o -iname '*.wav' -o -iname '*.ogg' -o -iname '*.mp3' -o -iname '*.ttf' -o -iname '*.otf' -o -iname '*.import' \) -print | wc -l | tr -d ' ')"
  [[ "${n}" == "0" ]] || echo "FAIL C12 ${n} asset file(s) outside addons/gut"
  # C13: one test script with one test function
  n="$(cd "${d}" && find tests -name '*.gd' -type f 2>/dev/null | wc -l | tr -d ' ')"
  [[ "${n}" == "1" ]] || echo "FAIL C13 ${n} test scripts, not 1"
  n="$(cat "${d}"/tests/*.gd 2>/dev/null | grep -cE '^func test_' || true)"
  [[ "${n}" == "1" ]] || echo "FAIL C13 ${n} test functions, not 1"
  grep -qE '^extends GutTest$' "${d}/tests/test_collectible.gd" 2>/dev/null || echo "FAIL C13 the test does not extend GutTest"
  # C14: the GUT config finds the tests and leaves -gexit meaningful
  grep -qF '"res://tests/"' "${d}/.gutconfig.json" 2>/dev/null || echo "FAIL C14 .gutconfig.json does not name res://tests/"
  if grep -q 'should_exit' "${d}/.gutconfig.json" 2>/dev/null; then echo "FAIL C14 .gutconfig.json sets should_exit"; fi
  # C15: GUT's double templates (a copy without them fails at run time)
  n="$(find "${d}/addons/gut/double_templates" -name '*.txt' -type f 2>/dev/null | wc -l | tr -d ' ')"
  [[ "${n}" -ge 1 ]] || echo "FAIL C15 addons/gut/double_templates has no .txt files"
  # C16: line feeds only in the project's own text files
  if (cd "${d}" && grep -rlI $'\r' . --exclude-dir=addons 2>/dev/null | grep -q .); then echo "FAIL C16 a CRLF line ending in the project's own files"; fi
  # C17: the names the task and the held-out test use
  grep -qxF 'class_name Collectible' "${d}/scripts/collectible.gd" 2>/dev/null || echo "FAIL C17 collectible.gd has no class_name Collectible"
  grep -qxF 'signal collected' "${d}/scripts/collectible.gd" 2>/dev/null || echo "FAIL C17 collectible.gd has no signal collected"
  grep -qxF 'class_name Main' "${d}/scripts/main.gd" 2>/dev/null || echo "FAIL C17 main.gd has no class_name Main"
  if grep -qE 'score' "${d}/scripts/main.gd" 2>/dev/null; then echo "FAIL C17 main.gd already has a score (the task adds it)"; fi
}

[[ -d "${FIXTURE}" ]] || { echo "FAIL: ${FIXTURE} is missing" >&2; exit 1; }
[[ -f "${MANIFEST}" ]] || { echo "FAIL: ${MANIFEST} is missing" >&2; exit 1; }

# --- The real fixture ---
out="$(check_fixture "${FIXTURE}")"
if [[ -n "${out}" ]]; then printf '%s\n' "${out}" >&2; exit 1; fi
echo "PASS: F1 the fixture holds every rule (C1 to C17)"

# --- Optional: the vendored files against the archive ---
if [[ -n "${GODOT_SMOKE_GUT_TARBALL:-}" ]]; then
  [[ "$(sha256 "${GODOT_SMOKE_GUT_TARBALL}")" == "6da99c4e9228d9bec3fb4bd1730a487770a989f0f511dac82a2897a964613385" ]] || { echo "FAIL: F2 the archive's SHA-256 is not the recorded one" >&2; exit 1; }
  mkdir -p "${WORK}/upstream"
  tar -xzf "${GODOT_SMOKE_GUT_TARBALL}" -C "${WORK}/upstream" --strip-components=1
  differing=0
  while IFS= read -r rel; do
    if [[ ! -f "${WORK}/upstream/${rel}" ]]; then echo "FAIL: F2 ${rel} is not in the archive" >&2; exit 1; fi
    if ! cmp -s "${FIXTURE}/${rel}" "${WORK}/upstream/${rel}"; then
      case "${rel}" in
        *.import)
          # The engine's re-save only adds keys: every archive line is still there
          if grep -vxFf "${FIXTURE}/${rel}" "${WORK}/upstream/${rel}" | grep -q .; then echo "FAIL: F2 ${rel} lost a line of the archive's" >&2; exit 1; fi
          differing=$((differing + 1)) ;;
        *) echo "FAIL: F2 ${rel} differs from the archive" >&2; exit 1 ;;
      esac
    fi
  done < <(cd "${FIXTURE}" && find addons/gut -type f | LC_ALL=C sort)
  [[ "${differing}" == "13" ]] || { echo "FAIL: F2 ${differing} re-saved .import files, THIRD_PARTY.md says 13" >&2; exit 1; }
  echo "PASS: F2 addons/gut equals the archive but for the 13 re-saved .import files"
fi

# --- The verdict functions against real Godot 4.8 / GUT 9.7.1 output (scripts/fixtures/godot-gut-logs) ---
# shellcheck source=lib/godot-checks.sh
source "${SCRIPT_DIR}/lib/godot-checks.sh"
LOGS="${PROJECT_ROOT}/scripts/fixtures/godot-gut-logs"
v=0
godot_gut_verdict "${LOGS}/good.log" 1 test_collect_emits_collected >/dev/null || { echo "FAIL: V1 a real pass is not a pass: $(godot_gut_verdict "${LOGS}/good.log" 1 test_collect_emits_collected || true)" >&2; v=1; }
godot_gut_verdict "${LOGS}/good.log" 2 test_collect_emits_collected >/dev/null && { echo "FAIL: V1 one test passed a minimum of two" >&2; v=1; }
godot_gut_verdict "${LOGS}/good.log" 1 test_not_there >/dev/null && { echo "FAIL: V1 a missing test name passed" >&2; v=1; }
for bad in no-import failing-test parse-test-gut; do
  godot_gut_verdict "${LOGS}/${bad}.log" 1 test_collect_emits_collected >/dev/null && { echo "FAIL: V1 the verdict passed ${bad}.log" >&2; v=1; }
done
# The parse error that still prints "All tests passed!" is refused for its error line, not for the summary.
grep -q 'All tests passed' "${LOGS}/parse-test-gut.log" || { echo "FAIL: V1 the parse-error log no longer shows the trap (All tests passed)" >&2; v=1; }
godot_error_lines "${LOGS}/good.log" >/dev/null || { echo "FAIL: V2 error lines found in a good run" >&2; v=1; }
for bad in parse-main-import parse-main-quit parse-test-gut no-import; do
  godot_error_lines "${LOGS}/${bad}.log" >/dev/null && { echo "FAIL: V2 no error line found in ${bad}.log" >&2; v=1; }
done
godot_error_lines "${LOGS}/parse-test-quit.log" >/dev/null || { echo "FAIL: V2 --quit is expected to say nothing about a parse error in tests/" >&2; v=1; }
[[ "${v}" == "0" ]] || exit 1
echo "PASS: V1 the GUT verdict passes the real pass and refuses a missing import, a failing test, and a parse error that still prints All tests passed"
echo "PASS: V2 the error-line check finds the parse errors and the import message, and --quit alone misses a parse error in tests/"
# The commands the skill and the smokes share
for c in GODOT_CMD_IMPORT GODOT_CMD_QUIT GODOT_CMD_GUT GODOT_CMD_CHECK_ONLY GODOT_CMD_VERSION; do
  [[ "${!c}" == godot* ]] || { echo "FAIL: V3 ${c} is not a godot command" >&2; exit 1; }
done
[[ "${GODOT_CMD_IMPORT}" == *"--headless"* && "${GODOT_CMD_QUIT}" == *"--headless"* && "${GODOT_CMD_GUT}" == *"--headless"* && "${GODOT_CMD_GUT}" == *"-gexit"* ]] || { echo "FAIL: V3 a shared command is not headless, or GUT's has no -gexit" >&2; exit 1; }
echo "PASS: V3 the shared commands are headless godot commands and GUT's has -gexit"

# --- Optional: the verdicts against a live Godot (GODOT_BIN=<path to a Godot 4.8 binary>) ---
if [[ -n "${GODOT_BIN:-}" ]]; then
  live="${WORK}/live"; mkdir -p "${live}"
  # JAVA_HOME unset: on a first start with it set, the editor can run Java's keytool (an Android debug keystore), and a JVM
  # crash there writes hs_err_pid*.log into the project folder.
  gout() { (cd "$1" && env -u JAVA_HOME perl -e 'alarm shift; exec @ARGV' 180 "${GODOT_BIN}" --headless --path . "${@:2}" 2>&1 </dev/null) || true; }
  GUTARGS=(-s addons/gut/gut_cmdln.gd -gexit -gdisable_colors)
  cp -R "${FIXTURE}/." "${live}/good"; tree_hash() { (cd "$1" && find . -path ./.godot -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(sha256 "$f")" "$f"; done); }
  tree_hash "${live}/good" >"${live}/before.txt"
  gout "${live}/good" --import >"${live}/good-import.log"; gout "${live}/good" "${GUTARGS[@]}" >"${live}/good.log"
  godot_error_lines "${live}/good-import.log" >/dev/null || { echo "FAIL: L1 a live import printed error lines" >&2; exit 1; }
  godot_gut_verdict "${live}/good.log" 1 test_collect_emits_collected >/dev/null || { echo "FAIL: L1 a live pass is not a pass" >&2; exit 1; }
  tree_hash "${live}/good" >"${live}/after.txt"; cmp -s "${live}/before.txt" "${live}/after.txt" || { echo "FAIL: L1 a live import changed the project outside .godot/: $(diff "${live}/before.txt" "${live}/after.txt" | grep -E '^[<>]' | cut -c1-200 | head -5 | tr '\n' ' ')" >&2; exit 1; }
  cp -R "${FIXTURE}/." "${live}/bad"; printf 'var broken := \n' >>"${live}/bad/scripts/main.gd"; gout "${live}/bad" --import >"${live}/bad-import.log"; gout "${live}/bad" --quit >"${live}/bad-quit.log"
  godot_error_lines "${live}/bad-quit.log" >/dev/null && { echo "FAIL: L1 a seeded parse error shows no error line in --quit" >&2; exit 1; }
  cp -R "${FIXTURE}/." "${live}/fresh"; gout "${live}/fresh" "${GUTARGS[@]}" >"${live}/fresh.log"
  godot_gut_verdict "${live}/fresh.log" 1 test_collect_emits_collected >/dev/null && { echo "FAIL: L1 a live run with no import passed the verdict" >&2; exit 1; }
  echo "PASS: L1 with ${GODOT_BIN}: the import and the GUT run are clean and change nothing outside .godot/, a seeded parse error and a missing import fail their verdicts"
fi

# --- Mutants: each must fail the check named for it ---
tried=0
mutant() { # name | check id | shell snippet run with $M = the copy
  local name="$1" id="$2" snippet="$3" res
  tried=$((tried + 1))
  rm -rf "${WORK}/m"; mkdir -p "${WORK}/m"; cp -R "${FIXTURE}/." "${WORK}/m/"
  M="${WORK}/m"; (cd "${M}" && eval "${snippet}")
  res="$(check_fixture "${WORK}/m")"
  if printf '%s\n' "${res}" | grep -q "^FAIL ${id} "; then echo "  killed: ${name} (${id})"; else
    echo "FAIL: mutant survived: ${name} (expected ${id}); output was:" >&2; printf '%s\n' "${res}" >&2; exit 1; fi
}
echo "-- mutants"
mutant "a .uid file is deleted" C1 'rm scripts/player.gd.uid'
mutant "a .uid is left with no script" C2 'rm scripts/player.gd'
mutant "two scripts share a uid" C3 'cp scripts/main.gd.uid scripts/player.gd.uid'
mutant "a uid is malformed" C3 'echo "uid://BAD ID" > scripts/main.gd.uid'
mutant ".godot/ is no longer ignored" C4 'printf "build/\n" > .gitignore'
mutant ".godot is left in the fixture" C5 'mkdir .godot'
mutant ".git is left in the fixture" C5 'mkdir .git'
mutant "a symbolic link is added" C5 'ln -s /tmp link'
mutant "the engine version is changed" C6 'sed -i.bak "s/\"4.8\"/\"4.7\"/" project.godot && rm project.godot.bak'
mutant "the GUT plugin is not enabled" C6 'sed -i.bak "/^enabled=/d" project.godot && rm project.godot.bak'
mutant "a scene names a script that is not there" C7 'sed -i.bak "s#scripts/player.gd#scripts/nope.gd#" scenes/player.tscn && rm scenes/player.tscn.bak'
mutant "the main scene points away from main.gd" C8 'sed -i.bak "s#scripts/main.gd#scripts/player.gd#" scenes/main.tscn && rm scenes/main.tscn.bak'
mutant "a collectible instance is dropped" C8 'sed -i.bak "/^\[node name=\"Collectible3\"/,\$d" scenes/main.tscn && rm scenes/main.tscn.bak'
mutant "a vendored file is edited" C9 'echo "# edit" >> addons/gut/gut.gd'
mutant "a vendored file is removed" C9 'rm addons/gut/gut.gd'
mutant "a file is added under addons/gut" C9 'echo x > addons/gut/extra.gd'
mutant "an .import file is edited" C9 'echo "x=1" >> addons/gut/icon.png.import'
mutant "the licence is removed" C10 'rm addons/gut/LICENSE.md'
mutant "the version record loses the commit" C11 'sed -i.bak "s/aeb5d4f3f7f0a6c9b5e178876d6c99b791fda605/0000/" THIRD_PARTY.md && rm THIRD_PARTY.md.bak'
mutant "the version record loses the top supported version" C11 'sed -i.bak "s/4.7.999/x/" THIRD_PARTY.md && rm THIRD_PARTY.md.bak'
mutant "an image is added" C12 'printf x > icon.png'
mutant "a second test function is added" C13 'printf "\n\nfunc test_two() -> void:\n\tpass\n" >> tests/test_collectible.gd'
mutant "a second test script is added" C13 'cp tests/test_collectible.gd tests/test_other.gd'
mutant ".gutconfig.json loses the tests folder" C14 'printf "{\"dirs\":[]}\n" > .gutconfig.json'
mutant ".gutconfig.json sets should_exit" C14 'printf "{\"dirs\":[\"res://tests/\"],\"should_exit\":true}\n" > .gutconfig.json'
mutant "the double templates are dropped" C15 'rm addons/gut/double_templates/*.txt'
mutant "a CRLF is added to a script" C16 'printf "\r\n" >> scripts/player.gd'
mutant "the signal is renamed" C17 'sed -i.bak "s/^signal collected/signal got_collected/" scripts/collectible.gd && rm scripts/collectible.gd.bak'
mutant "Main already has a score" C17 'printf "var score := 0\n" >> scripts/main.gd'

EXPECTED_MUTANTS=29
[[ "${tried}" == "${EXPECTED_MUTANTS}" ]] || { echo "FAIL: ${tried} mutants tried, expected ${EXPECTED_MUTANTS}" >&2; exit 1; }
echo "PASS: F3 all ${tried} mutants of the fixture fail their named check"
completed=1
echo "PASS: godot fixture smoke test"
