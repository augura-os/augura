[CmdletBinding()]
param(
    [string]$ProjectRoot = '',
    [string]$OutputDir = '',
    [string]$Version = '',
    [string]$AlembicHead = '0027_auto_merge_dna_snapshot',
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^sha256:[0-9a-fA-F]{64}$')]
    [string]$ApiDigest,
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^sha256:[0-9a-fA-F]{64}$')]
    [string]$WebDigest,
    [string]$PostgresDigest = 'sha256:cf78e76683b9ca8c5733cbbdce6c9262b45b6767934dd0a95e671f9a0fc20685',
    [string]$Neo4jDigest = 'sha256:22ec5cd05a8cbb372fc4bed5e384c30bc75fd92504c72be4462039761b105f61',
    [string]$SiloTag = 'RELEASE.2026-11-12T00-00-00Z',
    [string]$SiloDigest = 'sha256:c20d112390b9a9ce8c11b8af95ad35bcaa62f4759663c09c936cd8d2b511f329',
    [string]$MirrorRegistry = '',
    [switch]$CompileExe
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $ProjectRoot) {
    $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
}
$ProjectRoot = (Resolve-Path $ProjectRoot).Path

$verText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'apps/api/app/version.py'), [System.Text.Encoding]::UTF8)
$m = [regex]::Match($verText, 'APP_VERSION\s*=\s*"([^"]+)"')
if (-not $m.Success) { throw 'Could not read APP_VERSION from apps/api/app/version.py' }
$sourceVersion = $m.Groups[1].Value
if (-not $Version) { $Version = $sourceVersion }
$Tag = if ($Version.StartsWith('v')) { $Version } else { "v$Version" }
$AppVersion = $Tag.TrimStart('v')
if ($AppVersion -ne $sourceVersion) {
    throw "Release version $AppVersion does not match APP_VERSION $sourceVersion"
}
$AlembicPath = Join-Path $ProjectRoot "apps/api/alembic/versions/$AlembicHead.py"
if (-not (Test-Path -LiteralPath $AlembicPath -PathType Leaf)) {
    throw "Alembic head file was not found: $AlembicHead"
}

if (-not $OutputDir) {
    $OutputDir = Join-Path $ProjectRoot "dist/release-$Tag"
}
[void](New-Item -ItemType Directory -Force -Path $OutputDir)
$OutputDir = (Resolve-Path $OutputDir).Path

function Get-Sha256([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    $parent = Split-Path -Parent $Path
    if ($parent) { [void](New-Item -ItemType Directory -Force -Path $parent) }
    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

$apiPinned = "ghcr.io/augura-os/augura-api:${Tag}@${ApiDigest}"
$webPinned = "ghcr.io/augura-os/augura-web:${Tag}@${WebDigest}"
$postgresPinned = "postgres:16-alpine@${PostgresDigest}"
$neo4jPinned = "neo4j:5-community@${Neo4jDigest}"
$siloPinned = "docker.io/pgsty/silo:${SiloTag}@${SiloDigest}"
$MirrorRegistry = $MirrorRegistry.Trim().TrimEnd('/')
if ($MirrorRegistry -and ($MirrorRegistry -notmatch '^[A-Za-z0-9.-]+(?::[0-9]{1,5})?(?:/[A-Za-z0-9._-]+)+$')) {
    throw 'MirrorRegistry must be a complete registry host and namespace path without a URL scheme.'
}
function Get-ImageCandidates([string]$Official, [string]$MirrorPath, [string]$PublicFallback) {
    $candidates = @($Official)
    if ($MirrorRegistry) {
        $officialName = $Official.Split('@')[0]
        $tag = $officialName.Substring($officialName.LastIndexOf(':'))
        $candidates += "$MirrorRegistry/${MirrorPath}${tag}@$($Official.Split('@')[1])"
    }
    $candidates += $PublicFallback
    return @($candidates | Select-Object -Unique)
}

# 1. Generate docker-compose.release.yml from repo docker-compose.yml, pinning all image digests
#    and replacing legacy MinIO images with pinned pgsty/silo + mcli compatibility.
$composeSrc = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'docker-compose.yml'), [System.Text.Encoding]::UTF8)
$composeRel = $composeSrc
$composeRel = $composeRel -replace '(?m)^(\s*image:\s*)ghcr\.io/augura-os/augura-api:latest\s*$', "`$1$apiPinned"
$composeRel = $composeRel -replace '(?m)^(\s*image:\s*)ghcr\.io/augura-os/augura-web:latest\s*$', "`$1$webPinned"
$composeRel = $composeRel -replace '(?m)^(\s*image:\s*)postgres:16-alpine\s*$', "`$1$postgresPinned"
$composeRel = $composeRel -replace '(?m)^(\s*image:\s*)neo4j:5-community\s*$', "`$1$neo4jPinned"
$composeRel = $composeRel -replace '(?m)^(\s*image:\s*)minio/minio:latest\s*$', "`$1$siloPinned"
$composeRel = $composeRel -replace '(?m)^(\s*image:\s*)minio/mc:latest\s*$', "`$1$siloPinned"
# Strip source build blocks in release compose so docker compose always runs prebuilt pinned images
$composeRel = [regex]::Replace($composeRel, '(?m)^\s*build:\r?\n\s*context:\s*\.\r?\n\s*dockerfile:\s*[^\r\n]+\r?\n', '')
foreach ($expected in @($apiPinned, $webPinned, $postgresPinned, $neo4jPinned, $siloPinned)) {
    if (-not $composeRel.Contains($expected)) {
        throw "Failed to pin expected image in docker-compose.release.yml: $expected"
    }
}
$releaseComposePath = Join-Path $OutputDir 'docker-compose.release.yml'
Write-Utf8NoBom $releaseComposePath $composeRel

