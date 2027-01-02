// Static check that install-stack.ps1 handles per-agent sandboxes (#396, S5b2; plan 2.25 part 5) as install-stack.sh
// and docs/operations/SANDBOX.md say, for machines without PowerShell (scripts/test-install-project-rules.ps1 runs the
// ps1's rules where pwsh is): install-stack.ps1 never sets them up. Compared: the names the sh's dc() keeps from the
// calling shell against the ps1's $ComposeEnvPattern; the host's reasons and C8b's text, word for word, in the sh, the
// ps1 and SANDBOX.md; the engine verdict keys and how the ps1 writes them; the ps1's two clear lists against the sh's
// approval keys; C8b's triggers and its place before the stored-project refusal and docker; the flags' refusals and the
// fallback line. Each comparison is one named row.
//   node scripts/check-install-agent-sandboxes-parity.mjs            checks the two installers and the doc
//   node scripts/check-install-agent-sandboxes-parity.mjs --selftest also shows each check failing on a broken copy
// Prints one line per check; exit 1 when one fails. Ends with "Install agent sandboxes parity check passed." only when
// it reached its end.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const SH = readFileSync(join(root, "install-stack.sh"), "utf8");
const PS = readFileSync(join(root, "install-stack.ps1"), "utf8");
const DOC = readFileSync(join(root, "docs", "operations", "SANDBOX.md"), "utf8");

// Plan 2.25 part 5's texts (C8a, C8b), as the plan gives them.
const C8A = "install-stack.ps1 doesn't set up per-agent sandboxes; on macOS and Linux install-stack.sh does";
const C8B = "This folder was set up with per-agent sandboxes by install-stack.sh. Manage it with install-stack.sh, or remove them with install-stack.sh --no-agent-sandboxes.";
// The verdict keys the ps1 writes; it clears the sh's other five.
const WRITTEN = ["MINDSTONE_ENGINE_CLASS", "MINDSTONE_ENGINE_VERDICT", "MINDSTONE_ENGINE_RECORDED_AT"];
const FALLBACK = "Per-agent sandboxes aren't set up, so this install uses the shared sandbox: ";
// The comparisons that read both installers (by the start of their names): each needs a selftest break on each side.
const READS_BOTH = [
  "E: ",
  "A7: ",
  "A2: AGENT_ENGINE_UNTESTED",
  "C5: ",
  "A1: the ps1 writes class unknown",
  "C6: the ps1's -Uninstall",
  "C6: the ps1's -NoProject",
  "A3: ",
  "A2: the ps1's fallback line",
];
const C8B_CHECK ="        if (Test-AgentSandboxesStored $S.EnvFile) { Exit-Install $AgentSandboxesStored }\n";

const order = (text, needles) => {
  let at = -1;
  for (const needle of needles) {
    const next = text.indexOf(needle, at + 1);
    if (next < 0 || next <= at) return false;
    at = next;
  }
  return true;
};
const block = (text, start, end) => {
  const from = text.indexOf(start);
  if (from < 0) return "";
  const to = text.indexOf(end, from + start.length);
  return to < 0 ? "" : text.slice(from, to);
};
const count = (text, needle) => text.split(needle).length - 1;
// Set equality, with no name twice on either side.
const sameSet = (a, b) => a.length > 0 && new Set(a).size === a.length && new Set(b).size === b.length && a.length === b.length && a.every((x) => b.includes(x));
const escape = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

