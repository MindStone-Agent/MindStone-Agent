// Static check that install-stack.ps1 handles the project folder (#613) as install-stack.sh does, for machines without
// PowerShell (scripts/test-install-project-rules.ps1 runs the ps1's rules where pwsh is): the refusal reasons word for
// word, the Windows-only rules, the refusal of -Project for now before anything else, the keys Compose must read from
// .env only, the rollback and created-file lists, the compose file order, the .env keys and uninstall.
//   node scripts/check-install-project-parity.mjs            checks the two installers
//   node scripts/check-install-project-parity.mjs --selftest also shows each check failing on a broken copy
// Prints one line per check; exit 1 when one fails. Ends with "parity check passed." only when it reached its end.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const SH = readFileSync(join(root, "install-stack.sh"), "utf8");
const PS = readFileSync(join(root, "install-stack.ps1"), "utf8");
const README = readFileSync(join(root, "README.md"), "utf8");

const NOT_YET = "A project folder isn't supported on Windows yet; it needs its Windows test first.";
// Reasons both installers give, word for word (the folder named in the message aside).
const SHARED_REASONS = [
  "it doesn't exist",
  "it isn't a folder",
  "the path may hold only letters, digits, spaces and . _ / @ + -",
  "it is a system folder (",
  "), or inside one",
  "it is a home folder (",
  "), or contains one",
  "it is inside a hidden folder of ",
  " (one whose name starts with .)",
  "it is the install folder (",
  "), or contains it",
  "it is inside the install folder (",
  "it has no .git: run git init there first",
  "its .git is a file (a worktree checkout or a submodule): use a full clone",
  "(the read-only mount would follow it out of the folder): use a full clone",
  ". Nothing was changed.",
  "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space",
  "), or contains one; use a folder of its own, such as ",
  " (one whose name starts with .); use a folder that isn't hidden, such as ",
  ", or inside it; use a folder outside it, such as ",
  "), or contains it; use a folder outside the install folder",
  "; use a folder outside it, or one inside its data",
  "this repository has submodules, which a project folder doesn't support yet (the agent could change what a submodule points to, and git commands you run in the folder would then run its code); use a clone without submodules",
  "rootless Docker isn't supported with a project folder yet",
  "Docker remaps user ids (userns-remap), so the agent's files would belong to ids the folder's owner can't delete; that isn't supported with a project folder",
  "Docker's endpoint couldn't be read (docker context inspect failed)",
  "Docker's engine couldn't be described (docker info --format failed), so the folder's ownership can't be set safely",
  "), where this path isn't this folder",
  "the project folder's approval",
  "needs --project again".replace("--project", "%FLAG%"),
];
const KEYS = ["MINDSTONE_PROJECT_DIR", "MINDSTONE_SANDBOX_UID", "MINDSTONE_SANDBOX_GID", "MINDSTONE_PROJECT_CASELESS", "MINDSTONE_SANDBOX_SCRATCH_SIZE", "MINDSTONE_PROJECT_ID"];
// The project folder's approval in .env: the five project keys and, in step with them (#396, 2.24 C6), the project agent.
const APPROVAL_KEYS = ["MINDSTONE_PROJECT_DIR", "MINDSTONE_SANDBOX_UID", "MINDSTONE_SANDBOX_GID", "MINDSTONE_PROJECT_CASELESS", "MINDSTONE_PROJECT_ID", "MINDSTONE_PROJECT_AGENT"];
const FILES = ["compose.project.yml", "compose.project-caseless.yml"];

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

