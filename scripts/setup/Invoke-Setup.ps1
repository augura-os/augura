[CmdletBinding()]
param(
    [string]$ProjectRoot = '',
    [string]$LauncherPath = '',
    [string]$StatePath = '',
    [string]$ProductVersion = '',
    [string]$ResumeRegistryPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
    [switch]$Resume,
    [switch]$ConfigureDockerMirrors
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SetupCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Dependencies.psm1') -Force

if (-not $ProjectRoot) { $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path }
if (-not $LauncherPath) { $LauncherPath = Join-Path $PSScriptRoot '../launcher/AuguraLauncher.ps1' }
if (-not $StatePath) { $StatePath = Join-Path $HOME 'AuguraLauncher/setup-state.json' }

$previous = @{
    AUGURA_HOME = $env:AUGURA_HOME
    AUGURA_SETUP_MODE = $env:AUGURA_SETUP_MODE
    AUGURA_SETUP_STATE_PATH = $env:AUGURA_SETUP_STATE_PATH
    AUGURA_SETUP_LAUNCHER = $env:AUGURA_SETUP_LAUNCHER
    AUGURA_SETUP_RESUME_REGISTRY_PATH = $env:AUGURA_SETUP_RESUME_REGISTRY_PATH
    AUGURA_SETUP_RESUME = $env:AUGURA_SETUP_RESUME
    AUGURA_NONINTERACTIVE = $env:AUGURA_NONINTERACTIVE
    AUGURA_CONFIGURE_DOCKER_MIRRORS = $env:AUGURA_CONFIGURE_DOCKER_MIRRORS
}

try {
    if ($Resume) { Unregister-SetupResume -RegistryPath $ResumeRegistryPath }
    $state = Read-SetupState -Path $StatePath
    if (-not $state) { $state = New-SetupState -ProductVersion $ProductVersion }
    $resumeAttempt = $Resume.IsPresent -or ([int]$state.attempts -gt 0)
    $state.attempts = [int]$state.attempts + 1
    $state.current_step = $(if ($resumeAttempt) { 'resuming' } else { 'preflight' })
    $state.pending_resume = $false
    $state.last_error_code = ''
    $state.product_version = ''
    $state | Add-Member -NotePropertyName 'release_notice' -NotePropertyValue '' -Force
    $state | Add-Member -NotePropertyName 'last_error_detail' -NotePropertyValue '' -Force
    $logDirectory = Join-Path $env:LOCALAPPDATA 'Augura\logs'
    [void](New-Item -ItemType Directory -Force -Path $logDirectory)
    $logId = [guid]::NewGuid().ToString('N')
    $state | Add-Member -NotePropertyName 'log_stdout' -NotePropertyValue (Join-Path $logDirectory "setup-$logId.stdout.log") -Force
    $state | Add-Member -NotePropertyName 'log_stderr' -NotePropertyValue (Join-Path $logDirectory "setup-$logId.stderr.log") -Force
    Write-SetupState -Path $StatePath -State $state

    $os = Get-CimInstance Win32_OperatingSystem
    $ubr = Get-WindowsUpdateBuildRevision
    $compatibility = Get-WindowsCompatibility -Caption $os.Caption -Version $os.Version -ProductType $os.ProductType -OSArchitecture $os.OSArchitecture -ProcessorArchitecture $env:PROCESSOR_ARCHITECTURE -Ubr $ubr
    $state | Add-Member -NotePropertyName 'windows_build' -NotePropertyValue $compatibility.Build -Force
    $state | Add-Member -NotePropertyName 'windows_ubr' -NotePropertyValue $compatibility.Ubr -Force
    $state | Add-Member -NotePropertyName 'windows_support_status' -NotePropertyValue $compatibility.SupportStatus -Force
    $state | Add-Member -NotePropertyName 'windows_support_warnings' -NotePropertyValue @($compatibility.Warnings) -Force
    Write-SetupState -Path $StatePath -State $state
    if (-not $compatibility.Allowed) {
        $state.current_step = 'failed_recoverable'
        $state.last_error_code = $compatibility.Code
        Write-SetupState -Path $StatePath -State $state
        return [PSCustomObject]@{ Success = $false; RebootRequired = $false; Code = $compatibility.Code; Message = $compatibility.Message }
    }

    $env:AUGURA_HOME = $ProjectRoot
    $env:AUGURA_SETUP_MODE = '1'
    $env:AUGURA_SETUP_STATE_PATH = $StatePath
    $env:AUGURA_SETUP_LAUNCHER = $LauncherPath
    $env:AUGURA_SETUP_RESUME_REGISTRY_PATH = $ResumeRegistryPath
    $env:AUGURA_SETUP_RESUME = $(if ($resumeAttempt) { '1' } else { '0' })
    $env:AUGURA_NONINTERACTIVE = '0'
    $env:AUGURA_CONFIGURE_DOCKER_MIRRORS = $(if ($ConfigureDockerMirrors) { '1' } else { '0' })
    $installer = Join-Path $ProjectRoot 'install.ps1'
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $installer + '"'))
    $process = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments -WindowStyle Hidden -RedirectStandardOutput $state.log_stdout -RedirectStandardError $state.log_stderr -Wait -PassThru

    $state = Read-SetupState -Path $StatePath
    if ($process.ExitCode -eq 10) {
        $state.current_step = 'reboot_required'
        $state.pending_resume = $true
        $code = if ($state.last_error_code) { $state.last_error_code } else { 'WSL_REBOOT_REQUIRED' }
        $state.last_error_code = $code
        Write-SetupState -Path $StatePath -State $state
        return [PSCustomObject]@{ Success = $false; RebootRequired = $true; Code = $code; Message = (Get-SetupUserMessage -Code $code) }
    }
    if ($process.ExitCode -ne 0) {
        $code = if ($state.last_error_code) { $state.last_error_code } else { 'SETUP_FAILED' }
        if ($state.current_step -ne 'needs_attention') { $state.current_step = 'failed_recoverable' }
        $state.last_error_code = $code
        if (-not $state.last_error_detail) {
            $details = @()
            if ($state.log_stderr -and (Test-Path $state.log_stderr)) { $details += Get-Content -Path $state.log_stderr -Tail 20 }
            if ($state.log_stdout -and (Test-Path $state.log_stdout)) { $details += Get-Content -Path $state.log_stdout -Tail 20 }
            $state.last_error_detail = $details -join [Environment]::NewLine
        }
        Write-SetupState -Path $StatePath -State $state
        return [PSCustomObject]@{ Success = $false; RebootRequired = $false; Code = $code; Message = (Get-SetupUserMessage -Code $code) }
    }

    $state.current_step = 'ready'
    $state.pending_resume = $false
    $state.last_error_code = ''
    $state.last_error_detail = ''
    Write-SetupState -Path $StatePath -State $state
    Unregister-SetupResume -RegistryPath $ResumeRegistryPath
    return [PSCustomObject]@{ Success = $true; RebootRequired = $false; Code = 'READY'; Message = 'Augura 已准备就绪。' }
} catch {
    $state = Read-SetupState -Path $StatePath
    if (-not $state) { $state = New-SetupState -ProductVersion $ProductVersion }
    $state.current_step = 'failed_recoverable'
    $state.pending_resume = $false
    $state.last_error_code = 'SETUP_FAILED'
    $state.last_error_detail = $_.Exception.Message
    Write-SetupState -Path $StatePath -State $state
    throw
} finally {
    foreach ($entry in $previous.GetEnumerator()) {
        if ($null -eq $entry.Value) {
            Remove-Item ("Env:" + $entry.Key) -ErrorAction SilentlyContinue
        } else {
            Set-Item -Path ("Env:" + $entry.Key) -Value $entry.Value
        }
    }
}
