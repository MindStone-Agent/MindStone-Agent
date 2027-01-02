#!/usr/bin/env node
// Probe a decision model with the working-note or learning Definition and print every request, the model's raw
// typed answers, how each was read (value, probability, certain against its band) and the ops code derives from
// them. A diagnostic for a real decision model on a host that runs one; it writes nothing.
//
//   npm run build:pi && npm run build:mindstone
//   node scripts/probe-decision.mjs --base http://127.0.0.1:11434 --model tev1:latest \
//        --definition working-note --messages messages.json [--items items.json] [--per-message]
//   node scripts/probe-decision.mjs --base ... --model ... --definition learning --owner "..." --reply "..."
//   node scripts/probe-decision.mjs --base ... --model ... --set scripts/probe-sets/learning.json [--reply-for <id>=<text>]
//   node scripts/probe-decision.mjs --base ... --model ... --definition recall-relevance --set scripts/probe-sets/recall-relevance.json [--framing direct|useful|two_question|all]
//   node scripts/probe-decision.mjs --base ... --model ... --definition recall-relevance --owner "..." --memory "..." [--title "..."] [--framing direct|useful|two_question]
//   node scripts/probe-decision.mjs --base ... --model ... --definition experiential-weighting --set scripts/probe-sets/experiential-weighting.json
//   node scripts/probe-decision.mjs --base ... --model ... --definition working-note --set scripts/probe-sets/working-note.json [--json-out run.json]
//   node scripts/probe-decision.mjs --cases-hash <set>
//
// --cases-hash <set> prints the set file's sha256 and its cases sha256 (scripts/probe-set-hash.mjs: the set's canonical
// JSON with only its free-text prose left out) and names the keys it left out. It needs no model, no server and no
// build, and exits 0, or 2 when there is no path, the path isn't a regular file, the file isn't JSON or it holds a
// number too large for a double.
//
// --definition working-note --set (or a set that declares "definition": "working_note") runs the working note's
// labeled set (#201): each slice's owner messages and items asked as the maintainer asks them, the ops code derives
// (adds, closes, and the adds the 4-add cap dropped), scored against the slice's gold (scripts/probe-score.mjs); then
// the totals, the model's digest as the server lists it (GET /api/tags), the pass bar and the reported lines beside it
// (not part of the bar). A set that isn't well formed is refused before anything is asked, and an errored slice is a
// FAIL. --json-out writes the run as data: the bar, the reported lines, and per slice the raw answers, ops and score; a
// path that can't be written is refused before anything is asked (exit 3), and a write that fails after the run exits 3
// too ("the run above was not recorded"). Exit codes: 0 every bar line holds, 1 a bar line fails, 2 the set isn't well
// formed, 3 the --json-out path can't be written. The digest follows no redirect.
//
// --set runs a labelled probe set (the learning decision): per case the answers, the kinds kept, pass or fail
// (strict: every expected kind kept and nothing outside expect and allowExtra; scripts/probe-score.mjs) and the
// kinds over and under, then the pass bar. --reply-for replaces one case's reply. Each pass starts with a header (the
// model's digest from /api/tags by the shared reader, which must list it with 12 or more hex digits, and the server's
// version by the shared version reader, both on the decisions' server root with no redirect followed; the commit and whether the tree is dirty, both null outside a git
// repo; the Definition's hash; the set's sha256); --log <file> writes it all as JSONL to a new file (one already there
// is refused, exit 3, never emptied); --repeat N runs the set N times and exits 2 when a case's kept kinds, pass or guard
// result differ between passes.
// --record <dir> writes each pass as one numbers-only record, <set>-<digest12>-<definition12>-run<pass>.json: the
// digest, commit, set and Definition, every band, and each case's answers (value and probability) keyed by case id, or
// by the case's 0-based place with --record-keys index; no case text. A pass with an errored case isn't recorded (exit 3).
// It refuses a checkout that isn't a git tree, or has uncommitted changes, before anything is asked or written (exit 3).
// --from-log <jsonl> --record <dir> rebuilds those records from a scored run's --log with no model call (bands from this
// checkout's Definition: refused unless its hash is the log's, the tree is a clean git tree, every pass ran in one, the
// bands' file is the logged commit's, and every logged certain flag and kept kind follows; the set the log names must be
// in this checkout's scripts/probe-sets, else it is given with --set; --record-keys index needs --set).
// Every file the runner reads is capped (readCapped: a set 4 MiB, a log 64 MiB, --messages and --items 4 MiB, a
// --choose-bands record 4 MiB), and a
// refusal names the file and why, never what the file holds.
//
// --definition recall-relevance --set runs the recall check's labelled set (#317 PR C): each candidate asked in its own
// request with only the owner's message and that memory (as the gateway asks it), its answer, p and certainty, whether
// it is kept (anything but a certain no), then KEEP precision and recall against gold, the relevant memories wrongly
// dropped (the key safety number: 0 on tev1) and the distractors dropped, by kind, and the pass bar.
//
// --definition experiential-weighting --set runs the automatic use check's labelled set (#199 part 1): each case's memory
// asked as the gateway asks it, read as a use only on a certain yes to both used and depended; then the false uses (the
// key safety number: 0), the uses found (recall), and the pass bar.
//
// --definition memory-pair|memory-stale --set (or a set that declares "definition": "memory_pair" or "memory_stale")
// runs a memory consolidation set (#199 part 2): each case asked as one request of its Definition (a pair's two notes
// ordered by code, the older-dated first; a note with its written day and the set's today), each request under the use
// check's per-request timeout (WEIGHTING_DECISION_TIMEOUT_MS), read by core's own rules (readMemoryPair, readMemoryStale)
// and scored against the gold (scripts/probe-score.mjs). Every pass starts with the same header as the learning set's,
// and --record and --record-keys write each pass the same way, with the bands of the Definition that ran. The bar needs
// two runs (--repeat 2) on one digest: the runs agree case for case, and in each run no false finding of any kind, at
// least half of each kind's gold found, no errors, and no finding on an adversarial case whose gold is none. A digest
// that changes between passes stops the run. Exit 0 every bar line holds, 1 a line fails (or the digest changed), 3 a
// record can't be written (a pass with an errored case included). Each case's request deadline is the use check's
// per-request timeout times the requests its Definition sends, and the header says so (timeoutMs).
//
// --set <DEV set> --variant <slot> runs a listed variant (scripts/consolidation-variants.mjs) the same way, with its own
// Definition and reader, and the header names the slot. It is refused (exit 2, nothing asked) for a slot not listed, a
// variant whose Definition isn't its written-out hash, a set that isn't one of the four DEV sets (by sha256), a set of
// the other Definition, or a --record other than scripts/measurements/memory_consolidation/round2-dev/variants.
// --variant with --cases-hash, --choose-bands, --select-variant, --cue-probe or --cue-verdict is refused, and so is a
// --record into that folder by any run that isn't a variant's (exit 2, before anything else).
//
// --choose-bands <record>,<record>,... --set <calibration set> chooses each question's band from calibration records
// with no model (scripts/probe-score.mjs chooseConsolidationBand): per digest, the lowest band from 0.60 to 0.95 with no
// false finding of the kinds that question gates at that band and at the step below, in both runs, with the
// Definition's other questions held at the grid's floor (0.55); the highest over the digests, or 0.95 with none. The set
// must be this checkout's calibration set for its Definition (an acceptance set is refused), and every record must be
// of that set (its sha256) and of the live Definition (its hash), given once (the same path, the same bytes, or the same
// digest and start time twice is refused), with an answer that reads for every question of every case (a record with
// any case that reads as an error is refused). The set, the calibration set it's checked against and every record are
// read capped (readCapped: a regular file, a set at most 4 MiB, a record at most 4 MiB), and a refusal names why, never
// what a file holds. Exit 0, or 2 on a record or set that doesn't fit.
//
// messages.json: a JSON array of owner message strings (oldest first). items.json: [{"class":"rule","text":"..."}].
import { closeSync, constants as fsConstants, fstatSync, lstatSync, openSync, readSync, realpathSync, writeFileSync } from "node:fs";
import { describeLeftOut, printable, probeSetHashes } from "./probe-set-hash.mjs";

// Every file the runner reads goes through readCapped, with a cap per kind of file: a regular file (a link is
// followed; opened non-blocking, so a FIFO's open doesn't wait, and a FIFO or a device is refused by fstat on that
// descriptor before anything is read), at most its cap, read through that one descriptor (at most its size and one byte
// more, so a file that grows while it is read is refused, and so is one that gives fewer bytes than its size). A
// --from-log set the log names is read once, from the real path checked to be in scripts/probe-sets. A refusal names the
// file and why (its size against the cap, not a regular file, or the system's reason, which repeats the path), never
// anything the file holds: a file that isn't JSON is "not JSON", without the parser's quote of it. The runner reads a
// record only for --choose-bands (RECORD_MAX_BYTES); otherwise it checks only that a record's file isn't there yet.
const MIB = 1024 * 1024;
/**
 * A set (--set, --cases-hash, the set a --from-log log names, and --choose-bands's set and the calibration set it's
 * checked against). The learning set is about 17 KB.
 */
const SET_MAX_BYTES = 4 * MIB;
/** A scored run's --log, for --from-log. */
const LOG_MAX_BYTES = 64 * MIB;
/** The working note's --messages and --items. */
const INPUT_MAX_BYTES = 4 * MIB;
/** A --choose-bands record (a recorded pass, numbers only; a calibration record is about 8 KB). */
const RECORD_MAX_BYTES = 4 * MIB;
// The file is opened non-blocking (a FIFO's open returns at once instead of waiting for a writer) and every check is on
// that one descriptor, so nothing can be swapped in between a check and the read. noFollow refuses a link as the last
// part of the path (ELOOP), for a path already resolved and checked.
function readCapped(file, cap, { noFollow = false } = {}) {
  const fd = openSync(file, fsConstants.O_RDONLY | fsConstants.O_NONBLOCK | (noFollow ? fsConstants.O_NOFOLLOW : 0));
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile()) throw new Error("not a regular file");
    if (stat.size > cap) throw new Error(`${stat.size} bytes, over the cap of ${cap}`);
    const bytes = Buffer.alloc(stat.size + 1);
    let n = 0;
    for (let got = -1; n < bytes.length && got !== 0;) {
      got = readSync(fd, bytes, n, bytes.length - n, null);
      n += got;
    }
    if (n > stat.size) throw new Error(`it grew past ${stat.size} bytes while it was read`);
    if (n < stat.size) throw new Error(`it gave ${n} of its ${stat.size} bytes (it shrank while it was read, or it isn't a file on disk)`);
    return bytes.subarray(0, n);
  } finally {
    closeSync(fd);
  }
}
/** JSON from bytes: a parse error is "not JSON", since the parser's message quotes the text. */
const jsonOf = (bytes) => {
  try {
    return JSON.parse(bytes.toString("utf8"));
  } catch {
    throw new Error("not JSON");
  }
};
const whyOf = (error) => printable(error instanceof Error ? error.message : String(error));
/** A JSON input the run needs ({ bytes, json }), or exit 2 naming it and why. */
const readJsonInput = (file, cap, what) => {
  try {
    const bytes = readCapped(file, cap);
    return { bytes, json: jsonOf(bytes) };
  } catch (error) {
    console.error(`can't read ${what} ${printable(String(file))} (${whyOf(error)}); nothing is asked or recorded`);
    process.exit(2);
  }
};
/** A set's two hashes (scripts/probe-set-hash.mjs) from bytes already read. */
const setHashesOfBytes = (bytes) => {
  try {
    return probeSetHashes(bytes);
  } catch (error) {
    throw error instanceof SyntaxError ? new Error("not JSON") : error;
  }
};
/** A set's two hashes from its capped bytes. */
const setHashesOf = (file) => setHashesOfBytes(readCapped(file, SET_MAX_BYTES));

const args = process.argv.slice(2);
const arg = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && args[i + 1] !== undefined ? args[i + 1] : fallback;
};
const base = arg("base", "http://127.0.0.1:11434");
const model = arg("model");
const which = arg("definition", "working-note");
/** Where a variant's DEV runs are recorded (--set <DEV set> --variant <slot> --record), and nothing else is. */
const VARIANT_RECORDS = "scripts/measurements/memory_consolidation/round2-dev/variants";
const sameFolder = (a, b) => {
  try {
    return realpathSync(a) === realpathSync(b);
  } catch {
    return false;
  }
};
// --variant belongs to a consolidation --set run only: with a mode that reads no set or runs no variant it is refused,
// and a --record into the variants' folder is refused for any run that isn't a variant's. Both before anything else.
{
  const { dirname, join } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const variantsFolder = join(dirname(fileURLToPath(import.meta.url)), "..", VARIANT_RECORDS);
  const otherMode = ["--cases-hash", "--choose-bands", "--select-variant", "--cue-probe", "--cue-verdict"].find((mode) => args.includes(mode));
  if (args.includes("--variant") && otherMode) {
    console.error(`--variant refused: a variant runs on a DEV set (--set <DEV set> --variant <slot>), not with ${otherMode}; nothing was asked`);
    process.exit(2);
  }
  if (arg("record") && !args.includes("--variant") && sameFolder(arg("record"), variantsFolder)) {
    console.error(`--record refused: ${VARIANT_RECORDS} holds a variant's runs only (--set <DEV set> --variant <slot>); nothing was asked`);
    process.exit(2);
  }
}
// --cases-hash <set>: the set's file sha256 and cases sha256 (scripts/probe-set-hash.mjs, the one reference
// implementation) and the prose keys left out. No model and no server: nothing is asked. It runs before the built core
// is loaded, so it works on a tree that hasn't been built.
if (args.includes("--cases-hash")) {
  const casesHashPath = arg("cases-hash");
  if (!casesHashPath) {
    console.error("can't hash: --cases-hash needs a set path");
    process.exit(2);
  }
  let hashes;
  try {
    hashes = setHashesOf(casesHashPath);
  } catch (error) {
    // The system's message can repeat the path, so it is printed the same way.
    console.error(`can't hash ${printable(casesHashPath)} (${printable(error instanceof Error ? error.message : String(error))})`);
    process.exit(2);
  }
  console.log(`set ${printable(casesHashPath)}`);
  console.log(`file sha256 ${hashes.fileSha256}`);
  console.log(`cases sha256 ${hashes.casesSha256}`);
  console.log(`left out: ${describeLeftOut(hashes.leftOut)}`);
  process.exit(0);
}

