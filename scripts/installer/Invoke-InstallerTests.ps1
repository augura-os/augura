[CmdletBinding()]
param(
    [string]$ProjectRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $ProjectRoot) {
    $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
}
$ProjectRoot = (Resolve-Path $ProjectRoot).Path

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

$scriptPaths = @(
    (Join-Path $ProjectRoot 'install.ps1'),
    (Join-Path $ProjectRoot 'scripts/upgrade-local.ps1'),
    (Join-Path $ProjectRoot 'scripts/setup/Dependencies.psm1'),
    (Join-Path $ProjectRoot 'scripts/setup/SetupCommon.psm1'),
    (Join-Path $ProjectRoot 'scripts/setup/Invoke-Setup.ps1'),
    (Join-Path $ProjectRoot 'scripts/launcher/AuguraLauncher.ps1'),
    (Join-Path $ProjectRoot 'scripts/launcher/LauncherCommon.psm1'),
    (Join-Path $ProjectRoot 'scripts/local-backup/Backup.ps1'),
    (Join-Path $ProjectRoot 'scripts/local-backup/Common.psm1'),
    (Join-Path $ProjectRoot 'scripts/local-backup/Inspect.ps1'),
    (Join-Path $ProjectRoot 'scripts/local-backup/Restore.ps1'),
    (Join-Path $ProjectRoot 'scripts/installer/Build-ReleaseBundle.ps1')
)

# 1. PowerShell AST syntax verification across all installer/launcher/backup scripts
foreach ($path in $scriptPaths) {
    Assert-True (Test-Path -LiteralPath $path -PathType Leaf) "Missing script: $path"
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) ("Syntax errors in ${path}: " + (($errors | ForEach-Object { $_.Message }) -join '; '))
}
Write-Host "[OK] 1. PowerShell AST syntax verified for $($scriptPaths.Count) files"

# 2. Static contract checks on install.ps1 / LauncherCommon / Backup / Restore
$installText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'install.ps1'), [System.Text.Encoding]::UTF8)
Assert-True ($installText -notmatch 'Get-McliWindowsBinary') 'install.ps1 must not contain Get-McliWindowsBinary'
Assert-True ($installText -notmatch 'api\.github\.com/repos/pgsty/mc') 'install.ps1 must not query pgsty/mc GitHub API'
Assert-True ($installText -notmatch 'http://localhost:8000') 'install.ps1 must use 127.0.0.1 instead of localhost:8000'
Assert-True ($installText -notmatch 'http://localhost:3000') 'install.ps1 must use 127.0.0.1 instead of localhost:3000'
Assert-True ($installText -notmatch "ProcessName\s+-like\s+'\*docker\*'") 'install.ps1 must not kill all *docker* processes'
Assert-True ($installText -match 'Invoke-ContainerMcli') 'install.ps1 must use Invoke-ContainerMcli inside Silo container'
Assert-True ($installText -match 'Test-IsInteractive') 'install.ps1 must gate Read-Host with Test-IsInteractive'
Assert-True ($installText -match 'LOCAL_FILES_UNTRACKED') 'install.ps1 must emit LOCAL_FILES_UNTRACKED on non-interactive untracked overwrite'
Assert-True ($installText -match 'UPGRADE_BACKUP_REQUIRED') 'install.ps1 must enforce/automate encrypted backup before upgrade'
Assert-True ($installText -match 'WSL_UTF8') 'install.ps1 must set WSL_UTF8=1 when calling wsl.exe'
Assert-True ($installText -match 'Get-WslVersionFromOutput') 'install.ps1 must parse wsl --version via locale-agnostic Get-WslVersionFromOutput'
Assert-True ($installText -match 'Get-WslMsiDownloadConfig') 'install.ps1 must select Win10-safe WSL MSI config via Get-WslMsiDownloadConfig'
Assert-True ($installText -match 'WSL\\wsl\.exe') 'install.ps1 must prefer packaged Program Files WSL executable'

# Verify UTF-8 BOM on PowerShell scripts containing non-ASCII Chinese text (required by Windows PowerShell 5.1)
foreach ($bomTarget in @('install.ps1', 'scripts/setup/SetupCommon.psm1', 'scripts/setup/Invoke-Setup.ps1', 'scripts/launcher/AuguraLauncher.ps1')) {
    $b = [System.IO.File]::ReadAllBytes((Join-Path $ProjectRoot $bomTarget))
    Assert-True ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) "$bomTarget must keep UTF-8 BOM for PowerShell 5.1 Chinese compatibility"
}

$launcherCommonText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/launcher/LauncherCommon.psm1'), [System.Text.Encoding]::UTF8)
Assert-True ($launcherCommonText -match '\.augura-storage-compat\.yml') 'LauncherCommon must load .augura-storage-compat.yml'
Assert-True ($launcherCommonText -notmatch "replace\('\^http://127\\\\\.0\\\\\.0\\\\\.1:', 'http://localhost:'") 'Get-AuguraWebAddress must preserve 127.0.0.1'

