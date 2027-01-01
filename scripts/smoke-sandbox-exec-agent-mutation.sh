#!/usr/bin/env bash
# Mutation check for the exec server's per-agent mode (#396): each per-agent rule in sandbox/server.mjs (and the
# guard's timeouts per kind) is broken in a copy of the tree, and scripts/smoke-sandbox-exec-agent.sh must fail on the
# row named for that mutant (its text in the smoke's output; a failure on some other row is not a kill). Nothing is
# built. The working tree is never changed. One mutant at a time. #618's own confinement mutants are re-run in
# per-agent mode by SANDBOX_PER_AGENT=1 ONLY='S.*' scripts/smoke-project-folder-mutation.sh (PJL1).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-sandbox-exec-agent-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Exec server per-agent mutation check =="

copy_tree() {
  rm -rf "${WORK}/tree"
  mkdir -p "${WORK}/tree/scripts"
  rsync -a sandbox/ "${WORK}/tree/sandbox/"
  cp scripts/smoke-sandbox-exec-agent.sh scripts/smoke-sandbox-exec-agent.mjs "${WORK}/tree/scripts/"
}
# 0 when the smoke passes, by its own pass line as well as its exit code.
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-sandbox-exec-agent.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -qF "Exec server per-agent smoke test passed." "${WORK}/smoke.log"
}

if ! anchors_only; then
  copy_tree
  run_smoke || { echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; }
  echo "unmutated copy: the smoke passes"
fi