function checks(sh, ps, readme = README) {
  const results = [];
  const add = (name, ok) => results.push({ name, ok: Boolean(ok) });
  for (const reason of SHARED_REASONS) {
    const forSh = reason.replace("%FLAG%", "--project");
    const forPs = reason.replace("%FLAG%", "-Project");
    add(`both say: ${forSh.slice(0, 70)}`, sh.includes(forSh) && ps.includes(forPs));
  }
  add("both say where a stored folder came from, each naming its own way out", sh.includes("(from an earlier run; --no-project removes it)") && ps.includes("(from an earlier run; -NoProject removes it)"));
  add("both refuse combining the flags, each with its own names", sh.includes("--project and --no-project can't be combined.") && ps.includes("-Project and -NoProject can't be combined."));
  add("both refuse --uninstall with the project flags", sh.includes("--uninstall can't be combined with --project or --no-project") && ps.includes("-Uninstall can't be combined with -Project or -NoProject"));
  // The Windows-only rules.
  const rules = block(ps, "function Get-ProjectPathRefusal(", "\n    }\n");
  add("ps1: UNC paths are refused", rules.includes("if ($p.StartsWith('\\\\')) { return 'it is a network folder (a UNC path)"));
  add("ps1: a drive's root is refused", rules.includes("return \"it is a drive's root\""));
  add("ps1: the system folders come from SystemRoot, ProgramFiles* and ProgramData", rules.includes("@('SystemRoot', 'ProgramFiles', 'ProgramData')") && ps.includes("SystemRoot = $env:SystemRoot") && ps.includes("${env:ProgramFiles(x86)}") && ps.includes("$env:ProgramW6432") && ps.includes("ProgramData = $env:ProgramData"));
  add("ps1: %USERPROFILE%\\AppData is refused", rules.includes("Test-ProjectRuleInside $p ($homeDir + '\\AppData')"));
  add("ps1: paths compare without case, as NTFS does", block(ps, "function Test-ProjectRuleInside(", "\n    }\n").includes("[StringComparison]::OrdinalIgnoreCase") && !rules.includes("[StringComparison]::Ordinal)"));
  add("ps1: only strictly inside the install folder's data\\workspaces\\ is excepted", rules.includes("$workspaces = $install + '\\data\\workspaces\\'") && rules.includes("-and -not $inWorkspaces"));
  const owner = block(ps, "function Get-ProjectOwnerRefusal(", "\n    }\n");
  add("ps1: SYSTEM and TrustedInstaller owners are refused, Administrators isn't", owner.includes("'S-1-5-18'") && owner.includes("'S-1-5-80-956008885-3425545058-1171148430-3159345312-2210911818'") && !owner.includes("S-1-5-32-544"));
  add("ps1: off Windows, -Project points to install-stack.sh", ps.includes("if (-not $OnWindows) { Stop-Project $Given 'use install-stack.sh on macOS and Linux"));
  // For now, -Project is refused.
  add("ps1: -Project is refused on every host for now, with the README's words", ps.includes(`$ProjectNotYet = "${NOT_YET}"`) && ps.includes("        if ($Project) { Exit-Install $ProjectNotYet }"));
  add("ps1: a MINDSTONE_PROJECT_DIR already in .env is refused the same way, before anything else, naming -NoProject", ps.includes("        if (-not $uninstallMode -and -not $NoProject -and (Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR')) {\n            Exit-Install \"$ProjectNotYet MINDSTONE_PROJECT_DIR is set in $($S.EnvFile): run with -NoProject to remove it.\"") && order(ps, ["$S.EnvFile = [IO.Path]::Combine($S.InstallDir, '.env')", "Exit-Install \"$ProjectNotYet MINDSTONE_PROJECT_DIR is set in", "if ($uninstallMode) {", "Initialize-InstallDir"]));
  add("both refuse a part of the path that starts or ends with a space, right after the characters", order(sh, ["the path may hold only letters, digits, spaces", '[[ "${dir}/" != *"/ "* && "${dir}/" != *" /"* ]] || project_refuse']) && block(ps, "function Get-ProjectPathRefusal(", "\n    }\n").includes("foreach ($part in $p.Split('\\')) { if ($part -ne $part.Trim(' ')) {"));
  add("both refuse rootless, userns, a remote engine and an engine they can't read, before the owner", ps.includes("$why = Get-ProjectEngineRefusal $securityText $endpoint") && order(block(ps, "function Resolve-ProjectDir(", "\n    }\n"), ["Get-ProjectPathRefusal $dir $context", "Get-ProjectEngineRefusal $securityText $endpoint", "Get-ProjectOwnerRefusal $owner"]) && block(ps, "function Get-ProjectEngineRefusal(", "\n    }\n").includes("-notmatch '\\A(npipe|unix)://'"));
  add("both take a folder as case-insensitive only when .GIT is its own .git", sh.includes('if [[ -e "${dir}/.GIT" && "${dir}/.GIT" -ef "${dir}/.git" ]]; then PROJECT_CASELESS=1; fi') && ps.includes("$S.ProjectCaseless = Test-ProjectCaseless $dir") && block(ps, "function Test-ProjectCaseless(", "\n    }\n").includes("return ($entries.Count -eq 1)"));
  add("README: says what -Project says, word for word", readme.includes(`\`-Project\` is refused on every host for now, with "${NOT_YET}"`) && !/-Project[^\n]*In progress/.test(readme));
  add("ps1: the refusal for now comes right after -Help, before the install folder or anything else", order(ps, ["        if ($Help) {\n            Show-Usage\n            return\n        }\n", "        if ($Project) { Exit-Install $ProjectNotYet }", "$checked = Resolve-InstallDir $given", "Resolve-ProjectDir \"-Project $Project\" $Project", "Initialize-InstallDir"]));
  // What Compose reads from .env only.
  const dcUnset = block(sh, "dc() {", "\n}\n");
  add("both keep every new key from the calling shell out of Compose", KEYS.every((key) => dcUnset.includes(key)) && KEYS.every((key) => new RegExp(`[|(]${key}[|)]`).test(ps.split("$ComposeEnvPattern = ")[1]?.split("\n")[0] ?? "")));
  add("both put the project files last, after compose.override.yml", order(dcUnset, ['local files=(-f "${INSTALL_DIR}/compose.yml")', 'compose.override.yml" ]] && files+=', 'compose.project.yml" ]] && files+=', 'compose.project-caseless.yml" ]] && files+=', 'docker compose --project-directory "${INSTALL_DIR}" "${files[@]}"']) && order(block(ps, "function Invoke-Compose {", "\n    }\n"), ["'-f', [IO.Path]::Combine($S.InstallDir, 'compose.yml')", "$all += @('-f', $override)", "@('compose.project.yml', 'compose.project-caseless.yml')", "$all += @('-f', $projectPath)", "$all += $ArgumentList"]));
  add("both roll back and list the project files", FILES.every((file) => /ROLLBACK_FILES=\([^)]*\)/.exec(sh)?.[0].includes(file) && /CREATED_FILES=\([^)]*\)/.exec(sh)?.[0].includes(file)) && ps.includes("$RollbackFiles += @('compose.project.yml', 'compose.project-caseless.yml')") && FILES.every((file) => /\$CreatedFiles = @\([^)]*\)/.exec(ps)?.[0].includes(`'${file}'`)));
  add("both write and clear the approval keys in .env", APPROVAL_KEYS.every((key) => sh.includes(`env_set "\${ENV_FILE}" ${key}`) && sh.includes(`env_unset "\${ENV_FILE}" ${key}`) && ps.includes(`'${key}'`)));
  add("both download the project files from the ref's deploy/docker", sh.includes('download "${msa_files}/deploy/docker/compose.project.yml"') && sh.includes('download "${msa_files}/deploy/docker/compose.project-caseless.yml"') && ps.includes('Save-Download "$msaFiles/deploy/docker/$projectFile" $projectPath'));
  const shUninstall = block(sh, 'if [[ "${uninstall}" == "1" ]]; then', "    exit 0\n");
  const psUninstall = block(ps, "if ($uninstallMode) {", "            return\n");
  // ps1 -NoProject: its block only clears the folder setting (the folder isn't resolved or opened there). Only that block
  // is read, not the code -NoProject runs after it.
  const psNoProject = block(ps, "        if ($NoProject) {\n", "        } elseif ($Project) {");
  // ps1 -Uninstall: the stored folder is read only to be named in the log line, and the only file operation PS_FILE_OPS
  // finds there is the delete of a project file in the install folder. Another of those operations, or another use of
  // the stored folder's variable ($hadProject), fails this.
  // Residual: a static tripwire, not a proof. It misses a call PS_FILE_OPS doesn't list (an alias such as del or rm,
  // [System.IO.*], a redirection) on a path read some other way. No run of the ps1 checks it yet, and ps1 refuses
  // -Project on every host for now.
  const PS_FILE_OPS = /Remove-Item|Rename-Item|Move-Item|Copy-Item|New-Item|Set-Content|Add-Content|Clear-Content|Out-File|\[IO\.(File|Directory|FileInfo|DirectoryInfo)\]::(Delete|Move|Copy|Create|Write|Append|Replace|Open)/g;
  const psUninstallOps = psUninstall.match(PS_FILE_OPS) ?? [];
  const psFolderLeft =
    psNoProject.trim() === "if ($NoProject) {\n            $S.ProjectDir = ''" &&
    psUninstallOps.length === 1 && psUninstall.includes("[IO.File]::Delete($projectPath)") &&
    psUninstall.includes("$projectPath = [IO.Path]::Combine($S.InstallDir, $projectFile)") &&
    (psUninstall.match(/\$hadProject/g) ?? []).length === 3 &&
    psUninstall.includes("$hadProject = Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR'") &&
    psUninstall.includes('if ($hadProject) { Write-InstallLog "The project folder\'s approval is removed ($hadProject itself is untouched)');
  add("both uninstalls remove the project files and the six keys, never the folder", FILES.every((file) => shUninstall.includes(file) && psUninstall.includes(file)) && APPROVAL_KEYS.every((key) => shUninstall.includes(`env_unset "\${ENV_FILE}" ${key}`) && psUninstall.includes(`'${key}'`)) && !/rm -rf[^\n]*PROJECT/.test(shUninstall) && psFolderLeft);
  add("both settle the folder before anything is written", order(sh, ['check_project_dir "${arg_project}"', "make_install_dir\n", 'env_set "${ENV_FILE}" MINDSTONE_PROJECT_DIR']) && order(ps, ["Resolve-ProjectDir \"-Project $Project\" $Project", "Initialize-InstallDir", "Write-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR' $S.ProjectDir"]));
  add("neither reads a shell variable for the folder", !/\$\{?MINDSTONE_PROJECT_DIR:-/.test(sh.split("main() {")[1] ?? "") && !ps.includes("$env:MINDSTONE_PROJECT_DIR"));
  add("both tell the Compose project name from the folder in their help", sh.includes("with MINDSTONE_PROJECT below, the Docker Compose project name") && sh.includes("It isn't the project folder: only --project sets that") && ps.includes("to be confused with MINDSTONE_PROJECT below, the Compose project name") && ps.includes("It isn't the project folder: only -Project sets that"));
  return results;
}

