#!/usr/bin/env bash
# Mutation check for experiential weighting (#188, #199 part 1): each guard is turned off in a copy of the tree, the
# copy is built, and scripts/smoke-experiential-weighting.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's port (base+82), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-weighting-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Experiential weighting mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-experiential-weighting.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Experiential weighting smoke test passed.$" "${WORK}/smoke.log"
}

build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of
# the same file, each found exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
OR instead of AND (one certain yes is a use)|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";|  if ((used.certain && used.value === true) {PIPE}{PIPE} (depended.certain && depended.value === true)) return "used";
uncertain answers counted|packages/mindstone-core/src/memory/experiential-weighting.ts|  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";|  if (used.value === true && depended.value === true) return "used";
use cap removed (reads and the decision)|packages/mindstone-core/src/memory/experiential-weights.ts|  const cap = useCapKey(input.conversationKey, now);\n  if (entry.caps?.[cap]) return|  const cap = useCapKey(input.conversationKey, now);\n  if (false) return
use cap removed (memory_feedback)|packages/mindstone-core/src/memory/experiential-weights.ts|preventedCapKey(input.conversationKey, now);\n  if (entry.caps?.[cap]) return|preventedCapKey(input.conversationKey, now);\n  if (false) return
manual search reweighted|packages/mindstone-core/src/memory/search-tool.ts|import { logRecallUsage } from "./recall-usage.js";{AND}      timeZone,\n    },\n  });{AND}  const raw = await provider.search({|import { logRecallUsage } from "./recall-usage.js";\nimport { rankMemoryHitsWithScri as mutantRank } from "./scri-ranking.js";\nimport { overlayExperientialFields as mutantOverlay } from "./experiential-weights.js";\nconst mutantReweight = (h: MemoryHit[]) => mutantRank(mutantOverlay(h)).hits;{AND}      timeZone,\n    },\n  }));{AND}  const raw = mutantReweight(await provider.search({
owner rule removed (anyone may weight a chat-derived memory)|packages/mindstone-core/src/memory/experiential-weights.ts|  return ownerKey !== undefined && memory.ownerKey !== undefined && memory.ownerKey === ownerKey;|  return true;
the use check on by default|packages/mindstone-core/src/memory/experiential-weighting.ts|  return config?.memory?.experientialWeighting?.enabled === true;|  return config?.memory?.experientialWeighting?.enabled !== false;
memory_feedback offered on any owner turn (trusted-turn gate removed)|packages/mindstone-gateway/src/experiential-weighting.ts|  if (!agentSaveTurnTrusted(turn)) return [];|  void agentSaveTurnTrusted;
auto-recall ignores the live fields (overlay removed)|packages/mindstone-core/src/memory/recall.ts|input.weights === false ? thresholdHits : overlayExperientialFields(thresholdHits)|input.weights === false ? thresholdHits : thresholdHits
the body is rewritten with the front matter|packages/mindstone-core/src/memory/experiential-weights.ts|  return `${raw.slice(0, openLen)}${out.join(eol)}${rest}`;|  return `${raw.slice(0, openLen)}${out.join(eol)}${rest.replace(/\s+$/, "")}`;
recency ignores last_applied|packages/mindstone-core/src/memory/scri-ranking.ts|(lastApplied && lastApplied !== "null" ? lastApplied : undefined) ?? stringValue(hit.timestamp)|stringValue(hit.timestamp) ?? (lastApplied && lastApplied !== "null" ? lastApplied : undefined)
a memory read is not counted|packages/mindstone-gateway/src/memory-tools.ts|      if (details?.found === true && typeof details.id === "string") {|      if (details?.found === false && typeof details.id === "string") {
the learned listing shows every admin's memories|packages/mindstone-gateway/src/index.ts|include: ({ sessionKey }) => viewerKey !== undefined && memoryOwnerKeyOfSession(sessionKey) === viewerKey|include: ({ sessionKey }) => sessionKey !== "-"
GET /admin/memory/weights without the owner rule|packages/mindstone-gateway/src/index.ts|    if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, consoleUserOwnerKey(userId))) {\n      sendJson(res, 404, { ok: false, error: NO_WEIGHABLE_MEMORY });|    if (!memory) {\n      sendJson(res, 404, { ok: false, error: NO_WEIGHABLE_MEMORY });
POST /admin/memory/settings without the owner rule|packages/mindstone-gateway/src/index.ts|      if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, consoleUserOwnerKey(userId))) {\n        refuse(404|      if (!memory) {\n        refuse(404
memory_feedback refusal names another person's memory differently|packages/mindstone-gateway/src/experiential-weighting.ts|      if (!memory {PIPE}{PIPE} !mayWeighMemory(memory, ownerKey)) return refuse("unknown_memory");|      if (!memory) return refuse("unknown_memory");\n      if (!mayWeighMemory(memory, ownerKey)) return refuse("bad_id");
the use check on is free (isBool)|packages/mindstone-gateway/src/admin-api.ts|{ pattern: "memory.experientialWeighting.enabled", value: optInOffOrUnchanged },|{ pattern: "memory.experientialWeighting.enabled", value: isBool },
the read-use rule ignores readCounts false|packages/mindstone-gateway/src/experiential-weighting.ts|  return config?.memory?.experientialWeighting?.readCounts !== false;|  return true;
a non-owner transcript is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|source.kind !== "transcript" {PIPE}{PIPE} source.metadata.audience === "non_owner"|source.kind !== "transcript"
the memory index (MEMORY.md) is weighable|packages/mindstone-core/src/memory/experiential-weights.ts|      if (path === dirs.indexPath) return undefined;\n|      void dirs.indexPath;\n
the when-to-use line is not in the prompt|packages/mindstone-gateway/src/pi-tools-statement-extension.ts|  memory_feedback:\n|  memory_feedback_off:\n
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then broken+=("${name} (text not found once)"); continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
src = sys.argv[1]
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
# Type-only text (an annotation, an import tsc drops) can't be found in the build: only the last part is checked.
text = norm(open(built).read())
find, replace = unescape(sys.argv[2].split("{AND}")[-1]), unescape(sys.argv[3].split("{AND}")[-1])
strip_types = lambda value: re.sub(r"\(h: MemoryHit\[\]\)", "(h)", value)
if norm(strip_types(replace)) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(strip_types(replace)).count(norm(find)):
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
  echo "Experiential weighting mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Experiential weighting mutation check passed: all ${killed} mutants killed."