# name | the row that must fail (text in the smoke's output) | file | text to find (exactly once; \n is a line break,
# {PIPE} is a "|", and {AND} separates several edits of the file, each found exactly once) | replacement (the same
# number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
R15 the token file is read in per-agent mode|FAIL EX2 the shared token file's token is refused: the file isn't read in per-agent mode|sandbox/server.mjs|  if (PER_AGENT) {\n    const header|  if (false) {\n    const header
R28 NO_PROXY names the gateway in per-agent mode|FAIL EX2 commands reach egress as this sandbox with its credential, and NO_PROXY doesn't name the gateway|sandbox/server.mjs|const NO_PROXY = PER_AGENT ? "localhost,127.0.0.1" : "gateway,localhost,127.0.0.1";|const NO_PROXY = "gateway,localhost,127.0.0.1";
the proxy isn't told which sandbox asks|FAIL EX2 commands reach egress as this sandbox with its credential, and NO_PROXY doesn't name the gateway|sandbox/server.mjs|const PROXY_URL = EGRESS_PROXY && PER_AGENT ? |const PROXY_URL = false ? 
D2 the command's OOM score isn't raised|FAIL EX4 a command, and what it starts, run with an OOM score of 1000|sandbox/server.mjs|    const argv = PER_AGENT ? ["-c", OOM_FIRST, "bash", body.command] : ["-c", body.command];|    const argv = ["-c", body.command];
D2 the OOM score is written to another file|FAIL EX4 a command, and what it starts, run with an OOM score of 1000|sandbox/server.mjs|echo 1000 >/proc/self/oom_score_adj|echo 1000 >/proc/self/oom_adj_x
R31 the policy timeout for a ca- sandbox|FAIL EX3 a ca- sandbox keeps today's default 300 and maximum 1800|sandbox/control/guard.mjs|user ? limits.commandTimeoutSeconds : Math.min(CONFIGURED_DEFAULT_TIMEOUT, limits.commandTimeoutSeconds)|limits.commandTimeoutSeconds
the maximum timeout isn't applied|FAIL EX3 a ua- sandbox asked for 1800 s gets the policy's value (here 2 s)|sandbox/server.mjs|  timeoutS = Math.min(timeoutS, MAX_TIMEOUT_S);\n|
R25 SANDBOX_PROJECT_EXPECT is ignored|FAIL PJL2 another inode than the host approved: a read of a file in the project answers ENOPROJECT|sandbox/server.mjs|  if (engine !== "native-linux") return "";|  if (engine !== "native-linux" {PIPE}{PIPE} true) return "";
R25 the check isn't made at the entry point|FAIL PJL2 another inode than the host approved: a command whose working folder is /tmp answers ENOPROJECT|sandbox/server.mjs|    const changed = await identityProblem();\n    if (changed) { req.resume();|    const changed = "";\n    if (changed) { req.resume();
R25 the check only in confineWrite (reads not checked)|FAIL PJL2 another inode than the host approved: a read of a file in the project answers ENOPROJECT|sandbox/server.mjs|    const changed = await identityProblem();\n    if (changed) { req.resume();{AND}  const state = await projectState();\n  if (state.problem) throw refusal(503|    const changed = "";\n    if (changed) { req.resume();{AND}  const state = await projectState();\n  if (await identityProblem()) throw refusal(503, "ENOPROJECT", "sandbox: the project folder changed since it was approved");\n  if (state.problem) throw refusal(503
R25 reads aren't checked|FAIL PJL2 another inode than the host approved: a read of a file outside the project answers ENOPROJECT|sandbox/server.mjs|  if (url.pathname !== "/v1/project") {|  if (url.pathname !== "/v1/project" && url.pathname !== "/v1/read") {
R25 MIME probes aren't checked|FAIL PJL2 another inode than the host approved: a MIME probe answers ENOPROJECT|sandbox/server.mjs|  if (url.pathname !== "/v1/project") {|  if (url.pathname !== "/v1/project" && url.pathname !== "/v1/mime") {
R25 access checks aren't checked|FAIL PJL2 another inode than the host approved: an access check for reading answers ENOPROJECT|sandbox/server.mjs|  if (url.pathname !== "/v1/project") {|  if (url.pathname !== "/v1/project" && url.pathname !== "/v1/access") {
the inode isn't compared|FAIL PJL2 another inode than the host approved: a read of a file in the project answers ENOPROJECT|sandbox/server.mjs|  if (String(info.dev) === device && String(info.ino) === inode) return "";|  if (String(info.dev) === device) return "";
the device isn't compared|FAIL PJL2 another device than the host approved: a read answers ENOPROJECT|sandbox/server.mjs|  if (String(info.dev) === device && String(info.ino) === inode) return "";|  if (String(info.ino) === inode) return "";
a link isn't followed to the folder|FAIL PJL2 a link to the approved folder is the approved folder|sandbox/server.mjs|    info = await stat(PROJECT_DIR, { bigint: true });|    info = await lstat(PROJECT_DIR, { bigint: true });
/v1/project doesn't name the problem|FAIL PJL2 /v1/project still answers, and names the problem|sandbox/server.mjs|      if (changed && !state.problem) state.problem = |      if (false) state.problem = 
a malformed token hash starts|FAIL EX2 per-agent mode with a token hash that isn't 64 lower-case hex refuses to start|sandbox/server.mjs|  if (!/^[0-9a-f]{64}$/.test(TOKEN_SHA256)) problems.push(|  if (false) problems.push(
an id that isn't a sandbox id starts|FAIL EX2 per-agent mode with an id that isn't a sandbox id refuses to start|sandbox/server.mjs|  if (!/^(ua-[a-z0-9]{1,37}{PIPE}ca-[0-9a-f]{20})$/.test(SANDBOX_ID)) problems.push(|  if (false) problems.push(
no credential starts|FAIL EX2 per-agent mode with no credential refuses to start|sandbox/server.mjs|  if (!/^[A-Za-z0-9_-]{43}$/.test(EGRESS_CREDENTIAL)) problems.push(|  if (false) problems.push(
a project folder with no identity starts|FAIL PJL2 a project folder with no identity refuses to start|sandbox/server.mjs|  if (PROJECT_DIR && !/^(native-linux{PIPE}vm):|  if (false && !/^(native-linux{PIPE}vm):
R15 an empty token passes when its hash is set|FAIL EX2 an empty token is refused, even with its hash in the environment|sandbox/server.mjs|    if (given.length < 32) return false;\n    return timingSafeEqual(sha(given), Buffer.from(TOKEN_SHA256, "hex"));|    return timingSafeEqual(sha(given), Buffer.from(TOKEN_SHA256, "hex"));
SHLVL isn't put back|FAIL EX4 a command's shell has the same $0, $# and SHLVL as in shared mode (/bin/bash, 0, 1)|sandbox/server.mjs|export SHLVL=0; |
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
if anchors_only; then anchors_finish sandbox-exec-agent "exactly once"; fi
# A run that killed nothing proves nothing.
if [[ ${killed} -eq 0 ]]; then echo "Exec server per-agent mutation check failed: no mutant was killed."; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Exec server per-agent mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Exec server per-agent mutation check passed: all ${killed} mutants killed by name."
