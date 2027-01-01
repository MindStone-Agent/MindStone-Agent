#!/usr/bin/env bash
# Mutation check for the egress proxy per agent (#396, S3): each per-agent rule in sandbox/egress/proxy.mjs is broken
# in a copy of the tree, and scripts/smoke-egress-agent.sh must fail on the row named for that mutant (its text in the
# smoke's output; a failure on some other row is not a kill). Nothing is built: the proxy is plain JavaScript, and the
# smoke's store and sync rows use this checkout's build. The working tree is never changed. One mutant at a time.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-egress-agent-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Egress per agent mutation check =="

copy_tree() {
  rm -rf "${WORK}/tree"
  mkdir -p "${WORK}/tree/scripts"
  rsync -a sandbox/ "${WORK}/tree/sandbox/"
  cp scripts/smoke-egress-agent.sh scripts/smoke-egress-agent.mjs "${WORK}/tree/scripts/"
}
# 0 when the smoke passes, by its own pass line as well as its exit code.
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 CORE_MODULE="${PROJECT_ROOT}/packages/mindstone-core/dist/index.js" SYNC_MODULE="${PROJECT_ROOT}/packages/mindstone-gateway/dist/egress-allow-sync.js" ./scripts/smoke-egress-agent.sh </dev/null >"${WORK}/smoke.log" 2>&1) || return 1
  grep -qF "Egress per agent smoke test passed." "${WORK}/smoke.log"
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
R17 the list chosen by the credential's user, not the network|FAIL EG6 (0.0.0.0) A's credential on B's network is refused 407, and A's list isn't used|sandbox/egress/proxy.mjs|  const id = arrival === undefined ? undefined : readNetworkMap().get(arrival);|  const id = basicCredentials(authorization)?.user;
R17 the credential check skipped|FAIL EG5 (::) a missing credential is refused 407, with a Basic challenge|sandbox/egress/proxy.mjs|  if (!matches) return { status: 407,|  if (false) return { status: 407,
R17 the user not checked against the network's sandbox|FAIL EG7 (::) a user that isn't the network's sandbox is refused 407, even with that network's credential|sandbox/egress/proxy.mjs| && credentials.user === id && | && 
S3 the id alone opens the list|FAIL S3 (::) the id alone (A's id, no password) never opens A's list: 407|sandbox/egress/proxy.mjs|credentials.password.length > 0\n    && timingSafeEqual(sha256(credentials.password), Buffer.from(entry.credentialSha256, "hex"));|true;
S3 the right id with any credential|FAIL S3 (::) the right id with the wrong credential gets 407|sandbox/egress/proxy.mjs|timingSafeEqual(sha256(credentials.password), Buffer.from(entry.credentialSha256, "hex"))|sha256(credentials.password).length === 32
R17 an unknown network answered from another list|FAIL EG4 (::) an arrival address no sandbox has is refused (403), even with A's credential for A's domain|sandbox/egress/proxy.mjs|  if (id === undefined) return { status: 403,|  if (id === undefined) return { list: [...allow.sandboxes.values()][0]?.list ?? parseAllowList([]) };\n  if (false) return { status: 403,
R17 the mapped form not made plain|FAIL EG11 A is found from the mapped form (::ffff:127.0.0.1) and the plain form (127.0.0.1) alike|sandbox/egress/proxy.mjs|  if (isIP(localAddress) === 6) return mappedIPv4(localAddress);\n|
no share per sandbox|FAIL EG9 a sandbox past its share of open connections is refused (503)|sandbox/egress/proxy.mjs|    if (id !== undefined && (perSandbox.get(id) ?? 0) >= maxPerSandbox) return false;\n|
the share not given back|FAIL EG9 the share is given back when the connections close|sandbox/egress/proxy.mjs|    if (id !== undefined) { const left|    if (false) { const left
the refusal names the owner in per-agent mode|FAIL EG10 a domain off the sandbox's list gets the neutral refusal, naming the proposal block|sandbox/egress/proxy.mjs|    if (perAgent) {|    if (false) {
revocation ignores a remapped network|FAIL EG10 A's network mapped to another sandbox closes A's open tunnel|sandbox/egress/proxy.mjs|    if (allow.version !== 2 {PIPE}{PIPE} networkMap.get(entry.arrival) !== entry.id) return false;|    if (allow.version !== 2) return false;
revocation ignores a new credential|FAIL EG10 A made again with another credential closes A's open tunnel|sandbox/egress/proxy.mjs|sandbox.credentialSha256 === entry.credentialSha256 && |
revocation ignores the sandbox's own list|FAIL EG10 a domain taken off A's list closes A's open tunnel to it|sandbox/egress/proxy.mjs|hostAllowed(entry.host, sandbox.list);|true;
no Basic challenge on a tunnel|FAIL EG5 (::) a missing credential is refused 407, with a Basic challenge|sandbox/egress/proxy.mjs|const challenge = status.startsWith("407") ? |const challenge = false ? 
the credential forwarded upstream|FAIL EG5 the forwarded request carries no Proxy-Authorization|sandbox/egress/proxy.mjs|["proxy-connection", "proxy-authorization", "connection",|["proxy-connection", "connection",
a failed read is remembered|FAIL EG4 a network map that can't be read refuses (403), and once readable again is read again|sandbox/egress/proxy.mjs|      cached = { mtimeMs: -1, size: -1, ino: -1, value };|      cached = { mtimeMs: stats.mtimeMs, size: stats.size, ino: stats.ino, value };
a version 1 file serves a mapped network|FAIL EG4 a version 1 file never serves a network mapped to a sandbox: the install list doesn't reach it (403)|sandbox/egress/proxy.mjs|    if (arrival !== undefined && (networkMap.failed {PIPE}{PIPE} networkMap.has(arrival))) return|    if (false) return
a refused tunnel stays open|FAIL EG4 a refused tunnel whose client keeps its side open and keeps sending is closed by the proxy within seconds|sandbox/egress/proxy.mjs|      const deadline = setTimeout(() => client.destroy(), 5_000);|      const deadline = setTimeout(() => {}, 5_000);
a version 1 file serves while the map can't be read|FAIL EG4 while the map can't be read, a version 1 file serves no network the map might list (403)|sandbox/egress/proxy.mjs|(networkMap.failed {PIPE}{PIPE} networkMap.has(arrival))|networkMap.has(arrival)
a sandbox with no entry answered from another list|FAIL EG4 a network mapped to a sandbox with no allow-list entry yet is refused (403), and gets no other list|sandbox/egress/proxy.mjs|  if (!entry) return { status: 403,|  if (!entry) return { list: [...allow.sandboxes.values()][0]?.list ?? parseAllowList([]) };\n  if (false) return { status: 403,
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
if anchors_only; then anchors_finish egress-agent "exactly once"; fi
# A run that killed nothing proves nothing.
if [[ ${killed} -eq 0 ]]; then echo "Egress per agent mutation check failed: no mutant was killed."; exit 1; fi

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Egress per agent mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Egress per agent mutation check passed: all ${killed} mutants killed by name."
