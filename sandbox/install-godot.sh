#!/usr/bin/env bash
# Installs the official Godot editor binary into the sandbox image (#443, #449). Run by sandbox/Dockerfile as root, at
# build time, with GODOT_VERSION from the build arg. Empty GODOT_VERSION installs nothing.
#
#   - The version is checked against a strict pattern before it is used in a URL, a path or a file name.
#   - The archive's SHA-512 must equal the line pinned for its name in godot-sha512.txt, and is checked BEFORE the
#     archive is opened. The pin file is reviewed source, since the release's own sums file is unsigned and served
#     beside the archive.
#   - Only the one expected member is read from the zip, and never extracted by its own path.
#   - On any failure nothing stays installed and the download is deleted.
# The GODOT_INSTALL_DIR, GODOT_LINK_PATH and GODOT_PIN_FILE variables exist for the smoke test and are not set in the
# image build.
set -euo pipefail

GODOT_VERSION="${GODOT_VERSION:-}"
INSTALL_DIR="${GODOT_INSTALL_DIR:-/opt/godot}"
LINK_PATH="${GODOT_LINK_PATH:-/usr/local/bin/godot}"
PIN_FILE="${GODOT_PIN_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/godot-sha512.txt}"
BASE_URL="https://github.com/godotengine/godot-builds/releases/download"
# A stable release number: 4.8 or 4.8.1. No leading zeros, no suffix (no -rc1), no path characters.
VERSION_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*))?$'
PIN_LINE_RE='^([0-9a-f]{128})  ([A-Za-z0-9._-]+)$'

TMP_DIR=""
INSTALLED=0
DONE=0

cleanup() {
  local rc=$?
  [[ -z "${TMP_DIR}" ]] || rm -rf "${TMP_DIR}"
  if [[ "${INSTALLED}" == "1" && "${DONE}" != "1" ]]; then
    rm -rf "${INSTALL_DIR}"
    rm -f "${LINK_PATH}"
  fi
  # Say the status again: a shell that runs an EXIT trap must not turn a failure into a pass.
  exit "${rc}"
}

fail() { echo "install-godot: $*" >&2; exit 1; }

valid_version() { [[ "$1" =~ ${VERSION_RE} ]]; }

detect_arch() { dpkg --print-architecture; }

# The archive suffix Godot uses for the image's architecture.
godot_arch() {
  case "$1" in
    amd64) echo "x86_64" ;;
    arm64) echo "arm64" ;;
    *) return 1 ;;
  esac
}

# The versions the pin file has lines for, for the message when one isn't pinned.
pinned_versions() {
  { grep -vE '^[[:space:]]*(#|$)' "${PIN_FILE}" 2>/dev/null || true; } | sed -n 's/^.*  Godot_v\(.*\)-stable_linux\..*$/\1/p' | LC_ALL=C sort -u | tr '\n' ' '
}

# Prints the pinned SHA-512 for an archive name. Every line of the file must be well formed, and exactly one line
# must carry the name.
pin_lookup() {
  local name="$1" line count=0 hash=""
  [[ -f "${PIN_FILE}" ]] || fail "the pin file ${PIN_FILE} is missing"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    case "${line}" in
      "" | "#"*) continue ;;
    esac
    [[ "${line}" =~ ${PIN_LINE_RE} ]] || fail "the pin file has a line that is not '<128 lowercase hex>  <name>'"
    if [[ "${BASH_REMATCH[2]}" == "${name}" ]]; then
      count=$((count + 1))
      hash="${BASH_REMATCH[1]}"
    fi
  done <"${PIN_FILE}"
  [[ "${count}" -ne 0 ]] || fail "${name} is not pinned in godot-sha512.txt; the pinned versions are: $(pinned_versions)"
  [[ "${count}" -eq 1 ]] || fail "${name} is pinned ${count} times in godot-sha512.txt"
  echo "${hash}"
}

sha512_of() {
  if command -v sha512sum >/dev/null 2>&1; then sha512sum "$1" | cut -d' ' -f1; else shasum -a 512 "$1" | cut -d' ' -f1; fi
}

fetch_archive() { # <url> <destination>
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$2" "$1"
}

check_libs() {
  local libs
  command -v ldd >/dev/null 2>&1 || fail "ldd is not in the image, so the binary's libraries can't be checked"
  libs="$(ldd "${INSTALL_DIR}/godot" 2>&1 || true)"
  if [[ "${libs}" == *"not found"* ]]; then
    echo "${libs}" >&2
    fail "the Godot binary needs a library this image does not have"
  fi
}

verify_archive() { # <archive> <pinned hash>
  local archive="$1" expected="$2" actual
  [[ -s "${archive}" ]] || fail "the download is missing or empty"
  actual="$(sha512_of "${archive}")"
  if [[ "${actual}" != "${expected}" ]]; then
    fail "SHA-512 mismatch for $(basename "${archive}"): pinned ${expected}, downloaded ${actual}"
  fi
}

# Reads the one member out of the zip (never extracts by the archive's own paths) and installs it.
install_archive() { # <archive> <member> <godot version>
  local archive="$1" member="$2" wanted="$3" listing out rest
  listing="$(unzip -Z1 "${archive}")"
  [[ "${listing}" == "${member}" ]] || fail "the archive holds more or other than the one file ${member}"
  unzip -p "${archive}" "${member}" >"${TMP_DIR}/godot"
  [[ -s "${TMP_DIR}/godot" ]] || fail "the binary in the archive is empty"
  mkdir -p "${INSTALL_DIR}" "$(dirname "${LINK_PATH}")"
  INSTALLED=1
  install -m 0755 "${TMP_DIR}/godot" "${INSTALL_DIR}/godot"
  ln -sfn "${INSTALL_DIR}/godot" "${LINK_PATH}"
  out="$("${INSTALL_DIR}/godot" --headless --version)" || fail "the installed binary does not run"
  rest="${out#"${wanted}".stable.official.}"
  if [[ "${rest}" == "${out}" || ! "${rest}" =~ ^[0-9a-f]+$ ]]; then
    fail "the installed binary reports '${out}', not ${wanted}.stable.official.<commit>"
  fi
  check_libs
}

main() {
  local arch garch name expected url
  if [[ -z "${GODOT_VERSION}" ]]; then
    echo "install-godot: no Godot requested (GODOT_VERSION is empty)"
    return 0
  fi
  valid_version "${GODOT_VERSION}" || fail "GODOT_VERSION must be a stable release number such as 4.8 or 4.8.1, not '${GODOT_VERSION}'"
  arch="$(detect_arch)" || fail "can't tell the image's architecture"
  garch="$(godot_arch "${arch}")" || fail "Godot has no build for the architecture '${arch}' here (amd64 and arm64 only)"
  name="Godot_v${GODOT_VERSION}-stable_linux.${garch}.zip"
  expected="$(pin_lookup "${name}")"
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/install-godot.XXXXXX")"
  url="${BASE_URL}/${GODOT_VERSION}-stable/${name}"
  fetch_archive "${url}" "${TMP_DIR}/${name}" || fail "the download of ${url} failed"
  verify_archive "${TMP_DIR}/${name}" "${expected}"
  install_archive "${TMP_DIR}/${name}" "Godot_v${GODOT_VERSION}-stable_linux.${garch}" "${GODOT_VERSION}"
  DONE=1
  echo "install-godot: installed ${GODOT_VERSION}-stable (${garch}) at ${INSTALL_DIR}/godot"
}

run() {
  trap cleanup EXIT
  main
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  run
fi