$backupCommonText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/local-backup/Common.psm1'), [System.Text.Encoding]::UTF8)
Assert-True ($backupCommonText -match '\.augura-storage-compat\.yml') 'local-backup/Common must load .augura-storage-compat.yml'
$backupScriptText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/local-backup/Backup.ps1'), [System.Text.Encoding]::UTF8)
$restoreScriptText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/local-backup/Restore.ps1'), [System.Text.Encoding]::UTF8)
Assert-True ($backupScriptText -match 'command -v mcli') 'Backup.ps1 must detect mcli in Silo container'
Assert-True ($restoreScriptText -match 'command -v mcli') 'Restore.ps1 must detect mcli in Silo container'
Write-Host '[OK] 2. Static P0/P1 & compat contract checks passed'

# 3. Unit tests for SetupCommon messages, Update-DockerDaemonMirrors, and Get-ApplicationVersion
Import-Module (Join-Path $ProjectRoot 'scripts/setup/SetupCommon.psm1') -Force
Import-Module (Join-Path $ProjectRoot 'scripts/setup/Dependencies.psm1') -Force
Import-Module (Join-Path $ProjectRoot 'scripts/local-backup/Common.psm1') -Force

foreach ($code in @('LOCAL_FILES_UNTRACKED', 'DOCKER_MIRROR_CONFIRM_REQUIRED', 'UPGRADE_BACKUP_REQUIRED', 'SEVENZIP_REQUIRED')) {
    $msg = Get-SetupUserMessage -Code $code
    Assert-True ($msg -ne '安装暂时无法继续，请重试或导出诊断。' -and $msg.Length -gt 10) "Missing specific user message for $code"
}

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-installer-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Force -Path $tempDir)
try {
    # 3a. Update-DockerDaemonMirrors preserves custom keys, merges/dedups existing mirrors, writes UTF-8 no-BOM + backup
    $daemonPath = Join-Path $tempDir 'daemon.json'
    $seedJson = '{"debug":true,"registry-mirrors":["https://existing.mirror.example","https://docker.1ms.run"]}'
    [System.IO.File]::WriteAllText($daemonPath, $seedJson, [System.Text.UTF8Encoding]::new($false))
    $res = Update-DockerDaemonMirrors -DaemonJsonPath $daemonPath
    Assert-True ($res.BackupPath -and (Test-Path -LiteralPath $res.BackupPath)) 'Expected backup of daemon.json'
    $rawBytes = [System.IO.File]::ReadAllBytes($daemonPath)
    Assert-True (-not ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)) 'daemon.json must not have UTF-8 BOM'
    $parsed = ([System.IO.File]::ReadAllText($daemonPath, [System.Text.Encoding]::UTF8)) | ConvertFrom-Json
    Assert-True ($parsed.debug -eq $true) 'Existing daemon.json keys must be preserved'
    Assert-True (@($parsed.'registry-mirrors').Count -eq 3) "Expected 3 deduplicated mirrors, got $(@($parsed.'registry-mirrors').Count)"
    Assert-True ('https://existing.mirror.example' -in $parsed.'registry-mirrors') 'Existing custom mirror preserved'
    Assert-True ('https://docker.m.daocloud.io' -in $parsed.'registry-mirrors') 'Default mirror appended'
    Assert-True ('https://docker.1ms.run' -in $parsed.'registry-mirrors') 'Default mirror kept deduplicated'

    # 3b. Get-ApplicationVersion fallback to .release-version
    $fakeRoot = Join-Path $tempDir 'fake-project'
    [void](New-Item -ItemType Directory -Force -Path $fakeRoot)
    [System.IO.File]::WriteAllText((Join-Path $fakeRoot '.release-version'), "v0.14.0`n", [System.Text.UTF8Encoding]::new($false))
    Assert-True ((Get-ApplicationVersion -ProjectRoot $fakeRoot) -eq 'v0.14.0') 'Get-ApplicationVersion should read .release-version'
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}
# 3c. Windows 10 (Build >= 19045, including Chinese Home) compatibility matrix
$win10Home = Get-WindowsCompatibility -Caption 'Microsoft Windows 10 家庭中文版' -Version '10.0.19045' -ProductType 1 -OSArchitecture '64-bit' -ProcessorArchitecture 'AMD64' -Ubr 5487
Assert-True ($win10Home.Allowed -eq $true) 'Win10 Home China 22H2 (19045.5487) must be allowed'
Assert-True ($win10Home.SupportStatus -eq 'supported_win10') "Expected supported_win10, got $($win10Home.SupportStatus)"
Assert-True (@($win10Home.Warnings).Count -eq 0) 'Win10 19045.5487 should not trigger scary EOL blocking warnings'

$win10Unpatched = Get-WindowsCompatibility -Caption 'Microsoft Windows 10 Home' -Version '10.0.19045' -ProductType 1 -OSArchitecture '64-bit' -ProcessorArchitecture 'AMD64' -Ubr 2130
Assert-True ($win10Unpatched.Allowed -eq $false -and $win10Unpatched.Code -eq 'OS_UPDATE_REQUIRED') 'Win10 19045.2130 (pre-KB5020030) must return OS_UPDATE_REQUIRED'

