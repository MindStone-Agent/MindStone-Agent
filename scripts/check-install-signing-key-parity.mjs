// Static check that install-stack.ps1 sets up signed identity (#394) as install-stack.sh does, for machines without
// PowerShell to run it: the two node scripts byte for byte, the marker path, the key helper, the secrets count and its
// pattern, build then derive then up (no up --build), the guard before the install folder is made, and the messages.
//   node scripts/check-install-signing-key-parity.mjs            checks the two installers
//   node scripts/check-install-signing-key-parity.mjs --selftest also shows each check failing on a broken ps1
// Prints one line per check; exit 1 when one fails. Ends with "parity check passed." only when it reached its end.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const sh = readFileSync(join(root, "install-stack.sh"), "utf8");
const ps1 = readFileSync(join(root, "install-stack.ps1"), "utf8");

const shScript = (text, name) => new RegExp(`read -r -d '' ${name} <<'JS' \\|\\| true\\n([\\s\\S]*?)\\nJS\\n`).exec(text)?.[1];
const psScript = (text, name) => new RegExp(`\\$${name} = @'\\n([\\s\\S]*?)\\n'@\\n`).exec(text)?.[1];
const shCount = (text) => /secret_count="\$\(grep -cE '([^']+)'/.exec(text)?.[1];
const psCount = (text) => /\$secretCount = @\(\(Read-EnvLine \$consoleEnv\) \| Where-Object \{ \$_ -cmatch '([^']+)' \}\)\.Count/.exec(text)?.[1];
const order = (text, needles) => {
  let at = -1;
  for (const needle of needles) {
    const next = text.indexOf(needle, at + 1);
    if (next < 0 || next <= at) return false;
    at = next;
  }
  return true;
};
// The lockout refusal, word for word, each naming its own way to choose the Console's version.
const LOCKOUT_SH = "Users' agents are on, but this Console can't sign requests: update the Console (CONSOLE_REF) or turn multiUser.enabled off, then re-run.";
const LOCKOUT_PS = "Users' agents are on, but this Console can't sign requests: update the Console (-ConsoleRef) or turn multiUser.enabled off, then re-run.";
const OLLAMA_STOP_PS = "@('--profile', 'ollama', 'rm', '--stop', '--force', 'ollama')";
const MESSAGES = [
  "Users' agents are on in this install (multiUser.enabled), and MindStone-Agent at ",
  "doesn't verify the Console's signed identity (it has no ",
  "Turn Users' agents off first (multiUser.enabled false in the gateway's config.json), or install a version that has signed identity. Nothing was changed.",
  "and whether Users' agents are on in this install couldn't be read. If they are, that version would let anyone with the gateway token act as any User.",
  "couldn't be reached to check MindStone-Agent at ",
  "should have 8 secrets set; it has ",
  "A MINDSTONE_IDENTITY_SIGNING_KEY that isn't ed25519-priv:<base64 of 32 bytes> doesn't count: delete its line, and this run makes a new one.",
  "The Console in this stack is older than signed identity; enforcement stays off until it is updated.",
  "couldn't be read, and this Console can't sign requests: if they are, every Console request that names a user would be refused.",
  "The Console in this stack signs identity, but its key in ",
  "couldn't be read (MINDSTONE_IDENTITY_SIGNING_KEY must be ed25519-priv:<base64 of 32 bytes>). The stack wasn't restarted; delete that line and run this again for a new key.",
  "doesn't verify it, so no Console key is set up.",
  "Signed identity: the gateway verifies the Console's key (key id ",
];

