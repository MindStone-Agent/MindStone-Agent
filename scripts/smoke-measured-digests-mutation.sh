#!/usr/bin/env bash
# Mutation check for the shared measured-digest table and digest reader (#199, #317): each guard is turned off in a
# copy of the tree, the copy is built, and scripts/smoke-measured-digests.sh must fail. A guard whose removal leaves the
# smoke green is reported and fails this check. Every mutant must build (a mutant that doesn't compile is a failure of
# this check, not a kill). The working tree is not changed: mutants are built in a temporary copy that links
# node_modules and vendor. Binds no fixed port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-measured-digests-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Measured digests mutation check =="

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
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-measured-digests.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -q "^Measured digests smoke test passed.$" "${WORK}/smoke.log"
}

anchors_only || build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of
# the same file, each found exactly once) | replacement (the same number of {AND} parts)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
any listed digest matches (the digest match dropped)|packages/mindstone-core/src/decision/measured-digests.ts|    && entry.digest === digest\n|    && DIGEST.test(entry.digest)\n
a prefix of the digest matches|packages/mindstone-core/src/decision/measured-digests.ts|  if (typeof digest !== "string" {PIPE}{PIPE} !DIGEST.test(digest)) return undefined;{AND}    && entry.digest === digest\n|  if (typeof digest !== "string" {PIPE}{PIPE} !/^[0-9a-f]{12,64}$/.test(digest)) return undefined;{AND}    && entry.digest.startsWith(digest)\n
a tag name matches|packages/mindstone-core/src/decision/measured-digests.ts|  if (typeof digest !== "string" {PIPE}{PIPE} !DIGEST.test(digest)) return undefined;{AND}    && entry.digest === digest\n|  if (typeof digest !== "string") return undefined;\n  void DIGEST;{AND}    && (entry.digest === digest {PIPE}{PIPE} entry.tag === digest)\n
the group ignored|packages/mindstone-core/src/decision/measured-digests.ts|    && listsGroup(entry.groups, group)\n|    && Boolean(entry.groups)\n
a group read through the prototype|packages/mindstone-core/src/decision/measured-digests.ts|  const copy: Record<string, unknown> = Object.assign(Object.create(null), groups);{AND}  return Object.hasOwn(copy, group) && Boolean(copy[group]);|  const copy: Record<string, unknown> = groups as Record<string, unknown>;{AND}  return Boolean(copy[group]);
a missing live feature accepted|packages/mindstone-core/src/decision/measured-digests.ts|typeof live.feature !== "string" {PIPE}{PIPE} live.feature === "" {PIPE}{PIPE} |false {PIPE}{PIPE}
a missing live Definition hash accepted|packages/mindstone-core/src/decision/measured-digests.ts| {PIPE}{PIPE} typeof live.hash !== "string" {PIPE}{PIPE} live.hash === "") return undefined;|) return undefined;
a table's entries left unfrozen (the freeze dropped)|packages/mindstone-core/src/decision/measured-digests.ts|    Object.freeze(value);\n|\n
a table frozen one level only (no recursion)|packages/mindstone-core/src/decision/measured-digests.ts|    for (const inner of Object.values(value)) deepFreeze(inner, seen);|    void 0;
a value already frozen one level is not frozen further|packages/mindstone-core/src/decision/measured-digests.ts|!seen.has(value)|!Object.isFrozen(value)

