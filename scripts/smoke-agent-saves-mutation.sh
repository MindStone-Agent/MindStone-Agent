#!/usr/bin/env bash
# Mutation check for the agent's own saves (#342 PR B): each guard is turned off in a copy of the tree, the copy
# is built, and scripts/smoke-agent-saves.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's port (base+86), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-saves-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Agent saves mutation check =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-agent-saves.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Agent saves smoke test passed.$" "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; no "|" in any field) | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
quote check removed (any quote is accepted)|packages/mindstone-core/src/memory/agent-saves.ts|  if (!normalizeQuoteText(ownerText).includes(wanted)) return { ok: false, reason: "quote_not_in_message" };|  void ownerText;
owner-turn gate removed|packages/mindstone-gateway/src/agent-saves.ts|  if (!agentSaveTurnTrusted(turn)) return [];|  void agentSaveTurnTrusted;
source id taken from the model, not the turn|packages/mindstone-gateway/src/agent-saves.ts|            ownerMessageId,\n            sessionKey: turn.sessionKey,|            ownerMessageId: typeof params.source_message_id === "string" ? params.source_message_id : ownerMessageId,\n            sessionKey: turn.sessionKey,
per-turn cap removed (memory_save)|packages/mindstone-gateway/src/agent-saves.ts|        if (calls > AGENT_SAVE_MAX_PER_TURN) return refuse("over_cap");\n        const kind|        const kind
tool-result injection path saves (the quote may come from anything in the conversation)|packages/mindstone-gateway/src/agent-saves.ts|  const ownerText = owner.text ?? "";|  const ownerText = turn.entries.map((entry) => entry.text ?? "").join(" ");
dedupe removed (memory)|packages/mindstone-core/src/memory/agent-saves.ts|  if (existing) return { outcome: "duplicate", id: existing, storedKind, masked: input.masked, text };|  void existing;
an edit or regenerate gets the tools|packages/mindstone-gateway/src/agent-saves.ts|  return !turn.rewindRequested;|  return true;
a connector turn gets the tools|packages/mindstone-gateway/src/agent-saves.ts|  if (!learningSourceAllowed(owner.source)) return false;|  void learningSourceAllowed;
a quote that is only a secret is saved|packages/mindstone-core/src/memory/agent-saves.ts|  if (masked && normalizeQuoteText(text.split(REDACTED_SECRET).join(" ")).length < AGENT_SAVE_QUOTE_MIN_CHARS) return { ok: false, reason: "quote_only_secret" };|  void REDACTED_SECRET;
the saving and proposing lines are not added to the prompt|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|lines.push(...SAVE_TOOLS_WHEN_TO_USE);|void SAVE_TOOLS_WHEN_TO_USE;
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n"), sys.argv[3].replace("\\n", "\n")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then broken+=("${name} (text not found once)"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n"), sys.argv[3].replace("\\n", "\n")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
if norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(replace).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which checks failed (units U*, gateway G*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL [UG][0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Agent saves mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Agent saves mutation check passed: all ${killed} mutants killed."
