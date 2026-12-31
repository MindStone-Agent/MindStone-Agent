#!/usr/bin/env bash
# Mutation check for smoke:gateway-config-read: each mutant undoes one rule, and the smoke must fail on it with the
# named assertions. A mutant that doesn't parse or build, doesn't reach the built files, fails a "setup" check, or stops
# the smoke before its last line is an error here, never a kill. Run it alone: it rewrites source files for a moment and
# puts every one back (checked by checksum) when it ends, however it ends. ONLY=<regex of ids> runs just those. The run
# fails unless it reaches its last line, and unless it killed EXPECTED_MUTANTS mutants (at least one with ONLY).
# smoke:gateway-config-read-mutation-selftest shows each of those guards working.
#   Each mutant removes one guarantee:
#   R1  keeping the last config that loaded (core)            R1g keeping it in the gateway's reader
#   R1p a config that loads replacing the last one            R2  the first-start 503 on the service-token check
#   R2w the first-start 503 on WebSocket upgrades             R3  whole writes by the CLI's config writer
#   R3a whole writes by the shared atomic writer (admin API)  R4  a config that isn't a JSON object doesn't load
#   R4a a JSON list doesn't load                              R5  the provider key source policy keeps the last config
#   R6  the log line when the file stops loading              R6f the log line before the first load
#   R7  every gateway read going through the last-good reader (index.ts)
#   R7m the same for main.ts
#   C1  classification outside a turn's scope keeps the last config that loaded
#   T1  /chat/send runs on the last config that loaded       T2  RPC chat.send runs on the last config that loaded
#   T3  /agents/<id>/runs runs on the last config that loaded
#   N1  whole writes by the approval egress writer            N2  the Docker entrypoint keeps a linked config's link
#   N4  status reports a missing file as not ok               N5  the doctor names a config that isn't a JSON object
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-config-read-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
EXPECTED_MUTANTS=23

LOAD="packages/mindstone-core/src/config/load.ts"
WRITE="packages/mindstone-core/src/config/write.ts"
WIZARD="packages/mindstone-core/src/wizard/config.ts"
EGRESS="packages/mindstone-core/src/security/egress-allow.ts"
STATUS="packages/mindstone-core/src/status/status.ts"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
GATEWAY="packages/mindstone-gateway/src/index.ts"
MAIN="packages/mindstone-gateway/src/main.ts"
KEY_SOURCES="packages/mindstone-gateway/src/provider-key-sources.ts"
ENTRYPOINT="scripts/docker-gateway-entrypoint.sh"
FILES=("${LOAD}" "${WRITE}" "${WIZARD}" "${EGRESS}" "${STATUS}" "${DOCTOR}" "${GATEWAY}" "${MAIN}" "${KEY_SOURCES}" "${ENTRYPOINT}")