$win10Old = Get-WindowsCompatibility -Caption 'Microsoft Windows 10 Pro' -Version '10.0.19044' -ProductType 1 -OSArchitecture '64-bit' -ProcessorArchitecture 'AMD64' -Ubr 4000
Assert-True ($win10Old.Allowed -eq $false -and $win10Old.Code -eq 'OS_UNSUPPORTED') 'Win10 build < 19045 must return OS_UNSUPPORTED'

$win11Old = Get-WindowsCompatibility -Caption 'Microsoft Windows 11 Home' -Version '10.0.22621' -ProductType 1 -OSArchitecture '64-bit' -ProcessorArchitecture 'AMD64' -Ubr 3000
Assert-True ($win11Old.Allowed -eq $true -and $win11Old.SupportStatus -eq 'compatibility_only') 'Win11 22H2 (22621) should be allowed with compatibility warning'

$win11New = Get-WindowsCompatibility -Caption 'Microsoft Windows 11 Pro' -Version '10.0.22631' -ProductType 1 -OSArchitecture '64-bit' -ProcessorArchitecture 'AMD64' -Ubr 4000
Assert-True ($win11New.Allowed -eq $true -and $win11New.SupportStatus -eq 'supported') 'Win11 23H2+ must be supported'

$arm64 = Get-WindowsCompatibility -Caption 'Microsoft Windows 11 Home' -Version '10.0.22631' -ProductType 1 -OSArchitecture 'ARM64' -ProcessorArchitecture 'ARM64' -Ubr 4000
Assert-True ($arm64.Allowed -eq $false -and $arm64.Code -eq 'OS_UNSUPPORTED') 'ARM64 must be rejected'

# 3d. Locale-agnostic & UTF-16LE-safe Get-WslVersionFromOutput tests
$zhHalf = "WSL 版本: 2.4.13.0`r`n内核版本: 5.15.167.4-1`r`nWSLg 版本: 1.0.65`r`nWindows 版本: 10.0.19045.5487"
Assert-True ((Get-WslVersionFromOutput -Text $zhHalf) -eq '2.4.13.0') 'Must parse Chinese WSL output with half-width colon'

$zhFull = "WSL 版本： 2.6.2.0`n内核版本： 6.6.87.2-1`nWSLg 版本： 1.0.66"
Assert-True ((Get-WslVersionFromOutput -Text $zhFull) -eq '2.6.2.0') 'Must parse Chinese WSL output with full-width colon'

$utf16Garbled = ([string]::Join([char]0, $zhHalf.ToCharArray()))
Assert-True ((Get-WslVersionFromOutput -Text $utf16Garbled) -eq '2.4.13.0') 'Must parse UTF-16LE null-byte-interleaved Chinese WSL output'

$enOut = "WSL version: 2.6.2.0`nKernel version: 6.6.87.2-1`nWSLg version: 1.0.66`nWindows version: 10.0.22631.4000"
Assert-True ((Get-WslVersionFromOutput -Text $enOut) -eq '2.6.2.0') 'Must parse English WSL output'

$ruOut = "Версия WSL: 2.4.8.0`nВерсия ядра: 5.15.167.4-1"
Assert-True ((Get-WslVersionFromOutput -Text $ruOut) -eq '2.4.8.0') 'Must parse localized prefix WSL output (Russian)'

$noWslLine = "WSLg version: 1.0.65`nKernel version: 5.15.167.4-1`nWindows version: 10.0.19045.5487"
Assert-True ((Get-WslVersionFromOutput -Text $noWslLine) -eq '') 'Must NOT confuse WSLg/Kernel/Windows lines with WSL version'

$helpText = "Usage: wsl.exe [Argument]`n--install`n--list"
Assert-True ((Get-WslVersionFromOutput -Text $helpText) -eq '') 'Inbox wsl.exe help output must return empty version'

# 3e. Win10 vs Win11 WSL MSI pinning strategy
$win10Msi = Get-WslMsiDownloadConfig -WindowsBuild 19045
Assert-True ($win10Msi.PreferWebUpdate -eq $false -and $win10Msi.AllowLatestApi -eq $false -and $win10Msi.PinnedVersion -eq '2.6.2') 'Win10 must pin stable WSL 2.6.2 MSI'
$win11Msi = Get-WslMsiDownloadConfig -WindowsBuild 22631
Assert-True ($win11Msi.PreferWebUpdate -eq $true -and $win11Msi.AllowLatestApi -eq $true) 'Win11 should keep web-update + latest API'

Assert-True ((Get-SetupUserMessage -Code 'OS_UPDATE_REQUIRED').Length -gt 15) 'Missing OS_UPDATE_REQUIRED message'

