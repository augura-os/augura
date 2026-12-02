Set-StrictMode -Version Latest

function Initialize-AuguraDockerPath {
    param([string[]]$CandidatePaths = @())

    if ($CandidatePaths.Count -eq 0) {
        $CandidatePaths = @(
            'C:\Program Files\Docker\Docker\resources\bin',
            (Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\resources\bin')
        )
    }
    foreach ($path in $CandidatePaths) {
        if ((Test-Path $path) -and ($env:Path -notlike "*$path*")) {
            $env:Path = "$env:Path;$path"
        }
    }
    return [bool](Get-Command docker -ErrorAction SilentlyContinue)
}

function Initialize-AuguraComposeEnvironment {
    param([Parameter(Mandatory = $true)][string]$ProjectRoot)

    $composeFiles = @((Join-Path $ProjectRoot 'docker-compose.yml'))
    $compatFile = Join-Path $ProjectRoot '.augura-storage-compat.yml'
    if (Test-Path -LiteralPath $compatFile -PathType Leaf) {
        $composeFiles += $compatFile
    }
    $mirrorFile = Join-Path $ProjectRoot '.augura-image-mirror.yml'
    if (Test-Path -LiteralPath $mirrorFile -PathType Leaf) {
        $composeFiles += $mirrorFile
    }
    $resolved = @($composeFiles | ForEach-Object { [System.IO.Path]::GetFullPath($_) })
    $env:COMPOSE_FILE = $resolved -join ';'
}

function Test-AuguraLocalPortAvailable {
    param([int]$Port)
    $listener = $null
    try {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
        $listener.Start()
        return $true
    } catch {
        return $false
    } finally {
        if ($listener) { $listener.Stop() }
    }
}

function Test-AuguraMinioPortOwned {
    param([int]$Port, [int]$ContainerPort)
    $containers = @(& docker ps -a -q --filter 'label=com.docker.compose.service=minio' 2>$null)
    if ($LASTEXITCODE -ne 0) { return $false }
    foreach ($containerId in $containers) {
        $containerId = ([string]$containerId).Trim()
        if (-not $containerId) { continue }
        $json = & docker inspect --format '{{json .NetworkSettings.Ports}}' $containerId 2>$null
        if ($LASTEXITCODE -ne 0) { continue }
        try {
            $mappings = ($json | Out-String).Trim() | ConvertFrom-Json
            $binding = $mappings.PSObject.Properties["$ContainerPort/tcp"].Value
            if (@($binding) | Where-Object { [int]$_.HostPort -eq $Port -and $_.HostIp -eq '127.0.0.1' }) { return $true }
        } catch {}
    }
    return $false
}

function Find-AuguraLocalPort {
    param([int[]]$ExcludedPorts = @())
    $minimum = 20000
    $range = 25000
    $start = Get-Random -Minimum $minimum -Maximum ($minimum + $range)
    for ($offset = 0; $offset -lt $range; $offset++) {
        $candidate = $minimum + (($start - $minimum + $offset) % $range)
        if ($candidate -in $ExcludedPorts) { continue }
        if (Test-AuguraLocalPortAvailable -Port $candidate) { return $candidate }
    }
    throw 'Windows refused all tested local ports in the launcher allocation range.'
}

function Set-AuguraEnvValue {
    param([string]$Text, [string]$Name, [string]$Value)
    $pattern = '(?m)^' + [regex]::Escape($Name) + '=[^\r\n]*'
    if ([regex]::IsMatch($Text, $pattern)) {
        return [regex]::Replace($Text, $pattern, "$Name=$Value")
    }
    return $Text.TrimEnd() + "`r`n$Name=$Value`r`n"
}

function Initialize-AuguraMinioPorts {
    param([string]$ProjectRoot, [int[]]$ExcludedPorts = @())
    $envPath = Join-Path $ProjectRoot '.env'
    $composePath = Join-Path $ProjectRoot 'docker-compose.yml'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf) -or -not (Test-Path -LiteralPath $composePath -PathType Leaf)) {
        throw 'Augura environment or Compose file is missing; continue setup from the Launcher.'
    }

    $envText = [System.IO.File]::ReadAllText($envPath, [System.Text.Encoding]::UTF8)
    $composeText = [System.IO.File]::ReadAllText($composePath, [System.Text.Encoding]::UTF8)
    $ports = @(
        [PSCustomObject]@{ Name = 'MINIO_API_HOST_PORT'; ContainerPort = 9000 },
        [PSCustomObject]@{ Name = 'MINIO_CONSOLE_HOST_PORT'; ContainerPort = 9001 }
    )
    $selected = @($ExcludedPorts)
    foreach ($entry in $ports) {
        $match = [regex]::Match($envText, '(?m)^' + [regex]::Escape($entry.Name) + '=["'']?(\d+)["'']?\s*$')
        $port = 0
        if ($match.Success) { [void][int]::TryParse($match.Groups[1].Value, [ref]$port) }
        $valid = $port -ge 1024 -and $port -le 65535 -and $port -notin $selected
        $ownedByAugura = $valid -and (Test-AuguraMinioPortOwned -Port $port -ContainerPort $entry.ContainerPort)
        if (-not $valid -or (-not $ownedByAugura -and -not (Test-AuguraLocalPortAvailable -Port $port))) {
            $port = Find-AuguraLocalPort -ExcludedPorts $selected
            $envText = Set-AuguraEnvValue -Text $envText -Name $entry.Name -Value ([string]$port)
        }
        $selected += $port
    }

    $mappings = @(
        [PSCustomObject]@{ Source = '127.0.0.1:9000:9000'; Target = '127.0.0.1:${MINIO_API_HOST_PORT:-9000}:9000'; Variable = '${MINIO_API_HOST_PORT' },
        [PSCustomObject]@{ Source = '127.0.0.1:9001:9001'; Target = '127.0.0.1:${MINIO_CONSOLE_HOST_PORT:-9001}:9001'; Variable = '${MINIO_CONSOLE_HOST_PORT' }
    )
    $composeChanged = $false
    foreach ($mapping in $mappings) {
        $sourceCount = ([regex]::Matches($composeText, [regex]::Escape($mapping.Source))).Count
        if ($sourceCount -eq 1) {
            $composeText = $composeText.Replace($mapping.Source, $mapping.Target)
            $composeChanged = $true
        } elseif ($sourceCount -ne 0 -or $composeText -notmatch [regex]::Escape($mapping.Variable)) {
            throw 'This Augura Compose file does not have a supported MinIO port mapping. Update Augura from the Launcher before starting services.'
        }
    }

    [System.IO.File]::WriteAllText($envPath, $envText, [System.Text.UTF8Encoding]::new($false))
    if ($composeChanged) {
        [System.IO.File]::WriteAllText($composePath, $composeText, [System.Text.UTF8Encoding]::new($false))
        $hashPath = Join-Path $ProjectRoot '.release-asset-hashes.json'
        if (Test-Path -LiteralPath $hashPath -PathType Leaf) {
            try {
                $hashRecord = [System.IO.File]::ReadAllText($hashPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                $patchedHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $composePath).Hash.ToLowerInvariant()
                $hashRecord | Add-Member -NotePropertyName 'docker-compose.yml' -NotePropertyValue $patchedHash -Force
                [System.IO.File]::WriteAllText($hashPath, ($hashRecord | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
            } catch {
                throw 'The local release hash record could not be updated after preparing the Compose port mapping.'
            }
        }
    }
    return [PSCustomObject]@{
        ApiPort = [int]([regex]::Match($envText, '(?m)^MINIO_API_HOST_PORT=(\d+)\s*$').Groups[1].Value)
        ConsolePort = [int]([regex]::Match($envText, '(?m)^MINIO_CONSOLE_HOST_PORT=(\d+)\s*$').Groups[1].Value)
    }
}

function Start-AuguraComposeServices {
    param([Parameter(Mandatory = $true)][string]$ProjectRoot)
    if (-not (Initialize-AuguraDockerPath)) { throw 'Docker CLI was not found. Start or reinstall Docker Desktop, then retry.' }
    Initialize-AuguraComposeEnvironment -ProjectRoot $ProjectRoot
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $ports = Initialize-AuguraMinioPorts -ProjectRoot $ProjectRoot
        Push-Location $ProjectRoot
        try {
            $output = @(& docker compose up -d 2>&1 | ForEach-Object { [string]$_ })
            $code = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($code -eq 0) { return $true }
        $outputText = $output -join [Environment]::NewLine
        $bindFailure = $outputText -match '(?i)ports are not available|bind:.*(forbidden|access|address already in use)'
        if ($bindFailure -and $attempt -lt 3) {
            $apiFailed = $outputText.Contains([string]$ports.ApiPort)
            $consoleFailed = $outputText.Contains([string]$ports.ConsolePort)
            if ($apiFailed) {
                $envPath = Join-Path $ProjectRoot '.env'
                $envText = [System.IO.File]::ReadAllText($envPath, [System.Text.Encoding]::UTF8)
                $newPort = Find-AuguraLocalPort -ExcludedPorts @($ports.ConsolePort)
                $envText = Set-AuguraEnvValue -Text $envText -Name 'MINIO_API_HOST_PORT' -Value ([string]$newPort)
                [System.IO.File]::WriteAllText($envPath, $envText, [System.Text.UTF8Encoding]::new($false))
            } elseif ($consoleFailed) {
                $envPath = Join-Path $ProjectRoot '.env'
                $envText = [System.IO.File]::ReadAllText($envPath, [System.Text.Encoding]::UTF8)
                $newPort = Find-AuguraLocalPort -ExcludedPorts @($ports.ApiPort)
                $envText = Set-AuguraEnvValue -Text $envText -Name 'MINIO_CONSOLE_HOST_PORT' -Value ([string]$newPort)
                [System.IO.File]::WriteAllText($envPath, $envText, [System.Text.UTF8Encoding]::new($false))
            } else {
                throw "Docker refused the MinIO API/console port binding. $outputText"
            }
            continue
        }
        throw "Docker Compose could not start Augura (exit $code). $outputText"
    }
    throw 'Docker Compose could not start Augura after three port allocation attempts.'
}

function Get-LauncherVmpState {
    try {
        $feature = Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -ErrorAction Stop
        return [string]$feature.State
    } catch {
        try {
            $feature = Get-CimInstance Win32_OptionalFeature -Filter "Name='VirtualMachinePlatform'" -ErrorAction Stop
            if ($feature) {
                return $(if ($feature.InstallState -eq 1) { 'Enabled' } else { 'Disabled' })
            }
        } catch {}
    }
    return 'Unknown'
}

function Get-LauncherWslFeatureState {
    try {
        $feature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -ErrorAction Stop
        return [string]$feature.State
    } catch {
        try {
            $feature = Get-CimInstance Win32_OptionalFeature -Filter "Name='Microsoft-Windows-Subsystem-Linux'" -ErrorAction Stop
            if ($feature) {
                return $(if ($feature.InstallState -eq 1) { 'Enabled' } else { 'Disabled' })
            }
        } catch {}
    }
    return 'Unknown'
}

function Get-LauncherExcludedTcpPortRanges {
    $ranges = @()
    try {
        $lines = @(& netsh.exe interface ipv4 show excludedportrange protocol=tcp 2>$null)
        if ($LASTEXITCODE -ne 0) { return @() }
        foreach ($line in $lines) {
            $match = [regex]::Match([string]$line, '^\s*(\d+)\s+(\d+)\s*(\*)?\s*$')
            if (-not $match.Success) { continue }
            $ranges += [PSCustomObject]@{
                start_port = [int]$match.Groups[1].Value
                end_port = [int]$match.Groups[2].Value
                administered = [bool]$match.Groups[3].Success
            }
        }
    } catch {}
    return @($ranges)
}

function Get-AuguraMinioConfiguredPorts {
    param([string]$ProjectRoot)
    $result = @{ ApiPort = 0; ConsolePort = 0 }
    $envPath = Join-Path $ProjectRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) { return $result }
    try {
        $text = [System.IO.File]::ReadAllText($envPath, [System.Text.Encoding]::UTF8)
        foreach ($entry in @(
            @{ Name = 'MINIO_API_HOST_PORT'; Property = 'ApiPort' },
            @{ Name = 'MINIO_CONSOLE_HOST_PORT'; Property = 'ConsolePort' }
        )) {
            $match = [regex]::Match($text, '(?m)^' + [regex]::Escape($entry.Name) + '=["'']?(\d+)["'']?\s*$')
            if ($match.Success) { $result[$entry.Property] = [int]$match.Groups[1].Value }
        }
    } catch {}
    return $result
}

