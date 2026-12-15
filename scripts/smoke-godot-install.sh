#!/usr/bin/env bash
# The sandbox's Godot installer (#443, #449): sandbox/install-godot.sh and its pin file sandbox/godot-sha512.txt. No
# Docker, no network, no real Godot: the script runs under bash as the image build would run it, with the download
# and the architecture replaced, and small zips stand in for the archive. What it shows:
#   I1 no Godot is installed with an empty or unset version        I8  the archive is not opened before its hash is checked
#   I2 4.8 and 4.8.1 install                                       I9  a zip with other members, or a bad member name, is refused
#   I3 any other version string is refused before a download       I10 a binary that reports another version is rolled back
#   I4 amd64 and arm64 map to their own archive; others refused    I11 the download is https-only (the curl flags)
#   I5 an unpinned, duplicate or malformed pin refuses             I12 the pin file holds exactly the published lines
#   I6 a match installs, leaves no download behind                 I13 a missing library is rolled back
#   I7 a changed, cut, empty, missing or near-miss archive is refused with nothing installed
# GODOT_SMOKE_ARCHIVES=<folder with the two real linux zips> adds I14: the real archives against the real pin file.
# GODOT_INSTALL_SCRIPT and GODOT_PIN_FILE_UNDER_TEST point the checks at another copy (the mutation check does).
# Every check prints PASS or FAIL and the run goes on; the status is 1 if any failed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SCRIPT_UT="${GODOT_INSTALL_SCRIPT:-${PROJECT_ROOT}/sandbox/install-godot.sh}"
PIN_UT="${GODOT_PIN_FILE_UNDER_TEST:-${PROJECT_ROOT}/sandbox/godot-sha512.txt}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-godot-install.XXXXXX")"
completed=0
cleanup() {
  local rc=$?
  rm -rf "${WORK}"
  # bash 3.2 exits 0 through an EXIT trap after a crash (an unset variable): only a run that reached its end passes.
  if [[ "${completed}" != "1" ]]; then echo "FAIL: the smoke stopped before its end" >&2; exit $(( rc == 0 ? 1 : rc )); fi
  exit "${rc}"
}
trap cleanup EXIT
BASH_BIN="${BASH}"
FAILED=0
echo "== Godot install smoke test (bash ${BASH_VERSION}) =="

if command -v sha512sum >/dev/null 2>&1; then sha512() { sha512sum "$1" | cut -d' ' -f1; }; else sha512() { shasum -a 512 "$1" | cut -d' ' -f1; }; fi
record() { # <id> <what> <0 when it held>
  if [[ "$3" == "0" ]]; then echo "PASS: $1 $2"; else echo "FAIL: $1 $2"; FAILED=1; fi
}

X86_NAME="Godot_v4.8-stable_linux.x86_64.zip"
ARM_NAME="Godot_v4.8-stable_linux.arm64.zip"
X86_PIN="3b56f9fe8f0ea24c9af9ed820d6f7897664aef4aa0fba5fa8cfc2ed6022782bba1a7a1ca69b940e680b0e942b3e154c651db1609c9eb9c96f31f2fad8352193b"
ARM_PIN="c137be7214ece88592209cb92d9b6e23c841941a2ddd919469232cff6acd284d9122cdec958bc791277da62b0520d828c370894601cbffc087054bcfa90a289c"
HEX="[0-9a-f]\{128\}"
DECOY_D="$(printf 'd%.0s' $(seq 1 128))"; DECOY_E="$(printf 'e%.0s' $(seq 1 128))"

# mkzip <zip> <member> [<content>] [<second member>]: a stand-in archive (python writes any member name).
mkzip() {
  python3 -I - "$@" <<'PY'
import sys, zipfile
dest, member = sys.argv[1], sys.argv[2]
content = sys.argv[3] if len(sys.argv) > 3 else "#!/bin/sh\necho 4.8.stable.official.6b1d9928d\n"
with zipfile.ZipFile(dest, "w") as z:
    z.writestr(zipfile.ZipInfo(member), content)
    if len(sys.argv) > 4:
        z.writestr(zipfile.ZipInfo(sys.argv[4]), "second")
PY
}

