#!/usr/bin/env bash
# Mutation check for the context-fill guarantees (#642): each guarantee is undone in a copy of the tree, the copy is
# built, and scripts/smoke-context-fill.sh must fail on every check named for that mutant. A mutant that leaves the
# smoke green, fails it only some other way, stops it early, or doesn't parse or build fails this check (a crash or a
# build failure is never a kill). Every mutant is parse-swept first (TypeScript, syntax only). The working tree is
# never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the smoke's ports
# (base+170 to base+199).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-context-fill-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Context fill mutation check (#642) =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-context-fill.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Context fill smoke test passed.$" "${WORK}/smoke.log"
}

# name | file | text to find (exactly once; \n is a line break) | replacement | the checks that must all fail (the
# start of each name, separated by ";"). No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the no-model fallback is removed|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|        return written;|        return written && undefined;|b: the turn that overflows with summaries failing answers its own request;c-ignore-over: the length check sends an over-budget summary to the fallback
the fallback drops the previous summary|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const summary = previous ? |  const summary = previous && false ? |b: the fallback's compaction keeps the previous summary
a failed summary is not logged|packages/mindstone-gateway/src/pi-session-executor.ts|    lines.push(`[mindstone] [compaction] ${reason}: ${what};|    if (record.cause !== "summary_failed") lines.push(`[mindstone] [compaction] ${reason}: ${what};|b: the gateway logs the failed summary and the fallback
the summary is not kept under its budget|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|const condensed = historyCall && previous.history.length > 0 && previousTokens.tokens > budgets.history / 2;|const condensed = historyCall && previous.history.length < 0 && previousTokens.tokens > budgets.history / 2;|c-obey-40000: every compaction is the model's;c-obey-16384: every compaction is the model's
the length check accepts an over-budget summary|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (overBudget) return "over_budget";|  if (overBudget && false) return "over_budget";|c-ignore-over: the length check sends an over-budget summary to the fallback
the fallback leaves out the turn's own request|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    firstKeptEntryId: branch[keepFrom]!.id as string,|    firstKeptEntryId: (preparation.firstKeptEntryId ?? branch[keepFrom]!.id) as string,|b: the turn that overflows with summaries failing answers its own request;b: the fallback keeps the turn's request whole
the fallback truncates the turn's own request|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    if (unit.request) continue;|    if (unit.request && used <= room) continue;|d-request: the request reaches the model whole;d-request: the session keeps the request whole
the fallback leaves out a tool call but keeps its result|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  const omittedIds = cut ? cut.omitted.flatMap((unit) => unit.ids) : [];|  const omittedIds = cut ? cut.omitted.flatMap((unit) => unit.ids.slice(0, 1)) : [];|b: the fallback leaves out each tool call with all its results, and keeps them together
the keep-recent room isn't bounded by the window|packages/mindstone-gateway/src/pi-session-executor.ts|Math.min(wantedKeepRecentTokens, keepRecentBound)|wantedKeepRecentTokens|loop-auto: the long tool loop answers its own request;d-band-sliding: the next turn answers its own request
a mute turn ends without the note|packages/mindstone-gateway/src/pi-session-executor.ts|        } else if (mute) {|        } else if (mute && false) {|f-mute: a turn that ends at the window with nothing written gets the note
the file lists aren't carried|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  add(preparation.fileOps.read, previous.details?.readFiles);|  add(preparation.fileOps.read, []);|c-obey-40000: each compaction carries the earlier one's file lists
the provider's error text reaches the log|packages/mindstone-gateway/src/pi-session-executor.ts|  const known = PI_COMPACTION_FAILURES.find(([phrase]) => text.includes(phrase));|  if (text) return text;\n  const known = PI_COMPACTION_FAILURES.find(([phrase]) => text.includes(phrase));|e-secret: the provider's error text never reaches the gateway log
EOT

# mutate <file> <find> <replace> <target>: the edit, refused unless the text is there exactly once.
mutate() {
  FIND="$2" REPLACE="$3" TARGET="$4" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'
}

# The parse sweep: every mutant's file must still parse as TypeScript, or the mutant is broken, never a kill.
if ! anchors_only; then
  broken=0
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    IFS='|' read -r name file find replace expected <<<"${line}"
    cp "${PROJECT_ROOT}/${file}" "${WORK}/sweep.ts"
    if ! mutate "${file}" "${find}" "${replace}" "${WORK}/sweep.ts" 2>/dev/null; then continue; fi
    if ! SWEEP="${WORK}/sweep.ts" node -e '
      const ts = require("typescript");
      const source = require("fs").readFileSync(process.env.SWEEP, "utf8");
      const out = ts.transpileModule(source, { reportDiagnostics: true, compilerOptions: { module: ts.ModuleKind.ESNext, target: ts.ScriptTarget.ES2022 } });
      const errors = (out.diagnostics ?? []).filter((d) => d.category === ts.DiagnosticCategory.Error);
      if (errors.length > 0) { console.error(ts.flattenDiagnosticMessageText(errors[0].messageText, "\n")); process.exit(1); }'; then
      echo "DOES NOT PARSE: ${name}"; broken=$((broken + 1))
    fi
  done <<<"${MUTANTS}"
  (( broken == 0 )) || { echo "${broken} mutant(s) don't parse"; exit 1; }
  echo "parse sweep: every mutant parses"
fi

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -E "^FAIL" "${WORK}/smoke.log" | head -5; tail -10 "${WORK}/smoke.log"; exit 1; fi
anchors_only || CHECKS="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log")"
anchors_only || echo "unmutated copy: smoke passes (${CHECKS} checks)"

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  IFS='|' read -r name file find replace expected <<<"${line}"
  # MUTANT_ONLY=<text>[;<text>...]: run only the mutants whose name contains one of them.
  if ! anchors_only && [[ -n "${MUTANT_ONLY:-}" ]]; then
    wanted=0
    IFS=';' read -r -a parts <<<"${MUTANT_ONLY}"
    for part in "${parts[@]}"; do [[ "${name}" == *"${part}"* ]] && wanted=1; done
    if [[ "${wanted}" -eq 0 ]]; then total=$((total - 1)); continue; fi
  fi
  rsync -a --exclude node_modules --exclude vendor --exclude .git --exclude .runtime "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/"
  if ! mutate "${file}" "${find}" "${replace}" "${WORK}/tree/${file}"; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then echo "DOES NOT BUILD: ${name}"; tail -5 "${WORK}/build.log"; survivors+=("${name} (does not build)"); continue; fi
  if run_smoke; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
    continue
  fi
  reported="$(grep -cE "^(ok|FAIL) " "${WORK}/smoke.log" || true)"
  if [[ "${reported}" != "${CHECKS}" ]]; then
    # A kill needs the whole smoke to have run: a crash or a hang that stops it early fails checks for the wrong reason.
    echo "STOPPED EARLY: ${name} (${reported} of ${CHECKS} checks reported)"; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (the smoke stopped early)")
    continue
  fi
  missing=()
  IFS=';' read -r -a wanted_checks <<<"${expected}"
  for wanted_check in "${wanted_checks[@]}"; do grep -qF "FAIL ${wanted_check}" "${WORK}/smoke.log" || missing+=("${wanted_check}"); done
  if [[ ${#missing[@]} -eq 0 ]]; then
    echo "killed: ${name} ($(for c in "${wanted_checks[@]}"; do printf 'FAIL %s; ' "${c}"; done)ok $(grep -c "^ok " "${WORK}/smoke.log") of ${CHECKS})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${missing[*]})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3
    survivors+=("${name} (not killed by its checks)")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish context-fill "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their checks:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Context fill mutation check passed (${total} mutants)."
