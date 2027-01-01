#!/usr/bin/env bash
# Mutation check for the sandbox contract (#396): the validator (sandbox/control/contract.mjs), the guard's call schema
# and the engine request schema. Each rule is broken in a copy of the tree, and scripts/smoke-sandbox-contract.sh must
# fail on the row named for that mutant (its text in the smoke's output; a failure on some other row is not a kill).
# Nothing is built: the contract is plain JavaScript and JSON. The working tree is never changed. One mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-sandbox-contract-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Sandbox contract mutation check =="

copy_tree() {
  rm -rf "${WORK}/tree"
  mkdir -p "${WORK}/tree/scripts" "${WORK}/tree/docs/refactor"
  rsync -a sandbox/ "${WORK}/tree/sandbox/"
  cp scripts/smoke-sandbox-contract.sh scripts/smoke-sandbox-contract.mjs "${WORK}/tree/scripts/"
  cp docs/refactor/MULTI_USER_AGENTS_DESIGN.md "${WORK}/tree/docs/refactor/"
}
# 0 when the smoke passes, by its own pass line as well as its exit code.
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-sandbox-contract.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -qF "Sandbox contract smoke test passed." "${WORK}/smoke.log"
}

if ! anchors_only; then
  copy_tree
  run_smoke || { echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; }
  echo "unmutated copy: the smoke passes"
fi

