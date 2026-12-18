#!/usr/bin/env bash
# Mutation check for the doctor's env.local lines (#641): each rule is broken in a copy of the tree, the copy is built,
# and scripts/smoke-doctor-env-local.sh must fail on the check named for that mutant. A kill needs three things: the
# named "FAIL <id>:" line, no "CRASH ..." line (a doctor run that gave no report, or a smoke that stopped early), and the
# smoke's own last line ("env.local doctor smoke failed: ..."). A failure on some other check, a crash or a smoke cut
# short is never a kill. Every mutant must build (one that doesn't compile is a failure of this check, never a kill).
#
# Five mutants break the loaders themselves (the bare CLI's bin/mindstone.js and scripts/env.sh), so the checks of the
# rules docs/operations/ISOLATION.md states are shown able to fail too. One mutant, whose expected id is "crash", makes
# the doctor throw: the suite passes only if that run is counted as a crash and not a kill, though its log also holds a
# FAIL E1 line (the proof that a crash is never counted as a kill). The working tree is never changed: mutants are
# built in a temporary copy that links node_modules and vendor. Binds the smoke's port (base+146), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-doctor-env-local-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== env.local doctor line mutation check =="

rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 SMOKE_KEEP_GOING=1 ./scripts/smoke-doctor-env-local.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^env.local doctor smoke passed" "${WORK}/smoke.log"
}
# How a failing run ended: "crash" (a CRASH line, or no last line), else "killed" when the named check failed.
verdict() {
  local expect="$1"
  if grep -q '^CRASH ' "${WORK}/smoke.log" || ! grep -q '^env.local doctor smoke failed: ' "${WORK}/smoke.log"; then echo crash; return; fi
  if grep -qE "^FAIL ${expect}: " "${WORK}/smoke.log"; then echo killed; else echo other; fi
}
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -E '^(FAIL|CRASH)' "${WORK}/smoke.log" | head; tail -5 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (its id: the smoke prints "FAIL <id>: ..."; "crash": must be counted as a crash) |
# file | text to find (exactly once; \n is a line break and {PIPE} is a "|", in both the text and its replacement) |
# replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
never flags an unexported line|E1|packages/mindstone-core/src/doctor/env-local.ts|          unexported.push(bash[1]!);|          void unexported;
flags exported lines too|E3|packages/mindstone-core/src/doctor/env-local.ts|      } else if (rest && !rest.startsWith("#") && !ENV_LOCAL_EXPORTED.test(rest)) {|      } else if (rest && !rest.startsWith("#")) {
"export" with no space after it counts as exported|E1|packages/mindstone-core/src/doctor/env-local.ts|const ENV_LOCAL_EXPORTED = /^export[ \t]/;|const ENV_LOCAL_EXPORTED = /^export/;
the line-at-a-time parser comes back (every line starts a command)|E10|packages/mindstone-core/src/doctor/env-local.ts|    const commandStarts = open === undefined && !continued;|    const commandStarts = true;
backslash escapes are ignored inside double quotes|E10|packages/mindstone-core/src/doctor/env-local.ts|        if (ch === "\\") at += 1;\n        else if (ch === (open === '"' ? '"' : "'")) open = undefined;|        if (false) at += 1;\n        else if (ch === (open === '"' ? '"' : "'")) open = undefined;
backslash escapes are honored inside single quotes|E1|packages/mindstone-core/src/doctor/env-local.ts|      if (open === "'") {\n        if (ch === "'") open = undefined;|      if (open === "'") {\n        if (ch === "\\") at += 1;\n        else if (ch === "'") open = undefined;
comments aren't recognized (an apostrophe in one opens a quote)|E1|packages/mindstone-core/src/doctor/env-local.ts|      if (ch === "#" && wordStart) break;\n|
leading spaces and tabs aren't skipped|E1|packages/mindstone-core/src/doctor/env-local.ts|      const rest = raw.replace(/^[ \t]+/, "");|      const rest = raw;
JavaScript white space is skipped as bash's (a BOM, a no-break space)|E12|packages/mindstone-core/src/doctor/env-local.ts|      const rest = raw.replace(/^[ \t]+/, "");|      const rest = raw.replace(/^\s+/, "");
a no-break space or form feed after export is accepted|E12|packages/mindstone-core/src/doctor/env-local.ts|(afterExport && NOT_A_BASH_SPACE.test(afterExport[1]!))|(afterExport && false)
CRLF lines lose their carriage return before bash's view|E8|packages/mindstone-core/src/doctor/env-local.ts|  const lines = text.split(|  const lines = text.replaceAll(String.fromCharCode(13), "").split(
a name set twice is listed twice|E1|packages/mindstone-core/src/doctor/env-local.ts| && !seen.has(bash[1]!)) {|) {
the value is shown with the name|E2|packages/mindstone-core/src/doctor/env-local.ts|          unexported.push(bash[1]!);|          unexported.push(`${bash[1]!}${raw.slice(raw.indexOf("="))}`);
a missing env.local gets a line|E6|packages/mindstone-core/src/doctor/env-local.ts|    if (code === "ENOENT") return { state: "absent", path };|    if (code === "ENOENT") return { state: "read", path, unexported: [], badSpaceLines: [] };
env.local is opened blocking (a FIFO hangs the doctor)|E11|packages/mindstone-core/src/doctor/env-local.ts|    fd = openSync(path, constants.O_RDONLY {PIPE} (constants.O_NONBLOCK ?? 0));|    fd = openSync(path, constants.O_RDONLY);
a file that isn't regular is read anyway|E11|packages/mindstone-core/src/doctor/env-local.ts|    if (!fstatSync(fd).isFile()) return { state: "unreadable", path, code: "not a regular file" };\n|
the doctor crashes (crash proof: never a kill)|crash|packages/mindstone-core/src/doctor/env-local.ts|  const path = join(runtimeDir, "env.local");\n  let fd: number;|  const path = join(runtimeDir, "env.local");\n  if (path) throw new Error("mutation: the doctor crashes");\n  let fd: number;
the doctor reads env.local from another folder|E1|packages/mindstone-core/src/doctor/doctor.ts|    const envLocal = envLocalExportStatus(paths.runtimeDir);|    const envLocal = envLocalExportStatus(paths.dataDir);
an all-exported env.local gets no pass line|E5|packages/mindstone-core/src/doctor/doctor.ts|    } else if (envLocal.state === "read") {|    } else if (envLocal.state === "read" && false) {
an env.local that can't be read gets no line|E11|packages/mindstone-core/src/doctor/doctor.ts|    } else if (envLocal.state === "unreadable") {|    } else if (envLocal.state === "unreadable" && envLocal.code === "never") {
the line-number warning isn't shown|E12|packages/mindstone-core/src/doctor/doctor.ts|    if (envLocal.state === "read" && envLocal.badSpaceLines.length > 0) {|    if (envLocal.state === "read" && envLocal.badSpaceLines.length > 99) {
the bare CLI lets env.local override the environment (a loader, not the doctor)|D3|packages/mindstone-cli/bin/mindstone.js|    if (process.env[key] !== undefined) continue;\n|
the bare CLI doesn't give MINDSTONE_AGENT_GATEWAY_HOST a default first (a loader)|D4|packages/mindstone-cli/bin/mindstone.js|  setDefault("MINDSTONE_AGENT_GATEWAY_HOST", "127.0.0.1");\n|
the bare CLI keeps the terminal's hosted provider keys (a loader)|D5|packages/mindstone-cli/bin/mindstone.js|      delete process.env[name];|      void name;
scripts/env.sh exports every assignment (a loader, not the doctor)|D1|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"|  set -a; source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"; set +a
EOT

killed=0
crash_proofs=0
dist_dirty=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  restore
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  # A mutant of TypeScript is built; any other (the bin, env.sh) runs on a clean build, made again after a built mutant.
  if [[ "${file}" == *.ts || "${dist_dirty}" == "1" ]]; then
    if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
    dist_dirty=0
    [[ "${file}" == *.ts ]] && dist_dirty=1
  fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
    continue
  fi
  result="$(verdict "${expect}")"
  if [[ "${expect}" == "crash" ]]; then
    if [[ "${result}" == "crash" ]]; then
      crash_proofs=$((crash_proofs + 1))
      echo "crash proof: ${name}: counted as a crash, not a kill [$(grep -m1 '^CRASH ' "${WORK}/smoke.log" | cut -c1-120)] (its log also has a FAIL E1 line: $(grep -qE '^FAIL E1: ' "${WORK}/smoke.log" && echo yes || echo no))"
    else
      survived+=("${name} (should be counted as a crash, was: ${result})")
      echo "CRASH PROOF FAILED: ${name}: ${result}"
    fi
  elif [[ "${result}" == "killed" ]]; then
    killed=$((killed + 1))
    echo "killed: ${name} [$(grep -m1 -E "^FAIL ${expect}: " "${WORK}/smoke.log" | cut -c1-160)]"
  elif [[ "${result}" == "crash" ]]; then
    survived+=("${name} (crashed: a crash is never a kill)")
    echo "NOT KILLED (crashed): ${name}: $(grep -m1 -E '^CRASH ' "${WORK}/smoke.log" | cut -c1-160)"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish doctor-env-local "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${crash_proofs} -ne 1 ]]; then
  echo "env.local doctor line mutation check failed: ${killed} killed, ${crash_proofs} crash proof(s), ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "env.local doctor line mutation check passed: all ${killed} mutants killed by name, and the crash proof was counted as a crash."
