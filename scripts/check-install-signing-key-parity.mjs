// Static check that install-stack.ps1 sets up signed identity (#394) as install-stack.sh does, for machines without
// PowerShell to run it: the two node scripts byte for byte, the marker path, the key helper, the secrets count and its
// pattern, build then derive then up (no up --build), the guard before the install folder is made, the rollbacks (the
// files' from the fetch, #590; the images' from the build) and the messages.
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
  "Nothing was stopped or started: the stack's images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run.",
  "Nothing was built, stopped or started: .env, compose.yml, librechat.yaml and console.env.example are as they were before this run.",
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
];

function checks(ps) {
  const results = [];
  const add = (name, ok) => results.push({ name, ok: Boolean(ok) });
  for (const [shName, psName] of [["DERIVE_CONSOLE_KEY_JS", "DeriveConsoleKeyJs"], ["USERS_AGENTS_JS", "UsersAgentsJs"], ["GATEWAY_VERIFIER_JS", "GatewayVerifierJs"]]) {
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
  add("the clone comes before any .env write, after .env is recorded", order(ps, ["[IO.File]::Copy($S.EnvFile, [IO.Path]::Combine($S.RollbackFilesDir, '.env'), $true)", "$consoleCommit = Sync-ConsoleClone $consoleRefName", "Write-EnvValue $S.EnvFile 'COMPOSE_PROJECT_NAME' $S.Project"]) && ps.split("Sync-ConsoleClone $consoleRefName").length === 2);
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
  add("after the rollback each tag is read back (its recorded id, or gone if it had none); as they were only when every tag is back", order(ps, ["function Undo-RefusedBuild", "$failedImages = ''", "@('tag', $entry.Id, $entry.Name)", "@('image', 'rm', $entry.Name)", "$nowId = Get-ImageId $entry.Name", "if ($null -eq $nowId) { $nowId = '(unreadable)' }", "if ($nowId -ceq $entry.Id) { continue }", "$failedImages += ", "couldn't be put back to $($entry.Id): tag it back", "couldn't be taken off (it wasn't there before this run)", "if ((Restore-SavedFiles) -and -not $failedImages) {\n            Write-InstallLog \"Nothing was stopped or started: the stack's images"]) && order(sh, ["rollback_refused_build() {", 'now="$(image_id "${name}")" || now="(unreadable)"', '[[ "${now}" != "${id}" ]] || continue', 'images_failed+=" ${name}"', 'if put_back_files && [[ -z "${images_failed}" ]]; then\n    printf \'\\033[38;5;214m[MindStone]\\033[0m %s\\n\' "Nothing was stopped or started']));
  add("the downloaded files are kept before the downloads and put back by the rollback", order(ps, ["$S.RollbackFilesDir = ", "Save-Download \"$msaFiles/deploy/docker/compose.yml\""]) && ps.includes("$RollbackFiles = @('compose.yml', 'librechat.yaml', 'console.env.example')") && ps.includes("[IO.File]::Copy($kept, \"$target.rollback\", $true)\n                        Move-RollbackFile \"$target.rollback\" $target"));
  add("the rollback writes each file beside itself and renames it over, goes on past a failure, and then keeps the copies", ps.includes("Move-RollbackFile \"$($S.EnvFile).rollback\" $S.EnvFile") && ps.includes("[IO.File]::Replace($Copy, $Target, [NullString]::Value)") && ps.includes("$failed += \" $file\"") && ps.includes("            # Kept: the finally removes the folder only while this names it.\n            $S.RollbackFilesDir = ''"));
  add("the main try ends with a finally that runs the rollback (Ctrl-C runs finally, not catch)", ps.includes("    } finally {\n        # However the run stopped between the start of the build and the stack's start (Ctrl-C runs this, not catch).\n        # Before the build, from the fetch on, the files only (#590), an Exit-Install included.\n        if ($S.RollbackArmed) { Undo-RefusedBuild }"));
  add("a gateway check that can't run is never a verifier: refused with Users' agents on or unreadable", ps.includes("else { $gatewayBuilt = 'unchecked' }") && order(ps, ["if ($gatewayBuilt -eq 'unchecked') {", "if ($S.UsersAgents -eq 'on') {\n                Exit-Install \"The MindStone-Agent image just built couldn't be checked", "} elseif ($S.UsersAgents -ne 'off') {\n                Stop-UnreadableFlag $S.UsersAgents \"The MindStone-Agent image just built couldn't be checked"]));
  add("the gateway image just built is checked after the build, before anything stops or starts, and refuses on and unknown", order(ps, ["Invoke-Compose -ArgumentList @('build')", "-InputText $GatewayVerifierJs -ArgumentList @('run', '--rm', '--no-deps', '-T', '--entrypoint', 'node', 'gateway', '-')", "} elseif ($gatewayBuilt -ne 'yes') {", "if ($S.UsersAgents -eq 'on') {\n                Exit-Install \"The MindStone-Agent image just built predates", "} elseif ($S.UsersAgents -ne 'off') {\n                Stop-UnreadableFlag $S.UsersAgents 'The MindStone-Agent image just built predates signed identity'", "if ($gatewayBuilt -eq 'yes') {", "Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey\n        # gateway.env has the key that goes with the images just built: from here a stop puts back nothing.\n        $S.RollbackArmed = $false", OLLAMA_STOP_PS, "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]));
  add("a refusal after the build puts back the images and .env", ps.includes("if ($S.RollbackArmed) { Undo-RefusedBuild }\n        $exception = New-Object") && ps.includes("@('tag', $entry.Id, $entry.Name)") && ps.includes("@('image', 'rm', $entry.Name)") && order(ps, ["function Undo-RefusedBuild", "if ((Restore-SavedFiles) -and -not $failedImages) {", "function Restore-SavedFiles", "[IO.File]::Copy($savedEnv, \"$($S.EnvFile).rollback\", $true)"]));
  // #590: from the fetch to the build, a stop puts back .env and the downloaded files (not the images); .env is saved
  // byte for byte where it is recorded, before this run writes it, and put back from that copy by both rollbacks.
  add("the file rollback is armed right after the files are saved, before the downloads", order(ps, ["[IO.File]::Copy($S.EnvFile, [IO.Path]::Combine($S.RollbackFilesDir, '.env'), $true)", "Write-EnvValue $S.EnvFile 'COMPOSE_PROJECT_NAME' $S.Project", "foreach ($keptFile in $RollbackFiles) {", "        $S.RollbackFilesArmed = $true\n", "Save-Download \"$msaFiles/deploy/docker/compose.yml\""]) && ps.split("$S.RollbackFilesArmed = $true").length === 2 && order(sh, ['cp -p "${ENV_FILE}" "${ROLLBACK_FILES_DIR}/.env"', 'env_set "${ENV_FILE}" COMPOSE_PROJECT_NAME', 'for kept_file in "${ROLLBACK_FILES[@]}"; do', "  ROLLBACK_FILES_ARMED=1\n", 'download "${msa_files}/deploy/docker/compose.yml"']) && sh.split("ROLLBACK_FILES_ARMED=1").length === 2);
  add("a stop with only the file rollback armed runs it (the finally; install-stack.sh's EXIT trap)", ps.includes("        if ($S.RollbackArmed) { Undo-RefusedBuild } elseif ($S.RollbackFilesArmed) { Undo-FetchedFiles }\n") && sh.includes('  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" ]]; then\n    rollback_fetched_files\n'));
  add("the file rollback is cleared with the full one, before anything stops or starts", order(ps, ["Invoke-Compose -ArgumentList @('build')", "        $S.RollbackArmed = $false\n        $S.RollbackFilesArmed = $false\n        # Nothing is stopped or started before the checks above.", OLLAMA_STOP_PS, "Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')"]) && sh.includes('  ROLLBACK_ARMED=""\n  ROLLBACK_FILES_ARMED=""\n  # Nothing is stopped or started before the checks above.'));
  add("each rollback clears the file part, and the file rollback says it as they were only when every file is back", order(ps, ["function Undo-RefusedBuild {\n        $S.RollbackArmed = $false\n        $S.RollbackFilesArmed = $false\n", "function Undo-FetchedFiles {\n        $S.RollbackFilesArmed = $false\n        if (Restore-SavedFiles) {\n            Write-InstallLog 'Nothing was built, stopped or started"]) && order(sh, ['rollback_refused_build() {', '  ROLLBACK_FILES_ARMED=""\n', 'rollback_fetched_files() {', '  ROLLBACK_FILES_ARMED=""\n  if put_back_files; then\n    printf \'\\033[38;5;214m[MindStone]\\033[0m %s\\n\' "Nothing was built, stopped or started']));
  add(".env is saved byte for byte and put back from that copy (no text round trip)", ps.includes("[IO.File]::Copy($savedEnv, \"$($S.EnvFile).rollback\", $true)\n                Move-RollbackFile \"$($S.EnvFile).rollback\" $S.EnvFile") && !ps.includes("RollbackEnvText") && sh.includes('    if cp -p "${ROLLBACK_FILES_DIR}/.env" "${ENV_FILE}.rollback" && mv -f "${ENV_FILE}.rollback" "${ENV_FILE}"; then :') && !sh.includes("ROLLBACK_ENV_TEXT"));
  add("the copy-back puts .env back from its saved copy and returns failure when a file couldn't be put back", order(ps, ["function Restore-SavedFiles {", "if ($S.RollbackFilesDir) { $savedEnv = [IO.Path]::Combine($S.RollbackFilesDir, '.env') }\n        if ($savedEnv -and [IO.File]::Exists($savedEnv) -and $S.EnvFile -and [IO.File]::Exists($S.EnvFile)) {\n            try {\n                [IO.File]::Copy($savedEnv,", "if ($failed) {", "            $S.RollbackFilesDir = ''\n            return $false\n        }\n        return $true\n    }"]) && order(sh, ["put_back_files() {", 'if [[ -n "${ENV_FILE:-}" && -f "${ENV_FILE}" && -n "${ROLLBACK_FILES_DIR}" && -f "${ROLLBACK_FILES_DIR}/.env" ]]; then\n    if cp -p', '    ROLLBACK_FILES_DIR=""\n    return 1\n  fi\n  return 0\n}']));
  add("the copy-back names a .env that couldn't be put back among the files that failed", order(ps, ["function Restore-SavedFiles {", "                try { [IO.File]::Delete(\"$($S.EnvFile).rollback\") } catch { Write-Verbose 'The partial copy could not be removed.' }\n                $failed += ' .env'\n", "if ($failed) {"]) && order(sh, ["put_back_files() {", '    else rm -f "${ENV_FILE}.rollback"; failed+=" .env"; fi\n', 'if [[ -n "${failed}" ]]; then']));
  add("the copy-back removes a downloaded file that wasn't there before the run (a first install)", order(ps, ["function Restore-SavedFiles {", "        if ($S.RollbackFilesDir -and $S.InstallDir) {\n            foreach ($file in $RollbackFiles) {\n                $kept = [IO.Path]::Combine($S.RollbackFilesDir, $file)\n                $target = [IO.Path]::Combine($S.InstallDir, $file)\n                try {\n                    if ([IO.File]::Exists($kept)) {\n                        [IO.File]::Copy($kept, \"$target.rollback\", $true)\n                        Move-RollbackFile \"$target.rollback\" $target\n                    } elseif ([IO.File]::Exists($target)) {\n                        [IO.File]::Delete($target)\n                    }\n                } catch {\n", "if ($failed) {"]) && order(sh, ["put_back_files() {", '  if [[ -n "${ROLLBACK_FILES_DIR}" && -n "${INSTALL_DIR:-}" ]]; then\n    for file in "${ROLLBACK_FILES[@]}"; do\n      if [[ -f "${ROLLBACK_FILES_DIR}/${file}" ]]; then\n        if cp -p "${ROLLBACK_FILES_DIR}/${file}" "${INSTALL_DIR}/${file}.rollback" && mv -f "${INSTALL_DIR}/${file}.rollback" "${INSTALL_DIR}/${file}"; then :\n        else rm -f "${INSTALL_DIR}/${file}.rollback"; failed+=" ${file}"; fi\n      else\n        rm -f "${INSTALL_DIR}/${file}" || failed+=" ${file}"\n      fi\n    done\n', 'if [[ -n "${failed}" ]]; then']));
  add("each downloaded file there before the run is copied aside at the fetch, before the downloads", order(ps, ["        foreach ($keptFile in $RollbackFiles) {\n            $source = [IO.Path]::Combine($S.InstallDir, $keptFile)\n            if ([IO.File]::Exists($source)) { [IO.File]::Copy($source, [IO.Path]::Combine($S.RollbackFilesDir, $keptFile), $true) }\n        }\n", "Save-Download \"$msaFiles/deploy/docker/compose.yml\""]) && order(sh, ['  for kept_file in "${ROLLBACK_FILES[@]}"; do\n    [[ ! -f "${INSTALL_DIR}/${kept_file}" ]] || cp -p "${INSTALL_DIR}/${kept_file}" "${ROLLBACK_FILES_DIR}/${kept_file}"\n  done\n', 'download "${msa_files}/deploy/docker/compose.yml"']));
  add("install-stack.ps1 is pure ASCII (Windows PowerShell 5.1 reads a BOM-less script in the ANSI code page)", [...ps].every((c) => c.charCodeAt(0) < 128));
  add("the flag script strips a BOM written as an escape", (psScript(ps, "UsersAgentsJs") ?? "").includes("/^\\uFEFF/"));
  {
    const at = ps.indexOf("function Get-RandomBase64");
    const body = at < 0 ? "" : ps.slice(at, ps.indexOf("\n    }\n", at));
    add("the signing key's randomness is RandomNumberGenerator, a CSPRNG", body.includes("[System.Security.Cryptography.RandomNumberGenerator]::Create()") && body.includes("$rng.GetBytes($buffer)") && !/Get-Random\b|System\.Random\b/.test(body));
  }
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
    ["as they were after a tag that isn't back", (s) => s.replace("if ((Restore-SavedFiles) -and -not $failedImages) {", "if (Restore-SavedFiles) {"), "after the rollback each tag is read back"],
    ["armed after the build", (s) => s.replace("        $S.RollbackArmed = $true\n        $code = Invoke-Compose -ArgumentList @('build')\n", "        $code = Invoke-Compose -ArgumentList @('build')\n        $S.RollbackArmed = $true\n"), "every service's own image"],
    ["the finally removed", (s) => s.replace("        if ($S.RollbackArmed) { Undo-RefusedBuild } elseif ($S.RollbackFilesArmed) { Undo-FetchedFiles }\n", ""), "the main try ends with a finally"],
    ["the file rollback never armed", (s) => s.replace("        $S.RollbackFilesArmed = $true\n", ""), "the file rollback is armed right after"],
    ["the file rollback armed after the secrets count", (s) => s.replace("        $S.RollbackFilesArmed = $true\n", "").replace("        Write-InstallLog \"Secrets are in ", "        $S.RollbackFilesArmed = $true\n        Write-InstallLog \"Secrets are in "), "the file rollback is armed right after"],
    ["the finally skips the file rollback", (s) => s.replace(" elseif ($S.RollbackFilesArmed) { Undo-FetchedFiles }", ""), "a stop with only the file rollback armed"],
    ["the file rollback left armed after the stack starts", (s) => s.replace("        $S.RollbackFilesArmed = $false\n        # Nothing is stopped or started before the checks above.", "        # Nothing is stopped or started before the checks above."), "the file rollback is cleared with the full one"],
    ["the file rollback says as they were after a file failed", (s) => s.replace("        if (Restore-SavedFiles) {\n            Write-InstallLog 'Nothing was built", "        [void](Restore-SavedFiles)\n        if ($true) {\n            Write-InstallLog 'Nothing was built"), "each rollback clears the file part"],
    [".env put back from text", (s) => s.replace("[IO.File]::Copy($savedEnv, \"$($S.EnvFile).rollback\", $true)", "[IO.File]::WriteAllText(\"$($S.EnvFile).rollback\", [IO.File]::ReadAllText($savedEnv), $Utf8NoBom)"), ".env is saved byte for byte"],
    ["the full rollback's message leaves out console.env.example", (s) => s.replace("the stack's images, .env, compose.yml, librechat.yaml and console.env.example are as they were", "the stack's images, .env, compose.yml and librechat.yaml are as they were"), "both say: Nothing was stopped or started: the stack's images"],
    ["the file rollback's message reworded", (s) => s.replace("'Nothing was built, stopped or started: .env,", "'Nothing was built: .env,"), "both say: Nothing was built, stopped or started"],
    ["the copy-back says every file is back after one failed", (s) => s.replace("            $S.RollbackFilesDir = ''\n            return $false\n", "            $S.RollbackFilesDir = ''\n"), "the copy-back puts .env back from its saved copy"],
    [".env's copy-back branch made dead", (s) => s.replace("if ($savedEnv -and [IO.File]::Exists($savedEnv)", "if ($false -and $savedEnv -and [IO.File]::Exists($savedEnv)"), "the copy-back puts .env back from its saved copy"],
    ["a .env that couldn't be put back left unnamed", (s) => s.replace("                $failed += ' .env'\n", ""), "the copy-back names a .env"],
    [".env's saved copy looked for under another name", (s) => s.replace("$savedEnv = [IO.Path]::Combine($S.RollbackFilesDir, '.env') }", "$savedEnv = [IO.Path]::Combine($S.RollbackFilesDir, '.env.saved') }"), "the copy-back puts .env back from its saved copy"],
    ["a file that wasn't there before left in place", (s) => s.replace("                        [IO.File]::Delete($target)\n", ""), "the copy-back removes a downloaded file"],
    ["the kept-copy test always true (a file that wasn't there before is not removed)", (s) => s.replace("                    if ([IO.File]::Exists($kept)) {\n", "                    if ($true) {\n"), "the copy-back removes a downloaded file"],
    ["each file put back into the copies folder (nothing put back)", (s) => s.replace("                $target = [IO.Path]::Combine($S.InstallDir, $file)\n", "                $target = [IO.Path]::Combine($S.RollbackFilesDir, $file)\n"), "the copy-back removes a downloaded file"],
    ["each copy read from the install folder (nothing put back)", (s) => s.replace("                $kept = [IO.Path]::Combine($S.RollbackFilesDir, $file)\n", "                $kept = [IO.Path]::Combine($S.InstallDir, $file)\n"), "the copy-back removes a downloaded file"],
    ["the copy-back loop skipped (nothing put back or removed)", (s) => s.replace("        if ($S.RollbackFilesDir -and $S.InstallDir) {\n", "        if ($false) {\n"), "the copy-back removes a downloaded file"],
    ["the downloaded files not copied aside at the fetch", (s) => s.replace("            if ([IO.File]::Exists($source)) { [IO.File]::Copy(", "            if ($false) { [IO.File]::Copy("), "each downloaded file there before the run"],
    ["the files not put back", (s) => s.replace("[IO.File]::Copy($kept, \"$target.rollback\", $true)\n                        Move-RollbackFile \"$target.rollback\" $target", "$null = $kept"), "the downloaded files are kept"],
    ["the copy-back written in place", (s) => s.replace("[IO.File]::Replace($Copy, $Target, [NullString]::Value)", "[IO.File]::Copy($Copy, $Target, $true)"), "the rollback writes each file beside itself"],
    ["the copies deleted after a failure", (s) => s.replace("            # Kept: the finally removes the folder only while this names it.\n            $S.RollbackFilesDir = ''", "            # (not kept)"), "the rollback writes each file beside itself"],
    ["a gateway check that can't run taken as a verifier", (s) => s.replace("else { $gatewayBuilt = 'unchecked' }", "else { $gatewayBuilt = 'yes' }"), "a gateway check that can't run"],
    ["the built gateway check's refusal removed", (s) => s.replace("if ($S.UsersAgents -eq 'on') {\n                Exit-Install \"The MindStone-Agent image just built predates", "if ($false) {\n                Exit-Install \"The MindStone-Agent image just built predates"), "the gateway image just built is checked"],
    ["the clone's files checked after the swap", (s) => s.replace("        if ((Test-ConsoleSignsIdentity $next) -eq 'no') {\n            try { Stop-ConsoleLockout } catch { Clear-Tree $next; throw }\n        }\n", "").replace("[IO.Directory]::Move($next, $dir) }", "[IO.Directory]::Move($next, $dir) }\n        if ((Test-ConsoleSignsIdentity $dir) -eq 'no') { Stop-ConsoleLockout }"), "a clone's files are checked before"],
    ["a git-URL Console judged by GitHub again", (s) => s.replace("        } elseif ($consoleClone) {\n            $consoleSigns", "        } elseif ($consoleOtherContext) {\n            $consoleSigns = Test-ConsoleSignsIdentity \"$RawConsole/$consoleGitRef\"\n        } elseif ($consoleClone) {\n            $consoleSigns"), "a clone is checked on GitHub"],
    ["a non-ASCII character", (s) => s.replace("# A value quoted for PowerShell", "# A value quoted for PowerShell \u00e9"), "install-stack.ps1 is pure ASCII"],
    ["the key's randomness from Get-Random", (s) => s.replace("        try { $rng.GetBytes($buffer) } finally { $rng.Dispose() }\n        return [Convert]::ToBase64String($buffer)", "        $buffer = [byte[]](1..$Bytes | ForEach-Object { Get-Random -Maximum 256 })\n        return [Convert]::ToBase64String($buffer)"), "the signing key's randomness"],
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
