[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [string]$ProjectRoot = '',
    [SecureString]$Password,
    [switch]$ConfirmRestore,
    [switch]$SkipSafetyBackup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Common.psm1') -Force

$extracted = $null
$initiallyRunning = @()
$currentDataChanged = $false
$safetyBackup = $null
$lock = $null

try {
    if (-not $ProjectRoot) {
        $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    }
    $ProjectRoot = (Resolve-Path $ProjectRoot).Path
    $ArchivePath = (Resolve-Path $ArchivePath).Path
    $restorePrecheck = Assert-RestorePrerequisites -ProjectRoot $ProjectRoot
    if (-not $ConfirmRestore) {
        throw 'Restore requires -ConfirmRestore. Review the backup version, time and impact before proceeding.'
    }
    if ($null -eq $Password) {
        $Password = Read-Host 'Enter the backup encryption password' -AsSecureString
    }
    Test-EncryptedArchive -ArchivePath $ArchivePath -Password $Password
    Assert-SafeArchiveEntries -ArchivePath $ArchivePath -Password $Password
    $extracted = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-restore-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Force -Path $extracted)
    Expand-EncryptedArchive -ArchivePath $ArchivePath -Destination $extracted -Password $Password
    $manifest = Test-BackupManifest -ExtractedDir $extracted
    $currentVersion = Get-ApplicationVersion -ProjectRoot $ProjectRoot
    if ($manifest.app_version -ne 'unknown' -and $currentVersion -ne 'unknown') {
        $backupMajor = $manifest.app_version.Split('.')[0]
        $currentMajor = $currentVersion.Split('.')[0]
        if ($backupMajor -ne $currentMajor) {
            throw "Backup major version $($manifest.app_version) is incompatible with current version $currentVersion."
        }
    }
    $restoreBytes = (Get-ChildItem -Path $extracted -File -Recurse | Measure-Object -Property Length -Sum).Sum
    Assert-FreeSpace -Path $ProjectRoot -RequiredBytes ([long][math]::Ceiling($restoreBytes * 1.2))
    Write-BackupLog "Verified backup $($manifest.backup_id), app version $($manifest.app_version), created $($manifest.created_at)."

    $lock = Enter-BackupLock -LockPath (Join-Path $ProjectRoot '.augura-local-backup.lock')
    if ($SkipSafetyBackup) {
        Write-BackupLog -Level 'WARN' -Message "Disaster recovery explicitly requested without a current-data safety backup (missing services: $($restorePrecheck.MissingServices -join ', '))."
        [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('up', '-d', 'postgres', 'minio'))
        $initiallyRunning = @('postgres', 'neo4j', 'minio', 'api', 'worker', 'web')
    } else {
        try {
            if ($restorePrecheck.IsRecoveryMode) {
                Write-BackupLog -Level 'WARN' -Message "Services are stopped; attempting to start them for a current-data safety backup before restore."
                [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('up', '-d'))
            }
            $safetyRoot = Join-Path (Split-Path -Parent $ArchivePath) 'safety-before-restore'
            $backupOutput = & (Join-Path $PSScriptRoot 'Backup.ps1') -ProjectRoot $ProjectRoot -BackupRoot $safetyRoot -Password $Password -SkipLock
            $safetyBackup = $backupOutput | Where-Object { $_ -match '\.7z$' } | Select-Object -Last 1
            if (-not $safetyBackup -or -not (Test-Path $safetyBackup)) {
                throw 'Safety backup path was not produced.'
            }
        } catch {
            throw "SAFETY_BACKUP_FAILED: current data could not be backed up safely. $($_.Exception.Message) Retry after fixing the cause, or explicitly confirm disaster recovery with -SkipSafetyBackup."
        }
        Write-BackupLog "Current data safety backup created: $safetyBackup"
        $initiallyRunning = @(Get-RunningServices -ProjectRoot $ProjectRoot)
    }
    $neo4jVolume = Get-ComposeVolumeName -ProjectRoot $ProjectRoot -Service 'neo4j' -Destination '/data'
    $currentDataChanged = $true
    Stop-BackupWriters -ProjectRoot $ProjectRoot
    $settings = Get-ProjectSettings -ProjectRoot $ProjectRoot

    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'cp', (Join-Path $extracted 'postgres/postgres.dump'), 'postgres:/tmp/augura-restore.dump'
    ))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'exec', '-T', 'postgres', 'psql', '-U', $settings.PostgresUser,
        '-d', $settings.PostgresDb, '-v', 'ON_ERROR_STOP=1', '-c',
        'DROP SCHEMA public CASCADE; CREATE SCHEMA public;'
    ))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'exec', '-T', 'postgres', 'pg_restore', '-U', $settings.PostgresUser,
        '-d', $settings.PostgresDb, '-Fc',
        '--no-owner', '--no-privileges', '/tmp/augura-restore.dump'
    ))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'exec', '-T', 'postgres', 'rm', '-f', '/tmp/augura-restore.dump'
    ))

    $neo4jDumpDir = Join-Path $extracted 'neo4j'
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'run', '--rm', '--no-deps',
        '-v', "${neo4jVolume}:/data", '-v', "${neo4jDumpDir}:/backups",
        'neo4j', 'neo4j-admin', 'database', 'load', 'neo4j',
        '--from-path=/backups', '--overwrite-destination=true'
    ))

    $minioDir = Join-Path $extracted 'minio'
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'run', '--rm', '--no-deps', '--entrypoint', 'sh',
        '-v', "${minioDir}:/backup", 'minio-init', '-c',
        'CLI=$(command -v mcli || command -v mc) && "$CLI" --config-dir /tmp/mc-backup alias set local http://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" && "$CLI" --config-dir /tmp/mc-backup mirror --overwrite --remove /backup "local/$MINIO_BUCKET"'
    ))

    Restore-TreeMirror -Source (Join-Path $extracted 'uploads') -Destination (Join-Path $ProjectRoot 'uploads')
    $rulingBackup = Join-Path $extracted 'rulings/case-rulings.json'
    if (Test-Path $rulingBackup) {
        Copy-Item $rulingBackup -Destination (Join-Path $ProjectRoot 'docs/case-rulings.json') -Force
    }
    $envBackup = Join-Path $extracted 'config/project.env'
    if (Test-Path $envBackup) {
        Copy-Item $envBackup -Destination (Join-Path $ProjectRoot '.env') -Force
    }

    Restore-BackupServices -ProjectRoot $ProjectRoot -InitiallyRunning $initiallyRunning -Recreate
    Wait-BackupHealth -ProjectRoot $ProjectRoot
    $currentDataChanged = $false
    Write-BackupLog "Restore completed and services are healthy: $ArchivePath"
    Write-Output $ArchivePath
} catch {
    Write-BackupLog -Level 'ERROR' -Message $_.Exception.Message
    if ($currentDataChanged) {
        Write-BackupLog -Level 'ERROR' -Message "Restore did not complete. Data may have changed and writer services were left stopped. Safety backup: $safetyBackup. Review the failure or restore the safety archive before restarting the application."
    }
    throw
} finally {
    if ($lock) {
        $lock.Dispose()
    }
    if ($extracted -and (Test-Path $extracted)) {
        Remove-Item -Recurse -Force -Path $extracted
    }
}