# 3f. 44-01: Inspect.ps1 must invoke Assert-SafeArchiveEntries BEFORE Expand-EncryptedArchive
$inspectText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/local-backup/Inspect.ps1'), [System.Text.Encoding]::UTF8)
$safeIdx = $inspectText.IndexOf('Assert-SafeArchiveEntries')
$expandIdx = $inspectText.IndexOf('Expand-EncryptedArchive')
Assert-True ($safeIdx -gt 0 -and $expandIdx -gt $safeIdx) 'Inspect.ps1 must call Assert-SafeArchiveEntries BEFORE Expand-EncryptedArchive'

# 3g. 44-04: Restore.ps1 must support disaster-recovery mode when writer services are stopped
$restoreText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/local-backup/Restore.ps1'), [System.Text.Encoding]::UTF8)
Assert-True ($restoreText -match 'Assert-RestorePrerequisites') 'Restore.ps1 must use Assert-RestorePrerequisites so recovery is not blocked by stopped services'
Assert-True ($restoreText -notmatch 'Assert-BackupPrerequisites') 'Restore.ps1 must not hard-block on Assert-BackupPrerequisites'
Assert-True ($restoreText -match 'IsRecoveryMode') 'Restore.ps1 must handle IsRecoveryMode cleanly'

# 3h. 44-03: Real function execution test for Install-ImagesViaMirror with tagged GHCR images
$astTokens = $null
$astErrors = $null
$installAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ProjectRoot 'install.ps1'), [ref]$astTokens, [ref]$astErrors)
$mirrorFnAst = $installAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Install-ImagesViaMirror' }, $true)
Assert-True ($null -ne $mirrorFnAst) 'Could not locate Install-ImagesViaMirror function AST'

$mirrorTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-mirror-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Force -Path $mirrorTestDir)
Push-Location $mirrorTestDir
try {
    $sandboxBlock = {
        param([string]$FnDef)
        $script:InfoMsgs = @()
        $script:WarnMsgs = @()
        function Info($m) { $script:InfoMsgs += $m }
        function Warn($m) { $script:WarnMsgs += $m }
        function Invoke-Native([scriptblock]$Cmd) { $global:LASTEXITCODE = 0; return 0 }
        function Set-AuguraComposeEnvironment([string]$ProjectRoot) {}
        function docker { $global:LASTEXITCODE = 0; return '["ghcr.nju.edu.cn/augura-os/augura-api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ghcr.nju.edu.cn/augura-os/augura-web@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"]' }
        $ImageMirror = 'ghcr.nju.edu.cn'
        $GhcrImages = @(
            'ghcr.io/augura-os/augura-api:v0.14.0@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'ghcr.io/augura-os/augura-web:v0.14.0@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
        )
        Invoke-Expression $FnDef
        return (Install-ImagesViaMirror)
    }
    $mirrorResult = & $sandboxBlock $mirrorFnAst.Extent.Text
    Assert-True ($mirrorResult -eq $true) 'Install-ImagesViaMirror must succeed for tagged GHCR images (:v0.14.0@sha256:...)'
    $overrideYml = Join-Path $mirrorTestDir '.augura-image-mirror.yml'
    Assert-True (Test-Path -LiteralPath $overrideYml) 'Install-ImagesViaMirror must write .augura-image-mirror.yml'
    $ymlText = [System.IO.File]::ReadAllText($overrideYml, [System.Text.Encoding]::UTF8)
    Assert-True ($ymlText -match 'ghcr\.nju\.edu\.cn/augura-os/augura-api:v0\.14\.0@sha256:a{64}') 'Override yml must contain pinned mirrored API image'
    Assert-True ($ymlText -match 'ghcr\.nju\.edu\.cn/augura-os/augura-web:v0\.14\.0@sha256:b{64}') 'Override yml must contain pinned mirrored Web image'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $mirrorTestDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 3i. GHCR mirror preference must react to timeout/slow direct access without weakening fallback behavior.
$measureFnAst = $installAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Measure-RegistryEndpoint' }, $true)
$preferenceFnAst = $installAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Select-GhcrMirrorPreference' }, $true)
Assert-True ($null -ne $measureFnAst -and $null -ne $preferenceFnAst) 'Registry measurement and preference functions must exist'
$previousForceMirror = $env:AUGURA_FORCE_IMAGE_MIRROR
$previousDisableMirror = $env:AUGURA_DISABLE_IMAGE_MIRROR
try {
    $preferenceTests = {
        param([string]$MeasureDef, [string]$PreferenceDef)
        Invoke-Expression $MeasureDef
        Invoke-Expression $PreferenceDef
        function Info($Message) { Write-Host $Message }
        function Warn($Message) { Write-Host $Message }
        function Get-ConfiguredImageMirrorMode {
            if ($env:AUGURA_FORCE_IMAGE_MIRROR -eq '1') { return 'tcr' }
            if ($env:AUGURA_DISABLE_IMAGE_MIRROR -eq '1') { return 'ghcr' }
            return 'auto'
        }
        function Test-ChinaNetworkPreference { return $false }
        function Measure-RegistryEndpoint([string]$RegistryHost) {
            if ($RegistryHost -eq 'ghcr.io') {
                return [PSCustomObject]@{ Host = $RegistryHost; Reachable = $script:DirectReachable; Seconds = $script:DirectSeconds }
            }
            return [PSCustomObject]@{ Host = $RegistryHost; Reachable = $script:MirrorReachable; Seconds = $script:MirrorSeconds }
        }
        $ImageMirror = 'ghcr.nju.edu.cn'
        $cases = @(
            @{ DirectReachable = $false; DirectSeconds = 5.0; MirrorReachable = $true; MirrorSeconds = 0.2; Expected = $true },
            @{ DirectReachable = $true; DirectSeconds = 3.0; MirrorReachable = $true; MirrorSeconds = 0.3; Expected = $true },
            @{ DirectReachable = $true; DirectSeconds = 0.5; MirrorReachable = $true; MirrorSeconds = 0.2; Expected = $false },
            @{ DirectReachable = $false; DirectSeconds = 5.0; MirrorReachable = $false; MirrorSeconds = 5.0; Expected = $false }
        )
        foreach ($case in $cases) {
            $script:DirectReachable = $case.DirectReachable
            $script:DirectSeconds = $case.DirectSeconds
            $script:MirrorReachable = $case.MirrorReachable
            $script:MirrorSeconds = $case.MirrorSeconds
            $actual = Select-GhcrMirrorPreference
            if ($actual -ne $case.Expected) { throw "Unexpected mirror preference for case: $($case | ConvertTo-Json -Compress)" }
        }
        $env:AUGURA_FORCE_IMAGE_MIRROR = '1'
        if (-not (Select-GhcrMirrorPreference)) { throw 'Forced mirror preference was ignored.' }
        return $true
    }
    Assert-True (& $preferenceTests $measureFnAst.Extent.Text $preferenceFnAst.Extent.Text) 'Mirror preference tests must pass'
} finally {
    if ($null -eq $previousForceMirror) { Remove-Item Env:AUGURA_FORCE_IMAGE_MIRROR -ErrorAction SilentlyContinue } else { $env:AUGURA_FORCE_IMAGE_MIRROR = $previousForceMirror }
    if ($null -eq $previousDisableMirror) { Remove-Item Env:AUGURA_DISABLE_IMAGE_MIRROR -ErrorAction SilentlyContinue } else { $env:AUGURA_DISABLE_IMAGE_MIRROR = $previousDisableMirror }
}
Assert-True ($installText -match 'Select-ReleaseCandidatePreference') 'Install flow must measure release candidate registries before pulling'

# 3i2. Full registry + namespace candidates must cover all services, fail over and preserve digest checks.
$candidateFnAst = $installAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Install-ImagesViaReleaseCandidates' }, $true)
Assert-True ($null -ne $candidateFnAst) 'Could not locate Install-ImagesViaReleaseCandidates function AST'
$candidateTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-candidate-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Force -Path $candidateTestDir)
Push-Location $candidateTestDir
try {
    $candidateSandbox = {
        param([string]$FnDef, [bool]$WrongDigest, [bool]$FailMirror = $false)
        $script:Pulls = @()
        function Info($m) {}
        function Warn($m) {}
        function Invoke-Native([scriptblock]$Cmd) { & $Cmd; return $global:LASTEXITCODE }
        function Set-AuguraComposeEnvironment([string]$ProjectRoot) {}
        function docker {
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'pull') {
                $script:Pulls += $args[1]
                if ($args[1] -like 'ghcr.io/*' -and -not $FailMirror) { $global:LASTEXITCODE = 1 }
                if ($args[1] -like 'ccr.ccs.tencentyun.com/*' -and $FailMirror) { $global:LASTEXITCODE = 1 }
                return
            }
            if ($WrongDigest) { return '["ccr.ccs.tencentyun.com/augura/api@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"]' }
            return '["ccr.ccs.tencentyun.com/augura/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]'
        }
        $digest = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        $sources = @('ghcr.io/augura-os/augura-api', 'ghcr.io/augura-os/augura-web', 'postgres', 'neo4j', 'docker.io/pgsty/silo')
        $ReleaseImageEntries = @($sources | ForEach-Object {
            $name = $_.Split('/')[-1]
            [PSCustomObject]@{ source = $_; digest = $digest; candidates = @("ghcr.io/augura-os/${name}:v0.14.1@${digest}", "ccr.ccs.tencentyun.com/augura/${name}:v0.14.1@${digest}") }
        })
        Invoke-Expression $FnDef
        $result = Install-ImagesViaReleaseCandidates -PreferMirror $true
        return @($result, ($script:Pulls -notcontains 'ghcr.io/augura-os/augura-api:v0.14.1@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'), ($script:Pulls -join '|'))
    }
    $candidateResult = & $candidateSandbox $candidateFnAst.Extent.Text $false
    Assert-True ($candidateResult[0] -eq $true -and $candidateResult[1] -eq $true) "Candidate installer must use full TCR namespace paths for all services: $($candidateResult | ConvertTo-Json -Compress)"
    $candidateYml = [System.IO.File]::ReadAllText((Join-Path $candidateTestDir '.augura-image-mirror.yml'), [System.Text.Encoding]::UTF8)
    foreach ($service in @('api', 'worker', 'web', 'postgres', 'neo4j', 'minio', 'minio-init')) {
        Assert-True ($candidateYml -match "(?m)^  ${service}:") "Candidate override must include $service"
    }
    Assert-True ((& $candidateSandbox $candidateFnAst.Extent.Text $true)[0] -eq $false) 'Wrong candidate digest must be rejected'
    $fallbackResult = & $candidateSandbox $candidateFnAst.Extent.Text $false $true
    Assert-True ($fallbackResult[0] -eq $true) 'TCR pull failure must fall back to the official source'
    Assert-True ($fallbackResult[2].StartsWith('ccr.ccs.tencentyun.com/') -and $fallbackResult[2].Contains('ghcr.io/')) 'Fallback test must attempt TCR first and then GHCR'
} finally {
    Pop-Location
    Remove-Item -LiteralPath $candidateTestDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 3j. HypervisorPresent overrides WMI false negatives; real disabled virtualization remains blocked.
$script:TestHypervisorPresent = $true
function global:Get-CimInstance {
    param([string]$ClassName, [string]$Filter = '', [object]$ErrorAction = $null)
    if ($ClassName -eq 'Win32_ComputerSystem') {
        return [PSCustomObject]@{
            TotalPhysicalMemory = 16GB
            HypervisorPresent = $script:TestHypervisorPresent
        }
    }
    if ($ClassName -eq 'Win32_Processor') {
        return [PSCustomObject]@{
            SecondLevelAddressTranslationExtensions = $false
            VirtualizationFirmwareEnabled = $false
        }
    }
    if ($ClassName -eq 'Win32_Service') {
        return [PSCustomObject]@{ StartMode = 'Auto'; State = 'Running' }
    }
    return $null
}
try {
    $hypervisorResult = Get-DockerHostRequirements
    Assert-True ($hypervisorResult.Ready -eq $true -and $hypervisorResult.HypervisorPresent -eq $true) 'HypervisorPresent=True must override WMI SLAT/firmware false negatives'
    $script:TestHypervisorPresent = $false
    $disabledResult = Get-DockerHostRequirements
    Assert-True ($disabledResult.Ready -eq $false) 'HypervisorPresent=False must preserve virtualization blockers'
} finally {
    Remove-Item -Path 'Function:Global:Get-CimInstance' -ErrorAction SilentlyContinue
}

# 3k. Robocopy restore accepts only 0-3; 4-7 must throw before reporting success.
$backupModule = Get-Module | Where-Object { $_.Path -eq (Join-Path $ProjectRoot 'scripts/local-backup/Common.psm1') } | Select-Object -First 1
Assert-True ($null -ne $backupModule) 'Backup Common module must be loaded'
$originalNativeCommand = $backupModule.ExportedFunctions['Invoke-NativeCommand'].ScriptBlock
$robocopyTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-robocopy-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Force -Path (Join-Path $robocopyTestDir 'source'))
try {
    $robocopyFailures = & $backupModule {
        param($SourceRoot)
        function Invoke-NativeCommand {
            param([string]$FilePath, [string[]]$Arguments, [int[]]$AllowedExitCodes = @(0), [switch]$PassThruExitCode)
            $code = $global:AuguraTestRobocopyExitCode
            if ($AllowedExitCodes -notcontains $code) { throw "Simulated Robocopy failure: $code" }
            return [PSCustomObject]@{ ExitCode = $code; Output = @() }
        }
        $results = @()
        foreach ($code in @(4, 5, 6, 7)) {
            $global:AuguraTestRobocopyExitCode = $code
            $failed = $false
            try {
                Restore-TreeMirror -Source (Join-Path $SourceRoot 'source') -Destination (Join-Path $SourceRoot 'dest')
            } catch {
                $failed = $true
            }
            $results += $failed
        }
        return $results
    } $robocopyTestDir
    for ($i = 0; $i -lt 4; $i++) {
        Assert-True $robocopyFailures[$i] "Robocopy exit $($i + 4) must fail the restore"
    }
} finally {
    & $backupModule { param($Original) Set-Item -Path 'Function:Invoke-NativeCommand' -Value $Original } $originalNativeCommand
    Remove-Item -LiteralPath $robocopyTestDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name 'AuguraTestRobocopyExitCode' -Scope Global -ErrorAction SilentlyContinue
}

