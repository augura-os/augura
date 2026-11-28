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
Write-Host '[OK] 3. Unit tests (SetupCommon, Update-DockerDaemonMirrors, Get-ApplicationVersion) passed'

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
