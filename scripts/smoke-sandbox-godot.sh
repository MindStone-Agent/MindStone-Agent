#!/usr/bin/env bash
set -euo pipefail

# The sandbox image with Godot (#443, #449). Needs Docker (a build and `docker run`, no Compose project is started).
# Runs on a Docker host, not in the laptop smoke list. What it shows, by leg (GODOT_SMOKE_LEGS picks, default all):
#   build      G1  the image builds with GODOT_VERSION, godot --headless --version is the pinned build, the link works,
#                  nothing is missing at load time, the archive is in no layer, the image still ends as uid 1000,
#                  and it has no java or keytool on its PATH
#   tamper     G2  the same build with one digit of this architecture's pin changed fails, naming both hashes
#   versions   G3  4.9, 4.8.1 (not pinned), 4.8-rc1, ../x, 4.8;touch /x, 04.8 each fail before any download
#   empty      G4  with no GODOT_VERSION the image equals the base revision's image (packages, environment, user, command,
#                  health check, every file) but for the two inert files under /opt/mindstone-sandbox/godot
#   run        G5  in a container with the compose sandbox's hardening and no network: import, --quit and GUT on a fresh
#                  copy of the fixture, git status clean after each, inside a time budget; then the reset path
#   negatives  G6  the verdicts FAIL where they must: no import, a failing test, a seeded parse error (in a script a scene
#                  loads, and in tests/ only)
#   idioms     G7  the GUT idioms an agent is likely to use pass on this Godot under this GUT
#   sandbox    G9  scripts/smoke-sandbox.sh still passes with the changed Dockerfile (long; a Docker host only)
# The hardening flags are read from deploy/docker/compose.yml (docker compose config), not copied.
# Parameters: GODOT_SMOKE_PROJECT (a name prefix for every image and container, default msgodot<pid>), GODOT_SMOKE_DIR (the
# folder to work in: a new folder is made inside it and removed afterwards, nothing else in it is touched; default
# MINDSTONE_SMOKE_BIND_DIR or HOME), GODOT_SMOKE_VERSION (default 4.8), GODOT_SMOKE_BASE_REV (the revision G4 compares
# with, default the merge base with origin/main), GODOT_SMOKE_LEGS. Run it on an arm64 host for the arm64 pin and on an
# x86_64 host for the x86_64 pin. Every image it builds is removed on exit.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/godot-checks.sh
source "${SCRIPT_DIR}/lib/godot-checks.sh"

PROJECT="${GODOT_SMOKE_PROJECT:-msgodot$$}"
VERSION="${GODOT_SMOKE_VERSION:-4.8}"
LEGS="${GODOT_SMOKE_LEGS:-build tamper versions empty run negatives idioms sandbox}"
PARENT="${GODOT_SMOKE_DIR:-${MINDSTONE_SMOKE_BIND_DIR:-${HOME}}}"
[[ -d "${PARENT}" ]] || { echo "FAIL: ${PARENT} is not a folder" >&2; exit 1; }
RUN_DIR="$(mktemp -d "${PARENT}/.${PROJECT}.XXXXXX")"
IMG="${PROJECT}-sandbox"
FAILED=0
leg() { [[ " ${LEGS} " == *" $1 "* ]]; }
record() { # <id> <what> <0 when it held>
  if [[ "$3" == "0" ]]; then echo "PASS: $1 $2"; else echo "FAIL: $1 $2" >&2; FAILED=1; fi
}
cleanup() {
  local rc=$?
  docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep "^${PROJECT}-" | while IFS= read -r i; do docker rmi -f "${i}" >/dev/null 2>&1 || true; done
  rm -rf "${RUN_DIR}"
  exit "${rc}"
}
trap cleanup EXIT
command -v docker >/dev/null 2>&1 || { echo "FAIL: Docker is needed" >&2; exit 1; }
echo "== Sandbox with Godot ${VERSION} smoke test (project ${PROJECT}, legs: ${LEGS}) =="