function Resolve-LauncherProjectRoot {
    param([string]$CurrentRoot)

    if (Test-Path (Join-Path $CurrentRoot 'docker-compose.yml')) {
        return $CurrentRoot
    }
    if (-not (Initialize-AuguraDockerPath)) {
        return $CurrentRoot
    }
    try {
        $output = & docker ps -a --filter 'label=com.docker.compose.project=augura' --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>$null
        if ($LASTEXITCODE -eq 0) {
            $candidate = $output | Where-Object { $_.Trim() } | Select-Object -First 1
            if ($candidate -and (Test-Path (Join-Path $candidate.Trim() 'docker-compose.yml'))) {
                return $candidate.Trim()
            }
        }
    } catch {}
    return $CurrentRoot
}

function Test-LauncherHealthyDeployment {
    param([string]$ProjectRoot)

    if (-not (Test-Path (Join-Path $ProjectRoot 'docker-compose.yml'))) {
        return $false
    }
    if (-not (Initialize-AuguraDockerPath)) {
        return $false
    }
    try {
        Initialize-AuguraComposeEnvironment -ProjectRoot $ProjectRoot
        $running = @(Get-RunningServices -ProjectRoot $ProjectRoot)
        return ($running -contains 'api') -and ($running -contains 'web') -and (Test-AuguraEndpointsHealthy -ProjectRoot $ProjectRoot)
    } catch {
        return $false
    }
}

