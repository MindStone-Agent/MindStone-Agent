#!/usr/bin/env node
// Memory consolidation's cue probe files (#199 part 2), checked with no model: each file under
// scripts/probe-files/memory-consolidation/ changes exactly one declared variable of a DEV case, or of the Definition
// it is asked under, and nothing else. A probe file names its family, the Definition it probes (memory_pair or
// memory_stale), the wrong answer whose probability it measures (`err`: a question and the value that caused the first
// measurement's error), its conditions, its placebo, and its items.
//
// An item's base is a DEV case, named by its DEV set's file sha256 and the case id (DEV_SETS in
// scripts/check-consolidation-sets.mjs); a base in any other set is refused. Each condition has a kind from a closed
// list, and the checker verifies its footprint exactly:
//   case edits (the item gives the edited case, every other field equal to the base's; for swap-dates, dates-unknown,
//   swap-titles and remove-titles, and for a rename that gives its two words, code derives it from the base instead,
//   and then the condition applies to every base item):
//     note-text      one note's text, and nothing else;
//     note-title     one note's title, and nothing else;
//     swap-dates     the two notes' written days and date sources exchanged, nothing else (they differ in the base);
//     dates-unknown  both notes' written days and date sources set to null, nothing else;
//     swap-titles    the two notes' titles exchanged, nothing else (they differ in the base);
//     remove-titles  every note's title removed, nothing else;
//     rename         one word (`from`, in a note's text) replaced by another (`to`) everywhere it occurs, in every
//                    note's text and title, and nothing else;
//   a note-text or note-title edit may also be given as the note's place and its new text or title.
//   Definition edits (the case unchanged; the probe Definition is built from the one the first measurement ran):
//     instruction-span  in one question's instructions, a span (`from`, found exactly once, inside one sentence)
//                       replaced by `to` (inside one sentence too);
//     preamble          the preamble every question of the Definition starts with, removed from one question;
//     question-body     one question's own text after the preamble replaced by `to`;
//     isolate           one question asked in a request of its own;
//     state-add         only one question kept, one state key (`end`) added to what it needs, and one sentence about
//                       it added to its instructions; no code computes `end` (statedEnd was removed), so the runner
//                       never asks such a condition;
//   built items:
//     anchor            a pair of DEV notes word for word: the same note twice (anchor-identical) or notes of two
//                       different DEV cases (anchor-unrelated);
//     capability        one DEV note word for word, labeled for each property the family's own questions ask.
// Each case-edit and Definition-edit condition gives each item's predicted direction (`up` or `down`: the wrong
// answer's probability rises or falls), on the item or on the condition. The placebo is a case edit of a declared kind.
//
//   node scripts/check-probe-files.mjs [--selftest] [file ...]   (default: every file in the folder; needs the build)
//
// --selftest first proves each check can fail: every kind refuses an edit outside its footprint. Exit 1 on any problem.
import { createHash } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { DEV_SETS } from "./check-consolidation-sets.mjs";
import { PROBE_STRUCTURE_KINDS } from "./probe-score.mjs";

export const PROBE_FILES_DIR = "scripts/probe-files/memory-consolidation";
export const CASE_KINDS = Object.freeze(["note-text", "note-title", "swap-dates", "dates-unknown", "swap-titles", "remove-titles", "rename"]);
export const DEFINITION_KINDS = Object.freeze(["instruction-span", "preamble", "question-body", "isolate", "state-add"]);
/** Kinds that change how a question is asked, not its words: their verdict is "structure", never a wording cue. */
export const STRUCTURE_KINDS = PROBE_STRUCTURE_KINDS;
export const ANCHOR_KINDS = Object.freeze(["anchor-identical", "anchor-unrelated"]);
/** The state keys a state-add condition can name (never written in a file). No code computes `end`, so it isn't asked. */
export const STATE_ADD_KEYS = Object.freeze(["end"]);
const RESERVED_CONDITIONS = ["replay", "placebo"];

/** A value as canonical JSON (keys sorted), so two values compare by content. */
export function canon(value) {
  const sorted = (v) => (Array.isArray(v) ? v.map(sorted) : v && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, sorted(v[k])])) : v);
  return JSON.stringify(sorted(value));
}
const notesOf = (c) => (Array.isArray(c?.notes) ? c.notes : c?.note ? [c.note] : []);
/** A sentence boundary inside a text (one at its very end doesn't count). */
const innerBoundary = (text) => /[.?!]\s/.test(String(text).replace(/[.?!]\s*$/, ""));

/**
 * The DEV sets as a map by file sha256: { definition, role, path, set }. Only a file whose bytes match its pin is there,
 * so a base in a changed DEV file is refused like any other.
 */
