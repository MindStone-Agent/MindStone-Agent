#!/usr/bin/env bash
# Mutation check for the prompt-window estimate (#508): each rule is broken in a copy of core's sources, and
# scripts/smoke-prompt-window-estimate.sh must fail on the check named for it. A mutant that leaves the test green, or
# fails it only some other way, fails this check. The working tree is never changed: the copy is core's package.json
# and src in a temporary folder (core imports only Node's own modules). No gateway, no port, no model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-prompt-window-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Prompt-window estimate mutation check (#508) =="
FILE="context/window.ts"
copy() {
  rm -rf "${WORK}/core"
  mkdir -p "${WORK}/core"
  cp packages/mindstone-core/package.json "${WORK}/core/"
  cp -R packages/mindstone-core/src "${WORK}/core/src"
}
# The test is pointed at the mutated window.ts itself: core's index imports packages (micromark) a copy outside the
# project can't resolve, and window.ts needs only its own folder.
run_test() { PROMPT_WINDOW_CORE="${WORK}/core/src/context/window.ts" ./scripts/smoke-prompt-window-estimate.sh >"${WORK}/test.log" 2>&1; }

copy
anchors_only || run_test || { echo "the unmutated copy fails the test:"; tail -20 "${WORK}/test.log"; exit 1; }
anchors_only || grep -q '^Prompt-window estimate smoke test passed.$' "${WORK}/test.log" || { echo "the unmutated copy didn't report a pass"; exit 1; }
anchors_only || echo "unmutated copy: test passes"

# name @@ text to find in window.ts (exactly once; \n is a line break) @@ replacement @@ a check that must fail (the start of its name)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the double count is back (text and content both counted)@@  const text = typeof entry.text === "string" ? entry.text : "";\n  const content = entry.content;@@  return estimatePromptTokens(entry.text) + estimatePromptTokens(entry.content) + 4;\n  const text = typeof entry.text === "string" ? entry.text : "";\n  const content = entry.content;@@the estimate for a known transcript is pinned
a text that holds its content counts the content again@@    if (text.includes(content)) return estimatePromptTokens(text) + 4;@@    if (text === "\u0000") return estimatePromptTokens(text) + 4;@@the estimate for a known transcript is pinned
a structured message counts its text part twice@@(parts && parts.includes(text) ? 0 : estimatePromptTokens(text))@@estimatePromptTokens(text)@@the estimate for a known transcript is pinned
a bare string part is not read as text@@    .map((part) => (typeof part === "string" ? part : part@@    .map((part) => (part@@a content of bare string parts holding the text is counted once
a lone part object is not read as a list@@ : content && typeof content === "object" ? [content] : [];@@ : [];@@a lone part object holding the text is counted once
EOT

survivors=()
total=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  total=$((total + 1))
  name="${line%%@@*}"; rest="${line#*@@}"
  find="${rest%%@@*}"; rest="${rest#*@@}"
  replace="${rest%%@@*}"; expected="${rest#*@@}"
  copy
  if ! FIND="${find}" REPLACE="${replace}" TARGET="${WORK}/core/src/${FILE}" node -e '
    const fs = require("fs");
    const find = process.env.FIND.replace(/\\n/g, "\n"), replace = process.env.REPLACE.replace(/\\n/g, "\n");
    const text = fs.readFileSync(process.env.TARGET, "utf8");
    const count = text.split(find).length - 1;
    if (count !== 1) { console.error(`found ${count} times`); process.exit(1); }
    fs.writeFileSync(process.env.TARGET, text.replace(find, () => replace));'; then
    anchors_only && anchors_stale "${name}" "anchor not found once"; echo "BROKEN ANCHOR: ${name}"; survivors+=("${name} (anchor not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if run_test; then
    echo "SURVIVED: ${name}"; survivors+=("${name}")
  elif grep -qF "FAIL ${expected}" "${WORK}/test.log"; then
    echo "killed: ${name} (FAIL ${expected})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; tail -5 "${WORK}/test.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish prompt-window-estimate "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Prompt-window estimate mutation check passed (${total} mutants)."
