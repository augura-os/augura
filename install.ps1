# Augura 一键安装（Windows）——install.bat 的全部逻辑在这里。
#
# 用法：双击仓库根目录的 install.bat，或在 PowerShell 中执行本脚本。
# 幂等，可重复运行（重复运行 = 更新镜像并重启）。
#
# 流程：检测/修复 WSL2 与 Virtual Machine Platform → 检测/安装 Docker Desktop → 启动引擎
#       → 下载 docker-compose.yml + .env.example → 生成 .env（随机密码）
#       → 拉取预构建镜像（失败自动重试/可配加速器）→ 健康检查 → 打开浏览器。

$ErrorActionPreference = 'Stop'

$RepoRaw   = if ($env:AUGURA_REPO_RAW)   { $env:AUGURA_REPO_RAW }   else { 'https://raw.githubusercontent.com/augura-os/augura/main' }
$ComposeUrl = if ($env:AUGURA_COMPOSE_URL) { $env:AUGURA_COMPOSE_URL } else { "$RepoRaw/docker-compose.yml" }
$EnvUrl     = if ($env:AUGURA_ENV_URL)     { $env:AUGURA_ENV_URL }     else { "$RepoRaw/.env.example" }
$HomeDir    = if ($env:AUGURA_HOME)      { $env:AUGURA_HOME }      else { Join-Path $env:USERPROFILE 'augura' }
$ImageMirror = if ($env:AUGURA_IMAGE_MIRROR) { $env:AUGURA_IMAGE_MIRROR } else { 'ghcr.nju.edu.cn' }
$GhcrImages = @('augura-os/augura-api:latest', 'augura-os/augura-web:latest')
$ReleaseVersion = $env:AUGURA_RELEASE_VERSION
$ReleaseBaseUrl = if ($env:AUGURA_RELEASE_BASE_URL) { $env:AUGURA_RELEASE_BASE_URL } else { 'https://github.com/augura-os/augura/releases' }
$ManifestUrl = $env:AUGURA_RELEASE_MANIFEST_URL
$ApiHealthUrl = if ($env:AUGURA_API_HEALTH_URL) { $env:AUGURA_API_HEALTH_URL } else { 'http://127.0.0.1:8000/docs' }
$WebHealthUrl = if ($env:AUGURA_WEB_HEALTH_URL) { $env:AUGURA_WEB_HEALTH_URL } else { 'http://127.0.0.1:3000/' }
$ReleaseNotice = ''
$SiloImage = 'docker.io/pgsty/silo@sha256:c20d112390b9a9ce8c11b8af95ad35bcaa62f4759663c09c936cd8d2b511f329'
$script:MinioApiHostPort = 0
$script:MinioConsoleHostPort = 0
$script:MinioHostPortBindFailed = $false

