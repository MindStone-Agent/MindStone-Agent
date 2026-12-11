#!/usr/bin/env bash
# Mutation check for Pi session ids (#521): each part of the fix is undone in a copy of the tree, the copy is built,
# and scripts/smoke-pi-session-ids.sh must fail on the check named for that mutant. A mutant
# that leaves the smoke green, fails it only some other way, or doesn't build fails this check (a build failure is
# never a kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's gateway port (base+134), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-pi-session-ids-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Pi session ids mutation check (#521) =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-pi-session-ids.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Pi session ids smoke test passed.$" "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break) | replacement | a check that must fail (the start of its name)
# No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the repair isn't run after open|packages/mindstone-gateway/src/pi-session-tree-repair.ts|  repairPiSessionTreeInMemory(sessionManager);\n  return sessionManager;|  void repairPiSessionTreeInMemory;\n  return sessionManager;|a stuck session file loads again
earlier duplicates keep their id|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    entry.id = renamed;|    void renamed;|a stuck session file loads again
the cap's dropped ids aren't reserved|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    if (typeof id === "string" && id && !reserved.has(id)) {|    if (typeof id === "string" && id && reserved.has(id)) {|a capped session never hands out an id still in its file
a reserved id isn't counted as taken|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    return this.reserved.has(id);|    return this.reserved.size < 0;|a capped session never hands out an id still in its file
the turn path opens the session without the repair|packages/mindstone-gateway/src/pi-session-executor.ts|      const sessionManager = openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd));\n      // Turns the client took back|      const sessionManager = modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd);\n      // Turns the client took back|a gateway turn on a stuck conversation is answered
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  IFS='|' read -r name file find replace expected <<<"${line}"
  rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/"
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${WORK}/tree/${file}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
    echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if ! build; then echo "DOES NOT BUILD: ${name}"; tail -5 "${WORK}/build.log"; survivors+=("${name} (does not build)"); continue; fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif grep -qF "FAIL ${expected}" "${WORK}/smoke.log"; then
    echo "killed: ${name} (FAIL ${expected})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Pi session ids mutation check passed (${total} mutants)."