function Get-AuguraServiceEndpoint {
    param([string]$ProjectRoot, [string]$Service, [int]$ContainerPort, [string]$Path = '/')

    Push-Location $ProjectRoot
    try {
        $output = & docker compose port $Service $ContainerPort 2>$null
        if ($LASTEXITCODE -ne 0) { throw "Unable to determine the $Service endpoint." }
        $endpoint = ($output | Where-Object { $_.Trim() } | Select-Object -Last 1).Trim()
        $portMatch = [regex]::Match($endpoint, ':(\d+)$')
        if (-not $portMatch.Success) { throw "The $Service endpoint is invalid." }
        return "http://127.0.0.1:$($portMatch.Groups[1].Value)$Path"
    } finally {
        Pop-Location
    }
}

function Test-AuguraHttpEndpoint {
    param([string]$Uri)
    try {
        [void](Invoke-WebRequest -Uri $Uri -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop)
        return $true
    } catch {
        return $false
    }
}

function Test-AuguraEndpointsHealthy {
    param([string]$ProjectRoot)

    try {
        Initialize-AuguraComposeEnvironment -ProjectRoot $ProjectRoot
        $api = Get-AuguraServiceEndpoint -ProjectRoot $ProjectRoot -Service 'api' -ContainerPort 8000 -Path '/docs'
        $web = Get-AuguraServiceEndpoint -ProjectRoot $ProjectRoot -Service 'web' -ContainerPort 80 -Path '/'
        return (Test-AuguraHttpEndpoint -Uri $api) -and (Test-AuguraHttpEndpoint -Uri $web)
    } catch {
        return $false
    }
}