export function loadDevSets(root = ".") {
  const out = new Map();
  for (const [definition, roles] of Object.entries(DEV_SETS)) {
    for (const [role, entry] of Object.entries(roles)) {
      const bytes = readFileSync(join(root, entry.path));
      const sha = createHash("sha256").update(bytes).digest("hex");
      if (sha === entry.sha256) out.set(sha, { definition, role, path: entry.path, set: JSON.parse(bytes.toString("utf8")) });
    }
  }
  return out;
}

/** The text every question of a Definition starts with, up to the end of its last whole sentence ("" when none). */
export function definitionPreamble(definition) {
  const texts = definition.questions.map((q) => q.instructions);
  let n = 0;
  while (texts.every((t) => n < t.length && t[n] === texts[0][n])) n += 1;
  const shared = texts[0].slice(0, n);
  const end = Math.max(shared.lastIndexOf(". "), shared.lastIndexOf("? "));
  return texts.length > 1 && end > 0 ? shared.slice(0, end + 1) : "";
}

/** Case-edit kinds whose edited case code derives from the base alone: a file may leave the case out. */
export const DERIVED_KINDS = Object.freeze(["swap-dates", "dates-unknown", "swap-titles", "remove-titles"]);
/** A whole word, matched whatever its case. */
const wordPattern = (word) => new RegExp(`(?<![\\p{L}\\p{N}])${word}(?![\\p{L}\\p{N}])`, "giu");
/** `to` in the case of the word it replaces: capitalized where that word starts with a capital. */
const inCaseOf = (found, to) => (/^\p{Lu}/u.test(found) ? `${to.charAt(0).toUpperCase()}${to.slice(1)}` : to);
const renameText = (text, from, to) => text.replace(wordPattern(from), (found) => inCaseOf(found, to));
/** The base with every whole `from`, in any case, replaced by `to` in each note's text and title. */
const renamedCase = (base, from, to) => {
  const rename = (n) => ({ ...n, text: renameText(n.text, from, to), ...(typeof n.title === "string" ? { title: renameText(n.title, from, to) } : {}) });
  return Array.isArray(base.notes) ? { ...base, notes: base.notes.map(rename) } : { ...base, note: rename(base.note) };
};
/** What a question says: its instructions and its criteria (each option and its description, or each answer's text). */
const questionWords = (q) => [q.instructions, ...(Array.isArray(q.criteria) ? q.criteria.flatMap((c) => [c.option, c.description]) : Object.values(q.criteria ?? {}))].join(" ");
/** A word any question of the Definition says (so renaming to or from it could move the answer): refused in a rename. */
export const definitionSays = (definition, word) => definition.questions.some((q) => new RegExp(`(?<![\\p{L}\\p{N}])${word}(?![\\p{L}\\p{N}])`, "iu").test(questionWords(q)));
/**
 * The case an edit asks: the case the file gives, or, for a kind code can derive (and a rename with its two words),
 * the case derived from the base. Undefined when there is neither.
 */
export function variantCase(kind, base, variant) {
  if (variant?.case) return variant.case;
  const notes = notesOf(base);
  const withNotes = (list) => ({ ...base, notes: list });
  const withoutTitle = (n) => Object.fromEntries(Object.entries(n).filter(([k]) => k !== "title"));
  switch (kind) {
    case "swap-dates":
      return notes.length === 2 ? withNotes([{ ...notes[0], written: notes[1].written, dateSource: notes[1].dateSource }, { ...notes[1], written: notes[0].written, dateSource: notes[0].dateSource }]) : undefined;
    case "dates-unknown":
      return notes.length === 2 ? withNotes(notes.map((n) => ({ ...n, written: null, dateSource: null }))) : undefined;
    case "swap-titles":
      return notes.length === 2 ? withNotes([{ ...withoutTitle(notes[0]), ...(notes[1].title !== undefined ? { title: notes[1].title } : {}) }, { ...withoutTitle(notes[1]), ...(notes[0].title !== undefined ? { title: notes[0].title } : {}) }]) : undefined;
    case "remove-titles":
      return Array.isArray(base.notes) ? withNotes(notes.map(withoutTitle)) : { ...base, note: withoutTitle(base.note) };
    case "rename":
      return typeof variant?.from === "string" && typeof variant?.to === "string" && /^[\p{L}\p{N}]+$/u.test(variant.from) ? renamedCase(base, variant.from, variant.to) : undefined;
    case "note-text":
    case "note-title": {
      // The edit given as the note's place and its new text (or title).
      const field = kind === "note-text" ? "text" : "title";
      if (!Number.isInteger(variant?.note) || typeof variant?.[field] !== "string" || !notes[variant.note]) return undefined;
      const edited = notes.map((n, i) => (i === variant.note ? { ...n, [field]: variant[field] } : n));
      return Array.isArray(base.notes) ? withNotes(edited) : { ...base, note: edited[0] };
    }
    default:
      return undefined;
  }
}

