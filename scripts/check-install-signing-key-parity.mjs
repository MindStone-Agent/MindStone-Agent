// Static check that install-stack.ps1 sets up signed identity (#394) as install-stack.sh does, for machines without
// PowerShell to run it: the two node scripts byte for byte, the marker path, the key helper, the secrets count and its
// pattern, build then derive then up (no up --build), the guard before the install folder is made, and the messages.
// Also the Users' agents option (#555): -UsersAgents runs scripts/stack-users-agents.mjs as --users-agents does (check,
// then apply, both given the key just set up, before gateway.env is written and anything starts; nothing applied when
// the check answers unchanged), with the same existing-install refusal before the install folder is made (a rerun with
// the value already set goes ahead), the same refusal when the verifier check couldn't run, and the same sentence and
// note on what the volume holds after an apply that didn't finish.
//   node scripts/check-install-signing-key-parity.mjs            checks the two installers
//   node scripts/check-install-signing-key-parity.mjs --selftest also shows each check failing on a broken ps1
// Prints one line per check; exit 1 when one fails. Ends with "parity check passed." only when it reached its end.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const sh = readFileSync(join(root, "install-stack.sh"), "utf8");
const ps1 = readFileSync(join(root, "install-stack.ps1"), "utf8");
const step = readFileSync(join(root, "scripts/stack-users-agents.mjs"), "utf8");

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
  "predates signed identity (it has no ",
  "which Users' agents need: install a version that has it, or turn multiUser.enabled off first. Nothing was changed.",
  "The MindStone-Agent image just built predates signed identity, which Users' agents need: build a version that has it (check MINDSTONE_BUILD_CONTEXT in .env and compose.override.yml), or turn multiUser.enabled off first.",
  "The MindStone-Agent image just built couldn't be checked for signed identity (docker compose run gateway failed; see above), which Users' agents need. Run this again, or turn multiUser.enabled off first.",
  "Signed identity: the MindStone-Agent image just built couldn't be checked for it, so no Console key is set up.",
  "Whether Users' agents are on couldn't be read from the gateway's config.json (data/config.json in the ",
  "_gateway-runtime volume): ",
  ", which Users' agents need. Fix config.json (the gateway's mindstone doctor names the problem; if its image is gone, start the stack once), or ",
  "unknown: there is no gateway image to read it with",
  "unknown: the gateway image couldn't read the volume",
  "Nothing was stopped or started: the stack's images, .env, compose.yml and librechat.yaml are as they were before this run.",
  ": tag it back before the next docker compose up.",
  " couldn't be taken off (it wasn't there before this run): remove it before the next docker compose up.",
  "docker compose config --images doesn't list ",
  "The stack's images couldn't be read (docker image inspect ",
  " failed with an error other than No such image): is the Docker daemon answering? Nothing was built; run this again once it is.",
  " service: if this run stops before the stack starts, the ",
  " image may not be put back.",
  "couldn't be reached to check MindStone-Agent at ",
  "couldn't be reached to check the MindStone Console at ",
  "should have 8 secrets set; it has ",
  "A MINDSTONE_IDENTITY_SIGNING_KEY that isn't ed25519-priv:<base64 of 32 bytes> doesn't count: delete its line, and this run makes a new one.",
  "The Console in this stack is older than signed identity; enforcement stays off until it is updated.",
  "The Console in this stack signs identity, but its key in ",
  "couldn't be read (MINDSTONE_IDENTITY_SIGNING_KEY must be ed25519-priv:<base64 of 32 bytes>). The stack wasn't restarted; delete that line and run this again for a new key.",
  "Signed identity: the MindStone-Agent image just built doesn't verify it, so no Console key is set up.",
  "Signed identity: the gateway verifies the Console's key (key id ",
  "the MindStone-Agent image just built couldn't be checked for signed identity, so no Console key was set up. Run this again.",
  "the change didn't finish in the MindStone-Agent image just built (docker compose run gateway exited ",
  " The gateway's data volume may now hold a config, with Users' agents read as ",
  "; a run of the installer without ",
  " starts with it.",
  "Users' agents are already ",
  "), so nothing was changed.",
];