// The names install-stack.sh's dc() unsets, as the ps1's regex writes them: a trailing * is .* (COMPOSE_*, MINDSTONE_ENGINE_*).
function shUnsetNames(sh) {
  const dc = block(sh, "dc() {", "\n}\n");
  const m = /for name in \$\(compgen -e\); do\s*case "\$\{name\}" in\s*([\s\S]*?)\) unset\+=\(-u "\$\{name\}"\) ;;/.exec(dc);
  if (!m) return [];
  return m[1].replace(/\\\n/g, " ").split("|").map((name) => name.trim()).filter(Boolean).map((name) => name.replace(/\*$/, ".*"));
}
function psPatternNames(ps) {
  const m = /^ *\$ComposeEnvPattern = '\^\(([^']*)\)\$'$/m.exec(ps);
  return m ? m[1].split("|") : [];
}
// NAME="value" in the sh; $Name = "value" or 'value' in the ps1 (a single-quoted '' is one ').
const shConst = (sh, name) => new RegExp(`^${escape(name)}="([^"$]*)"$`, "m").exec(sh)?.[1] ?? null;
function psConst(ps, name) {
  // Assigned exactly once: a later reassignment would change what the installer says without this check seeing it.
  if ((ps.match(new RegExp(`^ *\\$${escape(name)} = `, "gm")) ?? []).length !== 1) return null;
  const m = new RegExp(`^ *\\$${escape(name)} = (?:"([^"$\`]*)"|'((?:[^']|'')*)')$`, "m").exec(ps);
  if (!m) return null;
  return m[1] ?? m[2].replaceAll("''", "'");
}
// NAME=(a b c) in the sh; $Name = @('a', 'b') in the ps1.
const shArray = (sh, name) => new RegExp(`^${escape(name)}=\\(([^)]*)\\)$`, "m").exec(sh)?.[1].trim().split(/\s+/) ?? [];
function psArray(ps, name) {
  const m = new RegExp(`^ *\\$${escape(name)} = @\\(([^)]*)\\)$`, "m").exec(ps);
  return m ? [...m[1].matchAll(/'([^']*)'/g)].map((x) => x[1]) : [];
}
// The keys a ps1 block's first "foreach ($key in @(...)) { Clear-EnvValue $S.EnvFile $key }" clears.
function psClearList(text) {
  const m = /foreach \(\$key in @\(([^)]*)\)\) \{ Clear-EnvValue \$S\.EnvFile \$key \}/.exec(text);
  return m ? [...m[1].matchAll(/'([^']*)'/g)].map((x) => x[1]) : [];
}