# 2. Copy release.env / .env.example and flat runtime scripts for Augura assets archive
$envExampleSrc = Join-Path $ProjectRoot '.env.example'
$releaseEnvPath = Join-Path $OutputDir 'release.env'
Copy-Item -LiteralPath $envExampleSrc -Destination $releaseEnvPath -Force
Copy-Item -LiteralPath (Join-Path $ProjectRoot 'install.ps1') -Destination (Join-Path $OutputDir 'install.ps1') -Force
Copy-Item -LiteralPath (Join-Path $ProjectRoot 'install.bat') -Destination (Join-Path $OutputDir 'install.bat') -Force
Copy-Item -LiteralPath (Join-Path $ProjectRoot 'scripts/install.sh') -Destination (Join-Path $OutputDir 'install.sh') -Force
Copy-Item -LiteralPath (Join-Path $ProjectRoot 'docs/local-backup-restore.md') -Destination (Join-Path $OutputDir 'local-backup-restore.md') -Force
Copy-Item -LiteralPath (Join-Path $ProjectRoot 'docs/local-security.md') -Destination (Join-Path $OutputDir 'local-security.md') -Force

# 3. Stage clean assets zip tree with zero duplicate nested paths
$zipStage = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-release-stage-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Force -Path $zipStage)
try {
    $copyPairs = @(
        @{ Src = $releaseComposePath; Rel = 'docker-compose.release.yml' },
        @{ Src = $releaseEnvPath; Rel = 'release.env' },
        @{ Src = $envExampleSrc; Rel = '.env.example' },
        @{ Src = (Join-Path $ProjectRoot 'install.bat'); Rel = 'install.bat' },
        @{ Src = (Join-Path $ProjectRoot 'install.ps1'); Rel = 'install.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/install.sh'); Rel = 'scripts/install.sh' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/upgrade-local.ps1'); Rel = 'scripts/upgrade-local.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/installer/Install-Augura.cmd'); Rel = 'scripts/installer/Install-Augura.cmd' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/launcher/AuguraLauncher.cmd'); Rel = 'scripts/launcher/AuguraLauncher.cmd' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/launcher/AuguraLauncher.ps1'); Rel = 'scripts/launcher/AuguraLauncher.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/launcher/LauncherCommon.psm1'); Rel = 'scripts/launcher/LauncherCommon.psm1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/setup/Dependencies.psm1'); Rel = 'scripts/setup/Dependencies.psm1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/setup/Invoke-Setup.ps1'); Rel = 'scripts/setup/Invoke-Setup.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/setup/SetupCommon.psm1'); Rel = 'scripts/setup/SetupCommon.psm1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/local-backup/Backup.ps1'); Rel = 'scripts/local-backup/Backup.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/local-backup/Common.psm1'); Rel = 'scripts/local-backup/Common.psm1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/local-backup/Inspect.ps1'); Rel = 'scripts/local-backup/Inspect.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'scripts/local-backup/Restore.ps1'); Rel = 'scripts/local-backup/Restore.ps1' },
        @{ Src = (Join-Path $ProjectRoot 'docs/launcher.md'); Rel = 'docs/launcher.md' },
        @{ Src = (Join-Path $ProjectRoot 'docs/local-backup-restore.md'); Rel = 'docs/local-backup-restore.md' },
        @{ Src = (Join-Path $ProjectRoot 'docs/local-security.md'); Rel = 'docs/local-security.md' },
        @{ Src = (Join-Path $ProjectRoot 'docs/release-and-upgrade.md'); Rel = 'docs/release-and-upgrade.md' }
    )
    $assetEntries = @()
    foreach ($pair in $copyPairs) {
        if (-not (Test-Path -LiteralPath $pair.Src -PathType Leaf)) {
            throw "Missing release asset source: $($pair.Src)"
        }
        $dest = Join-Path $zipStage ($pair.Rel -replace '/', '\')
        $destParent = Split-Path -Parent $dest
        if ($destParent) { [void](New-Item -ItemType Directory -Force -Path $destParent) }
        Copy-Item -LiteralPath $pair.Src -Destination $dest -Force
        $item = Get-Item -LiteralPath $dest
        $assetEntries += [ordered]@{
            path = $pair.Rel
            bytes = [long]$item.Length
            sha256 = (Get-Sha256 $dest)
        }
    }

    $manifest = [ordered]@{
        schema_version = 1
        version = $Tag
        app_version = $AppVersion
        generated_at = [DateTime]::UtcNow.ToString('o')
        alembic_head = $AlembicHead
        upgrade = [ordered]@{
            from_versions = @('v0.12.0', 'v0.12.1', 'v0.13.0', 'v0.14.0', 'v0.14.1', 'legacy-unversioned')
            requires_full_backup = $true
            database_rollback = 'v0.14.1: no schema change; v0.14.0: alembic downgrade 0026; older: restore-required'
        }
        signing = [ordered]@{
            installer_required_for_public_release = $false
            status = 'unsigned-beta'
        }
        images = @(
            [ordered]@{ source = 'ghcr.io/augura-os/augura-api'; reference = "ghcr.io/augura-os/augura-api:${Tag}"; digest = $ApiDigest; pinned = $apiPinned; candidates = @(Get-ImageCandidates $apiPinned 'augura-api' "ghcr.nju.edu.cn/augura-os/augura-api:${Tag}@${ApiDigest}") },
            [ordered]@{ source = 'ghcr.io/augura-os/augura-web'; reference = "ghcr.io/augura-os/augura-web:${Tag}"; digest = $WebDigest; pinned = $webPinned; candidates = @(Get-ImageCandidates $webPinned 'augura-web' "ghcr.nju.edu.cn/augura-os/augura-web:${Tag}@${WebDigest}") },
            [ordered]@{ source = 'postgres'; reference = 'postgres:16-alpine'; digest = $PostgresDigest; pinned = $postgresPinned; candidates = @(Get-ImageCandidates $postgresPinned 'postgres' "docker.m.daocloud.io/library/postgres:16-alpine@${PostgresDigest}") },
            [ordered]@{ source = 'neo4j'; reference = 'neo4j:5-community'; digest = $Neo4jDigest; pinned = $neo4jPinned; candidates = @(Get-ImageCandidates $neo4jPinned 'neo4j' "docker.m.daocloud.io/library/neo4j:5-community@${Neo4jDigest}") },
            [ordered]@{ source = 'docker.io/pgsty/silo'; reference = "docker.io/pgsty/silo:${SiloTag}"; digest = $SiloDigest; pinned = $siloPinned; candidates = @(Get-ImageCandidates $siloPinned 'silo' "docker.m.daocloud.io/pgsty/silo:${SiloTag}@${SiloDigest}") }
        )
        assets = $assetEntries
    }
    $manifestPath = Join-Path $OutputDir 'release-manifest.json'
    Write-Utf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 8) + "`n")
    Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $zipStage 'release-manifest.json') -Force

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipPath = Join-Path $OutputDir "Augura-$Tag-assets.zip"
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($zipStage, $zipPath)
} finally {
    Remove-Item -LiteralPath $zipStage -Recurse -Force -ErrorAction SilentlyContinue
}

