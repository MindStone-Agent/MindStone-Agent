#!/usr/bin/env bash
# Data classification's inventory (#324 PR 3, DATA_CLASSIFICATION_DESIGN.md §3.1): every low-level model
# call in every package (gateway, core, CLI, Pi adapter) sits where the guard covers it. It fails when
# one appears anywhere else, or when a known site moves, so a new call can't bypass the check unseen.
#   - a Pi ModelRuntime is created only inside guardModelRuntime(…) (the CLI's OAuth login is the one
#     exception: it signs in and asks no model)
#   - completeSimple/streamSimple only on a guarded runtime (pi-provider.ts, turn-images.ts), and the
#     runtime's other model methods (complete, stream, streamDeferred, fetchDeferred) nowhere directly; session.prompt/compact and createAgentSession only in pi-session-executor.ts, whose
#     sessions get the guarded runtime
#   - the decision model's wire call (postSystemOne) only from runDecision, which only the decision
#     gate calls, and the gate checks the model first; the probe sends fixed text
#   - embedTexts: the embedders, checked from PR 4 (listed here so a new caller fails)
# Self-test: an unguarded call added to a copy of the tree must fail the check. Binds no port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${CLASSIFICATION_INVENTORY_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
echo "== Classification inventory =="
check_tree() {
  ROOT="$1" python3 - <<'PY'
import os, re, sys
root = os.environ["ROOT"]
# pattern -> { file: count } allowed (paths relative to the repo root)
ALLOWED = {
  r"ModelRuntime\.create\(": {
    "packages/mindstone-gateway/src/pi-provider.ts": 1,
    "packages/mindstone-gateway/src/pi-session-executor.ts": 1,
    "packages/mindstone-cli/src/pi-login.ts": 1,  # OAuth sign-in only (moved from index.ts in #476): no model is asked
  },
  r"\.completeSimple\(": {
    "packages/mindstone-gateway/src/pi-provider.ts": 4,  # the provider Test (exempt: fixed text), completeBrief, completeExact, completeChat
    "packages/mindstone-gateway/src/turn-images.ts": 1,  # the vision describer, on the provider's guarded runtime
  },
  r"\.streamSimple\(": {},
  # The runtime's other model methods: guarded too (classification-runtime.ts), and called nowhere directly.
  r"(?<![A-Za-z_])(runtime|registry|modelRuntime|modelRegistry)\.(complete|stream|streamDeferred|fetchDeferred)\(": {},
  r"session\.prompt\(": {"packages/mindstone-gateway/src/pi-session-executor.ts": 1},
  r"session\.compact\(": {"packages/mindstone-gateway/src/pi-session-executor.ts": 1},
  r"createAgentSession\(": {"packages/mindstone-gateway/src/pi-session-executor.ts": 2},
  r"postSystemOne\(": {
    "packages/mindstone-core/src/decision/client.ts": 1,
    "packages/mindstone-core/src/decision/model.ts": 1,   # the probe: fixed text
    "packages/mindstone-core/src/decision/runner.ts": 1,
  },
  r"runDecision\(": {
    "packages/mindstone-core/src/decision/runner.ts": 1,
    "packages/mindstone-gateway/src/decision-model.ts": 1,
  },
  r"embedTexts\(": {
    "packages/mindstone-core/src/knowledgebase/recall.ts": 1,
    "packages/mindstone-core/src/knowledgebase/vectors.ts": 1,
    "packages/mindstone-core/src/memory/embedding.ts": 6,
    "packages/mindstone-core/src/memory/sqlite-memory.ts": 3,
  },
}
# Each ModelRuntime.create in the gateway must be wrapped; each runtime given to a session must be the guarded one.
REQUIRED = [
  ("packages/mindstone-gateway/src/pi-provider.ts", r"guardModelRuntime\(await modules\.ModelRuntime\.create\("),
  ("packages/mindstone-gateway/src/pi-session-executor.ts", r"guardModelRuntime\(await modules\.ModelRuntime\.create\("),
  # The guard is the first statement of decide (only comments before it), ahead of the reply-path rules (#353) and #validate.
  ("packages/mindstone-gateway/src/decision-model.ts", r"decide: DecisionCall = async \(input\) => \{\s*(?://[^\n]*\n\s*)*checkClassifiedModelCall\(input\.target\.name\);"),
  ("packages/mindstone-gateway/src/pi-session-executor.ts", r"checkClassifiedPayload\("),
  ("packages/mindstone-gateway/src/classification-runtime.ts", r'PROMISE_METHODS = new Set\(\["completeSimple", "complete", "fetchDeferred"\]\)'),
  ("packages/mindstone-gateway/src/classification-runtime.ts", r'STREAM_METHODS = new Set\(\["streamSimple", "stream", "streamDeferred"\]\)'),
]
counts = {}
for package in sorted(os.listdir(os.path.join(root, "packages"))):
    src = os.path.join(root, "packages", package, "src")
    if not os.path.isdir(src):
        continue
    for directory, _, files in os.walk(src):
        for name in files:
            if not name.endswith((".ts", ".mts", ".js", ".mjs")):
                continue
            path = os.path.join(directory, name)
            rel = os.path.relpath(path, root)
            lines = open(path, encoding="utf-8").read().split("\n")
            for pattern in ALLOWED:
                n = sum(1 for line in lines if re.search(pattern, line) and not re.match(r"\s*(//|\*)", line))
                if n:
                    counts[(pattern, rel)] = n
problems = []
for (pattern, rel), n in sorted(counts.items()):
    allowed = ALLOWED[pattern].get(rel, 0)
    if n != allowed:
        problems.append(f"{rel}: {n} call(s) matching {pattern}, {allowed} allowed")
for pattern, files in ALLOWED.items():
    for rel, n in files.items():
        if (pattern, rel) not in counts:
            problems.append(f"{rel}: the known call matching {pattern} is gone; update the inventory")
for rel, pattern in REQUIRED:
    text = open(os.path.join(root, rel), encoding="utf-8").read()
    if not re.search(pattern, text):
        problems.append(f"{rel}: the guard {pattern} is missing")
if problems:
    print("\n".join(problems))
    sys.exit(1)
print(f"inventory ok: {sum(counts.values())} low-level calls, each where the guard covers it")
PY
}
check_tree "${PROJECT_ROOT}"

# Self-test: an unguarded call in a new file must fail.
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}/packages"
for package in "${PROJECT_ROOT}"/packages/*/; do
  name="$(basename "${package}")"
  mkdir -p "${TMP}/packages/${name}"
  cp -R "${package}src" "${TMP}/packages/${name}/src"
done
printf 'export async function sneak(runtime: any, model: any) { return runtime.completeSimple(model, {}); }\n' > "${TMP}/packages/mindstone-gateway/src/sneak.ts"
if check_tree "${TMP}" >"${TMP}/out.txt" 2>&1; then echo "FAIL: the inventory missed an unguarded call"; exit 1; fi
grep -q "sneak.ts" "${TMP}/out.txt" || { echo "FAIL: the inventory failed for the wrong reason"; cat "${TMP}/out.txt"; exit 1; }
rm "${TMP}/packages/mindstone-gateway/src/sneak.ts"
sed -i.bak 's/guardModelRuntime(await modules.ModelRuntime.create(/(await modules.ModelRuntime.create(/' "${TMP}/packages/mindstone-gateway/src/pi-provider.ts"
if check_tree "${TMP}" >"${TMP}/out.txt" 2>&1; then echo "FAIL: the inventory missed an unwrapped runtime"; exit 1; fi
echo "inventory self-test passed (an unguarded call and an unwrapped runtime both fail)"
echo "Classification inventory passed."