HOST_ARCH="$(docker version --format '{{.Server.Arch}}' 2>/dev/null || true)"
case "${HOST_ARCH}" in
  amd64) PIN_NAME="Godot_v${VERSION}-stable_linux.x86_64.zip" ;;
  arm64) PIN_NAME="Godot_v${VERSION}-stable_linux.arm64.zip" ;;
  *) echo "FAIL: the Docker server's architecture '${HOST_ARCH}' is neither amd64 nor arm64" >&2; exit 1 ;;
esac
echo "Docker server architecture: ${HOST_ARCH} (pin: ${PIN_NAME})"
if [[ "${VERSION}" == "4.8" ]]; then EXPECT_VERSION="4.8.stable.official.6b1d9928d"; else EXPECT_VERSION=""; fi

# --- The compose sandbox's hardening, as docker run flags ---
HARDEN=()
render_hardening() {
  local d="${RUN_DIR}/compose"
  mkdir -p "${d}"; cp "${PROJECT_ROOT}/deploy/docker/compose.yml" "${d}/compose.yml"
  : >"${d}/gateway.env"; : >"${d}/console.env"; : >"${d}/search.env"; : >"${d}/librechat.yaml"
  if docker compose version >/dev/null 2>&1; then
    (cd "${d}" && MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" docker compose -p "${PROJECT}" -f compose.yml config --format json) >"${d}/compose.json"
  else
    (cd "${d}" && MINDSTONE_BUILD_CONTEXT="${PROJECT_ROOT}" CONSOLE_BUILD_CONTEXT="${PROJECT_ROOT}" docker-compose -p "${PROJECT}" -f compose.yml config --format json) >"${d}/compose.json"
  fi
  while IFS= read -r -d '' a; do HARDEN+=("${a}"); done < <(node - "${d}/compose.json" <<'NODE'
const c = JSON.parse(require("fs").readFileSync(process.argv[2], "utf8"));
const s = c.services.sandbox;
const out = ["--init"];
if (s.read_only !== true) throw new Error("the compose sandbox is not read-only");
out.push("--read-only");
for (const cap of s.cap_drop ?? []) out.push("--cap-drop", cap);
for (const o of s.security_opt ?? []) out.push("--security-opt", o);
if (!s.user) throw new Error("the compose sandbox has no user");
out.push("--user", String(s.user), "--pids-limit", String(s.pids_limit), "--memory", String(s.mem_limit), "--cpus", String(s.cpus));
for (const t of s.tmpfs ?? []) out.push("--tmpfs", t);
if (!(s.tmpfs ?? []).some((t) => t.startsWith("/workspace:")) || !(s.tmpfs ?? []).some((t) => t.startsWith("/tmp:"))) throw new Error("the compose sandbox has no /workspace or /tmp tmpfs");
process.stdout.write(out.map((x) => x + "\0").join(""));
NODE
)
  [[ "${#HARDEN[@]}" -ge 12 ]] || { echo "FAIL: the hardening flags read from compose.yml are too few: ${HARDEN[*]}" >&2; exit 1; }
  echo "hardening from compose.yml: ${HARDEN[*]}"
}
# hrun <image> <args...>: a hardened, networkless container that reads its stdin.
hrun() { local image="$1"; shift; docker run --rm -i "${HARDEN[@]}" --network none -e HOME=/workspace "${image}" "$@"; }

# in_container <image> <source folder> <script file> <output prefix>: copies the folder into /workspace/pristine through
# stdin (no bind mount), runs the script there, and splits its @@BEGIN name / @@END sections into <prefix>.<name>.
in_container() {
  local image="$1" src="$2" script="$3" prefix="$4"
  tar -C "${src}" -c . | hrun "${image}" bash -c "mkdir -p /workspace/pristine && tar -x -C /workspace/pristine && cd /workspace && $(cat "${script}")" >"${prefix}.all" 2>"${prefix}.err" || true
  awk -v p="${prefix}" '/^@@BEGIN /{f=p "." $2; printf "" > f; next} /^@@END /{f=""; next} f!=""{print >> f}' "${prefix}.all"
}

# A fixture copy with the checkout's own files only (no stray .godot).
FIXTURE_COPY="${RUN_DIR}/fixture"
mkdir -p "${FIXTURE_COPY}"; cp -R "${PROJECT_ROOT}/scripts/fixtures/godot-fixture/." "${FIXTURE_COPY}/"; rm -rf "${FIXTURE_COPY}/.godot"

# --- build, G1 ---
build_ctx() { # <dir>: a build context holding only sandbox/ (the Dockerfile copies nothing else), from this checkout
  rm -rf "$1"; mkdir -p "$1"; cp -R "${PROJECT_ROOT}/sandbox" "$1/sandbox"
}
if leg build || leg run || leg negatives || leg idioms || leg empty; then
  echo "-- building ${IMG}:godot"
  if ! docker build -q -f "${PROJECT_ROOT}/sandbox/Dockerfile" --build-arg "GODOT_VERSION=${VERSION}" -t "${IMG}:godot" "${PROJECT_ROOT}" >"${RUN_DIR}/build.log" 2>&1; then
    tail -30 "${RUN_DIR}/build.log" >&2; echo "FAIL: G1 the image does not build with GODOT_VERSION=${VERSION}" >&2; exit 1
  fi
fi
if leg run || leg negatives || leg idioms; then render_hardening; fi

if leg build; then
  s=0
  v="$(docker run --rm --entrypoint godot "${IMG}:godot" --headless --version 2>&1 | tail -1)" || s=1
  if [[ -n "${EXPECT_VERSION}" ]]; then [[ "${v}" == "${EXPECT_VERSION}" ]] || { echo "  godot --headless --version: '${v}', not ${EXPECT_VERSION}"; s=1; }
  else [[ "${v}" == "${VERSION}.stable.official."* ]] || { echo "  godot --version: '${v}'"; s=1; }; fi
  record G1 "godot --headless --version is the pinned build (${v})" "${s}"
  s=0
  out="$(docker run --rm --entrypoint bash "${IMG}:godot" -c 'command -v godot; readlink -f /usr/local/bin/godot; ls -l /opt/godot/godot | cut -c1-10; ldd /opt/godot/godot | grep -c "not found" || true; find / -xdev -name "Godot_v*" 2>/dev/null | wc -l' 2>&1)" || s=1
  [[ "$(printf '%s\n' "${out}" | sed -n 1p)" == "/usr/local/bin/godot" ]] || { echo "  godot is not at /usr/local/bin/godot: ${out}"; s=1; }
  [[ "$(printf '%s\n' "${out}" | sed -n 2p)" == "/opt/godot/godot" ]] || { echo "  the link does not resolve to /opt/godot/godot"; s=1; }
  [[ "$(printf '%s\n' "${out}" | sed -n 3p)" == "-rwxr-xr-x" ]] || { echo "  /opt/godot/godot is not 0755"; s=1; }
  [[ "$(printf '%s\n' "${out}" | sed -n 4p)" == "0" ]] || { echo "  ldd reports a library not found"; s=1; }
  [[ "$(printf '%s\n' "${out}" | sed -n 5p)" == "0" ]] || { echo "  an archive named Godot_v* is left in the image"; s=1; }
  hist="$(docker history --no-trunc --format '{{.CreatedBy}}' "${IMG}:godot")"
  [[ "${hist}" != *".zip"* ]] || { echo "  an archive name is in the image's history"; s=1; }
  [[ "$(docker inspect --format '{{.Config.User}}' "${IMG}:godot")" == "1000:1000" ]] || { echo "  the image does not end as 1000:1000"; s=1; }
  record G1 "the link resolves, nothing is missing at load time, no archive is left, the image ends as 1000:1000" "${s}"
  # SANDBOX.md says the sandbox image has no Java (Godot's first editor start can run keytool when JAVA_HOME is set).
  s=0
  out="$(docker run --rm --entrypoint bash "${IMG}:godot" -c 'command -v java keytool || echo none' 2>&1)" || s=1
  [[ "${out}" == "none" ]] || { echo "  java or keytool is in the Godot image: ${out}"; s=1; }
  record G1 "the Godot image has no java and no keytool on its PATH" "${s}"
fi

# --- tamper, G2 ---
if leg tamper; then
  ctx="${RUN_DIR}/ctx-tamper"; build_ctx "${ctx}"
  python3 -I - "${ctx}/sandbox/godot-sha512.txt" "${PIN_NAME}" <<'PY'
import sys
path, name = sys.argv[1], sys.argv[2]
lines = open(path).read().split("\n")
out, hit = [], 0
for l in lines:
    if l.endswith("  " + name) and not l.startswith("#"):
        h = l[:128]
        l = ("1" if h[0] != "1" else "2") + l[1:]
        hit += 1
    out.append(l)
assert hit == 1, hit
open(path, "w").write("\n".join(out))
PY
  s=0
  if docker build --no-cache -f "${ctx}/sandbox/Dockerfile" --build-arg "GODOT_VERSION=${VERSION}" -t "${IMG}:tamper" "${ctx}" >"${RUN_DIR}/tamper.log" 2>&1; then echo "  the build with a changed pin succeeded"; s=1; fi
  grep -q "SHA-512 mismatch for ${PIN_NAME}" "${RUN_DIR}/tamper.log" || { echo "  the failure does not name the mismatch"; s=1; }
  grep -q "pinned " "${RUN_DIR}/tamper.log" && grep -q "downloaded " "${RUN_DIR}/tamper.log" || { echo "  the failure does not print both hashes"; s=1; }
  [[ -z "$(docker images -q "${IMG}:tamper")" ]] || { echo "  an image was tagged"; s=1; }
  record G2 "a build with one digit of this architecture's pin changed fails, naming both hashes, and tags nothing" "${s}"
fi

# --- versions, G3 ---
if leg versions; then
  ctx="${RUN_DIR}/ctx-versions"; build_ctx "${ctx}"
  s=0
  for v in "4.9" "4.8.1" "4.8-rc1" "../x" "4.8;touch /x" "04.8" "4.8 "; do
    # --network none: a refusal that comes before any download is shown by the build having no network at all. The steps
    # before the Godot block come from the cache of the build leg, which runs first.
    if docker build --network none -f "${ctx}/sandbox/Dockerfile" --build-arg "GODOT_VERSION=${v}" -t "${IMG}:bad" "${ctx}" >"${RUN_DIR}/ver.log" 2>&1; then echo "  version '${v}' built"; s=1; continue; fi
    case "${v}" in
      "4.9" | "4.8.1") grep -q "is not pinned" "${RUN_DIR}/ver.log" || { echo "  '${v}' was not refused as unpinned"; s=1; } ;;
      *) grep -q "GODOT_VERSION must be a stable release number" "${RUN_DIR}/ver.log" || { echo "  '${v}' was not refused as a bad version"; s=1; } ;;
    esac
    grep -q "install-godot: installed" "${RUN_DIR}/ver.log" && { echo "  '${v}' installed something"; s=1; }
  done
  [[ -z "$(docker images -q "${IMG}:bad")" ]] || { echo "  an image was tagged for a bad version"; s=1; }
  record G3 "4.9, 4.8.1, 4.8-rc1, ../x, 4.8;touch /x, 04.8 and a padded version each fail the build with the right message" "${s}"