Import-Module (Join-Path $PSScriptRoot 'scripts/setup/SetupCommon.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'scripts/setup/Dependencies.psm1') -Force

$DockerBin = 'C:\Program Files\Docker\Docker\resources\bin'
$DockerPerUserBin = Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\resources\bin'
$DockerDesktopCandidates = @(
    'C:\Program Files\Docker\Docker\Docker Desktop.exe',
    (Join-Path $env:LOCALAPPDATA 'Programs\DockerDesktop\Docker Desktop.exe')
)

function Info($msg) { Write-Host "[*] $msg" }
function Ok($msg)   { Write-Host "[OK] $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "[!] $msg" -ForegroundColor Yellow }
function Test-IsInteractive {
    return ($env:AUGURA_NONINTERACTIVE -ne '1' -and $env:AUGURA_SETUP_MODE -ne '1')
}
function Fatal([string]$Message, [string]$Code = '') {
    if ($env:AUGURA_SETUP_STATE_PATH) {
        if (-not $Code) {
            $state = Read-SetupState -Path $env:AUGURA_SETUP_STATE_PATH
            $Code = if ($state.last_error_code) { $state.last_error_code } else { 'SETUP_FAILED' }
        }
        Write-SetupError -Path $env:AUGURA_SETUP_STATE_PATH -Code $Code -Message $Message
    }
    Write-Host "[x] $Message" -ForegroundColor Red
    if (Test-IsInteractive) {
        Read-Host '按回车退出'
    }
    exit 1
}

function Refresh-DockerPath {
    foreach ($path in @($DockerBin, $DockerPerUserBin)) {
        if ((Test-Path $path) -and ($env:Path -notlike "*$path*")) {
            $env:Path = "$env:Path;$path"
        }
    }
}

function Start-DockerDesktop {
    $installation = Get-DockerInstallation -DesktopCandidates $DockerDesktopCandidates
    if ($installation.DesktopPath) {
        Start-Process $installation.DesktopPath
        return $true
    }
    return $false
}

function Write-InstallSetupState {
    param([string]$Step, [bool]$PendingResume = $false, [string]$ErrorCode = '')
    if (-not $env:AUGURA_SETUP_STATE_PATH) { return }
    $state = Read-SetupState -Path $env:AUGURA_SETUP_STATE_PATH
    if (-not $state) { $state = New-SetupState -ProductVersion $ReleaseVersion }
    if ($state.current_step -and $state.current_step -ne $Step -and $state.current_step -notin @($state.completed_steps)) {
        $state.completed_steps = @($state.completed_steps) + @($state.current_step)
    }
    $state.current_step = $Step
    $state.pending_resume = $PendingResume
    $state.last_error_code = $ErrorCode
    if ($ReleaseVersion) { $state.product_version = $ReleaseVersion }
    if ($ReleaseNotice) {
        $state | Add-Member -NotePropertyName 'release_notice' -NotePropertyValue $ReleaseNotice -Force
    }
    $state | Add-Member -NotePropertyName 'last_error_detail' -NotePropertyValue '' -Force
    Write-SetupState -Path $env:AUGURA_SETUP_STATE_PATH -State $state
}

function Exit-InstallForReboot {
    param([string]$Code = 'WSL_REBOOT_REQUIRED')
    Write-InstallSetupState -Step 'reboot_required' -PendingResume $true -ErrorCode $Code
    if ($env:AUGURA_SETUP_MODE -eq '1') {
        if (-not $env:AUGURA_SETUP_LAUNCHER) {
            Fatal '已配置重启续装，但 Launcher 路径缺失。请从 Launcher 继续安装。'
        }
        $resumeParameters = @{ LauncherPath = $env:AUGURA_SETUP_LAUNCHER }
        if ($env:AUGURA_SETUP_RESUME_REGISTRY_PATH) {
            $resumeParameters.RegistryPath = $env:AUGURA_SETUP_RESUME_REGISTRY_PATH
        }
        [void](Register-SetupResume @resumeParameters)
    } elseif (Test-IsInteractive) {
        Write-Host ''
        Write-Host '============================================================' -ForegroundColor Cyan
        Write-Host '  WSL2 组件已装好，但需要【重启电脑】才能生效。' -ForegroundColor Cyan
        Write-Host '  重启后再次双击 install.bat 即可继续（已完成的步骤会自动跳过）。' -ForegroundColor Cyan
        Write-Host '============================================================' -ForegroundColor Cyan
        Read-Host '按回车退出（请重启电脑）'
    } else {
        Write-Host '[!] WSL2 组件已装好，但需要重启电脑才能生效。' -ForegroundColor Yellow
    }
    exit 10
}

# PS 5.1 在 $ErrorActionPreference='Stop' 下会把外部命令的 stderr 当成异常
# （NativeCommandError），外部命令统一走这个包装器，返回真实退出码。
function Invoke-Native([scriptblock]$Cmd) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $script:LastNativeOutput = & $Cmd
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return $code
}

function Test-DockerEngine {
    Refresh-DockerPath
    $null = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $?) { return $false }
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $code = Invoke-Native { docker info --format '{{.ServerVersion}}' 2>$null | Out-Null }
        if ($code -eq 0) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Get-VmpFeatureState {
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

function Get-WslFeatureState {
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

function Save-WslDiagnostics {
    param([hashtable]$Values)
    if (-not $env:AUGURA_SETUP_STATE_PATH) { return }
    $state = Read-SetupState -Path $env:AUGURA_SETUP_STATE_PATH
    if (-not $state) { return }
    $diagnostics = if ($state.PSObject.Properties.Name -contains 'wsl_diagnostics' -and $state.wsl_diagnostics) {
        $state.wsl_diagnostics
    } else {
        [PSCustomObject]@{}
    }
    foreach ($entry in $Values.GetEnumerator()) {
        $diagnostics | Add-Member -NotePropertyName ([string]$entry.Key) -NotePropertyValue $entry.Value -Force
    }
    $diagnostics | Add-Member -NotePropertyName 'updated_at' -NotePropertyValue ([DateTime]::UtcNow.ToString('o')) -Force
    $state | Add-Member -NotePropertyName 'wsl_diagnostics' -NotePropertyValue $diagnostics -Force
    Write-SetupState -Path $env:AUGURA_SETUP_STATE_PATH -State $state
}

function Resolve-WslExecutable {
    $packagedWsl = Join-Path $env:ProgramFiles 'WSL\wsl.exe'
    if ($packagedWsl -and (Test-Path -LiteralPath $packagedWsl -PathType Leaf)) {
        return $packagedWsl
    }
    $command = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return ''
}

function Get-WslRuntimeInfo {
    $versionExitCode = -1
    $version = ''
    $versionText = ''
    $wslExe = Resolve-WslExecutable
    if ($wslExe) {
        $prevWslUtf8 = $env:WSL_UTF8
        try {
            $env:WSL_UTF8 = '1'
            $versionExitCode = Invoke-Native { & $wslExe --version 2>&1 }
        } finally {
            if ($null -eq $prevWslUtf8) {
                Remove-Item Env:WSL_UTF8 -ErrorAction SilentlyContinue
            } else {
                $env:WSL_UTF8 = $prevWslUtf8
            }
        }
        $versionText = @($script:LastNativeOutput | ForEach-Object { [string]$_ }) -join "`n"
        $version = Get-WslVersionFromOutput -Text $versionText
    }
    $minimumVersionMet = $false
    if ($version) {
        try { $minimumVersionMet = ([version]$version -ge [version]'2.1.5') } catch {}
    }
    return [PSCustomObject]@{
        CommandFound = [bool]$wslExe
        ExecutablePath = $wslExe
        VersionExitCode = $versionExitCode
        Version = $version
        MinimumVersionMet = $minimumVersionMet
        WslFeatureState = Get-WslFeatureState
        VmpState = Get-VmpFeatureState
    }
}

function Test-InstalledWslVersion {
    $runtime = Get-WslRuntimeInfo
    return ($runtime.CommandFound -and $runtime.VersionExitCode -eq 0 -and $runtime.MinimumVersionMet)
}

function Test-WslHostReady {
    $runtime = Get-WslRuntimeInfo
    Save-WslDiagnostics @{
        postcheck_command_found = $runtime.CommandFound
        postcheck_version_exit_code = $runtime.VersionExitCode
        postcheck_version = $runtime.Version
        wsl_feature_state = $runtime.WslFeatureState
        vmp_state = $runtime.VmpState
    }
    return ($runtime.CommandFound -and $runtime.VersionExitCode -eq 0 -and $runtime.MinimumVersionMet -and $runtime.WslFeatureState -eq 'Enabled' -and $runtime.VmpState -eq 'Enabled')
}

function Install-WslMsiPackage {
    param([int]$WindowsBuild = 0)

    # On Windows 10 (build < 22000), pin to Microsoft-signed stable WSL 2.6.2 to
    # avoid the WSL 2.7.x Windows 10 startup regression. On Windows 11, prefer
    # the official CLI update and fall back to Microsoft's signed MSI.
    $wslConfig = Get-WslMsiDownloadConfig -WindowsBuild $WindowsBuild
    Save-WslDiagnostics @{ wsl_install_strategy = $wslConfig.Reason; wsl_pinned_version = $wslConfig.PinnedVersion }
    $updateExitCode = -1
    $wslExe = Resolve-WslExecutable
    if ($wslConfig.PreferWebUpdate -and $wslExe) {
        Info '尝试通过 Microsoft WSL 更新命令安装运行时...'
        $prevWslUtf8 = $env:WSL_UTF8
        try {
            $env:WSL_UTF8 = '1'
            $updateExitCode = Invoke-Native { & $wslExe --update --web-download 2>&1 }
        } catch {
            $updateExitCode = -1
        } finally {
            if ($null -eq $prevWslUtf8) {
                Remove-Item Env:WSL_UTF8 -ErrorAction SilentlyContinue
            } else {
                $env:WSL_UTF8 = $prevWslUtf8
            }
        }
        Save-WslDiagnostics @{ update_exit_code = $updateExitCode; update_method = 'wsl-update-web-download' }
        if ($updateExitCode -eq 0 -and (Test-InstalledWslVersion)) { return 0 }
        Warn "WSL 在线更新未完成（退出码 $updateExitCode），改用 Microsoft 签名 MSI..."
    }

    $msiUrl = $null
    if ($wslConfig.AllowLatestApi) {
        try {
            $rel = Invoke-RestMethod 'https://api.github.com/repos/microsoft/WSL/releases/latest' -TimeoutSec 30
            $msiUrl = ($rel.assets | Where-Object { $_.name -match '^wsl\..*x64\.msi$' } | Select-Object -First 1).browser_download_url
        } catch { Warn '获取最新 WSL 版本号失败，使用已知稳定版本' }
    } else {
        Info "Windows 10 环境将使用已验证稳定的 Microsoft WSL $($wslConfig.PinnedVersion) 官方签名安装包..."
    }
    if (-not $msiUrl) { $msiUrl = $wslConfig.FallbackUrl }

    $cacheDir = Join-Path $env:LOCALAPPDATA 'Augura\cache'
    [void](New-Item -ItemType Directory -Force -Path $cacheDir)
    $assetName = [System.IO.Path]::GetFileName(([uri]$msiUrl).AbsolutePath)
    $msiPath = Join-Path $cacheDir $assetName
    $partial = "$msiPath.part"
    $downloadCode = Invoke-Native { curl.exe -fSL --retry 3 --retry-delay 2 --connect-timeout 15 --noproxy '*' -C - -o $partial $msiUrl }
    if ($downloadCode -ne 0) {
        Warn '直连下载失败，改用系统代理重试...'
        $downloadCode = Invoke-Native { curl.exe -fSL --retry 3 --retry-delay 2 --connect-timeout 15 -C - -o $partial $msiUrl }
        if ($downloadCode -ne 0) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            $downloadCode = Invoke-Native { curl.exe -fSL --retry 3 --retry-delay 2 --connect-timeout 15 -o $partial $msiUrl }
        }
        if ($downloadCode -ne 0) {
            Write-InstallSetupState -Step 'needs_attention' -ErrorCode 'NETWORK_RETRYABLE'
            Fatal 'WSL2 安装包下载失败。已保留可续传的下载文件，请检查网络后从 Launcher 重试，不需要手动安装。'
        }
    }

    $signature = Get-AuthenticodeSignature -LiteralPath $partial
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?i)Microsoft') {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        Fatal 'WSL MSI 的 Microsoft 数字签名验证失败，已阻止安装。'
    }
    Move-Item -LiteralPath $partial -Destination $msiPath -Force

    Info '安装 WSL2 主程序（会弹授权窗口）...'
    $logDirectory = Join-Path $env:LOCALAPPDATA 'Augura\logs'
    [void](New-Item -ItemType Directory -Force -Path $logDirectory)
    $msiLogPath = Join-Path $logDirectory ('wsl-msi-' + [guid]::NewGuid().ToString('N') + '.log')
    Save-WslDiagnostics @{ msi_log = $msiLogPath; msi_signature_valid = $true }
    $msi = Start-Process msiexec.exe -Verb RunAs -PassThru -ArgumentList @('/i', "`"$msiPath`"", '/qn', '/norestart', '/L*V', "`"$msiLogPath`"")
    $msiExitCode = Wait-SetupProcess -Process $msi -TimeoutCode 'WSL_PACKAGE_INSTALL_FAILED'
    Save-WslDiagnostics @{ msi_exit_code = $msiExitCode }
    return $msiExitCode
}

Write-Host '============================================================'
Write-Host '  Augura 一键安装向导（Windows）'
Write-Host '  数据存在你自己的机器上，不上传任何素材与投放明细'
Write-Host '============================================================'
Write-Host ''

Write-InstallSetupState -Step 'preflight'
$os = Get-CimInstance Win32_OperatingSystem
$ubr = Get-WindowsUpdateBuildRevision
$compatibility = Get-WindowsCompatibility -Caption $os.Caption -Version $os.Version -ProductType $os.ProductType -OSArchitecture $os.OSArchitecture -ProcessorArchitecture $env:PROCESSOR_ARCHITECTURE -Ubr $ubr
if (-not $compatibility.Allowed) {
    Write-InstallSetupState -Step 'failed_recoverable' -ErrorCode $compatibility.Code
    Fatal $compatibility.Message
}

# --- 1. WSL2 与 Virtual Machine Platform 预配置 ------------------------------
# Docker Desktop 的按用户安装器不能自行启用 Virtual Machine Platform。
# 必须先完成系统组件配置并按需重启，再进入 Docker Desktop 安装。
    if (Test-DockerEngine) {
    Ok 'Docker 引擎已就绪，跳过 WSL2 安装检查'
} else {
    $hostRequirements = Get-DockerHostRequirements
    foreach ($warning in $hostRequirements.Warnings) { Warn $warning }
    if (-not $hostRequirements.Ready) {
        Write-InstallSetupState -Step 'failed_recoverable' -ErrorCode 'SYSTEM_REQUIREMENTS_UNMET'
        Fatal ($hostRequirements.Blockers -join ' ')
    }
    $wslRuntime = Get-WslRuntimeInfo
    Save-WslDiagnostics @{
        windows_build = $compatibility.Build
        windows_ubr = $compatibility.Ubr
        precheck_command_found = $wslRuntime.CommandFound
        wsl_exe_path = $wslRuntime.ExecutablePath
        precheck_version_exit_code = $wslRuntime.VersionExitCode
        precheck_version = $wslRuntime.Version
        wsl_feature_state = $wslRuntime.WslFeatureState
        vmp_state = $wslRuntime.VmpState
    }
    $wslOk = $wslRuntime.CommandFound -and $wslRuntime.VersionExitCode -eq 0 -and $wslRuntime.MinimumVersionMet
    $wslOk = $wslOk -and ($wslRuntime.WslFeatureState -eq 'Enabled') -and ($wslRuntime.VmpState -eq 'Enabled')
    if (-not $wslOk) {
        if ($env:AUGURA_NONINTERACTIVE -eq '1') {
            Fatal 'Docker 引擎不可用且 WSL2/Virtual Machine Platform 未就绪。请先交互式运行 install.ps1 完成环境配置，再执行升级。'
        }
        if ($env:AUGURA_SETUP_RESUME -eq '1') {
            $setupState = Read-SetupState -Path $env:AUGURA_SETUP_STATE_PATH
            $repairAttempts = 0
            if ($setupState.PSObject.Properties.Name -contains 'repair_attempts') {
                $repairAttempts = [int]$setupState.repair_attempts
            }
            $repairMethod = ''
            if ($setupState.PSObject.Properties.Name -contains 'repair_method') {
                $repairMethod = [string]$setupState.repair_method
            }
            if ($repairAttempts -ge 1 -and $repairMethod -in @('msi', 'official-update-with-signed-msi-fallback')) {
                Write-InstallSetupState -Step 'needs_attention' -ErrorCode 'WSL_RUNTIME_UNAVAILABLE'
                Fatal '自动修复后 WSL/VMP 仍未就绪。请导出诊断并联系支持，不需要输入命令或连续重启。'
            }
            $setupState | Add-Member -NotePropertyName 'repair_attempts' -NotePropertyValue ($repairAttempts + 1) -Force
            $setupState | Add-Member -NotePropertyName 'repair_method' -NotePropertyValue 'official-update-with-signed-msi-fallback' -Force
            $setupState.current_step = 'installing_dependencies'
            Write-SetupState -Path $env:AUGURA_SETUP_STATE_PATH -State $setupState
            Info '正在通过官方 MSI 自动修复 WSL2，可能弹出系统授权窗口...'
            $msiExit = Install-WslMsiPackage -WindowsBuild $compatibility.Build
            if (-not (Test-SetupSuccessExitCode -Code $msiExit)) {
                Write-InstallSetupState -Step 'failed_recoverable' -ErrorCode 'WSL_PACKAGE_INSTALL_FAILED'
                Fatal "WSL MSI 自动修复未完成（退出码 $msiExit）。请导出诊断并联系支持，不需要输入命令。"
            }
            if ((Test-SetupRebootExitCode -Code $msiExit) -or -not (Test-WslHostReady)) {
                Exit-InstallForReboot
            }
        }
        Warn 'WSL2 或 Virtual Machine Platform 未就绪。将先完成系统组件配置...'
        Write-InstallSetupState -Step 'installing_dependencies'

        Info '启用 Windows 功能：虚拟机平台 + 适用于 Linux 的 Windows 子系统（会弹授权窗口）'
        $dismScript = @'
$rebootRequired = $false
foreach ($featureName in @('VirtualMachinePlatform', 'Microsoft-Windows-Subsystem-Linux')) {
    & dism.exe /online /enable-feature "/featurename:$featureName" /all /norestart
    $featureExitCode = $LASTEXITCODE
    if ($featureExitCode -notin @(0, 3010, 1641)) { exit $featureExitCode }
    if ($featureExitCode -in @(3010, 1641)) { $rebootRequired = $true }
}
if ($rebootRequired) { exit 3010 }
exit 0
'@
        $dismEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($dismScript))
        $dism = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -Wait -PassThru -ArgumentList @('-NoProfile', '-EncodedCommand', $dismEncoded)
        Save-WslDiagnostics @{ dism_exit_code = $dism.ExitCode }
        if (-not (Test-SetupSuccessExitCode -Code $dism.ExitCode)) {
            Write-InstallSetupState -Step 'failed_recoverable' -ErrorCode 'WSL_OPTIONAL_FEATURE_ENABLE_FAILED'
            Fatal "Windows 功能自动配置失败（DISM 退出码 $($dism.ExitCode)）。请导出诊断并联系支持，不需要输入命令。"
        }

        $msiExit = Install-WslMsiPackage -WindowsBuild $compatibility.Build
        if (-not (Test-SetupSuccessExitCode -Code $msiExit)) {
            Write-InstallSetupState -Step 'failed_recoverable' -ErrorCode 'WSL_PACKAGE_INSTALL_FAILED'
            Fatal "WSL2 自动安装失败（退出码 $msiExit）。请导出诊断并联系支持，不需要手动安装。"
        }
        Ok 'WSL2 安装完成'
        if ((Test-SetupRebootExitCode -Code $dism.ExitCode) -or (Test-SetupRebootExitCode -Code $msiExit) -or -not (Test-WslHostReady)) {
            Exit-InstallForReboot
        }
    }
    Ok 'WSL2 与 Virtual Machine Platform 已就绪'
}

