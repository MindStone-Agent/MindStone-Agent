#!/usr/bin/env bash
# Mutation check for the doctor's env.local line (#641): each rule is broken in a copy of the tree, the copy is built,
# and scripts/smoke-doctor-env-local.sh must fail on the check named for that mutant (a failure on some other check, or
# a crash, does not count as a kill). Every mutant must build (one that doesn't compile is a failure of this check,
# never a kill). Two mutants break the loaders themselves (the bare CLI's and scripts/env.sh), so the checks of the
# rules docs/operations/ISOLATION.md states are shown able to fail too. The working tree is never changed: mutants are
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
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (its id: the smoke prints "FAIL <id>: ...") | file | text to find (exactly once; \n
# is a line break and {PIPE} is a "|", in both the text and its replacement) | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
never flags an unexported line|E1|packages/mindstone-core/src/doctor/env-local.ts|  return names.length ? { state: "unexported", path, names } : { state: "exported", path };|  return names.length < 0 ? { state: "unexported", path, names } : { state: "exported", path };
flags exported lines too|E3|packages/mindstone-core/src/doctor/env-local.ts|    if (ENV_LOCAL_EXPORTED.test(line)) continue;|    if (ENV_LOCAL_EXPORTED.test(line) && false) continue;
"export" with no space after it counts as exported|E1|packages/mindstone-core/src/doctor/env-local.ts|const ENV_LOCAL_EXPORTED = /^export\s/;|const ENV_LOCAL_EXPORTED = /^export/;
lines aren't trimmed, so an indented line is missed|E1|packages/mindstone-core/src/doctor/env-local.ts|    const line = rawLine.trim();|    const line = rawLine;
a name set twice is listed twice|E1|packages/mindstone-core/src/doctor/env-local.ts|    if (!names.includes(name)) names.push(name);|    names.push(name);
the value is shown with the name|E2|packages/mindstone-core/src/doctor/env-local.ts|    const name = match[1]!;|    const name = `${match[1]!}=${match[2]}`;
a missing env.local gets a line|E6|packages/mindstone-core/src/doctor/env-local.ts|    if (code === "ENOENT") return { state: "absent", path };|    if (code === "ENOENT") return { state: "exported", path };
the doctor reads env.local from another folder|E1|packages/mindstone-core/src/doctor/doctor.ts|    const envLocal = envLocalExportStatus(paths.runtimeDir);|    const envLocal = envLocalExportStatus(paths.dataDir);
an all-exported env.local gets no pass line|E5|packages/mindstone-core/src/doctor/doctor.ts|    } else if (envLocal.state === "exported") {|    } else if (envLocal.state === "exported" && false) {
the bare CLI lets env.local override the environment (a loader, not the doctor)|D3|packages/mindstone-cli/bin/mindstone.js|    if (process.env[key] !== undefined) continue;\n|
scripts/env.sh exports every assignment (a loader, not the doctor)|D1|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"|  set -a; source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local"; set +a
EOT

killed=0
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
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qE "^FAIL ${expect}: " "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [$(grep -m1 -E "^FAIL ${expect}: " "${WORK}/smoke.log" | cut -c1-160)]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish doctor-env-local "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "env.local doctor line mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "env.local doctor line mutation check passed: all ${killed} mutants killed by name."
