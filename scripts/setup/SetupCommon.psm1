Set-StrictMode -Version Latest

function Get-WindowsUpdateBuildRevision {
    [CmdletBinding()]
    param(
        [string]$RegistryPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    )

    try {
        $props = Get-ItemProperty -Path $RegistryPath -Name 'UBR' -ErrorAction Stop
        $ubr = 0
        if ($null -ne $props.UBR -and [int]::TryParse([string]$props.UBR, [ref]$ubr)) {
            return $ubr
        }
    } catch {}
    return -1
}

function Get-WslVersionFromOutput {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$Text = ''
    )

    if (-not $Text) { return '' }
    # Strip UTF-16LE null bytes and UTF-8/UTF-16 BOM markers that PowerShell 5.1
    # can capture when wsl.exe writes UTF-16LE to stdout.
    $clean = $Text.Replace("`0", '').TrimStart([char]0xFEFF)
    foreach ($rawLine in ($clean -split "`r?`n")) {
        $line = $rawLine.Trim()
        if (-not $line) { continue }
        # Skip WSLg / Kernel / Windows lines explicitly.
        if ($line -match '(?i)\bWSLg\b|\bKernel\b|\bWindows\b') { continue }
        # Match localized labels such as:
        #   WSL version: 2.6.2.0
        #   WSL 版本: 2.4.13.0 / WSL 版本： 2.6.2.0
        #   Version WSL : 2.4.8.0 / Версия WSL: 2.4.8.0 / WSL-Version: 2.5.1.0
        $match = [regex]::Match($line, '(?i)\bWSL\b[^\r\n:：]{0,24}[:：]\s*(\d+\.\d+(?:\.\d+){0,2})')
        if ($match.Success) { return $match.Groups[1].Value }
        $match = [regex]::Match($line, '(?i)^[^\r\n:：]{0,24}\bWSL\b\s*[:：]\s*(\d+\.\d+(?:\.\d+){0,2})')
        if ($match.Success) { return $match.Groups[1].Value }
        $match = [regex]::Match($line, '(?i)^\s*WSL\s+(\d+\.\d+(?:\.\d+){0,2})\s*$')
        if ($match.Success) { return $match.Groups[1].Value }
    }
    return ''
}

function Get-WslMsiDownloadConfig {
    [CmdletBinding()]
    param(
        [int]$WindowsBuild = 0
    )

    # WSL 2.7.x has a known startup regression on Windows 10 (microsoft/WSL#40696).
    # Pin Windows 10 (build < 22000) to Microsoft-signed stable WSL 2.6.2 (< 2.6.3, >= 2.1.5).
    if ($WindowsBuild -gt 0 -and $WindowsBuild -lt 22000) {
        return [PSCustomObject]@{
            PreferWebUpdate = $false
            AllowLatestApi = $false
            PinnedVersion = '2.6.2'
            FallbackUrl = 'https://github.com/microsoft/WSL/releases/download/2.6.2/wsl.2.6.2.0.x64.msi'
            Reason = 'win10-stable-pin'
        }
    }

    return [PSCustomObject]@{
        PreferWebUpdate = $true
        AllowLatestApi = $true
        PinnedVersion = '2.6.2'
        FallbackUrl = 'https://github.com/microsoft/WSL/releases/download/2.6.2/wsl.2.6.2.0.x64.msi'
        Reason = 'win11-latest-with-stable-fallback'
    }
}

