#!/usr/bin/env bash
# Smoke test for the shared measured-digest table and digest reader (#199, #317): core decision/measured-digests.ts and
# decision/model.ts (ollamaModelDigest). Units only, against local HTTP servers on ports the system picks; no model runs.
#   MD1. The digest reader (readModelDigest, through ollamaModelDigest): GET /api/tags at the decisions' own server root
#        (a base ending in /ollama/v1 reads /ollama/api/tags); a 2xx only (500 isn't read, 203 is); no redirect
#        followed (the server it points at gets no request); hex only, 12 or more digits after an optional sha256:
#        prefix, returned lowercase without it (64 hex, prefixed upper case, and 12 hex read; a bare prefix, an empty
#        digest, words and non-hex letters don't); the entry by name or model, exactly or by Ollama's tag rule (decider
#        is decider:latest); a name without a tag reads only its :latest entry (a listing holding only decider:7b, or
#        only decider:latest-old, doesn't read); a model it doesn't list isn't read; a remote entry reads, marked remote.
#   MD2. The match (measuredDigestFor): only the full 64-hex digest, equal, matches; a tag name, a 12-hex or 63-hex
#        prefix, upper case, a sha256: prefix, an unreadable digest and another digest don't; nor another group, another
#        feature, another Definition hash, a parameter with another value, one the entry has and the live code doesn't,
#        or one the live code has and the entry doesn't; the parameter names are one set on both sides, as own properties
#        (a rename, an undefined value, an extra or a missing name, a name held only through a prototype don't match); a
#        feature or Definition hash that is absent or empty on both sides doesn't; nor a group named like an
#        Object.prototype member (constructor, toString, __proto__) that the entry doesn't list.
#   MD3. Per feature: one feature's entries don't count for another (measuredDigestsOf); the shared table is frozen and
#        every entry is a real measurement (the full digest, its records on disk naming it), and a table's entries,
#        groups and parameters are frozen all the way down (a write has no effect).
#   MD4. Doctor's status (measuredDigestStatus, measuredDigestStatusText): with the shared table, a feature with no entry
#        is not measured, and implicit_learning's other digests are unsupported; with a table, measured, unsupported (naming what is
#        measured), and unreadable for a digest that can't be read, one not read, and a remote entry.
#   MD5. One reader: scripts/probe-decision.mjs reads the digest through readModelDigest and builds no /api/tags request
#        of its own (the working-note smoke's WP3 runs its digest rules end to end); its server version through
#        readModelServerVersion, with no /api/version request of its own. And it holds no network primitive at all:
#        outside comments it names no fetch, undici, XMLHttpRequest or WebSocket, and no http, https, http2, net, tls,
#        dgram or undici module (bare or node:). This catches an accidental second reader; out of its scope are a name
#        built from pieces (globalThis["fe" + "tch"]) and a request made by a subprocess (the runner runs git through
#        child_process).
#   MD6. The version reader (readModelServerVersion): the decisions' server root, a 2xx only, no redirect followed, and
#        the version read as data (a short printable string); not ok, with the reason, otherwise.
# Binds no fixed port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Measured digests smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-0}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

node --input-type=module <<'JS'
import fs from "node:fs";
import { createServer } from "node:http";
const core = await import("./packages/mindstone-core/dist/index.js");
const { readModelDigest, readModelServerVersion, ollamaModelDigest, measuredDigestFor, measuredDigestsOf, measuredDigestStatus, measuredDigestStatusText, freezeMeasuredDigests, MEASURED_DIGESTS } = core;
const bad = [];
const D = "7954dce22bc6c29c3b119656207681d12cb34434fed7caa086bfbc919bef0740";
// A second digest that no table entry lists: not nimble's measured one, so a test that tells the two apart proves it.
const E = "5a1e5a1e5a1e" + "0".repeat(52);