fi

# --- empty, G4 ---
snapshot() { # <image> <outfile>: everything that could differ, one line each
  docker run --rm --entrypoint bash "$1" -c '
    dpkg -l | awk "/^ii/{print \$2, \$3}" | sort
    echo "== env"; env | grep -v "^HOSTNAME=\|^HOME=\|^PWD=\|^SHLVL=\|^_=" | sort
    echo "== dirs"; find / -xdev \( -path /proc -o -path /sys -o -path /dev \) -prune -o -type d -printf "%p %m %u:%g\n" | sort
    echo "== files"; find / -xdev \( -path /proc -o -path /sys -o -path /dev \) -prune -o ! -type d -printf "%p %y %m %u:%g %s %l\n" | sort
  ' >"$2" 2>&1
}
if leg empty; then
  base_rev="${GODOT_SMOKE_BASE_REV:-$(git -C "${PROJECT_ROOT}" merge-base HEAD origin/main)}"
  bctx="${RUN_DIR}/ctx-base"; rm -rf "${bctx}"; mkdir -p "${bctx}/sandbox"
  git -C "${PROJECT_ROOT}" show "${base_rev}:sandbox/Dockerfile" >"${bctx}/sandbox/Dockerfile"
  git -C "${PROJECT_ROOT}" show "${base_rev}:sandbox/server.mjs" >"${bctx}/sandbox/server.mjs"
  docker build -q -f "${bctx}/sandbox/Dockerfile" -t "${IMG}:base" "${bctx}" >"${RUN_DIR}/base.log" 2>&1 || { tail -20 "${RUN_DIR}/base.log" >&2; echo "FAIL: G4 the base revision's image does not build" >&2; exit 1; }
  docker build -q -f "${PROJECT_ROOT}/sandbox/Dockerfile" -t "${IMG}:empty" "${PROJECT_ROOT}" >"${RUN_DIR}/empty.log" 2>&1 || { tail -20 "${RUN_DIR}/empty.log" >&2; echo "FAIL: G4 the image does not build with no GODOT_VERSION" >&2; exit 1; }
  snapshot "${IMG}:base" "${RUN_DIR}/snap-base.txt"; snapshot "${IMG}:empty" "${RUN_DIR}/snap-empty.txt"
  s=0
  [[ -s "${RUN_DIR}/snap-base.txt" && "$(wc -l <"${RUN_DIR}/snap-base.txt")" -gt 100 ]] || { echo "  the snapshot of the base image is too small to mean anything"; s=1; }
  diff "${RUN_DIR}/snap-base.txt" "${RUN_DIR}/snap-empty.txt" >"${RUN_DIR}/snap.diff" || true
  extra="$(grep -E '^[<>]' "${RUN_DIR}/snap.diff" | grep -vE '^> /opt/mindstone-sandbox/godot( |/)' || true)"
  [[ -z "${extra}" ]] || { echo "  the empty-arg image differs from the base beyond /opt/mindstone-sandbox/godot:"; printf '%s\n' "${extra}" | head -10; s=1; }
  grep -qE '^> /opt/mindstone-sandbox/godot/install-godot.sh ' "${RUN_DIR}/snap.diff" && grep -qE '^> /opt/mindstone-sandbox/godot/godot-sha512.txt ' "${RUN_DIR}/snap.diff" || { echo "  the two inert files are not what differs"; s=1; }
  # The fields that matter, not the whole config: a builder that is not BuildKit records other fields (such as the parent image).
  cfg='{{json .Config.Env}} {{json .Config.User}} {{json .Config.Cmd}} {{json .Config.Entrypoint}} {{json .Config.WorkingDir}} {{json .Config.Healthcheck}} {{json .Config.ExposedPorts}}'
  ib="$(docker inspect --format "${cfg}" "${IMG}:base")"; ie="$(docker inspect --format "${cfg}" "${IMG}:empty")"
  [[ -n "${ib}" && "${ib}" == "${ie}" ]] || { echo "  the image config differs (env, user, command, entrypoint, workdir, health check, ports): ${ib} <> ${ie}"; s=1; }
  [[ -z "$(docker run --rm --entrypoint bash "${IMG}:empty" -c 'command -v godot || true')" ]] || { echo "  godot is in the empty-arg image"; s=1; }
  sb="$(docker image inspect --format '{{.Size}}' "${IMG}:base")"; se="$(docker image inspect --format '{{.Size}}' "${IMG}:empty")"
  sg="$(docker image inspect --format '{{.Size}}' "${IMG}:godot" 2>/dev/null || echo 0)"
  [[ $((se - sb)) -lt 100000 ]] || { echo "  the empty-arg image is $((se - sb)) bytes larger than the base"; s=1; }
  record G4 "with no GODOT_VERSION the image equals the base revision's but for the two inert files (packages, environment, config, every file)" "${s}"
  if [[ "${sg}" != "0" ]]; then
    s=0; d=$((sg - se)); [[ "${d}" -gt 100000000 && "${d}" -lt 220000000 ]] || { echo "  the Godot image is ${d} bytes larger than the empty one"; s=1; }
    record G1 "the Godot image is about the binary's size larger than the empty-arg image (${d} bytes)" "${s}"
  fi