# --- 2. Docker Desktop 检测与安装 ------------------------------------------
Refresh-DockerPath
$dockerInstallation = Get-DockerInstallation
if (-not $dockerInstallation.DesktopPath) {
    if ($env:AUGURA_SETUP_MODE -eq '1') {
        $answer = 'Y'
    } elseif (Test-IsInteractive) {
        Warn '未检测到 Docker Desktop，将安装 Docker Desktop（可能弹出授权窗口，请允许）'
        $answer = Read-Host '继续安装 Docker Desktop？(Y/n)'
    } else {
        Fatal '非交互模式下未检测到 Docker Desktop，请先交互式安装或手动安装 Docker Desktop 后重试。' 'DOCKER_ACTION_REQUIRED'
    }
    if ($answer -match '^[nN]') { Fatal '已取消。手动安装：https://www.docker.com/products/docker-desktop/' }
    if ($env:AUGURA_ACCEPT_DOCKER_LICENSE -ne '1') {
        if (-not (Test-IsInteractive)) {
            if ($env:AUGURA_SETUP_MODE -eq '1') {
                Write-InstallSetupState -Step 'needs_attention' -ErrorCode 'DOCKER_LICENSE_REQUIRED'
            }
            Fatal '请阅读并明确同意 Docker Desktop 许可条款后重试。' 'DOCKER_LICENSE_REQUIRED'
        }
        Write-Host 'Docker Desktop 协议：https://www.docker.com/legal/docker-subscription-service-agreement/'
        $licenseAnswer = Read-Host '我已阅读并同意 Docker Desktop 许可条款？(Y/n)'
        if ($licenseAnswer -notmatch '^[yY]') { Fatal '未同意许可条款，安装已取消。' 'DOCKER_LICENSE_REQUIRED' }
        $env:AUGURA_ACCEPT_DOCKER_LICENSE = '1'
    }
    try {
        Write-InstallSetupState -Step 'installing_dependencies'
        $acceptDockerLicense = $env:AUGURA_ACCEPT_DOCKER_LICENSE -eq '1'
        $dockerInstallResult = Install-DockerDesktop -ConsentGiven -AcceptDockerLicense:$acceptDockerLicense
        if ($dockerInstallResult.RebootRequired) {
            Exit-InstallForReboot -Code 'DOCKER_INSTALL_REBOOT_REQUIRED'
        }
    } catch {
        $errorCode = 'DOCKER_ACTION_REQUIRED'
        if ($_.Exception.Message -match 'DOCKER_INSTALL_TIMEOUT') { $errorCode = 'DOCKER_INSTALL_TIMEOUT' }
        elseif ($_.Exception.Message -match 'DOCKER_DOWNLOAD_FAILED') { $errorCode = 'DOCKER_DOWNLOAD_FAILED' }
        elseif ($_.Exception.Message -match 'DOCKER_SIGNATURE_INVALID') { $errorCode = 'DOCKER_SIGNATURE_INVALID' }
        elseif ($_.Exception.Message -match 'DOCKER_LICENSE_REQUIRED') { $errorCode = 'DOCKER_LICENSE_REQUIRED' }
        elseif ($_.Exception.Message -match '1223') { $errorCode = 'ELEVATION_CANCELLED' }
        Write-InstallSetupState -Step 'failed_recoverable' -ErrorCode $errorCode
        Fatal "Docker Desktop 安装失败：$($_.Exception.Message)"
    }
    Refresh-DockerPath
    Ok 'Docker Desktop 安装完成'
}

# --- 3. 启动 Docker 引擎 ------------------------------------------------------
if (-not (Test-DockerEngine)) {
    Write-InstallSetupState -Step 'starting_services'
    Info '启动 Docker Desktop，等待引擎就绪...'
    $dockerStarted = Start-DockerDesktop
    if (-not $dockerStarted) {
        Write-InstallSetupState -Step 'needs_attention' -ErrorCode 'DOCKER_ACTION_REQUIRED'
        Fatal '未找到 Docker Desktop 启动程序。请导出安装日志，不需要手动操作 WSL。'
    }
    $waited = 0
    while (-not (Test-DockerEngine)) {
        Start-Sleep -Seconds 5
        $waited += 5
        if ($waited -ge 600) {
            Write-InstallSetupState -Step 'needs_attention' -ErrorCode 'DOCKER_ACTION_REQUIRED'
            Fatal 'Docker Desktop 启动超过 10 分钟仍未就绪。请查看 Docker 是否正在等待首次启动确认，或导出安装日志。'
        }
        if (($waited % 20) -eq 0) { Info "等待 Docker 引擎启动... ${waited}s" }
    }
}
Ok 'Docker 引擎运行中'

# --- 4. 下载最小文件集 ---------------------------------------------------------
New-Item -ItemType Directory -Force -Path $HomeDir | Out-Null
Set-Location $HomeDir

