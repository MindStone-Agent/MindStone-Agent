# install-stack.ps1's project folder rules (#613), run with Windows-shaped paths on any PowerShell (pwsh on Linux or
# macOS included): the path rules, the owner rule, the refusal of -Project on every host for now,
# and -Project's refusal off Windows once that is lifted. Then its per-agent sandbox rules (#396, S5b2): it never sets
# them up, so its flags are refused with the host's reason, a folder install-stack.sh set up with them is refused, and it
# records the engine verdict as refused. The functions are read out of install-stack.ps1 with PowerShell's own parser
# (which also shows the whole file parses), so what runs here is the installer's code. No row reaches docker.
#   pwsh -NoProfile -File scripts/test-install-project-rules.ps1
#   INSTALLER_PS1=<a copy> runs it on that copy (scripts/smoke-install-agent-sandboxes-ps1-mutation.sh does).
# Prints "ok:" and "FAIL:" lines. Ends with "N check(s) failed." (exit 1) when one fails, or "Install project rules test
# passed: N checks." when none did, and only when it reached its end.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$failed = 0
$checks = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    $script:checks++
    if ($Ok) { Write-Output "ok: $Name" } else { Write-Output "FAIL: $Name$(if ($Detail) { " ($Detail)" })"; $script:failed++ }
}

