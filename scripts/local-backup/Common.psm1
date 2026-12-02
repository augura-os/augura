Set-StrictMode -Version Latest

function Write-BackupLog {
    param([string]$Message, [string]$Level = 'INFO')
    $safe = $Message
    $safe = $safe -replace '(?i)(api[_-]?key|password|token|secret)(\s*[=:]\s*)\S+', '$1$2[redacted]'
    $safe = $safe -replace '(?i)sk-[a-z0-9_-]+', '[redacted]'
    Write-Output ("[{0}] {1}" -f $Level, $safe)
}

function Invoke-NativeCommand {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int[]]$AllowedExitCodes = @(0),
        [switch]$PassThruExitCode
    )
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($AllowedExitCodes -notcontains $code) {
        $details = ($output | Out-String).Trim()
        if ($details.Length -gt 2000) {
            $details = $details.Substring($details.Length - 2000)
        }
        throw "Command failed with exit code ${code}: ${FilePath}. $details"
    }
    if ($PassThruExitCode) {
        return [PSCustomObject]@{ ExitCode = $code; Output = @($output) }
    }
    return $output
}

function Get-ProjectSettings {
    param([string]$ProjectRoot)
    $values = @{}
    $envPath = Join-Path $ProjectRoot '.env'
    if (Test-Path $envPath) {
        foreach ($line in [System.IO.File]::ReadLines($envPath)) {
            $trimmed = $line.Trim()
            if (-not $trimmed -or $trimmed.StartsWith('#') -or -not $trimmed.Contains('=')) {
                continue
            }
            $separator = $trimmed.IndexOf('=')
            $values[$trimmed.Substring(0, $separator).Trim()] = $trimmed.Substring($separator + 1).Trim()
        }
    }
    return @{
        PostgresUser = $(if ($values.ContainsKey('POSTGRES_USER')) { $values['POSTGRES_USER'] } else { 'augura' })
        PostgresDb = $(if ($values.ContainsKey('POSTGRES_DB')) { $values['POSTGRES_DB'] } else { 'augura' })
    }
}

function Get-SevenZipPath {
    foreach ($candidate in @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe'
    )) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }
    $command = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }
    throw '7-Zip is required for encrypted backups. Install 7-Zip and retry.'
}

function ConvertTo-PlainPassword {
    param([SecureString]$Password)
    if ($null -eq $Password) {
        throw 'A backup password is required.'
    }
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
}

function Enter-BackupLock {
    param([string]$LockPath)
    $parent = Split-Path -Parent $LockPath
    [void](New-Item -ItemType Directory -Force -Path $parent)
    try {
        $stream = [System.IO.FileStream]::new(
            $LockPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
    } catch [System.IO.IOException] {
        throw "Another backup or restore operation is active: $LockPath"
    }
    $content = [System.Text.Encoding]::UTF8.GetBytes("pid=$PID`n")
    $stream.Write($content, 0, $content.Length)
    $stream.Flush()
    return $stream
}

function Invoke-Compose {
    param([string]$ProjectRoot, [string[]]$Arguments)
    $composeFiles = @([System.IO.Path]::GetFullPath((Join-Path $ProjectRoot 'docker-compose.yml')))
    $compatFile = Join-Path $ProjectRoot '.augura-storage-compat.yml'
    if (Test-Path -LiteralPath $compatFile -PathType Leaf) {
        $composeFiles += [System.IO.Path]::GetFullPath($compatFile)
    }
    $mirrorFile = Join-Path $ProjectRoot '.augura-image-mirror.yml'
    if (Test-Path -LiteralPath $mirrorFile -PathType Leaf) {
        $composeFiles += [System.IO.Path]::GetFullPath($mirrorFile)
    }
    $env:COMPOSE_FILE = $composeFiles -join ';'
    Push-Location $ProjectRoot
    try {
        return Invoke-NativeCommand -FilePath 'docker' -Arguments (@('compose') + $Arguments)
    } finally {
        Pop-Location
    }
}

function Get-RunningServices {
    param([string]$ProjectRoot)
    $output = Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('ps', '--services', '--filter', 'status=running')
    return @($output | Where-Object { $_.Trim() })
}

function Assert-BackupPrerequisites {
    param([string]$ProjectRoot)
    if (-not (Test-Path (Join-Path $ProjectRoot 'docker-compose.yml'))) {
        throw 'docker-compose.yml was not found in the project directory.'
    }
    [void](Get-SevenZipPath)
    [void](Invoke-NativeCommand -FilePath 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}'))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('version'))
    $required = @('postgres', 'neo4j', 'minio', 'api', 'worker', 'web')
    $running = @(Get-RunningServices -ProjectRoot $ProjectRoot)
    $missing = @($required | Where-Object { $_ -notin $running })
    if ($missing.Count -gt 0) {
        throw "Required services are not running: $($missing -join ', ')"
    }
}

function Assert-RestorePrerequisites {
    param([string]$ProjectRoot)
    if (-not (Test-Path (Join-Path $ProjectRoot 'docker-compose.yml'))) {
        throw 'docker-compose.yml was not found in the project directory.'
    }
    [void](Get-SevenZipPath)
    [void](Invoke-NativeCommand -FilePath 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}'))
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('version'))
    $allRequired = @('postgres', 'neo4j', 'minio', 'api', 'worker', 'web')
    $running = @(Get-RunningServices -ProjectRoot $ProjectRoot)
    $missing = @($allRequired | Where-Object { $_ -notin $running })
    return [PSCustomObject]@{
        RunningServices = $running
        MissingServices = $missing
        IsRecoveryMode = ($missing.Count -gt 0)
    }
}