Info "下载部署文件到 $HomeDir ..."
# 主源失败时回退 jsdelivr（raw.githubusercontent.com 国内经常不通）。
# 仅对默认 GitHub raw 源生效，自定义 AUGURA_COMPOSE_URL/AUGURA_ENV_URL 的自己负责可达性。
function Get-RemoteFile([string]$Url, [string]$Dest, [string]$ExpectedSha256 = '', [string]$FailureCode = '', [string]$FallbackUrl = '') {
    $partial = "$Dest.$([guid]::NewGuid().ToString('N')).part"
    if ((Invoke-Native { curl.exe -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 $Url -o $partial }) -eq 0) {
        $downloaded = $true
    } else {
        $downloaded = $false
    }
    if (-not $downloaded -and $Url -like 'https://raw.githubusercontent.com/augura-os/augura/*') {
        $path = $Url -replace '^https://raw\.githubusercontent\.com/augura-os/augura/', ''
        $branch = $path.Split('/')[0]
        $rest = $path.Substring($branch.Length + 1)
        $mirror = "https://cdn.jsdelivr.net/gh/augura-os/augura@$branch/$rest"
        Warn "主源下载失败，回退 jsdelivr 镜像：$mirror"
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        if ((Invoke-Native { curl.exe -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 $mirror -o $partial }) -eq 0) {
            $downloaded = $true
        }
    }
    if (-not $downloaded -and $env:AUGURA_RELEASE_FALLBACK_BASE_URL) {
        $primaryUri = [uri]$Url
        $fallbackBase = $env:AUGURA_RELEASE_FALLBACK_BASE_URL.TrimEnd('/')
        $fallbackUrl = "$fallbackBase$($primaryUri.AbsolutePath)"
        Warn "主源下载失败，尝试配置的发行镜像：$fallbackUrl"
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        if ((Invoke-Native { curl.exe -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 $fallbackUrl -o $partial }) -eq 0) {
            $downloaded = $true
        }
    }
    if (-not $downloaded -and $FallbackUrl) {
        Warn "发行附件不可用，尝试同一 tag 的源文件并继续执行 SHA256 校验：$FallbackUrl"
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        if ((Invoke-Native { curl.exe -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 $FallbackUrl -o $partial }) -eq 0) {
            $downloaded = $true
        }
    }
    if (-not $downloaded) {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        if ($FailureCode) {
            Fatal "$Dest 下载失败（$Url）" $FailureCode
        }
        Fatal "$Dest 下载失败（$Url）"
    }
    if ($ExpectedSha256) {
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $partial).Hash.ToLowerInvariant()
        if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
            Fatal "$Dest 的 SHA256 校验失败，原文件未覆盖。"
        }
    }
    Move-Item -LiteralPath $partial -Destination $Dest -Force
}
if (-not $ManifestUrl) {
    if (-not $ReleaseVersion) {
        try {
            $releaseApi = 'https://api.github.com/repos/augura-os/augura/releases'
            $latest = Invoke-RestMethod "$releaseApi/latest" -TimeoutSec 30
            $latestAssets = @($latest.assets | ForEach-Object { [string]$_.name })
            $latestHasEnvironment = ($latestAssets -contains 'release.env') -or ($latestAssets -contains '.env.example')
            $latestUsable = ($latestAssets -contains 'release-manifest.json') -and
                ($latestAssets -contains 'docker-compose.release.yml') -and $latestHasEnvironment
            if ($latestUsable) {
                $ReleaseVersion = [string]$latest.tag_name
            } else {
                Warn "最新发行版 $($latest.tag_name) 缺少安装清单或固定 Compose 附件；正在查找最近的完整稳定版。"
                $releases = Invoke-RestMethod ($releaseApi + '?per_page=20') -TimeoutSec 30
                $fallback = $releases | Where-Object {
                    -not $_.draft -and -not $_.prerelease -and
                    (@($_.assets | ForEach-Object { [string]$_.name }) -contains 'release-manifest.json') -and
                    (@($_.assets | ForEach-Object { [string]$_.name }) -contains 'docker-compose.release.yml') -and
                    (@($_.assets | ForEach-Object { [string]$_.name }) -contains 'release.env' -or
                     @($_.assets | ForEach-Object { [string]$_.name }) -contains '.env.example')
                } | Select-Object -First 1
                if (-not $fallback) {
                    Fatal '找不到包含清单、固定 Compose 和环境模板的稳定发行版。请稍后重试或联系发布维护者补齐发布附件。' 'RELEASE_ASSETS_UNAVAILABLE'
                }
                $ReleaseVersion = [string]$fallback.tag_name
                $ReleaseNotice = "最新发行版 $($latest.tag_name) 尚未发布完整安装附件；本次自动安装最近的完整稳定版 $ReleaseVersion。"
                Warn $ReleaseNotice
            }
        } catch {
            Fatal "无法读取 Augura 发布目录；请检查网络后重试。$($_.Exception.Message)" 'RELEASE_CATALOG_UNAVAILABLE'
        }
    }
    $ManifestUrl = "$ReleaseBaseUrl/download/$ReleaseVersion/release-manifest.json"
}
Get-RemoteFile $ManifestUrl 'release-manifest.json' '' 'RELEASE_MANIFEST_DOWNLOAD_FAILED'
try {
    $ReleaseManifest = Get-Content 'release-manifest.json' -Raw | ConvertFrom-Json
} catch {
    Fatal "发行清单格式无效，请重新下载。$($_.Exception.Message)"
}
if (-not $ReleaseVersion) { $ReleaseVersion = $ReleaseManifest.version }
$versionRecordPath = '.release-version'
$currentVersion = ''
if (Test-Path $versionRecordPath) {
    $currentVersion = (Get-Content $versionRecordPath -Raw).Trim()
} elseif (Test-Path '.env') {
    $currentVersion = 'legacy-unversioned'
}
if ($currentVersion -and $currentVersion -ne $ReleaseVersion) {
    $fromVersions = @($ReleaseManifest.upgrade.from_versions)
    if ($currentVersion -notin $fromVersions) {
        Fatal "目标版本 $ReleaseVersion 尚未认证从 $currentVersion 升级；已停止，现有数据未被替换。"
    }
    if ($env:AUGURA_UPGRADE_CONFIRMED -ne '1') {
        if ($env:AUGURA_SETUP_STATE_PATH) {
            $upgradeState = Read-SetupState -Path $env:AUGURA_SETUP_STATE_PATH
            if (-not $upgradeState) { $upgradeState = New-SetupState -ProductVersion $ReleaseVersion }
            $upgradeState | Add-Member -NotePropertyName 'upgrade_from_version' -NotePropertyValue $currentVersion -Force
            $upgradeState | Add-Member -NotePropertyName 'upgrade_to_version' -NotePropertyValue $ReleaseVersion -Force
            $upgradeState.current_step = 'needs_attention'
            $upgradeState.last_error_code = 'UPGRADE_BACKUP_REQUIRED'
            Write-SetupState -Path $env:AUGURA_SETUP_STATE_PATH -State $upgradeState
        }
        if ($env:AUGURA_SETUP_MODE -eq '1') {
            Fatal "检测到从 $currentVersion 升级到 $ReleaseVersion，升级前需要先创建全量加密备份。" 'UPGRADE_BACKUP_REQUIRED'
        } elseif (Test-IsInteractive) {
            Warn "检测到从 $currentVersion 升级到 $ReleaseVersion，建议先创建全量加密备份（Postgres/Neo4j/MinIO/uploads/配置）。"
            $backupConfirm = Read-Host '是否立即自动执行本地加密备份并继续升级？(Y/n)'
            if ($backupConfirm -match '^[nN]') {
                Fatal '已取消升级。请先运行 scripts/local-backup/Backup.ps1 完成备份后再升级。' 'UPGRADE_BACKUP_REQUIRED'
            }
            $backupScript = @(
                (Join-Path $PSScriptRoot 'scripts/local-backup/Backup.ps1'),
                (Join-Path $HomeDir 'scripts/local-backup/Backup.ps1')
            ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
            if (-not $backupScript) {
                Fatal '未找到本地加密备份脚本 Backup.ps1，已停止升级以保护现有数据。' 'UPGRADE_BACKUP_REQUIRED'
            }
            try {
                Info '正在升级前自动创建本地加密备份...'
                $backupOut = & $backupScript -ProjectRoot $HomeDir
                $archivePath = @($backupOut | Where-Object { $_ -match '\.7z$' } | Select-Object -Last 1)
                if (-not $archivePath -or -not (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
                    throw '未生成有效加密备份文件。'
                }
                Ok "升级前安全备份完成：$archivePath"
                $env:AUGURA_UPGRADE_CONFIRMED = '1'
            } catch {
                $msg = $_.Exception.Message
                if ($msg -match '7-Zip') {
                    Fatal "升级前加密备份需要 7-Zip，请先安装 7-Zip 后重试。$msg" 'SEVENZIP_REQUIRED'
                }
                Fatal "升级前加密备份未完成，已中止升级：$msg" 'UPGRADE_BACKUP_REQUIRED'
            }
        } else {
            Fatal "检测到从 $currentVersion 升级到 $ReleaseVersion。请使用 scripts/upgrade-local.ps1，先完成全资产备份。" 'UPGRADE_BACKUP_REQUIRED'
        }
    }
}
$composeAsset = $ReleaseManifest.assets | Where-Object { $_.path -eq 'docker-compose.release.yml' } | Select-Object -First 1
$envAsset = $ReleaseManifest.assets | Where-Object { $_.path -in @('.env.example', 'release.env') } | Select-Object -First 1
if (-not $composeAsset -or -not $envAsset) { Fatal '发行清单缺少 Compose 或环境模板资产' 'RELEASE_ASSETS_UNAVAILABLE' }
if (-not $env:AUGURA_COMPOSE_URL) { $ComposeUrl = "$ReleaseBaseUrl/download/$ReleaseVersion/$($composeAsset.path)" }
if (-not $env:AUGURA_ENV_URL) { $EnvUrl = "$ReleaseBaseUrl/download/$ReleaseVersion/$($envAsset.path)" }
$envFallbackUrl = ''
if (-not $env:AUGURA_ENV_URL -and -not $env:AUGURA_RELEASE_BASE_URL -and $envAsset.path -eq '.env.example') {
    $envFallbackUrl = "https://raw.githubusercontent.com/augura-os/augura/$ReleaseVersion/$($envAsset.path)"
}
$hashRecordPath = '.release-asset-hashes.json'
$previousHashes = @{}
if (Test-Path $hashRecordPath) {
    try {
        $previousHashes = Get-Content $hashRecordPath -Raw | ConvertFrom-Json
    } catch {
        Fatal "本地发行校验记录损坏，请备份并移走 $hashRecordPath 后重试。$($_.Exception.Message)"
    }
}
foreach ($localFile in @('docker-compose.yml', '.env.example')) {
    if (Test-Path $localFile) {
        $currentHash = (Get-FileHash -Algorithm SHA256 -Path $localFile).Hash.ToLowerInvariant()
        if ($previousHashes.PSObject.Properties.Name -contains $localFile) {
            if ($previousHashes.$localFile -ne $currentHash) { Fatal "本地部署文件已被修改，拒绝静默覆盖：$localFile" }
        } else {
            Warn "无法确认既有 $localFile 是否包含本地修改。"
            if (-not (Test-IsInteractive)) {
                Fatal "检测到已有未记录哈希的本地文件 $localFile，请先备份或移走后重试。" 'LOCAL_FILES_UNTRACKED'
            }
            $answer = Read-Host '确认使用发行版替换该文件？(y/N)'
            if ($answer -notin @('y', 'Y')) { Fatal '已取消，未覆盖本地文件' }
        }
    }
}
Get-RemoteFile $ComposeUrl 'docker-compose.yml' $composeAsset.sha256
Get-RemoteFile $EnvUrl '.env.example' $envAsset.sha256 '' $envFallbackUrl
function Assert-ReleaseAssetHash([string]$Expected, [string]$Path) {
    $actual = (Get-FileHash -Algorithm SHA256 -Path $Path).Hash.ToLowerInvariant()
    if ($actual -ne $Expected.ToLowerInvariant()) { Fatal "发行资产 SHA256 校验失败：$Path" }
}
Assert-ReleaseAssetHash $composeAsset.sha256 'docker-compose.yml'
Assert-ReleaseAssetHash $envAsset.sha256 '.env.example'
$GhcrImages = @($ReleaseManifest.images | Where-Object { $_.source -in @('ghcr.io/augura-os/augura-api', 'ghcr.io/augura-os/augura-web') } | ForEach-Object { $_.pinned })
if ($GhcrImages.Count -ne 2) { Fatal '发行清单缺少固定 API/Web 镜像' }
$ReleaseImageEntries = @($ReleaseManifest.images | Where-Object { $_.candidates })
$hashRecord = @{ 'docker-compose.yml' = $composeAsset.sha256; '.env.example' = $envAsset.sha256 }
[System.IO.File]::WriteAllText((Join-Path (Get-Location) $hashRecordPath), ($hashRecord | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
Ok '发行清单、固定镜像与部署文件校验通过'

# --- 5. 环境文件（首启生成随机密码） ---------------------------------------------
function New-RandomPassword {
    $chars = (48..57) + (65..90) + (97..122)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 4
        return -join (1..24 | ForEach-Object {
            $rng.GetBytes($bytes)
            $index = [System.BitConverter]::ToUInt32($bytes, 0) % $chars.Count
            [char]$chars[$index]
        })
    } finally {
        $rng.Dispose()
    }
}

function Set-TemplateEnvValue([string]$Text, [string]$Name, [string]$Value) {
    $pattern = '(?m)^' + [regex]::Escape($Name) + '=[^\r\n]*'
    if ([regex]::IsMatch($Text, $pattern)) {
        return [regex]::Replace($Text, $pattern, "$Name=$Value")
    }
    return $Text.TrimEnd() + "`r`n$Name=$Value`r`n"
}

function Test-AuguraLoopbackPortAvailable([int]$Port) {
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

function Test-AuguraMinioPortOwned([int]$Port, [int]$ContainerPort) {
    $null = Invoke-Native { docker ps -q --filter 'label=com.docker.compose.service=minio' 2>$null }
    if ($LASTEXITCODE -ne 0) { return $false }
    foreach ($containerId in @($script:LastNativeOutput | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })) {
        $null = Invoke-Native { docker inspect --format '{{json .NetworkSettings.Ports}}' $containerId 2>$null }
        if ($LASTEXITCODE -ne 0) { continue }
        try {
            $mappings = (($script:LastNativeOutput | Out-String).Trim() | ConvertFrom-Json)
            $binding = $mappings.PSObject.Properties["$ContainerPort/tcp"].Value
            if (@($binding) | Where-Object { [int]$_.HostPort -eq $Port -and $_.HostIp -eq '127.0.0.1' }) { return $true }
        } catch {}
    }
    return $false
}

function Find-AuguraLoopbackPort([int[]]$ExcludedPorts = @()) {
    $minimum = 20000
    $range = 25000
    $start = Get-Random -Minimum $minimum -Maximum ($minimum + $range)
    for ($offset = 0; $offset -lt $range; $offset++) {
        $candidate = $minimum + (($start - $minimum + $offset) % $range)
        if ($candidate -in $ExcludedPorts) { continue }
        if (Test-AuguraLoopbackPortAvailable -Port $candidate) { return $candidate }
    }
    Fatal '无法为本地对象存储分配可用端口。请关闭占用大量本地端口的程序后重试。' 'S3_INITIALIZATION_FAILED'
}

function Initialize-AuguraMinioHostPorts {
    $envPath = Join-Path (Get-Location) '.env'
    $composePath = Join-Path (Get-Location) 'docker-compose.yml'
    $envText = [System.IO.File]::ReadAllText($envPath, [System.Text.Encoding]::UTF8)
    $portNames = @(
        [PSCustomObject]@{ Name = 'MINIO_API_HOST_PORT'; ContainerPort = 9000 },
        [PSCustomObject]@{ Name = 'MINIO_CONSOLE_HOST_PORT'; ContainerPort = 9001 }
    )
    $selectedPorts = @()
    foreach ($portEntry in $portNames) {
        $match = [regex]::Match($envText, '(?m)^' + [regex]::Escape($portEntry.Name) + '=(\d+)\s*$')
        $port = 0
        if ($match.Success) { [void][int]::TryParse($match.Groups[1].Value, [ref]$port) }
        $valid = $port -ge 1024 -and $port -le 65535 -and $port -notin $selectedPorts
        $ownedByMinio = $valid -and (Test-AuguraMinioPortOwned -Port $port -ContainerPort $portEntry.ContainerPort)
        if (-not $valid -or (-not $ownedByMinio -and -not (Test-AuguraLoopbackPortAvailable -Port $port))) {
            $port = Find-AuguraLoopbackPort -ExcludedPorts $selectedPorts
            $envText = Set-TemplateEnvValue $envText $portEntry.Name ([string]$port)
        }
        $selectedPorts += $port
        if ($portEntry.Name -eq 'MINIO_API_HOST_PORT') { $script:MinioApiHostPort = $port }
        if ($portEntry.Name -eq 'MINIO_CONSOLE_HOST_PORT') { $script:MinioConsoleHostPort = $port }
        Info "本地对象存储 $($portEntry.ContainerPort) 端口映射为 127.0.0.1:$port。"
    }
    [System.IO.File]::WriteAllText($envPath, $envText, [System.Text.UTF8Encoding]::new($false))

    $composeText = [System.IO.File]::ReadAllText($composePath, [System.Text.Encoding]::UTF8)
    $portMappings = @(
        [PSCustomObject]@{ Source = '127.0.0.1:9000:9000'; Target = '127.0.0.1:${MINIO_API_HOST_PORT:-9000}:9000'; Variable = '${MINIO_API_HOST_PORT' },
        [PSCustomObject]@{ Source = '127.0.0.1:9001:9001'; Target = '127.0.0.1:${MINIO_CONSOLE_HOST_PORT:-9001}:9001'; Variable = '${MINIO_CONSOLE_HOST_PORT' }
    )
    $composeChanged = $false
    foreach ($mapping in $portMappings) {
        $sourceCount = ([regex]::Matches($composeText, [regex]::Escape($mapping.Source))).Count
        if ($sourceCount -eq 1) {
            $composeText = $composeText.Replace($mapping.Source, $mapping.Target)
            $composeChanged = $true
        } elseif ($sourceCount -ne 0 -or $composeText -notmatch [regex]::Escape($mapping.Variable)) {
            Fatal "发行版 Compose 的 MinIO $($mapping.Source) 端口声明格式不受支持，已停止安装以避免错误映射。" 'RELEASE_ASSETS_UNAVAILABLE'
        }
    }
    if ($composeChanged) {
        [System.IO.File]::WriteAllText($composePath, $composeText, [System.Text.UTF8Encoding]::new($false))
        $hashPath = Join-Path (Get-Location) '.release-asset-hashes.json'
        if (Test-Path -LiteralPath $hashPath) {
            $hashRecord = [System.IO.File]::ReadAllText($hashPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $patchedHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $composePath).Hash.ToLowerInvariant()
            $hashRecord | Add-Member -NotePropertyName 'docker-compose.yml' -NotePropertyValue $patchedHash -Force
            [System.IO.File]::WriteAllText($hashPath, ($hashRecord | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
        }
    }
}

function Start-AuguraStorageContainers {
    $script:MinioHostPortBindFailed = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $code = Invoke-Native { docker compose up -d postgres neo4j minio 2>&1 }
        $outputLines = @($script:LastNativeOutput | ForEach-Object { [string]$_ })
        $outputText = $outputLines -join [Environment]::NewLine
        foreach ($line in $outputLines) { Write-Host $line }
        if ($code -eq 0) { return $true }

        $isBindFailure = $outputText -match '(?i)ports are not available|bind:.*(forbidden|access|address already in use)'
        $apiPortFailed = $script:MinioApiHostPort -gt 0 -and $outputText.Contains([string]$script:MinioApiHostPort)
        $consolePortFailed = $script:MinioConsoleHostPort -gt 0 -and $outputText.Contains([string]$script:MinioConsoleHostPort)
        $script:MinioHostPortBindFailed = $isBindFailure -and ($apiPortFailed -or $consolePortFailed)
        if ($attempt -lt 3 -and $isBindFailure -and ($apiPortFailed -or $consolePortFailed)) {
            Warn 'Windows 拒绝绑定对象存储端口；正在自动选择另一个本地端口后重试。'
            Initialize-AuguraMinioHostPorts
            continue
        }
        return $false
    }
    return $false
}

if (-not (Test-Path .env)) {
    $pg = New-RandomPassword
    $neo4j = New-RandomPassword
    $minioRoot = New-RandomPassword
    $minioApp = New-RandomPassword
    $content = Get-Content .env.example -Raw
    $content = Set-TemplateEnvValue $content 'POSTGRES_PASSWORD' $pg
    $content = Set-TemplateEnvValue $content 'NEO4J_AUTH' "neo4j/$neo4j"
    $content = Set-TemplateEnvValue $content 'NEO4J_PASSWORD' $neo4j
    $content = Set-TemplateEnvValue $content 'MINIO_ROOT_PASSWORD' $minioRoot
    $content = Set-TemplateEnvValue $content 'MINIO_APP_PASSWORD' $minioApp
    [System.IO.File]::WriteAllText((Join-Path (Get-Location) '.env'), $content, [System.Text.UTF8Encoding]::new($false))
    Ok '已创建 .env（含随机生成的数据库密码；AI Key 可稍后在 Settings 页配置）'
} else {
    Ok '.env 已存在'
}

$content = Get-Content .env -Raw
if ($content -notmatch '(?m)^AUGURA_LOCAL_API_TOKEN=\S+$') {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 32
        $rng.GetBytes($bytes)
        $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    } finally {
        $rng.Dispose()
    }
    if ($content -match '(?m)^AUGURA_LOCAL_API_TOKEN=.*$') {
        $content = $content -replace '(?m)^AUGURA_LOCAL_API_TOKEN=.*$', "AUGURA_LOCAL_API_TOKEN=$token"
    } else {
        $content = $content.TrimEnd() + "`nAUGURA_LOCAL_API_TOKEN=$token`n"
    }
    [System.IO.File]::WriteAllText((Join-Path (Get-Location) '.env'), $content, [System.Text.UTF8Encoding]::new($false))
    Ok '已生成本地 API 访问令牌（不会写入日志）'
}

Initialize-AuguraMinioHostPorts

# --- 6. 拉取镜像（自动重试；多次失败回退 ghcr 镜像站 / 国内加速器） -------------------
function Invoke-ComposePull {
    if ($env:AUGURA_USE_PRELOADED_IMAGES -eq '1') {
        Info '使用本机预加载镜像；Compose 仍会按发行清单中的固定 digest 启动。'
        return $true
    }
    return ((Invoke-Native { docker compose pull }) -eq 0)
}

function Set-AuguraComposeEnvironment {
    param([string]$ProjectRoot = (Get-Location).Path)
    $baseFile = Join-Path $ProjectRoot 'docker-compose.yml'
    $mirrorFile = Join-Path $ProjectRoot '.augura-image-mirror.yml'
    $composeFiles = [System.Collections.Generic.List[string]]::new()
    $composeFiles.Add($baseFile)
    $compatFile = Join-Path $ProjectRoot '.augura-storage-compat.yml'
    if (Test-Path $compatFile) { $composeFiles.Add($compatFile) }
    if (Test-Path $mirrorFile) { $composeFiles.Add($mirrorFile) }
    $env:COMPOSE_FILE = $composeFiles -join ';'
}

function Write-StorageCompatibilityOverride {
    $overridePath = Join-Path (Get-Location) '.augura-storage-compat.yml'
    $override = @"
services:
  minio:
    image: "$SiloImage"
    healthcheck:
      test: ["CMD", "/usr/bin/silo", "healthcheck", "live"]
      interval: 5s
      timeout: 5s
      retries: 12
  minio-init:
    image: "$SiloImage"
    entrypoint: ["/usr/bin/mcli"]
    command: ["--version"]
"@
    [System.IO.File]::WriteAllText($overridePath, $override, [System.Text.UTF8Encoding]::new($false))
    Info '已启用对象存储兼容层：使用固定版本的 Silo 内置 mcli，绕过已下架的 MinIO Docker Hub 镜像。'
}

function Measure-RegistryEndpoint([string]$RegistryHost) {
    $result = [PSCustomObject]@{
        Host = $RegistryHost
        Reachable = $false
        Seconds = [double]::PositiveInfinity
    }
    $code = Invoke-Native {
        curl.exe -sS -o NUL --connect-timeout 3 --max-time 5 -w '%{http_code} %{time_total}' "https://$RegistryHost/v2/"
    }
    $text = @($script:LastNativeOutput | ForEach-Object { [string]$_ }) -join ' '
    $match = [regex]::Match($text.Trim(), '^(\d{3})\s+([0-9.]+)$')
    if ($code -eq 0 -and $match.Success) {
        $status = [int]$match.Groups[1].Value
        $result.Reachable = $status -in @(200, 401, 403)
        $result.Seconds = [double]::Parse($match.Groups[2].Value, [Globalization.CultureInfo]::InvariantCulture)
    }
    return $result
}

function Get-ConfiguredImageMirrorMode {
    param([string]$SearchRoot = $PSScriptRoot)

    if ($env:AUGURA_FORCE_IMAGE_MIRROR -eq '1') { return 'tcr' }
    if ($env:AUGURA_DISABLE_IMAGE_MIRROR -eq '1') { return 'ghcr' }

    $candidates = @()
    if ($SearchRoot) { $candidates += (Join-Path $SearchRoot '.augura-mirror.ini') }
    $cwdPath = (Get-Location).Path
    if ($cwdPath -and $cwdPath -ne $SearchRoot) {
        $candidates += (Join-Path $cwdPath '.augura-mirror.ini')
    }

    foreach ($iniPath in $candidates) {
        if (-not (Test-Path -LiteralPath $iniPath -PathType Leaf)) { continue }
        $lines = Get-Content -LiteralPath $iniPath -Encoding UTF8 -ErrorAction SilentlyContinue
        foreach ($line in $lines) {
            if ($line -match '^\s*mode\s*=\s*(auto|tcr|ghcr)\s*$') {
                return $Matches[1].ToLowerInvariant()
            }
        }
    }
    return 'auto'
}

function Test-ChinaNetworkPreference {
    param(
        [string]$TimeZoneId = [System.TimeZoneInfo]::Local.Id,
        [string]$UICultureName = [System.Globalization.CultureInfo]::CurrentUICulture.Name,
        [string]$RegionCode = [System.Globalization.RegionInfo]::CurrentRegion.TwoLetterISORegionName
    )

    if ($TimeZoneId -eq 'China Standard Time') { return $true }
    if ($UICultureName -match '^(?i)zh-(CN|Hans)') { return $true }
    if ($RegionCode -eq 'CN') { return $true }
    return $false
}

function Select-GhcrMirrorPreference {
    $mode = Get-ConfiguredImageMirrorMode
    if ($mode -eq 'tcr') {
        Info "已配置优先使用国内镜像源：$ImageMirror。"
        return $true
    }
    if ($mode -eq 'ghcr') { return $false }

    $mirror = Measure-RegistryEndpoint -RegistryHost $ImageMirror
    if (-not $mirror.Reachable) { return $false }
    if (Test-ChinaNetworkPreference) {
        Info "检测到中国时区/中文系统且 $ImageMirror 可达，默认优先使用国内镜像源。"
        return $true
    }

    Info '首次拉取前检测 GHCR 直连与镜像站响应，避免在不可用网络上重复等待...'
    $direct = Measure-RegistryEndpoint -RegistryHost 'ghcr.io'
    if (-not $direct.Reachable) {
        Info "GHCR 直连不可用，将优先使用镜像站 $ImageMirror。"
        return $true
    }
    $directSlow = $direct.Seconds -gt 0.8 -and $direct.Seconds -gt ($mirror.Seconds * 1.5)
    Info ("GHCR 测速：直连 {0:N2}s，镜像站 {1:N2}s。" -f $direct.Seconds, $mirror.Seconds)
    if ($directSlow) {
        Info "直连明显较慢，将优先使用镜像站 $ImageMirror。"
        return $true
    }
    return $false
}

function Select-ReleaseCandidatePreference {
    $mode = Get-ConfiguredImageMirrorMode
    if ($mode -eq 'tcr') {
        Info '已配置优先使用国内加速源（腾讯云 TCR）。'
        return $true
    }
    if ($mode -eq 'ghcr') {
        Info '已配置优先使用官方镜像源：ghcr.io。'
        return $false
    }
    if ($ReleaseImageEntries.Count -ne 5 -or @($ReleaseImageEntries | Where-Object { @($_.candidates).Count -lt 3 }).Count -gt 0) { return $false }
    $mirrorHost = ([uri]("https://" + $ReleaseImageEntries[0].candidates[1])).Host
    $mirror = Measure-RegistryEndpoint -RegistryHost $mirrorHost
    if (-not $mirror.Reachable) { return $false }
    if (Test-ChinaNetworkPreference) {
        Info "检测到中国时区/中文系统且 $mirrorHost 可达，默认优先使用腾讯云加速源（失败时自动回退官方源）。"
        return $true
    }

    $direct = Measure-RegistryEndpoint -RegistryHost 'ghcr.io'
    if (-not $direct.Reachable -or ($direct.Seconds -gt 0.8 -and $direct.Seconds -gt ($mirror.Seconds * 1.5))) {
        Info "官方镜像源直连不可用或较慢，将优先使用发行清单中的备用 Registry：$mirrorHost。"
        return $true
    }
    return $false
}

function Install-ImagesViaReleaseCandidates([bool]$PreferMirror) {
    if ($ReleaseImageEntries.Count -ne 5) { return $false }
    $overrideImages = @{}
    $serviceMap = @{
        'ghcr.io/augura-os/augura-api' = @('api', 'worker')
        'ghcr.io/augura-os/augura-web' = @('web')
        'postgres' = @('postgres')
        'neo4j' = @('neo4j')
        'docker.io/pgsty/silo' = @('minio', 'minio-init')
    }
    foreach ($entry in $ReleaseImageEntries) {
        $services = $serviceMap[[string]$entry.source]
        if (-not $services -or $entry.digest -notmatch '^sha256:[0-9a-fA-F]{64}$') { return $false }
        $candidates = @($entry.candidates)
        if ($PreferMirror -and $candidates.Count -ge 2) {
            $candidates = @($candidates[1], $candidates[0]) + @($candidates | Select-Object -Skip 2)
        }
        $selected = ''
        foreach ($candidate in $candidates) {
            $parts = ([string]$candidate).Split('@')
            if ($parts.Count -ne 2 -or $parts[1] -ne $entry.digest) {
                Warn "候选镜像与发行清单 digest 不一致：$candidate"
                continue
            }
            Info "正在拉取固定镜像：$candidate"
            if ((Invoke-Native { docker pull $candidate }) -ne 0) {
                Warn "候选源拉取失败，将尝试下一个来源：$candidate"
                continue
            }
            $verifiedDigest = & docker image inspect --format '{{json .RepoDigests}}' $candidate 2>$null
            if ($LASTEXITCODE -ne 0 -or ($verifiedDigest -join '') -notmatch [regex]::Escape([string]$entry.digest)) {
                Warn "候选源未提供发行清单要求的 digest：$candidate"
                continue
            }
            $selected = $candidate
            break
        }
        if (-not $selected) {
            Warn "所有候选源均未通过固定 digest 拉取校验：$($entry.source)"
            return $false
        }
        foreach ($service in $services) { $overrideImages[$service] = $selected }
    }
    $lines = @('services:')
    foreach ($service in @('api', 'worker', 'web', 'postgres', 'neo4j', 'minio', 'minio-init')) {
        if (-not $overrideImages[$service]) { return $false }
        $lines += "  ${service}:"
        $lines += "    image: `"$($overrideImages[$service])`""
    }
    $overridePath = Join-Path (Get-Location) '.augura-image-mirror.yml'
    [System.IO.File]::WriteAllText($overridePath, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    Set-AuguraComposeEnvironment -ProjectRoot (Get-Location).Path
    return $true
}

function Install-ImagesViaMirror {
    Info "尝试通过镜像站 $ImageMirror 拉取 ghcr 镜像..."
    if ($ImageMirror -notmatch '^[A-Za-z0-9.-]+(?::[0-9]{1,5})?$') {
        Warn '镜像站地址格式无效；仅允许注册表主机名和可选端口。'
        return $false
    }
    $overrideImages = @{}
    foreach ($img in $GhcrImages) {
        $parts = $img.Split('@')
        if ($parts.Count -ne 2 -or $parts[1] -notmatch '^sha256:[0-9a-fA-F]{64}$') {
            Warn "发行镜像没有有效的固定 digest：$img"
            return $false
        }
        $withoutRegistry = $parts[0] -replace '^ghcr\.io/', ''
        $mirrorImage = "$ImageMirror/$withoutRegistry@$($parts[1])"
        if ((Invoke-Native { docker pull $mirrorImage }) -ne 0) {
            Warn "镜像站拉取失败：$mirrorImage"
            return $false
        }
        $verifiedDigest = & docker image inspect --format '{{json .RepoDigests}}' $mirrorImage 2>$null
        if ($LASTEXITCODE -ne 0 -or ($verifiedDigest -join '') -notmatch [regex]::Escape($parts[1])) {
            Warn "镜像站没有提供发行版要求的 digest：$mirrorImage"
            return $false
        }
        $repoWithoutTag = $parts[0] -replace ':[^/:]+$', ''
        $serviceName = if ($repoWithoutTag -match '(^|/)augura-api$') { 'api' } elseif ($repoWithoutTag -match '(^|/)augura-web$') { 'web' } else { '' }
        if (-not $serviceName) { Warn "发行清单中的镜像服务名无效：$img"; return $false }
        $overrideImages[$serviceName] = $mirrorImage
    }
    if (-not $overrideImages.api -or -not $overrideImages.web) {
        Warn '镜像站没有同时提供固定 API/Web 镜像。'
        return $false
    }
    $overridePath = Join-Path (Get-Location) '.augura-image-mirror.yml'
    $overrideText = @"
services:
  api:
    image: "$($overrideImages.api)"
  web:
    image: "$($overrideImages.web)"
"@
    [System.IO.File]::WriteAllText($overridePath, $overrideText, [System.Text.UTF8Encoding]::new($false))
    Set-AuguraComposeEnvironment -ProjectRoot (Get-Location).Path
    # API/Web 已在本地补齐，只补拉基础镜像，避免再次访问不可达的 ghcr。
    return (Invoke-Native { docker compose pull postgres neo4j minio minio-init }) -eq 0
}

function Get-ResolvedStorageCredentials {
    $configOutput = & docker compose config --format json 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) { Fatal '无法解析发行版对象存储配置。' 'S3_INITIALIZATION_FAILED' }
    try { $config = $configOutput | ConvertFrom-Json } catch { Fatal '发行版对象存储配置格式无效。' 'S3_INITIALIZATION_FAILED' }
    $serverEnv = $config.services.minio.environment
    $initEnv = $config.services.'minio-init'.environment
    $values = [PSCustomObject]@{
        RootUser = [string]$serverEnv.MINIO_ROOT_USER
        RootPassword = [string]$serverEnv.MINIO_ROOT_PASSWORD
        AppUser = [string]$initEnv.MINIO_APP_USER
        AppPassword = [string]$initEnv.MINIO_APP_PASSWORD
        Bucket = [string]$initEnv.MINIO_BUCKET
    }
    if (-not $values.RootUser -or -not $values.RootPassword -or -not $values.AppUser -or -not $values.AppPassword -or -not $values.Bucket) {
        Fatal '环境文件缺少对象存储初始化所需的参数。' 'S3_INITIALIZATION_FAILED'
    }
    return $values
}

function Invoke-ContainerMcli {
    param(
        [Parameter(Mandatory = $true)][string]$ContainerId,
        [Parameter(Mandatory = $true)][string]$EnvFile,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Action,
        [string[]]$StandardInput = @()
    )
    $execArgs = @('exec', '--env-file', $EnvFile, '-i', $ContainerId, '/usr/bin/mcli', '--config-dir', '/tmp/augura-mcli-init') + $Arguments
    $code = Invoke-Native {
        if ($StandardInput.Count -gt 0) {
            # Keep credentials off the host command line; pass secrets via temporary env-file & stdin.
            (($StandardInput -join "`n") + "`n") | & docker @execArgs
        } else {
            & docker @execArgs
        }
    }
    if ($code -eq 0) { return $true }
    Warn "对象存储初始化失败：$Action（退出码 $code）"
    return $false
}

function Initialize-AuguraObjectStorage {
    Info '正在启动数据库与对象存储服务...'
    if (-not (Start-AuguraStorageContainers)) {
        if ($script:MinioHostPortBindFailed) {
            Fatal 'Windows 持续拒绝绑定本地对象存储端口；安装器已自动更换端口并重试。请关闭占用端口的程序后再试。' 'LOCAL_PORT_UNAVAILABLE'
        }
        Fatal '数据库或对象存储容器启动失败，请查看 docker compose logs minio。' 'S3_INITIALIZATION_FAILED'
    }

    $containerId = (& docker compose ps -q minio 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $containerId) {
        Fatal '无法定位对象存储容器。' 'S3_INITIALIZATION_FAILED'
    }
    $storageReady = $false
    for ($attempt = 0; $attempt -lt 120; $attempt++) {
        $health = (& docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}missing{{end}}' $containerId 2>$null | Out-String).Trim()
        if ($health -eq 'healthy') { $storageReady = $true; break }
        if ($health -eq 'unhealthy' -or $health -eq 'missing') { break }
        Start-Sleep -Seconds 2
    }
    if (-not $storageReady) {
        Fatal '对象存储 240 秒内未就绪，请查看 docker compose logs minio。' 'S3_INITIALIZATION_FAILED'
    }

    $credentials = Get-ResolvedStorageCredentials
    $tempEnvFile = Join-Path $env:TEMP ('augura-mcli-' + [guid]::NewGuid().ToString('N') + '.env')
    $escapedRootUser = [System.Uri]::EscapeDataString($credentials.RootUser)
    $escapedRootPass = [System.Uri]::EscapeDataString($credentials.RootPassword)
    $mcHostLine = "MC_HOST_local=http://${escapedRootUser}:${escapedRootPass}@127.0.0.1:9000`n"
    [System.IO.File]::WriteAllText($tempEnvFile, $mcHostLine, [System.Text.UTF8Encoding]::new($false))

    $initSucceeded = $true
    try {
        $bucketReady = $false
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            if (Invoke-ContainerMcli -ContainerId $containerId -EnvFile $tempEnvFile -Arguments @('mb', '--ignore-existing', "local/$($credentials.Bucket)") -Action '创建默认素材桶') {
                $bucketReady = $true
                break
            }
            if ($attempt -lt 5) { Start-Sleep -Seconds 2 }
        }
        if (-not $bucketReady) { $initSucceeded = $false }

        if ($initSucceeded -and -not (Invoke-ContainerMcli -ContainerId $containerId -EnvFile $tempEnvFile -Arguments @('admin', 'user', 'add', 'local') -Action '创建应用访问账号' -StandardInput @($credentials.AppUser, $credentials.AppPassword))) {
            if (Invoke-ContainerMcli -ContainerId $containerId -EnvFile $tempEnvFile -Arguments @('admin', 'user', 'info', 'local', $credentials.AppUser) -Action '检查已存在的应用访问账号') {
                Warn '应用访问账号已存在，将继续校验并应用最小权限策略。'
            } else {
                $initSucceeded = $false
            }
        }
        if ($initSucceeded) {
            $policyReady = $false
            for ($attempt = 1; $attempt -le 12; $attempt++) {
                if (Invoke-ContainerMcli -ContainerId $containerId -EnvFile $tempEnvFile -Arguments @('admin', 'policy', 'attach', 'local', 'readwrite', '--user', $credentials.AppUser) -Action '授权应用访问策略') {
                    $policyReady = $true
                    break
                }
                if ($attempt -lt 12) { Start-Sleep -Seconds 5 }
            }
            if (-not $policyReady) { $initSucceeded = $false }
        }
    } finally {
        Remove-Item -LiteralPath $tempEnvFile -Force -ErrorAction SilentlyContinue
        $null = Invoke-Native { docker exec $containerId rm -rf /tmp/augura-mcli-init 2>$null }
    }
    if (-not $initSucceeded) {
        Fatal '对象存储账户初始化失败。请重试；若持续失败，请导出诊断并联系支持。' 'S3_INITIALIZATION_FAILED'
    }
    Ok '对象存储、默认素材桶和应用最小权限账号已就绪'
}

function Restart-DockerDesktop {
    $installation = Get-DockerInstallation -DesktopCandidates $DockerDesktopCandidates
    if (-not $installation.DesktopPath) { return $false }
    Info '正在优雅退出 Docker Desktop...'
    $null = Invoke-Native { & $installation.DesktopPath --quit 2>$null }
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while ([DateTime]::UtcNow -lt $deadline) {
        $alive = @(Get-Process -Name 'Docker Desktop', 'com.docker.backend' -ErrorAction SilentlyContinue)
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Seconds 1
    }
    Get-Process -Name 'Docker Desktop', 'com.docker.backend' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    if (-not (Start-DockerDesktop)) { return $false }
    $waited = 0
    while (-not (Test-DockerEngine)) {
        Start-Sleep -Seconds 5
        $waited += 5
        if ($waited -ge 240) { return $false }
    }
    return $true
}

Write-StorageCompatibilityOverride
Set-AuguraComposeEnvironment -ProjectRoot (Get-Location).Path
Write-InstallSetupState -Step 'downloading_release'
Info '正在拉取镜像（耗时取决于镜像体量与当前网络，可最小化窗口）...'
$pulled = $false
$preferImageMirror = if ($ReleaseImageEntries.Count -eq 5) { Select-ReleaseCandidatePreference } else { Select-GhcrMirrorPreference }
if ($ReleaseImageEntries.Count -eq 5) {
    $pulled = Install-ImagesViaReleaseCandidates -PreferMirror $preferImageMirror
    if (-not $pulled) { Warn '发行清单候选源均未能完成拉取，将回退到原有重试流程。' }
} elseif ($preferImageMirror) {
    if (Install-ImagesViaMirror) {
        $pulled = $true
    } else {
        Warn '镜像站未能完成拉取，将回退到直连重试。'
    }
}
if (-not $pulled -and $ReleaseImageEntries.Count -ne 5) {
    for ($i = 1; $i -le 3; $i++) {
        if (Invoke-ComposePull) { $pulled = $true; break }
        Warn "镜像拉取失败（第 $i/3 次，网络中断会自动续传），重试..."
    }
}
if (-not $pulled -and $ReleaseImageEntries.Count -ne 5 -and -not $preferImageMirror -and (Install-ImagesViaMirror)) { $pulled = $true }
if (-not $pulled) {
    Warn '多次拉取失败。国内网络拉取 Docker Hub 镜像通常需要配置镜像加速器。'
    if ($env:AUGURA_SETUP_MODE -eq '1') {
        if ($env:AUGURA_CONFIGURE_DOCKER_MIRRORS -eq '1') {
            $answer = 'Y'
        } else {
            Write-InstallSetupState -Step 'needs_attention' -ErrorCode 'DOCKER_MIRROR_CONFIRM_REQUIRED'
            Fatal '镜像拉取失败。确认配置国内 Docker 镜像源并重启 Docker Desktop 后可自动重试。' 'DOCKER_MIRROR_CONFIRM_REQUIRED'
        }
    } elseif (Test-IsInteractive) {
        $answer = Read-Host '是否自动配置国内镜像加速器（写入 ~/.docker/daemon.json 并重启 Docker）？(Y/n)'
    } else {
        $answer = 'N'
    }
    if ($answer -notmatch '^[nN]') {
        $daemonJson = Join-Path $env:USERPROFILE '.docker\daemon.json'
        $mirrorResult = Update-DockerDaemonMirrors -DaemonJsonPath $daemonJson
        if ($mirrorResult.BackupPath) { Info "已备份原 Docker 配置：$($mirrorResult.BackupPath)" }
        Info '已写入加速器，重启 Docker Desktop...'
        if (-not (Restart-DockerDesktop)) {
            Fatal 'Docker 重启后引擎未就绪，请打开 Docker Desktop 确认状态后重试' 'DOCKER_ACTION_REQUIRED'
        }
        for ($i = 1; $i -le 3; $i++) {
            if (Invoke-ComposePull) { $pulled = $true; break }
            Warn "镜像拉取失败（第 $i/3 次），重试..."
        }
        if (-not $pulled -and (Install-ImagesViaMirror)) { $pulled = $true }
    }
    if (-not $pulled) { Fatal '镜像拉取仍失败。也可 clone 仓库后用 docker compose up --build -d 本地构建（约 20 分钟）' 'NETWORK_RETRYABLE' }
}

Info '启动服务...'
Initialize-AuguraObjectStorage
if ((Invoke-Native { docker compose up -d }) -ne 0) { Fatal '服务启动失败。查看日志：docker compose logs api' }

# --- 7. 健康检查 -----------------------------------------------------------------
Info '等待 API 就绪...'
$ready = $false
for ($i = 0; $i -lt 60; $i++) {
    try {
        Invoke-WebRequest -Uri $ApiHealthUrl -UseBasicParsing -TimeoutSec 3 | Out-Null
        $ready = $true
        break
    } catch { Start-Sleep -Seconds 2 }
}
if (-not $ready) { Fatal 'API 120 秒内未就绪，请运行 docker compose logs api 排查' }

Info '等待 Augura Web 操作页面就绪...'
$webReady = $false
for ($i = 0; $i -lt 60; $i++) {
    try {
        Invoke-WebRequest -Uri $WebHealthUrl -UseBasicParsing -TimeoutSec 3 | Out-Null
        $webReady = $true
        break
    } catch { Start-Sleep -Seconds 2 }
}
if (-not $webReady) { Fatal 'Web 操作页面 120 秒内未就绪，请稍后重试或导出诊断。' 'WEB_HEALTH_CHECK_FAILED' }
[System.IO.File]::WriteAllText(
    (Join-Path (Get-Location) $versionRecordPath),
    "$ReleaseVersion`n",
    [System.Text.UTF8Encoding]::new($false)
)

# --- 8. 完成 ---------------------------------------------------------------------
Write-InstallSetupState -Step 'ready'
Write-Host ''
Write-Host '============================================================'
Write-Host '  Augura 已启动！'
Write-Host '  Web:  http://127.0.0.1:3000'
Write-Host ''
Write-Host '  首次使用: Settings 配置 AI Key -> Upload 上传素材'
Write-Host "  目录:   $HomeDir（重复运行本脚本即更新）"
Write-Host '============================================================'
if (Test-IsInteractive) {
    Start-Process 'http://127.0.0.1:3000'
}