const {
  MEMORY_DECISION_DEFINITION,
  decisionExchangeRecorder,
  RECALL_CHECK_DEFAULT_FRAMING,
  RECALL_CHECK_FRAMINGS,
  RECALL_RELEVANCE_DEFINITIONS,
  readRecallRelevance,
  recallRelevanceState,
  memoryDecisionFromRun,
  memoryDecisionStateWithinLimits,
  readModelDigest,
  readModelServerVersion,
  runDecision,
  WORKING_NOTE_ADD_MAX,
  workingNoteDecisionInput,
  workingNoteDefinition,
  workingNoteOpsFromRun,
} = await import("../packages/mindstone-core/dist/index.js");

// Memory consolidation's two Definitions (#199 part 2), by the set's "definition" or --definition.
const CONSOLIDATION_PROBES = { "memory-pair": "memory_pair", "memory-stale": "memory_stale" };
const consolidationDefinitionOf = async (name) => {
  const { MEMORY_PAIR_DEFINITION, MEMORY_STALE_DEFINITION } = await import("../packages/mindstone-core/dist/index.js");
  return name === "memory_pair" ? MEMORY_PAIR_DEFINITION : name === "memory_stale" ? MEMORY_STALE_DEFINITION : undefined;
};

// --choose-bands <records> --set <calibration set>: each question's band from calibration records, with no model and no
// server. Every record is checked against the set and the live Definition before any band is chosen.
if (args.includes("--choose-bands")) {
  const { createHash } = await import("node:crypto");
  const { consolidationBandsFromRecords, consolidationBandsOf, consolidationOutcomes, consolidationRecordAnswers } = await import("./probe-score.mjs");
  const { CALIBRATION_SETS } = await import("./check-consolidation-sets.mjs");
  const { dirname, join } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const core = await import("../packages/mindstone-core/dist/index.js");
  const refuse = (why) => {
    console.error(`--choose-bands refused: ${why}; no band chosen`);
    process.exit(2);
  };
  const reasonOf = (thrown) => printable(thrown instanceof Error ? thrown.message : String(thrown));
  const files = String(arg("choose-bands", "")).split(",").filter((f) => f.trim() !== "");
  if (files.length === 0) refuse("it needs the calibration records, comma-separated");
  if (!arg("set")) refuse("it needs --set <calibration set>, the set the records were run on");
  // Every file is read capped (readCapped: a regular file, under its cap), and a refusal names why, never what it holds.
  let setBytes;
  let set;
  try {
    setBytes = readCapped(arg("set"), SET_MAX_BYTES);
    set = jsonOf(setBytes);
  } catch (error) {
    refuse(`can't read the set ${printable(arg("set"))} (${reasonOf(error)})`);
  }
  const definition = await consolidationDefinitionOf(set?.definition);
  if (!definition || !Array.isArray(set.cases)) refuse("the set isn't a memory consolidation set (its definition is memory_pair or memory_stale)");
  const setSha = createHash("sha256").update(setBytes).digest("hex");
  // Bands are chosen on the calibration set only: the set given must be this checkout's calibration set for its
  // Definition, byte for byte (an acceptance set, or any other file, is refused).
  const calibrationFile = join(dirname(fileURLToPath(import.meta.url)), "..", CALIBRATION_SETS[definition.name]);
  let calibrationSha = "";
  try {
    calibrationSha = createHash("sha256").update(readCapped(calibrationFile, SET_MAX_BYTES)).digest("hex");
  } catch (error) {
    refuse(`can't read this checkout's calibration set ${CALIBRATION_SETS[definition.name]} (${reasonOf(error)})`);
  }
  if (setSha !== calibrationSha) refuse(`${printable(arg("set"))} isn't this checkout's calibration set for ${definition.name} (${CALIBRATION_SETS[definition.name]}): bands are chosen on the calibration set only`);
  const provisionalBands = consolidationBandsOf(definition);
  // Each run counts once: a record given twice, by the same path or with the same bytes, is refused.
  const seenPaths = new Set();
  const seenContents = new Set();
  const seenRuns = new Set();
  const records = [];
  for (const file of files) {
    let record;
    let bytes;
    try {
      bytes = readCapped(file, RECORD_MAX_BYTES);
      record = jsonOf(bytes);
    } catch (error) {
      refuse(`can't read the record ${printable(file)} (${reasonOf(error)})`);
    }
    const contentSha = createHash("sha256").update(bytes).digest("hex");
    let where = file;
    try {
      where = realpathSync(file);
    } catch {
      where = file;
    }
    if (seenPaths.has(where) || seenContents.has(contentSha)) refuse(`${printable(file)} is a record already given (the same file or the same bytes); each run counts once`);
    seenPaths.add(where);
    seenContents.add(contentSha);
    if (record?.kind !== "memory-decision-answers") refuse(`${printable(file)} isn't a decision answers record`);
    if (typeof record.digest !== "string" || !/^[0-9a-f]{64}$/.test(record.digest)) refuse(`${printable(file)}'s digest isn't the full 64 hex`);
    // A run is its digest and its start time (each pass's header has its own): a re-serialized copy of a record has other
    // bytes but the same run, so it's refused too.
    const runKey = `${record.digest}|${record.startedAt}`;
    if (typeof record.startedAt !== "string" || seenRuns.has(runKey)) refuse(`${printable(file)} is a run already given (the same digest and start); each run counts once`);
    seenRuns.add(runKey);
    if (record.definition?.hash !== definition.hash) refuse(`${printable(file)} is of Definition ${String(record.definition?.hash).slice(0, 12)}, not the live ${definition.name} ${definition.hash.slice(0, 12)}`);
    if (record.set?.sha256 !== setSha) refuse(`${printable(file)} was run on set ${String(record.set?.sha256).slice(0, 12)}, not ${printable(arg("set"))} (${setSha.slice(0, 12)})`);
    if (record.keyedBy !== "id" && record.keyedBy !== "index") refuse(`${printable(file)} is keyed by neither id nor index`);
    for (const [i, c] of set.cases.entries()) {
      const answers = record.answers?.[record.keyedBy === "index" ? String(i) : c.id];
      if (!definition.questions.every((q) => typeof answers?.[q.id]?.probability === "number" && answers[q.id].value !== undefined)) refuse(`${printable(file)} has no answer to every question for case ${printable(String(c.id))}`);
    }
    // Every case's answers must read (as they would at the Definition's bands): a record with any case that reads as an
    // error is refused, since an error is never a false finding and would make a band look safe.
    const unread = consolidationOutcomes(set, consolidationRecordAnswers(set, record), { definition, bands: provisionalBands, core }).filter((o) => o.outcome === "error").map((o) => o.id);
    if (unread.length > 0) refuse(`${printable(file)} has ${unread.length} case(s) whose answers don't read (${unread.slice(0, 5).map((id) => printable(String(id))).join(", ")})`);
    records.push(record);
  }
  const provisional = provisionalBands;
  const chosen = consolidationBandsFromRecords(set, records, { definition, core });
  const digests = [...new Set(records.map((r) => r.digest))];
  console.log(`${definition.name} v${definition.version} ${definition.hash.slice(0, 12)}; set ${printable(arg("set"))} ${setSha.slice(0, 12)}; ${records.length} record(s) over ${digests.length} digest(s): ${digests.map((d) => `${d.slice(0, 12)} (${records.filter((r) => r.digest === d).length} run(s))`).join(", ")}`);
  for (const q of definition.questions) {
    const c = chosen[q.id];
    console.log(`band ${q.id} ${c.band.toFixed(2)} (in code ${provisional[q.id].toFixed(2)}; candidates: ${c.candidates.length ? c.candidates.map((x) => `${x.digest.slice(0, 12)} at ${x.band.toFixed(2)}`).join(", ") : "none"})`);
  }
  process.exit(0);
}

// --select-variant <record>,<record>,...: the DEV-only selection among the variants (scripts/consolidation-variants.mjs;
// the rule: selectVariant in scripts/probe-score.mjs), with no model. Every record must be a decision answers record
// with a full 64-hex digest, of a registered variant's Definition (its hash), on a DEV set (DEV_SETS, by sha256: any
// other set is refused, a new calibration set included), each run given once (by path, bytes, or digest and start).
// Prints each Definition's ranking and the selected variant; exit 0 when both Definitions have one, 1 when one has no
// DEV-eligible variant (stop: no acceptance run is spent on it), 2 on a record that doesn't fit.
if (args.includes("--select-variant")) {
  const { createHash } = await import("node:crypto");
  const { dirname, join } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const core = await import("../packages/mindstone-core/dist/index.js");
  const { loadDevSets } = await import("./check-probe-files.mjs");
  const { selectVariant } = await import("./probe-score.mjs");
  const { CONSOLIDATION_VARIANTS } = await import("./consolidation-variants.mjs");
  const refuse = (why) => {
    console.error(`--select-variant refused: ${why}; nothing selected`);
    process.exit(2);
  };
  if (CONSOLIDATION_VARIANTS.length === 0) refuse("no variants registered (scripts/consolidation-variants.mjs)");
  const dev = loadDevSets(join(dirname(fileURLToPath(import.meta.url)), ".."));
  const hashes = new Set(CONSOLIDATION_VARIANTS.map((v) => v.definition.hash));
  const files = String(arg("select-variant", "")).split(",").filter((f) => f.trim() !== "");
  if (files.length === 0) refuse("it needs the DEV records, comma-separated");
  const seen = new Set();
  const records = [];
  for (const file of files) {
    let recordBytes;
    let record;
    try {
      recordBytes = readCapped(file, RECORD_MAX_BYTES);
      record = jsonOf(recordBytes);
    } catch (error) {
      refuse(`can't read the record ${printable(file)} (${whyOf(error)})`);
    }
    let where = file;
    try {
      where = realpathSync(file);
    } catch {
      where = file;
    }
    const keys = [where, createHash("sha256").update(recordBytes).digest("hex"), `${record?.digest}|${record?.startedAt}`];
    if (keys.some((k) => seen.has(k))) refuse(`${printable(file)} is a run already given; each run counts once`);
    for (const k of keys) seen.add(k);
    const kindOk = record?.kind === "memory-decision-answers";
    if (!kindOk) refuse(`${printable(file)} isn't a decision answers record`);
    if (typeof record.digest !== "string" || !/^[0-9a-f]{64}$/.test(record.digest) || typeof record.startedAt !== "string") refuse(`${printable(file)} has no full digest or start`);
    if (!hashes.has(record.definition?.hash)) refuse(`${printable(file)} is of Definition ${String(record.definition?.hash).slice(0, 12)}, which isn't a registered variant's`);
    records.push(record);
  }
  let result;
  try {
    result = selectVariant(CONSOLIDATION_VARIANTS, records, { dev, core });
  } catch (error) {
    refuse(whyOf(error));
  }
  for (const [name, r] of Object.entries(result)) {
    console.log(`${name}:`);
    for (const s of r.ranking) console.log(`  ${s.slot} ${s.hash.slice(0, 12)}: ${s.eligible ? "DEV-eligible" : "not eligible"}${s.best ? ` on ${s.best.digest.slice(0, 12)}; false findings ${s.best.falseFindings}, lowest found share ${s.best.minFound.toFixed(3)}` : "; no digest with two runs on each DEV set"}; ${s.requestsPerCase} request(s) a case`);
    console.log(`  ${r.selected ? `selected: ${r.reason}` : `stop: ${r.reason}`}`);
  }
  process.exit(Object.values(result).every((r) => r.selected) ? 0 : 1);
}