$ps1 = Join-Path (Join-Path $PSScriptRoot '..') 'install-stack.ps1'
if ($env:INSTALLER_PS1) { $ps1 = $env:INSTALLER_PS1 }
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ps1, [ref]$tokens, [ref]$errors)
Check 'install-stack.ps1 parses with no errors' ($errors.Count -eq 0) (($errors | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
$defs = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
foreach ($name in @('ConvertTo-ProjectRulePath', 'Test-ProjectRuleInside', 'Get-ProjectPathRefusal', 'Get-ProjectOwnerRefusal', 'Get-ProjectEngineRefusal', 'Test-ProjectCaseless', 'Test-ProjectSubmodules', 'Resolve-ProjectDir', 'Exit-Install', 'Install-MindStoneStack')) {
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
    @('\\server\share\game', 'it is a network folder (a UNC path), which Docker Desktop shares unreliably'),
    @('//server/share/game', 'it is a network folder (a UNC path), which Docker Desktop shares unreliably'),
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
    # Parentheses aren't in the character rule, which is checked first: a folder under Program Files (x86) is refused
    # for them before the system-folder rule is reached.
    @('C:\PROGRAM FILES (X86)\Game', 'the path may hold only letters, digits, spaces and . _ / @ + -'),
    @('C:\PROGRAM FILES\Game', 'it is a system folder (C:\Program Files), or inside one'),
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
if ($sensitive) {
    Check 'caseless: on a folder where .GIT is not .git, no' (-not (Test-ProjectCaseless $probe))
    [void][IO.Directory]::CreateDirectory((Join-Path $probe '.GIT'))
    Check 'caseless: a folder with its own .git and a separate .GIT (case-sensitive) is not caseless' (-not (Test-ProjectCaseless $probe))
} else {
    Check 'caseless: a case-insensitive folder is caseless' (Test-ProjectCaseless $probe)
}
[IO.Directory]::Delete($probe, $true)

# --- -Project refused on every host, for now --------------------------------------------------------------------------
# The installer prints its error on the host (the information stream) and then stops with a general one: both are read.
# It writes "[MindStone install error] " and the message with two Write-Host calls (install-stack.ps1, Install-MindStoneStack's
# catch), which come back as two records, each on a line of its own, and a long message wraps at the session's width: the
# output is read wide and its whitespace collapsed to single spaces, so the checks read it as one line.
function Invoke-Installer([hashtable]$Arguments) {
    $printed = & { try { Install-MindStoneStack @Arguments -EndOfScript 'yes'; 'NOT STOPPED' } catch { "STOPPED: $($_.Exception.Message)" } } 6>&1 2>&1 | Out-String -Width 4096
    return ($printed -replace '\s+', ' ')
}
$notYet = "A project folder isn't supported on Windows yet; it needs its Windows test first."
foreach ($run in @(
    @{ Project = 'C:\Users\Dev\game' },
    @{ Project = '/home/dev/game' },
    @{ Project = 'C:\Users\Dev\game'; NoProject = $true },
    @{ Project = 'C:\Users\Dev\game'; Uninstall = $true }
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

# --- Once that refusal is lifted: off Windows, -Project points to install-stack.sh -------------------------------
$S = @{ RollbackArmed = $false }
$OnWindows = $false
$message = ''
try { Resolve-ProjectDir '-Project /home/dev/game' '/home/dev/game' } catch { $message = $_.Exception.Message }
Check 'off Windows, Resolve-ProjectDir refuses, pointing to install-stack.sh' ($message -eq 'Refusing -Project /home/dev/game (/home/dev/game): use install-stack.sh on macOS and Linux, which checks a folder against their rules. Nothing was changed.') $message

# --- Per-agent sandboxes (#396, S5b2): install-stack.ps1 never sets them up ------------------------------------------
# Plan 2.25 part 5: the flags' refusals (by host), C8b's refusal of a folder install-stack.sh set up with them, the
# fallback line, the verdict keys, the two clear lists and the Compose pattern. The functions and constants come from the
# parsed installer. Every installer run here names a temp folder whose .env holds a stored MINDSTONE_PROJECT_DIR and that
# has no compose.yml, so a run that gets past the rule under test (a broken copy, in the mutation check) stops at the
# stored-project refusal or at the missing compose.yml, before docker is looked up. The fallback line, the verdict keys
# and the clear lists are reached through their own code (a function, or the clear loop read out of the installer),
# since the runs that reach them also reach docker. Each row catches its own errors and reports them as its FAIL.
$installerDef = $defs | Where-Object { $_.Name -eq 'Install-MindStoneStack' } | Select-Object -First 1
foreach ($name in @('Read-EnvLine', 'Get-EnvValue', 'Write-EnvValue', 'Clear-EnvValue', 'Write-FileAtomic', 'Get-Sha256Hex', 'Get-RandomHex', 'Write-InstallLog', 'Write-InstallWarning', 'Get-AgentSandboxesReason', 'Get-AgentSandboxesRefusal', 'Test-AgentSandboxesStored', 'ConvertTo-EnvSafe', 'Write-EngineVerdict', 'Show-AgentSandboxesFallback')) {
    $def = $defs | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if ($null -eq $def) { Check "install-stack.ps1 defines $name" $false; continue }
    try { . ([scriptblock]::Create($def.Extent.Text)) } catch { Check "install-stack.ps1's $name can be loaded" $false $_.Exception.Message }
}
# The installer's own constants, each from its assignment in Install-MindStoneStack (not from a nested function).
foreach ($name in @('AgentEngineUntested', 'AgentPs1NotHere', 'AgentSandboxesStored', 'EngineVerdictKeys', 'ComposeEnvPattern')) {
    $assign = $null
    if ($null -ne $installerDef) {
        $assign = $installerDef.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq "`$$name" }, $false) | Select-Object -First 1
    }
    if ($null -eq $assign) { Check "install-stack.ps1 sets `$$name" $false; continue }
    try { . ([scriptblock]::Create($assign.Extent.Text)) } catch { Check "install-stack.ps1's `$$name can be read" $false $_.Exception.Message }
}
# Write-FileAtomic restricts each file it writes with Protect-Path (chmod, or icacls on Windows); these temp files needn't
# be, and icacls isn't here when a row sets $OnWindows. Its encoding is the installer's.
function Protect-Path { param([string]$Path, [switch]$Directory) }
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false

# The texts, as plan 2.25 gives them (never read from the installer, so a copy that rewords one fails).
$untested = "per-agent sandboxes haven't been tested on this engine yet"
$ps1NotHere = "install-stack.ps1 doesn't set up per-agent sandboxes; on macOS and Linux install-stack.sh does"
$storedText = 'This folder was set up with per-agent sandboxes by install-stack.sh. Manage it with install-stack.sh, or remove them with install-stack.sh --no-agent-sandboxes.'
$comboText = "-Uninstall (or MINDSTONE_UNINSTALL=1) can't be combined with -AgentSandboxes, -NoAgentSandboxes or -ProjectAgent (this installer never sets up per-agent sandboxes)."
$nothingText = "[MindStone] -NoAgentSandboxes: per-agent sandboxes aren't set up here, so there is nothing to remove."
$hostReason = $ps1NotHere
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $hostReason = $untested }
$backstop = "COMPOSE_PROJECT_NAME=msatest`nMINDSTONE_PROJECT_DIR=C:/Users/Dev/game`n"

# Row NAME { ... @{ Ok = ...; Detail = ... } }: one Check, whatever the body does; an error is the row's FAIL.
function Row([string]$Name, [scriptblock]$Body) {
    $ok = $false
    $detail = ''
    try {
        $result = & $Body
        $ok = [bool]$result['Ok']
        $detail = [string]$result['Detail']
    } catch {
        $detail = "threw: $($_.Exception.Message)"
    }
    Check $Name $ok $detail
}
# A temp install folder: the marker, this .env, no compose.yml.
function New-AgentFolder([string]$EnvText) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("msa-agent-sandboxes-" + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir '.mindstone-stack'), "marker`n")
    [IO.File]::WriteAllText((Join-Path $dir '.env'), $EnvText)
    return $dir
}
# The installer on a new such folder, with MINDSTONE_UNINSTALL set for the run when asked: what it printed (as
# Invoke-Installer reads it) and whether .env is byte for byte as it was. The folder is removed.
function Invoke-AgentInstaller([string]$EnvText, [hashtable]$Arguments, [switch]$UninstallEnv) {
    $dir = New-AgentFolder $EnvText
    try {
        $given = $Arguments.Clone()
        $given['Dir'] = $dir
        if ($UninstallEnv) { $env:MINDSTONE_UNINSTALL = '1' }
        $printed = Invoke-Installer $given
        return @{ Printed = $printed; EnvSame = ([IO.File]::ReadAllText((Join-Path $dir '.env')) -ceq $EnvText) }
    } finally {
        if ($UninstallEnv) { Remove-Item Env:\MINDSTONE_UNINSTALL -ErrorAction SilentlyContinue }
        [IO.Directory]::Delete($dir, $true)
    }
}
function Test-Stopped([string]$Printed, [string]$Message) {
    return ($Printed.Contains("[MindStone install error] $Message") -and $Printed.Contains('STOPPED: The MindStone install stopped'))
}
# What a function wrote to the host (Write-Host), read as one line, as Invoke-Installer reads the installer's.
function Get-HostText([scriptblock]$Body) {
    $printed = & $Body 6>&1 | Out-String -Width 4096
    return ($printed -replace '\s+', ' ').Trim()
}
# An env file's keys and values.
function Read-EnvMap([string]$Path) {
    $map = @{}
    foreach ($line in [IO.File]::ReadAllLines($Path)) { $at = $line.IndexOf('='); if ($at -gt 0) { $map[$line.Substring(0, $at)] = $line.Substring($at + 1) } }
    return $map
}
$verdictKeys = @('MINDSTONE_ENGINE_CLASS', 'MINDSTONE_ENGINE_VERDICT', 'MINDSTONE_ENGINE_VERSION', 'MINDSTONE_ENGINE_API', 'MINDSTONE_ENGINE_LIMITS', 'MINDSTONE_ENGINE_SECCOMP', 'MINDSTONE_ENGINE_LSM', 'MINDSTONE_ENGINE_RECORDED_AT')
$keptText = "MINDSTONE_INSTALL_ID=0123456789abcdef0123456789abcdef`nMINDSTONE_DOCKER_SOCKET_GID=998`nMINDSTONE_GUARD_SOCKET_GID=10403`n"
$oldVerdict = "MINDSTONE_ENGINE_CLASS=native-linux`nMINDSTONE_ENGINE_VERDICT=accepted`nMINDSTONE_ENGINE_VERSION=27.3.1`nMINDSTONE_ENGINE_API=1.24-1.47`nMINDSTONE_ENGINE_LIMITS=memory=true`nMINDSTONE_ENGINE_SECCOMP=builtin`nMINDSTONE_ENGINE_LSM=apparmor`nMINDSTONE_ENGINE_RECORDED_AT=2020-01-01T00:00:00Z`n"
# The verdict Write-EngineVerdict writes over an old one, with $OnWindows as given: the keys afterwards, and whether the
# time is UTC, in install-stack.sh's format, and now.
function Get-WrittenVerdict([bool]$Windows) {
    $file = Join-Path ([IO.Path]::GetTempPath()) ("msa-agent-verdict-" + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($file, "COMPOSE_PROJECT_NAME=msatest`n$keptText$oldVerdict")
        $OnWindows = $Windows
        Write-EngineVerdict $file
        $map = Read-EnvMap $file
        $timeOk = $false
        if ($map.ContainsKey('MINDSTONE_ENGINE_RECORDED_AT') -and $map['MINDSTONE_ENGINE_RECORDED_AT'] -cmatch '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z') {
            $at = [DateTime]::ParseExact($map['MINDSTONE_ENGINE_RECORDED_AT'], "yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
            $timeOk = [Math]::Abs(([DateTime]::UtcNow - $at).TotalSeconds) -lt 120
        }
        $fiveGone = @($verdictKeys[2..6] | Where-Object { $map.ContainsKey($_) }).Count -eq 0
        $keptSame = $map['MINDSTONE_INSTALL_ID'] -ceq '0123456789abcdef0123456789abcdef' -and $map['MINDSTONE_DOCKER_SOCKET_GID'] -ceq '998' -and $map['MINDSTONE_GUARD_SOCKET_GID'] -ceq '10403'
        return @{ Map = $map; TimeOk = $timeOk; FiveGone = $fiveGone; KeptSame = $keptSame; Text = ([IO.File]::ReadAllText($file) -replace "`n", ' ') }
    } finally {
        if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    }
}
# The installer's loops that clear .env keys (Clear-EnvValue $S.EnvFile $key): those in -Uninstall's block, and the
# -NoProject one (the others, over the project keys).
function Get-ClearLoops {
    $uninstallIf = $installerDef.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -eq '$uninstallMode' -and $node.Clauses[0].Item2.Extent.Text.Contains('Clear-EnvValue $S.EnvFile $key') }, $true) | Select-Object -First 1
    $loops = @($installerDef.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Body.Extent.Text.Contains('Clear-EnvValue $S.EnvFile $key') }, $true))
    $inUninstall = @()
    $others = @()
    foreach ($loop in $loops) {
        if ($null -ne $uninstallIf -and $loop.Extent.StartOffset -ge $uninstallIf.Extent.StartOffset -and $loop.Extent.EndOffset -le $uninstallIf.Extent.EndOffset) { $inUninstall += $loop }
        elseif ($loop.Condition.Extent.Text.Contains("'MINDSTONE_PROJECT_DIR'")) { $others += $loop }
    }
    return @{ Uninstall = $inUninstall; NoProject = $others }
}
# Runs the loops given, as the installer's code, on an env file; returns its keys afterwards.
function Invoke-ClearLoops([object[]]$Loops, [string]$EnvText) {
    $file = Join-Path ([IO.Path]::GetTempPath()) ("msa-agent-clear-" + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($file, $EnvText)
        $S = @{ EnvFile = $file; RollbackArmed = $false }
        foreach ($loop in $Loops) { . ([scriptblock]::Create($loop.Extent.Text)) }
        return (Read-EnvMap $file)
    } finally {
        if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    }
}
$projectText = "MINDSTONE_PROJECT_DIR=/home/dev/game`nMINDSTONE_SANDBOX_UID=1000`nMINDSTONE_SANDBOX_GID=1000`nMINDSTONE_PROJECT_CASELESS=1`nMINDSTONE_PROJECT_ID=0123456789abcdef`nMINDSTONE_PROJECT_AGENT=helper`n"

