# MindStone, the whole stack in Docker, from Windows PowerShell (#180): the
# MindStone-Agent gateway, the MindStone Console and MongoDB, set up and started
# with one command. The PowerShell twin of install-stack.sh.
#
#   irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.ps1 | iex
#
# irm | iex takes no options: set $env:MINDSTONE_* variables first (see -Help),
# or run it as a script block, which takes them:
#
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.ps1))) -AdminEmail you@example.com
#
# From a checkout (a fork, or a private copy), it builds that checkout as it is:
#
#   powershell -ExecutionPolicy Bypass -File .\install-stack.ps1 -Source . -ConsoleSource ..\mindstone-console
#
# Runs on Windows PowerShell 5.1 and PowerShell 7 (and pwsh on macOS or Linux).
# Re-running it updates the stack. Secrets are generated once, into files only
# this user (and SYSTEM) can read, and never printed; existing secrets and data
# are never replaced.
#
# Everything runs inside Install-MindStoneStack, called on the last line with a
# closing argument it checks for, so a download cut off part-way runs nothing.
# This file is ASCII only, so Windows PowerShell 5.1 reads it the same from a
# saved file as from irm.

function Install-MindStoneStack {
    # The installer talks to the person at the console, as install-stack.sh does with printf;
    # Write-Host output is the Information stream on 5.1 and 7, so it can still be redirected (6>).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Console installer output.')]
    # No positional parameters: a stray word or a bash-style --option is caught
    # below (as Unexpected) instead of becoming the install folder.
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [string]$Dir,
        [string]$Ref,
        [string]$ConsoleRef,
        [string]$Source,
        [string]$ConsoleSource,
        [switch]$FromGitHub,
        [string]$AdminEmail,
        [string]$AdminName,
        [string]$ConsolePort,
        [string]$GatewayPort,
        [switch]$WithOllama,
        [switch]$WithoutOllama,
        [string]$OllamaUrl,
        # Accepted so the bash options carry over; the host updater is not on Windows yet.
        [switch]$WithUpdater,
        [switch]$WithoutUpdater,
        # Users' agents on or off for a fresh install (#555): On or Off.
        [string]$UsersAgents,
        # The agent's project folder (#613): refused on every host for now, see $ProjectNotYet.
        [string]$Project,
        [switch]$NoProject,
        # Per-agent sandboxes (#396): never set up by this installer, see Get-AgentSandboxesReason.
        [switch]$AgentSandboxes,
        [switch]$NoAgentSandboxes,
        [string]$ProjectAgent,
        [switch]$Uninstall,
        [switch]$Help,
        # Set only by the script's last line: without it, the download was cut off.
        [string]$EndOfScript,
        # Anything else given, such as a bash-style --with-ollama.
        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$Unexpected
    )

    # Under AppLocker or WDAC, PowerShell runs scripts in ConstrainedLanguage mode,
    # where the .NET calls below are refused. Checked first, with nothing but a string.
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        Write-Host "[MindStone install error] PowerShell is in $($ExecutionContext.SessionState.LanguageMode) mode here (an AppLocker or WDAC policy), and the installer needs FullLanguage. Run it where scripts are allowed, or ask your administrator; the WSL 2 route in the README is an alternative."
        throw 'The MindStone install stopped; see the message above.'
    }

    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $RawMsa = 'https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent'
    $RawConsole = 'https://raw.githubusercontent.com/MindStone-Agent/mindstone-console'
    $MsaRepo = 'MindStone-Agent/MindStone-Agent'
    $ConsoleRepo = 'MindStone-Agent/mindstone-console'
    $ConsoleGitUrl = "https://github.com/$ConsoleRepo.git"
    $MsaGitUrl = "https://github.com/$MsaRepo.git"
    # The Console is built from a local shallow clone at the pinned ref (#174), so Docker applies the
    # Console's .dockerignore (it doesn't to a git-URL build context). It lives in the install folder.
    $ConsoleCloneName = 'console-src'
    $InstallUrl = "$RawMsa/main/install-stack.ps1"
    # The MindStone-Agent checkout this script sits in, when it is run from one
    # (empty for irm | iex and for a script block).
    $ScriptCheckout = ''
    if ($PSCommandPath) {
        $scriptFolder = [IO.Path]::GetDirectoryName($PSCommandPath)
        if ([IO.File]::Exists([IO.Path]::Combine([IO.Path]::Combine([IO.Path]::Combine($scriptFolder, 'deploy'), 'docker'), 'compose.yml'))) { $ScriptCheckout = $scriptFolder }
    }
    $DefaultDirName = '.mindstone-stack'
    # The file that marks a folder as this installer's, so -Dir never takes over another folder.
    $Marker = '.mindstone-stack'
    $HostOllamaUrl = 'http://host.docker.internal:11434/v1'
    $StackOllamaUrl = 'http://ollama:11434/v1'
    # The Console's database: a named Docker volume (compose.yml declares it). MongoDB
    # on a Windows host folder is unreliable. The volume is owned by the image's
    # mongodb user (999), so mongod runs as that user.
    $MongoVolume = 'mongo-data'
    $MongoUser = '999:999'
    # Everything the installer creates in the install folder, and nothing else:
    # the printed delete removes exactly these.
    $CreatedFiles = @('compose.yml', 'compose.project.yml', 'compose.project-caseless.yml', 'librechat.yaml', 'console.env.example', '.env', 'gateway.env', 'console.env', 'search.env', 'admin-password', '.admin-created', $Marker)
    # Every COMPOSE_* variable, and every variable compose.yml reads, comes from .env
    # only: the installer's own docker compose commands run without them. The names are
    # install-stack.sh's dc() list, each one (scripts/check-install-agent-sandboxes-parity.mjs
    # compares the two), so a session's MINDSTONE_UPDATER, say, can't override .env (#396).
    $ComposeEnvPattern = '^(COMPOSE_.*|OLLAMA_BASE_URL|CONSOLE_PORT|MINDSTONE_GATEWAY_PORT|MINDSTONE_REF|CONSOLE_REF|MINDSTONE_REF_NAME|CONSOLE_REF_NAME|MINDSTONE_INSTALLER|MINDSTONE_LOCAL_SOURCE|MINDSTONE_UPDATER|MINDSTONE_BUILD_CONTEXT|CONSOLE_BUILD_CONTEXT|MINDSTONE_MONGO_DATA|MINDSTONE_MONGO_USER|UID|GID|MINDSTONE_PROJECT_DIR|MINDSTONE_SANDBOX_UID|MINDSTONE_SANDBOX_GID|MINDSTONE_PROJECT_CASELESS|MINDSTONE_SANDBOX_SCRATCH_SIZE|MINDSTONE_PROJECT_ID|MINDSTONE_SANDBOX_MEMORY|MINDSTONE_SANDBOX_CPUS|MINDSTONE_SANDBOX_PIDS|MINDSTONE_SANDBOX_WORKSPACE_SIZE|MINDSTONE_EGRESS_UPSTREAM|MINDSTONE_EGRESS_UPSTREAM_NAMES|MINDSTONE_AGENT_SANDBOXES|MINDSTONE_INSTALL_ID|MINDSTONE_DOCKER_SOCKET|MINDSTONE_DOCKER_SOCKET_GID|MINDSTONE_GUARD_SOCKET_GID|MINDSTONE_SANDBOX_IMAGE|MINDSTONE_SANDBOX_MAX_RUNNING|MINDSTONE_SANDBOX_RUNTIME|MINDSTONE_SANDBOX_BRIDGE_INHIBIT_IPV4|MINDSTONE_PROJECT_AGENT|MINDSTONE_ENGINE_.*)$'
    $OnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
    $Utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $PathComparison = [StringComparison]::Ordinal
    if ($OnWindows) { $PathComparison = [StringComparison]::OrdinalIgnoreCase }
    # The Console's clone is made with no user or system git config and none of git's location
    # variables (see Invoke-Git): these are removed from its environment.
    $GitEnvPattern = '^(GIT_DIR|GIT_WORK_TREE|GIT_INDEX_FILE|GIT_OBJECT_DIRECTORY|GIT_ALTERNATE_OBJECT_DIRECTORIES|GIT_CEILING_DIRECTORIES|GIT_ALLOW_PROTOCOL|GIT_CONFIG|GIT_CONFIG_PARAMETERS|GIT_CONFIG_COUNT|GIT_CONFIG_KEY_.*|GIT_CONFIG_VALUE_.*|GIT_SSH_COMMAND|GIT_PROXY_COMMAND|GIT_COMMON_DIR|GIT_NAMESPACE|GIT_EXEC_PATH)$'
    $NullDevice = '/dev/null'
    if ($OnWindows) { $NullDevice = 'NUL' }
    # What the helpers share: the install folder, its .env, the project, docker's and git's paths.
    $S = @{ InstallDir = ''; EnvFile = ''; Project = ''; Docker = ''; Git = ''; Sid = ''; UsersAgents = ''; UsersAgentsSays = @(); UsersAgentsUnchanged = $false; RollbackArmed = $false; RollbackFilesArmed = $false; RollbackImages = @(); RollbackFilesDir = ''; ProjectDir = ''; ProjectCaseless = $false }
    # -Project (#613): refused on every host until its Windows test and an NTFS security pass.
    $ProjectNotYet = "A project folder isn't supported on Windows yet; it needs its Windows test first."
    # Per-agent sandboxes (#396): this installer never sets them up (plan 2.25 part 5). The reason it gives is the host's
    # (Get-AgentSandboxesReason): on Windows, install-stack.sh's AGENT_ENGINE_UNTESTED word for word; off Windows (pwsh on
    # macOS or Linux), that this installer doesn't, since there the claim is about the installer, not the engine.
    $AgentEngineUntested = "per-agent sandboxes haven't been tested on this engine yet"
    $AgentPs1NotHere = "install-stack.ps1 doesn't set up per-agent sandboxes; on macOS and Linux install-stack.sh does"
    # A folder install-stack.sh set up with them (C8b) is refused whatever was asked, -NoAgentSandboxes and -Uninstall too (C8c).
    $AgentSandboxesStored = 'This folder was set up with per-agent sandboxes by install-stack.sh. Manage it with install-stack.sh, or remove them with install-stack.sh --no-agent-sandboxes.'
    # install-stack.sh's ENGINE_VERDICT_KEYS (2.24 C5): Write-EngineVerdict writes three on every run that writes .env and
    # clears the other five; -Uninstall clears all eight (C6).
    $EngineVerdictKeys = @('MINDSTONE_ENGINE_CLASS', 'MINDSTONE_ENGINE_VERDICT', 'MINDSTONE_ENGINE_VERSION', 'MINDSTONE_ENGINE_API', 'MINDSTONE_ENGINE_LIMITS', 'MINDSTONE_ENGINE_SECCOMP', 'MINDSTONE_ENGINE_LSM', 'MINDSTONE_ENGINE_RECORDED_AT')

    # -------------------------------------------------------------------------
    # Output

    function Write-InstallLog([string]$Message) {
        Write-Host '[MindStone] ' -ForegroundColor DarkYellow -NoNewline
        Write-Host $Message
    }

    function Write-InstallWarning([string]$Message) {
        Write-Host '[MindStone warning] ' -ForegroundColor Yellow -NoNewline
        Write-Host $Message
    }

    function Exit-Install([string]$Message) {
        if ($S.RollbackArmed) { Undo-RefusedBuild }
        $exception = New-Object System.Exception $Message
        $exception.Data['MindStoneInstallError'] = $true
        throw $exception
    }

    # A value quoted for PowerShell, for the commands the installer prints.
    function Format-Quoted([string]$Text) {
        return "'" + $Text.Replace("'", "''") + "'"
    }

    function Show-Usage {
        Write-Host @"
MindStone stack installer: the MindStone-Agent gateway, the MindStone Console and
MongoDB in Docker Desktop.

Usage:
  irm $InstallUrl | iex
  & ([scriptblock]::Create((irm $InstallUrl))) [options]
  powershell -ExecutionPolicy Bypass -File .\install-stack.ps1 [options]   (in a checkout)

Options:
  -Dir PATH           Install folder. Default: `$HOME\$DefaultDirName. It must be new,
                      empty, or an earlier stack install
  -Ref REF            MindStone-Agent git ref to install: a release tag (v0.3.5-beta),
                      a branch or a full commit. Default: main. .env keeps the commit
                      it is at, and the ref as given
  -ConsoleRef REF     MindStone Console git ref to install, the same way. Default: main. Cloned with
                      git into <dir>\$ConsoleCloneName and built there (git is required
                      unless -ConsoleSource is given)
  -Source PATH        Build MindStone-Agent from this local checkout instead of
                      GitHub: a fork, or a private copy. -Ref is then not used,
                      and the checkout is built as it is, local changes included
  -ConsoleSource PATH Build the MindStone Console from this local checkout
  -FromGitHub         Build both from GitHub again (undoes the two above)
  -AdminEmail EMAIL   Create the Console admin without prompts: the password is
                      generated into <dir>\admin-password (this user only), never printed
  -AdminName NAME     The admin's display name, 3 to 80 characters. Default: Admin
  -ConsolePort N      The Console's port on 127.0.0.1. Default: 3080. A port you give is
                      never changed: if it is in use the installer stops. Without one, a
                      busy default is replaced by a free port (you are asked in a console;
                      otherwise the next free one, 3081 to 3099)
  -GatewayPort N      The gateway's port on 127.0.0.1. Default: 19789. The same way
                      (otherwise the next free one, 19790 to 19809)
  -WithOllama         Also run Ollama in a container (no Ollama on this machine)
  -WithoutOllama      Go back to Ollama on this machine (undoes -WithOllama)
  -OllamaUrl URL      Ollama as the gateway container sees it, ending in /v1.
                      Default: $HostOllamaUrl
  -WithUpdater        Not available here yet: the host updater (updating from the
                      Console) is macOS and Linux only (install-stack.sh). The
                      install goes on without it
  -WithoutUpdater     Accepted for the same reason; there is nothing to remove
  -UsersAgents On|Off Users' agents (each person's own agents) on or off, for a fresh
                      install only: set before the stack first starts, with the same
                      checks, migration and audit as the Console's switch. On needs a
                      Console that signs (its key is set up in this run). An install
                      that has started before is switched in the Console instead
                      (Settings, Users' agents): there this option is refused, unless
                      it gives the value Users' agents already have (it changes nothing)
                      and core's checks pass on that config; otherwise run it without
                      the option
  -Project PATH       The agent's project folder (#613). Not available yet: a project
                      folder isn't supported on Windows yet; it needs its Windows test
                      first. On macOS and Linux, install-stack.sh --project has it. Not
                      to be confused with MINDSTONE_PROJECT below, the Compose project name
  -NoProject          Remove a project folder's approval (the folder itself is never touched)
  -AgentSandboxes     Per-agent sandboxes (#396). Not available here: this installer never
                      sets them up (on macOS and Linux, install-stack.sh does). Refused,
                      and the install keeps the shared sandbox
  -NoAgentSandboxes   Accepted; there is nothing to remove. Refused with -Uninstall, and a
                      folder install-stack.sh set up with per-agent sandboxes is refused:
                      manage it with install-stack.sh
  -ProjectAgent ID    The agent that gets the project folder with per-agent sandboxes:
                      refused, as -AgentSandboxes is
  -Uninstall          Stop and remove the stack's containers. Data is kept; a project
                      folder's approval is removed (the folder itself is never touched)
  -Help               Show this help

Environment (only these names are read; COMPOSE_* and the other variables
compose.yml uses come from <dir>\.env only, and are removed for the installer's
own docker compose commands). With irm | iex, set them first:
  MINDSTONE_DIR, MINDSTONE_REF, CONSOLE_REF
  CONSOLE_PORT               same as -ConsolePort (the parameter wins). Default: 3080
  MINDSTONE_GATEWAY_PORT     same as -GatewayPort (the parameter wins). Default: 19789
  MINDSTONE_PROJECT          the Docker Compose project name. Default: mindstone-stack.
                             It isn't the project folder: only -Project sets that
  MINDSTONE_OLLAMA_BASE_URL  same as -OllamaUrl
  MINDSTONE_ADMIN_EMAIL, MINDSTONE_ADMIN_NAME   same as -AdminEmail, -AdminName
  MINDSTONE_WITH_OLLAMA=1, MINDSTONE_WITHOUT_OLLAMA=1, MINDSTONE_UNINSTALL=1
For example:
  `$env:CONSOLE_PORT = '3090'; `$env:MINDSTONE_ADMIN_EMAIL = 'you@example.com'
  irm $InstallUrl | iex
A `$env: variable lasts until this PowerShell window closes, and applies to every
run in it: remove it with Remove-Item Env:\NAME.

Your own changes to the stack (a GPU for Ollama, extra mounts) go in
<dir>\compose.override.yml: the installer uses it and never overwrites it.
"@
    }

    # -------------------------------------------------------------------------
    # Processes. Arguments are quoted here (Windows command-line rules, which .NET
    # also applies on macOS and Linux), so a name with quotes or spaces reaches the
    # program as one argument on Windows PowerShell 5.1 too. Output is read as
    # UTF-8, and input is written as UTF-8 with a bare LF.

    function ConvertTo-NativeArgument([string]$Value) {
        if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
        $builder = New-Object System.Text.StringBuilder
        [void]$builder.Append('"')
        $slashes = 0
        foreach ($ch in $Value.ToCharArray()) {
            if ($ch -eq [char]92) {
                $slashes++
                continue
            }
            if ($ch -eq [char]34) {
                [void]$builder.Append([char]92, 2 * $slashes + 1)
            } elseif ($slashes -gt 0) {
                [void]$builder.Append([char]92, $slashes)
            }
            [void]$builder.Append($ch)
            $slashes = 0
        }
        if ($slashes -gt 0) { [void]$builder.Append([char]92, 2 * $slashes) }
        [void]$builder.Append('"')
        return $builder.ToString()
    }

    # Runs a program. With -Capture, returns ExitCode, Output and Errors, and
    # writes InputText (if any) to its stdin; without, it shares this console and
    # the exit code is returned. -ComposeEnv removes the variables compose.yml reads and turns off buildx's git
    # (BUILDX_GIT_INFO and BUILDX_GIT_LABELS 0);
    # -SafeGit removes git's location and config variables and turns off its user and
    # system config and its password prompt.
    function Invoke-Native {
        param(
            [string]$FilePath,
            [string[]]$ArgumentList,
            [switch]$Capture,
            [string]$InputText,
            [switch]$ComposeEnv,
            [switch]$SafeGit
        )
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $FilePath
        $info.Arguments = (@($ArgumentList | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
        $info.UseShellExecute = $false
        if ($ComposeEnv) {
            foreach ($name in @($info.EnvironmentVariables.Keys)) {
                if ($name -match $ComposeEnvPattern) { $info.EnvironmentVariables.Remove($name) }
            }
            # Docker's build runs no git: buildx otherwise asks the host's git which commit each local build context
            # is at, to label the image, and that git reads the context's own configuration (#613).
            $info.EnvironmentVariables['BUILDX_GIT_INFO'] = '0'
            $info.EnvironmentVariables['BUILDX_GIT_LABELS'] = '0'
        }
        if ($SafeGit) {
            foreach ($name in @($info.EnvironmentVariables.Keys)) {
                if ($name -match $GitEnvPattern) { $info.EnvironmentVariables.Remove($name) }
            }
            $info.EnvironmentVariables['GIT_CONFIG_GLOBAL'] = $NullDevice
            $info.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
            $info.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
            $info.EnvironmentVariables['GIT_TEMPLATE_DIR'] = ''
            $info.EnvironmentVariables['GIT_ASKPASS'] = ''
            $info.EnvironmentVariables['GIT_PAGER'] = 'cat'
            $info.EnvironmentVariables['GIT_NO_LAZY_FETCH'] = '1'
            # git starts outside any repository (as install-stack.sh's sgit runs from /): a command that names none
            # reads none from the folder the installer was started in. Every path given to it is absolute.
            $info.WorkingDirectory = [IO.Path]::GetPathRoot([IO.Path]::GetTempPath())
        }
        if (-not $Capture) {
            $process = [System.Diagnostics.Process]::Start($info)
            $process.WaitForExit()
            return $process.ExitCode
        }
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = $Utf8NoBom
        $info.StandardErrorEncoding = $Utf8NoBom
        # .NET Framework (Windows PowerShell 5.1) builds the child's stdin writer from
        # [Console]::InputEncoding and writes its preamble at once: with code page
        # 65001 that is a UTF-8 BOM in front of the password. A BOM-less UTF-8 for
        # the start, then the console's own again. (.NET Core writes no preamble.)
        # Test only, for the Windows check in PR #181: MINDSTONE_TEST_STDIN_BOM=1 lets
        # the BOM through (5.1 skips this fix; PowerShell 7 writes the BOM that .NET
        # Framework would), to show the sign-in check catching a changed password.
        $letBomThrough = [Environment]::GetEnvironmentVariable('MINDSTONE_TEST_STDIN_BOM') -eq '1'
        $savedInputEncoding = $null
        if ($PSVersionTable.PSVersion.Major -lt 6 -and -not $letBomThrough) {
            try {
                $savedInputEncoding = [Console]::InputEncoding
                [Console]::InputEncoding = $Utf8NoBom
            } catch {
                # No console (the ISE): the default encoding is then a code page without a preamble.
                $savedInputEncoding = $null
            }
        }
        try {
            $process = [System.Diagnostics.Process]::Start($info)
        } finally {
            if ($null -ne $savedInputEncoding) {
                try { [Console]::InputEncoding = $savedInputEncoding } catch { Write-Verbose 'The console encoding could not be restored.' }
            }
        }
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()
        if ($InputText) {
            $bytes = $Utf8NoBom.GetBytes($InputText)
            if ($letBomThrough -and $PSVersionTable.PSVersion.Major -ge 6) { $bytes = [byte[]](@(0xEF, 0xBB, 0xBF) + $bytes) }
            try {
                $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
                $process.StandardInput.BaseStream.Flush()
            } catch {
                # The program exited without reading its input; its exit code says why.
                Write-Verbose 'The program did not read its input.'
            }
            $bytes = $null
        }
        try { $process.StandardInput.Close() } catch { Write-Verbose 'stdin was already closed.' }
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $outTask.Result; Errors = $errTask.Result }
    }

    # docker compose for this install: its folder, its .env, compose.override.yml
    # when present, and none of this session's COMPOSE_* or stack variables,
    # which would override .env.
    function Invoke-Compose {
        param([string[]]$ArgumentList, [switch]$Capture, [string]$InputText)
        $all = @('compose', '--project-directory', $S.InstallDir, '-f', [IO.Path]::Combine($S.InstallDir, 'compose.yml'))
        $override = [IO.Path]::Combine($S.InstallDir, 'compose.override.yml')
        if ([IO.File]::Exists($override)) { $all += @('-f', $override) }
        # The project folder (#613) last, so its binds win over a same-target entry in compose.override.yml.
        foreach ($projectFile in @('compose.project.yml', 'compose.project-caseless.yml')) {
            $projectPath = [IO.Path]::Combine($S.InstallDir, $projectFile)
            if ([IO.File]::Exists($projectPath)) { $all += @('-f', $projectPath) }
        }
        $all += $ArgumentList
        return Invoke-Native -FilePath $S.Docker -ArgumentList $all -Capture:$Capture -InputText $InputText -ComposeEnv
    }

    # -------------------------------------------------------------------------
    # Files. Env files are read with or without a BOM and with LF or CRLF, and
    # written as UTF-8 without a BOM, with LF: Docker's env-file parser and the
    # Console's dotenv read them in the containers.

    function Get-RandomHex([int]$Bytes) {
        $buffer = New-Object byte[] $Bytes
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($buffer) } finally { $rng.Dispose() }
        return (($buffer | ForEach-Object { $_.ToString('x2') }) -join '')
    }

    function Get-Sha256Hex([byte[]]$Bytes) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
        return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
    }

    # This user only (and SYSTEM, which can read every file anyway): the Windows
    # equivalent of mode 600, or of 700 for a folder (inherited by what's in it).
    # Checked afterwards: any other allow rule stops the install.
    function Protect-Path([string]$Path, [switch]$Directory) {
        if (-not $OnWindows) {
            $mode = '600'
            if ($Directory) { $mode = '700' }
            $result = Invoke-Native -FilePath 'chmod' -ArgumentList @($mode, $Path) -Capture
            if ($result.ExitCode -ne 0) { Exit-Install "Could not restrict who can read $Path (chmod $mode failed)." }
            return
        }
        if (-not $S.Sid) { $S.Sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
        # Already this user's and SYSTEM's only (a re-run): left as it is. A reset would
        # first bring back the folder's inherited rules, which may not let this user
        # change them again (a folder made by an Administrator window).
        $current = Get-Acl -LiteralPath $Path
        if ($current.AreAccessRulesProtected) {
            $others = @($current.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -ne 'Allow' -or ($_.IdentityReference.Value -ne $S.Sid -and $_.IdentityReference.Value -ne 'S-1-5-18') })
            $full = [System.Security.AccessControl.FileSystemRights]::FullControl
            $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
            $mine = @($current.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
                    $_.IdentityReference.Value -eq $S.Sid -and $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band $full) -eq $full -and
                    (-not $Directory -or ($_.InheritanceFlags -band $inherit) -eq $inherit) })
            if ($others.Count -eq 0 -and $mine.Count -gt 0) { return }
        }
        $rights = 'F'
        if ($Directory) { $rights = '(OI)(CI)F' }
        # /reset drops rules set on the item itself; /inheritance:r then drops the
        # inherited ones, and /grant:r leaves this user and SYSTEM.
        $reset = Invoke-Native -FilePath 'icacls.exe' -ArgumentList @($Path, '/reset', '/q') -Capture
        $grant = Invoke-Native -FilePath 'icacls.exe' -ArgumentList @($Path, '/inheritance:r', '/grant:r', "*$($S.Sid):$rights", "*S-1-5-18:$rights", '/q') -Capture
        if ($reset.ExitCode -ne 0 -or $grant.ExitCode -ne 0) {
            Exit-Install "Could not restrict who can read $Path (icacls failed: $(($reset.Output + $reset.Errors + $grant.Output + $grant.Errors).Trim())). Is it on an NTFS drive?"
        }
        $acl = Get-Acl -LiteralPath $Path
        if (-not $acl.AreAccessRulesProtected) { Exit-Install "$Path still inherits its permissions from its folder." }
        foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
            $sid = $rule.IdentityReference.Value
            if ($rule.AccessControlType -eq 'Allow' -and $sid -ne $S.Sid -and $sid -ne 'S-1-5-18') {
                Exit-Install "$Path can still be read by $sid; only you should be able to read it."
            }
        }
    }

    # Writes a file through a temporary file beside it, protected before it takes
    # the file's place. An unchanged file isn't written again.
    function Write-FileAtomic([string]$Path, [string]$Content) {
        if ([IO.File]::Exists($Path)) {
            $current = [IO.File]::ReadAllBytes($Path)
            $next = $Utf8NoBom.GetBytes($Content)
            if ((Get-Sha256Hex $current) -eq (Get-Sha256Hex $next)) { return }
        }
        $tmp = "$Path.tmp.$(Get-RandomHex 4)"
        try {
            [IO.File]::WriteAllText($tmp, $Content, $Utf8NoBom)
            Protect-Path $tmp
            if ([IO.File]::Exists($Path)) {
                try {
                    [IO.File]::Replace($tmp, $Path, [NullString]::Value)
                } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                    # Held open (Docker Desktop shares it with a running container):
                    # write it in place instead; it keeps its own permissions.
                    [IO.File]::WriteAllText($Path, $Content, $Utf8NoBom)
                }
            } else {
                [IO.File]::Move($tmp, $Path)
            }
        } finally {
            if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
        }
    }

    function Read-EnvLine([string]$Path) {
        $lines = New-Object 'System.Collections.Generic.List[string]'
        if (-not [IO.File]::Exists($Path)) { return , $lines }
        $text = [IO.File]::ReadAllText($Path).Replace("`r`n", "`n")
        if ($text.EndsWith("`n")) { $text = $text.Substring(0, $text.Length - 1) }
        if ($text.Length -gt 0) {
            foreach ($line in $text.Split("`n")) { $lines.Add($line.TrimEnd("`r")) }
        }
        return , $lines
    }

    # The value of KEY in an env file (empty when missing; the last one wins).
    function Get-EnvValue([string]$Path, [string]$Key) {
        $value = ''
        foreach ($line in (Read-EnvLine $Path)) {
            if ($line.StartsWith("$Key=", [StringComparison]::Ordinal)) { $value = $line.Substring($Key.Length + 1) }
        }
        return $value
    }

    # Set KEY in an env file: the first line with it is replaced and any others
    # dropped, or it is appended. The file ends up this user's only.
    function Write-EnvValue([string]$Path, [string]$Key, [string]$Value) {
        $out = New-Object 'System.Collections.Generic.List[string]'
        $done = $false
        foreach ($line in (Read-EnvLine $Path)) {
            if ($line.StartsWith("$Key=", [StringComparison]::Ordinal)) {
                if (-not $done) { $out.Add("$Key=$Value"); $done = $true }
                continue
            }
            $out.Add($line)
        }
        if (-not $done) { $out.Add("$Key=$Value") }
        Write-FileAtomic $Path (($out -join "`n") + "`n")
    }

    function Clear-EnvValue([string]$Path, [string]$Key) {
        if (-not [IO.File]::Exists($Path)) { return }
        $out = New-Object 'System.Collections.Generic.List[string]'
        foreach ($line in (Read-EnvLine $Path)) {
            if (-not $line.StartsWith("$Key=", [StringComparison]::Ordinal)) { $out.Add($line) }
        }
        $content = ''
        if ($out.Count -gt 0) { $content = ($out -join "`n") + "`n" }
        Write-FileAtomic $Path $content
    }

    # -------------------------------------------------------------------------
    # Per-agent sandboxes (#396): never set up by this installer (plan 2.25 part 5)

    # The reason this installer gives, by host (A2).
    function Get-AgentSandboxesReason {
        if ($OnWindows) { return $AgentEngineUntested }
        return $AgentPs1NotHere
    }

    # The refusal of -AgentSandboxes and -ProjectAgent (A4).
    function Get-AgentSandboxesRefusal([string]$Flag) {
        return "${Flag}: $(Get-AgentSandboxesReason). Nothing was changed."
    }

    # Whether install-stack.sh set this folder up with per-agent sandboxes (A3): the key, or the record of a fresh
    # per-agent run of it that hasn't completed yet. A bare MINDSTONE_INSTALL_ID isn't enough: --no-agent-sandboxes keeps it.
    function Test-AgentSandboxesStored([string]$EnvFile) {
        return (((Get-EnvValue $EnvFile 'MINDSTONE_AGENT_SANDBOXES') -ceq '1') -or ((Get-EnvValue $EnvFile 'MINDSTONE_AGENT_SANDBOXES_FRESH') -ceq 'per-agent'))
    }

    # A value as .env can hold it unquoted, as install-stack.sh's env_safe writes it: one line, only letters, digits, spaces
    # and . _ : , ; ( ) / + = @ ' - (anything else becomes _), at most 200 characters.
    function ConvertTo-EnvSafe([string]$Text) {
        $safe = ($Text -replace "[`r`n]", '') -creplace '[^A-Za-z0-9 ._:,;()/+=@''-]', '_'
        if ($safe.Length -gt 200) { $safe = $safe.Substring(0, 200) }
        return $safe
    }

    # The engine verdict (2.24 C5, 2.25 A1), on every run that writes .env. This installer never probes the engine, and a
    # class is never inferred from the OS: unknown. The verdict is install-stack.sh's refused:<reason>, with this host's
    # reason; the time is UTC, as install-stack.sh writes it. The other five keys are cleared. MINDSTONE_INSTALL_ID and the
    # socket groups aren't touched.
    function Write-EngineVerdict([string]$EnvFile) {
        foreach ($key in @('MINDSTONE_ENGINE_VERSION', 'MINDSTONE_ENGINE_API', 'MINDSTONE_ENGINE_LIMITS', 'MINDSTONE_ENGINE_SECCOMP', 'MINDSTONE_ENGINE_LSM')) { Clear-EnvValue $EnvFile $key }
        Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_CLASS' 'unknown'
        Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_VERDICT' (ConvertTo-EnvSafe "refused:$(Get-AgentSandboxesReason)")
        Write-EnvValue $EnvFile 'MINDSTONE_ENGINE_RECORDED_AT' ([DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture))
    }

    # What a fresh install says (A2): only when the gateway's volume holds no config yet (Get-GatewayConfigState answers
    # absent), with this host's reason, in install-stack.sh's words for its own fallback.
    function Show-AgentSandboxesFallback([string]$ConfigState) {
        if ($ConfigState -ceq 'absent') { Write-InstallWarning "Per-agent sandboxes aren't set up, so this install uses the shared sandbox: $(Get-AgentSandboxesReason)." }
    }

    # Download URL to DEST: fetched in full first, so a failed download never
    # leaves a half-written file. The bytes are kept as they are (LF endings). A
    # URL that isn't http(s) is a file in a local checkout (-Source, -ConsoleSource,
    # the Console's clone), copied the same way.
    function Save-Download([string]$Url, [string]$Dest) {
        $bytes = $null
        if ($Url -notmatch '^https?://') {
            try { $bytes = [IO.File]::ReadAllBytes($Url) } catch { Exit-Install "Could not copy $Url." }
        }
        for ($attempt = 1; $attempt -le 3 -and $null -eq $bytes; $attempt++) {
            try {
                $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 60
                $bytes = $response.RawContentStream.ToArray()
            } catch {
                if ($attempt -eq 3) { Exit-Install "Could not download $Url. Check the ref and your network." }
                Start-Sleep -Seconds 2
            }
        }
        if ([IO.File]::Exists($Dest)) {
            if ((Get-Sha256Hex ([IO.File]::ReadAllBytes($Dest))) -eq (Get-Sha256Hex $bytes)) { return }
            $backup = "$Dest.bak.$((Get-Date).ToString('yyyyMMddHHmmss'))"
            [IO.File]::Copy($Dest, $backup, $true)
            Write-InstallLog "Updated $([IO.Path]::GetFileName($Dest)); the previous copy is $backup"
        }
        $tmp = "$Dest.download.$(Get-RandomHex 4)"
        try {
            [IO.File]::WriteAllBytes($tmp, $bytes)
            if ([IO.File]::Exists($Dest)) {
                try {
                    [IO.File]::Replace($tmp, $Dest, [NullString]::Value)
                } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                    # Held open (librechat.yaml is shared with the running Console):
                    # write it in place instead.
                    [IO.File]::WriteAllBytes($Dest, $bytes)
                }
            } else {
                [IO.File]::Move($tmp, $Dest)
            }
        } finally {
            if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
        }
    }

    # -------------------------------------------------------------------------
    # The install folder

    # What is at PATH, without following it: missing, file, dir, link (a symbolic
    # link or junction; Target is where it points, or empty when that can't be
    # read). Other reparse points, such as OneDrive folders, count as what they are.
    function Get-PathKind([string]$Path) {
        try {
            $attributes = [IO.File]::GetAttributes($Path)
        } catch {
            return @{ Kind = 'missing'; Target = '' }
        }
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            $item = $null
            try { $item = Get-Item -LiteralPath $Path -Force } catch { $item = $null }
            if ($null -eq $item) { return @{ Kind = 'link'; Target = '' } }
            $linkType = [string]$item.LinkType
            if ($linkType -eq 'SymbolicLink' -or $linkType -eq 'Junction') {
                $target = [string](@($item.Target) | Select-Object -First 1)
                foreach ($prefix in @('\??\', '\\?\')) {
                    if ($target.StartsWith($prefix) -and -not $target.StartsWith('\\?\UNC\')) { $target = $target.Substring($prefix.Length) }
                }
                if ($target -and -not [IO.Path]::IsPathRooted($target)) {
                    $target = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Path), $target)
                }
                return @{ Kind = 'link'; Target = $target }
            }
        }
        if ($attributes -band [IO.FileAttributes]::Directory) { return @{ Kind = 'dir'; Target = '' } }
        return @{ Kind = 'file'; Target = '' }
    }

    # A folder's physical path, found the way creating it and then going into it
    # would, without creating anything: an existing component is followed (so
    # /tmp is /private/tmp on macOS; a junction goes to its target), a missing one
    # is taken as given, and ".." goes back up from wherever that leaves it.
    # Code 0 with the Path; 2 when the last component is a link and -FollowLast
    # isn't given, 3 when a component exists but isn't a folder, 4 when a link
    # can't be followed.
    function Resolve-PhysicalDir([string]$Path, [switch]$FollowLast, [int]$Depth = 0) {
        if ($Depth -gt 40) { return @{ Code = 4; Path = '' } }
        $root = [IO.Path]::GetPathRoot($Path)
        $parts = $Path.Substring($root.Length).Split([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar))
        $last = $parts.Length - 1
        while ($last -ge 0 -and ($parts[$last] -eq '' -or $parts[$last] -eq '.')) { $last-- }
        $cur = $root
        for ($i = 0; $i -lt $parts.Length; $i++) {
            $comp = $parts[$i]
            if ($comp -eq '' -or $comp -eq '.') { continue }
            if ($comp -eq '..') {
                $parent = [IO.Path]::GetDirectoryName($cur)
                if ($parent) { $cur = $parent }
                continue
            }
            $next = [IO.Path]::Combine($cur, $comp)
            $kind = Get-PathKind $next
            if ($kind.Kind -eq 'link') {
                if ($i -eq $last -and -not $FollowLast) { return @{ Code = 2; Path = '' } }
                if (-not $kind.Target) { return @{ Code = 4; Path = '' } }
                $resolved = Resolve-PhysicalDir -Path $kind.Target -FollowLast -Depth ($Depth + 1)
                if ($resolved.Code -ne 0) { return @{ Code = 4; Path = '' } }
                if ((Get-PathKind $resolved.Path).Kind -ne 'dir') { return @{ Code = 4; Path = '' } }
                $cur = $resolved.Path
            } elseif ($kind.Kind -eq 'file') {
                return @{ Code = 3; Path = '' }
            } else {
                $cur = $next
            }
        }
        return @{ Code = 0; Path = $cur }
    }

    function Test-SamePath([string]$A, [string]$B) {
        return [string]::Equals($A.TrimEnd('\', '/'), $B.TrimEnd('\', '/'), $PathComparison)
    }

    # Whether a folder is a stack from before the marker file existed: it has the
    # installer's own files, and its compose file runs the stack's gateway.
    function Test-LegacyStack([string]$Path) {
        $compose = [IO.Path]::Combine($Path, 'compose.yml')
        if (-not ([IO.File]::Exists($compose) -and [IO.File]::Exists([IO.Path]::Combine($Path, 'gateway.env')) -and [IO.File]::Exists([IO.Path]::Combine($Path, 'console.env')))) {
            return $false
        }
        return ([IO.File]::ReadAllText($compose).Contains('docker-gateway-entrypoint.sh'))
    }

    # Resolve -Dir to its physical path, and refuse any folder the installer
    # shouldn't own: a symbolic link or junction, the home folder, a drive's root,
    # a folder that contains the home folder, a network folder, or a folder with
    # other things in it. Every check runs on the resolved path; nothing is created.
    function Resolve-InstallDir([string]$Given) {
        $resolved = Resolve-PhysicalDir -Path $Given
        switch ($resolved.Code) {
            0 { }
            2 { Exit-Install "Refusing ${Given}: it is a symbolic link or junction. Give the folder itself." }
            3 { Exit-Install "Refusing ${Given}: part of that path exists and isn't a folder." }
            default { Exit-Install "Refusing ${Given}: a symbolic link or junction in that path can't be followed." }
        }
        $resolvedDir = $resolved.Path
        $homeResolved = Resolve-PhysicalDir -Path $HOME -FollowLast
        if ($homeResolved.Code -ne 0 -or -not [IO.Directory]::Exists($homeResolved.Path)) { Exit-Install "Your home folder ($HOME) can't be read." }
        $homeDir = $homeResolved.Path
        $root = [IO.Path]::GetPathRoot($resolvedDir)
        $homeUnder = $homeDir.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
        $dirUnder = $resolvedDir.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
        if ((Test-SamePath $resolvedDir $root) -or (Test-SamePath $resolvedDir $homeDir) -or $homeUnder.StartsWith($dirUnder, $PathComparison)) {
            Exit-Install "Refusing to install into $Given ($resolvedDir): that is your home folder, a drive's root, or a folder that contains your home folder. Choose a folder of its own, such as `$HOME$([IO.Path]::DirectorySeparatorChar)$DefaultDirName."
        }
        if ($OnWindows) {
            if ($resolvedDir.StartsWith('\\')) {
                Exit-Install "Refusing ${Given}: it is a network folder, which Docker Desktop can't use for the stack's files. Choose a folder on this computer."
            }
            $driveType = ''
            try { $driveType = [string](New-Object System.IO.DriveInfo $root).DriveType } catch { $driveType = '' }
            if ($driveType -eq 'Network') {
                Exit-Install "Refusing ${Given}: $root is a network drive, which Docker Desktop can't use for the stack's files. Choose a folder on this computer."
            }
        }
        if ([IO.Directory]::Exists($resolvedDir) -and -not [IO.File]::Exists([IO.Path]::Combine($resolvedDir, $Marker)) -and -not (Test-LegacyStack $resolvedDir)) {
            if (@(Get-ChildItem -LiteralPath $resolvedDir -Force | Select-Object -First 1).Count -gt 0) {
                Exit-Install "$Given isn't empty and isn't a MindStone stack install (no $Marker file), so it was left alone. Choose a new or empty folder with -Dir."
            }
        }
        return @{ Dir = $resolvedDir; Home = $homeDir }
    }

    # Create the install folder, and check it is where Resolve-InstallDir resolved it.
    function Initialize-InstallDir {
        [void][IO.Directory]::CreateDirectory($S.InstallDir)
        $again = Resolve-PhysicalDir -Path $S.InstallDir
        if ($again.Code -ne 0 -or -not (Test-SamePath $again.Path $S.InstallDir)) {
            Exit-Install "$($S.InstallDir) changed while installing (a symbolic link or junction?); stopping."
        }
    }

    # -------------------------------------------------------------------------
    # Local checkouts (-Source, -ConsoleSource) and the Console's clone

    # A path as it goes into .env, where compose reads it: forward slashes, which
    # Docker Desktop takes on Windows too, so no backslash can be read as an escape.
    function ConvertTo-ComposePath([string]$Path) {
        if ($OnWindows) { return $Path.Replace('\', '/') }
        return $Path
    }

    # Whether a build context from .env is a local folder (an absolute path), not a git URL.
    function Test-LocalContext([string]$Context) {
        if (-not $Context) { return $false }
        if ($OnWindows) { return ($Context -match '^[A-Za-z]:[\\/]') }
        return $Context.StartsWith('/')
    }

    # Whether a path, in its .env form, holds only characters compose reads there as
    # they are. Spaces are allowed: a Windows home folder often has one.
    function Test-ComposePath([string]$Path) {
        if ($OnWindows) { return ($Path -cmatch '\A[A-Za-z]:/[A-Za-z0-9._/@+ -]*\z') }
        return ($Path -cmatch '\A/[A-Za-z0-9._/@+ -]*\z')
    }

    # -------------------------------------------------------------------------
    # The approved project folder (#613, docs/operations/SANDBOX.md, Project folder). For now -Project is refused
    # on every host ($ProjectNotYet, the first check after the parameters): it needs its Windows run and an NTFS
    # security pass first. Turning it on is removing that one check. What it then checks is below: the path rules and
    # the owner rule are functions of their inputs only, so scripts/test-install-project-rules.ps1 runs them now with
    # Windows-shaped paths, on any PowerShell. On macOS and Linux install-stack.sh is the one implementation.

    # A Windows path for comparing: backslashes, no trailing one (a drive's root keeps its own).
    function ConvertTo-ProjectRulePath([string]$Path) {
        $p = $Path.Replace('/', '\')
        while ($p.Length -gt 3 -and $p.EndsWith('\')) { $p = $p.Substring(0, $p.Length - 1) }
        return $p
    }

    # Whether PATH is ROOT or inside it, ignoring case as NTFS does.
    function Test-ProjectRuleInside([string]$Path, [string]$Root) {
        if (-not $Root) { return $false }
        $p = ConvertTo-ProjectRulePath $Path
        $r = ConvertTo-ProjectRulePath $Root
        if ([string]::Equals($p, $r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        return $p.StartsWith($r.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
    }

    # Why a resolved Windows path can't be the project folder, or '' when these rules allow it, in install-stack.sh's
    # order. CONTEXT holds what it is compared with: SystemRoot, ProgramFiles (a list: ProgramFiles,
    # ProgramFiles(x86), ProgramW6432), ProgramData, Home and InstallDir. Only strictly inside the install folder's
    # data\workspaces\ is allowed of the install folder and of a hidden folder in the home.
    function Get-ProjectPathRefusal([string]$Path, [hashtable]$Context) {
        $p = ConvertTo-ProjectRulePath $Path
        if ($p.StartsWith('\\')) { return 'it is a network folder (a UNC path), which Docker Desktop shares unreliably' }
        if ($p -notmatch '\A[A-Za-z]:\\') { return 'it is not a path on a drive of this computer' }
        if ($p.Replace('\', '/') -cnotmatch '\A[A-Za-z]:/[A-Za-z0-9._/@+ -]*\z') { return 'the path may hold only letters, digits, spaces and . _ / @ + -' }
        # A part that starts or ends with a space: Compose drops a value's trailing spaces when it reads .env, so it would
        # mount another folder than the one checked here (Windows drops them from a name, too).
        foreach ($part in $p.Split('\')) { if ($part -ne $part.Trim(' ')) { return "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space" } }
        if ($p -match '\A[A-Za-z]:\\\z') { return "it is a drive's root" }
        $system = @()
        foreach ($key in @('SystemRoot', 'ProgramFiles', 'ProgramData')) { if ($Context.ContainsKey($key)) { $system += @($Context[$key]) } }
        foreach ($folder in $system) {
            if ($folder -and (Test-ProjectRuleInside $p $folder)) { return "it is a system folder ($folder), or inside one" }
        }
        $workspaces = ''
        $install = ''
        if ($Context.ContainsKey('InstallDir') -and $Context.InstallDir) {
            $install = ConvertTo-ProjectRulePath ([string]$Context.InstallDir)
            $workspaces = $install + '\data\workspaces\'
        }
        $inWorkspaces = $workspaces -and $p.StartsWith($workspaces, [StringComparison]::OrdinalIgnoreCase)
        if ($Context.ContainsKey('Home') -and $Context.Home) {
            $homeDir = ConvertTo-ProjectRulePath ([string]$Context.Home)
            if (Test-ProjectRuleInside $homeDir $p) { return "it is a home folder ($homeDir), or contains one; use a folder of its own, such as $homeDir\projects\my-game" }
            if ($p.StartsWith($homeDir + '\.', [StringComparison]::OrdinalIgnoreCase) -and -not $inWorkspaces) {
                return "it is inside a hidden folder of $homeDir (one whose name starts with .); use a folder that isn't hidden, such as $homeDir\projects\my-game"
            }
            if (Test-ProjectRuleInside $p ($homeDir + '\AppData')) { return "it is $homeDir\AppData, or inside it; use a folder outside it, such as $homeDir\projects\my-game" }
        }
        if ($install) {
            if (Test-ProjectRuleInside $install $p) { return "it is the install folder ($install), or contains it; use a folder outside the install folder" }
            if ((Test-ProjectRuleInside $p $install) -and -not $inWorkspaces) { return "it is inside the install folder ($install); use a folder outside it, or one inside its data\workspaces\" }
        }
        return ''
    }

    # Why a folder with this owner (a SID) can't be the project folder, or ''. SYSTEM and TrustedInstaller own
    # Windows' own folders. The Administrators group isn't refused: an elevated administrator's own folders are owned
    # by it.
    function Get-ProjectOwnerRefusal([string]$OwnerSid) {
        if (-not $OwnerSid) { return "its owner can't be read" }
        if ($OwnerSid -eq 'S-1-5-18') { return 'it is owned by SYSTEM' }
        if ($OwnerSid -eq 'S-1-5-80-956008885-3425545058-1171148430-3159345312-2210911818') { return 'it is owned by TrustedInstaller' }
        return ''
    }

    # Why Docker's engine can't take a project folder, or '', from `docker info --format '{{json .SecurityOptions}}'` and
    # the endpoint (DOCKER_HOST, else the context's), as install-stack.sh refuses them.
    function Get-ProjectEngineRefusal([string]$SecurityOptions, [string]$Endpoint) {
        if (-not $SecurityOptions.Trim()) { return "Docker's engine couldn't be described (docker info --format failed), so the folder's ownership can't be set safely" }
        if ($SecurityOptions.Contains('name=rootless')) { return "rootless Docker isn't supported with a project folder yet" }
        if ($SecurityOptions.Contains('name=userns')) { return "Docker remaps user ids (userns-remap), so the agent's files would belong to ids the folder's owner can't delete; that isn't supported with a project folder" }
        if (-not $Endpoint.Trim()) { return "Docker's endpoint couldn't be read (docker context inspect failed)" }
        if ($Endpoint.Trim() -notmatch '\A(npipe|unix)://') { return "Docker runs on another machine ($($Endpoint.Trim())), where this path isn't this folder" }
        return ''
    }

    # Whether .GIT reaches the folder's own .git (a case-insensitive folder): it exists, and the folder has one entry
    # named .git in any case, not a .git and a separate .GIT (a case-sensitive folder), as install-stack.sh's -ef test.
    function Test-ProjectCaseless([string]$Dir) {
        if (-not [IO.Directory]::Exists([IO.Path]::Combine($Dir, '.GIT'))) { return $false }
        $entries = @([IO.Directory]::GetFileSystemEntries($Dir) | Where-Object { [IO.Path]::GetFileName($_) -ieq '.git' })
        return ($entries.Count -eq 1)
    }

    # Whether the repository in DIR has a submodule, from its files: a .gitmodules with an entry, a [submodule] section in
    # .git/config, or a .git/modules folder (the exec server also reads the index). Submodules aren't supported with a
    # project folder yet: the agent could change what a submodule points to, and git run in the folder would run its code.
    function Test-ProjectSubmodules([string]$Dir) {
        foreach ($file in @([IO.Path]::Combine($Dir, '.gitmodules'), [IO.Path]::Combine([IO.Path]::Combine($Dir, '.git'), 'config'))) {
            if ([IO.File]::Exists($file) -and ([IO.File]::ReadAllText($file) -match '(?im)^[ \t]*\[submodule')) { return $true }
        }
        return [IO.Directory]::Exists([IO.Path]::Combine([IO.Path]::Combine($Dir, '.git'), 'modules'))
    }

    # -Project on Windows: resolved (links and junctions followed), then refused with its reason, nothing written,
    # when it isn't usable. Sets $S.ProjectDir (its .env form) and $S.ProjectCaseless.
    function Resolve-ProjectDir([string]$Label, [string]$Given) {
        function Stop-Project([string]$Where, [string]$Reason) { Exit-Install "Refusing $Label (${Where}): $Reason. Nothing was changed." }
        if (-not $OnWindows) { Stop-Project $Given 'use install-stack.sh on macOS and Linux, which checks a folder against their rules' }
        $path = $Given
        if ($path.StartsWith('\\') -or $path.StartsWith('//')) { Stop-Project $path 'it is a network folder (a UNC path), which Docker Desktop shares unreliably' }
        if (-not [IO.Path]::IsPathRooted($path)) {
            $path = [IO.Path]::Combine((Get-Location -PSProvider FileSystem).ProviderPath, $path)
        } elseif ($path -notmatch '^[A-Za-z]:[\\/]') {
            $path = [IO.Path]::GetFullPath($path)
        }
        $kind = (Get-PathKind $path).Kind
        if ($kind -eq 'missing') { Stop-Project $path "it doesn't exist" }
        $resolved = Resolve-PhysicalDir -Path $path -FollowLast
        if ($resolved.Code -ne 0) { Stop-Project $path "it can't be resolved (a link or junction that can't be followed, or a part that isn't a folder)" }
        $dir = $resolved.Path
        if (-not [IO.Directory]::Exists($dir)) { Stop-Project $dir "it isn't a folder" }
        try { [void]@(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop | Select-Object -First 1) } catch { Stop-Project $dir "it can't be read by $env:USERNAME" }
        if ($dir.Length -gt 3) { $dir = $dir.TrimEnd('\', '/') }
        $driveType = ''
        try { $driveType = [string](New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($dir))).DriveType } catch { $driveType = '' }
        if ($driveType -eq 'Network') { Stop-Project $dir 'it is on a network drive, which Docker Desktop shares unreliably' }
        $context = @{
            SystemRoot = $env:SystemRoot
            ProgramFiles = @(@($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432) | Where-Object { $_ })
            ProgramData = $env:ProgramData
            Home = (Resolve-PhysicalDir -Path $HOME -FollowLast).Path
            InstallDir = $S.InstallDir
        }
        $why = Get-ProjectPathRefusal $dir $context
        if ($why) { Stop-Project $dir $why }
        $security = Invoke-Native -FilePath $S.Docker -ArgumentList @('info', '--format', '{{json .SecurityOptions}}') -Capture
        $securityText = ''
        if ($security.ExitCode -eq 0) { $securityText = [string]$security.Output }
        $endpoint = [string]$env:DOCKER_HOST
        if (-not $endpoint) {
            $inspected = Invoke-Native -FilePath $S.Docker -ArgumentList @('context', 'inspect', '--format', '{{.Endpoints.docker.Host}}') -Capture
            if ($inspected.ExitCode -eq 0) { $endpoint = [string]$inspected.Output }
        }
        $why = Get-ProjectEngineRefusal $securityText $endpoint
        if ($why) { Stop-Project $dir $why }
        $owner = ''
        try { $owner = (Get-Acl -LiteralPath $dir).GetOwner([System.Security.Principal.SecurityIdentifier]).Value } catch { $owner = '' }
        $why = Get-ProjectOwnerRefusal $owner
        if ($why) { Stop-Project $dir $why }
        $gitKind = (Get-PathKind ([IO.Path]::Combine($dir, '.git'))).Kind
        if ($gitKind -eq 'link') { Stop-Project $dir 'its .git is a symbolic link or junction (the read-only mount would follow it out of the folder): use a full clone' }
        if ($gitKind -eq 'missing') { Stop-Project $dir 'it has no .git: run git init there first' }
        if ($gitKind -ne 'dir') { Stop-Project $dir 'its .git is a file (a worktree checkout or a submodule): use a full clone' }
        if (Test-ProjectSubmodules $dir) { Stop-Project $dir "this repository has submodules, which a project folder doesn't support yet (the agent could change what a submodule points to, and git commands you run in the folder would then run its code); use a clone without submodules" }
        $S.ProjectDir = ConvertTo-ComposePath $dir
        $S.ProjectCaseless = Test-ProjectCaseless $dir
    }

    # A local checkout to build from: its physical path, in its .env form, after
    # checking it holds the files the installer and the build need. FLAG names where
    # the path came from: the parameter, or the .env setting a previous run (or a
    # hand edit) left.
    function Resolve-SourceDir([string]$Flag, [string]$Given, [string[]]$Files) {
        $path = $Given
        if (-not [IO.Path]::IsPathRooted($path)) {
            $path = [IO.Path]::Combine((Get-Location -PSProvider FileSystem).ProviderPath, $path)
        } elseif ($OnWindows -and $path -notmatch '^([A-Za-z]:[\\/]|\\\\)') {
            $path = [IO.Path]::GetFullPath($path)
        }
        $resolved = Resolve-PhysicalDir -Path $path -FollowLast
        if ($resolved.Code -ne 0 -or -not [IO.Directory]::Exists($resolved.Path)) { Exit-Install "$Flag ${Given}: not a folder that can be read." }
        $dir = $resolved.Path
        if ($dir.Length -gt [IO.Path]::GetPathRoot($dir).Length) { $dir = $dir.TrimEnd('\', '/') }
        if ($OnWindows -and $dir.StartsWith('\\')) {
            Exit-Install "$Flag ${dir}: a network folder, which Docker Desktop can't build from. Copy the checkout to a folder on this computer."
        }
        $composePath = ConvertTo-ComposePath $dir
        if (-not (Test-ComposePath $composePath)) {
            Exit-Install "$Flag ${dir}: the path may hold only letters, digits, spaces and . _ / @ + - (and \ on Windows). Copy or clone the checkout to such a path."
        }
        foreach ($file in @('Dockerfile') + $Files) {
            if (-not [IO.File]::Exists([IO.Path]::Combine($dir, $file))) { Exit-Install "$Flag ${dir}: no $file there. Give the top folder of the checkout." }
        }
        return $composePath
    }

    # A MindStone-Agent checkout that git made with core.autocrlf true (Git for
    # Windows' default before the repository set its own line endings) has CRLF line
    # endings, and its shell scripts then fail in the stack's Linux containers.
    function Assert-LfCheckout([string]$Flag, [string]$Dir) {
        $entrypoint = [IO.Path]::Combine($Dir, 'scripts/docker-gateway-entrypoint.sh')
        if ([IO.File]::Exists($entrypoint) -and ([IO.File]::ReadAllBytes($entrypoint) -contains 13)) {
            Exit-Install "$Flag ${Dir}: its files have Windows (CRLF) line endings, from git's core.autocrlf, and its shell scripts would fail in the stack's Linux containers. Check it out again with LF endings (this discards uncommitted changes): git -C '$Dir' config core.autocrlf false; git -C '$Dir' rm -r -q --cached .; git -C '$Dir' reset -q --hard. Or clone it again with: git clone -c core.autocrlf=false <repository>"
        }
    }

    # The one way this installer runs git (#613; scripts/check-git-sink.mjs fails on
    # any other), sealed as install-stack.sh's sgit is: no user or system git config
    # and none of git's repository-location variables; no template, hooks from a
    # hooks folder, fsmonitor, credential helper, SSH command, password program,
    # pager or ext:: transport, so none of the settings it turns off can run a
    # program, and the commands it runs fire none of the others
    # (scripts/smoke-git-seal.sh). (Proxies set in the environment,
    # HTTPS_PROXY and the like, still apply.) Files keep the line endings the
    # repository gives them, and Windows allows long paths.
    function Invoke-Git([string[]]$ArgumentList) {
        $all = @('-c', "core.hooksPath=$NullDevice", '-c', 'core.fsmonitor=false', '-c', 'credential.helper=', '-c', 'core.sshCommand=', '-c', 'protocol.ext.allow=never', '-c', 'core.autocrlf=false')
        if ($OnWindows) { $all += @('-c', 'core.longpaths=true') }
        return Invoke-Native -FilePath $S.Git -ArgumentList ($all + $ArgumentList) -Capture -SafeGit
    }

    # A git ref the installer accepts. The refs go into download URLs and into git:
    # no "..", which a URL path collapses into another repository, no leading "-",
    # no empty path segment.
    function Test-GitRef([string]$GitRef) {
        return ($GitRef -cmatch '\A[A-Za-z0-9._/-]+\z' -and -not $GitRef.StartsWith('-') -and -not $GitRef.Contains('..') -and -not $GitRef.Contains('//') -and -not $GitRef.StartsWith('/') -and -not $GitRef.EndsWith('/'))
    }

    # A ref the Console is cloned at: the refs the installer accepts, and nothing git
    # would read as an option or a range. A commit can be given in full (40 hex).
    function Test-CloneRef([string]$GitRef) {
        if (-not (Test-GitRef $GitRef) -or $GitRef.EndsWith('.lock')) { return $false }
        # A pull request's ref is whoever opened it, not a version of the Console.
        if ($GitRef.StartsWith('pull/') -or $GitRef.StartsWith('refs/pull/')) { return $false }
        if ($GitRef -cmatch '\A[0-9a-f]{40}\z') { return $true }
        return ((Invoke-Git @('check-ref-format', '--allow-onelevel', $GitRef)).ExitCode -eq 0)
    }

    # The commit a tag or branch of a repository is at (#461), asked of the repository
    # itself (git ls-remote, no API rate limit). A tag is preferred to a branch of the
    # same name, as git does; an annotated tag is followed to its commit. Returns the
    # commit, '' when the repository has no such tag or branch, or $null when it
    # couldn't be reached.
    function Resolve-GitRef([string]$GitUrl, [string]$GitRef) {
        $result = Invoke-Git @('ls-remote', $GitUrl, "refs/tags/$GitRef", "refs/tags/$GitRef^{}", "refs/heads/$GitRef")
        if ($result.ExitCode -ne 0) { return $null }
        $found = @{}
        foreach ($line in $result.Output.Split("`n")) {
            $parts = $line.Trim() -split '\s+'
            if ($parts.Count -eq 2 -and $parts[0] -cmatch '\A[0-9a-f]{40}\z') { $found[$parts[1]] = $parts[0] }
        }
        foreach ($name in @("refs/tags/$GitRef^{}", "refs/tags/$GitRef", "refs/heads/$GitRef")) {
            if ($found.ContainsKey($name)) { return $found[$name] }
        }
        return ''
    }

    # Deletes a folder and everything in it (git's read-only object files included),
    # if it is there. A link or junction is removed itself, never what it points to.
    function Clear-Tree([string]$Path) {
        $kind = (Get-PathKind $Path).Kind
        if ($kind -eq 'missing') { return }
        if ($kind -eq 'link' -or $kind -eq 'file') {
            try { [IO.Directory]::Delete($Path, $false) } catch { try { [IO.File]::Delete($Path) } catch { Write-Verbose "$Path could not be removed." } }
            return
        }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }

    # A shallow clone of the Console at the ref, into the install folder, replacing
    # the one an earlier run made. Returns the commit it is at.
    function Sync-ConsoleClone([string]$GitRef) {
        $dir = [IO.Path]::Combine($S.InstallDir, $ConsoleCloneName)
        $next = "$dir.new"
        if (-not (Test-CloneRef $GitRef)) { Exit-Install "Not a git ref the Console can be cloned at: $GitRef" }
        Clear-Tree $next
        $result = Invoke-Git @('init', '-q', '--template=', $next)
        if ($result.ExitCode -ne 0) { Exit-Install "git could not make ${next}: $($result.Errors.Trim())" }
        $result = Invoke-Git @('-C', $next, 'fetch', '-q', '--depth', '1', '--no-tags', $ConsoleGitUrl, $GitRef)
        if ($result.ExitCode -ne 0) {
            $why = (@($result.Errors.Trim().Split("`n") | Select-Object -Last 2) -join ' ').Replace("`r", '')
            Clear-Tree $next
            Exit-Install "The Console could not be fetched from $ConsoleGitUrl at $GitRef. $why"
        }
        $result = Invoke-Git @('-C', $next, '-c', 'advice.detachedHead=false', 'checkout', '-q', '--detach', 'FETCH_HEAD')
        if ($result.ExitCode -ne 0) {
            Clear-Tree $next
            Exit-Install "The Console at $GitRef could not be checked out. $($result.Errors.Trim())"
        }
        $commit = (Invoke-Git @('-C', $next, 'rev-parse', 'HEAD')).Output.Trim()
        foreach ($file in @('Dockerfile', 'mindstone/librechat.yaml', 'mindstone/.env.example')) {
            if (-not [IO.File]::Exists([IO.Path]::Combine($next, $file))) {
                Clear-Tree $next
                Exit-Install "The Console at $GitRef is not a MindStone Console checkout (no Dockerfile or mindstone/ files)."
            }
        }
        # Signed identity (#394): a Console that can't sign, with Users' agents on, is refused before it replaces the stack's.
        # (Refused or not decides whether the fetched files go: with Users' agents off, they replace the stack's as usual.)
        if ((Test-ConsoleSignsIdentity $next) -eq 'no') {
            try { Stop-ConsoleLockout } catch { Clear-Tree $next; throw }
        }
        Clear-Tree $dir
        if ((Get-PathKind $dir).Kind -ne 'missing') {
            Clear-Tree $next
            Exit-Install "$dir could not be replaced (a file held open, or a folder you can't delete?). Remove it and run this again."
        }
        try { [IO.Directory]::Move($next, $dir) } catch { Exit-Install "The Console's clone could not be moved into ${dir}: $($_.Exception.Message)" }
        if ((Invoke-Git @('-C', $dir, 'rev-parse', 'HEAD')).Output.Trim() -ne $commit) { Exit-Install "The Console's clone in $dir is not at $commit." }
        return $commit
    }

    # How a local checkout is shown: its path and the commit it is at.
    # Whether the host's git ignores GIT_NO_LAZY_FETCH, which Invoke-Git sets so that a
    # partial clone's missing objects aren't fetched (fetching runs the program the
    # checkout's configuration names). From git's source: 2.45.0 and later honor it,
    # and so do 2.39.4, 2.40.2, 2.41.1, 2.42.2, 2.43.4 and 2.44.1 and later in their
    # series; any other release ignores it. A suffix after the patch number
    # (.windows.1) doesn't count. A warning, not a refusal (as install-stack.sh's).
    function Show-GitLazyFetchWarning {
        $version = (Invoke-Git @('--version')).Output
        if ($version -match 'git version (\d+)\.(\d+)\.(\d+)') {
            $major = [int]$Matches[1]; $minor = [int]$Matches[2]; $patch = [int]$Matches[3]
            if ($major -gt 2 -or ($major -eq 2 -and $minor -ge 45)) { return }
            $fixed = @{ 39 = 4; 40 = 2; 41 = 1; 42 = 2; 43 = 4; 44 = 1 }
            if ($major -eq 2 -and $fixed.ContainsKey($minor) -and $patch -ge $fixed[$minor]) { return }
            Write-InstallWarning "git $major.$minor.$patch ignores GIT_NO_LAZY_FETCH (git 2.45.0 and later honor it, and so do 2.39.4, 2.40.2, 2.41.1, 2.42.2, 2.43.4 and 2.44.1 and later in their series): a git command the installer runs in a checkout that is a partial clone can then fetch the objects it lacks, running the program the checkout's configuration names for that. Update git, or give a full clone."
        }
    }

    function Get-SourceDescription([string]$Dir) {
        if ($OnWindows) { $Dir = $Dir.Replace('/', '\') }
        $commit = ''
        if ($S.Git) {
            $result = Invoke-Git @('-C', $Dir, '-c', "safe.directory=$Dir", 'rev-parse', '--short', 'HEAD')
            if ($result.ExitCode -eq 0) { $commit = $result.Output.Trim() }
        }
        if (-not $commit) { return "$Dir (local folder, not a git checkout)" }
        # Nothing about changes in it: telling a changed file from the committed one can
        # make git compare their contents, through the clean filter the checkout's
        # configuration names (as install-stack.sh's describe_source).
        return "$Dir (local checkout at $commit)"
    }

    # The commands that delete what the installer created, and nothing else.
    function Show-DeleteCommand([string]$Project, [bool]$MongoInVolume) {
        $volumes = "${Project}_gateway-runtime ${Project}_pi-agent ${Project}_pi-sessions ${Project}_console-data ${Project}_meili-data ${Project}_sandbox-token ${Project}_egress-config ${Project}_skill-files"
        if ($MongoInVolume) { $volumes += " ${Project}_$MongoVolume" }
        $dirQ = Format-Quoted $S.InstallDir
        $files = (($CreatedFiles | ForEach-Object { Format-Quoted $_ }) -join ', ')
        Write-Host @"
To delete the stack's data as well, which can't be undone:
  docker volume rm $volumes
  docker volume rm ${Project}_ollama-models    # only if you used -WithOllama
  Set-Location -LiteralPath $dirQ
  Remove-Item -LiteralPath 'data', '$ConsoleCloneName', '$ConsoleCloneName.new' -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $files -Force -ErrorAction SilentlyContinue
  Get-ChildItem -File -Force | Where-Object { `$_.Name -like 'compose.yml.bak.*' -or `$_.Name -like 'librechat.yaml.bak.*' -or `$_.Name -like 'console.env.example.bak.*' -or `$_.Name -like 'compose.project.yml.bak.*' -or `$_.Name -like 'compose.project-caseless.yml.bak.*' } | Remove-Item -Force
  Set-Location ..; [IO.Directory]::Delete($dirQ)
(Only the files the installer made are deleted; the last command then fails, and
leaves the folder, if you added files of your own such as compose.override.yml.)
"@
    }

    # -------------------------------------------------------------------------
    # The admin account

    # An email the Console accepts (its zod check), without quotes: the local part
    # is letters, digits and _ + - ., with no dot first, last or doubled.
    function Test-AdminEmail([string]$Email) {
        return ($Email -cmatch '\A[A-Za-z0-9_+-]([A-Za-z0-9_+.-]*[A-Za-z0-9_+-])?@([A-Za-z0-9][A-Za-z0-9-]*\.)+[A-Za-z]{2,}\z' -and -not $Email.Contains('..'))
    }

    function Test-AdminName([string]$Name) {
        return ($Name.Length -ge 3 -and $Name.Length -le 80 -and $Name -notmatch '[\x00-\x1F\x7F]')
    }

    # The Console's username from an email's local part: letters, digits, . and _
    # (the Console refuses "--", "/", "=" and quotes). Too short: a longer one.
    function Get-AdminUsername([string]$Email) {
        $local = $Email.Split('@')[0].ToLowerInvariant()
        $name = [regex]::Replace($local, '[^a-z0-9._]', '_')
        if ($name.Length -gt 60) { $name = $name.Substring(0, 60) }
        if ($name.Length -lt 2) { $name = Get-FallbackUsername $name }
        return $name
    }

    function Get-FallbackUsername([string]$Name) {
        # The name (or "admin") with an underscore and 4 random characters.
        if (-not $Name) { $Name = 'admin' }
        return "${Name}_$(Get-RandomHex 2)"
    }

    # A value from the Console's database, read in the mongodb container (the
    # gateway isn't on its network). EXPRESSION is a mongosh expression; the values
    # put in it are checked above to hold no quotes. Retries while MongoDB starts.
    function Get-MongoValue([string]$Expression) {
        for ($attempt = 0; $attempt -lt 10; $attempt++) {
            $result = Invoke-Compose -Capture -ArgumentList @('exec', '-T', '-e', 'HOME=/tmp', 'mongodb', 'mongosh', '--quiet', '--norc', 'MindStoneConsole', '--eval', "print('OK:' + ($Expression))")
            $found = $null
            foreach ($line in $result.Output.Split("`n")) {
                $line = $line.TrimEnd("`r")
                if ($line.StartsWith('OK:')) { $found = $line.Substring(3) }
            }
            if ($null -ne $found) { return $found }
            Start-Sleep -Seconds 3
        }
        Exit-Install "Could not read the Console's accounts in MongoDB. The stack is running; re-run this command to try again."
    }

    # The role of the account with this email, or "none".
    function Get-AccountRole([string]$Email) {
        return Get-MongoValue "(db.users.findOne({ email: '$Email' }) || {}).role || 'none'"
    }

    # The command that makes the account with this email a Console admin (printed, not run).
    function Get-PromoteCommand([string]$Email) {
        $eval = "db.users.updateOne({ email: ''$Email'' }, { `$set: { role: ''ADMIN'' } })"
        return "Set-Location -LiteralPath $(Format-Quoted $S.InstallDir); docker compose exec -T -e HOME=/tmp mongodb mongosh --quiet MindStoneConsole --eval '$eval'"
    }

    # The HTTP status of a sign-in to the Console (0 when it didn't answer). The
    # body is sent as UTF-8 bytes: Windows PowerShell 5.1 would send a string body
    # as ISO-8859-1. Nothing of the request or response is printed.
    function Test-ConsoleSignIn([string]$Url, [string]$Email, [string]$Secret) {
        $body = $Utf8NoBom.GetBytes((@{ email = $Email; password = $Secret } | ConvertTo-Json -Compress))
        try {
            $response = Invoke-WebRequest -Uri $Url -Method Post -Body $body -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 30
            return [int]$response.StatusCode
        } catch {
            $failed = $_.Exception
            if ($null -ne $failed -and ($failed.PSObject.Properties.Name -contains 'Response') -and $null -ne $failed.Response) {
                return [int]$failed.Response.StatusCode
            }
            return 0
        } finally {
            # $Error can still hold the request's parameters: empty the bytes themselves.
            if ($null -ne $body) { [Array]::Clear($body, 0, $body.Length) }
            $body = $null
        }
    }

    # Signs in to the Console once, as the admin will, so a password that didn't
    # arrive as typed is found now. Only 404 and 422 mean the Console refused the
    # email and password: that stops the install (no marker, so a re-run reports
    # the account as existing). No answer or a server error is tried once more.
    # Anything else (a timeout, 403, 429, 5xx) means sign-in couldn't be checked:
    # a warning, and the install goes on; a 403 is named as a Console setting, since
    # a password reset can't help there. Returns 'ok' or 'unchecked'.
    function Confirm-AdminSignIn([string]$Url, [string]$Email, [string]$Secret, [string]$OpenUrl, [string]$ResetCommand) {
        $status = Test-ConsoleSignIn $Url $Email $Secret
        if ($status -eq 0 -or $status -ge 500) {
            Start-Sleep -Seconds 5
            $status = Test-ConsoleSignIn $Url $Email $Secret
        }
        if ($status -eq 200) { return 'ok' }
        if ($status -eq 404 -or $status -eq 422) {
            Exit-Install "The admin account $Email was created with role ADMIN, but the Console refused its password when the installer signed in (HTTP $status), so the password didn't reach the Console as it should. Set a new one, then sign in at ${OpenUrl}: $ResetCommand"
        }
        if ($status -eq 403) {
            # 403 is a Console setting, not the password: email sign-in turned off
            # (ALLOW_EMAIL_LOGIN=false). A reset can't help. (LDAP answers 404/422.)
            Write-InstallWarning "The admin account $Email was created with role ADMIN, but the Console's settings refused email sign-in (HTTP 403), so its password couldn't be checked. Email sign-in may be turned off (ALLOW_EMAIL_LOGIN=false). Sign in at $OpenUrl the way this Console is set up."
            return 'unchecked'
        }
        $what = "HTTP $status"
        if ($status -eq 0) { $what = 'no answer' }
        Write-InstallWarning "The admin account $Email was created with role ADMIN, but signing in to check its password couldn't be done ($what). Sign in at $OpenUrl yourself; if the password is refused, set a new one with: $ResetCommand"
        return 'unchecked'
    }

    # Whether this session can ask questions: a console that isn't redirected, and
    # PowerShell not started with -NonInteractive.
    function Test-Interactive {
        if (-not [Environment]::UserInteractive) { return $false }
        try { if ([Console]::IsInputRedirected) { return $false } } catch { return $false }
        foreach ($arg in [Environment]::GetCommandLineArgs()) {
            if ($arg -match '^[-/]noni') { return $false }
        }
        return $true
    }

    # -------------------------------------------------------------------------
    # Ports

    # Whether something answers on 127.0.0.1:PORT.
    function Test-PortInUse([int]$Port) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $pending = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
            if (-not $pending.AsyncWaitHandle.WaitOne(1000)) { return $false }
            try { $client.EndConnect($pending); return $true } catch { return $false }
        } finally {
            $client.Close()
        }
    }

    # Whether 127.0.0.1:PORT can be listened on. On Windows a port can be free and
    # still reserved (Hyper-V and WinNAT exclude ranges), and Docker then can't use it.
    function Test-PortBindable([int]$Port) {
        $listener = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), $Port
        try {
            $listener.Start()
            return $true
        } catch {
            return $false
        } finally {
            try { $listener.Stop() } catch { Write-Verbose 'The listener was not started.' }
        }
    }

    # Whether this stack's own containers publish 127.0.0.1:PORT (a re-run).
    function Test-PortOwnedByStack([int]$Port) {
        $result = Invoke-Native -FilePath $S.Docker -Capture -ArgumentList @('ps', '--filter', "label=com.docker.compose.project=$($S.Project)", '--format', '{{.Ports}}')
        return ($result.ExitCode -eq 0 -and $result.Output.Contains("127.0.0.1:$Port->"))
    }

    # A compose project belongs to one install folder (#483). Compose labels every container with
    # the folder it ran for (com.docker.compose.project.working_dir: the install folder, which
    # Invoke-Compose passes as --project-directory). Containers of this project from another folder,
    # from one that no longer exists, or with no folder recorded stop the run before anything is
    # written or started. Stopped containers count (-a). Both sides are compared as physical paths
    # (links and junctions followed; case ignored on Windows), one line at a time. An update of the
    # same folder goes on as before.
    function Assert-ProjectOwner([string]$Name) {
        $here = $S.InstallDir
        if ([IO.Directory]::Exists($here)) {
            $again = Resolve-PhysicalDir -Path $here -FollowLast
            if ($again.Code -ne 0) { Exit-Install "$($S.InstallDir) can't be read." }
            $here = $again.Path
        }
        $listed = Invoke-Native -FilePath $S.Docker -Capture -ArgumentList @('ps', '-a', '--filter', "label=com.docker.compose.project=$Name", '--format', 'dir={{.Label "com.docker.compose.project.working_dir"}}')
        if ($listed.ExitCode -ne 0) {
            $why = ($listed.Errors + ' ' + $listed.Output).Trim()
            if ($why) { $why = ": $why" }
            Exit-Install "The installer couldn't list Docker's containers to check that the project name $Name isn't another install's (docker ps -a failed with exit code $($listed.ExitCode)$why). Nothing was changed."
        }
        foreach ($line in ($listed.Output -split "\r?\n")) {
            # The split takes off the line ending (CR); a space is part of the folder. docker prints one
            # dir= line per container: a line without it is the rest of a label that holds a line break.
            if (-not $line) { continue }
            if (-not $line.StartsWith('dir=', [StringComparison]::Ordinal)) {
                Exit-Install "A container in Docker carries the compose project name $Name with a folder label the installer can't read (it holds a line break), so it can't tell which install it belongs to. Install this one under another name: `$env:MINDSTONE_PROJECT = '<another name>'. Nothing was changed."
            }
            $dir = $line.Substring(4)
            if (-not $dir) {
                Exit-Install "A container in Docker carries the compose project name $Name but no folder label, so the installer can't tell which install it belongs to. Install this one under another name: `$env:MINDSTONE_PROJECT = '<another name>'. Nothing was changed."
            }
            $found = Resolve-PhysicalDir -Path $dir -FollowLast
            # This install's own folder, deleted since and installed into again, is still this folder: the
            # label is the very path this run installs into, and it goes on, as an update does. Only that
            # exact path counts (case ignored on Windows): no link or ".." is followed here.
            if (-not [IO.Directory]::Exists($dir) -and (Test-SamePath $dir $here)) { continue }
            if ($found.Code -ne 0 -or -not [IO.Directory]::Exists($found.Path)) {
                # A folder this installer can't open: deleted, or another user's, or on Windows or WSL, or on another
                # machine using this Docker. While that stack runs (or when docker can't say), no removal is offered:
                # it would stop a live stack, which is what this check is for.
                $running = Invoke-Native -FilePath $S.Docker -Capture -ArgumentList @('ps', '-q', '--filter', "label=com.docker.compose.project=$Name")
                if ($running.ExitCode -ne 0) {
                    Exit-Install "A MindStone stack named $Name is in Docker, installed at $dir, a folder this installer can't open from here, and docker ps couldn't say whether it is running. Install this one under another name: `$env:MINDSTONE_PROJECT = '<another name>', which leaves that stack alone. Nothing was changed."
                }
                if (([string]$running.Output).Trim()) {
                    Exit-Install "A MindStone stack named $Name is running in Docker, installed at $dir, a folder this installer can't open from here (another user's, on Windows or WSL, on another machine using this Docker, or deleted). Install this one under another name: `$env:MINDSTONE_PROJECT = '<another name>', which leaves that stack alone. If that is this install, moved here while it ran, stop its containers and run this again: you'll be offered their removal, and its data volumes are used again. Nothing was changed."
                }
                Exit-Install "A MindStone stack named $Name is in Docker, installed at $dir, a folder that no longer exists (or can't be read). Install this one under another name: `$env:MINDSTONE_PROJECT = '<another name>', which leaves that stack alone. Or remove the old stack's containers first: docker rm -f (docker ps -aq --filter `"label=com.docker.compose.project=$Name`") (its data volumes ${Name}_* are kept). If you moved that install here, remove its containers with that command and run this again: its data volumes are used again. Nothing was changed."
            }
            if (-not (Test-SamePath $found.Path $here)) {
                Exit-Install "A MindStone stack named $Name is already installed at $dir. Update that one (run this installer with -Dir $(Format-Quoted $dir)), or install this one under another name: `$env:MINDSTONE_PROJECT = '<another name>'. Nothing was changed."
            }
        }
    }

    function Test-TruthyEnv([string]$Name) {
        $value = [Environment]::GetEnvironmentVariable($Name)
        return ($null -ne $value -and $value -match '^(1|true|yes|on)$')
    }

    # -------------------------------------------------------------------------
    # Signed identity (#394, docs/gateway/SIGNED_IDENTITY.md). The Console signs the identity it forwards with a key
    # only it holds (console.env's MINDSTONE_IDENTITY_SIGNING_KEY); the gateway verifies with the public half. Both
    # are set up here, in one run, and only when the Console and the gateway being installed both support it.
    $GatewayIdentityMarker = 'deploy/markers/signed-identity-v1'
    # Run with node in the Console image just built, which reads console.env: prints NO_SIGNER when the image doesn't
    # carry the signer's marker (a Console older than signed identity), NO_KEY when console.env has no usable key, and
    # otherwise the public key and its id. Never the private key. install-stack.sh runs the same script.
    $DeriveConsoleKeyJs = @'
const fs = require("fs");
const crypto = require("crypto");
if (!fs.existsSync("/app/packages/api/markers/signed-identity-signer-v1")) {
  console.log("NO_SIGNER");
  process.exit(0);
}
const match = /^ed25519-priv:([A-Za-z0-9+/]{43}=)$/.exec(process.env.MINDSTONE_IDENTITY_SIGNING_KEY || "");
const seed = match ? Buffer.from(match[1], "base64") : Buffer.alloc(0);
if (seed.length !== 32) {
  console.log("NO_KEY");
  process.exit(0);
}
try {
  const privateKey = crypto.createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]), format: "der", type: "pkcs8" });
  const spki = crypto.createPublicKey(privateKey).export({ format: "der", type: "spki" });
  const raw = spki.subarray(spki.length - 32);
  console.log("PUBLIC_KEY=ed25519:" + raw.toString("base64"));
  console.log("KEY_ID=" + crypto.createHash("sha256").update(raw).digest("hex").slice(0, 16));
} catch {
  console.log("NO_KEY");
}
'@
    # Run with node in this install's gateway image, its data volume mounted read-only at /v, no network: whether
    # Users' agents are on (multiUser.enabled true, as the gateway reads it). Prints on, off (no config yet), or
    # "unknown: " and why.
    $UsersAgentsJs = @'
const fs = require("fs");
let text;
try {
  text = fs.readFileSync("/v/data/config.json", "utf8");
} catch (error) {
  console.log(error && error.code === "ENOENT" ? "off" : "unknown: it couldn't be opened (" + ((error && error.code) || "error") + ")");
  process.exit(0);
}
let config;
try {
  config = JSON.parse(text.replace(/^\uFEFF/, ""));
} catch {
  console.log("unknown: it doesn't parse as JSON");
  process.exit(0);
}
console.log(config && config.multiUser && config.multiUser.enabled === true ? "on" : "off");
'@

    # Run with node in the MindStone-Agent image just built, in its working folder: whether it carries the gateway's
    # verifier (signed identity's code, packages/mindstone-gateway/dist/identity-signature.js). Prints HAS_VERIFIER or
    # NO_VERIFIER. This covers a build context or a compose.override.yml that the files' marker can't speak for.
    $GatewayVerifierJs = @'
const fs = require("fs");
console.log(fs.existsSync("packages/mindstone-gateway/dist/identity-signature.js") ? "HAS_VERIFIER" : "NO_VERIFIER");
'@

    # $Bytes bytes of randomness, as base64.
    function Get-RandomBase64([int]$Bytes) {
        $buffer = New-Object byte[] $Bytes
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($buffer) } finally { $rng.Dispose() }
        return [Convert]::ToBase64String($buffer)
    }

    # Whether the MindStone-Agent being installed verifies signed identity: its files (a local checkout, or GitHub at
    # the pinned ref) carry the marker. Returns 'yes' or 'no', or $null when GitHub can't be reached.
    function Test-GatewayVerifiesIdentity([string]$Files) {
        if ($Files -notmatch '^https?://') {
            if ([IO.File]::Exists("$Files/$GatewayIdentityMarker")) { return 'yes' }
            return 'no'
        }
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                [void](Invoke-WebRequest -Uri "$Files/$GatewayIdentityMarker" -UseBasicParsing -TimeoutSec 60)
                return 'yes'
            } catch {
                $status = $null
                try { $status = [int]$_.Exception.Response.StatusCode } catch { $status = $null }
                if ($status -eq 404) { return 'no' }
                if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
            }
        }
        return $null
    }

    # Whether the Console being installed signs identity: its files (a local checkout, the installer's clone, or
    # GitHub at the pinned ref) carry the signer's marker. Returns 'yes' or 'no', or $null when GitHub can't be reached.
    $ConsoleSignerMarker = 'packages/api/markers/signed-identity-signer-v1'
    function Test-ConsoleSignsIdentity([string]$Files) {
        if ($Files -notmatch '^https?://') {
            if ([IO.File]::Exists("$Files/$ConsoleSignerMarker")) { return 'yes' }
            return 'no'
        }
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                [void](Invoke-WebRequest -Uri "$Files/$ConsoleSignerMarker" -UseBasicParsing -TimeoutSec 60)
                return 'yes'
            } catch {
                $status = $null
                try { $status = [int]$_.Exception.Response.StatusCode } catch { $status = $null }
                if ($status -eq 404) { return 'no' }
                if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
            }
        }
        return $null
    }

    # The gateway image a read of its volume runs (#842): the one its containers use; else the image the stack builds
    # by the name the build's rollback gives it, its image: in the resolved config (compose.override.yml's included);
    # else Compose's own name, <project>-gateway (an override not built yet, before this run's build). Only an image
    # docker has; '' when there is none.
    function Get-GatewayReadImage {
        $configLines = @()
        if ([IO.File]::Exists([IO.Path]::Combine($S.InstallDir, 'compose.yml'))) {
            $images = Invoke-Compose -Capture -ArgumentList @('images', '-q', 'gateway')
            if ($images.ExitCode -eq 0) {
                $image = @($images.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 1
                if ($image) { return $image }
            }
            $config = Invoke-Compose -Capture -ArgumentList @('config', '--format', 'json', '--no-env-resolution')
            if ($config.ExitCode -eq 0) { $configLines = @($config.Output -split "`n" | ForEach-Object { $_.TrimEnd("`r") }) }
        }
        $name = Get-ServiceImage $configLines 'gateway'
        if ($name) {
            $named = Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'inspect', $name) -Capture
            if ($named.ExitCode -eq 0) { return $name }
        }
        $named = Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'inspect', "$($S.Project)-gateway") -Capture
        if ($named.ExitCode -eq 0) { return "$($S.Project)-gateway" }
        return ''
    }

    # Whether Users' agents are on in this install's gateway: on, off, or "unknown: " and why. Off when it has no data
    # volume yet (a fresh install has no flag).
    # Read with its own gateway image (Get-GatewayReadImage), without network.
    function Get-UsersAgentsState {
        $volume = "$($S.Project)_gateway-runtime"
        $inspect = Invoke-Native -FilePath $S.Docker -ArgumentList @('volume', 'inspect', $volume) -Capture
        if ($inspect.ExitCode -ne 0) { return 'off' }
        $image = Get-GatewayReadImage
        if (-not $image) { return 'unknown: there is no gateway image to read it with' }
        $read = Invoke-Native -FilePath $S.Docker -ArgumentList @('run', '--rm', '-i', '--network', 'none', '--entrypoint', 'node', '-v', "${volume}:/v:ro", $image, '-') -Capture -InputText $UsersAgentsJs
        $answer = ''
        if ($read.ExitCode -eq 0) { $answer = $read.Output.Trim() }
        if ($answer -ceq 'on' -or $answer -ceq 'off' -or $answer.StartsWith('unknown: ', [StringComparison]::Ordinal)) { return $answer }
        return "unknown: the gateway image couldn't read the volume"
    }

    # -UsersAgents (#555): set for a fresh install only. An install whose gateway volume holds a config is switched in
    # the Console or with mindstone config instead; the sentence is scripts/stack-users-agents.mjs's (install-stack.sh
    # has it too).
    $UsersAgentsExistingText = "This install's gateway already has a config, so the installer doesn't change Users' agents here. Turn them on or off in the Console (Settings, Users' agents), or on the gateway host with mindstone config --section multiUser (on the Docker stack: docker compose exec gateway ./scripts/mindstone config --section multiUser). Nothing was changed."
    # Run with node in this install's gateway image, its data volume mounted read-only at /v, no network: whether the
    # volume holds a gateway config (a link counts, as init-runtime counts it). Prints present, absent, or unknown.
    $GatewayConfigJs = @'
const fs = require("fs");
try {
  fs.lstatSync("/v/data/config.json");
  console.log("present");
} catch (error) {
  console.log(error && error.code === "ENOENT" ? "absent" : "unknown");
}
'@
    # Whether this install's gateway volume holds a config, read before anything is written: present, absent (no
    # volume, or no config in it), or unknown (no image to read it with, or the read failed). Only present refuses
    # here; the gateway image just built checks again after the build (Invoke-UsersAgentsStep check).
    function Get-GatewayConfigState {
        $volume = "$($S.Project)_gateway-runtime"
        $inspect = Invoke-Native -FilePath $S.Docker -ArgumentList @('volume', 'inspect', $volume) -Capture
        if ($inspect.ExitCode -ne 0) { return 'absent' }
        $image = Get-GatewayReadImage
        if (-not $image) { return 'unknown' }
        $read = Invoke-Native -FilePath $S.Docker -ArgumentList @('run', '--rm', '-i', '--network', 'none', '--entrypoint', 'node', '-v', "${volume}:/v:ro", $image, '-') -Capture -InputText $GatewayConfigJs
        $answer = ''
        if ($read.ExitCode -eq 0) { $answer = $read.Output.Trim() }
        if ($answer -ceq 'present' -or $answer -ceq 'absent') { return $answer }
        return 'unknown'
    }
    # What -UsersAgents changes, before it is applied (#555): the sentences the check step gave (core's, by what the
    # plan does: turnOnBeforeFirstStart for turning on, turnOff for turning off, none when it changes nothing). Only a
    # check that passed gives any, so a refusal shows none.
    function Write-UsersAgentsSays([string]$Value) {
        $says = @($S.UsersAgentsSays | Where-Object { $_ })
        if ($says.Count -eq 0) { return }
        Write-InstallLog "What -UsersAgents $Value changes:"
        foreach ($say in $says) { Write-InstallLog "  $say" }
    }
    # Invoke-UsersAgentsStep check|apply on|off KEY: scripts/stack-users-agents.mjs in the gateway image just built,
    # against the install's volume, with KEY as the Console's key (the one this run has just set up; empty is no key).
    # Both runs are given it on their command line, ahead of gateway.env, which is written only after the step, so a
    # refusal or a stop here leaves gateway.env as it was. check runs with the image's node only (no entrypoint) and
    # writes nothing; apply runs through the entrypoint, which writes config.json and the Console's key first, then
    # core's applyUsersAgentsChange. A refusal stops the run with core's sentence (the rollback is still armed). An
    # image without the step (older than -UsersAgents) stops it too. A check that answers unchanged (a rerun with the
    # value the install already has) sets $S.UsersAgentsUnchanged, and then nothing is applied.
    function Invoke-UsersAgentsStep([string]$Mode, [string]$Value, [string]$PublicKey) {
        if ($Mode -ceq 'check') {
            $step = Invoke-Compose -Capture -ArgumentList @('run', '--rm', '--no-deps', '-e', "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$PublicKey", '-T', '--entrypoint', 'node', 'gateway', 'scripts/stack-users-agents.mjs', 'check', $Value)
        } else {
            $step = Invoke-Compose -Capture -ArgumentList @('run', '--rm', '--no-deps', '-e', "MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS=$PublicKey", '-T', 'gateway', 'node', 'scripts/stack-users-agents.mjs', 'apply', $Value)
        }
        $lines = @(("$($step.Output)`n$($step.Errors)") -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
        $line = @($lines | Where-Object { $_ -cmatch '\AUSERS_AGENTS_(OK|REFUSED) ' }) | Select-Object -Last 1
        if ($line -and $line.StartsWith('USERS_AGENTS_OK ', [StringComparison]::Ordinal) -and $step.ExitCode -eq 0) {
            # The check's "what changes" sentences (core's), shown by Write-UsersAgentsSays before the change is applied.
            if ($Mode -ceq 'check') { $S.UsersAgentsSays = @($lines | Where-Object { $_.StartsWith('USERS_AGENTS_SAYS ', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring('USERS_AGENTS_SAYS '.Length) }) }
            if ($Mode -ceq 'check' -and $line.Contains('"unchanged":true')) { $S.UsersAgentsUnchanged = $true }
            return
        }
        # An apply that didn't finish: the entrypoint writes config.json before the change runs, so the volume may hold
        # a config now. Say what it holds, as read from it.
        $volumeNote = ''
        if ($Mode -ceq 'apply') { $volumeNote = " The gateway's data volume may now hold a config, with Users' agents read as $(Get-UsersAgentsState); a run of the installer without -UsersAgents starts with it." }
        if ($line -and $line.StartsWith('USERS_AGENTS_REFUSED ', [StringComparison]::Ordinal)) {
            $rest = $line.Substring('USERS_AGENTS_REFUSED '.Length)
            $space = $rest.IndexOf(' ')
            Exit-Install "-UsersAgents ${Value}: $($rest.Substring($space + 1))$volumeNote"
        }
        $tail = (@($lines | Where-Object { $_ }) | Select-Object -Last 3) -join ' '
        # An apply with no answer, or one that exited non-zero: the check just ran the same script in the same image, so
        # it isn't an older image; the change didn't finish.
        if ($Mode -ceq 'apply') { Exit-Install "-UsersAgents ${Value}: the change didn't finish in the MindStone-Agent image just built (docker compose run gateway exited $($step.ExitCode)): $tail$volumeNote" }
        Exit-Install "-UsersAgents ${Value}: the MindStone-Agent image just built couldn't set Users' agents (docker compose run gateway exited $($step.ExitCode); it may be older than this option): $tail"
    }

    # A run that stops between the start of the build and the stack's start (#394: a refusal, a failed build, a crash,
    # an interrupt): the stack's images go back to the ids they had before it (a tag the build added is taken off), and
    # .env, compose.yml, librechat.yaml and console.env.example to what they were, so a later `docker compose up` (or
    # the Console's restart, which reads librechat.yaml) runs what was running, never what was refused. The install
    # records them and arms this from just before the build until gateway.env has its key.
    # A run that stops earlier, after the stack's files are fetched and before the build (#590: a failed download, the
    # secrets count, the images that can't be read, a crash, Ctrl-C), puts back the files only: the install arms that
    # part ($S.RollbackFilesArmed) from the fetch, and the finally runs it. Both are cleared before the stack starts.
    $RollbackFiles = @('compose.yml', 'librechat.yaml', 'console.env.example')
    # The project folder's files (#613): put back, or removed when they weren't there before the run.
    $RollbackFiles += @('compose.project.yml', 'compose.project-caseless.yml')
    function Undo-RefusedBuild {
        $S.RollbackArmed = $false
        $S.RollbackFilesArmed = $false
        # Each tag is then read back: what docker says it names now, not whether the command succeeded (the image it
        # should name may be gone). One that isn't back, or that docker can't read back, is named, and the stack isn't
        # called as it was.
        $failedImages = ''
        foreach ($entry in @($S.RollbackImages)) {
            if ($entry.Id) {
                [void](Invoke-Native -FilePath $S.Docker -ArgumentList @('tag', $entry.Id, $entry.Name) -Capture)
            } else {
                [void](Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'rm', $entry.Name) -Capture)
            }
            $nowId = Get-ImageId $entry.Name
            if ($null -eq $nowId) { $nowId = '(unreadable)' }
            if ($nowId -ceq $entry.Id) { continue }
            $failedImages += " $($entry.Name)"
            if ($entry.Id) {
                Write-InstallWarning "The image $($entry.Name) couldn't be put back to $($entry.Id): tag it back before the next docker compose up."
            } else {
                Write-InstallWarning "The image $($entry.Name) couldn't be taken off (it wasn't there before this run): remove it before the next docker compose up."
            }
        }
        if ((Restore-SavedFiles) -and -not $failedImages) {
            Write-InstallLog "Nothing was stopped or started: the stack's images, .env, compose.yml, librechat.yaml and console.env.example are as they were before this run."
        }
    }

    # A run that stops after the stack's files are fetched and before the build (#590): the files only. Nothing was built.
    function Undo-FetchedFiles {
        $S.RollbackFilesArmed = $false
        if (Restore-SavedFiles) {
            Write-InstallLog 'Nothing was built, stopped or started: .env, compose.yml, librechat.yaml and console.env.example are as they were before this run.'
        }
    }

    # .env and the files the run downloaded, from the copies the install saved (byte for byte; .env's before this run
    # first wrote it): each written beside itself, then renamed over it, so a file is the old one or the run's, never
    # part of one (a full disk). A file that can't be put back doesn't stop the others; then the saved copies (.env's
    # among them) are kept and named, and this returns $false.
    function Restore-SavedFiles {
        $failed = ''
        $savedEnv = ''
        if ($S.RollbackFilesDir) { $savedEnv = [IO.Path]::Combine($S.RollbackFilesDir, '.env') }
        if ($savedEnv -and [IO.File]::Exists($savedEnv) -and $S.EnvFile -and [IO.File]::Exists($S.EnvFile)) {
            try {
                [IO.File]::Copy($savedEnv, "$($S.EnvFile).rollback", $true)
                Move-RollbackFile "$($S.EnvFile).rollback" $S.EnvFile
            } catch {
                try { [IO.File]::Delete("$($S.EnvFile).rollback") } catch { Write-Verbose 'The partial copy could not be removed.' }
                $failed += ' .env'
            }
        }
        if ($S.RollbackFilesDir -and $S.InstallDir) {
            foreach ($file in $RollbackFiles) {
                $kept = [IO.Path]::Combine($S.RollbackFilesDir, $file)
                $target = [IO.Path]::Combine($S.InstallDir, $file)
                try {
                    if ([IO.File]::Exists($kept)) {
                        [IO.File]::Copy($kept, "$target.rollback", $true)
                        Move-RollbackFile "$target.rollback" $target
                    } elseif ([IO.File]::Exists($target)) {
                        [IO.File]::Delete($target)
                    }
                } catch {
                    try { [IO.File]::Delete("$target.rollback") } catch { Write-Verbose 'The partial copy could not be removed.' }
                    $failed += " $file"
                }
            }
        }
        if ($failed) {
            Write-Host '[MindStone install error] ' -ForegroundColor Red -NoNewline
            Write-Host "Nothing was stopped or started, but$failed couldn't be put back: the copies from before this run are in $($S.RollbackFilesDir). Copy them into $($S.InstallDir) before the next docker compose up or Console restart."
            # Kept: the finally removes the folder only while this names it.
            $S.RollbackFilesDir = ''
            return $false
        }
        return $true
    }

    # The id of the image a tag names, or '' when docker says there is no such image. $null when docker can't say (the
    # daemon not answering, say): a failed inspect counts as "no such image" only when docker says so, since both exit 1.
    function Get-ImageId([string]$Name) {
        $inspected = Invoke-Native -FilePath $S.Docker -ArgumentList @('image', 'inspect', '-f', '{{.Id}}', $Name) -Capture
        if ($inspected.ExitCode -eq 0) { return $inspected.Output.Trim() }
        if (([string]$inspected.Errors).Contains('No such image')) { return '' }
        return $null
    }

    # A service's own image in `docker compose config --format json` (indented two spaces a level, as Compose prints
    # it): its image:, or '' when it names none. Read only inside that service's block of services.
    function Get-ServiceImage([string[]]$Lines, [string]$Service) {
        $want = "    `"$Service`": {"
        $inServices = $false
        $inService = $false
        foreach ($line in $Lines) {
            if (-not $inServices) {
                if ($line -ceq '  "services": {') { $inServices = $true }
                continue
            }
            if (-not $inService) {
                if ($line.StartsWith('  }', [StringComparison]::Ordinal)) { return '' }
                if ($line -ceq $want) { $inService = $true }
                continue
            }
            if ($line.StartsWith('    }', [StringComparison]::Ordinal)) { return '' }
            if ($line.StartsWith('      "image": "', [StringComparison]::Ordinal)) { return ($line.Substring(16) -replace '",?$', '') }
        }
        return ''
    }

    # Renames a rollback copy over its target. A target Docker Desktop holds open (librechat.yaml, shared with the
    # running Console) can't be replaced: it is then written in place from the complete copy, as Save-Download does.
    function Move-RollbackFile([string]$Copy, [string]$Target) {
        if ([IO.File]::Exists($Target)) {
            try {
                [IO.File]::Replace($Copy, $Target, [NullString]::Value)
            } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                [IO.File]::WriteAllBytes($Target, [IO.File]::ReadAllBytes($Copy))
                [IO.File]::Delete($Copy)
            }
        } else {
            [IO.File]::Move($Copy, $Target)
        }
    }

    # =========================================================================

    try {
        if ($EndOfScript -ne 'yes') {
            Exit-Install 'The installer did not download in full, so nothing was run. Run the command again.'
        }
        if ($null -ne $Unexpected -and $Unexpected.Count -gt 0) {
            $first = [string]$Unexpected[0]
            $hint = ''
            if ($first -cmatch '\A--?([a-z][a-z-]*)\z') {
                # --with-ollama is -WithOllama here.
                $words = $Matches[1].Split('-') | Where-Object { $_ } | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) }
                $hint = " PowerShell options have one dash and no inner dashes: -$($words -join '')."
            }
            Exit-Install "Unexpected argument: $first.$hint Options must be named, as in -Dir <path> -AdminEmail <email> -WithOllama (see -Help)."
        }
        if ($Help) {
            Show-Usage
            return
        }
        # The project folder (#613): the parameters' own rules, before anything else.
        if ($Project) { Exit-Install $ProjectNotYet }
        if ($Project -and $NoProject) { Exit-Install "-Project and -NoProject can't be combined." }
        if ($Uninstall -and ($Project -or $NoProject)) {
            Exit-Install "-Uninstall can't be combined with -Project or -NoProject (it removes the project folder's approval itself)."
        }
        # Per-agent sandboxes (#396, 2.25 A4): never set up by this installer, so its three options are settled here, before
        # the install folder or docker. Each with -Uninstall (or MINDSTONE_UNINSTALL=1) is refused first; then -AgentSandboxes
        # and -ProjectAgent, with this host's reason. -NoAgentSandboxes is settled once .env can be read, below.
        if (($Uninstall -or (Test-TruthyEnv 'MINDSTONE_UNINSTALL')) -and ($AgentSandboxes -or $NoAgentSandboxes -or $PSBoundParameters.ContainsKey('ProjectAgent'))) {
            Exit-Install "-Uninstall (or MINDSTONE_UNINSTALL=1) can't be combined with -AgentSandboxes, -NoAgentSandboxes or -ProjectAgent (this installer never sets up per-agent sandboxes)."
        }
        if ($AgentSandboxes) { Exit-Install (Get-AgentSandboxesRefusal '-AgentSandboxes') }
        if ($PSBoundParameters.ContainsKey('ProjectAgent')) { Exit-Install (Get-AgentSandboxesRefusal '-ProjectAgent') }

        # TLS 1.2 for the downloads (Windows PowerShell 5.1 can default to older).
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        } catch {
            Write-Verbose 'TLS 1.2 is already the default here.'
        }

        # The options: a parameter, else its environment variable (irm | iex takes no parameters).
        $uninstallMode = $Uninstall.IsPresent -or (Test-TruthyEnv 'MINDSTONE_UNINSTALL')
        # -UsersAgents (#555): on or off, as scripts/stack-users-agents.mjs takes it.
        $usersAgentsFlag = ''
        if ($PSBoundParameters.ContainsKey('UsersAgents')) {
            if ($UsersAgents -ieq 'on') { $usersAgentsFlag = 'on' }
            elseif ($UsersAgents -ieq 'off') { $usersAgentsFlag = 'off' }
            else { Exit-Install '-UsersAgents takes On or Off.' }
            if ($uninstallMode) { Exit-Install '-UsersAgents is for installing, not with -Uninstall.' }
        }
        if (-not $AdminEmail -and $env:MINDSTONE_ADMIN_EMAIL) { $AdminEmail = $env:MINDSTONE_ADMIN_EMAIL }
        if (-not $AdminName -and $env:MINDSTONE_ADMIN_NAME) { $AdminName = $env:MINDSTONE_ADMIN_NAME }
        $ollamaMode = ''
        $withStack = $WithOllama.IsPresent
        $withHost = $WithoutOllama.IsPresent
        if (-not $withStack -and -not $withHost) {
            $withStack = Test-TruthyEnv 'MINDSTONE_WITH_OLLAMA'
            $withHost = Test-TruthyEnv 'MINDSTONE_WITHOUT_OLLAMA'
        }
        if ($withStack -and $withHost) { Exit-Install 'Choose one of -WithOllama and -WithoutOllama.' }
        if ($withStack) { $ollamaMode = 'stack' }
        if ($withHost) { $ollamaMode = 'host' }

        $given = $Dir
        if (-not $given) { $given = $env:MINDSTONE_DIR }
        if (-not $given) { $given = [IO.Path]::Combine($HOME, $DefaultDirName) }
        # A literal ~ means the home folder.
        if ($given -eq '~') {
            $given = $HOME
        } elseif ($given.StartsWith('~/') -or $given.StartsWith('~\')) {
            $given = [IO.Path]::Combine($HOME, $given.Substring(2))
        }
        if (-not [IO.Path]::IsPathRooted($given)) {
            $given = [IO.Path]::Combine((Get-Location -PSProvider FileSystem).ProviderPath, $given)
        } elseif ($OnWindows -and $given -notmatch '^([A-Za-z]:[\\/]|\\\\)') {
            # \folder or C:folder: relative to a drive, so made whole first.
            $given = [IO.Path]::GetFullPath($given)
        }
        $checked = Resolve-InstallDir $given
        $S.InstallDir = $checked.Dir
        $S.EnvFile = [IO.Path]::Combine($S.InstallDir, '.env')
        # A folder install-stack.sh set up with per-agent sandboxes (#396, 2.25 A3 and A6, C8b and C8c) is refused whatever
        # was asked, -NoAgentSandboxes and -Uninstall included: this installer never sets them up or removes them. First, as
        # soon as .env can be read: before the stored-project refusal, and before docker is looked up.
        if (Test-AgentSandboxesStored $S.EnvFile) { Exit-Install $AgentSandboxesStored }
        if ($NoAgentSandboxes) { Write-InstallLog '-NoAgentSandboxes: per-agent sandboxes aren''t set up here, so there is nothing to remove.' }
        # A project folder already in .env (#613), from a hand edit or a copied install folder, is refused as -Project is,
        # on every host for now; -NoProject and -Uninstall remove it.
        if (-not $uninstallMode -and -not $NoProject -and (Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR')) {
            Exit-Install "$ProjectNotYet MINDSTONE_PROJECT_DIR is set in $($S.EnvFile): run with -NoProject to remove it."
        }
        $defaultDir = [IO.Path]::Combine($checked.Home, $DefaultDirName)
        # How to name this install again in the commands printed at the end.
        $dirArg = ''
        if (-not (Test-SamePath $S.InstallDir $defaultDir)) { $dirArg = " -Dir $(Format-Quoted $S.InstallDir)" }
        $dirQ = Format-Quoted $S.InstallDir
        $runCommand = "& ([scriptblock]::Create((irm $InstallUrl)))"

        # ---------------------------------------------------------------------
        # Uninstall: stop and remove the containers. Volumes and files stay.
        if ($uninstallMode) {
            if (-not [IO.File]::Exists([IO.Path]::Combine($S.InstallDir, 'compose.yml'))) {
                Exit-Install "No MindStone stack found in $($S.InstallDir) (no compose.yml)."
            }
            $dockerCommand = Get-Command docker -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -eq $dockerCommand) { Exit-Install 'docker is not installed.' }
            $S.Docker = $dockerCommand.Path
            $S.Project = Get-EnvValue $S.EnvFile 'COMPOSE_PROJECT_NAME'
            if (-not $S.Project) { $S.Project = 'mindstone-stack' }
            $mongoInVolume = (Get-EnvValue $S.EnvFile 'MINDSTONE_MONGO_DATA') -eq $MongoVolume
            Write-InstallLog "Stopping the MindStone stack (project $($S.Project))..."
            $code = Invoke-Compose -ArgumentList @('--profile', 'ollama', 'down', '--remove-orphans')
            if ($code -ne 0) { Exit-Install "docker compose down failed (exit code $code)." }
            # The project folder's approval goes with the stack (#613): its files and .env keys, never the folder.
            $hadProject = Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR'
            foreach ($projectFile in @('compose.project.yml', 'compose.project-caseless.yml')) {
                $projectPath = [IO.Path]::Combine($S.InstallDir, $projectFile)
                if ([IO.File]::Exists($projectPath)) { [IO.File]::Delete($projectPath) }
            }
            foreach ($key in @('MINDSTONE_PROJECT_DIR', 'MINDSTONE_SANDBOX_UID', 'MINDSTONE_SANDBOX_GID', 'MINDSTONE_PROJECT_CASELESS', 'MINDSTONE_PROJECT_ID', 'MINDSTONE_PROJECT_AGENT')) { Clear-EnvValue $S.EnvFile $key }
            # The engine verdict goes too (#396, 2.24 C6); MINDSTONE_INSTALL_ID and the socket groups stay.
            foreach ($key in $EngineVerdictKeys) { Clear-EnvValue $S.EnvFile $key }
            if ($hadProject) { Write-InstallLog "The project folder's approval is removed ($hadProject itself is untouched): a reinstall needs -Project again." }
            $dataFolder = "$($S.InstallDir)$([IO.Path]::DirectorySeparatorChar)data"
            $kept = "the Docker volumes $($S.Project)_*, $dataFolder`n(the Console's database, uploads and logs)"
            if ($mongoInVolume) {
                $kept = "the Docker volumes $($S.Project)_* (the Console's database is in`n$($S.Project)_$MongoVolume), $dataFolder (its uploads and logs)"
            }
            Write-Host @"

The MindStone stack is stopped and its containers are removed.
Your data is kept: $kept
and the secrets in $($S.InstallDir).

Start it again:  Set-Location -LiteralPath $dirQ; docker compose up -d
"@
            Show-DeleteCommand $S.Project $mongoInVolume
            return
        }

        # ---------------------------------------------------------------------
        # Requirements
        if ($OnWindows) {
            $principal = New-Object System.Security.Principal.WindowsPrincipal ([System.Security.Principal.WindowsIdentity]::GetCurrent())
            if ($principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
                Write-InstallWarning "Running as Administrator isn't needed: the stack is installed for $env:USERNAME, in $($S.InstallDir). If this window was opened as another account, stop and run it from your own."
            }
        } else {
            $idResult = Invoke-Native -FilePath 'id' -ArgumentList @('-u') -Capture
            if ($idResult.Output.Trim() -eq '0') {
                Write-InstallWarning 'Running as root: the stack would be installed for root (in its home folder, with its ids). Run it as your own user instead.'
            }
        }
        $dockerCommand = Get-Command docker -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $dockerCommand) {
            Exit-Install 'Docker is required: install Docker Desktop (https://docs.docker.com/desktop/), start it, then run this again.'
        }
        $S.Docker = $dockerCommand.Path
        $info = Invoke-Native -FilePath $S.Docker -ArgumentList @('info', '--format', '{{.OSType}}') -Capture
        # Some Docker CLIs exit 0 with an empty answer when Docker Desktop isn't running.
        if ($info.ExitCode -ne 0 -or -not $info.Output.Trim()) {
            Exit-Install "Docker isn't reachable (docker info failed). Start Docker Desktop and wait until it says it is running, then run this again. If it is running, your account may need to be in the docker-users group (then sign out and in again)."
        }
        $osType = $info.Output.Trim()
        if ($osType -ne 'linux') {
            Exit-Install "Docker is running $osType containers; the stack needs Linux containers. In Docker Desktop, choose Switch to Linux containers (the Docker icon's menu), then run this again."
        }
        $composeVersion = (Invoke-Native -FilePath $S.Docker -ArgumentList @('compose', 'version', '--short') -Capture).Output.Trim()
        $composeMajor = 0
        if ($composeVersion -match '^v?(\d+)\.') { $composeMajor = [int]$Matches[1] }
        if ($composeMajor -lt 2) {
            if (-not $composeVersion) { $composeVersion = 'none' }
            Exit-Install "Docker Compose v2 or newer is required ('docker compose version'); found: $composeVersion."
        }
        # git, if there is one: required below only when the Console is cloned.
        # `Get-Command` isn't enough: it must also run.
        $gitCommand = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $gitCommand) {
            $S.Git = $gitCommand.Path
            try {
                if ((Invoke-Git @('--version')).ExitCode -ne 0) { $S.Git = '' }
            } catch {
                $S.Git = ''
            }
        }
        if ($WithUpdater) {
            Write-InstallWarning '-WithUpdater: the host updater, which lets an admin update the stack from the Console, is not available on Windows yet (install-stack.sh has it on macOS and Linux). The install goes on without it; to update, run this installer again (see Update at the end).'
        } elseif ($WithoutUpdater) {
            Write-InstallLog '-WithoutUpdater: this installer never installs the host updater, so there is nothing to remove.'
        }

        # ---------------------------------------------------------------------
        # The project folder (#613), settled before anything is written: a refusal leaves a new install
        # folder without .env, compose.yml or compose.project.yml, and an existing one as it was. The folder comes
        # from -Project, else from .env (an earlier run; both refused above for now), and is checked again either way.
        if ($NoProject) {
            $S.ProjectDir = ''
        } elseif ($Project) {
            Resolve-ProjectDir "-Project $Project" $Project
        } else {
            $storedProject = Get-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR'
            if ($storedProject) { Resolve-ProjectDir "MINDSTONE_PROJECT_DIR in $($S.EnvFile) (from an earlier run; -NoProject removes it): $storedProject" $storedProject }
        }

        # ---------------------------------------------------------------------
        # Settings: a parameter, else the stack's own environment variable, else
        # .env, else the default. No other variable of this session is read.
        function Get-Setting([string]$Key, [string]$Value, [string]$EnvName, [string]$Default) {
            if (-not $Value -and $EnvName) { $Value = [Environment]::GetEnvironmentVariable($EnvName) }
            if (-not $Value) { $Value = Get-EnvValue $S.EnvFile $Key }
            if (-not $Value) { $Value = $Default }
            return $Value
        }

        # The refs as given (#461): a parameter, else the stack's variable, else the name an
        # earlier run kept (MINDSTONE_REF_NAME), else .env's ref (an install from before #461,
        # or a commit), else main. A bare re-run so follows what was given: a branch moves on,
        # a tag stays. .env's MINDSTONE_REF and CONSOLE_REF get the commit that is installed.
        $agentRefName = Get-Setting 'MINDSTONE_REF_NAME' $Ref 'MINDSTONE_REF' ''
        if (-not $agentRefName) { $agentRefName = Get-Setting 'MINDSTONE_REF' '' '' 'main' }
        $consoleRefName = Get-Setting 'CONSOLE_REF_NAME' $ConsoleRef 'CONSOLE_REF' ''
        if (-not $consoleRefName) { $consoleRefName = Get-Setting 'CONSOLE_REF' '' '' 'main' }
        $agentGitRef = $agentRefName
        $consoleGitRef = $consoleRefName
        # Local checkouts to build from: a parameter, else the one an earlier run kept
        # in .env. No session variable is read for these. A build context set in .env
        # by hand that isn't an absolute path (a git URL, say) is left as it is, and
        # the stack's files then come from GitHub as usual.
        $cloneDir = [IO.Path]::Combine($S.InstallDir, $ConsoleCloneName)
        $cloneContext = ConvertTo-ComposePath $cloneDir
        $msaCheckout = ''
        $consoleCheckout = ''
        if ($FromGitHub) {
            if ($Source -or $ConsoleSource) { Exit-Install "-FromGitHub can't be combined with -Source or -ConsoleSource." }
        } else {
            $msaCheckout = $Source
            if (-not $msaCheckout) {
                $saved = Get-EnvValue $S.EnvFile 'MINDSTONE_BUILD_CONTEXT'
                if (Test-LocalContext $saved) { $msaCheckout = $saved }
            }
            $consoleCheckout = $ConsoleSource
            if (-not $consoleCheckout) {
                $saved = Get-EnvValue $S.EnvFile 'CONSOLE_BUILD_CONTEXT'
                # The clone an earlier run made (#174) is the installer's own, cloned again at the ref each run.
                if ((Test-LocalContext $saved) -and -not (Test-SamePath (ConvertTo-ComposePath $saved) $cloneContext)) { $consoleCheckout = $saved }
            }
        }
        $msaFlag = '-Source'
        if (-not $Source) { $msaFlag = "MINDSTONE_BUILD_CONTEXT in $($S.EnvFile) (from an earlier run; -FromGitHub clears it):" }
        $consoleFlag = '-ConsoleSource'
        if (-not $ConsoleSource) { $consoleFlag = "CONSOLE_BUILD_CONTEXT in $($S.EnvFile) (from an earlier run; -FromGitHub clears it):" }
        if ($msaCheckout) {
            $msaCheckout = Resolve-SourceDir $msaFlag $msaCheckout @('deploy/docker/compose.yml')
            Assert-LfCheckout $msaFlag $msaCheckout
        }
        if ($consoleCheckout) { $consoleCheckout = Resolve-SourceDir $consoleFlag $consoleCheckout @('mindstone/librechat.yaml', 'mindstone/.env.example') }
        # A build context set by hand that isn't a checkout path (a git URL), kept as it is.
        $msaOtherContext = ''
        $consoleOtherContext = ''
        if (-not $FromGitHub) {
            if (-not $msaCheckout) { $msaOtherContext = Get-EnvValue $S.EnvFile 'MINDSTONE_BUILD_CONTEXT' }
            if (-not $consoleCheckout) { $consoleOtherContext = Get-EnvValue $S.EnvFile 'CONSOLE_BUILD_CONTEXT' }
            if ($consoleOtherContext -and (Test-SamePath (ConvertTo-ComposePath $consoleOtherContext) $cloneContext)) { $consoleOtherContext = '' }
        }
        # No checkout and no build context of your own: the Console is cloned at its ref (#174).
        $consoleClone = -not $consoleCheckout -and -not $consoleOtherContext
        if ($consoleClone) {
            if (-not $S.Git) {
                Exit-Install 'git is required: the Console is cloned at its ref and built locally. Install Git for Windows (https://git-scm.com/download/win, or: winget install --id Git.Git -e), open a new PowerShell window, and run this again; or give a Console checkout with -ConsoleSource.'
            }
            if (-not (Test-CloneRef $consoleGitRef)) { Exit-Install "Not a git ref the Console can be cloned at: $consoleGitRef" }
            # Compose reads the build context from .env: a path with characters it treats specially would be misread.
            if (-not (Test-ComposePath $cloneContext)) {
                Exit-Install "$($S.InstallDir): the install folder's path may hold only letters, digits, spaces and . _ / @ + - (and \ on Windows) for the Console to be built there. Choose another -Dir."
            }
        }
        $S.Project = Get-Setting 'COMPOSE_PROJECT_NAME' '' 'MINDSTONE_PROJECT' 'mindstone-stack'
        if ($S.Project -cnotmatch '\A[a-z0-9][a-z0-9_-]*\z') { Exit-Install 'MINDSTONE_PROJECT must be lowercase letters, digits, - and _.' }
        # The name compose will use is this folder's, or the run stops here (#483).
        Assert-ProjectOwner $S.Project

        # ---------------------------------------------------------------------
        # The two host ports (#525), settled before anything is downloaded, cloned, built or asked.
        # A port given by a parameter or by CONSOLE_PORT / MINDSTONE_GATEWAY_PORT is the person's
        # choice and is never changed: if it is in use, the run stops. A port nobody chose (the
        # default, or the one .env kept) that is in use is replaced: in a console the person is
        # asked, otherwise the next free port in a small range is taken and said so. A port this
        # stack's own containers publish is free (a re-run).
        $portNotes = New-Object System.Collections.Generic.List[string]
        function Test-PortNumber([string]$Text) {
            return ($Text -cmatch '\A[0-9]{1,5}\z' -and [int]$Text -ge 1 -and [int]$Text -le 65535)
        }
        # Free, or published by this stack already; or, when nothing answers, one Windows lets Docker listen on.
        function Test-PortUsable([int]$Port) {
            if (Test-PortInUse $Port) { return (Test-PortOwnedByStack $Port) }
            return (Test-PortBindable $Port)
        }
        # The first free port from START up, then from LOW; 0 when none.
        function Get-NextFreePort([int]$Low, [int]$High, [int]$Start, [int]$Avoid) {
            if ($Start -lt $Low -or $Start -gt $High) { $Start = $Low }
            $candidates = @($Start..$High) + @(if ($Start -gt $Low) { $Low..($Start - 1) })
            foreach ($candidate in $candidates) {
                if ($candidate -ne $Avoid -and -not (Test-PortInUse $candidate) -and (Test-PortBindable $candidate)) { return $candidate }
            }
            return 0
        }
        function Select-Port([string]$Label, [string]$Flag, [string]$EnvName, [string]$Given, [string]$Default, [int]$Low, [int]$High, [int]$Other, [string]$OtherLabel, [bool]$OtherExplicit) {
            $explicitVia = ''
            if ($Given) { $explicitVia = $Flag } elseif ([Environment]::GetEnvironmentVariable($EnvName)) { $explicitVia = $EnvName }
            $text = Get-Setting $EnvName $Given $EnvName $Default
            if (-not (Test-PortNumber $text)) {
                $via = ''
                if ($explicitVia) { $via = " ($explicitVia)" }
                Exit-Install "Not a port number: $text$via"
            }
            $value = [int]$text
            if ($explicitVia) {
                # Both ports given, and the same: the only conflict that stops the run. A port given alone
                # that is the other one's default moves the other one.
                if ($value -eq $Other -and $OtherExplicit) { Exit-Install "The Console and the gateway can not share port $value ($explicitVia). Choose another with $Flag <port>." }
                if (-not (Test-PortInUse $value) -and -not (Test-PortBindable $value)) {
                    Exit-Install "Port $value on 127.0.0.1 can't be used ($explicitVia), though nothing answers on it: Windows may reserve it (see: netsh interface ipv4 show excludedportrange protocol=tcp). Choose another port with $Flag <port>."
                }
                if (-not (Test-PortUsable $value)) {
                    Exit-Install "Port $value on 127.0.0.1 is already in use ($explicitVia). Stop what uses it, or choose another port with $Flag <port>."
                }
                return $value
            }
            if ($value -ne $Other -and (Test-PortUsable $value)) { return $value }
            $stored = $value
            if ($value -eq $Other) {
                $reason = "$stored is the $OtherLabel's port"
                $heading = "Port $stored is the $OtherLabel's port."
            } else {
                $reason = "$stored is in use"
                $heading = "Port $stored is in use."
            }
            $suggestion = Get-NextFreePort $Low $High ($value + 1) $Other
            if (Test-Interactive) {
                while ($true) {
                    if ($suggestion -ne 0) { $promptText = "$heading Port for the $Label [$suggestion]" } else { $promptText = "$heading Port for the $Label" }
                    $answer = Read-Host -Prompt $promptText
                    if ($null -eq $answer) { Exit-Install "No answer for the $Label port. Choose one with $Flag <port>." }
                    if (-not $answer -and $suggestion -ne 0) { $answer = [string]$suggestion }
                    if (-not $answer) { Write-Host 'Enter a port number.' }
                    elseif ($answer -cnotmatch '\A[0-9]{1,5}\z') { Write-Host 'That is not a port number.' }
                    elseif ([int]$answer -lt 1024 -or [int]$answer -gt 65535) { Write-Host 'The port must be from 1024 to 65535.' }
                    elseif ([int]$answer -eq $Other) { Write-Host "That is the other port the stack uses ($Other)." }
                    elseif (-not (Test-PortUsable ([int]$answer))) { Write-Host "Port $([int]$answer) is in use too." }
                    else { $suggestion = [int]$answer; break }
                }
            } elseif ($suggestion -eq 0) {
                Exit-Install "$heading No port from $Low to $High is free. Stop what uses it, or choose a port with $Flag <port>."
            }
            $note = "$($Label.Substring(0, 1).ToUpperInvariant())$($Label.Substring(1)) port changed from $stored to $suggestion because $reason."
            $portNotes.Add($note)
            Write-InstallLog $note
            return $suggestion
        }
        $gatewayFirst = Get-Setting 'MINDSTONE_GATEWAY_PORT' $GatewayPort 'MINDSTONE_GATEWAY_PORT' '19789'
        $gatewayGiven = [bool]($GatewayPort -or [Environment]::GetEnvironmentVariable('MINDSTONE_GATEWAY_PORT'))
        $consoleGiven = [bool]($ConsolePort -or [Environment]::GetEnvironmentVariable('CONSOLE_PORT'))
        if (-not (Test-PortNumber $gatewayFirst)) {
            $gatewayVia = ''
            if ($GatewayPort) { $gatewayVia = ' (-GatewayPort)' } elseif ($gatewayGiven) { $gatewayVia = ' (MINDSTONE_GATEWAY_PORT)' }
            Exit-Install "Not a port number: $gatewayFirst$gatewayVia"
        }
        $consolePort = Select-Port 'Console' '-ConsolePort' 'CONSOLE_PORT' $ConsolePort '3080' 3081 3099 ([int]$gatewayFirst) 'gateway' $gatewayGiven
        $gatewayPort = Select-Port 'gateway' '-GatewayPort' 'MINDSTONE_GATEWAY_PORT' $GatewayPort '19789' 19790 19809 $consolePort 'Console' $consoleGiven
        $profiles = Get-EnvValue $S.EnvFile 'COMPOSE_PROFILES'
        $gatewayOllamaUrl = ''
        if ($ollamaMode -eq 'stack') { $profiles = 'ollama'; $gatewayOllamaUrl = $StackOllamaUrl }
        if ($ollamaMode -eq 'host') { $profiles = ''; $gatewayOllamaUrl = $HostOllamaUrl }
        if ($OllamaUrl) { $gatewayOllamaUrl = $OllamaUrl }
        $previousOllamaUrl = Get-EnvValue $S.EnvFile 'OLLAMA_BASE_URL'
        $gatewayOllamaUrl = Get-Setting 'OLLAMA_BASE_URL' $gatewayOllamaUrl 'MINDSTONE_OLLAMA_BASE_URL' $HostOllamaUrl

        foreach ($gitRef in @($agentGitRef, $consoleGitRef)) {
            if (-not (Test-GitRef $gitRef)) { Exit-Install "Not a git ref: $gitRef" }
        }
        # Pin a ref from GitHub to its commit (#461), before anything is written: compose builds
        # and the files come from that commit, and the host updater (on macOS and Linux) reads the
        # installed version there. A local checkout ignores its ref, so it isn't looked up. The
        # Console's clone gives its own commit (below); a Console built from a URL in .env still
        # takes its files from GitHub.
        function Get-PinnedRef([string]$What, [string]$GitUrl, [string]$Repo, [string]$GitRef, [string]$Example) {
            if ($GitRef -cmatch '\A[0-9a-f]{40}\z') { return $GitRef }
            if (-not $S.Git) {
                Write-InstallWarning "git isn't installed, so $What's ref $GitRef isn't pinned to a commit in .env. Install git and run this again, or give a full commit as the ref."
                return $GitRef
            }
            $sha = Resolve-GitRef $GitUrl $GitRef
            if ($null -eq $sha) { Exit-Install "github.com/$Repo couldn't be reached to look up $What's ref $GitRef. Check this machine's internet connection and run this again." }
            if (-not $sha) { Exit-Install "No release tag or branch $GitRef of $What on github.com/$Repo. Give a release, as in $Example, a branch, or a full 40-character commit." }
            return $sha
        }
        if (-not $msaCheckout) { $agentGitRef = Get-PinnedRef 'MindStone-Agent' $MsaGitUrl $MsaRepo $agentRefName '-Ref v0.3.5-beta' }
        if ($consoleOtherContext) { $consoleGitRef = Get-PinnedRef 'the MindStone Console' $ConsoleGitUrl $ConsoleRepo $consoleRefName '-ConsoleRef v0.2.4-beta' }
        # The Console's clone gives its commit later, after .env is written: its ref is looked up now, so a ref
        # GitHub doesn't have stops the run before anything changes (git is there: the clone needs it).
        $consoleRefCheck = ''
        if ($consoleClone) { $consoleRefCheck = Get-PinnedRef 'the MindStone Console' $ConsoleGitUrl $ConsoleRepo $consoleRefName '-ConsoleRef v0.2.4-beta' }
        # Signed identity (#394): whether the MindStone-Agent being installed verifies it, which Users' agents need.
        # Checked here on its files, before anything is written, and again on the image built (after the build, before
        # anything stops or starts), which a build context or compose.override.yml can change.
        # A refusal when Users' agents can't be read: Stop-UnreadableFlag STATE WHAT WAY_OUT.
        function Stop-UnreadableFlag([string]$State, [string]$What, [string]$WayOut) {
            Exit-Install "Whether Users' agents are on couldn't be read from the gateway's config.json (data/config.json in the $($S.Project)_gateway-runtime volume): $($State.Substring('unknown: '.Length)). $What, which Users' agents need. Fix config.json (the gateway's mindstone doctor names the problem; if its image is gone, start the stack once), or $WayOut, then re-run."
        }
        $identityFiles = "$RawMsa/$agentGitRef"
        if ($msaCheckout) { $identityFiles = $msaCheckout }
        $gatewayVerifies = Test-GatewayVerifiesIdentity $identityFiles
        if ($null -eq $gatewayVerifies) { Exit-Install "github.com/$MsaRepo couldn't be reached to check MindStone-Agent at $agentRefName. Check this machine's internet connection and run this again." }
        if ($gatewayVerifies -ne 'yes') {
            $usersAgents = Get-UsersAgentsState
            if ($usersAgents -eq 'on') {
                Exit-Install "MindStone-Agent at $agentRefName predates signed identity (it has no $GatewayIdentityMarker), which Users' agents need: install a version that has it, or turn multiUser.enabled off first. Nothing was changed."
            } elseif ($usersAgents -ne 'off') {
                Stop-UnreadableFlag $usersAgents "MindStone-Agent at $agentRefName predates signed identity" 'install a version that has it'
            }
            $S.UsersAgents = $usersAgents
        }
        # A Console that can't sign, while Users' agents are on: the gateway would have no Console key and refuse every
        # Console request that names a user. Refused, never installed with enforcement quietly off (#394). Checked as
        # early as the Console's files can be read (a checkout here; a clone here on GitHub at its pinned commit, then its
        # files before they replace the stack's), and in every case again in the Console image, before anything is
        # stopped or started. A Console built from a git URL (CONSOLE_BUILD_CONTEXT in .env) is checked in its image
        # only: GitHub's files at its ref aren't what compose builds there, so its build comes first.
        function Stop-ConsoleLockout {
            if (-not $S.UsersAgents) { $S.UsersAgents = Get-UsersAgentsState }
            if ($S.UsersAgents -eq 'on') {
                Exit-Install "Users' agents are on, but this Console can't sign requests: update the Console (-ConsoleRef) or turn multiUser.enabled off, then re-run."
            } elseif ($S.UsersAgents -ne 'off') {
                Stop-UnreadableFlag $S.UsersAgents "This Console can't sign requests" 'install a Console release that signs (-ConsoleRef)'
            }
        }
        $consoleSigns = ''
        if ($consoleCheckout) {
            $consoleSigns = Test-ConsoleSignsIdentity $consoleCheckout
        } elseif ($consoleClone) {
            $consoleSigns = Test-ConsoleSignsIdentity "$RawConsole/$consoleRefCheck"
            if ($null -eq $consoleSigns) { Exit-Install "github.com/$ConsoleRepo couldn't be reached to check the MindStone Console at $consoleRefName. Check this machine's internet connection and run this again." }
        }
        if ($consoleSigns -eq 'no') { Stop-ConsoleLockout }
        # -UsersAgents (#555): a fresh install only. A volume that already holds a gateway config is refused here, before
        # anything is written, unless Users' agents there are read as the value asked for (a rerun of the same command,
        # which changes nothing; the check in the image just built makes sure of that). One this can't read is checked
        # again in the image just built, after the build.
        if ($usersAgentsFlag -and (Get-GatewayConfigState) -ceq 'present') {
            if (-not $S.UsersAgents) { $S.UsersAgents = Get-UsersAgentsState }
            if ($S.UsersAgents -cne $usersAgentsFlag) { Exit-Install "-UsersAgents ${usersAgentsFlag}: $UsersAgentsExistingText" }
        }
        # Per-agent sandboxes (#396, 2.25 A2): a fresh install (no gateway config yet) says it uses the shared sandbox, and why.
        Show-AgentSandboxesFallback (Get-GatewayConfigState)
        function Get-ShownCommit([string]$GitRef) {
            if ($GitRef -cmatch '\A[0-9a-f]{40}\z') { return "commit $GitRef" }
            return 'not pinned to a commit'
        }
        # The address the gateway container uses for Ollama.
        if ($gatewayOllamaUrl -cnotmatch '\Ahttps?://[^/\s]+(/\S*)?\z') { Exit-Install "Not an http(s) URL for Ollama: $gatewayOllamaUrl" }
        $ollamaHost = $gatewayOllamaUrl.Substring($gatewayOllamaUrl.IndexOf('://') + 3).Split('/')[0]
        if ($ollamaHost.Contains(':')) { $ollamaHost = $ollamaHost.Substring(0, $ollamaHost.LastIndexOf(':')) }
        if ($ollamaHost -eq 'localhost' -or $ollamaHost.StartsWith('127.') -or $ollamaHost -eq '0.0.0.0' -or $ollamaHost -eq '[::1]' -or $ollamaHost -eq '[::]') {
            Write-InstallWarning "Ollama at ${gatewayOllamaUrl}: inside the gateway container, $ollamaHost is the container itself, not this machine. Use $HostOllamaUrl for Ollama on this machine."
        }
        if (-not $gatewayOllamaUrl.TrimEnd('/').EndsWith('/v1')) {
            Write-InstallWarning "Ollama at ${gatewayOllamaUrl}: the address should end in /v1 (Ollama's OpenAI-compatible API), as in $HostOllamaUrl."
        }

        # ---------------------------------------------------------------------
        # The admin account's details, asked for or checked before the long build.
        $adminMarker = [IO.Path]::Combine($S.InstallDir, '.admin-created')
        $adminMode = 'none'
        $adminUsername = ''
        $adminSecret = ''
        if ([IO.File]::Exists($adminMarker)) {
            $adminMode = 'done'
        } elseif ($AdminEmail) {
            if (-not (Test-AdminEmail $AdminEmail)) {
                Exit-Install '-AdminEmail is not an email address the Console accepts (letters, digits and _ + - . before the @, no dot first, last or doubled).'
            }
            if (-not $AdminName) { $AdminName = 'Admin' }
            if (-not (Test-AdminName $AdminName)) { Exit-Install '-AdminName must be 3 to 80 characters.' }
            $adminMode = 'generated'
        } elseif (Test-Interactive) {
            Write-Host ''
            Write-Host 'The MindStone Console admin account.'
            while ($true) {
                $AdminEmail = Read-Host -Prompt 'Email'
                if (Test-AdminEmail $AdminEmail) { break }
                Write-Host 'That is not an email address.'
            }
            while ($true) {
                $AdminName = Read-Host -Prompt 'Name [Admin]'
                if (-not $AdminName) { $AdminName = 'Admin' }
                if (Test-AdminName $AdminName) { break }
                Write-Host 'The name must be 3 to 80 characters.'
            }
            while ($true) {
                $first = Read-Host -Prompt 'Password (8 to 128 characters, not shown)' -AsSecureString
                $second = Read-Host -Prompt 'Password again' -AsSecureString
                $adminSecret = (New-Object System.Net.NetworkCredential -ArgumentList '', $first).Password
                $again = (New-Object System.Net.NetworkCredential -ArgumentList '', $second).Password
                $first.Dispose()
                $second.Dispose()
                $matched = [string]::Equals($adminSecret, $again, [StringComparison]::Ordinal)
                $again = $null
                if ($adminSecret.Length -lt 8 -or $adminSecret.Length -gt 128) {
                    Write-Host 'It must be 8 to 128 characters.'
                } elseif (-not $matched) {
                    Write-Host 'They do not match.'
                } else {
                    break
                }
            }
            $adminMode = 'asked'
        }
        if ($adminMode -eq 'generated' -or $adminMode -eq 'asked') {
            $AdminEmail = $AdminEmail.ToLowerInvariant()
            $adminUsername = Get-AdminUsername $AdminEmail
        }

        # ---------------------------------------------------------------------
        # The install folder and its settings
        Write-InstallLog "Install dir:        $($S.InstallDir)"
        if (($msaCheckout -or $consoleCheckout) -and $S.Git) { Show-GitLazyFetchWarning }
        if ($msaCheckout) {
            Write-InstallLog "MindStone-Agent:    $(Get-SourceDescription $msaCheckout)"
        } elseif ($msaOtherContext) {
            Write-InstallLog "MindStone-Agent:    built from $msaOtherContext (MINDSTONE_BUILD_CONTEXT in .env); files from github.com/$MsaRepo at $agentRefName ($(Get-ShownCommit $agentGitRef))"
        } else {
            Write-InstallLog "MindStone-Agent:    github.com/$MsaRepo at $agentRefName ($(Get-ShownCommit $agentGitRef))"
        }
        if ($consoleCheckout) {
            Write-InstallLog "MindStone Console:  $(Get-SourceDescription $consoleCheckout)"
        } elseif ($consoleOtherContext) {
            Write-InstallLog "MindStone Console:  built from $consoleOtherContext (CONSOLE_BUILD_CONTEXT in .env); files from github.com/$ConsoleRepo at $consoleRefName ($(Get-ShownCommit $consoleGitRef))"
        } else {
            Write-InstallLog "MindStone Console:  github.com/$ConsoleRepo at $consoleRefName (a shallow clone in $cloneDir, built there)"
        }
        # Run from a checkout (a fork, say) without -Source: say it isn't what gets built.
        if (-not $msaCheckout -and -not $msaOtherContext -and $ScriptCheckout) {
            Write-InstallWarning "This installs from GitHub (github.com/$MsaRepo), not from this checkout ($ScriptCheckout). To install this checkout: -Source $(Format-Quoted $ScriptCheckout)"
        }
        Write-InstallLog "Console port:      127.0.0.1:$consolePort   gateway port: 127.0.0.1:$gatewayPort"
        Write-InstallLog "Compose project:    $($S.Project)"
        $projectLine = ''
        if ($S.ProjectDir) {
            # Docker Desktop on Windows: the sandbox keeps 1000:1000 (its file sharing decides the files' owner).
            $projectLine = "Project folder: $($S.ProjectDir), read-write at /workspace/project in the sandbox (.git read-only); the sandbox runs as 1000:1000 (vm engine)"
            if ($S.ProjectCaseless) { $projectLine += '; the folder is case-insensitive, so every spelling of .git is mounted read-only' }
            Write-InstallLog $projectLine
        }

        Initialize-InstallDir
        Protect-Path $S.InstallDir -Directory
        $markerPath = [IO.Path]::Combine($S.InstallDir, $Marker)
        if (-not [IO.File]::Exists($markerPath)) {
            [IO.File]::WriteAllText($markerPath, "This folder is a MindStone stack install (install-stack.ps1). Delete it only with the commands -Uninstall prints.`n", $Utf8NoBom)
        }
        if (-not [IO.File]::Exists($S.EnvFile)) { [IO.File]::WriteAllText($S.EnvFile, '', $Utf8NoBom) }
        Protect-Path $S.EnvFile
        # .env as it was, byte for byte, for a rollback (Restore-SavedFiles): before this run writes it. It holds no secrets.
        $S.RollbackFilesDir = [IO.Path]::Combine([IO.Path]::GetTempPath(), "mindstone-install-files.$(Get-RandomHex 6)")
        [void][IO.Directory]::CreateDirectory($S.RollbackFilesDir)
        [IO.File]::Copy($S.EnvFile, [IO.Path]::Combine($S.RollbackFilesDir, '.env'), $true)
        # The Console's clone (#174), before .env is written: its files are checked before they replace the stack's (#394).
        $consoleCommit = ''
        if ($consoleClone) {
            Write-InstallLog "Cloning the Console at $consoleRefName..."
            $consoleCommit = Sync-ConsoleClone $consoleRefName
            Write-InstallLog "MindStone Console:  commit $consoleCommit"
        }

        # Compose's own settings (no secrets): read by every `docker compose` in the install dir.
        Write-EnvValue $S.EnvFile 'COMPOSE_PROJECT_NAME' $S.Project
        # Which installer made this install (#357): the Console's Updates card shows this installer's update command.
        Write-EnvValue $S.EnvFile 'MINDSTONE_INSTALLER' 'ps1'
        # Which half is built from a local checkout (#375): both, msa, console, or 0 (none). A half from a checkout
        # ignores its ref, a half from GitHub doesn't, so the Updates card gives each case its own command. Only which
        # half: the gateway is never told the paths.
        $localSource = '0'
        if ($msaCheckout -and $consoleCheckout) { $localSource = 'both' } elseif ($msaCheckout) { $localSource = 'msa' } elseif ($consoleCheckout) { $localSource = 'console' }
        Write-EnvValue $S.EnvFile 'MINDSTONE_LOCAL_SOURCE' $localSource
        # A ref the Console is cloned at is written once the clone worked (below), so a bad one isn't kept.
        if (-not $consoleClone) {
            Write-EnvValue $S.EnvFile 'CONSOLE_REF' $consoleGitRef
            Write-EnvValue $S.EnvFile 'CONSOLE_REF_NAME' $consoleRefName
        }
        Write-EnvValue $S.EnvFile 'CONSOLE_PORT' $consolePort
        Write-EnvValue $S.EnvFile 'MINDSTONE_GATEWAY_PORT' $gatewayPort
        Write-EnvValue $S.EnvFile 'OLLAMA_BASE_URL' $gatewayOllamaUrl
        if ($msaCheckout) {
            Write-EnvValue $S.EnvFile 'MINDSTONE_BUILD_CONTEXT' $msaCheckout
        } elseif ($FromGitHub) {
            Clear-EnvValue $S.EnvFile 'MINDSTONE_BUILD_CONTEXT'
        }
        if ($consoleClone) {
            # The commit the clone is at is the Console's ref (#461), as MINDSTONE_REF is MindStone-Agent's.
            $consoleGitRef = $consoleCommit
            Write-EnvValue $S.EnvFile 'CONSOLE_REF' $consoleGitRef
            Write-EnvValue $S.EnvFile 'CONSOLE_REF_NAME' $consoleRefName
            Write-EnvValue $S.EnvFile 'CONSOLE_BUILD_CONTEXT' $cloneContext
            Write-EnvValue $S.EnvFile 'CONSOLE_COMMIT' $consoleCommit
        } elseif ($consoleCheckout) {
            Write-EnvValue $S.EnvFile 'CONSOLE_BUILD_CONTEXT' $consoleCheckout
            Clear-EnvValue $S.EnvFile 'CONSOLE_COMMIT'
        }
        # MindStone-Agent's ref is written once the Console's clone has worked (#461 review): a Console ref
        # that can't be cloned then leaves .env naming the release that is installed.
        Write-EnvValue $S.EnvFile 'MINDSTONE_REF' $agentGitRef
        Write-EnvValue $S.EnvFile 'MINDSTONE_REF_NAME' $agentRefName
        $uid = '1000'
        $gid = '1000'
        if (-not $OnWindows) {
            $uid = (Invoke-Native -FilePath 'id' -ArgumentList @('-u') -Capture).Output.Trim()
            $gid = (Invoke-Native -FilePath 'id' -ArgumentList @('-g') -Capture).Output.Trim()
        }
        Write-EnvValue $S.EnvFile 'UID' $uid
        Write-EnvValue $S.EnvFile 'GID' $gid
        if ($profiles) {
            Write-EnvValue $S.EnvFile 'COMPOSE_PROFILES' $profiles
        } else {
            Clear-EnvValue $S.EnvFile 'COMPOSE_PROFILES'
        }
        # The project folder (#613): its path and the sandbox's ids, which compose.yml gives the sandbox.
        if ($S.ProjectDir) {
            Write-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_DIR' $S.ProjectDir
            Write-EnvValue $S.EnvFile 'MINDSTONE_SANDBOX_UID' '1000'
            Write-EnvValue $S.EnvFile 'MINDSTONE_SANDBOX_GID' '1000'
            if ($S.ProjectCaseless) { Write-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_CASELESS' '1' } else { Clear-EnvValue $S.EnvFile 'MINDSTONE_PROJECT_CASELESS' }
        } else {
            # MINDSTONE_PROJECT_AGENT goes with the project keys, in step (#396, 2.24 C6).
            foreach ($key in @('MINDSTONE_PROJECT_DIR', 'MINDSTONE_SANDBOX_UID', 'MINDSTONE_SANDBOX_GID', 'MINDSTONE_PROJECT_CASELESS', 'MINDSTONE_PROJECT_ID', 'MINDSTONE_PROJECT_AGENT')) { Clear-EnvValue $S.EnvFile $key }
        }
        # The engine verdict (#396, 2.25 A1), on every run that writes .env: refused, with this host's reason.
        Write-EngineVerdict $S.EnvFile
        # Where the Console's database lives is chosen once, and recorded in .env. A
        # data\mongo folder with anything in it (an install made by install-stack.sh,
        # even one whose .env is gone) keeps it; otherwise the named volume.
        if (-not (Get-EnvValue $S.EnvFile 'MINDSTONE_MONGO_DATA')) {
            $mongoFolder = [IO.Path]::Combine([IO.Path]::Combine($S.InstallDir, 'data'), 'mongo')
            $mongoFolderUsed = [IO.Directory]::Exists($mongoFolder) -and @(Get-ChildItem -LiteralPath $mongoFolder -Force | Select-Object -First 1).Count -gt 0
            if (-not $mongoFolderUsed) {
                Write-EnvValue $S.EnvFile 'MINDSTONE_MONGO_DATA' $MongoVolume
                Write-EnvValue $S.EnvFile 'MINDSTONE_MONGO_USER' $MongoUser
            } else {
                # Recorded too, so the choice holds even if the folder is emptied later.
                Write-EnvValue $S.EnvFile 'MINDSTONE_MONGO_DATA' './data/mongo'
                Write-InstallLog "The Console's database stays in $mongoFolder (an earlier install)."
            }
        }
        $mongoInVolume = (Get-EnvValue $S.EnvFile 'MINDSTONE_MONGO_DATA') -eq $MongoVolume

        # ---------------------------------------------------------------------
        # Files, pinned to the refs, or from the local checkouts
        $msaFiles = "$RawMsa/$agentGitRef"
        $consoleFiles = "$RawConsole/$consoleGitRef"
        if ($msaCheckout) { $msaFiles = $msaCheckout }
        if ($consoleCheckout) { $consoleFiles = $consoleCheckout }
        if ($consoleClone) { $consoleFiles = $cloneContext }
        Write-InstallLog "Getting the stack's files..."
        # The files below as they were, for a rollback (Restore-SavedFiles).
        foreach ($keptFile in $RollbackFiles) {
            $source = [IO.Path]::Combine($S.InstallDir, $keptFile)
            if ([IO.File]::Exists($source)) { [IO.File]::Copy($source, [IO.Path]::Combine($S.RollbackFilesDir, $keptFile), $true) }
        }
        # From here until the stack starts, a stop puts back .env and these files (#590); from the build on, the images too.
        $S.RollbackFilesArmed = $true
        Save-Download "$msaFiles/deploy/docker/compose.yml" ([IO.Path]::Combine($S.InstallDir, 'compose.yml'))
        # The project folder's files (#613), from the same ref as compose.yml; without a project, none.
        $projectFiles = @()
        if ($S.ProjectDir) { $projectFiles += 'compose.project.yml' }
        if ($S.ProjectDir -and $S.ProjectCaseless) { $projectFiles += 'compose.project-caseless.yml' }
        foreach ($projectFile in @('compose.project.yml', 'compose.project-caseless.yml')) {
            $projectPath = [IO.Path]::Combine($S.InstallDir, $projectFile)
            if ($projectFiles -contains $projectFile) { Save-Download "$msaFiles/deploy/docker/$projectFile" $projectPath }
            elseif ([IO.File]::Exists($projectPath)) { [IO.File]::Delete($projectPath) }
        }
        Save-Download "$consoleFiles/mindstone/librechat.yaml" ([IO.Path]::Combine($S.InstallDir, 'librechat.yaml'))
        Save-Download "$consoleFiles/mindstone/.env.example" ([IO.Path]::Combine($S.InstallDir, 'console.env.example'))
        if ($mongoInVolume -and -not ([IO.File]::ReadAllText([IO.Path]::Combine($S.InstallDir, 'compose.yml')).Contains('MINDSTONE_MONGO_DATA'))) {
            Exit-Install "The compose.yml of MindStone-Agent ($msaFiles) predates install-stack.ps1 (it has no MINDSTONE_MONGO_DATA). Install a newer ref with -Ref, or a newer checkout."
        }
        $dataDir = [IO.Path]::Combine($S.InstallDir, 'data')
        foreach ($sub in @('uploads', 'images', 'logs')) { [void][IO.Directory]::CreateDirectory([IO.Path]::Combine($dataDir, $sub)) }
        # The host updater's status (#322), mounted read-only into the gateway. There is no updater on
        # Windows yet, but the mount needs a folder the stack's user owns, or Docker makes one.
        [void][IO.Directory]::CreateDirectory([IO.Path]::Combine($dataDir, 'update-status'))
        if (-not $mongoInVolume) { [void][IO.Directory]::CreateDirectory([IO.Path]::Combine($dataDir, 'mongo')) }
        if ([IO.File]::Exists([IO.Path]::Combine($S.InstallDir, 'compose.override.yml'))) {
            Write-InstallLog 'Using your compose.override.yml.'
        }

        # ---------------------------------------------------------------------
        # Secrets: generated once, into files only this user can read, never
        # printed. A re-run keeps them.
        $gatewayEnv = [IO.Path]::Combine($S.InstallDir, 'gateway.env')
        $consoleEnv = [IO.Path]::Combine($S.InstallDir, 'console.env')
        $searchEnv = [IO.Path]::Combine($S.InstallDir, 'search.env')
        $createdConsoleEnv = $false
        if (-not [IO.File]::Exists($consoleEnv)) {
            $example = [IO.File]::ReadAllText([IO.Path]::Combine($S.InstallDir, 'console.env.example')).Replace("`r`n", "`n")
            Write-FileAtomic $consoleEnv $example
            $createdConsoleEnv = $true
        }
        if (-not [IO.File]::Exists($gatewayEnv)) { Write-FileAtomic $gatewayEnv '' }
        if (-not [IO.File]::Exists($searchEnv)) { Write-FileAtomic $searchEnv '' }
        Protect-Path $consoleEnv
        Protect-Path $gatewayEnv
        Protect-Path $searchEnv

        # A new random value, only when KEY has none.
        foreach ($fill in @(
                @($consoleEnv, 'CREDS_KEY', 32),
                @($consoleEnv, 'CREDS_IV', 16),
                @($consoleEnv, 'JWT_SECRET', 32),
                @($consoleEnv, 'JWT_REFRESH_SECRET', 32),
                @($consoleEnv, 'MINDSTONE_ADMIN_TOKEN', 32),
                @($consoleEnv, 'MEILI_MASTER_KEY', 32),
                @($gatewayEnv, 'MINDSTONE_AGENT_GATEWAY_TOKEN', 32))) {
            if (-not (Get-EnvValue $fill[0] $fill[1])) {
                Write-EnvValue $fill[0] $fill[1] (Get-RandomHex $fill[2])
            }
        }

        # The Console's identity signing key (#394), an Ed25519 seed written as ed25519-priv:<base64 of 32 bytes>, only
        # when console.env has none. Only a whole key is written; the count below stops the run when there is none.
        function Add-SigningKeyIfEmpty([string]$Path) {
            if (-not (Get-EnvValue $Path 'MINDSTONE_IDENTITY_SIGNING_KEY')) {
                $seed = Get-RandomBase64 32
                if ($seed -cmatch '\A[A-Za-z0-9+/]{43}=\z') { Write-EnvValue $Path 'MINDSTONE_IDENTITY_SIGNING_KEY' "ed25519-priv:$seed" }
                $seed = $null
            }
        }
        Add-SigningKeyIfEmpty $consoleEnv

        # The gateway token is the same in both files: gateway.env holds it.
        $gatewayToken = Get-EnvValue $gatewayEnv 'MINDSTONE_AGENT_GATEWAY_TOKEN'
        if ((Get-EnvValue $consoleEnv 'MINDSTONE_GATEWAY_TOKEN') -cne $gatewayToken) {
            Write-EnvValue $consoleEnv 'MINDSTONE_GATEWAY_TOKEN' $gatewayToken
            if (-not $createdConsoleEnv) { Write-InstallLog 'console.env: the gateway token was brought in line with gateway.env.' }
        }
        $gatewayToken = $null
        # The search index's key is the same in both files: console.env holds it.
        $meiliKey = Get-EnvValue $consoleEnv 'MEILI_MASTER_KEY'
        if ((Get-EnvValue $searchEnv 'MEILI_MASTER_KEY') -cne $meiliKey) { Write-EnvValue $searchEnv 'MEILI_MASTER_KEY' $meiliKey }
        $meiliKey = $null
        # The admin credential's plaintext lives only in console.env; the gateway gets its sha256.
        Write-EnvValue $gatewayEnv 'MINDSTONE_ADMIN_TOKEN_SHA256' (Get-Sha256Hex ($Utf8NoBom.GetBytes((Get-EnvValue $consoleEnv 'MINDSTONE_ADMIN_TOKEN'))))
        # The Console reaches the gateway on the stack's network (compose.yml sets it too).
        Write-EnvValue $consoleEnv 'MINDSTONE_GATEWAY_URL' 'http://gateway:19789/v1'
        # Sign-up from the page stays off: the admin is created below.
        if (-not (Get-EnvValue $consoleEnv 'ALLOW_REGISTRATION')) {
            Write-EnvValue $consoleEnv 'ALLOW_REGISTRATION' 'false'
        }
        # Nobody deletes their own account, Admins included: an Admin removes accounts on the
        # Users page, with its guards and an audit entry (console #160).
        if (-not (Get-EnvValue $consoleEnv 'ALLOW_ACCOUNT_DELETION')) {
            Write-EnvValue $consoleEnv 'ALLOW_ACCOUNT_DELETION' 'false'
        }

        # The signing key counts only in its own form (ed25519-priv:<base64 of 32 bytes>).
        $secretCount = @((Read-EnvLine $consoleEnv) | Where-Object { $_ -cmatch '^((CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=.+|MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:[A-Za-z0-9+/]{43}=)$' }).Count
        if ($secretCount -ne 8) { Exit-Install "console.env should have 8 secrets set; it has $secretCount. A MINDSTONE_IDENTITY_SIGNING_KEY that isn't ed25519-priv:<base64 of 32 bytes> doesn't count: delete its line, and this run makes a new one." }
        Write-InstallLog "Secrets are in $consoleEnv, $gatewayEnv and $searchEnv (readable by you only)."

        # ---------------------------------------------------------------------
        # Build and start
        Write-InstallLog 'Building and starting the stack. The first build takes several minutes...'
        # The stack's images before the build (#394): every service the build builds, so a refusal, a failed build or an
        # interrupt puts them back (Undo-RefusedBuild). Each service's own image: its image: in the resolved config
        # (compose.override.yml's included), else Compose's own name, <project>-<service>. Never a line of
        # `config --images` for it, which lists the service's dependencies too, in no set order; that list only
        # cross-checks the name. Read without resolving env_file (--no-env-resolution): the image names need none of
        # console.env's secrets. A Compose that can't do this falls back to Compose's own names, with the cross-check.
        $configLines = @()
        $config = Invoke-Compose -Capture -ArgumentList @('config', '--format', 'json', '--no-env-resolution')
        if ($config.ExitCode -eq 0) { $configLines = @($config.Output -split "`n" | ForEach-Object { $_.TrimEnd("`r") }) }
        $S.RollbackImages = @()
        foreach ($service in @('gateway', 'sandbox', 'egress', 'console')) {
            $imageName = Get-ServiceImage $configLines $service
            if (-not $imageName) { $imageName = "$($S.Project)-$service" }
            $listed = Invoke-Compose -Capture -ArgumentList @('config', '--images', $service)
            $listedNames = @()
            if ($listed.ExitCode -eq 0) { $listedNames = @($listed.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            if ($listedNames.Count -gt 0 -and $listedNames -cnotcontains $imageName) {
                Write-InstallWarning "docker compose config --images doesn't list $imageName for the $service service: if this run stops before the stack starts, the $service image may not be put back."
            }
            $imageId = Get-ImageId $imageName
            if ($null -eq $imageId) { Exit-Install "The stack's images couldn't be read (docker image inspect $imageName failed with an error other than No such image): is the Docker daemon answering? Nothing was built; run this again once it is." }
            $S.RollbackImages += @([pscustomobject]@{ Name = $imageName; Id = $imageId })
        }
        $S.RollbackArmed = $true
        $code = Invoke-Compose -ArgumentList @('build')
        if ($code -ne 0) { Exit-Install "docker compose build failed (exit code $code). See the output above; then run this again." }
        # The MindStone-Agent image just built (#394): whether it carries the gateway's verifier. Without it, and with
        # Users' agents on (or unreadable), refused here, before anything stops or starts.
        $gatewayBuilt = ''
        $built = Invoke-Compose -Capture -InputText $GatewayVerifierJs -ArgumentList @('run', '--rm', '--no-deps', '-T', '--entrypoint', 'node', 'gateway', '-')
        $builtLines = @($built.Output -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
        if ($built.ExitCode -eq 0 -and $builtLines -ccontains 'HAS_VERIFIER') { $gatewayBuilt = 'yes' }
        elseif ($built.ExitCode -eq 0 -and $builtLines -ccontains 'NO_VERIFIER') { $gatewayBuilt = 'no' }
        else { $gatewayBuilt = 'unchecked' }
        # A check that couldn't run counts as no verifier (never as one): refused with Users' agents on, and no key otherwise.
        if ($gatewayBuilt -eq 'unchecked') {
            if (-not $S.UsersAgents) { $S.UsersAgents = Get-UsersAgentsState }
            if ($S.UsersAgents -eq 'on') {
                Exit-Install "The MindStone-Agent image just built couldn't be checked for signed identity (docker compose run gateway failed; see above), which Users' agents need. Run this again, or turn multiUser.enabled off first."
            } elseif ($S.UsersAgents -ne 'off') {
                Stop-UnreadableFlag $S.UsersAgents "The MindStone-Agent image just built couldn't be checked for signed identity" 'run this again once it can be checked'
            }
        } elseif ($gatewayBuilt -ne 'yes') {
            if (-not $S.UsersAgents) { $S.UsersAgents = Get-UsersAgentsState }
            if ($S.UsersAgents -eq 'on') {
                Exit-Install "The MindStone-Agent image just built predates signed identity, which Users' agents need: build a version that has it (check MINDSTONE_BUILD_CONTEXT in .env and compose.override.yml), or turn multiUser.enabled off first."
            } elseif ($S.UsersAgents -ne 'off') {
                Stop-UnreadableFlag $S.UsersAgents 'The MindStone-Agent image just built predates signed identity' 'build a version that has it (MINDSTONE_BUILD_CONTEXT in .env, compose.override.yml)'
            }
        }
        # The Console's public key for the gateway (#394), from the Console image just built: the key pair is set up
        # only when that Console signs (its image carries the signer's marker) and the gateway image just built
        # verifies. Otherwise gateway.env's MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS is left empty, and the gateway's
        # entrypoint removes any key it had. Only the public key leaves the Console's container.
        $identityPublicKey = ''
        $identityNote = ''
        if ($gatewayBuilt -eq 'yes') {
            $derived = Invoke-Compose -Capture -InputText $DeriveConsoleKeyJs -ArgumentList @('run', '--rm', '--no-deps', '-T', '--entrypoint', 'node', 'console', '-')
            if ($derived.ExitCode -ne 0) { Exit-Install "The Console's public key couldn't be read from its image (docker compose run console failed: $($derived.Errors.Trim())). The stack wasn't restarted; run this again." }
            $derivedLines = @($derived.Output -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
            $publicLine = @($derivedLines | Where-Object { $_ -cmatch '\APUBLIC_KEY=ed25519:[A-Za-z0-9+/]{43}=\z' }) | Select-Object -Last 1
            $keyIdLine = @($derivedLines | Where-Object { $_ -cmatch '\AKEY_ID=[0-9a-f]{16}\z' }) | Select-Object -Last 1
            if ($publicLine -and $keyIdLine) {
                $identityPublicKey = $publicLine.Substring('PUBLIC_KEY='.Length)
                Write-InstallLog "Signed identity: the gateway verifies the Console's key (key id $($keyIdLine.Substring('KEY_ID='.Length)))."
            } elseif ($derivedLines -ccontains 'NO_SIGNER') {
                # The backstop: a Console image that can't sign, with Users' agents on, is refused before anything stops.
                Stop-ConsoleLockout
                $identityNote = 'The Console in this stack is older than signed identity; enforcement stays off until it is updated.'
                Write-InstallWarning $identityNote
            } else {
                Exit-Install "The Console in this stack signs identity, but its key in $consoleEnv couldn't be read (MINDSTONE_IDENTITY_SIGNING_KEY must be ed25519-priv:<base64 of 32 bytes>). The stack wasn't restarted; delete that line and run this again for a new key."
            }
            $derived = $null
        } else {
            if ($gatewayBuilt -eq 'unchecked') {
                Write-InstallWarning "Signed identity: the MindStone-Agent image just built couldn't be checked for it, so no Console key is set up."
            } else {
                Write-InstallLog "Signed identity: the MindStone-Agent image just built doesn't verify it, so no Console key is set up."
            }
        }
        # -UsersAgents (#555), in the gateway image just built, before the stack starts and while a refusal still puts
        # everything back: first the check, which writes nothing (core's plan with the key just set up, so no usable key
        # is refused with core's sentence; on an install that has started before, only a rerun that changes nothing goes
        # ahead), then what the change does, in core's sentences, then the change itself. Both are given the key just
        # set up, before gateway.env has it: gateway.env isn't one of the files the rollback puts back, so it is written
        # only after them.
        if ($usersAgentsFlag) {
            # No key because the verifier check couldn't run: said so, not as a Console that can't sign.
            if ($usersAgentsFlag -ceq 'on' -and $gatewayBuilt -eq 'unchecked' -and -not $identityPublicKey) {
                Exit-Install "-UsersAgents on: the MindStone-Agent image just built couldn't be checked for signed identity, so no Console key was set up. Run this again."
            }
            Invoke-UsersAgentsStep 'check' $usersAgentsFlag $identityPublicKey
            if ($S.UsersAgentsUnchanged) {
                Write-InstallLog "Users' agents are already $usersAgentsFlag here (-UsersAgents), so nothing was changed."
            } else {
                Write-UsersAgentsSays $usersAgentsFlag
                Invoke-UsersAgentsStep 'apply' $usersAgentsFlag $identityPublicKey
                Write-InstallLog "Users' agents: $usersAgentsFlag (-UsersAgents; the same checks, migration and audit as the Console's switch)."
            }
        }
        Write-EnvValue $gatewayEnv 'MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS' $identityPublicKey
        # gateway.env has the key that goes with the images just built: from here a stop puts back nothing.
        $S.RollbackArmed = $false
        $S.RollbackFilesArmed = $false
        # Nothing is stopped or started before the checks above.
        if (-not $profiles) {
            # Back from -WithOllama: the in-stack Ollama stops; its models volume stays.
            [void](Invoke-Compose -Capture -ArgumentList @('--profile', 'ollama', 'rm', '--stop', '--force', 'ollama'))
        }
        $code = Invoke-Compose -ArgumentList @('up', '-d', '--remove-orphans')
        if ($code -ne 0) { Exit-Install "docker compose up failed (exit code $code). See the output above; then run this again." }

        function Wait-ForService([string]$Name, [string]$Url, [int]$Seconds) {
            $waited = 0
            while ($true) {
                try {
                    [void](Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5)
                    break
                } catch {
                    if ($waited -ge $Seconds) {
                        [void](Invoke-Compose -ArgumentList @('ps'))
                        Exit-Install "$Name did not answer at $Url within ${Seconds}s. See: Set-Location -LiteralPath $dirQ; docker compose logs $Name"
                    }
                    Start-Sleep -Seconds 3
                    $waited += 3
                }
            }
            Write-InstallLog "$Name is up."
        }
        Wait-ForService 'gateway' "http://127.0.0.1:$gatewayPort/health" 180
        Wait-ForService 'console' "http://127.0.0.1:$consolePort/" 300

        # ---------------------------------------------------------------------
        # The Console's admin account
        $passwordFile = [IO.Path]::Combine($S.InstallDir, 'admin-password')
        $adminStatus = $adminMode
        $existingRole = ''
        if ($adminMode -eq 'done') {
            $firstLine = [string]((Read-EnvLine $adminMarker) | Select-Object -First 1)
            Write-InstallLog "The admin account was set up by an earlier run: $firstLine."
        } elseif ($adminMode -eq 'generated' -or $adminMode -eq 'asked') {
            $existingRole = Get-AccountRole $AdminEmail
            if ($existingRole -ne 'none') {
                # The account exists already: it keeps its own password and role. No
                # marker, so a later run with another -AdminEmail still creates one.
                $adminStatus = 'exists'
            } else {
                # The Console makes only its first account an admin: count them first.
                $otherAccounts = Get-MongoValue 'db.users.countDocuments({})'
                # A username another account has gets a longer one.
                $tries = 0
                while ((Get-MongoValue "db.users.countDocuments({ username: '$adminUsername' })") -ne '0') {
                    $tries++
                    if ($tries -gt 5) { Exit-Install "Could not find a free username for $AdminEmail. The stack is running; re-run this command to try again." }
                    $adminUsername = Get-FallbackUsername (Get-AdminUsername $AdminEmail)
                }
                if ($adminMode -eq 'generated') {
                    if (-not [IO.File]::Exists($passwordFile) -or ([IO.FileInfo]$passwordFile).Length -eq 0) {
                        Write-FileAtomic $passwordFile ((Get-RandomHex 18) + "`n")
                    }
                    Protect-Path $passwordFile
                    $adminSecret = [string]((Read-EnvLine $passwordFile) | Select-Object -First 1)
                }
                $created = Invoke-Compose -Capture -InputText ($adminSecret + "`n") -ArgumentList @('exec', '-T', 'console', 'npm', 'run', '--silent', 'create-user', '--', $AdminEmail, $AdminName, $adminUsername, '--email-verified=true')
                $output = $created.Output + "`n" + $created.Errors
                if ($created.ExitCode -ne 0 -or -not $output.Contains('User created successfully')) {
                    # Only the tool's own error lines, which never contain the password.
                    $output.Split("`n") | Where-Object { $_ -match 'error' } | Select-Object -First 5 | ForEach-Object { Write-Host $_.TrimEnd("`r") }
                    Exit-Install "Could not create the admin account $AdminEmail. The stack is running; re-run this command to try again."
                }
                if ($otherAccounts -ne '0') {
                    # The Console created it as a regular user: the installer was asked for
                    # the admin, so it sets the role in the database (no Console script does).
                    [void](Get-MongoValue ('db.users.updateOne({ email: ''' + $AdminEmail + ''' }, { $set: { role: ''ADMIN'' } }).matchedCount'))
                    Write-InstallLog "The Console already had $otherAccounts account(s), so it made $AdminEmail a regular user; the installer set its role to ADMIN."
                }
                $role = Get-AccountRole $AdminEmail
                if ($role -ne 'ADMIN') {
                    Exit-Install "The account $AdminEmail was created, but its role is $role, not ADMIN. Make it an admin with: $(Get-PromoteCommand $AdminEmail)"
                }
                $signIn = Confirm-AdminSignIn "http://127.0.0.1:$consolePort/api/auth/login" $AdminEmail $adminSecret "http://localhost:$consolePort" "Set-Location -LiteralPath $dirQ; docker compose exec console npm run reset-password"
                $adminSecret = ''
                if ($signIn -eq 'ok') { Write-InstallLog "Signed in to the Console as ${AdminEmail}: the password works." }
                Write-FileAtomic $adminMarker "$AdminEmail (username $adminUsername, role ADMIN)`n"
                Write-InstallLog "Admin account created: $AdminEmail (username $adminUsername, role ADMIN)"
            }
        }
        $adminSecret = ''

        # ---------------------------------------------------------------------
        # Done
        Write-Host ''
        Write-Host 'MindStone is running.'
        Write-Host ''
        Write-Host "  Open http://localhost:$consolePort"
        foreach ($note in $portNotes) { Write-Host "  $note" }
        if ($projectLine) { Write-Host "  $projectLine" }
        if ($identityNote) { Write-Host "  $identityNote" }
        switch ($adminStatus) {
            'generated' {
                Write-Host "  Sign in as $AdminEmail. The password is in $passwordFile (readable by you only)."
                Write-Host "  Read it from there, then delete the file once you've stored it somewhere safe."
            }
            'asked' { Write-Host "  Sign in as $AdminEmail with the password you chose." }
            'exists' {
                if ($existingRole -eq 'ADMIN') {
                    Write-Host @"
  An admin account with the email $AdminEmail already exists in this Console,
  so no account was created and no password was set. Sign in with its own
  password. If you've lost it:
    Set-Location -LiteralPath $dirQ; docker compose exec console npm run reset-password
"@
                } else {
                    Write-Host @"
  An account with the email $AdminEmail already exists in this Console as a
  regular user (role $existingRole), so no account was created and no password
  was set. To make it an admin:
    $(Get-PromoteCommand $AdminEmail)
  Or re-run with another -AdminEmail: the installer then creates that account
  and makes it an admin.
"@
                }
            }
            'none' {
                Write-Host @"
  No admin account yet (no console to ask in, and no -AdminEmail). Create one:
    $runCommand$dirArg -AdminEmail you@example.com
"@
            }
        }
        if ($profiles -like '*ollama*' -and $gatewayOllamaUrl -eq $StackOllamaUrl) {
            Write-Host @"

  Ollama runs in the stack (service ollama), reached by the gateway as $gatewayOllamaUrl.
  Pull a chat model with: Set-Location -LiteralPath $dirQ; docker compose exec ollama ollama pull <model>
  Back to Ollama on this machine: run the install command again with -WithoutOllama.
"@
        } elseif ($profiles -like '*ollama*') {
            Write-Host @"

  Ollama also runs in the stack (service ollama), but the gateway uses $gatewayOllamaUrl.
  To use the stack's Ollama, re-run with -WithOllama; to stop it, with -WithoutOllama.
"@
        } else {
            Write-Host ''
            Write-Host "  Ollama is reached by the gateway as $gatewayOllamaUrl."
        }
        if ($previousOllamaUrl -and $previousOllamaUrl -ne $gatewayOllamaUrl) {
            Write-Host @"
  The Ollama address changed (it was $previousOllamaUrl). If setup is already
  done, change the Ollama provider's address to $gatewayOllamaUrl in the Console
  (Settings, Your setup, model provider): chat keeps the address it was set up
  with, while memory follows the new one.
"@
        }
        # The installed release's own installer, pinned (#453): never main's, which installs unreleased code.
        $pinnedUrlRef = $agentGitRef
        if ($agentRefName -cmatch '\Av[0-9]+\.[0-9]+\.[0-9]+') { $pinnedUrlRef = $agentRefName }
        $pinnedRun = "& ([scriptblock]::Create((irm $RawMsa/$pinnedUrlRef/install-stack.ps1)))"
        if ($agentRefName -cmatch '\Av[0-9]+\.[0-9]+\.[0-9]+') {
            $updateCommand = "$pinnedRun$dirArg -Ref $agentRefName -ConsoleRef $consoleRefName"
            $updateNote = "(this release again; secrets and data are kept. A newer release: its command`n              is in MindStone settings > Updates)"
        } else {
            $updateCommand = "& ([scriptblock]::Create((irm $RawMsa/v<version>/install-stack.ps1)))$dirArg -Ref v<version> -ConsoleRef v<Console version>"
            $updateNote = "(this install follows $agentRefName, not a release; MindStone settings > Updates names the`n              newest; secrets and data are kept)"
        }
        $uninstallCommand = "$pinnedRun$dirArg -Uninstall"
        $updatesNote = "MindStone settings shows when a newer release is out. To install it, run this`n              again with its versions: -Ref <tag> -ConsoleRef <tag>. (Updating from the`n              Console needs the host updater, which isn't available on Windows yet.)"
        if ($msaCheckout -or $consoleCheckout) {
            $updatesNote = "MindStone settings shows when a newer release is out, and how to install it here."
            $updateCommand = "git pull in your checkout(s), then run install-stack.ps1 again$dirArg"
            $updateNote = "(it builds from the same checkouts; secrets and data are kept;`n              -FromGitHub goes back to GitHub)"
            if (-not $consoleCheckout) {
                $updateCommand = "git pull in your checkout, then run install-stack.ps1 again$dirArg -ConsoleRef <the Console's release tag>"
                $updateNote = "(the Console is cloned at its ref; secrets and data are kept;`n              -FromGitHub goes back to GitHub)"
            } elseif (-not $msaCheckout) {
                $updateCommand = "git pull in your Console checkout, then run this installer again$dirArg -Ref <the release tag>"
                $updateNote = '(MindStone-Agent comes from GitHub at its ref; secrets and data are kept)'
            }
            if ($msaCheckout) { $uninstallCommand = "powershell -ExecutionPolicy Bypass -File .\install-stack.ps1$dirArg -Uninstall   (from your checkout)" }
        }
        Write-Host @"

  The Console shows a "Set up MindStone" banner until guided setup is done: it
  picks the model, the persona and memory.

Manage it (in $($S.InstallDir); plain docker compose there reads .env, but a
COMPOSE_* or OLLAMA_BASE_URL set in this session overrides it, so remove those first):
  Status:     Set-Location -LiteralPath $dirQ; docker compose ps
  Logs:       Set-Location -LiteralPath $dirQ; docker compose logs -f gateway
  CLI:        Set-Location -LiteralPath $dirQ; docker compose exec gateway ./scripts/mindstone status
  Stop:       Set-Location -LiteralPath $dirQ; docker compose stop
  Start:      Set-Location -LiteralPath $dirQ; docker compose up -d
  Customise:  put your changes in $([IO.Path]::Combine($S.InstallDir, 'compose.override.yml')) (never overwritten)
  Updates:    $updatesNote
  Update:     $updateCommand
              $updateNote
  Uninstall:  $uninstallCommand
              (stops the stack; data is kept, and it says how to delete it)
"@
    } catch {
        $adminSecret = ''
        $exception = $_.Exception
        while ($null -ne $exception -and -not $exception.Data.Contains('MindStoneInstallError')) { $exception = $exception.InnerException }
        if ($null -eq $exception) { throw }
        Write-Host '[MindStone install error] ' -ForegroundColor Red -NoNewline
        Write-Host $exception.Message
        # A script-terminating error, so powershell -File and -Command exit non-zero,
        # while an irm | iex session stays open (never exit, which would close it).
        throw 'The MindStone install stopped; see the message above.'
    } finally {
        # However the run stopped between the start of the build and the stack's start (Ctrl-C runs this, not catch).
        # Before the build, from the fetch on, the files only (#590), an Exit-Install included.
        if ($S.RollbackArmed) { Undo-RefusedBuild } elseif ($S.RollbackFilesArmed) { Undo-FetchedFiles }
        if ($S.RollbackFilesDir -and [IO.Directory]::Exists($S.RollbackFilesDir)) { [IO.Directory]::Delete($S.RollbackFilesDir, $true) }
    }
}

Install-MindStoneStack @args -EndOfScript 'yes'