function checks(ps) {
  const results = [];
  const add = (name, ok) => results.push({ name, ok: Boolean(ok) });
  for (const [shName, psName] of [["DERIVE_CONSOLE_KEY_JS", "DeriveConsoleKeyJs"], ["USERS_AGENTS_JS", "UsersAgentsJs"]]) {
    const a = shScript(sh, shName);
    const b = psScript(ps, psName);
    add(`${psName} is ${shName}, byte for byte`, a && b && a === b);
  }
  add("the gateway marker path is the same", sh.includes('GATEWAY_IDENTITY_MARKER="deploy/markers/signed-identity-v1"') && ps.includes("$GatewayIdentityMarker = 'deploy/markers/signed-identity-v1'"));
  add("the Console signer's marker is the contract's path", (psScript(ps, "DeriveConsoleKeyJs") ?? "").includes('"/app/packages/api/markers/signed-identity-signer-v1"'));
  add("the secrets count's pattern is the same, and counts 8", shCount(sh) && shCount(sh) === psCount(ps) && sh.includes('[[ "${secret_count}" == "8" ]]') && ps.includes("if ($secretCount -ne 8)"));
  add("the key helper runs, writing only a whole key", ps.includes("Add-SigningKeyIfEmpty $consoleEnv") && ps.includes("if ($seed -cmatch '\\A[A-Za-z0-9+/]{43}=\\z') { Write-EnvValue $Path 'MINDSTONE_IDENTITY_SIGNING_KEY' \"ed25519-priv:$seed\" }") && order(ps, ["function Add-SigningKeyIfEmpty", "Add-SigningKeyIfEmpty $consoleEnv", "$secretCount = "]));
  add("build, then the derive in the Console image, then up, with no up --build", order(ps, ["Invoke-Compose -ArgumentList @('build')", "@('run', '--rm', '--no-deps', '-T', '--entrypoint', 'node', 'console', '-')", "Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey", "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]) && !ps.includes("'up', '-d', '--build'"));
  add("the derive runs only for a gateway that verifies", ps.includes("if ($gatewayVerifies -eq 'yes') {\n            $derived = Invoke-Compose"));
  add("the guard runs before the install folder is made, and refuses on and unknown", order(ps, ["$gatewayVerifies = Test-GatewayVerifiesIdentity $identityFiles", "$usersAgents = Get-UsersAgentsState", "if ($usersAgents -eq 'on') {", "} elseif ($usersAgents -ne 'off') {", "Initialize-InstallDir\n"]));
  add("the guard reads a --source checkout too", ps.includes("if ($msaCheckout) { $identityFiles = $msaCheckout }"));
  add("the flag is read without network, from the volume read-only", ps.includes("@('run', '--rm', '-i', '--network', 'none', '--entrypoint', 'node', '-v', \"${volume}:/v:ro\", $image, '-')"));
  add("a 404 is 'no', and anything else unreachable", ps.includes("if ($status -eq 404) { return 'no' }") && ps.includes("return $null\n    }"));
  add("the lockout refusal says the ruling's words, naming CONSOLE_REF and -ConsoleRef", sh.includes(`fail "${LOCKOUT_SH}"`) && ps.includes(`Exit-Install "${LOCKOUT_PS}"`));
  add("the lockout refusal refuses Users' agents on and unknown, with no way around it", ps.includes(`if ($S.UsersAgents -eq 'on') {\n                Exit-Install "${LOCKOUT_PS}"`) && ps.includes("} elseif ($S.UsersAgents -ne 'off') {\n                Exit-Install \"Whether Users' agents are on") && !/\[switch\]\$Force\b/i.test(ps) && !/^ +--force\)/m.test(sh));
  add("the Console signer's marker path is the same as install-stack.sh's", sh.includes('CONSOLE_SIGNER_MARKER="packages/api/markers/signed-identity-signer-v1"') && ps.includes("$ConsoleSignerMarker = 'packages/api/markers/signed-identity-signer-v1'"));
  add("the lockout check for a checkout or GitHub files runs before the install folder is made", order(ps, ["if ($consoleCheckout) {\n            $consoleSigns = Test-ConsoleSignsIdentity $consoleCheckout", "if ($consoleSigns -eq 'no') { Stop-ConsoleLockout }", "Initialize-InstallDir\n"]));
  add("the lockout check for a clone runs right after the clone, before .env names it", order(ps, ["$consoleCommit = Sync-ConsoleClone $consoleRefName", "if ((Test-ConsoleSignsIdentity $cloneDir) -eq 'no') { Stop-ConsoleLockout }", "Write-EnvValue $S.EnvFile 'CONSOLE_BUILD_CONTEXT' $cloneContext"]));
  add("the image's lockout check runs after the build, and nothing stops or starts before it", order(ps, ["Invoke-Compose -ArgumentList @('build')", "Stop-ConsoleLockout\n                $identityNote", OLLAMA_STOP_PS, "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]) && ps.split(OLLAMA_STOP_PS).length === 2);
  add("the summary prints the older-Console note", ps.includes('if ($identityNote) { Write-Host "  $identityNote" }'));
  for (const message of MESSAGES) add(`both say: ${message.slice(0, 70)}`, sh.includes(message) && ps.includes(message));
  return results;
}

let failed = 0;
for (const { name, ok } of checks(ps1)) {
  console.log(`${ok ? "ok" : "FAIL"} ${name}`);
  if (!ok) failed += 1;
}
if (process.argv.includes("--selftest")) {
  // Each break must fail at least the check named for it.
  const breaks = [
    ["the derive script differs", (s) => s.replace('console.log("NO_SIGNER");', 'console.log("NO_SIGNER ");'), "DeriveConsoleKeyJs is"],
    ["the flag script differs", (s) => s.replace('=== true ? "on" : "off"', '? "on" : "off"'), "UsersAgentsJs is"],
    ["the count left at 7", (s) => s.replace("if ($secretCount -ne 8)", "if ($secretCount -ne 7)"), "the secrets count"],
    ["up --build kept", (s) => s.replace("@('up', '-d', '--remove-orphans')", "@('up', '-d', '--build', '--remove-orphans')"), "build, then the derive"],
    ["the helper not called", (s) => s.replace("        Add-SigningKeyIfEmpty $consoleEnv\n", "\n"), "the key helper runs"],
    ["the guard after the folder", (s) => s.replace("        Initialize-InstallDir\n", "").replace("        if ($consoleClone) { $null = Get-PinnedRef", "        Initialize-InstallDir\n        if ($consoleClone) { $null = Get-PinnedRef"), "the guard runs before"],
    ["unknown taken as off", (s) => s.replace("} elseif ($usersAgents -ne 'off') {", "} elseif ($false) {"), "the guard runs before"],
    ["the lockout refusal removed", (s) => s.replace(`if ($S.UsersAgents -eq 'on') {\n                Exit-Install "${LOCKOUT_PS}"`, `if ($false) {\n                Exit-Install "${LOCKOUT_PS}"`), "the lockout refusal refuses"],
    ["the lockout message names CONSOLE_REF", (s) => s.replace(LOCKOUT_PS, LOCKOUT_SH), "the lockout refusal says"],
    ["the early lockout check removed", (s) => s.replace("        if ($consoleSigns -eq 'no') { Stop-ConsoleLockout }\n", ""), "the lockout check for a checkout"],
    ["the clone's lockout check removed", (s) => s.replace("            if ((Test-ConsoleSignsIdentity $cloneDir) -eq 'no') { Stop-ConsoleLockout }\n", ""), "the lockout check for a clone"],
    ["the Ollama stop back before the build", (s) => s.replace("        $code = Invoke-Compose -ArgumentList @('build')", `        [void](Invoke-Compose -Capture -ArgumentList ${OLLAMA_STOP_PS})\n        $code = Invoke-Compose -ArgumentList @('build')`), "the image's lockout check runs after the build"],
    ["a message reworded", (s) => s.replace("enforcement stays off until it is updated.", "enforcement is off."), "both say: The Console in this stack is older than signed identity; enforcement"],
  ];
  for (const [name, change, expect] of breaks) {
    const broken = change(ps1);
    if (broken === ps1) {
      console.log(`FAIL selftest: "${name}" changed nothing`);
      failed += 1;
      continue;
    }
    const hit = checks(broken).filter((entry) => !entry.ok).map((entry) => entry.name);
    const ok = hit.some((entry) => entry.startsWith(expect));
    console.log(`${ok ? "ok" : "FAIL"} selftest: ${name} fails "${expect}"${ok ? "" : ` (failed: ${hit.join("; ") || "nothing"})`}`);
    if (!ok) failed += 1;
  }
}
if (failed) {
  console.log(`${failed} parity check(s) failed.`);
  process.exit(1);
}
console.log("Install signing key parity check passed.");