# 3l. Launcher must show sanitized setup details and require an explicit disaster-recovery confirmation.
Import-Module (Join-Path $ProjectRoot 'scripts/launcher/LauncherCommon.psm1') -Force
$launcherText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/launcher/AuguraLauncher.ps1'), [System.Text.Encoding]::UTF8)
Assert-True ($launcherText -match 'Get-SetupUserMessage -Code \$code -Details \$details') 'Launcher must pass last_error_detail to Get-SetupUserMessage'
Assert-True ($launcherText -match 'Protect-LauncherDiagnosticText -Text') 'Launcher details must be sanitized before display'
Assert-True ($launcherText -match 'SAFETY_BACKUP_FAILED') 'Launcher must recognize safety-backup failure'
Assert-True ($launcherText -match 'Start-RestoreOperation -SkipSafetyBackup') 'Disaster recovery must require a separate explicit action'
$safeDetail = Protect-LauncherDiagnosticText -Text 'provider failed; token=abc123; retry endpoint'
$detailMessage = Get-SetupUserMessage -Code 'NETWORK_RETRYABLE' -Details $safeDetail
Assert-True ($detailMessage.Contains('retry endpoint') -and -not $detailMessage.Contains('abc123')) 'Setup details must remain useful without exposing tokens'

# 3m. Release metadata must be self-consistent and may not inherit stale v0.14.0 digests.
$appVersionText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'apps/api/app/version.py'), [System.Text.Encoding]::UTF8)
$setupIssText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/installer/Augura-Setup.iss'), [System.Text.Encoding]::UTF8)
$releaseBuildText = [System.IO.File]::ReadAllText((Join-Path $ProjectRoot 'scripts/installer/Build-ReleaseBundle.ps1'), [System.Text.Encoding]::UTF8)
Assert-True ($appVersionText -match 'APP_VERSION = "0\.14\.2"') 'APP_VERSION must be 0.14.2'
Assert-True ($setupIssText -notmatch '0\.14\.1') 'Inno Setup defaults must not retain v0.14.1'
Assert-True ($releaseBuildText -match "AlembicHead = '0027_auto_merge_dna_snapshot'") 'Release Alembic head must match 0027'
Assert-True ($releaseBuildText -match "from_versions = @\('v0\.12\.0', 'v0\.12\.1', 'v0\.13\.0', 'v0\.14\.0', 'v0\.14\.1'") 'v0.14.0 and v0.14.1 must be authenticated upgrade sources'
Assert-True ($releaseBuildText -notmatch "ApiDigest\s*=\s*'sha256:") 'API digest must be supplied explicitly'
Assert-True ($releaseBuildText -notmatch "WebDigest\s*=\s*'sha256:") 'Web digest must be supplied explicitly'
Assert-True ($releaseBuildText -match 'MirrorRegistry' -and $releaseBuildText -match 'candidates = @\(Get-ImageCandidates') 'Release builder must emit full registry candidates'

