#!/usr/bin/env bash
# Mutation check for routing.pi.compaction taking effect (#507): each part of the fix is undone in a copy of the tree,
# the copy is built, and scripts/smoke-pi-compaction-settings.sh must fail on the check named for that mutant. A mutant
# that leaves the smoke green, fails it only some other way, or doesn't build fails this check (a build failure is
# never a kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's gateway port (base+131), one mutant at a time. Takes a while (a long conversation each).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-pi-compaction-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Pi compaction settings mutation check (#507) =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-pi-compaction-settings.sh >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Pi compaction settings smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break) | replacement | a check that must fail (the start of its name)
# On this branch the stub counts the tool schemas, which puts turn 21 just past Pi's own default point too, so the
# re-apply mutants are killed by the reserveTokens check rather than the floor's.
# No field may hold a "|" (the separator): write a mutant's logic without "||".
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
a turn's settings are not re-applied after the reload|packages/mindstone-gateway/src/pi-session-executor.ts|        appendSystemPrompt: promptParts.appendSystemPrompt,\n        options: this.#resourceOptions,\n      }));\n      await resourceLoader.reload();\n      // After the reload: the resource loader's reload() rebuilds Pi's settings from disk, which drops\n      // overrides applied before it, so routing.pi.compaction never took effect (#507).\n      applyPiSessionCompactionSettings({ settingsManager: settingsManager as PiSettingsManagerLike, compaction: this.#compactionOptions, model });|        appendSystemPrompt: promptParts.appendSystemPrompt,\n        options: this.#resourceOptions,\n      }));\n      await resourceLoader.reload();|reserveTokens moves the compaction point
a turn's settings are applied before the reload (the old order)|packages/mindstone-gateway/src/pi-session-executor.ts|      const promptParts = buildPiSessionPromptParts(request.messages);\n      const resourceLoader = new modules.DefaultResourceLoader(buildPiSessionResourceLoaderOptions({\n        cwd: this.#cwd,\n        agentDir: this.#agentDir,\n        settingsManager,\n        appendSystemPrompt: promptParts.appendSystemPrompt,\n        options: this.#resourceOptions,\n      }));\n      await resourceLoader.reload();\n      // After the reload: the resource loader's reload() rebuilds Pi's settings from disk, which drops\n      // overrides applied before it, so routing.pi.compaction never took effect (#507).\n      applyPiSessionCompactionSettings({ settingsManager: settingsManager as PiSettingsManagerLike, compaction: this.#compactionOptions, model });|      applyPiSessionCompactionSettings({ settingsManager: settingsManager as PiSettingsManagerLike, compaction: this.#compactionOptions, model });\n      const promptParts = buildPiSessionPromptParts(request.messages);\n      const resourceLoader = new modules.DefaultResourceLoader(buildPiSessionResourceLoaderOptions({\n        cwd: this.#cwd,\n        agentDir: this.#agentDir,\n        settingsManager,\n        appendSystemPrompt: promptParts.appendSystemPrompt,\n        options: this.#resourceOptions,\n      }));\n      await resourceLoader.reload();|reserveTokens moves the compaction point
the gateway's compaction doesn't re-apply the settings after the reload|packages/mindstone-gateway/src/pi-session-executor.ts|        appendSystemPrompt: [],\n        options: this.#resourceOptions,\n      }));\n      await resourceLoader.reload();\n      // After the reload: the resource loader's reload() rebuilds Pi's settings from disk, which drops\n      // overrides applied before it, so routing.pi.compaction never took effect (#507).\n      applyPiSessionCompactionSettings({ settingsManager: settingsManager as PiSettingsManagerLike, compaction: this.#compactionOptions, model });|        appendSystemPrompt: [],\n        options: this.#resourceOptions,\n      }));\n      await resourceLoader.reload();|the gateway's compaction uses keepRecentTokens
enabled: false isn't turned into the threshold-off extension|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|  if (compaction?.enabled !== false && resolveContextManagementPolicy(contextManagement).mode !== "sliding_window") return undefined;|  if (resolveContextManagementPolicy(contextManagement).mode !== "sliding_window") return undefined;|enabled: false turns threshold compaction off (no sliding window)
enabled: false is passed to Pi as is (overflow recovery off too)|packages/mindstone-gateway/src/pi-session-executor.ts|  const targetEnabled = input.compaction?.enabled === true ? true : currentEnabled;|  const targetEnabled = typeof input.compaction?.enabled === "boolean" ? input.compaction.enabled : currentEnabled;|enabled: false keeps overflow recovery: a summary follows the over-window request
the threshold-off extension cancels every compaction|packages/mindstone-gateway/src/pi-context-pruning-extension.ts|    api.on("session_before_compact", (event) => (event.reason === "threshold" ? { cancel: true } : undefined));|    api.on("session_before_compact", (event) => (event.reason !== undefined ? { cancel: true } : undefined));|enabled: false keeps overflow recovery: a summary follows the over-window request
EOT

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
  elif grep -qF "FAIL ${expected}" "${WORK}/smoke.log"; then
    echo "killed: ${name} (FAIL ${expected})"
  else
    echo "FAILED ANOTHER WAY: ${name} (expected FAIL ${expected})"; grep -E "^FAIL" "${WORK}/smoke.log" | head -3; tail -5 "${WORK}/smoke.log"
    survivors+=("${name} (not killed by its check)")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish pi-compaction-settings "exactly once"; fi

if [[ ${#survivors[@]} -gt 0 ]]; then
  echo "${#survivors[@]} of ${total} mutants not killed by their check:"; printf ' - %s\n' "${survivors[@]}"; exit 1
fi
echo "Pi compaction settings mutation check passed (${total} mutants)."
