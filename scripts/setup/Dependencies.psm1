Set-StrictMode -Version Latest

function Get-DockerInstallMethod {
    [CmdletBinding()]
    param(
        [object]$Installation
    )

    if ($Installation.DesktopPath) { return 'existing' }
    # Install from Docker's signed official installer. This avoids Winget source
    # availability, package agreement, and per-machine install-mode variation.
    return 'official-installer'
}

function Get-DockerInstallerArguments {
    [CmdletBinding()]
    param([switch]$AcceptDockerLicense)

    $arguments = @('install', '--user', '--quiet', '--backend=wsl-2')
    if ($AcceptDockerLicense) {
        $arguments += '--accept-license'
    }
    return $arguments
}

function Wait-SetupProcess {
    [CmdletBinding()]
    param(
        [System.Diagnostics.Process]$Process,
        [int]$TimeoutSeconds = 900,
        [string]$TimeoutCode = 'DOCKER_INSTALL_TIMEOUT'
    )

    if (-not $Process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $Process.Kill() } catch {}
        throw $TimeoutCode
    }
    return $Process.ExitCode
}

function Get-DockerInstallerErrorEvidence {
    [CmdletBinding()]
    param(
        [string]$ErrorFile = '',
        [string]$LogFile = ''
    )

    if (-not $ErrorFile) { $ErrorFile = Join-Path $env:LOCALAPPDATA 'Docker\installer.error.json' }
    if (-not $LogFile) { $LogFile = Join-Path $env:LOCALAPPDATA 'Docker\install-log.txt' }
    $evidence = @()
    if (Test-Path $errorFile) {
        $evidence += 'installer.error.json:'
        $evidence += Get-Content -Path $errorFile -Tail 20
    }
    if (Test-Path $logFile) {
        $evidence += 'install-log.txt (last 20 lines):'
        $evidence += Get-Content -Path $logFile -Tail 20
    }
    $text = $evidence -join [Environment]::NewLine
    if ($text.Length -gt 4000) { $text = $text.Substring($text.Length - 4000) }
    return $text
}

function Invoke-NativeDependency {
    param([scriptblock]$Command)
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $Command
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Install-DockerDesktop {
    [CmdletBinding()]
    param(
        [switch]$ConsentGiven,
        [switch]$AcceptDockerLicense,
        [string]$OfficialInstallerUrl = 'https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe'
    )

    $installation = Get-DockerInstallation
    $method = Get-DockerInstallMethod -Installation $installation
    if ($method -eq 'existing') {
        return [PSCustomObject]@{ Method = 'existing'; Changed = $false; RebootRequired = $false; ExitCode = 0 }
    }
    if (-not $ConsentGiven) {
        throw 'Docker Desktop installation requires explicit user consent.'
    }
    if (-not $AcceptDockerLicense) {
        throw 'DOCKER_LICENSE_REQUIRED'
    }

    $cacheDir = Join-Path $env:LOCALAPPDATA 'Augura\cache'
    [void](New-Item -ItemType Directory -Force -Path $cacheDir)
    $installer = Join-Path $cacheDir 'DockerDesktopInstaller.exe'
    $partial = "$installer.part"
    $code = Invoke-NativeDependency {
        curl.exe -fSL --retry 3 --retry-delay 2 --connect-timeout 15 -C - -o $partial $OfficialInstallerUrl
    }
    if ($code -ne 0) {
        # Some CDN/proxy combinations reject range requests. Retry as a clean
        # transfer instead of leaving a partial executable to be mistaken as complete.
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        $code = Invoke-NativeDependency {
            curl.exe -fSL --retry 3 --retry-delay 2 --connect-timeout 15 -o $partial $OfficialInstallerUrl
        }
        if ($code -ne 0) { throw 'DOCKER_DOWNLOAD_FAILED' }
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $partial
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?i)Docker') {
        Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        throw 'DOCKER_SIGNATURE_INVALID'
    }
    Move-Item -LiteralPath $partial -Destination $installer -Force

    $installerArgs = Get-DockerInstallerArguments -AcceptDockerLicense:$AcceptDockerLicense
    $process = Start-Process -FilePath $installer -ArgumentList $installerArgs -PassThru
    $code = Wait-SetupProcess -Process $process
    if (Test-SetupSuccessExitCode -Code $code) {
        return [PSCustomObject]@{
            Method = $method
            Changed = $code -notin @(3, 2359302)
            RebootRequired = Test-SetupRebootExitCode -Code $code
            ExitCode = $code
        }
    }

    $evidence = Get-DockerInstallerErrorEvidence
    throw "Docker Desktop installer failed with exit code $code. $evidence"
}

function Update-DockerDaemonMirrors {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DaemonJsonPath,
        [string[]]$DefaultMirrors = @('https://docker.m.daocloud.io', 'https://docker.1ms.run')
    )

    $parent = Split-Path -Parent $DaemonJsonPath
    if ($parent) {
        [void](New-Item -ItemType Directory -Force -Path $parent)
    }

    $backupPath = ''
    $daemonObj = [PSCustomObject]@{}
    if (Test-Path -LiteralPath $DaemonJsonPath -PathType Leaf) {
        $backupPath = "$DaemonJsonPath.augura.bak"
        if (Test-Path -LiteralPath $backupPath) {
            $backupPath = "$DaemonJsonPath." + ([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')) + '.bak'
        }
        Copy-Item -LiteralPath $DaemonJsonPath -Destination $backupPath -Force
        try {
            $raw = [System.IO.File]::ReadAllText($DaemonJsonPath, [System.Text.Encoding]::UTF8)
            if ($raw.Trim()) {
                $parsed = $raw | ConvertFrom-Json
                if ($null -ne $parsed -and $parsed -is [PSCustomObject]) {
                    $daemonObj = $parsed
                }
            }
        } catch {
            # Corrupted daemon.json already backed up above; rebuild valid JSON with mirrors.
            $daemonObj = [PSCustomObject]@{}
        }
    }

    $merged = [System.Collections.Generic.List[string]]::new()
    if ($daemonObj.PSObject.Properties.Name -contains 'registry-mirrors' -and $null -ne $daemonObj.'registry-mirrors') {
        foreach ($item in @($daemonObj.'registry-mirrors')) {
            $val = ([string]$item).Trim()
            if ($val -and -not $merged.Contains($val)) {
                $merged.Add($val)
            }
        }
    }
    foreach ($mirror in $DefaultMirrors) {
        $val = ([string]$mirror).Trim()
        if ($val -and -not $merged.Contains($val)) {
            $merged.Add($val)
        }
    }
    $daemonObj | Add-Member -NotePropertyName 'registry-mirrors' -NotePropertyValue @($merged.ToArray()) -Force
    $json = $daemonObj | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($DaemonJsonPath, $json + "`n", [System.Text.UTF8Encoding]::new($false))

    return [PSCustomObject]@{
        Path = $DaemonJsonPath
        BackupPath = $backupPath
        Mirrors = @($merged.ToArray())
    }
}

Export-ModuleMember -Function @(
    'Get-DockerInstallMethod', 'Get-DockerInstallerArguments', 'Wait-SetupProcess',
    'Get-DockerInstallerErrorEvidence', 'Install-DockerDesktop', 'Update-DockerDaemonMirrors'
)
