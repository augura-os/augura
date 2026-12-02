[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [SecureString]$Password
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Common.psm1') -Force

$extracted = $null
try {
    $ArchivePath = (Resolve-Path $ArchivePath).Path
    if ($null -eq $Password) {
        $Password = Read-Host 'Enter the backup encryption password' -AsSecureString
    }
    Test-EncryptedArchive -ArchivePath $ArchivePath -Password $Password
    Assert-SafeArchiveEntries -ArchivePath $ArchivePath -Password $Password
    $extracted = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-inspect-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Force -Path $extracted)
    Expand-EncryptedArchive -ArchivePath $ArchivePath -Destination $extracted -Password $Password
    $manifest = Test-BackupManifest -ExtractedDir $extracted
    $bytes = ($manifest.files | Measure-Object -Property bytes -Sum).Sum
    $result = @{
        schema_version = 1
        backup_id = $manifest.backup_id
        app_version = $manifest.app_version
        created_at = $manifest.created_at
        alembic_current = $manifest.alembic_current
        file_count = @($manifest.files).Count
        bytes = $bytes
        contains = @('PostgreSQL', 'Neo4j', 'MinIO', 'uploads', 'rulings', 'configuration')
    }
    Write-Output ($result | ConvertTo-Json -Depth 5 -Compress)
} finally {
    if ($extracted -and (Test-Path $extracted)) {
        Remove-Item -Recurse -Force -Path $extracted
    }
}