function checks(sh, ps, doc = DOC) {
  const results = [];
  const add = (name, ok) => results.push({ name, ok: Boolean(ok) });
  const shNames = shUnsetNames(sh);
  const psNames = psPatternNames(ps);
  add("E: the ps1's $ComposeEnvPattern names exactly what the sh's dc() unsets (MINDSTONE_ENGINE_* as MINDSTONE_ENGINE_.*)", shNames.length >= 30 && sameSet(shNames, psNames));
  add("A7: MINDSTONE_UPDATER: the sh's dc() unsets it, and the ps1's pattern keeps it out of docker compose", shNames.includes("MINDSTONE_UPDATER") && psNames.includes("MINDSTONE_UPDATER"));

  const untested = shConst(sh, "AGENT_ENGINE_UNTESTED");
  add("A2: AGENT_ENGINE_UNTESTED word for word: the sh's constant, the ps1's $AgentEngineUntested and SANDBOX.md", untested && untested.length > 20 && psConst(ps, "AgentEngineUntested") === untested && doc.includes(untested));
  add("C8a: the ps1's $AgentPs1NotHere is C8a's line word for word, and SANDBOX.md has it", psConst(ps, "AgentPs1NotHere") === C8A && doc.includes(C8A));
  add("C8b: the ps1's $AgentSandboxesStored is C8b's text word for word, and SANDBOX.md has it", psConst(ps, "AgentSandboxesStored") === C8B && doc.includes(C8B));
  const reason = block(ps, "function Get-AgentSandboxesReason {", "\n    }\n");
  add("A2: the ps1 picks the reason by $OnWindows: the untested text on Windows, C8a's line off it", reason.includes("        if ($OnWindows) { return $AgentEngineUntested }\n        return $AgentPs1NotHere") && block(ps, "function Get-AgentSandboxesRefusal(", "\n    }\n").includes('return "${Flag}: $(Get-AgentSandboxesReason). Nothing was changed."'));

  // The engine verdict (2.24 C5, 2.25 A1).
  const shKeys = shArray(sh, "ENGINE_VERDICT_KEYS");
  add("C5: the ps1's $EngineVerdictKeys are the sh's eight ENGINE_VERDICT_KEYS", shKeys.length === 8 && sameSet(shKeys, psArray(ps, "EngineVerdictKeys")));
  const writer = block(ps, "function Write-EngineVerdict(", "\n    }\n");
  const five = shKeys.filter((key) => !WRITTEN.includes(key));
  add(
    "A1: the ps1 writes class unknown, refused:<the host's reason> and the time in the sh's format, and clears the sh's other five keys",
    five.length === 5 && WRITTEN.every((key) => shKeys.includes(key)) &&
      writer.includes(`foreach ($key in @(${five.map((key) => `'${key}'`).join(", ")})) { Clear-EnvValue $EnvFile $key }`) &&
      writer.includes("Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_CLASS' 'unknown'") &&
      writer.includes("Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_VERDICT' (ConvertTo-EnvSafe \"refused:$(Get-AgentSandboxesReason)\")") &&
      writer.includes("Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_RECORDED_AT' ([DateTime]::UtcNow.ToString(\"yyyy-MM-dd'T'HH:mm:ss'Z'\", [Globalization.CultureInfo]::InvariantCulture))") &&
      sh.includes('env_safe "refused:${AGENT_ENGINE_REASON}" | env_set "${ENV_FILE}" MINDSTONE_ENGINE_VERDICT') &&
      sh.includes('env_set "${ENV_FILE}" MINDSTONE_ENGINE_RECORDED_AT <<<"$(date -u +%Y-%m-%dT%H:%M:%SZ)"') &&
      sh.includes(`env_safe() { printf '%s' "$1" | tr -d '\\r\\n' | tr -c "A-Za-z0-9 ._:,;()/+=@'-" '_' | cut -c1-200; }`) &&
      block(ps, "function ConvertTo-EnvSafe(", "\n    }\n").includes("-creplace '[^A-Za-z0-9 ._:,;()/+=@''-]', '_'"),
  );
  add(
    "A1: the ps1 writes the verdict on every run that writes .env, once, after its other keys and before the files",
    count(ps, "Write-EngineVerdict $S.EnvFile") === 1 && ps.includes("\n        Write-EngineVerdict $S.EnvFile\n") &&
      order(ps, ["Write-EnvValue $S.EnvFile 'MINDSTONE_INSTALLER' 'ps1'", "Write-EnvValue $S.EnvFile 'UID' $uid", "\n        Write-EngineVerdict $S.EnvFile\n", "Write-InstallLog \"Getting the stack's files...\""]),
  );

  // The clear lists (C6, B2): every key of the project folder's approval (the sh's AGENT_APPROVAL_KEYS) that the ps1's
  // shared mode can hold.
  const approval = shArray(sh, "AGENT_APPROVAL_KEYS");
  const psUninstall = block(ps, "        if ($uninstallMode) {\n", "            return\n");
  const uninstallList = psClearList(psUninstall);
  add("C6: the ps1's -Uninstall clears the sh's approval keys (MINDSTONE_PROJECT_AGENT too) and all eight verdict keys", approval.length === 6 && approval.includes("MINDSTONE_PROJECT_AGENT") && approval.every((key) => uninstallList.includes(key)) && psUninstall.includes("            foreach ($key in $EngineVerdictKeys) { Clear-EnvValue $S.EnvFile $key }\n"));
  const noProject = block(ps, "        if ($S.ProjectDir) {\n            Write-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR'", "Write-EngineVerdict $S.EnvFile");
  add("C6: the ps1's -NoProject clear list clears the sh's approval keys (MINDSTONE_PROJECT_AGENT too)", approval.length === 6 && approval.every((key) => psClearList(noProject).includes(key)));

  // C8b (A3, A6): its triggers are what the sh writes, and it comes first.
  const stored = block(ps, "function Test-AgentSandboxesStored(", "\n    }\n");
  add(
    "A3: C8b's triggers are the keys the sh writes: MINDSTONE_AGENT_SANDBOXES=1 and MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent, not the install id",
    sh.includes('env_set "${ENV_FILE}" MINDSTONE_AGENT_SANDBOXES <<<"1"') && shConst(sh, "AGENT_SANDBOXES_FRESH_KEY") === "MINDSTONE_AGENT_SANDBOXES_FRESH" && sh.includes("    agent_fresh_record=per-agent\n") &&
      stored.includes("((Get-EnvValue $EnvFile 'MINDSTONE_AGENT_SANDBOXES') -ceq '1')") && stored.includes("((Get-EnvValue $EnvFile 'MINDSTONE_AGENT_SANDBOXES_FRESH') -ceq 'per-agent')") && !stored.includes("MINDSTONE_INSTALL_ID"),
  );
  const envAt = ps.indexOf("$S.EnvFile = [IO.Path]::Combine($S.InstallDir, '.env')");
  const c8bAt = ps.indexOf(C8B_CHECK);
  const storedAt = ps.indexOf("Exit-Install \"$ProjectNotYet MINDSTONE_PROJECT_DIR is set in");
  // The main body's first use of docker of either kind: looking it up, or running it through Invoke-Native (the helper
  // functions above the main body run docker too, so the search starts at the body's first statement).
  const bodyAt = ps.indexOf("        if ($Help) {");
  // No docker use found in the main body fails the row (-1), as the old needle did: Math.min() of nothing is Infinity.
  const dockerHits = bodyAt < 0 ? [] : ["Get-Command docker", "Invoke-Native -FilePath $S.Docker"].map((n) => ps.indexOf(n, bodyAt)).filter((i) => i >= 0);
  const dockerAt = dockerHits.length ? Math.min(...dockerHits) : -1;
  add("A6: C8b's check comes once .env can be read, before the stored-project refusal and before docker is first looked up", count(ps, C8B_CHECK) === 1 && envAt >= 0 && envAt < c8bAt && c8bAt < storedAt && c8bAt < dockerAt);

  // The flags (A4, A5).
  const combo = "        if (($Uninstall -or (Test-TruthyEnv 'MINDSTONE_UNINSTALL')) -and ($AgentSandboxes -or $NoAgentSandboxes -or $PSBoundParameters.ContainsKey('ProjectAgent'))) {";
  add(
    "A4: the ps1 declares -AgentSandboxes, -NoAgentSandboxes and -ProjectAgent, with help, and refuses them before docker is first looked up",
    ps.includes("        [switch]$AgentSandboxes,\n        [switch]$NoAgentSandboxes,\n        [string]$ProjectAgent,\n") &&
      ["\n  -AgentSandboxes ", "\n  -NoAgentSandboxes ", "\n  -ProjectAgent ID "].every((line) => block(ps, "function Show-Usage {", "\"@").includes(line)) &&
      order(ps, [combo, "        if ($AgentSandboxes) { Exit-Install (Get-AgentSandboxesRefusal '-AgentSandboxes') }", "        if ($PSBoundParameters.ContainsKey('ProjectAgent')) { Exit-Install (Get-AgentSandboxesRefusal '-ProjectAgent') }", C8B_CHECK, "        if ($NoAgentSandboxes) { Write-InstallLog '-NoAgentSandboxes:", "Get-Command docker"]) &&
      ps.indexOf(combo) > ps.indexOf("        if ($Help) {") && !/\$env:MINDSTONE_(NO_)?(AGENT_SANDBOXES|PROJECT_AGENT)|Test-TruthyEnv '?MINDSTONE_(NO_)?(AGENT_SANDBOXES|PROJECT_AGENT)|GetEnvironmentVariable\(['"]MINDSTONE_(NO_)?(AGENT_SANDBOXES|PROJECT_AGENT)/.test(ps),
  );
  // The fallback line (A2): the sh's sentence, on a fresh install only, before .env is written.
  const fallback = block(ps, "function Show-AgentSandboxesFallback(", "\n    }\n");
  add(
    "A2: the ps1's fallback line is the sh's sentence, shown from Get-GatewayConfigState's answer (absent only) before .env is written",
    sh.includes(`warn "${FALLBACK}\${agent_note}."`) && fallback.includes(`if ($ConfigState -ceq 'absent') { Write-InstallWarning "${FALLBACK}$(Get-AgentSandboxesReason)." }`) &&
      count(ps, "Show-AgentSandboxesFallback (Get-GatewayConfigState)") === 1 && order(ps, ["Show-AgentSandboxesFallback (Get-GatewayConfigState)", "\n        Initialize-InstallDir\n"]),
  );
  return results;
}