function Test-LauncherSetupRequired {
    param(
        [string]$StatePath,
        [string]$ReleaseVersionPath,
        [string]$EnvPath,
        [bool]$HealthyDeployment = $false
    )

    if ($HealthyDeployment) {
        return $false
    }
    if (Test-Path $StatePath) {
        $state = [System.IO.File]::ReadAllText($StatePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        return $state.current_step -ne 'ready'
    }
    return -not (Test-Path $ReleaseVersionPath)
}

function Get-LauncherState {
    param(
        [bool]$DockerAvailable,
        [bool]$ServicesRunning,
        [bool]$ApiReady,
        [bool]$NeedsAttention,
        [int]$ActiveJobs
    )
    if (-not $DockerAvailable) {
        return @{ Code = 'error'; Text = '异常'; Detail = '服务无法启动，请检查 Docker 或导出诊断。' }
    }
    if ($NeedsAttention) {
        return @{ Code = 'action'; Text = '需要处理'; Detail = '检测到网络、模型、资源或备份问题。' }
    }
    if ($ServicesRunning -and -not $ApiReady) {
        return @{ Code = 'starting'; Text = '启动中'; Detail = '正在启动服务，请稍候。' }
    }
    if (-not $ServicesRunning) {
        return @{ Code = 'error'; Text = '异常'; Detail = '服务未运行，可尝试启动或导出诊断。' }
    }
    $detail = 'Augura 已准备就绪。'
    if ($ActiveJobs -gt 0) {
        $detail = "Augura 已准备就绪；正在分析 $ActiveJobs 项任务。"
    }
    return @{ Code = 'ready'; Text = '正常'; Detail = $detail }
}

function Read-LauncherConfig {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        return @{}
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        return @{}
    }
    $config = @{}
    foreach ($name in @('project_root', 'backup_root')) {
        if ($raw.PSObject.Properties.Name -contains $name) {
            $config[$name] = [string]$raw.$name
        }
    }
    return $config
}