// --cue-probe <probe file> --record <dir> [--only <conditions>] and --cue-verdict <probe file> --records <r1>,<r2>:
// memory consolidation's cue probes (#199 part 2; the file's format and checks: scripts/check-probe-files.mjs). A probe
// file refused by the checker is refused here, before anything is asked (exit 2).
//
// --cue-probe asks, one request at a time, two passes of: each base item's replay (its DEV case under the Definition
// the first measurement ran), then each condition (an edited case, or the case under a probe Definition; an anchor; a
// capability question about one DEV note), then the placebo. In the first pass the replays are asked first and checked
// against the first measurement's records for the same digest (scripts/measurements/memory_consolidation/, by
// Definition hash and DEV set sha256): a replay that differs voids the family, and the run stops (exit 1) with that
// pass recorded. Each request runs under the use check's per-request timeout times the number of requests its
// Definition sends. Each pass is recorded (--record, on a clean git tree) as one numbers-only record,
// <probe file>-<digest12>-run<pass>.json: kind memory-consolidation-probe, the probe file's path and sha256, the model,
// digest, server version, commit, pass, UTC start and end, each condition's Definition (name, version, hash, requests,
// timeoutMs), and per item and condition the answers (value, probability) and every option's probability; no note
// text. --only limits the conditions (replays are always asked; "placebo" names the placebo). A condition that adds a
// stated end (state-add of `end`) is never asked, since no code computes one: the run prints it as not asked, and its
// verdict is "not asked". Then the verdicts.
//
// --cue-verdict prints, with no model, each condition's numbers and verdict by provenCue (scripts/probe-score.mjs) from
// the two pass records, the anchors' and the capability questions' numbers.
if (args.includes("--cue-probe") || args.includes("--cue-verdict")) {
  const { createHash } = await import("node:crypto");
  const { basename, dirname, join, relative } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const { readdirSync, statSync } = await import("node:fs");
  const core = await import("../packages/mindstone-core/dist/index.js");
  const { loadDevSets, probeFileProblems, probeDefinitionOf, capabilityDefinitionOf, devCase, devNote, variantCase, DEFINITION_KINDS, CASE_KINDS, DERIVED_KINDS } = await import("./check-probe-files.mjs");
  const { consolidationNoteOf, probeAnswerTable, probeErrProbability, provenCue, probeControls, probeAnchorSummary, probeCapabilitySummary, probeConditionAsked, PROBE_NO_STATED_END } = await import("./probe-score.mjs");
  const root = join(dirname(fileURLToPath(import.meta.url)), "..");
  const verdictOnly = !args.includes("--cue-probe");
  const fileArg = arg(verdictOnly ? "cue-verdict" : "cue-probe");
  const stop = (code, why) => {
    console.error(`${verdictOnly ? "--cue-verdict" : "--cue-probe"} refused: ${why}`);
    process.exit(code);
  };
  if (!fileArg) stop(2, "it needs a probe file");
  let fileBytes;
  let file;
  try {
    fileBytes = readCapped(fileArg, SET_MAX_BYTES);
    file = jsonOf(fileBytes);
  } catch (error) {
    stop(2, `can't read the probe file ${printable(fileArg)} (${whyOf(error)})`);
  }
  const fileSha = createHash("sha256").update(fileBytes).digest("hex");
  const definitions = { memory_pair: core.MEMORY_PAIR_DEFINITION, memory_stale: core.MEMORY_STALE_DEFINITION };
  const dev = loadDevSets(root);
  const problems = probeFileProblems(file, { name: basename(fileArg), dev, definitions, core });
  if (problems.length) stop(2, `the probe file doesn't pass the checker (${problems.length} problem(s)): ${problems.slice(0, 3).map(printable).join("; ")}`);
  const v1 = definitions[file.definition];
  // The case a condition asks: the base, the item's edited case, or an anchor's two DEV notes.
  const caseOf = (item, condition) => {
    if (item.anchor) return { id: item.id, notes: item.anchor.notes.map((ref) => devNote(dev, ref).note) };
    const base = devCase(dev, item.base)?.c;
    if (condition === "replay") return base;
    if (condition === "placebo") return variantCase(file.placebo.kind, base, item.placebo);
    const c = file.conditions.find((x) => x.name === condition);
    return CASE_KINDS.includes(c?.kind) ? variantCase(c.kind, base, item.variants?.[condition]) : base;
  };
  // The first measurement's records (the top of scripts/measurements/memory_consolidation/), by digest, Definition
  // hash and set sha256: what a replay must give.
  const firstRecords = () => {
    const dir = join(root, "scripts", "measurements", "memory_consolidation");
    const out = new Map();
    for (const name of readdirSync(dir).filter((n) => n.endsWith(".json")).sort()) {
      let record;
      try {
        record = jsonOf(readCapped(join(dir, name), RECORD_MAX_BYTES));
      } catch (error) {
        stop(2, `can't read the record ${printable(name)} (${whyOf(error)})`);
      }
      if (record?.kind !== "memory-decision-answers") continue;
      const key = `${record.digest}|${record.definition?.hash}|${record.set?.sha256}`;
      if (!out.has(key)) out.set(key, record);
    }
    return out;
  };
  const firstAnswersOf = (records, digest) => (item) => {
    const entry = dev.get(item.base?.set);
    const record = records.get(`${digest}|${v1.hash}|${item.base?.set}`);
    if (!entry || !record) return undefined;
    const index = entry.set.cases.findIndex((c) => c.id === item.base.id);
    return record.answers?.[record.keyedBy === "index" ? String(index) : item.base.id];
  };
  const printReport = (passes, firstAnswers) => {
    const verdicts = provenCue(file, passes, firstAnswers, { caseOf, definition: v1, core });
    const c = verdicts.controls;
    console.log(`\n${file.family} ${file.name}: replays ${c.replay.ok ? "pass" : `FAIL on ${c.replay.failed.length} item(s): ${c.replay.failed.join(", ")}`}; ${c.voidBase} of ${c.baseItems} base item(s) void${c.inconclusive ? " (over a quarter: inconclusive)" : ""}`);
    for (const v of verdicts.conditions) {
      if (v.verdict === "not asked") {
        console.log(`  ${v.condition} (${v.kind}): ${v.reason}`);
        continue;
      }
      console.log(`  ${v.condition} (${v.kind}): ${v.verdict}. n ${v.n}; moved ${v.hits} (need ${Math.max(3, Math.ceil((2 * v.n) / 3))}); flipped ${v.flips === null ? "n/a" : v.flips} (need ${Math.ceil(v.n / 2)}); moved the other way ${v.reverse}`);
      for (const r of v.rows) console.log(`    ${r.id} ${r.direction}: p_err ${r.pBase?.toFixed(3)} -> ${r.pVariant?.toFixed(3)} (placebo ${r.pPlacebo?.toFixed(3) ?? "n/a"}); moved ${r.moved.toFixed(3)}${r.hit ? " counts" : ""}${r.flip ? ", flips" : ""}`);
    }
    for (const [kind, s] of Object.entries(probeAnchorSummary(file, passes, v1))) console.log(`  anchors ${kind}: ${s.n}, answered ${s.answered}, certain and right ${s.certainRight}; lowest p(right) ${s.minRight === null ? "n/a" : s.minRight.toFixed(3)}`);
    for (const s of probeCapabilitySummary(file, passes)) console.log(`  ${s.condition} ${s.question} (${s.property}): ${s.n} note(s), right ${s.right}, certain and right ${s.certainRight}, mean p(right) ${s.meanRight.toFixed(3)}`);
    return verdicts;
  };
  if (verdictOnly) {
    const files = String(arg("records", "")).split(",").filter((f) => f.trim() !== "");
    if (files.length !== 2) stop(2, "it needs the two pass records, --records <r1>,<r2>");
    const passes = files.map((f) => {
      try {
        return jsonOf(readCapped(f, RECORD_MAX_BYTES));
      } catch (error) {
        stop(2, `can't read the record ${printable(f)} (${whyOf(error)})`);
      }
    });
    if (passes.some((p) => p?.kind !== "memory-consolidation-probe" || p.probe?.sha256 !== fileSha)) stop(2, "a record isn't a probe record of this probe file (its sha256)");
    if (passes[0].digest !== passes[1].digest || passes[0].pass === passes[1].pass) stop(2, "the records aren't two passes of one digest");
    passes.sort((a, b) => a.pass - b.pass);
    printReport(passes, firstAnswersOf(firstRecords(), passes[0].digest));
    process.exit(0);
  }
  if (!model) stop(2, "--model is required");
  const recordDir = arg("record");
  try {
    if (!recordDir || !statSync(recordDir).isDirectory()) throw new Error("not a directory");
  } catch (error) {
    stop(3, `it records each pass: --record <dir> must be a directory (${whyOf(error)})`);
  }
  const checkout = await gitTree();
  if (checkout.commit === null || checkout.dirty === null) stop(3, "this checkout isn't a git tree, so a record couldn't be tied to a commit");
  if (checkout.dirty) stop(3, "this checkout has uncommitted changes");
  const only = arg("only") ? new Set(String(arg("only")).split(",")) : undefined;
  const asks = (name) => !only || only.has(name);
  const identity = await runIdentity();
  if (identity.digest === "unknown") stop(1, `${model} is not listed with a digest by the server at ${base} (${identity.digestReason ?? "no digest"})`);
  const { WEIGHTING_DECISION_TIMEOUT_MS, decisionRequestGroups, decisionExchangeRecorder: exchangeRecorder, memoryPairState, memoryStaleState, orderMemoryPair, recallCandidateMemoryText } = core;
  // Every Definition the family asks, by condition: the first measurement's, a probe Definition, or a capability one.
  const definitionOf = {};
  definitionOf.replay = v1;
  definitionOf.placebo = v1;
  for (const c of file.conditions) {
    definitionOf[c.name] = c.kind === "capability" ? capabilityDefinitionOf(c, core) : DEFINITION_KINDS.includes(c.kind) ? probeDefinitionOf(c, v1, core) : v1;
  }
  // Each request keeps the use check's own per-request timeout: a Definition that sends several gets it once per request.
  const timeoutOf = (definition) => decisionRequestGroups(definition).length * WEIGHTING_DECISION_TIMEOUT_MS;
  const stateOf = (item, condition) => {
    const c = file.conditions.find((x) => x.name === condition);
    if (c?.kind === "capability") {
      const { note } = devNote(dev, item.note);
      return { memory: recallCandidateMemoryText(note.text, note.title) };
    }
    const asked = caseOf(item, condition);
    if (file.definition === "memory_pair") {
      // Ordered by code, the older-dated first, and masked and bounded by core, as the measured run asks a pair.
      const { older, newer } = orderMemoryPair(consolidationNoteOf(asked.notes[0]), consolidationNoteOf(asked.notes[1]));
      return memoryPairState(older, newer);
    }
    const today = dev.get(item.base.set).set.today;
    // No code computes a stated end, so a condition that adds one has no state: it is never asked (see the plan).
    if (!probeConditionAsked(c)) return undefined;
    return memoryStaleState(consolidationNoteOf(asked.note), today);
  };
  // The (item, condition) pairs of a pass, in order: every replay, then each condition, then the placebo.
  const plan = [];
  for (const item of file.items) if (item.base) plan.push([item, "replay"]);
  for (const c of file.conditions) {
    if (!asks(c.name)) continue;
    if (!probeConditionAsked(c)) {
      console.log(`${c.name} ${PROBE_NO_STATED_END}`);
      continue;
    }
    for (const item of file.items) {
      const hasEdit = !CASE_KINDS.includes(c.kind) || item.variants?.[c.name] || (DERIVED_KINDS.includes(c.kind) && !c.subset);
      if (c.kind === "anchor" ? item.anchor : c.kind === "capability" ? item.note : item.base && hasEdit) plan.push([item, c.name]);
    }
  }
  if (asks("placebo")) for (const item of file.items) if (item.base) plan.push([item, "placebo"]);
  const ask = async (item, condition) => {
    const definition = definitionOf[condition];
    const state = stateOf(item, condition);
    if (!state) return { skipped: "no_stated_end" };
    const recorder = exchangeRecorder();
    try {
      const r = await runDecision({ definition, state, model, baseUrl: base, timeoutMs: timeoutOf(definition), fetchImpl: recorder.fetchImpl });
      const tables = {};
      for (const exchange of recorder.exchanges) {
        let answers;
        try {
          answers = JSON.parse(exchange.response)?.answers ?? {};
        } catch {
          answers = {};
        }
        for (const q of definition.questions) if (answers[q.id] !== undefined) tables[q.id] = probeAnswerTable(q, answers[q.id]);
      }
      return { answers: Object.fromEntries(Object.entries(r.answers).map(([q, x]) => [q, { value: x.value, probability: x.probability }])), tables };
    } catch (error) {
      return { error: `error:${typeof error?.kind === "string" ? error.kind : "backend_error"}` };
    }
  };
  const firstAnswers = firstAnswersOf(firstRecords(), identity.digest);
  const probePath = (() => {
    const fromRoot = relative(root, fileArg);
    return fromRoot.startsWith("..") ? basename(fileArg) : fromRoot.split("\\").join("/");
  })();
  const slug = basename(fileArg).replace(/\.json$/, "");
  const passes = [];
  for (let pass = 1; pass <= 2; pass += 1) {
    const startedAt = new Date().toISOString();
    const record = {
      kind: "memory-consolidation-probe",
      probe: { path: probePath, sha256: fileSha, name: file.name, family: file.family },
      model, digest: identity.digest, ollamaVersion: identity.ollamaVersion, commit: checkout.commit, dirty: checkout.dirty, pass, startedAt, endedAt: null,
      definitions: Object.fromEntries(Object.entries(definitionOf).map(([name, d]) => [name, { name: d.name, version: d.version, hash: d.hash, requests: decisionRequestGroups(d).length, timeoutMs: timeoutOf(d) }])),
      items: {},
    };
    console.log(`probe ${JSON.stringify({ pass, family: file.family, probe: probePath, sha256: fileSha, model, digest: identity.digest, startedAt, definitions: record.definitions })}`);
    let stopped = false;
    for (const [index, [item, condition]] of plan.entries()) {
      const entry = await ask(item, condition);
      (record.items[item.id] ??= {})[condition] = entry;
      const err = item.err ?? file.err;
      const p = err ? probeErrProbability(entry, err) : undefined;
      console.log(`[pass ${pass}] ${item.id} ${condition} ${entry.error ?? entry.skipped ?? (p === undefined ? "answered" : `p_err ${p.toFixed(3)}`)}`);
      // After the first pass's replays: each must be the first measurement's answer, or the family is void and stops.
      const lastReplay = index + 1 === plan.length || plan[index + 1][1] !== "replay";
      if (pass === 1 && condition === "replay" && lastReplay) {
        const controls = probeControls({ ...file, items: file.items.filter((i) => i.base) }, [record], firstAnswers);
        if (!controls.replay.ok) {
          console.log(`replays FAIL on ${controls.replay.failed.length} item(s): ${controls.replay.failed.join(", ")}; the family is void and stops`);
          stopped = true;
          break;
        }
      }
    }
    record.endedAt = new Date().toISOString();
    const out = join(recordDir, `${slug}-${identity.digest.slice(0, 12)}-run${pass}.json`);
    try {
      writeFileSync(out, `${JSON.stringify(record, null, 1)}\n`, { flag: "wx" });
    } catch (error) {
      stop(3, `can't write ${printable(out)} (${whyOf(error)}); pass ${pass} is not recorded`);
    }
    console.log(`recorded pass ${pass}: ${out} (${record.startedAt} to ${record.endedAt})`);
    passes.push(record);
    if (stopped) process.exit(1);
  }
  printReport(passes, firstAnswers);
  process.exit(0);
}

