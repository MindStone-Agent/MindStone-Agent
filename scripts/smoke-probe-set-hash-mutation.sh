#!/usr/bin/env bash
# Mutation check for the probe set hashes (#882): each guard is turned off in a copy of the tree and
# scripts/smoke-probe-set-hash.sh must fail. A guard whose removal leaves the smoke green is reported and fails this
# check. Every mutant must parse (node --check); a mutant that doesn't is a failure of this check, not a kill. The working
# tree stays as it is: mutants run in a temporary copy that links node_modules and vendor. Binds no port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-probe-set-hash-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Probe set hash mutation check =="

if ! anchors_only; then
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
fi

# Nothing is built: the smoke runs only --cases-hash, which runs before probe-decision.mjs loads the core dist (a mutant
# that loads it first is killed by the smoke's no-build row).
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-probe-set-hash.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  [[ "$(tail -n 1 "${WORK}/smoke.log")" == "Probe set hash smoke test passed." ]]
}
restore() { rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"; }

if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of
# the same file, each found exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the cases hash includes a description|scripts/probe-set-hash.mjs|export const PROBE_SET_TOP_LEVEL_PROSE_KEYS = ["about", "description", "scoring"];|export const PROBE_SET_TOP_LEVEL_PROSE_KEYS = ["scoring"];
the cases hash drops a gold field|scripts/probe-set-hash.mjs|const isProse = (key, value, depth) =>\n|const isProse = (key, value, depth) => key === "add" {PIPE}{PIPE}\n
keys hashed in file order|scripts/probe-set-hash.mjs|Object.keys(value).sort().map(|Object.keys(value).map(
a why is left out only at the top of a case|scripts/probe-set-hash.mjs|  (key === PROBE_SET_ANY_DEPTH_PROSE_KEY && typeof value === "string")|  (key === PROBE_SET_ANY_DEPTH_PROSE_KEY && typeof value === "string" && depth <= 2)
a why that isn't a string is left out|scripts/probe-set-hash.mjs|  (key === PROBE_SET_ANY_DEPTH_PROSE_KEY && typeof value === "string")|  (key === PROBE_SET_ANY_DEPTH_PROSE_KEY)
a top-level prose key that isn't a string is left out|scripts/probe-set-hash.mjs|PROBE_SET_TOP_LEVEL_PROSE_KEYS.includes(key) && typeof value === "string")|PROBE_SET_TOP_LEVEL_PROSE_KEYS.includes(key))
--cases-hash needs a model|scripts/probe-decision.mjs|if (args.includes("--cases-hash")) {|if (args.includes("--cases-hash") && model) {
a top-level prose key is left out at any depth|scripts/probe-set-hash.mjs|  {PIPE}{PIPE} (depth === 0 && PROBE_SET_TOP_LEVEL_PROSE_KEYS|  {PIPE}{PIPE} (PROBE_SET_TOP_LEVEL_PROSE_KEYS
a number too large for a double hashes as null|scripts/probe-set-hash.mjs|  if (typeof value === "number" && !Number.isFinite(value)) throw new Error("a number too large for a double (JSON.stringify would write it as null)");\n|
a __proto__ key is lost|scripts/probe-set-hash.mjs|      const kept = Object.create(null);|      const kept = {};
a key path is printed raw|scripts/probe-set-hash.mjs|parts.push(`${printable(path)} (top level)`);{AND}group.paths.push(`${printable(path)} x${count}`);|parts.push(`${path} (top level)`);{AND}group.paths.push(`${path} x${count}`);
the set path is printed raw|scripts/probe-decision.mjs|  console.log(`set ${printable(casesHashPath)}`);|  console.log(`set ${casesHashPath}`);
--cases-hash with no path isn't named|scripts/probe-decision.mjs|  if (!casesHashPath) {|  if (false) {
a path that isn't a regular file is read|scripts/probe-decision.mjs|    if (!stat.isFile()) throw new Error("not a regular file");\n|
a FIFO's open waits for a writer|scripts/probe-decision.mjs|fsConstants.O_RDONLY {PIPE} fsConstants.O_NONBLOCK {PIPE}|fsConstants.O_RDONLY {PIPE}
a file that grows while it is read is taken|scripts/probe-decision.mjs|    if (n > stat.size) throw new Error(`it grew past ${stat.size} bytes while it was read`);\n|
a file that gives fewer bytes than its size is taken|scripts/probe-decision.mjs|    if (n < stat.size) throw new Error(`it gave ${n} of its ${stat.size} bytes (it shrank while it was read, or it isn't a file on disk)`);\n|
--cases-hash loads the built core first|scripts/probe-decision.mjs|  const casesHashPath = arg("cases-hash");|  await import("../packages/mindstone-core/dist/index.js");\n  const casesHashPath = arg("cases-hash");
strings normalized to NFC|scripts/probe-set-hash.mjs|  return JSON.stringify(value);\n}|  return JSON.stringify(typeof value === "string" ? value.normalize("NFC") : value);\n}
strings trimmed|scripts/probe-set-hash.mjs|  return JSON.stringify(value);\n}|  return JSON.stringify(typeof value === "string" ? value.trim() : value);\n}
strings lowercased|scripts/probe-set-hash.mjs|  return JSON.stringify(value);\n}|  return JSON.stringify(typeof value === "string" ? value.toLowerCase() : value);\n}
a null is dropped|scripts/probe-set-hash.mjs|        if (isProse(key, item, depth)) {|        if (item === null {PIPE}{PIPE} isProse(key, item, depth)) {
keys sorted by locale|scripts/probe-set-hash.mjs|Object.keys(value).sort().map(|Object.keys(value).sort((a, b) => a.localeCompare(b)).map(
a line separator in a key is printed raw|scripts/probe-set-hash.mjs| {PIPE}{PIPE} code === 0x2028 {PIPE}{PIPE} code === 0x2029\n|\n
the separators JSON.stringify leaves are printed raw|scripts/probe-set-hash.mjs|  return [...JSON.stringify(text)].map(|  return JSON.stringify(text);\n  [].map(
bidi and zero-width characters in a key are printed raw|scripts/probe-set-hash.mjs|\n  {PIPE}{PIPE} (code >= 0x202a && code <= 0x202e) {PIPE}{PIPE} (code >= 0x2066 && code <= 0x2069) {PIPE}{PIPE} (code >= 0x200b && code <= 0x200f) {PIPE}{PIPE} code === 0xfeff;|;
a refused path's system message is printed raw|scripts/probe-decision.mjs|(${printable(error instanceof Error ? error.message : String(error))})|(${error instanceof Error ? error.message : String(error)})
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  target="${WORK}/tree/${file}"
  if anchors_only; then
    # Anchors only: each mutant edits a fresh copy outside the tree, so the working tree stays untouched.
    target="${WORK}/anchor-copy"
    cp "${PROJECT_ROOT}/${file}" "${target}" 2>/dev/null || { anchors_stale "${name}" "no file ${file}"; continue; }
  else
    restore
  fi
  if ! python3 - "${target}" "${find}" "${replace}" <<'PY'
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
  then
    if anchors_only; then anchors_stale "${name}" "text not found once"; continue; fi
    broken+=("${name} (text not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  node --check "${target}" 2>"${WORK}/parse.log" || { broken+=("${name} (does not parse)"); continue; }
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # Which rows failed (H*), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL H[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish probe-set-hash "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Probe set hash mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Probe set hash mutation check passed: all ${killed} mutants killed."