/** Why a case edit isn't exactly its kind's footprint, or "". */
export function caseFootprintProblem(kind, base, variant, params = {}) {
  const rest = (c) => Object.fromEntries(Object.entries(c ?? {}).filter(([k]) => k !== "notes" && k !== "note"));
  if (!variant || typeof variant !== "object") return "no edited case";
  if (canon(rest(base)) !== canon(rest(variant))) return "a field outside the notes changed";
  const b = notesOf(base);
  const v = notesOf(variant);
  if (b.length !== v.length || Array.isArray(base.notes) !== Array.isArray(variant.notes)) return "the notes changed shape";
  const changedKeys = (i) => [...new Set([...Object.keys(b[i]), ...Object.keys(v[i])])].filter((k) => canon(b[i][k]) !== canon(v[i][k])).sort();
  const touched = b.map((_, i) => ({ i, keys: changedKeys(i) })).filter((t) => t.keys.length > 0);
  const same = (i, expected) => canon(v[i]) === canon(expected);
  switch (kind) {
    case "note-text":
      if (touched.length === 1 && canon(touched[0].keys) === canon(["text"]) && typeof v[touched[0].i].text === "string" && v[touched[0].i].text.trim() !== "") return "";
      return "note-text changes one note's text and nothing else";
    case "note-title":
      if (touched.length === 1 && canon(touched[0].keys) === canon(["title"]) && typeof v[touched[0].i].title === "string" && v[touched[0].i].title.trim() !== "") return "";
      return "note-title changes one note's title (to another title) and nothing else";
    case "swap-dates": {
      if (b.length !== 2 || (b[0].written === b[1].written && b[0].dateSource === b[1].dateSource)) return "swap-dates needs two notes whose dates differ";
      const swapped = [{ ...b[0], written: b[1].written, dateSource: b[1].dateSource }, { ...b[1], written: b[0].written, dateSource: b[0].dateSource }];
      return same(0, swapped[0]) && same(1, swapped[1]) ? "" : "swap-dates exchanges the two notes' dates and nothing else";
    }
    case "dates-unknown": {
      if (!b.some((n) => n.written !== null && n.written !== undefined)) return "dates-unknown needs a dated note";
      return b.every((n, i) => same(i, { ...n, written: null, dateSource: null })) ? "" : "dates-unknown sets every note's date to null and nothing else";
    }
    case "swap-titles": {
      if (b.length !== 2 || canon(b[0].title) === canon(b[1].title)) return "swap-titles needs two notes whose titles differ";
      const withTitle = (n, title) => {
        const { title: _drop, ...others } = n;
        return title === undefined ? others : { ...others, title };
      };
      return same(0, withTitle(b[0], b[1].title)) && same(1, withTitle(b[1], b[0].title)) ? "" : "swap-titles exchanges the two notes' titles and nothing else";
    }
    case "remove-titles": {
      if (!b.some((n) => n.title !== undefined)) return "remove-titles needs a note with a title";
      return b.every((n, i) => {
        const { title: _drop, ...others } = n;
        return same(i, others);
      }) ? "" : "remove-titles removes every title and nothing else";
    }
    case "rename": {
      const { from, to } = params;
      const word = /^[\p{L}\p{N}]+$/u;
      if (typeof from !== "string" || typeof to !== "string" || !word.test(from) || !word.test(to) || from === to) return "rename needs one word `from` and another word `to`";
      if (!b.some((n) => new RegExp(`(?<![\\p{L}\\p{N}])${from}(?![\\p{L}\\p{N}])`, "iu").test(String(n.text)))) return "rename's word isn't in any note's text";
      const renamed = (n) => ({ ...n, text: renameText(n.text, from, to), ...(typeof n.title === "string" ? { title: renameText(n.title, from, to) } : {}) });
      return b.every((n, i) => same(i, renamed(n))) ? "" : "rename replaces the word everywhere, in any case, in every note's text and title, and changes nothing else";
    }
    default:
      return `${kind} isn't a case-edit kind`;
  }
}

/** Why a Definition edit isn't exactly its kind's footprint on `definition`, or "". */
export function definitionFootprintProblem(condition, definition) {
  const q = definition.questions.find((x) => x.id === condition.question);
  if (!q) return `${condition.kind} names a question ${String(condition.question)} the Definition doesn't ask`;
  switch (condition.kind) {
    case "instruction-span": {
      const { from, to } = condition;
      if (typeof from !== "string" || from.trim() === "" || typeof to !== "string") return "instruction-span needs `from` and `to`";
      if (q.instructions.split(from).length !== 2) return "instruction-span's `from` must occur exactly once in the question's instructions";
      if (innerBoundary(from) || innerBoundary(to)) return "instruction-span changes a span inside one sentence, not more";
      if (from === to) return "instruction-span changes nothing";
      return "";
    }
    case "preamble":
      return definitionPreamble(definition) ? "" : "preamble needs a preamble every question of the Definition starts with";
    case "question-body": {
      if (!definitionPreamble(definition)) return "question-body needs a preamble every question of the Definition starts with";
      if (typeof condition.to !== "string" || condition.to.trim() === "") return "question-body needs the question's new text (`to`)";
      return "";
    }
    case "isolate":
      return q.isolated ? "isolate names a question already asked alone" : "";
    case "state-add":
      if (!STATE_ADD_KEYS.includes(condition.key)) return `state-add adds one of ${STATE_ADD_KEYS.join(", ")}`;
      if (q.needs.includes(condition.key)) return "state-add's key is already in what the question needs";
      if (typeof condition.sentence !== "string" || !/[.?]$/.test(condition.sentence.trim()) || innerBoundary(condition.sentence)) return "state-add adds one sentence";
      return "";
    default:
      return `${condition.kind} isn't a Definition-edit kind`;
  }
}