another feature's entry matches|packages/mindstone-core/src/decision/measured-digests.ts|    && entry.feature === live.feature\n|    && Boolean(entry.feature)\n
the Definition hash ignored|packages/mindstone-core/src/decision/measured-digests.ts|    && entry.definition?.hash === live.hash\n|    && Boolean(entry.definition)\n
a parameter's value unchecked|packages/mindstone-core/src/decision/measured-digests.ts|Number.isFinite(b[key]) && Number.isFinite(a[key]) && a[key] === b[key]|true
an undefined parameter value accepted|packages/mindstone-core/src/decision/measured-digests.ts|Number.isFinite(b[key]) && Number.isFinite(a[key]) && a[key] === b[key]|a[key] === b[key]
a parameter only the entry has accepted (a missing live parameter)|packages/mindstone-core/src/decision/measured-digests.ts|  if (!entryNames.every((key) => own(b, key))) return false;\n|\n
a parameter only the live code has accepted (an extra live parameter)|packages/mindstone-core/src/decision/measured-digests.ts|  if (!liveNames.every((key) => own(a, key))) return false;\n|\n
a renamed parameter accepted (names ignored, values compared)|packages/mindstone-core/src/decision/measured-digests.ts|  if (!liveNames.every((key) => own(a, key))) return false;\n{AND}  if (!entryNames.every((key) => own(b, key))) return false;\n{AND}Number.isFinite(b[key]) && Number.isFinite(a[key]) && a[key] === b[key]|\n{AND}\n{AND}Object.values(a).includes(b[key])
the tag rule reads another tag of the same name|packages/mindstone-core/src/decision/model.ts|?? listed.find((m) => tagsOf(m).some((tag) => normalizeOllamaTag(tag) === wanted));|?? listed.find((m) => tagsOf(m).some((tag) => normalizeOllamaTag(tag).split(":")[0] === wanted.split(":")[0]));
one feature's entries count for another|packages/mindstone-core/src/decision/measured-digests.ts|  return table.filter((entry) => entry?.feature === feature);|  return table.filter((entry) => Boolean(entry));
nothing measured reads as measured or unsupported|packages/mindstone-core/src/decision/measured-digests.ts|  if (entries.length === 0) return { state: "not_measured" };|  if (entries.length < 0) return { state: "not_measured" };
a remote entry counts as read|packages/mindstone-core/src/decision/measured-digests.ts|  if (reading.remote) return { state: "unreadable", reason: "Ollama serves the model remotely" };\n|\n
doctor's unsupported line names nothing measured|packages/mindstone-core/src/decision/measured-digests.ts|(measured: ${status.measured.join("; ")})|(measured: none)
the reader follows a redirect|packages/mindstone-core/src/decision/model.ts|  const response = await fetchImpl(url, { ...init, redirect: "error", signal });|  const response = await fetchImpl(url, { ...init, redirect: "follow", signal });
the reader takes a non-2xx answer|packages/mindstone-core/src/decision/model.ts|    if (tags.status < 200 {PIPE}{PIPE} tags.status > 299) return|    if (tags.status < 100) return
the reader takes 200 only (a 2xx dropped)|packages/mindstone-core/src/decision/model.ts|    if (tags.status < 200 {PIPE}{PIPE} tags.status > 299) return|    if (tags.status !== 200) return
the reader takes letters past f|packages/mindstone-core/src/decision/model.ts|const LISTED_DIGEST = /^(?:sha256:)?([0-9a-f]{12,})$/i;|const LISTED_DIGEST = /^(?:sha256:)?([0-9a-z]{12,})$/i;
the reader takes fewer than 12 digits|packages/mindstone-core/src/decision/model.ts|const LISTED_DIGEST = /^(?:sha256:)?([0-9a-f]{12,})$/i;|const LISTED_DIGEST = /^(?:sha256:)?([0-9a-f]{11,})$/i;
the reader drops the sha256: prefix rule|packages/mindstone-core/src/decision/model.ts|const LISTED_DIGEST = /^(?:sha256:)?([0-9a-f]{12,})$/i;|const LISTED_DIGEST = /^([0-9a-f]{12,})$/i;
the reader keeps upper case|packages/mindstone-core/src/decision/model.ts|    return { ok: true, digest: hex.toLowerCase(), remote: ollamaMarksRemote(entry) };|    return { ok: true, digest: hex, remote: ollamaMarksRemote(entry) };
the reader doesn't mark a remote entry|packages/mindstone-core/src/decision/model.ts|    return { ok: true, digest: hex.toLowerCase(), remote: ollamaMarksRemote(entry) };|    return { ok: true, digest: hex.toLowerCase(), remote: false };
the reader asks the base URL's origin, not the server root|packages/mindstone-core/src/decision/model.ts|`${ollamaServerRoot(options.baseUrl)}/api/tags`, { method: "GET" }, controller.signal);\n    if (tags.status < 200|`${new URL(options.baseUrl).origin}/api/tags`, { method: "GET" }, controller.signal);\n    if (tags.status < 200
the reader matches exact names only (the tag rule dropped)|packages/mindstone-core/src/decision/model.ts|?? listed.find((m) => tagsOf(m).some((tag) => normalizeOllamaTag(tag) === wanted));|?? listed.find((m) => tagsOf(m).some((tag) => tag === wanted && false));
the probe keeps a reader of its own|scripts/probe-decision.mjs|  const reading = await readModelDigest({ baseUrl: base, model }, { timeoutMs: 10_000 });|  const reading = await (async () => ({ ok: false, reason: "its own reader" }))({ baseUrl: base, model }, { timeoutMs: 10_000 });
the version read through the base, not the server root|packages/mindstone-core/src/decision/model.ts|  const serverRoot = ollamaServerRoot(options.baseUrl);|  const serverRoot = options.baseUrl.replace(/\/+$/, "");
the version read from a non-2xx answer|packages/mindstone-core/src/decision/model.ts|    if (answer.status < 200 {PIPE}{PIPE} answer.status > 299) return { ok: false, reason: `/api/version answered HTTP ${answer.status}`, serverRoot };|    if (answer.status < 100) return { ok: false, reason: `/api/version answered HTTP ${answer.status}`, serverRoot };
the version request follows a redirect|packages/mindstone-core/src/decision/model.ts|    const answer = await getJson(options.fetchImpl ?? fetch, `${serverRoot}/api/version`, { method: "GET" }, controller.signal);|    const answer = await (options.fetchImpl ?? fetch)(`${serverRoot}/api/version`, { signal: controller.signal }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => undefined) }));
the version not checked as data|packages/mindstone-core/src/decision/model.ts|    if (typeof version !== "string" {PIPE}{PIPE} version.length === 0 {PIPE}{PIPE} version.length > OLLAMA_VERSION_MAX_CHARS {PIPE}{PIPE} !/^[\x21-\x7e]+$/.test(version)) return|    if (typeof version !== "string") return
the probe keeps a version reader of its own|scripts/probe-decision.mjs|  const version = await readModelServerVersion({ baseUrl: base }, { timeoutMs: 10_000 });|  const version = await (async () => ({ ok: true, version: "its own" }))();
the probe builds a request of its own with fetch|scripts/probe-decision.mjs|const base = arg("base", "http://127.0.0.1:11434");\n|const base = arg("base", "http://127.0.0.1:11434");\nconst ownVersion = () => fetch(new URL("/api/version", base));\n
the probe imports a network module|scripts/probe-decision.mjs|import { closeSync, constants as fsConstants, fstatSync, lstatSync, openSync, readSync, realpathSync, writeFileSync } from "node:fs";\n|import { closeSync, constants as fsConstants, fstatSync, lstatSync, openSync, readSync, realpathSync, writeFileSync } from "node:fs";\nimport "node:http";\n
MD3 the legacy list ignored|scripts/smoke-measured-digests.sh|    const listed = legacy.has(createHash("sha256").update(bytes).digest("hex"));|    const listed = false;
MD3 a record with no dirty field taken|scripts/smoke-measured-digests.sh|    if (r?.dirty !== false && !(listed && !Object.hasOwn(r ?? {}, "dirty"))) return|    if (r?.dirty !== false && Object.hasOwn(r ?? {}, "dirty")) return
MD3 a group naming one file twice taken|scripts/smoke-measured-digests.sh|    if (new Set(records).size !== records.length) return ["one file named twice"];\n|
MD5 a regex literal read as code|scripts/smoke-measured-digests.sh|      if (c === "/" && regexCanStart(out)) { out += c; stack.push("regex"); continue; }\n|
MD5 a regex class ends at its first slash|scripts/smoke-measured-digests.sh| else if (c === "[") stack.push("class");|
EOT

