# install-stack.ps1's Godot rules (#656), on any PowerShell (pwsh on Linux or macOS included): the version pattern,
# -WithGodot and -WithoutGodot together refused, -Uninstall with either refused, a stored version that isn't one
# refused before anything is written, naming .env and -WithoutGodot, and an export line of the key refused, naming the
# form, with or without -WithoutGodot. The functions are read out of install-stack.ps1 with
# PowerShell's own parser (which also shows the whole file parses), so what runs here is the installer's code. A real
# -WithGodot install (Docker Desktop) is the Windows leg's, not this test's.
#   pwsh -NoProfile -File scripts/test-install-godot-rules.ps1
# Prints "ok:" and "FAIL:" lines; exit 1 when one fails. Ends with "Install Godot rules test passed." only when it reached
# its end.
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
foreach ($name in @('Test-GodotVersion', 'Exit-Install', 'Install-MindStoneStack')) {
    $def = $defs | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if ($null -eq $def) { Check "install-stack.ps1 defines $name" $false; continue }
    . ([scriptblock]::Create($def.Extent.Text))
}

# --- The version pattern: install-stack.sh's GODOT_VERSION_RE and sandbox/install-godot.sh's VERSION_RE --------------
foreach ($good in @('4.8', '4.8.1', '10.0', '4.10.12', '0.0')) { Check "Godot: $good is a version" (Test-GodotVersion $good) }
foreach ($bad in @('4.8-stable', 'v4.8', '4', '4.8.1.2', "4.8`n", ' 4.8', '4.8 ', '4.x', '4.8;id', '04.8', '4.08', '')) { Check "Godot: '$($bad.Replace("`n", '\n'))' is not" (-not (Test-GodotVersion $bad)) }

# --- The parameters' own rules ----------------------------------------------------------------------------------------
# The installer prints its error on the host (the information stream) and then stops with a general one: both are read,
# wide, with whitespace collapsed (see scripts/test-install-project-rules.ps1).
function Invoke-Installer([hashtable]$Arguments) {
    $printed = & { try { Install-MindStoneStack @Arguments -EndOfScript 'yes'; 'NOT STOPPED' } catch { "STOPPED: $($_.Exception.Message)" } } 6>&1 2>&1 | Out-String -Width 4096
    return ($printed -replace '\s+', ' ')
}
$printed = Invoke-Installer @{ WithGodot = $true; WithoutGodot = $true }
Check '-WithGodot with -WithoutGodot is refused, and stops' ($printed.Contains("[MindStone install error] -WithGodot and -WithoutGodot can't be combined.") -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
foreach ($run in @(@{ Uninstall = $true; WithGodot = $true }, @{ Uninstall = $true; WithoutGodot = $true })) {
    $printed = Invoke-Installer $run
    Check "-Uninstall with $(($run.Keys | Where-Object { $_ -ne 'Uninstall' }) -join '') is refused, saying the choice stays, and stops" ($printed.Contains("[MindStone install error] -Uninstall can't be combined with -WithGodot or -WithoutGodot (the Godot choice stays in .env for a reinstall).") -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
}

# --- A stored version that isn't one: refused before anything is written ----------------------------------------------
$stored = Join-Path ([IO.Path]::GetTempPath()) ("msa-godot-stored-" + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stored)
[IO.File]::WriteAllText((Join-Path $stored '.mindstone-stack'), "marker`n")
[IO.File]::WriteAllText((Join-Path $stored '.env'), "COMPOSE_PROJECT_NAME=msatest`nMINDSTONE_GODOT_VERSION=4.8;id`n")
$before = [IO.File]::ReadAllText((Join-Path $stored '.env'))
$printed = Invoke-Installer @{ Dir = $stored }
Check 'a stored MINDSTONE_GODOT_VERSION that is not a version is refused, naming .env and -WithoutGodot, and stops' ($printed.Contains("isn't a Godot version, as 4.8 or 4.8.1. Nothing was changed.") -and $printed.Contains('(from an earlier run; -WithoutGodot removes it)') -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
Check 'and .env is left as it was' ([IO.File]::ReadAllText((Join-Path $stored '.env')) -eq $before)
# A line of the key in a form the installer doesn't read but Docker Compose does: refused before anything is written.
[IO.File]::WriteAllText((Join-Path $stored '.env'), "COMPOSE_PROJECT_NAME=msatest`nexport MINDSTONE_GODOT_VERSION=4.8`n")
$before = [IO.File]::ReadAllText((Join-Path $stored '.env'))
foreach ($run in @(@{ Dir = $stored }, @{ Dir = $stored; WithoutGodot = $true })) {
    $printed = Invoke-Installer $run
    Check "an export line of MINDSTONE_GODOT_VERSION is refused, naming the form$(if ($run.ContainsKey('WithoutGodot')) { ' (with -WithoutGodot too)' }), and stops" ($printed.Contains('is written as an export line (export MINDSTONE_GODOT_VERSION=...), a form this installer doesn''t read but Docker Compose does.') -and $printed.Contains('STOPPED: The MindStone install stopped')) $printed
    Check 'and .env is left as it was' ([IO.File]::ReadAllText((Join-Path $stored '.env')) -eq $before)
}
[IO.Directory]::Delete($stored, $true)

if ($failed -gt 0) { Write-Output "$failed check(s) failed."; exit 1 }
Write-Output 'Install Godot rules test passed.'