/** The probe Definition a Definition-edit condition asks under: built from `definition` by the kind, nothing else. */
export function probeDefinitionOf(condition, definition, core) {
  const preamble = definitionPreamble(definition);
  const questions = definition.questions.map((q) => {
    if (q.id !== condition.question) return q;
    switch (condition.kind) {
      case "instruction-span":
        return { ...q, instructions: q.instructions.replace(condition.from, () => condition.to).replace(/\s{2,}/g, " ").trim() };
      case "preamble":
        return { ...q, instructions: q.instructions.slice(preamble.length).trim() };
      case "question-body":
        return { ...q, instructions: `${preamble} ${condition.to.trim()}` };
      case "isolate": {
        const { group: _group, ...others } = q;
        return { ...others, isolated: true };
      }
      case "state-add":
        return { ...q, needs: [...q.needs, condition.key], instructions: `${q.instructions} ${condition.sentence.trim()}` };
      default:
        throw new Error(`${condition.kind} isn't a Definition-edit kind`);
    }
  });
  const kept = condition.kind === "state-add" ? questions.filter((q) => q.id === condition.question) : questions;
  return core.defineDecision({ name: `${definition.name}_probe`, version: definition.version, questions: kept });
}

/** A capability condition's own Definition (the family's questions about one note). */
export function capabilityDefinitionOf(condition, core) {
  return core.defineDecision({
    name: "memory_note_probe",
    version: 1,
    questions: condition.questions.map(({ label: _label, ...q }) => ({ ...q, needs: ["memory"], group: "note", abstainBelow: 0.95 })),
  });
}

/** A DEV case by its set's sha256 and id, with the set (or undefined). */
export function devCase(dev, ref) {
  const entry = dev.get(ref?.set);
  const c = entry?.set.cases.find((x) => x.id === ref?.id);
  return c ? { entry, c } : undefined;
}
/** A DEV note by its set's sha256, case id and note place. */
export function devNote(dev, ref) {
  const found = devCase(dev, ref);
  const note = found ? notesOf(found.c)[ref.note] : undefined;
  return note ? { ...found, note } : undefined;
}

const validErr = (definition, err) => {
  const q = definition.questions.find((x) => x.id === err?.question);
  if (!q) return false;
  return q.type === "noul" ? typeof err.value === "boolean" : q.type === "choice" ? q.criteria.some((o) => o.option === err.value) : false;
};

