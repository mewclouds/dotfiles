<#
    .SYNOPSIS
    Bootstraps the tools required to start the Python dotfiles orchestrator.

    .DESCRIPTION
    Runs administrator-required setup through WinGet in a separate elevated
    process, installs user-level tools through WinGet, clones the dotfiles
    repository, and hands off to the Python orchestrator through uv.

    .PARAMETER SystemOnly
    Runs only administrator-required setup. This is used internally by the
    non-elevated bootstrap process.
#>

[CmdletBinding()]
param(
    [switch]$SystemOnly
)

$ErrorActionPreference = 'Stop'
$repositoryPath = Join-Path $HOME 'dotfiles'
$bootstrapScriptUrl = 'https://raw.githubusercontent.com/mewclouds/dotfiles/main/install/bootstrap.ps1'

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-ElevatedProcess {
    <#
    .SYNOPSIS
    Runs a process with administrator privileges and waits for completion.

    .DESCRIPTION
    Centralizes UAC process handling so elevated setup and future elevated
    orchestration operations use the same exit-code and working-directory behavior.

    .PARAMETER FilePath
    The executable to run with administrator privileges.

    .PARAMETER ArgumentList
    The arguments passed to the elevated process as one command-line string.

    .PARAMETER WorkingDirectory
    The directory from which the elevated process should run.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [string]$ArgumentList,

        [string]$WorkingDirectory
    )

    $startParameters = @{
        FilePath = $FilePath
        ArgumentList = $ArgumentList
        Verb = 'RunAs'
        Wait = $true
        PassThru = $true
    }

    if ($WorkingDirectory) {
        $startParameters.WorkingDirectory = $WorkingDirectory
    }

    $elevatedProcess = Start-Process @startParameters

    if ($elevatedProcess.ExitCode -ne 0) {
        throw "Elevated process failed with exit code $($elevatedProcess.ExitCode)."
    }
}

function Invoke-SystemBootstrap {
    <#
    .SYNOPSIS
    Starts the administrator-required bootstrap phase.

    .DESCRIPTION
    The elevated child performs only system setup so the parent process can
    continue with per-user tools after it returns. Start-Process requires a
    file path to elevate, which does not exist when this script runs through
    `irm | iex`, so that case downloads a temporary copy of itself first.
    #>
    $scriptPath = $PSCommandPath
    if (-not $scriptPath) {
        $scriptPath = Join-Path ([System.IO.Path]::GetTempPath()) 'dotfiles-bootstrap.ps1'
        Invoke-RestMethod -Uri $bootstrapScriptUrl -OutFile $scriptPath
    }

    Write-Host 'Running administrator-required setup...' -ForegroundColor Cyan
    $powerShellPath = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) {
        'pwsh.exe'
    } else {
        'powershell.exe'
    }
    $quotedScriptPath = '"' + $scriptPath + '"'
    $argumentList = "-NoProfile -ExecutionPolicy Bypass -File $quotedScriptPath -SystemOnly"
    Invoke-ElevatedProcess -FilePath $powerShellPath -ArgumentList $argumentList
}

function Invoke-CheckedCommand {
    <#
    .SYNOPSIS
    Runs a native command and stops on failure.

    .DESCRIPTION
    Native commands report failure through LASTEXITCODE instead of PowerShell
    exceptions, so all bootstrap commands use this helper for consistent
    error handling.

    .PARAMETER Name
    The executable or command name to run.

    .PARAMETER Arguments
    Arguments passed to the command.

    .PARAMETER Description
    Human-readable command description used in failure messages.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [string[]]$Arguments = @(),

        [string]$Description = $Name,

        [uint32[]]$AllowedExitCodes = @()
    )

    $output = & $Name @Arguments
    $exitCode = $LASTEXITCODE
    $unsignedExitCode = [System.BitConverter]::ToUInt32(
        [System.BitConverter]::GetBytes([int]$exitCode), 0)

    if ($exitCode -ne 0 -and $unsignedExitCode -notin $AllowedExitCodes) {
        throw "$Description failed with exit code $exitCode."
    }

    $output
}

function Install-BootstrapPackage {
    <#
    .SYNOPSIS
    Installs a package through WinGet.

    .DESCRIPTION
    Treats WinGet's already-installed and no-applicable-update results as
    success so the bootstrap can be safely rerun.

    .PARAMETER Id
    WinGet package identifier.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Id
    )

    $arguments = @(
        'install', '--id', $Id, '--exact', '--source', 'winget',
        '--accept-package-agreements', '--accept-source-agreements', '--silent'
    )

    $allowedExitCodes = @(
        [Convert]::ToUInt32('8A15002B', 16)  # update not applicable
        [Convert]::ToUInt32('8A150061', 16)  # package already installed
        [Convert]::ToUInt32('8A15010D', 16)  # install already installed
    )

    Write-Host "Installing $Id through WinGet..." -ForegroundColor Cyan
    Invoke-CheckedCommand -Name 'winget' -Arguments $arguments `
        -Description "WinGet installation of $Id" `
        -AllowedExitCodes $allowedExitCodes | Out-Host
}

