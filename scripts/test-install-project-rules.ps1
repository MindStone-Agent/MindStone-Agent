# install-stack.ps1's project folder rules (#613), run with Windows-shaped paths on any PowerShell (pwsh on Linux or
# macOS included): the path rules, the owner rule, the Godot version, the January refusal of -Project on every host,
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
foreach ($name in @('ConvertTo-ProjectRulePath', 'Test-ProjectRuleInside', 'Get-ProjectPathRefusal', 'Get-ProjectOwnerRefusal', 'Test-GodotVersion', 'Resolve-ProjectDir', 'Exit-Install', 'Install-MindStoneStack')) {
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
    @("C:\Users\Dev\g$([char]0x00E4)me", 'the path may hold only letters, digits, spaces and . _ / @ + -'),
    @('C:\Windows', 'it is a system folder (C:\Windows), or inside one'),
    @('c:\windows\system32\x', 'it is a system folder (C:\Windows), or inside one'),
    @('C:\Program Files\Game', 'it is a system folder (C:\Program Files), or inside one'),
    @('C:\PROGRAM FILES (X86)\Game', 'it is a system folder (C:\Program Files (x86)), or inside one'),
    @('C:\ProgramData\Game', 'it is a system folder (C:\ProgramData), or inside one'),
    @('C:\Users\Dev', 'it is a home folder (C:\Users\Dev), or contains one'),
    @('c:\users\dev\', 'it is a home folder (C:\Users\Dev), or contains one'),
    @('C:\Users', 'it is a home folder (C:\Users\Dev), or contains one'),
    @('C:\Users\Dev\.ssh\keys', 'it is inside a hidden folder of C:\Users\Dev (one whose name starts with .)'),
    @('C:\Users\Dev\.config', 'it is inside a hidden folder of C:\Users\Dev (one whose name starts with .)'),
    @('C:\Users\Dev\.other\data\workspaces\game', 'it is inside a hidden folder of C:\Users\Dev (one whose name starts with .)'),
    @('C:\Users\Dev\AppData', 'it is C:\Users\Dev\AppData, or inside it'),
    @('C:\Users\Dev\appdata\Local\Game', 'it is C:\Users\Dev\AppData, or inside it'),
    @('C:\Users\Dev\.mindstone-stack', 'it is inside a hidden folder of C:\Users\Dev (one whose name starts with .)'),
    @('C:\Users\Dev\.mindstone-stack\data\workspaces', 'it is inside a hidden folder of C:\Users\Dev (one whose name starts with .)')
)
foreach ($case in $refused) { $why = Refusal $case[0]; Check "refused: $($case[0]): $($case[1])" ($why -eq $case[1]) $why }
# An install folder outside the home: its own relations, without the hidden-folder rule in the way.
$context.InstallDir = 'D:\stack'
$installCases = @(
    @('D:\stack', 'it is the install folder (D:\stack), or contains it'),
    @('d:\STACK', 'it is the install folder (D:\stack), or contains it'),
    @('D:\stack\updater', 'it is inside the install folder (D:\stack)'),
    @('D:\stack\data', 'it is inside the install folder (D:\stack)'),
    @('D:\stack\data\workspaces', 'it is inside the install folder (D:\stack)'),
    @('D:\stack\data\workspaces2\game', 'it is inside the install folder (D:\stack)'),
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
Check 'refused: a folder that contains the install folder' ($why -eq 'it is the install folder (D:\work\stack), or contains it') $why

# --- The owner rule ---------------------------------------------------------------------------------------------------
Check 'owner: SYSTEM is refused' ((Get-ProjectOwnerRefusal 'S-1-5-18') -eq 'it is owned by SYSTEM')
Check 'owner: TrustedInstaller is refused' ((Get-ProjectOwnerRefusal 'S-1-5-80-956008885-3425545058-1171148430-3159345312-2210911818') -eq 'it is owned by TrustedInstaller')
Check 'owner: the Administrators group is allowed' ((Get-ProjectOwnerRefusal 'S-1-5-32-544') -eq '')
Check 'owner: a person''s account is allowed' ((Get-ProjectOwnerRefusal 'S-1-5-21-1004336348-1177238915-682003330-1001') -eq '')
Check 'owner: an owner that can''t be read is refused' ((Get-ProjectOwnerRefusal '') -eq "its owner can't be read")

# --- The Godot version ------------------------------------------------------------------------------------------------
foreach ($good in @('4.8', '4.8.1', '10.0', '4.10.12')) { Check "Godot: $good is a version" (Test-GodotVersion $good) }
foreach ($bad in @('4.8-stable', 'v4.8', '4', '4.8.1.2', "4.8`n", ' 4.8', '4.x', '4.8;id', '')) { Check "Godot: '$($bad.Replace("`n", '\n'))' is not" (-not (Test-GodotVersion $bad)) }

# --- -Project refused in January, on every host -----------------------------------------------------------------------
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
    Check "-Project ($(($run.Keys | Sort-Object) -join ', ')) is refused with the January message, and stops" ($printed.Contains("[MindStone install error] $notYet") -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
}
$printed = Invoke-Installer @{ WithGodot = 'v4.8' }
Check '-WithGodot v4.8 is refused before anything else' ($printed.Contains('-WithGodot v4.8: not a Godot version; give it as 4.8 or 4.8.1. Nothing was changed.') -and $printed.Contains('STOPPED:')) $printed
$printed = Invoke-Installer @{ WithGodot = '4.8'; WithoutGodot = $true }
Check '-WithGodot with -WithoutGodot is refused' ($printed.Contains("-WithGodot and -WithoutGodot can't be combined.") -and $printed.Contains('STOPPED:')) $printed

# --- Once January's refusal is lifted: off Windows, -Project points to install-stack.sh -------------------------------
$S = @{ RollbackArmed = $false }
$OnWindows = $false
$message = ''
try { Resolve-ProjectDir '-Project /home/dev/game' '/home/dev/game' } catch { $message = $_.Exception.Message }
Check 'off Windows, Resolve-ProjectDir refuses, pointing to install-stack.sh' ($message -eq 'Refusing -Project /home/dev/game (/home/dev/game): use install-stack.sh on macOS and Linux, which checks a folder against their rules. Nothing was changed.') $message

if ($failed -gt 0) { Write-Output "$failed check(s) failed."; exit 1 }
Write-Output 'Install project rules test passed.'