function Write-LauncherConfig {
    param([string]$Path, [string]$ProjectRoot, [string]$BackupRoot)
    $parent = Split-Path -Parent $Path
    [void](New-Item -ItemType Directory -Force -Path $parent)
    $config = @{ schema_version = 1; project_root = $ProjectRoot; backup_root = $BackupRoot }
    [System.IO.File]::WriteAllText($Path, ($config | ConvertTo-Json) + "`n", [System.Text.UTF8Encoding]::new($false))
}

function Get-BackupLocationWarning {
    param([string]$ProjectRoot, [string]$BackupRoot)
    $fullProject = [System.IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\')
    $fullBackup = [System.IO.Path]::GetFullPath($BackupRoot).TrimEnd('\')
    if ($fullBackup.StartsWith($fullProject + '\', [StringComparison]::OrdinalIgnoreCase)) {
        return '备份位置不应位于项目数据目录内；请选择独立位置。'
    }
    $projectDrive = [System.IO.Path]::GetPathRoot($fullProject)
    $backupDrive = [System.IO.Path]::GetPathRoot($fullBackup)
    if ($projectDrive -eq $backupDrive) {
        return '备份与数据位于同一硬盘；硬盘损坏时可能同时丢失。建议选择外接磁盘或独立位置。'
    }
    return ''
}

function Get-LatestBackupStatus {
    param([string]$BackupRoot)
    if (-not (Test-Path $BackupRoot)) {
        return @{ Exists = $false; Text = '尚未创建备份'; Warning = '' }
    }
    $summary = Get-ChildItem -Path $BackupRoot -Filter '*.7z.json' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $summary) {
        return @{ Exists = $false; Text = '尚未创建备份'; Warning = '' }
    }
    $data = [System.IO.File]::ReadAllText($summary.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $created = [DateTime]::Parse($data.created_at).ToLocalTime()
    $age = [DateTime]::Now - $created
    $warning = ''
    if ($age.TotalHours -gt 24) {
        $warning = '最近成功备份已超过 24 小时。'
    }
    return @{
        Exists = $true
        CreatedAt = $created
        Text = "最近备份：$($created.ToString('yyyy-MM-dd HH:mm'))"
        Location = $BackupRoot
        Warning = $warning
    }
}

function Get-AuguraWebAddress {
    param([string]$ProjectRoot)
    if (-not (Initialize-AuguraDockerPath)) {
        throw '未找到 Docker 命令行。请确认 Docker Desktop 已安装并启动，然后重新打开 Launcher。'
    }
    Initialize-AuguraComposeEnvironment -ProjectRoot $ProjectRoot
    $endpoint = Get-AuguraServiceEndpoint -ProjectRoot $ProjectRoot -Service 'web' -ContainerPort 80 -Path '/'
    return $endpoint -replace '/$', ''
}

function Protect-LauncherDiagnosticText {
    param([string]$Text)
    $safe = $Text -replace '(?i)(api[_-]?key|password|token|secret)(\s*[=:]\s*)\S+', '$1$2[redacted]'
    $safe = $safe -replace '(?i)sk-[a-z0-9_-]+', '[redacted]'
    $safe = $safe -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '[uuid]'
    $safe = $safe -replace '[A-Za-z]:\\[^\s\"'']+', '[path]'
    return $safe
}

function Export-LauncherDiagnostics {
    param(
        [string]$ProjectRoot,
        [string]$Destination,
        [string]$CurrentState,
        [string]$RecentError = ''
    )
    $stage = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-diagnostics-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Force -Path $stage)
    try {
        [void](Initialize-AuguraDockerPath)
        $services = @()
        $dockerVersion = 'unavailable'
        try {
            $dockerVersion = (& docker version --format '{{.ServerVersion}}' 2>$null | Out-String).Trim()
            Initialize-AuguraComposeEnvironment -ProjectRoot $ProjectRoot
            Push-Location $ProjectRoot
            try {
                $services = @(& docker compose ps --services --filter status=running 2>$null)
            } finally {
                Pop-Location
            }
        } catch {
            $services = @('Docker unavailable')
        }
        $vmpState = Get-LauncherVmpState
        $wslFeatureState = Get-LauncherWslFeatureState
        $excludedTcpPortRanges = Get-LauncherExcludedTcpPortRanges
        $minioPorts = Get-AuguraMinioConfiguredPorts -ProjectRoot $ProjectRoot
        $wslVersionExitCode = -1
        $wslStatusExitCode = -1
        $windowsBuild = 0
        $windowsSupportStatus = 'unknown'
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $buildText = $os.Version.Split('.')[-1]
            $null = [int]::TryParse($buildText, [ref]$windowsBuild)
            $compatibility = Get-WindowsCompatibility -Caption $os.Caption -Version $os.Version -ProductType $os.ProductType -OSArchitecture $os.OSArchitecture -ProcessorArchitecture $env:PROCESSOR_ARCHITECTURE
            $windowsSupportStatus = [string]$compatibility.SupportStatus
        } catch {}
        $previousErrorActionPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & wsl.exe --version 2>$null | Out-Null
            $wslVersionExitCode = $LASTEXITCODE
            & wsl.exe --status 2>$null | Out-Null
            $wslStatusExitCode = $LASTEXITCODE
        } catch {
            $wslVersionExitCode = -1
            $wslStatusExitCode = -1
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
        }
        $setupStep = 'unknown'
        $setupErrorCode = ''
        $failureCategory = 'unknown'
        $wslUpdateExitCode = -1
        $wslMsiExitCode = -1
        $wslDismExitCode = -1
        $wslVersion = ''
        $wslMsiLogPresent = $false
        $wslMsiSignatureValid = $false
        $repairAttempts = 0
        $diagnosticEvidence = [string]$RecentError
        $setupStatePath = Join-Path $HOME 'AuguraLauncher/setup-state.json'
        if (Test-Path $setupStatePath) {
            try {
                $setupState = [System.IO.File]::ReadAllText($setupStatePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                $setupStep = [string]$setupState.current_step
                $setupErrorCode = [string]$setupState.last_error_code
                if ($setupState.PSObject.Properties.Name -contains 'windows_build' -and $setupState.windows_build) { $windowsBuild = [int]$setupState.windows_build }
                if ($setupState.PSObject.Properties.Name -contains 'windows_support_status' -and $setupState.windows_support_status) { $windowsSupportStatus = [string]$setupState.windows_support_status }
                if ($setupState.PSObject.Properties.Name -contains 'repair_attempts') { $repairAttempts = [int]$setupState.repair_attempts }
                if ($setupState.PSObject.Properties.Name -contains 'wsl_diagnostics' -and $setupState.wsl_diagnostics) {
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'update_exit_code') { $wslUpdateExitCode = [int]$setupState.wsl_diagnostics.update_exit_code }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'msi_exit_code') { $wslMsiExitCode = [int]$setupState.wsl_diagnostics.msi_exit_code }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'dism_exit_code') { $wslDismExitCode = [int]$setupState.wsl_diagnostics.dism_exit_code }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'postcheck_version' -and $setupState.wsl_diagnostics.postcheck_version) { $wslVersion = [string]$setupState.wsl_diagnostics.postcheck_version }
                    elseif ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'precheck_version' -and $setupState.wsl_diagnostics.precheck_version) { $wslVersion = [string]$setupState.wsl_diagnostics.precheck_version }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'msi_log' -and $setupState.wsl_diagnostics.msi_log) { $wslMsiLogPresent = Test-Path -LiteralPath ([string]$setupState.wsl_diagnostics.msi_log) -PathType Leaf }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'msi_signature_valid') { $wslMsiSignatureValid = [bool]$setupState.wsl_diagnostics.msi_signature_valid }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'wsl_feature_state') { $wslFeatureState = [string]$setupState.wsl_diagnostics.wsl_feature_state }
                    if ($setupState.wsl_diagnostics.PSObject.Properties.Name -contains 'vmp_state') { $vmpState = [string]$setupState.wsl_diagnostics.vmp_state }
                }
                if ($setupState.PSObject.Properties.Name -contains 'last_error_detail') { $diagnosticEvidence += "`n" + [string]$setupState.last_error_detail }
                $logRoot = [System.IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Augura\logs')).TrimEnd('\') + '\'
                $logPaths = @()
                foreach ($propertyName in @('log_stderr', 'log_stdout')) {
                    if ($setupState.PSObject.Properties.Name -contains $propertyName) { $logPaths += [string]$setupState.$propertyName }
                }
                foreach ($logPath in $logPaths) {
                    if (-not $logPath) { continue }
                    try {
                        $fullLogPath = [System.IO.Path]::GetFullPath($logPath)
                        if ($fullLogPath.StartsWith($logRoot, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fullLogPath -PathType Leaf)) {
                            $diagnosticEvidence += "`n" + ((Get-Content -LiteralPath $fullLogPath -Tail 300 -ErrorAction Stop) -join "`n")
                        }
                    } catch {}
                }
                if ($diagnosticEvidence -match '(?i)ports are not available|bind:.*(forbidden|access|address already in use)|WSAEACCES|10013') {
                    $failureCategory = 'HOST_PORT_BIND_FAILED'
                } elseif ($setupErrorCode -eq 'WSL_OPTIONAL_FEATURE_ENABLE_FAILED') {
                    $failureCategory = 'WSL_FEATURE_ENABLE_FAILED'
                } elseif ($setupErrorCode -eq 'WSL_PACKAGE_INSTALL_FAILED' -or $wslMsiExitCode -notin @(-1, 0, 3, 2359302, 3010, 1641)) {
                    $failureCategory = 'WSL_PACKAGE_INSTALL_FAILED'
                } elseif ($setupErrorCode -in @('WSL_ACTION_REQUIRED', 'WSL_RUNTIME_UNAVAILABLE') -or ($setupErrorCode -match '^WSL_' -and $wslVersionExitCode -ne 0)) {
                    $failureCategory = 'WSL_RUNTIME_UNAVAILABLE'
                } elseif ($diagnosticEvidence -match '(?i)pull access denied|manifest unknown|failed to resolve reference|connection reset|i/o timeout') {
                    $failureCategory = 'IMAGE_DOWNLOAD_FAILED'
                } elseif ($diagnosticEvidence -match '(?i)Cannot connect to the Docker daemon|docker engine.*not running|Docker unavailable') {
                    $failureCategory = 'DOCKER_ENGINE_UNAVAILABLE'
                } elseif ($setupErrorCode -eq 'S3_INITIALIZATION_FAILED') {
                    $failureCategory = 'OBJECT_STORAGE_START_FAILED'
                } elseif ($setupErrorCode) {
                    $failureCategory = 'SETUP_STEP_FAILED'
                }
            } catch {}
        }
        $report = @{
            schema_version = 3
            created_at = [DateTime]::UtcNow.ToString('o')
            current_state = $CurrentState
            docker_version = $dockerVersion
            compose_status = $services
            vmp_state = $vmpState
            wsl_feature_state = $wslFeatureState
            wsl_version_exit_code = $wslVersionExitCode
            wsl_status_exit_code = $wslStatusExitCode
            wsl_update_exit_code = $wslUpdateExitCode
            wsl_msi_exit_code = $wslMsiExitCode
            wsl_dism_exit_code = $wslDismExitCode
            wsl_version = $wslVersion
            wsl_msi_log_present = $wslMsiLogPresent
            wsl_msi_signature_valid = $wslMsiSignatureValid
            windows_build = $windowsBuild
            windows_support_status = $windowsSupportStatus
            setup_repair_attempts = $repairAttempts
            minio_api_host_port = $minioPorts.ApiPort
            minio_console_host_port = $minioPorts.ConsolePort
            excluded_tcp_port_ranges = @($excludedTcpPortRanges)
            setup_step = $setupStep
            setup_error_code = $setupErrorCode
            failure_category = $failureCategory
            note = 'Whitelisted operational fields and a non-sensitive failure category only; error text and raw logs are intentionally excluded.'
        }
        [System.IO.File]::WriteAllText(
            (Join-Path $stage 'diagnostics.json'),
            ($report | ConvertTo-Json -Depth 6) + "`n",
            [System.Text.UTF8Encoding]::new($false)
        )
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $Destination -Force
        return $Destination
    } finally {
        Remove-Item -Recurse -Force -Path $stage -ErrorAction SilentlyContinue
    }
}

Export-ModuleMember -Function @(
    'Get-LauncherState', 'Read-LauncherConfig', 'Write-LauncherConfig',
    'Get-BackupLocationWarning', 'Get-LatestBackupStatus', 'Get-AuguraWebAddress',
    'Export-LauncherDiagnostics', 'Initialize-AuguraDockerPath', 'Test-LauncherSetupRequired',
    'Resolve-LauncherProjectRoot', 'Test-LauncherHealthyDeployment',
    'Initialize-AuguraComposeEnvironment', 'Test-AuguraEndpointsHealthy',
    'Start-AuguraComposeServices', 'Protect-LauncherDiagnosticText'
)
