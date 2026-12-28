#!/usr/bin/env node
// Unit checks for the stored secret ownership rule, read from the built core and gateway (run by
// smoke-stored-secret-owner.sh before the gateway starts; also on its own after npm run build:mindstone):
//   - the owner each naming scheme gives (secretOwnerFromName), and the committed copy the Console checks against
//     (scripts/fixtures/stored-secret-owner-texts.json: the names, the rule and the provider key texts);
//   - the connector token names equal the gateway's CONSOLE_TOKEN_FILES;
//   - a recorded owner wins over the name; a name's owner can't be given away when storing; a bad owner is refused;
//   - the value lookup: a copy of another owner's secret is found by name (never carrying the value), a copy the
//     user also owns is allowed, a store that can't be read says so;
//   - the fix texts pass the gateway's masking unchanged (so every refusal shows them whole);
//   - names the filesystem folds (twins: ASCII case, long s, the fi ligature, sharp s, the Kelvin sign): the name's
//     state as the disk answers it, the doctor's line, the upgrade step and a connector binding or reading only an
//     exact name, a value read with the folder unlistable matched under a label no owner has, and a folder listable
//     but not searchable answering "unlisted" for a name it doesn't list;
//   - a provider's own key read with the folder unlistable is refused as a name that can't be confirmed.
// Each check prints FAIL[name]: why on failure; the last line is CHECKS_DONE count=N.
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const core = await import(pathToFileURL(join(ROOT, "packages/mindstone-core/dist/index.js")).href);
const { CONSOLE_TOKEN_FILES } = await import(pathToFileURL(join(ROOT, "packages/mindstone-gateway/dist/connectors/endpoints.js")).href);
const { maskInlineSecrets } = await import(pathToFileURL(join(ROOT, "packages/mindstone-gateway/dist/admin-api.js")).href);

let count = 0;
let failed = 0;
function check(name, ok, why) {
  count += 1;
  if (!ok) {
    failed += 1;
    console.log(`FAIL[${name}]: ${why}`);
  }
}
const ownerOf = (name) => {
  const owner = core.secretOwnerFromName(name);
  return owner ? core.secretOwnerText(owner) : null;
};

// The naming schemes, and the fixture the Console's proxy copies.
const fixture = JSON.parse(readFileSync(join(ROOT, "scripts/fixtures/stored-secret-owner-texts.json"), "utf8"));
for (const [name, expected] of Object.entries(fixture.names)) check(`name ${name}`, ownerOf(name) === expected, `${name} gives ${ownerOf(name)}, the fixture says ${expected}`);
check("fixture rule", fixture.rule === core.STORED_SECRET_OWNER_RULE, "the rule differs from the fixture");
check("fixture texts", JSON.stringify(fixture.providerKeyTexts) === JSON.stringify(core.PROVIDER_KEY_TEXTS), "PROVIDER_KEY_TEXTS differs from the fixture");
for (const [user, fix] of Object.entries(fixture.fixes ?? {})) check(`fixture fix ${user}`, core.secretOwnerFix(core.parseSecretOwner(user)) === fix, `the fix for ${user} differs from the fixture`);
check("fixture fixes", Object.keys(fixture.fixes ?? {}).length >= 7, "the fixture names no fixes");
check("provider- prefix first", ownerOf("provider-provider-x.key") === "provider:provider-x", "provider-<id>.key isn't read as provider <id>");
check("enterprise field", ownerOf("enterprise-openai.header-x-y") === "provider:enterprise-openai", "an enterprise header secret isn't its endpoint's");
check("enterprise unknown", ownerOf("enterprise-other.secret") === null, "an unknown enterprise kind gives an owner");
check("mcp", ownerOf("mcp-a-b.token") === "mcp:a-b", "an MCP token isn't its server's");
check("no owner", ownerOf("anything.secret") === null && ownerOf("gateway-token") === null, "a name with no scheme gives an owner");