function Invoke-SystemOnlySetup {
    <#
    .SYNOPSIS
    Installs prerequisites that require administrator privileges.

    .DESCRIPTION
    This phase is isolated because the normal bootstrap process must remain
    non-elevated for user-scoped portable packages.
    #>
    if (-not (Test-IsAdministrator)) {
        throw 'SystemOnly setup must run in an elevated PowerShell process.'
    }

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw 'winget is required but was not found.'
    }

    # Disable winget telemetry.
    $wingetPackagePath = 'Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState'
    $wingetSettingsDirectory = Join-Path $env:LOCALAPPDATA $wingetPackagePath
    $wingetSettingsPath = Join-Path $wingetSettingsDirectory 'settings.json'
    if (-not (Test-Path $wingetSettingsDirectory)) {
        New-Item -ItemType Directory -Path $wingetSettingsDirectory -Force | Out-Null
    }

    @'
{
    "telemetry": {
        "disable": true
    }
}
'@ | Set-Content -Path $wingetSettingsPath -Force

    if ($PSVersionTable.PSVersion.Major -lt 7) {
        Write-Host 'PowerShell 7 is required. Installing it now...' -ForegroundColor Yellow
        Install-BootstrapPackage -Id 'Microsoft.PowerShell'
        Write-Host 'PowerShell 7 was installed. Run this bootstrap again from pwsh.' -ForegroundColor Green
        return $false
    }

    [Environment]::SetEnvironmentVariable('POWERSHELL_TELEMETRY_OPTOUT', '1', 'Machine')

    # Install machine-wide packages in the elevated phase. WinGet refuses
    # user-scoped portable installs when running with an elevated token.
    Install-BootstrapPackage -Id 'Git.Git'
    Install-BootstrapPackage -Id 'GitHub.cli'
    Install-BootstrapPackage -Id 'gerardog.gsudo'

    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = "$machinePath;$userPath"

    return $true
}

if ($SystemOnly) {
    Invoke-SystemOnlySetup | Out-Null
    exit 0
}

if (Test-IsAdministrator) {
    throw 'Run bootstrap from a non-elevated PowerShell session so user-level tools install for your account.'
}

if ($PSVersionTable.PSVersion.Major -lt 7) {
    Invoke-SystemBootstrap
    Write-Host 'PowerShell 7 was installed. Run this bootstrap again from pwsh.' -ForegroundColor Green
    exit 0
}

Invoke-SystemBootstrap

# Install portable tools from the non-elevated process so they are scoped to
# the current user rather than the elevated administrator account.
Install-BootstrapPackage -Id 'Bitwarden.CLI'
Install-BootstrapPackage -Id 'astral-sh.uv'
Install-BootstrapPackage -Id 'FiloSottile.age'

# The elevated child installed the machine-wide tools, but this process still
# holds its original environment. Re-read PATH so they are available here.
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$env:Path = "$machinePath;$userPath"

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git was installed through WinGet but is not available on PATH.'
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    throw 'GitHub CLI was installed but is not available on PATH.'
}

if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
    throw 'uv was installed but is not available on PATH.'
}

$null = gh auth status --hostname github.com 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Host 'GitHub CLI authentication is required.' -ForegroundColor Yellow
    gh auth login --hostname github.com --git-protocol ssh

    if ($LASTEXITCODE -ne 0) {
        throw "GitHub CLI authentication failed with exit code $LASTEXITCODE."
    }
}

Invoke-CheckedCommand -Name 'gh' -Arguments @('config', 'set', 'telemetry', 'disabled') `
    -Description 'GitHub CLI telemetry configuration' | Out-Null

if (Test-Path $repositoryPath) {
    Write-Host "Repository already exists at $repositoryPath. Skipping clone." -ForegroundColor Yellow
} else {
    Write-Host "Cloning repository to $repositoryPath..." -ForegroundColor Cyan
    & gh repo clone mewclouds/dotfiles $repositoryPath

    if ($LASTEXITCODE -ne 0) {
        throw "gh repo clone failed with exit code $LASTEXITCODE."
    }
}

Write-Host 'Starting Python orchestrator...' -ForegroundColor Cyan
Push-Location $repositoryPath
try {
    Invoke-CheckedCommand -Name 'uv' -Arguments @('run', 'python', '-m', 'dotfiles', 'status') `
        -Description 'Python orchestrator' | Out-Host
} finally {
    Pop-Location
}

Write-Host 'Bootstrap complete.' -ForegroundColor Green