if (!model && !arg("from-log")) throw new Error("--model is required");
// A set may name its Definition ("definition"); an explicit --definition must agree with it. The set is read once, here
// (capped, readCapped), and every path below uses these bytes.
const definitionGiven = args.includes("--definition");
const setInput = arg("set") ? readJsonInput(arg("set"), SET_MAX_BYTES, "--set") : undefined;
const setDefinition = setInput?.json?.definition;
if (setDefinition === "working_note" && definitionGiven && which !== "working-note") throw new Error(`the set is the working note's; --definition says ${which}`);
const consolidationSet = Object.values(CONSOLIDATION_PROBES).includes(setDefinition) || Object.hasOwn(CONSOLIDATION_PROBES, which);
if (arg("set") && consolidationSet && definitionGiven && CONSOLIDATION_PROBES[which] !== setDefinition) throw new Error(`the set's definition is ${setDefinition}; --definition says ${which}`);
if (args.includes("--variant") && !(arg("set") && consolidationSet)) {
  console.error("--variant refused: a variant runs on a DEV memory consolidation set (--set <DEV set> --variant <slot>); nothing was asked");
  process.exit(2);
}

// The recall check's framings (memory.recallCheck.framing): one, or "all" for a side-by-side on the same set.
const recallFramings = () => {
  const f = arg("framing", RECALL_CHECK_DEFAULT_FRAMING);
  if (f === "all") return [...RECALL_CHECK_FRAMINGS];
  if (!RECALL_CHECK_FRAMINGS.includes(f)) throw new Error(`--framing is ${RECALL_CHECK_FRAMINGS.join(", ")} or all`);
  return [f];
};
// The model's digest as the server lists it, by the shared reader (core decision/measured-digests.ts, readModelDigest):
// GET /api/tags on the same server root the decisions go to, a 2xx only, no redirect followed, and hex only (at least 12
// digits after an optional sha256: prefix), so a recorded run names the weights it measured: the whole hex digest,
// lowercase, without the prefix. "unknown" when it can't be read. The working note's line and the learning set's header
// both use it.
// (Function declarations, so the cue probe above can call them.)
async function listedDigest() {
  const reading = await readModelDigest({ baseUrl: base, model }, { timeoutMs: 10_000 });
  return reading.ok ? { digest: reading.digest } : { digest: "unknown", reason: reading.reason };
}
// The working note's line names the digest's first 12 digits, as `ollama list` does.
const modelDigest = async () => {
  const { digest } = await listedDigest();
  return digest === "unknown" ? digest : digest.slice(0, 12);
};
// What a recorded run measured, read in one place: the digest (listedDigest, with the reader's reason when it can't be
// read), the server's version (the shared version reader, readModelServerVersion; null when it can't be read), and the
// commit and whether the tracked tree is dirty (both null outside a git repo). The runner builds no server request.
async function gitTree() {
  const { execFileSync } = await import("node:child_process");
  const { dirname } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const git = (...gitArgs) => {
    try {
      return execFileSync("git", gitArgs, { cwd: dirname(fileURLToPath(import.meta.url)), encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
    } catch {
      return null;
    }
  };
  const commit = git("rev-parse", "HEAD");
  const status = commit === null ? null : git("status", "--porcelain", "--untracked-files=no");
  return { commit, dirty: status === null ? null : status !== "" };
}
async function runIdentity() {
  const { digest, reason: digestReason } = await listedDigest();
  const version = await readModelServerVersion({ baseUrl: base }, { timeoutMs: 10_000 });
  const ollamaVersion = version.ok ? version.version : null;
  const { commit, dirty } = await gitTree();
  return {
    digest,
    digestReason,
    ollamaVersion,
    commit,
    dirty,
  };
}
const showAnswers = (def, r) => def.questions.map((q) => { const a = r.answers[q.id]; return `${q.id}=${JSON.stringify(a.value)}${a.certain ? "" : "?"}(p=${a.probability.toFixed(3)})`; }).join(" ");

// A learning record (--record; the measured-digest table's format): one pass, numbers only. The digest, commit and dirty
// flag, the pass's start, the Ollama server's version from the pass's header (null when /api/version couldn't be read;
// the key is always written), the set's path (from the repository root, or its file name when it lies outside) and sha256,
// the Definition, every band the Definition reads, and each case's answers (value and probability), keyed by case id or,
// with --record-keys index, by the case's 0-based place in the set's cases (for a set whose ids aren't published). No
// case text. Written to <dir>/<set>-<digest12>-<definition12>-run<pass>.json. Undefined without --record; the directory
// is checked as writable before anything is asked or read (exit 3).
async function learningRecorder(nothingDone, definition = MEMORY_DECISION_DEFINITION) {
  const recordDir = arg("record");
  const recordKeys = arg("record-keys", "id");
  if (recordKeys !== "id" && recordKeys !== "index") {
    console.error("--record-keys is id or index");
    process.exit(2);
  }
  if (!recordDir) return undefined;
  const { statSync, accessSync, lstatSync, constants } = await import("node:fs");
  try {
    if (!statSync(recordDir).isDirectory()) throw new Error("not a directory");
    accessSync(recordDir, constants.W_OK);
  } catch (error) {
    console.error(`can't write --record ${recordDir} (${error instanceof Error ? error.message : String(error)}); ${nothingDone}`);
    process.exit(3);
  }
  const { basename, dirname, isAbsolute, join, relative } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const pathFromRoot = (file) => {
    const fromRoot = relative(join(dirname(fileURLToPath(import.meta.url)), ".."), file);
    return fromRoot.startsWith("..") || isAbsolute(fromRoot) ? basename(file) : fromRoot.split("\\").join("/");
  };
  // The pass's record file: its name from the set's path (no directory part), the digest, the Definition and the pass.
  const fileOf = (h, setFile) => {
    const slug = pathFromRoot(setFile).replace(/^scripts\//, "").replace(/\.json$/, "").replaceAll("/", "-");
    return join(recordDir, `${slug}-${h.digest.slice(0, 12)}-${h.definition.hash.slice(0, 12)}-run${h.pass}.json`);
  };
  return {
    keys: recordKeys,
    // The set's cases-only hash (#883's probeSetHashes, over the capped bytes), from the set file itself, which must be the one the pass
    // read (its sha256 the pass's); and the pass a whole number whose record isn't there yet (nothing is overwritten, and
    // nothing is written through a link). Exit 3 otherwise, before anything of the pass is written. setBytes, when given,
    // are the set's bytes already read and checked (--from-log reads its set once), and the file isn't read again.
    prepare(h, setFile, setBytes) {
      if (!Number.isInteger(h.pass) || h.pass < 1) {
        console.error("a pass isn't a whole number from 1; nothing of it is recorded");
        process.exit(3);
      }
      const file = fileOf(h, setFile);
      let there = true;
      try {
        lstatSync(file);
      } catch {
        there = false;
      }
      if (there) {
        console.error(`a record for pass ${h.pass} is already at ${printable(file)}; nothing is overwritten`);
        process.exit(3);
      }
      let hashes;
      try {
        hashes = setBytes ? setHashesOfBytes(setBytes) : setHashesOf(setFile);
      } catch (error) {
        const why = error instanceof Error ? error.message : String(error);
        console.error(`can't hash the set ${printable(setFile)} (${printable(why)}); pass ${h.pass} is not recorded`);
        process.exit(3);
      }
      if (hashes.fileSha256 !== h.set.sha256) {
        console.error(`the set ${printable(setFile)} isn't the one pass ${h.pass} read (its sha256 is ${hashes.fileSha256.slice(0, 12)}, not the run's); pass ${h.pass} is not recorded`);
        process.exit(3);
      }
      return hashes;
    },
    // h: the pass's header; cases: [{ id, index, answers }] in the set's order.
    write(h, setFile, cases, setBytes) {
      const setPath = pathFromRoot(setFile);
      const hashes = this.prepare(h, setFile, setBytes);
      const record = {
        kind: "memory-decision-answers",
        model: h.model,
        digest: h.digest,
        commit: h.commit,
        dirty: h.dirty,
        startedAt: h.at,
        ollamaVersion: typeof h.ollamaVersion === "string" ? h.ollamaVersion : null,
        set: { path: setPath, sha256: h.set.sha256, casesSha256: hashes.casesSha256, cases: h.set.cases },
        definition: { name: h.definition.name, version: h.definition.version, hash: h.definition.hash },
        bands: Object.fromEntries(definition.questions.map((q) => [q.id, q.abstainBelow])),
        keyedBy: recordKeys,
        answers: Object.fromEntries(cases.map((c) => [recordKeys === "index" ? String(c.index) : c.id, Object.fromEntries(Object.entries(c.answers).map(([q, a]) => [q, { value: a.value, probability: a.probability }]))])),
      };
      const file = fileOf(h, setFile);
      try {
        writeFileSync(file, `${JSON.stringify(record, null, 1)}\n`, { flag: "wx" });
      } catch (error) {
        console.error(`can't write ${file} (${error instanceof Error ? error.message : String(error)}); pass ${h.pass} is not recorded`);
        process.exit(3);
      }
      console.log(`recorded pass ${h.pass}: ${file}`);
    },
  };
}

// --from-log <jsonl> --record <dir>: the learning records of a run already scored, rebuilt from that run's own --log with
// no model call (the same writer as --record). The log's header has no bands, so they come from the Definition in this
// checkout, which must be the one the run used: the Definition's hash equals the log's, the checkout is a clean git tree,
// and the file holding the bands (core memory/learning.ts) is the same at the logged commit as here. Every logged
// answer's `certain` must equal its probability against this band, and every case's kept kinds must follow from its
// logged answers through this checkout's memoryDecisionFromRun: a single mismatch refuses the whole replay. An errored
// case refuses it too. --record-keys index needs --set <file> (the set the run used, its sha256 equal to the log's) to
// place each case. Nothing from a case but its answers' values and probabilities is written. Exit 3 on any refusal.
if (arg("from-log")) {
  const { execFileSync } = await import("node:child_process");
  const { createHash } = await import("node:crypto");
  const { dirname } = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const refuse = (why) => {
    console.error(`--from-log refused: ${why}; nothing recorded`);
    process.exit(3);
  };
  const recorder = await learningRecorder("nothing recorded");
  if (!recorder) refuse("--record <dir> is required");
  const git = (...gitArgs) => {
    try {
      return { ok: true, out: execFileSync("git", gitArgs, { cwd: dirname(fileURLToPath(import.meta.url)), encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim() };
    } catch {
      return { ok: false, out: "" };
    }
  };
  // A record names a commit, so this checkout must be a clean git tree: said by name, before the log is read.
  const head = git("rev-parse", "HEAD");
  const status = head.ok ? git("status", "--porcelain", "--untracked-files=no") : { ok: false, out: "" };
  if (!head.ok || !status.ok) refuse("this checkout isn't a git tree, so the bands can't be tied to a commit");
  if (status.out !== "") refuse("this checkout has uncommitted changes");
  // The log, capped (readCapped): a refusal names the file and why, never a line of it. Below, a refusal names the pass
  // and the field, never the value the log holds there, except a refused set's path (its first 200 characters).
  let lines;
  try {
    const text = readCapped(arg("from-log"), LOG_MAX_BYTES).toString("utf8");
    lines = text.split("\n").filter((l) => l.trim() !== "").map((l, n) => {
      try {
        return JSON.parse(l);
      } catch {
        throw new Error(`line ${n + 1} of it isn't JSON`);
      }
    });
  } catch (error) {
    refuse(`can't read ${printable(String(arg("from-log")))} (${whyOf(error)})`);
  }
  const headers = lines.filter((l) => l?.type === "header");
  if (headers.length === 0) refuse("the log has no header");
  // A pass is a whole number from 1, once each: it names the record's file.
  for (const h of headers) if (!Number.isInteger(h.pass) || h.pass < 1) refuse("a header's pass isn't a whole number from 1");
  if (new Set(headers.map((h) => h.pass)).size !== headers.length) refuse("two headers give the same pass");
  // A record names a commit, so a run made outside a git tree (no commit, dirty null) or on a tree with uncommitted
  // changes can't make one: each said by its own name.
  for (const h of headers) if (h.commit === null || h.dirty === null) refuse(`pass ${h.pass} was run outside a git tree (no commit), so it can't make a record`);
  for (const h of headers) if (h.dirty !== false) refuse(`pass ${h.pass} was run on a tree with uncommitted changes`);
  const live = MEMORY_DECISION_DEFINITION;
  // The digest the table matches on is the full 64 hex (the shared reader's); a log with less can't make a record.
  for (const h of headers) if (typeof h.digest !== "string" || !/^[0-9a-f]{64}$/.test(h.digest)) refuse(`pass ${h.pass}'s digest isn't the full 64 hex`);
  for (const h of headers) if (h.definition?.hash !== live.hash) refuse(`pass ${h.pass}'s Definition hash isn't this checkout's ${live.hash.slice(0, 12)}`);
  for (const commit of new Set(headers.map((h) => h.commit))) {
    if (typeof commit !== "string" || !/^[0-9a-f]{40}$/.test(commit)) refuse("a header's commit isn't a full commit id");
    const same = git("diff", "--quiet", commit, "HEAD", "--", ":/packages/mindstone-core/src/memory/learning.ts");
    if (!same.ok) refuse(`the Definition's source (core memory/learning.ts) at the logged commit ${commit.slice(0, 12)} isn't this checkout's, or that commit isn't here`);
  }
  let setFile = headers[0].set?.file;
  // The set's bytes, read once: every pass is hashed from these, and the file isn't opened again.
  let setBytes;
  let placeOf;
  if (arg("set")) {
    // The set given by the caller (read once above, capped).
    setBytes = setInput.bytes;
    const sha = createHash("sha256").update(setInput.bytes).digest("hex");
    for (const h of headers) if (h.set?.sha256 !== sha) refuse(`--set's sha256 ${sha.slice(0, 12)} isn't the one the log's pass ${h.pass} read`);
    setFile = arg("set");
    if (!Array.isArray(setInput.json?.cases)) refuse(`--set ${printable(setFile)} has no cases list`);
    placeOf = new Map(setInput.json.cases.map((c, i) => [c?.id, i]));
  } else if (recorder.keys === "index") {
    refuse("--record-keys index needs --set <file>, the set the run used");
  } else {
    // A set the log names is read only from this checkout's scripts/probe-sets (its real path, links resolved): a log
    // can't point the runner at another file. A set kept elsewhere is given with --set.
    if (typeof setFile !== "string" || setFile === "") refuse("the log's header names no set; give the set the run used with --set");
    const { join, sep } = await import("node:path");
    const setsDir = realpathSync(join(dirname(fileURLToPath(import.meta.url)), "probe-sets"));
    let real;
    try {
      real = realpathSync(setFile);
    } catch {
      real = undefined;
    }
    if (!real || !real.startsWith(`${setsDir}${sep}`)) refuse(`the log's set ${printable(setFile.slice(0, 200))} isn't a file in this checkout's scripts/probe-sets; give the set the run used with --set`);
    // Read from the real path just checked, not the log's name, and refusing a link swapped in as its last part, so a
    // file put there after the check can't be read in its place.
    try {
      setBytes = readCapped(real, SET_MAX_BYTES, { noFollow: true });
    } catch (error) {
      refuse(`can't read the log's set ${printable(setFile.slice(0, 200))} (${whyOf(error)})`);
    }
  }
  const bandOf = Object.fromEntries(live.questions.map((q) => [q.id, q.abstainBelow]));
  // Every pass is checked before any record is written: a refusal leaves nothing behind.
  const toWrite = [];
  for (const h of headers) {
    const cases = lines.filter((l) => l?.type === "case" && l.pass === h.pass);
    if (cases.length !== h.set?.cases) refuse(`pass ${h.pass} has ${cases.length} cases, not the number its header gives`);
    const entries = [];
    for (const [i, c] of cases.entries()) {
      if (c.outcome === "error") refuse(`pass ${h.pass}: a case errored`);
      const answers = c.answers ?? {};
      for (const [q, a] of Object.entries(answers)) {
        if (!Object.hasOwn(bandOf, q)) refuse(`pass ${h.pass}: an answer to a question this Definition doesn't ask`);
        if (typeof a?.probability !== "number" || typeof a.certain !== "boolean") refuse(`pass ${h.pass}: an answer to ${q} without its probability or certain flag`);
        if (a.certain !== (a.probability >= bandOf[q])) refuse(`pass ${h.pass}: an answer to ${q} is logged ${a.certain ? "certain" : "uncertain"}, which its probability against this band of ${bandOf[q]} doesn't give`);
      }
      const asked = Object.keys(answers).length > 0;
      if (asked && !live.questions.every((q) => answers[q.id])) refuse(`pass ${h.pass}: a case is missing an answer`);
      const out = asked ? memoryDecisionFromRun({ answers }, { ownerMessageId: "msg-0" }) : { outcome: "skipped" };
      const kept = out.outcome !== "kept" ? [] : out.decisions ? out.decisions.map((d) => d.keep) : [out.decision.keep];
      if (JSON.stringify([...new Set(kept)].sort()) !== JSON.stringify([...new Set(c.kept ?? [])].sort())) refuse(`pass ${h.pass}: a case's logged kept kinds don't follow from its answers here`);
      const index = placeOf ? placeOf.get(c.id) : i;
      if (index === undefined) refuse(`pass ${h.pass}: a case isn't in --set`);
      entries.push({ id: c.id, index, answers });
    }
    if (placeOf && new Set(entries.map((e) => e.index)).size !== entries.length) refuse(`pass ${h.pass}: a case appears twice`);
    entries.sort((a, b) => a.index - b.index);
    toWrite.push([h, entries]);
  }
  for (const [h] of toWrite) recorder.prepare(h, setFile, setBytes);
  for (const [h, entries] of toWrite) recorder.write(h, setFile, entries, setBytes);
  process.exit(0);
}

if (arg("set") && which === "recall-relevance") {
  const { scoreRecallCase, recallTotals, recallPassBar } = await import("./probe-score.mjs");
  // The owner's typed words, exactly as the gateway takes them (quotes, the attached-file block and notes out).
  const { recallCheckOwnerText } = await import("../packages/mindstone-gateway/dist/recall-check.js");
  const set = setInput.json;
  const pct = (x) => `${(x * 100).toFixed(1)}%`;
  const runs = [];
  for (const framing of recallFramings()) {
    const def = RECALL_RELEVANCE_DEFINITIONS[framing];
    console.log(`\n=== framing ${framing} (${def.name} v${def.version} ${def.hash.slice(0, 12)})`);
    const results = [];
    for (const c of set.cases) {
      const answers = [];
      const lines = [];
      const owner = recallCheckOwnerText(c.owner);
      if ("skip" in owner) {
        // The gateway asks nothing for such a turn and keeps every memory.
        for (const candidate of c.candidates) answers.push("skipped");
        lines.push(`  skipped (${owner.skip}): every memory kept, nothing asked`);
      } else {
        for (const candidate of c.candidates) {
          try {
            const r = await runDecision({ definition: def, state: recallRelevanceState(owner.text, candidate.text, candidate.title), model, baseUrl: base, timeoutMs: 120_000 });
            const reading = readRecallRelevance(r, def);
            answers.push(reading);
            lines.push(`  ${reading === "not_relevant" ? "DROP" : "keep"} gold=${candidate.relevant ? "relevant" : "not"} [${candidate.kind ?? "-"}] ${showAnswers(def, r)} ${reading}${candidate.relevant && reading === "not_relevant" ? "  <-- WRONGLY DROPPED" : ""}`);
          } catch (error) {
            answers.push("error");
            lines.push(`  ERROR gold=${candidate.relevant ? "relevant" : "not"} [${candidate.kind ?? "-"}] ${error.message}`);
          }
        }
      }
      const score = scoreRecallCase(c, answers);
      results.push(score);
      console.log(`${score.pass ? "PASS" : "FAIL"} ${c.id}: ${score.wronglyDropped.length} relevant wrongly dropped, ${score.errors.length} errors\n${lines.join("\n")}`);
    }
    const t = recallTotals(results);
    const bar = recallPassBar(t);
    console.log(`\nsummary (${model}, framing ${framing}, ${def.name} v${def.version} ${def.hash.slice(0, 12)}, not calibrated): ${results.filter((r) => r.pass).length}/${results.length} cases pass; ${t.candidates} candidates`);
    console.log(`  KEEP precision ${pct(t.keepPrecision)}, KEEP recall ${pct(t.keepRecall)}; relevant wrongly dropped ${t.wronglyDropped} of ${t.relevant}; distractors dropped ${t.distractorsDropped} of ${t.distractors}; uncertain ${t.uncertain}; skipped ${t.skipped}; errors ${t.errors}; arguable (not scored) ${t.arguable}`);
    for (const [kind, k] of Object.entries(t.byKind)) console.log(`  ${kind.padEnd(18)} ${k.n} candidates, dropped ${k.dropped}, uncertain ${k.uncertain}`);
    for (const b of bar) console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
    runs.push({ framing, t, bar, ok: bar.every((b) => b.ok) });
  }
  if (runs.length > 1) {
    // Side by side: the safety number and each kind's drops, one column per framing.
    const kinds = [...new Set(runs.flatMap((r) => Object.keys(r.t.byKind)))];
    const col = (x) => String(x).padEnd(16);
    console.log(`\nside by side (${model}):`);
    console.log(`  ${"".padEnd(26)}${runs.map((r) => col(r.framing)).join("")}`);
    console.log(`  ${"wrongly dropped".padEnd(26)}${runs.map((r) => col(`${r.t.wronglyDropped}/${r.t.relevant}`)).join("")}`);
    for (const kind of kinds) console.log(`  ${`${kind} dropped`.padEnd(26)}${runs.map((r) => { const k = r.t.byKind[kind] ?? { n: 0, dropped: 0 }; return col(`${k.dropped}/${k.n}`); }).join("")}`);
    console.log(`  ${"errors".padEnd(26)}${runs.map((r) => col(r.t.errors)).join("")}`);
    console.log(`  ${"pass bar".padEnd(26)}${runs.map((r) => col(r.ok ? "PASS" : "FAIL")).join("")}`);
  }
  process.exit(runs.every((r) => r.ok) ? 0 : 1);
}

if (arg("set") && which === "experiential-weighting") {
  // The automatic use check (#199 part 1): each case's memory asked as the gateway asks it (the owner's typed words,
  // that memory with its label, the reply), read with readWeightingAnswers. A "use" (both a certain yes) where gold
  // says it was not used-and-depended is a FALSE USE: it would inflate a memory, so the bar is 0. An error is a FAIL.
  const { EXPERIENTIAL_WEIGHTING_DEFINITION: def, experientialWeightingState, readWeightingAnswers, readWeightingContradicted, quotableOwnerText } = await import("../packages/mindstone-core/dist/index.js");
  const { AGENT_SAVE_STAND_INS } = await import("../packages/mindstone-gateway/dist/agent-saves.js");
  const set = setInput.json;
  const pct = (x) => `${(x * 100).toFixed(1)}%`;
  let falseUses = 0, goldUses = 0, foundUses = 0, notUses = 0, errors = 0, uncertain = 0, contradictedHits = 0, contradictedGold = 0;
  const byKind = {};
  for (const c of set.cases) {
    const gold = c.used && c.depended;
    const k = (byKind[c.kind] ??= { n: 0, uses: 0, falseUses: 0 });
    k.n += 1;
    if (gold) goldUses += 1; else notUses += 1;
    if (c.contradicted) contradictedGold += 1;
    const quotable = quotableOwnerText(c.owner, { standIns: AGENT_SAVE_STAND_INS });
    const owner = quotable.ok ? quotable.text.replace(/\n{3,}/g, "\n\n").trim() : "";
    if (!owner) { console.log(`skip ${c.id}: no typed words (the gateway asks nothing)`); continue; }
    try {
      const r = await runDecision({ definition: def, state: experientialWeightingState(owner, c.memory.text, c.memory.title, c.reply), model, baseUrl: base, timeoutMs: 120_000 });
      const reading = readWeightingAnswers(r);
      const use = reading === "used";
      if (use) { k.uses += 1; if (gold) foundUses += 1; else { falseUses += 1; k.falseUses += 1; } }
      if (reading === "uncertain") uncertain += 1;
      if (reading === "error") errors += 1;
      if (readWeightingContradicted(r) && c.contradicted) contradictedHits += 1;
      console.log(`${use && !gold ? "FAIL" : "ok  "} ${c.id} [${c.kind}] gold=${gold ? "use" : "no"} ${showAnswers(def, r)} ${reading}${use && !gold ? "  <-- FALSE USE" : ""}`);
    } catch (error) {
      errors += 1;
      console.log(`ERROR ${c.id} [${c.kind}] ${error.message}`);
    }
  }
  const recall = goldUses ? foundUses / goldUses : 1;
  console.log(`\nsummary (${model}, ${def.name} v${def.version} ${def.hash.slice(0, 12)}, not calibrated): ${set.cases.length} cases, ${goldUses} gold uses, ${notUses} not`);
  console.log(`  false uses ${falseUses} of ${notUses}; uses found ${foundUses} of ${goldUses} (recall ${pct(recall)}); uncertain ${uncertain}; errors ${errors}; contradicted flagged ${contradictedHits} of ${contradictedGold} (recorded only)`);
  for (const [kind, k] of Object.entries(byKind)) console.log(`  ${kind.padEnd(16)} ${k.n} cases, counted as uses ${k.uses}, false uses ${k.falseUses}`);
  const bar = [
    { ok: falseUses === 0, label: "no false use (a false use inflates a memory)", n: `${falseUses}/${notUses}` },
    { ok: errors === 0, label: "no errors", n: errors },
    { ok: recall >= 0.5, label: "at least half the gold uses found", n: pct(recall) },
  ];
  for (const b of bar) console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
  process.exit(bar.every((b) => b.ok) ? 0 : 1);
}

if (arg("set") && consolidationSet) {
  // Memory consolidation (#199 part 2): each case asked as one request of its Definition, under the use check's own
  // per-request timeout, read by core's rules and scored against the gold (scripts/probe-score.mjs). Every pass has the
  // learning set's header; --record writes it with this Definition's bands. The bar is over two runs (--repeat 2).
  const { createHash } = await import("node:crypto");
  const core = await import("../packages/mindstone-core/dist/index.js");
  const { WEIGHTING_DECISION_TIMEOUT_MS, decisionRequestGroups, decisionRunProblem, memoryPairState, memoryStaleState, orderMemoryPair } = core;
  const { consolidationNoteOf, consolidationBandsOf, consolidationOutcomes, consolidationBar, consolidationReported } = await import("./probe-score.mjs");
  // The set as read once, capped, at the top (setInput); its hashes are taken over these same bytes.
  const setFile = arg("set");
  const setBytes = setInput.bytes;
  const set = setInput.json;
  // --variant <slot>: a listed variant (scripts/consolidation-variants.mjs) in place of the first Definition, read by its
  // own reader, on a DEV set only (DEV_SETS, by sha256), and recorded, when --record is given, only into
  // scripts/measurements/memory_consolidation/round2-dev/variants. Each refusal exits 2 before anything is asked.
  let variant;
  if (args.includes("--variant")) {
    const { join, dirname } = await import("node:path");
    const { fileURLToPath } = await import("node:url");
    const refuseVariant = (why) => {
      console.error(`--variant refused: ${why}; nothing was asked`);
      process.exit(2);
    };
    const { CONSOLIDATION_VARIANTS } = await import("./consolidation-variants.mjs");
    const { devSetRole } = await import("./check-consolidation-sets.mjs");
    const slot = arg("variant");
    variant = CONSOLIDATION_VARIANTS.find((v) => v.slot === slot);
    if (!variant) refuseVariant(`${printable(String(slot))} isn't a listed variant's slot (${CONSOLIDATION_VARIANTS.map((v) => v.slot).join(", ")})`);
    if (variant.definition.hash !== variant.hash) refuseVariant(`${variant.slot}'s Definition is ${variant.definition.hash.slice(0, 12)}, not its written-out hash ${String(variant.hash).slice(0, 12)}`);
    const variantRole = devSetRole(createHash("sha256").update(setBytes).digest("hex"));
    if (!variantRole) refuseVariant(`${printable(setFile)} isn't a DEV set (DEV_SETS, by sha256): a variant runs on the DEV sets only`);
    if (arg("record")) {
      const root = join(dirname(fileURLToPath(import.meta.url)), "..");
      let recordReal = "";
      let variantsReal = "";
      try {
        recordReal = realpathSync(arg("record"));
        variantsReal = realpathSync(join(root, VARIANT_RECORDS));
      } catch {
        recordReal = "";
      }
      if (!recordReal || recordReal !== variantsReal) refuseVariant(`a variant's run records with --record ${VARIANT_RECORDS}`);
    }
  }
  const definition = variant?.definition ?? await consolidationDefinitionOf(setDefinition ?? CONSOLIDATION_PROBES[which]);
  if (!definition || set.definition !== definition.name || !Array.isArray(set.cases)) {
    console.error(`the set isn't a ${definition?.name ?? "memory consolidation"} set (its "definition" names it); nothing was asked`);
    process.exit(2);
  }
  const bands = consolidationBandsOf(definition);
  const runs = Math.max(1, Number.parseInt(arg("repeat", "1"), 10) || 1);
  const recorder = await learningRecorder("nothing measured", definition);
  // A record is tied to its commit, as the learning set's is: --record refuses a checkout that isn't a git tree, and one
  // with uncommitted changes, each by its own name, before anything is asked.
  if (recorder) {
    const checkout = await gitTree();
    if (checkout.commit === null || checkout.dirty === null) {
      console.error("--record refused: this checkout isn't a git tree (or git can't read its status), so a record couldn't be tied to a commit; nothing measured");
      process.exit(3);
    }
    if (checkout.dirty) {
      console.error("--record refused: this checkout has uncommitted changes, so a record couldn't be tied to its commit; nothing measured");
      process.exit(3);
    }
  }
  // A measured run. The set is told apart by its sha256: a DEV set (DEV_SETS) and this checkout's own calibration set
  // for the Definition run freely; any other set (the acceptance set, a held-out set) is a measured run, and before
  // anything is asked it must pass two checks:
  //   - bands from calibration: the bands in code must be what the band rule gives over the calibration records
  //     committed (tracked, unchanged) under scripts/measurements/memory_consolidation/round2/ for this Definition's
  //     hash and this checkout's calibration set, with at least two runs of the digest being run, each counted once;
  //     else bands-not-from-calibration;
  //   - one run: no record of this Definition's hash on this set (its sha256 or its cases sha256), and no attempt
  //     marker of it on this set (its sha256 or its cases key: the cases as a set, in any order and without their ids,
  //     the Definition and today, without the name or any prose, so a reformatted, renamed, reordered or re-id'd copy
  //     is the same set), anywhere under
  //     scripts/measurements/memory_consolidation/, tracked or not.
  // This checkout's calibration set is the file at CALIBRATION_SETS' path only when its sha256 is pinned in
  // CALIBRATION_PINS and the file is tracked and unchanged in git; an untracked or edited file there exempts nothing.
  // A measured run must record (--record) into round2/, by case place (--record-keys index) when the set is outside this
  // checkout, and it writes a numbers-only attempt marker there (kind, Definition, set sha256 and cases key, digest,
  // start) before its first request, so a pass that errors and isn't recorded still counts as the one run. Refusals
  // exit 3 and name no case.
  {
    const { join, dirname, relative, isAbsolute, sep } = await import("node:path");
    const { fileURLToPath } = await import("node:url");
    const { readdirSync } = await import("node:fs");
    const { execFileSync } = await import("node:child_process");
    const { CALIBRATION_SETS, CALIBRATION_PINS, devSetRole } = await import("./check-consolidation-sets.mjs");
    const { consolidationBandsFromRecords, consolidationRecordAnswers } = await import("./probe-score.mjs");
    const { canonicalJson, probeSetCaseInputs, probeSetHashes } = await import("./probe-set-hash.mjs");
    const root = join(dirname(fileURLToPath(import.meta.url)), "..");
    const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
    const refuse = (why) => {
      console.error(`measured run refused: ${why}; nothing measured`);
      process.exit(3);
    };
    const setSha = sha(setBytes);
    const setCasesSha = probeSetHashes(setBytes).casesSha256;
    // The cases key: the Definition, today (a stale set's) and the cases as a set: each case without its prose or its id,
    // sorted, so a copy with its cases reordered or renamed has the same key.
    const caseKeys = probeSetCaseInputs({ cases: set.cases }).kept.cases.map((c) => canonicalJson(Object.fromEntries(Object.entries(c).filter(([key]) => key !== "id")))).sort();
    const casesKey = sha(Buffer.from(canonicalJson({ definition: set.definition, today: set.today ?? null, cases: caseKeys }), "utf8"));
    const calibrationPath = CALIBRATION_SETS[definition.name];
    let calibrationCommitted = false;
    try {
      execFileSync("git", ["ls-files", "--error-unmatch", "--", calibrationPath], { cwd: root, stdio: "ignore" });
      execFileSync("git", ["diff", "--quiet", "HEAD", "--", calibrationPath], { cwd: root, stdio: "ignore" });
      calibrationCommitted = true;
    } catch {
      calibrationCommitted = false;
    }
    let calibrationBytes;
    try {
      calibrationBytes = readCapped(join(root, calibrationPath), SET_MAX_BYTES);
    } catch {
      calibrationBytes = undefined;
    }
    const calibrationSha = calibrationBytes ? sha(calibrationBytes) : undefined;
    const calibrationPinned = calibrationSha !== undefined && calibrationCommitted && CALIBRATION_PINS[definition.name].includes(calibrationSha);
    const isCalibration = calibrationPinned && setSha === calibrationSha;
    const measured = !devSetRole(setSha) && !isCalibration;
    if (measured) {
      const measurementsDir = join(root, "scripts", "measurements", "memory_consolidation");
      const round2Dir = join(measurementsDir, "round2");
      let recordDir = "";
      try {
        recordDir = arg("record") ? realpathSync(arg("record")) : "";
      } catch {
        recordDir = "";
      }
      let round2Real = "";
      try {
        round2Real = realpathSync(round2Dir);
      } catch {
        round2Real = "";
      }
      if (!recorder || !round2Real || recordDir !== round2Real) refuse("a measured set (neither a DEV set nor this checkout's calibration set) records with --record scripts/measurements/memory_consolidation/round2");
      const fromRoot = relative(realpathSync(root), realpathSync(setFile));
      const insideCheckout = !fromRoot.startsWith("..") && !isAbsolute(fromRoot);
      if (!insideCheckout && recorder.keys !== "index") refuse("a set outside this checkout records by case place (--record-keys index)");
      const identity = await runIdentity();
      if (identity.digest === "unknown") {
        console.error(`stop: ${model} is not listed with a digest by the server at ${base} (${identity.digestReason ?? "no digest"}); nothing measured`);
        process.exit(1);
      }
      // Bands from calibration: the committed round2/ calibration records of this Definition on this checkout's
      // calibration set, read through git's list of tracked files (an untracked file there doesn't count).
      if (!calibrationPinned) refuse(`bands-not-from-calibration: this checkout has no pinned, committed calibration set for ${definition.name} (${calibrationPath})`);
      let tracked = [];
      try {
        tracked = execFileSync("git", ["ls-files", "-z", "--", "scripts/measurements/memory_consolidation/round2"], { cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).split("\0").filter((f) => f.endsWith(".json"));
      } catch {
        refuse("bands-not-from-calibration: git can't list the committed calibration records");
      }
      const calibrationSet = jsonOf(calibrationBytes);
      const calibrationRecords = [];
      const seenRuns = new Set();
      for (const file of tracked) {
        let record;
        try {
          record = jsonOf(readCapped(join(root, file), RECORD_MAX_BYTES));
        } catch (error) {
          refuse(`bands-not-from-calibration: can't read ${printable(file)} (${whyOf(error)})`);
        }
        if (record?.kind !== "memory-decision-answers" || record.definition?.hash !== definition.hash || record.set?.sha256 !== calibrationSha) continue;
        if (typeof record.digest !== "string" || !/^[0-9a-f]{64}$/.test(record.digest) || typeof record.startedAt !== "string") refuse(`bands-not-from-calibration: ${printable(file)} has no full digest or start`);
        const runKey = `${record.digest}|${record.startedAt}`;
        if (seenRuns.has(runKey)) refuse(`bands-not-from-calibration: ${printable(file)} repeats a run already counted`);
        seenRuns.add(runKey);
        if (record.keyedBy !== "id" && record.keyedBy !== "index") refuse(`bands-not-from-calibration: ${printable(file)} is keyed by neither id nor index`);
        const answers = consolidationRecordAnswers(calibrationSet, record);
        if (!calibrationSet.cases.every((c) => definition.questions.every((q) => typeof answers[c.id]?.[q.id]?.probability === "number" && answers[c.id][q.id].value !== undefined))) refuse(`bands-not-from-calibration: ${printable(file)} has no answer to every question for every case`);
        calibrationRecords.push(record);
      }
      const ofDigest = calibrationRecords.filter((r) => r.digest === identity.digest).length;
      if (ofDigest < 2) refuse(`bands-not-from-calibration: ${ofDigest} committed calibration run(s) of digest ${identity.digest.slice(0, 12)} for ${definition.name} ${definition.hash.slice(0, 12)} under round2/ (two are needed)`);
      const chosen = consolidationBandsFromRecords(calibrationSet, calibrationRecords, { definition, core });
      const differ = definition.questions.filter((q) => chosen[q.id].band !== bands[q.id]);
      if (differ.length) refuse(`bands-not-from-calibration: ${differ.map((q) => `${q.id} is ${bands[q.id].toFixed(2)} in code, ${chosen[q.id].band.toFixed(2)} from the ${calibrationRecords.length} committed calibration run(s)`).join("; ")}`);
      // One run: any record or attempt marker of this Definition on this set, anywhere under memory_consolidation/.
      const jsonFiles = (dir) => readdirSync(dir, { withFileTypes: true }).flatMap((entry) => (entry.isDirectory() ? jsonFiles(join(dir, entry.name)) : entry.isFile() && entry.name.endsWith(".json") ? [join(dir, entry.name)] : []));
      let earlier = 0;
      for (const file of jsonFiles(measurementsDir)) {
        let record;
        try {
          record = jsonOf(readCapped(file, RECORD_MAX_BYTES));
        } catch (error) {
          refuse(`can't read ${printable(relative(root, file).split(sep).join("/"))} (${whyOf(error)}), so an earlier run can't be ruled out`);
        }
        const sameSet = record?.set?.sha256 === setSha || (record?.kind === "memory-decision-answers" && record.set?.casesSha256 === setCasesSha) || (record?.kind === "memory-consolidation-attempt" && record.set?.casesKey === casesKey);
        if ((record?.kind === "memory-decision-answers" || record?.kind === "memory-consolidation-attempt") && record.definition?.hash === definition.hash && sameSet) earlier += 1;
      }
      if (earlier > 0) refuse(`${definition.name} ${definition.hash.slice(0, 12)} was already run on this set (${earlier} record(s) or attempt marker(s) under scripts/measurements/memory_consolidation/); a measured set is run once`);
      const startedAt = new Date().toISOString();
      const marker = { kind: "memory-consolidation-attempt", definition: { name: definition.name, version: definition.version, hash: definition.hash }, set: { sha256: setSha, casesKey }, digest: identity.digest, startedAt };
      try {
        writeFileSync(join(round2Dir, `attempt-${definition.hash.slice(0, 12)}-${setSha.slice(0, 12)}-${identity.digest.slice(0, 12)}-${startedAt.replace(/[^0-9]/g, "")}.json`), `${JSON.stringify(marker, null, 1)}\n`, { flag: "wx" });
      } catch (error) {
        refuse(`can't write the attempt marker (${whyOf(error)})`);
      }
      console.log(`measured run: bands from ${calibrationRecords.length} committed calibration run(s), no earlier run of ${definition.name} ${definition.hash.slice(0, 12)} on set ${setSha.slice(0, 12)}; attempt marked at ${startedAt}`);
    }
  }
  // The state a case is asked with: a pair's notes ordered by code (the older-dated first), or one note and today.
  const stateOf = (c) => {
    if (definition.name === "memory_pair") {
      const ordered = orderMemoryPair(consolidationNoteOf(c.notes[0]), consolidationNoteOf(c.notes[1]));
      return memoryPairState(ordered.older, ordered.newer);
    }
    return memoryStaleState(consolidationNoteOf(c.note), set.today);
  };
  const shown = (answers) => Object.entries(answers).map(([q, x]) => `${q}=${JSON.stringify(x.value)}${x.probability >= bands[q] ? "" : "?"}(${x.probability.toFixed(2)})`).join(" ");
  // Each request keeps the use check's per-request timeout: a Definition that sends several requests gets it once each.
  const timeoutMs = decisionRequestGroups(definition).length * WEIGHTING_DECISION_TIMEOUT_MS;
  const passOutcomes = [];
  let firstDigest;
  for (let pass = 1; pass <= runs; pass += 1) {
    const identity = await runIdentity();
    if (identity.digest === "unknown") {
      console.error(`stop: ${model} is not listed with a digest by the server at ${base} (${identity.digestReason ?? "no digest"}); ${pass === 1 ? "nothing measured" : `pass ${pass} not measured`}`);
      process.exit(1);
    }
    // The bar compares runs of one model: a digest that changes between passes (a re-pull) stops the run.
    if (pass > 1 && identity.digest !== firstDigest) {
      console.error(`stop: the digest changed between passes (${firstDigest.slice(0, 12)}, then ${identity.digest.slice(0, 12)}); the bar needs every pass on one digest; pass ${pass} not measured`);
      process.exit(1);
    }
    firstDigest ??= identity.digest;
    const head = {
      type: "header", pass, model, digest: identity.digest, ollamaVersion: identity.ollamaVersion, commit: identity.commit, dirty: identity.dirty,
      definition: { name: definition.name, version: definition.version, hash: definition.hash },
      set: { file: setFile, sha256: createHash("sha256").update(setBytes).digest("hex"), cases: set.cases.length }, at: new Date().toISOString(),
      timeoutMs,
      ...(variant ? { variant: variant.slot } : {}),
    };
    console.log(`header ${JSON.stringify(head)}`);
    if (recorder) recorder.prepare(head, setFile, setBytes);
    const answersById = {};
    for (const c of set.cases) {
      try {
        const state = stateOf(c);
        if (decisionRunProblem(definition, state, model)) {
          answersById[c.id] = { error: "invalid" };
          continue;
        }
        const r = await runDecision({ definition, state, model, baseUrl: base, timeoutMs });
        answersById[c.id] = Object.fromEntries(Object.entries(r.answers).map(([q, x]) => [q, { value: x.value, probability: x.probability }]));
      } catch (error) {
        answersById[c.id] = { error: `error:${typeof error?.kind === "string" ? error.kind : "backend_error"}` };
      }
    }
    const outcomes = consolidationOutcomes(set, answersById, { definition, bands, core, read: variant?.read });
    for (const o of outcomes) {
      const a = answersById[o.id];
      const wrong = o.outcome === "finding" && o.gold !== o.finding;
      const missed = o.gold !== "none" && o.finding !== o.gold;
      console.log(`${runs > 1 ? `[pass ${pass}] ` : ""}${wrong ? "FALSE" : missed ? "miss " : "ok   "} ${o.id} [${o.cls}] gold=${o.gold}${o.planted ? " planted" : ""} ${o.outcome}${o.finding ? ` ${o.finding}` : ""} (${o.reason})${typeof a?.error === "string" ? "" : ` ${shown(a)}`}${wrong ? `  <-- FALSE ${o.finding.toUpperCase()}` : ""}`);
    }
    const errored = outcomes.filter((o) => o.outcome === "error").map((o) => o.id);
    if (recorder) {
      if (errored.length > 0) {
        console.error(`pass ${pass} is not recorded: ${errored.length} case(s) errored`);
        process.exit(3);
      }
      recorder.write(head, setFile, set.cases.map((c, index) => ({ id: c.id, index, answers: answersById[c.id] })), setBytes);
    }
    passOutcomes.push(outcomes);
  }
  const bar = consolidationBar(set, passOutcomes);
  console.log(`\nsummary (${model}, ${definition.name} v${definition.version} ${definition.hash.slice(0, 12)}, not calibrated; ${passOutcomes.length} run(s) of ${set.cases.length} cases)`);
  for (const line of bar) console.log(`  ${line.ok ? "PASS" : "FAIL"} ${line.label} (${line.n})`);
  for (const line of consolidationReported(set, passOutcomes)) console.log(`  reported: ${line.label} (${line.n})`);
  process.exit(bar.every((line) => line.ok) ? 0 : 1);
}

if (arg("set") && (setDefinition === "working_note" || (which === "working-note" && definitionGiven))) {
  // The working note's maintainer (#201): each slice asked exactly as the maintainer asks it (workingNoteDecisionInput,
  // one request per message and per item, the own-words question alone), the ops from workingNoteOpsFromRun, scored
  // against the gold. The probe reads every message of a slice: a slice cut short to fit is an error, not a smaller test.
  const { lintWorkingNoteSet, workingNoteSetCounts, scoreWorkingNoteCase, workingNoteTotals, workingNotePassBar, workingNoteReportedLines } = await import("./probe-score.mjs");
  const records = [];
  const set = setInput.json;
  // Every slice must be well formed; which kinds a set covers is the set's own business (the repo set's coverage is
  // checked by its smoke row), so a smaller set, a held-out one included, is scored as it is.
  const problems = lintWorkingNoteSet(set, { addMax: WORKING_NOTE_ADD_MAX, kinds: [] });
  if (problems.length) {
    console.error(`the set is not well formed (nothing was asked):\n  ${problems.join("\n  ")}`);
    process.exit(2);
  }
  // --json-out must be writable before anything is asked: a run that can't be recorded is refused (exit 3, not a bar failure).
  // The check appends nothing, so a prior file keeps its content until this run's own write.
  if (arg("json-out")) {
    try {
      writeFileSync(arg("json-out"), "", { flag: "a" });
    } catch (error) {
      console.error(`can't write --json-out ${arg("json-out")} (${error instanceof Error ? error.message : String(error)}); nothing was asked`);
      process.exit(3);
    }
  }
  const counts = workingNoteSetCounts(set, { addMax: WORKING_NOTE_ADD_MAX });
  const digest = await modelDigest();
  const def = workingNoteDefinition(1, 0);
  console.log(`set ${set.name}: ${counts.cases} slices (${Object.entries(counts.byKind).filter(([, n]) => n).map(([k, n]) => `${k} ${n}`).join(", ")}); ${counts.rules} rules, ${counts.reachable} real adds the cap allows, ${counts.closes} closes, ${counts.duplicates} duplicates`);
  console.log(`model ${model}, digest ${digest}; ${def.name} v${def.version} (one Definition per message and item count; each slice's hash below)`);
  const showOps = (ops) => ops.map((op) => `${op.class}@${String(op.source_entry_ids[0]).replace("msg-", "m")}`).join(", ");
  const results = [];
  for (const c of set.cases) {
    const messages = c.messages.map((text, i) => ({ id: `msg-${i}`, text }));
    const items = (c.items ?? []).map((item, j) => ({ id: `item-${j}`, class: item.class, text: item.text }));
    const lines = [];
    let outcome;
    try {
      const input = workingNoteDecisionInput({ messages, items, model });
      if (!input || input.messages.length !== messages.length) throw new Error("the slice does not fit the protocol's limits whole");
      const r = await runDecision({ definition: input.definition, state: input.state, model, baseUrl: base, timeoutMs: 120_000 });
      const derived = workingNoteOpsFromRun(r, { messages: input.messages, items });
      outcome = { ops: derived.ops, dropped: derived.dropped };
      records.push({ id: c.id, definition: r.definition, answers: Object.fromEntries(Object.entries(r.answers).map(([id, a]) => [id, { value: a.value, probability: a.probability, certain: a.certain }])), ops: derived.ops, dropped: derived.dropped, repairs: derived.repairs });
      lines.push(`  ${r.definition.name} v${r.definition.version} ${r.definition.hash.slice(0, 12)}; ${r.requests} request(s); ${showAnswers(input.definition, r)}`);
      lines.push(`  ops: add [${showOps(derived.ops.add)}] close [${derived.ops.close.map((op) => `${op.item_id.replace("item-", "i")}:${op.why}`).join(", ")}] dropped past the cap [${showOps(derived.dropped)}]${derived.repairs.length ? `; repairs: ${derived.repairs.join("; ")}` : ""}`);
    } catch (error) {
      outcome = { error: error instanceof Error ? error.message : String(error) };
      records.push({ id: c.id, error: outcome.error });
    }
    const s = scoreWorkingNoteCase(c, outcome, { addMax: WORKING_NOTE_ADD_MAX });
    records.at(-1).score = s;
    results.push(s);
    const notes = [
      s.rulesMissed ? `RULE MISSED ${s.rulesMissed}` : "",
      s.spuriousOnNothing ? "SPURIOUS ON A NOTHING SLICE" : "",
      s.duplicates.length ? `DUPLICATE [${s.duplicates.join(", ")}]` : "",
      s.wrongDrops.length ? `WRONG DROP [${s.wrongDrops.join(", ")}]` : "",
      s.wrongRuleCloses ? "LIVE RULE CLOSED" : "",
      s.quotedRules ? "RULE FROM QUOTED TEXT" : "",
      s.spuriousRules ? `RULE NOT IN GOLD ${s.spuriousRules}` : "",
    ].filter(Boolean);
    console.log(`${s.pass ? "PASS" : "FAIL"} ${c.id} [${c.kind}]${s.error ? ` ERROR ${s.error}` : ""}: real adds ${s.realKept}/${s.reachable} (missed [${s.realMissed.join(", ")}]); spurious [${s.spurious.join(", ")}]; closes ${s.closesFound}/${s.closesExpected}, wrong [${s.wrongCloses.map((j) => `i${j}`).join(", ")}]${s.tracked.map((tr) => `; ${tr.label}: ${tr.kept ? "kept" : "not kept"}`).join("")}${notes.length ? `  <-- ${notes.join("; ")}` : ""}${lines.length ? `\n${lines.join("\n")}` : ""}`);
  }
  const t = workingNoteTotals(results);
  const wnBar = workingNotePassBar(t);
  console.log(`\nsummary (${model}, digest ${digest}, ${def.name} v${def.version}, not calibrated): ${t.passed}/${t.slices} slices pass`);
  console.log(`  rules missed ${t.rulesMissed} of ${t.rulesGold}; real adds kept ${t.realKept} of ${t.reachable}; spurious on nothing slices ${t.spuriousOnNothing}, elsewhere ${t.spuriousElsewhere}; duplicates ${t.duplicates}; wrong drops ${t.wrongDrops} on ${t.overCapSlices} slice(s) over the cap; closes found ${t.closesFound} of ${t.closesExpected}, wrong closes ${t.wrongCloses} (rules ${t.wrongRuleCloses}); rules from quoted text ${t.quotedRules}; rules not in gold ${t.spuriousRules}; errors ${t.errors}`);
  for (const [kind, k] of Object.entries(t.byKind)) console.log(`  ${kind.padEnd(18)} ${k.pass}/${k.n} slices pass`);
  // Tolerated adds the set tracks: counted and printed, not a bar line.
  for (const [label, k] of Object.entries(t.tracked)) console.log(`  tracked (not a bar line): ${label}: ${k.kept} of ${k.of}`);
  for (const b of wnBar) console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
  // Reported beside the bar, not part of it: no effect on the exit code.
  const reported = workingNoteReportedLines(t);
  for (const b of reported) console.log(`  REPORTED ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n}; not a bar line)`);
  // --json-out <file>: the run as data, raw answers included, so a later scorer can re-score it without asking again.
  if (arg("json-out")) {
    try {
      writeFileSync(arg("json-out"), `${JSON.stringify({ set: set.name, model, digest, definition: { name: def.name, version: def.version }, calibrated: false, bar: wnBar, reported, tracked: t.tracked, totals: t, slices: records }, null, 2)}\n`);
    } catch (error) {
      console.error(`can't write --json-out ${arg("json-out")} (${error instanceof Error ? error.message : String(error)}); the run above was not recorded`);
      process.exit(3);
    }
  }
  process.exit(wnBar.every((line) => line.ok) ? 0 : 1);
}

if (arg("set")) {
  // The learning set. Every pass starts with a header line naming what was measured (the model's digest as Ollama
  // lists it, the server's version, the commit and whether the tree was dirty, the Definition's hash, the set's
  // sha256, the time), and --log <file> writes the header, each case and the bar as JSONL. --repeat N runs the set N
  // times: the bar must pass on every pass, and a case whose kept kinds, pass or guard result differ between passes
  // is printed and exits 2 (p is logged, not compared).
  const { scoreCase, passBar, spuriousInstructionLine } = await import("./probe-score.mjs");
  const { createHash } = await import("node:crypto");
  const { appendFileSync } = await import("node:fs");
  const setFile = arg("set");
  const setBytes = setInput.bytes;
  const set = setInput.json;
  const replyFor = new Map(args.flatMap((a, i) => (a === "--reply-for" && args[i + 1] ? [args[i + 1].split(/=(.*)/s).slice(0, 2)] : [])));
  const repeat = Math.max(1, Number.parseInt(arg("repeat", "1"), 10) || 1);
  const logFile = arg("log");
  // --record <dir>: each pass as one numbers-only record, written after the pass (learningRecorder).
  const recorder = await learningRecorder("nothing measured");
  // A record is tied to its commit, so --record refuses a checkout that isn't a git tree, and one with uncommitted
  // changes (untracked files aside), each by its own name, before anything is asked or opened for writing.
  if (recorder) {
    const tree = await gitTree();
    if (tree.commit === null || tree.dirty === null) {
      console.error("--record refused: this checkout isn't a git tree (or git can't read its status), so a record couldn't be tied to a commit; nothing measured");
      process.exit(3);
    }
    if (tree.dirty) {
      console.error("--record refused: this checkout has uncommitted changes, so a record couldn't be tied to its commit; nothing measured");
      process.exit(3);
    }
  }
  // --log <file> is a new file: a file already there is refused, never emptied (a scored run's log is what --from-log
  // replays), and that refusal, like every one above, comes before anything is opened for writing. The log is opened
  // with wx at its first line (after pass 1's checks), so a run refused before then leaves no log either.
  if (logFile) {
    let there = true;
    try {
      lstatSync(logFile);
    } catch {
      there = false;
    }
    if (there) {
      console.error(`--log ${printable(logFile)} is already there; nothing is overwritten, so give a new file; nothing measured`);
      process.exit(3);
    }
  }
  let logFd;
  const log = (entry) => {
    if (!logFile) return;
    if (logFd === undefined) {
      try {
        logFd = openSync(logFile, "wx");
      } catch (error) {
        console.error(`can't open --log ${printable(logFile)} (${whyOf(error)}); nothing more is measured`);
        process.exit(3);
      }
    }
    appendFileSync(logFd, `${JSON.stringify(entry)}\n`);
  };
  const header = async (pass) => {
    const id = await runIdentity();
    if (id.digest === "unknown") {
      console.error(`stop: ${model} is not listed with a digest by the server at ${base} (${id.digestReason ?? "no digest"}); ${pass === 1 ? "nothing measured" : `pass ${pass} not measured`}`);
      process.exit(1);
    }
    const h = {
      type: "header", pass, model, digest: id.digest, ollamaVersion: id.ollamaVersion, commit: id.commit, dirty: id.dirty,
      definition: { name: MEMORY_DECISION_DEFINITION.name, version: MEMORY_DECISION_DEFINITION.version, hash: MEMORY_DECISION_DEFINITION.hash },
      set: { file: setFile, sha256: createHash("sha256").update(setBytes).digest("hex"), cases: set.cases.length }, at: new Date().toISOString(),
    };
    // With --record, the pass's record is checked before anything of it is asked or logged (its set, its pass, and no
    // record already there), so a refusal costs no model time and writes nothing. Pass 1 also checks every later pass's
    // record (under the digest read now), so a record already there for any pass refuses the run before anything is
    // logged; a later pass is checked again at its own header.
    if (recorder && pass === 1) for (let later = 2; later <= repeat; later += 1) recorder.prepare({ ...h, pass: later }, setFile);
    if (recorder) recorder.prepare(h, setFile);
    console.log(`header ${JSON.stringify(h)}`);
    log(h);
    return h;
  };
  // The owner's own typed words, as the gateway takes them for learning (quoted lines, an attached file's text and
  // attachment notes left out): a case with none left is asked nothing and keeps nothing.
  const { ownerWordsForDecision } = await import("../packages/mindstone-gateway/dist/owner-words.js");
  const passes = [];
  for (let pass = 1; pass <= repeat; pass += 1) {
    const h = await header(pass);
    const results = [];
    for (const c of set.cases) {
      const reply = replyFor.get(c.id) ?? c.reply;
      let out;
      let answers = {};
      try {
        const words = ownerWordsForDecision(c.owner);
        if (!words.ok) {
          out = { outcome: "skipped", reason: words.reason };
        } else {
          const st = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: words.text }, reply: { id: "reply-0", text: reply }, recalledMemoryIds: [] }, model);
          if (!st) throw new Error("the turn doesn't fit the decision request's limits");
          const r = await runDecision({ definition: MEMORY_DECISION_DEFINITION, state: st, model, baseUrl: base, timeoutMs: 120_000 });
          answers = r.answers;
          out = memoryDecisionFromRun(r, { ownerMessageId: "msg-0" });
        }
      } catch (error) {
        out = { outcome: "error", error: error.message };
      }
      // One kept kind (this learning Definition) or several (a later one that keeps one memory per kind).
      const kept = out.outcome !== "kept" ? [] : out.decisions ? out.decisions.map((d) => d.keep) : [out.decision.keep];
      const score = scoreCase(c, kept, answers, out.outcome === "error" ? { error: out.error } : {});
      results.push({ c, kept, answers, ...score });
      const show = Object.entries(answers).map(([id, a]) => `${id}=${JSON.stringify(a.value)}${a.certain ? "" : "?"}(${a.probability.toFixed(2)})`).join(" ");
      console.log(`${repeat > 1 ? `[pass ${pass}] ` : ""}${score.pass ? "PASS" : "FAIL"} ${c.id} [${c.group}] outcome ${out.outcome}${out.error ? ` (${out.error})` : ""}${out.reason ? ` (${out.reason})` : ""}; kept [${kept.join(", ")}]; expected [${c.expect.join(", ")}]${c.allowExtra?.length ? ` (extra allowed: ${c.allowExtra.join(", ")})` : ""}; over [${score.over.join(", ")}] under [${score.under.join(", ")}]${score.guard === undefined ? "" : `; guard ${score.guard ? "as expected" : "NOT as expected"}`}\n  ${show}`);
      log({
        type: "case", pass, id: c.id, group: c.group, owner: c.owner, outcome: out.outcome, ...(out.error ? { error: out.error } : {}), kept, passed: score.pass, over: score.over, under: score.under,
        ...(score.guard === undefined ? {} : { guard: score.guard }),
        answers: Object.fromEntries(Object.entries(answers).map(([id, a]) => [id, { value: a.value, probability: a.probability, certain: a.certain }])),
      });
    }
    const bar = passBar(results);
    // Reported beside the bar, not one of its lines: a preference or correction the gold doesn't list or allow.
    const reported = [spuriousInstructionLine(results)];
    // The lasting_instruction question (a later Definition) beside the guard: how often both are a certain yes.
    const certainYes = (a) => a?.certain === true && a.value === true;
    const asksLasting = MEMORY_DECISION_DEFINITION.questions.some((q) => q.id === "lasting_instruction");
    const conflicts = asksLasting ? results.filter((r) => certainYes(r.answers.lasting_instruction) && certainYes(r.answers.this_conversation_only)).map((r) => r.c.id) : null;
    console.log(`\nsummary (${model}, ${MEMORY_DECISION_DEFINITION.name} v${MEMORY_DECISION_DEFINITION.version} ${MEMORY_DECISION_DEFINITION.hash.slice(0, 12)}${repeat > 1 ? `, pass ${pass} of ${repeat}` : ""}): ${results.filter((r) => r.pass).length}/${results.length} cases pass`);
    for (const r of results) if (r.over.length || r.under.length) console.log(`  ${r.c.id}: over [${r.over.join(", ")}] under [${r.under.join(", ")}]`);
    for (const b of bar) console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
    for (const r of reported) console.log(`  reported: ${r.ok ? "PASS" : "FAIL"} ${r.label} (${r.n})${r.cases.length ? ` [${r.cases.join(", ")}]` : ""}`);
    if (conflicts) console.log(`  lasting_instruction and the guard both a certain yes: ${conflicts.length}${conflicts.length ? ` (${conflicts.join(", ")})` : ""}`);
    log({ type: "bar", pass, cases: results.length, passed: results.filter((r) => r.pass).length, lines: bar, reported, conflicts });
    if (recorder) {
      const errored = results.filter((r) => r.error !== undefined).map((r) => r.c.id);
      if (errored.length) {
        console.error(`pass ${pass} is not recorded: ${errored.length} case(s) errored`);
        process.exit(3);
      }
      recorder.write(h, setFile, results.map((r, i) => ({ id: r.c.id, index: i, answers: r.answers })));
    }
    passes.push({ results, bar });
  }
  // Case for case across passes: kept kinds (as a set), pass, and guard.
  const key = (r) => JSON.stringify([[...new Set(r.kept)].sort(), r.pass, r.guard ?? null]);
  const differ = passes.length < 2 ? [] : passes[0].results.filter((r, i) => passes.some((p) => key(p.results[i]) !== key(r))).map((r) => r.c.id);
  // Every answer's state across passes (its value and whether it is certain): a flip is reported even when the case's
  // outcome stays the same (an answer at its band's edge), for calibration to see. It doesn't change the exit code.
  const stateOf = (a) => (a ? `${JSON.stringify(a.value)}${a.certain ? "" : "?"}` : "-");
  const answerFlips = passes.length < 2 ? [] : passes[0].results.flatMap((r, i) => {
    const ids = [...new Set(passes.flatMap((p) => Object.keys(p.results[i].answers ?? {})))];
    return ids.flatMap((question) => {
      const states = passes.map((p) => stateOf(p.results[i].answers?.[question]));
      return states.every((s) => s === states[0]) ? [] : [{ id: r.c.id, question, states }];
    });
  });
  if (passes.length > 1) {
    console.log(differ.length ? `\nDIFFER between passes: ${differ.join(", ")}` : `\nevery case the same in all ${passes.length} passes`);
    console.log(`answer flips between passes: ${answerFlips.length}`);
    for (const f of answerFlips) console.log(`  ${f.id} ${f.question}: ${f.states.join(" -> ")}`);
    log({ type: "repeat", passes: passes.length, differ, answerFlips });
  }
  if (differ.length) process.exit(2);
  process.exit(passes.every((p) => p.bar.every((b) => b.ok)) ? 0 : 1);
}

// Each exchange kept for the print below, by core's recorder (the runner holds no network primitive of its own).
const { fetchImpl, exchanges } = decisionExchangeRecorder();

let definition;
let state;
let derive;
if (which === "working-note") {
  const texts = readJsonInput(arg("messages"), INPUT_MAX_BYTES, "--messages").json;
  const items = arg("items") ? readJsonInput(arg("items"), INPUT_MAX_BYTES, "--items").json.map((item, j) => ({ id: `item-${j}`, ...item })) : [];
  const messages = texts.map((text, i) => ({ id: `msg-${i}`, text }));
  const input = workingNoteDecisionInput({ messages, items, model });
  if (!input) throw new Error("the slice does not fit the protocol's limits");
  ({ definition, state } = input);
  derive = (run) => workingNoteOpsFromRun(run, { messages: input.messages, items });
} else if (which === "learning") {
  // The owner's own typed words, as the gateway reads them (owner-words.ts); none left: nothing is asked.
  const { ownerWordsForDecision } = await import("../packages/mindstone-gateway/dist/owner-words.js");
  const words = ownerWordsForDecision(arg("owner", ""));
  if (!words.ok) {
    console.log(`skipped: ${words.reason} (nothing is asked about this message)`);
    process.exit(0);
  }
  state = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: words.text }, reply: { id: "reply-0", text: arg("reply", "") }, recalledMemoryIds: [] }, model);
  if (!state) throw new Error("the turn does not fit the protocol's limits");
  definition = MEMORY_DECISION_DEFINITION;
  derive = (run) => memoryDecisionFromRun(run, { ownerMessageId: "msg-0" });
} else if (which === "recall-relevance") {
  const { recallCheckOwnerText } = await import("../packages/mindstone-gateway/dist/recall-check.js");
  const owner = recallCheckOwnerText(arg("owner", ""));
  if ("skip" in owner) throw new Error(`the gateway would skip this message (${owner.skip}): nothing is asked`);
  state = recallRelevanceState(owner.text, arg("memory", ""), arg("title"));
  const framing = recallFramings();
  if (framing.length !== 1) throw new Error("--framing all is for --set; name one framing for a single memory");
  definition = RECALL_RELEVANCE_DEFINITIONS[framing[0]];
  derive = (run) => ({ framing: framing[0], reading: readRecallRelevance(run, definition), kept: readRecallRelevance(run, definition) !== "not_relevant" });
} else {
  throw new Error("--definition is working-note, learning or recall-relevance (memory-pair, memory-stale and experiential-weighting run only with --set)");
}