function checks(ps) {
  const results = [];
  const add = (name, ok) => results.push({ name, ok: Boolean(ok) });
  for (const [shName, psName] of [["DERIVE_CONSOLE_KEY_JS", "DeriveConsoleKeyJs"], ["USERS_AGENTS_JS", "UsersAgentsJs"], ["GATEWAY_VERIFIER_JS", "GatewayVerifierJs"], ["GATEWAY_CONFIG_JS", "GatewayConfigJs"]]) {
    const a = shScript(sh, shName);
    const b = psScript(ps, psName);
    add(`${psName} is ${shName}, byte for byte`, a && b && a === b);
  }
  add("the gateway marker path is the same", sh.includes('GATEWAY_IDENTITY_MARKER="deploy/markers/signed-identity-v1"') && ps.includes("$GatewayIdentityMarker = 'deploy/markers/signed-identity-v1'"));
  add("the Console signer's marker is the contract's path", (psScript(ps, "DeriveConsoleKeyJs") ?? "").includes('"/app/packages/api/markers/signed-identity-signer-v1"'));
  add("the secrets count's pattern is the same, and counts 8", shCount(sh) && shCount(sh) === psCount(ps) && sh.includes('[[ "${secret_count}" == "8" ]]') && ps.includes("if ($secretCount -ne 8)"));
  add("the key helper runs, writing only a whole key", ps.includes("Add-SigningKeyIfEmpty $consoleEnv") && ps.includes("if ($seed -cmatch '\\A[A-Za-z0-9+/]{43}=\\z') { Write-EnvValue $Path 'MINDSTONE_IDENTITY_SIGNING_KEY' \"ed25519-priv:$seed\" }") && order(ps, ["function Add-SigningKeyIfEmpty", "Add-SigningKeyIfEmpty $consoleEnv", "$secretCount = "]));
  add("build, then the derive in the Console image, then up, with no up --build", order(ps, ["Invoke-Compose -ArgumentList @('build')", "@('run', '--rm', '--no-deps', '-T', '--entrypoint', 'node', 'console', '-')", "Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey", "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]) && !ps.includes("'up', '-d', '--build'"));
  add("the derive runs only for a gateway image that verifies", ps.includes("if ($gatewayBuilt -eq 'yes') {\n            $derived = Invoke-Compose"));
  add("the guard runs before the install folder is made, and refuses on and unknown", order(ps, ["$gatewayVerifies = Test-GatewayVerifiesIdentity $identityFiles", "$usersAgents = Get-UsersAgentsState", "if ($usersAgents -eq 'on') {", "} elseif ($usersAgents -ne 'off') {", "Initialize-InstallDir\n"]));
  add("the guard reads a --source checkout too", ps.includes("if ($msaCheckout) { $identityFiles = $msaCheckout }"));
  add("the flag is read without network, from the volume read-only", ps.includes("@('run', '--rm', '-i', '--network', 'none', '--entrypoint', 'node', '-v', \"${volume}:/v:ro\", $image, '-')"));
  add("a 404 is 'no', and anything else unreachable", ps.includes("if ($status -eq 404) { return 'no' }") && ps.includes("return $null\n    }"));
  add("the lockout refusal says the ruling's words, naming CONSOLE_REF and -ConsoleRef", sh.includes(`fail "${LOCKOUT_SH}"`) && ps.includes(`Exit-Install "${LOCKOUT_PS}"`));
  add("the lockout refusal refuses Users' agents on and unknown, with no way around it", ps.includes(`if ($S.UsersAgents -eq 'on') {\n                Exit-Install "${LOCKOUT_PS}"`) && ps.includes("} elseif ($S.UsersAgents -ne 'off') {\n                Stop-UnreadableFlag $S.UsersAgents \"This Console can't sign requests\"") && !/\[switch\]\$Force\b/i.test(ps) && !/^ +--force\)/m.test(sh));
  add("the Console signer's marker path is the same as install-stack.sh's", sh.includes('CONSOLE_SIGNER_MARKER="packages/api/markers/signed-identity-signer-v1"') && ps.includes("$ConsoleSignerMarker = 'packages/api/markers/signed-identity-signer-v1'"));
  add("the lockout check for a checkout or GitHub files runs before the install folder is made", order(ps, ["if ($consoleCheckout) {\n            $consoleSigns = Test-ConsoleSignsIdentity $consoleCheckout", "if ($consoleSigns -eq 'no') { Stop-ConsoleLockout }", "Initialize-InstallDir\n"]));
  add("a clone is checked on GitHub at its pinned commit before anything is written; a git-URL Console isn't judged by GitHub", ps.includes("} elseif ($consoleClone) {\n            $consoleSigns = Test-ConsoleSignsIdentity \"$RawConsole/$consoleRefCheck\"") && ps.includes("$consoleRefCheck = Get-PinnedRef 'the MindStone Console'") && !ps.includes("Test-ConsoleSignsIdentity \"$RawConsole/$consoleGitRef\"") && order(ps, ["$consoleSigns = Test-ConsoleSignsIdentity \"$RawConsole/$consoleRefCheck\"", "Initialize-InstallDir\n"]));
  add("a clone's files are checked before they replace console-src", order(ps, ["function Sync-ConsoleClone", "if ((Test-ConsoleSignsIdentity $next) -eq 'no') {\n            try { Stop-ConsoleLockout } catch { Clear-Tree $next; throw }", "        Clear-Tree $dir\n", "[IO.Directory]::Move($next, $dir)"]));
  add("the clone comes before any .env write, after .env is recorded", order(ps, ["$S.RollbackEnvText = [IO.File]::ReadAllText($S.EnvFile)", "$consoleCommit = Sync-ConsoleClone $consoleRefName", "Write-EnvValue $S.EnvFile 'COMPOSE_PROJECT_NAME' $S.Project"]) && ps.split("Sync-ConsoleClone $consoleRefName").length === 2);
  {
    // Each service's own image: its image: from config --format json, else <project>-<service>; never the first line of
    // config --images (the Console's lists its dependencies too, in no set order), which only cross-checks the name.
    const from = ps.indexOf("        $S.RollbackImages = @()\n");
    const to = ps.indexOf("        $S.RollbackArmed = $true\n");
    const recording = from < 0 || to < from ? "" : ps.slice(from, to);
    add("every service's own image (gateway, sandbox, egress, console; its image: in the resolved config, else Compose's own name) is recorded, then the rollback armed, before the build", ps.includes("foreach ($service in @('gateway', 'sandbox', 'egress', 'console')) {") && ps.includes('if (-not $imageName) { $imageName = "$($S.Project)-$service" }') && recording.includes("$imageName = Get-ServiceImage $configLines $service") && !recording.includes("Select-Object -First 1") && order(ps, ["@('config', '--format', 'json', '--no-env-resolution')", "$S.RollbackImages = @()", "$imageName = Get-ServiceImage $configLines $service", "@('config', '--images', $service)", "$imageId = Get-ImageId $imageName", "if ($null -eq $imageId) { Exit-Install \"The stack's images couldn't be read", "$S.RollbackImages += ", "$S.RollbackArmed = $true", "Invoke-Compose -ArgumentList @('build')"]) && sh.includes('image_name="$(service_image "${service}" <<<"${config_json}")"') && !sh.includes('dc config --images "${service}" 2>/dev/null | head'));
  }
  add("Get-ServiceImage reads the image line only inside the service's block, as install-stack.sh's service_image does", ps.includes("$want = \"    `\"$Service`\": {\"") && ps.includes("if ($line -ceq '  \"services\": {') { $inServices = $true }") && ps.includes("if ($line.StartsWith('  }', [StringComparison]::Ordinal)) { return '' }") && ps.includes("if ($line.StartsWith('    }', [StringComparison]::Ordinal)) { return '' }") && ps.includes("if ($line.StartsWith('      \"image\": \"', [StringComparison]::Ordinal)) { return ($line.Substring(16) -replace '\",?$', '') }") && sh.includes("!in_s { if ($0 == \"  \\\"services\\\": {\") in_s = 1; next }") && sh.includes("!in_v { if ($0 ~ /^  [}]/) exit; if ($0 == want) in_v = 1; next }") && sh.includes("    /^    [}]/ { exit }\n") && sh.includes("/^      \"image\": \"/ { sub(/^      \"image\": \"/, \"\"); sub(/\",?$/, \"\"); print; exit }"));
  add("the chosen name is cross-checked against config --images: a warning, not a stop, when the list doesn't name it", ps.includes("if ($listedNames.Count -gt 0 -and $listedNames -cnotcontains $imageName) {\n                Write-InstallWarning \"docker compose config --images doesn't list $imageName for the $service service: if this run stops before the stack starts, the $service image may not be put back.\"\n            }") && sh.includes('if [[ -n "${listed}" ]] && ! grep -qxF "${image_name}" <<<"${listed}"; then\n      warn "docker compose config --images doesn\'t list ${image_name} for the ${service} service: if this run stops before the stack starts, the ${service} image may not be put back."\n    fi'));
  add("Get-ImageId and image_id: an id, '' only when docker says No such image, and unreadable otherwise (both fail with exit 1)", ps.includes("        if ($inspected.ExitCode -eq 0) { return $inspected.Output.Trim() }\n        if (([string]$inspected.Errors).Contains('No such image')) { return '' }\n        return $null\n") && ps.includes("$inspected = Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'inspect', '-f', '{{.Id}}', $Name) -Capture") && sh.includes("  if id=\"$(docker image inspect -f '{{.Id}}' \"$1\" 2>/dev/null </dev/null)\"; then printf '%s' \"${id}\"; return 0; fi\n  [[ \"$(docker image inspect -f '{{.Id}}' \"$1\" 2>&1 >/dev/null </dev/null)\" == *\"No such image\"* ]]\n") && sh.includes('image_id_before="$(image_id "${image_name}")" || fail "The stack\'s images couldn\'t be read'));
  add("the image names are read without resolving env files (--no-env-resolution), in both installers", ps.includes("@('config', '--format', 'json', '--no-env-resolution')") && !ps.includes("@('config', '--format', 'json')") && sh.includes('dc config --format json --no-env-resolution 2>/dev/null') && !/dc config --format json 2>/.test(sh));
  add("after the rollback each tag is read back (its recorded id, or gone if it had none); as they were only when every tag is back", order(ps, ["function Undo-RefusedBuild", "$failedImages = ''", "@('tag', $entry.Id, $entry.Name)", "@('image', 'rm', $entry.Name)", "$nowId = Get-ImageId $entry.Name", "if ($null -eq $nowId) { $nowId = '(unreadable)' }", "if ($nowId -ceq $entry.Id) { continue }", "$failedImages += ", "couldn't be put back to $($entry.Id): tag it back", "couldn't be taken off (it wasn't there before this run)", "} elseif (-not $failedImages) {\n            Write-InstallLog \"Nothing was stopped or started: the stack's images"]) && order(sh, ["rollback_refused_build() {", 'now="$(image_id "${name}")" || now="(unreadable)"', '[[ "${now}" != "${id}" ]] || continue', 'images_failed+=" ${name}"', 'elif [[ -z "${images_failed}" ]]; then\n    printf \'\\033[38;5;214m[MindStone]\\033[0m %s\\n\' "Nothing was stopped or started']));
  add("the downloaded files are kept before the downloads and put back by the rollback", order(ps, ["$S.RollbackFilesDir = ", "Save-Download \"$msaFiles/deploy/docker/compose.yml\""]) && ps.includes("$RollbackFiles = @('compose.yml', 'librechat.yaml', 'console.env.example')") && ps.includes("[IO.File]::Copy($kept, \"$target.rollback\", $true)\n                        Move-RollbackFile \"$target.rollback\" $target"));
  add("the rollback writes each file beside itself and renames it over, goes on past a failure, and then keeps the copies", ps.includes("Move-RollbackFile \"$($S.EnvFile).rollback\" $S.EnvFile") && ps.includes("[IO.File]::Replace($Copy, $Target, [NullString]::Value)") && ps.includes("$failed += \" $file\"") && ps.includes("            # Kept: the finally removes the folder only while this names it.\n            $S.RollbackFilesDir = ''") && ps.includes("[IO.File]::WriteAllText([IO.Path]::Combine($S.RollbackFilesDir, '.env'), $S.RollbackEnvText, $Utf8NoBom)"));
  add("the main try ends with a finally that runs the rollback (Ctrl-C runs finally, not catch)", ps.includes("    } finally {\n        # However the run stopped between the start of the build and the stack's start (Ctrl-C runs this, not catch).\n        if ($S.RollbackArmed) { Undo-RefusedBuild }"));
  add("a gateway check that can't run is never a verifier: refused with Users' agents on or unreadable", ps.includes("else { $gatewayBuilt = 'unchecked' }") && order(ps, ["if ($gatewayBuilt -eq 'unchecked') {", "if ($S.UsersAgents -eq 'on') {\n                Exit-Install \"The MindStone-Agent image just built couldn't be checked", "} elseif ($S.UsersAgents -ne 'off') {\n                Stop-UnreadableFlag $S.UsersAgents \"The MindStone-Agent image just built couldn't be checked"]));
  add("the gateway image just built is checked after the build, before anything stops or starts, and refuses on and unknown", order(ps, ["Invoke-Compose -ArgumentList @('build')", "-InputText $GatewayVerifierJs -ArgumentList @('run', '--rm', '--no-deps', '-T', '--entrypoint', 'node', 'gateway', '-')", "} elseif ($gatewayBuilt -ne 'yes') {", "if ($S.UsersAgents -eq 'on') {\n                Exit-Install \"The MindStone-Agent image just built predates", "} elseif ($S.UsersAgents -ne 'off') {\n                Stop-UnreadableFlag $S.UsersAgents 'The MindStone-Agent image just built predates signed identity'", "if ($gatewayBuilt -eq 'yes') {", "Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey\n", "        # gateway.env has the key that goes with the images just built: from here a stop puts back nothing.\n        $S.RollbackArmed = $false", OLLAMA_STOP_PS, "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]));
  add("a refusal after the build puts back the images and .env", ps.includes("if ($S.RollbackArmed) { Undo-RefusedBuild }\n        $exception = New-Object") && ps.includes("@('tag', $entry.Id, $entry.Name)") && ps.includes("@('image', 'rm', $entry.Name)") && ps.includes("[IO.File]::WriteAllText(\"$($S.EnvFile).rollback\", $S.RollbackEnvText, $Utf8NoBom)"));
  add("install-stack.ps1 is pure ASCII (Windows PowerShell 5.1 reads a BOM-less script in the ANSI code page)", [...ps].every((c) => c.charCodeAt(0) < 128));
  add("the flag script strips a BOM written as an escape", (psScript(ps, "UsersAgentsJs") ?? "").includes("/^\\uFEFF/"));
  {
    const at = ps.indexOf("function Get-RandomBase64");
    const body = at < 0 ? "" : ps.slice(at, ps.indexOf("\n    }\n", at));
    add("the signing key's randomness is RandomNumberGenerator, a CSPRNG", body.includes("[System.Security.Cryptography.RandomNumberGenerator]::Create()") && body.includes("$rng.GetBytes($buffer)") && !/Get-Random\b|System\.Random\b/.test(body));
  }
  add("the image's lockout check runs after the build, and nothing stops or starts before it", order(ps, ["Invoke-Compose -ArgumentList @('build')", "Stop-ConsoleLockout\n                $identityNote", OLLAMA_STOP_PS, "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]) && ps.split(OLLAMA_STOP_PS).length === 2);
  add("the summary prints the older-Console note", ps.includes('if ($identityNote) { Write-Host "  $identityNote" }'));
  // The Users' agents option (#555): -UsersAgents is --users-agents, step for step.
  {
    const own = /^const EXISTING_INSTALL_TEXT =\n {2}"([^"\n]+)";$/m.exec(step)?.[1];
    const shText = /^USERS_AGENTS_EXISTING_TEXT="([^"\n]+)"$/m.exec(sh)?.[1];
    const psText = /^ {4}\$UsersAgentsExistingText = "([^"\n]+)"$/m.exec(ps)?.[1];
    add("the existing-install sentence is scripts/stack-users-agents.mjs's, word for word, in both installers", own && own === shText && own === psText);
  }
  add("the users-agents step runs the image's script, both runs given the key just set up: check with node only (no entrypoint), apply through the entrypoint", ps.includes("@('run', '--rm', '--no-deps', '-e', \"MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$PublicKey\", '-T', '--entrypoint', 'node', 'gateway', 'scripts/stack-users-agents.mjs', 'check', $Value)") && ps.includes("@('run', '--rm', '--no-deps', '-e', \"MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$PublicKey\", '-T', 'gateway', 'node', 'scripts/stack-users-agents.mjs', 'apply', $Value)") && ps.includes("    function Invoke-UsersAgentsStep([string]$Mode, [string]$Value, [string]$PublicKey) {\n") && sh.includes('dc run --rm --no-deps -e "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$3" -T --entrypoint node gateway scripts/stack-users-agents.mjs check "$2"') && sh.includes('dc run --rm --no-deps -e "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$3" -T gateway node scripts/stack-users-agents.mjs apply "$2"'));
  add("a refused step stops the run with the script's sentence, and a step that gives no answer stops it too", ps.includes("if ($line -and $line.StartsWith('USERS_AGENTS_REFUSED ', [StringComparison]::Ordinal)) {") && ps.includes("if ($line -and $line.StartsWith('USERS_AGENTS_OK ', [StringComparison]::Ordinal) -and $step.ExitCode -eq 0) {\n") && sh.includes('    "USERS_AGENTS_OK "*)\n      if [[ "${rc}" == 0 ]]; then\n') && sh.includes('fail "--users-agents $2: ${line#* }${volume_note}" ;;'));
  add("an apply that didn't finish says so in its own sentence (not an older image's, which is the check's only) and names what the volume holds now, read from it, in both installers", ps.includes("        if ($Mode -ceq 'apply') { $volumeNote = \" The gateway's data volume may now hold a config, with Users' agents read as $(Get-UsersAgentsState); a run of the installer without -UsersAgents starts with it.\" }\n") && ps.includes("Exit-Install \"-UsersAgents ${Value}: $($rest.Substring($space + 1))$volumeNote\"") && order(ps, ["        if ($Mode -ceq 'apply') { Exit-Install \"-UsersAgents ${Value}: the change didn't finish in the MindStone-Agent image just built (docker compose run gateway exited $($step.ExitCode)): $tail$volumeNote\" }\n", "; it may be older than this option): $tail\"\n"]) &&sh.includes('  [[ "$1" != apply ]] || volume_note=" The gateway\'s data volume may now hold a config, with Users\' agents read as $(users_agents_state); a run of the installer without --users-agents starts with it."\n') && order(sh, ["  [[ \"$1\" != apply ]] || fail \"--users-agents $2: the change didn't finish in the MindStone-Agent image just built (docker compose run gateway exited ${rc}): $(tail -n 3 <<<\"${out}\" | tr '\\n' ' ')${volume_note}\"\n", "; it may be older than this option): $(tail -n 3 <<<\"${out}\" | tr '\\n' ' ')\"\n"]));
  add("a check that answers unchanged applies nothing, in both installers", ps.includes("            if ($Mode -ceq 'check' -and $line.Contains('\"unchanged\":true')) { $S.UsersAgentsUnchanged = $true }\n") && ps.includes("            if ($S.UsersAgentsUnchanged) {\n                Write-InstallLog \"Users' agents are already $usersAgentsFlag here (-UsersAgents), so nothing was changed.\"\n            } else {\n                Write-UsersAgentsSays $usersAgentsFlag\n                Invoke-UsersAgentsStep 'apply'") && sh.includes('        [[ "$1" != check || "${line}" != *\'"unchanged":true\'* ]] || USERS_AGENTS_UNCHANGED=1\n') && sh.includes('    if [[ -n "${USERS_AGENTS_UNCHANGED}" ]]; then\n      log "Users\' agents are already ${users_agents_flag} here (--users-agents), so nothing was changed."\n    else\n      users_agents_say "${users_agents_flag}"\n      users_agents_step apply'));
  add("on, with no key because the verifier check couldn't run, is refused before the step, in both installers", order(ps, ["if ($usersAgentsFlag -ceq 'on' -and $gatewayBuilt -eq 'unchecked' -and -not $identityPublicKey) {\n                Exit-Install \"-UsersAgents on: the MindStone-Agent image just built couldn't be checked for signed identity", "Invoke-UsersAgentsStep 'check' $usersAgentsFlag $identityPublicKey\n"]) && order(sh, ['    if [[ "${users_agents_flag}" == on && "${gateway_built}" == unchecked && -z "${identity_public_key}" ]]; then\n      fail "--users-agents on: the MindStone-Agent image just built couldn\'t be checked for signed identity', '    users_agents_step check "${users_agents_flag}" "${identity_public_key}"\n']));
  add("the step checks, says what changes (core's sentences, kept from the check only), then applies, before gateway.env gets the key (written once, then the rollback disarmed at once) and before anything starts", order(ps, ["Invoke-UsersAgentsStep 'check' $usersAgentsFlag $identityPublicKey\n", "Write-UsersAgentsSays $usersAgentsFlag\n", "Invoke-UsersAgentsStep 'apply' $usersAgentsFlag $identityPublicKey\n", "        Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey\n        # gateway.env has the key that goes with the images just built: from here a stop puts back nothing.\n        $S.RollbackArmed = $false\n", OLLAMA_STOP_PS]) && ps.split("Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS'").length === 2 && order(sh, ['    users_agents_step check "${users_agents_flag}" "${identity_public_key}"\n', '      users_agents_say "${users_agents_flag}"\n', '      users_agents_step apply "${users_agents_flag}" "${identity_public_key}"\n', '  printf \'%s\' "${identity_public_key}" | env_set "${gateway_env}" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS\n  # gateway.env has the key that goes with the images just built: from here a stop puts back nothing.\n  ROLLBACK_ARMED=""\n', "  dc up -d --remove-orphans\n"]) && sh.split('env_set "${gateway_env}" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS').length === 2 && ps.includes("if ($Mode -ceq 'check') { $S.UsersAgentsSays = @($lines | Where-Object { $_.StartsWith('USERS_AGENTS_SAYS ', [StringComparison]::Ordinal) }") && sh.includes('[[ "$1" != check ]] || USERS_AGENTS_SAYS="$(sed -n \'s/^USERS_AGENTS_SAYS //p\' <<<"${out}")"'));
  add("an existing gateway config is refused before the install folder is made, unless Users' agents there are read as the value asked for", order(ps, ["if ($consoleSigns -eq 'no') { Stop-ConsoleLockout }", "if ($usersAgentsFlag -and (Get-GatewayConfigState) -ceq 'present') {\n            if (-not $S.UsersAgents) { $S.UsersAgents = Get-UsersAgentsState }\n            if ($S.UsersAgents -cne $usersAgentsFlag) { Exit-Install \"-UsersAgents ${usersAgentsFlag}: $UsersAgentsExistingText\" }\n", "Initialize-InstallDir\n"]) && order(sh, ['[[ "${console_signs}" != "no" ]] || refuse_console_lockout', 'if [[ -n "${users_agents_flag}" && "$(gateway_config_state)" == "present" ]]; then\n    [[ -n "${users_agents}" ]] || users_agents="$(users_agents_state)"\n    [[ "${users_agents}" == "${users_agents_flag}" ]] || fail "--users-agents ${users_agents_flag}: ${USERS_AGENTS_EXISTING_TEXT}"\n', "  make_install_dir\n"]));
  add("-UsersAgents takes On or Off only, as --users-agents takes on or off", ps.includes("if ($UsersAgents -ieq 'on') { $usersAgentsFlag = 'on' }") && ps.includes("elseif ($UsersAgents -ieq 'off') { $usersAgentsFlag = 'off' }") && ps.includes("else { Exit-Install '-UsersAgents takes On or Off.' }") && sh.includes('[[ $# -ge 2 && ( "$2" == on || "$2" == off ) ]] || fail "--users-agents takes on or off"'));
  add("-UsersAgents shows what changes as --users-agents does: a heading, then each sentence kept from the check", ps.includes("if ($Mode -ceq 'check') { $S.UsersAgentsSays = @($lines | Where-Object { $_.StartsWith('USERS_AGENTS_SAYS ', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring('USERS_AGENTS_SAYS '.Length) }) }\n") && ps.includes("    function Write-UsersAgentsSays([string]$Value) {\n        $says = @($S.UsersAgentsSays | Where-Object { $_ })\n        if ($says.Count -eq 0) { return }\n        Write-InstallLog \"What -UsersAgents $Value changes:\"\n        foreach ($say in $says) { Write-InstallLog \"  $say\" }\n    }\n") && sh.includes('  [[ -n "${USERS_AGENTS_SAYS}" ]] || return 0\n  log "What --users-agents $1 changes:"\n  while IFS= read -r line; do [[ -z "${line}" ]] || log "  ${line}"; done <<<"${USERS_AGENTS_SAYS}"\n'));
  add("-UsersAgents is refused with -Uninstall, as --users-agents is with --uninstall", ps.includes("        if ($PSBoundParameters.ContainsKey('UsersAgents')) {\n            if ($UsersAgents -ieq 'on') { $usersAgentsFlag = 'on' }\n") && ps.includes("            if ($uninstallMode) { Exit-Install '-UsersAgents is for installing, not with -Uninstall.' }\n") && sh.includes('    [[ -z "${users_agents_flag}" ]] || fail "--users-agents is for installing, not with --uninstall."\n'));
  add("the early read of the volume: no volume is absent, read with the config script, present or absent only (else unknown)", ps.includes("        $volume = \"$($S.Project)_gateway-runtime\"\n        $inspect = Invoke-Native -FilePath $S.Docker -ArgumentList @('volume', 'inspect', $volume) -Capture\n        if ($inspect.ExitCode -ne 0) { return 'absent' }\n") && ps.includes("        $image = Get-GatewayReadImage\n        if (-not $image) { return 'unknown' }\n        $read = Invoke-Native -FilePath $S.Docker -ArgumentList @('run', '--rm', '-i', '--network', 'none', '--entrypoint', 'node', '-v', \"${volume}:/v:ro\", $image, '-') -Capture -InputText $GatewayConfigJs\n        $answer = ''\n        if ($read.ExitCode -eq 0) { $answer = $read.Output.Trim() }\n") && sh.includes('  out="$(docker run --rm -i --network none --entrypoint node -v "${volume}:/v:ro" "${image}" - <<<"${GATEWAY_CONFIG_JS}" 2>/dev/null)" || out=""\n') && ps.includes("        if ($answer -ceq 'present' -or $answer -ceq 'absent') { return $answer }\n        return 'unknown'\n") && sh.includes('  docker volume inspect "${volume}" >/dev/null 2>&1 || { printf absent; return 0; }\n') && sh.includes("    present | absent) printf '%s' \"${out}\" ;;\n    *) printf unknown ;;\n"));
  // #842: a read of the gateway's volume runs the containers' image; else the image the stack builds by the name the
  // rollback gives it (an image: in the resolved config); else <project>-gateway; only an image docker has. Each
  // installer's whole function is held, and both readers use it.
  const READ_IMAGE_PS = "    function Get-GatewayReadImage {\n        $configLines = @()\n        if ([IO.File]::Exists([IO.Path]::Combine($S.InstallDir, 'compose.yml'))) {\n            $images = Invoke-Compose -Capture -ArgumentList @('images', '-q', 'gateway')\n            if ($images.ExitCode -eq 0) {\n                $image = @($images.Output -split \"`n\" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 1\n                if ($image) { return $image }\n            }\n            $config = Invoke-Compose -Capture -ArgumentList @('config', '--format', 'json', '--no-env-resolution')\n            if ($config.ExitCode -eq 0) { $configLines = @($config.Output -split \"`n\" | ForEach-Object { $_.TrimEnd(\"`r\") }) }\n        }\n        $name = Get-ServiceImage $configLines 'gateway'\n        if ($name) {\n            $named = Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'inspect', $name) -Capture\n            if ($named.ExitCode -eq 0) { return $name }\n        }\n        $named = Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'inspect', \"$($S.Project)-gateway\") -Capture\n        if ($named.ExitCode -eq 0) { return \"$($S.Project)-gateway\" }\n        return ''\n    }\n";
  const READ_IMAGE_SH = "gateway_read_image() {\n  local image=\"\" config_json=\"\" name\n  if [[ -f \"${INSTALL_DIR}/compose.yml\" ]]; then\n    image=\"$(dc images -q gateway 2>/dev/null | head -n 1)\" || image=\"\"\n    [[ -z \"${image}\" ]] || { printf '%s' \"${image}\"; return 0; }\n    # The rollback's read, its options in another order: that line is a mutation anchor, and must stay the only one.\n    config_json=\"$(dc config --no-env-resolution --format json 2>/dev/null)\" || config_json=\"\"\n  fi\n  name=\"$(service_image gateway <<<\"${config_json}\")\"\n  if [[ -n \"${name}\" ]] && docker image inspect \"${name}\" >/dev/null 2>&1; then printf '%s' \"${name}\"; return 0; fi\n  docker image inspect \"${COMPOSE_PROJECT_NAME}-gateway\" >/dev/null 2>&1 || return 0\n  printf '%s' \"${COMPOSE_PROJECT_NAME}-gateway\"\n}\n";
  add("the gateway image a read of its volume runs: the containers' image, else the built image by its own name (an image: in the resolved config), else <project>-gateway, for both readers", ps.includes(READ_IMAGE_PS) && (ps.match(/\$image = Get-GatewayReadImage\n/g) || []).length === 2 && sh.includes(READ_IMAGE_SH) && (sh.match(/  image="\$\(gateway_read_image\)"\n/g) || []).length === 2);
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
    ["the Ollama stop back before the build", (s) => s.replace("        $code = Invoke-Compose -ArgumentList @('build')", `        [void](Invoke-Compose -Capture -ArgumentList ${OLLAMA_STOP_PS})\n        $code = Invoke-Compose -ArgumentList @('build')`), "the image's lockout check runs after the build"],
    ["the rollback hook removed", (s) => s.replace("        if ($S.RollbackArmed) { Undo-RefusedBuild }\n        $exception = New-Object", "        $exception = New-Object"), "a refusal after the build puts back"],
    ["the images not recorded", (s) => s.replace("@('config', '--images', $service)", "@('config', '--services')"), "every service's own image"],
    ["only the gateway and Console recorded", (s) => s.replace("foreach ($service in @('gateway', 'sandbox', 'egress', 'console')) {", "foreach ($service in @('gateway', 'console')) {"), "every service's own image"],
    ["no fallback name", (s) => s.replace('if (-not $imageName) { $imageName = "$($S.Project)-$service" }', "if (-not $imageName) { continue }"), "every service's own image"],
    ["the first line of config --images recorded", (s) => s.replace("$imageName = Get-ServiceImage $configLines $service", "$imageName = @((Invoke-Compose -Capture -ArgumentList @('config', '--images', $service)).Output -split \"`n\") | Select-Object -First 1"), "every service's own image"],
    ["the image line read past the service's block", (s) => s.replace("            if ($line.StartsWith('    }', [StringComparison]::Ordinal)) { return '' }\n", ""), "Get-ServiceImage reads"],
    ["the cross-check removed", (s) => s.replace("if ($listedNames.Count -gt 0 -and $listedNames -cnotcontains $imageName) {", "if ($false) {"), "the chosen name is cross-checked"],
    ["the tags not read back", (s) => s.replace("if ($nowId -ceq $entry.Id) { continue }", "continue"), "after the rollback each tag is read back"],
    ["a tag judged by the command's exit code", (s) => s.replace("$nowId = Get-ImageId $entry.Name", "$nowId = $entry.Id"), "after the rollback each tag is read back"],
    ["a tag that can't be read back counted as gone", (s) => s.replace("if ($null -eq $nowId) { $nowId = '(unreadable)' }", "if ($null -eq $nowId) { $nowId = '' }"), "after the rollback each tag is read back"],
    ["any failed inspect taken as no such image", (s) => s.replace("if (([string]$inspected.Errors).Contains('No such image')) { return '' }", "if ($true) { return '' }"), "Get-ImageId and image_id"],
    ["an image that can't be read before the build recorded as absent", (s) => s.replace("if ($null -eq $imageId) { Exit-Install \"The stack's images couldn't be read", "if ($false) { Exit-Install \"The stack's images couldn't be read"), "every service's own image"],
    ["the env files resolved for the image names", (s) => s.replace("@('config', '--format', 'json', '--no-env-resolution')", "@('config', '--format', 'json')"), "the image names are read without resolving env files"],
    ["a tag the build added not checked", (s) => s.replace("if ($nowId -ceq $entry.Id) { continue }", "if (-not $entry.Id -or $nowId -ceq $entry.Id) { continue }"), "after the rollback each tag is read back"],
    ["as they were after a tag that isn't back", (s) => s.replace("} elseif (-not $failedImages) {", "} else {"), "after the rollback each tag is read back"],
    ["armed after the build", (s) => s.replace("        $S.RollbackArmed = $true\n        $code = Invoke-Compose -ArgumentList @('build')\n", "        $code = Invoke-Compose -ArgumentList @('build')\n        $S.RollbackArmed = $true\n"), "every service's own image"],
    ["the finally removed", (s) => s.replace("        if ($S.RollbackArmed) { Undo-RefusedBuild }\n        if ($S.RollbackFilesDir", "        if ($S.RollbackFilesDir"), "the main try ends with a finally"],
    ["the files not put back", (s) => s.replace("[IO.File]::Copy($kept, \"$target.rollback\", $true)\n                        Move-RollbackFile \"$target.rollback\" $target", "$null = $kept"), "the downloaded files are kept"],
    ["the copy-back written in place", (s) => s.replace("[IO.File]::Replace($Copy, $Target, [NullString]::Value)", "[IO.File]::Copy($Copy, $Target, $true)"), "the rollback writes each file beside itself"],
    ["the copies deleted after a failure", (s) => s.replace("            # Kept: the finally removes the folder only while this names it.\n            $S.RollbackFilesDir = ''", "            # (not kept)"), "the rollback writes each file beside itself"],
    ["a gateway check that can't run taken as a verifier", (s) => s.replace("else { $gatewayBuilt = 'unchecked' }", "else { $gatewayBuilt = 'yes' }"), "a gateway check that can't run"],
    ["the built gateway check's refusal removed", (s) => s.replace("if ($S.UsersAgents -eq 'on') {\n                Exit-Install \"The MindStone-Agent image just built predates", "if ($false) {\n                Exit-Install \"The MindStone-Agent image just built predates"), "the gateway image just built is checked"],
    ["the clone's files checked after the swap", (s) => s.replace("        if ((Test-ConsoleSignsIdentity $next) -eq 'no') {\n            try { Stop-ConsoleLockout } catch { Clear-Tree $next; throw }\n        }\n", "").replace("[IO.Directory]::Move($next, $dir) }", "[IO.Directory]::Move($next, $dir) }\n        if ((Test-ConsoleSignsIdentity $dir) -eq 'no') { Stop-ConsoleLockout }"), "a clone's files are checked before"],
    ["a git-URL Console judged by GitHub again", (s) => s.replace("        } elseif ($consoleClone) {\n            $consoleSigns", "        } elseif ($consoleOtherContext) {\n            $consoleSigns = Test-ConsoleSignsIdentity \"$RawConsole/$consoleGitRef\"\n        } elseif ($consoleClone) {\n            $consoleSigns"), "a clone is checked on GitHub"],
    ["a non-ASCII character", (s) => s.replace("# A value quoted for PowerShell", "# A value quoted for PowerShell \u00e9"), "install-stack.ps1 is pure ASCII"],
    ["the key's randomness from Get-Random", (s) => s.replace("        try { $rng.GetBytes($buffer) } finally { $rng.Dispose() }\n        return [Convert]::ToBase64String($buffer)", "        $buffer = [byte[]](1..$Bytes | ForEach-Object { Get-Random -Maximum 256 })\n        return [Convert]::ToBase64String($buffer)"), "the signing key's randomness"],
    ["the config script differs", (s) => s.replace('console.log("present");', 'console.log("present ");'), "GatewayConfigJs is"],
    ["the existing-install sentence reworded", (s) => s.replace("so the installer doesn't change Users' agents here.", "so nothing changes here."), "the existing-install sentence"],
    ["the check run through the entrypoint", (s) => s.replace("'--entrypoint', 'node', 'gateway', 'scripts/stack-users-agents.mjs', 'check', $Value", "'gateway', 'node', 'scripts/stack-users-agents.mjs', 'check', $Value"), "the users-agents step runs"],
    ["a step with no answer taken as done", (s) => s.replace("if ($line -and $line.StartsWith('USERS_AGENTS_OK ', [StringComparison]::Ordinal) -and $step.ExitCode -eq 0) {\n", "if ($step.ExitCode -eq 0) {\n"), "a refused step stops"],
    ["the change applied before the check", (s) => s.replace("Invoke-UsersAgentsStep 'check' $usersAgentsFlag $identityPublicKey\n", "SWAP\n").replace("Invoke-UsersAgentsStep 'apply' $usersAgentsFlag $identityPublicKey\n", "Invoke-UsersAgentsStep 'check' $usersAgentsFlag $identityPublicKey\n").replace("SWAP\n", "Invoke-UsersAgentsStep 'apply' $usersAgentsFlag $identityPublicKey\n"), "the step checks, says what changes"],
    ["what changes not said", (s) => s.replace("                Write-UsersAgentsSays $usersAgentsFlag\n", ""), "the step checks, says what changes"],
    ["what changes said after the apply", (s) => s.replace("                Write-UsersAgentsSays $usersAgentsFlag\n                Invoke-UsersAgentsStep 'apply' $usersAgentsFlag $identityPublicKey\n", "                Invoke-UsersAgentsStep 'apply' $usersAgentsFlag $identityPublicKey\n                Write-UsersAgentsSays $usersAgentsFlag\n"), "the step checks, says what changes"],
    ["the key written to gateway.env before the step (the old order)", (s) => s.replace("        if ($usersAgentsFlag) {\n            # No key because", "        Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey\n        if ($usersAgentsFlag) {\n            # No key because"), "the step checks, says what changes"],
    ["the check not given the key", (s) => s.replace("'-e', \"MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$PublicKey\", '-T', '--entrypoint'", "'-T', '--entrypoint'"), "the users-agents step runs"],
    ["the apply not given the key", (s) => s.replace("'-e', \"MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$PublicKey\", '-T', 'gateway'", "'-T', 'gateway'"), "the users-agents step runs"],
    ["an unchanged check applied anyway", (s) => s.replace("            if ($S.UsersAgentsUnchanged) {\n", "            if ($false) {\n"), "a check that answers unchanged"],
    ["unchanged never read", (s) => s.replace("$S.UsersAgentsUnchanged = $true }", "$null = $line }"), "a check that answers unchanged"],
    ["a rerun with the value already set refused early", (s) => s.replace("if ($S.UsersAgents -cne $usersAgentsFlag) { Exit-Install", "if ($true) { Exit-Install"), "an existing gateway config is refused"],
    ["any value let through early", (s) => s.replace("if ($S.UsersAgents -cne $usersAgentsFlag) { Exit-Install", "if ($S.UsersAgents -ceq 'unknown') { Exit-Install"), "an existing gateway config is refused"],
    ["the volume left unnamed after a refused apply", (s) => s.replace("$($rest.Substring($space + 1))$volumeNote\"", "$($rest.Substring($space + 1))\""), "an apply that didn't finish"],
    ["the volume left unnamed after an apply with no answer", (s) => s.replace("): $tail$volumeNote\"", "): $tail\""), "an apply that didn't finish"],
    ["an apply that fails given an older image's sentence", (s) => s.replace("        if ($Mode -ceq 'apply') { Exit-Install \"-UsersAgents ${Value}: the change didn't finish", "        if ($false) { Exit-Install \"-UsersAgents ${Value}: the change didn't finish"), "an apply that didn't finish"],
    ["no key from an unchecked verifier taken to the step", (s) => s.replace("if ($usersAgentsFlag -ceq 'on' -and $gatewayBuilt -eq 'unchecked' -and -not $identityPublicKey) {", "if ($false) {"), "on, with no key because the verifier check couldn't run"],
    ["what changes kept from the apply too", (s) => s.replace("if ($Mode -ceq 'check') { $S.UsersAgentsSays", "if ($true) { $S.UsersAgentsSays"), "the step checks, says what changes"],
    ["the existing-config refusal removed", (s) => s.replace("if ($usersAgentsFlag -and (Get-GatewayConfigState) -ceq 'present') {", "if ($false) {"), "an existing gateway config is refused"],
    ["any -UsersAgents value taken", (s) => s.replace("else { Exit-Install '-UsersAgents takes On or Off.' }", "else { $usersAgentsFlag = $UsersAgents }"), "-UsersAgents takes On or Off"],
    ["what changes not printed on Windows", (s) => s.replace("        if ($says.Count -eq 0) { return }\n", "        return\n"), "-UsersAgents shows what changes"],
    ["-UsersAgents taken with -Uninstall", (s) => s.replace("            if ($uninstallMode) { Exit-Install '-UsersAgents is for installing, not with -Uninstall.' }\n", ""), "-UsersAgents is refused with -Uninstall"],
    ["the early read doesn't find a config", (s) => s.replace("        if ($answer -ceq 'present' -or $answer -ceq 'absent') { return $answer }\n", "        if ($answer -ceq 'absent') { return $answer }\n"), "the early read of the volume"],
    ["the kept sentences dropped on Windows", (s) => s.replace(" | ForEach-Object { $_.Substring('USERS_AGENTS_SAYS '.Length) }) }", " | Where-Object { $false }) }"), "-UsersAgents shows what changes"],
    ["-UsersAgents not read at all", (s) => s.replace("if ($PSBoundParameters.ContainsKey('UsersAgents')) {", "if ($PSBoundParameters.ContainsKey('UsersAgent')) {"), "-UsersAgents is refused with -Uninstall"],
    ["the early read's volume mounted read-write", (s) => s.replace("\"${volume}:/v:ro\", $image, '-') -Capture -InputText $GatewayConfigJs", "\"${volume}:/v\", $image, '-') -Capture -InputText $GatewayConfigJs"), "the early read of the volume"],
    ["the read's image name without the override (#842)", (s) => s.replace("        $name = Get-ServiceImage $configLines 'gateway'\n", "        $name = ''\n"), "the gateway image a read of its volume runs"],
    ["the read's containers' image dropped (#842)", (s) => s.replace("                if ($image) { return $image }\n", ""), "the gateway image a read of its volume runs"],
    ["the read's <project>-gateway fallback dropped (#842)", (s) => s.replace("        if ($named.ExitCode -eq 0) { return \"$($S.Project)-gateway\" }\n", ""), "the gateway image a read of its volume runs"],
    ["one reader back on <project>-gateway only (#842)", (s) => s.replace("        $image = Get-GatewayReadImage\n        if (-not $image) { return 'unknown' }\n", "        $image = \"$($S.Project)-gateway\"\n        if (-not $image) { return 'unknown' }\n"), "the gateway image a read of its volume runs"],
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
