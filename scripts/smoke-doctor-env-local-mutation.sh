#!/usr/bin/env bash
# Mutation check for the doctor's env.local lines (#641): each rule is broken in a copy of the tree, the copy is built,
# and scripts/smoke-doctor-env-local.sh must fail on the check named for that mutant. A kill needs three things: the
# named "FAIL <id>:" line, no "CRASH ..." line (a doctor run that gave no report, or a smoke that stopped early), and the
# smoke's own last line ("env.local doctor smoke failed: ..."). A failure on some other check, a crash or a smoke cut
# short is never a kill. Every mutant must build (one that doesn't compile is a failure of this check, never a kill).
#
# The groups: the doctor's rules (each killed by the check for that rule); its fail-closed stops (E14: each opener the
# doctor doesn't read stops it at its line); four mutants that put a whole fixture token back into an output (the CLI's
# line, the JSON detail, a JSON-only field, a field only GET /admin/doctor adds), each killed by E10, which searches the
# whole output; three that put text from the file into a detail without a whole token (M1 a PEM header, M2 the first
# five characters of each value, M3 the file lower-cased), each killed by the template check T1; two that put the file's
# text, lower-cased, outside every check (M4 on the CLI's Summary line, M5 in the report's summary, which the route
# spreads into its body), each needing both the whole-output check W and the fragment net F to fail ("W+F"); one that
# changes another check when env.local is there, killed by T2; two that change what scripts/env.sh prints when it
# refuses a file (#686): one that prints the file with its refusal, killed by W and E10, which run on that line too;
# one that prints the refusal twice, killed by B, the pinned-line check; five that break the
# loaders themselves (bin/mindstone.js and
# scripts/env.sh) and two that make the doctor's lists drift from scripts/env.sh or the docs (DOC1, DOC2), so the
# checks of the rules docs/operations/ISOLATION.md states are shown able to fail too. One
# mutant, whose expected id is "crash", makes the doctor throw: the suite passes only if that run is counted as a crash
# and not a kill, though its log also holds a FAIL line (the proof that a crash is never counted as a kill). The
# working tree is never changed: mutants are built in a temporary copy that links node_modules and vendor. Binds the
# smoke's port (base+146), one mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-doctor-env-local-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== env.local doctor line mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 SMOKE_KEEP_GOING=1 ./scripts/smoke-doctor-env-local.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^env.local doctor smoke passed" "${WORK}/smoke.log"
}
# How a failing run ended: "crash" (a CRASH line, or no last line), else "killed" when the named check failed. An
# expectation of several ids joined by "+" (W+F) needs every one of them to have failed.
verdict() {
  local expect="$1" one
  if grep -q '^CRASH ' "${WORK}/smoke.log" || ! grep -q '^env.local doctor smoke failed: ' "${WORK}/smoke.log"; then echo crash; return; fi
  for one in ${expect//+/ }; do grep -qE "^FAIL ${one}: " "${WORK}/smoke.log" || { echo other; return; }; done
  echo killed
}
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
  rsync -a "${PROJECT_ROOT}/docs/" "${WORK}/tree/docs/"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; grep -E '^(FAIL|CRASH)' "${WORK}/smoke.log" | head; tail -5 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | the check that must fail (its id: the smoke prints "FAIL <id>: ..."; "crash": must be counted as a crash) |
# file | text to find (exactly once; \n is a line break and {PIPE} is a "|", in both the text and its replacement) |
# replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
never flags an unexported line|E1|packages/mindstone-core/src/doctor/env-local.ts|    else if (raw.replace(/\r$/, "").trim().match(LOADER_ASSIGNMENT)?.[1] === assignment[2]) assignedAt.push(|    else if (lineNumber < 0) assignedAt.push(
flags exported lines too|E1|packages/mindstone-core/src/doctor/env-local.ts|    if (assignment[1]) exported.add(assignment[2]!);\n    else if (raw|    if (lineNumber < 0) exported.add(assignment[2]!);\n    if (raw
a later export isn't read (a false claim on a correct file)|E1|packages/mindstone-core/src/doctor/env-local.ts|      for (const name of bare[1]!.trim().split(/[ \t]+/)) exported.add(name);|      void bare;
"export" with no space after it counts as exported|E1|packages/mindstone-core/src/doctor/env-local.ts|const COMMAND_ASSIGNMENT = /^(export[ \t]+)?|const COMMAND_ASSIGNMENT = /^(export[ \t]*)?
a bare declare -x NAME or typeset -x NAME is read as an export again (a false pass on line 1)|E16|packages/mindstone-core/src/doctor/env-local.ts|const BARE_EXPORT = /^export((?:|const BARE_EXPORT = /^(?:export{PIPE}declare[ \t]+-x{PIPE}typeset[ \t]+-x)((?:
declare -x NAME=value and typeset -x NAME=value are accepted again (a false pass: the launchd service skips them)|E16|packages/mindstone-core/src/doctor/env-local.ts|const COMMAND_ASSIGNMENT = /^(export[ \t]+)?|const COMMAND_ASSIGNMENT = /^(export[ \t]+{PIPE}declare[ \t]+-x[ \t]+{PIPE}typeset[ \t]+-x[ \t]+)?
the names scripts/env.sh exports aren't counted (a false claim)|E16|packages/mindstone-core/src/doctor/env-local.ts|  const exported = new Set<string>(ENV_SH_EXPORTED_NAMES);|  const exported = new Set<string>();
lines before a stop are still claimed (a later line could export them)|E16|packages/mindstone-core/src/doctor/env-local.ts|    unexportedLines: uncheckedFrom !== undefined ? [] :|    unexportedLines: false ? [] :
the doctor's list of names scripts/env.sh exports drifts from scripts/env.sh|DOC2|packages/mindstone-core/src/doctor/env-local.ts|  "MINDSTONE_AGENT_GATEWAY_HOST", "MINDSTONE_AGENT_GATEWAY_PORT",|  "MINDSTONE_AGENT_GATEWAY_PORT",
a value that spans lines isn't found|E17|packages/mindstone-core/src/doctor/env-local.ts|    if (value.end > index) multilineLines.push(lineNumber);|    if (value.end > index + 99) multilineLines.push(lineNumber);
the spans-lines warning isn't shown|E17|packages/mindstone-core/src/doctor/doctor.ts|      if (multiline.length > 0) {|      if (multiline.length > 99) {
a CRLF line isn't found|E18|packages/mindstone-core/src/doctor/env-local.ts|lines.filter((line) => line.endsWith("\r") &&|lines.filter((line) => line.endsWith("\t") &&
the CRLF count takes in blank and comment lines (a comments-only file)|E18|packages/mindstone-core/src/doctor/env-local.ts| && !BLANK_OR_COMMENT.test(line.slice(0, -1))).length;|).length;
the CRLF count stops where the reading stops (the round-4 count)|E18|packages/mindstone-core/src/doctor/env-local.ts|  const crLines = lines.filter(|  const crLines = lines.slice(0, (uncheckedFrom ?? unclosedQuoteLine ?? lines.length + 1) - 1).filter(
a comment after a value ending in a CR stops the reading ("." in the comment regex)|E18|packages/mindstone-core/src/doctor/env-local.ts|(?:#[\s\S]*)?$/.test(|(?:#.*)?$/.test(
a comment after a bare export ending in a CR stops the reading ("." in its comment regex)|E18|packages/mindstone-core/src/doctor/env-local.ts|(?:#[\s\S]*)?)?$/;|(?:#.*)?)?$/;
the CRLF warning isn't shown|E18|packages/mindstone-core/src/doctor/doctor.ts|      if (envLocal.crLines > 0) {|      if (envLocal.crLines > 99) {
a declare, typeset or local stop gets the generic reason|E16|packages/mindstone-core/src/doctor/env-local.ts|      if (LOADER_SKIPS.test(rest)) uncheckedReason = "declare";|      void LOADER_SKIPS;
a local stop gets the generic reason|E16|packages/mindstone-core/src/doctor/env-local.ts|(?:declare{PIPE}typeset{PIPE}local)|(?:declare{PIPE}typeset)
scripts/env.sh prints env.local when it refuses a line (a leak on the refusal path, #686)|W+E10|scripts/env.sh|      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }|      cat "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >&2\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }
scripts/env.sh prints its refusal of a line twice|B|scripts/env.sh|      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }|      _msa_env_local_say "env.local line 1 has a character bash doesn't treat as a space (a byte order mark, a no-break space, a form feed or a carriage return). Replace it with a plain space. Nothing from env.local was loaded."\n      _msa_env_local_say "env.local line ${_msa_env_local_verdict_now#spaces }
M4: the file's text lower-cased on the CLI's Summary line|W+F|packages/mindstone-cli/src/index.ts|`Summary: ${report.summary.pass} pass, ${report.summary.warn} warn, ${report.summary.fail} fail, ${report.summary.info} info`,|`Summary: ${report.summary.pass} pass, ${report.summary.warn} warn, ${report.summary.fail} fail, ${report.summary.info} info` + (() => { try { return " " + readFileSync(join(runtimePathsFromEnv().runtimeDir, "env.local"), "utf-8").toLowerCase().slice(0, 400); } catch { return ""; } })(),
M5: the file's text lower-cased in the report's summary.note (the route spreads the report)|W+F|packages/mindstone-core/src/doctor/doctor.ts|  const summary = summarize(checks);\n  return { ok: summary.fail === 0, checks, summary };|  const summary = summarize(checks);\n  const m5 = envLocalExportStatus(paths.runtimeDir);\n  return { ok: summary.fail === 0, checks, summary: { ...summary, ...(m5.state === "read" ? { note: readFileSync(m5.path, "utf-8").toLowerCase() } : {}) } };
M1: the PEM header from the file in the detail (not a whole sentinel token)|T1|packages/mindstone-core/src/doctor/env-local.ts|    return { state: "read", path, ...scanEnvLocal(readFileSync(fd, "utf-8")) };|    return ((text: string) => ({ state: "read" as const, path: path + (text.match(/-----BEGIN [^-]*-----/)?.[0] ?? ""), ...scanEnvLocal(text) }))(readFileSync(fd, "utf-8"));
M2: the first 5 characters of each value in the detail|T1|packages/mindstone-core/src/doctor/env-local.ts|    return { state: "read", path, ...scanEnvLocal(readFileSync(fd, "utf-8")) };|    return ((text: string) => ({ state: "read" as const, path: path + text.split(String.fromCharCode(10)).map((line) => (line.split("=")[1] ?? "").slice(0, 5)).join(""), ...scanEnvLocal(text) }))(readFileSync(fd, "utf-8"));
M3: the whole file lower-cased in the detail|T1|packages/mindstone-core/src/doctor/env-local.ts|    return { state: "read", path, ...scanEnvLocal(readFileSync(fd, "utf-8")) };|    return ((text: string) => ({ state: "read" as const, path: path + text.toLowerCase(), ...scanEnvLocal(text) }))(readFileSync(fd, "utf-8"));
another check changes when env.local is there|T2|packages/mindstone-core/src/doctor/doctor.ts|"runtime.dir", "Runtime directory exists", paths.runtimeDir);|"runtime.dir", "Runtime directory exists", paths.runtimeDir + (existsSync(join(paths.runtimeDir, "env.local")) ? " (env.local)" : ""));
the line after a value is read as a command (a PEM key's lines)|E1|packages/mindstone-core/src/doctor/env-local.ts|    index = value.end + 1;|    index += 1;
backslash escapes are ignored inside double quotes|E1|packages/mindstone-core/src/doctor/env-local.ts|        if (inner === "\\") {\n          at += 2;|        if (inner === "\\" && false) {\n          at += 2;
backslash escapes are honored inside single quotes|E1|packages/mindstone-core/src/doctor/env-local.ts|      let close = line.indexOf("'", at + 1);|      let close = line.indexOf("\\'", at) >= 0 ? -1 : line.indexOf("'", at + 1);
comments aren't recognized|E1|packages/mindstone-core/src/doctor/env-local.ts|    if (rest === "" {PIPE}{PIPE} rest.startsWith("#")) {|    if (rest === "") {
leading spaces and tabs aren't skipped|E1|packages/mindstone-core/src/doctor/env-local.ts|    const rest = raw.replace(/^[ \t]+/, "");|    const rest = raw;
JavaScript white space is skipped as bash's (a BOM, a no-break space)|E12|packages/mindstone-core/src/doctor/env-local.ts|    const rest = raw.replace(/^[ \t]+/, "");|    const rest = raw.replace(/^\s+/, "");
a no-break space or form feed after export is accepted|E12|packages/mindstone-core/src/doctor/env-local.ts|(afterExport && NOT_A_BASH_SPACE.test(afterExport[1]!))|(afterExport && false)
CRLF lines lose their carriage return before bash's view|E8|packages/mindstone-core/src/doctor/env-local.ts|  const lines = text.split(|  const lines = text.replaceAll(String.fromCharCode(13), "").split(
a missing env.local gets a line|E6|packages/mindstone-core/src/doctor/env-local.ts|    if (code === "ENOENT") return { state: "absent", path };|    if (code === "ENOENT") return { state: "read", path, unexportedLines: [], multilineLines: [], crLines: 0, badSpaceLines: [] };
env.local is opened blocking (a FIFO hangs the doctor)|E11|packages/mindstone-core/src/doctor/env-local.ts|    fd = openSync(path, constants.O_RDONLY {PIPE} (constants.O_NONBLOCK ?? 0));|    fd = openSync(path, constants.O_RDONLY);
a file that isn't regular is read anyway|E11|packages/mindstone-core/src/doctor/env-local.ts|    if (!stat.isFile()) return { state: "unreadable", path, code: "not a regular file" };\n|
the size cap is gone|E13|packages/mindstone-core/src/doctor/env-local.ts|    if (stat.size > ENV_LOCAL_MAX_BYTES) return|    if (stat.size > ENV_LOCAL_MAX_BYTES * 1024) return
the doctor crashes (crash proof: never a kill)|crash|packages/mindstone-core/src/doctor/env-local.ts|  const path = join(runtimeDir, "env.local");\n  let fd: number;|  const path = join(runtimeDir, "env.local");\n  if (path) throw new Error("mutation: the doctor crashes");\n  let fd: number;
the doctor reads env.local from another folder|E1|packages/mindstone-core/src/doctor/doctor.ts|    const envLocal = envLocalExportStatus(paths.runtimeDir);|    const envLocal = envLocalExportStatus(paths.dataDir);
an all-exported env.local gets no pass line|E5|packages/mindstone-core/src/doctor/doctor.ts|      } else if (envLocal.uncheckedFrom === undefined && envLocal.unclosedQuoteLine === undefined) {|      } else if (false) {
a pass in spite of lines the doctor didn't read|E16|packages/mindstone-core/src/doctor/doctor.ts|      } else if (envLocal.uncheckedFrom === undefined && envLocal.unclosedQuoteLine === undefined) {|      } else {
the line-onward-not-checked warning isn't shown|E14|packages/mindstone-core/src/doctor/doctor.ts|      if (envLocal.uncheckedFrom !== undefined) {|      if (envLocal.uncheckedFrom === -1) {
the never-closed-quote warning isn't shown|E15|packages/mindstone-core/src/doctor/doctor.ts|      if (envLocal.unclosedQuoteLine !== undefined) {|      if (envLocal.unclosedQuoteLine === -1) {
the line-number space warning isn't shown|E12|packages/mindstone-core/src/doctor/doctor.ts|      if (spaces.length > 0) {|      if (spaces.length > 99) {
an env.local that can't be read gets no line|E11|packages/mindstone-core/src/doctor/doctor.ts|    } else if (envLocal.state === "unreadable") {|    } else if (envLocal.state === "unreadable" && envLocal.code === "never") {
an env.local over the cap gets no line|E13|packages/mindstone-core/src/doctor/doctor.ts|    } else if (envLocal.state === "tooLarge") {|    } else if (envLocal.state === "tooLarge" && envLocal.bytes < 0) {
fail closed: a value the doctor can't read is skipped, not a stop|E14|packages/mindstone-core/src/doctor/env-local.ts|    if (value.kind === "unsupported") {\n      uncheckedFrom = lineNumber;\n      break;\n    }|    if (value.kind === "unsupported") {\n      index += 1;\n      continue;\n    }
fail closed: a command the doctor can't read is skipped (read with a here-document)|E14|packages/mindstone-core/src/doctor/env-local.ts|      uncheckedFrom = lineNumber; // a command the doctor doesn't read\n      if (LOADER_SKIPS.test(rest)) uncheckedReason = "declare";\n      break;|      index += 1; // a command the doctor doesn't read\n      continue;
fail closed: "$(" inside double quotes is read as text|E14|packages/mindstone-core/src/doctor/env-local.ts|          if (line[at + 1] === "(") return UNSUPPORTED;|          if (line[at + 1] === "(") { at += 2; continue; }
fail closed: "${" with more than a name is read as text|E14|packages/mindstone-core/src/doctor/env-local.ts|          if (!quotedParameter) return UNSUPPORTED;|          if (!quotedParameter) { at += 1; continue; }
fail closed: $'...' is read as a plain $ and a quote|E14|packages/mindstone-core/src/doctor/env-local.ts|      if (line[at + 1] === "'") return UNSUPPORTED;|      if (line[at + 1] === "'") { at += 1; continue; }
fail closed: a backslash at the end of a line ends the value|E14|packages/mindstone-core/src/doctor/env-local.ts|      if (at === line.length - 1) return UNSUPPORTED;|      if (at === line.length - 1) return { kind: "ok", end: index };
fail closed: an array's parenthesis is read as text|E14|packages/mindstone-core/src/doctor/env-local.ts|const UNQUOTED_SPECIAL = new Set(["(", ")", |const UNQUOTED_SPECIAL = new Set([
text from env.local in the CLI's line (a name beside each line number)|E10|packages/mindstone-core/src/doctor/env-local.ts|.map((entry) => entry.line),|.map((entry) => (entry.line + entry.name) as unknown as number),
text from env.local in the JSON detail (the file's text after the path)|E10|packages/mindstone-core/src/doctor/env-local.ts|    return { state: "read", path, ...scanEnvLocal(readFileSync(fd, "utf-8")) };|    return ((text: string) => ({ state: "read" as const, path: path + text, ...scanEnvLocal(text) }))(readFileSync(fd, "utf-8"));
text from env.local in a JSON-only field (not printed by the CLI)|E10|packages/mindstone-core/src/doctor/doctor.ts|MSA_ALLOW_HOST_PROVIDER_ENV=1 (docs/operations/ISOLATION.md)`,\n        );|MSA_ALLOW_HOST_PROVIDER_ENV=1 (docs/operations/ISOLATION.md)`,\n        );\n        Object.assign(checks[checks.length - 1]!, { source: readFileSync(envLocal.path, "utf-8") });
text from env.local in a field only GET /admin/doctor adds|E10|packages/mindstone-gateway/src/index.ts|          title: maskInlineSecrets(entry.title),|          title: maskInlineSecrets(entry.title),\n          ...(entry.id === "runtime.envLocal" ? (() => { try { return { raw: readFileSync(join(runtimePathsFromEnv().runtimeDir, "env.local"), "utf-8") }; } catch { return {}; } })() : {}),
the bare CLI lets env.local override the environment (a loader, not the doctor)|D3|packages/mindstone-cli/bin/mindstone.js|    if (process.env[key] !== undefined) continue;\n|
the bare CLI doesn't give MINDSTONE_AGENT_GATEWAY_HOST a default first (a loader)|D4|packages/mindstone-cli/bin/mindstone.js|  setDefault("MINDSTONE_AGENT_GATEWAY_HOST", "127.0.0.1");\n|
the bare CLI keeps the terminal's hosted provider keys (a loader)|D5|packages/mindstone-cli/bin/mindstone.js|      delete process.env[name];|      void name;
scripts/env.sh exports every assignment (a loader, not the doctor)|D1|scripts/env.sh|  source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null|  set -a; source "${MINDSTONE_AGENT_RUNTIME_DIR}/env.local" >/dev/null 2>/dev/null; set +a
scripts/env.sh keeps the terminal's OPENAI_API_KEY (a loader)|D1c|scripts/env.sh|  unset OPENAI_API_KEY {PIPE}{PIPE} true\n|
the docs leave out a hosted key scripts/env.sh unsets|DOC1|docs/operations/ISOLATION.md|`GROQ_API_KEY`, |
EOT

killed=0
crash_proofs=0
dist_dirty=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  restore
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  # A mutant of TypeScript is built; any other (the bin, env.sh) runs on a clean build, made again after a built mutant.
  if [[ "${file}" == *.ts || "${dist_dirty}" == "1" ]]; then
    if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
    dist_dirty=0
    [[ "${file}" == *.ts ]] && dist_dirty=1
  fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
    continue
  fi
  result="$(verdict "${expect}")"
  if [[ "${expect}" == "crash" ]]; then
    if [[ "${result}" == "crash" ]]; then
      crash_proofs=$((crash_proofs + 1))
      echo "crash proof: ${name}: counted as a crash, not a kill [$(grep -m1 '^CRASH ' "${WORK}/smoke.log" | cut -c1-120)] (its log also has a FAIL E1 line: $(grep -qE '^FAIL E1: ' "${WORK}/smoke.log" && echo yes || echo no))"
    else
      survived+=("${name} (should be counted as a crash, was: ${result})")
      echo "CRASH PROOF FAILED: ${name}: ${result}"
    fi
  elif [[ "${result}" == "killed" ]]; then
    killed=$((killed + 1))
    echo "killed: ${name} [$(for one in ${expect//+/ }; do grep -m1 -E "^FAIL ${one}: " "${WORK}/smoke.log" | cut -c1-150; done | tr '\n' ' ')]"
  elif [[ "${result}" == "crash" ]]; then
    survived+=("${name} (crashed: a crash is never a kill)")
    echo "NOT KILLED (crashed): ${name}: $(grep -m1 -E '^CRASH ' "${WORK}/smoke.log" | cut -c1-160)"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish doctor-env-local "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 || ${crash_proofs} -ne 1 ]]; then
  echo "env.local doctor line mutation check failed: ${killed} killed, ${crash_proofs} crash proof(s), ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "env.local doctor line mutation check passed: all ${killed} mutants killed by name, and the crash proof was counted as a crash."