fi

# --- run, G5 ---
read -r -d '' G5_SCRIPT <<'EOS' || true
set -u
cp -a pristine project && cd project
section() { echo "@@BEGIN $1"; }
endsec() { echo "@@END $1"; }
T0=$(date +%s)
section tool; command -v godot; godot --version; endsec tool
git init -q . >/dev/null 2>&1
git -c user.name=t -c user.email=t@t add -A && git -c user.name=t -c user.email=t@t commit -q -m fixture
section import; timeout 240 godot --headless --path . --import 2>&1; echo "rc=$?" >/tmp/import.rc; endsec import
section import_rc; cat /tmp/import.rc; endsec import_rc
section status1; git status --porcelain; endsec status1
section quit; timeout 120 godot --headless --path . --quit 2>&1; echo "rc=$?" >/tmp/quit.rc; endsec quit
section quit_rc; cat /tmp/quit.rc; endsec quit_rc
section status2; git status --porcelain; endsec status2
T1=$(date +%s)
section gut; timeout 180 godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors 2>&1; echo "rc=$?" >/tmp/gut.rc; endsec gut
T2=$(date +%s)
section gut_rc; cat /tmp/gut.rc; endsec gut_rc
section gut_time; echo $((T2 - T1)); endsec gut_time
section status3; git status --porcelain; endsec status3
git checkout -q -- . && git clean -fdxq
section reset_state; ls -a | tr '\n' ' '; echo; test -d .godot && echo HAS_GODOT_DIR; endsec reset_state
timeout 240 godot --headless --path . --import >/tmp/import2.log 2>&1
section gut2; timeout 180 godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors 2>&1; echo "rc=$?" >/tmp/gut2.rc; endsec gut2
section gut2_rc; cat /tmp/gut2.rc; endsec gut2_rc
section status4; git status --porcelain; endsec status4
EOS
printf '%s\n' "${G5_SCRIPT}" >"${RUN_DIR}/g5.sh"
if leg run; then
  echo "-- G5: the fixture in the hardened container"
  in_container "${IMG}:godot" "${FIXTURE_COPY}" "${RUN_DIR}/g5.sh" "${RUN_DIR}/g5"
  s=0
  [[ "$(sed -n 1p "${RUN_DIR}/g5.tool")" == "/usr/local/bin/godot" ]] || { echo "  command -v godot did not print /usr/local/bin/godot (see ${RUN_DIR}/g5.err)"; s=1; }
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g5.import_rc")" == "rc=0" ]] || { echo "  import did not exit 0"; s=1; }
  godot_error_lines "${RUN_DIR}/g5.import" >/dev/null || { echo "  import printed error lines"; s=1; }
  ! grep -qE '^WARNING' "${RUN_DIR}/g5.import" || { echo "  import printed a WARNING"; s=1; }
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g5.quit_rc")" == "rc=0" ]] || { echo "  --quit did not exit 0"; s=1; }
  godot_error_lines "${RUN_DIR}/g5.quit" >/dev/null || { echo "  --quit printed error lines"; s=1; }
  for st in status1 status2 status3; do [[ ! -s "${RUN_DIR}/g5.${st}" ]] || { echo "  git status was not clean after ${st}: $(head -3 "${RUN_DIR}/g5.${st}" | tr '\n' ' ')"; s=1; }; done
  record G5 "import and --quit exit 0 with no error or warning lines; git status is clean after each, with no network" "${s}"
  s=0
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g5.gut_rc")" == "rc=0" ]] || { echo "  GUT did not exit 0"; s=1; }
  why="$(godot_gut_verdict "${RUN_DIR}/g5.gut" 1 test_collect_emits_collected)" || { echo "  GUT's output: ${why}"; s=1; }
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g5.gut_time")" -lt 120 ]] || { echo "  GUT took $(cat "${RUN_DIR}/g5.gut_time") seconds"; s=1; }
  [[ ! -s "${RUN_DIR}/g5.status3" ]] || { echo "  GUT left the tree changed"; s=1; }
  record G5 "GUT on the fresh, imported copy exits 0, and its output (not the exit code) shows Tests = Passing Tests >= 1, All tests passed, the test's name, no error line, in under 120 s" "${s}"
  s=0
  [[ "$(cat "${RUN_DIR}/g5.reset_state")" != *HAS_GODOT_DIR* ]] || { echo "  git clean -fdx left .godot"; s=1; }
  why="$(godot_gut_verdict "${RUN_DIR}/g5.gut2" 1 test_collect_emits_collected)" || { echo "  GUT after the reset: ${why}"; s=1; }
  [[ ! -s "${RUN_DIR}/g5.status4" ]] || { echo "  the tree is changed after the reset path"; s=1; }
  record G5 "git checkout -- . && git clean -fdx, a new import and GUT again give the same pass and a clean tree" "${s}"