# The host's reason, in both flags' refusals.
Row 'per-agent: on Windows the reason is the untested-engine text, in both flags'' refusals' {
    $OnWindows = $true
    $reason = Get-AgentSandboxesReason
    $a = Get-AgentSandboxesRefusal '-AgentSandboxes'
    $p = Get-AgentSandboxesRefusal '-ProjectAgent'
    @{ Ok = ($reason -ceq $untested -and $a -ceq "-AgentSandboxes: $untested. Nothing was changed." -and $p -ceq "-ProjectAgent: $untested. Nothing was changed."); Detail = "$reason | $a | $p" }
}
Row 'per-agent: off Windows the reason is C8a''s line, in both flags'' refusals' {
    $OnWindows = $false
    $reason = Get-AgentSandboxesReason
    $a = Get-AgentSandboxesRefusal '-AgentSandboxes'
    $p = Get-AgentSandboxesRefusal '-ProjectAgent'
    @{ Ok = ($reason -ceq $ps1NotHere -and $a -ceq "-AgentSandboxes: $ps1NotHere. Nothing was changed." -and $p -ceq "-ProjectAgent: $ps1NotHere. Nothing was changed."); Detail = "$reason | $a | $p" }
}
# The flags, through the installer on this host.
Row 'per-agent: -AgentSandboxes is refused here with this host''s reason, and .env is unchanged' {
    $run = Invoke-AgentInstaller $backstop @{ AgentSandboxes = $true }
    @{ Ok = ((Test-Stopped $run.Printed "-AgentSandboxes: $hostReason. Nothing was changed.") -and $run.EnvSame); Detail = $run.Printed }
}
Row 'per-agent: -ProjectAgent is refused here with this host''s reason, and .env is unchanged' {
    $run = Invoke-AgentInstaller $backstop @{ ProjectAgent = 'default' }
    @{ Ok = ((Test-Stopped $run.Printed "-ProjectAgent: $hostReason. Nothing was changed.") -and $run.EnvSame); Detail = $run.Printed }
}
Row 'per-agent: -AgentSandboxes, -NoAgentSandboxes and -ProjectAgent are each refused with -Uninstall' {
    $bad = @()
    foreach ($flags in @(@{ AgentSandboxes = $true }, @{ NoAgentSandboxes = $true }, @{ ProjectAgent = 'default' })) {
        $flags['Uninstall'] = $true
        $run = Invoke-AgentInstaller $backstop $flags
        if (-not ((Test-Stopped $run.Printed $comboText) -and $run.EnvSame)) { $bad += $run.Printed }
    }
    @{ Ok = ($bad.Count -eq 0); Detail = ($bad -join ' || ') }
}
Row 'per-agent: each of the three is refused with MINDSTONE_UNINSTALL=1 too' {
    $bad = @()
    foreach ($flags in @(@{ AgentSandboxes = $true }, @{ NoAgentSandboxes = $true }, @{ ProjectAgent = 'default' })) {
        $run = Invoke-AgentInstaller $backstop $flags -UninstallEnv
        if (-not ((Test-Stopped $run.Printed $comboText) -and $run.EnvSame)) { $bad += $run.Printed }
    }
    @{ Ok = ($bad.Count -eq 0); Detail = ($bad -join ' || ') }
}
# C8b: a folder install-stack.sh set up with per-agent sandboxes.
Row 'per-agent: C8b: MINDSTONE_AGENT_SANDBOXES=1 is refused with C8b''s text, before the stored-project refusal' {
    $run = Invoke-AgentInstaller "$($backstop)MINDSTONE_AGENT_SANDBOXES=1`n" @{}
    @{ Ok = ((Test-Stopped $run.Printed $storedText) -and -not $run.Printed.Contains($notYet) -and $run.EnvSame); Detail = $run.Printed }
}
Row 'per-agent: C8b: MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent is refused with C8b''s text' {
    $run = Invoke-AgentInstaller "$($backstop)MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent`n" @{}
    @{ Ok = ((Test-Stopped $run.Printed $storedText) -and $run.EnvSame); Detail = $run.Printed }
}
Row 'per-agent: a bare MINDSTONE_INSTALL_ID, or a fresh record of shared, isn''t C8b' {
    $run = Invoke-AgentInstaller "$($backstop)MINDSTONE_INSTALL_ID=0123456789abcdef0123456789abcdef`nMINDSTONE_AGENT_SANDBOXES_FRESH=shared`n" @{}
    @{ Ok = (-not $run.Printed.Contains($storedText) -and (Test-Stopped $run.Printed "$notYet MINDSTONE_PROJECT_DIR is set in") -and $run.EnvSame); Detail = $run.Printed }
}
Row 'per-agent: C8c: -NoAgentSandboxes with the key set is refused with C8b''s text' {
    $run = Invoke-AgentInstaller "$($backstop)MINDSTONE_AGENT_SANDBOXES=1`n" @{ NoAgentSandboxes = $true }
    @{ Ok = ((Test-Stopped $run.Printed $storedText) -and -not $run.Printed.Contains($nothingText) -and $run.EnvSame); Detail = $run.Printed }
}
Row 'per-agent: C8c: -Uninstall and MINDSTONE_UNINSTALL=1 with the key set are refused with C8b''s text' {
    $flag = Invoke-AgentInstaller "$($backstop)MINDSTONE_AGENT_SANDBOXES=1`n" @{ Uninstall = $true }
    $envRun = Invoke-AgentInstaller "$($backstop)MINDSTONE_AGENT_SANDBOXES_FRESH=per-agent`n" @{} -UninstallEnv
    @{ Ok = ((Test-Stopped $flag.Printed $storedText) -and $flag.EnvSame -and (Test-Stopped $envRun.Printed $storedText) -and $envRun.EnvSame); Detail = "$($flag.Printed) || $($envRun.Printed)" }
}
Row 'per-agent: -NoAgentSandboxes without the key only logs that there is nothing to remove' {
    $run = Invoke-AgentInstaller $backstop @{ NoAgentSandboxes = $true }
    $plain = Invoke-AgentInstaller $backstop @{}
    # It goes on (to the stored-project refusal here), and a run without it doesn't log the line.
    @{ Ok = ($run.Printed.Contains($nothingText) -and (Test-Stopped $run.Printed "$notYet MINDSTONE_PROJECT_DIR is set in") -and $run.EnvSame -and -not $plain.Printed.Contains($nothingText)); Detail = $run.Printed }
}
# The fallback line, on a fresh install only.
Row 'per-agent: a fresh install on Windows says it uses the shared sandbox, with the untested text' {
    $OnWindows = $true
    $said = Get-HostText { Show-AgentSandboxesFallback 'absent' }
    @{ Ok = ($said -ceq "[MindStone warning] Per-agent sandboxes aren't set up, so this install uses the shared sandbox: $untested."); Detail = $said }
}
Row 'per-agent: a fresh install off Windows says it uses the shared sandbox, with C8a''s line' {
    $OnWindows = $false
    $said = Get-HostText { Show-AgentSandboxesFallback 'absent' }
    @{ Ok = ($said -ceq "[MindStone warning] Per-agent sandboxes aren't set up, so this install uses the shared sandbox: $ps1NotHere."); Detail = $said }
}
Row 'per-agent: no fallback line when the gateway volume holds a config, or can''t be read' {
    $said = @()
    foreach ($windows in @($true, $false)) {
        $OnWindows = $windows
        foreach ($state in @('present', 'unknown')) { $said += Get-HostText { Show-AgentSandboxesFallback $state } }
    }
    @{ Ok = (@($said | Where-Object { $_ }).Count -eq 0); Detail = ($said -join ' | ') }
}
# The verdict keys, as Write-EngineVerdict writes them on every run that writes .env.
Row 'per-agent: the verdict on Windows: class unknown, refused with the untested text, the time; five cleared' {
    $v = Get-WrittenVerdict $true
    @{ Ok = ($v.Map['MINDSTONE_ENGINE_CLASS'] -ceq 'unknown' -and $v.Map['MINDSTONE_ENGINE_VERDICT'] -ceq "refused:$untested" -and $v.TimeOk -and $v.FiveGone -and $v.KeptSame -and $v.Map['COMPOSE_PROJECT_NAME'] -ceq 'msatest'); Detail = $v.Text }
}
Row 'per-agent: the verdict off Windows: class unknown, refused with C8a''s line, the time; five cleared' {
    $v = Get-WrittenVerdict $false
    @{ Ok = ($v.Map['MINDSTONE_ENGINE_CLASS'] -ceq 'unknown' -and $v.Map['MINDSTONE_ENGINE_VERDICT'] -ceq "refused:$ps1NotHere" -and $v.TimeOk -and $v.FiveGone -and $v.KeptSame); Detail = $v.Text }
}
Row 'per-agent: the verdict is written as install-stack.sh''s env_safe writes a value' {
    $unsafe = ConvertTo-EnvSafe "a`$b#c`"d\e`r`nf"
    $long = ConvertTo-EnvSafe ('x' * 300)
    $kept = (ConvertTo-EnvSafe "refused:$untested") -ceq "refused:$untested" -and (ConvertTo-EnvSafe "refused:$ps1NotHere") -ceq "refused:$ps1NotHere"
    @{ Ok = ($unsafe -ceq 'a_b_c_d_ef' -and $long.Length -eq 200 -and $kept); Detail = "$unsafe | $($long.Length) | $kept" }
}
# The clear lists (C6), run as the installer's code.
Row 'per-agent: -Uninstall clears MINDSTONE_PROJECT_AGENT and the eight verdict keys, keeping the id and gids' {
    $loops = Get-ClearLoops
    $map = Invoke-ClearLoops $loops.Uninstall "COMPOSE_PROJECT_NAME=msatest`n$projectText$keptText$oldVerdict"
    $left = @(@('MINDSTONE_PROJECT_DIR', 'MINDSTONE_PROJECT_AGENT') + $verdictKeys | Where-Object { $map.ContainsKey($_) })
    $kept = $map['MINDSTONE_INSTALL_ID'] -ceq '0123456789abcdef0123456789abcdef' -and $map['MINDSTONE_DOCKER_SOCKET_GID'] -ceq '998' -and $map['MINDSTONE_GUARD_SOCKET_GID'] -ceq '10403' -and $map['COMPOSE_PROJECT_NAME'] -ceq 'msatest'
    @{ Ok = ($loops.Uninstall.Count -eq 2 -and $left.Count -eq 0 -and $kept); Detail = "$($loops.Uninstall.Count) loops; left: $($left -join ', ')" }
}
Row 'per-agent: -NoProject''s clear list clears MINDSTONE_PROJECT_AGENT with the project keys' {
    $loops = Get-ClearLoops
    $map = Invoke-ClearLoops $loops.NoProject "COMPOSE_PROJECT_NAME=msatest`n$projectText$keptText"
    $left = @(@('MINDSTONE_PROJECT_DIR', 'MINDSTONE_SANDBOX_UID', 'MINDSTONE_SANDBOX_GID', 'MINDSTONE_PROJECT_CASELESS', 'MINDSTONE_PROJECT_ID', 'MINDSTONE_PROJECT_AGENT') | Where-Object { $map.ContainsKey($_) })
    @{ Ok = ($loops.NoProject.Count -eq 1 -and $left.Count -eq 0 -and $map['MINDSTONE_INSTALL_ID'] -ceq '0123456789abcdef0123456789abcdef'); Detail = "$($loops.NoProject.Count) loops; left: $($left -join ', ')" }
}
# The names the installer's docker compose commands run without (E, A7), as Invoke-Native -ComposeEnv matches them.
Row 'per-agent: MINDSTONE_UPDATER from the session is kept out of docker compose (A7)' {
    @{ Ok = ('MINDSTONE_UPDATER' -match $ComposeEnvPattern -and 'MINDSTONE_UPDATER_X' -notmatch $ComposeEnvPattern); Detail = $ComposeEnvPattern }
}
Row 'per-agent: the per-agent and engine keys are kept out of docker compose, and the pattern is anchored' {
    $names = @('MINDSTONE_SANDBOX_MEMORY', 'MINDSTONE_SANDBOX_CPUS', 'MINDSTONE_SANDBOX_PIDS', 'MINDSTONE_SANDBOX_WORKSPACE_SIZE', 'MINDSTONE_EGRESS_UPSTREAM', 'MINDSTONE_EGRESS_UPSTREAM_NAMES', 'MINDSTONE_AGENT_SANDBOXES', 'MINDSTONE_INSTALL_ID', 'MINDSTONE_DOCKER_SOCKET', 'MINDSTONE_DOCKER_SOCKET_GID', 'MINDSTONE_GUARD_SOCKET_GID', 'MINDSTONE_SANDBOX_IMAGE', 'MINDSTONE_SANDBOX_MAX_RUNNING', 'MINDSTONE_SANDBOX_RUNTIME', 'MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4', 'MINDSTONE_PROJECT_AGENT') + $verdictKeys + @('MINDSTONE_ENGINE_ANY')
    $missed = @($names | Where-Object { $_ -notmatch $ComposeEnvPattern })
    $caught = @(@('MINDSTONE_AGENT_SANDBOXES_FRESH', 'MINDSTONE_ADMIN_EMAIL', 'MINDSTONE_ENGINE', 'XMINDSTONE_INSTALL_ID') | Where-Object { $_ -match $ComposeEnvPattern })
    @{ Ok = ($missed.Count -eq 0 -and $caught.Count -eq 0); Detail = "missed: $($missed -join ', '); caught: $($caught -join ', ')" }
}

if ($failed -gt 0) { Write-Output "$failed check(s) failed."; exit 1 }
Write-Output "Install project rules test passed: $checks checks."