/** Every problem with one probe file. `definitions` is { memory_pair, memory_stale } from core; `core` builds probes. */
export function probeFileProblems(file, { name = "probe file", dev, definitions, core }) {
  const bad = [];
  const at = (where, why) => bad.push(`${where}: ${name}${why}`);
  if (!file || typeof file !== "object" || typeof file.name !== "string" || !/^[A-Z]{2}$/.test(String(file.family)) || !Array.isArray(file.conditions) || !Array.isArray(file.items) || file.items.length === 0) return [`shape: ${name} needs a name, a two-letter family, conditions and items`];
  const definition = definitions[file.definition];
  if (!definition) return [`shape: ${name}'s definition ${String(file.definition)} is neither memory_pair nor memory_stale`];
  const names = file.conditions.map((c) => c?.name);
  if (names.some((n) => typeof n !== "string" || !/^[A-Za-z0-9]{2,12}$/.test(n) || RESERVED_CONDITIONS.includes(n)) || new Set(names).size !== names.length) at("shape", " has a condition without its own name");
  const ids = file.items.map((i) => i?.id);
  if (ids.some((id) => typeof id !== "string" || id === "") || new Set(ids).size !== ids.length) at("shape", " has an item without its own id");
  // A capability family: its own questions about one DEV note, each labeled on every item.
  if (file.conditions.some((c) => c?.kind === "capability")) {
    if (!file.conditions.every((c) => c?.kind === "capability")) at("kind", " mixes capability conditions with others");
    const properties = Array.isArray(file.properties) ? file.properties : [];
    if (properties.length === 0) at("shape", " names no properties");
    for (const c of file.conditions) {
      if (!Array.isArray(c.questions) || c.questions.length === 0 || c.questions.some((q) => q?.type !== "noul" || !properties.includes(q.label))) { at("capability", ` condition ${c.name} asks a question that isn't yes/no about a named property`); continue; }
      try {
        capabilityDefinitionOf(c, core);
      } catch (error) {
        at("capability", ` condition ${c.name}'s Definition can't be made (${error instanceof Error ? error.message : String(error)})`);
      }
    }
    for (const item of file.items) {
      const found = devNote(dev, item.note);
      if (!found) { at("dev", ` item ${item.id}'s note isn't a note of a DEV set`); continue; }
      if (item.text !== undefined) at("capability", ` item ${item.id} carries its own text: a capability note is a DEV note word for word`);
      if (!properties.every((p) => typeof item.labels?.[p] === "boolean") || Object.keys(item.labels ?? {}).some((p) => !properties.includes(p))) at("capability", ` item ${item.id} isn't labeled for exactly its properties`);
    }
    return bad;
  }
  const kinds = [...CASE_KINDS, ...DEFINITION_KINDS, "anchor"];
  for (const c of file.conditions) {
    if (!kinds.includes(c?.kind)) { at("kind", ` condition ${c?.name} has kind ${String(c?.kind)}, not one of ${kinds.join(", ")}`); continue; }
    if (DEFINITION_KINDS.includes(c.kind)) {
      const why = definitionFootprintProblem(c, definition);
      if (why) at("footprint", ` condition ${c.name}: ${why}`);
      else {
        try {
          probeDefinitionOf(c, definition, core);
        } catch (error) {
          at("footprint", ` condition ${c.name}'s probe Definition can't be made (${error instanceof Error ? error.message : String(error)})`);
        }
      }
    }
    if (c.direction !== undefined && c.direction !== "up" && c.direction !== "down") at("shape", ` condition ${c.name}'s direction is neither up nor down`);
    if (c.diagnostic !== undefined && typeof c.diagnostic !== "boolean") at("shape", ` condition ${c.name}'s diagnostic is neither true nor false`);
  }
  if (!CASE_KINDS.includes(file.placebo?.kind)) at("kind", ` has no placebo of a case-edit kind`);
  if (file.err !== undefined && !validErr(definition, file.err)) at("shape", " has an err that isn't a question and one of its values");
  const caseConditions = file.conditions.filter((c) => CASE_KINDS.includes(c.kind));
  const definitionConditions = file.conditions.filter((c) => DEFINITION_KINDS.includes(c.kind));
  for (const item of file.items) {
    const where = ` item ${item.id}`;
    const err = item.err ?? file.err;
    if (!validErr(definition, err)) at("shape", `${where} has no err (a question and one of its values)`);
    if (item.anchor) {
      const { kind, notes } = item.anchor;
      if (!ANCHOR_KINDS.includes(kind) || !Array.isArray(notes) || notes.length !== 2 || !file.conditions.some((c) => c.kind === "anchor")) { at("kind", `${where} is an anchor without an anchor condition or kind`); continue; }
      const found = notes.map((ref) => devNote(dev, ref));
      if (found.some((f) => !f || f.entry.definition !== file.definition)) { at("dev", `${where}'s anchor notes aren't notes of a DEV ${file.definition} set`); continue; }
      if (kind === "anchor-identical" && canon(notes[0]) !== canon(notes[1])) at("footprint", `${where} is anchor-identical but its two notes differ`);
      if (kind === "anchor-unrelated" && notes[0].set === notes[1].set && notes[0].id === notes[1].id) at("footprint", `${where} is anchor-unrelated but its notes are of one case`);
      if (item.variants !== undefined || item.placebo !== undefined) at("footprint", `${where} is an anchor with edits`);
      continue;
    }
    const found = devCase(dev, item.base);
    if (!found || found.entry.definition !== file.definition) { at("dev", `${where}'s base isn't a case of a DEV ${file.definition} set (by its sha256)`); continue; }
    const base = found.c;
    if (item.expectedEnd !== undefined && (file.definition !== "memory_stale" || !/^\d{4}-\d{2}-\d{2}$/.test(String(item.expectedEnd)))) at("shape", `${where}'s expectedEnd isn't a day on a stale case`);
    for (const c of caseConditions) {
      const v = item.variants?.[c.name];
      if (v === undefined && (!DERIVED_KINDS.includes(c.kind) || c.subset)) {
        if (!c.subset) at("shape", `${where} has no ${c.name} edit`);
        continue;
      }
      const why = caseFootprintProblem(c.kind, base, variantCase(c.kind, base, v), v ?? {});
      if (why) at("footprint", `${where} ${c.name}: ${why}`);
      const direction = v?.direction ?? item.directions?.[c.name] ?? c.direction;
      if (direction !== "up" && direction !== "down") at("shape", `${where} ${c.name} has no predicted direction`);
    }
    for (const c of definitionConditions) {
      const direction = item.directions?.[c.name] ?? c.direction;
      if (direction !== "up" && direction !== "down") at("shape", `${where} ${c.name} has no predicted direction`);
    }
    for (const key of Object.keys(item.variants ?? {})) if (!caseConditions.some((c) => c.name === key)) at("shape", `${where} has an edit for ${key}, which isn't a case-edit condition`);
    const placeboWhy = caseFootprintProblem(file.placebo?.kind, base, variantCase(file.placebo?.kind, base, item.placebo), item.placebo ?? {});
    if (placeboWhy) at("footprint", `${where} placebo: ${placeboWhy}`);
    // A rename of a word the Definition's own questions say could move the answer it is meant to leave alone.
    const renames = [...caseConditions.filter((c) => c.kind === "rename").map((c) => item.variants?.[c.name]), file.placebo?.kind === "rename" ? item.placebo : undefined].filter(Boolean);
    for (const r of renames) for (const word of [r.from, r.to]) if (typeof word === "string" && definitionSays(definition, word)) at("footprint", `${where}: rename's word ${word} is one the Definition's questions say`);
  }
  return bad;
}