function Get-ActiveAnalysisJobCount {
    param([string]$ProjectRoot)
    $settings = Get-ProjectSettings -ProjectRoot $ProjectRoot
    $query = "select count(*) from analysis_jobs where status in ('pending','running')"
    $output = Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
        'exec', '-T', 'postgres', 'psql', '-U', $settings.PostgresUser,
        '-d', $settings.PostgresDb, '-At', '-c', $query
    )
    return [int]($output | Select-Object -Last 1)
}

function Stop-BackupWriters {
    param([string]$ProjectRoot)
    [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('stop', 'web', 'api', 'worker', 'neo4j'))
}

function Restore-BackupServices {
    param([string]$ProjectRoot, [string[]]$InitiallyRunning, [switch]$Recreate)
    if ($InitiallyRunning.Count -eq 0) {
        return
    }
    if ($Recreate) {
        [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments (@('up', '-d', '--force-recreate') + $InitiallyRunning))
    } else {
        [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments (@('start') + $InitiallyRunning))
    }
}

function Wait-BackupHealth {
    param([string]$ProjectRoot, [int]$TimeoutSeconds = 180)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $lastError = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
                'exec', '-T', 'postgres', 'sh', '-c', 'pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
            ))
            [void](Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @(
                'exec', '-T', 'api', 'python', '-c',
                "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/docs', timeout=5).read()"
            ))
            return
        } catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Seconds 3
        }
    }
    throw "Services did not become healthy within $TimeoutSeconds seconds: $lastError"
}

function Get-ComposeVolumeName {
    param([string]$ProjectRoot, [string]$Service, [string]$Destination)
    $containerId = Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('ps', '-a', '-q', $Service) | Select-Object -First 1
    if ($null -eq $containerId -or -not $containerId.Trim()) {
        throw "Container was not found for service $Service"
    }
    $inspect = Invoke-NativeCommand -FilePath 'docker' -Arguments @('inspect', $containerId) | ConvertFrom-Json
    $mount = $inspect[0].Mounts | Where-Object { $_.Destination -eq $Destination } | Select-Object -First 1
    if (-not $mount -or -not $mount.Name) {
        throw "Named volume was not found for ${Service}:${Destination}"
    }
    return $mount.Name
}

function Copy-TreeToBackup {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path $Source)) {
        return
    }
    [void](New-Item -ItemType Directory -Force -Path $Destination)
    [void](Copy-Item -Path (Join-Path $Source '*') -Destination $Destination -Recurse -Force)
}

function Assert-FreeSpace {
    param([string]$Path, [long]$RequiredBytes)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $drive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($fullPath))
    if ($drive.AvailableFreeSpace -lt $RequiredBytes) {
        throw "Insufficient free space. Required at least $RequiredBytes bytes; available $($drive.AvailableFreeSpace)."
    }
}

function Restore-TreeMirror {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path $Source)) {
        return
    }
    [void](New-Item -ItemType Directory -Force -Path $Destination)
    [void](Invoke-NativeCommand -FilePath 'robocopy' -Arguments @(
        $Source, $Destination, '/MIR', '/NFL', '/NDL', '/NJH', '/NJS', '/NP'
    ) -AllowedExitCodes @(0, 1, 2, 3))
}

