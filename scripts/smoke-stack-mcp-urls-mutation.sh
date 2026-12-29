#!/usr/bin/env bash
# Mutation check for the stack MCP add-ons (#404): each rule is turned off in a copy of the tree, the copy is
# built, and scripts/smoke-stack-mcp-urls.sh must fail. A guard whose removal leaves the smoke green is reported
# and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of this check, never a
# kill). The working tree is never changed: mutants are built in a temporary copy that links node_modules and
# vendor. Binds the smoke's ports (base+120..124), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-stack-mcp-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Stack MCP add-ons mutation check =="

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

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-stack-mcp-urls.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Stack MCP add-ons smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
equality: host and port only, any path|packages/mindstone-core/src/mcp/address.ts|  return stack.find((entry) => entry.url.href === url.href);|  return stack.find((entry) => entry.url.host === url.host);
equality: a prefix of a listed address|packages/mindstone-core/src/mcp/address.ts|  return stack.find((entry) => entry.url.href === url.href);|  return stack.find((entry) => url.href.startsWith(entry.url.href));
single-label host not required (dotted names kept)|packages/mindstone-core/src/mcp/address.ts|  if (!SINGLE_LABEL_HOST.test(url.hostname)) return problem(|  if (!SINGLE_LABEL_HOST.test(url.hostname) && false) return problem(
IP literal check removed|packages/mindstone-core/src/mcp/address.ts|    if (isIP(url.hostname.replace(/^\[{PIPE}\]$/g, "")) {PIPE}{PIPE} url.hostname.startsWith("[")) return problem(|    if (url.hostname === "\u0000") return problem(
scheme: https taken as well as http|packages/mindstone-core/src/mcp/address.ts|  if (url.protocol !== "http:") return "it is not plain http";|  if (url.protocol !== "http:" && url.protocol !== "https:") return "it is not plain http";
malformed-drop: an entry with credentials kept|packages/mindstone-core/src/mcp/address.ts|  if (url.username {PIPE}{PIPE} url.password) return CREDENTIALS_REASON;|  if (false) return CREDENTIALS_REASON;
malformed-drop: a wildcard entry not dropped|packages/mindstone-core/src/mcp/address.ts|    if (entry.includes("*")) return problem(|    if (entry.includes("*")) void problem(
malformed-drop: entries not trimmed|packages/mindstone-core/src/mcp/address.ts|    const entry = raw.trim();|    const entry = raw;
deck merge: the deck address left out of the set|packages/mindstone-core/src/mcp/address.ts|  if (deck) out.push({ url: deck, label: "deck service" });|  void deck;
deck merge: the list left out of the set|packages/mindstone-core/src/mcp/address.ts|  for (const entry of mcpStackUrlList(env).addresses) {|  for (const entry of mcpStackUrlList(env).addresses.slice(0, 0)) {
call path: list entries skip the stack-address check|packages/mindstone-core/src/mcp/client.ts|  return stack ? createStackFetch({ label: stack.label }) : fetch;|  return stack && stack.label === "deck service" ? createStackFetch({ label: stack.label }) : fetch;
doctor: dropped entries not reported|packages/mindstone-core/src/doctor/doctor.ts|      for (const problem of list.problems) {|      for (const problem of list.problems.slice(0, 0)) {
list: an entry with userinfo not refused before parsing|packages/mindstone-core/src/mcp/address.ts|.includes("@")) return problem(CREDENTIALS_REASON);|.includes("@") && false) return problem(CREDENTIALS_REASON);
list: the authority read from the first "//" anywhere, so "http:@host//path" passes (#414 review, closing pass)|packages/mindstone-core/src/mcp/address.ts|    const afterScheme = literal ? entry.slice("http://".length) : |    const afterScheme = entry.includes("//") ? entry.slice(entry.indexOf("//") + 2) : literal ? entry : 
list: an entry not written "http://" and the host accepted (#414 review, closing pass)|packages/mindstone-core/src/mcp/address.ts|    if (!literal {PIPE}{PIPE} /^[\x09\x0a\x0d]*[/\\]/.test(afterScheme)) return problem(NOT_LITERAL_REASON);|    if (false) return problem(NOT_LITERAL_REASON);
list: a tab before a third slash after "http://" accepted (#414 r5)|packages/mindstone-core/src/mcp/address.ts|/^[\x09\x0a\x0d]*[/\\]/.test(afterScheme)|/^[/\\]/.test(afterScheme)
list: per-entry dropping restored (good entries kept beside a bad one)|packages/mindstone-core/src/mcp/address.ts|  if (problems.length > 0) return { addresses: [], problems };|  if (problems.length > 0) return { addresses, problems };
list: a piece of the list shown with its reason|packages/mindstone-core/src/mcp/address.ts|problems.push({ index: position + 1, reason });|problems.push({ index: position + 1, reason: `${reason} (${entry})` });
doctor: a refused list only a warning|packages/mindstone-core/src/doctor/doctor.ts|      if (refusal) check(checks, "fail", "stackMcp.list",|      if (refusal) check(checks, "warn", "stackMcp.list",
startup: a refused list not logged|packages/mindstone-gateway/src/main.ts|if (stackListRefusal) console.error(|if (stackListRefusal && false) console.error(
doctor: listed hosts not checked|packages/mindstone-core/src/doctor/doctor.ts|      for (const host of stackMcpHosts(env)) {|      for (const host of stackMcpHosts(env).slice(0, 0)) {
doctor: the gateway's doctor hosts leave out the list|packages/mindstone-core/src/doctor/doctor.ts|  for (const host of stackMcpHosts(env)) add(|  for (const host of stackMcpHosts(env).slice(0, 0)) add(
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
path, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built: the replacement is in the built file and the original is not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
src, find, replace = sys.argv[1], sys.argv[2].replace("\\n", "\n").replace("{PIPE}", "|"), sys.argv[3].replace("\\n", "\n").replace("{PIPE}", "|")
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
if norm(replace) not in text:
    sys.exit(f"the mutant is not in {built}: {replace}")
if text.count(norm(find)) > norm(replace).count(norm(find)):
    sys.exit(f"the original is still in {built}: {find}")
PY
  then broken+=("${name} (not in the build)"); continue; fi
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  else
    killed=$((killed + 1))
    # The section that failed, and the first named check in it.
    echo "killed: ${name} [$(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-90)] first check: $(grep -v -E '^(==|FAIL|request matrix|.*checks passed|PATCH|a listed add-on that redirects|ok:)' "${WORK}/smoke.log" | head -1 | cut -c1-160)"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish stack-mcp-urls "exactly once"; fi
rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Stack MCP add-ons mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Stack MCP add-ons mutation check passed: all ${killed} mutants killed."