// MD1. The reader, against real servers (so a redirect is a real one).
{
  let mode = "full";
  let elsewhereHits = 0;
  const entry = (digest, extra = {}) => ({ name: "decider:latest", model: "decider:latest", digest, ...extra });
  const elsewhere = createServer((req, res) => { elsewhereHits += 1; res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ models: [entry(E)] })); });
  await new Promise((resolve) => elsewhere.listen(0, "127.0.0.1", resolve));
  const server = createServer((req, res) => {
    const json = (status, body) => { res.writeHead(status, { "content-type": "application/json" }); res.end(JSON.stringify(body)); };
    if (req.url === "/ollama/api/tags") return json(200, { models: [entry(E)] });
    if (req.url !== "/api/tags") return json(404, {});
    if (mode === "redirect") { res.writeHead(302, { location: `http://127.0.0.1:${elsewhere.address().port}/api/tags` }); res.end(); return; }
    const digests = { full: D, prefixed: `sha256:${D.toUpperCase()}`, short: "ABCDEF012345", bare: "sha256:", empty: "", words: "not a digest at all", nonhex: `sha256:${"g".repeat(64)}`, eleven: "abcdef01234" };
    if (mode === "500") return json(500, { models: [entry(D)] });
    if (mode === "203") return json(203, { models: [entry(D)] });
    if (mode === "remote") return json(200, { models: [entry(D, { remote_host: "https://ollama.com" })] });
    if (mode === "only7b") return json(200, { models: [{ name: "decider:7b", model: "decider:7b", digest: D }] });
    if (mode === "latestold") return json(200, { models: [{ name: "decider:latest-old", model: "decider:latest-old", digest: D }] });
    if (mode === "nolist") return json(200, {});
    return json(200, { models: [entry(digests[mode])] });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  const read = (model = "decider:latest", b = base) => readModelDigest({ baseUrl: b, model });
  for (const [m, want] of [["full", D], ["prefixed", D], ["short", "abcdef012345"], ["203", D]]) {
    mode = m;
    const r = await read();
    if (!r.ok || r.digest !== want || r.remote !== false) bad.push(`MD1 ${m} should read ${want}: ` + JSON.stringify(r));
  }
  for (const m of ["bare", "empty", "words", "nonhex", "eleven", "500", "nolist"]) {
    mode = m;
    const r = await read();
    if (r.ok || !r.reason) bad.push(`MD1 ${m} should not read: ` + JSON.stringify(r));
  }
  mode = "full";
  const byTag = await read("decider");
  const missing = await read("other");
  if (!byTag.ok || byTag.digest !== D || missing.ok) bad.push("MD1 the entry by Ollama's tag rule, and a model not listed: " + JSON.stringify([byTag, missing]));
  // A name without a tag reads only its :latest entry, never another tag's digest.
  for (const m of ["only7b", "latestold"]) {
    mode = m;
    const r = await read("decider");
    if (r.ok) bad.push(`MD1 a name without a tag reads only its :latest entry, not another tag's (${m}): ` + JSON.stringify(r));
  }
  mode = "only7b";
  const tagged = await read("decider:7b");
  if (!tagged.ok || tagged.digest !== D) bad.push("MD1 a tagged name reads its own tag: " + JSON.stringify(tagged));
  mode = "remote";
  const remote = await read();
  if (!remote.ok || remote.digest !== D || remote.remote !== true) bad.push("MD1 a remote entry reads, marked remote: " + JSON.stringify(remote));
  mode = "redirect";
  elsewhereHits = 0;
  const redirected = await read();
  if (redirected.ok || elsewhereHits !== 0) bad.push(`MD1 a redirect is followed nowhere (requests elsewhere ${elsewhereHits}): ` + JSON.stringify(redirected));
  mode = "full";
  const rooted = await read("decider:latest", `${base}/ollama/v1`);
  if (!rooted.ok || rooted.digest !== E) bad.push("MD1 the digest comes from the decisions' own server root (/ollama): " + JSON.stringify(rooted));
  // The shared reader is the core reader with the same rules (a fetch of the caller's own passes through).
  const direct = await ollamaModelDigest({ baseUrl: base, model: "decider:latest" });
  const passed = await readModelDigest({ baseUrl: "http://127.0.0.1:9", model: "decider" }, { fetchImpl: async () => new Response(JSON.stringify({ models: [entry(D)] }), { status: 200 }) });
  if (!direct.ok || direct.digest !== D || !passed.ok || passed.digest !== D) bad.push("MD1 readModelDigest and ollamaModelDigest read alike: " + JSON.stringify([direct, passed]));
  server.close();
  elsewhere.close();
}

// MD2. The match.
const live = { feature: "f", hash: "h1", parameters: { band: 0.6, echo: 0.8 } };
const entryOf = (over = {}) => ({ feature: "f", tag: "decider:latest", digest: D, definition: { name: "n", version: 1, hash: "h1" }, parameters: { band: 0.6, echo: 0.8 }, commit: "c0ffee", measured: "2026-12-30", groups: { recall: { counts: { falseUses: 0 }, records: ["a", "b"] } }, ...over });
const table = [entryOf()];
{
  if (measuredDigestFor(D, "recall", live, table) !== table[0]) bad.push("MD2 the full 64-hex digest matches");
  for (const [label, digest] of [["the tag name", "decider:latest"], ["a 12-hex prefix", D.slice(0, 12)], ["a 63-hex prefix", D.slice(0, 63)], ["upper case", D.toUpperCase()], ["a sha256: prefix", `sha256:${D}`], ["an unreadable digest", undefined], ["another digest", E]]) {
    if (measuredDigestFor(digest, "recall", live, table)) bad.push(`MD2 ${label} should not match`);
  }
  if (measuredDigestFor(D, "search", live, table)) bad.push("MD2 another group should not match");
  if (measuredDigestFor(D, "recall", { ...live, feature: "g" }, table)) bad.push("MD2 another feature should not match");
  if (measuredDigestFor(D, "recall", { ...live, hash: "h2" }, table)) bad.push("MD2 another Definition hash should not match");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.55, echo: 0.8 } }, table)) bad.push("MD2 a parameter with another value should not match");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6 } }, table)) bad.push("MD2 a parameter the entry has and the live code doesn't should not match");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6, echo: 0.8, used: 0.8 } }, table)) bad.push("MD2 a parameter the live code has and the entry doesn't should not match");
  // The names are the same set on both sides, each an own property, and each value a finite number that is equal.
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6, echo: undefined } }, [entryOf({ parameters: { band: 0.6, echoThreshold: 0.8 } })])) bad.push("MD2 a live parameter that is undefined should not match an entry that names another parameter");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6, echo: undefined } }, [entryOf({ parameters: { band: 0.6, echo: undefined } })])) bad.push("MD2 an undefined parameter on both sides should not match");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6, echo: 0.8 } }, [entryOf({ parameters: { band: 0.6, echoThreshold: 0.8 } })])) bad.push("MD2 a renamed parameter (the same values under another name) should not match");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6, echo: 0.8, used: 0.8 } }, [entryOf({ parameters: Object.assign(Object.create({ used: 0.8 }), { band: 0.6, echo: 0.8 }) })])) bad.push("MD2 an extra live parameter the entry holds only through its prototype should not match");
  if (measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.6 } }, [entryOf({ parameters: { band: 0.6, echo: 0.8 } })])) bad.push("MD2 a parameter only the entry names should not match");
  // A feature or Definition hash that is missing or empty on both sides matches nothing.
  if (measuredDigestFor(D, "recall", { ...live, hash: undefined }, [entryOf({ definition: { name: "n", version: 1 } })])) bad.push("MD2 an absent Definition hash on both sides should not match");
  if (measuredDigestFor(D, "recall", { ...live, hash: undefined }, [entryOf({ definition: undefined })])) bad.push("MD2 an entry without a Definition and a live hash that is absent should not match");
  if (measuredDigestFor(D, "recall", { ...live, hash: "" }, [entryOf({ definition: { name: "n", version: 1, hash: "" } })])) bad.push("MD2 an empty Definition hash on both sides should not match");
  if (measuredDigestFor(D, "recall", { ...live, feature: undefined }, [entryOf({ feature: undefined })])) bad.push("MD2 an absent feature on both sides should not match");
  if (measuredDigestFor(D, "recall", { ...live, feature: "" }, [entryOf({ feature: "" })])) bad.push("MD2 an empty feature on both sides should not match");
  // A group the entry doesn't list by its own name doesn't match, whatever Object.prototype holds.
  for (const g of ["constructor", "toString", "__proto__", "valueOf", "hasOwnProperty"]) if (measuredDigestFor(D, g, live, table)) bad.push(`MD2 a group the entry doesn't list (${g}) should not match`);
}