function Get-ApplicationVersion {
    param([string]$ProjectRoot)
    $path = Join-Path $ProjectRoot 'apps/api/app/version.py'
    if (Test-Path $path) {
        $text = [System.IO.File]::ReadAllText($path)
        $match = [regex]::Match($text, 'APP_VERSION\s*=\s*"([^"]+)"')
        if ($match.Success) {
            return $match.Groups[1].Value
        }
    }
    $releaseVersionPath = Join-Path $ProjectRoot '.release-version'
    if (Test-Path -LiteralPath $releaseVersionPath -PathType Leaf) {
        $ver = ([System.IO.File]::ReadAllText($releaseVersionPath)).Trim()
        if ($ver) {
            return $ver
        }
    }
    return 'unknown'
}

function New-BackupManifest {
    param(
        [string]$StagingDir,
        [string]$ProjectRoot,
        [string]$BackupId,
        [string[]]$InitiallyRunning,
        [string]$AlembicCurrent,
        [string[]]$Images
    )
    if (-not $PSBoundParameters.ContainsKey('Images')) {
        $Images = @(Invoke-Compose -ProjectRoot $ProjectRoot -Arguments @('config', '--images'))
    }
    $files = @()
    foreach ($file in Get-ChildItem -Path $StagingDir -File -Recurse) {
        $relative = $file.FullName.Substring($StagingDir.Length).TrimStart('\', '/') -replace '\\', '/'
        $files += @{
            path = $relative
            bytes = $file.Length
            sha256 = (Get-FileHash -Algorithm SHA256 -Path $file.FullName).Hash.ToLowerInvariant()
        }
    }
    $manifest = @{
        schema_version = 1
        backup_id = $BackupId
        created_at = [DateTime]::UtcNow.ToString('o')
        app_version = Get-ApplicationVersion -ProjectRoot $ProjectRoot
        alembic_current = $AlembicCurrent
        images = $images
        initial_services = $InitiallyRunning
        files = $files
    }
    $path = Join-Path $StagingDir 'manifest.json'
    $json = $manifest | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($path, $json + "`n", [System.Text.UTF8Encoding]::new($false))
    return $path
}

function Test-BackupManifest {
    param([string]$ExtractedDir)
    $path = Join-Path $ExtractedDir 'manifest.json'
    if (-not (Test-Path $path)) {
        throw 'Backup manifest is missing.'
    }
    $manifest = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($manifest.schema_version -ne 1) {
        throw 'Unsupported backup schema version.'
    }
    $root = [System.IO.Path]::GetFullPath((Resolve-Path $ExtractedDir).Path)
    $root = $root.TrimEnd([char[]]@([char]92, [char]47)) + [System.IO.Path]::DirectorySeparatorChar
    if ($null -eq $manifest.files) {
        throw 'Backup manifest file list is missing.'
    }
    $listedPaths = @{}
    foreach ($required in @('postgres/postgres.dump', 'neo4j/neo4j.dump')) {
        if (-not (Test-Path -LiteralPath (Join-Path $ExtractedDir $required) -PathType Leaf)) {
            throw "Required backup file is missing: $required"
        }
        $listedPaths[$required] = $false
    }
    foreach ($file in $manifest.files) {
        $relative = [string]$file.path
        $normalized = $relative.Replace([char]92, [char]47)
        $segments = $normalized -split '/'
        if ([string]::IsNullOrWhiteSpace($relative) -or [System.IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or $segments -contains '..' -or $segments -contains '.' -or $segments -contains '') {
            throw "Unsafe backup manifest path: $relative"
        }
        $target = [System.IO.Path]::GetFullPath((Join-Path $root ($normalized.Replace([char]47, [System.IO.Path]::DirectorySeparatorChar))))
        if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Backup manifest path escapes the archive: $relative"
        }
        $cursor = $target
        while ($cursor.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            $entry = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Backup manifest path traverses a link: $relative"
            }
            $cursor = Split-Path -Parent $cursor
        }
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            throw "Backup file is missing: $($file.path)"
        }
        if ([string]$file.sha256 -notmatch '^[a-fA-F0-9]{64}$') {
            throw "Invalid backup file hash: $($file.path)"
        }
        $actual = (Get-FileHash -Algorithm SHA256 -Path $target).Hash.ToLowerInvariant()
        if ($actual -ne $file.sha256) {
            throw "Backup file hash mismatch: $($file.path)"
        }
        if ($listedPaths.ContainsKey($normalized)) { $listedPaths[$normalized] = $true }
    }
    foreach ($required in @($listedPaths.Keys)) {
        if (-not $listedPaths[$required]) {
            throw "Required backup file is not covered by the manifest: $required"
        }
    }
    return $manifest
}