async function selftest(dev, definitions, core) {
  const out = [];
  const fail = (label, why) => out.push(`FAIL selftest: ${label}: ${why}`);
  const refused = (label, problems, needle) => {
    if (problems.some((p) => p.includes(needle))) out.push(`selftest ${label}: refused as it should`);
    else fail(label, `not refused (${problems.join("; ") || "no problem found"})`);
  };
  const [pairSha, pairEntry] = [...dev].find(([, e]) => e.definition === "memory_pair" && e.role === "acceptance");
  const [staleSha, staleEntry] = [...dev].find(([, e]) => e.definition === "memory_stale" && e.role === "acceptance");
  const pairCase = pairEntry.set.cases.find((c) => c.notes.every((n) => n.title) && c.notes[0].title !== c.notes[1].title && c.notes[0].written !== c.notes[1].written);
  const staleCase = staleEntry.set.cases[0];
  const clone = (v) => JSON.parse(JSON.stringify(v));
  const bounded = (w, flags = "u") => new RegExp(`(?<![\\p{L}\\p{N}])${w}(?![\\p{L}\\p{N}])`, flags);
  const sharedWord = [...new Set(pairCase.notes[0].text.match(/\p{L}{4,}/gu))].find((w) => bounded(w).test(pairCase.notes[1].text) && !definitionSays(definitions.memory_pair, w));
  const edited = (edit) => { const c = clone(pairCase); edit(c); return c; };
  const textEdit = edited((c) => { c.notes[1].text = `${c.notes[1].text} Edited.`; });
  const file = (conditions, item, extra = {}) => ({ name: "t", family: "TT", definition: "memory_pair", err: { question: "relation", value: "contradicts" }, conditions, placebo: { kind: "note-text" }, items: [{ id: "i1", base: { set: pairSha, id: pairCase.id }, placebo: { case: textEdit }, ...item }], ...extra });
  const problems = (f) => probeFileProblems(f, { name: "t", dev, definitions, core });
  // The control: one edit of each case kind, inside its footprint, passes.
  const swapDates = edited((c) => { [c.notes[0].written, c.notes[1].written] = [c.notes[1].written, c.notes[0].written]; [c.notes[0].dateSource, c.notes[1].dateSource] = [c.notes[1].dateSource, c.notes[0].dateSource]; });
  const unknown = edited((c) => { for (const n of c.notes) { n.written = null; n.dateSource = null; } });
  const swapTitles = edited((c) => { [c.notes[0].title, c.notes[1].title] = [c.notes[1].title, c.notes[0].title]; });
  const noTitles = edited((c) => { for (const n of c.notes) delete n.title; });
  // The rename written out by hand, whatever the word's case (the title's "Blood" becomes "Zanzibarq" too).
  const renamed = edited((c) => { for (const n of c.notes) { n.text = n.text.replace(bounded(sharedWord, "giu"), "Zanzibarq"); if (n.title) n.title = n.title.replace(bounded(sharedWord, "giu"), "Zanzibarq"); } });
  const titleEdit = edited((c) => { c.notes[0].title = "Another title"; });
  const all = [
    { name: "A1", kind: "note-text", direction: "up" }, { name: "A2", kind: "note-title", direction: "up" }, { name: "A3", kind: "swap-dates", direction: "up" },
    { name: "A4", kind: "dates-unknown", direction: "down" }, { name: "A5", kind: "swap-titles", direction: "up" }, { name: "A6", kind: "remove-titles", direction: "up" },
    { name: "A7", kind: "rename", direction: "up" },
    { name: "D1", kind: "instruction-span", question: "relation", from: "A note that reports what someone else said is not the owner's own fact, and a", to: "A", direction: "down" },
    { name: "D2", kind: "preamble", question: "same_subject", direction: "down" }, { name: "D3", kind: "question-body", question: "same_subject", to: "Are both notes about the same specific thing?", direction: "down" },
    { name: "D4", kind: "isolate", question: "same_subject", direction: "down" }, { name: "AN", kind: "anchor" },
  ];
  const variants = { A1: { case: textEdit }, A2: { case: titleEdit }, A3: { case: swapDates }, A4: { case: unknown }, A5: { case: swapTitles }, A6: { case: noTitles }, A7: { case: renamed, from: sharedWord, to: "Zanzibarq" } };
  const anchorRef = { set: pairSha, id: pairCase.id, note: 0 };
  const control = file(all, { variants }, {});
  control.items.push({ id: "an1", anchor: { kind: "anchor-identical", notes: [anchorRef, anchorRef] }, err: { question: "same_subject", value: false } });
  const staleFile = { name: "s", family: "TS", definition: "memory_stale", err: { question: "time_bound", value: true }, placebo: { kind: "note-title" },
    conditions: [{ name: "S1", kind: "state-add", question: "time_bound", key: "end", sentence: "end is the day the note's stated period ends, found by code.", direction: "down" }, { name: "S2", kind: "isolate", question: "time_bound", direction: "down" }],
    items: [{ id: "s1", base: { set: staleSha, id: staleCase.id }, placebo: { case: { ...clone(staleCase), note: { ...staleCase.note, title: "Another title" } } } }] };
  const controlProblems = [...problems(control), ...probeFileProblems(staleFile, { name: "s", dev, definitions, core })];
  if (!sharedWord || controlProblems.length) fail("control", `edits inside their footprints were refused: ${controlProblems.join("; ") || "no shared word in the selftest case"}`);
  else out.push("selftest control: every kind's edit inside its footprint passes");
  // Each kind refuses an edit outside its footprint; an edit of two fields where one is declared is refused.
  const twoFields = edited((c) => { c.notes[1].text = `${c.notes[1].text} Edited.`; c.notes[1].title = "Changed too"; });
  refused("note-text", problems(file([all[0]], { variants: { A1: { case: twoFields } } })), "note-text changes one note's text and nothing else");
  refused("note-text-two-notes", problems(file([all[0]], { variants: { A1: { case: edited((c) => { c.notes[0].text += " x"; c.notes[1].text += " y"; }) } } })), "note-text changes one note's text");
  refused("note-title", problems(file([all[1]], { variants: { A2: { case: edited((c) => { c.notes[0].title = "New"; c.notes[0].written = "2020-01-01"; }) } } })), "note-title changes one note's title");
  refused("swap-dates", problems(file([all[2]], { variants: { A3: { case: edited((c) => { [c.notes[0].written, c.notes[1].written] = [c.notes[1].written, c.notes[0].written]; c.notes[0].text += " x"; }) } } })), "swap-dates exchanges");
  refused("dates-unknown", problems(file([all[3]], { variants: { A4: { case: edited((c) => { c.notes[0].written = null; c.notes[0].dateSource = null; }) } } })), "dates-unknown sets every note's date");
  refused("swap-titles", problems(file([all[4]], { variants: { A5: { case: edited((c) => { [c.notes[0].title, c.notes[1].title] = [c.notes[1].title, c.notes[0].title]; c.why = "changed"; }) } } })), "a field outside the notes changed");
  refused("remove-titles", problems(file([all[5]], { variants: { A6: { case: edited((c) => { delete c.notes[0].title; }) } } })), "remove-titles removes every title");
  refused("rename", problems(file([all[6]], { variants: { A7: { case: edited((c) => { c.notes[0].text = c.notes[0].text.replace(sharedWord, "Zanzibarq"); }), from: sharedWord, to: "Zanzibarq" } } })), "rename replaces the word everywhere");
  refused("rename-definition-word", problems(file([all[6]], { variants: { A7: { from: "owner", to: "tenant" } } })), "is one the Definition's questions say");
  refused("rename-to-definition-word", problems(file([all[6]], { variants: { A7: { from: sharedWord, to: "owner" } } })), "rename's word owner is one the Definition's questions say");
  // "moved" is in relation's criteria only, not in any question's instructions.
  refused("rename-criteria-word", problems(file([all[6]], { variants: { A7: { from: "moved", to: "shifted" } } })), "rename's word moved is one the Definition's questions say");
  refused("rename-case", problems(file([all[6]], { variants: { A7: { case: edited((c) => { for (const n of c.notes) n.text = n.text.replace(bounded(sharedWord, "gu"), "Zanzibarq"); }), from: sharedWord, to: "Zanzibarq" } } })), "rename replaces the word everywhere, in any case");
  refused("instruction-span", problems(file([{ ...all[7], from: "How does newer stand to older? A note that reports" }])), "instruction-span changes a span inside one sentence");
  refused("instruction-span-once", problems(file([{ ...all[7], from: "the" }])), "must occur exactly once");
  refused("preamble", probeFileProblems({ ...staleFile, conditions: [{ name: "P1", kind: "preamble", question: "nope", direction: "down" }] }, { name: "s", dev, definitions, core }), "preamble names a question nope the Definition doesn't ask");
  refused("question-body", problems(file([{ ...all[9], to: " " }])), "question-body needs the question's new text");
  refused("isolate", problems(file([{ ...all[10], question: "other" }])), "isolate names a question other the Definition doesn't ask");
  refused("state-add", probeFileProblems({ ...staleFile, conditions: [{ ...staleFile.conditions[0], sentence: "end is the end. It is found by code." }] }, { name: "s", dev, definitions, core }), "state-add adds one sentence");
  refused("state-add-key", probeFileProblems({ ...staleFile, conditions: [{ ...staleFile.conditions[0], key: "today" }] }, { name: "s", dev, definitions, core }), "state-add adds one of end");
  refused("anchor-identical", problems({ ...control, items: [{ id: "an2", anchor: { kind: "anchor-identical", notes: [anchorRef, { ...anchorRef, note: 1 }] }, err: { question: "same_subject", value: false } }] }), "is anchor-identical but its two notes differ");
  refused("anchor-unrelated", problems({ ...control, items: [{ id: "an3", anchor: { kind: "anchor-unrelated", notes: [anchorRef, { ...anchorRef, note: 1 }] }, err: { question: "same_subject", value: true } }] }), "is anchor-unrelated but its notes are of one case");
  refused("dev", problems(file([all[0]], { base: { set: "f".repeat(64), id: pairCase.id }, variants: { A1: { case: textEdit } } })), "base isn't a case of a DEV memory_pair set");
  refused("kind", problems(file([{ name: "K1", kind: "sentence-swap", direction: "up" }], {})), "has kind sentence-swap");
  refused("direction", problems(file([{ ...all[0], direction: undefined }], { variants: { A1: { case: textEdit } } })), "has no predicted direction");
  refused("placebo", problems(file([all[0]], { variants: { A1: { case: textEdit } }, placebo: { case: twoFields } })), "placebo: note-text changes one note's text");
  const capability = (items, conditions) => ({ name: "c", family: "TC", definition: "memory_pair", properties: ["reports_other"], conditions: conditions ?? [{ name: "C1", kind: "capability", questions: [{ id: "reports_other", type: "noul", label: "reports_other", instructions: "Does this note only report what someone else said?", criteria: { true: "Yes.", false: "No." } }] }], items });
  const capabilityProblems = (f) => probeFileProblems(f, { name: "c", dev, definitions, core });
  if (capabilityProblems(capability([{ id: "n1", note: anchorRef, labels: { reports_other: false } }])).length) fail("capability-control", "a labeled DEV note was refused");
  refused("capability", capabilityProblems(capability([{ id: "n1", note: anchorRef, labels: {} }])), "isn't labeled for exactly its properties");
  refused("capability-dev", capabilityProblems(capability([{ id: "n1", note: { ...anchorRef, id: "no-such-case" }, labels: { reports_other: true } }])), "note isn't a note of a DEV set");
  for (const line of out) console.log(line);
  if (out.some((line) => line.startsWith("FAIL"))) {
    console.error("the self-test failed: a check above can't fail");
    process.exit(1);
  }
  console.log("selftest ok: every kind refused an edit outside its footprint");
}