let failed = 0;
for (const { name, ok } of checks(SH, PS)) {
  console.log(`${ok ? "ok" : "FAIL"} ${name}`);
  if (!ok) failed += 1;
}

if (process.argv.includes("--selftest")) {
  // Each broken copy must fail the check named for it (by its start), or the check can't fail.
  const breaks = [
    ["ps", "a reason reworded", (s) => s.replace("'it has no .git: run git init there first'", "'it has no git folder'"), "both say: it has no .git"],
    ["sh", "a reason reworded in the sh", (s) => s.replace("it is inside a hidden folder of ${shown}", "it is in a hidden folder of ${shown}"), "both say: it is inside a hidden folder"],
    ["ps", "the refusal for now removed", (s) => s.replace("        if ($Project) { Exit-Install $ProjectNotYet }\n", ""), "ps1: -Project is refused on every host for now"],
    ["ps", "the refusal for now moved after the install folder", (s) => s.replace("        if ($Project) { Exit-Install $ProjectNotYet }\n", "").replace("        $checked = Resolve-InstallDir $given\n", "        $checked = Resolve-InstallDir $given\n        if ($Project) { Exit-Install $ProjectNotYet }\n"), "ps1: the refusal for now comes right after -Help"],
    ["ps", "the refusal message reworded", (s) => s.replace(NOT_YET, "A project folder is In progress on Windows."), "ps1: -Project is refused on every host for now"],
    ["ps", "UNC accepted", (s) => s.replace("if ($p.StartsWith('\\\\')) { return 'it is a network folder (a UNC path)", "if ($false) { return 'it is a network folder (a UNC path)"), "ps1: UNC paths are refused"],
    ["ps", "drive root accepted", (s) => s.replace("return \"it is a drive's root\"", "return ''"), "ps1: a drive's root is refused"],
    ["ps", "ProgramData not compared", (s) => s.replace("@('SystemRoot', 'ProgramFiles', 'ProgramData')", "@('SystemRoot', 'ProgramFiles')"), "ps1: the system folders come from"],
    ["ps", "AppData not refused", (s) => s.replace("Test-ProjectRuleInside $p ($homeDir + '\\AppData')", "$false"), "ps1: %USERPROFILE%\\AppData is refused"],
    ["ps", "case-sensitive compare", (s) => s.replace("return $p.StartsWith($r.TrimEnd('\\') + '\\', [StringComparison]::OrdinalIgnoreCase)", "return $p.StartsWith($r.TrimEnd('\\') + '\\', [StringComparison]::Ordinal)").replace("if ([string]::Equals($p, $r, [StringComparison]::OrdinalIgnoreCase)) { return $true }", "if ([string]::Equals($p, $r, [StringComparison]::Ordinal)) { return $true }"), "ps1: paths compare without case"],
    ["ps", "the workspaces exception widened to data\\", (s) => s.replace("$workspaces = $install + '\\data\\workspaces\\'", "$workspaces = $install + '\\data\\'"), "ps1: only strictly inside"],
    ["ps", "Administrators refused", (s) => s.replace("if ($OwnerSid -eq 'S-1-5-18') { return 'it is owned by SYSTEM' }", "if ($OwnerSid -eq 'S-1-5-18' -or $OwnerSid -eq 'S-1-5-32-544') { return 'it is owned by SYSTEM' }"), "ps1: SYSTEM and TrustedInstaller owners are refused"],
    ["ps", "TrustedInstaller allowed", (s) => s.replace("if ($OwnerSid -eq 'S-1-5-80-956008885-3425545058-1171148430-3159345312-2210911818')", "if ($false)"), "ps1: SYSTEM and TrustedInstaller owners are refused"],
    ["ps", "off Windows not refused", (s) => s.replace("if (-not $OnWindows) { Stop-Project $Given 'use install-stack.sh", "if ($false) { Stop-Project $Given 'use install-stack.sh"), "ps1: off Windows"],
    ["ps", "a key reaches Compose from the session", (s) => s.replace("|MINDSTONE_SANDBOX_UID|", "|"), "both keep every new key"],
    ["sh", "a key reaches Compose from the shell", (s) => s.replace("MINDSTONE_PROJECT_DIR | MINDSTONE_SANDBOX_UID |", "MINDSTONE_PROJECT_DIR |"), "both keep every new key"],
    ["ps", "the project file before the override", (s) => s.replace("        if ([IO.File]::Exists($override)) { $all += @('-f', $override) }\n        # The project folder (#613) last", "        # The project folder (#613) last").replace("            if ([IO.File]::Exists($projectPath)) { $all += @('-f', $projectPath) }\n        }\n", "            if ([IO.File]::Exists($projectPath)) { $all += @('-f', $projectPath) }\n        }\n        if ([IO.File]::Exists($override)) { $all += @('-f', $override) }\n"), "both put the project files last"],
    ["ps", "the project files not rolled back", (s) => s.replace("$RollbackFiles += @('compose.project.yml', 'compose.project-caseless.yml')", "$RollbackFiles += @()"), "both roll back and list"],
    ["ps", "the caseless key never cleared", (s) => s.replace("if ($S.ProjectCaseless) { Write-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_CASELESS' '1' } else { Clear-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_CASELESS' }", "if ($S.ProjectCaseless) { Write-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_CASEL' '1' }").replace("@('MINDSTONE_PROJECT_DIR', 'MINDSTONE_SANDBOX_UID', 'MINDSTONE_SANDBOX_GID', 'MINDSTONE_PROJECT_CASELESS')) { Clear-EnvValue $S.EnvFile $key }\n        }", "@('MINDSTONE_PROJECT_DIR', 'MINDSTONE_SANDBOX_UID', 'MINDSTONE_SANDBOX_GID')) { Clear-EnvValue $S.EnvFile $key }\n        }").replaceAll("'MINDSTONE_PROJECT_CASELESS'", "'X'"), "both write and clear"],
    ["sh", "uninstall leaves the keys", (s) => s.replace('    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_CASELESS\n    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID\n    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_AGENT\n    # Per-agent sandboxes go too', '    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_AGENT\n    # Per-agent sandboxes go too'), "both uninstalls remove"],
    ["ps", "the folder settled after the install folder is made", (s) => s.replace("            Resolve-ProjectDir \"-Project $Project\" $Project\n", "            $deferred = $true\n").replace("        Initialize-InstallDir\n", "        Initialize-InstallDir\n        if ($Project) { Resolve-ProjectDir \"-Project $Project\" $Project }\n"), "both settle the folder"],
    ["ps", "a session variable read for the folder", (s) => s.replace("        if ($NoProject) {\n", "        if (-not $Project) { $Project = $env:MINDSTONE_PROJECT_DIR }\n        if ($NoProject) {\n"), "neither reads a shell variable"],
    ["ps", "a stored folder not refused", (s) => s.replace("        if (-not $uninstallMode -and -not $NoProject -and (Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR')) {", "        if ($false) {"), "ps1: a MINDSTONE_PROJECT_DIR already in .env"],
    ["ps", "a stored folder refused only after the requirements", (s) => s.replace("        if (-not $uninstallMode -and -not $NoProject -and (Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR')) {\n            Exit-Install \"$ProjectNotYet MINDSTONE_PROJECT_DIR is set in $($S.EnvFile): run with -NoProject to remove it.\"\n        }\n", "").replace("        # Settings: a parameter, else", "        if (Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR') { Exit-Install \"$ProjectNotYet MINDSTONE_PROJECT_DIR is set in $($S.EnvFile): run with -NoProject to remove it.\" }\n        # Settings: a parameter, else"), "ps1: a MINDSTONE_PROJECT_DIR already in .env"],
    ["ps", "spaces at a part's ends accepted", (s) => s.replace("foreach ($part in $p.Split('\\')) { if ($part -ne $part.Trim(' ')) {", "foreach ($part in @()) { if ($part -ne $part.Trim(' ')) {"), "both refuse a part of the path that starts or ends"],
    ["sh", "spaces at a part's ends accepted in the sh", (s) => s.replace('  [[ "${dir}/" != *"/ "* && "${dir}/" != *" /"* ]] || project_refuse', '  true || project_refuse'), "both refuse a part of the path that starts or ends"],
    ["ps", "the engine not checked", (s) => s.replace("        $why = Get-ProjectEngineRefusal $securityText $endpoint\n", ""), "both refuse rootless, userns"],
    ["ps", "any endpoint taken as local", (s) => s.replace("-notmatch '\\A(npipe|unix)://'", "-notmatch '://'"), "both refuse rootless, userns"],
    ["ps", "a .GIT of its own taken for caseless", (s) => s.replace("return ($entries.Count -eq 1)", "return $true"), "both take a folder as case-insensitive"],
    ["readme", "the README says In progress instead", (s) => s.replace(`\`-Project\` is refused on every host for now, with "${NOT_YET}"`, "`-Project` is In progress"), "README: says what -Project says"],
    ["sh", "the help no longer tells the names apart", (s) => s.replace("It isn't the project folder: only --project sets that", "the Compose project"), "both tell the Compose project name"],
  ];
  for (const [which, what, transform, expected] of breaks) {
    const sh = which === "sh" ? transform(SH) : SH;
    const ps = which === "ps" ? transform(PS) : PS;
    const readme = which === "readme" ? transform(README) : README;
    if (sh === SH && ps === PS && readme === README) {
      console.log(`FAIL selftest: "${what}" changed nothing (its text isn't in the ${which})`);
      failed += 1;
      continue;
    }
    const broken = checks(sh, ps, readme).filter((result) => !result.ok).map((result) => result.name);
    const named = broken.some((name) => name.startsWith(expected));
    console.log(`${named ? "ok" : "FAIL"} selftest: ${what} fails "${named ? broken.find((name) => name.startsWith(expected)) : expected}"`);
    if (!named) failed += 1;
  }
}

if (failed > 0) {
  console.log(`${failed} parity check(s) failed.`);
  process.exit(1);
}
console.log("Install project parity check passed.");