function Protect-BackupArchive {
    param([string]$StagingDir, [string]$ArchivePath, [SecureString]$Password)
    $plain = ConvertTo-PlainPassword -Password $Password
    try {
        Push-Location $StagingDir
        try {
            [void](Invoke-NativeCommand -FilePath (Get-SevenZipPath) -Arguments @(
                'a', '-t7z', '-mhe=on', "-p$plain", $ArchivePath, '*'
            ))
        } finally {
            Pop-Location
        }
    } finally {
        $plain = $null
    }
}

function Test-EncryptedArchive {
    param([string]$ArchivePath, [SecureString]$Password)
    $plain = ConvertTo-PlainPassword -Password $Password
    try {
        [void](Invoke-NativeCommand -FilePath (Get-SevenZipPath) -Arguments @(
            't', "-p$plain", $ArchivePath
        ))
    } finally {
        $plain = $null
    }
}

function Assert-SafeArchiveEntries {
    param([string]$ArchivePath, [SecureString]$Password)
    $plain = ConvertTo-PlainPassword -Password $Password
    try {
        $listing = Invoke-NativeCommand -FilePath (Get-SevenZipPath) -Arguments @(
            'l', '-slt', '-sccUTF-8', "-p$plain", $ArchivePath
        )
    } finally {
        $plain = $null
    }

    $inEntries = $false
    $entryCount = 0
    foreach ($line in $listing) {
        $text = [string]$line
        if ($text.Trim() -eq '----------') {
            $inEntries = $true
            continue
        }
        if (-not $inEntries) { continue }
        if ($text -match '^(Symbolic Link|Hard Link)\s*=') {
            throw 'Backup archive contains a link entry, which is not supported.'
        }
        if ($text -notmatch '^Path = (.*)$') { continue }

        $entryCount++
        $relative = $Matches[1]
        $normalized = $relative.Replace([char]92, [char]47)
        $segments = $normalized -split '/'
        if ([string]::IsNullOrWhiteSpace($relative) -or [System.IO.Path]::IsPathRooted($relative) -or $relative.Contains(':') -or $segments -contains '..' -or $segments -contains '.' -or $segments -contains '') {
            throw "Backup archive contains an unsafe path: $relative"
        }
    }
    if (-not $inEntries -or $entryCount -eq 0) {
        throw 'Backup archive file list is missing or invalid.'
    }
}

function Expand-EncryptedArchive {
    param([string]$ArchivePath, [string]$Destination, [SecureString]$Password)
    $plain = ConvertTo-PlainPassword -Password $Password
    try {
        [void](Invoke-NativeCommand -FilePath (Get-SevenZipPath) -Arguments @(
            'x', "-p$plain", "-o$Destination", '-y', $ArchivePath
        ))
    } finally {
        $plain = $null
    }
}

function Write-BackupSummary {
    param([string]$ArchivePath, [string]$BackupId, [double]$ElapsedSeconds)
    $archive = Get-Item $ArchivePath
    $summary = @{
        schema_version = 1
        backup_id = $BackupId
        archive = $archive.Name
        bytes = $archive.Length
        sha256 = (Get-FileHash -Algorithm SHA256 -Path $ArchivePath).Hash.ToLowerInvariant()
        elapsed_seconds = $ElapsedSeconds
        created_at = [DateTime]::UtcNow.ToString('o')
    }
    $path = "$ArchivePath.json"
    $json = $summary | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($path, $json + "`n", [System.Text.UTF8Encoding]::new($false))
    return $path
}

Export-ModuleMember -Function @(
    'Write-BackupLog', 'Invoke-NativeCommand', 'Get-ProjectSettings',
    'Get-SevenZipPath', 'ConvertTo-PlainPassword', 'Enter-BackupLock',
    'Invoke-Compose', 'Get-RunningServices', 'Assert-BackupPrerequisites', 'Assert-RestorePrerequisites',
    'Get-ActiveAnalysisJobCount', 'Stop-BackupWriters', 'Restore-BackupServices',
    'Wait-BackupHealth', 'Get-ComposeVolumeName', 'Copy-TreeToBackup',
    'Assert-FreeSpace', 'Restore-TreeMirror', 'Get-ApplicationVersion', 'New-BackupManifest',
    'Test-BackupManifest', 'Protect-BackupArchive', 'Test-EncryptedArchive',
    'Assert-SafeArchiveEntries', 'Expand-EncryptedArchive', 'Write-BackupSummary'
)