let failed = 0;
for (const { name, ok } of checks(SH, PS)) {
  console.log(`${ok ? "ok" : "FAIL"} ${name}`);
  if (!ok) failed += 1;
}

if (process.argv.includes("--selftest")) {
  // Each broken copy must fail the check named for it (by its start), or the check can't fail. At least one break on
  // each side (the sh, the ps1) for the comparisons that read both.
  const UNTESTED = "per-agent sandboxes haven't been tested on this engine yet";
  const breaks = [
    ["sh", "dc() stops unsetting MINDSTONE_SANDBOX_RUNTIME", (s) => s.replace("MINDSTONE_SANDBOX_MAX_RUNNING | MINDSTONE_SANDBOX_RUNTIME |", "MINDSTONE_SANDBOX_MAX_RUNNING |"), "E: the ps1's $ComposeEnvPattern"],
    ["ps", "a dc() name missing from the pattern", (s) => s.replace("|MINDSTONE_SANDBOX_CPUS|", "|"), "E: the ps1's $ComposeEnvPattern"],
    ["ps", "a name in the pattern that dc() doesn't unset", (s) => s.replace("|MINDSTONE_ENGINE_.*)$'", () => "|MINDSTONE_ENGINE_.*|MINDSTONE_EXTRA)$'"), "E: the ps1's $ComposeEnvPattern"],
    ["sh", "dc() stops unsetting MINDSTONE_UPDATER", (s) => s.replace("CONSOLE_REF_NAME | MINDSTONE_UPDATER |", "CONSOLE_REF_NAME |"), "A7: MINDSTONE_UPDATER"],
    ["ps", "MINDSTONE_UPDATER missing from the pattern", (s) => s.replace("|MINDSTONE_LOCAL_SOURCE|MINDSTONE_UPDATER|", "|MINDSTONE_LOCAL_SOURCE|"), "A7: MINDSTONE_UPDATER"],
    ["sh", "AGENT_ENGINE_UNTESTED reworded in the sh", (s) => s.replace(`AGENT_ENGINE_UNTESTED="${UNTESTED}"`, 'AGENT_ENGINE_UNTESTED="per-agent sandboxes are untested on this engine"'), "A2: AGENT_ENGINE_UNTESTED word for word"],
    ["ps", "the untested text reworded in the ps1", (s) => s.replace(`$AgentEngineUntested = "${UNTESTED}"`, '$AgentEngineUntested = "per-agent sandboxes are untested on this engine"'), "A2: AGENT_ENGINE_UNTESTED word for word"],
    ["doc", "SANDBOX.md without the untested text", (s) => s.replaceAll(UNTESTED, "per-agent sandboxes are untested"), "A2: AGENT_ENGINE_UNTESTED word for word"],
    ["ps", "C8a's line reworded in the ps1", (s) => s.replace(`$AgentPs1NotHere = "${C8A}"`, '$AgentPs1NotHere = "install-stack.ps1 doesn\'t set up per-agent sandboxes"'), "C8a: the ps1's $AgentPs1NotHere"],
    ["doc", "SANDBOX.md without C8a's line", (s) => s.replaceAll(C8A, "install-stack.ps1 doesn't set them up"), "C8a: the ps1's $AgentPs1NotHere"],
    ["ps", "C8b's text reworded in the ps1", (s) => s.replace(`$AgentSandboxesStored = '${C8B}'`, "$AgentSandboxesStored = 'This folder was set up by install-stack.sh.'"), "C8b: the ps1's $AgentSandboxesStored"],
    ["doc", "SANDBOX.md without C8b's text", (s) => s.replaceAll(C8B, "This folder is install-stack.sh's."), "C8b: the ps1's $AgentSandboxesStored"],
    ["ps", "the reason not chosen by host", (s) => s.replace("        if ($OnWindows) { return $AgentEngineUntested }\n", "        if ($false) { return $AgentEngineUntested }\n"), "A2: the ps1 picks the reason by $OnWindows"],
    ["ps", "the refusal without Nothing was changed", (s) => s.replace('return "${Flag}: $(Get-AgentSandboxesReason). Nothing was changed."', 'return "${Flag}: $(Get-AgentSandboxesReason)."'), "A2: the ps1 picks the reason by $OnWindows"],
    ["sh", "a verdict key added in the sh", (s) => s.replace("ENGINE_VERDICT_KEYS=(MINDSTONE_ENGINE_CLASS ", "ENGINE_VERDICT_KEYS=(MINDSTONE_ENGINE_EXTRA MINDSTONE_ENGINE_CLASS "), "C5: the ps1's $EngineVerdictKeys"],
    ["ps", "a verdict key dropped from the ps1's list", (s) => s.replace("'MINDSTONE_ENGINE_LSM', 'MINDSTONE_ENGINE_RECORDED_AT')", "'MINDSTONE_ENGINE_RECORDED_AT')"), "C5: the ps1's $EngineVerdictKeys"],
    ["ps", "the writer keeps the LSM key", (s) => s.replace("'MINDSTONE_ENGINE_SECCOMP', 'MINDSTONE_ENGINE_LSM')) { Clear-EnvValue $EnvFile $key }", "'MINDSTONE_ENGINE_SECCOMP')) { Clear-EnvValue $EnvFile $key }"), "A1: the ps1 writes class unknown"],
    ["ps", "the class inferred", (s) => s.replace("Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_CLASS' 'unknown'", "Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_CLASS' 'windows'"), "A1: the ps1 writes class unknown"],
    ["sh", "the sh's time format changed", (s) => s.replace("MINDSTONE_ENGINE_RECORDED_AT <<<\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"", "MINDSTONE_ENGINE_RECORDED_AT <<<\"$(date -u +%s)\""), "A1: the ps1 writes class unknown"],
    ["sh", "the sh's env_safe changed", (s) => s.replace("tr -c \"A-Za-z0-9 ._:,;()/+=@'-\" '_'", "tr -c \"A-Za-z0-9 ._:,;()/+=@-\" '_'"), "A1: the ps1 writes class unknown"],
    ["ps", "the verdict written only sometimes", (s) => s.replace("\n        Write-EngineVerdict $S.EnvFile\n", "\n        if ($false) { Write-EngineVerdict $S.EnvFile }\n"), "A1: the ps1 writes the verdict on every run"],
    ["ps", "the verdict call removed", (s) => s.replace("\n        Write-EngineVerdict $S.EnvFile\n", "\n"), "A1: the ps1 writes the verdict on every run"],
    ["ps", "-Uninstall keeps MINDSTONE_PROJECT_AGENT", (s) => s.replace("'MINDSTONE_PROJECT_ID', 'MINDSTONE_PROJECT_AGENT')) { Clear-EnvValue $S.EnvFile $key }\n            # The engine verdict", "'MINDSTONE_PROJECT_ID')) { Clear-EnvValue $S.EnvFile $key }\n            # The engine verdict"), "C6: the ps1's -Uninstall"],
    ["ps", "-Uninstall keeps the verdict keys", (s) => s.replace("            foreach ($key in $EngineVerdictKeys) { Clear-EnvValue $S.EnvFile $key }\n", ""), "C6: the ps1's -Uninstall"],
    ["sh", "the sh's approval keys without MINDSTONE_PROJECT_AGENT", (s) => s.replace("MINDSTONE_SANDBOX_GID MINDSTONE_PROJECT_AGENT)", "MINDSTONE_SANDBOX_GID)"), "C6: the ps1's -Uninstall"],
    ["sh", "an approval key added in the sh", (s) => s.replace("AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_DIR ", "AGENT_APPROVAL_KEYS=(MINDSTONE_PROJECT_EXTRA MINDSTONE_PROJECT_DIR "), "C6: the ps1's -NoProject"],
    ["ps", "-NoProject keeps MINDSTONE_PROJECT_AGENT", (s) => s.replace("'MINDSTONE_PROJECT_ID', 'MINDSTONE_PROJECT_AGENT')) { Clear-EnvValue $S.EnvFile $key }\n        }", "'MINDSTONE_PROJECT_ID')) { Clear-EnvValue $S.EnvFile $key }\n        }"), "C6: the ps1's -NoProject"],
    ["sh", "the sh's fresh record renamed", (s) => s.replace('AGENT_SANDBOXES_FRESH_KEY="MINDSTONE_AGENT_SANDBOXES_FRESH"', 'AGENT_SANDBOXES_FRESH_KEY="MINDSTONE_AGENT_FRESH"'), "A3: C8b's triggers"],
    ["ps", "C8b reads the install id", (s) => s.replace("-ceq '1') -or (", "-ceq '1') -or (Get-EnvValue $EnvFile 'MINDSTONE_INSTALL_ID') -or ("), "A3: C8b's triggers"],
    ["ps", "C8b after the stored-project refusal", (s) => s.replace(C8B_CHECK, "").replace("run with -NoProject to remove it.\"\n        }\n", `run with -NoProject to remove it."\n        }\n${C8B_CHECK}`), "A6: C8b's check comes once .env can be read"],
    ["ps", "C8b after docker", (s) => s.replace(C8B_CHECK, "").replace("        if ($WithUpdater) {\n", `${C8B_CHECK}        if ($WithUpdater) {\n`), "A6: C8b's check comes once .env can be read"],
    ["ps", "-AgentSandboxes refused after docker", (s) => s.replace("        if ($AgentSandboxes) { Exit-Install (Get-AgentSandboxesRefusal '-AgentSandboxes') }\n", "").replace("        if ($WithUpdater) {\n", "        if ($AgentSandboxes) { Exit-Install (Get-AgentSandboxesRefusal '-AgentSandboxes') }\n        if ($WithUpdater) {\n"), "A4: the ps1 declares"],
    ["ps", "no docker use found in the main body", (s) => s.replaceAll("Get-Command docker", "Get-Command -Name docker").replaceAll("Invoke-Native -FilePath $S.Docker", "Invoke-Native -FilePath ($S.Docker)"), "A6: C8b's check comes once .env can be read"],
    ["ps", "docker run before C8b", (s) => s.replace(C8B_CHECK, `        $null = Invoke-Native -FilePath $S.Docker -ArgumentList @('info') -Capture\n${C8B_CHECK}`), "A6: C8b's check comes once .env can be read"],
    ["ps", "an environment form through Test-TruthyEnv", (s) => s.replace(C8B_CHECK, `${C8B_CHECK}        if (Test-TruthyEnv 'MINDSTONE_NO_AGENT_SANDBOXES') { $NoAgentSandboxes = $true }\n`), "A4: the ps1 declares"],
    ["ps", "C8b's text reassigned later", (s) => s.replace(C8B_CHECK, `        $AgentSandboxesStored = 'This folder is install-stack.sh''s.'\n${C8B_CHECK}`), "C8b: the ps1's $AgentSandboxesStored"],
    ["ps", "-NoAgentSandboxes not declared", (s) => s.replace("        [switch]$NoAgentSandboxes,\n", ""), "A4: the ps1 declares"],
    ["ps", "-Uninstall with the flags not refused", (s) => s.replace("        if (($Uninstall -or (Test-TruthyEnv 'MINDSTONE_UNINSTALL')) -and (", "        if (($Uninstall) -and ("), "A4: the ps1 declares"],
    ["sh", "the sh's fallback sentence reworded", (s) => s.replace(`warn "${FALLBACK}\${agent_note}."`, 'warn "Per-agent sandboxes aren\'t set up; this install uses the shared sandbox: ${agent_note}."'), "A2: the ps1's fallback line"],
    ["ps", "the fallback never shown", (s) => s.replace("        Show-AgentSandboxesFallback (Get-GatewayConfigState)\n", ""), "A2: the ps1's fallback line"],
    ["ps", "the fallback on any state", (s) => s.replace("if ($ConfigState -ceq 'absent') {", "if ($true) {"), "A2: the ps1's fallback line"],
  ];
  for (const [which, what, transform, expected] of breaks) {
    const sh = which === "sh" ? transform(SH) : SH;
    const ps = which === "ps" ? transform(PS) : PS;
    const doc = which === "doc" ? transform(DOC) : DOC;
    if (sh === SH && ps === PS && doc === DOC) {
      console.log(`FAIL selftest: "${what}" changed nothing (its text isn't in the ${which})`);
      failed += 1;
      continue;
    }
    const broken = checks(sh, ps, doc).filter((result) => !result.ok).map((result) => result.name);
    const named = broken.some((name) => name.startsWith(expected));
    console.log(`${named ? "ok" : "FAIL"} selftest: ${what} fails "${named ? broken.find((name) => name.startsWith(expected)) : expected}"`);
    if (!named) failed += 1;
  }
  // Every comparison has a break that fails it, and the comparisons that read both installers have one on each side.
  const names = checks(SH, PS).map((result) => result.name);
  const unbroken = names.filter((name) => !breaks.some(([, , , expected]) => name.startsWith(expected)));
  console.log(`${unbroken.length === 0 ? "ok" : "FAIL"} selftest: every comparison has a break of its own${unbroken.length ? `; none for: ${unbroken.join("; ")}` : ""}`);
  if (unbroken.length) failed += 1;
  const sides = ["sh", "ps"].every((side) => breaks.some(([which]) => which === side));
  console.log(`${sides ? "ok" : "FAIL"} selftest: at least one break on each installer`);
  if (!sides) failed += 1;
  // Each comparison that reads both installers has a break of its own on each side (round 1's finding: one sh break
  // somewhere in the list isn't enough). Each entry here must name exactly one comparison, so the list can't go stale.
  // sidesProblems LIST: for each entry, why it fails the rule ("" when it holds).
  const sidesProblems = (list) => list.map((row) => {
    const matched = names.filter((name) => name.startsWith(row));
    if (matched.length !== 1) return `it names ${matched.length} comparisons`;
    const missing = ["sh", "ps"].filter((side) => !breaks.some(([which, , , expected]) => which === side && matched[0].startsWith(expected)));
    return missing.length ? `none on: ${missing.join(", ")}` : "";
  });
  READS_BOTH.forEach((row, i) => {
    const why = sidesProblems(READS_BOTH)[i];
    console.log(`${why ? "FAIL" : "ok"} selftest: "${row}" has a break of its own on the sh and on the ps1${why ? ` (${why})` : ""}`);
    if (why) failed += 1;
  });
  // The rule itself can fail: a planted entry for a comparison that reads only the ps1, and one that names nothing.
  for (const [what, planted] of [["an entry for a ps1-only comparison", "A6: "], ["an entry that names nothing", "Z9: no such comparison"]]) {
    const caught = sidesProblems([...READS_BOTH, planted]).at(-1) !== "";
    console.log(`${caught ? "ok" : "FAIL"} selftest: the each-side rule fails ${what} ("${planted}")`);
    if (!caught) failed += 1;
  }
}

// Drain stdout before the exit code is read (a piped stdout can drop rows still queued when process.exit() runs).
process.exitCode = failed > 0 ? 1 : 0;
if (failed > 0) console.log(`${failed} parity check(s) failed.`);
else console.log("Install agent sandboxes parity check passed.");