fi

# --- negatives, G6 ---
read -r -d '' G6_SCRIPT <<'EOS' || true
set -u
section() { echo "@@BEGIN $1"; }
endsec() { echo "@@END $1"; }
mk() { cp -a pristine "$1"; (cd "$1" && git init -q . >/dev/null 2>&1); }
imp() { (cd "$1" && timeout 240 godot --headless --path . --import >"/tmp/$1.import" 2>&1; echo "rc=$?" >"/tmp/$1.import.rc"); }
gut() { (cd "$1" && timeout 180 godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors 2>&1; echo "rc=$?" >"/tmp/$1.gut.rc"); }
quit() { (cd "$1" && timeout 120 godot --headless --path . --quit 2>&1; echo "rc=$?" >"/tmp/$1.quit.rc"); }
# a: no import at all
mk a; section a_gut; gut a; endsec a_gut; section a_rc; cat /tmp/a.gut.rc; endsec a_rc
# b: a failing assertion
mk b; imp b; sed -i 's/assert_signal_emitted(/assert_signal_not_emitted(/' b/tests/test_collectible.gd
section b_gut; gut b; endsec b_gut; section b_rc; cat /tmp/b.gut.rc; endsec b_rc
# c: a parse error in a script the main scene loads, found by import and by --quit
mk c; printf 'var broken := \n' >>c/scripts/main.gd; imp c; section c_import; cat /tmp/c.import; endsec c_import; section c_import_rc; cat /tmp/c.import.rc; endsec c_import_rc
section c_quit; quit c; endsec c_quit; section c_quit_rc; cat /tmp/c.quit.rc; endsec c_quit_rc
# d: a parse error only in tests/ (--quit does not load it, GUT does)
mk d; imp d; printf 'extends GutTest\nvar broken := \n' >d/tests/test_broken.gd
section d_quit; quit d; endsec d_quit; section d_gut; gut d; endsec d_gut; section d_rc; cat /tmp/d.gut.rc; endsec d_rc
EOS
printf '%s\n' "${G6_SCRIPT}" >"${RUN_DIR}/g6.sh"
if leg negatives; then
  echo "-- G6: negative controls"
  in_container "${IMG}:godot" "${FIXTURE_COPY}" "${RUN_DIR}/g6.sh" "${RUN_DIR}/g6"
  s=0
  grep -q 'class_names have not been imported' "${RUN_DIR}/g6.a_gut" || { echo "  a fresh copy with no import did not print the class_names message"; s=1; }
  godot_gut_verdict "${RUN_DIR}/g6.a_gut" 1 test_collect_emits_collected >/dev/null && { echo "  the verdict passed a run that ran no tests"; s=1; }
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g6.a_rc")" == "rc=0" ]] || echo "  note: GUT with no import exited $(cat "${RUN_DIR}/g6.a_rc"), not 0 (the skill says the exit code is not the verdict)"
  record G6 "a fresh copy with no import: GUT says to import, and the verdict FAILs" "${s}"
  s=0
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g6.b_rc")" == "rc=1" ]] || { echo "  a failing test did not exit 1: $(cat "${RUN_DIR}/g6.b_rc")"; s=1; }
  grep -qE '^Failing Tests  *1' "${RUN_DIR}/g6.b_gut" || { echo "  no 'Failing Tests 1'"; s=1; }
  godot_gut_verdict "${RUN_DIR}/g6.b_gut" 1 test_collect_emits_collected >/dev/null && { echo "  the verdict passed a failing run"; s=1; }
  record G6 "a failing assertion exits 1 with Failing Tests 1, and the verdict FAILs" "${s}"
  s=0
  for part in c_import c_quit; do
    godot_error_lines "${RUN_DIR}/g6.${part}" >/dev/null && { echo "  ${part}: a seeded parse error in scripts/main.gd printed no error line"; s=1; }
    grep -q 'SCRIPT ERROR' "${RUN_DIR}/g6.${part}" || { echo "  ${part}: no SCRIPT ERROR"; s=1; }
  done
  [[ "$(tr -d ' \n' <"${RUN_DIR}/g6.c_quit_rc")" == "rc=0" ]] || { echo "  note: --quit with a parse error exited $(cat "${RUN_DIR}/g6.c_quit_rc"), not 0"; }
  record G6 "a seeded parse error in scripts/main.gd shows as SCRIPT ERROR from --import and from --quit (their exit codes do not say so)" "${s}"
  s=0
  godot_error_lines "${RUN_DIR}/g6.d_quit" >/dev/null || { echo "  --quit saw the parse error that is only in tests/"; s=1; }
  godot_gut_verdict "${RUN_DIR}/g6.d_gut" 1 test_collect_emits_collected >/dev/null && { echo "  the verdict passed a GUT run with a parse error in a test script"; s=1; }
  record G6 "a parse error only in tests/ is invisible to --quit and makes the GUT verdict FAIL" "${s}"