function Get-WindowsCompatibility {
    [CmdletBinding()]
    param(
        [string]$Caption = '',
        [string]$Version = '',
        [int]$ProductType = 1,
        [string]$OSArchitecture = '64-bit',
        [string]$ProcessorArchitecture = 'AMD64',
        [int]$Ubr = -1
    )

    $build = 0
    $versionPart = if ($Version) { $Version.Split('.')[-1] } else { '' }
    $parsed = [int]::TryParse($versionPart, [ref]$build)
    $allowed = $true
    $code = ''
    $message = ''
    $warnings = @()
    $supportStatus = 'supported'

    if (-not $parsed) {
        $allowed = $false
        $code = 'OS_UNSUPPORTED'
        $message = '无法识别 Windows 版本。请先安装系统更新，再重新运行 Augura。'
    } elseif ($ProductType -ne 1) {
        $allowed = $false
        $code = 'OS_UNSUPPORTED'
        $message = '当前 Beta 不支持 Windows Server，请使用 Windows 10 22H2（Build 19045+）或 Windows 11 64 位工作站系统。'
    } elseif ($OSArchitecture -notmatch '64' -or $ProcessorArchitecture -ne 'AMD64') {
        $allowed = $false
        $code = 'OS_UNSUPPORTED'
        $message = '当前 Beta 仅支持 Intel/AMD x64，不支持 32 位 Windows 或 ARM64。'
    } elseif ($build -ge 22631) {
        $allowed = $true
        $supportStatus = 'supported'
    } elseif ($build -ge 22000) {
        $allowed = $true
        $supportStatus = 'compatibility_only'
        $warnings += "检测到 $Caption（build $build）。建议通过 Windows 更新升级到 Windows 11 23H2（22631）或更高版本以获得最佳兼容性。"
    } elseif ($build -ge 19045) {
        if ($Ubr -ge 0 -and $Ubr -lt 2311) {
            $allowed = $false
            $code = 'OS_UPDATE_REQUIRED'
            $message = "检测到 $Caption（19045.$Ubr），缺少 WSL 2 打包版所需的系统累积更新（KB5020030，需 19045.2311 及以上）。请先打开 Windows 更新安装最新补丁后再运行 Augura。"
            $supportStatus = 'update_required'
        } else {
            $allowed = $true
            $supportStatus = 'supported_win10'
        }
    } else {
        $allowed = $false
        $code = 'OS_UNSUPPORTED'
        $message = "检测到 $Caption（build $build）。Augura 需要 Windows 10 22H2（Build 19045 及以上）或 Windows 11 64 位系统。"
    }

    return [PSCustomObject]@{
        Allowed = $allowed
        Code = $code
        Message = $message
        Warnings = @($warnings)
        SupportStatus = $supportStatus
        Caption = $Caption
        Build = $build
        Ubr = $Ubr
        ProductType = $ProductType
        OSArchitecture = $OSArchitecture
        ProcessorArchitecture = $ProcessorArchitecture
    }
}