killed=0
survived=()
broken=()
restore() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}
while IFS='|' read -r name file find replace; do
  [[ -n "${name}" ]] || continue
  restore
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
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
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  # The parse sweep: a script mutant must parse (a TypeScript one must build, below), so a kill is never a crash.
  if [[ "${file}" == *.mjs ]] && ! node --check "${WORK}/tree/${file}" 2>"${WORK}/check.log"; then broken+=("${name} (does not parse)"); cat "${WORK}/check.log"; continue; fi
  if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  # The mutant is in what was built (or, for a script, in the file run): the replacement is there and the original not.
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys, re
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
src = sys.argv[1]
built = src.replace("/src/", "/dist/").replace(".ts", ".js")
norm = lambda value: re.sub(r"\s+", " ", value).strip()
text = norm(open(built).read())
find, replace = unescape(sys.argv[2].split("{AND}")[-1]), unescape(sys.argv[3].split("{AND}")[-1])
if norm(replace) and norm(replace) not in text:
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
    # Which checks failed (MD1 to MD5), and the first failure.
    echo "killed: ${name} [$(grep -oE '^FAIL MD[0-9]+' "${WORK}/smoke.log" | sort -u | cut -c6- | tr '\n' ' ')] ($(grep -m1 -E '^FAIL' "${WORK}/smoke.log" | cut -c1-140))"
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish measured-digests "exactly once"; fi
restore

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Measured digests mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Measured digests mutation check passed: all ${killed} mutants killed."
