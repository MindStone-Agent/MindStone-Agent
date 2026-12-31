#!/usr/bin/env node
// Drift check for the one shared rule and fix text of a pinned provider's key (core's PROVIDER_KEY_TEXTS, which
// the doctor and every refusal use): docs/operations/LOCAL_MODELS.md quotes each template exactly, as a quoted line
// ("> <template>"), and its table fills <id>, <preset> and <VARIABLE> as core does; the CHANGELOG's entries
// (Unreleased or a released section) quote both fixes exactly. Reads the built core (npm run build:mindstone first).
//   node scripts/check-local-provider-key-fix-docs.mjs             checks the files
//   node scripts/check-local-provider-key-fix-docs.mjs --selftest  also shows each check failing on a changed copy
// Prints one line per check; exit 1 when one fails. Ends with "doc check passed." only when it reached its end.
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { changelogEntries } from "./lib/changelog-sections.mjs";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const core = await import(pathToFileURL(join(ROOT, "packages/mindstone-core/dist/index.js")).href);
const texts = core.PROVIDER_KEY_TEXTS;
const PINNED = Object.values(core.LOCAL_PROVIDER_PRESETS).map((preset) => preset.providerId);

/** The entries of a CHANGELOG text: Unreleased and every released section, so a release that moves an entry
 * out of Unreleased keeps the check green (scripts/lib/changelog-sections.mjs, the one CHANGELOG reader). */
const entries = changelogEntries;

/** The checks over the two texts: each { name, ok }. */
function checks(doc, changelog) {
  const lines = new Set(doc.split("\n").map((line) => line.trimEnd()));
  const results = [];
  for (const [key, template] of Object.entries(texts)) {
    results.push({ name: `LOCAL_MODELS.md quotes ${key}`, ok: lines.has(`> ${template}`) });
  }
  for (const providerId of PINNED) {
    const filled = (template) => core.fillProviderKeyText(template, providerId);
    const preset = Object.values(core.LOCAL_PROVIDER_PRESETS).find((entry) => entry.providerId === providerId).presetId;
    const variable = filled("<VARIABLE>");
    results.push({ name: `LOCAL_MODELS.md table row for ${providerId}`, ok: lines.has(`| \`${providerId}\` | \`${preset}\` | \`${variable}\` |`) });
    // The filled text the doctor gives is the template with exactly these three filled (no other placeholder left).
    results.push({ name: `filled fix for ${providerId} has no placeholder left`, ok: !/<(id|preset|VARIABLE)>/.test(core.providerKeyFix(providerId)) && core.providerKeyFix(providerId) === filled(core.isLocalProviderId(providerId) ? texts.localFix : texts.cloudFix) });
  }
  const notes = entries(changelog);
  for (const key of ["localFix", "cloudFix"]) results.push({ name: `CHANGELOG quotes ${key}`, ok: notes.includes(texts[key]) });
  return results;
}

const doc = readFileSync(join(ROOT, "docs/operations/LOCAL_MODELS.md"), "utf8");
const changelog = readFileSync(join(ROOT, "CHANGELOG.md"), "utf8");
let failed = 0;
for (const { name, ok } of checks(doc, changelog)) {
  console.log(`${ok ? "ok" : "FAIL"} ${name}`);
  if (!ok) failed += 1;
}

if (process.argv.includes("--selftest")) {
  // Each check must fail on a copy with one word of what it checks changed.
  const base = checks(doc, changelog);
  const variants = [
    ["LOCAL_MODELS.md, one word of the local fix changed", doc.replace(`> ${texts.localFix}`, `> ${texts.localFix.replace("register it again", "register it anew")}`), changelog],
    ["LOCAL_MODELS.md, one word of the local rule changed", doc.replace(`> ${texts.localRule}`, `> ${texts.localRule.replace("comes only", "comes mostly")}`), changelog],
    ["LOCAL_MODELS.md, one word of the cloud fix changed", doc.replace(`> ${texts.cloudFix}`, `> ${texts.cloudFix.replace("paste the key", "type the key")}`), changelog],
    ["LOCAL_MODELS.md, one word of the cloud rule changed", doc.replace(`> ${texts.cloudRule}`, `> ${texts.cloudRule.replace("comes only", "comes mostly")}`), changelog],
    ["LOCAL_MODELS.md, a table variable changed", doc.replace("`MINDSTONE_LOCAL_LMSTUDIO_API_KEY` |", "`MINDSTONE_LOCAL_LM_STUDIO_API_KEY` |"), changelog],
    ["CHANGELOG, one word of the local fix changed", doc, changelog.replace(texts.localFix, texts.localFix.replace("register it again", "register it anew"))],
    ["CHANGELOG, one word of the cloud fix changed", doc, changelog.replace(texts.cloudFix, texts.cloudFix.replace("paste the key", "type the key"))],
  ];
  for (const [what, d, c] of variants) {
    if (d === doc && c === changelog) {
      console.log(`FAIL selftest: ${what}: the copy didn't change (the text to change wasn't found)`);
      failed += 1;
      continue;
    }
    const after = checks(d, c);
    const caught = after.some((result, index) => base[index].ok && !result.ok);
    console.log(`${caught ? "ok" : "FAIL"} selftest: ${what}: ${caught ? "a check fails" : "no check fails"}`);
    if (!caught) failed += 1;
  }
}

if (failed) process.exit(1);
console.log("doc check passed.");