# 3n. China timezone/locale priority and Inno Setup mirror wizard selection.
Assert-True ($setupIssText -match 'Name:\s*"mirror_auto".*Flags:\s*exclusive') 'Augura-Setup.iss must provide mirror_auto radio task'
Assert-True ($setupIssText -match 'Name:\s*"mirror_tcr".*Flags:\s*exclusive unchecked') 'Augura-Setup.iss must provide mirror_tcr radio task'
Assert-True ($setupIssText -match 'Name:\s*"mirror_ghcr".*Flags:\s*exclusive unchecked') 'Augura-Setup.iss must provide mirror_ghcr radio task'
Assert-True ($setupIssText -match 'Filename:\s*"\{app\}\\\.augura-mirror\.ini".*String:\s*"tcr";\s*Tasks:\s*mirror_tcr') 'Augura-Setup.iss must persist mirror_tcr to .augura-mirror.ini'

$installScriptAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ProjectRoot 'install.ps1'), [ref]$null, [ref]$null)
$targetFnNames = @('Get-ConfiguredImageMirrorMode', 'Test-ChinaNetworkPreference', 'Select-ReleaseCandidatePreference')
$fnDefs = @{}
foreach ($fnAst in $installScriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($targetFnNames -contains $fnAst.Name) {
        $fnDefs[$fnAst.Name] = $fnAst.Extent.Text
    }
}
Assert-True ($fnDefs.Count -eq 3) 'install.ps1 must define Get-ConfiguredImageMirrorMode, Test-ChinaNetworkPreference, and Select-ReleaseCandidatePreference'

