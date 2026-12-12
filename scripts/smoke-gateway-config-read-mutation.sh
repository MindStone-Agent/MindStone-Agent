#!/usr/bin/env bash
# Mutation check for smoke:gateway-config-read: each mutant undoes one rule, and the smoke must fail on it with the
# named assertion. A mutant that doesn't build, doesn't reach the built files, or stops the smoke before its last line is
# an error here, never a kill. Run it alone: it rewrites source files for a moment and puts every one back (checked by
# checksum) when it ends, however it ends. ONLY=<regex of ids> runs just those.
#   Each mutant removes one guarantee:
#   R1 keeping the last config that loaded (core)          R1g keeping it in the gateway's reader
#   R2 the first-start 503 on the service-token check      R2w the first-start 503 on WebSocket upgrades
#   R3 whole writes by the CLI's config writer             R3a whole writes by the shared atomic writer (the admin API's)
#   R4 a config that isn't a JSON object doesn't load      R5 the provider key source policy keeps the last config
#   R6 the log line when the file stops loading            R7 every gateway read going through the last-good reader
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-config-read-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"

LOAD="packages/mindstone-core/src/config/load.ts"
WRITE="packages/mindstone-core/src/config/write.ts"
WIZARD="packages/mindstone-core/src/wizard/config.ts"
GATEWAY="packages/mindstone-gateway/src/index.ts"
KEY_SOURCES="packages/mindstone-gateway/src/provider-key-sources.ts"
FILES=("${LOAD}" "${WRITE}" "${WIZARD}" "${GATEWAY}" "${KEY_SOURCES}")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { find packages/*/dist -name '*.js' -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
restore() {
  for file in "${FILES[@]}"; do cp "${BACKUP}/${file}" "${file}"; done
  if [[ "$(checksums)" != "${BEFORE}" ]]; then echo "ERROR: a file was not put back" >&2; exit 1; fi
}
cleanup() {
  restore
  build >/dev/null
  if [[ -n "${CLEAN_BUILT:-}" && "$(built_sum)" != "${CLEAN_BUILT}" ]]; then echo "ERROR: the built files differ from the clean build after the run" >&2; exit 1; fi
  rm -rf "${BACKUP}"
}
trap cleanup EXIT

# Replace the Nth (default: the only) occurrence of $2 with $3 in $1; an error when it isn't there exactly as asked.
mutate() {
  FILE="$1" OLD="$2" NEW="$3" NTH="${4:-0}" python3 - <<'PY'
import os, sys
path, old, new, nth = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"], int(os.environ["NTH"])
text = open(path).read()
count = text.count(old)
if nth == 0:
    if count != 1:
        sys.exit(f"mutation anchor found {count} times in {path}: {old!r}")
    open(path, "w").write(text.replace(old, new))
else:
    if count < nth:
        sys.exit(f"mutation anchor found {count} times in {path}, wanted occurrence {nth}: {old!r}")
    at = -1
    for _ in range(nth):
        at = text.index(old, at + 1)
    open(path, "w").write(text[:at] + new + text[at + len(old):])
PY
}

echo "== Gateway config read mutation check =="
bash -n scripts/smoke-gateway-config-read.sh
build >/dev/null
CLEAN_BUILT="$(built_sum)"
echo "-- unmutated: the smoke passes"
SKIP_BUILD=1 ./scripts/smoke-gateway-config-read.sh >/dev/null 2>&1 || { echo "the smoke fails without a mutant" >&2; exit 1; }

killed_ids=()
run_mutant() {
  local id="$1" expected="$2"
  if [[ -n "${ONLY:-}" ]] && ! grep -Eq "^(${ONLY})$" <<<"${id}"; then restore; return 0; fi
  build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
  [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  local out status=0
  out="$(SKIP_BUILD=1 ./scripts/smoke-gateway-config-read.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  grep -q "^Gateway config read smoke test" <<<"${out}" || { echo "ERROR ${id}: the smoke did not run to its end (a crash, not a kill)" >&2; tail -n 20 <<<"${out}" >&2; exit 1; }
  if ! grep -Eq "^FAIL ${expected}" <<<"${out}"; then
    echo "SURVIVED ${id}: the smoke failed, but not with the expected assertion /^FAIL ${expected}/" >&2
    grep -E "^FAIL" <<<"${out}" | head -20 >&2
    exit 1
  fi
  echo "killed ${id}: $(grep -Em1 "^FAIL ${expected}" <<<"${out}" | cut -c1-160)"
  killed_ids+=("${id}")
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}

mutate "${LOAD}" '  const last = lastLoadedConfigs.get(loaded.path);' '  const last = undefined as LoadedMindStoneConfig | undefined;'
run_mutant R1 "L unparseable: history without the token: 401"
mutate "${GATEWAY}" '  const loaded = loadMindStoneConfigKeepingLast(configPath);
  if (loaded.lastGood && !configFallbackLogged) {' '  const loaded: ReturnType<typeof loadMindStoneConfigKeepingLast> = loadMindStoneConfig(configPath);
  if (loaded.lastGood && !configFallbackLogged) {'
run_mutant R1g "L unparseable: history without the token: 401"
mutate "${GATEWAY}" '  if (!loadedConfig.config) {
    sendJson(res, 503, { ok: false, error: NO_CONFIG_LOADED });
    return false;
  }
' ''
mutate "${GATEWAY}" '    config: loadedConfig.config.gateway?.auth,' '    config: loadedConfig.config?.gateway?.auth,' 1
run_mutant R2 "F missing: sessions without the token: 503"
mutate "${GATEWAY}" '  if (!loadedConfig.config) {
    rejectWebSocket(socket, 503, "the gateway'"'"'s config file doesn'"'"'t load");
    return false;
  }
' ''
mutate "${GATEWAY}" '    config: loadedConfig.config.gateway?.auth,' '    config: loadedConfig.config?.gateway?.auth,' 2
run_mutant R2w "F missing: WebSocket upgrade without the token: refused"
mutate "${WIZARD}" '  const { target, mode } = configWriteTarget(configPath);
  writeFileAtomicSync(target, stableJson(config), mode);' '  writeFileSync(configPath, stableJson(config), "utf-8");'
run_mutant R3 "W concurrent reads never see a partial file \(CLI writer"
mutate "${WRITE}" '    fd = openSync(temp, "wx", mode ?? 0o666);' '    fd = openSync(path, "w", mode ?? 0o666);'
mutate "${WRITE}" '    renameSync(temp, path);' ''
run_mutant R3a "W concurrent reads never see a partial file \(admin writer"
mutate "${LOAD}" '    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {' '    if (!parsed) {'
run_mutant R4 "L number: history without the token: 401"
mutate "${KEY_SOURCES}" '    const loaded = loadMindStoneConfigKeepingLast(configPath);
    cachedConfig = { key, configPath, config: loaded.config ?? cachedConfig?.config };' '    const loaded = loadMindStoneConfig(configPath);
    cachedConfig = { key, configPath, config: loaded.config };'
run_mutant R5 "L missing: the provider key source policy still refuses"
mutate "${GATEWAY}" '    console.error(`[config] ${loaded.path} doesn'"'"'t load; the gateway keeps the last config that loaded until it does. Run mindstone doctor on the gateway host.`);' ''
run_mutant R6 "L the log says when the file stops and starts loading"
mutate "${GATEWAY}" 'function fileTtlHours(paths: MindStoneRuntimePaths): unknown {
  const loaded = readGatewayConfigFile(' 'function fileTtlHours(paths: MindStoneRuntimePaths): unknown {
  const loaded = loadMindStoneConfig('
run_mutant R7 "S no gateway source reads the config file around the last-good reader"

echo "Gateway config read mutation check passed: ${#killed_ids[@]} mutants killed by name (${killed_ids[*]})."