// MD3. Per feature, and the shared table.
{
  const other = [entryOf({ feature: "g" })];
  if (measuredDigestsOf("f", other).length !== 0 || measuredDigestsOf("g", other).length !== 1) bad.push("MD3 one feature's entries don't count for another");
  // The shared table: frozen, each entry too; every entry a real measurement (the full 64-hex digest, one entry per
  // feature and digest, every group with its two records on disk naming the entry's digest and Definition hash).
  // A record names a clean tree's commit (dirty false), and a group's two records are two files.
  const recordOk = (entry, file) => { try { const r = JSON.parse(fs.readFileSync(file, "utf8")); return r.dirty === false && r.digest === entry.digest && r.definition?.hash === entry.definition.hash; } catch { return false; } };
  const badEntries = MEASURED_DIGESTS.filter((e, i) => !Object.isFrozen(e) || !/^[0-9a-f]{64}$/.test(e.digest) || typeof e.feature !== "string" || !e.feature
    || MEASURED_DIGESTS.findIndex((o) => o.feature === e.feature && o.digest === e.digest) !== i
    || !Object.keys(e.groups ?? {}).length || !Object.values(e.groups).every((g) => g.records?.length === 2 && new Set(g.records).size === 2 && g.records.every((file) => recordOk(e, file))));
  if (!Object.isFrozen(MEASURED_DIGESTS) || badEntries.length) bad.push("MD3 the shared table is frozen and every entry is a real measurement with its records: " + JSON.stringify(badEntries.map((e) => `${e.feature} ${e.digest?.slice(0, 12)}`)));
  // The record check fails on a record from a dirty tree, and on a group naming one file twice.
  {
    const dir = fs.mkdtempSync(`${process.env.TMPDIR || "/tmp"}/md3-`);
    const e = { digest: D, definition: { hash: "h".repeat(64) } };
    const write = (name, dirty) => { const f = `${dir}/${name}`; fs.writeFileSync(f, JSON.stringify({ digest: D, definition: { hash: "h".repeat(64) }, dirty })); return f; };
    const clean1 = write("clean1.json", false), clean2 = write("clean2.json", false), dirtyOne = write("dirty.json", true), noFlag = write("noflag.json", undefined);
    const groupOk = (records) => records.length === 2 && new Set(records).size === 2 && records.every((file) => recordOk(e, file));
    if (!groupOk([clean1, clean2]) || groupOk([clean1, dirtyOne]) || groupOk([clean1, noFlag]) || groupOk([clean1, clean1])) bad.push("MD3 a record from a dirty tree, or without its dirty flag, or a group naming one file twice, isn't a real measurement");
    fs.rmSync(dir, { recursive: true, force: true });
  }
  if (measuredDigestStatus({ ok: true, digest: D, remote: false }, "recall", live, other).state !== "not_measured") bad.push("MD3 another feature's entry leaves this feature not measured");
  // A table's entries are frozen all the way down, and a write into one has no effect.
  const built = freezeMeasuredDigests([entryOf()]);
  const first = built[0];
  for (const [label, value] of [["the table", built], ["an entry", first], ["its Definition", first.definition], ["its parameters", first.parameters], ["its groups", first.groups], ["a group", first.groups.recall], ["its counts", first.groups.recall.counts], ["its records", first.groups.recall.records]]) {
    if (!Object.isFrozen(value)) bad.push(`MD3 ${label} should be frozen`);
  }
  for (const write of [() => { first.digest = E; }, () => { first.parameters.band = 0.1; }, () => { first.groups.recall.counts.falseUses = 9; }, () => { first.groups.recall.records[0] = "x"; }, () => { first.groups.search = {}; }, () => { delete first.parameters.echo; }]) {
    try { write(); } catch { /* a write into a frozen object throws in strict mode */ }
  }
  if (first.digest !== D || first.parameters.band !== 0.6 || "echo" in first.parameters === false || first.groups.recall.counts.falseUses !== 0 || first.groups.recall.records[0] !== "a" || "search" in first.groups) bad.push("MD3 a write into a frozen entry should have no effect: " + JSON.stringify(first));
  if (measuredDigestFor(D, "recall", live, built) !== first) bad.push("MD3 a frozen entry still matches");
  // An entry or group frozen one level before it is added is still frozen all the way down; a write into it has no effect.
  const preFrozen = freezeMeasuredDigests([Object.freeze(entryOf({ groups: Object.freeze({ recall: { counts: { falseUses: 0 }, records: ["a", "b"] } }) }))])[0];
  if (!Object.isFrozen(preFrozen.parameters) || !Object.isFrozen(preFrozen.groups.recall) || !Object.isFrozen(preFrozen.groups.recall.counts)) bad.push("MD3 an entry or group frozen one level before it is added is still frozen all the way down");
  try { preFrozen.parameters.band = 0.1; } catch { /* a write into a frozen object throws in strict mode */ }
  if (preFrozen.parameters.band !== 0.6 || measuredDigestFor(D, "recall", { ...live, parameters: { band: 0.1, echo: 0.8 } }, [preFrozen])) bad.push("MD3 a write into a one-level-frozen entry's parameters should have no effect, and the entry should match only the measured value");
}

