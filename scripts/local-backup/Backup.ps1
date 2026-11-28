[CmdletBinding()]
param(
    [string]$ProjectRoot = '',
    [string]$BackupRoot = (Join-Path $HOME 'AuguraBackups'),
    [SecureString]$Password,
    [switch]$SkipLock
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Common.psm1') -Force

$lock = $null
$staging = $null
$initiallyRunning = @()
$started = [DateTime]::UtcNow
$backupId = 'augura-' + $started.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$archive = $null

try {
    if (-not $ProjectRoot) {
        $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    }
    $ProjectRoot = (Resolve-Path $ProjectRoot).Path
    Assert-BackupPrerequisites -ProjectRoot $ProjectRoot
    $activeJobs = Get-ActiveAnalysisJobCount -ProjectRoot $ProjectRoot
    if ($activeJobs -gt 0) {
        throw "There are $activeJobs active analysis jobs. Wait for them to finish before backing up."
    }
    [void](New-Item -ItemType Directory -Force -Path $BackupRoot)
    if (-not $SkipLock) {
        $lock = Enter-BackupLock -LockPath (Join-Path $ProjectRoot '.augura-local-backup.lock')
    }
    $initiallyRunning = @(Get-RunningServices -ProjectRoot $ProjectRoot)
    $staging = Join-Path $BackupRoot ('.staging-' + $backupId)
    foreach ($dir in @('postgres', 'neo4j', 'minio', 'uploads', 'rulings', 'config')) {
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $staging $dir))
    }

    $alembicOutput = Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('exec', '-T', 'api', 'alembic', 'current') | Out-String
    $alembicLines = @($alembicOutput -split '\r?\n' | Where-Object { $_.Trim() -match '^[A-Za-z0-9]+_' })
    $alembic = $(if ($alembicLines.Count -gt 0) { $alembicLines[-1].Trim() } else { 'unknown' })
    $settings = Get-ProjectSettings -ProjectRoot $ProjectRoot
    $neo4jVolume = Get-ComposeVolumeName -ProjectRoot $ProjectRoot -Service 'neo4j' -Destination '/data'

    Write-BackupLog 'Entering the full-stop backup window.'
    Stop-BackupWriters -ProjectRoot $ProjectRoot

    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'exec', '-T', 'postgres', 'pg_dump', '-U', $settings.PostgresUser,
        '-d', $settings.PostgresDb, '-Fc', '-f', '/tmp/augura-backup.dump'
    ))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'cp', 'postgres:/tmp/augura-backup.dump', (Join-Path $staging 'postgres/postgres.dump')
    ))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'exec', '-T', 'postgres', 'rm', '-f', '/tmp/augura-backup.dump'
    ))

    $neo4jDumpDir = Join-Path $staging 'neo4j'
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'run', '--rm', '--no-deps',
        '-v', "${neo4jVolume}:/data", '-v', "${neo4jDumpDir}:/backups",
        'neo4j', 'neo4j-admin', 'database', 'dump', 'neo4j', '--to-path=/backups'
    ))

    $minioDir = Join-Path $staging 'minio'
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'run', '--rm', '--no-deps', '--entrypoint', 'sh',
        '-v', "${minioDir}:/backup", 'minio-init', '-c',
        'CLI=$(command -v mcli || command -v mc) && "$CLI" --config-dir /tmp/mc-backup alias set local http://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" && "$CLI" --config-dir /tmp/mc-backup mirror --overwrite "local/$MINIO_BUCKET" /backup'
    ))

    Copy-TreeToBackup -Source (Join-Path $ProjectRoot 'uploads') -Destination (Join-Path $staging 'uploads')
    $rulings = Join-Path $ProjectRoot 'docs/case-rulings.json'
    if (Test-Path $rulings) {
        Copy-Item $rulings -Destination (Join-Path $staging 'rulings/case-rulings.json') -Force
    }
    $envFile = Join-Path $ProjectRoot '.env'
    if (Test-Path $envFile) {
        Copy-Item $envFile -Destination (Join-Path $staging 'config/project.env') -Force
    }
    Copy-Item (Join-Path $ProjectRoot 'docker-compose.yml') -Destination (Join-Path $staging 'config/docker-compose.yml') -Force
    $stagingBytes = (Get-ChildItem -Path $staging -File -Recurse | Measure-Object -Property Length -Sum).Sum
    Assert-FreeSpace -Path $BackupRoot -RequiredBytes ([long]$stagingBytes)

    [void](New-BackupManifest -StagingDir $staging -ProjectRoot $ProjectRoot -BackupId $backupId -InitiallyRunning $initiallyRunning -AlembicCurrent $alembic)
    $archive = Join-Path $BackupRoot ($backupId + '.7z')
    if ($null -eq $Password) {
        $Password = Read-Host 'Choose an encryption password for this backup' -AsSecureString
    }
    Protect-BackupArchive -StagingDir $staging -ArchivePath $archive -Password $Password
    Test-EncryptedArchive -ArchivePath $archive -Password $Password
    $elapsed = ([DateTime]::UtcNow - $started).TotalSeconds
    $summary = Write-BackupSummary -ArchivePath $archive -BackupId $backupId -ElapsedSeconds $elapsed
    Write-BackupLog "Encrypted backup created: $archive"
    Write-BackupLog "Backup summary: $summary"
    Write-Output $archive
} catch {
    Write-BackupLog -Level 'ERROR' -Message $_.Exception.Message
    throw
} finally {
    if ($initiallyRunning.Count -gt 0) {
        try {
            Restore-BackupServices -ProjectRoot $ProjectRoot -InitiallyRunning $initiallyRunning
            Wait-BackupHealth -ProjectRoot $ProjectRoot
            Write-BackupLog 'Services restored and healthy.'
        } catch {
            Write-BackupLog -Level 'ERROR' -Message "Service recovery failed: $($_.Exception.Message)"
        }
    }
    if ($lock) {
        $lock.Dispose()
    }
    if ($staging -and (Test-Path $staging)) {
        Remove-Item -Recurse -Force -Path $staging
    }
}
