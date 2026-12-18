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
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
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

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
# A check line is "ok <name>" or "FAIL <name>"; the setup lines are extra and don't count.
count_checks() { grep -E "^(ok|FAIL) " "$1" | grep -vE "^FAIL setup" | wc -l | tr -d ' '; }
anchors_only || CHECKS="$(count_checks "${WORK}/smoke.log")"
anchors_only || echo "unmutated copy: smoke passes (${CHECKS} checks)"

# name | file | text to find (exactly once; \n is a line break) | replacement | a check that must fail (the start of its name)
# No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the repair isn't run after open|packages/mindstone-gateway/src/pi-session-tree-repair.ts|  repairPiSessionTreeInMemory(sessionManager);\n  return sessionManager;|  void repairPiSessionTreeInMemory;\n  return sessionManager;|a stuck session file loads again
earlier duplicates keep their id|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    entry.id = renamed;|    void renamed;|a stuck session file loads again
the cap's dropped ids aren't reserved|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    if (typeof id === "string" && id && !reserved.has(id)) {|    if (typeof id === "string" && id && reserved.has(id)) {|a capped session never hands out an id still in its file
a reserved id isn't counted as taken|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    return this.reserved.has(id);|    return this.reserved.size < 0;|a capped session never hands out an id still in its file
the turn path opens the session without the repair|packages/mindstone-gateway/src/pi-session-executor.ts|      const sessionManager = openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd));\n      // Turns the client took back|      const sessionManager = modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd);\n      // Turns the client took back|a gateway turn on a stuck conversation is answered
label, compaction and branch summary references aren't rewritten|packages/mindstone-gateway/src/pi-session-tree-repair.ts|  for (const [entry, target] of resolvedReference) entry[REFERENCE_FIELDS[entry.type]!] = target.id;|  void resolvedReference;|a label and a compaction naming a duplicated id resolve to the entry they meant
a renamed duplicate's name differs between loads|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    let renamed = `${entry.id}~dup${n}`;|    let renamed = `${entry.id}~dup${n}r${Math.random().toString(36).slice(2, 6)}`;|renames are the same on every load
the last pass (parents before children) is skipped|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    if (parentId !== null && !earlier.has(parentId)) {|    if (parentId !== null && earlier.size < 0) {|a crafted file naming a renamed duplicate's id before that entry loads
each duplicate's numbering starts again at 1|packages/mindstone-gateway/src/pi-session-tree-repair.ts|    let n = nextSuffix.get(entry.id) ?? 1;|    let n = 1;|one id repeated 20,000 times loads in under 2 seconds
the stopped reply opens the session without the repair|packages/mindstone-gateway/src/pi-session-executor.ts|kept = keepStoppedPiSessionReply(openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd)), stopped.cutCallText);|kept = keepStoppedPiSessionReply(modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd), stopped.cutCallText);|a reply stopped part way on a stuck conversation is kept
the compaction opens the session without the repair|packages/mindstone-gateway/src/pi-session-executor.ts|      const sessionManager = openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd));\n      const resumeCap = capPiSessionManagerOnLoad(|      const sessionManager = modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd);\n      const resumeCap = capPiSessionManagerOnLoad(|the gateway's compaction on a stuck conversation completes
the rewind undo reopens the session without the repair|packages/mindstone-gateway/src/pi-session-executor.ts|() => openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd)));|() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd));|every Pi session open in the packages goes through the repair
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  IFS='|' read -r name file find replace expected <<<"${line}"
  # MUTANT_ONLY=<text>[;<text>...]: run only the mutants whose name contains one of them.
  if ! anchors_only && [[ -n "${MUTANT_ONLY:-}" ]]; then
    wanted=0
    IFS=';' read -r -a parts <<<"${MUTANT_ONLY}"
    for part in "${parts[@]}"; do [[ "${name}" == *"${part}"* ]] && wanted=1; done
    [[ "${wanted}" == 1 ]] || continue
  fi
  total=$((total + 1))
  rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/"
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${WORK}/tree/${file}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then echo "DOES NOT BUILD: ${name}"; tail -5 "${WORK}/build.log"; survivors+=("${name} (does not build)"); continue; fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif [[ "$(count_checks "${WORK}/smoke.log")" != "${CHECKS}" ]]; then
    echo "NOT A KILL: ${name} (the smoke reported $(count_checks "${WORK}/smoke.log") of ${CHECKS} checks, so it did not run to the end)"; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (the smoke did not report all ${CHECKS} checks)")
  elif grep -qF "FAIL ${expected}" "${WORK}/smoke.log"; then
    echo "killed: ${name} (FAIL ${expected}; ${CHECKS} of ${CHECKS} checks reported)"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish pi-session-ids "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Pi session ids mutation check passed (${total} mutants)."