# name | the row that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line break and
# {PIPE} is a "|", in both the text and its replacement) | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the validator ignores additionalProperties false|FAIL C3 a call with an extra key is refused|sandbox/control/contract.mjs|        if (schema.additionalProperties === false) errors.push|        if (false) errors.push
the validator ignores patterns|FAIL C3 a ua- id in upper case is refused|sandbox/control/contract.mjs|    if (schema.pattern !== undefined && !new RegExp|    if (false && !new RegExp
oneOf accepts a value that matches two branches|FAIL C9 a value matching two oneOf branches is refused|sandbox/control/contract.mjs|    if (matched !== 1) errors.push|    if (matched < 1) errors.push
const ignores keys the value has and the const doesn't|FAIL C9 an object with a key the const doesn't have is refused|sandbox/control/contract.mjs|  return ka.length === kb.length && ka.every((k) => Object.hasOwn(b, k) && deepEqual(a[k], b[k]));|  return kb.every((k) => deepEqual(a[k], b[k]));
integers and numbers are one type|FAIL C9 1.5 is not an integer|sandbox/control/contract.mjs|  if (type === "number") return actual === "number" {PIPE}{PIPE} actual === "integer";|  if (type === "number" {PIPE}{PIPE} type === "integer") return actual === "number" {PIPE}{PIPE} actual === "integer";
a schema may use a keyword the validator doesn't check|FAIL C1 a schema using format is refused at load|sandbox/control/contract.mjs|    if (!CHECKED_KEYWORDS.includes(key) && !ANNOTATION_KEYWORDS.includes(key)) {|    if (false) {
the ca- rule drops its separator|FAIL C8 default gives ca-8b7bf71d41eeef49e327|sandbox/control/contract.mjs|`mindstone-configured-agent\0${configuredId}`|`mindstone-configured-agent${configuredId}`
a ua- id may be 41 characters|FAIL C3 a ua- id of 41 characters is refused|sandbox/control/guard-rpc.schema.json|      "pattern": "^(ua-[a-z0-9]{1,37}{PIPE}ca-[0-9a-f]{20})$"|      "pattern": "^(ua-[a-z0-9]{1,38}{PIPE}ca-[0-9a-f]{20})$"
the token hash may be longer than 64|FAIL C3 a 65-character token hash is refused|sandbox/control/guard-rpc.schema.json|        "tokenSha256": { "type": "string", "pattern": "^[0-9a-f]{64}$" },|        "tokenSha256": { "type": "string", "pattern": "^[0-9a-f]{64,}$" },
a guard answer may carry any error|FAIL C7 a refusal with an unknown code is refused|sandbox/control/guard-rpc.schema.json|            "error": { "$ref": "#/$defs/errorCode" },|            "error": { "type": "string" },
HostConfig takes any key|FAIL C6 HostConfig.Binds added is refused|sandbox/control/engine-requests.schema.json|      "additionalProperties": false,\n      "properties": {\n        "Init": { "const": true },|      "properties": {\n        "Init": { "const": true },
a container may be privileged|FAIL C5 R4 Privileged is refused|sandbox/control/engine-requests.schema.json|        "Privileged": { "const": false },|        "Privileged": { "type": "boolean" },
IpcMode may be left to the daemon|FAIL C5 R4 IpcMode absent is refused|sandbox/control/engine-requests.schema.json|        "SecurityOpt",\n        "IpcMode",\n|        "SecurityOpt",\n
Env may carry NODE_OPTIONS|FAIL C5 R4 Env gains NODE_OPTIONS is refused|sandbox/control/engine-requests.schema.json|SANDBOX_PROJECT_EXPECT=(native-linux{PIPE}vm):[0-9]{1,20}:[0-9]{1,20})$"|SANDBOX_PROJECT_EXPECT=(native-linux{PIPE}vm):[0-9]{1,20}:[0-9]{1,20}{PIPE}NODE_OPTIONS=.*)$"
a container may join a second network|FAIL C5 R4 a second network is refused|sandbox/control/engine-requests.schema.json|              "maxProperties": 1,\n|
a sandbox network may have a route out|FAIL C5 R4b Internal false is refused|sandbox/control/engine-requests.schema.json|        "Internal": { "const": true },|        "Internal": { "type": "boolean" },
the container list may leave out stopped containers|FAIL C5 R4c the container list without all is refused|sandbox/control/engine-requests.schema.json|          "required": ["all", "filters"],\n          "additionalProperties": false,\n          "properties": { "all": { "const": "true" }, "filters": { "$ref": "#/$defs/installFilter" } }|          "required": ["filters"],\n          "additionalProperties": false,\n          "properties": { "all": { "const": "true" }, "filters": { "$ref": "#/$defs/installFilter" } }
egress may be connected under another alias|FAIL C5 R4c connect with another alias is refused|sandbox/control/engine-requests.schema.json|                  "properties": { "Aliases": { "const": ["egress"] } }|                  "properties": { "Aliases": { "type": "array" } }
a disconnect may leave out Force|FAIL C5 R4c disconnect without Force is refused|sandbox/control/engine-requests.schema.json|"Force": { "const": true }|"Force": { "type": "boolean" }
a restart policy may carry retries|FAIL C5 R4 a restart policy with retries is refused|sandbox/control/contract.mjs|  return ka.length === kb.length && ka.every((k) => Object.hasOwn(b, k) && deepEqual(a[k], b[k]));|  return kb.length <= ka.length && kb.every((k) => Object.hasOwn(a, k) && deepEqual(a[k], b[k]));
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name expect file find replace; do
  [[ -n "${name}" ]] || continue
  if ! anchors_only; then copy_tree; fi
  target="${WORK}/tree/${file}"
  if anchors_only; then mkdir -p "$(dirname "${target}")"; cp "${PROJECT_ROOT}/${file}" "${target}"; fi
  if ! python3 - "${target}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda text: text.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then
    if anchors_only; then anchors_stale "${name}" "text not found once"; continue; fi
    broken+=("${name} (text not found once)"); continue
  fi
  if anchors_only; then anchors_ok; continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qF "${expect}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} [${expect}]"
  else
    survived+=("${name} (the smoke failed, but not on: ${expect})")
    echo "NOT KILLED BY NAME: ${name}: $(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish sandbox-contract "exactly once"; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Sandbox contract mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Sandbox contract mutation check passed: all ${killed} mutants killed by name."