CASE_N=0
# newcase: a fresh folder with the install dir, link dir, TMPDIR, the archives the fake download serves, a shim bin.
newcase() {
  CASE_N=$((CASE_N + 1)); CASE="${WORK}/case${CASE_N}"
  mkdir -p "${CASE}/tmp" "${CASE}/src" "${CASE}/shims" "${CASE}/linkdir"
  PIN="${CASE}/pins.txt"
  OVERRIDES="check_libs() { :; }"
  FAKE_ARCH="amd64"; VERSION="4.8"; REAL_FETCH=0
}
# goodpins [<names...>]: a pin file for the zips in src, with comments and blank lines the script must allow.
# A decoy line sits before and after each real one (the same version's other architecture before it, the same name
# with a suffix after it), so a lookup that takes the first or the last well-formed line's hash is refused.
writepins() {
  local z n other
  {
    echo "# test pins"; echo
    for z in "${CASE}"/src/*.zip; do
      [[ -f "${z}" ]] || continue
      n="$(basename "${z}")"
      case "${n}" in *x86_64*) other="${n/x86_64/arm64}" ;; *) other="${n/arm64/x86_64}" ;; esac
      echo "${DECOY_D}  ${other}"
      echo "$(sha512 "${z}")  ${n}"
      echo "${DECOY_E}  ${n}.sha"
    done
    echo "# end"
  } >"${PIN}"
}
# drive: runs the script as a build would (its own process, set -e live), capturing output and status.
drive() {
  RC=0
  env -i PATH="${CASE}/shims:${PATH}" HOME="${WORK}" TMPDIR="${CASE}/tmp" GODOT_VERSION="${VERSION}" \
    GODOT_INSTALL_DIR="${CASE}/inst" GODOT_LINK_PATH="${CASE}/linkdir/godot" GODOT_PIN_FILE="${PIN}" \
    CASE="${CASE}" FAKE_ARCH="${FAKE_ARCH}" OVERRIDES="${OVERRIDES}" REAL_FETCH="${REAL_FETCH}" SCRIPT_UT="${SCRIPT_UT}" \
    "${BASH_BIN}" -c '
      source "${SCRIPT_UT}"
      detect_arch() { echo "${FAKE_ARCH}"; }
      if [[ "${REAL_FETCH}" != "1" ]]; then
        fetch_archive() { echo "$1" >>"${CASE}/fetch.log"; if [[ -f "${CASE}/src/$(basename "$2")" ]]; then cp "${CASE}/src/$(basename "$2")" "$2"; fi; return 0; }
      fi
      eval "${OVERRIDES}"
      run
    ' </dev/null >"${CASE}/out" 2>&1 || RC=$?
}
fetched() { [[ -s "${CASE}/fetch.log" ]]; }
nothing_left() { # nothing installed, no link, no download left in TMPDIR
  [[ ! -e "${CASE}/inst" && ! -e "${CASE}/linkdir/godot" && ! -L "${CASE}/linkdir/godot" && -z "$(find "${CASE}/tmp" -mindepth 1 2>/dev/null)" ]]
}

# --- I1 ---
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins
VERSION=""; drive
s=0; [[ "${RC}" == "0" ]] || s=1; fetched && s=1; [[ ! -e "${CASE}/inst" ]] || s=1; grep -q "no Godot requested" "${CASE}/out" || s=1
record I1 "an empty version installs nothing and says so" "${s}"
s=0
RC=0; env -i PATH="${PATH}" HOME="${WORK}" TMPDIR="${CASE}/tmp" GODOT_INSTALL_DIR="${CASE}/inst" GODOT_PIN_FILE="${PIN}" "${BASH_BIN}" "${SCRIPT_UT}" </dev/null >"${CASE}/out2" 2>&1 || RC=$?
[[ "${RC}" == "0" && ! -e "${CASE}/inst" ]] || s=1
record I1 "an unset version (the script run directly) installs nothing" "${s}"

# --- I2 and I6: the good run, both archives, both version forms ---
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins
drive
s=0; [[ "${RC}" == "0" ]] || s=1
[[ -x "${CASE}/inst/godot" ]] || s=1
mode="$({ ls -l "${CASE}/inst/godot" 2>/dev/null || true; } | cut -c1-10)"; [[ "${mode}" == "-rwxr-xr-x" ]] || s=1
[[ -L "${CASE}/linkdir/godot" && "$(readlink "${CASE}/linkdir/godot" || true)" == "${CASE}/inst/godot" ]] || s=1
[[ "$("${CASE}/linkdir/godot" --headless --version 2>/dev/null || true)" == "4.8.stable.official.6b1d9928d" ]] || s=1
[[ -z "$(find "${CASE}/tmp" -mindepth 1 2>/dev/null || true)" ]] || s=1
record I6 "a matching archive installs the binary 0755 with the link, and leaves no download behind" "${s}"
s=0; grep -q "github.com/godotengine/godot-builds/releases/download/4.8-stable/${X86_NAME}\$" "${CASE}/fetch.log" || s=1
record I2 "version 4.8 downloads from the godot-builds 4.8-stable release" "${s}"
newcase; mkzip "${CASE}/src/Godot_v4.8.1-stable_linux.x86_64.zip" "Godot_v4.8.1-stable_linux.x86_64" $'#!/bin/sh\necho 4.8.1.stable.official.abcdef012\n'; writepins; VERSION="4.8.1"; drive
s=0; [[ "${RC}" == "0" && "$("${CASE}/linkdir/godot" --version 2>/dev/null || true)" == "4.8.1.stable.official.abcdef012" ]] || s=1
grep -q "4.8.1-stable/Godot_v4.8.1-stable_linux.x86_64.zip\$" "${CASE}/fetch.log" || s=1
record I2 "version 4.8.1 installs and downloads from the 4.8.1-stable release" "${s}"

# --- I3: version strings ---
s=0
for v in " " "4" "4.8-rc1" "4.8;id" "../4.8" "4.8/x" "04.8" "4.08" " 4.8" "4.8 " "4.8.1.2" "4.x" "4.8-stable" "\$(id)" "4.8"$'\n'"4.9" "latest" "-4.8" "4.8.-1" "٤.٨"; do
  newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; VERSION="${v}"; drive
  if [[ "${RC}" == "0" ]] || fetched || [[ -e "${CASE}/inst" ]] || ! grep -q "GODOT_VERSION must be" "${CASE}/out"; then echo "  version '${v}' was not refused as a bad version (rc ${RC})"; s=1; fi
done
record I3 "blank, padded, leading-zero, suffixed, three-part-plus, path and shell-looking versions are refused before any download" "${s}"

# --- I4: architectures ---
s=0
newcase; mkzip "${CASE}/src/${ARM_NAME}" "Godot_v4.8-stable_linux.arm64"; writepins; FAKE_ARCH="arm64"; drive
[[ "${RC}" == "0" ]] && grep -q "linux.arm64.zip\$" "${CASE}/fetch.log" && ! grep -q x86_64 "${CASE}/fetch.log" || { echo "  arm64 did not fetch the arm64 archive"; s=1; }
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; FAKE_ARCH="amd64"; drive
[[ "${RC}" == "0" ]] && grep -q "linux.x86_64.zip\$" "${CASE}/fetch.log" && ! grep -q arm64 "${CASE}/fetch.log" || { echo "  amd64 did not fetch the x86_64 archive"; s=1; }
for a in armhf i386 ppc64el s390x "" "amd64 " "x86_64" "aarch64"; do
  newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; FAKE_ARCH="${a}"; drive
  if [[ "${RC}" == "0" ]] || fetched || [[ -e "${CASE}/inst" ]]; then echo "  architecture '${a}' was not refused"; s=1; fi
done
record I4 "amd64 takes the x86_64 archive, arm64 the arm64 one, every other architecture name is refused before a download" "${s}"

# --- I5: the pin file ---
s=0
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; VERSION="4.9"; drive
if [[ "${RC}" == "0" ]] || fetched || ! grep -q "not pinned" "${CASE}/out" || ! grep -q "pinned versions are: 4.8" "${CASE}/out"; then echo "  an unpinned version was not refused with the pinned list"; s=1; fi
good="$(sha512 "${CASE}/src/${X86_NAME}")"
pincase() { # <what> <pin file text>
  newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; printf '%s' "$2" >"${PIN}"; drive
  if [[ "${RC}" == "0" ]] || fetched || [[ -e "${CASE}/inst" ]]; then echo "  pin file case not refused: $1"; s=1; fi
}
g="$(newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; sha512 "${CASE}/src/${X86_NAME}")"
pincase "duplicate" "${g}  ${X86_NAME}"$'\n'"${g}  ${X86_NAME}"$'\n'
pincase "short hash" "${g:0:127}  ${X86_NAME}"$'\n'
pincase "upper-case hash" "$(echo "${g}" | tr a-f A-F)  ${X86_NAME}"$'\n'
pincase "empty hash" "  ${X86_NAME}"$'\n'
pincase "one space" "${g} ${X86_NAME}"$'\n'
pincase "three fields" "${g}  ${X86_NAME}  extra"$'\n'
pincase "a stray word line besides the good one" "${g}  ${X86_NAME}"$'\n'"garbage"$'\n'
pincase "empty file" ""
pincase "only comments" "# nothing"$'\n'
pincase "another name only" "${g}  Godot_v4.9-stable_linux.x86_64.zip"$'\n'
pincase "a name that only contains ours" "${g}  x${X86_NAME}"$'\n'
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; rm -f "${PIN}"; drive
if [[ "${RC}" == "0" ]] || fetched; then echo "  a missing pin file was not refused"; s=1; fi
record I5 "an unpinned version, a duplicate, a malformed, empty, missing or wrong-name pin all refuse before a download" "${s}"

# --- I7: archives that must not install ---
s=0
mismatch_case() { # <what> <how to damage: tamper|truncate|empty|missing|lastdigit|firstdigit>
  newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins
  case "$2" in
    tamper) perl -e 'open(F,"+<",shift); binmode F; seek(F,40,0); read(F,$b,1); seek(F,40,0); print F chr(ord($b)^1); close F' "${CASE}/src/${X86_NAME}" ;;
    truncate) head -c 100 "${CASE}/src/${X86_NAME}" >"${CASE}/t" && mv "${CASE}/t" "${CASE}/src/${X86_NAME}" ;;
    empty) : >"${CASE}/src/${X86_NAME}"; echo "$(sha512 "${CASE}/src/${X86_NAME}")  ${X86_NAME}" >"${PIN}" ;;
    missing) rm "${CASE}/src/${X86_NAME}" ;;
    lastdigit) l="$(grep "  ${X86_NAME}\$" "${PIN}" | cut -c1-128)"; d="${l: -1}"; n=0; [[ "${d}" == "0" ]] && n=1; sed "s/^${l}  ${X86_NAME}\$/${l:0:127}${n}  ${X86_NAME}/" "${PIN}" >"${PIN}.new" && mv "${PIN}.new" "${PIN}" ;;
    firstdigit) l="$(grep "  ${X86_NAME}\$" "${PIN}" | cut -c1-128)"; d="${l:0:1}"; n=0; [[ "${d}" == "0" ]] && n=1; sed "s/^${l}  ${X86_NAME}\$/${n}${l:1}  ${X86_NAME}/" "${PIN}" >"${PIN}.new" && mv "${PIN}.new" "${PIN}" ;;
  esac
  drive
  if [[ "${RC}" == "0" ]] || ! nothing_left; then echo "  not refused cleanly: $1 (rc ${RC})"; s=1; fi
}
mismatch_case "a changed byte" tamper
mismatch_case "a truncated download" truncate
mismatch_case "an empty download whose hash is the pin" empty
mismatch_case "no download" missing
mismatch_case "a pin that differs in the last digit" lastdigit
mismatch_case "a pin that differs in the first digit" firstdigit
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins
perl -e 'open(F,"+<",shift); binmode F; seek(F,40,0); read(F,$b,1); seek(F,40,0); print F chr(ord($b)^1); close F' "${CASE}/src/${X86_NAME}"; drive
act="$(sha512 "${CASE}/src/${X86_NAME}")"
if ! grep -q "SHA-512 mismatch for ${X86_NAME}" "${CASE}/out" || ! grep -q "pinned ${g}" "${CASE}/out" || ! grep -q "downloaded ${act}" "${CASE}/out"; then echo "  the mismatch message lacks the name, the pinned or the downloaded hash"; s=1; fi
record I7 "a changed byte, a cut, empty or missing download and a one-digit pin difference each fail with nothing installed and nothing left in TMPDIR" "${s}"

# --- I8: the archive isn't opened before the hash is checked ---
s=0
shim_unzip() { printf '#!/bin/sh\necho "$@" >> "%s/unzip.log"\nexec %s "$@"\n' "${CASE}" "$(command -v unzip)" >"${CASE}/shims/unzip"; chmod +x "${CASE}/shims/unzip"; }
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; shim_unzip; drive
[[ "${RC}" == "0" && -s "${CASE}/unzip.log" ]] || { echo "  the unzip shim did not see the good run"; s=1; }
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; shim_unzip
perl -e 'open(F,"+<",shift); binmode F; seek(F,40,0); read(F,$b,1); seek(F,40,0); print F chr(ord($b)^1); close F' "${CASE}/src/${X86_NAME}"; drive
[[ "${RC}" != "0" && ! -e "${CASE}/unzip.log" ]] || { echo "  unzip ran on an archive whose hash does not match (rc ${RC})"; s=1; }
record I8 "unzip is never run on an archive that failed its hash" "${s}"

# --- I9: members ---
s=0
member_case() { # <what> <member> [<second>]
  newcase; mkzip "${CASE}/src/${X86_NAME}" "$2" "#!/bin/sh"$'\n'"echo 4.8.stable.official.6b1d9928d"$'\n' ${3:+"$3"}; writepins; drive
  if [[ "${RC}" == "0" ]] || [[ -e "${CASE}/inst" ]]; then echo "  not refused: $1"; s=1; fi
}
member_case "two members" "Godot_v4.8-stable_linux.x86_64" "extra.txt"
member_case "another name" "godot"
member_case "the arm64 member in the x86_64 zip" "Godot_v4.8-stable_linux.arm64"
member_case "a parent path" "../Godot_v4.8-stable_linux.x86_64"
member_case "a folder prefix" "dir/Godot_v4.8-stable_linux.x86_64"
newcase; python3 -I -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1],"w").close()' "${CASE}/src/${X86_NAME}"; writepins; drive
[[ "${RC}" != "0" && ! -e "${CASE}/inst" ]] || { echo "  an empty zip was not refused"; s=1; }
record I9 "a zip with a second member, another, prefixed or parent-path name, or no member is refused" "${s}"

# --- I10: the installed binary's version ---
s=0
version_case() { # <what> <script output>
  newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64" "#!/bin/sh"$'\n'"echo $2"$'\n'; writepins; drive
  if [[ "${RC}" == "0" ]] || ! nothing_left; then echo "  not rolled back: $1 (rc ${RC})"; s=1; fi
}
version_case "another version" "4.7.stable.official.6b1d9928d"
version_case "a release candidate" "4.8.rc1.official.6b1d9928d"
version_case "a custom build" "4.8.stable.custom_build.6b1d9928d"
version_case "no commit" "4.8.stable.official."
version_case "a bad commit" "4.8.stable.official.XYZ"
version_case "a longer version" "4.8.1.stable.official.6b1d9928d"
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64" $'#!/bin/sh\nexit 3\n'; writepins; drive
[[ "${RC}" != "0" ]] && nothing_left || { echo "  a binary that fails to run was not rolled back"; s=1; }
record I10 "a binary that reports another version, a suffix or nothing is refused and the install is rolled back" "${s}"

# --- I13: missing libraries (the real check_libs, with an ldd shim) ---
s=0
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; OVERRIDES=":"
printf '#!/bin/sh\necho "\tlibfoo.so.1 => not found"\n' >"${CASE}/shims/ldd"; chmod +x "${CASE}/shims/ldd"; drive
[[ "${RC}" != "0" ]] && nothing_left && grep -q "needs a library" "${CASE}/out" || { echo "  a library that is not found was not refused and rolled back"; s=1; }
newcase; mkzip "${CASE}/src/${X86_NAME}" "Godot_v4.8-stable_linux.x86_64"; writepins; OVERRIDES=":"
printf '#!/bin/sh\necho "\tlibc.so.6 => /lib/libc.so.6 (0x1)"\n' >"${CASE}/shims/ldd"; chmod +x "${CASE}/shims/ldd"; drive
[[ "${RC}" == "0" && -x "${CASE}/inst/godot" ]] || { echo "  a clean ldd was refused (rc ${RC})"; s=1; }
record I13 "a library ldd cannot find is refused and rolled back; a clean ldd passes" "${s}"

# --- I11: the real download call (a curl shim) ---
s=0
newcase; mkzip "${CASE}/src/${ARM_NAME}" "Godot_v4.8-stable_linux.arm64"; writepins; FAKE_ARCH="arm64"; REAL_FETCH=1
cat >"${CASE}/shims/curl" <<'SH'
#!/bin/sh
# the shim: log the arguments, write the archive to the -o path
echo "$@" >> "$CASE/curl.log"
while [ $# -gt 0 ]; do case "$1" in -o) dest="$2"; shift 2 ;; *) shift ;; esac; done
cp "$CASE/src/$(basename "$dest")" "$dest"
SH
chmod +x "${CASE}/shims/curl"; drive
[[ "${RC}" == "0" ]] || { echo "  the run with the curl shim failed (rc ${RC})"; s=1; }
c="$(cat "${CASE}/curl.log" 2>/dev/null || true)"
for want in "--fail" "--location" "--proto =https" "--proto-redir =https" "--tlsv1.2" "--retry 3" "https://github.com/godotengine/godot-builds/releases/download/4.8-stable/${ARM_NAME}"; do
  [[ "${c}" == *"${want}"* ]] || { echo "  curl was not called with: ${want}"; s=1; }
done
[[ "$(printf '%s\n' "${c}" | wc -l | tr -d ' ')" == "1" ]] || { echo "  curl was called more than once"; s=1; }
[[ "${c}" != *"http://"* ]] || { echo "  a plain http URL was used"; s=1; }
record I11 "the download is one https-only curl call to the godot-builds release for the right archive" "${s}"

# --- I12: the real pin file ---
s=0
body="$(grep -vE '^[[:space:]]*(#|$)' "${PIN_UT}" || true)"
want="${X86_PIN}  ${X86_NAME}"$'\n'"${ARM_PIN}  ${ARM_NAME}"
[[ "${body}" == "${want}" ]] || { echo "  the pin file's lines are not the two published 4.8 lines"; s=1; }
grep -qE '^#.*SHA512-SUMS.txt' "${PIN_UT}" || { echo "  the pin file does not name its source"; s=1; }
record I12 "sandbox/godot-sha512.txt holds exactly the two 4.8 lines of the published SHA512-SUMS.txt and names its sources" "${s}"

# --- I14: real archives ---
if [[ -n "${GODOT_SMOKE_ARCHIVES:-}" ]]; then
  s=0
  for pair in "${X86_NAME}:Godot_v4.8-stable_linux.x86_64:amd64" "${ARM_NAME}:Godot_v4.8-stable_linux.arm64:arm64"; do
    name="${pair%%:*}"; rest="${pair#*:}"; member="${rest%%:*}"; arch="${rest##*:}"
    z="${GODOT_SMOKE_ARCHIVES}/${name}"
    [[ -f "${z}" ]] || { echo "  ${z} is missing"; s=1; continue; }
    [[ "$(unzip -Z1 "${z}")" == "${member}" ]] || { echo "  ${name}: the member is not ${member}"; s=1; }
    # The script's own functions against the real pin file: the real download verifies, one changed byte does not.
    for variant in good tampered; do
      newcase; cp "${z}" "${CASE}/src/${name}"; PIN="${PIN_UT}"
      [[ "${variant}" == "good" ]] || perl -e 'open(F,"+<",shift); binmode F; seek(F,1000,0); read(F,$b,1); seek(F,1000,0); print F chr(ord($b)^1); close F' "${CASE}/src/${name}"
      OVERRIDES="install_archive() { cp \"\$1\" \"\${CASE}/verified\"; }"; FAKE_ARCH="${arch}"; drive
      if [[ "${variant}" == "good" ]]; then [[ "${RC}" == "0" && -f "${CASE}/verified" ]] || { echo "  ${name}: the real archive did not verify against the real pin (rc ${RC})"; s=1; }
      else [[ "${RC}" != "0" && ! -f "${CASE}/verified" ]] || { echo "  ${name}: one changed byte passed the real pin"; s=1; }; fi
    done
  done
  record I14 "both real archives verify against the real pin file; one changed byte in each does not" "${s}"
fi

# --- I15: the Dockerfile's block (static: the image is built by scripts/smoke-sandbox-godot.sh on a Docker host) ---
DOCKERFILE="${GODOT_DOCKERFILE:-${PROJECT_ROOT}/sandbox/Dockerfile}"
s=0
grep -qxF 'ARG GODOT_VERSION=' "${DOCKERFILE}" || { echo "  no 'ARG GODOT_VERSION=' with an empty default"; s=1; }
grep -qxF 'COPY sandbox/install-godot.sh sandbox/godot-sha512.txt /opt/mindstone-sandbox/godot/' "${DOCKERFILE}" || { echo "  the two files are not copied to /opt/mindstone-sandbox/godot/"; s=1; }
[[ "$({ grep -cxF 'RUN bash /opt/mindstone-sandbox/godot/install-godot.sh' "${DOCKERFILE}" || true; })" == "1" ]] || { echo "  the install is not that one script, run once, alone"; s=1; }
[[ "$({ grep -cxF 'ARG GODOT_VERSION=' "${DOCKERFILE}" || true; })" == "1" ]] || { echo "  'ARG GODOT_VERSION=' is not there exactly once"; s=1; }
run_line="$({ grep -nxF 'RUN bash /opt/mindstone-sandbox/godot/install-godot.sh' "${DOCKERFILE}" || true; } | head -1 | cut -d: -f1)"
arg_line="$({ grep -nxF 'ARG GODOT_VERSION=' "${DOCKERFILE}" || true; } | head -1 | cut -d: -f1)"; user_line="$({ grep -nxF 'USER 1000:1000' "${DOCKERFILE}" || true; } | head -1 | cut -d: -f1)"
apt_line="$({ grep -n 'apt-get install' "${DOCKERFILE}" || true; } | head -1 | cut -d: -f1)"
{ [[ -n "${arg_line}" && -n "${run_line}" && -n "${user_line}" && -n "${apt_line}" ]] && [[ "${apt_line}" -lt "${arg_line}" && "${arg_line}" -lt "${run_line}" && "${run_line}" -lt "${user_line}" ]]; } || { echo "  the block is not between the apt install and USER 1000:1000"; s=1; }
[[ "$({ grep -c '^USER ' "${DOCKERFILE}" || true; })" == "1" && "$({ grep -n '^USER ' "${DOCKERFILE}" || true; } | tail -1 | cut -d: -f1)" == "${user_line}" ]] || { echo "  USER 1000:1000 is not the only and last USER"; s=1; }
grep -qE '^FROM \S+@sha256:[0-9a-f]{64}\s*$' "${DOCKERFILE}" || { echo "  the base image is not pinned by digest"; s=1; }
if grep -vE '^\s*#' "${DOCKERFILE}" | grep -qE '\b(curl|wget)\b.*godot|godotengine'; then echo "  the Dockerfile fetches Godot itself, outside the script"; s=1; fi
grep -qE 'apt-get install .*\b(unzip)\b' "${DOCKERFILE}" && grep -qE 'apt-get install .*\bcurl\b' "${DOCKERFILE}" || { echo "  curl and unzip are not both installed before the block"; s=1; }
[[ "$({ grep -c 'GODOT_VERSION' "${DOCKERFILE}" || true; })" -le 4 ]] || { echo "  GODOT_VERSION is used in more places than the one ARG"; s=1; }
[[ -x "${PROJECT_ROOT}/sandbox/install-godot.sh" ]] || { echo "  sandbox/install-godot.sh is not executable"; s=1; }
record I15 "the Dockerfile has an empty-default ARG, copies the two files, runs only the script, before USER 1000:1000 (still last, digest-pinned base)" "${s}"

completed=1
if [[ "${FAILED}" != "0" ]]; then echo "FAIL: godot install smoke test" >&2; exit 1; fi
echo "PASS: godot install smoke test"