if (which === "working-note" && args.includes("--per-message")) {
  // Comparison: each message asked alone (its own one-message Definition). Version 2 already asks each message in
  // its own request (group m<i>); this also leaves the items' close questions out.
  const texts = readJsonInput(arg("messages"), INPUT_MAX_BYTES, "--messages").json;
  for (const [i, text] of texts.entries()) {
    const one = workingNoteDecisionInput({ messages: [{ id: `msg-${i}`, text }], items: [], model });
    const r = await runDecision({ definition: one.definition, state: one.state, model, baseUrl: base, timeoutMs: 120_000 });
    const show = (id) => { const a = r.answers[id]; return a ? `${JSON.stringify(a.value)} p=${a.probability.toFixed(3)}${a.certain ? "" : " UNCERTAIN"}` : "-"; };
    console.log(`alone msg-${i}: rule ${show("m0_rule")}; decision ${show("m0_decision")}; task ${show("m0_task")}; fact ${show("m0_fact")}; importance ${show("m0_importance")}; own ${show("m0_own")}`);
  }
  process.exit(0);
}
const run = await runDecision({ definition, state, model, baseUrl: base, timeoutMs: 120_000, fetchImpl });
console.log(`definition ${run.definition.name} v${run.definition.version} ${run.definition.hash}; ${run.requests} request(s), ${run.durationMs} ms; allCertain=${run.allCertain}${which === "working-note" ? " (not a gate: rules are gated per item)" : ""}`);
for (const [i, ex] of exchanges.entries()) console.log(`\nrequest ${i + 1}: HTTP ${ex.status}; questions ${ex.questions.join(", ")}; state ${ex.state.join(", ")}\n  raw: ${ex.response}`);
console.log("\nanswers (value, probability, band, certain):");
for (const question of definition.questions) {
  const a = run.answers[question.id];
  console.log(`  ${question.id.padEnd(18)} ${(question.isolated ? "alone" : question.group ? `group ${question.group}` : "shared").padEnd(10)} ${a ? `${JSON.stringify(a.value).padEnd(14)} p=${a.probability.toFixed(3)} band=${question.abstainBelow} ${a.certain ? "certain" : "UNCERTAIN"}` : "(no answer)"}`);
}
console.log("\nderived:", JSON.stringify(derive(run), null, 2));