$mirrorTestDir = Join-Path ([System.IO.Path]::GetTempPath()) ('augura-mirror-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Force -Path $mirrorTestDir)
try {
    & {
        . ([ScriptBlock]::Create(($fnDefs.Values -join "`n")))

        Assert-True (Test-ChinaNetworkPreference -TimeZoneId 'China Standard Time' -UICultureName 'en-US' -RegionCode 'US') 'China Standard Time must trigger China preference'
        Assert-True (Test-ChinaNetworkPreference -TimeZoneId 'Pacific Standard Time' -UICultureName 'zh-CN' -RegionCode 'US') 'zh-CN UI culture must trigger China preference'
        Assert-True (Test-ChinaNetworkPreference -TimeZoneId 'Pacific Standard Time' -UICultureName 'en-US' -RegionCode 'CN') 'CN region must trigger China preference'
        Assert-True (-not (Test-ChinaNetworkPreference -TimeZoneId 'Pacific Standard Time' -UICultureName 'en-US' -RegionCode 'US')) 'Non-China locale/timezone must not trigger China preference'

        Set-Content -LiteralPath (Join-Path $mirrorTestDir '.augura-mirror.ini') -Value "[mirror]`r`nmode=tcr" -Encoding UTF8
        Assert-True ((Get-ConfiguredImageMirrorMode -SearchRoot $mirrorTestDir) -eq 'tcr') 'INI mode=tcr must be read'

        Set-Content -LiteralPath (Join-Path $mirrorTestDir '.augura-mirror.ini') -Value "[mirror]`r`nmode=ghcr" -Encoding UTF8
        Assert-True ((Get-ConfiguredImageMirrorMode -SearchRoot $mirrorTestDir) -eq 'ghcr') 'INI mode=ghcr must be read'

        $env:AUGURA_FORCE_IMAGE_MIRROR = '1'
        Assert-True ((Get-ConfiguredImageMirrorMode -SearchRoot $mirrorTestDir) -eq 'tcr') 'AUGURA_FORCE_IMAGE_MIRROR=1 must override INI'
        Remove-Item Env:AUGURA_FORCE_IMAGE_MIRROR -ErrorAction SilentlyContinue

        $env:AUGURA_DISABLE_IMAGE_MIRROR = '1'
        Set-Content -LiteralPath (Join-Path $mirrorTestDir '.augura-mirror.ini') -Value "[mirror]`r`nmode=tcr" -Encoding UTF8
        Assert-True ((Get-ConfiguredImageMirrorMode -SearchRoot $mirrorTestDir) -eq 'ghcr') 'AUGURA_DISABLE_IMAGE_MIRROR=1 must override INI'
        Remove-Item Env:AUGURA_DISABLE_IMAGE_MIRROR -ErrorAction SilentlyContinue
    }

    & {
        . ([ScriptBlock]::Create($fnDefs['Select-ReleaseCandidatePreference']))
        $dummyDigest = '0' * 64
        $ReleaseImageEntries = @(1..5 | ForEach-Object { [PSCustomObject]@{ candidates = @("ghcr.io/a/b@sha256:$dummyDigest", "ccr.ccs.tencentyun.com/augura/b@sha256:$dummyDigest", "ghcr.nju.edu.cn/a/b@sha256:$dummyDigest") } })
        function Info([string]$m) {}
        function Warn([string]$m) {}
        function Measure-RegistryEndpoint([string]$RegistryHost) {
            if ($RegistryHost -eq 'ghcr.io') { return [PSCustomObject]@{ Host = $RegistryHost; Reachable = $true; Seconds = 0.2 } }
            return [PSCustomObject]@{ Host = $RegistryHost; Reachable = $true; Seconds = 0.15 }
        }
        function Test-ChinaNetworkPreference { return $true }
        function Get-ConfiguredImageMirrorMode { return 'auto' }
        Assert-True (Select-ReleaseCandidatePreference) 'China auto mode must prefer TCR even when ghcr.io handshake is 0.2s'

        . ([ScriptBlock]::Create($preferenceFnAst.Extent.Text))
        $ImageMirror = 'ccr.ccs.tencentyun.com'
        Assert-True (Select-GhcrMirrorPreference) 'Legacy releases must also prefer a reachable domestic mirror for China users'
    }
} finally {
    Remove-Item -LiteralPath $mirrorTestDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host '[OK] 3. Unit tests (SetupCommon, Hypervisor/WMI, Win10, WSL parser, 44-01/02/03/04, Launcher details, release metadata) passed'

# 4. Privacy check across all installer/launcher/backup/doc targets
$privacyTargets = $scriptPaths + @(
    (Join-Path $ProjectRoot 'install.bat'),
    (Join-Path $ProjectRoot 'scripts/installer/Install-Augura.cmd'),
    (Join-Path $ProjectRoot 'scripts/installer/Augura-Setup.iss'),
    (Join-Path $ProjectRoot 'scripts/launcher/AuguraLauncher.cmd'),
    (Join-Path $ProjectRoot 'docs/launcher.md'),
    (Join-Path $ProjectRoot 'docs/local-backup-restore.md'),
    (Join-Path $ProjectRoot 'docs/local-security.md'),
    (Join-Path $ProjectRoot 'docs/release-and-upgrade.md')
)
foreach ($p in $privacyTargets) {
    $text = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
    Assert-True ($text -notmatch '(?i)\bIOK\b|C:\\Users\\Administrator|E:\\AI|sk-[a-zA-Z0-9]{10,}|jungle|岛屿|丛林|沙滩|烤肉') "Privacy match found in $p"
}
Write-Host '[OK] 4. Privacy scan across installer stack passed'
Write-Host 'ALL INSTALLER TESTS PASSED'