for file in "${FILES[@]}"; do mkdir -p "${BACKUP}/$(dirname "${file}")"; cp -p "${file}" "${BACKUP}/${file}"; done
checksums() { for file in "${FILES[@]}"; do shasum -a 256 "${file}"; done; }
BEFORE="$(checksums)"
build() { npx tsc -b --force packages/mindstone-core packages/mindstone-gateway packages/mindstone-pi-adapter packages/mindstone-cli; }
built_sum() { find packages/*/dist -name '*.js' -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
restore() {
  for file in "${FILES[@]}"; do cp "${BACKUP}/${file}" "${file}"; done
  if [[ "$(checksums)" != "${BEFORE}" ]]; then echo "ERROR: a file was not put back" >&2; exit 1; fi
}
# Set on the last line only. On bash 3.2 (macOS) an unbound variable under `set -u` with an EXIT trap exits 0, so
# reaching the end is checked here, not left to the exit status.
finished=""
cleanup() {
  restore
  build >/dev/null
  if [[ -n "${CLEAN_BUILT:-}" && "$(built_sum)" != "${CLEAN_BUILT}" ]]; then echo "ERROR: the built files differ from the clean build after the run" >&2; exit 1; fi
  rm -rf "${BACKUP}"
  if [[ -z "${finished}" ]]; then echo "ERROR: the mutation check stopped before its last line" >&2; exit 1; fi
}
trap cleanup EXIT
if anchors_only; then trap 'rm -rf "${BACKUP}"' EXIT; fi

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

# The entrypoint's shell and its node block both parse (a script mutant is never built, so this is its parse check).
parse_entrypoint() {
  bash -n "${ENTRYPOINT}" || return 1
  local folder status=0
  folder="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-entrypoint-node.XXXXXX")"
  awk "/^node - <<'NODE'\$/{on=1; next} /^NODE\$/{on=0} on" "${ENTRYPOINT}" >"${folder}/block.cjs"
  if [[ ! -s "${folder}/block.cjs" ]]; then status=1; else node --check "${folder}/block.cjs" || status=1; fi
  rm -rf "${folder}"
  return "${status}"
}

echo "== Gateway config read mutation check =="
bash -n scripts/smoke-gateway-config-read.sh
parse_entrypoint
anchors_only || build >/dev/null
anchors_only || CLEAN_BUILT="$(built_sum)"
if ! anchors_only; then
  echo "-- unmutated: the smoke passes"
  # Say why the smoke failed here, not only that it did: a step-0 abort that hid the smoke's own output made a Linux
  # runner's failure (the mode checks, #608) look like a broken harness.
  unmutated_status=0
  unmutated_out="$(SKIP_BUILD=1 ./scripts/smoke-gateway-config-read.sh 2>&1)" || unmutated_status=$?
  if [[ "${unmutated_status}" -ne 0 ]]; then
    echo "the smoke fails without a mutant (exit ${unmutated_status}):" >&2
    { grep -E "^FAIL|^Gateway config read smoke test:" <<<"${unmutated_out}" || tail -n 5 <<<"${unmutated_out}"; } | head -20 >&2
    exit 1
  fi
fi

killed_ids=()
killed_count=0
# run_mutant <id> <expected assertion>...: every expected assertion must fail. A mutant of the entrypoint script
# (SCRIPT_MUTANT=1) is parse-checked instead of built.
run_mutant() {
  local id="$1"
  shift
  if [[ -n "${ONLY:-}" ]] && ! grep -Eq "^(${ONLY})$" <<<"${id}"; then restore; return 0; fi
  if [[ "${SCRIPT_MUTANT:-}" == 1 ]]; then
    parse_entrypoint || { echo "ERROR ${id}: the mutant does not parse" >&2; exit 1; }
    cmp -s "${ENTRYPOINT}" "${BACKUP}/${ENTRYPOINT}" && { echo "ERROR ${id}: the mutant did not change the script" >&2; exit 1; }
  else
    build >/dev/null 2>&1 || { echo "ERROR ${id}: the mutant does not build" >&2; exit 1; }
    [[ "$(built_sum)" != "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the mutant did not reach the built files" >&2; exit 1; }
  fi
  local out status=0 expected
  out="$(SKIP_BUILD=1 ./scripts/smoke-gateway-config-read.sh 2>&1)" || status=$?
  if [[ "${status}" == "0" ]]; then echo "SURVIVED ${id}: the smoke passed" >&2; exit 1; fi
  grep -q "^Gateway config read smoke test" <<<"${out}" || { echo "ERROR ${id}: the smoke did not run to its end (a crash, not a kill)" >&2; tail -n 20 <<<"${out}" >&2; exit 1; }
  if grep -Eq "^FAIL [A-Z] setup:" <<<"${out}"; then
    echo "ERROR ${id}: a setup check failed (a crash or refusal, not a kill)" >&2
    grep -E "^FAIL [A-Z] setup:" <<<"${out}" | head -5 >&2
    exit 1
  fi
  for expected in "$@"; do
    if ! grep -Eq "^FAIL ${expected}" <<<"${out}"; then
      echo "SURVIVED ${id}: the smoke failed, but not with the expected assertion /^FAIL ${expected}/" >&2
      grep -E "^FAIL" <<<"${out}" | head -20 >&2
      exit 1
    fi
    echo "killed ${id}: $(grep -Em1 "^FAIL ${expected}" <<<"${out}" | cut -c1-160)"
  done
  killed_ids+=("${id}")
  killed_count=$((killed_count + 1))
  restore
  build >/dev/null
  [[ "$(built_sum)" == "${CLEAN_BUILT}" ]] || { echo "ERROR ${id}: the built files differ from the clean build after restoring" >&2; exit 1; }
}
if anchors_only; then
  # mutate's 4th argument, N, names the Nth occurrence; none (0) means exactly once, as the real mutate does. The 5th,
  # T, is how many times OLD is in the file (the real mutate ignores it): anchors-only mode wants exactly T, so a new
  # copy of OLD that would move the Nth is stale.
  mutate() { if [[ "${4:-0}" == 0 ]]; then anchors_edit "$1" "$2" "$3"; else anchors_edit "$1" "$2" "$3" "nth:$4${5:+:$5}"; fi; }
  run_mutant() { anchors_mutant "$1"; }
fi

mutate "${LOAD}" '  const last = lastLoadedConfigs.get(loaded.path);' '  const last = undefined as LoadedMindStoneConfig | undefined;'
run_mutant R1 "L unparseable: history without the token: 401"
mutate "${GATEWAY}" '  const loaded = loadMindStoneConfigKeepingLast(configPath);
  if (loaded.lastGood && !configFallbackLogged) {' '  const loaded: ReturnType<typeof loadMindStoneConfigKeepingLast> = loadMindStoneConfig(configPath);
  if (loaded.lastGood && !configFallbackLogged) {'
run_mutant R1g "L unparseable: history without the token: 401"
mutate "${LOAD}" '  if (loaded.config) {
    lastLoadedConfigs.set(loaded.path, loaded);
    return loaded;
  }' '  if (loaded.config) {
    if (!lastLoadedConfigs.has(loaded.path)) lastLoadedConfigs.set(loaded.path, loaded);
    return lastLoadedConfigs.get(loaded.path)!;
  }'
run_mutant R1p "L a config that loads replaces the last one: the old token is refused" "L a config that loads replaces the last one: the new token is accepted"
mutate "${GATEWAY}" '  if (!loadedConfig.config) {
    // #845: the code on /admin and /user only; other paths answer as they always have.
    sendJson(res, 503, { ok: false, error: NO_CONFIG_LOADED, ...(codedApiResponses.has(res) ? { code: "config_not_loaded" } : {}) });
    return false;
  }
' ''
mutate "${GATEWAY}" '    config: loadedConfig.config.gateway?.auth,' '    config: loadedConfig.config?.gateway?.auth,' 1 2
run_mutant R2 "F missing: sessions without the token: 503"
mutate "${GATEWAY}" '  if (!loadedConfig.config) {
    rejectWebSocket(socket, 503, "the gateway'"'"'s config file doesn'"'"'t load");
    return false;
  }
' ''
mutate "${GATEWAY}" '    config: loadedConfig.config.gateway?.auth,' '    config: loadedConfig.config?.gateway?.auth,' 2 2
run_mutant R2w "F missing: WebSocket upgrade without the token: refused"
mutate "${WIZARD}" '  const { target, mode, owner } = configWriteTarget(configPath);
  writeFileAtomicSync(target, stableJson(config), mode, owner);' '  writeFileSync(configPath, stableJson(config), "utf-8");'
run_mutant R3 "W concurrent reads never see a partial file \(CLI writer"
mutate "${WRITE}" '    fd = openSync(temp, "wx", mode ?? 0o666);' '    fd = openSync(path, "w", mode ?? 0o666);'
mutate "${WRITE}" '    renameSync(temp, path);' ''
run_mutant R3a "W concurrent reads never see a partial file \(admin writer"
mutate "${LOAD}" '    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {' '    if (!parsed) {'
run_mutant R4 "L number: history without the token: 401"
mutate "${LOAD}" '    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {' '    if (!parsed || typeof parsed !== "object") {'
run_mutant R4a "L array: history without the token: 401" "F array: sessions without the token: 503"
mutate "${KEY_SOURCES}" '    const loaded = loadMindStoneConfigKeepingLast(configPath);
    cachedConfig = { key, configPath, config: loaded.config ?? cachedConfig?.config };' '    const loaded = loadMindStoneConfig(configPath);
    cachedConfig = { key, configPath, config: loaded.config };'
run_mutant R5 "L missing: the provider key source policy still refuses"
mutate "${GATEWAY}" '    console.error(`[config] ${loaded.path} doesn'"'"'t load; the gateway keeps the last config that loaded until it does. Run mindstone doctor on the gateway host.`);' ''
run_mutant R6 "L the log says when the file stops and starts loading"
mutate "${GATEWAY}" '    console.error(`[config] ${loaded.path} doesn'"'"'t load; requests behind the service-token check answer 503 until it does. Run mindstone doctor on the gateway host.`);' ''
run_mutant R6f "F missing: the log says once why requests answer 503 before the first load"
mutate "${GATEWAY}" 'function fileTtlHours(paths: MindStoneRuntimePaths): unknown {
  const loaded = readGatewayConfigFile(' 'function fileTtlHours(paths: MindStoneRuntimePaths): unknown {
  const loaded = loadMindStoneConfig('
run_mutant R7 "S no gateway source reads the config file around the last-good reader"
mutate "${MAIN}" 'anthropicSignInTokenStoredAsKey, mcpStackUrlListRefusal,' 'anthropicSignInTokenStoredAsKey, loadMindStoneConfig, mcpStackUrlListRefusal,'
mutate "${MAIN}" 'readGatewayConfigFile(resolveConfigPath(process.env, paths))' 'loadMindStoneConfig(resolveConfigPath(process.env, paths))'
run_mutant R7m "S no gateway source reads the config file around the last-good reader"
mutate "${GATEWAY}" '      if (!loaded.config) return cached?.loaded ?? classificationPolicyFor(undefined);' '      if (loaded.error) return cached?.loaded ?? classificationPolicyFor(undefined);'
run_mutant C1 "C removed before any model call: an out-of-scope model call is still refused" "C unparseable before any model call: an out-of-scope model call is still refused"
mutate "${GATEWAY}" '    const restClassification = classificationPolicyFor(loadedConfig.config);' '    if (loadedConfig.error) { sendJson(res, 503, { ok: false, error: "config_error" }); return; }
    const restClassification = classificationPolicyFor(loadedConfig.config);'
run_mutant T1 "L unparseable: with the token, /chat/send runs on the last config that loaded"
mutate "${GATEWAY}" '  if (method === "chat.send") {
    const loadedConfig = loadGatewayConfig();' '  if (method === "chat.send") {
    const loadedConfig = loadGatewayConfig();
    if (loadedConfig.error) return { status: 503, body: rpcError(id, "config_error", "the config file does not load") };'
run_mutant T2 "L unparseable: with the token, RPC chat.send runs on the last config that loaded"
mutate "${GATEWAY}" '    const loadedConfig = loadGatewayConfig();
    const config = memoryScope === "none"' '    const loadedConfig = loadGatewayConfig();
    if (loadedConfig.error) { sendJson(res, 503, { ok: false, error: "config_error" }); return; }
    const config = memoryScope === "none"'
run_mutant T3 "L unparseable: with the token, /agents/default/runs runs on the last config that loaded"
mutate "${EGRESS}" '  writeFileAtomicSync(target, `${JSON.stringify(updated, null, 2)}\n`, mode);' '  writeFileAtomicSync(target, `${JSON.stringify(updated, null, 2)}\n`, undefined);'
run_mutant N3 "W a 0600 config stays 0600 after the egress writer"
mutate "${EGRESS}" 'import { readFileSync, realpathSync, statSync } from "node:fs";' 'import { readFileSync, realpathSync, statSync, writeFileSync } from "node:fs";'
mutate "${EGRESS}" '  writeFileAtomicSync(target, `${JSON.stringify(updated, null, 2)}\n`, mode);' '  void writeFileAtomicSync;
  writeFileSync(target, `${JSON.stringify(updated, null, 2)}\n`, { mode });'
run_mutant N1 "W concurrent reads never see a partial file \(approval egress writer"
mutate "${ENTRYPOINT}" '  try { target = fs.realpathSync(file); } catch { /* no file yet: written where it was named */ }' ''
SCRIPT_MUTANT=1 run_mutant N2 "W the Docker entrypoint keeps a linked config's link"
mutate "${STATUS}" '  const configError = loadedConfig.error ?? (loadedConfig.exists ? undefined : "the config file is missing");' '  const configError = loadedConfig.error;'
run_mutant N4 "L missing: /status reports the file as it is"
mutate "${DOCTOR}" 'loadedConfig.error === CONFIG_NOT_AN_OBJECT ? "Config is a JSON object" : "Config parses as JSON"' 'CONFIG_NOT_AN_OBJECT && "Config parses as JSON"'
run_mutant N5 "L array: the doctor says the config is not a JSON object"
if anchors_only; then anchors_finish gateway-config-read "exactly once, or where N is named the Nth occurrence of OLD, which occurs exactly T times"; fi

if [[ "${killed_count}" -eq 0 ]] || { [[ -z "${ONLY:-}" ]] && [[ "${killed_count}" -ne "${EXPECTED_MUTANTS}" ]]; }; then
  echo "ERROR: ${killed_count} mutants ran (expected ${EXPECTED_MUTANTS}, or at least 1 with ONLY)" >&2
  exit 1
fi
echo "Gateway config read mutation check passed: ${killed_count} mutants killed by name (${killed_ids[*]:-})."
finished=1
