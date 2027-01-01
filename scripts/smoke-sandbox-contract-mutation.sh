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
the validator ignores additionalProperties|FAIL C3 a call with an extra key is refused|sandbox/control/contract.mjs|      else if (schema.additionalProperties !== undefined) {|      else if (false) {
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
a restart policy may carry retries|FAIL C5 R4 a restart policy with retries is refused|sandbox/control/engine-requests.schema.json|        "RestartPolicy": { "const": { "Name": "no" } },|        "RestartPolicy": { "type": "object" },
a sandbox may join a network that isn't a sandbox's|FAIL C5 R4 an endpoint on a network that isn't named as a sandbox network is refused|sandbox/control/engine-requests.schema.json|              "propertyNames": { "$ref": "#/$defs/sandboxName" },\n|
the validator ignores propertyNames|FAIL C9 propertyNames is checked|sandbox/control/contract.mjs|    if (schema.propertyNames !== undefined) for|    if (false) for
a .git bind may be writable|FAIL C5 R4 a writable .git bind is refused|sandbox/control/engine-requests.schema.json|                  "ReadOnly": { "const": true },\n                  "BindOptions"|                  "ReadOnly": { "type": "boolean" },\n                  "BindOptions"
HostConfig declares CapAdd|FAIL C6 HostConfig declares only the template's keys|sandbox/control/engine-requests.schema.json|        "Privileged": { "const": false },|        "Privileged": { "const": false },\n        "CapAdd": { "type": "array" },
the validator ignores maxItems|FAIL C5 R4 a second alias is refused|sandbox/control/contract.mjs|    if (schema.maxItems !== undefined && value.length > schema.maxItems)|    if (false && value.length > schema.maxItems)
the validator ignores minItems|FAIL C5 R4 Env of four variables is refused|sandbox/control/contract.mjs|    if (schema.minItems !== undefined && value.length < schema.minItems)|    if (false && value.length < schema.minItems)
the validator ignores minProperties|FAIL C5 R4 no endpoint is refused|sandbox/control/contract.mjs|    if (schema.minProperties !== undefined && keys.length < schema.minProperties)|    if (false && keys.length < schema.minProperties)
the validator ignores maxLength|FAIL C9 maxLength is checked|sandbox/control/contract.mjs|    if (schema.maxLength !== undefined && length > schema.maxLength)|    if (false && length > schema.maxLength)
the validator ignores enum|FAIL C7 a refusal with an unknown code is refused|sandbox/control/contract.mjs|  if (schema.enum !== undefined && !schema.enum.some|  if (false && !schema.enum.some
the validator ignores items|FAIL C9 items is checked for every element|sandbox/control/contract.mjs|    if (schema.items !== undefined) value.forEach|    if (false) value.forEach
the validator ignores allOf|FAIL C5 R4 a ua- sandbox with the skills mount is refused|sandbox/control/contract.mjs|  if (schema.allOf !== undefined) for|  if (false) for
a User agent's sandbox may mount skill files|FAIL C5 R4 a ua- sandbox with the skills mount is refused|sandbox/control/engine-requests.schema.json|            "Mounts": false,\n|
a $ref resolves through the prototype|FAIL C1 a $ref to #/$defs/constructor is refused at load|sandbox/control/contract.mjs|  return isPlainObject(root.$defs) && Object.hasOwn(root.$defs, name) ? root.$defs[name] : undefined;|  return root.$defs?.[name];
keyword values of the wrong shape are accepted|FAIL C1 maxLength given as a string is refused at load|sandbox/control/contract.mjs|    if (COUNT_KEYWORDS.has(key) && !(Number.isInteger(value) && value >= 0)) throw|    if (false) throw
a $ref that doesn't resolve passes load|FAIL C1 a $ref that doesn't resolve is refused at load|sandbox/control/contract.mjs|  assertRefsResolve(root, root, "#");\n|
the loaded schemas can be changed|FAIL C1 the loaded schemas are frozen|sandbox/control/contract.mjs|  return deepFreeze(JSON.parse(|  return (JSON.parse(
a configured agent's label may sit on a User agent's network|FAIL C5 R4 a ca- label on a ua- network with the project bind is refused|sandbox/control/engine-requests.schema.json|        "NetworkingConfig": { "$ref": "#/$defs/configuredAgentEndpoints" },\n        "HostConfig": { "type": "object", "properties": { "NetworkMode": { "type": "string", "pattern": "-sbx-ca-[0-9a-f]{20}$" } } }|        "HostConfig": { "type": "object" }
a User agent's label may sit on a configured agent's network|FAIL C5 R4 a ua- label on a ca- network is refused|sandbox/control/engine-requests.schema.json|        "NetworkingConfig": { "$ref": "#/$defs/userAgentEndpoints" },\n        "HostConfig": {\n          "type": "object",\n          "properties": {\n            "NetworkMode": { "type": "string", "pattern": "-sbx-ua-[a-z0-9]{1,37}$" },\n|        "HostConfig": {\n          "type": "object",\n          "properties": {\n
a User agent's sandbox may carry other variables|FAIL C5 R4 a ua- sandbox with the project variables is refused|sandbox/control/engine-requests.schema.json|          "items": { "type": "string", "pattern": "^((SANDBOX_TOKEN_SHA256{PIPE}SANDBOX_DEFAULT_TIMEOUT_SECONDS{PIPE}SANDBOX_MAX_TIMEOUT_SECONDS{PIPE}MINDSTONE_SANDBOX_EGRESS_PROXY{PIPE}MINDSTONE_SANDBOX_EGRESS_CREDENTIAL)={PIPE}MINDSTONE_SANDBOX_ID=ua-)" }|          "items": { "type": "string" }
a configured agent's NetworkMode may be a User agent's network|FAIL C5 R4 a ca- sandbox whose NetworkMode is a ua- network is refused|sandbox/control/engine-requests.schema.json|"HostConfig": { "type": "object", "properties": { "NetworkMode": { "type": "string", "pattern": "-sbx-ca-[0-9a-f]{20}$" } } }|"HostConfig": { "type": "object" }
a configured agent's endpoint may be a User agent's network|FAIL C5 R4 a ca- sandbox whose endpoint is a ua- network is refused|sandbox/control/engine-requests.schema.json|"propertyNames": { "type": "string", "pattern": "-sbx-ca-[0-9a-f]{20}$" },|"propertyNames": { "type": "string" },
a configured agent may take a User agent's alias|FAIL C5 R4 a ca- sandbox under a ua- alias is refused|sandbox/control/engine-requests.schema.json|"items": { "type": "string", "pattern": "^sbx-ca-" }|"items": { "type": "string" }
a User agent's NetworkMode may be a configured agent's network|FAIL C5 R4 a ua- sandbox whose NetworkMode is a ca- network is refused|sandbox/control/engine-requests.schema.json|            "NetworkMode": { "type": "string", "pattern": "-sbx-ua-[a-z0-9]{1,37}$" },\n|
a User agent's endpoint may be a configured agent's network|FAIL C5 R4 a ua- sandbox whose endpoint is a ca- network is refused|sandbox/control/engine-requests.schema.json|"propertyNames": { "type": "string", "pattern": "-sbx-ua-[a-z0-9]{1,37}$" },|"propertyNames": { "type": "string" },
a User agent may take a configured agent's alias|FAIL C5 R4 a ua- sandbox under a ca- alias is refused|sandbox/control/engine-requests.schema.json|"items": { "type": "string", "pattern": "^sbx-ua-" }|"items": { "type": "string" }
a User agent's body may take a configured agent's name|FAIL C5 R4 a ua- body created under a configured agent's name is refused|sandbox/control/engine-requests.schema.json|{ "name": { "pattern": "-sbx-ua-[a-z0-9]{1,37}$" } }|{ "name": { "type": "string" } }
a configured agent's body may take a User agent's name|FAIL C5 R4 a ca- body with the project bind created under a User agent's name is refused|sandbox/control/engine-requests.schema.json|{ "name": { "pattern": "-sbx-ca-[0-9a-f]{20}$" } }|{ "name": { "type": "string" } }
a User agent's body may name a configured agent's id|FAIL C5 R4 a ua- body naming a ca- sandbox id is refused|sandbox/control/engine-requests.schema.json|{PIPE}MINDSTONE_SANDBOX_ID=ua-)" }|{PIPE}MINDSTONE_SANDBOX_ID=)" }
a configured agent's body may name a User agent's id|FAIL C5 R4 a ca- body naming a ua- sandbox id is refused|sandbox/control/engine-requests.schema.json|"pattern": "^(?!MINDSTONE_SANDBOX_ID=){PIPE}^MINDSTONE_SANDBOX_ID=ca-"|"pattern": "^"
the sandbox id may take any form|FAIL C5 R4 a sandbox id of another form is refused|sandbox/control/engine-requests.schema.json|{PIPE}MINDSTONE_SANDBOX_ID=(ua-[a-z0-9]{1,37}{PIPE}ca-[0-9a-f]{20}){PIPE}SANDBOX_PROJECT_DIR|{PIPE}MINDSTONE_SANDBOX_ID=.*{PIPE}SANDBOX_PROJECT_DIR
egress's address may carry anything after it|FAIL C7 an address with its prefix length is refused|sandbox/control/guard-rpc.schema.json|){3}$"\n    },\n    "ipv4Subnet"|){3}"\n    },\n    "ipv4Subnet"
a subnet may be any length|FAIL C7 a subnet past /32 is refused|sandbox/control/guard-rpc.schema.json|/(3[0-2]{PIPE}[12]?[0-9])$"|/[0-9]+$"
the image id may be in any case|FAIL C7 an image id in upper case is refused|sandbox/control/guard-rpc.schema.json|"imageId": { "description": "Contract version 2 (#396): the image id the guard pinned at its start, from state. Only ever compared, never pulled.", "type": "string", "pattern": "^sha256:[0-9a-f]{64}$" }|"imageId": { "description": "Contract version 2 (#396): the image id the guard pinned at its start, from state. Only ever compared, never pulled.", "type": "string", "pattern": "^sha256:[0-9A-Fa-f]{64}$" }
any runtime may be chosen|FAIL C5 R4 another runtime is refused|sandbox/control/engine-requests.schema.json|        "Runtime": { "const": "runsc" },|        "Runtime": { "type": "string" },
an image path may climb|FAIL C5 R4c an image path that climbs is refused|sandbox/control/engine-requests.schema.json|images/(?!.*\\.\\.)[A-Za-z0-9]|images/[A-Za-z0-9]
a ua- container may name a project|FAIL C5 R4 a ua- sandbox with a project label other than none is refused|sandbox/control/engine-requests.schema.json|, "com.mindstone.sandbox.project": { "const": "none" } } },| } },
the project label takes any form|FAIL C5 R4 a project label of another form is refused|sandbox/control/engine-requests.schema.json|              "pattern": "^(none{PIPE}(native-linux{PIPE}vm):[0-9]{1,20}:[0-9]{1,20})$"|              "pattern": "^.+$"
the project label isn't required|FAIL C5 R4 a missing project label is refused|sandbox/control/engine-requests.schema.json|            "com.mindstone.sandbox.limits",\n            "com.mindstone.sandbox.project"\n          ],|            "com.mindstone.sandbox.limits"\n          ],
a project id may be a path|FAIL C7 a project id that is a path is refused|sandbox/control/guard-rpc.schema.json|"type": "string", "pattern": "^(native-linux{PIPE}vm):[0-9]{1,20}:[0-9]{1,20}$" },|"type": "string", "pattern": "^.+$" },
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