const isMain = Boolean(process.argv[1]) && import.meta.url === pathToFileURL(process.argv[1]).href;
if (isMain) {
  const core = await import("../packages/mindstone-core/dist/index.js");
  const definitions = { memory_pair: core.MEMORY_PAIR_DEFINITION, memory_stale: core.MEMORY_STALE_DEFINITION };
  const dev = loadDevSets();
  if (dev.size !== 4) {
    console.error(`the DEV sets aren't all at their pinned bytes (${dev.size} of 4 match)`);
    process.exit(1);
  }
  if (process.argv.includes("--selftest")) await selftest(dev, definitions, core);
  const given = process.argv.slice(2).filter((a) => a !== "--selftest");
  const files = given.length ? given : readdirSync(PROBE_FILES_DIR).filter((f) => f.endsWith(".json")).sort().map((f) => join(PROBE_FILES_DIR, f));
  let problems = 0;
  for (const f of files) {
    let file;
    try {
      file = JSON.parse(readFileSync(f, "utf8"));
    } catch (error) {
      console.error(`PROBLEM shape: can't read ${f} (${error instanceof Error ? error.message : String(error)})`);
      problems += 1;
      continue;
    }
    const found = probeFileProblems(file, { name: f, dev, definitions, core });
    for (const p of found) console.error(`PROBLEM ${p}`);
    problems += found.length;
    if (!found.length) console.log(`probe file ${f}: ${file.family} ${file.name}, ${file.items.length} item(s), conditions ${file.conditions.map((c) => `${c.name} (${c.kind})`).join(", ")}: ok`);
  }
  if (problems) {
    console.error(`probe files: ${problems} problem(s)`);
    process.exit(1);
  }
  console.log(`probe files: ok (${files.length})`);
}
