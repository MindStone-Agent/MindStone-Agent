# install-stack.ps1's project folder rules (#613), run with Windows-shaped paths on any PowerShell (pwsh on Linux or
# macOS included): the path rules, the owner rule, the Godot version, the refusal of -Project on every host for now,
# and -Project's refusal off Windows once that is lifted. The functions are read out of install-stack.ps1 with
# PowerShell's own parser (which also shows the whole file parses), so what runs here is the installer's code.
#   pwsh -NoProfile -File scripts/test-install-project-rules.ps1
# Prints "ok:" and "FAIL:" lines; exit 1 when one fails. Ends with "Install project rules test passed." only when it
# reached its end.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Output "ok: $Name" } else { Write-Output "FAIL: $Name$(if ($Detail) { " ($Detail)" })"; $script:failed++ }
}

$ps1 = Join-Path (Join-Path $PSScriptRoot '..') 'install-stack.ps1'
if ($env:INSTALLER_PS1) { $ps1 = $env:INSTALLER_PS1 }
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ps1, [ref]$tokens, [ref]$errors)
Check 'install-stack.ps1 parses with no errors' ($errors.Count -eq 0) (($errors | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
$defs = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
foreach ($name in @('ConvertTo-ProjectRulePath', 'Test-ProjectRuleInside', 'Get-ProjectPathRefusal', 'Get-ProjectOwnerRefusal', 'Get-ProjectEngineRefusal', 'Test-ProjectCaseless', 'Test-ProjectSubmodules', 'Test-GodotVersion', 'Resolve-ProjectDir', 'Exit-Install', 'Install-MindStoneStack')) {
    $def = $defs | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if ($null -eq $def) { Check "install-stack.ps1 defines $name" $false; continue }
    . ([scriptblock]::Create($def.Extent.Text))
}

# --- The path rules ---------------------------------------------------------------------------------------------------
$context = @{
    SystemRoot = 'C:\Windows'
    ProgramFiles = @('C:\Program Files', 'C:\Program Files (x86)', 'C:\Program Files')
    ProgramData = 'C:\ProgramData'
    Home = 'C:\Users\Dev'
    InstallDir = 'C:\Users\Dev\.mindstone-stack'
}
function Refusal([string]$Path) { return Get-ProjectPathRefusal $Path $context }
$allowed = @(
    'C:\Users\Dev\games\space',
    'C:/Users/Dev/games/space',
    'C:\Users\Dev\games\space\',
    'D:\work\game',
    'C:\Users\Dev\.mindstone-stack\data\workspaces\game',
    'c:\users\dev\.MINDSTONE-STACK\Data\Workspaces\game',
    'C:\Users\Dev\Documents\My Game',
    'C:\Users\Dev\AppDataBackup\game',
    'C:\Windows2\game',
    'C:\Users\Dev2\game'
)
foreach ($path in $allowed) { $why = Refusal $path; Check "allowed: $path" ($why -eq '') $why }
$refused = @(
    @('\\server\share\game', 'it is a network folder (a UNC path)'),
    @('//server/share/game', 'it is a network folder (a UNC path)'),
    @('C:game', 'it is not a path on a drive of this computer'),
    @('C:\', "it is a drive's root"),
    @('D:/', "it is a drive's root"),
    @('C:\Users\Dev\game#1', 'the path may hold only letters, digits, spaces and . _ / @ + -'),
    @('C:\Users\Dev\game ', "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space"),
    @('C:\Users\Dev\ lead\game', "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space"),
    @('D:\work\mid \game', "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space"),
    @("C:\Users\Dev\g$([char]0x00E4)me", 'the path may hold only letters, digits, spaces and . _ / @ + -'),
    @('C:\Windows', 'it is a system folder (C:\Windows), or inside one'),
    @('c:\windows\system32\x', 'it is a system folder (C:\Windows), or inside one'),
    @('C:\Program Files\Game', 'it is a system folder (C:\Program Files), or inside one'),
    @('C:\PROGRAM FILES (X86)\Game', 'it is a system folder (C:\Program Files (x86)), or inside one'),
    @('C:\ProgramData\Game', 'it is a system folder (C:\ProgramData), or inside one'),
    @('C:\Users\Dev', 'it is a home folder (C:\Users\Dev), or contains one; use a folder of its own, such as C:\Users\Dev\projects\my-game'),
    @('c:\users\dev\', 'it is a home folder (C:\Users\Dev), or contains one; use a folder of its own, such as C:\Users\Dev\projects\my-game'),
    @('C:\Users', 'it is a home folder (C:\Users\Dev), or contains one; use a folder of its own, such as C:\Users\Dev\projects\my-game'),
    @('C:\Users\Dev\.ssh\keys', "it is inside a hidden folder of C:\Users\Dev (one whose name starts with .); use a folder that isn't hidden, such as C:\Users\Dev\projects\my-game"),
    @('C:\Users\Dev\.config', "it is inside a hidden folder of C:\Users\Dev (one whose name starts with .); use a folder that isn't hidden, such as C:\Users\Dev\projects\my-game"),
    @('C:\Users\Dev\.other\data\workspaces\game', "it is inside a hidden folder of C:\Users\Dev (one whose name starts with .); use a folder that isn't hidden, such as C:\Users\Dev\projects\my-game"),
    @('C:\Users\Dev\AppData', 'it is C:\Users\Dev\AppData, or inside it; use a folder outside it, such as C:\Users\Dev\projects\my-game'),
    @('C:\Users\Dev\appdata\Local\Game', 'it is C:\Users\Dev\AppData, or inside it; use a folder outside it, such as C:\Users\Dev\projects\my-game'),
    @('C:\Users\Dev\.mindstone-stack', "it is inside a hidden folder of C:\Users\Dev (one whose name starts with .); use a folder that isn't hidden, such as C:\Users\Dev\projects\my-game"),
    @('C:\Users\Dev\.mindstone-stack\data\workspaces', "it is inside a hidden folder of C:\Users\Dev (one whose name starts with .); use a folder that isn't hidden, such as C:\Users\Dev\projects\my-game")
)
foreach ($case in $refused) { $why = Refusal $case[0]; Check "refused: $($case[0]): $($case[1])" ($why -eq $case[1]) $why }
# An install folder outside the home: its own relations, without the hidden-folder rule in the way.
$context.InstallDir = 'D:\stack'
$installCases = @(
    @('D:\stack', 'it is the install folder (D:\stack), or contains it; use a folder outside the install folder'),
    @('d:\STACK', 'it is the install folder (D:\stack), or contains it; use a folder outside the install folder'),
    @('D:\stack\updater', 'it is inside the install folder (D:\stack); use a folder outside it, or one inside its data\workspaces\'),
    @('D:\stack\data', 'it is inside the install folder (D:\stack); use a folder outside it, or one inside its data\workspaces\'),
    @('D:\stack\data\workspaces', 'it is inside the install folder (D:\stack); use a folder outside it, or one inside its data\workspaces\'),
    @('D:\stack\data\workspaces2\game', 'it is inside the install folder (D:\stack); use a folder outside it, or one inside its data\workspaces\'),
    @('D:\', "it is a drive's root")
)
foreach ($case in $installCases) { $why = Refusal $case[0]; Check "refused: $($case[0]): $($case[1])" ($why -eq $case[1]) $why }
$why = Refusal 'D:\stack\data\workspaces\game'
Check 'allowed: strictly inside the install folder''s data\workspaces\' ($why -eq '') $why
$context.InstallDir = 'D:\work'
$why = Refusal 'D:\'
Check 'refused: a folder that contains the install folder (a drive root says so first)' ($why -eq "it is a drive's root") $why
$why = Get-ProjectPathRefusal 'D:\' @{ InstallDir = 'D:\work\stack' }
Check 'refused: the order is install-stack.sh''s (characters, then the root)' ($why -eq "it is a drive's root") $why
$why = Get-ProjectPathRefusal 'D:\work' @{ InstallDir = 'D:\work\stack' }
Check 'refused: a folder that contains the install folder' ($why -eq 'it is the install folder (D:\work\stack), or contains it; use a folder outside the install folder') $why

# --- The owner rule ---------------------------------------------------------------------------------------------------
Check 'owner: SYSTEM is refused' ((Get-ProjectOwnerRefusal 'S-1-5-18') -eq 'it is owned by SYSTEM')
Check 'owner: TrustedInstaller is refused' ((Get-ProjectOwnerRefusal 'S-1-5-80-956008885-3425545058-1171148430-3159345312-2210911818') -eq 'it is owned by TrustedInstaller')
Check 'owner: the Administrators group is allowed' ((Get-ProjectOwnerRefusal 'S-1-5-32-544') -eq '')
Check 'owner: a person''s account is allowed' ((Get-ProjectOwnerRefusal 'S-1-5-21-1004336348-1177238915-682003330-1001') -eq '')
Check 'owner: an owner that can''t be read is refused' ((Get-ProjectOwnerRefusal '') -eq "its owner can't be read")

# --- The engine, as install-stack.sh refuses it ----------------------------------------------------------------------
$sec = '["name=seccomp,profile=unconfined","name=cgroupns"]'
Check 'engine: Docker Desktop on this machine is allowed' ((Get-ProjectEngineRefusal $sec 'npipe:////./pipe/dockerDesktopLinuxEngine') -eq '')
Check 'engine: a unix socket is allowed' ((Get-ProjectEngineRefusal $sec 'unix:///var/run/docker.sock') -eq '')
Check 'engine: rootless is refused' ((Get-ProjectEngineRefusal '["name=rootless"]' 'unix:///run/user/1000/docker.sock') -eq "rootless Docker isn't supported with a project folder yet")
Check 'engine: userns-remap is refused' ((Get-ProjectEngineRefusal '["name=userns"]' 'npipe:////./pipe/docker_engine').StartsWith('Docker remaps user ids (userns-remap)'))
Check 'engine: a remote engine is refused' ((Get-ProjectEngineRefusal $sec 'tcp://10.0.0.5:2376') -eq "Docker runs on another machine (tcp://10.0.0.5:2376), where this path isn't this folder")
Check 'engine: an ssh engine is refused' ((Get-ProjectEngineRefusal $sec 'ssh://dev@host1').StartsWith('Docker runs on another machine (ssh://dev@host1)'))
Check 'engine: an engine that can''t be described is refused' ((Get-ProjectEngineRefusal '' 'npipe:////./pipe/docker_engine').StartsWith("Docker's engine couldn't be described"))
Check 'engine: an endpoint that can''t be read is refused' ((Get-ProjectEngineRefusal $sec '') -eq "Docker's endpoint couldn't be read (docker context inspect failed)")

# --- Submodules, from the repository's files -------------------------------------------------------------------------
foreach ($marker in @('gitmodules', 'config', 'modules', 'none')) {
    $repo = Join-Path ([IO.Path]::GetTempPath()) ("msa-project-sub-" + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory((Join-Path $repo '.git'))
    [IO.File]::WriteAllText((Join-Path (Join-Path $repo '.git') 'config'), "[core]`n`tbare = false`n")
    switch ($marker) {
        'gitmodules' { [IO.File]::WriteAllText((Join-Path $repo '.gitmodules'), "[submodule `"lib`"]`n`tpath = lib`n") }
        'config' { [IO.File]::AppendAllText((Join-Path (Join-Path $repo '.git') 'config'), "[submodule `"lib`"]`n`tactive = true`n") }
        'modules' { [void][IO.Directory]::CreateDirectory((Join-Path (Join-Path $repo '.git') 'modules')) }
    }
    Check "submodules: $marker" ((Test-ProjectSubmodules $repo) -eq ($marker -ne 'none'))
    [IO.Directory]::Delete($repo, $true)
}

# --- The case-insensitive probe: .GIT must be the folder's own .git ---------------------------------------------------
$probe = Join-Path ([IO.Path]::GetTempPath()) ("msa-project-rules-" + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $probe '.git'))
$sensitive = -not [IO.Directory]::Exists((Join-Path $probe '.GIT'))
Check 'caseless: on a folder where .GIT is not .git, no' (-not (Test-ProjectCaseless $probe))
if ($sensitive) {
    [void][IO.Directory]::CreateDirectory((Join-Path $probe '.GIT'))
    Check 'caseless: a folder with its own .git and a separate .GIT (case-sensitive) is not caseless' (-not (Test-ProjectCaseless $probe))
} else {
    Check 'caseless: a case-insensitive folder is caseless' (Test-ProjectCaseless $probe)
}
[IO.Directory]::Delete($probe, $true)

# --- The Godot version ------------------------------------------------------------------------------------------------
foreach ($good in @('4.8', '4.8.1', '10.0', '4.10.12')) { Check "Godot: $good is a version" (Test-GodotVersion $good) }
foreach ($bad in @('4.8-stable', 'v4.8', '4', '4.8.1.2', "4.8`n", ' 4.8', '4.x', '4.8;id', '')) { Check "Godot: '$($bad.Replace("`n", '\n'))' is not" (-not (Test-GodotVersion $bad)) }

# --- -Project refused on every host, for now --------------------------------------------------------------------------
# The installer prints its error on the host (the information stream) and then stops with a general one: both are read.
function Invoke-Installer([hashtable]$Arguments) {
    $printed = & { try { Install-MindStoneStack @Arguments -EndOfScript 'yes'; 'NOT STOPPED' } catch { "STOPPED: $($_.Exception.Message)" } } 6>&1 2>&1 | Out-String
    return $printed
}
$notYet = "A project folder isn't supported on Windows yet; it needs its Windows test first."
foreach ($run in @(
    @{ Project = 'C:\Users\Dev\game' },
    @{ Project = '/home/dev/game' },
    @{ Project = 'C:\Users\Dev\game'; NoProject = $true },
    @{ Project = 'C:\Users\Dev\game'; Uninstall = $true },
    @{ Project = 'C:\Users\Dev\game'; WithGodot = '4.8' }
)) {
    $printed = Invoke-Installer $run
    Check "-Project ($(($run.Keys | Sort-Object) -join ', ')) is refused with the not-yet message, and stops" ($printed.Contains("[MindStone install error] $notYet") -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
}
# A project folder already in .env (a hand edit, a copied install folder) is refused the same way.
$stored = Join-Path ([IO.Path]::GetTempPath()) ("msa-project-stored-" + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stored)
[IO.File]::WriteAllText((Join-Path $stored '.mindstone-stack'), "marker`n")
[IO.File]::WriteAllText((Join-Path $stored '.env'), "COMPOSE_PROJECT_NAME=msatest`nMINDSTONE_PROJECT_DIR=C:/Users/Dev/game`n")
$before = [IO.File]::ReadAllText((Join-Path $stored '.env'))
$printed = Invoke-Installer @{ Dir = $stored }
Check 'a stored MINDSTONE_PROJECT_DIR is refused with the not-yet message, naming -NoProject, and stops' ($printed.Contains("[MindStone install error] $notYet MINDSTONE_PROJECT_DIR is set in") -and $printed.Contains('run with -NoProject to remove it.') -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
Check 'and .env is left as it was' ([IO.File]::ReadAllText((Join-Path $stored '.env')) -eq $before)
[IO.Directory]::Delete($stored, $true)
$printed = Invoke-Installer @{ WithGodot = 'v4.8' }
Check '-WithGodot v4.8 is refused before anything else' ($printed.Contains('-WithGodot v4.8: not a Godot version; give it as 4.8 or 4.8.1. Nothing was changed.') -and $printed.Contains('STOPPED:')) $printed
$printed = Invoke-Installer @{ WithGodot = '4.8'; WithoutGodot = $true }
Check '-WithGodot with -WithoutGodot is refused' ($printed.Contains("-WithGodot and -WithoutGodot can't be combined.") -and $printed.Contains('STOPPED:')) $printed

# --- Once that refusal is lifted: off Windows, -Project points to install-stack.sh -------------------------------
$S = @{ RollbackArmed = $false }
$OnWindows = $false
$message = ''
try { Resolve-ProjectDir '-Project /home/dev/game' '/home/dev/game' } catch { $message = $_.Exception.Message }
Check 'off Windows, Resolve-ProjectDir refuses, pointing to install-stack.sh' ($message -eq 'Refusing -Project /home/dev/game (/home/dev/game): use install-stack.sh on macOS and Linux, which checks a folder against their rules. Nothing was changed.') $message

if ($failed -gt 0) { Write-Output "$failed check(s) failed."; exit 1 }
Write-Output 'Install project rules test passed.'