// The connector names equal the gateway's own table.
const consoleNames = Object.entries(CONSOLE_TOKEN_FILES).flatMap(([id, files]) => Object.values(files).map((file) => [file.replace(/^secrets\//, ""), id]));
check("connector names", JSON.stringify(Object.fromEntries(consoleNames.sort())) === JSON.stringify(Object.fromEntries(Object.entries(core.CONNECTOR_SECRET_NAMES).sort())), "CONNECTOR_SECRET_NAMES differs from CONSOLE_TOKEN_FILES");
const cardFiles = Object.fromEntries(Object.entries(CONSOLE_TOKEN_FILES).map(([id, files]) => [id, Object.fromEntries(Object.entries(files).map(([setting, file]) => [setting, file.replace(/^secrets\//, "")]).sort())]).sort());
check("connector card files", JSON.stringify(cardFiles) === JSON.stringify(Object.fromEntries(Object.entries(core.CONNECTOR_CARD_TOKEN_FILES).map(([id, files]) => [id, Object.fromEntries(Object.entries(files).sort())]).sort())), "CONNECTOR_CARD_TOKEN_FILES differs from CONSOLE_TOKEN_FILES");
check("connector groups", core.connectorMayUse("email", "calendar") && core.connectorMayUse("calendar", "email") && !core.connectorMayUse("telegram", "synapse") && !core.connectorMayUse("email", "synapse"), "a connector may use another's secret outside the email/calendar group");
for (const [id, setting] of [["telegram", "tokenFile"], ["slack", "appTokenFile"], ["synapse", "tokenFile"], ["email", "clientSecretFile"]]) {
  const fix = core.connectorSecretFix(id, setting);
  check(`connector fix ${id}`, maskInlineSecrets(fix) === fix && fix.length > 40, `the connector fix for ${id} is missing or masked`);
}
check("connector fix slack app", core.connectorSecretFix("slack", "appTokenFile").includes("slack-app.token"), "Slack's app token fix doesn't name slack-app.token");

// Owners when storing.
const disagree = core.ownerToRecord("provider-openai.key", "provider:local-openai");
check("name keeps its owner", "error" in disagree, "an owner other than the name's was accepted");
const badForm = core.ownerToRecord("x.secret", "someone");
check("owner form", "error" in badForm, "an owner that isn't one of the forms was accepted");
const given = core.ownerToRecord("x.secret", "mcp:docs");
check("owner given", !("error" in given) && core.secretOwnerText(given.owner) === "mcp:docs", "a given owner for a name with none wasn't taken");
check("owner from name", !("error" in core.ownerToRecord("mcp-a.token", undefined)) && core.secretOwnerText(core.ownerToRecord("mcp-a.token", undefined).owner) === "mcp:a", "a name's owner isn't recorded by default");

// Records, and the value lookup, in a data folder of their own.
const dataDir = mkdtempSync(join(tmpdir(), "secret-owner-checks-"));
try {
  mkdirSync(join(dataDir, "secrets"), { recursive: true });
  const put = (name, value) => writeFileSync(join(dataDir, "secrets", name), value, { mode: 0o600 });
  put("provider-openai.key", "chk-value-openai-0001");
  put("local-openai.key", "chk-value-local-0002");
  put("same-openai.secret", "chk-value-openai-0001");
  put("x.secret", "chk-value-x-0003");
  // A record that disagrees with the name (written on the host, or under an older table): the record decides.
  mkdirSync(join(dataDir, "admin"), { recursive: true });
  writeFileSync(core.secretOwnerRecordsPath(dataDir), JSON.stringify({ owners: { "provider-openai.key": { owner: "mcp:docs", storedAt: "x" } } }));
  check("record wins", core.secretOwnerText(core.storedSecretOwner(dataDir, "provider-openai.key")) === "mcp:docs", "the name won over the record");
  core.recordSecretOwner(dataDir, "provider-openai.key", undefined);
  check("record removed", core.secretOwnerText(core.storedSecretOwner(dataDir, "provider-openai.key")) === "provider:openai", "removing a record didn't fall back to the name");
  core.recordSecretOwner(dataDir, "x.secret", { kind: "provider", id: "local-openai" });
  check("record kept", core.secretOwnerText(core.storedSecretOwner(dataDir, "x.secret")) === "provider:local-openai", "a recorded owner wasn't read back");
  check("use: own", core.storedSecretUseRefusal(dataDir, "local-openai.key", { kind: "provider", id: "local-openai" }) === undefined, "a provider can't use its own secret");
  const refusal = core.storedSecretUseRefusal(dataDir, "provider-openai.key", { kind: "provider", id: "local-openai" }) ?? "";
  check("use: other", refusal.includes(core.STORED_SECRET_OWNER_RULE) && refusal.includes("provider openai") && refusal.includes(core.providerKeyFix("local-openai")), `the refusal doesn't give the owner, the rule and the fix: ${refusal}`);
  const lmUser = { kind: "provider", id: "lmstudio" };
  const copy = core.crossOwnerSecretCopy(dataDir, lmUser, "chk-value-local-0002");
  check("copy found", copy && !("error" in copy) && copy.name === "local-openai.key", `a copy of local-openai.key wasn't found: ${JSON.stringify(copy)}`);
  check("copy carries no value", !JSON.stringify(copy ?? {}).includes("chk-value"), "the lookup's answer carries the value");
  check("copy in a header word", (core.crossOwnerSecretCopy(dataDir, lmUser, "Bearer chk-value-local-0002") ?? {}).name === "local-openai.key", "a copy inside a Bearer header wasn't found");
  check("not a copy", core.crossOwnerSecretCopy(dataDir, lmUser, "chk-unrelated-9999") === undefined, "an unrelated value was matched");
  check("placeholder", core.crossOwnerSecretCopy(dataDir, lmUser, "lm-studio") === undefined, "a preset placeholder was matched");
  // A value stored under two owners can be used by either (a stated residual).
  check("owned copy", core.crossOwnerSecretCopy(dataDir, { kind: "provider", id: "openai" }, "chk-value-openai-0001") === undefined, "a provider with its own copy was refused");
  const noOwner = core.crossOwnerSecretCopy(dataDir, lmUser, "chk-value-openai-0001");
  check("copy names the first holder", noOwner && noOwner.name === "provider-openai.key", `expected provider-openai.key, got ${JSON.stringify(noOwner)}`);
  // Per secret: a stored secret that can't be read holds back only its owner's values; a value read before it became
  // unreadable is still matched (in memory); one never read is named, not matched.
  put("locked.secret", "chk-value-locked-0004");
  core.recordSecretOwner(dataDir, "locked.secret", { kind: "mcp", id: "docs" });
  check("read before", core.storedSecretValueIndex(dataDir).names.has("chk-value-locked-0004"), "the value index didn't read locked.secret");
  chmodSync(join(dataDir, "secrets", "locked.secret"), 0o000);
  put("never.secret", "chk-value-never-0005");
  chmodSync(join(dataDir, "secrets", "never.secret"), 0o000);
  const index = core.storedSecretValueIndex(dataDir);
  check("unreadable named", JSON.stringify(index.unreadable) === JSON.stringify(["locked.secret", "never.secret"]), `the unreadable secrets weren't named: ${JSON.stringify(index.unreadable)}`);
  check("unreadable kept", (index.names.get("chk-value-locked-0004") ?? []).includes("locked.secret"), "a value read before its file became unreadable was dropped");
  check("unreadable others", index.names.has("chk-value-local-0002") && index.names.has("chk-value-x-0003"), "an unreadable secret stopped the other values being matched");
  check("never read", !index.names.has("chk-value-never-0005"), "a value never read was matched");
  check("unreadable: others pass", core.crossOwnerSecretCopy(dataDir, lmUser, "chk-unrelated-9999") === undefined, "another owner's unreadable secret held back an unrelated value");
  const lockedCopy = core.crossOwnerSecretCopy(dataDir, lmUser, "chk-value-locked-0004");
  check("unreadable: copy found", lockedCopy && lockedCopy.name === "locked.secret", `a copy of an unreadable secret's value read before wasn't found: ${JSON.stringify(lockedCopy)}`);
  const ownerHeld = core.crossOwnerSecretCopy(dataDir, { kind: "mcp", id: "docs" }, "chk-unrelated-9999");
  check("unreadable: owner held", ownerHeld && "error" in ownerHeld && ownerHeld.error.includes("locked.secret"), `the owner of an unreadable secret wasn't held back by name: ${JSON.stringify(ownerHeld)}`);
  const found = core.findCrossOwnerSecretCopies([dataDir], dataDir, {});
  check("unreadable in the finder", found.readProblems.some((text) => text.includes("locked.secret")) && found.readProblems.some((text) => text.includes("never.secret")), `the finder doesn't name the unreadable secrets: ${JSON.stringify(found.readProblems)}`);
  chmodSync(join(dataDir, "secrets", "never.secret"), 0o600);
  // A folder that can't be listed: the values read before are still matched, and the folder is named.
  chmodSync(join(dataDir, "secrets"), 0o000);
  const folder = core.storedSecretValueIndex(dataDir);
  chmodSync(join(dataDir, "secrets"), 0o700);
  check("folder named", folder.folderUnreadable === true && core.storedSecretReadProblems(dataDir, folder).some((text) => text.includes("can't be listed")), `a folder that can't be listed wasn't said so: ${JSON.stringify(folder.folderUnreadable)}`);
  check("folder kept", folder.names.has("chk-value-local-0002") && folder.names.has("chk-value-locked-0004"), "a folder that can't be listed dropped the values read before");
  chmodSync(join(dataDir, "secrets", "locked.secret"), 0o600);
} finally {
  rmSync(dataDir, { recursive: true, force: true });
}

// Every refusal shows the fix texts whole.
for (const id of ["local-openai", "lmstudio", "ollama", "ollama-cloud"]) {
  for (const text of [core.providerKeyFix(id), core.providerKeyRule(id)]) check(`masking ${id}`, maskInlineSecrets(text) === text, `the gateway's masking changes the text for ${id}`);
}
check("masking ownership", maskInlineSecrets(core.secretOwnerFix({ kind: "mcp", id: "docs" })) === core.secretOwnerFix({ kind: "mcp", id: "docs" }), "the gateway's masking changes the MCP fix");

// Names in a message are bounded, so the rule and the fix always fit.
check("names bounded", core.shownInMessage("n".repeat(1400)).length === 123 && core.shownInMessage("n".repeat(1400), 200).length === 203, "a long name isn't bounded");
// A refusal the gateway built is shown alone when other text follows it; whole with only a short prefix.
{
  const keySources = await import(pathToFileURL(join(ROOT, "packages/mindstone-gateway/dist/provider-key-sources.js")).href);
  const agentDir = mkdtempSync(join(tmpdir(), "sso-checks-"));
  writeFileSync(join(agentDir, "models.json"), JSON.stringify({ providers: { lmstudio: { baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "$SOME_OTHER_VARIABLE", models: [{ id: "m1" }] } } }));
  const refusal = keySources.providerKeySourceRefusal(agentDir, "lmstudio");
  check("refusal built", typeof refusal === "string" && refusal.endsWith(core.providerKeyFix("lmstudio")), "no refusal for lmstudio's variable");
  if (typeof refusal === "string") {
    check("refusal alone", keySources.keyRefusalText(`${refusal} ${"x".repeat(900)}`, 1500) === refusal, "a refusal followed by other text is shown with that text");
    check("refusal with a prefix", keySources.keyRefusalText(`the model call failed: ${refusal}`, 1500) === `the model call failed: ${refusal}`, "a refusal with a short prefix isn't shown whole");
  }
  rmSync(agentDir, { recursive: true, force: true });
}
// The built-in providers whose API takes its address from settings are those of Pi's catalog.
{
  const dataDir = join(ROOT, "vendor/pi/packages/ai/src/providers/data");
  const special = new Set(["azure-openai-responses", "google-vertex", "bedrock-converse-stream"]);
  const fromCatalog = {};
  for (const file of readdirSync(dataDir).filter((name) => name.endsWith(".json"))) {
    for (const models of Object.values(JSON.parse(readFileSync(join(dataDir, file), "utf8")))) {
      for (const model of Object.values(models)) if (special.has(model.api)) fromCatalog[model.provider] = model.api;
    }
  }
  check("built-in provider APIs", JSON.stringify(Object.fromEntries(Object.entries(fromCatalog).sort())) === JSON.stringify(Object.fromEntries(Object.entries(core.BUILT_IN_PROVIDER_APIS).sort())), `BUILT_IN_PROVIDER_APIS differs from Pi's catalog: ${JSON.stringify(fromCatalog)}`);
}
// Names the filesystem folds (storedSecretNameState: the disk decides, no table of letters). Twins are made in a folder
// on this runner's disk: the checks that need a disk which folds a pair run only where it does, and the TWINS line says
// how many pairs this disk folds. The others run on every disk.
{
  const dataDir = mkdtempSync(join(tmpdir(), "secret-twins-"));
  const agentDir = mkdtempSync(join(tmpdir(), "secret-twins-agent-"));
  const dir = join(dataDir, "secrets");
  try {
    mkdirSync(dir, { mode: 0o700 });
    mkdirSync(join(dataDir, "admin"), { mode: 0o700 });
    // [the name on disk, the owner's name beside it]: ASCII case, long s (U+017F), the fi ligature (U+FB01), sharp s
    // (U+00DF) and the Kelvin sign (U+212A).
    const twins = [["MCP-Twin.token", "mcp-twin.token"], ["web-ſearch-brave", "web-search-brave"], ["mcp-ﬁles.token", "mcp-files.token"], ["mcp-claß.token", "mcp-class.token"], ["Key-twin.key", "key-twin.key"]];
    for (const [disk] of twins) writeFileSync(join(dir, disk), "twin-unit-value-0001", { mode: 0o600 });
    const doctor = core.caseVariantSecretNames(dataDir);
    let folded = 0;
    for (const [disk, name] of twins) {
      let opens = false;
      try {
        readFileSync(join(dir, name));
        opens = true;
      } catch {
        // This disk doesn't fold the pair: they are two different names.
      }
      const state = core.storedSecretNameState(dataDir, name);
      check(`twin exact ${name}`, core.storedSecretNameExact(dataDir, name) === false, `${name} reads as stored exactly beside ${disk}`);
      check(`twin own ${disk}`, core.storedSecretNameState(dataDir, disk) === "exact", `${disk}, stored under that name, isn't exact`);
      const named = doctor.some((variant) => variant.name === disk && variant.like === name);
      // An ASCII case variant is named on every disk; any other pair only where this disk folds it.
      const asciiCase = disk.toLowerCase() === name;
      if (!opens) {
        check(`twin missing ${name}`, state === "missing", `${name} is ${state} on a disk that doesn't fold it onto ${disk}`);
        check(`twin doctor ${disk}`, named === asciiCase, `the doctor ${named ? "names" : "doesn't name"} ${disk} beside ${name} on a disk that doesn't fold them`);
        continue;
      }
      folded += 1;
      check(`twin state ${name}`, state === "folded", `${name} opens ${disk} but is reported ${state}`);
      check(`twin doctor ${disk}`, named, `the doctor doesn't name ${disk} beside ${name}`);
    }
    // The upgrade step binds only a name a file is stored under exactly: an MCP server naming mcp-twin.token (no file
    // has that name; on a folding disk it opens MCP-Twin.token) binds nothing. On every disk.
    const bound = core.bindStoredSecretsAtUpgrade({ dataDir, agentDirs: [agentDir], mcpServers: [{ id: "twin", url: "https://twin.example/mcp", secret: "mcp-twin.token" }] });
    check("twin upgrade bind", !bound.some((entry) => entry.name === "mcp-twin.token") && !core.readSecretRecords(dataDir).records.has("mcp-twin.token"), `the upgrade step bound mcp-twin.token, which no file is stored under: ${JSON.stringify(bound)}`);
    // A connector's file in a folder that is searchable but can't be listed (0300): its name can't be confirmed, so
    // the file isn't read, even under the connector's own name. On every disk.
    writeFileSync(join(dir, "slack-bot.token"), "twin-unit-value-0002", { mode: 0o600 });
    chmodSync(dir, 0o300);
    let unlisted;
    try {
      unlisted = core.connectorSecretRefusal(dataDir, "slack", "tokenFile", join(dir, "slack-bot.token"));
    } finally {
      chmodSync(dir, 0o700);
    }
    check("twin connector unlisted", typeof unlisted === "string" && unlisted.includes("can't be confirmed"), `connector slack read secrets/slack-bot.token with the folder unlistable: ${unlisted}`);
    // Where this disk folds names: a spelling that opens another connector's file is refused the same way.
    rmSync(join(dir, "slack-bot.token"));
    writeFileSync(join(dir, "Slack-Bot.token"), "twin-unit-value-0003", { mode: 0o600 });
    core.recordSecretOwner(dataDir, "Slack-Bot.token", { kind: "connector", id: "telegram" });
    let foldsSlack = false;
    try {
      readFileSync(join(dir, "slack-bot.token"));
      foldsSlack = true;
    } catch {
      // Two different names here.
    }
    if (foldsSlack) {
      chmodSync(dir, 0o300);
      let twinRefusal;
      try {
        twinRefusal = core.connectorSecretRefusal(dataDir, "slack", "tokenFile", join(dir, "slack-bot.token"));
      } finally {
        chmodSync(dir, 0o700);
      }
      check("twin connector folded", typeof twinRefusal === "string" && twinRefusal.includes("can't be confirmed"), `connector slack read Slack-Bot.token through secrets/slack-bot.token with the folder unlistable: ${twinRefusal}`);
    }
    // A value read through a recorded name while the folder can't be listed is matched under a label no owner has.
    writeFileSync(join(dir, "twin-label.secret"), "twin-unit-value-0004", { mode: 0o600 });
    core.recordSecretOwner(dataDir, "twin-label.secret", { kind: "mcp", id: "twin" });
    chmodSync(dir, 0o300);
    let labelled;
    try {
      labelled = core.storedSecretValueIndex(dataDir).names.get("twin-unit-value-0004") ?? [];
    } finally {
      chmodSync(dir, 0o700);
    }
    check("twin unlisted label", labelled.length === 1 && labelled[0] !== "twin-label.secret" && core.secretOwnerFromName(labelled[0]) === undefined && !core.readSecretRecords(dataDir).records.has(labelled[0]), `a value read through a recorded name with the folder unlistable is matched as ${JSON.stringify(labelled)}`);
    // A folder that can be listed but not searched (0400): a name it lists is exact, and one it doesn't list can't be
    // looked up, so it is unlisted (never missing). On every disk.
    chmodSync(dir, 0o400);
    let unsearchable;
    let listedThere;
    try {
      unsearchable = core.storedSecretNameState(dataDir, "unl-any.secret");
      listedThere = core.storedSecretNameState(dataDir, "MCP-Twin.token");
    } finally {
      chmodSync(dir, 0o700);
    }
    check("twin state unsearchable folder", unsearchable === "unlisted" && listedThere === "exact", `with the folder listable but not searchable: unl-any.secret is ${unsearchable}, MCP-Twin.token is ${listedThere}`);
    console.log(`TWINS folding=${folded}/${twins.length}`);
  } finally {
    chmodSync(dir, 0o700);
    rmSync(dataDir, { recursive: true, force: true });
    rmSync(agentDir, { recursive: true, force: true });
  }
}

// A provider's own key, read through its recorded name in a process that never listed the folder (0300): it is matched
// under a label no owner has, so it isn't used by its owner either, and the refusal says the folder can't be listed
// (never that the key is another owner's). A data folder of its own, so nothing here was read before.
{
  const dataDir = mkdtempSync(join(tmpdir(), "secret-unconfirmed-"));
  const dir = join(dataDir, "secrets");
  try {
    mkdirSync(dir, { mode: 0o700 });
    mkdirSync(join(dataDir, "admin"), { mode: 0o700 });
    writeFileSync(join(dir, "lm-own.secret"), "unconfirmed-unit-value-0005", { mode: 0o600 });
    const user = { kind: "provider", id: "lmstudio" };
    core.recordSecretOwner(dataDir, "lm-own.secret", user);
    chmodSync(dir, 0o300);
    let copy;
    try {
      copy = core.crossOwnerSecretCopy(dataDir, user, "unconfirmed-unit-value-0005");
    } finally {
      chmodSync(dir, 0o700);
    }
    const message = copy && !("error" in copy) ? core.crossOwnerCopyMessage("models.json providers.lmstudio.apiKey", user, copy) : `no copy: ${JSON.stringify(copy)}`;
    const expected = `models.json providers.lmstudio.apiKey isn't used: the stored secrets folder can't be listed, so lm-own.secret can't be confirmed as its own. Fix: make ${dir} listable by the gateway, then restart the gateway`;
    check("unconfirmed own key", message === expected, `the refusal of a provider's own key read with the folder unlistable is: ${message}`);
  } finally {
    chmodSync(dir, 0o700);
    rmSync(dataDir, { recursive: true, force: true });
  }
}

// A host-made file whose name is literally the label ("... (name not confirmed)"), in a folder that CAN be listed:
// another provider's copy of its value is refused as a secret with no owner, never as a folder that can't be listed.
{
  const dataDir = mkdtempSync(join(tmpdir(), "secret-hostlabel-"));
  const dir = join(dataDir, "secrets");
  try {
    mkdirSync(dir, { mode: 0o700 });
    mkdirSync(join(dataDir, "admin"), { mode: 0o700 });
    writeFileSync(join(dir, "host-made (name not confirmed)"), "host-label-unit-value-0006", { mode: 0o600 });
    const user = { kind: "provider", id: "lmstudio" };
    const copy = core.crossOwnerSecretCopy(dataDir, user, "host-label-unit-value-0006");
    const message = copy && !("error" in copy) ? core.crossOwnerCopyMessage("models.json providers.lmstudio.apiKey", user, copy) : `no copy: ${JSON.stringify(copy)}`;
    check("host-made label in a listable folder", message.includes("which has no owner") && !message.includes("can't be listed"), `the refusal of a copy of a host-made file named like the label, in a listable folder, is: ${message}`);
  } finally {
    rmSync(dataDir, { recursive: true, force: true });
  }
}

console.log(`CHECKS_DONE count=${count}`);
process.exit(failed ? 1 : 0);