// MD4. Doctor's status.
{
  const ok = (digest, remote = false) => ({ ok: true, digest, remote });
  for (const feature of ["experiential_weighting", "f"]) {
    const s = measuredDigestStatus(ok(D), "recall", { ...live, feature });
    if (s.state !== "not_measured" || measuredDigestStatusText(s, feature) !== `no decision model's digest has passed ${feature}'s measurement yet`) bad.push(`MD4 with the shared table, ${feature} is not measured: ` + JSON.stringify(s));
  }
  // The shared table's one feature (#317): any other digest is unsupported, naming the measured one.
  const learningOther = measuredDigestStatus(ok(D), "heldout", { ...live, feature: "implicit_learning" });
  if (learningOther.state !== "unsupported" || JSON.stringify(learningOther.measured) !== '["nimble:latest 6aa3fde96874"]') bad.push("MD4 with the shared table, another digest is unsupported for implicit_learning: " + JSON.stringify(learningOther));
  const measured = measuredDigestStatus(ok(D), "recall", live, table);
  const unsupported = measuredDigestStatus(ok(E), "recall", live, table);
  const unreadable = measuredDigestStatus({ ok: false, reason: "/api/tags answered HTTP 500" }, "recall", live, table);
  const notRead = measuredDigestStatus(undefined, "recall", live, table);
  const remote = measuredDigestStatus(ok(D, true), "recall", live, table);
  if (measured.state !== "measured" || !measuredDigestStatusText(measured, "f").startsWith("digest 7954dce22bc6 passed f's measurement")) bad.push("MD4 measured: " + JSON.stringify(measured));
  if (unsupported.state !== "unsupported" || measuredDigestStatusText(unsupported, "f") !== "digest 5a1e5a1e5a1e has not passed f's measurement (measured: decider:latest 7954dce22bc6)") bad.push("MD4 unsupported: " + JSON.stringify(unsupported) + " " + measuredDigestStatusText(unsupported, "f"));
  if (unreadable.state !== "unreadable" || !measuredDigestStatusText(unreadable, "f").includes("HTTP 500") || notRead.state !== "unreadable" || remote.state !== "unreadable") bad.push("MD4 unreadable, not read and remote: " + JSON.stringify([unreadable, notRead, remote]));
}