fi

# --- idioms, G7 ---
read -r -d '' G7_SCRIPT <<'EOS' || true
set -u
cp -a pristine project && cd project
timeout 240 godot --headless --path . --import >/tmp/import.log 2>&1
echo "@@BEGIN gut"; timeout 180 godot --headless --path . -s addons/gut/gut_cmdln.gd -gexit -gdisable_colors 2>&1; echo "@@END gut"
EOS
printf '%s\n' "${G7_SCRIPT}" >"${RUN_DIR}/g7.sh"
if leg idioms; then
  echo "-- G7: GUT idioms"
  IDIOMS="${RUN_DIR}/idioms"; rm -rf "${IDIOMS}"; mkdir -p "${IDIOMS}"; cp -R "${FIXTURE_COPY}/." "${IDIOMS}/"
  cp "${PROJECT_ROOT}/scripts/fixtures/godot-idioms/test_idioms.gd" "${IDIOMS}/tests/test_idioms.gd"
  in_container "${IMG}:godot" "${IDIOMS}" "${RUN_DIR}/g7.sh" "${RUN_DIR}/g7"
  s=0
  why="$(godot_gut_verdict "${RUN_DIR}/g7.gut" 9 test_signal_with_parameters test_double_with_a_stubbed_return test_wait_for_signal test_parameterised test_scene_instance)" || { echo "  ${why}"; s=1; }
  record G7 "watch_signals, add_child_autofree, autofree, double with a stub, await wait_process_frames, wait_for_signal, a parameterised test and an inner class all pass on Godot ${VERSION} under GUT 9.7.1" "${s}"
fi

# --- sandbox, G9 ---
if leg sandbox; then
  echo "-- G9: scripts/smoke-sandbox.sh"
  s=0
  (cd "${PROJECT_ROOT}" && ./scripts/smoke-sandbox.sh </dev/null) >"${RUN_DIR}/sandbox.log" 2>&1 || s=1
  tail -3 "${RUN_DIR}/sandbox.log"
  record G9 "scripts/smoke-sandbox.sh passes with the changed Dockerfile and no Godot" "${s}"
fi

if [[ "${FAILED}" != "0" ]]; then echo "FAIL: sandbox godot smoke test" >&2; exit 1; fi
echo "PASS: sandbox godot smoke test"