# 4. Optional Inno Setup compilation
$setupBaseName = "Augura-Setup-$Tag"
$setupExePath = Join-Path $OutputDir "$setupBaseName.exe"
if ($CompileExe) {
    $isccCandidates = @(
        (Get-Command ISCC.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source),
        'C:\Program Files (x86)\Inno Setup 6\ISCC.exe',
        'C:\Program Files\Inno Setup 6\ISCC.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    $iscc = $isccCandidates | Select-Object -First 1
    if (-not $iscc) { throw 'ISCC.exe (Inno Setup 6) not found.' }

    $issPath = Join-Path $PSScriptRoot 'Augura-Setup.iss'
    & $iscc `
        "/DAppVersion=$AppVersion" `
        "/DAppVerName=Augura $AppVersion" `
        "/DOutputBaseFilename=$setupBaseName" `
        "/DSourceRoot=$ProjectRoot" `
        "/DOutputDir=$OutputDir" `
        $issPath
    if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE" }
}

# 5. Generate SHA256SUMS for every deliverable in OutputDir
$sumLines = @()
foreach ($file in (Get-ChildItem -LiteralPath $OutputDir -File | Where-Object { $_.Name -ne 'SHA256SUMS' } | Sort-Object Name)) {
    $sumLines += ('{0}  {1}' -f (Get-Sha256 $file.FullName), $file.Name)
}
Write-Utf8NoBom (Join-Path $OutputDir 'SHA256SUMS') (($sumLines -join "`n") + "`n")

Write-Output "Built release bundle in: $OutputDir"
if (Test-Path -LiteralPath $setupExePath) {
    Write-Output ("Setup EXE: {0} ({1} bytes, SHA256={2})" -f $setupExePath, (Get-Item $setupExePath).Length, (Get-Sha256 $setupExePath))
}
