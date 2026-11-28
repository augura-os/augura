[CmdletBinding()]
param(
    [string]$ProjectRoot = '',
    [string]$TargetVersion = '',
    [string]$BackupRoot = (Join-Path $HOME 'AuguraBackups'),
    [SecureString]$Password
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $ProjectRoot) {
    if ($env:AUGURA_HOME) {
        $ProjectRoot = $env:AUGURA_HOME
    } elseif (Test-Path (Join-Path $HOME 'augura/docker-compose.yml')) {
        $ProjectRoot = Join-Path $HOME 'augura'
    } else {
        $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    }
}
$ProjectRoot = (Resolve-Path $ProjectRoot).Path

$backupScript = @(
    (Join-Path $PSScriptRoot 'local-backup/Backup.ps1'),
    (Join-Path $ProjectRoot 'scripts/local-backup/Backup.ps1')
) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $backupScript) {
    throw 'Upgrade stopped: Backup.ps1 was not found.'
}
$installScript = @(
    (Join-Path $PSScriptRoot '../install.ps1'),
    (Join-Path $ProjectRoot 'install.ps1')
) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $installScript) {
    throw 'Upgrade stopped: install.ps1 was not found.'
}

$backupOutput = & $backupScript -ProjectRoot $ProjectRoot -BackupRoot $BackupRoot -Password $Password
$safetyBackup = $backupOutput | Where-Object { $_ -match '\.7z$' } | Select-Object -Last 1
if (-not $safetyBackup -or -not (Test-Path $safetyBackup)) {
    throw 'Upgrade stopped: no verified safety backup was produced.'
}
Write-Output "Upgrade safety backup: $safetyBackup"

$previousErrorAction = $ErrorActionPreference
$previousVersion = $env:AUGURA_RELEASE_VERSION
$previousHome = $env:AUGURA_HOME
$previousNonInteractive = $env:AUGURA_NONINTERACTIVE
$previousUpgradeConfirmed = $env:AUGURA_UPGRADE_CONFIRMED
try {
    if ($TargetVersion) {
        $env:AUGURA_RELEASE_VERSION = $TargetVersion
    }
    $env:AUGURA_HOME = $ProjectRoot
    $env:AUGURA_NONINTERACTIVE = '1'
    $env:AUGURA_UPGRADE_CONFIRMED = '1'
    $ErrorActionPreference = 'Continue'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installScript
    $code = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousErrorAction
    if ($null -eq $previousVersion) { Remove-Item Env:AUGURA_RELEASE_VERSION -ErrorAction SilentlyContinue } else { $env:AUGURA_RELEASE_VERSION = $previousVersion }
    if ($null -eq $previousHome) { Remove-Item Env:AUGURA_HOME -ErrorAction SilentlyContinue } else { $env:AUGURA_HOME = $previousHome }
    if ($null -eq $previousNonInteractive) { Remove-Item Env:AUGURA_NONINTERACTIVE -ErrorAction SilentlyContinue } else { $env:AUGURA_NONINTERACTIVE = $previousNonInteractive }
    if ($null -eq $previousUpgradeConfirmed) { Remove-Item Env:AUGURA_UPGRADE_CONFIRMED -ErrorAction SilentlyContinue } else { $env:AUGURA_UPGRADE_CONFIRMED = $previousUpgradeConfirmed }
}
if ($code -ne 0) {
    throw "Upgrade failed with exit code $code. Safety backup: $safetyBackup. Review the error and use scripts/local-backup/Restore.ps1 only after checking the backup."
}
Write-Output "Upgrade to the requested fixed release completed: $TargetVersion"