// MD5. One reader.
{
  const src = fs.readFileSync("scripts/probe-decision.mjs", "utf8");
  if (!/readModelDigest\(\{ baseUrl: base, model \}/.test(src) || /api\/tags`/.test(src) || /ollamaServerRoot\(/.test(src)) bad.push("MD5 probe-decision.mjs should read the digest through readModelDigest and ask /api/tags nothing itself");
  if (!/readModelServerVersion\(\{ baseUrl: base \}/.test(src) || /api\/version`/.test(src)) bad.push("MD5 probe-decision.mjs should read the server's version through readModelServerVersion and build no /api/version request itself");
  // The sink, not the URL's spelling: the runner names no network primitive of its own (every server request goes
  // through core's readers, and a decision's through runDecision). Comments are left out; strings and code are not. This
  // catches an accidental second reader; a name built from pieces (globalThis["fe" + "tch"]) and a request made by a
  // subprocess (the runner runs git through child_process) are out of its scope.
  const codeOf = (text) => {
    let out = "";
    const stack = ["code"];
    const depth = [];
    for (let i = 0; i < text.length; i += 1) {
      const c = text[i], next = text[i + 1], mode = stack.at(-1);
      if (mode === "line") { if (c === "\n") { stack.pop(); out += c; } continue; }
      if (mode === "block") { if (c === "*" && next === "/") { stack.pop(); i += 1; } continue; }
      if (mode === "'" || mode === '"') { out += c; if (c === "\\") { out += next ?? ""; i += 1; } else if (c === mode || c === "\n") stack.pop(); continue; }
      if (mode === "`") { out += c; if (c === "\\") { out += next ?? ""; i += 1; } else if (c === "`") stack.pop(); else if (c === "$" && next === "{") { out += next; i += 1; stack.push("code"); depth.push(0); } continue; }
      if (c === "/" && next === "/") { stack.push("line"); i += 1; continue; }
      if (c === "/" && next === "*") { stack.push("block"); i += 1; continue; }
      out += c;
      if (c === "\\") { out += next ?? ""; i += 1; continue; }
      if (c === "'" || c === '"' || c === "`") { stack.push(c); continue; }
      if (depth.length && stack.length > 1) {
        if (c === "{") depth[depth.length - 1] += 1;
        else if (c === "}") { if (depth.at(-1) === 0) { depth.pop(); stack.pop(); } else depth[depth.length - 1] -= 1; }
      }
    }
    return out;
  };
  const sinksIn = (text) => {
    const code = codeOf(text);
    return [...new Set([
      ...[...code.matchAll(/\b(fetch|undici|XMLHttpRequest|WebSocket)\b/g)].map((m) => m[1]),
      ...[...code.matchAll(/["'`](?:node:)?(http|https|http2|net|tls|dgram|undici)["'`]/g)].map((m) => `module ${m[1]}`),
    ])];
  };
  // The check itself: a primitive in a comment is left out; one after a URL string, inside a template's expression,
  // or as a module name (bare or node:) is found.
  const cases = [
    ["// fetch(url)\n/* new WebSocket(u) */\nconst base = \"http://127.0.0.1:1\";", "[]"],
    ["const u = \"http://x/api\"; fetch(u);", '["fetch"]'],
    ["const t = `a ${`b ${1}`} c`; const r = fetch;", '["fetch"]'],
    ["const t = `${x({ a: 1 })}`; new XMLHttpRequest();", '["XMLHttpRequest"]'],
    ["import \"node:http\";\nconst m = await import(\"https\");\nrequire('net');", '["module http","module https","module net"]'],
    ["const re = /^scripts\\//; undici;", '["undici"]'],
  ];
  for (const [text, want] of cases) if (JSON.stringify(sinksIn(text)) !== want) bad.push("MD5 the network-primitive check reads " + JSON.stringify(text) + " as " + JSON.stringify(sinksIn(text)) + ", not " + want);
  const sinks = sinksIn(src);
  if (sinks.length) bad.push("MD5 probe-decision.mjs holds no network primitive of its own (every request goes through core): " + JSON.stringify(sinks));
}

// MD6. The one version reader (readModelServerVersion): /api/version at the decisions' server root (a base with /v1
// reads the root's, not /v1/api/version), a 2xx only, no redirect followed, and the version read as data (a non-empty
// printable string of at most 64 characters); anything else is not ok, with the reason. The server root comes back
// either way.
{
  let mode = "full";
  const elsewhere = createServer((req, res) => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ version: "9.9.9-elsewhere" })); });
  await new Promise((resolve) => elsewhere.listen(0, "127.0.0.1", resolve));
  const server = createServer((req, res) => {
    const send = (status, text) => { res.writeHead(status, { "content-type": "application/json" }); res.end(text); };
    if (req.url !== "/api/version") return send(404, JSON.stringify({ version: "404-body" }));
    if (mode === "redirect") { res.writeHead(302, { location: `http://127.0.0.1:${elsewhere.address().port}/api/version` }); res.end(); return; }
    const bodies = { full: { version: "0.40.21" }, 203: { version: "0.40.21" }, 500: { version: "0.40.21" }, missing: {}, number: { version: 40 }, empty: { version: "" }, long: { version: "1".repeat(65) }, control: { version: "0.40\n21" } };
    if (mode === "nonjson") return send(200, "0.40.21");
    return send(mode === "500" ? 500 : mode === "203" ? 203 : 200, JSON.stringify(bodies[mode]));
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const root = `http://127.0.0.1:${server.address().port}`;
  for (const m of ["full", "203"]) {
    mode = m;
    const r = await readModelServerVersion({ baseUrl: `${root}/v1` });
    if (!r.ok || r.version !== "0.40.21" || r.serverRoot !== root) bad.push(`MD6 ${m}: the root's version through a /v1 base: ` + JSON.stringify(r));
  }
  for (const m of ["500", "redirect", "nonjson", "missing", "number", "empty", "long", "control"]) {
    mode = m;
    const r = await readModelServerVersion({ baseUrl: `${root}/v1` });
    if (r.ok || !r.reason || r.serverRoot !== root) bad.push(`MD6 ${m} should not read a version: ` + JSON.stringify(r));
  }
  await new Promise((resolve) => server.close(resolve));
  await new Promise((resolve) => elsewhere.close(resolve));
}

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS
echo "Measured digests smoke test passed."