function Get-DockerInstallation {
    [CmdletBinding()]
    param(
        [string[]]$CliCandidates = @(),
        [string[]]$DesktopCandidates = @(),
        [string]$PerUserRoot = ''
    )

    if (-not $PerUserRoot) {
        $PerUserRoot = Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop'
    }
    if ($CliCandidates.Count -eq 0) {
        $CliCandidates = @(
            (Get-Command docker.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source),
            'C:\Program Files\Docker\Docker\resources\bin\docker.exe',
            (Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\resources\bin\docker.exe')
        ) | Where-Object { $_ }
    }
    if ($DesktopCandidates.Count -eq 0) {
        $DesktopCandidates = @(
            'C:\Program Files\Docker\Docker\Docker Desktop.exe',
            (Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\Docker Desktop.exe')
        )
    }

    $cli = $CliCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    $desktop = $DesktopCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    $mode = 'not-found'
    if ($cli -and $cli.StartsWith($PerUserRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $mode = 'per-user'
    } elseif ($cli) {
        $mode = 'all-users'
    }

    return [PSCustomObject]@{
        CliPath = $cli
        DesktopPath = $desktop
        InstallMode = $mode
        CliCandidates = $CliCandidates
        DesktopCandidates = $DesktopCandidates
    }
}

function Get-DockerHostRequirements {
    [CmdletBinding()]
    param()

    $blockers = @()
    $warnings = @()
    $hypervisorPresent = $false
    try {
        $computer = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if ([long]$computer.TotalPhysicalMemory -lt 8GB) {
            $blockers += '系统内存不足 8 GB（Docker Desktop 最低要求 8 GB 内存）。'
        }
        $hypervisorProperty = $computer.PSObject.Properties['HypervisorPresent']
        $hypervisorPresent = $hypervisorProperty -and $hypervisorProperty.Value -eq $true
    } catch {
        $warnings += '未能读取系统内存容量。'
    }

    # Hypervisor 已运行时，Windows 可能把处理器的 SLAT/固件虚拟化属性报告为 False。
    # 此时不再用这两个属性误杀；未运行或无法确认时才保留原始硬件检查。
    if (-not $hypervisorPresent) {
        try {
            $processors = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
            if (-not $processors) {
                $warnings += '未能读取处理器虚拟化能力。'
            } else {
                foreach ($processor in $processors) {
                    $slat = $processor.PSObject.Properties['SecondLevelAddressTranslationExtensions']
                    if ($slat -and $slat.Value -eq $false) {
                        $blockers += '当前处理器未报告支持 SLAT（二级地址转换），无法运行 WSL 2 / Docker Desktop。'
                        break
                    }
                    if (-not $slat) { $warnings += '未能确认处理器 SLAT 支持状态。' }

                    $firmwareVirtualization = $processor.PSObject.Properties['VirtualizationFirmwareEnabled']
                    if ($firmwareVirtualization -and $firmwareVirtualization.Value -eq $false) {
                        $blockers += 'BIOS/UEFI 中的硬件虚拟化（Intel VT-x / AMD-V）未开启，请重启进入 BIOS 开启后再试。'
                        break
                    }
                    if (-not $firmwareVirtualization) { $warnings += '未能确认 BIOS/UEFI 硬件虚拟化状态。' }
                }
            }
        } catch {
            $warnings += '未能读取处理器虚拟化能力。'
        }
    }

    try {
        $serverService = Get-CimInstance Win32_Service -Filter "Name='LanmanServer'" -ErrorAction Stop
        if (-not $serverService -or $serverService.StartMode -ne 'Auto' -or $serverService.State -ne 'Running') {
            $blockers += 'Windows 的 Server（LanmanServer）服务未设为自动启动或未运行。请以管理员身份运行：sc config LanmanServer start= auto && net start LanmanServer，然后重试。'
        }
    } catch {
        $warnings += 'Could not confirm the Windows Server (LanmanServer) service state.'
    }

    return [PSCustomObject]@{
        Ready = ($blockers.Count -eq 0)
        Blockers = @($blockers | Select-Object -Unique)
        Warnings = @($warnings | Select-Object -Unique)
        HypervisorPresent = [bool]$hypervisorPresent
    }
}

function New-SetupState {
    [CmdletBinding()]
    param([string]$ProductVersion)

    $now = [DateTime]::UtcNow.ToString('o')
    return [PSCustomObject]@{
        schema_version = 1
        product_version = $ProductVersion
        release_notice = ''
        current_step = 'not_started'
        completed_steps = @()
        attempts = 0
        repair_attempts = 0
        repair_method = ''
        pending_resume = $false
        last_error_code = ''
        last_error_detail = ''
        created_at = $now
        updated_at = $now
    }
}

function Write-SetupState {
    [CmdletBinding()]
    param(
        [string]$Path,
        [object]$State
    )

    if ($State.schema_version -ne 1) {
        throw 'Unsupported setup state schema.'
    }
    $parent = Split-Path -Parent $Path
    [void](New-Item -ItemType Directory -Force -Path $parent)
    $State.updated_at = [DateTime]::UtcNow.ToString('o')
    $temp = Join-Path $parent ('setup-state-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $backup = Join-Path $parent ('setup-state-' + [guid]::NewGuid().ToString('N') + '.bak')
    try {
        [System.IO.File]::WriteAllText($temp, ($State | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
        if (Test-Path $Path) {
            [System.IO.File]::Replace($temp, $Path, $backup)
        } else {
            [System.IO.File]::Move($temp, $Path)
        }
    } finally {
        if (Test-Path $temp) { Remove-Item -Force $temp -ErrorAction SilentlyContinue }
        if (Test-Path $backup) { Remove-Item -Force $backup -ErrorAction SilentlyContinue }
    }
}

function Read-SetupState {
    [CmdletBinding()]
    param([string]$Path)

    if (-not (Test-Path $Path)) { return $null }
    try {
        $state = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        throw "Setup state is invalid and was not reset automatically: $Path"
    }
    if ($state.schema_version -ne 1) {
        throw "Unsupported setup state schema: $Path"
    }
    return $state
}

function Register-SetupResume {
    [CmdletBinding()]
    param(
        [string]$LauncherPath,
        [string]$RegistryPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        [string]$ValueName = 'AuguraSetupResume'
    )

    if (-not (Test-Path $LauncherPath)) { throw "Launcher was not found: $LauncherPath" }
    $powershell = Join-Path $PSHOME 'powershell.exe'
    $command = '"{0}" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}" -Resume' -f $powershell, $LauncherPath
    [void](New-Item -Path $RegistryPath -Force)
    Set-ItemProperty -Path $RegistryPath -Name $ValueName -Value $command -Type String
    return $command
}

function Unregister-SetupResume {
    [CmdletBinding()]
    param(
        [string]$RegistryPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
        [string]$ValueName = 'AuguraSetupResume'
    )

    if (Get-ItemProperty -Path $RegistryPath -Name $ValueName -ErrorAction SilentlyContinue) {
        Remove-ItemProperty -Path $RegistryPath -Name $ValueName -Force
    }
}

function Get-SetupUserMessage {
    [CmdletBinding()]
    param(
        [string]$Code,
        [string]$Details = ''
    )

    $messages = @{
        OS_UNSUPPORTED = '当前 Windows 版本不受支持。请使用 Windows 10 22H2（Build 19045 及以上）或 Windows 11 64 位系统。'
        OS_UPDATE_REQUIRED = '当前 Windows 10 22H2 缺少必需的累积更新（需 19045.2311 及以上，含 KB5020030）。请先打开 Windows 更新安装最新补丁后重试。'
        SYSTEM_REQUIREMENTS_UNMET = '当前电脑未满足 Docker Desktop 的硬件或系统服务要求。请按提示处理后重试。'
        VIRTUALIZATION_REQUIRED = '需要开启硬件虚拟化。请按指引进入 BIOS/UEFI 设置后重试。'
        DISK_SPACE_REQUIRED = '可用磁盘空间不足。请释放空间后从当前步骤重试。'
        NETWORK_RETRYABLE = '下载暂时失败。请检查网络后从当前步骤重试。'
        RELEASE_CATALOG_UNAVAILABLE = '无法读取 Augura 发布目录。请检查网络连接后重试。'
        RELEASE_ASSETS_UNAVAILABLE = '当前没有可安装的完整 Augura 稳定版。请稍后重试，或联系发布维护者补齐发布附件。'
        RELEASE_MANIFEST_DOWNLOAD_FAILED = '无法下载当前 Augura 版本的发布清单。该版本的 Release 资源可能缺失，或网络暂时无法访问；请稍后重试，若持续发生请联系发布方修复该版本资源。'
        MCLI_RELEASE_INVALID = '对象存储初始化工具发布包缺少 Windows x64 文件或可信 SHA256。为保护本机，安装已停止。'
        S3_INITIALIZATION_FAILED = '本地对象存储未能启动或完成初始化。请重试；若持续失败，请导出诊断。'
        LOCAL_PORT_UNAVAILABLE = 'Windows 或其他程序拒绝绑定本地对象存储端口。安装器已尝试自动换端口；请从 Launcher 重试，若仍失败请导出诊断。'
        WEB_HEALTH_CHECK_FAILED = 'Augura API 已启动，但 Web 操作页面未就绪。请稍后从 Launcher 重试或导出诊断。'
        DOCKER_ACTION_REQUIRED = 'Docker 需要处理。请按页面指引完成安装、许可或启动。'
        DOCKER_SIGNATURE_INVALID = 'Docker 安装包签名验证失败，已阻止安装。请从官方来源重试并导出诊断。'
        DOCKER_INSTALL_REBOOT_REQUIRED = 'Docker 已安装，需要重启后继续。请选择重启时机。'
        DOCKER_INSTALL_TIMEOUT = 'Docker 安装超过预期时间，已停止等待。请重试或导出安装日志。'
        DOCKER_DOWNLOAD_FAILED = 'Docker 安装包下载失败。请检查网络后重试，已下载内容会保留并续传。'
        ELEVATION_CANCELLED = '需要 Windows 系统授权才能继续。请在授权提示中选择允许。'
        DOCKER_LICENSE_REQUIRED = '请先阅读并明确同意 Docker Desktop 的许可条款，再继续安装。'
        WSL_REBOOT_REQUIRED = '系统组件已配置，需要重启后继续。请选择重启时机。'
        WSL_ACTION_REQUIRED = 'WSL 组件未能完成安装或更新。安装器已停止自动重试；请导出诊断，其中包含 Windows 功能状态、WSL 版本检测和安装退出码。'
        WSL_OPTIONAL_FEATURE_ENABLE_FAILED = 'Windows 的 WSL/虚拟机平台功能未能启用。请重启后从 Launcher 重试，或导出诊断查看 DISM 退出码。'
        WSL_PACKAGE_INSTALL_FAILED = 'WSL 更新包未能安装。请检查 Windows 更新和网络后重试，或导出诊断查看安装日志位置及退出码。'
        WSL_RUNTIME_UNAVAILABLE = '当前 Windows 中的 WSL 命令不可用或版本过旧。安装器已保存运行环境状态，请从 Launcher 重试或导出诊断。'
        PORT_CONFLICT = '本地端口被占用。请查看冲突说明并处理后重试。'
        HEALTH_CHECK_FAILED = '服务尚未达到可用状态。请重试或导出诊断。'
        USER_CANCELLED = '安装已取消。你可以稍后从 Launcher 继续。'
        SETUP_STATE_INVALID = '安装状态无法读取。为保护现有数据，未自动重置安装。'
        LOCAL_FILES_UNTRACKED = '安装目录下存在未记录哈希的已有配置/部署文件，为避免覆盖你的本地修改已暂停。请先备份或更换安装目录后重试。'
        DOCKER_MIRROR_CONFIRM_REQUIRED = '镜像拉取多次失败，可能需要写入国内 Docker 镜像加速源并重启 Docker Desktop 后重试。'
        UPGRADE_BACKUP_REQUIRED = '检测到跨版本升级。为保护现有创意库与裁决资产，升级前需要先创建一次本地加密备份。'
        SEVENZIP_REQUIRED = '升级前自动加密备份需要 7-Zip（https://www.7-zip.org/）。请先安装 7-Zip 后重试。'
    }
    $text = if ($messages.ContainsKey($Code)) { $messages[$Code] } else { '安装暂时无法继续，请重试或导出诊断。' }
    if ($Details) { return "$text`n$Details" }
    return $text
}

function Format-SetupByteSize {
    [CmdletBinding()]
    param([long]$Bytes)

    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Test-SetupSuccessExitCode {
    param([int]$Code)
    return $Code -in @(0, 3010, 1641, 2359302, 3)
}

function Test-SetupRebootExitCode {
    param([int]$Code)
    return $Code -in @(3010, 1641)
}

function Write-SetupError {
    param(
        [string]$Path,
        [string]$Code,
        [string]$Message,
        [string]$Step = 'failed_recoverable'
    )

    if (-not $Path) { return }
    $state = Read-SetupState -Path $Path
    if (-not $state) { $state = New-SetupState -ProductVersion '' }
    $state.current_step = $Step
    $state.pending_resume = $false
    $state.last_error_code = $Code
    $state | Add-Member -NotePropertyName 'last_error_detail' -NotePropertyValue $Message -Force
    Write-SetupState -Path $Path -State $state
}

Export-ModuleMember -Function @(
    'Get-WindowsUpdateBuildRevision', 'Get-WslVersionFromOutput', 'Get-WslMsiDownloadConfig',
    'Get-WindowsCompatibility', 'Get-DockerInstallation', 'Get-DockerHostRequirements', 'New-SetupState',
    'Write-SetupState', 'Read-SetupState', 'Register-SetupResume',
    'Unregister-SetupResume', 'Get-SetupUserMessage', 'Format-SetupByteSize',
    'Test-SetupSuccessExitCode', 'Test-SetupRebootExitCode', 'Write-SetupError'
)
